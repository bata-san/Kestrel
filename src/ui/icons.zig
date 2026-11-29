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
    box,
    globe,
    file,
    terminal,
    refresh,
    trash,
    sparkles,
    film,
    copy,
    layout,
    skip_back,
    skip_forward,
    check,
    magnet,
    wrench,
    palette,
    aperture,
    orbit,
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
        \\<svg viewBox="0 0 24 24" width="24" height="24"><polygon points="5,3 19,12 12,13 9,20" fill="#fff"/></svg>
        ,
        .move =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><line x1="12" y1="3" x2="12" y2="21" stroke="#fff" stroke-width="1.8"/><line x1="3" y1="12" x2="21" y2="12" stroke="#fff" stroke-width="1.8"/><polyline points="9,6 12,3 15,6" fill="none" stroke="#fff" stroke-width="1.8"/><polyline points="9,18 12,21 15,18" fill="none" stroke="#fff" stroke-width="1.8"/><polyline points="6,9 3,12 6,15" fill="none" stroke="#fff" stroke-width="1.8"/><polyline points="18,9 21,12 18,15" fill="none" stroke="#fff" stroke-width="1.8"/></svg>
        ,
        .rotate =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><circle cx="12" cy="12" r="7" fill="none" stroke="#fff" stroke-width="1.8"/><polygon points="18,4 21,10 15,10" fill="#fff"/></svg>
        ,
        .scale =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><rect x="4" y="10" width="10" height="10" fill="none" stroke="#fff" stroke-width="1.8"/><polyline points="14,4 20,4 20,10" fill="none" stroke="#fff" stroke-width="1.8"/><line x1="12" y1="12" x2="20" y2="4" stroke="#fff" stroke-width="1.8"/></svg>
        ,
        .grid =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><rect x="3" y="3" width="7" height="7" fill="none" stroke="#fff" stroke-width="1.8"/><rect x="14" y="3" width="7" height="7" fill="none" stroke="#fff" stroke-width="1.8"/><rect x="3" y="14" width="7" height="7" fill="none" stroke="#fff" stroke-width="1.8"/><rect x="14" y="14" width="7" height="7" fill="none" stroke="#fff" stroke-width="1.8"/></svg>
        ,
        .eye =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><polygon points="2,12 7,6 17,6 22,12 17,18 7,18" fill="none" stroke="#fff" stroke-width="1.8"/><circle cx="12" cy="12" r="3" fill="#fff"/></svg>
        ,
        .camera =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><rect x="3" y="7" width="13" height="10" fill="none" stroke="#fff" stroke-width="1.8"/><polygon points="16,10 21,7 21,17 16,14" fill="#fff"/></svg>
        ,
        .search =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><circle cx="11" cy="11" r="6" fill="none" stroke="#fff" stroke-width="1.8"/><line x1="16" y1="16" x2="21" y2="21" stroke="#fff" stroke-width="2.0"/></svg>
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
        .box =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><polygon points="12,2 21,7 21,17 12,22 3,17 3,7" fill="none" stroke="#fff" stroke-width="1.8"/><polyline points="3,7 12,12 21,7" fill="none" stroke="#fff" stroke-width="1.8"/><line x1="12" y1="12" x2="12" y2="22" stroke="#fff" stroke-width="1.8"/></svg>
        ,
        .globe =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><circle cx="12" cy="12" r="9" fill="none" stroke="#fff" stroke-width="1.8"/><line x1="3" y1="12" x2="21" y2="12" stroke="#fff" stroke-width="1.6"/><ellipse cx="12" cy="12" rx="4" ry="9" fill="none" stroke="#fff" stroke-width="1.6"/></svg>
        ,
        .file =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><polygon points="6,3 14,3 19,8 19,21 6,21" fill="none" stroke="#fff" stroke-width="1.8"/><polyline points="14,3 14,8 19,8" fill="none" stroke="#fff" stroke-width="1.8"/></svg>
        ,
        .terminal =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><polyline points="4,17 10,11 4,5" fill="none" stroke="#fff" stroke-width="2.0"/><line x1="12" y1="19" x2="20" y2="19" stroke="#fff" stroke-width="2.0"/></svg>
        ,
        .refresh =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><circle cx="12" cy="12" r="7" fill="none" stroke="#fff" stroke-width="1.8"/><polygon points="18,4 21,10 15,10" fill="#fff"/><polygon points="6,20 3,14 9,14" fill="#fff"/></svg>
        ,
        .trash =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><line x1="4" y1="6" x2="20" y2="6" stroke="#fff" stroke-width="1.8"/><rect x="7" y="6" width="10" height="14" fill="none" stroke="#fff" stroke-width="1.8"/><line x1="9" y1="3" x2="15" y2="3" stroke="#fff" stroke-width="1.8"/></svg>
        ,
        .sparkles =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><polygon points="12,2 14,9 21,12 14,15 12,22 10,15 3,12 10,9" fill="#fff"/></svg>
        ,
        .film =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><rect x="3" y="4" width="18" height="16" fill="none" stroke="#fff" stroke-width="1.8"/><line x1="7" y1="4" x2="7" y2="20" stroke="#fff" stroke-width="1.6"/><line x1="17" y1="4" x2="17" y2="20" stroke="#fff" stroke-width="1.6"/><line x1="3" y1="12" x2="21" y2="12" stroke="#fff" stroke-width="1.6"/></svg>
        ,
        .copy =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><rect x="9" y="9" width="11" height="11" fill="none" stroke="#fff" stroke-width="1.8"/><polyline points="5,15 4,15 4,4 15,4 15,5" fill="none" stroke="#fff" stroke-width="1.8"/></svg>
        ,
        .layout =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><rect x="3" y="3" width="18" height="18" fill="none" stroke="#fff" stroke-width="1.8"/><line x1="3" y1="9" x2="21" y2="9" stroke="#fff" stroke-width="1.8"/><line x1="9" y1="9" x2="9" y2="21" stroke="#fff" stroke-width="1.8"/></svg>
        ,
        .skip_back =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><polygon points="19,20 9,12 19,4" fill="#fff"/><line x1="5" y1="19" x2="5" y2="5" stroke="#fff" stroke-width="2.0"/></svg>
        ,
        .skip_forward =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><polygon points="5,4 15,12 5,20" fill="#fff"/><line x1="19" y1="5" x2="19" y2="19" stroke="#fff" stroke-width="2.0"/></svg>
        ,
        .check =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><polyline points="4,12 9,17 20,6" fill="none" stroke="#fff" stroke-width="2.4"/></svg>
        ,
        .magnet =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><path d="M6 4v7a6 6 0 0 0 12 0V4" fill="none" stroke="#fff" stroke-width="2.0"/><line x1="4" y1="7" x2="8" y2="7" stroke="#fff" stroke-width="2.0"/><line x1="16" y1="7" x2="20" y2="7" stroke="#fff" stroke-width="2.0"/></svg>
        ,
        .wrench =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><circle cx="15" cy="9" r="5" fill="none" stroke="#fff" stroke-width="1.8"/><line x1="11" y1="13" x2="4" y2="20" stroke="#fff" stroke-width="2.2"/></svg>
        ,
        .palette =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><circle cx="12" cy="12" r="9" fill="none" stroke="#fff" stroke-width="1.8"/><circle cx="9" cy="9" r="1.5" fill="#fff"/><circle cx="15" cy="9" r="1.5" fill="#fff"/><circle cx="8" cy="14" r="1.5" fill="#fff"/><circle cx="14" cy="15" r="2" fill="#fff"/></svg>
        ,
        .aperture =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><circle cx="12" cy="12" r="9" fill="none" stroke="#fff" stroke-width="1.8"/><line x1="14.3" y1="8" x2="20" y2="18" stroke="#fff" stroke-width="1.6"/><line x1="9.7" y1="8" x2="21.2" y2="8" stroke="#fff" stroke-width="1.6"/><line x1="7.4" y1="12" x2="13.1" y2="2.1" stroke="#fff" stroke-width="1.6"/><line x1="9.7" y1="16" x2="4" y2="6" stroke="#fff" stroke-width="1.6"/><line x1="14.3" y1="16" x2="2.8" y2="16" stroke="#fff" stroke-width="1.6"/><line x1="16.6" y1="12" x2="10.9" y2="21.9" stroke="#fff" stroke-width="1.6"/></svg>
        ,
        .orbit =>
        \\<svg viewBox="0 0 24 24" width="24" height="24"><circle cx="12" cy="12" r="3" fill="#fff"/><ellipse cx="12" cy="12" rx="9" ry="4.5" fill="none" stroke="#fff" stroke-width="1.8"/><circle cx="19" cy="9" r="2" fill="#fff"/></svg>
        ,
    };
}

