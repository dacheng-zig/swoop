const std = @import("std");
const swoop = @import("swoop");
const talon = @import("talon");
const zio = @import("zio");

var seen_vus = std.atomic.Value(u32).init(0);

const Scenario = struct {
    pub const options: swoop.Options = .{
        .plan = .{ .stages = &.{.{ .closed_vus = .{
            .vus = 3,
            .duration = .fromMilliseconds(20),
        } }} },
    };

    pub fn run(vu: *swoop.Vu) !void {
        _ = seen_vus.fetchOr(@as(u32, 1) << @intCast(vu.id), .monotonic);
        if (vu.id == 0 and vu.iteration == 0) return error.ExpectedScenarioFailure;
        try vu.transaction("work", struct {
            fn call(_: *swoop.Vu) !void {
                try zio.sleep(.fromMilliseconds(1));
            }
        }.call, .{});
    }
};

test "closed VUs run until deadline and account for every iteration" {
    seen_vus.store(0, .monotonic);
    const rt = try zio.Runtime.init(std.testing.allocator, .{ .executors = .exact(2) });
    defer rt.deinit();

    const result = try swoop.run(Scenario, std.testing.allocator, rt.io());

    try std.testing.expectEqual(@as(u32, 0b111), seen_vus.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 1), result.iterations_failed);
    try std.testing.expectEqual(result.iterations_started, result.iterations_completed + result.iterations_failed + result.iterations_canceled);
    try std.testing.expectEqual(@as(u32, 3), result.peak_active_vus);
    try std.testing.expect(result.report.succeeded > 0);
    try std.testing.expect(result.duration_ns >= 20 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(u64, 20 * std.time.ns_per_ms), result.load_duration_ns);
    try std.testing.expectEqual(result.load_duration_ns, result.report.duration_ns);
    try std.testing.expectEqual(result.duration_ns, result.report.wall_duration_ns);
    try std.testing.expectEqualDeep(swoop.metrics.WebSocketMetrics{}, result.report.websocket);
    try std.testing.expectEqualDeep(swoop.metrics.TcpMetrics{}, result.report.tcp);
}

test "runtime accepts safe plan overrides" {
    seen_vus.store(0, .monotonic);
    const rt = try zio.Runtime.init(std.testing.allocator, .{ .executors = .exact(2) });
    defer rt.deinit();
    const stages = [_]swoop.Stage{.{ .closed_vus = .{
        .vus = 2,
        .duration = .fromMilliseconds(10),
    } }};
    const result = try swoop.runWithOptions(Scenario, std.testing.allocator, rt.io(), .{
        .plan = .{ .stages = &stages },
    });

    try std.testing.expectEqual(@as(u32, 0b11), seen_vus.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 2), result.peak_active_vus);
}

const StageMetricsScenario = struct {
    pub const options: swoop.Options = .{
        .plan = .{ .stages = &.{.{ .closed_vus = .{
            .vus = 1,
            .duration = .fromMilliseconds(5),
        } }} },
    };

    pub fn run(vu: *swoop.Vu) !void {
        try vu.transaction("stage.work", struct {
            fn call(_: *swoop.Vu) !void {
                try zio.sleep(.fromMilliseconds(1));
            }
        }.call, .{});
    }
};

const RunEvidenceScenario = struct {
    pub const options: swoop.Options = .{
        .plan = .{ .stages = &.{.{ .closed_vus = .{
            .name = "evidence",
            .vus = 1,
            .duration = .fromMilliseconds(1),
        } }} },
        .thresholds = &.{.{ .error_rate = .{ .less_than = 0.1 } }},
        .evidence = .{
            .source_revision = "0123456789abcdef",
            .random_seed = 42,
        },
    };

    pub fn run(_: *swoop.Vu) !void {}
};

