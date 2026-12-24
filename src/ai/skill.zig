//! Skill / Tool registry for business AI agents (OpenAI function-calling shape).

const std = @import("std");
const time_util = @import("time_util.zig");

pub const Param = struct {
    name: []const u8,
    type: Type,
    description: []const u8,
    required: bool = false,

    pub const Type = enum { string, number, boolean, array, object };
};

pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    parameters: []const Param,
    timeout_ms: ?u64 = null,
    handler: *const fn (ctx: *SkillContext, args: std.json.Value) anyerror!std.json.Value,
};

pub const SkillContext = struct {
    allocator: std.mem.Allocator,
    tenant_id: ?i64 = null,
    user_id: ?i64 = null,
    backend_ptr: ?*anyopaque = null,
    run_id: ?[]const u8 = null,
    userdata: ?*anyopaque = null,
    deadline_ms: ?i64 = null,
    /// Set by `dispatchWith` for the duration of a handler call (e.g. MCP bridge).
    active_tool_name: ?[]const u8 = null,

    pub fn expired(self: *const SkillContext) bool {
        const d = self.deadline_ms orelse return false;
        return time_util.nowMillis() > d;
    }

    pub fn checkDeadline(self: *const SkillContext) !void {
        if (self.expired()) return error.ToolTimeout;
    }
};

pub const DispatchOpts = struct {
    allowlist: ?[]const []const u8 = null,
    timeout_ms: ?u64 = null,
};

/// Free a dispatch result produced by a skill handler. Convention: handlers
/// own every string in the result (dupe with SkillContext.allocator).
pub fn freeValue(allocator: std.mem.Allocator, v: std.json.Value) void {
    var value = v;
    switch (value) {
        .string => |s| allocator.free(s),
        .number_string => |s| allocator.free(s),
        .array => |*arr| {
            for (arr.items) |item| freeValue(allocator, item);
            arr.deinit();
        },
        .object => |*obj| {
            var it = obj.iterator();
            while (it.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                freeValue(allocator, entry.value_ptr.*);
            }
            obj.deinit(allocator);
        },
        else => {},
    }
}

