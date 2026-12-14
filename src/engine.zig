//! Load execution engine supporting both stateless (`type`) and stateful
//! (`*T` / `*const T` / value) Zig scenarios across closed-VU and open-rate
//! stages with persistent worker pools and honest saturation accounting.

const std = @import("std");
const zio = @import("zio");
const plan = @import("plan.zig");
const telemetry = @import("telemetry.zig");
const report_mod = @import("report.zig");
const threshold = @import("threshold.zig");
const Vu = @import("vu.zig").Vu;
const transport = @import("transport.zig");
const evidence = @import("evidence.zig");
const resource = @import("resource.zig");

pub const Plan = plan.Plan;
pub const Stage = plan.Stage;
pub const OpenRateSchedule = plan.OpenRateSchedule;

pub const Options = struct {
    plan: Plan,
    thresholds: []const threshold.Threshold = &.{},
    evidence: evidence.Input = .{},
    tls_verification: transport.TlsVerification = .system,
};

/// Pure, clock-injected pacing state machine for `open_rate` stages.
/// Encapsulates arrival accounting, jitter tolerance, saturation detection,
/// and deadline truncation so both live execution and deterministic virtual-clock
/// simulation share identical math.
const OpenRatePacer = struct {
    schedule: OpenRateSchedule,
    started_ns: u64,
    deadline_ns: u64,
    late_tolerance_ns: u64,
    saturation_lag_ns: u64,
    index: u64 = 0,
    actual_starts: u64 = 0,
    late_starts: u64 = 0,
    dropped_starts: u64 = 0,
    saturated: bool = false,

    fn init(schedule: OpenRateSchedule, started_ns: u64, duration_ns: u64) OpenRatePacer {
        const interval_ns = @max(@as(u64, 1), schedule.offsetNs(1));
        return .{
            .schedule = schedule,
            .started_ns = started_ns,
            .deadline_ns = started_ns +| duration_ns,
            // Tolerate normal OS timer wake jitter when VUs are immediately available;
            // any VU exhaustion (.drop or .start_late wait) or sustained >10ms lag
            // flags generator saturation immediately.
            .late_tolerance_ns = @max(interval_ns, std.time.ns_per_ms),
            .saturation_lag_ns = @max(interval_ns, 10 * std.time.ns_per_ms),
        };
    }

    fn hasRemaining(self: *const OpenRatePacer) bool {
        return self.index < self.schedule.planned_starts;
    }

    fn nextPlannedNs(self: *const OpenRatePacer) u64 {
        return self.started_ns +| self.schedule.offsetNs(self.index);
    }

    fn recordDrop(self: *OpenRatePacer) void {
        self.dropped_starts += 1;
        self.saturated = true;
        self.index += 1;
    }

    fn recordStart(self: *OpenRatePacer, planned_ns: u64, actual_ns: u64, waited_for_vu: bool) ?u64 {
        if (actual_ns >= self.deadline_ns) return null;
        const queue_delay_ns = actual_ns -| planned_ns;
        if (waited_for_vu or queue_delay_ns >= self.late_tolerance_ns) self.late_starts += 1;
        if (waited_for_vu or queue_delay_ns >= self.saturation_lag_ns) self.saturated = true;
        self.actual_starts += 1;
        self.index += 1;
        return queue_delay_ns / std.time.ns_per_us;
    }

    fn finishAtDeadline(self: *OpenRatePacer) void {
        if (self.index < self.schedule.planned_starts) {
            self.dropped_starts += self.schedule.planned_starts - self.index;
            self.index = self.schedule.planned_starts;
            self.saturated = true;
        }
    }
};

fn ClosedSlot(comptime Binding: type) type {
    return struct {
        vu: Vu,
        vu_state: Binding.StateSlot = Binding.emptyStateSlot(),
        barrier: *StageBarrier = undefined,
        iterations_started: u64 = 0,
        iterations_completed: u64 = 0,
        iterations_failed: u64 = 0,
        iterations_canceled: u64 = 0,
    };
}

