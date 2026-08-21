const std = @import("std");
const swoop = @import("swoop");
const cli = @import("cli.zig");
const workload = @import("workload.zig");

var url: []const u8 = "";
var payload: []const u8 = "";
const payload_bytes: usize = 32;
const read_timeout_ms: u64 = 30_000;

const spec: workload.Spec = .{
    .executable = "swoop-client-ws-message",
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
    pub const options: swoop.Options = .{
        .plan = .{ .stages = &.{.{ .closed_vus = .{
            .vus = 1,
            .duration = .fromMilliseconds(1),
        } }} },
    };

    fn messageRoundTrip(vu: *swoop.Vu, session: *swoop.ws.Session) !void {
        try swoop.ws.sendBinary(vu, session, payload);
        const message = try swoop.ws.receive(vu, session);
        switch (message) {
            .binary => |bytes| if (!std.mem.eql(u8, bytes, payload)) return error.UnexpectedResponse,
            .text => return error.UnexpectedResponse,
        }
    }

    pub fn run(vu: *swoop.Vu) !void {
        var session = try swoop.ws.connect(vu, @as(
            swoop.ws.ConnectOptions,
            .{
                .url = url,
                .read_timeout = .fromMilliseconds(read_timeout_ms),
                .max_message_size = payload.len,
            },
        ));
        defer session.deinit();

        while (true) {
            try vu.transaction("ws.message_round_trip", messageRoundTrip, .{&session});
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

    url = config.target;
    const payload_storage = try init.arena.allocator().alloc(u8, payload_bytes);
    for (payload_storage, 0..) |*byte, index| byte.* = @intCast(index % 251);
    payload = payload_storage;

    var stages: [2]swoop.Stage = undefined;
    var thresholds: [3]swoop.Threshold = undefined;
    const options = workload.options(spec, config, &stages, &thresholds);
    return swoop.runScenarioMainWithOptions(Scenario, init, options);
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
    try std.testing.expectEqual(@as(?u32, 2), config.vus);
    try std.testing.expectError(
        error.UnsupportedLoadModel,
        cli.parse(&.{ "client", "--rate", "10", "ws://127.0.0.1/" }, validateTarget, spec),
    );
}
