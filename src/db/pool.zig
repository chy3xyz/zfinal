const std = @import("std");
const DB = @import("db.zig").DB;
const DBConfig = @import("config.zig").DBConfig;
const logger = @import("../core/logger.zig");
const io_instance = @import("../io_instance.zig");

/// 数据库连接池 synchronized by `std.Io.Mutex` / `std.Io.Condition`
/// (futex-backed via the active Io — same primitives the rest of the
/// framework uses; the pthread wrapper layer is gone as of v0.27.x).
///
/// Heap-allocated (init returns *ConnectionPool) so the caller holds one
/// stable pointer — no value-copy of synchronization state.
///
/// Cancellation contract: pool-internal locks use `lockUncancelable` /
/// `waitUncancelable`-grade primitives — an `Io` cancellation request must
/// never leave a pooled connection checked out or a waiter corrupted.
///
/// **Important:** `ping()` is never called while holding `mutex`. A blocking
/// MySQL/PG ping under the pool lock starves every other acquire and looks
/// like a thread-pool deadlock under concurrent login storms.
pub const ConnectionPool = struct {
    connections: std.ArrayList(*DB),
    available: std.ArrayList(*DB),
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    config: DBConfig,
    allocator: std.mem.Allocator,
    max_connections: usize,
    current_connections: usize,
    acquire_timeout_ms: u64,
    /// Skip `ping()` on `acquire()` if the connection was returned less than
    /// this many milliseconds ago. Eliminates a per-checkout network RTT on
    /// hot MySQL/Postgres pools while still verifying stale idle connections.
    /// Set to `0` to ping on every `acquire()`.
    idle_ping_threshold_ms: u64 = 30_000,
    /// Number of threads currently blocked waiting in `takeCandidate`.
    waiters: usize = 0,
    /// Background keep-alive interval. 0 means disabled (caller must call keepAlive()).
    reaper_interval_ms: u64 = 0,
    reaper_thread: ?std.Thread = null,
    reaper_stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn nowNs() u64 {
        const ts = std.Io.Clock.awake.now(io_instance.io);
        return if (ts.nanoseconds > 0) @intCast(ts.nanoseconds) else 0;
    }

    pub fn init(allocator: std.mem.Allocator, config: DBConfig, max_connections: usize) !*ConnectionPool {
        var pool = try allocator.create(ConnectionPool);
        errdefer allocator.destroy(pool);

        // Pre-allocate ArrayList capacity to avoid reallocation during operation.
        // Reallocation frees the old buffer (0xaa fill), and with Zig 0.17's
        // debug allocator, a nearby DB struct might be inadvertently corrupted
        // if the freed buffer overlaps or is on the same page.
        var connections = std.ArrayList(*DB).empty;
        try connections.ensureTotalCapacity(allocator, max_connections);
        errdefer connections.deinit(allocator);
        var available = std.ArrayList(*DB).empty;
        try available.ensureTotalCapacity(allocator, max_connections);
        errdefer available.deinit(allocator);

        pool.* = ConnectionPool{
            .connections = connections,
            .available = available,
            .config = config,
            .allocator = allocator,
            .max_connections = max_connections,
            .current_connections = 0,
            .acquire_timeout_ms = 30000,
        };

        // On any later failure, close and free every connection created so far
        // (the list errdefers above free the backing buffers).
        errdefer {
            for (pool.connections.items) |conn| {
                conn.deinit();
                allocator.destroy(conn);
            }
        }

        // Pre-create all connections on the calling thread (typically main).
        // Capacity is reserved, so these appends cannot fail and cannot leak.
        const init_ns = nowNs();
        for (0..max_connections) |_| {
            const conn = try DB.init(allocator, config);
            conn.last_used_ns = init_ns;
            conn.checkIn(); // pooled conns start as "not checked out"
            pool.connections.appendAssumeCapacity(conn);
            pool.available.appendAssumeCapacity(conn);
            pool.current_connections += 1;
        }

        return pool;
    }

    pub fn deinit(self: *ConnectionPool) void {
        const io = io_instance.io;
        // Signal and join the background reaper if it was started.
        if (self.reaper_thread) |t| {
            self.reaper_stop.store(true, .monotonic);
            self.cond.broadcast(io);
            t.join();
            self.reaper_thread = null;
        }

        self.mutex.lockUncancelable(io);
        for (self.connections.items) |conn| {
            conn.deinit();
            self.allocator.destroy(conn);
        }
        self.connections.deinit(self.allocator);
        self.available.deinit(self.allocator);
        self.mutex.unlock(io);
        self.allocator.destroy(self);
    }

    /// Start a background thread that runs `keepAlive()` every
    /// `interval_ms`. Call once after init. Calling more than once is a no-op.
    pub fn startReaper(self: *ConnectionPool, interval_ms: u64) !void {
        if (self.reaper_thread != null) return;
        self.reaper_interval_ms = interval_ms;
        self.reaper_thread = try std.Thread.spawn(.{}, reaperLoop, .{self});
    }

    fn reaperLoop(self: *ConnectionPool) void {
        const interval_ms = self.reaper_interval_ms;
        if (interval_ms == 0) return;

        var elapsed_ms: u64 = 0;
        while (!self.reaper_stop.load(.monotonic)) {
            const remaining = interval_ms -| elapsed_ms;
            const step_ms = @min(remaining, 1000);
            if (step_ms > 0) {
                io_instance.io.sleep(std.Io.Duration.fromMilliseconds(@intCast(step_ms)), .awake) catch {};
                elapsed_ms += step_ms;
            }
            if (self.reaper_stop.load(.monotonic)) break;
            if (elapsed_ms >= interval_ms) {
                elapsed_ms = 0;
                self.keepAlive();
            }
        }
    }

    const Candidate = struct {
        conn: *DB,
        fresh: bool,
    };

    /// Pop one available connection or create one outside the pool lock.
    /// `deadline` bounds the total wait across wakeups and retries.
    fn takeCandidate(self: *ConnectionPool, deadline: std.Io.Timeout) !Candidate {
        const io = io_instance.io;

        self.mutex.lockUncancelable(io);
        var locked = true;
        defer if (locked) self.mutex.unlock(io);

        while (true) {
            if (self.available.items.len > 0) {
                return .{ .conn = self.available.pop().?, .fresh = false };
            }

            if (self.current_connections < self.max_connections) {
                // Reserve slot before releasing the mutex so TCP/TLS connect
                // never stalls concurrent acquires/releases.
                self.current_connections += 1;
                self.mutex.unlock(io);
                locked = false;

                const conn = DB.init(self.allocator, self.config) catch |err| {
                    self.mutex.lockUncancelable(io);
                    locked = true;
                    if (self.current_connections > 0) self.current_connections -= 1;
                    self.cond.broadcast(io);
                    return err;
                };
                conn.last_used_ns = nowNs();

                self.mutex.lockUncancelable(io);
                locked = true;
                self.connections.append(self.allocator, conn) catch |err| {
                    conn.deinit();
                    self.allocator.destroy(conn);
                    if (self.current_connections > 0) self.current_connections -= 1;
                    self.cond.broadcast(io);
                    return err;
                };
                return .{ .conn = conn, .fresh = true };
            }

            self.waiters += 1;
            const wait_res = self.cond.waitTimeout(io, &self.mutex, deadline);
            self.waiters -= 1;
            wait_res catch |err| switch (err) {
                error.Timeout => return error.PoolTimeout,
                // A cancellation request must not tear down the waiting
                // acquire: re-enter the wait (uncancelable-critical section).
                error.Canceled => continue,
            };
        }
    }

    fn destroyLocked(self: *ConnectionPool, conn: *DB) void {
        conn.deinit();
        self.allocator.destroy(conn);
        for (self.connections.items, 0..) |item, i| {
            if (item == conn) {
                _ = self.connections.swapRemove(i);
                break;
            }
        }
        if (self.current_connections > 0) self.current_connections -= 1;
    }

    /// Destroy a checked-out connection instead of returning it to `available`
    /// (e.g., when a transaction rollback failed and left the session dirty).
    pub fn discard(self: *ConnectionPool, conn: *DB) void {
        const io = io_instance.io;
        self.mutex.lockUncancelable(io);
        self.destroyLocked(conn);
        self.cond.broadcast(io);
        self.mutex.unlock(io);
    }

    pub fn acquire(self: *ConnectionPool) !*DB {
        const io = io_instance.io;
        const timeout: std.Io.Timeout = .{ .duration = .{
            .raw = std.Io.Duration.fromMilliseconds(@intCast(self.acquire_timeout_ms)),
            .clock = .awake,
        } };
        const deadline = timeout.toDeadline(io);

        while (true) {
            const candidate = try self.takeCandidate(deadline);

            // Freshly opened connections do not need an immediate ping.
            // Hot connections returned within `idle_ping_threshold_ms` skip
            // `ping()` to avoid an extra network RTT on every checkout.
            const needs_ping = if (candidate.fresh)
                false
            else if (self.idle_ping_threshold_ms == 0)
                true
            else blk: {
                const age_ns = nowNs() -| candidate.conn.last_used_ns;
                const threshold_ns = self.idle_ping_threshold_ms *| std.time.ns_per_ms;
                break :blk age_ns >= threshold_ns;
            };

            // Ping OUTSIDE the pool mutex — a blocking driver ping must not
            // serialize every other worker thread.
            if (!needs_ping or candidate.conn.ping()) {
                if (needs_ping) candidate.conn.last_used_ns = nowNs();
                // Mark checked-out before handing to the caller so a racing
                // release/double-path can detect ownership.
                candidate.conn.checkOut();
                return candidate.conn;
            }

            self.mutex.lockUncancelable(io);
            self.destroyLocked(candidate.conn);
            self.cond.broadcast(io);
            self.mutex.unlock(io);
        }
    }

    pub fn release(self: *ConnectionPool, conn: *DB) !void {
        const io = io_instance.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        // Double-release would append the same *DB twice → two acquire()s get
        // one MySQL/PG handle → libmysql abort / magic corruption under load.
        if (!conn.checked_out) {
            logger.getLogger().errFmt("ConnectionPool.release: connection not checked out (double release?)", .{});
            return error.AlreadyReleased;
        }

        // If the connection was explicitly closed/invalidated, discard it
        // instead of returning a dead handle to the pool.
        if (!conn.valid) {
            self.destroyLocked(conn);
            if (self.waiters > 0) self.cond.broadcast(io);
            return;
        }

        try self.available.append(self.allocator, conn);
        conn.last_used_ns = nowNs();
        conn.checkIn();
        // Wake one waiter when threads are waiting (avoids thundering herd).
        if (self.waiters > 0) self.cond.signal(io);
    }

    pub fn keepAlive(self: *ConnectionPool) void {
        const io = io_instance.io;
        // Inspect at most the current number of idle connections, popping ONE
        // connection at a time so:
        //   1. No other thread can concurrently acquire/use or destroy the
        //      connection while `ping()` runs (eliminates data race & UAF).
        //   2. Other idle connections stay immediately available to concurrent
        //      `acquire()` calls while one connection is being pinged.
        self.mutex.lockUncancelable(io);
        const to_check = self.available.items.len;
        self.mutex.unlock(io);

        var i: usize = 0;
        while (i < to_check) : (i += 1) {
            if (self.reaper_stop.load(.monotonic)) break;

            self.mutex.lockUncancelable(io);
            if (self.available.items.len == 0) {
                self.mutex.unlock(io);
                break;
            }
            // FIFO pop so each currently-idle connection gets checked once.
            const conn = self.available.orderedRemove(0);
            self.mutex.unlock(io);

            if (conn.ping()) {
                conn.last_used_ns = nowNs();
                self.mutex.lockUncancelable(io);
                self.available.append(self.allocator, conn) catch {
                    self.destroyLocked(conn);
                    self.cond.broadcast(io);
                    self.mutex.unlock(io);
                    continue;
                };
                if (self.waiters > 0) self.cond.signal(io);
                self.mutex.unlock(io);
            } else {
                self.mutex.lockUncancelable(io);
                self.destroyLocked(conn);
                self.cond.broadcast(io);
                self.mutex.unlock(io);
            }
        }
    }

    pub fn transaction(self: *ConnectionPool, comptime func: anytype, args: anytype) !void {
        const conn = try self.acquire();
        var poisoned = false;
        defer {
            if (poisoned) {
                self.discard(conn);
            } else {
                self.release(conn) catch {};
            }
        }

        try conn.begin();
        // A failed rollback must not kill the process AND must not return a
        // connection with an open/aborted transaction back into `available`.
        errdefer conn.rollback() catch |e| {
            poisoned = true;
            logger.getLogger().errFmt("pool.transaction rollback failed (discarding conn): {t}", .{e});
        };

        try @call(.auto, func, .{conn} ++ args);
        try conn.commit();
    }
};

