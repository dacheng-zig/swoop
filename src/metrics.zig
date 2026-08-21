const std = @import("std");
const limits = @import("limits.zig");
const threshold = @import("threshold.zig");
const evidence = @import("evidence.zig");
const resource = @import("resource.zig");

/// Fixed-storage high dynamic range histogram for microsecond latency values.
/// Each power-of-two range has 64 linear sub-buckets, keeping relative
/// quantization error below 1.6% once values exceed 64us.
pub const HdrHistogram = struct {
    pub const highest_trackable_us: u64 = 60 * 1_000_000;
    const sub_bucket_count = 64;
    const highest_exponent: usize = std.math.log2_int(u64, highest_trackable_us);
    const counts_len = 1 + (highest_exponent + 1) * sub_bucket_count;

    counts: [counts_len]u64 = @splat(0),
    total_count: u64 = 0,
    overflow_count: u64 = 0,
    max_us: u64 = 0,

    pub fn record(self: *HdrHistogram, value_us: u64) void {
        const bounded = @min(value_us, highest_trackable_us);
        if (value_us > highest_trackable_us) self.overflow_count += 1;
        self.counts[indexFor(bounded)] += 1;
        self.total_count += 1;
        self.max_us = @max(self.max_us, value_us);
    }

    pub fn merge(self: *HdrHistogram, other: *const HdrHistogram) void {
        for (&self.counts, other.counts) |*dest, source| dest.* += source;
        self.total_count += other.total_count;
        self.overflow_count += other.overflow_count;
        self.max_us = @max(self.max_us, other.max_us);
    }

    pub fn percentile(self: *const HdrHistogram, percentile_value: f64) u64 {
        if (self.total_count == 0) return 0;
        const bounded = std.math.clamp(percentile_value, 0, 100);
        const rank_float = @ceil((bounded / 100.0) * @as(f64, @floatFromInt(self.total_count)));
        const rank: u64 = @max(1, @as(u64, @intFromFloat(rank_float)));
        var seen: u64 = 0;
        for (self.counts, 0..) |count, index| {
            seen += count;
            if (seen >= rank) return valueForIndex(index);
        }
        return @min(self.max_us, highest_trackable_us);
    }

    fn indexFor(value: u64) usize {
        if (value == 0) return 0;
        const exponent: usize = std.math.log2_int(u64, value);
        const base = @as(u64, 1) << @intCast(exponent);
        const step = @max(@as(u64, 1), base / sub_bucket_count);
        const offset: usize = @intCast(@min((value - base) / step, sub_bucket_count - 1));
        return 1 + exponent * sub_bucket_count + offset;
    }

    fn valueForIndex(index: usize) u64 {
        if (index == 0) return 0;
        const adjusted = index - 1;
        const exponent = adjusted / sub_bucket_count;
        const offset = adjusted % sub_bucket_count;
        const base = @as(u64, 1) << @intCast(exponent);
        const step = @max(@as(u64, 1), base / sub_bucket_count);
        return base + @as(u64, @intCast(offset)) * step;
    }

    fn upperValueForIndex(index: usize) u64 {
        if (index == 0) return 0;
        const adjusted = index - 1;
        const exponent = adjusted / sub_bucket_count;
        const offset = adjusted % sub_bucket_count;
        const base = @as(u64, 1) << @intCast(exponent);
        const step = @max(@as(u64, 1), base / sub_bucket_count);
        const lower = base + @as(u64, @intCast(offset)) * step;
        return @min(lower + step - 1, highest_trackable_us);
    }
};

