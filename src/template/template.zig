const std = @import("std");
const io_instance = @import("../io_instance.zig");

/// 读取整个文件（上限 10 MiB）。
///
/// Zig 0.17 移除了 `File.readToEndAlloc`，这里沿用仓库其他位置的
/// `File.reader` + `readSliceShort` 循环写法。
fn readFileAlloc(allocator: std.mem.Allocator, file: std.Io.File) ![]u8 {
    var content = std.ArrayList(u8).empty;
    errdefer content.deinit(allocator);
    var read_buf: [4096]u8 = undefined;
    var rdr = file.reader(io_instance.io, &read_buf);
    while (true) {
        const n = try rdr.interface.readSliceShort(&read_buf);
        if (n == 0) break;
        try content.appendSlice(allocator, read_buf[0..n]);
        if (content.items.len > 10 * 1024 * 1024) return error.FileTooBig;
    }
    return content.toOwnedSlice(allocator);
}

/// Enhanced template engine with support for:
/// - Variable interpolation: {{variable}}
/// - Conditionals: {% if condition %}, {% else %}, {% endif %}
/// - Loops: {% for item in items %}, {% endfor %}
/// - Includes: {% include "partial.html" %}
/// - Layouts: {% extends "layout.html" %}, {% block content %}, {% endblock %}
/// - Comments: {# comment #}
/// - Filters: {{variable|upper}}, {{variable|lower}}, {{variable|capitalize}},
///   {{variable|escape}} / {{variable|e}} (HTML-escape),
///   {{variable|safe}} / {{variable|raw}} (explicit no-escape marker)
///
/// ⚠️ 默认**不转义**：`{{var}}` 以及所有未知过滤器都按原样输出，用于保持既有模板
/// 的渲染结果不变。要把不可信内容放进 HTML（元素文本/属性）时，必须显式写
/// `{{var|escape}}`（别名 `{{var|e}}`）。`{{var|safe}}` / `{{var|raw}}` 只是
/// 「此处有意不转义」的显式标记，输出与默认行为一致。
/// 之所以不把默认改成转义，是因为那会静默改变现有模板的输出，属于破坏性变更。
pub const Template = struct {
    allocator: std.mem.Allocator,
    content: []const u8,

    pub fn init(allocator: std.mem.Allocator, content: []const u8) Template {
        return .{
            .allocator = allocator,
            .content = content,
        };
    }

    /// Load template from file. Path must be relative and must not contain "..", NUL, or backslash.
    pub fn loadFromFile(allocator: std.mem.Allocator, path: []const u8) !Template {
        if (std.mem.indexOf(u8, path, "..") != null or
            std.mem.indexOfAny(u8, path, &.{ 0, '\\' }) != null or
            path.len == 0 or path[0] == '/')
        {
            return error.PathTraversal;
        }
        const file = try std.Io.Dir.cwd().openFile(io_instance.io, path, .{});
        defer file.close(io_instance.io);

        const content = try readFileAlloc(allocator, file);
        return Template{
            .allocator = allocator,
            .content = content,
        };
    }

    /// Render template with data
    pub fn render(self: *Template, data: anytype) ![]const u8 {
        var engine = RenderEngine.init(self.allocator, self.content);
        defer engine.deinit();
        return try engine.render(data);
    }

    pub fn deinit(self: *Template) void {
        self.allocator.free(self.content);
    }
};

/// Template Manager with caching and directory support
pub const TemplateManager = struct {
    templates: std.StringHashMap([]const u8),
    allocator: std.mem.Allocator,
    template_dir: []const u8,

    pub fn init(allocator: std.mem.Allocator, template_dir: []const u8) !TemplateManager {
        return TemplateManager{
            .templates = std.StringHashMap([]const u8).init(allocator),
            .allocator = allocator,
            .template_dir = try allocator.dupe(u8, template_dir),
        };
    }

    pub fn deinit(self: *TemplateManager) void {
        var it = self.templates.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.templates.deinit();
        self.allocator.free(self.template_dir);
    }

    /// Load template from file (validates path stays within `template_dir`)
    pub fn load(self: *TemplateManager, name: []const u8) !void {
        if (name.len == 0 or name[0] == '/' or
            std.mem.indexOf(u8, name, "..") != null or
            std.mem.indexOfAny(u8, name, &.{ 0, '\\' }) != null)
        {
            return error.PathTraversal;
        }
        const path = try std.Io.Dir.path.join(self.allocator, &.{ self.template_dir, name });
        defer self.allocator.free(path);

        const file = try std.Io.Dir.cwd().openFile(io_instance.io, path, .{});
        defer file.close(io_instance.io);

        const content = try readFileAlloc(self.allocator, file);
        errdefer self.allocator.free(content);

        if (self.templates.getPtr(name)) |existing| {
            self.allocator.free(existing.*);
            existing.* = content;
            return;
        }
        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);

        try self.templates.put(name_copy, content);
    }

    /// Render template with data
    pub fn render(self: *TemplateManager, name: []const u8, data: anytype) ![]const u8 {
        const content = self.templates.get(name) orelse blk: {
            try self.load(name);
            break :blk self.templates.get(name).?;
        };

        var engine = RenderEngine.init(self.allocator, content);
        defer engine.deinit();
        engine.template_dir = self.template_dir;
        return try engine.render(data);
    }

    /// Render with layout support
    pub fn renderWithLayout(self: *TemplateManager, name: []const u8, layout: []const u8, data: anytype) ![]const u8 {
        const content = self.templates.get(name) orelse blk: {
            try self.load(name);
            break :blk self.templates.get(name).?;
        };

        var engine = RenderEngine.init(self.allocator, content);
        defer engine.deinit();
        engine.template_dir = self.template_dir;
        engine.layout = layout;
        return try engine.render(data);
    }
};

