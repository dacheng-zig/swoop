//! Metered raw TCP stream with single-allocation bounded buffers, numeric-IP
//! fast-path dialing, standard `std.Io.Reader`/`Writer` access, and zero-copy
//! framing with closed error classification boundaries.

const std = @import("std");
const zio = @import("zio");
const limits = @import("limits.zig");
const target_mod = @import("target.zig");
const telemetry = @import("telemetry.zig");
const transport = @import("transport.zig");

pub const Target = target_mod.Tcp;
pub const Timeouts = transport.Timeouts;
pub const max_buffer_bytes = limits.max_tcp_buffer_bytes;

pub const Error = error{
    Canceled,
    TcpInvalidEndpoint,
    TcpDnsFailed,
    TcpConnectFailed,
    TcpTimeout,
    TcpRemoteClosed,
    TcpProtocolFailed,
    TcpResourceLimit,
};

pub fn classifyError(err: anyerror) ?telemetry.ErrorCode {
    return switch (err) {
        error.TcpTimeout => .timeout,
        error.TcpDnsFailed => .dns,
        error.TcpConnectFailed => .connect,
        error.TcpRemoteClosed => .remote_closed,
        error.TcpResourceLimit => .resource_limit,
        error.TcpProtocolFailed => .protocol,
        else => null,
    };
}

pub const ConnectOptions = struct {
    host: []const u8,
    port: u16,
    timeouts: Timeouts = .{},
    read_buffer_size: usize = 64 * 1024,
    write_buffer_size: usize = 4 * 1024,

    pub fn fromUrl(url: []const u8) target_mod.ParseError!ConnectOptions {
        const parsed = try Target.parse(url);
        return .{ .host = parsed.host, .port = parsed.port };
    }

    pub fn validate(self: ConnectOptions) Error!void {
        if (!target_mod.isValidHost(self.host) or self.port == 0) return error.TcpInvalidEndpoint;
        if (self.read_buffer_size == 0 or
            self.write_buffer_size == 0 or
            self.read_buffer_size > limits.max_tcp_buffer_bytes or
            self.write_buffer_size > limits.max_tcp_buffer_bytes)
        {
            return error.TcpResourceLimit;
        }
    }
};

/// Zero-copy framing helpers over any buffered `*std.Io.Reader`.
pub const framing = struct {
    pub const FrameError = error{
        FrameTooLarge,
        PartialFrame,
        InvalidFrame,
        ReadFailed,
    };

    pub const DelimitedOptions = struct {
        delimiter: []const u8,
        max_frame: usize,
    };

    pub fn Delimited(comptime options: DelimitedOptions) type {
        if (options.delimiter.len == 0) @compileError("framing.Delimited requires a non-empty delimiter");
        return struct {
            reader: *std.Io.Reader,

            const Self = @This();

            pub fn init(reader: *std.Io.Reader) Self {
                return .{ .reader = reader };
            }

            pub fn next(self: *Self) FrameError!?[]const u8 {
                const r = self.reader;
                while (true) {
                    const buf = r.buffered();
                    if (std.mem.indexOf(u8, buf, options.delimiter)) |pos| {
                        if (pos > options.max_frame) return error.FrameTooLarge;
                        const frame = buf[0..pos];
                        r.toss(pos + options.delimiter.len);
                        return frame;
                    }
                    if (buf.len >= options.max_frame + options.delimiter.len or buf.len == r.buffer.len) {
                        return error.FrameTooLarge;
                    }
                    r.fillMore() catch |err| switch (err) {
                        error.EndOfStream => {
                            const rem = r.buffered();
                            if (rem.len == 0) return null;
                            if (rem.len > options.max_frame and
                                !std.mem.startsWith(u8, options.delimiter, rem[options.max_frame..]))
                            {
                                return error.FrameTooLarge;
                            }
                            return error.PartialFrame;
                        },
                        error.ReadFailed => return error.ReadFailed,
                    };
                }
            }
        };
    }

    pub const LengthPrefixedOptions = struct {
        length_type: type = u32,
        endian: std.lang.Endian = .big,
        max_frame: usize,
        includes_header: bool = false,
    };

    pub fn LengthPrefixed(comptime options: LengthPrefixedOptions) type {
        const len_size = @sizeOf(options.length_type);
        return struct {
            reader: *std.Io.Reader,

            const Self = @This();

            pub fn init(reader: *std.Io.Reader) Self {
                return .{ .reader = reader };
            }

            pub fn next(self: *Self) FrameError!?[]const u8 {
                const r = self.reader;
                const header = r.peek(len_size) catch |err| switch (err) {
                    error.EndOfStream => return if (r.bufferedLen() == 0) null else error.PartialFrame,
                    error.ReadFailed => return error.ReadFailed,
                };
                var raw_len = std.mem.readInt(options.length_type, header[0..len_size], options.endian);
                if (options.includes_header) {
                    if (raw_len < len_size) return error.InvalidFrame;
                    raw_len -= len_size;
                }
                const payload_len = std.math.cast(usize, raw_len) orelse return error.FrameTooLarge;
                if (payload_len > options.max_frame or payload_len > r.buffer.len -| len_size) {
                    return error.FrameTooLarge;
                }
                const frame = r.take(len_size + payload_len) catch |err| switch (err) {
                    error.EndOfStream => return error.PartialFrame,
                    error.ReadFailed => return error.ReadFailed,
                };
                return frame[len_size..];
            }
        };
    }
};

