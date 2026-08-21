const std = @import("std");
const zio = @import("zio");
const metrics = @import("metrics.zig");
const threshold = @import("threshold.zig");
const Vu = @import("vu.zig").Vu;
const limits = @import("limits.zig");
const http = @import("http.zig");
const evidence = @import("evidence.zig");
const resource = @import("resource.zig");

pub const Options = struct {
    plan: Plan,
    thresholds: []const threshold.Threshold = &.{},
    evidence: evidence.Input = .{},
    output_format: OutputFormat = .text,
};

pub const OutputFormat = enum {
    text,
    json,
};

pub const Plan = struct {
    stages: []const Stage,
};

pub const Stage = union(enum) {
    closed_vus: ClosedVus,
    open_rate: OpenRate,

    pub const LatePolicy = enum {
        drop,
        start_late,
    };

    pub const Measurement = metrics.StageMeasurement;

    pub const ClosedVus = struct {
        name: []const u8 = "",
        measurement: Measurement = .measured,
        vus: u32,
        duration: zio.Duration,
    };

    pub const OpenRate = struct {
        name: []const u8 = "",
        measurement: Measurement = .measured,
        starts_per_second: u64,
        duration: zio.Duration,
        max_vus: u32,
        late_policy: LatePolicy = .drop,
    };
};

pub const OpenRateSchedule = struct {
    rate: u64,
    planned_starts: u64,

    pub fn init(starts_per_second: u64, duration_ns: u64) !OpenRateSchedule {
        if (starts_per_second == 0) return error.InvalidRate;
        if (duration_ns == 0) return error.InvalidDuration;

        const numerator = @as(u128, duration_ns) * @as(u128, starts_per_second);
        const second_ns: u128 = std.time.ns_per_s;
        const planned = numerator / second_ns + @intFromBool(numerator % second_ns != 0);
        if (planned > std.math.maxInt(u64)) return error.InvalidRate;
        return .{
            .rate = starts_per_second,
            .planned_starts = @intCast(planned),
        };
    }

    pub fn offsetNs(self: OpenRateSchedule, index: u64) u64 {
        const numerator = @as(u128, index) * @as(u128, std.time.ns_per_s);
        return @intCast(numerator / self.rate);
    }
};

pub const RunResult = struct {
    report: metrics.Report = .{},
    iterations_started: u64 = 0,
    iterations_completed: u64 = 0,
    iterations_failed: u64 = 0,
    iterations_canceled: u64 = 0,
    peak_active_vus: u32 = 0,
    planned_starts: u64 = 0,
    actual_starts: u64 = 0,
    late_starts: u64 = 0,
    dropped_starts: u64 = 0,
    generator_saturated: bool = false,
    duration_ns: u64 = 0,
    load_duration_ns: u64 = 0,
};

const WorkerContext = struct {
    vu: Vu,
    barrier: *StageBarrier,
    iterations_started: u64 = 0,
    iterations_completed: u64 = 0,
    iterations_failed: u64 = 0,
    iterations_canceled: u64 = 0,
};

/// Closed-loop stages commonly use a warmup immediately followed by a measured
/// stage. Keeping these workers alive preserves per-VU protocol state, notably
/// HTTP keep-alive connections, so warmup actually warms the measured workload.
const ClosedWorkers = struct {
    shards: []metrics.Shard,
    contexts: []WorkerContext,

    fn init(
        allocator: std.mem.Allocator,
        environment: *http.Environment,
        protocol_state: *metrics.ProtocolState,
        vus: u32,
        stage_index: usize,
        random_seed: u64,
    ) !ClosedWorkers {
        const shards = try allocator.alloc(metrics.Shard, vus);
        errdefer allocator.free(shards);
        const contexts = try allocator.alloc(WorkerContext, vus);
        errdefer allocator.free(contexts);
        for (shards, contexts, 0..) |*shard, *context, index| {
            shard.* = .{};
            context.* = .{
                .vu = .initSeeded(
                    environment,
                    protocol_state,
                    @intCast(index),
                    shard,
                    deriveVuSeed(random_seed, stage_index, index),
                ),
                .barrier = undefined,
            };
        }
        return .{ .shards = shards, .contexts = contexts };
    }

    fn deinit(self: *ClosedWorkers, allocator: std.mem.Allocator) void {
        for (self.contexts) |*context| context.vu.deinit();
        allocator.free(self.contexts);
        allocator.free(self.shards);
        self.* = undefined;
    }
};

