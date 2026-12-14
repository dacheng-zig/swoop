//! Native HTTP/1.1 & HTTPS load-testing client built directly on Zig `std.http`
//! codecs and `swoop.transport` (zero third-party HTTP dependencies).
//!
//! Design highlights:
//! - Lock-free per-VU LIFO keep-alive connection pool (zero mutex contention)
//! - Lazily allocated per-VU `head_buf` (zero cost for non-HTTP VUs, zero
//!   per-request head allocations in steady state, safe fallback for concurrent
//!   responses)
//! - Explicit `BodyState` state machine preventing dirty keep-alive returns on
//!   OOM, size limits, or mid-body read failures
//! - Load-testing auditability: no transparent retries, no redirect following
//! - Built-in response assertions, bounded body reads, strongly-typed Zig JSON
//!   (`readJson(T)`), and dynamic JSON path queries (`readJsonDocument`)

const std = @import("std");
const zio = @import("zio");
const limits = @import("limits.zig");
const target_mod = @import("target.zig");
const telemetry = @import("telemetry.zig");
const transport = @import("transport.zig");

pub const Method = std.http.Method;
pub const Header = std.http.Header;
pub const Scheme = transport.Scheme;
pub const Origin = transport.Origin;
pub const Target = target_mod.Http;
pub const Timeouts = transport.Timeouts;

pub const head_buf_len: usize = 16 * 1024;
pub const default_json_body_bytes = limits.default_json_body_bytes;
pub const max_inspected_body_bytes = limits.max_inspected_body_bytes;

pub const Body = union(enum) {
    none,
    bytes: []const u8,
};

pub const PoolStats = struct {
    created: u64 = 0,
    reused: u64 = 0,
};

pub const RequestSpec = struct {
    method: Method = .GET,
    origin: Origin,
    target: []const u8 = "/",
    extra_headers: []const Header = &.{},
    body: Body = .none,
    timeouts: Timeouts = .{},
};

pub const UrlRequestSpec = struct {
    method: Method = .GET,
    url: []const u8,
    extra_headers: []const Header = &.{},
    body: Body = .none,
    timeouts: Timeouts = .{},
};

pub const WebSocketUpgradeSpec = struct {
    origin: Origin,
    target: []const u8 = "/",
    extra_headers: []const Header = &.{},
    subprotocol: ?[]const u8 = null,
    timeouts: Timeouts = .{},
};

pub const CheckError = error{
    UnexpectedStatus,
    MissingHeader,
    UnexpectedHeader,
    UnexpectedBody,
    MissingBodySubstring,
};

pub const JsonAccessError = error{
    MissingJsonPath,
    UnexpectedJsonType,
};

pub const RequestError = error{
    Canceled,
    HttpDnsFailed,
    HttpConnectFailed,
    HttpTlsFailed,
    HttpTimeout,
    HttpProtocolFailed,
    HttpResourceLimit,
};

pub const BodyReadError = RequestError || error{
    InvalidBodyLimit,
    ResponseBodyAlreadyConsumed,
};

pub const JsonReadError = BodyReadError || error{InvalidJson};

pub const PathSegment = union(enum) {
    field: []const u8,
    index: usize,
};

pub const OwnedBody = struct {
    allocator: std.mem.Allocator,
    storage: []u8,
    len: usize,

    pub fn bytes(self: *const OwnedBody) []const u8 {
        return self.storage[0..self.len];
    }

    pub fn expectEqual(self: *const OwnedBody, expected: []const u8) CheckError!void {
        if (!std.mem.eql(u8, self.bytes(), expected)) return error.UnexpectedBody;
    }

    pub fn expectContains(self: *const OwnedBody, needle: []const u8) CheckError!void {
        if (std.mem.indexOf(u8, self.bytes(), needle) == null) return error.MissingBodySubstring;
    }

    pub fn deinit(self: *OwnedBody) void {
        self.allocator.free(self.storage);
        self.* = undefined;
    }
};

