# Swoop Scenario & Operator Guide

This guide is for developers authoring **Swoop** load-testing scenarios and QA / performance engineers operating Swoop workloads in local benchmarking and CI pipelines.

For installation and a quick start, see [README.md](../README.md). For internal design details (module graph, `OpenRatePacer`, `SocketMeter`, histogram math, memory bounds), see [architecture.md](architecture.md). For a Chinese conceptual introduction to load testing, see [concepts/README.md](concepts/README.md).

---

## 1. Build Integration, CLI Runner & Shared `zio`

### Adding Scenario Executables (`addScenario`)

Swoop exports a build helper in `build.zig` so downstream repositories compile scenarios with consistent flags and run steps:

```zig
const swoop_build = @import("swoop");

const swoop_dep = b.dependency("swoop", .{
    .target = target,
    .optimize = optimize,
});

const checkout = swoop_build.addScenario(b, .{
    .swoop_module = swoop_dep.module("swoop"),
    .name = "checkout",
    .root_source_file = b.path("scenarios/checkout.zig"),
    .target = target,
    .optimize = optimize,
});
```

`addScenario` installs the compiled executable and registers `zig build run-<name>` with pass-through CLI arguments (`run.addPassthruArgs()`).

- **Shared `zio` convention**: If your repository also imports `zio` directly, pin `zio` to `v0.20.1` and pass only `{ .target = target, .optimize = optimize }` to `b.dependency("zio", ...)` so Zig's build cache deduplicates `zio` into one shared module instance.
- **Release builds for real measurements**: Always benchmark with `-Doptimize=ReleaseFast` (or `ReleaseSafe`). Debug builds skew generator CPU and tail latency.

### Runner Entrypoints & Exit Codes

Swoop provides two `main` helpers and two programmatic library entrypoints:

| Entrypoint | Use When |
| --- | --- |
| `swoop.runMain(scenario, init)` | Standard scenario CLI; reads `Scenario.options` (and optional `Scenario.runner_options`), parses `--format` / `--executors`, writes report to stdout |
| `swoop.runMainWithOptions(scenario, init, options, runner_options)` | Custom CLI binary (such as `bench/client/*.zig`) that parses its own flags and builds `swoop.Options` dynamically |
| `swoop.run(scenario, allocator, io)` | Embedded test/harness execution using `Scenario.options`; returns `swoop.Report` (caller owns `defer report.deinit()`) |
| `swoop.runWithOptions(scenario, allocator, io, options)` | Embedded execution with dynamically built `swoop.Options` (no `pub const options` declaration required) |

**CLI flags accepted by `swoop.runMain`**:
- `--format text|json` (default: `text`)
- `--executors N|auto` (`1..64` or `auto`; default: `1`)
- Unknown flags return `error.UnknownArgument` rather than being ignored silently.
- Scenarios can override runner defaults with `pub const runner_options: swoop.RunnerOptions = .{ .output_format = .json, .executors = .auto };`; CLI flags override those defaults.

**Exit codes**:
- `0`: Run completed and `report.thresholdsPassed() == true`.
- `2`: Run completed, full report flushed to stdout, and one or more configured thresholds failed (`report.thresholdsPassed() == false`).
- Non-zero Zig error return: Invalid options, unknown CLI flag, or runtime initialization failure.

> **Important**: `exitCode` reflects `report.thresholdsPassed()`, not `conclusion.verdict`. In CI pipelines, inspect JSON `verdict` (`pass` / `fail` / `inconclusive`) in addition to the exit code — for example, a run with zero configured thresholds or generator saturation produces `verdict = "inconclusive"` even if no threshold failed.

Format embedded `Report` values explicitly with `swoop.format.writeText(&report, writer)` or `swoop.format.writeJson(&report, writer)`.

---

## 2. Authoring Scenarios, `VuState` & Transactions

### Stateless vs. Stateful Scenarios

`swoop.run` / `swoop.runMain` accept three scenario forms via comptime dispatch (`src/engine.zig`):

