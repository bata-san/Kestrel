const std = @import("std");
const core = @import("core");
const rhi = @import("rhi");
const gpu = @import("../gpu_types.zig");
const data = @import("data.zig");

pub const max_emissive_lights = 128;
pub const emissive_grid_x = 16;
pub const emissive_grid_y = 4;
pub const emissive_grid_z = 16;
pub const emissive_grid_cells = emissive_grid_x * emissive_grid_y * emissive_grid_z;

pub const EmissiveGrid = struct {
    cells: [][4]u32,
    min: [3]f32,
    inv_size: [3]f32,
};

/// Precompute a 16x4x16 world-space 128-bit bitmask grid storing EVERY emissive light overlapping each cell.
/// Zero truncation eliminates cell-boundary seams completely while using the exact same 16 KB L1-cached footprint.
pub fn buildEmissiveGrid(
    scratch: *core.memory.Arena,
    bounds: core.math.Aabb,
    lights: []const gpu.EmissiveLight,
) !EmissiveGrid {
    const cells = try scratch.allocSlice([4]u32, emissive_grid_cells);
    @memset(cells, .{ 0, 0, 0, 0 });
    if (lights.len == 0) {
        return .{ .cells = cells, .min = .{ 0, 0, 0 }, .inv_size = .{ 0, 0, 0 } };
    }

    const pad: f32 = 2.0;
    const min = [3]f32{ bounds.min.x - pad, bounds.min.y - pad, bounds.min.z - pad };
    const max = [3]f32{ bounds.max.x + pad, bounds.max.y + pad, bounds.max.z + pad };
    const span = [3]f32{
        @max(max[0] - min[0], 1.0),
        @max(max[1] - min[1], 1.0),
        @max(max[2] - min[2], 1.0),
    };
    const cell_size = [3]f32{
        span[0] / @as(f32, emissive_grid_x),
        span[1] / @as(f32, emissive_grid_y),
        span[2] / @as(f32, emissive_grid_z),
    };
    const inv_size = [3]f32{ 1.0 / cell_size[0], 1.0 / cell_size[1], 1.0 / cell_size[2] };

    for (0..emissive_grid_y) |gy| {
        for (0..emissive_grid_z) |gz| {
            for (0..emissive_grid_x) |gx| {
                const cmin = [3]f32{
                    min[0] + @as(f32, @floatFromInt(gx)) * cell_size[0],
                    min[1] + @as(f32, @floatFromInt(gy)) * cell_size[1],
                    min[2] + @as(f32, @floatFromInt(gz)) * cell_size[2],
                };
                const cmax = [3]f32{ cmin[0] + cell_size[0], cmin[1] + cell_size[1], cmin[2] + cell_size[2] };
                var mask = [4]u32{ 0, 0, 0, 0 };

                for (lights, 0..) |light, li| {
                    if (li >= max_emissive_lights) break;
                    // Exact sphere-AABB overlap test: every light reaching any point in this cell sets its bit.
                    const cx = std.math.clamp(light.position[0], cmin[0], cmax[0]) - light.position[0];
                    const cy = std.math.clamp(light.position[1], cmin[1], cmax[1]) - light.position[1];
                    const cz = std.math.clamp(light.position[2], cmin[2], cmax[2]) - light.position[2];
                    if (cx * cx + cy * cy + cz * cz >= light.range * light.range) continue;

                    mask[li >> 5] |= @as(u32, 1) << @as(u5, @intCast(li & 31));
                }
                const cell_index = gx + gz * emissive_grid_x + gy * (emissive_grid_x * emissive_grid_z);
                cells[cell_index] = mask;
            }
        }
    }

    return .{ .cells = cells, .min = min, .inv_size = inv_size };
}

