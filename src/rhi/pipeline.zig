const std = @import("std");
const core = @import("core");
const platform = @import("platform");
const vk = @import("vulkan_c");
const check = @import("vk/loader.zig").check;
const Device = @import("device.zig").Device;
const context = @import("context.zig");
const objects = @import("objects.zig");
const Extent2D = @import("commands.zig").Extent2D;
const thread = platform.thread;

pub const GraphicsPipelineDesc = struct {
    format: ?objects.Format,
    vertex: []align(4) const u8,
    fragment: []align(4) const u8,
    name: [*:0]const u8,
    bindless: bool = false,
    push_bytes: u32 = 0,
    depth: bool = false,
    depth_read_only: bool = false,
    depth_greater_or_equal: bool = false,
    dynamic_cull: bool = false,
    alpha_blend: bool = false,
    lines: bool = false,
    vertex_constants: []const Constant = &.{},
    fragment_constants: []const Constant = &.{},
};

fn buildGraphics(ctx: *context.Context, desc: GraphicsPipelineDesc) !objects.PipelineObject {
    const device = &ctx.device;
    const d = &device.dispatch;
    const vertex = try createShader(device, desc.vertex, "Vertex shader");
    defer d.vkDestroyShaderModule(device.handle, vertex, null);
    const fragment = if (desc.fragment.len == 0) null else try createShader(device, desc.fragment, "Fragment shader");
    defer if (fragment != null) d.vkDestroyShaderModule(device.handle, fragment, null);

    const layout = try createLayout(ctx, desc.push_bytes, vk.VK_SHADER_STAGE_VERTEX_BIT | vk.VK_SHADER_STAGE_FRAGMENT_BIT, desc.bindless, desc.name);
    errdefer d.vkDestroyPipelineLayout(device.handle, layout, null);

    const specialization = [2]Specialization{ .init(desc.vertex_constants), .init(desc.fragment_constants) };
    const specialization_infos = [2]vk.VkSpecializationInfo{ specialization[0].info(), specialization[1].info() };
    const stages = [_]vk.VkPipelineShaderStageCreateInfo{
        .{ .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = vk.VK_SHADER_STAGE_VERTEX_BIT, .module = vertex, .pName = "main", .pSpecializationInfo = &specialization_infos[0] },
        .{ .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = vk.VK_SHADER_STAGE_FRAGMENT_BIT, .module = fragment, .pName = "main", .pSpecializationInfo = &specialization_infos[1] },
    };
    const vertex_input: vk.VkPipelineVertexInputStateCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO };
    const assembly: vk.VkPipelineInputAssemblyStateCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
        .topology = if (desc.lines) vk.VK_PRIMITIVE_TOPOLOGY_LINE_LIST else vk.VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST,
    };
    const viewport: vk.VkPipelineViewportStateCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
        .viewportCount = 1,
        .scissorCount = 1,
    };
    const raster: vk.VkPipelineRasterizationStateCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
        .polygonMode = vk.VK_POLYGON_MODE_FILL,
        .cullMode = vk.VK_CULL_MODE_NONE,
        .frontFace = vk.VK_FRONT_FACE_COUNTER_CLOCKWISE,
        .lineWidth = 1,
    };
    const multisample: vk.VkPipelineMultisampleStateCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
        .rasterizationSamples = vk.VK_SAMPLE_COUNT_1_BIT,
    };
    const attachment: vk.VkPipelineColorBlendAttachmentState = .{
        .blendEnable = @intFromBool(desc.alpha_blend),
        .srcColorBlendFactor = vk.VK_BLEND_FACTOR_SRC_ALPHA,
        .dstColorBlendFactor = vk.VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
        .colorBlendOp = vk.VK_BLEND_OP_ADD,
        .srcAlphaBlendFactor = vk.VK_BLEND_FACTOR_ONE,
        .dstAlphaBlendFactor = vk.VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
        .alphaBlendOp = vk.VK_BLEND_OP_ADD,
        .colorWriteMask = vk.VK_COLOR_COMPONENT_R_BIT | vk.VK_COLOR_COMPONENT_G_BIT | vk.VK_COLOR_COMPONENT_B_BIT | vk.VK_COLOR_COMPONENT_A_BIT,
    };
    const blend: vk.VkPipelineColorBlendStateCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
        .attachmentCount = @intFromBool(desc.format != null),
        .pAttachments = if (desc.format != null) &attachment else null,
    };
    const dynamic_states = [_]vk.VkDynamicState{ vk.VK_DYNAMIC_STATE_VIEWPORT, vk.VK_DYNAMIC_STATE_SCISSOR, vk.VK_DYNAMIC_STATE_CULL_MODE, vk.VK_DYNAMIC_STATE_FRONT_FACE };
    const dynamic: vk.VkPipelineDynamicStateCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO,
        .dynamicStateCount = if (desc.dynamic_cull) dynamic_states.len else 2,
        .pDynamicStates = &dynamic_states,
    };
    const format: vk.VkFormat = if (desc.format) |value| @intFromEnum(value) else vk.VK_FORMAT_UNDEFINED;
    const depth: vk.VkPipelineDepthStencilStateCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO,
        .depthTestEnable = vk.VK_TRUE,
        .depthWriteEnable = @intFromBool(!desc.depth_read_only),
        .depthCompareOp = if (desc.depth_greater_or_equal) vk.VK_COMPARE_OP_GREATER_OR_EQUAL else if (desc.depth_read_only) vk.VK_COMPARE_OP_EQUAL else vk.VK_COMPARE_OP_GREATER,
    };
    const rendering: vk.VkPipelineRenderingCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO,
        .colorAttachmentCount = @intFromBool(desc.format != null),
        .pColorAttachmentFormats = if (desc.format != null) &format else null,
        .depthAttachmentFormat = if (desc.depth) vk.VK_FORMAT_D32_SFLOAT else vk.VK_FORMAT_UNDEFINED,
    };
    const info: vk.VkGraphicsPipelineCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
        .pNext = &rendering,
        .stageCount = if (fragment == null) 1 else stages.len,
        .pStages = &stages,
        .pVertexInputState = &vertex_input,
        .pInputAssemblyState = &assembly,
        .pViewportState = &viewport,
        .pRasterizationState = &raster,
        .pMultisampleState = &multisample,
        .pColorBlendState = &blend,
        .pDepthStencilState = if (desc.depth) &depth else null,
        .pDynamicState = &dynamic,
        .layout = layout,
    };
    var handle: vk.VkPipeline = null;
    errdefer if (handle != null) d.vkDestroyPipeline(device.handle, handle, null);
    noteCreation(ctx);
    try check(d.vkCreateGraphicsPipelines(device.handle, ctx.disk_pipeline_cache.handle, 1, &info, null, &handle), "vkCreateGraphicsPipelines");
    try device.setDebugName(vk.VK_OBJECT_TYPE_PIPELINE, @intFromPtr(handle), desc.name);
    return .{ .handle = handle, .layout = layout, .bindless = desc.bindless, .push_bytes = desc.push_bytes };
}

