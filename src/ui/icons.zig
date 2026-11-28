const std = @import("std");
const core = @import("core");
const Arena = core.memory.Arena;
const model = @import("model.zig");

const nsvg = @import("nanosvg_c");
const earcut = @import("earcut_c");

/// Reusable shadcn / Lucide-style 24x24 SVG icon set parsed directly with NanoSVG
/// and rendered through Kestrel's GPU vector mesh pipeline (`shaders/ui_vector.slang`).
pub const Icon = enum {
    layers,
    folder,
    sliders,
    sun,
    cpu,
    code,
    play,
    pause,
    pointer,
    move,
    rotate,
    scale,
    grid,
    eye,
    camera,
    search,
    chevron_down,
    chevron_right,
    chevron_left,
    chevron_up,
    plus,
    close,
};

pub fn svgSource(icon: Icon) []const u8 {
    return switch (icon) {
        .layers =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><polygon points="12,2 2,7 12,12 22,7" fill="none" stroke="#fff" stroke-width="1.8"/><polyline points="2,12 12,17 22,12" fill="none" stroke="#fff" stroke-width="1.8"/><polyline points="2,17 12,22 22,17" fill="none" stroke="#fff" stroke-width="1.8"/></svg>
        ,
        .folder =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><path d="M3 6h6l2 2h10v11H3z" fill="#fff"/></svg>
        ,
        .sliders =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><line x1="4" y1="6" x2="20" y2="6" stroke="#fff" stroke-width="1.8"/><line x1="4" y1="12" x2="20" y2="12" stroke="#fff" stroke-width="1.8"/><line x1="4" y1="18" x2="20" y2="18" stroke="#fff" stroke-width="1.8"/><rect x="8" y="4" width="4" height="4" fill="#fff"/><rect x="14" y="10" width="4" height="4" fill="#fff"/><rect x="6" y="16" width="4" height="4" fill="#fff"/></svg>
        ,
        .sun =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><circle cx="12" cy="12" r="4" fill="none" stroke="#fff" stroke-width="1.8"/><line x1="12" y1="2" x2="12" y2="5" stroke="#fff" stroke-width="1.8"/><line x1="12" y1="19" x2="12" y2="22" stroke="#fff" stroke-width="1.8"/><line x1="2" y1="12" x2="5" y2="12" stroke="#fff" stroke-width="1.8"/><line x1="19" y1="12" x2="22" y2="12" stroke="#fff" stroke-width="1.8"/><line x1="5" y1="5" x2="7" y2="7" stroke="#fff" stroke-width="1.8"/><line x1="17" y1="17" x2="19" y2="19" stroke="#fff" stroke-width="1.8"/><line x1="19" y1="5" x2="17" y2="7" stroke="#fff" stroke-width="1.8"/><line x1="7" y1="17" x2="5" y2="19" stroke="#fff" stroke-width="1.8"/></svg>
        ,
        .cpu =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><rect x="6" y="6" width="12" height="12" fill="none" stroke="#fff" stroke-width="1.8"/><rect x="9" y="9" width="6" height="6" fill="#fff"/><line x1="9" y1="2" x2="9" y2="6" stroke="#fff" stroke-width="1.8"/><line x1="15" y1="2" x2="15" y2="6" stroke="#fff" stroke-width="1.8"/><line x1="9" y1="18" x2="9" y2="22" stroke="#fff" stroke-width="1.8"/><line x1="15" y1="18" x2="15" y2="22" stroke="#fff" stroke-width="1.8"/><line x1="2" y1="9" x2="6" y2="9" stroke="#fff" stroke-width="1.8"/><line x1="2" y1="15" x2="6" y2="15" stroke="#fff" stroke-width="1.8"/><line x1="18" y1="9" x2="22" y2="9" stroke="#fff" stroke-width="1.8"/><line x1="18" y1="15" x2="22" y2="15" stroke="#fff" stroke-width="1.8"/></svg>
        ,
        .code =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><polyline points="8,7 3,12 8,17" fill="none" stroke="#fff" stroke-width="1.9"/><polyline points="16,7 21,12 16,17" fill="none" stroke="#fff" stroke-width="1.9"/><line x1="14" y1="5" x2="10" y2="19" stroke="#fff" stroke-width="1.8"/></svg>
        ,
        .play =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><polygon points="6,4 20,12 6,20" fill="#fff"/></svg>
        ,
        .pause =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><rect x="6" y="4" width="4" height="16" fill="#fff"/><rect x="14" y="4" width="4" height="16" fill="#fff"/></svg>
        ,
        .pointer =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><polygon points="5,3 19,12 12,13 15,20 12,21 9,14 5,18" fill="#fff"/></svg>
        ,
        .move =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><line x1="12" y1="3" x2="12" y2="21" stroke="#fff" stroke-width="1.8"/><line x1="3" y1="12" x2="21" y2="12" stroke="#fff" stroke-width="1.8"/><polyline points="9,6 12,3 15,6" fill="none" stroke="#fff" stroke-width="1.8"/><polyline points="9,18 12,21 15,18" fill="none" stroke="#fff" stroke-width="1.8"/><polyline points="6,9 3,12 6,15" fill="none" stroke="#fff" stroke-width="1.8"/><polyline points="18,9 21,12 18,15" fill="none" stroke="#fff" stroke-width="1.8"/></svg>
        ,
        .rotate =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><circle cx="12" cy="12" r="7" fill="none" stroke="#fff" stroke-width="1.8"/><polyline points="16,4 19,8 14,9" fill="none" stroke="#fff" stroke-width="1.8"/></svg>
        ,
        .scale =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><rect x="4" y="10" width="10" height="10" fill="none" stroke="#fff" stroke-width="1.8"/><polyline points="14,4 20,4 20,10" fill="none" stroke="#fff" stroke-width="1.8"/><line x1="12" y1="12" x2="20" y2="4" stroke="#fff" stroke-width="1.8"/></svg>
        ,
        .grid =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><rect x="3" y="3" width="18" height="18" fill="none" stroke="#fff" stroke-width="1.7"/><line x1="9" y1="3" x2="9" y2="21" stroke="#fff" stroke-width="1.5"/><line x1="15" y1="3" x2="15" y2="21" stroke="#fff" stroke-width="1.5"/><line x1="3" y1="9" x2="21" y2="9" stroke="#fff" stroke-width="1.5"/><line x1="3" y1="15" x2="21" y2="15" stroke="#fff" stroke-width="1.5"/></svg>
        ,
        .eye =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><path d="M2 12 C5 6 19 6 22 12 C19 18 5 18 2 12 Z" fill="none" stroke="#fff" stroke-width="1.8"/><circle cx="12" cy="12" r="3" fill="#fff"/></svg>
        ,
        .camera =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><rect x="3" y="7" width="18" height="12" fill="none" stroke="#fff" stroke-width="1.8"/><circle cx="12" cy="13" r="3.2" fill="none" stroke="#fff" stroke-width="1.8"/><line x1="8" y1="7" x2="10" y2="4" stroke="#fff" stroke-width="1.8"/><line x1="14" y1="4" x2="16" y2="7" stroke="#fff" stroke-width="1.8"/><line x1="10" y1="4" x2="14" y2="4" stroke="#fff" stroke-width="1.8"/></svg>
        ,
        .search =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><circle cx="10.5" cy="10.5" r="6" fill="none" stroke="#fff" stroke-width="1.9"/><line x1="15" y1="15" x2="20.5" y2="20.5" stroke="#fff" stroke-width="2.0"/></svg>
        ,
        .chevron_down =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><polyline points="6,9 12,15 18,9" fill="none" stroke="#fff" stroke-width="2.0"/></svg>
        ,
        .chevron_right =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><polyline points="9,6 15,12 9,18" fill="none" stroke="#fff" stroke-width="2.0"/></svg>
        ,
        .chevron_left =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><polyline points="15,6 9,12 15,18" fill="none" stroke="#fff" stroke-width="2.0"/></svg>
        ,
        .chevron_up =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><polyline points="6,15 12,9 18,15" fill="none" stroke="#fff" stroke-width="2.0"/></svg>
        ,
        .plus =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><line x1="12" y1="5" x2="12" y2="19" stroke="#fff" stroke-width="2.0"/><line x1="5" y1="12" x2="19" y2="12" stroke="#fff" stroke-width="2.0"/></svg>
        ,
        .close =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><line x1="6" y1="6" x2="18" y2="18" stroke="#fff" stroke-width="2.0"/><line x1="18" y1="6" x2="6" y2="18" stroke="#fff" stroke-width="2.0"/></svg>
        ,
    };
}