/// Pre-tessellated normalized [0..1] triangle mesh cache for all `Icon` entries.
/// Parsed ONCE via NanoSVG + earcut at startup; stamped dynamically every frame
/// at any `(x, y, size, color)` with ZERO allocations and ZERO C calls per frame.
pub const IconCache = struct {
    pub const all_icons = std.enums.values(Icon);
    pub const count = all_icons.len;

    pub const Span = struct {
        v_start: u32 = 0,
        v_count: u32 = 0,
        i_start: u32 = 0,
        i_count: u32 = 0,
    };

    spans: [count]Span = @splat(.{}),
    verts: [][2]f32,
    indices: []u32,

    pub fn init(persistent: *Arena, scratch: *Arena) !IconCache {
        var tmp_doc = try model.UiDocument.init(scratch, .{ .nodes = 8, .paths = 16, .cubic_segs = 16, .vector_vertices = 16384, .vector_indices = 49152 });
        var spans: [count]Span = @splat(.{});

        for (all_icons, 0..) |ic, idx| {
            const v0: u32 = @intCast(tmp_doc.vector_vertex_count);
            const idx0: u32 = @intCast(tmp_doc.vector_index_count);
            appendIcon(&tmp_doc, scratch, ic, 0.0, 0.0, 1.0, .{ 1, 1, 1, 1 });
            const v1: u32 = @intCast(tmp_doc.vector_vertex_count);
            const idx1: u32 = @intCast(tmp_doc.vector_index_count);
            // Make indices local to v0
            for (tmp_doc.vector_indices[idx0..idx1]) |*ix| {
                ix.* -= v0;
            }
            spans[idx] = .{
                .v_start = v0,
                .v_count = v1 - v0,
                .i_start = idx0,
                .i_count = idx1 - idx0,
            };
        }

        const total_v = tmp_doc.vector_vertex_count;
        const total_i = tmp_doc.vector_index_count;
        const verts = try persistent.allocSlice([2]f32, @max(total_v, 1));
        const indices = try persistent.allocSlice(u32, @max(total_i, 1));
        for (0..total_v) |vi| verts[vi] = tmp_doc.vector_vertices[vi].pos;
        @memcpy(indices[0..total_i], tmp_doc.vector_indices[0..total_i]);

        return .{
            .spans = spans,
            .verts = verts[0..total_v],
            .indices = indices[0..total_i],
        };
    }

    pub fn stamp(
        self: *const IconCache,
        ic: Icon,
        x: f32,
        y: f32,
        size: f32,
        color: [4]f32,
        out_verts: []model.VectorVertex,
        v_count: *usize,
        out_indices: []u32,
        i_count: *usize,
    ) void {
        const sp = self.spans[@intFromEnum(ic)];
        if (sp.i_count == 0) return;
        if (v_count.* + sp.v_count > out_verts.len or i_count.* + sp.i_count > out_indices.len) return;

        const base: u32 = @intCast(v_count.*);
        for (0..sp.v_count) |k| {
            const p = self.verts[sp.v_start + k];
            out_verts[v_count.* + k] = .{
                .pos = .{ x + p[0] * size, y + p[1] * size },
                .color = color,
            };
        }
        for (0..sp.i_count) |k| {
            out_indices[i_count.* + k] = base + self.indices[sp.i_start + k];
        }
        v_count.* += sp.v_count;
        i_count.* += sp.i_count;
    }
};