fn createShader(device: *const Device, code: []align(4) const u8, name: [*:0]const u8) !vk.VkShaderModule {
    if (code.len == 0 or code.len % @sizeOf(u32) != 0) return error.InvalidShaderCode;
    const info: vk.VkShaderModuleCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
        .codeSize = code.len,
        .pCode = @ptrCast(code.ptr),
    };
    var handle: vk.VkShaderModule = null;
    try check(device.dispatch.vkCreateShaderModule(device.handle, &info, null, &handle), "vkCreateShaderModule");
    errdefer device.dispatch.vkDestroyShaderModule(device.handle, handle, null);
    try device.setDebugName(vk.VK_OBJECT_TYPE_SHADER_MODULE, @intFromPtr(handle), name);
    return handle;
}

pub fn bindGraphicsPipeline(id: context.CommandBuffer, pipeline: objects.Pipeline) !void {
    const ctx = try context.get();
    const handle = try context.recordingHandle(ctx, id);
    const object = ctx.objects.pipeline.get(pipeline) orelse return error.InvalidPipeline;
    if (object.handle == null) return error.PipelineNotReady;
    if (object.compute) return error.InvalidGraphicsPipeline;
    ctx.device.dispatch.vkCmdBindPipeline(handle, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, object.handle);
    if (object.bindless) ctx.bindings.backend.bind(&ctx.device, handle, object.layout, vk.VK_PIPELINE_BIND_POINT_GRAPHICS);
}

pub fn setViewportAndScissor(id: context.CommandBuffer, extent: Extent2D) !void {
    const ctx = try context.get();
    const handle = try context.recordingHandle(ctx, id);
    const viewport: vk.VkViewport = .{
        .width = @floatFromInt(extent.width),
        .height = @floatFromInt(extent.height),
        .maxDepth = 1,
    };
    const scissor: vk.VkRect2D = .{ .extent = .{ .width = extent.width, .height = extent.height } };
    ctx.device.dispatch.vkCmdSetViewport(handle, 0, 1, &viewport);
    ctx.device.dispatch.vkCmdSetScissor(handle, 0, 1, &scissor);
}

