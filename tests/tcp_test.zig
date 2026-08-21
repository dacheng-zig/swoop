const std = @import("std");
const swoop = @import("swoop");
const talon = @import("talon");
const zio = @import("zio");

test "TCP connect options reject invalid endpoints and unbounded buffers" {
    try (swoop.tcp.ConnectOptions{ .host = "localhost", .port = 1 }).validate();
    try (swoop.tcp.ConnectOptions{ .host = "127.0.0.1", .port = 1 }).validate();
    try (swoop.tcp.ConnectOptions{ .host = "::1", .port = 1 }).validate();
    try (swoop.tcp.ConnectOptions{
        .host = "cache.example.test",
        .port = 6379,
    }).validate();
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
        .write_buffer_size = swoop.limits.max_tcp_buffer_bytes + 1,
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

        fn exercise(io: std.Io, p: u16) !void {
            var environment = try swoop.http.Environment.initSystem(std.testing.allocator, io);
            defer environment.deinit();
            var protocol_state: swoop.metrics.ProtocolState = .{};
            var shard: swoop.metrics.Shard = .{};
            var vu = swoop.Vu.init(&environment, &protocol_state, 0, &shard);
            defer vu.deinit();

            var stream = try swoop.tcp.connect(&vu, .{
                .host = "127.0.0.1",
                .port = p,
                .read_timeout = .fromSeconds(1),
                .write_timeout = .fromSeconds(1),
            });
            try stream.writeAll("hello");
            try stream.flush();
            var response: [5]u8 = undefined;
            _ = try stream.readAtLeast(&response, response.len);
            try std.testing.expectEqualStrings("world", &response);

            stream.deinit();
            stream.deinit();
            try std.testing.expectEqual(@as(u64, 1), shard.tcp.connections_opened);
            try std.testing.expectEqual(@as(u64, 1), shard.tcp.connections_closed);
            try std.testing.expectEqual(@as(u64, 5), shard.tcp.bytes_sent);
            try std.testing.expectEqual(@as(u64, 5), shard.tcp.bytes_received);
            try std.testing.expectEqual(@as(u64, 0), protocol_state.tcp_active.load(.acquire));
            try std.testing.expectEqual(@as(u64, 1), protocol_state.tcp_peak.load(.acquire));
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{&listener});
    try group.spawn(Fns.exercise, .{ rt.io(), port });
    try group.wait();
    try std.testing.expect(!group.hasFailed());
}

test "TCP stable errors map to transaction taxonomy" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();
    var environment = try swoop.http.Environment.initSystem(std.testing.allocator, rt.io());
    defer environment.deinit();
    var protocol_state: swoop.metrics.ProtocolState = .{};
    var shard: swoop.metrics.Shard = .{};
    var vu = swoop.Vu.init(&environment, &protocol_state, 0, &shard);
    defer vu.deinit();

    const Cases = struct {
        fn dns(_: *swoop.Vu) !void {
            return error.TcpDnsFailed;
        }
        fn connect(_: *swoop.Vu) !void {
            return error.TcpConnectFailed;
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
    };

    try std.testing.expectError(error.TcpDnsFailed, vu.transaction("tcp.dns", Cases.dns, .{}));
    try std.testing.expectError(error.TcpConnectFailed, vu.transaction("tcp.connect", Cases.connect, .{}));
    try std.testing.expectError(error.TcpTimeout, vu.transaction("tcp.timeout", Cases.timeout, .{}));
    try std.testing.expectError(error.TcpRemoteClosed, vu.transaction("tcp.remote", Cases.remote, .{}));
    try std.testing.expectError(error.TcpProtocolFailed, vu.transaction("tcp.protocol", Cases.protocol, .{}));
    try std.testing.expectError(error.TcpResourceLimit, vu.transaction("tcp.resource", Cases.resource, .{}));

    const expected = [_]swoop.metrics.ErrorCode{
        .dns,
        .connect,
        .timeout,
        .remote_closed,
        .protocol,
        .resource_limit,
    };
    for (expected, shard.error_samples[0..expected.len]) |code, sample| {
        try std.testing.expectEqual(code, sample.code);
    }
}

