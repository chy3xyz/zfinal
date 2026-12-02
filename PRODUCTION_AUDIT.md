# ZFinal Framework — Production Readiness Audit

**Date:** **2026-12-03** (package **v0.28.16**) · historical baseline 2026-08-02  
**Zig:** `0.17.1` (released; single-sourced in repo-root `.zig-version`, mirrored by `minimum_zig_version` in `build.zig.zon`)  
**Status:** **Production-ready under the deployment contract below.**  
**Headline score (contractual):** **9.8 / 10**  
**Absolute score (direct KA / no-proxy ceiling):** **~9.3 / 10**

> **9.8** assumes pinned Zig, reverse-proxy TLS/timeouts, JWT + CSRF + rate-limit
> + security headers + request ID as in `examples/production`, CI live PG/MySQL,
> and `zf check --prod` (0 fail on the reference example).
> Absolute ceiling stays under 10 until keep-alive is **soak-proven** as the ZFinal
> default (ziglang/zig#25017 assert is **gone in Zig 0.17.1**; residual gate is soak +
> docs flip — [`doc/reverse_proxy.md`](doc/reverse_proxy.md) §9).
>
> **2026-12-03 refresh (v0.28.16):** toolchain **0.17.1**; zent **0.97.6**;
> `addRunArtifact` test runners; Release publish resilient to macOS runner starvation
> (linux + `zfinal-vX.Y.Z.tar.gz` still ship — [#10](https://github.com/chy3xyz/zfinal/issues/10));
> default remains `force_connection_close=true`. Idle BASELINE still deferred when
> host loadavg is high. No open GitHub issues at audit time.

## Scorecard (evidence-based, 2026-12-03 / v0.28.16)

| Dimension | Score | Evidence |
|-----------|-------|----------|
| Correctness / reliability | **9.8 / 10** | Absolute read/idle/header deadlines; bounded body drain; close-mode skips conn registry; Expect 100-continue; `#25017` gone on 0.17.1; `keepalive_safety` tests |
| Security | **9.9 / 10** | JWT HS256 + RS256 + nbf/iss/aud + rotation; CORS allowlist; security headers + request ID; CSRF/rate-limit; `zf check --prod` |
| Observability | **9.9 / 10** | Metrics + latency histogram + 6 route classes + `routeTemplate`; `/health` `/metrics` |
| Ops / deployability | **9.7 / 10** | `zig build gate` / `zf release-check`; live PG/MySQL + messaging CI; reverse-proxy contract; **−0.1** until Release workflow proves soft-fail path under runner starvation (manual backfill worked for v0.28.15) |
| Docs / AI tooling | **9.9 / 10** | best_practices hub; zent Modify/Scan docs; zone merge; OpenAPI; `zf` `--json` manifests |
| Optional (PG/MySQL/zent/messaging) | **9.7 / 10** | zent 0.97.6 Aggregate/Scan; NATS/RobustMQ live soak; DbOutbox dialects; MQTT TLS; Redis |
| WebSocket / OAuth2 / P2P / AI | **~9.2–9.5** | WS refcount + `tickIdle`; OAuth2 mock/`OAUTH2_LIVE`; P2P HMAC; `zfinal.ai` runtime |
| **Overall (contractual)** | **9.8 / 10** | Internet-facing BFF **behind proxy**: ready |
| Absolute (no-proxy / KA default) | **~9.3 / 10** | Zig stable pin; KA still default-forced; idle perf numbers not re-baselined |

## Deployment contract (required for 9.8 / 10)

1. Pin Zig to the **exact** CI version (`0.17.1`, from repo-root `.zig-version`).
2. Terminate TLS at nginx/caddy; set proxy timeouts. **Client keep-alive at the proxy; keep `force_connection_close=true` on ZFinal** — [`doc/reverse_proxy.md`](doc/reverse_proxy.md), [`examples/production/deploy/`](examples/production/deploy/).
3. Prefer `createRateLimitInterceptor` with `trusted_proxies` only behind known peers.
4. Prefer `createCorsAllowlistInterceptor` — never ship `CORSInterceptor` (`*`) on credentialed APIs.
5. Use **`createJwtAuthInterceptorWithOptions`** / `jwtVerifyWithOptions` — [`doc/session.md`](doc/session.md).
6. Add **`createSecurityHeadersInterceptor`** with caller-owned `SecurityHeadersConfig{ .include_hsts = true }` behind TLS; set `ENABLE_HSTS=1` when appropriate.
7. Add **`createRequestIdInterceptor()`** globally for trace correlation.
8. Prefer SQLite or PG/MySQL (CI `drivers-live` exercises both).
9. Do not use `zfinal.experimental.*` without an ADR.
10. Wire CSRF; call `shutdown.registerHandlers()` before `app.start()`.
11. Call `app.setMetrics(&metrics)`; expose `/health` + `/metrics`.
12. Keep `force_connection_close=true` until KA soak completes (zig#25017 assert **gone in 0.17.1**; soak still required — `doc/reverse_proxy.md` §9).
13. Set `JWT_SECRET` / `JWT_SECRET_PREVIOUS` / `JWT_ISS` / `JWT_AUD` / `CORS_ORIGIN` from the environment.
14. Run **`zf check --prod`** before release (includes WARN heuristics for tenant SQL /
    Outbox-before-Bus).
15. Handlers free via `ctx.allocator`.
16. L3 async: prefer `DbOutbox`/`MemoryOutbox` + `drainOnce` → `Bus` (see `examples/production`
    `/internal/outbox/drain` demo and [doc/outbox.md](doc/outbox.md)).

**Reference:** [`examples/production/main.zig`](examples/production/main.zig)

## Known residual gaps

| Gap | Severity | Status |
|-----|----------|--------|
| Keep-alive still default-forced | P1 | #25017 fixed in 0.17.1; force-close + proxy KA + drain + CI regression; soak harness exists but not yet promoted (`benchmark/run_ka_soak.sh` + [`doc/reverse_proxy.md`](doc/reverse_proxy.md) §9) |
| Idle HTTP BASELINE stale | P2 | Official close/KA RPS need loadavg≪ busy host; dirty rows in [`benchmark/BASELINE.md`](benchmark/BASELINE.md) are illustrative only |
| Zig toolchain drift | P2 | Pin `.zig-version` **0.17.1** + CI |
| Release macOS runner starvation | P2 | Mitigated in **v0.28.16** (`release.yml` soft-fail); watch next tag for automated publish without manual asset upload |

## Gaps closed (2026-08)

| Gap | Fix |
|-----|-----|
| Outbox only Memory / SQLite strings | `DbOutbox.drainOnce` + PG/MySQL live tests; `ZF_OUTBOX_DB` in production |
| Messaging consume untested in CI | `messaging-live` (NATS + Redpanda TCP wait + topic create) |
| OAuth2 no live path | `OAUTH2_LIVE` client_credentials smoke + demo |
| `zf check --prod` no L3 hints | tenant SQL / Outbox-before-Bus WARN heuristics |

## Gaps closed (2026-07-31)

| Gap | Fix |
|-----|-----|
| Interceptor static `var` secrets | `userdata` + caller-owned `*const Cfg` (no `heapCfg`); `zf check` WARNs temporary `&.{` cfg |
| `oneshot.capture` no headers | `captureWith` + `Context.mock_headers` / `mock_body` |
| Extension 16 slots | capacity 32 + clearer full log |
| Trace attr strings | `extension.TraceMeta` |
| Cache interceptor stub | GET hit-only (+ capture store); TCP after-store documented + `--prod` WARN |
| Hand-rolled error envelopes | `zf check` WARN scan |

## Gaps closed (recent)

| Gap | Fix |
|-----|-----|
| Zone-preserving regen | `zone_merge` in `safeWrite` |
| `zf check --prod --root` | Portable contract scan |
| JWT RS256 verify + sign | `jwtVerifyRs256` / `jwtSignRs256` |
| Kafka range + sticky + Metadata | classic assignors + Metadata v1 |
| MQTT native TLS | `std.crypto.tls.Client` + `tls_insecure` |
| Metrics 6 route classes | health/metrics/api/admin/static/other + `routeTemplate` |
| OpenAPI deepen | bearerAuth + JSON body + 400/401/404 |
| L3 ports example | `examples/ports-l3` Outbox + tenant |
| Reverse-proxy KA + flip checklist | `doc/reverse_proxy.md` §9 |
| Benchmark baseline template | `benchmark/BASELINE.md` |
| #25017 regression coverage | `src/core/keepalive_safety.zig` |

## Gaps closed (0.20.x)

| Gap | Fix |
|-----|-----|
| `write_timeout_ms` ignored after Zig dropped `net_write` | Wall-clock deadline from first `TimedWriter.drain` per response |
| Version / manifest drift (0.13.11 leftovers) | `src/version.zig` + build options; manifests use `semver` |
| No per-route latency | `recordRouteLatencyMs` + Prometheus `zfinal_request_duration_by_route_ms` |
| JWT options not wired in example | `createJwtAuthInterceptorWithOptions` + env `JWT_ISS`/`JWT_AUD`/`JWT_SECRET_PREVIOUS` |
| Missing security baseline | `createSecurityHeadersInterceptor` + `createRequestIdInterceptor` |
| Contract scan too noisy | `zf check --prod` scopes to `examples/production` + required wiring asserts |

## Verification commands

```bash
zig build
zig build test
zig build test-zf
zig build -Doptimize=ReleaseSafe
zig build test -Ddriver_pg=true -Ddriver_mysql=true
zig build install && zf check --prod
zig fmt --check src/ tools/ examples/ benchmark/ build.zig
```