/// Owns both the bounded response bytes and the parsed typed Zig value so
/// borrowed string slices remain valid after `Response.deinit()`.
pub fn ParsedJson(comptime T: type) type {
    return struct {
        body: OwnedBody,
        parsed: std.json.Parsed(T),

        const Self = @This();

        pub fn value(self: *const Self) *const T {
            return &self.parsed.value;
        }

        pub fn bytes(self: *const Self) []const u8 {
            return self.body.bytes();
        }

        pub fn deinit(self: *Self) void {
            self.parsed.deinit();
            self.body.deinit();
            self.* = undefined;
        }
    };
}

/// Dynamic JSON document backed by an owned response body with typed path accessors.
pub const JsonDocument = struct {
    body: OwnedBody,
    parsed: std.json.Parsed(std.json.Value),

    pub fn deinit(self: *JsonDocument) void {
        self.parsed.deinit();
        self.body.deinit();
        self.* = undefined;
    }

    pub fn bytes(self: *const JsonDocument) []const u8 {
        return self.body.bytes();
    }

    pub fn value(self: *const JsonDocument, path: []const PathSegment) JsonAccessError!*const std.json.Value {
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

    pub fn string(self: *const JsonDocument, path: []const PathSegment) JsonAccessError![]const u8 {
        return switch ((try self.value(path)).*) {
            .string => |v| v,
            else => error.UnexpectedJsonType,
        };
    }

    pub fn integer(self: *const JsonDocument, path: []const PathSegment) JsonAccessError!i64 {
        return switch ((try self.value(path)).*) {
            .integer => |v| v,
            else => error.UnexpectedJsonType,
        };
    }

    pub fn float(self: *const JsonDocument, path: []const PathSegment) JsonAccessError!f64 {
        return switch ((try self.value(path)).*) {
            .float => |v| v,
            else => error.UnexpectedJsonType,
        };
    }

    pub fn boolean(self: *const JsonDocument, path: []const PathSegment) JsonAccessError!bool {
        return switch ((try self.value(path)).*) {
            .bool => |v| v,
            else => error.UnexpectedJsonType,
        };
    }
};

/// Normalizes transport/codec failures at the HTTP boundary using `transport.classifyError`.
pub fn mapRequestError(err: anyerror) RequestError {
    if (err == error.HttpHeadersOversize) return error.HttpResourceLimit;
    return switch (transport.classifyError(err)) {
        .canceled => error.Canceled,
        .dns => error.HttpDnsFailed,
        .connect => error.HttpConnectFailed,
        .tls => error.HttpTlsFailed,
        .timeout => error.HttpTimeout,
        .resource_limit => error.HttpResourceLimit,
        .remote_closed, .protocol => error.HttpProtocolFailed,
    };
}

/// Maps HTTP, check, and JSON errors owned by this module to telemetry taxonomy.
pub fn classifyError(err: anyerror) ?telemetry.ErrorCode {
    return switch (err) {
        error.UnexpectedStatus,
        error.MissingHeader,
        error.UnexpectedHeader,
        error.UnexpectedBody,
        error.MissingBodySubstring,
        error.InvalidJson,
        error.MissingJsonPath,
        error.UnexpectedJsonType,
        => .check,
        error.HttpTimeout => .timeout,
        error.HttpDnsFailed => .dns,
        error.HttpConnectFailed => .connect,
        error.HttpTlsFailed => .tls,
        error.HttpResourceLimit => .resource_limit,
        error.HttpProtocolFailed => .protocol,
        else => null,
    };
}

fn captureErrorForShard(shard: ?*telemetry.Shard, cause: anyerror) RequestError {
    const mapped = mapRequestError(cause);
    if (shard) |s| s.noteErrorCause(mapped, cause);
    return mapped;
}

const OriginKey = struct {
    scheme: transport.Scheme,
    port: u16,
    host_buf: [256]u8 = undefined,
    host_len: u16,

    fn fromOrigin(origin: Origin) ?OriginKey {
        if (origin.host.len > 256) return null;
        var key: OriginKey = .{
            .scheme = origin.scheme,
            .port = origin.port,
            .host_len = @intCast(origin.host.len),
        };
        @memcpy(key.host_buf[0..origin.host.len], origin.host);
        return key;
    }

    fn matches(self: *const OriginKey, origin: Origin) bool {
        return self.scheme == origin.scheme and
            self.port == origin.port and
            self.host_len == origin.host.len and
            std.mem.eql(u8, self.host_buf[0..self.host_len], origin.host);
    }
};

const IdleEntry = struct {
    key: OriginKey,
    conn: transport.Connection,
};

const ws_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

/// Stateless RFC 6455 HTTP/1.1 Upgrade handshake over `transport.Context`.
/// Does not depend on `http.Client` pool state and allocates no `head_buf`.
pub fn upgradeWebSocket(
    context: *transport.Context,
    shard: ?*telemetry.Shard,
    spec: WebSocketUpgradeSpec,
) RequestError!transport.Connection {
    if (shard) |s| s.clearErrorCause();
    validateRequestWireFields(spec.origin, spec.target, spec.extra_headers) catch |err|
        return captureErrorForShard(shard, err);
    if (spec.subprotocol) |proto| {
        if (containsCrLf(proto)) return captureErrorForShard(shard, error.InvalidHeaderValue);
    }

    const conn = transport.Connection.connect(
        context.allocator,
        context.io,
        context.verification(),
        spec.origin,
        spec.timeouts.connect,
        shard,
    ) catch |err| return captureErrorForShard(shard, err);
    errdefer conn.close();

    var key_raw: [16]u8 = undefined;
    std.Io.randomSecure(context.io, &key_raw) catch |err|
        return captureErrorForShard(shard, err);
    var key_b64: [std.base64.standard.Encoder.calcSize(16)]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&key_b64, &key_raw);

    var expected_accept: [std.base64.standard.Encoder.calcSize(20)]u8 = undefined;
    computeWebSocketAccept(&key_b64, &expected_accept);

    conn.clearErrors();
    conn.setWriteTimeout(spec.timeouts.write);
    writeWebSocketUpgrade(conn, spec, &key_b64) catch |err| {
        return captureErrorForShard(shard, conn.lastWriteError() orelse err);
    };

    conn.setReadTimeout(spec.timeouts.read);
    var http_reader: std.http.Reader = .{
        .in = conn.reader(),
        .interface = undefined,
        .state = .ready,
        .max_head_len = head_buf_len,
        .side = .response,
    };
    const head_bytes = http_reader.receiveHead() catch |err| {
        return captureErrorForShard(shard, conn.lastReadError() orelse err);
    };
    const parsed = std.http.Client.Response.Head.parse(head_bytes) catch |err|
        return captureErrorForShard(shard, err);

    if (@backingInt(parsed.status) != 101) return captureErrorForShard(shard, error.InvalidUpgradeStatus);
    validateWebSocketUpgradeHeaders(parsed.bytes, &expected_accept, spec.subprotocol) catch |err|
        return captureErrorForShard(shard, err);

    conn.setReadTimeout(.none);
    conn.setWriteTimeout(.none);
    return conn;
}

