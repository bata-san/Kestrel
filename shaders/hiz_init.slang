#include "gpu_types.slang"
#include "sky_common.slang"

[[vk::binding(1, 0)]] [[vk::image_format("r32f")]] RWTexture2D<float> hizL0Output[];
[[vk::binding(3, 0)]] Texture2D<float4> sampledImages[];
[[vk::push_constant]] ConstantBuffer<HizPush> push;

static const float hizSkyZ = 65000.0;

// Level 0: convert hardware Reversed-Z depth to positive FP32 linear view-space depth in meters (R32F).
[shader("compute")]
[numthreads(8, 8, 1)]
void hizDepthInit(uint3 id : SV_DispatchThreadID)
{
    uint2 outSize = uint2(push.output_size.width, push.output_size.height);
    if (any(id.xy >= outSize)) return;

    int2 p = int2(id.xy);
    float rawDepth = sampledImages[push.source].Load(int3(p, 0)).x;
    if (rawDepth <= 1e-6)
    {
        hizL0Output[push.destination][p] = hizSkyZ;
        return;
    }

    float2 uv = (float2(p) + 0.5) / float2(outSize);
    float3 world = unproject(push.frame, uv, rawDepth);
    float viewZ = clamp(dot(world - push.frame->eye, push.frame->view_direction), 0.01, hizSkyZ);
    hizL0Output[push.destination][p] = viewZ;
}
