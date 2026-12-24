//! ReAct agent: AiProvider tool_calls ↔ SkillRegistry.dispatch.
//! Shell/MCP are not default — only registered Zig skills (incl. opt-in MCP bridge).

const std = @import("std");
const provider_mod = @import("provider.zig");
const skill_mod = @import("skill.zig");
const audit_mod = @import("audit.zig");
const retriever_mod = @import("retriever.zig");
const quota_mod = @import("quota.zig");
const tokenizer = @import("tokenizer.zig");
const Budget = @import("budget.zig").Budget;
const ContextManager = @import("context.zig").ContextManager;
const AgentHandle = @import("handle.zig").AgentHandle;
const RunAuditStore = @import("run_audit.zig").RunAuditStore;
const time_util = @import("time_util.zig");

pub const AiProvider = provider_mod.AiProvider;
pub const SkillRegistry = skill_mod.SkillRegistry;
pub const SkillContext = skill_mod.SkillContext;
pub const AgentAuditLog = audit_mod.AgentAuditLog;
pub const Retriever = retriever_mod.Retriever;
pub const TokenQuota = quota_mod.TokenQuota;

pub const AgentResult = struct {
    answer: []const u8,
    steps: usize,
    owned_answer: bool = false,
    budget_exhausted: bool = false,
    canceled: bool = false,

    pub fn deinit(self: *AgentResult, allocator: std.mem.Allocator) void {
        if (self.owned_answer and self.answer.len > 0) allocator.free(self.answer);
        self.* = .{ .answer = "", .steps = 0 };
    }
};

pub const ToolApproval = enum { allow, deny };

pub const AgentHooks = struct {
    ctx: ?*anyopaque = null,
    on_step: ?*const fn (ctx: ?*anyopaque, step: usize, tool_calls: usize) void = null,
    on_tool_request: ?*const fn (ctx: ?*anyopaque, name: []const u8, arguments: []const u8) ToolApproval = null,
    on_tool: ?*const fn (ctx: ?*anyopaque, name: []const u8, ok: bool) void = null,
    on_finish: ?*const fn (ctx: ?*anyopaque, steps: usize, max_steps_hit: bool) void = null,
};

pub const AgentMetrics = struct {
    runs: usize = 0,
    steps: usize = 0,
    tool_calls: usize = 0,
    tool_errors: usize = 0,
    tool_denied: usize = 0,
    max_steps_hits: usize = 0,
    budget_exhausted: usize = 0,
    canceled: usize = 0,

    pub fn toPrometheusFormat(self: AgentMetrics, allocator: std.mem.Allocator, name: []const u8) ![]u8 {
        return std.fmt.allocPrint(allocator,
            \\# TYPE zfinal_ai_agent_runs_total counter
            \\zfinal_ai_agent_runs_total{{agent="{s}"}} {d}
            \\# TYPE zfinal_ai_agent_steps_total counter
            \\zfinal_ai_agent_steps_total{{agent="{s}"}} {d}
            \\# TYPE zfinal_ai_agent_tool_calls_total counter
            \\zfinal_ai_agent_tool_calls_total{{agent="{s}"}} {d}
            \\# TYPE zfinal_ai_agent_tool_errors_total counter
            \\zfinal_ai_agent_tool_errors_total{{agent="{s}"}} {d}
            \\# TYPE zfinal_ai_agent_tool_denied_total counter
            \\zfinal_ai_agent_tool_denied_total{{agent="{s}"}} {d}
            \\# TYPE zfinal_ai_agent_budget_exhausted_total counter
            \\zfinal_ai_agent_budget_exhausted_total{{agent="{s}"}} {d}
            \\# TYPE zfinal_ai_agent_canceled_total counter
            \\zfinal_ai_agent_canceled_total{{agent="{s}"}} {d}
            \\
        , .{
            name, self.runs,
            name, self.steps,
            name, self.tool_calls,
            name, self.tool_errors,
            name, self.tool_denied,
            name, self.budget_exhausted,
            name, self.canceled,
        });
    }
};

