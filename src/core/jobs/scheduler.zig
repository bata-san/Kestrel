const std = @import("std");
const profiler = @import("../profiler.zig");
const builtin = @import("builtin");
const Arena = @import("../memory/arena.zig").Arena;
const CountingAllocator = @import("../memory/counting.zig").CountingAllocator;
const log = @import("../log.zig");
const thread = @import("platform").thread;
const WorkStealingDeque = @import("deque.zig").WorkStealingDeque;
const MpmcQueue = @import("queue.zig").MpmcQueue;

pub const max_inline_bytes: usize = 64;

pub const JobFn = *const fn (data: *anyopaque) void;

/// Value-typed job descriptor with up to 64 bytes of inline payload (16-byte aligned).
pub const JobDesc = struct {
    func: JobFn,
    data: [max_inline_bytes]u8 align(16) = @splat(0),

    /// Construct a typed job descriptor storing `payload` inline.
    pub fn init(comptime T: type, comptime func: fn (*T) void, payload: T) JobDesc {
        comptime {
            if (@sizeOf(T) > max_inline_bytes) {
                @compileError("Job payload exceeds 64-byte inline storage limit");
            }
            if (@alignOf(T) > 16) {
                @compileError("Job payload alignment exceeds 16 bytes");
            }
        }
        const Adapter = struct {
            fn call(raw: *anyopaque) void {
                const typed: *T = @ptrCast(@alignCast(raw));
                func(typed);
            }
        };
        var desc = JobDesc{ .func = Adapter.call };
        if (@sizeOf(T) > 0) {
            const bytes = std.mem.asBytes(&payload);
            @memcpy(desc.data[0..bytes.len], bytes);
        }
        return desc;
    }

    /// Construct a job descriptor passing a raw pointer inside the inline payload.
    pub fn fromPtr(func: JobFn, ptr: *anyopaque) JobDesc {
        const Wrapper = struct {
            target: JobFn,
            ptr: *anyopaque,
        };
        const Adapter = struct {
            fn call(raw: *anyopaque) void {
                const w: *Wrapper = @ptrCast(@alignCast(raw));
                w.target(w.ptr);
            }
        };
        var desc = JobDesc{ .func = Adapter.call };
        const w = Wrapper{ .target = func, .ptr = ptr };
        const bytes = std.mem.asBytes(&w);
        @memcpy(desc.data[0..bytes.len], bytes);
        return desc;
    }
};

/// Atomic dependency counter shared between submitted jobs and waiting threads.
pub const Counter = struct {
    count: std.atomic.Value(u32) = .init(0),

    pub fn isZero(self: *const Counter) bool {
        return self.count.load(.acquire) == 0;
    }

    pub fn value(self: *const Counter) u32 {
        return self.count.load(.acquire);
    }
};

pub const Config = struct {
    /// Number of background worker threads. null defaults to max(0, physical_cores - 1).
    worker_count: ?u32 = null,
    /// Fixed capacity of the job pool (must be a power of two).
    job_pool_capacity: usize = 16384,
    /// Per-worker Chase-Lev deque capacity (must be a power of two).
    deque_capacity: usize = 4096,
    /// Global MPMC injection queue capacity (must be a power of two).
    global_queue_capacity: usize = 16384,
    /// Worker thread stack size in bytes (0 uses OS default).
    worker_stack_size: usize = 0,
    /// Prefer performance cores on hybrid CPUs via SetThreadSelectedCpuSets.
    pin_to_p_cores: bool = true,
};

const JobSlot = struct {
    func: JobFn,
    counter: ?*Counter,
    data: [max_inline_bytes]u8 align(16),
};

const Worker = struct {
    scheduler: *Scheduler,
    index: u32,
    os_thread: thread.Thread = undefined,
    deque: WorkStealingDeque(u32),
};

threadlocal var tls_scheduler: ?*Scheduler = null;
threadlocal var tls_worker_index: ?u32 = null;
threadlocal var tls_rng_state: u32 = 0;

