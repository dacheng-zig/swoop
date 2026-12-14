const std = @import("std");
const swoop = @import("swoop");
const zio = @import("zio");
const test_server = @import("test_server.zig");

const App = struct {
    pub fn handle(_: *App, req: *std.http.Server.Request) !void {
        if (std.mem.eql(u8, req.head.target, "/redirect")) {
            try req.respond("", .{
                .status = .found,
                .extra_headers = &.{.{ .name = "location", .value = "/final" }},
            });
            return;
        }
        if (std.mem.eql(u8, req.head.target, "/chunked")) {
            var body_buf: [256]u8 = undefined;
            var res = try req.respondStreaming(&body_buf, .{
                .respond_options = .{
                    .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
                },
            });
            try res.writer.writeAll("hello ");
            try res.writer.flush();
            try res.writer.writeAll("chunked");
            try res.end();
            return;
        }
        try req.respond("ok", .{
            .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
        });
    }
};

const Server = test_server.LoopbackServer(App);

test "HTTP client pools connections, verifies responses, handles chunked bodies, and does not follow redirects" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var app: App = .{};
    var server = try Server.init(&app);
    defer server.deinit();
    const port = server.port();

    const Scenario = struct {
        origin: swoop.http.Origin,
        server: *Server,
        pool_created: u64 = 0,
        pool_reused: u64 = 0,

        pub fn run(self: *@This(), vu: *swoop.Vu) !void {
            defer self.server.shutdown();

            {
                var response = try vu.http.get(self.origin, "/");
                defer response.deinit();
                try response.expectStatus(200);
                try response.expectHeader("content-type", "text/plain");
                try std.testing.expectEqual(@as(u64, 2), try response.drain());
            }
            {
                var response = try vu.http.get(self.origin, "/");
                defer response.deinit();
                try response.expectStatus(200);
                _ = try response.drain();
            }
            {
                var response = try vu.http.get(self.origin, "/chunked");
                defer response.deinit();
                try response.expectStatus(200);
                var body = try response.readBody(13);
                defer body.deinit();
                try body.expectEqual("hello chunked");
            }

            const pool = vu.http.poolStats();
            self.pool_created = pool.created;
            self.pool_reused = pool.reused;

            // Chunked body exceeding max_decoded_bytes fails and closes the connection.
            {
                var response = try vu.http.get(self.origin, "/chunked");
                defer response.deinit();
                try response.expectStatus(200);
                try std.testing.expectError(error.HttpResourceLimit, response.readBody(12));
            }

            // Redirects are never followed automatically.
            {
                var redirect = try vu.http.get(self.origin, "/redirect");
                defer redirect.deinit();
                try redirect.expectStatus(302);
                try redirect.expectHeader("location", "/final");
            }

            // Error classification through Vu.transaction.
            try std.testing.expectError(error.UnexpectedStatus, vu.transaction("bad_status", struct {
                fn call(v: *swoop.Vu, req_origin: swoop.http.Origin) !void {
                    var response = try v.http.get(req_origin, "/");
                    defer response.deinit();
                    try response.expectStatus(201);
                }
            }.call, .{self.origin}));

            try std.testing.expectError(error.HttpProtocolFailed, vu.transaction("read_body", struct {
                fn call(_: *swoop.Vu) !void {
                    return swoop.http.mapRequestError(error.ReadFailed);
                }
            }.call, .{}));

            try std.testing.expectError(error.HttpTlsFailed, vu.transaction("tls_handshake", struct {
                fn call(_: *swoop.Vu) !void {
                    return swoop.http.mapRequestError(error.TlsCertificateNotVerified);
                }
            }.call, .{}));

            try std.testing.expectError(error.InvalidUserData, vu.transaction("scenario", struct {
                fn call(_: *swoop.Vu) !void {
                    return error.InvalidUserData;
                }
            }.call, .{}));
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
        .origin = .{ .scheme = .http, .host = "127.0.0.1", .port = port },
        .server = &server,
    };
    var report = try test_server.runOnce(&scenario, rt.io(), 30);
    defer report.deinit();
    try group.wait();
    try std.testing.expect(!group.hasFailed());

    try std.testing.expect(report.bytes_sent > 0);
    try std.testing.expect(report.bytes_received > 0);
    try std.testing.expectEqual(@as(u64, 1), scenario.pool_created);
    try std.testing.expectEqual(@as(u64, 2), scenario.pool_reused);
    try std.testing.expectEqual(@as(u64, 4), report.failed);
    const samples = report.errorSamples();
    try std.testing.expectEqual(swoop.ErrorCode.check, samples[0].code);
    try std.testing.expectEqualStrings("bad_status", samples[0].transactionSlice());
    try std.testing.expectEqual(swoop.ErrorCode.protocol, samples[1].code);
    try std.testing.expectEqual(swoop.ErrorCode.tls, samples[2].code);
    try std.testing.expectEqual(swoop.ErrorCode.scenario, samples[3].code);
}

