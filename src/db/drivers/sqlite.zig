const std = @import("std");
const DBConfig = @import("../config.zig").DBConfig;
const Cell = @import("../result.zig").Cell;
const Row = @import("../result.zig").Row;
const ResultSet = @import("../result.zig").ResultSet;
const SqlParam = @import("../sql_param.zig").SqlParam;

const c = @import("c_sqlite3");

// On ARM64, Zig 0.17 rejects casting `-1` (SQLITE_TRANSIENT) to a 4-byte-aligned
// C function pointer. Passing the destructor sentinel as `usize` matches the C
// ABI GPR register while letting SQLite copy transient text/blob buffers.
extern "c" fn sqlite3_bind_text(stmt: ?*c.sqlite3_stmt, idx: c_int, val: [*]const u8, len: c_int, destructor: usize) c_int;
extern "c" fn sqlite3_bind_blob(stmt: ?*c.sqlite3_stmt, idx: c_int, val: *const anyopaque, len: c_int, destructor: usize) c_int;
const SQLITE_DESTRUCTOR_STATIC: usize = 0;
const SQLITE_DESTRUCTOR_TRANSIENT: usize = std.math.maxInt(usize);

/// SQLite database driver with prepared statement support and per-connection
/// bounded LRU prepared-statement cache.
pub const SQLiteDB = struct {
    db: ?*c.sqlite3,
    allocator: std.mem.Allocator,
    last_changes: i32 = 0,
    stmt_cache: std.StringHashMapUnmanaged(StmtCacheEntry) = .empty,
    stmt_cache_cap: usize = 64,
    stmt_use_tick: u64 = 0,

    const StmtCacheEntry = struct {
        sql: []u8,
        stmt: *c.sqlite3_stmt,
        use_tick: u64,
    };

    const AcquiredStmt = struct {
        stmt: *c.sqlite3_stmt,
        cached: bool,
    };

    /// Open SQLite database
    pub fn open(allocator: std.mem.Allocator, config: DBConfig) !SQLiteDB {
        var db: ?*c.sqlite3 = null;

        // In-memory databases are per-connection by default: a pool of N
        // `:memory:` conns would give each its own empty DB. Shared-cache
        // memory mode (+ FULLMUTEX, set below) makes every pool connection
        // see the same in-memory database.
        const is_memory = std.mem.eql(u8, config.database, ":memory:") or
            std.mem.startsWith(u8, config.database, "file::memory:");

        var path_buf: [512]u8 = undefined;
        const path_z = if (is_memory)
            try std.fmt.bufPrintSentinel(&path_buf, "file::memory:?cache=shared", .{}, 0)
        else
            try std.fmt.bufPrintSentinel(&path_buf, "{s}", .{config.database}, 0);

        const rc = c.sqlite3_open_v2(path_z.ptr, &db, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_FULLMUTEX | c.SQLITE_OPEN_URI, null);
        if (rc != c.SQLITE_OK) {
            std.debug.print("SQLite open failed. rc={d} err={s} path={s}\n", .{ rc, c.sqlite3_errmsg(db), path_z.ptr });
            if (db) |d| _ = c.sqlite3_close(d);
            return error.DatabaseOpenFailed;
        }

        // Concurrent writers (pool with N conns → one shared file or shared
        // memory cache) need a busy timeout instead of failing instantly with
        // SQLITE_LOCKED/SQLITE_BUSY. 5s default; matches typical lock hold
        // times of transactional request handlers.
        if (db != null) {
            _ = c.sqlite3_busy_timeout(db, 5000);
            // WAL lets file-backed pool readers/writers on separate
            // connections overlap instead of serializing. No-op for :memory:.
            _ = c.sqlite3_exec(db, "PRAGMA journal_mode=WAL", null, null, null);
            // Safe with WAL (crash-safe, avoids extra per-commit fsync) + faster temp/page cache.
            _ = c.sqlite3_exec(db, "PRAGMA synchronous=NORMAL", null, null, null);
            _ = c.sqlite3_exec(db, "PRAGMA temp_store=MEMORY", null, null, null);
            _ = c.sqlite3_exec(db, "PRAGMA cache_size=-16000", null, null, null);
        }

        return SQLiteDB{
            .db = db,
            .allocator = allocator,
        };
    }

    /// Finalize all cached prepared statements (called automatically on close).
    pub fn clearStmtCache(self: *SQLiteDB) void {
        var it = self.stmt_cache.valueIterator();
        while (it.next()) |entry| {
            _ = c.sqlite3_finalize(entry.stmt);
            self.allocator.free(entry.sql);
        }
        self.stmt_cache.deinit(self.allocator);
        self.stmt_cache = .empty;
    }

    /// Close database
    pub fn close(self: *SQLiteDB) void {
        self.clearStmtCache();
        if (self.db) |db| {
            _ = c.sqlite3_close(db);
            self.db = null;
        }
    }

    fn acquireStmt(self: *SQLiteDB, sql: [:0]const u8) !AcquiredStmt {
        const db = self.db orelse return error.NotConnected;
        if (self.stmt_cache_cap > 0) {
            if (self.stmt_cache.getPtr(sql)) |entry| {
                self.stmt_use_tick +%= 1;
                entry.use_tick = self.stmt_use_tick;
                _ = c.sqlite3_reset(entry.stmt);
                _ = c.sqlite3_clear_bindings(entry.stmt);
                return .{ .stmt = entry.stmt, .cached = true };
            }
        }

        var stmt_opt: ?*c.sqlite3_stmt = null;
        var tail: [*c]const u8 = null;
        const rc = c.sqlite3_prepare_v2(db, sql.ptr, @intCast(sql.len + 1), &stmt_opt, &tail);
        if (rc != c.SQLITE_OK) {
            std.debug.print("SQLite prepare failed: {s}\n", .{c.sqlite3_errmsg(db)});
            return error.PrepareFailed;
        }
        const stmt = stmt_opt orelse return error.PrepareFailed;

        // Only cache single-statement queries when caching is enabled.
        const has_trailing = if (tail != null) blk: {
            const rest = std.mem.trim(u8, std.mem.span(tail), " \t\r\n;");
            break :blk rest.len > 0;
        } else false;

        if (self.stmt_cache_cap == 0 or has_trailing) {
            return .{ .stmt = stmt, .cached = false };
        }

        if (self.stmt_cache.count() >= self.stmt_cache_cap) {
            self.evictOldestStmt();
        }

        const owned_sql = self.allocator.dupe(u8, sql) catch {
            return .{ .stmt = stmt, .cached = false };
        };
        self.stmt_use_tick +%= 1;
        self.stmt_cache.put(self.allocator, owned_sql, .{
            .sql = owned_sql,
            .stmt = stmt,
            .use_tick = self.stmt_use_tick,
        }) catch {
            self.allocator.free(owned_sql);
            return .{ .stmt = stmt, .cached = false };
        };

        return .{ .stmt = stmt, .cached = true };
    }

    fn evictOldestStmt(self: *SQLiteDB) void {
        var oldest_key: ?[]const u8 = null;
        var oldest_tick: u64 = std.math.maxInt(u64);
        var it = self.stmt_cache.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.use_tick <= oldest_tick) {
                oldest_tick = kv.value_ptr.use_tick;
                oldest_key = kv.key_ptr.*;
            }
        }
        if (oldest_key) |k| {
            if (self.stmt_cache.fetchRemove(k)) |removed| {
                _ = c.sqlite3_finalize(removed.value.stmt);
                self.allocator.free(removed.value.sql);
            }
        }
    }

    fn releaseStmt(self: *SQLiteDB, acq: AcquiredStmt, sql: [:0]const u8, invalidate: bool) void {
        if (!acq.cached) {
            _ = c.sqlite3_finalize(acq.stmt);
            return;
        }
        if (invalidate) {
            if (self.stmt_cache.fetchRemove(sql)) |removed| {
                _ = c.sqlite3_finalize(removed.value.stmt);
                self.allocator.free(removed.value.sql);
                return;
            }
            _ = c.sqlite3_finalize(acq.stmt);
            return;
        }
        // Always reset & clear bindings immediately so no read/write lock
        // lingers on the cached statement between queries.
        _ = c.sqlite3_reset(acq.stmt);
        _ = c.sqlite3_clear_bindings(acq.stmt);
    }

    /// Health check: returns true if the database handle is alive and responsive.
    pub fn ping(self: *SQLiteDB) bool {
        if (self.db == null) return false;
        // sqlite3_db_readonly returns 0 if the db is read-write, 1 if read-only, -1 if not a db
        const rc = c.sqlite3_db_readonly(self.db, null);
        return rc >= 0;
    }

    /// Execute SQL statement (legacy, prefer execParams)
    pub fn exec(self: *SQLiteDB, sql: [:0]const u8) !void {
        var errmsg: [*c]u8 = null;
        const rc = c.sqlite3_exec(self.db, sql.ptr, null, null, &errmsg);
        defer if (errmsg != null) c.sqlite3_free(errmsg);

        if (rc != c.SQLITE_OK) {
            if (errmsg != null) {
                std.debug.print("SQLite exec failed: {s}\n", .{errmsg});
            }
            return error.ExecFailed;
        }

        self.last_changes = c.sqlite3_changes(self.db);
    }

    /// Execute with parameter binding (safe against SQL injection)
    pub fn execParams(self: *SQLiteDB, sql: [:0]const u8, params: []const SqlParam) !void {
        const db = self.db orelse return error.NotConnected;
        const acq = try self.acquireStmt(sql);
        var invalidate = false;
        defer self.releaseStmt(acq, sql, invalidate);

        bindParams(acq.stmt, params, false) catch |err| {
            invalidate = true;
            return err;
        };

        const step_rc = c.sqlite3_step(acq.stmt);
        if (step_rc != c.SQLITE_DONE) {
            if (step_rc == c.SQLITE_SCHEMA) invalidate = true;
            const diag = translateStepError(db, step_rc);
            std.debug.print("SQLite step failed: {s} (code {d})\n", .{ diag.message, step_rc });
            return diag.error_code;
        }

        self.last_changes = c.sqlite3_changes(db);
    }

    /// Execute query with parameter binding
    pub fn queryParams(self: *SQLiteDB, sql: [:0]const u8, params: []const SqlParam) !ResultSet {
        const db = self.db orelse return error.NotConnected;
        const acq = try self.acquireStmt(sql);
        var invalidate = false;
        defer self.releaseStmt(acq, sql, invalidate);

        bindParams(acq.stmt, params, false) catch |err| {
            invalidate = true;
            return err;
        };

        // Get column count
        const n_cols: usize = @intCast(c.sqlite3_column_count(acq.stmt));
        var columns = try self.allocator.alloc([]const u8, n_cols);
        var filled_cols: usize = 0;
        var owned_by_rs = false;
        errdefer if (!owned_by_rs) {
            for (columns[0..filled_cols]) |col| self.allocator.free(col);
            self.allocator.free(columns);
        };

        for (0..n_cols) |i| {
            const col_name = c.sqlite3_column_name(acq.stmt, @intCast(i));
            const col_name_len = std.mem.len(col_name);
            columns[i] = try self.allocator.dupe(u8, col_name[0..col_name_len]);
            filled_cols += 1;
        }

        var result_set = ResultSet.init(self.allocator, columns);
        owned_by_rs = true;
        errdefer result_set.deinit();

        // Iterate through rows
        while (true) {
            const step_rc = c.sqlite3_step(acq.stmt);

            if (step_rc == c.SQLITE_DONE) {
                break;
            }

            if (step_rc != c.SQLITE_ROW) {
                if (step_rc == c.SQLITE_SCHEMA) invalidate = true;
                const diag = translateStepError(db, step_rc);
                std.debug.print("SQLite step failed during query: {s} (code {d})\n", .{ diag.message, step_rc });
                return diag.error_code;
            }

            // Read row data — typed Cell union. SQLite exposes typed columns
            // natively via sqlite3_column_type + sqlite3_column_int64/float/text/blob,
            // so we map each column to its natural Cell variant and avoid the
            // parseInt/parseFloat round-trip on consumer reads.
            var cells = try self.allocator.alloc(Cell, n_cols);
            var filled_cells: usize = 0;
            errdefer {
                for (cells[0..filled_cells]) |cell| switch (cell) {
                    .text => |t| self.allocator.free(t),
                    .blob => |b| self.allocator.free(b),
                    else => {},
                };
                self.allocator.free(cells);
            }

            for (0..n_cols) |i| {
                cells[i] = try readSqliteCell(self.allocator, acq.stmt, i);
                filled_cells += 1;
            }

            try result_set.addRow(cells);
        }

        return result_set;
    }

    /// Legacy query without params (kept for backward compatibility)
    pub fn query(self: *SQLiteDB, sql: [:0]const u8) !ResultSet {
        return self.queryParams(sql, &.{});
    }

    /// Open an incremental query iterator. Unlike `queryParams` which
    /// materializes the entire result set into RAM, this yields one Row
    /// at a time via `sqlite3_step`. Memory usage is O(1) per row.
    ///
    /// Caller MUST call `iter.deinit()` to finalize the prepared statement
    /// and free the column-name allocations, even if iteration is aborted
    /// mid-stream.
    pub fn queryIter(self: *SQLiteDB, sql: [:0]const u8, params: []const SqlParam) !SQLiteIter {
        const db = self.db orelse return error.NotConnected;
        var stmt: ?*c.sqlite3_stmt = null;
        const rc = c.sqlite3_prepare_v2(db, sql.ptr, @intCast(sql.len + 1), &stmt, null);
        if (rc != c.SQLITE_OK) {
            std.debug.print("SQLite prepare failed: {s}\n", .{c.sqlite3_errmsg(db)});
            return error.PrepareFailed;
        }
        // The statement transfers to the iterator only on a successful return;
        // finalize it on any error below (bind or column allocation).
        errdefer _ = c.sqlite3_finalize(stmt);
        // SQLITE_TRANSIENT copies text/blob params into SQLite so callers can
        // safely free temporary param buffers before stepping the iterator.
        try bindParams(stmt, params, true);

        const n_cols: usize = @intCast(c.sqlite3_column_count(stmt));
        var columns = try self.allocator.alloc([]const u8, n_cols);
        errdefer self.allocator.free(columns);

        var filled: usize = 0;
        errdefer {
            for (columns[0..filled]) |name| self.allocator.free(name);
        }
        for (0..n_cols) |i| {
            const col_name = c.sqlite3_column_name(stmt, @intCast(i));
            const col_name_len = std.mem.len(col_name);
            columns[i] = try self.allocator.dupe(u8, col_name[0..col_name_len]);
            filled += 1;
        }

        return .{
            .stmt = stmt,
            .n_cols = n_cols,
            .col_names = columns,
            .allocator = self.allocator,
            .done = false,
        };
    }

    /// Legacy single-arg iterator. Same as `queryIter(sql, &.{})`.
    pub fn queryIterNoArgs(self: *SQLiteDB, sql: [:0]const u8) !SQLiteIter {
        return self.queryIter(sql, &.{});
    }

    /// Incremental query iterator. Holds the prepared statement open and
    /// yields rows one at a time. Always call `deinit()` when done.
    pub const SQLiteIter = struct {
        stmt: ?*c.sqlite3_stmt,
        n_cols: usize,
        col_names: [][]const u8,
        allocator: std.mem.Allocator,
        done: bool,

        /// Fetch the next row. Returns null when iteration completes.
        /// On error the iterator is poisoned; caller should still call deinit.
        pub fn next(self: *SQLiteIter) !?Row {
            if (self.done) return null;
            const stmt = self.stmt orelse return null;
            const step_rc = c.sqlite3_step(stmt);

            if (step_rc == c.SQLITE_DONE) {
                self.done = true;
                return null;
            }
            if (step_rc != c.SQLITE_ROW) {
                const err_msg = c.sqlite3_errmsg(c.sqlite3_db_handle(stmt));
                std.debug.print("SQLite step failed during iter: {s} (code {d})\n", .{ err_msg, step_rc });
                return error.QueryFailed;
            }

            var cells = try self.allocator.alloc(Cell, self.n_cols);
            var filled_cells: usize = 0;
            errdefer {
                for (cells[0..filled_cells]) |cell| switch (cell) {
                    .text => |t| self.allocator.free(t),
                    .blob => |b| self.allocator.free(b),
                    else => {},
                };
                self.allocator.free(cells);
            }
            for (0..self.n_cols) |i| {
                cells[i] = try readSqliteCell(self.allocator, stmt, @intCast(i));
                filled_cells += 1;
            }
            return Row{ .cells = cells, .allocator = self.allocator };
        }

        pub fn columns(self: *const SQLiteIter) []const []const u8 {
            return self.col_names;
        }

        pub fn deinit(self: *SQLiteIter) void {
            if (self.stmt) |s| {
                _ = c.sqlite3_finalize(s);
                self.stmt = null;
            }
            for (self.col_names) |col| self.allocator.free(col);
            self.allocator.free(self.col_names);
        }
    };

    /// Build a single typed Cell from the current row of a prepared
    /// statement. Shared between the eager `queryParams` and the
    /// incremental `SQLiteIter.next` paths.
    fn readSqliteCell(allocator: std.mem.Allocator, stmt: *c.sqlite3_stmt, col: usize) !Cell {
        const col_type = c.sqlite3_column_type(stmt, @intCast(col));
        return switch (col_type) {
            c.SQLITE_NULL => .null,
            c.SQLITE_INTEGER => .{ .int = c.sqlite3_column_int64(stmt, @intCast(col)) },
            c.SQLITE_FLOAT => .{ .float = c.sqlite3_column_double(stmt, @intCast(col)) },
            c.SQLITE_TEXT => blk: {
                const text = c.sqlite3_column_text(stmt, @intCast(col)) orelse break :blk Cell{ .null = {} };
                const text_len: usize = @intCast(c.sqlite3_column_bytes(stmt, @intCast(col)));
                break :blk .{ .text = try allocator.dupe(u8, text[0..text_len]) };
            },
            c.SQLITE_BLOB => blk: {
                const blob = c.sqlite3_column_blob(stmt, @intCast(col)) orelse break :blk Cell{ .null = {} };
                const blob_len: usize = @intCast(c.sqlite3_column_bytes(stmt, @intCast(col)));
                break :blk .{ .blob = try allocator.dupe(u8, @as([*]const u8, @ptrCast(blob))[0..blob_len]) };
            },
            else => .null,
        };
    }

    /// Get last insert rowid
    pub fn lastInsertId(self: *SQLiteDB) i64 {
        return c.sqlite3_last_insert_rowid(self.db);
    }

    /// Get number of affected rows
    pub fn affectedRows(self: *SQLiteDB) i64 {
        return self.last_changes;
    }

    fn bindParams(stmt: ?*c.sqlite3_stmt, params: []const SqlParam, transient: bool) !void {
        const destructor = if (transient) SQLITE_DESTRUCTOR_TRANSIENT else SQLITE_DESTRUCTOR_STATIC;
        for (params, 1..) |param, idx| {
            const rc = switch (param) {
                .int => |v| c.sqlite3_bind_int64(stmt, @intCast(idx), v),
                .real => |v| c.sqlite3_bind_double(stmt, @intCast(idx), v),
                .text => |v| sqlite3_bind_text(stmt, @intCast(idx), v.ptr, @intCast(v.len), destructor),
                .blob => |v| sqlite3_bind_blob(stmt, @intCast(idx), v.ptr, @intCast(v.len), destructor),
                .null => c.sqlite3_bind_null(stmt, @intCast(idx)),
            };
            if (rc != c.SQLITE_OK) {
                return error.BindFailed;
            }
        }
    }
};

