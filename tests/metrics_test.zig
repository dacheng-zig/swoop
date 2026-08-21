const std = @import("std");
const swoop = @import("swoop");

test "histogram reports ordered percentiles and overflow" {
    var histogram: swoop.metrics.HdrHistogram = .{};
    histogram.record(10);
    histogram.record(20);
    histogram.record(30);
    histogram.record(swoop.metrics.HdrHistogram.highest_trackable_us + 1);

    try std.testing.expectEqual(@as(u64, 4), histogram.total_count);
    try std.testing.expectEqual(@as(u64, 1), histogram.overflow_count);
    try std.testing.expect(histogram.percentile(50) >= 10);
    try std.testing.expect(histogram.percentile(50) <= histogram.percentile(99));
}

test "transaction histogram retains a typical latency spread within bounded storage" {
    var histogram: swoop.metrics.TransactionHistogram = .{};
    for (0..1200) |index| histogram.record(100 + (index % 220) * 5);

    try std.testing.expect(histogram.complete());
    try std.testing.expectEqual(@as(u64, 1200), histogram.total_count);
    try std.testing.expect(histogram.percentile(99) >= 1150);
    try std.testing.expect(histogram.percentile(99) <= 1200);
}

test "transaction histogram promotes after sparse capacity without losing observations" {
    var histogram: swoop.metrics.TransactionHistogram = .{};
    for (64..128) |value| histogram.record(value);
    for (0..64) |offset| histogram.record(128 + offset * 2);
    for (0..64) |offset| histogram.record(256 + offset * 4);

    try std.testing.expectEqual(@as(u64, 192), histogram.total_count);
    try std.testing.expect(histogram.complete());
    try std.testing.expectEqual(
        swoop.metrics.TransactionHistogram.Precision.dense_log_1_8,
        histogram.precision(),
    );
    try std.testing.expect(histogram.precisionDegraded());
    try std.testing.expectEqual(@as(f64, 0.125), histogram.relativeErrorUpperBound());
}

test "transaction histogram percentiles use conservative bucket upper bounds" {
    var sparse: swoop.metrics.TransactionHistogram = .{};
    sparse.record(1030);
    try std.testing.expectEqual(@as(u64, 1039), sparse.percentile(100));

    var dense: swoop.metrics.TransactionHistogram = .{};
    for (64..128) |value| dense.record(value);
    for (0..64) |offset| dense.record(128 + offset * 2);
    for (0..63) |offset| dense.record(256 + offset * 4);
    dense.record(1030);
    try std.testing.expectEqual(@as(u64, 1151), dense.percentile(100));
}

test "transaction histogram merge order preserves dense percentiles" {
    var first: swoop.metrics.TransactionHistogram = .{};
    var second: swoop.metrics.TransactionHistogram = .{};
    for (64..128) |value| first.record(value);
    for (0..64) |offset| first.record(128 + offset * 2);
    for (0..64) |offset| second.record(256 + offset * 4);

    var forward: swoop.metrics.TransactionHistogram = .{};
    forward.merge(&first);
    forward.merge(&second);
    var reverse: swoop.metrics.TransactionHistogram = .{};
    reverse.merge(&second);
    reverse.merge(&first);

    try std.testing.expectEqual(forward.total_count, reverse.total_count);
    try std.testing.expectEqual(forward.precision(), reverse.precision());
    try std.testing.expectEqual(forward.percentile(50), reverse.percentile(50));
    try std.testing.expectEqual(forward.percentile(99), reverse.percentile(99));
    try std.testing.expectEqual(forward.percentile(100), reverse.percentile(100));
}

test "transaction histogram promotes while merging a full histogram" {
    var full: swoop.metrics.HdrHistogram = .{};
    for (64..128) |value| full.record(value);
    for (0..64) |offset| full.record(128 + offset * 2);
    for (0..64) |offset| full.record(256 + offset * 4);

    var histogram: swoop.metrics.TransactionHistogram = .{};
    histogram.mergeFull(&full);

    try std.testing.expectEqual(full.total_count, histogram.total_count);
    try std.testing.expect(histogram.complete());
    try std.testing.expectEqual(
        swoop.metrics.TransactionHistogram.Precision.dense_log_1_8,
        histogram.precision(),
    );
}

