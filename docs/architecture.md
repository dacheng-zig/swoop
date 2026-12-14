# Swoop Architecture & Internals

> **Audience:** Maintainers, contributors, and engineers auditing Swoop's module boundaries, pacing math, histogram accuracy, memory bounds, and `zio` transport integration.
> **Applies to:** Swoop `0.1.0+` (Zig `0.17.0+`, `lalinsky/zio v0.20.1`).

---

## 1. Acyclic Module Topology & Dependency Boundaries

Swoop has **zero C dependencies** and only one external package (`lalinsky/zio v0.20.1`). All protocol codecs build directly on Zig's standard library (`std.http`, `std.crypto.tls`, `std.json`) and `zio.net`.

The module graph is strictly acyclic with a thin public facade (`src/swoop.zig`) concealing internal machinery (`limits`, `target`, `plan`, `histogram`, `telemetry`, `transport`, `engine`, `runner`, `resource`):

```mermaid
flowchart TD
    Root["swoop.zig<br/>Public facade"]

    Root --> Runner["runner.zig<br/>CLI flags (--format, --executors)<br/>zio.Runtime bootstrap & exit codes (0 / 2)"]
    Root --> Engine["engine.zig<br/>ScenarioBinding / RetainedPool / StageBarrier<br/>OpenRatePacer"]
    Root --> Format["format.zig<br/>wrk-style text & JSON schema_version=1"]
    Root --> Vu["vu.zig<br/>Vu context / TransactionScope / SplitMix64 PRNG<br/>Unified protocol handles & nested tx depth"]

    Runner --> Engine
    Runner --> Report["report.zig<br/>Offline recordStage / finalize<br/>Threshold eval & Verdict synthesis"]
    Runner --> Format
    Format --> Report

    Engine --> Vu
    Engine --> Report
    Engine --> Plan["plan.zig<br/>Plan / Stage / OpenRateSchedule<br/>Duplicate-name & plan validation"]
    Engine --> Evidence["evidence.zig<br/>Metadata & strongly-typed SHA-256 config hash"]
    Engine --> Resource["resource.zig<br/>POSIX getrusage CPU & peak RSS delta"]

    Vu --> Http["http.zig<br/>HTTP/1.1 & HTTPS client / per-VU LIFO pool<br/>Lazy head_buf / BodyState / OwnedBody & JSON"]
    Vu --> Ws["ws.zig<br/>RFC 6455 Session / SIMD masking<br/>Lazy rx_buf / control frames / reconnect"]
    Vu --> Tcp["tcp.zig<br/>Metered raw TCP Stream (single-alloc buffer)<br/>Zero-copy framing + auto-normalized StreamFramer"]

    Ws --> Http
    Http --> Transport["transport.zig<br/>dialTcp numeric-IP fast path / RootStore<br/>SocketMeter / pure PlainState & TlsState / ErrorKind"]
    Ws --> Transport
    Tcp --> Transport
    Engine --> Transport

    Http --> Target["target.zig<br/>Zero-alloc URI parsing & TlsVerification"]
    Ws --> Target
    Tcp --> Target
    Transport --> Target
    Evidence --> Plan
    Evidence --> Threshold["threshold.zig<br/>Typed thresholds & scoped summaries"]
    Evidence --> Target

    Report --> Plan
    Report --> Threshold
    Report --> Telemetry["telemetry.zig<br/>Per-VU Shard / TransactionTable / ProtocolState"]
    Report --> Evidence
    Report --> Resource
    Vu --> Telemetry
    Transport --> Telemetry
    Telemetry --> Histogram["histogram.zig<br/>Unified LogHistogram: HdrHistogram (1/64) & CompactHistogram (1/32)"]

    Plan --> Limits["limits.zig<br/>Compile-time hard bounds"]
    Plan --> Threshold
    Threshold --> Limits
    Telemetry --> Limits
    Http --> Limits
    Ws --> Limits
    Tcp --> Limits
```

### Separation of Hot Path vs. Offline Path