const OpenWorkerContext = struct {
    vu: Vu,
    iterations_completed: u64 = 0,
    iterations_failed: u64 = 0,
    iterations_canceled: u64 = 0,
};

const StageBarrier = struct {
    total: u32,
    ready_count: std.atomic.Value(u32) = .init(0),
    all_ready: zio.ResetEvent = .init,
    start: zio.ResetEvent = .init,
    deadline_ns: u64 = 0,
};

pub fn run(comptime Scenario: type, allocator: std.mem.Allocator, io: std.Io) !RunResult {
    comptime validateScenario(Scenario);
    return runWithOptions(Scenario, allocator, io, Scenario.options);
}

pub fn runWithOptions(comptime Scenario: type, allocator: std.mem.Allocator, io: std.Io, options: Options) !RunResult {
    comptime validateScenario(Scenario);
    try validateOptions(options);

    const resources_before = resource.capture();
    var environment = try http.Environment.initSystem(allocator, io);
    defer environment.deinit();
    var protocol_state: metrics.ProtocolState = .{};
    return runWithEnvironment(Scenario, allocator, &environment, &protocol_state, options, resources_before);
}

fn runWithEnvironment(
    comptime Scenario: type,
    allocator: std.mem.Allocator,
    environment: *http.Environment,
    protocol_state: *metrics.ProtocolState,
    options: Options,
    resources_before: resource.Snapshot,
) !RunResult {
    var result: RunResult = .{};
    const scenario_name = if (options.evidence.scenario_name.len == 0)
        @typeName(Scenario)
    else
        options.evidence.scenario_name;
    result.report.metadata = .init(scenario_name, options.evidence, evidence.configurationHash(options));
    result.report.saturation.target = options.evidence.target_saturation;
    result.report.saturation.network = options.evidence.network_saturation;
    const run_started_ns = nowNs();
    var retained_closed_workers: ?ClosedWorkers = null;
    defer if (retained_closed_workers) |*workers| workers.deinit(allocator);
    for (options.plan.stages, 0..) |stage, stage_index| switch (stage) {
        .closed_vus => |closed| {
            if (retained_closed_workers) |*workers| {
                if (workers.contexts.len != closed.vus) {
                    workers.deinit(allocator);
                    retained_closed_workers = null;
                }
            }
            if (retained_closed_workers == null) {
                retained_closed_workers = try .init(
                    allocator,
                    environment,
                    protocol_state,
                    closed.vus,
                    stage_index,
                    options.evidence.random_seed,
                );
            }
            try runClosedStage(Scenario, closed, stage_index, retained_closed_workers.?, &result);
        },
        .open_rate => |open| {
            if (retained_closed_workers) |*workers| workers.deinit(allocator);
            retained_closed_workers = null;
            try runOpenStage(Scenario, allocator, environment, protocol_state, open, stage_index, options.evidence.random_seed, &result);
        },
    };
    result.duration_ns = nowNs() -| run_started_ns;
    result.report.wall_duration_ns = result.duration_ns;
    result.report.finishProtocols(protocol_state);
    result.report.evaluateThresholds(options.thresholds);
    result.report.finalizeConclusion();
    result.report.resources = resource.delta(resources_before, resource.capture());
    return result;
}

pub fn validateOptions(options: Options) !void {
    try options.evidence.validate();
    if (options.plan.stages.len == 0) return error.EmptyPlan;
    if (options.plan.stages.len > limits.max_stages) return error.TooManyStages;
    if (options.thresholds.len > limits.max_thresholds) return error.TooManyThresholds;
    var total_planned_starts: u64 = 0;
    var has_open_rate = false;
    for (options.plan.stages) |stage| switch (stage) {
        .closed_vus => |closed| {
            const duration_ns = closed.duration.toNanoseconds();
            if (closed.vus == 0) return error.InvalidVus;
            if (closed.name.len > limits.max_metric_name_bytes) return error.InvalidStageName;
            if (duration_ns == 0) return error.InvalidDuration;
        },
        .open_rate => |open| {
            has_open_rate = true;
            const duration_ns = open.duration.toNanoseconds();
            if (open.max_vus == 0) return error.InvalidVus;
            if (open.name.len > limits.max_metric_name_bytes) return error.InvalidStageName;
            const schedule = try OpenRateSchedule.init(open.starts_per_second, duration_ns);
            total_planned_starts = std.math.add(u64, total_planned_starts, schedule.planned_starts) catch return error.InvalidRate;
        },
    };
    for (options.thresholds) |condition| {
        try condition.validate();
        const scope = condition.scope();
        const scoped_stage = if (scope.stage) |stage_name|
            findStage(options.plan.stages, stage_name) orelse return error.UnknownThresholdStage
        else
            null;
        switch (condition) {
            .actual_start_ratio => {
                if (scoped_stage) |stage| switch (stage.*) {
                    .open_rate => {},
                    .closed_vus => return error.ThresholdRequiresOpenRate,
                } else if (!has_open_rate) return error.ThresholdRequiresOpenRate;
            },
            else => {},
        }
    }
}

