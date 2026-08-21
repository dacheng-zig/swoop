# WebSocket 单消息会话压测瓶颈分析

> 分析日期：2026-08-20  
> 环境：macOS arm64，8 个物理/逻辑 CPU，Zig 0.16.0  
> 压测命令：
>
> ```sh
> ./zig-out/bin/swoop-client-ws --duration-ms 10000 --vus 200 \
>   ws://127.0.0.1:19091/ | jq
> ```

## 1. 结论摘要

当前约 35k req/s 的结果是可复现且内部自洽的，但这里的 `req/s` 不是稳定 WebSocket 连接上的消息吞吐，而是每秒完成的完整
WebSocket 会话事务数。每次事务包含：

1. TCP 建连；
2. HTTP WebSocket Upgrade；
3. 发送一个 32B binary message；
4. 等待一个 echo message；
5. 发送 close 并销毁连接。

因此该结果不能与约 280k req/s 的 HTTP keep-alive 压测直接比较。HTTP 数字 主要表示已建立连接上的请求/响应吞吐；WS
数字主要表示连接建立、协议升级、 单次消息往返和关闭的组合吞吐。

实验 10 已增加独立的 `swoop-client-ws-message` 长连接基准。同机、200 VU、 32B lockstep echo 的三轮交替对照中，HTTP
keep-alive 中位数为 270.8k req/s， persistent WS 中位数为 286.2k messages/s。两者处于同一量级，WS 还高 5.7%。 因此“280k HTTP
vs 35k WS”的约 8 倍差异已经得到直接解释：差异来自是否每轮 重建连接，而不是 WS framing 的吞吐上限。

35k 不是 WebSocket 协议或机器的理论上限。当前实现存在明确的可消除开销，并且吞吐在约 25 VU 后已经平台化。现有证据表明，首要限制不是
WS echo 业务 逻辑或 SHA-1，而是以下因素的组合：

- 客户端和服务端 zio Runtime 默认都只有一个 executor；实验 3 表明在当前同机短连接 workload 下直接增加 executor 反而降低吞吐；
- 每个连接都重新进入地址解析路径，即使目标是 `127.0.0.1`；
- 服务端每次升级为 WS 都为 32B 消息配置并分配 1MiB message buffer；
- 明文 `ws://` 仍使用包含约 66.5KiB TLS record buffers 的统一 transport；
- 单线程 accept/连接任务调度和频繁的 socket/kqueue 系统调用；
- 本机 loopback、临时端口、TIME_WAIT、backlog 和连接关闭造成的共享内核压力。

两个独立压测客户端同时运行时，总吞吐仍约为 34k/s，说明“单个压测客户端 不够强”不是唯一瓶颈。当前平台更接近服务端
accept/连接生命周期或客户端与 服务端共享的 macOS TCP 内核路径。由于两端位于同一台机器，现有数据还不能把
共享内核成本严格归属到客户端或服务端。

## 2. 当前工作负载实际测量什么

WS benchmark 的 transaction 在 `bench/client/ws.zig` 中定义。每次
`roundTrip` 都创建并销毁一个 `Session`：

```zig
fn roundTrip(vu: *swoop.Vu) !void {
    var session = try swoop.ws.connect(vu, ...);
    defer session.deinit();

    try swoop.ws.sendBinary(vu, &session, payload);
    const message = try swoop.ws.receive(vu, &session);
    // validate echo
}
```

这意味着当前报告中的：

```text
transaction = ws.round_trip
rps         = complete WebSocket sessions per second
```

更准确的单位应是 `sessions/s` 或 `connections/s`，而不是容易与 HTTP 请求混淆 的 `req/s`。

底层 WebSocket `deinit` 会发送 best-effort close，然后将升级后的连接作为 不可复用连接销毁。WebSocket 连接不会回到 HTTP
connection pool。这是合理的 协议语义：升级后的连接是一个有状态、双向、可接收异步消息的会话，不能像一个 已完整消费响应体的普通
HTTP/1.1 连接那样安全归还给通用请求池。

`jq` 不是热路径瓶颈。Swoop 在压测完成后才一次性序列化和输出 JSON，管道处理 不会影响测量阶段。

## 3. HTTP 为什么能达到更高吞吐

HTTP benchmark 使用 HTTP/1.1 keep-alive 和每 VU 私有连接池：

```text
压测进程
└── VU
    └── Talon HTTP Client
        └── 私有 Pool
            └── 按 scheme://host:port 分桶
                └── idle keep-alive connections
```

每个 closed VU 初始化时创建一个长期存活的 HTTP Client。一次请求的生命周期是：

```text
Pool.checkout(origin)
  -> 优先 LIFO 取出 idle connection
  -> 没有可用连接时才 TCP connect
  -> 完整 HTTP round trip
  -> 完整消费响应体
  -> Response.deinit()
  -> 满足复用条件时 Pool.checkin(connection)
```

连接只有在以下条件全部满足时才归还池中：

```text
response keep-alive = true
response body 不是 close-delimited
response body framing/read 没有错误
response body 已完整消费或成功 discard
```

当前 HTTP workload 中每个 VU 串行发送请求，通常一个 VU 只需要一条连接。因此
`--vus 200` 对单一 origin 通常意味着约 200 条长期 TCP 连接，每条连接上只有 一个 in-flight request。它不是 HTTP
pipelining，也不是 HTTP/2 multiplexing。

约 280k req/s 对应：

```text
280,000 / 200 = 1,400 requests/s/connection
平均 round-trip 时间约为 1 / 1,400 = 0.714 ms
```

这与 loopback、固定小响应、连接已经过 warmup 的场景相符。closed-VU warmup 和 measured 阶段还会保留同一批 VU，使 warmup 创建的
HTTP keep-alive 连接 继续进入 measured 阶段。

## 4. WebSocket 可以怎样复用连接

WebSocket 完全可以复用同一条连接，而且长期连接才是常见 WS 消息吞吐压测 模型。适合的所有权不是 HTTP 式 checkout/checkin，而是每
VU 独占一个 Session：

```text
每个 VU：
TCP connect + HTTP Upgrade
  -> send/receive
  -> send/receive
  -> send/receive
  -> 阶段结束、远端关闭或错误
  -> close/reconnect
```

概念上的场景可以写成：

```zig
pub fn run(vu: *swoop.Vu) !void {
    var session = try swoop.ws.connect(vu, connect_options);
    defer session.deinit();

    while (true) {
        try vu.transaction("ws.message_round_trip", messageRoundTrip, .{&session});
    }
}
```

Swoop 当前 `Session` 已允许连续调用 `sendBinary` 和 `receive`，也支持显式
`reconnect`。阶段取消能够中断阻塞中的 receive，并由 `defer session.deinit()`
完成清理。

当前框架的限制是 Session 只能自然地作为 `Scenario.run()` 的局部状态；`Vu`
没有通用用户态持久状态或 per-VU setup/teardown hook。因此可以实现“一条连接 贯穿一个 stage”，但还不能优雅地让 warmup 建立的
WS Session 继续跨入 measured stage。HTTP 能跨阶段是因为 HTTP Client 本身就是 `Vu` 的字段。

现在已区分两个 workload：

- `swoop-client-ws`：每轮建连、Upgrade、单消息 echo、关闭，报告完整
  `ws.round_trip` 的 sessions/s；
- `swoop-client-ws-message`：每 VU 在每个 stage 内独占一条长期连接，报告
  `ws.message_round_trip` 的 messages/s 和 message RTT。

当前 message workload 明确采用 lockstep RTT 语义，且 warmup 与 measured stage 分别建连；它不声称复用 warmup 的
Session，也不做跨消息 pipelining。

`ws-message` 还应区分两种语义：

- lockstep RTT：send 后等待对应 receive，每条连接最多一个 in-flight message；
- pipelined throughput：允许多个未完成消息，发送和接收独立运行，通过 message ID 做关联，测最大吞吐和队列延迟。

多个 VU 共享一条 WS 连接通常不是合适的默认实现。它需要写序列化、消息 ID、 响应分发、背压和异步推送处理，实际测量的是应用层
multiplexing，而不是普通 WebSocket 会话模型。

## 5. 复测结果

同一条 10 秒、200 VU 命令复测得到：

```text
rps       34,558.5
p50       5.12 ms
p99       15.36 ms
success   345,534
failed    51
canceled  75
```

