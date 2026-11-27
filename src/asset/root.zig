//! Asset loading (CPU side): glTF 2.0 scenes and PNG / JPEG images.
//! Depends only on `platform` and `core`. Output is GPU-independent.

pub const gltf = @import("gltf/root.zig");
pub const image = @import("image/root.zig");

const c_alloc = @import("c_alloc.zig");

test {
    _ = c_alloc;
    _ = gltf;
    _ = image;
}
