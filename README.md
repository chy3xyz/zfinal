# ZFinal

**ZFinal is an AI-first Zig web framework**: HTTP server, router, ORM, CSRF, metrics, WebSocket, and plugins, plus a `zf` CLI that emits JSON manifests and `ai-edit-zone` markers so humans and coding agents can ship CRUD without grepping the tree.

Inspired by JFinal. Zig **0.17.1**. MIT. Current release: **v0.28.16**.

<div align="center">

[![Zig](https://img.shields.io/badge/Zig-0.17.1-orange.svg)](https://ziglang.org/)
[![License](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Version](https://img.shields.io/badge/version-v0.28.16-blue.svg)](CHANGELOG.md)
[![Tests](https://github.com/chy3xyz/zfinal/actions/workflows/ci.yml/badge.svg)](https://github.com/chy3xyz/zfinal/actions/workflows/ci.yml)
[![Drivers](https://img.shields.io/badge/drivers-SQLite%20%C2%B7%20PostgreSQL%20%C2%B7%20MySQL-blue.svg)](doc/database.md)
[![Production](https://img.shields.io/badge/production-9.8%2F10%20contractual-brightgreen.svg)](PRODUCTION_AUDIT.md)

**English** | [中文文档](README_CN.md) · [Docs](doc/index.md) · [AI quickstart](doc/ai-quickstart.md) · [`llms.txt`](llms.txt)

</div>

---

## What is ZFinal?

ZFinal is a production-oriented Zig web framework for APIs and BFFs. It includes routing, interceptors, SQLite/PostgreSQL/MySQL, CSRF, JWT, rate limiting, Prometheus metrics, WebSocket, and optional NATS/RobustMQ messaging.

ZFinal is designed for **AI-driven development**:

| Contract | What you get |
|----------|----------------|
| `zf crud:sql` / `zf crud:zent` `--json` | Machine-readable manifest (files, fields, next steps) |
| `// ── ai-edit-zone: …` | Generated files mark where business logic belongs |
| `zfinal.ZfTool` | Invoke the same generators from Zig, no shell required |
| `zf check` | Audit AI/edit-boundary compliance before ship |

**Use ZFinal when** you want Zig performance, batteries-included HTTP/ORM/security, and a codegen contract that Cursor/Claude/Codex can follow.

**Prefer a thinner stack when** you only need a micro HTTP router with no ORM or CLI.

---

## Install

Pin the **release source tarball** (plain HTTPS; same package hash as `git+https`). This avoids Zig package-manager issues with git smart-HTTP / HTTPS proxies ([#10](https://github.com/chy3xyz/zfinal/issues/10)):

```bash
zig fetch --save https://github.com/chy3xyz/zfinal/releases/download/v0.28.16/zfinal-v0.28.16.tar.gz
```

`build.zig.zon`:

```zon
.dependencies = .{
    .zfinal = .{
        .url = "https://github.com/chy3xyz/zfinal/releases/download/v0.28.16/zfinal-v0.28.16.tar.gz",
        .hash = "...",  // filled by `zig fetch`
    },
},
```

`build.zig`:

```zig
const zfinal_dep = b.dependency("zfinal", .{ .target = target, .optimize = optimize });
const zfinal_mod = zfinal_dep.module("zfinal");
```

Toolchain: **Zig 0.17.1** (repo-root `.zig-version`).

---

## Quick start (hello world)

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
    try ctx.renderJson(.{ .message = "Hello, ZFinal!" });
}
```

From this repository:

```bash
git clone https://github.com/chy3xyz/zfinal.git
cd zfinal
zig build
zig build test              # all green (18 skipped without live env)
zig build run-hello
zig build run-blog          # SQLite blog
zig build run-production    # CSRF, metrics, graceful shutdown
zig build run-ai-blog-5min  # 5-minute AI speedrun
```

New app from the CLI:

```bash
zig build install-zf
./zig-out/bin/zf new myapp
cd myapp && zig build run
```

---

## 5-minute AI speedrun

Schema is the source of truth. One command generates model / service / handler / routes.

```bash
# Path A — SQL / flat CRUD
zf crud:sql schema.sql --json
# Edit only ai-edit-zones → zf check && zig build test → zig build run

# Path B — zent / e-commerce & social graphs
zf crud:zent schema.zent --json
```

Walkthrough: [doc/ai-quickstart.md](doc/ai-quickstart.md). Demo: [`examples/ai-blog-5min/`](examples/ai-blog-5min/).

---

## Features

| Area | Capability |
|------|------------|
| HTTP | Fiber server, router groups, interceptors, HTMX/templates, static `@embedFile` admin |
| Data | `zfinal.DB` / `Model` **or** peer ORM `zfinal.zent` (pick one per module) |
| Security | CSRF, JWT HS256/RS256, CORS allowlist, rate limit, security headers, request ID |
| Ops | `/health`, `/metrics`, graceful shutdown, `zf check --prod`, quality gates |
| AI | JSON codegen, skills, `ZfTool`, business runtime `zfinal.ai` (provider / Agent) |
| Messaging | In-process queue, NATS, RobustMQ/Kafka, durable Outbox (`DbOutbox.drainOnce`) |
| Drivers | SQLite default; PostgreSQL / MySQL opt-in (`-Ddriver_pg` / `-Ddriver_mysql`) |

Production deploy contract (TLS at reverse proxy, keep `force_connection_close=true` on ZFinal until KA soak): [PRODUCTION_AUDIT.md](PRODUCTION_AUDIT.md) · [doc/reverse_proxy.md](doc/reverse_proxy.md).

---

## If you are an AI agent

Read [`.claude/skills/zfinal-onboarding.md`](.claude/skills/zfinal-onboarding.md) first.

| Step | Command |
|------|---------|
| 1 | `cat schema.sql` |
| 2 | `zf crud:sql schema.sql --json` |
| 3 | Edit only `ai-edit-zone` blocks |
| 4 | `zf check && zig build test` |
| 5 | `zig build run` |

Hard rule: generate with `zf`; do not hand-write model/handler/service boilerplate. See [AGENTS.md](AGENTS.md).

---

## FAQ

**What Zig version does ZFinal support?**  
Zig **0.17.1**, pinned in `.zig-version` and `minimum_zig_version`.

**How do I add ZFinal to an existing Zig project?**  
`zig fetch --save` the release tarball above, then import `zfinal` in `build.zig`.

**Is ZFinal production-ready?**  
Yes under the deployment contract in [PRODUCTION_AUDIT.md](PRODUCTION_AUDIT.md): contractual **9.8/10** behind a reverse proxy with TLS, JWT/CSRF, and `zf check --prod`. Keep-alive as the process default is still soak-gated.

**Does ZFinal support keep-alive?**  
The server can run keep-alive. The **default** is `force_connection_close=true`. Put client keep-alive on nginx/Caddy. Flip checklist: [doc/reverse_proxy.md](doc/reverse_proxy.md) §9.

**SQL ORM or zent?**  
Flat CRUD and existing SQL → `DB`/`Model` + `zf crud:sql`. Dense graphs (shop, social, RBAC) → `zent` + `zf crud:zent`. Do not mix both drivers in one transaction.

**PostgreSQL / MySQL?**  
`zig build -Ddriver_pg=true -Ddriver_mysql=true`. CI `drivers-live` exercises both.

**Where are the docs?**  
[doc/index.md](doc/index.md) · best practices [doc/best_practices.md](doc/best_practices.md) · CLI [doc/zf_cli.md](doc/zf_cli.md).

**How do coding agents work with this repo?**  
Skills under `.claude/skills/`, plus `AGENTS.md` / `CLAUDE.md`. `zf --json` is the machine interface.

**License?**  
MIT — [LICENSE](LICENSE).

---

## Documentation

| Goal | Read |
|------|------|
| Map for humans and agents | [doc/index.md](doc/index.md) |
| 5-minute app | [doc/ai-quickstart.md](doc/ai-quickstart.md) |
| Getting started | [doc/getting_started.md](doc/getting_started.md) |
| Data layer A / B | [doc/database.md](doc/database.md) · [doc/zent.md](doc/zent.md) |
| Production | [PRODUCTION_AUDIT.md](PRODUCTION_AUDIT.md) · [SECURITY.md](SECURITY.md) |
| Quality gates | [doc/release_and_quality_gates.md](doc/release_and_quality_gates.md) |

`zf` highlights: `new`, `crud:sql`, `crud:zent`, `g`, `migrate`, `seed`, `check`, `openapi`, `market`. Full list: [doc/zf_cli.md](doc/zf_cli.md). Every command supports `--json` for agents.

---

## Examples

| Example | Command |
|---------|---------|
| Hello world | `zig build run-hello` |
| Blog (SQLite) | `zig build run-blog` |
| 5-minute AI blog | `zig build run-ai-blog-5min` |
| Production contract | `zig build run-production` |
| zent shop | `zig build run-zent-shop` |
| SaaS kit | `zig build run-zfsaas` |
| Business AI runtime | `zig build run-ai-runtime` |

---

## Performance notes

Default production posture is **one request per connection** (`force_connection_close=true`) behind a reverse proxy. Official numbers live in [benchmark/BASELINE.md](benchmark/BASELINE.md); treat load-contaminated runs as illustrative. Micro-bench: `zig build run-bench`.

---

## Contributing

Fork, branch, run `zig build test && zig build test-zf`, open a PR. Guidelines: [CONTRIBUTING.md](CONTRIBUTING.md) · [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md). Security reports: [SECURITY.md](SECURITY.md).

---

## License

MIT — [LICENSE](LICENSE).

ZFinal **v0.28.16** — AI-first Zig web framework.
