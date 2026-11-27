const std = @import("std");

pub const Vertex = extern struct { position: [4]f32, surface: [4]f32 };
pub const Instance = extern struct { center: [3]f32, image: u32 };
pub const CubePush = extern struct {
    vertices: Address(Vertex),
    instances: Address(Instance),
    mesh_indices: Address(u32),
    inverse_aspect: f32,
    sampler_index: u32,
};
pub const Mode = enum(u32) { extract, downsample, upsample, composite };
pub const Extent = extern struct { width: u32, height: u32 };
pub const PostPush = extern struct {
    source: u32,
    base: u32 = 0,
    destination: u32 = 0,
    mode: Mode = .extract,
    input_size: Extent,
    output_size: Extent,
};

pub fn Address(comptime T: type) type {
    return extern struct {
        value: u64,
        pub const pointee = T;
    };
}

pub const types = .{ Vertex, Instance, CubePush, Extent, PostPush };

pub fn name(comptime T: type) []const u8 {
    const full = @typeName(T);
    return full[(std.mem.lastIndexOfScalar(u8, full, '.') orelse unreachable) + 1 ..];
}

fn slangType(comptime T: type) []const u8 {
    return switch (T) {
        f32 => "float",
        u32, Mode => "uint",
        [3]f32 => "float3",
        [4]f32 => "float4",
        else => if (@hasDecl(T, "pointee")) slangType(T.pointee) ++ "*" else name(T),
    };
}

pub const declarations = result: {
    @setEvalBranchQuota(20_000);
    var source: []const u8 = "// Generated from Zig GPU types.\n";
    for (types) |T| {
        source = source ++ "struct " ++ name(T) ++ "\n{\n";
        for (@typeInfo(T).@"struct".fields) |field| {
            source = source ++ "    " ++ slangType(field.type) ++ " " ++ field.name ++ ";\n";
        }
        source = source ++ "};\n\n";
    }
    break :result source;
};

pub const reflection_probe = result: {
    var source: []const u8 = "#include \"gpu_types.slang\"\n";
    for (types) |T| {
        const type_name = name(T);
        source = source ++ "struct Probe" ++ type_name ++ " { uint prefix; " ++ type_name ++ " value; uint suffix; };\n" ++
            "StructuredBuffer<Probe" ++ type_name ++ "> probe" ++ type_name ++ ";\n";
    }
    break :result source ++ "[shader(\"compute\")] [numthreads(1, 1, 1)] void computeMain() {}\n";
};