pub const Scheduler = struct {
    topology: thread.CpuTopology,
    worker_count: u32,
    workers: []Worker,
    job_pool: []JobSlot,
    free_slots: MpmcQueue(u32),
    global_queue: MpmcQueue(u32),

    shutdown: std.atomic.Value(bool) align(64) = .init(false),
    wake_epoch: std.atomic.Value(u32) align(64) = .init(0),
    sleeping_workers: std.atomic.Value(u32) align(64) = .init(0),

    /// Allocate all scheduler structures from `arena` and spawn background workers.
    /// Zero heap allocations occur after initialization.
    pub fn init(arena: *Arena, config: Config) error{
        OutOfMemory,
        InvalidCapacity,
        UnsupportedPlatform,
        SpawnFailed,
    }!*Scheduler {
        const topo = thread.queryCpuTopology();
        const worker_count: u32 = config.worker_count orelse
            if (topo.physical_cores > 1) topo.physical_cores - 1 else 0;

        const self = try arena.create(Scheduler);
        self.* = .{
            .topology = topo,
            .worker_count = worker_count,
            .workers = try arena.allocSlice(Worker, worker_count),
            .job_pool = try arena.allocSlice(JobSlot, config.job_pool_capacity),
            .free_slots = try MpmcQueue(u32).init(arena, config.job_pool_capacity),
            .global_queue = try MpmcQueue(u32).init(arena, config.global_queue_capacity),
        };

        for (0..config.job_pool_capacity) |i| {
            self.free_slots.enqueue(@intCast(i)) catch unreachable;
        }

        for (self.workers, 0..) |*worker, i| {
            worker.* = .{
                .scheduler = self,
                .index = @intCast(i),
                .deque = try WorkStealingDeque(u32).init(arena, config.deque_capacity),
            };
        }

        const p_cores = topo.pCoreCpuSets();
        const use_p_cores = config.pin_to_p_cores and topo.is_hybrid and p_cores.len > 0;

        var spawned: usize = 0;
        errdefer {
            self.shutdown.store(true, .release);
            _ = self.wake_epoch.fetchAdd(1, .release);
            thread.wakeByAddressAll(&self.wake_epoch.raw);
            for (self.workers[0..spawned]) |*w| {
                w.os_thread.join();
            }
        }

        for (self.workers, 0..) |*worker, i| {
            worker.os_thread = try thread.spawn(workerEntry, worker, config.worker_stack_size);
            spawned += 1;

            var name_buf: [32]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buf, "kestrel-worker-{d}", .{i}) catch "kestrel-worker";
            worker.os_thread.setName(name);

            if (use_p_cores) {
                _ = worker.os_thread.setSelectedCpuSets(p_cores);
            }
        }

        if (!builtin.is_test) {
            log.write(.debug, .jobs, .{
                .event = .init,
                .workers = worker_count,
                .physical_cores = topo.physical_cores,
                .hybrid = topo.is_hybrid,
                .p_cores = topo.p_core_count,
            });
        }

        return self;
    }

    /// Wake all workers and join them cleanly.
    pub fn deinit(self: *Scheduler) void {
        self.shutdown.store(true, .release);
        _ = self.wake_epoch.fetchAdd(1, .release);
        thread.wakeByAddressAll(&self.wake_epoch.raw);

        for (self.workers) |*worker| {
            worker.os_thread.join();
        }
    }

    /// Submit a slice of jobs associated with an optional dependency counter.
    pub fn run(self: *Scheduler, jobs: []const JobDesc, counter: ?*Counter) error{ JobPoolExhausted, QueueFull }!void {
        if (jobs.len == 0) return;

        if (counter) |c| {
            // Release ensures any caller state prepared before `run` is ordered before
            // workers observe and decrement the counter.
            _ = c.count.fetchAdd(@intCast(jobs.len), .release);
        }

        const local_worker = self.currentWorkerIndex();
        var submitted: usize = 0;
        errdefer {
            if (counter) |c| {
                const not_submitted: u32 = @intCast(jobs.len - submitted);
                if (not_submitted > 0) {
                    const prev = c.count.fetchSub(not_submitted, .acq_rel);
                    if (prev == not_submitted) {
                        thread.wakeByAddressAll(&c.count.raw);
                    }
                }
            }
        }

        for (jobs) |job| {
            const slot_idx = self.allocSlotWithHelp() orelse return error.JobPoolExhausted;
            self.job_pool[slot_idx] = .{
                .func = job.func,
                .counter = counter,
                .data = job.data,
            };
            self.enqueueSlot(slot_idx, local_worker) catch {
                // Return unused slot to freelist before propagating QueueFull.
                self.free_slots.enqueue(slot_idx) catch unreachable;
                return error.QueueFull;
            };
            submitted += 1;
        }

        if (jobs.len == 1) {
            self.wakeOne();
        } else {
            self.wakeAll();
        }
    }

    /// Submit a single job.
    pub fn runOne(self: *Scheduler, job: JobDesc, counter: ?*Counter) error{ JobPoolExhausted, QueueFull }!void {
        const single = [1]JobDesc{job};
        try self.run(&single, counter);
    }

    /// Wait until `counter` reaches zero while helping execute other queued jobs.
    pub fn wait(self: *Scheduler, counter: *Counter) void {
        while (counter.count.load(.acquire) != 0) {
            if (self.tryExecuteOne()) continue;

            // Brief spin before sleeping to avoid kernel transitions on short jobs.
            var spun: u32 = 0;
            while (spun < 32) : (spun += 1) {
                if (counter.count.load(.acquire) == 0) return;
                std.atomic.spinLoopHint();
            }

            if (self.tryExecuteOne()) continue;

            const observed = counter.count.load(.acquire);
            if (observed == 0) return;
            // Use a short 1ms timeout so the waiting thread can also pick up newly
            // injected work if another thread spawns child jobs.
            _ = thread.waitOnAddress(&counter.count.raw, &observed, @sizeOf(u32), 1);
        }
    }

    /// Execute `func(ctx, start, end)` across `[0, count)` in parallel chunks.
    /// `grain == null` selects a heuristic chunk size based on `count` and participating threads.
    pub fn parallelFor(
        self: *Scheduler,
        count: usize,
        grain: ?usize,
        ctx: anytype,
        comptime func: fn (@TypeOf(ctx), usize, usize) void,
    ) void {
        if (count == 0) return;

        const total_threads: usize = @as(usize, self.worker_count) + 1;
        const effective_grain = grain orelse defaultGrain(count, total_threads);
        std.debug.assert(effective_grain > 0);

        if (count <= effective_grain or self.worker_count == 0) {
            func(ctx, 0, count);
            return;
        }

        const CtxType = @TypeOf(ctx);
        const Shared = struct {
            next: std.atomic.Value(usize) align(64),
            count: usize,
            grain: usize,
            ctx: CtxType,

            fn drain(s: *@This()) void {
                while (true) {
                    const start = s.next.fetchAdd(s.grain, .monotonic);
                    if (start >= s.count) break;
                    const end = @min(start + s.grain, s.count);
                    func(s.ctx, start, end);
                }
            }
        };

        const Payload = struct {
            shared: *Shared,
        };

        const runner = struct {
            fn call(p: *Payload) void {
                p.shared.drain();
            }
        }.call;

        var shared = Shared{
            .next = .init(0),
            .count = count,
            .grain = effective_grain,
            .ctx = ctx,
        };

        const total_chunks = (count + effective_grain - 1) / effective_grain;
        const max_tasks: usize = 256;
        // Launch up to worker_count helper tasks (the calling thread also participates).
        const helper_tasks = @min(@min(total_chunks - 1, @as(usize, self.worker_count)), max_tasks);

        var descs: [max_tasks]JobDesc = undefined;
        for (0..helper_tasks) |i| {
            descs[i] = JobDesc.init(Payload, runner, .{ .shared = &shared });
        }

        var counter = Counter{};
        self.run(descs[0..helper_tasks], &counter) catch {
            // Fallback: if queues are saturated, finish remaining chunks on the caller.
            shared.drain();
            self.wait(&counter);
            return;
        };

        // Calling thread immediately participates in draining chunks.
        shared.drain();
        self.wait(&counter);
    }

    pub fn defaultGrain(count: usize, total_threads: usize) usize {
        if (count == 0) return 1;
        const threads = @max(@as(usize, 1), total_threads);
        const target_chunks = threads * 4;
        const by_chunks = (count + target_chunks - 1) / target_chunks;
        if (count >= 4096) return @max(@as(usize, 64), by_chunks);
        return @max(@as(usize, 1), by_chunks);
    }

    fn currentWorkerIndex(self: *Scheduler) ?u32 {
        if (tls_scheduler == self) return tls_worker_index;
        return null;
    }

    fn allocSlotWithHelp(self: *Scheduler) ?u32 {
        if (self.free_slots.dequeue()) |idx| return idx;
        // Pool is temporarily full: execute existing jobs to free slots before failing.
        var attempts: u32 = 0;
        while (attempts < 64) : (attempts += 1) {
            if (!self.tryExecuteOne()) {
                std.atomic.spinLoopHint();
            }
            if (self.free_slots.dequeue()) |idx| return idx;
        }
        return null;
    }

    fn enqueueSlot(self: *Scheduler, slot_idx: u32, local_worker: ?u32) error{QueueFull}!void {
        if (local_worker) |idx| {
            self.workers[idx].deque.push(slot_idx) catch {
                // Local deque full: spill to global MPMC queue.
                self.global_queue.enqueue(slot_idx) catch return error.QueueFull;
            };
        } else {
            self.global_queue.enqueue(slot_idx) catch return error.QueueFull;
        }
    }

    fn tryExecuteOne(self: *Scheduler) bool {
        const slot_idx = self.acquireWork() orelse return false;
        self.executeJob(slot_idx);
        return true;
    }

    fn acquireWork(self: *Scheduler) ?u32 {
        const local_idx = self.currentWorkerIndex();

        // 1. Pop from own local deque (LIFO for cache locality).
        if (local_idx) |idx| {
            if (self.workers[idx].deque.pop()) |slot| return slot;
        }

        // 2. Dequeue from global injection queue.
        if (self.global_queue.dequeue()) |slot| return slot;

        // 3. Steal from another worker's deque (FIFO for larger granularity).
        if (self.worker_count > 0) {
            const start = self.nextRandom() % self.worker_count;
            var offset: u32 = 0;
            while (offset < self.worker_count) : (offset += 1) {
                const victim = (start + offset) % self.worker_count;
                if (local_idx != null and victim == local_idx.?) continue;

                switch (self.workers[victim].deque.steal()) {
                    .success => |slot| return slot,
                    .abort => {
                        // Contention on victim: retry once immediately.
                        switch (self.workers[victim].deque.steal()) {
                            .success => |slot| return slot,
                            .empty, .abort => {},
                        }
                    },
                    .empty => {},
                }
            }
        }

        return null;
    }

    fn executeJob(self: *Scheduler, slot_idx: u32) void {
        const slot = &self.job_pool[slot_idx];
        const func = slot.func;
        const counter = slot.counter;
        // Copy 64-byte inline payload onto stack and return the pool slot immediately,
        // so nested job submissions never starve the fixed-capacity pool.
        var local_data align(16) = slot.data;
        self.free_slots.enqueue(slot_idx) catch unreachable;

        {
            const zone = profiler.zoneAt("Job", @src());
            defer zone.end();
            func(@ptrCast(&local_data));
        }

        if (counter) |c| {
            // acq_rel publishes all memory writes performed by `func` to any thread
            // that observes the counter reaching zero via an acquire load.
            const prev = c.count.fetchSub(1, .acq_rel);
            std.debug.assert(prev > 0);
            if (prev == 1) {
                thread.wakeByAddressAll(&c.count.raw);
            }
        }
    }

    fn wakeOne(self: *Scheduler) void {
        // seq_cst pairs with the worker's seq_cst fetchAdd on `sleeping_workers`
        // to prevent lost wakeups.
        if (self.sleeping_workers.load(.seq_cst) > 0) {
            _ = self.wake_epoch.fetchAdd(1, .release);
            thread.wakeByAddressSingle(&self.wake_epoch.raw);
        }
    }

    fn wakeAll(self: *Scheduler) void {
        if (self.sleeping_workers.load(.seq_cst) > 0) {
            _ = self.wake_epoch.fetchAdd(1, .release);
            thread.wakeByAddressAll(&self.wake_epoch.raw);
        }
    }

    fn nextRandom(self: *Scheduler) u32 {
        _ = self;
        var x = tls_rng_state;
        if (x == 0) {
            x = thread.currentId() ^ 0x9E37_79B9;
            if (x == 0) x = 0x1234_5678;
        }
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        tls_rng_state = x;
        return x;
    }

    fn workerEntry(arg: ?*anyopaque) callconv(.winapi) u32 {
        const worker: *Worker = @ptrCast(@alignCast(arg.?));
        const self = worker.scheduler;
        if (profiler.tracy_enabled) {
            var name: [40]u8 = undefined;
            const text = std.mem.printSentinel(&name, "Kestrel worker {d}", .{worker.index}, 0) catch unreachable;
            profiler.threadName(text);
        }

        tls_scheduler = self;
        tls_worker_index = worker.index;
        tls_rng_state = (worker.index + 1) *% 0x9E37_79B9;
        defer {
            tls_scheduler = null;
            tls_worker_index = null;
        }

        while (true) {
            if (self.tryExecuteOne()) continue;

            // Spin briefly before parking to keep wake-up latency low for bursts.
            var found = false;
            var spins: u32 = 0;
            while (spins < 64) : (spins += 1) {
                if (self.shutdown.load(.acquire)) return 0;
                if (self.tryExecuteOne()) {
                    found = true;
                    break;
                }
                std.atomic.spinLoopHint();
            }
            if (found) continue;

            // Park using WaitOnAddress with a Dekker-style seq_cst handshake to avoid lost wakeups.
            const epoch = self.wake_epoch.load(.acquire);
            _ = self.sleeping_workers.fetchAdd(1, .seq_cst);

            // Re-check shutdown and work after publishing sleeping state.
            if (self.shutdown.load(.acquire)) {
                _ = self.sleeping_workers.fetchSub(1, .monotonic);
                return 0;
            }
            if (self.tryExecuteOne()) {
                _ = self.sleeping_workers.fetchSub(1, .monotonic);
                continue;
            }

            _ = thread.waitOnAddress(&self.wake_epoch.raw, &epoch, @sizeOf(u32), thread.infinite);
            _ = self.sleeping_workers.fetchSub(1, .monotonic);
        }
    }
};

