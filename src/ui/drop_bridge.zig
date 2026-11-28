const std = @import("std");
const core = @import("core");
const platform = @import("platform");
const Arena = core.memory.Arena;
const model = @import("model.zig");
const svg_import = @import("svg_import.zig");
const theme = @import("theme.zig");
const max_drop_bytes = 64 * 1024 * 1024;

pub const DropAction = union(enum) {
    svg_imported: model.NodeId,
    image_reference_created: model.NodeId,
    ignored,
};

/// Routes dropped file bytes (or pasted clipboard SVG text) onto the infinite drop board
/// at the exact canvas coordinate under the cursor.
pub fn handleDroppedBytes(
    doc: *model.UiDocument,
    scratch: *Arena,
    parent: model.NodeId,
    name_or_ext: []const u8,
    bytes: []const u8,
    drop_screen_pos: [2]f32,
    texture_slot: u32,
    default_image_size: [2]f32,
) !DropAction {
    const canvas_pos = doc.screenToCanvas(drop_screen_pos);

    if (isSvgPayload(name_or_ext, bytes)) {
        const group_id = try svg_import.importSvgBytes(doc, scratch, parent, bytes, canvas_pos);
        return .{ .svg_imported = group_id };
    }

    if (isImageExtension(name_or_ext)) {
        const node_id = try doc.createNode(.{
            .parent = parent,
            .space = .board_reference,
            .kind = .image,
            .flags = .{ .interactive = true },
            .constraint = .{
                .offset_min = canvas_pos,
                .offset_max = .{ canvas_pos[0] + default_image_size[0], canvas_pos[1] + default_image_size[1] },
            },
            .style = theme.Theme.card,
            .texture_slot = texture_slot,
        });
        return .{ .image_reference_created = node_id };
    }

    return .ignored;
}

/// Reads a dropped file from disk into the frame scratch arena and routes it onto the board.
pub fn handleDroppedPath(
    doc: *model.UiDocument,
    scratch: *Arena,
    parent: model.NodeId,
    file_path: []const u8,
    drop_screen_pos: [2]f32,
    texture_slot: u32,
    default_image_size: [2]f32,
) !DropAction {
    const file = try platform.file.File.openRead(file_path);
    defer file.close();
    const size = try file.size();
    if (size > max_drop_bytes) return error.DroppedFileTooLarge;
    const mark = scratch.mark();
    defer scratch.resetTo(mark);
    const bytes = try scratch.allocSlice(u8, @intCast(size));
    try file.readAll(bytes);
    return handleDroppedBytes(
        doc,
        scratch,
        parent,
        file_path,
        bytes,
        drop_screen_pos,
        texture_slot,
        default_image_size,
    );
}

/// Reads Win32 clipboard UTF-8 text (e.g. Ctrl+V from Affinity/Figma) and imports SVG markup
/// directly as editable vector nodes at `cursor_screen_pos`.
pub fn handleClipboardPaste(
    doc: *model.UiDocument,
    scratch: *Arena,
    parent: model.NodeId,
    cursor_screen_pos: [2]f32,
) !DropAction {
    const mark = scratch.mark();
    defer scratch.resetTo(mark);
    const clip_buf = try scratch.allocSlice(u8, 256 * 1024);
    const text = platform.drop.readClipboardUtf8(clip_buf) orelse return .ignored;
    return handleDroppedBytes(doc, scratch, parent, "", text, cursor_screen_pos, model.invalid_slot, .{ 256, 256 });
}

fn isSvgPayload(name_or_ext: []const u8, bytes: []const u8) bool {
    if (hasExtIgnoreCase(name_or_ext, ".svg")) return true;
    const trimmed = std.mem.trimStart(u8, bytes, " \t\r\n");
    return std.mem.startsWith(u8, trimmed, "<svg") or
        (std.mem.startsWith(u8, trimmed, "<?xml") and std.mem.indexOf(u8, trimmed, "<svg") != null);
}

fn isImageExtension(path: []const u8) bool {
    return hasExtIgnoreCase(path, ".png") or
        hasExtIgnoreCase(path, ".jpg") or
        hasExtIgnoreCase(path, ".jpeg") or
        hasExtIgnoreCase(path, ".dds");
}

fn hasExtIgnoreCase(path: []const u8, ext: []const u8) bool {
    if (path.len < ext.len) return false;
    return std.ascii.eqlIgnoreCase(path[path.len - ext.len ..], ext);
}
