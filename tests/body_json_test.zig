const std = @import("std");
const swoop = @import("swoop");
const zio = @import("zio");
const test_server = @import("test_server.zig");

const App = struct {
    pub fn handle(_: *App, req: *std.http.Server.Request) !void {
        if (std.mem.eql(u8, req.head.target, "/body/exact")) {
            try req.respond("12345678", .{});
            return;
        }
        if (std.mem.eql(u8, req.head.target, "/body/over")) {
            try req.respond("123456789", .{});
            return;
        }
        if (std.mem.eql(u8, req.head.target, "/json/valid")) {
            try req.respond(
                \\{"user":{"name":"Ada","id":42,"active":true,"ratio":1.5},"items":[{"sku":"A-1"}]}
            , .{ .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} });
            return;
        }
        if (std.mem.eql(u8, req.head.target, "/json/invalid")) {
            try req.respond("{", .{ .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} });
            return;
        }
        try req.respond("not found", .{ .status = .not_found });
    }
};

const Server = test_server.LoopbackServer(App);

fn serve(server: *Server) void {
    server.serve();
}

test "HTTP response bodies are owned checked and hard bounded" {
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
            {
                var response = try vu.http.get(self.origin, "/body/exact");
                defer response.deinit();
                var body = try response.readBody(64 * 1024);
                defer body.deinit();

                try std.testing.expectEqualStrings("12345678", body.bytes());
                // Known Content-Length allocates exact length rather than max_decoded_bytes.
                try std.testing.expectEqual(@as(usize, 8), body.storage.len);
                try body.expectEqual("12345678");
                try body.expectContains("3456");
                try std.testing.expectError(error.UnexpectedBody, body.expectEqual("1234567"));
                try std.testing.expectError(error.MissingBodySubstring, body.expectContains("abcd"));
                try std.testing.expectError(error.ResponseBodyAlreadyConsumed, response.drain());
            }
            {
                var response = try vu.http.get(self.origin, "/body/exact");
                defer response.deinit();
                var stack_buf: [16]u8 = undefined;
                const slice = try response.readBodyInto(&stack_buf);
                try std.testing.expectEqualStrings("12345678", slice);
            }
            {
                var response = try vu.http.get(self.origin, "/body/over");
                defer response.deinit();
                var small_buf: [8]u8 = undefined;
                try std.testing.expectError(error.HttpResourceLimit, response.readBodyInto(&small_buf));
            }
            {
                var response = try vu.http.get(self.origin, "/body/over");
                defer response.deinit();
                try std.testing.expectError(error.HttpResourceLimit, response.readBody(8));
                try std.testing.expectError(error.ResponseBodyAlreadyConsumed, response.readBody(8));
            }
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(serve, .{&server});

    var scenario: Scenario = .{
        .origin = .{ .scheme = .http, .host = "127.0.0.1", .port = port },
        .server = &server,
    };
    var report = try test_server.runOnce(&scenario, rt.io(), 30);
    defer report.deinit();
    try group.wait();
    try std.testing.expectEqual(@as(u64, 0), report.failed);
}