test "report merges counters latency and bounded error samples" {
    var first: swoop.metrics.Shard = .{};
    first.recordSuccess(100, 12, 34);
    first.recordFailure(250, .check, "unexpected status");

    var second: swoop.metrics.Shard = .{};
    second.recordSuccess(50, 1, 2);

    var report: swoop.metrics.Report = .{};
    report.mergeShard(&first);
    report.mergeShard(&second);

    try std.testing.expectEqual(@as(u64, 3), report.started);
    try std.testing.expectEqual(@as(u64, 2), report.succeeded);
    try std.testing.expectEqual(@as(u64, 1), report.failed);
    try std.testing.expectEqual(@as(u64, 13), report.bytes_sent);
    try std.testing.expectEqual(@as(u64, 36), report.bytes_received);
    try std.testing.expectEqual(@as(usize, 1), report.error_sample_count);
    try std.testing.expectEqualStrings("unexpected status", report.error_samples[0].messageSlice());
}

test "report aggregates successful and failed transactions by bounded name" {
    var shard: swoop.metrics.Shard = .{};
    shard.recordTransactionSuccess("connect", 10);
    shard.recordTransactionSuccess("send", 20);
    shard.recordTransactionFailure("send", 30, .timeout, "timeout");

    var report: swoop.metrics.Report = .{};
    report.mergeShard(&shard);

    try std.testing.expectEqual(@as(usize, 2), report.transaction_count);
    const send = report.findTransaction("send").?;
    try std.testing.expectEqual(@as(u64, 2), send.started);
    try std.testing.expectEqual(@as(u64, 1), send.failed);
    try std.testing.expectEqual(@as(u64, 30), send.latency.percentile(99));
}

test "transaction metrics keep shard and report storage bounded" {
    try std.testing.expect(@sizeOf(swoop.metrics.TransactionHistogram) <= 1184);
    try std.testing.expect(@sizeOf(swoop.metrics.Shard) <= 512 * 1024);
    try std.testing.expect(@sizeOf(swoop.metrics.Report) <= 1024 * 1024);
}

test "protocol metrics merge shards and finish live gauges" {
    var first: swoop.metrics.Shard = .{};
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

    var second: swoop.metrics.Shard = .{};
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

    var state: swoop.metrics.ProtocolState = .{};
    state.websocketOpened();
    state.websocketOpened();
    state.websocketClosed();
    state.tcpOpened();
    state.tcpOpened();
    state.tcpOpened();
    state.tcpClosed();

    var report: swoop.metrics.Report = .{};
    report.mergeShard(&first);
    report.mergeShard(&second);
    report.finishProtocols(&state);

    try std.testing.expectEqual(@as(u64, 22), report.websocket.connections_opened);
    try std.testing.expectEqual(@as(u64, 22), report.websocket.connections_closed);
    try std.testing.expectEqual(@as(u64, 1), report.websocket.active_connections);
    try std.testing.expectEqual(@as(u64, 2), report.websocket.peak_active_connections);
    try std.testing.expectEqual(@as(u64, 25), report.websocket.messages_sent);
    try std.testing.expectEqual(@as(u64, 27), report.websocket.messages_received);
    try std.testing.expectEqual(@as(u64, 29), report.websocket.payload_bytes_sent);
    try std.testing.expectEqual(@as(u64, 31), report.websocket.payload_bytes_received);
    try std.testing.expectEqual(@as(u64, 33), report.websocket.pings_sent);
    try std.testing.expectEqual(@as(u64, 35), report.websocket.reconnect_attempts);
    try std.testing.expectEqual(@as(u64, 37), report.websocket.reconnect_succeeded);
    try std.testing.expectEqual(@as(u64, 39), report.websocket.reconnect_failed);
    try std.testing.expectEqual(@as(u64, 41), report.tcp.connections_opened);
    try std.testing.expectEqual(@as(u64, 43), report.tcp.connections_closed);
    try std.testing.expectEqual(@as(u64, 2), report.tcp.active_connections);
    try std.testing.expectEqual(@as(u64, 3), report.tcp.peak_active_connections);
    try std.testing.expectEqual(@as(u64, 45), report.tcp.bytes_sent);
    try std.testing.expectEqual(@as(u64, 47), report.tcp.bytes_received);
}