/// Per-scope histogram that starts with sparse 1/64-HDR buckets and promotes
/// to a complete compact 1/8 logarithmic representation when sparse storage
/// fills. Percentiles are inclusive bucket upper bounds.
pub const TransactionHistogram = struct {
    pub const highest_trackable_us: u64 = HdrHistogram.highest_trackable_us;
    pub const Precision = enum {
        sparse_hdr_1_64,
        dense_log_1_8,
    };

    const dense_sub_bucket_count: usize = 8;
    const dense_first_exponent: usize = 3;
    const dense_exact_values: usize = 1 << dense_first_exponent;
    const dense_counts_len = dense_exact_values +
        (HdrHistogram.highest_exponent - dense_first_exponent + 1) * dense_sub_bucket_count;

    const Sparse = struct {
        bucket_indices: [limits.max_trend_buckets]u16 = @splat(0),
        bucket_counts: [limits.max_trend_buckets]u32 = @splat(0),
        bucket_count: u16 = 0,
    };

    const Storage = union(enum) {
        sparse: Sparse,
        dense: [dense_counts_len]u32,
    };

    storage: Storage = .{ .sparse = .{} },
    total_count: u64 = 0,
    overflow_count: u64 = 0,
    storage_overflow_count: u64 = 0,
    max_us: u64 = 0,

    pub fn record(self: *TransactionHistogram, value_us: u64) void {
        const bounded = @min(value_us, highest_trackable_us);
        if (value_us > highest_trackable_us) self.overflow_count += 1;
        self.recordBucket(@intCast(HdrHistogram.indexFor(bounded)), 1);
        self.max_us = @max(self.max_us, value_us);
    }

    pub fn merge(self: *TransactionHistogram, other: *const TransactionHistogram) void {
        switch (other.storage) {
            .sparse => |*sparse| {
                const count: usize = sparse.bucket_count;
                for (
                    sparse.bucket_indices[0..count],
                    sparse.bucket_counts[0..count],
                ) |index, bucket_count| self.recordBucket(index, bucket_count);
            },
            .dense => |*dense| {
                self.promoteToDense();
                for (dense, 0..) |bucket_count, index| {
                    if (bucket_count != 0) self.recordDenseBucket(index, bucket_count);
                }
            },
        }
        self.total_count += other.storage_overflow_count;
        self.overflow_count += other.overflow_count;
        self.storage_overflow_count += other.storage_overflow_count;
        self.max_us = @max(self.max_us, other.max_us);
    }

    pub fn mergeFull(self: *TransactionHistogram, other: *const HdrHistogram) void {
        for (other.counts, 0..) |count, index| {
            if (count != 0) self.recordBucket(@intCast(index), count);
        }
        self.overflow_count += other.overflow_count;
        self.max_us = @max(self.max_us, other.max_us);
    }

    pub fn percentile(self: *const TransactionHistogram, percentile_value: f64) u64 {
        if (self.total_count == 0) return 0;
        const bounded = std.math.clamp(percentile_value, 0, 100);
        const rank_float = @ceil((bounded / 100.0) * @as(f64, @floatFromInt(self.total_count)));
        const rank: u64 = @max(1, @as(u64, @intFromFloat(rank_float)));
        var seen: u64 = 0;
        switch (self.storage) {
            .sparse => |*sparse| {
                const count: usize = sparse.bucket_count;
                for (
                    sparse.bucket_indices[0..count],
                    sparse.bucket_counts[0..count],
                ) |index, bucket_count| {
                    seen += bucket_count;
                    if (seen >= rank) return HdrHistogram.upperValueForIndex(index);
                }
            },
            .dense => |*dense| {
                for (dense, 0..) |bucket_count, index| {
                    seen += bucket_count;
                    if (seen >= rank) return denseUpperValueForIndex(index);
                }
            },
        }
        return @min(self.max_us, highest_trackable_us);
    }

    pub fn complete(self: *const TransactionHistogram) bool {
        return self.storage_overflow_count == 0;
    }

    pub fn precision(self: *const TransactionHistogram) Precision {
        return switch (self.storage) {
            .sparse => .sparse_hdr_1_64,
            .dense => .dense_log_1_8,
        };
    }

    pub fn precisionDegraded(self: *const TransactionHistogram) bool {
        return self.precision() == .dense_log_1_8;
    }

    pub fn relativeErrorUpperBound(self: *const TransactionHistogram) f64 {
        return switch (self.precision()) {
            .sparse_hdr_1_64 => 1.0 / 64.0,
            .dense_log_1_8 => 1.0 / 8.0,
        };
    }

    fn recordBucket(self: *TransactionHistogram, index: u16, count: u64) void {
        switch (self.storage) {
            .sparse => |*sparse| {
                const sparse_count: usize = sparse.bucket_count;
                var position: usize = 0;
                while (position < sparse_count and sparse.bucket_indices[position] < index) : (position += 1) {}
                if (position < sparse_count and sparse.bucket_indices[position] == index) {
                    self.storage_overflow_count += addCount(&sparse.bucket_counts[position], count);
                    self.total_count += count;
                    return;
                }
                if (sparse_count < sparse.bucket_indices.len) {
                    var cursor = sparse_count;
                    while (cursor > position) : (cursor -= 1) {
                        sparse.bucket_indices[cursor] = sparse.bucket_indices[cursor - 1];
                        sparse.bucket_counts[cursor] = sparse.bucket_counts[cursor - 1];
                    }
                    sparse.bucket_indices[position] = index;
                    sparse.bucket_counts[position] = 0;
                    self.storage_overflow_count += addCount(&sparse.bucket_counts[position], count);
                    sparse.bucket_count += 1;
                    self.total_count += count;
                    return;
                }
            },
            .dense => {
                self.recordDenseBucket(denseIndexFor(HdrHistogram.valueForIndex(index)), count);
                return;
            },
        }

        self.promoteToDense();
        self.recordDenseBucket(denseIndexFor(HdrHistogram.valueForIndex(index)), count);
    }

    fn promoteToDense(self: *TransactionHistogram) void {
        if (self.storage == .dense) return;
        var dense: [dense_counts_len]u32 = @splat(0);
        const sparse = &self.storage.sparse;
        const count: usize = sparse.bucket_count;
        for (
            sparse.bucket_indices[0..count],
            sparse.bucket_counts[0..count],
        ) |index, bucket_count| {
            const dense_index = denseIndexFor(HdrHistogram.valueForIndex(index));
            self.storage_overflow_count += addCount(&dense[dense_index], bucket_count);
        }
        self.storage = .{ .dense = dense };
    }

    fn recordDenseBucket(self: *TransactionHistogram, index: usize, count: u64) void {
        std.debug.assert(self.storage == .dense);
        self.storage_overflow_count += addCount(&self.storage.dense[index], count);
        self.total_count += count;
    }

    fn addCount(destination: *u32, count: u64) u64 {
        const available = std.math.maxInt(u32) - destination.*;
        const stored = @min(count, available);
        destination.* += @intCast(stored);
        return count - stored;
    }

    fn denseIndexFor(value_us: u64) usize {
        if (value_us < dense_exact_values) return @intCast(value_us);
        const exponent: usize = std.math.log2_int(u64, value_us);
        const base = @as(u64, 1) << @intCast(exponent);
        const offset: usize = @intCast(((value_us - base) * dense_sub_bucket_count) / base);
        return dense_exact_values +
            (exponent - dense_first_exponent) * dense_sub_bucket_count + offset;
    }

    fn denseUpperValueForIndex(index: usize) u64 {
        if (index < dense_exact_values) return index;
        const adjusted = index - dense_exact_values;
        const exponent = dense_first_exponent + adjusted / dense_sub_bucket_count;
        const offset = adjusted % dense_sub_bucket_count;
        const base = @as(u64, 1) << @intCast(exponent);
        const step = base / dense_sub_bucket_count;
        return @min(
            base + @as(u64, @intCast(offset + 1)) * step - 1,
            highest_trackable_us,
        );
    }
};

pub const ErrorCode = enum {
    dns,
    connect,
    tls,
    timeout,
    remote_closed,
    protocol,
    check,
    resource_limit,
    canceled,
    scenario,
};

pub const ErrorSample = struct {
    pub const max_message_len = 96;
    pub const max_transaction_len = 64;

    code: ErrorCode = .scenario,
    transaction: [max_transaction_len]u8 = @splat(0),
    transaction_len: u8 = 0,
    message: [max_message_len]u8 = @splat(0),
    message_len: u8 = 0,

    pub fn init(code: ErrorCode, source: []const u8) ErrorSample {
        return initTransaction("", code, source);
    }

    pub fn initTransaction(transaction_name: []const u8, code: ErrorCode, source: []const u8) ErrorSample {
        var result: ErrorSample = .{ .code = code };
        const transaction_length = @min(transaction_name.len, max_transaction_len);
        @memcpy(result.transaction[0..transaction_length], transaction_name[0..transaction_length]);
        result.transaction_len = @intCast(transaction_length);
        const length = @min(source.len, max_message_len);
        @memcpy(result.message[0..length], source[0..length]);
        result.message_len = @intCast(length);
        return result;
    }

    pub fn messageSlice(self: *const ErrorSample) []const u8 {
        return self.message[0..self.message_len];
    }

    pub fn transactionSlice(self: *const ErrorSample) []const u8 {
        return self.transaction[0..self.transaction_len];
    }
};

