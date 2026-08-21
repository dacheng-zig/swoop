const std = @import("std");
const swoop = @import("swoop");
const talon = @import("talon");
const zio = @import("zio");

const EchoApp = struct {
    pub fn handle(_: *EchoApp, request: *talon.http.Request, response: *talon.http.Response) !void {
        var socket = talon.http.ws.upgrade(request, .{}) catch {
            return response.respond("upgrade required\n", .{ .status = .bad_request });
        };
        while (try socket.read()) |message| switch (message) {
            .text => |text| try socket.writeText(text),
            .binary => |bytes| try socket.writeBinary(bytes),
        };
    }
};

test "WebSocket connect uses the production client and accounts lifecycle once" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var listener = try talon.TcpListener.listen(
        try zio.net.IpAddress.parseIp4("127.0.0.1", 0),
        .{},
    );
    const port = listener.server.socket.address.ip.getPort();

    const Server = talon.http.Server(EchoApp);
    var app: EchoApp = .{};
    var server = try Server.init(std.testing.allocator, &app, .{});
    defer server.deinit();

    const Fns = struct {
        fn serve(s: *Server, l: *talon.TcpListener) !void {
            try s.serve(l);
        }

        fn exercise(io: std.Io, p: u16, s: *Server) !void {
            defer s.shutdown();
            var environment = try swoop.http.Environment.initSystem(std.testing.allocator, io);
            defer environment.deinit();
            var protocol_state: swoop.metrics.ProtocolState = .{};
            var shard: swoop.metrics.Shard = .{};
            var vu = swoop.Vu.init(&environment, &protocol_state, 0, &shard);
            defer vu.deinit();

            var url_storage: [128]u8 = undefined;
            var url_writer: std.Io.Writer = .fixed(&url_storage);
            try url_writer.print("ws://127.0.0.1:{d}/ws", .{p});
            var session = try swoop.ws.connect(&vu, .{ .url = url_writer.buffered() });

            try std.testing.expectEqual(@as(u64, 1), shard.websocket.connections_opened);
            try std.testing.expectEqual(@as(u64, 1), protocol_state.websocket_active.load(.acquire));
            try std.testing.expectEqual(@as(u64, 1), protocol_state.websocket_peak.load(.acquire));

            session.deinit();
            session.deinit();
            try std.testing.expectEqual(@as(u64, 1), shard.websocket.connections_closed);
            try std.testing.expectEqual(@as(u64, 0), protocol_state.websocket_active.load(.acquire));
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{ &server, &listener });
    try group.spawn(Fns.exercise, .{ rt.io(), port, &server });
    try group.wait();
    try std.testing.expect(!group.hasFailed());
}

test "WebSocket text and binary operations meter application payloads" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var listener = try talon.TcpListener.listen(
        try zio.net.IpAddress.parseIp4("127.0.0.1", 0),
        .{},
    );
    const port = listener.server.socket.address.ip.getPort();

    const Server = talon.http.Server(EchoApp);
    var app: EchoApp = .{};
    var server = try Server.init(std.testing.allocator, &app, .{});
    defer server.deinit();

    const Fns = struct {
        fn serve(s: *Server, l: *talon.TcpListener) !void {
            try s.serve(l);
        }

        fn exercise(io: std.Io, p: u16, s: *Server) !void {
            defer s.shutdown();
            var environment = try swoop.http.Environment.initSystem(std.testing.allocator, io);
            defer environment.deinit();
            var protocol_state: swoop.metrics.ProtocolState = .{};
            var shard: swoop.metrics.Shard = .{};
            var vu = swoop.Vu.init(&environment, &protocol_state, 0, &shard);
            defer vu.deinit();

            var url_storage: [128]u8 = undefined;
            var url_writer: std.Io.Writer = .fixed(&url_storage);
            try url_writer.print("ws://127.0.0.1:{d}/ws", .{p});
            var session = try swoop.ws.connect(&vu, .{ .url = url_writer.buffered() });
            defer session.deinit();

            try swoop.ws.sendText(&vu, &session, "hello");
            const first = try swoop.ws.receive(&vu, &session);
            var first_copy: [5]u8 = undefined;
            switch (first) {
                .text => |text| @memcpy(&first_copy, text),
                .binary => return error.ExpectedTextMessage,
            }

            const binary = [_]u8{ 0xde, 0xad, 0xbe, 0xef };
            try swoop.ws.sendBinary(&vu, &session, &binary);
            const second = try swoop.ws.receive(&vu, &session);
            switch (second) {
                .text => return error.ExpectedBinaryMessage,
                .binary => |bytes| try std.testing.expectEqualSlices(u8, &binary, bytes),
            }

            try std.testing.expectEqualStrings("hello", &first_copy);
            try std.testing.expectEqual(@as(u64, 2), shard.websocket.messages_sent);
            try std.testing.expectEqual(@as(u64, 2), shard.websocket.messages_received);
            try std.testing.expectEqual(@as(u64, 9), shard.websocket.payload_bytes_sent);
            try std.testing.expectEqual(@as(u64, 9), shard.websocket.payload_bytes_received);
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{ &server, &listener });
    try group.spawn(Fns.exercise, .{ rt.io(), port, &server });
    try group.wait();
    try std.testing.expect(!group.hasFailed());
}

