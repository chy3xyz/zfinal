const std = @import("std");
const params = @import("params.zig");
const Page = @import("../db/pagination.zig").Page;
const JsonKit = @import("../kit/json_kit.zig").JsonKit;
const getLog = @import("logger.zig").getLogger;

/// Monotonic nanosecond timestamp. Zig 0.17 removed
/// `std.time.Instant.now()` / `nanoTimestamp()` in favor of
/// `std.Io.Timestamp.now(io, .awake)`, but our context doesn't hold an
/// Io instance. `std.c.clock_gettime(.MONOTONIC, ...)` is portable and
/// matches the platform-correct timespec layout (macOS vs Linux differ).
fn monoNowNs() i128 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i128, ts.sec) * std.time.ns_per_s + @as(i128, ts.nsec);
}

/// HTTP request/response context. Wraps the raw std.http.Server.Request
/// with convenience methods for query params, path params, cookies,
/// headers, attributes, file uploads, and response rendering.
///
/// Created per-request by Server. Call `deinit()` after use.
///
/// ## 生命周期阶段契约（B1）
///
/// Zig's `std.http.Server` invalidates its header buffer once the request
/// body is read — after that, `req.iterateHeaders()` **panics**. The phases
/// below define which `Context` APIs are legal where:
///
/// ```text
/// ┌─ P0 accept      Server accepts the TCP connection (peer addr snapshot).
/// ├─ P1 head        receiveHead() — `getHeader()` zero-copies via
/// │                 `iterateHeaders` while still in `.received_head` (no
/// │                 per-header `dupe` until body). After P2, `getHeader`
/// │                 uses the dup'd `header_map` snapshot.
/// ├─ P2 body        `getBodyText` / `bindJson` / `parseJson` / `getFiles`
/// │                 call `cacheHeaders()` then consume the body exactly ONCE.
/// │                 In Debug builds a second body read trips
/// │                 `@panic("Context body already consumed…")`.
/// ├─ P3 render      `renderJson` / `renderText` / `respond`… — response
/// │                 starts at most once (`response_started` guards doubles).
/// └─ P4 teardown    `deinit()` frees everything the Context owns. Handler
///                   must free what IT allocated via `ctx.allocator`.
/// ```
///
/// Rules of thumb: **headers any time** (cache-backed), **body once**,
/// **response once**, **no body read after render started**. Interceptors run
/// in P1/P2 too — a body-reading interceptor consumes the budget for the
/// handler (read it once and pass the bytes along via `attributes`/ext).
///
/// All per-request allocations go through `allocator` (parent allocator —
/// Arena was removed for Zig 0.17 threaded-IO safety). Handlers MUST free
/// what they allocate. Call `deinit()` after the response is sent.
pub const Context = struct {
    req: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    arena: ?std.heap.ArenaAllocator = null,
    res_status: std.http.Status = .ok,
    /// Enable response compression (gzip/deflate) when client supports it.
    /// Automatically set based on Accept-Encoding header in render* methods.
    compress_enabled: bool = true,
    /// Skip gzip when body is smaller than this (see `ServerConfig.compress_min_bytes`).
    compress_min_bytes: usize = 4096,
    /// Remote address of the client (set by Server/AsyncServer at accept time).
    remote_addr: ?std.Io.net.IpAddress = null,
    /// Maximum request body size in bytes (default 10MB).
    max_body_size: usize = 10 * 1024 * 1024,
    /// Max unread body to discard before respond (see `ServerConfig.max_drain_body_bytes`).
    max_drain_body_bytes: usize = 256 * 1024,
    deadline_ns: ?i128 = null,
    query_params: ?std.StringHashMap([]const u8) = null,
    path_params: ?std.StringHashMap([]const u8) = null,
    /// Cached request headers (dup'd). Populated lazily by `cacheHeaders`
    /// immediately before body consumption — reading the body invalidates the
    /// server's header buffer, so after P2 `getHeader` must use this cache.
    header_map: ?std.StringHashMap([]const u8) = null,
    attributes: std.StringHashMap([]const u8),
    session_id: ?[]const u8 = null,
    cookies: ?std.StringHashMap([]const u8) = null,
    response_cookies: std.ArrayList(Cookie),
    response_headers: std.StringHashMap([]const u8),
    /// App State from `ZFinal.setState` (type-erased; use `state(T)`).
    app_state: @import("state.zig").Handle = .{},
    /// Request-scoped typed Extensions (use `ext` / `setExt`).
    extensions: @import("extension.zig").Bag = .{},
    /// Optional detail for `HttpError` JSON envelope (not owned).
    err_detail: ?[]const u8 = null,
    /// True after a successful `respond` / streaming start (prevents double-render).
    response_started: bool = false,
    /// True once the request body was read (P2 entered). Guarded in Debug to
    /// catch double consumption — see the phase contract above.
    body_consumed: bool = false,
    /// Client disconnected / write failed during streaming — stop writing.
    client_gone: bool = false,
    /// When set, `renderJson`/`renderText`/`renderHtml` write here instead of `req.respond` (in-process tests).
    capture: ?*CapturedResponse = null,
    /// Optional request headers for `oneshot.capture` / tests (case-insensitive lookup).
    mock_headers: ?std.StringHashMap([]const u8) = null,
    /// Optional body for capture-mode extractors (`getBodyText` / `parseJsonBody`).
    mock_body: ?[]const u8 = null,
    /// Total response payload bytes written (compressed size when gzip applied).
    /// Filled by `render*` before `req.respond`; powers the access-log `bytes` field.
    response_bytes: usize = 0,
    /// Heap-backed streaming buffer owned by `Context` for `renderSSE` so the
    /// returned `std.http.BodyWriter` never dangles into a popped stack frame.
    sse_buf: ?[]u8 = null,

    pub const CapturedResponse = struct {
        status: std.http.Status = .ok,
        body: std.ArrayList(u8) = .empty,
        allocator: std.mem.Allocator,

        pub fn deinit(self: *CapturedResponse) void {
            self.body.deinit(self.allocator);
            self.* = undefined;
        }
    };

    pub const Cookie = struct {
        name: []const u8,
        value: []const u8,
        max_age: ?i32 = null,
        path: []const u8 = "/",
        http_only: bool = true,
        same_site: bool = true,
        secure: bool = false,
    };

    /// Create per-request Context. Uses parent allocator directly (no Arena)
    /// to avoid Arena+container reallocation segfaults in Zig 0.17 threaded IO.
    /// Handlers MUST individually free all allocated memory via ctx.allocator.
    ///
    /// HashMaps start empty (no `ensureTotalCapacity`) so GET/health paths that
    /// never `setHeader`/`setAttr` pay only the struct footprint — Lighting-style
    /// avoid fixed per-request allocation tax.
    pub fn init(req: *std.http.Server.Request, parent_allocator: std.mem.Allocator) Context {
        return Context{
            .req = req,
            .allocator = parent_allocator,
            .arena = null,
            .attributes = .init(parent_allocator),
            .response_cookies = .empty,
            .response_headers = .init(parent_allocator),
        };
    }

    pub fn deinit(self: *Context) void {
        self.extensions.deinit(self.allocator);

        // Owned key+value: free strings before deinit map
        var hdr_it = self.response_headers.iterator();
        while (hdr_it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.*);
        }
        self.response_headers.deinit();

        var attr_it = self.attributes.iterator();
        while (attr_it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.*);
        }
        self.attributes.deinit();

        if (self.query_params) |*qp| {
            var it = qp.iterator();
            while (it.next()) |e| {
                self.allocator.free(e.key_ptr.*);
                self.allocator.free(e.value_ptr.*);
            }
            qp.deinit();
        }

        // Borrowed values (path params from URL, cookies from request headers)
        if (self.path_params) |*pp| pp.deinit();
        if (self.cookies) |*ck| ck.deinit();
        // mock_headers: keys/values borrowed (setMockHeader does not copy)
        if (self.mock_headers) |*mh| mh.deinit();

        // response_cookies: name/value/path owned (dup'd in setCookieFull)
        for (self.response_cookies.items) |ck| {
            self.allocator.free(ck.name);
            self.allocator.free(ck.value);
            self.allocator.free(ck.path);
        }
        self.response_cookies.deinit(self.allocator);

        // Request-scoped arena for bindJson-owned DTO strings.
        if (self.arena) |*a| a.deinit();

        // Cached request headers (dup'd in cacheHeaders).
        if (self.header_map) |*hm| {
            var it = hm.iterator();
            while (it.next()) |e| {
                self.allocator.free(e.key_ptr.*);
                self.allocator.free(e.value_ptr.*);
            }
            hm.deinit();
        }

        if (self.sse_buf) |sb| self.allocator.free(sb);
    }

    /// Snapshot request headers into `header_map` (dup'd). Called by the
    /// server right after `receiveHead`, while the reader is still in
    /// `.received_head` state. After the body is read, `iterateHeaders` asserts
    /// on that state, so `getHeader` must use the cache instead.
    pub fn cacheHeaders(self: *Context) void {
        // Capture / mock paths use undefined or synthetic requests — never iterate.
        if (self.capture != null or self.mock_headers != null or self.mock_body != null) return;
        if (self.header_map != null) return;
        var map = std.StringHashMap([]const u8).init(self.allocator);
        var it = self.req.iterateHeaders();
        while (it.next()) |header| {
            const value = self.allocator.dupe(u8, header.value) catch break;
            if (map.getEntry(header.name)) |entry| {
                self.allocator.free(entry.value_ptr.*);
                entry.value_ptr.* = value;
                continue;
            }
            const name = self.allocator.dupe(u8, header.name) catch {
                self.allocator.free(value);
                break;
            };
            map.put(name, value) catch {
                self.allocator.free(name);
                self.allocator.free(value);
                break;
            };
        }
        self.header_map = map;
    }

    pub fn getHeader(self: *Context, name: []const u8) ?[]const u8 {
        if (self.header_map) |*hm| {
            // cacheHeaders stores header names verbatim (HTTP/2 and many
            // proxies send lowercase); HTTP field names are case-insensitive
            // per RFC 9110, so match ignoring case.
            var it = hm.iterator();
            while (it.next()) |e| {
                if (std.ascii.eqlIgnoreCase(e.key_ptr.*, name)) return e.value_ptr.*;
            }
            return null;
        }
        if (self.mock_headers) |*mh| {
            var it = mh.iterator();
            while (it.next()) |e| {
                if (std.ascii.eqlIgnoreCase(e.key_ptr.*, name)) return e.value_ptr.*;
            }
            return null;
        }
        // oneshot.capture sets `req = undefined`; skip real header walk.
        if (self.capture != null) return null;
        var it = self.req.iterateHeaders();
        while (it.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, name)) {
                return header.value;
            }
        }
        return null;
    }

    /// Insert a mock request header (capture / unit tests). Values are not copied.
    pub fn setMockHeader(self: *Context, name: []const u8, value: []const u8) !void {
        if (self.mock_headers == null) {
            self.mock_headers = .init(self.allocator);
        }
        try self.mock_headers.?.put(name, value);
    }

    /// Set a per-request deadline (relative to now). `ms = 0` clears
    /// the deadline. Callers (dispatch loop, handler) should check
    /// `isExpired()` periodically and bail out via `sendError(.request_timeout)` if so.
    pub fn setTimeoutMs(self: *Context, ms: u64) void {
        if (ms == 0) {
            self.deadline_ns = null;
            return;
        }
        const now = monoNowNs();
        self.deadline_ns = now + @as(i128, ms) * std.time.ns_per_ms;
    }

    /// Returns true once the per-request deadline (if set) has elapsed.
    /// Used by the dispatch loop and long-running handlers to bail out.
    pub fn isExpired(self: *const Context) bool {
        const deadline = self.deadline_ns orelse return false;
        return monoNowNs() >= deadline;
    }

    /// Set a response header. Copies both name and value — caller retains ownership.
    /// Overwriting the same name frees the previous owned value. Matching is
    /// case-insensitive (RFC 9110), consistent with `getHeader`: setting
    /// `set-cookie` then `Set-Cookie` overwrites instead of creating a duplicate.
    pub fn setHeader(self: *Context, name: []const u8, value: []const u8) !void {
        const value_copy = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(value_copy);
        var it = self.response_headers.iterator();
        while (it.next()) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, name)) {
                self.allocator.free(entry.value_ptr.*);
                entry.value_ptr.* = value_copy;
                return;
            }
        }
        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);
        try self.response_headers.put(name_copy, value_copy);
    }

    // === Query Parameters ===

    fn ensureQueryParams(self: *Context) !void {
        if (self.query_params != null) return;

        var map = std.StringHashMap([]const u8).init(self.allocator);
        errdefer {
            var it = map.iterator();
            while (it.next()) |e| {
                self.allocator.free(e.key_ptr.*);
                self.allocator.free(e.value_ptr.*);
            }
            map.deinit();
        }

        // 1. Parse URL query string
        const target = self.req.head.target;
        if (std.mem.indexOfScalar(u8, target, '?')) |q_pos| {
            const query = target[q_pos + 1 ..];
            try params.parseQueryIntoAllocator(self.allocator, query, &map);
        }

        // 2. Parse x-www-form-urlencoded body for POST/PUT/PATCH methods
        if (self.req.head.method == .POST or self.req.head.method == .PUT or self.req.head.method == .PATCH) {
            const content_type = self.getHeader("content-type") orelse "";
            if (std.ascii.startsWithIgnoreCase(content_type, "application/x-www-form-urlencoded")) {
                var body_buffer = std.ArrayList(u8).empty;
                defer body_buffer.deinit(self.allocator);

                var read_buf: [4096]u8 = undefined;
                var reader = try self.bodyReader(&read_buf);
                try reader.appendRemaining(self.allocator, &body_buffer, .limited(self.max_body_size));
                _ = reader.discardRemaining() catch |err| {
                    std.debug.print("context.form parsing: discardRemaining failed ({s}) — request may have leftover bytes\n", .{@errorName(err)});
                };
                if (body_buffer.items.len > 0) {
                    try params.parseQueryIntoAllocator(self.allocator, body_buffer.items, &map);
                }
            }
        }

        self.query_params = map;
    }

    pub fn getPara(self: *Context, name: []const u8) !?[]const u8 {
        try self.ensureQueryParams();
        return self.query_params.?.get(name);
    }

    pub fn getParaDefault(self: *Context, name: []const u8, default_value: []const u8) ![]const u8 {
        const value = try self.getPara(name);
        return value orelse default_value;
    }

    pub fn getParaToInt(self: *Context, name: []const u8) !?i32 {
        const value = try self.getPara(name);
        return try params.toInt(value, null);
    }

    pub fn getParaToIntDefault(self: *Context, name: []const u8, default_value: i32) !i32 {
        const value = try self.getPara(name);
        const result = try params.toInt(value, default_value);
        return result orelse default_value;
    }

    pub fn getParaToLong(self: *Context, name: []const u8) !?i64 {
        const value = try self.getPara(name);
        return try params.toLong(value, null);
    }

    pub fn getParaToLongDefault(self: *Context, name: []const u8, default_value: i64) !i64 {
        const value = try self.getPara(name);
        const result = try params.toLong(value, default_value);
        return result orelse default_value;
    }

    pub fn getParaToBoolean(self: *Context, name: []const u8) !?bool {
        const value = try self.getPara(name);
        return params.toBoolean(value, null);
    }

    pub fn getParaToBooleanDefault(self: *Context, name: []const u8, default_value: bool) !bool {
        const value = try self.getPara(name);
        return params.toBoolean(value, default_value) orelse default_value;
    }

    // === Declarative DTO binding ===

    /// Bind query-string params into a struct by field name (declarative DTO
    /// binding, ADR-017). Supported field types: `?i64`, `?i32`, `?f64`,
    /// `?bool`, `?[]const u8`, and optionals of enums (`?enum { asc, desc }`).
    /// Missing params keep the struct's existing defaults; a present-but-invalid
    /// value responds 400 with a JSON error and returns `error.BadRequest`.
    /// Text values are borrowed from the request params (valid for the handler).
    pub fn bindQuery(self: *Context, ptr: anytype) !void {
        const Getter = struct {
            ctx: *Context,
            fn get(ctx: *const @This(), name: []const u8) ?[]const u8 {
                return ctx.ctx.getPara(name) catch null;
            }
        };
        const g = Getter{ .ctx = self };
        bindStruct(g, ptr) catch |err| {
            if (err == error.BadRequestValue) {
                self.err_detail = "invalid query parameter value";
                return error.BadRequest;
            }
            return err;
        };
    }

    /// Pure-parse variant of `bindQuery`: fills `ptr` from query params but
    /// does NOT render an error envelope. Returns false on invalid values so
    /// the caller owns the error contract (e.g. its own {code,msg,data} shape).
    /// Non-BadRequest errors still propagate.
    pub fn parseQuery(self: *Context, ptr: anytype) !bool {
        const Getter = struct {
            ctx: *Context,
            fn get(ctx: *const @This(), name: []const u8) ?[]const u8 {
                return ctx.ctx.getPara(name) catch null;
            }
        };
        const g = Getter{ .ctx = self };
        bindStruct(g, ptr) catch |err| {
            if (err == error.BadRequestValue) return false;
            return err;
        };
        return true;
    }

    // === Path Parameters ===

    /// Get path parameter value
    pub fn getPathParam(self: *Context, name: []const u8) ?[]const u8 {
        if (self.path_params) |pp| {
            return pp.get(name);
        }
        return null;
    }

    /// Alias for `getPathParam` (smart_routing).
    pub fn param(self: *Context, name: []const u8) ?[]const u8 {
        return self.getPathParam(name);
    }

    /// Wildcard path param with `..`, backslash, NUL, and absolute/drive rejection.
    /// Returns null if missing; returns `error.InvalidWildcardPath` if unsafe.
    pub fn wildcardPath(self: *Context, name: []const u8) !?[]const u8 {
        const value = self.getPathParam(name) orelse return null;
        if (value.len == 0) return error.InvalidWildcardPath;
        if (std.mem.indexOfScalar(u8, value, 0) != null or
            std.mem.indexOfScalar(u8, value, '\\') != null)
        {
            return error.InvalidWildcardPath;
        }
        if (std.mem.eql(u8, value, "..") or std.mem.startsWith(u8, value, "../") or
            std.mem.endsWith(u8, value, "/..") or std.mem.indexOf(u8, value, "/../") != null)
        {
            return error.InvalidWildcardPath;
        }
        if (value[0] == '/' or (value.len >= 2 and value[1] == ':')) {
            return error.InvalidWildcardPath; // absolute / drive
        }
        return value;
    }

    /// Get path parameter as integer
    pub fn getPathParamToInt(self: *Context, name: []const u8) !?i32 {
        const value = self.getPathParam(name) orelse return null;
        return try std.fmt.parseInt(i32, value, 10);
    }

    /// Get path parameter as i64
    pub fn getPathParamToLong(self: *Context, name: []const u8) !?i64 {
        const value = self.getPathParam(name) orelse return null;
        return try std.fmt.parseInt(i64, value, 10);
    }

    // === Attributes ===

    /// Store a request attribute (copies key+value). Overwrite frees the old value.
    pub fn setAttr(self: *Context, key: []const u8, value: []const u8) !void {
        const value_copy = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(value_copy);
        if (self.attributes.getPtr(key)) |vp| {
            self.allocator.free(vp.*);
            vp.* = value_copy;
            return;
        }
        const key_copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(key_copy);
        try self.attributes.put(key_copy, value_copy);
    }

    pub fn getAttr(self: *Context, key: []const u8) ?[]const u8 {
        return self.attributes.get(key);
    }

    pub fn getAttrDefault(self: *Context, key: []const u8, default_value: []const u8) []const u8 {
        return self.attributes.get(key) orelse default_value;
    }

    /// Typed app State (`ZFinal.setState`). Returns `error.StateNotSet` / `StateTypeMismatch`.
    pub fn state(self: *Context, comptime T: type) !*T {
        return self.app_state.get(T);
    }

    pub fn stateOrNull(self: *Context, comptime T: type) ?*T {
        return self.app_state.getOrNull(T);
    }

    /// Request-scoped typed Extension (Axum `Extension<T>`).
    pub fn ext(self: *Context, comptime T: type) ?*T {
        return self.extensions.get(T);
    }

    pub fn setExt(self: *Context, comptime T: type, value: T) !void {
        try @import("extension.zig").putOwned(&self.extensions, self.allocator, T, value);
    }

    pub fn markResponded(self: *Context) void {
        self.response_started = true;
    }

    /// Write SSE data; on `WriteFailed` sets `client_gone` and returns that error.
    pub fn sseWrite(self: *Context, bw: *std.http.BodyWriter, data: []const u8) !void {
        if (self.client_gone) return error.WriteFailed;
        writeSseData(bw, data) catch |err| {
            if (err == error.WriteFailed) self.client_gone = true;
            return err;
        };
    }

    pub fn isClientGone(self: *const Context) bool {
        return self.client_gone;
    }

    // === Cookies ===

    fn parseCookieSlice(cookies: *std.StringHashMap([]const u8), header_val: []const u8) !void {
        var cookie_it = std.mem.splitScalar(u8, header_val, ';');
        while (cookie_it.next()) |pair| {
            const trimmed = std.mem.trim(u8, pair, " ");
            if (std.mem.indexOfScalar(u8, trimmed, '=')) |eq_pos| {
                const name = trimmed[0..eq_pos];
                const value = trimmed[eq_pos + 1 ..];
                try cookies.put(name, value);
            }
        }
    }

    fn parseCookieHeader(self: *Context) !void {
        if (self.cookies != null) return;

        var cookies = std.StringHashMap([]const u8).init(self.allocator);
        errdefer cookies.deinit();

        if (self.header_map) |*hm| {
            var it = hm.iterator();
            while (it.next()) |e| {
                if (std.ascii.eqlIgnoreCase(e.key_ptr.*, "Cookie")) {
                    try parseCookieSlice(&cookies, e.value_ptr.*);
                }
            }
        } else if (self.mock_headers) |*mh| {
            var it = mh.iterator();
            while (it.next()) |e| {
                if (std.ascii.eqlIgnoreCase(e.key_ptr.*, "Cookie")) {
                    try parseCookieSlice(&cookies, e.value_ptr.*);
                }
            }
        } else if (self.capture == null) {
            var it = self.req.iterateHeaders();
            while (it.next()) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, "Cookie")) {
                    try parseCookieSlice(&cookies, header.value);
                }
            }
        }

        self.cookies = cookies;
    }

    pub fn getCookie(self: *Context, name: []const u8) !?[]const u8 {
        try self.parseCookieHeader();
        return self.cookies.?.get(name);
    }

    pub fn getCookieDefault(self: *Context, name: []const u8, default_value: []const u8) ![]const u8 {
        const value = try self.getCookie(name);
        return value orelse default_value;
    }

    pub fn setCookie(self: *Context, name: []const u8, value: []const u8, max_age: ?i32) !void {
        // Secure defaults: HttpOnly + SameSite=Strict. Use setCookieFull for Secure (HTTPS).
        try self.setCookieFull(name, value, max_age, "/", true, true, false);
    }

    pub fn setCookieFull(self: *Context, name: []const u8, value: []const u8, max_age: ?i32, path: []const u8, http_only: bool, same_site: bool, secure: bool) !void {
        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);
        const value_copy = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(value_copy);
        const path_copy = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(path_copy);
        try self.response_cookies.append(self.allocator, .{
            .name = name_copy,
            .value = value_copy,
            .max_age = max_age,
            .path = path_copy,
            .http_only = http_only,
            .same_site = same_site,
            .secure = secure,
        });
    }

    pub fn removeCookie(self: *Context, name: []const u8) !void {
        try self.setCookieFull(name, "", @as(i32, 0), "/", true, true, false);
    }

    /// Check if the client accepts gzip encoding.
    fn clientAcceptsGzip(self: *Context) bool {
        if (!self.compress_enabled) return false;
        const accept = self.getHeader("Accept-Encoding") orelse return false;
        return std.mem.indexOf(u8, accept, "gzip") != null;
    }

    /// Apply gzip compression to a response body using std.compress.flate.
    /// Returns the compressed data, or the original body if compression fails/declines.
    /// When `is_compressed`, caller owns `data` and must free it.
    ///
    /// The output buffer grows with the body. A response can be any size,
    /// so a buffer with a fixed ceiling does not fit: what does not fit
    /// must not become a truncated response. Anything that goes wrong on
    /// the way serves the original body instead — a body the client can
    /// always read beats one it cannot decode.
    fn compressBody(self: *Context, body: []const u8) !struct { data: []const u8, is_compressed: bool } {
        if (body.len < self.compress_min_bytes or !self.clientAcceptsGzip())
            return .{ .data = body, .is_compressed = false };

        // Start at a quarter of the body and let the writer grow: deflate
        // output is smaller than the input for anything compressible, and
        // the writer reallocates when it needs more room.
        var out = std.Io.Writer.Allocating.initCapacity(self.allocator, @max(body.len / 4, 1024)) catch |err| {
            std.debug.print("context.compressGzip: output buffer alloc failed ({s}); serving uncompressed\n", .{@errorName(err)});
            return .{ .data = body, .is_compressed = false };
        };
        // A no-op once `toOwnedSlice` handed the buffer to the caller.
        defer out.deinit();

        // The LZ77 history window — Compress borrows it for the whole call.
        var window: [std.compress.flate.max_window_len]u8 = undefined;
        const Compress = std.compress.flate.Compress;
        var compressor = Compress.init(&out.writer, &window, .gzip, .default) catch |err| {
            std.debug.print("context.compressGzip: compressor init failed ({s}); serving uncompressed\n", .{@errorName(err)});
            return .{ .data = body, .is_compressed = false };
        };

        compressor.writer.writeAll(body) catch |err| {
            std.debug.print("context.compressGzip: writeAll failed ({s}); serving uncompressed\n", .{@errorName(err)});
            return .{ .data = body, .is_compressed = false };
        };
        compressor.finish() catch |err| {
            // A failed finish leaves a truncated gzip stream behind. Sending
            // it would hand the client a body it cannot decode, so the
            // original body goes out instead.
            std.debug.print("context.compressGzip: finish failed ({s}); serving uncompressed\n", .{@errorName(err)});
            return .{ .data = body, .is_compressed = false };
        };

        const data = out.toOwnedSlice() catch |err| {
            std.debug.print("context.compressGzip: taking the compressed buffer failed ({s}); serving uncompressed\n", .{@errorName(err)});
            return .{ .data = body, .is_compressed = false };
        };

        // Compression that did not pay off is not worth the header and the
        // client's decode work.
        if (data.len >= body.len) {
            self.allocator.free(data);
            return .{ .data = body, .is_compressed = false };
        }
        return .{ .data = data, .is_compressed = true };
    }

    // === Rendering ===

    fn appendSetCookieHeaders(self: *Context, headers: *std.ArrayList(std.http.Header)) !void {
        // Pre-build cookie strings on the heap so they outlive the for-loop scope.
        // The caller must free these after respond() via freeSetCookieDupes.
        for (self.response_cookies.items) |cookie| {
            const http_part = if (cookie.http_only) "; HttpOnly" else "";
            const same_site_part = if (cookie.same_site) "; SameSite=Strict" else "";
            const secure_part = if (cookie.secure) "; Secure" else "";
            const cookie_value = if (cookie.max_age) |max_age|
                try std.fmt.allocPrint(self.allocator, "{s}={s}; Path={s}; Max-Age={d}{s}{s}{s}", .{ cookie.name, cookie.value, cookie.path, max_age, http_part, same_site_part, secure_part })
            else
                try std.fmt.allocPrint(self.allocator, "{s}={s}; Path={s}{s}{s}{s}", .{ cookie.name, cookie.value, cookie.path, http_part, same_site_part, secure_part });

            try headers.append(self.allocator, .{ .name = "Set-Cookie", .value = cookie_value });
        }
    }

    /// Drain unconsumed request body — must be called before any respond().
    /// Handlers that don't call getBodyText leave the POST body unread,
    /// which causes std.http.Server.discardBody assertion failure in Zig 0.17.
    /// See `keepalive_safety.zig` + zig#25017.
    /// Over `max_drain_body_bytes` forces `keep_alive = false` (Lighting-style).
    fn drainUnconsumedBody(self: *Context) void {
        const ka = @import("keepalive_safety.zig");
        switch (ka.drainPreparedBody(self.req, self.max_drain_body_bytes)) {
            .ok => {},
            .too_large, .failed => {
                self.req.head.keep_alive = false;
            },
        }
    }

    fn freeSetCookieDupes(self: *Context, headers: std.ArrayList(std.http.Header)) void {
        for (headers.items) |h| {
            if (std.mem.eql(u8, h.name, "Set-Cookie")) {
                self.allocator.free(h.value);
            }
        }
    }

    /// Respond with body + optional Content-Type / Content-Encoding.
    /// Fast path: stack `[16]Header` when no Set-Cookie and few custom headers
    /// (Lighting-style: avoid ArrayList for typical JSON/text replies).
    fn respondBody(self: *Context, body: []const u8, content_type: ?[]const u8, content_encoding: ?[]const u8) !void {
        const cookie_n = self.response_cookies.items.len;
        const custom_n = self.response_headers.count();
        const base_n: usize = @as(usize, @intFromBool(content_type != null)) + @as(usize, @intFromBool(content_encoding != null));
        const total_n = base_n + custom_n + cookie_n;

        if (cookie_n == 0 and total_n <= 16) {
            var stack: [16]std.http.Header = undefined;
            var n: usize = 0;
            if (content_type) |ct| {
                stack[n] = .{ .name = "Content-Type", .value = ct };
                n += 1;
            }
            if (content_encoding) |ce| {
                stack[n] = .{ .name = "Content-Encoding", .value = ce };
                n += 1;
            }
            var header_it = self.response_headers.iterator();
            while (header_it.next()) |entry| {
                stack[n] = .{ .name = entry.key_ptr.*, .value = entry.value_ptr.* };
                n += 1;
            }
            self.drainUnconsumedBody();
            self.response_bytes += body.len;
            try self.req.respond(body, .{
                .status = self.res_status,
                .extra_headers = stack[0..n],
                .keep_alive = self.req.head.keep_alive,
            });
            self.markResponded();
            return;
        }

        var headers = std.ArrayList(std.http.Header).empty;
        defer {
            self.freeSetCookieDupes(headers);
            headers.deinit(self.allocator);
        }
        try headers.ensureTotalCapacity(self.allocator, total_n);
        if (content_type) |ct| {
            headers.appendAssumeCapacity(.{ .name = "Content-Type", .value = ct });
        }
        if (content_encoding) |ce| {
            headers.appendAssumeCapacity(.{ .name = "Content-Encoding", .value = ce });
        }
        var header_it = self.response_headers.iterator();
        while (header_it.next()) |entry| {
            headers.appendAssumeCapacity(.{ .name = entry.key_ptr.*, .value = entry.value_ptr.* });
        }
        try self.appendSetCookieHeaders(&headers);

        self.drainUnconsumedBody();
        self.response_bytes += body.len;
        try self.req.respond(body, .{
            .status = self.res_status,
            .extra_headers = headers.items,
            .keep_alive = self.req.head.keep_alive,
        });
        self.markResponded();
    }

    pub fn renderText(self: *Context, text: []const u8) !void {
        if (self.response_started) return;
        if (self.capture) |cap| {
            cap.status = self.res_status;
            try cap.body.appendSlice(self.allocator, text);
            self.markResponded();
            return;
        }
        const compressed = try self.compressBody(text);
        defer if (compressed.is_compressed) self.allocator.free(compressed.data);
        const enc: ?[]const u8 = if (compressed.is_compressed) "gzip" else null;
        try self.respondBody(compressed.data, null, enc);
    }

    pub fn renderJson(self: *Context, data: anytype) !void {
        if (self.response_started) return;
        // Serialize via JsonKit (stable wrapper over std.json) so std's
        // Stringify churn never reaches handlers directly.
        const json = try JsonKit.stringify(self.allocator, data);
        defer self.allocator.free(json);

        if (self.capture) |cap| {
            cap.status = self.res_status;
            try cap.body.appendSlice(self.allocator, json);
            self.markResponded();
            return;
        }
        const compressed = try self.compressBody(json);
        defer if (compressed.is_compressed) self.allocator.free(compressed.data);
        const enc: ?[]const u8 = if (compressed.is_compressed) "gzip" else null;
        try self.respondBody(compressed.data, "application/json", enc);
    }

    /// 200 response shortcut: `{"data": ...}`.
    pub fn ok(self: *Context, data: anytype) !void {
        try self.renderJson(.{ .data = data });
    }

    /// 201 response shortcut: `{"ok": true, "id": ...}`.
    pub fn created(self: *Context, id: anytype) !void {
        self.res_status = .created;
        try self.renderJson(.{ .ok = true, .id = id });
    }

    /// Serialize a `Page(T)`-shaped value as `{data, total, page, size}`, then
    /// free it: per-item `deinit(allocator)` (when the item type has one) and
    /// the list slice. One call replaces the render + free dance in list handlers.
    ///
    /// The item type's `deinit` must be `pub`: Zig 0.17-dev.19xx made
    /// `@hasDecl` visibility-aware, so a non-pub (or file-local) `deinit` is
    /// not detected and the item's owned fields would leak.
    pub fn renderPage(self: *Context, page: anytype, allocator: std.mem.Allocator) !void {
        var p = page;
        const items = p.list;
        const Item = @TypeOf(items[0]);
        const total: i64 = @intCast(p.total_row);
        const page_num: i64 = @intCast(p.page_number);
        const size: i64 = @intCast(p.page_size);

        errdefer {
            deinitPageItems(items, Item, allocator);
            p.deinit();
        }
        try self.renderJson(.{ .data = items, .total = total, .page = page_num, .size = size });
        deinitPageItems(items, Item, allocator);
        p.deinit();
    }

    pub fn renderHtml(self: *Context, html: []const u8) !void {
        if (self.response_started) return;
        if (self.capture) |cap| {
            cap.status = self.res_status;
            try cap.body.appendSlice(self.allocator, html);
            self.markResponded();
            return;
        }
        const compressed = try self.compressBody(html);
        defer if (compressed.is_compressed) self.allocator.free(compressed.data);
        const enc: ?[]const u8 = if (compressed.is_compressed) "gzip" else null;
        try self.respondBody(compressed.data, "text/html; charset=utf-8", enc);
    }

    // === SSE Streaming ===

    pub fn renderSSE(self: *Context) !std.http.BodyWriter {
        var headers = std.ArrayList(std.http.Header).empty;
        defer {
            self.freeSetCookieDupes(headers);
            headers.deinit(self.allocator);
        }

        try headers.append(self.allocator, .{ .name = "Content-Type", .value = "text/event-stream" });
        try headers.append(self.allocator, .{ .name = "Cache-Control", .value = "no-cache" });
        try headers.append(self.allocator, .{ .name = "Connection", .value = "keep-alive" });
        try headers.append(self.allocator, .{ .name = "X-Accel-Buffering", .value = "no" });

        var header_it = self.response_headers.iterator();
        while (header_it.next()) |entry| {
            try headers.append(self.allocator, .{ .name = entry.key_ptr.*, .value = entry.value_ptr.* });
        }
        try self.appendSetCookieHeaders(&headers);

        if (self.sse_buf == null) {
            self.sse_buf = try self.allocator.alloc(u8, 8192);
        }
        self.drainUnconsumedBody();
        const bw = try self.req.respondStreaming(self.sse_buf.?, .{
            .content_length = null,
            .respond_options = .{
                .status = self.res_status,
                .extra_headers = headers.items,
                .transfer_encoding = .chunked,
            },
        });
        self.markResponded();
        return bw;
    }

    pub fn renderSSEError(self: *Context, msg: []const u8) !void {
        var bw = try self.renderSSE();
        defer bw.end() catch {};
        var buf: [512]u8 = undefined;
        // Keep payload simple JSON; callers can write richer frames via writeSse*.
        const payload = std.fmt.bufPrint(&buf, "{{\"err\":\"{s}\"}}", .{msg}) catch "{\"err\":\"error\"}";
        try Context.writeSseData(&bw, payload);
        try bw.flush();
    }

    /// Write one SSE `data:` frame (adds trailing `\n\n`).
    pub fn writeSseData(bw: *std.http.BodyWriter, data: []const u8) !void {
        try bw.writer.writeAll("data: ");
        try bw.writer.writeAll(data);
        try bw.writer.writeAll("\n\n");
    }

    /// Write SSE frame with optional `event:` name.
    pub fn writeSseEvent(bw: *std.http.BodyWriter, event: []const u8, data: []const u8) !void {
        try bw.writer.writeAll("event: ");
        try bw.writer.writeAll(event);
        try bw.writer.writeAll("\n");
        try writeSseData(bw, data);
    }

    /// SSE comment line (`: …`) — useful as keepalive.
    pub fn writeSseComment(bw: *std.http.BodyWriter, comment: []const u8) !void {
        try bw.writer.writeAll(": ");
        try bw.writer.writeAll(comment);
        try bw.writer.writeAll("\n\n");
    }

    // === JSON Body ===

    /// Body reader that honours `Expect: 100-continue` (Lighting G / RFC 9110).
    /// `readerExpectNone` asserts `expect == null`; calling it with a pending
    /// Continue expectation aborts in ReleaseSafe. Prefer this for all body reads.
    fn bodyReader(self: *Context, buffer: []u8) std.http.Server.Request.ExpectContinueError!*std.Io.Reader {
        if (self.req.head.expect != null) {
            return try self.req.readerExpectContinue(buffer);
        }
        return self.req.readerExpectNone(buffer);
    }

    /// Read request body as raw text. Consumes the body exactly once — a
    /// second call panics in Debug builds (phase contract P2) instead of
    /// silently returning an empty slice.
    pub fn getBodyText(self: *Context) ![]const u8 {
        if (@import("builtin").mode == .debug and self.body_consumed and self.mock_body == null) {
            @panic("Context body already consumed: getBodyText/bindJson/parseJson/getFiles may only read the request body once per request (see Context phase contract)");
        }
        self.body_consumed = true;
        if (self.response_started) {
            // Reading the body after the response started corrupts framing.
            getLog().warnFmt("getBodyText called after response started — returning empty", .{});
            return try self.allocator.dupe(u8, "");
        }
        // Capture / unit-test bodies never touch `req.iterateHeaders`.
        if (self.mock_body) |b| return try self.allocator.dupe(u8, b);
        // Snapshot headers before body invalidates iterateHeaders (lazy path).
        self.cacheHeaders();
        var read_buf: [8192]u8 = undefined;
        var reader = try self.bodyReader(&read_buf);
        return try reader.allocRemaining(self.allocator, std.Io.Limit.limited(self.max_body_size));
    }

    /// Parse JSON request body into the given type.
    /// Caller owns the returned Parsed(T) and must call .deinit().
    pub fn parseJsonBody(self: *Context, comptime T: type) !std.json.Parsed(T) {
        const body = try self.getBodyText();
        defer self.allocator.free(body);
        return std.json.parseFromSlice(T, self.allocator, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    }

    /// Declarative JSON-body DTO binding (ADR-017). Parses the request body
    /// into `ptr` (unknown fields ignored); the struct's string fields are
    /// owned by a request-scoped arena freed at `Context.deinit`, so they stay
    /// valid for the whole handler. Parse failure responds 400 and returns
    /// `error.BadRequest`.
    pub fn bindJson(self: *Context, ptr: anytype) !void {
        const body = self.getBodyText() catch {
            self.err_detail = "cannot read request body";
            return error.BadRequest;
        };
        defer self.allocator.free(body);
        if (self.arena == null) {
            self.arena = std.heap.ArenaAllocator.init(self.allocator);
        }
        const arena = &self.arena.?;
        bindJsonInto(arena, body, ptr) catch |err| {
            if (err == error.BadRequest) {
                self.err_detail = "invalid JSON body";
                return error.BadRequest;
            }
            return err;
        };
    }

    /// Pure-parse variant of `bindJson`: parses the JSON body into `ptr`
    /// without rendering an error envelope. Returns false on invalid input so
    /// the caller owns the error contract (e.g. its own {code,msg,data} shape).
    pub fn parseJson(self: *Context, ptr: anytype) !bool {
        const body = self.getBodyText() catch return false;
        defer self.allocator.free(body);
        if (self.arena == null) {
            self.arena = std.heap.ArenaAllocator.init(self.allocator);
        }
        const arena = &self.arena.?;
        bindJsonInto(arena, body, ptr) catch |err| {
            if (err == error.BadRequest) return false;
            return err;
        };
        return true;
    }

    // === File Upload ===

    /// Get uploaded file by field name
    pub fn getFile(self: *Context, name: []const u8) !?@import("../upload/multipart.zig").UploadFile {
        const files = try self.getFiles();
        defer {
            for (files.items) |*file| {
                file.deinit();
            }
            files.deinit(self.allocator);
        }

        for (files.items) |file| {
            if (std.mem.eql(u8, file.field_name, name)) {
                const fn_copy = try self.allocator.dupe(u8, file.field_name);
                errdefer self.allocator.free(fn_copy);
                const name_copy = try self.allocator.dupe(u8, file.filename);
                errdefer self.allocator.free(name_copy);
                const ct_copy = try self.allocator.dupe(u8, file.content_type);
                errdefer self.allocator.free(ct_copy);
                const data_copy = try self.allocator.dupe(u8, file.data);
                return @import("../upload/multipart.zig").UploadFile{
                    .field_name = fn_copy,
                    .filename = name_copy,
                    .content_type = ct_copy,
                    .size = file.size,
                    .data = data_copy,
                    .allocator = self.allocator,
                };
            }
        }

        return null;
    }

    /// Get all uploaded files
    pub fn getFiles(self: *Context) !std.ArrayList(@import("../upload/multipart.zig").UploadFile) {
        const MultipartParser = @import("../upload/multipart.zig").MultipartParser;

        // Use getHeader so calling getFiles is safe whether or not headers were cached.
        const content_type = self.getHeader("content-type");

        if (content_type == null or !std.ascii.startsWithIgnoreCase(content_type.?, "multipart/form-data")) {
            return std.ArrayList(@import("../upload/multipart.zig").UploadFile).empty;
        }

        // Reading the body here consumes it too — enforce the same
        // "body once per request" contract as getBodyText (phase P2).
        if (@import("builtin").mode == .debug and self.body_consumed and self.mock_body == null) {
            @panic("Context body already consumed: getBodyText/bindJson/parseJson/getFiles may only read the request body once per request (see Context phase contract)");
        }
        self.cacheHeaders();
        self.body_consumed = true;
        // Re-fetch from cached header_map because reading the body invalidates
        // `req.iterateHeaders()` backing storage.
        const ct_cached = self.getHeader("content-type") orelse return std.ArrayList(@import("../upload/multipart.zig").UploadFile).empty;

        // Read request body
        var read_buf: [8192]u8 = undefined;
        var reader = try self.bodyReader(&read_buf);
        const body = try reader.allocRemaining(self.allocator, std.Io.Limit.limited(self.max_body_size));
        defer self.allocator.free(body);

        // Parse multipart
        var parser = try MultipartParser.init(self.allocator, ct_cached);
        return try parser.parse(body);
    }

    // === File Download ===

    /// Reject path traversal, backslashes, NUL bytes, and absolute/drive paths.
    pub fn isSafeDownloadPath(path: []const u8) bool {
        if (path.len == 0 or path[0] == '/') return false;
        if (path.len >= 2 and path[1] == ':') return false;
        if (std.mem.indexOfScalar(u8, path, 0) != null) return false;
        if (std.mem.indexOfScalar(u8, path, '\\') != null) return false;
        if (std.mem.indexOf(u8, path, "..") != null) return false;
        return true;
    }

    fn hasHeaderInjection(val: []const u8) bool {
        for (val) |c| {
            if (c == '\r' or c == '\n' or c == 0) return true;
        }
        return false;
    }

    fn hasUnsafeFilenameChars(val: []const u8) bool {
        for (val) |c| {
            if (c == '\r' or c == '\n' or c == '"' or c == '\\' or c == 0) return true;
        }
        return false;
    }

    pub fn renderFile(self: *Context, path: []const u8, download_name: ?[]const u8) !void {
        if (self.response_started) return;
        if (!isSafeDownloadPath(path)) return error.PathTraversal;
        if (download_name) |name| {
            if (hasUnsafeFilenameChars(name)) return error.InvalidHeaderValue;
        }
        const io_instance = @import("../io_instance.zig");
        const file = try std.Io.Dir.cwd().openFile(io_instance.io, path, .{});
        defer file.close(io_instance.io);

        const stat = try file.stat(io_instance.io);
        if (stat.size > 50 * 1024 * 1024) return error.FileTooLarge;
        var content = std.ArrayList(u8).empty;
        defer content.deinit(self.allocator);
        var read_buf: [4096]u8 = undefined;
        var rdr = file.reader(io_instance.io, &read_buf);
        while (true) {
            const n = rdr.interface.readSliceShort(read_buf[0..]) catch break;
            if (n == 0) break;
            try content.appendSlice(self.allocator, read_buf[0..n]);
        }
        const file_content = try content.toOwnedSlice(self.allocator);
        defer self.allocator.free(file_content);

        self.res_status = .ok;

        const content_type = getContentType(path);

        var headers = std.ArrayList(std.http.Header).empty;
        defer {
            self.freeSetCookieDupes(headers);
            headers.deinit(self.allocator);
        }

        try headers.append(self.allocator, .{ .name = "Content-Type", .value = content_type });

        // Add custom headers
        var header_it = self.response_headers.iterator();
        while (header_it.next()) |entry| {
            try headers.append(self.allocator, .{ .name = entry.key_ptr.*, .value = entry.value_ptr.* });
        }
        try self.appendSetCookieHeaders(&headers);

        var disposition_buf: [512]u8 = undefined;
        if (download_name) |name| {
            const disposition = try std.fmt.bufPrint(&disposition_buf, "attachment; filename=\"{s}\"", .{name});
            try headers.append(self.allocator, .{ .name = "Content-Disposition", .value = disposition });
        }

        self.drainUnconsumedBody();
        self.response_bytes += file_content.len;
        try self.req.respond(file_content, .{
            .status = self.res_status,
            .extra_headers = headers.items,
            .keep_alive = self.req.head.keep_alive,
        });
        self.markResponded();
    }

    /// 渲染 CSV 响应，自动设置 Content-Type: text/csv 和下载文件名
    /// 使用 zfinal.CsvKit 生成的 []u8 内容直接返回
    pub fn renderCsv(self: *Context, data: []const u8, download_name: []const u8) !void {
        if (self.response_started) return;
        if (hasUnsafeFilenameChars(download_name)) return error.InvalidHeaderValue;
        var headers = std.ArrayList(std.http.Header).empty;
        defer {
            self.freeSetCookieDupes(headers);
            headers.deinit(self.allocator);
        }

        try headers.append(self.allocator, .{ .name = "Content-Type", .value = "text/csv; charset=utf-8" });

        var disposition_buf: [512]u8 = undefined;
        const disposition = try std.fmt.bufPrint(&disposition_buf, "attachment; filename=\"{s}\"", .{download_name});
        try headers.append(self.allocator, .{ .name = "Content-Disposition", .value = disposition });

        var header_it = self.response_headers.iterator();
        while (header_it.next()) |entry| {
            try headers.append(self.allocator, .{ .name = entry.key_ptr.*, .value = entry.value_ptr.* });
        }
        try self.appendSetCookieHeaders(&headers);

        self.res_status = .ok;
        self.drainUnconsumedBody();
        self.response_bytes += data.len;
        try self.req.respond(data, .{
            .status = self.res_status,
            .extra_headers = headers.items,
            .keep_alive = self.req.head.keep_alive,
        });
        self.markResponded();
    }

    /// Send a 302 redirect response to the given URL.
    pub fn redirect(self: *Context, url: []const u8) !void {
        if (self.response_started) return;
        if (hasHeaderInjection(url)) return error.InvalidHeaderValue;
        self.drainUnconsumedBody();
        try self.req.respond("", .{
            .status = .found,
            .extra_headers = &.{
                .{ .name = "Location", .value = url },
            },
            .keep_alive = self.req.head.keep_alive,
        });
        self.markResponded();
    }
};