closed-loop 模型下可以由吞吐反推平均迭代耗时：

```text
200 VU / 34,558.5 sessions/s = 5.79 ms/session
```

这与测得延迟一致，说明 35k 不是报告计算错误或 `jq` 造成的异常。

另一轮带进程资源统计的复测得到：

```text
rps                    33,545.2
client real time       11.06 s
client user time        2.36 s
client system time      8.36 s
client max RSS          39.8 MB
involuntary switches  230,668
```

客户端约 78% 的 CPU 时间位于 system time，说明主要成本在系统调用、TCP、 kqueue 和调度，而不是 Zig 用户态消息校验。

运行时 CPU 采样大致为：

```text
client  约 90%-108%，接近一个完整 CPU 核
server  约 42%-66%，单线程
```

## 6. VU 扩展实验

保持工作负载不变，改变 closed VU 数量：

|  VU |    RPS | p50 us | p99 us | failed |
|----:|-------:|-------:|-------:|-------:|
|   1 |  6,627 |    148 |    172 |      1 |
|  10 | 30,012 |    304 |    372 |      3 |
|  25 | 34,426 |    656 |    760 |      4 |
|  50 | 34,703 |  1,280 |  1,488 |      5 |
| 100 | 36,973 |  2,528 |  2,880 |     35 |
| 200 | 36,503 |  5,120 | 12,416 |     53 |
| 400 | 32,671 |  3,744 |  5,440 |     35 |
| 800 | 37,025 |  3,936 |  4,736 |     44 |

25 VU 后吞吐基本停留在 33k-37k。继续增加 VU 主要增加排队和尾延迟，没有 增加完成速率。这证明当前存在串行资源或共享系统资源平台，继续调高
`--vus`
不是解决办法。

短时间测试中的百分位会受到阶段边界取消、失败事务和连接积压影响，因此不能 用表中 400/800 VU 的 p50 反推稳定服务时间；吞吐平台趋势本身仍然明确。

## 7. 双客户端归因实验

两个独立客户端进程同时对同一服务端发压，每个客户端使用 100 VU：

```text
client A  17.03k/s
client B  17.00k/s
aggregate 34.03k/s
```

总吞吐没有超过单客户端的约 35k/s，服务端 CPU 约为 60%-70%。这说明：

- 单客户端单 executor 确实很忙，但不是唯一瓶颈；
- 增加 load-generator 进程不能突破当前平台；
- 当前限制更靠近单线程服务端 accept/连接生命周期，或者两端共享的 macOS TCP 内核路径；
- 同机测试无法把 loopback、临时端口和内核调度成本严格归属给一端。

实验 5 的双 server process/shard aggregate 仅提升约 9.2%，证明单 server process 有一定限制，但共享内核/客户端路径仍占更大份额。最终严格归因仍需要跨机器实验。

## 8. 采样栈结果

客户端主路径样本主要集中在：

```text
Pool.dial
tcpConnectToHost
HostName.connect / resolver
getaddrinfo_async_start
Mach port allocation/message handling
socket
connect
fcntl
setsockopt
sendto
recvfrom
close
kqueue submit/completion
```

服务端 wall-clock 样本的主要 top-of-stack 包括：

```text
kevent          699
sendto          304
recvfrom        206
accept           93
setsockopt       78
shutdown         56
fcntl            41
close            36
SHA-1 round      12
```

该采样不是严格的 on-CPU 火焰图，`kevent` 等等待栈会被计入，但仍清楚说明时间 主要消耗在连接和 I/O 生命周期。WS handshake 的
SHA-1、32B masking、echo 和 消息校验并不是当前首要热点。

## 9. 已定位的具体实现开销

### 9.1 双端默认单 executor

客户端 runner 和 WS target 都通过空 options 初始化 zio Runtime：

```zig
zio.Runtime.init(..., .{})
```

zio 的默认 executor 配置是：

```zig
executors: ExecutorCount = .exact(1)
```

因此默认配置没有使用多 executor 调度。服务端的 accept loop 接受连接后为每条 连接 spawn 一个任务，但这些任务仍由单 executor
驱动。实验 3 已完成 1、2、4、8 executors 的双端独立 A/B：额外 executor 带来的迁移、跨线程唤醒和 上下文切换成本高于并行收益，当前配置保持
1 executor，不能把单线程直接等同于 可通过加线程消除的瓶颈。

### 9.2 字面 IP 每连接仍进入系统 resolver

明文连接调用：

```zig
zio.net.tcpConnectToHost(origin.host, origin.port, ...)
```

`tcpConnectToHost` 构造 `HostName` 后进入 `HostName.connect`，后者每次先执行 lookup。当前 macOS 默认没有启用 zio custom
resolver，因此进入 Darwin
`getaddrinfo_async_start` 路径。

连接目标在压测开始前已经固定，地址解析不应位于每次 session 的热路径。数字 IP 应直接 `parseIp` 后走 `tcpConnectToAddress`
；域名则应在连接循环外解析一次， 或使用有 TTL/失败策略的缓存。

这项优化既减少 resolver 调用，也减少 Darwin libinfo、dispatch workqueue、Mach port 和 kqueue 注册开销。

### 9.3 服务端为每条 32B 消息配置 1MiB buffer

WS target 使用：

```zig
talon.http.ws.upgrade(request, .{
    .max_message_size = 1024 * 1024,
})
```

upgrade 会从该连接的 request arena 分配 `max_message_size` 字节。当前每个只接收 32B 的短会话都请求一个 1MiB
buffer，并在连接结束时随 arena 释放。

即使 allocator 没有触碰全部页面，这仍会产生不必要的大块 allocation/free 和 虚拟内存元数据压力。应至少进行以下 A/B：

```text
32B
1KiB
64KiB
1MiB（当前）
```

生产服务需要按业务最大消息配置上限；专用微基准 target 应与 workload payload 匹配，避免把资源上限误当成每连接固定工作集。

### 9.4 明文连接使用 TLS-sized transport state

Swoop 的 VU 使用统一 `TlsClient`。`ws://`/`http://` 虽然不会执行 TLS handshake， 但 `TlsTransport.State` 仍内嵌四个
`TlsClient.min_buffer_len` record buffers。

Zig 0.16 中单个 record buffer 为：

```text
2^14 + 256 + 5 = 16,645 bytes
```

四个 buffer 合计约 66,580 bytes，另有 connection、HTTP body buffer 和 WS message buffer。当前每轮建连都会创建和销毁这套
state。数组是 `undefined`， 不代表每次都会写满全部页面，但大块 allocator churn 仍值得测量。

实验 4 将明文和 TLS state 拆分并完成 A/B。结果仅显示小幅 RSS 下降，没有吞吐 收益；缩小活动 read/write buffer 的变体还出现
p99 风险。四个数组为 `undefined`， 未使用页面不会全部成为 RSS，因此原先按 66.5KiB/connection 推断的实际压力被
高估。该重构已撤回，详见实验 4。

### 9.5 accept、backlog 与任务创建

服务端 listener 默认 kernel backlog 为 128。accept loop 每次执行：

```text
accept
TCP_NODELAY setsockopt
spawn connection task
rent read/write buffers
create per-connection arena
HTTP parse + WS upgrade
echo + close
return buffers + destroy arena/task
```

在每秒 35k 个短连接下，accept 和 task/arena 生命周期本身就是热路径。实验 6 确认当前 macOS `kern.ipc.somaxconn=128`，应用请求
4096 仍被截断到 128，吞吐 没有改善。若要验证更大队列，必须在独立环境同时调整系统上限，并结合 overflow、 connect latency 和原始
errno 判断。

### 9.6 临时端口和 TIME_WAIT 压力

当前 macOS 配置：

```text
ephemeral ports: 49152-65535，共 16,384 个
TCP MSL:        15 秒
listen backlog: 128
```

10 秒约创建 35 万条连接，远超临时端口数量，只能依赖内核对 loopback tuple 和 TIME_WAIT 的快速回收。测试中观察到过
SYN_SENT、少量失败和阶段结束时未完成 连接。这可能造成端口选择、锁竞争、连接失败或尾延迟。

Swoop 当前会将未专门匹配的底层连接错误归一化为 `HttpProtocolFailed`，因此
`EADDRNOTAVAIL`、`EADDRINUSE` 等可能失去原始语义。必须保留底层 cause/errno， 才能确认是否发生端口耗尽。

