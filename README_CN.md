# ZFinal

**ZFinal 是面向 AI 的 Zig Web 框架**：HTTP 服务、路由、ORM、CSRF、指标、WebSocket 与插件一应俱全；`zf` CLI 输出 JSON manifest 和 `ai-edit-zone` 标记，方便人类与编程智能体按契约交付 CRUD。

受 JFinal 启发。Zig **0.17.1**。MIT。当前版本：**v0.28.16**。

<div align="center">

[![Zig](https://img.shields.io/badge/Zig-0.17.1-orange.svg)](https://ziglang.org/)
[![License](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Version](https://img.shields.io/badge/version-v0.28.16-blue.svg)](CHANGELOG.md)
[![Tests](https://github.com/chy3xyz/zfinal/actions/workflows/ci.yml/badge.svg)](https://github.com/chy3xyz/zfinal/actions/workflows/ci.yml)
[![Production](https://img.shields.io/badge/production-9.8%2F10%20contractual-brightgreen.svg)](PRODUCTION_AUDIT.md)

[English](README.md) | **中文文档** · [文档索引](doc/index.md) · [5 分钟上手](doc/ai-quickstart.md) · [`llms.txt`](llms.txt)

</div>

---

## ZFinal 是什么？

ZFinal 是面向 API / BFF 的生产向 Zig Web 框架：路由、拦截器、SQLite / PostgreSQL / MySQL、CSRF、JWT、限流、Prometheus 指标、WebSocket，以及可选的 NATS / RobustMQ。

ZFinal 为 **AI 驱动开发** 设计：

| 契约 | 你得到什么 |
|------|------------|
| `zf crud:sql` / `zf crud:zent` `--json` | 机器可读 manifest（文件、字段、下一步） |
| `// ── ai-edit-zone: …` | 生成文件标明业务逻辑该写在哪 |
| `zfinal.ZfTool` | 在 Zig 进程内调用同一套生成器 |
| `zf check` | 发版前审计编辑边界 |

**适合**：要 Zig 性能、开箱即用的 HTTP/ORM/安全，并且希望 Cursor / Claude / Codex 按契约改代码。  
**更薄的栈更合适**：只要微型 HTTP 路由、不需要 ORM 或 CLI。

---

## 安装

优先钉 **release 源码包**（纯 HTTPS，package hash 与 `git+https` 相同），避开 git smart-HTTP / 代理问题（[#10](https://github.com/chy3xyz/zfinal/issues/10)）：

```bash
zig fetch --save https://github.com/chy3xyz/zfinal/releases/download/v0.28.16/zfinal-v0.28.16.tar.gz
```

`build.zig.zon`：

```zon
.dependencies = .{
    .zfinal = .{
        .url = "https://github.com/chy3xyz/zfinal/releases/download/v0.28.16/zfinal-v0.28.16.tar.gz",
        .hash = "...",  // `zig fetch` 自动填
    },
},
```

工具链：**Zig 0.17.1**（仓库根 `.zig-version`）。

---

## 快速开始

```zig
const std = @import("std");
const zfinal = @import("zfinal");

pub fn main(init: std.process.Init) !void {
    zfinal.io_instance.init(init);
    var app = zfinal.ZFinal.init(init.gpa);
    defer app.deinit();

    try app.get("/", index);
    try app.start();
}

fn index(ctx: *zfinal.Context) !void {
    try ctx.renderJson(.{ .message = "你好, ZFinal!" });
}
```

在本仓库：

```bash
git clone https://github.com/chy3xyz/zfinal.git
cd zfinal
zig build
zig build test              # 全部通过（无 live env 时 18 skipped）
zig build run-hello
zig build run-blog
zig build run-production
zig build run-ai-blog-5min
```

用 CLI 建新项目：

```bash
zig build install-zf
./zig-out/bin/zf new myapp
cd myapp && zig build run
```

---

## 5 分钟 AI 流程

Schema 是唯一真相。一条命令生成 model / service / handler / routes。

```bash
# 路径 A — SQL / 扁平 CRUD
zf crud:sql schema.sql --json
# 只改 ai-edit-zone → zf check && zig build test → zig build run

# 路径 B — zent / 电商与社交图
zf crud:zent schema.zent --json
```

Walkthrough：[doc/ai-quickstart.md](doc/ai-quickstart.md)。演示：[`examples/ai-blog-5min/`](examples/ai-blog-5min/)。

---

## 能力一览

| 领域 | 能力 |
|------|------|
| HTTP | Fiber 服务、路由组、拦截器、HTMX/模板、`@embedFile` 单文件后台 |
| 数据 | `zfinal.DB` / `Model` **或** 对等 ORM `zfinal.zent`（按模块二选一） |
| 安全 | CSRF、JWT HS256/RS256、CORS 白名单、限流、安全头、Request ID |
| 运维 | `/health`、`/metrics`、优雅关闭、`zf check --prod`、质量门 |
| AI | JSON 生成、skills、`ZfTool`、业务运行时 `zfinal.ai` |
| 消息 | 进程内队列、NATS、RobustMQ/Kafka、耐久 Outbox |
| 驱动 | 默认 SQLite；PG / MySQL 可选 |

生产部署契约（反代终结 TLS；ZFinal 默认保持 `force_connection_close=true` 直至 KA soak）：[PRODUCTION_AUDIT.md](PRODUCTION_AUDIT.md) · [doc/reverse_proxy.md](doc/reverse_proxy.md)。

---

## 如果你是 AI 智能体

先读 [`.claude/skills/zfinal-onboarding.md`](.claude/skills/zfinal-onboarding.md)。

| 步骤 | 命令 |
|------|------|
| 1 | `cat schema.sql` |
| 2 | `zf crud:sql schema.sql --json` |
| 3 | 只改 `ai-edit-zone` |
| 4 | `zf check && zig build test` |
| 5 | `zig build run` |

硬规则：用 `zf` 生成；不要手写 model/handler/service 样板。见 [AGENTS.md](AGENTS.md)。

---

## 常见问题

**支持哪个 Zig 版本？**  
**0.17.1**，钉在 `.zig-version` 与 `minimum_zig_version`。

**如何接入已有 Zig 项目？**  
对上面的 release tarball 执行 `zig fetch --save`，再在 `build.zig` 里 import `zfinal`。

**能否上生产？**  
在 [PRODUCTION_AUDIT.md](PRODUCTION_AUDIT.md) 的部署契约下可以：反代 + TLS、JWT/CSRF、`zf check --prod`，契约分 **9.8/10**。进程内 keep-alive 默认翻转仍等 soak。

**支持 keep-alive 吗？**  
服务可以跑 KA。**默认**是 `force_connection_close=true`。客户端复用放在 nginx/Caddy。翻转清单见 [doc/reverse_proxy.md](doc/reverse_proxy.md) §9。

**用 SQL ORM 还是 zent？**  
扁平 CRUD / 已有 SQL → `DB`/`Model` + `zf crud:sql`。图关系密（商城、社交、RBAC）→ `zent` + `zf crud:zent`。同一事务不要混两套驱动。

**PostgreSQL / MySQL？**  
`zig build -Ddriver_pg=true -Ddriver_mysql=true`。CI `drivers-live` 会跑这两套。

**文档在哪？**  
[doc/index.md](doc/index.md) · [doc/best_practices.md](doc/best_practices.md) · [doc/zf_cli.md](doc/zf_cli.md)。

**编程智能体怎么协作？**  
`.claude/skills/`，以及 `AGENTS.md` / `CLAUDE.md`。机器接口是 `zf --json`。

**许可证？**  
MIT — [LICENSE](LICENSE)。

---

## 文档

| 目标 | 阅读 |
|------|------|
| 人与智能体的地图 | [doc/index.md](doc/index.md) |
| 5 分钟做出应用 | [doc/ai-quickstart.md](doc/ai-quickstart.md) |
| 快速开始 | [doc/getting_started.md](doc/getting_started.md) |
| 数据层 A / B | [doc/database.md](doc/database.md) · [doc/zent.md](doc/zent.md) |
| 生产 | [PRODUCTION_AUDIT.md](PRODUCTION_AUDIT.md) · [SECURITY.md](SECURITY.md) |

`zf` 常用命令：`new`、`crud:sql`、`crud:zent`、`g`、`migrate`、`seed`、`check`、`openapi`、`market`。完整列表见 [doc/zf_cli.md](doc/zf_cli.md)。面向智能体请加 `--json`。

---

## 示例

| 示例 | 命令 |
|------|------|
| Hello world | `zig build run-hello` |
| 博客（SQLite） | `zig build run-blog` |
| 5 分钟 AI 博客 | `zig build run-ai-blog-5min` |
| 生产契约 | `zig build run-production` |
| zent 商店 | `zig build run-zent-shop` |
| SaaS kit | `zig build run-zfsaas` |
| 业务 AI 运行时 | `zig build run-ai-runtime` |

---

## 性能说明

生产默认姿态是反代之后 **每连接一个请求**（`force_connection_close=true`）。正式数字见 [benchmark/BASELINE.md](benchmark/BASELINE.md)；高负载下的脏数据仅作示意。微基准：`zig build run-bench`。

---

## 贡献

Fork → 分支 → `zig build test && zig build test-zf` → 开 PR。见 [CONTRIBUTING.md](CONTRIBUTING.md) · [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)。安全问题见 [SECURITY.md](SECURITY.md)。

---

## 许可证

MIT — [LICENSE](LICENSE)。

ZFinal **v0.28.16** — 面向 AI 的 Zig Web 框架。
