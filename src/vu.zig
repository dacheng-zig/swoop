//! Virtual User (VU): the scenario-facing execution context providing unified
//! protocol handles (`http`, `connectWs`, `connectWsTarget`, `connectTcp`),
//! deterministic per-VU PRNG, allocator access, and metered transactions.

const std = @import("std");
const zio = @import("zio");
const telemetry = @import("telemetry.zig");
const transport = @import("transport.zig");
const http_mod = @import("http.zig");
const ws_mod = @import("ws.zig");
const tcp_mod = @import("tcp.zig");

pub const TransactionScope = struct {
    vu: *Vu,
    name: []const u8,
    started_ns: u64,
    is_top_level: bool,
    finished: bool = false,

    pub fn succeed(self: *TransactionScope) void {
        if (self.finished) return;
        self.finished = true;
        self.vu._internal.tx_depth -= 1;
        self.vu._internal.shard.clearErrorCause();
        self.vu._internal.last_recorded_error = null;
        self.vu._internal.shard.recordTransactionSuccess(
            self.name,
            Vu.elapsedUs(self.started_ns),
            self.is_top_level,
        );
    }

    pub fn fail(self: *TransactionScope, err: anyerror) void {
        if (!self.finished) {
            self.finished = true;
            self.vu._internal.tx_depth -= 1;
            self.vu.recordTransactionError(self.name, self.started_ns, err, self.is_top_level);
        }
    }

    /// Completes the scope from an error union, preserving the exact error cause
    /// (idiomatic in Zig 0.17 where `errdefer |err|` is unavailable).
    pub fn finish(self: *TransactionScope, result: anytype) @TypeOf(result) {
        if (result) |val| {
            self.succeed();
            return val;
        } else |err| {
            self.fail(err);
            return err;
        }
    }

    /// Safety net: if a scope exits without calling `succeed()` or `fail()`,
    /// records a failure so the attempt is never silently dropped.
    pub fn deinit(self: *TransactionScope) void {
        if (!self.finished) {
            self.finished = true;
            self.vu._internal.tx_depth -= 1;
            self.vu.recordTransactionError(self.name, self.started_ns, error.TransactionAborted, self.is_top_level);
        }
    }
};

