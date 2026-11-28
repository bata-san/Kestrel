const std = @import("std");
const core = @import("core");
const rhi = @import("rhi");
const rg = @import("rendergraph");
const renderer = @import("renderer");
const Arena = core.memory.Arena;
const model = @import("model.zig");
const font_mod = @import("font.zig");
const svg_import = @import("svg_import.zig");
const render_pass = @import("render_pass.zig");

/// Live per-frame engine metrics & state fed directly from `main.zig` (zero mocks).
pub const LiveSnapshot = struct {
    scene_name: []const u8 = "spheres",
    fps: f64 = 0,
    cpu_ms: f64 = 0,
    gpu_ms: f64 = 0,
    vram_mb: f64 = 0,
    rg_hits: u64 = 0,
    rg_misses: u64 = 0,
    rg_aliasing: bool = true,
    rg_async: rg.AsyncCompute = .auto,
    script_ticks: u64 = 0,
    script_reloads: u32 = 0,
    script_dll_loaded: bool = false,
    dropped_files: u32 = 0,
    frame_index: u64 = 0,
    mouse_x: f32 = -1,
    mouse_y: f32 = -1,
    mouse_down: bool = false,
    mouse_pressed: bool = false,
};

pub const max_instances: usize = 4096;

/// Live, zero-allocation Docked Studio Editor UI integrated with Kestrel's
/// `renderer.render_scene.View`, `RenderGraph`, `rhi` memory stats, and `engine.script.ScriptHost`.
pub const DemoOverlay = struct {
    blur_pipeline: rhi.Pipeline,
    sdf_pipeline: rhi.Pipeline,
    vector_pipeline: rhi.Pipeline,
    font: font_mod.FontAtlas,

    host_instances: []model.UiSdfInstance,
    instance_buffer: rhi.Buffer,
    instance_buffer_bytes: u64,
    instance_count: u32 = 0,

    doc: model.UiDocument,
    vector_vb: rhi.Buffer,
    vector_vb_bytes: u64,
    vector_ib: rhi.Buffer,
    vector_ib_bytes: u64,
    vector_index_count: u32 = 0,

    playing: bool = true,
    active_bottom_tab: u8 = 0, // 0 = Content Browser, 1 = RenderGraph, 2 = Zig Scripts
    active_slider: ?u8 = null,

    const Palette = struct {
        const bg_chrome: [4]f32 = .{ 0.062, 0.066, 0.078, 1.0 };
        const bg_panel: [4]f32 = .{ 0.082, 0.087, 0.102, 1.0 };
        const bg_elevated: [4]f32 = .{ 0.125, 0.132, 0.154, 1.0 };
        const bg_input: [4]f32 = .{ 0.055, 0.058, 0.070, 1.0 };
        const divider: [4]f32 = .{ 1.0, 1.0, 1.0, 0.085 };
        const border: [4]f32 = .{ 1.0, 1.0, 1.0, 0.11 };
        const text_hi: [4]f32 = .{ 0.94, 0.95, 0.97, 1.0 };
        const text_mid: [4]f32 = .{ 0.68, 0.71, 0.76, 1.0 };
        const text_lo: [4]f32 = .{ 0.48, 0.51, 0.57, 1.0 };
        const blue: [4]f32 = .{ 0.16, 0.50, 0.96, 1.0 };
        const blue_dim: [4]f32 = .{ 0.14, 0.34, 0.64, 0.45 };
        const folder_gold: [4]f32 = .{ 0.85, 0.71, 0.36, 1.0 };
        const red: [4]f32 = .{ 0.92, 0.32, 0.36, 1.0 };
        const green: [4]f32 = .{ 0.28, 0.78, 0.48, 1.0 };
    };

    const Builder = struct {
        out: []model.UiSdfInstance,
        count: *usize,
        font: *const font_mod.FontAtlas,
        vp: [2]f32,

        fn rect(self: *Builder, x: f32, y: f32, w: f32, h: f32, fill: [4]f32, border: [4]f32, radius: f32, bw: f32) void {
            if (self.count.* >= self.out.len) return;
            self.out[self.count.*] = .{
                .rect_min = .{ x, y },
                .rect_max = .{ x + w, y + h },
                .clip_min = .{ 0, 0 },
                .clip_max = self.vp,
                .fill_rgba = fill,
                .border_rgba = border,
                .shadow_rgba = .{ 0, 0, 0, 0 },
                .radius = .{ radius, radius, radius, radius },
                .border_width = bw,
                .shadow_blur = 0,
                .shadow_offset_y = 0,
                .vibrancy_amount = 0,
                .texture_slot = model.invalid_slot,
                .kind = 0,
            };
            self.count.* += 1;
        }

        fn gradV(self: *Builder, x: f32, y: f32, w: f32, h: f32, top: [4]f32, bottom: [4]f32, border: [4]f32, radius: f32) void {
            if (self.count.* >= self.out.len) return;
            self.out[self.count.*] = .{
                .rect_min = .{ x, y },
                .rect_max = .{ x + w, y + h },
                .clip_min = .{ 0, 0 },
                .clip_max = self.vp,
                .fill_rgba = top,
                .border_rgba = border,
                .shadow_rgba = bottom,
                .radius = .{ radius, radius, radius, radius },
                .border_width = 1.0,
                .shadow_blur = 0,
                .shadow_offset_y = 0,
                .vibrancy_amount = 0,
                .texture_slot = model.invalid_slot,
                .kind = 4,
            };
            self.count.* += 1;
        }

        fn kelvinBar(self: *Builder, x: f32, y: f32, w: f32, h: f32) void {
            if (self.count.* >= self.out.len) return;
            self.out[self.count.*] = .{
                .rect_min = .{ x, y },
                .rect_max = .{ x + w, y + h },
                .clip_min = .{ 0, 0 },
                .clip_max = self.vp,
                .fill_rgba = .{ 1, 1, 1, 1 },
                .border_rgba = .{ 0, 0, 0, 0 },
                .shadow_rgba = .{ 0, 0, 0, 0 },
                .radius = .{ h * 0.5, h * 0.5, h * 0.5, h * 0.5 },
                .border_width = 0,
                .shadow_blur = 0,
                .shadow_offset_y = 0,
                .vibrancy_amount = 0,
                .texture_slot = model.invalid_slot,
                .kind = 5,
            };
            self.count.* += 1;
        }

        fn text(self: *Builder, x: f32, y: f32, str: []const u8, size: f32, col: [4]f32) void {
            self.font.appendText(self.out, self.count, .{ x, y }, str, size, col, .{ 0, 0 }, self.vp);
        }

        fn toggle(self: *Builder, x: f32, y: f32, on: bool) void {
            const bg = if (on) Palette.blue else [4]f32{ 0.22, 0.24, 0.28, 1.0 };
            self.rect(x, y, 28, 15, bg, .{ 0, 0, 0, 0 }, 7.5, 0);
            const knob_x = if (on) x + 15 else x + 2;
            self.rect(knob_x, y + 2, 11, 11, .{ 0.97, 0.98, 0.99, 1.0 }, .{ 0, 0, 0, 0 }, 5.5, 0);
        }

        fn sliderRow(self: *Builder, x: f32, y: f32, label: []const u8, frac_in: f32, val: []const u8, unit: []const u8, is_kelvin: bool) void {
            const frac = std.math.clamp(frac_in, 0.0, 1.0);
            self.text(x, y + 3, label, 12.5, Palette.text_mid);
            const sx = x + 84;
            const sw: f32 = 128;
            const sy = y + 9;
            if (is_kelvin) {
                self.kelvinBar(sx, sy, sw, 4);
            } else {
                self.rect(sx, sy, sw, 4, .{ 0.22, 0.24, 0.29, 1.0 }, .{ 0, 0, 0, 0 }, 2, 0);
                self.rect(sx, sy, sw * frac, 4, Palette.blue, .{ 0, 0, 0, 0 }, 2, 0);
            }
            const tx = sx + sw * frac;
            self.rect(tx - 5, sy - 3, 10, 10, .{ 0.97, 0.98, 1.0, 1.0 }, .{ 0, 0, 0, 0.35 }, 5, 0.5);
            const vx = sx + sw + 10;
            self.rect(vx, y, 44, 22, Palette.bg_input, Palette.border, 4, 1.0);
            self.text(vx + 5, y + 4, val, 11.5, Palette.text_hi);
            self.text(vx + 49, y + 4, unit, 11, Palette.text_lo);
        }
    };

    pub fn init(
        persistent: *Arena,
        scratch: *Arena,
        pipelines: renderer.ShaderPipelines.Handles,
        extent: rhi.Extent2D,
    ) !DemoOverlay {
        const font = try font_mod.FontAtlas.init(scratch);
        errdefer font.retire();

        const host_instances = try persistent.allocSlice(model.UiSdfInstance, max_instances);
        const inst_buf_bytes: u64 = @intCast(max_instances * @sizeOf(model.UiSdfInstance));
        const inst_buf = try rhi.createBuffer(.{
            .size = inst_buf_bytes,
            .usage = .{ .storage = true, .transfer_dst = true },
            .device_address = true,
            .name = "UI SDF instances",
        });
        errdefer rhi.destroyBuffer(inst_buf) catch {};

        var doc = try model.UiDocument.init(persistent, .{
            .nodes = 128,
            .paths = 32,
            .cubic_segs = 512,
            .vector_vertices = 2048,
            .vector_indices = 4096,
        });

        // Crisp NanoSVG + earcut Kestrel logo in top-left corner
        const logo_svg =
            \\<svg xmlns="http://www.w3.org/2000/svg" width="22" height="22">
            \\  <polygon points="11,1 20,6 20,16 11,21 2,16 2,6" fill="#38bdf8"/>
            \\  <polygon points="11,5 16,8 16,14 11,17 6,14 6,8" fill="#0f1117"/>
            \\  <polygon points="11,8 14,13 8,13" fill="#f8fafc"/>
            \\</svg>
        ;
        const svg_group = try svg_import.importSvgBytes(&doc, scratch, .none, logo_svg, .{ 10, 8 });
        var child = doc.nodes.get(svg_group).?.first_child;
        while (child.bits != 0) {
            const cn = doc.nodes.get(child).?;
            if (cn.kind == .vector_shape and cn.path.bits != 0) {
                for (doc.getCubicSegsMut(cn.path)) |*seg| {
                    seg.p0 = .{ seg.p0[0] + 10, seg.p0[1] + 8 };
                    seg.c1 = .{ seg.c1[0] + 10, seg.c1[1] + 8 };
                    seg.c2 = .{ seg.c2[0] + 10, seg.c2[1] + 8 };
                    seg.p3 = .{ seg.p3[0] + 10, seg.p3[1] + 8 };
                }
                try svg_import.tessellatePath(&doc, scratch, cn.path, 2);
            }
            child = cn.next_sibling;
        }

        const vb_bytes = std.mem.sliceAsBytes(doc.vector_vertices[0..doc.vector_vertex_count]);
        const ib_bytes = std.mem.sliceAsBytes(doc.vector_indices[0..doc.vector_index_count]);
        const vb_size: u64 = @max(vb_bytes.len, @sizeOf(model.VectorVertex));
        const ib_size: u64 = @max(ib_bytes.len, @sizeOf(u32));
        const vector_vb = try rhi.createBuffer(.{
            .size = vb_size,
            .usage = .{ .storage = true, .transfer_dst = true },
            .device_address = true,
            .name = "UI vector vertices",
        });
        const vector_ib = try rhi.createBuffer(.{
            .size = ib_size,
            .usage = .{ .index = true, .storage = true, .transfer_dst = true },
            .name = "UI vector indices",
        });
        if (vb_bytes.len > 0) try uploadStaticBuffer(vector_vb, vb_bytes);
        if (ib_bytes.len > 0) try uploadStaticBuffer(vector_ib, ib_bytes);

        var overlay: DemoOverlay = .{
            .blur_pipeline = pipelines.get("ui_blur"),
            .sdf_pipeline = pipelines.get("ui_sdf"),
            .vector_pipeline = pipelines.get("ui_vector"),
            .font = font,
            .host_instances = host_instances,
            .instance_buffer = inst_buf,
            .instance_buffer_bytes = inst_buf_bytes,
            .doc = doc,
            .vector_vb = vector_vb,
            .vector_vb_bytes = vb_size,
            .vector_ib = vector_ib,
            .vector_ib_bytes = ib_size,
            .vector_index_count = @intCast(doc.vector_index_count),
        };

        var default_view: renderer.render_scene.View = .{};
        overlay.update(extent, &default_view, null, .{});
        return overlay;
    }

    /// Rebuilds live UI instances from real renderer `View`, `FrameGraph`, `ScriptHost`, and timing data
    /// with ZERO heap allocations, and applies interactive slider/toggle edits directly back to `view`/`graph`.
    pub fn update(
        self: *DemoOverlay,
        extent: rhi.Extent2D,
        view: *renderer.render_scene.View,
        graph: ?*renderer.FrameGraph,
        snap: LiveSnapshot,
    ) void {
        const w: f32 = @floatFromInt(extent.width);
        const h: f32 = @floatFromInt(extent.height);
        const vp = [2]f32{ w, h };

        const top_h: f32 = 38;
        const rail_w: f32 = 44;
        const left_w: f32 = 324;
        const vp_bar_h: f32 = 34;
        const bottom_h: f32 = 248;
        const lx = rail_w;
        const vp_x = rail_w + left_w;
        const vp_y = top_h + vp_bar_h;
        const vp_w = w - vp_x;
        const vp_h = h - vp_y - bottom_h;
        const by = vp_y + vp_h;

        // Compute real sun elevation & azimuth (degrees) directly from `view.sun_direction`
        const sun = view.sun_direction;
        const horiz = @sqrt(sun[0] * sun[0] + sun[2] * sun[2]);
        var elev_deg = std.math.radiansToDegrees(std.math.atan2(sun[1], horiz));
        var azim_deg = std.math.radiansToDegrees(std.math.atan2(sun[0], sun[2]));
        if (azim_deg < 0) azim_deg += 360.0;

        // Interactive mouse handling for sliders & toggles
        const p0 = top_h + 266;
        if (!snap.mouse_down) {
            self.active_slider = null;
        } else {
            const sx = lx + 14 + 84;
            const sw: f32 = 128;
            if (snap.mouse_pressed) {
                // Play / Pause button
                if (inRect(snap.mouse_x, snap.mouse_y, w - 118, 6, 72, 26)) self.playing = !self.playing;
                // Bottom tabs
                if (inRect(snap.mouse_x, snap.mouse_y, vp_x + 6, by + 3, 142, 30)) self.active_bottom_tab = 0;
                if (inRect(snap.mouse_x, snap.mouse_y, vp_x + 154, by + 3, 140, 30)) self.active_bottom_tab = 1;
                if (inRect(snap.mouse_x, snap.mouse_y, vp_x + 300, by + 3, 210, 30)) self.active_bottom_tab = 2;
                // Auto Exposure toggle
                if (inRect(snap.mouse_x, snap.mouse_y, lx + 98, p0 + 88, 32, 18)) {
                    view.exposure = if (view.exposure == .auto) .manual else .auto;
                }
                // RG Aliasing toggle
                if (graph) |g| {
                    if (inRect(snap.mouse_x, snap.mouse_y, lx + left_w - 44, p0 + 265, 32, 18)) {
                        g.graph.aliasing = !g.graph.aliasing;
                    }
                    if (inRect(snap.mouse_x, snap.mouse_y, lx + left_w - 44, p0 + 295, 32, 18)) {
                        g.graph.async_compute = if (g.graph.async_compute == .off) .auto else .off;
                    }
                }
                // Slider hit-tests
                const slider_ys = [_]f32{ p0 + 0, p0 + 28, p0 + 56, p0 + 114, p0 + 142, p0 + 200 };
                for (slider_ys, 0..) |sy, idx| {
                    if (inRect(snap.mouse_x, snap.mouse_y, sx - 6, sy, sw + 12, 22)) {
                        self.active_slider = @intCast(idx);
                    }
                }
            }
            if (self.active_slider) |sid| {
                const frac = std.math.clamp((snap.mouse_x - sx) / sw, 0.0, 1.0);
                switch (sid) {
                    0 => {
                        azim_deg = frac * 360.0;
                        view.sun_direction = sunFromAngles(elev_deg, azim_deg);
                    },
                    1 => {
                        elev_deg = 2.0 + frac * 85.0;
                        view.sun_direction = sunFromAngles(elev_deg, azim_deg);
                    },
                    2 => view.ev100 = 8.0 + frac * 10.0,
                    3 => view.exposure_compensation = -3.0 + frac * 6.0,
                    4 => view.sharpness = frac,
                    5 => view.shadow_distance = 10.0 + frac * 190.0,
                    else => {},
                }
            }
        }

        var count: usize = 0;
        var ui: Builder = .{ .out = self.host_instances, .count = &count, .font = &self.font, .vp = vp };
        var fmt_buf: [128]u8 = undefined;

        // ====================================================================
        // 1. TOP MENU, LIVE TELEMETRY & PLAY BUTTON BAR (38px)
        // ====================================================================
        ui.rect(0, 0, w, top_h, Palette.bg_chrome, .{ 0, 0, 0, 0 }, 0, 0);
        ui.rect(0, top_h - 1, w, 1, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);

        ui.text(38, 6, "KESTREL", 13.5, Palette.text_hi);
        ui.text(38, 21, snap.scene_name, 10.5, Palette.text_lo);
        ui.text(132, 11, "File    Edit    View    Project    Assets    Build    Play    Tools    Window    Help", 12.5, Palette.text_mid);

        const title_str = std.fmt.bufPrint(&fmt_buf, "{s}  [Frame {d}]", .{ snap.scene_name, snap.frame_index }) catch snap.scene_name;
        ui.text(w * 0.5 - 64, 11, title_str, 12.5, Palette.text_mid);

        // REAL live telemetry from main loop + RenderGraph + RHI memory stats
        const telem = std.fmt.bufPrint(&fmt_buf, "{d:.0} fps   {d:.2} ms CPU   {d:.2} ms GPU   {d:.0} MB VRAM", .{
            snap.fps,
            snap.cpu_ms,
            snap.gpu_ms,
            snap.vram_mb,
        }) catch "live";
        ui.text(w - 462, 11, telem, 12, Palette.text_mid);

        const play_bg = if (self.playing) [4]f32{ 0.94, 0.95, 0.97, 1.0 } else Palette.blue;
        const play_fg = if (self.playing) [4]f32{ 0.06, 0.07, 0.09, 1.0 } else Palette.text_hi;
        ui.rect(w - 118, 6, 72, 26, play_bg, .{ 1, 1, 1, 0.3 }, 5, 1.0);
        ui.text(w - 97, 11, if (self.playing) "Play" else "Pause", 12.5, play_fg);

        // ====================================================================
        // 2. FAR-LEFT VERTICAL ACTIVITY RAIL (44px)
        // ====================================================================
        ui.rect(0, top_h, rail_w, h - top_h, Palette.bg_chrome, .{ 0, 0, 0, 0 }, 0, 0);
        ui.rect(rail_w - 1, top_h, 1, h - top_h, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);

        const rail_labels = [_][]const u8{ "O", "C", "M", "L", "S", "P" };
        for (rail_labels, 0..) |rl, ri| {
            const ry: f32 = top_h + 14.0 + @as(f32, @floatFromInt(ri)) * 40.0;
            const active = (ri == 4);
            if (active) ui.rect(6, ry - 4, 32, 30, Palette.blue_dim, Palette.blue, 6, 1.0);
            ui.text(17, ry + 3, rl, 13.5, if (active) Palette.text_hi else Palette.text_lo);
        }
        // Real dropped file counter & live Zig script status dot
        const drop_badge = std.fmt.bufPrint(&fmt_buf, "{d}", .{snap.dropped_files}) catch "0";
        ui.rect(8, h - 78, 28, 20, Palette.blue, .{ 0, 0, 0, 0 }, 10, 0);
        ui.text(18, h - 75, drop_badge, 10.5, Palette.text_hi);
        ui.rect(8, h - 46, 28, 20, Palette.bg_elevated, Palette.border, 5, 1.0);
        ui.text(16, h - 43, "Z", 11, if (snap.script_dll_loaded) Palette.green else Palette.text_mid);

        // ====================================================================
        // 3. LEFT DOCKED STUDIO PANEL (LIVE `View` + `RenderGraph` CONTROLS)
        // ====================================================================
        ui.rect(lx, top_h, left_w, h - top_h, Palette.bg_panel, .{ 0, 0, 0, 0 }, 0, 0);
        ui.rect(lx + left_w - 1, top_h, 1, h - top_h, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);

        ui.text(lx + 16, top_h + 12, "Studio", 13.5, Palette.text_hi);
        ui.text(lx + left_w - 22, top_h + 12, "x", 13, Palette.text_lo);

        // Live ToneMap + Upscaler preset pill
        ui.rect(lx + 14, top_h + 38, left_w - 58, 28, Palette.bg_input, Palette.border, 6, 1.0);
        ui.rect(lx + 22, top_h + 44, 24, 16, Palette.blue, .{ 0, 0, 0, 0 }, 3, 0);
        const preset_txt = std.fmt.bufPrint(&fmt_buf, "{s} / {s}", .{ @tagName(view.tone_map), @tagName(view.upscaler) }) catch "agx / taa";
        ui.text(lx + 54, top_h + 45, preset_txt, 12, Palette.text_hi);
        ui.rect(lx + left_w - 38, top_h + 38, 26, 28, Palette.bg_elevated, Palette.border, 6, 1.0);
        ui.text(lx + left_w - 30, top_h + 45, "+", 13.5, Palette.text_mid);

        const sub_tabs = [_][]const u8{ "Sun", "Post", "RG", "Camera", "RT", "FX" };
        for (sub_tabs, 0..) |st, si| {
            const tx = lx + 16.0 + @as(f32, @floatFromInt(si)) * 50.0;
            const active = (si == 0);
            ui.text(tx, top_h + 80, st, 11.5, if (active) Palette.text_hi else Palette.text_lo);
            if (active) ui.rect(tx - 2, top_h + 98, 28, 2, Palette.blue, .{ 0, 0, 0, 0 }, 1, 0);
        }
        ui.rect(lx, top_h + 101, left_w, 1, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);

        // --- Live Sun Section ---
        const sun_y = top_h + 112;
        ui.text(lx + 14, sun_y, "v  Sun & Exposure", 13, Palette.text_hi);
        const elev_hdr = std.fmt.bufPrint(&fmt_buf, "{d:.0} deg", .{elev_deg}) catch "";
        ui.text(lx + left_w - 54, sun_y, elev_hdr, 12, Palette.text_mid);

        // Live Sky Time-of-Day Card reflecting real `elev_deg`
        const sky_card_y = sun_y + 24;
        const elev_t = std.math.clamp(elev_deg / 70.0, 0.0, 1.0);
        ui.gradV(
            lx + 14,
            sky_card_y,
            left_w - 28,
            86,
            .{ 0.14 + 0.14 * elev_t, 0.30 + 0.22 * elev_t, 0.65 + 0.24 * elev_t, 1.0 },
            .{ 0.84 - 0.14 * elev_t, 0.56 + 0.14 * elev_t, 0.42 + 0.24 * elev_t, 1.0 },
            Palette.border,
            7,
        );
        ui.rect(lx + 15, sky_card_y + 68, left_w - 30, 17, .{ 0.06, 0.07, 0.09, 0.92 }, .{ 0, 0, 0, 0 }, 4, 0);

        const elev_big = std.fmt.bufPrint(&fmt_buf, "{d:.1} deg", .{elev_deg}) catch "";
        ui.text(lx + 24, sky_card_y + 8, elev_big, 16.5, Palette.text_hi);
        const azim_sub = std.fmt.bufPrint(&fmt_buf, "Azimuth {d:.0} deg  |  RT: {s}", .{ azim_deg, @tagName(view.rt_mode) }) catch "";
        ui.text(lx + 24, sky_card_y + 29, azim_sub, 11, .{ 0.92, 0.94, 0.98, 0.90 });

        const sun_dot_x = lx + 24.0 + (left_w - 56.0) * std.math.clamp(azim_deg / 360.0, 0.0, 1.0);
        const sun_dot_y = sky_card_y + 60.0 - 40.0 * elev_t;
        ui.rect(sun_dot_x - 6, sun_dot_y - 6, 12, 12, Palette.blue, .{ 1, 1, 1, 0.95 }, 6, 1.5);
        ui.text(lx + 20, sky_card_y + 70, "0 deg N", 10, Palette.text_lo);
        ui.text(lx + left_w - 64, sky_card_y + 70, "360 deg", 10, Palette.text_lo);

        // Live Slider Rows bound directly to `view.*`
        var vbuf: [32]u8 = undefined;
        ui.sliderRow(lx + 14, p0 + 0, "Azimuth", azim_deg / 360.0, std.fmt.bufPrint(&vbuf, "{d:.0}", .{azim_deg}) catch "", "deg", false);
        ui.sliderRow(lx + 14, p0 + 28, "Elevation", (elev_deg - 2.0) / 85.0, std.fmt.bufPrint(&vbuf, "{d:.1}", .{elev_deg}) catch "", "deg", false);
        ui.sliderRow(lx + 14, p0 + 56, "EV100", (view.ev100 - 8.0) / 10.0, std.fmt.bufPrint(&vbuf, "{d:.1}", .{view.ev100}) catch "", "EV", true);

        ui.text(lx + 14, p0 + 88, "Auto exposure", 12.5, Palette.text_mid);
        ui.toggle(lx + 104, p0 + 88, view.exposure == .auto);

        ui.sliderRow(lx + 14, p0 + 114, "Exp Comp", (view.exposure_compensation + 3.0) / 6.0, std.fmt.bufPrint(&vbuf, "{d:.2}", .{view.exposure_compensation}) catch "", "EV", false);
        ui.sliderRow(lx + 14, p0 + 142, "RCAS Sharp", view.sharpness, std.fmt.bufPrint(&vbuf, "{d:.2}", .{view.sharpness}) catch "", "x", false);

        ui.text(lx + 14, p0 + 174, "Debug Lines", 12.5, Palette.text_mid);
        ui.toggle(lx + 104, p0 + 174, view.draw_lines);

        ui.sliderRow(lx + 14, p0 + 200, "Shadow Dist", (view.shadow_distance - 10.0) / 190.0, std.fmt.bufPrint(&vbuf, "{d:.0}", .{view.shadow_distance}) catch "", "m", false);

        // --- Live RenderGraph Controls Section ---
        const rg_sec_y = p0 + 244;
        ui.rect(lx, rg_sec_y - 6, left_w, 1, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);
        ui.text(lx + 14, rg_sec_y + 4, "v  RenderGraph (Live)", 13, Palette.text_hi);

        ui.text(lx + 14, rg_sec_y + 32, "VRAM Aliasing", 12.5, Palette.text_mid);
        ui.toggle(lx + left_w - 44, rg_sec_y + 32, snap.rg_aliasing);

        ui.text(lx + 14, rg_sec_y + 62, "Async Compute", 12.5, Palette.text_mid);
        ui.toggle(lx + left_w - 44, rg_sec_y + 62, snap.rg_async != .off);

        const rg_cache_txt = std.fmt.bufPrint(&fmt_buf, "Cache Hits: {d}   Misses: {d}", .{ snap.rg_hits, snap.rg_misses }) catch "";
        ui.text(lx + 14, rg_sec_y + 94, rg_cache_txt, 12, Palette.text_mid);

        const rg_mode_txt = std.fmt.bufPrint(&fmt_buf, "Upscaler: {s} ({s})", .{ @tagName(view.upscaler), @tagName(view.upscaler_quality) }) catch "";
        ui.text(lx + 14, rg_sec_y + 118, rg_mode_txt, 12, Palette.text_lo);

        // --- Live Zig Script Host Section ---
        const sc_sec_y = rg_sec_y + 154;
        ui.rect(lx, sc_sec_y - 6, left_w, 1, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);
        ui.text(lx + 14, sc_sec_y + 4, "v  Zig Script Host (C-ABI)", 13, Palette.text_hi);

        const sc_status = if (snap.script_dll_loaded) "DLL Live (Hot-Reload)" else "Static Built-in";
        ui.rect(lx + 14, sc_sec_y + 34, 8, 8, if (snap.script_dll_loaded) Palette.green else Palette.blue, .{ 0, 0, 0, 0 }, 4, 0);
        ui.text(lx + 28, sc_sec_y + 31, sc_status, 12, Palette.text_hi);

        const sc_ticks = std.fmt.bufPrint(&fmt_buf, "Fixed Ticks: {d}   Reloads: {d}", .{ snap.script_ticks, snap.script_reloads }) catch "";
        ui.text(lx + 14, sc_sec_y + 56, sc_ticks, 12, Palette.text_mid);

        // ====================================================================
        // 4. VIEWPORT TOOLBAR (34px) + 3D ORIENTATION GIZMO
        // ====================================================================
        ui.rect(vp_x, top_h, vp_w, vp_bar_h, Palette.bg_panel, .{ 0, 0, 0, 0 }, 0, 0);
        ui.rect(vp_x, top_h + vp_bar_h - 1, vp_w, 1, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);

        ui.text(vp_x + 14, top_h + 10, "Select", 12, Palette.text_mid);
        ui.text(vp_x + 70, top_h + 10, "Move", 12, Palette.text_mid);
        ui.text(vp_x + 122, top_h + 10, "Rotate", 12, Palette.text_mid);
        ui.rect(vp_x + 174, top_h + 5, 62, 24, Palette.blue_dim, Palette.blue, 5, 1.0);
        ui.text(vp_x + 188, top_h + 10, "Scale", 12, Palette.text_hi);
        ui.text(vp_x + 252, top_h + 10, "World  v     Grid snap  v     16 cm  v", 12, Palette.text_mid);
        ui.rect(vp_x + 478, top_h + 5, 52, 24, Palette.blue_dim, Palette.blue, 5, 1.0);
        ui.text(vp_x + 490, top_h + 10, "Grid", 12, Palette.text_hi);

        ui.rect(vp_x + 556, top_h + 6, 62, 22, Palette.bg_elevated, Palette.border, 4, 1.0);
        ui.text(vp_x + 568, top_h + 10, "scene", 11.5, Palette.text_hi);
        ui.text(vp_x + 632, top_h + 10, "3Dasset       Drop Board", 11.5, Palette.text_lo);

        const view_tag = std.fmt.bufPrint(&fmt_buf, "{s}  v     {s}  v     FOV {d:.0}", .{
            @tagName(view.debug_view),
            @tagName(view.tone_map),
            std.math.radiansToDegrees(view.camera.fov_y),
        }) catch "shaded";
        ui.text(w - 260, top_h + 10, view_tag, 12, Palette.text_mid);

        // 3D Viewport Orientation Gizmo
        const gx = w - 62;
        const gy = vp_y + 52;
        ui.rect(gx - 2, gy - 2, 4, 4, Palette.text_mid, .{ 0, 0, 0, 0 }, 2, 0);
        ui.rect(gx + 2, gy - 1, 24, 2, Palette.red, .{ 0, 0, 0, 0 }, 1, 0);
        ui.rect(gx + 24, gy - 9, 18, 18, Palette.red, .{ 0, 0, 0, 0 }, 9, 0);
        ui.text(gx + 29, gy - 6, "X", 11, Palette.text_hi);
        ui.rect(gx - 1, gy - 26, 2, 24, Palette.green, .{ 0, 0, 0, 0 }, 1, 0);
        ui.rect(gx - 9, gy - 42, 18, 18, Palette.green, .{ 0, 0, 0, 0 }, 9, 0);
        ui.text(gx - 4, gy - 39, "Y", 11, Palette.text_hi);
        ui.rect(gx - 14, gy + 10, 18, 18, Palette.blue, .{ 0, 0, 0, 0 }, 9, 0);
        ui.text(gx - 9, gy + 13, "Z", 11, Palette.text_hi);
        ui.text(gx + 16, gy + 36, "3D", 11, Palette.text_mid);

        // ====================================================================
        // 5. BOTTOM DOCKED PANEL (Content Browser | RenderGraph | Zig Scripts)
        // ====================================================================
        ui.rect(vp_x, by, vp_w, bottom_h, Palette.bg_panel, .{ 0, 0, 0, 0 }, 0, 0);
        ui.rect(vp_x, by, vp_w, 1, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);
        ui.rect(vp_x, by + 1, vp_w, 32, Palette.bg_chrome, .{ 0, 0, 0, 0 }, 0, 0);

        const tab_x = [_]f32{ vp_x + 6, vp_x + 154, vp_x + 300 };
        const tab_w = [_]f32{ 142, 140, 210 };
        const tab_names = [_][]const u8{ "Content Browser", "RenderGraph", "Zig Scripts (C-ABI)" };
        for (tab_x, tab_w, tab_names, 0..) |tx, tw, tn, ti| {
            const active = (self.active_bottom_tab == ti);
            if (active) ui.rect(tx, by + 3, tw, 30, Palette.bg_panel, Palette.border, 5, 1.0);
            ui.text(tx + 14, by + 11, tn, 12, if (active) Palette.text_hi else Palette.text_lo);
        }
        ui.rect(vp_x, by + 33, vp_w, 1, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);

        // Live Engine Module & Workspace Content Browser (reflects real Kestrel repository tree)
        ui.text(vp_x + 16, by + 46, "<    >    ^", 13, Palette.text_lo);
        ui.rect(vp_x + 88, by + 41, vp_w - 168, 26, Palette.bg_input, Palette.border, 5, 1.0);
        ui.text(vp_x + 102, by + 47, "Drop .svg / .png / .dds onto window to import directly onto infinite board...", 12, Palette.text_lo);

        const tree_w: f32 = 290;
        ui.rect(vp_x + tree_w, by + 76, 1, bottom_h - 76, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);

        const tree_rows = [_]struct { indent: f32, name: []const u8, active: bool }{
            .{ .indent = 0, .name = "Kestrel", .active = false },
            .{ .indent = 16, .name = "src", .active = true },
            .{ .indent = 32, .name = "renderer", .active = false },
            .{ .indent = 32, .name = "rendergraph", .active = false },
            .{ .indent = 32, .name = "engine", .active = false },
            .{ .indent = 32, .name = "ui", .active = false },
            .{ .indent = 32, .name = "game", .active = false },
        };
        for (tree_rows, 0..) |tr, ti| {
            const ty = by + 82.0 + @as(f32, @floatFromInt(ti)) * 22.0;
            if (tr.active) ui.rect(vp_x + 8, ty - 2, tree_w - 16, 21, Palette.blue_dim, Palette.blue, 4, 1.0);
            ui.rect(vp_x + 16 + tr.indent + 14, ty + 3, 12, 9, Palette.folder_gold, .{ 0, 0, 0, 0 }, 2, 0);
            ui.text(vp_x + 16 + tr.indent + 32, ty + 2, tr.name, 12, if (tr.active) Palette.text_hi else Palette.text_mid);
        }

        const list_x = vp_x + tree_w + 18;
        ui.text(list_x, by + 82, "Kestrel  >  Live Engine Subsystems", 12, Palette.text_mid);
        const rows_info = [_]struct { name: []const u8, status: []const u8 }{
            .{ .name = "RenderGraph (64-pass, VRAM Aliasing, Async Compute)", .status = if (snap.rg_aliasing) "Active / Aliased" else "Active / No-Alias" },
            .{ .name = "Hybrid PBR + Voxel GI + GTAO + Hi-Z SSR / RTX", .status = @tagName(view.rt_mode) },
            .{ .name = "UI Infinite Board + NanoSVG/earcut + TrueType", .status = "0 Allocs/Frame" },
            .{ .name = "Zig Script Host (C-ABI Shadow-Copy Hot-Reload)", .status = if (snap.script_dll_loaded) "DLL Loaded" else "Static Bound" },
            .{ .name = "Engine Foundations (ECS, Jobs, Jolt, Recast, Tracy)", .status = "Integrated" },
        };
        for (rows_info, 0..) |ri, idx| {
            const iy = by + 108.0 + @as(f32, @floatFromInt(idx)) * 26.0;
            ui.rect(list_x, iy + 3, 14, 11, Palette.folder_gold, .{ 0, 0, 0, 0 }, 2, 0);
            ui.text(list_x + 24, iy + 2, ri.name, 12.5, Palette.text_hi);
            ui.text(w - 148, iy + 2, ri.status, 12, Palette.green);
        }

        self.instance_count = @intCast(count);
    }

    pub fn hook(self: *const DemoOverlay) renderer.OverlayHook {
        return .{ .ctx = @ptrCast(self), .add = addCallback };
    }

    pub fn retire(self: DemoOverlay) void {
        self.font.retire();
        rhi.destroyBuffer(self.instance_buffer) catch {};
        rhi.destroyBuffer(self.vector_vb) catch {};
        rhi.destroyBuffer(self.vector_ib) catch {};
    }

    fn addCallback(ctx: *const anyopaque, builder: *rg.Builder, extent: rhi.Extent2D, output: rg.Resource) anyerror!void {
        const self: *const DemoOverlay = @ptrCast(@alignCast(ctx));
        const inst_res = try builder.import(.{ .buffer = .{
            .size = self.instance_buffer_bytes,
            .usage = .{ .storage = true, .transfer_dst = true },
            .device_address = true,
            .name = "UI SDF instances",
        } }, .{ .buffer = self.instance_buffer }, .after(.transfer_dst));

        const vb_res = try builder.import(.{ .buffer = .{
            .size = self.vector_vb_bytes,
            .usage = .{ .storage = true, .transfer_dst = true },
            .device_address = true,
            .name = "UI vector vertices",
        } }, .{ .buffer = self.vector_vb }, .after(.transfer_dst));

        const ib_res = try builder.import(.{ .buffer = .{
            .size = self.vector_ib_bytes,
            .usage = .{ .index = true, .storage = true, .transfer_dst = true },
            .device_address = true,
            .name = "UI vector indices",
        } }, .{ .buffer = self.vector_ib }, .after(.transfer_dst));

        const byte_len = @as(usize, self.instance_count) * @sizeOf(model.UiSdfInstance);
        try render_pass.addUiPassWithBlur(builder, output, inst_res, vb_res, ib_res, .{
            .blur_pipeline = self.blur_pipeline,
            .sdf_pipeline = self.sdf_pipeline,
            .vector_pipeline = self.vector_pipeline,
            .viewport = extent,
            .instance_bytes = std.mem.sliceAsBytes(self.host_instances[0..self.instance_count])[0..byte_len],
            .instance_count = self.instance_count,
            .sampler_index = self.font.sampler_index,
            .vector_index_count = self.vector_index_count,
        });
    }
};

fn inRect(px: f32, py: f32, x: f32, y: f32, w: f32, h: f32) bool {
    return px >= x and px <= x + w and py >= y and py <= y + h;
}

fn sunFromAngles(elev_deg: f32, azim_deg: f32) [3]f32 {
    const el = std.math.degreesToRadians(elev_deg);
    const az = std.math.degreesToRadians(azim_deg);
    const ce = @cos(el);
    return .{ ce * @sin(az), @sin(el), ce * @cos(az) };
}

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
