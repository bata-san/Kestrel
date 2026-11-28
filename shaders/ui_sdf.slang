#include "gpu_types.slang"
#include "resource.slang"

[[vk::push_constant]] ConstantBuffer<UiSdfPush> push;

struct UiSdfVarying
{
    float4 clip : SV_Position;
    float2 screen_pos : TEXCOORD0;
    float2 uv : TEXCOORD1;
    nointerpolation uint instance_id : TEXCOORD2;
};

static const float2 kQuadCorners[6] = {
    float2(0.0, 0.0), float2(1.0, 0.0), float2(1.0, 1.0),
    float2(0.0, 0.0), float2(1.0, 1.0), float2(0.0, 1.0),
};

// Signed distance to a rounded box with independent corner radii (TL, TR, BR, BL).
float sdRoundedBox(float2 p, float2 halfSize, float4 r)
{
    float2 rx = (p.x > 0.0) ? r.yz : r.xw;
    float rad = (p.y > 0.0) ? rx.y : rx.x;
    rad = min(rad, min(halfSize.x, halfSize.y));
    float2 q = abs(p) - halfSize + rad;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - rad;
}

[shader("vertex")]
UiSdfVarying uiSdfVertex(uint vertex_id : SV_VertexID)
{
    uint inst_id = vertex_id / 6;
    uint corner_id = vertex_id % 6;
    UiSdfInstance inst = push.instances[inst_id];

    // Expand quad bounds by shadow blur + offset so soft shadows never clip at quad edges.
    float pad = inst.shadow_blur * 2.0 + abs(inst.shadow_offset_y) + inst.border_width + 2.0;
    float2 expand_min = inst.rect_min - pad;
    float2 expand_max = inst.rect_max + pad;
    float2 corner = kQuadCorners[corner_id];
    float2 pos = lerp(expand_min, expand_max, corner);

    float2 ndc = (pos / max(push.viewport, float2(1.0, 1.0))) * 2.0 - 1.0;

    UiSdfVarying o;
    o.clip = float4(ndc.x, ndc.y, 0.0, 1.0);
    o.screen_pos = pos;
    o.uv = (pos - inst.rect_min) / max(inst.rect_max - inst.rect_min, float2(1e-4, 1e-4));
    o.instance_id = inst_id;
    return o;
}

[shader("fragment")]
float4 uiSdfFragment(UiSdfVarying input) : SV_Target
{
    UiSdfInstance inst = push.instances[input.instance_id];

    // Hierarchical scissor clipping
    if (any(input.screen_pos < inst.clip_min) || any(input.screen_pos > inst.clip_max))
        discard;

    float2 center = 0.5 * (inst.rect_min + inst.rect_max);
    float2 half_size = max(0.5 * (inst.rect_max - inst.rect_min), float2(0.5, 0.5));
    float2 local = input.screen_pos - center;

    float d = sdRoundedBox(local, half_size, inst.radius);
    float aa = max(fwidth(d), 0.75);

    // Soft elevation shadow (Apple HIG / shadcn card lift)
    float4 out_col = float4(0.0, 0.0, 0.0, 0.0);
    if (inst.shadow_rgba.a > 1e-4 && inst.shadow_blur > 0.25)
    {
        float sd_shadow = sdRoundedBox(local - float2(0.0, inst.shadow_offset_y), half_size, inst.radius);
        float shadow_cov = 1.0 - smoothstep(-inst.shadow_blur * 0.25, inst.shadow_blur, sd_shadow);
        float sa = inst.shadow_rgba.a * shadow_cov;
        out_col = float4(inst.shadow_rgba.rgb * sa, sa);
    }

    // Surface fill (solid, Apple vibrancy backdrop, bindless image, or MSDF text)
    float fill_cov = 1.0 - smoothstep(-aa, aa, d);
    if (fill_cov > 1e-4)
    {
        float4 surface = inst.fill_rgba;
        if (inst.kind == 1 && inst.texture_slot != 0xffffffff)
        {
            float4 tex = sampledImages[NonUniformResourceIndex(inst.texture_slot)].Sample(
                globalSamplers[NonUniformResourceIndex(push.sampler_index)],
                saturate(input.uv)
            );
            surface *= tex;
        }
        else if (inst.kind == 2 && inst.texture_slot != 0xffffffff)
        {
            // Multi-channel SDF (MSDF) glyph rendering for crisp text at any infinite-canvas zoom
            float3 msdf = sampledImages[NonUniformResourceIndex(inst.texture_slot)].Sample(
                globalSamplers[NonUniformResourceIndex(push.sampler_index)],
                saturate(input.uv)
            ).rgb;
            float sig_dist = max(min(msdf.r, msdf.g), min(max(msdf.r, msdf.g), msdf.b)) - 0.5;
            float glyph_cov = saturate(sig_dist / max(fwidth(sig_dist), 1e-4) + 0.5);
            surface.a *= glyph_cov;
        }
        else if (inst.vibrancy_amount > 1e-4 && push.backdrop_image != 0xffffffff)
        {
            float2 screen_uv = input.screen_pos / max(push.viewport, float2(1.0, 1.0));
            float3 backdrop = sampledImages[NonUniformResourceIndex(push.backdrop_image)].Sample(
                globalSamplers[NonUniformResourceIndex(push.sampler_index)],
                saturate(screen_uv)
            ).rgb;
            // Subtle vibrancy tint blend: frosted glass lifts dark zinc surfaces cleanly
            surface.rgb = lerp(surface.rgb, lerp(backdrop, surface.rgb, surface.a), inst.vibrancy_amount);
            surface.a = max(surface.a, inst.vibrancy_amount * 0.92);
        }

        // Crisp 1px shadcn hairline inner border
        if (inst.border_width > 0.01 && inst.border_rgba.a > 1e-4)
        {
            float border_mask = smoothstep(-inst.border_width - aa, -inst.border_width + aa, d);
            surface.rgb = lerp(surface.rgb, inst.border_rgba.rgb, border_mask * inst.border_rgba.a);
            surface.a = max(surface.a, border_mask * inst.border_rgba.a);
        }

        float fa = surface.a * fill_cov;
        float3 premul = surface.rgb * fa;
        out_col = float4(premul + out_col.rgb * (1.0 - fa), fa + out_col.a * (1.0 - fa));
    }

    if (out_col.a <= 1e-4) discard;
    return float4(out_col.rgb / max(out_col.a, 1e-4), out_col.a);
}