test "run evidence metadata is bounded and configuration hash is deterministic" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const first = try swoop.run(RunEvidenceScenario, std.testing.allocator, rt.io());
    const second = try swoop.run(RunEvidenceScenario, std.testing.allocator, rt.io());
    try std.testing.expectEqualStrings(@typeName(RunEvidenceScenario), first.report.metadata.scenarioName());
    try std.testing.expectEqualStrings("0123456789abcdef", first.report.metadata.sourceRevision().?);
    try std.testing.expectEqual(@as(u64, 42), first.report.metadata.random_seed);
    try std.testing.expectEqualStrings(first.report.metadata.configurationHash(), second.report.metadata.configurationHash());
    try std.testing.expectEqual(@as(usize, 64), first.report.metadata.configurationHash().len);

    const changed_threshold_options: swoop.Options = .{
        .plan = RunEvidenceScenario.options.plan,
        .thresholds = &.{.{ .error_rate = .{ .less_than = 0.2 } }},
        .evidence = RunEvidenceScenario.options.evidence,
    };
    const changed_threshold_hash = swoop.evidence.configurationHash(changed_threshold_options);
    try std.testing.expect(!std.mem.eql(
        u8,
        first.report.metadata.configurationHash(),
        &changed_threshold_hash,
    ));

    const changed_stages = [_]swoop.Stage{.{ .closed_vus = .{
        .name = "evidence",
        .vus = 2,
        .duration = .fromMilliseconds(1),
    } }};
    const changed = try swoop.runWithOptions(RunEvidenceScenario, std.testing.allocator, rt.io(), .{
        .plan = .{ .stages = &changed_stages },
        .thresholds = RunEvidenceScenario.options.thresholds,
        .evidence = .{ .scenario_name = "override" },
    });
    try std.testing.expectEqualStrings("override", changed.report.metadata.scenarioName());
    try std.testing.expect(changed.report.metadata.sourceRevision() == null);
    try std.testing.expect(!std.mem.eql(
        u8,
        first.report.metadata.configurationHash(),
        changed.report.metadata.configurationHash(),
    ));
}

test "run evidence resources identify the executable and generator" {
    const builtin = @import("builtin");
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const result = try swoop.run(RunEvidenceScenario, std.testing.allocator, rt.io());
    try std.testing.expectEqualStrings("0.0.1", result.report.metadata.swoopVersion());
    try std.testing.expectEqualStrings("0.1.0", result.report.metadata.talonVersion());
    try std.testing.expectEqualStrings("0.17.0", result.report.metadata.zioVersion());
    try std.testing.expectEqualStrings("0.16.0", result.report.metadata.zigVersion());
    try std.testing.expectEqualStrings(@tagName(builtin.os.tag), result.report.metadata.os());
    try std.testing.expectEqualStrings(@tagName(builtin.cpu.arch), result.report.metadata.arch());
    if (builtin.os.tag == .macos or builtin.os.tag == .linux) {
        try std.testing.expect(result.report.resources.cpu_user_ns != null);
        try std.testing.expect(result.report.resources.cpu_system_ns != null);
        try std.testing.expect(result.report.resources.process_peak_rss_bytes != null);
    }
}

var observed_random = std.atomic.Value(u64).init(0);

const RandomSeedScenario = struct {
    pub const options: swoop.Options = .{
        .plan = .{ .stages = &.{.{ .closed_vus = .{
            .vus = 1,
            .duration = .fromMilliseconds(1),
        } }} },
    };

    pub fn run(vu: *swoop.Vu) !void {
        const value = vu.random().int(u64);
        if (vu.iteration == 0) observed_random.store(value, .monotonic);
    }
};

fn runRandomSeedScenario(rt: *zio.Runtime, seed: u64) !u64 {
    _ = try swoop.runWithOptions(RandomSeedScenario, std.testing.allocator, rt.io(), .{
        .plan = RandomSeedScenario.options.plan,
        .evidence = .{ .random_seed = seed },
    });
    return observed_random.load(.monotonic);
}

test "run evidence random seed controls deterministic VU random streams" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const first = try runRandomSeedScenario(rt, 7);
    const repeated = try runRandomSeedScenario(rt, 7);
    const changed = try runRandomSeedScenario(rt, 8);
    try std.testing.expectEqual(first, repeated);
    try std.testing.expect(first != changed);
}