fn OpenSlot(comptime Binding: type) type {
    return struct {
        vu: Vu,
        vu_state: Binding.StateSlot = Binding.emptyStateSlot(),
        wake: zio.Event = .init,
        iterations_completed: u64 = 0,
        iterations_failed: u64 = 0,
        iterations_canceled: u64 = 0,
    };
}

/// Persistent worker storage reused across adjacent stages with matching VU
/// counts so warmup genuinely warms per-VU keep-alive connections, shards, and
/// optional scenario `VuState`.
fn WorkerPool(comptime Binding: type, comptime Slot: type) type {
    return struct {
        shards: []telemetry.Shard,
        slots: []Slot,
        ran_measured: bool = false,

        const Self = @This();

        fn init(
            allocator: std.mem.Allocator,
            context: *transport.Context,
            protocol_state: *telemetry.ProtocolState,
            count: u32,
            stage_index: usize,
            random_seed: u64,
        ) !Self {
            const shards = try allocator.alloc(telemetry.Shard, count);
            errdefer allocator.free(shards);
            const slots = try allocator.alloc(Slot, count);
            errdefer allocator.free(slots);
            for (shards, slots, 0..) |*shard, *slot, index| {
                shard.* = .init(allocator);
                slot.* = .{
                    .vu = .initSeeded(
                        context,
                        protocol_state,
                        @intCast(index),
                        shard,
                        deriveVuSeed(random_seed, stage_index, index),
                    ),
                };
            }
            return .{ .shards = shards, .slots = slots };
        }

        fn deinit(self: *Self, allocator: std.mem.Allocator, rep: ?*report_mod.Report) void {
            // Tear down per-VU scenario state and HTTP connections first so
            // SocketMeter stops referencing shards before shards are freed, and
            // fold any teardown closes into the report when measured stages ran.
            var ws_closed: u64 = 0;
            var tcp_closed: u64 = 0;
            for (self.slots, self.shards) |*slot, *shard| {
                const ws_before = shard.websocket.connections_closed;
                const tcp_before = shard.tcp.connections_closed;
                if (comptime Binding.has_vu_state) {
                    if (slot.vu_state) |*state| {
                        Binding.deinitVuState(state, &slot.vu);
                        slot.vu_state = null;
                    }
                }
                slot.vu.deinit();
                ws_closed += shard.websocket.connections_closed - ws_before;
                tcp_closed += shard.tcp.connections_closed - tcp_before;
            }
            if (self.ran_measured) {
                if (rep) |r| r.recordTeardownCloses(ws_closed, tcp_closed);
            }
            for (self.shards) |*shard| shard.deinit();
            allocator.free(self.slots);
            allocator.free(self.shards);
            self.* = undefined;
        }
    };
}

