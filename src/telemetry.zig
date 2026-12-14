//! Lock-free per-VU telemetry shards, bounded transaction tables, and live
//! protocol gauges. Hot-path recording touches only the VU's private shard.

const std = @import("std");
const limits = @import("limits.zig");
const histogram = @import("histogram.zig");

pub const HdrHistogram = histogram.HdrHistogram;
pub const CompactHistogram = histogram.CompactHistogram;

pub const ErrorCause = struct {
    mapped: anyerror,
    cause: anyerror,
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
        const tx_len = @min(transaction_name.len, max_transaction_len);
        @memcpy(result.transaction[0..tx_len], transaction_name[0..tx_len]);
        result.transaction_len = @intCast(tx_len);
        const msg_len = @min(source.len, max_message_len);
        @memcpy(result.message[0..msg_len], source[0..msg_len]);
        result.message_len = @intCast(msg_len);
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
    latency: CompactHistogram = .{},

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

    pub fn matchesName(self: *const TransactionMetrics, name: []const u8) bool {
        if (self.name_len != name.len) return false;
        return std.mem.eql(u8, self.name[0..self.name_len], name);
    }

    pub fn merge(self: *TransactionMetrics, other: *const TransactionMetrics) void {
        self.started += other.started;
        self.succeeded += other.succeeded;
        self.failed += other.failed;
        self.canceled += other.canceled;
        self.latency.merge(&other.latency);
    }
};

