const std = @import("std");
const core = @import("core");
const Arena = core.memory.Arena;
const clay = @import("clay_c");
const model = @import("model.zig");
const font_mod = @import("font.zig");
const icons = @import("icons.zig");
const widgets = @import("widgets.zig");

pub const c = clay;
pub const Colors = widgets.Colors;
pub const ButtonVariant = widgets.ButtonVariant;
pub const TreeAction = widgets.TreeAction;
pub const UiInput = widgets.UiInput;

/// Optional SDF surface extensions attached via `Clay_ElementDeclaration.userData`.
pub const SurfaceExtra = struct {
    shadow_rgba: [4]f32 = .{ 0, 0, 0, 0 },
    shadow_blur: f32 = 0,
    shadow_offset_y: f32 = 0,
    vibrancy_amount: f32 = 0,
};

/// Custom render command payloads dispatched from `CLAY_RENDER_COMMAND_TYPE_CUSTOM`
/// directly into Kestrel's Vulkan 2D SDF (`ui_sdf`) and NanoSVG (`ui_vector`) pipelines.
pub const CustomElement = union(enum) {
    icon: struct {
        ic: icons.Icon,
        color: [4]f32,
    },
    gradient: struct {
        top: [4]f32,
        bottom: [4]f32,
        radius: f32,
        sun_azim_deg: f32 = -1.0,
        sun_elev_deg: f32 = -1.0,
    },
    dot: struct {
        color: [4]f32,
    },
    gizmo: void,
    slider_track: struct {
        norm: f32,
        active: bool,
    },
    timeline_bar: struct {
        k0: f32,
        k1: f32,
        playhead: f32,
        color: [4]f32,
    },
};

pub fn color(rgba: [4]f32) clay.Clay_Color {
    return .{ .r = rgba[0], .g = rgba[1], .b = rgba[2], .a = rgba[3] };
}

pub fn radiusAll(r: f32) clay.Clay_CornerRadius {
    return .{ .topLeft = r, .topRight = r, .bottomLeft = r, .bottomRight = r };
}

pub fn padAll(p: u16) clay.Clay_Padding {
    return .{ .left = p, .right = p, .top = p, .bottom = p };
}

pub fn padXY(x: u16, y: u16) clay.Clay_Padding {
    return .{ .left = x, .right = x, .top = y, .bottom = y };
}

pub fn sizingFixed(px: f32) clay.Clay_SizingAxis {
    return .{
        .size = .{ .minMax = .{ .min = px, .max = px } },
        .type = @intCast(clay.CLAY__SIZING_TYPE_FIXED),
    };
}

pub fn sizingGrow(min_px: f32, max_px: f32) clay.Clay_SizingAxis {
    return .{
        .size = .{ .minMax = .{ .min = min_px, .max = max_px } },
        .type = @intCast(clay.CLAY__SIZING_TYPE_GROW),
    };
}

pub fn sizingFit(min_px: f32, max_px: f32) clay.Clay_SizingAxis {
    return .{
        .size = .{ .minMax = .{ .min = min_px, .max = max_px } },
        .type = @intCast(clay.CLAY__SIZING_TYPE_FIT),
    };
}

pub fn sizingPercent(p: f32) clay.Clay_SizingAxis {
    return .{
        .size = .{ .percent = p },
        .type = @intCast(clay.CLAY__SIZING_TYPE_PERCENT),
    };
}

pub fn clayStr(s: []const u8) clay.Clay_String {
    return .{
        .isStaticallyAllocated = false,
        .length = @intCast(s.len),
        .chars = if (s.len > 0) s.ptr else "",
    };
}

pub fn idStr(label: []const u8) clay.Clay_ElementId {
    return clay.Clay_GetElementId(clayStr(label));
}

pub fn idIdx(label: []const u8, index: u32) clay.Clay_ElementId {
    return clay.Clay_GetElementIdWithIndex(clayStr(label), index);
}

fn clayErrorHandler(err: clay.Clay_ErrorData) callconv(.c) void {
    _ = err;
}

fn measureTextCallback(
    slice: clay.Clay_StringSlice,
    config: [*c]clay.Clay_TextElementConfig,
    user_data: ?*anyopaque,
) callconv(.c) clay.Clay_Dimensions {
    const len: usize = if (slice.length > 0) @intCast(slice.length) else 0;
    const font_size: f32 = if (config != null and config.*.fontSize > 0)
        @floatFromInt(config.*.fontSize)
    else
        12.0;
    const line_h: f32 = if (config != null and config.*.lineHeight > 0)
        @floatFromInt(config.*.lineHeight)
    else
        font_size * 1.25;

    if (len == 0) return .{ .width = 0, .height = line_h };
    const text = slice.chars[0..len];

    if (user_data) |ptr| {
        const font: *const font_mod.FontAtlas = @ptrCast(@alignCast(ptr));
        if (font.is_truetype) {
            const scale = font_size / font_mod.baked_pixel_height;
            var w: f32 = 0;
            for (text) |ch| {
                if (ch < font_mod.first_char or ch >= font_mod.first_char + font_mod.char_count) {
                    w += font_size * 0.35;
                } else {
                    w += font.baked[ch - font_mod.first_char].xadvance * scale;
                }
            }
            return .{ .width = w, .height = line_h };
        }
    }
    return .{ .width = @as(f32, @floatFromInt(len)) * font_size * 0.56, .height = line_h };
}

