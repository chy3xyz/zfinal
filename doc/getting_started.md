# Getting started with ZFinal

ZFinal is an AI-first Zig web framework. This page gets a new app running on **Zig 0.17.1**.

Chinese overview: [README_CN.md](../README_CN.md). Agent path: [ai-quickstart.md](ai-quickstart.md).

## 1. Requirements

- **Zig 0.17.1** (see repo-root `.zig-version`)
- SQLite (default). Optional: libpq / libmysqlclient
- macOS or Linux (Windows via WSL)

## 2. Build the CLI

```bash
git clone https://github.com/chy3xyz/zfinal.git
cd zfinal
zig build install-zf
export PATH="$PATH:$(pwd)/zig-out/bin"
zf version
```

## 3. Create a project

```bash
zf new myapp
cd myapp
zig build run
```

`zf new` scaffolds `build.zig`, `build.zig.zon`, `src/`, AI skills, and CI. The generated app depends on the ZFinal **release tarball** (plain HTTPS).

## 4. Add CRUD from SQL

```bash
cat > schema.sql << 'EOF'
CREATE TABLE users (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    username TEXT UNIQUE NOT NULL,
    email TEXT NOT NULL
);
EOF

zf crud:sql schema.sql --json
# Edit only // ── ai-edit-zone: … blocks
zf check && zig build test
zig build run
```

Graph-heavy domains (shop / social): `zf crud:zent schema.zent --json`. See [zent.md](zent.md).

## 5. Where to go next

| Goal | Doc |
|------|-----|
| 5-minute AI walkthrough | [ai-quickstart.md](ai-quickstart.md) |
| CLI reference | [zf_cli.md](zf_cli.md) |
| Production contract | [../PRODUCTION_AUDIT.md](../PRODUCTION_AUDIT.md) |
| Doc map | [index.md](index.md) |
