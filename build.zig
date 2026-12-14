const std = @import("std");
const manifest = @import("build.zig.zon");

pub const ScenarioBuildOptions = struct {
    swoop_module: *std.Build.Module,
    name: []const u8,
    root_source_file: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
};

pub const AddedScenario = struct {
    executable: *std.Build.Step.Compile,
    install_step: *std.Build.Step,
    run_step: *std.Build.Step,
};

// Keep scenario executables consistent for both this package and downstream users.
pub fn addScenario(b: *std.Build, options: ScenarioBuildOptions) AddedScenario {
    const executable = b.addExecutable(.{
        .name = options.name,
        .root_module = b.createModule(.{
            .root_source_file = options.root_source_file,
            .target = options.target,
            .optimize = options.optimize,
            .imports = &.{
                .{ .name = "swoop", .module = options.swoop_module },
            },
        }),
    });
    const install = b.addInstallArtifact(executable, .{});
    const run = b.addRunArtifact(executable);
    run.step.dependOn(&install.step);
    run.addPassthruArgs();
    const run_step = b.step(
        b.fmt("run-{s}", .{options.name}),
        b.fmt("Run the {s} Swoop scenario", .{options.name}),
    );
    run_step.dependOn(&run.step);
    return .{
        .executable = executable,
        .install_step = &install.step,
        .run_step = run_step,
    };
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zio_dep = b.dependency("zio", .{
        .target = target,
        .optimize = optimize,
    });

    const swoop_build_options = b.addOptions();
    swoop_build_options.addOption([]const u8, "swoop_version", manifest.version);
    swoop_build_options.addOption([]const u8, "zio_version", comptime extractVersionFromUrl(manifest.dependencies.zio.url));

    const swoop_mod = b.addModule("swoop", .{
        .root_source_file = b.path("src/swoop.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zio", .module = zio_dep.module("zio") },
        },
    });
    swoop_mod.addOptions("swoop_build_options", swoop_build_options);

    // Benchmark clients and their loopback servers share one build step.
    const benchmarks_step = b.step("benchmarks", "Build benchmark clients and servers");
    for ([_][]const u8{ "http", "ws", "tcp" }) |protocol| {
        const client_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("bench/client/{s}.zig", .{protocol})),
            .target = target,
            .optimize = optimize,
        });
        client_module.addImport("swoop", swoop_mod);
        const client = b.addExecutable(.{
            .name = b.fmt("swoop-{s}", .{protocol}),
            .root_module = client_module,
        });
        benchmarks_step.dependOn(&b.addInstallArtifact(client, .{}).step);

        const server_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("bench/server/{s}.zig", .{protocol})),
            .target = target,
            .optimize = optimize,
        });
        server_module.addImport("swoop", swoop_mod);
        server_module.addImport("zio", zio_dep.module("zio"));
        const bench_server = b.addExecutable(.{
            .name = b.fmt("{s}-server", .{protocol}),
            .root_module = server_module,
        });
        benchmarks_step.dependOn(&b.addInstallArtifact(bench_server, .{}).step);
    }

    const ws_message_module = b.createModule(.{
        .root_source_file = b.path("bench/client/ws_message.zig"),
        .target = target,
        .optimize = optimize,
    });
    ws_message_module.addImport("swoop", swoop_mod);
    const ws_message_client = b.addExecutable(.{
        .name = "swoop-ws-message",
        .root_module = ws_message_module,
    });
    benchmarks_step.dependOn(&b.addInstallArtifact(ws_message_client, .{}).step);

    const unit_tests = b.addTest(.{
        .root_module = swoop_mod,
    });
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/all.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "swoop", .module = swoop_mod },
                .{ .name = "zio", .module = zio_dep.module("zio") },
            },
        }),
    });
    if (b.option([]const u8, "test-filter", "Only compile tests whose names contain this text")) |filter| {
        const filters = b.allocator.dupe([]const u8, &.{filter}) catch @panic("out of memory");
        unit_tests.filters = filters;
        tests.filters = filters;
    }
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit and integration tests");
    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&run_tests.step);

    const benchmark_client_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/client/config.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "swoop", .module = swoop_mod }},
        }),
    });
    test_step.dependOn(&b.addRunArtifact(benchmark_client_tests).step);

    for ([_][]const u8{ "http", "ws", "ws_message", "tcp" }) |protocol| {
        const benchmark_client_test = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("bench/client/{s}.zig", .{protocol})),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "swoop", .module = swoop_mod }},
            }),
        });
        test_step.dependOn(&b.addRunArtifact(benchmark_client_test).step);
    }

    const fmt_check = b.addFmt(.{
        .paths = b.pathList(&.{ "build.zig", "src", "tests", "bench" }),
        .check = true,
    });
    const fmt_step = b.step("fmt-check", "Verify Zig source formatting");
    fmt_step.dependOn(&fmt_check.step);
}

fn extractVersionFromUrl(comptime url: []const u8) []const u8 {
    const marker = "/v";
    const start = (std.mem.lastIndexOf(u8, url, marker) orelse return "unknown") + marker.len;
    const end = std.mem.indexOfPos(u8, url, start, ".tar.gz") orelse url.len;
    return url[start..end];
}