### 9.7 每连接 close 成本

WebSocket client deinit 会 best-effort 发送 normal close，随后销毁连接。服务端 WS codec 会自动处理 close，连接任务最后还会
shutdown/close socket。对于 短连接 workload，这些控制帧和系统调用每秒发生约 35k 次。

这属于当前 workload 的真实成本，不应为追求数字而删除。实验 7 证明直接 transport close 在 1 VU 时虽快约 11%，但 200 VU
时每轮只成功约 16.2k 次后即 撞上 16,384 个临时端口范围并产生大量失败；graceful close 对高 churn 稳定性反而
至关重要。两种关闭语义必须分开报告。

## 10. 当前瓶颈归因

可以考虑两种竞争性解释。

### 解释 A：WebSocket 协议处理或服务端 echo 逻辑太慢

支持它的理由是每轮包含 HTTP Upgrade、Sec-WebSocket-Accept、masking、frame parse 和 close frame，比普通 HTTP keep-alive
request 多出多步处理。

但现有证据不支持它是首要瓶颈：采样中 SHA-1 和 WS 业务逻辑占比很小，大部分 样本位于
connect/accept/send/recv/close/kqueue/resolver。两个客户端也无法提高 aggregate throughput。

### 解释 B：连接生命周期、单 executor 和共享内核路径封顶

该解释与以下事实一致：

- 吞吐在约 25 VU 后平台化；
- 客户端接近一个 CPU 核，且 system time 远高于 user time；
- 服务端只有一个线程/executor；
- 两客户端 aggregate 仍约 34k/s；
- 采样栈由网络和调度系统调用主导；
- 每连接存在 resolver、大块 allocation、accept/task/arena 和 close 开销；
- 本机短连接速率远高于临时端口范围。

因此当前推荐结论是：连接生命周期、单执行器和共享内核路径是主方向；协议 处理只是附加成本。由于同机测试混合了客户端、服务端与
loopback 内核成本。实验 5 的 server sharding 只有约 9.2% aggregate 收益，进一步 支持共享内核路径占主要份额；仍需跨机器实验完成最终归因。

## 11. 推荐的验证顺序

### P0：建立分阶段可观测性

为一次 `ws-connect` transaction 分别记录：

```text
resolve_us
tcp_connect_us
ws_upgrade_us
message_round_trip_us
close_us
```

同时报告：

```text
connections_attempted/opened/closed
raw connect error/errno
handshake failures
messages_sent/received
server accepted/active/peak connections
client and server CPU user/system time
context switches
FD count
```

当前内部已有部分 WebSocket 和 resource metrics，但 JSON report 没有完整暴露， 连接池/协议统计也没有形成足够的瓶颈证据。分阶段指标比先做大范围优化更重要。

### P1：三个最小 A/B

依次验证，每次只改变一个变量：

1. 字面 IP 直接连接，域名解析移出连接循环；
2. 服务端 `max_message_size` 从 1MiB 调整为 32B/1KiB/64KiB；
3. 客户端和服务端 executors 从 1 调整为 2、4、8（已完成，见实验 3）。

每组都记录：

```text
sessions/s
connect/upgrade/message/close p50/p99
success/error/canceled
CPU user/system
RSS/allocations
context switches
```

### P2：服务端分片实验（已完成，见实验 5）

使用不同端口或 `SO_REUSEPORT` 启动两个独立 server shard，并将客户端流量平均 分配：

- aggregate throughput 显著上升：单 server executor/accept loop 是主限制；
- aggregate 仍约 35k：客户端机器或共享 macOS TCP/端口路径更可能是主限制；
- 吞吐上升但不接近线性：服务端与内核都有限制。

### P3：跨机器矩阵

至少使用两台机器：

```text
机器 A：一个或多个 load generator
机器 B：一个或多个 target server
```

判断方式：

- load generator 单核/系统 CPU 满，服务端空闲：压测端瓶颈；
- 服务端某 executor 满，增加客户端无效：服务端瓶颈；
- 两端 CPU 均未满但 connect latency/失败上升：网络、backlog、端口或内核锁竞争；
- 增加 load-generator 机器后 aggregate 上升：原 load generator 饱和；
- 增加 server shard 后 aggregate 上升：原 target 饱和。

### P4：替换矩阵

用等价实现交叉测试：

```text
Swoop client  -> 另一套高性能 WS server
另一套 client -> Swoop target
```

必须保持一致语义：每轮新 TCP 连接、HTTP Upgrade、32B binary echo、graceful close。若工具是否发送 close、是否等待 close
response、是否缓存 DNS 或是否复用 连接不同，则数字没有可比性。

## 12. 建议使用的分析工具

macOS：

- `/usr/bin/time -l`：进程 user/system CPU、RSS、上下文切换；
- `sample <pid> <seconds>`：快速 wall-clock 栈采样；
- Instruments Time Profiler：用户态 on-CPU 热点；
- Instruments System Trace：线程调度、系统调用和等待；
- `nettop`、`netstat`、`lsof`：连接状态和网络活动；
- DTrace：在权限/SIP 允许时统计 syscall 和延迟。

Linux 复核环境：

- `perf record -g` / `perf report`：双端 CPU 火焰图；
- `strace -c -f`：系统调用次数和时间；
- `pidstat -u -w`：CPU 与上下文切换；
- `ss -s`、`nstat`、`sar -n TCP,ETCP`：TCP 状态、重传、listen overflow；
- eBPF/bpftrace：connect、accept、TCP retransmit、run queue 和 allocator 延迟。

性能工具会带来观察开销。profiling run 用于归因，最终基线应在关闭 profiler 后 重新测量，并至少重复 5 次报告中位数和离散程度。

## 13. 性能完成标准

一次优化不能只以 RPS 上升作为完成依据。建议满足：

1. `ws-connect` 和 `ws-message` 使用不同名称和单位；
2. 连接阶段指标能解释总 transaction latency；
3. 原始 connect/handshake 错误原因可见；
4. VU 增长到平台时能说明是哪一侧 CPU、内核或队列饱和；
5. 优化前后保持完全相同的 wire semantics 和校验；
6. 吞吐提升不以错误率、取消量或 p99 恶化为代价；
7. ReleaseFast、硬件、OS、executor 数、backlog、端口范围和 payload 均记录；
8. 单机与跨机结果分开报告，不用 loopback 数字代表真实网络容量。

## 14. 最终判断

对于单 executor、同机 loopback、每轮完整 TCP + Upgrade + 32B echo + close 的 当前实现，35k sessions/s
是合理且可复现的结果；但它不是经过优化后的能力上限。

HTTP 的 280k req/s 来自 keep-alive 连接复用，不能作为当前 WS session churn 的 直接参照。实验 9 已完成 HTTP
`Connection: close` 公平对照，其约 27k-37k/s 与 WS 的约 32k-34k/s 区间重叠，证明约 8 倍差距主要来自连接复用。下一步应将 WS
改为长期连接后比较 message round-trip。

当前最高优先级不是继续增加 VU，也不是先优化 WS masking/SHA-1，而是：

1. 增加 resolve/connect/upgrade/message/close 分阶段指标并保留原始 errno；
2. 移除数字 IP 的每连接 resolver；
3. 修正服务端 1MiB per-session buffer 与明文 TLS-sized state；
4. 保持当前 1 executor；server sharding 已验证只有约 9.2% aggregate 收益；
5. 用跨机器测试把客户端、服务端和共享内核成本分离。

完成这些实验后，才能严谨回答最终瓶颈位于压测端、服务端还是操作系统网络栈， 并建立可信的 WebSocket connection-rate 基线。

## 15. 实验 1：字面 IP 绕过每连接 resolver

### 15.1 假设与唯一变量

假设：目标为 `127.0.0.1` 时，每个 WS session 都调用
`tcpConnectToHost` 并进入系统 resolver，构成可消除的固定连接成本。

本实验只改变 TCP dial 入口：

```text
基线：所有 origin -> tcpConnectToHost
实验：IP literal -> parseIp -> tcpConnectToAddress
      hostname   -> tcpConnectToHost（保持原行为）
```

该快速路径同时用于明文和 TLS 连接。域名、超时、WebSocket wire semantics、 payload、服务端配置和 executor 数均保持不变。

### 15.2 实现与回归测试

