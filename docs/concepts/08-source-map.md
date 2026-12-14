# 从运行入口到报告的源码地图

这是一条推荐的源码阅读路线。先沿控制流理解数据如何产生，再按协议深入，不要一开始就陷入底层网络细节。

```text
场景类型 / 实例
  -> swoop.run / runWithOptions / runMain
  -> engine.validateOptions + transport.Context
  -> closed_vus 或 open_rate 调度（持久化 Worker 池）
  -> Vu + Scenario.run
  -> transaction / begin + HTTP/WS/TCP 操作（transport.SocketMeter）
  -> 每 VU Shard
  -> StageMetrics / Report
  -> threshold + Conclusion + format (text / JSON)
```

## 入口与配置

- [src/swoop.zig](../../src/swoop.zig)：面向场景的公开 facade；从这里认识导出的 `Options`、`Vu`、协议模块和运行函数。
- [src/runner.zig](../../src/runner.zig)：命令行主入口（`--format text|json`、`--executors N|auto`）、报告写出与退出码。阈值失败会在报告写出后以状态码 `2` 退出。
- [src/engine.zig](../../src/engine.zig)：`Options`/`Plan`/`Stage`、配置验证、无状态/有状态场景与 `VuState` 绑定、VU 生命周期、`OpenRatePacer` 确定性调度与 warmup 复用规则。

## 计量主线

- [src/vu.zig](../../src/vu.zig)：`transaction` / `TransactionScope` 的计时、统一协议入口、错误分类，以及 VU 本地依赖。
- [src/histogram.zig](../../src/histogram.zig)：无除法位移分桶的 `HdrHistogram` 与二分稀疏/稠密 `CompactHistogram`。
- [src/telemetry.zig](../../src/telemetry.zig)：每 VU `Shard`、共享 `TransactionTable`、协议指标与错误样本。
- [src/report.zig](../../src/report.zig) 与 [src/format.zig](../../src/format.zig)：阶段/总报告聚合、结论判定、纯文本与 JSON v1 完整证据渲染。
- [src/threshold.zig](../../src/threshold.zig)：阈值类型、scope、空观测的 inconclusive 语义和比较规则。

建议先读 `Vu.transaction`，再读 `Shard.recordTransaction*` 和 `Report.evaluateThresholds`。这三个位置说明了一个场景错误如何最终影响报告。

## 协议与资源边界

- [src/transport.zig](../../src/transport.zig)：基于 `zio.net` 与 `std.crypto.tls.Client` 的统一出站传输层、懒加载系统 CA 与 socket 级 `SocketMeter` 线速计量。
- [src/http.zig](../../src/http.zig)：基于 `std.http` 的原生 HTTP/1.1 & HTTPS 客户端、每 VU 无锁 LIFO keep-alive 池、`Response` 断言、有界 `OwnedBody`、强类型 `readJson(T)` 与动态 `JsonDocument`。
- [src/ws.zig](../../src/ws.zig)：原生 RFC 6455 WebSocket `Session`（零分配发送掩码、懒分配有界接收缓冲、自动 pong、重连策略）。
- [src/tcp.zig](../../src/tcp.zig)：受计量的 raw TCP `Stream` 与内置零拷贝 `framing`（`Delimited`、`LengthPrefixed`）。
- [src/target.zig](../../src/target.zig)：统一零分配 HTTP/WS/TCP URI 解析。
- [src/limits.zig](../../src/limits.zig)：固定资源上限。
- [src/evidence.zig](../../src/evidence.zig)、[src/resource.zig](../../src/resource.zig)：可复现元数据和进程资源证据。

## 用测试验证理解

测试将抽象概念变成可执行事实：`tests/runtime_test.zig` 覆盖调度、warmup 和取消；`tests/metrics_test.zig` 覆盖聚合、报告和阈值；`tests/http_test.zig`、`tests/body_json_test.zig`、`tests/ws_test.zig`、`tests/tcp_test.zig` 覆盖协议生命周期和错误映射。`bench/client/` 是完整的可运行场景示例，适合在读完基础模块后回看。

阅读时以源码、测试、[docs/guide.md](../guide.md) 与 [docs/architecture.md](../architecture.md) 为当前实现契约；HTTP/2、HTTP/3、分布式 agent 与 Prometheus 目前均不在实现范围内。
