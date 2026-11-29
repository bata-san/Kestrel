const std = @import("std");
const rhi = @import("rhi");
const rg = @import("rendergraph");
const gpu = @import("renderer").gpu_types;

pub const UploadBindings = struct {
    instances: rg.Ref(.transfer_dst),
};

pub const UploadWithVectorsBindings = struct {
    instances: rg.Ref(.transfer_dst),
    vector_vertices: rg.Ref(.transfer_dst),
    vector_indices: rg.Ref(.transfer_dst),
};

pub const UploadArgs = struct {
    bytes_ptr: [*]const u8,
    bytes_len: usize,
    vector_verts_ptr: [*]const u8 = undefined,
    vector_verts_len: usize = 0,
    vector_idx_ptr: [*]const u8 = undefined,
    vector_idx_len: usize = 0,
};

pub const BlurBindings = struct {
    source: rg.Ref(.compute_sampled),
    destination: rg.Ref(.compute_storage_write),
};

pub const BlurArgs = struct {
    pipeline: rhi.Pipeline,
    dst_size: rhi.Extent2D,
    sampler_index: u32,
};

pub const UiOpaqueBindings = struct {
    instances: rg.Ref(.graphics_storage_read),
    color: rg.Ref(.color_load),
};

pub const UiOpaqueBindingsWithVectors = struct {
    instances: rg.Ref(.graphics_storage_read),
    vector_vertices: rg.Ref(.graphics_storage_read),
    vector_indices: rg.Ref(.vertex_index_storage_read),
    color: rg.Ref(.color_load),
};

pub const UiBindings = struct {
    instances: rg.Ref(.graphics_storage_read),
    backdrop: rg.Ref(.fragment_sampled),
    color: rg.Ref(.color_load),
};

pub const UiBindingsWithVectors = struct {
    instances: rg.Ref(.graphics_storage_read),
    vector_vertices: rg.Ref(.graphics_storage_read),
    vector_indices: rg.Ref(.vertex_index_storage_read),
    backdrop: rg.Ref(.fragment_sampled),
    color: rg.Ref(.color_load),
};

pub const UiPassArgs = struct {
    blur_pipeline: rhi.Pipeline = .none,
    sdf_pipeline: rhi.Pipeline,
    vector_pipeline: rhi.Pipeline = .none,
    viewport: rhi.Extent2D,
    instance_bytes: []const u8 = &.{},
    instance_count: u32,
    sampler_index: u32,
    vector_vertex_bytes: []const u8 = &.{},
    vector_index_bytes: []const u8 = &.{},
    vector_index_count: u32 = 0,
};

/// 3-pass zero-allocation live Studio UI RenderGraph pipeline:
///   1) `UI upload`: streams live per-frame SDF/glyph instances + dynamic SVG vector meshes
///      via `rhi.updateBuffer` (64 KB chunks)
///   2) `UI backdrop blur`: downsamples & blurs tone-mapped scene into half-res frosted backdrop
///   3) `UI composite`: renders Studio chrome + TrueType text + NanoSVG/earcut vectors over `output`
pub fn addUiPassWithBlur(
    builder: *rg.Builder,
    output: rg.Resource,
    instance_buffer: rg.Resource,
    vector_vertices: ?rg.Resource,
    vector_indices: ?rg.Resource,
    args: UiPassArgs,
) !void {
    if (args.instance_count == 0 and args.vector_index_count == 0) return;

    const upload_vectors = args.vector_vertex_bytes.len > 0 and args.vector_index_bytes.len > 0 and vector_vertices != null and vector_indices != null;
    if (args.instance_bytes.len > 0 or upload_vectors) {
        if (upload_vectors) {
            try builder.addPass("UI upload", UploadWithVectorsBindings{
                .instances = instance_buffer.bind(.transfer_dst),
                .vector_vertices = vector_vertices.?.bind(.transfer_dst),
                .vector_indices = vector_indices.?.bind(.transfer_dst),
            }, UploadArgs{
                .bytes_ptr = args.instance_bytes.ptr,
                .bytes_len = args.instance_bytes.len,
                .vector_verts_ptr = args.vector_vertex_bytes.ptr,
                .vector_verts_len = args.vector_vertex_bytes.len,
                .vector_idx_ptr = args.vector_index_bytes.ptr,
                .vector_idx_len = args.vector_index_bytes.len,
            }, recordUploadWithVectors);
        } else if (args.instance_bytes.len > 0) {
            try builder.addPass("UI upload", UploadBindings{
                .instances = instance_buffer.bind(.transfer_dst),
            }, UploadArgs{
                .bytes_ptr = args.instance_bytes.ptr,
                .bytes_len = args.instance_bytes.len,
            }, recordUpload);
        }
    }

    const half_w = @max(args.viewport.width / 2, 1);
    const half_h = @max(args.viewport.height / 2, 1);
    const backdrop = try builder.create(.{ .image = .{
        .width = half_w,
        .height = half_h,
        .format = .rgba8_unorm,
        .usage = .{ .storage = true, .sampled = true },
        .name = "UI vibrancy backdrop",
    } });

    try builder.addPass("UI backdrop blur", BlurBindings{
        .source = output.bind(.compute_sampled),
        .destination = backdrop.bind(.compute_storage_write),
    }, BlurArgs{
        .pipeline = args.blur_pipeline,
        .dst_size = .{ .width = half_w, .height = half_h },
        .sampler_index = args.sampler_index,
    }, recordBlur);

    if (args.vector_index_count > 0 and vector_vertices != null and vector_indices != null) {
        try builder.addPass("UI composite", UiBindingsWithVectors{
            .instances = instance_buffer.bind(.graphics_storage_read),
            .vector_vertices = vector_vertices.?.bind(.graphics_storage_read),
            .vector_indices = vector_indices.?.bind(.vertex_index_storage_read),
            .backdrop = backdrop.bind(.fragment_sampled),
            .color = output.bind(.color_load),
        }, args, recordUiWithVectors);
    } else {
        try builder.addPass("UI composite", UiBindings{
            .instances = instance_buffer.bind(.graphics_storage_read),
            .backdrop = backdrop.bind(.fragment_sampled),
            .color = output.bind(.color_load),
        }, args, recordUi);
    }
}