const PingApp = struct {
    pub fn handle(_: *PingApp, request: *talon.http.Request, response: *talon.http.Response) !void {
        var socket = talon.http.ws.upgrade(request, .{}) catch {
            return response.respond("upgrade required\n", .{ .status = .bad_request });
        };
        while (try socket.read()) |message| switch (message) {
            .binary => |bytes| try socket.writeBinary(bytes),
            .text => |text| {
                if (std.mem.eql(u8, text, "trigger")) {
                    try socket.writePing("server-probe");
                    try socket.writeText("after-ping");
                } else {
                    try socket.writeText(text);
                }
            },
        };
    }
};

test "WebSocket control frames stay out of messages and close is idempotent" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var listener = try talon.TcpListener.listen(
        try zio.net.IpAddress.parseIp4("127.0.0.1", 0),
        .{},
    );
    const port = listener.server.socket.address.ip.getPort();

    const Server = talon.http.Server(PingApp);
    var app: PingApp = .{};
    var server = try Server.init(std.testing.allocator, &app, .{});
    defer server.deinit();

    const Fns = struct {
        fn serve(s: *Server, l: *talon.TcpListener) !void {
            try s.serve(l);
        }

        fn expectText(message: swoop.ws.Session.Message, expected: []const u8) !void {
            switch (message) {
                .text => |text| try std.testing.expectEqualStrings(expected, text),
                .binary => return error.ExpectedTextMessage,
            }
        }

        fn exercise(io: std.Io, p: u16, s: *Server) !void {
            defer s.shutdown();
            var environment = try swoop.http.Environment.initSystem(std.testing.allocator, io);
            defer environment.deinit();
            var protocol_state: swoop.metrics.ProtocolState = .{};
            var shard: swoop.metrics.Shard = .{};
            var vu = swoop.Vu.init(&environment, &protocol_state, 0, &shard);
            defer vu.deinit();

            var url_storage: [128]u8 = undefined;
            var url_writer: std.Io.Writer = .fixed(&url_storage);
            try url_writer.print("ws://127.0.0.1:{d}/ws", .{p});
            var session = try swoop.ws.connect(&vu, .{ .url = url_writer.buffered() });

            try swoop.ws.ping(&vu, &session, "client-probe");
            try swoop.ws.sendText(&vu, &session, "echo");
            try expectText(try swoop.ws.receive(&vu, &session), "echo");

            try swoop.ws.sendText(&vu, &session, "trigger");
            try expectText(try swoop.ws.receive(&vu, &session), "after-ping");
            try std.testing.expectEqual(@as(u64, 1), shard.websocket.pings_sent);

            var too_large: [126]u8 = @splat('x');
            try std.testing.expectError(error.WsResourceLimit, swoop.ws.ping(&vu, &session, &too_large));
            try std.testing.expectEqual(@as(u64, 1), shard.websocket.pings_sent);

            try swoop.ws.close(&vu, &session);
            try swoop.ws.close(&vu, &session);
            session.deinit();
            session.deinit();
            try std.testing.expectEqual(@as(u64, 1), shard.websocket.connections_closed);
            try std.testing.expectEqual(@as(u64, 0), protocol_state.websocket_active.load(.acquire));
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{ &server, &listener });
    try group.spawn(Fns.exercise, .{ rt.io(), port, &server });
    try group.wait();
    try std.testing.expect(!group.hasFailed());
}

