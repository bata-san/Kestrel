/// Reserved for selecting the Tracy backend when it is integrated.
pub const tracy_enabled = @import("build_options").tracy;

pub const Zone = struct {
    pub inline fn end(_: Zone) void {}
};

pub inline fn zone(comptime _: []const u8) Zone {
    return .{};
}

pub inline fn frameMark() void {}
