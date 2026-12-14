//! Offline run aggregation, stage summaries, threshold evaluation, and verdict
//! synthesis. Strictly acyclic: owns aggregation and conclusion logic with zero
//! dependency on `format.zig` or protocol modules.

const std = @import("std");
const limits = @import("limits.zig");
const plan = @import("plan.zig");
const telemetry = @import("telemetry.zig");
const threshold = @import("threshold.zig");
const evidence = @import("evidence.zig");
const resource = @import("resource.zig");

pub const StageMeasurement = plan.StageMeasurement;
pub const LatePolicy = plan.LatePolicy;

pub const Verdict = enum {
    pass,
    fail,
    inconclusive,
};

pub const Saturation = struct {
    generator: evidence.SaturationEvidence = .not_detected,
    target: evidence.SaturationEvidence = .unknown,
    network: evidence.SaturationEvidence = .unknown,
};

pub const Conclusion = struct {
    workload_delivered: bool = false,
    generator_healthy: bool = false,
    thresholds_configured: bool = false,
    thresholds_passed: bool = true,
    evidence_complete: bool = false,
    verdict: Verdict = .inconclusive,
};

pub const StageMetrics = struct {
    pub const ClosedLoad = struct {
        vus: u32 = 0,
    };

    pub const OpenLoad = struct {
        starts_per_second: u64 = 0,
        max_vus: u32 = 0,
        late_policy: LatePolicy = .drop,
        planned_starts: u64 = 0,
        actual_starts: u64 = 0,
        late_starts: u64 = 0,
        dropped_starts: u64 = 0,
        queue_delay: telemetry.CompactHistogram = .{},
    };

    pub const Load = union(enum) {
        closed_vus: ClosedLoad,
        open_rate: OpenLoad,
    };

    name: [limits.max_metric_name_bytes]u8 = @splat(0),
    name_len: u8 = 0,
    measurement: StageMeasurement = .measured,
    load: Load = .{ .closed_vus = .{} },
    duration_ns: u64 = 0,
    started: u64 = 0,
    succeeded: u64 = 0,
    failed: u64 = 0,
    canceled: u64 = 0,
    bytes_sent: u64 = 0,
    bytes_received: u64 = 0,
    iterations_started: u64 = 0,
    iterations_completed: u64 = 0,
    iterations_failed: u64 = 0,
    iterations_canceled: u64 = 0,
    peak_active_vus: u32 = 0,
    generator_saturated: bool = false,
    latency: telemetry.CompactHistogram = .{},
    error_samples: [telemetry.Shard.max_error_samples]telemetry.ErrorSample = @splat(.{}),
    error_sample_count: usize = 0,
    transactions: telemetry.TransactionTable = .{},
    websocket: telemetry.WebSocketMetrics = .{},
    tcp: telemetry.TcpMetrics = .{},

    pub fn init(name: []const u8, index: usize) StageMetrics {
        var result: StageMetrics = .{};
        if (name.len == 0) {
            var generated: [limits.max_metric_name_bytes]u8 = undefined;
            const value = std.fmt.bufPrint(&generated, "stage-{d}", .{index + 1}) catch unreachable;
            result.setName(value);
        } else {
            result.setName(name);
        }
        return result;
    }

    pub fn deinit(self: *StageMetrics, allocator: std.mem.Allocator) void {
        self.transactions.deinit(allocator);
        self.* = undefined;
    }

    pub fn nameSlice(self: *const StageMetrics) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn mergeShard(self: *StageMetrics, allocator: std.mem.Allocator, shard: *const telemetry.Shard) void {
        self.started += shard.started;
        self.succeeded += shard.succeeded;
        self.failed += shard.failed;
        self.canceled += shard.canceled;
        self.bytes_sent += shard.bytes_sent;
        self.bytes_received += shard.bytes_received;
        self.websocket.merge(&shard.websocket);
        self.tcp.merge(&shard.tcp);
        self.latency.mergeFull(&shard.latency);
        switch (self.load) {
            .open_rate => |*open| if (shard.queue_delay) |q| open.queue_delay.mergeFull(q),
            .closed_vus => {},
        }
        self.transactions.mergeTable(allocator, &shard.transactions);
        for (shard.errorSamples()) |sample| {
            if (self.error_sample_count == self.error_samples.len) break;
            self.error_samples[self.error_sample_count] = sample;
            self.error_sample_count += 1;
        }
    }

    pub fn findTransaction(self: *const StageMetrics, name: []const u8) ?*const telemetry.TransactionMetrics {
        return self.transactions.find(name);
    }

    fn setName(self: *StageMetrics, name: []const u8) void {
        std.debug.assert(name.len <= self.name.len);
        @memcpy(self.name[0..name.len], name);
        self.name_len = @intCast(name.len);
    }
};

