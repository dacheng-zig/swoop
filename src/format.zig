//! Pure report formatters: wrk-style terminal text and fixed-schema JSON.
//! Depends one-way on `report.zig` (strictly acyclic).

const std = @import("std");
const limits = @import("limits.zig");
const telemetry = @import("telemetry.zig");
const report_mod = @import("report.zig");

pub const json_schema_version = 1;

pub fn writeText(rep: *const report_mod.Report, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const completed = rep.succeeded + rep.failed;
    const scenario_name = rep.metadata.scenarioName();
    const display_name = if (scenario_name.len == 0) "scenario" else scenario_name;
    const duration_seconds = secondsFromNs(rep.duration_ns);

    try writer.print("Running {d:.2}s test @ {s}\n", .{ duration_seconds, display_name });
    try writer.print(
        "  {d} requests in {d:.2}s\n  {d} succeeded, {d} failed, {d} canceled\n",
        .{ completed, duration_seconds, rep.succeeded, rep.failed, rep.canceled },
    );
    try writer.writeAll("\nLatency Distribution\n");
    try writeLatencyLine(writer, "50%", rep.latency.percentile(50));
    try writeLatencyLine(writer, "75%", rep.latency.percentile(75));
    try writeLatencyLine(writer, "90%", rep.latency.percentile(90));
    try writeLatencyLine(writer, "95%", rep.latency.percentile(95));
    try writeLatencyLine(writer, "99%", rep.latency.percentile(99));

    try writer.print("\nRequests/sec: {d:.2}\n", .{requestsPerSecond(completed, rep.duration_ns)});
    const total_bytes = rep.bytes_sent + rep.bytes_received;
    if (total_bytes > 0) {
        try writer.writeAll("Transfer/sec: ");
        try writeByteRate(writer, total_bytes, rep.duration_ns);
        try writer.writeByte('\n');
    }

    const stages = rep.stageSlice();
    if (stages.len != 0) {
        try writer.writeAll("\nLoad Profile\n");
        for (stages) |*stage| {
            try writer.print("  {s} [{s}]: ", .{ stage.nameSlice(), @tagName(stage.measurement) });
            switch (stage.load) {
                .closed_vus => |closed| {
                    try writer.writeAll("closed-vus, ");
                    try writeVuCount(writer, closed.vus);
                    try writer.print(", {d:.2}s\n", .{secondsFromNs(stage.duration_ns)});
                },
                .open_rate => |open| {
                    try writer.print("open-rate, {d} req/s, max ", .{open.starts_per_second});
                    try writeVuCount(writer, open.max_vus);
                    try writer.print(
                        ", late policy {s}, {d:.2}s\n",
                        .{ @tagName(open.late_policy), secondsFromNs(stage.duration_ns) },
                    );
                },
            }
        }

        try writer.writeAll("\nStage Results\n");
        for (stages) |*stage| {
            const stage_completed = stage.succeeded + stage.failed;
            try writer.print(
                "  {s}: {d} requests, {d:.2} req/s, p99 ",
                .{
                    stage.nameSlice(),
                    stage_completed,
                    requestsPerSecond(stage_completed, stage.duration_ns),
                },
            );
            try writeLatencyValue(writer, stage.latency.percentile(99));
            if (!stage.latency.complete()) try writer.writeAll(" (incomplete)");
            try writer.print(", {d} failed, {d} canceled, peak ", .{ stage.failed, stage.canceled });
            try writeVuCount(writer, stage.peak_active_vus);
            try writer.writeByte('\n');
            switch (stage.load) {
                .closed_vus => {},
                .open_rate => |open| {
                    try writer.print(
                        "    starts {d}/{d}, {d} late, {d} dropped, saturated: {s}\n",
                        .{
                            open.actual_starts,
                            open.planned_starts,
                            open.late_starts,
                            open.dropped_starts,
                            if (stage.generator_saturated) "yes" else "no",
                        },
                    );
                },
            }
        }
    } else if (rep.planned_starts != 0 or rep.actual_starts != 0 or rep.dropped_starts != 0) {
        try writer.print(
            "Load: {d}/{d} starts, {d} dropped, saturated: {s}\n",
            .{
                rep.actual_starts,
                rep.planned_starts,
                rep.dropped_starts,
                if (rep.generatorSaturated()) "yes" else "no",
            },
        );
    }

    const threshold_results = rep.thresholdResults();
    if (threshold_results.len != 0) {
        try writer.writeAll("\nThresholds\n");
        for (threshold_results) |*result| {
            try writer.print(
                "  [{s}] {s} {s} {d:.4} (observed {d:.4})",
                .{
                    if (result.passed) "PASS" else "FAIL",
                    @tagName(result.metric),
                    if (result.comparison == .less_than) "<" else ">=",
                    result.limit,
                    result.observed,
                },
            );
            if (result.stageSlice()) |stage| try writer.print(" stage={s}", .{stage});
            if (result.transactionSlice()) |transaction| try writer.print(" transaction={s}", .{transaction});
            try writer.writeByte('\n');
        }
    }

    const errors = rep.errorSamples();
    if (errors.len != 0) {
        try writer.writeAll("\nErrors\n");
        for (errors) |*sample| {
            try writer.print("  {s}", .{@tagName(sample.code)});
            const tx = sample.transactionSlice();
            if (tx.len != 0) try writer.print(" [{s}]", .{tx});
            try writer.print(": {s}\n", .{sample.messageSlice()});
        }
    }

    if (rep.websocket.hasActivity() or rep.tcp.hasActivity()) {
        try writer.writeAll("\nProtocols\n");
        if (rep.websocket.hasActivity()) {
            try writer.print(
                "  websocket: {d} opened, {d} closed, peak {d} active, {d} sent / {d} recv msgs\n",
                .{
                    rep.websocket.connections_opened,
                    rep.websocket.connections_closed,
                    rep.websocket.peak_active_connections,
                    rep.websocket.messages_sent,
                    rep.websocket.messages_received,
                },
            );
        }
        if (rep.tcp.hasActivity()) {
            try writer.print(
                "  tcp: {d} opened, {d} closed, peak {d} active, {d}B sent / {d}B recv\n",
                .{
                    rep.tcp.connections_opened,
                    rep.tcp.connections_closed,
                    rep.tcp.peak_active_connections,
                    rep.tcp.bytes_sent,
                    rep.tcp.bytes_received,
                },
            );
        }
    }

    if (rep.transactions.cardinality_overflow > 0 or rep.queue_delay_dropped > 0) {
        try writer.writeAll("\nEvidence Warnings\n");
        if (rep.transactions.cardinality_overflow > 0) {
            try writer.print("  transaction cardinality overflow: {d}\n", .{rep.transactions.cardinality_overflow});
        }
        if (rep.queue_delay_dropped > 0) {
            try writer.print("  queue delay samples dropped: {d}\n", .{rep.queue_delay_dropped});
        }
    }

    try writer.print("\nResult: {s}\n", .{@tagName(rep.conclusion.verdict)});
}