/// Ensures at most one active worker pool exists across stage transitions.
fn RetainedPool(comptime Binding: type) type {
    const ClosedWorkers = WorkerPool(Binding, ClosedSlot(Binding));
    const OpenWorkers = WorkerPool(Binding, OpenSlot(Binding));
    return union(enum) {
        none,
        closed: ClosedWorkers,
        open: OpenWorkers,

        const Self = @This();

        fn acquireClosed(
            self: *Self,
            allocator: std.mem.Allocator,
            context: *transport.Context,
            protocol_state: *telemetry.ProtocolState,
            vus: u32,
            stage_index: usize,
            random_seed: u64,
            rep: *report_mod.Report,
        ) !*ClosedWorkers {
            switch (self.*) {
                .closed => |*workers| {
                    if (workers.slots.len == vus) return workers;
                    workers.deinit(allocator, rep);
                },
                .open => |*workers| workers.deinit(allocator, rep),
                .none => {},
            }
            self.* = .none;
            self.* = .{ .closed = try ClosedWorkers.init(
                allocator,
                context,
                protocol_state,
                vus,
                stage_index,
                random_seed,
            ) };
            return &self.closed;
        }

        fn acquireOpen(
            self: *Self,
            allocator: std.mem.Allocator,
            context: *transport.Context,
            protocol_state: *telemetry.ProtocolState,
            max_vus: u32,
            stage_index: usize,
            random_seed: u64,
            rep: *report_mod.Report,
        ) !*OpenWorkers {
            switch (self.*) {
                .open => |*workers| {
                    if (workers.slots.len == max_vus) return workers;
                    workers.deinit(allocator, rep);
                },
                .closed => |*workers| workers.deinit(allocator, rep),
                .none => {},
            }
            self.* = .none;
            self.* = .{ .open = try OpenWorkers.init(
                allocator,
                context,
                protocol_state,
                max_vus,
                stage_index,
                random_seed,
            ) };
            return &self.open;
        }

        fn deinit(self: *Self, allocator: std.mem.Allocator, rep: ?*report_mod.Report) void {
            switch (self.*) {
                .closed => |*workers| workers.deinit(allocator, rep),
                .open => |*workers| workers.deinit(allocator, rep),
                .none => {},
            }
            self.* = .none;
        }
    };
}

const StageBarrier = struct {
    total: u32,
    ready_count: std.atomic.Value(u32) = .init(0),
    all_ready: zio.Event = .init,
    start: zio.Event = .init,
    deadline_ns: u64 = 0,
};

/// Cache-line isolated control atomics for `open_rate` workers so hot `active`
/// updates never invalidate the read-mostly `stopping` flag on other cores.
const OpenStageControl = struct {
    active: std.atomic.Value(u32) align(std.atomic.cache_line) = .init(0),
    peak: std.atomic.Value(u32) align(std.atomic.cache_line) = .init(0),
    stopping: std.atomic.Value(bool) align(std.atomic.cache_line) = .init(false),
};

/// Runs a scenario using its declared `pub const options: swoop.Options`.
/// `scenario` may be a stateless scenario type (`MyScenario`), a pointer to a
/// stateful scenario (`*MyScenario` / `*const MyScenario`), or a scenario value.
pub fn run(scenario: anytype, allocator: std.mem.Allocator, io: std.Io) !report_mod.Report {
    return runWithOptions(scenario, allocator, io, defaultOptionsFor(scenario));
}

pub fn defaultOptionsFor(scenario: anytype) Options {
    const T = if (@TypeOf(scenario) == type) scenario else ScenarioType(@TypeOf(scenario));
    if (!@hasDecl(T, "options")) @compileError("Scenario must declare pub const options: swoop.Options");
    return T.options;
}

pub fn ScenarioType(comptime Arg: type) type {
    return switch (@typeInfo(Arg)) {
        .pointer => |p| p.child,
        .@"struct" => Arg,
        else => @compileError("Scenario must be a struct type, struct value, or pointer to a struct"),
    };
}

/// Runs a scenario with explicit `options`. Does not require `pub const options`
/// on the scenario type.
pub fn runWithOptions(
    scenario: anytype,
    allocator: std.mem.Allocator,
    io: std.Io,
    options: Options,
) !report_mod.Report {
    try validateOptions(options);

    const resources_before = resource.capture();
    var context: transport.Context = .init(allocator, io, options.tls_verification);
    defer context.deinit();
    var protocol_state: telemetry.ProtocolState = .{};

    if (comptime @TypeOf(scenario) == type) {
        const Binding = StatelessBinding(scenario);
        return runWithContext(Binding, {}, allocator, &context, &protocol_state, options, resources_before);
    } else {
        const Binding = StatefulBinding(@TypeOf(scenario));
        var owned_storage = if (comptime Binding.is_value) scenario else {};
        const ctx = if (comptime Binding.is_value) &owned_storage else scenario;
        return runWithContext(Binding, ctx, allocator, &context, &protocol_state, options, resources_before);
    }
}

