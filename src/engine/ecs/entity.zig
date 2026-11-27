//! 32-bit generational entity handle (same split as core.memory.Handle:
//! 20 index bits, 12 generation bits, generation 0 is never live).

const std = @import("std");

pub const Index = u20;
pub const Generation = u12;
pub const max_entities: usize = @as(usize, 1) << @bitSizeOf(Index);
pub const max_generation: u16 = std.math.maxInt(Generation);

pub const Entity = extern struct {
    bits: u32,

    pub const none: Entity = .{ .bits = 0 };

    pub fn init(slot: u32, gen: u16) Entity {
        std.debug.assert(slot < max_entities and gen <= max_generation);
        return .{ .bits = (@as(u32, gen) << @bitSizeOf(Index)) | slot };
    }

    pub fn index(self: Entity) u32 {
        return @as(Index, @truncate(self.bits));
    }

    pub fn generation(self: Entity) u16 {
        return @as(Generation, @truncate(self.bits >> @bitSizeOf(Index)));
    }

    pub fn isNone(self: Entity) bool {
        return self.bits == 0;
    }

    pub fn eql(a: Entity, b: Entity) bool {
        return a.bits == b.bits;
    }
};

test "entity packs index and generation" {
    const e = Entity.init(12345, 7);
    try std.testing.expectEqual(@as(u32, 12345), e.index());
    try std.testing.expectEqual(@as(u16, 7), e.generation());
    try std.testing.expectEqual(4, @sizeOf(Entity));
    try std.testing.expect(Entity.none.isNone());
}