const CloseApp = struct {
    pub fn handle(_: *CloseApp, request: *talon.http.Request, response: *talon.http.Response) !void {
        var socket = talon.http.ws.upgrade(request, .{}) catch {
            return response.respond("upgrade required\n", .{ .status = .bad_request });
        };
        try socket.close(.normal, "bye");
    }
};

test "WebSocket optional and strict receive distinguish peer close" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var listener = try talon.TcpListener.listen(
        try zio.net.IpAddress.parseIp4("127.0.0.1", 0),
        .{},
    );
    const port = listener.server.socket.address.ip.getPort();

    const Server = talon.http.Server(CloseApp);
    var app: CloseApp = .{};
    var server = try Server.init(std.testing.allocator, &app, .{});
    defer server.deinit();

    const Fns = struct {
        fn serve(s: *Server, l: *talon.TcpListener) !void {
            try s.serve(l);
        }

        fn exercise(io: std.Io, p: u16, s: *Server) !void {
            defer s.shutdown();
            var environment = try swoop.http.Environment.initSystem(std.testing.allocator, io);
            defer environment.deinit();
            var protocol_state: swoop.metrics.ProtocolState = .{};
            var shard: swoop.metrics.Shard = .{};
            var vu = swoop.Vu.init(&environment, &protocol_state, 0, &shard);
            defer vu.deinit();

            var url_storage: [128]u8 = undefined;
            var url_writer: std.Io.Writer = .fixed(&url_storage);
            try url_writer.print("ws://127.0.0.1:{d}/ws", .{p});
            const url = url_writer.buffered();

            var optional_session = try swoop.ws.connect(&vu, .{ .url = url });
            defer optional_session.deinit();
            try std.testing.expectEqual(@as(?swoop.ws.Session.Message, null), try swoop.ws.receiveOptional(&vu, &optional_session));

            var strict_session = try swoop.ws.connect(&vu, .{ .url = url });
            defer strict_session.deinit();
            try std.testing.expectError(
                error.WsRemoteClosed,
                vu.transaction("ws.close", swoop.ws.receive, .{&strict_session}),
            );

            try std.testing.expectEqual(swoop.metrics.ErrorCode.remote_closed, shard.error_samples[0].code);
            try std.testing.expectEqual(@as(u64, 2), shard.websocket.connections_opened);
            try std.testing.expectEqual(@as(u64, 2), shard.websocket.connections_closed);
            try std.testing.expectEqual(@as(u64, 0), protocol_state.websocket_active.load(.acquire));
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{ &server, &listener });
    try group.spawn(Fns.exercise, .{ rt.io(), port, &server });
    try group.wait();
    try std.testing.expect(!group.hasFailed());
}

const SilentApp = struct {
    pub fn handle(_: *SilentApp, request: *talon.http.Request, response: *talon.http.Response) !void {
        _ = talon.http.ws.upgrade(request, .{}) catch {
            return response.respond("upgrade required\n", .{ .status = .bad_request });
        };
        try zio.sleep(.fromMilliseconds(100));
    }
};

test "WebSocket read timeout preserves the transport cause" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var listener = try talon.TcpListener.listen(
        try zio.net.IpAddress.parseIp4("127.0.0.1", 0),
        .{},
    );
    const port = listener.server.socket.address.ip.getPort();

    const Server = talon.http.Server(SilentApp);
    var app: SilentApp = .{};
    var server = try Server.init(std.testing.allocator, &app, .{});
    defer server.deinit();

    const Fns = struct {
        fn serve(s: *Server, l: *talon.TcpListener) !void {
            try s.serve(l);
        }

        fn exercise(io: std.Io, p: u16, s: *Server) !void {
            defer s.shutdown();
            var environment = try swoop.http.Environment.initSystem(std.testing.allocator, io);
            defer environment.deinit();
            var protocol_state: swoop.metrics.ProtocolState = .{};
            var shard: swoop.metrics.Shard = .{};
            var vu = swoop.Vu.init(&environment, &protocol_state, 0, &shard);
            defer vu.deinit();

            var url_storage: [128]u8 = undefined;
            var url_writer: std.Io.Writer = .fixed(&url_storage);
            try url_writer.print("ws://127.0.0.1:{d}/ws", .{p});
            var session = try swoop.ws.connect(&vu, .{
                .url = url_writer.buffered(),
                .read_timeout = .fromMilliseconds(10),
            });

            try std.testing.expectError(
                error.WsTimeout,
                vu.transaction("ws.timeout", swoop.ws.receive, .{&session}),
            );
            session.deinit();
            try std.testing.expectEqual(swoop.metrics.ErrorCode.timeout, shard.error_samples[0].code);
            try std.testing.expectEqual(@as(u64, 0), protocol_state.websocket_active.load(.acquire));
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{ &server, &listener });
    try group.spawn(Fns.exercise, .{ rt.io(), port, &server });
    try group.wait();
    try std.testing.expect(!group.hasFailed());
}

