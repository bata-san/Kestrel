const std = @import("std");
const core = @import("core");
const rhi = @import("rhi");
const rg = @import("rendergraph");
const gpu = @import("../gpu_types.zig");
const data = @import("data.zig");
const pipelines = @import("../shader_pipelines.zig");
const sdk = @import("upscaler_sdk.zig");

pub const State = struct {
    probe: sdk.Probe = .{},
    frame_index: u32 = 0,
    prev_vp: gpu.Matrix = gpu.Matrix.from(core.math.Mat4.identity.m),
    has_prev_vp: bool = false,
    logged: bool = false,

    pub fn init(mode: data.Upscaler) State {
        return .{ .probe = sdk.Probe.init(mode) };
    }

    pub fn syncMode(self: *State, mode: data.Upscaler) void {
        if (self.probe.requested != mode) {
            self.probe.deinit();
            self.probe = sdk.Probe.init(mode);
            self.has_prev_vp = false;
            self.frame_index = 0;
            self.logged = false;
        }
    }

    pub fn retire(self: *State) void {
        self.probe.deinit();
    }
};

pub fn isTemporal(mode: data.Upscaler) bool {
    return switch (mode) {
        .taa, .fsr, .dlaa, .dlss, .xess => true,
        .off => false,
    };
}

pub fn scaleRatio(mode: data.Upscaler, quality: data.UpscalerQuality) f32 {
    if (!isTemporal(mode)) return 1.0;
    if (mode == .taa or mode == .dlaa) return 1.0;
    return switch (quality) {
        .native => 1.0,
        .quality => 1.0 / 1.5, // 66.7% (FSR/DLSS/XeSS Quality standard)
        .balanced => 1.0 / 1.7, // 58.8% (Balanced standard)
        .performance => 0.5, // 50.0% (Performance standard)
    };
}

pub fn renderExtent(display: rhi.Extent2D, mode: data.Upscaler, quality: data.UpscalerQuality) rhi.Extent2D {
    const ratio = scaleRatio(mode, quality);
    if (ratio >= 0.999) return display;
    const raw_w: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(display.width)) * ratio));
    const raw_h: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(display.height)) * ratio));
    // Round to even dimensions >= 16 for clean half-res GI and compute tile alignment.
    return .{
        .width = @max(16, (raw_w + 1) & ~@as(u32, 1)),
        .height = @max(16, (raw_h + 1) & ~@as(u32, 1)),
    };
}

fn halton(index_1based: u32, base: u32) f32 {
    var f: f32 = 1.0;
    var r: f32 = 0.0;
    var i = index_1based;
    const bf: f32 = @floatFromInt(base);
    while (i > 0) {
        f /= bf;
        r += f * @as(f32, @floatFromInt(i % base));
        i /= base;
    }
    return r;
}

/// Returns sub-pixel Halton (2, 3) jitter in render pixels within [-0.5, 0.5].
pub fn jitterPixels(frame_index: u32, mode: data.Upscaler) [2]f32 {
    if (!isTemporal(mode)) return .{ 0, 0 };
    const phase = (frame_index % 16) + 1;
    return .{ halton(phase, 2) - 0.5, halton(phase, 3) - 0.5 };
}

/// Applies sub-pixel clip-space jitter to an unjittered view-projection matrix.
pub fn jitteredViewProjection(unjittered_vp: core.math.Mat4, render_size: rhi.Extent2D, jitter_px: [2]f32) core.math.Mat4 {
    if (jitter_px[0] == 0 and jitter_px[1] == 0) return unjittered_vp;
    const jx = (jitter_px[0] * 2.0) / @as(f32, @floatFromInt(render_size.width));
    const jy = (jitter_px[1] * 2.0) / @as(f32, @floatFromInt(render_size.height));
    return core.math.Mat4.translation(core.math.Vec3.init(jx, jy, 0)).mul(unjittered_vp);
}

const TemporalBindings = struct {
    color: rg.Ref(.compute_sampled),
    depth: rg.Ref(.compute_sampled),
    history_in: rg.Ref(.compute_sampled),
    lighting: rg.Ref(.compute_storage_read),
    history_out: rg.Ref(.compute_storage_write),
};

const RcasBindings = struct {
    source: rg.Ref(.compute_sampled),
    output: rg.Ref(.compute_storage_write),
};

const TemporalArgs = struct {
    state: *State,
    pipeline: rhi.Pipeline,
    render_size: rhi.Extent2D,
    display_size: rhi.Extent2D,
    unjittered_vp: gpu.Matrix,
    jitter: [2]f32,
    sharpness: f32,
    mode: data.Upscaler,
    history_valid: bool,
};

const RcasArgs = struct {
    pipeline: rhi.Pipeline,
    render_size: rhi.Extent2D,
    display_size: rhi.Extent2D,
    sharpness: f32,
};