const JsonTransaction = struct {
    name: []const u8,
    requests: u64,
    succeeded: u64,
    failed: u64,
    p99_us: u64,
    complete: bool,
};

const JsonError = struct {
    transaction: ?[]const u8,
    code: []const u8,
    message: []const u8,
};

const JsonStage = struct {
    name: []const u8,
    measurement: []const u8,
    load_model: []const u8,
    late_policy: ?[]const u8,
    duration_ns: u64,
    vus: ?u32,
    rate: ?u64,
    max_vus: ?u32,
    requests: u64,
    succeeded: u64,
    failed: u64,
    planned_starts: u64,
    actual_starts: u64,
    dropped_starts: u64,
    rps: f64,
    p99_us: u64,
    saturated: bool,
    complete: bool,
};

const JsonQueueDelay = struct {
    count: u64,
    p50_us: u64,
    p95_us: u64,
    p99_us: u64,
    max_us: u64,
};

const JsonThreshold = struct {
    metric: []const u8,
    limit: f64,
    observed: f64,
    passed: bool,
    stage: ?[]const u8,
    transaction: ?[]const u8,
};

pub fn writeJson(rep: *const report_mod.Report, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const completed = rep.succeeded + rep.failed;
    const error_samples = rep.errorSamples();
    var errors: [telemetry.Shard.max_error_samples]JsonError = undefined;
    for (error_samples, 0..) |*sample, index| {
        const tx = sample.transactionSlice();
        errors[index] = .{
            .transaction = if (tx.len == 0) null else tx,
            .code = @tagName(sample.code),
            .message = sample.messageSlice(),
        };
    }

    const tx_slice = rep.transactions.slice();
    var transactions: [limits.max_transactions]JsonTransaction = undefined;
    for (tx_slice, 0..) |*tx, index| {
        transactions[index] = .{
            .name = tx.nameSlice(),
            .requests = tx.succeeded + tx.failed,
            .succeeded = tx.succeeded,
            .failed = tx.failed,
            .p99_us = tx.latency.percentile(99),
            .complete = tx.latency.complete(),
        };
    }

    const stage_slice = rep.stageSlice();
    var stages: [limits.max_stages]JsonStage = undefined;
    for (stage_slice, 0..) |*stage, index| {
        const stage_completed = stage.succeeded + stage.failed;
        stages[index] = switch (stage.load) {
            .closed_vus => |closed| .{
                .name = stage.nameSlice(),
                .measurement = @tagName(stage.measurement),
                .load_model = "closed_vus",
                .late_policy = null,
                .duration_ns = stage.duration_ns,
                .vus = closed.vus,
                .rate = null,
                .max_vus = null,
                .requests = stage_completed,
                .succeeded = stage.succeeded,
                .failed = stage.failed,
                .planned_starts = 0,
                .actual_starts = 0,
                .dropped_starts = 0,
                .rps = requestsPerSecond(stage_completed, stage.duration_ns),
                .p99_us = stage.latency.percentile(99),
                .saturated = stage.generator_saturated,
                .complete = stage.latency.complete(),
            },
            .open_rate => |open| .{
                .name = stage.nameSlice(),
                .measurement = @tagName(stage.measurement),
                .load_model = "open_rate",
                .late_policy = @tagName(open.late_policy),
                .duration_ns = stage.duration_ns,
                .vus = null,
                .rate = open.starts_per_second,
                .max_vus = open.max_vus,
                .requests = stage_completed,
                .succeeded = stage.succeeded,
                .failed = stage.failed,
                .planned_starts = open.planned_starts,
                .actual_starts = open.actual_starts,
                .dropped_starts = open.dropped_starts,
                .rps = requestsPerSecond(stage_completed, stage.duration_ns),
                .p99_us = stage.latency.percentile(99),
                .saturated = stage.generator_saturated,
                .complete = stage.latency.complete(),
            },
        };
    }

    const threshold_slice = rep.thresholdResults();
    var thresholds: [limits.max_thresholds]JsonThreshold = undefined;
    for (threshold_slice, 0..) |*result, index| {
        thresholds[index] = .{
            .metric = @tagName(result.metric),
            .limit = result.limit,
            .observed = result.observed,
            .passed = result.passed,
            .stage = result.stageSlice(),
            .transaction = result.transactionSlice(),
        };
    }

    const queue_delay: ?JsonQueueDelay = if (rep.queue_delay) |q|
        if (q.total_count > 0) .{
            .count = q.total_count,
            .p50_us = q.percentile(50),
            .p95_us = q.percentile(95),
            .p99_us = q.percentile(99),
            .max_us = q.max_us,
        } else null
    else
        null;

    const payload = .{
        .schema_version = json_schema_version,
        .verdict = @tagName(rep.conclusion.verdict),
        .conclusion = .{
            .workload_delivered = rep.conclusion.workload_delivered,
            .generator_healthy = rep.conclusion.generator_healthy,
            .thresholds_configured = rep.conclusion.thresholds_configured,
            .thresholds_passed = rep.conclusion.thresholds_passed,
            .evidence_complete = rep.conclusion.evidence_complete,
        },
        .metadata = .{
            .scenario_name = rep.metadata.scenarioName(),
            .source_revision = rep.metadata.sourceRevision(),
            .random_seed = rep.metadata.random_seed,
            .configuration_hash = rep.metadata.configurationHash(),
            .swoop_version = rep.metadata.swoopVersion(),
            .zio_version = rep.metadata.zioVersion(),
            .zig_version = rep.metadata.zigVersion(),
            .os = rep.metadata.os(),
            .arch = rep.metadata.arch(),
        },
        .resources = .{
            .cpu_user_ns = rep.resources.cpu_user_ns,
            .cpu_system_ns = rep.resources.cpu_system_ns,
            .process_peak_rss_bytes = rep.resources.process_peak_rss_bytes,
            .fd_count = rep.resources.fd_count,
        },
        .saturation = .{
            .generator = @tagName(rep.saturation.generator),
            .target = @tagName(rep.saturation.target),
            .network = @tagName(rep.saturation.network),
        },
        .summary = .{
            .duration_ns = rep.duration_ns,
            .wall_duration_ns = rep.wall_duration_ns,
            .requests = completed,
            .succeeded = rep.succeeded,
            .failed = rep.failed,
            .canceled = rep.canceled,
            .bytes_sent = rep.bytes_sent,
            .bytes_received = rep.bytes_received,
            .rps = requestsPerSecond(completed, rep.duration_ns),
            .p50_us = rep.latency.percentile(50),
            .p75_us = rep.latency.percentile(75),
            .p95_us = rep.latency.percentile(95),
            .p99_us = rep.latency.percentile(99),
            .p99_9_us = rep.latency.percentile(99.9),
            .max_us = rep.latency.max_us,
            .cardinality_overflow = rep.transactions.cardinality_overflow,
        },
        .load = .{
            .planned_starts = rep.planned_starts,
            .actual_starts = rep.actual_starts,
            .late_starts = rep.late_starts,
            .dropped_starts = rep.dropped_starts,
            .peak_active_vus = rep.peak_active_vus,
            .saturated = rep.generatorSaturated(),
            .queue_delay_dropped = rep.queue_delay_dropped,
            .queue_delay = queue_delay,
        },
        .protocols = .{
            .websocket = rep.websocket,
            .tcp = rep.tcp,
        },
        .thresholds = thresholds[0..threshold_slice.len],
        .errors = errors[0..error_samples.len],
        .transactions = transactions[0..tx_slice.len],
        .stages = stages[0..stage_slice.len],
    };
    try std.json.Stringify.value(payload, .{}, writer);
    try writer.writeByte('\n');
}