test "emissive grid preserves overlapping lights across adjacent cells and mask words" {
    var scratch = try core.memory.Arena.init(64 * 1024);
    defer scratch.deinit() catch unreachable;
    const bounds = core.math.Aabb.init(core.math.Vec3.splatValue(-6), core.math.Vec3.splatValue(6));
    const distant: gpu.EmissiveLight = .{
        .position = .{ 30, 2, 0.5 },
        .radius = 0.1,
        .radiance = .{ 1, 1, 1 },
        .range = 0.75,
    };
    var lights: [max_emissive_lights]gpu.EmissiveLight = undefined;
    @memset(&lights, distant);
    for ([_]usize{ 0, 1, 2, 3, 4, 31, 32, 127 }) |index| lights[index].position[0] = 0;

    const grid = try buildEmissiveGrid(&scratch, bounds, &lights);
    const row = 8 * emissive_grid_x + 2 * emissive_grid_x * emissive_grid_z;
    const expected = [4]u32{ 0x8000001f, 1, 0, 0x80000000 };
    // These cells straddle x = 0. Both must retain every candidate that can light the seam.
    try std.testing.expectEqual(expected, grid.cells[row + 7]);
    try std.testing.expectEqual(expected, grid.cells[row + 8]);
    try std.testing.expectEqual([4]u32{ 0, 0, 0, 0 }, grid.cells[row + 9]);
}

const Cluster = struct {
    material: u32,
    pos_sum: [3]f64,
    area_sum: f64,
    max_radius: f32,
    emission: [3]f32,
};

fn transformPoint(m: gpu.Matrix, p: core.math.Vec3) [3]f32 {
    return .{
        m.c0[0] * p.x + m.c1[0] * p.y + m.c2[0] * p.z + m.c3[0],
        m.c0[1] * p.x + m.c1[1] * p.y + m.c2[1] * p.z + m.c3[1],
        m.c0[2] * p.x + m.c1[2] * p.y + m.c2[2] * p.z + m.c3[2],
    };
}

fn sub3(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

fn cross3(a: [3]f32, b: [3]f32) [3]f32 {
    return .{
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0],
    };
}

fn len3(a: [3]f32) f32 {
    return @sqrt(a[0] * a[0] + a[1] * a[1] + a[2] * a[2]);
}