// ─── Concurrency stress regression (A1) ────────────────────────────────
//
// The historical segfault cluster (v0.12.x–v0.13.0) — struct-copy mutex
// corruption, discarded pthread_mutex_lock return values, 0xaa-fill reads in
// acquire/ping, double-release UAF — only reproduces under concurrent burst.
// These tests pin that surface on the always-available SQLite driver so they
// run in every `zig build test`, not just live-driver CI.

test "pool: burst stress — N threads hammer acquire/release on a small pool" {
    const a = std.testing.allocator;
    const threads = 8;
    const iters = 60;

    const pool = try ConnectionPool.init(a, DBConfig.sqliteMemory(), 2);
    defer pool.deinit();

    _ = try pool.acquire(); // leave only 1 conn contended for max contention
    // (released below; holding one shrinks the rotating pool to force waits)

    const Worker = struct {
        fn run(p: *ConnectionPool, n: usize) !void {
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const conn = p.acquire() catch |e| switch (e) {
                    error.PoolTimeout => return error.TestUnexpectedResult, // waiters must be woken by release
                    else => |other| return other,
                };
                errdefer p.release(conn) catch {};
                // Reuse each conn ≥12 times across the run — the historical
                // "same connection reused ≥12 times then crash" trigger.
                var buf: [64]u8 = undefined;
                const sql = try std.fmt.bufPrintSentinel(&buf, "SELECT {d}", .{i}, 0);
                _ = try conn.exec(sql);
                try p.release(conn);
            }
        }
    };

    var ts: [threads]std.Thread = undefined;
    for (&ts) |*t| t.* = try std.Thread.spawn(.{}, Worker.run, .{ pool, iters });
    for (&ts) |t| t.join();
}

