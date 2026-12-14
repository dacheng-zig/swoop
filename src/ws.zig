//! Native RFC 6455 WebSocket load-testing client over `swoop.transport`.
//!
//! Features:
//! - Zero third-party dependencies (stateless handshake via `http.upgradeWebSocket`,
//!   no coupling to `http.Client` pool state)
//! - Single source of truth for connection liveness (`conn: ?transport.Connection`):
//!   `close()` and protocol errors immediately close the socket and free buffers
//! - Client-side frame masking with zero heap allocation on send
//! - Lazy, bounded inbound message assembly (avoids eagerly allocating 1 MiB
//!   for small messages while enforcing `max_message_size`)
//! - Automatic control frame handling (Ping -> Pong, unsolicited Pong, Close)
//! - Supports both URL-based `ConnectOptions` and pre-parsed `TargetConnectOptions`

const std = @import("std");
const zio = @import("zio");
const http = @import("http.zig");
const limits = @import("limits.zig");
const target_mod = @import("target.zig");
const telemetry = @import("telemetry.zig");
const transport = @import("transport.zig");

pub const Target = target_mod.Ws;
pub const Timeouts = transport.Timeouts;
pub const default_message_bytes = limits.default_ws_message_bytes;
pub const max_message_bytes = limits.max_ws_message_bytes;
pub const max_reconnect_attempts = limits.max_ws_reconnect_attempts;
pub const computeAccept = http.computeWebSocketAccept;

pub const ConnectOptions = struct {
    url: []const u8,
    extra_headers: []const http.Header = &.{},
    subprotocol: ?[]const u8 = null,
    max_message_size: usize = limits.default_ws_message_bytes,
    timeouts: Timeouts = .{ .read = .none },
};

pub const TargetConnectOptions = struct {
    target: Target,
    extra_headers: []const http.Header = &.{},
    subprotocol: ?[]const u8 = null,
    max_message_size: usize = limits.default_ws_message_bytes,
    timeouts: Timeouts = .{ .read = .none },
};

pub const ReconnectPolicy = struct {
    max_attempts: u8 = 0,
    initial_delay: zio.Duration = .fromMilliseconds(100),
    max_delay: zio.Duration = .fromSeconds(2),

    pub fn validate(self: ReconnectPolicy) Error!void {
        if (self.max_attempts == 0) return;
        const initial_ns = self.initial_delay.toNanoseconds();
        const maximum_ns = self.max_delay.toNanoseconds();
        if (self.max_attempts > limits.max_ws_reconnect_attempts or
            initial_ns == 0 or
            maximum_ns < initial_ns or
            maximum_ns > limits.max_ws_reconnect_delay_ns)
        {
            return error.WsResourceLimit;
        }
    }
};

pub const Error = error{
    WsRemoteClosed,
    WsTimeout,
    WsProtocolFailed,
    WsResourceLimit,
} || http.RequestError;

pub fn classifyError(err: anyerror) ?telemetry.ErrorCode {
    return switch (err) {
        error.WsTimeout => .timeout,
        error.WsRemoteClosed => .remote_closed,
        error.WsResourceLimit => .resource_limit,
        error.WsProtocolFailed => .protocol,
        else => null,
    };
}

const Opcode = enum(u4) {
    continuation = 0x0,
    text = 0x1,
    binary = 0x2,
    close = 0x8,
    ping = 0x9,
    pong = 0xA,
    _,
};