fn requestsPerSecond(completed: u64, duration_ns: u64) f64 {
    if (duration_ns == 0) return 0;
    const rate = @as(f64, @floatFromInt(completed)) / secondsFromNs(duration_ns);
    return @round(rate * 100) / 100;
}

fn secondsFromNs(nanoseconds: u64) f64 {
    return @as(f64, @floatFromInt(nanoseconds)) / std.time.ns_per_s;
}

fn writeLatencyLine(writer: *std.Io.Writer, label: []const u8, microseconds: u64) std.Io.Writer.Error!void {
    try writer.print("  {s: >4}    ", .{label});
    try writeLatencyValue(writer, microseconds);
    try writer.writeByte('\n');
}

fn writeLatencyValue(writer: *std.Io.Writer, microseconds: u64) std.Io.Writer.Error!void {
    if (microseconds < 1_000) {
        try writer.print("{d}us", .{microseconds});
    } else if (microseconds < 1_000_000) {
        try writer.print("{d:.2}ms", .{@as(f64, @floatFromInt(microseconds)) / 1_000});
    } else {
        try writer.print("{d:.2}s", .{@as(f64, @floatFromInt(microseconds)) / 1_000_000});
    }
}

fn writeVuCount(writer: *std.Io.Writer, count: anytype) std.Io.Writer.Error!void {
    try writer.print("{d} {s}", .{ count, if (count == 1) "VU" else "VUs" });
}

