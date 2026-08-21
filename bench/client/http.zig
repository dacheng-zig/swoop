const std = @import("std");
const swoop = @import("swoop");
const cli = @import("cli.zig");
const workload = @import("workload.zig");

var target_origin: swoop.http.Origin = undefined;
var request_target: []const u8 = "";

const spec: workload.Spec = .{
    .executable = "swoop-client-http",
    .scenario_name = "http-benchmark",
    .transaction_name = "http.get",
    .description = "HTTP benchmark.",
    .target_hint = "http:// or https://",
    .default_vus = 10,
    .default_duration_ms = 10_000,
};

const Scenario = struct {
    pub const options: swoop.Options = .{
        .plan = .{ .stages = &.{.{ .closed_vus = .{
            .vus = 1,
            .duration = .fromMilliseconds(1),
        } }} },
    };

    pub fn run(vu: *swoop.Vu) !void {
        try vu.transaction("http.get", struct {
            fn call(v: *swoop.Vu) !void {
                var response = try v.http.get(target_origin, request_target);
                defer response.deinit();
                try v.check.status(&response, 200);
                _ = try response.finish();
            }
        }.call, .{});
    }
};

fn validateTarget(target: []const u8) !void {
    _ = swoop.http.Target.parse(target) catch return error.InvalidTarget;
}

pub fn main(init: std.process.Init) !u8 {
    const raw_args = try init.minimal.args.toSlice(init.arena.allocator());
    const args: []const []const u8 = @ptrCast(raw_args);
    const config = (try cli.parse(args, validateTarget, spec)) orelse {
        try cli.printHelp(init.io, spec);
        return 0;
    };

    const target = swoop.http.Target.parse(config.target) catch return error.InvalidTarget;
    target_origin = .{
        .scheme = switch (target.scheme) {
            .http => .http,
            .https => .https,
        },
        .host = target.host,
        .port = target.port,
    };
    request_target = target.request_target;

    var stages: [2]swoop.Stage = undefined;
    var thresholds: [3]swoop.Threshold = undefined;
    const options = workload.options(spec, config, &stages, &thresholds);
    return swoop.runScenarioMainWithOptions(Scenario, init, options);
}

test "HTTP client accepts a positional target and both load models" {
    const defaults = (try cli.parse(&.{ "client", "https://load.example.test/health" }, validateTarget, spec)).?;
    try std.testing.expectEqual(@as(?u32, 10), defaults.vus);
    try std.testing.expectEqual(@as(u64, 10_000), defaults.duration_ms);

    const config = (try cli.parse(&.{ "client", "--vus", "2", "https://load.example.test/health" }, validateTarget, spec)).?;
    try std.testing.expectEqualStrings("https://load.example.test/health", config.target);
    try std.testing.expectEqual(@as(?u32, 2), config.vus);
    try std.testing.expectError(error.MissingTarget, cli.parse(&.{ "client", "--rate", "10" }, validateTarget, spec));
    try std.testing.expectError(
        error.UnknownArgument,
        cli.parse(&.{ "client", "--url", "https://load.example.test/health", "--rate", "10" }, validateTarget, spec),
    );
}
