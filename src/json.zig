const std = @import("std");
const http = @import("http.zig");
const limits = @import("limits.zig");

pub const PathSegment = union(enum) {
    field: []const u8,
    index: usize,
};

pub const JsonAccessError = error{
    MissingJsonPath,
    UnexpectedJsonType,
};

pub const JsonReadError = http.BodyReadError || error{InvalidJson};

pub const Document = struct {
    body: http.OwnedBody,
    parsed: std.json.Parsed(std.json.Value),

    pub fn deinit(self: *Document) void {
        self.parsed.deinit();
        self.body.deinit();
        self.* = undefined;
    }

    pub fn bytes(self: *const Document) []const u8 {
        return self.body.bytes();
    }

    pub fn value(self: *const Document, path: []const PathSegment) JsonAccessError!*const std.json.Value {
        var current: *const std.json.Value = &self.parsed.value;
        for (path) |segment| {
            current = switch (segment) {
                .field => |field| switch (current.*) {
                    .object => |object| object.getPtr(field) orelse return error.MissingJsonPath,
                    else => return error.UnexpectedJsonType,
                },
                .index => |index| switch (current.*) {
                    .array => |array| if (index < array.items.len)
                        &array.items[index]
                    else
                        return error.MissingJsonPath,
                    else => return error.UnexpectedJsonType,
                },
            };
        }
        return current;
    }

    pub fn string(self: *const Document, path: []const PathSegment) JsonAccessError![]const u8 {
        return switch ((try self.value(path)).*) {
            .string => |string_value| string_value,
            else => error.UnexpectedJsonType,
        };
    }

    pub fn integer(self: *const Document, path: []const PathSegment) JsonAccessError!i64 {
        return switch ((try self.value(path)).*) {
            .integer => |integer_value| integer_value,
            else => error.UnexpectedJsonType,
        };
    }

    pub fn float(self: *const Document, path: []const PathSegment) JsonAccessError!f64 {
        return switch ((try self.value(path)).*) {
            .float => |float_value| float_value,
            else => error.UnexpectedJsonType,
        };
    }

    pub fn boolean(self: *const Document, path: []const PathSegment) JsonAccessError!bool {
        return switch ((try self.value(path)).*) {
            .bool => |boolean_value| boolean_value,
            else => error.UnexpectedJsonType,
        };
    }
};

pub const Context = struct {
    max_body_bytes: usize = limits.default_json_body_bytes,

    pub fn read(self: Context, response: anytype) JsonReadError!Document {
        var body = try response.readBody(self.max_body_bytes);
        errdefer body.deinit();

        const parsed = std.json.parseFromSlice(
            std.json.Value,
            body.bodyAllocator(),
            body.bytes(),
            .{},
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.HttpResourceLimit,
            else => return error.InvalidJson,
        };
        return .{
            .body = body,
            .parsed = parsed,
        };
    }
};
