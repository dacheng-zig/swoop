# 指标、延迟与阈值

指标的用途是回答“发生了什么”，阈值的用途是把预先约定的通过条件变成机器可判定的结果。它们在 [src/histogram.zig](../../src/histogram.zig)、[src/telemetry.zig](../../src/telemetry.zig)、[src/report.zig](../../src/report.zig)、[src/format.zig](../../src/format.zig) 与 [src/threshold.zig](../../src/threshold.zig) 中实现。

## 延迟与分位数

事务延迟从 `vu.transaction` 的开始到函数成功或失败返回，以微秒记录。报告可给出 p50、p90、p95、p99、p99.9 和最大值。p99 的意思是约 99% 已记录样本不超过该值，并不等于“每 100 个请求中恰有一个失败”。

`HdrHistogram` 是固定存储的高动态范围直方图：微小值保留更细的桶，值越大桶越宽；超过 60 秒的样本仍会计数，但落入最高可跟踪桶并增加 `overflow_count`。因此分位数是有界精度估计，最大值保留原始观测值。平均值没有被作为通过条件，因为它很容易掩盖尾延迟。

## 指标层级

每个 VU 写入自己的 `Shard`，阶段结束后合并，避免每次请求争用共享锁。报告有三层：

- 总体 `Report`：仅合并 `.measured` 阶段，适合最终结论。
- `StageMetrics`：保留 warmup 和 measured 的完整阶段事实、负载交付和协议指标。
- `TransactionMetrics`：按静态事务名拆分的启动、成功、失败、取消与延迟。

请求/事务计数与迭代计数不同。事务只在显式 `transaction` 中增加；迭代由运行时调度；HTTP/TCP/WS 的字节和连接则由协议适配层计量。

错误样本有固定数量和字符串长度上限，记录分类、事务名和来源错误名。样本用于诊断，不能当作完整错误日志。

## 协议指标

WebSocket 记录连接开闭、活动/峰值连接、收发消息与 payload 字节、ping 和重连结果。TCP 记录连接开闭、活动/峰值连接以及实际读写字节。`ProtocolState` 负责把并发活动数和阶段峰值汇入报告。

HTTP/WS/TCP 的底层 socket 均经过 [src/transport.zig](../../src/transport.zig) 的 `SocketMeter` 计量，报告直接累加真实收发线速字节并在文本报告中输出 `Transfer/sec`。

## 阈值

当前 `Threshold` 支持三类：

- `latency_p99_us.less_than`：p99 必须小于微秒上限。
- `error_rate.less_than`：错误率必须小于比例上限。
- `actual_start_ratio.at_least`：开环实际启动/计划启动的比例必须达到下限。

阈值可通过 `Scope` 限定到一个阶段、一个事务，或两者。阶段名为空时运行时生成 `stage-1`、`stage-2` 等名称。配置会在开跑前校验：例如 `actual_start_ratio` 只能针对开环阶段。无观测值不会被当作 0 或通过，阈值会失败；缺少延迟观测还会使最终结论成为 `inconclusive`，因为延迟证据不完整。其他前提完整时，阈值失败才使最终结论为 `fail`。

推荐把业务 SLO 写成阈值，例如 `p99 < 200 ms` 加 `error_rate < 1%`，并为开环测试增加实际启动比例。阈值通过不证明 target 健康，仍须检查 generator/target/network 饱和证据。
