const std = @import("std");
const rhi = @import("rhi");

const vertex_shader align(4) = @embedFile("cubes_vertex").*;
const fragment_shader align(4) = @embedFile("cubes_fragment").*;
const grid_size = 100;
const instance_count = grid_size * grid_size;
const material_count = 16;
const mip_count = 4;
const depth_access: rhi.Scope = .{ .stages = rhi.Stage.depth_tests, .access = rhi.Access.depth_read_write };

const Vertex = extern struct { position: [4]f32, surface: [4]f32 };
const Instance = extern struct { center: [3]f32, image: u32 };
const Push = extern struct { vertices: u64, instances: u64, mesh_indices: u64, inverse_aspect: f32, sampler: u32 };

const Material = extern struct {
    image: rhi.Texture,
    view: rhi.TextureView,
    slot: rhi.BindingSlot,
};

const Depth = extern struct {
    image: rhi.Texture,
    view: rhi.TextureView,
    extent: rhi.Extent2D,
    used: bool = false,

    fn init(extent: rhi.Extent2D) !Depth {
        const image = try rhi.createTexture(.{
            .width = extent.width,
            .height = extent.height,
            .usage = .{ .depth_stencil_attachment = true },
            .format = .d32_float,
            .name = "Cubes reversed-Z depth",
        });
        errdefer rhi.destroyTexture(image) catch {};
        return .{
            .image = image,
            .view = try rhi.createTextureView(.{
                .texture = image,
                .range = .{ .aspect = .{ .depth = true } },
                .name = "Cubes depth view",
            }),
            .extent = extent,
        };
    }

    fn retire(self: Depth) !void {
        try rhi.destroyTextureView(self.view);
        try rhi.destroyTexture(self.image);
    }
};

