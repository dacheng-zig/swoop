const std = @import("std");

pub const ScenarioBuildOptions = struct {
    swoop_module: *std.Build.Module,
    name: []const u8,
    root_source_file: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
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
    if (b.args) |args| run.addArgs(args);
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
    const talon_dep = b.dependency("talon", .{
        .target = target,
        .optimize = optimize,
    });

    // Configure the library module once; executables below import this same module.
    const swoop_build_options = b.addOptions();
    swoop_build_options.addOption([]const u8, "swoop_version", "0.0.1");
    swoop_build_options.addOption([]const u8, "talon_version", "0.1.0");
    swoop_build_options.addOption([]const u8, "zio_version", "0.17.0");

    const swoop_mod = b.addModule("swoop", .{
        .root_source_file = b.path("src/swoop.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "talon", .module = talon_dep.module("talon") },
            .{ .name = "zio", .module = zio_dep.module("zio") },
        },
    });
    swoop_mod.addOptions("swoop_build_options", swoop_build_options);

    // Benchmark clients and their loopback targets share one build step.
    const benchmarks_step = b.step("benchmarks", "Build benchmark clients and targets");
    for ([_][]const u8{ "http", "ws", "tcp" }) |protocol| {
        const client_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("bench/client/{s}.zig", .{protocol})),
            .target = target,
            .optimize = optimize,
        });
        client_module.addImport("swoop", swoop_mod);
        const client = b.addExecutable(.{
            .name = b.fmt("swoop-client-{s}", .{protocol}),
            .root_module = client_module,
        });
        benchmarks_step.dependOn(&b.addInstallArtifact(client, .{}).step);

        const target_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("bench/target/{s}.zig", .{protocol})),
            .target = target,
            .optimize = optimize,
        });
        target_module.addImport("talon", talon_dep.module("talon"));
        target_module.addImport("zio", zio_dep.module("zio"));
        const bench_target = b.addExecutable(.{
            .name = b.fmt("swoop-target-{s}", .{protocol}),
            .root_module = target_module,
        });
        benchmarks_step.dependOn(&b.addInstallArtifact(bench_target, .{}).step);
    }

    const ws_message_module = b.createModule(.{
        .root_source_file = b.path("bench/client/ws_message.zig"),
        .target = target,
        .optimize = optimize,
    });
    ws_message_module.addImport("swoop", swoop_mod);
    const ws_message_client = b.addExecutable(.{
        .name = "swoop-client-ws-message",
        .root_module = ws_message_module,
    });
    benchmarks_step.dependOn(&b.addInstallArtifact(ws_message_client, .{}).step);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/all.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "swoop", .module = swoop_mod },
                .{ .name = "talon", .module = talon_dep.module("talon") },
                .{ .name = "zio", .module = zio_dep.module("zio") },
            },
        }),
    });
    if (b.option([]const u8, "test-filter", "Only compile tests whose names contain this text")) |filter| {
        tests.filters = b.allocator.dupe([]const u8, &.{filter}) catch @panic("out of memory");
    }
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit and integration tests");
    test_step.dependOn(&run_tests.step);

    const benchmark_client_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/client/config.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "swoop", .module = swoop_mod }},
        }),
    });
    const run_benchmark_client_tests = b.addRunArtifact(benchmark_client_tests);
    test_step.dependOn(&run_benchmark_client_tests.step);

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
}
