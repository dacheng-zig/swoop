# Swoop 概念学习路径

本目录面向刚接触压测和 `swoop` 源码的读者。它不是 API 参考手册；每篇先解释术语为什么存在，再说明 `swoop` 如何实现、该到哪里读代码，以及哪些能力**尚未提供**。

建议按下列顺序阅读：

1. [00-概念总表](00-concept-catalog.md)：先查看全部概念及其归属。
2. [01-压测的目标与可信性](01-load-testing-and-trust.md)：先建立“什么结果可以相信”的标准。
3. [02-负载模型、阶段与饱和](02-load-models-stages-and-saturation.md)：理解闭环、开环和 warmup。
4. [03-场景、VU 与事务](03-scenarios-vus-and-transactions.md)：学习怎样把业务流程变成可计量的 Zig 代码。
5. [04-指标、延迟与阈值](04-metrics-latency-and-thresholds.md)：学习如何阅读结果而非只看 RPS。
6. [05-HTTP、响应体与 JSON](05-http-response-body-and-json.md)：理解 HTTP 场景的生命周期和检查。
7. [06-WebSocket 与 raw TCP](06-websocket-and-raw-tcp.md)：理解长连接与字节流的不同计量方式。
8. [07-证据与资源限制](07-evidence-and-limits.md)：理解可复现性和资源保护。
9. [08-从运行入口到报告的源码地图](08-source-map.md)：沿一次运行把模块串起来。

## 阅读约定

- “已实现”只描述当前仓库中的行为；具体入口均给出源码路径。
- “压测领域”是跨工具通用概念；“swoop 约定”是本项目为得到可靠结果作出的具体选择。
- 一个场景迭代不等同于一个 HTTP 请求：它可以含多个请求、检查、连接和业务步骤。`swoop` 以 `vu.transaction` 标记需要独立观察的操作。

完成本系列后，可以继续阅读：

- 根目录快速开始：[README.zh_CN.md](../../README.zh_CN.md)（[English](../../README.md)）
- 场景开发与运维指南（English）：[docs/guide.md](../guide.md)
- 架构与内部实现（English）：[docs/architecture.md](../architecture.md)
- 文档总览：[docs/README.md](../README.md)

也可以运行 `zig build test` 将概念与测试联系起来。
