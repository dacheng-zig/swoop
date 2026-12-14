const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("swoop_build_options");
const plan = @import("plan.zig");
const target = @import("target.zig");
const threshold = @import("threshold.zig");

pub const max_scenario_name_bytes = 256;
pub const max_source_revision_bytes = 128;

pub const SaturationEvidence = enum {
    unknown,
    not_detected,
    detected,
};

pub const Input = struct {
    scenario_name: []const u8 = "",
    source_revision: ?[]const u8 = null,
    random_seed: u64 = 0,
    target_saturation: SaturationEvidence = .unknown,
    network_saturation: SaturationEvidence = .unknown,

    pub fn validate(self: Input) !void {
        if (self.scenario_name.len > max_scenario_name_bytes) return error.InvalidScenarioName;
        if (self.source_revision) |revision| {
            if (revision.len == 0 or revision.len > max_source_revision_bytes) return error.InvalidSourceRevision;
        }
    }
};

pub const Metadata = struct {
    scenario_name: [max_scenario_name_bytes]u8 = @splat(0),
    scenario_name_len: u16 = 0,
    source_revision: [max_source_revision_bytes]u8 = @splat(0),
    source_revision_len: u8 = 0,
    random_seed: u64 = 0,
    configuration_hash: [64]u8 = @splat(0),

    pub fn init(scenario_name: []const u8, input: Input, hash: [64]u8) Metadata {
        std.debug.assert(scenario_name.len <= max_scenario_name_bytes);
        var result: Metadata = .{
            .random_seed = input.random_seed,
            .configuration_hash = hash,
        };
        @memcpy(result.scenario_name[0..scenario_name.len], scenario_name);
        result.scenario_name_len = @intCast(scenario_name.len);
        if (input.source_revision) |revision| {
            @memcpy(result.source_revision[0..revision.len], revision);
            result.source_revision_len = @intCast(revision.len);
        }
        return result;
    }

    pub fn scenarioName(self: *const Metadata) []const u8 {
        return self.scenario_name[0..self.scenario_name_len];
    }

    pub fn sourceRevision(self: *const Metadata) ?[]const u8 {
        return if (self.source_revision_len == 0) null else self.source_revision[0..self.source_revision_len];
    }

    pub fn configurationHash(self: *const Metadata) []const u8 {
        return &self.configuration_hash;
    }

    pub fn swoopVersion(_: *const Metadata) []const u8 {
        return build_options.swoop_version;
    }

    pub fn zioVersion(_: *const Metadata) []const u8 {
        return build_options.zio_version;
    }

    pub fn zigVersion(_: *const Metadata) []const u8 {
        return builtin.zig_version_string;
    }

    pub fn os(_: *const Metadata) []const u8 {
        return @tagName(builtin.target.os.tag);
    }

    pub fn arch(_: *const Metadata) []const u8 {
        return @tagName(builtin.target.cpu.arch);
    }
};

pub fn configurationHash(
    plan_value: plan.Plan,
    thresholds: []const threshold.Threshold,
    input: Input,
    tls_verification: target.TlsVerification,
) [64]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hashString(&hasher, "swoop-configuration-v1");
    hashInt(&hasher, input.random_seed);
    hashString(&hasher, @tagName(tls_verification));
    hashInt(&hasher, plan_value.stages.len);
    for (plan_value.stages) |stage| switch (stage) {
        .closed_vus => |closed| {
            hashString(&hasher, "closed_vus");
            hashString(&hasher, closed.name);
            hashString(&hasher, @tagName(closed.measurement));
            hashInt(&hasher, closed.vus);
            hashInt(&hasher, closed.duration.toNanoseconds());
        },
        .open_rate => |open| {
            hashString(&hasher, "open_rate");
            hashString(&hasher, open.name);
            hashString(&hasher, @tagName(open.measurement));
            hashInt(&hasher, open.starts_per_second);
            hashInt(&hasher, open.duration.toNanoseconds());
            hashInt(&hasher, open.max_vus);
            hashString(&hasher, @tagName(open.late_policy));
        },
    };
    hashInt(&hasher, thresholds.len);
    for (thresholds) |condition| {
        hashString(&hasher, @tagName(condition));
        switch (condition) {
            .latency_p99_us => |value| hashInt(&hasher, value.less_than),
            .error_rate => |value| hashInt(&hasher, @as(u64, @bitCast(value.less_than))),
            .actual_start_ratio => |value| hashInt(&hasher, @as(u64, @bitCast(value.at_least))),
        }
        const scope = condition.scope();
        hashOptionalString(&hasher, scope.stage);
        hashOptionalString(&hasher, scope.transaction);
    }

    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn hashOptionalString(hasher: *std.crypto.hash.sha2.Sha256, value: ?[]const u8) void {
    if (value) |bytes| {
        hashInt(hasher, 1);
        hashString(hasher, bytes);
    } else {
        hashInt(hasher, 0);
    }
}

fn hashString(hasher: *std.crypto.hash.sha2.Sha256, value: []const u8) void {
    hashInt(hasher, value.len);
    hasher.update(value);
}

fn hashInt(hasher: *std.crypto.hash.sha2.Sha256, value: anytype) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, @intCast(value), .little);
    hasher.update(&bytes);
}

test "configuration hash changes when thresholds or TLS verification change" {
    const stages = [_]plan.Stage{.{ .closed_vus = .{
        .name = "evidence",
        .vus = 1,
        .duration = .fromMilliseconds(1),
    } }};
    const p: plan.Plan = .{ .stages = &stages };
    const first = configurationHash(p, &.{.{ .error_rate = .{ .less_than = 0.1 } }}, .{}, .system);
    const second = configurationHash(p, &.{.{ .error_rate = .{ .less_than = 0.2 } }}, .{}, .system);
    const third = configurationHash(p, &.{.{ .error_rate = .{ .less_than = 0.1 } }}, .{}, .self_signed);
    try std.testing.expect(!std.mem.eql(u8, &first, &second));
    try std.testing.expect(!std.mem.eql(u8, &first, &third));
}