/// Bounded, lazily grown transaction table shared by `Shard`, `StageMetrics`,
/// and `Report`. Keeps per-VU memory proportional to actual distinct
/// transactions (typically 1-4) while enforcing `limits.max_transactions`.
pub const TransactionTable = struct {
    entries: std.ArrayList(TransactionMetrics) = .empty,
    cardinality_overflow: u64 = 0,
    last_index: usize = 0,

    pub fn deinit(self: *TransactionTable, allocator: std.mem.Allocator) void {
        self.entries.deinit(allocator);
        self.* = .{};
    }

    pub fn clearRetainingCapacity(self: *TransactionTable) void {
        self.entries.clearRetainingCapacity();
        self.cardinality_overflow = 0;
        self.last_index = 0;
    }

    pub fn slice(self: *const TransactionTable) []const TransactionMetrics {
        return self.entries.items;
    }

    pub fn count(self: *const TransactionTable) usize {
        return self.entries.items.len;
    }

    pub fn find(self: *const TransactionTable, name: []const u8) ?*const TransactionMetrics {
        for (self.entries.items) |*entry| {
            if (entry.matchesName(name)) return entry;
        }
        return null;
    }

    pub fn getOrPut(
        self: *TransactionTable,
        allocator: std.mem.Allocator,
        name: []const u8,
    ) ?*TransactionMetrics {
        if (name.len == 0) return null;
        if (name.len > limits.max_metric_name_bytes) return self.overflowEntry(allocator, 1);

        if (self.last_index < self.entries.items.len) {
            const cached = &self.entries.items[self.last_index];
            if (cached.matchesName(name)) return cached;
        }
        for (self.entries.items, 0..) |*entry, idx| {
            if (entry.matchesName(name)) {
                self.last_index = idx;
                return entry;
            }
        }
        if (self.entries.items.len < limits.max_transactions - 1 or
            std.mem.eql(u8, name, TransactionMetrics.overflow_name))
        {
            const entry = self.appendEntry(allocator, name) orelse return null;
            self.last_index = self.entries.items.len - 1;
            return entry;
        }
        return self.overflowEntry(allocator, 1);
    }

    pub fn mergeEntry(
        self: *TransactionTable,
        allocator: std.mem.Allocator,
        source: *const TransactionMetrics,
    ) void {
        const name = source.nameSlice();
        for (self.entries.items) |*entry| {
            if (entry.matchesName(name)) {
                entry.merge(source);
                return;
            }
        }
        if (self.entries.items.len < limits.max_transactions - 1 or
            std.mem.eql(u8, name, TransactionMetrics.overflow_name))
        {
            if (self.appendEntry(allocator, name)) |entry| {
                entry.merge(source);
            }
            return;
        }
        if (self.overflowEntry(allocator, source.started)) |overflow| {
            overflow.merge(source);
        }
    }

    pub fn mergeTable(self: *TransactionTable, allocator: std.mem.Allocator, other: *const TransactionTable) void {
        self.cardinality_overflow += other.cardinality_overflow;
        for (other.entries.items) |*entry| self.mergeEntry(allocator, entry);
    }

    fn overflowEntry(
        self: *TransactionTable,
        allocator: std.mem.Allocator,
        overflow_increment: u64,
    ) ?*TransactionMetrics {
        self.cardinality_overflow += overflow_increment;
        for (self.entries.items, 0..) |*entry, idx| {
            if (std.mem.eql(u8, entry.nameSlice(), TransactionMetrics.overflow_name)) {
                self.last_index = idx;
                return entry;
            }
        }
        const entry = self.appendEntry(allocator, TransactionMetrics.overflow_name) orelse return null;
        self.last_index = self.entries.items.len - 1;
        return entry;
    }

    fn appendEntry(self: *TransactionTable, allocator: std.mem.Allocator, name: []const u8) ?*TransactionMetrics {
        std.debug.assert(self.entries.items.len < limits.max_transactions);
        self.entries.append(allocator, .init(name)) catch {
            self.cardinality_overflow += 1;
            return null;
        };
        return &self.entries.items[self.entries.items.len - 1];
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

    pub fn hasActivity(self: *const WebSocketMetrics) bool {
        return self.connections_opened > 0 or
            self.connections_closed > 0 or
            self.active_connections > 0 or
            self.peak_active_connections > 0 or
            self.messages_sent > 0 or
            self.messages_received > 0 or
            self.pings_sent > 0 or
            self.reconnect_attempts > 0;
    }

    pub fn merge(self: *WebSocketMetrics, other: *const WebSocketMetrics) void {
        self.connections_opened += other.connections_opened;
        self.connections_closed += other.connections_closed;
        self.peak_active_connections = @max(self.peak_active_connections, other.peak_active_connections);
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

    pub fn hasActivity(self: *const TcpMetrics) bool {
        return self.connections_opened > 0 or
            self.connections_closed > 0 or
            self.active_connections > 0 or
            self.peak_active_connections > 0 or
            self.bytes_sent > 0 or
            self.bytes_received > 0;
    }

    pub fn merge(self: *TcpMetrics, other: *const TcpMetrics) void {
        self.connections_opened += other.connections_opened;
        self.connections_closed += other.connections_closed;
        self.peak_active_connections = @max(self.peak_active_connections, other.peak_active_connections);
        self.bytes_sent += other.bytes_sent;
        self.bytes_received += other.bytes_received;
    }
};

/// Live protocol gauges with independent cache-line alignment per atomic to
/// avoid false sharing between hot active counters and read-mostly peaks.
pub const ProtocolState = struct {
    websocket_active: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(0),
    websocket_peak: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(0),
    tcp_active: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(0),
    tcp_peak: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(0),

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

    pub fn finishStage(self: *ProtocolState, websocket: *WebSocketMetrics, tcp: *TcpMetrics) void {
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

    allocator: std.mem.Allocator align(std.atomic.cache_line),
    started: u64 = 0,
    succeeded: u64 = 0,
    failed: u64 = 0,
    canceled: u64 = 0,
    bytes_sent: u64 = 0,
    bytes_received: u64 = 0,
    latency: HdrHistogram = .{},
    queue_delay: ?*HdrHistogram = null,
    queue_delay_dropped: u64 = 0,
    error_samples: [max_error_samples]ErrorSample = @splat(.{}),
    error_sample_count: usize = 0,
    last_error_cause: ?ErrorCause = null,
    last_recorded_error: ?anyerror = null,
    transactions: TransactionTable = .{},
    websocket: WebSocketMetrics = .{},
    tcp: TcpMetrics = .{},

    pub fn init(allocator: std.mem.Allocator) Shard {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Shard) void {
        if (self.queue_delay) |q| self.allocator.destroy(q);
        self.transactions.deinit(self.allocator);
        self.* = undefined;
    }

    /// Resets counters and histograms while retaining heap allocations so
    /// multi-stage closed/open VU reuse does zero per-stage allocation churn.
    pub fn reset(self: *Shard) void {
        self.started = 0;
        self.succeeded = 0;
        self.failed = 0;
        self.canceled = 0;
        self.bytes_sent = 0;
        self.bytes_received = 0;
        self.latency.reset();
        if (self.queue_delay) |q| q.reset();
        self.queue_delay_dropped = 0;
        self.error_sample_count = 0;
        self.last_error_cause = null;
        self.last_recorded_error = null;
        self.transactions.clearRetainingCapacity();
        self.websocket = .{};
        self.tcp = .{};
    }

    pub fn recordTransactionSuccess(
        self: *Shard,
        transaction: []const u8,
        latency_us: u64,
        record_global: bool,
    ) void {
        const bounded = @min(latency_us, HdrHistogram.highest_trackable_us);
        const bucket_index = HdrHistogram.indexFor(bounded);
        if (record_global) {
            self.started += 1;
            self.succeeded += 1;
            self.latency.recordPrecomputed(bucket_index, latency_us);
        }

        if (self.transactions.getOrPut(self.allocator, transaction)) |entry| {
            entry.started += 1;
            entry.succeeded += 1;
            entry.latency.recordFromHdrIndex(bucket_index, latency_us);
        }
    }

    pub fn recordFailure(self: *Shard, latency_us: u64, code: ErrorCode, message: []const u8) void {
        self.recordTransactionFailure("", latency_us, code, message, true);
    }

    pub fn recordTransactionFailure(
        self: *Shard,
        transaction: []const u8,
        latency_us: u64,
        code: ErrorCode,
        message: []const u8,
        record_global: bool,
    ) void {
        const bounded = @min(latency_us, HdrHistogram.highest_trackable_us);
        const bucket_index = HdrHistogram.indexFor(bounded);
        if (record_global) {
            self.started += 1;
            self.failed += 1;
            self.latency.recordPrecomputed(bucket_index, latency_us);

            if (self.error_sample_count < self.error_samples.len) {
                self.error_samples[self.error_sample_count] = .initTransaction(transaction, code, message);
                self.error_sample_count += 1;
            }
        }
        if (self.transactions.getOrPut(self.allocator, transaction)) |entry| {
            entry.started += 1;
            entry.failed += 1;
            entry.latency.recordFromHdrIndex(bucket_index, latency_us);
        }
    }

    pub fn recordCanceled(self: *Shard) void {
        self.recordTransactionCanceled("", true);
    }

    pub fn recordTransactionCanceled(self: *Shard, transaction: []const u8, record_global: bool) void {
        if (record_global) {
            self.started += 1;
            self.canceled += 1;
        }
        if (self.transactions.getOrPut(self.allocator, transaction)) |entry| {
            entry.started += 1;
            entry.canceled += 1;
        }
    }

    pub fn noteErrorCause(self: *Shard, mapped: anyerror, cause: anyerror) void {
        self.last_error_cause = .{ .mapped = mapped, .cause = cause };
    }

    pub fn clearErrorCause(self: *Shard) void {
        self.last_error_cause = null;
        self.last_recorded_error = null;
    }

    pub fn noteRecordedError(self: *Shard, err: anyerror) void {
        self.last_recorded_error = err;
    }

    pub fn consumeRecordedError(self: *Shard, err: anyerror) bool {
        const recorded = self.last_recorded_error;
        self.last_recorded_error = null;
        return recorded != null and recorded.? == err;
    }

    pub fn takeErrorCause(self: *Shard, mapped: anyerror) ?anyerror {
        const captured = self.last_error_cause orelse return null;
        self.last_error_cause = null;
        return if (captured.mapped == mapped) captured.cause else null;
    }

    pub fn recordQueueDelay(self: *Shard, delay_us: u64) void {
        const q = self.queue_delay orelse blk: {
            const allocated = self.allocator.create(HdrHistogram) catch {
                self.queue_delay_dropped += 1;
                return;
            };
            allocated.* = .{};
            self.queue_delay = allocated;
            break :blk allocated;
        };
        q.record(delay_us);
    }

    pub fn errorSamples(self: *const Shard) []const ErrorSample {
        return self.error_samples[0..self.error_sample_count];
    }
};

test "TransactionTable distinguishes equal-length names backed by a reused stack buffer" {
    var table: TransactionTable = .{};
    defer table.deinit(std.testing.allocator);

    var buf: [16]u8 = undefined;
    const first_name = try std.fmt.bufPrint(&buf, "get", .{});
    const first = table.getOrPut(std.testing.allocator, first_name).?;
    first.succeeded += 1;

    // Overwrite the exact same buffer address with another 3-byte name.
    const second_name = try std.fmt.bufPrint(&buf, "put", .{});
    const second = table.getOrPut(std.testing.allocator, second_name).?;
    second.succeeded += 2;

    try std.testing.expectEqual(@as(usize, 2), table.count());
    try std.testing.expectEqual(@as(u64, 1), table.find("get").?.succeeded);
    try std.testing.expectEqual(@as(u64, 2), table.find("put").?.succeeded);
}
