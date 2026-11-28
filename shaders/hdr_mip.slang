#include "gpu_types.slang"

[[vk::binding(1, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> hdrMipOutput[];
[[vk::binding(2, 0)]] SamplerState globalSamplers[];
[[vk::binding(3, 0)]] Texture2D<float4> sampledImages[];
[[vk::push_constant]] ConstantBuffer<HizPush> push;

// Lightweight energy-preserving 2x2 HDR color mip downsample for SSR Contact Hardening.
// Uses Karis luminance weighting so specular highlights do not explode into boxy blobs at coarser mips.
float karisW(float3 c)
{
    float l = max(dot(c, float3(0.2126, 0.7152, 0.0722)), 0.0);
    return rcp(1.0 + l);
}

[shader("compute")]
[numthreads(8, 8, 1)]
void hdrMipDownsample(uint3 id : SV_DispatchThreadID)
{
    uint2 outSize = uint2(push.output_size.width, push.output_size.height);
    if (any(id.xy >= outSize)) return;
    if (push.input_size.width == push.output_size.width && push.input_size.height == push.output_size.height)
    {
        hdrMipOutput[push.destination][id.xy] = sampledImages[push.source].Load(int3(id.xy, 0));
        return;
    }

    float2 invIn = 1.0 / float2(push.input_size.width, push.input_size.height);
    float2 uv = (float2(id.xy) + 0.5) / float2(outSize);
    float2 off = invIn * 0.5;

    float3 c0 = max(sampledImages[push.source].SampleLevel(globalSamplers[2], uv + float2(-off.x, -off.y), 0).rgb, 0.0);
    float3 c1 = max(sampledImages[push.source].SampleLevel(globalSamplers[2], uv + float2( off.x, -off.y), 0).rgb, 0.0);
    float3 c2 = max(sampledImages[push.source].SampleLevel(globalSamplers[2], uv + float2(-off.x,  off.y), 0).rgb, 0.0);
    float3 c3 = max(sampledImages[push.source].SampleLevel(globalSamplers[2], uv + float2( off.x,  off.y), 0).rgb, 0.0);

    float w0 = karisW(c0);
    float w1 = karisW(c1);
    float w2 = karisW(c2);
    float w3 = karisW(c3);
    float3 avg = (c0 * w0 + c1 * w1 + c2 * w2 + c3 * w3) / max(w0 + w1 + w2 + w3, 1e-4);
    hdrMipOutput[push.destination][int2(id.xy)] = float4(min(avg, 65504.0), 1.0);
}