test "JSON documents and typed structs own response bytes" {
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

            const Payload = struct {
                user: struct {
                    name: []const u8,
                    id: i64,
                    active: bool,
                    ratio: f64,
                },
                items: []const struct { sku: []const u8 },
            };
            var typed: swoop.http.ParsedJson(Payload) = undefined;
            {
                var response = try vu.http.get(self.origin, "/json/valid");
                typed = try response.readJson(Payload, swoop.http.default_json_body_bytes);
                response.deinit();
            }
            defer typed.deinit();
            try std.testing.expectEqualStrings("Ada", typed.value().user.name);
            try std.testing.expectEqual(@as(i64, 42), typed.value().user.id);
            try std.testing.expect(typed.value().user.active);
            try std.testing.expectApproxEqAbs(@as(f64, 1.5), typed.value().user.ratio, 0.00001);
            try std.testing.expectEqualStrings("A-1", typed.value().items[0].sku);

            var document: swoop.http.JsonDocument = undefined;
            {
                var response = try vu.http.get(self.origin, "/json/valid");
                document = try response.readJsonDocument(swoop.http.default_json_body_bytes);
                response.deinit();
            }
            defer document.deinit();

            try std.testing.expectEqualStrings("Ada", try document.string(&.{ .{ .field = "user" }, .{ .field = "name" } }));
            try std.testing.expectEqual(@as(i64, 42), try document.integer(&.{ .{ .field = "user" }, .{ .field = "id" } }));
            try std.testing.expect(try document.boolean(&.{ .{ .field = "user" }, .{ .field = "active" } }));
            try std.testing.expectApproxEqAbs(@as(f64, 1.5), try document.float(&.{ .{ .field = "user" }, .{ .field = "ratio" } }), 0.00001);
            try std.testing.expectEqualStrings("A-1", try document.string(&.{ .{ .field = "items" }, .{ .index = 0 }, .{ .field = "sku" } }));
            try std.testing.expectError(error.MissingJsonPath, document.string(&.{ .{ .field = "user" }, .{ .field = "missing" } }));
            try std.testing.expectError(error.UnexpectedJsonType, document.boolean(&.{ .{ .field = "user" }, .{ .field = "name" } }));
            try std.testing.expectError(error.UnexpectedJsonType, document.string(&.{ .{ .field = "user" }, .{ .index = 0 } }));

            {
                var response = try vu.http.get(self.origin, "/json/invalid");
                defer response.deinit();
                try std.testing.expectError(error.InvalidJson, response.readJsonDocument(swoop.http.default_json_body_bytes));
            }
            {
                var response = try vu.http.get(self.origin, "/json/valid");
                defer response.deinit();
                try std.testing.expectError(
                    error.InvalidBodyLimit,
                    response.readJsonDocument(swoop.http.max_inspected_body_bytes + 1),
                );
            }

            try std.testing.expectError(error.InvalidJson, vu.transaction("parse_json", struct {
                fn call(v: *swoop.Vu, req_origin: swoop.http.Origin) !void {
                    var response = try v.http.get(req_origin, "/json/invalid");
                    defer response.deinit();
                    var parsed = try response.readJsonDocument(swoop.http.default_json_body_bytes);
                    defer parsed.deinit();
                }
            }.call, .{self.origin}));

            try std.testing.expectError(error.HttpResourceLimit, vu.transaction("body_limit", struct {
                fn call(v: *swoop.Vu, req_origin: swoop.http.Origin) !void {
                    var response = try v.http.get(req_origin, "/body/over");
                    defer response.deinit();
                    var body = try response.readBody(8);
                    defer body.deinit();
                }
            }.call, .{self.origin}));

            try std.testing.expectError(error.UnexpectedBody, vu.transaction("body_check", struct {
                fn call(v: *swoop.Vu, req_origin: swoop.http.Origin) !void {
                    var response = try v.http.get(req_origin, "/body/exact");
                    defer response.deinit();
                    var body = try response.readBody(8);
                    defer body.deinit();
                    try body.expectEqual("wrong");
                }
            }.call, .{self.origin}));

            try std.testing.expectError(error.MissingJsonPath, vu.transaction("json_path", struct {
                fn call(_: *swoop.Vu, parsed: *swoop.http.JsonDocument) !void {
                    _ = try parsed.string(&.{ .{ .field = "user" }, .{ .field = "missing" } });
                }
            }.call, .{&document}));

            try std.testing.expectError(error.UnexpectedJsonType, vu.transaction("json_type", struct {
                fn call(_: *swoop.Vu, parsed: *swoop.http.JsonDocument) !void {
                    _ = try parsed.boolean(&.{ .{ .field = "user" }, .{ .field = "name" } });
                }
            }.call, .{&document}));
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(serve, .{&server});

    var scenario: Scenario = .{
        .origin = .{ .scheme = .http, .host = "127.0.0.1", .port = port },
        .server = &server,
    };
    var report = try test_server.runOnce(&scenario, rt.io(), 30);
    defer report.deinit();
    try group.wait();

    const samples = report.errorSamples();
    try std.testing.expectEqual(@as(usize, 5), samples.len);
    try std.testing.expectEqual(swoop.ErrorCode.check, samples[0].code);
    try std.testing.expectEqualStrings("InvalidJson", samples[0].messageSlice());
    try std.testing.expectEqual(swoop.ErrorCode.resource_limit, samples[1].code);
    try std.testing.expectEqual(swoop.ErrorCode.check, samples[2].code);
    try std.testing.expectEqualStrings("UnexpectedBody", samples[2].messageSlice());
    try std.testing.expectEqual(swoop.ErrorCode.check, samples[3].code);
    try std.testing.expectEqualStrings("MissingJsonPath", samples[3].messageSlice());
    try std.testing.expectEqual(swoop.ErrorCode.check, samples[4].code);
    try std.testing.expectEqualStrings("UnexpectedJsonType", samples[4].messageSlice());
}