const GenericRequestApp = struct {
    pub fn handle(_: *GenericRequestApp, req: *std.http.Server.Request) !void {
        if (req.head.method != .POST) return error.UnexpectedMethod;
        var marker: ?[]const u8 = null;
        var it = req.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "x-swoop")) marker = h.value;
        }
        if (marker == null or !std.mem.eql(u8, marker.?, "yes")) return error.UnexpectedMarker;

        var body_buf: [256]u8 = undefined;
        var transfer_buf: [256]u8 = undefined;
        const body_reader = req.readerExpectNone(&transfer_buf);
        var w: std.Io.Writer = .fixed(&body_buf);
        _ = try body_reader.streamRemaining(&w);
        try req.respond(w.buffered(), .{ .status = .created });
    }
};

test "HTTP client sends generic method headers and body" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const GenericServer = test_server.LoopbackServer(GenericRequestApp);
    var app: GenericRequestApp = .{};
    var server = try GenericServer.init(&app);
    defer server.deinit();
    const port = server.port();

    const Scenario = struct {
        origin: swoop.http.Origin,
        server: *GenericServer,

        pub fn run(self: *@This(), vu: *swoop.Vu) !void {
            defer self.server.shutdown();
            var response = try vu.http.request(.{
                .method = .POST,
                .origin = self.origin,
                .target = "/orders",
                .extra_headers = &.{.{ .name = "x-swoop", .value = "yes" }},
                .body = .{ .bytes = "payload" },
            });
            defer response.deinit();
            try response.expectStatus(201);
            var body = try response.readBody(64);
            defer body.deinit();
            try body.expectEqual("payload");
        }
    };

    const Fns = struct {
        fn serve(s: *GenericServer) void {
            s.serve();
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{&server});

    var scenario: Scenario = .{
        .origin = .{ .scheme = .http, .host = "127.0.0.1", .port = port },
        .server = &server,
    };
    var report = try test_server.runOnce(&scenario, rt.io(), 30);
    defer report.deinit();
    try group.wait();
    try std.testing.expectEqual(@as(u64, 0), report.failed);
}

test "load-testing HTTP client surfaces stale pooled connections without retrying" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var app: App = .{};
    var server = try Server.init(&app);
    defer server.deinit();
    const port = server.port();
    var server_stopped: zio.Event = .init;

    const Scenario = struct {
        origin: swoop.http.Origin,
        server: *Server,
        stopped: *zio.Event,
        pool: swoop.http.PoolStats = .{},

        pub fn run(self: *@This(), vu: *swoop.Vu) !void {
            defer if (!self.stopped.isSet()) self.server.shutdown();
            {
                var response = try vu.http.get(self.origin, "/");
                defer response.deinit();
                _ = try response.drain();
            }
            self.server.shutdown();
            try self.stopped.wait();
            try std.testing.expectError(error.HttpProtocolFailed, vu.http.get(self.origin, "/again"));
            self.pool = vu.http.poolStats();
        }
    };

    const Fns = struct {
        fn serve(s: *Server, stopped: *zio.Event) void {
            s.serve();
            stopped.set();
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{ &server, &server_stopped });

    var scenario: Scenario = .{
        .origin = .{ .scheme = .http, .host = "127.0.0.1", .port = port },
        .server = &server,
        .stopped = &server_stopped,
    };
    var report = try test_server.runOnce(&scenario, rt.io(), 30);
    defer report.deinit();
    try group.wait();
    try std.testing.expectEqual(@as(u64, 1), scenario.pool.created);
    try std.testing.expect(scenario.pool.reused >= 1);
}

