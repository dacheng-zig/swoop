# WebSocket 与 raw TCP

HTTP 请求天然有一次请求和一次响应的边界；WebSocket 和 TCP 都是连接生命周期更长的协议，压测时必须先决定要测“建连成本”还是“已连接后的消息成本”。

## WebSocket：有消息边界的会话

[src/ws.zig](../../src/ws.zig) 提供 `connect`、`sendText`、`sendBinary`、`receive`、`receiveOptional`、`ping`、`close` 和 `reconnect`。`Session` 由场景持有，不会放回 HTTP 连接池。

- `receive` 在对端正常关闭时返回 `WsRemoteClosed`；`receiveOptional` 则返回 `null`。选哪一个取决于关闭是否是预期协议事件。
- 会话生命周期会统计连接、消息和 payload 字节。`deinit()` 负责关闭并退休连接，应使用 `defer` 保证执行。
- `ReconnectPolicy` 使用有上限的尝试次数与指数退避。重连只替换会话，**不会自动重放**上一次业务消息；重放是否安全取决于应用的幂等性，必须由场景明确决定。
- `max_message_size` 与 ping 数据长度有硬上限，防止异常消息占用无界内存。

一个连接 churn 场景可以把 connect、发送、接收、关闭放在一次事务中；一个持久连接场景应在阶段开始后建连，再将每轮消息 round trip 作为事务。二者的 p99 回答的是不同问题。

## raw TCP：字节流，而非消息协议

[src/tcp.zig](../../src/tcp.zig) 的 `connect` 返回 `Stream`，提供受计量的 `reader()`/`writer()` 和便利方法 `read`、`readAtLeast`、`writeAll`、`flush`、半关闭及超时设置。TCP 自身没有“消息”或“请求-响应”边界；场景必须实现自己的 framing，例如定长、分隔符或长度前缀。

```zig
var stream = try swoop.tcp.connect(vu, .{ .host = "127.0.0.1", .port = 19090 });
defer stream.deinit();
try stream.writeAll(frame);
try stream.flush();
_ = try stream.readAtLeast(reply_buffer, expected_length);
```

reader/writer 会把实际 I/O 字节累加到 TCP 指标。调用框架或 Talon 的 framing 工具时，若它返回 `FrameTooLarge`、`PartialFrame` 或 `InvalidFrame`，应通过 `normalizeReadError`/`normalizeWriteError` 映射为资源或协议错误，避免把协议错误误归为网络失败。

TCP 连接选项包含连接、读、写超时和读写 buffer 大小。连接和缓冲区都受上限约束；对端关闭、超时、DNS/connect、协议错误也被分开报告。raw TCP 当前不提供 TLS：不要把 `tcp://...:443` 自动视为安全 TLS 测试。
