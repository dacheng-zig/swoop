//! Outbound transport layer built directly on `zio 0.20.1` + Zig `std.crypto.tls`.
//!
//! Encapsulates:
//! - Numeric-IP fast-path TCP dialing with a single connect deadline + TCP_NODELAY
//! - Lazy OS CA root-store loading (zero disk/keychain overhead for plaintext runs)
//! - Heap-pinned plaintext and TLS connections with zero-copy socket-level wire
//!   byte metering into per-VU telemetry shards
//! - Unified transport error classification (DNS, connect, TLS, timeout, cancel,
//!   remote close, resource limit) so protocol modules do not duplicate mapping

const std = @import("std");
const zio = @import("zio");
const target = @import("target.zig");
const telemetry = @import("telemetry.zig");

pub const Scheme = target.HttpScheme;
pub const Origin = target.Origin;
pub const TlsVerification = target.TlsVerification;

pub const Timeouts = struct {
    connect: zio.Timeout = .fromSeconds(10),
    read: zio.Timeout = .fromSeconds(30),
    write: zio.Timeout = .fromSeconds(30),
};

pub const ErrorKind = enum {
    canceled,
    dns,
    connect,
    tls,
    timeout,
    remote_closed,
    resource_limit,
    protocol,
};

pub const ClassifiedError = struct {
    kind: ErrorKind,
    cause: anyerror,
};

/// Single-source transport error classifier shared across HTTP, WebSocket, and TCP.
pub fn classifyError(err: anyerror) ErrorKind {
    return switch (err) {
        error.Canceled => .canceled,
        error.Timeout => .timeout,
        error.EndOfStream => .remote_closed,
        error.UnknownHostName,
        error.NameServerFailure,
        error.TemporaryNameServerFailure,
        => .dns,
        error.ConnectionRefused,
        error.NetworkUnreachable,
        error.NetworkDown,
        error.AddressInUse,
        error.AddressUnavailable,
        error.AddressFamilyUnsupported,
        error.AccessDenied,
        error.SystemResources,
        => .connect,
        error.OutOfMemory => .resource_limit,
        error.TlsHandshakeFailed => .tls,
        else => if (isTlsError(err)) .tls else .protocol,
    };
}

fn isTlsError(err: anyerror) bool {
    const name = @errorName(err);
    return std.mem.startsWith(u8, name, "Tls") or
        std.mem.startsWith(u8, name, "Certificate") or
        std.mem.startsWith(u8, name, "Signature") or
        std.mem.startsWith(u8, name, "UnsupportedCertificate") or
        std.mem.eql(u8, name, "InsufficientEntropy") or
        std.mem.eql(u8, name, "InvalidSignature") or
        std.mem.eql(u8, name, "WeakPublicKey");
}

/// Shared runtime transport context (allocator, `std.Io`, TLS policy, lazy system CA roots).
pub const Context = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    tls_verification: TlsVerification = .system,
    roots: RootStore = .{},

    pub fn init(allocator: std.mem.Allocator, io: std.Io, tls_verification: TlsVerification) Context {
        return .{
            .allocator = allocator,
            .io = io,
            .tls_verification = tls_verification,
        };
    }

    pub fn verification(self: *Context) Verification {
        return switch (self.tls_verification) {
            .system => .{ .system = &self.roots },
            .self_signed => .self_signed,
            .insecure_no_verification => .insecure_no_verification,
        };
    }

    pub fn deinit(self: *Context) void {
        self.roots.deinit(self.allocator);
        self.* = undefined;
    }
};

pub const Verification = union(enum) {
    system: *RootStore,
    self_signed,
    insecure_no_verification,
};

/// Concurrency-safe, lazily loaded system CA certificate bundle.
pub const RootStore = struct {
    bundle: std.crypto.Certificate.Bundle = .empty,
    lock: std.Io.RwLock = .init,
    init_mutex: zio.Mutex = .init,
    loaded: std.atomic.Value(bool) = .init(false),

    pub fn ensureLoaded(self: *RootStore, allocator: std.mem.Allocator, io: std.Io) !void {
        if (self.loaded.load(.acquire)) return;
        try self.init_mutex.lock();
        defer self.init_mutex.unlock();
        if (!self.loaded.load(.acquire)) {
            try self.bundle.rescan(allocator, io, std.Io.Timestamp.now(io, .real));
            self.loaded.store(true, .release);
        }
    }

    pub fn deinit(self: *RootStore, allocator: std.mem.Allocator) void {
        if (self.loaded.load(.acquire)) {
            self.bundle.deinit(allocator);
        }
        self.* = undefined;
    }
};