- **Hot path (per-VU, zero cross-VU locks)**: `Scenario.run` → `Vu` → `http`/`ws`/`tcp` → `transport.SocketMeter` → private `telemetry.Shard`. The only shared atomics touched during a run are `ProtocolState` connection open/close gauges (each counter isolated on its own cache line) and `open_rate` `OpenStageControl` counters (cache-line isolated `active`, `peak`, and `stopping`).
- **Offline path (stage end / run end)**: `Report.recordStage`, `Report.recordTeardownCloses`, `Report.finalize`, `resource.delta`, and `format.writeText`/`writeJson` execute strictly after workers are stopped and joined.

---

## 2. Execution Engine & Pacing Architecture (`src/engine.zig`)

### Comptime `ScenarioBinding`

`ScenarioBinding(T, Ctx, is_val)` inspects the scenario type at compile time to support:
- Stateless types (`type`) with `run(*Vu)` or `run(*Vu, *VuState)`.
- Stateful pointers (`*T` / `*const T`) and values (`T`) with `run(self, *Vu)` or `run(self, *Vu, *VuState)`.
- Optional `pub const VuState` with flexible `init` (`init(*Vu)` or `init(ctx, *Vu)`, optional error union) and `deinit` (`deinit(*VuState)` or `deinit(*VuState, *Vu)`).

Zero dynamic dispatch or heap-allocated closures are created per scenario or per iteration.

### Persistent `RetainedPool` & Stage Transitions

`RetainedPool(Binding)` (tagged union of `.none`, `.closed`, `.open`) wraps `WorkerPool(Binding, Slot)` so at most one pool is active at any time and `[]telemetry.Shard` / `[]Slot` are allocated once per compatible stage run:
- At the start of every stage (including reused pools), each VU's PRNG is re-seeded deterministically via `SplitMix64` from `(evidence.random_seed, stage_index, vu_index)`.
- Between adjacent stages of the **same load model and identical VU count**, `engine.runWithContext` retains the existing `WorkerPool` and calls `shard.reset()` (clearing counters/histograms while retaining heap capacities). This lets `warmup` genuinely warm per-VU HTTP keep-alive sockets and `VuState` sessions before `measured`.
- On load-model change, VU-count change, or run completion, `WorkerPool.deinit` tears down `VuState` and `Vu.http` **before** freeing `shards`, folds any teardown `connections_closed` counts into `Report` when measured stages ran, and finishes **before** `Report.finalize` snapshots final gauges and process resources.

### Closed-VU vs. Open-Rate Scheduling

- **`closed_vus`**: Spawns `vus` coroutines onto a `zio.Group`. All VUs arrive at `StageBarrier` (`ready_count` + `all_ready` + `start` events), then the coordinator captures `deadline_ns = nowNs() +| duration_ns`, releases `start`, sleeps `duration`, and cancels the group.
- **`open_rate`**:
  - Spawns `max_vus` persistent `OpenWorker` coroutines **once** and parks them on per-slot `zio.Event` (`slot.wake`), recycling idle indices through a bounded `zio.Channel(u32)` — zero per-arrival coroutine spawn overhead.
  - **`OpenRateSchedule`**: Computes `planned_starts = ceil(duration_ns * rate / 1e9)` and exact `u128`-safe absolute offsets `offsetNs(i) = i * 1e9 / rate`.
  - **`OpenRatePacer`**: Pure, clock-injected state machine shared between live runs and deterministic unit tests:
    - `late_tolerance_ns = max(interval_ns, 1 ms)` — tolerates benign OS timer wake jitter when a VU is immediately free.
    - `saturation_lag_ns = max(interval_ns, 10 ms)` — sustained scheduler lag or any VU exhaustion (`waited_for_vu` under `.start_late`, or any `.drop`) sets `saturated = true`.
    - `finishAtDeadline()` accounts for all unlaunched starts at the stage deadline so `planned_starts == actual_starts + dropped_starts` is conserved strictly.
    - Unentered wakes canceled during shutdown are reconciled into `iterations_canceled` and `canceled` counters so no launched start disappears from accounting.

---

## 3. Transport & Protocol Internals

### Unified Outbound Transport (`src/transport.zig`)