fn runWithContext(
    comptime Binding: type,
    ctx: Binding.Context,
    allocator: std.mem.Allocator,
    context: *transport.Context,
    protocol_state: *telemetry.ProtocolState,
    options: Options,
    resources_before: resource.Snapshot,
) !report_mod.Report {
    var rep: report_mod.Report = .init(allocator);
    errdefer rep.deinit();

    const raw_scenario_name = if (options.evidence.scenario_name.len == 0)
        @typeName(Binding.ScenarioType)
    else
        options.evidence.scenario_name;
    const scenario_name = raw_scenario_name[0..@min(raw_scenario_name.len, evidence.max_scenario_name_bytes)];
    const config_hash = evidence.configurationHash(
        options.plan,
        options.thresholds,
        options.evidence,
        options.tls_verification,
    );
    rep.metadata = .init(scenario_name, options.evidence, config_hash);
    rep.saturation.target = options.evidence.target_saturation;
    rep.saturation.network = options.evidence.network_saturation;

    const run_started_ns = nowNs();
    var retained: RetainedPool(Binding) = .none;
    defer retained.deinit(allocator, null);

    for (options.plan.stages, 0..) |stage, stage_index| switch (stage) {
        .closed_vus => |closed| {
            const workers = try retained.acquireClosed(
                allocator,
                context,
                protocol_state,
                closed.vus,
                stage_index,
                options.evidence.random_seed,
                &rep,
            );
            try runClosedStage(Binding, ctx, closed, stage_index, options.evidence.random_seed, workers, &rep);
        },
        .open_rate => |open| {
            const workers = try retained.acquireOpen(
                allocator,
                context,
                protocol_state,
                open.max_vus,
                stage_index,
                options.evidence.random_seed,
                &rep,
            );
            try runOpenStage(Binding, ctx, allocator, open, stage_index, options.evidence.random_seed, workers, &rep);
        },
    };

    // Tear down persistent workers (and any VuState-owned long-lived connections)
    // before snapshotting final live protocol gauges and process resources.
    retained.deinit(allocator, &rep);

    rep.finalize(
        protocol_state,
        options.thresholds,
        nowNs() -| run_started_ns,
        resource.delta(resources_before, resource.capture()),
    );
    return rep;
}

pub fn validateOptions(options: Options) !void {
    try options.evidence.validate();
    try plan.validate(options.plan, options.thresholds);
}

fn runClosedStage(
    comptime Binding: type,
    ctx: Binding.Context,
    options: Stage.ClosedVus,
    stage_index: usize,
    random_seed: u64,
    workers: *WorkerPool(Binding, ClosedSlot(Binding)),
    rep: *report_mod.Report,
) !void {
    const protocol_state = workers.slots[0].vu.protocolState();
    protocol_state.resetStagePeaks();
    for (workers.shards, workers.slots, 0..) |*shard, *slot, index| {
        shard.reset();
        slot.vu.resetForStage(shard, deriveVuSeed(random_seed, stage_index, index));
        slot.iterations_started = 0;
        slot.iterations_completed = 0;
        slot.iterations_failed = 0;
        slot.iterations_canceled = 0;
    }

    var barrier: StageBarrier = .{ .total = options.vus };
    for (workers.slots) |*slot| slot.barrier = &barrier;

    var group: zio.Group = .init;
    defer group.cancel();
    for (workers.slots) |*slot| try group.spawn(ClosedWorker(Binding).run, .{ ctx, slot });
    try barrier.all_ready.wait();
    barrier.deadline_ns = nowNs() +| options.duration.toNanoseconds();
    barrier.start.set();
    zio.sleep(options.duration) catch |err| {
        group.cancel();
        return err;
    };
    group.cancel();

    if (options.measurement == .measured) workers.ran_measured = true;

    var stage_metrics = report_mod.StageMetrics.init(options.name, stage_index);
    errdefer stage_metrics.deinit(rep.allocator);
    stage_metrics.measurement = options.measurement;
    stage_metrics.load = .{ .closed_vus = .{ .vus = options.vus } };
    stage_metrics.duration_ns = options.duration.toNanoseconds();
    stage_metrics.peak_active_vus = options.vus;
    for (workers.slots) |slot| {
        stage_metrics.iterations_started += slot.iterations_started;
        stage_metrics.iterations_completed += slot.iterations_completed;
        stage_metrics.iterations_failed += slot.iterations_failed;
        stage_metrics.iterations_canceled += slot.iterations_canceled;
    }
    protocol_state.finishStage(&stage_metrics.websocket, &stage_metrics.tcp);
    try rep.recordStage(&stage_metrics, workers.shards, 0);
}

