const std = @import("std");
const zio = @import("zio");
const limits = @import("limits.zig");
const metrics = @import("metrics.zig");
const Vu = @import("vu.zig").Vu;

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

pub const Target = struct {
    pub const ParseError = error{ InvalidUrl, UnsupportedScheme };

    host: []const u8,
    port: u16,

    /// Returned slices borrow `url`.
    pub fn parse(url: []const u8) ParseError!Target {
        const prefix = "tcp://";
        if (!std.mem.startsWith(u8, url, prefix)) {
            if (std.mem.indexOf(u8, url, "://") != null) return error.UnsupportedScheme;
            return error.InvalidUrl;
        }

        const authority = url[prefix.len..];
        if (authority.len == 0 or std.mem.indexOfAny(u8, authority, "/?#@") != null) {
            return error.InvalidUrl;
        }

        var host: []const u8 = undefined;
        var port_text: []const u8 = undefined;
        if (authority[0] == '[') {
            const closing_bracket = std.mem.indexOfScalar(u8, authority, ']') orelse return error.InvalidUrl;
            if (closing_bracket == 1 or closing_bracket + 2 >= authority.len or authority[closing_bracket + 1] != ':') {
                return error.InvalidUrl;
            }
            host = authority[1..closing_bracket];
            port_text = authority[closing_bracket + 2 ..];
        } else {
            const colon = std.mem.lastIndexOfScalar(u8, authority, ':') orelse return error.InvalidUrl;
            if (colon == 0 or colon + 1 == authority.len or std.mem.indexOfScalar(u8, authority[0..colon], ':') != null) {
                return error.InvalidUrl;
            }
            host = authority[0..colon];
            port_text = authority[colon + 1 ..];
        }

        const port = std.fmt.parseInt(u16, port_text, 10) catch return error.InvalidUrl;
        if (port == 0) return error.InvalidUrl;
        return .{ .host = host, .port = port };
    }
};

pub const ConnectOptions = struct {
    host: []const u8,
    port: u16,
    connect_timeout: zio.Timeout = .fromSeconds(10),
    read_timeout: zio.Timeout = .fromSeconds(30),
    write_timeout: zio.Timeout = .fromSeconds(30),
    read_buffer_size: usize = 64 * 1024,
    write_buffer_size: usize = 4 * 1024,

    pub fn validate(self: ConnectOptions) Error!void {
        if (self.host.len == 0 or self.port == 0) return error.TcpInvalidEndpoint;
        if (self.read_buffer_size == 0 or
            self.write_buffer_size == 0 or
            self.read_buffer_size > limits.max_tcp_buffer_bytes or
            self.write_buffer_size > limits.max_tcp_buffer_bytes)
        {
            return error.TcpResourceLimit;
        }
    }
};