/// Diagnostic info for a SQLite step error. Designed to be
/// machine-readable so AI agents can show "users.email already
/// exists" instead of "SQLite step failed: 19".
pub const StepDiagnostic = struct {
    code: i32,
    message: []const u8,
    constraint: ?[]const u8 = null,
    table: ?[]const u8 = null,
    column: ?[]const u8 = null,
    error_code: anyerror = error.StepFailed,
};

/// Translate a SQLite step return code into a structured diagnostic.
/// Uses sqlite3_extended_errcode + sqlite3_errmsg for context, plus
/// sqlite3_expanded_sql for the actual SQL that failed.
pub fn translateStepError(db: *c.sqlite3, step_rc: c_int) StepDiagnostic {
    const err_code = c.sqlite3_extended_errcode(db);
    const err_msg_c = c.sqlite3_errmsg(db);
    const err_msg: []const u8 = if (err_msg_c) |p| std.mem.sliceTo(p, 0) else "unknown";

    var diag = StepDiagnostic{
        .code = @intCast(step_rc),
        .message = err_msg,
    };

    // Map common constraint violations to specific errors so callers
    // can pattern-match without parsing strings.
    switch (err_code) {
        c.SQLITE_CONSTRAINT_PRIMARYKEY => {
            diag.error_code = error.DuplicatePrimaryKey;
            diag.constraint = "PRIMARY KEY";
        },
        c.SQLITE_CONSTRAINT_UNIQUE => {
            diag.error_code = error.UniqueViolation;
            diag.constraint = "UNIQUE";
            // Try to extract table/column from message "UNIQUE constraint failed: users.email"
            if (std.mem.indexOf(u8, err_msg, ":")) |colon| {
                const after = std.mem.trim(u8, err_msg[colon + 1 ..], " ");
                if (std.mem.indexOfScalar(u8, after, '.')) |dot| {
                    diag.table = after[0..dot];
                    diag.column = after[dot + 1 ..];
                } else {
                    diag.table = after;
                }
            }
        },
        c.SQLITE_CONSTRAINT_NOTNULL => {
            diag.error_code = error.NotNullViolation;
            diag.constraint = "NOT NULL";
            if (std.mem.indexOf(u8, err_msg, ":")) |colon| {
                const after = std.mem.trim(u8, err_msg[colon + 1 ..], " ");
                if (std.mem.indexOfScalar(u8, after, '.')) |dot| {
                    diag.table = after[0..dot];
                    diag.column = after[dot + 1 ..];
                }
            }
        },
        c.SQLITE_CONSTRAINT_FOREIGNKEY => {
            diag.error_code = error.ForeignKeyViolation;
            diag.constraint = "FOREIGN KEY";
        },
        c.SQLITE_CONSTRAINT_CHECK => {
            diag.error_code = error.CheckViolation;
            diag.constraint = "CHECK";
        },
        else => {},
    }

    return diag;
}