test "dependency counter: parent waits for 1000 children" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;

    var arena = try Arena.init(8 * 1024 * 1024);
    defer arena.deinit() catch unreachable;

    const sched = try Scheduler.init(&arena, .{ .worker_count = 4 });
    defer sched.deinit();

    const child_count: usize = 1000;
    var sum = std.atomic.Value(u64).init(0);

    const Payload = struct {
        value: u64,
        sum: *std.atomic.Value(u64),
    };

    const addFn = struct {
        fn call(p: *Payload) void {
            _ = p.sum.fetchAdd(p.value, .monotonic);
        }
    }.call;

    var descs: [child_count]JobDesc = undefined;
    for (0..child_count) |i| {
        descs[i] = JobDesc.init(Payload, addFn, .{ .value = i + 1, .sum = &sum });
    }

    var counter = Counter{};
    try sched.run(&descs, &counter);
    sched.wait(&counter);

    try testing.expect(counter.isZero());
    const expected: u64 = (child_count * (child_count + 1)) / 2;
    try testing.expectEqual(expected, sum.load(.acquire));
}

test "dependency counter: nested children spawning grandchildren" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;

    var arena = try Arena.init(8 * 1024 * 1024);
    defer arena.deinit() catch unreachable;

    const sched = try Scheduler.init(&arena, .{ .worker_count = 4 });
    defer sched.deinit();

    const child_count: usize = 64;
    const grandchild_per_child: usize = 16;
    var completed = std.atomic.Value(u32).init(0);

    const GrandchildPayload = struct {
        completed: *std.atomic.Value(u32),
    };

    const grandchildFn = struct {
        fn call(p: *GrandchildPayload) void {
            _ = p.completed.fetchAdd(1, .monotonic);
        }
    }.call;

    const ChildPayload = struct {
        sched: *Scheduler,
        completed: *std.atomic.Value(u32),
    };

    const childFn = struct {
        fn call(p: *ChildPayload) void {
            var gc_descs: [grandchild_per_child]JobDesc = undefined;
            for (&gc_descs) |*d| {
                d.* = JobDesc.init(GrandchildPayload, grandchildFn, .{ .completed = p.completed });
            }
            var gc_counter = Counter{};
            p.sched.run(&gc_descs, &gc_counter) catch unreachable;
            p.sched.wait(&gc_counter);
        }
    }.call;

    var child_descs: [child_count]JobDesc = undefined;
    for (&child_descs) |*d| {
        d.* = JobDesc.init(ChildPayload, childFn, .{ .sched = sched, .completed = &completed });
    }

    var root_counter = Counter{};
    try sched.run(&child_descs, &root_counter);
    sched.wait(&root_counter);

    try testing.expect(root_counter.isZero());
    try testing.expectEqual(@as(u32, child_count * grandchild_per_child), completed.load(.acquire));
}