/// Zero-allocation-per-frame Clay v0.14 layout engine & Vulkan 2D SDF renderer bridge.
pub const ClayContext = struct {
    clay_ctx: *clay.Clay_Context,
    arena_mem: []u8,

    // Per-frame zero-alloc scratch pools (reset on `beginLayout`, valid until `endLayoutAndEmit`)
    frame_text: [24576]u8 = undefined,
    frame_text_len: usize = 0,
    custom_cmds: [768]CustomElement = undefined,
    custom_cmd_count: usize = 0,
    surface_extras: [128]SurfaceExtra = undefined,
    surface_extra_count: usize = 0,

    // Pointer & active drag state
    input: UiInput = .{},
    viewport: [2]f32 = .{ 1280, 720 },
    active_id: u32 = 0,
    focused_id: u32 = 0,
    focus_claimed_this_frame: bool = false,
    caret_timer: f32 = 0,
    drag_start_x: f32 = 0,
    drag_start_y: f32 = 0,
    drag_start_val: f32 = 0,

    // Live diagnostics
    last_command_count: u32 = 0,

    pub fn init(persistent: *Arena, font: ?*const font_mod.FontAtlas) !ClayContext {
        const min_bytes: usize = @intCast(clay.Clay_MinMemorySize());
        const arena_mem = try persistent.allocSlice(u8, min_bytes);
        @memset(arena_mem, 0);

        const clay_arena = clay.Clay_CreateArenaWithCapacityAndMemory(arena_mem.len, arena_mem.ptr);
        const ctx = clay.Clay_Initialize(
            clay_arena,
            .{ .width = 1280, .height = 720 },
            .{ .errorHandlerFunction = clayErrorHandler, .userData = null },
        ) orelse return error.ClayInitFailed;

        clay.Clay_SetCurrentContext(ctx);
        clay.Clay_SetMeasureTextFunction(measureTextCallback, if (font) |f| @constCast(@ptrCast(f)) else null);

        return .{
            .clay_ctx = ctx,
            .arena_mem = arena_mem,
        };
    }

    /// Re-bind `FontAtlas` pointer (important after struct move on return from `KestrelEditor.init`).
    pub fn bindFont(self: *ClayContext, font: *const font_mod.FontAtlas) void {
        clay.Clay_SetCurrentContext(self.clay_ctx);
        clay.Clay_SetMeasureTextFunction(measureTextCallback, @constCast(@ptrCast(font)));
    }

    pub fn beginLayout(self: *ClayContext, viewport: [2]f32, input: UiInput, dt: f32) void {
        self.frame_text_len = 0;
        self.custom_cmd_count = 0;
        self.surface_extra_count = 0;
        self.input = input;
        self.viewport = viewport;
        self.focus_claimed_this_frame = false;
        self.caret_timer += if (dt > 0 and dt < 0.25) dt else (1.0 / 60.0);
        if (self.caret_timer >= 1.0) self.caret_timer -= 1.0;

        clay.Clay_SetCurrentContext(self.clay_ctx);
        clay.Clay_SetLayoutDimensions(.{ .width = viewport[0], .height = viewport[1] });
        clay.Clay_SetPointerState(.{ .x = input.mouse_x, .y = input.mouse_y }, input.mouse_down);
        clay.Clay_UpdateScrollContainers(
            false,
            .{ .x = 0, .y = input.wheel_y * 28.0 },
            if (dt > 0) dt else (1.0 / 60.0),
        );
        clay.Clay_BeginLayout();
    }

    /// Allocates a formatted string in the per-frame scratch buffer (zero heap allocs).
    pub fn fmt(self: *ClayContext, comptime format: []const u8, args: anytype) []const u8 {
        const rem = self.frame_text[self.frame_text_len..];
        const s = std.fmt.bufPrint(rem, format, args) catch return "";
        self.frame_text_len += s.len;
        return s;
    }

    pub fn pushCustom(self: *ClayContext, elem: CustomElement) ?*anyopaque {
        if (self.custom_cmd_count >= self.custom_cmds.len) return null;
        const slot = &self.custom_cmds[self.custom_cmd_count];
        slot.* = elem;
        self.custom_cmd_count += 1;
        return @ptrCast(slot);
    }

    pub fn pushExtra(self: *ClayContext, extra: SurfaceExtra) ?*anyopaque {
        if (self.surface_extra_count >= self.surface_extras.len) return null;
        const slot = &self.surface_extras[self.surface_extra_count];
        slot.* = extra;
        self.surface_extra_count += 1;
        return @ptrCast(slot);
    }

    pub fn open(self: *ClayContext, elem_id: ?clay.Clay_ElementId, decl: clay.Clay_ElementDeclaration) void {
        _ = self;
        if (elem_id) |eid| {
            clay.Clay__OpenElementWithId(eid);
        } else {
            clay.Clay__OpenElement();
        }
        clay.Clay__ConfigureOpenElementPtr(&decl);
    }

    pub fn close(self: *ClayContext) void {
        _ = self;
        clay.Clay__CloseElement();
    }

    pub fn text(self: *ClayContext, s: []const u8, font_size: u16, rgba: [4]f32) void {
        _ = self;
        clay.Clay__OpenTextElement(clayStr(s), .{
            .userData = null,
            .textColor = color(rgba),
            .fontId = 0,
            .fontSize = font_size,
            .letterSpacing = 0,
            .lineHeight = @intFromFloat(@as(f32, @floatFromInt(font_size)) * 1.25),
            .wrapMode = @intCast(clay.CLAY_TEXT_WRAP_NONE),
            .textAlignment = @intCast(clay.CLAY_TEXT_ALIGN_LEFT),
        });
    }

    pub fn icon(self: *ClayContext, ic: icons.Icon, size_px: f32, rgba: [4]f32) void {
        self.open(null, .{
            .layout = .{
                .sizing = .{ .width = sizingFixed(size_px), .height = sizingFixed(size_px) },
            },
            .custom = .{ .customData = self.pushCustom(.{ .icon = .{ .ic = ic, .color = rgba } }) },
        });
        self.close();
    }

    pub fn dot(self: *ClayContext, diameter: f32, rgba: [4]f32) void {
        self.open(null, .{
            .layout = .{
                .sizing = .{ .width = sizingFixed(diameter), .height = sizingFixed(diameter) },
            },
            .custom = .{ .customData = self.pushCustom(.{ .dot = .{ .color = rgba } }) },
        });
        self.close();
    }

    pub fn spacer(self: *ClayContext) void {
        self.open(null, .{
            .layout = .{
                .sizing = .{ .width = sizingGrow(0, 0), .height = sizingFixed(1) },
            },
        });
        self.close();
    }

    pub fn dividerH(self: *ClayContext) void {
        self.open(null, .{
            .layout = .{
                .sizing = .{ .width = sizingGrow(0, 0), .height = sizingFixed(1) },
            },
            .backgroundColor = color(Colors.border),
        });
        self.close();
    }

    pub fn dividerV(self: *ClayContext, h: f32) void {
        self.open(null, .{
            .layout = .{
                .sizing = .{ .width = sizingFixed(1), .height = sizingFixed(h) },
            },
            .backgroundColor = color(Colors.border),
        });
        self.close();
    }

    pub fn hovered(self: *ClayContext, elem_id: clay.Clay_ElementId) bool {
        _ = self;
        return clay.Clay_PointerOver(elem_id);
    }

    pub fn clicked(self: *ClayContext, elem_id: clay.Clay_ElementId) bool {
        const over = clay.Clay_PointerOver(elem_id);
        if (over and self.input.mouse_pressed) {
            self.active_id = elem_id.id;
        }
        return self.active_id == elem_id.id and self.input.mouse_released and over;
    }

    // =========================================================================
    // High-Level shadcn / Unity Components Built Directly on Clay Layout
    // =========================================================================

    pub fn badge(self: *ClayContext, label: []const u8, bg: [4]f32, fg: [4]f32) void {
        self.open(null, .{
            .layout = .{
                .sizing = .{ .width = sizingFit(0, 0), .height = sizingFixed(18) },
                .padding = padXY(6, 0),
                .childAlignment = .{ .x = @intCast(clay.CLAY_ALIGN_X_CENTER), .y = @intCast(clay.CLAY_ALIGN_Y_CENTER) },
            },
            .backgroundColor = color(bg),
            .cornerRadius = radiusAll(3),
        });
        self.text(label, 10, fg);
        self.close();
    }

    pub fn button(
        self: *ClayContext,
        elem_id: clay.Clay_ElementId,
        label: []const u8,
        ic: ?icons.Icon,
        variant: ButtonVariant,
        width_px: ?f32,
        height_px: f32,
    ) bool {
        const over = self.hovered(elem_id);
        const pressed = self.active_id == elem_id.id and self.input.mouse_down;

        const bg: [4]f32 = switch (variant) {
            .primary => if (pressed) Colors.accent_dim else if (over) Colors.accent_mid else Colors.accent,
            .secondary => if (pressed) Colors.accent else if (over) Colors.bg_4 else Colors.bg_3,
            .ghost => if (over) Colors.bg_3 else Colors.clear,
            .active => Colors.bg_4,
            .danger => if (over) Colors.red_bg else Colors.bg_3,
        };
        const bd: [4]f32 = switch (variant) {
            .ghost => Colors.clear,
            .active => Colors.border_hi,
            .primary => Colors.accent,
            else => Colors.border,
        };
        const fg = switch (variant) {
            .primary => Colors.text_hi,
            .active => Colors.text_hi,
            .danger => Colors.text_hi,
            else => if (over) Colors.text_hi else Colors.text_mid,
        };

        self.open(elem_id, .{
            .layout = .{
                .sizing = .{
                    .width = if (width_px) |wp| sizingFixed(wp) else sizingFit(0, 0),
                    .height = sizingFixed(height_px),
                },
                .padding = padXY(8, 0),
                .childGap = 5,
                .childAlignment = .{ .x = @intCast(clay.CLAY_ALIGN_X_CENTER), .y = @intCast(clay.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(clay.CLAY_LEFT_TO_RIGHT),
            },
            .backgroundColor = color(bg),
            .cornerRadius = radiusAll(2),
            .border = if (bd[3] > 0.001) .{
                .color = color(bd),
                .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 },
            } else .{},
        });
        if (ic) |icon_val| {
            self.icon(icon_val, 13, fg);
        }
        if (label.len > 0) {
            self.text(label, 11, fg);
        }
        self.close();

        return self.clicked(elem_id);
    }

    pub fn iconButton(self: *ClayContext, elem_id: clay.Clay_ElementId, ic: icons.Icon, active: bool, size_px: f32) bool {
        return self.button(elem_id, "", ic, if (active) .active else .secondary, size_px, size_px);
    }

    pub fn tabBar(self: *ClayContext, id_prefix: []const u8, labels: []const []const u8, active_idx: *u8) bool {
        var changed = false;
        self.open(null, .{
            .layout = .{
                .sizing = .{ .width = sizingGrow(0, 0), .height = sizingFixed(26) },
                .padding = .{ .left = 6, .right = 6, .top = 2, .bottom = 0 },
                .childGap = 2,
                .childAlignment = .{ .x = @intCast(clay.CLAY_ALIGN_X_LEFT), .y = @intCast(clay.CLAY_ALIGN_Y_BOTTOM) },
                .layoutDirection = @intCast(clay.CLAY_LEFT_TO_RIGHT),
            },
            .backgroundColor = color(Colors.bg_0),
        });
        for (labels, 0..) |lbl, i| {
            const tid = idIdx(id_prefix, @intCast(i));
            const is_act = active_idx.* == @as(u8, @intCast(i));
            const over = self.hovered(tid);

            self.open(tid, .{
                .layout = .{
                    .sizing = .{ .width = sizingFit(0, 0), .height = sizingFixed(19) },
                    .padding = padXY(10, 0),
                    .childAlignment = .{ .x = @intCast(clay.CLAY_ALIGN_X_CENTER), .y = @intCast(clay.CLAY_ALIGN_Y_CENTER) },
                },
                .backgroundColor = color(if (is_act) Colors.bg_1 else if (over) Colors.bg_2 else Colors.clear),
                .cornerRadius = .{ .topLeft = 4, .topRight = 4, .bottomLeft = 0, .bottomRight = 0 },
            });
            self.text(lbl, 11, if (is_act or over) Colors.text_hi else Colors.text_mid);
            self.close();

            if (self.clicked(tid)) {
                active_idx.* = @intCast(i);
                changed = true;
            }
        }
        self.close();
        return changed;
    }

    pub fn searchField(self: *ClayContext, placeholder: []const u8, width_axis: clay.Clay_SizingAxis) void {
        self.open(null, .{
            .layout = .{
                .sizing = .{ .width = width_axis, .height = sizingFixed(19) },
                .padding = padXY(8, 0),
                .childGap = 6,
                .childAlignment = .{ .x = @intCast(clay.CLAY_ALIGN_X_LEFT), .y = @intCast(clay.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(clay.CLAY_LEFT_TO_RIGHT),
            },
            .backgroundColor = color(Colors.bg_0),
            .cornerRadius = radiusAll(2),
            .border = .{
                .color = color(Colors.border),
                .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 },
            },
        });
        self.icon(.search, 12, Colors.text_lo);
        self.text(placeholder, 11, Colors.text_lo);
        self.close();
    }

    pub const TextInputResult = struct {
        changed: bool = false,
        submitted: bool = false,
    };

    /// Interactive single-line text input (zero per-frame heap allocations).
    /// Supports typing via `WM_CHAR`, Backspace, Enter, Escape, and Ctrl+V clipboard paste.
    pub fn textInput(
        self: *ClayContext,
        elem_id: clay.Clay_ElementId,
        buf: []u8,
        len: *usize,
        placeholder: []const u8,
        leading_icon: ?icons.Icon,
        width_axis: clay.Clay_SizingAxis,
        height_px: f32,
    ) TextInputResult {
        var res: TextInputResult = .{};
        const over = self.hovered(elem_id);
        if (over and self.input.mouse_pressed) {
            self.focused_id = elem_id.id;
            self.focus_claimed_this_frame = true;
            self.caret_timer = 0;
        }
        const is_focused = (self.focused_id == elem_id.id);

        if (is_focused) {
            if (self.input.ctrl_v_pressed and self.input.paste_text.len > 0) {
                for (self.input.paste_text) |ch| {
                    if (ch == '\r' or ch == '\n') break;
                    if (ch >= 0x20 and len.* < buf.len) {
                        buf[len.*] = ch;
                        len.* += 1;
                        res.changed = true;
                    }
                }
            }
            for (self.input.typed_chars[0..self.input.typed_count]) |cp| {
                if (cp == 8) { // Backspace
                    if (len.* > 0) {
                        // Trim UTF-8 continuation bytes cleanly.
                        len.* -= 1;
                        while (len.* > 0 and (buf[len.*] & 0xC0) == 0x80) : (len.* -= 1) {}
                        res.changed = true;
                        self.caret_timer = 0;
                    }
                } else if (cp == 13) { // Enter
                    res.submitted = true;
                    self.focused_id = 0;
                } else if (cp == 27) { // Escape
                    self.focused_id = 0;
                } else if (cp >= 0x20 and cp != 0x7F and cp <= 0x10FFFF) {
                    var enc: [4]u8 = undefined;
                    if (std.unicode.utf8Encode(@intCast(cp), &enc)) |n| {
                        if (len.* + n <= buf.len) {
                            @memcpy(buf[len.* .. len.* + n], enc[0..n]);
                            len.* += n;
                            res.changed = true;
                            self.caret_timer = 0;
                        }
                    } else |_| {}
                }
            }
        }

        const bd = if (is_focused) Colors.accent else if (over) Colors.border_hi else Colors.border;
        self.open(elem_id, .{
            .layout = .{
                .sizing = .{ .width = width_axis, .height = sizingFixed(height_px) },
                .padding = padXY(8, 0),
                .childGap = 6,
                .childAlignment = .{ .x = @intCast(clay.CLAY_ALIGN_X_LEFT), .y = @intCast(clay.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(clay.CLAY_LEFT_TO_RIGHT),
            },
            .backgroundColor = color(Colors.bg_0),
            .cornerRadius = radiusAll(3),
            .border = .{
                .color = color(bd),
                .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 },
            },
            .clip = .{ .horizontal = true, .vertical = true },
        });
        if (leading_icon) |ic| {
            self.icon(ic, 12, if (is_focused) Colors.accent_mid else Colors.text_lo);
        }
        const slice = buf[0..len.*];
        if (slice.len == 0 and !is_focused) {
            self.text(placeholder, 11, Colors.text_lo);
        } else {
            const show_caret = is_focused and self.caret_timer < 0.55;
            const display = if (show_caret) self.fmt("{s}|", .{slice}) else slice;
            self.text(display, 11, Colors.text_hi);
        }
        self.spacer();
        if (len.* > 0) {
            const clr_id = clay.Clay_GetElementIdWithIndex(clayStr("txtClr"), elem_id.id);
            if (self.button(clr_id, "", .close, .ghost, 18, 18)) {
                len.* = 0;
                res.changed = true;
            }
        }
        self.close();
        return res;
    }

    /// Compact horizontal progress bar rendered via Clay SDF containers.
    pub fn progressBar(self: *ClayContext, fraction: f32, fill_rgba: [4]f32, height_px: f32) void {
        const clamped = std.math.clamp(fraction, 0.0, 1.0);
        self.open(null, .{
            .layout = .{
                .sizing = .{ .width = sizingGrow(0, 0), .height = sizingFixed(height_px) },
                .layoutDirection = @intCast(clay.CLAY_LEFT_TO_RIGHT),
            },
            .backgroundColor = color(Colors.bg_0),
            .cornerRadius = radiusAll(height_px * 0.5),
            .border = .{
                .color = color(Colors.border),
                .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 },
            },
        });
        if (clamped > 0.005) {
            self.open(null, .{
                .layout = .{
                    .sizing = .{ .width = sizingPercent(clamped), .height = sizingGrow(0, 0) },
                },
                .backgroundColor = color(fill_rgba),
                .cornerRadius = radiusAll(height_px * 0.5),
            });
            self.close();
        }
        self.close();
    }

    pub fn sectionHeader(
        self: *ClayContext,
        elem_id: clay.Clay_ElementId,
        title: []const u8,
        expanded: *bool,
        right_badge: ?[]const u8,
    ) bool {
        const over = self.hovered(elem_id);
        self.open(elem_id, .{
            .layout = .{
                .sizing = .{ .width = sizingGrow(0, 0), .height = sizingFixed(19) },
                .padding = padXY(6, 0),
                .childGap = 6,
                .childAlignment = .{ .x = @intCast(clay.CLAY_ALIGN_X_LEFT), .y = @intCast(clay.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(clay.CLAY_LEFT_TO_RIGHT),
            },
            .backgroundColor = color(if (over) Colors.bg_4 else Colors.bg_2),
            .cornerRadius = radiusAll(1),
        });
        self.icon(if (expanded.*) .chevron_down else .chevron_right, 11, Colors.text_lo);
        self.text(title, 11, Colors.text_hi);
        self.spacer();
        if (right_badge) |rb| {
            self.text(rb, 10, Colors.text_lo);
        }
        self.close();

        if (self.clicked(elem_id)) {
            expanded.* = !expanded.*;
            return true;
        }
        return false;
    }

    pub fn toggleSwitch(self: *ClayContext, elem_id: clay.Clay_ElementId, label: []const u8, value: *bool) bool {
        const over = self.hovered(elem_id);
        self.open(elem_id, .{
            .layout = .{
                .sizing = .{ .width = if (label.len > 0) sizingGrow(0, 0) else sizingFixed(32), .height = sizingFixed(19) },
                .childGap = 8,
                .childAlignment = .{ .x = @intCast(clay.CLAY_ALIGN_X_LEFT), .y = @intCast(clay.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(clay.CLAY_LEFT_TO_RIGHT),
            },
        });
        if (label.len > 0) {
            self.text(label, 11, if (over) Colors.text_hi else Colors.text_mid);
            self.spacer();
        }
        // Authentic Blender 14x14 Checkbox
        self.open(null, .{
            .layout = .{
                .sizing = .{ .width = sizingFixed(12), .height = sizingFixed(12) },
                .childAlignment = .{ .x = @intCast(clay.CLAY_ALIGN_X_CENTER), .y = @intCast(clay.CLAY_ALIGN_Y_CENTER) },
            },
            .backgroundColor = color(if (value.*) Colors.accent else Colors.bg_4),
            .cornerRadius = radiusAll(3),
            .border = .{
                .color = color(if (over) Colors.border_hi else Colors.bg_0),
                .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 },
            },
        });
        if (value.*) {
            self.icon(.check, 10, Colors.text_hi);
        }
        self.close();
        self.close();

        if (self.clicked(elem_id)) {
            value.* = !value.*;
            return true;
        }
        return false;
    }

    pub fn sliderFloat(
        self: *ClayContext,
        elem_id: clay.Clay_ElementId,
        label: []const u8,
        value: *f32,
        min_v: f32,
        max_v: f32,
        suffix: []const u8,
        integer: bool,
    ) bool {
        var changed = false;
        const track_id = clay.Clay_GetElementIdWithIndex(clayStr("trk"), elem_id.id);
        const over = self.hovered(track_id) or self.hovered(elem_id);
        if (over and self.input.mouse_pressed) {
            self.active_id = elem_id.id;
        }
        if (self.active_id == elem_id.id and self.input.mouse_down) {
            const data = clay.Clay_GetElementData(track_id);
            if (data.found and data.boundingBox.width > 1.0) {
                const t = std.math.clamp((self.input.mouse_x - data.boundingBox.x) / data.boundingBox.width, 0.0, 1.0);
                const nv = min_v + t * (max_v - min_v);
                const snapped = if (integer) @round(nv) else nv;
                if (@abs(snapped - value.*) > 1e-4) {
                    value.* = snapped;
                    changed = true;
                }
            }
        }

        const norm = std.math.clamp((value.* - min_v) / @max(max_v - min_v, 1e-5), 0.0, 1.0);
        const val_txt = if (integer)
            self.fmt("{d:.0}{s}", .{ value.*, suffix })
        else
            self.fmt("{d:.1}{s}", .{ value.*, suffix });

        self.open(elem_id, .{
            .layout = .{
                .sizing = .{ .width = sizingGrow(0, 0), .height = sizingFixed(19) },
                .childGap = 8,
                .childAlignment = .{ .x = @intCast(clay.CLAY_ALIGN_X_LEFT), .y = @intCast(clay.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(clay.CLAY_LEFT_TO_RIGHT),
            },
        });
        // Fixed label column
        self.open(null, .{
            .layout = .{ .sizing = .{ .width = sizingFixed(82), .height = sizingFixed(20) }, .childAlignment = .{ .y = @intCast(clay.CLAY_ALIGN_Y_CENTER) } },
        });
        self.text(label, 11, Colors.text_mid);
        self.close();

        // shadcn Slider Track + Circular White Thumb
        self.open(track_id, .{
            .layout = .{
                .sizing = .{ .width = sizingGrow(48, 0), .height = sizingFixed(16) },
            },
            .custom = .{ .customData = self.pushCustom(.{ .slider_track = .{
                .norm = norm,
                .active = (self.active_id == elem_id.id or over),
            } }) },
        });
        self.close();

        // Value readout
        self.open(null, .{
            .layout = .{
                .sizing = .{ .width = sizingFixed(48), .height = sizingFixed(20) },
                .childAlignment = .{ .x = @intCast(clay.CLAY_ALIGN_X_RIGHT), .y = @intCast(clay.CLAY_ALIGN_Y_CENTER) },
            },
        });
        self.text(val_txt, 10, Colors.text_hi);
        self.close();

        self.close();
        return changed;
    }

    pub fn vec3Row(self: *ClayContext, id_prefix: []const u8, label: []const u8, vec: *[3]f32, step: f32) bool {
        var changed = false;
        const axis_names = [3][]const u8{ "X", "Y", "Z" };
        const axis_cols = [3][4]f32{ Colors.red, Colors.emerald, Colors.cyan };

        self.open(null, .{
            .layout = .{
                .sizing = .{ .width = sizingGrow(0, 0), .height = sizingFixed(19) },
                .childGap = 6,
                .childAlignment = .{ .x = @intCast(clay.CLAY_ALIGN_X_LEFT), .y = @intCast(clay.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(clay.CLAY_LEFT_TO_RIGHT),
            },
        });
        self.open(null, .{
            .layout = .{ .sizing = .{ .width = sizingFixed(56), .height = sizingFixed(20) }, .childAlignment = .{ .y = @intCast(clay.CLAY_ALIGN_Y_CENTER) } },
        });
        self.text(label, 11, Colors.text_mid);
        self.close();

        for (0..3) |i| {
            const aid = idIdx(id_prefix, @intCast(i));
            const over = self.hovered(aid);
            if (over and self.input.mouse_pressed) {
                self.active_id = aid.id;
                self.drag_start_x = self.input.mouse_x;
                self.drag_start_val = vec[i];
            }
            if (self.active_id == aid.id and self.input.mouse_down) {
                const nv = self.drag_start_val + (self.input.mouse_x - self.drag_start_x) * step;
                if (@abs(nv - vec[i]) > 1e-4) {
                    vec[i] = nv;
                    changed = true;
                }
            }

            self.open(aid, .{
                .layout = .{
                    .sizing = .{ .width = sizingGrow(0, 0), .height = sizingFixed(19) },
                    .padding = .{ .left = 4, .right = 5, .top = 0, .bottom = 0 },
                    .childGap = 4,
                    .childAlignment = .{ .x = @intCast(clay.CLAY_ALIGN_X_LEFT), .y = @intCast(clay.CLAY_ALIGN_Y_CENTER) },
                    .layoutDirection = @intCast(clay.CLAY_LEFT_TO_RIGHT),
                },
                .backgroundColor = color(if (self.active_id == aid.id) Colors.bg_3 else Colors.bg_0),
                .cornerRadius = radiusAll(1),
                .border = .{
                    .color = color(if (self.active_id == aid.id) Colors.accent else if (over) Colors.border_hi else Colors.border),
                    .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 },
                },
            });
            // Axis color strip
            self.open(null, .{
                .layout = .{ .sizing = .{ .width = sizingFixed(3), .height = sizingFixed(14) } },
                .backgroundColor = color(axis_cols[i]),
                .cornerRadius = radiusAll(1.5),
            });
            self.close();
            self.text(axis_names[i], 10, Colors.text_lo);
            self.text(self.fmt("{d:.1}", .{vec[i]}), 10, Colors.text_hi);
            self.close();
        }
        self.close();
        return changed;
    }

    pub fn treeRow(
        self: *ClayContext,
        elem_id: clay.Clay_ElementId,
        depth: u32,
        has_children: bool,
        expanded: *bool,
        selected: bool,
        ic: icons.Icon,
        tint: [4]f32,
        label: []const u8,
        right_tag: ?[]const u8,
    ) TreeAction {
        const over = self.hovered(elem_id);
        const bg = if (selected) Colors.accent_dim else if (over) Colors.bg_4 else Colors.clear;
        const indent: u16 = 6 + @as(u16, @intCast(@min(depth, 16))) * 14;
        const chev_id = clay.Clay_GetElementIdWithIndex(clayStr("chv"), elem_id.id);

        self.open(elem_id, .{
            .layout = .{
                .sizing = .{ .width = sizingGrow(0, 0), .height = sizingFixed(18) },
                .padding = .{ .left = indent, .right = 8, .top = 0, .bottom = 0 },
                .childGap = 5,
                .childAlignment = .{ .x = @intCast(clay.CLAY_ALIGN_X_LEFT), .y = @intCast(clay.CLAY_ALIGN_Y_CENTER) },
                .layoutDirection = @intCast(clay.CLAY_LEFT_TO_RIGHT),
            },
            .backgroundColor = color(bg),
            .cornerRadius = radiusAll(1),
            .border = if (selected) .{
                .color = color(Colors.accent),
                .width = .{ .left = 2 },
            } else .{},
        });

        if (has_children) {
            self.open(chev_id, .{
                .layout = .{
                    .sizing = .{ .width = sizingFixed(14), .height = sizingFixed(18) },
                    .childAlignment = .{ .x = @intCast(clay.CLAY_ALIGN_X_CENTER), .y = @intCast(clay.CLAY_ALIGN_Y_CENTER) },
                },
            });
            self.icon(if (expanded.*) .chevron_down else .chevron_right, 10, Colors.text_lo);
            self.close();
        } else {
            self.open(null, .{ .layout = .{ .sizing = .{ .width = sizingFixed(10), .height = sizingFixed(1) } } });
            self.close();
        }

        self.icon(ic, 13, tint);
        self.text(label, 11, if (selected or over) Colors.text_hi else Colors.text_mid);
        self.spacer();
        if (right_tag) |rt| {
            self.text(rt, 10, Colors.text_lo);
        }
        self.close();

        if (has_children and self.clicked(chev_id)) {
            expanded.* = !expanded.*;
            return .toggled;
        }
        if (self.clicked(elem_id)) return .clicked;
        return .none;
    }

    pub fn splitterV(self: *ClayContext, elem_id: clay.Clay_ElementId, size: *f32, min_v: f32, max_v: f32, invert: bool) void {
        const over = self.hovered(elem_id);
        if (over and self.input.mouse_pressed) {
            self.active_id = elem_id.id;
            self.drag_start_x = self.input.mouse_x;
            self.drag_start_val = size.*;
        }
        if (self.active_id == elem_id.id and self.input.mouse_down) {
            const dx = self.input.mouse_x - self.drag_start_x;
            size.* = std.math.clamp(self.drag_start_val + (if (invert) -dx else dx), min_v, max_v);
        }
        self.open(elem_id, .{
            .layout = .{ .sizing = .{ .width = sizingFixed(3), .height = sizingGrow(0, 0) } },
            .backgroundColor = color(if (self.active_id == elem_id.id or over) Colors.bg_4 else Colors.bg_gutter),
        });
        self.close();
    }

    pub fn splitterH(self: *ClayContext, elem_id: clay.Clay_ElementId, size: *f32, min_v: f32, max_v: f32, invert: bool) void {
        const over = self.hovered(elem_id);
        if (over and self.input.mouse_pressed) {
            self.active_id = elem_id.id;
            self.drag_start_y = self.input.mouse_y;
            self.drag_start_val = size.*;
        }
        if (self.active_id == elem_id.id and self.input.mouse_down) {
            const dy = self.input.mouse_y - self.drag_start_y;
            size.* = std.math.clamp(self.drag_start_val + (if (invert) -dy else dy), min_v, max_v);
        }
        self.open(elem_id, .{
            .layout = .{ .sizing = .{ .width = sizingGrow(0, 0), .height = sizingFixed(3) } },
            .backgroundColor = color(if (self.active_id == elem_id.id or over) Colors.bg_4 else Colors.bg_gutter),
        });
        self.close();
    }

    // =========================================================================
    // Clay RenderCommandArray -> Kestrel Vulkan 2D SDF + NanoSVG Render Pass
    // =========================================================================

    pub fn endLayoutAndEmit(
        self: *ClayContext,
        dt: f32,
        font: *const font_mod.FontAtlas,
        icon_cache: *const icons.IconCache,
        out_instances: []model.UiSdfInstance,
        inst_count: *usize,
        out_vec_verts: []model.VectorVertex,
        vec_v_count: *usize,
        out_vec_indices: []u32,
        vec_i_count: *usize,
    ) void {
        if (!self.input.mouse_down) {
            self.active_id = 0;
        }

        clay.Clay_SetCurrentContext(self.clay_ctx);
        var cmds = clay.Clay_EndLayout(if (dt > 0) dt else (1.0 / 60.0));
        const len: usize = if (cmds.length > 0) @intCast(cmds.length) else 0;
        self.last_command_count = @intCast(len);

        var clip_stack: [16][4]f32 = undefined;
        var clip_depth: usize = 1;
        clip_stack[0] = .{ 0, 0, self.viewport[0], self.viewport[1] };

        for (0..len) |i| {
            const cmd_ptr = clay.Clay_RenderCommandArray_Get(&cmds, @intCast(i));
            if (cmd_ptr == null) continue;
            const cmd = cmd_ptr.*;
            const bb = cmd.boundingBox;
            const clip = clip_stack[clip_depth - 1];
            const clip_min: [2]f32 = .{ clip[0], clip[1] };
            const clip_max: [2]f32 = .{ clip[2], clip[3] };

            switch (@as(c_int, cmd.commandType)) {
                clay.CLAY_RENDER_COMMAND_TYPE_SCISSOR_START => {
                    if (clip_depth < clip_stack.len) {
                        clip_stack[clip_depth] = .{
                            @max(clip[0], bb.x),
                            @max(clip[1], bb.y),
                            @min(clip[2], bb.x + bb.width),
                            @min(clip[3], bb.y + bb.height),
                        };
                        clip_depth += 1;
                    }
                },
                clay.CLAY_RENDER_COMMAND_TYPE_SCISSOR_END => {
                    if (clip_depth > 1) clip_depth -= 1;
                },
                clay.CLAY_RENDER_COMMAND_TYPE_RECTANGLE => {
                    const rd = cmd.renderData.rectangle;
                    const rgba: [4]f32 = .{ rd.backgroundColor.r, rd.backgroundColor.g, rd.backgroundColor.b, rd.backgroundColor.a };
                    if (rgba[3] <= 0.0001) continue;
                    var extra: SurfaceExtra = .{};
                    if (cmd.userData) |ud| {
                        extra = @as(*const SurfaceExtra, @ptrCast(@alignCast(ud))).*;
                    }
                    pushSdf(out_instances, inst_count, .{
                        .rect_min = .{ bb.x, bb.y },
                        .rect_max = .{ bb.x + bb.width, bb.y + bb.height },
                        .clip_min = clip_min,
                        .clip_max = clip_max,
                        .fill_rgba = rgba,
                        .border_rgba = .{ 0, 0, 0, 0 },
                        .shadow_rgba = extra.shadow_rgba,
                        .radius = .{
                            rd.cornerRadius.topLeft,
                            rd.cornerRadius.topRight,
                            rd.cornerRadius.bottomRight,
                            rd.cornerRadius.bottomLeft,
                        },
                        .border_width = 0,
                        .shadow_blur = extra.shadow_blur,
                        .shadow_offset_y = extra.shadow_offset_y,
                        .vibrancy_amount = extra.vibrancy_amount,
                        .texture_slot = model.invalid_slot,
                        .kind = 0,
                    });
                },
                clay.CLAY_RENDER_COMMAND_TYPE_BORDER => {
                    const bd = cmd.renderData.border;
                    const rgba: [4]f32 = .{ bd.color.r, bd.color.g, bd.color.b, bd.color.a };
                    if (rgba[3] <= 0.0001) continue;
                    const wl = bd.width.left;
                    const wr = bd.width.right;
                    const wt = bd.width.top;
                    const wb = bd.width.bottom;

                    if (wl > 0 and wl == wr and wl == wt and wl == wb) {
                        pushSdf(out_instances, inst_count, .{
                            .rect_min = .{ bb.x, bb.y },
                            .rect_max = .{ bb.x + bb.width, bb.y + bb.height },
                            .clip_min = clip_min,
                            .clip_max = clip_max,
                            .fill_rgba = .{ 0, 0, 0, 0 },
                            .border_rgba = rgba,
                            .shadow_rgba = .{ 0, 0, 0, 0 },
                            .radius = .{
                                bd.cornerRadius.topLeft,
                                bd.cornerRadius.topRight,
                                bd.cornerRadius.bottomRight,
                                bd.cornerRadius.bottomLeft,
                            },
                            .border_width = @floatFromInt(wl),
                            .shadow_blur = 0,
                            .shadow_offset_y = 0,
                            .vibrancy_amount = 0,
                            .texture_slot = model.invalid_slot,
                            .kind = 0,
                        });
                    } else {
                        if (wl > 0) emitEdge(out_instances, inst_count, .{ bb.x, bb.y }, .{ bb.x + @as(f32, @floatFromInt(wl)), bb.y + bb.height }, clip_min, clip_max, rgba);
                        if (wr > 0) emitEdge(out_instances, inst_count, .{ bb.x + bb.width - @as(f32, @floatFromInt(wr)), bb.y }, .{ bb.x + bb.width, bb.y + bb.height }, clip_min, clip_max, rgba);
                        if (wt > 0) emitEdge(out_instances, inst_count, .{ bb.x, bb.y }, .{ bb.x + bb.width, bb.y + @as(f32, @floatFromInt(wt)) }, clip_min, clip_max, rgba);
                        if (wb > 0) emitEdge(out_instances, inst_count, .{ bb.x, bb.y + bb.height - @as(f32, @floatFromInt(wb)) }, .{ bb.x + bb.width, bb.y + bb.height }, clip_min, clip_max, rgba);
                    }
                },
                clay.CLAY_RENDER_COMMAND_TYPE_TEXT => {
                    const td = cmd.renderData.text;
                    const tlen: usize = if (td.stringContents.length > 0) @intCast(td.stringContents.length) else 0;
                    if (tlen == 0) continue;
                    const str = td.stringContents.chars[0..tlen];
                    const rgba: [4]f32 = .{ td.textColor.r, td.textColor.g, td.textColor.b, td.textColor.a };
                    font.appendText(
                        out_instances,
                        inst_count,
                        .{ bb.x, bb.y },
                        str,
                        @floatFromInt(td.fontSize),
                        rgba,
                        clip_min,
                        clip_max,
                    );
                },
                clay.CLAY_RENDER_COMMAND_TYPE_CUSTOM => {
                    const cd = cmd.renderData.custom;
                    if (cd.customData) |ptr| {
                        const custom: *const CustomElement = @ptrCast(@alignCast(ptr));
                        switch (custom.*) {
                            .icon => |ic_data| {
                                if (bb.x + bb.width >= clip_min[0] and bb.x <= clip_max[0] and
                                    bb.y + bb.height >= clip_min[1] and bb.y <= clip_max[1])
                                {
                                    icon_cache.stamp(
                                        ic_data.ic,
                                        bb.x,
                                        bb.y,
                                        @min(bb.width, bb.height),
                                        ic_data.color,
                                        out_vec_verts,
                                        vec_v_count,
                                        out_vec_indices,
                                        vec_i_count,
                                    );
                                }
                            },
                            .gradient => |g| {
                                pushSdf(out_instances, inst_count, .{
                                    .rect_min = .{ bb.x, bb.y },
                                    .rect_max = .{ bb.x + bb.width, bb.y + bb.height },
                                    .clip_min = clip_min,
                                    .clip_max = clip_max,
                                    .fill_rgba = g.top,
                                    .border_rgba = Colors.border,
                                    .shadow_rgba = g.bottom,
                                    .radius = .{ g.radius, g.radius, g.radius, g.radius },
                                    .border_width = 1.0,
                                    .shadow_blur = 0,
                                    .shadow_offset_y = 0,
                                    .vibrancy_amount = 0,
                                    .texture_slot = model.invalid_slot,
                                    .kind = 4,
                                });
                                if (g.sun_azim_deg >= 0 and g.sun_elev_deg >= 0) {
                                    const sx = bb.x + 16.0 + (bb.width - 32.0) * std.math.clamp(@mod(g.sun_azim_deg, 360.0) / 360.0, 0.0, 1.0);
                                    const sy = bb.y + bb.height - 10.0 - (bb.height - 22.0) * std.math.clamp(g.sun_elev_deg / 90.0, 0.0, 1.0);
                                    emitDot(out_instances, inst_count, sx, sy, 5.5, Colors.white_btn, clip_min, clip_max);
                                    emitDot(out_instances, inst_count, sx, sy, 3.0, Colors.accent, clip_min, clip_max);
                                }
                            },
                            .dot => |d| {
                                const r = @min(bb.width, bb.height) * 0.5;
                                emitDot(out_instances, inst_count, bb.x + bb.width * 0.5, bb.y + bb.height * 0.5, r, d.color, clip_min, clip_max);
                            },
                            .slider_track => |st| {
                                // Unadorned RE ENGINE style thin 2px track + crisp vertical tick handle
                                const cy = bb.y + bb.height * 0.5;
                                emitEdge(out_instances, inst_count, .{ bb.x, cy - 1.0 }, .{ bb.x + bb.width, cy + 1.0 }, clip_min, clip_max, Colors.border_hi);
                                const fill_w = bb.width * std.math.clamp(st.norm, 0.0, 1.0);
                                if (fill_w > 1.0) {
                                    emitEdge(out_instances, inst_count, .{ bb.x, cy - 1.0 }, .{ bb.x + fill_w, cy + 1.0 }, clip_min, clip_max, Colors.text_mid);
                                }
                                const kx = bb.x + fill_w;
                                emitEdge(out_instances, inst_count, .{ kx - 1.5, cy - 5.5 }, .{ kx + 1.5, cy + 5.5 }, clip_min, clip_max, if (st.active) Colors.text_hi else Colors.text_mid);
                            },
                            .gizmo => {
                                const gx = bb.x + bb.width * 0.5;
                                const gy = bb.y + bb.height * 0.5;
                                const disc_r: f32 = 34.0;
                                pushSdf(out_instances, inst_count, .{
                                    .rect_min = .{ gx - disc_r, gy - disc_r },
                                    .rect_max = .{ gx + disc_r, gy + disc_r },
                                    .clip_min = clip_min,
                                    .clip_max = clip_max,
                                    .fill_rgba = .{ 0.114, 0.114, 0.114, 0.28 },
                                    .border_rgba = .{ 0, 0, 0, 0 },
                                    .shadow_rgba = .{ 0, 0, 0, 0 },
                                    .radius = .{ disc_r, disc_r, disc_r, disc_r },
                                    .border_width = 0,
                                    .shadow_blur = 0,
                                    .shadow_offset_y = 0,
                                    .vibrancy_amount = 0,
                                    .texture_slot = model.invalid_slot,
                                    .kind = 0,
                                });
                                // Isometric 3D axes: +X down-right, +Y up, +Z down-left
                                const arm: f32 = 20.5;
                                const dx = arm * 0.88;
                                const dy = arm * 0.48;
                                const axes = [3]struct { x: f32, y: f32, col: [4]f32, lbl: []const u8 }{
                                    .{ .x = dx, .y = dy, .col = Colors.red, .lbl = "X" },
                                    .{ .x = 0.0, .y = -arm, .col = Colors.emerald, .lbl = "Y" },
                                    .{ .x = -dx, .y = dy, .col = Colors.cyan, .lbl = "Z" },
                                };
                                // Subtle negative axis ghost rings
                                for (axes) |ax| {
                                    const nx = gx - ax.x * 0.68;
                                    const ny = gy - ax.y * 0.68;
                                    pushSdf(out_instances, inst_count, .{
                                        .rect_min = .{ nx - 4.0, ny - 4.0 },
                                        .rect_max = .{ nx + 4.0, ny + 4.0 },
                                        .clip_min = clip_min,
                                        .clip_max = clip_max,
                                        .fill_rgba = .{ 0.094, 0.094, 0.106, 0.9 },
                                        .border_rgba = .{ ax.col[0], ax.col[1], ax.col[2], 0.45 },
                                        .shadow_rgba = .{ 0, 0, 0, 0 },
                                        .radius = .{ 4, 4, 4, 4 },
                                        .border_width = 1.0,
                                        .shadow_blur = 0,
                                        .shadow_offset_y = 0,
                                        .vibrancy_amount = 0,
                                        .texture_slot = model.invalid_slot,
                                        .kind = 0,
                                    });
                                }
                                // Crisp diagonal vector stems + colored positive nodes + centered dark labels
                                for (axes) |ax| {
                                    emitVectorLine(out_vec_verts, vec_v_count, out_vec_indices, vec_i_count, gx, gy, gx + ax.x, gy + ax.y, 2.0, ax.col);
                                    emitDot(out_instances, inst_count, gx + ax.x, gy + ax.y, 7.5, ax.col, clip_min, clip_max);
                                    font.appendText(out_instances, inst_count, .{ gx + ax.x - 3.2, gy + ax.y - 5.2 }, ax.lbl, 9.5, Colors.dark_fg, clip_min, clip_max);
                                }
                                emitDot(out_instances, inst_count, gx, gy, 2.6, Colors.text_mid, clip_min, clip_max);
                            },
                            .timeline_bar => |tb| {
                                const bx0 = bb.x + bb.width * tb.k0;
                                const bx1 = bb.x + bb.width * tb.k1;
                                const cy = bb.y + bb.height * 0.5;
                                pushSdf(out_instances, inst_count, .{
                                    .rect_min = .{ bx0, cy - 6.0 },
                                    .rect_max = .{ bx1, cy + 6.0 },
                                    .clip_min = clip_min,
                                    .clip_max = clip_max,
                                    .fill_rgba = .{ tb.color[0], tb.color[1], tb.color[2], 0.25 },
                                    .border_rgba = tb.color,
                                    .shadow_rgba = .{ 0, 0, 0, 0 },
                                    .radius = .{ 4, 4, 4, 4 },
                                    .border_width = 1.0,
                                    .shadow_blur = 0,
                                    .shadow_offset_y = 0,
                                    .vibrancy_amount = 0,
                                    .texture_slot = model.invalid_slot,
                                    .kind = 0,
                                });
                                emitDot(out_instances, inst_count, bx0, cy, 4.0, tb.color, clip_min, clip_max);
                                emitDot(out_instances, inst_count, bx1, cy, 4.0, tb.color, clip_min, clip_max);
                                const px = bb.x + bb.width * tb.playhead;
                                emitEdge(out_instances, inst_count, .{ px, bb.y }, .{ px + 2.0, bb.y + bb.height }, clip_min, clip_max, Colors.red);
                            },
                        }
                    }
                },
                else => {},
            }
        }
    }
};

fn pushSdf(out: []model.UiSdfInstance, count: *usize, inst: model.UiSdfInstance) void {
    if (count.* >= out.len) return;
    out[count.*] = inst;
    count.* += 1;
}

fn emitEdge(
    out: []model.UiSdfInstance,
    count: *usize,
    rmin: [2]f32,
    rmax: [2]f32,
    clip_min: [2]f32,
    clip_max: [2]f32,
    rgba: [4]f32,
) void {
    pushSdf(out, count, .{
        .rect_min = rmin,
        .rect_max = rmax,
        .clip_min = clip_min,
        .clip_max = clip_max,
        .fill_rgba = rgba,
        .border_rgba = .{ 0, 0, 0, 0 },
        .shadow_rgba = .{ 0, 0, 0, 0 },
        .radius = .{ 0, 0, 0, 0 },
        .border_width = 0,
        .shadow_blur = 0,
        .shadow_offset_y = 0,
        .vibrancy_amount = 0,
        .texture_slot = model.invalid_slot,
        .kind = 0,
    });
}

fn emitVectorLine(
    out_verts: []model.VectorVertex,
    v_count: *usize,
    out_indices: []u32,
    i_count: *usize,
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    thickness: f32,
    rgba: [4]f32,
) void {
    if (v_count.* + 4 > out_verts.len or i_count.* + 6 > out_indices.len) return;
    const dx = x1 - x0;
    const dy = y1 - y0;
    const len = @sqrt(dx * dx + dy * dy);
    if (len < 1e-4) return;
    const nx = (-dy / len) * (thickness * 0.5);
    const ny = (dx / len) * (thickness * 0.5);
    const base: u32 = @intCast(v_count.*);
    out_verts[v_count.* + 0] = .{ .pos = .{ x0 + nx, y0 + ny }, .color = rgba };
    out_verts[v_count.* + 1] = .{ .pos = .{ x0 - nx, y0 - ny }, .color = rgba };
    out_verts[v_count.* + 2] = .{ .pos = .{ x1 - nx, y1 - ny }, .color = rgba };
    out_verts[v_count.* + 3] = .{ .pos = .{ x1 + nx, y1 + ny }, .color = rgba };
    out_indices[i_count.* + 0] = base + 0;
    out_indices[i_count.* + 1] = base + 1;
    out_indices[i_count.* + 2] = base + 2;
    out_indices[i_count.* + 3] = base + 0;
    out_indices[i_count.* + 4] = base + 2;
    out_indices[i_count.* + 5] = base + 3;
    v_count.* += 4;
    i_count.* += 6;
}

fn emitDot(
    out: []model.UiSdfInstance,
    count: *usize,
    cx: f32,
    cy: f32,
    r: f32,
    rgba: [4]f32,
    clip_min: [2]f32,
    clip_max: [2]f32,
) void {
    pushSdf(out, count, .{
        .rect_min = .{ cx - r, cy - r },
        .rect_max = .{ cx + r, cy + r },
        .clip_min = clip_min,
        .clip_max = clip_max,
        .fill_rgba = rgba,
        .border_rgba = .{ 0, 0, 0, 0 },
        .shadow_rgba = .{ 0, 0, 0, 0 },
        .radius = .{ r, r, r, r },
        .border_width = 0,
        .shadow_blur = 0,
        .shadow_offset_y = 0,
        .vibrancy_amount = 0,
        .texture_slot = model.invalid_slot,
        .kind = 0,
    });
}

test "Clay v0.14 layout emits Vulkan 2D SDF instances with zero per-frame allocations" {
    var persistent = try Arena.init(16 * 1024 * 1024);
    defer persistent.deinit() catch {};

    var ctx = try ClayContext.init(&persistent, null);
    ctx.beginLayout(.{ 1280, 720 }, .{}, 1.0 / 60.0);

    ctx.open(idStr("Root"), .{
        .layout = .{
            .sizing = .{ .width = sizingGrow(0, 0), .height = sizingGrow(0, 0) },
            .layoutDirection = @intCast(clay.CLAY_TOP_TO_BOTTOM),
        },
        .backgroundColor = color(Colors.bg_0),
    });
    ctx.open(idStr("TopBar"), .{
        .layout = .{
            .sizing = .{ .width = sizingGrow(0, 0), .height = sizingFixed(38) },
            .padding = padXY(12, 0),
        },
        .backgroundColor = color(Colors.bg_1),
        .border = .{ .color = color(Colors.border), .width = .{ .bottom = 1 } },
    });
    ctx.close();
    ctx.close();

    var insts: [64]model.UiSdfInstance = undefined;
    var inst_count: usize = 0;
    var vverts: [16]model.VectorVertex = undefined;
    var vv_count: usize = 0;
    var vidx: [16]u32 = undefined;
    var vi_count: usize = 0;
    var dummy_font: font_mod.FontAtlas = undefined;
    dummy_font.is_truetype = false;
    var dummy_icons: icons.IconCache = undefined;

    ctx.endLayoutAndEmit(1.0 / 60.0, &dummy_font, &dummy_icons, &insts, &inst_count, &vverts, &vv_count, &vidx, &vi_count);

    try std.testing.expect(ctx.last_command_count >= 3);
    try std.testing.expect(inst_count >= 3);
    try std.testing.expectApproxEqAbs(@as(f32, 38.0), insts[1].rect_max[1], 0.01);
}
