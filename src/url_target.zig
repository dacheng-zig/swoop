const std = @import("std");

pub const ParseError = error{InvalidUrl};

pub const Parts = struct {
    host: []const u8,
    port: u16,
    request_target: []const u8,
};

/// Returned slices borrow `rest`.
pub fn parse(rest: []const u8, default_port: u16) ParseError!Parts {
    if (std.mem.indexOfScalar(u8, rest, '#') != null) return error.InvalidUrl;

    const authority_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const authority = rest[0..authority_end];
    if (authority.len == 0 or std.mem.indexOfScalar(u8, authority, '@') != null) return error.InvalidUrl;

    var host: []const u8 = undefined;
    var port = default_port;
    if (authority[0] == '[') {
        const closing_bracket = std.mem.indexOfScalar(u8, authority, ']') orelse return error.InvalidUrl;
        if (closing_bracket == 1) return error.InvalidUrl;
        host = authority[1..closing_bracket];
        const suffix = authority[closing_bracket + 1 ..];
        if (suffix.len != 0) {
            if (suffix[0] != ':' or suffix.len == 1) return error.InvalidUrl;
            port = parsePort(suffix[1..]) catch return error.InvalidUrl;
        }
    } else {
        const colon = std.mem.indexOfScalar(u8, authority, ':');
        if (colon) |index| {
            if (index == 0 or index + 1 == authority.len) return error.InvalidUrl;
            host = authority[0..index];
            port = parsePort(authority[index + 1 ..]) catch return error.InvalidUrl;
        } else {
            host = authority;
        }
    }
    if (host.len == 0) return error.InvalidUrl;

    const request_target = if (authority_end == rest.len)
        "/"
    else if (rest[authority_end] == '/' or rest[authority_end] == '?')
        rest[authority_end..]
    else
        return error.InvalidUrl;

    return .{
        .host = host,
        .port = port,
        .request_target = request_target,
    };
}

fn parsePort(source: []const u8) !u16 {
    const port = try std.fmt.parseInt(u16, source, 10);
    if (port == 0) return error.InvalidPort;
    return port;
}
