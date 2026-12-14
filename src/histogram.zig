//! Fixed-bound logarithmic latency histograms for microsecond observations.
//!
//! Both `HdrHistogram` and `CompactHistogram` are instantiations of a single
//! division-free `LogHistogram(sub_bucket_bits, CountT)` template:
//! - `HdrHistogram = LogHistogram(6, u64)`: 1/64 relative precision (<= 1.56%
//!   above 127us, exact 1us for 0..127us), 1344 buckets (`10,752 B`).
//! - `CompactHistogram = LogHistogram(5, u32)`: 1/32 relative precision
//!   (<= 3.125% above 63us, exact 1us for 0..63us), 704 buckets (`2,816 B`),
//!   O(1) branchless hot-path recording with no sparse-to-dense precision cliff.
//!
//! Both histograms report inclusive bucket upper bounds so latency thresholds
//! never pass optimistically from quantization rounding.

const std = @import("std");

pub fn LogHistogram(comptime sub_bucket_bits: u6, comptime CountT: type) type {
    return struct {
        pub const highest_trackable_us: u64 = 60 * 1_000_000;
        pub const sub_bucket_count: usize = 1 << sub_bucket_bits;
        const highest_exponent: usize = std.math.log2_int(u64, highest_trackable_us);
        pub const counts_len: usize = sub_bucket_count +
            (highest_exponent - sub_bucket_bits + 1) * sub_bucket_count;

        const Self = @This();

        counts: [counts_len]CountT = @splat(0),
        total_count: u64 = 0,
        overflow_count: u64 = 0,
        storage_overflow_count: u64 = 0,
        max_us: u64 = 0,

        pub fn record(self: *Self, value_us: u64) void {
            const bounded = @min(value_us, highest_trackable_us);
            self.recordPrecomputed(indexFor(bounded), value_us);
        }

        pub fn recordPrecomputed(self: *Self, bucket_index: u16, value_us: u64) void {
            if (value_us > highest_trackable_us) self.overflow_count += 1;
            self.recordIndex(bucket_index, value_us);
        }

        pub fn recordIndex(self: *Self, bucket_index: u16, value_us: u64) void {
            self.addBucket(bucket_index, 1);
            self.max_us = @max(self.max_us, value_us);
        }

        /// Records an observation using an already-computed `HdrHistogram` bucket
        /// index, avoiding redundant `log2_int` work on the hot path.
        pub fn recordFromHdrIndex(self: *Self, hdr_index: u16, value_us: u64) void {
            self.recordPrecomputed(convertFromHdrIndex(hdr_index), value_us);
        }

        pub fn reset(self: *Self) void {
            if (self.total_count == 0) return;
            @memset(&self.counts, 0);
            self.total_count = 0;
            self.overflow_count = 0;
            self.storage_overflow_count = 0;
            self.max_us = 0;
        }

        pub fn merge(self: *Self, other: *const Self) void {
            if (other.total_count == 0) return;
            for (&self.counts, other.counts) |*dest, source| {
                if (source != 0) self.storage_overflow_count += addCount(dest, source);
            }
            self.total_count += other.total_count;
            self.overflow_count += other.overflow_count;
            self.storage_overflow_count += other.storage_overflow_count;
            self.max_us = @max(self.max_us, other.max_us);
        }

        pub fn mergeFull(self: *Self, other: *const HdrHistogram) void {
            if (other.total_count == 0) return;
            for (other.counts, 0..) |count, hdr_index| {
                if (count != 0) self.addBucket(convertFromHdrIndex(@intCast(hdr_index)), count);
            }
            self.overflow_count += other.overflow_count;
            self.storage_overflow_count += other.storage_overflow_count;
            self.max_us = @max(self.max_us, other.max_us);
        }

        pub fn percentile(self: *const Self, percentile_value: f64) u64 {
            if (self.total_count == 0) return 0;
            const rank = percentileRank(self.total_count, percentile_value);
            var seen: u64 = 0;
            for (self.counts, 0..) |count, index| {
                seen += count;
                if (seen >= rank) return upperValueForIndex(index);
            }
            return @min(self.max_us, highest_trackable_us);
        }

        pub fn complete(self: *const Self) bool {
            return self.storage_overflow_count == 0;
        }

        pub fn relativeErrorUpperBound() f64 {
            return 1.0 / @as(f64, @floatFromInt(sub_bucket_count));
        }

        pub fn indexFor(value: u64) u16 {
            if (value < sub_bucket_count) return @intCast(value);
            const exponent: u6 = @intCast(std.math.log2_int(u64, value));
            const shift: u6 = exponent - sub_bucket_bits;
            const offset: usize = @intCast((value >> shift) - sub_bucket_count);
            return @intCast(sub_bucket_count + (@as(usize, exponent) - sub_bucket_bits) * sub_bucket_count + offset);
        }

        pub fn lowerValueForIndex(index: usize) u64 {
            if (index < sub_bucket_count) return index;
            const adjusted = index - sub_bucket_count;
            const shift: u6 = @intCast(adjusted >> sub_bucket_bits);
            const offset: u64 = adjusted & (sub_bucket_count - 1);
            return (sub_bucket_count + offset) << shift;
        }

        pub fn upperValueForIndex(index: usize) u64 {
            if (index < sub_bucket_count) return index;
            const adjusted = index - sub_bucket_count;
            const shift: u6 = @intCast(adjusted >> sub_bucket_bits);
            const offset: u64 = adjusted & (sub_bucket_count - 1);
            const lower = (sub_bucket_count + offset) << shift;
            const step = @as(u64, 1) << shift;
            return @min(lower + step - 1, highest_trackable_us);
        }

        pub fn convertFromHdrIndex(hdr_index: u16) u16 {
            if (comptime sub_bucket_bits == 6) return hdr_index;
            comptime std.debug.assert(sub_bucket_bits < 6);
            const diff: u4 = 6 - sub_bucket_bits;
            const hdr_exact: u16 = 1 << 6;
            if (hdr_index < hdr_exact) return indexFor(hdr_index);
            const hdr_adjusted = hdr_index - hdr_exact;
            const hdr_shift: u16 = hdr_adjusted >> 6;
            const hdr_offset: u16 = hdr_adjusted & (hdr_exact - 1);
            const target_exponent: usize = 6 + @as(usize, hdr_shift);
            const target_offset: usize = @as(usize, hdr_offset >> diff);
            return @intCast(sub_bucket_count + (target_exponent - sub_bucket_bits) * sub_bucket_count + target_offset);
        }

        fn addBucket(self: *Self, bucket_index: u16, count: u64) void {
            self.storage_overflow_count += addCount(&self.counts[bucket_index], count);
            self.total_count += count;
        }

        fn addCount(destination: *CountT, count: u64) u64 {
            if (comptime CountT == u64) {
                destination.* += count;
                return 0;
            }
            const available: u64 = std.math.maxInt(CountT) - destination.*;
            const stored = @min(count, available);
            destination.* += @intCast(stored);
            return count - stored;
        }
    };
}

