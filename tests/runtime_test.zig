const std = @import("std");
const swoop = @import("swoop");
const zio = @import("zio");
const test_server = @import("test_server.zig");

const StatefulScenario = struct {
    seen_vus: std.atomic.Value(u32) = .init(0),

    pub const options: swoop.Options = .{
        .plan = .{ .stages = &.{.{ .closed_vus = .{
            .vus = 3,
            .duration = .fromMilliseconds(20),
        } }} },
    };

    pub fn run(self: *StatefulScenario, vu: *swoop.Vu) !void {
        _ = self.seen_vus.fetchOr(@as(u32, 1) << @intCast(vu.id), .monotonic);
        if (vu.id == 0 and vu.iteration == 0) return error.ExpectedScenarioFailure;
        try vu.transaction("work", work, .{self});
    }

    fn work(_: *StatefulScenario, _: *swoop.Vu) !void {
        try zio.sleep(.fromMilliseconds(1));
    }
};

test "closed VUs run stateful scenario until deadline and account for every iteration" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{ .executors = .exact(2) });
    defer rt.deinit();

    var scenario: StatefulScenario = .{};
    var report = try swoop.run(&scenario, std.testing.allocator, rt.io());
    defer report.deinit();

    try std.testing.expectEqual(@as(u32, 0b111), scenario.seen_vus.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 1), report.iterations_failed);
    try std.testing.expectEqual(report.iterations_started, report.iterations_completed + report.iterations_failed + report.iterations_canceled);
    try std.testing.expectEqual(@as(u32, 3), report.peak_active_vus);
    try std.testing.expect(report.succeeded > 0);
    try std.testing.expect(report.wall_duration_ns >= 20 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(u64, 20 * std.time.ns_per_ms), report.duration_ns);
    try std.testing.expectEqual(@as(u64, 20 * std.time.ns_per_ms), report.totalLoadDurationNs());
    try std.testing.expectEqualDeep(swoop.WebSocketMetrics{}, report.websocket);
    try std.testing.expectEqualDeep(swoop.TcpMetrics{}, report.tcp);
}

test "runtime accepts safe plan overrides and by-value scenarios" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{ .executors = .exact(2) });
    defer rt.deinit();
    const stages = [_]swoop.Stage{.{ .closed_vus = .{
        .vus = 2,
        .duration = .fromMilliseconds(10),
    } }};
    var scenario: StatefulScenario = .{};
    var report = try swoop.runWithOptions(&scenario, std.testing.allocator, rt.io(), .{
        .plan = .{ .stages = &stages },
    });
    defer report.deinit();

    try std.testing.expectEqual(@as(u32, 0b11), scenario.seen_vus.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 2), report.peak_active_vus);
}

test "scoped TransactionScope records successes, failures, and implicit aborts" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const ScopedScenario = struct {
        pub fn run(vu: *swoop.Vu) !void {
            var ok = vu.begin("scoped.ok");
            defer ok.deinit();
            ok.succeed();

            var fail = vu.begin("scoped.fail");
            defer fail.deinit();
            fail.fail(error.UnexpectedStatus);

            var aborted = vu.begin("scoped.abort");
            aborted.deinit();
        }
    };

    const stages = [_]swoop.Stage{.{ .closed_vus = .{
        .vus = 1,
        .duration = .fromMilliseconds(5),
    } }};
    var report = try swoop.runWithOptions(ScopedScenario, std.testing.allocator, rt.io(), .{
        .plan = .{ .stages = &stages },
    });
    defer report.deinit();

    try std.testing.expect(report.findTransaction("scoped.ok").?.succeeded > 0);
    try std.testing.expect(report.findTransaction("scoped.fail").?.failed > 0);
    try std.testing.expect(report.findTransaction("scoped.abort").?.failed > 0);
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

    var first = try swoop.run(RunEvidenceScenario, std.testing.allocator, rt.io());
    defer first.deinit();
    var second = try swoop.run(RunEvidenceScenario, std.testing.allocator, rt.io());
    defer second.deinit();

    try std.testing.expectEqualStrings(@typeName(RunEvidenceScenario), first.metadata.scenarioName());
    try std.testing.expectEqualStrings("0123456789abcdef", first.metadata.sourceRevision().?);
    try std.testing.expectEqual(@as(u64, 42), first.metadata.random_seed);
    try std.testing.expectEqualStrings(first.metadata.configurationHash(), second.metadata.configurationHash());
    try std.testing.expectEqual(@as(usize, 64), first.metadata.configurationHash().len);

    const changed_stages = [_]swoop.Stage{.{ .closed_vus = .{
        .name = "evidence",
        .vus = 2,
        .duration = .fromMilliseconds(1),
    } }};
    var changed = try swoop.runWithOptions(RunEvidenceScenario, std.testing.allocator, rt.io(), .{
        .plan = .{ .stages = &changed_stages },
        .thresholds = RunEvidenceScenario.options.thresholds,
        .evidence = .{ .scenario_name = "override" },
    });
    defer changed.deinit();
    try std.testing.expectEqualStrings("override", changed.metadata.scenarioName());
    try std.testing.expect(changed.metadata.sourceRevision() == null);
    try std.testing.expect(!std.mem.eql(
        u8,
        first.metadata.configurationHash(),
        changed.metadata.configurationHash(),
    ));
}

