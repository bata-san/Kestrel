const std = @import("std");

pub const Define = struct { name: []const u8, value: []const u8 };
pub const Shader = struct {
    name: []const u8,
    file: []const u8,
    entry: []const u8,
    stage: enum { vertex, fragment, compute },
    gpu_types: bool = false,
    textures: bool = false,
    ray_query: bool = false,
    defines: []const Define = &.{},
    // Each named variant supplies one complete combination of static constants.
    variants: []const Variant = &.{},
};

pub const Constant = extern struct { id: u32, value: u32 };
pub const Variant = struct {
    suffix: []const u8,
    defines: []const Define = &.{},
    // Values are the 32-bit bit patterns used by [[vk::constant_id]] declarations.
    constants: []const Constant = &.{},
};
pub const Pipeline = struct {
    name: []const u8,
    vertex: []const u8 = "",
    fragment: []const u8 = "",
    compute: []const u8 = "",
    bindless: bool = false,
    push: enum { none, cubes, post, scene, dfg, tone, atmosphere, exposure, hiz, gtao, gi, ssr, upscale, ui_blur, ui_sdf, ui_vector } = .none,
    format: enum { output, rgba8, hdr, none } = .output,
    depth: enum { off, write, equal, read } = .off,
    dynamic_cull: bool = false,
    alpha_blend: bool = false,
    lines: bool = false,
    requires_rt: bool = false,
};
pub const Manifest = struct { limit: usize = 256, shaders: []const Shader, pipelines: []const Pipeline = &.{} };

pub const manifest: Manifest = @import("manifest.zon");
pub const scalar_flag = "-fvk-use-scalar-layout";
pub const validator_args = [_][]const u8{ "--target-env", "vulkan1.3", "--scalar-block-layout" };

pub fn profile(shader: Shader) []const u8 {
    // Slang's texture interface requires these capabilities even for basic texture operations.
    const base = "spirv_1_5+SPV_KHR_non_semantic_info";
    const tex = base ++ "+SPV_GOOGLE_user_type+spvDerivativeControl+spvImageQuery+spvImageGatherExtended+spvSparseResidency+spvMinLod+spvFragmentFullyCoveredEXT";
    if (shader.textures and shader.ray_query) return tex ++ "+spvRayQueryKHR";
    if (shader.textures) return tex;
    if (shader.ray_query) return base ++ "+spvRayQueryKHR";
    return base;
}

pub const Permutation = struct {
    shader: Shader,
    name: []const u8,
    defines: []const Define = &.{},
    constants: []const Constant = &.{},
};

pub const permutations = result: {
    const count = permutationCount(.{ .limit = std.math.maxInt(usize), .shaders = manifest.shaders }) catch unreachable;
    var entries: [count]Permutation = undefined;
    var index: usize = 0;
    for (manifest.shaders) |shader| {
        entries[index] = .{ .shader = shader, .name = shader.name };
        index += 1;
        for (shader.variants) |variant| {
            entries[index] = .{ .shader = shader, .name = shader.name ++ "_" ++ variant.suffix, .defines = variant.defines, .constants = variant.constants };
            index += 1;
        }
    }
    break :result entries;
};

pub fn permutationCount(value: Manifest) error{PermutationLimitExceeded}!usize {
    var count: usize = 0;
    for (value.shaders) |shader| {
        const variants = 1 + shader.variants.len;
        if (variants > value.limit - count) return error.PermutationLimitExceeded;
        count += variants;
    }
    return count;
}

test "parse shader manifest and reject excess permutations" {
    try std.testing.expectEqual(@as(usize, 51), try permutationCount(manifest));
    try std.testing.expectEqualStrings("vertexMain", manifest.shaders[0].entry);
    var limited = manifest;
    limited.limit = 6;
    try std.testing.expectError(error.PermutationLimitExceeded, permutationCount(limited));
    var shader = manifest.shaders[0];
    shader.variants = &.{.{ .suffix = "alt", .constants = &.{.{ .id = 0, .value = 1 }} }};
    try std.testing.expectError(error.PermutationLimitExceeded, permutationCount(.{ .shaders = &.{shader}, .limit = 1 }));
}

pub fn checkSpirv(bytes: []const u8) !void {
    if (bytes.len < 20 or bytes.len % 4 != 0 or spirvWord(bytes, 0) != 0x07230203)
        return error.InvalidSpirv;
    if (spirvWord(bytes, 1) != 0x00010500) return error.UnexpectedSpirvVersion;
    var index: usize = 5;
    while (index < bytes.len / 4) {
        const instruction = spirvWord(bytes, index);
        const count = instruction >> 16;
        if (count == 0 or count > bytes.len / 4 - index) return error.InvalidSpirv;
        if (instruction & 0xffff == 10) { // OpExtension
            const text = bytes[(index + 1) * 4 .. (index + count) * 4];
            const end = std.mem.findScalar(u8, text, 0) orelse return error.InvalidSpirv;
            if (!std.mem.eql(u8, text[0..end], "SPV_KHR_non_semantic_info") and
                !std.mem.eql(u8, text[0..end], "SPV_KHR_physical_storage_buffer") and
                !std.mem.eql(u8, text[0..end], "SPV_KHR_ray_query"))
                return error.UnexpectedSpirvExtension;
        }
        index += count;
    }
}

fn spirvWord(bytes: []const u8, index: usize) u32 {
    return std.mem.readInt(u32, bytes[index * 4 ..][0..4], .little);
}