test "warm-up remains visible but is excluded from measured summary" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{ .executors = .exact(2) });
    defer rt.deinit();

    const stages = [_]swoop.Stage{
        .{ .closed_vus = .{
            .name = "warmup",
            .measurement = .warmup,
            .vus = 1,
            .duration = .fromMilliseconds(5),
        } },
        .{ .closed_vus = .{
            .name = "steady",
            .vus = 1,
            .duration = .fromMilliseconds(5),
        } },
    };
    const result = try swoop.runWithOptions(StageMetricsScenario, std.testing.allocator, rt.io(), .{
        .plan = .{ .stages = &stages },
    });

    try std.testing.expectEqual(@as(usize, 2), result.report.stage_count);
    const warmup = result.report.findStage("warmup").?;
    const steady = result.report.findStage("steady").?;
    try std.testing.expect(warmup.started > 0);
    try std.testing.expect(steady.started > 0);
    try std.testing.expectEqual(steady.started, result.report.started);
    try std.testing.expectEqual(
        steady.findTransaction("stage.work").?.started,
        result.report.findTransaction("stage.work").?.started,
    );
}

var warmup_state_reused = std.atomic.Value(bool).init(false);

const WarmupStateScenario = struct {
    pub const options: swoop.Options = .{
        .plan = .{ .stages = &.{.{ .closed_vus = .{
            .vus = 1,
            .duration = .fromMilliseconds(1),
        } }} },
    };

    pub fn run(vu: *swoop.Vu) !void {
        if (vu.iteration != 0) warmup_state_reused.store(true, .monotonic);
        try vu.transaction("warmup.state", struct {
            fn call(_: *swoop.Vu) !void {
                // A stage ends before this completes, so warmup can perform
                // only one iteration. Any nonzero iteration is from a prior stage.
                try zio.sleep(.fromMilliseconds(10));
            }
        }.call, .{});
    }
};

test "adjacent equal closed-VU stages retain VU state across warmup" {
    warmup_state_reused.store(false, .monotonic);
    const rt = try zio.Runtime.init(std.testing.allocator, .{ .executors = .exact(1) });
    defer rt.deinit();
    const stages = [_]swoop.Stage{
        .{ .closed_vus = .{
            .name = "warmup",
            .measurement = .warmup,
            .vus = 1,
            .duration = .fromMilliseconds(1),
        } },
        .{ .closed_vus = .{
            .name = "measured",
            .vus = 1,
            .duration = .fromMilliseconds(1),
        } },
    };

    _ = try swoop.runWithOptions(WarmupStateScenario, std.testing.allocator, rt.io(), .{
        .plan = .{ .stages = &stages },
    });

    try std.testing.expect(warmup_state_reused.load(.monotonic));
}

test "runtime accepts caller-selected VU counts and durations" {
    const many_vus = [_]swoop.Stage{.{ .closed_vus = .{
        .vus = 1025,
        .duration = .fromMilliseconds(1),
    } }};
    try swoop.runtime.validateOptions(.{
        .plan = .{ .stages = &many_vus },
    });

    const long_run = [_]swoop.Stage{.{ .closed_vus = .{
        .vus = 1,
        .duration = .fromMinutes(24 * 60 + 1),
    } }};
    try swoop.runtime.validateOptions(.{
        .plan = .{ .stages = &long_run },
    });
}

test "open-rate schedule derives exact absolute offsets" {
    const schedule = try swoop.runtime.OpenRateSchedule.init(100, 35 * std.time.ns_per_ms);

    try std.testing.expectEqual(@as(u64, 4), schedule.planned_starts);
    try std.testing.expectEqual(@as(u64, 0), schedule.offsetNs(0));
    try std.testing.expectEqual(@as(u64, 10 * std.time.ns_per_ms), schedule.offsetNs(1));
    try std.testing.expectEqual(@as(u64, 20 * std.time.ns_per_ms), schedule.offsetNs(2));
    try std.testing.expectEqual(@as(u64, 30 * std.time.ns_per_ms), schedule.offsetNs(3));
}