test "run evidence resources identify the executable and generator" {
    const builtin = @import("builtin");
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var report = try swoop.run(RunEvidenceScenario, std.testing.allocator, rt.io());
    defer report.deinit();
    try std.testing.expectEqualStrings("0.1.0", report.metadata.swoopVersion());
    try std.testing.expectEqualStrings("0.20.1", report.metadata.zioVersion());
    try std.testing.expectEqualStrings(builtin.zig_version_string, report.metadata.zigVersion());
    try std.testing.expectEqualStrings(@tagName(builtin.target.os.tag), report.metadata.os());
    try std.testing.expectEqualStrings(@tagName(builtin.target.cpu.arch), report.metadata.arch());
    if (builtin.target.os.tag == .macos or builtin.target.os.tag == .linux) {
        try std.testing.expect(report.resources.cpu_user_ns != null);
        try std.testing.expect(report.resources.cpu_system_ns != null);
        try std.testing.expect(report.resources.process_peak_rss_bytes != null);
    }
}

const RandomSeedScenario = struct {
    observed: std.atomic.Value(u64) = .init(0),

    pub fn run(self: *RandomSeedScenario, vu: *swoop.Vu) !void {
        const value = vu.random().int(u64);
        if (vu.iteration == 0) self.observed.store(value, .monotonic);
    }
};

fn runRandomSeedScenario(rt: *zio.Runtime, seed: u64) !u64 {
    var scenario: RandomSeedScenario = .{};
    const stages = [_]swoop.Stage{.{ .closed_vus = .{
        .vus = 1,
        .duration = .fromMilliseconds(1),
    } }};
    var report = try swoop.runWithOptions(&scenario, std.testing.allocator, rt.io(), .{
        .plan = .{ .stages = &stages },
        .evidence = .{ .random_seed = seed },
    });
    defer report.deinit();
    return scenario.observed.load(.monotonic);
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
    var report = try swoop.runWithOptions(StageMetricsScenario, std.testing.allocator, rt.io(), .{
        .plan = .{ .stages = &stages },
    });
    defer report.deinit();

    try std.testing.expectEqual(@as(usize, 2), report.stageSlice().len);
    const warmup = report.findStage("warmup").?;
    const steady = report.findStage("steady").?;
    try std.testing.expect(warmup.started > 0);
    try std.testing.expect(steady.started > 0);
    try std.testing.expectEqual(steady.started, report.started);
    try std.testing.expectEqual(
        steady.findTransaction("stage.work").?.started,
        report.findTransaction("stage.work").?.started,
    );
    try std.testing.expectEqual(@as(u64, 5 * std.time.ns_per_ms), report.duration_ns);
    try std.testing.expectEqual(@as(u64, 10 * std.time.ns_per_ms), report.totalLoadDurationNs());
}