pub const Agent = struct {
    provider: *AiProvider,
    registry: *SkillRegistry,
    system_prompt: []const u8 = "You are a helpful business agent. Prefer tools for factual lookups. When finished, reply with the final answer only.",
    allowlist: ?[]const []const u8 = null,
    tool_timeout_ms: ?u64 = null,
    hooks: AgentHooks = .{},
    metrics: AgentMetrics = .{},
    audit: ?*AgentAuditLog = null,
    retriever: ?Retriever = null,
    retrieve_top_k: usize = 5,
    quota: ?*TokenQuota = null,
    budget: ?*Budget = null,
    context: ?*ContextManager = null,
    handle: ?*AgentHandle = null,
    /// Optional durable run trail (one row per agent.run).
    run_audit: ?*RunAuditStore = null,
    /// Test/injection: when set, used instead of provider.chatWith.
    chat_override: ?*const fn (ctx: *anyopaque, messages: []const AiProvider.ChatMsg, opts: AiProvider.ChatOpts) anyerror!AiProvider.ChatResponse = null,
    chat_override_ctx: ?*anyopaque = null,

    pub fn run(
        self: *Agent,
        allocator: std.mem.Allocator,
        goal: []const u8,
        skill_ctx: *SkillContext,
        max_steps: usize,
    ) !AgentResult {
        const started = time_util.nowMillis();
        const result = self.runInner(allocator, goal, skill_ctx, max_steps) catch |err| {
            if (self.run_audit) |store| {
                const run_id = skill_ctx.run_id orelse "agent";
                store.record(.{
                    .run_id = run_id,
                    .kind = .agent,
                    .status = "failed",
                    .tenant_id = skill_ctx.tenant_id,
                    .steps = 0,
                    .duration_ms = time_util.nowMillis() - started,
                });
            }
            return err;
        };
        if (self.run_audit) |store| {
            const status: []const u8 = if (result.canceled)
                "canceled"
            else if (result.budget_exhausted)
                "budget_exhausted"
            else
                "completed";
            const run_id = skill_ctx.run_id orelse "agent";
            store.record(.{
                .run_id = run_id,
                .kind = .agent,
                .status = status,
                .tenant_id = skill_ctx.tenant_id,
                .steps = result.steps,
                .duration_ms = time_util.nowMillis() - started,
            });
        }
        return result;
    }

    fn runInner(
        self: *Agent,
        allocator: std.mem.Allocator,
        goal: []const u8,
        skill_ctx: *SkillContext,
        max_steps: usize,
    ) !AgentResult {
        if (max_steps == 0) return error.InvalidMaxSteps;
        self.metrics.runs += 1;
        if (self.audit) |log| {
            log.record(.run_start, "", goal, skill_ctx.tenant_id orelse 0, skill_ctx.user_id orelse 0);
        }

        const tools_json = try self.registry.toOpenAiFunctionsAlloc(allocator);
        defer allocator.free(tools_json);

        var messages = std.ArrayList(AiProvider.ChatMsg).empty;
        defer messages.deinit(allocator);

        var owned_strs = std.ArrayList([]const u8).empty;
        defer {
            for (owned_strs.items) |s| allocator.free(s);
            owned_strs.deinit(allocator);
        }

        var summary: ?[]const u8 = null;
        defer if (summary) |s| allocator.free(s);

        var system_content: []const u8 = self.system_prompt;
        if (self.retriever) |r| {
            if (r.retrieve(allocator, goal, self.retrieve_top_k)) |chunks| {
                defer r.free(allocator, chunks);
                if (chunks.len > 0) {
                    const ctx_block = try retriever_mod.KeywordRetriever.formatContext(allocator, chunks);
                    defer allocator.free(ctx_block);
                    const merged = try std.fmt.allocPrint(allocator, "{s}\n\n{s}", .{ self.system_prompt, ctx_block });
                    try owned_strs.append(allocator, merged);
                    system_content = merged;
                }
            } else |_| {}
        }

        try messages.append(allocator, .{ .role = "system", .content = system_content });
        try messages.append(allocator, .{ .role = "user", .content = goal });

        var owned_tool_call_slices = std.ArrayList([]AiProvider.ToolCall).empty;
        defer {
            for (owned_tool_call_slices.items) |slice| {
                for (slice) |tc| {
                    allocator.free(tc.id);
                    allocator.free(tc.name);
                    allocator.free(tc.arguments);
                }
                allocator.free(slice);
            }
            owned_tool_call_slices.deinit(allocator);
        }

        var steps: usize = 0;
        var budget_stopped = false;
        var canceled_stopped = false;
        while (steps < max_steps) : (steps += 1) {
            if (self.handle) |h| {
                if (h.isCanceled()) {
                    self.metrics.canceled += 1;
                    canceled_stopped = true;
                    break;
                }
                h.waitIfPaused();
                h.recordStep();
            }

            if (self.context) |cm| {
                if (cm.shouldCompact(messages.items)) {
                    const new_msgs = try cm.manage(allocator, messages.items, &summary);
                    messages.deinit(allocator);
                    messages = new_msgs;
                }
            }

            if (self.budget) |b| {
                const est = tokenizer.estimateMessages(messages.items);
                if (!b.tryConsume(est)) {
                    switch (b.mode) {
                        .stop => {
                            self.metrics.budget_exhausted += 1;
                            budget_stopped = true;
                            break;
                        },
                        .warn => {},
                    }
                }
            }

            var resp = if (self.chat_override) |cf|
                try cf(self.chat_override_ctx.?, messages.items, .{ .tools_json = tools_json })
            else
                try self.provider.chatWith(messages.items, .{ .tools_json = tools_json });
            defer self.provider.freeResponse(&resp);

            if (self.quota) |q| {
                try q.record(skill_ctx.tenant_id orelse 0, resp.prompt_tokens, resp.completion_tokens);
            }

            self.metrics.steps += 1;
            if (self.hooks.on_step) |cb| cb(self.hooks.ctx, steps + 1, resp.tool_calls.len);

            if (resp.tool_calls.len == 0) {
                if (self.hooks.on_finish) |cb| cb(self.hooks.ctx, steps + 1, false);
                if (self.audit) |log| {
                    log.record(.run_finish, "", resp.content, skill_ctx.tenant_id orelse 0, skill_ctx.user_id orelse 0);
                }
                const answer = try allocator.dupe(u8, resp.content);
                return .{
                    .answer = answer,
                    .steps = steps + 1,
                    .owned_answer = true,
                    .budget_exhausted = budget_stopped,
                    .canceled = canceled_stopped,
                };
            }

            const tc_copy = try allocator.alloc(AiProvider.ToolCall, resp.tool_calls.len);
            var tc_filled: usize = 0;
            errdefer {
                for (tc_copy[0..tc_filled]) |tc| {
                    allocator.free(tc.id);
                    allocator.free(tc.name);
                    allocator.free(tc.arguments);
                }
                allocator.free(tc_copy);
            }
            for (resp.tool_calls, 0..) |tc, i| {
                const id_c = try allocator.dupe(u8, tc.id);
                errdefer allocator.free(id_c);
                const name_c = try allocator.dupe(u8, tc.name);
                errdefer allocator.free(name_c);
                const args_c = try allocator.dupe(u8, tc.arguments);
                tc_copy[i] = .{ .id = id_c, .name = name_c, .arguments = args_c };
                tc_filled = i + 1;
            }
            try owned_tool_call_slices.append(allocator, tc_copy);

            const content_copy = try allocator.dupe(u8, resp.content);
            {
                errdefer allocator.free(content_copy);
                try owned_strs.append(allocator, content_copy);
            }
            try messages.append(allocator, .{
                .role = "assistant",
                .content = content_copy,
                .tool_calls = tc_copy,
            });

            for (tc_copy) |tc| {
                self.metrics.tool_calls += 1;

                if (self.hooks.on_tool_request) |cb| {
                    if (cb(self.hooks.ctx, tc.name, tc.arguments) == .deny) {
                        self.metrics.tool_denied += 1;
                        if (self.hooks.on_tool) |tcb| tcb(self.hooks.ctx, tc.name, false);
                        if (self.audit) |log| {
                            log.record(.tool_denied, tc.name, "denied", skill_ctx.tenant_id orelse 0, skill_ctx.user_id orelse 0);
                        }
                        const err_s = try allocator.dupe(u8, "{\"error\":\"ToolDenied\"}");
                        {
                            errdefer allocator.free(err_s);
                            try owned_strs.append(allocator, err_s);
                        }
                        const tid = try allocator.dupe(u8, tc.id);
                        {
                            errdefer allocator.free(tid);
                            try owned_strs.append(allocator, tid);
                        }
                        try messages.append(allocator, .{ .role = "tool", .tool_call_id = tid, .content = err_s });
                        continue;
                    }
                }

                var parsed_opt: ?std.json.Parsed(std.json.Value) = null;
                defer if (parsed_opt) |*p| p.deinit();

                const args_val: std.json.Value = blk: {
                    if (tc.arguments.len == 0 or std.mem.eql(u8, tc.arguments, "{}")) {
                        break :blk .{ .object = .{} };
                    }
                    const parsed = std.json.parseFromSlice(std.json.Value, allocator, tc.arguments, .{}) catch {
                        break :blk .{ .object = .{} };
                    };
                    parsed_opt = parsed;
                    break :blk parsed.value;
                };

                const result = self.registry.dispatchWith(tc.name, skill_ctx, args_val, .{
                    .allowlist = self.allowlist,
                    .timeout_ms = self.tool_timeout_ms,
                }) catch |err| {
                    self.metrics.tool_errors += 1;
                    if (self.hooks.on_tool) |cb| cb(self.hooks.ctx, tc.name, false);
                    if (self.audit) |log| {
                        log.record(.tool_err, tc.name, @errorName(err), skill_ctx.tenant_id orelse 0, skill_ctx.user_id orelse 0);
                    }
                    const err_s = try std.fmt.allocPrint(allocator, "{{\"error\":\"{s}\"}}", .{@errorName(err)});
                    {
                        errdefer allocator.free(err_s);
                        try owned_strs.append(allocator, err_s);
                    }
                    const tid = try allocator.dupe(u8, tc.id);
                    {
                        errdefer allocator.free(tid);
                        try owned_strs.append(allocator, tid);
                    }
                    try messages.append(allocator, .{ .role = "tool", .tool_call_id = tid, .content = err_s });
                    continue;
                };
                defer skill_mod.freeValue(skill_ctx.allocator, result);

                if (self.hooks.on_tool) |cb| cb(self.hooks.ctx, tc.name, true);
                if (self.audit) |log| {
                    log.record(.tool_ok, tc.name, "", skill_ctx.tenant_id orelse 0, skill_ctx.user_id orelse 0);
                }
                const result_s = try std.json.Stringify.valueAlloc(allocator, result, .{});
                {
                    errdefer allocator.free(result_s);
                    try owned_strs.append(allocator, result_s);
                }
                const tid = try allocator.dupe(u8, tc.id);
                {
                    errdefer allocator.free(tid);
                    try owned_strs.append(allocator, tid);
                }
                try messages.append(allocator, .{ .role = "tool", .tool_call_id = tid, .content = result_s });
            }
        }

        if (canceled_stopped) {
            if (self.hooks.on_finish) |cb| cb(self.hooks.ctx, steps, false);
            const msg = try allocator.dupe(u8, "Agent stopped: canceled");
            return .{ .answer = msg, .steps = steps, .owned_answer = true, .canceled = true };
        }
        if (budget_stopped) {
            if (self.hooks.on_finish) |cb| cb(self.hooks.ctx, steps, false);
            const msg = try allocator.dupe(u8, "Agent stopped: budget exhausted");
            return .{ .answer = msg, .steps = steps, .owned_answer = true, .budget_exhausted = true };
        }

        self.metrics.max_steps_hits += 1;
        if (self.hooks.on_finish) |cb| cb(self.hooks.ctx, steps, true);
        if (self.audit) |log| {
            log.record(.run_max_steps, "", "", skill_ctx.tenant_id orelse 0, skill_ctx.user_id orelse 0);
        }
        const fallback = try allocator.dupe(u8, "I reached the step limit before finishing.");
        return .{ .answer = fallback, .steps = steps, .owned_answer = true };
    }
};

