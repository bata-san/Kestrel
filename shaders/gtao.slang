#include "gpu_types.slang"
#include "sky_common.slang"

static const float pi = 3.14159265358979323846;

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

float3 octDecode(float2 e)
{
    float3 v = float3(e.x, e.y, 1 - abs(e.x) - abs(e.y));
    if (v.z < 0)
    {
        float2 s = float2(v.x >= 0 ? 1 : -1, v.y >= 0 ? 1 : -1);
        v.xy = (1 - abs(v.yx)) * s;
    }
    return normalize(v);
}

float loadDepth(int2 p, int2 maxCoord)
{
    int2 c = clamp(p, int2(0, 0), maxCoord);
    return sampledImages[push.depth_image].Load(int3(c, 0)).x;
}

float3 reconstructWorld(int2 p, float2 invSize, float depth)
{
    float2 uv = (float2(p) + 0.5) * invSize;
    return unproject(push.frame, uv, depth);
}

float3 reconstructNormal(int2 p, int2 maxCoord, float2 invSize, float centerDepth, float3 centerWorld, float3 viewDir)
{
    float dL = loadDepth(p + int2(-1, 0), maxCoord);
    float dR = loadDepth(p + int2(1, 0), maxCoord);
    float dU = loadDepth(p + int2(0, -1), maxCoord);
    float dD = loadDepth(p + int2(0, 1), maxCoord);

    int2 hOff = abs(dL - centerDepth) < abs(dR - centerDepth) ? int2(-1, 0) : int2(1, 0);
    int2 vOff = abs(dU - centerDepth) < abs(dD - centerDepth) ? int2(0, -1) : int2(0, 1);
    float dH = hOff.x < 0 ? dL : dR;
    float dV = vOff.y < 0 ? dU : dD;

    if (dH <= 1e-6 || dV <= 1e-6) return viewDir;
    float3 pH = reconstructWorld(p + hOff, invSize, dH);
    float3 pV = reconstructWorld(p + vOff, invSize, dV);
    float3 dx = (pH - centerWorld) * float(hOff.x);
    float3 dy = (pV - centerWorld) * float(vOff.y);
    float3 n = cross(dx, dy);
    float len2 = dot(n, n);
    if (len2 < 1e-12) return viewDir;
    n *= rsqrt(len2);
    if (dot(n, viewDir) < 0) n = -n;
    return n;
}

float interleavedGradientNoise(float2 pos)
{
    return frac(52.9829189 * frac(dot(pos, float2(0.06711056, 0.00583715))));
}

float computeContactShadow(float3 worldPos, float3 worldNormal, float3 sunDir, float2 size, int2 maxCoord, float jitter)
{
    if (sunDir.y <= 0.01) return 1.0;
    float nl = dot(worldNormal, sunDir);
    if (nl <= 0.02) return 1.0;

    // Short screen-space ray march along sun direction for crisp contact grounding.
    float3 startPos = worldPos + worldNormal * 0.015;
    float maxDist = 0.45;
    const int steps = 8;
    float thickness = 0.08;
    float shadow = 1.0;

    [unroll] for (int i = 0; i < steps; ++i)
    {
        float t = ((float(i) + 0.25 + 0.5 * jitter) / float(steps)) * maxDist;
        float3 sampleWorld = startPos + sunDir * t;
        float4 clip = applyMatrix(push.vp, float4(sampleWorld, 1));
        if (clip.w <= 1e-5) break;
        float3 ndc = clip.xyz / clip.w;
        float2 uv = ndc.xy * 0.5 + 0.5;
        if (any(uv < 0.0) || any(uv >= 1.0) || ndc.z <= 1e-6 || ndc.z >= 1.0) break;

        int2 px = clamp(int2(uv * size), int2(0, 0), maxCoord);
        float sceneDepth = sampledImages[push.depth_image].Load(int3(px, 0)).x;
        if (sceneDepth <= 1e-6) continue;

        // Reversed-Z: larger depth is closer to camera.
        if (sceneDepth > ndc.z)
        {
            float3 sceneWorld = unproject(push.frame, (float2(px) + 0.5) / size, sceneDepth);
            float rayDist = length(sampleWorld - push.frame->eye);
            float sceneDist = length(sceneWorld - push.frame->eye);
            float delta = rayDist - sceneDist;
            if (delta > 0.012 && delta < thickness)
            {
                float fade = 1.0 - saturate(t / maxDist);
                shadow = min(shadow, 1.0 - 0.72 * fade);
            }
        }
    }
    return shadow;
}