fn runOpenStage(
    comptime Binding: type,
    ctx: Binding.Context,
    allocator: std.mem.Allocator,
    options: Stage.OpenRate,
    stage_index: usize,
    random_seed: u64,
    workers: *WorkerPool(Binding, OpenSlot(Binding)),
    rep: *report_mod.Report,
) !void {
    const protocol_state = workers.slots[0].vu.protocolState();
    protocol_state.resetStagePeaks();

    const available_buffer = try allocator.alloc(u32, options.max_vus);
    defer allocator.free(available_buffer);
    var available = zio.Channel(u32).init(available_buffer);

    for (workers.shards, workers.slots, 0..) |*shard, *slot, index| {
        shard.reset();
        slot.vu.resetForStage(shard, deriveVuSeed(random_seed, stage_index, index));
        slot.wake.reset();
        slot.iterations_completed = 0;
        slot.iterations_failed = 0;
        slot.iterations_canceled = 0;
        available.trySend(@intCast(index)) catch unreachable;
    }

    var group: zio.Group = .init;
    defer group.cancel();
    var control: OpenStageControl = .{};

    // Spawn `max_vus` persistent worker coroutines once (zero per-arrival spawn overhead).
    for (workers.slots, 0..) |*slot, index| {
        try group.spawn(OpenWorker(Binding).run, .{
            ctx,
            slot,
            &available,
            @as(u32, @intCast(index)),
            &control,
        });
    }

    const duration_ns = options.duration.toNanoseconds();
    const schedule = try OpenRateSchedule.init(options.starts_per_second, duration_ns);
    var pacer = OpenRatePacer.init(schedule, nowNs(), duration_ns);
    var dropped_burst: u64 = 0;

    schedule_loop: while (pacer.hasRemaining()) {
        const planned_ns = pacer.nextPlannedNs();
        var current_ns = nowNs();
        if (current_ns < planned_ns) {
            const target_ns = @min(planned_ns, pacer.deadline_ns);
            if (current_ns < target_ns) try zio.sleep(.fromNanoseconds(target_ns - current_ns));
            current_ns = nowNs();
        }
        if (current_ns >= pacer.deadline_ns) break;

        var waited_for_vu = false;
        const vu_index = available.tryReceive() catch |err| switch (err) {
            error.WouldBlock => switch (options.late_policy) {
                .drop => {
                    pacer.recordDrop();
                    dropped_burst += 1;
                    if ((dropped_burst & 63) == 0) try zio.yield();
                    continue :schedule_loop;
                },
                .start_late => wait: {
                    waited_for_vu = true;
                    const wait_started_ns = nowNs();
                    if (wait_started_ns >= pacer.deadline_ns) break :schedule_loop;
                    const selected = try zio.select(.{
                        .available = available.asyncReceive(),
                        .deadline = zio.Timeout.fromNanoseconds(pacer.deadline_ns - wait_started_ns),
                    });
                    break :wait switch (selected) {
                        .available => |received| try received,
                        .deadline => break :schedule_loop,
                    };
                },
            },
            else => return err,
        };
        dropped_burst = 0;

        const actual_ns = if (waited_for_vu) nowNs() else current_ns;
        const queue_delay_us = pacer.recordStart(planned_ns, actual_ns, waited_for_vu) orelse {
            available.trySend(vu_index) catch unreachable;
            break;
        };
        const slot = &workers.slots[vu_index];
        slot.vu.shardPtr().recordQueueDelay(queue_delay_us);
        slot.wake.set();
    }

    pacer.finishAtDeadline();
    try sleepUntil(pacer.deadline_ns);
    control.stopping.store(true, .release);
    for (workers.slots) |*slot| slot.wake.set();
    group.cancel();

    if (options.measurement == .measured) workers.ran_measured = true;

    var accounted: u64 = 0;
    var stage_metrics = report_mod.StageMetrics.init(options.name, stage_index);
    errdefer stage_metrics.deinit(rep.allocator);
    stage_metrics.measurement = options.measurement;
    stage_metrics.load = .{ .open_rate = .{
        .starts_per_second = options.starts_per_second,
        .max_vus = options.max_vus,
        .late_policy = options.late_policy,
        .planned_starts = schedule.planned_starts,
        .actual_starts = pacer.actual_starts,
        .late_starts = pacer.late_starts,
        .dropped_starts = pacer.dropped_starts,
    } };
    stage_metrics.duration_ns = duration_ns;
    stage_metrics.peak_active_vus = control.peak.load(.acquire);
    stage_metrics.generator_saturated = pacer.saturated;
    stage_metrics.iterations_started = pacer.actual_starts;
    for (workers.slots) |slot| {
        accounted += slot.iterations_completed + slot.iterations_failed + slot.iterations_canceled;
        stage_metrics.iterations_completed += slot.iterations_completed;
        stage_metrics.iterations_failed += slot.iterations_failed;
        stage_metrics.iterations_canceled += slot.iterations_canceled;
    }
    const unentered = if (accounted < pacer.actual_starts) pacer.actual_starts - accounted else 0;
    protocol_state.finishStage(&stage_metrics.websocket, &stage_metrics.tcp);
    try rep.recordStage(&stage_metrics, workers.shards, unentered);
}