/// Token types for template parsing
pub const TokenType = enum {
    text,
    variable,
    tag_if,
    tag_else,
    tag_endif,
    tag_for,
    tag_endfor,
    tag_include,
    tag_extends,
    tag_block,
    tag_endblock,
    comment,
    eof,
};

pub const Token = struct {
    type: TokenType,
    value: []const u8,
    line: usize,
    column: usize,
};

/// Template rendering engine
pub const RenderEngine = struct {
    allocator: std.mem.Allocator,
    source: []const u8,
    template_dir: ?[]const u8 = null,
    layout: ?[]const u8 = null,
    blocks: std.StringHashMap([]const u8),
    depth: usize = 0,
    pos: usize = 0,
    line: usize = 1,
    column: usize = 1,

    const Self = @This();

    pub const MAX_DEPTH: usize = 32;

    pub fn init(allocator: std.mem.Allocator, source: []const u8) Self {
        return .{
            .allocator = allocator,
            .source = source,
            .blocks = std.StringHashMap([]const u8).init(allocator),
            .depth = 0,
        };
    }

    pub fn deinit(self: *Self) void {
        self.deinitBlocks();
    }

    fn deinitBlocks(self: *Self) void {
        var it = self.blocks.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.blocks.deinit();
    }

    /// Main render function
    pub fn render(self: *Self, data: anytype) ![]const u8 {
        // Check for extends tag at the beginning
        const extends_name = try self.checkExtends();
        if (extends_name) |layout_name| {
            defer self.allocator.free(layout_name);
            // Parse blocks from current template
            try self.parseBlocks(data);

            // Render the layout with blocks
            const layout_content = try self.loadTemplateFile(layout_name);
            defer self.allocator.free(layout_content);

            var layout_engine = RenderEngine.init(self.allocator, layout_content);
            defer layout_engine.deinitBlocks();
            layout_engine.template_dir = self.template_dir;
            // Transfer blocks: free empty layout_engine.blocks first, then take ownership
            layout_engine.deinitBlocks();
            layout_engine.blocks = self.blocks;
            // Reset self.blocks to empty so self.deinit() won't double-free
            self.blocks = std.StringHashMap([]const u8).init(self.allocator);

            return try layout_engine.renderInternal(data);
        }

        return try self.renderInternal(data);
    }

    /// Explicit `anyerror` (not inferred): `renderInternal` ↔ `renderTag` ↔
    /// `renderIf` are mutually recursive, and inferred error sets form a
    /// dependency loop that Zig rejects. This is the standard workaround.
    fn renderInternal(self: *Self, data: anytype) anyerror![]const u8 {
        var result = std.ArrayList(u8).empty;
        errdefer result.deinit(self.allocator);

        while (self.pos < self.source.len) {
            // Check for template tags
            if (self.match("{{")) {
                try self.renderVariable(&result, data);
            } else if (self.match("{%")) {
                try self.renderTag(&result, data);
            } else if (self.match("{#")) {
                try self.skipComment();
            } else {
                // Regular text
                try result.append(self.allocator, self.source[self.pos]);
                self.advance();
            }
        }

        return result.toOwnedSlice(self.allocator);
    }

    /// Check if template starts with extends tag
    fn checkExtends(self: *Self) !?[]const u8 {
        self.skipWhitespace();
        if (self.source.len - self.pos >= 4 and std.mem.startsWith(u8, self.source[self.pos..], "{%")) {
            const saved_pos = self.pos;
            self.pos += 2;
            self.skipWhitespace();

            if (self.matchWord("extends")) {
                self.skipWhitespace();
                const name = try self.parseString();
                self.skipWhitespace();
                if (self.match("%}")) {
                    return name;
                }
                self.allocator.free(name);
            }
            self.pos = saved_pos;
        }
        return null;
    }

    /// Parse blocks from template
    fn parseBlocks(self: *Self, _: anytype) !void {
        while (self.pos < self.source.len) {
            if (self.match("{%")) {
                self.skipWhitespace();
                if (self.matchWord("block")) {
                    self.skipWhitespace();
                    const block_name = try self.parseIdentifier();
                    defer self.allocator.free(block_name);
                    self.skipWhitespace();
                    if (!self.match("%}")) return error.ExpectedBlockEnd;

                    // Capture block content (up to the opening `{%` of matching `{% endblock %}`)
                    const start = self.pos;
                    var block_end: usize = self.pos;
                    var depth: usize = 1;
                    while (self.pos < self.source.len and depth > 0) {
                        if (self.source.len - self.pos >= 2 and std.mem.startsWith(u8, self.source[self.pos..], "{%")) {
                            const tag_start = self.pos;
                            self.pos += 2;
                            self.skipWhitespace();
                            if (self.matchWord("block")) {
                                depth += 1;
                            } else if (self.matchWord("endblock")) {
                                depth -= 1;
                                if (depth == 0) {
                                    self.skipWhitespace();
                                    if (!self.match("%}")) return error.ExpectedEndBlock;
                                    block_end = tag_start;
                                    break;
                                }
                            }
                        } else {
                            self.pos += 1;
                        }
                    }
                    if (depth > 0) return error.ExpectedEndBlock;

                    const content = try self.allocator.dupe(u8, self.source[start..block_end]);
                    errdefer self.allocator.free(content);
                    if (self.blocks.getPtr(block_name)) |existing| {
                        self.allocator.free(existing.*);
                        existing.* = content;
                    } else {
                        const name_copy = try self.allocator.dupe(u8, block_name);
                        errdefer self.allocator.free(name_copy);
                        try self.blocks.put(name_copy, content);
                    }
                } else {
                    self.skipTag();
                }
            } else {
                self.pos += 1;
            }
        }
    }

    /// Render variable tag {{ variable }}
    fn renderVariable(self: *Self, result: *std.ArrayList(u8), data: anytype) !void {
        self.skipWhitespace();
        const var_expr = try self.parseExpression();
        defer self.allocator.free(var_expr);
        self.skipWhitespace();

        if (!self.match("}}")) return error.UnclosedVariable;

        // Check for filter
        const filter_pos = std.mem.indexOfScalar(u8, var_expr, '|');
        const var_name = if (filter_pos) |pos| var_expr[0..pos] else var_expr;
        const filter_name = if (filter_pos) |pos| std.mem.trim(u8, var_expr[pos + 1 ..], &std.ascii.whitespace) else null;

        const value = try self.getFieldValue(data, var_name);
        defer if (value) |v| self.allocator.free(v);

        if (value) |v| {
            const filtered = if (filter_name) |f| try self.applyFilter(v, f) else try self.allocator.dupe(u8, v);
            defer self.allocator.free(filtered);
            try result.appendSlice(self.allocator, filtered);
        }
    }

    /// Render template tag
    fn renderTag(self: *Self, result: *std.ArrayList(u8), data: anytype) anyerror!void {
        self.skipWhitespace();

        if (self.matchWord("if")) {
            try self.renderIf(result, data);
        } else if (self.matchWord("for")) {
            try self.renderFor(result, data);
        } else if (self.matchWord("include")) {
            try self.renderInclude(result, data);
        } else if (self.matchWord("block")) {
            try self.renderBlock(result);
        } else {
            // Unknown tag, skip it
            self.skipTag();
        }
    }

    /// Render if statement
    fn renderIf(self: *Self, result: *std.ArrayList(u8), data: anytype) anyerror!void {
        self.skipWhitespace();
        const condition = try self.parseExpression();
        defer self.allocator.free(condition);
        self.skipWhitespace();

        if (!self.match("%}")) return error.ExpectedIfEnd;

        const condition_result = try self.evaluateCondition(data, condition);

        // Capture if body
        const if_start = self.pos;
        var depth: usize = 1;
        var has_else = false;
        var else_pos: usize = 0;
        var else_body_start: usize = 0;
        var endif_pos: usize = self.pos;

        while (self.pos < self.source.len and depth > 0) {
            if (self.source.len - self.pos >= 2 and std.mem.startsWith(u8, self.source[self.pos..], "{%")) {
                const tag_pos = self.pos;
                self.pos += 2;
                self.skipWhitespace();

                if (self.matchWord("if")) {
                    depth += 1;
                } else if (depth == 1 and self.matchWord("else")) {
                    self.skipWhitespace();
                    if (!self.match("%}")) return error.ExpectedIfEnd;
                    if (!has_else) {
                        has_else = true;
                        else_pos = tag_pos;
                        else_body_start = self.pos;
                    }
                } else if (self.matchWord("endif")) {
                    depth -= 1;
                    if (depth == 0) {
                        self.skipWhitespace();
                        if (!self.match("%}")) return error.ExpectedEndIf;
                        endif_pos = tag_pos;
                        break;
                    }
                }
            } else {
                self.pos += 1;
            }
        }

        if (depth > 0) return error.UnclosedIf;

        // Render appropriate branch (excluding `{% endif %}`)
        if (condition_result) {
            const branch_end = if (has_else) else_pos else endif_pos;
            var branch_engine = RenderEngine.init(self.allocator, self.source[if_start..branch_end]);
            branch_engine.depth = self.depth + 1;
            branch_engine.template_dir = self.template_dir;
            branch_engine.blocks = self.blocks;
            const branch_result = try branch_engine.renderInternal(data);
            defer self.allocator.free(branch_result);
            try result.appendSlice(self.allocator, branch_result);
        } else if (has_else) {
            var branch_engine = RenderEngine.init(self.allocator, self.source[else_body_start..endif_pos]);
            branch_engine.depth = self.depth + 1;
            branch_engine.template_dir = self.template_dir;
            branch_engine.blocks = self.blocks;
            const branch_result = try branch_engine.renderInternal(data);
            defer self.allocator.free(branch_result);
            try result.appendSlice(self.allocator, branch_result);
        }
    }

    /// Render for loop
    fn renderFor(self: *Self, result: *std.ArrayList(u8), data: anytype) !void {
        self.skipWhitespace();
        const var_name = try self.parseIdentifier();
        defer self.allocator.free(var_name);
        self.skipWhitespace();

        if (!self.matchWord("in")) return error.ExpectedIn;
        self.skipWhitespace();

        const collection_name = try self.parseExpression();
        defer self.allocator.free(collection_name);
        self.skipWhitespace();

        if (!self.match("%}")) return error.ExpectedForEnd;

        // Capture loop body (up to opening `{%` of matching `{% endfor %}`)
        const body_start = self.pos;
        var body_end: usize = self.pos;
        var depth: usize = 1;

        while (self.pos < self.source.len and depth > 0) {
            if (self.source.len - self.pos >= 2 and std.mem.startsWith(u8, self.source[self.pos..], "{%")) {
                const tag_pos = self.pos;
                self.pos += 2;
                self.skipWhitespace();

                if (self.matchWord("for")) {
                    depth += 1;
                } else if (self.matchWord("endfor")) {
                    depth -= 1;
                    if (depth == 0) {
                        self.skipWhitespace();
                        if (!self.match("%}")) return error.ExpectedEndFor;
                        body_end = tag_pos;
                        break;
                    }
                }
            } else {
                self.pos += 1;
            }
        }

        if (depth > 0) return error.UnclosedFor;

        // Try to iterate over collection
        try self.iterateCollection(data, collection_name, var_name, self.source[body_start..body_end], result);
    }

    /// Render include tag
    fn renderInclude(self: *Self, result: *std.ArrayList(u8), data: anytype) !void {
        if (self.depth >= MAX_DEPTH) return error.TemplateRecursionLimit;
        self.skipWhitespace();
        const template_name = try self.parseString();
        defer self.allocator.free(template_name);
        self.skipWhitespace();

        if (!self.match("%}")) return error.ExpectedIncludeEnd;

        const include_content = try self.loadTemplateFile(template_name);
        defer self.allocator.free(include_content);

        var include_engine = RenderEngine.init(self.allocator, include_content);
        include_engine.depth = self.depth + 1;
        include_engine.template_dir = self.template_dir;
        include_engine.blocks = self.blocks;
        const include_result = try include_engine.renderInternal(data);
        defer self.allocator.free(include_result);
        try result.appendSlice(self.allocator, include_result);
    }

    /// Render block tag (for layouts)
    fn renderBlock(self: *Self, result: *std.ArrayList(u8)) !void {
        self.skipWhitespace();
        const block_name = try self.parseIdentifier();
        defer self.allocator.free(block_name);
        self.skipWhitespace();

        if (!self.match("%}")) return error.ExpectedBlockEnd;

        // Check if we have this block defined
        if (self.blocks.get(block_name)) |block_content| {
            var block_engine = RenderEngine.init(self.allocator, block_content);
            block_engine.depth = self.depth + 1;
            block_engine.template_dir = self.template_dir;
            block_engine.blocks = self.blocks;
            const block_result = try block_engine.renderInternal(.{});
            defer self.allocator.free(block_result);
            try result.appendSlice(self.allocator, block_result);
        }

        // Skip the default block content
        var depth: usize = 1;
        while (self.pos < self.source.len and depth > 0) {
            if (self.source.len - self.pos >= 2 and std.mem.startsWith(u8, self.source[self.pos..], "{%")) {
                self.pos += 2;
                self.skipWhitespace();
                if (self.matchWord("block")) {
                    depth += 1;
                } else if (self.matchWord("endblock")) {
                    depth -= 1;
                    if (depth == 0) {
                        self.skipWhitespace();
                        if (!self.match("%}")) return error.ExpectedEndBlock;
                    }
                }
            } else {
                self.pos += 1;
            }
        }
    }

    /// Load template file
    fn loadTemplateFile(self: *Self, name: []const u8) ![]const u8 {
        if (self.template_dir) |dir| {
            if (name.len == 0 or std.mem.indexOfAny(u8, name, &.{ 0, '\\' }) != null) {
                return error.PathTraversal;
            }
            // Prevent path traversal and sibling-prefix bypass ("views" vs "views_secret")
            const norm_dir = try std.Io.Dir.path.resolve(self.allocator, &.{dir});
            defer self.allocator.free(norm_dir);
            const resolved = try std.Io.Dir.path.resolve(self.allocator, &.{ norm_dir, name });
            defer self.allocator.free(resolved);
            const within = std.mem.startsWith(u8, resolved, norm_dir) and
                resolved.len > norm_dir.len and
                ((norm_dir.len > 0 and norm_dir[norm_dir.len - 1] == '/') or resolved[norm_dir.len] == '/');
            if (!within) {
                return error.PathTraversal;
            }

            const file = try std.Io.Dir.cwd().openFile(io_instance.io, resolved, .{});
            defer file.close(io_instance.io);

            return try readFileAlloc(self.allocator, file);
        }
        return error.NoTemplateDir;
    }

    /// Get field value from data
    fn getFieldValue(self: *Self, data: anytype, field_name: []const u8) !?[]const u8 {
        const T = @TypeOf(data);
        const type_info = @typeInfo(T);

        // Handle empty struct (no fields)
        if (type_info != .@"struct") {
            return null;
        }

        inline for (type_info.@"struct".field_names) |name| {
            if (std.mem.eql(u8, name, field_name)) {
                const value = @field(data, name);
                return try self.formatValue(value);
            }
        }

        return null;
    }

    /// Format value as string.
    ///
    /// Zig string literals have type `*const [N:0]u8`, not `[]const u8`, so the
    /// pointer handling must cover pointer-to-array / C strings as well as
    /// slices — otherwise every `{{var}}` bound to a literal renders empty.
    fn formatValue(self: *Self, value: anytype) !?[]const u8 {
        const T = @TypeOf(value);
        const type_info = @typeInfo(T);

        return switch (type_info) {
            .int, .comptime_int => try std.fmt.allocPrint(self.allocator, "{d}", .{value}),
            .float, .comptime_float => try std.fmt.allocPrint(self.allocator, "{d}", .{value}),
            .bool => if (value) try self.allocator.dupe(u8, "true") else try self.allocator.dupe(u8, "false"),
            .@"enum" => try self.allocator.dupe(u8, @tagName(value)),
            .array => |arr| if (arr.child == u8) try self.allocator.dupe(u8, &value) else null,
            .pointer => |ptr_info| blk: {
                if (ptr_info.child == u8) {
                    break :blk switch (ptr_info.size) {
                        .slice => try self.allocator.dupe(u8, value),
                        .one => try self.allocator.dupe(u8, value[0..]),
                        .many, .c => try self.allocator.dupe(u8, std.mem.span(value)),
                    };
                }
                // `*const [N:0]u8` (string literal) / pointer-to-array.
                if (ptr_info.size == .one) {
                    switch (@typeInfo(ptr_info.child)) {
                        .array => |arr| if (arr.child == u8) break :blk try self.allocator.dupe(u8, value[0..]),
                        .@"struct" => break :blk try self.formatValue(value.*),
                        else => {},
                    }
                }
                break :blk null;
            },
            .optional => if (value) |v| try self.formatValue(v) else try self.allocator.dupe(u8, ""),
            else => null,
        };
    }

    /// Evaluate condition
    fn evaluateCondition(self: *Self, data: anytype, condition: []const u8) !bool {
        // Simple condition evaluation
        // Support: variable, !variable, variable == value, variable != value

        const trimmed = std.mem.trim(u8, condition, &std.ascii.whitespace);

        // Check for negation
        if (trimmed.len > 1 and trimmed[0] == '!') {
            const var_name = std.mem.trim(u8, trimmed[1..], &std.ascii.whitespace);
            const value = try self.getFieldValue(data, var_name);
            defer if (value) |v| self.allocator.free(v);
            return value == null or (value != null and value.?.len == 0);
        }

        // Check for comparison operators
        const eq_pos = std.mem.indexOf(u8, trimmed, "==");
        const ne_pos = std.mem.indexOf(u8, trimmed, "!=");

        if (eq_pos) |pos| {
            const left = std.mem.trim(u8, trimmed[0..pos], &std.ascii.whitespace);
            const right = std.mem.trim(u8, trimmed[pos + 2 ..], &std.ascii.whitespace);
            const left_val = try self.getFieldValue(data, left);
            defer if (left_val) |v| self.allocator.free(v);
            return if (left_val) |lv| std.mem.eql(u8, lv, right) else false;
        }

        if (ne_pos) |pos| {
            const left = std.mem.trim(u8, trimmed[0..pos], &std.ascii.whitespace);
            const right = std.mem.trim(u8, trimmed[pos + 2 ..], &std.ascii.whitespace);
            const left_val = try self.getFieldValue(data, left);
            defer if (left_val) |v| self.allocator.free(v);
            return if (left_val) |lv| !std.mem.eql(u8, lv, right) else true;
        }

        // Simple truthiness check
        const value = try self.getFieldValue(data, trimmed);
        defer if (value) |v| self.allocator.free(v);
        return value != null and value.?.len > 0;
    }

    /// Iterate over collection
    fn iterateCollection(self: *Self, data: anytype, collection_name: []const u8, var_name: []const u8, body: []const u8, result: *std.ArrayList(u8)) !void {
        // Try to find the collection in data
        const T = @TypeOf(data);
        const type_info = @typeInfo(T);

        if (type_info != .@"struct") return;

        inline for (type_info.@"struct".field_names) |name| {
            if (std.mem.eql(u8, name, collection_name)) {
                const collection = @field(data, name);
                const CollectionT = @TypeOf(collection);
                const collection_info = @typeInfo(CollectionT);

                // Handle slices, arrays, and pointers-to-arrays (`&arr` / `arr[0..]`)
                const elem_slice = switch (collection_info) {
                    .pointer => |ptr| switch (ptr.size) {
                        .slice => collection,
                        .one => switch (@typeInfo(ptr.child)) {
                            .array => collection[0..],
                            else => return,
                        },
                        else => return,
                    },
                    .array => collection[0..],
                    else => return,
                };
                const ChildT = @typeInfo(@TypeOf(elem_slice)).pointer.child;
                const child_info = @typeInfo(ChildT);

                if (child_info == .@"struct") {
                    for (elem_slice) |item| {
                        var item_engine = RenderEngine.init(self.allocator, body);
                        item_engine.depth = self.depth + 1;
                        item_engine.template_dir = self.template_dir;
                        item_engine.blocks = self.blocks;
                        const item_result = try item_engine.renderInternal(item);
                        defer self.allocator.free(item_result);
                        try result.appendSlice(self.allocator, item_result);
                    }
                } else {
                    // Simple array (strings, ints, etc.) — render body with variable substitution.
                    for (elem_slice) |item| {
                        const item_str = try self.formatValue(item);
                        defer if (item_str) |s| self.allocator.free(s);

                        const value = item_str orelse "";

                        // Render body by replacing {{ var_name }} with the item value
                        var body_result = std.ArrayList(u8).empty;
                        defer body_result.deinit(self.allocator);

                        var search_pos: usize = 0;
                        while (search_pos < body.len) {
                            if (std.mem.indexOfPos(u8, body, search_pos, "{{")) |start| {
                                try body_result.appendSlice(self.allocator, body[search_pos..start]);
                                const end = std.mem.indexOfPos(u8, body, start, "}}") orelse {
                                    try body_result.appendSlice(self.allocator, body[search_pos..]);
                                    break;
                                };
                                const found_name = std.mem.trim(u8, body[start + 2 .. end], &std.ascii.whitespace);
                                if (std.mem.eql(u8, found_name, var_name)) {
                                    try body_result.appendSlice(self.allocator, value);
                                } else {
                                    try body_result.appendSlice(self.allocator, body[start .. end + 2]);
                                }
                                search_pos = end + 2;
                            } else {
                                try body_result.appendSlice(self.allocator, body[search_pos..]);
                                break;
                            }
                        }

                        try result.appendSlice(self.allocator, body_result.items);
                    }
                }
                return;
            }
        }
    }

    /// Apply filter to value
    fn applyFilter(self: *Self, value: []const u8, filter_name: []const u8) ![]const u8 {
        if (std.mem.eql(u8, filter_name, "upper")) {
            const upper = try self.allocator.alloc(u8, value.len);
            for (value, upper) |c, *u| u.* = std.ascii.toUpper(c);
            return upper;
        } else if (std.mem.eql(u8, filter_name, "lower")) {
            const lower = try self.allocator.alloc(u8, value.len);
            for (value, lower) |c, *l| l.* = std.ascii.toLower(c);
            return lower;
        } else if (std.mem.eql(u8, filter_name, "capitalize")) {
            if (value.len == 0) return try self.allocator.dupe(u8, "");
            const cap = try self.allocator.alloc(u8, value.len);
            cap[0] = std.ascii.toUpper(value[0]);
            for (value[1..], cap[1..]) |c, *u| u.* = std.ascii.toLower(c);
            return cap;
        } else if (std.mem.eql(u8, filter_name, "trim")) {
            return try self.allocator.dupe(u8, std.mem.trim(u8, value, &std.ascii.whitespace));
        } else if (std.mem.eql(u8, filter_name, "length")) {
            return try std.fmt.allocPrint(self.allocator, "{d}", .{value.len});
        } else if (std.mem.eql(u8, filter_name, "reverse")) {
            const reversed = try self.allocator.alloc(u8, value.len);
            for (value, 0..) |c, i| {
                reversed[value.len - 1 - i] = c;
            }
            return reversed;
        } else if (std.mem.eql(u8, filter_name, "escape") or std.mem.eql(u8, filter_name, "e")) {
            return try self.htmlEscape(value);
        } else if (std.mem.eql(u8, filter_name, "safe") or std.mem.eql(u8, filter_name, "raw")) {
            // 显式「有意不转义」标记；默认行为本就原样输出，故保持等价。
            return try self.allocator.dupe(u8, value);
        }
        return try self.allocator.dupe(u8, value);
    }

    /// HTML-escape a value for safe interpolation into element text or attributes.
    fn htmlEscape(self: *Self, value: []const u8) ![]const u8 {
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(self.allocator);
        for (value) |c| {
            switch (c) {
                '&' => try out.appendSlice(self.allocator, "&amp;"),
                '<' => try out.appendSlice(self.allocator, "&lt;"),
                '>' => try out.appendSlice(self.allocator, "&gt;"),
                '"' => try out.appendSlice(self.allocator, "&quot;"),
                '\'' => try out.appendSlice(self.allocator, "&#39;"),
                else => try out.append(self.allocator, c),
            }
        }
        return try out.toOwnedSlice(self.allocator);
    }

    /// Skip comment {# ... #}
    fn skipComment(self: *Self) !void {
        const end = std.mem.indexOfPos(u8, self.source, self.pos, "#}");
        if (end == null) return error.UnclosedComment;
        self.pos = end.? + 2;
    }

    /// Parse expression (identifier or dotted path)
    fn parseExpression(self: *Self) ![]const u8 {
        const start = self.pos;
        while (self.pos < self.source.len and !std.mem.startsWith(u8, self.source[self.pos..], "%}") and !std.mem.startsWith(u8, self.source[self.pos..], "}}")) {
            self.pos += 1;
        }
        return try self.allocator.dupe(u8, std.mem.trim(u8, self.source[start..self.pos], &std.ascii.whitespace));
    }

    /// Parse identifier
    fn parseIdentifier(self: *Self) ![]const u8 {
        const start = self.pos;
        while (self.pos < self.source.len and (std.ascii.isAlphanumeric(self.source[self.pos]) or self.source[self.pos] == '_')) {
            self.pos += 1;
        }
        if (start == self.pos) return error.ExpectedIdentifier;
        return try self.allocator.dupe(u8, self.source[start..self.pos]);
    }

    /// Parse string literal
    fn parseString(self: *Self) ![]const u8 {
        self.skipWhitespace();
        if (self.pos >= self.source.len) return error.ExpectedString;

        const quote = self.source[self.pos];
        if (quote != '"' and quote != '\'') return error.ExpectedString;
        self.pos += 1;

        const start = self.pos;
        while (self.pos < self.source.len and self.source[self.pos] != quote) {
            self.pos += 1;
        }

        if (self.pos >= self.source.len) return error.UnclosedString;
        const value = self.source[start..self.pos];
        self.pos += 1; // skip closing quote

        return try self.allocator.dupe(u8, value);
    }

    /// Skip to end of tag
    fn skipTag(self: *Self) void {
        while (self.pos < self.source.len and !std.mem.startsWith(u8, self.source[self.pos..], "%}")) {
            self.pos += 1;
        }
        if (self.pos + 2 <= self.source.len) {
            self.pos += 2; // skip %}
        } else {
            self.pos = self.source.len;
        }
    }

    /// Match string at current position
    fn match(self: *Self, str: []const u8) bool {
        if (self.pos + str.len <= self.source.len and std.mem.startsWith(u8, self.source[self.pos..], str)) {
            self.pos += str.len;
            return true;
        }
        return false;
    }

    /// Match word at current position
    fn matchWord(self: *Self, word: []const u8) bool {
        if (self.pos + word.len > self.source.len) return false;
        if (!std.mem.startsWith(u8, self.source[self.pos..], word)) return false;
        // Check that it's a complete word
        if (self.pos + word.len < self.source.len) {
            const next = self.source[self.pos + word.len];
            if (std.ascii.isAlphanumeric(next) or next == '_') return false;
        }
        self.pos += word.len;
        return true;
    }

    /// Skip whitespace
    fn skipWhitespace(self: *Self) void {
        while (self.pos < self.source.len and std.ascii.isWhitespace(self.source[self.pos])) {
            self.pos += 1;
        }
    }

    /// Advance one character
    fn advance(self: *Self) void {
        if (self.pos < self.source.len) {
            self.pos += 1;
        }
    }
};

