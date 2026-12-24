const std = @import("std");
const TimeKit = @import("./time_kit.zig").TimeKit;
const io_instance = @import("../io_instance.zig");

/// 缓存工具类（线程安全的简单内存缓存）
pub const CacheKit = struct {
    const CacheEntry = struct {
        value: []const u8,
        expires_at: i64,
        allocator: std.mem.Allocator,

        pub fn deinit(self: *CacheEntry) void {
            self.allocator.free(self.value);
        }

        pub fn isExpired(self: *const CacheEntry) bool {
            return TimeKit.now() > self.expires_at;
        }
    };

    cache: std.StringHashMap(CacheEntry),
    mutex: std.Io.Mutex = .init,
    allocator: std.mem.Allocator,
    default_ttl: i64 = 300, // 5 分钟

    pub fn init(allocator: std.mem.Allocator) CacheKit {
        return CacheKit{
            .cache = std.StringHashMap(CacheEntry).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *CacheKit) void {
        var it = self.cache.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit();
        }
        self.cache.deinit();
    }

    /// 设置缓存
    pub fn set(self: *CacheKit, key: []const u8, value: []const u8, ttl: ?i64) !void {
        self.mutex.lockUncancelable(io_instance.io);
        defer self.mutex.unlock(io_instance.io);

        const expires_at = TimeKit.now() +| (ttl orelse self.default_ttl);
        const val_copy = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(val_copy);

        if (self.cache.getPtr(key)) |existing| {
            existing.deinit();
            existing.* = .{
                .value = val_copy,
                .expires_at = expires_at,
                .allocator = self.allocator,
            };
            return;
        }

        const key_copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(key_copy);
        try self.cache.put(key_copy, .{
            .value = val_copy,
            .expires_at = expires_at,
            .allocator = self.allocator,
        });
    }

    /// 获取缓存（返回内部借用切片；多线程场景请优先使用 `getDupe` 避免并发淘汰/覆盖导致的 UAF）
    pub fn get(self: *CacheKit, key: []const u8) ?[]const u8 {
        self.mutex.lockUncancelable(io_instance.io);
        defer self.mutex.unlock(io_instance.io);
        if (self.cache.get(key)) |entry| {
            if (entry.isExpired()) {
                if (self.cache.fetchRemove(key)) |kv| {
                    self.allocator.free(kv.key);
                    var val = kv.value;
                    val.deinit();
                }
                return null;
            }
            return entry.value;
        }
        return null;
    }

    /// 线程安全获取缓存副本（在持锁期间拷贝，调用方负责 free）
    pub fn getDupe(self: *CacheKit, allocator: std.mem.Allocator, key: []const u8) !?[]u8 {
        self.mutex.lockUncancelable(io_instance.io);
        defer self.mutex.unlock(io_instance.io);
        if (self.cache.get(key)) |entry| {
            if (entry.isExpired()) {
                if (self.cache.fetchRemove(key)) |kv| {
                    self.allocator.free(kv.key);
                    var val = kv.value;
                    val.deinit();
                }
                return null;
            }
            return try allocator.dupe(u8, entry.value);
        }
        return null;
    }

    /// 删除缓存
    pub fn delete(self: *CacheKit, key: []const u8) !void {
        self.mutex.lockUncancelable(io_instance.io);
        defer self.mutex.unlock(io_instance.io);
        if (self.cache.fetchRemove(key)) |kv| {
            self.allocator.free(kv.key);
            var val = kv.value;
            val.deinit();
        }
    }

    /// 清空缓存
    pub fn clear(self: *CacheKit) void {
        self.mutex.lockUncancelable(io_instance.io);
        defer self.mutex.unlock(io_instance.io);
        var it = self.cache.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit();
        }
        self.cache.clearRetainingCapacity();
    }

    /// 清理过期缓存（先收集 key 再删除，避免遍历期间修改 HashMap 导致迭代器失效）
    pub fn cleanup(self: *CacheKit) !void {
        self.mutex.lockUncancelable(io_instance.io);
        defer self.mutex.unlock(io_instance.io);

        var expired = std.ArrayList([]const u8).empty;
        defer expired.deinit(self.allocator);

        var it = self.cache.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.isExpired()) {
                try expired.append(self.allocator, entry.key_ptr.*);
            }
        }
        for (expired.items) |k| {
            if (self.cache.fetchRemove(k)) |kv| {
                self.allocator.free(kv.key);
                var val = kv.value;
                val.deinit();
            }
        }
    }
};

test "CacheKit basic" {
    const allocator = std.testing.allocator;

    var cache = CacheKit.init(allocator);
    defer cache.deinit();

    try cache.set("key1", "value1", 10);

    const value = cache.get("key1");
    try std.testing.expect(value != null);
    try std.testing.expectEqualStrings("value1", value.?);

    try cache.delete("key1");
    try std.testing.expect(cache.get("key1") == null);
}

test "CacheKit cleanup removes multiple expired entries safely" {
    const allocator = std.testing.allocator;
    var cache = CacheKit.init(allocator);
    defer cache.deinit();

    try cache.set("exp1", "v1", -5);
    try cache.set("exp2", "v2", -5);
    try cache.set("exp3", "v3", -5);
    try cache.set("live", "ok", 60);
    try cache.cleanup();

    try std.testing.expect(cache.get("exp1") == null);
    try std.testing.expect(cache.get("exp2") == null);
    try std.testing.expect(cache.get("exp3") == null);
    try std.testing.expectEqualStrings("ok", cache.get("live").?);
}