pub fn draw(id: context.CommandBuffer, vertex_count: u32) !void {
    const ctx = try context.get();
    const handle = try context.recordingHandle(ctx, id);
    ctx.device.dispatch.vkCmdDraw(handle, vertex_count, 1, 0, 0);
}

pub fn pushConstants(id: context.CommandBuffer, pipeline: objects.Pipeline, bytes: []const u8) !void {
    const ctx = try context.get();
    const handle = try context.recordingHandle(ctx, id);
    const object = ctx.objects.pipeline.get(pipeline) orelse return error.InvalidPipeline;
    if (object.handle == null) return error.PipelineNotReady;
    if (bytes.len == 0 or bytes.len != object.push_bytes) return error.InvalidPushConstantSize;
    const stages: u32 = if (object.compute) vk.VK_SHADER_STAGE_COMPUTE_BIT else vk.VK_SHADER_STAGE_VERTEX_BIT | vk.VK_SHADER_STAGE_FRAGMENT_BIT;
    ctx.device.dispatch.vkCmdPushConstants(handle, object.layout, stages, 0, object.push_bytes, bytes.ptr);
}

pub fn drawIndexed(id: context.CommandBuffer, indices: objects.Buffer, index_count: u32, instance_count: u32) !void {
    const ctx = try context.get();
    const handle = try context.recordingHandle(ctx, id);
    const buffer = ctx.objects.buffer.get(indices) orelse return error.InvalidBuffer;
    if (!buffer.usage.index or index_count > buffer.size / 2) return error.InvalidIndexBuffer;
    ctx.device.dispatch.vkCmdBindIndexBuffer(handle, buffer.handle, 0, vk.VK_INDEX_TYPE_UINT16);
    ctx.device.dispatch.vkCmdDrawIndexed(handle, index_count, instance_count, 0, 0, 0);
}

pub fn setCullAndWinding(id: context.CommandBuffer, double_sided: bool, mirrored: bool) !void {
    const ctx = try context.get();
    const handle = try context.recordingHandle(ctx, id);
    ctx.device.dispatch.vkCmdSetCullMode(handle, if (double_sided) vk.VK_CULL_MODE_NONE else vk.VK_CULL_MODE_BACK_BIT);
    ctx.device.dispatch.vkCmdSetFrontFace(handle, if (mirrored) vk.VK_FRONT_FACE_CLOCKWISE else vk.VK_FRONT_FACE_COUNTER_CLOCKWISE);
}

pub fn bindIndices32(id: context.CommandBuffer, indices: objects.Buffer) !void {
    const ctx = try context.get();
    const handle = try context.recordingHandle(ctx, id);
    const buffer = ctx.objects.buffer.get(indices) orelse return error.InvalidBuffer;
    if (!buffer.usage.index) return error.InvalidIndexBuffer;
    ctx.device.dispatch.vkCmdBindIndexBuffer(handle, buffer.handle, 0, vk.VK_INDEX_TYPE_UINT32);
}

pub fn drawIndexedRange(id: context.CommandBuffer, first: u32, count: u32, vertex_offset: i32) !void {
    const ctx = try context.get();
    const handle = try context.recordingHandle(ctx, id);
    ctx.device.dispatch.vkCmdDrawIndexed(handle, count, 1, first, vertex_offset, 0);
}

pub const ComputePipelineDesc = struct {
    shader: []align(4) const u8,
    name: [*:0]const u8,
    push_bytes: u32,
    constants: []const Constant = &.{},
};

fn buildCompute(ctx: *context.Context, desc: ComputePipelineDesc) !objects.PipelineObject {
    const device = &ctx.device;
    const d = &device.dispatch;
    const shader = try createShader(device, desc.shader, desc.name);
    defer d.vkDestroyShaderModule(device.handle, shader, null);
    const layout = try createLayout(ctx, desc.push_bytes, vk.VK_SHADER_STAGE_COMPUTE_BIT, true, desc.name);
    errdefer d.vkDestroyPipelineLayout(device.handle, layout, null);

    const specialization = Specialization.init(desc.constants);
    const specialization_info = specialization.info();
    const info: vk.VkComputePipelineCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO,
        .stage = .{ .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = vk.VK_SHADER_STAGE_COMPUTE_BIT, .module = shader, .pName = "main", .pSpecializationInfo = &specialization_info },
        .layout = layout,
    };
    var handle: vk.VkPipeline = null;
    errdefer if (handle != null) d.vkDestroyPipeline(device.handle, handle, null);
    noteCreation(ctx);
    try check(d.vkCreateComputePipelines(device.handle, ctx.disk_pipeline_cache.handle, 1, &info, null, &handle), "vkCreateComputePipelines");
    try device.setDebugName(vk.VK_OBJECT_TYPE_PIPELINE, @intFromPtr(handle), desc.name);
    return .{ .handle = handle, .layout = layout, .bindless = true, .push_bytes = desc.push_bytes, .compute = true };
}

