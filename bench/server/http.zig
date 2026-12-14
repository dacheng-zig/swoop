const std = @import("std");
const zio = @import("zio");

const port: u16 = 19090;

fn handleClient(stream: zio.net.Stream) void {
    defer stream.close();
    stream.socket.setNoDelay(true) catch {};

    var read_buf: [8 * 1024]u8 = undefined;
    var reader = stream.reader(&read_buf);
    var write_buf: [4 * 1024]u8 = undefined;
    var writer = stream.writer(&write_buf);

    var server = std.http.Server.init(&reader.interface, &writer.interface);
    while (true) {
        var request = server.receiveHead() catch return;
        request.respond("swoop benchmark\n", .{
            .extra_headers = &.{.{
                .name = "content-type",
                .value = "text/plain; charset=utf-8",
            }},
        }) catch return;
        if (!request.head.keep_alive) return;
    }
}

fn signalWatcher(stop: *zio.Event, kind: zio.SignalKind) !void {
    var signal = try zio.Signal.init(kind);
    defer signal.deinit();
    try signal.wait();
    stop.set();
}

fn acceptLoop(listener: *zio.net.Server, clients: *zio.Group) void {
    while (true) {
        const stream = listener.accept(.{}) catch return;
        clients.spawn(handleClient, .{stream}) catch stream.close();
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
    try accept_group.spawn(acceptLoop, .{ &listener, &clients });

    stop.wait() catch {};
    accept_group.cancel();
    clients.cancel();
}
