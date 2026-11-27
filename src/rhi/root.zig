const std = @import("std");
const core = @import("core");
const build_options = @import("build_options");
const caps = @import("caps.zig");
const Device = @import("device.zig").Device;
const instance = @import("instance.zig");
const Loader = @import("vk/loader.zig").Loader;

pub const Caps = caps.Caps;
pub const Tier = caps.Tier;
pub const ValidationCounts = instance.ValidationCounts;

pub const GpuInfo = struct {
    caps: Caps,
    tier: Tier,
};

const State = struct {
    dll: Loader,
    instance: instance.Instance,
    device: Device,
};

var state: ?State = null;
// Vulkan can call back from other threads. Keep this address stable through instance destruction.
var validation: instance.Validation = .{};

/// Startup and shutdown are owned by the main thread.
pub fn init(windowed: bool) !GpuInfo {
    if (state != null) return error.VulkanAlreadyInitialized;
    validation = .{};
    var scratch = try core.memory.Arena.init(null);
    defer scratch.deinit() catch |err| {
        core.log.write(.err, .vulkan, .{ .event = .arena_release_failed, .reason = err });
    };
    const dll = try Loader.open();
    errdefer dll.library.close();
    const vk_instance = try instance.Instance.create(dll, &scratch, windowed, if (build_options.vk_validation) &validation else null);
    errdefer vk_instance.destroy();
    const physical = try caps.select(vk_instance.dispatch, vk_instance.handle, &scratch);
    const device = try Device.create(vk_instance, physical);
    state = .{ .dll = dll, .instance = vk_instance, .device = device };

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
    current.device.destroy();
    current.instance.destroy();
    current.dll.library.close();
    state = null;
}

pub fn validationCounts() ValidationCounts {
    return validation.counts();
}

test {
    _ = caps;
}