pub const TransactionMetrics = struct {
    pub const overflow_name = "__overflow__";

    name: [limits.max_metric_name_bytes]u8 = @splat(0),
    name_len: u8 = 0,
    started: u64 = 0,
    succeeded: u64 = 0,
    failed: u64 = 0,
    canceled: u64 = 0,
    latency: TransactionHistogram = .{},

    pub fn init(name: []const u8) TransactionMetrics {
        std.debug.assert(name.len <= limits.max_metric_name_bytes);
        var result: TransactionMetrics = .{};
        @memcpy(result.name[0..name.len], name);
        result.name_len = @intCast(name.len);
        return result;
    }

    pub fn nameSlice(self: *const TransactionMetrics) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn merge(self: *TransactionMetrics, other: *const TransactionMetrics) void {
        self.started += other.started;
        self.succeeded += other.succeeded;
        self.failed += other.failed;
        self.canceled += other.canceled;
        self.latency.merge(&other.latency);
    }
};

pub const WebSocketMetrics = struct {
    connections_opened: u64 = 0,
    connections_closed: u64 = 0,
    active_connections: u64 = 0,
    peak_active_connections: u64 = 0,
    messages_sent: u64 = 0,
    messages_received: u64 = 0,
    payload_bytes_sent: u64 = 0,
    payload_bytes_received: u64 = 0,
    pings_sent: u64 = 0,
    reconnect_attempts: u64 = 0,
    reconnect_succeeded: u64 = 0,
    reconnect_failed: u64 = 0,

    pub fn merge(self: *WebSocketMetrics, other: *const WebSocketMetrics) void {
        self.connections_opened += other.connections_opened;
        self.connections_closed += other.connections_closed;
        self.active_connections += other.active_connections;
        self.peak_active_connections += other.peak_active_connections;
        self.messages_sent += other.messages_sent;
        self.messages_received += other.messages_received;
        self.payload_bytes_sent += other.payload_bytes_sent;
        self.payload_bytes_received += other.payload_bytes_received;
        self.pings_sent += other.pings_sent;
        self.reconnect_attempts += other.reconnect_attempts;
        self.reconnect_succeeded += other.reconnect_succeeded;
        self.reconnect_failed += other.reconnect_failed;
    }
};

pub const TcpMetrics = struct {
    connections_opened: u64 = 0,
    connections_closed: u64 = 0,
    active_connections: u64 = 0,
    peak_active_connections: u64 = 0,
    bytes_sent: u64 = 0,
    bytes_received: u64 = 0,

    pub fn merge(self: *TcpMetrics, other: *const TcpMetrics) void {
        self.connections_opened += other.connections_opened;
        self.connections_closed += other.connections_closed;
        self.active_connections += other.active_connections;
        self.peak_active_connections += other.peak_active_connections;
        self.bytes_sent += other.bytes_sent;
        self.bytes_received += other.bytes_received;
    }
};

pub const StageMeasurement = enum {
    measured,
    warmup,
};

pub const StageLoadModel = enum {
    closed_vus,
    open_rate,
};

pub const StageLatePolicy = enum {
    not_applicable,
    drop,
    start_late,
};

pub const Verdict = enum {
    pass,
    fail,
    inconclusive,
};

pub const Saturation = struct {
    generator: evidence.SaturationEvidence = .not_detected,
    target: evidence.SaturationEvidence = .unknown,
    network: evidence.SaturationEvidence = .unknown,
};

pub const Conclusion = struct {
    workload_delivered: bool = false,
    generator_healthy: bool = false,
    thresholds_configured: bool = false,
    thresholds_passed: bool = false,
    evidence_complete: bool = false,
    verdict: Verdict = .inconclusive,
};

pub const StageMetrics = struct {
    name: [limits.max_metric_name_bytes]u8 = @splat(0),
    name_len: u8 = 0,
    measurement: StageMeasurement = .measured,
    load_model: StageLoadModel = .closed_vus,
    late_policy: StageLatePolicy = .not_applicable,
    duration_ns: u64 = 0,
    configured_vus: u32 = 0,
    configured_rate: u64 = 0,
    configured_max_vus: u32 = 0,
    started: u64 = 0,
    succeeded: u64 = 0,
    failed: u64 = 0,
    canceled: u64 = 0,
    bytes_sent: u64 = 0,
    bytes_received: u64 = 0,
    byte_metrics_complete: bool = true,
    iterations_started: u64 = 0,
    iterations_completed: u64 = 0,
    iterations_failed: u64 = 0,
    iterations_canceled: u64 = 0,
    peak_active_vus: u32 = 0,
    planned_starts: u64 = 0,
    actual_starts: u64 = 0,
    late_starts: u64 = 0,
    dropped_starts: u64 = 0,
    generator_saturated: bool = false,
    latency: TransactionHistogram = .{},
    queue_delay: TransactionHistogram = .{},
    error_samples: [Shard.max_error_samples]ErrorSample = @splat(.{}),
    error_sample_count: usize = 0,
    transactions: [limits.max_transactions]TransactionMetrics = @splat(.{}),
    transaction_count: usize = 0,
    transaction_cardinality_overflow: u64 = 0,
    websocket: WebSocketMetrics = .{},
    tcp: TcpMetrics = .{},

    pub fn init(name: []const u8, index: usize) StageMetrics {
        var result: StageMetrics = .{};
        if (name.len == 0) {
            var generated: [limits.max_metric_name_bytes]u8 = undefined;
            const value = std.fmt.bufPrint(&generated, "stage-{d}", .{index + 1}) catch unreachable;
            result.setName(value);
        } else {
            result.setName(name);
        }
        return result;
    }

    pub fn nameSlice(self: *const StageMetrics) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn mergeShard(self: *StageMetrics, shard: *const Shard) void {
        self.started += shard.started;
        self.succeeded += shard.succeeded;
        self.failed += shard.failed;
        self.canceled += shard.canceled;
        self.bytes_sent += shard.bytes_sent;
        self.bytes_received += shard.bytes_received;
        self.byte_metrics_complete = self.byte_metrics_complete and shard.byte_metrics_complete;
        self.websocket.merge(&shard.websocket);
        self.tcp.merge(&shard.tcp);
        self.latency.mergeFull(&shard.latency);
        self.queue_delay.mergeFull(&shard.queue_delay);
        self.transaction_cardinality_overflow += shard.transaction_cardinality_overflow;
        for (shard.transactions[0..shard.transaction_count]) |*entry| self.mergeTransaction(entry);
        for (shard.error_samples[0..shard.error_sample_count]) |sample| {
            if (self.error_sample_count == self.error_samples.len) break;
            self.error_samples[self.error_sample_count] = sample;
            self.error_sample_count += 1;
        }
    }

    pub fn findTransaction(self: *const StageMetrics, name: []const u8) ?*const TransactionMetrics {
        for (self.transactions[0..self.transaction_count]) |*entry| {
            if (std.mem.eql(u8, entry.nameSlice(), name)) return entry;
        }
        return null;
    }

    fn setName(self: *StageMetrics, name: []const u8) void {
        std.debug.assert(name.len <= self.name.len);
        @memcpy(self.name[0..name.len], name);
        self.name_len = @intCast(name.len);
    }

    fn mergeTransaction(self: *StageMetrics, source: *const TransactionMetrics) void {
        if (self.findTransaction(source.nameSlice())) |existing| {
            @constCast(existing).merge(source);
            return;
        }
        if (self.transaction_count < limits.max_transactions - 1 or
            std.mem.eql(u8, source.nameSlice(), TransactionMetrics.overflow_name))
        {
            std.debug.assert(self.transaction_count < self.transactions.len);
            const target = &self.transactions[self.transaction_count];
            target.* = .init(source.nameSlice());
            target.merge(source);
            self.transaction_count += 1;
            return;
        }
        self.transaction_cardinality_overflow += source.started;
        const overflow = self.findTransaction(TransactionMetrics.overflow_name) orelse create: {
            const target = &self.transactions[self.transaction_count];
            target.* = .init(TransactionMetrics.overflow_name);
            self.transaction_count += 1;
            break :create target;
        };
        @constCast(overflow).merge(source);
    }
};