pub const SkillRegistry = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    io: std.Io,
    tools: std.StringHashMap(Tool),
    mutex: std.Io.Mutex,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) Self {
        return .{
            .allocator = allocator,
            .io = io,
            .tools = std.StringHashMap(Tool).init(allocator),
            .mutex = .init,
        };
    }

    pub fn deinit(self: *Self) void {
        var it = self.tools.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            for (entry.value_ptr.parameters) |p| self.allocator.free(p.name);
            self.allocator.free(entry.value_ptr.parameters);
        }
        self.tools.deinit();
        self.* = undefined;
    }

    pub fn register(self: *Self, tool: Tool) !void {
        self.mutex.lock(self.io) catch return error.RegistryLockFailed;
        defer self.mutex.unlock(self.io);

        const key = try self.allocator.dupe(u8, tool.name);
        errdefer self.allocator.free(key);
        const params = try self.allocator.alloc(Param, tool.parameters.len);
        errdefer self.allocator.free(params);
        var n_params: usize = 0;
        errdefer {
            for (params[0..n_params]) |p| self.allocator.free(p.name);
        }
        for (tool.parameters, 0..) |p, i| {
            params[i] = .{
                .name = try self.allocator.dupe(u8, p.name),
                .type = p.type,
                .description = p.description,
                .required = p.required,
            };
            n_params = i + 1;
        }
        const gop = try self.tools.getOrPut(key);
        if (gop.found_existing) {
            self.allocator.free(gop.key_ptr.*);
            for (gop.value_ptr.parameters) |p| self.allocator.free(p.name);
            self.allocator.free(gop.value_ptr.parameters);
            gop.key_ptr.* = key;
        }
        gop.value_ptr.* = .{
            .name = key,
            .description = tool.description,
            .parameters = params,
            .timeout_ms = tool.timeout_ms,
            .handler = tool.handler,
        };
    }

    pub fn get(self: *Self, name: []const u8) ?Tool {
        self.mutex.lock(self.io) catch return null;
        defer self.mutex.unlock(self.io);
        return self.tools.get(name);
    }

    pub fn count(self: *Self) usize {
        self.mutex.lock(self.io) catch return 0;
        defer self.mutex.unlock(self.io);
        return self.tools.count();
    }

    /// Fill `buf` with registered tool names (not owned). Returns count written.
    pub fn names(self: *Self, buf: [][]const u8) usize {
        self.mutex.lock(self.io) catch return 0;
        defer self.mutex.unlock(self.io);
        var n: usize = 0;
        var it = self.tools.iterator();
        while (it.next()) |entry| {
            if (n >= buf.len) break;
            buf[n] = entry.key_ptr.*;
            n += 1;
        }
        return n;
    }

    fn appendJsonEscaped(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), s: []const u8) !void {
        try buf.append(allocator, '"');
        for (s) |c| {
            switch (c) {
                '"' => try buf.appendSlice(allocator, "\\\""),
                '\\' => try buf.appendSlice(allocator, "\\\\"),
                '\n' => try buf.appendSlice(allocator, "\\n"),
                '\r' => try buf.appendSlice(allocator, "\\r"),
                '\t' => try buf.appendSlice(allocator, "\\t"),
                0x08 => try buf.appendSlice(allocator, "\\b"),
                0x0c => try buf.appendSlice(allocator, "\\f"),
                0x00...0x07, 0x0b, 0x0e...0x1f => {
                    var esc: [6]u8 = undefined;
                    const hex = std.fmt.bufPrint(&esc, "\\u{x:0>4}", .{c}) catch unreachable;
                    try buf.appendSlice(allocator, hex);
                },
                else => try buf.append(allocator, c),
            }
        }
        try buf.append(allocator, '"');
    }

    pub fn toOpenAiFunctionsAlloc(self: *Self, allocator: std.mem.Allocator) ![]u8 {
        self.mutex.lock(self.io) catch return error.RegistryLockFailed;
        defer self.mutex.unlock(self.io);

        var buf = std.ArrayList(u8).empty;
        errdefer buf.deinit(allocator);
        try buf.append(allocator, '[');
        var first = true;
        var it = self.tools.iterator();
        while (it.next()) |entry| {
            const t = entry.value_ptr;
            if (!first) try buf.append(allocator, ',');
            first = false;
            try buf.appendSlice(allocator, "{\"type\":\"function\",\"function\":{\"name\":");
            try appendJsonEscaped(allocator, &buf, t.name);
            try buf.appendSlice(allocator, ",\"description\":");
            try appendJsonEscaped(allocator, &buf, t.description);
            try buf.appendSlice(allocator, ",\"parameters\":{\"type\":\"object\",\"properties\":{");
            for (t.parameters, 0..) |p, pi| {
                if (pi > 0) try buf.append(allocator, ',');
                try appendJsonEscaped(allocator, &buf, p.name);
                try buf.appendSlice(allocator, ":{\"type\":\"");
                try buf.appendSlice(allocator, @tagName(p.type));
                try buf.appendSlice(allocator, "\",\"description\":");
                try appendJsonEscaped(allocator, &buf, p.description);
                try buf.append(allocator, '}');
            }
            try buf.appendSlice(allocator, "},\"required\":[");
            var req_first = true;
            for (t.parameters) |p| {
                if (p.required) {
                    if (!req_first) try buf.append(allocator, ',');
                    req_first = false;
                    try appendJsonEscaped(allocator, &buf, p.name);
                }
            }
            try buf.appendSlice(allocator, "]}}}");
        }
        try buf.append(allocator, ']');
        return try buf.toOwnedSlice(allocator);
    }

    pub fn validateArgs(tool: Tool, args: std.json.Value) !void {
        if (tool.parameters.len == 0) return;
        if (args == .null) return error.MissingToolArg;
        if (args != .object) return error.InvalidToolArgs;
        for (tool.parameters) |p| {
            if (p.required and args.object.get(p.name) == null) return error.MissingToolArg;
        }
    }

    pub fn dispatch(self: *Self, name: []const u8, ctx: *SkillContext, args: std.json.Value) !std.json.Value {
        return self.dispatchWith(name, ctx, args, .{});
    }

    pub fn dispatchAllowed(
        self: *Self,
        name: []const u8,
        ctx: *SkillContext,
        args: std.json.Value,
        allowlist: ?[]const []const u8,
    ) !std.json.Value {
        return self.dispatchWith(name, ctx, args, .{ .allowlist = allowlist });
    }

    pub fn dispatchWith(
        self: *Self,
        name: []const u8,
        ctx: *SkillContext,
        args: std.json.Value,
        opts: DispatchOpts,
    ) !std.json.Value {
        if (opts.allowlist) |al| {
            var ok = false;
            for (al) |n| {
                if (std.mem.eql(u8, n, name)) {
                    ok = true;
                    break;
                }
            }
            if (!ok) return error.ToolNotAllowed;
        }

        const resolved = blk: {
            self.mutex.lock(self.io) catch return error.RegistryLockFailed;
            defer self.mutex.unlock(self.io);
            const tool = self.tools.get(name) orelse return error.ToolNotFound;
            try validateArgs(tool, args);
            break :blk .{
                .handler = tool.handler,
                .budget = opts.timeout_ms orelse tool.timeout_ms,
            };
        };
        const handler = resolved.handler;
        const budget = resolved.budget;

        const prev_deadline = ctx.deadline_ms;
        const prev_tool = ctx.active_tool_name;
        defer {
            ctx.deadline_ms = prev_deadline;
            ctx.active_tool_name = prev_tool;
        }
        ctx.active_tool_name = name;
        const started = time_util.nowMillis();
        if (budget) |ms| {
            ctx.deadline_ms = started +| @as(i64, @intCast(@min(ms, @as(u64, @intCast(std.math.maxInt(i64))))));
        } else {
            ctx.deadline_ms = null;
        }

        const result = try handler(ctx, args);
        errdefer freeValue(ctx.allocator, result);
        if (budget) |ms| {
            const elapsed: u64 = @intCast(@max(time_util.nowMillis() - started, 0));
            if (elapsed > ms) return error.ToolTimeout;
        }
        try ctx.checkDeadline();
        return result;
    }
};

