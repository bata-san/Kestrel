const std = @import("std");
const manifest = @import("shader_manifest");
const gpu = @import("gpu_types.zig");
const rhi = @import("rhi");
const core = @import("core");
const time = @import("platform").time;

pub const Codes = [manifest.permutations.len][]align(4) const u8;
pub const embedded: Codes = result: {
    var codes: Codes = undefined;
    for (manifest.permutations, &codes) |variant, *code| {
        const bytes align(4) = @embedFile(variant.name).*;
        code.* = &bytes;
    }
    break :result codes;
};

const descriptions = manifest.manifest.pipelines;

pub const Handles = struct {
    ids: [descriptions.len]rhi.Pipeline = @splat(.none),

    pub fn get(self: Handles, comptime name: []const u8) rhi.Pipeline {
        inline for (descriptions, 0..) |desc, i| {
            if (comptime std.mem.eql(u8, desc.name, name)) return self.ids[i];
        }
        unreachable;
    }

    pub fn ready(self: Handles) !bool {
        var all_ready = true;
        var failure: ?anyerror = null;
        for (self.ids) |id| {
            if (id.bits == 0) continue;
            const is_ready = rhi.pipelineStatus(id) catch |err| {
                failure = err;
                continue;
            };
            all_ready = all_ready and is_ready;
        }
        if (all_ready) {
            if (failure) |err| return err;
        }
        return all_ready;
    }

    pub fn retire(self: Handles) void {
        for (self.ids) |id| {
            if (id.bits != 0) rhi.destroyPipeline(id) catch |err|
                core.log.write(.err, .vulkan, .{ .event = .pipeline_retire_failed, .reason = err });
        }
    }
};

const Stage = @TypeOf(manifest.manifest.shaders[0].stage);

fn shaderIndex(comptime name: []const u8, comptime stage: Stage) usize {
    for (manifest.permutations, 0..) |variant, i| {
        if (std.mem.eql(u8, variant.name, name)) {
            if (variant.shader.stage != stage) @compileError("Wrong shader stage in pipeline manifest: " ++ name);
            return i;
        }
    }
    @compileError("Unknown shader in pipeline manifest: " ++ name);
}

fn codeFor(codes: Codes, comptime name: []const u8, comptime stage: Stage) []align(4) const u8 {
    return if (name.len == 0) &.{} else codes[comptime shaderIndex(name, stage)];
}

fn constantsFor(comptime name: []const u8, comptime stage: Stage) []const rhi.SpecializationConstant {
    if (name.len == 0) return &.{};
    return comptime result: {
        const constants = manifest.permutations[shaderIndex(name, stage)].constants;
        var entries: [constants.len]rhi.SpecializationConstant = undefined;
        for (constants, &entries) |source, *target| target.* = .{ .id = source.id, .value = source.value };
        const result = entries;
        break :result &result;
    };
}

pub fn request(format: rhi.Format, codes: Codes) !Handles {
    var result: Handles = .{};
    errdefer result.retire();
    const rt_ok = rhi.rtSupported();
    inline for (descriptions, &result.ids) |desc, *id| {
        if (!desc.requires_rt or rt_ok) {
            const push_bytes = switch (desc.push) {
                .none => 0,
                .cubes => @sizeOf(gpu.CubePush),
                .post => @sizeOf(gpu.PostPush),
                .scene => @sizeOf(gpu.ScenePush),
                .dfg => @sizeOf(gpu.DfgPush),
                .atmosphere => @sizeOf(gpu.AtmospherePush),
                .exposure => @sizeOf(gpu.ExposurePush),
                .hiz => @sizeOf(gpu.HizPush),
                .tone => @sizeOf(gpu.TonePush),
                .gtao => @sizeOf(gpu.GtaoPush),
                .gi => @sizeOf(gpu.GiPush),
                .ssr => @sizeOf(gpu.SsrPush),
                .upscale => @sizeOf(gpu.UpscalePush),
                .ui_blur => @sizeOf(gpu.UiBlurPush),
                .ui_sdf => @sizeOf(gpu.UiSdfPush),
                .ui_vector => @sizeOf(gpu.UiVectorPush),
            };
            if (desc.compute.len != 0) {
                if (try rhi.graphicsQueueSupportsCompute()) {
                    id.* = try rhi.createComputePipeline(.{
                        .shader = codeFor(codes, desc.compute, .compute),
                        .constants = constantsFor(desc.compute, .compute),
                        .name = (desc.name ++ ""),
                        .push_bytes = push_bytes,
                    });
                }
            } else {
                id.* = try rhi.createGraphicsPipeline(.{
                    .vertex = codeFor(codes, desc.vertex, .vertex),
                    .fragment = codeFor(codes, desc.fragment, .fragment),
                    .vertex_constants = constantsFor(desc.vertex, .vertex),
                    .fragment_constants = constantsFor(desc.fragment, .fragment),
                    .name = (desc.name ++ ""),
                    .format = switch (desc.format) {
                        .output => format,
                        .rgba8 => .rgba8_unorm,
                        .hdr => .rgba16_float,
                        .none => null,
                    },
                    .bindless = desc.bindless,
                    .push_bytes = push_bytes,
                    .depth = desc.depth != .off,
                    .depth_read_only = desc.depth == .equal or desc.depth == .read,
                    .depth_greater_or_equal = desc.depth == .read,
                    .dynamic_cull = desc.dynamic_cull,
                    .alpha_blend = desc.alpha_blend,
                    .lines = desc.lines,
                });
            }
        }
    }
    return result;
}

pub fn prewarm(format: rhi.Format, codes: Codes) !Handles {
    const start = time.now();
    const pipelines = try request(format, codes);
    errdefer pipelines.retire();
    try rhi.waitPipelines();
    var count: usize = 0;
    for (pipelines.ids) |id| {
        if (id.bits != 0) count += 1;
    }
    core.log.write(.info, .vulkan, .{
        .event = .pipelines_prewarmed,
        .pipeline_count = count,
        .permutations = manifest.permutations.len,
        .disk_cache_loaded = rhi.pipelineCacheLoaded(),
        .elapsed_ns = time.ticksToNs(time.now() - start),
    });
    return pipelines;
}