/// Parses an SVG icon with NanoSVG and emits both earcut-triangulated fills and
/// crisp stroke ribbon quads directly into the vector vertex/index buffers.
pub fn appendIcon(
    doc: *model.UiDocument,
    scratch: *Arena,
    icon: Icon,
    x: f32,
    y: f32,
    size_px: f32,
    color: [4]f32,
) void {
    const mark = scratch.mark();
    defer scratch.resetTo(mark);

    const svg = svgSource(icon);
    const copy = scratch.allocSlice(u8, svg.len + 1) catch return;
    @memcpy(copy[0..svg.len], svg);
    copy[svg.len] = 0;

    const image = nsvg.nsvgParse(copy.ptr, "px", 96.0) orelse return;
    defer nsvg.nsvgDelete(image);

    const scale = size_px / @max(image.*.width, 1.0);
    var shape = image.*.shapes;
    while (shape != null) : (shape = shape.*.next) {
        const s = shape.*;
        const has_fill = s.fill.type == nsvg.NSVG_PAINT_COLOR;
        const has_stroke = s.stroke.type == nsvg.NSVG_PAINT_COLOR and s.strokeWidth > 0.0;
        const half_w = @max(s.strokeWidth * scale * 0.5, 0.72);

        var path_ptr = s.paths;
        while (path_ptr != null) : (path_ptr = path_ptr.*.next) {
            const p = path_ptr.*;
            if (p.npts < 4) continue;
            const seg_count: usize = @intCast(@divTrunc(p.npts - 1, 3));
            if (seg_count == 0) continue;

            const steps: usize = 6;
            const max_pts = seg_count * steps + 2;
            const pts = scratch.allocSlice([2]f32, max_pts) catch continue;
            var npts: usize = 0;

            for (0..seg_count) |si| {
                const b = si * 6;
                const seg: model.CubicSeg = .{
                    .p0 = .{ x + p.pts[b + 0] * scale, y + p.pts[b + 1] * scale },
                    .c1 = .{ x + p.pts[b + 2] * scale, y + p.pts[b + 3] * scale },
                    .c2 = .{ x + p.pts[b + 4] * scale, y + p.pts[b + 5] * scale },
                    .p3 = .{ x + p.pts[b + 6] * scale, y + p.pts[b + 7] * scale },
                };
                for (0..steps) |st| {
                    const t = @as(f32, @floatFromInt(st)) / @as(f32, @floatFromInt(steps));
                    pts[npts] = evalCubic(seg, t);
                    npts += 1;
                }
                if (si + 1 == seg_count and p.closed == 0) {
                    pts[npts] = seg.p3;
                    npts += 1;
                }
            }

            if (has_fill and npts >= 3) {
                emitFilledPolygon(doc, scratch, pts[0..npts], color);
            }
            if (has_stroke and npts >= 2) {
                emitStrokePolyline(doc, pts[0..npts], p.closed != 0, half_w, color);
            }
        }
    }
}

