//! Process-local cache (L0–L1). Not a multi-instance session store.
const std = @import("std");
const Cache = @import("cache.zig").Cache;
const io_instance = @import("../io_instance.zig");
const TimeKit = @import("../kit/time_kit.zig").TimeKit;

pub const MemoryCache = struct {
    const Entry = struct {
        value: []u8,
        /// Unix seconds deadline; 0 means no expiration.
        expires_at: i64 = 0,
    };

    map: std.StringHashMapUnmanaged(Entry) = .{},
    mutex: std.Io.Mutex = .init,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) MemoryCache {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *MemoryCache) void {
        var it = self.map.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.value);
        }
        self.map.deinit(self.allocator);
    }

    pub fn port(self: *MemoryCache) Cache {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn getImpl(ptr: *anyopaque, allocator: std.mem.Allocator, key: []const u8) anyerror!?[]u8 {
        const self: *MemoryCache = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(io_instance.io);
        defer self.mutex.unlock(io_instance.io);
        const entry = self.map.get(key) orelse return null;
        if (entry.expires_at > 0 and TimeKit.now() >= entry.expires_at) {
            if (self.map.fetchRemove(key)) |kv| {
                self.allocator.free(kv.key);
                self.allocator.free(kv.value.value);
            }
            return null;
        }
        return try allocator.dupe(u8, entry.value);
    }

    fn setImpl(ptr: *anyopaque, allocator: std.mem.Allocator, key: []const u8, value: []const u8, ttl_s: u64) anyerror!void {
        _ = allocator;
        const self: *MemoryCache = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(io_instance.io);
        defer self.mutex.unlock(io_instance.io);

        const val_copy = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(val_copy);
        const expires_at: i64 = if (ttl_s == 0)
            0
        else
            TimeKit.now() +| @as(i64, @intCast(@min(ttl_s, @as(u64, @intCast(std.math.maxInt(i64))))));

        if (self.map.getPtr(key)) |existing| {
            self.allocator.free(existing.value);
            existing.* = .{ .value = val_copy, .expires_at = expires_at };
            return;
        }
        const key_copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(key_copy);
        try self.map.put(self.allocator, key_copy, .{ .value = val_copy, .expires_at = expires_at });
    }

    const vtable = Cache.VTable{ .get = getImpl, .set = setImpl };
};

test "MemoryCache set get" {
    const a = std.testing.allocator;
    var c = MemoryCache.init(a);
    defer c.deinit();
    const p = c.port();
    try p.set(a, "k", "v", 60);
    const got = try p.get(a, "k");
    defer if (got) |g| a.free(g);
    try std.testing.expectEqualStrings("v", got.?);
}

test "MemoryCache ttl expiry and overwrite" {
    const a = std.testing.allocator;
    var c = MemoryCache.init(a);
    defer c.deinit();
    const p = c.port();
    try p.set(a, "k", "v1", 60);
    try p.set(a, "k", "v2", 60);
    const v2 = try p.get(a, "k");
    defer if (v2) |g| a.free(g);
    try std.testing.expectEqualStrings("v2", v2.?);

    // Manually backdate expires_at to verify eviction on get without sleeping.
    c.map.getPtr("k").?.expires_at = TimeKit.now() - 1;
    try std.testing.expect((try p.get(a, "k")) == null);
}
