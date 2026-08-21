const std = @import("std");
const talon = @import("talon");
const limits = @import("limits.zig");
const url_target = @import("url_target.zig");

pub const Method = talon.http.client.Method;
pub const Header = talon.http.client.Header;
pub const Body = talon.http.client.Body;
pub const Timeouts = talon.http.client.Timeouts;
pub const Origin = talon.http.client.Origin;

pub const Target = struct {
    pub const Scheme = enum {
        http,
        https,
    };

    pub const ParseError = url_target.ParseError || error{UnsupportedScheme};

    scheme: Scheme,
    host: []const u8,
    port: u16,
    request_target: []const u8,

    /// Returned slices borrow `url`.
    pub fn parse(url: []const u8) ParseError!Target {
        const scheme: Scheme, const prefix: []const u8, const default_port: u16 = if (std.mem.startsWith(u8, url, "http://"))
            .{ .http, "http://", 80 }
        else if (std.mem.startsWith(u8, url, "https://"))
            .{ .https, "https://", 443 }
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

pub const OwnedBody = struct {
    allocator: std.mem.Allocator,
    storage: []u8,
    len: usize,

    pub fn bytes(self: *const OwnedBody) []const u8 {
        return self.storage[0..self.len];
    }

    pub fn bodyAllocator(self: *const OwnedBody) std.mem.Allocator {
        return self.allocator;
    }

    pub fn deinit(self: *OwnedBody) void {
        self.allocator.free(self.storage);
        self.* = undefined;
    }
};

/// Normalizes talon/zio failures at the HTTP adapter boundary so the generic
/// scenario transaction layer never has to infer protocol context from names.
pub fn mapRequestError(err: anyerror) RequestError {
    return switch (err) {
        error.Canceled => error.Canceled,
        error.UnknownHostName,
        error.NameServerFailure,
        error.TemporaryNameServerFailure,
        => error.HttpDnsFailed,
        error.ConnectionRefused,
        error.NetworkUnreachable,
        error.NetworkDown,
        error.AddressInUse,
        error.AddressUnavailable,
        error.AddressFamilyUnsupported,
        error.AccessDenied,
        error.SystemResources,
        => error.HttpConnectFailed,
        error.Timeout => error.HttpTimeout,
        error.OutOfMemory,
        error.ResponseBodyTooLarge,
        error.ResponseTooLarge,
        error.TooManyHeaders,
        => error.HttpResourceLimit,
        else => if (isTlsError(err)) error.HttpTlsFailed else error.HttpProtocolFailed,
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

pub fn Client(comptime Connector: type) type {
    const TalonClient = talon.http.client.Client(Connector);
    return struct {
        inner: TalonClient,
        allocator: std.mem.Allocator,
        last_error: ?CapturedError = null,

        const Self = @This();
        const CapturedError = struct {
            mapped: RequestError,
            cause: anyerror,
        };
        const InnerResponse = TalonClient.Response;
        pub const Response = struct {
            inner: InnerResponse,
            allocator: std.mem.Allocator,
            body_consumed: bool = false,

            pub fn status(self: *const Response) u16 {
                return self.inner.status();
            }

            pub fn header(self: *const Response, name: []const u8) ?[]const u8 {
                return self.inner.header(name);
            }

            /// Fully consumes the response body and surfaces read/protocol
            /// errors before the transaction is counted as successful.
            pub fn finish(self: *Response) BodyReadError!u64 {
                try self.claimBody();
                var buffer: [8192]u8 = undefined;
                var discarding: std.Io.Writer.Discarding = .init(&buffer);
                _ = self.inner.bodyReader().streamRemaining(&discarding.writer) catch |err|
                    return mapRequestError(err);
                return discarding.fullCount();
            }

            /// Reads the decoded body once into caller-owned, fixed-capacity
            /// storage. One extra byte distinguishes an exact-bound body from
            /// an oversized body without allowing the writer to grow.
            pub fn readBody(self: *Response, max_decoded_bytes: usize) BodyReadError!OwnedBody {
                if (max_decoded_bytes > limits.max_inspected_body_bytes) return error.InvalidBodyLimit;
                try self.claimBody();

                const storage = self.allocator.alloc(u8, max_decoded_bytes + 1) catch
                    return error.HttpResourceLimit;
                errdefer self.allocator.free(storage);

                var writer: std.Io.Writer = .fixed(storage);
                _ = self.inner.bodyReader().streamRemaining(&writer) catch |err| switch (err) {
                    error.ReadFailed => return mapRequestError(err),
                    error.WriteFailed => return error.HttpResourceLimit,
                };
                const len = writer.buffered().len;
                if (len > max_decoded_bytes) return error.HttpResourceLimit;
                return .{
                    .allocator = self.allocator,
                    .storage = storage,
                    .len = len,
                };
            }

            fn claimBody(self: *Response) error{ResponseBodyAlreadyConsumed}!void {
                if (self.body_consumed) return error.ResponseBodyAlreadyConsumed;
                self.body_consumed = true;
            }

            pub fn deinit(self: *Response) void {
                self.inner.deinit();
            }
        };
        pub const Options = TalonClient.Options;
        pub const RequestSpec = TalonClient.RequestSpec;
        pub const UrlRequestSpec = TalonClient.UrlRequestSpec;
        pub const WebSocket = TalonClient.WebSocketClient;
        pub const WebSocketSpec = TalonClient.WebSocketSpec;

        pub fn init(allocator: std.mem.Allocator, connector: Connector, options: Options) Self {
            return .{
                .inner = .init(allocator, connector, options),
                .allocator = allocator,
            };
        }

        /// Redirects and transparent retries are disabled so one scenario
        /// request always maps to at most one wire request.
        pub fn initForLoadTesting(allocator: std.mem.Allocator, connector: Connector) Self {
            return init(allocator, connector, .{
                .redirect = .{ .max = 0 },
                .retry = .{ .max_retries = 0 },
                // A load generator should not request encoded representations
                // unless the scenario explicitly needs to measure decoding.
                .decompress = false,
                .default_headers = false,
            });
        }

        pub fn deinit(self: *Self) void {
            self.inner.deinit();
        }

        pub fn clearLastErrorCause(self: *Self) void {
            self.last_error = null;
        }

        pub fn takeLastErrorCause(self: *Self, mapped: anyerror) ?anyerror {
            const captured = self.last_error orelse return null;
            self.last_error = null;
            return if (captured.mapped == mapped) captured.cause else null;
        }

        fn captureError(self: *Self, cause: anyerror) RequestError {
            const mapped = mapRequestError(cause);
            self.last_error = .{ .mapped = mapped, .cause = cause };
            return mapped;
        }

        pub fn get(self: *Self, origin: talon.http.client.Origin, request_target: []const u8) RequestError!Response {
            self.clearLastErrorCause();
            return .{
                .inner = self.inner.get(origin, request_target) catch |err| return self.captureError(err),
                .allocator = self.allocator,
            };
        }

        pub fn request(self: *Self, spec: RequestSpec) RequestError!Response {
            self.clearLastErrorCause();
            return .{
                .inner = self.inner.request(spec) catch |err| return self.captureError(err),
                .allocator = self.allocator,
            };
        }

        pub fn head(self: *Self, origin: talon.http.client.Origin, request_target: []const u8) RequestError!Response {
            return self.request(.{ .method = .HEAD, .origin = origin, .target = request_target });
        }

        pub fn post(
            self: *Self,
            origin: talon.http.client.Origin,
            request_target: []const u8,
            body: []const u8,
        ) RequestError!Response {
            return self.request(.{
                .method = .POST,
                .origin = origin,
                .target = request_target,
                .body = .{ .bytes = body },
            });
        }

        pub fn getUrl(self: *Self, url: []const u8) RequestError!Response {
            self.clearLastErrorCause();
            return .{
                .inner = self.inner.getUrl(url) catch |err| return self.captureError(err),
                .allocator = self.allocator,
            };
        }

        pub fn requestUrl(self: *Self, spec: UrlRequestSpec) RequestError!Response {
            self.clearLastErrorCause();
            return .{
                .inner = self.inner.requestUrl(spec) catch |err| return self.captureError(err),
                .allocator = self.allocator,
            };
        }

        pub fn headUrl(self: *Self, url: []const u8) RequestError!Response {
            return self.requestUrl(.{ .method = .HEAD, .url = url });
        }

        pub fn postUrl(self: *Self, url: []const u8, body: []const u8) RequestError!Response {
            return self.requestUrl(.{ .method = .POST, .url = url, .body = .{ .bytes = body } });
        }

        pub fn webSocket(self: *Self, spec: WebSocketSpec) RequestError!WebSocket {
            self.clearLastErrorCause();
            return self.inner.webSocket(spec) catch |err| return self.captureError(err);
        }

        pub fn poolStats(self: *const Self) talon.http.client.PoolStats {
            return self.inner.poolStats();
        }
    };
}

pub const TcpClient = Client(talon.http.client.TcpConnector);
pub const TlsClient = Client(talon.http.client.TlsConnector);

pub const Environment = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    roots: talon.http.client.RootStore = .{},

    pub fn initSystem(allocator: std.mem.Allocator, io: std.Io) !Environment {
        var environment: Environment = .{
            .allocator = allocator,
            .io = io,
        };
        errdefer environment.deinit();
        try environment.roots.load(allocator, io);
        return environment;
    }

    pub fn deinit(self: *Environment) void {
        self.roots.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn newClient(self: *Environment) TlsClient {
        return .initForLoadTesting(self.allocator, .{
            .gpa = self.allocator,
            .io = self.io,
            .verification = .{ .system = &self.roots },
        });
    }
};
