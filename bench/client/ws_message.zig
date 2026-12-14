const std = @import("std");
const swoop = @import("swoop");
const cli = @import("cli.zig");
const workload = @import("workload.zig");

const payload_bytes: usize = 32;
const read_timeout_ms: u64 = 30_000;

const spec: workload.Spec = .{
    .executable = "swoop-ws-message",
    .scenario_name = "websocket-message-benchmark",
    .transaction_name = "ws.message_round_trip",
    .description = "Persistent WebSocket message echo benchmark.",
    .target_hint = "ws:// or wss://",
    .load_models = .closed_vus,
};

fn validateTarget(target: []const u8) !void {
    _ = swoop.ws.Target.parse(target) catch return error.InvalidTarget;
}

const Scenario = struct {
    url: []const u8,
    payload: []const u8,

    pub const VuState = struct {
        session: swoop.ws.Session,

        pub fn init(self: *const Scenario, vu: *swoop.Vu) !VuState {
            return .{
                .session = try vu.connectWs(.{
                    .url = self.url,
                    .timeouts = .{ .read = .fromMilliseconds(read_timeout_ms) },
                    .max_message_size = self.payload.len,
                }),
            };
        }

        pub fn deinit(state: *VuState) void {
            state.session.deinit();
        }
    };

    pub fn run(self: *const Scenario, vu: *swoop.Vu, state: *VuState) !void {
        try vu.transaction("ws.message_round_trip", messageRoundTrip, .{ self, &state.session });
    }

    fn messageRoundTrip(self: *const Scenario, _: *swoop.Vu, session: *swoop.ws.Session) !void {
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

    var payload: [payload_bytes]u8 = undefined;
    for (&payload, 0..) |*byte, index| byte.* = @intCast(index % 251);
    const scenario: Scenario = .{
        .url = config.target,
        .payload = &payload,
    };

    var stages: [2]swoop.Stage = undefined;
    var thresholds: [3]swoop.Threshold = undefined;
    const options = workload.options(spec, config, &stages, &thresholds);
    return swoop.runMainWithOptions(&scenario, init, options, config.runnerOptions());
}

test "WebSocket message client accepts only the closed-VU load model" {
    try std.testing.expectError(
        error.MissingLoadModel,
        cli.parse(&.{ "client", "ws://127.0.0.1/" }, validateTarget, spec),
    );

    const config = (try cli.parse(&.{
        "client",
        "--vus",
        "2",
        "wss://load.example.test/echo",
    }, validateTarget, spec)).?;
    try std.testing.expectEqualStrings("wss://load.example.test/echo", config.target);
    try std.testing.expectEqual(@as(u32, 2), config.load.closed_vus);
    try std.testing.expectError(
        error.UnsupportedLoadModel,
        cli.parse(&.{ "client", "--rate", "10", "ws://127.0.0.1/" }, validateTarget, spec),
    );
}
