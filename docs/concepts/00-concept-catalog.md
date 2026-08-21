# 概念总表

本表是对当前 `src/`、`bench/` 与测试中可观察概念的索引。它按含义归类，而不是按文件名罗列；同一概念的定义、行为和例子在链接文章中展开。范围以当前实现为准。

| 类别 | 概念 | 本文档入口 |
| --- | --- | --- |
| 测试目的 | target/SUT、负载、吞吐、到达率、延迟、错误率、饱和、可信结论 | [01](01-load-testing-and-trust.md) |
| 负载控制 | 闭环、开环、VU、迭代、阶段、warmup、measured、think time | [02](02-load-models-stages-and-saturation.md) |
| 开环交付 | 绝对时间表、planned/actual start、queue delay、late start、dropped start、`late_policy`、`max_vus`、generator saturation | [02](02-load-models-stages-and-saturation.md) |
| 场景模型 | Zig 场景、`Options`、`Plan`、`Stage`、VU 本地状态、确定性 PRNG、协程、共享状态 | [03](03-scenarios-vus-and-transactions.md) |
| 业务计量 | 事务、事务名、check、场景错误、取消、错误分类、低基数、`__overflow__` | [03](03-scenarios-vus-and-transactions.md) |
| 延迟统计 | 单调时钟、微秒、HDR histogram、分位数、p50/p95/p99/p99.9、最大值、overflow count | [04](04-metrics-latency-and-thresholds.md) |
| 报告与门槛 | Shard、StageMetrics、Report、错误样本、协议指标、阈值、scope、pass/fail/inconclusive | [04](04-metrics-latency-and-thresholds.md) |
| HTTP | HTTP/1.1、keep-alive、TLS、origin、request target、重定向/重试、响应体、单次消费、`OwnedBody` | [05](05-http-response-body-and-json.md) |
| 数据检查 | status/header/body check、主体上限、JSON `Document`、强类型路径、借用生命周期 | [05](05-http-response-body-and-json.md) |
| WebSocket | session、消息边界、连接 churn、持久连接、ping、close、重连、指数退避、消息大小限制 | [06](06-websocket-and-raw-tcp.md) |
| TCP | raw stream、字节流、framing、reader/writer、读写超时、半关闭、受计量字节、协议错误 | [06](06-websocket-and-raw-tcp.md) |
| 可审计性 | seed、源码 revision、配置哈希、版本元数据、资源快照、target/network evidence | [07](07-evidence-and-limits.md) |
| 资源保护 | 固定上限、错误样本截断、指标基数、响应体、消息和缓冲区限制 | [07](07-evidence-and-limits.md) |
| 源码结构 | facade、runner、runtime、协议适配、聚合、阈值评估、JSON 输出 | [08](08-source-map.md) |

未纳入“已实现概念”的内容：HTTP/2、HTTP/3、QUIC、分布式 agent、云控制面、Prometheus 导出和 TCP TLS。这些可在设计调研中看到，但当前代码没有提供相应运行能力。
