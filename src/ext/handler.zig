const std = @import("std");
const zfinal = @import("../main.zig");
const IpExt = @import("ext_util.zig").IpExt;

/// CORS Handler - 跨域资源共享
pub const CorsHandler = struct {
    allowed_origins: []const []const u8,
    allowed_methods: []const u8 = "GET,POST,PUT,DELETE,OPTIONS",
    allowed_headers: []const u8 = "Content-Type,Authorization",
    max_age: i64 = 86400, // 24 hours

    pub fn handle(self: *const CorsHandler, ctx: *zfinal.Context) !void {
        const origin = ctx.getHeader("Origin");

        if (origin) |o| {
            // 检查是否允许该来源
            var allowed = false;
            for (self.allowed_origins) |allowed_origin| {
                if (std.mem.eql(u8, allowed_origin, "*") or std.mem.eql(u8, allowed_origin, o)) {
                    allowed = true;
                    break;
                }
            }

            if (allowed and std.mem.indexOfAny(u8, o, &.{ '\r', '\n', 0 }) == null) {
                try ctx.setHeader("Access-Control-Allow-Origin", o);
                try ctx.setHeader("Access-Control-Allow-Methods", self.allowed_methods);
                try ctx.setHeader("Access-Control-Allow-Headers", self.allowed_headers);

                var max_age_buf: [32]u8 = undefined;
                const max_age_str = try std.fmt.bufPrint(&max_age_buf, "{d}", .{self.max_age});
                try ctx.setHeader("Access-Control-Max-Age", max_age_str);
            }
        }

        // OPTIONS 请求直接返回
        if (std.mem.eql(u8, @tagName(ctx.req.head.method), "OPTIONS")) {
            ctx.res_status = .no_content;
            return;
        }
    }
};

/// 静态资源 Handler
pub const StaticHandler = struct {
    root_path: []const u8,
    cache_seconds: i64 = 3600,

    fn isWithinRoot(resolved: []const u8, root_resolved: []const u8) bool {
        if (!std.mem.startsWith(u8, resolved, root_resolved)) return false;
        if (resolved.len == root_resolved.len) return true;
        if (root_resolved.len > 0 and root_resolved[root_resolved.len - 1] == '/') return true;
        return resolved[root_resolved.len] == '/';
    }

    pub fn handle(self: *const StaticHandler, ctx: *zfinal.Context) !void {
        const raw_target = ctx.req.head.target;
        const path = if (std.mem.indexOfScalar(u8, raw_target, '?')) |q| raw_target[0..q] else raw_target;

        // 安全路径校验：拒绝路径遍历、NUL 字节与反斜杠
        if (std.mem.indexOf(u8, path, "..") != null or
            std.mem.indexOfAny(u8, path, &.{ 0, '\\' }) != null)
        {
            ctx.res_status = .forbidden;
            try ctx.renderText("403 Forbidden");
            return;
        }

        // 使用独立缓冲区，避免 realpath(in, out) 同缓冲区重叠破坏路径
        var raw_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const sep = if (path.len > 0 and path[0] == '/') "" else "/";
        const raw_path = std.fmt.bufPrint(&raw_path_buf, "{s}{s}{s}", .{ self.root_path, sep, path }) catch {
            ctx.res_status = .forbidden;
            try ctx.renderText("403 Forbidden");
            return;
        };

        var root_resolved_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root_resolved = std.posix.realpath(self.root_path, &root_resolved_buf) catch {
            ctx.res_status = .not_found;
            try ctx.renderText("404 Not Found");
            return;
        };

        // 双重校验：确保解析后的规范路径严格位于 root_resolved 目录边界内（防兄弟目录前缀绕过）
        var resolved_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const resolved = std.posix.realpath(raw_path, &resolved_buf) catch |err| {
            if (err == error.FileNotFound or err == error.NotDir) {
                ctx.res_status = .not_found;
                try ctx.renderText("404 Not Found");
                return;
            }
            return err;
        };
        if (!isWithinRoot(resolved, root_resolved)) {
            ctx.res_status = .forbidden;
            try ctx.renderText("403 Forbidden");
            return;
        }

        // 读取已校验的规范路径（限制 10MB）— via std.Io so it routes through the server Io
        const content = std.Io.Dir.cwd().readFileAlloc(
            @import("../io_instance.zig").io,
            resolved,
            ctx.allocator,
            .limited(10 * 1024 * 1024),
        ) catch |err| {
            if (err == error.FileNotFound or err == error.IsDir) {
                ctx.res_status = .not_found;
                try ctx.renderText("404 Not Found");
                return;
            }
            if (err == error.AccessDenied) {
                ctx.res_status = .forbidden;
                try ctx.renderText("403 Forbidden");
                return;
            }
            return err;
        };
        defer ctx.allocator.free(content);

        // 设置缓存头
        if (self.cache_seconds > 0) {
            var cache_buf: [64]u8 = undefined;
            const cache_control = try std.fmt.bufPrint(&cache_buf, "max-age={d}", .{self.cache_seconds});
            try ctx.setHeader("Cache-Control", cache_control);
        }

        // 设置 Content-Type
        if (zfinal.PathKit.getExt(resolved)) |ext| {
            const mime_type = zfinal.HttpKit.getMimeType(ext);
            try ctx.setHeader("Content-Type", mime_type);
        }

        try ctx.renderText(content);
    }
};

