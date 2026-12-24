//! Event-driven sharded HTTP/1.1 Reactor (`kqueue` on macOS/BSD, `epoll` on Linux).
//!
//! Replaces 1-OS-thread-per-connection (`std.Io.Threaded`) on the HTTP/1.1
//! keep-alive hot path with `N` reactor shard threads (`O(cpu_count)`),
//! eliminating OS thread oversubscription and scheduling tail-latency cliffs at
//! high keep-alive concurrency (`c >= 50..10k`).
//!
//! Two handler execution modes:
//! - `worker_threads == 0` (inline): handlers run directly on the owning reactor
//!   shard thread (zero thread hops, lowest p99/p999 for fast / in-memory handlers).
//! - `worker_threads > 0` (offload): reactor shards handle non-blocking socket
//!   I/O and HTTP/1.1 framing while a fixed-size worker pool executes blocking
//!   handlers (SQLite / libpq / mysqlclient / zent / outbound RPC) so a slow
//!   query never stalls other keep-alive connections on the shard.
//!
//! Connections requiring dedicated stream ownership (WebSocket upgrade, SSE
//! `Accept: text/event-stream`, `Transfer-Encoding: chunked`, `Expect:`, or
//! bodies larger than `max_inline_body`) are detached from the poller, restored
//! to blocking mode, and handed off seamlessly to `Server.dispatchReactorHandoff`.

const std = @import("std");
const builtin = @import("builtin");
const server_mod = @import("server.zig");
const Server = server_mod.Server;
const IpExt = @import("../ext/ext_util.zig").IpExt;

const os_tag = builtin.target.os.tag;

pub const backend_kind: enum { kqueue, epoll, unsupported } = switch (os_tag) {
    .macos, .ios, .freebsd, .netbsd, .openbsd, .dragonfly => .kqueue,
    .linux => .epoll,
    else => .unsupported,
};

pub const supported: bool = backend_kind != .unsupported;

pub const Config = struct {
    /// Number of reactor shard threads. `0` = auto (`@min(@max(cpu_count, 1), 8)`).
    shards: usize = 0,
    /// Fixed-size worker pool for handler execution. `0` = inline on shard thread.
    worker_threads: usize = 0,
    /// Optional bounded queue cap for `worker_threads > 0` (`0` = unbounded;
    /// `> 0` sheds overflow with HTTP 503).
    worker_queue_cap: usize = 0,
    /// Max request body bytes buffered inline inside the reactor before handing
    /// the connection off to a dedicated blocking fiber.
    max_inline_body: usize = 1024 * 1024,
};

/// Monotonic millisecond timestamp (platform-portable, no `std.Io` required).
fn monoNowMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(ts.nsec, 1_000_000);
}

fn deadlineAfter(now_ms: i64, timeout_ms: u64) i64 {
    if (timeout_ms == 0) return 0;
    const capped: i64 = @intCast(@min(timeout_ms, @as(u64, std.math.maxInt(i64) / 2)));
    return now_ms + capped;
}

/// Set or clear `O_NONBLOCK` on a socket or pipe fd via `fcntl`.
fn setNonBlocking(fd: std.posix.fd_t, nonblock: bool) !void {
    if (!supported) return error.Unsupported;
    const flags_rc = std.c.fcntl(fd, std.posix.F.GETFL, @as(c_int, 0));
    if (flags_rc < 0) return error.FcntlFailed;
    const nb_bit: c_int = @intCast(@as(u32, @bitCast(std.posix.O{ .NONBLOCK = true })));
    const next_flags: c_int = if (nonblock) (flags_rc | nb_bit) else (flags_rc & ~nb_bit);
    if (std.c.fcntl(fd, std.posix.F.SETFL, next_flags) < 0) return error.FcntlFailed;
}

const ReadyEvent = struct {
    udata: usize,
    readable: bool,
    writable: bool,
    eof_or_err: bool,
};

/// Thin cross-platform poller (`kqueue` on macOS/BSD, `epoll` on Linux).
const Poller = struct {
    fd: std.posix.fd_t = -1,

    fn init() !Poller {
        switch (backend_kind) {
            .kqueue => {
                const kq = std.c.kqueue();
                if (kq < 0) return error.PollerInitFailed;
                return .{ .fd = kq };
            },
            .epoll => {
                const rc = std.os.linux.epoll_create1(std.os.linux.EPOLL.CLOEXEC);
                const err = std.os.linux.errno(rc);
                if (err != .SUCCESS) return error.PollerInitFailed;
                return .{ .fd = @intCast(rc) };
            },
            .unsupported => return error.Unsupported,
        }
    }

    fn deinit(self: *Poller) void {
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
    }

    fn addRead(self: *Poller, target_fd: std.posix.fd_t, udata: usize) !void {
        switch (backend_kind) {
            .kqueue => {
                var ev = [1]std.c.Kevent{.{
                    .ident = @intCast(target_fd),
                    .filter = std.c.EVFILT.READ,
                    .flags = std.c.EV.ADD | std.c.EV.ENABLE,
                    .fflags = 0,
                    .data = 0,
                    .udata = udata,
                }};
                const rc = std.c.kevent(self.fd, &ev, 1, &ev, 0, null);
                if (rc < 0) return error.PollerCtlFailed;
            },
            .epoll => {
                var ev = std.os.linux.epoll_event{
                    .events = std.os.linux.EPOLL.IN | std.os.linux.EPOLL.RDHUP,
                    .data = .{ .u64 = @intCast(udata) },
                };
                const rc = std.os.linux.epoll_ctl(self.fd, std.os.linux.EPOLL.CTL_ADD, target_fd, &ev);
                if (std.os.linux.errno(rc) != .SUCCESS) return error.PollerCtlFailed;
            },
            .unsupported => return error.Unsupported,
        }
    }

    fn setEvents(self: *Poller, target_fd: std.posix.fd_t, udata: usize, want_read: bool, want_write: bool) !void {
        switch (backend_kind) {
            .kqueue => {
                var evs: [2]std.c.Kevent = .{
                    .{
                        .ident = @intCast(target_fd),
                        .filter = std.c.EVFILT.READ,
                        .flags = if (want_read) (std.c.EV.ADD | std.c.EV.ENABLE) else (std.c.EV.ADD | std.c.EV.DISABLE),
                        .fflags = 0,
                        .data = 0,
                        .udata = udata,
                    },
                    .{
                        .ident = @intCast(target_fd),
                        .filter = std.c.EVFILT.WRITE,
                        .flags = if (want_write) (std.c.EV.ADD | std.c.EV.ENABLE) else (std.c.EV.ADD | std.c.EV.DISABLE),
                        .fflags = 0,
                        .data = 0,
                        .udata = udata,
                    },
                };
                const rc = std.c.kevent(self.fd, &evs, 2, &evs, 0, null);
                if (rc < 0) return error.PollerCtlFailed;
            },
            .epoll => {
                var mask: u32 = 0;
                if (want_read) mask |= std.os.linux.EPOLL.IN | std.os.linux.EPOLL.RDHUP;
                if (want_write) mask |= std.os.linux.EPOLL.OUT;
                var ev = std.os.linux.epoll_event{
                    .events = mask,
                    .data = .{ .u64 = @intCast(udata) },
                };
                const rc = std.os.linux.epoll_ctl(self.fd, std.os.linux.EPOLL.CTL_MOD, target_fd, &ev);
                if (std.os.linux.errno(rc) != .SUCCESS) return error.PollerCtlFailed;
            },
            .unsupported => return error.Unsupported,
        }
    }

    fn del(self: *Poller, target_fd: std.posix.fd_t) void {
        switch (backend_kind) {
            .kqueue => {
                var evs: [2]std.c.Kevent = .{
                    .{
                        .ident = @intCast(target_fd),
                        .filter = std.c.EVFILT.READ,
                        .flags = std.c.EV.DELETE,
                        .fflags = 0,
                        .data = 0,
                        .udata = 0,
                    },
                    .{
                        .ident = @intCast(target_fd),
                        .filter = std.c.EVFILT.WRITE,
                        .flags = std.c.EV.DELETE,
                        .fflags = 0,
                        .data = 0,
                        .udata = 0,
                    },
                };
                const read_ev: [*]const std.c.Kevent = (&evs[0])[0..1];
                const write_ev: [*]const std.c.Kevent = (&evs[1])[0..1];
                _ = std.c.kevent(self.fd, read_ev, 1, &evs, 0, null);
                _ = std.c.kevent(self.fd, write_ev, 1, &evs, 0, null);
            },
            .epoll => {
                _ = std.os.linux.epoll_ctl(self.fd, std.os.linux.EPOLL.CTL_DEL, target_fd, null);
            },
            .unsupported => {},
        }
    }

    fn wait(self: *Poller, out: []ReadyEvent, timeout_ms: i32) usize {
        switch (backend_kind) {
            .kqueue => {
                var raw: [128]std.c.Kevent = undefined;
                const cap = @min(out.len, raw.len);
                const ts = std.c.timespec{
                    .sec = @divTrunc(timeout_ms, 1000),
                    .nsec = @as(isize, @rem(timeout_ms, 1000)) * 1_000_000,
                };
                const rc = std.c.kevent(self.fd, &raw, 0, &raw, @intCast(cap), &ts);
                if (rc <= 0) return 0;
                const n: usize = @intCast(rc);
                for (0..n) |i| {
                    const ev = raw[i];
                    out[i] = .{
                        .udata = ev.udata,
                        .readable = ev.filter == std.c.EVFILT.READ,
                        .writable = ev.filter == std.c.EVFILT.WRITE,
                        .eof_or_err = (ev.flags & (std.c.EV.EOF | std.c.EV.ERROR)) != 0,
                    };
                }
                return n;
            },
            .epoll => {
                var raw: [128]std.os.linux.epoll_event = undefined;
                const cap = @min(out.len, raw.len);
                const rc = std.os.linux.epoll_wait(self.fd, &raw, @intCast(cap), timeout_ms);
                if (std.os.linux.errno(rc) != .SUCCESS) return 0;
                const n: usize = @intCast(rc);
                for (0..n) |i| {
                    const ev = raw[i];
                    out[i] = .{
                        .udata = @intCast(ev.data.u64),
                        .readable = (ev.events & (std.os.linux.EPOLL.IN | std.os.linux.EPOLL.RDHUP)) != 0,
                        .writable = (ev.events & std.os.linux.EPOLL.OUT) != 0,
                        .eof_or_err = (ev.events & (std.os.linux.EPOLL.ERR | std.os.linux.EPOLL.HUP)) != 0,
                    };
                }
                return n;
            },
            .unsupported => return 0,
        }
    }
};

