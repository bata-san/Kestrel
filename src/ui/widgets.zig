const std = @import("std");
const model = @import("model.zig");
const font_mod = @import("font.zig");
const icons = @import("icons.zig");
const dock = @import("dock.zig");

pub const Rect = dock.Rect;

/// Apple HIG x shadcn/ui zinc dark surface & semantic tokens.
pub const Colors = struct {
    // Authentic Blender 4.x Dark Theme Palette
    pub const bg_gutter: [4]f32 = .{ 0.086, 0.086, 0.086, 1.0 }; // #161616 area gutter
    pub const bg_0: [4]f32 = .{ 0.114, 0.114, 0.114, 1.0 }; // #1D1D1D topbar / statusbar / icon rail
    pub const bg_1: [4]f32 = .{ 0.157, 0.157, 0.157, 1.0 }; // #282828 region / outliner / properties
    pub const bg_2: [4]f32 = .{ 0.188, 0.188, 0.188, 1.0 }; // #303030 panel / header / alt row
    pub const bg_3: [4]f32 = .{ 0.239, 0.239, 0.239, 1.0 }; // #3D3D3D button / sub-panel
    pub const bg_4: [4]f32 = .{ 0.329, 0.329, 0.329, 1.0 }; // #545454 number field / slider track / hover
    pub const border: [4]f32 = .{ 0.239, 0.239, 0.239, 1.0 }; // #3D3D3D subtle outline
    pub const border_hi: [4]f32 = .{ 0.360, 0.360, 0.360, 1.0 }; // #5C5C5C hover border

    pub const accent: [4]f32 = .{ 0.278, 0.447, 0.702, 1.0 }; // #4772B3 Blender Steel Blue
    pub const accent_dim: [4]f32 = .{ 0.200, 0.302, 0.459, 1.0 }; // #334D75 muted selection row
    pub const accent_mid: [4]f32 = .{ 0.337, 0.502, 0.761, 1.0 }; // #5680C2 active hover
    pub const white_btn: [4]f32 = .{ 0.902, 0.902, 0.902, 1.0 }; // #E6E6E6
    pub const dark_fg: [4]f32 = .{ 0.114, 0.114, 0.114, 1.0 }; // #1D1D1D

    pub const text_hi: [4]f32 = .{ 0.902, 0.902, 0.902, 1.0 }; // #E6E6E6 primary text
    pub const text_mid: [4]f32 = .{ 0.702, 0.702, 0.702, 1.0 }; // #B3B3B3 secondary label
    pub const text_lo: [4]f32 = .{ 0.502, 0.502, 0.502, 1.0 }; // #808080 muted hint

    pub const emerald: [4]f32 = .{ 0.545, 0.863, 0.000, 1.0 }; // #8BDC00 Blender Y-axis green
    pub const emerald_bg: [4]f32 = .{ 0.235, 0.380, 0.160, 0.65 };
    pub const amber: [4]f32 = .{ 0.910, 0.490, 0.051, 1.0 }; // #E87D0D Blender active object orange
    pub const amber_bg: [4]f32 = .{ 0.450, 0.260, 0.080, 0.65 };
    pub const red: [4]f32 = .{ 1.000, 0.200, 0.322, 1.0 }; // #FF3352 Blender X-axis red
    pub const red_bg: [4]f32 = .{ 0.460, 0.140, 0.180, 0.65 };
    pub const purple: [4]f32 = .{ 0.620, 0.510, 0.820, 1.0 };
    pub const cyan: [4]f32 = .{ 0.157, 0.565, 1.000, 1.0 }; // #2890FF Blender Z-axis blue
    pub const clear: [4]f32 = .{ 0, 0, 0, 0 };
};

pub const UiInput = struct {
    mouse_x: f32 = -1.0,
    mouse_y: f32 = -1.0,
    mouse_down: bool = false,
    mouse_pressed: bool = false,
    mouse_released: bool = false,
    wheel_y: f32 = 0.0,
};

