const std = @import("std");
const platform = @import("platform");
const core = @import("core");
const vk = @import("vulkan_c");
const loader = @import("vk/loader.zig");
const check = loader.check;
const Instance = @import("instance.zig").Instance;
const Device = @import("device.zig").Device;
const context = @import("context.zig");
const objects = @import("objects.zig");
const commands = @import("commands.zig");

pub const PresentMode = enum(u32) {
    fifo = vk.VK_PRESENT_MODE_FIFO_KHR,
    mailbox = vk.VK_PRESENT_MODE_MAILBOX_KHR,
    immediate = vk.VK_PRESENT_MODE_IMMEDIATE_KHR,
};

pub const Image = extern struct {
    texture: objects.Texture,
    view: objects.TextureView,
};

const Slot = extern struct {
    image: Image = .{ .texture = .none, .view = .none },
    finished: objects.Semaphore = .none,
    retired_view: vk.VkImageView = null,
    retired_finished: vk.VkSemaphore = null,
};

pub const Generation = struct {
    arena: core.memory.Arena,
    handle: vk.VkSwapchainKHR = null,
    images: []Slot = &.{},
    extent: commands.Extent2D,
    acquired: ?u32 = null,
    first_present: ?u32 = null,
    next: ?*Generation = null,

    /// Invalidate borrowed handles immediately, keeping the native objects alive for the queue.
    fn detach(self: *Generation, storage: *objects.Storage) void {
        for (self.images) |*slot| {
            if (storage.view.get(slot.image.view)) |view| slot.retired_view = view.handle;
            if (storage.semaphore.get(slot.finished)) |semaphore| slot.retired_finished = semaphore.handle;
            _ = storage.view.remove(slot.image.view);
            _ = storage.texture.remove(slot.image.texture);
            _ = storage.semaphore.remove(slot.finished);
        }
    }

    pub fn destroy(self: *Generation, device: *const Device) void {
        const d = &device.dispatch;
        for (self.images) |slot| {
            d.vkDestroyImageView(device.handle, slot.retired_view, null);
            d.vkDestroySemaphore(device.handle, slot.retired_finished, null);
        }
        d.vkDestroySwapchainKHR.?(device.handle, self.handle, null);
        var arena = self.arena;
        releaseArena(&arena);
    }
};

const State = struct {
    surface: vk.VkSurfaceKHR,
    physical: vk.VkPhysicalDevice,
    dispatch: loader.Instance.Type,
    format: vk.VkSurfaceFormatKHR,
    available: [context.frames_in_flight]objects.Semaphore,
    active: ?*Generation = null,
    pending: ?*Generation = null,
    client_extent: commands.Extent2D = .{ .width = 0, .height = 0 },
    requested_mode: PresentMode = .fifo,
    dirty: bool = true,
};

var current: ?State = null;

pub fn createSurface(instance: Instance, native: platform.window.NativeHandle) !vk.VkSurfaceKHR {
    const info: vk.VkWin32SurfaceCreateInfoKHR = .{
        .sType = vk.VK_STRUCTURE_TYPE_WIN32_SURFACE_CREATE_INFO_KHR,
        .hinstance = win32Handle(vk.HINSTANCE, native.hinstance),
        .hwnd = win32Handle(vk.HWND, native.hwnd),
    };
    var surface: vk.VkSurfaceKHR = null;
    try check(instance.dispatch.vkCreateWin32SurfaceKHR.?(instance.handle, &info, null, &surface), "vkCreateWin32SurfaceKHR");
    return surface;
}

fn win32Handle(comptime T: type, bits: usize) T {
    // Win32 handles are opaque values, even when the C headers declare them as pointers.
    const Handle = extern union { bits: usize, native: T };
    return (Handle{ .bits = bits }).native;
}

pub fn init(instance: Instance, physical: vk.VkPhysicalDevice, surface: vk.VkSurfaceKHR, scratch: *core.memory.Arena) !void {
    const formats = try loader.enumerate(vk.VkSurfaceFormatKHR, scratch, "vkGetPhysicalDeviceSurfaceFormatsKHR", instance.dispatch.vkGetPhysicalDeviceSurfaceFormatsKHR.?, .{ physical, surface });
    const format = try chooseFormat(formats);
    const ctx = try context.get();
    try ctx.device.setDebugName(vk.VK_OBJECT_TYPE_SURFACE_KHR, @intFromPtr(surface), "Win32 surface");
    var available: [context.frames_in_flight]objects.Semaphore = undefined;
    for (&available, 0..) |*semaphore, index| {
        var name: [64]u8 = undefined;
        semaphore.* = try objects.createBinarySemaphore(try std.mem.printSentinel(&name, "Acquire semaphore {d}", .{index}, 0));
    }
    current = .{ .surface = surface, .physical = physical, .dispatch = instance.dispatch, .format = format, .available = available };
}

fn chooseFormat(formats: []const vk.VkSurfaceFormatKHR) !vk.VkSurfaceFormatKHR {
    for ([_]objects.Format{ .bgra8_srgb, .rgba8_srgb, .bgra8_unorm, .rgba8_unorm }) |preferred| {
        for (formats) |format| {
            if (format.colorSpace == vk.VK_COLOR_SPACE_SRGB_NONLINEAR_KHR and format.format == @backingInt(preferred)) return format;
        }
    }
    return error.NoSupportedSurfaceFormat;
}

