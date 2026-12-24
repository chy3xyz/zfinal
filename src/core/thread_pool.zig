const std = @import("std");
const io_instance = @import("../io_instance.zig");

fn getIo() std.Io {
    return io_instance.io;
}

/// A fixed-size thread pool for request handling.
/// Workers block on a condition variable when idle (no busy-spin).
/// Shared mutable state is heap-allocated so returning `ThreadPool` by value
/// never leaves worker threads holding a dangling stack pointer.
pub const ThreadPool = struct {
    allocator: std.mem.Allocator,
    threads: []std.Thread,
    state: *State,

    const Task = struct {
        func: *const fn (*anyopaque) void,
        context: *anyopaque,
    };

    const State = struct {
        queue: TaskQueue,
        max_concurrent: usize,
        active_count: std.atomic.Value(usize),
        in_flight: std.atomic.Value(usize),
    };

    const TaskQueue = struct {
        mutex: std.Io.Mutex,
        cond: std.Io.Condition,
        items: std.ArrayList(Task),
        head: usize = 0,
        allocator: std.mem.Allocator,
        shutting_down: bool = false,

        pub fn init(allocator: std.mem.Allocator) TaskQueue {
            return .{
                .mutex = std.Io.Mutex.init,
                .cond = std.Io.Condition.init,
                .items = std.ArrayList(Task).empty,
                .head = 0,
                .allocator = allocator,
            };
        }

        pub fn deinit(self: *TaskQueue) void {
            self.items.deinit(self.allocator);
        }

        pub fn push(self: *TaskQueue, task: Task) !void {
            try self.mutex.lock(getIo());
            defer self.mutex.unlock(getIo());
            if (self.shutting_down) return error.PoolShuttingDown;
            try self.items.append(self.allocator, task);
            self.cond.signal(getIo());
        }

        /// Blocking FIFO pop. Waits on condition variable when queue is empty.
        /// Returns null when shutting down and drained.
        pub fn pop(self: *TaskQueue) ?Task {
            self.mutex.lockUncancelable(getIo());
            defer self.mutex.unlock(getIo());

            while (self.head >= self.items.items.len and !self.shutting_down) {
                self.cond.waitUncancelable(getIo(), &self.mutex);
            }

            if (self.head >= self.items.items.len) return null;
            const task = self.items.items[self.head];
            self.head += 1;
            if (self.head == self.items.items.len) {
                self.items.clearRetainingCapacity();
                self.head = 0;
            } else if (self.head >= 64 and self.head * 2 >= self.items.items.len) {
                const rem = self.items.items.len - self.head;
                std.mem.copyForwards(Task, self.items.items[0..rem], self.items.items[self.head..]);
                self.items.items.len = rem;
                self.head = 0;
            }
            return task;
        }

        pub fn signalShutdown(self: *TaskQueue) void {
            self.mutex.lockUncancelable(getIo());
            defer self.mutex.unlock(getIo());
            self.shutting_down = true;
            self.cond.broadcast(getIo());
        }
    };

    pub fn init(allocator: std.mem.Allocator, thread_count: usize, max_concurrent: usize) !ThreadPool {
        const state = try allocator.create(State);
        errdefer allocator.destroy(state);
        state.* = .{
            .queue = TaskQueue.init(allocator),
            .max_concurrent = max_concurrent,
            .active_count = std.atomic.Value(usize).init(0),
            .in_flight = std.atomic.Value(usize).init(0),
        };
        errdefer state.queue.deinit();

        const threads = try allocator.alloc(std.Thread, thread_count);
        errdefer allocator.free(threads);

        var spawned: usize = 0;
        errdefer {
            state.queue.signalShutdown();
            for (threads[0..spawned]) |t| t.join();
        }
        for (0..thread_count) |i| {
            threads[i] = try std.Thread.spawn(.{}, workerLoop, .{ state, i });
            spawned += 1;
        }

        return .{
            .allocator = allocator,
            .threads = threads,
            .state = state,
        };
    }

    pub fn deinit(self: *ThreadPool) void {
        // Signal shutdown to all waiting threads
        self.state.queue.signalShutdown();

        // Join all threads
        for (self.threads) |thread| {
            thread.join();
        }

        self.allocator.free(self.threads);
        self.state.queue.deinit();
        self.allocator.destroy(self.state);
    }

    fn tryReserveSlot(self: *ThreadPool) bool {
        while (true) {
            const cur = self.state.in_flight.load(.acquire);
            if (cur >= self.state.max_concurrent) return false;
            if (self.state.in_flight.cmpxchgWeak(cur, cur + 1, .acq_rel, .acquire) == null) {
                return true;
            }
        }
    }

    pub fn submit(self: *ThreadPool, comptime Func: type, context: *anyopaque) !void {
        if (!self.tryReserveSlot()) return error.TooManyRequests;
        errdefer _ = self.state.in_flight.fetchSub(1, .acq_rel);

        const wrapper = struct {
            fn call(ctx: *anyopaque) void {
                const typed_ctx: *Func = @ptrCast(@alignCast(ctx));
                typed_ctx.run();
            }
        }.call;

        try self.state.queue.push(.{
            .func = wrapper,
            .context = context,
        });
    }

    pub fn submitRaw(self: *ThreadPool, func: *const fn (*anyopaque) void, context: *anyopaque) !void {
        if (!self.tryReserveSlot()) return error.TooManyRequests;
        errdefer _ = self.state.in_flight.fetchSub(1, .acq_rel);

        try self.state.queue.push(.{
            .func = func,
            .context = context,
        });
    }

    fn workerLoop(state: *State, worker_id: usize) void {
        _ = worker_id;
        while (true) {
            // Blocking pop — waits on condition variable, zero CPU when idle.
            const task = state.queue.pop() orelse break;

            _ = state.active_count.fetchAdd(1, .monotonic);
            task.func(task.context);
            _ = state.active_count.fetchSub(1, .monotonic);
            _ = state.in_flight.fetchSub(1, .acq_rel);
        }
    }
};

test "thread pool basic" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var pool = try ThreadPool.init(allocator, 2, 10);
    defer pool.deinit();

    const Counter = struct {
        counter: std.atomic.Value(usize),

        pub fn run(self: *@This()) void {
            _ = self.counter.fetchAdd(1, .acq_rel);
        }
    };

    var ctx = Counter{ .counter = std.atomic.Value(usize).init(0) };

    for (0..10) |_| {
        try pool.submit(Counter, &ctx);
    }

    // Drain by shutting down in deinit (wait until all 10 complete).
    var spins: usize = 0;
    while (ctx.counter.load(.acquire) < 10 and spins < 200) : (spins += 1) {
        std.Io.sleep(getIo(), std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }

    try std.testing.expectEqual(@as(usize, 10), ctx.counter.load(.acquire));
}
