const model = @import("model.zig");

/// Apple HIG x shadcn/ui hybrid design tokens:
/// restrained zinc-950 translucent surfaces, 1px hairline borders, soft elevation shadows,
/// and optional Apple-style vibrancy backdrop blur.
pub const Theme = struct {
    pub const floating_panel: model.SurfaceStyle = .{
        .fill_rgba = .{ 0.075, 0.078, 0.090, 0.84 },
        .border_rgba = .{ 1.0, 1.0, 1.0, 0.11 },
        .shadow_rgba = .{ 0.0, 0.0, 0.0, 0.42 },
        .radius = .{ 14, 14, 14, 14 },
        .border_width = 1.0,
        .shadow_blur = 24.0,
        .shadow_offset_y = 8.0,
        .vibrancy_amount = 0.85,
    };

    pub const card: model.SurfaceStyle = .{
        .fill_rgba = .{ 0.105, 0.110, 0.125, 0.92 },
        .border_rgba = .{ 1.0, 1.0, 1.0, 0.09 },
        .shadow_rgba = .{ 0.0, 0.0, 0.0, 0.28 },
        .radius = .{ 10, 10, 10, 10 },
        .border_width = 1.0,
        .shadow_blur = 14.0,
        .shadow_offset_y = 4.0,
        .vibrancy_amount = 0.0,
    };

    pub const primary_pill: model.SurfaceStyle = .{
        .fill_rgba = .{ 0.96, 0.96, 0.98, 0.98 },
        .border_rgba = .{ 1.0, 1.0, 1.0, 0.20 },
        .shadow_rgba = .{ 0.0, 0.0, 0.0, 0.25 },
        .radius = .{ 8, 8, 8, 8 },
        .border_width = 1.0,
        .shadow_blur = 8.0,
        .shadow_offset_y = 2.0,
        .vibrancy_amount = 0.0,
    };

    pub const accent_pill: model.SurfaceStyle = .{
        .fill_rgba = .{ 0.14, 0.52, 0.98, 0.95 }, // Apple system blue accent
        .border_rgba = .{ 1.0, 1.0, 1.0, 0.18 },
        .shadow_rgba = .{ 0.10, 0.42, 0.92, 0.35 },
        .radius = .{ 8, 8, 8, 8 },
        .border_width = 1.0,
        .shadow_blur = 12.0,
        .shadow_offset_y = 3.0,
        .vibrancy_amount = 0.0,
    };
};

/// Self-hosted editor chrome built from the exact same `UiDocument` / `Node` primitives
/// as the artist's runtime UI.
pub const EditorChrome = struct {
    toolbar: model.NodeId,
    inspector: model.NodeId,
    timeline: model.NodeId,

    pub fn build(doc: *model.UiDocument) !EditorChrome {
        // Floating top pill toolbar (anchored top-center)
        const toolbar = try doc.createNode(.{
            .space = .editor_chrome,
            .kind = .frame,
            .flags = .{ .interactive = true, .backdrop_blur = true },
            .constraint = .{
                .anchor_min = .{ 0.5, 0.0 },
                .anchor_max = .{ 0.5, 0.0 },
                .offset_min = .{ -210, 16 },
                .offset_max = .{ 210, 60 },
                .z_order = 100,
            },
            .style = Theme.floating_panel,
        });

        // Right-hand translucent inspector (anchored right edge, full height minus margins)
        const inspector = try doc.createNode(.{
            .space = .editor_chrome,
            .kind = .frame,
            .flags = .{ .interactive = true, .clip_children = true, .backdrop_blur = true },
            .constraint = .{
                .anchor_min = .{ 1.0, 0.0 },
                .anchor_max = .{ 1.0, 1.0 },
                .offset_min = .{ -304, 16 },
                .offset_max = .{ -16, -216 },
                .z_order = 100,
            },
            .style = Theme.floating_panel,
        });

        // Bottom keyframe timeline + state-machine dock
        const timeline = try doc.createNode(.{
            .space = .editor_chrome,
            .kind = .frame,
            .flags = .{ .interactive = true, .clip_children = true, .backdrop_blur = true },
            .constraint = .{
                .anchor_min = .{ 0.0, 1.0 },
                .anchor_max = .{ 1.0, 1.0 },
                .offset_min = .{ 16, -200 },
                .offset_max = .{ -16, -16 },
                .z_order = 100,
            },
            .style = Theme.floating_panel,
        });

        return .{
            .toolbar = toolbar,
            .inspector = inspector,
            .timeline = timeline,
        };
    }
};
