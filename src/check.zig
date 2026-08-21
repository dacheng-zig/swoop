const std = @import("std");

pub const Check = struct {
    pub fn status(response: anytype, expected: u16) !void {
        if (response.status() != expected) return error.UnexpectedStatus;
    }

    pub fn header(response: anytype, name: []const u8, expected: []const u8) !void {
        const actual = response.header(name) orelse return error.MissingHeader;
        if (!std.mem.eql(u8, actual, expected)) return error.UnexpectedHeader;
    }

    pub fn bodyEqual(body: anytype, expected: []const u8) !void {
        if (!std.mem.eql(u8, body.bytes(), expected)) return error.UnexpectedBody;
    }

    pub fn bodyContains(body: anytype, needle: []const u8) !void {
        if (std.mem.indexOf(u8, body.bytes(), needle) == null) return error.MissingBodySubstring;
    }

    pub const Context = struct {
        pub fn status(_: Context, response: anytype, expected: u16) !void {
            return Check.status(response, expected);
        }

        pub fn header(_: Context, response: anytype, name: []const u8, expected: []const u8) !void {
            return Check.header(response, name, expected);
        }

        pub fn bodyEqual(_: Context, body: anytype, expected: []const u8) !void {
            return Check.bodyEqual(body, expected);
        }

        pub fn bodyContains(_: Context, body: anytype, needle: []const u8) !void {
            return Check.bodyContains(body, needle);
        }
    };
};