pub const UiState = struct {
    hot_id: u64 = 0,
    active_id: u64 = 0,
    drag_start_x: f32 = 0.0,
    drag_start_y: f32 = 0.0,
    drag_start_val: f32 = 0.0,

    pub fn beginFrame(self: *UiState, input: UiInput) void {
        self.hot_id = 0;
        if (!input.mouse_down and !input.mouse_released) {
            self.active_id = 0;
        }
    }

    pub fn endFrame(self: *UiState, input: UiInput) void {
        if (!input.mouse_down) {
            self.active_id = 0;
        }
    }
};

pub const ButtonVariant = enum {
    primary,
    secondary,
    ghost,
    active,
    danger,
};

pub const TreeAction = enum {
    none,
    clicked,
    toggled,
};

pub fn hashId(label: []const u8, index: u64) u64 {
    var h: u64 = 0xcbf29ce484222325 ^ (index *% 0x9e3779b97f4a7c15);
    for (label) |c| {
        h ^= c;
        h *%= 0x100000001b3;
    }
    return if (h == 0) 1 else h;
}

/// Reusable immediate-mode-over-retained-GPU UI builder emitting SDF shapes,
/// IBM Plex Sans JP glyphs, and dynamic NanoSVG vector icons with ZERO allocations.
pub const UiContext = struct {
    instances: []model.UiSdfInstance,
    inst_count: *usize,
    vector_verts: []model.VectorVertex,
    vector_v_count: *usize,
    vector_indices: []u32,
    vector_i_count: *usize,
    font: *const font_mod.FontAtlas,
    icon_cache: *const icons.IconCache,
    state: *UiState,
    input: UiInput,
    vp: [2]f32,
    clip: Rect,

    pub fn init(
        instances: []model.UiSdfInstance,
        inst_count: *usize,
        vector_verts: []model.VectorVertex,
        vector_v_count: *usize,
        vector_indices: []u32,
        vector_i_count: *usize,
        font: *const font_mod.FontAtlas,
        icon_cache: *const icons.IconCache,
        state: *UiState,
        input: UiInput,
        vp: [2]f32,
    ) UiContext {
        return .{
            .instances = instances,
            .inst_count = inst_count,
            .vector_verts = vector_verts,
            .vector_v_count = vector_v_count,
            .vector_indices = vector_indices,
            .vector_i_count = vector_i_count,
            .font = font,
            .icon_cache = icon_cache,
            .state = state,
            .input = input,
            .vp = vp,
            .clip = .{ .x = 0, .y = 0, .w = vp[0], .h = vp[1] },
        };
    }

    pub fn pushClip(self: *UiContext, r: Rect) Rect {
        const prev = self.clip;
        const x0 = @max(prev.x, r.x);
        const y0 = @max(prev.y, r.y);
        const x1 = @min(prev.right(), r.right());
        const y1 = @min(prev.bottom(), r.bottom());
        self.clip = .{ .x = x0, .y = y0, .w = @max(0.0, x1 - x0), .h = @max(0.0, y1 - y0) };
        return prev;
    }

    pub fn popClip(self: *UiContext, prev: Rect) void {
        self.clip = prev;
    }

    // -------------------------------------------------------------------------
    // Core Primitives
    // -------------------------------------------------------------------------
    pub fn pushInst(self: *UiContext, inst: model.UiSdfInstance) void {
        if (self.inst_count.* >= self.instances.len) return;
        self.instances[self.inst_count.*] = inst;
        self.inst_count.* += 1;
    }

    pub fn roundedRect(self: *UiContext, r: Rect, rad: f32, fill: [4]f32, border: [4]f32, bw: f32) void {
        self.pushInst(.{
            .rect_min = .{ r.x, r.y },
            .rect_max = .{ r.x + r.w, r.y + r.h },
            .clip_min = .{ self.clip.x, self.clip.y },
            .clip_max = .{ self.clip.right(), self.clip.bottom() },
            .fill_rgba = fill,
            .border_rgba = border,
            .shadow_rgba = Colors.clear,
            .radius = .{ rad, rad, rad, rad },
            .border_width = bw,
            .shadow_blur = 0,
            .shadow_offset_y = 0,
            .vibrancy_amount = 0,
            .texture_slot = 0,
            .kind = 0,
        });
    }

    pub fn gradientRect(self: *UiContext, r: Rect, rad: f32, kind: u32, top_rgba: [4]f32, bot_rgba: [4]f32) void {
        self.pushInst(.{
            .rect_min = .{ r.x, r.y },
            .rect_max = .{ r.x + r.w, r.y + r.h },
            .clip_min = .{ self.clip.x, self.clip.y },
            .clip_max = .{ self.clip.right(), self.clip.bottom() },
            .fill_rgba = top_rgba,
            .border_rgba = Colors.border,
            .shadow_rgba = bot_rgba,
            .radius = .{ rad, rad, rad, rad },
            .border_width = if (kind == 4) 1.0 else 0.0,
            .shadow_blur = 0,
            .shadow_offset_y = 0,
            .vibrancy_amount = 0,
            .texture_slot = model.invalid_slot,
            .kind = kind,
        });
    }

    pub fn panel(self: *UiContext, r: Rect, fill: [4]f32) void {
        self.roundedRect(r, 0, fill, Colors.clear, 0);
    }

    pub fn dividerH(self: *UiContext, x: f32, y: f32, w: f32) void {
        self.roundedRect(.{ .x = x, .y = y, .w = w, .h = 1.0 }, 0, Colors.border, Colors.clear, 0);
    }

    pub fn dividerV(self: *UiContext, x: f32, y: f32, h: f32) void {
        self.roundedRect(.{ .x = x, .y = y, .w = 1.0, .h = h }, 0, Colors.border, Colors.clear, 0);
    }

    pub fn dot(self: *UiContext, cx: f32, cy: f32, radius: f32, color: [4]f32) void {
        self.roundedRect(.{ .x = cx - radius, .y = cy - radius, .w = radius * 2.0, .h = radius * 2.0 }, radius, color, Colors.clear, 0);
    }

    pub fn icon(self: *UiContext, ic: icons.Icon, x: f32, y: f32, size: f32, color: [4]f32) void {
        if (x + size < self.clip.x or x > self.clip.right() or y + size < self.clip.y or y > self.clip.bottom()) return;
        self.icon_cache.stamp(
            ic,
            x,
            y,
            size,
            color,
            self.vector_verts,
            self.vector_v_count,
            self.vector_indices,
            self.vector_i_count,
        );
    }

    pub fn measureText(self: *const UiContext, str: []const u8, px: f32) f32 {
        const scale = px / font_mod.baked_pixel_height;
        var w: f32 = 0;
        for (str) |c| {
            if (c < font_mod.first_char or c >= font_mod.first_char + font_mod.char_count) {
                w += px * 0.35;
                continue;
            }
            w += self.font.baked[c - font_mod.first_char].xadvance * scale;
        }
        return w;
    }

    pub fn text(self: *UiContext, x: f32, y: f32, str: []const u8, px: f32, rgba: [4]f32) void {
        self.font.appendText(
            self.instances,
            self.inst_count,
            .{ x, y },
            str,
            px,
            rgba,
            .{ self.clip.x, self.clip.y },
            .{ self.clip.right(), self.clip.bottom() },
        );
    }

    pub fn textRight(self: *UiContext, right_x: f32, y: f32, str: []const u8, px: f32, rgba: [4]f32) void {
        const tw = self.measureText(str, px);
        self.text(right_x - tw, y, str, px, rgba);
    }

    pub fn textCentered(self: *UiContext, r: Rect, str: []const u8, px: f32, rgba: [4]f32) void {
        const tw = self.measureText(str, px);
        const tx = r.x + @max(0.0, (r.w - tw) * 0.5);
        const ty = r.y + @max(0.0, (r.h - px) * 0.5) - 1.0;
        self.text(tx, ty, str, px, rgba);
    }

    // -------------------------------------------------------------------------
    // Interactive Reusable Components
    // -------------------------------------------------------------------------
    pub fn button(self: *UiContext, id: u64, r: Rect, label: []const u8, ic: ?icons.Icon, variant: ButtonVariant) bool {
        const hovered = r.contains(self.input.mouse_x, self.input.mouse_y) and self.clip.contains(self.input.mouse_x, self.input.mouse_y);
        if (hovered) self.state.hot_id = id;
        var clicked = false;
        if (hovered and self.input.mouse_pressed) {
            self.state.active_id = id;
            clicked = true;
        }
        const active = self.state.active_id == id;

        var fill: [4]f32 = Colors.bg_3;
        var border: [4]f32 = Colors.border;
        var fg: [4]f32 = Colors.text_hi;
        var bw: f32 = 1.0;

        switch (variant) {
            .primary => {
                fill = if (hovered) .{ 0.90, 0.91, 0.93, 1.0 } else Colors.white_btn;
                border = Colors.clear;
                fg = Colors.dark_fg;
                bw = 0;
            },
            .secondary => {
                fill = if (active) Colors.bg_4 else if (hovered) Colors.bg_4 else Colors.bg_3;
                border = if (hovered) Colors.border_hi else Colors.border;
                fg = Colors.text_hi;
            },
            .ghost => {
                fill = if (hovered) Colors.bg_3 else Colors.clear;
                border = Colors.clear;
                fg = if (hovered) Colors.text_hi else Colors.text_mid;
                bw = 0;
            },
            .active => {
                fill = Colors.accent_dim;
                border = Colors.accent;
                fg = Colors.text_hi;
            },
            .danger => {
                fill = if (hovered) Colors.red_bg else Colors.clear;
                border = if (hovered) Colors.red else Colors.clear;
                fg = if (hovered) Colors.red else Colors.text_mid;
                bw = if (hovered) 1.0 else 0.0;
            },
        }

        if (fill[3] > 0 or bw > 0) {
            self.roundedRect(r, 6.0, fill, border, bw);
        }

        const font_px: f32 = 11.5;
        const icon_sz: f32 = 12.0;
        const tw = self.measureText(label, font_px);
        const content_w = tw + (if (ic != null) icon_sz + (if (label.len > 0) @as(f32, 6.0) else 0.0) else 0.0);
        var cx = r.x + @max(6.0, (r.w - content_w) * 0.5);
        if (ic) |icon_val| {
            self.icon(icon_val, cx, r.y + (r.h - icon_sz) * 0.5, icon_sz, fg);
            cx += icon_sz + 6.0;
        }
        if (label.len > 0) {
            self.text(cx, r.y + (r.h - font_px) * 0.5 - 1.0, label, font_px, fg);
        }
        return clicked;
    }

    pub fn iconButton(self: *UiContext, id: u64, r: Rect, ic: icons.Icon, active: bool) bool {
        return self.button(id, r, "", ic, if (active) .active else .ghost);
    }

    pub fn segmentedControl(self: *UiContext, id_base: u64, r: Rect, labels: []const []const u8, active_idx: *u8) bool {
        self.roundedRect(r, 7.0, Colors.bg_1, Colors.border, 1.0);
        if (labels.len == 0) return false;
        const inner = r.inset(2.0, 2.0);
        const seg_w = inner.w / @as(f32, @floatFromInt(labels.len));
        var changed = false;
        for (labels, 0..) |lbl, i| {
            const sr: Rect = .{
                .x = inner.x + @as(f32, @floatFromInt(i)) * seg_w,
                .y = inner.y,
                .w = seg_w,
                .h = inner.h,
            };
            const is_sel = active_idx.* == @as(u8, @intCast(i));
            const wid = hashId(lbl, id_base + i);
            const hovered = sr.contains(self.input.mouse_x, self.input.mouse_y);
            if (hovered) self.state.hot_id = wid;
            if (hovered and self.input.mouse_pressed) {
                active_idx.* = @intCast(i);
                changed = true;
            }
            if (is_sel) {
                self.roundedRect(sr, 5.0, Colors.bg_3, Colors.border_hi, 1.0);
            } else if (hovered) {
                self.roundedRect(sr, 5.0, Colors.bg_2, Colors.clear, 0);
            }
            self.textCentered(sr, lbl, 11.5, if (is_sel) Colors.text_hi else Colors.text_mid);
        }
        return changed;
    }

    pub fn tabBar(self: *UiContext, id_base: u64, r: Rect, labels: []const []const u8, active_idx: *u8) bool {
        self.panel(r, Colors.bg_1);
        self.dividerH(r.x, r.bottom() - 1.0, r.w);
        var x = r.x + 6.0;
        var changed = false;
        for (labels, 0..) |lbl, i| {
            const tw = self.measureText(lbl, 11.5) + 22.0;
            const tr: Rect = .{ .x = x, .y = r.y + 3.0, .w = tw, .h = r.h - 4.0 };
            const is_sel = active_idx.* == @as(u8, @intCast(i));
            const wid = hashId(lbl, id_base + i);
            const hovered = tr.contains(self.input.mouse_x, self.input.mouse_y);
            if (hovered) self.state.hot_id = wid;
            if (hovered and self.input.mouse_pressed) {
                active_idx.* = @intCast(i);
                changed = true;
            }
            if (is_sel) {
                self.roundedRect(tr, 5.0, Colors.bg_2, Colors.border, 1.0);
                self.roundedRect(.{ .x = tr.x + 8.0, .y = r.bottom() - 2.0, .w = tr.w - 16.0, .h = 2.0 }, 1.0, Colors.accent, Colors.clear, 0);
            } else if (hovered) {
                self.roundedRect(tr, 5.0, Colors.bg_2, Colors.clear, 0);
            }
            self.textCentered(tr, lbl, 11.5, if (is_sel) Colors.text_hi else Colors.text_mid);
            x += tw + 4.0;
        }
        return changed;
    }

    pub fn sectionHeader(self: *UiContext, id: u64, r: Rect, title: []const u8, open: *bool, right_text: ?[]const u8) bool {
        const hovered = r.contains(self.input.mouse_x, self.input.mouse_y) and self.clip.contains(self.input.mouse_x, self.input.mouse_y);
        if (hovered) self.state.hot_id = id;
        var toggled = false;
        if (hovered and self.input.mouse_pressed) {
            open.* = !open.*;
            toggled = true;
        }
        self.roundedRect(r, 4.0, if (hovered) Colors.bg_3 else Colors.bg_2, Colors.clear, 0);
        self.icon(if (open.*) .chevron_down else .chevron_right, r.x + 6.0, r.y + (r.h - 11.0) * 0.5, 11.0, Colors.text_mid);
        self.text(r.x + 22.0, r.y + (r.h - 12.0) * 0.5 - 1.0, title, 12.0, Colors.text_hi);
        if (right_text) |rt| {
            self.textRight(r.right() - 8.0, r.y + (r.h - 11.0) * 0.5 - 1.0, rt, 11.0, Colors.text_lo);
        }
        return toggled;
    }

    pub fn toggleSwitch(self: *UiContext, id: u64, r: Rect, label: []const u8, val: *bool) bool {
        const sw_w: f32 = 30.0;
        const sw_h: f32 = 16.0;
        const sw: Rect = .{ .x = r.right() - sw_w, .y = r.y + (r.h - sw_h) * 0.5, .w = sw_w, .h = sw_h };
        const hovered = sw.contains(self.input.mouse_x, self.input.mouse_y) or r.contains(self.input.mouse_x, self.input.mouse_y);
        if (hovered) self.state.hot_id = id;
        var changed = false;
        if (hovered and self.input.mouse_pressed and self.clip.contains(self.input.mouse_x, self.input.mouse_y)) {
            val.* = !val.*;
            changed = true;
        }
        self.text(r.x, r.y + (r.h - 11.5) * 0.5 - 1.0, label, 11.5, Colors.text_mid);
        const on = val.*;
        self.roundedRect(sw, sw_h * 0.5, if (on) Colors.accent else Colors.bg_3, if (on) Colors.accent else Colors.border_hi, 1.0);
        const kx = if (on) sw.right() - 14.0 else sw.x + 2.0;
        self.roundedRect(.{ .x = kx, .y = sw.y + 2.0, .w = 12.0, .h = 12.0 }, 6.0, Colors.white_btn, Colors.clear, 0);
        return changed;
    }

    pub fn sliderFloat(
        self: *UiContext,
        id: u64,
        r: Rect,
        label: []const u8,
        val: *f32,
        min_v: f32,
        max_v: f32,
        unit: []const u8,
        kelvin_bar: bool,
    ) bool {
        const label_w: f32 = 86.0;
        const val_w: f32 = 52.0;
        const unit_w: f32 = if (unit.len > 0) 20.0 else 0.0;
        const track_x = r.x + label_w;
        const track_w = @max(40.0, r.w - label_w - val_w - unit_w - 10.0);
        const track_hit: Rect = .{ .x = track_x - 4.0, .y = r.y, .w = track_w + 8.0, .h = r.h };

        const hovered = track_hit.contains(self.input.mouse_x, self.input.mouse_y) and self.clip.contains(self.input.mouse_x, self.input.mouse_y);
        if (hovered) self.state.hot_id = id;
        if (hovered and self.input.mouse_pressed) {
            self.state.active_id = id;
        }
        var changed = false;
        if (self.state.active_id == id and self.input.mouse_down) {
            const frac = std.math.clamp((self.input.mouse_x - track_x) / track_w, 0.0, 1.0);
            val.* = min_v + frac * (max_v - min_v);
            changed = true;
        }

        const t = std.math.clamp((val.* - min_v) / @max(max_v - min_v, 1e-5), 0.0, 1.0);
        self.text(r.x, r.y + (r.h - 11.5) * 0.5 - 1.0, label, 11.5, Colors.text_mid);

        const ty = r.y + r.h * 0.5 - 2.0;
        if (kelvin_bar) {
            self.gradientRect(.{ .x = track_x, .y = ty, .w = track_w, .h = 4.0 }, 2.0, 5, Colors.amber, Colors.accent);
        } else {
            self.roundedRect(.{ .x = track_x, .y = ty, .w = track_w, .h = 4.0 }, 2.0, Colors.bg_3, Colors.clear, 0);
            if (t > 0.01) {
                self.roundedRect(.{ .x = track_x, .y = ty, .w = track_w * t, .h = 4.0 }, 2.0, Colors.accent, Colors.clear, 0);
            }
        }
        const kx = track_x + track_w * t;
        self.roundedRect(.{ .x = kx - 5.5, .y = r.y + r.h * 0.5 - 5.5, .w = 11.0, .h = 11.0 }, 5.5, Colors.white_btn, Colors.bg_0, 1.0);

        const vbox: Rect = .{ .x = track_x + track_w + 8.0, .y = r.y + 1.0, .w = val_w, .h = r.h - 2.0 };
        self.roundedRect(vbox, 4.0, Colors.bg_0, Colors.border, 1.0);
        var buf: [24]u8 = undefined;
        const vtxt = std.fmt.bufPrint(&buf, "{d:.2}", .{val.*}) catch "0.00";
        self.text(vbox.x + 6.0, vbox.y + (vbox.h - 11.0) * 0.5 - 1.0, vtxt, 11.0, Colors.text_hi);
        if (unit.len > 0) {
            self.text(vbox.right() + 4.0, r.y + (r.h - 10.5) * 0.5 - 1.0, unit, 10.5, Colors.text_lo);
        }
        return changed;
    }

    /// Godot/Blender-style draggable numeric scrub box with colored axis indicator.
    pub fn dragFloat(
        self: *UiContext,
        id: u64,
        r: Rect,
        axis_label: []const u8,
        axis_color: [4]f32,
        val: *f32,
        speed: f32,
    ) bool {
        const hovered = r.contains(self.input.mouse_x, self.input.mouse_y) and self.clip.contains(self.input.mouse_x, self.input.mouse_y);
        if (hovered) self.state.hot_id = id;
        if (hovered and self.input.mouse_pressed) {
            self.state.active_id = id;
            self.state.drag_start_x = self.input.mouse_x;
            self.state.drag_start_val = val.*;
        }
        var changed = false;
        if (self.state.active_id == id and self.input.mouse_down) {
            const dx = self.input.mouse_x - self.state.drag_start_x;
            val.* = self.state.drag_start_val + dx * speed;
            changed = true;
        }

        const is_active = self.state.active_id == id;
        self.roundedRect(r, 4.0, Colors.bg_0, if (is_active) Colors.accent else if (hovered) Colors.border_hi else Colors.border, 1.0);
        // Colored axis accent bar on left edge
        self.roundedRect(.{ .x = r.x + 1.0, .y = r.y + 1.0, .w = 14.0, .h = r.h - 2.0 }, 3.0, .{ axis_color[0], axis_color[1], axis_color[2], 0.22 }, Colors.clear, 0);
        self.text(r.x + 5.0, r.y + (r.h - 10.5) * 0.5 - 1.0, axis_label, 10.5, axis_color);

        var buf: [24]u8 = undefined;
        const txt = std.fmt.bufPrint(&buf, "{d:.2}", .{val.*}) catch "0.00";
        self.text(r.x + 18.0, r.y + (r.h - 11.0) * 0.5 - 1.0, txt, 11.0, Colors.text_hi);
        return changed;
    }

    pub fn vec3Row(self: *UiContext, id_base: u64, r: Rect, label: []const u8, v: *[3]f32, speed: f32) bool {
        const label_w: f32 = 68.0;
        self.text(r.x, r.y + (r.h - 11.5) * 0.5 - 1.0, label, 11.5, Colors.text_mid);
        const gap: f32 = 4.0;
        const field_w = @max(42.0, (r.w - label_w - gap * 2.0) / 3.0);
        const x0 = r.x + label_w;
        var changed = false;
        if (self.dragFloat(id_base + 1, .{ .x = x0, .y = r.y, .w = field_w, .h = r.h }, "X", Colors.red, &v[0], speed)) changed = true;
        if (self.dragFloat(id_base + 2, .{ .x = x0 + field_w + gap, .y = r.y, .w = field_w, .h = r.h }, "Y", Colors.emerald, &v[1], speed)) changed = true;
        if (self.dragFloat(id_base + 3, .{ .x = x0 + (field_w + gap) * 2.0, .y = r.y, .w = field_w, .h = r.h }, "Z", Colors.accent, &v[2], speed)) changed = true;
        return changed;
    }

    pub fn treeRow(
        self: *UiContext,
        id: u64,
        r: Rect,
        depth: u32,
        has_children: bool,
        expanded: *bool,
        selected: bool,
        ic: icons.Icon,
        icon_color: [4]f32,
        label: []const u8,
        right_tag: ?[]const u8,
    ) TreeAction {
        const hovered = r.contains(self.input.mouse_x, self.input.mouse_y) and self.clip.contains(self.input.mouse_x, self.input.mouse_y);
        if (hovered) self.state.hot_id = id;

        const indent = @as(f32, @floatFromInt(depth)) * 16.0;
        const chev_r: Rect = .{ .x = r.x + 4.0 + indent, .y = r.y, .w = 18.0, .h = r.h };

        var action: TreeAction = .none;
        if (hovered and self.input.mouse_pressed) {
            if (has_children and chev_r.contains(self.input.mouse_x, self.input.mouse_y)) {
                expanded.* = !expanded.*;
                action = .toggled;
            } else {
                action = .clicked;
            }
        }

        if (selected) {
            self.roundedRect(r, 4.0, Colors.accent_dim, Colors.accent_mid, 1.0);
        } else if (hovered) {
            self.roundedRect(r, 4.0, Colors.bg_2, Colors.clear, 0);
        }

        if (has_children) {
            self.icon(if (expanded.*) .chevron_down else .chevron_right, chev_r.x + 3.0, r.y + (r.h - 10.0) * 0.5, 10.0, Colors.text_lo);
        }
        const ix = r.x + 22.0 + indent;
        self.icon(ic, ix, r.y + (r.h - 13.0) * 0.5, 13.0, icon_color);
        self.text(ix + 18.0, r.y + (r.h - 11.5) * 0.5 - 1.0, label, 11.5, if (selected) Colors.text_hi else Colors.text_mid);
        if (right_tag) |tag| {
            self.textRight(r.right() - 8.0, r.y + (r.h - 10.5) * 0.5 - 1.0, tag, 10.5, Colors.text_lo);
        }
        return action;
    }

    pub fn badge(self: *UiContext, r: Rect, label: []const u8, bg: [4]f32, fg: [4]f32) void {
        self.roundedRect(r, 4.0, bg, Colors.clear, 0);
        self.textCentered(r, label, 10.5, fg);
    }

    pub fn searchField(self: *UiContext, r: Rect, placeholder: []const u8) void {
        self.roundedRect(r, 5.0, Colors.bg_0, Colors.border, 1.0);
        self.icon(.search, r.x + 8.0, r.y + (r.h - 12.0) * 0.5, 12.0, Colors.text_lo);
        self.text(r.x + 26.0, r.y + (r.h - 11.0) * 0.5 - 1.0, placeholder, 11.0, Colors.text_lo);
    }

    /// Draggable vertical splitter adjusting `size` horizontally.
    pub fn splitterV(self: *UiContext, id: u64, r: Rect, size: *f32, min_v: f32, max_v: f32, invert: bool) void {
        const hovered = r.contains(self.input.mouse_x, self.input.mouse_y);
        if (hovered) self.state.hot_id = id;
        if (hovered and self.input.mouse_pressed) {
            self.state.active_id = id;
            self.state.drag_start_x = self.input.mouse_x;
            self.state.drag_start_val = size.*;
        }
        if (self.state.active_id == id and self.input.mouse_down) {
            const dx = self.input.mouse_x - self.state.drag_start_x;
            const delta = if (invert) -dx else dx;
            size.* = std.math.clamp(self.state.drag_start_val + delta, min_v, max_v);
        }
        const cx = r.x + r.w * 0.5;
        const col = if (self.state.active_id == id) Colors.accent else if (hovered) Colors.border_hi else Colors.border;
        self.roundedRect(.{ .x = cx, .y = r.y, .w = if (hovered or self.state.active_id == id) 2.0 else 1.0, .h = r.h }, 0, col, Colors.clear, 0);
    }

    /// Draggable horizontal splitter adjusting `size` vertically.
    pub fn splitterH(self: *UiContext, id: u64, r: Rect, size: *f32, min_v: f32, max_v: f32, invert: bool) void {
        const hovered = r.contains(self.input.mouse_x, self.input.mouse_y);
        if (hovered) self.state.hot_id = id;
        if (hovered and self.input.mouse_pressed) {
            self.state.active_id = id;
            self.state.drag_start_y = self.input.mouse_y;
            self.state.drag_start_val = size.*;
        }
        if (self.state.active_id == id and self.input.mouse_down) {
            const dy = self.input.mouse_y - self.state.drag_start_y;
            const delta = if (invert) -dy else dy;
            size.* = std.math.clamp(self.state.drag_start_val + delta, min_v, max_v);
        }
        const cy = r.y + r.h * 0.5;
        const col = if (self.state.active_id == id) Colors.accent else if (hovered) Colors.border_hi else Colors.border;
        self.roundedRect(.{ .x = r.x, .y = cy, .w = r.w, .h = if (hovered or self.state.active_id == id) 2.0 else 1.0 }, 0, col, Colors.clear, 0);
    }
};