test "JSON report has a fixed machine-readable schema" {
    var shard: swoop.metrics.Shard = .{};
    shard.recordTransactionSuccess("http.get", 1250);
    shard.recordFailure(1500, .check, "expected \"200\"");
    var report: swoop.metrics.Report = .{};
    report.metadata = .init("checkout", .{
        .source_revision = "abc123",
        .random_seed = 99,
    }, @splat('a'));
    report.resources = .{
        .cpu_user_ns = 101,
        .cpu_system_ns = 202,
        .process_peak_rss_bytes = 303,
        .fd_count = null,
    };
    report.saturation.target = .detected;
    report.mergeShard(&shard);
    var stage = swoop.metrics.StageMetrics.init("steady", 0);
    stage.load_model = .open_rate;
    stage.late_policy = .drop;
    stage.duration_ns = 3 * std.time.ns_per_s;
    stage.configured_rate = 10;
    stage.configured_max_vus = 4;
    stage.planned_starts = 10;
    stage.actual_starts = 7;
    stage.dropped_starts = 3;
    stage.mergeShard(&shard);
    report.appendStage(&stage);
    report.duration_ns = 3 * std.time.ns_per_s;
    report.planned_starts = 10;
    report.actual_starts = 7;
    report.late_starts = 2;
    report.dropped_starts = 3;
    report.generator_saturated = true;
    report.queue_delay.record(250);
    report.websocket.messages_sent = 2;
    report.websocket.payload_bytes_sent = 7;
    report.tcp.bytes_received = 11;
    report.evaluateThresholds(&.{
        .{ .latency_p99_us = .{
            .less_than = 2_000,
            .scope = .{ .stage = "steady", .transaction = "http.get" },
        } },
        .{ .error_rate = .{ .less_than = 0.4 } },
    });
    report.finalizeConclusion();

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try report.writeJson(&output.writer);

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, output.written(), .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 7), root.get("schema_version").?.integer);
    try std.testing.expectEqualStrings("inconclusive", root.get("verdict").?.string);
    const summary = root.get("summary").?.object;
    try std.testing.expectEqual(@as(i64, 2), summary.get("requests").?.integer);
    try std.testing.expectEqual(@as(i64, 1), summary.get("succeeded").?.integer);
    try std.testing.expectEqual(@as(i64, 1), summary.get("failed").?.integer);
    try std.testing.expectEqual(@as(i64, 1248), summary.get("p50_us").?.integer);
    try std.testing.expectEqual(@as(i64, 1488), summary.get("p75_us").?.integer);
    try std.testing.expectEqual(@as(i64, 1488), summary.get("p95_us").?.integer);
    try std.testing.expectEqual(@as(i64, 1488), summary.get("p99_us").?.integer);
    try std.testing.expectEqual(@as(i64, 1488), summary.get("p99_9_us").?.integer);
    try std.testing.expectEqual(@as(f64, 0.67), summary.get("rps").?.float);
    const load = root.get("load").?.object;
    try std.testing.expectEqual(@as(i64, 10), load.get("planned_starts").?.integer);
    try std.testing.expectEqual(@as(i64, 7), load.get("actual_starts").?.integer);
    try std.testing.expectEqual(@as(i64, 3), load.get("dropped_starts").?.integer);
    try std.testing.expect(load.get("saturated").?.bool);
    const thresholds = root.get("thresholds").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), thresholds.len);
    try std.testing.expectEqualStrings("latency_p99_us", thresholds[0].object.get("metric").?.string);
    try std.testing.expect(thresholds[0].object.get("passed").?.bool);
    try std.testing.expectEqualStrings("steady", thresholds[0].object.get("stage").?.string);
    try std.testing.expectEqualStrings("http.get", thresholds[0].object.get("transaction").?.string);
    try std.testing.expectEqualStrings("error_rate", thresholds[1].object.get("metric").?.string);
    try std.testing.expectEqual(@as(f64, 0.5), thresholds[1].object.get("observed").?.float);
    try std.testing.expect(!thresholds[1].object.get("passed").?.bool);
    const errors = root.get("errors").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), errors.len);
    try std.testing.expectEqualStrings("check", errors[0].object.get("code").?.string);
    try std.testing.expectEqualStrings("expected \"200\"", errors[0].object.get("message").?.string);
    try std.testing.expect(errors[0].object.get("transaction").? == .null);
    const transactions = root.get("transactions").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), transactions.len);
    try std.testing.expectEqualStrings("http.get", transactions[0].object.get("name").?.string);
    try std.testing.expectEqual(@as(i64, 1), transactions[0].object.get("requests").?.integer);
    try std.testing.expectEqual(@as(i64, 1263), transactions[0].object.get("p99_us").?.integer);
    const stages = root.get("stages").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), stages.len);
    try std.testing.expectEqualStrings("steady", stages[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("open_rate", stages[0].object.get("load_model").?.string);
    try std.testing.expectEqualStrings("drop", stages[0].object.get("late_policy").?.string);
    try std.testing.expect(stages[0].object.get("vus").? == .null);
    try std.testing.expectEqual(@as(i64, 10), stages[0].object.get("rate").?.integer);
    try std.testing.expectEqual(@as(i64, 4), stages[0].object.get("max_vus").?.integer);
    try std.testing.expectEqual(@as(i64, 3 * std.time.ns_per_s), stages[0].object.get("duration_ns").?.integer);
    try std.testing.expectEqual(@as(i64, 2), stages[0].object.get("requests").?.integer);
    try std.testing.expectEqual(@as(f64, 0.67), stages[0].object.get("rps").?.float);
    try std.testing.expectEqual(@as(i64, 1503), stages[0].object.get("p99_us").?.integer);
    try std.testing.expect(root.get("metadata") == null);
    try std.testing.expect(root.get("resources") == null);
    try std.testing.expect(root.get("saturation") == null);
    try std.testing.expect(root.get("conclusion") == null);
    try std.testing.expect(root.get("latency_us") == null);
    try std.testing.expect(root.get("queue_delay_us") == null);
    try std.testing.expect(root.get("websocket") == null);
    try std.testing.expect(root.get("tcp") == null);
}

test "text report presents a wrk-style human-readable summary" {
    var shard: swoop.metrics.Shard = .{};
    shard.recordSuccess(1_250, 512, 1_024);
    shard.recordTransactionFailure("http.get", 1_500, .check, "expected 200");

    var report: swoop.metrics.Report = .{};
    report.metadata = .init("checkout", .{}, @splat('a'));
    report.mergeShard(&shard);
    var warmup = swoop.metrics.StageMetrics.init("warmup", 0);
    warmup.measurement = .warmup;
    warmup.load_model = .closed_vus;
    warmup.configured_vus = 4;
    warmup.peak_active_vus = 4;
    warmup.duration_ns = std.time.ns_per_s;
    report.appendStage(&warmup);
    var measured = swoop.metrics.StageMetrics.init("measured", 1);
    measured.load_model = .open_rate;
    measured.late_policy = .drop;
    measured.configured_rate = 100;
    measured.configured_max_vus = 8;
    measured.peak_active_vus = 3;
    measured.duration_ns = 2 * std.time.ns_per_s;
    measured.planned_starts = 200;
    measured.actual_starts = 198;
    measured.late_starts = 2;
    measured.dropped_starts = 2;
    measured.generator_saturated = true;
    measured.mergeShard(&shard);
    report.appendStage(&measured);
    report.duration_ns = 2 * std.time.ns_per_s;
    report.evaluateThresholds(&.{.{ .error_rate = .{ .less_than = 0.4 } }});
    report.finalizeConclusion();

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try report.writeText(&output.writer);
    const text = output.written();

    try std.testing.expect(std.mem.indexOf(u8, text, "Running 2.00s test @ checkout") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "2 requests in 2.00s") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Latency Distribution") != null);
    const p90_index = std.mem.indexOf(u8, text, "90%    1.49ms").?;
    const p95_index = std.mem.indexOf(u8, text, "95%    1.49ms").?;
    const p99_index = std.mem.indexOf(u8, text, "99%    1.49ms").?;
    try std.testing.expect(p90_index < p95_index and p95_index < p99_index);
    try std.testing.expect(std.mem.indexOf(u8, text, "Requests/sec: 1.00") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Transfer/sec: n/a") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Load Profile") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "warmup [warmup]: closed-vus, 4 VUs, 1.00s") != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        text,
        "measured [measured]: open-rate, 100 req/s, max 8 VUs, late policy drop, 2.00s",
    ) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Stage Results") != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        text,
        "warmup: 0 requests, 0.00 req/s, p99 0us, 0 failed, 0 canceled, peak 4 VUs",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        text,
        "measured: 2 requests, 1.00 req/s, p99 1.50ms, 1 failed, 0 canceled, peak 3 VUs",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        text,
        "starts 198/200, 2 late, 2 dropped, saturated: yes",
    ) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "[FAIL] error_rate") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "check [http.get]: expected 200") != null);
    try std.testing.expect(std.mem.endsWith(u8, text, "Result: inconclusive\n"));
}