修改位于 Talon 的 `src/http/client/tls.zig`：新增 `connectTcp` 和
`numericAddress`，并让 `connectPlain`、`connectTls` 通过该入口建连。

回归测试覆盖：

- `127.0.0.1` 被识别为 IPv4，端口保持不变；
- `::1` 被识别为 IPv6，端口保持不变；
- `example.test` 不被识别为数字地址，继续保留 hostname resolver 路径。

RED 证据：先加入测试而未实现 helper 时，`zig build test` 因
`numericAddress` 未声明而失败。GREEN 证据：实现后 Talon 和 Swoop 的完整
`zig build test` 均通过。

修复后的采样栈出现 `net.IpAddress.connect -> __connect`，选中样本中不再出现
`getaddrinfo`、`getaddrinfo_async_start` 或 `tcpConnectToHost`。因此“数字 IP 不再经过 resolver”已由执行路径证据确认。

### 15.3 低并发 A/B 方法

为了避免 200 VU 时服务端、内核和 TIME_WAIT 平台掩盖单次 resolver 成本，使用 以下 workload 隔离每条连接的固定开销：

```sh
--duration-ms 1000 --warmup-ms 0 --vus 1 \
  ws://127.0.0.1:19091/
```

基线和 fast-path 分别构建为 ReleaseFast 独立二进制；测试采用交替顺序，每个 样本启动全新的 target，样本之间等待 15 秒。每轮仍执行完整
TCP connect、HTTP Upgrade、32B echo 和 close。

下表中的 throughput 是成功完成的 sessions/s；`summary.rps` 中失败事务不计入 该列。

| 样本 | 实现              | 成功 sessions/s | failed | canceled | p50 us | p99 us |
|-----:|:------------------|----------------:|-------:|---------:|-------:|-------:|
|    1 | resolver 基线     |           5,210 |      1 |        0 |    162 |    428 |
|    2 | numeric fast-path |           6,868 |      0 |        1 |    138 |    292 |
|    3 | numeric fast-path |           6,841 |      0 |        0 |    140 |    280 |
|    4 | resolver 基线     |           6,379 |      1 |        0 |    150 |    284 |
|    5 | resolver 基线     |           5,691 |      0 |        1 |    154 |    408 |
|    6 | numeric fast-path |           6,831 |      0 |        1 |    140 |    244 |
|    7 | numeric fast-path |           6,862 |      0 |        0 |    140 |    224 |
|    8 | resolver 基线     |           6,361 |      0 |        1 |    150 |    260 |
|    9 | resolver 基线     |           6,388 |      0 |        0 |    150 |    276 |
|   10 | numeric fast-path |           6,742 |      1 |        0 |    140 |    304 |
|   11 | numeric fast-path |           7,000 |      0 |        1 |    138 |    264 |
|   12 | resolver 基线     |           5,912 |      0 |        1 |    152 |    376 |

汇总：

| 指标                   | resolver 基线 | numeric fast-path |    变化 |
|:-----------------------|--------------:|------------------:|--------:|
| 成功 sessions/s 中位数 |       6,136.5 |           6,851.5 | +11.65% |
| 成功 sessions/s 平均数 |       5,990.2 |           6,857.3 | +14.48% |
| p50 中位数             |        151 us |            140 us |  -7.28% |
| p99 中位数             |        330 us |            272 us | -17.58% |

6 个 fast-path throughput 样本全部高于 6 个基线样本的最高值，因此方向性结果 不依赖单个最好样本。不过样本数仍较少，平均值受基线低值影响，推荐以中位数
`+11.65%` 作为本实验的效果量。

### 15.4 对原始 200 VU 问题的结论边界

此前 200 VU、10 秒的 resolver 基线为约 30.5k-35.1k sessions/s；fast-path 有效样本约为 34.7k sessions/s，两组范围重叠。高并发时吞吐仍受单
executor、 accept/close、loopback TCP、临时端口和 TIME_WAIT 等共享资源影响，而且短连接 测试存在明显轮间漂移。因此现有证据不能声称该修改把原始
35k 平台提升了 11.65%。

本实验可以得出三个结论：

1. `127.0.0.1` 每连接进入 resolver 是真实存在的客户端热路径浪费；
2. 绕过 resolver 能稳定降低单会话延迟，并在 1 VU 隔离场景提高约 11.7% 的 成功连接吞吐；
3. 它不是 200 VU 下 35k 平台的唯一或主导解释，原始高并发吞吐提升目前不显著， 下一项实验仍需继续定位共享平台。

因此保留该最小修复，并在后续实验中继续一次只改变一个变量。

## 16. 实验 2：服务端 message buffer 上限

### 16.1 假设与唯一变量

WS benchmark client 固定发送 32B payload，但 target 显式配置：

```zig
.max_message_size = 1024 * 1024
```

Talon 的 `ws.upgrade` 会立即执行
`req.arena.alloc(u8, options.max_message_size)`，所以每个短连接都会申请一个 1MiB arena block。实验只改变服务端
`max_message_size`，client、payload、连接语义、 executor 和其他 server 配置均不变。

构建了四个独立 ReleaseFast target：1MiB、64KiB、1KiB、32B。最终 32B 与该专用 target 的固定 workload 精确匹配；Talon 面向通用服务的
64KiB 默认值没有修改。

### 16.2 低并发结果

使用 1 VU、1 秒、每轮新 target、样本间隔 15 秒，四档有效样本的成功 sessions/s 为：

| buffer | 有效样本 sessions/s   | 中位数 |
|:-------|:----------------------|-------:|
| 1MiB   | 6,902 / 6,808 / 7,143 |  6,902 |
| 64KiB  | 6,989 / 6,927         |  6,958 |
| 1KiB   | 6,791 / 6,808 / 6,976 |  6,808 |
| 32B    | 6,916 / 7,864 / 6,890 |  6,916 |

一个 64KiB 样本出现 6,443 个失败事务，且没有服务端错误日志，判为无效样本并 排除。32B 的 7,864/s 是明显高值。去掉这些异常后，四档集中在约
6.8k-7.1k/s，且不存在 buffer 越小吞吐越高的单调趋势。

因此在只有一个活跃连接时，1MiB arena allocation 主要是地址空间申请，并没有 形成可分辨的稳定 CPU 热点。

### 16.3 200 VU 吞吐与 RSS A/B

高并发实验只比较两个端点：1MiB 与 32B。每轮运行 10 秒、200 VU，采用交替 顺序，每轮启动全新 target，轮间等待 15 秒。运行期间每
250ms 采样 target RSS。

| 样本 | buffer | succeeded | failed | canceled | sessions/s | p50 us | p99 us | max RSS KiB |
|-----:|:-------|----------:|-------:|---------:|-----------:|-------:|-------:|------------:|
|    1 | 1MiB   |   342,672 |     50 |       70 |   34,267.2 |  5,120 | 13,824 |      14,480 |
|    2 | 32B    |   345,920 |     36 |       82 |   34,592.0 |  5,184 | 13,056 |       8,640 |
|    3 | 32B    |   318,321 |    121 |       65 |   31,832.1 |  5,440 | 15,616 |       8,576 |
|    4 | 1MiB   |   309,924 |     58 |       65 |   30,992.4 |  5,376 | 23,296 |      14,688 |
|    5 | 1MiB   |   320,051 |     53 |       70 |   32,005.1 |  5,248 | 24,832 |      17,040 |
|    6 | 32B    |   353,881 |     58 |       66 |   35,388.1 |  5,120 | 12,672 |       9,488 |

汇总：

| 指标                   |       1MiB |       32B |    变化 |
|:-----------------------|-----------:|----------:|--------:|
| 成功 sessions/s 中位数 |    320,051 |   345,920 |  +8.08% |
| 成功 sessions/s 平均数 |  324,215.7 | 339,374.0 |  +4.68% |
| p50 中位数             |   5,248 us |  5,184 us |  -1.22% |
| p99 中位数             |  23,296 us | 13,056 us | -43.96% |
| target max RSS 中位数  | 14,688 KiB | 8,640 KiB | -41.18% |

按相邻顺序配对，32B 的成功吞吐分别比 1MiB 高约 0.9%、2.7% 和 10.6%，方向 一致但效果量受短连接内核状态影响明显。因此更稳妥的判断是“有中等吞吐收益”，
而不是把 `+8.08%` 当作可稳定复现的精确比例。

