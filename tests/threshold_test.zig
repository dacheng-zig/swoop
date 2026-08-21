const std = @import("std");
const swoop = @import("swoop");

test "typed thresholds use strict metric-specific comparisons" {
    const summary: swoop.threshold.Summary = .{
        .latency_count = 10,
        .latency_p99_us = 199_999,
        .completed = 1000,
        .failed = 1,
        .planned_starts = 100,
        .actual_starts = 99,
    };

    const latency = (swoop.Threshold{ .latency_p99_us = .{ .less_than = 200_000 } }).evaluate(summary);
    try std.testing.expect(latency.passed);
    try std.testing.expectEqual(swoop.threshold.Metric.latency_p99_us, latency.metric);
    try std.testing.expectEqual(swoop.threshold.Comparison.less_than, latency.comparison);
    try std.testing.expectEqual(@as(f64, 199_999), latency.observed);

    const error_rate = (swoop.Threshold{ .error_rate = .{ .less_than = 0.001 } }).evaluate(summary);
    try std.testing.expect(!error_rate.passed);
    try std.testing.expectEqual(@as(f64, 0.001), error_rate.observed);

    const arrival = (swoop.Threshold{ .actual_start_ratio = .{ .at_least = 0.99 } }).evaluate(summary);
    try std.testing.expect(arrival.passed);
    try std.testing.expectEqual(swoop.threshold.Comparison.at_least, arrival.comparison);
    try std.testing.expectEqual(@as(f64, 0.99), arrival.observed);
}

test "thresholds fail when their metric has no observations" {
    const empty: swoop.threshold.Summary = .{};

    try std.testing.expect(!(swoop.Threshold{ .latency_p99_us = .{ .less_than = 1 } }).evaluate(empty).passed);
    try std.testing.expect(!(swoop.Threshold{ .error_rate = .{ .less_than = 1 } }).evaluate(empty).passed);
    try std.testing.expect(!(swoop.Threshold{ .actual_start_ratio = .{ .at_least = 0.01 } }).evaluate(empty).passed);
}

test "threshold definitions reject unusable limits" {
    try std.testing.expectError(error.InvalidThreshold, (swoop.Threshold{ .latency_p99_us = .{ .less_than = 0 } }).validate());
    try std.testing.expectError(error.InvalidThreshold, (swoop.Threshold{ .error_rate = .{ .less_than = 0 } }).validate());
    try std.testing.expectError(error.InvalidThreshold, (swoop.Threshold{ .error_rate = .{ .less_than = std.math.nan(f64) } }).validate());
    try std.testing.expectError(error.InvalidThreshold, (swoop.Threshold{ .actual_start_ratio = .{ .at_least = 1.01 } }).validate());

    try (swoop.Threshold{ .latency_p99_us = .{ .less_than = 1 } }).validate();
    try (swoop.Threshold{ .error_rate = .{ .less_than = 1 } }).validate();
    try (swoop.Threshold{ .actual_start_ratio = .{ .at_least = 1 } }).validate();
}