/// Get content type from file extension
/// Get content type from file extension
fn getContentType(path: []const u8) []const u8 {
    const extension = std.Io.Dir.path.extension(path);
    if (extension.len == 0) return "application/octet-stream";

    const Map = std.StaticStringMap([]const u8).initComptime(.{
        .{ ".html", "text/html" },
        .{ ".css", "text/css" },
        .{ ".js", "application/javascript" },
        .{ ".json", "application/json" },
        .{ ".png", "image/png" },
        .{ ".jpg", "image/jpeg" },
        .{ ".jpeg", "image/jpeg" },
        .{ ".gif", "image/gif" },
        .{ ".svg", "image/svg+xml" },
        .{ ".pdf", "application/pdf" },
        .{ ".zip", "application/zip" },
        .{ ".txt", "text/plain" },
        .{ ".xml", "application/xml" },
        .{ ".ico", "image/x-icon" },
        .{ ".csv", "text/csv" },
    });

    return Map.get(extension) orelse "application/octet-stream";
}

test "context: isSafeDownloadPath rejects traversal" {
    try std.testing.expect(!Context.isSafeDownloadPath(""));
    try std.testing.expect(!Context.isSafeDownloadPath("/etc/passwd"));
    try std.testing.expect(!Context.isSafeDownloadPath("C:\\secret.txt"));
    try std.testing.expect(!Context.isSafeDownloadPath("foo\\bar.txt"));
    try std.testing.expect(!Context.isSafeDownloadPath("ok/file\x00.txt"));
    try std.testing.expect(!Context.isSafeDownloadPath("../secret"));
    try std.testing.expect(!Context.isSafeDownloadPath("foo/../../etc"));
    try std.testing.expect(Context.isSafeDownloadPath("static/app.js"));
    try std.testing.expect(Context.isSafeDownloadPath("ok/file.txt"));
}