// Jimenez et al. (2016) GTAO + World-Space Bent Normal + Screen-Space Sun Contact Shadow.
// Output RGBA16F: rg = octahedral world bent normal, b = GTAO visibility, a = sun contact shadow.
[shader("compute")]
[numthreads(8, 8, 1)]
void gtaoCompute(uint3 id : SV_DispatchThreadID)
{
    uint2 uSize = uint2(push.size.width, push.size.height);
    if (any(id.xy >= uSize)) return;

    int2 p = int2(id.xy);
    int2 maxCoord = int2(uSize) - 1;
    float2 size = float2(uSize);
    float2 invSize = 1.0 / size;

    float centerDepth = loadDepth(p, maxCoord);
    if (centerDepth <= 1e-6)
    {
        gtaoOutput[push.destination_image][p] = float4(0, 0, 1, 1);
        return;
    }

    LightingFrame* frame = push.frame;
    float3 centerWorld = reconstructWorld(p, invSize, centerDepth);
    float3 viewVec = frame->eye - centerWorld;
    float viewDist = max(length(viewVec), 1e-4);
    float3 V = frame->orthographic != 0 ? -frame->view_direction : (viewVec / viewDist);
    float3 N = reconstructNormal(p, maxCoord, invSize, centerDepth, centerWorld, V);

    // Build camera-aligned tangent basis & pixel scale in a single unproject pair (eliminates redundant unproject).
    float3 dxWorld = unproject(frame, (float2(p) + float2(1.5, 0.5)) * invSize, centerDepth) - centerWorld;
    float dxLen = max(length(dxWorld), 1e-4);
    float3 camRight = dxWorld / dxLen;
    float3 camDown = normalize(unproject(frame, (float2(p) + float2(0.5, 1.5)) * invSize, centerDepth) - centerWorld);

    // Project world-space AO radius (~1.45m) into screen pixels, scaling cleanly with render resolution.
    float resScale = size.y / 1080.0;
    float pxPerMeter = rcp(dxLen);
    float worldRadius = 1.45;
    float screenRadius = clamp(worldRadius * pxPerMeter, 8.0 * resScale, 88.0 * resScale);
    float invRadiusSq = 1.0 / (worldRadius * worldRadius);

    float noise = interleavedGradientNoise(float2(p));
    float stepJitter = frac(noise * 7.31 + 0.37);

    // Distance-adaptive horizon sampling: full 4x5 close-up fidelity, 3x4 at mid/far distances (~35% faster).
    int sliceCount = screenRadius > (26.0 * resScale) ? 4 : 3;
    int stepsPerSide = screenRadius > (26.0 * resScale) ? 5 : 4;

    float visibilitySum = 0.0;
    float3 bentNormalSum = float3(0, 0, 0);

    [loop] for (int slice = 0; slice < sliceCount; ++slice)
    {
        float phi = (pi / float(sliceCount)) * (float(slice) + noise);
        float2 omega = float2(cos(phi), sin(phi));
        float3 sliceDirW = normalize(camRight * omega.x + camDown * omega.y);

        // Slice plane normal and projected surface normal.
        float3 planeNormal = normalize(cross(sliceDirW, V));
        float3 orthoDir = sliceDirW - V * dot(sliceDirW, V);
        float orthoLen = max(length(orthoDir), 1e-5);
        orthoDir /= orthoLen;

        float3 projN = N - planeNormal * dot(N, planeNormal);
        float projNLen = max(length(projN), 1e-5);
        float cosN = clamp(dot(projN, V) / projNLen, -1.0, 1.0);
        float sgnN = dot(orthoDir, projN) >= 0.0 ? 1.0 : -1.0;
        float nAngle = sgnN * acos(cosN);

        float maxCos[2] = { -1.0, -1.0 };

        [unroll] for (int side = 0; side < 2; ++side)
        {
            float dirSign = side == 0 ? -1.0 : 1.0;
            [loop] for (int stepIdx = 0; stepIdx < stepsPerSide; ++stepIdx)
            {
                float fracStep = (float(stepIdx) + 0.35 + 0.65 * stepJitter) / float(stepsPerSide);
                // Quadratic distribution concentrates samples near contact surfaces.
                float rPx = max(1.5, fracStep * fracStep * screenRadius);
                int2 samplePx = p + int2(round(omega * dirSign * rPx));
                if (any(samplePx < 0) || any(samplePx > maxCoord)) continue;

                float sampleDepth = sampledImages[push.depth_image].Load(int3(samplePx, 0)).x;
                if (sampleDepth <= 1e-6) continue;

                float3 sampleWorld = reconstructWorld(samplePx, invSize, sampleDepth);
                float3 delta = sampleWorld - centerWorld;
                float distSq = dot(delta, delta);
                if (distSq < 1e-6) continue;

                float invDist = rsqrt(distSq);
                float horizonCos = dot(delta * invDist, V);

                // Smooth distance falloff prevents foreground objects from casting dark halos on distant walls.
                float falloff = saturate((distSq * invRadiusSq - 0.35) / 0.65);
                horizonCos = lerp(horizonCos, -1.0, falloff);
                maxCos[side] = max(maxCos[side], horizonCos);
            }
        }

        float h0 = nAngle + clamp(-acos(clamp(maxCos[0], -1.0, 1.0)) - nAngle, -0.5 * pi, 0.5 * pi);
        float h1 = nAngle + clamp( acos(clamp(maxCos[1], -1.0, 1.0)) - nAngle, -0.5 * pi, 0.5 * pi);

        float vis0 = (cosN + 2.0 * h0 * sin(nAngle) - cos(2.0 * h0 - nAngle)) * 0.25;
        float vis1 = (cosN + 2.0 * h1 * sin(nAngle) - cos(2.0 * h1 - nAngle)) * 0.25;
        visibilitySum += projNLen * max(vis0 + vis1, 0.0);

        // Average unoccluded direction in the slice plane -> world-space bent normal.
        float midAngle = 0.5 * (h0 + h1);
        float3 sliceBent = V * cos(midAngle) + orthoDir * sin(midAngle);
        bentNormalSum += sliceBent * projNLen;
    }

    float visibility = saturate(visibilitySum / float(sliceCount));
    float bentLen = length(bentNormalSum);
    float3 bentNormal = bentLen > 1e-4 ? (bentNormalSum / bentLen) : N;

    float contactShadow = computeContactShadow(centerWorld, N, frame->sun, size, maxCoord, noise);
    gtaoOutput[push.destination_image][p] = float4(octEncode(bentNormal), visibility, contactShadow);
}