/// Per-VU HTTP/1.1 & HTTPS client with a lock-free LIFO keep-alive pool.
pub const Client = struct {
    const max_idle_connections = 16;
    const max_interim_heads = 8;

    context: *transport.Context,
    shard: ?*telemetry.Shard,
    idle: std.ArrayList(IdleEntry) = .empty,
    stats: PoolStats = .{},
    head_buf: ?*[head_buf_len]u8 = null,
    head_buf_in_use: bool = false,

    const BodyState = enum {
        none_unread,
        none_consumed,
        unread,
        consumed,
        failed,
    };

    const ClaimResult = enum { none, has_body };

    pub const Response = struct {
        client: *Client,
        origin_key: ?OriginKey,
        conn: ?transport.Connection,
        head_buf: *[head_buf_len]u8,
        head_buf_owned: bool,
        http_reader: std.http.Reader,
        head: std.http.Client.Response.Head,
        body_state: BodyState,
        keep_alive_eligible: bool,

        pub fn status(self: *const Response) u16 {
            return @backingInt(self.head.status);
        }

        pub fn header(self: *const Response, name: []const u8) ?[]const u8 {
            var it = std.http.HeaderIterator.init(self.head.bytes);
            while (it.next()) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
            }
            return null;
        }

        pub fn expectStatus(self: *const Response, expected: u16) CheckError!void {
            if (self.status() != expected) return error.UnexpectedStatus;
        }

        pub fn expectHeader(self: *const Response, name: []const u8, expected: []const u8) CheckError!void {
            const actual = self.header(name) orelse return error.MissingHeader;
            if (!std.mem.eql(u8, actual, expected)) return error.UnexpectedHeader;
        }

        /// Fully consumes and discards the response body so the keep-alive
        /// connection can be returned cleanly to the pool.
        pub fn drain(self: *Response) BodyReadError!u64 {
            if ((try self.claimBody()) == .none) return 0;

            var transfer_buf: [4096]u8 = undefined;
            const body_reader = self.http_reader.bodyReader(
                &transfer_buf,
                self.head.transfer_encoding,
                self.head.content_length,
            );
            const drained = body_reader.discardRemaining() catch |err| {
                return self.captureBodyError(err);
            };
            self.body_state = .consumed;
            return drained;
        }

        /// Reads the response body once into caller-provided `dest` buffer with zero heap allocations.
        pub fn readBodyInto(self: *Response, dest: []u8) BodyReadError![]u8 {
            if (dest.len > limits.max_inspected_body_bytes) return error.InvalidBodyLimit;
            if ((try self.claimBody()) == .none) return dest[0..0];

            if (self.head.content_length) |expected_len| {
                if (expected_len > dest.len) return error.HttpResourceLimit;
            }

            var transfer_buf: [4096]u8 = undefined;
            const body_reader = self.http_reader.bodyReader(
                &transfer_buf,
                self.head.transfer_encoding,
                self.head.content_length,
            );
            var writer: std.Io.Writer = .fixed(dest);
            _ = body_reader.streamRemaining(&writer) catch |err| {
                return switch (err) {
                    error.ReadFailed => self.captureBodyError(err),
                    error.WriteFailed => error.HttpResourceLimit,
                };
            };
            self.body_state = .consumed;
            return dest[0..writer.buffered().len];
        }

        /// Reads the response body once into bounded, caller-owned storage.
        /// Uses exact sizing when `Content-Length` is known and lazy growth for
        /// chunked/close-delimited bodies without a redundant shrink-copy.
        pub fn readBody(self: *Response, max_decoded_bytes: usize) BodyReadError!OwnedBody {
            if (max_decoded_bytes > limits.max_inspected_body_bytes) return error.InvalidBodyLimit;
            const allocator = self.client.context.allocator;
            if ((try self.claimBody()) == .none) {
                return .{ .allocator = allocator, .storage = &.{}, .len = 0 };
            }

            if (self.head.content_length) |cl| {
                if (cl > max_decoded_bytes) return error.HttpResourceLimit;
                const exact_len: usize = @intCast(cl);
                const storage = allocator.alloc(u8, exact_len) catch
                    return error.HttpResourceLimit;
                errdefer allocator.free(storage);

                var transfer_buf: [4096]u8 = undefined;
                const body_reader = self.http_reader.bodyReader(
                    &transfer_buf,
                    self.head.transfer_encoding,
                    self.head.content_length,
                );
                body_reader.readSliceAll(storage) catch |err| {
                    return self.captureBodyError(err);
                };
                self.body_state = .consumed;
                return .{ .allocator = allocator, .storage = storage, .len = exact_len };
            }

            var transfer_buf: [4096]u8 = undefined;
            const body_reader = self.http_reader.bodyReader(
                &transfer_buf,
                self.head.transfer_encoding,
                self.head.content_length,
            );
            var list: std.ArrayList(u8) = .empty;
            errdefer list.deinit(allocator);

            while (true) {
                const remaining = max_decoded_bytes - list.items.len;
                if (remaining == 0) {
                    _ = body_reader.takeByte() catch |err| switch (err) {
                        error.EndOfStream => break,
                        error.ReadFailed => return self.captureBodyError(err),
                    };
                    return error.HttpResourceLimit;
                }
                const want = @min(remaining, 4096);
                list.ensureUnusedCapacity(allocator, want) catch return error.HttpResourceLimit;
                const spare = list.unusedCapacitySlice();
                const cap = @min(spare.len, remaining);
                const n = body_reader.readSliceShort(spare[0..cap]) catch |err|
                    return self.captureBodyError(err);
                list.items.len += n;
                if (n < cap) break;
            }
            const len = list.items.len;
            const storage = list.allocatedSlice();
            self.body_state = .consumed;
            return .{ .allocator = allocator, .storage = storage, .len = len };
        }

        /// Reads and parses the response body into a strongly-typed Zig value.
        pub fn readJson(self: *Response, comptime T: type, max_bytes: usize) JsonReadError!ParsedJson(T) {
            var body = try self.readBody(max_bytes);
            errdefer body.deinit();

            const parsed = std.json.parseFromSlice(T, self.client.context.allocator, body.bytes(), .{
                .ignore_unknown_fields = true,
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.HttpResourceLimit,
                else => return error.InvalidJson,
            };
            return .{ .body = body, .parsed = parsed };
        }

        /// Reads and parses the response body into a dynamic JSON document.
        pub fn readJsonDocument(self: *Response, max_bytes: usize) JsonReadError!JsonDocument {
            var body = try self.readBody(max_bytes);
            errdefer body.deinit();

            const parsed = std.json.parseFromSlice(
                std.json.Value,
                self.client.context.allocator,
                body.bytes(),
                .{},
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.HttpResourceLimit,
                else => return error.InvalidJson,
            };
            return .{ .body = body, .parsed = parsed };
        }

        pub fn deinit(self: *Response) void {
            const conn = self.conn orelse return;
            self.conn = null;
            self.client.releaseHeadBuf(self.head_buf, self.head_buf_owned);

            const body_clean = switch (self.body_state) {
                .none_unread, .none_consumed, .consumed => true,
                .unread, .failed => false,
            };
            const reusable = body_clean and
                self.keep_alive_eligible and
                self.http_reader.body_err == null;
            if (reusable) {
                if (self.origin_key) |key| {
                    conn.setReadTimeout(.none);
                    conn.setWriteTimeout(.none);
                    self.client.checkin(key, conn);
                } else {
                    conn.close();
                }
            } else {
                conn.close();
            }
            self.* = undefined;
        }

        /// Pessimistically marks `.unread` bodies as `.failed` until reading
        /// completes, guaranteeing partial reads or OOM never return dirty
        /// connections to the keep-alive pool.
        fn claimBody(self: *Response) error{ResponseBodyAlreadyConsumed}!ClaimResult {
            return switch (self.body_state) {
                .none_unread => {
                    self.body_state = .none_consumed;
                    return .none;
                },
                .unread => {
                    self.body_state = .failed;
                    return .has_body;
                },
                .none_consumed, .consumed, .failed => error.ResponseBodyAlreadyConsumed,
            };
        }

        fn captureBodyError(self: *Response, err: anyerror) RequestError {
            const cause: anyerror = if (self.http_reader.body_err) |body_err|
                body_err
            else if (self.conn) |conn|
                conn.lastReadError() orelse err
            else
                err;
            return self.client.captureError(cause);
        }
    };

    pub fn init(context: *transport.Context, shard: ?*telemetry.Shard) Client {
        return .{
            .context = context,
            .shard = shard,
        };
    }

    pub fn deinit(self: *Client) void {
        for (self.idle.items) |entry| entry.conn.close();
        self.idle.deinit(self.context.allocator);
        if (self.head_buf) |buf| self.context.allocator.destroy(buf);
        self.* = undefined;
    }

    pub fn idleCount(self: *const Client) usize {
        return self.idle.items.len;
    }

    pub fn clearLastErrorCause(self: *Client) void {
        if (self.shard) |shard| shard.clearErrorCause();
    }

    pub fn poolStats(self: *const Client) PoolStats {
        return self.stats;
    }

    pub fn get(self: *Client, origin: Origin, request_target: []const u8) RequestError!Response {
        return self.request(.{ .method = .GET, .origin = origin, .target = request_target });
    }

    pub fn head(self: *Client, origin: Origin, request_target: []const u8) RequestError!Response {
        return self.request(.{ .method = .HEAD, .origin = origin, .target = request_target });
    }

    pub fn post(self: *Client, origin: Origin, request_target: []const u8, body: []const u8) RequestError!Response {
        return self.request(.{
            .method = .POST,
            .origin = origin,
            .target = request_target,
            .body = .{ .bytes = body },
        });
    }

    pub fn getUrl(self: *Client, url: []const u8) RequestError!Response {
        return self.requestUrl(.{ .method = .GET, .url = url });
    }

    pub fn headUrl(self: *Client, url: []const u8) RequestError!Response {
        return self.requestUrl(.{ .method = .HEAD, .url = url });
    }

    pub fn postUrl(self: *Client, url: []const u8, body: []const u8) RequestError!Response {
        return self.requestUrl(.{ .method = .POST, .url = url, .body = .{ .bytes = body } });
    }

    pub fn requestUrl(self: *Client, spec: UrlRequestSpec) RequestError!Response {
        const parsed = Target.parse(spec.url) catch |err| return self.captureError(err);
        return self.request(.{
            .method = spec.method,
            .origin = parsed.origin(),
            .target = parsed.request_target,
            .extra_headers = spec.extra_headers,
            .body = spec.body,
            .timeouts = spec.timeouts,
        });
    }

    pub fn request(self: *Client, spec: RequestSpec) RequestError!Response {
        self.clearLastErrorCause();
        validateRequestWireFields(spec.origin, spec.target, spec.extra_headers) catch |err|
            return self.captureError(err);

        const head_lease = self.acquireHeadBuf() catch |err|
            return self.captureError(err);
        errdefer self.releaseHeadBuf(head_lease.buf, head_lease.owned);

        const conn = self.checkout(spec.origin, spec.timeouts.connect) catch |err|
            return self.captureError(err);
        errdefer conn.close();

        conn.clearErrors();
        conn.setWriteTimeout(spec.timeouts.write);
        writeRequest(conn, spec) catch |err| {
            return self.captureError(conn.lastWriteError() orelse err);
        };

        conn.setReadTimeout(spec.timeouts.read);
        var http_reader: std.http.Reader = .{
            .in = conn.reader(),
            .interface = undefined,
            .state = .ready,
            .max_head_len = head_buf_len,
            .side = .response,
        };
        const parsed_head = readFinalHead(head_lease.buf, &http_reader) catch |err| {
            return self.captureError(conn.lastReadError() orelse err);
        };

        const status_code: u16 = @backingInt(parsed_head.status);
        const has_body = responseHasBody(spec.method, status_code, parsed_head.content_length);
        const close_delimited = has_body and
            parsed_head.transfer_encoding == .none and
            parsed_head.content_length == null;
        const keep_alive_eligible = parsed_head.keep_alive and
            !requestsConnectionClose(spec.extra_headers) and
            !close_delimited and
            status_code != 101;

        return .{
            .client = self,
            .origin_key = if (keep_alive_eligible) OriginKey.fromOrigin(spec.origin) else null,
            .conn = conn,
            .head_buf = head_lease.buf,
            .head_buf_owned = head_lease.owned,
            .http_reader = http_reader,
            .head = parsed_head,
            .body_state = if (has_body) .unread else .none_unread,
            .keep_alive_eligible = keep_alive_eligible,
        };
    }

    const HeadLease = struct {
        buf: *[head_buf_len]u8,
        owned: bool,
    };

    fn acquireHeadBuf(self: *Client) !HeadLease {
        if (!self.head_buf_in_use) {
            const buf = self.head_buf orelse blk: {
                const allocated = try self.context.allocator.create([head_buf_len]u8);
                self.head_buf = allocated;
                break :blk allocated;
            };
            self.head_buf_in_use = true;
            return .{ .buf = buf, .owned = false };
        }
        const temp = try self.context.allocator.create([head_buf_len]u8);
        return .{ .buf = temp, .owned = true };
    }

    fn releaseHeadBuf(self: *Client, buf: *[head_buf_len]u8, owned: bool) void {
        if (owned) {
            self.context.allocator.destroy(buf);
        } else {
            self.head_buf_in_use = false;
        }
    }

    fn checkout(self: *Client, origin: Origin, connect_timeout: zio.Timeout) !transport.Connection {
        var idx = self.idle.items.len;
        while (idx > 0) {
            idx -= 1;
            if (self.idle.items[idx].key.matches(origin)) {
                const entry = self.idle.orderedRemove(idx);
                self.stats.reused += 1;
                return entry.conn;
            }
        }

        const conn = try transport.Connection.connect(
            self.context.allocator,
            self.context.io,
            self.context.verification(),
            origin,
            connect_timeout,
            self.shard,
        );
        self.stats.created += 1;
        return conn;
    }

    fn checkin(self: *Client, key: OriginKey, conn: transport.Connection) void {
        if (self.idle.items.len == max_idle_connections) {
            const oldest = self.idle.orderedRemove(0);
            oldest.conn.close();
        }
        self.idle.append(self.context.allocator, .{
            .key = key,
            .conn = conn,
        }) catch {
            conn.close();
        };
    }

    fn captureError(self: *Client, cause: anyerror) RequestError {
        return captureErrorForShard(self.shard, cause);
    }
};