pub const Vu = struct {
    const Internal = struct {
        shard: *telemetry.Shard,
        context: *transport.Context,
        protocol_state: *telemetry.ProtocolState,
        prng: std.Random.DefaultPrng,
        tx_depth: u16 = 0,
        last_recorded_error: ?anyerror = null,
    };

    id: u32,
    iteration: u64 = 0,
    http: http_mod.Client,
    _internal: Internal,

    pub fn initSeeded(
        context: *transport.Context,
        protocol_state: *telemetry.ProtocolState,
        id: u32,
        shard: *telemetry.Shard,
        seed: u64,
    ) Vu {
        return .{
            .id = id,
            .http = .init(context, shard),
            ._internal = .{
                .shard = shard,
                .context = context,
                .protocol_state = protocol_state,
                .prng = .init(seed),
            },
        };
    }

    pub fn deinit(self: *Vu) void {
        self.http.deinit();
    }

    pub fn allocator(self: *const Vu) std.mem.Allocator {
        return self._internal.context.allocator;
    }

    pub fn random(self: *Vu) std.Random {
        return self._internal.prng.random();
    }

    pub fn connectWs(self: *Vu, options: ws_mod.ConnectOptions) ws_mod.Error!ws_mod.Session {
        return ws_mod.Session.connect(
            self._internal.context,
            self._internal.shard,
            self._internal.protocol_state,
            options,
        );
    }

    pub fn connectWsTarget(self: *Vu, options: ws_mod.TargetConnectOptions) ws_mod.Error!ws_mod.Session {
        return ws_mod.Session.connectTarget(
            self._internal.context,
            self._internal.shard,
            self._internal.protocol_state,
            options,
        );
    }

    pub fn connectTcp(self: *Vu, options: tcp_mod.ConnectOptions) tcp_mod.Error!tcp_mod.Stream {
        return tcp_mod.Stream.connect(
            self._internal.context.allocator,
            self._internal.shard,
            self._internal.protocol_state,
            options,
        );
    }

    /// Starts an explicit metered transaction scope for inline multi-step flows.
    /// Nested transactions record into `TransactionTable` without double-counting
    /// top-level request counts or global latency histograms.
    pub fn begin(self: *Vu, name: []const u8) TransactionScope {
        self._internal.shard.clearErrorCause();
        self._internal.last_recorded_error = null;
        const is_top_level = self._internal.tx_depth == 0;
        self._internal.tx_depth += 1;
        return .{
            .vu = self,
            .name = name,
            .started_ns = nowNs(),
            .is_top_level = is_top_level,
        };
    }

    /// Runs `function` inside a named metered transaction, classifying errors
    /// automatically. Supports both `fn(*Vu, ...)` and idiomatic struct methods
    /// `fn(ctx, *Vu, ...)` where `args[0]` is `ctx`.
    pub fn transaction(
        self: *Vu,
        comptime name: []const u8,
        comptime function: anytype,
        args: anytype,
    ) @typeInfo(@TypeOf(function)).@"fn".return_type.? {
        const fn_info = @typeInfo(@TypeOf(function)).@"fn";
        const ReturnType = fn_info.return_type.?;
        comptime {
            if (@typeInfo(ReturnType) != .error_union) {
                @compileError("transaction function must return an error union");
            }
            if (fn_info.param_types.len == 0) {
                @compileError("transaction function must accept *swoop.Vu");
            }
        }

        const vu_first = comptime (fn_info.param_types[0] == *Vu or fn_info.param_types[0] == null);
        const vu_second = comptime (!vu_first and fn_info.param_types.len >= 2 and fn_info.param_types[1] == *Vu);
        comptime {
            if (!vu_first and !vu_second) {
                @compileError("transaction function must take *swoop.Vu as its first or second parameter");
            }
        }

        var scope = self.begin(name);
        const result = blk: {
            if (comptime vu_first) {
                break :blk @call(.auto, function, .{self} ++ args) catch |err| {
                    scope.fail(err);
                    return err;
                };
            } else {
                const rest = tailTuple(args);
                break :blk @call(.auto, function, .{ args[0], self } ++ rest) catch |err| {
                    scope.fail(err);
                    return err;
                };
            }
        };
        scope.succeed();
        return result;
    }

    pub fn classifyError(err: anyerror) telemetry.ErrorCode {
        if (err == error.Canceled) return .canceled;
        if (http_mod.classifyError(err)) |code| return code;
        if (ws_mod.classifyError(err)) |code| return code;
        if (tcp_mod.classifyError(err)) |code| return code;
        return .scenario;
    }

    // Internal hooks used by `engine.zig`.
    pub fn resetForStage(self: *Vu, shard: *telemetry.Shard, seed: u64) void {
        self._internal.shard = shard;
        self.http.shard = shard;
        self._internal.prng = .init(seed);
        self._internal.tx_depth = 0;
        self._internal.last_recorded_error = null;
    }

    pub fn resetIterationState(self: *Vu) void {
        self._internal.tx_depth = 0;
        self._internal.last_recorded_error = null;
        self._internal.shard.clearErrorCause();
    }

    pub fn recordUnhandledError(self: *Vu, err: anyerror) bool {
        const already_recorded = self._internal.last_recorded_error != null and
            self._internal.last_recorded_error.? == err;
        self._internal.last_recorded_error = null;
        if (err == error.Canceled) {
            if (!already_recorded) self._internal.shard.recordCanceled();
            return true;
        }
        if (!already_recorded) {
            const source = if (self._internal.shard.takeErrorCause(err)) |cause|
                @errorName(cause)
            else
                @errorName(err);
            self._internal.shard.recordFailure(0, classifyError(err), source);
        }
        return false;
    }

    pub fn shardPtr(self: *Vu) *telemetry.Shard {
        return self._internal.shard;
    }

    pub fn protocolState(self: *const Vu) *telemetry.ProtocolState {
        return self._internal.protocol_state;
    }

    fn recordTransactionError(self: *Vu, name: []const u8, started_ns: u64, err: anyerror, is_top_level: bool) void {
        if (err == error.Canceled) {
            self._internal.shard.clearErrorCause();
            self._internal.shard.recordTransactionCanceled(name, is_top_level);
        } else {
            // Only consume the stashed cause on the outermost transaction so an
            // outer scope wrapping an inner failure retains the root cause.
            const source = if (is_top_level)
                if (self._internal.shard.takeErrorCause(err)) |cause| @errorName(cause) else @errorName(err)
            else
                @errorName(err);
            self._internal.shard.recordTransactionFailure(
                name,
                elapsedUs(started_ns),
                classifyError(err),
                source,
                is_top_level,
            );
        }
        if (is_top_level) self._internal.last_recorded_error = err;
    }

    fn nowNs() u64 {
        return zio.Timestamp.now(.monotonic).toNanoseconds();
    }

    fn elapsedUs(started_ns: u64) u64 {
        return (nowNs() -| started_ns) / 1000;
    }
};

fn tailTuple(tuple: anytype) TailTupleType(@TypeOf(tuple)) {
    const T = @TypeOf(tuple);
    const info = @typeInfo(T).@"struct";
    var out: TailTupleType(T) = undefined;
    inline for (1..info.field_names.len) |i| {
        out[i - 1] = tuple[i];
    }
    return out;
}

fn TailTupleType(comptime T: type) type {
    return @Tuple(@typeInfo(T).@"struct".field_types[1..]);
}