const JsonTransaction = struct {
    name: []const u8,
    requests: u64,
    succeeded: u64,
    failed: u64,
    p99_us: u64,
    complete: bool,
};

const JsonError = struct {
    transaction: ?[]const u8,
    code: []const u8,
    message: []const u8,
};

const JsonStage = struct {
    name: []const u8,
    measurement: []const u8,
    load_model: []const u8,
    late_policy: ?[]const u8,
    duration_ns: u64,
    vus: ?u32,
    rate: ?u64,
    max_vus: ?u32,
    requests: u64,
    succeeded: u64,
    failed: u64,
    planned_starts: u64,
    actual_starts: u64,
    dropped_starts: u64,
    rps: f64,
    p99_us: u64,
    saturated: bool,
    complete: bool,
};

fn requestsPerSecond(completed: u64, duration_ns: u64) f64 {
    if (duration_ns == 0) return 0;
    const seconds = @as(f64, @floatFromInt(duration_ns)) / std.time.ns_per_s;
    const rate = @as(f64, @floatFromInt(completed)) / seconds;
    return @round(rate * 100) / 100;
}

fn jsonTransaction(transaction: *const TransactionMetrics) JsonTransaction {
    return .{
        .name = transaction.nameSlice(),
        .requests = transaction.succeeded + transaction.failed,
        .succeeded = transaction.succeeded,
        .failed = transaction.failed,
        .p99_us = transaction.latency.percentile(99),
        .complete = transaction.latency.complete(),
    };
}

fn jsonError(sample: *const ErrorSample) JsonError {
    const transaction = sample.transactionSlice();
    return .{
        .transaction = if (transaction.len == 0) null else transaction,
        .code = @tagName(sample.code),
        .message = sample.messageSlice(),
    };
}

pub const ProtocolState = struct {
    websocket_active: std.atomic.Value(u64) = .init(0),
    websocket_peak: std.atomic.Value(u64) = .init(0),
    tcp_active: std.atomic.Value(u64) = .init(0),
    tcp_peak: std.atomic.Value(u64) = .init(0),

    pub fn websocketOpened(self: *ProtocolState) void {
        opened(&self.websocket_active, &self.websocket_peak);
    }

    pub fn websocketClosed(self: *ProtocolState) void {
        closed(&self.websocket_active);
    }

    pub fn tcpOpened(self: *ProtocolState) void {
        opened(&self.tcp_active, &self.tcp_peak);
    }

    pub fn tcpClosed(self: *ProtocolState) void {
        closed(&self.tcp_active);
    }

    pub fn resetStagePeaks(self: *ProtocolState) void {
        self.websocket_peak.store(self.websocket_active.load(.acquire), .release);
        self.tcp_peak.store(self.tcp_active.load(.acquire), .release);
    }

    pub fn finishStage(
        self: *ProtocolState,
        websocket: *WebSocketMetrics,
        tcp: *TcpMetrics,
    ) void {
        websocket.active_connections = self.websocket_active.load(.acquire);
        websocket.peak_active_connections = self.websocket_peak.load(.acquire);
        tcp.active_connections = self.tcp_active.load(.acquire);
        tcp.peak_active_connections = self.tcp_peak.load(.acquire);
        self.resetStagePeaks();
    }

    fn opened(active: *std.atomic.Value(u64), peak: *std.atomic.Value(u64)) void {
        const current = active.fetchAdd(1, .acq_rel) + 1;
        var observed = peak.load(.monotonic);
        while (current > observed) {
            observed = peak.cmpxchgWeak(observed, current, .acq_rel, .monotonic) orelse break;
        }
    }

    fn closed(active: *std.atomic.Value(u64)) void {
        const previous = active.fetchSub(1, .acq_rel);
        std.debug.assert(previous != 0);
    }
};

