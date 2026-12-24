# Performance notes — lessons from [Lighting](https://github.com/jiacai2050/lighting)

Lighting is a Zig 0.17 HTTP framework that reaches hundreds of thousands of
QPS on keep-alive microbenchmarks (`/ping`) with ~7 MB RSS. ZFinal is a
fuller application framework (ORM, CSRF, metrics, WS, …) and deliberately
defaults to **`force_connection_close=true`** until Zig `std.http.Server`
keep-alive is safe (ziglang/zig#25017). This doc records what we **ported**
and what we **intentionally did not**.

## What Lighting does well

| Technique | Effect |
|-----------|--------|
| True HTTP/1.1 keep-alive + pipelining | Avoids TCP handshake per request |
| Connection-scoped arena (`retain_with_limit`) | O(1) free, low fragmentation |
| Zero-copy header parse (slices into conn buf) | No per-header `dupe` |
| 4 KiB stack `ResponseWriter` + `writev` | Zero-heap small responses |
| Absolute header / idle deadlines | Slowloris defense without relative SO_RCVTIMEO |
| Custom HTTP stack (not `std.http.Server`) | Full control of KA / drain |

## What ZFinal adopted (v0.28.8)

1. **Lazy request-header cache** — `getHeader` uses `iterateHeaders` in P1;
   `cacheHeaders()` only runs immediately before body consumption.
2. **Gzip threshold 4 KiB** — `ServerConfig.compress_min_bytes` (was effectively 256).
3. **Stack response headers** — `Context.respondBody` uses `[16]Header` when
   there are no `Set-Cookie`s and ≤16 total headers.
4. **Zero-alloc interceptor chain** — `Router.execute` runs global + route
   interceptors in place (no per-request `InterceptorChain` merge).
5. **8 KiB connection buffers** — matches Lighting’s default read size.

## What ZFinal adopted (v0.28.10 KA-prep + alloc)

6. **Bounded unread-body drain** — `max_drain_body_bytes` (256 KiB); over limit
   → `keep_alive=false` (`keepalive_safety.DrainResult.too_large`).
7. **Absolute header / idle / body deadlines** — `read_header_timeout_ms` (5s),
   `idle_timeout_ms` (120s), absolute `read_timeout_ms` via `TimedIoReader`.
8. **Empty Context HashMaps** — no `ensureTotalCapacity` on init.
9. **`smp_allocator`** in production/blog/blog-single for non-Debug builds.

## Biggest remaining gap (do not flip casually)

```zig
ServerConfig.force_connection_close = true; // production default
```

Lighting’s QPS assumes keep-alive. ZFinal’s blog baseline (~22–25k RPS) is
dominated by connection close. To measure the ceiling:

```bash
# Only after soak tests + body-drain coverage — see doc/reverse_proxy.md
zig build run-blog -Doptimize=ReleaseFast
# ServerConfig / app.setConfig(.{ .force_connection_close = false, ... })
```

Prefer reverse-proxy keep-alive in production until #25017 is fixed.

## What ZFinal adopted (v0.28.11 close-mode hot path)

10. **Skip `registerConn` under `force_connection_close`** — short HTTP no longer
    takes the global `conns_mutex` twice per request; WebSocket still registers
    lazily so SIGTERM can `interruptConnections`. Keep-alive mode still tracks
    every connection from accept.
11. **Example request logging opt-in in Release\*** — blog / blog-single
    `LoggingInterceptor` prints only when `ZF_REQUEST_LOG=1` (Debug stays on).
    Avoids `std.debug.print` global lock tanking bench RPS.

## What ZFinal adopted (v0.28.12+)

12. **`Expect: 100-continue`** — `Context.bodyReader` uses `readerExpectContinue`
    when `head.expect` is set (ReleaseSafe no longer asserts on body read).
13. **Framework `LoggingInterceptor` gated** — same `ZF_REQUEST_LOG` / Debug rule
    as blog examples.
14. **#25017 assert gone on Zig 0.17.1** — documented; KA opt-in via
    `ZF_FORCE_CONNECTION_CLOSE=0` on blog-single; `benchmark/run_ka_soak.sh`.

## What ZFinal adopted (v0.28.17 HTTP concurrency + Sharded Reactor)

15. **`Group.concurrent` + bounded 503 shedding** — replaced `Group.async` in
    `src/core/server.zig` so saturating connections never falls back to
    `groupAsyncEager` and hijacks `acceptLoop`.
16. **16-shard `O(1)` connection registry + `TCP_NODELAY`** — eliminates global
    `conns_mutex` contention and Nagle/delayed-ACK 40ms spikes; last keep-alive
    request (`max_requests_per_conn`) sends `Connection: close` cleanly.
17. **Opt-in sharded `kqueue`/`epoll` Reactor (`ServerConfig.io_mode = .reactor`)** —
    `src/core/reactor.zig` provides `O(cpu_count)` shard threads, optional
    blocking worker pool (`reactor_worker_threads` / `reactor_worker_queue_cap`),
    and seamless WS / SSE / chunked / large-body handoff. See
    [http_concurrency.md](http_concurrency.md) for architecture and `c=50..400`
    `ReleaseSafe` benchmarks.

## Remaining portable wins

| Rank | Technique | Notes |
|------|-----------|-------|
| **E+** | Fully lazy optional HashMaps | Deferred — empty `init` already allocates on first put |
| **F** | Contiguous header buf → 1–2 iovec | Blocked on `std.http.respond` |

### Still gated on KA soak (not on #25017 assert)

- Default `force_connection_close = false`（Lighting QPS 主杠杆；0.17.1 已可试验，现可配合 `io_mode = .reactor`）
- Connection-scoped `ArenaAllocator.reset(.retain_with_limit = 64KiB)`

### Suggested next

1. Idle-machine (loadavg < 5) re-bench close + KA; promote BASELINE section.
2. Expand `run_ka_soak.sh` fuzz corpus; then consider default flip.
3. Write-path iovec probe if profiling shows respond overhead.

## What we did **not** copy

- Full custom HTTP parser / `ResponseWriter` rewrite
- zio / core-pinning / heterogeneous-CPU bench harness
- Replacing the ServeMux decision tree wholesale
- Unconditional per-request Arena for all containers (historical segfault)
- Fragmented zero-copy iovec floods (Lighting themselves abandoned this)

Those are high risk / low ROI relative to allocation + KA policy work above.

## Verify

```bash
zig build test
zig build run-blog -Doptimize=ReleaseSafe
./benchmark/run_ab.sh   # or zig build run-bench
```