/// Dials TCP with numeric-IP fast-path (skips DNS), single absolute deadline,
/// and `TCP_NODELAY`.
pub fn dialTcp(host: []const u8, port: u16, timeout: zio.Timeout) !zio.net.Stream {
    const deadline = timeout.toDeadline();
    try checkDeadline(deadline);

    const stream = if (zio.net.IpAddress.parseIp(host, port) catch null) |addr|
        try zio.net.tcpConnectToAddress(addr, .{ .timeout = deadline })
    else blk: {
        const hostname = try zio.net.HostName.init(host);
        break :blk try zio.withTimeout(deadline, zio.net.HostName.connect, .{
            hostname,
            port,
            .{ .timeout = deadline },
        });
    };
    errdefer stream.close();
    try checkDeadline(deadline);
    stream.socket.setNoDelay(true) catch {};
    return stream;
}

fn checkDeadline(deadline: zio.Timeout) !void {
    try zio.checkCancel();
    if (deadline == .deadline and
        zio.Timestamp.now(.monotonic).toNanoseconds() >= deadline.deadline.toNanoseconds())
    {
        return error.Timeout;
    }
}

/// Socket-level metered I/O wrappers sitting directly above `zio.net.Stream`.
pub const SocketMeter = struct {
    raw_reader: zio.net.Stream.Reader,
    raw_writer: zio.net.Stream.Writer,
    reader: std.Io.Reader,
    writer: std.Io.Writer,
    shard: ?*telemetry.Shard,
    protocol_bytes_sent: ?*u64 = null,
    protocol_bytes_received: ?*u64 = null,

    pub fn initInPlace(
        self: *SocketMeter,
        stream: zio.net.Stream,
        read_buf: []u8,
        write_buf: []u8,
        shard: ?*telemetry.Shard,
    ) void {
        self.* = .{
            .raw_reader = stream.reader(&.{}),
            .raw_writer = stream.writer(&.{}),
            .reader = .{
                .vtable = &.{ .stream = streamImpl },
                .buffer = read_buf,
                .seek = 0,
                .end = 0,
            },
            .writer = .{
                .vtable = &.{ .drain = drainImpl },
                .buffer = write_buf,
            },
            .shard = shard,
        };
    }

    pub fn initTcp(
        stream: zio.net.Stream,
        read_buf: []u8,
        write_buf: []u8,
        shard: *telemetry.Shard,
        timeouts: Timeouts,
    ) SocketMeter {
        var meter: SocketMeter = undefined;
        meter.initInPlace(stream, read_buf, write_buf, shard);
        meter.protocol_bytes_sent = &shard.tcp.bytes_sent;
        meter.protocol_bytes_received = &shard.tcp.bytes_received;
        meter.raw_reader.setTimeout(timeouts.read);
        meter.raw_writer.setTimeout(timeouts.write);
        return meter;
    }

    pub fn clearReadError(self: *SocketMeter) void {
        self.raw_reader.err = null;
    }

    pub fn clearWriteError(self: *SocketMeter) void {
        self.raw_writer.err = null;
    }

    pub fn classifyReadError(self: *const SocketMeter, err: anyerror) ClassifiedError {
        if (err == error.EndOfStream) return .{ .kind = .remote_closed, .cause = err };
        const cause: anyerror = if (err == error.ReadFailed)
            self.raw_reader.err orelse err
        else
            err;
        return classifySocketCause(cause);
    }

    pub fn classifyWriteError(self: *const SocketMeter, err: anyerror) ClassifiedError {
        const cause: anyerror = if (err == error.WriteFailed)
            self.raw_writer.err orelse err
        else
            err;
        return classifySocketCause(cause);
    }

    fn classifySocketCause(cause: anyerror) ClassifiedError {
        return switch (cause) {
            error.Canceled => .{ .kind = .canceled, .cause = cause },
            error.Timeout => .{ .kind = .timeout, .cause = cause },
            error.EndOfStream,
            error.ConnectionResetByPeer,
            error.BrokenPipe,
            error.NotOpenForReading,
            error.NotOpenForWriting,
            => .{ .kind = .remote_closed, .cause = cause },
            else => .{ .kind = classifyError(cause), .cause = cause },
        };
    }

    fn streamImpl(io_r: *std.Io.Reader, io_w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *SocketMeter = @alignCast(@fieldParentPtr("reader", io_r));
        const n = try self.raw_reader.interface.stream(io_w, limit);
        if (self.protocol_bytes_received) |p| p.* += n;
        if (self.shard) |s| s.bytes_received += n;
        return n;
    }

    fn drainImpl(io_w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *SocketMeter = @alignCast(@fieldParentPtr("writer", io_w));
        const header_len = io_w.buffered().len;
        const transferred = self.raw_writer.interface.writeSplatHeader(
            io_w.buffered(),
            data,
            splat,
        ) catch return error.WriteFailed;
        const header_consumed = @min(header_len, transferred);
        _ = io_w.consume(header_consumed);
        if (self.protocol_bytes_sent) |p| p.* += transferred;
        if (self.shard) |s| s.bytes_sent += transferred;
        return transferred - header_consumed;
    }
};