// Strict 3x3 Plane-to-Plane Distance + Normal Edge-Stopping spatial filter:
// removes slice jitter while preserving razor-sharp corners, moldings, and curtain folds.
[shader("compute")]
[numthreads(8, 8, 1)]
void gtaoFilterCompute(uint3 id : SV_DispatchThreadID)
{
    uint2 uSize = uint2(push.size.width, push.size.height);
    if (any(id.xy >= uSize)) return;

    int2 p = int2(id.xy);
    int2 maxCoord = int2(uSize) - 1;
    float2 invSize = 1.0 / float2(uSize);
    float centerDepth = loadDepth(p, maxCoord);
    if (centerDepth <= 1e-6)
    {
        gtaoOutput[push.destination_image][p] = float4(0, 0, 1, 1);
        return;
    }

    LightingFrame* frame = push.frame;
    float3 centerWorld = reconstructWorld(p, invSize, centerDepth);
    float3 viewVec = frame->eye - centerWorld;
    float viewDist = max(length(viewVec), 1e-4);
    float3 V = frame->orthographic != 0 ? -frame->view_direction : (viewVec / viewDist);
    float3 centerN = reconstructNormal(p, maxCoord, invSize, centerDepth, centerWorld, V);

    float4 centerVal = sampledImages[push.source_image].Load(int3(p, 0));
    float3 bentAcc = float3(0, 0, 0);
    float visAcc = 0.0;
    float shadowAcc = 0.0;
    float weightSum = 0.0;

    // Strict plane-to-plane tolerance (1.2% of view distance, floor 1.5cm) prevents cross-edge bleed.
    float planeEps = max(viewDist * 0.012, 0.015);

    [unroll] for (int dy = -1; dy <= 1; ++dy)
    {
        [unroll] for (int dx = -1; dx <= 1; ++dx)
        {
            int2 sp = clamp(p + int2(dx, dy), int2(0, 0), maxCoord);
            float sd = sampledImages[push.depth_image].Load(int3(sp, 0)).x;
            if (sd <= 1e-6) continue;

            float3 sampleWorld = reconstructWorld(sp, invSize, sd);
            float3 sampleN = reconstructNormal(sp, maxCoord, invSize, sd, sampleWorld, V);

            float planeDist = abs(dot(sampleWorld - centerWorld, centerN));
            float wPlane = exp(-(planeDist / planeEps) * (planeDist / planeEps));
            float wNormal = pow(saturate(dot(centerN, sampleN)), 16.0);
            float wSpatial = exp(-0.45 * float(dx * dx + dy * dy));
            float w = wSpatial * wPlane * wNormal;

            float4 sv = sampledImages[push.source_image].Load(int3(sp, 0));
            bentAcc += octDecode(sv.xy) * w;
            visAcc += sv.z * w;
            shadowAcc += sv.w * w;
            weightSum += w;
        }
    }

    float3 filteredBent = length(bentAcc) > 1e-4 ? normalize(bentAcc) : octDecode(centerVal.xy);
    float filteredVis = weightSum > 1e-4 ? saturate(visAcc / weightSum) : centerVal.z;
    float filteredShadow = weightSum > 1e-4 ? saturate(shadowAcc / weightSum) : centerVal.w;

    gtaoOutput[push.destination_image][p] = float4(octEncode(filteredBent), filteredVis, filteredShadow);
}
