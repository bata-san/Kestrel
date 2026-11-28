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

float3 agxPunchy(float3 color)
{
    // Troy Sobotka's AgX Punchy look (ASC CDL power/saturation grade before display encoding).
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
    float3 val = saturate(mul(outset, curve));
    // Punchy look: power 1.35 + saturation 1.35 in log/display domain.
    float luma = dot(val, float3(0.2126, 0.7152, 0.0722));
    val = pow(max(val, 1e-6), 1.35);
    val = saturate(luma + 1.35 * (val - luma));
    return pow(val, 2.2);
}

// Tony McMapface-inspired hue-preserving PBR display transform (Tomasz Stachowiak):
// preserves exact hue across high-intensity highlights while rolling saturation smoothly to white.
float3 tonyMcMapface(float3 stimulus)
{
    float3 c = max(stimulus, 0.0);
    // Compress unbounded HDR stimulus into [0, 1) via rational Reinhard-like domain warp.
    float peak = max(c.r, max(c.g, c.b));
    if (peak <= 1e-6) return float3(0, 0, 0);

    // Hue-preserving shoulder curve (linear toe up to mid-grey, smooth shoulder to 1.0).
    const float a = 1.0;
    const float d = 0.977;
    const float midIn = 0.18;
    const float midOut = 0.267;
    float peakTone = (peak * (a * peak + midOut)) / (peak * (d * peak + 1.0) + midIn * (1.0 - midOut));
    peakTone = saturate(peakTone);

    // Scale RGB uniformly by peak ratio to preserve hue, then apply smooth highlight desaturation
    // (crosstalk-free path to white matching Tony McMapface's 3D LUT behavior).
    float3 huePreserved = c * (peakTone / peak);
    float luma = dot(huePreserved, float3(0.2126, 0.7152, 0.0722));
    float desat = saturate((peakTone - 0.62) / 0.38);
    desat = desat * desat * (3.0 - 2.0 * desat);
    return saturate(lerp(huePreserved, float3(peakTone), desat * 0.65));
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

float perceptualLuma(float3 hdr, float expScale)
{
    float3 c = max(hdr * expScale, 0.0);
    float y = dot(c, float3(0.2126, 0.7152, 0.0722));
    // Fast perceptual luma in [0, 1] matching display contrast for edge detection.
    return sqrt(y / (1.0 + y));
}

float3 tonemapHdr(float3 hdr, float3 bloom, float expScale)
{
    // Physically-based energy-conserving bloom blend (SIGGRAPH 2014).
    float3 c = lerp(hdr, bloom, 0.04) * expScale;
    switch (tone.tone_map)
    {
        case 1: return agxPunchy(c);
        case 2: return tonyMcMapface(c);
        case 3: return aces(c);
        default: return agx(c);
    }
}

float3 loadHdrClamped(int2 p, int2 maxCoord)
{
    return sampledImages[tone.image].Load(int3(clamp(p, int2(0, 0), maxCoord), 0)).rgb;
}

// Native-resolution edge-aware anti-aliasing (FXAA 3.11 style) evaluated in display space
// with zero extra render passes or VRAM.
float3 applyNativeFxaa(int2 p, int2 maxCoord, float3 centerHdr, float3 bloom, float expScale)
{
    float3 centerDisplay = tonemapHdr(centerHdr, bloom, expScale);

    float lM  = perceptualLuma(centerHdr, expScale);
    float lN  = perceptualLuma(loadHdrClamped(p + int2( 0, -1), maxCoord), expScale);
    float lS  = perceptualLuma(loadHdrClamped(p + int2( 0,  1), maxCoord), expScale);
    float lW  = perceptualLuma(loadHdrClamped(p + int2(-1,  0), maxCoord), expScale);
    float lE  = perceptualLuma(loadHdrClamped(p + int2( 1,  0), maxCoord), expScale);

    float lMin = min(lM, min(min(lN, lS), min(lW, lE)));
    float lMax = max(lM, max(max(lN, lS), max(lW, lE)));
    float lRange = lMax - lMin;
    if (lRange < max(0.0312, lMax * 0.125))
        return centerDisplay;

    float lNW = perceptualLuma(loadHdrClamped(p + int2(-1, -1), maxCoord), expScale);
    float lNE = perceptualLuma(loadHdrClamped(p + int2( 1, -1), maxCoord), expScale);
    float lSW = perceptualLuma(loadHdrClamped(p + int2(-1,  1), maxCoord), expScale);
    float lSE = perceptualLuma(loadHdrClamped(p + int2( 1,  1), maxCoord), expScale);

    float edgeH = abs((lNW + lNE) - 2.0 * lN) + 2.0 * abs((lW + lE) - 2.0 * lM) + abs((lSW + lSE) - 2.0 * lS);
    float edgeV = abs((lNW + lSW) - 2.0 * lW) + 2.0 * abs((lN + lS) - 2.0 * lM) + abs((lNE + lSE) - 2.0 * lE);
    bool isHorizontal = edgeH >= edgeV;

    float l1 = isHorizontal ? lN : lW;
    float l2 = isHorizontal ? lS : lE;
    float grad1 = abs(l1 - lM);
    float grad2 = abs(l2 - lM);
    int stepSign = grad1 >= grad2 ? -1 : 1;
    int2 perpStep = isHorizontal ? int2(0, stepSign) : int2(stepSign, 0);
    int2 edgeStep = isHorizontal ? int2(1, 0) : int2(0, 1);

    float lOpp = stepSign < 0 ? l1 : l2;
    float gradScaled = max(grad1, grad2) * 0.25;
    float lEdgeAvg = 0.5 * (lM + lOpp);

    // Search along the edge in both directions (up to 6 texels each way).
    int distN = 6;
    int distP = 6;
    float lEndN = 0.0;
    float lEndP = 0.0;
    [unroll] for (int i = 1; i <= 6; ++i)
    {
        if (distN == 6)
        {
            int2 q = p - edgeStep * i;
            float lq = 0.5 * (perceptualLuma(loadHdrClamped(q, maxCoord), expScale) +
                              perceptualLuma(loadHdrClamped(q + perpStep, maxCoord), expScale));
            if (abs(lq - lEdgeAvg) >= gradScaled) { distN = i; lEndN = lq - lEdgeAvg; }
        }
        if (distP == 6)
        {
            int2 q = p + edgeStep * i;
            float lq = 0.5 * (perceptualLuma(loadHdrClamped(q, maxCoord), expScale) +
                              perceptualLuma(loadHdrClamped(q + perpStep, maxCoord), expScale));
            if (abs(lq - lEdgeAvg) >= gradScaled) { distP = i; lEndP = lq - lEdgeAvg; }
        }
    }

    bool closerN = distN < distP;
    float lEndCloser = closerN ? lEndN : lEndP;
    bool goodSpan = (lEndCloser < 0.0) != ((lM - lEdgeAvg) < 0.0);
    float spanLen = float(distN + distP);
    float edgeBlend = goodSpan ? saturate(0.5 - float(min(distN, distP)) / max(spanLen, 1.0)) : 0.0;

    // Gentle subpixel anti-aliasing capped to preserve crisp stone & fabric detail.
    float lAvg = (2.0 * (lN + lS + lW + lE) + (lNW + lNE + lSW + lSE)) / 12.0;
    float subpix = saturate(abs(lAvg - lM) / lRange);
    float subpixBlend = smoothstep(0.0, 1.0, subpix);
    subpixBlend = subpixBlend * subpixBlend * 0.45;

    float finalBlend = max(edgeBlend, subpixBlend);
    if (finalBlend <= 1e-4)
        return centerDisplay;

    float3 neighborDisplay = tonemapHdr(loadHdrClamped(p + perpStep, maxCoord), bloom, expScale);
    return lerp(centerDisplay, neighborDisplay, finalBlend);
}

[shader("fragment")]
float4 toneFragment(float4 pixel : SV_Position) : SV_Target
{
    int2 p = int2(pixel.xy);
    int2 maxCoord = int2(int(tone.size.width) - 1, int(tone.size.height) - 1);
    float3 color = sampledImages[tone.image].Load(int3(p, 0)).rgb;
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
        color = sampleSky(tone.sky, float2(uv.x, 1 - uv.y));
        color = agx(color * hdrUnit * exp2(-tone.ev100 + tone.compensation) / 1.2);
    }
    else if (tone.debug_view == 0 || tone.debug_view == 7)
    {
        float3 blurred = sampledImages[tone.bloom].SampleLevel(globalSamplers[2], uv, 0).rgb;
        float ev = tone.automatic != 0 ? (*tone.adapted).x : tone.ev100;
        float expScale = hdrUnit * exp2(-ev + tone.compensation) / 1.2;
        if (tone.debug_view == 0 && tone.apply_fxaa != 0)
            color = applyNativeFxaa(p, maxCoord, color, blurred, expScale);
        else
            color = tonemapHdr(color, blurred, expScale);
    }
    // Dither in the 8-bit output domain, including on sRGB attachments.
    float noise = frac(52.9829189 * frac(dot(floor(pixel.xy), float2(0.06711056, 0.00583715))));
    color = saturate(encodeSrgb(saturate(color)) + (noise - 0.5) / 255);
    return float4(tone.srgb_attachment != 0 ? decodeSrgb(color) : color, 1);
}
