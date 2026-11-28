#include "gpu_types.slang"
#include "resource.slang"
#include "sky_common.slang"

[[vk::binding(1, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> giOutput[];
[[vk::push_constant]] ConstantBuffer<GiPush> push;

static const uint gridX = 128;
static const uint gridY = 64;
static const uint gridZ = 128;
static const uint totalVoxels = gridX * gridY * gridZ;
static const uint mip1X = 64;
static const uint mip1Y = 32;
static const uint mip1Z = 64;
static const float pi = 3.14159265358979323846;

uint voxelIndex0(uint3 p)
{
    return (p.y * gridZ + p.z) * gridX + p.x;
}

uint voxelIndex1(uint3 p)
{
    return (p.y * mip1Z + p.z) * mip1X + p.x;
}

float3 loadVec3(float* data, uint index)
{
    return float3(data[index * 3], data[index * 3 + 1], data[index * 3 + 2]);
}

float3 octDecodeGi(float2 e)
{
    float3 v = float3(e.x, e.y, 1 - abs(e.x) - abs(e.y));
    if (v.z < 0)
    {
        float2 s = float2(v.x >= 0 ? 1 : -1, v.y >= 0 ? 1 : -1);
        v.xy = (1 - abs(v.yx)) * s;
    }
    return normalize(v);
}

void splatVoxel(float3 worldPos, float3 albedo)
{
    float3 rel = (worldPos - push.grid_origin) / push.voxel_size;
    int3 coord = int3(floor(rel));
    if (any(coord < 0) || coord.x >= int(gridX) || coord.y >= int(gridY) || coord.z >= int(gridZ))
        return;
    uint base = voxelIndex0(uint3(coord)) * 4;
    uint3 rgb = uint3(saturate(albedo) * 255.0 + 0.5);
    InterlockedAdd(push.albedo_accum[base + 0], rgb.x);
    InterlockedAdd(push.albedo_accum[base + 1], rgb.y);
    InterlockedAdd(push.albedo_accum[base + 2], rgb.z);
    InterlockedAdd(push.albedo_accum[base + 3], 1);
}

[shader("compute")]
[numthreads(256, 1, 1)]
void giClear(uint3 id : SV_DispatchThreadID)
{
    uint idx = id.x;
    if (idx >= totalVoxels) return;
    uint base = idx * 4;
    push.albedo_accum[base + 0] = 0;
    push.albedo_accum[base + 1] = 0;
    push.albedo_accum[base + 2] = 0;
    push.albedo_accum[base + 3] = 0;
    push.voxel_mip0[idx] = float4(0, 0, 0, 0);
}

[shader("compute")]
[numthreads(64, 1, 1)]
void giVoxelize(uint3 id : SV_DispatchThreadID)
{
    if (id.x >= push.tri_count) return;
    SceneStreams s = *push.streams;
    Placement inst = s.placements[push.instance_id];
    Surface surf = s.surfaces[push.material_id];
    if (surf.alpha == 2) return;

    uint triBase = push.first_index + id.x * 3;
    uint i0 = push.indices[triBase + 0] + push.vertex_base;
    uint i1 = push.indices[triBase + 1] + push.vertex_base;
    uint i2 = push.indices[triBase + 2] + push.vertex_base;

    float3 p0 = applyMatrix(inst.world, float4(loadVec3(s.positions, i0), 1)).xyz;
    float3 p1 = applyMatrix(inst.world, float4(loadVec3(s.positions, i1), 1)).xyz;
    float3 p2 = applyMatrix(inst.world, float4(loadVec3(s.positions, i2), 1)).xyz;

    float2 uvAvg = (s.uv0[i0] + s.uv0[i1] + s.uv0[i2]) / 3.0;
    float3 albedo = surf.base.rgb * ((s.colors[i0].rgb + s.colors[i1].rgb + s.colors[i2].rgb) / 3.0);
    if (surf.base_map.image != 0xffffffff)
    {
        float2 src = surf.base_map.uv_set == 0 ? uvAvg : ((s.uv1[i0] + s.uv1[i1] + s.uv1[i2]) / 3.0);
        float2 coord = surf.base_map.uv_linear.xy * src.x + surf.base_map.uv_linear.zw * src.y + surf.base_map.uv_offset;
        float4 tex = sampledImages[NonUniformResourceIndex(surf.base_map.image)].SampleLevel(
            globalSamplers[NonUniformResourceIndex(surf.base_map.sampler_index)], coord, 4.0);
        if (surf.alpha == 1 && tex.a * surf.base.a < surf.cutoff) return;
        albedo *= tex.rgb;
    }

    // Watertight barycentric triangle rasterization into the voxel grid:
    // tiny triangles take the 1-splat fast path; large architectural walls/ceilings/floors
    // subdivide adaptively so indoor roofs and walls never leak sky rays.
    float maxEdge = max(length(p1 - p0), max(length(p2 - p1), length(p0 - p2)));
    int steps = clamp(int(ceil(maxEdge / (push.voxel_size * 0.65))), 1, 20);
    if (steps == 1)
    {
        splatVoxel((p0 + p1 + p2) / 3.0, albedo);
    }
    else
    {
        float invS = 1.0 / float(steps);
        [loop] for (int i = 0; i <= steps; ++i)
        {
            [loop] for (int j = 0; j <= steps - i; ++j)
            {
                float u = float(i) * invS;
                float v = float(j) * invS;
                float w = 1.0 - u - v;
                splatVoxel(p0 * w + p1 * u + p2 * v, albedo);
            }
        }
    }
}

bool isOccupied0(int3 c)
{
    if (any(c < 0) || c.x >= int(gridX) || c.y >= int(gridY) || c.z >= int(gridZ)) return false;
    return push.albedo_accum[voxelIndex0(uint3(c)) * 4 + 3] > 0;
}

bool traceVoxelShadow(float3 originCell, float3 dir, int maxSteps)
{
    [loop] for (int step = 1; step <= maxSteps; ++step)
    {
        float3 pos = originCell + dir * (float(step) * 0.9);
        int3 c = int3(floor(pos));
        if (any(c < 0) || c.x >= int(gridX) || c.y >= int(gridY) || c.z >= int(gridZ))
            return true; // Escaped grid -> sees sun/sky!
        if (push.albedo_accum[voxelIndex0(uint3(c)) * 4 + 3] > 0)
            return false; // Occluded!
    }
    return true;
}

[shader("compute")]
[numthreads(4, 4, 4)]
void giRelight(uint3 id : SV_DispatchThreadID)
{
    if (id.x >= gridX || id.y >= gridY || id.z >= gridZ) return;
    uint idx = voxelIndex0(id);
    uint base = idx * 4;
    uint count = push.albedo_accum[base + 3];
    if (count == 0)
    {
        push.voxel_mip0[idx] = float4(0, 0, 0, 0);
        return;
    }

    float inv = 1.0 / (float(count) * 255.0);
    float3 albedo = float3(
        float(push.albedo_accum[base + 0]) * inv,
        float(push.albedo_accum[base + 1]) * inv,
        float(push.albedo_accum[base + 2]) * inv
    );

    LightingFrame* frame = push.frame;
    float4* env = frame->environment;
    float3 cellCenter = float3(id) + 0.5;

    // Direct sun visibility inside the voxel grid (with small offset along sun).
    float sunVis = 0.0;
    if (frame->sun.y > 0.01)
    {
        // Test slight offsets to soften self-occlusion on sunlit walls/floors.
        sunVis = traceVoxelShadow(cellCenter + frame->sun * 1.15, frame->sun, 80) ? 1.0 : 0.0;
    }

    // Approximate sky visibility for secondary bounce on shadowed voxels.
    const float3 skyDirs[5] = {
        float3(0.0, 1.0, 0.0),
        float3(0.55, 0.835, 0.0),
        float3(-0.55, 0.835, 0.0),
        float3(0.0, 0.835, 0.55),
        float3(0.0, 0.835, -0.55),
    };
    float skyOpen = 0.0;
    [unroll] for (int k = 0; k < 5; ++k)
    {
        if (traceVoxelShadow(cellCenter + skyDirs[k] * 1.15, skyDirs[k], 48))
            skyOpen += 0.2;
    }

    // env[9].rgb is direct sun irradiance E; sampleDiffuse already returns E_sky / pi.
    float3 sunRadiance = env[9].rgb * sunVis * (0.65 / pi);
    float3 skyRadiance = sampleDiffuse(env, float3(0, 1, 0)) * hdrUnit * skyOpen;
    // Radiance leaving the voxel surface (Lambertian L = albedo * E / pi, with gentle multi-bounce boost).
    // Multi-bounce geometric series boost (~1/(1-0.4)) for rich stone & fabric color bleed.
    float3 leavingRadiance = albedo * (sunRadiance + skyRadiance) * 1.65;
    push.voxel_mip0[idx] = float4(min(leavingRadiance / hdrUnit, 65000.0), 1.0);
}

[shader("compute")]
[numthreads(4, 4, 4)]
void giBuildMip(uint3 id : SV_DispatchThreadID)
{
    if (id.x >= mip1X || id.y >= mip1Y || id.z >= mip1Z) return;
    uint3 base = id * 2;
    float3 radSum = float3(0, 0, 0);
    float occSum = 0.0;
    [unroll] for (uint dy = 0; dy < 2; ++dy)
        [unroll] for (uint dz = 0; dz < 2; ++dz)
            [unroll] for (uint dx = 0; dx < 2; ++dx)
            {
                float4 v = push.voxel_mip0[voxelIndex0(base + uint3(dx, dy, dz))];
                radSum += v.rgb * v.w;
                occSum += v.w;
            }
    float3 avgRad = occSum > 0.0 ? (radSum / occSum) : float3(0, 0, 0);
    push.voxel_mip1[voxelIndex1(id)] = float4(avgRad, occSum * 0.125);
}

float interleavedNoise(float2 pos)
{
    return frac(52.9829189 * frac(dot(pos, float2(0.06711056, 0.00583715))));
}

float3 reconstructWorldHalf(int2 fullPx, float2 invFullSize, float depth)
{
    float2 uv = (float2(fullPx) + 0.5) * invFullSize;
    return unproject(push.frame, uv, depth);
}

float3 reconstructNormalHalf(int2 p, int2 maxCoord, float2 invSize, float centerDepth, float3 centerWorld, float3 viewDir)
{
    int2 pL = clamp(p + int2(-1, 0), int2(0, 0), maxCoord);
    int2 pR = clamp(p + int2(1, 0), int2(0, 0), maxCoord);
    int2 pU = clamp(p + int2(0, -1), int2(0, 0), maxCoord);
    int2 pD = clamp(p + int2(0, 1), int2(0, 0), maxCoord);
    float dL = sampledImages[push.depth_image].Load(int3(pL, 0)).x;
    float dR = sampledImages[push.depth_image].Load(int3(pR, 0)).x;
    float dU = sampledImages[push.depth_image].Load(int3(pU, 0)).x;
    float dD = sampledImages[push.depth_image].Load(int3(pD, 0)).x;

    int2 hOff = abs(dL - centerDepth) < abs(dR - centerDepth) ? int2(-1, 0) : int2(1, 0);
    int2 vOff = abs(dU - centerDepth) < abs(dD - centerDepth) ? int2(0, -1) : int2(0, 1);
    float dH = hOff.x < 0 ? dL : dR;
    float dV = vOff.y < 0 ? dU : dD;
    if (dH <= 1e-6 || dV <= 1e-6) return viewDir;
    float3 pH = reconstructWorldHalf(clamp(p + hOff, int2(0, 0), maxCoord), invSize, dH);
    float3 pV = reconstructWorldHalf(clamp(p + vOff, int2(0, 0), maxCoord), invSize, dV);
    float3 n = cross((pH - centerWorld) * float(hOff.x), (pV - centerWorld) * float(vOff.y));
    float l2 = dot(n, n);
    if (l2 < 1e-12) return viewDir;
    n *= rsqrt(l2);
    if (dot(n, viewDir) < 0) n = -n;
    return n;
}

float4 sampleVoxelMip0(float3 cellPos)
{
    int3 c = int3(floor(cellPos));
    if (any(c < 0) || c.x >= int(gridX) || c.y >= int(gridY) || c.z >= int(gridZ))
        return float4(0, 0, 0, -1.0); // Out of bounds sentinel
    return push.voxel_mip0[voxelIndex0(uint3(c))];
}

float4 sampleVoxelMip1(float3 cellPos)
{
    int3 c = int3(floor(cellPos * 0.5));
    if (any(c < 0) || c.x >= int(mip1X) || c.y >= int(mip1Y) || c.z >= int(mip1Z))
        return float4(0, 0, 0, -1.0);
    return push.voxel_mip1[voxelIndex1(uint3(c))];
}

// Per-frame half-resolution world-space voxel cone/ray GI + true sky visibility.
[shader("compute")]
[numthreads(8, 8, 1)]
void giTrace(uint3 id : SV_DispatchThreadID)
{
    uint2 halfSize = uint2(push.half_size.width, push.half_size.height);
    if (any(id.xy >= halfSize)) return;

    int2 fullSize = int2(push.full_size.width, push.full_size.height);
    int2 maxFull = fullSize - 1;
    int2 fullPx = min(int2(id.xy) * 2, maxFull);
    float2 invFull = 1.0 / float2(fullSize);

    float depth = sampledImages[push.depth_image].Load(int3(fullPx, 0)).x;
    if (depth <= 1e-6)
    {
        giOutput[push.destination_image][int2(id.xy)] = float4(0, 0, 0, 1);
        return;
    }

    LightingFrame* frame = push.frame;
    float4* env = frame->environment;
    float3 worldPos = reconstructWorldHalf(fullPx, invFull, depth);
    float3 V = frame->orthographic != 0 ? -frame->view_direction : normalize(frame->eye - worldPos);
    float3 N = reconstructNormalHalf(fullPx, maxFull, invFull, depth, worldPos, V);

    // Build tangent basis around surface normal.
    float3 up = abs(N.y) < 0.99 ? float3(0, 1, 0) : float3(1, 0, 0);
    float3 T = normalize(cross(up, N));
    float3 B = cross(N, T);

    float3 originCell = (worldPos + N * (push.voxel_size * 0.95) - push.grid_origin) / push.voxel_size;
    float noise = interleavedNoise(float2(id.xy));

    const int rayCount = 12;
    float3 irrAccum = float3(0, 0, 0);
    float skyVisAccum = 0.0;

    [unroll] for (int r = 0; r < rayCount; ++r)
    {
        // Stratified cosine-weighted hemisphere sampling.
        float u1 = (float(r) + frac(noise + float(r) * 0.6180339887)) / float(rayCount);
        float u2 = frac(noise * 3.17 + float(r) * 0.7548776662);
        float sinTheta = sqrt(saturate(u1));
        float cosTheta = sqrt(saturate(1.0 - u1));
        float phi = 2.0 * pi * u2;
        float3 dir = normalize(T * (cos(phi) * sinTheta) + B * (sin(phi) * sinTheta) + N * cosTheta);

        float3 rayRad = float3(0, 0, 0);
        float transmittance = 1.0;
        bool escaped = false;

        // Near field: fine mip0 march (10 steps = ~8.5 voxels = ~2.1m).
        [unroll] for (int s0 = 1; s0 <= 10; ++s0)
        {
            float dist = (float(s0) + 0.5 * u2) * 0.85;
            float4 v = sampleVoxelMip0(originCell + dir * dist);
            if (v.w < 0.0) { escaped = true; break; }
            if (v.w > 0.01)
            {
                rayRad += transmittance * v.rgb * hdrUnit;
                transmittance = 0.0;
                break;
            }
        }

        // Far field: coarse mip1 cone march (16 steps = covers ~30+ meters across courtyard).
        if (!escaped && transmittance > 0.05)
        {
            [unroll] for (int s1 = 0; s1 < 16; ++s1)
            {
                float dist = 9.0 + (float(s1) + 0.5) * 1.85;
                float4 v = sampleVoxelMip1(originCell + dir * dist);
                if (v.w < 0.0) { escaped = true; break; }
                if (v.w > 0.01)
                {
                    float alpha = saturate(v.w * 1.45);
                    rayRad += transmittance * alpha * v.rgb * hdrUnit;
                    transmittance *= (1.0 - alpha);
                    if (transmittance < 0.05) break;
                }
            }
        }

        // Remaining unoccluded transmittance sees the true physical sky!
        if (transmittance > 0.01)
        {
            skyVisAccum += transmittance;
            rayRad += transmittance * sampleDiffuse(env, dir) * hdrUnit;
        }
        irrAccum += rayRad;
    }

    float invRays = 1.0 / float(rayCount);
    float3 finalIrr = irrAccum * invRays;
    float finalSkyVis = saturate(skyVisAccum * invRays);
    giOutput[push.destination_image][int2(id.xy)] = float4(min(finalIrr / hdrUnit, 65000.0), finalSkyVis);
}

// Depth-aware bilateral upsample & spatial denoise (half-res -> full-res).
[shader("compute")]
[numthreads(8, 8, 1)]
void giUpsample(uint3 id : SV_DispatchThreadID)
{
    uint2 fullSize = uint2(push.full_size.width, push.full_size.height);
    if (any(id.xy >= fullSize)) return;

    int2 p = int2(id.xy);
    int2 maxFull = int2(fullSize) - 1;
    int2 maxHalf = int2(push.half_size.width, push.half_size.height) - 1;

    float centerDepth = sampledImages[push.depth_image].Load(int3(p, 0)).x;
    if (centerDepth <= 1e-6)
    {
        giOutput[push.destination_image][p] = float4(0, 0, 0, 1);
        return;
    }

    int2 baseHalf = p / 2;
    float depthEps = max(centerDepth * 0.05, 1e-5);

    float4 acc = float4(0, 0, 0, 0);
    float wSum = 0.0;

    [unroll] for (int dy = -2; dy <= 2; ++dy)
    {
        [unroll] for (int dx = -2; dx <= 2; ++dx)
        {
            int2 hp = clamp(baseHalf + int2(dx, dy), int2(0, 0), maxHalf);
            int2 fp = min(hp * 2, maxFull);
            float sd = sampledImages[push.depth_image].Load(int3(fp, 0)).x;
            if (sd <= 1e-6) continue;

            float dDiff = abs(sd - centerDepth) / depthEps;
            float spatialW = exp(-0.28 * float(dx * dx + dy * dy));
            float depthW = exp(-dDiff * dDiff);
            float w = spatialW * depthW;

            float4 sv = sampledImages[push.source_image].Load(int3(hp, 0));
            acc += sv * w;
            wSum += w;
        }
    }

    float4 result = wSum > 1e-4 ? (acc / wSum) : sampledImages[push.source_image].Load(int3(clamp(baseHalf, int2(0, 0), maxHalf), 0));
    giOutput[push.destination_image][p] = float4(max(result.rgb, 0.0), saturate(result.a));
}