test "runtime validates open-rate resource bounds" {
    const zero_rate = [_]swoop.Stage{.{ .open_rate = .{
        .starts_per_second = 0,
        .duration = .fromMilliseconds(1),
        .max_vus = 1,
    } }};
    try std.testing.expectError(error.InvalidRate, swoop.runtime.validateOptions(.{
        .plan = .{ .stages = &zero_rate },
    }));

    const zero_duration = [_]swoop.Stage{.{ .open_rate = .{
        .starts_per_second = 1,
        .duration = .zero,
        .max_vus = 1,
    } }};
    try std.testing.expectError(error.InvalidDuration, swoop.runtime.validateOptions(.{
        .plan = .{ .stages = &zero_duration },
    }));

    const many_vus = [_]swoop.Stage{.{ .open_rate = .{
        .starts_per_second = 1,
        .duration = .fromMilliseconds(1),
        .max_vus = 1025,
    } }};
    try swoop.runtime.validateOptions(.{
        .plan = .{ .stages = &many_vus },
    });

    const too_many_starts = [_]swoop.Stage{.{ .open_rate = .{
        .starts_per_second = std.math.maxInt(u64),
        .duration = .fromSeconds(2),
        .max_vus = 1,
    } }};
    try std.testing.expectError(error.InvalidRate, swoop.runtime.validateOptions(.{
        .plan = .{ .stages = &too_many_starts },
    }));

    const aggregate_overflow = [_]swoop.Stage{
        .{ .open_rate = .{
            .starts_per_second = std.math.maxInt(u64),
            .duration = .fromMilliseconds(750),
            .max_vus = 1,
        } },
        .{ .open_rate = .{
            .starts_per_second = std.math.maxInt(u64),
            .duration = .fromMilliseconds(750),
            .max_vus = 1,
        } },
    };
    try std.testing.expectError(error.InvalidRate, swoop.runtime.validateOptions(.{
        .plan = .{ .stages = &aggregate_overflow },
    }));
}

const SlowScenario = struct {
    pub const options: swoop.Options = .{
        .plan = .{ .stages = &.{.{ .closed_vus = .{
            .vus = 1,
            .duration = .fromMilliseconds(10),
        } }} },
    };

    pub fn run(_: *swoop.Vu) !void {
        try zio.sleep(.fromMilliseconds(200));
    }
};

test "stage deadline cancels an in-flight iteration" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const result = try swoop.run(SlowScenario, std.testing.allocator, rt.io());
    try std.testing.expectEqual(result.iterations_started, result.iterations_completed + result.iterations_failed + result.iterations_canceled);
    try std.testing.expectEqual(@as(u64, 1), result.iterations_canceled);
}

test "open-rate drop policy exposes VU saturation without exceeding the cap" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{ .executors = .exact(2) });
    defer rt.deinit();

    const stages = [_]swoop.Stage{.{ .open_rate = .{
        .starts_per_second = 1000,
        .duration = .fromMilliseconds(20),
        .max_vus = 1,
        .late_policy = .drop,
    } }};
    const result = try swoop.runWithOptions(SlowScenario, std.testing.allocator, rt.io(), .{
        .plan = .{ .stages = &stages },
    });

    try std.testing.expectEqual(@as(u64, 20), result.planned_starts);
    try std.testing.expectEqual(result.planned_starts, result.actual_starts + result.dropped_starts);
    try std.testing.expect(result.actual_starts > 0);
    try std.testing.expect(result.dropped_starts > 0);
    try std.testing.expect(result.generator_saturated);
    try std.testing.expect(result.peak_active_vus <= 1);
    try std.testing.expectEqual(result.actual_starts, result.report.queue_delay.total_count);
    try std.testing.expectEqual(result.iterations_started, result.iterations_completed + result.iterations_failed + result.iterations_canceled);
    try std.testing.expectEqual(result.actual_starts, result.iterations_started);
    try std.testing.expectEqual(@as(u64, 20 * std.time.ns_per_ms), result.load_duration_ns);
}

const ModeratelySlowScenario = struct {
    pub const options: swoop.Options = .{
        .plan = .{ .stages = &.{.{ .closed_vus = .{
            .vus = 1,
            .duration = .fromMilliseconds(10),
        } }} },
    };

    pub fn run(_: *swoop.Vu) !void {
        try zio.sleep(.fromMilliseconds(5));
    }
};