test "context: getCookie reads cached header_map and redirect rejects CRLF" {
    const a = std.testing.allocator;
    var ctx: Context = .{
        .req = undefined,
        .allocator = a,
        .attributes = .init(a),
        .response_cookies = .empty,
        .response_headers = .init(a),
        .compress_enabled = false,
    };
    defer ctx.deinit();

    ctx.header_map = std.StringHashMap([]const u8).init(a);
    try ctx.header_map.?.put(try a.dupe(u8, "cookie"), try a.dupe(u8, "sid=xyz; theme=dark"));

    try std.testing.expectEqualStrings("xyz", (try ctx.getCookie("sid")).?);
    try std.testing.expectEqualStrings("dark", (try ctx.getCookie("theme")).?);
    try std.testing.expectError(error.InvalidHeaderValue, ctx.redirect("/home\r\nSet-Cookie: evil=1"));
    try std.testing.expectError(error.InvalidHeaderValue, ctx.renderCsv("a,b\n", "bad\"\r\nname.csv"));
}

test "context: getHeader is case-insensitive over cached header_map" {
    const a = std.testing.allocator;
    var ctx: Context = .{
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
    ctx.header_map = std.StringHashMap([]const u8).init(a);
    defer {
        var it = ctx.header_map.?.iterator();
        while (it.next()) |e| {
            a.free(e.key_ptr.*);
            a.free(e.value_ptr.*);
        }
        ctx.header_map.?.deinit();
    }
    // HTTP/2 + some proxies send lowercase header names; cacheHeaders stores
    // them verbatim, so lookups must be RFC 9110 case-insensitive.
    try ctx.header_map.?.put(try a.dupe(u8, "origin"), try a.dupe(u8, "https://app.example.com"));
    try ctx.header_map.?.put(try a.dupe(u8, "x-requested-with"), try a.dupe(u8, "fetch"));

    try std.testing.expectEqualStrings("https://app.example.com", ctx.getHeader("Origin").?);
    try std.testing.expectEqualStrings("https://app.example.com", ctx.getHeader("ORIGIN").?);
    try std.testing.expectEqualStrings("fetch", ctx.getHeader("X-Requested-With").?);
    try std.testing.expect(ctx.getHeader("Origin2") == null);
}

test "context: setCookie defaults HttpOnly+SameSite" {
    const a = std.testing.allocator;
    // Minimal Context without a live HTTP request — only exercise cookie list.
    var ctx: Context = .{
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
        for (ctx.response_cookies.items) |c| {
            a.free(c.name);
            a.free(c.value);
            a.free(c.path);
        }
        ctx.response_cookies.deinit(a);
    }

    try ctx.setCookie("sid", "abc", 3600);
    try std.testing.expectEqual(@as(usize, 1), ctx.response_cookies.items.len);
    const c = ctx.response_cookies.items[0];
    try std.testing.expect(c.http_only);
    try std.testing.expect(c.same_site);
    try std.testing.expect(!c.secure);
    try std.testing.expectEqualStrings("sid", c.name);
    try std.testing.expectEqualStrings("abc", c.value);
}

test "context: second render is no-op when response_started" {
    const a = std.testing.allocator;
    var cap: Context.CapturedResponse = .{ .allocator = a };
    defer cap.deinit();
    var ctx: Context = .{
        .req = undefined,
        .allocator = a,
        .attributes = .init(a),
        .response_cookies = .empty,
        .response_headers = .init(a),
        .capture = &cap,
        .compress_enabled = false,
    };
    defer {
        ctx.attributes.deinit();
        ctx.response_headers.deinit();
        ctx.response_cookies.deinit(a);
    }

    try ctx.renderText("first");
    try ctx.renderText("second");
    try ctx.renderJson(.{ .ignored = true });
    try std.testing.expect(ctx.response_started);
    try std.testing.expectEqualStrings("first", cap.body.items);
}

test "context: setAttr/setHeader overwrite frees previous value" {
    const a = std.testing.allocator;
    var ctx: Context = .{
        .req = undefined,
        .allocator = a,
        .attributes = .init(a),
        .response_cookies = .empty,
        .response_headers = .init(a),
        .compress_enabled = false,
    };
    defer ctx.deinit();

    try ctx.setAttr("k", "v1");
    try ctx.setAttr("k", "v2");
    try std.testing.expectEqualStrings("v2", ctx.getAttr("k").?);

    try ctx.setHeader("X-A", "1");
    try ctx.setHeader("X-A", "2");
    try std.testing.expectEqualStrings("2", ctx.response_headers.get("X-A").?);
}

test "context: setHeader matches existing names case-insensitively (RFC 9110)" {
    const a = std.testing.allocator;
    var ctx: Context = .{
        .req = undefined,
        .allocator = a,
        .attributes = .init(a),
        .response_cookies = .empty,
        .response_headers = .init(a),
        .compress_enabled = false,
    };
    defer ctx.deinit();

    try ctx.setHeader("x-custom", "1");
    try ctx.setHeader("X-Custom", "2");
    // One entry, latest value — not two entries with different casing.
    try std.testing.expectEqual(@as(usize, 1), ctx.response_headers.count());
    // (Do not call ctx.getHeader here: with no capture/mock headers it walks the
    // real `req`, which is `undefined` in this unit test.)
    var it = ctx.response_headers.iterator();
    const entry = it.next().?;
    try std.testing.expect(std.ascii.eqlIgnoreCase(entry.key_ptr.*, "X-CUSTOM"));
    try std.testing.expectEqualStrings("2", entry.value_ptr.*);
}

// ─────────────────────────────────────────────────────────────────────────────
// Declarative DTO binding helpers (ADR-017) — pure, unit-testable.
// ─────────────────────────────────────────────────────────────────────────────

/// Iterate a struct's fields and bind each from `getter.get(field_name)`.
/// Missing params keep the struct's defaults; invalid values return
/// `error.BadRequestValue`.
fn bindStruct(getter: anytype, ptr: anytype) !void {
    const PtrT = @TypeOf(ptr);
    const Struct = @typeInfo(PtrT).pointer.child;
    const fields = @typeInfo(Struct).@"struct";
    inline for (fields.field_names, fields.field_types) |fname, FT| {
        const raw = getter.get(fname);
        if (raw) |r| { // param absent — keep the struct's default
            @field(ptr, fname) = try parseBound(FT, r);
        }
    }
}

fn parseBound(comptime FT: type, raw: ?[]const u8) !FT {
    const is_opt = @typeInfo(FT) == .optional;
    const T = if (is_opt) @typeInfo(FT).optional.child else FT;
    const trimmed = if (raw) |r| std.mem.trim(u8, r, " \t\r\n") else null;
    if (trimmed == null or trimmed.?.len == 0) {
        return if (is_opt) @as(FT, null) else std.mem.zeroes(FT);
    }
    return switch (@typeInfo(T)) {
        .int => blk: {
            const v = std.fmt.parseInt(T, trimmed.?, 10) catch return error.BadRequestValue;
            break :blk if (is_opt) @as(FT, v) else @as(FT, v);
        },
        .float => blk: {
            const v = std.fmt.parseFloat(T, trimmed.?) catch return error.BadRequestValue;
            break :blk if (is_opt) @as(FT, v) else @as(FT, v);
        },
        .bool => blk: {
            const v = params.toBoolean(trimmed, null) orelse return error.BadRequestValue;
            break :blk if (is_opt) @as(FT, v) else @as(FT, v);
        },
        .pointer => blk: {
            if (T != []const u8) @compileError("unsupported bindQuery pointer type: " ++ @typeName(FT));
            break :blk if (is_opt) @as(FT, trimmed.?) else @as(FT, trimmed.?);
        },
        .@"enum" => blk: {
            const v = std.meta.stringToEnum(T, trimmed.?) orelse return error.BadRequestValue;
            break :blk if (is_opt) @as(FT, v) else @as(FT, v);
        },
        else => @compileError("unsupported bindQuery field type: " ++ @typeName(FT)),
    };
}

const QueryStub = struct {
    map: std.StringHashMap([]const u8),
    fn get(self: QueryStub, name: []const u8) ?[]const u8 {
        return self.map.get(name);
    }
};

test "bindStruct: parses typed fields with defaults preserved" {
    const a = std.testing.allocator;
    var map = std.StringHashMap([]const u8).init(a);
    defer map.deinit();
    try map.put("status", "pub");
    try map.put("views", "42");
    try map.put("active", "true");
    try map.put("q", "hello");
    try map.put("sort", "desc");
    const stub = QueryStub{ .map = map };

    const Filters = struct {
        status: ?[]const u8 = null,
        views: ?i64 = null,
        active: ?bool = null,
        q: ?[]const u8 = null,
        sort: ?enum { asc, desc } = null,
        min_views: ?i64 = null,
        limit: i64 = 20,
    };
    var f: Filters = .{};
    try bindStruct(stub, &f);
    try std.testing.expectEqualStrings("pub", f.status.?);
    try std.testing.expectEqual(@as(?i64, 42), f.views);
    try std.testing.expectEqual(@as(?bool, true), f.active);
    try std.testing.expectEqualStrings("hello", f.q.?);
    try std.testing.expect(f.sort != null and f.sort.? == .desc);
    try std.testing.expectEqual(@as(?i64, null), f.min_views);
    try std.testing.expectEqual(@as(i64, 20), f.limit); // missing param keeps default
}

test "bindStruct: invalid int → BadRequestValue" {
    const a = std.testing.allocator;
    var map = std.StringHashMap([]const u8).init(a);
    defer map.deinit();
    try map.put("views", "abc");
    const stub = QueryStub{ .map = map };
    const Filters = struct { views: ?i64 = null };
    var f: Filters = .{};
    try std.testing.expectError(error.BadRequestValue, bindStruct(stub, &f));
}

test "bindStruct: invalid enum tag → BadRequestValue" {
    const a = std.testing.allocator;
    var map = std.StringHashMap([]const u8).init(a);
    defer map.deinit();
    try map.put("sort", "sideways");
    const stub = QueryStub{ .map = map };
    const Filters = struct { sort: ?enum { asc, desc } = null };
    var f: Filters = .{};
    try std.testing.expectError(error.BadRequestValue, bindStruct(stub, &f));
}

/// Free a Page's items (calling `deinit(allocator)` when the item type has one).
/// The list slice itself is freed by `Page.deinit`.
fn deinitPageItems(items: anytype, comptime Item: type, allocator: std.mem.Allocator) void {
    if (@hasDecl(Item, "deinit")) {
        for (items) |*it| it.deinit(allocator);
    }
}

test "context: renderPage serializes and frees items" {
    const a = std.testing.allocator;
    var cap: Context.CapturedResponse = .{ .allocator = a };
    defer cap.deinit();
    var ctx: Context = .{
        .req = undefined,
        .allocator = a,
        .attributes = .init(a),
        .response_cookies = .empty,
        .response_headers = .init(a),
        .capture = &cap,
        .compress_enabled = false,
    };
    defer {
        ctx.attributes.deinit();
        ctx.response_headers.deinit();
        ctx.response_cookies.deinit(a);
    }

    const Item = struct {
        name: []const u8,
        // Must be `pub`: Zig 0.17-dev.19xx made `@hasDecl` visibility-aware, so
        // a non-pub `deinit` in another scope is no longer detected (and could
        // never be called from this file anyway).
        pub fn deinit(self: *const @This(), allocator: std.mem.Allocator) void {
            allocator.free(self.name);
        }
    };
    const list = try a.alloc(Item, 2);
    list[0] = .{ .name = try a.dupe(u8, "x") };
    list[1] = .{ .name = try a.dupe(u8, "y") };
    const page = Page(Item).init(a, list, 1, 2, 2);
    try ctx.renderPage(page, a);
    try std.testing.expect(ctx.response_started);
    try std.testing.expectEqualStrings(
        "{\"data\":[{\"name\":\"x\"},{\"name\":\"y\"}],\"total\":2,\"page\":1,\"size\":2}",
        cap.body.items,
    );
}

/// Parse `body` as JSON into `ptr` (unknown fields ignored; missing fields keep
/// struct defaults). String fields are allocated from `arena` — the caller
/// (request-scoped arena) owns them until the arena is deinit'd. Parse failure
/// → `error.BadRequest`.
fn bindJsonInto(arena: *std.heap.ArenaAllocator, body: []const u8, ptr: anytype) !void {
    const T = @typeInfo(@TypeOf(ptr)).pointer.child;
    const parsed = std.json.parseFromSlice(T, arena.allocator(), body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch {
        return error.BadRequest;
    };
    defer parsed.deinit(); // arena free is a no-op; memory lives until arena.deinit
    ptr.* = parsed.value;
}

/// Construct a bindJson/bindQuery DTO with compile-time validation (ADR-017).
///
/// DTO fields need default values — missing request params/JSON keys keep the
/// default. A struct literal without defaults (`MyDto{}`) fails with an opaque
/// compiler error at the literal; `dto(MyDto)` names the offending field(s)
/// instead. Usage:
///
/// ```zig
/// var input = zfinal.dto(CreateTodoDto);
/// try ctx.bindJson(&input);
/// ```
pub fn dto(comptime T: type) T {
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            inline for (info.field_names, info.field_types, info.field_attrs) |fname, ftype, fattrs| {
                if (fattrs.defaultValue(ftype) == null) {
                    @compileError("DTO field '" ++ @typeName(T) ++ "." ++ fname ++
                        "' has no default value. bindJson/bindQuery DTOs need every field defaulted (e.g. `title: []const u8 = \"\"`) so missing request input keeps the default — or wrap zfinal.dto(" ++ @typeName(T) ++ ") to get this error naming the field.");
                }
            }
        },
        else => @compileError("zfinal.dto() expects a struct type, got " ++ @typeName(T)),
    }
    return T{};
}