pub fn StreamFramer(comptime Inner: type) type {
    return struct {
        stream: *Stream,
        inner: Inner,

        const Self = @This();

        pub fn next(self: *Self) Error!?[]const u8 {
            if (self.stream.raw == null) return error.TcpRemoteClosed;
            self.stream.meter.clearReadError();
            return self.inner.next() catch |err| return self.stream.normalizeReadError(err);
        }
    };
}

pub const Stream = struct {
    raw: ?zio.net.Stream,
    allocator: std.mem.Allocator,
    buffer_storage: ?[]u8,
    meter: transport.SocketMeter,
    shard: *telemetry.Shard,
    state: *telemetry.ProtocolState,

    pub fn connect(
        allocator: std.mem.Allocator,
        shard: *telemetry.Shard,
        state: *telemetry.ProtocolState,
        options: ConnectOptions,
    ) Error!Stream {
        shard.clearErrorCause();
        try options.validate();
        const raw = transport.dialTcp(options.host, options.port, options.timeouts.connect) catch |err| {
            const mapped = mapConnectError(err);
            if (mapped != error.Canceled) shard.noteErrorCause(mapped, err);
            return mapped;
        };
        errdefer raw.close();

        const total_buf = options.read_buffer_size + options.write_buffer_size;
        const buffer_storage = allocator.alloc(u8, total_buf) catch
            return error.TcpResourceLimit;
        errdefer allocator.free(buffer_storage);
        const read_buf = buffer_storage[0..options.read_buffer_size];
        const write_buf = buffer_storage[options.read_buffer_size..];

        shard.tcp.connections_opened += 1;
        state.tcpOpened();
        return .{
            .raw = raw,
            .allocator = allocator,
            .buffer_storage = buffer_storage,
            .meter = .initTcp(raw, read_buf, write_buf, shard, options.timeouts),
            .shard = shard,
            .state = state,
        };
    }

    pub fn reader(self: *Stream) *std.Io.Reader {
        return &self.meter.reader;
    }

    pub fn writer(self: *Stream) *std.Io.Writer {
        return &self.meter.writer;
    }

    /// Returns a delimited framer whose errors are automatically normalized to
    /// `tcp.Error` and classified into telemetry without manual boilerplate.
    pub fn delimitedReader(
        self: *Stream,
        comptime options: framing.DelimitedOptions,
    ) StreamFramer(framing.Delimited(options)) {
        return .{
            .stream = self,
            .inner = .init(self.reader()),
        };
    }

    /// Returns a length-prefixed framer whose errors are automatically
    /// normalized to `tcp.Error` and classified into telemetry.
    pub fn lengthPrefixedReader(
        self: *Stream,
        comptime options: framing.LengthPrefixedOptions,
    ) StreamFramer(framing.LengthPrefixed(options)) {
        return .{
            .stream = self,
            .inner = .init(self.reader()),
        };
    }

    pub fn read(self: *Stream, dest: []u8) Error!usize {
        if (self.raw == null) return error.TcpRemoteClosed;
        if (dest.len == 0) return 0;
        self.meter.clearReadError();
        while (true) {
            var slices = [_][]u8{dest};
            const n = self.meter.reader.readVec(&slices) catch |err| switch (err) {
                error.EndOfStream => {
                    self.retire();
                    return error.TcpRemoteClosed;
                },
                error.ReadFailed => return self.normalizeReadFailure(),
            };
            if (n != 0) return n;
        }
    }

    pub fn readAtLeast(self: *Stream, dest: []u8, minimum: usize) Error!usize {
        if (minimum > dest.len) return error.TcpResourceLimit;
        var total: usize = 0;
        while (total < minimum) total += try self.read(dest[total..]);
        return total;
    }

    pub fn writeAll(self: *Stream, data: []const u8) Error!void {
        if (self.raw == null) return error.TcpRemoteClosed;
        self.meter.clearWriteError();
        self.meter.writer.writeAll(data) catch return self.normalizeWriteFailure();
    }

    pub fn flush(self: *Stream) Error!void {
        if (self.raw == null) return error.TcpRemoteClosed;
        self.meter.clearWriteError();
        self.meter.writer.flush() catch return self.normalizeWriteFailure();
    }

    pub fn setReadTimeout(self: *Stream, timeout: zio.Timeout) void {
        self.meter.raw_reader.setTimeout(timeout);
    }

    pub fn setWriteTimeout(self: *Stream, timeout: zio.Timeout) void {
        self.meter.raw_writer.setTimeout(timeout);
    }

    pub fn shutdownWrite(self: *Stream) Error!void {
        const raw = self.raw orelse return error.TcpRemoteClosed;
        raw.shutdown(.send) catch |err| {
            const mapped = mapShutdownError(err);
            if (mapped != error.Canceled) self.shard.noteErrorCause(mapped, err);
            return mapped;
        };
    }

    pub fn shutdownRead(self: *Stream) Error!void {
        const raw = self.raw orelse return error.TcpRemoteClosed;
        raw.shutdown(.receive) catch |err| {
            const mapped = mapShutdownError(err);
            if (mapped != error.Canceled) self.shard.noteErrorCause(mapped, err);
            return mapped;
        };
    }

    pub fn close(self: *Stream) void {
        self.retire();
        if (self.buffer_storage) |storage| {
            self.allocator.free(storage);
            self.buffer_storage = null;
        }
    }

    pub fn deinit(self: *Stream) void {
        self.close();
    }

    pub fn normalizeReadError(self: *Stream, err: anyerror) Error {
        return switch (err) {
            error.FrameTooLarge => error.TcpResourceLimit,
            error.PartialFrame,
            error.InvalidFrame,
            => error.TcpProtocolFailed,
            error.ReadFailed => self.normalizeReadFailure(),
            error.EndOfStream => {
                self.retire();
                return error.TcpRemoteClosed;
            },
            else => error.TcpProtocolFailed,
        };
    }

    pub fn normalizeWriteError(self: *Stream, err: anyerror) Error {
        return switch (err) {
            error.WriteFailed => self.normalizeWriteFailure(),
            else => error.TcpProtocolFailed,
        };
    }

    fn retire(self: *Stream) void {
        const raw = self.raw orelse return;
        self.raw = null;
        raw.close();
        self.shard.tcp.connections_closed += 1;
        self.state.tcpClosed();
    }

    fn normalizeReadFailure(self: *Stream) Error {
        const classified = self.meter.classifyReadError(error.ReadFailed);
        return self.mapIoFailure(classified);
    }

    fn normalizeWriteFailure(self: *Stream) Error {
        const classified = self.meter.classifyWriteError(error.WriteFailed);
        return self.mapIoFailure(classified);
    }

    fn mapIoFailure(self: *Stream, classified: transport.ClassifiedError) Error {
        return switch (classified.kind) {
            .canceled => error.Canceled,
            .timeout => {
                self.shard.noteErrorCause(error.TcpTimeout, classified.cause);
                return error.TcpTimeout;
            },
            else => {
                if (classified.cause == error.ReadFailed or classified.cause == error.WriteFailed) {
                    return error.TcpProtocolFailed;
                }
                self.shard.noteErrorCause(error.TcpRemoteClosed, classified.cause);
                self.retire();
                return error.TcpRemoteClosed;
            },
        };
    }
};

