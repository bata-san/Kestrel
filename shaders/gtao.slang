#include "gpu_types.slang"
#include "sky_common.slang"

static const float pi = 3.14159265358979323846;
static const float gtaoSkyZ = 64000.0;

[[vk::binding(1, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> gtaoOutput[];
[[vk::binding(3, 0)]] Texture2D<float4> sampledImages[];
[[vk::push_constant]] ConstantBuffer<GtaoPush> push;

float2 octEncode(float3 n)
{
    float l1 = abs(n.x) + abs(n.y) + abs(n.z);
    float2 p = n.xy / max(l1, 1e-6);
    if (n.z < 0)
    {
        float2 s = float2(p.x >= 0 ? 1 : -1, p.y >= 0 ? 1 : -1);
        p = (1 - abs(p.yx)) * s;
    }
    return p;
}

float3 loadSmoothNormal(int2 p, int2 maxCoord, float3 fallback)
{
    int2 c = clamp(p, int2(0, 0), maxCoord);
    float2 e = sampledImages[push.normal_image].Load(int3(c, 0)).xy;
    float3 v = float3(e.xy, 1.0 - abs(e.x) - abs(e.y));
    if (v.z < 0.0)
    {
        float2 s = float2(v.x >= 0.0 ? 1.0 : -1.0, v.y >= 0.0 ? 1.0 : -1.0);
        v.xy = (1.0 - abs(v.yx)) * s;
    }
    float len2 = dot(v, v);
    return len2 > 1e-6 ? (v * rsqrt(len2)) : fallback;
}

float interleavedGradientNoise(float2 pos)
{
    return frac(52.9829189 * frac(dot(pos, float2(0.06711056, 0.00583715))));
}

// Fast linear view-Z Contact Shadow using Hi-Z level 0 (zero unproject inside loop).
float computeContactShadow(float3 worldPos, float3 worldNormal, float3 sunDir, float2 size, int2 maxCoord, float jitter)
{
    if (sunDir.y <= 0.01) return 1.0;
    float nl = dot(worldNormal, sunDir);
    float nlFade = smoothstep(0.05, 0.28, nl);
    if (nlFade <= 1e-4) return 1.0;

    LightingFrame* frame = push.frame;
    float3 startPos = worldPos + worldNormal * 0.018;
    float maxDist = 0.72;
    const int steps = 5;
    float thickness = 0.14;
    float shadow = 1.0;
    uint hiz0 = push.hiz.x;

    [unroll] for (int i = 0; i < steps; ++i)
    {
        float t = ((float(i) + 0.25 + 0.55 * jitter) / float(steps)) * maxDist;
        float3 sampleWorld = startPos + sunDir * t;
        float4 clip = applyMatrix(push.vp, float4(sampleWorld, 1.0));
        if (clip.w <= 1e-5) break;
        float3 ndc = clip.xyz / clip.w;
        float2 uv = ndc.xy * 0.5 + 0.5;
        if (any(uv < 0.0) || any(uv >= 1.0) || ndc.z <= 1e-6 || ndc.z >= 1.0) break;

        int2 px = clamp(int2(uv * size), int2(0, 0), maxCoord);
        float sceneViewZ = sampledImages[hiz0].Load(int3(px, 0)).r;
        if (sceneViewZ >= gtaoSkyZ) continue;

        float rayViewZ = dot(sampleWorld - frame->eye, frame->view_direction);
        float delta = rayViewZ - sceneViewZ;
        if (delta > 0.018 && delta < thickness)
        {
            float fade = (1.0 - saturate(t / maxDist)) * smoothstep(0.018, 0.055, delta) * nlFade;
            shadow = min(shadow, 1.0 - 0.84 * fade);
        }
    }
    return shadow;
}

float4 sampleHizUniform(int stepIdx, int2 samplePx, int2 centerPx, int2 fullSize, out float2 actualPxOff)
{
    // Uniform per-step Hi-Z mip selection avoids warp-serialized NonUniformResourceIndex waterfall loops on Turing/GTX.
    // Returns actualPxOff from centerPx to the snapped Hi-Z tile center so grazing-angle walls never self-occlude or stripe.
    if (stepIdx == 0)
    {
        actualPxOff = float2(samplePx - centerPx);
        return sampledImages[push.hiz.x].Load(int3(samplePx, 0));
    }
    if (stepIdx == 1)
    {
        int2 ms = max(fullSize >> 1, int2(1, 1));
        int2 c = clamp(samplePx >> 1, int2(0, 0), ms - 1);
        actualPxOff = float2(c << 1) + 0.5 - float2(centerPx);
        return sampledImages[push.hiz.y].Load(int3(c, 0));
    }
    // Steps 2 & 3 use L2 (4x4, 480x270 at 1080p): fully L2-resident and avoids coarse 8x8 perspective quantization on walls.
    int2 ms = max(fullSize >> 2, int2(1, 1));
    int2 c = clamp(samplePx >> 2, int2(0, 0), ms - 1);
    actualPxOff = float2(c << 2) + 1.5 - float2(centerPx);
    return sampledImages[push.hiz.z].Load(int3(c, 0));
}

// Cache-coherent Hi-Z GTAO + World-Space Bent Normal + Linear View-Z Contact Shadow.
// Output RGBA16F: rg = octahedral world bent normal, b = GTAO visibility, a = sun contact shadow.
[shader("compute")]
[numthreads(8, 8, 1)]
void gtaoCompute(uint3 id : SV_DispatchThreadID)
{
    uint2 uSize = uint2(push.size.width, push.size.height);
    if (any(id.xy >= uSize)) return;

    int2 p = int2(id.xy);
    int2 fullSize = int2(uSize);
    int2 maxCoord = fullSize - 1;
    float2 size = float2(uSize);
    float2 invSize = 1.0 / size;

    float centerViewZ = sampledImages[push.hiz.x].Load(int3(p, 0)).r;
    if (centerViewZ >= gtaoSkyZ)
    {
        gtaoOutput[push.destination_image][p] = float4(0, 0, 1, 1);
        return;
    }

    LightingFrame* frame = push.frame;
    float2 uv = (float2(p) + 0.5) * invSize;
    // Reconstruct full-screen ray basis at depth=0.01 (~10m from eye) across the full viewport span:
    // preserves full 24-bit FP32 precision (eliminates near-plane 1px finite-difference quantization stripes).
    float3 rayPerZ;
    float3 rightPerPxAt1;
    float3 downPerPxAt1;
    float3 centerWorld;
    if (frame->orthographic != 0)
    {
        float3 o00 = unproject(frame, float2(0.0, 0.0), 1.0);
        float3 o10 = unproject(frame, float2(1.0, 0.0), 1.0);
        float3 o01 = unproject(frame, float2(0.0, 1.0), 1.0);
        rayPerZ = frame->view_direction;
        rightPerPxAt1 = (o10 - o00) * invSize.x;
        downPerPxAt1 = (o01 - o00) * invSize.y;
        centerWorld = o00 + uv.x * (o10 - o00) + uv.y * (o01 - o00) + frame->view_direction * (centerViewZ - frame->near_plane);
    }
    else
    {
        float3 p00 = unproject(frame, float2(0.0, 0.0), 0.01) - frame->eye;
        float3 p10 = unproject(frame, float2(1.0, 0.0), 0.01) - frame->eye;
        float3 p01 = unproject(frame, float2(0.0, 1.0), 0.01) - frame->eye;
        float3 r00 = p00 / max(dot(p00, frame->view_direction), 1e-4);
        float3 r10 = p10 / max(dot(p10, frame->view_direction), 1e-4);
        float3 r01 = p01 / max(dot(p01, frame->view_direction), 1e-4);
        float3 du = r10 - r00;
        float3 dv = r01 - r00;
        rightPerPxAt1 = du * invSize.x;
        downPerPxAt1 = dv * invSize.y;
        rayPerZ = r00 + uv.x * du + uv.y * dv;
        centerWorld = frame->eye + rayPerZ * centerViewZ;
    }

    float3 viewVec = frame->eye - centerWorld;
    float viewDist = max(length(viewVec), 1e-4);
    float3 V = frame->orthographic != 0 ? -frame->view_direction : (viewVec / viewDist);
    float3 N = loadSmoothNormal(p, maxCoord, V);

    float3 dxWorld = rightPerPxAt1 * (frame->orthographic != 0 ? 1.0 : centerViewZ);
    float dxLen = max(length(dxWorld), 1e-4);
    float3 camRight = dxWorld / dxLen;
    float3 camDown = normalize(downPerPxAt1 * (frame->orthographic != 0 ? 1.0 : centerViewZ));

    // Project world-space AO radius (~1.65m) into screen pixels.
    float resScale = size.y / 1080.0;
    float pxPerMeter = rcp(dxLen);
    float worldRadius = 1.65;
    float screenRadius = clamp(worldRadius * pxPerMeter, 7.0 * resScale, 84.0 * resScale);
    float invRadiusSq = 1.0 / (worldRadius * worldRadius);

    float framePhase = frac(float(frame->frame_index & 63u) * 0.61803398875);
    float noise = frac(interleavedGradientNoise(float2(p)) + framePhase);
    float stepJitter = frac(noise * 7.31 + 0.37);

    // Cache-coherent 2x4 uniform-mip Hi-Z horizon sampling + golden-ratio temporal rotation (<= 0.7 ms at 1080p).
    const int sliceCount = 2;
    const int stepsPerSide = 4;

    float visibilitySum = 0.0;
    float3 bentNormalSum = float3(0, 0, 0);

    [loop] for (int slice = 0; slice < sliceCount; ++slice)
    {
        float phi = (pi / float(sliceCount)) * (float(slice) + noise);
        float2 omega = float2(cos(phi), sin(phi));
        float3 sliceDirW = normalize(camRight * omega.x + camDown * omega.y);

        float3 planeNormal = normalize(cross(sliceDirW, V));
        float3 orthoDir = sliceDirW - V * dot(sliceDirW, V);
        orthoDir *= rsqrt(max(dot(orthoDir, orthoDir), 1e-10));

        float3 projN = N - planeNormal * dot(N, planeNormal);
        float projNLen = max(length(projN), 1e-5);
        float cosN = clamp(dot(projN, V) / projNLen, -1.0, 1.0);
        float sgnN = dot(orthoDir, projN) >= 0.0 ? 1.0 : -1.0;
        float nAngle = sgnN * acos(cosN);

        float maxCos[2] = { -1.0, -1.0 };

        [unroll] for (int side = 0; side < 2; ++side)
        {
            float dirSign = side == 0 ? -1.0 : 1.0;
            [unroll] for (int stepIdx = 0; stepIdx < stepsPerSide; ++stepIdx)
            {
                float fracStep = (float(stepIdx) + 0.28 + 0.72 * stepJitter) / float(stepsPerSide);
                float rPx = max(1.0, pow(fracStep, 2.2) * screenRadius);
                float2 pxOff = round(omega * dirSign * rPx);
                int2 samplePx = p + int2(pxOff);
                if (any(samplePx < 0) || any(samplePx > maxCoord)) continue;

                float2 actualPxOff;
                float4 hz = sampleHizUniform(stepIdx, samplePx, p, fullSize, actualPxOff);
                float sampleViewZ = stepIdx == 0 ? hz.r : hz.b;
                if (sampleViewZ >= gtaoSkyZ || (stepIdx > 0 && hz.a < 0.95)) continue;

                float3 delta = frame->orthographic != 0
                    ? (frame->view_direction * (sampleViewZ - centerViewZ) + actualPxOff.x * rightPerPxAt1 + actualPxOff.y * downPerPxAt1)
                    : (rayPerZ * (sampleViewZ - centerViewZ) + (actualPxOff.x * rightPerPxAt1 + actualPxOff.y * downPerPxAt1) * sampleViewZ);

                float distSq = dot(delta, delta);
                if (distSq < 1e-6) continue;

                float invDist = rsqrt(distSq);
                float dist = distSq * invDist;
                float3 dir = delta * invDist;
                float horizonCos = dot(dir, V);

                // Suppress thin foreground occluder halos (foliage leaves, lamp poles, railings in front of walls).
                float zFront = centerViewZ - sampleViewZ;
                float thinReject = exp(-max(zFront - 0.22, 0.0) * 2.1);
                if (stepIdx > 0)
                {
                    float tileSpread = hz.g - hz.r;
                    thinReject *= 1.0 - smoothstep(0.35, 1.35, tileSpread) * 0.65;
                }

                float nearRamp = smoothstep(0.015, 0.055, dist);
                float slopeRamp = smoothstep(0.04, 0.14, dot(dir, N));
                float falloff = saturate((distSq * invRadiusSq - 0.30) / 0.70);
                float weight = nearRamp * slopeRamp * thinReject * (1.0 - falloff);
                horizonCos = lerp(-1.0, horizonCos, weight);
                maxCos[side] = max(maxCos[side], horizonCos);
            }
        }

        float h0 = nAngle + clamp(-acos(clamp(maxCos[0], -1.0, 1.0)) - nAngle, -0.5 * pi, 0.0);
        float h1 = nAngle + clamp( acos(clamp(maxCos[1], -1.0, 1.0)) - nAngle,  0.0, 0.5 * pi);

        float vis0 = (cosN + 2.0 * h0 * sin(nAngle) - cos(2.0 * h0 - nAngle)) * 0.25;
        float vis1 = (cosN + 2.0 * h1 * sin(nAngle) - cos(2.0 * h1 - nAngle)) * 0.25;
        visibilitySum += projNLen * max(vis0 + vis1, 0.0);

        float midAngle = 0.5 * (h0 + h1);
        float3 sliceBent = V * cos(midAngle) + orthoDir * sin(midAngle);
        bentNormalSum += sliceBent * projNLen;
    }

    float visibility = clamp(visibilitySum / float(sliceCount), 0.16, 1.0);
    float bentLen = length(bentNormalSum);
    float3 bentNormal = bentLen > 1e-4 ? (bentNormalSum / bentLen) : N;

    float contactShadow = computeContactShadow(centerWorld, N, frame->sun, size, maxCoord, noise);
    gtaoOutput[push.destination_image][p] = float4(octEncode(bentNormal), visibility, contactShadow);
}

// Fast 3x3 Depth + Normal Edge-Stopping spatial filter using linear Hi-Z level 0 (zero unproject).
[shader("compute")]
[numthreads(8, 8, 1)]
void gtaoFilterCompute(uint3 id : SV_DispatchThreadID)
{
    uint2 uSize = uint2(push.size.width, push.size.height);
    if (any(id.xy >= uSize)) return;

    int2 p = int2(id.xy);
    int2 maxCoord = int2(uSize) - 1;
    uint hiz0 = push.hiz.x;

    float centerZ = sampledImages[hiz0].Load(int3(p, 0)).r;
    if (centerZ >= gtaoSkyZ)
    {
        gtaoOutput[push.destination_image][p] = float4(0, 0, 1, 1);
        return;
    }

    float3 centerN = loadSmoothNormal(p, maxCoord, float3(0, 1, 0));
    float depthEps = max(centerZ * 0.025, 0.035);
    float invDepthEps = rcp(depthEps);

    float4 sum = float4(0, 0, 0, 0);
    float wSum = 0.0;

    [unroll] for (int dy = -1; dy <= 1; ++dy)
    {
        [unroll] for (int dx = -1; dx <= 1; ++dx)
        {
            int2 sp = clamp(p + int2(dx, dy), int2(0, 0), maxCoord);
            float sz = sampledImages[hiz0].Load(int3(sp, 0)).r;
            if (sz >= gtaoSkyZ) continue;

            float dz = (sz - centerZ) * invDepthEps;
            float wDepth = exp(-dz * dz);
            float3 sn = loadSmoothNormal(sp, maxCoord, centerN);
            float wNorm = pow(saturate(dot(centerN, sn)), 8.0);
            float wSpatial = (dx == 0 && dy == 0) ? 1.0 : ((dx == 0 || dy == 0) ? 0.65 : 0.40);
            float w = wSpatial * wDepth * wNorm;

            sum += sampledImages[push.source_image].Load(int3(sp, 0)) * w;
            wSum += w;
        }
    }

    gtaoOutput[push.destination_image][p] = wSum > 1e-4 ? (sum / wSum) : sampledImages[push.source_image].Load(int3(p, 0));
}
