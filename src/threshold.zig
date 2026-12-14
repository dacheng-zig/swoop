const std = @import("std");
const limits = @import("limits.zig");

pub const Metric = enum {
    latency_p99_us,
    error_rate,
    actual_start_ratio,
};

pub const Comparison = enum {
    less_than,
    at_least,
};

pub const Summary = struct {
    latency_count: u64 = 0,
    latency_p99_us: u64 = 0,
    completed: u64 = 0,
    failed: u64 = 0,
    planned_starts: u64 = 0,
    actual_starts: u64 = 0,
    latency_complete: bool = true,
};

pub const Scope = struct {
    stage: ?[]const u8 = null,
    transaction: ?[]const u8 = null,

    pub fn validate(self: Scope) !void {
        if (self.stage) |name| {
            if (name.len == 0 or name.len > limits.max_metric_name_bytes) return error.InvalidThreshold;
        }
        if (self.transaction) |name| {
            if (name.len == 0 or name.len > limits.max_metric_name_bytes) return error.InvalidThreshold;
        }
    }
};

pub const Result = struct {
    metric: Metric = .latency_p99_us,
    comparison: Comparison = .less_than,
    limit: f64 = 0,
    observed: f64 = 0,
    passed: bool = false,
    stage: [limits.max_metric_name_bytes]u8 = @splat(0),
    stage_len: u8 = 0,
    transaction: [limits.max_metric_name_bytes]u8 = @splat(0),
    transaction_len: u8 = 0,

    pub fn stageSlice(self: *const Result) ?[]const u8 {
        return if (self.stage_len == 0) null else self.stage[0..self.stage_len];
    }

    pub fn transactionSlice(self: *const Result) ?[]const u8 {
        return if (self.transaction_len == 0) null else self.transaction[0..self.transaction_len];
    }

    fn setScope(self: *Result, scope_value: Scope) void {
        if (scope_value.stage) |name| {
            @memcpy(self.stage[0..name.len], name);
            self.stage_len = @intCast(name.len);
        }
        if (scope_value.transaction) |name| {
            @memcpy(self.transaction[0..name.len], name);
            self.transaction_len = @intCast(name.len);
        }
    }
};

pub const Threshold = union(enum) {
    latency_p99_us: struct { less_than: u64, scope: Scope = .{} },
    error_rate: struct { less_than: f64, scope: Scope = .{} },
    actual_start_ratio: struct { at_least: f64, stage: ?[]const u8 = null },

    pub fn validate(self: Threshold) !void {
        const scope_value = self.scope();
        try scope_value.validate();
        switch (self) {
            .latency_p99_us => |condition| {
                if (condition.less_than == 0) return error.InvalidThreshold;
            },
            .error_rate => |condition| try validateRatio(condition.less_than),
            .actual_start_ratio => |condition| try validateRatio(condition.at_least),
        }
    }

    pub fn evaluate(self: Threshold, summary: Summary) Result {
        var result: Result = switch (self) {
            .latency_p99_us => |condition| .{
                .metric = .latency_p99_us,
                .comparison = .less_than,
                .limit = @floatFromInt(condition.less_than),
                .observed = @floatFromInt(summary.latency_p99_us),
                .passed = summary.latency_count > 0 and summary.latency_complete and summary.latency_p99_us < condition.less_than,
            },
            .error_rate => |condition| errorRateResult(condition.less_than, summary),
            .actual_start_ratio => |condition| arrivalRatioResult(condition.at_least, summary),
        };
        result.setScope(self.scope());
        return result;
    }

    pub fn scope(self: Threshold) Scope {
        return switch (self) {
            .latency_p99_us => |condition| condition.scope,
            .error_rate => |condition| condition.scope,
            .actual_start_ratio => |condition| .{ .stage = condition.stage },
        };
    }

    fn validateRatio(value: f64) !void {
        if (!std.math.isFinite(value) or value <= 0 or value > 1) return error.InvalidThreshold;
    }

    fn errorRateResult(limit: f64, summary: Summary) Result {
        const observed = if (summary.completed > 0)
            @as(f64, @floatFromInt(summary.failed)) / @as(f64, @floatFromInt(summary.completed))
        else
            0;
        return .{
            .metric = .error_rate,
            .comparison = .less_than,
            .limit = limit,
            .observed = observed,
            .passed = summary.completed > 0 and observed < limit,
        };
    }

    fn arrivalRatioResult(limit: f64, summary: Summary) Result {
        const observed = if (summary.planned_starts > 0)
            @as(f64, @floatFromInt(summary.actual_starts)) / @as(f64, @floatFromInt(summary.planned_starts))
        else
            0;
        return .{
            .metric = .actual_start_ratio,
            .comparison = .at_least,
            .limit = limit,
            .observed = observed,
            .passed = summary.planned_starts > 0 and observed >= limit,
        };
    }
};

test "typed thresholds use strict metric-specific comparisons" {
    const summary: Summary = .{
        .latency_count = 10,
        .latency_p99_us = 199_999,
        .completed = 1000,
        .failed = 1,
        .planned_starts = 100,
        .actual_starts = 99,
    };

    const latency = (Threshold{ .latency_p99_us = .{ .less_than = 200_000 } }).evaluate(summary);
    try std.testing.expect(latency.passed);
    try std.testing.expectEqual(Metric.latency_p99_us, latency.metric);
    try std.testing.expectEqual(Comparison.less_than, latency.comparison);
    try std.testing.expectEqual(@as(f64, 199_999), latency.observed);

    const error_rate = (Threshold{ .error_rate = .{ .less_than = 0.001 } }).evaluate(summary);
    try std.testing.expect(!error_rate.passed);
    try std.testing.expectEqual(@as(f64, 0.001), error_rate.observed);

    const arrival = (Threshold{ .actual_start_ratio = .{ .at_least = 0.99 } }).evaluate(summary);
    try std.testing.expect(arrival.passed);
    try std.testing.expectEqual(Comparison.at_least, arrival.comparison);
    try std.testing.expectEqual(@as(f64, 0.99), arrival.observed);
}

test "thresholds fail when their metric has no observations" {
    const empty: Summary = .{};

    try std.testing.expect(!(Threshold{ .latency_p99_us = .{ .less_than = 1 } }).evaluate(empty).passed);
    try std.testing.expect(!(Threshold{ .error_rate = .{ .less_than = 1 } }).evaluate(empty).passed);
    try std.testing.expect(!(Threshold{ .actual_start_ratio = .{ .at_least = 0.01 } }).evaluate(empty).passed);
}

test "threshold definitions reject unusable limits" {
    try std.testing.expectError(error.InvalidThreshold, (Threshold{ .latency_p99_us = .{ .less_than = 0 } }).validate());
    try std.testing.expectError(error.InvalidThreshold, (Threshold{ .error_rate = .{ .less_than = 0 } }).validate());
    try std.testing.expectError(error.InvalidThreshold, (Threshold{ .error_rate = .{ .less_than = std.math.nan(f64) } }).validate());
    try std.testing.expectError(error.InvalidThreshold, (Threshold{ .actual_start_ratio = .{ .at_least = 1.01 } }).validate());

    try (Threshold{ .latency_p99_us = .{ .less_than = 1 } }).validate();
    try (Threshold{ .error_rate = .{ .less_than = 1 } }).validate();
    try (Threshold{ .actual_start_ratio = .{ .at_least = 1 } }).validate();
}
