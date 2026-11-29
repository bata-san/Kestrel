//! Zero-allocation fixed-capacity Undo / Redo command stack for Kestrel Editor & Engine.

const std = @import("std");
const ecs = @import("ecs/root.zig");
const components = @import("components.zig");

const Entity = ecs.Entity;

pub const TransformSnapshot = struct {
    pos: [3]f32,
    euler_deg: [3]f32,
    scale: [3]f32,
};

pub const Command = union(enum) {
    transform: struct {
        entity: Entity,
        before: TransformSnapshot,
        after: TransformSnapshot,
    },
    set_active: struct {
        entity: Entity,
        before: bool,
        after: bool,
    },
    set_components: struct {
        entity: Entity,
        before: components.ComponentMask,
        after: components.ComponentMask,
    },
};

pub const UndoStack = struct {
    pub const capacity = 64;
    items: [capacity]Command = undefined,
    len: usize = 0,
    cursor: usize = 0,

    pub fn clear(self: *UndoStack) void {
        self.len = 0;
        self.cursor = 0;
    }

    pub fn push(self: *UndoStack, cmd: Command) void {
        // Drop any redo tail when pushing a new command
        self.len = self.cursor;
        if (self.len == capacity) {
            std.mem.copyForwards(Command, self.items[0 .. capacity - 1], self.items[1..capacity]);
            self.len = capacity - 1;
            self.cursor = self.len;
        }
        self.items[self.cursor] = cmd;
        self.cursor += 1;
        self.len = self.cursor;
    }

    pub fn canUndo(self: *const UndoStack) bool {
        return self.cursor > 0;
    }

    pub fn canRedo(self: *const UndoStack) bool {
        return self.cursor < self.len;
    }

    pub fn popUndo(self: *UndoStack) ?Command {
        if (self.cursor == 0) return null;
        self.cursor -= 1;
        return self.items[self.cursor];
    }

    pub fn popRedo(self: *UndoStack) ?Command {
        if (self.cursor >= self.len) return null;
        const cmd = self.items[self.cursor];
        self.cursor += 1;
        return cmd;
    }
};

test "UndoStack push, undo, redo, and branch truncation" {
    var stack: UndoStack = .{};
    const e: Entity = Entity.none;
    stack.push(.{ .set_active = .{ .entity = e, .before = true, .after = false } });
    stack.push(.{ .set_active = .{ .entity = e, .before = false, .after = true } });

    try std.testing.expect(stack.canUndo());
    try std.testing.expect(!stack.canRedo());

    const undone = stack.popUndo().?;
    try std.testing.expectEqual(true, undone.set_active.after);
    try std.testing.expect(stack.canRedo());

    // Pushing a new edit truncates redo branch
    stack.push(.{ .set_active = .{ .entity = e, .before = false, .after = false } });
    try std.testing.expect(!stack.canRedo());
    try std.testing.expectEqual(@as(usize, 2), stack.len);
}
