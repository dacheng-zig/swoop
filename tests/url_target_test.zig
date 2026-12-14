const std = @import("std");
const swoop = @import("swoop");

fn expectParts(target: anytype, host: []const u8, port: u16, request_target: []const u8) !void {
    try std.testing.expectEqualStrings(host, target.host);
    try std.testing.expectEqual(port, target.port);
    try std.testing.expectEqualStrings(request_target, target.request_target);
}

test "HTTP and WebSocket targets preserve protocol-specific schemes and defaults" {
    const http = try swoop.http.Target.parse("http://service.example.test/path");
    try std.testing.expectEqual(swoop.http.Target.Scheme.http, http.scheme);
    try expectParts(http, "service.example.test", 80, "/path");

    const https = try swoop.http.Target.parse("https://service.example.test/path");
    try std.testing.expectEqual(swoop.http.Target.Scheme.https, https.scheme);
    try expectParts(https, "service.example.test", 443, "/path");

    const ws = try swoop.ws.Target.parse("ws://service.example.test/path");
    try std.testing.expectEqual(swoop.ws.Target.Scheme.ws, ws.scheme);
    try expectParts(ws, "service.example.test", 80, "/path");

    const wss = try swoop.ws.Target.parse("wss://service.example.test/path");
    try std.testing.expectEqual(swoop.ws.Target.Scheme.wss, wss.scheme);
    try expectParts(wss, "service.example.test", 443, "/path");
}

test "HTTP and WebSocket targets share authority and request-target semantics" {
    const cases = [_]struct {
        http_url: []const u8,
        ws_url: []const u8,
        host: []const u8,
        port: u16,
        request_target: []const u8,
    }{
        .{
            .http_url = "http://localhost:8080/",
            .ws_url = "ws://localhost:8080/",
            .host = "localhost",
            .port = 8080,
            .request_target = "/",
        },
        .{
            .http_url = "http://127.0.0.1?health=1",
            .ws_url = "ws://127.0.0.1?health=1",
            .host = "127.0.0.1",
            .port = 80,
            .request_target = "?health=1",
        },
        .{
            .http_url = "https://[::1]:9443/stream?q=1",
            .ws_url = "wss://[::1]:9443/stream?q=1",
            .host = "::1",
            .port = 9443,
            .request_target = "/stream?q=1",
        },
    };

    for (cases) |case| {
        try expectParts(try swoop.http.Target.parse(case.http_url), case.host, case.port, case.request_target);
        try expectParts(try swoop.ws.Target.parse(case.ws_url), case.host, case.port, case.request_target);
    }
}

test "targets enforce port boundaries" {
    try expectParts(try swoop.http.Target.parse("http://localhost:1/"), "localhost", 1, "/");
    try expectParts(try swoop.ws.Target.parse("ws://localhost:65535/"), "localhost", 65535, "/");

    try std.testing.expectError(error.InvalidUrl, swoop.http.Target.parse("http://localhost:0/"));
    try std.testing.expectError(error.InvalidUrl, swoop.http.Target.parse("http://localhost:65536/"));
    try std.testing.expectError(error.InvalidUrl, swoop.ws.Target.parse("ws://localhost:0/"));
    try std.testing.expectError(error.InvalidUrl, swoop.ws.Target.parse("ws://localhost:65536/"));
}

test "targets reject malformed URLs consistently" {
    const cases = [_]struct { http_url: []const u8, ws_url: []const u8 }{
        .{ .http_url = "http://", .ws_url = "ws://" },
        .{ .http_url = "http://user@example.test/", .ws_url = "ws://user@example.test/" },
        .{ .http_url = "http://example.test/path#fragment", .ws_url = "ws://example.test/path#fragment" },
        .{ .http_url = "http://example.test:/", .ws_url = "ws://example.test:/" },
        .{ .http_url = "http://[::1/", .ws_url = "ws://[::1/" },
        .{ .http_url = "http://evil.test\r\nX-Injected:1/", .ws_url = "ws://evil.test\r\nX-Injected:1/" },
        .{ .http_url = "http://example.test/bad path", .ws_url = "ws://example.test/bad path" },
        .{ .http_url = "http://example.test/bad\r\npath", .ws_url = "ws://example.test/bad\r\npath" },
    };

    for (cases) |case| {
        try std.testing.expectError(error.InvalidUrl, swoop.http.Target.parse(case.http_url));
        try std.testing.expectError(error.InvalidUrl, swoop.ws.Target.parse(case.ws_url));
    }
}

test "targets reject schemes from other protocols and non-lowercase schemes" {
    try std.testing.expectError(error.UnsupportedScheme, swoop.http.Target.parse("ws://example.test/"));
    try std.testing.expectError(error.UnsupportedScheme, swoop.ws.Target.parse("http://example.test/"));
    try std.testing.expectError(error.UnsupportedScheme, swoop.http.Target.parse("HTTP://example.test/"));
    try std.testing.expectError(error.UnsupportedScheme, swoop.ws.Target.parse("WS://example.test/"));
    try std.testing.expectError(error.InvalidUrl, swoop.http.Target.parse("example.test:8080"));
    try std.testing.expectError(error.InvalidUrl, swoop.ws.Target.parse("example.test:8080"));
}

test "TCP targets require a TCP authority with an explicit port" {
    const hostname = try swoop.tcp.Target.parse("tcp://service.example.test:443");
    try std.testing.expectEqualStrings("service.example.test", hostname.host);
    try std.testing.expectEqual(@as(u16, 443), hostname.port);

    const ipv6 = try swoop.tcp.Target.parse("tcp://[::1]:19090");
    try std.testing.expectEqualStrings("::1", ipv6.host);
    try std.testing.expectEqual(@as(u16, 19090), ipv6.port);
}

test "TCP targets reject non-endpoint URL components and invalid authorities" {
    const invalid_urls = [_][]const u8{
        "tcp://",
        "tcp://example.test",
        "tcp://example.test:0",
        "tcp://example.test:65536",
        "tcp://example.test:443/path",
        "tcp://example.test:443?query=1",
        "tcp://example.test:443#fragment",
        "tcp://user@example.test:443",
        "tcp://::1:443",
        "tcp://[::1]",
        "tcp://evil.test\r\n:443",
        "tcp://bad host:443",
    };
    for (invalid_urls) |url| {
        try std.testing.expectError(error.InvalidUrl, swoop.tcp.Target.parse(url));
    }

    try std.testing.expectError(error.UnsupportedScheme, swoop.tcp.Target.parse("http://example.test:443"));
    try std.testing.expectError(error.UnsupportedScheme, swoop.tcp.Target.parse("TCP://example.test:443"));
}
