const drop = @import("drop.zig");
const input = @import("input.zig");
const vmem = @import("vmem.zig");

const Hwnd = *opaque {};
const Handle = *anyopaque;
const WndProc = *const fn (Hwnd, u32, usize, isize) callconv(.winapi) isize;

const Point = extern struct { x: i32, y: i32 };
const Rect = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
const Message = extern struct {
    window: ?Hwnd,
    id: u32,
    wparam: usize,
    lparam: isize,
    time: u32,
    point: Point,
};
const WindowClass = extern struct {
    size: u32 = @sizeOf(WindowClass),
    style: u32 = 0,
    proc: WndProc,
    class_extra: i32 = 0,
    window_extra: i32 = 0,
    instance: Handle,
    icon: ?Handle = null,
    cursor: ?Handle,
    background: ?Handle,
    menu_name: ?[*:0]const u16 = null,
    name: [*:0]const u16,
    small_icon: ?Handle = null,
};

extern "kernel32" fn GetModuleHandleW(name: ?[*:0]const u16) callconv(.winapi) ?Handle;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn SetLastError(code: u32) callconv(.winapi) void;
extern "user32" fn SetThreadDpiAwarenessContext(context: isize) callconv(.winapi) isize;
extern "user32" fn RegisterClassExW(class: *const WindowClass) callconv(.winapi) u16;
extern "user32" fn UnregisterClassW(name: [*:0]const u16, instance: Handle) callconv(.winapi) i32;
extern "user32" fn LoadCursorW(instance: ?Handle, name: [*:0]const u16) callconv(.winapi) ?Handle;
extern "user32" fn CreateWindowExW(ex_style: u32, class: [*:0]const u16, title: [*:0]const u16, style: u32, x: i32, y: i32, width: i32, height: i32, parent: ?Hwnd, menu: ?Handle, instance: Handle, param: ?*anyopaque) callconv(.winapi) ?Hwnd;
extern "user32" fn DestroyWindow(window: Hwnd) callconv(.winapi) i32;
extern "user32" fn ShowWindow(window: Hwnd, command: i32) callconv(.winapi) i32;
extern "user32" fn GetDpiForWindow(window: Hwnd) callconv(.winapi) u32;
extern "user32" fn AdjustWindowRectExForDpi(rect: *Rect, style: u32, has_menu: i32, ex_style: u32, dpi: u32) callconv(.winapi) i32;
extern "user32" fn SetWindowPos(window: Hwnd, after: ?Hwnd, x: i32, y: i32, width: i32, height: i32, flags: u32) callconv(.winapi) i32;
extern "user32" fn IsIconic(window: Hwnd) callconv(.winapi) i32;
extern "user32" fn GetClientRect(window: Hwnd, rect: *Rect) callconv(.winapi) i32;
extern "user32" fn GetCursorPos(point: *Point) callconv(.winapi) i32;
extern "user32" fn ScreenToClient(window: Hwnd, point: *Point) callconv(.winapi) i32;
extern "user32" fn GetWindowLongPtrW(window: Hwnd, index: i32) callconv(.winapi) isize;
extern "user32" fn SetWindowLongPtrW(window: Hwnd, index: i32, value: isize) callconv(.winapi) isize;
extern "user32" fn PeekMessageW(message: *Message, window: ?Hwnd, first: u32, last: u32, remove: u32) callconv(.winapi) i32;
extern "user32" fn TranslateMessage(message: *const Message) callconv(.winapi) i32;
extern "user32" fn DispatchMessageW(message: *const Message) callconv(.winapi) isize;
extern "user32" fn DefWindowProcW(window: Hwnd, message: u32, wparam: usize, lparam: isize) callconv(.winapi) isize;
extern "user32" fn OpenClipboard(window: ?Hwnd) callconv(.winapi) i32;
extern "user32" fn CloseClipboard() callconv(.winapi) i32;
extern "user32" fn GetClipboardData(format: u32) callconv(.winapi) ?Handle;
extern "kernel32" fn GlobalLock(mem: Handle) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GlobalUnlock(mem: Handle) callconv(.winapi) i32;

const class_name = [_:0]u16{ 'K', 'e', 's', 't', 'r', 'e', 'l', 'W', 'i', 'n', 'd', 'o', 'w' };
const per_monitor_v2: isize = -4;
const gwlp_userdata: i32 = -21;
const cw_use_default: i32 = -0x8000_0000;
const ws_caption: u32 = 0x00c0_0000;
const ws_sysmenu: u32 = 0x0008_0000;
const ws_minimizebox: u32 = 0x0002_0000;
const ws_maximizebox: u32 = 0x0001_0000;
const ws_thickframe: u32 = 0x0004_0000;
const sw_show: i32 = 5;
const swp_nomove: u32 = 0x0002;
const swp_nozorder: u32 = 0x0004;
const swp_noactivate: u32 = 0x0010;
const pm_remove: u32 = 0x0001;
const wm_setfocus: u32 = 0x0007;
const wm_killfocus: u32 = 0x0008;
const wm_close: u32 = 0x0010;
const wm_quit: u32 = 0x0012;
const wm_ncdestroy: u32 = 0x0082;
const wm_char: u32 = 0x0102;
const wm_input: u32 = 0x00ff;
const wm_dropfiles: u32 = 0x0233;
const wm_dpichanged: u32 = 0x02e0;