pub fn add(
    state: *State,
    builder: *rg.Builder,
    render_size: rhi.Extent2D,
    display_size: rhi.Extent2D,
    hdr_color: rg.Resource,
    depth: rg.Resource,
    lighting: rg.Resource,
    unjittered_vp: core.math.Mat4,
    jitter: [2]f32,
    view: data.View,
    handles: pipelines.Handles,
) !rg.Resource {
    state.syncMode(view.upscaler);

    const hist = try builder.history(.{ .image = .{
        .width = display_size.width,
        .height = display_size.height,
        .format = .rgba16_float,
        .usage = .{ .storage = true, .sampled = true },
        .name = "Upscale temporal history",
    } });

    const sharpened = try builder.create(.{ .image = .{
        .width = display_size.width,
        .height = display_size.height,
        .format = .rgba16_float,
        .usage = .{ .storage = true, .sampled = true },
        .name = "Upscaled HDR",
    } });

    try builder.addPass("Upscale temporal", TemporalBindings{
        .color = hdr_color.bind(.compute_sampled),
        .depth = depth.bind(.compute_sampled),
        .history_in = hist.previous.bind(.compute_sampled),
        .lighting = lighting.bind(.compute_storage_read),
        .history_out = hist.current.bind(.compute_storage_write),
    }, TemporalArgs{
        .state = state,
        .pipeline = handles.get("pbr_upscale_temporal"),
        .render_size = render_size,
        .display_size = display_size,
        .unjittered_vp = gpu.Matrix.from(unjittered_vp.m),
        .jitter = jitter,
        .sharpness = view.sharpness,
        .mode = view.upscaler,
        .history_valid = hist.valid,
    }, recordTemporal);

    try builder.addPass("Upscale RCAS", RcasBindings{
        .source = hist.current.bind(.compute_sampled),
        .output = sharpened.bind(.compute_storage_write),
    }, RcasArgs{
        .pipeline = handles.get("pbr_upscale_rcas"),
        .render_size = render_size,
        .display_size = display_size,
        .sharpness = view.sharpness,
    }, recordRcas);

    return sharpened;
}

fn modeCode(mode: data.Upscaler) u32 {
    return switch (mode) {
        .fsr => 0,
        .taa, .dlaa => 1,
        .dlss => 2,
        .xess => 3,
        else => 0,
    };
}

fn recordTemporal(ctx: rg.Context(TemporalBindings), args: TemporalArgs) anyerror!void {
    if (!args.state.logged) {
        core.log.write(.info, .vulkan, .{
            .event = .upscaler_active,
            .requested = args.state.probe.requested,
            .backend = args.state.probe.active,
            .dll_loaded = args.state.probe.dll_loaded,
            .render_w = args.render_size.width,
            .render_h = args.render_size.height,
            .display_w = args.display_size.width,
            .display_h = args.display_size.height,
        });
        args.state.logged = true;
    }

    const use_history = args.history_valid and args.state.has_prev_vp;
    const flags: u32 = @as(u32, @intFromBool(use_history)) | (modeCode(args.mode) << 1);
    const push: gpu.UpscalePush = .{
        .prev_vp = if (args.state.has_prev_vp) args.state.prev_vp else args.unjittered_vp,
        .frame = .{ .value = try rhi.bufferDeviceAddress(ctx.buffer(.lighting, 0)) },
        .color_image = ctx.image(.color, 0).sampled.?,
        .depth_image = ctx.image(.depth, 0).sampled.?,
        .history_image = ctx.image(.history_in, 0).sampled.?,
        .destination_image = ctx.image(.history_out, 0).storage.?,
        .render_size = .{ .width = args.render_size.width, .height = args.render_size.height },
        .display_size = .{ .width = args.display_size.width, .height = args.display_size.height },
        .jitter = args.jitter,
        .sharpness = args.sharpness,
        .flags = flags,
    };

    try rhi.bindComputePipeline(ctx.cmd, args.pipeline);
    try rhi.pushConstants(ctx.cmd, args.pipeline, std.mem.asBytes(&push));
    try rhi.dispatch(ctx.cmd, (args.display_size.width + 7) / 8, (args.display_size.height + 7) / 8, 1);

    // Advance temporal state only when commands are actually recorded (never during prepare() dry-run).
    args.state.prev_vp = args.unjittered_vp;
    args.state.has_prev_vp = true;
    args.state.frame_index +%= 1;
}

fn recordRcas(ctx: rg.Context(RcasBindings), args: RcasArgs) anyerror!void {
    const push: gpu.UpscalePush = .{
        .prev_vp = gpu.Matrix.from(core.math.Mat4.identity.m),
        .frame = .{ .value = 0 },
        .color_image = ctx.image(.source, 0).sampled.?,
        .depth_image = 0,
        .history_image = 0,
        .destination_image = ctx.image(.output, 0).storage.?,
        .render_size = .{ .width = args.render_size.width, .height = args.render_size.height },
        .display_size = .{ .width = args.display_size.width, .height = args.display_size.height },
        .jitter = .{ 0, 0 },
        .sharpness = args.sharpness,
        .flags = 0,
    };
    try rhi.bindComputePipeline(ctx.cmd, args.pipeline);
    try rhi.pushConstants(ctx.cmd, args.pipeline, std.mem.asBytes(&push));
    try rhi.dispatch(ctx.cmd, (args.display_size.width + 7) / 8, (args.display_size.height + 7) / 8, 1);
}
