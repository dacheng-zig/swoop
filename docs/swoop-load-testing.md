# swoop：Zig 原生高性能压测工具设计与调研报告

> 状态：M2 的 HTTP/1.1、WebSocket、raw TCP 与可信报告已实现；
> M3 的 HTTP/2/3 与多机规模能力尚未实现
> 名称：**swoop**，猛禽俯冲突袭；与 `talon`（爪）、`wing`（翼）、
> `mantle`、`raptor` 延续同一命名语义。
> 定位：构建在 Zig、[talon](https://github.com/dacheng-zig/talon) 与 zio 上的
> 原生压测程序。**Zig 就是场景脚本和扩展语言**，不嵌入 JavaScript、Lua、
> JVM、Python 或其他解释器。

## 1. 结论

`swoop` 可以成为 HTTP、WebSocket 与自定义 TCP 协议场景的高性能压测器。
Zig 的显式内存管理、comptime 泛型、静态分发和单二进制交付，加上 zio 的
有栈协程和跨平台异步 I/O，使“一虚拟用户一协程”的线性编程模型
具备低调度与低内存开销的条件。

这不是对“高 RPS”这一项的狭义追求。专业工具必须准确地产生设定负载、
完整记录排队和失败、验证响应语义，并在目标或压测端饱和时如实说明。
是否优于既有工具，必须在相同硬件、目标、协议与负载模型下，以吞吐、
尾延迟、RSS、CPU、FD 和网络带宽实测证明。

首期边界是 HTTP/1.1、WebSocket、raw TCP、本地单机运行与 Zig 场景。
HTTP/2/3、分布式 agent 和云控制面是后续阶段，不应先承诺为现有能力。

## 2. 工具调研

| 工具                                                                                | 工具设计与专长                                                                                                                                          | 局限                                                   |
|-------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------|--------------------------------------------------------|
| [wrk](https://github.com/wg/wrk)                                                    | C、多线程事件循环和 LuaJIT；专注 HTTP 微基准，单机吞吐很高                                                                                              | 只覆盖 HTTP；场景、关联、校验、分布式能力弱            |
| [Vegeta](https://github.com/tsenart/vegeta)                                         | target 流与固定到达率；适合容量、SLO 和可重复的 HTTP 测试                                                                                               | 基本限于 HTTP；复杂会话、WebSocket、raw TCP 不适合     |
| [h2load](https://nghttp2.org/documentation/h2load-howto.html)                       | 面向 HTTP/1.1、HTTP/2、HTTP/3 和多路复用的协议基准                                                                                                      | 不是业务场景引擎；工作流表达有限                       |
| [k6](https://grafana.com/docs/k6/latest/using-k6/protocols/)                        | JavaScript 场景、HTTP/WebSocket/gRPC、指标和云生态；清晰区分[开环/闭环](https://grafana.com/docs/k6/latest/using-k6/scenarios/concepts/open-vs-closed/) | 内置协议不含 raw TCP；脚本 VM 与动态对象增加压测端开销 |
| [Gatling](https://docs.gatling.io/reference/script/protocols/websocket/)            | JVM 异步引擎与成熟 DSL；会话变量、关联、报表和 HTTP/WebSocket 场景强                                                                                    | JVM 堆与启动成本较高；没有通用 raw TCP 压测面          |
| [JMeter](https://jmeter.apache.org/usermanual/component_reference.html#TCP_Sampler) | GUI 和插件生态广，包含 TCP Sampler；适合集成验证和协议探索                                                                                              | 线程/GUI 模型不适合极高单机并发，通常依赖分布式扩容    |
| [Artillery](https://www.artillery.io/docs/reference/engines/websocket)              | YAML/JS 场景、HTTP/WebSocket/Socket.IO、阶段化负载                                                                                                      | Node 与脚本层有额外资源成本；无通用 raw TCP driver     |
| [iperf3](https://iperf.fr/iperf-doc.php) / tcpkali                                  | 前者准确测 TCP/UDP 带宽、抖动、丢包；后者偏 TCP 连接和收发压力                                                                                          | 不理解应用协议，不能做关联、语义校验或端到端事务延迟   |

### 2.1 可吸收的设计

- 从 Vegeta、wrk2、k6 吸收 **负载模型优先于并发数**：固定速率必须按绝对
  时间表调度，而不是“完成一次后再发一次”。
- 从 k6、Gatling 吸收 VU、阶段、事务、检查、阈值和结构化指标；不复制其
  脚本运行时。
- 从 h2load 吸收协议级正确性和 HTTP/2/3 专项基准的价值；不能用 HTTP/1.1
  数字冒充多路复用能力。
- 从 JMeter/Artillery 吸收易表达的业务流程，但不把 GUI、YAML 解析或动态
  VM 放到发压热路径。
- 从 iperf3/tcpkali 吸收 raw transport 指标，但把协议语义、帧拆分和断言
  作为 `swoop` 的差异化能力。

## 3. 专业压测的必要能力

### 3.1 负载与时间

- 闭环 VU：固定在线用户数；一次迭代完成后才开始下一次。适合真实会话和
  响应时间随负载变化的观察。
- 开环到达率：以 `t0 + n / rate` 计算计划开始时间，独立于前一请求是否
  完成。必须记录迟到、丢弃、实际开始时间和可达到速率，避免协调遗漏。
- 支持 warm-up、阶梯、突刺、固定时长、soak、最大并发、最大连接与明确的
  catch-up/drop 策略。
- 所有延迟取自单调时钟；分别记录排队、DNS、TCP connect、TLS、写、TTFB、
  响应体、事务总时长。

### 3.2 协议能力

- HTTP：HTTP/1.1 keep-alive、TLS、请求体、响应校验、连接池、超时、可选
  重定向/重试；以后以独立 transport 实现 HTTP/2 多路复用和 HTTP/3。
- WebSocket：握手、子协议、长连接在线数、消息发送率、接收率、消息延迟、
  ping/pong、close code、重连与背压。
- TCP：受计量的连接、可配置 framing、定长/分隔符/长度字段/自定义解码、
  请求-响应与双工流、半关闭、写入和读取超时。
- 所有协议都要有统一错误分类：DNS、connect、TLS、timeout、协议、校验、
  远端关闭、资源上限和脚本错误不能混在一个“失败数”中。

### 3.3 指标、报告与可复现性

- 每 worker 分片计数与 HDR Histogram；只在周期刷新或结束时合并，禁止每请求
  写共享锁或日志。
- 输出请求数、成功/失败、发送/接收字节、活动连接、RPS、计划/实际速率、
  p50/p90/p95/p99/p99.9、最大值和错误样本。
- 标签必须有上限和注册表；不允许把用户 ID、URL 参数或错误正文直接作为
  label，防止高基数耗尽内存。
- 支持 JSON 与 Prometheus 文本导出；测试结果携带 `swoop`、Zig、talon、zio
  版本、平台、CPU、配置哈希和随机 seed。
- 断言为 test-level threshold，例如 `p99 < 200ms`、错误率 `< 0.1%`、实际
  到达率 `>= 99%`；不把报告的平均值当作通过标准。

M1 使用强类型、固定上限的 Scenario 配置表达这三类 threshold；逐条
observed/limit/pass 进入 JSON。空观测不会以零值通过，任一失败在完整报告
flush 后使 CLI 返回状态码 2。

### 3.4 自我保护与可信结论

- 对 worker、VU、连接、FD、队列、响应体捕获和标签数设置硬上限；抵达上限时
  报告 generator saturation，而非悄悄失压。
- CLI 目标以显式位置 URI 传入；库层场景可声明目标策略。为高连接数、写操作、
  无限时长提供显著确认。
- 在报告中区分 target saturation、network saturation、generator saturation
  与脚本失败。压测端已满时不能得出“服务端已满”的结论。

## 4. talon + zio 现状与适配度

### 已具备的地基

- `talon.http.client` 是长生命周期 HTTP/1.1 客户端，已有 keep-alive、重定向、
  幂等重试、阶段/总超时和解压，见
  [`src/http/client/client.zig`](https://github.com/dacheng-zig/talon/blob/main/src/http/client/client.zig)。
- 每 origin 连接池已有 idle/lifetime 驱逐、连接上限、池等待和原子统计，见
  [`src/http/client/pool.zig`](https://github.com/dacheng-zig/talon/blob/main/src/http/client/pool.zig)。
- WebSocket 客户端支持 RFC 6455 握手、掩码消息、分片重组、ping/pong 与 close；
  连接由调用方决定是否重连，见
  [`src/http/client/client.zig`](https://github.com/dacheng-zig/talon/blob/main/src/http/client/client.zig)。
- `talon.core` 已有 TCP/内存传输、连接限额、buffer pool、framing 工具与线性
  协议协程，见
  [`docs/user-guide.md`](https://github.com/dacheng-zig/talon/blob/main/docs/user-guide.md)。
- zio 在运行时调度有栈协程、任务组、取消与异步网络 I/O，支持
  io_uring/epoll/kqueue/IOCP/poll；适合在少量 executor 线程上运行大量 VU。

### M2 后当前缺口

- HTTP 目前为 HTTP/1.1；HTTP/2/3 和 QUIC 未落地。
- WebSocket 与 raw TCP 只能由编译期 Zig 场景使用；CLI scenario loader、raw
  TCP TLS 不属于 M2。
- Prometheus 输出、分布式 agent 和协议性能排名尚未实现，属于后续阶段。
- `MemoryListener` 的关闭契约已统一为 zio Channel 的 `error.Closed`，talon 的
  完整测试基线恢复全绿；见
  [`tests/listener_test.zig`](https://github.com/dacheng-zig/talon/blob/main/tests/listener_test.zig)。

## 5. swoop 的架构

```
Zig 场景模块（用户代码，编译期装配）
        │
        ▼
Scenario(S) ── RateController ── VU 协程 ── HTTP / WS / TCP driver
        │                               │              │
        │                               ▼              ▼
        │                         Transaction      talon / zio I/O
        ▼
Worker-local metrics ── 周期快照 ── Aggregator ── terminal / JSON / Prometheus
```

### 5.1 层与责任

| 层              | 责任                                           | 热路径原则                                        |
|-----------------|------------------------------------------------|---------------------------------------------------|
| `swoop.runtime` | 阶段、开/闭环调度、VU 生命周期、取消、资源限额 | 每 VU 一个 zio 协程；计划时间绝对化               |
| `swoop.metrics` | 计数器、直方图、错误样本、阈值                 | worker 本地写入，结束或刷新时合并                 |
| `swoop.http`    | 对 talon HTTP client 的压测适配                | 每 VU 一个 client/连接池，根证书按 run 共享       |
| `swoop.ws`      | WS 会话、消息事务、重连策略                    | 不把长连接放回 HTTP pool                          |
| `swoop.tcp`     | 受计量的 raw stream、framing、I/O deadline     | 公开 reader/writer，但连接生命周期受 runtime 管理 |
| `swoop.script`  | Zig 场景入口、编译期契约和辅助 API             | 泛型/静态分发；没有 runtime plugin registry       |

每个 VU 拥有独立 client/连接池；指标按 VU 分片。只有根证书等只读运行环境、
阶段切换、取消和快照进入跨 VU 共享。可在性能测量后选择 zio pinned
executor，减少工作窃取和跨 executor 同步；默认保持 runtime 的正常调度以换取
负载均衡。

M1 的实际 HTTP 环境由一次 run 拥有。调用方把 zio runtime 的 `std.Io` 显式
传给 `swoop.run` 或 `swoop.runWithOptions`；环境在负载计时开始前只扫描一次
系统根证书。每个 VU 从同一环境创建独立的 Talon `TlsClient` 和连接池，根证书
存储只读共享。该连接器对 `http` 使用明文、对 `https` 使用主机名和证书链验证，
二者不经过运行时 union 分派。所有 VU 客户端先销毁，环境再释放根证书。重定向
在两种 scheme 下都保持禁用，确保一个场景请求不会隐式产生后续请求。

HTTP adapter 把 TLS 握手、证书、签名和弱密钥错误规范化为 `HttpTlsFailed`；事务
报告使用独立的 `tls` code，不与 DNS、connect、timeout、protocol 或
resource-limit 混合。握手后若上游只暴露通用 `ReadFailed`，则保守归入
`protocol`，不猜测 TLS 原因。

### 5.2 负载控制器

`closed_vus` 和 `open_rate` 是两个明确类型，不能用一个含义模糊的
`concurrency` 字段混合。

```zig
pub const Plan = struct {
    warmup: zio.Duration = .fromSeconds(10),
    stages: []const Stage,
};

pub const Stage = union(enum) {
    closed_vus: struct { vus: u32, duration: zio.Duration },
    open_rate: struct {
        // M1 accepts whole starts/s so absolute deadlines use exact integer math.
        starts_per_second: u64,
        duration: zio.Duration,
        max_vus: u32,
        late_policy: enum { drop, start_late },
    },
};
```

开环调度器按 deadline 触发新迭代。若可用 VU 已达 `max_vus`，必须计入
`dropped_starts`，绝不能把未执行的工作当作成功完成。闭环 VU 的 think time
由场景在 `vu.sleep()` 中显式表达。

## 6. Zig 就是脚本和扩展语言

### 6.1 决策

场景不是 YAML、JSON、JavaScript 或 Lua 文件的解释结果；它是普通 Zig 源码
模块。用户写的规则与自定义协议与 `swoop` 一起编译为针对目标平台的
原生二进制。

这带来以下性质：

- 规则调用、协议 driver、断言和 framing 均可静态分发；没有每请求解释、JSON
  编解码、字符串查表或跨语言调用。
- 场景可定义类型、泛型、错误集合、测试和 comptime 校验；复杂二进制协议
  不需要被降级为字符串 DSL。
- 资源所有权、缓冲区生命周期和错误传播由 Zig 编译器与 API 契约表达。
- 代价是“加载脚本”意味着编译。`swoop run scenario.zig` 负责在缓存目录构建；
  生产压测应通过项目的 `build.zig` 预编译，避免测试开始时引入编译不确定性。
- 场景代码是原生代码，**必须视为受信任代码**。`swoop` 不承诺用进程内
  sandbox 隔离它；不可信场景应在隔离容器/VM 中构建和运行。

### 6.2 场景契约

第一版只有一个必须方法 `run`。它使热路径小且清晰；初始化、清理、共享只读
数据通过可选方法增加，不用动态 hook 表。

```zig
const swoop = @import("swoop");

pub const Scenario = struct {
    pub const options: swoop.Options = .{
        .plan = .{ .stages = &.{
            .{ .open_rate = .{
                .starts_per_second = 2_000,
                .duration = .fromMinutes(2),
                .max_vus = 4_000,
                .late_policy = .drop,
            } },
        } },
    };

    pub fn run(vu: *swoop.Vu) !void {
        var response = try vu.http.get("https://api.example.test/orders/42");
        defer response.deinit();

        try vu.check.status(&response, 200);
        try vu.check.header(&response, "content-type", "application/json");
    }
};
```

`Vu` 是 VU 本地上下文，提供确定性 PRNG、`sleep`、有边界的 scratch/arena、
受控变量存储、HTTP/WS/TCP client 和计量 API。跨 VU 共享可变状态默认禁止；
需要共享时由场景显式传入同步原语，避免悄悄把锁放进每请求路径。

### 6.3 事务、规则与校验

压测器不能从“函数返回 nil”推断业务成功。所有需要报告的操作必须进入
`transaction`；其以 Zig 的错误返回决定成功/失败、捕获精确延迟并给出静态
名称。

```zig
pub fn run(vu: *swoop.Vu) !void {
    var login = try vu.transaction("login", struct {
        fn call(v: *swoop.Vu) !swoop.json.Document {
            var res = try v.http.postJson("https://api.example.test/login", .{
                .user = "load-user",
                .password = "secret",
            });
            defer res.deinit();
            try v.check.status(&res, 200);
            return try v.json.read(&res);
        }
    }.call);
    defer login.deinit();

    const token = try login.string(&.{.{ .field = "token" }});

    try vu.transaction("place_order", struct {
        fn call(v: *swoop.Vu, bearer: []const u8) !void {
            var res = try v.http.postJson("https://api.example.test/orders", .{ .sku = "A-1" }, .{
                .authorization = bearer,
            });
            defer res.deinit();
            try v.check.status(&res, 201);
        }
    }.call, .{token});
}
```

M1 的 body 检查先通过 `Response.readBody(max_decoded_bytes)` 得到显式拥有的
`OwnedBody`；相等和包含检查针对这份 body，response body 只能被 `readBody`、
JSON 读取或 `finish` 消费一次。JSON 使用拥有型 `Document`，同时保留受限
decoded body 和解析树，因此 response 释放后字段仍然有效。字段/index 路径是
强类型段数组，不解释 dotted JSONPath；字符串和值指针只借用到
`Document.deinit()`。
JSON 默认上限为 64 KiB，所有 body 检查的固定硬上限为 1 MiB。所有失败都带
transaction 和结构化错误码；只保留有上限的错误样本。

### 6.4 WebSocket 场景

WebSocket 是 VU 可持有的会话，而非一次 HTTP 请求。场景用显式事务记录连接和
单条消息，并决定重连策略。

```zig
pub fn run(vu: *swoop.Vu) !void {
    const options: swoop.ws.ConnectOptions = .{
        .url = "wss://chat.example.test/stream",
        .subprotocol = "chat.v1",
        .read_timeout = .fromSeconds(5),
    };
    var ws = try vu.transaction("chat.connect", swoop.ws.connect, .{options});
    defer ws.deinit();

    try vu.transaction("chat.send", swoop.ws.sendText, .{ &ws, "hello" });
    const message = try vu.transaction("chat.receive", swoop.ws.receive, .{&ws});
    switch (message) {
        .text => |text| if (!std.mem.eql(u8, text, "ack")) return error.UnexpectedReply,
        .binary => return error.UnexpectedReply,
    }

    try vu.transaction("chat.reconnect", swoop.ws.reconnect, .{
        &ws,
        options,
        @as(swoop.ws.ReconnectPolicy, .{
            .max_attempts = 3,
            .initial_delay = .fromMilliseconds(100),
            .max_delay = .fromSeconds(2),
        }),
    });
}
```

接收消息借用 session buffer，只在下一次 receive 或 deinit 前有效。消息默认上限
64 KiB、硬上限 1 MiB；payload byte 指标不冒充 WebSocket frame、TCP 或 TLS
wire bytes。reconnect 只能显式调用，不会在 send/receive 内隐式发生或重放消息。

### 6.5 自定义 TCP 协议

`swoop.tcp.connect` 返回受 runtime 管理和计量的 stream，提供 `reader()`、
`writer()`、deadline、close 和 byte counter。场景可直接复用 `talon.core.framing`，
或实现自己的 codec；唯一要求是在 `transaction` 内包住要统计的协议操作。

```zig
const talon = @import("talon");

pub fn run(vu: *swoop.Vu) !void {
    var stream = try vu.transaction("redis.connect", swoop.tcp.connect, .{@as(
        swoop.tcp.ConnectOptions,
        .{
            .host = "cache.example.test",
            .port = 6379,
            .read_timeout = .fromSeconds(5),
            .write_timeout = .fromSeconds(5),
        },
    )});
    defer stream.deinit();

    try stream.writeAll("PING\r\n");
    try stream.flush();
    var lines = talon.core.framing.Delimited(.{
        .delimiter = "\r\n",
        .max_frame = 64 * 1024,
    }).init(stream.reader());
    const line = lines.next() catch |err| return stream.normalizeReadError(err);
    if (line == null or !std.mem.eql(u8, line.?, "PONG")) return error.UnexpectedReply;
}
```

frame 借用 reader buffer，只在下一次 reader/framer 操作前有效。TCP 指标计算
socket adapter 实际传输 bytes；reader/writer buffer 默认 64 KiB/4 KiB，均为非零且
硬上限 1 MiB。`setReadTimeout`、`setWriteTimeout`、`shutdownWrite` 和 `shutdownRead`
支持长连接和半关闭。raw TCP 不隐含 TLS。

JSON 报告 schema version 为 7，定位为简洁的机器可读结果摘要。顶层只保留 `verdict`、
`summary`（请求结果、速率和 p50/p75/p95/p99/p99.9/max latency）、`load`、扁平的
`thresholds`、有限 `errors`，以及浅层 `transactions`、`stages` 摘要。事务和阶段
的 p99 同时保留 `complete`，避免不完整的延迟证据被误用。

这是破坏性变更：v5 的 metadata、resource、协议、bytes、queue delay、histogram
precision，以及阶段内嵌 transaction/error 都不再写入 Result JSON。需要这些诊断时
应由压测环境独立保存。`verdict` 仍是阈值判定，不是根因推断或跨工具排名；只有已配置
且通过阈值、负载完整交付、generator 健康并且所有 latency threshold scope 的趋势完整
时才会是 `pass`。

### 6.6 构建与运行

推荐的生产方式是在压测项目的 `build.zig` 中声明依赖和场景：

```zig
const swoop_build = @import("swoop");

const swoop_dep = b.dependency("swoop", .{ .target = target, .optimize = .ReleaseFast });
_ = swoop_build.addScenario(b, .{
    .swoop_module = swoop_dep.module("swoop"),
    .name = "checkout",
    .root_source_file = b.path("scenarios/checkout.zig"),
    .target = target,
    .optimize = .ReleaseFast,
});
```

场景自己的 `main` 调用 `swoop.runScenarioMain(Scenario, init)`，随后执行
`zig build run-checkout`。该入口统一拥有 zio runtime、完整报告 flush 和阈值退出码。
默认输出是参考 `wrk` 的 text 摘要，并逐阶段显示 measurement、负载模型、VU/rate、
late policy、请求结果和负载交付；`zig build run-checkout -- --format json` 可输出固定
JSON schema。也可通过 `Options.output_format` 设置编译期默认值，命令行参数优先。
当前没有动态 scenario loader；场景通过可审计、可复现的项目构建生成原生二进制。
核心行为仍由 Zig 场景声明。

`bench/` 保留 HTTP、WebSocket 与 framed TCP 的 Zig workload，以及只监听回环地址
的协议 target。它们用于直接构建和人工实验，不附带跨工具编排、结果归一化或本机
baseline：

```sh
zig build benchmarks -Doptimize=ReleaseFast
./zig-out/bin/swoop-target-http
./zig-out/bin/swoop-target-ws
./zig-out/bin/swoop-target-tcp
./zig-out/bin/swoop-client-http --help
./zig-out/bin/swoop-client-ws --help
./zig-out/bin/swoop-client-tcp --help
```

## 7. 与“通用插件系统”的取舍

不采用运行时动态库插件、WASM 插件或解释器脚本作为主扩展面。它们会引入 ABI
稳定性、跨平台分发、生命周期、错误边界和热路径间接调用问题，且损失
Zig 的 comptime 检查。

采用“源码模块 + 编译期契约”模式：

- **场景**：实现 `Scenario.run(*Vu) !void`；编译时检查存在性和签名。
- **规则**：普通 Zig 函数、泛型函数或类型方法；用 `Vu.transaction` 接入
  指标。
- **协议**：普通 Zig 类型；使用 `swoop.tcp.Stream` 和 talon framing；操作用
  transaction 计量。
- **可复用扩展包**：普通 Zig package，直接由 `build.zig` 导入，无专用插件
  格式。

未来若确有不重编译的企业插件需求，应把它做成进程级隔离的 worker
protocol，而不是将动态 ABI 引入 request path；这不属于首期。

## 8. 分期路线

### M0：可信基线

1. 统一 `MemoryListener` 的关闭错误契约并恢复全绿测试。
2. 新建 `swoop` module 与最小 CLI/build helper，接受一个编译期 `Scenario`。
3. 落地 worker-local counter、HDR histogram、单机闭环 VU、取消和 JSON 结束报告。
4. 用 talon `MemoryConnector` 做确定性单元/集成测试，另建真实 socket benchmark，
   二者不得混用作对外性能结论。

### M1：HTTP/1.1 负载器（已完成）

1. 适配 talon HTTP client，按 worker 管理连接池、TLS root store 和 target。
2. 实现开环速率控制、计划/实际/丢弃统计、阶段、阈值和错误分类。
3. 增加 `Vu.transaction`、状态/header/body 检查、受限 JSON 提取和固定 schema
   的报告。
4. 对比 Vegeta：同一 host、同一请求、同一 keep-alive/TLS、相同 offered rate，
   收集 p99、RSS、CPU、FD 和压测端饱和证据；标准 wrk 不支持固定 offered rate，
   只作为独立的无限速吞吐上限，不与固定速率结果混排。

### M2：WebSocket 与 TCP（已完成）

1. 提供 WS session transaction、消息计数、在线连接、ping/pong 和可控重连。
2. 提供受计量 `tcp.Stream`、framing 适配、字节/连接指标和 custom protocol 示例。
3. 为慢读、对端断开、超时、半关闭、大帧和 backpressure 写集成测试。
4. 以真实 loopback socket 重复运行 WS/TCP，并用独立 target counters 对账。

### M3：协议与规模

1. 在 talon 具备对应 transport 后增加 HTTP/2，正确表示 stream 并发和单连接
   多路复用。
2. 通过独立 agent 进程扩展到多机；agent 本地聚合，控制端合并直方图和
   时序。
3. 仅在 QUIC 可靠可用后新增 HTTP/3；不把原始 UDP 压力误报为 HTTP/3 支持。

## 9. 验收标准

- `swoop` 场景只需 Zig 源码和 Zig package 依赖；运行时无脚本 VM、嵌入语言或
  FFI 插件依赖。
- 在 HTTP/1.1、WS、TCP 三类示例中，用户可写自定义校验和协议逻辑，并得到
  同一报告格式中的事务与错误指标。
- 每个已实现负载模型都能证明计划负载、实际开始、完成、丢弃和活动 VU 的
  关系；慢目标不会被误报为低压。
- 结果报告可识别 generator saturation；标签和错误样本受配置的内存上限
  控制。
- 基准在独立真实网络环境中可复现，并附带压测端资源数据；内存 transport
  测试只用于正确性和相对回归。
- 提交前 `swoop` 与 talon 的 `zig build test` 必须全绿；`MemoryListener`
  close-error 契约已统一为 `error.Closed`。

## 10. 参考资料

- k6：[协议支持](https://grafana.com/docs/k6/latest/using-k6/protocols/)、
  [开环与闭环模型](https://grafana.com/docs/k6/latest/using-k6/scenarios/concepts/open-vs-closed/)
- [wrk](https://github.com/wg/wrk)、[Vegeta](https://github.com/tsenart/vegeta)、
  [h2load](https://nghttp2.org/documentation/h2load-howto.html)
- [Gatling WebSocket](https://docs.gatling.io/reference/script/protocols/websocket/)、
  [JMeter TCP Sampler](https://jmeter.apache.org/usermanual/component_reference.html#TCP_Sampler)、
  [Artillery WebSocket](https://www.artillery.io/docs/reference/engines/websocket)
- [iperf3 文档](https://iperf.fr/iperf-doc.php)
- talon：[架构设计](https://github.com/dacheng-zig/talon/blob/main/docs/talon-architecture.md)、
  [客户端架构](https://github.com/dacheng-zig/talon/blob/main/docs/talon-client-architecture.md)、
  [开发者指南](https://github.com/dacheng-zig/talon/blob/main/docs/developer-guide.md)、
  [用户指南](https://github.com/dacheng-zig/talon/blob/main/docs/user-guide.md)