pub const Pass = struct {
    pipeline: rhi.Pipeline,
    vertices: rhi.Buffer,
    indices: rhi.Buffer,
    instances: rhi.Buffer,
    materials: [material_count]Material,
    depth: ?Depth = null,
    push: Push,

    pub fn init(format: rhi.Format) !Pass {
        const pipeline = try rhi.createGraphicsPipeline(.{
            .format = format,
            .vertex = &vertex_shader,
            .fragment = &fragment_shader,
            .name = "Cubes bindless pipeline",
            .bindless = true,
            .push_bytes = @sizeOf(Push),
            .depth = true,
        });
        const vertices = try createMeshBuffer(@sizeOf(@TypeOf(mesh_vertices)), false, true, "Cube vertices");
        const indices = try createMeshBuffer(@sizeOf(IndexData), true, true, "Cube indexed draw and mesh indices");
        const instances = try createMeshBuffer(@sizeOf(Instance) * instance_count, false, true, "Cube instances");
        var self: Pass = .{
            .pipeline = pipeline,
            .vertices = vertices,
            .indices = indices,
            .instances = instances,
            .materials = undefined,
            .push = .{
                .vertices = try rhi.bufferDeviceAddress(vertices),
                .instances = try rhi.bufferDeviceAddress(instances),
                .mesh_indices = (try rhi.bufferDeviceAddress(indices)) + @offsetOf(IndexData, "mesh"),
                .inverse_aspect = 1,
                .sampler = @intFromEnum(rhi.PredefinedSampler.nearest_repeat),
            },
        };
        for (&self.materials, 0..) |*material, i| {
            var name_bytes: [48]u8 = undefined;
            const name = try std.fmt.bufPrintZ(&name_bytes, "Cube material {d}", .{i});
            const image = try rhi.createTexture(.{
                .width = 8,
                .height = 8,
                .mip_count = mip_count,
                .format = .rgba8_unorm,
                .usage = .{ .transfer_dst = true, .sampled = true },
                .name = name,
            });
            const view = try rhi.createTextureView(.{
                .texture = image,
                .range = .{ .mip_count = mip_count },
                .name = name,
            });
            material.* = .{
                .image = image,
                .view = view,
                .slot = try rhi.registerTexture(view, .sampled_image),
            };
        }
        try self.upload();
        return self;
    }

    fn upload(self: *const Pass) !void {
        var material_indices: [material_count]u32 = undefined;
        for (self.materials, &material_indices) |material, *index| index.* = try rhi.bindingIndex(material.slot);
        var instance_data: [instance_count]Instance = undefined;
        for (&instance_data, 0..) |*instance, i| {
            const x = i % grid_size;
            const y = i / grid_size;
            const phase = (x * 13 + y * 7) % 5;
            instance.* = .{
                .center = .{
                    @as(f32, @floatFromInt(x)) - 49.5,
                    @as(f32, @floatFromInt(y)) - 49.5,
                    112.0 + @as(f32, @floatFromInt(phase)) * 0.125,
                },
                .image = material_indices[(x / 4 + y / 4 * 5 + x % 2 + y % 2 * 3) % material_count],
            };
        }
        try rhi.prepareUpload();
        try rhi.beginFrame();
        defer rhi.endFrame();
        var batch = try rhi.UploadBatch.start();
        errdefer batch.cancel();
        try batch.buffer(self.vertices, std.mem.asBytes(&mesh_vertices));
        try batch.buffer(self.indices, std.mem.asBytes(&index_data));
        try batch.buffer(self.instances, std.mem.asBytes(&instance_data));
        for (self.materials, 0..) |material, i| {
            const pixels = makeTexture(i);
            try batch.texture(material.image, std.mem.asBytes(&pixels), .shader_read);
        }
        _ = try batch.finish();
    }

    pub fn prepareExtent(self: *Pass, extent: rhi.Extent2D) !void {
        if (self.depth) |depth| {
            if (depth.extent.width == extent.width and depth.extent.height == extent.height) return;
        }
        const replacement = try Depth.init(extent);
        errdefer replacement.retire() catch {};
        if (self.depth) |depth| try depth.retire();
        self.depth = replacement;
        self.push.inverse_aspect = @as(f32, @floatFromInt(extent.height)) / @as(f32, @floatFromInt(extent.width));
    }

    pub fn record(
        self: *Pass,
        cmd: rhi.CommandBuffer,
        extent: rhi.Extent2D,
        texture: rhi.Texture,
        view: rhi.TextureView,
        old_layout: rhi.Layout,
        source: rhi.Scope,
    ) !void {
        const depth = if (self.depth) |*target| target else return error.MissingCubesDepth;
        try rhi.beginLabel(cmd, "Bindless cubes");
        try rhi.pipelineBarrier(cmd, &.{}, &.{}, &.{
            .{
                .texture = texture,
                .src = source,
                .dst = @import("root.zig").color_write,
                .old_layout = old_layout,
                .new_layout = .color_attachment,
            },
            .{
                .texture = depth.image,
                .src = if (depth.used) depth_access else .{},
                .dst = depth_access,
                .old_layout = if (depth.used) .depth_attachment else .undefined,
                .new_layout = .depth_attachment,
                .range = .{ .aspect = .{ .depth = true } },
            },
        });
        try rhi.beginRenderingWithDepth(cmd, extent, .{
            .view = view,
            .layout = .color_attachment,
            .clear = .{ 0.009, 0.014, 0.023, 1 },
        }, depth.view);
        try rhi.bindGraphicsPipeline(cmd, self.pipeline);
        try rhi.setViewportAndScissor(cmd, extent);
        try rhi.pushConstants(cmd, self.pipeline, std.mem.asBytes(&self.push));
        try rhi.drawIndexed(cmd, self.indices, index_data.draw.len, instance_count);
        try rhi.endRendering(cmd);
        try rhi.endLabel(cmd);
        depth.used = true;
    }

    pub fn retire(self: Pass) !void {
        if (self.depth) |depth| try depth.retire();
        for (self.materials) |material| {
            try rhi.retireBinding(material.slot);
            try rhi.destroyTextureView(material.view);
            try rhi.destroyTexture(material.image);
        }
        try rhi.destroyBuffer(self.instances);
        try rhi.destroyBuffer(self.indices);
        try rhi.destroyBuffer(self.vertices);
        try rhi.destroyPipeline(self.pipeline);
    }
};