test "HTTP normalizes query-only URL targets, honors Connection: close, and rejects CRLF injection" {
    const QueryApp = struct {
        pub fn handle(_: *@This(), req: *std.http.Server.Request) !void {
            try req.respond(req.head.target, .{});
        }
    };
    const QueryServer = test_server.LoopbackServer(QueryApp);

    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var app: QueryApp = .{};
    var server = try QueryServer.init(&app);
    defer server.deinit();
    const port = server.port();

    const Scenario = struct {
        port: u16,
        server: *QueryServer,

        pub fn run(self: *@This(), vu: *swoop.Vu) !void {
            defer self.server.shutdown();

            var url_buf: [128]u8 = undefined;
            const query_url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}?health=1", .{self.port});
            {
                var response = try vu.http.getUrl(query_url);
                defer response.deinit();
                try response.expectStatus(200);
                var body = try response.readBody(64);
                defer body.deinit();
                try body.expectEqual("/?health=1");
            }

            const origin: swoop.http.Origin = .{ .scheme = .http, .host = "127.0.0.1", .port = self.port };
            {
                var response = try vu.http.request(.{
                    .origin = origin,
                    .target = "/close",
                    .extra_headers = &.{.{ .name = "Connection", .value = "close" }},
                });
                defer response.deinit();
                _ = try response.drain();
            }
            try std.testing.expectEqual(@as(usize, 0), vu.http.idleCount());

            try std.testing.expectError(error.HttpProtocolFailed, vu.http.request(.{
                .origin = origin,
                .target = "/ok",
                .extra_headers = &.{.{ .name = "X-Bad", .value = "a\r\nX-Injected: b" }},
            }));
            try std.testing.expectError(error.HttpProtocolFailed, vu.http.request(.{
                .origin = origin,
                .target = "/bad\r\npath",
            }));
            try std.testing.expectError(error.HttpProtocolFailed, vu.http.request(.{
                .origin = .{ .scheme = .http, .host = "127.0.0.1\r\nX-Injected: 1", .port = self.port },
                .target = "/ok",
            }));
            try std.testing.expectError(error.HttpProtocolFailed, vu.http.request(.{
                .origin = .{ .scheme = .http, .host = "127.0.0.1", .port = 0 },
                .target = "/ok",
            }));
        }
    };

    const Fns = struct {
        fn serve(s: *QueryServer) void {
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
}

test "HTTP overlapping responses and failed body reads keep the keep-alive pool clean" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var app: App = .{};
    var server = try Server.init(&app);
    defer server.deinit();
    const port = server.port();

    const Scenario = struct {
        origin: swoop.http.Origin,
        server: *Server,

        pub fn run(self: *@This(), vu: *swoop.Vu) !void {
            defer self.server.shutdown();

            // 1. Overlapping responses on one VU safely lease a fallback head_buf.
            {
                var first = try vu.http.get(self.origin, "/");
                defer first.deinit();
                var second = try vu.http.get(self.origin, "/");
                defer second.deinit();
                try first.expectStatus(200);
                try second.expectStatus(200);
                _ = try first.drain();
                _ = try second.drain();
            }
            try std.testing.expectEqual(@as(usize, 2), vu.http.idleCount());

            // 2. Temporary URL buffer overwritten before response.deinit still checks in cleanly.
            {
                var url_buf: [64]u8 = undefined;
                const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{self.origin.port});
                var response = try vu.http.getUrl(url);
                defer response.deinit();
                @memset(&url_buf, 'X');
                try response.expectStatus(200);
                _ = try response.drain();
            }
            try std.testing.expectEqual(@as(usize, 2), vu.http.idleCount());

            // 3. Oversized body read transitions to .failed and never returns dirty conn to pool.
            {
                var response = try vu.http.get(self.origin, "/");
                defer response.deinit();
                try std.testing.expectError(error.HttpResourceLimit, response.readBody(1));
            }
            try std.testing.expectEqual(@as(usize, 1), vu.http.idleCount());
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
        .origin = .{ .scheme = .http, .host = "127.0.0.1", .port = port },
        .server = &server,
    };
    var report = try test_server.runOnce(&scenario, rt.io(), 50);
    defer report.deinit();
    try group.wait();
    try std.testing.expectEqual(@as(u64, 0), report.failed);
}