fn findStage(stages: []const Stage, name: []const u8) ?*const Stage {
    for (stages, 0..) |*stage, index| {
        const configured_name = switch (stage.*) {
            .closed_vus => |closed| closed.name,
            .open_rate => |open| open.name,
        };
        if (configured_name.len != 0) {
            if (std.mem.eql(u8, configured_name, name)) return stage;
            continue;
        }
        var generated: [limits.max_metric_name_bytes]u8 = undefined;
        const generated_name = std.fmt.bufPrint(&generated, "stage-{d}", .{index + 1}) catch unreachable;
        if (std.mem.eql(u8, generated_name, name)) return stage;
    }
    return null;
}

fn runClosedStage(
    comptime Scenario: type,
    options: Stage.ClosedVus,
    stage_index: usize,
    workers: ClosedWorkers,
    result: *RunResult,
) !void {
    const protocol_state = workers.contexts[0].vu.protocol_state;
    protocol_state.resetStagePeaks();
    for (workers.shards, workers.contexts) |*shard, *context| {
        shard.* = .{};
        context.vu.shard = shard;
        context.iterations_started = 0;
        context.iterations_completed = 0;
        context.iterations_failed = 0;
        context.iterations_canceled = 0;
    }

    var barrier: StageBarrier = .{ .total = options.vus };
    for (workers.contexts) |*context| context.barrier = &barrier;

    var group: zio.Group = .init;
    defer group.cancel();
    for (workers.contexts) |*context| try group.spawn(Worker(Scenario).run, .{context});
    try barrier.all_ready.wait();
    barrier.deadline_ns = nowNs() +| options.duration.toNanoseconds();
    barrier.start.set();
    zio.sleep(options.duration) catch |err| {
        group.cancel();
        return err;
    };
    group.cancel();
    if (group.hasFailed()) return error.WorkerFailed;

    result.load_duration_ns += options.duration.toNanoseconds();
    result.peak_active_vus = @max(result.peak_active_vus, options.vus);
    var stage_metrics = metrics.StageMetrics.init(options.name, stage_index);
    stage_metrics.measurement = options.measurement;
    stage_metrics.load_model = .closed_vus;
    stage_metrics.duration_ns = options.duration.toNanoseconds();
    stage_metrics.configured_vus = options.vus;
    stage_metrics.peak_active_vus = options.vus;
    for (workers.contexts, workers.shards) |context, *shard| {
        result.iterations_started += context.iterations_started;
        result.iterations_completed += context.iterations_completed;
        result.iterations_failed += context.iterations_failed;
        result.iterations_canceled += context.iterations_canceled;
        stage_metrics.iterations_started += context.iterations_started;
        stage_metrics.iterations_completed += context.iterations_completed;
        stage_metrics.iterations_failed += context.iterations_failed;
        stage_metrics.iterations_canceled += context.iterations_canceled;
        stage_metrics.mergeShard(shard);
        if (options.measurement == .measured) result.report.mergeShard(shard);
    }
    protocol_state.finishStage(&stage_metrics.websocket, &stage_metrics.tcp);
    result.report.appendStage(&stage_metrics);
}