fn mapConnectError(err: anyerror) Error {
    return switch (err) {
        error.InvalidHostName, error.NameTooLong => error.TcpInvalidEndpoint,
        else => switch (transport.classifyError(err)) {
            .canceled => error.Canceled,
            .timeout => error.TcpTimeout,
            .dns => error.TcpDnsFailed,
            .resource_limit => error.TcpResourceLimit,
            else => error.TcpConnectFailed,
        },
    };
}

fn mapShutdownError(err: anyerror) Error {
    return switch (transport.classifyError(err)) {
        .canceled => error.Canceled,
        .timeout => error.TcpTimeout,
        else => error.TcpRemoteClosed,
    };
}

test "fuzz TCP Delimited and LengthPrefixed framing enforce frame bounds and terminate" {
    const Fuzz = struct {
        fn check(_: void, smith: *std.testing.Smith) !void {
            var buf: [256]u8 = undefined;
            const len = smith.slice(&buf);
            const input = buf[0..len];

            {
                var r: std.Io.Reader = .fixed(input);
                var frames = framing.Delimited(.{ .delimiter = "\r\n", .max_frame = 32 }).init(&r);
                var count: usize = 0;
                while (frames.next() catch null) |frame| {
                    try std.testing.expect(frame.len <= 32);
                    count += 1;
                    try std.testing.expect(count <= input.len + 1);
                }
            }
            {
                var r: std.Io.Reader = .fixed(input);
                var frames = framing.LengthPrefixed(.{
                    .length_type = u16,
                    .endian = .big,
                    .max_frame = 32,
                }).init(&r);
                var count: usize = 0;
                while (frames.next() catch null) |frame| {
                    try std.testing.expect(frame.len <= 32);
                    count += 1;
                    try std.testing.expect(count <= input.len + 1);
                }
            }
        }
    };
    try std.testing.fuzz({}, Fuzz.check, .{
        .corpus = &.{
            "alpha\r\nbeta\r\n",
            &.{ 0, 3, 'c', 'a', 't', 0, 2, 'o', 'k' },
            "partial-without-crlf",
            &.{ 0xFF, 0xFF, 1, 2 },
            "",
        },
    });
}