test "pool: concurrent transactions do not leak connections or wedge waiters" {
    const a = std.testing.allocator;
    const threads = 6;
    const iters = 40;

    // File-backed temp DB: WAL mode gives pool connections real concurrent
    // writer behavior (the production PG/MySQL analogue). Shared-cache
    // `:memory:` returns "table is locked" (SQLITE_LOCKED) on concurrent
    // write transactions regardless of busy_timeout — not a pool bug.
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    // tmpDir lives under .zig-cache/tmp/<random base64>; build the DB path
    // from cwd — sub_path is a valid path component as-is (url-safe base64).
    const db_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/pool_stress.db", .{&tmp_dir.sub_path});
    defer a.free(db_path);

    const pool = try ConnectionPool.init(a, DBConfig.sqlite(db_path), 3);
    defer pool.deinit();

    const TxWorker = struct {
        fn body(d: *DB, counter: usize) !void {
            var buf: [64]u8 = undefined;
            const sql = try std.fmt.bufPrintSentinel(
                &buf,
                "INSERT INTO stress_t (worker) VALUES ({d})",
                .{counter},
                0,
            );
            _ = try d.exec(sql);
        }
        fn run(p: *ConnectionPool, n: usize) !void {
            var i: usize = 0;
            while (i < n) : (i += 1) try p.transaction(body, .{i});
        }
    };

    const first = try pool.acquire();
    _ = try first.exec("CREATE TABLE stress_t (id INTEGER PRIMARY KEY, worker INTEGER)");
    try pool.release(first);

    var ts: [threads]std.Thread = undefined;
    for (&ts) |*t| t.* = try std.Thread.spawn(.{}, TxWorker.run, .{ pool, iters });
    for (&ts) |t| t.join();

    // All iterations committed through a 3-conn pool: no lost wakeups, no
    // wedged condvar (a PoolTimeout above would fail the test). Re-acquire
    // for verification — `first` was released above and the guard() correctly
    // rejects use-after-release.
    const again = try pool.acquire();
    defer pool.release(again) catch {};
    var r = try again.query("SELECT COUNT(*) FROM stress_t");
    defer r.deinit();
    try std.testing.expect(r.next());
    try std.testing.expectEqual(@as(i64, threads * iters), (try r.currentRow().?.getInt(0)).?);
}