test "TCP metered reader supports Talon framing and normalizes frame errors" {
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

        fn connectStream(vu: *swoop.Vu, p: u16) !swoop.tcp.Stream {
            return swoop.tcp.connect(vu, .{
                .host = "127.0.0.1",
                .port = p,
                .read_timeout = .fromSeconds(1),
            });
        }

        fn exercise(io: std.Io, p: u16) !void {
            var environment = try swoop.http.Environment.initSystem(std.testing.allocator, io);
            defer environment.deinit();
            var protocol_state: swoop.metrics.ProtocolState = .{};
            var shard: swoop.metrics.Shard = .{};
            var vu = swoop.Vu.init(&environment, &protocol_state, 0, &shard);
            defer vu.deinit();

            {
                var stream = try connectStream(&vu, p);
                defer stream.deinit();
                var frames = talon.core.framing.Delimited(.{
                    .delimiter = "\r\n",
                    .max_frame = 16,
                }).init(stream.reader());
                try std.testing.expectEqualStrings("alpha", (try frames.next()).?);
                try std.testing.expectEqualStrings("beta", (try frames.next()).?);
                try std.testing.expectEqual(@as(?[]const u8, null), try frames.next());
            }
            {
                var stream = try connectStream(&vu, p);
                defer stream.deinit();
                var frames = talon.core.framing.LengthPrefixed(.{
                    .length_type = u16,
                    .endian = .big,
                    .max_frame = 8,
                }).init(stream.reader());
                try std.testing.expectEqualStrings("cat", (try frames.next()).?);
                try std.testing.expectEqualStrings("ok", (try frames.next()).?);
                try std.testing.expectEqual(@as(?[]const u8, null), try frames.next());
            }
            {
                var stream = try connectStream(&vu, p);
                defer stream.deinit();
                var frames = talon.core.framing.Delimited(.{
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
                var stream = try connectStream(&vu, p);
                defer stream.deinit();
                var frames = talon.core.framing.Delimited(.{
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

            try std.testing.expectEqual(@as(u64, 38), shard.tcp.bytes_received);
            try std.testing.expectEqual(@as(u64, 4), shard.tcp.connections_opened);
            try std.testing.expectEqual(@as(u64, 4), shard.tcp.connections_closed);
            try std.testing.expectEqual(@as(u64, 0), protocol_state.tcp_active.load(.acquire));
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{&listener});
    try group.spawn(Fns.exercise, .{ rt.io(), port });
    try group.wait();
    try std.testing.expect(!group.hasFailed());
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

        fn exercise(io: std.Io, p: u16) !void {
            var environment = try swoop.http.Environment.initSystem(std.testing.allocator, io);
            defer environment.deinit();
            var protocol_state: swoop.metrics.ProtocolState = .{};
            var shard: swoop.metrics.Shard = .{};
            var vu = swoop.Vu.init(&environment, &protocol_state, 0, &shard);
            defer vu.deinit();

            var stream = try swoop.tcp.connect(&vu, .{
                .host = "127.0.0.1",
                .port = p,
                .read_timeout = .fromSeconds(1),
                .write_timeout = .fromSeconds(1),
            });
            defer stream.deinit();
            try stream.writeAll("request");
            try stream.flush();
            try stream.shutdownWrite();
            var response: [5]u8 = undefined;
            _ = try stream.readAtLeast(&response, response.len);
            try std.testing.expectEqualStrings("final", &response);
            try std.testing.expectEqual(@as(u64, 7), shard.tcp.bytes_sent);
            try std.testing.expectEqual(@as(u64, 5), shard.tcp.bytes_received);
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{&listener});
    try group.spawn(Fns.exercise, .{ rt.io(), port });
    try group.wait();
    try std.testing.expect(!group.hasFailed());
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

        fn readOne(_: *swoop.Vu, stream: *swoop.tcp.Stream) !void {
            var byte: [1]u8 = undefined;
            _ = try stream.read(&byte);
        }

        fn exercise(io: std.Io, p: u16) !void {
            var environment = try swoop.http.Environment.initSystem(std.testing.allocator, io);
            defer environment.deinit();
            var protocol_state: swoop.metrics.ProtocolState = .{};
            var shard: swoop.metrics.Shard = .{};
            var vu = swoop.Vu.init(&environment, &protocol_state, 0, &shard);
            defer vu.deinit();

            var closed = try swoop.tcp.connect(&vu, .{
                .host = "127.0.0.1",
                .port = p,
                .read_timeout = .fromSeconds(1),
            });
            defer closed.deinit();
            try std.testing.expectError(
                error.TcpRemoteClosed,
                vu.transaction("tcp.remote", readOne, .{&closed}),
            );

            var silent = try swoop.tcp.connect(&vu, .{
                .host = "127.0.0.1",
                .port = p,
                .read_timeout = .fromMilliseconds(10),
            });
            defer silent.deinit();
            try std.testing.expectError(
                error.TcpTimeout,
                vu.transaction("tcp.timeout", readOne, .{&silent}),
            );

            try std.testing.expectEqual(swoop.metrics.ErrorCode.remote_closed, shard.error_samples[0].code);
            try std.testing.expectEqual(swoop.metrics.ErrorCode.timeout, shard.error_samples[1].code);
            silent.deinit();
            try std.testing.expectEqual(@as(u64, 2), shard.tcp.connections_opened);
            try std.testing.expectEqual(@as(u64, 2), shard.tcp.connections_closed);
            try std.testing.expectEqual(@as(u64, 0), protocol_state.tcp_active.load(.acquire));
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{&listener});
    try group.spawn(Fns.exercise, .{ rt.io(), port });
    try group.wait();
    try std.testing.expect(!group.hasFailed());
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

        fn exercise(io: std.Io, p: u16) !void {
            var environment = try swoop.http.Environment.initSystem(std.testing.allocator, io);
            defer environment.deinit();
            var protocol_state: swoop.metrics.ProtocolState = .{};
            var shard: swoop.metrics.Shard = .{};
            var vu = swoop.Vu.init(&environment, &protocol_state, 0, &shard);
            defer vu.deinit();

            var stream = try swoop.tcp.connect(&vu, .{
                .host = "127.0.0.1",
                .port = p,
                .write_timeout = .fromMilliseconds(10),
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
                    stream.deinit();
                    try std.testing.expectEqual(@as(u64, 0), protocol_state.tcp_active.load(.acquire));
                    return;
                };
                stream.flush() catch |err| {
                    try std.testing.expectEqual(error.TcpTimeout, err);
                    const elapsed = zio.Timestamp.now(.monotonic).toNanoseconds() -| started;
                    try std.testing.expect(elapsed < std.time.ns_per_s);
                    stream.deinit();
                    try std.testing.expectEqual(@as(u64, 0), protocol_state.tcp_active.load(.acquire));
                    return;
                };
            }
            return error.ExpectedWriteTimeout;
        }
    };

    var group: zio.Group = .init;
    defer group.cancel();
    try group.spawn(Fns.serve, .{&listener});
    try group.spawn(Fns.exercise, .{ rt.io(), port });
    try group.wait();
    try std.testing.expect(!group.hasFailed());
}