pub fn bindComputePipeline(id: context.CommandBuffer, pipeline: objects.Pipeline) !void {
    const ctx = try context.get();
    const handle = try context.recordingHandle(ctx, id);
    const object = ctx.objects.pipeline.get(pipeline) orelse return error.InvalidPipeline;
    if (object.handle == null) return error.PipelineNotReady;
    if (!object.compute) return error.InvalidComputePipeline;
    ctx.device.dispatch.vkCmdBindPipeline(handle, vk.VK_PIPELINE_BIND_POINT_COMPUTE, object.handle);
    ctx.bindings.backend.bind(&ctx.device, handle, object.layout, vk.VK_PIPELINE_BIND_POINT_COMPUTE);
}

pub fn dispatch(id: context.CommandBuffer, x: u32, y: u32, z: u32) !void {
    const ctx = try context.get();
    ctx.device.dispatch.vkCmdDispatch(try context.recordingHandle(ctx, id), x, y, z);
}

fn createLayout(ctx: *const context.Context, bytes: u32, stages: u32, bindless: bool, name: [*:0]const u8) !vk.VkPipelineLayout {
    const device = &ctx.device;
    const d = &device.dispatch;
    if (bytes % 4 != 0 or bytes > device.limits.maxPushConstantsSize) return error.InvalidPushConstantSize;
    const push: vk.VkPushConstantRange = .{
        .stageFlags = stages,
        .size = bytes,
    };
    var layout_info: vk.VkPipelineLayoutCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
        .pushConstantRangeCount = @intFromBool(bytes != 0),
        .pPushConstantRanges = if (bytes != 0) &push else null,
    };
    if (bindless) ctx.bindings.backend.configurePipelineLayout(&layout_info);
    var layout: vk.VkPipelineLayout = null;
    try check(d.vkCreatePipelineLayout(device.handle, &layout_info, null, &layout), "vkCreatePipelineLayout");
    errdefer d.vkDestroyPipelineLayout(device.handle, layout, null);
    try device.setDebugName(vk.VK_OBJECT_TYPE_PIPELINE_LAYOUT, @intFromPtr(layout), name);
    return layout;
}

pub const Constant = extern struct { id: u32, value: u32 };

const max_specialization_constants = 64;

const Specialization = struct {
    entries: [max_specialization_constants]vk.VkSpecializationMapEntry = undefined,
    values: [max_specialization_constants]u32 = undefined,
    count: u32 = 0,

    fn init(constants: []const Constant) Specialization {
        var self: Specialization = .{};
        for (constants, 0..) |constant, i| {
            self.entries[i] = .{ .constantID = constant.id, .offset = @intCast(i * @sizeOf(u32)), .size = @sizeOf(u32) };
            self.values[i] = constant.value;
        }
        self.count = @intCast(constants.len);
        return self;
    }

    fn info(self: *const Specialization) vk.VkSpecializationInfo {
        return .{
            .mapEntryCount = self.count,
            .pMapEntries = &self.entries,
            .dataSize = self.count * @sizeOf(u32),
            .pData = &self.values,
        };
    }
};

const Desc = union(enum) { graphics: GraphicsPipelineDesc, compute: ComputePipelineDesc };
const Digest = [32]u8;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const capacity = 256;

pub const Entry = struct {
    id: objects.Pipeline = .none,
    references: u32 = 0,
    key: Digest = undefined,
    pending: bool = false,
    desc: Desc = undefined,
    counter: core.jobs.Counter = .{},
    result: anyerror!objects.PipelineObject = error.PipelineNotReady,
};

const Job = struct {
    ctx: *context.Context,
    entry: *Entry,
};

pub const Stats = extern struct {
    synchronous_in_frame: u64 = 0,
    skipped: u64 = 0,
};

