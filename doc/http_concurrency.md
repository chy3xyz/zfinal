# HTTP 并发模型与高并发 Keep-Alive 调优（Threaded vs Sharded Reactor）

本文记录 ZFinal 在 `ReleaseSafe` 高并发 HTTP/1.1 keep-alive（`c >= 50`）场景下尾延迟抬升的根因分析、两阶段改造方案（`Group.concurrent` + 分片 `kqueue`/`epoll` Reactor）、配置建议及实测基线。

## 1. 根因分析（为什么旧实现在 `c >= 50` 尾延迟抬升）

1. **第一层（直接断崖）：`Group.async` 触顶后同步回退劫持 `acceptLoop`**
   - 旧版 `src/core/server.zig` 使用 `std.Io.Threaded.init(..., .{ .async_limit = null })` + `group.async(io, handleConn, ...)`。
   - 在 Zig 0.17.1 `std/Io/Threaded.zig` 中，`async_limit == null` 默认等于 `cpu_count - 1`；扣除 `acceptLoop` 与 `shutdownWatcher` 后仅余 `cpu_count - 3` 个槽位。
   - 一旦活跃 keep-alive 连接数达到 `async_limit`，`group.async` 会直接回退到 `groupAsyncEager` —— **在 `acceptLoop` 线程上同步阻塞执行整个 `handleConn`**（含最长 100 次请求循环与 `idle_timeout_ms = 120s` 的 `posix.poll`），导致 `acceptLoop` 被劫持、后续连接堵在内核 TCP backlog。
2. **第二层（物理上限）：1 连接 = 1 OS 线程**
   - 即使换用 `group.concurrent`，`std.Io.Threaded` + 阻塞 `sockread.TimedIoReader` 仍为每条 keep-alive 连接占用 1 个内核线程。高并发下 OS 线程过度订阅导致调度抖动、`conns_mutex` 锁竞争与 `O(N)` 线性注销，且在 macOS 上受 `kern.num_taskthreads` 限制。
3. **协议与套接字细节**
   - 此前未在 accept 后设置 `TCP_NODELAY`（小响应易触发 Nagle + delayed ACK 40ms 尖峰）。
   - 连接到达 `max_requests_per_conn`（默认 100）时未提前把最后一条请求的响应标记为 `Connection: close`，导致客户端在已关闭连接上重试并触发 `read` error / 重连尾延迟抖动。

## 2. 两阶段解决方案

### 阶段 1：`.threaded` 模式加固（默认，兼容全部场景）

- **连接派发全面改为 `std.Io.Group.concurrent`**：`concurrent_limit` 由 `thread_count`（或 `max_connections`）显式封顶，触顶时返回 `HTTP/1.1 503 Service Unavailable` 并关闭连接，**绝不回退劫持 `acceptLoop`**。
- **16 分片 `O(1)` 连接注册表**：`Server.conn_shards` 替代单一全局 `conns_mutex` + `ArrayList` 线性扫描，消除高并发 keep-alive 注册/注销锁争用。
- **套接字调优 + RFC 9112 优雅断连**：通过原始 `std.c.setsockopt` 开启 `TCP_NODELAY` 与 `SO_KEEPALIVE`；到达 `max_requests_per_conn` 或进入停机排空时提前设置 `request.head.keep_alive = false`。
- **线程栈压缩**：`std.Io.Threaded` 线程栈设为 `2 MiB`（替代 16 MiB 默认值）。

### 阶段 2：`.reactor` 分片事件驱动（`src/core/reactor.zig`）

面向高并发 HTTP/1.1 keep-alive（`c = 50 ~ 10,000+`）的可选事件驱动引擎：

