const std = @import("std");
const talon = @import("talon");
const zio = @import("zio");
const http = @import("http.zig");
const limits = @import("limits.zig");
const metrics = @import("metrics.zig");
const url_target = @import("url_target.zig");
const Vu = @import("vu.zig").Vu;

pub const Target = struct {
    pub const Scheme = enum {
        ws,
        wss,
    };

    pub const ParseError = url_target.ParseError || error{UnsupportedScheme};

    scheme: Scheme,
    host: []const u8,
    port: u16,
    request_target: []const u8,

    /// Returned slices borrow `url`.
    pub fn parse(url: []const u8) ParseError!Target {
        const scheme: Scheme, const prefix: []const u8, const default_port: u16 = if (std.mem.startsWith(u8, url, "ws://"))
            .{ .ws, "ws://", 80 }
        else if (std.mem.startsWith(u8, url, "wss://"))
            .{ .wss, "wss://", 443 }
        else {
            if (std.mem.indexOf(u8, url, "://") != null) return error.UnsupportedScheme;
            return error.InvalidUrl;
        };
        const parts = try url_target.parse(url[prefix.len..], default_port);

        return .{
            .scheme = scheme,
            .host = parts.host,
            .port = parts.port,
            .request_target = parts.request_target,
        };
    }
};

pub const ConnectOptions = struct {
    url: []const u8,
    extra_headers: []const talon.http.client.Header = &.{},
    subprotocol: ?[]const u8 = null,
    max_message_size: usize = limits.default_ws_message_bytes,
    read_timeout: zio.Timeout = .none,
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
            maximum_ns > limits.max_run_duration_ns)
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

pub const Session = struct {
    inner: ?http.TlsClient.WebSocket,
    shard: *metrics.Shard,
    state: *metrics.ProtocolState,
    online: bool,

    pub const Message = http.TlsClient.WebSocket.Message;

    pub fn deinit(self: *Session) void {
        if (self.inner) |*socket| {
            socket.deinit();
            self.inner = null;
        }
        self.retire();
    }

    fn retire(self: *Session) void {
        if (!self.online) return;
        self.online = false;
        self.shard.websocket.connections_closed += 1;
        self.state.websocketClosed();
    }
};

pub fn connect(vu: *Vu, options: ConnectOptions) Error!Session {
    if (options.max_message_size == 0 or options.max_message_size > limits.max_ws_message_bytes) {
        return error.WsResourceLimit;
    }
    const target = Target.parse(options.url) catch return error.WsProtocolFailed;

    const socket = try vu.http.webSocket(.{
        .origin = .{
            .scheme = switch (target.scheme) {
                .ws => .http,
                .wss => .https,
            },
            .host = target.host,
            .port = target.port,
        },
        .target = target.request_target,
        .extra_headers = options.extra_headers,
        .subprotocol = options.subprotocol,
        .max_message_size = options.max_message_size,
        .read_timeout = options.read_timeout,
    });

    vu.shard.websocket.connections_opened += 1;
    vu.protocol_state.websocketOpened();
    return .{
        .inner = socket,
        .shard = vu.shard,
        .state = vu.protocol_state,
        .online = true,
    };
}

pub fn sendText(_: *Vu, session: *Session, data: []const u8) Error!void {
    const socket = try liveSocket(session);
    socket.writeText(data) catch return mapWriteError(socket);
    session.shard.websocket.messages_sent += 1;
    session.shard.websocket.payload_bytes_sent += data.len;
}

pub fn sendBinary(_: *Vu, session: *Session, data: []const u8) Error!void {
    const socket = try liveSocket(session);
    socket.writeBinary(data) catch return mapWriteError(socket);
    session.shard.websocket.messages_sent += 1;
    session.shard.websocket.payload_bytes_sent += data.len;
}