/// 2-pass opaque UI RenderGraph pipeline (no backdrop blur; works directly on swapchain & non-sampled targets).
pub fn addUiPassOpaque(
    builder: *rg.Builder,
    output: rg.Resource,
    instance_buffer: rg.Resource,
    vector_vertices: ?rg.Resource,
    vector_indices: ?rg.Resource,
    args: UiPassArgs,
) !void {
    if (args.instance_count == 0 and args.vector_index_count == 0) return;

    const upload_vectors = args.vector_vertex_bytes.len > 0 and args.vector_index_bytes.len > 0 and vector_vertices != null and vector_indices != null;
    if (args.instance_bytes.len > 0 or upload_vectors) {
        if (upload_vectors) {
            try builder.addPass("UI upload", UploadWithVectorsBindings{
                .instances = instance_buffer.bind(.transfer_dst),
                .vector_vertices = vector_vertices.?.bind(.transfer_dst),
                .vector_indices = vector_indices.?.bind(.transfer_dst),
            }, UploadArgs{
                .bytes_ptr = args.instance_bytes.ptr,
                .bytes_len = args.instance_bytes.len,
                .vector_verts_ptr = args.vector_vertex_bytes.ptr,
                .vector_verts_len = args.vector_vertex_bytes.len,
                .vector_idx_ptr = args.vector_index_bytes.ptr,
                .vector_idx_len = args.vector_index_bytes.len,
            }, recordUploadWithVectors);
        } else if (args.instance_bytes.len > 0) {
            try builder.addPass("UI upload", UploadBindings{
                .instances = instance_buffer.bind(.transfer_dst),
            }, UploadArgs{
                .bytes_ptr = args.instance_bytes.ptr,
                .bytes_len = args.instance_bytes.len,
            }, recordUpload);
        }
    }

    if (args.vector_index_count > 0 and vector_vertices != null and vector_indices != null) {
        try builder.addPass("UI composite", UiOpaqueBindingsWithVectors{
            .instances = instance_buffer.bind(.graphics_storage_read),
            .vector_vertices = vector_vertices.?.bind(.graphics_storage_read),
            .vector_indices = vector_indices.?.bind(.vertex_index_storage_read),
            .color = output.bind(.color_load),
        }, args, recordUiOpaqueWithVectors);
    } else {
        try builder.addPass("UI composite", UiOpaqueBindings{
            .instances = instance_buffer.bind(.graphics_storage_read),
            .color = output.bind(.color_load),
        }, args, recordUiOpaque);
    }
}

fn uploadChunks(cmd: rhi.CommandBuffer, dst: rhi.Buffer, bytes: []const u8) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const chunk = @min(bytes.len - off, 65536);
        try rhi.updateBuffer(cmd, dst, @intCast(off), bytes[off .. off + chunk]);
        off += chunk;
    }
}

fn recordUpload(ctx: rg.Context(UploadBindings), args: UploadArgs) anyerror!void {
    if (args.bytes_len > 0) {
        try uploadChunks(ctx.cmd, ctx.buffer(.instances, 0), args.bytes_ptr[0..args.bytes_len]);
    }
}

