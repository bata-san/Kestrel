#include "gpu_types.slang"
#include "resource.slang"
#include "sky_common.slang"

[[vk::binding(1, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> upscaleOutput[];
[[vk::push_constant]] ConstantBuffer<UpscalePush> push;

float lumaHdr(float3 c)
{
    return max(dot(c, float3(0.2126, 0.7152, 0.0722)), 0.0);
}

// Karis tone-weight compresses specular fireflies before temporal/spatial filtering.
float3 karisForward(float3 c)
{
    return c / (1.0 + lumaHdr(c));
}

float3 karisInverse(float3 c)
{
    return c / max(1.0 - lumaHdr(c), 1e-4);
}

float3 rgbToYCoCg(float3 c)
{
    return float3(
         0.25 * c.r + 0.50 * c.g + 0.25 * c.b,
         0.50 * c.r - 0.50 * c.b,
        -0.25 * c.r + 0.50 * c.g - 0.25 * c.b
    );
}

float3 yCoCgToRgb(float3 c)
{
    float tmp = c.x - c.z;
    return max(float3(tmp + c.y, c.x + c.z, tmp - c.y), 0.0);
}

// 5-tap optimized Catmull-Rom bicubic sampling (Jimenez / Filmic SMAA / FSR2-class).
float3 sampleCatmullRom(uint imageSlot, float2 uv, float2 texSize)
{
    float2 samplePos = uv * texSize;
    float2 texPos1 = floor(samplePos - 0.5) + 0.5;
    float2 f = samplePos - texPos1;
    float2 f2 = f * f;
    float2 f3 = f2 * f;

    float2 w0 = f2 - 0.5 * (f3 + f);
    float2 w1 = 1.5 * f3 - 2.5 * f2 + 1.0;
    float2 w3 = 0.5 * (f3 - f2);
    float2 w2 = 1.0 - w0 - w1 - w3;

    float2 w12 = w1 + w2;
    float2 offset12 = w2 / max(w12, 1e-4);

    float2 invSize = 1.0 / texSize;
    float2 tc0  = (texPos1 - 1.0) * invSize;
    float2 tc12 = (texPos1 + offset12) * invSize;
    float2 tc3  = (texPos1 + 2.0) * invSize;

    float3 result = float3(0, 0, 0);
    result += sampledImages[imageSlot].SampleLevel(globalSamplers[2], float2(tc12.x, tc0.y), 0).rgb  * (w12.x * w0.y);
    result += sampledImages[imageSlot].SampleLevel(globalSamplers[2], float2(tc0.x,  tc12.y), 0).rgb * (w0.x  * w12.y);
    result += sampledImages[imageSlot].SampleLevel(globalSamplers[2], float2(tc12.x, tc12.y), 0).rgb * (w12.x * w12.y);
    result += sampledImages[imageSlot].SampleLevel(globalSamplers[2], float2(tc3.x,  tc12.y), 0).rgb * (w3.x  * w12.y);
    result += sampledImages[imageSlot].SampleLevel(globalSamplers[2], float2(tc12.x, tc3.y), 0).rgb  * (w12.x * w3.y);

    float wSum = (w12.x * w0.y) + (w0.x * w12.y) + (w12.x * w12.y) + (w3.x * w12.y) + (w12.x * w3.y);
    return max(result / max(wSum, 1e-4), 0.0);
}

// Clip history color toward neighborhood AABB center in YCoCg space to eliminate ghosting.
float3 clipAabb(float3 aabbMin, float3 aabbMax, float3 history)
{
    float3 center = 0.5 * (aabbMax + aabbMin);
    float3 extents = max(0.5 * (aabbMax - aabbMin), 1e-5);
    float3 offset = history - center;
    float3 vUnit = offset / extents;
    float maxUnit = max(abs(vUnit.x), max(abs(vUnit.y), abs(vUnit.z)));
    if (maxUnit > 1.0)
        return center + offset / maxUnit;
    return history;
}

// Pass 1: Temporal Super-Resolution & Anti-Aliasing (FSR / DLAA / DLSS / XeSS unified TSR kernel).
[shader("compute")]
[numthreads(8, 8, 1)]
void upscaleTemporal(uint3 id : SV_DispatchThreadID)
{
    uint2 dispSize = uint2(push.display_size.width, push.display_size.height);
    if (any(id.xy >= dispSize)) return;

    float2 dispF = float2(dispSize);
    float2 renF = float2(push.render_size.width, push.render_size.height);
    int2 maxRen = int2(push.render_size.width, push.render_size.height) - 1;
    bool isNative = (push.render_size.width == dispSize.x) && (push.render_size.height == dispSize.y);

    float2 uv = (float2(id.xy) + 0.5) / dispF;

    // 1) Current frame sample:
    //    - Native (TAA/DLAA): load directly without Catmull-Rom low-pass blur so sub-pixel jitter
    //      accumulates into full-resolution detail across frames.
    //    - Upscale (FSR/DLSS/XeSS): de-jittered Catmull-Rom reconstruction.
    float3 currentHdr;
    if (isNative)
    {
        currentHdr = sampledImages[push.color_image].Load(int3(id.xy, 0)).rgb;
    }
    else
    {
        float2 sampleUv = saturate(uv + push.jitter / renF);
        currentHdr = sampleCatmullRom(push.color_image, sampleUv, renF);
    }
    float3 currentKaris = karisForward(currentHdr);

    // 2) 3x3 render-space neighborhood for variance clipping + closest-depth dilation (Reversed-Z: max depth = closest).
    int2 renCenter = clamp(int2(floor(uv * renF)), int2(0, 0), maxRen);
    float closestDepth = 0.0;
    int2 closestPx = renCenter;
    float3 m1 = float3(0, 0, 0);
    float3 m2 = float3(0, 0, 0);

    [unroll] for (int dy = -1; dy <= 1; ++dy)
    {
        [unroll] for (int dx = -1; dx <= 1; ++dx)
        {
            int2 rp = clamp(renCenter + int2(dx, dy), int2(0, 0), maxRen);
            float d = sampledImages[push.depth_image].Load(int3(rp, 0)).x;
            if (d > closestDepth)
            {
                closestDepth = d;
                closestPx = rp;
            }
            float3 c = sampledImages[push.color_image].Load(int3(rp, 0)).rgb;
            float3 ycc = rgbToYCoCg(karisForward(c));
            m1 += ycc;
            m2 += ycc * ycc;
        }
    }

    bool hasHistory = (push.flags & 1u) != 0u;
    if (!hasHistory)
    {
        upscaleOutput[push.destination_image][int2(id.xy)] = float4(min(currentHdr, 65504.0), 1.0);
        return;
    }

    // 3) Analytic camera velocity via Reversed-Z closest depth (de-jittered before unproject).
    //    Compute velocity = prevClosestUv - unjitteredClosestUv and apply it to this pixel's UV
    //    so static cameras have exact zero velocity instead of shifting toward closestPx.
    float2 closestUv = (float2(closestPx) + 0.5) / renF;
    float2 unjitteredClosestUv = closestUv - push.jitter / renF;
    float2 velocity = float2(0.0, 0.0);
    if (closestDepth > 1e-6)
    {
        float3 worldPos = unproject(push.frame, unjitteredClosestUv, closestDepth);
        float4 prevClip = applyMatrix(push.prev_vp, float4(worldPos, 1.0));
        if (abs(prevClip.w) > 1e-6)
        {
            float2 prevNdc = prevClip.xy / prevClip.w;
            float2 prevClosestUv = prevNdc * 0.5 + 0.5;
            velocity = prevClosestUv - unjitteredClosestUv;
        }
    }
    float2 prevUv = uv + velocity;

    if (any(prevUv < 0.0) || any(prevUv > 1.0))
    {
        upscaleOutput[push.destination_image][int2(id.xy)] = float4(min(currentHdr, 65504.0), 1.0);
        return;
    }

    // 4) History fetch (direct load when stationary to avoid resampling blur, Catmull-Rom when moving).
    float2 motionPx = velocity * dispF;
    float motionMag = length(motionPx);
    float3 historyHdr = (motionMag < 1e-3)
        ? sampledImages[push.history_image].Load(int3(id.xy, 0)).rgb
        : sampleCatmullRom(push.history_image, prevUv, dispF);
    float3 historyYcc = rgbToYCoCg(karisForward(historyHdr));

    float3 mean = m1 / 9.0;
    float3 stddev = sqrt(max(m2 / 9.0 - mean * mean, 0.0));
    float motionT = saturate(motionMag * 0.5);
    float gamma = isNative ? lerp(1.35, 0.95, motionT) : lerp(1.15, 0.90, motionT);
    float3 clippedHistory = yCoCgToRgb(clipAabb(mean - gamma * stddev, mean + gamma * stddev, historyYcc));

    // Motion-adaptive blend factor: crisp multi-frame accumulation when static, fast response under motion.
    float baseAlpha = isNative ? 0.11 : 0.13;
    float alpha = saturate(baseAlpha + saturate(motionMag * 0.05) * 0.25);

    float3 blendedKaris = lerp(clippedHistory, currentKaris, alpha);
    float3 resultHdr = karisInverse(blendedKaris);
    upscaleOutput[push.destination_image][int2(id.xy)] = float4(min(max(resultHdr, 0.0), 65504.0), 1.0);
}

float3 toPerceptual(float3 hdr)
{
    return sqrt(saturate(karisForward(max(hdr, 0.0))));
}

float3 fromPerceptual(float3 p)
{
    return karisInverse(min(p * p, 0.9995));
}

// Pass 2: AMD FidelityFX RCAS (Robust Contrast Adaptive Sharpening) in perceptual gamma-Karis domain.
[shader("compute")]
[numthreads(8, 8, 1)]
void upscaleRcas(uint3 id : SV_DispatchThreadID)
{
    uint2 dispSize = uint2(push.display_size.width, push.display_size.height);
    if (any(id.xy >= dispSize)) return;

    int2 p = int2(id.xy);
    int2 maxP = int2(dispSize) - 1;

    float3 c = sampledImages[push.color_image].Load(int3(p, 0)).rgb;
    float sharp = saturate(push.sharpness);
    if (sharp <= 1e-4)
    {
        upscaleOutput[push.destination_image][p] = float4(min(max(c, 0.0), 65504.0), 1.0);
        return;
    }

    // Operate in perceptual sqrt(Karis) domain so shadows, midtones, and bright HDR edges sharpen evenly without ringing.
    float3 e = toPerceptual(c);
    float3 b = toPerceptual(sampledImages[push.color_image].Load(int3(clamp(p + int2( 0, -1), int2(0, 0), maxP), 0)).rgb);
    float3 d = toPerceptual(sampledImages[push.color_image].Load(int3(clamp(p + int2(-1,  0), int2(0, 0), maxP), 0)).rgb);
    float3 f = toPerceptual(sampledImages[push.color_image].Load(int3(clamp(p + int2( 1,  0), int2(0, 0), maxP), 0)).rgb);
    float3 h = toPerceptual(sampledImages[push.color_image].Load(int3(clamp(p + int2( 0,  1), int2(0, 0), maxP), 0)).rgb);

    float3 mn4 = min(min(b, d), min(f, h));
    float3 mx4 = max(max(b, d), max(f, h));

    float eL = lumaHdr(e);
    float mn4L = min(lumaHdr(mn4), eL);
    float mx4L = max(lumaHdr(mx4), eL);

    // Exact RCAS adaptive negative lobe weight with strict local-extrema clamp
    // (eliminates black "inked" edge outlines and specular halos while preserving crisp micro-detail).
    float hitMinL = mn4L / max(4.0 * mx4L, 1e-4);
    float hitMaxL = (1.0 - mx4L) / min(4.0 * mn4L - 4.0, -1e-4);
    float lobeL = max(-hitMinL, hitMaxL);
    bool isNative = (push.render_size.width == dispSize.x) && (push.render_size.height == dispSize.y);
    float rcasLimit = isNative ? 0.10 : 0.145;
    float lobe = max(-rcasLimit, min(lobeL, 0.0)) * sharp;

    float rcpL = rcp(4.0 * lobe + 1.0);
    float3 sharpened = saturate(((b + d + f + h) * lobe + e) * rcpL);
    float3 loBound = min(e, mn4);
    float3 hiBound = max(e, mx4);
    sharpened = clamp(sharpened, loBound, hiBound);
    float3 outHdr = fromPerceptual(sharpened);
    upscaleOutput[push.destination_image][p] = float4(min(max(outHdr, 0.0), 65504.0), 1.0);
}
