//! Portable frame input, fixed-capacity bindings, and fixed-step edge latches.
const std = @import("std");

pub const Button = extern struct {
    down: u8 = 0,
    pressed: u8 = 0,
    released: u8 = 0,
};
pub const Pad = extern struct {
    connected: u8 = 0,
    buttons: u16 = 0,
    pressed: u16 = 0,
    released: u16 = 0,
    lx: i16 = 0,
    ly: i16 = 0,
    rx: i16 = 0,
    ry: i16 = 0,
    lt: u8 = 0,
    rt: u8 = 0,
};
pub const Sample = extern struct {
    keys: [256]Button = @splat(.{}),
    mouse_buttons: [5]Button = @splat(.{}),
    mouse_dx: i32 = 0,
    mouse_dy: i32 = 0,
    wheel_vertical: i32 = 0,
    wheel_horizontal: i32 = 0,
    pads: [4]Pad = @splat(.{}),
};

pub const Axis2 = extern struct { x: f32 = 0, y: f32 = 0 };
pub const Deadzone = extern struct {
    inner: f32 = 0.18,
    outer: f32 = 0.95,

    pub fn valid(self: Deadzone) bool {
        return self.inner >= 0 and self.outer > self.inner and self.outer <= 1;
    }

    pub fn apply(self: Deadzone, x: i16, y: i16) Axis2 {
        if (!self.valid()) return .{};
        const a = stickValue(x);
        const b = stickValue(y);
        const len = @sqrt(a * a + b * b);
        if (len <= self.inner) return .{};
        const magnitude = @min(1, (len - self.inner) / (self.outer - self.inner));
        return .{ .x = a / len * magnitude, .y = b / len * magnitude };
    }
};

fn stickValue(raw: i16) f32 {
    return @as(f32, @floatFromInt(raw)) / @as(f32, if (raw < 0) 32768 else 32767);
}

pub const SourceKind = enum(u8) { key, mouse_button, mouse_delta, wheel, pad_button, pad_axis };
pub const TargetKind = enum(u8) { action, axis_x, axis_y };
pub const any_pad: u8 = 255;
pub const no_mouse_gate: u8 = 255;
pub const shift: u8 = 1;
pub const ctrl: u8 = 2;
pub const alt: u8 = 4;

pub const Source = extern struct {
    kind: SourceKind,
    code: u8,
    pad: u8 = any_pad,

    fn valid(self: Source) bool {
        return switch (self.kind) {
            .key => true,
            .mouse_button => self.code < 5,
            .mouse_delta, .wheel => self.code < 2,
            .pad_button => self.code < 16 and (self.pad < 4 or self.pad == any_pad),
            .pad_axis => self.code < 6 and (self.pad < 4 or self.pad == any_pad),
        };
    }

    fn overlaps(a: Source, b: Source) bool {
        if (a.kind != b.kind or a.code != b.code) return false;
        return switch (a.kind) {
            .pad_button, .pad_axis => a.pad == b.pad or a.pad == any_pad or b.pad == any_pad,
            else => true,
        };
    }
};

pub const Binding = extern struct {
    source: Source,
    target: TargetKind,
    index: u8,
    modifiers: u8 = 0,
    mouse_gate: u8 = no_mouse_gate,
    scale: f32 = 1,
};

pub const Action = extern struct {
    down: u8 = 0,
    pressed: u8 = 0,
    released: u8 = 0,
};
const max_actions = 64;
const max_axes = 32;
const max_bindings = 256;
const InputValue = struct { value: f32 = 0, pressed: bool = false, released: bool = false };

fn keyModifiers(sample: *const Sample) u8 {
    var result: u8 = 0;
    if (sample.keys[0xa0].down != 0 or sample.keys[0xa1].down != 0 or sample.keys[0x10].down != 0) result |= shift;
    if (sample.keys[0xa2].down != 0 or sample.keys[0xa3].down != 0 or sample.keys[0x11].down != 0) result |= ctrl;
    if (sample.keys[0xa4].down != 0 or sample.keys[0xa5].down != 0 or sample.keys[0x12].down != 0) result |= alt;
    return result;
}
fn digital(button: Button) InputValue {
    return .{ .value = @floatFromInt(button.down), .pressed = button.pressed != 0, .released = button.released != 0 };
}