pub fn receive(_: *Vu, session: *Session) Error!Session.Message {
    const socket = try liveSocket(session);
    const message = socket.read() catch |err| return mapReadError(session, socket, err);
    const received = message orelse {
        session.retire();
        return error.WsRemoteClosed;
    };
    session.shard.websocket.messages_received += 1;
    session.shard.websocket.payload_bytes_received += switch (received) {
        .text => |text| text.len,
        .binary => |bytes| bytes.len,
    };
    return received;
}

pub fn receiveOptional(_: *Vu, session: *Session) Error!?Session.Message {
    const socket = try liveSocket(session);
    const message = socket.read() catch |err| return mapReadError(session, socket, err);
    const received = message orelse {
        session.retire();
        return null;
    };
    session.shard.websocket.messages_received += 1;
    session.shard.websocket.payload_bytes_received += switch (received) {
        .text => |text| text.len,
        .binary => |bytes| bytes.len,
    };
    return received;
}

pub fn ping(_: *Vu, session: *Session, data: []const u8) Error!void {
    if (data.len > 125) return error.WsResourceLimit;
    const socket = try liveSocket(session);
    socket.writePing(data) catch return mapWriteError(socket);
    session.shard.websocket.pings_sent += 1;
}

pub fn close(_: *Vu, session: *Session) Error!void {
    if (!session.online) return;
    const socket = session.inner orelse {
        session.retire();
        return;
    };
    var live = socket;
    live.close(.normal, "") catch return mapWriteError(&live);
    session.inner = live;
    session.retire();
}

pub fn reconnect(
    vu: *Vu,
    session: *Session,
    options: ConnectOptions,
    policy: ReconnectPolicy,
) Error!void {
    try policy.validate();
    if (policy.max_attempts == 0) return;

    session.deinit();
    var delay_ns = policy.initial_delay.toNanoseconds();
    const max_delay_ns = policy.max_delay.toNanoseconds();
    var last_error: Error = error.WsProtocolFailed;
    var attempt: u8 = 0;
    while (attempt < policy.max_attempts) : (attempt += 1) {
        zio.sleep(.fromNanoseconds(delay_ns)) catch {
            vu.shard.websocket.reconnect_failed += 1;
            return error.Canceled;
        };
        vu.shard.websocket.reconnect_attempts += 1;
        const replacement = connect(vu, options) catch |err| {
            if (err == error.Canceled) {
                vu.shard.websocket.reconnect_failed += 1;
                return error.Canceled;
            }
            last_error = err;
            delay_ns = @min(delay_ns *| 2, max_delay_ns);
            continue;
        };
        session.* = replacement;
        vu.shard.websocket.reconnect_succeeded += 1;
        return;
    }

    vu.shard.websocket.reconnect_failed += 1;
    return last_error;
}

fn liveSocket(session: *Session) Error!*http.TlsClient.WebSocket {
    if (!session.online) return error.WsRemoteClosed;
    return if (session.inner) |*socket| socket else error.WsRemoteClosed;
}

fn mapReadError(session: *Session, socket: *const http.TlsClient.WebSocket, err: anyerror) Error {
    const mapped: Error = switch (err) {
        error.MessageTooLarge => error.WsResourceLimit,
        error.ReadFailed => if (socket.lastReadCanceled())
            error.Canceled
        else if (socket.lastReadTimedOut())
            error.WsTimeout
        else
            error.WsProtocolFailed,
        error.WriteFailed => if (socket.lastWriteCanceled())
            error.Canceled
        else if (socket.lastWriteTimedOut())
            error.WsTimeout
        else
            error.WsProtocolFailed,
        else => error.WsProtocolFailed,
    };
    if (mapped != error.WsTimeout and mapped != error.Canceled) session.retire();
    return mapped;
}

fn mapWriteError(socket: *const http.TlsClient.WebSocket) Error {
    if (socket.lastWriteCanceled()) return error.Canceled;
    return if (socket.lastWriteTimedOut()) error.WsTimeout else error.WsProtocolFailed;
}