pub const Report = struct {
    allocator: std.mem.Allocator,
    metadata: evidence.Metadata = .{},
    resources: resource.Snapshot = .{},
    saturation: Saturation = .{},
    conclusion: Conclusion = .{},
    started: u64 = 0,
    succeeded: u64 = 0,
    failed: u64 = 0,
    canceled: u64 = 0,
    bytes_sent: u64 = 0,
    bytes_received: u64 = 0,
    duration_ns: u64 = 0,
    wall_duration_ns: u64 = 0,
    iterations_started: u64 = 0,
    iterations_completed: u64 = 0,
    iterations_failed: u64 = 0,
    iterations_canceled: u64 = 0,
    peak_active_vus: u32 = 0,
    planned_starts: u64 = 0,
    actual_starts: u64 = 0,
    late_starts: u64 = 0,
    dropped_starts: u64 = 0,
    threshold_failure_count: usize = 0,
    threshold_results: [limits.max_thresholds]threshold.Result = @splat(.{}),
    threshold_result_count: usize = 0,
    latency: telemetry.HdrHistogram = .{},
    queue_delay: ?*telemetry.HdrHistogram = null,
    queue_delay_dropped: u64 = 0,
    error_samples: [telemetry.Shard.max_error_samples]telemetry.ErrorSample = @splat(.{}),
    error_sample_count: usize = 0,
    transactions: telemetry.TransactionTable = .{},
    stages: std.ArrayList(StageMetrics) = .empty,
    websocket: telemetry.WebSocketMetrics = .{},
    tcp: telemetry.TcpMetrics = .{},

    pub fn init(allocator: std.mem.Allocator) Report {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Report) void {
        for (self.stages.items) |*stage| stage.deinit(self.allocator);
        self.stages.deinit(self.allocator);
        self.transactions.deinit(self.allocator);
        if (self.queue_delay) |q| self.allocator.destroy(q);
        self.* = undefined;
    }

    /// Single-source threshold verdict query.
    pub fn thresholdsPassed(self: *const Report) bool {
        return self.conclusion.thresholds_passed;
    }

    /// Single-source generator saturation query.
    pub fn generatorSaturated(self: *const Report) bool {
        return self.saturation.generator == .detected;
    }

    /// Aggregates a completed stage's shards into `stage_metrics`, updates
    /// top-level run aggregates when `stage_metrics.measurement == .measured`,
    /// and appends the stage to the report.
    pub fn recordStage(
        self: *Report,
        stage_metrics: *StageMetrics,
        shards: []const telemetry.Shard,
        unentered_cancels: u64,
    ) !void {
        for (shards) |*shard| {
            stage_metrics.mergeShard(self.allocator, shard);
            if (stage_metrics.measurement == .measured) self.mergeShard(shard);
        }
        if (unentered_cancels > 0) {
            stage_metrics.iterations_canceled += unentered_cancels;
            stage_metrics.started += unentered_cancels;
            stage_metrics.canceled += unentered_cancels;
            if (stage_metrics.measurement == .measured) {
                self.started += unentered_cancels;
                self.canceled += unentered_cancels;
            }
        }
        try self.appendStage(stage_metrics.*);
        stage_metrics.transactions = .{};
    }

    /// Records connection close counts produced while tearing down persistent
    /// `VuState` sessions after measured stages complete.
    pub fn recordTeardownCloses(self: *Report, ws_closed: u64, tcp_closed: u64) void {
        self.websocket.connections_closed += ws_closed;
        self.tcp.connections_closed += tcp_closed;
    }

    /// Single-entry report finalization enforcing the exact post-run sequence:
    /// protocol gauge snapshot -> threshold evaluation -> verdict synthesis.
    pub fn finalize(
        self: *Report,
        protocol_state: *const telemetry.ProtocolState,
        thresholds: []const threshold.Threshold,
        wall_duration_ns: u64,
        resources: resource.Snapshot,
    ) void {
        self.wall_duration_ns = wall_duration_ns;
        self.resources = resources;
        self.finishProtocols(protocol_state);
        self.evaluateThresholds(thresholds);
        self.finalizeConclusion();
    }

    pub fn mergeShard(self: *Report, shard: *const telemetry.Shard) void {
        self.started += shard.started;
        self.succeeded += shard.succeeded;
        self.failed += shard.failed;
        self.canceled += shard.canceled;
        self.bytes_sent += shard.bytes_sent;
        self.bytes_received += shard.bytes_received;
        self.websocket.merge(&shard.websocket);
        self.tcp.merge(&shard.tcp);
        self.latency.merge(&shard.latency);
        self.queue_delay_dropped += shard.queue_delay_dropped;
        if (shard.queue_delay) |q| self.mergeQueueDelay(q);
        self.transactions.mergeTable(self.allocator, &shard.transactions);
        for (shard.errorSamples()) |sample| {
            if (self.error_sample_count == self.error_samples.len) break;
            self.error_samples[self.error_sample_count] = sample;
            self.error_sample_count += 1;
        }
    }

    pub fn mergeQueueDelay(self: *Report, source: *const telemetry.HdrHistogram) void {
        if (source.total_count == 0) return;
        const dest = self.queue_delay orelse blk: {
            const allocated = self.allocator.create(telemetry.HdrHistogram) catch {
                self.queue_delay_dropped += source.total_count;
                return;
            };
            allocated.* = .{};
            self.queue_delay = allocated;
            break :blk allocated;
        };
        dest.merge(source);
    }

    pub fn queueDelayCount(self: *const Report) u64 {
        return if (self.queue_delay) |q| q.total_count else 0;
    }

    pub fn findTransaction(self: *const Report, name: []const u8) ?*const telemetry.TransactionMetrics {
        return self.transactions.find(name);
    }

    pub fn finishProtocols(self: *Report, state: *const telemetry.ProtocolState) void {
        self.websocket.active_connections = state.websocket_active.load(.acquire);
        self.websocket.peak_active_connections = @max(
            self.websocket.peak_active_connections,
            state.websocket_peak.load(.acquire),
        );
        self.tcp.active_connections = state.tcp_active.load(.acquire);
        self.tcp.peak_active_connections = @max(
            self.tcp.peak_active_connections,
            state.tcp_peak.load(.acquire),
        );
    }

    /// Takes ownership of `stage`'s transaction table (the caller must not
    /// call `stage.deinit()` after appending).
    pub fn appendStage(self: *Report, stage: StageMetrics) !void {
        if (self.stages.items.len >= limits.max_stages) return error.TooManyStages;
        try self.stages.append(self.allocator, stage);
        const appended = &self.stages.items[self.stages.items.len - 1];
        if (appended.measurement == .warmup) return;

        self.duration_ns += appended.duration_ns;
        self.iterations_started += appended.iterations_started;
        self.iterations_completed += appended.iterations_completed;
        self.iterations_failed += appended.iterations_failed;
        self.iterations_canceled += appended.iterations_canceled;
        self.peak_active_vus = @max(self.peak_active_vus, appended.peak_active_vus);
        switch (appended.load) {
            .closed_vus => {},
            .open_rate => |open| {
                self.planned_starts += open.planned_starts;
                self.actual_starts += open.actual_starts;
                self.late_starts += open.late_starts;
                self.dropped_starts += open.dropped_starts;
            },
        }
        if (appended.generator_saturated) self.saturation.generator = .detected;
        self.websocket.peak_active_connections = @max(
            self.websocket.peak_active_connections,
            appended.websocket.peak_active_connections,
        );
        self.tcp.peak_active_connections = @max(
            self.tcp.peak_active_connections,
            appended.tcp.peak_active_connections,
        );
    }

    pub fn totalLoadDurationNs(self: *const Report) u64 {
        var total: u64 = 0;
        for (self.stages.items) |*stage| total += stage.duration_ns;
        return total;
    }

    pub fn stageSlice(self: *const Report) []const StageMetrics {
        return self.stages.items;
    }

    pub fn findStage(self: *const Report, name: []const u8) ?*const StageMetrics {
        for (self.stages.items) |*stage| {
            if (std.mem.eql(u8, stage.nameSlice(), name)) return stage;
        }
        return null;
    }

    pub fn thresholdResults(self: *const Report) []const threshold.Result {
        return self.threshold_results[0..self.threshold_result_count];
    }

    pub fn errorSamples(self: *const Report) []const telemetry.ErrorSample {
        return self.error_samples[0..self.error_sample_count];
    }

    pub fn evaluateThresholds(self: *Report, thresholds: []const threshold.Threshold) void {
        std.debug.assert(thresholds.len <= self.threshold_results.len);
        self.conclusion.thresholds_passed = true;
        self.threshold_failure_count = 0;
        self.threshold_result_count = thresholds.len;

        for (thresholds, 0..) |condition, index| {
            const evaluation = condition.evaluate(self.summaryFor(condition.scope()));
            self.threshold_results[index] = evaluation;
            if (!evaluation.passed) {
                self.conclusion.thresholds_passed = false;
                self.threshold_failure_count += 1;
            }
        }
    }

    pub fn finalizeConclusion(self: *Report) void {
        const generator_healthy = !self.generatorSaturated();
        const workload_delivered = self.workloadDelivered();
        const evidence_complete = self.evidenceComplete() and self.saturation.network != .detected;
        const thresholds_configured = self.threshold_result_count != 0;
        const passed = self.conclusion.thresholds_passed;
        self.conclusion = .{
            .workload_delivered = workload_delivered,
            .generator_healthy = generator_healthy,
            .thresholds_configured = thresholds_configured,
            .thresholds_passed = passed,
            .evidence_complete = evidence_complete,
            .verdict = if (!workload_delivered or !generator_healthy or !evidence_complete or !thresholds_configured)
                .inconclusive
            else if (passed)
                .pass
            else
                .fail,
        };
    }

    fn workloadDelivered(self: *const Report) bool {
        if (self.generatorSaturated()) return false;
        for (self.stages.items) |*stage| {
            if (stage.measurement == .warmup) continue;
            switch (stage.load) {
                .closed_vus => {},
                .open_rate => |open| {
                    if (open.actual_starts != open.planned_starts or open.dropped_starts != 0) return false;
                },
            }
        }
        return true;
    }

    fn evidenceComplete(self: *const Report) bool {
        if (self.queue_delay_dropped != 0) return false;
        if (self.transactions.cardinality_overflow != 0) return false;
        for (self.thresholdResults()) |*result| {
            const scope: threshold.Scope = .{
                .stage = result.stageSlice(),
                .transaction = result.transactionSlice(),
            };
            if (scope.stage) |stage_name| {
                if (self.findStage(stage_name)) |stage| {
                    if (stage.transactions.cardinality_overflow != 0) return false;
                }
            }
            if (result.metric == .latency_p99_us and !self.latencyCompleteFor(scope)) {
                return false;
            }
        }
        return true;
    }

    fn latencyCompleteFor(self: *const Report, scope_value: threshold.Scope) bool {
        if (scope_value.stage) |stage_name| {
            const stage = self.findStage(stage_name) orelse return true;
            if (scope_value.transaction) |transaction_name| {
                const transaction = stage.findTransaction(transaction_name) orelse return true;
                return transaction.latency.complete();
            }
            return stage.latency.complete();
        }
        if (scope_value.transaction) |transaction_name| {
            const transaction = self.findTransaction(transaction_name) orelse return true;
            return transaction.latency.complete();
        }
        return self.latency.complete();
    }

    fn summaryFor(self: *const Report, scope_value: threshold.Scope) threshold.Summary {
        if (scope_value.stage) |stage_name| {
            const stage = self.findStage(stage_name) orelse return .{};
            if (scope_value.transaction) |transaction_name| {
                const transaction = stage.findTransaction(transaction_name) orelse return .{};
                return transactionSummary(transaction);
            }
            return stageSummary(stage);
        }
        if (scope_value.transaction) |transaction_name| {
            const transaction = self.findTransaction(transaction_name) orelse return .{};
            return transactionSummary(transaction);
        }
        return .{
            .latency_count = self.latency.total_count,
            .latency_p99_us = self.latency.percentile(99),
            .completed = self.succeeded + self.failed,
            .failed = self.failed,
            .planned_starts = self.planned_starts,
            .actual_starts = self.actual_starts,
            .latency_complete = self.latency.complete(),
        };
    }

    fn stageSummary(stage: *const StageMetrics) threshold.Summary {
        const starts: struct { planned: u64, actual: u64 } = switch (stage.load) {
            .closed_vus => .{ .planned = 0, .actual = 0 },
            .open_rate => |open| .{ .planned = open.planned_starts, .actual = open.actual_starts },
        };
        return .{
            .latency_count = stage.latency.total_count,
            .latency_p99_us = stage.latency.percentile(99),
            .completed = stage.succeeded + stage.failed,
            .failed = stage.failed,
            .planned_starts = starts.planned,
            .actual_starts = starts.actual,
            .latency_complete = stage.latency.complete(),
        };
    }

    fn transactionSummary(transaction: *const telemetry.TransactionMetrics) threshold.Summary {
        return .{
            .latency_count = transaction.latency.total_count,
            .latency_p99_us = transaction.latency.percentile(99),
            .completed = transaction.succeeded + transaction.failed,
            .failed = transaction.failed,
            .latency_complete = transaction.latency.complete(),
        };
    }
};