const HeadDecision = union(enum) {
    handoff,
    transport_error: struct {
        status: u16,
        message: []const u8,
        is_head: bool,
    },
    ready: struct {
        head_bytes: usize,
        content_len: usize,
        is_head: bool,
    },
};

/// RFC 9110 §5.6.2 HTTP token byte check (forbids whitespace before `:`,
/// control chars, and delimiter chars in header field names).
fn isHttpTokenChar(c: u8) bool {
    return switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
        else => false,
    };
}

/// Strict RFC 9110 `Content-Length` parser: ASCII digits `'0'..'9'` only
/// (rejects `+`, `-`, `_`, whitespace, and integer overflow).
fn parseStrictContentLength(val: []const u8) ?usize {
    if (val.len == 0) return null;
    var acc: usize = 0;
    for (val) |c| {
        if (c < '0' or c > '9') return null;
        acc = std.math.mul(usize, acc, 10) catch return null;
        acc = std.math.add(usize, acc, @as(usize, c - '0')) catch return null;
    }
    return acc;
}

/// Lightweight zero-allocation HTTP/1.1 head inspector for framing, RFC 9112
/// request-smuggling defense, and handoff routing. Full request parsing is
/// performed by `std.http.Server.receiveHead()` inside `dispatchReactorRequest`.
fn inspectHead(raw: []const u8, head_end: usize, max_body_size: usize, max_inline_body: usize) HeadDecision {
    const head = raw[0..head_end];
    if (std.mem.startsWith(u8, head, "PRI * HTTP/2.0")) return .handoff;

    const first_crlf = std.mem.indexOf(u8, head, "\r\n") orelse head.len;
    const req_line = head[0..first_crlf];
    const sp1 = std.mem.indexOfScalar(u8, req_line, ' ') orelse {
        return .{ .transport_error = .{ .status = 400, .message = "Bad Request", .is_head = false } };
    };
    const method_str = req_line[0..sp1];
    if (method_str.len == 0) {
        return .{ .transport_error = .{ .status = 400, .message = "Bad Request", .is_head = false } };
    }
    for (method_str) |c| {
        if (!isHttpTokenChar(c)) {
            return .{ .transport_error = .{ .status = 400, .message = "Bad Request", .is_head = false } };
        }
    }
    const is_head = std.mem.eql(u8, method_str, "HEAD");
    const rest = req_line[sp1 + 1 ..];
    const sp2 = std.mem.indexOfScalar(u8, rest, ' ') orelse {
        return .{ .transport_error = .{ .status = 400, .message = "Bad Request", .is_head = is_head } };
    };
    const target = rest[0..sp2];
    if (target.len == 0) {
        return .{ .transport_error = .{ .status = 400, .message = "Bad Request", .is_head = is_head } };
    }
    const version = rest[sp2 + 1 ..];
    if (!std.mem.eql(u8, version, "HTTP/1.1") and !std.mem.eql(u8, version, "HTTP/1.0")) {
        return .{ .transport_error = .{ .status = 400, .message = "Bad Request", .is_head = is_head } };
    }

    var content_len: ?usize = null;
    var has_te = false;
    var wants_handoff = false;

    // Scan ALL headers before deciding handoff so conflicting CL + TE or
    // malformed headers are always rejected with 400 (RFC 9112 §6.3).
    if (first_crlf + 2 <= head.len) {
        var it = std.mem.splitSequence(u8, head[first_crlf + 2 ..], "\r\n");
        while (it.next()) |line| {
            if (line.len == 0) continue;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse {
                return .{ .transport_error = .{ .status = 400, .message = "Bad Request", .is_head = is_head } };
            };
            // RFC 9112 §5.1: NO whitespace allowed between field-name and colon.
            const name = line[0..colon];
            if (name.len == 0) {
                return .{ .transport_error = .{ .status = 400, .message = "Bad Request", .is_head = is_head } };
            }
            for (name) |c| {
                if (!isHttpTokenChar(c)) {
                    return .{ .transport_error = .{ .status = 400, .message = "Bad Request", .is_head = is_head } };
                }
            }
            const val = std.mem.trim(u8, line[colon + 1 ..], " \t");

            if (std.ascii.eqlIgnoreCase(name, "upgrade")) {
                wants_handoff = true;
            } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
                has_te = true;
                wants_handoff = true;
            } else if (std.ascii.eqlIgnoreCase(name, "expect")) {
                wants_handoff = true;
            } else if (std.ascii.eqlIgnoreCase(name, "accept")) {
                if (std.ascii.findIgnoreCasePos(val, 0, "text/event-stream") != null) {
                    wants_handoff = true;
                }
            } else if (std.ascii.eqlIgnoreCase(name, "content-length")) {
                const parsed = parseStrictContentLength(val) orelse {
                    return .{ .transport_error = .{ .status = 400, .message = "Bad Request", .is_head = is_head } };
                };
                if (content_len) |prev| {
                    if (prev != parsed) {
                        return .{ .transport_error = .{ .status = 400, .message = "Bad Request", .is_head = is_head } };
                    }
                }
                content_len = parsed;
            }
        }
    }

    // RFC 9112 §6.3: reject messages containing both Transfer-Encoding and
    // Content-Length to eliminate CL.TE / TE.CL request smuggling.
    if (has_te and content_len != null) {
        return .{ .transport_error = .{ .status = 400, .message = "Bad Request", .is_head = is_head } };
    }

    if (wants_handoff) return .handoff;

    const cl = content_len orelse 0;
    if (cl > max_body_size) {
        return .{ .transport_error = .{ .status = 413, .message = "Payload Too Large", .is_head = is_head } };
    }
    if (cl > max_inline_body) {
        return .handoff;
    }

    return .{ .ready = .{
        .head_bytes = head_end + 4,
        .content_len = cl,
        .is_head = is_head,
    } };
}