/// Extract emissive scene primitives (streetlamps, string bulbs, glowing signs/lanterns) into a compact GPU light list
/// for noise-free Next Event Estimation (NEE). Nearby triangles of the same emissive material merge into physical bulb/panel clusters.
pub fn extractEmissiveLights(scratch: *core.memory.Arena, source: data.Data) ![]gpu.EmissiveLight {
    const max_clusters = 1024;
    const clusters = try scratch.allocSlice(Cluster, max_clusters);
    var cluster_count: usize = 0;

    for (source.draws) |draw| {
        if (draw.material >= source.surfaces.len) continue;
        const surf = source.surfaces[draw.material];
        const em = surf.emission;
        const em_peak = @max(em[0], @max(em[1], em[2]));
        if (em_peak <= 1e-4) continue;
        if (draw.placement >= source.placements.len) continue;
        const world = source.placements[draw.placement].world;

        const tri_count = draw.count / 3;
        for (0..tri_count) |t| {
            const idx_base = draw.first + @as(u32, @intCast(t)) * 3;
            if (idx_base + 2 >= source.indices.len) break;
            const v0 = source.indices[idx_base + 0] + draw.base;
            const v1 = source.indices[idx_base + 1] + draw.base;
            const v2 = source.indices[idx_base + 2] + draw.base;
            if (v0 >= source.positions.len or v1 >= source.positions.len or v2 >= source.positions.len) continue;

            const p0 = transformPoint(world, source.positions[v0]);
            const p1 = transformPoint(world, source.positions[v1]);
            const p2 = transformPoint(world, source.positions[v2]);
            const area = 0.5 * len3(cross3(sub3(p1, p0), sub3(p2, p0)));
            if (area <= 1e-7) continue;

            const c = [3]f32{
                (p0[0] + p1[0] + p2[0]) / 3.0,
                (p0[1] + p1[1] + p2[1]) / 3.0,
                (p0[2] + p1[2] + p2[2]) / 3.0,
            };

            // Merge into an existing cluster of the same material within 0.65m (keeps individual bulbs & lanterns separate).
            var found: ?usize = null;
            for (clusters[0..cluster_count], 0..) |cl, ci| {
                if (cl.material != draw.material) continue;
                const cx: f32 = @floatCast(cl.pos_sum[0] / cl.area_sum);
                const cy: f32 = @floatCast(cl.pos_sum[1] / cl.area_sum);
                const cz: f32 = @floatCast(cl.pos_sum[2] / cl.area_sum);
                const dx = c[0] - cx;
                const dy = c[1] - cy;
                const dz = c[2] - cz;
                if (dx * dx + dy * dy + dz * dz < 0.65 * 0.65) {
                    found = ci;
                    break;
                }
            }

            if (found) |ci| {
                const cl = &clusters[ci];
                cl.pos_sum[0] += @as(f64, c[0]) * area;
                cl.pos_sum[1] += @as(f64, c[1]) * area;
                cl.pos_sum[2] += @as(f64, c[2]) * area;
                cl.area_sum += area;
                const cx: f32 = @floatCast(cl.pos_sum[0] / cl.area_sum);
                const cy: f32 = @floatCast(cl.pos_sum[1] / cl.area_sum);
                const cz: f32 = @floatCast(cl.pos_sum[2] / cl.area_sum);
                const dist = @sqrt((c[0] - cx) * (c[0] - cx) + (c[1] - cy) * (c[1] - cy) + (c[2] - cz) * (c[2] - cz));
                cl.max_radius = @max(cl.max_radius, dist);
            } else if (cluster_count < max_clusters) {
                clusters[cluster_count] = .{
                    .material = draw.material,
                    .pos_sum = .{ @as(f64, c[0]) * area, @as(f64, c[1]) * area, @as(f64, c[2]) * area },
                    .area_sum = area,
                    .max_radius = @sqrt(area),
                    .emission = em,
                };
                cluster_count += 1;
            }
        }
    }

    if (cluster_count == 0) return &.{};

    const all_lights = try scratch.allocSlice(gpu.EmissiveLight, cluster_count);
    var out_count: usize = 0;
    const pi: f32 = 3.141592653589793;
    const hdr_unit: f32 = @floatFromInt(gpu.hdr_unit);

    for (clusters[0..cluster_count]) |cl| {
        const area: f32 = @floatCast(cl.area_sum);
        if (area < 1e-5) continue;
        const pos = [3]f32{
            @floatCast(cl.pos_sum[0] / cl.area_sum),
            @floatCast(cl.pos_sum[1] / cl.area_sum),
            @floatCast(cl.pos_sum[2] / cl.area_sum),
        };
        const radius = std.math.clamp(@max(cl.max_radius, @sqrt(area / (4.0 * pi))), 0.035, 0.85);
        // Physical luminous intensity I = L_e * (A_eff / 4) matching the incandescent shader core (~42 * hdrUnit).
        // Warm tungsten bias matches incandescent glass bulbs and lanterns while respecting authored emission color.
        const em_peak = @max(cl.emission[0], @max(cl.emission[1], cl.emission[2]));
        const hot_tint = [3]f32{ 1.0 * em_peak, 0.86 * em_peak, 0.64 * em_peak };
        const shaped = [3]f32{
            cl.emission[0] * 0.45 + @max(cl.emission[0] * 0.65, hot_tint[0]) * 0.55,
            cl.emission[1] * 0.45 + @max(cl.emission[1] * 0.65, hot_tint[1]) * 0.55,
            cl.emission[2] * 0.45 + @max(cl.emission[2] * 0.65, hot_tint[2]) * 0.55,
        };
        const area_eff = std.math.clamp(area, 0.045, 0.65);
        const scale = (135.0 * hdr_unit) * (area_eff * 0.28);
        const intensity = [3]f32{ shaped[0] * scale, shaped[1] * scale, shaped[2] * scale };
        const luma = 0.2126 * intensity[0] + 0.7152 * intensity[1] + 0.0722 * intensity[2];
        if (luma < 4.0) continue;
        // Cutoff radius where direct irradiance falls below ~65 lux (crisp warm local glow, tight sparse grid).
        const range = std.math.clamp(@sqrt(luma / 65.0), 1.8, 7.5);
        all_lights[out_count] = .{
            .position = pos,
            .radius = radius,
            .radiance = intensity,
            .range = range,
        };
        out_count += 1;
    }

    // Sort by radiant power descending and retain the top max_emissive_lights.
    const valid = all_lights[0..out_count];
    std.sort.pdq(gpu.EmissiveLight, valid, {}, struct {
        fn lessThan(_: void, a: gpu.EmissiveLight, b: gpu.EmissiveLight) bool {
            const la = 0.2126 * a.radiance[0] + 0.7152 * a.radiance[1] + 0.0722 * a.radiance[2];
            const lb = 0.2126 * b.radiance[0] + 0.7152 * b.radiance[1] + 0.0722 * b.radiance[2];
            return la > lb;
        }
    }.lessThan);

    const final_count = @min(valid.len, max_emissive_lights);
    core.log.write(.info, .app, .{
        .event = .emissive_lights_extracted,
        .total_clusters = cluster_count,
        .active_lights = final_count,
    });
    return valid[0..final_count];
}