pub const Shard = struct {
    pub const max_error_samples = 8;

    started: u64 = 0,
    succeeded: u64 = 0,
    failed: u64 = 0,
    canceled: u64 = 0,
    bytes_sent: u64 = 0,
    bytes_received: u64 = 0,
    byte_metrics_complete: bool = true,
    latency: HdrHistogram = .{},
    queue_delay: HdrHistogram = .{},
    error_samples: [max_error_samples]ErrorSample = @splat(.{}),
    error_sample_count: usize = 0,
    transactions: [limits.max_transactions]TransactionMetrics = @splat(.{}),
    transaction_count: usize = 0,
    transaction_cardinality_overflow: u64 = 0,
    websocket: WebSocketMetrics = .{},
    tcp: TcpMetrics = .{},

    pub fn recordSuccess(self: *Shard, latency_us: u64, bytes_sent: u64, bytes_received: u64) void {
        self.started += 1;
        self.succeeded += 1;
        self.bytes_sent += bytes_sent;
        self.bytes_received += bytes_received;
        self.latency.record(latency_us);
    }

    pub fn recordSuccessUnknownBytes(self: *Shard, latency_us: u64) void {
        self.started += 1;
        self.succeeded += 1;
        self.byte_metrics_complete = false;
        self.latency.record(latency_us);
    }

    pub fn recordTransactionSuccess(self: *Shard, transaction: []const u8, latency_us: u64) void {
        self.recordSuccessUnknownBytes(latency_us);
        if (self.transactionMetrics(transaction)) |entry| {
            entry.started += 1;
            entry.succeeded += 1;
            entry.latency.record(latency_us);
        }
    }

    pub fn recordFailure(self: *Shard, latency_us: u64, code: ErrorCode, message: []const u8) void {
        self.recordTransactionFailure("", latency_us, code, message);
    }

    pub fn recordTransactionFailure(
        self: *Shard,
        transaction: []const u8,
        latency_us: u64,
        code: ErrorCode,
        message: []const u8,
    ) void {
        self.started += 1;
        self.failed += 1;
        self.latency.record(latency_us);
        self.byte_metrics_complete = false;
        if (self.error_sample_count < self.error_samples.len) {
            self.error_samples[self.error_sample_count] = .initTransaction(transaction, code, message);
            self.error_sample_count += 1;
        }
        if (self.transactionMetrics(transaction)) |entry| {
            entry.started += 1;
            entry.failed += 1;
            entry.latency.record(latency_us);
        }
    }

    pub fn recordCanceled(self: *Shard, message: []const u8) void {
        self.recordTransactionCanceled("", message);
    }

    pub fn recordQueueDelay(self: *Shard, delay_us: u64) void {
        self.queue_delay.record(delay_us);
    }

    pub fn recordTransactionCanceled(self: *Shard, transaction: []const u8, message: []const u8) void {
        self.started += 1;
        self.canceled += 1;
        self.byte_metrics_complete = false;
        if (self.error_sample_count < self.error_samples.len) {
            self.error_samples[self.error_sample_count] = .initTransaction(transaction, .canceled, message);
            self.error_sample_count += 1;
        }
        if (self.transactionMetrics(transaction)) |entry| {
            entry.started += 1;
            entry.canceled += 1;
        }
    }

    fn transactionMetrics(self: *Shard, name: []const u8) ?*TransactionMetrics {
        if (name.len == 0) return null;
        if (name.len > limits.max_metric_name_bytes) return self.overflowTransaction();
        for (self.transactions[0..self.transaction_count]) |*entry| {
            if (std.mem.eql(u8, entry.nameSlice(), name)) return entry;
        }
        if (self.transaction_count < limits.max_transactions - 1) {
            const entry = &self.transactions[self.transaction_count];
            entry.* = .init(name);
            self.transaction_count += 1;
            return entry;
        }
        return self.overflowTransaction();
    }

    fn overflowTransaction(self: *Shard) *TransactionMetrics {
        self.transaction_cardinality_overflow += 1;
        for (self.transactions[0..self.transaction_count]) |*entry| {
            if (std.mem.eql(u8, entry.nameSlice(), TransactionMetrics.overflow_name)) return entry;
        }
        std.debug.assert(self.transaction_count < self.transactions.len);
        const entry = &self.transactions[self.transaction_count];
        entry.* = .init(TransactionMetrics.overflow_name);
        self.transaction_count += 1;
        return entry;
    }
};