fn appendTransportError(allocator: std.mem.Allocator, out: *std.ArrayList(u8), status: u16, message: []const u8, is_head: bool) !void {
    const body = if (is_head) "" else message;
    var hdr_buf: [256]u8 = undefined;
    const hdr = std.fmt.bufPrint(
        &hdr_buf,
        "HTTP/1.1 {d} {s}\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{ status, message, message.len },
    ) catch return error.BufferTooSmall;
    try out.appendSlice(allocator, hdr);
    if (body.len > 0) try out.appendSlice(allocator, body);
}

const ConnState = enum {
    reading_head,
    reading_body,
    in_worker,
    writing_response,
};

const max_retained_write_cap: usize = 256 * 1024;
const max_retained_req_cap: usize = 64 * 1024;
/// Fair per-tick pipelining budget per connection (prevents stack recursion
/// and prevents one pipelined client from starving other sockets on the shard).
const max_pipelined_per_tick: usize = 16;

const Conn = struct {
    shard: *Shard,
    stream: std.Io.net.Stream,
    fd: std.posix.fd_t,
    peer_addr: ?std.Io.net.IpAddress = null,
    state: ConnState = .reading_head,

    /// Read buffer for request head (+ pipelined bytes / small bodies).
    read_buf: []u8,
    read_off: usize = 0,
    read_end: usize = 0,
    scan_from: usize = 0,

    /// Current request framing state.
    head_bytes: usize = 0,
    body_from_buf: usize = 0,
    body_needed: usize = 0,
    body_filled: usize = 0,
    is_head: bool = false,
    /// Incremental contiguous buffer `[head][body]` grown ONLY as body bytes
    /// actually arrive over the socket (prevents Content-Length pre-allocation
    /// memory amplification DoS).
    req_buf: std.ArrayList(u8) = .empty,
    use_req_buf: bool = false,

    /// Serialized HTTP/1.1 response waiting to flush.
    write_buf: std.ArrayList(u8) = .empty,
    write_off: usize = 0,
    close_after_write: bool = false,
    keep_alive_next: bool = true,

    req_count: usize = 0,
    force_close_req: bool = false,
    is_idle: bool = false,
    head_started: bool = false,
    deadline_ms: i64 = 0,
    write_armed: bool = false,
    read_armed: bool = false,
    closed: bool = false,

    /// Intrusive next pointer for the lock-guarded `Shard.done` completion list
    /// (zero heap allocations in `postDone` ⇒ cannot OOM or UAF).
    done_next: ?*Conn = null,
    /// True when queued in `shard.deferred_pipeline` for the next event loop turn.
    pipeline_deferred: bool = false,

    /// Index inside `shard.conns` for O(1) swap-remove on close.
    shard_index: usize = 0,

    fn available(self: *const Conn) []const u8 {
        return self.read_buf[self.read_off..self.read_end];
    }

    fn dataLen(self: *const Conn) usize {
        return self.read_end - self.read_off;
    }

    fn requestBytes(self: *const Conn) []const u8 {
        if (self.use_req_buf) return self.req_buf.items;
        return self.read_buf[self.read_off .. self.read_off + self.head_bytes + self.body_from_buf];
    }

    fn releaseReqBuf(self: *Conn, allocator: std.mem.Allocator) void {
        self.use_req_buf = false;
        self.req_buf.clearRetainingCapacity();
        if (self.req_buf.capacity > max_retained_req_cap) {
            self.req_buf.shrinkAndFree(allocator, 0);
        }
    }

    fn compactIfNeeded(self: *Conn) void {
        if (self.read_off == 0) return;
        if (self.read_end < self.read_buf.len) return;
        const n = self.dataLen();
        if (n == 0) {
            self.read_off = 0;
            self.read_end = 0;
            return;
        }
        std.mem.copyForwards(u8, self.read_buf[0..n], self.read_buf[self.read_off..self.read_end]);
        self.read_off = 0;
        self.read_end = n;
    }

    fn consume(self: *Conn, n: usize) void {
        if (n == 0) return;
        if (n >= self.dataLen()) {
            self.read_off = 0;
            self.read_end = 0;
            return;
        }
        self.read_off += n;
    }

    fn resetForReuse(self: *Conn, allocator: std.mem.Allocator, stream: std.Io.net.Stream) void {
        self.releaseReqBuf(allocator);
        self.stream = stream;
        self.fd = stream.socket.handle;
        self.peer_addr = IpExt.peerIpAddress(stream.socket.handle);
        self.state = .reading_head;
        self.read_off = 0;
        self.read_end = 0;
        self.scan_from = 0;
        self.head_bytes = 0;
        self.body_from_buf = 0;
        self.body_needed = 0;
        self.body_filled = 0;
        self.is_head = false;
        self.write_buf.clearRetainingCapacity();
        if (self.write_buf.capacity > max_retained_write_cap) {
            self.write_buf.shrinkAndFree(allocator, 0);
        }
        self.write_off = 0;
        self.close_after_write = false;
        self.keep_alive_next = true;
        self.req_count = 0;
        self.force_close_req = false;
        self.is_idle = false;
        self.head_started = false;
        self.deadline_ms = 0;
        self.write_armed = false;
        self.read_armed = false;
        self.closed = false;
        self.done_next = null;
        self.pipeline_deferred = false;
    }

    fn destroy(self: *Conn, allocator: std.mem.Allocator) void {
        self.req_buf.deinit(allocator);
        self.write_buf.deinit(allocator);
        allocator.free(self.read_buf);
        allocator.destroy(self);
    }
};