const OversizeApp = struct {
    pub fn handle(_: *OversizeApp, request: *talon.http.Request, response: *talon.http.Response) !void {
        var socket = talon.http.ws.upgrade(request, .{}) catch {
            return response.respond("upgrade required\n", .{ .status = .bad_request });
        };
        var payload: [65]u8 = @splat('x');
        try socket.writeBinary(&payload);
        _ = try socket.read();
    }
};

test "WebSocket oversized inbound message retires the closed session" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var listener = try talon.TcpListener.listen(
        try zio.net.IpAddress.parseIp4("127.0.0.1", 0),
        .{},
    );
    const port = listener.server.socket.address.ip.getPort();

    const Server = talon.http.Server(OversizeApp);
    var app: OversizeApp = .{};
    var server = try Server.init(std.testing.allocator, &app, .{});
    defer server.deinit();

    const Fns = struct {
        fn serve(s: *Server, l: *talon.TcpListener) !void {
            try s.serve(l);
        }

        fn exercise(io: std.Io, p: u16, s: *Server) !void {
            defer s.shutdown();
            var environment = try swoop.http.Environment.initSystem(std.testing.allocator, io);
            defer environment.deinit();
            var protocol_state: swoop.metrics.ProtocolState = .{};
            var shard: swoop.metrics.Shard = .{};
            var vu = swoop.Vu.init(&environment, &protocol_state, 0, &shard);
            defer vu.deinit();

            var url_storage: [128]u8 = undefined;
            var url_writer: std.Io.Writer = .fixed(&url_storage);
            try url_writer.print("ws://127.0.0.1:{d}/ws", .{p});
            var session = try swoop.ws.connect(&vu, .{
                .url = url_writer.buffered(),
                .max_message_size = 64,
            });
            defer session.deinit();

            try std.testing.expectError(
                error.WsResourceLimit,
                vu.transaction("ws.limit", swoop.ws.receive, .{&session}),
            );
            try std.testing.expectEqual(swoop.metrics.ErrorCode.resource_limit, shard.error_samples[0].code);
            try std.testing.expectEqual(@as(u64, 1), shard.websocket.connections_closed);
            try std.testing.expectEqual(@as(u64, 0), protocol_state.websocket_active.load(.acquire));
            session.deinit();
            try std.testing.expectEqual(@as(u64, 1), shard.websocket.connections_closed);
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{ &server, &listener });
    try group.spawn(Fns.exercise, .{ rt.io(), port, &server });
    try group.wait();
    try std.testing.expect(!group.hasFailed());
}

