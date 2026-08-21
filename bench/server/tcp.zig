const std = @import("std");
const talon = @import("talon");
const zio = @import("zio");

const port: u16 = 19090;
const max_payload_size: usize = 1024 * 1024;

const App = struct {};
const Frames = talon.core.framing.LengthPrefixed(.{
    .length_type = u32,
    .endian = .big,
    .max_frame = max_payload_size,
});

const EchoProtocol = struct {
    pub fn serve(connection: anytype, _: *App) !void {
        var frames = Frames.init(connection.reader());
        const writer = connection.writer();
        var header: [4]u8 = undefined;

        while (true) {
            connection.waitReadable(.none) catch return;
            const payload = (try frames.next()) orelse return;
            if (payload.len == 0) return error.InvalidFrame;

            std.mem.writeInt(u32, &header, @intCast(payload.len), .big);
            try writer.writeAll(&header);
            try writer.writeAll(payload);
            try writer.flush();
            if (connection.isShuttingDown()) return;
        }
    }
};

const Server = talon.core.StreamServer(EchoProtocol, App);

fn signalWatcher(server: *Server, kind: zio.SignalKind) !void {
    var signal = try zio.Signal.init(kind);
    defer signal.deinit();
    try signal.wait();
    server.shutdown();
}

pub fn main(init: std.process.Init) !void {
    const runtime = try zio.Runtime.init(init.gpa, .{
        .stack_pool = .{
            .maximum_size = 8 * 1024 * 1024,
            .committed_size = 64 * 1024,
        },
    });
    defer runtime.deinit();

    const address = try zio.net.IpAddress.parseIp4("127.0.0.1", port);
    var listener = try talon.core.TcpListener.listen(address, .{});
    var app: App = .{};
    var server = try Server.init(init.gpa, &app, .{
        .limits = .{ .max_header_size = max_payload_size + 4 },
    });
    defer server.deinit();

    var signals: zio.Group = .init;
    defer signals.cancel();
    try signals.spawn(signalWatcher, .{ &server, zio.SignalKind.interrupt });
    try signals.spawn(signalWatcher, .{ &server, zio.SignalKind.terminate });
    try server.serve(&listener);
}
