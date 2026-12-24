//! Regression coverage for the server shutdown path.
//!
//! A server that is asked to stop while a connection is still open used to
//! die with "panic: reached unreachable code". The drain path called
//! `Group.cancel` on the very group `Server.start` was already awaiting, and
//! Zig's group can only be awaited *or* cancelled, never both — the second
//! completion trips `assert(!pre_cancel_status.have_awaiter)`.
//!
//! The connection that makes this happen is the ordinary one: a WebSocket
//! that never ends on its own. The test opens one, asks the server to stop,
//! and waits for `Server.start` to come back on its own.

const std = @import("std");
const Server = @import("server.zig").Server;
const Router = @import("router.zig").Router;
const Context = @import("context.zig").Context;
const shutdown = @import("shutdown.zig");
const WebSocket = @import("../websocket/websocket.zig").WebSocket;
const WebSocketManager = @import("../websocket/manager.zig").WebSocketManager;

/// Wait for a while. Zig 0.17 dropped `std.Thread.sleep` — the Io is the
/// only clock left.
fn sleepMs(io: std.Io, ms: u64) void {
    io.sleep(std.Io.Duration.fromMilliseconds(@intCast(ms)), .awake) catch {};
}

/// Holds the WebSocket open until the server interrupts it.
///
/// The client never sends a frame and never closes: the connection is only
/// released by the shutdown, which is the situation that used to panic.
fn holdConnectionOpen(ws: *WebSocket) anyerror!void {
    while (true) {
        _ = ws.receive() catch break;
    }
}

/// The server runs on its own thread — `Server.start` blocks until the
/// server stops.
const ServerRun = struct {
    server: *Server,
    finished: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn run(self: *ServerRun) void {
        self.server.start() catch {
            self.failed.store(true, .monotonic);
        };
        self.finished.store(true, .monotonic);
    }
};

