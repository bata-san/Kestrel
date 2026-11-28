const std = @import("std");
const core = @import("core");
const vk = @import("vulkan_c");
const check = @import("vk/loader.zig").check;
const Device = @import("device.zig").Device;
const QueueFamilies = @import("caps.zig").QueueFamilies;
const binding = @import("binding/root.zig");
const upload = @import("upload.zig");
const memory = @import("memory/root.zig");
const objects = @import("objects.zig");
const pipeline = @import("pipeline.zig");
const DiskCache = @import("pipeline_cache.zig").DiskCache;
const Stage = @import("commands.zig").Stage;

pub const Queue = enum(u32) { graphics, compute, transfer };
const CommandHandles = core.memory.TaggedHandlePool(Command, opaque {});
pub const CommandBuffer = CommandHandles.Id;

pub const frames_in_flight = 2;
pub const recording_threads = 1;
const commands_per_pool = 4;
const queue_count = std.enums.values(Queue).len;
const retirement_capacity = 256;
const max_submit_waits = 8;

pub const SubmitWait = struct {
    semaphore: objects.Semaphore = .none,
    queue: ?Queue = null,
    value: u64 = 0,
    stages: u64 = Stage.all_commands,
};

const QueueState = extern struct {
    handle: vk.VkQueue = null,
    timeline: vk.VkSemaphore = null,
    submitted: u64 = 0,
};

const Command = extern struct {
    handle: vk.VkCommandBuffer,
    frame: u32,
    queue: Queue,
    phase: enum(u8) { idle, recording, ready, submitted } = .idle,
    dependency_queue: Queue = .graphics,
    dependency_value: u64 = 0,
};

const CommandPool = extern struct {
    handle: vk.VkCommandPool = null,
    commands: [commands_per_pool]CommandBuffer = @splat(.none),
    used: u32 = 0,
};

const Values = [queue_count]u64;
const Frame = extern struct {
    queues: [queue_count][recording_threads]CommandPool = @splat(@splat(.{})),
    submitted: Values = @splat(0),
};

const Retirement = struct { values: Values, object: objects.Retired };

