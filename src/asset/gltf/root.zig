//! glTF 2.0 loading. See `loader.zig` for the entry points and `types.zig`
//! for the output format.

const loader = @import("loader.zig");
const types_ = @import("types.zig");

pub const types = types_;
pub const Options = loader.Options;
pub const loadFile = loader.loadFile;
pub const loadMemory = loader.loadMemory;
pub const supported_extensions = loader.supported_extensions;

pub const none = types_.none;
pub const Scene = types_.Scene;
pub const Mesh = types_.Mesh;
pub const Primitive = types_.Primitive;
pub const Attribute = types_.Attribute;
pub const Material = types_.Material;
pub const TextureRef = types_.TextureRef;
pub const AlphaMode = types_.AlphaMode;
pub const Texture = types_.Texture;
pub const Sampler = types_.Sampler;
pub const Image = types_.Image;
pub const MipLevel = types_.MipLevel;
pub const ColorSpace = types_.ColorSpace;
pub const ImageFormat = types_.ImageFormat;
pub const Instance = types_.Instance;
pub const InstanceFlags = types_.InstanceFlags;
pub const Camera = types_.Camera;
pub const Light = types_.Light;
pub const LoadStats = types_.LoadStats;
pub const LoadTimings = types_.LoadTimings;

test {
    _ = loader;
    _ = @import("accessor.zig");
    _ = @import("geometry.zig");
    _ = @import("tests.zig");
}