/// 请求限流 Handler
pub const RateLimitHandler = struct {
    requests: std.StringHashMap(RequestInfo),
    allocator: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    max_requests: usize = 100,
    window_seconds: i64 = 60,
    /// Set to true when behind a trusted reverse proxy (nginx, haproxy).
    /// Default false: clients cannot spoof rate-limit keys via X-Forwarded-For.
    trust_proxy_headers: bool = false,
    /// Optional allow-list of peer addresses that may supply proxy headers.
    /// Empty + trust_proxy_headers=true means trust any peer (private networks only).
    trusted_proxies: []const []const u8 = &.{},
    /// Controls how often stale entries are cleaned up (every N handle() calls).
    cleanup_counter: usize = 0,
    cleanup_interval: usize = 1000,
    /// When true, over-limit requests get a 429 response written directly
    /// (instead of `error.TooManyRequests`). Default false keeps the error
    /// semantics so callers control the response contract.
    render_429: bool = false,

    const RequestInfo = struct {
        count: usize,
        window_start: i64,
    };

    pub fn init(allocator: std.mem.Allocator) RateLimitHandler {
        return RateLimitHandler{
            .requests = std.StringHashMap(RequestInfo).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *RateLimitHandler) void {
        var it = self.requests.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.requests.deinit();
    }

    pub fn handle(self: *RateLimitHandler, ctx: *zfinal.Context) !void {
        var key_buf: [64]u8 = undefined;
        const client_key = try IpExt.resolveClientIp(ctx, &key_buf, .{
            .trust_proxy_headers = self.trust_proxy_headers,
            .trusted_proxies = self.trusted_proxies,
        });

        const io = @import("../io_instance.zig").io;
        var should_render_429 = false;
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);

            var ts: std.c.timespec = undefined;
            _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
            const now: i64 = @intCast(ts.sec);

            // Periodic cleanup of stale entries
            self.cleanup_counter += 1;
            if (self.cleanup_counter >= self.cleanup_interval) {
                self.cleanup_counter = 0;
                self.cleanupStale(now);
            }

            if (self.requests.getPtr(client_key)) |info| {
                if (now - info.window_start < self.window_seconds) {
                    if (info.count >= self.max_requests) {
                        if (self.render_429) {
                            should_render_429 = true;
                        } else {
                            return error.TooManyRequests;
                        }
                    } else {
                        info.count += 1;
                    }
                } else {
                    info.count = 1;
                    info.window_start = now;
                }
            } else {
                const key_copy = try self.allocator.dupe(u8, client_key);
                errdefer self.allocator.free(key_copy);
                try self.requests.put(key_copy, RequestInfo{
                    .count = 1,
                    .window_start = now,
                });
            }
        }
        if (should_render_429) {
            // Opt-in: write a 429 body outside the mutex so slow clients never
            // stall other requests behind the rate-limiter lock.
            ctx.res_status = .too_many_requests;
            try ctx.renderText("429 Too Many Requests");
        }
    }

    fn cleanupStale(self: *RateLimitHandler, now: i64) void {
        const cutoff = now - self.window_seconds * 2;
        var to_remove = std.ArrayList([]const u8).empty;
        defer to_remove.deinit(self.allocator);

        var it = self.requests.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.window_start < cutoff) {
                to_remove.append(self.allocator, entry.key_ptr.*) catch {};
            }
        }

        for (to_remove.items) |key| {
            if (self.requests.fetchRemove(key)) |kv| {
                self.allocator.free(kv.key);
            }
        }
    }
};

test "RateLimitHandler enforces window (peer key from remote_addr)" {
    const a = std.testing.allocator;
    var rl = RateLimitHandler.init(a);
    rl.max_requests = 2;
    rl.window_seconds = 60;
    defer rl.deinit();

    var ctx: zfinal.Context = .{
        .req = undefined,
        .allocator = a,
        .attributes = .init(a),
        .response_cookies = .empty,
        .response_headers = .init(a),
        .compress_enabled = false,
    };
    defer {
        ctx.attributes.deinit();
        ctx.response_headers.deinit();
    }
    ctx.remote_addr = std.Io.net.IpAddress{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 1 } };

    try rl.handle(&ctx);
    try rl.handle(&ctx);
    try std.testing.expectError(error.TooManyRequests, rl.handle(&ctx));
}

test "StaticHandler.isWithinRoot blocks sibling directory prefix bypass" {
    try std.testing.expect(StaticHandler.isWithinRoot("/srv/public/app.js", "/srv/public"));
    try std.testing.expect(StaticHandler.isWithinRoot("/srv/public", "/srv/public"));
    try std.testing.expect(StaticHandler.isWithinRoot("/srv/public/a/b.css", "/srv/public/"));
    // Sibling prefix "/srv/public_secret" MUST be rejected!
    try std.testing.expect(!StaticHandler.isWithinRoot("/srv/public_secret/key.pem", "/srv/public"));
    try std.testing.expect(!StaticHandler.isWithinRoot("/etc/passwd", "/srv/public"));
}