test "JSON report keeps transaction histogram completeness" {
    var shard: swoop.metrics.Shard = .{};
    for (64..128) |value| shard.recordTransactionSuccess("wide", value);
    for (0..64) |offset| shard.recordTransactionSuccess("wide", 128 + offset * 2);
    for (0..64) |offset| shard.recordTransactionSuccess("wide", 256 + offset * 4);

    var report: swoop.metrics.Report = .{};
    report.mergeShard(&shard);

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try report.writeJson(&output.writer);

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, output.written(), .{});
    defer parsed.deinit();
    const transaction = parsed.value.object.get("transactions").?.array.items[0].object;
    try std.testing.expect(transaction.get("complete").?.bool);
    try std.testing.expect(transaction.get("p99_us") != null);
    try std.testing.expect(transaction.get("latency_us") == null);
}

test "JSON stage metadata distinguishes closed VUs and warmup" {
    var report: swoop.metrics.Report = .{};
    var warmup = swoop.metrics.StageMetrics.init("warmup", 0);
    warmup.measurement = .warmup;
    warmup.load_model = .closed_vus;
    warmup.duration_ns = 2 * std.time.ns_per_s;
    warmup.configured_vus = 8;
    report.appendStage(&warmup);

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try report.writeJson(&output.writer);

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, output.written(), .{});
    defer parsed.deinit();
    const stage = parsed.value.object.get("stages").?.array.items[0].object;
    try std.testing.expectEqualStrings("warmup", stage.get("measurement").?.string);
    try std.testing.expectEqualStrings("closed_vus", stage.get("load_model").?.string);
    try std.testing.expect(stage.get("late_policy").? == .null);
    try std.testing.expectEqual(@as(i64, 2 * std.time.ns_per_s), stage.get("duration_ns").?.integer);
    try std.testing.expectEqual(@as(i64, 8), stage.get("vus").?.integer);
    try std.testing.expect(stage.get("rate").? == .null);
    try std.testing.expect(stage.get("max_vus").? == .null);
}

