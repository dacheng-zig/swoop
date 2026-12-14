const std = @import("std");
const swoop = @import("swoop");
const client_config = @import("config.zig");
const workload = @import("workload.zig");

const RawOptions = struct {
    rate: ?u64 = null,
    vus: ?u32 = null,
    max_vus: ?u32 = null,
    duration_ms: u64 = 3000,
    warmup_ms: u64 = 1000,
    random_seed: u64 = 1,
    output_format: swoop.OutputFormat = .text,
    executors: swoop.Executors = .exact(1),

    fn resolveLoadModel(self: RawOptions) !client_config.LoadModel {
        if (self.rate != null and self.vus != null) return error.ConflictingLoadModels;
        if (self.rate) |rate| {
            return .{ .open_rate = .{
                .rate = rate,
                .max_vus = self.max_vus orelse 64,
            } };
        }
        if (self.vus) |vus| {
            if (self.max_vus != null) return error.OpenRateOptionWithoutRate;
            return .{ .closed_vus = vus };
        }
        return error.MissingLoadModel;
    }
};

pub fn parse(
    args: []const []const u8,
    comptime validateTarget: anytype,
    spec: workload.Spec,
) !?client_config.Config {
    var raw: RawOptions = .{
        .duration_ms = spec.default_duration_ms,
    };
    var target: ?[]const u8 = null;
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) return null;
        if (!std.mem.startsWith(u8, arg, "--")) {
            if (target != null) return error.UnexpectedPositionalArgument;
            target = arg;
            continue;
        }
        index += 1;
        if (index == args.len) return error.MissingArgumentValue;
        if (try parseOption(&raw, arg, args[index])) continue;
        return error.UnknownArgument;
    }
    if (raw.rate == null and raw.vus == null) raw.vus = spec.default_vus;
    const load = try raw.resolveLoadModel();
    if (spec.load_models == .closed_vus and load == .open_rate) return error.UnsupportedLoadModel;
    const parsed_target = target orelse return error.MissingTarget;
    try validateTarget(parsed_target);
    return .{
        .target = parsed_target,
        .load = load,
        .duration_ms = raw.duration_ms,
        .warmup_ms = raw.warmup_ms,
        .random_seed = raw.random_seed,
        .output_format = raw.output_format,
        .executors = raw.executors,
    };
}

fn parseOption(result: *RawOptions, arg: []const u8, value: []const u8) !bool {
    if (std.mem.eql(u8, arg, "--rate")) {
        result.rate = try parseBounded(u64, value, 1, 100_000, error.InvalidRate);
    } else if (std.mem.eql(u8, arg, "--vus")) {
        result.vus = try parsePositive(u32, value, error.InvalidVus);
    } else if (std.mem.eql(u8, arg, "--duration-ms")) {
        result.duration_ms = try parseBounded(u64, value, 1, 300_000, error.InvalidDuration);
    } else if (std.mem.eql(u8, arg, "--warmup-ms")) {
        result.warmup_ms = try parseBounded(u64, value, 0, 60_000, error.InvalidWarmup);
    } else if (std.mem.eql(u8, arg, "--max-vus")) {
        result.max_vus = try parsePositive(u32, value, error.InvalidVus);
    } else if (std.mem.eql(u8, arg, "--seed")) {
        result.random_seed = std.fmt.parseInt(u64, value, 10) catch return error.InvalidSeed;
    } else if (std.mem.eql(u8, arg, "--format")) {
        result.output_format = std.meta.stringToEnum(@TypeOf(result.output_format), value) orelse
            return error.InvalidOutputFormat;
    } else if (std.mem.eql(u8, arg, "--executors")) {
        result.executors = try swoop.parseExecutors(value);
    } else {
        return false;
    }
    return true;
}

fn parsePositive(comptime T: type, value: []const u8, parse_error: anyerror) !T {
    const parsed = std.fmt.parseInt(T, value, 10) catch return parse_error;
    if (parsed == 0) return parse_error;
    return parsed;
}

fn parseBounded(
    comptime T: type,
    value: []const u8,
    minimum: T,
    maximum: T,
    parse_error: anyerror,
) !T {
    const parsed = std.fmt.parseInt(T, value, 10) catch return parse_error;
    if (parsed < minimum or parsed > maximum) return parse_error;
    return parsed;
}

pub fn printHelp(io: std.Io, spec: workload.Spec) !void {
    var buffer: [2048]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    try stdout.interface.print(
        \\Usage: {s} [options] <target>
        \\
        \\{s} Target must use {s}.
        \\
    , .{ spec.executable, spec.description, spec.target_hint });
    switch (spec.load_models) {
        .both => {
            if (spec.default_vus) |default_vus| {
                try stdout.interface.print(
                    "  --vus N                      closed-loop virtual users; selects closed-vus mode (default: {d})\n",
                    .{default_vus},
                );
            } else {
                try stdout.interface.writeAll(
                    \\  --vus N                      closed-loop virtual users; selects closed-vus mode
                    \\
                );
            }
            try stdout.interface.writeAll(
                \\  --rate N                     iterations per second; selects open-rate mode
                \\  --max-vus N                  maximum virtual users in open-rate mode (default: 64)
                \\
            );
        },
        .closed_vus => try stdout.interface.writeAll(
            \\  --vus N                      persistent WebSocket sessions
            \\
        ),
    }
    try stdout.interface.print(
        \\  --duration-ms N              measured-stage duration in milliseconds (default: {d})
        \\  --warmup-ms N                warmup-stage duration in milliseconds (default: 1000)
        \\  --seed N                     random seed (default: 1)
        \\  --executors N|auto           zio executor threads (default: 1)
        \\  --format text|json           result format (default: text)
        \\
    , .{spec.default_duration_ms});
    try stdout.interface.flush();
}

