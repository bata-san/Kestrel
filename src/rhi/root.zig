const std = @import("std");
const platform = @import("platform");
const vk = @import("vulkan_c");
const core = @import("core");
const build_options = @import("build_options");
const caps = @import("caps.zig");
const Device = @import("device.zig").Device;
const instance = @import("instance.zig");
const Loader = @import("vk/loader.zig").Loader;

const context = @import("context.zig");
const objects = @import("objects.zig");
const commands = @import("commands.zig");
const pipeline = @import("pipeline.zig");
const swapchain = @import("swapchain.zig");

pub const PresentMode = swapchain.PresentMode;
pub const Presentation = swapchain.Presentation;
pub const swapchainFormat = swapchain.colorFormat;
pub const configureSwapchain = swapchain.configure;
pub const acquireSwapchainImage = swapchain.acquire;
pub const submitAndPresent = swapchain.submitAndPresent;

pub const Pipeline = objects.Pipeline;
pub const SpecializationConstant = pipeline.Constant;
pub const GraphicsPipelineDesc = pipeline.GraphicsPipelineDesc;
pub const markMainFrame = pipeline.markMainFrame;
pub const pipelineStats = pipeline.stats;
pub const pipelineCacheLoaded = pipeline.cacheLoaded;
pub const pipelineReady = pipeline.pipelineReady;
pub const pipelineStatus = pipeline.pipelineStatus;
pub const waitPipelines = pipeline.waitPipelines;
pub const createGraphicsPipeline = pipeline.createGraphicsPipeline;
pub const createComputePipeline = pipeline.createComputePipeline;
pub const bindComputePipeline = pipeline.bindComputePipeline;
pub const dispatch = pipeline.dispatch;
pub const destroyPipeline = pipeline.destroyPipeline;
pub const bindGraphicsPipeline = pipeline.bindGraphicsPipeline;
pub const setViewportAndScissor = pipeline.setViewportAndScissor;
pub const draw = pipeline.draw;

pub const Caps = caps.Caps;
pub const Tier = caps.Tier;
pub const ValidationCounts = instance.ValidationCounts;

pub const Queue = context.Queue;
pub const CommandBuffer = context.CommandBuffer;
pub const SubmitWait = context.SubmitWait;
pub const frames_in_flight = context.frames_in_flight;
pub const recording_threads = context.recording_threads;
pub const beginFrame = context.beginFrame;
pub const endFrame = context.endFrame;
pub const beginCommands = context.beginCommands;
pub const endCommands = context.endCommands;
pub const submit = context.submit;
pub const setCommandDependency = context.setCommandDependency;
pub const waitIdle = context.waitIdle;
pub const waitValue = context.waitValue;
pub const collectDestructions = context.collectDestructions;

pub const Buffer = objects.Buffer;
pub const Texture = objects.Texture;
pub const TextureView = objects.TextureView;
pub const Semaphore = objects.Semaphore;
pub const BufferDesc = objects.BufferDesc;
pub const TextureDesc = objects.TextureDesc;
pub const TextureViewDesc = objects.TextureViewDesc;
pub const BufferUsage = objects.BufferUsage;
pub const TextureUsage = objects.TextureUsage;
pub const Format = objects.Format;
pub const Memory = objects.Memory;
pub const Aspect = objects.Aspect;
pub const Subresources = objects.Subresources;
pub const TextureType = objects.TextureType;
pub const ViewType = objects.ViewType;
pub const createBuffer = objects.createBuffer;
pub const createTexture = objects.createTexture;
pub const createTextureView = objects.createTextureView;
pub const createSemaphore = objects.createSemaphore;
pub const destroyBuffer = objects.destroyBuffer;
pub const destroyTexture = objects.destroyTexture;
pub const destroyTextureView = objects.destroyTextureView;
pub const destroySemaphore = objects.destroySemaphore;
pub const signalSemaphore = objects.signalSemaphore;
pub const updateBuffer = @import("commands.zig").updateBuffer;
pub const bufferDeviceAddress = objects.bufferDeviceAddress;
pub const readBuffer = objects.readBuffer;
pub const AliasHeap = objects.AliasHeap;
pub const AliasHeapDesc = objects.AliasHeapDesc;
pub const MemoryRequirements = objects.MemoryRequirements;
pub const textureRequirements = objects.textureRequirements;
pub const bufferRequirements = objects.bufferRequirements;
pub const createAliasHeap = objects.createAliasHeap;
pub const destroyAliasHeap = objects.destroyAliasHeap;
pub const createPlacedBuffer = objects.createPlacedBuffer;
pub const createPlacedTexture = objects.createPlacedTexture;