test "report merges counters latency and bounded error samples" {
    var first: telemetry.Shard = .init(std.testing.allocator);
    defer first.deinit();
    first.bytes_sent = 12;
    first.bytes_received = 34;
    first.recordTransactionSuccess("http.get", 100, true);
    first.recordFailure(250, .check, "unexpected status");
    first.recordTransactionCanceled("http.get", true);

    var second: telemetry.Shard = .init(std.testing.allocator);
    defer second.deinit();
    second.bytes_sent = 1;
    second.bytes_received = 2;
    second.recordTransactionSuccess("http.get", 50, true);

    var rep: Report = .init(std.testing.allocator);
    defer rep.deinit();
    rep.mergeShard(&first);
    rep.mergeShard(&second);

    try std.testing.expectEqual(@as(u64, 4), rep.started);
    try std.testing.expectEqual(@as(u64, 2), rep.succeeded);
    try std.testing.expectEqual(@as(u64, 1), rep.failed);
    try std.testing.expectEqual(@as(u64, 1), rep.canceled);
    try std.testing.expectEqual(@as(u64, 13), rep.bytes_sent);
    try std.testing.expectEqual(@as(u64, 36), rep.bytes_received);
    try std.testing.expectEqual(@as(usize, 1), rep.error_sample_count);
    try std.testing.expectEqualStrings("unexpected status", rep.error_samples[0].messageSlice());
}