test "bindJsonInto: parses struct, ignores unknown fields, keeps defaults" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const Input = struct {
        title: []const u8 = "",
        views: i64 = 0,
        tags: ?[]const u8 = null,
    };
    var input: Input = .{};
    try bindJsonInto(&arena, "{\"title\":\"hi\",\"views\":3,\"unknown\":true}", &input);
    try std.testing.expectEqualStrings("hi", input.title);
    try std.testing.expectEqual(@as(i64, 3), input.views);
    try std.testing.expect(input.tags == null); // missing optional keeps default
    // arena-owned string is readable after the helper returns
    try std.testing.expectEqualStrings("hi", input.title);
}

test "dto: comptime-validated DTO constructor accepts all-defaulted structs" {
    const Ok = struct {
        title: []const u8 = "",
        views: i64 = 0,
        tags: ?[]const u8 = null,
    };
    const v = comptime dto(Ok);
    try std.testing.expectEqualStrings("", v.title);
    try std.testing.expectEqual(@as(i64, 0), v.views);
    try std.testing.expect(v.tags == null);
}

test "bindJsonInto: malformed JSON → BadRequest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Input = struct { title: []const u8 = "" };
    var input: Input = .{};
    try std.testing.expectError(error.BadRequest, bindJsonInto(&arena, "{not json", &input));
}

