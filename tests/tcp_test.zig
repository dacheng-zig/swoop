const std = @import("std");
const swoop = @import("swoop");
const zio = @import("zio");
const test_server = @import("test_server.zig");

test "TCP connect options reject invalid endpoints and unbounded buffers" {
    try (swoop.tcp.ConnectOptions{ .host = "localhost", .port = 1 }).validate();
    try (swoop.tcp.ConnectOptions{ .host = "127.0.0.1", .port = 1 }).validate();
    try (swoop.tcp.ConnectOptions{ .host = "::1", .port = 1 }).validate();
    try (swoop.tcp.ConnectOptions{ .host = "cache.example.test", .port = 6379 }).validate();
    const from_url = try swoop.tcp.ConnectOptions.fromUrl("tcp://127.0.0.1:6379");
    try std.testing.expectEqualStrings("127.0.0.1", from_url.host);
    try std.testing.expectEqual(@as(u16, 6379), from_url.port);

    try std.testing.expectError(error.TcpInvalidEndpoint, (swoop.tcp.ConnectOptions{
        .host = "",
        .port = 6379,
    }).validate());
    try std.testing.expectError(error.TcpInvalidEndpoint, (swoop.tcp.ConnectOptions{
        .host = "localhost",
        .port = 0,
    }).validate());
    try std.testing.expectError(error.TcpResourceLimit, (swoop.tcp.ConnectOptions{
        .host = "localhost",
        .port = 1,
        .read_buffer_size = 0,
    }).validate());
    try std.testing.expectError(error.TcpResourceLimit, (swoop.tcp.ConnectOptions{
        .host = "localhost",
        .port = 1,
        .write_buffer_size = swoop.tcp.max_buffer_bytes + 1,
    }).validate());
}