pub const Context = struct {
    device: Device,
    arena: core.memory.Arena,
    objects: objects.Storage,
    memory: memory.Allocator,
    upload: upload.State = .{},
    bindings: binding.Table,
    commands: CommandHandles,
    queues: [queue_count]QueueState = @splat(.{}),
    frames: [frames_in_flight]Frame = @splat(.{}),
    retired: []Retirement,
    retired_head: u32 = 0,
    retired_count: u32 = 0,
    frame_index: u32 = 0,
    frame_open: bool = false,
    main_thread: u32,
    main_frame_open: bool = false,
    pipeline_jobs: *core.jobs.Scheduler,
    pipeline_entries: []pipeline.Entry,
    disk_pipeline_cache: DiskCache,
    pipeline_stats: pipeline.Stats = .{},

    pub fn init(device: Device, families: QueueFamilies) !Context {
        var arena = try core.memory.Arena.init(null);
        errdefer releaseArena(&arena);
        const entries = try arena.allocSlice(pipeline.Entry, pipeline.capacity);
        @memset(entries, .{});
        const jobs = try core.jobs.Scheduler.init(&arena, .{
            .worker_count = 1,
            .job_pool_capacity = pipeline.capacity,
            .deque_capacity = pipeline.capacity,
            .global_queue_capacity = pipeline.capacity,
        });
        errdefer jobs.deinit();
        var disk_cache = try DiskCache.init(&device, &arena);
        errdefer disk_cache.deinit(&device, &arena);
        var ctx: Context = .{
            .main_thread = @import("platform").thread.currentId(),
            .pipeline_jobs = jobs,
            .pipeline_entries = entries,
            .disk_pipeline_cache = disk_cache,
            .device = device,
            .objects = try .init(&arena),
            .memory = try .init(&arena),
            .commands = try .init(&arena, frames_in_flight * queue_count * recording_threads * commands_per_pool),
            .retired = try arena.allocSlice(Retirement, retirement_capacity),
            .arena = undefined,
            .bindings = undefined,
        };
        errdefer ctx.destroyInfrastructure();
        const handles = [_]vk.VkQueue{ device.graphics, device.compute, device.transfer };
        const indices = [_]u32{ families.graphics.index, families.compute_only.index, families.transfer_only.index };
        for (handles, 0..) |handle, q| {
            if (handle == null) continue;
            const queue: Queue = @fromBackingInt(@intCast(q));
            var name: [96]u8 = undefined;
            ctx.queues[q] = .{
                .handle = handle,
                .timeline = try objects.createTimeline(&device, try std.mem.printSentinel(&name, "{s} queue timeline", .{@tagName(queue)}, 0), 0),
            };
            for (&ctx.frames, 0..) |*frame, slot| {
                for (&frame.queues[q], 0..) |*pool, thread| {
                    try ctx.initPool(pool, indices[q], @intCast(slot), queue, @intCast(thread));
                }
            }
        }
        ctx.bindings = try .init(&arena, &device);
        ctx.arena = arena;
        return ctx;
    }

    fn initPool(self: *Context, pool: *CommandPool, family: u32, frame: u32, queue: Queue, thread: u32) !void {
        const device = self.device.handle;
        const d = &self.device.dispatch;
        const info: vk.VkCommandPoolCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
            .flags = vk.VK_COMMAND_POOL_CREATE_TRANSIENT_BIT,
            .queueFamilyIndex = family,
        };
        try check(d.vkCreateCommandPool(device, &info, null, &pool.handle), "vkCreateCommandPool");
        var name: [96]u8 = undefined;
        try self.device.setDebugName(vk.VK_OBJECT_TYPE_COMMAND_POOL, @intFromPtr(pool.handle), try std.mem.printSentinel(&name, "{s} pool {d}/{d}", .{ @tagName(queue), frame, thread }, 0));
        const allocate: vk.VkCommandBufferAllocateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
            .commandPool = pool.handle,
            .level = vk.VK_COMMAND_BUFFER_LEVEL_PRIMARY,
            .commandBufferCount = commands_per_pool,
        };
        var handles: [commands_per_pool]vk.VkCommandBuffer = undefined;
        try check(d.vkAllocateCommandBuffers(device, &allocate, &handles), "vkAllocateCommandBuffers");
        for (handles, 0..) |handle, index| {
            try self.device.setDebugName(vk.VK_OBJECT_TYPE_COMMAND_BUFFER, @intFromPtr(handle), try std.mem.printSentinel(&name, "{s} command buffer {d}/{d}/{d}", .{ @tagName(queue), frame, thread, index }, 0));
            pool.commands[index] = try self.commands.add(.{ .handle = handle, .frame = frame, .queue = queue });
        }
    }

    pub fn deinit(self: *Context) void {
        // A lost device still needs host-side object teardown.
        pipeline.waitAll(self);
        self.pipeline_jobs.deinit();
        waitIdle() catch {};
        self.disk_pipeline_cache.deinit(&self.device, &self.arena);
        @import("swapchain.zig").shutdown(self);
        self.destroyInfrastructure();
        while (self.retired_count != 0) self.destroyOldest();
        self.objects.destroy(self);
        self.bindings.backend.deinit(&self.device);
        self.memory.deinit(&self.device);
        releaseArena(&self.arena);
    }

    fn destroyInfrastructure(self: *Context) void {
        const d = &self.device.dispatch;
        const device = self.device.handle;
        for (&self.frames) |*frame| {
            for (&frame.queues) |*pools| {
                for (pools) |pool| {
                    if (pool.handle != null) d.vkDestroyCommandPool(device, pool.handle, null);
                }
            }
        }
        for (self.queues) |queue| {
            if (queue.timeline != null) d.vkDestroySemaphore(device, queue.timeline, null);
        }
    }

    fn waitValues(self: *const Context, values: Values) !void {
        var semaphores: [queue_count]vk.VkSemaphore = undefined;
        var targets: Values = undefined;
        var count: u32 = 0;
        for (values, self.queues) |value, queue| {
            if (value == 0) continue;
            semaphores[count] = queue.timeline;
            targets[count] = value;
            count += 1;
        }
        if (count == 0) return;
        const info: vk.VkSemaphoreWaitInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_SEMAPHORE_WAIT_INFO,
            .semaphoreCount = count,
            .pSemaphores = &semaphores,
            .pValues = &targets,
        };
        try check(self.device.dispatch.vkWaitSemaphores(self.device.handle, &info, std.math.maxInt(u64)), "vkWaitSemaphores");
    }

    pub fn enqueue(self: *Context, object: objects.Retired) !void {
        if (self.retired_count == self.retired.len) {
            try self.collect();
            if (self.retired_count == self.retired.len) {
                try self.waitValues(self.retired[self.retired_head].values);
                self.destroyOldest();
            }
        }
        const tail = (self.retired_head + self.retired_count) % retirement_capacity;
        var values: Values = undefined;
        for (&values, self.queues) |*value, queue| value.* = queue.submitted;
        self.retired[tail] = .{ .values = values, .object = object };
        self.retired_count += 1;
    }

    fn collect(self: *Context) !void {
        if (self.retired_count == 0) return;
        var completed: Values = @splat(0);
        for (self.queues, &completed) |queue, *value| {
            if (queue.timeline == null) continue;
            try check(self.device.dispatch.vkGetSemaphoreCounterValue(self.device.handle, queue.timeline, value), "vkGetSemaphoreCounterValue");
        }
        // Snapshots are monotonic on every queue, including when several queues are active.
        while (self.retired_count != 0) {
            const oldest = self.retired[self.retired_head];
            for (oldest.values, completed) |target, value| {
                if (target > value) return;
            }
            self.destroyOldest();
        }
    }

    fn destroyOldest(self: *Context) void {
        self.retired[self.retired_head].object.destroy(self);
        self.retired_head = (self.retired_head + 1) % retirement_capacity;
        self.retired_count -= 1;
    }

    fn activeCommand(self: *Context, id: CommandBuffer) !*Command {
        const command = self.commands.get(id) orelse return error.InvalidCommandBuffer;
        if (!self.frame_open or command.frame != self.frame_index) return error.CommandBufferOutsideFrame;
        return command;
    }
};

