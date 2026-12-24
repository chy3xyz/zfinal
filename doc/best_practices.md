# ZFinal 最佳实践总索

> **版本**：v0.28.16 · Zig 工具链 `0.17.1`（仓库根 `.zig-version`）· 修订 **2026-12-03**  
> **受众**：应用开发者、框架贡献者、AI agent  
> **验证基线**：`zig build gate`（或 `zig build test` → **all green**（18 skipped without live env））· `zig build test-zf`

本文是**最佳实践文档的入口**：按任务选文档，按版本看能力何时可用。细节仍在各专题文中。

---

## 1. 按任务选文档

| 你要… | 读 |
|-------|-----|
| 模块分层 / AI 边界 / 插件成熟度 | [architecture_best_practices.md](architecture_best_practices.md) |
| L0→L3 怎么长、何时抽 ports | [progressive_architecture.md](progressive_architecture.md) |
| 千万级拓扑与容量 | [scale_to_millions.md](scale_to_millions.md) |
| `actions.zig` / `zf routes` / 嵌套 / 尾通配 | [smart_routing.md](smart_routing.md) |
| State / Extension / extract / HttpError / stock | [http_ergonomics.md](http_ergonomics.md) |
| JSON 信封 REST vs zapi | [api_envelope.md](api_envelope.md) |
| 发布 / 质量门（`zig build gate`） | [release_and_quality_gates.md](release_and_quality_gates.md) |
| 模块市场（本地目录 phase 1） | [module_marketplace.md](module_marketplace.md) |
| 反代 + `force_connection_close` | [reverse_proxy.md](reverse_proxy.md) |
| 数据层 A `DB` / 数据层 B `zent` | [database.md](database.md) · [zent.md](zent.md) |
| Org SaaS 业务框（auth/billing/todo） | [saas_kit.md](saas_kit.md) · `examples/zfsaas/` · `zig build run-zfsaas` |
| L3 异步：同 TX Outbox → Bus | [outbox.md](outbox.md) · [bus.md](bus.md) · [progressive_architecture.md](progressive_architecture.md) |
| Messaging 连接器 | [nats.md](nats.md) · [robustmq.md](robustmq.md) |
| WebSocket / OAuth2 / AI runtime | [websocket.md](websocket.md) · [oauth2.md](oauth2.md) · [ai.md](ai.md) |
| 生产契约打分与清单 | [`PRODUCTION_AUDIT.md`](../PRODUCTION_AUDIT.md) |
| 安全默认值 | [`SECURITY.md`](../SECURITY.md) |
| Agent 硬规则 | [`AGENTS.md`](../AGENTS.md) · [ai-quickstart.md](ai-quickstart.md) |

---

## 2. 能力时间线（写代码时用）

以 **合并进 `main` 的能力** 为准。新项目按「当前行」写；读旧示例时对照版本。

