const std = @import("std");
const TimeKit = @import("../kit/time_kit.zig").TimeKit;

/// Cron expression parser
/// Format: minute hour day_of_month month day_of_week
/// Supports: * (any), */n (step), n (specific), n-m (range), n,m (list)
pub const CronExpression = struct {
    minutes: [60]bool,
    hours: [24]bool,
    days_of_month: [32]bool,
    months: [13]bool,
    days_of_week: [7]bool,

    const Self = @This();

    /// Parse cron expression string
    pub fn parse(allocator: std.mem.Allocator, expr: []const u8) !CronExpression {
        var cron = CronExpression{
            .minutes = undefined,
            .hours = undefined,
            .days_of_month = undefined,
            .months = undefined,
            .days_of_week = undefined,
        };

        // Initialize all to false
        @memset(&cron.minutes, false);
        @memset(&cron.hours, false);
        @memset(&cron.days_of_month, false);
        @memset(&cron.months, false);
        @memset(&cron.days_of_week, false);

        // Split expression into parts
        var parts = std.ArrayList([]const u8).empty;
        defer parts.deinit(allocator);

        var it = std.mem.splitScalar(u8, expr, ' ');
        while (it.next()) |part| {
            if (part.len > 0) {
                try parts.append(allocator, part);
            }
        }

        if (parts.items.len != 5) return error.InvalidCronExpression;

        try parseField(parts.items[0], 0, 59, &cron.minutes);
        try parseField(parts.items[1], 0, 23, &cron.hours);
        try parseField(parts.items[2], 1, 31, &cron.days_of_month);
        try parseField(parts.items[3], 1, 12, &cron.months);
        try parseField(parts.items[4], 0, 6, &cron.days_of_week);

        return cron;
    }

    /// Parse a single cron field (supports lists combining *, */n, n-m, n-m/k, n).
    fn parseField(field: []const u8, min: usize, max: usize, result: []bool) !void {
        if (field.len == 0) return error.InvalidCronExpression;
        var list_it = std.mem.splitScalar(u8, field, ',');
        var matched_any = false;
        while (list_it.next()) |raw_item| {
            if (raw_item.len == 0) return error.InvalidCronExpression;

            var range_part = raw_item;
            var step: usize = 1;
            if (std.mem.indexOfScalar(u8, raw_item, '/')) |slash| {
                range_part = raw_item[0..slash];
                step = std.fmt.parseInt(usize, raw_item[slash + 1 ..], 10) catch return error.InvalidStep;
                if (step == 0) return error.InvalidStep;
            }

            var start: usize = min;
            var end: usize = max;
            if (std.mem.eql(u8, range_part, "*")) {
                start = min;
                end = max;
            } else if (std.mem.indexOfScalar(u8, range_part, '-')) |dash| {
                start = std.fmt.parseInt(usize, range_part[0..dash], 10) catch return error.InvalidCronExpression;
                end = std.fmt.parseInt(usize, range_part[dash + 1 ..], 10) catch return error.InvalidCronExpression;
                if (start < min or end > max or start > end) return error.InvalidCronExpression;
            } else {
                const val = std.fmt.parseInt(usize, range_part, 10) catch return error.InvalidCronExpression;
                if (val < min or val > max) return error.InvalidCronExpression;
                start = val;
                end = if (std.mem.indexOfScalar(u8, raw_item, '/') != null) max else val;
            }

            var i: usize = start;
            while (i <= end) {
                result[i] = true;
                matched_any = true;
                i = std.math.add(usize, i, step) catch break;
            }
        }
        if (!matched_any) return error.InvalidCronExpression;
    }

    /// Check if the cron expression matches the given time
    pub fn matches(self: *const Self, timestamp: i64) bool {
        if (timestamp < 0) return false;

        const secs: u64 = @intCast(timestamp);
        const minutes = (secs / 60) % 60;
        const hours = (secs / 3600) % 24;

        // Use proper calendar math via std lib
        const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = @intCast(timestamp) };
        const year_day = epoch_seconds.getEpochDay().calculateYearDay();
        const month_day = year_day.calculateMonthDay();
        const month = month_day.month.numeric();
        const day_of_month = month_day.day_index + 1;

        // Cron day-of-week: 0=Sun, 1=Mon, ..., 6=Sat.
        // EpochDay(0) = 1970-01-01 = Thursday. Thu=4 in cron notation.
        const day_of_week: u8 = @intCast((@as(u64, epoch_seconds.getEpochDay().day) + 4) % 7);

        if (!self.minutes[minutes]) return false;
        if (!self.hours[hours]) return false;
        if (!self.days_of_month[day_of_month]) return false;
        if (!self.months[month]) return false;
        if (!self.days_of_week[day_of_week]) return false;

        return true;
    }

    /// Get next run time after the given timestamp. Returns null if no match found within 1 year.
    pub fn nextRun(self: *const Self, timestamp: i64) ?i64 {
        if (!self.isValid()) return null;
        var ts = timestamp;
        const max_iterations: usize = 60 * 24 * 366; // Max 1 year ahead (in minutes)

        var iterations: usize = 0;
        while (iterations < max_iterations) : (iterations += 1) {
            ts = std.math.add(i64, ts, 60) catch return null;
            if (self.matches(ts)) return ts;
        }

        return null; // No match found
    }

    /// Validate cron expression
    pub fn isValid(self: *const Self) bool {
        var has_minute = false;
        var has_hour = false;
        var has_day_of_month = false;
        var has_month = false;
        var has_day_of_week = false;

        for (self.minutes) |v| {
            if (v) has_minute = true;
        }
        for (self.hours) |v| {
            if (v) has_hour = true;
        }
        for (self.days_of_month) |v| {
            if (v) has_day_of_month = true;
        }
        for (self.months) |v| {
            if (v) has_month = true;
        }
        for (self.days_of_week) |v| {
            if (v) has_day_of_week = true;
        }

        return has_minute and has_hour and has_day_of_month and has_month and has_day_of_week;
    }

    /// Format cron expression as string
    pub fn format(self: *const Self, allocator: std.mem.Allocator) ![]const u8 {
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(allocator);

        try self.formatField(&buf, allocator, &self.minutes);
        try buf.append(allocator, ' ');
        try self.formatField(&buf, allocator, &self.hours);
        try buf.append(allocator, ' ');
        try self.formatField(&buf, allocator, &self.days_of_month);
        try buf.append(allocator, ' ');
        try self.formatField(&buf, allocator, &self.months);
        try buf.append(allocator, ' ');
        try self.formatField(&buf, allocator, &self.days_of_week);

        return buf.toOwnedSlice(allocator);
    }

    fn formatField(self: *const Self, buf: *std.ArrayList(u8), allocator: std.mem.Allocator, field: []const bool) !void {
        _ = self;
        var first = true;
        var num_buf: [24]u8 = undefined;
        var i: usize = 0;
        while (i < field.len) : (i += 1) {
            if (field[i]) {
                if (!first) try buf.append(allocator, ',');
                const num = try std.fmt.bufPrint(&num_buf, "{d}", .{i});
                try buf.appendSlice(allocator, num);
                first = false;
            }
        }
        if (first) try buf.append(allocator, '*');
    }
};

