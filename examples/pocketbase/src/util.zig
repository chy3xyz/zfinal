const std = @import("std");

/// Strict SQL identifier whitelist: 1..64 chars, [A-Za-z_][A-Za-z0-9_]*.
///
/// Dynamic table/column names cannot be bound as query parameters, so they must
/// be validated before interpolation. This is the only place the example allows
/// caller-controlled identifiers into SQL text.
pub fn isValidIdentifier(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    const first = name[0];
    if (!(isAlpha(first) or first == '_')) return false;
    for (name[1..]) |c| {
        if (!(isAlnum(c) or c == '_')) return false;
    }
    return true;
}

/// User-facing collection name whitelist: must be a valid identifier and MUST
/// NOT target internal system tables (`_admins`, `_api_tokens`, `_collections`, `sqlite_*`).
pub fn isValidCollectionName(name: []const u8) bool {
    if (!isValidIdentifier(name)) return false;
    if (name[0] == '_') return false;
    if (name.len >= 7 and std.ascii.eqlIgnoreCase(name[0..7], "sqlite_")) return false;
    return true;
}

/// Append HTML-escaped text to `out` (prevents Stored XSS in admin templates).
pub fn appendHtmlEscaped(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '&' => try out.appendSlice(allocator, "&amp;"),
            '<' => try out.appendSlice(allocator, "&lt;"),
            '>' => try out.appendSlice(allocator, "&gt;"),
            '"' => try out.appendSlice(allocator, "&quot;"),
            '\'' => try out.appendSlice(allocator, "&#x27;"),
            else => try out.append(allocator, c),
        }
    }
}

/// Append JSON-escaped string body (no surrounding quotes) to `out`.
pub fn appendJsonEscaped(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            0x08 => try out.appendSlice(allocator, "\\b"),
            0x0C => try out.appendSlice(allocator, "\\f"),
            else => if (c < 0x20) {
                var buf: [6]u8 = undefined;
                const esc = std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{c}) catch unreachable;
                try out.appendSlice(allocator, esc);
            } else {
                try out.append(allocator, c);
            },
        }
    }
}

fn isAlpha(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
}

fn isAlnum(c: u8) bool {
    return isAlpha(c) or (c >= '0' and c <= '9');
}

test "isValidIdentifier" {
    try std.testing.expect(isValidIdentifier("posts"));
    try std.testing.expect(isValidIdentifier("_admins"));
    try std.testing.expect(isValidIdentifier("user_2fa"));
    try std.testing.expect(!isValidIdentifier(""));
    try std.testing.expect(!isValidIdentifier("1posts"));
    try std.testing.expect(!isValidIdentifier("a'b"));
    try std.testing.expect(!isValidIdentifier("a;b"));
    try std.testing.expect(!isValidIdentifier("a b"));

    try std.testing.expect(isValidCollectionName("posts"));
    try std.testing.expect(!isValidCollectionName("_admins"));
    try std.testing.expect(!isValidCollectionName("_api_tokens"));
    try std.testing.expect(!isValidCollectionName("sqlite_master"));
}
