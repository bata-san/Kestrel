const rhi = @import("rhi");

const vertex align(4) = @embedFile("vertex").*;
const fragment align(4) = @embedFile("fragment").*;
const clear = [4]f32{ 0, 0, 0, 1 };
pub const color_write: rhi.Scope = .{ .stages = rhi.Stage.color_output, .access = rhi.Access.color_write };
pub const copy_read: rhi.Scope = .{ .stages = rhi.Stage.copy, .access = rhi.Access.transfer_read };
const copy_write: rhi.Scope = .{ .stages = rhi.Stage.copy, .access = rhi.Access.transfer_write };

pub const TrianglePass = extern struct {
    pipeline: rhi.Pipeline,

    pub fn init(format: rhi.Format) !TrianglePass {
        return .{ .pipeline = try rhi.createGraphicsPipeline(.{
            .format = format,
            .vertex = &vertex,
            .fragment = &fragment,
            .name = "Triangle pipeline",
        }) };
    }

    pub fn retire(self: TrianglePass) !void {
        try rhi.destroyPipeline(self.pipeline);
    }

    pub fn record(
        self: TrianglePass,
        cmd: rhi.CommandBuffer,
        extent: rhi.Extent2D,
        texture: rhi.Texture,
        view: rhi.TextureView,
        old_layout: rhi.Layout,
        source: rhi.Scope,
    ) !void {
        try rhi.beginLabel(cmd, "Triangle");
        try rhi.pipelineBarrier(cmd, &.{}, &.{}, &.{.{
            .texture = texture,
            .src = source,
            .dst = color_write,
            .old_layout = old_layout,
            .new_layout = .color_attachment,
        }});
        try rhi.beginRendering(cmd, extent, .{ .view = view, .layout = .color_attachment, .clear = clear });
        try rhi.bindGraphicsPipeline(cmd, self.pipeline);
        try rhi.setViewportAndScissor(cmd, extent);
        try rhi.draw(cmd, 3);
        try rhi.endRendering(cmd);
        try rhi.endLabel(cmd);
    }
};

pub fn recordReadback(cmd: rhi.CommandBuffer, texture: rhi.Texture, staging: rhi.Buffer, extent: rhi.Extent2D, reused: bool) !void {
    try rhi.beginLabel(cmd, "Color readback");
    const reuse = [_]rhi.BufferBarrier{.{ .buffer = staging, .src = copy_write, .dst = copy_write }};
    try rhi.pipelineBarrier(cmd, &.{}, if (reused) &reuse else &.{}, &.{.{
        .texture = texture,
        .src = color_write,
        .dst = copy_read,
        .old_layout = .color_attachment,
        .new_layout = .transfer_src,
    }});
    try rhi.copyTextureToBuffer(cmd, texture, .transfer_src, staging, extent);
    try rhi.pipelineBarrier(cmd, &.{}, &.{.{
        .buffer = staging,
        .src = copy_write,
        .dst = .{ .stages = rhi.Stage.host, .access = rhi.Access.host_read },
    }}, &.{});
    try rhi.endLabel(cmd);
}

pub const SceneKind = enum { triangle, cubes };
const Cubes = @import("cubes.zig").Pass;

pub const Scene = union(SceneKind) {
    triangle: TrianglePass,
    cubes: Cubes,

    pub fn init(kind: SceneKind, format: rhi.Format) !Scene {
        return switch (kind) {
            .triangle => .{ .triangle = try .init(format) },
            .cubes => .{ .cubes = try .init(format) },
        };
    }

    pub fn prepareExtent(self: *Scene, extent: rhi.Extent2D) !void {
        if (self.* == .cubes) try self.cubes.prepareExtent(extent);
    }

    pub fn record(
        self: *Scene,
        cmd: rhi.CommandBuffer,
        extent: rhi.Extent2D,
        texture: rhi.Texture,
        view: rhi.TextureView,
        old_layout: rhi.Layout,
        source: rhi.Scope,
    ) !void {
        switch (self.*) {
            inline else => |*pass| try pass.record(cmd, extent, texture, view, old_layout, source),
        }
    }

    pub fn retire(self: Scene) !void {
        switch (self) {
            inline else => |pass| try pass.retire(),
        }
    }
};
