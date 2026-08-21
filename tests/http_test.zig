const std = @import("std");
const swoop = @import("swoop");
const talon = @import("talon");
const zio = @import("zio");

const App = struct {
    pub fn handle(_: *App, request: *talon.http.Request, response: *talon.http.Response) !void {
        if (std.mem.eql(u8, request.target(), "/redirect")) {
            try response.respond("", .{
                .status = .found,
                .extra_headers = &.{.{ .name = "location", .value = "/final" }},
            });
            return;
        }
        try response.respond("ok", .{
            .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
        });
    }
};

const Server = talon.http.Server(App);

fn serve(server: *Server, listener: *talon.MemoryListener) !void {
    try server.serve(listener);
}

fn serveTcp(server: *Server, listener: *talon.TcpListener) !void {
    try server.serve(listener);
}

fn exerciseClient(io: std.Io, listener: *talon.MemoryListener, server: *Server) !void {
    var client = swoop.http.Client(talon.http.client.MemoryConnector).init(
        std.testing.allocator,
        .{ .listener = listener },
        .{},
    );
    defer client.deinit();

    const origin: talon.http.client.Origin = .{ .host = "memory", .port = 80 };
    {
        var response = try client.get(origin, "/");
        defer response.deinit();
        try swoop.Check.status(&response, 200);
        try std.testing.expectEqualStrings("text/plain", response.header("content-type").?);
        try std.testing.expectEqual(@as(u64, 2), try response.finish());
    }
    {
        var response = try client.get(origin, "/");
        defer response.deinit();
        try swoop.Check.status(&response, 200);
        _ = try response.finish();
    }
    const pool = client.poolStats();
    try std.testing.expectEqual(@as(u64, 1), pool.created);
    try std.testing.expectEqual(@as(u64, 1), pool.reused);

    var shard: swoop.metrics.Shard = .{};
    var protocol_state: swoop.metrics.ProtocolState = .{};
    var environment = try swoop.http.Environment.initSystem(std.testing.allocator, io);
    defer environment.deinit();
    var vu = swoop.Vu.init(&environment, &protocol_state, 0, &shard);
    defer vu.deinit();
    try std.testing.expectError(error.UnexpectedStatus, vu.transaction("bad_status", struct {
        fn call(_: *swoop.Vu, c: *@TypeOf(client), request_origin: talon.http.client.Origin) !void {
            var response = try c.get(request_origin, "/");
            defer response.deinit();
            try swoop.Check.status(&response, 201);
        }
    }.call, .{ &client, origin }));
    try std.testing.expectEqual(@as(u64, 1), shard.failed);
    try std.testing.expectEqual(swoop.metrics.ErrorCode.check, shard.error_samples[0].code);
    try std.testing.expectEqualStrings("bad_status", shard.error_samples[0].transactionSlice());

    try std.testing.expectError(error.HttpProtocolFailed, vu.transaction("read_body", struct {
        fn call(_: *swoop.Vu) !void {
            return swoop.http.mapRequestError(error.ReadFailed);
        }
    }.call, .{}));
    try std.testing.expectEqual(swoop.metrics.ErrorCode.protocol, shard.error_samples[1].code);
    try std.testing.expectEqualStrings("read_body", shard.error_samples[1].transactionSlice());

    try std.testing.expectEqual(
        error.HttpTlsFailed,
        swoop.http.mapRequestError(error.TlsCertificateNotVerified),
    );
    try std.testing.expectEqual(
        error.HttpTlsFailed,
        swoop.http.mapRequestError(error.CertificateHostMismatch),
    );
    try std.testing.expectEqual(error.HttpConnectFailed, swoop.http.mapRequestError(error.AddressUnavailable));
    try std.testing.expectEqual(error.HttpConnectFailed, swoop.http.mapRequestError(error.AddressInUse));
    try std.testing.expectEqual(error.HttpConnectFailed, swoop.http.mapRequestError(error.SystemResources));
    try std.testing.expectError(error.HttpTlsFailed, vu.transaction("tls_handshake", struct {
        fn call(_: *swoop.Vu) !void {
            return swoop.http.mapRequestError(error.TlsCertificateNotVerified);
        }
    }.call, .{}));
    try std.testing.expectEqual(swoop.metrics.ErrorCode.tls, shard.error_samples[2].code);
    try std.testing.expectEqualStrings("tls_handshake", shard.error_samples[2].transactionSlice());
    try std.testing.expectEqualStrings("HttpTlsFailed", shard.error_samples[2].messageSlice());

    try std.testing.expectError(error.InvalidUserData, vu.transaction("scenario", struct {
        fn call(_: *swoop.Vu) !void {
            return error.InvalidUserData;
        }
    }.call, .{}));
    try std.testing.expectEqual(swoop.metrics.ErrorCode.scenario, shard.error_samples[3].code);

    var safe_client = swoop.http.Client(talon.http.client.MemoryConnector).initForLoadTesting(
        std.testing.allocator,
        .{ .listener = listener },
    );
    defer safe_client.deinit();
    var redirect = try safe_client.get(origin, "/redirect");
    defer redirect.deinit();
    try std.testing.expectEqual(@as(u16, 302), redirect.status());

    server.shutdown();
}

test "HTTP adapter reuses talon response checks over MemoryConnector" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var listener = try talon.MemoryListener.init(std.testing.allocator, .{});
    defer listener.deinit();
    var app: App = .{};
    var server = try Server.init(std.testing.allocator, &app, .{});
    defer server.deinit();

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(serve, .{ &server, &listener });
    try group.spawn(exerciseClient, .{ rt.io(), &listener, &server });
    try group.wait();
    try std.testing.expect(!group.hasFailed());
}