/// Cron job definition
pub const CronJob = struct {
    name: []const u8,
    schedule: CronExpression,
    schedule_str: []const u8,
    /// Nullary task (legacy). Prefer `ctx_task` when the job needs userdata.
    task: ?*const fn () void = null,
    ctx_task: ?*const fn (*anyopaque) void = null,
    context: ?*anyopaque = null,
    last_run: i64,
    next_run: ?i64,
    allocator: std.mem.Allocator,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, name: []const u8, cron_expr: []const u8, task: *const fn () void) !Self {
        const parsed = try CronExpression.parse(allocator, cron_expr);

        const now = TimeKit.now();
        const next_run = parsed.nextRun(now) orelse return error.InvalidCronExpression;

        const name_copy = try allocator.dupe(u8, name);
        errdefer allocator.free(name_copy);
        const expr_copy = try allocator.dupe(u8, cron_expr);
        errdefer allocator.free(expr_copy);

        return Self{
            .name = name_copy,
            .schedule = parsed,
            .schedule_str = expr_copy,
            .task = task,
            .last_run = 0,
            .next_run = next_run,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Self) void {
        self.allocator.free(self.name);
        self.allocator.free(self.schedule_str);
    }

    /// Check if job should run now
    pub fn shouldRun(self: *Self) bool {
        const next = self.next_run orelse return false;
        const now = TimeKit.now();
        return now >= next;
    }

    /// Execute the job
    pub fn run(self: *Self) void {
        const now = TimeKit.now();
        self.last_run = now;
        self.next_run = self.schedule.nextRun(now);
        if (self.ctx_task) |t| {
            t(self.context orelse unreachable);
        } else if (self.task) |t| {
            t();
        }
    }
};