fn writeByteRate(writer: *std.Io.Writer, bytes: u64, duration_ns: u64) std.Io.Writer.Error!void {
    const bytes_per_second = if (duration_ns == 0)
        0
    else
        @as(f64, @floatFromInt(bytes)) / secondsFromNs(duration_ns);
    if (bytes_per_second < 1_024) {
        try writer.print("{d:.2}B", .{bytes_per_second});
    } else if (bytes_per_second < 1_024 * 1_024) {
        try writer.print("{d:.2}KB", .{bytes_per_second / 1_024});
    } else if (bytes_per_second < 1_024 * 1_024 * 1_024) {
        try writer.print("{d:.2}MB", .{bytes_per_second / (1_024 * 1_024)});
    } else {
        try writer.print("{d:.2}GB", .{bytes_per_second / (1_024 * 1_024 * 1_024)});
    }
}

test "JSON report has a fixed machine-readable schema v1 with full evidence" {
    var shard: telemetry.Shard = .init(std.testing.allocator);
    defer shard.deinit();
    shard.bytes_sent = 128;
    shard.bytes_received = 256;
    shard.recordTransactionSuccess("http.get", 1250, true);
    shard.recordFailure(1500, .check, "expected \"200\"");

    var rep: report_mod.Report = .init(std.testing.allocator);
    defer rep.deinit();
    rep.metadata = .init("checkout", .{
        .source_revision = "abc123",
        .random_seed = 99,
    }, @splat('a'));
    rep.resources = .{
        .cpu_user_ns = 101,
        .cpu_system_ns = 202,
        .process_peak_rss_bytes = 303,
        .fd_count = null,
    };
    rep.saturation.target = .detected;
    rep.mergeShard(&shard);

    var stage = report_mod.StageMetrics.init("steady", 0);
    stage.load = .{ .open_rate = .{
        .starts_per_second = 10,
        .max_vus = 4,
        .late_policy = .drop,
        .planned_starts = 10,
        .actual_starts = 7,
        .dropped_starts = 3,
    } };
    stage.duration_ns = 3 * std.time.ns_per_s;
    stage.generator_saturated = true;
    stage.mergeShard(std.testing.allocator, &shard);
    try rep.appendStage(stage);

    rep.evaluateThresholds(&.{
        .{ .latency_p99_us = .{
            .less_than = 2_000,
            .scope = .{ .stage = "steady", .transaction = "http.get" },
        } },
        .{ .error_rate = .{ .less_than = 0.4 } },
    });
    rep.finalizeConclusion();

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try writeJson(&rep, &output.writer);

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, output.written(), .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 1), root.get("schema_version").?.integer);
    try std.testing.expectEqualStrings("inconclusive", root.get("verdict").?.string);
    try std.testing.expectEqualStrings("checkout", root.get("metadata").?.object.get("scenario_name").?.string);
    try std.testing.expectEqual(@as(i64, 303), root.get("resources").?.object.get("process_peak_rss_bytes").?.integer);
    try std.testing.expectEqualStrings("detected", root.get("saturation").?.object.get("target").?.string);
    try std.testing.expect(root.get("protocols").?.object.get("websocket") != null);
    const summary = root.get("summary").?.object;
    try std.testing.expectEqual(@as(i64, 2), summary.get("requests").?.integer);
    try std.testing.expectEqual(@as(i64, 1263), summary.get("p50_us").?.integer);
    try std.testing.expectEqual(@as(i64, 1503), summary.get("p99_us").?.integer);
    try std.testing.expectEqual(@as(f64, 0.67), summary.get("rps").?.float);
    const stages = root.get("stages").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), stages.len);
    try std.testing.expectEqualStrings("open_rate", stages[0].object.get("load_model").?.string);
    try std.testing.expectEqualStrings("drop", stages[0].object.get("late_policy").?.string);
    try std.testing.expect(stages[0].object.get("vus").? == .null);
}

