const std = @import("std");
const core = @import("core");
const asset = @import("asset").gltf;
const rhi = @import("rhi");
const render = @import("renderer").render_scene;
const math = core.math;
const Vec3 = math.Vec3;
const Mat4 = math.Mat4;
const Arena = core.memory.Arena;

/// This adapter is also used by the procedural fixture. The renderer consumes
/// the same flat snapshot regardless of how the geometry was authored.
pub fn extract(arena: *Arena, source: asset.Scene) !render.Data {
    const images = try arena.allocSlice(render.Image, source.images.len);
    const mips = try arena.allocSlice(render.Mip, source.mips.len);
    for (mips, source.mips) |*out, mip| out.* = .{
        .width = mip.width,
        .height = mip.height,
        .offset = mip.offset,
        .size = mip.size,
    };
    for (images, source.images) |*out, image| out.* = .{
        .width = image.width,
        .height = image.height,
        .format = imageFormat(image.format, image.color_space),
        .mips = mips[image.first_mip..][0..image.mip_count],
    };
    const surfaces = try arena.allocSlice(render.Surface, source.materials.len);
    for (surfaces, source.materials) |*out, material| out.* = .{
        .base = .{ material.base_color_factor.x, material.base_color_factor.y, material.base_color_factor.z, material.base_color_factor.w },
        .emission = render.xyz(material.emissive_factor.scale(material.emissive_strength)),
        .roughness = material.roughness_factor,
        .metallic = material.metallic_factor,
        .normal_scale = material.normal_scale,
        .occlusion_strength = material.occlusion_strength,
        .cutoff = material.alpha_cutoff,
        .alpha = @backingInt(material.alpha_mode),
        .two_sided = material.double_sided,
        .transmission = if (material.hasOpticalTransmission()) material.transmission else 0,
        .ior = material.ior,
        .thickness = material.thickness,
        .dielectric_f0 = dielectricNormalReflectance(material.ior),
        .attenuation = .{ material.attenuation_color.x, material.attenuation_color.y, material.attenuation_color.z, material.attenuation_inv_distance },
        .thin_transmission_tint = material.thin_transmission_tint,
        .base_map = map(source, material.base_color),
        .mr_map = map(source, material.metallic_roughness),
        .normal_map = map(source, material.normal),
        .ao_map = map(source, material.occlusion),
        .emission_map = map(source, material.emissive),
        .transmission_map = map(source, material.transmission_map),
        .thickness_map = map(source, material.thickness_map),
    };

    const placements = try arena.allocSlice(render.Placement, source.instances.len);
    var draw_count: usize = 0;
    var transparent_count: usize = 0;
    for (source.instances) |instance| {
        const mesh = source.meshes[instance.mesh];
        draw_count += mesh.primitive_count;
        for (source.primitives[mesh.first_primitive..][0..mesh.primitive_count]) |primitive| {
            transparent_count += @intFromBool(source.materials[primitive.material].needsTransparentPass());
        }
    }
    const draws = try arena.allocSlice(render.Draw, draw_count);
    const transparent = try arena.allocSlice(render.Transparent, transparent_count);
    var next_draw: usize = 0;
    var next_transparent: usize = 0;
    for (placements, source.instances, 0..) |*out, instance, index| {
        out.* = .{ .world = .from(instance.world.m), .normal = .from(instance.normal.m), .flags = instance.flags };
        const mesh = source.meshes[instance.mesh];
        const primitives = source.primitives[mesh.first_primitive..][0..mesh.primitive_count];
        if (primitives.len == 0) continue;
        var bounds = primitives[0].bounds;
        for (primitives[1..]) |primitive| {
            bounds.min = bounds.min.min(primitive.bounds.min);
            bounds.max = bounds.max.max(primitive.bounds.max);
        }
        const center = instance.world.transformPoint(bounds.center());
        for (primitives) |primitive| {
            const material = surfaces[primitive.material];
            const alpha: render.Alpha = if (material.transmission > 0) .blend else @fromBackingInt(@intCast(material.alpha));
            draws[next_draw] = .{
                .first = primitive.index_offset,
                .count = primitive.index_count,
                .base = primitive.vertex_offset,
                .placement = @intCast(index),
                .material = primitive.material,
                .alpha = alpha,
                .mirrored = instance.flags & asset.InstanceFlags.mirrored != 0,
                .two_sided = material.two_sided != 0,
            };
            if (alpha == .blend) {
                transparent[next_transparent] = .{
                    .draw = @intCast(next_draw),
                    .placement = @intCast(index),
                    .center = center,
                };
                next_transparent += 1;
            }
            next_draw += 1;
        }
    }

    const lights = try arena.allocSlice(render.Punctual, source.lights.len);
    for (source.lights, lights) |light, *out| out.* = .{
        .position = render.xyz(light.position),
        .kind = @backingInt(light.kind),
        .direction = render.xyz(light.direction),
        .range = light.range,
        .color = render.xyz(light.color),
        .intensity = light.intensity,
        .inner_cos = @cos(light.inner_cone_angle),
        .outer_cos = @cos(light.outer_cone_angle),
    };
    const cameras = try arena.allocSlice(render.Camera, source.cameras.len);
    for (source.cameras, cameras) |camera, *out| out.* = .{
        .eye = camera.world.getTranslation(),
        .direction = camera.world.transformDir(Vec3.forward).normalize(),
        .up = camera.world.transformDir(.unit_y).normalize(),
        .fov = camera.yfov,
        .aspect = camera.aspect_ratio,
        .near = camera.znear,
        .far = camera.zfar,
        .xmag = if (camera.kind == .orthographic) camera.xmag else 0,
        .ymag = camera.ymag,
    };

    return .{
        .positions = source.positions,
        .normals = source.normals,
        .tangents = source.tangents,
        .uv0 = source.texcoords0,
        .uv1 = source.texcoords1,
        .colors = source.colors,
        .indices = source.indices,
        .surfaces = surfaces,
        .placements = placements,
        .draws = draws,
        .transparent = transparent,
        .lights = lights,
        .cameras = cameras,
        .bounds = source.bounds,
        .lines = try debugLines(arena, source.bounds, lights),
        .images = images,
        .pixels = source.pixels,
    };
}