pub const Stage = commands.Stage;
pub const Access = commands.Access;
pub const Layout = commands.Layout;
pub const Scope = commands.Scope;
pub const MemoryBarrier = commands.MemoryBarrier;
pub const BufferBarrier = commands.BufferBarrier;
pub const TextureBarrier = commands.TextureBarrier;
pub const Extent2D = commands.Extent2D;
pub const ColorTarget = commands.ColorTarget;
pub const pipelineBarrier = commands.pipelineBarrier;
pub const beginLabel = commands.beginLabel;
pub const endLabel = commands.endLabel;
pub const beginRendering = commands.beginRendering;
pub const endRendering = commands.endRendering;
pub const copyTextureToBuffer = commands.copyTextureToBuffer;

pub const validation_enabled = build_options.vk_validation;

pub const GpuInfo = struct {
    caps: Caps,
    tier: Tier,
};

const State = struct {
    dll: Loader,
    instance: instance.Instance,
    surface: vk.VkSurfaceKHR,
};

var state: ?State = null;
// Vulkan can call back from other threads. Keep this address stable through instance destruction.
var validation: instance.Validation = .{};

/// Startup and shutdown are owned by the main thread.
pub fn init(native: ?platform.window.NativeHandle) !GpuInfo {
    return initWithOptions(native, .{});
}

pub const InitOptions = struct { shader_debug_printf: bool = false };

pub fn initWithOptions(native: ?platform.window.NativeHandle, options: InitOptions) !GpuInfo {
    if (options.shader_debug_printf and !build_options.vk_validation) return error.ShaderDebugPrintfRequiresValidation;
    if (state != null) return error.VulkanAlreadyInitialized;
    validation = .{};
    var scratch = try core.memory.Arena.init(null);
    defer scratch.deinit() catch |err| {
        core.log.write(.err, .vulkan, .{ .event = .arena_release_failed, .reason = err });
    };
    const dll = try Loader.open();
    errdefer dll.library.close();
    const vk_instance = try instance.Instance.create(dll, &scratch, native != null, if (build_options.vk_validation) &validation else null, options.shader_debug_printf);
    errdefer vk_instance.destroy();
    const surface = if (native) |window| try swapchain.createSurface(vk_instance, window) else null;
    errdefer if (surface != null) vk_instance.dispatch.vkDestroySurfaceKHR.?(vk_instance.handle, surface, null);
    const physical = try caps.select(vk_instance.dispatch, vk_instance.handle, surface, &scratch);
    const device = try Device.create(vk_instance, physical, surface != null);
    errdefer device.destroy();
    context.current = try context.Context.init(device, physical.caps.queues);
    errdefer {
        context.current.?.deinit();
        context.current = null;
    }
    if (surface != null) try swapchain.init(vk_instance, physical.handle, surface, &scratch);
    state = .{ .dll = dll, .instance = vk_instance, .surface = surface };

    const tier = caps.tier(physical.caps);
    core.log.write(.info, .vulkan, .{
        .event = .device_created,
        .device = std.mem.sliceTo(&physical.caps.device_name, 0),
        .tier = tier,
        .binding_backend = .descriptor_sets,
        .validation = build_options.vk_validation,
    });
    return .{ .caps = physical.caps, .tier = tier };
}

pub fn deinit() void {
    const current = state orelse return;
    const ctx = &context.current.?;
    ctx.deinit();
    ctx.device.destroy();
    context.current = null;
    if (current.surface != null) current.instance.dispatch.vkDestroySurfaceKHR.?(current.instance.handle, current.surface, null);
    current.instance.destroy();
    current.dll.library.close();
    state = null;
}