test "scoped threshold evaluates one stage transaction" {
    var shard: swoop.metrics.Shard = .{};
    shard.recordTransactionSuccess("send", 120);

    var stage = swoop.metrics.StageMetrics.init("steady", 0);
    stage.duration_ns = std.time.ns_per_s;
    stage.mergeShard(&shard);

    var report: swoop.metrics.Report = .{};
    report.mergeShard(&shard);
    report.appendStage(&stage);
    report.evaluateThresholds(&.{.{ .latency_p99_us = .{
        .less_than = 200,
        .scope = .{ .stage = "steady", .transaction = "send" },
    } }});

    try std.testing.expect(report.thresholds_passed);
    try std.testing.expectEqualStrings("steady", report.threshold_results[0].stageSlice().?);
    try std.testing.expectEqualStrings("send", report.threshold_results[0].transactionSlice().?);
}

test "scoped latency threshold cannot pass from a bucket lower bound" {
    var shard: swoop.metrics.Shard = .{};
    shard.recordTransactionSuccess("send", 1030);

    var stage = swoop.metrics.StageMetrics.init("steady", 0);
    stage.mergeShard(&shard);

    var report: swoop.metrics.Report = .{};
    report.appendStage(&stage);
    report.evaluateThresholds(&.{.{ .latency_p99_us = .{
        .less_than = 1031,
        .scope = .{ .stage = "steady", .transaction = "send" },
    } }});

    try std.testing.expectEqual(@as(f64, 1039), report.threshold_results[0].observed);
    try std.testing.expect(!report.thresholds_passed);
}