/// Fixed-size worker pool for offloading blocking handlers off reactor shards.
const WorkerPool = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    server: *Server,
    threads: []std.Thread,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    queue: std.ArrayList(*Conn) = .empty,
    queue_head: usize = 0,
    queue_cap: usize = 0,
    stopping: bool = false,

    fn init(allocator: std.mem.Allocator, io: std.Io, server: *Server, count: usize, queue_cap: usize) !*WorkerPool {
        const pool = try allocator.create(WorkerPool);
        errdefer allocator.destroy(pool);
        const threads = try allocator.alloc(std.Thread, count);
        errdefer allocator.free(threads);

        pool.* = .{
            .allocator = allocator,
            .io = io,
            .server = server,
            .threads = threads,
            .queue_cap = queue_cap,
        };

        var spawned: usize = 0;
        errdefer {
            pool.mutex.lockUncancelable(io);
            pool.stopping = true;
            pool.cond.broadcast(io);
            pool.mutex.unlock(io);
            for (threads[0..spawned]) |th| th.join();
            pool.queue.deinit(allocator);
        }

        for (0..count) |i| {
            threads[i] = try std.Thread.spawn(.{ .stack_size = 2 * 1024 * 1024 }, workerMain, .{pool});
            spawned += 1;
        }
        return pool;
    }

    fn submit(self: *WorkerPool, conn: *Conn) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping) return error.Stopping;
        const depth = self.queue.items.len - self.queue_head;
        if (self.queue_cap != 0 and depth >= self.queue_cap) {
            _ = self.server.reactor_worker_rejected_total.fetchAdd(1, .monotonic);
            return error.QueueFull;
        }
        try self.queue.append(self.allocator, conn);
        self.cond.signal(self.io);
    }

    fn stopWorkers(self: *WorkerPool) void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);

        for (self.threads) |th| th.join();
    }

    fn destroy(self: *WorkerPool) void {
        self.queue.deinit(self.allocator);
        self.allocator.free(self.threads);
        self.allocator.destroy(self);
    }

    fn shutdown(self: *WorkerPool) void {
        self.stopWorkers();
        self.destroy();
    }

    fn workerMain(self: *WorkerPool) void {
        while (true) {
            const conn: *Conn = blk: {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                while (self.queue_head >= self.queue.items.len) {
                    if (self.stopping) return;
                    self.cond.wait(self.io, &self.mutex) catch {};
                }
                const c = self.queue.items[self.queue_head];
                self.queue_head += 1;
                if (self.queue_head >= self.queue.items.len) {
                    self.queue.clearRetainingCapacity();
                    self.queue_head = 0;
                } else if (self.queue_head >= 256 and self.queue_head * 2 >= self.queue.items.len) {
                    const rem = self.queue.items.len - self.queue_head;
                    std.mem.copyForwards(*Conn, self.queue.items[0..rem], self.queue.items[self.queue_head..]);
                    self.queue.items.len = rem;
                    self.queue_head = 0;
                }
                break :blk c;
            };

            conn.keep_alive_next = self.server.dispatchReactorRequest(
                conn.requestBytes(),
                conn.peer_addr,
                conn.force_close_req,
                &conn.write_buf,
            );

            conn.shard.postDone(conn);
        }
    }
};

const max_free_conns: usize = 64;