const IterationOutcome = enum { completed, failed, canceled };

fn runIteration(
    comptime Binding: type,
    ctx: Binding.Context,
    vu: *Vu,
    vu_state: *Binding.StateSlot,
) IterationOutcome {
    vu.resetIterationState();
    defer vu.iteration += 1;

    if (comptime Binding.has_vu_state) {
        if (vu_state.* == null) {
            vu_state.* = Binding.initVuState(ctx, vu) catch |err| {
                return if (vu.recordUnhandledError(err)) .canceled else .failed;
            };
        }
        Binding.invoke(ctx, vu, &vu_state.*.?) catch |err| {
            return if (vu.recordUnhandledError(err)) .canceled else .failed;
        };
    } else {
        Binding.invoke(ctx, vu, {}) catch |err| {
            return if (vu.recordUnhandledError(err)) .canceled else .failed;
        };
    }
    return .completed;
}

fn ClosedWorker(comptime Binding: type) type {
    return struct {
        fn run(ctx: Binding.Context, slot: *ClosedSlot(Binding)) void {
            const ready_before = slot.barrier.ready_count.fetchAdd(1, .acq_rel);
            if (ready_before + 1 == slot.barrier.total) slot.barrier.all_ready.set();
            slot.barrier.start.wait() catch return;
            while (nowNs() < slot.barrier.deadline_ns) {
                slot.iterations_started += 1;
                switch (runIteration(Binding, ctx, &slot.vu, &slot.vu_state)) {
                    .completed => slot.iterations_completed += 1,
                    .failed => slot.iterations_failed += 1,
                    .canceled => {
                        slot.iterations_canceled += 1;
                        return;
                    },
                }
            }
        }
    };
}