1MiB 配置也没有产生 `200 VU * 1MiB = 200MiB` 的常驻内存：buffer 未初始化， 32B 消息只触碰开头页面，而且活跃连接并非同时处于分配峰值。实测
RSS 差约 6MiB，仍然证明大块配置增加了真实内存压力。macOS `ps` 的 VSS 包含运行时保留 地址空间，绝对值不可用于推算 message
buffer，因此不作为结论依据。

### 16.4 结论

1. 1MiB per-session buffer 是 benchmark target 与 32B workload 不匹配的配置；
2. 单连接时它不是主要 CPU 瓶颈，200 VU 时则增加约 6MiB target RSS，并伴随 约 5%-8% 量级的中位/平均吞吐损失；
3. 缩小 buffer 改善了资源使用和高并发结果，但仍没有消除约 35k sessions/s 平台，说明连接生命周期和其他共享资源仍占主导；
4. 最终将 benchmark target 的上限设为 32B，仅适用于这个固定 payload 微基准； 生产服务仍应按真实业务最大消息配置合理上限。

## 17. 实验 3：client/server executor 扩展性

### 17.1 假设与矩阵

zio 默认 `.executors = .exact(1)`。executor 数包含主线程；2/4/8 会创建额外 worker，task migration/work stealing
默认启用。实验分别固定另一端为 1，只改变 一端 executor 数：

```text
client matrix: client 1/2/4/8 -> server 1
server matrix: client 1       -> server 1/2/4/8
```

每项为 10 秒、200 VU、每轮新 target、轮间等待 15 秒。第一轮按 1→8，第二轮 反序执行，以降低 TIME_WAIT 和顺序漂移对档位排名的影响。两端仍使用
numeric-IP fast-path 和 32B server message buffer。

### 17.2 Client executor 结果

| executors | 第一轮 succeeded | 反序轮 succeeded | 两轮中位数 | 相对 1 executor |
|----------:|-----------------:|-----------------:|-----------:|----------------:|
|         1 |          341,614 |          257,474 |  299,544.0 |        baseline |
|         2 |          286,296 |          123,145 |  204,720.5 |         -31.66% |
|         4 |          293,395 |          211,676 |  252,535.5 |         -15.69% |
|         8 |          256,568 |          181,830 |  219,199.0 |         -26.82% |

绝对吞吐受持续短连接造成的内核状态影响很大，但正序和反序中 1 executor 都高于 所有多 executor 档位。2/4/8 之间没有单调扩展关系。

### 17.3 Server executor 结果

| executors | 第一轮 succeeded | 反序轮 succeeded | 两轮中位数 | 相对 1 executor |
|----------:|-----------------:|-----------------:|-----------:|----------------:|
|         1 |          339,300 |          269,918 |  304,609.0 |        baseline |
|         2 |          307,181 |          246,958 |  277,069.5 |          -9.04% |
|         4 |          297,100 |          285,777 |  291,438.5 |          -4.32% |
|         8 |          225,001 |          214,736 |  219,868.5 |         -27.82% |

server 4 executor 在个别短样本中可接近或超过 1，但两轮 10 秒结果没有稳定收益； 8 executor 明显更差。第一轮 server=2 和
server=8 分别出现 6,490 和 22,049 个 失败事务，反序轮没有重复同量级失败，因此不能把这些失败严格归因于 executor
数量，但它们至少说明该配置在短连接压力下不更稳定。

### 17.4 CPU 与调度证据

5 秒 profiling run 使用 `/usr/bin/time -l`：

| 改变量   | 进程   | user+system CPU | involuntary context switches |
|:---------|:-------|----------------:|-----------------------------:|
| client=1 | client |          4.23 s |                       56,647 |
| client=4 | client |          8.54 s |                    1,012,967 |
| server=1 | target |          2.68 s |                      179,589 |
| server=4 | target |          7.02 s |                    1,039,076 |

这些 profiling run 的吞吐分别仍在约 31.8k-35.0k/s 区间，但 4 executor 消耗约 2-2.6 倍 CPU 时间，并把非自愿上下文切换提高到约一百万次。说明额外
executor 确实在工作，却主要增加了 task migration、跨线程 wake、多个 event loop 和内核 调度成本，而没有形成稳定的有效并行吞吐。

### 17.5 结论

原假设“35k 平台主要因为两端各只有一个 executor，增加到 CPU 数即可扩展”被 当前实验否定：

1. client 多 executor 明显退化，server 多 executor 也无稳定收益；
2. 当前 workload 是极短的 connect/upgrade/echo/close 任务，单任务计算很少， migration 和跨线程 I/O 唤醒成本高于并行收益；
3. 最终源码保持 client=1、server=1，不保留实验配置；
4. 该结论只适用于同机 loopback 和当前 zio scheduler。跨机器、长连接或计算密集 handler 仍需独立测试；
5. 若要利用多核，更值得测试独立 server process/shard（各自单 executor），而不是 在一个 runtime 内直接增加 executors。

## 18. 实验 4：明文 transport 是否应拆除 TLS-sized state

### 18.1 假设与实现变体

统一 `TlsTransport.State` 内嵌四个 `TlsClient.min_buffer_len` 数组，合计约 66.5KiB。明文连接实际只使用其中两个作为 socket
reader/writer buffer，另外两个 TLS plaintext buffer 未使用。

最初实现将内部状态拆成 tagged union：

```text
plain -> 16KiB read + 4KiB write
tls   -> 原四个 TLS record buffers + TlsClient
```

公共 `TlsConnector.RawConnection`、pinned transport contract、pool 和 HTTP/WS API 均不改变。回归测试先以缺少 `PlainState`
编译失败（RED），实现后 Talon 完整测试 通过（GREEN）。

审计后发现最初变体同时改变了两个变量：移除未使用 TLS buffers，并缩小明文正在 使用的 buffers。因此又构建中间变体，只拆状态但保持两个活动
buffer 均为原来的 16,645B：

```text
U: unified，原四 buffer 状态
M: split，活动 buffer 尺寸不变，只移除两个未使用 buffer
S: split，活动 buffer 缩小为 16KiB + 4KiB
```

### 18.2 1 VU 结果

U 与 S 各 6 个交替样本：

| 指标                   | U unified | S split-small |   变化 |
|:-----------------------|----------:|--------------:|-------:|
| 成功 sessions/s 中位数 |   6,925.5 |       6,892.5 | -0.48% |

单连接下没有吞吐收益。原因是数组初始化为 `undefined`，分配不会 memset 全部 66.5KiB；未触碰页面的成本远低于按结构体名义大小推断的成本。

### 18.3 200 VU 结果

U 与 S 各 5 个 10 秒样本的汇总：

| 指标                   |    U unified | S split-small |    变化 |
|:-----------------------|-------------:|--------------:|--------:|
| 成功 sessions/s 中位数 |      328,646 |       322,519 |  -1.86% |
| 成功 sessions/s 平均数 |    327,314.4 |     324,302.2 |  -0.92% |
| p50 中位数             |     5,248 us |      5,376 us |  +2.44% |
| p99 中位数             |    13,440 us |     18,944 us | +40.95% |
| client max RSS 中位数  | 34,537,472 B |  31,932,416 B |  -7.54% |

S 节省约 2.6MiB 进程 RSS，但没有吞吐收益，并出现不能忽略的 p99 恶化。短连接 p99 本身噪声较大，因此又进行了同时包含 U/M/S
的两轮反序对照：

| 变体 | succeeded（两轮） | p99 us（两轮）  | max RSS B（两轮）       |
|:-----|:------------------|:----------------|:------------------------|
| U    | 344,232 / 311,569 | 14,336 / 13,824 | 38,666,240 / 34,668,544 |
| M    | 334,178 / 318,057 | 16,384 / 13,824 | 36,225,024 / 34,095,104 |
| S    | 350,518 / 338,704 | 15,104 / 19,200 | 32,112,640 / 32,096,256 |

M 证明仅移除两个未使用 buffer 的 RSS 收益很小且无吞吐收益；S 的内存收益更大， 但它来自缩小活动 buffer，而不是只移除 TLS
state，并伴随尾延迟风险。CPU 时间在 三个变体间没有稳定改善。

### 18.4 结论与处置