- **跨平台多路复用**：macOS / BSD 使用 `kqueue`，Linux 使用 `epoll`，其它平台自动记录警告并安全回退 `.threaded`。
- **分片架构**：`N` 个分片线程（默认 `@min(@max(cpu_count, 1), 8)`），每分片独占 `Poller`、连接对象池（`free_conns`）与统一 50ms 超时扫描（`read_header_timeout_ms` / `idle_timeout_ms` / `read_timeout_ms` / `write_timeout_ms`）。
- **零侵入适配 ZFinal `Context`**：Reactor 非阻塞收齐完整 HTTP/1.1 请求后，通过 `std.Io.Reader.fixed` + `std.Io.Writer.Allocating.fromArrayList` 复用 `std.http.Server` → `dispatch()`，业务 `handler(ctx)`、拦截器、压缩、metrics、access log **100% 无需改动**。
- **双执行模式**：
  - `reactor_worker_threads = 0`（**inline**）：在分片线程内直接执行 handler，零线程切换，适合纯内存 / 缓存 / 极快查询，p99 最低。
  - `reactor_worker_threads > 0`（**offload**）：将请求卸载到固定大小工作线程池（支持 `reactor_worker_queue_cap` 有界队列 + 503 过载保护），适合包含同步 SQLite / PostgreSQL / MySQL / zent 或外调 HTTP RPC 的业务，防止慢查询阻塞同分片其它长连接。
- **透明协议逃生舱（Handoff）**：遇到 WebSocket `Upgrade`、SSE（`Accept: text/event-stream`）、`Transfer-Encoding: chunked`、`Expect:` 或 body 大于 `reactor_max_inline_body`（默认 1 MiB）时，自动从 poller 摘除、恢复阻塞模式，连同预读字节移交 `group.concurrent` 专用线程处理，优雅停机同样受 `interruptConnections` 纳管。
- **内置安全防线**：
  - **增量接收请求体**：不按声明的 `Content-Length` 预分配大块堆内存，随实际 `recv` 字节增量扩容，杜绝假 `Content-Length` 内存放大 DoS；
  - **绝对写截止时间**：`beginWrite` 一次性设定 wall-clock `write_timeout_ms`，`EAGAIN` 不重置，防 Slow Read 绕过；
  - **无递归公平流水线**：迭代驱动 pipelined 请求，每轮每连接上限 16 条（剩余排入 `deferred_pipeline`），零栈溢出风险；
  - **非阻塞 503 过载拒绝**：`send503AndClose` 单次 `MSG_DONTWAIT` 发送后立即关闭，防 TCP zero-window 卡死 `acceptLoop`；
  - **无分配完成队列 & 安全 handoff**：worker 完成队列采用侵入式单向链表（零分配、零 UAF）；`handoffConn` 预读复制 OOM 时直接关连接，绝不丢失请求前缀；
  - **RFC 9112 请求走私防护**：禁止 header name 冒号前空白，严格纯数字解析 `Content-Length`，同时出现 `Transfer-Encoding` 与 `Content-Length` 直接 400 拒绝。

## 3. 配置方式

```zig
app.setConfig(.{
    .force_connection_close = false, // 启用应用层 HTTP/1.1 keep-alive
    .io_mode = .reactor,             // .threaded（默认）或 .reactor
    .reactor_shards = 0,             // 0 = auto: min(max(cpu, 1), 8)
    .reactor_worker_threads = 0,     // 0 = inline；存在慢 DB/RPC 建议设为 8..32
    .reactor_worker_queue_cap = 0,   // > 0 时队列满直接返 503 背压
    .reactor_max_inline_body = 1024 * 1024, // 超过 1 MiB 自动 handoff
});
```

> **提示**：在非 Debug 构建下务必在 `main` 中使用 `std.heap.smp_allocator`（而非 `init.gpa`），避免全局分配器锁成为 `c >= 50` 时的次生尾延迟放大器。

`examples/hello-world` 与 `examples/blog-single` 已支持通过环境变量快速对比：

```bash
ZF_FORCE_CONNECTION_CLOSE=0 ZF_IO_MODE=reactor ZF_REACTOR_WORKERS=0 ./zig-out/bin/hello
ZF_FORCE_CONNECTION_CLOSE=0 ZF_IO_MODE=reactor ZF_REACTOR_WORKERS=8 ./zig-out/bin/blog
```

## 4. `ReleaseSafe` Keep-Alive 实测对比（`wrk -t4 -d5s --latency`）

