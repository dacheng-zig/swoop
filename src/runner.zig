//! CLI runner entrypoint: parses `--format` and `--executors`, boots `zio`,
//! executes a scenario, writes the report, and maps threshold results to exit code.

const std = @import("std");
const zio = @import("zio");
const report_mod = @import("report.zig");
const format_mod = @import("format.zig");
const engine = @import("engine.zig");

pub const OutputFormat = enum {
    text,
    json,
};

pub const Executors = @FieldType(zio.RuntimeOptions, "executors");

pub const Options = struct {
    output_format: OutputFormat = .text,
    executors: Executors = .exact(1),
};

fn exitCode(rep: *const report_mod.Report) u8 {
    return if (rep.thresholdsPassed()) 0 else 2;
}

/// Runs a scenario from `main`, using its declared `pub const options` (and
/// optional `pub const runner_options`) with strict CLI overrides for
/// `--format` and `--executors`. Unknown flags return `error.UnknownArgument`.
pub fn runMain(scenario: anytype, init: std.process.Init) !u8 {
    const resolved_options = engine.defaultOptionsFor(scenario);
    const ScenarioT = if (@TypeOf(scenario) == type) scenario else engine.ScenarioType(@TypeOf(scenario));
    var runner_options: Options = if (@hasDecl(ScenarioT, "runner_options"))
        ScenarioT.runner_options
    else
        .{};

    const raw_args = try init.minimal.args.toSlice(init.arena.allocator());
    const args: []const []const u8 = @ptrCast(raw_args);
    try applyCliOverrides(args, &runner_options);
    return runMainWithOptions(scenario, init, resolved_options, runner_options);
}

/// Runs a scenario from `main` using caller-supplied `options` and
/// `runner_options` directly (without re-scanning CLI arguments).
pub fn runMainWithOptions(
    scenario: anytype,
    init: std.process.Init,
    options: engine.Options,
    runner_options: Options,
) !u8 {
    const zio_runtime = try zio.Runtime.init(init.gpa, .{
        .executors = runner_options.executors,
    });
    defer zio_runtime.deinit();

    var rep = try engine.runWithOptions(scenario, init.gpa, zio_runtime.io(), options);
    defer rep.deinit();

    var stdout_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &stdout_buffer);
    try writeReport(&rep, runner_options.output_format, &stdout.interface);
    try stdout.interface.flush();
    return exitCode(&rep);
}

pub fn parseExecutors(value: []const u8) !Executors {
    if (std.mem.eql(u8, value, "auto")) return .auto;
    const count = std.fmt.parseInt(u8, value, 10) catch return error.InvalidExecutors;
    if (count == 0 or count > 64) return error.InvalidExecutors;
    return .exact(count);
}

fn applyCliOverrides(args: []const []const u8, options: *Options) !void {
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        if (std.mem.eql(u8, args[index], "--format")) {
            index += 1;
            if (index == args.len) return error.MissingArgumentValue;
            options.output_format = std.meta.stringToEnum(OutputFormat, args[index]) orelse
                return error.InvalidOutputFormat;
        } else if (std.mem.eql(u8, args[index], "--executors")) {
            index += 1;
            if (index == args.len) return error.MissingArgumentValue;
            options.executors = try parseExecutors(args[index]);
        } else {
            return error.UnknownArgument;
        }
    }
}

fn writeReport(rep: *const report_mod.Report, output_format: OutputFormat, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (output_format) {
        .text => try format_mod.writeText(rep, writer),
        .json => try format_mod.writeJson(rep, writer),
    }
}

test "runner maps threshold decisions to a dedicated exit status" {
    var rep: report_mod.Report = .init(std.testing.allocator);
    defer rep.deinit();
    try std.testing.expectEqual(@as(u8, 0), exitCode(&rep));

    rep.conclusion.thresholds_passed = false;
    try std.testing.expectEqual(@as(u8, 2), exitCode(&rep));
}

test "runner selects text by default and JSON when requested" {
    var rep: report_mod.Report = .init(std.testing.allocator);
    defer rep.deinit();

    var text_output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text_output.deinit();
    try writeReport(&rep, .text, &text_output.writer);
    try std.testing.expect(std.mem.startsWith(u8, text_output.written(), "Running "));

    var json_output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer json_output.deinit();
    try writeReport(&rep, .json, &json_output.writer);
    try std.testing.expect(std.mem.startsWith(u8, json_output.written(), "{\"schema_version\":"));
}

test "runner strictly parses output format and executor overrides" {
    var opts: Options = .{};
    try applyCliOverrides(&.{"scenario"}, &opts);
    try std.testing.expectEqual(OutputFormat.text, opts.output_format);
    try std.testing.expectEqual(Executors.exact(1), opts.executors);

    try applyCliOverrides(&.{ "scenario", "--format", "json", "--executors", "auto" }, &opts);
    try std.testing.expectEqual(OutputFormat.json, opts.output_format);
    try std.testing.expectEqual(Executors.auto, opts.executors);

    try applyCliOverrides(&.{ "scenario", "--executors", "4" }, &opts);
    try std.testing.expectEqual(Executors.exact(4), opts.executors);

    try std.testing.expectError(error.InvalidOutputFormat, applyCliOverrides(&.{ "scenario", "--format", "xml" }, &opts));
    try std.testing.expectError(error.MissingArgumentValue, applyCliOverrides(&.{ "scenario", "--format" }, &opts));
    try std.testing.expectError(error.InvalidExecutors, applyCliOverrides(&.{ "scenario", "--executors", "0" }, &opts));
    try std.testing.expectError(error.UnknownArgument, applyCliOverrides(&.{ "scenario", "--formatt", "json" }, &opts));
}
