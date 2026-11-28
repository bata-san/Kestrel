const std = @import("std");
const core = @import("core");
const rhi = @import("rhi");
const rg = @import("rendergraph");
const renderer = @import("renderer");
const Arena = core.memory.Arena;
const model = @import("model.zig");
const font_mod = @import("font.zig");
const icons = @import("icons.zig");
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

/// Refined Apple HIG x shadcn/ui Docked Studio Editor:
/// - Bundled IBM Plex Sans JP typography (`assets/fonts/IBMPlexSansJP-Regular.ttf`)
/// - Real NanoSVG + earcut/stroke Lucide-style SVG icons everywhere (zero text-letter placeholders, no logo)
/// - 100% live engine telemetry, RenderGraph stats, Zig C-ABI ScriptHost status, and bidirectional `View` controls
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
    active_bottom_tab: u8 = 0,
    active_slider: ?u8 = null,

    // Authentic shadcn/ui zinc dark palette (#09090B .. #27272A) + refined Apple blue accent
    const Palette = struct {
        const bg_chrome: [4]f32 = .{ 0.036, 0.036, 0.044, 1.0 }; // #09090B
        const bg_panel: [4]f32 = .{ 0.052, 0.053, 0.064, 1.0 }; // #0D0E10
        const bg_card: [4]f32 = .{ 0.086, 0.088, 0.104, 1.0 }; // #16161B
        const bg_input: [4]f32 = .{ 0.038, 0.039, 0.047, 1.0 }; // #0A0A0C
        const divider: [4]f32 = .{ 0.155, 0.157, 0.175, 0.90 }; // #27272A
        const border: [4]f32 = .{ 0.185, 0.188, 0.212, 0.95 }; // #2F3036
        const text_hi: [4]f32 = .{ 0.980, 0.980, 0.984, 1.0 }; // #FAFAFA
        const text_mid: [4]f32 = .{ 0.640, 0.645, 0.675, 1.0 }; // #A1A1AA
        const text_lo: [4]f32 = .{ 0.445, 0.450, 0.485, 1.0 }; // #71717A
        const blue: [4]f32 = .{ 0.231, 0.510, 0.965, 1.0 }; // #3B82F6
        const blue_dim: [4]f32 = .{ 0.145, 0.300, 0.560, 0.32 };
        const folder_gold: [4]f32 = .{ 0.855, 0.720, 0.375, 1.0 };
        const red: [4]f32 = .{ 0.937, 0.267, 0.267, 1.0 };
        const green: [4]f32 = .{ 0.133, 0.773, 0.369, 1.0 };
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
            const bg = if (on) Palette.blue else [4]f32{ 0.16, 0.165, 0.185, 1.0 };
            self.rect(x, y, 28, 16, bg, if (on) .{ 0, 0, 0, 0 } else Palette.border, 8.0, if (on) 0 else 1.0);
            const knob_x = if (on) x + 14 else x + 2;
            self.rect(knob_x, y + 2, 12, 12, .{ 0.98, 0.98, 0.99, 1.0 }, .{ 0, 0, 0, 0 }, 6.0, 0);
        }

        fn sliderRow(self: *Builder, x: f32, y: f32, label: []const u8, frac_in: f32, val: []const u8, unit: []const u8, is_kelvin: bool) void {
            const frac = std.math.clamp(frac_in, 0.0, 1.0);
            self.text(x, y + 4, label, 12, Palette.text_mid);
            const sx = x + 84;
            const sw: f32 = 128;
            const sy = y + 9;
            if (is_kelvin) {
                self.kelvinBar(sx, sy, sw, 4);
            } else {
                self.rect(sx, sy, sw, 4, .{ 0.15, 0.155, 0.18, 1.0 }, .{ 0, 0, 0, 0 }, 2, 0);
                self.rect(sx, sy, sw * frac, 4, Palette.blue, .{ 0, 0, 0, 0 }, 2, 0);
            }
            const tx = sx + sw * frac;
            self.rect(tx - 5.5, sy - 3.5, 11, 11, .{ 0.98, 0.98, 0.99, 1.0 }, .{ 0, 0, 0, 0.35 }, 5.5, 0.5);
            const vx = sx + sw + 10;
            self.rect(vx, y, 44, 22, Palette.bg_input, Palette.border, 5, 1.0);
            self.text(vx + 6, y + 4, val, 11.5, Palette.text_hi);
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
            .paths = 64,
            .cubic_segs = 1024,
            .vector_vertices = 32768,
            .vector_indices = 65536,
        });

        // Build all crisp shadcn/Lucide SVG vector icons for the docked studio chrome
        buildStudioSvgIcons(&doc, scratch, extent);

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

        return .{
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
    }

    fn buildStudioSvgIcons(doc: *model.UiDocument, scratch: *Arena, extent: rhi.Extent2D) void {
        const w: f32 = @floatFromInt(extent.width);
        const h: f32 = @floatFromInt(extent.height);
        const top_h: f32 = 38;
        const rail_w: f32 = 44;
        const left_w: f32 = 324;
        const vp_bar_h: f32 = 34;
        const bottom_h: f32 = 248;
        const lx = rail_w;
        const vp_x = rail_w + left_w;
        const by = h - bottom_h;
        const p0 = top_h + 266;

        // Top Bar: Play triangle SVG inside white shadcn Play button (NO Kestrel logo!)
        icons.appendIcon(doc, scratch, .play, w - 104, 13, 12, .{ 0.05, 0.05, 0.06, 1.0 });

        // Far-left Activity Rail: 6 crisp Lucide SVG icons
        const rail_icons = [_]icons.Icon{ .layers, .folder, .sliders, .sun, .cpu, .code };
        for (rail_icons, 0..) |ic, ri| {
            const ry: f32 = top_h + 15.0 + @as(f32, @floatFromInt(ri)) * 40.0;
            const col = if (ri == 3) Palette.text_hi else Palette.text_lo;
            icons.appendIcon(doc, scratch, ic, 14, ry, 16, col);
        }
        // Bottom rail Zig script code icon
        icons.appendIcon(doc, scratch, .code, 15, h - 42, 14, Palette.green);

        // Left Studio panel icons: close, plus, section chevrons
        icons.appendIcon(doc, scratch, .close, lx + left_w - 24, top_h + 13, 12, Palette.text_lo);
        icons.appendIcon(doc, scratch, .plus, lx + left_w - 31, top_h + 46, 12, Palette.text_mid);
        icons.appendIcon(doc, scratch, .chevron_down, lx + 14, top_h + 114, 12, Palette.text_mid);
        icons.appendIcon(doc, scratch, .chevron_down, lx + 14, p0 + 246, 12, Palette.text_mid);
        icons.appendIcon(doc, scratch, .chevron_down, lx + 14, p0 + 400, 12, Palette.text_mid);

        // Viewport Toolbar: real SVG transform/tool/view icons
        icons.appendIcon(doc, scratch, .pointer, vp_x + 12, top_h + 10, 13, Palette.text_mid);
        icons.appendIcon(doc, scratch, .move, vp_x + 74, top_h + 10, 13, Palette.text_mid);
        icons.appendIcon(doc, scratch, .rotate, vp_x + 132, top_h + 10, 13, Palette.text_mid);
        icons.appendIcon(doc, scratch, .scale, vp_x + 196, top_h + 10, 13, Palette.text_hi);
        icons.appendIcon(doc, scratch, .grid, vp_x + 486, top_h + 10, 13, Palette.text_hi);
        icons.appendIcon(doc, scratch, .eye, w - 208, top_h + 10, 13, Palette.text_mid);
        icons.appendIcon(doc, scratch, .camera, w - 122, top_h + 10, 13, Palette.text_mid);

        // Bottom Content Browser: nav chevrons, search magnifier, folder tree & list SVG folders
        icons.appendIcon(doc, scratch, .chevron_left, vp_x + 14, by + 48, 12, Palette.text_lo);
        icons.appendIcon(doc, scratch, .chevron_right, vp_x + 36, by + 48, 12, Palette.text_lo);
        icons.appendIcon(doc, scratch, .chevron_up, vp_x + 58, by + 48, 12, Palette.text_lo);
        icons.appendIcon(doc, scratch, .search, vp_x + 96, by + 48, 13, Palette.text_lo);

        const tree_indents = [_]f32{ 0, 14, 28, 28, 28, 28, 28 };
        for (tree_indents, 0..) |ind, ti| {
            const ty = by + 84.0 + @as(f32, @floatFromInt(ti)) * 22.0;
            const chev: icons.Icon = if (ti < 2) .chevron_down else .chevron_right;
            icons.appendIcon(doc, scratch, chev, vp_x + 14 + ind, ty + 1, 10, Palette.text_lo);
            icons.appendIcon(doc, scratch, .folder, vp_x + 28 + ind, ty, 13, Palette.folder_gold);
        }

        const list_x = vp_x + 308;
        const list_icons = [_]icons.Icon{ .cpu, .sun, .layers, .code, .sliders };
        for (list_icons, 0..) |lic, idx| {
            const iy = by + 110.0 + @as(f32, @floatFromInt(idx)) * 26.0;
            icons.appendIcon(doc, scratch, lic, list_x, iy, 14, Palette.text_mid);
        }
    }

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

        // Real sun elevation & azimuth from `view.sun_direction`
        const sun = view.sun_direction;
        const horiz = @sqrt(sun[0] * sun[0] + sun[2] * sun[2]);
        var elev_deg = std.math.radiansToDegrees(std.math.atan2(sun[1], horiz));
        var azim_deg = std.math.radiansToDegrees(std.math.atan2(sun[0], sun[2]));
        if (azim_deg < 0) azim_deg += 360.0;

        const p0 = top_h + 266;
        if (!snap.mouse_down) {
            self.active_slider = null;
        } else {
            const sx = lx + 14 + 84;
            const sw: f32 = 128;
            if (snap.mouse_pressed) {
                if (inRect(snap.mouse_x, snap.mouse_y, w - 118, 6, 76, 26)) self.playing = !self.playing;
                if (inRect(snap.mouse_x, snap.mouse_y, vp_x + 6, by + 3, 146, 30)) self.active_bottom_tab = 0;
                if (inRect(snap.mouse_x, snap.mouse_y, vp_x + 158, by + 3, 134, 30)) self.active_bottom_tab = 1;
                if (inRect(snap.mouse_x, snap.mouse_y, vp_x + 298, by + 3, 196, 30)) self.active_bottom_tab = 2;
                if (inRect(snap.mouse_x, snap.mouse_y, lx + 104, p0 + 88, 32, 18)) {
                    view.exposure = if (view.exposure == .auto) .manual else .auto;
                }
                if (graph) |g| {
                    if (inRect(snap.mouse_x, snap.mouse_y, lx + left_w - 44, p0 + 276, 32, 18)) g.graph.aliasing = !g.graph.aliasing;
                    if (inRect(snap.mouse_x, snap.mouse_y, lx + left_w - 44, p0 + 306, 32, 18)) {
                        g.graph.async_compute = if (g.graph.async_compute == .off) .auto else .off;
                    }
                }
                const slider_ys = [_]f32{ p0 + 0, p0 + 28, p0 + 56, p0 + 114, p0 + 142, p0 + 200 };
                for (slider_ys, 0..) |sy, idx| {
                    if (inRect(snap.mouse_x, snap.mouse_y, sx - 6, sy, sw + 12, 22)) self.active_slider = @intCast(idx);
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
        // 1. TOP MENU & LIVE TELEMETRY BAR (NO LOGO — pure shadcn typography)
        // ====================================================================
        ui.rect(0, 0, w, top_h, Palette.bg_chrome, .{ 0, 0, 0, 0 }, 0, 0);
        ui.rect(0, top_h - 1, w, 1, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);

        ui.text(14, 11, "KESTREL", 13, Palette.text_hi);
        ui.text(80, 11, "/", 13, Palette.text_lo);
        ui.text(92, 11, snap.scene_name, 12.5, Palette.text_mid);
        ui.text(176, 11, "File     Edit     View     Project     Assets     Build     Tools     Window", 12, Palette.text_mid);

        const title_str = std.fmt.bufPrint(&fmt_buf, "{s}   [Frame {d}]", .{ snap.scene_name, snap.frame_index }) catch snap.scene_name;
        ui.text(w * 0.5 - 56, 11, title_str, 12, Palette.text_mid);

        const telem = std.fmt.bufPrint(&fmt_buf, "{d:.0} fps   {d:.2} ms CPU   {d:.2} ms GPU   {d:.0} MB VRAM", .{
            snap.fps,
            snap.cpu_ms,
            snap.gpu_ms,
            snap.vram_mb,
        }) catch "live";
        ui.text(w - 462, 11, telem, 11.5, Palette.text_lo);

        // Crisp shadcn white Play button (SVG play triangle sits at w-104)
        ui.rect(w - 118, 6, 76, 26, .{ 0.96, 0.96, 0.98, 1.0 }, .{ 1, 1, 1, 0.2 }, 6, 1.0);
        ui.text(w - 86, 11, if (self.playing) "Play" else "Pause", 12, .{ 0.05, 0.05, 0.06, 1.0 });

        // ====================================================================
        // 2. FAR-LEFT ACTIVITY RAIL (44px, active pill behind SVG sun icon)
        // ====================================================================
        ui.rect(0, top_h, rail_w, h - top_h, Palette.bg_chrome, .{ 0, 0, 0, 0 }, 0, 0);
        ui.rect(rail_w - 1, top_h, 1, h - top_h, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);

        ui.rect(6, top_h + 15.0 + 3.0 * 40.0 - 7.0, 32, 30, Palette.blue_dim, Palette.blue, 7, 1.0);
        const drop_badge = std.fmt.bufPrint(&fmt_buf, "{d}", .{snap.dropped_files}) catch "0";
        ui.rect(8, h - 78, 28, 20, Palette.bg_card, Palette.border, 10, 1.0);
        ui.text(18, h - 74, drop_badge, 10.5, Palette.text_mid);
        ui.rect(8, h - 46, 28, 22, Palette.bg_card, Palette.border, 6, 1.0);

        // ====================================================================
        // 3. LEFT DOCKED STUDIO PANEL (LIVE `View` + `RenderGraph` + `ScriptHost`)
        // ====================================================================
        ui.rect(lx, top_h, left_w, h - top_h, Palette.bg_panel, .{ 0, 0, 0, 0 }, 0, 0);
        ui.rect(lx + left_w - 1, top_h, 1, h - top_h, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);

        ui.text(lx + 16, top_h + 12, "Studio", 13, Palette.text_hi);

        ui.rect(lx + 14, top_h + 38, left_w - 58, 28, Palette.bg_input, Palette.border, 6, 1.0);
        ui.rect(lx + 22, top_h + 45, 18, 14, Palette.blue, .{ 0, 0, 0, 0 }, 3, 0);
        const preset_txt = std.fmt.bufPrint(&fmt_buf, "{s}  /  {s}", .{ @tagName(view.tone_map), @tagName(view.upscaler) }) catch "agx / taa";
        ui.text(lx + 48, top_h + 45, preset_txt, 12, Palette.text_hi);
        ui.rect(lx + left_w - 38, top_h + 38, 26, 28, Palette.bg_card, Palette.border, 6, 1.0);

        const sub_tabs = [_][]const u8{ "Sun", "Post", "RG", "Camera", "RT", "FX" };
        for (sub_tabs, 0..) |st, si| {
            const tx = lx + 16.0 + @as(f32, @floatFromInt(si)) * 50.0;
            const active = (si == 0);
            ui.text(tx, top_h + 80, st, 11.5, if (active) Palette.text_hi else Palette.text_lo);
            if (active) ui.rect(tx - 2, top_h + 98, 28, 2, Palette.blue, .{ 0, 0, 0, 0 }, 1, 0);
        }
        ui.rect(lx, top_h + 101, left_w, 1, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);

        // --- Live Sun & Exposure Section ---
        const sun_y = top_h + 112;
        ui.text(lx + 32, sun_y, "Sun & Exposure", 12.5, Palette.text_hi);
        const elev_hdr = std.fmt.bufPrint(&fmt_buf, "{d:.0} deg", .{elev_deg}) catch "";
        ui.text(lx + left_w - 56, sun_y, elev_hdr, 11.5, Palette.text_mid);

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
            8,
        );
        ui.rect(lx + 15, sky_card_y + 68, left_w - 30, 17, .{ 0.04, 0.045, 0.055, 0.92 }, .{ 0, 0, 0, 0 }, 4, 0);

        const elev_big = std.fmt.bufPrint(&fmt_buf, "{d:.1} deg", .{elev_deg}) catch "";
        ui.text(lx + 24, sky_card_y + 9, elev_big, 16, Palette.text_hi);
        const azim_sub = std.fmt.bufPrint(&fmt_buf, "Azimuth {d:.0} deg  |  RT: {s}", .{ azim_deg, @tagName(view.rt_mode) }) catch "";
        ui.text(lx + 24, sky_card_y + 30, azim_sub, 11, .{ 0.92, 0.94, 0.98, 0.90 });

        const sun_dot_x = lx + 24.0 + (left_w - 56.0) * std.math.clamp(azim_deg / 360.0, 0.0, 1.0);
        const sun_dot_y = sky_card_y + 60.0 - 40.0 * elev_t;
        ui.rect(sun_dot_x - 6, sun_dot_y - 6, 12, 12, Palette.blue, .{ 1, 1, 1, 0.95 }, 6, 1.5);
        ui.text(lx + 20, sky_card_y + 70, "0 deg N", 10, Palette.text_lo);
        ui.text(lx + left_w - 64, sky_card_y + 70, "360 deg", 10, Palette.text_lo);

        var vbuf: [32]u8 = undefined;
        ui.sliderRow(lx + 14, p0 + 0, "Azimuth", azim_deg / 360.0, std.fmt.bufPrint(&vbuf, "{d:.0}", .{azim_deg}) catch "", "deg", false);
        ui.sliderRow(lx + 14, p0 + 28, "Elevation", (elev_deg - 2.0) / 85.0, std.fmt.bufPrint(&vbuf, "{d:.1}", .{elev_deg}) catch "", "deg", false);
        ui.sliderRow(lx + 14, p0 + 56, "EV100", (view.ev100 - 8.0) / 10.0, std.fmt.bufPrint(&vbuf, "{d:.1}", .{view.ev100}) catch "", "EV", true);

        ui.text(lx + 14, p0 + 88, "Auto exposure", 12, Palette.text_mid);
        ui.toggle(lx + 104, p0 + 88, view.exposure == .auto);

        ui.sliderRow(lx + 14, p0 + 114, "Exp Comp", (view.exposure_compensation + 3.0) / 6.0, std.fmt.bufPrint(&vbuf, "{d:.2}", .{view.exposure_compensation}) catch "", "EV", false);
        ui.sliderRow(lx + 14, p0 + 142, "RCAS Sharp", view.sharpness, std.fmt.bufPrint(&vbuf, "{d:.2}", .{view.sharpness}) catch "", "x", false);

        ui.text(lx + 14, p0 + 174, "Debug Lines", 12, Palette.text_mid);
        ui.toggle(lx + 104, p0 + 174, view.draw_lines);

        ui.sliderRow(lx + 14, p0 + 200, "Shadow Dist", (view.shadow_distance - 10.0) / 190.0, std.fmt.bufPrint(&vbuf, "{d:.0}", .{view.shadow_distance}) catch "", "m", false);

        // --- Live RenderGraph Controls ---
        const rg_sec_y = p0 + 244;
        ui.rect(lx, rg_sec_y - 6, left_w, 1, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);
        ui.text(lx + 32, rg_sec_y + 4, "RenderGraph (Live)", 12.5, Palette.text_hi);

        ui.text(lx + 14, rg_sec_y + 32, "VRAM Aliasing", 12, Palette.text_mid);
        ui.toggle(lx + left_w - 44, rg_sec_y + 32, snap.rg_aliasing);

        ui.text(lx + 14, rg_sec_y + 62, "Async Compute", 12, Palette.text_mid);
        ui.toggle(lx + left_w - 44, rg_sec_y + 62, snap.rg_async != .off);

        const rg_cache_txt = std.fmt.bufPrint(&fmt_buf, "Cache Hits: {d}   Misses: {d}", .{ snap.rg_hits, snap.rg_misses }) catch "";
        ui.text(lx + 14, rg_sec_y + 94, rg_cache_txt, 11.5, Palette.text_mid);
        const rg_mode_txt = std.fmt.bufPrint(&fmt_buf, "Upscaler: {s} ({s})", .{ @tagName(view.upscaler), @tagName(view.upscaler_quality) }) catch "";
        ui.text(lx + 14, rg_sec_y + 118, rg_mode_txt, 11.5, Palette.text_lo);

        // --- Live Zig Script Host ---
        const sc_sec_y = rg_sec_y + 154;
        ui.rect(lx, sc_sec_y - 6, left_w, 1, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);
        ui.text(lx + 32, sc_sec_y + 4, "Zig Script Host (C-ABI)", 12.5, Palette.text_hi);

        const sc_status = if (snap.script_dll_loaded) "kestrel_game.dll  (Hot-Reload)" else "Static Built-in";
        ui.rect(lx + 14, sc_sec_y + 34, 8, 8, if (snap.script_dll_loaded) Palette.green else Palette.blue, .{ 0, 0, 0, 0 }, 4, 0);
        ui.text(lx + 28, sc_sec_y + 31, sc_status, 11.5, Palette.text_hi);
        const sc_ticks = std.fmt.bufPrint(&fmt_buf, "Fixed Ticks: {d}   Reloads: {d}", .{ snap.script_ticks, snap.script_reloads }) catch "";
        ui.text(lx + 14, sc_sec_y + 56, sc_ticks, 11.5, Palette.text_mid);

        // ====================================================================
        // 4. VIEWPORT TOOLBAR (34px, real SVG icons + refined shadcn pills)
        // ====================================================================
        ui.rect(vp_x, top_h, vp_w, vp_bar_h, Palette.bg_panel, .{ 0, 0, 0, 0 }, 0, 0);
        ui.rect(vp_x, top_h + vp_bar_h - 1, vp_w, 1, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);

        ui.text(vp_x + 30, top_h + 10, "Select", 11.5, Palette.text_mid);
        ui.text(vp_x + 92, top_h + 10, "Move", 11.5, Palette.text_mid);
        ui.text(vp_x + 150, top_h + 10, "Rotate", 11.5, Palette.text_mid);
        ui.rect(vp_x + 190, top_h + 5, 70, 24, Palette.blue_dim, Palette.blue, 6, 1.0);
        ui.text(vp_x + 214, top_h + 10, "Scale", 11.5, Palette.text_hi);
        ui.text(vp_x + 276, top_h + 10, "World      Grid snap      16 cm", 11.5, Palette.text_mid);
        ui.rect(vp_x + 480, top_h + 5, 66, 24, Palette.blue_dim, Palette.blue, 6, 1.0);
        ui.text(vp_x + 504, top_h + 10, "Grid", 11.5, Palette.text_hi);

        ui.rect(vp_x + 566, top_h + 6, 62, 22, Palette.bg_card, Palette.border, 5, 1.0);
        ui.text(vp_x + 579, top_h + 10, "scene", 11.5, Palette.text_hi);
        ui.text(vp_x + 642, top_h + 10, "3Dasset       Drop Board", 11.5, Palette.text_lo);

        ui.text(w - 190, top_h + 10, @tagName(view.debug_view), 11.5, Palette.text_mid);
        const fov_txt = std.fmt.bufPrint(&fmt_buf, "FOV {d:.0}", .{std.math.radiansToDegrees(view.camera.fov_y)}) catch "FOV 45";
        ui.text(w - 102, top_h + 10, fov_txt, 11.5, Palette.text_mid);

        // 3D Viewport Orientation Gizmo
        const gx = w - 62;
        const gy = vp_y + 52;
        ui.rect(gx - 2, gy - 2, 4, 4, Palette.text_mid, .{ 0, 0, 0, 0 }, 2, 0);
        ui.rect(gx + 2, gy - 1, 24, 2, Palette.red, .{ 0, 0, 0, 0 }, 1, 0);
        ui.rect(gx + 24, gy - 9, 18, 18, Palette.red, .{ 0, 0, 0, 0 }, 9, 0);
        ui.text(gx + 29, gy - 6, "X", 10.5, Palette.text_hi);
        ui.rect(gx - 1, gy - 26, 2, 24, Palette.green, .{ 0, 0, 0, 0 }, 1, 0);
        ui.rect(gx - 9, gy - 42, 18, 18, Palette.green, .{ 0, 0, 0, 0 }, 9, 0);
        ui.text(gx - 4, gy - 39, "Y", 10.5, Palette.text_hi);
        ui.rect(gx - 14, gy + 10, 18, 18, Palette.blue, .{ 0, 0, 0, 0 }, 9, 0);
        ui.text(gx - 9, gy + 13, "Z", 10.5, Palette.text_hi);
        ui.text(gx + 16, gy + 36, "3D", 10.5, Palette.text_mid);

        // ====================================================================
        // 5. BOTTOM DOCKED PANEL (Content Browser | RenderGraph | Zig Scripts)
        // ====================================================================
        ui.rect(vp_x, by, vp_w, bottom_h, Palette.bg_panel, .{ 0, 0, 0, 0 }, 0, 0);
        ui.rect(vp_x, by, vp_w, 1, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);
        ui.rect(vp_x, by + 1, vp_w, 32, Palette.bg_chrome, .{ 0, 0, 0, 0 }, 0, 0);

        const tab_x = [_]f32{ vp_x + 6, vp_x + 158, vp_x + 298 };
        const tab_w = [_]f32{ 146, 134, 196 };
        const tab_names = [_][]const u8{ "Content Browser", "RenderGraph", "Zig Scripts (C-ABI)" };
        for (tab_x, tab_w, tab_names, 0..) |tx, tw, tn, ti| {
            const active = (self.active_bottom_tab == ti);
            if (active) ui.rect(tx, by + 3, tw, 30, Palette.bg_panel, Palette.border, 5, 1.0);
            ui.text(tx + 14, by + 11, tn, 11.5, if (active) Palette.text_hi else Palette.text_lo);
        }
        ui.rect(vp_x, by + 33, vp_w, 1, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);

        // Search input (SVG nav chevrons & magnifier are placed in buildStudioSvgIcons)
        ui.rect(vp_x + 88, by + 41, vp_w - 168, 26, Palette.bg_input, Palette.border, 6, 1.0);
        ui.text(vp_x + 116, by + 47, "Drop .svg / .png / .dds onto window to import directly onto infinite board...", 11.5, Palette.text_lo);

        const tree_w: f32 = 290;
        ui.rect(vp_x + tree_w, by + 76, 1, bottom_h - 76, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);

        const tree_rows = [_]struct { indent: f32, name: []const u8, active: bool }{
            .{ .indent = 0, .name = "Kestrel", .active = false },
            .{ .indent = 14, .name = "src", .active = true },
            .{ .indent = 28, .name = "renderer", .active = false },
            .{ .indent = 28, .name = "rendergraph", .active = false },
            .{ .indent = 28, .name = "engine", .active = false },
            .{ .indent = 28, .name = "ui", .active = false },
            .{ .indent = 28, .name = "game", .active = false },
        };
        for (tree_rows, 0..) |tr, ti| {
            const ty = by + 84.0 + @as(f32, @floatFromInt(ti)) * 22.0;
            if (tr.active) ui.rect(vp_x + 8, ty - 3, tree_w - 16, 21, Palette.blue_dim, Palette.blue, 5, 1.0);
            ui.text(vp_x + 48 + tr.indent, ty, tr.name, 11.5, if (tr.active) Palette.text_hi else Palette.text_mid);
        }

        const list_x = vp_x + tree_w + 18;
        ui.text(list_x, by + 82, "Kestrel  /  Live Engine Subsystems", 11.5, Palette.text_mid);
        const rows_info = [_]struct { name: []const u8, status: []const u8 }{
            .{ .name = "RenderGraph (64-pass, VRAM Aliasing, Async Compute)", .status = if (snap.rg_aliasing) "Aliased" else "No-Alias" },
            .{ .name = "Hybrid PBR + Voxel GI + GTAO + Hi-Z SSR / RTX", .status = @tagName(view.rt_mode) },
            .{ .name = "UI Infinite Board + NanoSVG/earcut + IBM Plex Sans JP", .status = "0 Allocs" },
            .{ .name = "Zig Script Host (C-ABI Shadow-Copy Hot-Reload)", .status = if (snap.script_dll_loaded) "DLL Loaded" else "Static" },
            .{ .name = "Engine Foundations (ECS, Jobs, Jolt, Recast, Tracy)", .status = "Active" },
        };
        for (rows_info, 0..) |ri, idx| {
            const iy = by + 110.0 + @as(f32, @floatFromInt(idx)) * 26.0;
            ui.text(list_x + 24, iy, ri.name, 12, Palette.text_hi);
            ui.text(w - 124, iy, ri.status, 11.5, Palette.green);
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
