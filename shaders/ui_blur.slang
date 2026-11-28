#include "gpu_types.slang"
#include "resource.slang"

[[vk::binding(1, 0)]] [[vk::image_format("rgba8")]] RWTexture2D<float4> blurOutput[];
[[vk::push_constant]] ConstantBuffer<UiBlurPush> push;

// 13-tap wide frosted-glass blur (Apple macOS Vibrancy) from full-res tone-mapped scene into half-res backdrop.
[shader("compute")]
[numthreads(8, 8, 1)]
void uiBlurCompute(uint3 id : SV_DispatchThreadID)
{
    if (id.x >= push.dst_size.width || id.y >= push.dst_size.height) return;

    float2 invDst = 1.0 / max(float2(push.dst_size.width, push.dst_size.height), float2(1.0, 1.0));
    float2 uv = (float2(id.xy) + 0.5) * invDst;
    float2 texel = invDst * 2.25;

    SamplerState samp = globalSamplers[NonUniformResourceIndex(push.sampler_index)];
    Texture2D<float4> src = sampledImages[NonUniformResourceIndex(push.source_image)];

    float3 acc = src.SampleLevel(samp, uv, 0).rgb * 0.16;
    acc += src.SampleLevel(samp, saturate(uv + float2( texel.x,  texel.y)), 0).rgb * 0.08;
    acc += src.SampleLevel(samp, saturate(uv + float2(-texel.x,  texel.y)), 0).rgb * 0.08;
    acc += src.SampleLevel(samp, saturate(uv + float2( texel.x, -texel.y)), 0).rgb * 0.08;
    acc += src.SampleLevel(samp, saturate(uv + float2(-texel.x, -texel.y)), 0).rgb * 0.08;

    float2 wide = texel * 2.4;
    acc += src.SampleLevel(samp, saturate(uv + float2( wide.x, 0.0)), 0).rgb * 0.07;
    acc += src.SampleLevel(samp, saturate(uv + float2(-wide.x, 0.0)), 0).rgb * 0.07;
    acc += src.SampleLevel(samp, saturate(uv + float2(0.0,  wide.y)), 0).rgb * 0.07;
    acc += src.SampleLevel(samp, saturate(uv + float2(0.0, -wide.y)), 0).rgb * 0.07;

    acc += src.SampleLevel(samp, saturate(uv + float2( wide.x,  wide.y)), 0).rgb * 0.06;
    acc += src.SampleLevel(samp, saturate(uv + float2(-wide.x,  wide.y)), 0).rgb * 0.06;
    acc += src.SampleLevel(samp, saturate(uv + float2( wide.x, -wide.y)), 0).rgb * 0.06;
    acc += src.SampleLevel(samp, saturate(uv + float2(-wide.x, -wide.y)), 0).rgb * 0.06;

    blurOutput[NonUniformResourceIndex(push.destination_image)][int2(id.xy)] = float4(acc, 1.0);
}
