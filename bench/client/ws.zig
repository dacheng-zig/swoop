const std = @import("std");
const swoop = @import("swoop");
const cli = @import("cli.zig");
const workload = @import("workload.zig");

const payload_bytes: usize = 32;
const read_timeout_ms: u64 = 30_000;

const spec: workload.Spec = .{
    .executable = "swoop-ws",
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
    target: swoop.ws.Target,
    payload: []const u8,

    pub fn run(self: *const Scenario, vu: *swoop.Vu) !void {
        try vu.transaction("ws.round_trip", roundTrip, .{self});
    }

    fn roundTrip(self: *const Scenario, vu: *swoop.Vu) !void {
        var session = try vu.connectWsTarget(.{
            .target = self.target,
            .timeouts = .{ .read = .fromMilliseconds(read_timeout_ms) },
            .max_message_size = self.payload.len,
        });
        defer session.deinit();

        try session.sendBinary(self.payload);
        const message = try session.receive();
        switch (message) {
            .binary => |bytes| if (!std.mem.eql(u8, bytes, self.payload)) return error.UnexpectedResponse,
            .text => return error.UnexpectedResponse,
        }
    }
};

pub fn main(init: std.process.Init) !u8 {
    const raw_args = try init.minimal.args.toSlice(init.arena.allocator());
    const args: []const []const u8 = @ptrCast(raw_args);
    const config = (try cli.parse(args, validateTarget, spec)) orelse {
        try cli.printHelp(init.io, spec);
        return 0;
    };

    const target = swoop.ws.Target.parse(config.target) catch return error.InvalidTarget;
    var payload: [payload_bytes]u8 = undefined;
    for (&payload, 0..) |*byte, index| byte.* = @intCast(index % 251);
    const scenario: Scenario = .{
        .target = target,
        .payload = &payload,
    };

    var stages: [2]swoop.Stage = undefined;
    var thresholds: [3]swoop.Threshold = undefined;
    const options = workload.options(spec, config, &stages, &thresholds);
    return swoop.runMainWithOptions(&scenario, init, options, config.runnerOptions());
}

test "WebSocket client accepts a positional target and both load models" {
    const defaults = (try cli.parse(&.{ "client", "wss://load.example.test/echo" }, validateTarget, spec)).?;
    try std.testing.expectEqual(@as(u32, 10), defaults.load.closed_vus);
    try std.testing.expectEqual(@as(u64, 10_000), defaults.duration_ms);

    const config = (try cli.parse(&.{
        "client",
        "--vus",
        "2",
        "wss://load.example.test/echo",
    }, validateTarget, spec)).?;
    try std.testing.expectEqualStrings("wss://load.example.test/echo", config.target);
    try std.testing.expectEqual(@as(u32, 2), config.load.closed_vus);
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
