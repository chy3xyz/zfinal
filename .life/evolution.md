# Evolution Journal

Chronological record of every significant change. Append-only. Newest first.

---

## 2026-12-03 — v0.28.16 resilient Release publish

**Session**: 再评估 + 继续完善
**Eval**: v0.28.15 GitHub Release missing (macOS job cancelled 0 steps → publish skipped); same pattern on v0.28.14 workflow; CI macOS cancels; idle BASELINE still blocked (load~8); KA default flip still soak-gated; no open issues.
**Changes**:
1. `release.yml`: parallel macOS, `continue-on-error`, publish if gate OK even without macOS artifact.
2. `ci.yml`: `test-macos` `continue-on-error`.
3. Manually published v0.28.15 assets (linux + macOS zf + source tarball + SHA256SUMS).
**Next**: idle rebench when loadavg 1m &lt; 5; promote KA soak; watch next tag’s Release for soft-fail path.

## 2026-12-02 — v0.28.15 addRunArtifact + fingerprints

**Session**: 继续完善 after v0.28.14
**Changes**:
1. Spike on Zig **0.17.1**: `addRunArtifact` for unit + `test-zf` runners exits 0 (server-mode `--listen=-`; cosmetic `failed command:` remains). Flipped permanently; no EndOfStream panic.
2. `.life/fingerprints/v0.28.14.json` + `v0.28.15.json`; `dna.json` → 0.28.15 with local tarball sha256 for 0.28.14.
3. Idle BASELINE still deferred (session loadavg ~10–27). KA default flip still blocked on soak promotion.
4. v0.28.14 Release job: gate green, macOS cancelled (no runner/steps) → publish skipped; re-queued.
**Next**: confirm `zfinal-v0.28.14.tar.gz` on GitHub Release; idle rebench when loadavg 1m &lt; 5; then revisit KA default.

## 2026-12-02 — v0.28.14 docs/KA soak/zent Aggregate

**Session**: 按照建议完善
**Changes**: #25017 doc align; skip 18; best_practices timeline; zent Modify/Scan docs + shop `/products/by_seller`; expand `run_ka_soak.sh`.
**Tests**: gate-quick PASSED; smoke 14/14.

## 2026-12-02 — v0.28.13 zent 0.97.6 + release source tarball (#10)

**Session**: Adapt to zent v0.97.6; fix GitHub issue #10
**Changes**:
1. Root + zent-shop pins `v0.97.4` → `v0.97.6` (`a80b44c`); no zfinal API code changes.
2. Docs / CHANGELOG / version → 0.28.13. gate-quick green.
3. **#10**: `release.yml` ships `zfinal-vX.Y.Z.tar.gz`; uploaded asset on v0.28.12; README/scaffold prefer HTTPS release URL.
**Next**: ship tag when asked.

## 2026-12-01 — v0.28.12 Zig 0.17.1 + KA/Expect + zent 0.97.4

**Session**: Pin 0.17.1; then 近期/可做; then zent upgrade
**Changes**:
1. Toolchain pin 0.17.0 → 0.17.1; version 0.28.12; templates/docs.
2. Framework LoggingInterceptor + zfsaas email-mock gated; Expect: 100-continue via `bodyReader`.
3. #25017 assert gone in 0.17.1 — docs updated; `run_ka_soak.sh` + blog `ZF_FORCE_CONNECTION_CLOSE=0`.
4. Dirty rebench appended to BASELINE (load~50); KA zbench ~43–46k vs close ~10–16k.
5. **zent `v0.78.0` → `v0.97.4`** (root + zent-shop); no zfinal API code changes; gate-quick smoke 13/13.
**Next**: idle rebench; expand KA soak before default flip; ship tag when asked.

## 2026-11-20 — v0.28.11 close-mode registry + example log gate

**Session**: Perf regression eval (v0.28.0→0.28.10) then fix hot suspects
**Changes**:
1. `force_connection_close` HTTP skips `registerConn`/`unregisterConn`; WS registers before handler so SIGTERM interrupt still works (`server_test` WS drain).
2. Blog LoggingInterceptor: Release\* needs `ZF_REQUEST_LOG=1`; Debug still logs.
3. Examples `.Debug` → `.debug` for Zig 0.17 OptimizeMode.
**Tests**: `zig build test` (WS shutdown + suite).
**Next**: idle-machine re-bench vs BASELINE; tag v0.28.11 when shipping.

---

## 2026-10-04 — S1 concurrency correctness batch

**Session**: After the S0 audit, implement the P0 concurrency fixes
**Changes**:
1. WebSocket: refcounted lifetime (creator/list/snapshot) + per-connection write mutex; manager frees only on last unref; regression test.
2. MQTT-over-TLS: in-place transport init (no stack use-after-scope) + remove double-free on init failure.
3. Redis client and KafkaProducer serialized (RESP round trip / transport+state mutexes).
4. Server shutdown check per keep-alive iteration + drain-time cancel; WebSocket reads inherit the read deadline (slowloris).
**Tests**: `zig build test` 446 passed / 16 skipped / 0 failed; gate-quick pending.
**Next**: commit S0+S1 together (v0.28.2?), then S2 (fix benchmark optimize, ORM typed decode, head.target UB).