test "adjacent equal closed-VU and open-rate stages retain VU state across warmup" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{ .executors = .exact(1) });
    defer rt.deinit();

    const WarmupStateScenario = struct {
        reused: std.atomic.Value(bool) = .init(false),

        pub fn run(self: *@This(), vu: *swoop.Vu) !void {
            if (vu.iteration != 0) self.reused.store(true, .monotonic);
            try vu.transaction("warmup.state", struct {
                fn call(_: *swoop.Vu) !void {
                    try zio.sleep(.fromMilliseconds(10));
                }
            }.call, .{});
        }
    };

    var closed_scenario: WarmupStateScenario = .{};
    const closed_stages = [_]swoop.Stage{
        .{ .closed_vus = .{ .name = "warmup", .measurement = .warmup, .vus = 1, .duration = .fromMilliseconds(1) } },
        .{ .closed_vus = .{ .name = "measured", .vus = 1, .duration = .fromMilliseconds(1) } },
    };
    var closed_report = try swoop.runWithOptions(&closed_scenario, std.testing.allocator, rt.io(), .{
        .plan = .{ .stages = &closed_stages },
    });
    defer closed_report.deinit();
    try std.testing.expect(closed_scenario.reused.load(.monotonic));

    var open_scenario: WarmupStateScenario = .{};
    const open_stages = [_]swoop.Stage{
        .{ .open_rate = .{ .name = "warmup", .measurement = .warmup, .starts_per_second = 100, .duration = .fromMilliseconds(5), .max_vus = 1 } },
        .{ .open_rate = .{ .name = "measured", .starts_per_second = 100, .duration = .fromMilliseconds(5), .max_vus = 1 } },
    };
    var open_report = try swoop.runWithOptions(&open_scenario, std.testing.allocator, rt.io(), .{
        .plan = .{ .stages = &open_stages },
    });
    defer open_report.deinit();
    try std.testing.expect(open_scenario.reused.load(.monotonic));
}

test "runtime accepts caller-selected VU counts and durations" {
    const many_vus = [_]swoop.Stage{.{ .closed_vus = .{
        .vus = 1025,
        .duration = .fromMilliseconds(1),
    } }};
    try swoop.validateOptions(.{ .plan = .{ .stages = &many_vus } });

    const long_run = [_]swoop.Stage{.{ .closed_vus = .{
        .vus = 1,
        .duration = .fromMinutes(24 * 60 + 1),
    } }};
    try swoop.validateOptions(.{ .plan = .{ .stages = &long_run } });
}