测试环境：macOS Darwin (Apple Silicon), Zig **0.17.1**, `ReleaseSafe` + `smp_allocator`, `force_connection_close = false`（测试期间整机 loadavg ≈ 21，高负载机器，绝对 RPS 在空闲机上更高，横向对比结论稳定）。

### 纯内存接口：`hello` (`GET /hello`)

| 并发 `c` | 模式 | RPS | p50 | p99 | Max | Socket errors |
|---:|---|---:|---:|---:|---:|---:|
| 50 | `.threaded` (阶段 1) | 57,557 | 0.76ms | 2.12ms | 12.18ms | 0 |
| 50 | **`.reactor` inline** | **61,653** | **0.71ms** | **1.60ms** | **6.30ms** | **0** |
| 100 | `.threaded` (阶段 1) | 57,891 | 1.61ms | 3.53ms | 10.61ms | 0 |
| 100 | **`.reactor` inline** | **61,063** | **1.50ms** | **3.02ms** | **8.96ms** | **0** |
| 200 | `.threaded` (阶段 1) | 57,967 | 3.24ms | 6.72ms | 69.26ms | 0 |
| 200 | **`.reactor` inline** | **61,996** | **3.06ms** | **4.69ms** | **11.71ms** | **0** |
| 400 | `.threaded` (阶段 1) | 57,454 | 6.59ms | 10.10ms | 23.25ms | 0 |
| 400 | **`.reactor` inline** | **60,749** | **6.27ms** | **9.28ms** | **15.48ms** | **0** |

### SQLite 业务接口：`blog-single` (`GET /api/posts`)

| 并发 `c` | 模式 | RPS | p50 | p99 | Max | Socket errors |
|---:|---|---:|---:|---:|---:|---:|
| 50 | `.threaded` (阶段 1) | 54,598 | 0.77ms | 12.55ms | 54.37ms | 0 |
| 50 | **`.reactor` inline** | **57,874** | **0.76ms** | **2.18ms** | **11.16ms** | **0** |
| 50 | `.reactor` workers=8 | 51,441 | 0.82ms | 5.19ms | 52.52ms | 0 |
| 100 | `.threaded` (阶段 1) | 49,913 | 1.62ms | 17.95ms | 101.92ms | 0 |
| 100 | `.reactor` inline | **56,771** | **1.57ms** | 7.71ms | 45.99ms | **0** |
| 100 | **`.reactor` workers=8** | 55,653 | 1.65ms | **4.51ms** | **34.55ms** | **0** |
| 200 | `.threaded` (阶段 1) | 53,947 | 3.35ms | 8.70ms | 33.59ms | 31 |
| 200 | `.reactor` inline | 53,941 | **3.25ms** | 9.00ms | 22.63ms | **0** |
| 200 | **`.reactor` workers=8** | **56,686** | 3.31ms | **6.09ms** | **13.45ms** | **0** |
| 400 | `.threaded` (阶段 1) | 53,466 | 6.94ms | 16.43ms | 64.04ms | 0 |
| 400 | **`.reactor` inline** | **56,573** | **6.46ms** | **12.05ms** | **19.67ms** | **0** |
| 400 | `.reactor` workers=8 | 56,088 | 6.72ms | 13.19ms | 30.35ms | **0** |

## 5. 选型建议

| 场景 | 推荐配置 |
|------|----------|
| 反向代理（nginx / Caddy）终止客户端 keep-alive，后端短连接 | 默认 `.threaded` + `force_connection_close = true` |
| 直连高并发 keep-alive（`c >= 50 ~ 10k`），快查询 / 内存 / 缓存 API | `.io_mode = .reactor`, `force_connection_close = false`, `reactor_worker_threads = 0` |
| 直连高并发 keep-alive，含同步阻塞 DB（SQLite / PG / MySQL / zent）或外调 HTTP | `.io_mode = .reactor`, `force_connection_close = false`, `reactor_worker_threads = 8..32`, `reactor_worker_queue_cap = 1024` |
| 以 WebSocket / SSE 流式推送为主 | `.threaded` 或 `.reactor`（`.reactor` 会自动 handoff 给 `group.concurrent` 线程，零改造） |