test "open-rate start-late waits only until the stage deadline" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{ .executors = .exact(2) });
    defer rt.deinit();

    const stages = [_]swoop.Stage{.{ .open_rate = .{
        .starts_per_second = 1000,
        .duration = .fromMilliseconds(50),
        .max_vus = 1,
        .late_policy = .start_late,
    } }};
    const result = try swoop.runWithOptions(ModeratelySlowScenario, std.testing.allocator, rt.io(), .{
        .plan = .{ .stages = &stages },
    });

    try std.testing.expectEqual(@as(u64, 50), result.planned_starts);
    try std.testing.expectEqual(result.planned_starts, result.actual_starts + result.dropped_starts);
    try std.testing.expect(result.actual_starts >= 2);
    try std.testing.expect(result.actual_starts < result.planned_starts);
    try std.testing.expect(result.late_starts > 0);
    try std.testing.expect(result.dropped_starts > 0);
    try std.testing.expect(result.generator_saturated);
    try std.testing.expectEqual(result.actual_starts, result.report.queue_delay.total_count);
    try std.testing.expectEqual(result.iterations_started, result.iterations_completed + result.iterations_failed + result.iterations_canceled);
    try std.testing.expectEqual(@as(u64, 50 * std.time.ns_per_ms), result.load_duration_ns);
}

const ThresholdFailureScenario = struct {
    pub const options: swoop.Options = .{
        .plan = .{ .stages = &.{.{ .closed_vus = .{
            .vus = 1,
            .duration = .fromMilliseconds(5),
        } }} },
        .thresholds = &.{.{ .error_rate = .{ .less_than = 0.01 } }},
    };

    pub fn run(_: *swoop.Vu) !void {
        return error.ExpectedThresholdFailure;
    }
};

test "runtime evaluates Scenario thresholds after merging all shards" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const result = try swoop.run(ThresholdFailureScenario, std.testing.allocator, rt.io());

    try std.testing.expect(result.report.failed > 0);
    try std.testing.expect(!result.report.thresholds_passed);
    try std.testing.expectEqual(@as(usize, 1), result.report.threshold_failure_count);
    try std.testing.expectEqual(@as(usize, 1), result.report.threshold_result_count);
    try std.testing.expectEqual(swoop.threshold.Metric.error_rate, result.report.threshold_results[0].metric);
    try std.testing.expectEqual(@as(f64, 1), result.report.threshold_results[0].observed);
}

test "runtime rejects invalid or inapplicable threshold sets" {
    var too_many: [17]swoop.Threshold = @splat(.{ .error_rate = .{ .less_than = 0.01 } });
    try std.testing.expectError(error.TooManyThresholds, swoop.runtime.validateOptions(.{
        .plan = ThresholdFailureScenario.options.plan,
        .thresholds = &too_many,
    }));

    try std.testing.expectError(error.InvalidThreshold, swoop.runtime.validateOptions(.{
        .plan = ThresholdFailureScenario.options.plan,
        .thresholds = &.{.{ .error_rate = .{ .less_than = std.math.nan(f64) } }},
    }));

    try std.testing.expectError(error.ThresholdRequiresOpenRate, swoop.runtime.validateOptions(.{
        .plan = ThresholdFailureScenario.options.plan,
        .thresholds = &.{.{ .actual_start_ratio = .{ .at_least = 0.99 } }},
    }));
}

test "runtime rejects threshold scopes that cannot produce the metric" {
    const stages = [_]swoop.Stage{
        .{ .closed_vus = .{
            .name = "sessions",
            .vus = 1,
            .duration = .fromMilliseconds(1),
        } },
        .{ .open_rate = .{
            .name = "arrivals",
            .starts_per_second = 1,
            .duration = .fromMilliseconds(1),
            .max_vus = 1,
        } },
    };

    try std.testing.expectError(error.ThresholdRequiresOpenRate, swoop.runtime.validateOptions(.{
        .plan = .{ .stages = &stages },
        .thresholds = &.{.{ .actual_start_ratio = .{
            .at_least = 0.9,
            .scope = .{ .stage = "sessions" },
        } }},
    }));
    try std.testing.expectError(error.UnknownThresholdStage, swoop.runtime.validateOptions(.{
        .plan = .{ .stages = &stages },
        .thresholds = &.{.{ .error_rate = .{
            .less_than = 0.1,
            .scope = .{ .stage = "missing" },
        } }},
    }));
}

