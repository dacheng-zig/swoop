const std = @import("std");

pub const max_thresholds: usize = 16;
pub const max_transactions: usize = 32;
pub const max_metric_name_bytes: usize = 64;
pub const max_stages: usize = 16;
pub const max_trend_buckets: usize = 190;
pub const max_run_duration_ns: u64 = 24 * 60 * 60 * std.time.ns_per_s;
pub const default_json_body_bytes: usize = 64 * 1024;
pub const max_inspected_body_bytes: usize = 1024 * 1024;
pub const default_ws_message_bytes: usize = 64 * 1024;
pub const max_ws_message_bytes: usize = 1024 * 1024;
pub const max_ws_reconnect_attempts: u8 = 8;
pub const max_tcp_buffer_bytes: usize = 1024 * 1024;
