const std = @import("std");
const client_config = @import("config.zig");
const workload = @import("workload.zig");

pub fn parse(
    args: []const []const u8,
    comptime validateTarget: anytype,
    spec: workload.Spec,
) !?client_config.Config {
    var config: client_config.Config = .{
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
        if (try parseOption(&config, arg, args[index])) continue;
        return error.UnknownArgument;
    }
    if (config.rate == null and config.vus == null) config.vus = spec.default_vus;
    try config.validateLoadModel();
    if (spec.load_models == .closed_vus and config.isOpenRate()) return error.UnsupportedLoadModel;
    const parsed_target = target orelse return error.MissingTarget;
    try validateTarget(parsed_target);
    config.target = parsed_target;
    return config;
}

fn parseOption(result: *client_config.Config, arg: []const u8, value: []const u8) !bool {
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
    try std.testing.expectEqual(@as(?u32, 2), parsed.vus);
    try std.testing.expectEqual((client_config.Config{}).output_format, parsed.output_format);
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
    try std.testing.expectEqual(@as(?u32, 10), defaults.vus);
    try std.testing.expectEqual(@as(u64, 10_000), defaults.duration_ms);

    const explicit_rate = (try parse(&.{ "client", "--rate", "25", "test://target" }, Validator.validate, spec)).?;
    try std.testing.expectEqual(@as(?u64, 25), explicit_rate.rate);
    try std.testing.expectEqual(@as(?u32, null), explicit_rate.vus);

    const explicit_duration = (try parse(&.{ "client", "--duration-ms", "2500", "test://target" }, Validator.validate, spec)).?;
    try std.testing.expectEqual(@as(u64, 2500), explicit_duration.duration_ms);
}

test "CLI rejects workload-shape overrides" {
    var config: client_config.Config = .{ .target = "test://target" };
    try std.testing.expect(!(try parseOption(&config, "--messages-per-connection", "2")));
    try std.testing.expect(!(try parseOption(&config, "--payload-bytes", "64")));
    try std.testing.expect(!(try parseOption(&config, "--latency-p99-ms", "25")));
}

test "CLI requires exactly one load model" {
    var config: client_config.Config = .{ .target = "test://target" };
    try std.testing.expectError(error.MissingLoadModel, config.validateLoadModel());
    try std.testing.expect(try parseOption(&config, "--rate", "10"));
    try config.validateLoadModel();
    try std.testing.expect(try parseOption(&config, "--vus", "2"));
    try std.testing.expectError(error.ConflictingLoadModels, config.validateLoadModel());
}

test "CLI accepts caller-selected VU counts" {
    var config: client_config.Config = .{ .target = "test://target" };
    try std.testing.expect(try parseOption(&config, "--vus", "2000"));
    try std.testing.expectEqual(@as(?u32, 2000), config.vus);
    try std.testing.expect(try parseOption(&config, "--max-vus", "4000"));
    try std.testing.expectEqual(@as(?u32, 4000), config.max_vus);
    try std.testing.expectError(error.InvalidVus, parseOption(&config, "--vus", "0"));
}
