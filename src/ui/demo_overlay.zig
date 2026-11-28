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

/// Full docked Game Engine Studio Editor UI (LODZERO / Apple HIG / shadcn dark aesthetic):
/// - 38px Top Menu + Telemetry + White Play Button bar
/// - 44px Left Activity Rail with active icon pill
/// - 310px Left Docked Studio Lighting Panel (Sun/Sky/Air/Camera/Color/Effects tabs,
///   Sky Time-of-Day gradient widget, labeled Apple sliders + numeric inputs + iOS toggles, Sky/Fog)
/// - 34px Viewport Toolbar (Scene/3Dasset/Sound tabs, Select/Move/Rotate/Scale/World/Grid, Lit/Show/Camera)
/// - Viewport-corner 3D Axis Orientation Gizmo (X/Y/Z)
/// - 246px Bottom Docked Content Browser / Log split pane (folder tree + asset list)
pub const DemoOverlay = struct {
    blur_pipeline: rhi.Pipeline,
    sdf_pipeline: rhi.Pipeline,
    vector_pipeline: rhi.Pipeline,
    font: font_mod.FontAtlas,
    instance_buffer: rhi.Buffer,
    instance_count: u32,
    vector_vb: rhi.Buffer,
    vector_vb_bytes: u64,
    vector_ib: rhi.Buffer,
    vector_ib_bytes: u64,
    vector_index_count: u32,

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

        fn sliderRow(self: *Builder, x: f32, y: f32, label: []const u8, frac: f32, val: []const u8, unit: []const u8, is_kelvin: bool) void {
            self.text(x, y + 3, label, 12.5, Palette.text_mid);
            const sx = x + 78;
            const sw: f32 = 134;
            const sy = y + 9;
            if (is_kelvin) {
                self.kelvinBar(sx, sy, sw, 4);
            } else {
                self.rect(sx, sy, sw, 4, .{ 0.22, 0.24, 0.29, 1.0 }, .{ 0, 0, 0, 0 }, 2, 0);
                self.rect(sx, sy, sw * frac, 4, Palette.blue, .{ 0, 0, 0, 0 }, 2, 0);
            }
            // Crisp white circular thumb
            const tx = sx + sw * frac;
            self.rect(tx - 5, sy - 3, 10, 10, .{ 0.97, 0.98, 1.0, 1.0 }, .{ 0, 0, 0, 0.35 }, 5, 0.5);
            // Numeric value input box
            const vx = sx + sw + 10;
            self.rect(vx, y, 42, 22, Palette.bg_input, Palette.border, 4, 1.0);
            self.text(vx + 6, y + 4, val, 12, Palette.text_hi);
            self.text(vx + 47, y + 4, unit, 11.5, Palette.text_lo);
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

        const w: f32 = @floatFromInt(extent.width);
        const h: f32 = @floatFromInt(extent.height);
        const vp = [2]f32{ w, h };

        const instances = try scratch.allocSlice(model.UiSdfInstance, 4096);
        var count: usize = 0;
        var ui: Builder = .{ .out = instances, .count = &count, .font = &font, .vp = vp };

        // Layout geometry (exact docked Studio Engine proportions)
        const top_h: f32 = 38;
        const rail_w: f32 = 44;
        const left_w: f32 = 316;
        const vp_bar_h: f32 = 34;
        const bottom_h: f32 = 248;

        const vp_x = rail_w + left_w;
        const vp_y = top_h + vp_bar_h;
        const vp_w = w - vp_x;
        const vp_h = h - vp_y - bottom_h;

        // ====================================================================
        // 1. TOP MENU, TELEMETRY & WHITE PLAY BAR (38px)
        // ====================================================================
        ui.rect(0, 0, w, top_h, Palette.bg_chrome, .{ 0, 0, 0, 0 }, 0, 0);
        ui.rect(0, top_h - 1, w, 1, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);

        ui.text(38, 6, "KESTREL", 13.5, Palette.text_hi);
        ui.text(38, 21, "NewSponza", 10.5, Palette.text_lo);
        ui.text(132, 11, "File    Edit    View    Project    Assets    Build    Play    Tools    Window    Help", 12.5, Palette.text_mid);

        ui.text(w * 0.5 - 42, 11, "Sponza_Main *", 12.5, Palette.text_mid);

        // Telemetry readout + crisp shadcn/LODZERO white Play button
        ui.text(w - 368, 11, "165 fps   3.8 ms CPU   4.4 ms GPU", 12, Palette.text_lo);
        ui.rect(w - 118, 6, 72, 26, .{ 0.94, 0.95, 0.97, 1.0 }, .{ 1, 1, 1, 0.3 }, 5, 1.0);
        ui.text(w - 94, 11, "Play", 12.5, .{ 0.06, 0.07, 0.09, 1.0 });

        // ====================================================================
        // 2. FAR-LEFT VERTICAL ACTIVITY RAIL (44px)
        // ====================================================================
        ui.rect(0, top_h, rail_w, h - top_h, Palette.bg_chrome, .{ 0, 0, 0, 0 }, 0, 0);
        ui.rect(rail_w - 1, top_h, 1, h - top_h, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);

        const rail_labels = [_][]const u8{ "O", "C", "M", "L", "S", "P" };
        for (rail_labels, 0..) |rl, ri| {
            const ry: f32 = top_h + 14.0 + @as(f32, @floatFromInt(ri)) * 40.0;
            const active = (ri == 4); // Studio Lighting active
            if (active) {
                ui.rect(6, ry - 4, 32, 30, Palette.blue_dim, Palette.blue, 6, 1.0);
            }
            ui.text(17, ry + 3, rl, 13.5, if (active) Palette.text_hi else Palette.text_lo);
        }
        // Bottom badge pills (Errors / Script DLL live count)
        ui.rect(8, h - 78, 28, 20, Palette.blue, .{ 0, 0, 0, 0 }, 10, 0);
        ui.text(13, h - 75, "99+", 10.5, Palette.text_hi);
        ui.rect(8, h - 46, 28, 20, Palette.bg_elevated, Palette.border, 5, 1.0);
        ui.text(16, h - 43, "Z", 11, Palette.green);

        // ====================================================================
        // 3. LEFT DOCKED STUDIO LIGHTING PANEL (316px — exact image_3f7914 look)
        // ====================================================================
        const lx = rail_w;
        ui.rect(lx, top_h, left_w, h - top_h, Palette.bg_panel, .{ 0, 0, 0, 0 }, 0, 0);
        ui.rect(lx + left_w - 1, top_h, 1, h - top_h, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);

        // Panel Header
        ui.text(lx + 16, top_h + 12, "Studio", 13.5, Palette.text_hi);
        ui.text(lx + left_w - 22, top_h + 12, "x", 13, Palette.text_lo);

        // Preset selector ("Scene look")
        ui.rect(lx + 14, top_h + 38, left_w - 58, 28, Palette.bg_input, Palette.border, 6, 1.0);
        ui.rect(lx + 22, top_h + 44, 24, 16, Palette.blue, .{ 0, 0, 0, 0 }, 3, 0);
        ui.text(lx + 54, top_h + 45, "Scene look", 12.5, Palette.text_hi);
        ui.rect(lx + left_w - 38, top_h + 38, 26, 28, Palette.bg_elevated, Palette.border, 6, 1.0);
        ui.text(lx + left_w - 30, top_h + 45, "+", 13.5, Palette.text_mid);

        // Sub-tabs: Sun | Sky | Air | Camera | Color | Effects
        const sub_tabs = [_][]const u8{ "Sun", "Sky", "Air", "Camera", "Color", "Effects" };
        for (sub_tabs, 0..) |st, si| {
            const tx = lx + 16.0 + @as(f32, @floatFromInt(si)) * 49.0;
            const active = (si == 0);
            ui.text(tx, top_h + 80, st, 11.5, if (active) Palette.text_hi else Palette.text_lo);
            if (active) {
                ui.rect(tx - 2, top_h + 98, 28, 2, Palette.blue, .{ 0, 0, 0, 0 }, 1, 0);
            }
        }
        ui.rect(lx, top_h + 101, left_w, 1, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);

        // --- Sun Section ---
        const sun_y = top_h + 112;
        ui.text(lx + 14, sun_y, "v  Sun", 13, Palette.text_hi);
        ui.text(lx + left_w - 46, sun_y, "16:25", 12.5, Palette.text_mid);

        // Sky Time-of-Day Gradient Preview Card
        const sky_card_y = sun_y + 24;
        ui.gradV(lx + 14, sky_card_y, left_w - 28, 86, .{ 0.25, 0.45, 0.82, 1.0 }, .{ 0.82, 0.64, 0.50, 1.0 }, Palette.border, 7);
        // Dark mountain silhouette strip at bottom of sky card
        ui.rect(lx + 15, sky_card_y + 68, left_w - 30, 17, .{ 0.06, 0.07, 0.09, 0.92 }, .{ 0, 0, 0, 0 }, 4, 0);
        // Card text & segmented toggle
        ui.text(lx + 24, sky_card_y + 8, "16:25", 17, Palette.text_hi);
        ui.text(lx + 24, sky_card_y + 29, "Afternoon  19 deg up", 11, .{ 0.92, 0.94, 0.98, 0.88 });
        ui.rect(lx + left_w - 144, sky_card_y + 8, 122, 20, .{ 0.08, 0.10, 0.14, 0.72 }, .{ 1, 1, 1, 0.16 }, 5, 1.0);
        ui.rect(lx + left_w - 142, sky_card_y + 10, 66, 16, .{ 0.20, 0.36, 0.66, 0.90 }, .{ 0, 0, 0, 0 }, 4, 0);
        ui.text(lx + left_w - 137, sky_card_y + 12, "Time of day", 10.5, Palette.text_hi);
        ui.text(lx + left_w - 70, sky_card_y + 12, "Free aim", 10.5, Palette.text_mid);
        // Sun arc indicator dot
        ui.rect(lx + 42, sky_card_y + 52, 12, 12, Palette.blue, .{ 1, 1, 1, 0.95 }, 6, 1.5);
        ui.text(lx + 20, sky_card_y + 70, "06:00 NW", 10, Palette.text_lo);
        ui.text(lx + left_w - 68, sky_card_y + 70, "SE 18:00", 10, Palette.text_lo);

        // Time Scrubber 0..24
        const scrub_y = sky_card_y + 98;
        ui.rect(lx + 14, scrub_y + 4, left_w - 28, 4, .{ 0.22, 0.24, 0.29, 1.0 }, .{ 0, 0, 0, 0 }, 2, 0);
        ui.rect(lx + 14, scrub_y + 4, (left_w - 28) * 0.68, 4, Palette.blue, .{ 0, 0, 0, 0 }, 2, 0);
        ui.rect(lx + 14 + (left_w - 28) * 0.68 - 5, scrub_y + 1, 10, 10, .{ 0.98, 0.98, 1.0, 1.0 }, .{ 0, 0, 0, 0.4 }, 5, 0.5);
        ui.text(lx + 14, scrub_y + 14, "0", 10.5, Palette.text_lo);
        ui.text(lx + 84, scrub_y + 14, "6", 10.5, Palette.text_lo);
        ui.text(lx + 150, scrub_y + 14, "12", 10.5, Palette.text_lo);
        ui.text(lx + 220, scrub_y + 14, "18", 10.5, Palette.text_lo);
        ui.text(lx + left_w - 28, scrub_y + 14, "24", 10.5, Palette.text_lo);

        // Sun Parameters (exact compact studio rows)
        const p0 = scrub_y + 34;
        ui.sliderRow(lx + 14, p0 + 0, "Heading", 0.22, "31", "deg", false);
        ui.sliderRow(lx + 14, p0 + 28, "Peak height", 0.60, "55", "deg", false);
        ui.sliderRow(lx + 14, p0 + 56, "Color", 0.34, "4458", "K", true);
        ui.text(lx + 14, p0 + 88, "Auto color", 12.5, Palette.text_mid);
        ui.toggle(lx + 92, p0 + 88, true);
        ui.sliderRow(lx + 14, p0 + 114, "Intensity", 0.72, "7.0", "x", false);
        ui.sliderRow(lx + 14, p0 + 142, "Softness", 0.14, "0.53", "deg", false);
        ui.text(lx + 14, p0 + 174, "Shadows", 12.5, Palette.text_mid);
        ui.toggle(lx + 92, p0 + 174, true);
        ui.sliderRow(lx + 14, p0 + 200, "Range", 0.42, "50", "m", false);
        ui.text(lx + 14, p0 + 230, ">  More sun settings", 11.5, Palette.text_lo);

        // --- Sky Section ---
        const sky_sec_y = p0 + 258;
        ui.rect(lx, sky_sec_y - 6, left_w, 1, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);
        ui.text(lx + 14, sky_sec_y + 6, "v  Sky", 13, Palette.text_hi);
        ui.toggle(lx + left_w - 42, sky_sec_y + 7, true);

        // Vertical sky gradient preview strip + Top/Bottom/Ground swatches
        ui.gradV(lx + 14, sky_sec_y + 32, 24, 90, .{ 0.18, 0.36, 0.88, 1.0 }, .{ 0.48, 0.64, 0.96, 1.0 }, Palette.border, 4);
        ui.rect(lx + 48, sky_sec_y + 34, 34, 18, .{ 0.18, 0.36, 0.88, 1.0 }, Palette.border, 4, 1.0);
        ui.text(lx + 90, sky_sec_y + 36, "Top", 12, Palette.text_mid);
        ui.text(lx + 48, sky_sec_y + 58, "Blend -90 to 43 deg", 11, Palette.text_lo);
        ui.rect(lx + 48, sky_sec_y + 78, 34, 18, .{ 0.44, 0.58, 0.92, 1.0 }, Palette.border, 4, 1.0);
        ui.text(lx + 90, sky_sec_y + 80, "Bottom", 12, Palette.text_mid);
        ui.rect(lx + 48, sky_sec_y + 104, 34, 18, .{ 0.04, 0.05, 0.06, 1.0 }, Palette.border, 4, 1.0);
        ui.text(lx + 90, sky_sec_y + 106, "Ground", 12, Palette.text_mid);
        ui.toggle(lx + left_w - 42, sky_sec_y + 105, true);

        // Camera sees segmented toggle
        const cs_y = sky_sec_y + 136;
        ui.text(lx + 14, cs_y + 4, "Camera sees", 12, Palette.text_mid);
        ui.rect(lx + 100, cs_y, 198, 24, Palette.bg_input, Palette.border, 5, 1.0);
        ui.rect(lx + 102, cs_y + 2, 98, 20, Palette.blue_dim, Palette.blue, 4, 1.0);
        ui.text(lx + 118, cs_y + 5, "Same sky", 11.5, Palette.text_hi);
        ui.text(lx + 214, cs_y + 5, "Own colors", 11.5, Palette.text_lo);

        ui.sliderRow(lx + 14, cs_y + 34, "Brightness", 0.32, "1.0", "x", false);
        ui.sliderRow(lx + 14, cs_y + 62, "Backdrop", 0.25, "1.0", "x", false);
        ui.sliderRow(lx + 14, cs_y + 90, "Sky fill", 0.08, "0.0", "x", false);

        // --- Fog Section ---
        const fog_y = cs_y + 124;
        ui.rect(lx, fog_y - 4, left_w, 1, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);
        ui.text(lx + 14, fog_y + 6, "v  Fog", 13, Palette.text_hi);
        ui.toggle(lx + left_w - 42, fog_y + 7, false);

        // ====================================================================
        // 4. VIEWPORT TOOLBAR (34px above live 3D PBR Viewport)
        // ====================================================================
        ui.rect(vp_x, top_h, vp_w, vp_bar_h, Palette.bg_panel, .{ 0, 0, 0, 0 }, 0, 0);
        ui.rect(vp_x, top_h + vp_bar_h - 1, vp_w, 1, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);

        // Left Transform & Snap Tools (exact LODZERO layout)
        ui.text(vp_x + 14, top_h + 10, "Select", 12, Palette.text_mid);
        ui.text(vp_x + 70, top_h + 10, "Move", 12, Palette.text_mid);
        ui.text(vp_x + 122, top_h + 10, "Rotate", 12, Palette.text_mid);
        // Active "Scale" blue pill
        ui.rect(vp_x + 174, top_h + 5, 62, 24, Palette.blue_dim, Palette.blue, 5, 1.0);
        ui.text(vp_x + 188, top_h + 10, "Scale", 12, Palette.text_hi);
        ui.text(vp_x + 252, top_h + 10, "World  v     Grid snap  v     16 cm  v", 12, Palette.text_mid);
        // Active "Grid" blue pill
        ui.rect(vp_x + 478, top_h + 5, 52, 24, Palette.blue_dim, Palette.blue, 5, 1.0);
        ui.text(vp_x + 490, top_h + 10, "Grid", 12, Palette.text_hi);

        // Scene / Asset / Sound document tabs (from image_3f7918)
        ui.rect(vp_x + 556, top_h + 6, 62, 22, Palette.bg_elevated, Palette.border, 4, 1.0);
        ui.text(vp_x + 568, top_h + 10, "scene", 11.5, Palette.text_hi);
        ui.text(vp_x + 632, top_h + 10, "3Dasset       Drop Board", 11.5, Palette.text_lo);

        // Right Viewport Modes
        ui.text(w - 224, top_h + 10, "Lit  v       Show  v       Camera  v", 12, Palette.text_mid);

        // 3D Viewport Orientation Gizmo (top-right inside viewport, exact image_3f7914 style)
        const gx = w - 62;
        const gy = vp_y + 52;
        ui.rect(gx - 2, gy - 2, 4, 4, Palette.text_mid, .{ 0, 0, 0, 0 }, 2, 0);
        // X axis (red right)
        ui.rect(gx + 2, gy - 1, 24, 2, Palette.red, .{ 0, 0, 0, 0 }, 1, 0);
        ui.rect(gx + 24, gy - 9, 18, 18, Palette.red, .{ 0, 0, 0, 0 }, 9, 0);
        ui.text(gx + 29, gy - 6, "X", 11, Palette.text_hi);
        // Y axis (green up)
        ui.rect(gx - 1, gy - 26, 2, 24, Palette.green, .{ 0, 0, 0, 0 }, 1, 0);
        ui.rect(gx - 9, gy - 42, 18, 18, Palette.green, .{ 0, 0, 0, 0 }, 9, 0);
        ui.text(gx - 4, gy - 39, "Y", 11, Palette.text_hi);
        // Z axis (blue down-left)
        ui.rect(gx - 14, gy + 10, 18, 18, Palette.blue, .{ 0, 0, 0, 0 }, 9, 0);
        ui.text(gx - 9, gy + 13, "Z", 11, Palette.text_hi);
        ui.text(gx + 16, gy + 36, "3D", 11, Palette.text_mid);

        // ====================================================================
        // 5. BOTTOM DOCKED CONTENT BROWSER / LOG PANEL (248px)
        // ====================================================================
        const by = vp_y + vp_h;
        ui.rect(vp_x, by, vp_w, bottom_h, Palette.bg_panel, .{ 0, 0, 0, 0 }, 0, 0);
        ui.rect(vp_x, by, vp_w, 1, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);

        // Tab strip: Content Browser (active) | Log | Timeline | Scripts
        ui.rect(vp_x, by + 1, vp_w, 32, Palette.bg_chrome, .{ 0, 0, 0, 0 }, 0, 0);
        ui.rect(vp_x + 6, by + 3, 146, 30, Palette.bg_panel, Palette.border, 5, 1.0);
        ui.text(vp_x + 22, by + 11, "Content Browser   x", 12, Palette.text_hi);
        ui.text(vp_x + 172, by + 11, "Log          Timeline          Zig Scripts (kestrel_game.dll)", 12, Palette.text_lo);
        ui.rect(vp_x, by + 33, vp_w, 1, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);

        // Search bar row
        ui.text(vp_x + 16, by + 46, "<    >    ^", 13, Palette.text_lo);
        ui.rect(vp_x + 88, by + 41, vp_w - 168, 26, Palette.bg_input, Palette.border, 5, 1.0);
        ui.text(vp_x + 102, by + 47, "Search content, SVG, PBR materials, Zig scripts...", 12, Palette.text_lo);

        // Split vertical divider (Tree 290px | Asset List)
        const tree_w: f32 = 290;
        ui.rect(vp_x + tree_w, by + 76, 1, bottom_h - 76, Palette.divider, .{ 0, 0, 0, 0 }, 0, 0);

        // Left Folder Tree
        const tree_rows = [_]struct { indent: f32, name: []const u8, active: bool }{
            .{ .indent = 0, .name = "v  Kestrel", .active = false },
            .{ .indent = 16, .name = "v  Content", .active = true },
            .{ .indent = 32, .name = ">  Arenas", .active = false },
            .{ .indent = 32, .name = ">  Audio", .active = false },
            .{ .indent = 32, .name = ">  Materials", .active = false },
            .{ .indent = 32, .name = ">  Scripts", .active = false },
            .{ .indent = 32, .name = ">  UI_Vectors", .active = false },
        };
        for (tree_rows, 0..) |tr, ti| {
            const ty = by + 82.0 + @as(f32, @floatFromInt(ti)) * 22.0;
            if (tr.active) {
                ui.rect(vp_x + 8, ty - 2, tree_w - 16, 21, Palette.blue_dim, Palette.blue, 4, 1.0);
            }
            ui.rect(vp_x + 16 + tr.indent + 14, ty + 3, 12, 9, Palette.folder_gold, .{ 0, 0, 0, 0 }, 2, 0);
            ui.text(vp_x + 16 + tr.indent + 32, ty + 2, tr.name[3..], 12, if (tr.active) Palette.text_hi else Palette.text_mid);
        }

        // Right Asset List (Breadcrumb + Folder rows)
        const list_x = vp_x + tree_w + 18;
        ui.text(list_x, by + 82, "Kestrel  >  Content", 12, Palette.text_mid);
        const list_items = [_]struct { name: []const u8, kind: []const u8 }{
            .{ .name = "Arenas", .kind = "Folder" },
            .{ .name = "Audio", .kind = "Folder" },
            .{ .name = "Materials", .kind = "Folder" },
            .{ .name = "Scripts", .kind = "Folder" },
            .{ .name = "UI_Vectors", .kind = "Folder" },
        };
        for (list_items, 0..) |li, idx| {
            const iy = by + 108.0 + @as(f32, @floatFromInt(idx)) * 26.0;
            ui.rect(list_x, iy + 3, 16, 12, Palette.folder_gold, .{ 0, 0, 0, 0 }, 2, 0);
            ui.text(list_x + 26, iy + 2, li.name, 12.5, Palette.text_hi);
            ui.text(w - 72, iy + 2, li.kind, 12, Palette.text_lo);
        }

        // ====================================================================
        // 6. NANOSVG + EARCUT VECTOR LOGO IN TOP-LEFT CORNER (crisp 20x20 icon)
        // ====================================================================
        var doc = try model.UiDocument.init(persistent, .{
            .nodes = 32,
            .paths = 16,
            .cubic_segs = 128,
            .vector_vertices = 512,
            .vector_indices = 1024,
        });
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

        // Upload GPU buffers
        const inst_bytes = std.mem.sliceAsBytes(instances[0..count]);
        const inst_buf = try rhi.createBuffer(.{
            .size = @max(inst_bytes.len, @sizeOf(model.UiSdfInstance)),
            .usage = .{ .storage = true, .transfer_dst = true },
            .device_address = true,
            .name = "UI SDF instances",
        });
        if (inst_bytes.len > 0) try uploadStaticBuffer(inst_buf, inst_bytes);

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
            .instance_buffer = inst_buf,
            .instance_count = @intCast(count),
            .vector_vb = vector_vb,
            .vector_vb_bytes = vb_size,
            .vector_ib = vector_ib,
            .vector_ib_bytes = ib_size,
            .vector_index_count = @intCast(doc.vector_index_count),
        };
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
            .size = @max(@as(u64, self.instance_count) * @sizeOf(model.UiSdfInstance), @sizeOf(model.UiSdfInstance)),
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
            .name = "UI vector indices",
        } }, .{ .buffer = self.vector_ib }, .after(.transfer_dst));

        try render_pass.addUiPassWithBlur(builder, output, inst_res, vb_res, ib_res, .{
            .blur_pipeline = self.blur_pipeline,
            .sdf_pipeline = self.sdf_pipeline,
            .vector_pipeline = self.vector_pipeline,
            .viewport = extent,
            .instance_count = self.instance_count,
            .sampler_index = self.font.sampler_index,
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