fn containsCrLf(bytes: []const u8) bool {
    return std.mem.indexOfAny(u8, bytes, "\r\n") != null;
}

fn validateRequestWireFields(origin: Origin, request_target: []const u8, extra_headers: []const Header) !void {
    if (!target_mod.isValidHost(origin.host) or origin.port == 0) {
        return error.InvalidOrigin;
    }
    if (!target_mod.isValidRequestTarget(request_target)) {
        return error.InvalidRequestTarget;
    }
    for (extra_headers) |h| {
        if (h.name.len == 0 or containsCrLf(h.name) or std.mem.indexOfScalar(u8, h.name, ':') != null) {
            return error.InvalidHeaderName;
        }
        if (containsCrLf(h.value)) return error.InvalidHeaderValue;
    }
}

fn requestsConnectionClose(headers: []const Header) bool {
    for (headers) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, "connection")) continue;
        var tokens = std.mem.splitScalar(u8, h.value, ',');
        while (tokens.next()) |tok| {
            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, tok, " \t"), "close")) return true;
        }
    }
    return false;
}

fn writeRequestTarget(writer: *std.Io.Writer, target_str: []const u8) std.Io.Writer.Error!void {
    if (target_str.len == 0) {
        try writer.writeByte('/');
    } else if (target_str[0] == '?') {
        try writer.writeByte('/');
        try writer.writeAll(target_str);
    } else {
        try writer.writeAll(target_str);
    }
}