test "runtime validates open-rate resource bounds" {
    const zero_rate = [_]swoop.Stage{.{ .open_rate = .{
        .starts_per_second = 0,
        .duration = .fromMilliseconds(1),
        .max_vus = 1,
    } }};
    try std.testing.expectError(error.InvalidRate, swoop.validateOptions(.{
        .plan = .{ .stages = &zero_rate },
    }));

    const zero_duration = [_]swoop.Stage{.{ .open_rate = .{
        .starts_per_second = 1,
        .duration = .zero,
        .max_vus = 1,
    } }};
    try std.testing.expectError(error.InvalidDuration, swoop.validateOptions(.{
        .plan = .{ .stages = &zero_duration },
    }));

    const many_vus = [_]swoop.Stage{.{ .open_rate = .{
        .starts_per_second = 1,
        .duration = .fromMilliseconds(1),
        .max_vus = 1025,
    } }};
    try swoop.validateOptions(.{ .plan = .{ .stages = &many_vus } });

    const too_many_starts = [_]swoop.Stage{.{ .open_rate = .{
        .starts_per_second = std.math.maxInt(u64),
        .duration = .fromSeconds(2),
        .max_vus = 1,
    } }};
    try std.testing.expectError(error.InvalidRate, swoop.validateOptions(.{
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
    try std.testing.expectError(error.InvalidRate, swoop.validateOptions(.{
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

    var report = try swoop.run(SlowScenario, std.testing.allocator, rt.io());
    defer report.deinit();
    try std.testing.expectEqual(report.iterations_started, report.iterations_completed + report.iterations_failed + report.iterations_canceled);
    try std.testing.expectEqual(@as(u64, 1), report.iterations_canceled);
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
    var report = try swoop.runWithOptions(SlowScenario, std.testing.allocator, rt.io(), .{
        .plan = .{ .stages = &stages },
    });
    defer report.deinit();

    try std.testing.expectEqual(@as(u64, 20), report.planned_starts);
    try std.testing.expectEqual(report.planned_starts, report.actual_starts + report.dropped_starts);
    try std.testing.expect(report.actual_starts > 0);
    try std.testing.expect(report.dropped_starts > 0);
    try std.testing.expect(report.generatorSaturated());
    try std.testing.expect(report.peak_active_vus <= 1);
    try std.testing.expectEqual(report.actual_starts, report.queueDelayCount());
    try std.testing.expectEqual(report.iterations_started, report.iterations_completed + report.iterations_failed + report.iterations_canceled);
    try std.testing.expectEqual(report.actual_starts, report.iterations_started);
    try std.testing.expectEqual(@as(u64, 20 * std.time.ns_per_ms), report.duration_ns);
}

const ModeratelySlowScenario = struct {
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
    var report = try swoop.runWithOptions(ModeratelySlowScenario, std.testing.allocator, rt.io(), .{
        .plan = .{ .stages = &stages },
    });
    defer report.deinit();

    try std.testing.expectEqual(@as(u64, 50), report.planned_starts);
    try std.testing.expectEqual(report.planned_starts, report.actual_starts + report.dropped_starts);
    try std.testing.expect(report.actual_starts >= 2);
    try std.testing.expect(report.actual_starts < report.planned_starts);
    try std.testing.expect(report.late_starts > 0);
    try std.testing.expect(report.dropped_starts > 0);
    try std.testing.expect(report.generatorSaturated());
    try std.testing.expectEqual(report.actual_starts, report.queueDelayCount());
    try std.testing.expectEqual(report.iterations_started, report.iterations_completed + report.iterations_failed + report.iterations_canceled);
    try std.testing.expectEqual(@as(u64, 50 * std.time.ns_per_ms), report.duration_ns);
}

test "healthy open-rate run is not falsely flagged as saturated by sub-ms timer jitter" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const FastScenario = struct {
        pub fn run(vu: *swoop.Vu) !void {
            try vu.transaction("noop", struct {
                fn call(_: *swoop.Vu) !void {}
            }.call, .{});
        }
    };

    const stages = [_]swoop.Stage{.{ .open_rate = .{
        .starts_per_second = 5000,
        .duration = .fromMilliseconds(40),
        .max_vus = 16,
        .late_policy = .drop,
    } }};
    var report = try swoop.runWithOptions(FastScenario, std.testing.allocator, rt.io(), .{
        .plan = .{ .stages = &stages },
        .thresholds = &.{.{ .actual_start_ratio = .{ .at_least = 0.99 } }},
    });
    defer report.deinit();

    try std.testing.expectEqual(report.planned_starts, report.actual_starts);
    try std.testing.expectEqual(@as(u64, 0), report.dropped_starts);
    try std.testing.expect(!report.generatorSaturated());
    try std.testing.expectEqual(swoop.Verdict.pass, report.conclusion.verdict);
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

    var report = try swoop.run(ThresholdFailureScenario, std.testing.allocator, rt.io());
    defer report.deinit();

    try std.testing.expect(report.failed > 0);
    try std.testing.expect(!report.thresholdsPassed());
    try std.testing.expectEqual(@as(usize, 1), report.threshold_failure_count);
    try std.testing.expectEqual(@as(usize, 1), report.thresholdResults().len);
    try std.testing.expectEqual(@as(f64, 1), report.thresholdResults()[0].observed);
}

test "runtime rejects invalid or inapplicable threshold sets" {
    var too_many: [17]swoop.Threshold = @splat(.{ .error_rate = .{ .less_than = 0.01 } });
    try std.testing.expectError(error.TooManyThresholds, swoop.validateOptions(.{
        .plan = ThresholdFailureScenario.options.plan,
        .thresholds = &too_many,
    }));

    try std.testing.expectError(error.InvalidThreshold, swoop.validateOptions(.{
        .plan = ThresholdFailureScenario.options.plan,
        .thresholds = &.{.{ .error_rate = .{ .less_than = std.math.nan(f64) } }},
    }));

    try std.testing.expectError(error.ThresholdRequiresOpenRate, swoop.validateOptions(.{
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

    try std.testing.expectError(error.ThresholdRequiresOpenRate, swoop.validateOptions(.{
        .plan = .{ .stages = &stages },
        .thresholds = &.{.{ .actual_start_ratio = .{
            .at_least = 0.9,
            .stage = "sessions",
        } }},
    }));
    try std.testing.expectError(error.UnknownThresholdStage, swoop.validateOptions(.{
        .plan = .{ .stages = &stages },
        .thresholds = &.{.{ .error_rate = .{
            .less_than = 0.1,
            .scope = .{ .stage = "missing" },
        } }},
    }));
}

const CancelWsApp = struct {
    pub fn handleWs(_: *CancelWsApp, _: *test_server.WsSocket) !void {
        try zio.sleep(.fromSeconds(1));
    }
};

test "closed-VU cancellation cleans up a blocked WebSocket receive" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const Server = test_server.LoopbackServer(CancelWsApp);
    var app: CancelWsApp = .{};
    var server = try Server.init(&app);
    defer server.deinit();
    const port = server.port();
    var url_buf: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "ws://127.0.0.1:{d}/ws", .{port});

    const WsCancelScenario = struct {
        url: []const u8,

        pub fn run(self: *const @This(), vu: *swoop.Vu) !void {
            var session = try vu.connectWs(.{ .url = self.url });
            defer session.deinit();
            _ = try vu.transaction("ws.block", struct {
                fn call(_: *swoop.Vu, s: *swoop.ws.Session) !swoop.ws.Session.Message {
                    return s.receive();
                }
            }.call, .{&session});
        }
    };

    const Fns = struct {
        fn serve(s: *Server) void {
            s.serve();
        }
    };
    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{&server});

    const stages = [_]swoop.Stage{.{ .closed_vus = .{
        .vus = 1,
        .duration = .fromMilliseconds(20),
    } }};
    const scenario: WsCancelScenario = .{ .url = url };
    var report = try swoop.runWithOptions(&scenario, std.testing.allocator, rt.io(), .{
        .plan = .{ .stages = &stages },
    });
    defer report.deinit();

    server.shutdown();
    try group.wait();
    try std.testing.expect(!group.hasFailed());
    try std.testing.expectEqual(@as(u64, 1), report.iterations_canceled);
    try std.testing.expectEqual(report.websocket.connections_opened, report.websocket.connections_closed);
    try std.testing.expectEqual(@as(u64, 0), report.websocket.active_connections);
}

test "open-rate cancellation cleans up a blocked TCP read" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var listener = try (try zio.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(.{});
    defer listener.close();
    const port = listener.socket.address.ip.getPort();

    const TcpCancelScenario = struct {
        port: u16,

        pub fn run(self: *const @This(), vu: *swoop.Vu) !void {
            var stream = try vu.connectTcp(.{
                .host = "127.0.0.1",
                .port = self.port,
                .timeouts = .{ .read = .fromSeconds(1) },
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

    const stages = [_]swoop.Stage{.{ .open_rate = .{
        .starts_per_second = 20,
        .duration = .fromMilliseconds(20),
        .max_vus = 1,
    } }};
    const scenario: TcpCancelScenario = .{ .port = port };
    var report = try swoop.runWithOptions(&scenario, std.testing.allocator, rt.io(), .{
        .plan = .{ .stages = &stages },
    });
    defer report.deinit();

    try group.wait();
    try std.testing.expect(!group.hasFailed());
    try std.testing.expectEqual(@as(u64, 1), report.iterations_canceled);
    try std.testing.expectEqual(report.tcp.connections_opened, report.tcp.connections_closed);
    try std.testing.expectEqual(@as(u64, 0), report.tcp.active_connections);
}

test "caught transaction failure does not suppress subsequent iteration errors and scope.finish preserves error" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const Scenario = struct {
        pub fn run(vu: *swoop.Vu) !void {
            if (vu.iteration > 0) {
                try zio.sleep(.fromMilliseconds(20));
                return;
            }
            vu.transaction("soft_fail", struct {
                fn call(_: *swoop.Vu) !void {
                    return error.SoftFailure;
                }
            }.call, .{}) catch {};

            var scope = vu.begin("scoped_timeout");
            defer scope.deinit();
            _ = scope.finish(@as(swoop.http.RequestError!void, error.HttpTimeout)) catch {};

            return error.FatalAfterCatch;
        }
    };

    const stages = [_]swoop.Stage{.{ .closed_vus = .{
        .vus = 1,
        .duration = .fromMilliseconds(10),
    } }};
    var report = try swoop.runWithOptions(Scenario, std.testing.allocator, rt.io(), .{
        .plan = .{ .stages = &stages },
    });
    defer report.deinit();

    try std.testing.expectEqual(@as(u64, 3), report.failed);
    const samples = report.errorSamples();
    try std.testing.expectEqual(@as(usize, 3), samples.len);
    try std.testing.expectEqualStrings("SoftFailure", samples[0].messageSlice());
    try std.testing.expectEqual(swoop.ErrorCode.timeout, samples[1].code);
    try std.testing.expectEqualStrings("FatalAfterCatch", samples[2].messageSlice());
}

test "VuState persists across adjacent warmup and measured stages and cleans up once" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const PersistentScenario = struct {
        const Self = @This();

        inits: std.atomic.Value(u32) = .init(0),
        deinits: std.atomic.Value(u32) = .init(0),

        pub const VuState = struct {
            owner: *Self,
            uses: u64 = 0,

            pub fn init(self: *Self, _: *swoop.Vu) !VuState {
                _ = self.inits.fetchAdd(1, .acq_rel);
                return .{ .owner = self };
            }

            pub fn deinit(state: *VuState) void {
                _ = state.owner.deinits.fetchAdd(1, .acq_rel);
            }
        };

        pub fn run(_: *Self, vu: *swoop.Vu, state: *VuState) !void {
            state.uses += 1;
            try vu.transaction("tick", struct {
                fn call(_: *swoop.Vu) !void {
                    try zio.sleep(.fromMilliseconds(1));
                }
            }.call, .{});
        }
    };

    var scenario: PersistentScenario = .{};
    const stages = [_]swoop.Stage{
        .{ .closed_vus = .{ .name = "warmup", .measurement = .warmup, .vus = 2, .duration = .fromMilliseconds(5) } },
        .{ .closed_vus = .{ .name = "measured", .vus = 2, .duration = .fromMilliseconds(5) } },
    };
    var report = try swoop.runWithOptions(&scenario, std.testing.allocator, rt.io(), .{
        .plan = .{ .stages = &stages },
    });
    defer report.deinit();

    try std.testing.expectEqual(@as(u32, 2), scenario.inits.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), scenario.deinits.load(.acquire));
    try std.testing.expect(report.iterations_completed > 0);
}

test "nested transactions record per-transaction metrics without double-counting top-level requests" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const NestedScenario = struct {
        pub fn run(vu: *swoop.Vu) !void {
            try vu.transaction("checkout", checkout, .{});
        }

        fn checkout(vu: *swoop.Vu) !void {
            try vu.transaction("validate", step, .{});
            try vu.transaction("charge", step, .{});
        }

        fn step(_: *swoop.Vu) !void {}
    };

    var report = try test_server.runOnce(NestedScenario, rt.io(), 30);
    defer report.deinit();

    // Only the outer transaction counts toward top-level requests/latency.
    try std.testing.expectEqual(@as(u64, 1), report.succeeded);
    try std.testing.expectEqual(@as(u64, 1), report.latency.total_count);
    try std.testing.expectEqual(@as(u64, 1), report.findTransaction("checkout").?.succeeded);
    try std.testing.expectEqual(@as(u64, 1), report.findTransaction("validate").?.succeeded);
    try std.testing.expectEqual(@as(u64, 1), report.findTransaction("charge").?.succeeded);
}

test "reused worker pools re-seed per-VU PRNG deterministically per stage" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const TwoStageProbe = struct {
        first_by_stage: [2]u64 = .{ 0, 0 },

        pub fn run(self: *@This(), vu: *swoop.Vu) !void {
            const draw = vu.random().int(u64);
            if (vu.iteration == 0) self.first_by_stage[0] = draw;
            self.first_by_stage[1] = draw;
            try zio.sleep(.fromMilliseconds(2));
        }
    };

    var first: TwoStageProbe = .{};
    var second: TwoStageProbe = .{};
    const stages_a = [_]swoop.Stage{
        .{ .open_rate = .{ .name = "warmup", .measurement = .warmup, .starts_per_second = 100, .duration = .fromMilliseconds(10), .max_vus = 1 } },
        .{ .open_rate = .{ .name = "measured", .starts_per_second = 1, .duration = .fromMilliseconds(20), .max_vus = 1 } },
    };
    const stages_b = [_]swoop.Stage{
        .{ .open_rate = .{ .name = "warmup", .measurement = .warmup, .starts_per_second = 200, .duration = .fromMilliseconds(10), .max_vus = 1 } },
        .{ .open_rate = .{ .name = "measured", .starts_per_second = 1, .duration = .fromMilliseconds(20), .max_vus = 1 } },
    };
    var rep_a = try swoop.runWithOptions(&first, std.testing.allocator, rt.io(), .{
        .plan = .{ .stages = &stages_a },
        .evidence = .{ .random_seed = 777 },
    });
    defer rep_a.deinit();
    var rep_b = try swoop.runWithOptions(&second, std.testing.allocator, rt.io(), .{
        .plan = .{ .stages = &stages_b },
        .evidence = .{ .random_seed = 777 },
    });
    defer rep_b.deinit();

    // Regardless of how many warmup iterations ran, measured stage (stage_index=1) starts with the exact same seed.
    try std.testing.expectEqual(first.first_by_stage[1], second.first_by_stage[1]);
}

test "runtime rejects duplicate stage names" {
    const duplicate = [_]swoop.Stage{
        .{ .closed_vus = .{ .name = "steady", .vus = 1, .duration = .fromMilliseconds(1) } },
        .{ .closed_vus = .{ .name = "steady", .vus = 1, .duration = .fromMilliseconds(1) } },
    };
    try std.testing.expectError(error.DuplicateStageName, swoop.validateOptions(.{
        .plan = .{ .stages = &duplicate },
    }));
}

test "same-error untracked failure after caught transaction is still recorded and generic receiver works" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const Scenario = struct {
        marker: u32 = 7,

        fn genericStep(self: anytype, _: *swoop.Vu) anyerror!void {
            if (self.marker != 7) return error.UnexpectedMarker;
        }

        pub fn run(self: *const @This(), vu: *swoop.Vu) !void {
            if (vu.iteration > 0) {
                try zio.sleep(.fromMilliseconds(20));
                return;
            }
            try vu.transaction("generic.ok", genericStep, .{self});
            vu.transaction("tx.bad", struct {
                fn call(v: *swoop.Vu) !void {
                    _ = try v.http.request(.{
                        .origin = .{ .scheme = .http, .host = "127.0.0.1", .port = 80 },
                        .target = "/bad\r\npath",
                    });
                }
            }.call, .{}) catch {};

            // Untracked request failing with the exact same error code must not be suppressed.
            _ = try vu.http.request(.{
                .origin = .{ .scheme = .http, .host = "127.0.0.1", .port = 80 },
                .target = "/also\r\nbad",
            });
        }
    };

    const stages = [_]swoop.Stage{.{ .closed_vus = .{
        .vus = 1,
        .duration = .fromMilliseconds(10),
    } }};
    const scenario: Scenario = .{};
    var report = try swoop.runWithOptions(&scenario, std.testing.allocator, rt.io(), .{
        .plan = .{ .stages = &stages },
    });
    defer report.deinit();

    try std.testing.expectEqual(@as(u64, 1), report.findTransaction("generic.ok").?.succeeded);
    try std.testing.expectEqual(@as(u64, 2), report.failed);
}
