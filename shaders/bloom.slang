#include "gpu_types.slang"
[[vk::binding(2, 0)]] SamplerState globalSamplers[];
[[vk::binding(3, 0)]] Texture2D<float4> sampledImages[];

[[vk::binding(1, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> bloomOutput[];
[[vk::push_constant]] ConstantBuffer<PostPush> bloom;

float3 tap(float2 uv, float2 offset)
{
    float2 size = float2(bloom.input_size.width, bloom.input_size.height);
    return max(sampledImages[bloom.source].SampleLevel(globalSamplers[2], uv + offset / size, 0).rgb, 0.0);
}

float3 prefilterBloom(float3 c, float expScale)
{
    // Exposure-normalized soft-knee highlight threshold: only true super-white highlights
    // (sun, emissives, intense specular peaks) bloom, keeping sunlit stone/floors crystal clear.
    float3 exposed = c * expScale;
    float brightness = max(exposed.r, max(exposed.g, exposed.b));
    const float threshold = 1.65;
    const float knee = 0.45;
    float soft = clamp(brightness - threshold + knee, 0.0, 2.0 * knee);
    soft = (soft * soft) / (4.0 * knee + 1e-4);
    float contrib = max(soft, brightness - threshold) / max(brightness, 1e-4);
    return c * contrib;
}

float karisWeight(float3 c)
{
    float luma = dot(c, float3(0.2126, 0.7152, 0.0722));
    return rcp(1.0 + luma);
}

// Physically-Based Dual-Filter Bloom (Jorge Jimenez, SIGGRAPH 2014):
// mode 0 = 13-tap Karis-weighted first downsample (eliminates specular firefly flickering)
// mode 1 = 13-tap energy-conserving downsample
// mode 2 = 9-tap tent-filter progressive upsample
[shader("compute")]
[numthreads(8, 8, 1)]
void bloomCompute(uint3 id : SV_DispatchThreadID)
{
    uint2 size = uint2(bloom.output_size.width, bloom.output_size.height);
    if (any(id.xy >= size)) return;
    float2 uv = (id.xy + 0.5) / size;
    float3 filtered;
    if (bloom.mode == 0)
    {
        float3 a = tap(uv, float2(-2, -2));
        float3 b = tap(uv, float2( 0, -2));
        float3 c = tap(uv, float2( 2, -2));
        float3 d = tap(uv, float2(-1, -1));
        float3 e = tap(uv, float2( 1, -1));
        float3 f = tap(uv, float2(-2,  0));
        float3 g = tap(uv, float2( 0,  0));
        float3 h = tap(uv, float2( 2,  0));
        float3 i = tap(uv, float2(-1,  1));
        float3 j = tap(uv, float2( 1,  1));
        float3 k = tap(uv, float2(-2,  2));
        float3 l = tap(uv, float2( 0,  2));
        float3 m = tap(uv, float2( 2,  2));

        float ev = bloom.automatic != 0 ? (*bloom.adapted).x : bloom.ev100;
        float expScale = hdrUnit * exp2(-ev + bloom.compensation) / 1.2;

        // 5 overlapping 4-tap boxes with partial Karis average (anti-firefly energy conservation).
        float3 g0 = prefilterBloom((d + e + i + j) * 0.25, expScale);
        float3 g1 = prefilterBloom((a + b + f + g) * 0.25, expScale);
        float3 g2 = prefilterBloom((b + c + g + h) * 0.25, expScale);
        float3 g3 = prefilterBloom((f + g + k + l) * 0.25, expScale);
        float3 g4 = prefilterBloom((g + h + l + m) * 0.25, expScale);

        float w0 = karisWeight(g0 * expScale) * 0.5;
        float w1 = karisWeight(g1 * expScale) * 0.125;
        float w2 = karisWeight(g2 * expScale) * 0.125;
        float w3 = karisWeight(g3 * expScale) * 0.125;
        float w4 = karisWeight(g4 * expScale) * 0.125;
        filtered = (g0 * w0 + g1 * w1 + g2 * w2 + g3 * w3 + g4 * w4) / max(w0 + w1 + w2 + w3 + w4, 1e-4);
    }
    else if (bloom.mode == 1)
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
    bloomOutput[bloom.destination][id.xy] = float4(min(filtered, 65504.0), 1);
}