fn createMeshBuffer(size: u64, index: bool, addressable: bool, name: [*:0]const u8) !rhi.Buffer {
    return rhi.createBuffer(.{
        .size = size,
        .usage = .{ .transfer_dst = true, .index = index, .storage = true },
        .memory = .upload,
        .device_address = addressable,
        .name = name,
    });
}

const mesh_vertices = makeVertices();
// Indexed drawing supplies a corner ordinal. The shader resolves that ordinal through BDA.
const IndexData = extern struct { draw: [36]u16, mesh: [36]u32 };
const index_data = makeIndices();

fn makeVertices() [24]Vertex {
    const faces = [6][4][3]f32{
        .{ .{ -1, -1, -1 }, .{ 1, -1, -1 }, .{ 1, 1, -1 }, .{ -1, 1, -1 } },
        .{ .{ 1, -1, 1 }, .{ -1, -1, 1 }, .{ -1, 1, 1 }, .{ 1, 1, 1 } },
        .{ .{ -1, -1, 1 }, .{ -1, -1, -1 }, .{ -1, 1, -1 }, .{ -1, 1, 1 } },
        .{ .{ 1, -1, -1 }, .{ 1, -1, 1 }, .{ 1, 1, 1 }, .{ 1, 1, -1 } },
        .{ .{ -1, -1, 1 }, .{ 1, -1, 1 }, .{ 1, -1, -1 }, .{ -1, -1, -1 } },
        .{ .{ -1, 1, -1 }, .{ 1, 1, -1 }, .{ 1, 1, 1 }, .{ -1, 1, 1 } },
    };
    const brightness = [6]f32{ 1.0, 0.70, 0.60, 0.49, 0.86, 0.55 };
    const uv = [4][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } };
    var result: [24]Vertex = undefined;
    for (faces, brightness, 0..) |face, light, i| {
        for (face, uv, 0..) |p, st, j| {
            // Rotate the mesh around Y, then X, so its faces are visible from the fixed camera.
            const x = p[0] * 0.92 - p[2] * 0.39;
            const z = p[0] * 0.39 + p[2] * 0.92;
            result[i * 4 + j] = .{
                .position = .{ x * 0.30, (p[1] * 0.95 - z * 0.31) * 0.30, (p[1] * 0.31 + z * 0.95) * 0.30, 1 },
                .surface = .{ st[0], st[1], light, 0 },
            };
        }
    }
    return result;
}

fn makeIndices() IndexData {
    var result: IndexData = undefined;
    for (&result.draw, 0..) |*ordinal, i| ordinal.* = @intCast(i);
    for (0..6) |i| {
        const start: u32 = @intCast(i * 4);
        result.mesh[i * 6 ..][0..6].* = .{ start, start + 1, start + 2, start, start + 2, start + 3 };
    }
    return result;
}

fn makeTexture(material: usize) [85][4]u8 {
    const palette = [material_count][3]u8{
        .{ 234, 75, 60 },   .{ 236, 147, 56 },  .{ 248, 202, 67 },  .{ 173, 207, 92 },
        .{ 81, 199, 126 },  .{ 58, 175, 163 },  .{ 46, 167, 201 },  .{ 68, 131, 223 },
        .{ 105, 109, 233 }, .{ 157, 107, 221 }, .{ 212, 108, 213 }, .{ 237, 109, 157 },
        .{ 243, 152, 130 }, .{ 245, 188, 128 }, .{ 156, 217, 203 }, .{ 161, 184, 224 },
    };
    var result: [85][4]u8 = undefined;
    var cursor: usize = 0;
    for (0..mip_count) |mip| {
        const dim = @as(usize, 8) >> @intCast(mip);
        for (0..dim) |y| {
            for (0..dim) |x| {
                const scale: u16 = if (dim == 1) 215 else if ((x * 2 / dim + y * 2 / dim + material) % 2 == 0) 255 else 175;
                for (palette[material], 0..) |channel, c| result[cursor][c] = @intCast(@as(u16, channel) * scale / 255);
                result[cursor][3] = 255;
                cursor += 1;
            }
        }
    }
    return result;
}
