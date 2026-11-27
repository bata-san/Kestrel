const std = @import("std");
const rhi = @import("rhi");
const rg = @import("rendergraph");

const vertex_shader align(4) = @embedFile("cubes_vertex").*;
const fragment_shader align(4) = @embedFile("cubes_fragment").*;
const grid_size = 100;
const instance_count = grid_size * grid_size;
const material_count = 16;
const mip_count = 4;
const material_names = names: {
    var names: [material_count][:0]const u8 = undefined;
    for (&names, 0..) |*name, i| name.* = std.fmt.comptimePrint("Cube material {d}", .{i});
    break :names names;
};

const Vertex = extern struct { position: [4]f32, surface: [4]f32 };
const Instance = extern struct { center: [3]f32, image: u32 };
const Push = extern struct { vertices: u64, instances: u64, mesh_indices: u64, inverse_aspect: f32, sampler: u32 };

const Material = extern struct {
    image: rhi.Texture,
    view: rhi.TextureView,
    slot: rhi.BindingSlot,
};

pub const Pass = struct {
    pipeline: rhi.Pipeline,
    prepass: ?rhi.Pipeline,
    vertices: rhi.Buffer,
    indices: rhi.Buffer,
    instances: rhi.Buffer,
    materials: [material_count]Material,

    pub fn init(format: rhi.Format, prepass: bool) !Pass {
        const pipeline = try rhi.createGraphicsPipeline(.{
            .format = format,
            .vertex = &vertex_shader,
            .fragment = &fragment_shader,
            .name = "Cubes bindless pipeline",
            .bindless = true,
            .push_bytes = @sizeOf(Push),
            .depth = true,
            .depth_read_only = prepass,
        });
        const depth_pipeline = if (prepass) try rhi.createGraphicsPipeline(.{
            .format = null,
            .vertex = &vertex_shader,
            .fragment = &.{},
            .name = "Cubes depth prepass pipeline",
            .push_bytes = @sizeOf(Push),
            .depth = true,
        }) else null;
        const vertices = try rhi.createBuffer(meshDesc(@sizeOf(@TypeOf(mesh_vertices)), false, "Cube vertices"));
        const indices = try rhi.createBuffer(meshDesc(@sizeOf(IndexData), true, "Cube indices"));
        const instances = try rhi.createBuffer(meshDesc(@sizeOf(Instance) * instance_count, false, "Cube instances"));
        var self: Pass = .{
            .pipeline = pipeline,
            .vertices = vertices,
            .indices = indices,
            .instances = instances,
            .materials = undefined,
            .prepass = depth_pipeline,
        };
        for (&self.materials, material_names) |*material, name| {
            const image = try rhi.createTexture(materialDesc(name));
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

    const Mesh = struct {
        vertices: rg.Ref(.vertex_storage_read),
        indices: rg.Ref(.vertex_index_storage_read),
        instances: rg.Ref(.vertex_storage_read),
    };
    const DepthBindings = struct {
        depth: rg.Ref(.depth_output),
        vertices: rg.Ref(.vertex_storage_read),
        indices: rg.Ref(.vertex_index_storage_read),
        instances: rg.Ref(.vertex_storage_read),
    };
    fn ColorBindings(comptime depth_access: rg.Access) type {
        return struct {
            depth: rg.Ref(depth_access),
            color: rg.Ref(.color_output),
            vertices: rg.Ref(.vertex_storage_read),
            indices: rg.Ref(.vertex_index_storage_read),
            instances: rg.Ref(.vertex_storage_read),
            materials: [material_count]rg.Ref(.fragment_sampled),
        };
    }
    const Draw = extern struct { pipeline: rhi.Pipeline, extent: rhi.Extent2D };

    pub fn add(self: *const Pass, builder: *rg.Builder, extent: rhi.Extent2D, color: rg.Resource, depth: rg.Resource) !void {
        const mesh: Mesh = .{
            .vertices = (try builder.import(.{ .buffer = meshDesc(@sizeOf(@TypeOf(mesh_vertices)), false, "Cube vertices") }, .{ .buffer = self.vertices }, .{})).bind(.vertex_storage_read),
            .indices = (try builder.import(.{ .buffer = meshDesc(@sizeOf(IndexData), true, "Cube indices") }, .{ .buffer = self.indices }, .{})).bind(.vertex_index_storage_read),
            .instances = (try builder.import(.{ .buffer = meshDesc(@sizeOf(Instance) * instance_count, false, "Cube instances") }, .{ .buffer = self.instances }, .{})).bind(.vertex_storage_read),
        };
        var materials: [material_count]rg.Ref(.fragment_sampled) = undefined;
        for (self.materials, material_names, &materials) |material, name, *binding| {
            const resource = try builder.import(.{ .image = materialDesc(name) }, .{ .image = .{
                .texture = material.image,
                .view = material.view,
                .sampled = try rhi.bindingIndex(material.slot),
            } }, .after(.fragment_sampled));
            binding.* = resource.bind(.fragment_sampled);
        }
        if (self.prepass) |pipeline| {
            try builder.addPass("Depth prepass", DepthBindings{
                .depth = depth.bind(.depth_output),
                .vertices = mesh.vertices,
                .indices = mesh.indices,
                .instances = mesh.instances,
            }, Draw{ .pipeline = pipeline, .extent = extent }, recordDepth);
            try addColor(builder, extent, self.pipeline, color, depth, mesh, materials, .depth_read);
        } else {
            try addColor(builder, extent, self.pipeline, color, depth, mesh, materials, .depth_output);
        }
    }

    fn addColor(builder: *rg.Builder, extent: rhi.Extent2D, pipeline: rhi.Pipeline, color: rg.Resource, depth: rg.Resource, mesh: Mesh, materials: [material_count]rg.Ref(.fragment_sampled), comptime access: rg.Access) !void {
        const Record = struct {
            fn call(ctx: rg.Context(ColorBindings(access)), data: Draw) anyerror!void {
                try rhi.beginRenderingWithDepth(ctx.cmd, data.extent, .{
                    .view = ctx.image(.color, 0).view,
                    .layout = .color_attachment,
                    .clear = .{ 0.009, 0.014, 0.023, 1 },
                }, .{ .view = ctx.image(.depth, 0).view, .load = access == .depth_read });
                try draw(ctx, data);
                try rhi.endRendering(ctx.cmd);
            }
        };
        try builder.addPass("Bindless cubes", ColorBindings(access){
            .depth = depth.bind(access),
            .color = color.bind(.color_output),
            .vertices = mesh.vertices,
            .indices = mesh.indices,
            .instances = mesh.instances,
            .materials = materials,
        }, Draw{ .pipeline = pipeline, .extent = extent }, Record.call);
    }

    fn recordDepth(ctx: rg.Context(DepthBindings), data: Draw) anyerror!void {
        try rhi.beginRenderingWithDepth(ctx.cmd, data.extent, null, .{ .view = ctx.image(.depth, 0).view, .store = true });
        try draw(ctx, data);
        try rhi.endRendering(ctx.cmd);
    }

    fn draw(ctx: anytype, data: Draw) !void {
        const indices = ctx.buffer(.indices, 0);
        const push: Push = .{
            .vertices = try rhi.bufferDeviceAddress(ctx.buffer(.vertices, 0)),
            .instances = try rhi.bufferDeviceAddress(ctx.buffer(.instances, 0)),
            .mesh_indices = (try rhi.bufferDeviceAddress(indices)) + @offsetOf(IndexData, "mesh"),
            .inverse_aspect = @as(f32, @floatFromInt(data.extent.height)) / @as(f32, @floatFromInt(data.extent.width)),
            .sampler = @intFromEnum(rhi.PredefinedSampler.nearest_repeat),
        };
        try rhi.bindGraphicsPipeline(ctx.cmd, data.pipeline);
        try rhi.setViewportAndScissor(ctx.cmd, data.extent);
        try rhi.pushConstants(ctx.cmd, data.pipeline, std.mem.asBytes(&push));
        try rhi.drawIndexed(ctx.cmd, indices, index_data.draw.len, instance_count);
    }

    pub fn retire(self: Pass) !void {
        if (self.prepass) |pipeline| try rhi.destroyPipeline(pipeline);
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

fn meshDesc(size: u64, index: bool, name: [*:0]const u8) rhi.BufferDesc {
    return .{
        .size = size,
        .usage = .{ .transfer_dst = true, .index = index, .storage = true },
        .memory = .upload,
        .device_address = true,
        .name = name,
    };
}

fn materialDesc(name: [*:0]const u8) rhi.TextureDesc {
    return .{ .width = 8, .height = 8, .mip_count = mip_count, .format = .rgba8_unorm, .usage = .{ .transfer_dst = true, .sampled = true }, .name = name };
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
