const vk = @import("vulkan_c");
const check = @import("vk/loader.zig").check;
const Device = @import("device.zig").Device;
const context = @import("context.zig");
const objects = @import("objects.zig");
const Extent2D = @import("commands.zig").Extent2D;

pub const GraphicsPipelineDesc = struct {
    format: objects.Format,
    vertex: []align(4) const u8,
    fragment: []align(4) const u8,
    name: [*:0]const u8,
};

pub fn createGraphicsPipeline(desc: GraphicsPipelineDesc) !objects.Pipeline {
    const ctx = try context.get();
    if (ctx.frame_open) return error.PipelineCreationDuringFrame;
    if (desc.name[0] == 0) return error.EmptyDebugName;
    const device = &ctx.device;
    const d = &device.dispatch;
    const vertex = try createShader(device, desc.vertex, "Vertex shader");
    defer d.vkDestroyShaderModule(device.handle, vertex, null);
    const fragment = try createShader(device, desc.fragment, "Fragment shader");
    defer d.vkDestroyShaderModule(device.handle, fragment, null);

    const layout_info: vk.VkPipelineLayoutCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO };
    var layout: vk.VkPipelineLayout = null;
    try check(d.vkCreatePipelineLayout(device.handle, &layout_info, null, &layout), "vkCreatePipelineLayout");
    errdefer d.vkDestroyPipelineLayout(device.handle, layout, null);
    try device.setDebugName(vk.VK_OBJECT_TYPE_PIPELINE_LAYOUT, @intFromPtr(layout), desc.name);

    const stages = [_]vk.VkPipelineShaderStageCreateInfo{
        .{ .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = vk.VK_SHADER_STAGE_VERTEX_BIT, .module = vertex, .pName = "main" },
        .{ .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = vk.VK_SHADER_STAGE_FRAGMENT_BIT, .module = fragment, .pName = "main" },
    };
    const vertex_input: vk.VkPipelineVertexInputStateCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO };
    const assembly: vk.VkPipelineInputAssemblyStateCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
        .topology = vk.VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST,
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
        .colorWriteMask = vk.VK_COLOR_COMPONENT_R_BIT | vk.VK_COLOR_COMPONENT_G_BIT | vk.VK_COLOR_COMPONENT_B_BIT | vk.VK_COLOR_COMPONENT_A_BIT,
    };
    const blend: vk.VkPipelineColorBlendStateCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
        .attachmentCount = 1,
        .pAttachments = &attachment,
    };
    const dynamic_states = [_]vk.VkDynamicState{ vk.VK_DYNAMIC_STATE_VIEWPORT, vk.VK_DYNAMIC_STATE_SCISSOR };
    const dynamic: vk.VkPipelineDynamicStateCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO,
        .dynamicStateCount = dynamic_states.len,
        .pDynamicStates = &dynamic_states,
    };
    const format: vk.VkFormat = @intFromEnum(desc.format);
    const rendering: vk.VkPipelineRenderingCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO,
        .colorAttachmentCount = 1,
        .pColorAttachmentFormats = &format,
    };
    const info: vk.VkGraphicsPipelineCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
        .pNext = &rendering,
        .stageCount = stages.len,
        .pStages = &stages,
        .pVertexInputState = &vertex_input,
        .pInputAssemblyState = &assembly,
        .pViewportState = &viewport,
        .pRasterizationState = &raster,
        .pMultisampleState = &multisample,
        .pColorBlendState = &blend,
        .pDynamicState = &dynamic,
        .layout = layout,
    };
    var handle: vk.VkPipeline = null;
    try check(d.vkCreateGraphicsPipelines(device.handle, null, 1, &info, null, &handle), "vkCreateGraphicsPipelines");
    errdefer d.vkDestroyPipeline(device.handle, handle, null);
    try device.setDebugName(vk.VK_OBJECT_TYPE_PIPELINE, @intFromPtr(handle), desc.name);
    return ctx.objects.pipeline.add(.{ .handle = handle, .layout = layout });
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

pub fn destroyPipeline(id: objects.Pipeline) !void {
    try objects.retire(.pipeline, id);
}

pub fn bindGraphicsPipeline(id: context.CommandBuffer, pipeline: objects.Pipeline) !void {
    const ctx = try context.get();
    const handle = try context.recordingHandle(ctx, id);
    const object = ctx.objects.pipeline.get(pipeline) orelse return error.InvalidPipeline;
    ctx.device.dispatch.vkCmdBindPipeline(handle, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, object.handle);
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