fn emitFilledPolygon(doc: *model.UiDocument, scratch: *Arena, pts: []const [2]f32, color: [4]f32) void {
    const epts = scratch.allocSlice(earcut.KestrelEarcutPoint, pts.len) catch return;
    for (pts, 0..) |pt, i| epts[i] = .{ .x = pt[0], .y = pt[1] };

    const ring_offsets = [_]u32{0};
    const ring_counts = [_]u32{@intCast(pts.len)};
    const tmp_idx = scratch.allocSlice(u32, pts.len * 3) catch return;
    const tri_count = earcut.kestrel_earcut_triangulate(epts.ptr, &ring_offsets, &ring_counts, 1, tmp_idx.ptr, @intCast(tmp_idx.len));
    if (tri_count == 0) return;
    if (doc.vector_vertex_count + pts.len > doc.vector_vertices.len or
        doc.vector_index_count + tri_count > doc.vector_indices.len) return;

    const vb_off: u32 = @intCast(doc.vector_vertex_count);
    for (pts, 0..) |pt, i| {
        doc.vector_vertices[doc.vector_vertex_count + i] = .{ .pos = pt, .color = color };
    }
    for (0..tri_count) |i| {
        doc.vector_indices[doc.vector_index_count + i] = vb_off + tmp_idx[i];
    }
    doc.vector_vertex_count += pts.len;
    doc.vector_index_count += tri_count;
}

fn emitStrokePolyline(doc: *model.UiDocument, pts: []const [2]f32, closed: bool, half_w: f32, color: [4]f32) void {
    const segs = if (closed) pts.len else pts.len - 1;
    for (0..segs) |i| {
        const a = pts[i];
        const b = pts[(i + 1) % pts.len];
        const dx = b[0] - a[0];
        const dy = b[1] - a[1];
        const len = @sqrt(dx * dx + dy * dy);
        if (len < 1e-4) continue;
        const nx = -dy / len * half_w;
        const ny = dx / len * half_w;

        if (doc.vector_vertex_count + 4 > doc.vector_vertices.len or
            doc.vector_index_count + 6 > doc.vector_indices.len) return;

        const base: u32 = @intCast(doc.vector_vertex_count);
        doc.vector_vertices[base + 0] = .{ .pos = .{ a[0] + nx, a[1] + ny }, .color = color };
        doc.vector_vertices[base + 1] = .{ .pos = .{ a[0] - nx, a[1] - ny }, .color = color };
        doc.vector_vertices[base + 2] = .{ .pos = .{ b[0] - nx, b[1] - ny }, .color = color };
        doc.vector_vertices[base + 3] = .{ .pos = .{ b[0] + nx, b[1] + ny }, .color = color };

        doc.vector_indices[doc.vector_index_count + 0] = base + 0;
        doc.vector_indices[doc.vector_index_count + 1] = base + 1;
        doc.vector_indices[doc.vector_index_count + 2] = base + 2;
        doc.vector_indices[doc.vector_index_count + 3] = base + 0;
        doc.vector_indices[doc.vector_index_count + 4] = base + 2;
        doc.vector_indices[doc.vector_index_count + 5] = base + 3;

        doc.vector_vertex_count += 4;
        doc.vector_index_count += 6;
    }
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
