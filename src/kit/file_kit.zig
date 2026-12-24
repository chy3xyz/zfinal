const std = @import("std");
const io_instance = @import("../io_instance.zig");

/// 文件工具类
pub const FileKit = struct {
    /// Validate that `path` does not escape `base_dir` via path traversal or sibling-prefix bypass.
    /// Resolves both `base_dir` and the combined path and enforces a directory separator boundary.
    pub fn validatePath(allocator: std.mem.Allocator, base_dir: []const u8, path: []const u8) ![]const u8 {
        if (path.len == 0 or std.mem.indexOfAny(u8, path, &.{ 0, '\\' }) != null) {
            return error.PathTraversal;
        }
        const norm_base = try std.Io.Dir.path.resolve(allocator, &.{base_dir});
        defer allocator.free(norm_base);
        const resolved = try std.Io.Dir.path.resolve(allocator, &.{ norm_base, path });
        errdefer allocator.free(resolved);
        const within = std.mem.startsWith(u8, resolved, norm_base) and
            resolved.len > norm_base.len and
            ((norm_base.len > 0 and norm_base[norm_base.len - 1] == '/') or resolved[norm_base.len] == '/');
        if (!within) return error.PathTraversal;
        return resolved;
    }

    /// 读取整个文件 (relative to cwd)
    pub fn readFile(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
        const file = try std.Io.Dir.cwd().openFile(io_instance.io, path, .{});
        defer file.close(io_instance.io);

        const stat = try file.stat(io_instance.io);
        const buf = try allocator.alloc(u8, @as(usize, @intCast(stat.size)));
        errdefer allocator.free(buf);

        const bytes_read = try std.Io.File.readPositionalAll(file, io_instance.io, buf, 0);
        if (bytes_read == buf.len) return buf;
        return try allocator.realloc(buf, bytes_read);
    }

    /// 写入文件
    pub fn writeFile(path: []const u8, content: []const u8) !void {
        const file = try std.Io.Dir.cwd().createFile(io_instance.io, path, .{});
        defer file.close(io_instance.io);

        try std.Io.File.writeStreamingAll(file, io_instance.io, content);
    }

    /// 追加到文件
    pub fn appendFile(path: []const u8, content: []const u8) !void {
        const file = try std.Io.Dir.cwd().createFile(io_instance.io, path, .{ .truncate = false });
        defer file.close(io_instance.io);

        const st = try file.stat(io_instance.io);
        try file.writePositionalAll(io_instance.io, content, st.size);
    }

    /// 复制文件
    pub fn copyFile(src: []const u8, dest: []const u8) !void {
        try std.Io.Dir.cwd().copyFile(src, std.Io.Dir.cwd(), dest, io_instance.io, .{});
    }

    /// 删除文件
    pub fn deleteFile(path: []const u8) !void {
        try std.Io.Dir.cwd().deleteFile(io_instance.io, path);
    }

    /// 创建目录
    pub fn mkdir(path: []const u8) !void {
        try std.Io.Dir.cwd().createDirPath(io_instance.io, path);
    }

    /// 删除目录
    pub fn rmdir(path: []const u8) !void {
        try std.Io.Dir.cwd().deleteTree(io_instance.io, path);
    }

    /// 列出目录内容
    pub fn listDir(allocator: std.mem.Allocator, path: []const u8) ![][]const u8 {
        var dir = try std.Io.Dir.cwd().openDir(io_instance.io, path, .{ .iterate = true });
        defer dir.close(io_instance.io);

        var result = std.ArrayList([]const u8).empty;
        errdefer {
            for (result.items) |name| allocator.free(name);
            result.deinit(allocator);
        }

        var it = dir.iterate();
        while (try it.next(io_instance.io)) |entry| {
            const name_copy = try allocator.dupe(u8, entry.name);
            errdefer allocator.free(name_copy);
            try result.append(allocator, name_copy);
        }

        return result.toOwnedSlice(allocator);
    }

    /// 获取文件大小
    pub fn fileSize(path: []const u8) !u64 {
        const stat = try std.Io.Dir.cwd().statFile(io_instance.io, path, .{});
        return stat.size;
    }
};

test "FileKit read and write" {
    const allocator = std.testing.allocator;

    const test_dir = ".tmp_filekit_test";
    const test_file = ".tmp_filekit_test/a.txt";
    const copy_file = ".tmp_filekit_test/b.txt";
    const content = "Hello, FileKit!";

    try FileKit.mkdir(test_dir);
    defer FileKit.rmdir(test_dir) catch {};

    try FileKit.writeFile(test_file, content);
    try FileKit.appendFile(test_file, "!");
    try std.testing.expectEqual(@as(u64, content.len + 1), try FileKit.fileSize(test_file));

    try FileKit.copyFile(test_file, copy_file);

    const read_content = try FileKit.readFile(allocator, copy_file);
    defer allocator.free(read_content);
    try std.testing.expectEqualStrings("Hello, FileKit!!", read_content);

    const entries = try FileKit.listDir(allocator, test_dir);
    defer {
        for (entries) |e| allocator.free(e);
        allocator.free(entries);
    }
    try std.testing.expectEqual(@as(usize, 2), entries.len);
}

test "FileKit validatePath blocks traversal and sibling prefix bypass" {
    const allocator = std.testing.allocator;

    const ok = try FileKit.validatePath(allocator, "/tmp/uploads", "sub/file.txt");
    defer allocator.free(ok);
    try std.testing.expectEqualStrings("/tmp/uploads/sub/file.txt", ok);

    try std.testing.expectError(error.PathTraversal, FileKit.validatePath(allocator, "/tmp/uploads", "../uploads_secret/key.pem"));
    try std.testing.expectError(error.PathTraversal, FileKit.validatePath(allocator, "/tmp/uploads", "../etc/passwd"));
    try std.testing.expectError(error.PathTraversal, FileKit.validatePath(allocator, "/tmp/uploads", "."));
    try std.testing.expectError(error.PathTraversal, FileKit.validatePath(allocator, "/tmp/uploads", "a\\b"));
    try std.testing.expectError(error.PathTraversal, FileKit.validatePath(allocator, "/tmp/uploads", "a\x00b"));
}