fn OpenWorker(comptime Binding: type) type {
    return struct {
        fn run(
            ctx: Binding.Context,
            slot: *OpenSlot(Binding),
            available: *zio.Channel(u32),
            vu_index: u32,
            control: *OpenStageControl,
        ) void {
            while (!control.stopping.load(.acquire)) {
                slot.wake.wait() catch return;
                if (control.stopping.load(.acquire)) return;
                slot.wake.reset();

                const current = control.active.fetchAdd(1, .acq_rel) + 1;
                var observed_peak = control.peak.load(.monotonic);
                while (current > observed_peak) {
                    observed_peak = control.peak.cmpxchgWeak(observed_peak, current, .acq_rel, .monotonic) orelse break;
                }

                const outcome = runIteration(Binding, ctx, &slot.vu, &slot.vu_state);
                _ = control.active.fetchSub(1, .acq_rel);
                switch (outcome) {
                    .completed => slot.iterations_completed += 1,
                    .failed => slot.iterations_failed += 1,
                    .canceled => {
                        slot.iterations_canceled += 1;
                        return;
                    },
                }
                if (control.stopping.load(.acquire)) return;
                available.trySend(vu_index) catch unreachable;
            }
        }
    };
}

fn ScenarioBinding(comptime T: type, comptime Ctx: type, comptime is_val: bool) type {
    if (!@hasDecl(T, "run")) @compileError("Scenario must declare pub fn run(...) !void");

    const has_state = @hasDecl(T, "VuState");
    const StateType = if (has_state) T.VuState else void;
    const StateSlotType = if (has_state) ?StateType else void;
    const StatePtr = if (has_state) *StateType else void;
    const has_ctx = Ctx != void;

    const run_fn_info = @typeInfo(@TypeOf(T.run)).@"fn";
    const expected_without_ctx: usize = if (has_state) 2 else 1;
    const expected_with_ctx: usize = expected_without_ctx + 1;
    const takes_self = has_ctx and run_fn_info.param_types.len == expected_with_ctx;
    if (run_fn_info.param_types.len != expected_without_ctx and !takes_self) {
        if (has_state) {
            @compileError("Scenario with VuState must declare run(*swoop.Vu, *VuState) !void or run(self, *swoop.Vu, *VuState) !void");
        } else {
            @compileError("Scenario.run must take (*swoop.Vu) !void or (self, *swoop.Vu) !void");
        }
    }

    return struct {
        pub const ScenarioType = T;
        pub const Context = Ctx;
        pub const is_value = is_val;
        pub const has_vu_state = has_state;
        pub const VuState = StateType;
        pub const StateSlot = StateSlotType;

        pub fn emptyStateSlot() StateSlotType {
            return if (comptime has_state) null else {};
        }

        pub fn initVuState(ctx: Ctx, vu: *Vu) !StateType {
            if (comptime !has_state) return {};
            if (comptime !@hasDecl(StateType, "init")) return .{};

            const init_info = @typeInfo(@TypeOf(StateType.init)).@"fn";
            const returns_error = @typeInfo(init_info.return_type.?) == .error_union;
            if (comptime init_info.param_types.len == 2 and has_ctx) {
                return if (comptime returns_error) try StateType.init(ctx, vu) else StateType.init(ctx, vu);
            } else if (comptime init_info.param_types.len == 1) {
                return if (comptime returns_error) try StateType.init(vu) else StateType.init(vu);
            } else {
                @compileError("VuState.init must take (*swoop.Vu) or (scenario_ctx, *swoop.Vu)");
            }
        }

        pub fn deinitVuState(state: *StateType, vu: *Vu) void {
            if (comptime !has_state) return;
            if (comptime !@hasDecl(StateType, "deinit")) return;

            const deinit_info = @typeInfo(@TypeOf(StateType.deinit)).@"fn";
            if (comptime deinit_info.param_types.len == 2) {
                state.deinit(vu);
            } else if (comptime deinit_info.param_types.len == 1) {
                state.deinit();
            } else {
                @compileError("VuState.deinit must take (*VuState) or (*VuState, *swoop.Vu)");
            }
        }

        pub fn invoke(ctx: Ctx, vu: *Vu, state: StatePtr) !void {
            if (comptime has_state) {
                if (comptime takes_self) {
                    return T.run(ctx, vu, state);
                } else {
                    return T.run(vu, state);
                }
            } else {
                if (comptime takes_self) {
                    return T.run(ctx, vu);
                } else {
                    return T.run(vu);
                }
            }
        }
    };
}