// ============================================================================
// Tests
// ============================================================================

test "Template basic variable" {
    const allocator = std.testing.allocator;

    const html = "Hello, {{name}}!";
    var template = Template.init(allocator, html);

    const data = .{
        .name = "Alice",
    };

    const result = try template.render(data);
    defer allocator.free(result);

    try std.testing.expectEqualStrings("Hello, Alice!", result);
}

test "Template with filters" {
    const allocator = std.testing.allocator;

    const html = "{{name|upper}} - {{name|lower}} - {{name|capitalize}}";
    var template = Template.init(allocator, html);

    const data = .{
        .name = "aLiCe",
    };

    const result = try template.render(data);
    defer allocator.free(result);

    try std.testing.expectEqualStrings("ALICE - alice - Alice", result);
}

test "Template if statement" {
    const allocator = std.testing.allocator;

    const html = "{% if show %}Visible{% else %}Hidden{% endif %}";
    var template = Template.init(allocator, html);

    const data = .{
        .show = "yes",
    };

    const result = try template.render(data);
    defer allocator.free(result);

    try std.testing.expectEqualStrings("Visible", result);
}

test "Template if else" {
    const allocator = std.testing.allocator;

    const html = "{% if show %}Yes{% else %}No{% endif %}";
    var template = Template.init(allocator, html);

    const data = .{
        .show = "",
    };

    const result = try template.render(data);
    defer allocator.free(result);

    try std.testing.expectEqualStrings("No", result);
}