test "context: ok() and created() response shortcuts" {
    const a = std.testing.allocator;
    // ok()
    {
        var cap: Context.CapturedResponse = .{ .allocator = a };
        defer cap.deinit();
        var ctx: Context = .{
            .req = undefined,
            .allocator = a,
            .attributes = .init(a),
            .response_cookies = .empty,
            .response_headers = .init(a),
            .capture = &cap,
            .compress_enabled = false,
        };
        defer {
            ctx.attributes.deinit();
            ctx.response_headers.deinit();
            ctx.response_cookies.deinit(a);
        }
        try ctx.ok(.{ .name = "x" });
        try std.testing.expectEqualStrings("{\"data\":{\"name\":\"x\"}}", cap.body.items);
        try std.testing.expectEqual(std.http.Status.ok, cap.status);
    }
    // created()
    {
        var cap: Context.CapturedResponse = .{ .allocator = a };
        defer cap.deinit();
        var ctx: Context = .{
            .req = undefined,
            .allocator = a,
            .attributes = .init(a),
            .response_cookies = .empty,
            .response_headers = .init(a),
            .capture = &cap,
            .compress_enabled = false,
        };
        defer {
            ctx.attributes.deinit();
            ctx.response_headers.deinit();
            ctx.response_cookies.deinit(a);
        }
        try ctx.created(@as(i64, 7));
        try std.testing.expectEqualStrings("{\"ok\":true,\"id\":7}", cap.body.items);
        try std.testing.expectEqual(std.http.Status.created, cap.status);
    }
}

