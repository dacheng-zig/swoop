# Benchmark Workloads

`bench/` contains native Zig workloads for HTTP/1.1, WebSocket, and framed TCP,
plus one minimal loopback-only target per protocol. It does not include a test
harness, external-tool comparisons, result normalization, fault injection, or
checked-in baselines.

Build all seven executables with Zig 0.16.0:

```sh
zig build benchmarks -Doptimize=ReleaseFast
```

The build installs three targets:

- `swoop-target-http`: HTTP on `127.0.0.1:19092`;
- `swoop-target-ws`: WebSocket echo on `127.0.0.1:19091`;
- `swoop-target-tcp`: framed-TCP echo on `127.0.0.1:19090`.

It also installs four workloads:

- `swoop-client-http`: HTTP workload with open-rate or closed-VU load;
- `swoop-client-ws`: WebSocket session-churn echo workload;
- `swoop-client-ws-message`: persistent WebSocket message echo workload;
- `swoop-client-tcp`: framed-TCP echo workload.

The targets have no arguments. Each workload documents its accepted arguments:

```sh
./zig-out/bin/swoop-client-http --help
./zig-out/bin/swoop-client-ws --help
./zig-out/bin/swoop-client-ws-message --help
./zig-out/bin/swoop-client-tcp --help
```

客户端默认输出 text；追加 `--format json` 可获得固定 schema 的机器可读结果。

Pass the target as the final positional argument. Targets use protocol URLs:
`http(s)://host[:port][/path]`, `ws(s)://host[:port][/path]`, or
`tcp://host:port`. The HTTP, WebSocket session-churn, and TCP clients support
either `--rate` (open-rate) or `--vus` (closed-VU). When neither is specified,
these three clients default to 10 VUs. Their measured stage defaults to 10
seconds (`--duration-ms 10000`), with a one-second warmup. The persistent
WebSocket message client supports only `--vus` because each VU owns one
long-lived session for the duration of a stage; it retains its three-second
measured-stage default.

Start the matching target before its workload. For example, run the HTTP target
and an open-rate workload:

```sh
./zig-out/bin/swoop-target-http
./zig-out/bin/swoop-client-http --rate 1000 --max-vus 64 \
  --duration-ms 10000 --warmup-ms 2000 http://127.0.0.1:19092/
```

The WebSocket and TCP workloads default to their matching loopback targets:

```sh
./zig-out/bin/swoop-target-ws
./zig-out/bin/swoop-client-ws --rate 100 ws://127.0.0.1:19091/

./zig-out/bin/swoop-client-ws-message --vus 200 \
  --duration-ms 10000 --warmup-ms 1000 ws://127.0.0.1:19091/

./zig-out/bin/swoop-target-tcp
./zig-out/bin/swoop-client-tcp --rate 100 tcp://127.0.0.1:19090
```

Each session-churn WS/TCP iteration measures one complete connection and one
32-byte binary echo round trip. `swoop-client-ws-message` instead establishes
one WebSocket per VU per stage and repeatedly measures only the lockstep
32-byte binary echo round trip on that connection. Warmup and measured stages
use separate sessions. The measured-stage p99 limit is fixed at one second.

The WS/TCP clients can target a real service. For example:

```sh
./zig-out/bin/swoop-client-ws --rate 100 wss://ws.example.test/echo

./zig-out/bin/swoop-client-tcp --rate 100 tcp://tcp.example.test:443
```

The bundled targets bind only `127.0.0.1`. Run load tests only against systems
you own or are authorized to test.