fn runOpenStage(
    comptime Scenario: type,
    allocator: std.mem.Allocator,
    environment: *http.Environment,
    protocol_state: *metrics.ProtocolState,
    options: Stage.OpenRate,
    stage_index: usize,
    random_seed: u64,
    result: *RunResult,
) !void {
    protocol_state.resetStagePeaks();
    const shards = try allocator.alloc(metrics.Shard, options.max_vus);
    defer allocator.free(shards);
    const contexts = try allocator.alloc(OpenWorkerContext, options.max_vus);
    defer allocator.free(contexts);
    const available_buffer = try allocator.alloc(u32, options.max_vus);
    defer allocator.free(available_buffer);

    var available = zio.Channel(u32).init(available_buffer);
    for (shards, contexts, 0..) |*shard, *context, index| {
        shard.* = .{};
        context.* = .{ .vu = .initSeeded(
            environment,
            protocol_state,
            @intCast(index),
            shard,
            deriveVuSeed(random_seed, stage_index, index),
        ) };
        available.trySend(@intCast(index)) catch unreachable;
    }
    defer for (contexts) |*context| context.vu.deinit();

    var group: zio.Group = .init;
    defer group.cancel();
    var active: std.atomic.Value(u32) = .init(0);
    var peak: std.atomic.Value(u32) = .init(0);

    const duration_ns = options.duration.toNanoseconds();
    const schedule = try OpenRateSchedule.init(options.starts_per_second, duration_ns);
    const started_ns = nowNs();
    const deadline_ns = started_ns +| duration_ns;
    const interval_ns = @max(@as(u64, 1), schedule.offsetNs(1));
    var actual_starts: u64 = 0;
    var late_starts: u64 = 0;
    var dropped_starts: u64 = 0;
    var saturated = false;
    var index: u64 = 0;

    schedule_loop: while (index < schedule.planned_starts) {
        const planned_ns = started_ns +| schedule.offsetNs(index);
        try sleepUntil(@min(planned_ns, deadline_ns));
        if (nowNs() >= deadline_ns) break;

        const vu_index = available.tryReceive() catch |err| switch (err) {
            error.WouldBlock => switch (options.late_policy) {
                .drop => {
                    dropped_starts += 1;
                    saturated = true;
                    index += 1;
                    continue :schedule_loop;
                },
                .start_late => wait: {
                    saturated = true;
                    const wait_started_ns = nowNs();
                    if (wait_started_ns >= deadline_ns) break :schedule_loop;
                    const selected = try zio.select(.{
                        .available = available.asyncReceive(),
                        .deadline = zio.Timeout.fromNanoseconds(deadline_ns - wait_started_ns),
                    });
                    break :wait switch (selected) {
                        .available => |received| try received,
                        .deadline => break :schedule_loop,
                    };
                },
            },
            else => return err,
        };

        const actual_ns = nowNs();
        if (actual_ns >= deadline_ns) {
            available.trySend(vu_index) catch unreachable;
            break;
        }
        const queue_delay_ns = actual_ns -| planned_ns;
        const context = &contexts[vu_index];
        context.vu.shard.recordQueueDelay(queue_delay_ns / std.time.ns_per_us);
        if (queue_delay_ns > 0) late_starts += 1;
        if (queue_delay_ns >= interval_ns) saturated = true;

        group.spawn(OpenWorker(Scenario).run, .{
            context,
            &available,
            vu_index,
            &active,
            &peak,
        }) catch |err| {
            available.trySend(vu_index) catch unreachable;
            return err;
        };
        actual_starts += 1;
        index += 1;
    }

    if (index < schedule.planned_starts) {
        dropped_starts += schedule.planned_starts - index;
        saturated = true;
    }
    try sleepUntil(deadline_ns);
    group.cancel();
    if (group.hasFailed()) return error.WorkerFailed;

    result.load_duration_ns += duration_ns;
    result.planned_starts += schedule.planned_starts;
    result.actual_starts += actual_starts;
    result.late_starts += late_starts;
    result.dropped_starts += dropped_starts;
    result.generator_saturated = result.generator_saturated or saturated;
    result.peak_active_vus = @max(result.peak_active_vus, peak.load(.acquire));
    result.iterations_started += actual_starts;

    var accounted: u64 = 0;
    var stage_metrics = metrics.StageMetrics.init(options.name, stage_index);
    stage_metrics.measurement = options.measurement;
    stage_metrics.load_model = .open_rate;
    stage_metrics.late_policy = switch (options.late_policy) {
        .drop => .drop,
        .start_late => .start_late,
    };
    stage_metrics.duration_ns = duration_ns;
    stage_metrics.configured_rate = options.starts_per_second;
    stage_metrics.configured_max_vus = options.max_vus;
    stage_metrics.peak_active_vus = peak.load(.acquire);
    stage_metrics.planned_starts = schedule.planned_starts;
    stage_metrics.actual_starts = actual_starts;
    stage_metrics.late_starts = late_starts;
    stage_metrics.dropped_starts = dropped_starts;
    stage_metrics.generator_saturated = saturated;
    stage_metrics.iterations_started = actual_starts;
    for (contexts, shards) |context, *shard| {
        result.iterations_completed += context.iterations_completed;
        result.iterations_failed += context.iterations_failed;
        result.iterations_canceled += context.iterations_canceled;
        accounted += context.iterations_completed + context.iterations_failed + context.iterations_canceled;
        stage_metrics.iterations_completed += context.iterations_completed;
        stage_metrics.iterations_failed += context.iterations_failed;
        stage_metrics.iterations_canceled += context.iterations_canceled;
        stage_metrics.mergeShard(shard);
        if (options.measurement == .measured) result.report.mergeShard(shard);
    }
    if (accounted < actual_starts) {
        const unentered = actual_starts - accounted;
        result.iterations_canceled += unentered;
        stage_metrics.iterations_canceled += unentered;
    }
    protocol_state.finishStage(&stage_metrics.websocket, &stage_metrics.tcp);
    result.report.appendStage(&stage_metrics);
}