1. “明文连接每轮实际写满/触碰 66.5KiB TLS buffers”这一隐含假设不成立；
2. 统一 state 的名义大小不是当前 35k 平台的主要成本；
3. tagged union 增加每个 I/O 方法的分支和维护复杂度，而观测收益仅是小幅 RSS；
4. 缩小活动 buffer 应作为独立的 buffer-size/尾延迟实验，不能混入 TLS state 拆分；
5. 本实验变更全部撤回，不保留代码。最终 Talon 测试通过。

## 19. 实验 5：独立 server process sharding

### 19.1 假设与对照设计

实验 3 表明单 runtime 内增加 executor 会产生大量调度开销。独立进程 sharding 可以让每个 server 保持高效的单
executor，同时拥有独立 listener、accept loop、 event loop、allocator 和任务队列。

构建两个仅端口不同的 ReleaseFast target：19091 和 19093。每个 case 都使用两个 独立 client 进程、每个 100 VU、运行 10 秒，总
load 始终为 200 VU：

```text
single: client A --100 VU--> target 19091 <--100 VU-- client B
dual:   client A --100 VU--> target 19091
        client B --100 VU--> target 19093
```

这样 client 进程数、总 VU、payload 和 wire semantics 完全一致，唯一变量是两个 client 是否共享同一个 server process。每个
case 使用全新 target，轮间等待 15 秒，顺序为 single/dual/dual/single/single/dual。

### 19.2 结果

| 样本 | 模式   | aggregate succeeded | aggregate failed | canceled | aggregate sessions/s | client p99 us   |
|-----:|:-------|--------------------:|-----------------:|---------:|---------------------:|:----------------|
|    1 | single |             275,830 |               78 |      121 |             27,590.8 | 19,456 / 19,456 |
|    2 | dual   |             322,352 |               59 |      133 |             32,241.1 | 14,336 / 14,464 |
|    3 | dual   |             308,707 |               48 |      146 |             30,875.5 | 20,224 / 20,224 |
|    4 | single |             298,281 |               70 |      129 |             29,835.1 | 16,384 / 16,384 |
|    5 | single |             283,214 |               49 |      147 |             28,326.3 | 29,696 / 28,928 |
|    6 | dual   |             309,253 |               92 |      107 |             30,934.5 | 19,200 / 18,944 |

| 指标                       | single shard | dual shard |   变化 |
|:---------------------------|-------------:|-----------:|-------:|
| aggregate succeeded 中位数 |      283,214 |    309,253 | +9.19% |
| aggregate succeeded 平均数 |    285,775.0 |  313,437.3 | +9.68% |

三个 dual 样本全部高于三个 single 样本。两种模式的失败/取消量级相近，收益不是 通过放弃事务获得。由于两个独立 client
的直方图不能直接合并，表中保留各自 p99， 不伪造 aggregate percentile。

### 19.3 结论

1. 单 server process 的 accept loop/event loop 确实占用一部分容量；独立 sharding 能得到稳定但有限的约 9%-10% aggregate
   收益；
2. 若单 server 是主导瓶颈，两个 shard 应接近大幅甚至近线性扩展；实测远非如此；
3. 两个 client 和两个 server 仍共享同一台机器的 loopback TCP、临时端口、 TIME_WAIT、内核锁和 CPU 调度，这些共享路径更接近当前主导限制；
4. server sharding 比单 runtime 多 executor 更有效，但收益不足以说明应该立即 引入生产多进程架构；
5. 本实验只临时构建第二端口二进制，源码仍保持单 target 19091。下一步严格归因 应是跨机器矩阵；在当前机器内还可先验证 backlog
   和关闭语义等局部假设。

## 20. 实验 6：listener backlog 128 vs 请求 4096

### 20.1 前置事实

当前 target 使用 Talon 默认 `.kernel_backlog = 128`。本机只读系统配置为：

```text
kern.ipc.somaxconn = 128
```

macOS 会将 `listen(fd, backlog)` 请求截断到系统上限，因此应用传 1024 或 4096 不会在当前环境形成更大的有效 accept
queue。实验仍构建一个请求 4096 的 target， 与默认 128 交替 A/B，以确认应用参数本身没有隐藏收益。

### 20.2 结果

| 样本 | requested backlog | succeeded | failed | canceled | sessions/s | p50 us | p99 us |
|-----:|------------------:|----------:|-------:|---------:|-----------:|-------:|-------:|
|    1 |               128 |   322,712 |     49 |       77 |   32,276.1 |  5,312 | 19,456 |
|    2 |              4096 |   274,812 | 14,965 |       97 |   28,977.7 |  6,464 | 15,488 |
|    3 |              4096 |   326,334 |     51 |       76 |   32,638.5 |  5,248 | 25,856 |
|    4 |               128 |   300,609 |     98 |       60 |   30,070.7 |  5,760 | 16,128 |
|    5 |               128 |   276,558 |     53 |      138 |   27,661.1 |  6,336 | 22,528 |
|    6 |              4096 |   296,837 |     53 |       70 |   29,689.0 |  5,824 | 20,736 |

| 指标             | requested 128 | requested 4096 |   变化 |
|:-----------------|--------------:|---------------:|-------:|
| succeeded 中位数 |       300,609 |        296,837 | -1.25% |
| succeeded 平均数 |     299,959.7 |      299,327.7 | -0.21% |

4096 的首轮出现 14,965 个失败，另两轮没有复现，且该配置的有效 kernel queue 仍为 128，因此不能解释为更大 backlog
导致的稳定行为。总体吞吐、p50 和 p99 均无改善。

### 20.3 结论与处置

1. 当前环境里应用 backlog 不是可调的 35k 吞吐杠杆，内核上限已经把两份配置 变成同一有效值；
2. 提高 backlog 本来也只吸收短突发，不提高 accept/handler 的稳态服务率；
3. 源码恢复默认 128，不修改系统 `sysctl`；
4. 真正的 backlog 实验需要在隔离环境提高 `somaxconn`，并采集 listen overflow、 connect latency 和原始 connect
   errno。当前错误归一化仍限制了这项归因。

## 21. 实验 7：graceful close vs 直接 transport close

### 21.1 语义差异

当前 `WebSocketClient.deinit()`：

1. 发送 masked normal close frame 并 flush；
2. 不等待 peer close response；
3. 将连接以不可复用方式销毁并关闭 TCP；
4. 释放 message buffer。

实验临时构建 abrupt 变体，只跳过步骤 1，其他所有清理不变。源码在构建后立即 恢复，因此 abrupt 不是拟议默认行为，只用于量化
close control frame 和 TCP teardown 语义的成本。

### 21.2 1 VU 结果

| 指标                   | graceful（6 样本） | abrupt（6 样本） |    变化 |
|:-----------------------|-------------------:|-----------------:|--------:|
| 成功 sessions/s 中位数 |              7,092 |            7,883 | +11.15% |
| 成功 sessions/s 平均数 |            7,047.5 |          7,907.2 | +12.20% |
| p50 中位数             |             132 us |         124.5 us |  -5.68% |
| p99 中位数             |             254 us |           229 us |  -9.84% |

单连接时，省去 close frame write/flush 及 server 对 close 的 read/echo，确实减少 约 11% 单会话固定成本。注意当前 graceful
client 不等待完整 close handshake RTT， 因此该差值已经只是 best-effort control frame 成本，而非一次额外完整 RTT。

### 21.3 200 VU 结果与临时端口证据

| 样本 | 模式                   | succeeded | failed | attempted sessions/s | p50 us |  p99 us | client system CPU |
|-----:|:-----------------------|----------:|-------:|---------------------:|-------:|--------:|------------------:|
|    1 | graceful               |   323,132 |     58 |             32,319.0 |  5,184 |  36,352 |            7.05 s |
|    2 | abrupt                 |    16,193 | 26,509 |              4,270.2 | 64,512 |  92,160 |            9.73 s |
|    3 | abrupt                 |    16,229 | 29,206 |              4,543.5 | 52,736 | 107,520 |            9.45 s |
|    4 | graceful（受前轮污染） |     8,573 | 28,675 |              3,724.8 | 56,832 | 186,368 |            9.72 s |
|    5 | graceful（恢复）       |   297,342 |     52 |             29,739.4 |  5,376 |  36,864 |            6.77 s |
|    6 | abrupt                 |    16,158 | 18,997 |              3,515.5 | 89,088 | 130,048 |            9.61 s |