pub const Session = struct {
    conn: ?transport.Connection,
    context: *transport.Context,
    shard: *telemetry.Shard,
    state: *telemetry.ProtocolState,
    max_message_size: usize,
    timeouts: Timeouts,
    rx_buf: std.ArrayList(u8) = .empty,
    mask_prng: std.Random.DefaultPrng,

    pub const Message = union(enum) {
        text: []const u8,
        binary: []const u8,
    };

    pub fn connect(
        context: *transport.Context,
        shard: *telemetry.Shard,
        state: *telemetry.ProtocolState,
        options: ConnectOptions,
    ) Error!Session {
        const parsed = Target.parse(options.url) catch |err| {
            shard.noteErrorCause(error.WsProtocolFailed, err);
            return error.WsProtocolFailed;
        };
        return connectTarget(context, shard, state, .{
            .target = parsed,
            .extra_headers = options.extra_headers,
            .subprotocol = options.subprotocol,
            .max_message_size = options.max_message_size,
            .timeouts = options.timeouts,
        });
    }

    pub fn connectTarget(
        context: *transport.Context,
        shard: *telemetry.Shard,
        state: *telemetry.ProtocolState,
        options: TargetConnectOptions,
    ) Error!Session {
        if (options.max_message_size == 0 or options.max_message_size > limits.max_ws_message_bytes) {
            return error.WsResourceLimit;
        }

        const conn = try http.upgradeWebSocket(context, shard, .{
            .origin = options.target.origin(),
            .target = options.target.request_target,
            .extra_headers = options.extra_headers,
            .subprotocol = options.subprotocol,
            .timeouts = .{
                .connect = options.timeouts.connect,
                .read = if (options.timeouts.read == .none) .fromSeconds(30) else options.timeouts.read,
                .write = options.timeouts.write,
            },
        });
        conn.setReadTimeout(options.timeouts.read);
        conn.setWriteTimeout(options.timeouts.write);

        var seed: [8]u8 = undefined;
        std.Io.randomSecure(context.io, &seed) catch {
            const fallback = zio.Timestamp.now(.monotonic).toNanoseconds();
            std.mem.writeInt(u64, &seed, fallback, .little);
        };

        shard.websocket.connections_opened += 1;
        state.websocketOpened();
        return .{
            .conn = conn,
            .context = context,
            .shard = shard,
            .state = state,
            .max_message_size = options.max_message_size,
            .timeouts = options.timeouts,
            .mask_prng = .init(std.mem.readInt(u64, &seed, .little)),
        };
    }

    pub fn sendText(self: *Session, data: []const u8) Error!void {
        const conn = try self.liveConn();
        try self.writeFrame(conn, .text, data);
        self.shard.websocket.messages_sent += 1;
        self.shard.websocket.payload_bytes_sent += data.len;
    }

    pub fn sendBinary(self: *Session, data: []const u8) Error!void {
        const conn = try self.liveConn();
        try self.writeFrame(conn, .binary, data);
        self.shard.websocket.messages_sent += 1;
        self.shard.websocket.payload_bytes_sent += data.len;
    }

    pub fn receive(self: *Session) Error!Message {
        return (try self.receiveOptional()) orelse error.WsRemoteClosed;
    }

    pub fn receiveOptional(self: *Session) Error!?Message {
        const conn = try self.liveConn();
        self.rx_buf.clearRetainingCapacity();

        var active_kind: ?enum { text, binary } = null;
        while (true) {
            var mid_frame = active_kind != null;
            const header = self.readFrameHeader(conn, &mid_frame) catch |err|
                return self.handleReadError(conn, err, mid_frame);
            if (header.rsv != 0 or header.masked) {
                self.shard.noteErrorCause(error.WsProtocolFailed, error.InvalidFrameFlags);
                self.retire(false);
                return error.WsProtocolFailed;
            }

            const is_control = (@backingInt(header.opcode) & 0x8) != 0;
            if (is_control) {
                if (!header.fin or header.len > 125) {
                    self.shard.noteErrorCause(error.WsProtocolFailed, error.InvalidControlFrame);
                    self.retire(false);
                    return error.WsProtocolFailed;
                }
                var ctrl_buf: [125]u8 = undefined;
                const ctrl_len: usize = @intCast(header.len);
                if (ctrl_len > 0) {
                    conn.reader().readSliceAll(ctrl_buf[0..ctrl_len]) catch |err|
                        return self.handleReadError(conn, err, true);
                }
                const ctrl_payload = ctrl_buf[0..ctrl_len];
                switch (header.opcode) {
                    .ping => {
                        try self.writeFrame(conn, .pong, ctrl_payload);
                        continue;
                    },
                    .pong => continue,
                    .close => {
                        if (!isValidClosePayload(ctrl_payload)) {
                            self.shard.noteErrorCause(error.WsProtocolFailed, error.InvalidClosePayload);
                            self.retire(false);
                            return error.WsProtocolFailed;
                        }
                        self.retire(true);
                        return null;
                    },
                    else => {
                        self.shard.noteErrorCause(error.WsProtocolFailed, error.InvalidOpcode);
                        self.retire(false);
                        return error.WsProtocolFailed;
                    },
                }
            }

            switch (header.opcode) {
                .text => {
                    if (active_kind != null) {
                        self.shard.noteErrorCause(error.WsProtocolFailed, error.UnexpectedDataOpcode);
                        self.retire(false);
                        return error.WsProtocolFailed;
                    }
                    active_kind = .text;
                },
                .binary => {
                    if (active_kind != null) {
                        self.shard.noteErrorCause(error.WsProtocolFailed, error.UnexpectedDataOpcode);
                        self.retire(false);
                        return error.WsProtocolFailed;
                    }
                    active_kind = .binary;
                },
                .continuation => {
                    if (active_kind == null) {
                        self.shard.noteErrorCause(error.WsProtocolFailed, error.UnexpectedContinuation);
                        self.retire(false);
                        return error.WsProtocolFailed;
                    }
                },
                else => {
                    self.shard.noteErrorCause(error.WsProtocolFailed, error.InvalidOpcode);
                    self.retire(false);
                    return error.WsProtocolFailed;
                },
            }

            const frame_len = std.math.cast(usize, header.len) orelse {
                self.retire(false);
                return error.WsResourceLimit;
            };
            const new_total = std.math.add(usize, self.rx_buf.items.len, frame_len) catch {
                self.retire(false);
                return error.WsResourceLimit;
            };
            if (new_total > self.max_message_size) {
                self.retire(false);
                return error.WsResourceLimit;
            }

            if (frame_len > 0) {
                const start = self.rx_buf.items.len;
                self.rx_buf.resize(self.context.allocator, new_total) catch {
                    self.retire(false);
                    return error.WsResourceLimit;
                };
                conn.reader().readSliceAll(self.rx_buf.items[start..new_total]) catch |err|
                    return self.handleReadError(conn, err, true);
            }

            if (header.fin) {
                const payload = self.rx_buf.items;
                const kind = active_kind.?;
                if (kind == .text and !std.unicode.utf8ValidateSlice(payload)) {
                    self.shard.noteErrorCause(error.WsProtocolFailed, error.InvalidUtf8);
                    self.retire(false);
                    return error.WsProtocolFailed;
                }
                self.shard.websocket.messages_received += 1;
                self.shard.websocket.payload_bytes_received += payload.len;
                return switch (kind) {
                    .text => .{ .text = payload },
                    .binary => .{ .binary = payload },
                };
            }
        }
    }

    pub fn ping(self: *Session, data: []const u8) Error!void {
        if (data.len > 125) return error.WsResourceLimit;
        const conn = try self.liveConn();
        try self.writeFrame(conn, .ping, data);
        self.shard.websocket.pings_sent += 1;
    }

    pub fn close(self: *Session) Error!void {
        const conn = self.conn orelse return;
        const write_res = self.writeCloseFrame(conn, 1000, "");
        self.retire(false);
        return write_res;
    }

    pub fn reconnect(self: *Session, options: ConnectOptions, policy: ReconnectPolicy) Error!void {
        try policy.validate();
        if (policy.max_attempts == 0) return;

        self.retire(true);
        var delay_ns = policy.initial_delay.toNanoseconds();
        const max_delay_ns = policy.max_delay.toNanoseconds();
        var last_error: Error = error.WsProtocolFailed;
        var attempt: u8 = 0;
        while (attempt < policy.max_attempts) : (attempt += 1) {
            zio.sleep(.fromNanoseconds(delay_ns)) catch {
                self.shard.websocket.reconnect_failed += 1;
                return error.Canceled;
            };
            self.shard.websocket.reconnect_attempts += 1;
            const replacement = Session.connect(self.context, self.shard, self.state, options) catch |err| {
                if (err == error.Canceled) {
                    self.shard.websocket.reconnect_failed += 1;
                    return error.Canceled;
                }
                last_error = err;
                delay_ns = @min(delay_ns *| 2, max_delay_ns);
                continue;
            };
            // Retain existing rx_buf capacity across reconnects.
            self.rx_buf.clearRetainingCapacity();
            self.conn = replacement.conn;
            self.max_message_size = replacement.max_message_size;
            self.timeouts = replacement.timeouts;
            self.mask_prng = replacement.mask_prng;
            self.shard.websocket.reconnect_succeeded += 1;
            return;
        }

        self.shard.websocket.reconnect_failed += 1;
        return last_error;
    }

    pub fn deinit(self: *Session) void {
        self.retire(true);
        self.rx_buf.deinit(self.context.allocator);
        self.rx_buf = .empty;
    }

    fn liveConn(self: *const Session) Error!transport.Connection {
        return self.conn orelse error.WsRemoteClosed;
    }

    fn retire(self: *Session, send_close: bool) void {
        const conn = self.conn orelse return;
        self.conn = null;
        if (send_close) self.writeCloseFrame(conn, 1000, "") catch {};
        conn.close();
        self.shard.websocket.connections_closed += 1;
        self.state.websocketClosed();
    }

    const FrameHeader = struct {
        fin: bool,
        rsv: u3,
        opcode: Opcode,
        masked: bool,
        len: u64,
    };

    fn readFrameHeader(_: *Session, conn: transport.Connection, mid_frame: *bool) !FrameHeader {
        const b0 = try conn.reader().takeByte();
        mid_frame.* = true;
        const b1 = try conn.reader().takeByte();
        const fin = (b0 & 0x80) != 0;
        const rsv: u3 = @truncate((b0 >> 4) & 0x7);
        const opcode: Opcode = @fromBackingInt(@as(u4, @truncate(b0 & 0x0F)));
        const masked = (b1 & 0x80) != 0;
        const len7: u7 = @truncate(b1 & 0x7F);
        const len: u64 = switch (len7) {
            126 => blk: {
                var ext: [2]u8 = undefined;
                try conn.reader().readSliceAll(&ext);
                break :blk std.mem.readInt(u16, &ext, .big);
            },
            127 => blk: {
                var ext: [8]u8 = undefined;
                try conn.reader().readSliceAll(&ext);
                const v = std.mem.readInt(u64, &ext, .big);
                if ((v >> 63) != 0) return error.InvalidFrameLength;
                break :blk v;
            },
            else => len7,
        };
        return .{ .fin = fin, .rsv = rsv, .opcode = opcode, .masked = masked, .len = len };
    }

    fn writeCloseFrame(self: *Session, conn: transport.Connection, code: u16, reason: []const u8) Error!void {
        var buf: [125]u8 = undefined;
        const payload_len = @min(reason.len, 123);
        std.mem.writeInt(u16, buf[0..2], code, .big);
        @memcpy(buf[2 .. 2 + payload_len], reason[0..payload_len]);
        return self.writeFrame(conn, .close, buf[0 .. 2 + payload_len]);
    }

    fn writeFrame(self: *Session, conn: transport.Connection, opcode: Opcode, payload: []const u8) Error!void {
        conn.clearErrors();
        const w = conn.writer();

        var header: [14]u8 = undefined;
        var header_len: usize = 2;
        header[0] = 0x80 | @as(u8, @backingInt(opcode));
        if (payload.len < 126) {
            header[1] = 0x80 | @as(u8, @intCast(payload.len));
        } else if (payload.len <= 0xFFFF) {
            header[1] = 0x80 | 126;
            std.mem.writeInt(u16, header[2..4], @intCast(payload.len), .big);
            header_len = 4;
        } else {
            header[1] = 0x80 | 127;
            std.mem.writeInt(u64, header[2..10], payload.len, .big);
            header_len = 10;
        }

        var mask: [4]u8 = undefined;
        self.mask_prng.random().bytes(&mask);
        @memcpy(header[header_len .. header_len + 4], &mask);
        header_len += 4;

        w.writeAll(header[0..header_len]) catch |err| return self.mapWriteError(conn, err);

        // Mask payload in stack chunks using 16-byte SIMD XOR — zero heap allocations on send.
        var masked_chunk: [4096]u8 = undefined;
        var offset: usize = 0;
        while (offset < payload.len) {
            const chunk_len = @min(masked_chunk.len, payload.len - offset);
            maskSlice(masked_chunk[0..chunk_len], payload[offset .. offset + chunk_len], mask, offset);
            w.writeAll(masked_chunk[0..chunk_len]) catch |err| return self.mapWriteError(conn, err);
            offset += chunk_len;
        }
        conn.flush() catch |err| return self.mapWriteError(conn, err);
    }

    fn handleReadError(self: *Session, conn: transport.Connection, err: anyerror, mid_frame: bool) Error {
        const classified = conn.classifyReadError(err);
        const mapped: Error = switch (classified.kind) {
            .canceled => error.Canceled,
            .timeout => error.WsTimeout,
            .remote_closed => if (err == error.EndOfStream) error.WsRemoteClosed else error.WsProtocolFailed,
            else => error.WsProtocolFailed,
        };
        if (mapped != error.Canceled) self.shard.noteErrorCause(mapped, classified.cause);
        // Only a timeout/cancel before consuming any bytes of a new message leaves the stream aligned.
        if (mid_frame or (mapped != error.WsTimeout and mapped != error.Canceled)) {
            self.retire(false);
        }
        return mapped;
    }

    fn mapWriteError(self: *Session, conn: transport.Connection, err: anyerror) Error {
        const classified = conn.classifyWriteError(err);
        const mapped: Error = switch (classified.kind) {
            .canceled => error.Canceled,
            .timeout => error.WsTimeout,
            else => error.WsProtocolFailed,
        };
        if (mapped != error.Canceled) self.shard.noteErrorCause(mapped, classified.cause);
        self.retire(false);
        return mapped;
    }
};