pub var current: ?Context = null;

pub fn get() !*Context {
    return if (current) |*ctx| ctx else error.VulkanNotInitialized;
}

fn releaseArena(arena: *core.memory.Arena) void {
    arena.deinit() catch |err| {
        core.log.write(.err, .vulkan, .{ .event = .arena_release_failed, .reason = err });
    };
}

pub fn beginFrame() !void {
    const ctx = try get();
    if (ctx.frame_open) return error.FrameStillOpen;
    pipeline.publish(ctx);
    const frame = &ctx.frames[ctx.frame_index];
    try ctx.waitValues(frame.submitted);
    try ctx.collect();
    for (&frame.queues) |*pools| {
        for (pools) |*pool| {
            if (pool.handle == null) continue;
            try check(ctx.device.dispatch.vkResetCommandPool(ctx.device.handle, pool.handle, 0), "vkResetCommandPool");
            for (pool.commands[0..pool.used]) |id| ctx.commands.get(id).?.phase = .idle;
            pool.used = 0;
        }
    }
    frame.submitted = @splat(0);
    ctx.frame_open = true;
}

/// Caller joins all recording workers before ending the frame.
pub fn endFrame() void {
    const ctx = get() catch unreachable;
    std.debug.assert(ctx.frame_open);
    ctx.frame_open = false;
    ctx.frame_index = (ctx.frame_index + 1) % frames_in_flight;
}

