# ZFinal DB Layer

## Configuration

```zig
const zfinal = @import("zfinal");

// SQLite (file)
const config = zfinal.DBConfig.sqlite("data.db");

// SQLite (in-memory)
const config = zfinal.DBConfig.sqliteMemory();

// PostgreSQL
const config = zfinal.DBConfig.postgres("mydb", "user", "pass");

// MySQL
const config = zfinal.DBConfig.mysql("mydb", "user", "pass");

// Full config
const config = zfinal.DBConfig{
    .db_type = .postgres,
    .host = "db.example.com",
    .port = 5432,
    .database = "mydb",
    .username = "app",
    .password = "secret",
    .max_connections = 10,
};
```

## Connection

```zig
var db = try zfinal.DB.init(allocator, config);
defer db.deinit();

// Health check
if (!db.ping()) return error.DbDown;

// Raw exec (DDL, simple statements)
try db.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)");

// Parameterized exec (safe against SQL injection)
try db.execParams("INSERT INTO users (name, age) VALUES ($1, $2)", &.{
    zfinal.SqlParam{ .text = "Alice" },
    zfinal.SqlParam{ .int = 30 },
});

// Query with results
var result = try db.query("SELECT id, name, age FROM users");
defer result.deinit();
while (result.next()) {
    const row = result.currentRow().?;
    const name = row.getText(1); // column index
    const age = try row.getInt(2);
}

// Query with parameters
var result = try db.queryParams("SELECT * FROM users WHERE age > $1", &.{
    zfinal.SqlParam{ .int = 18 },
});
defer result.deinit();
```

## SqlParam Types

| Type | Constructor | Example |
|------|-----------|---------|
| int | `.{ .int = 42 }` | Integer values |
| real | `.{ .real = 3.14 }` | Floating point |
| text | `.{ .text = "hello" }` | Strings |
| blob | `.{ .blob = &.{0xDE, 0xAD} }` | Binary data |
| null | `.{ .null = {} }` | SQL NULL |

**Placeholder syntax**: PostgreSQL uses `$1, $2, ...`, SQLite and MySQL use `?`.

## Model (ORM)

```zig
const User = struct { id: i64, name: []const u8, age: i64 };
const UserModel = zfinal.Model(User, "users");

// Insert
var user = UserModel.Instance{
    .id = null, // auto-increment
    .data = .{ .id = 0, .name = "Bob", .age = 25 },
};
try user.insert(&db);

// Find by ID
const found = try UserModel.findById(&db, user.id.?, allocator);
defer if (found) |f| f.deinit(allocator);

// Find all
const all = try UserModel.findAll(&db, allocator);
defer { for (all) |*it| it.deinit(allocator); allocator.free(all); }

// Update
user.data.age = 26;
try user.update(&db, user.id.?);

// Delete
try UserModel.deleteById(&db, user.id.?);

// Paginate
const page = try UserModel.paginate(&db, 1, 20, allocator);

// Count
const total = try UserModel.count(&db);
```

### Custom Primary Key

```zig
const Customer = struct { customer_id: i64, company: []const u8 };
const CustomerModel = zfinal.ModelWithPK(Customer, "crm_customers", "customer_id");
```

## Connection Pool

```zig
// init returns a heap pointer (*ConnectionPool) — keep it as a pointer.
var pool = try zfinal.ConnectionPool.init(allocator, config, 8);
defer pool.deinit();

// Background reaper: pings idle connections every N ms and replaces dead
// ones proactively. Recommended in production (30s default); without it,
// dead connections are only cleaned on acquire (first request pays the
// reconnect). startReaper is idempotent; pool.deinit() joins the thread.
try pool.startReaper(30_000);

// Acquire connection (returns *DB; waits up to acquire_timeout_ms)
var conn = try pool.acquire();
defer pool.release(conn) catch {};

_ = try conn.exec("SELECT 1");

// Manual health check (reaper runs this for you in the background)
pool.keepAlive();
```

