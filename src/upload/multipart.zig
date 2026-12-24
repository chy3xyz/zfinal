const std = @import("std");

/// 上传的文件
pub const UploadFile = struct {
    field_name: []const u8,
    filename: []const u8,
    content_type: []const u8,
    size: usize,
    data: []const u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *UploadFile) void {
        self.allocator.free(self.field_name);
        self.allocator.free(self.filename);
        self.allocator.free(self.content_type);
        self.allocator.free(self.data);
    }

    /// 保存文件到指定路径
    pub fn saveTo(self: *UploadFile, path: []const u8) !void {
        const io = @import("../io_instance.zig").io;
        const file = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, self.data);
    }

    /// 保存文件到目录，使用安全文件名（去除路径分量）
    pub fn saveToDir(self: *UploadFile, dir: []const u8) !void {
        // 拒绝 NUL 字节和 Windows 反斜杠（POSIX 上 basename 不会剥离 `\`）
        if (std.mem.indexOfAny(u8, self.filename, &.{ 0, '\\' }) != null) {
            return error.InvalidFilename;
        }
        // 提取安全文件名：只取最后的路径分量，防止路径遍历
        const safe_name = std.Io.Dir.path.basename(self.filename);
        if (safe_name.len == 0 or std.mem.eql(u8, safe_name, ".") or std.mem.eql(u8, safe_name, "..")) {
            return error.InvalidFilename;
        }

        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir, safe_name });
        try self.saveTo(path);
    }
};

/// Multipart 表单解析器
pub const MultipartParser = struct {
    allocator: std.mem.Allocator,
    boundary: []const u8,

    pub fn init(allocator: std.mem.Allocator, content_type: []const u8) !MultipartParser {
        // 从 Content-Type 中按 RFC 2046 提取 boundary（大小写不敏感，支持引号与后续参数）
        // 例如: `multipart/form-data; boundary="----WebKitFormBoundary..."; charset=utf-8`
        const boundary = extractBoundary(content_type) orelse return error.NoBoundary;
        if (boundary.len == 0 or boundary.len > 256) return error.NoBoundary;

        return MultipartParser{
            .allocator = allocator,
            .boundary = boundary,
        };
    }

    fn extractBoundary(content_type: []const u8) ?[]const u8 {
        var parts = std.mem.splitScalar(u8, content_type, ';');
        while (parts.next()) |raw_part| {
            const part = std.mem.trim(u8, raw_part, " \t");
            const eq = std.mem.indexOfScalar(u8, part, '=') orelse continue;
            const key = std.mem.trim(u8, part[0..eq], " \t");
            if (!std.ascii.eqlIgnoreCase(key, "boundary")) continue;
            var val = std.mem.trim(u8, part[eq + 1 ..], " \t");
            if (val.len >= 2 and val[0] == '"' and val[val.len - 1] == '"') {
                val = val[1 .. val.len - 1];
            }
            if (val.len == 0) return null;
            return val;
        }
        return null;
    }

    /// 解析 multipart 数据
    pub fn parse(self: *MultipartParser, body: []const u8) !std.ArrayList(UploadFile) {
        var files = std.ArrayList(UploadFile).empty;
        errdefer {
            for (files.items) |*file| {
                file.deinit();
            }
            files.deinit(self.allocator);
        }

        // 构建完整的 boundary 标记
        var boundary_buf: [512]u8 = undefined;
        const full_boundary = try std.fmt.bufPrint(&boundary_buf, "--{s}", .{self.boundary});

        var pos: usize = 0;

        while (pos < body.len) {
            // 查找下一个 boundary
            const boundary_pos = std.mem.indexOf(u8, body[pos..], full_boundary) orelse break;
            pos += boundary_pos + full_boundary.len;

            // 检查是否是结束 boundary
            if (std.mem.startsWith(u8, body[pos..], "--")) break;

            // 跳过 CRLF
            if (pos + 2 <= body.len and body[pos] == '\r' and body[pos + 1] == '\n') {
                pos += 2;
            }

            // 解析 headers
            const headers_end = std.mem.indexOf(u8, body[pos..], "\r\n\r\n") orelse continue;
            const headers = body[pos .. pos + headers_end];
            pos += headers_end + 4; // 跳过 \r\n\r\n

            // 查找内容结束位置（下一个 boundary 之前）。找不到说明请求被截断：
            // 直接报错，而不是把剩余字节当成该 part 的内容。
            const next_boundary_pos = std.mem.indexOf(u8, body[pos..], full_boundary) orelse
                return error.InvalidMultipart;
            const next_boundary_abs = pos + next_boundary_pos;
            var content_end = next_boundary_abs;

            // 去除尾部的 \r\n（仅在属于本 part 内容区间内时剥离，避免回退到 pos 之前触发切片 panic）
            if (content_end >= pos + 2 and body[content_end - 2] == '\r' and body[content_end - 1] == '\n') {
                content_end -= 2;
            }

            const content = body[pos..content_end];

            // 解析 headers 获取文件信息
            if (try self.parseFilePart(headers, content)) |parsed_file| {
                var file = parsed_file;
                errdefer file.deinit();
                try files.append(self.allocator, file);
            }

            pos = next_boundary_abs;
        }

        return files;
    }

    fn parseFilePart(self: *MultipartParser, headers: []const u8, content: []const u8) !?UploadFile {
        var field_name: ?[]const u8 = null;
        var filename: ?[]const u8 = null;
        var content_type: []const u8 = "application/octet-stream";

        // 解析 Content-Disposition / Content-Type（MIME 头名大小写不敏感）
        var lines = std.mem.splitScalar(u8, headers, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
            const colon = std.mem.indexOfScalar(u8, trimmed, ':') orelse continue;
            const hdr_name = std.mem.trim(u8, trimmed[0..colon], " \t");
            const hdr_val = std.mem.trim(u8, trimmed[colon + 1 ..], &std.ascii.whitespace);

            if (std.ascii.eqlIgnoreCase(hdr_name, "Content-Disposition")) {
                // 提取 name 和 filename
                if (std.mem.indexOf(u8, hdr_val, "name=\"")) |name_start| {
                    const name_begin = name_start + 6;
                    const name_end = std.mem.indexOfScalarPos(u8, hdr_val, name_begin, '"') orelse continue;
                    field_name = hdr_val[name_begin..name_end];
                }

                if (std.mem.indexOf(u8, hdr_val, "filename=\"")) |filename_start| {
                    const filename_begin = filename_start + 10;
                    const filename_end = std.mem.indexOfScalarPos(u8, hdr_val, filename_begin, '"') orelse continue;
                    filename = hdr_val[filename_begin..filename_end];
                }
            } else if (std.ascii.eqlIgnoreCase(hdr_name, "Content-Type")) {
                content_type = hdr_val;
            }
        }

        // 只处理有 filename 的部分（文件上传）
        if (filename == null) return null;

        const field_copy = try self.allocator.dupe(u8, field_name orelse "file");
        errdefer self.allocator.free(field_copy);
        const filename_copy = try self.allocator.dupe(u8, filename.?);
        errdefer self.allocator.free(filename_copy);
        const ct_copy = try self.allocator.dupe(u8, content_type);
        errdefer self.allocator.free(ct_copy);
        const data_copy = try self.allocator.dupe(u8, content);
        errdefer self.allocator.free(data_copy);

        return UploadFile{
            .field_name = field_copy,
            .filename = filename_copy,
            .content_type = ct_copy,
            .size = content.len,
            .data = data_copy,
            .allocator = self.allocator,
        };
    }
};

