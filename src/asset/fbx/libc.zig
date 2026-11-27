//! The C runtime surface ufbx is built against (`UFBX_NO_LIBC`, see `build.zig`):
//! `<math.h>` and `<string.h>` functions with the `ufbx_` prefix. Allocation
//! goes through `ufbx_allocator` callbacks instead (`UFBX_NO_MALLOC`), and files
//! are read by Kestrel (`UFBX_NO_STDIO`).

const std = @import("std");

export fn ufbx_sqrt(x: f64) f64 {
    return @sqrt(x);
}
export fn ufbx_sin(x: f64) f64 {
    return @sin(x);
}
export fn ufbx_cos(x: f64) f64 {
    return @cos(x);
}
export fn ufbx_tan(x: f64) f64 {
    return @tan(x);
}
export fn ufbx_asin(x: f64) f64 {
    return std.math.asin(x);
}
export fn ufbx_acos(x: f64) f64 {
    return std.math.acos(x);
}
export fn ufbx_atan(x: f64) f64 {
    return std.math.atan(x);
}
export fn ufbx_atan2(y: f64, x: f64) f64 {
    return std.math.atan2(y, x);
}
export fn ufbx_pow(x: f64, y: f64) f64 {
    return std.math.pow(f64, x, y);
}
export fn ufbx_fmin(a: f64, b: f64) f64 {
    if (std.math.isNan(a)) return b;
    if (std.math.isNan(b)) return a;
    return @min(a, b);
}
export fn ufbx_fmax(a: f64, b: f64) f64 {
    if (std.math.isNan(a)) return b;
    if (std.math.isNan(b)) return a;
    return @max(a, b);
}
export fn ufbx_fabs(x: f64) f64 {
    return @abs(x);
}
export fn ufbx_copysign(x: f64, y: f64) f64 {
    return std.math.copysign(x, y);
}
export fn ufbx_nextafter(x: f64, y: f64) f64 {
    return std.math.nextAfter(f64, x, y);
}
/// Round to nearest, ties to even (the default floating-point rounding mode).
export fn ufbx_rint(x: f64) f64 {
    return roundEven(x);
}
export fn ufbx_floor(x: f64) f64 {
    return @floor(x);
}
export fn ufbx_ceil(x: f64) f64 {
    return @ceil(x);
}
export fn ufbx_isnan(x: f64) c_int {
    return @intFromBool(std.math.isNan(x));
}

fn roundEven(x: f64) f64 {
    // Adding and subtracting 2^52 rounds to an integer with ties to even;
    // values at or above 2^52 are already integers.
    const big: f64 = 4503599627370496.0;
    if (!(@abs(x) < big)) return x;
    const r = (@abs(x) + big) - big;
    return std.math.copysign(r, x);
}

export fn ufbx_strlen(str: [*:0]const u8) usize {
    return std.mem.len(str);
}
export fn ufbx_memcpy(dst: ?*anyopaque, src: ?*const anyopaque, count: usize) ?*anyopaque {
    if (count != 0) @memcpy(@as([*]u8, @ptrCast(dst.?))[0..count], @as([*]const u8, @ptrCast(src.?))[0..count]);
    return dst;
}
export fn ufbx_memmove(dst: ?*anyopaque, src: ?*const anyopaque, count: usize) ?*anyopaque {
    if (count != 0) @memmove(@as([*]u8, @ptrCast(dst.?))[0..count], @as([*]const u8, @ptrCast(src.?))[0..count]);
    return dst;
}
export fn ufbx_memset(dst: ?*anyopaque, ch: c_int, count: usize) ?*anyopaque {
    if (count != 0) @memset(@as([*]u8, @ptrCast(dst.?))[0..count], @truncate(@as(c_uint, @bitCast(ch))));
    return dst;
}
export fn ufbx_memchr(ptr: ?*const anyopaque, value: c_int, count: usize) ?*const anyopaque {
    if (count == 0) return null;
    const bytes = @as([*]const u8, @ptrCast(ptr.?))[0..count];
    const index = std.mem.indexOfScalar(u8, bytes, @truncate(@as(c_uint, @bitCast(value)))) orelse return null;
    return bytes.ptr + index;
}
export fn ufbx_memcmp(a: ?*const anyopaque, b: ?*const anyopaque, count: usize) c_int {
    if (count == 0) return 0;
    const x = @as([*]const u8, @ptrCast(a.?))[0..count];
    const y = @as([*]const u8, @ptrCast(b.?))[0..count];
    for (x, y) |p, q| if (p != q) return @as(c_int, p) - @as(c_int, q);
    return 0;
}
export fn ufbx_strcmp(a: [*:0]const u8, b: [*:0]const u8) c_int {
    var i: usize = 0;
    while (a[i] == b[i] and a[i] != 0) i += 1;
    return @as(c_int, a[i]) - @as(c_int, b[i]);
}
export fn ufbx_strncmp(a: [*:0]const u8, b: [*:0]const u8, count: usize) c_int {
    var i: usize = 0;
    while (i < count) : (i += 1) {
        if (a[i] != b[i]) return @as(c_int, a[i]) - @as(c_int, b[i]);
        if (a[i] == 0) return 0;
    }
    return 0;
}

test "rint rounds ties to even" {
    try std.testing.expectEqual(@as(f64, 2), ufbx_rint(2.5));
    try std.testing.expectEqual(@as(f64, 4), ufbx_rint(3.5));
    try std.testing.expectEqual(@as(f64, -2), ufbx_rint(-2.5));
    try std.testing.expectEqual(@as(f64, 1), ufbx_rint(0.75));
    try std.testing.expectEqual(@as(f64, 1e300), ufbx_rint(1e300));
}

test "string functions" {
    try std.testing.expectEqual(@as(usize, 3), ufbx_strlen("abc"));
    try std.testing.expect(ufbx_strcmp("abc", "abd") < 0);
    try std.testing.expectEqual(@as(c_int, 0), ufbx_strncmp("abcx", "abcy", 3));
    try std.testing.expect(ufbx_memcmp("ab", "aa", 2) > 0);
    const s = "hello";
    try std.testing.expectEqual(@as(?*const anyopaque, s[2..].ptr), ufbx_memchr(s, 'l', 5));
}