const GeomKey = struct {
    first: u32,
    count: u32,
    base: u32,
    opaque_geom: bool,
};

/// Build deduplicated BLAS array (shared by instanced windows/glasses/fixtures) + TLAS + GPU RtInstance table.
pub fn buildSceneRt(
    persistent: *core.memory.Arena,
    scratch: *core.memory.Arena,
    source: data.Data,
    scene_buf: rhi.Buffer,
    positions_offset: u64,
    index_buf: rhi.Buffer,
) !struct {
    as: rhi.AccelerationStructure,
    instances: []gpu.RtInstance,
} {
    if (!rhi.rtSupported() or source.draws.len == 0 or source.positions.len == 0 or source.indices.len == 0) {
        return .{ .as = .{}, .instances = &.{} };
    }

    const mark = scratch.mark();
    defer scratch.resetTo(mark);

    const geom_keys = try scratch.allocSlice(GeomKey, source.draws.len);
    const geometries = try scratch.allocSlice(rhi.RtGeometryInput, source.draws.len);
    const as_instances = try scratch.allocSlice(rhi.RtInstanceInput, source.draws.len);
    const gpu_instances = try persistent.allocSlice(gpu.RtInstance, source.draws.len);

    var geom_count: usize = 0;
    var inst_count: usize = 0;

    for (source.draws) |draw| {
        const tri_count = draw.count / 3;
        if (tri_count == 0 or draw.placement >= source.placements.len or draw.material >= source.surfaces.len) continue;
        if (draw.first + tri_count * 3 > source.indices.len) continue;

        const is_opaque = draw.alpha == .solid;
        const key: GeomKey = .{
            .first = draw.first,
            .count = tri_count * 3,
            .base = draw.base,
            .opaque_geom = is_opaque,
        };

        // Deduplicate identical mesh ranges so instanced windows, glasses, and props share one BLAS.
        var blas_idx: ?u32 = null;
        for (geom_keys[0..geom_count], 0..) |existing, gi| {
            if (existing.first == key.first and existing.count == key.count and
                existing.base == key.base and existing.opaque_geom == key.opaque_geom)
            {
                blas_idx = @intCast(gi);
                break;
            }
        }
        if (blas_idx == null) {
            const max_vert: u32 = @intCast(source.positions.len - 1 - draw.base);
            geom_keys[geom_count] = key;
            geometries[geom_count] = .{
                .vertex_buffer = scene_buf,
                .vertex_offset = positions_offset + @as(u64, draw.base) * 12,
                .vertex_stride = 12,
                .max_vertex = max_vert,
                .index_buffer = index_buf,
                .index_offset = @as(u64, draw.first) * @sizeOf(u32),
                .triangle_count = tri_count,
                .opaque_geometry = is_opaque,
            };
            blas_idx = @intCast(geom_count);
            geom_count += 1;
        }

        const m = source.placements[draw.placement].world;
        const transform = [3][4]f32{
            .{ m.c0[0], m.c1[0], m.c2[0], m.c3[0] },
            .{ m.c0[1], m.c1[1], m.c2[1], m.c3[1] },
            .{ m.c0[2], m.c1[2], m.c2[2], m.c3[2] },
        };
        const mask: u8 = switch (draw.alpha) {
            .solid => 0x01,
            .mask => 0x02,
            .blend => if (source.surfaces[draw.material].thickness > 0 and source.surfaces[draw.material].transmission > 0) 0x04 else 0,
        };
        as_instances[inst_count] = .{
            .blas_index = blas_idx.?,
            .transform = transform,
            .custom_index = @intCast(inst_count),
            .mask = mask,
            .disable_cull = draw.two_sided or draw.alpha != .solid,
            .force_opaque = is_opaque,
        };
        gpu_instances[inst_count] = .{
            .first_index = draw.first,
            .vertex_base = draw.base,
            .material_id = draw.material,
            .placement_id = draw.placement,
        };
        inst_count += 1;
    }

    if (geom_count == 0 or inst_count == 0) {
        return .{ .as = .{}, .instances = &.{} };
    }

    const as = try rhi.buildAccelerationStructure(persistent, scratch, geometries[0..geom_count], as_instances[0..inst_count]);
    return .{ .as = as, .instances = gpu_instances[0..inst_count] };
}
