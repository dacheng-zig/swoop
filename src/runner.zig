const std = @import("std");
const zio = @import("zio");
const metrics = @import("metrics.zig");
const runtime = @import("runtime.zig");

fn exitCode(report: *const metrics.Report) u8 {
    return if (report.thresholds_passed) 0 else 2;
}

pub fn runScenarioMain(comptime Scenario: type, init: std.process.Init) !u8 {
    return runScenarioMainWithOptions(Scenario, init, Scenario.options);
}

pub fn runScenarioMainWithOptions(
    comptime Scenario: type,
    init: std.process.Init,
    options: runtime.Options,
) !u8 {
    const raw_args = try init.minimal.args.toSlice(init.arena.allocator());
    const args: []const []const u8 = @ptrCast(raw_args);
    var resolved_options = options;
    resolved_options.output_format = try parseOutputFormat(args, options.output_format);

    const zio_runtime = try zio.Runtime.init(init.gpa, .{});
    defer zio_runtime.deinit();

    const result = try runtime.runWithOptions(Scenario, init.gpa, zio_runtime.io(), resolved_options);
    var stdout_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &stdout_buffer);
    try writeReport(&result.report, resolved_options.output_format, &stdout.interface);
    try stdout.interface.flush();
    return exitCode(&result.report);
}

fn parseOutputFormat(args: []const []const u8, default: runtime.OutputFormat) !runtime.OutputFormat {
    var format = default;
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        if (!std.mem.eql(u8, args[index], "--format")) continue;
        index += 1;
        if (index == args.len) return error.MissingArgumentValue;
        format = std.meta.stringToEnum(runtime.OutputFormat, args[index]) orelse
            return error.InvalidOutputFormat;
    }
    return format;
}

fn writeReport(report: *const metrics.Report, format: runtime.OutputFormat, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (format) {
        .text => try report.writeText(writer),
        .json => try report.writeJson(writer),
    }
}

test "runner maps threshold decisions to a dedicated exit status" {
    var report: metrics.Report = .{};
    try std.testing.expectEqual(@as(u8, 0), exitCode(&report));

    report.thresholds_passed = false;
    try std.testing.expectEqual(@as(u8, 2), exitCode(&report));
}

test "runner selects text by default and JSON when requested" {
    var report: metrics.Report = .{};

    var text_output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text_output.deinit();
    try writeReport(&report, .text, &text_output.writer);
    try std.testing.expect(std.mem.startsWith(u8, text_output.written(), "Running "));

    var json_output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer json_output.deinit();
    try writeReport(&report, .json, &json_output.writer);
    try std.testing.expect(std.mem.startsWith(u8, json_output.written(), "{\"schema_version\":"));
}

test "runner parses an explicit output format" {
    try std.testing.expectEqual(.text, try parseOutputFormat(&.{"scenario"}, .text));
    try std.testing.expectEqual(.json, try parseOutputFormat(&.{ "scenario", "--format", "json" }, .text));
    try std.testing.expectError(
        error.InvalidOutputFormat,
        parseOutputFormat(&.{ "scenario", "--format", "xml" }, .text),
    );
    try std.testing.expectError(
        error.MissingArgumentValue,
        parseOutputFormat(&.{ "scenario", "--format" }, .text),
    );
}