test "pool: keepAlive with background reaper coexists with concurrent acquire" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const a = std.testing.allocator;

    const pool = try ConnectionPool.init(a, DBConfig.sqliteMemory(), 2);
    defer pool.deinit();
    try pool.startReaper(20); // aggressive interval to interleave with acquires

    const Worker = struct {
        fn run(p: *ConnectionPool) !void {
            var i: usize = 0;
            while (i < 30) : (i += 1) {
                const conn = try p.acquire();
                defer p.release(conn) catch {};
                _ = try conn.exec("SELECT 1");
            }
        }
    };
    var t1 = try std.Thread.spawn(.{}, Worker.run, .{pool});
    var t2 = try std.Thread.spawn(.{}, Worker.run, .{pool});
    t1.join();
    t2.join();

    // startReaper is idempotent; a second call must not spawn a thread.
    try pool.startReaper(20);
}

test "pool: double release is rejected instead of corrupting the available list" {
    const a = std.testing.allocator;
    const pool = try ConnectionPool.init(a, DBConfig.sqliteMemory(), 2);
    defer pool.deinit();

    const conn = try pool.acquire();
    try pool.release(conn);
    try std.testing.expectError(error.AlreadyReleased, pool.release(conn));
}

test "pool: discard drops poisoned connection and replacement works" {
    const a = std.testing.allocator;
    const pool = try ConnectionPool.init(a, DBConfig.sqliteMemory(), 1);
    defer pool.deinit();

    const c1 = try pool.acquire();
    pool.discard(c1);
    try std.testing.expectEqual(@as(usize, 0), pool.current_connections);

    // Next acquire must transparently open a fresh replacement connection.
    const c2 = try pool.acquire();
    defer pool.release(c2) catch {};
    try std.testing.expectEqual(@as(usize, 1), pool.current_connections);
    _ = try c2.exec("SELECT 1");
}