test "TCP direct I/O meters real loopback bytes and lifecycle once" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var listener = try (try zio.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(.{});
    defer listener.close();
    const port = listener.socket.address.ip.getPort();

    const Fns = struct {
        fn serve(l: *zio.net.Server) !void {
            var socket = try l.accept(.{});
            defer socket.close();
            var request: [5]u8 = undefined;
            var reader = socket.reader(&.{});
            try reader.interface.readSliceAll(&request);
            try std.testing.expectEqualStrings("hello", &request);
            try socket.writeAll("world", .fromSeconds(1));
        }
    };

    const Scenario = struct {
        port: u16,

        pub fn run(self: *@This(), vu: *swoop.Vu) !void {
            var stream = try vu.connectTcp(.{
                .host = "127.0.0.1",
                .port = self.port,
                .timeouts = .{ .read = .fromSeconds(1), .write = .fromSeconds(1) },
            });
            try stream.writeAll("hello");
            try stream.flush();
            var first_byte: [1]u8 = undefined;
            try std.testing.expectEqual(@as(usize, 1), try stream.read(&first_byte));
            try std.testing.expectEqual(@as(u8, 'w'), first_byte[0]);
            var rest: [4]u8 = undefined;
            _ = try stream.readAtLeast(&rest, rest.len);
            try std.testing.expectEqualStrings("orld", &rest);

            stream.deinit();
            stream.deinit();
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{&listener});

    var scenario: Scenario = .{ .port = port };
    var report = try test_server.runOnce(&scenario, rt.io(), 30);
    defer report.deinit();
    try group.wait();

    try std.testing.expectEqual(@as(u64, 0), report.failed);
    try std.testing.expectEqual(@as(u64, 0), report.canceled);
    try std.testing.expectEqual(@as(u64, 1), report.tcp.connections_opened);
    try std.testing.expectEqual(@as(u64, 1), report.tcp.connections_closed);
    try std.testing.expectEqual(@as(u64, 5), report.tcp.bytes_sent);
    try std.testing.expectEqual(@as(u64, 5), report.tcp.bytes_received);
    try std.testing.expectEqual(@as(u64, 5), report.bytes_sent);
    try std.testing.expectEqual(@as(u64, 5), report.bytes_received);
    try std.testing.expectEqual(@as(u64, 0), report.tcp.active_connections);
    try std.testing.expectEqual(@as(u64, 1), report.tcp.peak_active_connections);
}

test "TCP stable errors map to transaction taxonomy and preserve connect cause" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var closed_listener = try (try zio.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(.{});
    const closed_port = closed_listener.socket.address.ip.getPort();
    closed_listener.close();

    const Scenario = struct {
        closed_port: u16,

        const Cases = struct {
            fn dns(_: *swoop.Vu) !void {
                return error.TcpDnsFailed;
            }
            fn timeout(_: *swoop.Vu) !void {
                return error.TcpTimeout;
            }
            fn remote(_: *swoop.Vu) !void {
                return error.TcpRemoteClosed;
            }
            fn protocol(_: *swoop.Vu) !void {
                return error.TcpProtocolFailed;
            }
            fn resource(_: *swoop.Vu) !void {
                return error.TcpResourceLimit;
            }
            fn connectRefused(vu: *swoop.Vu, port: u16) !void {
                var stream = try vu.connectTcp(.{ .host = "127.0.0.1", .port = port });
                defer stream.deinit();
            }
        };

        pub fn run(self: *@This(), vu: *swoop.Vu) !void {
            try std.testing.expectError(error.TcpDnsFailed, vu.transaction("tcp.dns", Cases.dns, .{}));
            try std.testing.expectError(error.TcpConnectFailed, vu.transaction("tcp.connect", Cases.connectRefused, .{self.closed_port}));
            try std.testing.expectError(error.TcpTimeout, vu.transaction("tcp.timeout", Cases.timeout, .{}));
            try std.testing.expectError(error.TcpRemoteClosed, vu.transaction("tcp.remote", Cases.remote, .{}));
            try std.testing.expectError(error.TcpProtocolFailed, vu.transaction("tcp.protocol", Cases.protocol, .{}));
            try std.testing.expectError(error.TcpResourceLimit, vu.transaction("tcp.resource", Cases.resource, .{}));
        }
    };

    var scenario: Scenario = .{ .closed_port = closed_port };
    var report = try test_server.runOnce(&scenario, rt.io(), 30);
    defer report.deinit();

    const expected = [_]swoop.ErrorCode{
        .dns,
        .connect,
        .timeout,
        .remote_closed,
        .protocol,
        .resource_limit,
    };
    const samples = report.errorSamples();
    for (expected, samples[0..expected.len]) |code, sample| {
        try std.testing.expectEqual(code, sample.code);
    }
    try std.testing.expectEqualStrings("ConnectionRefused", samples[1].messageSlice());
}

test "TCP metered reader supports built-in framing and normalizes frame errors" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var listener = try (try zio.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(.{});
    defer listener.close();
    const port = listener.socket.address.ip.getPort();

    const Fns = struct {
        fn serve(l: *zio.net.Server) !void {
            const payloads = [_][]const u8{
                "alpha\r\nbeta\r\n",
                &[_]u8{ 0, 3, 'c', 'a', 't', 0, 2, 'o', 'k' },
                "partial",
                "123456789",
            };
            for (payloads) |payload| {
                var socket = try l.accept(.{});
                try socket.writeAll(payload, .fromSeconds(1));
                socket.close();
            }
        }
    };

    const Scenario = struct {
        port: u16,

        fn connectStream(vu: *swoop.Vu, p: u16) !swoop.tcp.Stream {
            return vu.connectTcp(.{
                .host = "127.0.0.1",
                .port = p,
                .timeouts = .{ .read = .fromSeconds(1) },
            });
        }

        pub fn run(self: *@This(), vu: *swoop.Vu) !void {
            {
                var stream = try connectStream(vu, self.port);
                defer stream.deinit();
                var frames = swoop.tcp.framing.Delimited(.{
                    .delimiter = "\r\n",
                    .max_frame = 16,
                }).init(stream.reader());
                try std.testing.expectEqualStrings("alpha", (try frames.next()).?);
                try std.testing.expectEqualStrings("beta", (try frames.next()).?);
                try std.testing.expectEqual(@as(?[]const u8, null), try frames.next());
            }
            {
                var stream = try connectStream(vu, self.port);
                defer stream.deinit();
                var frames = swoop.tcp.framing.LengthPrefixed(.{
                    .length_type = u16,
                    .endian = .big,
                    .max_frame = 8,
                }).init(stream.reader());
                try std.testing.expectEqualStrings("cat", (try frames.next()).?);
                try std.testing.expectEqualStrings("ok", (try frames.next()).?);
                try std.testing.expectEqual(@as(?[]const u8, null), try frames.next());
            }
            {
                var stream = try connectStream(vu, self.port);
                defer stream.deinit();
                var frames = swoop.tcp.framing.Delimited(.{
                    .delimiter = "\r\n",
                    .max_frame = 16,
                }).init(stream.reader());
                partial: {
                    _ = frames.next() catch |err| {
                        try std.testing.expectEqual(error.PartialFrame, err);
                        try std.testing.expectEqual(error.TcpProtocolFailed, stream.normalizeReadError(err));
                        break :partial;
                    };
                    return error.ExpectedPartialFrame;
                }
            }
            {
                var stream = try connectStream(vu, self.port);
                defer stream.deinit();
                var frames = swoop.tcp.framing.Delimited(.{
                    .delimiter = "\r\n",
                    .max_frame = 8,
                }).init(stream.reader());
                oversized: {
                    _ = frames.next() catch |err| {
                        try std.testing.expectEqual(error.FrameTooLarge, err);
                        try std.testing.expectEqual(error.TcpResourceLimit, stream.normalizeReadError(err));
                        break :oversized;
                    };
                    return error.ExpectedFrameTooLarge;
                }
            }
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{&listener});

    var scenario: Scenario = .{ .port = port };
    var report = try test_server.runOnce(&scenario, rt.io(), 30);
    defer report.deinit();
    try group.wait();

    try std.testing.expectEqual(@as(u64, 0), report.failed);
    try std.testing.expectEqual(@as(u64, 0), report.canceled);
    try std.testing.expectEqual(@as(u64, 38), report.tcp.bytes_received);
    try std.testing.expectEqual(@as(u64, 4), report.tcp.connections_opened);
    try std.testing.expectEqual(@as(u64, 4), report.tcp.connections_closed);
}

test "TCP send half-close preserves the response side" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var listener = try (try zio.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(.{});
    defer listener.close();
    const port = listener.socket.address.ip.getPort();

    const Fns = struct {
        fn serve(l: *zio.net.Server) !void {
            var socket = try l.accept(.{});
            defer socket.close();
            var request: [16]u8 = undefined;
            var length: usize = 0;
            while (true) {
                const count = try socket.read(request[length..], .fromSeconds(1));
                if (count == 0) break;
                length += count;
            }
            try std.testing.expectEqualStrings("request", request[0..length]);
            try socket.writeAll("final", .fromSeconds(1));
        }
    };

    const Scenario = struct {
        port: u16,

        pub fn run(self: *@This(), vu: *swoop.Vu) !void {
            var stream = try vu.connectTcp(.{
                .host = "127.0.0.1",
                .port = self.port,
                .timeouts = .{ .read = .fromSeconds(1), .write = .fromSeconds(1) },
            });
            defer stream.deinit();
            try stream.writeAll("request");
            try stream.flush();
            try stream.shutdownWrite();
            var response: [5]u8 = undefined;
            _ = try stream.readAtLeast(&response, response.len);
            try std.testing.expectEqualStrings("final", &response);
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{&listener});

    var scenario: Scenario = .{ .port = port };
    var report = try test_server.runOnce(&scenario, rt.io(), 30);
    defer report.deinit();
    try group.wait();

    try std.testing.expectEqual(@as(u64, 0), report.failed);
    try std.testing.expectEqual(@as(u64, 0), report.canceled);
    try std.testing.expectEqual(@as(u64, 7), report.tcp.bytes_sent);
    try std.testing.expectEqual(@as(u64, 5), report.tcp.bytes_received);
}

test "TCP peer disconnect and read timeout retain distinct causes" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var listener = try (try zio.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(.{});
    defer listener.close();
    const port = listener.socket.address.ip.getPort();

    const Fns = struct {
        fn serve(l: *zio.net.Server) !void {
            var closed = try l.accept(.{});
            closed.close();
            var silent = try l.accept(.{});
            defer silent.close();
            try zio.sleep(.fromMilliseconds(100));
        }
    };

    const Scenario = struct {
        port: u16,

        fn readOne(_: *swoop.Vu, stream: *swoop.tcp.Stream) !void {
            var byte: [1]u8 = undefined;
            _ = try stream.read(&byte);
        }

        pub fn run(self: *@This(), vu: *swoop.Vu) !void {
            var closed = try vu.connectTcp(.{
                .host = "127.0.0.1",
                .port = self.port,
                .timeouts = .{ .read = .fromSeconds(1) },
            });
            defer closed.deinit();
            try std.testing.expectError(
                error.TcpRemoteClosed,
                vu.transaction("tcp.remote", readOne, .{&closed}),
            );
            try std.testing.expect(closed.raw == null);
            try std.testing.expectError(error.TcpRemoteClosed, closed.shutdownWrite());
            try std.testing.expectError(error.TcpRemoteClosed, closed.shutdownRead());

            var silent = try vu.connectTcp(.{
                .host = "127.0.0.1",
                .port = self.port,
                .timeouts = .{ .read = .fromMilliseconds(10) },
            });
            defer silent.deinit();
            try std.testing.expectError(
                error.TcpTimeout,
                vu.transaction("tcp.timeout", readOne, .{&silent}),
            );
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{&listener});

    var scenario: Scenario = .{ .port = port };
    var report = try test_server.runOnce(&scenario, rt.io(), 150);
    defer report.deinit();
    try group.wait();

    try std.testing.expectEqual(swoop.ErrorCode.remote_closed, report.errorSamples()[0].code);
    try std.testing.expectEqual(swoop.ErrorCode.timeout, report.errorSamples()[1].code);
    try std.testing.expectEqual(@as(u64, 2), report.tcp.connections_opened);
    try std.testing.expectEqual(@as(u64, 2), report.tcp.connections_closed);
}

test "TCP write backpressure times out with fixed bounded storage" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var listener = try (try zio.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(.{});
    defer listener.close();
    const port = listener.socket.address.ip.getPort();

    const Fns = struct {
        fn serve(l: *zio.net.Server) !void {
            var socket = try l.accept(.{});
            defer socket.close();
            try socket.socket.setReceiveBufferSize(16 * 1024);
            try zio.sleep(.fromMilliseconds(300));
        }
    };

    const Scenario = struct {
        port: u16,

        pub fn run(self: *@This(), vu: *swoop.Vu) !void {
            var stream = try vu.connectTcp(.{
                .host = "127.0.0.1",
                .port = self.port,
                .timeouts = .{ .write = .fromMilliseconds(10) },
                .write_buffer_size = 16 * 1024,
            });
            defer stream.deinit();
            try stream.raw.?.socket.setSendBufferSize(16 * 1024);

            var block: [64 * 1024]u8 = @splat('x');
            const started = zio.Timestamp.now(.monotonic).toNanoseconds();
            var attempted: usize = 0;
            while (attempted < 64 * 1024 * 1024) : (attempted += block.len) {
                stream.writeAll(&block) catch |err| {
                    try std.testing.expectEqual(error.TcpTimeout, err);
                    const elapsed = zio.Timestamp.now(.monotonic).toNanoseconds() -| started;
                    try std.testing.expect(elapsed < std.time.ns_per_s);
                    return;
                };
                stream.flush() catch |err| {
                    try std.testing.expectEqual(error.TcpTimeout, err);
                    const elapsed = zio.Timestamp.now(.monotonic).toNanoseconds() -| started;
                    try std.testing.expect(elapsed < std.time.ns_per_s);
                    return;
                };
            }
            return error.ExpectedWriteTimeout;
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{&listener});

    var scenario: Scenario = .{ .port = port };
    var report = try test_server.runOnce(&scenario, rt.io(), 250);
    defer report.deinit();
    try group.wait();

    try std.testing.expectEqual(@as(u64, 0), report.failed);
    try std.testing.expectEqual(@as(u64, 0), report.canceled);
    try std.testing.expectEqual(@as(u64, 0), report.tcp.active_connections);
}

test "TCP Stream.delimitedReader automatically classifies frame and timeout errors" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var listener = try (try zio.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(.{});
    defer listener.close();
    const port = listener.socket.address.ip.getPort();

    const Fns = struct {
        fn serve(l: *zio.net.Server) !void {
            var oversized = try l.accept(.{});
            try oversized.writeAll("123456789\r\n", .fromSeconds(1));
            oversized.close();

            var silent = try l.accept(.{});
            defer silent.close();
            try zio.sleep(.fromMilliseconds(100));
        }
    };

    const Scenario = struct {
        port: u16,

        fn readFrame(self: *const @This(), vu: *swoop.Vu, timeout_ms: u64) !void {
            var stream = try vu.connectTcp(.{
                .host = "127.0.0.1",
                .port = self.port,
                .timeouts = .{ .read = .fromMilliseconds(timeout_ms) },
            });
            defer stream.deinit();
            var frames = stream.delimitedReader(.{ .delimiter = "\r\n", .max_frame = 4 });
            _ = try frames.next();
        }

        pub fn run(self: *const @This(), vu: *swoop.Vu) !void {
            try std.testing.expectError(
                error.TcpResourceLimit,
                vu.transaction("frame.limit", readFrame, .{ self, @as(u64, 1000) }),
            );
            try std.testing.expectError(
                error.TcpTimeout,
                vu.transaction("frame.timeout", readFrame, .{ self, @as(u64, 10) }),
            );
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{&listener});

    const scenario: Scenario = .{ .port = port };
    var report = try test_server.runOnce(&scenario, rt.io(), 150);
    defer report.deinit();
    try group.wait();

    const samples = report.errorSamples();
    try std.testing.expectEqual(@as(usize, 2), samples.len);
    try std.testing.expectEqual(swoop.ErrorCode.resource_limit, samples[0].code);
    try std.testing.expectEqual(swoop.ErrorCode.timeout, samples[1].code);
}