fn dielectricNormalReflectance(ior: f32) f32 {
    if (ior == 1.5) return 0.04;
    const ratio = (ior - 1) / (ior + 1);
    return ratio * ratio;
}

/// Concatenate scene streams; index entries are relative to each draw's vertex base.
pub fn merge(arena: *Arena, parts: []const render.Data) !render.Data {
    if (parts.len == 1) return parts[0];
    var result: render.Data = undefined;
    result.bounds = parts[0].bounds;
    const info = @typeInfo(render.Data).@"struct";
    inline for (info.field_names, info.field_types) |field_name, field_type| {
        if (field_type == math.Aabb) continue;
        var count: usize = 0;
        for (parts) |part| count = try std.math.add(usize, count, @field(part, field_name).len);
        @field(result, field_name) = try arena.allocSlice(std.meta.Elem(field_type), count);
    }
    var starts: [info.field_names.len]usize = @splat(0);
    var vertices: u32 = 0;
    var indices: u32 = 0;
    var placements: u32 = 0;
    var surfaces: u32 = 0;
    var images: u32 = 0;
    var draws: u32 = 0;
    var pixels: u64 = 0;
    for (parts) |part| {
        result.bounds.min = result.bounds.min.min(part.bounds.min);
        result.bounds.max = result.bounds.max.max(part.bounds.max);
        inline for (info.field_names, info.field_types, &starts) |field_name, field_type, *start| {
            if (field_type == math.Aabb) continue;
            const source = @field(part, field_name);
            const dest = @constCast(@field(result, field_name)[start.*..][0..source.len]);
            @memcpy(dest, source);
            if (field_type == []const render.Surface) {
                for (dest) |*surface| {
                    inline for (.{ &surface.base_map, &surface.mr_map, &surface.normal_map, &surface.ao_map, &surface.emission_map, &surface.transmission_map, &surface.thickness_map }) |ref| {
                        if (ref.image != asset.none) ref.image += images;
                    }
                }
            } else if (field_type == []const render.Draw) {
                for (dest) |*draw| {
                    draw.first += indices;
                    draw.base += vertices;
                    draw.placement += placements;
                    draw.material += surfaces;
                }
            } else if (field_type == []const render.Transparent) {
                for (dest) |*item| {
                    item.draw += draws;
                    item.placement += placements;
                }
            } else if (field_type == []const render.Image) {
                for (dest) |*img| {
                    const mips = try arena.allocator().dupe(render.Mip, img.mips);
                    for (mips) |*mip| mip.offset += pixels;
                    img.mips = mips;
                }
            }
            start.* += source.len;
        }
        vertices = try std.math.add(u32, vertices, @intCast(part.positions.len));
        indices = try std.math.add(u32, indices, @intCast(part.indices.len));
        placements = try std.math.add(u32, placements, @intCast(part.placements.len));
        surfaces = try std.math.add(u32, surfaces, @intCast(part.surfaces.len));
        images = try std.math.add(u32, images, @intCast(part.images.len));
        draws = try std.math.add(u32, draws, @intCast(part.draws.len));
        pixels += part.pixels.len;
    }
    result.lines = try debugLines(arena, result.bounds, result.lights);
    return result;
}

