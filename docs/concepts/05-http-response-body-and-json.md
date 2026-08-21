# HTTP、响应体与 JSON

HTTP 适配层位于 [src/http.zig](../../src/http.zig)。每个 `Vu` 从共享 `Environment` 创建自己的 `TlsClient`；系统根证书在一次运行开始前加载一次，随后只读共享。`http` 使用明文连接，`https` 使用 TLS 与主机名验证。

## 连接复用与压测语义

客户端底层可复用 HTTP/1.1 keep-alive 连接，但压测模式禁用重定向和透明重试。原因是重定向可能把流量带向未批准目标，重试会掩盖一次尝试的失败并改变实际负载。需要测重试策略时，应把它作为场景中显式、可计量的业务行为。

使用 `get`/`post` 时传入已解析的 origin 与 request target；使用 `getUrl`/`postUrl` 时由适配层解析 URL。失败会被规范化为 DNS、connect、TLS、timeout、protocol 或 resource limit 等错误，以供 `Vu.transaction` 分类。

## 响应的单次消费规则

`Response` 拥有底层响应体。你必须选择以下之一，并最终 `deinit()` 响应：

- `finish()`：丢弃/完成消费主体并返回读到的字节数，适合只检查状态或头。
- `readBody(max_decoded_bytes)`：把受上限保护的主体读到 `OwnedBody`，用于 body 检查。
- `vu.json.read(&response)`：读取受默认上限保护的主体并解析为 `json.Document`。

主体只能消费一次。`readBody`、JSON 读取或 `finish` 之后再次消费会得到 `ResponseBodyAlreadyConsumed`。这是刻意的资源和语义边界：它避免无意重复读流，也让场景显式决定需要缓存多少响应。

`OwnedBody` 由其自己的 allocator 拥有，必须 `deinit()`。所有检查主体的硬上限是 1 MiB；JSON 默认 64 KiB。超过上限是 `HttpResourceLimit`，不能被当成普通业务响应继续解析。

## 检查与 JSON 路径

先对状态、头或 body 使用 `vu.check`；检查失败要放在事务中才能计入事务错误。JSON 使用拥有型 `Document`，因此 response 释放后字段仍可读取，但 `Document.deinit()` 后从它借出的字符串也失效。

路径不是字符串 JSONPath，而是强类型段数组：

```zig
const token = try document.string(&.{
    .{ .field = "data" },
    .{ .field = "token" },
});
```

字段不存在返回 `MissingJsonPath`；路径经过了错误的 JSON 类型、或最终类型不符，返回 `UnexpectedJsonType`；无效 JSON 返回 `InvalidJson`。这种区分可帮助判断是业务合同变化还是网络/协议故障。