test "report aggregates successful and failed transactions by bounded name" {
    var shard: telemetry.Shard = .init(std.testing.allocator);
    defer shard.deinit();
    shard.recordTransactionSuccess("connect", 10, true);
    shard.recordTransactionSuccess("send", 20, true);
    shard.recordTransactionFailure("send", 30, .timeout, "timeout", true);

    var rep: Report = .init(std.testing.allocator);
    defer rep.deinit();
    rep.mergeShard(&shard);

    try std.testing.expectEqual(@as(usize, 2), rep.transactions.count());
    const send = rep.findTransaction("send").?;
    try std.testing.expectEqual(@as(u64, 2), send.started);
    try std.testing.expectEqual(@as(u64, 1), send.failed);
    try std.testing.expectEqual(@as(u64, 30), send.latency.percentile(99));
}

test "protocol metrics merge shards and finish live gauges" {
    var first: telemetry.Shard = .init(std.testing.allocator);
    defer first.deinit();
    first.websocket = .{
        .connections_opened = 2,
        .connections_closed = 1,
        .messages_sent = 3,
        .messages_received = 4,
        .payload_bytes_sent = 5,
        .payload_bytes_received = 6,
        .pings_sent = 7,
        .reconnect_attempts = 8,
        .reconnect_succeeded = 9,
        .reconnect_failed = 10,
    };
    first.tcp = .{
        .connections_opened = 11,
        .connections_closed = 12,
        .bytes_sent = 13,
        .bytes_received = 14,
    };

    var second: telemetry.Shard = .init(std.testing.allocator);
    defer second.deinit();
    second.websocket = .{
        .connections_opened = 20,
        .connections_closed = 21,
        .messages_sent = 22,
        .messages_received = 23,
        .payload_bytes_sent = 24,
        .payload_bytes_received = 25,
        .pings_sent = 26,
        .reconnect_attempts = 27,
        .reconnect_succeeded = 28,
        .reconnect_failed = 29,
    };
    second.tcp = .{
        .connections_opened = 30,
        .connections_closed = 31,
        .bytes_sent = 32,
        .bytes_received = 33,
    };

    var state: telemetry.ProtocolState = .{};
    state.websocketOpened();
    state.websocketOpened();
    state.websocketClosed();
    state.tcpOpened();
    state.tcpOpened();
    state.tcpOpened();
    state.tcpClosed();

    var rep: Report = .init(std.testing.allocator);
    defer rep.deinit();
    rep.mergeShard(&first);
    rep.mergeShard(&second);
    rep.finishProtocols(&state);

    try std.testing.expectEqual(@as(u64, 22), rep.websocket.connections_opened);
    try std.testing.expectEqual(@as(u64, 22), rep.websocket.connections_closed);
    try std.testing.expectEqual(@as(u64, 1), rep.websocket.active_connections);
    try std.testing.expectEqual(@as(u64, 2), rep.websocket.peak_active_connections);
    try std.testing.expectEqual(@as(u64, 25), rep.websocket.messages_sent);
    try std.testing.expectEqual(@as(u64, 27), rep.websocket.messages_received);
    try std.testing.expectEqual(@as(u64, 29), rep.websocket.payload_bytes_sent);
    try std.testing.expectEqual(@as(u64, 31), rep.websocket.payload_bytes_received);
    try std.testing.expectEqual(@as(u64, 33), rep.websocket.pings_sent);
    try std.testing.expectEqual(@as(u64, 35), rep.websocket.reconnect_attempts);
    try std.testing.expectEqual(@as(u64, 37), rep.websocket.reconnect_succeeded);
    try std.testing.expectEqual(@as(u64, 39), rep.websocket.reconnect_failed);
    try std.testing.expectEqual(@as(u64, 41), rep.tcp.connections_opened);
    try std.testing.expectEqual(@as(u64, 43), rep.tcp.connections_closed);
    try std.testing.expectEqual(@as(u64, 2), rep.tcp.active_connections);
    try std.testing.expectEqual(@as(u64, 3), rep.tcp.peak_active_connections);
    try std.testing.expectEqual(@as(u64, 45), rep.tcp.bytes_sent);
    try std.testing.expectEqual(@as(u64, 47), rep.tcp.bytes_received);
}

