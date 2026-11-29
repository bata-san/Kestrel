const std = @import("std");
const rhi = @import("rhi");
const rg = @import("rendergraph");
const time = @import("platform").time;
const Cubes = @import("cubes.zig").Pass;
const Post = @import("graph10.zig").Post;

pub const gpu_types = @import("gpu_types.zig");
pub const render_scene = @import("scene/data.zig");
pub const shader_reload = @import("shader_reload.zig");
pub const ShaderPipelines = @import("shader_pipelines.zig");
pub const SceneKind = enum {
    triangle,
    cubes,
    graph10,
    spheres,
    model,

    pub fn isPbr(self: SceneKind) bool {
        return self == .spheres or self == .model;
    }
};
const Pbr = @import("scene/pass.zig").Pass;
const Graph10 = struct { cubes: Cubes, post: Post };

pub const Scene = union(SceneKind) {
    triangle: rhi.Pipeline,
    cubes: Cubes,
    graph10: Graph10,
    spheres: Pbr,
    model: Pbr,

    pub fn init(kind: SceneKind, pipelines: ShaderPipelines.Handles) !Scene {
        return switch (kind) {
            .spheres, .model => error.RenderSceneRequired,
            .triangle => .{ .triangle = pipelines.get("triangle") },
            .cubes => .{ .cubes = try .init(pipelines.get("cubes"), null) },
            .graph10 => .{ .graph10 = .{
                .cubes = try Cubes.init(pipelines.get("cubes_equal"), pipelines.get("cubes_depth")),
                .post = .{ .compute_pipeline = pipelines.get("graph10_bloom"), .tone_pipeline = pipelines.get("graph10_tone") },
            } },
        };
    }

    pub fn initRenderScene(kind: SceneKind, persistent: *@import("core").memory.Arena, scratch: *@import("core").memory.Arena, source: render_scene.Data, view: render_scene.View, pipelines: ShaderPipelines.Handles, format: rhi.Format) !Scene {
        if (!kind.isPbr()) return error.InvalidRenderSceneKind;
        const pass = try Pbr.init(persistent, scratch, source, view, pipelines, format);
        return if (kind == .spheres) .{ .spheres = pass } else .{ .model = pass };
    }

    pub fn updateView(self: *Scene, view: render_scene.View) void {
        switch (self.*) {
            .spheres, .model => |*pbr| pbr.updateView(view),
            else => {},
        }
    }

    pub fn placementCount(self: *const Scene) u32 {
        return switch (self.*) {
            .spheres, .model => |*pbr| pbr.placement_count,
            else => 0,
        };
    }

    pub fn clearPendingPlacements(self: *Scene) void {
        switch (self.*) {
            .spheres, .model => |*pbr| pbr.clearPendingPlacements(),
            else => {},
        }
    }

    pub fn updatePlacement(self: *Scene, index: u32, world: @import("core").math.Mat4, normal: @import("core").math.Mat4, flags: u32) void {
        switch (self.*) {
            .spheres, .model => |*pbr| pbr.updatePlacement(index, world, normal, flags),
            else => {},
        }
    }

    pub fn usePipelines(self: *Scene, pipelines: ShaderPipelines.Handles) void {
        switch (self.*) {
            .spheres, .model => |*pbr| {
                pbr.pipelines = pipelines;
                pbr.atmosphere_state.invalidate();
            },
            .triangle => self.triangle = pipelines.get("triangle"),
            .cubes => self.cubes.pipeline = pipelines.get("cubes"),
            .graph10 => |*graph| {
                graph.cubes.pipeline = pipelines.get("cubes_equal");
                graph.cubes.prepass = pipelines.get("cubes_depth");
                graph.post.compute_pipeline = pipelines.get("graph10_bloom");
                graph.post.tone_pipeline = pipelines.get("graph10_tone");
            },
        }
    }

    pub fn add(self: *const Scene, builder: *rg.Builder, extent: rhi.Extent2D, output: rg.Resource) !void {
        if (self.* == .triangle) {
            try builder.addPass("Triangle", TriangleBindings{ .color = output.bind(.color_output) }, TriangleDraw{ .pipeline = self.triangle, .extent = extent }, recordTriangle);
            return;
        }
        const depth_extent = switch (self.*) {
            .spheres, .model => |*pbr| pbr.renderExtent(extent),
            else => extent,
        };
        const depth = try builder.create(.{ .image = .{
            .width = depth_extent.width,
            .height = depth_extent.height,
            .format = .d32_float,
            .usage = .{ .depth_stencil_attachment = true, .sampled = true },
            .name = "Reversed-Z depth",
        } });
        switch (self.*) {
            .triangle => unreachable,
            .spheres, .model => |*pbr| try pbr.add(builder, extent, output, depth),
            .cubes => |*cubes| try cubes.add(builder, extent, output, depth),
            .graph10 => |*graph10| {
                const scene_color = try builder.create(.{ .image = .{
                    .width = extent.width,
                    .height = extent.height,
                    .format = .rgba8_unorm,
                    .usage = .{ .color_attachment = true, .sampled = true },
                    .name = "Graph10 scene color",
                } });
                try graph10.cubes.add(builder, extent, scene_color, depth);
                try graph10.post.add(builder, extent, scene_color, output);
            },
        }
    }

    pub fn verifyAtmosphere(self: *const Scene) !void {
        switch (self.*) {
            .spheres, .model => |*pbr| try pbr.verifyAtmosphere(),
            else => return error.RenderSceneRequired,
        }
    }

    pub fn retire(self: Scene) !void {
        switch (self) {
            .triangle => {},
            .spheres, .model => |pbr| pbr.retire(),
            .cubes => |cubes| try cubes.retire(),
            .graph10 => |graph10| try graph10.cubes.retire(),
        }
    }
};