pub const HdrHistogram = LogHistogram(6, u64);
pub const CompactHistogram = LogHistogram(5, u32);

fn percentileRank(total_count: u64, percentile_value: f64) u64 {
    const bounded = std.math.clamp(percentile_value, 0, 100);
    const rank_float = @ceil((bounded / 100.0) * @as(f64, @floatFromInt(total_count)));
    return @max(1, @as(u64, @intFromFloat(rank_float)));
}

test "HdrHistogram keeps small values exact and uses consistent upper bounds" {
    var h: HdrHistogram = .{};
    h.record(0);
    h.record(7);
    h.record(127);
    try std.testing.expectEqual(@as(u64, 0), h.percentile(1));
    try std.testing.expectEqual(@as(u64, 7), h.percentile(50));
    try std.testing.expectEqual(@as(u64, 127), h.percentile(100));

    var upper: HdrHistogram = .{};
    upper.record(1030);
    try std.testing.expectEqual(@as(u64, 1039), upper.percentile(100));

    var max_h: HdrHistogram = .{};
    max_h.record(HdrHistogram.highest_trackable_us);
    max_h.record(HdrHistogram.highest_trackable_us + 99);
    try std.testing.expectEqual(@as(u64, 1), max_h.overflow_count);
    try std.testing.expectEqual(HdrHistogram.highest_trackable_us, max_h.percentile(100));
}