fn StatelessBinding(comptime T: type) type {
    return ScenarioBinding(T, void, false);
}

fn StatefulBinding(comptime Arg: type) type {
    const arg_info = @typeInfo(Arg);
    const is_val = switch (arg_info) {
        .pointer => |p| blk: {
            if (p.size != .one) @compileError("Scenario pointer must be a single-item pointer");
            break :blk false;
        },
        .@"struct" => true,
        else => @compileError("Scenario must be a struct type, struct value, or pointer to a struct"),
    };
    const T = if (is_val) Arg else arg_info.pointer.child;
    const Ctx = if (is_val) *T else Arg;
    return ScenarioBinding(T, Ctx, is_val);
}

fn deriveVuSeed(run_seed: u64, stage_index: usize, vu_index: usize) u64 {
    var mixer = std.Random.SplitMix64.init(run_seed);
    mixer.s +%= @as(u64, @intCast(stage_index)) *% 0x9e3779b97f4a7c15;
    mixer.s +%= @as(u64, @intCast(vu_index)) *% 0xbf58476d1ce4e5b9;
    return mixer.next();
}

fn sleepUntil(deadline_ns: u64) !void {
    const current_ns = nowNs();
    if (current_ns < deadline_ns) try zio.sleep(.fromNanoseconds(deadline_ns - current_ns));
}

fn nowNs() u64 {
    return zio.Timestamp.now(.monotonic).toNanoseconds();
}

test "deterministic OpenRatePacer enforces arrival conservation, jitter tolerance, and saturation" {
    const start_ns: u64 = 1_000_000_000;
    const dur_ns: u64 = 50 * std.time.ns_per_ms;
    const schedule = try OpenRateSchedule.init(100, dur_ns); // 5 planned starts at 0,10,20,30,40ms

    // 1. Sub-ms jitter stays healthy and delivers every planned start.
    var healthy = OpenRatePacer.init(schedule, start_ns, dur_ns);
    while (healthy.hasRemaining()) {
        const planned = healthy.nextPlannedNs();
        const delay_us = healthy.recordStart(planned, planned + 250 * std.time.ns_per_us, false).?;
        try std.testing.expectEqual(@as(u64, 250), delay_us);
    }
    healthy.finishAtDeadline();
    try std.testing.expectEqual(@as(u64, 5), healthy.actual_starts);
    try std.testing.expectEqual(@as(u64, 0), healthy.late_starts);
    try std.testing.expectEqual(@as(u64, 0), healthy.dropped_starts);
    try std.testing.expect(!healthy.saturated);

    // 2. VU exhaustion drops + deadline truncation strictly conserve planned == actual + dropped.
    var saturated = OpenRatePacer.init(schedule, start_ns, dur_ns);
    _ = saturated.recordStart(saturated.nextPlannedNs(), start_ns, false).?;
    saturated.recordDrop(); // index 1 dropped
    _ = saturated.recordStart(saturated.nextPlannedNs(), start_ns + 25 * std.time.ns_per_ms, true).?; // waited for VU
    try std.testing.expectEqual(@as(?u64, null), saturated.recordStart(saturated.nextPlannedNs(), start_ns + dur_ns, false));
    saturated.finishAtDeadline();
    try std.testing.expectEqual(schedule.planned_starts, saturated.actual_starts + saturated.dropped_starts);
    try std.testing.expectEqual(@as(u64, 2), saturated.actual_starts);
    try std.testing.expectEqual(@as(u64, 1), saturated.late_starts);
    try std.testing.expectEqual(@as(u64, 3), saturated.dropped_starts);
    try std.testing.expect(saturated.saturated);
}
