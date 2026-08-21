const std = @import("std");
const swoop = @import("swoop");
const cli = @import("cli.zig");
const workload = @import("workload.zig");

var url: []const u8 = "";
var payload: []const u8 = "";
const payload_bytes: usize = 32;
const read_timeout_ms: u64 = 30_000;

const spec: workload.Spec = .{
    .executable = "swoop-client-ws",
    .scenario_name = "websocket-benchmark",
    .transaction_name = "ws.round_trip",
    .description = "WebSocket echo benchmark.",
    .target_hint = "ws:// or wss://",
    .default_vus = 10,
    .default_duration_ms = 10_000,
};

fn validateTarget(target: []const u8) !void {
    _ = swoop.ws.Target.parse(target) catch return error.InvalidTarget;
}

const Scenario = struct {
    pub const options: swoop.Options = .{
        .plan = .{ .stages = &.{.{ .closed_vus = .{
            .vus = 1,
            .duration = .fromMilliseconds(1),
        } }} },
    };

    fn roundTrip(vu: *swoop.Vu) !void {
        var session = try swoop.ws.connect(vu, @as(
            swoop.ws.ConnectOptions,
            .{
                .url = url,
                .read_timeout = .fromMilliseconds(read_timeout_ms),
                .max_message_size = payload.len,
            },
        ));
        defer session.deinit();

        try swoop.ws.sendBinary(vu, &session, payload);
        const message = try swoop.ws.receive(vu, &session);
        switch (message) {
            .binary => |bytes| if (!std.mem.eql(u8, bytes, payload)) return error.UnexpectedResponse,
            .text => return error.UnexpectedResponse,
        }
    }

    pub fn run(vu: *swoop.Vu) !void {
        try vu.transaction("ws.round_trip", roundTrip, .{});
    }
};

pub fn main(init: std.process.Init) !u8 {
    const raw_args = try init.minimal.args.toSlice(init.arena.allocator());
    const args: []const []const u8 = @ptrCast(raw_args);
    const config = (try cli.parse(args, validateTarget, spec)) orelse {
        try cli.printHelp(init.io, spec);
        return 0;
    };

    url = config.target;
    const payload_storage = try init.arena.allocator().alloc(u8, payload_bytes);
    for (payload_storage, 0..) |*byte, index| byte.* = @intCast(index % 251);
    payload = payload_storage;

    var stages: [2]swoop.Stage = undefined;
    var thresholds: [3]swoop.Threshold = undefined;
    const options = workload.options(spec, config, &stages, &thresholds);
    return swoop.runScenarioMainWithOptions(Scenario, init, options);
}

test "WebSocket client accepts a positional target and both load models" {
    const defaults = (try cli.parse(&.{ "client", "wss://load.example.test/echo" }, validateTarget, spec)).?;
    try std.testing.expectEqual(@as(?u32, 10), defaults.vus);
    try std.testing.expectEqual(@as(u64, 10_000), defaults.duration_ms);

    const config = (try cli.parse(&.{
        "client",
        "--vus",
        "2",
        "wss://load.example.test/echo",
    }, validateTarget, spec)).?;
    try std.testing.expectEqualStrings("wss://load.example.test/echo", config.target);
    try std.testing.expectEqual(@as(?u32, 2), config.vus);
    try std.testing.expectError(
        error.MissingTarget,
        cli.parse(&.{ "client", "--rate", "10" }, validateTarget, spec),
    );
    try std.testing.expectError(
        error.ConflictingLoadModels,
        cli.parse(&.{ "client", "--rate", "10", "--vus", "2", "ws://127.0.0.1/" }, validateTarget, spec),
    );
    try std.testing.expectError(
        error.UnknownArgument,
        cli.parse(&.{ "client", "--messages-per-connection", "2", "--rate", "10", "ws://127.0.0.1/" }, validateTarget, spec),
    );
}