const Shard = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    server: *Server,
    worker_pool: ?*WorkerPool,
    max_inline_body: usize,
    poller: Poller = .{},
    wake_r: std.posix.fd_t = -1,
    wake_w: std.posix.fd_t = -1,
    wake_pending: std.atomic.Value(bool) = .init(false),
    draining: std.atomic.Value(bool) = .init(false),
    stopping: std.atomic.Value(bool) = .init(false),

    incoming_mutex: std.Io.Mutex = .init,
    incoming: std.ArrayList(std.Io.net.Stream) = .empty,

    /// Intrusive FIFO list of worker-completed connections (allocation-free).
    done_mutex: std.Io.Mutex = .init,
    done_head: ?*Conn = null,
    done_tail: ?*Conn = null,

    /// Owned exclusively by the shard thread.
    conns: std.ArrayList(*Conn) = .empty,
    free_conns: std.ArrayList(*Conn) = .empty,
    /// Connections that hit `max_pipelined_per_tick` with buffered bytes left;
    /// drained iteratively on the next loop turn without recursion.
    deferred_pipeline: std.ArrayList(*Conn) = .empty,
    /// Deferred destruction list drained after each poller batch so a second
    /// event for the same `udata` in the same batch always observes `closed`.
    pending_free: std.ArrayList(*Conn) = .empty,
    last_sweep_ms: i64 = 0,
    thread: ?std.Thread = null,

    fn init(
        self: *Shard,
        allocator: std.mem.Allocator,
        io: std.Io,
        server: *Server,
        worker_pool: ?*WorkerPool,
        max_inline_body: usize,
    ) !void {
        self.* = .{
            .allocator = allocator,
            .io = io,
            .server = server,
            .worker_pool = worker_pool,
            .max_inline_body = max_inline_body,
            .last_sweep_ms = monoNowMs(),
        };

        var pipe_fds: [2]std.posix.fd_t = .{ -1, -1 };
        if (std.c.pipe(&pipe_fds) != 0) return error.PipeFailed;
        errdefer {
            _ = std.c.close(pipe_fds[0]);
            _ = std.c.close(pipe_fds[1]);
        }
        try setNonBlocking(pipe_fds[0], true);
        try setNonBlocking(pipe_fds[1], true);

        self.poller = try Poller.init();
        errdefer self.poller.deinit();

        try self.poller.addRead(pipe_fds[0], 0);
        self.wake_r = pipe_fds[0];
        self.wake_w = pipe_fds[1];
    }

    fn startThread(self: *Shard) !void {
        self.thread = try std.Thread.spawn(.{ .stack_size = 2 * 1024 * 1024 }, run, .{self});
    }

    fn wake(self: *Shard) void {
        if (self.wake_w < 0) return;
        if (self.wake_pending.swap(true, .seq_cst)) return;
        const b = [1]u8{1};
        _ = std.c.write(self.wake_w, &b, 1);
    }

    fn drainWakePipe(self: *Shard) void {
        var scratch: [64]u8 = undefined;
        while (true) {
            const rc = std.c.read(self.wake_r, &scratch, scratch.len);
            if (rc <= 0) break;
        }
    }

    fn enqueueStream(self: *Shard, stream: std.Io.net.Stream) !void {
        self.incoming_mutex.lockUncancelable(self.io);
        defer self.incoming_mutex.unlock(self.io);
        if (self.stopping.load(.acquire) or self.draining.load(.acquire)) return error.Stopping;
        try self.incoming.append(self.allocator, stream);
        self.wake();
    }

    /// Allocation-free completion handback from a worker thread.
    fn postDone(self: *Shard, conn: *Conn) void {
        self.done_mutex.lockUncancelable(self.io);
        conn.done_next = null;
        if (self.done_tail) |tail| {
            tail.done_next = conn;
        } else {
            self.done_head = conn;
        }
        self.done_tail = conn;
        self.done_mutex.unlock(self.io);
        self.wake();
    }

    fn requestDrain(self: *Shard) void {
        self.draining.store(true, .release);
        self.wake();
    }

    fn requestStop(self: *Shard) void {
        self.draining.store(true, .release);
        self.stopping.store(true, .release);
        self.wake();
    }

    fn joinAndDeinit(self: *Shard) void {
        if (self.thread) |th| {
            th.join();
            self.thread = null;
        }
        for (self.incoming.items) |s| {
            _ = self.server.active_conns.fetchSub(1, .monotonic);
            s.close(self.io);
        }
        self.incoming.deinit(self.allocator);
        self.deferred_pipeline.deinit(self.allocator);
        for (self.free_conns.items) |c| c.destroy(self.allocator);
        self.free_conns.deinit(self.allocator);
        for (self.pending_free.items) |c| c.destroy(self.allocator);
        self.pending_free.deinit(self.allocator);
        self.conns.deinit(self.allocator);
        self.poller.deinit();
        if (self.wake_r >= 0) _ = std.c.close(self.wake_r);
        if (self.wake_w >= 0) _ = std.c.close(self.wake_w);
        self.wake_r = -1;
        self.wake_w = -1;
    }

    fn effectiveHeaderTimeoutMs(self: *const Shard) u64 {
        if (self.server.config.read_header_timeout_ms != 0)
            return self.server.config.read_header_timeout_ms;
        return self.server.config.read_timeout_ms;
    }

    fn effectiveIdleTimeoutMs(self: *const Shard) u64 {
        if (self.server.config.idle_timeout_ms != 0)
            return self.server.config.idle_timeout_ms;
        return self.server.config.read_timeout_ms;
    }

    fn acquireConn(self: *Shard, stream: std.Io.net.Stream) !*Conn {
        if (self.free_conns.items.len > 0) {
            const c = self.free_conns.pop().?;
            c.resetForReuse(self.allocator, stream);
            return c;
        }
        const read_cap = @max(self.server.config.conn_read_buffer_bytes * 2, 16 * 1024);
        const read_buf = try self.allocator.alloc(u8, read_cap);
        errdefer self.allocator.free(read_buf);
        const c = try self.allocator.create(Conn);
        c.* = .{
            .shard = self,
            .stream = stream,
            .fd = stream.socket.handle,
            .peer_addr = IpExt.peerIpAddress(stream.socket.handle),
            .read_buf = read_buf,
        };
        return c;
    }

    fn addConn(self: *Shard, stream: std.Io.net.Stream) void {
        if (self.server.metrics) |m| m.recordConnection();
        setNonBlocking(stream.socket.handle, true) catch {
            _ = self.server.active_conns.fetchSub(1, .monotonic);
            stream.close(self.io);
            return;
        };
        const conn = self.acquireConn(stream) catch {
            _ = self.server.active_conns.fetchSub(1, .monotonic);
            stream.close(self.io);
            return;
        };
        conn.shard_index = self.conns.items.len;
        self.conns.append(self.allocator, conn) catch {
            _ = self.server.active_conns.fetchSub(1, .monotonic);
            stream.close(self.io);
            conn.destroy(self.allocator);
            return;
        };
        self.poller.addRead(conn.fd, @intFromPtr(conn)) catch {
            _ = self.conns.pop();
            _ = self.server.active_conns.fetchSub(1, .monotonic);
            stream.close(self.io);
            conn.destroy(self.allocator);
            return;
        };
        conn.read_armed = true;
        conn.deadline_ms = deadlineAfter(monoNowMs(), self.effectiveHeaderTimeoutMs());
    }

    fn detachFromShard(self: *Shard, conn: *Conn) void {
        self.poller.del(conn.fd);
        if (conn.pipeline_deferred) {
            for (self.deferred_pipeline.items, 0..) |item, i| {
                if (item == conn) {
                    _ = self.deferred_pipeline.swapRemove(i);
                    break;
                }
            }
            conn.pipeline_deferred = false;
        }
        const idx = conn.shard_index;
        const last = self.conns.items.len - 1;
        if (idx != last) {
            const moved = self.conns.items[last];
            self.conns.items[idx] = moved;
            moved.shard_index = idx;
        }
        _ = self.conns.pop();
    }

    fn retireConn(self: *Shard, conn: *Conn) void {
        conn.releaseReqBuf(self.allocator);
        if (self.free_conns.items.len < max_free_conns) {
            self.free_conns.append(self.allocator, conn) catch {
                self.pending_free.append(self.allocator, conn) catch {
                    conn.destroy(self.allocator);
                };
            };
        } else {
            self.pending_free.append(self.allocator, conn) catch {
                conn.destroy(self.allocator);
            };
        }
    }

    fn drainPendingFree(self: *Shard) void {
        for (self.pending_free.items) |c| c.destroy(self.allocator);
        self.pending_free.clearRetainingCapacity();
    }

    fn closeConn(self: *Shard, conn: *Conn) void {
        if (conn.closed) return;
        conn.closed = true;
        self.detachFromShard(conn);
        _ = self.server.active_conns.fetchSub(1, .monotonic);
        conn.stream.close(self.io);
        self.retireConn(conn);
    }

    fn handoffConn(self: *Shard, conn: *Conn) void {
        if (conn.closed) return;
        conn.closed = true;
        self.detachFromShard(conn);
        const stream = conn.stream;
        const unread = conn.available();
        const prefetched: ?[]u8 = if (unread.len > 0)
            self.allocator.dupe(u8, unread) catch {
                // Never hand off a truncated request prefix — close cleanly.
                _ = self.server.active_conns.fetchSub(1, .monotonic);
                stream.close(self.io);
                self.retireConn(conn);
                return;
            }
        else
            null;
        setNonBlocking(stream.socket.handle, false) catch {
            if (prefetched) |p| self.allocator.free(p);
            _ = self.server.active_conns.fetchSub(1, .monotonic);
            stream.close(self.io);
            self.retireConn(conn);
            return;
        };
        self.retireConn(conn);
        _ = self.server.reactor_handoffs_total.fetchAdd(1, .monotonic);
        // Transfers both fd and active_conns slot ownership to the blocking fiber.
        self.server.dispatchReactorHandoff(stream, prefetched);
    }

    fn closeIdleConnsOnDrain(self: *Shard) void {
        var i: usize = 0;
        while (i < self.conns.items.len) {
            const c = self.conns.items[i];
            if (c.state == .reading_head and c.is_idle and !c.head_started and c.dataLen() == 0) {
                self.closeConn(c);
            } else {
                i += 1;
            }
        }
    }

    fn scheduleDeferredPipeline(self: *Shard, conn: *Conn) void {
        if (conn.pipeline_deferred or conn.closed) return;
        self.deferred_pipeline.append(self.allocator, conn) catch {
            // OOM scheduling continuation: close cleanly rather than stalling.
            self.closeConn(conn);
            return;
        };
        conn.pipeline_deferred = true;
    }

    /// Iteratively advance buffered pipelined requests on `conn` (zero mutual
    /// recursion between `onWritable` and `tryAdvanceHead`), capped at
    /// `max_pipelined_per_tick` requests per turn for shard fairness.
    fn drivePipelined(self: *Shard, conn: *Conn) void {
        var budget: usize = max_pipelined_per_tick;
        while (!conn.closed and conn.state == .reading_head and conn.dataLen() > 0) {
            if (budget == 0) {
                self.scheduleDeferredPipeline(conn);
                return;
            }
            budget -= 1;
            if (!conn.head_started) {
                conn.head_started = true;
                conn.deadline_ms = deadlineAfter(monoNowMs(), self.effectiveHeaderTimeoutMs());
            }
            const status = self.tryAdvanceHead(conn);
            switch (status) {
                .need_more_bytes, .transitioned => return,
                .completed_inline => continue,
            }
        }
    }

    fn run(self: *Shard) void {
        var events: [128]ReadyEvent = undefined;
        var batch_streams: std.ArrayList(std.Io.net.Stream) = .empty;
        defer batch_streams.deinit(self.allocator);
        var batch_deferred: std.ArrayList(*Conn) = .empty;
        defer batch_deferred.deinit(self.allocator);

        while (true) {
            // Dekker ordering against `wake()`: clear `wake_pending` before
            // inspecting `incoming`/`done` so concurrent producers always see
            // `false` and write a wake byte.
            self.wake_pending.store(false, .seq_cst);

            {
                self.incoming_mutex.lockUncancelable(self.io);
                if (self.incoming.items.len > 0) {
                    std.mem.swap(std.ArrayList(std.Io.net.Stream), &self.incoming, &batch_streams);
                }
                self.incoming_mutex.unlock(self.io);
            }
            for (batch_streams.items) |s| self.addConn(s);
            batch_streams.clearRetainingCapacity();

            // Drain allocation-free intrusive worker completion list.
            const done_list: ?*Conn = blk: {
                self.done_mutex.lockUncancelable(self.io);
                defer self.done_mutex.unlock(self.io);
                const h = self.done_head;
                self.done_head = null;
                self.done_tail = null;
                break :blk h;
            };
            var cur = done_list;
            while (cur) |c| {
                cur = c.done_next;
                c.done_next = null;
                if (self.finishExecution(c, c.keep_alive_next)) {
                    if (!self.stopping.load(.acquire)) self.drivePipelined(c);
                }
            }

            // Continue any connections that hit `max_pipelined_per_tick` on the
            // previous loop turn.
            if (self.deferred_pipeline.items.len > 0 and !self.stopping.load(.acquire)) {
                std.mem.swap(std.ArrayList(*Conn), &self.deferred_pipeline, &batch_deferred);
                for (batch_deferred.items) |c| {
                    c.pipeline_deferred = false;
                    if (!c.closed and c.state == .reading_head and c.dataLen() > 0) {
                        self.drivePipelined(c);
                    }
                }
                batch_deferred.clearRetainingCapacity();
            }

            if (self.draining.load(.acquire)) {
                self.closeIdleConnsOnDrain();
                self.drainPendingFree();
            }

            if (self.stopping.load(.acquire)) {
                var in_worker_count: usize = 0;
                for (self.conns.items) |c| {
                    if (c.state == .in_worker) in_worker_count += 1;
                }
                if (in_worker_count == 0) break;
            }

            const poll_timeout_ms: i32 = if (self.deferred_pipeline.items.len > 0) 0 else 50;
            const n = self.poller.wait(&events, poll_timeout_ms);
            for (events[0..n]) |ev| {
                if (ev.udata == 0) {
                    self.drainWakePipe();
                    continue;
                }
                const conn: *Conn = @ptrFromInt(ev.udata);
                if (conn.closed or conn.state == .in_worker) continue;
                if (ev.writable and conn.state == .writing_response) {
                    if (self.onWritable(conn) and !self.stopping.load(.acquire)) {
                        self.drivePipelined(conn);
                    }
                    if (conn.closed) continue;
                }
                if (ev.readable and !self.stopping.load(.acquire) and (conn.state == .reading_head or conn.state == .reading_body)) {
                    self.onReadable(conn);
                    if (conn.closed) continue;
                }
                if (ev.eof_or_err and !conn.closed and conn.state != .in_worker) {
                    if (conn.state == .writing_response or
                        conn.state == .reading_body or
                        (conn.state == .reading_head and conn.dataLen() == 0))
                    {
                        self.closeConn(conn);
                    }
                }
            }
            self.drainPendingFree();

            const now_ms = monoNowMs();
            if (now_ms - self.last_sweep_ms >= 50) {
                self.last_sweep_ms = now_ms;
                self.sweepTimeouts(now_ms);
                self.drainPendingFree();
            }
        }

        while (self.conns.items.len > 0) {
            const c = self.conns.items[self.conns.items.len - 1];
            self.closeConn(c);
        }
        self.drainPendingFree();
    }

    fn sweepTimeouts(self: *Shard, now_ms: i64) void {
        var i: usize = 0;
        while (i < self.conns.items.len) {
            const conn = self.conns.items[i];
            if (conn.state == .in_worker or conn.deadline_ms == 0 or now_ms < conn.deadline_ms) {
                i += 1;
                continue;
            }
            switch (conn.state) {
                .reading_head => {
                    if (conn.is_idle and !conn.head_started) {
                        self.closeConn(conn);
                    } else {
                        self.sendTransportErrorAndClose(conn, 408, "Request Timeout", false);
                        if (i < self.conns.items.len and self.conns.items[i] == conn) i += 1;
                    }
                },
                .reading_body => {
                    self.sendTransportErrorAndClose(conn, 408, "Request Timeout", conn.is_head);
                    if (i < self.conns.items.len and self.conns.items[i] == conn) i += 1;
                },
                .writing_response => {
                    self.closeConn(conn);
                },
                .in_worker => {
                    i += 1;
                },
            }
        }
    }

    fn onReadable(self: *Shard, conn: *Conn) void {
        var req_budget: usize = max_pipelined_per_tick;
        while (!conn.closed) {
            switch (conn.state) {
                .reading_head => {
                    if (req_budget == 0) {
                        if (conn.dataLen() > 0) self.scheduleDeferredPipeline(conn);
                        return;
                    }
                    conn.compactIfNeeded();
                    if (conn.read_end >= conn.read_buf.len) {
                        self.sendTransportErrorAndClose(conn, 431, "Request Header Fields Too Large", false);
                        return;
                    }
                    const rc = std.c.recv(
                        conn.fd,
                        conn.read_buf[conn.read_end..].ptr,
                        conn.read_buf.len - conn.read_end,
                        std.posix.MSG.DONTWAIT,
                    );
                    switch (std.posix.errno(rc)) {
                        .SUCCESS => {
                            const n: usize = @intCast(rc);
                            if (n == 0) {
                                self.closeConn(conn);
                                return;
                            }
                            if (!conn.head_started) {
                                conn.head_started = true;
                                conn.deadline_ms = deadlineAfter(monoNowMs(), self.effectiveHeaderTimeoutMs());
                            }
                            conn.read_end += n;
                            // Process all complete pipelined requests now in `read_buf`
                            // iteratively (zero recursion), capped by `req_budget`.
                            while (!conn.closed and conn.state == .reading_head and conn.dataLen() > 0) {
                                if (req_budget == 0) {
                                    self.scheduleDeferredPipeline(conn);
                                    return;
                                }
                                req_budget -= 1;
                                switch (self.tryAdvanceHead(conn)) {
                                    .need_more_bytes => break,
                                    .transitioned => {
                                        // If we moved into `.reading_body`, keep looping
                                        // the outer switch to drain any body bytes ready now.
                                        if (conn.state == .reading_body) break;
                                        return;
                                    },
                                    .completed_inline => {
                                        // Request executed & response flushed inline; continue
                                        // with any remaining pipelined bytes in `read_buf`.
                                        if (!conn.head_started and conn.dataLen() > 0) {
                                            conn.head_started = true;
                                            conn.deadline_ms = deadlineAfter(monoNowMs(), self.effectiveHeaderTimeoutMs());
                                        }
                                        continue;
                                    },
                                }
                            }
                        },
                        .INTR => continue,
                        .AGAIN => return,
                        else => {
                            self.closeConn(conn);
                            return;
                        },
                    }
                },
                .reading_body => {
                    var chunk: [16384]u8 = undefined;
                    const want = @min(chunk.len, conn.body_needed - conn.body_filled);
                    const rc = std.c.recv(
                        conn.fd,
                        &chunk,
                        want,
                        std.posix.MSG.DONTWAIT,
                    );
                    switch (std.posix.errno(rc)) {
                        .SUCCESS => {
                            const n: usize = @intCast(rc);
                            if (n == 0) {
                                self.sendTransportErrorAndClose(conn, 400, "Bad Request", conn.is_head);
                                return;
                            }
                            conn.req_buf.appendSlice(self.allocator, chunk[0..n]) catch {
                                self.sendTransportErrorAndClose(conn, 500, "Internal Server Error", conn.is_head);
                                return;
                            };
                            conn.body_filled += n;
                            if (conn.body_filled >= conn.body_needed) {
                                if (self.startExecution(conn)) {
                                    // Response flushed inline; handle any pipelined bytes iteratively.
                                    self.drivePipelined(conn);
                                }
                                return;
                            }
                        },
                        .INTR => continue,
                        .AGAIN => return,
                        else => {
                            self.closeConn(conn);
                            return;
                        },
                    }
                },
                .in_worker, .writing_response => return,
            }
        }
    }

    const HeadAdvanceStatus = enum {
        /// `\r\n\r\n` not yet received — caller should read more bytes.
        need_more_bytes,
        /// Moved to `.reading_body`, `.in_worker`, `.writing_response`, handed off, or closed.
        transitioned,
        /// Executed inline AND response flushed completely; `conn` is back in `.reading_head`.
        completed_inline,
    };

    fn tryAdvanceHead(self: *Shard, conn: *Conn) HeadAdvanceStatus {
        const avail = conn.available();
        const search_start = if (conn.scan_from > 3) conn.scan_from - 3 else 0;
        const rel = std.mem.indexOf(u8, avail[search_start..], "\r\n\r\n") orelse {
            conn.scan_from = avail.len;
            return .need_more_bytes;
        };
        const head_end = search_start + rel;

        switch (inspectHead(avail, head_end, self.server.config.max_body_size, self.max_inline_body)) {
            .handoff => {
                self.handoffConn(conn);
                return .transitioned;
            },
            .transport_error => |te| {
                self.sendTransportErrorAndClose(conn, te.status, te.message, te.is_head);
                return .transitioned;
            },
            .ready => |ready| {
                conn.head_bytes = ready.head_bytes;
                conn.is_head = ready.is_head;
                if (ready.content_len == 0) {
                    conn.body_from_buf = 0;
                    conn.body_needed = 0;
                    conn.body_filled = 0;
                    conn.releaseReqBuf(self.allocator);
                    return if (self.startExecution(conn)) .completed_inline else .transitioned;
                }
                const extra: usize = if (avail.len > ready.head_bytes) avail.len - ready.head_bytes else 0;
                if (extra >= ready.content_len) {
                    conn.body_from_buf = ready.content_len;
                    conn.body_needed = ready.content_len;
                    conn.body_filled = ready.content_len;
                    conn.releaseReqBuf(self.allocator);
                    return if (self.startExecution(conn)) .completed_inline else .transitioned;
                }
                // Incremental body buffering: copy ONLY bytes actually received so
                // far (`head + extra`), never pre-allocating declared Content-Length.
                conn.req_buf.clearRetainingCapacity();
                conn.req_buf.appendSlice(self.allocator, avail[0 .. ready.head_bytes + extra]) catch {
                    self.sendTransportErrorAndClose(conn, 500, "Internal Server Error", ready.is_head);
                    return .transitioned;
                };
                conn.use_req_buf = true;
                conn.body_from_buf = extra;
                conn.body_needed = ready.content_len;
                conn.body_filled = extra;
                conn.state = .reading_body;
                conn.deadline_ms = deadlineAfter(monoNowMs(), self.server.config.read_timeout_ms);
                return .transitioned;
            },
        }
    }

    /// Returns true if execution completed inline AND the full response flushed
    /// synchronously, leaving `conn` back in `.reading_head`.
    fn startExecution(self: *Shard, conn: *Conn) bool {
        conn.write_buf.clearRetainingCapacity();
        conn.write_off = 0;
        conn.force_close_req = (conn.req_count + 1) >= self.server.config.max_requests_per_conn or
            self.draining.load(.acquire) or
            self.stopping.load(.acquire);
        if (self.worker_pool) |pool| {
            self.poller.setEvents(conn.fd, @intFromPtr(conn), false, false) catch {
                self.closeConn(conn);
                return false;
            };
            conn.read_armed = false;
            conn.write_armed = false;
            conn.state = .in_worker;
            pool.submit(conn) catch |err| {
                conn.releaseReqBuf(self.allocator);
                if (err == error.QueueFull) {
                    self.sendTransportErrorAndClose(conn, 503, "Service Unavailable", conn.is_head);
                    return false;
                }
                self.closeConn(conn);
                return false;
            };
            return false;
        }
        const keep_alive = self.server.dispatchReactorRequest(
            conn.requestBytes(),
            conn.peer_addr,
            conn.force_close_req,
            &conn.write_buf,
        );
        return self.finishExecution(conn, keep_alive);
    }

    fn sendTransportErrorAndClose(self: *Shard, conn: *Conn, status: u16, message: []const u8, is_head: bool) void {
        conn.releaseReqBuf(self.allocator);
        conn.write_buf.clearRetainingCapacity();
        conn.write_off = 0;
        appendTransportError(self.allocator, &conn.write_buf, status, message, is_head) catch {
            self.closeConn(conn);
            return;
        };
        conn.close_after_write = true;
        _ = self.beginWrite(conn);
    }

    /// Returns true if the response flushed completely and `conn` returned to
    /// `.reading_head` for keep-alive reuse.
    fn finishExecution(self: *Shard, conn: *Conn, keep_alive: bool) bool {
        conn.releaseReqBuf(self.allocator);
        conn.consume(conn.head_bytes + conn.body_from_buf);
        conn.head_bytes = 0;
        conn.body_from_buf = 0;
        conn.body_needed = 0;
        conn.body_filled = 0;
        conn.scan_from = 0;
        conn.req_count += 1;

        conn.close_after_write = !keep_alive or
            conn.req_count >= self.server.config.max_requests_per_conn or
            self.draining.load(.acquire) or
            self.stopping.load(.acquire);

        return self.beginWrite(conn);
    }

    fn beginWrite(self: *Shard, conn: *Conn) bool {
        conn.state = .writing_response;
        // Absolute wall-clock write deadline set ONCE per response (never
        // refreshed on EAGAIN) so slow-read attacks cannot bypass write_timeout_ms.
        conn.deadline_ms = deadlineAfter(monoNowMs(), self.server.config.write_timeout_ms);
        return self.onWritable(conn);
    }

    /// Returns true when the response has completely flushed and `conn` is back
    /// in `.reading_head` (caller may then iteratively process pipelined bytes).
    fn onWritable(self: *Shard, conn: *Conn) bool {
        if (conn.deadline_ms != 0 and monoNowMs() >= conn.deadline_ms) {
            self.closeConn(conn);
            return false;
        }
        const bytes = conn.write_buf.items;
        while (conn.write_off < bytes.len) {
            const rc = std.c.send(
                conn.fd,
                bytes[conn.write_off..].ptr,
                bytes.len - conn.write_off,
                std.posix.MSG.NOSIGNAL | std.posix.MSG.DONTWAIT,
            );
            switch (std.posix.errno(rc)) {
                .SUCCESS => {
                    const n: usize = @intCast(rc);
                    if (n == 0) {
                        self.closeConn(conn);
                        return false;
                    }
                    conn.write_off += n;
                },
                .INTR => continue,
                .AGAIN => {
                    if (conn.deadline_ms != 0 and monoNowMs() >= conn.deadline_ms) {
                        self.closeConn(conn);
                        return false;
                    }
                    if (!conn.write_armed) {
                        self.poller.setEvents(conn.fd, @intFromPtr(conn), false, true) catch {
                            self.closeConn(conn);
                            return false;
                        };
                        conn.read_armed = false;
                        conn.write_armed = true;
                    }
                    return false;
                },
                else => {
                    self.closeConn(conn);
                    return false;
                },
            }
        }

        conn.write_buf.clearRetainingCapacity();
        if (conn.write_buf.capacity > max_retained_write_cap) {
            conn.write_buf.shrinkAndFree(self.allocator, 0);
        }
        conn.write_off = 0;

        if (conn.close_after_write) {
            self.closeConn(conn);
            return false;
        }

        // Transition back to keep-alive reading (no recursive call to tryAdvanceHead).
        conn.state = .reading_head;
        conn.head_started = false;
        conn.is_idle = conn.dataLen() == 0;
        const next_timeout_ms = if (conn.is_idle)
            self.effectiveIdleTimeoutMs()
        else
            self.effectiveHeaderTimeoutMs();
        conn.deadline_ms = deadlineAfter(monoNowMs(), next_timeout_ms);

        if (!conn.read_armed or conn.write_armed) {
            self.poller.setEvents(conn.fd, @intFromPtr(conn), true, false) catch {
                self.closeConn(conn);
                return false;
            };
            conn.read_armed = true;
            conn.write_armed = false;
        }
        return true;
    }
};