pub fn colorFormat() !objects.Format {
    const state = current orelse return error.NoWindowSurface;
    return @fromBackingInt(@intCast(state.format.format));
}

/// Called at structural changes, before opening the frame or acquiring an image.
pub fn configure(size: commands.Extent2D, mode: PresentMode) !?commands.Extent2D {
    const state = if (current) |*value| value else return error.NoWindowSurface;
    if (size.width == 0 or size.height == 0) {
        state.dirty = true;
        return null;
    }
    if (!state.dirty and size.width == state.client_extent.width and size.height == state.client_extent.height and mode == state.requested_mode)
        return state.active.?.extent;
    state.dirty = true;

    const ctx = try context.get();
    if (ctx.frame_open) return error.FrameStillOpen;
    var caps: vk.VkSurfaceCapabilitiesKHR = undefined;
    try check(state.dispatch.vkGetPhysicalDeviceSurfaceCapabilitiesKHR.?(state.physical, state.surface, &caps), "vkGetPhysicalDeviceSurfaceCapabilitiesKHR");

    const extent: commands.Extent2D = if (caps.currentExtent.width != std.math.maxInt(u32))
        .{ .width = caps.currentExtent.width, .height = caps.currentExtent.height }
    else
        .{
            .width = std.math.clamp(size.width, caps.minImageExtent.width, caps.maxImageExtent.width),
            .height = std.math.clamp(size.height, caps.minImageExtent.height, caps.maxImageExtent.height),
        };
    if (extent.width == 0 or extent.height == 0) return null;

    const usage: objects.TextureUsage = .{ .color_attachment = true, .transfer_src = true };
    const usage_flags: u32 = @bitCast(usage);
    if (caps.supportedUsageFlags & usage_flags != usage_flags) return error.UnsupportedSwapchainUsage;
    const composite: vk.VkCompositeAlphaFlagBitsKHR = if (caps.supportedCompositeAlpha & vk.VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR != 0)
        vk.VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR
    else
        caps.supportedCompositeAlpha & (0 -% caps.supportedCompositeAlpha);
    const image_count = if (caps.maxImageCount == 0) caps.minImageCount + 1 else @min(caps.minImageCount + 1, caps.maxImageCount);

    var arena = try core.memory.Arena.init(1024 * 1024);
    const generation = arena.create(Generation) catch |err| {
        releaseArena(&arena);
        return err;
    };
    generation.* = .{ .arena = arena, .extent = extent };
    // Keep the partially created generation owned by this function until it is published.
    var published = false;
    defer if (!published) {
        generation.detach(&ctx.objects);
        generation.destroy(&ctx.device);
    };
    const mark = generation.arena.mark();
    const modes = try loader.enumerate(vk.VkPresentModeKHR, &generation.arena, "vkGetPhysicalDeviceSurfacePresentModesKHR", state.dispatch.vkGetPhysicalDeviceSurfacePresentModesKHR.?, .{ state.physical, state.surface });
    const selected: PresentMode = if (std.mem.findScalar(vk.VkPresentModeKHR, modes, @backingInt(mode)) != null) mode else .fifo;
    generation.arena.resetTo(mark);

    const old = state.active;
    const info: vk.VkSwapchainCreateInfoKHR = .{
        .sType = vk.VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR,
        .surface = state.surface,
        .minImageCount = image_count,
        .imageFormat = state.format.format,
        .imageColorSpace = state.format.colorSpace,
        .imageExtent = .{ .width = extent.width, .height = extent.height },
        .imageArrayLayers = 1,
        .imageUsage = usage_flags,
        .imageSharingMode = vk.VK_SHARING_MODE_EXCLUSIVE,
        .preTransform = caps.currentTransform,
        .compositeAlpha = composite,
        .presentMode = @backingInt(selected),
        .clipped = vk.VK_TRUE,
        .oldSwapchain = if (old) |previous| previous.handle else null,
    };
    // Vulkan retires oldSwapchain even when creation fails.
    if (old) |previous| {
        previous.detach(&ctx.objects);
        previous.next = state.pending;
        state.pending = previous;
        state.active = null;
    }
    const d = &ctx.device.dispatch;
    const device = ctx.device.handle;
    var handle: vk.VkSwapchainKHR = null;
    const result = d.vkCreateSwapchainKHR.?(device, &info, null, &handle);
    if (result == vk.VK_ERROR_OUT_OF_DATE_KHR) return null;
    try check(result, "vkCreateSwapchainKHR");
    generation.handle = handle;
    try ctx.device.setDebugName(vk.VK_OBJECT_TYPE_SWAPCHAIN_KHR, @intFromPtr(handle), "Window swapchain");
    const images = try loader.enumerate(vk.VkImage, &generation.arena, "vkGetSwapchainImagesKHR", d.vkGetSwapchainImagesKHR.?, .{ device, handle });
    generation.images = try generation.arena.allocSlice(Slot, images.len);
    @memset(generation.images, .{});
    for (images, generation.images, 0..) |image, *slot, index| {
        var name: [64]u8 = undefined;
        const image_name = try std.mem.printSentinel(&name, "Swapchain color {d}", .{index}, 0);
        slot.image.texture = try objects.borrowSwapchainTexture(image, .{
            .width = extent.width,
            .height = extent.height,
            .format = @fromBackingInt(@intCast(state.format.format)),
            .usage = usage,
            .name = image_name,
        });
        slot.image.view = try objects.createTextureView(.{ .texture = slot.image.texture, .name = image_name });
        slot.finished = try objects.createBinarySemaphore(try std.mem.printSentinel(&name, "Present semaphore {d}", .{index}, 0));
    }
    state.active = generation;
    state.client_extent = size;
    state.requested_mode = mode;
    state.dirty = false;
    published = true;
    core.log.write(.info, .vulkan, .{
        .event = .swapchain_created,
        .width = extent.width,
        .height = extent.height,
        .images = images.len,
        .format = @as(objects.Format, @fromBackingInt(@intCast(state.format.format))),
        .requested_mode = mode,
        .present_mode = selected,
    });
    return extent;
}

