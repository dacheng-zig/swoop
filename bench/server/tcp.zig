const std = @import("std");
const swoop = @import("swoop");
const zio = @import("zio");

const port: u16 = 19090;
const max_payload_size: usize = 64 * 1024;

const Frames = swoop.tcp.framing.LengthPrefixed(.{
    .length_type = u32,
    .endian = .big,
    .max_frame = max_payload_size,
});

fn handleClient(allocator: std.mem.Allocator, stream: zio.net.Stream) void {
    defer stream.close();
    stream.socket.setNoDelay(true) catch {};

    const read_buf = allocator.alloc(u8, max_payload_size + 4) catch return;
    defer allocator.free(read_buf);
    var reader = stream.reader(read_buf);

    var write_buf: [4 * 1024]u8 = undefined;
    var writer = stream.writer(&write_buf);

    var frames = Frames.init(&reader.interface);
    var header: [4]u8 = undefined;
    while (true) {
        const payload = (frames.next() catch return) orelse return;
        if (payload.len == 0) return;

        std.mem.writeInt(u32, &header, @intCast(payload.len), .big);
        writer.interface.writeAll(&header) catch return;
        writer.interface.writeAll(payload) catch return;
        writer.interface.flush() catch return;
    }
}

fn signalWatcher(stop: *zio.Event, kind: zio.SignalKind) !void {
    var signal = try zio.Signal.init(kind);
    defer signal.deinit();
    try signal.wait();
    stop.set();
}

fn acceptLoop(allocator: std.mem.Allocator, listener: *zio.net.Server, clients: *zio.Group) void {
    while (true) {
        const stream = listener.accept(.{}) catch return;
        clients.spawn(handleClient, .{ allocator, stream }) catch stream.close();
    }
}

pub fn main(init: std.process.Init) !void {
    const rt = try zio.Runtime.init(init.gpa, .{
        .stack_pool = .{
            .maximum_size = 8 * 1024 * 1024,
            .committed_size = 64 * 1024,
        },
    });
    defer rt.deinit();

    const address = try zio.net.IpAddress.parseIp4("127.0.0.1", port);
    var listener = try address.listen(.{ .reuse_address = true });
    defer listener.close();

    var stop: zio.Event = .init;
    var signals: zio.Group = .init;
    defer signals.cancel();
    try signals.spawn(signalWatcher, .{ &stop, zio.SignalKind.interrupt });
    try signals.spawn(signalWatcher, .{ &stop, zio.SignalKind.terminate });

    var clients: zio.Group = .init;
    defer clients.cancel();
    var accept_group: zio.Group = .init;
    defer accept_group.cancel();
    try accept_group.spawn(acceptLoop, .{ init.gpa, &listener, &clients });

    stop.wait() catch {};
    accept_group.cancel();
    clients.cancel();
}