test "conservative conclusion distinguishes pass fail and inconclusive evidence" {
    const passing_thresholds = &.{threshold.Threshold{ .error_rate = .{ .less_than = 0.1 } }};

    var passing: Report = .init(std.testing.allocator);
    defer passing.deinit();
    passing.succeeded = 10;
    passing.evaluateThresholds(passing_thresholds);
    passing.finalizeConclusion();
    try std.testing.expectEqual(Verdict.pass, passing.conclusion.verdict);

    var failing: Report = .init(std.testing.allocator);
    defer failing.deinit();
    failing.failed = 1;
    failing.evaluateThresholds(passing_thresholds);
    failing.finalizeConclusion();
    try std.testing.expectEqual(Verdict.fail, failing.conclusion.verdict);

    var no_thresholds: Report = .init(std.testing.allocator);
    defer no_thresholds.deinit();
    no_thresholds.succeeded = 1;
    no_thresholds.evaluateThresholds(&.{});
    no_thresholds.finalizeConclusion();
    try std.testing.expectEqual(Verdict.inconclusive, no_thresholds.conclusion.verdict);

    var saturated: Report = .init(std.testing.allocator);
    defer saturated.deinit();
    saturated.succeeded = 10;
    saturated.saturation.generator = .detected;
    saturated.evaluateThresholds(passing_thresholds);
    saturated.finalizeConclusion();
    try std.testing.expectEqual(Verdict.inconclusive, saturated.conclusion.verdict);

    var overflowed: Report = .init(std.testing.allocator);
    defer overflowed.deinit();
    overflowed.succeeded = 10;
    overflowed.transactions.cardinality_overflow = 1;
    overflowed.evaluateThresholds(passing_thresholds);
    overflowed.finalizeConclusion();
    try std.testing.expectEqual(Verdict.inconclusive, overflowed.conclusion.verdict);
    try std.testing.expect(!overflowed.conclusion.evidence_complete);

    var dropped_qdelay: Report = .init(std.testing.allocator);
    defer dropped_qdelay.deinit();
    dropped_qdelay.succeeded = 10;
    dropped_qdelay.queue_delay_dropped = 1;
    dropped_qdelay.evaluateThresholds(passing_thresholds);
    dropped_qdelay.finalizeConclusion();
    try std.testing.expectEqual(Verdict.inconclusive, dropped_qdelay.conclusion.verdict);
    try std.testing.expect(!dropped_qdelay.conclusion.evidence_complete);

    var missing_tx: Report = .init(std.testing.allocator);
    defer missing_tx.deinit();
    missing_tx.succeeded = 10;
    missing_tx.evaluateThresholds(&.{.{ .latency_p99_us = .{
        .less_than = 1_000,
        .scope = .{ .transaction = "never_ran" },
    } }});
    missing_tx.finalizeConclusion();
    try std.testing.expect(missing_tx.conclusion.evidence_complete);
    try std.testing.expectEqual(Verdict.fail, missing_tx.conclusion.verdict);
}
