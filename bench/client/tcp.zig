const std = @import("std");
const swoop = @import("swoop");
const cli = @import("cli.zig");
const workload = @import("workload.zig");

const payload_bytes: usize = 32;
const connect_timeout_ms: u64 = 10_000;
const read_timeout_ms: u64 = 30_000;
const write_timeout_ms: u64 = 30_000;

const spec: workload.Spec = .{
    .executable = "swoop-tcp",
    .scenario_name = "tcp-benchmark",
    .transaction_name = "tcp.round_trip",
    .description = "Framed TCP echo benchmark.",
    .target_hint = "tcp://host:port",
    .default_vus = 10,
    .default_duration_ms = 10_000,
};

fn validateTarget(target: []const u8) !void {
    _ = swoop.tcp.Target.parse(target) catch return error.InvalidTarget;
}

const Scenario = struct {
    host: []const u8,
    port: u16,
    payload: []const u8,

    pub fn run(self: *const Scenario, vu: *swoop.Vu) !void {
        try vu.transaction("tcp.round_trip", roundTrip, .{self});
    }

    fn roundTrip(self: *const Scenario, vu: *swoop.Vu) !void {
        var stream = try vu.connectTcp(.{
            .host = self.host,
            .port = self.port,
            .timeouts = .{
                .connect = .fromMilliseconds(connect_timeout_ms),
                .read = .fromMilliseconds(read_timeout_ms),
                .write = .fromMilliseconds(write_timeout_ms),
            },
        });
        defer stream.deinit();

        var header: [4]u8 = undefined;
        std.mem.writeInt(u32, &header, @intCast(self.payload.len), .big);
        try stream.writeAll(&header);
        try stream.writeAll(self.payload);
        try stream.flush();

        var reply_header: [4]u8 = undefined;
        _ = try stream.readAtLeast(&reply_header, reply_header.len);
        if (std.mem.readInt(u32, &reply_header, .big) != self.payload.len) return error.UnexpectedResponse;

        var response: [payload_bytes]u8 = undefined;
        _ = try stream.readAtLeast(&response, self.payload.len);
        if (!std.mem.eql(u8, response[0..self.payload.len], self.payload)) return error.UnexpectedResponse;
    }
};

pub fn main(init: std.process.Init) !u8 {
    const raw_args = try init.minimal.args.toSlice(init.arena.allocator());
    const args: []const []const u8 = @ptrCast(raw_args);
    const config = (try cli.parse(args, validateTarget, spec)) orelse {
        try cli.printHelp(init.io, spec);
        return 0;
    };

    const target = try swoop.tcp.Target.parse(config.target);
    var payload: [payload_bytes]u8 = undefined;
    for (&payload, 0..) |*byte, index| byte.* = @intCast(index % 251);
    const scenario: Scenario = .{
        .host = target.host,
        .port = target.port,
        .payload = &payload,
    };

    var stages: [2]swoop.Stage = undefined;
    var thresholds: [3]swoop.Threshold = undefined;
    const options = workload.options(spec, config, &stages, &thresholds);
    return swoop.runMainWithOptions(&scenario, init, options, config.runnerOptions());
}

test "TCP client accepts a positional target and both load models" {
    const defaults = (try cli.parse(&.{ "client", "tcp://load.example.test:443" }, validateTarget, spec)).?;
    try std.testing.expectEqual(@as(u32, 10), defaults.load.closed_vus);
    try std.testing.expectEqual(@as(u64, 10_000), defaults.duration_ms);

    const config = (try cli.parse(&.{
        "client",
        "--vus",
        "2",
        "tcp://load.example.test:443",
    }, validateTarget, spec)).?;
    try std.testing.expectEqualStrings("tcp://load.example.test:443", config.target);
    try std.testing.expectEqual(@as(u32, 2), config.load.closed_vus);
    try std.testing.expectError(
        error.MissingTarget,
        cli.parse(&.{ "client", "--rate", "10" }, validateTarget, spec),
    );
    try std.testing.expectError(
        error.UnknownArgument,
        cli.parse(&.{ "client", "--messages-per-connection", "2", "--rate", "10", "tcp://127.0.0.1:19090" }, validateTarget, spec),
    );
}
