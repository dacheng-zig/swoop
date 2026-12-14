//! Load plan, stage definitions, open-rate schedule math, and plan validation.
//! Shared pure-value layer imported by `engine`, `evidence`, and `report` so
//! configuration ownership stays acyclic and strongly typed.

const std = @import("std");
const zio = @import("zio");
const limits = @import("limits.zig");
const threshold = @import("threshold.zig");

pub const StageMeasurement = enum {
    measured,
    warmup,
};

pub const LatePolicy = Stage.LatePolicy;

pub const Plan = struct {
    stages: []const Stage,
};

pub const Stage = union(enum) {
    closed_vus: ClosedVus,
    open_rate: OpenRate,

    pub const LatePolicy = enum {
        drop,
        start_late,
    };
    pub const Measurement = StageMeasurement;

    pub const ClosedVus = struct {
        name: []const u8 = "",
        measurement: Measurement = .measured,
        vus: u32,
        duration: zio.Duration,
    };

    pub const OpenRate = struct {
        name: []const u8 = "",
        measurement: Measurement = .measured,
        starts_per_second: u64,
        duration: zio.Duration,
        max_vus: u32,
        late_policy: Stage.LatePolicy = .drop,
    };

    pub fn configuredName(self: Stage) []const u8 {
        return switch (self) {
            .closed_vus => |closed| closed.name,
            .open_rate => |open| open.name,
        };
    }

    pub fn resolvedName(self: Stage, index: usize, buf: *[limits.max_metric_name_bytes]u8) []const u8 {
        const name = self.configuredName();
        if (name.len != 0) return name;
        return std.fmt.bufPrint(buf, "stage-{d}", .{index + 1}) catch unreachable;
    }
};

pub const OpenRateSchedule = struct {
    rate: u64,
    planned_starts: u64,

    pub fn init(starts_per_second: u64, duration_ns: u64) !OpenRateSchedule {
        if (starts_per_second == 0) return error.InvalidRate;
        if (duration_ns == 0) return error.InvalidDuration;

        const numerator = @as(u128, duration_ns) * @as(u128, starts_per_second);
        const second_ns: u128 = std.time.ns_per_s;
        const planned = numerator / second_ns + @intFromBool(numerator % second_ns != 0);
        if (planned > std.math.maxInt(u64)) return error.InvalidRate;
        return .{
            .rate = starts_per_second,
            .planned_starts = @intCast(planned),
        };
    }

    pub fn offsetNs(self: OpenRateSchedule, index: u64) u64 {
        const numerator = @as(u128, index) * @as(u128, std.time.ns_per_s);
        return @intCast(numerator / self.rate);
    }
};

pub fn findStage(stages: []const Stage, name: []const u8) ?*const Stage {
    for (stages, 0..) |*stage, index| {
        var generated: [limits.max_metric_name_bytes]u8 = undefined;
        if (std.mem.eql(u8, stage.resolvedName(index, &generated), name)) return stage;
    }
    return null;
}

pub fn validate(plan_value: Plan, thresholds: []const threshold.Threshold) !void {
    if (plan_value.stages.len == 0) return error.EmptyPlan;
    if (plan_value.stages.len > limits.max_stages) return error.TooManyStages;
    if (thresholds.len > limits.max_thresholds) return error.TooManyThresholds;

    var total_duration_ns: u64 = 0;
    var total_planned_starts: u64 = 0;
    var has_open_rate = false;

    for (plan_value.stages, 0..) |stage, index| {
        const duration_ns = switch (stage) {
            .closed_vus => |closed| blk: {
                if (closed.vus == 0) return error.InvalidVus;
                if (closed.name.len > limits.max_metric_name_bytes) return error.InvalidStageName;
                const ns = closed.duration.toNanoseconds();
                if (ns == 0) return error.InvalidDuration;
                break :blk ns;
            },
            .open_rate => |open| blk: {
                has_open_rate = true;
                if (open.max_vus == 0) return error.InvalidVus;
                if (open.name.len > limits.max_metric_name_bytes) return error.InvalidStageName;
                const ns = open.duration.toNanoseconds();
                if (ns == 0) return error.InvalidDuration;
                const schedule = try OpenRateSchedule.init(open.starts_per_second, ns);
                total_planned_starts = std.math.add(u64, total_planned_starts, schedule.planned_starts) catch
                    return error.InvalidRate;
                break :blk ns;
            },
        };
        total_duration_ns = std.math.add(u64, total_duration_ns, duration_ns) catch return error.InvalidDuration;

        var current_buf: [limits.max_metric_name_bytes]u8 = undefined;
        const current_name = stage.resolvedName(index, &current_buf);
        for (plan_value.stages[0..index], 0..) |prev, prev_index| {
            var prev_buf: [limits.max_metric_name_bytes]u8 = undefined;
            if (std.mem.eql(u8, prev.resolvedName(prev_index, &prev_buf), current_name)) {
                return error.DuplicateStageName;
            }
        }
    }

    for (thresholds) |condition| {
        try condition.validate();
        const scope = condition.scope();
        const scoped_stage = if (scope.stage) |stage_name|
            findStage(plan_value.stages, stage_name) orelse return error.UnknownThresholdStage
        else
            null;
        switch (condition) {
            .actual_start_ratio => {
                if (scoped_stage) |stage| switch (stage.*) {
                    .open_rate => {},
                    .closed_vus => return error.ThresholdRequiresOpenRate,
                } else if (!has_open_rate) return error.ThresholdRequiresOpenRate;
            },
            else => {},
        }
    }
}

test "open-rate schedule derives exact absolute offsets" {
    const schedule = try OpenRateSchedule.init(100, 35 * std.time.ns_per_ms);

    try std.testing.expectEqual(@as(u64, 4), schedule.planned_starts);
    try std.testing.expectEqual(@as(u64, 0), schedule.offsetNs(0));
    try std.testing.expectEqual(@as(u64, 10 * std.time.ns_per_ms), schedule.offsetNs(1));
    try std.testing.expectEqual(@as(u64, 20 * std.time.ns_per_ms), schedule.offsetNs(2));
    try std.testing.expectEqual(@as(u64, 30 * std.time.ns_per_ms), schedule.offsetNs(3));
}

test "plan validation enforces unique stage names and total duration overflow" {
    const overflow = [_]Stage{
        .{ .closed_vus = .{
            .name = "first",
            .vus = 1,
            .duration = .fromNanoseconds(std.math.maxInt(u64) - 10),
        } },
        .{ .closed_vus = .{
            .name = "second",
            .vus = 1,
            .duration = .fromNanoseconds(20),
        } },
    };
    try std.testing.expectError(error.InvalidDuration, validate(.{ .stages = &overflow }, &.{}));

    const duplicate_explicit = [_]Stage{
        .{ .closed_vus = .{ .name = "steady", .vus = 1, .duration = .fromMilliseconds(1) } },
        .{ .closed_vus = .{ .name = "steady", .vus = 1, .duration = .fromMilliseconds(1) } },
    };
    try std.testing.expectError(error.DuplicateStageName, validate(.{ .stages = &duplicate_explicit }, &.{}));

    const duplicate_implicit = [_]Stage{
        .{ .closed_vus = .{ .vus = 1, .duration = .fromMilliseconds(1) } },
        .{ .closed_vus = .{ .name = "stage-1", .vus = 1, .duration = .fromMilliseconds(1) } },
    };
    try std.testing.expectError(error.DuplicateStageName, validate(.{ .stages = &duplicate_implicit }, &.{}));
}
