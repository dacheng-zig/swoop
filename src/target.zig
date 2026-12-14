//! Unified URI target parsing for HTTP/HTTPS, WebSocket, and raw TCP.
//! All returned slices borrow the input URL with zero allocations.

const std = @import("std");

pub const ParseError = error{ InvalidUrl, UnsupportedScheme };

pub const HttpScheme = enum { http, https };

pub const TlsVerification = enum {
    system,
    self_signed,
    insecure_no_verification,
};

pub const Origin = struct {
    scheme: HttpScheme = .http,
    host: []const u8,
    port: u16,

    pub fn defaultPort(scheme: HttpScheme) u16 {
        return switch (scheme) {
            .http => 80,
            .https => 443,
        };
    }

    pub fn eql(self: Origin, other: Origin) bool {
        return self.scheme == other.scheme and
            self.port == other.port and
            std.mem.eql(u8, self.host, other.host);
    }
};

pub const Http = struct {
    pub const Scheme = HttpScheme;

    scheme: HttpScheme,
    host: []const u8,
    port: u16,
    request_target: []const u8,

    pub fn origin(self: Http) Origin {
        return .{
            .scheme = self.scheme,
            .host = self.host,
            .port = self.port,
        };
    }

    pub fn parse(url: []const u8) ParseError!Http {
        const scheme: HttpScheme, const prefix: []const u8, const default_port: u16 =
            if (std.mem.startsWith(u8, url, "http://"))
                .{ .http, "http://", 80 }
            else if (std.mem.startsWith(u8, url, "https://"))
                .{ .https, "https://", 443 }
            else
                return classifySchemeError(url);

        const parts = try parsePathTarget(url[prefix.len..], default_port);
        return .{
            .scheme = scheme,
            .host = parts.host,
            .port = parts.port,
            .request_target = parts.request_target,
        };
    }
};

pub const Ws = struct {
    pub const Scheme = enum { ws, wss };

    scheme: Scheme,
    host: []const u8,
    port: u16,
    request_target: []const u8,

    pub fn origin(self: Ws) Origin {
        return .{
            .scheme = switch (self.scheme) {
                .ws => .http,
                .wss => .https,
            },
            .host = self.host,
            .port = self.port,
        };
    }

    pub fn parse(url: []const u8) ParseError!Ws {
        const scheme: Scheme, const prefix: []const u8, const default_port: u16 =
            if (std.mem.startsWith(u8, url, "ws://"))
                .{ .ws, "ws://", 80 }
            else if (std.mem.startsWith(u8, url, "wss://"))
                .{ .wss, "wss://", 443 }
            else
                return classifySchemeError(url);

        const parts = try parsePathTarget(url[prefix.len..], default_port);
        return .{
            .scheme = scheme,
            .host = parts.host,
            .port = parts.port,
            .request_target = parts.request_target,
        };
    }
};

pub const Tcp = struct {
    host: []const u8,
    port: u16,

    pub fn parse(url: []const u8) ParseError!Tcp {
        const prefix = "tcp://";
        if (!std.mem.startsWith(u8, url, prefix)) return classifySchemeError(url);
        const rest = url[prefix.len..];
        if (std.mem.indexOfAny(u8, rest, "/?#") != null) return error.InvalidUrl;
        const authority = try parseAuthority(rest, null);
        return .{ .host = authority.host, .port = authority.port };
    }
};

const Authority = struct {
    host: []const u8,
    port: u16,
};

const PathParts = struct {
    host: []const u8,
    port: u16,
    request_target: []const u8,
};

fn classifySchemeError(url: []const u8) ParseError {
    return if (std.mem.indexOf(u8, url, "://") != null)
        error.UnsupportedScheme
    else
        error.InvalidUrl;
}

pub fn isValidHost(host: []const u8) bool {
    if (host.len == 0) return false;
    for (host) |b| {
        if (b <= 0x20 or b >= 0x7F) return false;
        switch (b) {
            '/', '?', '#', '@', '[', ']' => return false,
            else => {},
        }
    }
    return true;
}