test "common CLI accepts one target and exactly one load model" {
    const Validator = struct {
        fn validate(target: []const u8) !void {
            if (!std.mem.startsWith(u8, target, "test://")) return error.InvalidTarget;
        }
    };

    const spec: workload.Spec = .{
        .executable = "client",
        .scenario_name = "test",
        .transaction_name = "test",
        .description = "Test client.",
        .target_hint = "test://",
        .default_vus = 10,
        .default_duration_ms = 10_000,
    };

    const parsed = (try parse(&.{ "client", "--vus", "2", "test://target" }, Validator.validate, spec)).?;
    try std.testing.expectEqualStrings("test://target", parsed.target);
    try std.testing.expectEqual(client_config.LoadModel{ .closed_vus = 2 }, parsed.load);
    try std.testing.expectEqual(swoop.OutputFormat.text, parsed.output_format);
    const json = (try parse(&.{ "client", "--format", "json", "test://target" }, Validator.validate, spec)).?;
    try std.testing.expectEqual(.json, json.output_format);
    try std.testing.expectError(error.InvalidOutputFormat, parse(
        &.{ "client", "--format", "xml", "test://target" },
        Validator.validate,
        spec,
    ));
    try std.testing.expectError(error.MissingTarget, parse(&.{ "client", "--rate", "10" }, Validator.validate, spec));
    try std.testing.expectError(
        error.UnexpectedPositionalArgument,
        parse(&.{ "client", "--rate", "10", "test://one", "test://two" }, Validator.validate, spec),
    );
    try std.testing.expectError(
        error.ConflictingLoadModels,
        parse(&.{ "client", "--rate", "10", "--vus", "2", "test://target" }, Validator.validate, spec),
    );
    try std.testing.expectError(
        error.UnknownArgument,
        parse(&.{ "client", "--unknown", "1", "--rate", "10", "test://target" }, Validator.validate, spec),
    );
    try std.testing.expectError(
        error.UnsupportedLoadModel,
        parse(&.{ "client", "--rate", "10", "test://target" }, Validator.validate, .{
            .executable = "client",
            .scenario_name = "test",
            .transaction_name = "test",
            .description = "Test client.",
            .target_hint = "test://",
            .load_models = .closed_vus,
        }),
    );
}

test "common CLI applies benchmark defaults without overriding explicit load options" {
    const Validator = struct {
        fn validate(target: []const u8) !void {
            if (!std.mem.startsWith(u8, target, "test://")) return error.InvalidTarget;
        }
    };

    const spec: workload.Spec = .{
        .executable = "client",
        .scenario_name = "test",
        .transaction_name = "test",
        .description = "Test client.",
        .target_hint = "test://",
        .default_vus = 10,
        .default_duration_ms = 10_000,
    };

    const defaults = (try parse(&.{ "client", "test://target" }, Validator.validate, spec)).?;
    try std.testing.expectEqual(client_config.LoadModel{ .closed_vus = 10 }, defaults.load);
    try std.testing.expectEqual(@as(u64, 10_000), defaults.duration_ms);

    const explicit_rate = (try parse(&.{ "client", "--rate", "25", "test://target" }, Validator.validate, spec)).?;
    try std.testing.expectEqual(client_config.LoadModel{ .open_rate = .{ .rate = 25, .max_vus = 64 } }, explicit_rate.load);

    const explicit_duration = (try parse(&.{ "client", "--duration-ms", "2500", "test://target" }, Validator.validate, spec)).?;
    try std.testing.expectEqual(@as(u64, 2500), explicit_duration.duration_ms);
}

test "CLI rejects workload-shape overrides" {
    var raw: RawOptions = .{};
    try std.testing.expect(!(try parseOption(&raw, "--messages-per-connection", "2")));
    try std.testing.expect(!(try parseOption(&raw, "--payload-bytes", "64")));
    try std.testing.expect(!(try parseOption(&raw, "--latency-p99-ms", "25")));
}

test "CLI requires exactly one load model" {
    var raw: RawOptions = .{};
    try std.testing.expectError(error.MissingLoadModel, raw.resolveLoadModel());
    try std.testing.expect(try parseOption(&raw, "--rate", "10"));
    try std.testing.expectEqual(client_config.LoadModel{ .open_rate = .{ .rate = 10, .max_vus = 64 } }, try raw.resolveLoadModel());
    try std.testing.expect(try parseOption(&raw, "--vus", "2"));
    try std.testing.expectError(error.ConflictingLoadModels, raw.resolveLoadModel());
}

test "CLI accepts caller-selected VU counts" {
    var raw: RawOptions = .{};
    try std.testing.expect(try parseOption(&raw, "--vus", "2000"));
    try std.testing.expectEqual(@as(?u32, 2000), raw.vus);
    try std.testing.expect(try parseOption(&raw, "--max-vus", "4000"));
    try std.testing.expectEqual(@as(?u32, 4000), raw.max_vus);
    try std.testing.expectError(error.InvalidVus, parseOption(&raw, "--vus", "0"));
}