/// Each recording thread owns its pool for the duration of the frame.
/// A command buffer handle is borrowed for this frame's recording and submission.
pub fn beginCommands(queue: Queue, thread: u32) !CommandBuffer {
    const ctx = try get();
    if (!ctx.frame_open) return error.NoOpenFrame;
    if (thread >= recording_threads) return error.InvalidRecordingThread;
    const pool = &ctx.frames[ctx.frame_index].queues[@backingInt(queue)][thread];
    if (pool.handle == null) return error.VulkanQueueUnavailable;
    if (pool.used == commands_per_pool) return error.CommandPoolFull;
    const id = pool.commands[pool.used];
    const command = ctx.commands.get(id).?;
    const info: vk.VkCommandBufferBeginInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
        .flags = vk.VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
    };
    try check(ctx.device.dispatch.vkBeginCommandBuffer(command.handle, &info), "vkBeginCommandBuffer");
    command.phase = .recording;
    command.dependency_value = 0;
    pool.used += 1;
    return id;
}

pub fn recordingHandle(ctx: *Context, id: CommandBuffer) !vk.VkCommandBuffer {
    const command = try ctx.activeCommand(id);
    if (command.phase != .recording) return error.CommandBufferNotRecording;
    return command.handle;
}

pub fn endCommands(id: CommandBuffer) !void {
    const ctx = try get();
    const command = try ctx.activeCommand(id);
    if (command.phase != .recording) return error.CommandBufferNotRecording;
    try check(ctx.device.dispatch.vkEndCommandBuffer(command.handle), "vkEndCommandBuffer");
    command.phase = .ready;
}

/// Attach an all-commands timeline dependency to the submission of a recording command buffer.
pub fn setCommandDependency(id: CommandBuffer, source: Queue, value: u64) !void {
    const ctx = try get();
    const command = try ctx.activeCommand(id);
    if (command.phase != .recording) return error.CommandBufferNotRecording;
    const queue = ctx.queues[@backingInt(source)];
    if (queue.timeline == null or value == 0 or value > queue.submitted) return error.ValueNotSubmitted;
    if (command.dependency_value != 0) return error.CommandDependencyAlreadySet;
    command.dependency_queue = source;
    command.dependency_value = value;
}

/// Queue submission, frame transitions and resource lifetime changes are main-thread operations.
pub fn submit(queue: Queue, commands: []const CommandBuffer, waits: []const SubmitWait) !u64 {
    return submitWithBinarySignal(queue, commands, waits, .none);
}