fn imageFormat(format: asset.ImageFormat, space: asset.ColorSpace) rhi.Format {
    return switch (format) {
        .rgba8 => if (space == .srgb) .rgba8_srgb else .rgba8_unorm,
        .bc7 => if (space == .srgb) .bc7_srgb else .bc7_unorm,
        .bc5 => .bc5_unorm,
    };
}

fn wrap(value: asset.types.Wrap) u32 {
    return switch (value) {
        .clamp_to_edge => 0,
        .mirrored_repeat => 1,
        .repeat => 2,
    };
}

fn map(scene: asset.Scene, ref: asset.TextureRef) render.SurfaceMap {
    if (ref.texture == asset.none) return .{};
    const texture = scene.textures[ref.texture];
    const sampler = texture.sampler;
    return .{
        .image = texture.image,
        .sampler_index = rhi.textureSampler(
            @backingInt(sampler.mag_filter),
            @backingInt(sampler.min_filter),
            if (sampler.use_mips == 0) 0 else if (sampler.mipmap_mode == .nearest) 1 else 2,
            wrap(sampler.wrap_u),
            wrap(sampler.wrap_v),
        ),
        .uv_set = ref.texcoord,
        .uv_linear = ref.uv_transform[0..4].*,
        .uv_offset = ref.uv_transform[4..6].*,
        .reconstruct_z = @intFromBool(scene.images[texture.image].format == .bc5),
    };
}

fn line(vertices: []render.DebugVertex, i: *usize, a: Vec3, b: Vec3, color: [3]f32) void {
    vertices[i.*] = .{ .position = render.xyz(a), .color = color };
    vertices[i.* + 1] = .{ .position = render.xyz(b), .color = color };
    i.* += 2;
}

fn debugLines(arena: *Arena, bounds: math.Aabb, lights: []const render.Punctual) ![]render.DebugVertex {
    const vertices = try arena.allocSlice(render.DebugVertex, (12 + 3 + lights.len * 4) * 2);
    var corner: [8]Vec3 = undefined;
    for (&corner, 0..) |*point, i| point.* = .{
        .x = if (i & 1 == 0) bounds.min.x else bounds.max.x,
        .y = if (i & 2 == 0) bounds.min.y else bounds.max.y,
        .z = if (i & 4 == 0) bounds.min.z else bounds.max.z,
    };
    var index: usize = 0;
    for (corner, 0..) |point, i| {
        for ([_]usize{ 1, 2, 4 }) |bit| {
            if (i & bit == 0) line(vertices, &index, point, corner[i | bit], .{ 1, 0.7, 0.1 });
        }
    }
    const unit = @max(bounds.max.sub(bounds.min).length() * 0.06, 0.01);
    const axes = [_]Vec3{ .unit_x, .unit_y, .unit_z };
    for (axes) |axis| line(vertices, &index, Vec3.zero, axis.scale(unit), render.xyz(axis));
    for (lights) |light| {
        const direction = Vec3.init(light.direction[0], light.direction[1], light.direction[2]);
        const position = if (light.kind == 0) bounds.center().sub(direction.scale(unit * 6)) else Vec3.init(light.position[0], light.position[1], light.position[2]);
        for (axes) |axis| {
            const arm = axis.scale(unit * 0.15);
            line(vertices, &index, position.sub(arm), position.add(arm), light.color);
        }
        if (light.kind != 1) line(vertices, &index, position, position.add(direction.scale(unit)), light.color);
    }
    return vertices[0..index];
}