fn noteCreation(ctx: *context.Context) void {
    if (thread.currentId() == ctx.main_thread and (ctx.main_frame_open or ctx.frame_open))
        ctx.pipeline_stats.synchronous_in_frame += 1;
}

pub fn markMainFrame(open: bool) void {
    if (context.current) |*ctx| ctx.main_frame_open = open;
}

pub fn stats() Stats {
    return if (context.current) |*ctx| ctx.pipeline_stats else .{};
}

pub fn cacheLoaded() bool {
    return if (context.current) |*ctx| ctx.disk_pipeline_cache.loaded else false;
}

fn keyFor(desc: Desc) !Digest {
    var hasher = Sha256.init(.{});
    switch (desc) {
        .graphics => |graphics| {
            var state: [13]u8 = @splat(0);
            state[0] = 0; // Graphics, vertex pulling, triangle list, dynamic viewport/scissor.
            state[1] = @intFromBool(graphics.bindless);
            state[2] = @intFromBool(graphics.depth);
            state[3] = @intFromBool(graphics.depth_read_only);
            std.mem.writeInt(u32, state[4..8], if (graphics.format) |format| @intFromEnum(format) else 0, .little);
            std.mem.writeInt(u32, state[8..12], graphics.push_bytes, .little);
            state[12] = @as(u8, @intFromBool(graphics.dynamic_cull)) |
                (@as(u8, @intFromBool(graphics.alpha_blend)) << 1) |
                (@as(u8, @intFromBool(graphics.depth_greater_or_equal)) << 2) |
                (@as(u8, @intFromBool(graphics.lines)) << 3);
            hasher.update(&state);
            hashCode(&hasher, graphics.vertex);
            hashCode(&hasher, graphics.fragment);
            try hashConstants(&hasher, graphics.vertex_constants);
            try hashConstants(&hasher, graphics.fragment_constants);
        },
        .compute => |compute| {
            var state: [5]u8 = .{ 1, 0, 0, 0, 0 };
            std.mem.writeInt(u32, state[1..5], compute.push_bytes, .little);
            hasher.update(&state);
            hashCode(&hasher, compute.shader);
            try hashConstants(&hasher, compute.constants);
        },
    }
    return hasher.finalResult();
}

fn hashCode(hasher: *Sha256, bytes: []const u8) void {
    var len: [8]u8 = undefined;
    std.mem.writeInt(u64, &len, bytes.len, .little);
    hasher.update(&len);
    hasher.update(bytes);
}

fn lessConstantId(_: void, first: Constant, second: Constant) bool {
    return first.id < second.id;
}

fn hashConstants(hasher: *Sha256, constants: []const Constant) !void {
    var sorted: [max_specialization_constants]Constant = undefined;
    if (constants.len > sorted.len) return error.TooManySpecializationConstants;
    const values = sorted[0..constants.len];
    @memcpy(values, constants);
    std.mem.sortUnstable(Constant, values, {}, lessConstantId);
    for (1..@max(1, values.len)) |i| {
        if (values[i].id == values[i - 1].id) return error.DuplicateSpecializationConstant;
    }
    // Constant has no padding and Kestrel targets little-endian Windows.
    hashCode(hasher, std.mem.sliceAsBytes(values));
}

/// The caller keeps shader bytes, constants and the debug name alive until pipelineStatus
/// reports completion or destroyPipeline returns. Requests belong to the main thread.
pub fn createGraphicsPipeline(desc: GraphicsPipelineDesc) !objects.Pipeline {
    if (desc.name[0] == 0) return error.EmptyDebugName;
    return request(.{ .graphics = desc });
}

pub fn createComputePipeline(desc: ComputePipelineDesc) !objects.Pipeline {
    if (desc.name[0] == 0) return error.EmptyDebugName;
    return request(.{ .compute = desc });
}

fn request(desc: Desc) !objects.Pipeline {
    const ctx = try context.get();
    if (ctx.frame_open) return error.FrameStillOpen;
    const hash = try keyFor(desc);
    var available: ?*Entry = null;
    for (ctx.pipeline_entries) |*entry| {
        if (entry.id.bits == 0) {
            if (available == null) available = entry;
        } else if (std.mem.eql(u8, &entry.key, &hash)) {
            entry.references += 1;
            return entry.id;
        }
    }
    const entry = available orelse return error.PipelineCapacityExceeded;
    const id = try ctx.objects.pipeline.add(.{ .handle = null, .layout = null, .bindless = false, .push_bytes = 0 });
    errdefer _ = ctx.objects.pipeline.remove(id);
    entry.* = .{ .id = id, .key = hash, .references = 1, .pending = true, .desc = desc };
    errdefer entry.* = .{};
    try ctx.pipeline_jobs.runOne(core.jobs.JobDesc.init(Job, buildJob, .{ .ctx = ctx, .entry = entry }), &entry.counter);
    return id;
}