test "the server shuts down cleanly while a WebSocket is still open" {
    const allocator = std.testing.allocator;

    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // The shutdown flag is process-wide. Other test modules leave it set
    // (their servers shut themselves down), and a server that starts with
    // the flag set skips the accept loop entirely — so take it over here
    // and hand it back when the test is over.
    const flag_was_set = shutdown.isShuttingDown();
    shutdown.shutting_down.store(false, .monotonic);
    defer shutdown.shutting_down.store(flag_was_set, .monotonic);

    // A port that is free right now — the server binds it a moment later.
    const probe_addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var probe = try probe_addr.listen(io, .{ .reuse_address = true });
    const port = probe.socket.address.getPort();
    probe.deinit(io);

    var router = Router.init(allocator);
    defer router.deinit();

    var ws_manager = WebSocketManager.init(allocator);
    defer ws_manager.deinit();
    try ws_manager.addRoute("/ws", holdConnectionOpen);

    var server = try Server.init(allocator, &router, .{
        .host = "127.0.0.1",
        .port = port,
        .thread_count = 4,
        // The drain gives up quickly, and the connection has no read
        // timeout of its own: only the shutdown may release it. That is
        // exactly the situation that used to panic.
        .drain_timeout_ms = 300,
        .read_timeout_ms = 0,
        .write_timeout_ms = 0,
    });
    defer server.deinit();
    server.ws_manager = &ws_manager;

    var run = ServerRun{ .server = &server };
    const thread = try std.Thread.spawn(.{}, ServerRun.run, .{&run});
    // The join has to happen before `server.deinit` frees what the server
    // thread still touches.
    //
    // It is deliberately conditional: joining only returns once the
    // server is done, and a server that does not stop is exactly the
    // situation this regression is about. An unconditional join would
    // block the whole test suite — and the CI job — forever instead of
    // reporting the failure.
    var server_done = false;
    defer if (server_done) thread.join();

    // Wait until the server accepts connections.
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
    var conn: ?std.Io.net.Stream = null;
    for (0..100) |_| {
        conn = addr.connect(io, .{ .mode = .stream }) catch {
            sleepMs(io, 20);
            continue;
        };
        break;
    }
    const stream = conn orelse return error.ServerNeverListened;
    // Only on the failure path: closing the client socket early would end
    // the WebSocket handler on its own, the server would drain normally,
    // and the drain timeout would never be reached — the exact situation
    // this regression is about.
    errdefer stream.close(io);

    // The WebSocket handshake. From here on the connection is open and
    // idle — the client sends nothing and never closes.
    var write_buf: [512]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try writer.interface.writeAll(
        "GET /ws HTTP/1.1\r\n" ++
            "Host: 127.0.0.1\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: Upgrade\r\n" ++
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
            "Sec-WebSocket-Version: 13\r\n\r\n",
    );
    try writer.interface.flush();

    // The handshake has to complete before the connection counts as
    // served — otherwise the shutdown would race the upgrade.
    var read_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    var head: [1024]u8 = undefined;
    var head_len: usize = 0;
    while (head_len < head.len) {
        const line = try reader.interface.takeDelimiterInclusive('\n');
        if (head_len + line.len > head.len) return error.ResponseHeadTooLong;
        @memcpy(head[head_len..][0..line.len], line);
        head_len += line.len;
        if (std.mem.endsWith(u8, head[0..head_len], "\r\n\r\n")) break;
    }
    try std.testing.expect(std.mem.startsWith(u8, head[0..head_len], "HTTP/1.1 101"));

    // Wait until the server counts the connection.
    var served = false;
    for (0..100) |_| {
        if (server.active_conns.load(.monotonic) > 0) {
            served = true;
            break;
        }
        sleepMs(io, 20);
    }
    try std.testing.expect(served);

    // Ask the server to stop while the connection is still open.
    shutdown.requestShutdown();

    // The server has to come back on its own. Before the fix it died with
    // "panic: reached unreachable code" inside the drain path.
    var stopped = false;
    for (0..250) |_| {
        if (run.finished.load(.monotonic)) {
            stopped = true;
            break;
        }
        sleepMs(io, 20);
    }
    if (!stopped) {
        // A server that does not stop cannot be joined — the join would
        // block forever. Report it and end the process: a test that hangs
        // takes the whole suite down with it and says nothing about what
        // went wrong.
        std.debug.print(
            "the server did not stop within 5000ms while a WebSocket was open\n",
            .{},
        );
        std.process.exit(70);
    }
    if (run.failed.load(.monotonic)) {
        std.debug.print("the server reported a fatal error during shutdown\n", .{});
        std.process.exit(71);
    }
    server_done = true;

    // Now that the server is done, the client socket can go.
    stream.close(io);
}

fn freeLoopbackPort(io: std.Io) !u16 {
    const probe_addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var probe = try probe_addr.listen(io, .{ .reuse_address = true });
    const port = probe.socket.address.getPort();
    probe.deinit(io);
    return port;
}

fn connectWithRetry(io: std.Io, port: u16) !std.Io.net.Stream {
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
    for (0..100) |_| {
        return addr.connect(io, .{ .mode = .stream }) catch {
            sleepMs(io, 15);
            continue;
        };
    }
    return error.ServerNeverListened;
}

fn writeAllRaw(fd: std.posix.fd_t, data: []const u8) !void {
    var off: usize = 0;
    while (off < data.len) {
        const rc = std.c.write(fd, data[off..].ptr, data.len - off);
        if (rc <= 0) return error.WriteFailed;
        off += @intCast(rc);
    }
}

fn readUntilContains(fd: std.posix.fd_t, buf: []u8, needle: []const u8) ![]const u8 {
    var total: usize = 0;
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    while (total < buf.len) {
        const ready = try std.posix.poll(&fds, 3000);
        if (ready == 0) return error.Timeout;
        const rc = std.c.read(fd, buf[total..].ptr, buf.len - total);
        if (rc <= 0) break;
        total += @intCast(rc);
        if (std.mem.indexOf(u8, buf[0..total], needle) != null) break;
    }
    return buf[0..total];
}

