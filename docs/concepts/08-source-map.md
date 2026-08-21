# 从运行入口到报告的源码地图

这是一条推荐的源码阅读路线。先沿控制流理解数据如何产生，再按协议深入，不要一开始就陷入底层网络细节。

```text
场景类型
  -> swoop.run / runScenarioMain
  -> runtime.validateOptions + http.Environment
  -> closed_vus 或 open_rate 调度
  -> Vu + Scenario.run
  -> transaction + HTTP/WS/TCP 操作
  -> 每 VU Shard
  -> StageMetrics / Report
  -> threshold + Conclusion + JSON
```

## 入口与配置

- [src/swoop.zig](../../src/swoop.zig)：面向场景的公开 facade；从这里认识导出的 `Options`、`Vu`、协议模块和运行函数。
- [src/runner.zig](../../src/runner.zig)：命令行主入口、JSON 写出与退出码。阈值失败会在报告写出后以状态码 `2` 退出。
- [src/runtime.zig](../../src/runtime.zig)：`Options`/`Plan`/`Stage`、配置验证、VU 生命周期、开闭环调度、warmup 合并规则和 `RunResult`。

## 计量主线

- [src/vu.zig](../../src/vu.zig)：`transaction` 的开始/结束计时、错误分类，以及 VU 本地依赖。
- [src/metrics.zig](../../src/metrics.zig)：直方图、分片合并、阶段和报告结构、JSON 序列化、结论。
- [src/threshold.zig](../../src/threshold.zig)：阈值类型、scope、空观测的 inconclusive 语义和比较规则。

建议先读 `Vu.transaction`，再读 `Shard.recordTransaction*` 和 `Report.evaluateThresholds`。这三个位置说明了一个场景错误如何最终影响报告。

## 协议与资源边界

- [src/http.zig](../../src/http.zig)：Talon HTTP client 的适配、响应体所有权和错误规范化。
- [src/check.zig](../../src/check.zig)、[src/json.zig](../../src/json.zig)：业务断言与有界 JSON 文档。
- [src/ws.zig](../../src/ws.zig)、[src/tcp.zig](../../src/tcp.zig)：会话/流生命周期和协议指标。
- [src/http.zig](../../src/http.zig)、[src/ws.zig](../../src/ws.zig)：各协议的公开 Target 类型和协议行为。
- [src/url_target.zig](../../src/url_target.zig)：共享 URL authority 和 request-target 解析。
- [src/limits.zig](../../src/limits.zig)：固定资源上限。
- [src/evidence.zig](../../src/evidence.zig)、[src/resource.zig](../../src/resource.zig)：可复现元数据和进程资源证据。

## 用测试验证理解

测试将抽象概念变成可执行事实：`tests/runtime_test.zig` 覆盖调度、warmup 和取消；`tests/metrics_test.zig` 覆盖聚合、报告和阈值；`tests/http_test.zig`、`tests/body_json_test.zig`、`tests/ws_test.zig`、`tests/tcp_test.zig` 覆盖协议生命周期和错误映射。`bench/client/` 是完整的可运行场景示例，适合在读完基础模块后回看。

阅读时要区分两类材料：源码和测试描述当前承诺；[docs/swoop-load-testing.md](../swoop-load-testing.md) 还保留设计调研及未来路线，其中出现的 HTTP/2、HTTP/3、分布式 agent 或 Prometheus 不应误认为已实现。
