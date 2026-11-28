#include "gpu_types.slang"

[[vk::binding(1, 0)]] [[vk::image_format("rgba32f")]] RWTexture2D<float4> hizMipOutput[];
[[vk::binding(3, 0)]] Texture2D<float4> sampledImages[];
[[vk::push_constant]] ConstantBuffer<HizPush> push;

static const float hizSkyZ = 65000.0;

float4 unpackHizSample(float4 s)
{
    // L0 is R32F (g == 0); L1..L3 are RGBA32F (g >= 0.01).
    if (s.g <= 0.0)
        return float4(s.r, s.r, s.r, s.r < 64000.0 ? 1.0 : 0.0);
    return s;
}

// Levels 1..4: conservative 2x2 FP32 Hi-Z reduction (handles odd dimensions cleanly).
// r = min(viewZ) closest occluder for conservative Hi-Z SSR skipping,
// g = max(viewZ) farthest occluder for thin-surface thickness detection,
// b = average valid viewZ for cache-coherent GTAO sampling,
// a = fraction of valid non-sky texels.
[shader("compute")]
[numthreads(8, 8, 1)]
void hizDepthDownsample(uint3 id : SV_DispatchThreadID)
{
    uint2 outSize = uint2(push.output_size.width, push.output_size.height);
    if (any(id.xy >= outSize)) return;

    int2 maxIn = int2(int(push.input_size.width) - 1, int(push.input_size.height) - 1);
    int2 base = int2(id.xy) * 2;

    float4 s00 = unpackHizSample(sampledImages[push.source].Load(int3(clamp(base + int2(0, 0), int2(0, 0), maxIn), 0)));
    float4 s10 = unpackHizSample(sampledImages[push.source].Load(int3(clamp(base + int2(1, 0), int2(0, 0), maxIn), 0)));
    float4 s01 = unpackHizSample(sampledImages[push.source].Load(int3(clamp(base + int2(0, 1), int2(0, 0), maxIn), 0)));
    float4 s11 = unpackHizSample(sampledImages[push.source].Load(int3(clamp(base + int2(1, 1), int2(0, 0), maxIn), 0)));

    float minZ = min(min(s00.r, s10.r), min(s01.r, s11.r));
    float maxZ = max(max(s00.g, s10.g), max(s01.g, s11.g));
    float wSum = s00.a + s10.a + s01.a + s11.a;
    float avgZ = wSum > 1e-4
        ? (s00.b * s00.a + s10.b * s10.a + s01.b * s01.a + s11.b * s11.a) / wSum
        : hizSkyZ;
    hizMipOutput[push.destination][int2(id.xy)] = float4(minZ, maxZ, avgZ, wSum * 0.25);
}
