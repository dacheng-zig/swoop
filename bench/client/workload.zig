const client_config = @import("config.zig");
const swoop = @import("swoop");

pub const Spec = struct {
    pub const LoadModels = enum { both, closed_vus };

    executable: []const u8,
    scenario_name: []const u8,
    transaction_name: []const u8,
    description: []const u8,
    target_hint: []const u8,
    load_models: LoadModels = .both,
    default_vus: ?u32 = null,
    default_duration_ms: u64 = 3000,
};

pub fn options(
    spec: Spec,
    config: client_config.Config,
    stages: *[2]swoop.Stage,
    thresholds: *[3]swoop.Threshold,
) swoop.Options {
    return config.options(
        spec.scenario_name,
        spec.transaction_name,
        config.buildStages(stages),
        thresholds,
    );
}