/// Heap-pinned plaintext or TLS connection with socket-level wire metering.
/// Pure transport abstraction: holds no HTTP-specific buffers.
pub const Connection = union(enum) {
    plain: *PlainState,
    tls: *TlsState,

    const plain_read_buf_len = 16 * 1024;
    const plain_write_buf_len = 4 * 1024;
    const tls_buf_len = std.crypto.tls.Client.min_buffer_len;

    const PlainState = struct {
        gpa: std.mem.Allocator,
        stream: zio.net.Stream,
        meter: SocketMeter,
        read_buf: [plain_read_buf_len]u8 = undefined,
        write_buf: [plain_write_buf_len]u8 = undefined,
    };

    const TlsState = struct {
        gpa: std.mem.Allocator,
        stream: zio.net.Stream,
        meter: SocketMeter,
        tls: std.crypto.tls.Client,
        enc_read_buf: [tls_buf_len]u8 = undefined,
        enc_write_buf: [tls_buf_len]u8 = undefined,
        dec_read_buf: [tls_buf_len]u8 = undefined,
        clear_write_buf: [tls_buf_len]u8 = undefined,
    };

    pub fn connect(
        gpa: std.mem.Allocator,
        io: std.Io,
        verification: Verification,
        origin: Origin,
        timeout: zio.Timeout,
        shard: ?*telemetry.Shard,
    ) !Connection {
        const deadline = timeout.toDeadline();
        return switch (origin.scheme) {
            .http => connectPlain(gpa, origin, deadline, shard),
            .https => connectTls(gpa, io, verification, origin, deadline, shard),
        };
    }

    fn connectPlain(
        gpa: std.mem.Allocator,
        origin: Origin,
        deadline: zio.Timeout,
        shard: ?*telemetry.Shard,
    ) !Connection {
        const stream = try dialTcp(origin.host, origin.port, deadline);
        errdefer stream.close();

        const state = try gpa.create(PlainState);
        state.gpa = gpa;
        state.stream = stream;
        state.meter.initInPlace(stream, &state.read_buf, &state.write_buf, shard);
        return .{ .plain = state };
    }

    fn connectTls(
        gpa: std.mem.Allocator,
        io: std.Io,
        verification: Verification,
        origin: Origin,
        deadline: zio.Timeout,
        shard: ?*telemetry.Shard,
    ) !Connection {
        switch (verification) {
            .system => |store| try store.ensureLoaded(gpa, io),
            .self_signed, .insecure_no_verification => {},
        }

        const stream = try dialTcp(origin.host, origin.port, deadline);
        errdefer stream.close();

        const state = try gpa.create(TlsState);
        errdefer gpa.destroy(state);
        state.gpa = gpa;
        state.stream = stream;
        state.meter.initInPlace(stream, &state.enc_read_buf, &state.enc_write_buf, shard);
        state.meter.raw_reader.setTimeout(deadline);
        state.meter.raw_writer.setTimeout(deadline);

        var entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
        try std.Io.randomSecure(io, &entropy);

        const host: @FieldType(std.crypto.tls.Client.Options, "host") = switch (verification) {
            .insecure_no_verification => .no_verification,
            .system, .self_signed => .{ .explicit = origin.host },
        };
        const ca: @FieldType(std.crypto.tls.Client.Options, "ca") = switch (verification) {
            .insecure_no_verification => .no_verification,
            .self_signed => .self_signed,
            .system => |store| .{ .bundle = .{
                .gpa = gpa,
                .io = io,
                .lock = &store.lock,
                .bundle = &store.bundle,
            } },
        };

        state.tls = std.crypto.tls.Client.init(&state.meter.reader, &state.meter.writer, .{
            .host = host,
            .ca = ca,
            .read_buffer = &state.dec_read_buf,
            .write_buffer = &state.clear_write_buf,
            .entropy = &entropy,
            .realtime_now = std.Io.Timestamp.now(io, .real),
            .allow_truncation_attacks = true,
        }) catch |err| {
            if (state.meter.raw_reader.err) |io_err| {
                if (io_err == error.Canceled or io_err == error.Timeout) return io_err;
            }
            if (state.meter.raw_writer.err) |io_err| {
                if (io_err == error.Canceled or io_err == error.Timeout) return io_err;
            }
            return switch (classifyError(err)) {
                .canceled, .timeout, .resource_limit, .tls => err,
                else => error.TlsHandshakeFailed,
            };
        };

        state.meter.raw_reader.setTimeout(.none);
        state.meter.raw_writer.setTimeout(.none);
        try checkDeadline(deadline);
        return .{ .tls = state };
    }

    pub fn reader(self: Connection) *std.Io.Reader {
        return switch (self) {
            .plain => |s| &s.meter.reader,
            .tls => |s| &s.tls.reader,
        };
    }

    pub fn writer(self: Connection) *std.Io.Writer {
        return switch (self) {
            .plain => |s| &s.meter.writer,
            .tls => |s| &s.tls.writer,
        };
    }

    pub fn flush(self: Connection) std.Io.Writer.Error!void {
        switch (self) {
            .plain => |s| try s.meter.writer.flush(),
            .tls => |s| {
                try s.tls.writer.flush();
                try s.meter.writer.flush();
            },
        }
    }

    pub fn setReadTimeout(self: Connection, timeout: zio.Timeout) void {
        self.meter().raw_reader.setTimeout(timeout);
    }

    pub fn setWriteTimeout(self: Connection, timeout: zio.Timeout) void {
        self.meter().raw_writer.setTimeout(timeout);
    }

    pub fn clearErrors(self: Connection) void {
        self.clearReadError();
        self.clearWriteError();
    }

    pub fn clearReadError(self: Connection) void {
        self.meter().clearReadError();
        switch (self) {
            .plain => {},
            .tls => |s| {
                s.tls.read_err = null;
                s.tls.alert = null;
            },
        }
    }

    pub fn clearWriteError(self: Connection) void {
        self.meter().clearWriteError();
    }

    pub fn lastReadError(self: Connection) ?anyerror {
        return switch (self) {
            .plain => |s| s.meter.raw_reader.err,
            .tls => |s| s.tls.read_err orelse s.meter.raw_reader.err,
        };
    }

    pub fn lastWriteError(self: Connection) ?anyerror {
        return self.meter().raw_writer.err;
    }

    pub fn classifyReadError(self: Connection, err: anyerror) ClassifiedError {
        if (err == error.EndOfStream) return .{ .kind = .remote_closed, .cause = err };
        const cause: anyerror = if (err == error.ReadFailed)
            self.lastReadError() orelse err
        else
            err;
        return SocketMeter.classifySocketCause(cause);
    }

    pub fn classifyWriteError(self: Connection, err: anyerror) ClassifiedError {
        return self.meter().classifyWriteError(err);
    }

    pub fn close(self: Connection) void {
        switch (self) {
            .plain => |s| {
                s.stream.close();
                s.gpa.destroy(s);
            },
            .tls => |s| {
                s.tls.end() catch {};
                s.meter.writer.flush() catch {};
                s.stream.close();
                s.gpa.destroy(s);
            },
        }
    }

    fn meter(self: Connection) *SocketMeter {
        return switch (self) {
            .plain => |s| &s.meter,
            .tls => |s| &s.meter,
        };
    }
};

