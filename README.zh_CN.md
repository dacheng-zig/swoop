# Swoop

[English](README.md) | [简体中文](README.zh_CN.md)

[![Zig 0.17.0+](https://img.shields.io/badge/Zig-0.17.0%2B-f7a41d?logo=zig&logoColor=white)](https://ziglang.org/)
[![zio v0.20.1](https://img.shields.io/badge/zio-v0.20.1-2563eb)](https://github.com/lalinsky/zio)
[![License: MIT](https://img.shields.io/badge/License-MIT-10b981.svg)](LICENSE)

面向 **Zig 0.17+** 的原生、可审计单机压测框架，支持 **HTTP/1.1、HTTPS、WebSocket 与自定义 raw TCP**，直接构建于 [`lalinsky/zio`](https://github.com/lalinsky/zio)（`v0.20.1`）与 Zig 标准库编解码之上，零系统 C 依赖，不嵌入任何脚本虚拟机。

在 Swoop 中，**Zig 本身就是场景语言**：负载计划、有状态业务流、协议断言与通过阈值全部编译进单个原生可执行文件，提供**诚实的开环/闭环负载模型、无锁每 VU HDR 延迟直方图、硬资源上限与可审计结论**。

> **`dacheng-zig` Web 生态定位**：`zio`（协程运行时）→ [`falcon`](https://github.com/dacheng-zig/falcon)（HTTP/1.1 + SSE + WebSocket 服务器）→ [`wing`](https://github.com/dacheng-zig/wing)（Web 框架）/ [`wing-app`](https://github.com/dacheng-zig/wing-app)（服务脚手架），配套 [`kite`](https://github.com/dacheng-zig/kite)（HTTP 客户端）与 **`swoop`**（压测框架）。
> 需要对 HTTP、WebSocket 或自定义 TCP 服务进行高性能、可复现、可接入 CI 门禁的压测时使用 **Swoop**。

---

## 为什么选择 Swoop？

相比内置脚本虚拟机的压测工具或仅面向 HTTP 的微基准程序：

- **原生 Zig 场景，零解释器开销**：支持无状态类型（`type`）与有状态结构体实例（`*T` / 值），无需全局变量；通过可选的 `pub const VuState` 可在跨迭代与兼容相邻阶段（如 `warmup` → `measured`）间保持长连接或每 VU 独占缓冲。
- **诚实的负载模型与饱和检测**：单个计划可顺序组合**闭环虚拟用户**（`closed_vus`）与**开环固定到达率**（`open_rate`，按绝对时间表调度并显式选择 `.drop` 或 `.start_late` 策略）。发生器饱和、迟到启动、丢弃启动与排队延迟均如实记录，并在饱和或证据不完整时将结论判为 `inconclusive`，绝不悄悄失压。
- **协议原生且默认可审计**：内置 HTTP/1.1 & HTTPS（每 VU 无锁 LIFO keep-alive 池、首次 HTTPS/WSS 懒加载系统根证书）、RFC 6455 WebSocket（零分配发送掩码、懒分配有界接收重组、显式 `reconnect`）以及带零拷贝 `swoop.tcp.framing`（`Delimited` / `LengthPrefixed`）的受计量 raw TCP。默认不自动跟随重定向，也不做透明重试。
- **有界遥测与 CI 友好的证据输出**：每 VU 独占无锁 `Shard`、无除法 `1/64` 精度 `HdrHistogram`（按桶上界报告分位数，不乐观偏小）、事务基数上限（`32`）、固定错误样本上限；默认输出类 `wrk` 终端文本，可选固定 schema JSON（`schema_version: 1`，含 SHA-256 配置哈希），阈值失败在写完完整报告后以退出码 `2` 退出。

---

## 快速开始

### 环境要求

- **Zig `0.17.0+`**（`minimum_zig_version = "0.17.0"`，已在 Zig `0.17.1` 上验证）
- **零系统 C 依赖**（唯一外部依赖：`lalinsky/zio v0.20.1`）

### 1. 在项目中引入 `swoop`

```bash
zig fetch --save git+https://github.com/dacheng-zig/swoop#0.1.0
```

在 `build.zig` 中使用 `swoop` 提供的 `addScenario` 构建场景可执行文件（自动注册安装步骤及支持透传参数的 `zig build run-<name>`）：

```zig
const swoop_build = @import("swoop");

const swoop_dep = b.dependency("swoop", .{
    .target = target,
    .optimize = optimize,
});

_ = swoop_build.addScenario(b, .{
    .swoop_module = swoop_dep.module("swoop"),
    .name = "checkout",
    .root_source_file = b.path("scenarios/checkout.zig"),
    .target = target,
    .optimize = optimize,
});
```

> **共享 `zio` 约定**：如果项目同时直接导入 `zio` 与 `swoop`，请将 `zio` 对齐到 `v0.20.1`，并在 `b.dependency("zio", ...)` 中仅传入 `{ .target = target, .optimize = optimize }`，Zig 构建缓存会自动去重为同一份 `zio` 模块实例。

### 2. 最小 HTTP 场景

```zig
const std = @import("std");
const swoop = @import("swoop");

const HealthScenario = struct {
    pub const options: swoop.Options = .{
        .plan = .{ .stages = &.{
            .{ .closed_vus = .{
                .name = "warmup",
                .measurement = .warmup,
                .vus = 32,
                .duration = .fromSeconds(2),
            } },
            .{ .closed_vus = .{
                .name = "steady",
                .vus = 32,
                .duration = .fromSeconds(30),
            } },
        } },
        .thresholds = &.{
            .{ .latency_p99_us = .{ .less_than = 200_000 } },
            .{ .error_rate = .{ .less_than = 0.01 } },
        },
    };

    pub fn run(vu: *swoop.Vu) !void {
        try vu.transaction("health", checkHealth, .{});
    }

    fn checkHealth(vu: *swoop.Vu) !void {
        var response = try vu.http.getUrl("http://127.0.0.1:8080/health");
        defer response.deinit();
        try response.expectStatus(200);
        _ = try response.drain();
    }
};

pub fn main(init: std.process.Init) !u8 {
    return swoop.runMain(HealthScenario, init);
}
```

默认输出类 `wrk` 的终端文本摘要；可通过命令行参数切换固定 schema JSON 或多核 `zio` 调度器：

```bash
zig build run-checkout -Doptimize=ReleaseFast
zig build run-checkout -Doptimize=ReleaseFast -- --format json --executors auto
```

也可以直接构建并运行仓库内置的 HTTP、WebSocket 与 TCP 基准工作负载：

```bash
zig build benchmarks -Doptimize=ReleaseFast
./zig-out/bin/http-server &
./zig-out/bin/swoop-http --rate 1000 --max-vus 64 --duration-ms 10000 http://127.0.0.1:19092/
```

---

## 常见用法

### HTTP 响应体、JSON 校验与 `TransactionScope`

```zig
const OrderReply = struct { id: u64, status: []const u8 };

fn createOrder(vu: *swoop.Vu) !void {
    var scope = vu.begin("orders.create");
    defer scope.deinit();

    const result: anyerror!void = blk: {
        var res = vu.http.requestUrl(.{
            .method = .POST,
            .url = "http://127.0.0.1:8080/api/orders",
            .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
            .body = .{ .bytes = "{\"sku\":\"widget\",\"qty\":1}" },
        }) catch |err| break :blk err;
        defer res.deinit();

        res.expectStatus(201) catch |err| break :blk err;

        // 强类型 JSON 解析（也支持零分配 `res.readBodyInto(buf)` 或动态 `res.readJsonDocument(64 * 1024)`）
        var parsed = res.readJson(OrderReply, swoop.http.default_json_body_bytes) catch |err| break :blk err;
        defer parsed.deinit();
        if (!std.mem.eql(u8, parsed.value().status, "created")) break :blk error.UnexpectedOrderStatus;
        break :blk {};
    };
    try scope.finish(result);
}
```

### 通过 `VuState` 保持长连接 WebSocket 会话

```zig
const WsEcho = struct {
    url: []const u8,
    payload: []const u8,

    pub const VuState = struct {
        session: swoop.ws.Session,

        pub fn init(self: *const WsEcho, vu: *swoop.Vu) !VuState {
            return .{ .session = try vu.connectWs(.{
                .url = self.url,
                .timeouts = .{ .read = .fromSeconds(30) },
                .max_message_size = 64 * 1024,
            }) };
        }

        pub fn deinit(state: *VuState) void {
            state.session.deinit();
        }
    };

    pub fn run(self: *const WsEcho, vu: *swoop.Vu, state: *VuState) !void {
        try vu.transaction("ws.echo", echoOnce, .{ self, &state.session });
    }

    fn echoOnce(self: *const WsEcho, _: *swoop.Vu, session: *swoop.ws.Session) !void {
        try session.sendBinary(self.payload);
        const msg = try session.receive(); // 借用切片，在下一次 receive/deinit 前有效
        switch (msg) {
            .binary => |bytes| if (!std.mem.eql(u8, bytes, self.payload)) return error.UnexpectedBody,
            .text => return error.UnexpectedBody,
        }
    }
};
```

### 受计量 Raw TCP 与内置零拷贝 Framing

```zig
fn pingTcp(vu: *swoop.Vu) !void {
    var stream = try vu.connectTcp(try swoop.tcp.ConnectOptions.fromUrl("tcp://127.0.0.1:19090"));
    defer stream.deinit();

    try stream.writeAll("PING\r\n");
    try stream.flush();

    var lines = swoop.tcp.framing.Delimited(.{
        .delimiter = "\r\n",
        .max_frame = 4096,
    }).init(stream.reader());
    const reply = (try lines.next()) orelse return error.TcpRemoteClosed;
    if (!std.mem.eql(u8, reply, "PONG")) return error.UnexpectedBody;
}
```

---

## 默认配置、可审计性与范围

- **可审计性底线**：
  - HTTP **不自动跟随重定向**，也**不做透明重试**，避免把流量导向未批准目标或掩盖真实失败尝试。
  - 开环阶段明确统计 `planned_starts`、`actual_starts`、`late_starts`、`dropped_starts` 与 `queue_delay` 直方图；发生器饱和或证据不完整时，结论强制为 `inconclusive`。
  - 空观测不会以零值通过阈值；任意阈值失败会在完整报告 flush 后以退出码 **`2`** 退出。
- **硬资源上限（`src/limits.zig`）**：最多 `16` 个阶段、`16` 条阈值、`32` 个不同事务名（单名最长 `64 B`，溢出归入 `__overflow__`）、每分片/总报告最多 `8` 条错误样本、HTTP 响应体检查硬上限 `1 MiB`（JSON 默认 `64 KiB`）、WebSocket 消息硬上限 `1 MiB`（默认 `64 KiB`，最多 `8` 次重连）、TCP 缓冲区上限 `1 MiB`、最长运行时间 `24 h`。
- **平台支持**：在 macOS（`kqueue`）与 Linux（`io_uring` / `epoll`）上测试；POSIX 平台自动采集基于 `getrusage` 的进程 CPU 与峰值 RSS，其他平台字段保持 `null`。
- **非目标**：
  - **仅限单机运行**：不提供分布式发压 agent、集群编排或云控制面。
  - **仅支持 HTTP/1.1、WebSocket 与 raw TCP**：暂未实现 HTTP/2（RFC 9113）与 HTTP/3 / QUIC。
  - **无嵌入式脚本运行时与 GUI**：场景均为编译期检查的原生 Zig 模块。
- **版本约定**：遵循 [Semantic Versioning](https://semver.org/)（`0.x` 次版本可能包含公开 API 精简调整）。

---

## 基准工作负载与文档导航

### 可运行基准工作负载（`bench/`）

使用 `zig build benchmarks -Doptimize=ReleaseFast` 构建全部 7 个可执行文件，详细参数与示例见 [bench/README.md](bench/README.md)。

| 可执行文件 | 角色 | 覆盖场景 |
| --- | --- | --- |
| `swoop-http` / `http-server` | HTTP/1.1 客户端与回环服务端（`:19092`） | 闭环 VU 或开环固定速率 keep-alive GET 压测 |
| `swoop-ws` / `ws-server` | WebSocket 短会话客户端与回显服务端（`:19091`） | 每轮完整 TCP + HTTP Upgrade + 32 B 回显 + Close |
| `swoop-ws-message` | WebSocket 长连接消息客户端 | 基于 `VuState` 的常驻会话（`--vus`），32 B 往返消息压测 |
| `swoop-tcp` / `tcp-server` | Raw TCP 客户端与分帧回显服务端（`:19090`） | 4 字节大端长度前缀 32 B 二进制回显往返 |

### 文档导航

| 文档 | 适用读者 |
| --- | --- |
| [文档总览（English）](docs/README.md) | 所有读者：按受众划分的指南、架构文档、概念教程与基准说明入口 |
| [场景开发与运维指南（English）](docs/guide.md) | 场景作者、性能测试与 CI 运维：`addScenario`、`VuState`、负载模型、协议 API、阈值、JSON v1 schema 与排障 |
| [架构与内部实现（English）](docs/architecture.md) | 维护者与深度评审者：无环模块图、`OpenRatePacer`、`SocketMeter`、`HdrHistogram`/`CompactHistogram` 与内存边界 |
| [概念学习路径（简体中文）](docs/concepts/README.md) | 刚接触压测或首次阅读源码的读者：9 篇循序渐进的压测概念与源码导读 |
| [基准工作负载说明（English）](bench/README.md) | 运行内置 HTTP、WebSocket 与 TCP 压测程序的评估者 |

---

## 开发与测试命令

```bash
zig build test --summary all                     # 运行 src/ 单元测试、tests/ 集成测试与 bench/ CLI 测试
zig build fmt-check                              # 检查 build.zig、src/、tests/ 与 bench/ 代码格式
zig build benchmarks -Doptimize=ReleaseFast      # 构建全部压测客户端与回环服务端
```

---

## 致谢与许可证

直接构建于 [`lalinsky/zio`](https://github.com/lalinsky/zio) 与 Zig 标准库之上。

MIT — Copyright (c) 2026 Dacheng Gao. 详见 [LICENSE](LICENSE)。
