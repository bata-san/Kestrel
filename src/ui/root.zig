const std = @import("std");
const core = @import("core");
const platform = @import("platform");
const Arena = core.memory.Arena;

pub const model = @import("model.zig");
pub const svg_import = @import("svg_import.zig");
pub const motion = @import("motion.zig");
pub const theme = @import("theme.zig");
pub const drop_bridge = @import("drop_bridge.zig");
pub const font = @import("font.zig");
pub const icons = @import("icons.zig");
pub const dock = @import("dock.zig");
pub const widgets = @import("widgets.zig");
pub const editor = @import("editor/editor.zig");
pub const hub = @import("hub/hub.zig");
pub const filesystem = @import("editor/filesystem.zig");
pub const log_console = @import("editor/log_console.zig");
pub const render_pass = @import("render_pass.zig");
pub const clay_backend = @import("clay_backend.zig");

pub const Node = model.Node;
pub const NodeId = model.NodeId;
pub const PathId = model.PathId;
pub const Space = model.Space;
pub const Kind = model.Kind;
pub const UiDocument = model.UiDocument;
pub const EditorChrome = theme.EditorChrome;

test {
    _ = render_pass;
    _ = dock;
    _ = clay_backend;
    _ = hub.store_mod;
}

test "unified board-to-runtime promotion, frustum culling, and hit-testing" {
    var persistent = try Arena.init(8 * 1024 * 1024);
    defer persistent.deinit() catch {};
    var scratch = try Arena.init(4 * 1024 * 1024);
    defer scratch.deinit() catch {};

    var doc = try UiDocument.init(&persistent, .{ .nodes = 64, .paths = 16, .cubic_segs = 128, .vector_vertices = 256, .vector_indices = 512 });

    // Create a runtime HUD root and two board references (one visible, one far offscreen).
    const hud_root = try doc.createNode(.{
        .space = .runtime_ui,
        .kind = .frame,
        .constraint = .{ .anchor_min = .{ 0, 0 }, .anchor_max = .{ 1, 1 }, .offset_min = .{ 0, 0 }, .offset_max = .{ 0, 0 } },
    });
    const board_card = try doc.createNode(.{
        .space = .board_component,
        .kind = .frame,
        .flags = .{ .interactive = true },
        .constraint = .{ .offset_min = .{ 100, 100 }, .offset_max = .{ 260, 164 }, .z_order = 10 },
        .style = theme.Theme.card,
    });
    _ = try doc.createNode(.{
        .space = .board_reference,
        .kind = .image,
        .constraint = .{ .offset_min = .{ 5000, 5000 }, .offset_max = .{ 5400, 5400 } },
    });

    const viewport = [2]f32{ 1280, 720 };
    doc.solveLayout(viewport);

    // Hit-test finds board_card at (150, 120) and frustum culling drops the far-offscreen reference.
    try std.testing.expectEqual(board_card, doc.hitTest(.{ 150, 120 }));
    const visible_before = try doc.collectVisibleInstances(&scratch, viewport);
    try std.testing.expectEqual(@as(usize, 2), visible_before.len); // hud_root + board_card

    // Promote board_card directly into runtime HUD via drag & drop (zero allocations).
    doc.promoteToRuntime(board_card, hud_root, .{ 32, 32 });
    doc.solveLayout(viewport);
    const promoted = doc.nodes.get(board_card).?;
    try std.testing.expectEqual(Space.runtime_ui, promoted.space);
    try std.testing.expectEqual(hud_root, promoted.parent);
    try std.testing.expectApproxEqAbs(@as(f32, 32), promoted.computed_min[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 192), promoted.computed_max[0], 1e-4);
}

test "SVG direct import into editable cubic paths and earcut triangulation" {
    var persistent = try Arena.init(8 * 1024 * 1024);
    defer persistent.deinit() catch {};
    var scratch = try Arena.init(4 * 1024 * 1024);
    defer scratch.deinit() catch {};

    var doc = try UiDocument.init(&persistent, .{ .nodes = 64, .paths = 16, .cubic_segs = 256, .vector_vertices = 1024, .vector_indices = 2048 });
    const sample_svg =
        \\<svg xmlns="http://www.w3.org/2000/svg" width="120" height="80">
        \\  <rect x="10" y="10" width="100" height="60" rx="8" fill="#3b82f6"/>
        \\</svg>
    ;

    const group_id = try svg_import.importSvgBytes(&doc, &scratch, .none, sample_svg, .{ 20, 40 });
    const group = doc.nodes.get(group_id).?;
    try std.testing.expect(group.first_child.bits != 0);

    const shape_node = doc.nodes.get(group.first_child).?;
    try std.testing.expectEqual(Kind.vector_shape, shape_node.kind);
    try std.testing.expect(shape_node.flags.vector_dirty);

    try svg_import.tessellatePath(&doc, &scratch, shape_node.path, 4);
    const path = doc.paths.get(shape_node.path).?;
    try std.testing.expect(path.mesh_index_count >= 6);
    try std.testing.expect(path.mesh_vb_count >= 4);
}

