const std = @import("std");
const swoop = @import("swoop");
const zio = @import("zio");

test "end-to-end report emits schema v1 JSON and wrk-style text" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const Scenario = struct {
        pub fn run(vu: *swoop.Vu) !void {
            try vu.transaction("work", struct {
                fn call(_: *swoop.Vu) !void {}
            }.call, .{});
        }
    };

    const stages = [_]swoop.Stage{
        .{ .closed_vus = .{
            .name = "warmup",
            .measurement = .warmup,
            .vus = 1,
            .duration = .fromMilliseconds(5),
        } },
        .{ .closed_vus = .{
            .name = "steady",
            .vus = 1,
            .duration = .fromMilliseconds(5),
        } },
    };
    var report = try swoop.runWithOptions(Scenario, std.testing.allocator, rt.io(), .{
        .plan = .{ .stages = &stages },
        .thresholds = &.{
            .{ .latency_p99_us = .{ .less_than = 1_000_000, .scope = .{ .stage = "steady", .transaction = "work" } } },
            .{ .error_rate = .{ .less_than = 0.01 } },
        },
        .evidence = .{
            .scenario_name = "checkout",
            .source_revision = "abc123",
            .random_seed = 42,
        },
    });
    defer report.deinit();

    try std.testing.expectEqual(swoop.Verdict.pass, report.conclusion.verdict);
    try std.testing.expect(report.findTransaction("work").?.succeeded > 0);

    var json_out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer json_out.deinit();
    try swoop.format.writeJson(&report, &json_out.writer);

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json_out.written(), .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 1), root.get("schema_version").?.integer);
    try std.testing.expectEqualStrings("pass", root.get("verdict").?.string);
    try std.testing.expectEqualStrings("checkout", root.get("metadata").?.object.get("scenario_name").?.string);
    try std.testing.expectEqual(@as(usize, 2), root.get("stages").?.array.items.len);

    var text_out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text_out.deinit();
    try swoop.format.writeText(&report, &text_out.writer);
    try std.testing.expect(std.mem.indexOf(u8, text_out.written(), "Running ") != null);
    try std.testing.expect(std.mem.endsWith(u8, text_out.written(), "Result: pass\n"));
}
