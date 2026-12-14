const std = @import("std");
const swoop = @import("swoop");
const zio = @import("zio");

const port: u16 = 19090;
const max_message_size: usize = 4096;

fn handleClient(stream: zio.net.Stream) void {
    defer stream.close();
    stream.socket.setNoDelay(true) catch {};

    var read_buf: [8 * 1024]u8 = undefined;
    var reader = stream.reader(&read_buf);
    var write_buf: [4 * 1024]u8 = undefined;
    var writer = stream.writer(&write_buf);

    var http_server = std.http.Server.init(&reader.interface, &writer.interface);
    var req = http_server.receiveHead() catch return;

    var ws_key: ?[]const u8 = null;
    var it = req.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-key")) {
            ws_key = h.value;
            break;
        }
    }
    const key = ws_key orelse {
        req.respond("upgrade required\n", .{ .status = .bad_request }) catch {};
        return;
    };

    var accept: [28]u8 = undefined;
    swoop.ws.computeAccept(key, &accept);
    writer.interface.print(
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n",
        .{&accept},
    ) catch return;
    writer.interface.flush() catch return;

    var payload: [max_message_size]u8 = undefined;
    while (true) {
        var b: [2]u8 = undefined;
        reader.interface.readSliceAll(&b) catch return;
        const opcode: u4 = @truncate(b[0] & 0x0F);
        const masked = (b[1] & 0x80) != 0;
        const len7: u7 = @truncate(b[1] & 0x7F);
        const frame_len: usize = switch (len7) {
            126 => blk: {
                var ext: [2]u8 = undefined;
                reader.interface.readSliceAll(&ext) catch return;
                break :blk std.mem.readInt(u16, &ext, .big);
            },
            127 => return,
            else => len7,
        };
        if (!masked or frame_len > max_message_size) return;

        var mask: [4]u8 = undefined;
        reader.interface.readSliceAll(&mask) catch return;
        if (frame_len > 0) {
            reader.interface.readSliceAll(payload[0..frame_len]) catch return;
            for (0..frame_len) |i| payload[i] ^= mask[i & 3];
        }

        switch (opcode) {
            0x1, 0x2 => writeServerFrame(&writer.interface, opcode, payload[0..frame_len]) catch return,
            0x9 => writeServerFrame(&writer.interface, 0xA, payload[0..frame_len]) catch return,
            0xA => {},
            0x8 => {
                writeServerFrame(&writer.interface, 0x8, &.{ 0x03, 0xE8 }) catch {};
                return;
            },
            else => return,
        }
    }
}

fn writeServerFrame(w: *std.Io.Writer, opcode: u4, data: []const u8) !void {
    var hdr: [4]u8 = undefined;
    var hdr_len: usize = 2;
    hdr[0] = 0x80 | @as(u8, opcode);
    if (data.len < 126) {
        hdr[1] = @intCast(data.len);
    } else {
        hdr[1] = 126;
        std.mem.writeInt(u16, hdr[2..4], @intCast(data.len), .big);
        hdr_len = 4;
    }
    try w.writeAll(hdr[0..hdr_len]);
    if (data.len > 0) try w.writeAll(data);
    try w.flush();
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
