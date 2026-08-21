const std = @import("std");
const swoop = @import("swoop");
const talon = @import("talon");
const zio = @import("zio");

const App = struct {
    pub fn handle(_: *App, request: *talon.http.Request, response: *talon.http.Response) !void {
        if (std.mem.eql(u8, request.target(), "/body/exact")) {
            try response.respond("12345678", .{});
            return;
        }
        if (std.mem.eql(u8, request.target(), "/body/over")) {
            try response.respond("123456789", .{});
            return;
        }
        if (std.mem.eql(u8, request.target(), "/json/valid")) {
            try response.respond(
                \\{"user":{"name":"Ada","id":42,"active":true,"ratio":1.5},"items":[{"sku":"A-1"}]}
            , .{ .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} });
            return;
        }
        if (std.mem.eql(u8, request.target(), "/json/invalid")) {
            try response.respond("{", .{ .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} });
            return;
        }
        try response.respond("not found", .{ .status = .not_found });
    }
};

const Server = talon.http.Server(App);

fn serve(server: *Server, listener: *talon.MemoryListener) !void {
    try server.serve(listener);
}

fn exerciseJson(io: std.Io, listener: *talon.MemoryListener, server: *Server) !void {
    defer server.shutdown();
    var client = swoop.http.Client(talon.http.client.MemoryConnector).init(
        std.testing.allocator,
        .{ .listener = listener },
        .{},
    );
    defer client.deinit();

    const origin: talon.http.client.Origin = .{ .host = "memory", .port = 80 };
    var document: swoop.json.Document = undefined;
    {
        var response = try client.get(origin, "/json/valid");
        document = try (swoop.json.Context{}).read(&response);
        response.deinit();
    }
    defer document.deinit();

    try std.testing.expectEqualStrings("Ada", try document.string(&.{
        .{ .field = "user" },
        .{ .field = "name" },
    }));
    try std.testing.expectEqual(@as(i64, 42), try document.integer(&.{
        .{ .field = "user" },
        .{ .field = "id" },
    }));
    try std.testing.expect(try document.boolean(&.{
        .{ .field = "user" },
        .{ .field = "active" },
    }));
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), try document.float(&.{
        .{ .field = "user" },
        .{ .field = "ratio" },
    }), 0.00001);
    try std.testing.expectEqualStrings("A-1", try document.string(&.{
        .{ .field = "items" },
        .{ .index = 0 },
        .{ .field = "sku" },
    }));
    try std.testing.expectError(error.MissingJsonPath, document.string(&.{
        .{ .field = "user" },
        .{ .field = "missing" },
    }));
    try std.testing.expectError(error.UnexpectedJsonType, document.boolean(&.{
        .{ .field = "user" },
        .{ .field = "name" },
    }));
    try std.testing.expectError(error.UnexpectedJsonType, document.string(&.{
        .{ .field = "user" },
        .{ .index = 0 },
    }));

    {
        var response = try client.get(origin, "/json/invalid");
        defer response.deinit();
        try std.testing.expectError(error.InvalidJson, (swoop.json.Context{}).read(&response));
    }
    {
        var response = try client.get(origin, "/json/valid");
        defer response.deinit();
        const context: swoop.json.Context = .{
            .max_body_bytes = swoop.limits.max_inspected_body_bytes + 1,
        };
        try std.testing.expectError(error.InvalidBodyLimit, context.read(&response));
    }

    var shard: swoop.metrics.Shard = .{};
    var protocol_state: swoop.metrics.ProtocolState = .{};
    var environment = try swoop.http.Environment.initSystem(std.testing.allocator, io);
    defer environment.deinit();
    var vu = swoop.Vu.init(&environment, &protocol_state, 0, &shard);
    defer vu.deinit();
    try std.testing.expectError(error.InvalidJson, vu.transaction("parse_json", struct {
        fn call(v: *swoop.Vu, c: *@TypeOf(client), request_origin: talon.http.client.Origin) !void {
            var response = try c.get(request_origin, "/json/invalid");
            defer response.deinit();
            var parsed = try v.json.read(&response);
            defer parsed.deinit();
        }
    }.call, .{ &client, origin }));
    try std.testing.expectEqual(swoop.metrics.ErrorCode.check, shard.error_samples[0].code);
    try std.testing.expectEqualStrings("parse_json", shard.error_samples[0].transactionSlice());
    try std.testing.expectEqualStrings("InvalidJson", shard.error_samples[0].messageSlice());

    try std.testing.expectError(error.HttpResourceLimit, vu.transaction("body_limit", struct {
        fn call(_: *swoop.Vu, c: *@TypeOf(client), request_origin: talon.http.client.Origin) !void {
            var response = try c.get(request_origin, "/body/over");
            defer response.deinit();
            var body = try response.readBody(8);
            defer body.deinit();
        }
    }.call, .{ &client, origin }));
    try std.testing.expectEqual(swoop.metrics.ErrorCode.resource_limit, shard.error_samples[1].code);
    try std.testing.expectEqualStrings("body_limit", shard.error_samples[1].transactionSlice());
    try std.testing.expectEqualStrings("HttpResourceLimit", shard.error_samples[1].messageSlice());

    try std.testing.expectError(error.UnexpectedBody, vu.transaction("body_check", struct {
        fn call(v: *swoop.Vu, c: *@TypeOf(client), request_origin: talon.http.client.Origin) !void {
            var response = try c.get(request_origin, "/body/exact");
            defer response.deinit();
            var body = try response.readBody(8);
            defer body.deinit();
            try v.check.bodyEqual(&body, "wrong");
        }
    }.call, .{ &client, origin }));
    try std.testing.expectEqual(swoop.metrics.ErrorCode.check, shard.error_samples[2].code);
    try std.testing.expectEqualStrings("body_check", shard.error_samples[2].transactionSlice());
    try std.testing.expectEqualStrings("UnexpectedBody", shard.error_samples[2].messageSlice());

    try std.testing.expectError(error.MissingJsonPath, vu.transaction("json_path", struct {
        fn call(_: *swoop.Vu, parsed: *swoop.json.Document) !void {
            _ = try parsed.string(&.{
                .{ .field = "user" },
                .{ .field = "missing" },
            });
        }
    }.call, .{&document}));
    try std.testing.expectEqual(swoop.metrics.ErrorCode.check, shard.error_samples[3].code);
    try std.testing.expectEqualStrings("json_path", shard.error_samples[3].transactionSlice());
    try std.testing.expectEqualStrings("MissingJsonPath", shard.error_samples[3].messageSlice());

    try std.testing.expectError(error.UnexpectedJsonType, vu.transaction("json_type", struct {
        fn call(_: *swoop.Vu, parsed: *swoop.json.Document) !void {
            _ = try parsed.boolean(&.{
                .{ .field = "user" },
                .{ .field = "name" },
            });
        }
    }.call, .{&document}));
    try std.testing.expectEqual(swoop.metrics.ErrorCode.check, shard.error_samples[4].code);
    try std.testing.expectEqualStrings("json_type", shard.error_samples[4].transactionSlice());
    try std.testing.expectEqualStrings("UnexpectedJsonType", shard.error_samples[4].messageSlice());
}