pub const Report = struct {
    metadata: evidence.Metadata = .{},
    resources: resource.Snapshot = .{},
    saturation: Saturation = .{},
    conclusion: Conclusion = .{},
    started: u64 = 0,
    succeeded: u64 = 0,
    failed: u64 = 0,
    canceled: u64 = 0,
    bytes_sent: u64 = 0,
    bytes_received: u64 = 0,
    duration_ns: u64 = 0,
    wall_duration_ns: u64 = 0,
    byte_metrics_complete: bool = true,
    iterations_started: u64 = 0,
    iterations_completed: u64 = 0,
    iterations_failed: u64 = 0,
    iterations_canceled: u64 = 0,
    peak_active_vus: u32 = 0,
    planned_starts: u64 = 0,
    actual_starts: u64 = 0,
    late_starts: u64 = 0,
    dropped_starts: u64 = 0,
    generator_saturated: bool = false,
    thresholds_passed: bool = true,
    threshold_failure_count: usize = 0,
    threshold_results: [limits.max_thresholds]threshold.Result = @splat(.{}),
    threshold_result_count: usize = 0,
    latency: HdrHistogram = .{},
    queue_delay: HdrHistogram = .{},
    error_samples: [Shard.max_error_samples]ErrorSample = @splat(.{}),
    error_sample_count: usize = 0,
    transactions: [limits.max_transactions]TransactionMetrics = @splat(.{}),
    transaction_count: usize = 0,
    transaction_cardinality_overflow: u64 = 0,
    stages: [limits.max_stages]StageMetrics = @splat(.{}),
    stage_count: usize = 0,
    websocket: WebSocketMetrics = .{},
    tcp: TcpMetrics = .{},

    pub fn mergeShard(self: *Report, shard: *const Shard) void {
        self.started += shard.started;
        self.succeeded += shard.succeeded;
        self.failed += shard.failed;
        self.canceled += shard.canceled;
        self.bytes_sent += shard.bytes_sent;
        self.bytes_received += shard.bytes_received;
        self.byte_metrics_complete = self.byte_metrics_complete and shard.byte_metrics_complete;
        self.websocket.merge(&shard.websocket);
        self.tcp.merge(&shard.tcp);
        self.latency.merge(&shard.latency);
        self.queue_delay.merge(&shard.queue_delay);
        self.transaction_cardinality_overflow += shard.transaction_cardinality_overflow;
        for (shard.transactions[0..shard.transaction_count]) |*entry| self.mergeTransaction(entry);
        for (shard.error_samples[0..shard.error_sample_count]) |sample| {
            if (self.error_sample_count == self.error_samples.len) break;
            self.error_samples[self.error_sample_count] = sample;
            self.error_sample_count += 1;
        }
    }

    pub fn findTransaction(self: *const Report, name: []const u8) ?*const TransactionMetrics {
        for (self.transactions[0..self.transaction_count]) |*entry| {
            if (std.mem.eql(u8, entry.nameSlice(), name)) return entry;
        }
        return null;
    }

    fn mergeTransaction(self: *Report, source: *const TransactionMetrics) void {
        if (self.findTransaction(source.nameSlice())) |existing| {
            const target: *TransactionMetrics = @constCast(existing);
            target.merge(source);
            return;
        }
        if (self.transaction_count < limits.max_transactions - 1 or
            std.mem.eql(u8, source.nameSlice(), TransactionMetrics.overflow_name))
        {
            std.debug.assert(self.transaction_count < self.transactions.len);
            const target = &self.transactions[self.transaction_count];
            target.* = .init(source.nameSlice());
            target.merge(source);
            self.transaction_count += 1;
            return;
        }
        self.transaction_cardinality_overflow += source.started;
        const overflow = self.findTransaction(TransactionMetrics.overflow_name) orelse create: {
            const target = &self.transactions[self.transaction_count];
            target.* = .init(TransactionMetrics.overflow_name);
            self.transaction_count += 1;
            break :create target;
        };
        @constCast(overflow).merge(source);
    }

    pub fn finishProtocols(self: *Report, state: *const ProtocolState) void {
        self.websocket.active_connections = state.websocket_active.load(.acquire);
        self.websocket.peak_active_connections = @max(
            self.websocket.peak_active_connections,
            state.websocket_peak.load(.acquire),
        );
        self.tcp.active_connections = state.tcp_active.load(.acquire);
        self.tcp.peak_active_connections = @max(
            self.tcp.peak_active_connections,
            state.tcp_peak.load(.acquire),
        );
    }

    pub fn appendStage(self: *Report, stage: *const StageMetrics) void {
        std.debug.assert(self.stage_count < self.stages.len);
        self.stages[self.stage_count] = stage.*;
        self.stage_count += 1;
        if (stage.measurement == .warmup) return;

        self.duration_ns += stage.duration_ns;
        self.iterations_started += stage.iterations_started;
        self.iterations_completed += stage.iterations_completed;
        self.iterations_failed += stage.iterations_failed;
        self.iterations_canceled += stage.iterations_canceled;
        self.peak_active_vus = @max(self.peak_active_vus, stage.peak_active_vus);
        self.planned_starts += stage.planned_starts;
        self.actual_starts += stage.actual_starts;
        self.late_starts += stage.late_starts;
        self.dropped_starts += stage.dropped_starts;
        self.generator_saturated = self.generator_saturated or stage.generator_saturated;
        self.websocket.peak_active_connections = @max(
            self.websocket.peak_active_connections,
            stage.websocket.peak_active_connections,
        );
        self.tcp.peak_active_connections = @max(
            self.tcp.peak_active_connections,
            stage.tcp.peak_active_connections,
        );
    }

    pub fn findStage(self: *const Report, name: []const u8) ?*const StageMetrics {
        for (self.stages[0..self.stage_count]) |*stage| {
            if (std.mem.eql(u8, stage.nameSlice(), name)) return stage;
        }
        return null;
    }

    pub fn evaluateThresholds(self: *Report, thresholds: []const threshold.Threshold) void {
        std.debug.assert(thresholds.len <= self.threshold_results.len);
        self.thresholds_passed = true;
        self.threshold_failure_count = 0;
        self.threshold_result_count = thresholds.len;

        for (thresholds, 0..) |condition, index| {
            const evaluation = condition.evaluate(self.summaryFor(condition.scope()));
            self.threshold_results[index] = evaluation;
            if (!evaluation.passed) {
                self.thresholds_passed = false;
                self.threshold_failure_count += 1;
            }
        }
    }

    pub fn finalizeConclusion(self: *Report) void {
        self.saturation.generator = if (self.generator_saturated) .detected else .not_detected;
        const workload_delivered = self.workloadDelivered();
        const generator_healthy = !self.generator_saturated;
        const evidence_complete = self.evidenceComplete() and self.saturation.network != .detected;
        const thresholds_configured = self.threshold_result_count != 0;
        self.conclusion = .{
            .workload_delivered = workload_delivered,
            .generator_healthy = generator_healthy,
            .thresholds_configured = thresholds_configured,
            .thresholds_passed = self.thresholds_passed,
            .evidence_complete = evidence_complete,
            .verdict = if (!workload_delivered or !generator_healthy or !evidence_complete or !thresholds_configured)
                .inconclusive
            else if (self.thresholds_passed)
                .pass
            else
                .fail,
        };
    }

    fn workloadDelivered(self: *const Report) bool {
        if (self.generator_saturated) return false;
        for (self.stages[0..self.stage_count]) |*stage| {
            if (stage.measurement == .warmup or stage.load_model != .open_rate) continue;
            if (stage.actual_starts != stage.planned_starts or stage.dropped_starts != 0) return false;
        }
        return true;
    }

    fn evidenceComplete(self: *const Report) bool {
        for (self.threshold_results[0..self.threshold_result_count]) |*result| {
            if (result.metric != .latency_p99_us) continue;
            const summary = self.summaryFor(.{
                .stage = result.stageSlice(),
                .transaction = result.transactionSlice(),
            });
            if (!summary.latency_complete) return false;
        }
        return true;
    }

    fn summaryFor(self: *const Report, scope_value: threshold.Scope) threshold.Summary {
        if (scope_value.stage) |stage_name| {
            const stage = self.findStage(stage_name) orelse return .{ .latency_complete = false };
            if (scope_value.transaction) |transaction_name| {
                const transaction = stage.findTransaction(transaction_name) orelse return .{ .latency_complete = false };
                return transactionSummary(transaction);
            }
            return stageSummary(stage);
        }
        if (scope_value.transaction) |transaction_name| {
            const transaction = self.findTransaction(transaction_name) orelse return .{ .latency_complete = false };
            return transactionSummary(transaction);
        }
        return .{
            .latency_count = self.latency.total_count,
            .latency_p99_us = self.latency.percentile(99),
            .completed = self.succeeded + self.failed,
            .failed = self.failed,
            .planned_starts = self.planned_starts,
            .actual_starts = self.actual_starts,
        };
    }

    fn stageSummary(stage: *const StageMetrics) threshold.Summary {
        return .{
            .latency_count = stage.latency.total_count,
            .latency_p99_us = stage.latency.percentile(99),
            .completed = stage.succeeded + stage.failed,
            .failed = stage.failed,
            .planned_starts = stage.planned_starts,
            .actual_starts = stage.actual_starts,
            .latency_complete = stage.latency.complete(),
        };
    }

    fn transactionSummary(transaction: *const TransactionMetrics) threshold.Summary {
        return .{
            .latency_count = transaction.latency.total_count,
            .latency_p99_us = transaction.latency.percentile(99),
            .completed = transaction.succeeded + transaction.failed,
            .failed = transaction.failed,
            .latency_complete = transaction.latency.complete(),
        };
    }

    pub fn writeText(self: *const Report, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const completed = self.succeeded + self.failed;
        const scenario_name = self.metadata.scenarioName();
        const display_name = if (scenario_name.len == 0) "scenario" else scenario_name;
        const duration_seconds = @as(f64, @floatFromInt(self.duration_ns)) / std.time.ns_per_s;

        try writer.print("Running {d:.2}s test @ {s}\n", .{ duration_seconds, display_name });
        try writer.print(
            "  {d} requests in {d:.2}s\n  {d} succeeded, {d} failed, {d} canceled\n",
            .{ completed, duration_seconds, self.succeeded, self.failed, self.canceled },
        );
        try writer.writeAll("\nLatency Distribution\n");
        try writeLatencyLine(writer, "50%", self.latency.percentile(50));
        try writeLatencyLine(writer, "75%", self.latency.percentile(75));
        try writeLatencyLine(writer, "90%", self.latency.percentile(90));
        try writeLatencyLine(writer, "95%", self.latency.percentile(95));
        try writeLatencyLine(writer, "99%", self.latency.percentile(99));

        try writer.print("\nRequests/sec: {d:.2}\n", .{requestsPerSecond(completed, self.duration_ns)});
        if (self.byte_metrics_complete) {
            try writer.writeAll("Transfer/sec: ");
            try writeByteRate(writer, self.bytes_sent + self.bytes_received, self.duration_ns);
            try writer.writeByte('\n');
        } else {
            try writer.writeAll("Transfer/sec: n/a (byte metrics incomplete)\n");
        }

        if (self.stage_count != 0) {
            try writer.writeAll("\nLoad Profile\n");
            for (self.stages[0..self.stage_count]) |*stage| {
                try writer.print(
                    "  {s} [{s}]: ",
                    .{ stage.nameSlice(), @tagName(stage.measurement) },
                );
                switch (stage.load_model) {
                    .closed_vus => {
                        try writer.writeAll("closed-vus, ");
                        try writeVuCount(writer, stage.configured_vus);
                        try writer.print(", {d:.2}s\n", .{secondsFromNs(stage.duration_ns)});
                    },
                    .open_rate => {
                        try writer.print("open-rate, {d} req/s, max ", .{stage.configured_rate});
                        try writeVuCount(writer, stage.configured_max_vus);
                        try writer.print(
                            ", late policy {s}, {d:.2}s\n",
                            .{ @tagName(stage.late_policy), secondsFromNs(stage.duration_ns) },
                        );
                    },
                }
            }

            try writer.writeAll("\nStage Results\n");
            for (self.stages[0..self.stage_count]) |*stage| {
                const stage_completed = stage.succeeded + stage.failed;
                try writer.print(
                    "  {s}: {d} requests, {d:.2} req/s, p99 ",
                    .{
                        stage.nameSlice(),
                        stage_completed,
                        requestsPerSecond(stage_completed, stage.duration_ns),
                    },
                );
                try writeLatencyValue(writer, stage.latency.percentile(99));
                if (!stage.latency.complete()) try writer.writeAll(" (incomplete)");
                try writer.print(
                    ", {d} failed, {d} canceled, peak ",
                    .{ stage.failed, stage.canceled },
                );
                try writeVuCount(writer, stage.peak_active_vus);
                try writer.writeByte('\n');
                if (stage.load_model == .open_rate) {
                    try writer.print(
                        "    starts {d}/{d}, {d} late, {d} dropped, saturated: {s}\n",
                        .{
                            stage.actual_starts,
                            stage.planned_starts,
                            stage.late_starts,
                            stage.dropped_starts,
                            if (stage.generator_saturated) "yes" else "no",
                        },
                    );
                }
            }
        } else if (self.planned_starts != 0 or self.actual_starts != 0 or self.dropped_starts != 0) {
            try writer.print(
                "Load: {d}/{d} starts, {d} dropped, saturated: {s}\n",
                .{ self.actual_starts, self.planned_starts, self.dropped_starts, if (self.generator_saturated) "yes" else "no" },
            );
        }

        if (self.threshold_result_count != 0) {
            try writer.writeAll("\nThresholds\n");
            for (self.threshold_results[0..self.threshold_result_count]) |*result| {
                try writer.print(
                    "  [{s}] {s} {s} {d:.4} (observed {d:.4})",
                    .{
                        if (result.passed) "PASS" else "FAIL",
                        @tagName(result.metric),
                        if (result.comparison == .less_than) "<" else ">=",
                        result.limit,
                        result.observed,
                    },
                );
                if (result.stageSlice()) |stage| try writer.print(" stage={s}", .{stage});
                if (result.transactionSlice()) |transaction| try writer.print(" transaction={s}", .{transaction});
                try writer.writeByte('\n');
            }
        }

        if (self.error_sample_count != 0) {
            try writer.writeAll("\nErrors\n");
            for (self.error_samples[0..self.error_sample_count]) |*sample| {
                try writer.print("  {s}", .{@tagName(sample.code)});
                const transaction = sample.transactionSlice();
                if (transaction.len != 0) try writer.print(" [{s}]", .{transaction});
                try writer.print(": {s}\n", .{sample.messageSlice()});
            }
        }

        try writer.print("\nResult: {s}\n", .{@tagName(self.conclusion.verdict)});
    }

    pub fn writeJson(self: *const Report, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const completed = self.succeeded + self.failed;
        const rps = requestsPerSecond(completed, self.duration_ns);
        var errors: [Shard.max_error_samples]JsonError = undefined;
        for (self.error_samples[0..self.error_sample_count], 0..) |*sample, index| {
            errors[index] = jsonError(sample);
        }
        var transactions: [limits.max_transactions]JsonTransaction = undefined;
        for (self.transactions[0..self.transaction_count], 0..) |*transaction, index| {
            transactions[index] = jsonTransaction(transaction);
        }
        var stages: [limits.max_stages]JsonStage = undefined;
        for (self.stages[0..self.stage_count], 0..) |*stage, stage_index| {
            const stage_completed = stage.succeeded + stage.failed;
            const configured_vus: ?u32 = if (stage.load_model == .closed_vus)
                stage.configured_vus
            else
                null;
            const configured_rate: ?u64 = if (stage.load_model == .open_rate)
                stage.configured_rate
            else
                null;
            const configured_max_vus: ?u32 = if (stage.load_model == .open_rate)
                stage.configured_max_vus
            else
                null;
            stages[stage_index] = .{
                .name = stage.nameSlice(),
                .measurement = @tagName(stage.measurement),
                .load_model = @tagName(stage.load_model),
                .late_policy = if (stage.late_policy == .not_applicable)
                    null
                else
                    @tagName(stage.late_policy),
                .duration_ns = stage.duration_ns,
                .vus = configured_vus,
                .rate = configured_rate,
                .max_vus = configured_max_vus,
                .requests = stage_completed,
                .succeeded = stage.succeeded,
                .failed = stage.failed,
                .planned_starts = stage.planned_starts,
                .actual_starts = stage.actual_starts,
                .dropped_starts = stage.dropped_starts,
                .rps = requestsPerSecond(stage_completed, stage.duration_ns),
                .p99_us = stage.latency.percentile(99),
                .saturated = stage.generator_saturated,
                .complete = stage.latency.complete(),
            };
        }
        const JsonThreshold = struct {
            metric: []const u8,
            limit: f64,
            observed: f64,
            passed: bool,
            stage: ?[]const u8,
            transaction: ?[]const u8,
        };
        var threshold_results: [limits.max_thresholds]JsonThreshold = undefined;
        for (self.threshold_results[0..self.threshold_result_count], 0..) |*result, index| {
            threshold_results[index] = .{
                .metric = @tagName(result.metric),
                .limit = result.limit,
                .observed = result.observed,
                .passed = result.passed,
                .stage = result.stageSlice(),
                .transaction = result.transactionSlice(),
            };
        }
        const data = .{
            .schema_version = 7,
            .verdict = @tagName(self.conclusion.verdict),
            .summary = .{
                .duration_ns = self.duration_ns,
                .requests = completed,
                .succeeded = self.succeeded,
                .failed = self.failed,
                .canceled = self.canceled,
                .rps = rps,
                .p50_us = self.latency.percentile(50),
                .p75_us = self.latency.percentile(75),
                .p95_us = self.latency.percentile(95),
                .p99_us = self.latency.percentile(99),
                .p99_9_us = self.latency.percentile(99.9),
                .max_us = self.latency.max_us,
            },
            .load = .{
                .planned_starts = self.planned_starts,
                .actual_starts = self.actual_starts,
                .dropped_starts = self.dropped_starts,
                .saturated = self.generator_saturated,
            },
            .thresholds = threshold_results[0..self.threshold_result_count],
            .errors = errors[0..self.error_sample_count],
            .transactions = transactions[0..self.transaction_count],
            .stages = stages[0..self.stage_count],
        };
        try std.json.Stringify.value(data, .{}, writer);
        try writer.writeByte('\n');
    }
};

