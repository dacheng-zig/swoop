# Benchmark Workloads

`bench/` contains native Zig workloads for HTTP/1.1, WebSocket, and framed TCP,
plus one minimal loopback-only server per protocol. It does not include a test
harness, external-tool comparisons, result normalization, fault injection, or
checked-in baselines.

Build all seven executables with Zig 0.17.0+:

```sh
zig build benchmarks -Doptimize=ReleaseFast
```

The build installs three servers:

- `http-server`: HTTP on `127.0.0.1:19092`;
- `ws-server`: WebSocket echo on `127.0.0.1:19091`;
- `tcp-server`: framed-TCP echo on `127.0.0.1:19090`.

It also installs four workloads:

- `swoop-http`: HTTP workload with open-rate or closed-VU load;
- `swoop-ws`: WebSocket session-churn echo workload;
- `swoop-ws-message`: persistent WebSocket message echo workload;
- `swoop-tcp`: framed-TCP echo workload.

The servers have no arguments. Each workload documents its accepted arguments:

```sh
./zig-out/bin/swoop-http --help
./zig-out/bin/swoop-ws --help
./zig-out/bin/swoop-ws-message --help
./zig-out/bin/swoop-tcp --help
```

Clients emit `wrk`-style text by default; append `--format json` for fixed-schema (`schema_version: 1`) machine-readable JSON output. See [docs/guide.md](../docs/guide.md) for the full report contract and [README.md](../README.md) for project overview.

Pass the target as the final positional argument. Targets use protocol URLs:
`http(s)://host[:port][/path]`, `ws(s)://host[:port][/path]`, or
`tcp://host:port`. The HTTP, WebSocket session-churn, and TCP clients support
either `--rate` (open-rate) or `--vus` (closed-VU). When neither is specified,
these three clients default to 10 VUs. Their measured stage defaults to 10
seconds (`--duration-ms 10000`), with a one-second warmup. The persistent
WebSocket message client supports only `--vus` because each VU owns one
long-lived session for the duration of a stage; it retains its three-second
measured-stage default.

Start the matching server before its workload. For example, run the HTTP server
and an open-rate workload:

```sh
./zig-out/bin/http-server
./zig-out/bin/swoop-http --rate 1000 --max-vus 64 \
  --duration-ms 10000 --warmup-ms 2000 http://127.0.0.1:19092/
```

The WebSocket and TCP workloads default to their matching loopback servers:

```sh
./zig-out/bin/ws-server
./zig-out/bin/swoop-ws --rate 100 ws://127.0.0.1:19091/

./zig-out/bin/swoop-ws-message --vus 200 \
  --duration-ms 10000 --warmup-ms 1000 ws://127.0.0.1:19091/

./zig-out/bin/tcp-server
./zig-out/bin/swoop-tcp --rate 100 tcp://127.0.0.1:19090
```

Each session-churn WS/TCP iteration measures one complete connection and one
32-byte binary echo round trip. `swoop-ws-message` instead establishes
one WebSocket per VU per stage and repeatedly measures only the lockstep
32-byte binary echo round trip on that connection. Warmup and measured stages
use separate sessions. The measured-stage p99 limit is fixed at one second.

The WS/TCP clients can target a real service. For example:

```sh
./zig-out/bin/swoop-ws --rate 100 wss://ws.example.test/echo

./zig-out/bin/swoop-tcp --rate 100 tcp://tcp.example.test:443
```

The bundled servers bind only `127.0.0.1`. Run load tests only against systems
you own or are authorized to test.
