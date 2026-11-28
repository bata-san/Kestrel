const std = @import("std");
const File = @import("platform").file.File;

const Adler32 = struct {
    a: u32 = 1,
    b: u32 = 0,

    fn update(self: *Adler32, bytes: []const u8) void {
        for (bytes) |byte| {
            self.a = (self.a + byte) % 65521;
            self.b = (self.b + self.a) % 65521;
        }
    }

    fn final(self: Adler32) u32 {
        return (self.b << 16) | self.a;
    }
};

/// Write RGBA8 scanlines with filter 0 and a zlib stream of stored deflate blocks.
pub fn write(path: []const u8, width: u32, height: u32, pixels: []const u8) !void {
    if (width == 0 or width > 0x7fff_ffff or height == 0 or height > 0x7fff_ffff) return error.InvalidPngDimensions;
    const row_bytes = try std.math.mul(usize, width, 4);
    if (pixels.len != try std.math.mul(usize, row_bytes, height)) return error.InvalidPngData;

    const file = try File.create(path);
    defer file.close();
    try file.writeAll("\x89PNG\r\n\x1a\n");
    var ihdr: [13]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 8, 6, 0, 0, 0 };
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    try chunk(file, "IHDR", &.{&ihdr});

    const filter = [_]u8{0};
    var adler: Adler32 = .{};
    try chunk(file, "IDAT", &.{&.{ 0x78, 0x01 }});
    for (0..height) |row| {
        var rest = pixels[row * row_bytes ..][0..row_bytes];
        // Keep the filter byte at the start of the scanline, even for a split row.
        const prefix = rest[0..@min(rest.len, 65534)];
        try storedBlock(file, &adler, &filter, prefix);
        rest = rest[prefix.len..];
        while (rest.len != 0) {
            const part = rest[0..@min(rest.len, 65535)];
            try storedBlock(file, &adler, &.{}, part);
            rest = rest[part.len..];
        }
    }
    var trailer: [4]u8 = undefined;
    std.mem.writeInt(u32, &trailer, adler.final(), .big);
    try chunk(file, "IDAT", &.{ &.{ 1, 0, 0, 0xff, 0xff }, &trailer });
    try chunk(file, "IEND", &.{});
}

fn storedBlock(file: File, adler: *Adler32, prefix: []const u8, bytes: []const u8) !void {
    const len: u16 = @intCast(prefix.len + bytes.len);
    var header: [5]u8 = .{ 0, 0, 0, 0, 0 };
    std.mem.writeInt(u16, header[1..3], len, .little);
    std.mem.writeInt(u16, header[3..5], ~len, .little);
    adler.update(prefix);
    adler.update(bytes);
    try chunk(file, "IDAT", &.{ &header, prefix, bytes });
}

fn chunk(file: File, kind: *const [4]u8, parts: []const []const u8) !void {
    var len: u32 = 0;
    for (parts) |part| len += @intCast(part.len);
    var word: [4]u8 = undefined;
    std.mem.writeInt(u32, &word, len, .big);
    try file.writeAll(&word);
    try file.writeAll(kind);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    for (parts) |part| {
        try file.writeAll(part);
        crc.update(part);
    }
    std.mem.writeInt(u32, &word, crc.final(), .big);
    try file.writeAll(&word);
}