fn writeLatencyLine(writer: *std.Io.Writer, label: []const u8, microseconds: u64) std.Io.Writer.Error!void {
    try writer.print("  {s: >4}    ", .{label});
    try writeLatencyValue(writer, microseconds);
    try writer.writeByte('\n');
}

fn writeLatencyValue(writer: *std.Io.Writer, microseconds: u64) std.Io.Writer.Error!void {
    if (microseconds < 1_000) {
        try writer.print("{d}us", .{microseconds});
    } else if (microseconds < 1_000_000) {
        try writer.print("{d:.2}ms", .{@as(f64, @floatFromInt(microseconds)) / 1_000});
    } else {
        try writer.print("{d:.2}s", .{@as(f64, @floatFromInt(microseconds)) / 1_000_000});
    }
}

fn secondsFromNs(nanoseconds: u64) f64 {
    return @as(f64, @floatFromInt(nanoseconds)) / std.time.ns_per_s;
}

fn writeVuCount(writer: *std.Io.Writer, count: anytype) std.Io.Writer.Error!void {
    try writer.print("{d} {s}", .{ count, if (count == 1) "VU" else "VUs" });
}

fn writeByteRate(writer: *std.Io.Writer, bytes: u64, duration_ns: u64) std.Io.Writer.Error!void {
    const bytes_per_second = if (duration_ns == 0)
        0
    else
        @as(f64, @floatFromInt(bytes)) /
            (@as(f64, @floatFromInt(duration_ns)) / std.time.ns_per_s);
    if (bytes_per_second < 1_024) {
        try writer.print("{d:.2}B", .{bytes_per_second});
    } else if (bytes_per_second < 1_024 * 1_024) {
        try writer.print("{d:.2}KB", .{bytes_per_second / 1_024});
    } else if (bytes_per_second < 1_024 * 1_024 * 1_024) {
        try writer.print("{d:.2}MB", .{bytes_per_second / (1_024 * 1_024)});
    } else {
        try writer.print("{d:.2}GB", .{bytes_per_second / (1_024 * 1_024 * 1_024)});
    }
}

test "histogram keeps small values exact" {
    var histogram: HdrHistogram = .{};
    histogram.record(7);
    try std.testing.expectEqual(@as(u64, 7), histogram.percentile(100));
}