| 时段 | 版本 | 写应用时默认采用 |
|------|------|------------------|
| 2026-12-24 | **0.28.17** | 全仓 12 轮安全 / 内存 / 并发审计修复：外部整数先钳制再 `@intCast`；shell 改 argv；动态 SQL 标识符白名单；HTML/JSON 统一转义；常量时间比较；迭代式正则；`defer` 顺序防死锁。逐条见 [§6 健壮性经验](#6-健壮性经验02817-全仓审计沉淀) |
| 2026-12-03 | **0.28.16** | Release/CI：macOS runner 饥饿时仍发布 linux + 源码包；`test-macos` soft-fail |
| 2026-12-02 | **0.28.15** | `build.zig` 测试 runner：`addRunFile` → **`addRunArtifact`**（0.17.1 spike 绿）；`.life` fingerprints 回填；idle BASELINE 仍延期 |
| 2026-12-02 | **0.28.14** | 文档对齐：#25017 已在 0.17.1 修好（默认仍 force-close，等 KA soak）；基线 skip **18**；`doc/zent.md` 暴露 zent **Modify/Scan/GroupBy+Aggregate**；zent-shop 报告端点；扩充 `benchmark/run_ka_soak.sh` |
| 2026-12-02 | **0.28.13** | zent **v0.97.6**；release 源码包 `zfinal-vX.Y.Z.tar.gz`（[#10](https://github.com/chy3xyz/zfinal/issues/10)） |
| 2026-12-01 | **0.28.12** | Zig **0.17.1** 钉版：`.zig-version` / `minimum_zig_version` / zf 模板 / 示例 `build.zig.zon` → `0.17.1`；Expect 100-continue / LoggingInterceptor / KA soak 雏形 |
| 2026-10-05 | **0.28.2** | 安全+并发修复：PocketBase 示例全量参数化 + 服务端管理员会话；WS 握手远程 panic、弱随机（std.Io.random）、AI 类型混淆、MySQL 截断、多处资源泄漏、生产 JWT fail-closed；WS 连接引用计数+写锁、MQTT-TLS 悬垂、Redis/Kafka 加锁、停机取消点、slowloris deadline |
| 2026-10-04 | **0.28.1** | Zig **0.17.0 stable** 适配：工具链钉版 `0.17.0-dev.2151` → 发布版 `0.17.0`（`.zig-version`）；修复 `benchmark/sockread_io.zig`（std 0.17.0 的 `Stream.read` 无法编译，改用 `readWithControl`）；生成 Dockerfile 模板与 zfsaas 最低 Zig 同步为 `0.17.0` |
| 2026-09-14 | **0.27.0** | **破坏性**：`DB.affectedRows` → `!i64`（加 `try`）；`SessionStore.getSession` → 调用方持有的 `Snapshot`（不再返回 `*Session`，修 UAF）；`createSession` 返回调用方所有的 id；新增 `Template`/`TemplateManager`/`RenderEngine` 导出与 `\|escape` 过滤器；`HttpClient.timeout_ms` 生效；`Logger`/`KafkaConsumer` 并发修复；路由 param cache O(1)；CI 增 ReleaseSafe job、Actions 钉 SHA、`release.yml` 发布 GitHub Release |
| 2026-09-13 | **0.26.1** | Zig `0.17.0-dev.1970` 兼容：`io.operate(.net_write)` 取代被移除的 `VTable.netWrite`；RS256 `verify` 改为指针签名；`@hasDecl` 变为可见性感知（`renderPage` 的 item `deinit` 必须 `pub`，否则静默泄漏）；`.zig-version` 前移到 1970 |
| 2026-09-13 | **0.26.0** | 工具链单源 `.zig-version`（CI/Docker 同源）；`zf g` 走 safeWrite + `@generated` + `ai-edit-zone` 契约；`--dry-run` 无副作用、用法错误非零退出；manifest 与真实 zone 一致 + `schemas/*.json`；保留字/非 ASCII 列名 `@"..."` 净化；`safeWrite` 原子写 + `.bak`；运行时修复（提交失败回滚 / token 加锁 / XFF 取最右 / body 一次性 / 路由 key 溢出）；`zf check` 覆盖单文件布局 |
| 2026-08-27 | **0.25.0** | 连接池并发压力回归 + 优雅关闭回归；`Context` 生命周期相位契约（body 重复读在 Debug 下 panic）；`zf crud:sql` DDL 失败诊断；生成器错误示例提示；SQLite 并发写（FULLMUTEX / shared-cache / busy_timeout）修复 |
| 2026-08-15 | **0.24.0** | `WsFanout` 多实例 WebSocket fanout（Queue mailbox → WS sink）；`RedisRateLimiter` 分布式固定窗口限流（fail-closed） |
| 2026-08-02 | **0.20.15** | KeyPool / ProviderRegistry；MCP client（stdio+HTTP/SSE、resources/prompts、id 缓冲）；`RedisCooldownStore`；DeepSeek `deepseek-v4-flash`；`zf ai` Anthropic |
| 2026-08-02 | **0.20.14** | `zf doctor` / `check --practice` / catalog help / routes cache / Release zf artifacts / ZfTool schema 对齐；请求路径内存泄漏修复 |
| 2026-08-02 | **0.20.13** | 修复 `toOpenAiFunctionsAlloc` tools JSON（DeepSeek/OpenAI Agent+tools） |
| 2026-08-02 | **0.20.12** | L3：`DbOutbox.drainOnce`（SQLite/PG/MySQL）→ `Bus`；CI `messaging-live`；`ZF_OUTBOX_DB` / `OAUTH2_LIVE`；WS `tickIdle`；P2P HMAC；`zf check --prod` 租户/Outbox 启发式；文档枢纽刷新 |
| 2026-07-31 | **0.20.11** | `zent` v0.12.1 — Linux CI gate 绿（build runner 无 libc `stat`） |
| 2026-07-31 | **0.20.10** | 产品化 `zig build gate` / `zf release-check --strict`；模块市场 phase 1（`zf market`） |
| 2026-07-31 | **0.20.9** | Smart routing（`actions.zig`）；Axum 风格 State/extract/`failHttp`；拦截器 **caller-owned `*const Cfg`**；OpenAPI 实体 DTO；信封默认 HttpError（见 ADR-013） |
| 2026-07-23 | 0.20.4–0.20.8 | `zf g port` + ports-l2/l3；zone merge regen；JWT RS256；RobustMQ rebalance；MQTT TLS；**保持** `force_connection_close=true`；idle/write timeout 真生效 |
| 2026-07-22 | 0.20.2–0.20.3 | `zf new` 远程依赖；migrate/seed 多驱动；`queryCached`（PG/MySQL） |
| 更早 0.13–0.19 | — | Fiber Server（ADR-001）、zent、NATS/RobustMQ 稳定面、Metrics 路由类等已落地；细节以 CHANGELOG 为准 |

### 仍未「默认打开」的（运维约束，不是弃用）

| 项 | 实践 |
|----|------|
| 应用侧 keep-alive | 生产 **保持** `force_connection_close=true`；客户端复用放反代（[reverse_proxy.md](reverse_proxy.md) §9；#25017 已在 0.17.1 修好，翻转仍等 soak） |
| zapi `{code,msg,data}` | **应用层**成败统一；框架默认不翻（[api_envelope.md](api_envelope.md)） |
| Zig 0.17 stable | 已钉发布版 `0.17.1`（仓库根 `.zig-version`，CI/Docker 同源）；升级工具链时同步该文件 |

---

## 3. 绿场默认栈（2026-08 / v0.27.0+）

一条「今天新建项目」的推荐路径：

```
schema.sql | schema.zent
    → zf crud:sql|zent --json
    → （可选）actions.zig + zf routes --json
    → 只改 ai-edit-zone；错误用 return error.* / failHttp
    → main：Metrics + RequestId + SecurityHeaders + JWT/CORS（caller-owned cfg）
    → force_connection_close=true + 反代 TLS
    → L3 需要异步时：领域写同 TX → DbOutbox.append；worker drainOnce → Bus
    → zf check [--prod] && zig build gate-quick
```

| 层 | 默认选择 |
|----|----------|
| 数据 | 平 CRUD → `DB`+`zf crud:sql`；图/电商 → `zent`+`zf crud:zent`（**一模块不混驱动**） |
| 路由 | 新模块优先 `actions.zig`；存量手写 `app.get` 可暂留，勿两套真源 |
| HTTP | `HttpError` + `extract.*`；需要 Axum 味再加 State/Extension/stock |
| 信封 | 公开 API → A（`err`/`msg`）；中式 BFF → B（zapi，成败同形） |
| 规模 | 先 L0/L1（`examples/production`）；多实例再 L2 ports；千万准备再 L3 |
| L3 异步 | **Outbox 同 TX**（[outbox.md](outbox.md)）+ **Bus**（[bus.md](bus.md)）；勿用 Bus 替代持久意图 |

---

## 4. 决策记录（ADR）速查

| ADR | 主题 |
|-----|------|
| 001 | Fiber Server（单一并发模型） |
| 002 | CSPRNG |
| 003–004 | experimental → stable 插件 |
| 011 | Smart routing |
| 012 | Axum-style HTTP ergonomics |
| 013 | JSON 信封默认保持 HttpError |
| 014 | 产品化质量 / 发布门 |
| 015 | 模块市场：本地目录优先 |

目录：[`.life/decisions/`](../.life/decisions/)。

---

## 5. 提交前最小清单

```bash
zf check                 # 应用仓；生产示例加 --prod
zig build gate-quick     # 或完整：zig build gate / zf gate
# 等价拆分：zig build && zig build test && zig build test-zf && zig fmt --check …
```

打 tag 前：`zf release-check`（见 [release_and_quality_gates.md](release_and_quality_gates.md)）。

生产额外：[`PRODUCTION_AUDIT.md`](../PRODUCTION_AUDIT.md) 部署契约（含 L3 Outbox）+ [`benchmark/BASELINE.md`](../benchmark/BASELINE.md)。

---

## 6. 健壮性经验（0.28.17 全仓审计沉淀）

0.28.17 前后做了 12 轮全仓 bug / 安全 / 内存 / 并发审计，修复集中在下面这些反复出现的模式。写应用代码时可以直接当检查表用；每条都附带框架内已修复的参考位置，可以对照看正确写法。

### 6.1 高频风险对照表

| 风险类别 | 错误写法（已踩过的坑） | 推荐写法 | 参考实现 |
|----------|------------------------|----------|----------|
| **外部整数直接 `@intCast`** | `const page: usize = @intCast(raw_page);`，客户端传 `?page=-1` 即在 Debug/ReleaseSafe 下 panic（DoS） | 先钳制再转换：`@intCast(@max(raw, 1))`，上限用 `@min(..., 1000)` | `tools/zf/codegen.zig`、`examples/zfsaas/backend/src/modules/todo/handler.zig` |
| **shell 拼命令** | `sh -c "curl ... " ++ user_input` | 用 argv 数组直接 spawn（`std.process.run`），不经 shell 解析；不要为 TLS 调试加 `-k` 留在代码里 | `src/aichat/client.zig`、`src/aichat/service.zig` |
| **固定临时文件名** | `/tmp/app_req.json` 被多进程同时写，互相覆盖 / 符号链接攻击 | 请求体放内存；必须落盘时用随机名 + 独占创建 | `src/aichat/client.zig` |
| **用户输入拼动态 SQL** | 表名 / 列名 / PRAGMA 直接字符串拼接 | 标识符走白名单（`isValidIdentifier`）；不能参数化的部分必须转义并加引号 | `examples/pocketbase/src/util.zig`（`isValidIdentifier`）、`tools/zf/cmd_crud.zig` |
| **系统表可被业务访问** | 按前缀放行，`_admins`、`_api_tokens`、`sqlite_*` 被当作普通集合暴露 | 集合名白名单：拒绝 `_` 前缀与 `sqlite_` 前缀 | `examples/pocketbase/src/util.zig`（`isValidCollectionName`） |
| **路径遍历** | 直接拼接用户给的 `path` 后写文件 | `isSafeRelativePath`：拒绝空、绝对路径、`..`、`\`、`\0`、空段；并加遍历测试 | `tools/zf/market_util.zig` |
| **HTML / JSON 手拼** | `"<td>" ++ value ++ "</td>"`、`{"msg":"{s}"}` | 统一用 `appendHtmlEscaped` / `appendJsonEscaped`；错误信息也要转义 | `examples/pocketbase/src/util.zig`、`examples/pocketbase/src/controller/api/record_api.zig` |
| **秘密比较非常数时间** | `std.mem.eql` 比较 HMAC / 签名 | `std.crypto.timing_safe.eql`；多个 `v1=` 签名要逐个比较 | `examples/zfsaas/backend/src/modules/billing/service.zig`、`src/auth/jwt.zig` |
| **用户可控正则递归回溯** | 递归通配符匹配，长输入栈溢出 / 指数耗时 | 迭代实现 O(N·M)，并写 ReDoS 回归测试 | `src/kit/regex_kit.zig` |
| **空模式死循环 / 除零** | `replace(str, "", x)`、`count == 0`、`max_parallel == 0` 进入无限循环 | 入口处显式判空 / 用 `@max(x, 1)` 钳制，并有边界测试 | `src/kit/str_kit.zig`、`src/ai/hierarchy.zig`、`tools/zf/cmd_bench.zig` |
| **协议变长整数溢出** | `var shift: u5`，`shift += 7` 在恶意 varint 下溢出 panic | 循环变量用更宽类型计算后再 `@intCast`；超长 varint 返回错误 | `src/plugin/robustmq.zig` |
| **数组下标 / 切片边界** | 解析 `n` 个字节时不检查剩余长度 | 每次读取前检查 `offset + len <= buf.len`；长度字段先验上限 | `src/plugin/robustmq.zig`（`parseMemberAssignment`、`parseJoinGroupResponse`） |
| **短读被当 EOF 提前返回** | `if (n < want) return .ok;` 导致未读完的 body 被误判完成 | 只在明确 EOF 时返回，否则继续读或报错 | `src/core/keepalive_safety.zig` |
| **空切片反向 / 下溢** | `array.len - 1` 在 `len == 0` 时下溢 | 先判 `len < 2` 直接返回 | `src/kit/array_kit.zig` |
| **负时间戳 / 超大 sleep** | 负值直接进入格式化；毫秒转换溢出 | 入口 clamp 到合法范围（`@max(0, ts)`、`maxInt(i64)`） | `src/kit/time_kit.zig` |
| **环境变量 key/value 越界** | 未校验长度直接 `setenv` | 先校验长度与字符集，返回 `InvalidEnvKey` / `InvalidEnvValue` | `src/kit/sys_kit.zig` |

### 6.2 内存与所有权

- **`errdefer` 与 `dupe` 成对**：每个 `dupe` / `append` / 打开资源后，紧跟 `errdefer` 释放。多步构造时，链式 `errdefer` 比最后统一释放更安全。参考 `tools/zf/csql_pg.zig`、`src/generator/generator.zig`。
- **先赋新值，再释放旧值**：`x = try dupe(new); free(old)`，而不是先 `free(old)` 再 `dupe`，否则 OOM 时对象处于已释放状态（双释放）。参考 `tools/zf/zf_db.zig`（`parsePgDsn` / `parseMyDsn`）。
- **迭代器返回的切片不可长期持有**：需要跨迭代保存的名字要 `dupe` 到自己的分配器里。参考 `tools/zf/cmd_market.zig`（`moduleSrcIn`）。
- **失败路径关闭句柄**：`sqlite3_open` 失败也要 `sqlite3_close`；`sqlite3_free` 释放 `err_msg`。参考 `tools/zf/zf_db.zig`。
- **Zig 0.17 unmanaged 容器**：`std.ArrayList(T).empty` 配合每次 `append(allocator, ...)`，`toOwnedSlice(allocator)` 交出所有权。参考 `src/kit/array_kit.zig`。
- **C API 需要 `\0` 结尾**：用 `allocSentinel` + `@memcpy`（不要 `dupeZ` 旧写法），`PQconnectdbParams` / `sqlite3_prepare_v2` 都适用。参考 `tools/zf/csql_pg.zig`（`dupeZ` helper）、`tools/zf/cmd_crud.zig`。
- **不要 `@constCast` 掩盖只读问题**：`std.Io.Writer.fixed` 直接接受可写缓冲区，不需要强转。参考 `tools/zf/cmd_market.zig`（`fetchCatalog`）。

### 6.3 并发与生命周期

- **`defer` 顺序就是锁与线程的顺序**：两个独立 `defer` 会按 LIFO 反向执行，容易出现「先 join 等线程，线程却在等 shutdown 信号」的死锁。把相关动作放进**同一个** `defer { requestShutdown(); thread.join(); }` 块里，显式写出顺序。参考 `src/core/oneshot.zig`。
- **先全部 spawn，再统一 join**：边 spawn 边 join 会把并发压测退化成串行。参考 `tools/zf/cmd_bench.zig`（`handleBench`）。
- **注册 / 重订阅要防 UAF 与 double-free**：替换旧资源前，先在本地保存旧指针，成功替换后再释放；OOM 路径不能重复释放同一块内存。参考 `src/plugin/robustmq.zig`。
- **`@fieldParentPtr` 的字段类型要核对**：偏移算错会静默读到错误对象。参考 `src/core/static_admin.zig`。
- **共享状态加锁要覆盖完整读-改-写**：只锁写不锁读仍会竞争。加锁实现可对照 `src/plugin/cache.zig`、`src/plugin/redis.zig`。

### 6.4 错误处理

- **不吞错**：`catch {}` 只允许出现在明确可忽略的清理路径，并注释原因。业务错误必须向上返回或写日志。
- **OOM 也要回滚**：事务 `begin` 后任何一步失败都要 `rollback`；提交失败后要回滚内存状态。参考 `doc/outbox.md` 的同事务约定。
- **SQL 错误是噪声还是 bug**：测试里的 `SQLite step failed: UNIQUE constraint failed` 是故意的约束测试；生产路径里出现要当 bug 处理。

### 6.5 应用开发自检清单

合并前逐条确认（每条都能在框架源码里找到对应写法）：

1. 所有来自 query / body / header 的整数，`@intCast` 前是否已钳制？
2. 所有拼进 SQL 的标识符是否走白名单或转义？
3. 所有拼进 HTML / JSON 的字符串是否经过转义函数？
4. 任何 `path` / `name` 参数是否经过 `isSafeRelativePath` 类检查？
5. 秘密比较是否使用 `std.crypto.timing_safe.eql`？
6. 是否调用了 shell？如果有，能否改成 argv？
7. `defer` 与线程 / 锁的释放顺序是否经过推演？
8. 每个 `dupe` / 打开资源是否有对应的 `errdefer`？
9. 用户可控的循环 / 递归是否有上限和空输入保护？
10. 每个修复是否配有回归测试（边界值、恶意输入、OOM）？

提交前跑：`zig build gate-quick`；涉及数据库驱动时加 `zig build test -Ddriver_pg=true -Ddriver_mysql=true`。

---

## 7. 一句话

**按 v0.27.0+ 能力写：生成器定骨架，三层定方向，路由用 actions，错误用 HttpError，拦截器 cfg 自持有，规模按 L0→L3 只换装配（L3 用 Outbox→Bus）；合并前走 `zig build gate`；keep-alive 与 zapi 默认不翻，用文档与 ADR 锁边界。**