fn exerciseBodies(listener: *talon.MemoryListener, server: *Server) !void {
    defer server.shutdown();
    var client = swoop.http.Client(talon.http.client.MemoryConnector).init(
        std.testing.allocator,
        .{ .listener = listener },
        .{},
    );
    defer client.deinit();

    const origin: talon.http.client.Origin = .{ .host = "memory", .port = 80 };
    {
        var response = try client.get(origin, "/body/exact");
        defer response.deinit();
        var body = try response.readBody(8);
        defer body.deinit();

        try std.testing.expectEqualStrings("12345678", body.bytes());
        try swoop.Check.bodyEqual(&body, "12345678");
        try swoop.Check.bodyContains(&body, "3456");
        try std.testing.expectError(error.UnexpectedBody, swoop.Check.bodyEqual(&body, "1234567"));
        try std.testing.expectError(error.MissingBodySubstring, swoop.Check.bodyContains(&body, "abcd"));
        try std.testing.expectError(error.ResponseBodyAlreadyConsumed, response.finish());
    }
    {
        var response = try client.get(origin, "/body/over");
        defer response.deinit();
        try std.testing.expectError(error.HttpResourceLimit, response.readBody(8));
        try std.testing.expectError(error.ResponseBodyAlreadyConsumed, response.readBody(8));
    }
}

test "HTTP response bodies are owned checked and hard bounded" {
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
    try group.spawn(exerciseBodies, .{ &listener, &server });
    try group.wait();
    try std.testing.expect(!group.hasFailed());
}

test "JSON documents own response bytes and provide typed paths" {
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
    try group.spawn(exerciseJson, .{ rt.io(), &listener, &server });
    try group.wait();
    try std.testing.expect(!group.hasFailed());
}