fn writeHostHeader(writer: *std.Io.Writer, origin: Origin) std.Io.Writer.Error!void {
    const is_ipv6 = std.mem.indexOfScalar(u8, origin.host, ':') != null;
    const omit_port = origin.port == Origin.defaultPort(origin.scheme);
    try writer.writeAll("Host: ");
    if (is_ipv6) try writer.writeByte('[');
    try writer.writeAll(origin.host);
    if (is_ipv6) try writer.writeByte(']');
    if (!omit_port) try writer.print(":{d}", .{origin.port});
    try writer.writeAll("\r\n");
}

fn hasHeaderIgnoreCase(headers: []const Header, name: []const u8) bool {
    for (headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, name)) return true;
    }
    return false;
}

fn writeRequest(conn: transport.Connection, spec: RequestSpec) std.Io.Writer.Error!void {
    const w = conn.writer();
    try w.print("{s} ", .{@tagName(spec.method)});
    try writeRequestTarget(w, spec.target);
    try w.writeAll(" HTTP/1.1\r\n");

    const has_extra = spec.extra_headers.len != 0;
    if (!has_extra or !hasHeaderIgnoreCase(spec.extra_headers, "host")) {
        try writeHostHeader(w, spec.origin);
    }
    if (!has_extra or !hasHeaderIgnoreCase(spec.extra_headers, "connection")) {
        try w.writeAll("Connection: keep-alive\r\n");
    }

    const body_bytes: []const u8 = switch (spec.body) {
        .none => &.{},
        .bytes => |b| b,
    };
    const needs_content_length = body_bytes.len > 0 or
        spec.method == .POST or spec.method == .PUT or spec.method == .PATCH;
    if (needs_content_length and (!has_extra or !hasHeaderIgnoreCase(spec.extra_headers, "content-length"))) {
        try w.print("Content-Length: {d}\r\n", .{body_bytes.len});
    }

    for (spec.extra_headers) |h| {
        try w.print("{s}: {s}\r\n", .{ h.name, h.value });
    }
    try w.writeAll("\r\n");
    if (body_bytes.len > 0) try w.writeAll(body_bytes);
    try conn.flush();
}

