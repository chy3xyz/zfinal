# ZFinal benchmark baseline template

Copy this file (or append a dated section) when recording official numbers.

## Run metadata

| Field | Value |
|-------|--------|
| Date | YYYY-MM-DD |
| Machine | e.g. Apple M3 Pro, 36 GB |
| OS | e.g. macOS 15.x |
| Zig version | `zig version` output |
| Git SHA | `git rev-parse --short HEAD` |
| Optimize | ReleaseSafe / ReleaseFast |
| `force_connection_close` | true / false |
| Reverse proxy | none / nginx (config path) |

## Commands

```bash
# Terminal 1 — server
zig build run-blog -Doptimize=ReleaseSafe

# Terminal 2 — benchmark
./benchmark/run_ab.sh
# or:
zig build run-bench -- http://127.0.0.1:8080/api/posts 10000 50

# sockread / HttpClient isolation micro-bench (no external server)
zig build run-sockread-bench
```

### Sample: sockread micro-bench (local, illustrative)

| Metric | ns/op (approx) | Notes |
|--------|----------------|-------|
| threaded_lifecycle | ~1.8µs | Once per `HttpClient.init` (not per request) |
| warm_read_sockread | ~1.0µs | DONTWAIT/read-first; closer to Io warm path |
| warm_read_io_net_read | ~0.8µs | Io path when it works |
| local_http_reused_io | ~171µs | loopback GET; Client pool (bench server is close) |

Re-run and paste your machine's numbers when changing sockread / HttpClient.

## Results

| Scenario | RPS | Mean ms | p99 ms | Notes |
|----------|-----|---------|--------|-------|
| GET / | | | | |
| GET /api/posts | | | | |
| POST /api/users | | | | |

## Observations

- (optional) nginx vs direct, concurrency sweep, etc.

---

## 2026-09-27 — v0.28.0 full evaluation (Apple M1 Pro 10-core, macOS)

> **Toolchain note (2026-10-04):** re-validated green on released **Zig 0.17.0** (`.zig-version`). The figures below were measured on `0.17.0-dev.2151+2ec5523d5`.

| Field | Value |
|-------|--------|
| Machine | Apple M1 Pro, 10 cores |
| OS | macOS (Darwin 25) |
| Zig version | `0.17.0-dev.2151+2ec5523d5` |
| Git SHA | `0189ee4` (v0.28.0) |
| Optimize | HTTP: ReleaseSafe · micro: ReleaseFast |
| `force_connection_close` | true (documented production posture) |
| Reverse proxy | none |
| Server | blog-single (SQLite) on :8080, threads=10 |
| Load tool | `zbench` (std.http.Client workers) + `ab` |

### HTTP (blog-single)

| Scenario | RPS | avg ms | p50/p95/p99 (ab) | failed |
|----------|-----|--------|-------------------|--------|
| GET / c=64 n=20k | 21,898 | 2.91 | — | 2/20k (client) |
| GET /api/posts c=1 | 6,850 | 0.15 | — | 0 |
| GET /api/posts c=16 | 21,785 | 0.73 | — | 27/20k (client) |
| GET /api/posts c=64 | 22,867 | 2.79 | 2 / 3 / 6 | 0 |
| GET /api/posts c=64 ab -k | 25,105 | 2.55 (0.040 server) | 2 / 3 / 6 | 0 |
| GET /api/posts c=128 | 19,008 | 6.63 | — | 3/30k |
| GET /api/posts c=256 | 20,077 | 11.93 | — | 0 |
| POST /api/users c=32 n=3k (write+hash) | 24,860 | 1.29 | — | 0 |

Server-side per-request cost ≈ 40 µs at saturation. Throughput saturates
around c=16–64 (~22–25k RPS); beyond that latency grows (queueing) while
RPS stays ~20k — the per-connection close cost dominates, matching the
reverse-proxy keep-alive posture in doc/reverse_proxy.md.

### DB result decoding (SQLite, 100k rows, ReleaseFast)