/// Cron plugin for ZFinal
pub const CronPlugin = struct {
    jobs: std.ArrayList(CronJob),
    allocator: std.mem.Allocator,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator) Self {
        return Self{
            .jobs = std.ArrayList(CronJob).empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Self) void {
        for (self.jobs.items) |*job| {
            job.deinit();
        }
        self.jobs.deinit(self.allocator);
    }

    /// Schedule a new cron job (nullary callback).
    pub fn schedule(self: *Self, name: []const u8, cron_expr: []const u8, task: *const fn () void) !void {
        const parsed = try CronExpression.parse(self.allocator, cron_expr);

        const now = TimeKit.now();
        const next_run = parsed.nextRun(now) orelse return error.InvalidCronExpression;

        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);
        const expr_copy = try self.allocator.dupe(u8, cron_expr);
        errdefer self.allocator.free(expr_copy);

        const job = CronJob{
            .name = name_copy,
            .schedule = parsed,
            .schedule_str = expr_copy,
            .task = task,
            .last_run = 0,
            .next_run = next_run,
            .allocator = self.allocator,
        };

        try self.jobs.append(self.allocator, job);
    }

    /// Schedule a job with userdata context (for AI schedule skills / DI).
    pub fn scheduleWith(
        self: *Self,
        name: []const u8,
        cron_expr: []const u8,
        task: *const fn (*anyopaque) void,
        context: *anyopaque,
    ) !void {
        const parsed = try CronExpression.parse(self.allocator, cron_expr);

        const now = TimeKit.now();
        const next_run = parsed.nextRun(now) orelse return error.InvalidCronExpression;

        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);
        const expr_copy = try self.allocator.dupe(u8, cron_expr);
        errdefer self.allocator.free(expr_copy);

        const job = CronJob{
            .name = name_copy,
            .schedule = parsed,
            .schedule_str = expr_copy,
            .ctx_task = task,
            .context = context,
            .last_run = 0,
            .next_run = next_run,
            .allocator = self.allocator,
        };

        try self.jobs.append(self.allocator, job);
    }

    pub fn jobCount(self: *const Self) usize {
        return self.jobs.items.len;
    }

    /// Caller owns the returned slice and each name string.
    pub fn listJobNames(self: *Self, allocator: std.mem.Allocator) ![][]const u8 {
        var names = try allocator.alloc([]const u8, self.jobs.items.len);
        var filled: usize = 0;
        errdefer {
            for (names[0..filled]) |n| allocator.free(n);
            allocator.free(names);
        }
        for (self.jobs.items, 0..) |job, i| {
            names[i] = try allocator.dupe(u8, job.name);
            filled = i + 1;
        }
        return names;
    }

    /// Remove a job by name
    pub fn remove(self: *Self, name: []const u8) !void {
        for (self.jobs.items, 0..) |job, idx| {
            if (std.mem.eql(u8, job.name, name)) {
                var removed = self.jobs.swapRemove(idx);
                removed.deinit();
                return;
            }
        }
        return error.JobNotFound;
    }

    /// True if a job was removed.
    pub fn cancelJob(self: *Self, name: []const u8) bool {
        self.remove(name) catch return false;
        return true;
    }

    /// Get next job to run
    pub fn getNextJob(self: *Self) ?*CronJob {
        var earliest: ?*CronJob = null;
        var earliest_time: ?i64 = null;

        for (self.jobs.items) |*job| {
            const run_time = job.next_run orelse continue;
            if (earliest_time == null or run_time < earliest_time.?) {
                earliest_time = run_time;
                earliest = job;
            }
        }

        return earliest;
    }

    /// Check and run due jobs
    pub fn tick(self: *Self) void {
        for (self.jobs.items) |*job| {
            if (job.shouldRun()) {
                job.run();
            }
        }
    }
};