- **Numeric-IP fast-path (`dialTcp`)**: Attempts `zio.net.IpAddress.parseIp(host, port)` before invoking `zio.net.HostName.connect`, avoiding DNS resolver overhead on loopback/IP targets. Applies one single absolute `deadline` across DNS + TCP connect (+ TLS handshake) and enables `TCP_NODELAY`.
- **Lazy `RootStore`**: Protected by an atomic `loaded` flag + `zio.Mutex`; rescans OS CA roots once on the first `https://`/`wss://` connection and shares the bundle read-only via `std.Io.RwLock`. Plaintext runs never touch disk or system keychains.
- **Intrusive `SocketMeter`**: Wraps `zio.net.Stream.Reader`/`Writer` with custom `std.Io.Reader`/`Writer` vtables that increment `shard.bytes_sent` / `shard.bytes_received` (and optional `shard.tcp.*` wire counters) directly at the socket boundary — capturing exact wire bytes including HTTP headers, TLS records, and WebSocket framing.
- **Heap-pinned `Connection`**: Discriminated union of `*PlainState` (`16 KiB` read + `4 KiB` write) and `*TlsState` (`4 × std.crypto.tls.Client.min_buffer_len`). Heap-pinning keeps internal pointers stable for `std.Io.Reader`/`Writer` and `std.crypto.tls.Client` while keeping coroutine stacks small and avoiding HTTP-specific `head_buf` bloat on long-lived WebSocket connections.
- **Unified transport error classification**: `transport.classifyError`, `SocketMeter.classifyReadError`/`classifyWriteError`, and `Connection.classifyReadError`/`classifyWriteError` own DNS, connect, TLS, timeout, cancel, remote-close, and resource-limit mapping once at the transport boundary.

### Protocol Implementations

- **HTTP/1.1 & HTTPS (`src/http.zig`)**:
  - Uses Zig `std.http.Reader` / `std.http.HeaderIterator` over `Connection` with zero third-party HTTP code.
  - Lock-free per-VU LIFO idle pool (`max_idle_connections = 16`, inline `OriginKey` copied into `Response` so temporary URL buffers never dangle); evicts oldest entry when full.
  - Lazily allocates one reusable `16 KiB` `head_buf` per HTTP-using VU (with automatic fallback allocation for overlapping concurrent responses) — zero memory cost for pure WS/TCP VUs and zero per-request head allocations in steady state.
  - Explicit `BodyState` state machine (`.none_unread`, `.none_consumed`, `.unread`, `.consumed`, `.failed`): claiming an unread body pessimistically transitions to `.failed` until all bytes are read, guaranteeing OOM or size-limit errors never return a desynchronized socket to the keep-alive pool.
  - Rejects `CR`/`LF` injection in request targets and headers; skips up to `8` interim `1xx` heads; never follows redirects or retries transparently.
- **WebSocket (`src/ws.zig`)**:
  - Handshakes via stateless `http.upgradeWebSocket` directly over `transport.Context` (no coupling to `http.Client` pool state and zero `head_buf` allocation), transferring `Connection` ownership to `ws.Session`.
  - Single liveness truth (`conn: ?transport.Connection`): `close()` and protocol errors immediately close the socket and release buffers; `reconnect()` retains `rx_buf` capacity. Supports both URL-based `connectWs` and pre-parsed `connectWsTarget`.
  - Client-side masking runs in `4 KiB` stack chunks using 16-byte SIMD XOR (`@Vector(16, u8)`) — zero heap allocations on send.
  - Inbound frame assembly grows `rx_buf` lazily up to `max_message_size` (capped at `1 MiB`), avoiding eager `1 MiB` allocations for small messages; validates RFC 6455 reserved bits, server unmasked invariant, control frame limits (`<= 125 B`, `fin == true`), close payload codes, and UTF-8 on text frames.
- **Raw TCP (`src/tcp.zig`)**:
  - Allocates one contiguous bounded read+write buffer (`<= 1 MiB` each), attaches `SocketMeter` directly to `shard.tcp`, and exposes both pure `framing.Delimited` / `framing.LengthPrefixed` over `*std.Io.Reader` and auto-normalizing `stream.delimitedReader` / `stream.lengthPrefixedReader`.

---

## 4. Telemetry, Histograms & Bounded Memory

### Histograms (`src/histogram.zig`)

