const std = @import("std");

/// 正则表达式工具类（简化版）
pub const RegexKit = struct {
    /// 检查是否匹配模式（简单通配符，迭代实现避免 ReDoS 与递归栈溢出）
    pub fn match(pattern: []const u8, text: []const u8) bool {
        var p: usize = 0;
        var t: usize = 0;
        var star_p: ?usize = null;
        var star_t: usize = 0;

        while (t < text.len) {
            if (p < pattern.len and (pattern[p] == '?' or pattern[p] == text[t])) {
                p += 1;
                t += 1;
            } else if (p < pattern.len and pattern[p] == '*') {
                star_p = p;
                star_t = t;
                p += 1;
            } else if (star_p) |sp| {
                p = sp + 1;
                star_t += 1;
                t = star_t;
            } else {
                return false;
            }
        }
        while (p < pattern.len and pattern[p] == '*') : (p += 1) {}
        return p == pattern.len;
    }

    /// 提取所有数字
    pub fn extractNumbers(_allocator: std.mem.Allocator, text: []const u8) ![]i64 {
        var result = std.ArrayList(i64).empty;
        defer result.deinit(_allocator);

        var i: usize = 0;
        while (i < text.len) {
            if (std.ascii.isDigit(text[i]) or (text[i] == '-' and i + 1 < text.len and std.ascii.isDigit(text[i + 1]))) {
                var j = i + 1;
                while (j < text.len and std.ascii.isDigit(text[j])) : (j += 1) {}

                const num_str = text[i..j];
                const num = try std.fmt.parseInt(i64, num_str, 10);
                try result.append(_allocator, num);

                i = j;
            } else {
                i += 1;
            }
        }

        return result.toOwnedSlice(_allocator);
    }

    /// 检查是否是邮箱格式
    pub fn isEmail(email: []const u8) bool {
        const at_pos = std.mem.indexOf(u8, email, "@") orelse return false;
        const dot_pos = std.mem.lastIndexOf(u8, email, ".") orelse return false;

        return at_pos > 0 and dot_pos > at_pos + 1 and dot_pos < email.len - 1;
    }

    /// 检查是否是 URL 格式
    pub fn isUrl(url: []const u8) bool {
        return std.mem.startsWith(u8, url, "http://") or
            std.mem.startsWith(u8, url, "https://") or
            std.mem.startsWith(u8, url, "ftp://");
    }
};

test "RegexKit match" {
    try std.testing.expect(RegexKit.match("hello", "hello"));
    try std.testing.expect(RegexKit.match("h?llo", "hello"));
    try std.testing.expect(RegexKit.match("h*o", "hello"));
    try std.testing.expect(!RegexKit.match("hello", "world"));
    // ReDoS-prone multi-wildcard mismatch must finish in linear/polynomial time.
    try std.testing.expect(!RegexKit.match("*a*a*a*a*a*a*a*a*a*a*b", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));
}

test "RegexKit isEmail" {
    try std.testing.expect(RegexKit.isEmail("test@example.com"));
    try std.testing.expect(!RegexKit.isEmail("invalid.email"));
}