test "cron expression parse - any" {
    const allocator = std.testing.allocator;
    const cron = try CronExpression.parse(allocator, "* * * * *");

    // All minutes should be set (0-59)
    var i: usize = 0;
    while (i < 60) : (i += 1) {
        try std.testing.expect(cron.minutes[i]);
    }
    // All hours should be set (0-23)
    i = 0;
    while (i < 24) : (i += 1) {
        try std.testing.expect(cron.hours[i]);
    }
}

test "cron expression parse - specific" {
    const allocator = std.testing.allocator;
    const cron = try CronExpression.parse(allocator, "30 14 * * *");

    try std.testing.expect(cron.minutes[30]);
    try std.testing.expect(cron.hours[14]);
}

test "cron expression parse - step" {
    const allocator = std.testing.allocator;
    const cron = try CronExpression.parse(allocator, "*/15 * * * *");

    try std.testing.expect(cron.minutes[0]);
    try std.testing.expect(cron.minutes[15]);
    try std.testing.expect(cron.minutes[30]);
    try std.testing.expect(cron.minutes[45]);
}

test "cron expression parse - range" {
    const allocator = std.testing.allocator;
    const cron = try CronExpression.parse(allocator, "0 9-17 * * 1-5");

    try std.testing.expect(cron.minutes[0]);
    try std.testing.expect(cron.hours[9]);
    try std.testing.expect(cron.hours[12]);
    try std.testing.expect(cron.hours[17]);
    try std.testing.expect(cron.days_of_week[1]);
    try std.testing.expect(cron.days_of_week[5]);
}

test "cron expression parse - list" {
    const allocator = std.testing.allocator;
    const cron = try CronExpression.parse(allocator, "0,30 * * * *");

    try std.testing.expect(cron.minutes[0]);
    try std.testing.expect(cron.minutes[30]);
}

test "cron expression invalid" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidCronExpression, CronExpression.parse(allocator, "invalid"));
    // Out-of-range values & inverted ranges must be rejected instead of producing empty schedules
    try std.testing.expectError(error.InvalidCronExpression, CronExpression.parse(allocator, "99 * * * *"));
    try std.testing.expectError(error.InvalidCronExpression, CronExpression.parse(allocator, "0 0 0-5 * *"));
    try std.testing.expectError(error.InvalidCronExpression, CronExpression.parse(allocator, "0 17-9 * * *"));
    // Huge step must not overflow usize
    const huge_step = try CronExpression.parse(allocator, "*/18446744073709551615 * * * *");
    try std.testing.expect(huge_step.minutes[0]);
    try std.testing.expect(!huge_step.minutes[1]);
    // Combined list + range works and formats cleanly on Zig 0.17
    const combo = try CronExpression.parse(allocator, "0,15-16 9 * * *");
    const formatted = try combo.format(allocator);
    defer allocator.free(formatted);
    try std.testing.expect(std.mem.startsWith(u8, formatted, "0,15,16 9 "));
}
