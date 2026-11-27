#include "gpu_types.slang"
#include "resource.slang"
#include "pbr_brdf.slang"
#include "sky_common.slang"

[[vk::push_constant]] ConstantBuffer<DfgPush> dfgPush;
[[vk::push_constant]] ConstantBuffer<TonePush> tone;

[shader("compute")]
[numthreads(8, 8, 1)]
void dfgCompute(uint3 id : SV_DispatchThreadID)
{
    // Integrate the GGX BRDF with Schlick split into its F0 and grazing terms.
    float nv = max(float(id.x) / (dfgSize - 1), 1e-4);
    float roughness = max(float(id.y) / (dfgSize - 1), 0.045);
    float a2 = roughness * roughness * roughness * roughness;
    float3 v = float3(sqrt(saturate(1 - nv * nv)), 0, nv);
    float2 sum = 0;
    const uint samples = 1024;
    for (uint i = 0; i < samples; ++i)
    {
        float u = (float(i) + 0.5) / samples;
        float phi = 2 * pi * float(reversebits(i)) * 2.3283064365386963e-10;
        float nh = sqrt((1 - u) / (1 + (a2 - 1) * u));
        float sinTheta = sqrt(saturate(1 - nh * nh));
        float3 h = float3(cos(phi) * sinTheta, sin(phi) * sinTheta, nh);
        float vh = saturate(dot(v, h));
        float nl = 2 * vh * nh - nv;
        if (nl > 0)
        {
            float weight = 4 * nl * smithVisibility(nv, nl, a2) * vh / max(nh, 1e-6);
            float f = fresnelWeight(vh);
            sum += weight * float2(1 - f, f);
        }
    }
    dfgPush.destination[id.y * dfgSize + id.x] = saturate(sum / samples);
}

[shader("vertex")]
float4 fullscreenVertex(uint vertex : SV_VertexID) : SV_Position
{
    return float4(vertex == 1 ? 3 : -1, vertex == 2 ? 3 : -1, 0, 1);
}

// The minimal AgX transform is adapted from Benjamin Wrensch's implementation.
// Copyright (c) 2024 Missing Deadlines (Benjamin Wrensch)
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in
// all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
// THE SOFTWARE.
float3 agx(float3 color)
{
    // Neutral AgX display transform, with the sigmoid fit by Benjamin Wrensch.
    // https://iolite-engine.com/blog_posts/minimal_agx_implementation
    const float3x3 inset = float3x3(
        0.842479, 0.0784336, 0.0792237,
        0.0423282, 0.878468, 0.0791661,
        0.0423757, 0.0784336, 0.879142);
    const float3x3 outset = float3x3(
         1.196879, -0.0980209, -0.0990297,
        -0.0528969, 1.151903, -0.0980435,
        -0.0529716, -0.0980435, 1.151074);
    float3 x = saturate((log2(max(mul(inset, color), 1e-8)) + 12.47393) / 16.5);
    float3 curve = (((((15.5 * x - 40.14) * x + 31.96) * x - 6.868) * x + 0.4298) * x + 0.1191) * x - 0.00232;
    return pow(saturate(mul(outset, curve)), 2.2);
}

float3 aces(float3 x)
{
    // Krzysztof Narkowicz's ACES filmic curve fit (CC0).
    return saturate((2.51 * x + 0.03) * x / ((2.43 * x + 0.59) * x + 0.14));
}

float3 encodeSrgb(float3 x)
{
    return select(x <= 0.0031308, 12.92 * x, 1.055 * pow(x, 1.0 / 2.4) - 0.055);
}

float3 decodeSrgb(float3 x)
{
    return select(x <= 0.04045, x / 12.92, pow((x + 0.055) / 1.055, 2.4));
}

[shader("fragment")]
float4 toneFragment(float4 pixel : SV_Position) : SV_Target
{
    float3 color = sampledImages[tone.image].Load(int3(int2(pixel.xy), 0)).rgb;
    float2 uv = pixel.xy / float2(tone.size.width, tone.size.height);
    if (tone.debug_view == 10)
    {
        uint2 tile = uint2(uv * 2);
        uint slot = tone.shadows[tile.y * 2 + tile.x];
        uint width, height;
        sampledImages[NonUniformResourceIndex(slot)].GetDimensions(width, height);
        float depth = sampledImages[NonUniformResourceIndex(slot)].Load(int3(int2(frac(uv * 2) * float2(width, height)), 0)).x;
        color = depth.xxx;
    }
    else if (tone.debug_view == 11)
    {
        uint bin = min(uint(uv.x * 256), 255u);
        float peak = max(1, (*tone.adapted).y);
        float height = sqrt(tone.histogram[bin] / peak);
        color = 1 - uv.y < height ? float3(0.21, 0.77, 0.85) : float3(0.024);
    }
    else if (tone.debug_view == 12)
    {
        color = sampleTable(tone.sky, skySize, float2(uv.x, 1 - uv.y)).rgb;
        color = agx(color * hdrUnit * exp2(-tone.ev100 + tone.compensation) / 1.2);
    }
    else if (tone.debug_view == 0 || tone.debug_view == 7)
    {
        float3 blurred = sampledImages[tone.bloom].SampleLevel(globalSamplers[2], uv, 0).rgb;
        float ev = tone.automatic != 0 ? (*tone.adapted).x : tone.ev100;
        color = lerp(color, blurred, 0.045) * hdrUnit * exp2(-ev + tone.compensation) / 1.2;
        color = tone.aces != 0 ? aces(color) : agx(color);
    }
    // Dither in the 8-bit output domain, including on sRGB attachments.
    float noise = frac(52.9829189 * frac(dot(floor(pixel.xy), float2(0.06711056, 0.00583715))));
    color = saturate(encodeSrgb(saturate(color)) + (noise - 0.5) / 255);
    return float4(tone.srgb_attachment != 0 ? decodeSrgb(color) : color, 1);
}