fn stopServerOrFail(io: std.Io, run: *ServerRun, thread: std.Thread, server_done: *bool) void {
    shutdown.requestShutdown();
    var stopped = false;
    for (0..250) |_| {
        if (run.finished.load(.monotonic)) {
            stopped = true;
            break;
        }
        sleepMs(io, 20);
    }
    if (!stopped) {
        std.debug.print("server did not stop within 5000ms\n", .{});
        std.process.exit(72);
    }
    if (run.failed.load(.monotonic)) {
        std.debug.print("server reported a fatal error\n", .{});
        std.process.exit(73);
    }
    server_done.* = true;
    _ = thread;
}

test "threaded mode: Group.concurrent returns 503 at limit without hijacking acceptLoop" {
    const allocator = std.testing.allocator;

    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const flag_was_set = shutdown.isShuttingDown();
    shutdown.shutting_down.store(false, .monotonic);
    defer shutdown.shutting_down.store(flag_was_set, .monotonic);

    const port = try freeLoopbackPort(io);

    var router = Router.init(allocator);
    defer router.deinit();
    try router.addWithMethod("/ping", .GET, struct {
        fn h(ctx: *Context) !void {
            try ctx.renderText("pong");
        }
    }.h);

    var server = try Server.init(allocator, &router, .{
        .host = "127.0.0.1",
        .port = port,
        .io_mode = .threaded,
        .thread_count = 4,
        .max_connections = 4,
        .force_connection_close = false,
        .drain_timeout_ms = 200,
        .read_timeout_ms = 5_000,
        .idle_timeout_ms = 10_000,
    });
    defer server.deinit();

    var run = ServerRun{ .server = &server };
    const thread = try std.Thread.spawn(.{}, ServerRun.run, .{&run});
    var server_done = false;
    defer if (server_done) thread.join();

    // Hold 4 keep-alive connections open simultaneously (filling max_connections=4).
    var held: [4]std.Io.net.Stream = undefined;
    var opened: usize = 0;
    defer for (held[0..opened]) |s| s.close(io);

    for (0..4) |i| {
        held[i] = try connectWithRetry(io, port);
        opened += 1;
        try writeAllRaw(held[i].socket.handle, "GET /ping HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: keep-alive\r\n\r\n");
        var resp_buf: [512]u8 = undefined;
        const resp = try readUntilContains(held[i].socket.handle, &resp_buf, "pong");
        try std.testing.expect(std.mem.indexOf(u8, resp, "200 OK") != null);
    }

    // 5th connection must receive immediate 503 (acceptLoop was NOT hijacked).
    const overflow = try connectWithRetry(io, port);
    defer overflow.close(io);
    try writeAllRaw(overflow.socket.handle, "GET /ping HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
    var buf503: [512]u8 = undefined;
    const resp503 = try readUntilContains(overflow.socket.handle, &buf503, "503 Service Unavailable");
    try std.testing.expect(std.mem.indexOf(u8, resp503, "503 Service Unavailable") != null);

    // Release held connections and stop cleanly.
    for (held[0..opened]) |s| s.close(io);
    opened = 0;
    stopServerOrFail(io, &run, thread, &server_done);
}

test "reactor inline mode: keep-alive, pipelining, POST body, 413, Connection close" {
    const reactor_mod = @import("reactor.zig");
    if (!reactor_mod.supported) return error.SkipZigTest;

    const allocator = std.testing.allocator;

    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const flag_was_set = shutdown.isShuttingDown();
    shutdown.shutting_down.store(false, .monotonic);
    defer shutdown.shutting_down.store(flag_was_set, .monotonic);

    const port = try freeLoopbackPort(io);

    var router = Router.init(allocator);
    defer router.deinit();
    try router.addWithMethod("/ping", .GET, struct {
        fn h(ctx: *Context) !void {
            try ctx.renderText("pong");
        }
    }.h);
    try router.addWithMethod("/echo", .POST, struct {
        fn h(ctx: *Context) !void {
            const body = try ctx.getBodyText();
            defer ctx.allocator.free(body);
            try ctx.renderText(body);
        }
    }.h);

    var server = try Server.init(allocator, &router, .{
        .host = "127.0.0.1",
        .port = port,
        .io_mode = .reactor,
        .reactor_shards = 2,
        .reactor_worker_threads = 0,
        .force_connection_close = false,
        .max_body_size = 64,
        .drain_timeout_ms = 300,
    });
    defer server.deinit();

    var run = ServerRun{ .server = &server };
    const thread = try std.Thread.spawn(.{}, ServerRun.run, .{&run});
    var server_done = false;
    defer if (server_done) thread.join();

    // 1) Sequential keep-alive + pipelining + POST on one TCP connection.
    {
        const s = try connectWithRetry(io, port);
        defer s.close(io);

        // Pipelined 2 GETs in a single write.
        try writeAllRaw(
            s.socket.handle,
            "GET /ping HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n" ++
                "GET /ping HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
        );
        var buf: [2048]u8 = undefined;
        var total: usize = 0;
        var count_pong: usize = 0;
        var fds = [_]std.posix.pollfd{.{ .fd = s.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        while (count_pong < 2 and total < buf.len) {
            const ready = try std.posix.poll(&fds, 3000);
            if (ready == 0) return error.Timeout;
            const rc = std.c.read(s.socket.handle, buf[total..].ptr, buf.len - total);
            if (rc <= 0) break;
            total += @intCast(rc);
            count_pong = std.mem.count(u8, buf[0..total], "pong");
        }
        try std.testing.expectEqual(@as(usize, 2), count_pong);

        // POST body on the same keep-alive socket.
        try writeAllRaw(
            s.socket.handle,
            "POST /echo HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 11\r\nConnection: close\r\n\r\nhello-world",
        );
        var post_buf: [1024]u8 = undefined;
        const post_resp = try readUntilContains(s.socket.handle, &post_buf, "hello-world");
        try std.testing.expect(std.mem.indexOf(u8, post_resp, "200 OK") != null);
    }

    // 2) Oversized body (> max_body_size=64) returns 413.
    {
        const s = try connectWithRetry(io, port);
        defer s.close(io);
        try writeAllRaw(
            s.socket.handle,
            "POST /echo HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 128\r\n\r\n",
        );
        var buf413: [512]u8 = undefined;
        const resp413 = try readUntilContains(s.socket.handle, &buf413, "413");
        try std.testing.expect(std.mem.indexOf(u8, resp413, "413 Payload Too Large") != null);
    }

    stopServerOrFail(io, &run, thread, &server_done);
}

test "reactor worker pool mode: concurrent keep-alive requests offload cleanly" {
    const reactor_mod = @import("reactor.zig");
    if (!reactor_mod.supported) return error.SkipZigTest;

    const allocator = std.testing.allocator;

    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const flag_was_set = shutdown.isShuttingDown();
    shutdown.shutting_down.store(false, .monotonic);
    defer shutdown.shutting_down.store(flag_was_set, .monotonic);

    const port = try freeLoopbackPort(io);

    var router = Router.init(allocator);
    defer router.deinit();
    try router.addWithMethod("/api/ping", .GET, struct {
        fn h(ctx: *Context) !void {
            try ctx.renderJson(.{ .ok = true });
        }
    }.h);

    var server = try Server.init(allocator, &router, .{
        .host = "127.0.0.1",
        .port = port,
        .io_mode = .reactor,
        .reactor_shards = 2,
        .reactor_worker_threads = 2,
        .reactor_worker_queue_cap = 64,
        .force_connection_close = false,
        .drain_timeout_ms = 300,
    });
    defer server.deinit();

    var run = ServerRun{ .server = &server };
    const thread = try std.Thread.spawn(.{}, ServerRun.run, .{&run});
    var server_done = false;
    defer if (server_done) thread.join();

    const num_conns = 12;
    var streams: [num_conns]std.Io.net.Stream = undefined;
    var opened: usize = 0;
    defer for (streams[0..opened]) |s| s.close(io);

    for (0..num_conns) |i| {
        streams[i] = try connectWithRetry(io, port);
        opened += 1;
    }

    for (0..3) |_| {
        for (streams[0..opened]) |s| {
            try writeAllRaw(s.socket.handle, "GET /api/ping HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: keep-alive\r\n\r\n");
        }
        for (streams[0..opened]) |s| {
            var rbuf: [512]u8 = undefined;
            const resp = try readUntilContains(s.socket.handle, &rbuf, "\"ok\":true");
            try std.testing.expect(std.mem.indexOf(u8, resp, "200 OK") != null);
        }
    }

    for (streams[0..opened]) |s| s.close(io);
    opened = 0;
    stopServerOrFail(io, &run, thread, &server_done);
}

test "reactor mode: WebSocket upgrade hands off and shuts down cleanly" {
    const reactor_mod = @import("reactor.zig");
    if (!reactor_mod.supported) return error.SkipZigTest;

    const allocator = std.testing.allocator;

    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const flag_was_set = shutdown.isShuttingDown();
    shutdown.shutting_down.store(false, .monotonic);
    defer shutdown.shutting_down.store(flag_was_set, .monotonic);

    const port = try freeLoopbackPort(io);

    var router = Router.init(allocator);
    defer router.deinit();

    var ws_manager = WebSocketManager.init(allocator);
    defer ws_manager.deinit();
    try ws_manager.addRoute("/ws", holdConnectionOpen);

    var server = try Server.init(allocator, &router, .{
        .host = "127.0.0.1",
        .port = port,
        .io_mode = .reactor,
        .reactor_shards = 2,
        .reactor_worker_threads = 0,
        .force_connection_close = false,
        .drain_timeout_ms = 250,
        .read_timeout_ms = 0,
        .write_timeout_ms = 0,
    });
    defer server.deinit();
    server.ws_manager = &ws_manager;

    var run = ServerRun{ .server = &server };
    const thread = try std.Thread.spawn(.{}, ServerRun.run, .{&run});
    var server_done = false;
    defer if (server_done) thread.join();

    const stream = try connectWithRetry(io, port);
    errdefer stream.close(io);

    try writeAllRaw(
        stream.socket.handle,
        "GET /ws HTTP/1.1\r\n" ++
            "Host: 127.0.0.1\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: Upgrade\r\n" ++
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
            "Sec-WebSocket-Version: 13\r\n\r\n",
    );

    var head_buf: [1024]u8 = undefined;
    const head = try readUntilContains(stream.socket.handle, &head_buf, "\r\n\r\n");
    try std.testing.expect(std.mem.startsWith(u8, head, "HTTP/1.1 101"));
    try std.testing.expect(server.reactor_handoffs_total.load(.monotonic) >= 1);

    stopServerOrFail(io, &run, thread, &server_done);
    stream.close(io);
}

test "reactor security: deep pipelining (40 reqs), incremental body, fake CL timeout, CL+TE smuggling 400" {
    const reactor_mod = @import("reactor.zig");
    if (!reactor_mod.supported) return error.SkipZigTest;

    const allocator = std.testing.allocator;

    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const flag_was_set = shutdown.isShuttingDown();
    shutdown.shutting_down.store(false, .monotonic);
    defer shutdown.shutting_down.store(flag_was_set, .monotonic);

    const port = try freeLoopbackPort(io);

    var router = Router.init(allocator);
    defer router.deinit();
    try router.addWithMethod("/p", .GET, struct {
        fn h(ctx: *Context) !void {
            try ctx.renderText("OK!");
        }
    }.h);
    try router.addWithMethod("/echo", .POST, struct {
        fn h(ctx: *Context) !void {
            const body = try ctx.getBodyText();
            defer ctx.allocator.free(body);
            try ctx.renderText(body);
        }
    }.h);

    var server = try Server.init(allocator, &router, .{
        .host = "127.0.0.1",
        .port = port,
        .io_mode = .reactor,
        .reactor_shards = 2,
        .reactor_worker_threads = 0,
        .force_connection_close = false,
        .max_requests_per_conn = 100,
        .read_timeout_ms = 200,
        .drain_timeout_ms = 300,
    });
    defer server.deinit();

    var run = ServerRun{ .server = &server };
    const thread = try std.Thread.spawn(.{}, ServerRun.run, .{&run});
    var server_done = false;
    defer if (server_done) thread.join();

    // 1) Deep pipelining: 40 requests in a single write (> max_pipelined_per_tick=16).
    //    Verifies iterative deferred continuation with zero recursion overflow.
    {
        const s = try connectWithRetry(io, port);
        defer s.close(io);
        const one_req = "GET /p HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
        var batch: [one_req.len * 40]u8 = undefined;
        for (0..40) |i| {
            @memcpy(batch[i * one_req.len ..][0..one_req.len], one_req);
        }
        try writeAllRaw(s.socket.handle, &batch);

        var resp_buf = std.ArrayList(u8).empty;
        defer resp_buf.deinit(allocator);
        var chunk: [4096]u8 = undefined;
        var fds = [_]std.posix.pollfd{.{ .fd = s.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        var ok_count: usize = 0;
        while (ok_count < 40) {
            const ready = try std.posix.poll(&fds, 3000);
            if (ready == 0) return error.Timeout;
            const rc = std.c.read(s.socket.handle, &chunk, chunk.len);
            if (rc <= 0) break;
            try resp_buf.appendSlice(allocator, chunk[0..@intCast(rc)]);
            ok_count = std.mem.count(u8, resp_buf.items, "OK!");
        }
        try std.testing.expectEqual(@as(usize, 40), ok_count);
    }

    // 2) Chunked-over-time 20 KiB POST body (larger than read_buf, incremental growth).
    {
        const s = try connectWithRetry(io, port);
        defer s.close(io);
        const body_len: usize = 20 * 1024;
        var payload = try allocator.alloc(u8, body_len);
        defer allocator.free(payload);
        @memset(payload, 'A');
        payload[body_len - 1] = 'Z';

        var hdr_buf: [160]u8 = undefined;
        const hdr = try std.fmt.bufPrint(
            &hdr_buf,
            "POST /echo HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
            .{body_len},
        );
        try writeAllRaw(s.socket.handle, hdr);
        // Send in 4 separate slices to exercise `.reading_body` incremental append.
        for (0..4) |i| {
            try writeAllRaw(s.socket.handle, payload[i * 5120 ..][0..5120]);
            sleepMs(io, 5);
        }

        var resp_buf = std.ArrayList(u8).empty;
        defer resp_buf.deinit(allocator);
        var chunk: [4096]u8 = undefined;
        var fds = [_]std.posix.pollfd{.{ .fd = s.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        while (true) {
            const ready = try std.posix.poll(&fds, 3000);
            if (ready == 0) return error.Timeout;
            const rc = std.c.read(s.socket.handle, &chunk, chunk.len);
            if (rc <= 0) break;
            try resp_buf.appendSlice(allocator, chunk[0..@intCast(rc)]);
        }
        try std.testing.expect(std.mem.indexOf(u8, resp_buf.items, "200 OK") != null);
        try std.testing.expect(std.mem.endsWith(u8, resp_buf.items, "AAAZ"));
    }

    // 3) Fake 1 MiB Content-Length with zero body bytes → 408 Request Timeout (no pre-alloc).
    {
        const s = try connectWithRetry(io, port);
        defer s.close(io);
        try writeAllRaw(
            s.socket.handle,
            "POST /echo HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 1048576\r\n\r\n",
        );
        var buf408: [512]u8 = undefined;
        const resp408 = try readUntilContains(s.socket.handle, &buf408, "408");
        try std.testing.expect(std.mem.indexOf(u8, resp408, "408 Request Timeout") != null);
    }

    // 4) CL + TE request smuggling → 400 Bad Request.
    {
        const s = try connectWithRetry(io, port);
        defer s.close(io);
        try writeAllRaw(
            s.socket.handle,
            "POST /echo HTTP/1.1\r\nHost: 127.0.0.1\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n",
        );
        var buf400: [512]u8 = undefined;
        const resp400 = try readUntilContains(s.socket.handle, &buf400, "400");
        try std.testing.expect(std.mem.indexOf(u8, resp400, "400 Bad Request") != null);
    }

    // 5) Whitespace before colon (`Content-Length : 5`) → 400 Bad Request.
    {
        const s = try connectWithRetry(io, port);
        defer s.close(io);
        try writeAllRaw(
            s.socket.handle,
            "POST /echo HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length : 5\r\n\r\nhello",
        );
        var buf400: [512]u8 = undefined;
        const resp400 = try readUntilContains(s.socket.handle, &buf400, "400");
        try std.testing.expect(std.mem.indexOf(u8, resp400, "400 Bad Request") != null);
    }

    stopServerOrFail(io, &run, thread, &server_done);
}

test "Reactor: worker queue saturation returns 503 cleanly" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const flag_was_set = shutdown.shutting_down.load(.monotonic);
    shutdown.shutting_down.store(false, .monotonic);
    defer shutdown.shutting_down.store(flag_was_set, .monotonic);

    const SlowHandler = struct {
        fn slow(ctx: *Context) anyerror!void {
            sleepMs(std.testing.io, 120);
            try ctx.renderText("slow-ok");
        }
    };

    var router = Router.init(allocator);
    defer router.deinit();
    try router.addWithMethod("/slow", .GET, SlowHandler.slow);

    const port = try freeLoopbackPort(io);
    var srv = try Server.init(allocator, &router, .{
        .host = "127.0.0.1",
        .port = port,
        .io_mode = .reactor,
        .reactor_shards = 1,
        .reactor_worker_threads = 1,
        .reactor_worker_queue_cap = 1,
        .drain_timeout_ms = 500,
    });
    defer srv.deinit();

    var run = ServerRun{ .server = &srv };
    const thread = try std.Thread.spawn(.{}, ServerRun.run, .{&run});
    var server_done = false;
    defer if (server_done) thread.join();

    // Fire 6 concurrent requests against 1 worker + queue cap 1 so at least one
    // request hits queue saturation and gets a clean 503 Service Unavailable.
    const Probe = struct {
        got_503: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        got_200: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    };
    var probe = Probe{};
    var clients: [6]std.Thread = undefined;
    for (&clients) |*t| {
        t.* = try std.Thread.spawn(.{}, struct {
            fn work(p: u16, pr: *Probe) void {
                const s = connectWithRetry(std.testing.io, p) catch return;
                defer s.close(std.testing.io);
                writeAllRaw(
                    s.socket.handle,
                    "GET /slow HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
                ) catch return;
                var buf: [512]u8 = undefined;
                const resp = readUntilContains(s.socket.handle, &buf, "\r\n\r\n") catch return;
                if (std.mem.indexOf(u8, resp, "503 Service Unavailable") != null) {
                    _ = pr.got_503.fetchAdd(1, .monotonic);
                } else if (std.mem.indexOf(u8, resp, "200 OK") != null) {
                    _ = pr.got_200.fetchAdd(1, .monotonic);
                }
            }
        }.work, .{ port, &probe });
    }
    for (clients) |t| t.join();

    try std.testing.expect(probe.got_200.load(.monotonic) >= 1);
    try std.testing.expect(probe.got_503.load(.monotonic) >= 1);

    stopServerOrFail(io, &run, thread, &server_done);
}