const MeteredReader = struct {
    inner: zio.net.Stream.Reader,
    interface: std.Io.Reader,
    shard: *metrics.Shard,

    fn init(raw: zio.net.Stream, buffer: []u8, shard: *metrics.Shard, timeout: zio.Timeout) MeteredReader {
        var inner = raw.reader(&.{});
        inner.setTimeout(timeout);
        return .{
            .inner = inner,
            .interface = .{
                .vtable = &.{ .stream = streamImpl },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
            .shard = shard,
        };
    }

    fn streamImpl(io_r: *std.Io.Reader, io_w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *MeteredReader = @alignCast(@fieldParentPtr("interface", io_r));
        const transferred = try self.inner.interface.stream(io_w, limit);
        self.shard.tcp.bytes_received += transferred;
        return transferred;
    }
};

const MeteredWriter = struct {
    inner: zio.net.Stream.Writer,
    interface: std.Io.Writer,
    shard: *metrics.Shard,

    fn init(raw: zio.net.Stream, buffer: []u8, shard: *metrics.Shard, timeout: zio.Timeout) MeteredWriter {
        var inner = raw.writer(&.{});
        inner.setTimeout(timeout);
        return .{
            .inner = inner,
            .interface = .{
                .vtable = &.{ .drain = drainImpl },
                .buffer = buffer,
            },
            .shard = shard,
        };
    }

    fn drainImpl(io_w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *MeteredWriter = @alignCast(@fieldParentPtr("interface", io_w));
        const header_len = io_w.buffered().len;
        const transferred = self.inner.interface.writeSplatHeader(
            io_w.buffered(),
            data,
            splat,
        ) catch return error.WriteFailed;
        const header_consumed = @min(header_len, transferred);
        _ = io_w.consume(header_consumed);
        self.shard.tcp.bytes_sent += transferred;
        return transferred - header_consumed;
    }
};

pub const Stream = struct {
    raw: ?zio.net.Stream,
    allocator: std.mem.Allocator,
    read_storage: ?[]u8,
    write_storage: ?[]u8,
    metered_reader: MeteredReader,
    metered_writer: MeteredWriter,
    shard: *metrics.Shard,
    state: *metrics.ProtocolState,
    online: bool,

    pub fn reader(self: *Stream) *std.Io.Reader {
        return &self.metered_reader.interface;
    }

    pub fn writer(self: *Stream) *std.Io.Writer {
        return &self.metered_writer.interface;
    }

    pub fn read(self: *Stream, dest: []u8) Error!usize {
        if (!self.online) return error.TcpRemoteClosed;
        if (dest.len == 0) return 0;
        var slices = [_][]u8{dest};
        return self.metered_reader.interface.readVec(&slices) catch |err| switch (err) {
            error.EndOfStream => {
                self.retire();
                return error.TcpRemoteClosed;
            },
            error.ReadFailed => return self.normalizeReadFailure(),
        };
    }

    pub fn readAtLeast(self: *Stream, dest: []u8, minimum: usize) Error!usize {
        if (minimum > dest.len) return error.TcpResourceLimit;
        var total: usize = 0;
        while (total < minimum) total += try self.read(dest[total..]);
        return total;
    }

    pub fn writeAll(self: *Stream, data: []const u8) Error!void {
        if (!self.online) return error.TcpRemoteClosed;
        self.metered_writer.interface.writeAll(data) catch return self.normalizeWriteFailure();
    }

    pub fn flush(self: *Stream) Error!void {
        if (!self.online) return error.TcpRemoteClosed;
        self.metered_writer.interface.flush() catch return self.normalizeWriteFailure();
    }

    pub fn setReadTimeout(self: *Stream, timeout: zio.Timeout) void {
        self.metered_reader.inner.setTimeout(timeout);
    }

    pub fn setWriteTimeout(self: *Stream, timeout: zio.Timeout) void {
        self.metered_writer.inner.setTimeout(timeout);
    }

    pub fn shutdownWrite(self: *Stream) Error!void {
        const raw = self.raw orelse return error.TcpRemoteClosed;
        raw.shutdown(.send) catch |err| return mapShutdownError(err);
    }

    pub fn shutdownRead(self: *Stream) Error!void {
        const raw = self.raw orelse return error.TcpRemoteClosed;
        raw.shutdown(.receive) catch |err| return mapShutdownError(err);
    }

    pub fn close(self: *Stream) void {
        if (self.raw) |raw| {
            raw.close();
            self.raw = null;
        }
        self.retire();
        if (self.write_storage) |storage| {
            self.allocator.free(storage);
            self.write_storage = null;
        }
        if (self.read_storage) |storage| {
            self.allocator.free(storage);
            self.read_storage = null;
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
        if (!self.online) return;
        self.online = false;
        self.shard.tcp.connections_closed += 1;
        self.state.tcpClosed();
    }

    fn normalizeReadFailure(self: *Stream) Error {
        const cause = self.metered_reader.inner.err orelse return error.TcpProtocolFailed;
        return switch (cause) {
            error.Canceled => error.Canceled,
            error.Timeout => error.TcpTimeout,
            else => {
                self.retire();
                return error.TcpRemoteClosed;
            },
        };
    }

    fn normalizeWriteFailure(self: *Stream) Error {
        const cause = self.metered_writer.inner.err orelse return error.TcpProtocolFailed;
        return switch (cause) {
            error.Canceled => error.Canceled,
            error.Timeout => error.TcpTimeout,
            else => {
                self.retire();
                return error.TcpRemoteClosed;
            },
        };
    }
};

pub fn connect(vu: *Vu, options: ConnectOptions) Error!Stream {
    try options.validate();
    const raw = zio.net.tcpConnectToHost(options.host, options.port, .{
        .timeout = options.connect_timeout,
    }) catch |err| return mapConnectError(err);
    errdefer raw.close();
    raw.socket.setNoDelay(true) catch {};

    const read_storage = vu.environment.allocator.alloc(u8, options.read_buffer_size) catch
        return error.TcpResourceLimit;
    errdefer vu.environment.allocator.free(read_storage);
    const write_storage = vu.environment.allocator.alloc(u8, options.write_buffer_size) catch
        return error.TcpResourceLimit;
    errdefer vu.environment.allocator.free(write_storage);

    vu.shard.tcp.connections_opened += 1;
    vu.protocol_state.tcpOpened();
    return .{
        .raw = raw,
        .allocator = vu.environment.allocator,
        .read_storage = read_storage,
        .write_storage = write_storage,
        .metered_reader = .init(raw, read_storage, vu.shard, options.read_timeout),
        .metered_writer = .init(raw, write_storage, vu.shard, options.write_timeout),
        .shard = vu.shard,
        .state = vu.protocol_state,
        .online = true,
    };
}

fn mapConnectError(err: anyerror) Error {
    return switch (err) {
        error.Canceled => error.Canceled,
        error.Timeout => error.TcpTimeout,
        error.UnknownHostName,
        error.NameServerFailure,
        error.TemporaryNameServerFailure,
        => error.TcpDnsFailed,
        error.InvalidHostName,
        error.NameTooLong,
        => error.TcpInvalidEndpoint,
        error.OutOfMemory => error.TcpResourceLimit,
        else => error.TcpConnectFailed,
    };
}

fn mapShutdownError(err: anyerror) Error {
    return switch (err) {
        error.Canceled => error.Canceled,
        error.Timeout => error.TcpTimeout,
        else => error.TcpRemoteClosed,
    };
}
