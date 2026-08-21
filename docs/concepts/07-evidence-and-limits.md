# 证据与资源限制

压测工具既能产生高负载，也可能对自身、目标和网络造成误导。`swoop` 将可复现性和资源上限设计为运行契约的一部分。

## 可复现证据

[src/evidence.zig](../../src/evidence.zig) 的 `evidence.Input` 可以提供场景名、源码修订、随机 seed、target/network 饱和状态。最终元数据还包含 swoop、talon、zio、Zig 版本、OS、架构和配置哈希。

配置哈希覆盖随机 seed、所有阶段的负载/时长/策略/测量属性，以及阈值和其 scope。它用于识别“这些结果到底是不是同一份配置”，不是对场景源码内容的加密证明；场景代码变更应通过 `source_revision` 或版本控制记录。

资源快照记录进程 CPU 时间、峰值 RSS 和可用时的文件描述符数据。它有平台差异，字段可能为空，不能把空值解释为零消耗。

## 上限和基数控制

[src/limits.zig](../../src/limits.zig) 给出固定限制：阶段、阈值、事务名数量/长度、错误样本、响应体/JSON、WebSocket 消息与重连次数、TCP 缓冲区以及最长运行时间。它们的目的不是限制正常测试表达力，而是避免异常 target 或意外高基数场景把压测机内存耗尽。

当超出主体、消息或缓冲区上限时，使用 `resource_limit` 分类。事务名称溢出被计到 `__overflow__`，报告同时保留 `transaction_cardinality_overflow`，所以汇总前应检查是否出现它。

## 如何形成可审计记录

保留 JSON 报告、场景源码 revision、二进制/依赖版本、配置哈希、随机 seed、命令行参数，以及同期的 target 和网络监控。仅保存一行“p99=...”无法重现也无法解释差异。