test "WSS handshake failures retain M1 TLS classification" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var listener = try (try zio.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(.{});
    defer listener.close();
    const port = listener.socket.address.ip.getPort();

    const Fns = struct {
        fn serve(l: *zio.net.Server) !void {
            var stream = try l.accept(.{});
            defer stream.close();
            stream.writeAll(
                "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n",
                .fromSeconds(1),
            ) catch {};
        }

        fn exercise(io: std.Io, p: u16) !void {
            var environment = try swoop.http.Environment.initSystem(std.testing.allocator, io);
            defer environment.deinit();
            var protocol_state: swoop.metrics.ProtocolState = .{};
            var shard: swoop.metrics.Shard = .{};
            var vu = swoop.Vu.init(&environment, &protocol_state, 0, &shard);
            defer vu.deinit();

            var url_storage: [128]u8 = undefined;
            var url_writer: std.Io.Writer = .fixed(&url_storage);
            try url_writer.print("wss://127.0.0.1:{d}/ws", .{p});
            try std.testing.expectError(
                error.HttpTlsFailed,
                vu.transaction("wss.tls", swoop.ws.connect, .{@as(swoop.ws.ConnectOptions, .{
                    .url = url_writer.buffered(),
                })}),
            );
            try std.testing.expectEqual(swoop.metrics.ErrorCode.tls, shard.error_samples[0].code);
            try std.testing.expectEqual(@as(u64, 0), shard.websocket.connections_opened);
            try std.testing.expectEqual(@as(u64, 0), protocol_state.websocket_active.load(.acquire));
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{&listener});
    try group.spawn(Fns.exercise, .{ rt.io(), port });
    try group.wait();
    try std.testing.expect(!group.hasFailed());
}

test "WebSocket reconnect policy enforces deterministic bounds" {
    try (swoop.ws.ReconnectPolicy{}).validate();
    try (swoop.ws.ReconnectPolicy{
        .max_attempts = swoop.limits.max_ws_reconnect_attempts,
        .initial_delay = .fromMilliseconds(1),
        .max_delay = .fromMilliseconds(2),
    }).validate();
    try std.testing.expectError(error.WsResourceLimit, (swoop.ws.ReconnectPolicy{
        .max_attempts = swoop.limits.max_ws_reconnect_attempts + 1,
    }).validate());
    try std.testing.expectError(error.WsResourceLimit, (swoop.ws.ReconnectPolicy{
        .max_attempts = 1,
        .initial_delay = .zero,
    }).validate());
    try std.testing.expectError(error.WsResourceLimit, (swoop.ws.ReconnectPolicy{
        .max_attempts = 1,
        .initial_delay = .fromMilliseconds(2),
        .max_delay = .fromMilliseconds(1),
    }).validate());
    try std.testing.expectError(error.WsResourceLimit, (swoop.ws.ReconnectPolicy{
        .max_attempts = 1,
        .initial_delay = .fromNanoseconds(swoop.limits.max_run_duration_ns + 1),
        .max_delay = .fromNanoseconds(swoop.limits.max_run_duration_ns + 1),
    }).validate());
}

const ReconnectApp = struct {
    messages: std.atomic.Value(u64) = .init(0),

    pub fn handle(self: *ReconnectApp, request: *talon.http.Request, response: *talon.http.Response) !void {
        var socket = talon.http.ws.upgrade(request, .{}) catch {
            return response.respond("upgrade required\n", .{ .status = .bad_request });
        };
        while (try socket.read()) |message| {
            _ = self.messages.fetchAdd(1, .acq_rel);
            switch (message) {
                .text => |text| try socket.writeText(text),
                .binary => |bytes| try socket.writeBinary(bytes),
            }
        }
    }
};

test "WebSocket reconnect replaces the session without replay" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var listener = try talon.TcpListener.listen(
        try zio.net.IpAddress.parseIp4("127.0.0.1", 0),
        .{},
    );
    const port = listener.server.socket.address.ip.getPort();

    const Server = talon.http.Server(ReconnectApp);
    var app: ReconnectApp = .{};
    var server = try Server.init(std.testing.allocator, &app, .{});
    defer server.deinit();

    const Fns = struct {
        fn serve(s: *Server, l: *talon.TcpListener) !void {
            try s.serve(l);
        }

        fn exercise(io: std.Io, p: u16, s: *Server, a: *ReconnectApp) !void {
            defer s.shutdown();
            var environment = try swoop.http.Environment.initSystem(std.testing.allocator, io);
            defer environment.deinit();
            var protocol_state: swoop.metrics.ProtocolState = .{};
            var shard: swoop.metrics.Shard = .{};
            var vu = swoop.Vu.init(&environment, &protocol_state, 0, &shard);
            defer vu.deinit();

            var url_storage: [128]u8 = undefined;
            var url_writer: std.Io.Writer = .fixed(&url_storage);
            try url_writer.print("ws://127.0.0.1:{d}/ws", .{p});
            const options: swoop.ws.ConnectOptions = .{ .url = url_writer.buffered() };
            var session = try swoop.ws.connect(&vu, options);
            defer session.deinit();

            try swoop.ws.sendText(&vu, &session, "before");
            _ = try swoop.ws.receive(&vu, &session);
            try std.testing.expectEqual(@as(u64, 1), a.messages.load(.acquire));

            try swoop.ws.reconnect(&vu, &session, options, .{
                .max_attempts = 1,
                .initial_delay = .fromMilliseconds(1),
                .max_delay = .fromMilliseconds(1),
            });
            try std.testing.expectEqual(@as(u64, 1), a.messages.load(.acquire));
            try std.testing.expectEqual(@as(u64, 1), shard.websocket.reconnect_attempts);
            try std.testing.expectEqual(@as(u64, 1), shard.websocket.reconnect_succeeded);
            try std.testing.expectEqual(@as(u64, 0), shard.websocket.reconnect_failed);
            try std.testing.expectEqual(@as(u64, 2), shard.websocket.connections_opened);
            try std.testing.expectEqual(@as(u64, 1), shard.websocket.connections_closed);
            try std.testing.expectEqual(@as(u64, 1), protocol_state.websocket_active.load(.acquire));

            try swoop.ws.sendText(&vu, &session, "after");
            _ = try swoop.ws.receive(&vu, &session);
            try std.testing.expectEqual(@as(u64, 2), a.messages.load(.acquire));
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{ &server, &listener });
    try group.spawn(Fns.exercise, .{ rt.io(), port, &server, &app });
    try group.wait();
    try std.testing.expect(!group.hasFailed());
}

test "WebSocket reconnect exhaustion counts attempts and preserves connect error" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var listener = try talon.TcpListener.listen(
        try zio.net.IpAddress.parseIp4("127.0.0.1", 0),
        .{},
    );
    const live_port = listener.server.socket.address.ip.getPort();
    var closed_listener = try (try zio.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(.{});
    const closed_port = closed_listener.socket.address.ip.getPort();
    closed_listener.close();

    const Server = talon.http.Server(ReconnectApp);
    var app: ReconnectApp = .{};
    var server = try Server.init(std.testing.allocator, &app, .{});
    defer server.deinit();

    const Fns = struct {
        fn serve(s: *Server, l: *talon.TcpListener) !void {
            try s.serve(l);
        }

        fn exercise(io: std.Io, initial_port: u16, failed_port: u16, s: *Server) !void {
            defer s.shutdown();
            var environment = try swoop.http.Environment.initSystem(std.testing.allocator, io);
            defer environment.deinit();
            var protocol_state: swoop.metrics.ProtocolState = .{};
            var shard: swoop.metrics.Shard = .{};
            var vu = swoop.Vu.init(&environment, &protocol_state, 0, &shard);
            defer vu.deinit();

            var live_storage: [128]u8 = undefined;
            var live_writer: std.Io.Writer = .fixed(&live_storage);
            try live_writer.print("ws://127.0.0.1:{d}/ws", .{initial_port});
            var session = try swoop.ws.connect(&vu, .{ .url = live_writer.buffered() });
            defer session.deinit();

            var failed_storage: [128]u8 = undefined;
            var failed_writer: std.Io.Writer = .fixed(&failed_storage);
            try failed_writer.print("ws://127.0.0.1:{d}/ws", .{failed_port});
            const failed_options: swoop.ws.ConnectOptions = .{ .url = failed_writer.buffered() };
            const policy: swoop.ws.ReconnectPolicy = .{
                .max_attempts = 3,
                .initial_delay = .fromMilliseconds(1),
                .max_delay = .fromMilliseconds(1),
            };
            const started = zio.Timestamp.now(.monotonic).toNanoseconds();
            try std.testing.expectError(
                error.HttpConnectFailed,
                vu.transaction("ws.reconnect", swoop.ws.reconnect, .{ &session, failed_options, policy }),
            );
            const elapsed = zio.Timestamp.now(.monotonic).toNanoseconds() -| started;

            try std.testing.expect(elapsed < std.time.ns_per_s);
            try std.testing.expectEqual(swoop.metrics.ErrorCode.connect, shard.error_samples[0].code);
            try std.testing.expectEqualStrings("ConnectionRefused", shard.error_samples[0].messageSlice());
            try std.testing.expectEqual(@as(u64, 3), shard.websocket.reconnect_attempts);
            try std.testing.expectEqual(@as(u64, 0), shard.websocket.reconnect_succeeded);
            try std.testing.expectEqual(@as(u64, 1), shard.websocket.reconnect_failed);
            try std.testing.expectEqual(@as(u64, 1), shard.websocket.connections_opened);
            try std.testing.expectEqual(@as(u64, 1), shard.websocket.connections_closed);
            try std.testing.expectEqual(@as(u64, 0), protocol_state.websocket_active.load(.acquire));
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{ &server, &listener });
    try group.spawn(Fns.exercise, .{ rt.io(), live_port, closed_port, &server });
    try group.wait();
    try std.testing.expect(!group.hasFailed());
}
