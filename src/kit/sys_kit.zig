const std = @import("std");
const builtin = @import("builtin");
const io_instance = @import("../io_instance.zig");

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

/// 系统工具类
pub const SysKit = struct {
    /// 获取环境变量
    pub fn getEnv(allocator: std.mem.Allocator, key: []const u8) !?[]const u8 {
        if (key.len == 0 or std.mem.indexOfScalar(u8, key, 0) != null) return null;
        const key_z = try allocator.allocSentinel(u8, key.len, 0);
        defer allocator.free(key_z);
        @memcpy(key_z, key);

        const raw = std.c.getenv(key_z.ptr) orelse return null;
        return try allocator.dupe(u8, std.mem.span(raw));
    }

    /// 设置环境变量
    pub fn setEnv(key: []const u8, value: []const u8) !void {
        var key_buf: [256]u8 = undefined;
        var value_buf: [1024]u8 = undefined;

        if (key.len == 0 or key.len >= key_buf.len or std.mem.indexOfAny(u8, key, &.{ 0, '=' }) != null) {
            return error.InvalidEnvKey;
        }
        if (value.len >= value_buf.len or std.mem.indexOfScalar(u8, value, 0) != null) {
            return error.InvalidEnvValue;
        }

        @memcpy(key_buf[0..key.len], key);
        key_buf[key.len] = 0;
        @memcpy(value_buf[0..value.len], value);
        value_buf[value.len] = 0;

        if (setenv(@ptrCast(&key_buf), @ptrCast(&value_buf), 1) != 0) {
            return error.SetEnvFailed;
        }
    }

    /// 获取当前工作目录
    pub fn getCwd(allocator: std.mem.Allocator) ![]const u8 {
        const real = try std.Io.Dir.cwd().realPathFileAlloc(io_instance.io, ".", allocator);
        defer allocator.free(real);
        return try allocator.dupe(u8, real);
    }

    /// 获取主机名
    pub fn getHostname(allocator: std.mem.Allocator) ![]const u8 {
        var buf: [256]u8 = undefined;
        if (std.c.gethostname(&buf, buf.len - 1) != 0) {
            return error.GetHostnameFailed;
        }
        buf[buf.len - 1] = 0;
        return try allocator.dupe(u8, std.mem.sliceTo(&buf, 0));
    }

    /// 获取用户名
    pub fn getUsername(allocator: std.mem.Allocator) !?[]const u8 {
        return try getEnv(allocator, "USER");
    }

    /// 获取系统信息
    pub fn getSystemInfo() SystemInfo {
        return SystemInfo{
            .os = @tagName(builtin.os.tag),
            .arch = @tagName(builtin.cpu.arch),
        };
    }

    pub const SystemInfo = struct {
        os: []const u8,
        arch: []const u8,
    };

    /// 执行命令并返回标准输出
    pub fn exec(allocator: std.mem.Allocator, argv: []const []const u8) ![]const u8 {
        const res = try std.process.run(allocator, io_instance.io, .{
            .argv = argv,
            .stdout_limit = .limited(10 * 1024 * 1024),
        });
        allocator.free(res.stderr);
        return res.stdout;
    }
};

test "SysKit getSystemInfo" {
    const info = SysKit.getSystemInfo();
    try std.testing.expect(info.os.len > 0);
    try std.testing.expect(info.arch.len > 0);
}

test "SysKit env, cwd, hostname and exec" {
    const allocator = std.testing.allocator;

    try SysKit.setEnv("ZFINAL_TEST_SYSKIT_KEY", "hello_17");
    const got = (try SysKit.getEnv(allocator, "ZFINAL_TEST_SYSKIT_KEY")).?;
    defer allocator.free(got);
    try std.testing.expectEqualStrings("hello_17", got);

    const long_key: [256]u8 = @splat('A');
    try std.testing.expectError(error.InvalidEnvKey, SysKit.setEnv("BAD=KEY", "v"));
    try std.testing.expectError(error.InvalidEnvKey, SysKit.setEnv(&long_key, "v"));

    const cwd = try SysKit.getCwd(allocator);
    defer allocator.free(cwd);
    try std.testing.expect(cwd.len > 0);

    const host = try SysKit.getHostname(allocator);
    defer allocator.free(host);
    try std.testing.expect(host.len > 0);

    const out = try SysKit.exec(allocator, &.{ "echo", "zfinal-ok" });
    defer allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "zfinal-ok") != null);
}