test "parseJson: pure parse, no render on invalid input" {
    const a = std.testing.allocator;
    // A full struct literal, not `= undefined`: `parseJson` reads
    // `self.arena` to decide whether to create one, and an undefined
    // optional is whatever the stack happened to hold — on the Linux CI
    // it was a non-null garbage value, so the test used an uninitialised
    // ArenaAllocator and died with a General protection exception.
    var ctx: Context = .{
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
        if (ctx.arena) |*ar| ar.deinit();
    }

    const Dto = struct { name: []const u8, age: i32 };
    ctx.mock_body = "{\"name\":\"alice\",\"age\":30}";
    var input: Dto = .{ .name = "", .age = 0 };
    try std.testing.expect(try ctx.parseJson(&input));
    try std.testing.expectEqualStrings("alice", input.name);
    try std.testing.expectEqual(@as(i32, 30), input.age);
    try std.testing.expect(!ctx.response_started);

    // Malformed body → false, and NO error envelope is rendered.
    ctx.mock_body = "{not json";
    try std.testing.expect(!try ctx.parseJson(&input));
    try std.testing.expect(!ctx.response_started);
}

test "context: compressBody yields a complete gzip stream for a large body" {
    // Regression: the compressed output went into a fixed 16 KB buffer,
    // and a body that did not fit was served as a truncated gzip stream —
    // a body the client cannot decode at all. The output now grows with
    // the body, and what comes out decodes back to exactly the input.
    const a = std.testing.allocator;
    // `capture` keeps getHeader off the (undefined) request.
    var cap: Context.CapturedResponse = .{ .allocator = a };
    defer cap.deinit();
    var ctx: Context = .{
        .req = undefined,
        .allocator = a,
        .attributes = .init(a),
        .response_cookies = .empty,
        .response_headers = .init(a),
        .capture = &cap,
        .compress_enabled = true,
    };
    defer {
        ctx.attributes.deinit();
        ctx.response_headers.deinit();
        ctx.response_cookies.deinit(a);
        if (ctx.mock_headers) |*mh| mh.deinit();
    }
    try ctx.setMockHeader("Accept-Encoding", "gzip");

    // 64 KB — well past the old 16 KB ceiling.
    const body = try a.alloc(u8, 64 * 1024);
    defer a.free(body);
    @memset(body, 'a');

    const compressed = try ctx.compressBody(body);
    try std.testing.expect(compressed.is_compressed);
    defer a.free(compressed.data);
    try std.testing.expect(compressed.data.len < body.len);

    // The stream must decode back to the whole body.
    var in_stream = std.Io.Reader.fixed(compressed.data);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var decompressor = std.compress.flate.Decompress.init(&in_stream, .gzip, &window);
    const decoded = try decompressor.reader.allocRemaining(a, .unlimited);
    defer a.free(decoded);

    try std.testing.expectEqual(body.len, decoded.len);
    try std.testing.expectEqualSlices(u8, body, decoded);
}

