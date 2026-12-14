const std = @import("std");
const swoop = @import("swoop");
const zio = @import("zio");

test "public threshold validation and end-to-end pass/fail verdict" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const stages = [_]swoop.Stage{.{ .closed_vus = .{
        .name = "steady",
        .vus = 1,
        .duration = .fromMilliseconds(5),
    } }};

    try std.testing.expectError(error.InvalidThreshold, swoop.validateOptions(.{
        .plan = .{ .stages = &stages },
        .thresholds = &.{.{ .latency_p99_us = .{ .less_than = 0 } }},
    }));
    try std.testing.expectError(error.InvalidThreshold, swoop.validateOptions(.{
        .plan = .{ .stages = &stages },
        .thresholds = &.{.{ .error_rate = .{ .less_than = 0 } }},
    }));

    const OkScenario = struct {
        pub fn run(vu: *swoop.Vu) !void {
            try vu.transaction("ok", struct {
                fn call(_: *swoop.Vu) !void {}
            }.call, .{});
        }
    };
    var pass_report = try swoop.runWithOptions(OkScenario, std.testing.allocator, rt.io(), .{
        .plan = .{ .stages = &stages },
        .thresholds = &.{
            .{ .latency_p99_us = .{ .less_than = 1_000_000 } },
            .{ .error_rate = .{ .less_than = 0.01 } },
        },
    });
    defer pass_report.deinit();
    try std.testing.expect(pass_report.thresholdsPassed());
    try std.testing.expectEqual(swoop.Verdict.pass, pass_report.conclusion.verdict);

    const FailScenario = struct {
        pub fn run(_: *swoop.Vu) !void {
            return error.Boom;
        }
    };
    var fail_report = try swoop.runWithOptions(FailScenario, std.testing.allocator, rt.io(), .{
        .plan = .{ .stages = &stages },
        .thresholds = &.{.{ .error_rate = .{ .less_than = 0.01 } }},
    });
    defer fail_report.deinit();
    try std.testing.expect(!fail_report.thresholdsPassed());
    try std.testing.expectEqual(swoop.Verdict.fail, fail_report.conclusion.verdict);
}
