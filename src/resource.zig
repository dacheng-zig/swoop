const std = @import("std");
const builtin = @import("builtin");

pub const Snapshot = struct {
    cpu_user_ns: ?u64 = null,
    cpu_system_ns: ?u64 = null,
    process_peak_rss_bytes: ?u64 = null,
    fd_count: ?u64 = null,
};

pub fn capture() Snapshot {
    if (comptime supportsRusage()) {
        const usage = std.posix.getrusage(std.posix.rusage.SELF);
        return .{
            .cpu_user_ns = timevalNs(usage.utime),
            .cpu_system_ns = timevalNs(usage.stime),
            .process_peak_rss_bytes = maxRssBytes(usage.maxrss),
        };
    }
    return .{};
}

pub fn delta(before: Snapshot, after: Snapshot) Snapshot {
    return .{
        .cpu_user_ns = optionalDelta(before.cpu_user_ns, after.cpu_user_ns),
        .cpu_system_ns = optionalDelta(before.cpu_system_ns, after.cpu_system_ns),
        .process_peak_rss_bytes = after.process_peak_rss_bytes,
        .fd_count = after.fd_count,
    };
}

fn supportsRusage() bool {
    return switch (builtin.target.os.tag) {
        .dragonfly,
        .freebsd,
        .netbsd,
        .openbsd,
        .illumos,
        .linux,
        .serenity,
        .driverkit,
        .ios,
        .maccatalyst,
        .macos,
        .tvos,
        .visionos,
        .watchos,
        => true,
        else => false,
    };
}

fn timevalNs(value: anytype) u64 {
    const seconds: u64 = @intCast(@max(value.sec, 0));
    const microseconds: u64 = @intCast(@max(value.usec, 0));
    return seconds * std.time.ns_per_s + microseconds * std.time.ns_per_us;
}

fn maxRssBytes(value: anytype) ?u64 {
    if (value < 0) return null;
    const rss: u64 = @intCast(value);
    return switch (builtin.target.os.tag) {
        .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => rss,
        else => rss * 1024,
    };
}

fn optionalDelta(before: ?u64, after: ?u64) ?u64 {
    if (before == null or after == null) return null;
    return after.? -| before.?;
}
