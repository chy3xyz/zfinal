//! StaticAdmin — single-binary admin UI deployment.
//!
//! Embeds the generated admin HTML files (zf admin output) into the
//! binary at compile time via @embedFile, producing a single static
//! binary that runs anywhere — no config files, no CDN, no external
//! HTTP dependencies.
//!
//! ## Build
//!
//! 1. Generate the admin HTML:
//!    zf admin schema.sql --out public/
//!
//! 2. Add to your build.zig:
//!    const exe_mod = ...
//!    exe_mod.addAnonymousImport("admin_public_root", .{
//!        .root_source_file = .{ .cwd_relative = "public" },
//!    });
//!    Or just use @embedFile directly from your main.zig.
//!
//! 3. In your main.zig:
//!    const admin = zfinal.StaticAdmin(.{ .users = @embedFile("public/users/admin.html"), ... });
//!    try app.get("/users", admin.serve("users"));
//!
//! 4. zig build -Doptimize=ReleaseSafe → one binary, 5–8 MB with SQLite.

const std = @import("std");
const Context = @import("context.zig").Context;

/// Types for compile-time admin configuration.
pub const AdminTable = struct {
    name: []const u8,
    html: []const u8, // @embedFile("public/users/admin.html")
};

/// Generic static file server for embedded content.
/// Usage:
///   const f = zfinal.StaticFile{ .content = @embedFile("path") };
///   try app.get("/path", f.handler());
///
/// Supports HTTP `ETag` + `If-None-Match` for client-side caching:
/// when the client sends `If-None-Match: <etag>` and it matches the
/// file's etag, the handler responds with 304 (Not Modified) and no
/// body — saving ~100% of the response bandwidth for repeat visits.
pub const StaticFile = struct {
    content: []const u8,
    mime: []const u8 = "text/html; charset=utf-8",
    /// Optional explicit ETag (e.g. "v1.2.3"). If null, derived from
    /// a hash of `content` at handler-creation time.
    etag: ?[]const u8 = null,

    /// Compute a weak ETag from sampled bytes + content length (FNV-1a 64-bit).
    /// Format is `W/"<16 hex>"` = 20 bytes.
    pub fn computeEtag(content: []const u8) [20]u8 {
        var hash: u64 = 0xcbf29ce484222325; // FNV-1a offset basis
        const step = if (content.len > 64) content.len / 32 else 1;
        var i: usize = 0;
        while (i < content.len) : (i += step) {
            hash ^= @as(u64, content[i]);
            hash = hash *% 0x100000001b3;
        }
        // Mix length in so different-size identical-prefix contents differ.
        hash ^= @as(u64, content.len);
        hash = hash *% 0x100000001b3;
        var buf: [20]u8 = undefined;
        _ = std.fmt.bufPrint(&buf, "W/\"{x:0>16}\"", .{hash}) catch unreachable;
        return buf;
    }

    pub fn handler(comptime self: StaticFile) *const fn (*Context) anyerror!void {
        return struct {
            fn h(ctx: *Context) !void {
                var etag_buf: [20]u8 = undefined;
                const etag_slice: []const u8 = if (self.etag) |e| e else blk: {
                    etag_buf = StaticFile.computeEtag(self.content);
                    break :blk &etag_buf;
                };
                try ctx.setHeader("ETag", etag_slice);
                if (ctx.getHeader("If-None-Match")) |inm| {
                    if (std.mem.eql(u8, inm, etag_slice) or
                        std.mem.eql(u8, inm, "*"))
                    {
                        ctx.res_status = .not_modified;
                        return;
                    }
                }
                try ctx.setHeader("Content-Type", self.mime);
                try ctx.renderText(self.content);
            }
        }.h;
    }
};

/// Build a map of table name → admin HTML content.
/// Takes a tuple of AdminTable.
pub fn Map(comptime tables: anytype) type {
    return struct {
        /// Serve the admin HTML for a specific table.
        pub fn serve(comptime name: []const u8) *const fn (*Context) anyerror!void {
            return struct {
                fn h(ctx: *Context) !void {
                    inline for (tables) |entry| {
                        if (std.mem.eql(u8, entry.name, name)) {
                            try ctx.renderHtml(entry.html);
                            return;
                        }
                    }
                    ctx.res_status = .not_found;
                    try ctx.renderJson(.{ .@"error" = "table not found" });
                }
            }.h;
        }
    };
}

/// Convenience: generate the Map from a pre-defined table list at comptime.
pub fn initMap(comptime table_names: []const []const u8, comptime admin_html_dir: []const u8) type {
    // Cannot do dynamic file I/O at comptime in Zig 0.17.
    // Instead, user calls @embedFile manually per table and uses Map directly.
    _ = table_names;
    _ = admin_html_dir;
    @compileError("Use StaticAdmin.Map with explicit @embedFile per table, e.g. \n  const admin = StaticAdmin.Map(&.{\n    .{.name = \"users\", .html = @embedFile(\"public/users/admin.html\")},\n    ...\n  });");
}

/// Serve a public/index.html style landing page from embedded content.
pub fn serveIndex(comptime html: []const u8) *const fn (*Context) anyerror!void {
    return struct {
        fn h(ctx: *Context) !void {
            try ctx.renderHtml(html);
        }
    }.h;
}

test "StaticFile computeEtag produces valid 20-byte weak ETag and handler compiles" {
    const etag = StaticFile.computeEtag("<h1>Hello</h1>");
    try std.testing.expectEqual(@as(usize, 20), etag.len);
    try std.testing.expect(std.mem.startsWith(u8, &etag, "W/\""));
    try std.testing.expectEqual(@as(u8, '"'), etag[19]);
    for (etag[3..19]) |c| {
        try std.testing.expect(std.ascii.isHex(c));
    }

    const sf = StaticFile{ .content = "body{color:red}", .mime = "text/css" };
    const Router = @import("router.zig").Router;
    const oneshot = @import("oneshot.zig");
    var router = Router.init(std.testing.allocator);
    defer router.deinit();
    try router.addWithMethod("/app.css", .GET, sf.handler());
    try router.seal();

    var res = try oneshot.capture(std.testing.allocator, &router, .GET, "/app.css", .{});
    defer res.deinit();
    try std.testing.expectEqual(@as(u16, 200), res.status);
    try std.testing.expectEqualStrings("body{color:red}", res.body);
}
