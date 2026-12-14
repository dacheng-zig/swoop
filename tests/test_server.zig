//! Minimal zero-dependency loopback HTTP & WebSocket test server built on
//! `zio.net` + Zig `std.http.Server` for integration tests.

const std = @import("std");
const swoop = @import("swoop");
const zio = @import("zio");

/// Runs `scenario` for exactly one arrival (`planned_starts == 1` at t=0) via
/// the public `swoop.runWithOptions` API.
pub fn runOnce(scenario: anytype, io: std.Io, window_ms: u64) !swoop.Report {
    const stages = [_]swoop.Stage{.{ .open_rate = .{
        .starts_per_second = 1,
        .duration = .fromMilliseconds(window_ms),
        .max_vus = 1,
    } }};
    return swoop.runWithOptions(scenario, std.testing.allocator, io, .{
        .plan = .{ .stages = &stages },
    });
}

pub const WsMessage = union(enum) {
    text: []const u8,
    binary: []const u8,
};

pub const WsSocket = struct {
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    buf: [4096]u8 = undefined,

    pub fn read(self: *WsSocket) !?WsMessage {
        while (true) {
            var b: [2]u8 = undefined;
            self.reader.readSliceAll(&b) catch |err| switch (err) {
                error.EndOfStream => return null,
                else => return err,
            };
            const opcode: u4 = @truncate(b[0] & 0x0F);
            const masked = (b[1] & 0x80) != 0;
            const len7: u7 = @truncate(b[1] & 0x7F);
            const len: usize = switch (len7) {
                126 => blk: {
                    var ext: [2]u8 = undefined;
                    try self.reader.readSliceAll(&ext);
                    break :blk std.mem.readInt(u16, &ext, .big);
                },
                127 => return error.FrameTooLarge,
                else => len7,
            };
            if (!masked or len > self.buf.len) return error.InvalidFrame;
            var mask: [4]u8 = undefined;
            try self.reader.readSliceAll(&mask);
            if (len > 0) {
                try self.reader.readSliceAll(self.buf[0..len]);
                for (0..len) |i| self.buf[i] ^= mask[i & 3];
            }
            switch (opcode) {
                0x1 => return .{ .text = self.buf[0..len] },
                0x2 => return .{ .binary = self.buf[0..len] },
                0x9 => try self.writeFrame(0xA, self.buf[0..len]),
                0xA => continue,
                0x8 => {
                    self.writeFrame(0x8, &.{ 0x03, 0xE8 }) catch {};
                    return null;
                },
                else => return error.InvalidFrame,
            }
        }
    }

    pub fn writeText(self: *WsSocket, data: []const u8) !void {
        try self.writeFrame(0x1, data);
    }

    pub fn writeBinary(self: *WsSocket, data: []const u8) !void {
        try self.writeFrame(0x2, data);
    }

    pub fn writePing(self: *WsSocket, data: []const u8) !void {
        try self.writeFrame(0x9, data);
    }

    pub fn close(self: *WsSocket, code: u16, reason: []const u8) !void {
        var payload: [125]u8 = undefined;
        const n = @min(reason.len, 123);
        std.mem.writeInt(u16, payload[0..2], code, .big);
        @memcpy(payload[2 .. 2 + n], reason[0..n]);
        try self.writeFrame(0x8, payload[0 .. 2 + n]);
    }

    fn writeFrame(self: *WsSocket, opcode: u4, data: []const u8) !void {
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
        try self.writer.writeAll(hdr[0..hdr_len]);
        if (data.len > 0) try self.writer.writeAll(data);
        try self.writer.flush();
    }
};

pub fn upgradeWs(req: *std.http.Server.Request, reader: *std.Io.Reader, writer: *std.Io.Writer) !WsSocket {
    var ws_key: ?[]const u8 = null;
    var it = req.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-key")) {
            ws_key = h.value;
            break;
        }
    }
    const key = ws_key orelse return error.MissingWebSocketKey;
    var accept: [28]u8 = undefined;
    swoop.ws.computeAccept(key, &accept);
    try writer.print(
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n",
        .{&accept},
    );
    try writer.flush();
    return .{ .reader = reader, .writer = writer };
}

pub fn LoopbackServer(comptime App: type) type {
    return struct {
        listener: zio.net.Server,
        app: *App,
        stop_event: zio.Event = .init,
        closed: bool = false,

        const Self = @This();

        pub fn init(app: *App) !Self {
            const addr = try zio.net.IpAddress.parseIp4("127.0.0.1", 0);
            const listener = try addr.listen(.{});
            return .{ .listener = listener, .app = app };
        }

        pub fn port(self: *const Self) u16 {
            return self.listener.socket.address.ip.getPort();
        }

        pub fn shutdown(self: *Self) void {
            self.stop_event.set();
        }

        pub fn deinit(self: *Self) void {
            self.stop_event.set();
            if (!self.closed) {
                self.closed = true;
                self.listener.close();
            }
        }

        pub fn serve(self: *Self) void {
            var group: zio.Group = .init;
            var clients: zio.Group = .init;
            group.spawn(acceptLoop, .{ self, &clients }) catch {
                self.closeListener();
                return;
            };
            self.stop_event.wait() catch {};
            // Cancel the pending accept() BEFORE closing the listening socket.
            group.cancel();
            clients.cancel();
            self.closeListener();
        }

        fn closeListener(self: *Self) void {
            if (!self.closed) {
                self.closed = true;
                self.listener.close();
            }
        }

        fn acceptLoop(self: *Self, clients: *zio.Group) void {
            while (!self.stop_event.isSet()) {
                const stream = self.listener.accept(.{}) catch return;
                clients.spawn(handleConn, .{ self.app, stream }) catch stream.close();
            }
        }

        fn handleConn(app: *App, stream: zio.net.Stream) void {
            defer stream.close();
            stream.socket.setNoDelay(true) catch {};
            var read_buf: [16 * 1024]u8 = undefined;
            var reader = stream.reader(&read_buf);
            var write_buf: [4 * 1024]u8 = undefined;
            var writer = stream.writer(&write_buf);

            if (comptime @hasDecl(App, "handleWs")) {
                var http_server = std.http.Server.init(&reader.interface, &writer.interface);
                var req = http_server.receiveHead() catch return;
                var ws = upgradeWs(&req, &reader.interface, &writer.interface) catch {
                    req.respond("upgrade required\n", .{ .status = .bad_request }) catch {};
                    return;
                };
                app.handleWs(&ws) catch {};
                return;
            }

            var http_server = std.http.Server.init(&reader.interface, &writer.interface);
            while (true) {
                var req = http_server.receiveHead() catch return;
                app.handle(&req) catch return;
                if (!req.head.keep_alive) return;
            }
        }
    };
}