test "multipart parsing" {
    const allocator = std.testing.allocator;

    const content_type = "multipart/form-data; boundary=----WebKitFormBoundary7MA4YWxkTrZu0gW";
    const body =
        "------WebKitFormBoundary7MA4YWxkTrZu0gW\r\n" ++
        "Content-Disposition: form-data; name=\"file\"; filename=\"test.txt\"\r\n" ++
        "Content-Type: text/plain\r\n" ++
        "\r\n" ++
        "Hello, World!\r\n" ++
        "------WebKitFormBoundary7MA4YWxkTrZu0gW--";

    var parser = try MultipartParser.init(allocator, content_type);
    var files = try parser.parse(body);
    defer {
        for (files.items) |*file| {
            file.deinit();
        }
        files.deinit(allocator);
    }

    try std.testing.expectEqual(@as(usize, 1), files.items.len);
    try std.testing.expectEqualStrings("test.txt", files.items[0].filename);
    try std.testing.expectEqualStrings("Hello, World!", files.items[0].data);
}

test "multipart: truncated body without a closing boundary errors" {
    const allocator = std.testing.allocator;
    const content_type = "multipart/form-data; boundary=----X";
    const body =
        "------X\r\n" ++
        "Content-Disposition: form-data; name=\"file\"; filename=\"a.txt\"\r\n" ++
        "Content-Type: text/plain\r\n" ++
        "\r\n" ++
        "Hello"; // no terminating --boundary--

    var parser = try MultipartParser.init(allocator, content_type);
    // Must reject instead of silently treating the remaining bytes as content.
    try std.testing.expectError(error.InvalidMultipart, parser.parse(body));
}

test "multipart: empty part without trailing CRLF does not panic and quoted boundary works" {
    const allocator = std.testing.allocator;
    const content_type = "multipart/form-data; boundary=\"----Q\"; charset=utf-8";
    const body =
        "------Q\r\n" ++
        "content-disposition: form-data; name=\"file\"; filename=\"empty.txt\"\r\n" ++
        "content-type: text/plain\r\n" ++
        "\r\n" ++
        "------Q--";

    var parser = try MultipartParser.init(allocator, content_type);
    var files = try parser.parse(body);
    defer {
        for (files.items) |*file| file.deinit();
        files.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 1), files.items.len);
    try std.testing.expectEqualStrings("empty.txt", files.items[0].filename);
    try std.testing.expectEqualStrings("", files.items[0].data);

    // Reject empty boundary
    try std.testing.expectError(error.NoBoundary, MultipartParser.init(allocator, "multipart/form-data; boundary="));
}

test "multipart: randomized inputs never crash, leak, or loop forever" {
    const allocator = std.testing.allocator;
    const content_type = "multipart/form-data; boundary=----X";
    var prng = std.Random.DefaultPrng.init(0xC0FFEE);
    const rand = prng.random();

    var buf: [512]u8 = undefined;
    var i: usize = 0;
    while (i < 600) : (i += 1) {
        // Half the inputs are raw noise, half are a real boundary prefix with
        // random payload — the second shape exercises the part parser too.
        const noise = i % 2 == 0;
        const len: usize = rand.intRangeAtMost(usize, 0, buf.len);
        rand.bytes(buf[0..len]);
        if (!noise and len >= 10) {
            const prefix = "------X\r\n";
            @memcpy(buf[0..prefix.len], prefix);
        }

        var parser = MultipartParser.init(allocator, content_type) catch continue;
        var files = parser.parse(buf[0..len]) catch |err| switch (err) {
            error.InvalidMultipart => continue,
            else => return err,
        };
        // The testing allocator fails the test on any leak here.
        for (files.items) |*file| file.deinit();
        files.deinit(allocator);
    }
}