test "text report presents wrk-style summary and renders persistent WebSocket activity opened in warmup" {
    var shard: telemetry.Shard = .init(std.testing.allocator);
    defer shard.deinit();
    shard.bytes_sent = 512;
    shard.bytes_received = 1_536;
    shard.websocket.messages_sent = 50;
    shard.websocket.messages_received = 50;
    shard.recordTransactionSuccess("http.get", 1_250, true);
    shard.recordTransactionFailure("http.get", 1_500, .check, "expected 200", true);

    var rep: report_mod.Report = .init(std.testing.allocator);
    defer rep.deinit();
    rep.metadata = .init("checkout", .{}, @splat('a'));
    rep.mergeShard(&shard);

    var warmup = report_mod.StageMetrics.init("warmup", 0);
    warmup.measurement = .warmup;
    warmup.load = .{ .closed_vus = .{ .vus = 4 } };
    warmup.peak_active_vus = 4;
    warmup.duration_ns = std.time.ns_per_s;
    try rep.appendStage(warmup);

    var measured = report_mod.StageMetrics.init("measured", 1);
    measured.load = .{ .open_rate = .{
        .starts_per_second = 100,
        .max_vus = 8,
        .late_policy = .drop,
        .planned_starts = 200,
        .actual_starts = 198,
        .late_starts = 2,
        .dropped_starts = 2,
    } };
    measured.peak_active_vus = 3;
    measured.duration_ns = 2 * std.time.ns_per_s;
    measured.generator_saturated = true;
    measured.websocket.peak_active_connections = 4;
    measured.mergeShard(std.testing.allocator, &shard);
    try rep.appendStage(measured);

    rep.evaluateThresholds(&.{.{ .error_rate = .{ .less_than = 0.4 } }});
    rep.finalizeConclusion();

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try writeText(&rep, &output.writer);
    const text = output.written();

    try std.testing.expect(std.mem.indexOf(u8, text, "Running 2.00s test @ checkout") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Transfer/sec: 1.00KB") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "warmup [warmup]: closed-vus, 4 VUs, 1.00s") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "measured [measured]: open-rate, 100 req/s, max 8 VUs, late policy drop, 2.00s") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "websocket: 0 opened, 0 closed, peak 4 active, 50 sent / 50 recv msgs") != null);
    try std.testing.expect(std.mem.endsWith(u8, text, "Result: inconclusive\n"));
}