| Type | Precision | Storage | Used By |
| --- | --- | --- | --- |
| `HdrHistogram` | `1/64` relative (`<= 1.56%` above `127 us`; exact `1 us` for `0..127 us`) up to `60 s` | `LogHistogram(6, u64)` (`[1344]u64`, `10,752 B`) | `Shard.latency`, lazy `Shard.queue_delay`, `Report.latency`, lazy `Report.queue_delay` |
| `CompactHistogram` | Uniform `1/32` relative (`<= 3.125%` above `63 us`; exact `1 us` for `0..63 us`) up to `60 s` | `LogHistogram(5, u32)` (`[704]u32`, `2,816 B`) | Per-transaction latency (`TransactionMetrics`) and per-stage summaries (`StageMetrics`) |

- **Division-free O(1) indexing**: Both histograms instantiate `LogHistogram(sub_bucket_bits, CountT)` using `@clz`/`log2_int` and bit shifts — zero integer divisions and zero binary searches or array shifts on the hot path.
- **Conservative upper-bound percentiles**: Both histograms report inclusive bucket upper bounds (`upperValueForIndex`) so quantization rounding never makes latency thresholds pass optimistically.
- **Dual recording optimization**: `Shard.recordTransactionSuccess`/`Failure` computes the `HdrHistogram` `bucket_index` once and converts it to `CompactHistogram` in one bit shift (`recordFromHdrIndex`).

### Bounded Cardinality & Error Attribution (`src/telemetry.zig`)

- **`TransactionTable`**: Lazily grows up to `limits.max_transactions` (`32`). Uses `last_index` caching with exact byte comparison (no pointer-identity assumptions). Nested transactions record into `TransactionTable` without double-counting top-level request counts or global latency histograms. The 32nd slot is reserved for `__overflow__`; any overflow increments `cardinality_overflow` and marks `evidence_complete = false`.
- **Root-cause preservation (`ErrorCause`)**: Protocol adapters normalize errors via `transport.classifyError` for stable `ErrorCode` classification while stashing the raw underlying error in `Shard.last_error_cause`, so `ErrorSample.message` preserves the original Zig error name (capped at `8` samples per shard/report).
- **Deterministic configuration hash (`src/evidence.zig`)**: Strongly typed SHA-256 over `"swoop-configuration-v1"`, `random_seed`, `tls_verification`, all stage definitions (`plan.Plan`), and all threshold rules + scopes.

---

## 5. Key Design Decisions & Verification Matrix

### Core Trade-Offs

1. **Zig as the scenario language (no JS/Lua VM)**: Eliminates interpreter memory/CPU overhead and GC pauses on the load generator at the cost of requiring Zig compilation for scenarios.
2. **No hidden retries or redirects**: Prioritizes load-test auditability over general HTTP client convenience.
3. **Standalone `std.http` + `std.crypto.tls` + `zio` transport**: Avoids transitive third-party HTTP dependencies and gives direct access to socket-level byte metering (`SocketMeter`), numeric-IP fast-path dialing, and reusable `head_buf`.
4. **Honest `inconclusive` verdict**: Prefer reporting `inconclusive` when the generator saturates, thresholds are missing, or telemetry overflows rather than publishing misleading pass/fail results.

### Verification Matrix

Run all suites via `zig build test --summary all` and `zig build fmt-check`:

| Suite | Location | Coverage |
| --- | --- | --- |
| Inline unit tests | `src/*.zig` (via `src/swoop.zig`) | `OpenRateSchedule`, `OpenRatePacer` virtual-clock invariants, `HdrHistogram`/`CompactHistogram` bounds & promotion, `Threshold` validation, `runner` CLI & exit codes, `evidence` hash |
| Runtime & scheduling | `tests/runtime_test.zig` | Stateless/stateful/`VuState` dispatch, `TransactionScope`, `closed_vus` & `open_rate`, warmup isolation & worker reuse, cancellation & cleanup |
| Telemetry & reporting | `tests/metrics_test.zig`, `tests/threshold_test.zig` | Shard merging, cardinality overflow, JSON v1 schema & text formatting, scoped thresholds, verdict synthesis |
| Protocol integration | `tests/http_test.zig`, `tests/body_json_test.zig`, `tests/ws_test.zig`, `tests/tcp_test.zig`, `tests/url_target_test.zig` | Real loopback servers (`tests/test_server.zig`), keep-alive reuse, body/JSON bounds & errors, WS framing/control/reconnect, TCP framing & metering, URI parsing |
| Benchmark CLI tests | `bench/client/{config,http,ws,ws_message,tcp}.zig` | Positional target validation, load-model conflict checks, default overrides |
