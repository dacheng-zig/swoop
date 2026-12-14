const std = @import("std");
const swoop = @import("swoop");
const zio = @import("zio");
const test_server = @import("test_server.zig");

const EchoApp = struct {
    pub fn handleWs(_: *EchoApp, socket: *test_server.WsSocket) !void {
        while (try socket.read()) |message| switch (message) {
            .text => |text| try socket.writeText(text),
            .binary => |bytes| try socket.writeBinary(bytes),
        };
    }
};

test "WebSocket connect, text/binary echo, and idempotent close meter cleanly" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const Server = test_server.LoopbackServer(EchoApp);
    var app: EchoApp = .{};
    var server = try Server.init(&app);
    defer server.deinit();
    const port = server.port();

    const Scenario = struct {
        port: u16,
        server: *Server,

        pub fn run(self: *@This(), vu: *swoop.Vu) !void {
            defer self.server.shutdown();
            var url_storage: [128]u8 = undefined;
            const url = try std.fmt.bufPrint(&url_storage, "ws://127.0.0.1:{d}/ws", .{self.port});
            var session = try vu.connectWs(.{ .url = url });

            try session.sendText("hello");
            const first = try session.receive();
            var first_copy: [5]u8 = undefined;
            switch (first) {
                .text => |text| @memcpy(&first_copy, text),
                .binary => return error.ExpectedTextMessage,
            }
            try std.testing.expectEqualStrings("hello", &first_copy);

            const binary = [_]u8{ 0xde, 0xad, 0xbe, 0xef };
            try session.sendBinary(&binary);
            const second = try session.receive();
            switch (second) {
                .text => return error.ExpectedBinaryMessage,
                .binary => |bytes| try std.testing.expectEqualSlices(u8, &binary, bytes),
            }

            try session.close();
            try session.close();
            session.deinit();
            session.deinit();
        }
    };

    const Fns = struct {
        fn serve(s: *Server) void {
            s.serve();
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{&server});

    var scenario: Scenario = .{ .port = port, .server = &server };
    var report = try test_server.runOnce(&scenario, rt.io(), 30);
    defer report.deinit();
    try group.wait();

    try std.testing.expectEqual(@as(u64, 0), report.failed);
    try std.testing.expectEqual(@as(u64, 0), report.canceled);
    try std.testing.expectEqual(@as(u64, 1), report.websocket.connections_opened);
    try std.testing.expectEqual(@as(u64, 1), report.websocket.connections_closed);
    try std.testing.expectEqual(@as(u64, 0), report.websocket.active_connections);
    try std.testing.expectEqual(@as(u64, 1), report.websocket.peak_active_connections);
    try std.testing.expectEqual(@as(u64, 2), report.websocket.messages_sent);
    try std.testing.expectEqual(@as(u64, 2), report.websocket.messages_received);
    try std.testing.expectEqual(@as(u64, 9), report.websocket.payload_bytes_sent);
    try std.testing.expectEqual(@as(u64, 9), report.websocket.payload_bytes_received);
}