const TriangleBindings = struct { color: rg.Ref(.color_output) };
const TriangleDraw = extern struct { pipeline: rhi.Pipeline, extent: rhi.Extent2D };

fn recordTriangle(ctx: rg.Context(TriangleBindings), data: TriangleDraw) anyerror!void {
    try rhi.beginRendering(ctx.cmd, data.extent, .{
        .view = ctx.image(.color, 0).view,
        .layout = .color_attachment,
        .clear = .{ 0, 0, 0, 1 },
    });
    if (!try rhi.pipelineReady(data.pipeline)) {
        try rhi.endRendering(ctx.cmd);
        return;
    }
    try rhi.bindGraphicsPipeline(ctx.cmd, data.pipeline);
    try rhi.setViewportAndScissor(ctx.cmd, data.extent);
    try rhi.draw(ctx.cmd, 3);
    try rhi.endRendering(ctx.cmd);
}

pub const FrameTarget = struct {
    image: rg.Image,
    format: rhi.Format,
    extent: rhi.Extent2D,
    initial: rg.State,
    staging: ?rhi.Buffer = null,
    staging_reused: bool = false,
    present: bool = false,

    pub fn importColor(self: FrameTarget, builder: *rg.Builder) !rg.Resource {
        return builder.import(.{ .image = .{
            .width = self.extent.width,
            .height = self.extent.height,
            .format = self.format,
            .usage = .{ .color_attachment = true, .transfer_src = true, .sampled = true },
            .name = "Frame color",
        } }, .{ .image = self.image }, self.initial);
    }

    pub fn addOutput(self: FrameTarget, builder: *rg.Builder, color: rg.Resource) !void {
        if (self.staging) |staging| {
            const initial: rg.State = if (self.staging_reused) .after(.transfer_dst) else .{};
            const buffer = try builder.import(.{ .buffer = .{
                .size = @as(u64, self.extent.width) * self.extent.height * 4,
                .usage = .{ .transfer_dst = true },
                .memory = .readback,
                .name = "Readback staging",
            } }, .{ .buffer = staging }, initial);
            try builder.addPass("Color readback", CopyBindings{
                .source = color.bind(.transfer_src),
                .destination = buffer.bind(.transfer_dst),
            }, self.extent, recordCopy);
            try builder.addPass("Host read", HostBindings{ .buffer = buffer.bind(.host_read) }, {}, hostRead);
        }
        if (self.present) {
            try builder.addPass("Present", PresentBindings{ .color = color.bind(.present) }, {}, present);
        } else {
            try builder.exportResource(color);
        }
    }
};

