#include "gpu_types.slang"
#include "resource.slang"
#include "sky_common.slang"

[[vk::binding(1, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> giOutput[];
[[vk::push_constant]] ConstantBuffer<GiPush> push;

// Keep the logical dimensions and buffer sizes synchronized with scene/gi.zig.
// Geometry splats into integer accumulators. Relight writes FP32 radiance,
// and the next dispatch builds the opacity-weighted coarse level. Tracing
// relies on both levels being complete and on the zero voxel at each end.
// Do not fold the geometry and light lifetimes together: a sun change
// requires new radiance but does not invalidate the geometry accumulators.
static const uint gridX = 128;
static const uint gridY = 64;
static const uint gridZ = 128;
static const uint totalVoxels = gridX * gridY * gridZ;
static const uint mip1X = 64;
static const uint mip1Y = 32;
static const uint mip1Z = 64;
static const uint totalMip1 = mip1X * mip1Y * mip1Z;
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

void splatVoxel(float3 worldPos, float3 albedo, bool writeAlbedo, float3 emissiveFlux, float emissiveAreaFrac, bool writeEmissive)
{
    float3 rel = (worldPos - push.grid_origin) / push.voxel_size;
    int3 coord = int3(floor(rel));
    if (any(coord < 0) || coord.x >= int(gridX) || coord.y >= int(gridY) || coord.z >= int(gridZ))
        return;
    uint base = voxelIndex0(uint3(coord)) * 4;
    if (writeAlbedo)
    {
        uint3 rgb = uint3(saturate(albedo) * 255.0 + 0.5);
        InterlockedAdd(push.albedo_accum[base + 0], rgb.x);
        InterlockedAdd(push.albedo_accum[base + 1], rgb.y);
        InterlockedAdd(push.albedo_accum[base + 2], rgb.z);
        InterlockedAdd(push.albedo_accum[base + 3], 1);
    }
    if (writeEmissive)
    {
        uint3 ergb = uint3(clamp(emissiveFlux, 0.0, 4.0) * 4096.0 + 0.5);
        uint earea = uint(clamp(emissiveAreaFrac, 0.0, 4.0) * 4096.0 + 0.5);
        InterlockedAdd(push.emissive_accum[base + 0], ergb.x);
        InterlockedAdd(push.emissive_accum[base + 1], ergb.y);
        InterlockedAdd(push.emissive_accum[base + 2], ergb.z);
        InterlockedAdd(push.emissive_accum[base + 3], earea);
    }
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
    push.emissive_accum[base + 0] = 0;
    push.emissive_accum[base + 1] = 0;
    push.emissive_accum[base + 2] = 0;
    push.emissive_accum[base + 3] = 0;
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
    // Only solid opaque architecture (alpha == 0) writes opaque voxel occluders; thin alpha-cutout
    // foliage/ivy sheets would otherwise form 0.5m solid dark voxel shells that blacken walls behind them.
    bool writeAlbedo = surf.alpha == 0 && surf.transmission == 0.0;

    uint triBase = push.first_index + id.x * 3;
    uint i0 = push.indices[triBase + 0] + push.vertex_base;
    uint i1 = push.indices[triBase + 1] + push.vertex_base;
    uint i2 = push.indices[triBase + 2] + push.vertex_base;

    float2 uv0Avg = (s.uv0[i0] + s.uv0[i1] + s.uv0[i2]) / 3.0;
    float2 uv1Avg = (s.uv1[i0] + s.uv1[i1] + s.uv1[i2]) / 3.0;
    float3 emissive = surf.emission;
    if (surf.emission_map.image != 0xffffffff)
    {
        float2 esrc = surf.emission_map.uv_set == 0 ? uv0Avg : uv1Avg;
        float2 ecoord = surf.emission_map.uv_linear.xy * esrc.x + surf.emission_map.uv_linear.zw * esrc.y + surf.emission_map.uv_offset;
        emissive *= sampledImages[NonUniformResourceIndex(surf.emission_map.image)].SampleLevel(
            globalSamplers[NonUniformResourceIndex(surf.emission_map.sampler_index)], ecoord, 3.0).rgb;
    }
    bool writeEmissive = max(emissive.r, max(emissive.g, emissive.b)) > 1e-3;
    if (!writeAlbedo && !writeEmissive) return;

    float3 p0 = applyMatrix(inst.world, float4(loadVec3(s.positions, i0), 1)).xyz;
    float3 p1 = applyMatrix(inst.world, float4(loadVec3(s.positions, i1), 1)).xyz;
    float3 p2 = applyMatrix(inst.world, float4(loadVec3(s.positions, i2), 1)).xyz;

    float3 albedo = surf.base.rgb * ((s.colors[i0].rgb + s.colors[i1].rgb + s.colors[i2].rgb) / 3.0);
    if ((writeAlbedo || (surf.alpha == 1 && writeEmissive)) && surf.base_map.image != 0xffffffff)
    {
        float2 src = surf.base_map.uv_set == 0 ? uv0Avg : uv1Avg;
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
    // Weight emissive splats by true physical emitting area relative to voxel face area so tiny
    // 3cm string-light bulbs never paint 0.5m voxels neon while large fixtures cast proportional bounce.
    float triArea = 0.5 * length(cross(p1 - p0, p2 - p0));
    float splatCount = steps == 1 ? 1.0 : float(((steps + 1) * (steps + 2)) / 2);
    float areaFrac = (triArea / splatCount) / max(push.voxel_size * push.voxel_size, 1e-4);
    float3 emissiveFlux = emissive * areaFrac;
    if (steps == 1)
    {
        splatVoxel((p0 + p1 + p2) / 3.0, albedo, writeAlbedo, emissiveFlux, areaFrac, writeEmissive);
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
                splatVoxel(p0 * w + p1 * u + p2 * v, albedo, writeAlbedo, emissiveFlux, areaFrac, writeEmissive);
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
    // Each radiance buffer ends with one immutable zero voxel. Initialize it
    // even when cell zero is empty. The render-graph write-to-read barrier
    // makes this store visible before any cone can select the border voxel.
    if (idx == 0) push.voxel_mip0[totalVoxels] = float4(0, 0, 0, 0);
    uint base = idx * 4;
    uint count = push.albedo_accum[base + 3];
    uint ecount = push.emissive_accum[base + 3];
    if (count == 0 && ecount == 0)
    {
        push.voxel_mip0[idx] = float4(0, 0, 0, 0);
        return;
    }

    float3 leavingRadiance = float3(0, 0, 0);
    if (count > 0)
    {
        float inv = 1.0 / (float(count) * 255.0);
        float3 albedo = float3(
            float(push.albedo_accum[base + 0]) * inv,
            float(push.albedo_accum[base + 1]) * inv,
            float(push.albedo_accum[base + 2]) * inv
        );

        LightingFrame* frame = push.frame;
        float4* env = frame->environment;
        float3 cellCenter = float3(id) + 0.5;

        // Direct sun visibility inside the voxel grid (0.85 voxel offset avoids skipping thin 1-voxel walls).
        float sunVis = 0.0;
        if (frame->sun.y > 0.01)
        {
            sunVis = traceVoxelShadow(cellCenter + frame->sun * 0.85, frame->sun, 80) ? 1.0 : 0.0;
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

        // Strictly energy-conserving Lambertian outgoing radiance:
        // env[9].rgb is direct solar irradiance E_sun; hemisphere-averaged cos(theta) = 0.5, divided by pi.
        // sampleDiffuse already returns E_sky / pi. No artificial boost > 1.0.
        float3 sunRadiance = env[9].rgb * sunVis * (0.5 / pi);
        float3 skyRadiance = sampleDiffuse(env, float3(0, 1, 0)) * hdrUnit * skyOpen;
        leavingRadiance = albedo * (sunRadiance + skyRadiance);
    }

    float occAlpha = count > 0 ? 1.0 : 0.0;
    if (ecount > 0)
    {
        // Area-normalized emissive flux (triArea / voxelArea): tiny 3cm string bulbs contribute
        // ~1% (eliminating neon stains), while large lamps/sconces cast proportional warm local bounce.
        float3 eFlux = min(float3(
            float(push.emissive_accum[base + 0]),
            float(push.emissive_accum[base + 1]),
            float(push.emissive_accum[base + 2])
        ) / 4096.0, float3(1.5));
        float eArea = saturate(float(ecount) / 4096.0);
        float eLuma = dot(eFlux, float3(0.2126, 0.7152, 0.0722));
        float3 warmFlux = lerp(eFlux, float3(1.0, 0.80, 0.55) * eLuma, 0.35);
        leavingRadiance += warmFlux * (hdrUnit * 6.0);
        occAlpha = max(occAlpha, eArea);
    }

    push.voxel_mip0[idx] = float4(min(leavingRadiance / hdrUnit, 65000.0), occAlpha);
}

[shader("compute")]
[numthreads(4, 4, 4)]
void giBuildMip(uint3 id : SV_DispatchThreadID)
{
    if (id.x >= mip1X || id.y >= mip1Y || id.z >= mip1Z) return;
    uint idx = voxelIndex1(id);
    if (idx == 0) push.voxel_mip1[totalMip1] = float4(0, 0, 0, 0);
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
    push.voxel_mip1[idx] = float4(avgRad, occSum * 0.125);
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

float3 loadSmoothNormalFull(int2 p, int2 maxCoord, float3 fallback)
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

float4 sampleVoxelTrilinear(float4* mip, uint3 dims, float3 p)
{
    // Positions use a half-cell shift to sample the original voxel centers.
    // At a face, edge or corner, each outside tap individually contributes
    // zero. Clamping the coordinates would replicate irradiance at the edge
    // and overestimate occlusion near the border instead.
    int3 base = int3(floor(p));
    float3 f = frac(p);

    // An unsigned comparison rejects negative and high coordinates in one
    // operation. The flat index may wrap when base is negative, but adding
    // the corner stride yields the correct flat index for every valid tap.
    // Select the index before dereferencing. A select after a raw buffer
    // load would still issue an invalid physical-address access.
    bool3 lo = uint3(base) < dims;
    bool3 hi = uint3(base + 1) < dims;
    uint z = dims.x;
    uint y = dims.x * dims.z;
    uint border = y * dims.y;
    uint index = uint(base.x) + uint(base.z) * z + uint(base.y) * y;
    float4 c000 = mip[lo.x && lo.y && lo.z ? index : border];
    float4 c100 = mip[hi.x && lo.y && lo.z ? index + 1 : border];
    float4 c010 = mip[lo.x && hi.y && lo.z ? index + y : border];
    float4 c110 = mip[hi.x && hi.y && lo.z ? index + y + 1 : border];
    float4 c001 = mip[lo.x && lo.y && hi.z ? index + z : border];
    float4 c101 = mip[hi.x && lo.y && hi.z ? index + z + 1 : border];
    float4 c011 = mip[lo.x && hi.y && hi.z ? index + y + z : border];
    float4 c111 = mip[hi.x && hi.y && hi.z ? index + y + z + 1 : border];

    // Keep the original X, Y, Z interpolation order and FP32 values. The
    // sampling change is only about address calculation and divergence.
    float4 c00 = lerp(c000, c100, f.x);
    float4 c10 = lerp(c010, c110, f.x);
    float4 c01 = lerp(c001, c101, f.x);
    float4 c11 = lerp(c011, c111, f.x);
    float4 c0 = lerp(c00, c10, f.y);
    float4 c1 = lerp(c01, c11, f.y);
    return lerp(c0, c1, f.z);
}

bool inGrid(float3 cellPos)
{
    return all(cellPos >= 0.0) && cellPos.x < float(gridX) && cellPos.y < float(gridY) && cellPos.z < float(gridZ);
}

// Trace a single smooth diffuse voxel cone (Crassin et al. 2011).
void traceDiffuseCone(float3 originCell, float3 dir, float4* env, out float3 outRad, out float outSkyVis)
{
    float3 rad = float3(0, 0, 0);
    float occ = 0.0;

    // Keep all three cone loops rolled. Full unrolling cloned the trilinear
    // loads and the occupancy/exit logic for every distance and direction.
    // On RTX 2080 the rolled variant took about 2.66 ms vs 4.71 ms for this
    // pass at 1080p in Intel New Sponza. Recheck codegen and GPU timestamps
    // if changing these hints. Keep all sample positions and early-out limits.
    //
    // The samples are scheduled nearest to farthest. Each cone maintains its
    // own opacity, and changing the march order changes both sky visibility
    // and accumulated radiance even when the sampled voxels are identical.
    // 1) Near-field mip0 steps capture overhangs, archways, and nearby emissive fixtures without self-blackening.
    const float nearDists[3] = { 1.15, 2.25, 3.65 };
    [loop] for (int i = 0; i < 3; ++i)
    {
        float3 pos = originCell + dir * nearDists[i];
        if (!inGrid(pos)) break;
        float4 v = sampleVoxelTrilinear(push.voxel_mip0, uint3(gridX, gridY, gridZ), pos - 0.5);
        float a = saturate(v.w * 0.92);
        if (a > 0.001)
        {
            rad += (1.0 - occ) * v.rgb * hdrUnit * a;
            occ += (1.0 - occ) * a;
            if (occ > 0.95) break;
        }
    }

    // 2) Mid- and far-field mip1 steps (5 steps spanning 5.8..27 voxels for full 120+ FPS headroom).
    if (occ < 0.90)
    {
        const float farDists[5] = { 5.8, 9.2, 13.8, 19.6, 27.0 };
        [loop] for (int j = 0; j < 5; ++j)
        {
            float3 pos = originCell + dir * farDists[j];
            if (!inGrid(pos)) break;
            float4 v = sampleVoxelTrilinear(push.voxel_mip1, uint3(mip1X, mip1Y, mip1Z), pos * 0.5 - 0.5);
            float a = saturate(v.w * 1.48);
            if (a > 0.001)
            {
                rad += (1.0 - occ) * v.rgb * hdrUnit * a;
                occ += (1.0 - occ) * a;
                if (occ > 0.90) break;
            }
        }
    }

    float skyVis = saturate(1.0 - occ);
    if (skyVis > 0.005)
        rad += skyVis * sampleDiffuse(env, dir) * hdrUnit;

    outRad = rad;
    outSkyVis = skyVis;
}

// Per-frame half-resolution six-cone integration. Each dispatch invocation
// owns one output pixel and samples the full-resolution depth at its even
// coordinate. Keep that convention synchronized with the bilateral pass.
// Geometry at the last odd-size row/column is handled by the clamped map.
// Keep the 8x8 shape unless remeasured: 16x4 uses the same 64 lanes but
// increased RTX 2080 Sponza trace time from about 2.53 ms to 2.85 ms.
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
    float3 N = loadSmoothNormalFull(fullPx, maxFull, V);

    // Build tangent basis around surface normal.
    float3 up = abs(N.y) < 0.99 ? float3(0, 1, 0) : float3(1, 0, 0);
    float3 T = normalize(cross(up, N));
    float3 B = cross(N, T);

    // 0.95-voxel normal offset clears the surface's own voxel layer cleanly without black corner self-occlusion.
    float3 originCell = (worldPos + N * (push.voxel_size * 0.95) - push.grid_origin) / push.voxel_size;

    // 6-cone diffuse hemisphere integration (1 central cone + 5 ring cones at 60 deg).
    float3 irrAccum = float3(0, 0, 0);
    float skyVisAccum = 0.0;

    float3 cRad;
    float cSky;
    traceDiffuseCone(originCell, N, env, cRad, cSky);
    irrAccum += cRad * 0.25;
    skyVisAccum += cSky * 0.25;

    // The central cone contributes 0.25. The five ring cones contribute 0.15
    // each, so a fully visible hemisphere still has unit sky visibility.
    // Keep the ring loop rolled along with the distance loops above.
    // Ring axis angle: 60 deg from the surface normal.
    const float2 ringAngles[5] = {
        float2( 1.0000000,  0.0000000),
        float2( 0.3090170,  0.9510565),
        float2(-0.8090170,  0.5877853),
        float2(-0.8090170, -0.5877853),
        float2( 0.3090170, -0.9510565),
    };
    [loop] for (int k = 0; k < 5; ++k)
    {
        float3 dir = normalize(N * 0.5 + (T * ringAngles[k].x + B * ringAngles[k].y) * 0.8660254);
        traceDiffuseCone(originCell, dir, env, cRad, cSky);
        irrAccum += cRad * 0.15;
        skyVisAccum += cSky * 0.15;
    }

    // Natural multi-bounce ambient floor so deep arches and corners stay dark and readable without pitch-black soot.
    float3 deepFloor = sampleDiffuse(env, N) * hdrUnit * 0.025;
    float3 finalIrr = max(irrAccum, deepFloor);
    float finalSkyVis = saturate(skyVisAccum);
    giOutput[push.destination_image][int2(id.xy)] = float4(min(finalIrr / hdrUnit, 65000.0), finalSkyVis);
}

// Strict 3x3 Plane-to-Plane Distance + Normal Edge-Stopping bilateral upsample (half-res -> full-res).
[shader("compute")]
[numthreads(8, 8, 1)]
void giUpsample(uint3 id : SV_DispatchThreadID)
{
    uint2 fullSize = uint2(push.full_size.width, push.full_size.height);
    if (any(id.xy >= fullSize)) return;

    int2 p = int2(id.xy);
    int2 maxFull = int2(fullSize) - 1;
    int2 maxHalf = int2(push.half_size.width, push.half_size.height) - 1;
    float2 invFull = 1.0 / float2(fullSize);

    float centerDepth = sampledImages[push.depth_image].Load(int3(p, 0)).x;
    if (centerDepth <= 1e-6)
    {
        giOutput[push.destination_image][p] = float4(0, 0, 0, 1);
        return;
    }

    LightingFrame* frame = push.frame;
    float3 centerWorld = reconstructWorldHalf(p, invFull, centerDepth);
    float3 viewVec = frame->eye - centerWorld;
    float viewDist = max(length(viewVec), 1e-4);
    float3 V = frame->orthographic != 0 ? -frame->view_direction : (viewVec / viewDist);
    float3 centerN = loadSmoothNormalFull(p, maxFull, V);

    int2 baseHalf = p / 2;
    float planeEps = max(viewDist * 0.022, 0.03);

    float4 acc = float4(0, 0, 0, 0);
    float wSum = 0.0;

    [unroll] for (int dy = -1; dy <= 1; ++dy)
    {
        [unroll] for (int dx = -1; dx <= 1; ++dx)
        {
            int2 hp = clamp(baseHalf + int2(dx, dy), int2(0, 0), maxHalf);
            int2 fp = min(hp * 2, maxFull);
            float sd = sampledImages[push.depth_image].Load(int3(fp, 0)).x;
            if (sd <= 1e-6) continue;

            float3 sampleWorld = reconstructWorldHalf(fp, invFull, sd);
            float3 sampleN = loadSmoothNormalFull(fp, maxFull, V);

            float planeDist = abs(dot(sampleWorld - centerWorld, centerN));
            float wPlane = exp(-(planeDist / planeEps) * (planeDist / planeEps));
            float wNormal = pow(saturate(dot(centerN, sampleN)), 8.0);
            float wSpatial = exp(-0.40 * float(dx * dx + dy * dy));
            float w = wSpatial * wPlane * wNormal;

            float4 sv = sampledImages[push.source_image].Load(int3(hp, 0));
            acc += sv * w;
            wSum += w;
        }
    }

    float4 result = wSum > 1e-4 ? (acc / wSum) : sampledImages[push.source_image].Load(int3(clamp(baseHalf, int2(0, 0), maxHalf), 0));
    giOutput[push.destination_image][p] = float4(max(result.rgb, 0.0), saturate(result.a));
}