test "Template comment" {
    const allocator = std.testing.allocator;

    const html = "Hello {# this is a comment #}World";
    var template = Template.init(allocator, html);

    const result = try template.render(.{});
    defer allocator.free(result);

    try std.testing.expectEqualStrings("Hello World", result);
}

test "Template complex" {
    const allocator = std.testing.allocator;

    const html =
        \\Welcome {{name|capitalize}}!
        \\
        \\{% if admin %}
        \\You are an admin.
        \\{% else %}
        \\You are a user.
        \\{% endif %}
    ;

    var template = Template.init(allocator, html);

    const data = .{
        .name = "alice",
        .admin = "true",
    };

    const result = try template.render(data);
    defer allocator.free(result);

    try std.testing.expect(std.mem.indexOf(u8, result, "Welcome Alice!") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "You are an admin.") != null);
}

test "Template escape filter escapes HTML (escape and e alias)" {
    const allocator = std.testing.allocator;

    const html = "<p>{{name|escape}}</p><span>{{name|e}}</span>";
    var template = Template.init(allocator, html);

    const data = .{
        .name = "<script>alert(\"x\")&'y'</script>",
    };

    const result = try template.render(data);
    defer allocator.free(result);

    const escaped = "&lt;script&gt;alert(&quot;x&quot;)&amp;&#39;y&#39;&lt;/script&gt;";
    try std.testing.expectEqualStrings("<p>" ++ escaped ++ "</p><span>" ++ escaped ++ "</span>", result);
}

test "Template default and safe/raw markers stay unescaped" {
    const allocator = std.testing.allocator;

    const html = "{{name}}|{{name|safe}}|{{name|raw}}";
    var template = Template.init(allocator, html);

    const data = .{
        .name = "<b>hi</b>",
    };

    const result = try template.render(data);
    defer allocator.free(result);

    try std.testing.expectEqualStrings("<b>hi</b>|<b>hi</b>|<b>hi</b>", result);
}

test "Template for loop excludes endfor tag and unclosed tag does not panic" {
    const allocator = std.testing.allocator;
    const items = [_][]const u8{ "a", "b" };
    var tpl = Template.init(allocator, "{% for x in items %}[{{x}}]{% endfor %}");
    const out = try tpl.render(.{ .items = items[0..] });
    defer allocator.free(out);
    // Previously emitted "[a]{% endfor %}[b]{% endfor %}" because body_end was after endfor!
    try std.testing.expectEqualStrings("[a][b]", out);

    // Unclosed unknown tag at EOF must not push pos past source.len
    var unclosed = Template.init(allocator, "hi {% unknown");
    const out2 = try unclosed.render(.{});
    defer allocator.free(out2);
    try std.testing.expectEqualStrings("hi ", out2);
}
