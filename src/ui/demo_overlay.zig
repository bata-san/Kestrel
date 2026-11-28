const std = @import("std");
const core = @import("core");
const rhi = @import("rhi");
const rg = @import("rendergraph");
const renderer = @import("renderer");
const Arena = core.memory.Arena;
const model = @import("model.zig");
const theme = @import("theme.zig");
const svg_import = @import("svg_import.zig");
const render_pass = @import("render_pass.zig");

/// Live Vulkan showcase of Kestrel's Apple HIG x shadcn/ui infinite drop-board,
/// self-hosted EditorChrome, and NanoSVG + earcut vector shapes rendered on top
/// of the 3D PBR scene via `shaders/ui_sdf.slang` and `shaders/ui_vector.slang`.
pub const DemoOverlay = struct {
    sdf_pipeline: rhi.Pipeline,
    vector_pipeline: rhi.Pipeline,
    instance_buffer: rhi.Buffer,
    instance_count: u32,
    vector_vb: rhi.Buffer,
    vector_ib: rhi.Buffer,
    vector_vertex_count: u32,
    vector_index_count: u32,

    pub fn init(
        persistent: *Arena,
        scratch: *Arena,
        pipelines: renderer.ShaderPipelines.Handles,
        extent: rhi.Extent2D,
    ) !DemoOverlay {
        var doc = try model.UiDocument.init(persistent, .{
            .nodes = 256,
            .paths = 64,
            .cubic_segs = 1024,
            .vector_vertices = 4096,
            .vector_indices = 8192,
        });

        const vp = [2]f32{ @floatFromInt(extent.width), @floatFromInt(extent.height) };
        const chrome = try theme.EditorChrome.build(&doc);

        // 1. Top floating toolbar pills (Select / Move / Pen / Vector / Play)
        const pill_x = [_]f32{ 12, 74, 136, 206, 332 };
        const pill_w = [_]f32{ 54, 54, 62, 74, 76 };
        for (pill_x, pill_w, 0..) |x, w, i| {
            _ = try doc.createNode(.{
                .parent = chrome.toolbar,
                .space = .editor_chrome,
                .kind = .frame,
                .flags = .{ .interactive = true },
                .constraint = .{
                    .offset_min = .{ x, 8 },
                    .offset_max = .{ x + w, 36 },
                    .z_order = 105,
                },
                .style = if (i == 0)
                    theme.Theme.primary_pill
                else if (i == 4)
                    theme.Theme.accent_pill
                else
                    theme.Theme.card,
            });
        }

        // 2. Right Inspector sections: Transform card, Surface tokens, Color swatches, State pills
        const card_specs = [_][2]f32{ .{ 16, 136 }, .{ 150, 286 }, .{ 300, 420 }, .{ 434, 540 } };
        for (card_specs, 0..) |yr, idx| {
            const card = try doc.createNode(.{
                .parent = chrome.inspector,
                .space = .editor_chrome,
                .kind = .frame,
                .constraint = .{
                    .anchor_min = .{ 0, 0 },
                    .anchor_max = .{ 1, 0 },
                    .offset_min = .{ 14, yr[0] },
                    .offset_max = .{ -14, yr[1] },
                    .z_order = 105,
                },
                .style = theme.Theme.card,
            });

            // Header bar indicator inside each card
            _ = try doc.createNode(.{
                .parent = card,
                .space = .editor_chrome,
                .kind = .frame,
                .constraint = .{ .offset_min = .{ 14, 14 }, .offset_max = .{ 96, 22 }, .z_order = 108 },
                .style = .{
                    .fill_rgba = .{ 0.85, 0.87, 0.92, 0.72 },
                    .border_rgba = .{ 0, 0, 0, 0 },
                    .shadow_rgba = .{ 0, 0, 0, 0 },
                    .radius = .{ 4, 4, 4, 4 },
                    .border_width = 0,
                    .shadow_blur = 0,
                },
            });

            if (idx == 0) {
                // Slider tracks + active blue fill + white Apple thumb
                const rows = [_][2]f32{ .{ 42, 0.72 }, .{ 72, 0.45 }, .{ 100, 0.86 } };
                for (rows) |r| {
                    const track = try doc.createNode(.{
                        .parent = card,
                        .space = .editor_chrome,
                        .kind = .frame,
                        .constraint = .{
                            .anchor_min = .{ 0, 0 },
                            .anchor_max = .{ 1, 0 },
                            .offset_min = .{ 14, r[0] },
                            .offset_max = .{ -14, r[0] + 6 },
                            .z_order = 108,
                        },
                        .style = .{
                            .fill_rgba = .{ 1, 1, 1, 0.10 },
                            .border_rgba = .{ 0, 0, 0, 0 },
                            .shadow_rgba = .{ 0, 0, 0, 0 },
                            .radius = .{ 3, 3, 3, 3 },
                            .border_width = 0,
                            .shadow_blur = 0,
                        },
                    });
                    _ = try doc.createNode(.{
                        .parent = track,
                        .space = .editor_chrome,
                        .kind = .frame,
                        .constraint = .{
                            .anchor_min = .{ 0, 0 },
                            .anchor_max = .{ r[1], 1 },
                            .offset_min = .{ 0, 0 },
                            .offset_max = .{ 0, 0 },
                            .z_order = 109,
                        },
                        .style = .{
                            .fill_rgba = .{ 0.18, 0.56, 0.99, 0.95 },
                            .border_rgba = .{ 0, 0, 0, 0 },
                            .shadow_rgba = .{ 0, 0, 0, 0 },
                            .radius = .{ 3, 3, 3, 3 },
                            .border_width = 0,
                            .shadow_blur = 0,
                        },
                    });
                }
            } else if (idx == 1) {
                // Color token swatches (Apple system palette + shadcn neutrals)
                const swatches = [_][4]f32{
                    .{ 0.14, 0.52, 0.98, 1.0 },
                    .{ 0.20, 0.78, 0.52, 1.0 },
                    .{ 0.98, 0.62, 0.18, 1.0 },
                    .{ 0.94, 0.28, 0.38, 1.0 },
                    .{ 0.68, 0.42, 0.98, 1.0 },
                    .{ 0.94, 0.95, 0.97, 1.0 },
                };
                for (swatches, 0..) |col, si| {
                    const sx: f32 = 14.0 + @as(f32, @floatFromInt(si)) * 38.0;
                    _ = try doc.createNode(.{
                        .parent = card,
                        .space = .editor_chrome,
                        .kind = .frame,
                        .constraint = .{ .offset_min = .{ sx, 44 }, .offset_max = .{ sx + 30, 74 }, .z_order = 109 },
                        .style = .{
                            .fill_rgba = col,
                            .border_rgba = .{ 1, 1, 1, 0.24 },
                            .shadow_rgba = .{ 0, 0, 0, 0.25 },
                            .radius = .{ 8, 8, 8, 8 },
                            .border_width = 1.0,
                            .shadow_blur = 6.0,
                            .shadow_offset_y = 2.0,
                        },
                    });
                }
                // Toggle pill row
                _ = try doc.createNode(.{
                    .parent = card,
                    .space = .editor_chrome,
                    .kind = .frame,
                    .constraint = .{ .offset_min = .{ 14, 92 }, .offset_max = .{ 244, 120 }, .z_order = 109 },
                    .style = theme.Theme.accent_pill,
                });
            } else if (idx == 2) {
                // State Machine state chips: Idle / Hover / Pressed
                const states = [_][2]f32{ .{ 14, 78 }, .{ 88, 160 }, .{ 170, 244 } };
                for (states, 0..) |sr, si| {
                    _ = try doc.createNode(.{
                        .parent = card,
                        .space = .editor_chrome,
                        .kind = .frame,
                        .constraint = .{ .offset_min = .{ sr[0], 46 }, .offset_max = .{ sr[1], 78 }, .z_order = 109 },
                        .style = if (si == 1) theme.Theme.accent_pill else theme.Theme.card,
                    });
                }
            }
        }

        // 3. Bottom Keyframe Timeline tracks & keyframe nodes
        const track_colors = [_][4]f32{
            .{ 0.18, 0.56, 0.99, 0.85 },
            .{ 0.22, 0.80, 0.54, 0.85 },
            .{ 0.96, 0.64, 0.20, 0.85 },
        };
        for (track_colors, 0..) |tc, ti| {
            const ty: f32 = 42.0 + @as(f32, @floatFromInt(ti)) * 38.0;
            const row = try doc.createNode(.{
                .parent = chrome.timeline,
                .space = .editor_chrome,
                .kind = .frame,
                .constraint = .{
                    .anchor_min = .{ 0, 0 },
                    .anchor_max = .{ 1, 0 },
                    .offset_min = .{ 18, ty },
                    .offset_max = .{ -18, ty + 26 },
                    .z_order = 105,
                },
                .style = .{
                    .fill_rgba = .{ 1, 1, 1, 0.04 },
                    .border_rgba = .{ 1, 1, 1, 0.07 },
                    .shadow_rgba = .{ 0, 0, 0, 0 },
                    .radius = .{ 6, 6, 6, 6 },
                    .border_width = 1.0,
                    .shadow_blur = 0,
                },
            });
            const start_x: f32 = 180.0 + @as(f32, @floatFromInt(ti)) * 90.0;
            _ = try doc.createNode(.{
                .parent = row,
                .space = .editor_chrome,
                .kind = .frame,
                .constraint = .{ .offset_min = .{ start_x, 4 }, .offset_max = .{ start_x + 360.0, 22 }, .z_order = 108 },
                .style = .{
                    .fill_rgba = tc,
                    .border_rgba = .{ 1, 1, 1, 0.25 },
                    .shadow_rgba = .{ 0, 0, 0, 0.2 },
                    .radius = .{ 5, 5, 5, 5 },
                    .border_width = 1.0,
                    .shadow_blur = 6.0,
                    .shadow_offset_y = 1.0,
                },
            });
        }
        // Playhead vertical hairline
        _ = try doc.createNode(.{
            .parent = chrome.timeline,
            .space = .editor_chrome,
            .kind = .frame,
            .constraint = .{
                .anchor_min = .{ 0, 0 },
                .anchor_max = .{ 0, 1 },
                .offset_min = .{ 440, 12 },
                .offset_max = .{ 442, -12 },
                .z_order = 112,
            },
            .style = .{
                .fill_rgba = .{ 0.98, 0.30, 0.36, 0.95 },
                .border_rgba = .{ 0, 0, 0, 0 },
                .shadow_rgba = .{ 0.98, 0.30, 0.36, 0.45 },
                .radius = .{ 1, 1, 1, 1 },
                .border_width = 0,
                .shadow_blur = 8.0,
                .shadow_offset_y = 0,
            },
        });

        // 4. Left Floating Infinite Drop-Board Card + NanoSVG/earcut Vector Artwork
        const drop_board_card = try doc.createNode(.{
            .space = .board_component,
            .kind = .frame,
            .flags = .{ .interactive = true, .backdrop_blur = true },
            .constraint = .{ .offset_min = .{ 24, 92 }, .offset_max = .{ 296, 360 }, .z_order = 90 },
            .style = theme.Theme.floating_panel,
        });
        _ = try doc.createNode(.{
            .parent = drop_board_card,
            .space = .board_component,
            .kind = .frame,
            .constraint = .{ .offset_min = .{ 16, 208 }, .offset_max = .{ 256, 250 }, .z_order = 95 },
            .style = theme.Theme.accent_pill,
        });

        // Import an SVG emblem directly via NanoSVG and triangulate via earcut!
        const emblem_svg =
            \\<svg xmlns="http://www.w3.org/2000/svg" width="180" height="160">
            \\  <polygon points="90,14 156,52 156,124 90,156 24,124 24,52" fill="#38bdf8"/>
            \\  <polygon points="90,38 134,64 134,112 90,136 46,112 46,64" fill="#0f172a"/>
            \\  <polygon points="90,56 116,98 64,98" fill="#f8fafc"/>
            \\</svg>
        ;
        const svg_group = try svg_import.importSvgBytes(&doc, scratch, .none, emblem_svg, .{ 68, 114 });
        var child = doc.nodes.get(svg_group).?.first_child;
        while (child.bits != 0) {
            const cn = doc.nodes.get(child).?;
            if (cn.kind == .vector_shape and cn.path.bits != 0) {
                // Offset vertices into screen position of the drop-board card
                for (doc.getCubicSegsMut(cn.path)) |*seg| {
                    seg.p0 = .{ seg.p0[0] + 68, seg.p0[1] + 114 };
                    seg.c1 = .{ seg.c1[0] + 68, seg.c1[1] + 114 };
                    seg.c2 = .{ seg.c2[0] + 68, seg.c2[1] + 114 };
                    seg.p3 = .{ seg.p3[0] + 68, seg.p3[1] + 114 };
                }
                try svg_import.tessellatePath(&doc, scratch, cn.path, 2);
            }
            child = cn.next_sibling;
        }

        doc.solveLayout(vp);
        const instances = try doc.collectVisibleInstances(scratch, vp);

        const inst_bytes = std.mem.sliceAsBytes(instances);
        const inst_buf = try rhi.createBuffer(.{
            .size = @max(inst_bytes.len, @sizeOf(model.UiSdfInstance)),
            .usage = .{ .storage = true, .transfer_dst = true },
            .device_address = true,
            .name = "UI SDF instances",
        });
        errdefer rhi.destroyBuffer(inst_buf) catch {};
        if (inst_bytes.len > 0) try uploadStaticBuffer(inst_buf, inst_bytes);

        const vb_bytes = std.mem.sliceAsBytes(doc.vector_vertices[0..doc.vector_vertex_count]);
        const ib_bytes = std.mem.sliceAsBytes(doc.vector_indices[0..doc.vector_index_count]);
        const vector_vb = try rhi.createBuffer(.{
            .size = @max(vb_bytes.len, @sizeOf(model.VectorVertex)),
            .usage = .{ .storage = true, .transfer_dst = true },
            .device_address = true,
            .name = "UI vector vertices",
        });
        errdefer rhi.destroyBuffer(vector_vb) catch {};
        const vector_ib = try rhi.createBuffer(.{
            .size = @max(ib_bytes.len, @sizeOf(u32)),
            .usage = .{ .index = true, .storage = true, .transfer_dst = true },
            .name = "UI vector indices",
        });
        errdefer rhi.destroyBuffer(vector_ib) catch {};
        if (vb_bytes.len > 0) try uploadStaticBuffer(vector_vb, vb_bytes);
        if (ib_bytes.len > 0) try uploadStaticBuffer(vector_ib, ib_bytes);

        return .{
            .sdf_pipeline = pipelines.get("ui_sdf"),
            .vector_pipeline = pipelines.get("ui_vector"),
            .instance_buffer = inst_buf,
            .instance_count = @intCast(instances.len),
            .vector_vb = vector_vb,
            .vector_ib = vector_ib,
            .vector_vertex_count = @intCast(doc.vector_vertex_count),
            .vector_index_count = @intCast(doc.vector_index_count),
        };
    }

    pub fn hook(self: *const DemoOverlay) renderer.OverlayHook {
        return .{ .ctx = @ptrCast(self), .add = addCallback };
    }

    pub fn retire(self: DemoOverlay) void {
        rhi.destroyBuffer(self.instance_buffer) catch {};
        rhi.destroyBuffer(self.vector_vb) catch {};
        rhi.destroyBuffer(self.vector_ib) catch {};
    }

    fn addCallback(ctx: *const anyopaque, builder: *rg.Builder, extent: rhi.Extent2D, output: rg.Resource) anyerror!void {
        const self: *const DemoOverlay = @ptrCast(@alignCast(ctx));
        const inst_res = try builder.import(.{ .buffer = .{
            .size = @max(@as(u64, self.instance_count) * @sizeOf(model.UiSdfInstance), @sizeOf(model.UiSdfInstance)),
            .usage = .{ .storage = true, .transfer_dst = true },
            .device_address = true,
            .name = "UI SDF instances",
        } }, .{ .buffer = self.instance_buffer }, .after(.transfer_dst));

        const vertices = try builder.import(.{ .buffer = .{
            .size = @max(@as(u64, self.vector_vertex_count), 1) * @sizeOf(model.VectorVertex),
            .usage = .{ .storage = true, .transfer_dst = true },
            .device_address = true,
            .name = "UI vector vertices",
        } }, .{ .buffer = self.vector_vb }, .after(.transfer_dst));
        const indices = try builder.import(.{ .buffer = .{
            .size = @max(@as(u64, self.vector_index_count), 1) * @sizeOf(u32),
            .usage = .{ .index = true, .storage = true, .transfer_dst = true },
            .name = "UI vector indices",
        } }, .{ .buffer = self.vector_ib }, .after(.transfer_dst));

        try render_pass.addUiPassSimple(builder, output, inst_res, .{
            .sdf_pipeline = self.sdf_pipeline,
            .vector_pipeline = self.vector_pipeline,
            .viewport = extent,
            .instance_count = self.instance_count,
            .sampler_index = 0,
            .vector_vertices = vertices,
            .vector_indices = indices,
            .vector_index_count = self.vector_index_count,
        });
    }
};

fn uploadStaticBuffer(buffer: rhi.Buffer, bytes: []const u8) !void {
    var pos: usize = 0;
    while (pos < bytes.len) {
        const finish = @min(bytes.len, pos + rhi.upload_capacity);
        try rhi.beginFrame();
        defer rhi.endFrame();
        var batch = try rhi.UploadBatch.start();
        errdefer batch.cancel();
        try batch.bufferRange(buffer, pos, bytes[pos..finish]);
        _ = try batch.finish();
        pos = finish;
    }
}