const State = struct {
    input: input.InputState = .{},
    drops: drop.DropQueue = .{},
    chars: [32]u32 = @splat(0),
    char_count: u8 = 0,
    focused: bool = false,
    closing: bool = false,
};

pub const ClientSize = extern struct { width: u32, height: u32 };
pub const NativeHandle = extern struct { hwnd: usize, hinstance: usize };

pub const Options = struct {
    title: [:0]const u16,
    client_size: ClientSize,
    resizable: bool = true,
};

/// Owns the main window and the process's keyboard and mouse registrations.
/// Create, pump, and destroy on the same thread.
pub const Window = struct {
    hwnd: Hwnd,
    instance: Handle,

    pub fn create(opts: Options) !Window {
        if (opts.client_size.width == 0 or opts.client_size.height == 0) return error.InvalidClientSize;
        const width = @import("std").math.cast(i32, opts.client_size.width) orelse return error.InvalidClientSize;
        const height = @import("std").math.cast(i32, opts.client_size.height) orelse return error.InvalidClientSize;
        const previous_dpi = SetThreadDpiAwarenessContext(per_monitor_v2);
        if (previous_dpi == 0) return error.DpiAwarenessFailed;
        defer _ = SetThreadDpiAwarenessContext(previous_dpi);

        const instance = GetModuleHandleW(null) orelse return error.ModuleHandleFailed;
        const class: WindowClass = .{
            .proc = windowProc,
            .instance = instance,
            .cursor = LoadCursorW(null, @ptrFromInt(32512)), // IDC_ARROW
            .background = @ptrFromInt(6), // COLOR_WINDOW + 1
            .name = &class_name,
        };
        if (RegisterClassExW(&class) == 0) return error.WindowClassRegistrationFailed;
        errdefer _ = UnregisterClassW(&class_name, instance);

        const fixed_style = ws_caption | ws_sysmenu | ws_minimizebox;
        const style = if (opts.resizable) fixed_style | ws_maximizebox | ws_thickframe else fixed_style;
        const hwnd = CreateWindowExW(0, &class_name, opts.title, style, cw_use_default, cw_use_default, cw_use_default, cw_use_default, null, null, instance, null) orelse return error.WindowCreationFailed;
        errdefer _ = DestroyWindow(hwnd);

        var rect: Rect = .{ .left = 0, .top = 0, .right = width, .bottom = height };
        const dpi = GetDpiForWindow(hwnd);
        if (dpi == 0 or AdjustWindowRectExForDpi(&rect, style, 0, 0, dpi) == 0) return error.WindowSizingFailed;
        if (!position(hwnd, rect, swp_nomove)) return error.WindowSizingFailed;
        try attachState(hwnd);
        drop.enableFileDrop(hwnd);
        try input.register(hwnd);
        _ = ShowWindow(hwnd, sw_show);
        return .{ .hwnd = hwnd, .instance = instance };
    }

    pub fn pumpEvents(self: Window) void {
        const state = windowState(self.hwnd) orelse return;
        state.input.beginFrame();
        state.char_count = 0;
        var message: Message = undefined;
        while (PeekMessageW(&message, null, 0, 0, pm_remove) != 0) {
            if (message.id == wm_quit) {
                if (windowState(self.hwnd)) |live_state| live_state.closing = true;
                break;
            }
            _ = TranslateMessage(&message);
            _ = DispatchMessageW(&message);
        }
    }

    pub fn shouldClose(self: Window) bool {
        const state = windowState(self.hwnd) orelse return true;
        return state.closing;
    }

    pub fn popDroppedFile(self: Window, out_path: []u8) ?drop.DroppedFile {
        const state = windowState(self.hwnd) orelse return null;
        return state.drops.pop(out_path);
    }

    pub fn inputState(self: Window) input.InputState {
        const state = windowState(self.hwnd) orelse return .{};
        return state.input;
    }

    /// Copy characters typed via WM_CHAR during the last `pumpEvents()` call (zero allocations).
    pub fn typedChars(self: Window, out: *[32]u32) u8 {
        const state = windowState(self.hwnd) orelse return 0;
        const n = state.char_count;
        @memcpy(out[0..n], state.chars[0..n]);
        return n;
    }

    /// Read plain UTF-8 text from the Windows clipboard into `out` (zero allocations).
    pub fn readClipboardUtf8(self: Window, out: []u8) []const u8 {
        if (OpenClipboard(self.hwnd) == 0) return "";
        defer _ = CloseClipboard();
        const cf_unicodetext: u32 = 13;
        const handle = GetClipboardData(cf_unicodetext) orelse return "";
        const ptr = GlobalLock(handle) orelse return "";
        defer _ = GlobalUnlock(handle);
        const wide_ptr: [*:0]const u16 = @ptrCast(@alignCast(ptr));
        var wide_len: usize = 0;
        while (wide_ptr[wide_len] != 0 and wide_len < 1024) : (wide_len += 1) {}
        if (wide_len == 0) return "";
        const std = @import("std");
        if (std.unicode.calcWtf8Len(wide_ptr[0..wide_len]) > out.len) return "";
        const written = std.unicode.wtf16LeToWtf8(out, wide_ptr[0..wide_len]);
        return out[0..written];
    }

    pub const CursorPos = struct { x: f32, y: f32 };

    pub fn cursorClientPos(self: Window) CursorPos {
        var pt: Point = .{ .x = 0, .y = 0 };
        if (GetCursorPos(&pt) != 0) {
            _ = ScreenToClient(self.hwnd, &pt);
        }
        return .{ .x = @floatFromInt(pt.x), .y = @floatFromInt(pt.y) };
    }

    pub fn clientSize(self: Window) ClientSize {
        var rect: Rect = undefined;
        if (IsIconic(self.hwnd) != 0 or GetClientRect(self.hwnd, &rect) == 0) return .{ .width = 0, .height = 0 };
        return .{ .width = @intCast(rect.right), .height = @intCast(rect.bottom) };
    }

    pub fn nativeHandle(self: Window) NativeHandle {
        return .{ .hwnd = @intFromPtr(self.hwnd), .hinstance = @intFromPtr(self.instance) };
    }

    pub fn destroy(self: Window) void {
        input.unregister();
        _ = DestroyWindow(self.hwnd);
        _ = UnregisterClassW(&class_name, self.instance);
    }
};