fn writeWebSocketUpgrade(
    conn: transport.Connection,
    spec: WebSocketUpgradeSpec,
    key_b64: []const u8,
) std.Io.Writer.Error!void {
    const w = conn.writer();
    try w.writeAll("GET ");
    try writeRequestTarget(w, spec.target);
    try w.writeAll(" HTTP/1.1\r\n");
    if (!hasHeaderIgnoreCase(spec.extra_headers, "host")) {
        try writeHostHeader(w, spec.origin);
    }
    try w.writeAll("Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n");
    try w.print("Sec-WebSocket-Key: {s}\r\n", .{key_b64});
    if (spec.subprotocol) |proto| {
        try w.print("Sec-WebSocket-Protocol: {s}\r\n", .{proto});
    }
    for (spec.extra_headers) |h| {
        try w.print("{s}: {s}\r\n", .{ h.name, h.value });
    }
    try w.writeAll("\r\n");
    try conn.flush();
}

fn readFinalHead(
    head_buf: *[head_buf_len]u8,
    http_reader: *std.http.Reader,
) !std.http.Client.Response.Head {
    var attempts: usize = 0;
    while (attempts < Client.max_interim_heads) : (attempts += 1) {
        const raw_head = try http_reader.receiveHead();
        @memcpy(head_buf[0..raw_head.len], raw_head);
        const parsed = try std.http.Client.Response.Head.parse(head_buf[0..raw_head.len]);
        const code: u16 = @backingInt(parsed.status);
        if (code >= 100 and code < 200 and code != 101) {
            http_reader.state = .ready;
            continue;
        }
        return parsed;
    }
    return error.TooManyInformationalResponses;
}