fn maskSlice(dest: []u8, src: []const u8, mask: [4]u8, start_offset: usize) void {
    std.debug.assert(dest.len == src.len);
    const rot = start_offset & 3;
    var rotated_mask: [16]u8 = undefined;
    inline for (0..16) |i| {
        rotated_mask[i] = mask[(rot + i) & 3];
    }
    const Vec = @Vector(16, u8);
    const mask_vec: Vec = rotated_mask;

    var i: usize = 0;
    while (i + 16 <= src.len) : (i += 16) {
        const chunk: Vec = src[i..][0..16].*;
        dest[i..][0..16].* = chunk ^ mask_vec;
    }
    while (i < src.len) : (i += 1) {
        dest[i] = src[i] ^ mask[(start_offset + i) & 3];
    }
}

fn isValidClosePayload(payload: []const u8) bool {
    if (payload.len == 0) return true;
    if (payload.len == 1) return false;
    const code = std.mem.readInt(u16, payload[0..2], .big);
    if (code < 1000 or code >= 5000) return false;
    if (code == 1004 or code == 1005 or code == 1006 or code == 1015) return false;
    if (code >= 1016 and code < 3000) return false;
    return std.unicode.utf8ValidateSlice(payload[2..]);
}

test "maskSlice SIMD matches scalar masking across lengths and offsets" {
    const mask = [4]u8{ 0x13, 0x37, 0xAB, 0xCD };
    var src: [100]u8 = undefined;
    for (&src, 0..) |*b, i| b.* = @intCast((i * 7 + 3) & 0xFF);

    for ([_]usize{ 0, 1, 3, 15, 16, 17, 31, 32, 33, 100 }) |len| {
        for ([_]usize{ 0, 1, 2, 3, 5 }) |offset| {
            var dest: [100]u8 = undefined;
            maskSlice(dest[0..len], src[0..len], mask, offset);
            for (0..len) |i| {
                try std.testing.expectEqual(src[i] ^ mask[(offset + i) & 3], dest[i]);
            }
        }
    }
}

test "fuzz WebSocket close payload validation and maskSlice round-trip involution" {
    const Fuzz = struct {
        fn check(_: void, smith: *std.testing.Smith) !void {
            var mask: [4]u8 = undefined;
            smith.bytes(&mask);
            const offset: usize = smith.value(u8);
            var buf: [256]u8 = undefined;
            const len = smith.slice(&buf);
            const input = buf[0..len];

            const valid = isValidClosePayload(input);
            if (len == 1) try std.testing.expect(!valid);

            var once: [256]u8 = undefined;
            var twice: [256]u8 = undefined;
            maskSlice(once[0..len], input, mask, offset);
            maskSlice(twice[0..len], once[0..len], mask, offset);
            try std.testing.expectEqualSlices(u8, input, twice[0..len]);
        }
    };
    try std.testing.fuzz({}, Fuzz.check, .{
        .corpus = &.{
            &.{ 1, 2, 3, 4, 0, 0x03, 0xE8, 'b', 'y', 'e' },
            &.{ 9, 8, 7, 6, 3, 0xFF },
        },
    });
}
