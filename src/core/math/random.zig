//! Deterministic PCG32 (pcg32_random_r / XSH-RR 64/32, O'Neill 2014).
//! The sequence depends only on (seed, stream), so it is identical on every platform.

const std = @import("std");

pub const Pcg32 = extern struct {
    state: u64,
    inc: u64,

    const multiplier: u64 = 6364136223846793005;

    /// Matches pcg32_srandom_r(initstate = seed, initseq = stream).
    pub fn init(seed: u64, stream: u64) Pcg32 {
        var r: Pcg32 = .{ .state = 0, .inc = (stream << 1) | 1 };
        _ = r.next();
        r.state +%= seed;
        _ = r.next();
        return r;
    }

    pub fn next(self: *Pcg32) u32 {
        const old = self.state;
        self.state = old *% multiplier +% self.inc;
        const xorshifted: u32 = @truncate(((old >> 18) ^ old) >> 27);
        const rot: u5 = @intCast(old >> 59);
        return std.math.rotr(u32, xorshifted, rot);
    }

    /// Unbiased integer in [0, bound). `bound` must be nonzero.
    pub fn below(self: *Pcg32, bound: u32) u32 {
        std.debug.assert(bound != 0);
        const threshold = (0 -% bound) % bound;
        while (true) {
            const r = self.next();
            if (r >= threshold) return r % bound;
        }
    }

    /// Integer in [lo, hi].
    pub fn range(self: *Pcg32, lo: i32, hi: i32) i32 {
        std.debug.assert(lo <= hi);
        const span: u32 = @intCast(@as(i64, hi) - lo + 1);
        if (span == 0) return @bitCast(self.next());
        return @intCast(@as(i64, lo) + self.below(span));
    }

    /// Uniform float in [0, 1) with 24 bits of precision.
    pub fn float(self: *Pcg32) f32 {
        return @as(f32, @floatFromInt(self.next() >> 8)) * (1.0 / 16777216.0);
    }

    pub fn floatRange(self: *Pcg32, lo: f32, hi: f32) f32 {
        return lo + (hi - lo) * self.float();
    }

    pub fn boolean(self: *Pcg32) bool {
        return self.next() & 1 != 0;
    }
};

const testing = std.testing;

test "pcg32 reproduces the reference sequence" {
    // Reference values from pcg32-demo (seed 42, stream 54).
    var r = Pcg32.init(42, 54);
    const expected = [_]u32{ 0xa15c02b7, 0x7b47f409, 0xba1d3330, 0x83d2f293, 0xbfa4784b, 0xcbed606e };
    for (expected) |e| try testing.expectEqual(e, r.next());

    // Same values as std.Random.Pcg's known-answer test (stream, seed swapped in its API).
    var s = Pcg32.init(0x84e9c579ef59bbf7, 0x9394bf54ce5d79de);
    const std_seq = [_]u32{ 2881561918, 3063928540, 1199791034, 2487695858, 1479648952, 3247963454 };
    for (std_seq) |e| try testing.expectEqual(e, s.next());
}

test "pcg32 bounded helpers stay in range" {
    var r = Pcg32.init(1, 1);
    for (0..1000) |_| {
        try testing.expect(r.below(7) < 7);
        const v = r.range(-3, 3);
        try testing.expect(v >= -3 and v <= 3);
        const f = r.float();
        try testing.expect(f >= 0 and f < 1);
    }
}