/// Parses a 24x24 Lucide SVG icon via NanoSVG, triangulates filled shapes with earcut,
/// and expands stroked polylines into crisp GPU triangles at `(x, y)` scaled to `size`.
pub fn appendIcon(
    doc: *model.UiDocument,
    scratch: *Arena,
    icon: Icon,
    x: f32,
    y: f32,
    size: f32,
    color: [4]f32,
) void {
    const src = svgSource(icon);
    const copy = scratch.allocSlice(u8, src.len + 1) catch return;
    @memcpy(copy[0..src.len], src);
    copy[src.len] = 0;

    const img = nsvg.nsvgParse(copy.ptr, "px", 96.0);
    if (img == null) return;
    defer nsvg.nsvgDelete(img);

    const scale = size / 24.0;
    const stroke_half_default = @max(1.8 * scale * 0.5, 0.025 * size);

    var shape = img.*.shapes;
    while (shape != null) : (shape = shape.*.next) {
        const sh = shape.*;
        const has_fill = sh.fill.type != nsvg.NSVG_PAINT_NONE;
        const has_stroke = sh.stroke.type != nsvg.NSVG_PAINT_NONE;
        const half_w = if (sh.strokeWidth > 0.0)
            @max(sh.strokeWidth * scale * 0.5, 0.025 * size)
        else
            stroke_half_default;

        var path = sh.paths;
        while (path != null) : (path = path.*.next) {
            const p = path.*;
            if (p.npts < 4) continue;
            const seg_count: usize = @intCast(@divTrunc(p.npts - 1, 3));
            if (seg_count == 0) continue;

            var pts_buf: [256][2]f32 = undefined;
            var npts: usize = 0;
            const steps: usize = 6;
            for (0..seg_count) |si| {
                const base = si * 3 * 2;
                const seg: model.CubicSeg = .{
                    .p0 = .{ x + p.pts[base + 0] * scale, y + p.pts[base + 1] * scale },
                    .c1 = .{ x + p.pts[base + 2] * scale, y + p.pts[base + 3] * scale },
                    .c2 = .{ x + p.pts[base + 4] * scale, y + p.pts[base + 5] * scale },
                    .p3 = .{ x + p.pts[base + 6] * scale, y + p.pts[base + 7] * scale },
                };
                if (si == 0 and npts < pts_buf.len) {
                    pts_buf[npts] = seg.p0;
                    npts += 1;
                }
                for (1..steps + 1) |st| {
                    if (npts >= pts_buf.len) break;
                    const t = @as(f32, @floatFromInt(st)) / @as(f32, @floatFromInt(steps));
                    const pt = evalCubic(seg, t);
                    const prev = pts_buf[npts - 1];
                    const dx = pt[0] - prev[0];
                    const dy = pt[1] - prev[1];
                    if (dx * dx + dy * dy > 1e-6) {
                        pts_buf[npts] = pt;
                        npts += 1;
                    }
                }
            }
            if (npts < 2) continue;

            if (has_fill and npts >= 3) {
                emitFilledPolygon(doc, scratch, pts_buf[0..npts], color);
            }
            if (has_stroke) {
                emitStrokePolyline(doc, pts_buf[0..npts], p.closed != 0, half_w, color);
            }
        }
    }
}

fn emitFilledPolygon(doc: *model.UiDocument, scratch: *Arena, pts: []const [2]f32, color: [4]f32) void {
    const epts = scratch.allocSlice(earcut.KestrelEarcutPoint, pts.len) catch return;
    for (pts, 0..) |pt, i| epts[i] = .{ .x = pt[0], .y = pt[1] };

    const ring_offsets = [_]u32{0};
    const ring_counts = [_]u32{@intCast(pts.len)};
    var tmp_idx: [1024]u32 = undefined;
    const tri_count = earcut.kestrel_earcut_triangulate(epts.ptr, &ring_offsets, &ring_counts, 1, &tmp_idx, @intCast(tmp_idx.len));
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
        if (len < 1e-5) continue;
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