fn buildJob(job: *Job) void {
    job.entry.result = switch (job.entry.desc) {
        .graphics => |desc| buildGraphics(job.ctx, desc),
        .compute => |desc| buildCompute(job.ctx, desc),
    };
}

pub fn publish(ctx: *context.Context) void {
    for (ctx.pipeline_entries) |*entry| {
        if (entry.pending and entry.counter.isZero()) {
            entry.pending = false;
            if (entry.result) |result| ctx.objects.pipeline.get(entry.id).?.* = result else |_| {}
        }
    }
}

fn waitForEntry(entry: *const Entry) void {
    // Do not let a main-thread wait execute a compilation job.
    while (true) {
        const remaining = entry.counter.value();
        if (remaining == 0) return;
        _ = thread.waitOnAddress(&entry.counter.count.raw, &remaining, @sizeOf(u32), thread.infinite);
    }
}

pub fn waitAll(ctx: *context.Context) void {
    for (ctx.pipeline_entries) |*entry| {
        if (entry.pending) waitForEntry(entry);
    }
    publish(ctx);
}

pub fn waitPipelines() !void {
    const ctx = try context.get();
    if (ctx.frame_open) return error.FrameStillOpen;
    waitAll(ctx);
    for (ctx.pipeline_entries) |*entry| {
        if (entry.id.bits != 0) _ = try entry.result;
    }
}

pub fn pipelineStatus(id: objects.Pipeline) !bool {
    const ctx = try context.get();
    if (ctx.frame_open) return error.FrameStillOpen;
    publish(ctx);
    const entry = find(ctx, id) orelse return error.InvalidPipeline;
    if (entry.pending) return false;
    _ = try entry.result;
    return true;
}

fn find(ctx: *context.Context, id: objects.Pipeline) ?*Entry {
    if (id.bits == 0) return null;
    for (ctx.pipeline_entries) |*entry| {
        if (entry.id.bits == id.bits) return entry;
    }
    return null;
}

pub fn destroyPipeline(id: objects.Pipeline) !void {
    const ctx = try context.get();
    if (ctx.frame_open) return error.FrameStillOpen;
    const entry = find(ctx, id) orelse return error.InvalidPipeline;
    if (entry.pending) waitForEntry(entry);
    publish(ctx);
    if (entry.references > 1) {
        entry.references -= 1;
        return;
    }
    const object = ctx.objects.pipeline.get(id).?;
    if (object.handle != null) try ctx.enqueue(.{ .pipeline = object.* });
    _ = ctx.objects.pipeline.remove(id);
    entry.* = .{};
}

/// Call once per draw/dispatch before binding. Pass setup and graph transitions
/// still execute when generation has not completed.
pub fn pipelineReady(id: objects.Pipeline) !bool {
    const ctx = try context.get();
    const object = ctx.objects.pipeline.get(id) orelse return error.InvalidPipeline;
    if (object.handle != null) return true;
    ctx.pipeline_stats.skipped += 1;
    return false;
}

test "pipeline description hash is stable and excludes debug names" {
    const code align(4) = [_]u8{ 1, 2, 3, 4 };
    var desc: GraphicsPipelineDesc = .{ .format = .rgba8_unorm, .vertex = &code, .fragment = &code, .name = "a" };
    const hash = try keyFor(.{ .graphics = desc });
    desc.name = "b";
    try std.testing.expectEqual(hash, try keyFor(.{ .graphics = desc }));
    desc.depth = true;
    try std.testing.expect(!std.mem.eql(u8, &hash, &try keyFor(.{ .graphics = desc })));
    desc.vertex_constants = &.{ .{ .id = 5, .value = 1 }, .{ .id = 3, .value = 2 } };
    const specialized = try keyFor(.{ .graphics = desc });
    desc.vertex_constants = &.{ .{ .id = 3, .value = 2 }, .{ .id = 5, .value = 1 } };
    try std.testing.expectEqual(specialized, try keyFor(.{ .graphics = desc }));
    desc.vertex_constants = &.{ .{ .id = 5, .value = 2 }, .{ .id = 5, .value = 1 } };
    try std.testing.expectError(error.DuplicateSpecializationConstant, keyFor(.{ .graphics = desc }));
}
