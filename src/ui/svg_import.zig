const std = @import("std");
const core = @import("core");
const Arena = core.memory.Arena;
const model = @import("model.zig");

const nsvg = @import("nanosvg_c");
const earcut = @import("earcut_c");

/// Unpacks NanoSVG's 0xAABBGGRR color integer into linear-ready normalized RGBA.
fn unpackNsvgColor(abgr: u32, opacity: f32) [4]f32 {
    const r: f32 = @floatFromInt(abgr & 0xff);
    const g: f32 = @floatFromInt((abgr >> 8) & 0xff);
    const b: f32 = @floatFromInt((abgr >> 16) & 0xff);
    const a: f32 = @floatFromInt((abgr >> 24) & 0xff);
    return .{ r / 255.0, g / 255.0, b / 255.0, (a / 255.0) * opacity };
}

/// Converts pasted or dropped SVG bytes (e.g. from Affinity / Figma) directly into
/// an editable hierarchy of `vector_shape` Nodes with cubic Bezier control points.
pub fn importSvgBytes(
    doc: *model.UiDocument,
    scratch: *Arena,
    parent: model.NodeId,
    svg_bytes: []const u8,
    drop_pos: [2]f32,
) !model.NodeId {
    const copy = try scratch.allocSlice(u8, svg_bytes.len + 1);
    @memcpy(copy[0..svg_bytes.len], svg_bytes);
    copy[svg_bytes.len] = 0;

    const image = nsvg.nsvgParse(copy.ptr, "px", 96.0) orelse return error.InvalidSvg;
    defer nsvg.nsvgDelete(image);

    const group_id = try doc.createNode(.{
        .parent = parent,
        .space = .board_component,
        .kind = .frame,
        .flags = .{ .interactive = true },
        .constraint = .{
            .offset_min = drop_pos,
            .offset_max = .{ drop_pos[0] + image.*.width, drop_pos[1] + image.*.height },
        },
        .style = .{
            .fill_rgba = .{ 0, 0, 0, 0 },
            .border_rgba = .{ 0, 0, 0, 0 },
            .shadow_rgba = .{ 0, 0, 0, 0 },
            .border_width = 0,
            .shadow_blur = 0,
        },
    });

    var shape = image.*.shapes;
    while (shape != null) : (shape = shape.*.next) {
        const s = shape.*;
        const fill_rgba = if (s.fill.type == nsvg.NSVG_PAINT_COLOR)
            unpackNsvgColor(s.fill.unnamed_0.color, s.opacity)
        else
            [4]f32{ 0, 0, 0, 0 };

        const stroke_rgba = if (s.stroke.type == nsvg.NSVG_PAINT_COLOR)
            unpackNsvgColor(s.stroke.unnamed_0.color, s.opacity)
        else
            [4]f32{ 0, 0, 0, 0 };

        var path_ptr = s.paths;
        while (path_ptr != null) : (path_ptr = path_ptr.*.next) {
            const p = path_ptr.*;
            if (p.npts < 4) continue;
            const seg_count: usize = @intCast(@divTrunc(p.npts - 1, 3));
            if (seg_count == 0) continue;

            const segs = try scratch.allocSlice(model.CubicSeg, seg_count);
            for (0..seg_count) |i| {
                const base = i * 6;
                segs[i] = .{
                    .p0 = .{ p.pts[base + 0], p.pts[base + 1] },
                    .c1 = .{ p.pts[base + 2], p.pts[base + 3] },
                    .c2 = .{ p.pts[base + 4], p.pts[base + 5] },
                    .p3 = .{ p.pts[base + 6], p.pts[base + 7] },
                };
            }

            const path_id = try doc.createPath(segs, .{
                .fill_rgba = fill_rgba,
                .stroke_rgba = stroke_rgba,
                .stroke_width = s.strokeWidth,
                .closed = p.closed != 0,
            });

            _ = try doc.createNode(.{
                .parent = group_id,
                .space = .board_component,
                .kind = .vector_shape,
                .flags = .{ .interactive = true, .vector_dirty = true },
                .constraint = .{
                    .offset_min = .{ p.bounds[0], p.bounds[1] },
                    .offset_max = .{ p.bounds[2], p.bounds[3] },
                },
                .path = path_id,
            });
        }
    }

    return group_id;
}

/// Flattens a cubic Bezier path into a polyline and triangulates it with mapbox/earcut
/// into the document's shared vertex/index pools. Called only when `flags.vector_dirty` is set.
pub fn tessellatePath(
    doc: *model.UiDocument,
    scratch: *Arena,
    path_id: model.PathId,
    steps_per_curve: u32,
) !void {
    const path = doc.paths.get(path_id) orelse return;
    const segs = doc.cubic_segs[path.segs_offset .. path.segs_offset + path.segs_count];
    if (segs.len == 0) return;

    const steps = @max(steps_per_curve, 1);
    const max_pts = segs.len * steps + 1;
    const pts = try scratch.allocSlice(earcut.KestrelEarcutPoint, max_pts);
    var pt_count: usize = 0;

    for (segs) |seg| {
        for (0..steps) |s_idx| {
            const t: f32 = @as(f32, @floatFromInt(s_idx)) / @as(f32, @floatFromInt(steps));
            const p = evalCubic(seg, t);
            pts[pt_count] = .{ .x = p[0], .y = p[1] };
            pt_count += 1;
        }
    }
    if (pt_count < 3) return;

    const ring_offsets = [_]u32{0};
    const ring_counts = [_]u32{@intCast(pt_count)};
    const max_indices = pt_count * 3;
    const tmp_indices = try scratch.allocSlice(u32, max_indices);

    const tri_index_count = earcut.kestrel_earcut_triangulate(
        pts.ptr,
        &ring_offsets,
        &ring_counts,
        1,
        tmp_indices.ptr,
        @intCast(tmp_indices.len),
    );
    if (tri_index_count == 0) return;

    if (doc.vector_vertex_count + pt_count > doc.vector_vertices.len or
        doc.vector_index_count + tri_index_count > doc.vector_indices.len)
        return error.OutOfMemory;

    const vb_off: u32 = @intCast(doc.vector_vertex_count);
    const ib_off: u32 = @intCast(doc.vector_index_count);

    for (0..pt_count) |i| {
        doc.vector_vertices[doc.vector_vertex_count + i] = .{
            .pos = .{ pts[i].x, pts[i].y },
            .color = path.fill_rgba,
        };
    }
    for (0..tri_index_count) |i| {
        doc.vector_indices[doc.vector_index_count + i] = vb_off + tmp_indices[i];
    }

    doc.vector_vertex_count += pt_count;
    doc.vector_index_count += tri_index_count;

    path.mesh_vb_offset = vb_off;
    path.mesh_vb_count = @intCast(pt_count);
    path.mesh_ib_offset = ib_off;
    path.mesh_index_count = tri_index_count;
}

fn evalCubic(seg: model.CubicSeg, t: f32) [2]f32 {
    const u = 1.0 - t;
    const b0 = u * u * u;
    const b1 = 3.0 * u * u * t;
    const b2 = 3.0 * u * t * t;
    const b3 = t * t * t;
    return .{
        b0 * seg.p0[0] + b1 * seg.c1[0] + b2 * seg.c2[0] + b3 * seg.p3[0],
        b0 * seg.p0[1] + b1 * seg.c1[1] + b2 * seg.c2[1] + b3 * seg.p3[1],
    };
}