const CopyBindings = struct { source: rg.Ref(.transfer_src), destination: rg.Ref(.transfer_dst) };
const HostBindings = struct { buffer: rg.Ref(.host_read) };
const PresentBindings = struct { color: rg.Ref(.present) };

fn recordCopy(ctx: rg.Context(CopyBindings), extent: rhi.Extent2D) anyerror!void {
    try rhi.copyTextureToBuffer(ctx.cmd, ctx.image(.source, 0).texture, .transfer_src, ctx.buffer(.destination, 0), extent);
}

fn hostRead(_: rg.Context(HostBindings), _: void) anyerror!void {}
fn present(_: rg.Context(PresentBindings), _: void) anyerror!void {}

pub const OverlayHook = struct {
    ctx: *const anyopaque,
    add: *const fn (ctx: *const anyopaque, builder: *rg.Builder, extent: rhi.Extent2D, output: rg.Resource) anyerror!void,
};

pub const FrameGraph = struct {
    graph: rg.Graph = .{},
    overlay: ?OverlayHook = null,
    color_resource: rg.Resource = undefined,
    hit_count: u64 = 0,
    miss_count: u64 = 0,
    hit_ns: u64 = 0,
    miss_ns: u64 = 0,
    provision_ns: u64 = 0,

    // Build and provision before beginFrame. Acquired handles can be rebound before execution.
    pub fn build(self: *FrameGraph, scene: ?*const Scene, target: FrameTarget) !void {
        const builder = &self.graph.builder;
        builder.reset();
        const color = try target.importColor(builder);
        self.color_resource = color;
        if (scene) |pass| try pass.add(builder, target.extent, color);
        if (self.overlay) |overlay| try overlay.add(overlay.ctx, builder, target.extent, color);
        try target.addOutput(builder, color);

        const start = time.now();
        const hit = try self.graph.compile();
        const elapsed = time.ticksToNs(time.now() - start);
        if (hit) {
            self.hit_count += 1;
            self.hit_ns += elapsed;
        } else {
            self.miss_count += 1;
            self.miss_ns += elapsed;
        }
        const provision_start = if (hit) 0 else time.now();
        try self.graph.provision();
        if (!hit) self.provision_ns += time.ticksToNs(time.now() - provision_start);
    }

    pub fn bindColor(self: *FrameGraph, image: rg.Image) !void {
        try self.graph.builder.rebind(self.color_resource, .{ .image = image });
    }

    pub fn stats(self: *const FrameGraph) Stats {
        return .{
            .hits = self.hit_count,
            .misses = self.miss_count,
            .hit_rate = mean(self.hit_count, self.hit_count + self.miss_count),
            .hit_mean_ns = mean(self.hit_ns, self.hit_count),
            .miss_mean_ns = mean(self.miss_ns, self.miss_count),
            .provision_mean_ns = mean(self.provision_ns, self.miss_count),
        };
    }

    pub fn retire(self: *FrameGraph) !void {
        try self.graph.retire();
    }
};

pub const Stats = struct {
    hits: u64,
    misses: u64,
    hit_rate: f64,
    hit_mean_ns: f64,
    miss_mean_ns: f64,
    provision_mean_ns: f64,
};

fn mean(total: u64, count: u64) f64 {
    return if (count == 0) 0 else @as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(count));
}

test {
    _ = @import("scene/shadows.zig");
    _ = @import("scene/exposure.zig");
    _ = @import("scene/atmosphere.zig");
    _ = @import("scene/emissive.zig");
}
