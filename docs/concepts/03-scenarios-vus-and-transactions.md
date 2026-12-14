# 场景、VU 与事务

在 `swoop` 中，场景是普通 Zig 类型或有状态场景实例（值/指针），不是由解释器加载的脚本。使用 `swoop.run` / `swoop.runMain` 时需声明 `pub const options: swoop.Options`；使用 `swoop.runWithOptions` / `swoop.runMainWithOptions` 时无需声明 `options`。每个场景必须实现 `pub fn run(vu: *swoop.Vu) !void` 或方法 `pub fn run(self: *const Self, vu: *swoop.Vu) !void`（若声明了可选的 `pub const VuState`，则增加 `*VuState` 参数），缺少会在编译期被 [src/engine.zig](../../src/engine.zig) 拒绝。

```zig
const Scenario = struct {
    pub const options: swoop.Options = .{ .plan = .{ .stages = &.{ /* ... */ } } };

    pub fn run(vu: *swoop.Vu) !void {
        try vu.transaction("checkout", checkout, .{});
    }
};
```

## VU：一次迭代的本地上下文

虚拟用户（VU）是执行场景的逻辑用户，不等同于操作系统线程。当前运行时借助 zio 协程并发运行它们。`Vu` 的定义在 [src/vu.zig](../../src/vu.zig)，其中包含：稳定 ID 和迭代计数、确定性伪随机数生成器、一个 VU 独有的 HTTP client、当前指标分片，以及统一入口 `vu.http`、`vu.connectWs`、`vu.connectTcp`、`vu.begin` 与 `vu.transaction`。

同一闭环 VU 可跨相邻阶段保留协议状态；开环 VU 则从有限池中被一轮轮借用。不要在 VU 之间悄悄共享可变状态；共享状态需要由场景显式同步，否则压测结果会混入场景自身的竞争。

`vu.random()` 的 seed 从运行的 `evidence.random_seed`、阶段索引和 VU 索引派生。它让随机场景可以在相同配置下更容易复现，而非保证网络时序完全一致。

## 迭代与事务不是同一层次

一次**迭代**就是一次 `Scenario.run(vu)` 调用。它是负载调度的单位。一次**事务**是场景中用 `vu.transaction("静态名称", function, args)` 包住的、希望单独计时和统计的操作；一次迭代可以有零个、一个或多个事务。

事务函数必须返回错误联合（如 `!void`）。`transaction` 使用单调时钟记录微秒延迟：返回成功记一次成功；返回错误记失败或取消，并映射为 DNS、connect、TLS、timeout、remote_closed、protocol、check、resource_limit、scenario 等分类。未包在事务里的场景错误仍会使迭代失败，但缺少该操作的延迟和分组指标。

名称是 comptime 参数，应保持短小、稳定、低基数，例如 `"login"`、`"order.create"`。不要包含用户 ID、URL 参数或随机订单号。每个指标分片的事务槽有上限，额外名称会汇入 `__overflow__`，避免无限标签消耗内存。

## 检查（check）与业务失败

`response.expectStatus`、`response.expectHeader`、`body.expectEqual`、`body.expectContains` 直接定义于 [src/http.zig](../../src/http.zig) 的 `Response` 与 `OwnedBody` 上。检查失败返回 Zig error；若它发生在事务内，就成为 `check` 类错误和事务失败。HTTP 200 并不自动等于业务成功，反过来也不要把业务断言放在事务外而失去可观测性。

## 最小设计原则

- 用一个事务围住想要比较的用户可感知操作，例如“登录”或“一次 WebSocket round trip”。
- 连接建立是否计入该事务应由测试问题决定；需要分离时用两个事务。
- 在事务内释放响应、会话和流，确保取消时也能回收资源。
- 场景代码是本机原生代码，只能运行来自受信任来源的场景；它不是 sandbox。