fn deriveVuSeed(run_seed: u64, stage_index: usize, vu_index: usize) u64 {
    var mixer = std.Random.SplitMix64.init(run_seed);
    mixer.s +%= @as(u64, @intCast(stage_index)) *% 0x9e3779b97f4a7c15;
    mixer.s +%= @as(u64, @intCast(vu_index)) *% 0xbf58476d1ce4e5b9;
    return mixer.next();
}

fn OpenWorker(comptime Scenario: type) type {
    return struct {
        fn run(
            context: *OpenWorkerContext,
            available: *zio.Channel(u32),
            vu_index: u32,
            active: *std.atomic.Value(u32),
            peak: *std.atomic.Value(u32),
        ) void {
            defer available.trySend(vu_index) catch unreachable;
            const current = active.fetchAdd(1, .acq_rel) + 1;
            defer _ = active.fetchSub(1, .acq_rel);
            var observed_peak = peak.load(.monotonic);
            while (current > observed_peak) {
                observed_peak = peak.cmpxchgWeak(observed_peak, current, .acq_rel, .monotonic) orelse break;
            }

            context.vu.failure_recorded = false;
            Scenario.run(&context.vu) catch |err| {
                if (err == error.Canceled) {
                    context.iterations_canceled += 1;
                    if (!context.vu.failure_recorded) {
                        context.vu.shard.recordCanceled(@errorName(err));
                    }
                } else {
                    context.iterations_failed += 1;
                    if (!context.vu.failure_recorded) {
                        context.vu.shard.recordFailure(0, .scenario, @errorName(err));
                    }
                }
                context.vu.iteration += 1;
                return;
            };
            context.iterations_completed += 1;
            context.vu.iteration += 1;
        }
    };
}

fn sleepUntil(deadline_ns: u64) !void {
    const current_ns = nowNs();
    if (current_ns < deadline_ns) try zio.sleep(.fromNanoseconds(deadline_ns - current_ns));
}

fn Worker(comptime Scenario: type) type {
    return struct {
        fn run(context: *WorkerContext) void {
            const ready_before = context.barrier.ready_count.fetchAdd(1, .acq_rel);
            if (ready_before + 1 == context.barrier.total) context.barrier.all_ready.set();
            context.barrier.start.wait() catch return;
            while (nowNs() < context.barrier.deadline_ns) {
                context.iterations_started += 1;
                context.vu.failure_recorded = false;
                Scenario.run(&context.vu) catch |err| {
                    if (err == error.Canceled) {
                        context.iterations_canceled += 1;
                        if (!context.vu.failure_recorded) {
                            context.vu.shard.recordCanceled(@errorName(err));
                        }
                        context.vu.iteration += 1;
                        return;
                    }
                    context.iterations_failed += 1;
                    if (!context.vu.failure_recorded) {
                        context.vu.shard.recordFailure(0, .scenario, @errorName(err));
                    }
                    context.vu.iteration += 1;
                    continue;
                };
                context.iterations_completed += 1;
                context.vu.iteration += 1;
            }
        }
    };
}

fn validateScenario(comptime Scenario: type) void {
    if (!@hasDecl(Scenario, "options")) @compileError("Scenario must declare options: swoop.Options");
    if (!@hasDecl(Scenario, "run")) @compileError("Scenario must declare run(*swoop.Vu) !void");
    _ = @as(Options, Scenario.options);
}

fn nowNs() u64 {
    return zio.Timestamp.now(.monotonic).toNanoseconds();
}