pub const Map = struct {
    bindings: [max_bindings]Binding = undefined,
    binding_count: usize = 0,
    actions: [max_actions]Action = @splat(.{}),
    latched: [max_actions]Action = @splat(.{}),
    axes: [max_axes]Axis2 = @splat(.{}),
    axis_clamp: [max_axes]bool = @splat(true),
    deadzone: Deadzone = .{},

    fn validate(binding: Binding) !void {
        if (!binding.source.valid() or binding.modifiers & ~@as(u8, 7) != 0 or
            (binding.mouse_gate >= 5 and binding.mouse_gate != no_mouse_gate) or
            !std.math.isFinite(binding.scale) or binding.scale == 0) return error.InvalidBinding;
        switch (binding.target) {
            .action => {
                if (binding.index >= max_actions or
                    (binding.source.kind != .key and binding.source.kind != .mouse_button and binding.source.kind != .pad_button))
                    return error.InvalidBinding;
            },
            .axis_x, .axis_y => if (binding.index >= max_axes) return error.InvalidBinding,
        }
    }

    pub fn conflict(self: *const Map, binding: Binding, skip: ?usize) ?usize {
        for (self.bindings[0..self.binding_count], 0..) |old, i| {
            if (skip != null and skip.? == i) continue;
            if (old.source.overlaps(binding.source) and old.modifiers == binding.modifiers and old.mouse_gate == binding.mouse_gate)
                return i;
        }
        return null;
    }

    pub fn add(self: *Map, binding: Binding) !void {
        try validate(binding);
        if (self.conflict(binding, null) != null) return error.DuplicateBinding;
        if (self.binding_count == max_bindings) return error.BindingCapacityExceeded;
        self.bindings[self.binding_count] = binding;
        self.binding_count += 1;
    }

    pub fn rebind(self: *Map, index: usize, source: Source, modifiers: u8) !void {
        if (index >= self.binding_count) return error.InvalidBinding;
        var replacement = self.bindings[index];
        replacement.source = source;
        replacement.modifiers = modifiers;
        try validate(replacement);
        if (self.conflict(replacement, index) != null) return error.DuplicateBinding;
        self.bindings[index] = replacement;
    }

    pub fn detectNext(sample: *const Sample) ?Source {
        for (sample.keys, 0..) |button, i| if (button.pressed != 0) {
            if (i != 0x10 and i != 0x11 and i != 0x12 and (i < 0xa0 or i > 0xa5))
                return .{ .kind = .key, .code = @intCast(i) };
        };
        for (sample.mouse_buttons, 0..) |button, i| if (button.pressed != 0) {
            return .{ .kind = .mouse_button, .code = @intCast(i) };
        };
        for (sample.pads, 0..) |pad, i| {
            if (pad.pressed != 0) return .{ .kind = .pad_button, .pad = @intCast(i), .code = @intCast(@ctz(pad.pressed)) };
            if (pad.connected != 0) {
                const values = [_]f32{ stickValue(pad.lx), stickValue(pad.ly), stickValue(pad.rx), stickValue(pad.ry), @as(f32, @floatFromInt(pad.lt)) / 255, @as(f32, @floatFromInt(pad.rt)) / 255 };
                for (values, 0..) |v, code| if (@abs(v) > 0.8) {
                    return .{ .kind = .pad_axis, .pad = @intCast(i), .code = @intCast(code) };
                };
            }
        }
        if (sample.wheel_vertical != 0) return .{ .kind = .wheel, .code = 0 };
        if (sample.wheel_horizontal != 0) return .{ .kind = .wheel, .code = 1 };
        if (@abs(@as(i64, sample.mouse_dx)) > 4) return .{ .kind = .mouse_delta, .code = 0 };
        if (@abs(@as(i64, sample.mouse_dy)) > 4) return .{ .kind = .mouse_delta, .code = 1 };
        return null;
    }

    fn read(self: *const Map, sample: *const Sample, source: Source) InputValue {
        switch (source.kind) {
            .key => return digital(sample.keys[source.code]),
            .mouse_button => return digital(sample.mouse_buttons[source.code]),
            .mouse_delta => return .{ .value = @floatFromInt(if (source.code == 0) sample.mouse_dx else sample.mouse_dy) },
            .wheel => return .{ .value = @as(f32, @floatFromInt(if (source.code == 0) sample.wheel_vertical else sample.wheel_horizontal)) / 120 },
            .pad_button, .pad_axis => {
                var result: InputValue = .{};
                for (sample.pads, 0..) |pad, i| {
                    if (source.pad != any_pad and source.pad != i) continue;
                    if (source.kind == .pad_button) {
                        const mask = @as(u16, 1) << @intCast(source.code);
                        if (pad.connected != 0 and pad.buttons & mask != 0) result.value = 1;
                        result.pressed = result.pressed or pad.pressed & mask != 0;
                        result.released = result.released or pad.released & mask != 0;
                    } else if (pad.connected != 0) {
                        const left = self.deadzone.apply(pad.lx, pad.ly);
                        const right = self.deadzone.apply(pad.rx, pad.ry);
                        const values = [_]f32{ left.x, left.y, right.x, right.y, @as(f32, @floatFromInt(pad.lt)) / 255, @as(f32, @floatFromInt(pad.rt)) / 255 };
                        if (@abs(values[source.code]) > @abs(result.value)) result.value = values[source.code];
                    }
                }
                return result;
            },
        }
    }

    pub fn beginFrame(self: *Map, sample: *const Sample) void {
        var next: [max_actions]Action = @splat(.{});
        @memset(&self.axes, .{});
        const modifiers = keyModifiers(sample);
        for (self.bindings[0..self.binding_count]) |binding| {
            if (modifiers & binding.modifiers != binding.modifiers) continue;
            if (binding.mouse_gate != no_mouse_gate and sample.mouse_buttons[binding.mouse_gate].down == 0) continue;
            const value = self.read(sample, binding.source);
            switch (binding.target) {
                .action => {
                    const action = &next[binding.index];
                    action.down |= @intFromBool(value.value != 0);
                    action.pressed |= @intFromBool(value.pressed);
                    action.released |= @intFromBool(value.released);
                },
                .axis_x => self.axes[binding.index].x += value.value * binding.scale,
                .axis_y => self.axes[binding.index].y += value.value * binding.scale,
            }
        }
        for (&self.axes, self.axis_clamp) |*axis, clamp| if (clamp) {
            axis.x = std.math.clamp(axis.x, -1, 1);
            axis.y = std.math.clamp(axis.y, -1, 1);
            const length_sq = axis.x * axis.x + axis.y * axis.y;
            if (length_sq > 1) {
                const scale = 1 / @sqrt(length_sq);
                axis.x *= scale;
                axis.y *= scale;
            }
        };
        for (&self.actions, &self.latched, next) |*action, *latched, value| {
            const was_down = action.down != 0;
            const is_down = value.down != 0;
            // A press and release between two frame samples is not lost.
            const pressed = !was_down and (is_down or value.pressed != 0);
            const released = !is_down and (was_down or (value.released != 0 and pressed));
            action.* = .{ .down = value.down, .pressed = @intFromBool(pressed), .released = @intFromBool(released) };
            latched.down = action.down;
            latched.pressed |= action.pressed;
            latched.released |= action.released;
        }
    }

    // Called once per fixed simulation step; edges survive intervening frames.
    pub fn consumeFixed(self: *Map, out: *[max_actions]Action) void {
        out.* = self.latched;
        for (&self.latched) |*a| a.* = .{ .down = a.down };
    }

    pub fn saveBindings(self: *const Map, out: []u8) ![]const u8 {
        const header = "kestrel-input-bindings 1\n";
        if (out.len < header.len) return error.NoSpaceLeft;
        @memcpy(out[0..header.len], header);
        var cursor: usize = header.len;
        for (self.bindings[0..self.binding_count]) |binding| {
            const line = try std.fmt.bufPrint(out[cursor..], "{s} {d} {d} {s} {d} {d} {d} {d}\n", .{
                @tagName(binding.source.kind), binding.source.code, binding.source.pad, @tagName(binding.target),
                binding.index,                 binding.modifiers,   binding.mouse_gate, binding.scale,
            });
            cursor += line.len;
        }
        return out[0..cursor];
    }

    pub fn loadBindings(self: *Map, bytes: []const u8) !void {
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        const first = lines.next() orelse return error.InvalidBindingFile;
        if (!std.mem.eql(u8, std.mem.trim(u8, first, "\r"), "kestrel-input-bindings 1")) return error.InvalidBindingFile;
        var replacement: Map = .{ .axis_clamp = self.axis_clamp, .deadzone = self.deadzone };
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            var fields = std.mem.tokenizeAny(u8, line, " \t");
            const kind = std.meta.stringToEnum(SourceKind, fields.next() orelse return error.InvalidBindingFile) orelse return error.InvalidBindingFile;
            const code = try std.fmt.parseUnsigned(u8, fields.next() orelse return error.InvalidBindingFile, 10);
            const pad = try std.fmt.parseUnsigned(u8, fields.next() orelse return error.InvalidBindingFile, 10);
            const target = std.meta.stringToEnum(TargetKind, fields.next() orelse return error.InvalidBindingFile) orelse return error.InvalidBindingFile;
            const index = try std.fmt.parseUnsigned(u8, fields.next() orelse return error.InvalidBindingFile, 10);
            const modifiers = try std.fmt.parseUnsigned(u8, fields.next() orelse return error.InvalidBindingFile, 10);
            const gate = try std.fmt.parseUnsigned(u8, fields.next() orelse return error.InvalidBindingFile, 10);
            const scale = try std.fmt.parseFloat(f32, fields.next() orelse return error.InvalidBindingFile);
            if (fields.next() != null) return error.InvalidBindingFile;
            try replacement.add(.{ .source = .{ .kind = kind, .code = code, .pad = pad }, .target = target, .index = index, .modifiers = modifiers, .mouse_gate = gate, .scale = scale });
        }
        self.* = replacement;
    }
};

pub const replay = @import("replay.zig");

test {
    _ = @import("tests.zig");
    _ = replay;
}