test "histogram reports ordered percentiles and overflow" {
    var h: HdrHistogram = .{};
    h.record(10);
    h.record(20);
    h.record(30);
    h.record(HdrHistogram.highest_trackable_us + 1);

    try std.testing.expectEqual(@as(u64, 4), h.total_count);
    try std.testing.expectEqual(@as(u64, 1), h.overflow_count);
    try std.testing.expect(h.percentile(50) >= 10);
    try std.testing.expect(h.percentile(50) <= h.percentile(99));
}

test "CompactHistogram delivers uniform 1/32 precision without a sparse-to-dense cliff" {
    var h: CompactHistogram = .{};
    for (0..1200) |index| h.record(100 + (index % 220) * 5);

    try std.testing.expect(h.complete());
    try std.testing.expectEqual(@as(u64, 1200), h.total_count);
    try std.testing.expectEqual(@as(f64, 1.0 / 32.0), CompactHistogram.relativeErrorUpperBound());
    try std.testing.expect(h.percentile(99) >= 1150);
    try std.testing.expect(h.percentile(99) <= 1215);

    // Wide latency spreads preserve uniform 1/32 precision everywhere.
    var wide: CompactHistogram = .{};
    for (64..128) |value| wide.record(value);
    for (0..64) |offset| wide.record(128 + offset * 2);
    for (0..64) |offset| wide.record(256 + offset * 4);
    wide.record(1030);
    try std.testing.expectEqual(@as(u64, 193), wide.total_count);
    try std.testing.expect(wide.complete());
    try std.testing.expectEqual(@as(u64, 1055), wide.percentile(100));
}

test "CompactHistogram convertFromHdrIndex matches direct indexFor across the full range" {
    const samples = [_]u64{
        0,      1,         31,                                32, 33, 63, 64, 65, 66, 127, 128, 129, 255, 256, 1023, 1024, 1030,
        10_000, 1_000_000, HdrHistogram.highest_trackable_us,
    };
    for (samples) |value| {
        const hdr_index = HdrHistogram.indexFor(value);
        try std.testing.expectEqual(
            CompactHistogram.indexFor(value),
            CompactHistogram.convertFromHdrIndex(hdr_index),
        );
    }
}

test "CompactHistogram merges full HdrHistogram losslessly within 1/32 bounds" {
    var full: HdrHistogram = .{};
    for (64..128) |value| full.record(value);
    for (0..64) |offset| full.record(128 + offset * 2);
    for (0..64) |offset| full.record(256 + offset * 4);

    var compact: CompactHistogram = .{};
    compact.mergeFull(&full);

    try std.testing.expectEqual(full.total_count, compact.total_count);
    try std.testing.expect(compact.complete());
    try std.testing.expect(compact.percentile(99) >= full.percentile(99));
}

test "fuzz CompactHistogram preserves monotonicity, conservative upper bounds, and merge commutativity" {
    const Fuzz = struct {
        fn check(_: void, smith: *std.testing.Smith) !void {
            var a: CompactHistogram = .{};
            var b: CompactHistogram = .{};
            var max_seen: u64 = 0;

            var n: usize = 0;
            while (n < 64 and !smith.eos()) : (n += 1) {
                const raw = smith.value(u32);
                const val: u64 = @as(u64, raw) % (CompactHistogram.highest_trackable_us + 1000);
                max_seen = @max(max_seen, val);
                if ((n & 1) == 0) a.record(val) else b.record(val);
            }
            if (n == 0) return;

            var ab: CompactHistogram = .{};
            ab.merge(&a);
            ab.merge(&b);
            var ba: CompactHistogram = .{};
            ba.merge(&b);
            ba.merge(&a);

            try std.testing.expectEqual(ab.total_count, ba.total_count);
            try std.testing.expectEqual(@as(u64, n), ab.total_count);
            try std.testing.expect(ab.percentile(50) <= ab.percentile(90));
            try std.testing.expect(ab.percentile(90) <= ab.percentile(99));
            try std.testing.expect(ab.percentile(99) <= ab.percentile(100));
            try std.testing.expect(ab.percentile(100) >= @min(max_seen, CompactHistogram.highest_trackable_us));
            try std.testing.expectEqual(ab.percentile(50), ba.percentile(50));
            try std.testing.expectEqual(ab.percentile(99), ba.percentile(99));
            try std.testing.expectEqual(ab.percentile(100), ba.percentile(100));
        }
    };
    try std.testing.fuzz({}, Fuzz.check, .{
        .corpus = &.{
            &.{ 0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 4, 0 },
            &.{ 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0 },
        },
    });
}
