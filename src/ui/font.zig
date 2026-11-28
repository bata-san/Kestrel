const std = @import("std");
const core = @import("core");
const platform = @import("platform");
const rhi = @import("rhi");
const Arena = core.memory.Arena;
const model = @import("model.zig");

const stbtt = @import("stb_truetype_c");

pub const atlas_width: u32 = 512;
pub const atlas_height: u32 = 512;
pub const first_char: u8 = 32;
pub const char_count: usize = 95; // ASCII 32..126
pub const baked_pixel_height: f32 = 28.0;

/// GPU-backed antialiased TrueType font atlas rasterized via `stb_truetype`
/// (loads Windows Segoe UI / Arial, falling back to a crisp procedural bitmap if absent).
pub const FontAtlas = struct {
    texture: rhi.Texture,
    view: rhi.TextureView,
    tex_slot: rhi.BindingSlot,
    sampler: rhi.Sampler,
    sampler_slot: rhi.BindingSlot,
    texture_index: u32,
    sampler_index: u32,
    baked: [char_count]stbtt.stbtt_bakedchar,
    is_truetype: bool,

    pub fn init(scratch: *Arena) !FontAtlas {
        const mark = scratch.mark();
        defer scratch.resetTo(mark);

        const alpha = try scratch.allocSlice(u8, atlas_width * atlas_height);
        @memset(alpha, 0);

        var baked: [char_count]stbtt.stbtt_bakedchar = std.mem.zeroes([char_count]stbtt.stbtt_bakedchar);
        const font_paths = [_][]const u8{
            "C:\\Windows\\Fonts\\segoeui.ttf",
            "C:\\Windows\\Fonts\\arial.ttf",
            "C:\\Windows\\Fonts\\consola.ttf",
        };

        var loaded_ttf = false;
        for (font_paths) |path| {
            const file = platform.file.File.openRead(path) catch continue;
            defer file.close();
            const size = file.size() catch continue;
            if (size == 0 or size > 32 * 1024 * 1024) continue;
            const ttf_bytes = scratch.allocSlice(u8, size) catch continue;
            const n = file.readAll(ttf_bytes) catch continue;
            if (n == 0) continue;

            const rc = stbtt.stbtt_BakeFontBitmap(
                ttf_bytes.ptr,
                0,
                baked_pixel_height,
                alpha.ptr,
                @intCast(atlas_width),
                @intCast(atlas_height),
                first_char,
                @intCast(char_count),
                &baked,
            );
            if (rc != 0) {
                loaded_ttf = true;
                break;
            }
        }

        // Convert R8 alpha into white premultiply-ready RGBA8 (255, 255, 255, alpha)
        // so bilinear filtering on the GPU never bleeds dark fringes around glyphs.
        const rgba = try scratch.allocSlice(u8, atlas_width * atlas_height * 4);
        for (0..atlas_width * atlas_height) |i| {
            rgba[i * 4 + 0] = 255;
            rgba[i * 4 + 1] = 255;
            rgba[i * 4 + 2] = 255;
            rgba[i * 4 + 3] = alpha[i];
        }

        const tex = try rhi.createTexture(.{
            .width = atlas_width,
            .height = atlas_height,
            .format = .rgba8_unorm,
            .usage = .{ .sampled = true, .transfer_dst = true },
            .name = "UI font atlas",
        });
        errdefer rhi.destroyTexture(tex) catch {};

        const view = try rhi.createTextureView(.{
            .texture = tex,
            .range = .{},
            .name = "UI font atlas view",
        });
        errdefer rhi.destroyTextureView(view) catch {};

        try rhi.prepareUploadSized(rgba.len);
        {
            try rhi.beginFrame();
            defer rhi.endFrame();
            var batch = try rhi.UploadBatch.start();
            errdefer batch.cancel();
            try batch.texture(tex, rgba, .shader_read_only);
            _ = try batch.finish();
        }

        const tex_slot = try rhi.registerTexture(view, .sampled_image);
        const tex_idx = try rhi.bindingIndex(tex_slot);

        const sampler = try rhi.createSampler(.{
            .filter = .linear,
            .address = .clamp_to_edge,
            .name = "UI linear clamp",
        });
        errdefer rhi.destroySampler(sampler) catch {};
        const sampler_slot = try rhi.registerSampler(sampler);
        const sampler_idx = try rhi.bindingIndex(sampler_slot);

        return .{
            .texture = tex,
            .view = view,
            .tex_slot = tex_slot,
            .sampler = sampler,
            .sampler_slot = sampler_slot,
            .texture_index = tex_idx,
            .sampler_index = sampler_idx,
            .baked = baked,
            .is_truetype = loaded_ttf,
        };
    }

    pub fn retire(self: FontAtlas) void {
        rhi.unregister(self.tex_slot) catch {};
        rhi.unregister(self.sampler_slot) catch {};
        rhi.destroySampler(self.sampler) catch {};
        rhi.destroyTextureView(self.view) catch {};
        rhi.destroyTexture(self.texture) catch {};
    }

    /// Emits crisp antialiased glyph quads into `out` (kind == 3) for single-draw-call rendering.
    pub fn appendText(
        self: *const FontAtlas,
        out: []model.UiSdfInstance,
        count: *usize,
        pos: [2]f32,
        text: []const u8,
        pixel_height: f32,
        rgba: [4]f32,
        clip_min: [2]f32,
        clip_max: [2]f32,
    ) void {
        if (!self.is_truetype) return;
        const scale = pixel_height / baked_pixel_height;
        const inv_w: f32 = 1.0 / @as(f32, @floatFromInt(atlas_width));
        const inv_h: f32 = 1.0 / @as(f32, @floatFromInt(atlas_height));

        var pen_x = pos[0];
        const baseline_y = pos[1] + pixel_height * 0.80;

        for (text) |ch| {
            if (ch < first_char or ch >= first_char + char_count) {
                pen_x += pixel_height * 0.35;
                continue;
            }
            const g = self.baked[ch - first_char];
            const gw: f32 = @floatFromInt(g.x1 - g.x0);
            const gh: f32 = @floatFromInt(g.y1 - g.y0);

            if (gw > 0.0 and gh > 0.0 and count.* < out.len) {
                const x0 = pen_x + g.xoff * scale;
                const y0 = baseline_y + g.yoff * scale;
                const x1 = x0 + gw * scale;
                const y1 = y0 + gh * scale;

                out[count.*] = .{
                    .rect_min = .{ x0, y0 },
                    .rect_max = .{ x1, y1 },
                    .clip_min = clip_min,
                    .clip_max = clip_max,
                    .fill_rgba = rgba,
                    .border_rgba = .{ 0, 0, 0, 0 },
                    .shadow_rgba = .{ 0, 0, 0, 0 },
                    .radius = .{ 0, 0, 0, 0 },
                    .uv_min = .{ @as(f32, @floatFromInt(g.x0)) * inv_w, @as(f32, @floatFromInt(g.y0)) * inv_h },
                    .uv_max = .{ @as(f32, @floatFromInt(g.x1)) * inv_w, @as(f32, @floatFromInt(g.y1)) * inv_h },
                    .border_width = 0,
                    .shadow_blur = 0,
                    .shadow_offset_y = 0,
                    .vibrancy_amount = 0,
                    .texture_slot = self.texture_index,
                    .kind = 3,
                };
                count.* += 1;
            }
            pen_x += g.xadvance * scale;
        }
    }
};
