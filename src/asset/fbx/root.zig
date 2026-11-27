//! FBX loading through ufbx. Produces the same `asset.gltf.Scene` as the glTF loader.

pub const parse = @import("parse.zig");
pub const dump = @import("dump.zig").dump;
const loader = @import("loader.zig");

pub const Options = loader.Options;
pub const loadFile = loader.loadFile;
pub const loadMemory = loader.loadMemory;

test {
    _ = @import("libc.zig");
    _ = parse;
    _ = loader;
    _ = @import("tests.zig");
}