test "state machine, timeline path morphing, and self-hosted editor chrome" {
    var persistent = try Arena.init(8 * 1024 * 1024);
    defer persistent.deinit() catch {};

    var doc = try UiDocument.init(&persistent, .{ .nodes = 64, .paths = 16, .cubic_segs = 128, .vector_vertices = 256, .vector_indices = 512 });
    const chrome = try EditorChrome.build(&doc);
    doc.solveLayout(.{ 1920, 1080 });

    const insp = doc.nodes.get(chrome.inspector).?;
    try std.testing.expectApproxEqAbs(@as(f32, 1616), insp.computed_min[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 1904), insp.computed_max[0], 1e-4);

    // State machine transition test
    const transitions = [_]motion.Transition{
        .{ .from_state = 0, .to_state = 1, .trigger = .pointer_enter, .ease = .spring, .duration = 0.2, .params = .{ 260, 22, 1, 0 } },
    };
    var sm: motion.StateMachine = .{ .transitions = &transitions };
    try std.testing.expect(sm.dispatch(.pointer_enter));
    const mid = sm.step(0.1);
    try std.testing.expect(mid > 0.0);
    _ = sm.step(0.2);
    try std.testing.expectEqual(@as(u16, 1), sm.current_state);

    // Cubic Bezier path morphing test
    const seg_a = [_]model.CubicSeg{.{ .p0 = .{ 0, 0 }, .c1 = .{ 0, 0 }, .c2 = .{ 10, 0 }, .p3 = .{ 10, 0 } }};
    const seg_b = [_]model.CubicSeg{.{ .p0 = .{ 0, 10 }, .c1 = .{ 0, 10 }, .c2 = .{ 10, 10 }, .p3 = .{ 10, 10 } }};
    const pa = try doc.createPath(&seg_a, .{});
    const pb = try doc.createPath(&seg_b, .{});
    const pd = try doc.createPath(&seg_a, .{});
    const vnode = try doc.createNode(.{ .kind = .vector_shape, .path = pd });

    const keys = [_]motion.Keyframe{
        .{ .time = 0.0, .value = .{ 0, 0, 0, 0 }, .ease = .linear },
        .{ .time = 1.0, .value = .{ 1, 0, 0, 0 }, .ease = .linear },
    };
    const tracks = [_]motion.Track{
        .{ .node = vnode, .target = .path_morph_weight, .morph_from = pa, .morph_to = pb, .keyframes = &keys },
    };
    motion.evaluateTimeline(&doc, &tracks, 0.5);
    const morphed = doc.getCubicSegs(pd);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), morphed[0].p0[1], 1e-4);
    try std.testing.expect(doc.nodes.get(vnode).?.flags.vector_dirty);
}

test "drop bridge routes dropped SVG and image files onto infinite canvas" {
    var persistent = try Arena.init(8 * 1024 * 1024);
    defer persistent.deinit() catch {};
    var scratch = try Arena.init(4 * 1024 * 1024);
    defer scratch.deinit() catch {};

    var doc = try UiDocument.init(&persistent, .{ .nodes = 64, .paths = 16, .cubic_segs = 256, .vector_vertices = 512, .vector_indices = 1024 });
    doc.camera_pos = .{ 100, 50 };
    doc.camera_zoom = 2.0;

    const path = ".zig-cache/kestrel-test/ui-drop.svg";
    {
        const file = try platform.file.File.create(path);
        defer file.close();
        try file.writeAll("<svg width=\"40\" height=\"40\"><rect x=\"0\" y=\"0\" width=\"40\" height=\"40\" fill=\"#fff\"/></svg>");
    }
    defer platform.file.delete(path);
    const svg_action = try drop_bridge.handleDroppedPath(
        &doc,
        &scratch,
        .none,
        path,
        .{ 200, 100 },
        model.invalid_slot,
        .{ 128, 128 },
    );
    switch (svg_action) {
        .svg_imported => |gid| {
            const g = doc.nodes.get(gid).?;
            try std.testing.expectApproxEqAbs(@as(f32, 200), g.constraint.offset_min[0], 1e-4);
            try std.testing.expectApproxEqAbs(@as(f32, 100), g.constraint.offset_min[1], 1e-4);
        },
        else => return error.TestUnexpectedResult,
    }

    const img_action = try drop_bridge.handleDroppedBytes(
        &doc,
        &scratch,
        .none,
        "moodboard.png",
        &.{},
        .{ 40, 20 },
        42,
        .{ 256, 144 },
    );
    switch (img_action) {
        .image_reference_created => |nid| {
            const n = doc.nodes.get(nid).?;
            try std.testing.expectEqual(Space.board_reference, n.space);
            try std.testing.expectEqual(Kind.image, n.kind);
            try std.testing.expectEqual(@as(u32, 42), n.texture_slot);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "reparenting rejects a descendant before changing the tree" {
    var arena = try Arena.init(4 << 20);
    defer arena.deinit() catch {};
    var doc = try UiDocument.init(&arena, .{ .nodes = 4, .paths = 1, .cubic_segs = 4, .vector_vertices = 4, .vector_indices = 4 });
    const root = try doc.createNode(.{});
    const child = try doc.createNode(.{ .parent = root });
    doc.reparent(root, child);
    try std.testing.expectEqual(NodeId.none, doc.nodes.get(root).?.parent);
    try std.testing.expectEqual(root, doc.nodes.get(child).?.parent);
    doc.solveLayout(.{ 800, 600 });
}