## 2026-10-04 — S0 security/correctness batch + Zig 0.17.0 quality review

**Session**: 5-domain read-only audit (Io/mem/perf/security/build) then implement the S0 batch
**Changes**:
1. Audit written to `doc/zig017_quality_review.md` (P0/P1 findings, verified vs hypothesis).
2. Fixed: WS handshake `catch unreachable`, RandomKit CSPRNG (`std.Io.random`; 0.17 removed `std.crypto.random`), AI args type check, Row.*At bounds, MySQL truncation OOB, SQLite/PG/MySQL/pool/deps leaks, production JWT fail-closed.
3. PocketBase example: parameterized all user-controlled SQL + server-side admin sessions; fixed redirect/error-status.
**Tests**: `zig build` 57/57; `zig build test` 445 passed / 16 skipped / 0 failed; `gate-quick` PASSED; PocketBase e2e injection/auth probe green.
**Next**: commit (v0.28.2?) then S1 (MQTT-TLS dangling, WS Manager UAF, Redis/Kafka locks, shutdown cancel points).

## 2026-10-04 — Zig 0.17.0 stable adaptation

**Session**: Adapt framework to released Zig 0.17.0
**Changes**:
1. `.zig-version` `0.17.0-dev.2151` → released `0.17.0` (CI/Docker/gate follow the single source).
2. `benchmark/sockread_io.zig` — std `Stream.read` won't compile on 0.17.0 → `readWithControl`; `zig build` 57/57.
3. zf Dockerfile template + zfsaas min Zig → `0.17.0`; CHANGELOG/docs refreshed.
**Errors**: std `Stream.read` destructures non-tuple `ReadResult` (latent upstream bug).
**Next**: keep-alive (#25017) soak before flipping default; v0.28.1 tagged.

## 2026-08-02 — MCP id buffer + RedisCooldownStore

**Session**: Continue after bugfix pass
**Changes**:
1. `McpClient.pending_by_id` — buffer out-of-order JSON-RPC responses (cap 32)
2. `plugin/redis_cooldown.zig` — `RedisCooldownStore` for KeyPool cross-process cooldown
3. Docs / CHANGELOG Unreleased
**Tests**: zig build test → 390 passed; 17 skipped
**Next**: MCP GET long-lived SSE session; live Redis CI soak

---

## 2026-08-02 — MCP P2 (HTTP/SSE + resources/prompts + KeyPool)

**Session**: Continue polish — deferred P2
**Changes**:
1. `mcp_http.zig` — HttpTransport + `mcpConnectHttp` (JSON / SSE `data:`)
2. `McpClient` resources/list|read + prompts/list|get
3. `AgentPlugin` registerResource/registerPrompt + handlers
4. `KeyPoolMetrics` atomics; `CooldownStore` + `MemoryCooldownStore`
**Tests**: zig build test → 387 passed; 17 skipped
**Next**: Redis CooldownStore adapter; MCP session/GET SSE long-poll

---

## 2026-08-02 — MCP polish (bridge instance + framing)

**Session**: Follow-up on MCP client gaps
**Changes**:
1. `McpBridge` instance-owned maps (removed process globals)
2. stdio: Content-Length + NDJSON; File write/read via `io`; id-match + skip notifications
3. `tools/list` cursor pagination; list/call respect skill deadline
4. `examples/ai-mcp`; README AgentPlugin vs McpClient; `zf ai --provider anthropic`
**Tests**: zig build test → 382 passed; 17 skipped
**Next**: HTTP/SSE MCP; resources/prompts; Redis key pool

---

## 2026-08-02 — MCP client → SkillRegistry

**Session**: AI MCP support (Client bridge)
**Changes**:
1. `src/ai/mcp_client.zig` — Transport + FakeTransport + initialize/list/call (stdio spawn)
2. `src/ai/mcp_skills.zig` — registerMcpTools; schema→Param; AiRuntime.attachMcp
3. `SkillContext.active_tool_name` set by dispatchWith
4. AgentPlugin tools/list returns MCP-shaped objects
5. doc/ai.md MCP section; CHANGELOG Unreleased
**Tests**: zig build test → 381 passed; 17 skipped
**Next**: HTTP/SSE MCP transport; resources/prompts

---

## 2026-08-02 — AI KeyPool + ProviderRegistry

**Session**: High-concurrency provider management / API key rotation
**Changes**:
1. `src/ai/key_pool.zig` — multi-key least-inflight+RR, per-key RPM/inflight, 429/401 cooldown
2. `AiProvider` acquires keys for chatWith/chatStream; metrics for rotations/exhausted
3. `AiConfig.api_keys` + `AiRuntime` owned KeyPool
4. `provider_registry.zig` — multi-endpoint weighted failover
5. Docs: `doc/ai.md` concurrency section; CHANGELOG Unreleased
**Tests**: zig build test → 379 passed; 17 skipped
**Next**: optional Redis shared cooldown; env helper for comma-separated keys

---

## 2026-07-31 — release v0.20.10 (gates + market phase 1)

**Session**: Continue productizing release/quality gates; ship 0.20.10
**Changes**:
1. release-check: require `## [semver]`, tag collision check, `--strict` dirty fail
2. CI converge: Ubuntu Quality gate = merge gatekeeper; slim macOS; drop dup lint/prod jobs
3. SSoT `0.20.10` + CHANGELOG + docs
**Tests**: zig build install-zf; gate covered by CI after push
**Next**: Required status check in GitHub settings; market phase 2 later

---

## 2026-07-31 — getText row-stable for SUM/float + no silent getInt trunc

**Session**: Investigate reported MySQL SUM getText→UUUUUUUU; fix real hazard
**Changes**:
1. Verdict: mysql_free_result dangling text **not** in driver (already dupes)
2. Real hazard: getText on `.float`/`.int` used threadlocal scratch — matches SUM vs VARCHAR table
3. getText materializes row-owned numeric text; getInt refuses fractional float
**Tests**: zig build test
**Next**: —

---

## 2026-07-31 — Fix getInt silent truncate on SUM/money floats

**Session**: Amount fields / MySQL SUM(varchar) — refuse fractional float→i64
**Changes**:
1. `floatToI64Exact` + `getInt` / `queryScalar(i64)` / `intAt` return `NotAnInteger`
2. MySQL `mysqlStringPayloadToCell`: decimal-looking VAR_STRING → `.float`
3. Regression tests for 30.80 / decimal text
**Tests**: zig build test
**Next**: —

---

## 2026-07-31 — Fix RouteGroup param-route UAF

**Session**: Smoke `:id` 404 root cause — parse before dupe left dangling segments
**Changes**:
1. `addWithMethodAndInterceptors`: dupe path first, then `parseRoute(owned_path)`
2. Regression: heap path free-after-add + `RouteGroup` invitations/workspaces shape
**Tests**: zig build test
**Next**: —

---

## 2026-07-31 — Best-practice docs refresh (timeline + hub)

**Session**: Align BP docs with v0.20.9 features and current dates
**Changes**:
1. `doc/best_practices.md` — hub: task index + capability timeline + greenfield stack
2. Refresh architecture / progressive / scale / index / core_concepts / advanced
3. Baseline notes: 257p/11s; AGENTS / CLAUDE / PRODUCTION_AUDIT scorecard date
**Next**: commit when asked

---

## 2026-07-31 — API envelope best-practice docs

**Session**: Document REST/HttpError vs zapi; do not flip framework default
**Changes**:
1. `doc/api_envelope.md` — selection rules, anti-patterns, codegen/OpenAPI notes
2. Wire into `architecture_best_practices`, `http_ergonomics`, `doc/index`, ADR-013
3. Clarify `http_error.render` comment (default stays `err`/`msg`/`detail`)
**Next**: —

---

## 2026-07-31 — release v0.20.9

**Session**: Ship smart routing + Axum ergonomics + interceptor/OpenAPI harden
**Changes**:
1. SSoT `0.20.9` (version.zig / zon / README / templates / dna)
2. CHANGELOG cut from Unreleased (5 commits since v0.20.8)
3. Tag `v0.20.9` + push
**Tests**: prior session green (257p/11s + test-zf 31p)
**Next**: keep-alive #25017

---

## 2026-07-31 — Cfg lifetime / cache WARN / 404 after

**Session**: Reliability polish (1+2+3)
**Changes**:
1. `zf check` WARNs temporary `createX(&.{…})` cfg; JwtAuthConfig lifetime comment
2. Cache interceptor docs + `--prod` WARN (TCP store no-op)
3. Router 404/405/fallback runs global `runAfter`; oneshot test
**Tests**: zig build test
**Next**: keep-alive #25017

---

## 2026-07-31 — OpenAPI plural/$ref + before_ud converge

**Session**: Nice-to-have polish
**Changes**:
1. OpenAPI `singularizeOwned` (-ies/-xes/-ches/-sses/…) + `findDtoForPath` fallback; Input omits timestamps/deleted
2. All stock/demo interceptors on `before_ud`/`after_ud`; `runBefore`/`runAfter` pub + router uses them
**Tests**: zig build test-zf + test
**Next**: keep-alive #25017

---

## 2026-07-31 — Docs/scaffold HttpError cleanup (should-fix)

**Session**: Align SECURITY/AUDIT/templates; strip dead `fn err`
**Changes**:
1. SECURITY / PRODUCTION_AUDIT caller-owned CORS + HSTS cfg
2. `zf new` user handler → extract / `return error.*`
3. codegen drops `fn err`; heal strips unused legacy helper; ruoyi cleaned
4. quickstart / codegen / java migration samples → HttpError
**Tests**: zig build test-zf + test
**Next**: keep-alive #25017; OpenAPI plural/$ref polish (nice)

---

## 2026-07-31 — zf check --heal HttpError + CHANGELOG

**Session**: Continue — heal ruoyi handlers, fix failHttp shadowing
**Changes**:
1. `healHttpErrorHandler` — migrate CSRF / not_found / validation / parseId / rateLimiter
2. `failHttp(..., http_err, ...)` — avoid shadowing legacy `fn err`
3. Healed `examples/ruoyi-gen` handlers; CHANGELOG Unreleased; docs note `before_ud` + heal
**Tests**: zig build install-zf + test-zf
**Next**: keep-alive #25017; optional unify `before`/`before_ud` over time

---

## 2026-07-31 — zent Schema OpenAPI DTOs + cfg check

**Session**: Continue — zent DTO parse, zf check caller-owned cfg
**Changes**:
1. `collectZentDtosFromSource` — `Schema("Name", field.*)` → OpenAPI `Name`/`NameInput`
2. `zf check` WARN on `heapCfg` / legacy JWT+HSTS by-value factories
**Tests**: zig build test-zf
**Next**: keep-alive #25017; optional regen of ruoyi handler.gen

---

## 2026-07-31 — OpenAPI entity DTOs + codegen HttpError

**Session**: Continue after caller-owned interceptor cfg (B + codegen)
**Changes**:
1. `openapi.collectDtosFromSource` — `pub const Name = struct` → `Name` / `NameInput` schemas + route `$ref`
2. codegen `failHttp` for CSRF / not_found / validation / field parse; legacy `err` kept
**Tests**: zig build test-zf + test
**Next**: keep-alive #25017; zent Schema() DTO parse

---

## 2026-07-31 — Interceptor caller-owned config (A)

**Session**: Remove heapCfg leak; factories take `*const Cfg`
**Changes**:
1. `JwtAuthConfig` / `CorsAllowlistConfig` / `TokenInterceptorConfig` / `SecurityHeadersConfig` / stock `*Config`
2. production + auth examples hold cfg on stack; Cache store limitation documented
3. Removed public `heapCfg`
**Tests**: zig build test + test-zf + production build
**Next**: field-level OpenAPI DTO; keep-alive #25017

---

## 2026-07-31 — Ten-item ergonomics follow-up

**Session**: Interceptor userdata, captureWith, OpenAPI DTOs, check/codegen/blog/cache
**Changes**:
1. Interceptor `userdata`/`before_ud` + `heapCfg` — JWT/CSRF/CORS/Rate/stock/HSTS no static vars
2. `oneshot.captureWith` + mock headers/body; Extension capacity 32 + TraceMeta
3. OpenAPI JsonObject/JsonOk; codegen `parseId` → extract; `zf check` hand-rolled err WARN
4. CacheKit GET interceptor; blog Auth → HttpError; audit/docs keep-alive §9 refresh
**Tests**: zig build test + test-zf
**Next**: field-level OpenAPI DTO; keep-alive flip when #25017 lands

---

## 2026-07-31 — P0 HttpError unify + markResponded

**Session**: RateLimit/Auth/ParamExt → HttpError; production Ext; respond coverage
**Changes**:
1. Demo Auth / RateLimit / ParamExt / RenderExt.err return or render via HttpError
2. production `me` reads `JwtIdentity` + `RequestId`; request_id interceptor sets Ext
3. `renderFile`/`renderCsv`/`redirect` + early-return on all `render*` when `response_started`
**Tests**: zig build test (double-render unit test)
**Next**: interceptor static-var secrets (multi-instance); keep-alive #25017

---

## 2026-07-31 — Axum ergonomics pass (9 items)

**Session**: Extension, HttpError interceptors, fallback, stock layers, capture, OpenAPI schema, SSE, ports setState
**Changes**:
1. `extension` bag; JWT/CSRF → HttpError; `setFallback`/`merge`; `stock.*` layers
2. `oneshot.capture`; OpenAPI HttpError schema; SSE `sseWrite`/`client_gone`
3. ports-l2/l3 setState; ADR-012; http_ergonomics rewrite
**Tests**: zig build test
**Next**: —

---

## 2026-07-31 — Tenant config is comptime

**Session**: Make tenant field naming comptime (not runtime)
**Changes**:
1. `extract.requireTenant(ctx, comptime cfg)`; presets `tenant.app_id` / `tenant.tenant_id`
2. ports-l3 + docs updated
**Tests**: 249p/11s
**Next**: —

---

## 2026-07-31 — Configurable tenant field (`app_id`)

**Session**: tenant_id configurable as app_id
**Changes**:
1. `zfinal.tenant.Config` presets `.tenant_id` / `.app_id`
2. `extract.requireTenant` / `requireAppId`; ports-l3 demo uses `X-App-Id`
3. Docs: progressive_architecture + http_ergonomics
**Tests**: tenant Config unit test
**Next**: —

---

## 2026-07-31 — State + extract + HttpError + SSE/oneshot

**Session**: Axum-inspired ergonomics
**Changes**:
1. `app.setState` / `ctx.state`; `extract.*`; `HttpError` JSON mapping in dispatch
2. SSE frame helpers; `oneshot.fetch`/`against`; production uses AppState
3. ADR-011 + `doc/http_ergonomics.md`
**Tests**: unit tests for state/extract/http_error/oneshot Result
**Next**: —

---

## 2026-07-31 — zf routes Ast parser

**Session**: Replace heuristic actions.zig scan with std.zig.Ast (heuristic fallback)
**Changes**:
1. `parseActionsFileAst` via `std.zig.Ast` for module/actions/nested/interceptors
2. Heuristic retained as fallback on Ast/syntax failure
3. `zig build test-zf` pulls in `cmd_routes` tests; doc §8 + §13.7
**Tests**: `zig test tools/zf/cmd_routes.zig` 8p; routes --check production + smart-routing
**Next**: —

---

## 2026-07-31 — Production + CI for smart routing

**Session**: Continue — migrate production, CI check, parser brace fix
**Changes**:
1. `examples/production` → `src/modules/api/{actions,handler,routes}.zig` + `src/interceptors.zig`
2. `zf routes` action-block parser: balanced braces so per-route `.interceptors = .{"x"}` works
3. CI: `zf routes --check` on smart-routing + production roots
4. `doc/smart_routing.md` §13 step 6 closed
**Tests**: `zf routes --json` shows csrf/jwt; `zig build` production; `test-zf`
**Next**: optional Zig AST parser for actions.zig

---

## 2026-07-31 — Smart routing completeness pass

**Session**: Close P0/P1 gaps from integrity review
**Changes**:
1. `zf routes`: module/action `.interceptors` → `*WithInterceptors` + `src/interceptors.zig` import
2. Manifest adds `params` + `interceptors`; `param_id`; validate nested/wildcard at generate time
3. `ZFinal.mountApi`; OpenAPI merges `actions.zig` flat routes; `zf check` routing rules → FAIL
4. examples/smart-routing: users use auth+access_log interceptors
**Tests**: `zig build test` 244p/11s; smoke `zf routes` WithInterceptors
**Next**: migrate examples/production; CI `zf routes --check`

---

**Session**: Continue smart routing landing
**Changes**:
1. `zf crud:sql` / `crud:zent` emit `actions.zig`; routes use `@generated by zf routes` banner + `:id`
2. zent: explicit routes.register (no handler.register RouteGroup); handlers are `pub fn`
3. `Router.seal()` — specificity sort, rebuild static index, reject post-seal adds; `ZFinal.start` seals
4. OpenAPI scans `.action_key`; `zf check` stricter (hand app.get, actions↔routes banner)
**Tests**: `zig build test` 244p/11s; `test-zf` updated
**Next**: optional OpenAPI from full actions convention expand; production example migrate to actions

---

## 2026-07-23 — release v0.20.8

**Session**: Fix keep-alive async_limit exhaustion (3–4 OK then HTTP 000)
**Changes**:
1. `force_connection_close` before respond; break after one request when forced
2. Remove per-conn idle watchdog fiber; rely on TimedReader read timeout
3. doc/reverse_proxy.md implementation notes
4. SSoT `0.20.8`
**Tests**: `zig build test` (240 passed; 11 skipped)

---

## 2026-07-23 — release v0.20.7

**Session**: Fix concurrent idle-timeout WriteFailed + pool ping starvation
**Changes**:
1. Idle watchdog only between requests (`in_dispatch`)
2. Soft-handle WriteFailed in dispatch
3. Pool ping outside mutex; keepAlive snapshot without clearing available
4. SSoT `0.20.7`
**Tests**: `zig build test` (240 passed; 11 skipped)

---

## 2026-07-23 — release v0.20.6

**Session**: Fix interceptor crash after param-cache double-free fix
**Changes**:
1. `param_cache_mutex` around param-route FIFO cache
2. `matchIndex` + safer `execute`; static_routes first-wins + key ownership
3. Regression: interceptors survive eviction
4. SSoT `0.20.6`
**Tests**: `zig build test` (240 passed; 11 skipped)

---

## 2026-07-23 — release v0.20.5

**Session**: Fix router param-cache double-free + MySQL c_uint typing
**Changes**:
1. `paramCachePut` free once on FIFO eviction; errdefer removes map entry if append fails
2. Regression test fills cache past `param_cache_max`
3. MySQL `col_types` / `mysqlTextToCell` use `c_uint`
4. SSoT `0.20.5`
**Tests**: `zig build test` (239 passed; 11 skipped)

---

## 2026-07-23 — score lift: JWT RS256 verify + OffsetFetch/LeaveGroup

**Session**: Continue score improvements
**Changes**:
1. `jwt.verifyRs256` / `jwtVerifyRs256` — OIDC/gateway RS256 verify (PEM/DER); fixtures under `src/auth/testdata_*`
2. RobustMQ OffsetFetch + LeaveGroup wire; `KafkaConsumer.fetchCommittedOffset` / `leave`
3. PRODUCTION_AUDIT scorecard bump (Security/Docs/Optional)
**Tests**: `zig test src/auth/jwt.zig` (4) + `zig build test` (225 passed; 11 skipped) + install-zf

---

## 2026-07-23 — zone merge + check --root + ports-l2 example

**Session**: P1/P2 backlog items 1–3
**Changes**:
1. `tools/zf/zone_merge.zig` + `safeWrite` preserves matching `ai-edit-zone` bodies (else `.gen.new`)
2. `zf check --prod --root <dir>` — portable contract scan; reference root FAIL-strict
3. `examples/ports-l2` L2 DI demo + `zig build run-ports-l2`
**Tests**: `zig test tools/zf/zone_merge.zig` (3) + `zig build test-zf` (27) + `zig build test` (224 passed; 11 skipped) + `zf check --prod` / `--root examples/ports-l2` + `ports-l2` binary

---

## 2026-07-23 — ports codegen + RobustMQ JoinGroup

**Session**: `zf g port` + Kafka consumer group membership
**Changes**:
1. `tools/zf/cmd_port.zig` + `zf g port store|cache|bus` wired in `main.zig` (`--json`/`--force`)
2. RobustMQ: JoinGroup/SyncGroup/Heartbeat wire + `KafkaConsumer.join`/`heartbeat`; OffsetCommit uses generation/member
3. Docs: `codegen.md`, `progressive_architecture.md`, `robustmq.md`, CHANGELOG
**Tests**: `zig build install-zf` + `zf g port bus --json` smoke + `zig build test` (224 passed; 11 skipped) + `zig build test-zf`

---

## 2026-07-23 — P1: zf split phase3 (crud/fixture/bench)

**Session**: Continue modularizing `tools/zf/main.zig`
**Changes**:
1. `cmd_crud.zig` — `handleCrud` / `handleCrudFromSql` / `handleCrudZent` / `handleCrudFromDsn` / `handleAdmin` + helpers (`writeGeneratedFiles`, `emitJsonManifest`, `bootstrapProject`, `modulePath`, `singularize`)
2. `cmd_fixture.zig` / `cmd_bench.zig` — fixture + HTTP bench handlers
3. `zf_shared.zig` — `appendJsonString` + `writeAiConfigs` (shared by scaffold + CRUD bootstrap)
4. `main.zig` dispatcher ~2754 → ~1372 lines
**Tests**: `zig build install-zf` (recompiled) + `zig build test` (220 passed; 11 skipped) + `zig build test-zf` (26 passed) + crud:sql smoke

---

## 2026-07-23 — release v0.20.4

**Session**: Version bump + tag
**Changes**: SSoT `0.20.4`, CHANGELOG cut from Unreleased, manifests/docs/README/templates
**Tests**: version zon sync via build

---

**Session**: Execute remaining improvement backlog
**Changes**:
1. P1: keep-alive flip checklist (`doc/reverse_proxy.md` §9)
2. P2: Kafka sticky; MQTT TLS; ports-l3; benchmark BASELINE
3. P3: JWT RS256 sign; 6 route classes; deeper openapi
**Tests**: `zig build test` → 238 passed; 11 skipped; `test-zf` 27 passed

---

**Session**: Top-3 backlog (proxy practice, Kafka Metadata, #25017 tests)
**Changes**:
1. `doc/reverse_proxy.md` + `examples/production/deploy/{nginx.conf,Caddyfile}`
2. RobustMQ Metadata v1 + `partition_count=0` auto; per-topic range assign
3. `keepalive_safety.zig` drain helper + live #25017 regression; Context uses it
**Tests**: `zig build test`

---

**Session**: Multi-instance Kafka consume + JWT RS256 / OffsetFetch
**Changes**:
1. `KafkaConsumer.join` — classic range assignor over `partition_count`; SyncGroup assignment parse; multi-partition `poll`/offsets
2. JWT RS256 verify; OffsetFetch/LeaveGroup; zone-preserving regen; `zf check --prod --root`; ports-l2 example
3. Docs: `robustmq.md` / `PRODUCTION_AUDIT` / CHANGELOG
**Tests**: `zig build test` → 227 passed; 11 skipped; 0 failed

---

## 2026-07-23 — P1: zf split phase2 (migrate/openapi/check) + RobustMQ OffsetCommit

**Session**: Continue improvement backlog
**Changes**:
1. `cmd_migrate.zig` / `cmd_openapi.zig` / `cmd_check.zig` — extract from `main.zig` (with `zf_shared`/`zf_db`)
2. RobustMQ: OffsetCommit wire + `commitLocal`/`commit`; docs nail NATS-first L3 consume
3. CHANGELOG / PRODUCTION_AUDIT residual gaps updated
**Tests**: `zig build install-zf` + `zig build test` + `zig build test-zf`

---

## 2026-07-22 — P0 hardening: version SSoT + write timeout + audit refresh

**Session**: Execute improvement backlog P0 (+ write-timeout authenticity)
**Changes**:
1. `src/version.zig` — single semver/tag source; build options + manifests consume it; zon sync test
2. `TimedWriter` — wall-clock `write_timeout_ms` from first drain per request (Zig dropped `net_write`)
3. Docs: regeneration = `.gen.new` / `--force`; `PRODUCTION_AUDIT` / `SECURITY` / agent docs → 0.20.3
**Tests**: `zig build test` + `zig build test-zf`

---

## 2026-07-20 — v0.13.10: ZFinal × zent (e-commerce / social)

**Session**: Introduce zent like zigmodu — orthogonal ORM for graph-heavy domains
**Changes**:
1. `doc/zent.md` — when to use zent vs zf Model; anti-mix-stack rules
2. `examples/zent-shop` — User/Product/Follow/Post + HTTP smoke
3. `zig build run-zent-shop` convenience (sibling `../zent`)
**Tests**: example build + curl smoke on :18200 OK

---

## 2026-07-19 — v0.13.9: QueueNatsClient → stable

**Session**: Promote NATS from experimental; drop nats.zig optional dep
**Changes**:
1. `nats_client.zig` — zero-dep NATS wire (from zigmodu)
2. `QueueNatsClient` stable root export + URL parse; experimental alias kept
3. Docs `doc/nats.md`, ADR-005
**Tests**: run after change

---

## 2026-07-19 — v0.13.8: RobustMQ / Kafka connector

**Session**: Port zigmodu KafkaConnector; connect RobustMQ besides NATS
**Changes**:
1. `src/plugin/robustmq.zig` — Kafka wire + `QueueRobustMQClient` façade
2. Stable root exports; docs `doc/robustmq.md`; L3 bus prefers RobustMQ
3. NATS remains `experimental.QueueNatsClient`
**Next**: Full Fetch RecordBatch decode; optional consumer-group join

---

## 2026-07-19 — Docs: scale-out + progressive architecture

**Session**: Encode 千万级支撑方案; reverse into L0→L3 code architecture
**Changes**:
1. `doc/scale_to_millions.md` — topology, ZFinal constraints, capacity, roadmap
2. `doc/progressive_architecture.md` — L0–L3 directories, ports/adapters, checklists
3. Cross-links from architecture_best_practices, index, AGENTS, READMEs, framework skill
**Next**: Optional example skeleton under `examples/` mirroring L2 ports (when requested)

---

## 2026-07-19 — Docs: architecture best practices

**Session**: Write architecture best practices into project docs
**Changes**:
1. Added `doc/architecture_best_practices.md` (layers, AI zones, plugins, security, anti-patterns)
2. Linked from `doc/index.md`, `AGENTS.md`, README / README_CN, `zfinal-framework` skill
**Next**: Keep doc in sync when stable/experimental plugin set changes

---

## 2026-07-19 — v0.13.7: P2P + remaining plugins; Zig 1422

**Session**: Continue P2P/HttpClient/Config/OAuth2/etc.; adapt to Zig 0.17.0-dev.1422
**Changes**:
1. P2P: spin-mutex helpers, safe peer snapshot, gossip `announce` test + mesh broadcast test
2. HttpClient: `Writer.Allocating` for `response_writer` (`?*Writer` on 1422)
3. zf migrate: `std.hash.Crc32` (ISO-HDLC) replaces removed `hash.crc.Crc32`
4. CI / dna / audit pin → `0.17.0-dev.1422+e863bf3be`
**Tests**: 176 passed; 2 skipped; 0 failed (`zig build` + `test-zf` OK)
**Next**: MQTT subscribe/QoS; optional NATS behind `-Denable-nats`; keep-alive when Zig http.Server fixed

---

## 2026-07-19 — v0.13.6: Promote plugins to stable

**Session**: CircuitBreaker, Queue, DID, Agent, MetricsExporter, MQTT → stable
**Changes**:
1. New `circuit_breaker.zig`, `metrics_exporter.zig`; rewrite `queue`/`did`/`agent`/`mqtt`
2. Root exports updated; experimental keeps P2P/NATS/compat stubs
3. 165 passed / 2 skipped
**Next**: MQTT subscribe; optional NATS behind `-Denable-nats`
**Tests**: 165 passed; 2 skipped; 0 failed

---

**Session**: Raise production score from ~75/94 claim to verified 95%
**Changes**:
1. Trusted-proxy IP policy (`ClientIpOptions`) — rate limit + access log no longer trust spoofable headers by default
2. `zfinal.experimental.*` namespace for MQTT/Agent/DID/P2P/Queue/stubs
3. Redis loop-read + NeedMoreData + size cap + 5 parseResp unit tests
4. Token/Captcha `purgeExpired`; Cookie HttpOnly+SameSite defaults; Secure opt-in
5. Context path-safety tests + renderFile last-chunk fix; Metrics healthHandler type fix
6. PRODUCTION_AUDIT rewritten; README badges 95%; CI ReleaseSafe smoke
**Errors**: healthHandlerFor capture of non-comptime pointer — fixed with `comptime metrics: *Metrics`
**Next**: Optional PG/MySQL CI matrix; revisit keep-alive when Zig http.Server is fixed
**Tests**: 154 passed; 2 skipped; 0 failed

---

## 2026-05-12 — v0.4.0: Framework Unification & AI-Native Codegen

**Session**: Production hardening wave 2
**AI Agent**: Claude Opus 4.7
**Fingerprint**: d96b03c

### Major Changes

1. **Server merge**: SyncServer + AsyncServer → single fiber-based Server (Io.Threaded + Group.async). Error-isolation pattern: `acceptLoopImpl` returns full error set, `acceptLoop` wrapper constrains to `Cancelable!void`. Zero heap per connection.

2. **Schema-driven codegen**: Created `tools/zf/codegen.zig` — SQL parser supporting SQLite/MySQL/PostgreSQL dialects, Zig type mapper, CRUD code generator (Model + Controller + Routes + Tests). New commands: `zf crud:sql`, `zf crud`.

3. **3-mode AI workflow**: Mode 1 (greenfield DB design), Mode 2 (existing SQL), Mode 3 (legacy migration from Java/PHP/Go/Rust). SKILL files updated with trigger phrases, discovery commands, and self-contained execution guide.

4. **WebSocket hardening**: Close handshake (send ack, close TCP), ping/pong auto-handling, frame fragmentation + reassembly (`frag_buf`, `sendFragmented()`).

5. **Redis client**: Full RESP protocol over TCP. `command()` builds RESP arrays, `readResponse()` parses all 5 response types. All commands: PING/GET/SET/DEL/EXPIRE/EXISTS/FLUSHDB/SETEX.

6. **Response compression**: `Context.compressBody()` using `std.compress.flate` with gzip container. `Accept-Encoding` detection, configurable `compress_enabled`.

7. **Docker deployment**: Multi-stage Dockerfile (Alpine build→runtime), docker-compose with optional PG/Redis/Nginx.

8. **ZF CLI fixes**: `std.heap.smp_allocator`→`page_allocator`, `args_iter` exhaustion bug fixed, version string updated to 0.3.0.

9. **`.life/` system**: Project evolution memory with DNA fingerprint, evolution journal, ADR records, AI session memories.

### Architecture Decisions Made
- ADR-003: Schema-driven codegen as primary AI workflow
- ADR-004: Error-isolation pattern for Group.async
- ADR-005: Opt-in native drivers with zero-dep default

---

## 2026-05-12 — v0.3.0: Production Hardening

**Session**: Production hardening wave 1
**AI Agent**: Claude Opus 4.7
**Fingerprint**: 631c927

### Major Changes

1. **Security**: Replaced PRNG constant seed with OS CSPRNG. SQL injection prevention (comptime WHERE, Debug-only toSql). Path traversal sandbox. Connection pool health checks. Rate limiter real-IP + configurable proxy trust.

2. **Observability**: Structured Logger with key=value fields, compile-time log levels, stderr/writer backends. Health endpoint with Metrics (uptime, request counters, error ring buffer). Replaced all `std.debug.print` with Logger.

3. **Memory safety**: Fixed Set-Cookie dangling pointer (heap-allocated + defer free). Fixed Context.deinit leaks (iterate+free hashmap keys/values). Fixed Session.getAttr UAF (return owned copy).

4. **Concurrency**: ThreadPool idle spin→blocking pop+condvar. Cache mutex. MQTT/P2P atomic safety. Plugin rollback on start failure.

5. **Correctness**: Token/Captcha real expiry. CRON proper calendar math (EpochSeconds). Template recursion limit. Template for-loop body fix. Template layout blocks leak fix.

6. **Database**: PostgreSQL full libpq driver. MySQL full mysqlclient driver. Both with prepared statements, parameter binding, full row iteration.

7. **Graceful shutdown**: SIGTERM/SIGINT handler with atomic flag. `shutdown.registerHandlers()`.

8. **Documentation**: AGENTS.md rewrite, SKILL files, CHANGELOG, SECURITY.md, PRODUCTION_AUDIT.md (51 findings→all resolved).

### Architecture Decisions Made
- ADR-001: Fiber-based server over thread-pool
- ADR-002: CSPRNG over deterministic PRNG

---

## 2025-12-30 — v0.2.0: Feature Expansion

**Session**: Initial feature build-out
**Fingerprint**: 369d84f

### Major Changes
- AsyncServer with fiber-based concurrency (Io.Threaded)
- Template engine: variables, loops, conditions, includes, extends, layouts
- Cache system (memory + Redis stubs)
- Cron scheduler with expression parser
- i18n with pluralization, interpolation, locale detection
- Logger with text/JSON format options
- 17 utility kits
- Zig 0.16 upgrade with full IO reform compatibility

---

## 2024-12-03 — v0.1.0: Initial Release

**Session**: Project inception
**Fingerprint**: f2e7124

### Major Changes
- HTTP server based on Zig std lib
- RESTful routing with path params
- Active Record ORM (SQLite)
- Interceptor/AOP support
- CLI tool `zf` for project scaffolding
- Session management, cookies, file upload, WebSocket support
- 8 example projects
