const swoop = @import("swoop");

pub const LoadModel = union(enum) {
    closed_vus: u32,
    open_rate: struct {
        rate: u64,
        max_vus: u32 = 64,
    },
};

pub const Config = struct {
    target: []const u8 = "",
    load: LoadModel,
    duration_ms: u64 = 3000,
    warmup_ms: u64 = 1000,
    random_seed: u64 = 1,
    output_format: swoop.OutputFormat = .text,
    executors: swoop.Executors = .exact(1),

    pub fn isOpenRate(self: Config) bool {
        return self.load == .open_rate;
    }

    pub fn buildStages(self: Config, storage: *[2]swoop.Stage) []const swoop.Stage {
        var index: usize = 0;
        if (self.warmup_ms != 0) {
            storage[index] = self.buildStage("warmup", .warmup, self.warmup_ms);
            index += 1;
        }
        storage[index] = self.buildStage("measured", .measured, self.duration_ms);
        return storage[0 .. index + 1];
    }

    fn buildStage(self: Config, name: []const u8, measurement: swoop.Stage.Measurement, duration_ms: u64) swoop.Stage {
        return switch (self.load) {
            .open_rate => |open| .{ .open_rate = .{
                .name = name,
                .measurement = measurement,
                .starts_per_second = open.rate,
                .duration = .fromMilliseconds(duration_ms),
                .max_vus = open.max_vus,
                .late_policy = .drop,
            } },
            .closed_vus => |vus| .{ .closed_vus = .{
                .name = name,
                .measurement = measurement,
                .vus = vus,
                .duration = .fromMilliseconds(duration_ms),
            } },
        };
    }

    pub fn runnerOptions(self: Config) swoop.RunnerOptions {
        return .{
            .output_format = self.output_format,
            .executors = self.executors,
        };
    }

    pub fn options(
        self: Config,
        scenario_name: []const u8,
        round_trip_transaction: []const u8,
        stages: []const swoop.Stage,
        threshold_storage: *[3]swoop.Threshold,
    ) swoop.Options {
        threshold_storage.* = .{
            .{ .latency_p99_us = .{
                .less_than = 1_000_000,
                .scope = .{ .stage = "measured", .transaction = round_trip_transaction },
            } },
            .{ .error_rate = .{ .less_than = 0.001 } },
            .{ .actual_start_ratio = .{
                .at_least = 0.99,
                .stage = "measured",
            } },
        };
        return .{
            .plan = .{ .stages = stages },
            .thresholds = if (self.isOpenRate()) threshold_storage else threshold_storage[0..2],
            .evidence = .{
                .scenario_name = scenario_name,
                .random_seed = self.random_seed,
            },
        };
    }
};