fn responseHasBody(method: Method, status: u16, content_length: ?u64) bool {
    if (method == .HEAD) return false;
    if (status < 200 or status == 204 or status == 304) return false;
    if (content_length) |len| if (len == 0) return false;
    return true;
}

pub fn computeWebSocketAccept(key_b64: []const u8, out: *[28]u8) void {
    var sha1 = std.crypto.hash.Sha1.init(.{});
    sha1.update(key_b64);
    sha1.update(ws_guid);
    var digest: [20]u8 = undefined;
    sha1.final(&digest);
    _ = std.base64.standard.Encoder.encode(out, &digest);
}

fn validateWebSocketUpgradeHeaders(
    head_bytes: []const u8,
    expected_accept: []const u8,
    expected_subprotocol: ?[]const u8,
) !void {
    var saw_upgrade = false;
    var saw_connection = false;
    var saw_accept = false;
    var saw_subprotocol = expected_subprotocol == null;

    var it = std.http.HeaderIterator.init(head_bytes);
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "upgrade")) {
            if (std.ascii.eqlIgnoreCase(h.value, "websocket")) saw_upgrade = true;
        } else if (std.ascii.eqlIgnoreCase(h.name, "connection")) {
            var tokens = std.mem.splitScalar(u8, h.value, ',');
            while (tokens.next()) |tok| {
                if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, tok, " \t"), "upgrade")) {
                    saw_connection = true;
                }
            }
        } else if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-accept")) {
            if (std.mem.eql(u8, h.value, expected_accept)) saw_accept = true;
        } else if (expected_subprotocol) |expected| {
            if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-protocol") and
                std.mem.eql(u8, h.value, expected))
            {
                saw_subprotocol = true;
            }
        }
    }

    if (!saw_upgrade or !saw_connection or !saw_accept or !saw_subprotocol) {
        return error.InvalidWebSocketHandshake;
    }
}

test "mapRequestError classifies DNS, connect, TLS, timeout, and resource errors" {
    try std.testing.expectEqual(error.HttpTlsFailed, mapRequestError(error.TlsCertificateNotVerified));
    try std.testing.expectEqual(error.HttpTlsFailed, mapRequestError(error.CertificateHostMismatch));
    try std.testing.expectEqual(error.HttpConnectFailed, mapRequestError(error.AddressUnavailable));
    try std.testing.expectEqual(error.HttpConnectFailed, mapRequestError(error.AddressInUse));
    try std.testing.expectEqual(error.HttpConnectFailed, mapRequestError(error.SystemResources));
    try std.testing.expectEqual(error.HttpTimeout, mapRequestError(error.Timeout));
    try std.testing.expectEqual(error.HttpResourceLimit, mapRequestError(error.HttpHeadersOversize));
}
