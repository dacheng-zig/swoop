//! Swoop: Zig-native single-machine load testing framework.
//!
//! Public facade exposing a small, orthogonal surface area while keeping
//! internal machinery (transport plumbing, histograms, shards, engine internals)
//! encapsulated inside deep, strictly acyclic modules.

const std = @import("std");
const limits = @import("limits.zig");
const target = @import("target.zig");
const histogram = @import("histogram.zig");
const telemetry = @import("telemetry.zig");
const threshold = @import("threshold.zig");
const plan_mod = @import("plan.zig");
const evidence = @import("evidence.zig");
const resource = @import("resource.zig");
const report_mod = @import("report.zig");
const transport = @import("transport.zig");
const engine = @import("engine.zig");
const runner = @import("runner.zig");
const vu_mod = @import("vu.zig");

// Protocol & formatting namespaces
pub const http = @import("http.zig");
pub const ws = @import("ws.zig");
pub const tcp = @import("tcp.zig");
pub const format = @import("format.zig");

// Core execution & configuration
pub const Options = engine.Options;
pub const Plan = plan_mod.Plan;
pub const Stage = plan_mod.Stage;
pub const TlsVerification = target.TlsVerification;
pub const Timeouts = transport.Timeouts;
pub const Threshold = threshold.Threshold;
pub const ThresholdResult = threshold.Result;
pub const Evidence = evidence.Input;
pub const SaturationEvidence = evidence.SaturationEvidence;

// Runner & CLI options
pub const RunnerOptions = runner.Options;
pub const OutputFormat = runner.OutputFormat;
pub const Executors = runner.Executors;
pub const parseExecutors = runner.parseExecutors;

// Scenario execution context
pub const Vu = vu_mod.Vu;
pub const TransactionScope = vu_mod.TransactionScope;

// Reports & telemetry types
pub const Report = report_mod.Report;
pub const StageMetrics = report_mod.StageMetrics;
pub const Verdict = report_mod.Verdict;
pub const Conclusion = report_mod.Conclusion;
pub const Saturation = report_mod.Saturation;
pub const ErrorCode = telemetry.ErrorCode;
pub const ErrorSample = telemetry.ErrorSample;
pub const TransactionMetrics = telemetry.TransactionMetrics;
pub const WebSocketMetrics = telemetry.WebSocketMetrics;
pub const TcpMetrics = telemetry.TcpMetrics;

// Entrypoints
pub const run = engine.run;
pub const runWithOptions = engine.runWithOptions;
pub const validateOptions = engine.validateOptions;
pub const runMain = runner.runMain;
pub const runMainWithOptions = runner.runMainWithOptions;

test "core runtime structs keep stack footprints compact and coroutine-safe" {
    try std.testing.expect(@sizeOf(telemetry.CompactHistogram) <= 2880);
    try std.testing.expect(@sizeOf(telemetry.Shard) <= 16 * 1024);
    try std.testing.expect(@alignOf(telemetry.Shard) >= std.atomic.cache_line);
    try std.testing.expectEqual(@as(usize, 0), @sizeOf(telemetry.Shard) % std.atomic.cache_line);
    try std.testing.expect(@sizeOf(Report) <= 20 * 1024);
    try std.testing.expect(@sizeOf(http.Client) <= 128);
    try std.testing.expect(@sizeOf(http.Client.Response) <= 512);
}

test {
    _ = limits;
    _ = target;
    _ = histogram;
    _ = telemetry;
    _ = threshold;
    _ = plan_mod;
    _ = evidence;
    _ = resource;
    _ = report_mod;
    _ = format;
    _ = transport;
    _ = http;
    _ = ws;
    _ = tcp;
    _ = engine;
    _ = runner;
    _ = vu_mod;
}