test "parallelFor matches sequential computation" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;

    var arena = try Arena.init(8 * 1024 * 1024);
    defer arena.deinit() catch unreachable;

    const sched = try Scheduler.init(&arena, .{ .worker_count = 4 });
    defer sched.deinit();

    const n: usize = 10_000;
    const input = try arena.allocSlice(f32, n);
    const out_seq = try arena.allocSlice(f32, n);
    const out_par = try arena.allocSlice(f32, n);

    for (0..n) |i| {
        input[i] = @as(f32, @floatFromInt(i)) * 0.25 + 1.0;
        out_seq[i] = input[i] * input[i] + 3.0 * input[i] - 5.0;
        out_par[i] = 0.0;
    }

    const Ctx = struct {
        in: []const f32,
        out: []f32,
    };

    const body = struct {
        fn run(ctx: Ctx, start: usize, end: usize) void {
            for (start..end) |i| {
                const x = ctx.in[i];
                ctx.out[i] = x * x + 3.0 * x - 5.0;
            }
        }
    }.run;

    sched.parallelFor(n, null, Ctx{ .in = input, .out = out_par }, body);

    for (0..n) |i| {
        try testing.expectEqual(out_seq[i], out_par[i]);
    }
}

test "zero heap allocations during job execution" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;

    var arena = try Arena.init(8 * 1024 * 1024);
    defer arena.deinit() catch unreachable;

    var counting = CountingAllocator.init(arena.allocator());
    const sched = try Scheduler.init(&arena, .{ .worker_count = 4 });
    defer sched.deinit();

    const before_arena_used = arena.stats().used;
    const before_alloc_count = counting.allocationCount();

    const n: usize = 4096;
    var values: [n]u32 = @splat(0);

    const Ctx = struct {
        values: []u32,
        allocator: std.mem.Allocator,
    };

    const body = struct {
        fn run(ctx: Ctx, start: usize, end: usize) void {
            _ = ctx.allocator;
            for (start..end) |i| {
                ctx.values[i] = @intCast(i * 2 + 1);
            }
        }
    }.run;

    for (0..10) |_| {
        sched.parallelFor(n, 128, Ctx{ .values = &values, .allocator = counting.allocator() }, body);
    }

    try testing.expectEqual(before_alloc_count, counting.allocationCount());
    try testing.expectEqual(before_arena_used, arena.stats().used);
    try testing.expectEqual(@as(u32, 8191), values[n - 1]);
}
