# Swoop

[English](README.md) | [简体中文](README.zh_CN.md)

[![Zig 0.17.0+](https://img.shields.io/badge/Zig-0.17.0%2B-f7a41d?logo=zig&logoColor=white)](https://ziglang.org/)
[![zio v0.20.1](https://img.shields.io/badge/zio-v0.20.1-2563eb)](https://github.com/lalinsky/zio)
[![License: MIT](https://img.shields.io/badge/License-MIT-10b981.svg)](LICENSE)

**A Zig-native, auditable, single-machine load testing framework for HTTP/1.1, HTTPS, WebSocket, and raw TCP**, built directly on [`lalinsky/zio`](https://github.com/lalinsky/zio) (`v0.20.1`) and Zig `0.17+` standard library codecs with zero C dependencies and no embedded scripting VM.

In Swoop, **Zig is the scenario language**: load plans, stateful workflows, protocol assertions, and pass/fail thresholds compile into a single native binary — delivering **honest open-rate/closed-VU load models, lock-free per-VU HDR latency histograms, hard resource bounds, and verifiable verdicts**.

> **Part of the `dacheng-zig` web stack:** `zio` (coroutine runtime) → [`falcon`](https://github.com/dacheng-zig/falcon) (HTTP/1.1 + SSE + WebSocket server) → [`wing`](https://github.com/dacheng-zig/wing) (web framework) / [`wing-app`](https://github.com/dacheng-zig/wing-app) (service starter), alongside [`kite`](https://github.com/dacheng-zig/kite) (HTTP client) and **`swoop`** (load testing).
> Use **Swoop** to benchmark, capacity-test, and CI-gate HTTP, WebSocket, or custom TCP services with reproducible native workloads.

---

## Why Swoop?

Compared to scripting-VM load generators or HTTP-only micro-benchmark tools:

- **Native Zig scenarios, zero interpreter overhead**: Author stateless (`type`) or stateful (`*T` / value) scenarios directly in Zig. Use optional `pub const VuState` to hold long-lived WebSocket/TCP sessions or per-VU buffers across iterations and compatible stages (`warmup` → `measured`) without globals.
- **Honest load models & saturation detection**: Run multi-stage plans mixing **closed-loop VUs** (`closed_vus`) and **open-loop arrival rates** (`open_rate`, scheduled on absolute timestamps with explicit `.drop` or `.start_late` policies). Generator saturation, late starts, dropped starts, and queue delay are recorded explicitly and turn verdicts `inconclusive` rather than silently under-delivering load.
- **Protocol-native & auditable by default**: Built-in HTTP/1.1 & HTTPS (lock-free per-VU LIFO keep-alive pool, lazy OS CA roots), RFC 6455 WebSocket (zero-alloc send masking, lazy bounded receive assembly, explicit `reconnect`), and metered raw TCP with zero-copy `swoop.tcp.framing` (`Delimited`, `LengthPrefixed`). No automatic redirects and no transparent retries.
- **Bounded telemetry & CI-ready evidence**: Lock-free per-VU `Shard`s, division-free `1/64` `HdrHistogram` (inclusive upper-bound percentiles), capped transaction cardinality (`32`), fixed error sample caps, `wrk`-style terminal text output by default, and fixed-schema JSON (`schema_version: 1`) with SHA-256 configuration hashes and dedicated exit code `2` on threshold failure.

---

## Quick Start

### Prerequisites

- **Zig `0.17.0+`** (`minimum_zig_version = "0.17.0"`, verified with Zig `0.17.1`)
- **Zero system C dependencies** (only external dependency: `lalinsky/zio v0.20.1`)

### 1. Add `swoop` to Your Project

```bash
zig fetch --save git+https://github.com/dacheng-zig/swoop#0.1.0
```

Wire a scenario executable in `build.zig` using `swoop`'s `addScenario` helper (which creates both an install step and a `zig build run-<name>` step forwarding CLI arguments):

```zig
const swoop_build = @import("swoop");

const swoop_dep = b.dependency("swoop", .{
    .target = target,
    .optimize = optimize,
});

_ = swoop_build.addScenario(b, .{
    .swoop_module = swoop_dep.module("swoop"),
    .name = "checkout",
    .root_source_file = b.path("scenarios/checkout.zig"),
    .target = target,
    .optimize = optimize,
});
```

> **Shared `zio` convention**: If your project also imports `zio` directly alongside `swoop`, align `zio` on `v0.20.1` and pass only `{ .target = target, .optimize = optimize }` to `b.dependency("zio", ...)` so Zig's build cache deduplicates `zio` into one shared module instance.

### 2. Minimal HTTP Scenario

```zig
const std = @import("std");
const swoop = @import("swoop");

const HealthScenario = struct {
    pub const options: swoop.Options = .{
        .plan = .{ .stages = &.{
            .{ .closed_vus = .{
                .name = "warmup",
                .measurement = .warmup,
                .vus = 32,
                .duration = .fromSeconds(2),
            } },
            .{ .closed_vus = .{
                .name = "steady",
                .vus = 32,
                .duration = .fromSeconds(30),
            } },
        } },
        .thresholds = &.{
            .{ .latency_p99_us = .{ .less_than = 200_000 } },
            .{ .error_rate = .{ .less_than = 0.01 } },
        },
    };

    pub fn run(vu: *swoop.Vu) !void {
        try vu.transaction("health", checkHealth, .{});
    }

    fn checkHealth(vu: *swoop.Vu) !void {
        var response = try vu.http.getUrl("http://127.0.0.1:8080/health");
        defer response.deinit();
        try response.expectStatus(200);
        _ = try response.drain();
    }
};

pub fn main(init: std.process.Init) !u8 {
    return swoop.runMain(HealthScenario, init);
}
```

Run with default `wrk`-style text output, or switch to fixed-schema JSON and multi-core `zio` executors via CLI flags:

```bash
zig build run-checkout -Doptimize=ReleaseFast
zig build run-checkout -Doptimize=ReleaseFast -- --format json --executors auto
```

Or run the bundled HTTP, WebSocket, and TCP benchmark workloads directly from this repository:

```bash
zig build benchmarks -Doptimize=ReleaseFast
./zig-out/bin/http-server &
./zig-out/bin/swoop-http --rate 1000 --max-vus 64 --duration-ms 10000 http://127.0.0.1:19092/
```

---

## Common Patterns

### HTTP Body & JSON Validation with `TransactionScope`

```zig
const OrderReply = struct { id: u64, status: []const u8 };

fn createOrder(vu: *swoop.Vu) !void {
    var scope = vu.begin("orders.create");
    defer scope.deinit();

    const result: anyerror!void = blk: {
        var res = vu.http.requestUrl(.{
            .method = .POST,
            .url = "http://127.0.0.1:8080/api/orders",
            .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
            .body = .{ .bytes = "{\"sku\":\"widget\",\"qty\":1}" },
        }) catch |err| break :blk err;
        defer res.deinit();

        res.expectStatus(201) catch |err| break :blk err;

        // Typed JSON parse (or use `res.readBodyInto(buf)` / `res.readJsonDocument(64 * 1024)`).
        var parsed = res.readJson(OrderReply, swoop.http.default_json_body_bytes) catch |err| break :blk err;
        defer parsed.deinit();
        if (!std.mem.eql(u8, parsed.value().status, "created")) break :blk error.UnexpectedOrderStatus;
        break :blk {};
    };
    try scope.finish(result);
}
```

### Persistent WebSocket Sessions via `VuState`

```zig
const WsEcho = struct {
    url: []const u8,
    payload: []const u8,

    pub const VuState = struct {
        session: swoop.ws.Session,

        pub fn init(self: *const WsEcho, vu: *swoop.Vu) !VuState {
            return .{ .session = try vu.connectWs(.{
                .url = self.url,
                .timeouts = .{ .read = .fromSeconds(30) },
                .max_message_size = 64 * 1024,
            }) };
        }

        pub fn deinit(state: *VuState) void {
            state.session.deinit();
        }
    };

    pub fn run(self: *const WsEcho, vu: *swoop.Vu, state: *VuState) !void {
        try vu.transaction("ws.echo", echoOnce, .{ self, &state.session });
    }

    fn echoOnce(self: *const WsEcho, _: *swoop.Vu, session: *swoop.ws.Session) !void {
        try session.sendBinary(self.payload);
        const msg = try session.receive(); // borrowed slice valid until next receive/deinit
        switch (msg) {
            .binary => |bytes| if (!std.mem.eql(u8, bytes, self.payload)) return error.UnexpectedBody,
            .text => return error.UnexpectedBody,
        }
    }
};
```

### Metered Raw TCP with Zero-Copy Framing

```zig
fn pingTcp(vu: *swoop.Vu) !void {
    var stream = try vu.connectTcp(try swoop.tcp.ConnectOptions.fromUrl("tcp://127.0.0.1:19090"));
    defer stream.deinit();

    try stream.writeAll("PING\r\n");
    try stream.flush();

    var lines = swoop.tcp.framing.Delimited(.{
        .delimiter = "\r\n",
        .max_frame = 4096,
    }).init(stream.reader());
    const reply = (try lines.next()) orelse return error.TcpRemoteClosed;
    if (!std.mem.eql(u8, reply, "PONG")) return error.UnexpectedBody;
}
```

---

## Defaults, Auditability & Scope

- **Auditability invariants**:
  - HTTP **never follows redirects** and **never retries transparently** — preventing load from drifting to unauthorized targets or hiding failed attempts.
  - Open-rate stages track `planned_starts`, `actual_starts`, `late_starts`, `dropped_starts`, and `queue_delay` histograms. Generator saturation or incomplete evidence forces `verdict = inconclusive`.
  - Thresholds fail on empty observations (never passing on zero samples) and exit with status code **`2`** only after flushing the full report.
- **Hard resource limits (`src/limits.zig`)**: max `16` stages, `16` thresholds, `32` distinct transaction names (`64 B` max name; overflow recorded under `__overflow__`), `8` error samples per shard/report, `1 MiB` inspected HTTP body cap (`64 KiB` JSON default), `1 MiB` WebSocket message cap (`64 KiB` default, max `8` reconnect attempts), `1 MiB` TCP buffer cap, and `24 h` max run duration.
- **Platforms**: Tested on macOS (`kqueue`) and Linux (`io_uring` / `epoll`). `getrusage`-based CPU and peak RSS snapshots are collected on POSIX targets and left `null` where unsupported.
- **Non-Goals**:
  - **Single-machine only**: No distributed worker controller, cluster agent, or cloud control plane.
  - **HTTP/1.1, WebSocket, and raw TCP only**: HTTP/2 (RFC 9113) and HTTP/3 / QUIC are not implemented.
  - **No embedded scripting runtime or GUI**: Scenarios are compiled Zig modules.
- **Versioning**: Follows [Semantic Versioning](https://semver.org/) (`0.x` minor releases may refine public APIs).

---

## Benchmarks & Documentation

### Runnable Benchmark Workloads (`bench/`)

Build all 7 executables with `zig build benchmarks -Doptimize=ReleaseFast`. See [bench/README.md](bench/README.md) for full CLI flags and usage examples.

| Executable | Role | Covers |
| --- | --- | --- |
| `swoop-http` / `http-server` | HTTP/1.1 benchmark & loopback server (`:19092`) | Closed-VU or open-rate keep-alive GET workload |
| `swoop-ws` / `ws-server` | WebSocket churn benchmark & echo server (`:19091`) | Full TCP + HTTP Upgrade + 32 B echo + Close per iteration |
| `swoop-ws-message` | Persistent WebSocket message benchmark | Long-lived `VuState` sessions (`--vus`), lockstep 32 B echo |
| `swoop-tcp` / `tcp-server` | Raw TCP benchmark & framed echo server (`:19090`) | Length-prefixed 32 B binary echo round trips |

### Documentation

| Document | Audience |
| --- | --- |
| [Documentation Index](docs/README.md) | All readers: audience-oriented map of guides, architecture docs, concept tutorials, and benchmark docs |
| [Scenario & Operator Guide](docs/guide.md) | Scenario authors, QA & CI operators: `addScenario`, `VuState`, load models, protocols, thresholds, JSON v1 schema, troubleshooting |
| [Architecture & Internals](docs/architecture.md) | Maintainers & auditors: acyclic module graph, `OpenRatePacer`, `SocketMeter`, `HdrHistogram`/`CompactHistogram`, memory bounds |
| [Concept Learning Path (简体中文)](docs/concepts/README.md) | Newcomers to load testing & codebase readers: 9-part progressive guide linking load-testing fundamentals to `src/` |
| [Benchmark Workloads](bench/README.md) | Evaluators running the bundled HTTP, WebSocket, and TCP benchmark clients/servers |

---

## Development & Testing

```bash
zig build test --summary all                     # Run src/ unit tests, tests/ integration suites, and bench/ CLI tests
zig build fmt-check                              # Verify Zig formatting across build.zig, src/, tests/, and bench/
zig build benchmarks -Doptimize=ReleaseFast      # Build all benchmark clients and loopback servers
```

---

## Acknowledgements & License

Built directly on [`lalinsky/zio`](https://github.com/lalinsky/zio) and the Zig standard library.

MIT — Copyright (c) 2026 Dacheng Gao. See [LICENSE](LICENSE).
