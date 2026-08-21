const metrics = @import("metrics.zig");
const std = @import("std");
const zio = @import("zio");
const http_mod = @import("http.zig");
const json_mod = @import("json.zig");
const Check = @import("check.zig").Check;

pub const Vu = struct {
    id: u32,
    iteration: u64 = 0,
    shard: *metrics.Shard,
    environment: *http_mod.Environment,
    protocol_state: *metrics.ProtocolState,
    failure_recorded: bool = false,
    prng: std.Random.DefaultPrng,
    http: http_mod.TlsClient,
    check: Check.Context = .{},
    json: json_mod.Context = .{},

    pub fn init(
        environment: *http_mod.Environment,
        protocol_state: *metrics.ProtocolState,
        id: u32,
        shard: *metrics.Shard,
    ) Vu {
        return initSeeded(environment, protocol_state, id, shard, 0);
    }

    pub fn initSeeded(
        environment: *http_mod.Environment,
        protocol_state: *metrics.ProtocolState,
        id: u32,
        shard: *metrics.Shard,
        seed: u64,
    ) Vu {
        return .{
            .id = id,
            .shard = shard,
            .environment = environment,
            .protocol_state = protocol_state,
            .prng = .init(seed),
            .http = environment.newClient(),
        };
    }

    pub fn deinit(self: *Vu) void {
        self.http.deinit();
    }

    pub fn random(self: *Vu) std.Random {
        return self.prng.random();
    }

    pub fn transaction(
        self: *Vu,
        comptime name: []const u8,
        comptime function: anytype,
        args: anytype,
    ) @typeInfo(@TypeOf(function)).@"fn".return_type.? {
        const ReturnType = @typeInfo(@TypeOf(function)).@"fn".return_type.?;
        comptime {
            if (@typeInfo(ReturnType) != .error_union) {
                @compileError("transaction function must return an error union");
            }
        }

        self.http.clearLastErrorCause();
        const started_ns = nowNs();
        const result = @call(.auto, function, .{self} ++ args) catch |err| {
            const source = if (self.http.takeLastErrorCause(err)) |cause| @errorName(cause) else @errorName(err);
            if (err == error.Canceled) {
                self.shard.recordTransactionCanceled(name, source);
            } else {
                self.shard.recordTransactionFailure(name, elapsedUs(started_ns), classifyError(err), source);
            }
            self.failure_recorded = true;
            return err;
        };
        self.http.clearLastErrorCause();
        self.shard.recordTransactionSuccess(name, elapsedUs(started_ns));
        return result;
    }

    fn nowNs() u64 {
        return zio.Timestamp.now(.monotonic).toNanoseconds();
    }

    fn elapsedUs(started_ns: u64) u64 {
        return (nowNs() -| started_ns) / 1000;
    }

    fn classifyError(err: anyerror) metrics.ErrorCode {
        const name = @errorName(err);
        if (err == error.Canceled) return .canceled;
        if (std.mem.eql(u8, name, "UnexpectedStatus") or
            std.mem.eql(u8, name, "MissingHeader") or
            std.mem.eql(u8, name, "UnexpectedHeader") or
            std.mem.eql(u8, name, "UnexpectedBody") or
            std.mem.eql(u8, name, "MissingBodySubstring") or
            std.mem.eql(u8, name, "InvalidJson") or
            std.mem.eql(u8, name, "MissingJsonPath") or
            std.mem.eql(u8, name, "UnexpectedJsonType")) return .check;
        if (err == error.HttpTimeout) return .timeout;
        if (err == error.WsTimeout) return .timeout;
        if (err == error.TcpTimeout) return .timeout;
        if (err == error.HttpDnsFailed) return .dns;
        if (err == error.TcpDnsFailed) return .dns;
        if (err == error.HttpConnectFailed) return .connect;
        if (err == error.TcpConnectFailed) return .connect;
        if (err == error.HttpTlsFailed) return .tls;
        if (err == error.WsRemoteClosed) return .remote_closed;
        if (err == error.TcpRemoteClosed) return .remote_closed;
        if (err == error.HttpResourceLimit) return .resource_limit;
        if (err == error.WsResourceLimit) return .resource_limit;
        if (err == error.TcpResourceLimit) return .resource_limit;
        if (err == error.HttpProtocolFailed) return .protocol;
        if (err == error.WsProtocolFailed) return .protocol;
        if (err == error.TcpProtocolFailed) return .protocol;
        return .scenario;
    }
};