const GenericRequestApp = struct {
    pub fn handle(_: *GenericRequestApp, request: *talon.http.Request, response: *talon.http.Response) !void {
        if (request.method() != .POST) return error.UnexpectedMethod;
        const marker = request.header("x-swoop") orelse return error.MissingMarker;
        if (!std.mem.eql(u8, marker, "yes")) return error.UnexpectedMarker;

        var collected: std.Io.Writer.Allocating = .init(request.arena);
        _ = try request.bodyReader().streamRemaining(&collected.writer);
        try response.respond(collected.written(), .{ .status = .created });
    }
};

test "HTTP adapter sends generic method headers and body" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var listener = try talon.MemoryListener.init(std.testing.allocator, .{});
    defer listener.deinit();
    const GenericServer = talon.http.Server(GenericRequestApp);
    var app: GenericRequestApp = .{};
    var server = try GenericServer.init(std.testing.allocator, &app, .{});
    defer server.deinit();

    const Fns = struct {
        fn runServer(running_server: *GenericServer, memory_listener: *talon.MemoryListener) !void {
            try running_server.serve(memory_listener);
        }

        fn runClient(memory_listener: *talon.MemoryListener, running_server: *GenericServer) !void {
            var client = swoop.http.Client(talon.http.client.MemoryConnector).initForLoadTesting(
                std.testing.allocator,
                .{ .listener = memory_listener },
            );
            defer client.deinit();
            const origin: talon.http.client.Origin = .{ .host = "memory", .port = 80 };
            var response = try client.request(.{
                .method = .POST,
                .origin = origin,
                .target = "/orders",
                .extra_headers = &.{.{ .name = "x-swoop", .value = "yes" }},
                .body = .{ .bytes = "payload" },
            });
            defer response.deinit();
            try std.testing.expectEqual(@as(u16, 201), response.status());
            var body = try response.readBody(64);
            defer body.deinit();
            try std.testing.expectEqualStrings("payload", body.bytes());
            running_server.shutdown();
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.runServer, .{ &server, &listener });
    try group.spawn(Fns.runClient, .{ &listener, &server });
    try group.wait();
    try std.testing.expect(!group.hasFailed());
}

test "system HTTP environment creates a universal client that reuses plaintext TCP" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var listener = try talon.TcpListener.listen(
        try zio.net.IpAddress.parseIp4("127.0.0.1", 0),
        .{},
    );
    const port = listener.server.socket.address.ip.getPort();

    var app: App = .{};
    var server = try Server.init(std.testing.allocator, &app, .{});
    defer server.deinit();

    const Fns = struct {
        fn exercise(io: std.Io, request_port: u16, running_server: *Server) !void {
            var environment = try swoop.http.Environment.initSystem(std.testing.allocator, io);
            defer environment.deinit();
            var client = environment.newClient();
            defer client.deinit();

            const origin: talon.http.client.Origin = .{
                .scheme = .http,
                .host = "127.0.0.1",
                .port = request_port,
            };
            inline for (.{ "/", "/again" }) |target| {
                var response = try client.get(origin, target);
                defer response.deinit();
                try std.testing.expectEqual(@as(u16, 200), response.status());
                try std.testing.expectEqual(@as(u64, 2), try response.finish());
            }

            const pool = client.poolStats();
            try std.testing.expectEqual(@as(u64, 1), pool.created);
            try std.testing.expectEqual(@as(u64, 1), pool.reused);
            running_server.shutdown();
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(serveTcp, .{ &server, &listener });
    try group.spawn(Fns.exercise, .{ rt.io(), port, &server });
    try group.wait();
    try std.testing.expect(!group.hasFailed());
}

test "load-testing HTTP client surfaces stale pooled connections without retrying" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var listener = try talon.TcpListener.listen(
        try zio.net.IpAddress.parseIp4("127.0.0.1", 0),
        .{},
    );
    const port = listener.server.socket.address.ip.getPort();

    var app: App = .{};
    var server = try Server.init(std.testing.allocator, &app, .{});
    defer server.deinit();
    var server_stopped: zio.ResetEvent = .init;

    const Fns = struct {
        fn serve(running_server: *Server, tcp_listener: *talon.TcpListener, stopped: *zio.ResetEvent) !void {
            try running_server.serve(tcp_listener);
            stopped.set();
        }

        fn exercise(io: std.Io, request_port: u16, running_server: *Server, stopped: *zio.ResetEvent) !void {
            defer if (!stopped.isSet()) running_server.shutdown();

            var environment = try swoop.http.Environment.initSystem(std.testing.allocator, io);
            defer environment.deinit();
            var client = environment.newClient();
            defer client.deinit();

            const origin: talon.http.client.Origin = .{
                .scheme = .http,
                .host = "127.0.0.1",
                .port = request_port,
            };
            {
                var response = try client.get(origin, "/");
                defer response.deinit();
                _ = try response.finish();
            }

            running_server.shutdown();
            try stopped.wait();
            try std.testing.expectError(error.HttpProtocolFailed, client.get(origin, "/again"));

            const pool = client.poolStats();
            try std.testing.expectEqual(@as(u64, 1), pool.created);
            try std.testing.expect(pool.reused >= 1);
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{ &server, &listener, &server_stopped });
    try group.spawn(Fns.exercise, .{ rt.io(), port, &server, &server_stopped });
    try group.wait();
    try std.testing.expect(!group.hasFailed());
}