var ws_cancel_url: [128]u8 = undefined;
var ws_cancel_url_len: usize = 0;

const CancelWsApp = struct {
    pub fn handle(_: *CancelWsApp, request: *talon.http.Request, response: *talon.http.Response) !void {
        _ = talon.http.ws.upgrade(request, .{}) catch {
            return response.respond("upgrade required\n", .{ .status = .bad_request });
        };
        try zio.sleep(.fromSeconds(1));
    }
};

const WsCancelScenario = struct {
    pub const options: swoop.Options = .{
        .plan = .{ .stages = &.{.{ .closed_vus = .{
            .vus = 1,
            .duration = .fromMilliseconds(20),
        } }} },
    };

    pub fn run(vu: *swoop.Vu) !void {
        var session = try swoop.ws.connect(vu, .{ .url = ws_cancel_url[0..ws_cancel_url_len] });
        defer session.deinit();
        _ = try vu.transaction("ws.block", swoop.ws.receive, .{&session});
    }
};

test "closed-VU cancellation cleans up a blocked WebSocket receive" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var listener = try talon.TcpListener.listen(
        try zio.net.IpAddress.parseIp4("127.0.0.1", 0),
        .{},
    );
    const port = listener.server.socket.address.ip.getPort();
    var url_writer: std.Io.Writer = .fixed(&ws_cancel_url);
    try url_writer.print("ws://127.0.0.1:{d}/ws", .{port});
    ws_cancel_url_len = url_writer.buffered().len;

    const Server = talon.http.Server(CancelWsApp);
    var app: CancelWsApp = .{};
    var server = try Server.init(std.testing.allocator, &app, .{});
    defer server.deinit();

    const Fns = struct {
        fn serve(s: *Server, l: *talon.TcpListener) !void {
            try s.serve(l);
        }
    };
    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{ &server, &listener });

    const result = try swoop.run(WsCancelScenario, std.testing.allocator, rt.io());
    server.shutdown();
    try group.wait();
    try std.testing.expect(!group.hasFailed());
    try std.testing.expectEqual(@as(u64, 1), result.iterations_canceled);
    try std.testing.expectEqual(result.report.websocket.connections_opened, result.report.websocket.connections_closed);
    try std.testing.expectEqual(@as(u64, 0), result.report.websocket.active_connections);
}

var tcp_cancel_port: u16 = 0;

const TcpCancelScenario = struct {
    pub const options: swoop.Options = .{
        .plan = .{ .stages = &.{.{ .open_rate = .{
            .starts_per_second = 20,
            .duration = .fromMilliseconds(20),
            .max_vus = 1,
        } }} },
    };

    pub fn run(vu: *swoop.Vu) !void {
        var stream = try swoop.tcp.connect(vu, .{
            .host = "127.0.0.1",
            .port = tcp_cancel_port,
            .read_timeout = .fromSeconds(1),
        });
        defer stream.deinit();
        var byte: [1]u8 = undefined;
        _ = try vu.transaction("tcp.block", struct {
            fn call(_: *swoop.Vu, tcp_stream: *swoop.tcp.Stream, dest: []u8) !usize {
                return tcp_stream.read(dest);
            }
        }.call, .{ &stream, &byte });
    }
};

test "open-rate cancellation cleans up a blocked TCP read" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var listener = try (try zio.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(.{});
    defer listener.close();
    tcp_cancel_port = listener.socket.address.ip.getPort();

    const Fns = struct {
        fn serve(l: *zio.net.Server) !void {
            var socket = try l.accept(.{});
            defer socket.close();
            try zio.sleep(.fromMilliseconds(100));
        }
    };
    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{&listener});

    const result = try swoop.run(TcpCancelScenario, std.testing.allocator, rt.io());
    try group.wait();
    try std.testing.expect(!group.hasFailed());
    try std.testing.expectEqual(@as(u64, 1), result.iterations_canceled);
    try std.testing.expectEqual(result.report.tcp.connections_opened, result.report.tcp.connections_closed);
    try std.testing.expectEqual(@as(u64, 0), result.report.tcp.active_connections);
}