fn position(hwnd: Hwnd, rect: Rect, flags: u32) bool {
    const width = @subWithOverflow(rect.right, rect.left);
    const height = @subWithOverflow(rect.bottom, rect.top);
    if (width[1] != 0 or height[1] != 0 or width[0] <= 0 or height[0] <= 0) return false;
    return SetWindowPos(hwnd, null, rect.left, rect.top, width[0], height[0], flags | swp_nozorder | swp_noactivate) != 0;
}

fn attachState(hwnd: Hwnd) !void {
    const memory = try vmem.reserve(@sizeOf(State));
    errdefer vmem.release(memory) catch unreachable;
    try vmem.commit(memory, @sizeOf(State));
    const state: *State = @ptrCast(@alignCast(memory));
    state.* = .{};
    SetLastError(0);
    if (SetWindowLongPtrW(hwnd, gwlp_userdata, @bitCast(@intFromPtr(state))) == 0 and GetLastError() != 0) {
        return error.WindowStateAttachmentFailed;
    }
}

fn windowState(hwnd: Hwnd) ?*State {
    const address: usize = @bitCast(GetWindowLongPtrW(hwnd, gwlp_userdata));
    return @ptrFromInt(address);
}

fn windowProc(hwnd: Hwnd, message: u32, wparam: usize, lparam: isize) callconv(.winapi) isize {
    switch (message) {
        wm_close => if (windowState(hwnd)) |state| {
            state.closing = true;
            return 0;
        },
        wm_setfocus => if (windowState(hwnd)) |state| {
            state.focused = true;
        },
        wm_killfocus => if (windowState(hwnd)) |state| {
            state.focused = false;
            state.input.releaseAll();
        },
        wm_char => if (windowState(hwnd)) |state| {
            if (state.char_count < state.chars.len) {
                state.chars[state.char_count] = @truncate(wparam);
                state.char_count += 1;
            }
            return 0;
        },
        wm_input => if (windowState(hwnd)) |state| {
            if (state.focused) input.readRawInput(&state.input, lparam);
            // DefWindowProcW performs the foreground raw-input cleanup.
        },
        wm_dropfiles => if (windowState(hwnd)) |state| {
            state.drops.handleWin32Drop(wparam);
            return 0;
        },
        wm_dpichanged => {
            const rect: *const Rect = @ptrFromInt(@as(usize, @bitCast(lparam)));
            _ = position(hwnd, rect.*, 0);
            return 0;
        },
        wm_ncdestroy => if (windowState(hwnd)) |state| {
            _ = SetWindowLongPtrW(hwnd, gwlp_userdata, 0);
            vmem.release(@ptrCast(state)) catch unreachable;
        },
        else => {},
    }
    return DefWindowProcW(hwnd, message, wparam, lparam);
}
