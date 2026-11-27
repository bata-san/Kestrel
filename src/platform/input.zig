pub const escape_key: u8 = 0x1b;

pub const ButtonState = extern struct {
    down: u8 = 0,
    pressed: u8 = 0,
    released: u8 = 0,

    pub fn withDown(self: ButtonState, down: bool) ButtonState {
        const next: u8 = @intFromBool(down);
        if (self.down == next) return self;
        return .{
            .down = next,
            .pressed = self.pressed | next,
            .released = self.released | (next ^ 1),
        };
    }

    fn clearEdges(self: *ButtonState) void {
        self.* = .{ .down = self.down };
    }
};

pub const InputState = extern struct {
    mouse_dx: i32 = 0,
    mouse_dy: i32 = 0,
    wheel_vertical: i32 = 0,
    wheel_horizontal: i32 = 0,
    // Keys are Win32 virtual-key codes. Buttons are left, right, middle, X1, X2.
    keys: [256]ButtonState = @splat(.{}),
    mouse_buttons: [5]ButtonState = @splat(.{}),
    reserved: u8 = 0,

    pub fn beginFrame(self: *InputState) void {
        self.mouse_dx = 0;
        self.mouse_dy = 0;
        self.wheel_vertical = 0;
        self.wheel_horizontal = 0;
        for (&self.keys) |*key| key.clearEdges();
        for (&self.mouse_buttons) |*button| button.clearEdges();
    }

    pub fn releaseAll(self: *InputState) void {
        for (&self.keys) |*key| key.* = key.withDown(false);
        for (&self.mouse_buttons) |*button| button.* = button.withDown(false);
    }
};

const Handle = *anyopaque;
const RawInputDevice = extern struct {
    usage_page: u16,
    usage: u16,
    flags: u32,
    target: ?Handle,
};

const RawInputHeader = extern struct {
    kind: u32,
    size: u32,
    device: ?Handle,
    wparam: usize,
};

const RawMouse = extern struct {
    flags: u16,
    padding: u16,
    button_flags: u16,
    button_data: i16,
    raw_buttons: u32,
    dx: i32,
    dy: i32,
    extra: u32,
};

const RawKeyboard = extern struct {
    make_code: u16,
    flags: u16,
    reserved: u16,
    virtual_key: u16,
    message: u32,
    extra: u32,
};

const RawInput = extern struct {
    header: RawInputHeader,
    data: extern union {
        mouse: RawMouse,
        keyboard: RawKeyboard,
    },
};

const rid_input: u32 = 0x1000_0003;
const ridev_remove: u32 = 0x1;
const rim_type_mouse: u32 = 0;
const rim_type_keyboard: u32 = 1;
const ri_key_break: u16 = 0x1;
const ri_key_e0: u16 = 0x2;
const mouse_move_absolute: u16 = 0x1;
const mouse_wheel: u16 = 0x0400;
const mouse_hwheel: u16 = 0x0800;

extern "user32" fn RegisterRawInputDevices(devices: [*]const RawInputDevice, count: u32, size: u32) callconv(.winapi) i32;
extern "user32" fn GetRawInputData(raw: Handle, command: u32, buffer: *RawInput, size: *u32, header_size: u32) callconv(.winapi) u32;

fn configureDevices(window: ?Handle, flags: u32) bool {
    const devices = [_]RawInputDevice{
        .{ .usage_page = 1, .usage = 2, .flags = flags, .target = window },
        .{ .usage_page = 1, .usage = 6, .flags = flags, .target = window },
    };
    return RegisterRawInputDevices(&devices, devices.len, @sizeOf(RawInputDevice)) != 0;
}

pub fn register(window: Handle) error{RawInputRegistrationFailed}!void {
    if (!configureDevices(window, 0)) return error.RawInputRegistrationFailed;
}

pub fn unregister() void {
    _ = configureDevices(null, ridev_remove);
}

pub fn readRawInput(state: *InputState, lparam: isize) void {
    const raw: ?Handle = @ptrFromInt(@as(usize, @bitCast(lparam)));
    var packet: RawInput = undefined;
    var size: u32 = @sizeOf(RawInput);
    const read = GetRawInputData(raw orelse return, rid_input, &packet, &size, @sizeOf(RawInputHeader));
    if (read < @sizeOf(RawInputHeader) or read > @sizeOf(RawInput)) return;
    const payload_size = read - @sizeOf(RawInputHeader);
    switch (packet.header.kind) {
        rim_type_mouse => if (payload_size >= @sizeOf(RawMouse)) applyMouse(state, packet.data.mouse),
        rim_type_keyboard => if (payload_size >= @sizeOf(RawKeyboard)) applyKeyboard(state, packet.data.keyboard),
        else => {},
    }
}

fn applyKeyboard(state: *InputState, keyboard: RawKeyboard) void {
    if (keyboard.virtual_key == 0 or keyboard.virtual_key >= 0xff or keyboard.make_code == 0xff) return;
    const extended = keyboard.flags & ri_key_e0 != 0;
    const key = switch (keyboard.virtual_key) {
        0x10 => if (keyboard.make_code == 0x36) @as(u16, 0xa1) else 0xa0, // Shift
        0x11 => if (extended) @as(u16, 0xa3) else 0xa2, // Ctrl
        0x12 => if (extended) @as(u16, 0xa5) else 0xa4, // Alt
        else => keyboard.virtual_key,
    };
    state.keys[key] = state.keys[key].withDown(keyboard.flags & ri_key_break == 0);
}

fn applyMouse(state: *InputState, mouse: RawMouse) void {
    if (mouse.flags & mouse_move_absolute == 0) {
        state.mouse_dx +|= mouse.dx;
        state.mouse_dy +|= mouse.dy;
    }
    for (&state.mouse_buttons, 0..) |*button, index| {
        const down: u16 = @as(u16, 1) << @intCast(index * 2);
        if (mouse.button_flags & down != 0) button.* = button.withDown(true);
        if (mouse.button_flags & (down << 1) != 0) button.* = button.withDown(false);
    }
    if (mouse.button_flags & mouse_wheel != 0) state.wheel_vertical +|= mouse.button_data;
    if (mouse.button_flags & mouse_hwheel != 0) state.wheel_horizontal +|= mouse.button_data;
}

test "input edges accumulate within a frame and repeats do not create edges" {
    const testing = @import("std").testing;
    var state: InputState = .{};
    const key = &state.keys[escape_key];
    key.* = key.withDown(true);
    try testing.expectEqual(ButtonState{ .down = 1, .pressed = 1 }, key.*);

    state.beginFrame();
    key.* = key.withDown(true);
    try testing.expectEqual(ButtonState{ .down = 1 }, key.*);
    key.* = key.withDown(false);
    try testing.expectEqual(ButtonState{ .released = 1 }, key.*);
    key.* = key.withDown(true);
    try testing.expectEqual(ButtonState{ .down = 1, .pressed = 1, .released = 1 }, key.*);

    state.mouse_buttons[0] = .{ .down = 1 };
    state.mouse_dx = 10;
    state.wheel_vertical = -120;
    state.beginFrame();
    try testing.expectEqual(@as(i32, 0), state.mouse_dx);
    try testing.expectEqual(@as(i32, 0), state.wheel_vertical);
    state.releaseAll();
    try testing.expectEqual(ButtonState{ .released = 1 }, key.*);
    try testing.expectEqual(ButtonState{ .released = 1 }, state.mouse_buttons[0]);
    state.beginFrame();
    state.releaseAll();
    try testing.expectEqual(ButtonState{}, key.*);
    try testing.expectEqual(ButtonState{}, state.mouse_buttons[0]);
}