test "Agent run with chat_override one tool then answer" {
    const allocator = std.testing.allocator;
    var reg = SkillRegistry.init(allocator, std.testing.io);
    defer reg.deinit();
    try reg.register(.{
        .name = "ping",
        .description = "pong",
        .parameters = &.{},
        .handler = struct {
            fn h(ctx: *SkillContext, _: std.json.Value) anyerror!std.json.Value {
                return .{ .string = try ctx.allocator.dupe(u8, "pong") };
            }
        }.h,
    });

    var http = try @import("../plugin/http_client.zig").HttpClient.init(allocator, "");
    defer http.deinit();
    var provider = AiProvider.init(allocator, &http, "http://x", "k", "m");
    defer provider.deinit();

    const Override = struct {
        step: usize = 0,
        fn chat(ctx: *anyopaque, _: []const AiProvider.ChatMsg, _: AiProvider.ChatOpts) anyerror!AiProvider.ChatResponse {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.step += 1;
            if (self.step == 1) {
                const tcs = try std.testing.allocator.alloc(AiProvider.ToolCall, 1);
                tcs[0] = .{
                    .id = try std.testing.allocator.dupe(u8, "1"),
                    .name = try std.testing.allocator.dupe(u8, "ping"),
                    .arguments = try std.testing.allocator.dupe(u8, "{}"),
                };
                return .{ .content = try std.testing.allocator.dupe(u8, ""), .tool_calls = tcs };
            }
            return .{ .content = try std.testing.allocator.dupe(u8, "done:pong") };
        }
    };
    var ov = Override{};

    var agent = Agent{
        .provider = &provider,
        .registry = &reg,
        .allowlist = &.{"ping"},
        .chat_override = Override.chat,
        .chat_override_ctx = &ov,
    };
    var skill_ctx = SkillContext{ .allocator = allocator };
    var result = try agent.run(allocator, "ping please", &skill_ctx, 5);
    defer result.deinit(allocator);
    try std.testing.expectEqualStrings("done:pong", result.answer);
    try std.testing.expect(result.steps >= 2);
}

test "Agent respects AgentHandle cancel" {
    const allocator = std.testing.allocator;
    var reg = SkillRegistry.init(allocator, std.testing.io);
    defer reg.deinit();

    var http = try @import("../plugin/http_client.zig").HttpClient.init(allocator, "");
    defer http.deinit();
    var provider = AiProvider.init(allocator, &http, "http://x", "k", "m");
    defer provider.deinit();

    var handle = AgentHandle.init();
    handle.requestCancel();

    const Override = struct {
        fn chat(_: *anyopaque, _: []const AiProvider.ChatMsg, _: AiProvider.ChatOpts) anyerror!AiProvider.ChatResponse {
            return error.ShouldNotCall;
        }
    };

    var agent = Agent{
        .provider = &provider,
        .registry = &reg,
        .handle = &handle,
        .chat_override = Override.chat,
        .chat_override_ctx = @ptrFromInt(1),
    };
    var skill_ctx = SkillContext{ .allocator = allocator };
    var result = try agent.run(allocator, "never", &skill_ctx, 5);
    defer result.deinit(allocator);
    try std.testing.expect(result.canceled);
    try std.testing.expectEqualStrings("Agent stopped: canceled", result.answer);
}
