#include "gpu_types.slang"
#include "pbr_brdf.slang"
#include "sky_common.slang"

[[vk::binding(1, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> ssrOutput[];
[[vk::binding(2, 0)]] SamplerState globalSamplers[];
[[vk::binding(3, 0)]] Texture2D<float4> sampledImages[];
[[vk::push_constant]] ConstantBuffer<SsrPush> push;

#define ENABLE_RT_REFLECT 1
#include "rt_common.slang"

static const float ssrSkyZ = 64000.0;

float ignSsr(float2 pos)
{
    return frac(52.9829189 * frac(dot(pos, float2(0.06711056, 0.00583715))));
}

uint hizSlot(uint mip)
{
    return mip == 0u ? push.hiz.x : (mip == 1u ? push.hiz.y : (mip == 2u ? push.hiz.z : push.hiz.w));
}

uint hdrSlot(uint mip)
{
    return mip == 0u ? push.hdr_mips.x : (mip == 1u ? push.hdr_mips.y : (mip == 2u ? push.hdr_mips.z : push.hdr_mips.w));
}

float3 sampleHdrMip(float2 uv, float mipF)
{
    if (mipF <= 0.02)
        return max(sampledImages[push.hdr_mips.x].SampleLevel(globalSamplers[2], uv, 0).rgb, 0.0);
    uint lo = min(uint(floor(mipF)), 3u);
    uint hi = min(lo + 1u, 3u);
    float f = frac(mipF);
    float3 c0 = max(sampledImages[NonUniformResourceIndex(hdrSlot(lo))].SampleLevel(globalSamplers[2], uv, 0).rgb, 0.0);
    if (lo == hi || f <= 1e-3) return c0;
    float3 c1 = max(sampledImages[NonUniformResourceIndex(hdrSlot(hi))].SampleLevel(globalSamplers[2], uv, 0).rgb, 0.0);
    return lerp(c0, c1, f);
}

// Unified 2-Tier Selective Reflections Pass (per-pixel classification + GGX VNDF sampling):
// - Targets ONLY metallic (metal >= 0.30, rough <= 0.55) and glossy/clearcoat (rough <= 0.35) surfaces.
// - RTX (USE_RAY_QUERY=1): 1-bounce inline RayQuery against TLAS/BLAS with Direct Sun + VCT + Emissive shortcut.
// - GTX (USE_RAY_QUERY=0): Full-Res Hi-Z SSR + Contact Hardening HDR mip -> seamless 3D VCT + Sky IBL continuity.
[shader("compute")]
[numthreads(8, 8, 1)]
void ssrCompute(uint3 id : SV_DispatchThreadID)
{
    uint2 uSize = uint2(push.size.width, push.size.height);
    if (any(id.xy >= uSize)) return;
    int2 p = int2(id.xy);

    float centerViewZ = sampledImages[push.hiz.x].Load(int3(p, 0)).r;
    float4 nData = sampledImages[push.normal_image].Load(int3(p, 0));
    bool active = centerViewZ < ssrSkyZ && ((nData.w >= 0.30 && nData.z <= 0.55) || nData.z <= 0.35);
#if !USE_RAY_QUERY
    active = active && (push.flags & 1u) != 0u;
#endif
    // Each invocation owns one pixel and tracing consumes no data from its peers.
    // Clear ineligible pixels so the forward pass cannot blend stale reflection radiance.
    if (!active)
    {
        ssrOutput[push.ssr_output][p] = float4(0, 0, 0, 0);
        return;
    }

    float rough = clamp(nData.z, 0.045, 1.0);
    float metal = saturate(nData.w);
    float3 N = octDecodePrepass(nData.xy);

    LightingFrame* frame = push.frame;
    int2 fullSize = int2(uSize);
    int2 maxCoord = fullSize - 1;
    float2 sizeF = float2(uSize);
    float2 invSize = 1.0 / sizeF;
    float2 uv = (float2(p) + 0.5) * invSize;

    // Exact 24-bit full-screen ray reconstruction (zero near-plane quantization).
    float3 centerWorld;
    if (frame->orthographic != 0)
    {
        centerWorld = unproject(frame, uv, 1.0) + frame->view_direction * (centerViewZ - frame->near_plane);
    }
    else
    {
        float3 rayP = unproject(frame, uv, 0.01) - frame->eye;
        float3 rayPerZ = rayP / max(dot(rayP, frame->view_direction), 1e-4);
        centerWorld = frame->eye + rayPerZ * centerViewZ;
    }

    float3 V = frame->orthographic != 0 ? -frame->view_direction : normalize(frame->eye - centerWorld);
    float framePhase = frac(float(frame->frame_index & 63u) * 0.61803398875);
    float u1 = frac(ignSsr(float2(p)) + framePhase);
    float u2 = frac(ignSsr(float2(p) + float2(37.0, 17.0)) + framePhase * 1.61803398875);

    // GGX VNDF reflection direction: razor-sharp mirror for clearcoat paint (metal < 0.25, rough < 0.26)
    // and polished chrome (< 0.18); smooth VNDF microfacet spread for brushed satin metals (zero close-up speckle!).
    float3 R;
    if (rough < 0.18 || (metal < 0.25 && rough < 0.26))
    {
        R = reflect(-V, N);
    }
    else
    {
        float vndfScale = lerp(0.14, 0.42, smoothstep(0.18, 0.52, rough));
        float vndfAlpha = rough * rough * vndfScale;
        float3 H = sampleGGXVNDF(V, N, vndfAlpha, float2(u1, u2));
        R = reflect(-V, H);
        if (dot(R, N) <= 0.02) R = reflect(-V, N);
    }

    float roughConf = metal >= 0.30
        ? (1.0 - smoothstep(0.45, 0.55, rough))
        : (1.0 - smoothstep(0.26, 0.35, rough));

#if USE_RAY_QUERY
    // RTX Hardware 1-Bounce Selective Path Tracing (TLAS/BLAS inline RayQuery + Direct Sun + VCT + Emissive shortcut).
    float3 rayOrigin = centerWorld + N * max(0.018, centerViewZ * 0.0025);
    float maxDist = clamp(centerViewZ * 3.0, 22.0, 60.0);
    bool didHit = false;
    float3 rtRad = rtTraceReflection(frame, push.streams, push.shadows, rayOrigin, R, 0.015, maxDist, rough, didHit);
    ssrOutput[push.ssr_output][p] = float4(min(rtRad / hdrUnit, 65504.0), saturate(roughConf));
#else
    // GTX Scalable Fallback: Hi-Z SSR + Contact Hardening HDR mip -> seamless 3D VCT + Sky IBL continuity.
    float rayForward = dot(R, frame->view_direction);
    float3 rayOrigin = centerWorld + N * max(0.025, centerViewZ * 0.004);
    float maxDist = clamp(centerViewZ * 2.6, 12.0, 44.0);

    bool hit = false;
    float hitT = 0.0;
    float hitDelta = 0.0;
    float hitThickness = 0.2;
    float2 hitPrevUv = float2(0, 0);

    if (rayForward >= -0.72)
    {
        const int maxIters = 24;
        float stepBase = maxDist / 36.0;
        float t = stepBase * (0.20 + 0.80 * u1);
        float prevT = 0.0;
        uint mip = 1u;

        [loop] for (int iter = 0; iter < maxIters; ++iter)
        {
            if (t > maxDist) break;
            float3 sampleWorld = rayOrigin + R * t;
            float4 clip = applyMatrix(frame->vp, float4(sampleWorld, 1.0));
            if (clip.w <= 1e-5) break;
            float3 ndc = clip.xyz / clip.w;
            float2 suv = ndc.xy * 0.5 + 0.5;
            if (any(suv < 0.0) || any(suv >= 1.0) || ndc.z <= 1e-6 || ndc.z >= 1.0) break;

            float rayViewZ = dot(sampleWorld - frame->eye, frame->view_direction);
            int2 px = clamp(int2(suv * sizeF), int2(0, 0), maxCoord);
            int2 mipSize = max(fullSize >> mip, int2(1, 1));
            int2 mp = clamp(px >> mip, int2(0, 0), mipSize - 1);
            float tileMinZ = sampledImages[NonUniformResourceIndex(hizSlot(mip))].Load(int3(mp, 0)).r;

            if (rayViewZ < tileMinZ)
            {
                prevT = t;
                t += stepBase * float(1u << mip) * (1.0 + 0.055 * t);
                mip = min(mip + 1u, 2u);
                continue;
            }

            if (mip > 0u)
            {
                mip -= 1u;
                t = lerp(prevT, t, 0.5);
                continue;
            }

            if (tileMinZ >= ssrSkyZ)
            {
                prevT = t;
                t += stepBase * (1.0 + 0.055 * t);
                continue;
            }

            float delta = rayViewZ - tileMinZ;
            float stepLen = max(t - prevT, 0.05);
            float thickness = max(0.14, stepLen * 1.45 + tileMinZ * 0.018);
            if (delta > 0.006 && delta < thickness)
            {
                float lo = prevT;
                float hi = t;
                float bestDelta = delta;
                [unroll] for (int b = 0; b < 5; ++b)
                {
                    float mid = 0.5 * (lo + hi);
                    float3 mw = rayOrigin + R * mid;
                    float4 mc = applyMatrix(frame->vp, float4(mw, 1.0));
                    if (mc.w <= 1e-5) break;
                    float2 muv = (mc.xy / mc.w) * 0.5 + 0.5;
                    if (any(muv < 0.0) || any(muv >= 1.0)) break;
                    int2 mpx = clamp(int2(muv * sizeF), int2(0, 0), maxCoord);
                    float mz = sampledImages[push.hiz.x].Load(int3(mpx, 0)).r;
                    float rmz = dot(mw - frame->eye, frame->view_direction);
                    if (mz < ssrSkyZ && rmz > mz) { hi = mid; bestDelta = rmz - mz; }
                    else lo = mid;
                }

                hitT = hi;
                hitDelta = bestDelta;
                hitThickness = thickness;
                float3 hitWorld = rayOrigin + R * hitT;
                float4 pClip = applyMatrix(frame->prev_vp, float4(hitWorld, 1.0));
                if (pClip.w > 1e-5)
                {
                    float2 pUv = (pClip.xy / pClip.w) * 0.5 + 0.5;
                    if (all(pUv > 0.002) && all(pUv < 0.998))
                    {
                        hit = true;
                        hitPrevUv = pUv;
                    }
                }
                break;
            }

            prevT = t;
            t += stepBase * (1.0 + 0.055 * t);
        }
    }

    float3 ssrColor = float3(0, 0, 0);
    float ssrConf = 0.0;
    if (hit)
    {
        float mipF = rough < 0.10 ? 0.0 : clamp((rough - 0.08) * sqrt(max(hitT, 0.04)) * 2.8, 0.0, 3.0);
        ssrColor = sampleHdrMip(hitPrevUv, mipF);
        float edgeDist = min(min(hitPrevUv.x, 1.0 - hitPrevUv.x), min(hitPrevUv.y, 1.0 - hitPrevUv.y));
        float edgeFade = smoothstep(0.0, 0.09, edgeDist);
        float thickFade = 1.0 - smoothstep(hitThickness * 0.55, hitThickness, hitDelta);
        float distFade = 1.0 - smoothstep(0.72, 1.0, hitT / maxDist);
        float backFade = smoothstep(-0.72, -0.15, rayForward);
        ssrConf = saturate(edgeFade * thickFade * distFade * backFade);
    }

    // Continuous off-screen / thickness handoff to 3D VCT Specular Cone + Sky IBL inside this pass.
    float3 fallbackCol = ssrColor;
    if (ssrConf < 0.99)
    {
        float3 vctRad;
        float vctOcc;
        rtTraceVctSpecularCone(frame, centerWorld, N, R, rough, vctRad, vctOcc);
        float3 skySpec = sampleSpecular(frame->environment, R, rough) * hdrUnit;
        fallbackCol = (vctRad + (1.0 - vctOcc) * skySpec) / hdrUnit;
    }
    float3 finalCol = lerp(fallbackCol, ssrColor, ssrConf);
    ssrOutput[push.ssr_output][p] = float4(min(finalCol, 65504.0), saturate(roughConf));
#endif
}