1. **Stateless scenario type** (`MyScenario`): declares `pub fn run(vu: *swoop.Vu) !void`.
2. **Stateful scenario pointer or value** (`&scenario` or `scenario`): declares `pub fn run(self: *const MyScenario, vu: *swoop.Vu) !void` (or `*MyScenario` for mutable shared state with your own synchronization). No global variables are needed to pass parsed targets, payloads, or credentials.
3. **Per-VU persistent state (`pub const VuState`)**: declare `pub const VuState = struct { ... };` inside the scenario type to hold per-VU resources (such as a persistent `swoop.ws.Session`, `swoop.tcp.Stream`, or scratch buffer) across iterations and across compatible adjacent stages:
   - Optional `pub fn init(vu: *swoop.Vu) [! ]VuState` or `pub fn init(self: ..., vu: *swoop.Vu) [! ]VuState` (initialized lazily on the VU's first iteration; default-initialized `.{}` if omitted).
   - Optional `pub fn deinit(state: *VuState) void` or `pub fn deinit(state: *VuState, vu: *swoop.Vu) void` (called deterministically before shards and protocol gauges are torn down).
   - `run` receives an extra `*VuState` parameter: `run(vu: *swoop.Vu, state: *VuState) !void` or `run(self, vu: *swoop.Vu, state: *VuState) !void`.

### Virtual User (`*swoop.Vu`) Capabilities

Each VU owns:
- `vu.id: u32` — zero-based slot index within the current worker pool.
- `vu.iteration: u64` — monotonically incrementing per-VU iteration counter (starts at `0`, increments after each iteration).
- `vu.http: swoop.http.Client` — per-VU HTTP/1.1 & HTTPS client with a private lock-free LIFO keep-alive pool.
- `vu.connectWs(options)` / `vu.connectWsTarget(options)` / `vu.connectTcp(options)` — metered WebSocket (URL or pre-parsed `swoop.ws.Target`) and raw TCP constructors.
- `vu.random()` — deterministic `std.Random` seeded from `(evidence.random_seed, stage_index, vu.id)` via `SplitMix64`.
- `vu.allocator()` — shared run allocator (`transport.Context.allocator`).

### Recording Transactions (`vu.transaction` vs. `vu.begin`)

Only operations wrapped in a transaction (or unhandled errors escaping `Scenario.run`) enter request counts, latency histograms, and error classification:

- **`vu.transaction("name", fn, args)`**: Wraps either `fn(*swoop.Vu, ...)` or a struct method `fn(self, *swoop.Vu, ...)` (where `args[0]` is `self`). Measures elapsed monotonic microseconds, records success or classified failure into the VU's private shard, and propagates the error.
- **`vu.begin("name")` → `TransactionScope`**: For inline multi-step flows without extracting a helper function:
  - Call `defer scope.deinit();` immediately. If the scope exits without `succeed()`, `fail(err)`, or `finish(result)`, `deinit()` records `error.TransactionAborted` so attempts are never silently dropped.
  - Prefer `try scope.finish(expr)` in Zig `0.17` to preserve the exact error cause when propagating an error union.

> **Cardinality discipline**: Never embed user IDs, timestamps, or query parameters in transaction names. Swoop enforces `limits.max_transactions = 32` (`64 B` max per name). Excess names are collapsed into `__overflow__`, increment `cardinality_overflow`, and mark `evidence_complete = false` (`verdict = inconclusive`).

---

## 3. Load Models, Stages & Warmup

A `swoop.Plan` runs `1..16` sequential stages (`swoop.Stage`):

### Closed-Loop VUs (`closed_vus`)

```zig
.{ .closed_vus = .{
    .name = "steady",
    .measurement = .measured,
    .vus = 64,
    .duration = .fromSeconds(30),
} }
```

- All `vus` synchronize on a `StageBarrier` before the stage clock starts, then loop `Scenario.run` back-to-back until the stage deadline.
- Throughput self-regulates with target response time (Little's Law: `RPS ≈ VUs / latency`). Ideal for simulating a fixed population of active users or persistent connections (`swoop-ws-message`).

### Open-Loop Arrival Rate (`open_rate`)

```zig
.{ .open_rate = .{
    .name = "slo_1k",
    .measurement = .measured,
    .starts_per_second = 1000,
    .duration = .fromSeconds(30),
    .max_vus = 128,
    .late_policy = .drop, // or .start_late
} }
```

- Schedules `planned_starts = ceil(duration * starts_per_second)` at exact absolute offsets `t0 + i / rate` to prevent coordinated omission.
- Spawns `max_vus` persistent worker coroutines once (zero per-arrival spawn overhead).
- When all `max_vus` workers are busy at a scheduled tick:
  - `.drop` (default): increments `dropped_starts`, flags `generator_saturated = true`, and moves to the next tick.
  - `.start_late`: waits for a free VU up to the stage deadline; if acquired in time, increments `late_starts`, records `queue_delay`, and flags `generator_saturated = true`.
- Any scheduled starts still unlaunched at the stage deadline are added to `dropped_starts` so `planned_starts == actual_starts + dropped_starts` always holds.

### Warmup Isolation & Worker Pool Reuse

- Set `.measurement = .warmup` to exclude a stage's counts, latency, and load delivery from top-level `Report` aggregates and global thresholds (it still appears in `stages[]` for auditability).
- Adjacent stages with the **same load model and identical VU count** (`closed_vus.vus` or `open_rate.max_vus`) reuse the exact same `WorkerPool` — keeping HTTP keep-alive connections and `VuState` sessions warm into the measured stage while resetting shard counters cleanly. Changing load model or VU count tears down the old pool (calling `VuState.deinit` and closing idle connections) before initializing the new pool.

---

## 4. Protocol Clients & Lifetime Contracts

### HTTP/1.1 & HTTPS (`vu.http`)

- **Request methods**: `get`, `head`, `post`, `request` (taking pre-parsed `swoop.http.Origin` + target path — fastest for hot loops) and `getUrl`, `headUrl`, `postUrl`, `requestUrl` (parsing URLs per call).
- **Per-VU keep-alive pool**: Lock-free LIFO stack holding up to `16` idle connections per VU, keyed by `(scheme, host, port)`.
- **Auditability**: **No automatic redirect following** (`3xx` is returned as-is) and **no transparent retries**. Model retry behavior explicitly in your scenario if you want to measure it.
- **Single-consumption response body contract**: Every `Response` **must** call `defer response.deinit();` and consume the body at most once via one of:
  1. `response.drain()` — discards the body and returns bytes drained (required to return a keep-alive connection to the pool when you don't inspect the body).
  2. `response.readBodyInto(buf)` — zero-allocation read into a caller buffer (`<= 1 MiB`); returns a slice into `buf`.
  3. `response.readBody(max_bytes)` — returns `OwnedBody` (`defer body.deinit();`), exact-sized for `Content-Length` or lazily grown for chunked bodies, capped at `limits.max_inspected_body_bytes` (`1 MiB`).
  4. `response.readJson(T, max_bytes)` — returns `ParsedJson(T)` (`defer parsed.deinit();`), owning both the body bytes and parsed struct so borrowed string slices remain valid after `response.deinit()`.
  5. `response.readJsonDocument(max_bytes)` — returns `JsonDocument` (`defer doc.deinit();`) with typed path accessors (`string`, `integer`, `float`, `boolean`, `value`) taking `[]const swoop.http.PathSegment` (`.{ .field = "..." }` / `.{ .index = 0 }`).
- **Assertions**: `response.expectStatus(200)`, `response.expectHeader("content-type", "application/json")`, `body.expectEqual(...)`, `body.expectContains(...)`. All map to `ErrorCode.check`.
- **TLS**: System CA roots (`transport.RootStore`) are loaded lazily once on the first `https://` or `wss://` connection and shared read-only across all VUs. Plaintext runs incur zero CA loading cost. Configure `swoop.Options.tls_verification` (`.system`, `.self_signed`, or `.insecure_no_verification`) for staging or self-signed targets.

### WebSocket (`vu.connectWs`)

- Connects via RFC 6455 HTTP/1.1 Upgrade over `ws://` or `wss://`. Default `max_message_size = 64 KiB` (hard cap `1 MiB`); default `timeouts.read = .none` for long-lived sessions (handshake still bounds read to `30s` when `.none`).
- **Session methods**: `sendText`, `sendBinary`, `receive` (returns `error.WsRemoteClosed` on peer Close), `receiveOptional` (returns `null` on clean Close), `ping` (max `125 B`), `close`, `reconnect(options, policy)`, `deinit`.
- **Control frames**: Incoming `Ping` frames are answered automatically with `Pong`; unsolicited `Pong` is ignored; peer `Close` validates close payload, replies with `1000`, retires the session, and returns `null` / `error.WsRemoteClosed`.
- **Borrowed slice lifetime**: The slice inside `Session.Message` (`.text` / `.binary`) borrows the session's internal `rx_buf` and is **valid only until the next `receive*()` or `deinit()`**. Copy it if retained.
- **Explicit reconnection**: `session.reconnect(options, .{ .max_attempts = 3, .initial_delay = .fromMilliseconds(100), .max_delay = .fromSeconds(2) })` uses exponential backoff (up to `8` attempts) and records `reconnect_attempts`, `reconnect_succeeded`, and `reconnect_failed`.
- **Connection churn vs. persistent messaging**: Create/destroy `Session` inside `run` to benchmark handshake + churn (`bench/client/ws.zig`); store `Session` inside `VuState` to benchmark steady-state message throughput (`bench/client/ws_message.zig`).

### Raw TCP (`vu.connectTcp`) & Built-In Framing

- Connect with explicit `.{ .host = ..., .port = ... }` or `try swoop.tcp.ConnectOptions.fromUrl("tcp://host:port")`. Defaults: `read_buffer_size = 64 KiB`, `write_buffer_size = 4 KiB` (hard cap `1 MiB` each), `TCP_NODELAY` enabled, numeric-IP fast-path skips DNS.
- **Stream API**: `writeAll`, `flush`, `read`, `readAtLeast`, `setReadTimeout`, `setWriteTimeout`, `close`, `deinit`, plus standard `*std.Io.Reader` (`stream.reader()`) and `*std.Io.Writer` (`stream.writer()`).
- **Zero-copy framing (`swoop.tcp.framing`)**:
  - Prefer `stream.delimitedReader(.{ .delimiter = "\r\n", .max_frame = 4096 })` or `stream.lengthPrefixedReader(.{ .length_type = u32, .endian = .big, .max_frame = 65536, .includes_header = false })` to automatically normalize timeouts, disconnects, and frame limits into `swoop.tcp.Error` for telemetry.
  - Pure `framing.Delimited` / `framing.LengthPrefixed` over any `*std.Io.Reader` remain available for standalone unit/fuzz tests.
  - Returned frame slices borrow the stream's read buffer until the next `next()` / read call.

### Timeouts (`swoop.Timeouts`)

All protocols share `swoop.Timeouts`:
- `connect`: default `10s` (single absolute deadline spanning DNS + TCP connect + TLS handshake)
- `read`: default `30s` (WebSocket `ConnectOptions` overrides default to `.none` post-handshake)
- `write`: default `30s`

---

## 5. Thresholds, Verdicts, Evidence & JSON v1 Schema

### Threshold Types & Scoping

Configure up to `16` thresholds in `swoop.Options.thresholds`:

```zig
.thresholds = &.{
    .{ .latency_p99_us = .{ .less_than = 100_000, .scope = .{ .stage = "steady", .transaction = "orders.create" } } },
    .{ .error_rate = .{ .less_than = 0.005 } },
    .{ .actual_start_ratio = .{ .at_least = 0.99, .stage = "slo_1k" } },
},
```

- `latency_p99_us`: strictly `< limit` (microseconds), requires `latency_count > 0` and `latency_complete == true`.
- `error_rate`: strictly `< limit` (`failed / (succeeded + failed)`), requires `completed > 0`.
- `actual_start_ratio`: `>= limit` (`actual_starts / planned_starts`), requires `planned_starts > 0` and at least one matching `open_rate` stage (validated before execution).
- Empty observations **always fail** thresholds rather than passing with `0`.
- Unnamed stages receive automatic names `"stage-1"`, `"stage-2"`, etc.

### Verdict & Conclusion Semantics

Every `Report` synthesizes a `Conclusion` and `Verdict`:

| Condition | Resulting `verdict` |
| --- | --- |
| `!workload_delivered` (any measured open-rate stage dropped starts or missed `planned_starts`) | `inconclusive` |
| `!generator_healthy` (`generator_saturated == true`) | `inconclusive` |
| `!evidence_complete` (`queue_delay_dropped > 0`, `cardinality_overflow > 0`, incomplete threshold histogram, or `saturation.network == .detected`) | `inconclusive` |
| `!thresholds_configured` (`thresholds.len == 0`) | `inconclusive` |
| All above `true` and `thresholds_passed == true` | `pass` |
| All above `true` and `thresholds_passed == false` | `fail` |

### Evidence Metadata (`swoop.Evidence`)

Attach audit context via `swoop.Options.evidence`:
- `scenario_name` (defaults to `@typeName(Scenario)`, max `256 B`)
- `source_revision` (e.g., git commit SHA, max `128 B`)
- `random_seed` (`u64`, seeds deterministic per-VU PRNGs and enters `configuration_hash`)
- `target_saturation` / `network_saturation` (`unknown` | `not_detected` | `detected`; external monitoring signals fed into the report)

### JSON Output Contract (`--format json`, `schema_version: 1`)

Top-level JSON keys emitted by `format.writeJson` (`src/format.zig`):
- `schema_version`: `1`
- `verdict`: `"pass" | "fail" | "inconclusive"`
- `conclusion`: `{ workload_delivered, generator_healthy, thresholds_configured, thresholds_passed, evidence_complete }`
- `metadata`: `{ scenario_name, source_revision, random_seed, configuration_hash, swoop_version, zio_version, zig_version, os, arch }`
- `resources`: `{ cpu_user_ns, cpu_system_ns, process_peak_rss_bytes, fd_count }` (nullable where platform does not provide a reading; `null` does not mean zero)
- `saturation`: `{ generator, target, network }`
- `summary`: `{ duration_ns, wall_duration_ns, requests, succeeded, failed, canceled, bytes_sent, bytes_received, rps, p50_us, p75_us, p95_us, p99_us, p99_9_us, max_us, cardinality_overflow }`
- `load`: `{ planned_starts, actual_starts, late_starts, dropped_starts, peak_active_vus, saturated, queue_delay_dropped, queue_delay }`
- `protocols`: `{ websocket: {...}, tcp: {...} }`
- `thresholds[]`, `errors[]`, `transactions[]`, `stages[]`

### Error Taxonomy (`swoop.ErrorCode`)

Errors recorded in `errors[]` are classified into 10 stable buckets:
`dns`, `connect`, `tls`, `timeout`, `remote_closed`, `protocol`, `check`, `resource_limit`, `canceled`, `scenario`.

---

## 6. Hard Limits & Troubleshooting

### Hard Limits (`src/limits.zig`)

| Limit | Default / Cap |
| --- | --- |
| `max_stages` | `16` |
| `max_thresholds` | `16` |
| `max_transactions` | `32` (`64 B` max name; overflow → `__overflow__`) |
| `Shard.max_error_samples` | `8` per shard / report (`96 B` max message) |
| `default_json_body_bytes` / `max_inspected_body_bytes` | `64 KiB` / `1 MiB` |
| `default_ws_message_bytes` / `max_ws_message_bytes` | `64 KiB` / `1 MiB` |
| `max_ws_reconnect_attempts` | `8` |
| `max_ws_reconnect_delay_ns` | `24 h` |
| `max_tcp_buffer_bytes` | `1 MiB` |

### Common Symptoms & Diagnosis

| Symptom | Likely Cause | Check & Action |
| --- | --- | --- |
| `verdict: inconclusive` with `dropped_starts > 0` | Open-rate `max_vus` too small for target latency, or single executor CPU-bound | Check `peak_active_vus == max_vus` and `resources.cpu_user_ns`; raise `max_vus`, pass `--executors auto`, or reduce target rate |
| `verdict: inconclusive` with `thresholds_configured: false` | No thresholds declared in `options.thresholds` | Add at least one `Threshold` (`latency_p99_us`, `error_rate`, or `actual_start_ratio`) |
| `verdict: inconclusive` with `cardinality_overflow > 0` | Dynamic strings used as transaction names (`> 31` distinct names) | Normalize transaction names to bounded route/operation labels |
| Low HTTP RPS or ephemeral port exhaustion (`HttpConnectFailed`) | Missing `response.drain()` / body read, preventing keep-alive reuse | Ensure every HTTP response consumes or drains its body before `response.deinit()` |
| `HttpResourceLimit` / `WsResourceLimit` | Payload exceeded `max_bytes` / `max_message_size` (or `> 1 MiB` hard cap) | Raise per-call limit up to `1 MiB`, or use `drain()` when full body inspection is unnecessary |
| `error.UnknownArgument` from `runMain` | Custom CLI flags passed to `swoop.runMain` | Parse custom flags first and call `swoop.runMainWithOptions` |
