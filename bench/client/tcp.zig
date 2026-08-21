const std = @import("std");
const swoop = @import("swoop");
const cli = @import("cli.zig");
const workload = @import("workload.zig");

var host: []const u8 = "";
var port: u16 = 0;
var payload: []const u8 = "";
const payload_bytes: usize = 32;
const connect_timeout_ms: u64 = 10_000;
const read_timeout_ms: u64 = 30_000;
const write_timeout_ms: u64 = 30_000;

const spec: workload.Spec = .{
    .executable = "swoop-client-tcp",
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
    pub const options: swoop.Options = .{
        .plan = .{ .stages = &.{.{ .closed_vus = .{
            .vus = 1,
            .duration = .fromMilliseconds(1),
        } }} },
    };

    fn sendFrame(_: *swoop.Vu, stream: *swoop.tcp.Stream, header: *const [4]u8) !void {
        try stream.writeAll(header);
        try stream.writeAll(payload);
        try stream.flush();
    }

    fn receiveFrame(_: *swoop.Vu, stream: *swoop.tcp.Stream, response: []u8) !void {
        var header: [4]u8 = undefined;
        _ = try stream.readAtLeast(&header, header.len);
        if (std.mem.readInt(u32, &header, .big) != payload.len) return error.UnexpectedResponse;
        _ = try stream.readAtLeast(response, response.len);
        if (!std.mem.eql(u8, response, payload)) return error.UnexpectedResponse;
    }

    fn roundTrip(vu: *swoop.Vu) !void {
        var stream = try swoop.tcp.connect(vu, @as(
            swoop.tcp.ConnectOptions,
            .{
                .host = host,
                .port = port,
                .connect_timeout = .fromMilliseconds(connect_timeout_ms),
                .read_timeout = .fromMilliseconds(read_timeout_ms),
                .write_timeout = .fromMilliseconds(write_timeout_ms),
            },
        ));
        defer stream.deinit();

        const response = vu.environment.allocator.alloc(u8, payload.len) catch return error.TcpResourceLimit;
        defer vu.environment.allocator.free(response);
        var header: [4]u8 = undefined;
        std.mem.writeInt(u32, &header, @intCast(payload.len), .big);
        try sendFrame(vu, &stream, &header);
        try receiveFrame(vu, &stream, response);
    }

    pub fn run(vu: *swoop.Vu) !void {
        try vu.transaction("tcp.round_trip", roundTrip, .{});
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
    host = target.host;
    port = target.port;
    const payload_storage = try init.arena.allocator().alloc(u8, payload_bytes);
    for (payload_storage, 0..) |*byte, index| byte.* = @intCast(index % 251);
    payload = payload_storage;

    var stages: [2]swoop.Stage = undefined;
    var thresholds: [3]swoop.Threshold = undefined;
    const options = workload.options(spec, config, &stages, &thresholds);
    return swoop.runScenarioMainWithOptions(Scenario, init, options);
}

test "TCP client accepts a positional target and both load models" {
    const defaults = (try cli.parse(&.{ "client", "tcp://load.example.test:443" }, validateTarget, spec)).?;
    try std.testing.expectEqual(@as(?u32, 10), defaults.vus);
    try std.testing.expectEqual(@as(u64, 10_000), defaults.duration_ms);

    const config = (try cli.parse(&.{
        "client",
        "--vus",
        "2",
        "tcp://load.example.test:443",
    }, validateTarget, spec)).?;
    try std.testing.expectEqualStrings("tcp://load.example.test:443", config.target);
    try std.testing.expectEqual(@as(?u32, 2), config.vus);
    try std.testing.expectError(
        error.MissingTarget,
        cli.parse(&.{ "client", "--rate", "10" }, validateTarget, spec),
    );
    try std.testing.expectError(
        error.UnknownArgument,
        cli.parse(&.{ "client", "--messages-per-connection", "2", "--rate", "10", "tcp://127.0.0.1:19090" }, validateTarget, spec),
    );
}