pub const Reactor = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    shards: []Shard,
    worker_pool: ?*WorkerPool,
    next_shard: std.atomic.Value(usize) = .init(0),

    pub fn init(allocator: std.mem.Allocator, io: std.Io, server: *Server, cfg: Config) !*Reactor {
        if (!supported) return error.Unsupported;

        const shard_count: usize = if (cfg.shards != 0)
            cfg.shards
        else blk: {
            const cpus = std.Thread.getCpuCount() catch 4;
            break :blk @min(@max(cpus, 1), 8);
        };

        const r = try allocator.create(Reactor);
        errdefer allocator.destroy(r);

        const worker_pool: ?*WorkerPool = if (cfg.worker_threads > 0)
            try WorkerPool.init(allocator, io, server, cfg.worker_threads, cfg.worker_queue_cap)
        else
            null;
        errdefer if (worker_pool) |wp| wp.shutdown();

        const shards = try allocator.alloc(Shard, shard_count);
        errdefer allocator.free(shards);

        var initialized: usize = 0;
        errdefer {
            for (shards[0..initialized]) |*s| {
                s.requestStop();
                s.joinAndDeinit();
            }
        }

        for (shards) |*s| {
            try s.init(allocator, io, server, worker_pool, cfg.max_inline_body);
            initialized += 1;
        }
        for (shards) |*s| {
            try s.startThread();
        }

        r.* = .{
            .allocator = allocator,
            .io = io,
            .shards = shards,
            .worker_pool = worker_pool,
        };
        return r;
    }

    pub fn dispatch(self: *Reactor, stream: std.Io.net.Stream) !void {
        const idx = self.next_shard.fetchAdd(1, .monotonic) % self.shards.len;
        try self.shards[idx].enqueueStream(stream);
    }

    /// Close idle keep-alive connections and prevent further keep-alive rounds
    /// while letting in-flight requests finish before `stopAndDeinit`.
    pub fn beginDrain(self: *Reactor) void {
        for (self.shards) |*s| s.requestDrain();
    }

    pub fn stopAndDeinit(self: *Reactor) void {
        // 1. Signal shards to stop accepting/reading new work.
        for (self.shards) |*s| s.requestStop();
        // 2. Drain and join worker threads BEFORE joining shards so any
        //    in-flight `postDone` still targets live shards, while keeping the
        //    `WorkerPool` allocation alive until shards have exited (prevents
        //    UAF if a shard raced into `pool.submit()`).
        if (self.worker_pool) |wp| wp.stopWorkers();
        for (self.shards) |*s| s.requestStop();
        for (self.shards) |*s| s.joinAndDeinit();
        if (self.worker_pool) |wp| {
            wp.destroy();
            self.worker_pool = null;
        }
        self.allocator.free(self.shards);
        self.allocator.destroy(self);
    }
};