Double `release` is rejected (`error.AlreadyReleased`) instead of corrupting
the available list; concurrency stress regressions live in `src/db/pool.zig`.

## ResultSet

```zig
var result = try db.query("SELECT id, name FROM users");
defer result.deinit();

// Column metadata
const n_cols = result.columnCount();
const col_name = result.columnName(0);

// Iterate
while (result.next()) {
    const row = result.currentRow().?;
    const id = try row.getInt(0);
    const name = row.getText(1);
    const is_null = row.getText(2) == null;
}
```

## Transactions

```zig
try db.exec("BEGIN");
errdefer db.exec("ROLLBACK") catch {};
try db.execParams("INSERT INTO users (name) VALUES ($1)", &.{SqlParam{ .text = "Alice" }});
try db.execParams("INSERT INTO orders (user_id) VALUES ($1)", &.{SqlParam{ .int = 1 }});
try db.exec("COMMIT");
```

## Driver-specific Build Flags

```bash
zig build -Ddriver_pg=true           # Enable PostgreSQL (requires libpq)
zig build -Ddriver_mysql=true        # Enable MySQL (requires libmysqlclient)
zig build test -Ddriver_pg=true -Ddriver_mysql=true  # All DB integration tests
```

## Declarative List Query + DTO (ADR-017)

Lists no longer need hand-built WHERE strings and `SqlParam[]` arrays. Use
`Model.Query` (fluent, compile-time column validation), `Context.bindQuery`
(declarative DTO binding), and `Context.renderPage` (unified paged JSON):

```zig
const PostModel = zfinal.Model(Post, "posts");

const Filters = struct {
    status: ?[]const u8 = null,
    views_min: ?i64 = null,
    q: ?[]const u8 = null,
    sort: ?enum { asc, desc } = null,
};

pub fn list(ctx: *zfinal.Context) !void {
    const db = try pool.acquire();
    defer pool.release(db) catch {};
    var f: Filters = .{};
    try ctx.bindQuery(&f);                       // ← B: params → struct (400 on bad values)
    var q = PostModel.Query.init(db, ctx.allocator);
    defer q.deinit();
    try q.textEq("status", f.status);            // ← A: comptime-validated columns
    try q.gte("views", f.views_min);
    try q.likeAll(&.{ "title", "content" }, f.q);
    try q.orderBy("id", f.sort orelse .desc);
    const page = try ctx.getParaToLongDefault("page", 1);
    try ctx.renderPage(                         // ← C: {data,total,page,size} + frees items
        try q.paginate(@intCast(page), 20, ctx.allocator),
        ctx.allocator,
    );
}
```

- Column names in `eq/gt/.../orderBy` are validated against the model's table
  struct at **compile time** — typos and injection-shaped names fail to build.
- `bindQuery` supported field types: `?i64`, `?i32`, `?f64`, `?bool`,
  `?[]const u8`, optional enums. Missing params keep struct defaults.
- `renderPage` serializes and frees: per-item `deinit(allocator)` (when the item
  type has one) + `Page.deinit()`.

For write endpoints, `Context.bindJson(&dto)` is the JSON-body twin of
`bindQuery`: it parses the request body into a struct (unknown fields ignored),
responds 400 on malformed JSON, and its string fields are owned by a
request-scoped arena freed at `Context.deinit` — so the DTO stays valid for the
whole handler with no manual `deinit`:

```zig
var dto: service.Data = .{};
try ctx.bindJson(&dto);          // parse + 400 + ownership handled
const instance = service.create(db, dto);
```

Response shortcuts and lookups:

- `ctx.ok(data)` → `200 {"data": ...}`
- `ctx.created(id)` → `201 {"ok": true, "id": ...}`
- Generated `service.getOr404(db, id, allocator)` — returns the `Instance` or
  throws `error.NotFound`, which `http_error` maps to a `404` envelope; the
  generated `show`/`delete` handlers use it (and `delete` now `deinit`s the
  fetched instance).