test "conservative conclusion distinguishes pass fail and inconclusive evidence" {
    const passing_thresholds = &.{swoop.Threshold{ .error_rate = .{ .less_than = 0.1 } }};

    var passing: swoop.metrics.Report = .{};
    passing.succeeded = 10;
    passing.evaluateThresholds(passing_thresholds);
    passing.finalizeConclusion();
    try std.testing.expectEqual(swoop.metrics.Verdict.pass, passing.conclusion.verdict);
    try std.testing.expect(passing.conclusion.workload_delivered);
    try std.testing.expect(passing.conclusion.generator_healthy);
    try std.testing.expect(passing.conclusion.thresholds_configured);
    try std.testing.expect(passing.conclusion.thresholds_passed);
    try std.testing.expect(passing.conclusion.evidence_complete);

    var failing: swoop.metrics.Report = .{};
    failing.failed = 1;
    failing.evaluateThresholds(passing_thresholds);
    failing.finalizeConclusion();
    try std.testing.expectEqual(swoop.metrics.Verdict.fail, failing.conclusion.verdict);

    var no_thresholds: swoop.metrics.Report = .{};
    no_thresholds.succeeded = 1;
    no_thresholds.evaluateThresholds(&.{});
    no_thresholds.finalizeConclusion();
    try std.testing.expectEqual(swoop.metrics.Verdict.inconclusive, no_thresholds.conclusion.verdict);

    var saturated = passing;
    saturated.generator_saturated = true;
    saturated.finalizeConclusion();
    try std.testing.expectEqual(swoop.metrics.Verdict.inconclusive, saturated.conclusion.verdict);
    try std.testing.expect(!saturated.conclusion.generator_healthy);

    var dropped = passing;
    var dropped_stage = swoop.metrics.StageMetrics.init("arrivals", 0);
    dropped_stage.load_model = .open_rate;
    dropped_stage.planned_starts = 10;
    dropped_stage.actual_starts = 9;
    dropped_stage.dropped_starts = 1;
    dropped.appendStage(&dropped_stage);
    dropped.finalizeConclusion();
    try std.testing.expectEqual(swoop.metrics.Verdict.inconclusive, dropped.conclusion.verdict);
    try std.testing.expect(!dropped.conclusion.workload_delivered);

    var unrelated_incomplete = passing;
    var unrelated_stage = swoop.metrics.StageMetrics.init("steady", 0);
    unrelated_stage.latency.storage_overflow_count = 1;
    unrelated_incomplete.appendStage(&unrelated_stage);
    unrelated_incomplete.finalizeConclusion();
    try std.testing.expectEqual(swoop.metrics.Verdict.pass, unrelated_incomplete.conclusion.verdict);
    try std.testing.expect(unrelated_incomplete.conclusion.evidence_complete);

    var scoped_incomplete: swoop.metrics.Report = .{};
    var scoped_stage = swoop.metrics.StageMetrics.init("steady", 0);
    scoped_stage.latency.record(100);
    scoped_stage.latency.storage_overflow_count = 1;
    scoped_incomplete.appendStage(&scoped_stage);
    scoped_incomplete.evaluateThresholds(&.{.{ .latency_p99_us = .{
        .less_than = 200,
        .scope = .{ .stage = "steady" },
    } }});
    scoped_incomplete.finalizeConclusion();
    try std.testing.expectEqual(swoop.metrics.Verdict.inconclusive, scoped_incomplete.conclusion.verdict);
    try std.testing.expect(!scoped_incomplete.conclusion.evidence_complete);

    var network_limited = passing;
    network_limited.saturation.network = .detected;
    network_limited.finalizeConclusion();
    try std.testing.expectEqual(swoop.metrics.Verdict.inconclusive, network_limited.conclusion.verdict);

    var target_limited = passing;
    target_limited.saturation.target = .detected;
    target_limited.finalizeConclusion();
    try std.testing.expectEqual(swoop.metrics.Verdict.pass, target_limited.conclusion.verdict);
}