const PingApp = struct {
    pub fn handleWs(_: *PingApp, socket: *test_server.WsSocket) !void {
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

test "WebSocket control frames stay out of messages" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const Server = test_server.LoopbackServer(PingApp);
    var app: PingApp = .{};
    var server = try Server.init(&app);
    defer server.deinit();
    const port = server.port();

    const Scenario = struct {
        port: u16,
        server: *Server,

        fn expectText(message: swoop.ws.Session.Message, expected: []const u8) !void {
            switch (message) {
                .text => |text| try std.testing.expectEqualStrings(expected, text),
                .binary => return error.ExpectedTextMessage,
            }
        }

        pub fn run(self: *@This(), vu: *swoop.Vu) !void {
            defer self.server.shutdown();
            var url_storage: [128]u8 = undefined;
            const url = try std.fmt.bufPrint(&url_storage, "ws://127.0.0.1:{d}/ws", .{self.port});
            var session = try vu.connectWs(.{ .url = url });
            defer session.deinit();

            try session.ping("client-probe");
            try session.sendText("echo");
            try expectText(try session.receive(), "echo");

            try session.sendText("trigger");
            try expectText(try session.receive(), "after-ping");

            var too_large: [126]u8 = @splat('x');
            try std.testing.expectError(error.WsResourceLimit, session.ping(&too_large));
        }
    };

    const Fns = struct {
        fn serve(s: *Server) void {
            s.serve();
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{&server});

    var scenario: Scenario = .{ .port = port, .server = &server };
    var report = try test_server.runOnce(&scenario, rt.io(), 30);
    defer report.deinit();
    try group.wait();

    try std.testing.expectEqual(@as(u64, 0), report.failed);
    try std.testing.expectEqual(@as(u64, 0), report.canceled);
    try std.testing.expectEqual(@as(u64, 1), report.websocket.pings_sent);
    try std.testing.expectEqual(@as(u64, 0), report.failed);
    try std.testing.expectEqual(@as(u64, 0), report.canceled);
    try std.testing.expectEqual(@as(u64, 0), report.websocket.active_connections);
}

const CloseApp = struct {
    pub fn handleWs(_: *CloseApp, socket: *test_server.WsSocket) !void {
        try socket.close(1000, "bye");
    }
};

test "WebSocket optional and strict receive distinguish peer close" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const Server = test_server.LoopbackServer(CloseApp);
    var app: CloseApp = .{};
    var server = try Server.init(&app);
    defer server.deinit();
    const port = server.port();

    const Scenario = struct {
        port: u16,
        server: *Server,

        fn recv(_: *swoop.Vu, session: *swoop.ws.Session) !swoop.ws.Session.Message {
            return session.receive();
        }

        pub fn run(self: *@This(), vu: *swoop.Vu) !void {
            defer self.server.shutdown();
            var url_storage: [128]u8 = undefined;
            const url = try std.fmt.bufPrint(&url_storage, "ws://127.0.0.1:{d}/ws", .{self.port});

            var optional_session = try vu.connectWs(.{ .url = url });
            defer optional_session.deinit();
            try std.testing.expectEqual(@as(?swoop.ws.Session.Message, null), try optional_session.receiveOptional());

            var strict_session = try vu.connectWs(.{ .url = url });
            defer strict_session.deinit();
            try std.testing.expectError(
                error.WsRemoteClosed,
                vu.transaction("ws.close", recv, .{&strict_session}),
            );
        }
    };

    const Fns = struct {
        fn serve(s: *Server) void {
            s.serve();
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{&server});

    var scenario: Scenario = .{ .port = port, .server = &server };
    var report = try test_server.runOnce(&scenario, rt.io(), 30);
    defer report.deinit();
    try group.wait();

    try std.testing.expectEqual(swoop.ErrorCode.remote_closed, report.errorSamples()[0].code);
    try std.testing.expectEqual(@as(u64, 2), report.websocket.connections_opened);
    try std.testing.expectEqual(@as(u64, 2), report.websocket.connections_closed);
}

const SilentApp = struct {
    pub fn handleWs(_: *SilentApp, _: *test_server.WsSocket) !void {
        try zio.sleep(.fromMilliseconds(100));
    }
};

test "WebSocket read timeout preserves the transport cause" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const Server = test_server.LoopbackServer(SilentApp);
    var app: SilentApp = .{};
    var server = try Server.init(&app);
    defer server.deinit();
    const port = server.port();

    const Scenario = struct {
        port: u16,
        server: *Server,

        fn recv(_: *swoop.Vu, session: *swoop.ws.Session) !swoop.ws.Session.Message {
            return session.receive();
        }

        pub fn run(self: *@This(), vu: *swoop.Vu) !void {
            defer self.server.shutdown();
            var url_storage: [128]u8 = undefined;
            const url = try std.fmt.bufPrint(&url_storage, "ws://127.0.0.1:{d}/ws", .{self.port});
            var session = try vu.connectWs(.{
                .url = url,
                .timeouts = .{ .read = .fromMilliseconds(10) },
            });
            defer session.deinit();

            try std.testing.expectError(
                error.WsTimeout,
                vu.transaction("ws.timeout", recv, .{&session}),
            );
        }
    };

    const Fns = struct {
        fn serve(s: *Server) void {
            s.serve();
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{&server});

    var scenario: Scenario = .{ .port = port, .server = &server };
    var report = try test_server.runOnce(&scenario, rt.io(), 150);
    defer report.deinit();
    try group.wait();

    try std.testing.expectEqual(swoop.ErrorCode.timeout, report.errorSamples()[0].code);
    try std.testing.expectEqual(@as(u64, 1), report.failed);
    try std.testing.expectEqual(@as(u64, 0), report.canceled);
    try std.testing.expectEqual(@as(u64, 0), report.websocket.active_connections);
}

const OversizeApp = struct {
    pub fn handleWs(_: *OversizeApp, socket: *test_server.WsSocket) !void {
        var payload: [65]u8 = @splat('x');
        try socket.writeBinary(&payload);
        _ = try socket.read();
    }
};

test "WebSocket oversized inbound message retires the closed session" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const Server = test_server.LoopbackServer(OversizeApp);
    var app: OversizeApp = .{};
    var server = try Server.init(&app);
    defer server.deinit();
    const port = server.port();

    const Scenario = struct {
        port: u16,
        server: *Server,

        fn recv(_: *swoop.Vu, session: *swoop.ws.Session) !swoop.ws.Session.Message {
            return session.receive();
        }

        pub fn run(self: *@This(), vu: *swoop.Vu) !void {
            defer self.server.shutdown();
            var url_storage: [128]u8 = undefined;
            const url = try std.fmt.bufPrint(&url_storage, "ws://127.0.0.1:{d}/ws", .{self.port});
            var session = try vu.connectWs(.{
                .url = url,
                .max_message_size = 64,
            });
            defer session.deinit();

            try std.testing.expectError(
                error.WsResourceLimit,
                vu.transaction("ws.limit", recv, .{&session}),
            );
        }
    };

    const Fns = struct {
        fn serve(s: *Server) void {
            s.serve();
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{&server});

    var scenario: Scenario = .{ .port = port, .server = &server };
    var report = try test_server.runOnce(&scenario, rt.io(), 30);
    defer report.deinit();
    try group.wait();

    try std.testing.expectEqual(swoop.ErrorCode.resource_limit, report.errorSamples()[0].code);
    try std.testing.expectEqual(@as(u64, 1), report.websocket.connections_closed);
}

test "WSS handshake failures retain TLS classification" {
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
    };

    const Scenario = struct {
        port: u16,

        fn connectWss(vu: *swoop.Vu, options: swoop.ws.ConnectOptions) !swoop.ws.Session {
            return vu.connectWs(options);
        }

        pub fn run(self: *@This(), vu: *swoop.Vu) !void {
            var url_storage: [128]u8 = undefined;
            const url = try std.fmt.bufPrint(&url_storage, "wss://127.0.0.1:{d}/ws", .{self.port});
            try std.testing.expectError(
                error.HttpTlsFailed,
                vu.transaction("wss.tls", connectWss, .{@as(swoop.ws.ConnectOptions, .{
                    .url = url,
                })}),
            );
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{&listener});

    var scenario: Scenario = .{ .port = port };
    var report = try test_server.runOnce(&scenario, rt.io(), 200);
    defer report.deinit();
    try group.wait();

    try std.testing.expectEqual(swoop.ErrorCode.tls, report.errorSamples()[0].code);
    try std.testing.expectEqual(@as(u64, 0), report.websocket.connections_opened);
}

test "WebSocket reconnect policy enforces deterministic bounds" {
    try (swoop.ws.ReconnectPolicy{}).validate();
    try (swoop.ws.ReconnectPolicy{
        .max_attempts = swoop.ws.max_reconnect_attempts,
        .initial_delay = .fromMilliseconds(1),
        .max_delay = .fromMilliseconds(2),
    }).validate();
    try std.testing.expectError(error.WsResourceLimit, (swoop.ws.ReconnectPolicy{
        .max_attempts = swoop.ws.max_reconnect_attempts + 1,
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
}

const ReconnectApp = struct {
    messages: std.atomic.Value(u64) = .init(0),

    pub fn handleWs(self: *ReconnectApp, socket: *test_server.WsSocket) !void {
        while (try socket.read()) |message| {
            _ = self.messages.fetchAdd(1, .acq_rel);
            switch (message) {
                .text => |text| try socket.writeText(text),
                .binary => |bytes| try socket.writeBinary(bytes),
            }
        }
    }
};

test "WebSocket reconnect replaces the session without replay and exhaustion preserves cause" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const Server = test_server.LoopbackServer(ReconnectApp);
    var app: ReconnectApp = .{};
    var server = try Server.init(&app);
    defer server.deinit();
    const live_port = server.port();

    var closed_listener = try (try zio.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(.{});
    const closed_port = closed_listener.socket.address.ip.getPort();
    closed_listener.close();

    const Scenario = struct {
        live_port: u16,
        closed_port: u16,
        server: *Server,
        app: *ReconnectApp,

        fn doReconnect(
            _: *swoop.Vu,
            session: *swoop.ws.Session,
            opts: swoop.ws.ConnectOptions,
            policy: swoop.ws.ReconnectPolicy,
        ) !void {
            return session.reconnect(opts, policy);
        }

        pub fn run(self: *@This(), vu: *swoop.Vu) !void {
            defer self.server.shutdown();
            var live_buf: [128]u8 = undefined;
            const live_url = try std.fmt.bufPrint(&live_buf, "ws://127.0.0.1:{d}/ws", .{self.live_port});
            const live_opts: swoop.ws.ConnectOptions = .{ .url = live_url };
            var session = try vu.connectWs(live_opts);
            defer session.deinit();

            try session.sendText("before");
            _ = try session.receive();
            try std.testing.expectEqual(@as(u64, 1), self.app.messages.load(.acquire));

            try session.reconnect(live_opts, .{
                .max_attempts = 1,
                .initial_delay = .fromMilliseconds(1),
                .max_delay = .fromMilliseconds(1),
            });
            try std.testing.expectEqual(@as(u64, 1), self.app.messages.load(.acquire));

            try session.sendText("after");
            _ = try session.receive();
            try std.testing.expectEqual(@as(u64, 2), self.app.messages.load(.acquire));

            var failed_buf: [128]u8 = undefined;
            const failed_url = try std.fmt.bufPrint(&failed_buf, "ws://127.0.0.1:{d}/ws", .{self.closed_port});
            try std.testing.expectError(
                error.HttpConnectFailed,
                vu.transaction("ws.reconnect", doReconnect, .{
                    &session,
                    @as(swoop.ws.ConnectOptions, .{ .url = failed_url }),
                    @as(swoop.ws.ReconnectPolicy, .{
                        .max_attempts = 2,
                        .initial_delay = .fromMilliseconds(1),
                        .max_delay = .fromMilliseconds(1),
                    }),
                }),
            );
        }
    };

    const Fns = struct {
        fn serve(s: *Server) void {
            s.serve();
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{&server});

    var scenario: Scenario = .{
        .live_port = live_port,
        .closed_port = closed_port,
        .server = &server,
        .app = &app,
    };
    var report = try test_server.runOnce(&scenario, rt.io(), 150);
    defer report.deinit();
    try group.wait();

    try std.testing.expectEqual(swoop.ErrorCode.connect, report.errorSamples()[0].code);
    try std.testing.expectEqualStrings("ConnectionRefused", report.errorSamples()[0].messageSlice());
    try std.testing.expectEqual(@as(u64, 3), report.websocket.reconnect_attempts);
    try std.testing.expectEqual(@as(u64, 1), report.websocket.reconnect_succeeded);
    try std.testing.expectEqual(@as(u64, 1), report.websocket.reconnect_failed);
}

test "WebSocket mid-frame timeout retires the session to prevent frame desync" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var listener = try (try zio.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(.{});
    defer listener.close();
    const port = listener.socket.address.ip.getPort();

    const Fns = struct {
        fn serve(l: *zio.net.Server) !void {
            var stream = try l.accept(.{});
            defer stream.close();
            var rbuf: [1024]u8 = undefined;
            var r = stream.reader(&rbuf);
            var http_reader: std.http.Reader = .{
                .in = &r.interface,
                .interface = undefined,
                .state = .ready,
                .max_head_len = rbuf.len,
                .side = .request,
            };
            const head_bytes = try http_reader.receiveHead();
            var it = std.http.HeaderIterator.init(head_bytes);
            var key: []const u8 = "";
            while (it.next()) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-key")) key = h.value;
            }
            var accept: [28]u8 = undefined;
            swoop.ws.computeAccept(key, &accept);
            var resp_buf: [256]u8 = undefined;
            const resp = try std.fmt.bufPrint(
                &resp_buf,
                "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n",
                .{accept},
            );
            try stream.writeAll(resp, .fromSeconds(1));
            try stream.writeAll(&.{ 0x82, 0x0A, 'a', 'b' }, .fromSeconds(1));
            try zio.sleep(.fromMilliseconds(150));
        }
    };

    const Scenario = struct {
        port: u16,

        pub fn run(self: *@This(), vu: *swoop.Vu) !void {
            var url_buf: [128]u8 = undefined;
            const url = try std.fmt.bufPrint(&url_buf, "ws://127.0.0.1:{d}/ws", .{self.port});
            var session = try vu.connectWs(.{
                .url = url,
                .timeouts = .{ .read = .fromMilliseconds(15) },
            });
            defer session.deinit();

            try std.testing.expectError(error.WsTimeout, session.receive());
            try std.testing.expectError(error.WsRemoteClosed, session.receive());
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{&listener});

    var scenario: Scenario = .{ .port = port };
    var report = try test_server.runOnce(&scenario, rt.io(), 150);
    defer report.deinit();
    try group.wait();

    try std.testing.expectEqual(@as(u64, 0), report.failed);
    try std.testing.expectEqual(@as(u64, 0), report.canceled);
    try std.testing.expectEqual(@as(u64, 0), report.websocket.active_connections);
}

test "persistent WebSocket VuState opened in warmup reports teardown closes and renders text Protocols" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const Server = test_server.LoopbackServer(EchoApp);
    var app: EchoApp = .{};
    var server = try Server.init(&app);
    defer server.deinit();
    const port = server.port();

    var url_storage: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_storage, "ws://127.0.0.1:{d}/ws", .{port});
    const parsed_target = try swoop.ws.Target.parse(url);

    const PersistentWsScenario = struct {
        const ScenarioSelf = @This();

        target: swoop.ws.Target,

        pub const VuState = struct {
            session: swoop.ws.Session,

            pub fn init(self: *const ScenarioSelf, vu: *swoop.Vu) !VuState {
                return .{
                    .session = try vu.connectWsTarget(.{
                        .target = self.target,
                        .timeouts = .{ .read = .fromSeconds(2) },
                    }),
                };
            }

            pub fn deinit(state: *VuState) void {
                state.session.deinit();
            }
        };

        pub fn run(_: *const @This(), vu: *swoop.Vu, state: *VuState) !void {
            try vu.transaction("ws.msg", roundTrip, .{&state.session});
        }

        fn roundTrip(_: *swoop.Vu, session: *swoop.ws.Session) !void {
            try session.sendText("ping");
            const reply = try session.receive();
            switch (reply) {
                .text => |t| if (!std.mem.eql(u8, t, "ping")) return error.UnexpectedResponse,
                .binary => return error.UnexpectedResponse,
            }
            try zio.sleep(.fromMilliseconds(1));
        }
    };

    const Fns = struct {
        fn serve(s: *Server) void {
            s.serve();
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{&server});

    const stages = [_]swoop.Stage{
        .{ .closed_vus = .{ .name = "warmup", .measurement = .warmup, .vus = 1, .duration = .fromMilliseconds(10) } },
        .{ .closed_vus = .{ .name = "measured", .vus = 1, .duration = .fromMilliseconds(15) } },
    };
    const scenario: PersistentWsScenario = .{ .target = parsed_target };
    var report = try swoop.runWithOptions(&scenario, std.testing.allocator, rt.io(), .{
        .plan = .{ .stages = &stages },
    });
    defer report.deinit();
    server.shutdown();
    try group.wait();

    try std.testing.expectEqual(@as(u64, 0), report.failed);
    try std.testing.expectEqual(@as(u64, 0), report.websocket.connections_opened);
    try std.testing.expectEqual(@as(u64, 1), report.websocket.connections_closed);
    try std.testing.expectEqual(@as(u64, 0), report.websocket.active_connections);
    try std.testing.expectEqual(@as(u64, 1), report.websocket.peak_active_connections);
    try std.testing.expect(report.websocket.messages_sent > 0);
    try std.testing.expect(report.websocket.messages_received > 0);

    var text_out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text_out.deinit();
    try swoop.format.writeText(&report, &text_out.writer);
    try std.testing.expect(std.mem.indexOf(u8, text_out.written(), "Protocols\n  websocket:") != null);
}
