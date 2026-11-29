const std = @import("std");

/// Axis-aligned pixel rectangle with layout-splitting algebra.
pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn contains(self: Rect, px: f32, py: f32) bool {
        return px >= self.x and px <= self.x + self.w and py >= self.y and py <= self.y + self.h;
    }

    pub fn right(self: Rect) f32 {
        return self.x + self.w;
    }

    pub fn bottom(self: Rect) f32 {
        return self.y + self.h;
    }

    pub fn inset(self: Rect, dx: f32, dy: f32) Rect {
        return .{
            .x = self.x + dx,
            .y = self.y + dy,
            .w = @max(0.0, self.w - dx * 2.0),
            .h = @max(0.0, self.h - dy * 2.0),
        };
    }

    pub fn splitTop(self: Rect, height: f32) struct { top: Rect, rest: Rect } {
        const clamped = std.math.clamp(height, 0.0, self.h);
        return .{
            .top = .{ .x = self.x, .y = self.y, .w = self.w, .h = clamped },
            .rest = .{ .x = self.x, .y = self.y + clamped, .w = self.w, .h = self.h - clamped },
        };
    }

    pub fn splitBottom(self: Rect, height: f32) struct { rest: Rect, bottom: Rect } {
        const clamped = std.math.clamp(height, 0.0, self.h);
        const top_h = self.h - clamped;
        return .{
            .rest = .{ .x = self.x, .y = self.y, .w = self.w, .h = top_h },
            .bottom = .{ .x = self.x, .y = self.y + top_h, .w = self.w, .h = clamped },
        };
    }

    pub fn splitLeft(self: Rect, width: f32) struct { left: Rect, rest: Rect } {
        const clamped = std.math.clamp(width, 0.0, self.w);
        return .{
            .left = .{ .x = self.x, .y = self.y, .w = clamped, .h = self.h },
            .rest = .{ .x = self.x + clamped, .y = self.y, .w = self.w - clamped, .h = self.h },
        };
    }

    pub fn splitRight(self: Rect, width: f32) struct { rest: Rect, right: Rect } {
        const clamped = std.math.clamp(width, 0.0, self.w);
        const left_w = self.w - clamped;
        return .{
            .rest = .{ .x = self.x, .y = self.y, .w = left_w, .h = self.h },
            .right = .{ .x = self.x + left_w, .y = self.y, .w = clamped, .h = self.h },
        };
    }
};

/// Unity-like resizable 4-pane docked editor layout:
///   - Top Toolbar (Menu + Transform Tools + Centered Play/Pause/Step + Live Telemetry)
///   - Left Dock (Hierarchy — full height above Project/Console, or full left column)
///   - Center Top (Scene / Game / 2D UI Board Viewport)
///   - Center+Left Bottom (Project / Console / Timeline / RenderGraph)
///   - Right Dock (Inspector / Lighting & Render — full height)
pub const DockLayout = struct {
    top_h: f32 = 38.0,
    vp_bar_h: f32 = 34.0,
    left_w: f32 = 268.0,
    right_w: f32 = 332.0,
    bottom_h: f32 = 228.0,

    pub const Regions = struct {
        top_bar: Rect,
        hierarchy: Rect,
        left_v_splitter: Rect,
        right_panel: Rect,
        right_v_splitter: Rect,
        viewport_bar: Rect,
        viewport: Rect,
        bottom_panel: Rect,
        bottom_h_splitter: Rect,
    };

    pub fn solve(self: *const DockLayout, width: f32, height: f32) Regions {
        const root: Rect = .{ .x = 0, .y = 0, .w = width, .h = height };
        const top_split = root.splitTop(self.top_h);
        const body = top_split.rest;

        // Unity layout: Inspector spans full height on right; left+center split vertically into
        // (Hierarchy | Scene View) on top and (Project / Console) across the bottom.
        const rw = std.math.clamp(self.right_w, 250.0, @max(270.0, width * 0.34));
        const right_split = body.splitRight(rw);
        const main_area = right_split.rest;
        const right_col = right_split.right;

        const bh = std.math.clamp(self.bottom_h, 130.0, @max(150.0, main_area.h * 0.45));
        const vert_split = main_area.splitBottom(bh);
        const upper = vert_split.rest;
        const bottom_panel = vert_split.bottom;

        const lw = std.math.clamp(self.left_w, 200.0, @max(220.0, upper.w * 0.34));
        const left_split = upper.splitLeft(lw);
        const hierarchy = left_split.left;
        const vp_split = left_split.rest.splitTop(self.vp_bar_h);

        return .{
            .top_bar = top_split.top,
            .hierarchy = hierarchy,
            .left_v_splitter = .{ .x = hierarchy.right() - 3.0, .y = upper.y, .w = 6.0, .h = upper.h },
            .right_panel = right_col,
            .right_v_splitter = .{ .x = right_col.x - 3.0, .y = body.y, .w = 6.0, .h = body.h },
            .viewport_bar = vp_split.top,
            .viewport = vp_split.rest,
            .bottom_panel = bottom_panel,
            .bottom_h_splitter = .{ .x = main_area.x, .y = bottom_panel.y - 3.0, .w = main_area.w, .h = 6.0 },
        };
    }
};

test "DockLayout Unity-style 4-pane regions cover full viewport cleanly" {
    const layout: DockLayout = .{};
    const r = layout.solve(1920, 1080);
    try std.testing.expectEqual(@as(f32, 38.0), r.top_bar.h);
    try std.testing.expectEqual(@as(f32, 1920.0), r.hierarchy.w + r.viewport.w + r.right_panel.w);
    try std.testing.expectEqual(@as(f32, 1920.0), r.bottom_panel.w + r.right_panel.w);
    try std.testing.expectEqual(@as(f32, 1080.0 - 38.0), r.right_panel.h);
    try std.testing.expectEqual(@as(f32, 1080.0 - 38.0), r.hierarchy.h + r.bottom_panel.h);
}