test "transport classifyError centralizes DNS, connect, TLS, timeout, and resource errors" {
    try std.testing.expectEqual(ErrorKind.canceled, classifyError(error.Canceled));
    try std.testing.expectEqual(ErrorKind.dns, classifyError(error.UnknownHostName));
    try std.testing.expectEqual(ErrorKind.connect, classifyError(error.ConnectionRefused));
    try std.testing.expectEqual(ErrorKind.connect, classifyError(error.SystemResources));
    try std.testing.expectEqual(ErrorKind.tls, classifyError(error.TlsHandshakeFailed));
    try std.testing.expectEqual(ErrorKind.tls, classifyError(error.CertificateHostMismatch));
    try std.testing.expectEqual(ErrorKind.timeout, classifyError(error.Timeout));
    try std.testing.expectEqual(ErrorKind.remote_closed, classifyError(error.EndOfStream));
    try std.testing.expectEqual(ErrorKind.resource_limit, classifyError(error.OutOfMemory));
}

test "Connection surfaces and clears TLS read_err independently of raw socket errors" {
    var tls_state: Connection.TlsState = undefined;
    tls_state.meter = undefined;
    tls_state.meter.raw_reader.err = null;
    tls_state.meter.raw_writer.err = null;
    tls_state.tls.read_err = error.TlsBadRecordMac;
    tls_state.tls.alert = null;

    const conn: Connection = .{ .tls = &tls_state };
    try std.testing.expectEqual(@as(?anyerror, error.TlsBadRecordMac), conn.lastReadError());
    const classified = conn.classifyReadError(error.ReadFailed);
    try std.testing.expectEqual(ErrorKind.tls, classified.kind);
    try std.testing.expectEqual(error.TlsBadRecordMac, classified.cause);

    conn.clearReadError();
    try std.testing.expectEqual(@as(?anyerror, null), conn.lastReadError());

    tls_state.meter.raw_reader.err = error.Timeout;
    const timeout_classified = conn.classifyReadError(error.ReadFailed);
    try std.testing.expectEqual(ErrorKind.timeout, timeout_classified.kind);
    try std.testing.expectEqual(error.Timeout, timeout_classified.cause);
}