test "inspectHead routes normal, oversized, malformed, smuggling, and handoff requests" {
    const req1 = "GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n";
    switch (inspectHead(req1, req1.len - 4, 1024, 512)) {
        .ready => |r| {
            try std.testing.expectEqual(@as(usize, 0), r.content_len);
            try std.testing.expectEqual(req1.len, r.head_bytes);
            try std.testing.expect(!r.is_head);
        },
        else => return error.UnexpectedDecision,
    }

    const ws = "GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n";
    try std.testing.expect(inspectHead(ws, ws.len - 4, 1024, 512) == .handoff);

    const sse = "GET /events HTTP/1.1\r\nHost: localhost\r\nAccept: text/event-stream\r\n\r\n";
    try std.testing.expect(inspectHead(sse, sse.len - 4, 1024, 512) == .handoff);

    const chunked = "POST /upload HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n";
    try std.testing.expect(inspectHead(chunked, chunked.len - 4, 1024, 512) == .handoff);

    const big_inline = "POST /big HTTP/1.1\r\nHost: localhost\r\nContent-Length: 600\r\n\r\n";
    try std.testing.expect(inspectHead(big_inline, big_inline.len - 4, 1024, 512) == .handoff);

    const too_big = "POST /huge HTTP/1.1\r\nHost: localhost\r\nContent-Length: 2048\r\n\r\n";
    switch (inspectHead(too_big, too_big.len - 4, 1024, 512)) {
        .transport_error => |te| try std.testing.expectEqual(@as(u16, 413), te.status),
        else => return error.UnexpectedDecision,
    }

    // RFC 9112 smuggling defenses:
    // 1) Duplicate conflicting Content-Length → 400
    const dup_cl = "POST /bad HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\n";
    switch (inspectHead(dup_cl, dup_cl.len - 4, 1024, 512)) {
        .transport_error => |te| try std.testing.expectEqual(@as(u16, 400), te.status),
        else => return error.UnexpectedDecision,
    }

    // 2) Both Transfer-Encoding and Content-Length (TE before CL or CL before TE) → 400
    const te_cl = "POST /smuggle HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n";
    switch (inspectHead(te_cl, te_cl.len - 4, 1024, 512)) {
        .transport_error => |te| try std.testing.expectEqual(@as(u16, 400), te.status),
        else => return error.UnexpectedDecision,
    }
    const cl_te = "POST /smuggle HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n";
    switch (inspectHead(cl_te, cl_te.len - 4, 1024, 512)) {
        .transport_error => |te| try std.testing.expectEqual(@as(u16, 400), te.status),
        else => return error.UnexpectedDecision,
    }

    // 3) Whitespace before colon in header name → 400
    const ws_before_colon = "POST /smuggle HTTP/1.1\r\nHost: localhost\r\nContent-Length : 5\r\n\r\n";
    switch (inspectHead(ws_before_colon, ws_before_colon.len - 4, 1024, 512)) {
        .transport_error => |te| try std.testing.expectEqual(@as(u16, 400), te.status),
        else => return error.UnexpectedDecision,
    }

    // 4) Non-digit Content-Length (`+5`, `1_0`) → 400
    const plus_cl = "POST /smuggle HTTP/1.1\r\nHost: localhost\r\nContent-Length: +5\r\n\r\n";
    switch (inspectHead(plus_cl, plus_cl.len - 4, 1024, 512)) {
        .transport_error => |te| try std.testing.expectEqual(@as(u16, 400), te.status),
        else => return error.UnexpectedDecision,
    }
    const under_cl = "POST /smuggle HTTP/1.1\r\nHost: localhost\r\nContent-Length: 1_0\r\n\r\n";
    switch (inspectHead(under_cl, under_cl.len - 4, 1024, 512)) {
        .transport_error => |te| try std.testing.expectEqual(@as(u16, 400), te.status),
        else => return error.UnexpectedDecision,
    }
}