pub fn synchronizationValidationEnabled() bool {
    return if (state) |active| active.instance.sync_validation else false;
}

pub fn graphicsQueueSupportsCompute() !bool {
    return (try context.get()).device.families.graphics.compute;
}

pub fn validationCounts() ValidationCounts {
    return validation.counts();
}

const binding = @import("binding/root.zig");
pub const BindingKind = binding.Kind;
pub const BindingSlot = binding.Slot;
pub const textureSampler = @import("binding/descriptor_sets.zig").textureSampler;
pub const PredefinedSampler = binding.Sampler;
pub const registerStorageBuffer = binding.registerStorageBuffer;
pub const registerTexture = binding.registerTexture;
pub const bindingIndex = binding.index;
pub const retireBinding = binding.retire;
const rt = @import("rt.zig");
pub const rtSupported = rt.supported;
pub const AccelerationStructure = rt.SceneAccelerationStructure;
pub const RtGeometryInput = rt.GeometryInput;
pub const RtInstanceInput = rt.InstanceInput;
pub const buildAccelerationStructure = rt.build;
pub const prepareUploadSized = @import("upload.zig").prepareSized;
pub const prepareUpload = @import("upload.zig").prepare;
pub const upload_capacity = @import("upload.zig").capacity;
pub const mipByteSize = @import("upload.zig").mipByteSize;
pub const UploadBatch = @import("upload.zig").Batch;
pub const beginRenderingWithDepth = commands.beginRenderingWithDepth;
pub const pushConstants = pipeline.pushConstants;
pub const drawIndexed = pipeline.drawIndexed;
pub const bindIndices32 = pipeline.bindIndices32;
pub const drawIndexedRange = pipeline.drawIndexedRange;
pub const setCullAndWinding = pipeline.setCullAndWinding;

pub const TimestampPool = @import("timestamps.zig").Pool;
pub const timestampFrameSlot = @import("timestamps.zig").frameSlot;

pub const MemoryStats = @import("memory/root.zig").Stats;

pub const TransientMemory = core.metrics.TransientMemory;

/// Record the render graph's transient memory for `--metrics-out` and log it. Call outside frames.
pub fn reportTransientMemory(stats: TransientMemory) void {
    core.metrics.transient_memory = stats;
    core.log.write(.info, .rendergraph, .{
        .event = .transient_memory,
        .aliasing = stats.aliasing,
        .resources = stats.resources,
        .aliased_resources = stats.aliased_resources,
        .heaps = stats.heaps,
        .unaliased_bytes = stats.unaliased_bytes,
        .aliased_bytes = stats.aliased_bytes,
        .allocated_bytes = stats.allocated_bytes,
        .reduction_percent = stats.reduction_percent,
    });
}

pub fn memoryStats() !MemoryStats {
    const ctx = try context.get();
    return ctx.memory.stats(&ctx.device);
}

pub const Ownership = commands.Ownership;

pub const AsyncComputeSupport = struct {
    /// A compute-only queue family exists, so compute work can run beside graphics work.
    available: bool,
    /// Enabled unless the tier is T0, where the gain is small and unmeasured (ENGINE.md §3.6).
    default_enabled: bool,
};

/// Reports no support when Vulkan is not initialized, so CPU tests stay on one queue.
pub fn asyncComputeSupport() AsyncComputeSupport {
    const ctx = context.get() catch return .{ .available = false, .default_enabled = false };
    const device = &ctx.device;
    return .{
        .available = device.compute != null and device.families.compute_only.available,
        .default_enabled = caps.tier(device.caps) != .T0,
    };
}

pub fn queueFamilyIndex(queue: Queue) !u32 {
    const families = (try context.get()).device.families;
    const family = switch (queue) {
        .graphics => families.graphics,
        .compute => families.compute_only,
        .transfer => families.transfer_only,
    };
    if (!family.available) return error.VulkanQueueUnavailable;
    return family.index;
}

test {
    _ = caps;
    _ = @import("memory/root.zig");
}

test {
    _ = @import("pipeline_cache.zig");
    _ = pipeline;
}