pub fn spheres(arena: *Arena) !asset.Scene {
    const rows = 24;
    const slices = 32;
    const grid = 7;
    const spacing = 2.3;
    const count = grid * grid;
    const vertices = (rows + 1) * (slices + 1);
    const sphere_indices = (rows - 1) * slices * 6;
    const positions = try arena.allocSlice(math.Vec3, vertices + 4);
    const normals = try arena.allocSlice(math.Vec3, positions.len);
    const tangents = try arena.allocSlice(math.Vec4, positions.len);
    const uv = try arena.allocSlice(math.Vec2, positions.len);
    const colors = try arena.allocSlice(math.Vec4, positions.len);
    const indices = try arena.allocSlice(u32, sphere_indices + 6);
    const placements = try arena.allocSlice(asset.Instance, count + 1);
    const meshes = try arena.allocSlice(asset.Mesh, placements.len);
    const materials = try arena.allocSlice(asset.Material, placements.len);
    const primitives = try arena.allocSlice(asset.Primitive, placements.len);
    const lights: []asset.Light = &.{};

    for (0..rows + 1) |y| {
        const v = @as(f32, @floatFromInt(y)) / rows;
        const theta = v * std.math.pi;
        for (0..slices + 1) |x| {
            const u = @as(f32, @floatFromInt(x)) / slices;
            const phi = 2 * std.math.pi * u;
            const i = y * (slices + 1) + x;
            const radial = if (y == 0 or y == rows) 0 else @sin(theta);
            const n = Vec3.init(radial * @cos(phi), @cos(theta), radial * @sin(phi));
            positions[i] = n;
            normals[i] = n;
            tangents[i] = .{ .x = -@sin(phi), .y = 0, .z = @cos(phi), .w = 1 };
            uv[i] = .{ .x = u, .y = v };
        }
    }
    var next: usize = 0;
    for (0..rows) |y| {
        for (0..slices) |x| {
            const a: u32 = @intCast(y * (slices + 1) + x);
            const b = a + slices + 1;
            if (y != 0) {
                indices[next..][0..3].* = .{ a, a + 1, b };
                next += 3;
            }
            if (y + 1 != rows) {
                indices[next..][0..3].* = .{ a + 1, b + 1, b };
                next += 3;
            }
        }
    }
    const edge = 9;
    const bounds: math.Aabb = .{ .min = .{ .x = -edge, .y = 0, .z = -edge }, .max = .{ .x = edge, .y = 2, .z = edge } };
    positions[vertices..][0..4].* = .{
        .{ .x = -edge, .y = 0, .z = -edge }, .{ .x = -edge, .y = 0, .z = edge },
        .{ .x = edge, .y = 0, .z = edge },   .{ .x = edge, .y = 0, .z = -edge },
    };
    @memset(normals[vertices..], .unit_y);
    @memset(tangents[vertices..], .{ .x = 1, .y = 0, .z = 0, .w = 1 });
    uv[vertices..][0..4].* = .{ .zero, .{ .x = 0, .y = 1 }, .one, .{ .x = 1, .y = 0 } };
    @memset(colors, .{ .x = 1, .y = 1, .z = 1, .w = 1 });
    indices[sphere_indices..][0..6].* = .{ 0, 1, 2, 0, 2, 3 };

    for (0..count + 1) |i| {
        const floor = i == count;
        const x = @as(f32, @floatFromInt(i % grid));
        const y = @as(f32, @floatFromInt(i / grid));
        placements[i] = .{
            .world = if (floor) Mat4.identity else Mat4.translation(.{ .x = (x - 3) * spacing, .y = 1, .z = (3 - y) * spacing }),
            .normal = Mat4.identity,
            .mesh = @intCast(i),
            .node = @intCast(i),
            .flags = 0,
        };
        meshes[i] = .{ .first_primitive = @intCast(i), .primitive_count = 1 };
        primitives[i] = .{
            .bounds = if (floor) bounds else .{ .min = Vec3.splatValue(-1), .max = Vec3.splatValue(1) },
            .vertex_offset = if (floor) vertices else 0,
            .vertex_count = if (floor) 4 else vertices,
            .index_offset = if (floor) sphere_indices else 0,
            .index_count = if (floor) 6 else sphere_indices,
            .material = @intCast(i),
            .attributes = 0,
        };
        materials[i] = if (floor) .{ .metallic_factor = 0, .roughness_factor = 0.9 } else .{
            .base_color_factor = .{ .x = 0.84, .y = 0.38, .z = 0.12, .w = 1 },
            .metallic_factor = y / 6,
            .roughness_factor = x / 6,
        };
    }
    return .{
        .positions = positions,
        .normals = normals,
        .tangents = tangents,
        .texcoords0 = uv,
        .texcoords1 = uv,
        .colors = colors,
        .indices = indices,
        .instances = placements,
        .meshes = meshes,
        .primitives = primitives,
        .materials = materials,
        .textures = &.{},
        .images = &.{},
        .pixels = &.{},
        .mips = &.{},
        .cameras = &.{},
        .lights = lights,
        .bounds = bounds,
        .stats = .{},
    };
}

test "glTF compressed formats and sampler combinations" {
    try std.testing.expectEqual(.bc7_srgb, imageFormat(.bc7, .srgb));
    try std.testing.expectEqual(.bc7_unorm, imageFormat(.bc7, .linear));
    try std.testing.expectEqual(.bc5_unorm, imageFormat(.bc5, .linear));
    try std.testing.expect(rhi.textureSampler(0, 1, 0, 0, 1) != rhi.textureSampler(0, 1, 1, 0, 1));
    try std.testing.expect(rhi.textureSampler(0, 1, 1, 0, 1) != rhi.textureSampler(0, 1, 1, 1, 0));
}