fn recordUploadWithVectors(ctx: rg.Context(UploadWithVectorsBindings), args: UploadArgs) anyerror!void {
    if (args.bytes_len > 0) {
        try uploadChunks(ctx.cmd, ctx.buffer(.instances, 0), args.bytes_ptr[0..args.bytes_len]);
    }
    if (args.vector_verts_len > 0) {
        try uploadChunks(ctx.cmd, ctx.buffer(.vector_vertices, 0), args.vector_verts_ptr[0..args.vector_verts_len]);
    }
    if (args.vector_idx_len > 0) {
        try uploadChunks(ctx.cmd, ctx.buffer(.vector_indices, 0), args.vector_idx_ptr[0..args.vector_idx_len]);
    }
}

fn recordBlur(ctx: rg.Context(BlurBindings), args: BlurArgs) anyerror!void {
    const push: gpu.UiBlurPush = .{
        .source_image = ctx.image(.source, 0).sampled.?,
        .destination_image = ctx.image(.destination, 0).storage.?,
        .sampler_index = args.sampler_index,
        .pad = 0,
        .dst_size = .{ .width = args.dst_size.width, .height = args.dst_size.height },
    };
    try rhi.bindComputePipeline(ctx.cmd, args.pipeline);
    try rhi.pushConstants(ctx.cmd, args.pipeline, std.mem.asBytes(&push));
    try rhi.dispatch(ctx.cmd, (args.dst_size.width + 7) / 8, (args.dst_size.height + 7) / 8, 1);
}

fn recordUi(ctx: rg.Context(UiBindings), args: UiPassArgs) anyerror!void {
    try recordUiCommon(
        ctx.cmd,
        ctx.buffer(.instances, 0),
        .none,
        .none,
        ctx.image(.color, 0).view,
        ctx.image(.backdrop, 0).sampled.?,
        args,
    );
}

fn recordUiWithVectors(ctx: rg.Context(UiBindingsWithVectors), args: UiPassArgs) anyerror!void {
    try recordUiCommon(
        ctx.cmd,
        ctx.buffer(.instances, 0),
        ctx.buffer(.vector_vertices, 0),
        ctx.buffer(.vector_indices, 0),
        ctx.image(.color, 0).view,
        ctx.image(.backdrop, 0).sampled.?,
        args,
    );
}

fn recordUiOpaque(ctx: rg.Context(UiOpaqueBindings), args: UiPassArgs) anyerror!void {
    try recordUiCommon(
        ctx.cmd,
        ctx.buffer(.instances, 0),
        .none,
        .none,
        ctx.image(.color, 0).view,
        0xffff_ffff,
        args,
    );
}

fn recordUiOpaqueWithVectors(ctx: rg.Context(UiOpaqueBindingsWithVectors), args: UiPassArgs) anyerror!void {
    try recordUiCommon(
        ctx.cmd,
        ctx.buffer(.instances, 0),
        ctx.buffer(.vector_vertices, 0),
        ctx.buffer(.vector_indices, 0),
        ctx.image(.color, 0).view,
        0xffff_ffff,
        args,
    );
}

fn recordUiCommon(
    cmd: rhi.CommandBuffer,
    inst_buf: rhi.Buffer,
    vector_vb: rhi.Buffer,
    vector_ib: rhi.Buffer,
    color_view: rhi.TextureView,
    backdrop_slot: u32,
    args: UiPassArgs,
) anyerror!void {
    const vp = [2]f32{
        @floatFromInt(args.viewport.width),
        @floatFromInt(args.viewport.height),
    };

    try rhi.beginRendering(cmd, args.viewport, .{
        .view = color_view,
        .layout = .color_attachment,
        .load = true,
    });
    defer rhi.endRendering(cmd) catch {};

    try rhi.setViewportAndScissor(cmd, args.viewport);

    if (args.instance_count > 0) {
        const push: gpu.UiSdfPush = .{
            .instances = .{ .value = try rhi.bufferDeviceAddress(inst_buf) },
            .viewport = vp,
            .backdrop_image = backdrop_slot,
            .sampler_index = args.sampler_index,
        };
        try rhi.bindGraphicsPipeline(cmd, args.sdf_pipeline);
        try rhi.pushConstants(cmd, args.sdf_pipeline, std.mem.asBytes(&push));
        try rhi.draw(cmd, 6 * args.instance_count);
    }

    if (args.vector_index_count > 0 and args.vector_pipeline.bits != 0 and vector_vb.bits != 0 and vector_ib.bits != 0) {
        const vpush: gpu.UiVectorPush = .{
            .vertices = .{ .value = try rhi.bufferDeviceAddress(vector_vb) },
            .viewport = vp,
            .pad = .{ 0, 0 },
        };
        try rhi.bindGraphicsPipeline(cmd, args.vector_pipeline);
        try rhi.pushConstants(ctx_cmd_fix: {
            break :ctx_cmd_fix cmd;
        }, args.vector_pipeline, std.mem.asBytes(&vpush));
        try rhi.bindIndices32(cmd, vector_ib);
        try rhi.drawIndexedRange(cmd, 0, args.vector_index_count, 0);
    }
}