pub fn isValidRequestTarget(request_target: []const u8) bool {
    for (request_target) |b| {
        if (b <= 0x20 or b == 0x7F) return false;
    }
    return true;
}

fn parsePathTarget(rest: []const u8, default_port: u16) error{InvalidUrl}!PathParts {
    if (std.mem.indexOfScalar(u8, rest, '#') != null) return error.InvalidUrl;

    const authority_end = std.mem.indexOfAny(u8, rest, "/?") orelse rest.len;
    const authority = try parseAuthority(rest[0..authority_end], default_port);
    const request_target = if (authority_end == rest.len)
        "/"
    else
        rest[authority_end..];
    if (!isValidRequestTarget(request_target)) return error.InvalidUrl;

    return .{
        .host = authority.host,
        .port = authority.port,
        .request_target = request_target,
    };
}

fn parseAuthority(authority: []const u8, default_port: ?u16) error{InvalidUrl}!Authority {
    if (authority.len == 0 or std.mem.indexOfScalar(u8, authority, '@') != null) {
        return error.InvalidUrl;
    }

    if (authority[0] == '[') {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return error.InvalidUrl;
        const host = authority[1..close];
        if (!isValidHost(host)) return error.InvalidUrl;
        const suffix = authority[close + 1 ..];
        if (suffix.len == 0) {
            return .{ .host = host, .port = default_port orelse return error.InvalidUrl };
        }
        if (suffix[0] != ':' or suffix.len == 1) return error.InvalidUrl;
        return .{ .host = host, .port = try parsePort(suffix[1..]) };
    }

    if (std.mem.indexOfScalar(u8, authority, ':')) |colon| {
        if (colon == 0 or colon + 1 == authority.len) return error.InvalidUrl;
        // Reject unbracketed IPv6 literals with multiple colons.
        if (std.mem.indexOfScalar(u8, authority[colon + 1 ..], ':') != null) return error.InvalidUrl;
        const host = authority[0..colon];
        if (!isValidHost(host)) return error.InvalidUrl;
        return .{
            .host = host,
            .port = try parsePort(authority[colon + 1 ..]),
        };
    }

    if (!isValidHost(authority)) return error.InvalidUrl;
    return .{
        .host = authority,
        .port = default_port orelse return error.InvalidUrl,
    };
}

fn parsePort(text: []const u8) error{InvalidUrl}!u16 {
    const port = std.fmt.parseInt(u16, text, 10) catch return error.InvalidUrl;
    if (port == 0) return error.InvalidUrl;
    return port;
}

test "fuzz URI target parsers never crash and always return valid borrowed slices" {
    const Corpus = struct {
        fn check(_: void, smith: *std.testing.Smith) !void {
            var buf: [256]u8 = undefined;
            const len = smith.slice(&buf);
            const input = buf[0..len];

            if (Http.parse(input)) |h| {
                try std.testing.expect(h.port != 0);
                try std.testing.expect(h.host.len > 0);
                try std.testing.expect(h.request_target.len > 0);
                try std.testing.expect(h.origin().eql(.{ .scheme = h.scheme, .host = h.host, .port = h.port }));
            } else |_| {}

            if (Ws.parse(input)) |w| {
                try std.testing.expect(w.port != 0);
                try std.testing.expect(w.host.len > 0);
                try std.testing.expect(w.request_target.len > 0);
                try std.testing.expectEqual(w.port, w.origin().port);
            } else |_| {}

            if (Tcp.parse(input)) |t| {
                try std.testing.expect(t.port != 0);
                try std.testing.expect(t.host.len > 0);
            } else |_| {}
        }
    };
    try std.testing.fuzz({}, Corpus.check, .{
        .corpus = &.{
            "http://127.0.0.1:8080/health?ok=1",
            "https://[::1]:9443?q=1",
            "ws://example.test/ws",
            "wss://[::1]/stream",
            "tcp://127.0.0.1:6379",
            "http://user@bad/",
            "http://[::1",
            "://",
            "",
        },
    });
}
