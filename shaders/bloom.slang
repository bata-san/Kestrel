#include "gpu_types.slang"
[[vk::binding(2, 0)]] SamplerState globalSamplers[];
[[vk::binding(3, 0)]] Texture2D<float4> sampledImages[];

[[vk::binding(1, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> bloomOutput[];
[[vk::push_constant]] ConstantBuffer<PostPush> bloom;

float3 tap(float2 uv, float2 offset)
{
    float2 size = float2(bloom.input_size.width, bloom.input_size.height);
    return sampledImages[bloom.source].SampleLevel(globalSamplers[2], uv + offset / size, 0).rgb;
}

[shader("compute")]
[numthreads(8, 8, 1)]
void bloomCompute(uint3 id : SV_DispatchThreadID)
{
    uint2 size = uint2(bloom.output_size.width, bloom.output_size.height);
    if (any(id.xy >= size)) return;
    float2 uv = (id.xy + 0.5) / size;
    float3 filtered;
    if (bloom.mode == 1)
    {
        // Thirteen taps with unit DC gain, including partially covered edges.
        filtered = tap(uv, 0) * 0.125;
        filtered += (tap(uv, float2(-2, 0)) + tap(uv, float2(2, 0)) +
            tap(uv, float2(0, -2)) + tap(uv, float2(0, 2))) * 0.0625;
        filtered += (tap(uv, float2(-2, -2)) + tap(uv, float2(2, -2)) +
            tap(uv, float2(-2, 2)) + tap(uv, float2(2, 2))) * 0.03125;
        filtered += (tap(uv, float2(-1, -1)) + tap(uv, float2(1, -1)) +
            tap(uv, float2(-1, 1)) + tap(uv, float2(1, 1))) * 0.125;
    }
    else
    {
        filtered = 0;
        [unroll] for (int y = -1; y <= 1; ++y)
            [unroll] for (int x = -1; x <= 1; ++x)
                filtered += tap(uv, float2(x, y)) * ((2 - abs(x)) * (2 - abs(y)) / 16.0);
        float3 base = sampledImages[bloom.base].Load(int3(id.xy, 0)).rgb;
        filtered = lerp(base, filtered, 0.5);
    }
    bloomOutput[bloom.destination][id.xy] = float4(filtered, 1);
}