test "SkillRegistry register and dispatch" {
    const allocator = std.testing.allocator;
    var reg = SkillRegistry.init(allocator, std.testing.io);
    defer reg.deinit();

    try reg.register(.{
        .name = "ping",
        .description = "Returns pong",
        .parameters = &.{},
        .handler = struct {
            fn h(ctx: *SkillContext, _: std.json.Value) anyerror!std.json.Value {
                return .{ .string = try ctx.allocator.dupe(u8, "pong") };
            }
        }.h,
    });

    try std.testing.expectEqual(@as(usize, 1), reg.count());
    var ctx = SkillContext{ .allocator = allocator };
    const result = try reg.dispatch("ping", &ctx, .null);
    defer freeValue(allocator, result);
    try std.testing.expectEqualStrings("pong", result.string);
}

test "SkillRegistry allowlist" {
    const allocator = std.testing.allocator;
    var reg = SkillRegistry.init(allocator, std.testing.io);
    defer reg.deinit();
    try reg.register(.{
        .name = "echo",
        .description = "echo",
        .parameters = &.{.{ .name = "text", .type = .string, .description = "t", .required = true }},
        .handler = struct {
            fn h(_: *SkillContext, args: std.json.Value) anyerror!std.json.Value {
                return args.object.get("text").?;
            }
        }.h,
    });
    var ctx = SkillContext{ .allocator = allocator };
    try std.testing.expectError(error.ToolNotAllowed, reg.dispatchAllowed("echo", &ctx, .null, &.{"other"}));
}

test "SkillRegistry toOpenAiFunctionsAlloc is valid JSON" {
    const allocator = std.testing.allocator;
    var reg = SkillRegistry.init(allocator, std.testing.io);
    defer reg.deinit();
    try reg.register(.{
        .name = "get_time",
        .description = "unix ms",
        .parameters = &.{},
        .handler = struct {
            fn h(_: *SkillContext, _: std.json.Value) anyerror!std.json.Value {
                return .null;
            }
        }.h,
    });
    try reg.register(.{
        .name = "echo",
        .description = "echo \"quoted\"\ntext",
        .parameters = &.{.{ .name = "text", .type = .string, .description = "line1\n\"line2\"", .required = true }},
        .handler = struct {
            fn h(_: *SkillContext, _: std.json.Value) anyerror!std.json.Value {
                return .null;
            }
        }.h,
    });
    const tools = try reg.toOpenAiFunctionsAlloc(allocator);
    defer allocator.free(tools);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, tools, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .array);
    try std.testing.expectEqual(@as(usize, 2), parsed.value.array.items.len);
}

test "SkillRegistry dispatch unlocks mutex on MissingToolArg (no deadlock)" {
    const allocator = std.testing.allocator;
    var reg = SkillRegistry.init(allocator, std.testing.io);
    defer reg.deinit();
    try reg.register(.{
        .name = "need_arg",
        .description = "requires x",
        .parameters = &.{.{ .name = "x", .type = .string, .description = "x", .required = true }},
        .handler = struct {
            fn h(_: *SkillContext, _: std.json.Value) anyerror!std.json.Value {
                return .null;
            }
        }.h,
    });
    var ctx = SkillContext{ .allocator = allocator };
    try std.testing.expectError(error.MissingToolArg, reg.dispatch("need_arg", &ctx, .null));
    // Must not deadlock after validation error.
    try std.testing.expectEqual(@as(usize, 1), reg.count());
}