本机临时端口为 49152-65535，共 16,384 个。三个 abrupt 样本分别只成功 16,193、16,229、16,158 次，之后大量失败，数值与临时端口范围高度吻合。紧随
abrupt 的 graceful 样本也暂时崩溃，等待端口/TCP 状态衰减后恢复。这不是普通 RPS 噪声，而是 teardown 语义改变导致的客户端临时端口耗尽。

最初错误样本全部被报告归一化成：

```text
protocol: HttpProtocolFailed
```

实验 8 补齐原始 cause 后，同一 3 秒 abrupt 复现成功 16,224 次、失败 8,228 次， 错误明确变为
`code: connect, message: AddressUnavailable`。因此端口耗尽现已获得 直接运行时证据，而不再只依赖成功数与端口范围的间接对应。

### 21.4 结论与处置

1. close frame 在低并发单会话成本中约占 11%，但它不是可以无条件删除的浪费；
2. abrupt close 在高 churn 下改变 TCP 端口回收行为，吞吐下降约一个数量级并产生 大量失败；
3. graceful close 是当前 workload 语义和稳定性的一部分，最终代码保持不变；
4. 后续 benchmark 必须明确报告 graceful/abrupt，不能把两者数字横向比较；
5. 原始 connect cause 可观测性已在实验 8 完成。

## 22. 实验 8：保留 connect 原始 cause

### 22.1 问题与约束

Swoop 对外使用稳定错误集合，例如 `HttpConnectFailed`，便于场景代码和 metrics 分类。但 `mapRequestError` 立即丢弃底层错误名，导致报告只能显示：

```json
{
  "code": "protocol",
  "message": "HttpProtocolFailed"
}
```

这既把 `AddressUnavailable` 错分为 protocol，也无法区分 connection refused、 network unreachable、端口耗尽或系统网络资源不足。

实现保持场景返回值不变：调用者仍收到 `HttpConnectFailed`。每个 VU 私有 HTTP client 只额外保存最近一次
`{mapped_error, original_cause}`；transaction catch 时 仅当返回错误与保存的 mapped error 匹配，才把原始 cause 名写入有限错误样本，
随后立即消费。每次 transaction 和 request 开始时都会清空旧 cause，避免跨请求 误归因。该状态是 per-VU，不使用 thread-local，因此
task migration 不会串线。

同时将以下 zio connect errors 稳定归入 `HttpConnectFailed` / metrics `connect`：

```text
ConnectionRefused
NetworkUnreachable
NetworkDown
AddressInUse
AddressUnavailable
AddressFamilyUnsupported
AccessDenied
SystemResources
```

### 22.2 RED/GREEN 与故障注入

RED：现有 WebSocket reconnect exhaustion 测试增加断言，要求错误样本 message 为
`ConnectionRefused`；修改前实际得到 `HttpConnectFailed`，测试失败。

GREEN：实现 cause 捕获后，过滤后的 reconnect 测试和 HTTP error mapping 测试均 通过，稳定返回错误仍为 `HttpConnectFailed`
，metrics code 仍为 `connect`，message 变为 `ConnectionRefused`。

真实端口耗尽复现：使用只为诊断构建的 abrupt-close client，200 VU、3 秒：

```text
requests    24,452
succeeded   16,224
failed       8,228
errors      connect / AddressUnavailable
```

16,224 再次逼近 16,384 个临时端口，并且底层 cause 明确为
`AddressUnavailable`，直接确认 client ephemeral port exhaustion。

### 22.3 结论

1. abrupt-close 高并发崩溃的直接原因是客户端本地地址/临时端口不可用；
2. 之前把这类错误记为 protocol 是可观测性缺陷，现已修复；
3. 稳定 API 错误集合不需要为每个 OS errno 膨胀，报告仍能保留有诊断价值的 cause；
4. cause 目前只覆盖通过 Swoop HTTP adapter 发起的请求/WS 建连；response body 和 TCP adapter 的底层 cause 仍是后续覆盖范围；
5. 最终保留该实现与回归测试，abrupt-close 诊断二进制不属于源码行为。

## 23. 实验 9：HTTP keep-alive vs HTTP close vs WS session churn

### 23.1 公平对照

原 HTTP benchmark 每个 VU 使用连接池复用 HTTP/1.1 keep-alive。临时构建 HTTP-close 变体，每轮设置 `keep_alive=false`，发送
`Connection: close`，完整 读取响应后销毁连接。源码随后恢复 keep-alive。

三种 200 VU、10 秒 workload：

```text
HTTP-K: 长连接上的 GET + response
HTTP-C: TCP connect + GET + response + close
WS:     TCP connect + Upgrade + 32B echo + graceful close
```

第一轮采用三轮轮换顺序；由于 HTTP-C 某轮污染后续结果，又对 HTTP-C/WS 追加 30 秒（2×本机 MSL）间隔的对照。

### 23.2 Keep-alive 与短连接量级

未受前轮污染的 HTTP keep-alive 样本：

| 样本 | succeeded | failed | successful req/s | p50 us | p99 us |
|-----:|----------:|-------:|-----------------:|-------:|-------:|
|  HK1 | 2,592,310 |     57 |        259,231.0 |    704 |  1,936 |
|  HK3 | 2,614,174 |     78 |        261,417.4 |    736 |  1,184 |

中间 HK2 紧随一个大量失败的 HTTP-C 样本，只得到 1,213,869 success 和 10,058 fail，判为跨轮端口/TCP 状态污染，不用于
keep-alive 基线。

HTTP keep-alive 有效均值约 260.3k req/s。HTTP-C 和 WS 则都在 30k/s 左右，约 8 倍差距与用户最初观察的 280k vs 35k 基本一致。

### 23.3 HTTP-close 与 WS 直接对照

30 秒间隔的追加样本：

| workload | 样本 | succeeded | failed | successful transactions/s | p50 us | p99 us |
|:---------|:-----|----------:|-------:|--------------------------:|-------:|-------:|
| HTTP-C   | CX1  |   371,057 |    118 |                  37,105.7 |  4,672 |  9,984 |
| WS       | WX1  |   326,044 |     63 |                  32,604.4 |  5,120 | 29,440 |
| WS       | WX2  |   340,507 |     65 |                  34,050.7 |  5,184 | 16,640 |
| HTTP-C   | CX2  |   271,742 |    598 |                  27,174.2 |  5,504 | 46,080 |
| HTTP-C   | CX3  |   264,890 | 20,181 |                  26,489.0 |  4,992 | 40,960 |
| WS       | WX3  |   315,707 |     62 |                  31,570.7 |  5,504 | 14,976 |

CX3 有 20,181 个失败，不能作为健康吞吐样本。两个健康 HTTP-C 样本跨 27.2k-37.1k/s，三个 WS 样本跨 31.6k-34.1k/s，区间重叠。WS
反而在这组持续 churn 中失败更少、更稳定；不能从这些数据声称 HTTP-C 或 WS 协议处理谁更快。

### 23.4 结论

1. 280k vs 35k 的主要解释是 keep-alive 复用 TCP 连接，而不是 HTTP 编码比 WS framing 快 8 倍；
2. 一旦 HTTP 也强制每轮建连/关闭，其吞吐与 WS 完整 session churn 落入同一量级；
3. HTTP-C 也会受到临时端口、TIME_WAIT 和跨轮污染，进一步证明 shared TCP lifecycle 是主导因素；
4. 当前 35k 应报告为 WS sessions/s，不能代表长期连接的 messages/s；
5. HTTP benchmark 源码保持 keep-alive；HTTP-close 只作为独立诊断 workload。

## 24. 实验 10：长期连接 WS message throughput

### 24.1 新增基准与语义

新增永久基准二进制：

```sh
./zig-out/bin/swoop-client-ws-message \
  --duration-ms 10000 --warmup-ms 1000 --vus 200 \
  ws://127.0.0.1:19091/
```

它只接受 closed-VU 模型。每个 VU 在一个 stage 开始时建立一次 WebSocket，随后 重复执行：

```text
send 32B masked binary frame
-> receive one echo message
-> validate payload
-> record ws.message_round_trip
```

建连和 Upgrade 位于 transaction 外部，因此 summary 的 `requests` 和 `rps` 单位 是 messages/messages/s，而不是
sessions/s。每条连接至多一个 in-flight message， 不使用 pipelining。stage 结束时，正在等待的每个 VU 会留下一个 `Canceled`样本，
然后执行 graceful close；这是边界取消，不计入 failed。

