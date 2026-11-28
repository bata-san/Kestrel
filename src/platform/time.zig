const std = @import("std");
const builtin = @import("builtin");

pub const Ticks = u64;

const Handle = *anyopaque;
const ns_per_second: u64 = 1_000_000_000;
const ns_per_ms: u64 = 1_000_000;
const create_waitable_timer_high_resolution: u32 = 0x2;
const timer_access: u32 = 0x0010_0002; // SYNCHRONIZE | TIMER_MODIFY_STATE
const infinite: u32 = 0xffff_ffff;

extern "kernel32" fn QueryPerformanceCounter(value: *i64) callconv(.winapi) i32;
extern "kernel32" fn QueryPerformanceFrequency(value: *i64) callconv(.winapi) i32;
extern "kernel32" fn CreateWaitableTimerExW(attributes: ?*anyopaque, name: ?[*:0]const u16, flags: u32, access: u32) callconv(.winapi) ?Handle;
extern "kernel32" fn SetWaitableTimer(timer: Handle, due: *const i64, period: i32, callback: ?*const fn (?*anyopaque, u32, u32) callconv(.winapi) void, argument: ?*anyopaque, resume_system: i32) callconv(.winapi) i32;
extern "kernel32" fn WaitForSingleObject(handle: Handle, timeout_ms: u32) callconv(.winapi) u32;
extern "kernel32" fn CloseHandle(handle: Handle) callconv(.winapi) i32;
extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;
extern "winmm" fn timeBeginPeriod(ms: u32) callconv(.winapi) u32;
extern "winmm" fn timeEndPeriod(ms: u32) callconv(.winapi) u32;

threadlocal var sleep_initialized = false;
threadlocal var sleep_timer: ?Handle = null;
threadlocal var sleep_period_set = false;

pub fn now() Ticks {
    var value: i64 = 0;
    if (QueryPerformanceCounter(&value) == 0) unreachable;
    return @intCast(value);
}

fn frequency() u64 {
    var value: i64 = 0;
    if (QueryPerformanceFrequency(&value) == 0) unreachable;
    return @intCast(value);
}

pub fn ticksToNs(ticks: Ticks) u64 {
    return @intCast(@min(@as(u128, ticks) * ns_per_second / frequency(), 0xffff_ffff_ffff_ffff));
}

pub fn ticksToSeconds(ticks: Ticks) f64 {
    return @as(f64, @floatFromInt(ticks)) / @as(f64, @floatFromInt(frequency()));
}

/// Call on the waiting thread during startup to prepare reusable OS resources.
pub fn initSleep() void {
    if (sleep_initialized) return;
    sleep_timer = CreateWaitableTimerExW(null, null, create_waitable_timer_high_resolution, timer_access);
    sleep_period_set = timeBeginPeriod(1) == 0;
    sleep_initialized = true;
}

pub fn deinitSleep() void {
    if (sleep_timer) |timer| _ = CloseHandle(timer);
    if (sleep_period_set) _ = timeEndPeriod(1);
    sleep_timer = null;
    sleep_period_set = false;
    sleep_initialized = false;
}

/// Wait against QPC, leaving a short margin for the final spin.
pub fn sleepPrecise(ns: u64) void {
    if (ns == 0) return;
    const hz = frequency();
    const duration: Ticks = @intCast(@min((@as(u128, ns) * hz + ns_per_second - 1) / ns_per_second, 0xffff_ffff_ffff_ffff));
    const start = now();
    const high_res_margin = @max(1, hz / 2_000);
    const sleep_margin = @max(1, if (sleep_period_set) hz / 500 else hz / 50);
    var timer = sleep_timer;
    while (true) {
        const remaining = duration -| (now() - start);
        if (remaining == 0) return;
        if (timer) |handle| {
            if (remaining > high_res_margin) {
                if (waitOnTimer(handle, remaining - high_res_margin, hz)) continue;
                timer = null;
            }
        }
        if (remaining > sleep_margin) {
            const ms = @as(u128, remaining - sleep_margin) * 1_000 / hz;
            if (ms != 0) {
                Sleep(@intCast(@min(ms, infinite - 1)));
                continue;
            }
        }
        std.atomic.spinLoopHint();
    }
}

fn waitOnTimer(timer: Handle, ticks: Ticks, hz: u64) bool {
    const units = @as(u128, ticks) * (ns_per_second / 100) / hz;
    if (units == 0) return false;
    const due = -@as(i64, @intCast(@min(units, 0x7fff_ffff_ffff_ffff)));
    return SetWaitableTimer(timer, &due, 0, null, null, 0) != 0 and WaitForSingleObject(timer, infinite) == 0;
}

test "QPC is monotonic and converts elapsed ticks" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    initSleep();
    defer deinitSleep();

    const before = now();
    var previous = before;
    for (0..1_000) |_| {
        const current = now();
        try std.testing.expect(current >= previous);
        previous = current;
    }
    sleepPrecise(4 * ns_per_ms);
    try std.testing.expect(now() > previous);
    const elapsed = now() - before;
    try std.testing.expect(ticksToNs(elapsed) >= 4 * ns_per_ms);
    try std.testing.expect(ticksToSeconds(elapsed) >= 0.004);
    try std.testing.expectEqual(ns_per_second, ticksToNs(frequency()));
    try std.testing.expectEqual(1.0, ticksToSeconds(frequency()));
}