| Path | rows/s | ns/row | speedup |
|------|--------|--------|---------|
| legacy getText + parseInt | 60,528 | 16,521 | 1x |
| typed Row.getInt (error union) | 271,984 | ~3,677 | 4.5x |
| direct intAt cells | 335,506 | ~2,980 | 5.5x |

### ADR-017 declarative layer (in-memory SQLite)

| Item | ns/op |
|------|-------|
| Model.paginate baseline | 16,080 |
| Query.paginate (builder) | 15,800 (free vs baseline) |
| bindStruct (5 fields, comptime) | 7 |
| bindJsonInto (5-field JSON) | 293 |
| toView (borrow copy) | 0 (comptime-elided) |

### sockread / HttpClient micro (ReleaseFast)

| Item | ns/op |
|------|-------|
| threaded_lifecycle (once per client) | 1,517 |
| warm_read_sockread | 605 |
| warm_read_io_net_read | 673 |

### Build (DX)

| Scenario | time |
|----------|------|
| Cold full ReleaseSafe (framework + 25 example exes) | ~88 s wall (6m56 CPU) |
| Framework-core change (server.zig) | ~84 s (most binaries re-link) |
| App-only change (own project, 1 binary) | ~2–5 s observed |

### Observations

- HTTP saturates ~22–25k RPS with per-request close; latency p99 = 6 ms @ c=64.
- SQLite write+password-hash path holds 24.9k RPS — WAL + busy_timeout hold up.
- sporadic zbench "Failed" (≤27/20k) are client-side reconnect races against
  force-close; ab shows 0 failed — tooling artifact, not server errors.
- Framework-core edits rebuild most of the 25 example binaries (~84 s);
  application projects building a single binary are unaffected.

---

## 2026-12-01 — post v0.28.11 / Zig 0.17.1 (load-contaminated)

| Field | Value |
|-------|--------|
| Date | 2026-12-01 |
| Machine | Apple M1 Pro |
| Zig | `0.17.1` |
| Git | `acf2257` + dirty (Expect / logging / soak) |
| Optimize | ReleaseSafe |
| loadavg during run | ~48–53 (not idle — **do not treat as official**) |
| Server | blog-single `:8080` |

### HTTP GET `/api/posts`

| Mode | Tool | c | RPS | Notes |
|------|------|---|-----|-------|
| `force_connection_close=true` | zbench | 64 | 9,757 | dirty; ab 15,994 |
| `force_connection_close=true` | ab -k | 64 | 15,994 | Keep-Alive requests: 0 (server close) |
| `ZF_FORCE_CONNECTION_CLOSE=0` | zbench | 16 | **46,448** | KA on; failed 192/20k (client) |
| `ZF_FORCE_CONNECTION_CLOSE=0` | zbench | 64 | **43,258** | KA on; failed 192/20k |
| KA soak (`benchmark/run_ka_soak.sh`) | ab -k | 32 | — | 0 failed; malformed POST survived |

### Observations

- Idle re-bench still required (loadavg ≫ single digits). Close-mode numbers remain
  below the v0.28.0 22–25k band while the machine is busy — **not** a clean
  regression verdict.
- Application keep-alive (env opt-in on blog-single) roughly **3–4×** close-mode
  zbench RPS on the same dirty host; zig#25017 assert is gone on 0.17.1.
  Default stays `force_connection_close=true` until soak is promoted (see
  `doc/reverse_proxy.md` §9).

---

## 2026-12-02 — idle rebench **deferred** (v0.28.15)

| Field | Value |
|-------|--------|
| Date | 2026-12-02 |
| Zig | `0.17.1` |
| loadavg during session | ~9–27 (1m) — **not idle** |
| Action | No official close/KA numbers recorded this session |

Re-run when `sysctl -n vm.loadavg` 1-minute &lt; ~5; then append a dated section
with both `force_connection_close=true` and `ZF_FORCE_CONNECTION_CLOSE=0` using
`zbench` + `benchmark/run_ka_soak.sh`. Until then treat 2026-12-01 dirty rows as
illustrative only.