共享 CLI 增加了 workload load-model 能力声明：现有 HTTP/WS churn/TCP 仍支持 open-rate 和 closed-VU，新 message workload 拒绝
`--rate`。构建系统现在安装七个 benchmark executable，并把新入口的单元测试纳入 `zig build test`。

### 24.2 运行时语义验证

2 VU、2 秒短测：

```text
transaction  ws.message_round_trip
succeeded    86,737
failed       0
canceled     2
rps          43,368.5 messages/s
p50/p99      45 / 60 us
```

200 VU、10 秒样本：

```text
succeeded    2,899,049
failed       0
canceled     200
rps          289,904.9 messages/s
p50/p99      656 / 1,344 us
```

运行中 `netstat` 只看到 400 个 ESTABLISHED endpoint，即 200 条 TCP/WebSocket 连接；同一轮完成约 290
万条消息。这直接证明基准没有在每条消息后重连。warmup 与 measured 各自创建约 VU 数量的 Session，未跨 stage 复用。

### 24.3 VU 阶梯与环境漂移

首次按 1/10/25/50/100/200 VU 递增、每档三轮连续满载，得到以下中位数：

|  VU | messages/s 中位数 | p50 us 中位数 | p99 us 中位数 |
|----:|------------------:|--------------:|--------------:|
|   1 |            21,583 |            45 |            58 |
|  10 |           257,050 |            37 |            73 |
|  25 |           271,372 |            88 |           158 |
|  50 |           228,784 |           212 |           336 |
| 100 |           190,272 |           512 |           960 |
| 200 |           164,477 |         1,152 |         2,592 |

不能把这张表直接解释为“50 VU 后容量下降”，因为 VU 和实验时间同时递增。 逆序 200/100/50/25/10/1 后，开头两档立即得到 290.5k
和 286.1k；固定 200 VU 连续八轮又从 299.4k 漂移至 201.7k，中间有明显回弹。target RSS 固定约 8.7-9.3 MiB，轮间只剩 LISTEN
socket，没有残留 ESTABLISHED。

连续满载后立即重启 target 并没有稳定恢复，反而曾得到 119.0k；因此不能把漂移 归因为已证实的 server task/session 泄漏。当前机器是有
WindowServer、终端、IDE、 远控等后台负载的交互式 Apple M3，长时间本机双端压测还会混入调度、频率和热状态。
`pmset -g therm` 无 warning 只说明未达到告警阈值，不证明 CPU 频率恒定。

结论是：此环境足以判断数量级和协议语义，但不适合用连续顺序实验给出精确扩展 曲线。正式容量基线应使用空闲、固定电源策略的隔离机器，随机化实验顺序，每轮
加入冷却窗口，并报告频率/温度、整机 CPU 和置信区间。

### 24.4 与 HTTP keep-alive 的同窗对照

为排除跨时间引用旧 HTTP 数据，在相同整机状态下按 HTTP-K/WS-M 交替执行三轮， 均为 200 VU、1 秒 warmup、5 秒 measured：

|   轮次 | HTTP keep-alive req/s | failed | persistent WS msg/s | failed |
|-------:|----------------------:|-------:|--------------------:|-------:|
|      1 |             281,139.0 |     76 |           293,086.6 |      0 |
|      2 |             270,751.6 |    102 |           286,239.4 |      0 |
|      3 |             259,245.8 |     92 |           269,318.8 |      0 |
| 中位数 |             270,751.6 |      - |           286,239.4 |      - |

persistent WS 中位数比 HTTP keep-alive 高 5.72%，但在当前漂移环境下不应把这 5.72% 解读为 WS 的稳定优势。可靠结论是两者重叠在同一个约
270k-290k/s 数量级， 相对于约 32k-35k/s 的 WS session churn 提升约 8-9 倍。

### 24.5 CPU 与调用栈证据

200 VU 稳定运行时，client/target 分别约占 89%/87% CPU，接近各自一个 executor 核。macOS `sample` 同时采样两端：

- client 活跃栈集中在 `sendto`、`recvfrom`、kqueue completion 和
  `ws_message.Scenario.run`；
- target handler 活跃栈集中在 socket `sendto`/`recvfrom`，executor 其余样本在
  `kevent` 等待；
- 没有发现 JSON 报告、payload compare、SHA-1、Upgrade 或 WS frame parser 成为 长连接 steady-state 显著热点。

32B lockstep echo 每条消息至少经历 client send、server receive、server send、 client receive 以及两端 event-loop
唤醒。当前瓶颈更接近两端单 executor 上的短 socket I/O/kqueue 往返，而不是连接池、临时端口或 WS 编解码。要继续提高单机
messages/s，下一项有价值的独立变量是批量/流水线消息语义，或将 client 与 server 拆到不同机器；它们测量的合同不同，不能与
lockstep RTT 数字混为一谈。

### 24.6 实验 10 最终结论

1. WebSocket 可以并且已经实现连接复用：每 VU 每 stage 一条长期 Session；
2. 原 35k 是完整 session churn 的吞吐，不是 WS message throughput；
3. 复用连接后实测约 270k-290k messages/s，与 HTTP keep-alive 约 260k-281k req/s 同量级，原始约 8 倍差距消失；
4. 短连接模式的主瓶颈仍是 TCP/Upgrade/close 生命周期和共享内核路径；长连接 lockstep 模式的热点转为每消息 socket
   syscall、kqueue 唤醒和单 executor；
5. 新 benchmark 与帮助文档、load-model 校验和构建测试均保留在源码中。

## 25. 实验 11：lockstep vs depth=8 message pipeline

### 25.1 假设与实验语义

实验 10 的调用栈显示 steady-state 热路径主要是 socket send/recv 与 kqueue。 为了验证 lockstep 的“每发一条就等待一条”是否放大
event-loop 往返，临时将同一 message client 改成固定 depth=8：

```text
send message x 8
-> receive and validate echo x 8
-> record one batch transaction
```

连接数、VU、payload、target 和 graceful close 均不变。Talon 当前每次
`writeBinary` 都会 flush，因此 depth=8 仍执行 8 次逐帧发送；它不是一个把八帧 合成一次 write 的批量 API。报告单位是
batches/s，实际 messages/s 为 batch RPS 乘 8。batch latency 也不能冒充单消息 RTT。

采用 A/B/A 顺序，每档均为 1 秒 warmup、5 秒 measured：

| VU | lockstep A msg/s | pipeline-8 msg/s | lockstep A2 msg/s | pipeline 对两侧 A 均值 |
|---:|-----------------:|-----------------:|------------------:|-----------------------:|
|  1 |         21,409.6 |         46,953.6 |          21,503.8 |                +118.8% |
| 10 |        256,995.6 |        359,716.8 |         250,428.4 |                 +41.8% |
| 25 |        237,677.0 |        375,833.6 |         265,673.6 |                 +49.3% |

所有样本均为 0 failed。pipeline-8 的 batch p50/p99 分别为：1 VU 162/236 us、 10 VU 204/600 us、25 VU 504/1,088 us。它们表示 8
条消息整批完成时间。

### 25.2 结论与处置

1. A/B/A 两侧 lockstep 基线接近，pipeline 的 42%-119% 收益不是单向环境漂移；
2. 1 VU 提升最大，证明单连接 lockstep 首先受 echo RTT 和 event-loop 唤醒约束；
3. 10/25 VU 下仍提升约 42%-49%，说明即使多连接已提供并发，连续处理已缓冲 frame 仍能摊薄调度/接收路径成本；
4. 由于逐帧 flush 仍存在，本实验没有证明减少 send syscall 的收益；它证明的是 多 in-flight message 和减少严格
   request/response 交替等待的收益；
5. pipeline 改变了延迟、背压、错误归属和应用关联语义，不能替换默认 lockstep workload，也不能把 batch p99 当单消息 p99；
6. 临时 pipeline 源码已恢复，最终 `swoop-client-ws-message` 仍保持一个 in-flight message。若产品需要最大吞吐模式，应另建显式
   workload，并增加 message ID、 有界窗口、独立 sender/receiver、背压和 per-message latency 关联。

实验 11 进一步收窄了长期连接瓶颈：约 270k-290k messages/s 不是 WS framing 的 硬上限，而是当前 lockstep 合同下
socket/kqueue 往返与单 executor 调度的结果； 只改变 in-flight 深度，当前机器已观察到约 376k messages/s。
