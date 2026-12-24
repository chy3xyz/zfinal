//! Process-local store adapter (L0–L2 / tests).
const std = @import("std");
const Store = @import("store.zig").Store;
const io_instance = @import("../io_instance.zig");

pub const MemoryStore = struct {
    map: std.StringHashMapUnmanaged([]u8) = .{},
    mutex: std.Io.Mutex = .init,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) MemoryStore {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *MemoryStore) void {
        var it = self.map.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.*);
        }
        self.map.deinit(self.allocator);
    }

    pub fn port(self: *MemoryStore) Store {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn putImpl(ptr: *anyopaque, allocator: std.mem.Allocator, key: []const u8, value: []const u8) anyerror!void {
        _ = allocator;
        const self: *MemoryStore = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(io_instance.io);
        defer self.mutex.unlock(io_instance.io);

        const val_copy = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(val_copy);
        if (self.map.getPtr(key)) |existing| {
            self.allocator.free(existing.*);
            existing.* = val_copy;
            return;
        }
        const key_copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(key_copy);
        try self.map.put(self.allocator, key_copy, val_copy);
    }
    fn getImpl(ptr: *anyopaque, allocator: std.mem.Allocator, key: []const u8) anyerror!?[]u8 {
        const self: *MemoryStore = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(io_instance.io);
        defer self.mutex.unlock(io_instance.io);
        const v = self.map.get(key) orelse return null;
        return try allocator.dupe(u8, v);
    }

    const vtable = Store.VTable{ .put = putImpl, .get = getImpl };
};

test "MemoryStore put get" {
    const a = std.testing.allocator;
    var s = MemoryStore.init(a);
    defer s.deinit();
    const p = s.port();
    try p.put(a, "k", "v");
    const got = try p.get(a, "k");
    defer if (got) |g| a.free(g);
    try std.testing.expectEqualStrings("v", got.?);
}