---

## Security & Performance Hardening

The `src/db/` SQL layer ships with the following production defaults and safety invariants:

### Security & Memory Safety
- **PostgreSQL conninfo escaping (`appendLibpqParam`)**: `host`, `dbname`, `user`, `password`, and `unix_socket` are always single-quoted with `\` and `'` escaped per libpq rules, preventing spaces/quotes in credentials from injecting libpq parameters (such as `sslmode=disable`). Credential buffers are zeroed (`@memset(..., 0)`) on every exit path (including MySQL `connect` errors).
- **PostgreSQL `DEALLOCATE` identifier quoting (`buildDeallocateSql`)**: Statement names double embedded `"` and emit a guaranteed NUL-terminated sentinel slice (`[:0]u8`) before calling `PQexec`.
- **PostgreSQL `queryIter`**: Dispatches async `PQsendQueryParams` before `PQsetSingleRowMode` + `PQgetResult` (per libpq's state machine contract).
- **SQLite binary/NUL fidelity & iterator safety**: `readSqliteCell` uses `sqlite3_column_bytes` instead of `strlen` so TEXT containing embedded `\x00` bytes is never silently truncated. `queryIter` binds text/blob parameters with `SQLITE_TRANSIENT`, allowing callers to free temporary parameter buffers before stepping the iterator.
- **Zero-UB error paths**: Driver column/cell `errdefer` cleanups track `filled_cols` / `filled_cells` so mid-row OOM never frees uninitialized memory. Fixed path/credential buffers use `bufPrintSentinel` to avoid 1-byte off-by-one overflow.
- **Safe pagination & `QueryBuilder.count()`**: `Model.paginate` and `QueryBuilder.page` clamp `page < 1` / `size == 0` to `1` and guard `(page - 1) * size` against integer overflow (`error.InvalidPagination` instead of `assert` panic DoS). `QueryBuilder.count()` strictly omits `ORDER BY` / `LIMIT` / `OFFSET`.
- **Thread-safe `ConnectionPool.keepAlive()` & `discard()`**: `keepAlive` pops one idle connection at a time (exclusive ownership) before pinging outside the pool mutex, eliminating concurrent handle use and UAF races with `acquire()`. Failed transaction rollbacks call `pool.discard(conn)` instead of returning a dirty session to `available`.

### Performance Defaults
- **SQLite per-connection Prepared Statement LRU cache**: `SQLiteDB` caches up to 64 compiled `*sqlite3_stmt` handles per connection (`stmt_cache_cap`), resetting & clearing bindings on release (`sqlite3_reset` + `sqlite3_clear_bindings`) so hot `execParams` / `queryParams` / `execMany` calls skip repeated SQL parsing & planning. WAL mode also sets `PRAGMA synchronous=NORMAL`, `PRAGMA temp_store=MEMORY`, and `PRAGMA cache_size=-16000`.
- **Hot-connection checkout (`ConnectionPool.idle_ping_threshold_ms`)**: Defaults to `30_000` ms. Connections returned within the threshold skip `ping()` on `acquire()`, eliminating an extra network RTT per checkout on MySQL/PostgreSQL pools (set to `0` to force per-acquire pings). `release()` wakes a single waiter (`cond.signal`) when `waiters > 0`, and `reaperLoop()` sleeps the full configured interval instead of pinging every second.
- **Low-allocation ORM & ResultSet**: `Model` CRUD uses comptime `?` SQL literals compatible across SQLite, MySQL, and PostgreSQL (zero per-call SQL heap formatting). `ResultSet.name_index` is built lazily only when `getCurrentRowMap()` is called on tables with `> 4` columns. PostgreSQL `translatePlaceholders` uses a stack buffer and `buildParams` allocates each formatted parameter once with `allocPrintSentinel`.