pub fn submitWithBinarySignal(queue: Queue, commands: []const CommandBuffer, waits: []const SubmitWait, binary: objects.Semaphore) !u64 {
    const ctx = try get();
    if (!ctx.frame_open) return error.NoOpenFrame;
    const q = @backingInt(queue);
    const state = &ctx.queues[q];
    if (state.handle == null) return error.VulkanQueueUnavailable;
    if (commands.len > commands_per_pool * recording_threads or waits.len > max_submit_waits) return error.SubmitTooLarge;
    var native_commands: [commands_per_pool * recording_threads]vk.VkCommandBufferSubmitInfo = undefined;
    for (commands, 0..) |id, index| {
        const command = try ctx.activeCommand(id);
        if (command.queue != queue or command.phase != .ready) return error.CommandBufferNotReady;
        for (commands[0..index]) |previous| {
            if (previous.bits == id.bits) return error.DuplicateCommandBuffer;
        }
        native_commands[index] = .{
            .sType = vk.VK_STRUCTURE_TYPE_COMMAND_BUFFER_SUBMIT_INFO,
            .commandBuffer = command.handle,
        };
    }
    var native_waits: [max_submit_waits]vk.VkSemaphoreSubmitInfo = undefined;
    var wait_count: usize = 0;
    for (waits) |wait| {
        const semaphore = if (wait.queue) |source| native: {
            const owner = ctx.queues[@backingInt(source)];
            if (owner.timeline == null or wait.value > owner.submitted) return error.ValueNotSubmitted;
            break :native owner.timeline;
        } else native: {
            const object = ctx.objects.semaphore.get(wait.semaphore) orelse return error.InvalidSemaphore;
            if (!object.timeline and wait.value != 0) return error.InvalidBinarySemaphoreValue;
            break :native object.handle;
        };
        try appendWait(&native_waits, &wait_count, .{
            .sType = vk.VK_STRUCTURE_TYPE_SEMAPHORE_SUBMIT_INFO,
            .semaphore = semaphore,
            .value = wait.value,
            .stageMask = wait.stages,
        });
    }
    for (commands) |id| {
        const command = try ctx.activeCommand(id);
        if (command.dependency_value == 0) continue;
        try appendWait(&native_waits, &wait_count, .{
            .sType = vk.VK_STRUCTURE_TYPE_SEMAPHORE_SUBMIT_INFO,
            .semaphore = ctx.queues[@backingInt(command.dependency_queue)].timeline,
            .value = command.dependency_value,
            .stageMask = Stage.all_commands,
        });
    }

    const value = std.math.add(u64, state.submitted, 1) catch return error.TimelineExhausted;
    var signals: [2]vk.VkSemaphoreSubmitInfo = undefined;
    signals[0] = .{
        .sType = vk.VK_STRUCTURE_TYPE_SEMAPHORE_SUBMIT_INFO,
        .semaphore = state.timeline,
        .value = value,
        .stageMask = Stage.all_commands,
    };
    var signal_count: u32 = 1;
    if (binary.bits != objects.Semaphore.none.bits) {
        const semaphore = ctx.objects.semaphore.get(binary) orelse return error.InvalidSemaphore;
        if (semaphore.timeline) return error.ExpectedBinarySemaphore;
        signals[1] = .{
            .sType = vk.VK_STRUCTURE_TYPE_SEMAPHORE_SUBMIT_INFO,
            .semaphore = semaphore.handle,
            .stageMask = Stage.all_commands,
        };
        signal_count += 1;
    }
    const info: vk.VkSubmitInfo2 = .{
        .sType = vk.VK_STRUCTURE_TYPE_SUBMIT_INFO_2,
        .waitSemaphoreInfoCount = @intCast(wait_count),
        .pWaitSemaphoreInfos = &native_waits,
        .commandBufferInfoCount = @intCast(commands.len),
        .pCommandBufferInfos = &native_commands,
        .signalSemaphoreInfoCount = signal_count,
        .pSignalSemaphoreInfos = &signals,
    };
    try check(ctx.device.dispatch.vkQueueSubmit2(state.handle, 1, &info, null), "vkQueueSubmit2");
    state.submitted = value;
    ctx.frames[ctx.frame_index].submitted[q] = value;
    for (commands) |id| ctx.commands.get(id).?.phase = .submitted;
    return value;
}

fn appendWait(waits: *[max_submit_waits]vk.VkSemaphoreSubmitInfo, count: *usize, wait: vk.VkSemaphoreSubmitInfo) !void {
    for (waits[0..count.*]) |*existing| {
        if (existing.semaphore != wait.semaphore) continue;
        existing.value = @max(existing.value, wait.value);
        existing.stageMask |= wait.stageMask;
        return;
    }
    if (count.* == waits.len) return error.SubmitTooLarge;
    waits[count.*] = wait;
    count.* += 1;
}

pub fn waitValue(queue: Queue, value: u64) !void {
    const ctx = try get();
    const q = @backingInt(queue);
    if (ctx.queues[q].handle == null) return error.VulkanQueueUnavailable;
    if (value > ctx.queues[q].submitted) return error.ValueNotSubmitted;
    var targets: Values = @splat(0);
    targets[q] = value;
    try ctx.waitValues(targets);
}

pub fn waitIdle() !void {
    const ctx = try get();
    try check(ctx.device.dispatch.vkDeviceWaitIdle(ctx.device.handle), "vkDeviceWaitIdle");
}

pub fn collectDestructions() !u32 {
    const ctx = try get();
    try ctx.collect();
    return ctx.retired_count;
}