/// beginFrame has waited for this frame slot's prior submission to consume its acquire semaphore.
pub fn acquire() !?Image {
    const state = if (current) |*value| value else return error.NoWindowSurface;
    if (state.dirty) return null;
    const ctx = try context.get();
    if (!ctx.frame_open) return error.NoOpenFrame;
    const generation = state.active.?;
    if (generation.acquired != null) return error.SwapchainImageAlreadyAcquired;
    const semaphore = ctx.objects.semaphore.get(state.available[ctx.frame_index]).?.handle;
    var index: u32 = undefined;
    const result = ctx.device.dispatch.vkAcquireNextImageKHR.?(ctx.device.handle, generation.handle, 50 * std.time.ns_per_ms, semaphore, null, &index);
    switch (result) {
        vk.VK_SUCCESS => {},
        vk.VK_SUBOPTIMAL_KHR => state.dirty = true,
        vk.VK_ERROR_OUT_OF_DATE_KHR => {
            state.dirty = true;
            return null;
        },
        vk.VK_TIMEOUT, vk.VK_NOT_READY => return null,
        else => try check(result, "vkAcquireNextImageKHR"),
    }
    generation.acquired = index;
    return generation.images[index].image;
}

pub const Presentation = extern struct { value: u64, presented: bool };

pub fn submitAndPresent(cmd: context.CommandBuffer) !Presentation {
    const state = if (current) |*value| value else return error.NoWindowSurface;
    const generation = state.active orelse return error.NoActiveSwapchain;
    const index = generation.acquired orelse return error.NoAcquiredSwapchainImage;
    const ctx = try context.get();
    const finished = generation.images[index].finished;
    const value = try context.submitWithBinarySignal(.graphics, &.{cmd}, &.{.{
        .semaphore = state.available[ctx.frame_index],
        .stages = commands.Stage.color_output,
    }}, finished);
    generation.acquired = null;

    // Waiting on reacquisition of the first presented image proves that presentation on the
    // replacement has advanced past the retired swapchains. The submit's timeline covers that wait.
    if (generation.first_present == index) {
        while (state.pending) |previous| {
            const next = previous.next;
            try ctx.enqueue(.{ .swapchain = previous });
            state.pending = next;
        }
        generation.first_present = null;
    }

    const semaphore = ctx.objects.semaphore.get(finished).?.handle;
    const info: vk.VkPresentInfoKHR = .{
        .sType = vk.VK_STRUCTURE_TYPE_PRESENT_INFO_KHR,
        .waitSemaphoreCount = 1,
        .pWaitSemaphores = &semaphore,
        .swapchainCount = 1,
        .pSwapchains = &generation.handle,
        .pImageIndices = &index,
    };
    const result = ctx.device.dispatch.vkQueuePresentKHR.?(ctx.device.graphics, &info);
    switch (result) {
        vk.VK_SUCCESS => {
            if (state.pending != null and generation.first_present == null) generation.first_present = index;
        },
        vk.VK_SUBOPTIMAL_KHR, vk.VK_ERROR_OUT_OF_DATE_KHR => state.dirty = true,
        else => try check(result, "vkQueuePresentKHR"),
    }
    return .{ .value = value, .presented = result != vk.VK_ERROR_OUT_OF_DATE_KHR };
}

pub fn shutdown(ctx: *context.Context) void {
    const state = current orelse return;
    // Context has waited for device idle, the shutdown fallback for core WSI.
    if (state.active) |generation| {
        generation.detach(&ctx.objects);
        generation.destroy(&ctx.device);
    }
    var pending = state.pending;
    while (pending) |generation| {
        pending = generation.next;
        generation.destroy(&ctx.device);
    }
    current = null;
}

fn releaseArena(arena: *core.memory.Arena) void {
    arena.deinit() catch |err| {
        core.log.write(.err, .vulkan, .{ .event = .arena_release_failed, .reason = err });
    };
}