test "context: compressBody leaves the body alone when the client does not accept gzip" {
    const a = std.testing.allocator;
    // `capture` keeps getHeader off the (undefined) request.
    var cap: Context.CapturedResponse = .{ .allocator = a };
    defer cap.deinit();
    var ctx: Context = .{
        .req = undefined,
        .allocator = a,
        .attributes = .init(a),
        .response_cookies = .empty,
        .response_headers = .init(a),
        .capture = &cap,
        .compress_enabled = true,
    };
    defer {
        ctx.attributes.deinit();
        ctx.response_headers.deinit();
        ctx.response_cookies.deinit(a);
    }

    const body = try a.alloc(u8, 4096);
    defer a.free(body);
    @memset(body, 'a');

    const compressed = try ctx.compressBody(body);
    try std.testing.expect(!compressed.is_compressed);
    try std.testing.expectEqualSlices(u8, body, compressed.data);
}

test "context: compressBody serves the original body when compression does not pay off" {
    // Random bytes do not compress: the gzip wrapper would only make the
    // response bigger, and the client would pay the decode cost for
    // nothing.
    const a = std.testing.allocator;
    // `capture` keeps getHeader off the (undefined) request.
    var cap: Context.CapturedResponse = .{ .allocator = a };
    defer cap.deinit();
    var ctx: Context = .{
        .req = undefined,
        .allocator = a,
        .attributes = .init(a),
        .response_cookies = .empty,
        .response_headers = .init(a),
        .capture = &cap,
        .compress_enabled = true,
    };
    defer {
        ctx.attributes.deinit();
        ctx.response_headers.deinit();
        ctx.response_cookies.deinit(a);
        if (ctx.mock_headers) |*mh| mh.deinit();
    }
    try ctx.setMockHeader("Accept-Encoding", "gzip");

    const body = try a.alloc(u8, 4096);
    defer a.free(body);
    var prng = std.Random.DefaultPrng.init(42);
    prng.random().bytes(body);

    const compressed = try ctx.compressBody(body);
    try std.testing.expect(!compressed.is_compressed);
    try std.testing.expectEqualSlices(u8, body, compressed.data);
}

test "context: compressBody skips bodies below compress_min_bytes" {
    const a = std.testing.allocator;
    var cap: Context.CapturedResponse = .{ .allocator = a };
    defer cap.deinit();
    var ctx: Context = .{
        .req = undefined,
        .allocator = a,
        .attributes = .init(a),
        .response_cookies = .empty,
        .response_headers = .init(a),
        .capture = &cap,
        .compress_enabled = true,
        .compress_min_bytes = 4096,
    };
    defer {
        ctx.attributes.deinit();
        ctx.response_headers.deinit();
        ctx.response_cookies.deinit(a);
        if (ctx.mock_headers) |*mh| mh.deinit();
    }
    try ctx.setMockHeader("Accept-Encoding", "gzip");

    const body = try a.alloc(u8, 1024);
    defer a.free(body);
    @memset(body, 'x');

    const compressed = try ctx.compressBody(body);
    try std.testing.expect(!compressed.is_compressed);
    try std.testing.expectEqualSlices(u8, body, compressed.data);
}