test "sqlite: embedded NUL bytes in TEXT are preserved" {
    const a = std.testing.allocator;
    var db = try SQLiteDB.open(a, DBConfig.sqliteMemory());
    defer db.close();

    try db.exec("CREATE TABLE nul_t (v TEXT)");
    const raw = "hello\x00world";
    try db.execParams("INSERT INTO nul_t (v) VALUES (?)", &.{.{ .text = raw }});

    var rs = try db.queryParams("SELECT v FROM nul_t", &.{});
    defer rs.deinit();
    try std.testing.expect(rs.next());
    const got = rs.getText(0).?;
    try std.testing.expectEqual(@as(usize, raw.len), got.len);
    try std.testing.expectEqualSlices(u8, raw, got);
}

test "sqlite: queryIter copies transient params safely before caller frees them" {
    const a = std.testing.allocator;
    var db = try SQLiteDB.open(a, DBConfig.sqliteMemory());
    defer db.close();

    try db.exec("CREATE TABLE iter_t (k TEXT, v INT)");
    try db.execParams("INSERT INTO iter_t (k, v) VALUES (?, ?)", &.{ .{ .text = "target_key" }, .{ .int = 42 } });

    var iter = blk: {
        const tmp_key = try a.dupe(u8, "target_key");
        defer a.free(tmp_key);
        const params = [_]SqlParam{.{ .text = tmp_key }};
        break :blk try db.queryIter("SELECT v FROM iter_t WHERE k = ?", &params);
    };
    defer iter.deinit();

    var row = (try iter.next()).?;
    defer row.deinit();
    try std.testing.expectEqual(@as(i64, 42), (try row.getInt(0)).?);
    try std.testing.expect((try iter.next()) == null);
}

test "sqlite: statement LRU cache reuses statements and evicts oldest" {
    const a = std.testing.allocator;
    var db = try SQLiteDB.open(a, DBConfig.sqliteMemory());
    defer db.close();
    db.stmt_cache_cap = 2;

    try db.exec("CREATE TABLE cache_t (id INTEGER PRIMARY KEY, val INT)");
    for (0..5) |i| {
        try db.execParams("INSERT INTO cache_t (val) VALUES (?)", &.{.{ .int = @intCast(i) }});
    }
    try std.testing.expectEqual(@as(usize, 1), db.stmt_cache.count());

    var r1 = try db.queryParams("SELECT COUNT(*) FROM cache_t", &.{});
    defer r1.deinit();
    try std.testing.expectEqual(@as(usize, 2), db.stmt_cache.count());

    // Third distinct statement triggers LRU eviction, capping size at 2.
    var r2 = try db.queryParams("SELECT MAX(val) FROM cache_t", &.{});
    defer r2.deinit();
    try std.testing.expectEqual(@as(usize, 2), db.stmt_cache.count());
    try std.testing.expect(r2.next());
    try std.testing.expectEqual(@as(i64, 4), (try r2.getInt(0)).?);
}
