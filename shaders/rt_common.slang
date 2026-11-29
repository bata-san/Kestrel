#ifndef KESTREL_RT_COMMON
#define KESTREL_RT_COMMON

#ifndef USE_RAY_QUERY
#define USE_RAY_QUERY 0
#endif
#ifndef TRANSPARENT_PASS
#define TRANSPARENT_PASS 0
#endif
#ifndef ENABLE_RT_REFLECT
#define ENABLE_RT_REFLECT 0
#endif

// Shared physical light-transport & dual-backend (RTX VK_KHR_ray_query / GTX Hi-Z + VCT) helpers.
// Caller must have `sampledImages[]`, `globalSamplers[]`, `gpu_types.slang`, `sky_common.slang`, and `pbr_brdf.slang` in scope.

static const float rtPi = 3.14159265358979323846;
static const uint rtGridX = 128;
static const uint rtGridY = 64;
static const uint rtGridZ = 128;
static const uint rtMip1X = 64;
static const uint rtMip1Y = 32;
static const uint rtMip1Z = 64;

#if USE_RAY_QUERY
[[vk::binding(4, 0)]] RaytracingAccelerationStructure sceneTlas;
#endif

float2 octEncodePrepass(float3 n)
{
    float l1 = abs(n.x) + abs(n.y) + abs(n.z);
    float2 p = n.xy / max(l1, 1e-6);
    if (n.z < 0.0)
    {
        float2 s = float2(p.x >= 0.0 ? 1.0 : -1.0, p.y >= 0.0 ? 1.0 : -1.0);
        p = (1.0 - abs(p.yx)) * s;
    }
    return p;
}

float3 octDecodePrepass(float2 e)
{
    float3 v = float3(e.xy, 1.0 - abs(e.x) - abs(e.y));
    if (v.z < 0.0)
    {
        float2 s = float2(v.x >= 0.0 ? 1.0 : -1.0, v.y >= 0.0 ? 1.0 : -1.0);
        v.xy = (1.0 - abs(v.yx)) * s;
    }
    return normalize(v);
}

// Heitz (2018) GGX Visible Normal Distribution Function (VNDF) importance sampling.
float3 sampleGGXVNDF(float3 V, float3 N, float alpha, float2 u)
{
    float3 up = abs(N.z) < 0.999 ? float3(0.0, 0.0, 1.0) : float3(1.0, 0.0, 0.0);
    float3 T = normalize(cross(up, N));
    float3 B = cross(N, T);
    float3 Ve = float3(dot(V, T), dot(V, B), max(dot(V, N), 1e-4));

    float3 Vh = normalize(float3(alpha * Ve.x, alpha * Ve.y, Ve.z));
    float lensq = Vh.x * Vh.x + Vh.y * Vh.y;
    float3 T1 = lensq > 1e-7 ? float3(-Vh.y, Vh.x, 0.0) * rsqrt(lensq) : float3(1.0, 0.0, 0.0);
    float3 T2 = cross(Vh, T1);

    float r = sqrt(saturate(u.x));
    float phi = 2.0 * rtPi * u.y;
    float t1 = r * cos(phi);
    float t2 = r * sin(phi);
    float s = 0.5 * (1.0 + Vh.z);
    t2 = (1.0 - s) * sqrt(max(1.0 - t1 * t1, 0.0)) + s * t2;

    float3 Nh = t1 * T1 + t2 * T2 + sqrt(max(0.0, 1.0 - t1 * t1 - t2 * t2)) * Vh;
    float3 Ne = normalize(float3(alpha * Nh.x, alpha * Nh.y, max(0.0, Nh.z)));
    return normalize(T * Ne.x + B * Ne.y + N * Ne.z);
}

// Exact unpolarized dielectric Fresnel reflectance with Total Internal Reflection.
float fresnelDielectric(float cosThetaI, float etaI, float etaT)
{
    if (etaI == etaT) return 0.0;
    cosThetaI = clamp(cosThetaI, 0.0, 1.0);
    float sinThetaI2 = max(0.0, 1.0 - cosThetaI * cosThetaI);
    float eta = etaI / etaT;
    float sinThetaT2 = eta * eta * sinThetaI2;
    if (sinThetaT2 >= 1.0) return 1.0; // Total Internal Reflection (TIR)
    float cosThetaT = sqrt(max(0.0, 1.0 - sinThetaT2));
    float rs = (etaI * cosThetaI - etaT * cosThetaT) / max(etaI * cosThetaI + etaT * cosThetaT, 1e-5);
    float rp = (etaT * cosThetaI - etaI * cosThetaT) / max(etaT * cosThetaI + etaI * cosThetaT, 1e-5);
    return saturate(0.5 * (rs * rs + rp * rp));
}

// A positive inverse attenuation distance applies Beer-Lambert absorption in
// world units. An absent distance is infinite and leaves transmission untinted.
float3 volumeAttenuation(float4 attenuation, float path)
{
    float exponent = attenuation.w * path;
    if (exponent <= 0.0) return float3(1.0);
    return pow(saturate(attenuation.rgb), exponent);
}

float4 rtSampleVoxelTrilinear(float4* mip, uint3 dims, float3 p)
{
    int3 base = int3(floor(p));
    float3 f = frac(p);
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
    float4 c00 = lerp(c000, c100, f.x);
    float4 c10 = lerp(c010, c110, f.x);
    float4 c01 = lerp(c001, c101, f.x);
    float4 c11 = lerp(c011, c111, f.x);
    float4 c0 = lerp(c00, c10, f.y);
    float4 c1 = lerp(c01, c11, f.y);
    return lerp(c0, c1, f.z);
}

bool rtInGrid(float3 cellPos)
{
    return all(cellPos >= 0.0) && cellPos.x < float(rtGridX) && cellPos.y < float(rtGridY) && cellPos.z < float(rtGridZ);
}

// Fast 1-bounce VCT diffuse irradiance lookup at a ray hit point (with sky SH fallback outside grid).
float3 rtSampleVctDiffuse(LightingFrame* frame, float3 worldPos, float3 worldN)
{
    float3 skyIrr = sampleDiffuse(frame->environment, worldN) * hdrUnit;
    float3 cell = (worldPos + worldN * (frame->voxel_size * 1.15) - frame->grid_origin) / frame->voxel_size;
    if (!rtInGrid(cell)) return skyIrr;

    // 2-step wide cone along normal approximates local hemisphere bounce + sky visibility in 2 trilinear reads.
    float4 v0 = rtSampleVoxelTrilinear(frame->voxel_mip0, uint3(rtGridX, rtGridY, rtGridZ), cell + worldN * 1.2 - 0.5);
    float4 v1 = rtSampleVoxelTrilinear(frame->voxel_mip1, uint3(rtMip1X, rtMip1Y, rtMip1Z), (cell + worldN * 3.8) * 0.5 - 0.5);
    float a0 = saturate(v0.w * 1.2);
    float a1 = saturate(v1.w * 1.4);
    float3 bounce = v0.rgb * a0 + (1.0 - a0) * v1.rgb * a1;
    float occ = saturate(a0 + (1.0 - a0) * a1);
    return bounce * (hdrUnit * rtPi) + skyIrr * (1.0 - occ * 0.72);
}

// 360-degree Specular Voxel Cone Trace for GTX off-screen reflections & grazing sky/building continuity.
void rtTraceVctSpecularCone(LightingFrame* frame, float3 worldPos, float3 geomN, float3 R, float rough, out float3 outRad, out float outOcc)
{
    float3 originCell = (worldPos + geomN * (frame->voxel_size * 0.90) - frame->grid_origin) / frame->voxel_size;
    float3 rad = float3(0, 0, 0);
    float occ = 0.0;
    float mipBias = saturate((rough - 0.14) * 2.5);

    const float nearDists[4] = { 1.1, 2.5, 4.4, 6.8 };
    [loop] for (int i = 0; i < 4; ++i)
    {
        float3 pos = originCell + R * nearDists[i];
        if (!rtInGrid(pos)) break;
        float4 v = rtSampleVoxelTrilinear(frame->voxel_mip0, uint3(rtGridX, rtGridY, rtGridZ), pos - 0.5);
        if (mipBias > 0.15)
        {
            float4 v1 = rtSampleVoxelTrilinear(frame->voxel_mip1, uint3(rtMip1X, rtMip1Y, rtMip1Z), pos * 0.5 - 0.5);
            v = lerp(v, v1, mipBias * saturate(nearDists[i] * 0.25));
        }
        float a = saturate(v.w * 1.25);
        if (a > 0.002)
        {
            rad += (1.0 - occ) * v.rgb * hdrUnit * a;
            occ += (1.0 - occ) * a;
            if (occ > 0.92) break;
        }
    }

    if (occ < 0.90)
    {
        const float farDists[4] = { 10.5, 16.0, 23.5, 33.5 };
        [loop] for (int j = 0; j < 4; ++j)
        {
            float3 pos = originCell + R * farDists[j];
            if (!rtInGrid(pos)) break;
            float4 v = rtSampleVoxelTrilinear(frame->voxel_mip1, uint3(rtMip1X, rtMip1Y, rtMip1Z), pos * 0.5 - 0.5);
            float a = saturate(v.w * 1.55);
            if (a > 0.002)
            {
                rad += (1.0 - occ) * v.rgb * hdrUnit * a;
                occ += (1.0 - occ) * a;
                if (occ > 0.90) break;
            }
        }
    }

    outRad = rad;
    outOcc = saturate(occ);
}

// Fast 1-tap CSM sun visibility check for ray-traced secondary hit points.
float rtSunVisibility1Tap(LightingFrame* frame, uint4 shadowSlots, float3 world, float3 geomN)
{
    if (frame->sun.y <= 0.01) return 0.0;
    float nl = dot(geomN, frame->sun);
    if (nl <= -0.02) return 0.0;
    float z = dot(world - frame->eye, frame->view_direction);
    uint cascade = uint(z > frame->splits.x) + uint(z > frame->splits.y) + uint(z > frame->splits.z) + uint(z > frame->splits.w);
    if (cascade >= 4) return 1.0;

    Matrix vp = frame->shadow0;
    uint slot = shadowSlots.x;
    if (cascade == 1) { vp = frame->shadow1; slot = shadowSlots.y; }
    else if (cascade == 2) { vp = frame->shadow2; slot = shadowSlots.z; }
    else if (cascade == 3) { vp = frame->shadow3; slot = shadowSlots.w; }

    float3 offset = geomN * frame->texels[cascade] * (0.9 + 1.4 * sqrt(saturate(1.0 - nl * nl)));
    float3 clip = applyMatrix(vp, float4(world + offset, 1.0)).xyz;
    float2 uv = clip.xy * 0.5 + 0.5;
    if (any(uv < 0.0) || any(uv >= 1.0) || clip.z < 0.0 || clip.z > 1.0) return 1.0;

    int maxTexel = int(frame->shadow_size) - 1;
    int2 p = clamp(int2(floor(uv * float(frame->shadow_size))), int2(0, 0), int2(maxTexel, maxTexel));
    float d = sampledImages[NonUniformResourceIndex(slot)].Load(int3(p, 0)).x;
    return float(clip.z + 0.00018 >= d);
}

float3 rtLoadVec3(float* data, uint index)
{
    return float3(data[index * 3], data[index * 3 + 1], data[index * 3 + 2]);
}

float4 rtSampleMapLod(SurfaceMap map, float4 uv, float lod)
{
    float2 source = map.uv_set == 0 ? uv.xy : uv.zw;
    float2 coord = map.uv_linear.xy * source.x + map.uv_linear.zw * source.y + map.uv_offset;
    return sampledImages[NonUniformResourceIndex(map.image)].SampleLevel(globalSamplers[NonUniformResourceIndex(map.sampler_index)], coord, lod);
}

#if USE_RAY_QUERY
// Pure fixed-function hardware RT shadow ray against solid opaque architecture (mask 0x01, RAY_FLAG_OPAQUE):
// zero shader alpha-test loop -> eliminates ~45 VGPR register spill in Forward opaque while casting exact RT shadows.
float rtTraceShadowOpaque(float3 origin, float3 dir, float tMin, float tMax)
{
    if (tMax <= tMin) return 1.0;
    RayDesc ray;
    ray.Origin = origin;
    ray.TMin = tMin;
    ray.Direction = dir;
    ray.TMax = tMax;

    RayQuery<RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH | RAY_FLAG_FORCE_OPAQUE> q;
    q.TraceRayInline(sceneTlas, RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH | RAY_FLAG_FORCE_OPAQUE, 0x01u, ray);
    q.Proceed();
    return q.CommittedStatus() == COMMITTED_TRIANGLE_HIT ? 0.0 : 1.0;
}

bool rtAlphaTest(SceneStreams* streams, uint instanceId, uint primIdx, float2 bary)
{
    if (instanceId >= streams->rt_instance_count) return true;
    RtInstance inst = streams->rt_instances[instanceId];
    Surface surf = streams->surfaces[inst.material_id];
    if (surf.alpha != 1u) return true;
    if (surf.base_map.image == 0xffffffff) return surf.base.a >= surf.cutoff;

    uint triBase = inst.first_index + primIdx * 3;
    uint i0 = streams->indices[triBase + 0] + inst.vertex_base;
    uint i1 = streams->indices[triBase + 1] + inst.vertex_base;
    uint i2 = streams->indices[triBase + 2] + inst.vertex_base;
    float w0 = 1.0 - bary.x - bary.y;
    float2 uv0 = streams->uv0[i0] * w0 + streams->uv0[i1] * bary.x + streams->uv0[i2] * bary.y;
    float2 uv1 = streams->uv1[i0] * w0 + streams->uv1[i1] * bary.x + streams->uv1[i2] * bary.y;
    float a = surf.base.a * rtSampleMapLod(surf.base_map, float4(uv0, uv1), 1.5).a;
    return a >= surf.cutoff;
}
#endif

#if USE_RAY_QUERY && (TRANSPARENT_PASS || ENABLE_RT_REFLECT)

// Single-bounce radiance shortcut at a hardware RayQuery hit point:
// evaluates Direct Sun (CSM) + Existing VCT Indirect GI + Emissive + Metallic IBL without recursive rays or denoisers.
float3 rtShadeHit(
    LightingFrame* frame,
    SceneStreams* streams,
    uint4 shadowSlots,
    uint instanceId,
    uint primIdx,
    float2 bary,
    float hitT,
    float3 hitPos,
    float3 rayDir,
    bool frontFace)
{
    if (instanceId >= streams->rt_instance_count)
        return sampleSpecular(frame->environment, rayDir, 0.1) * hdrUnit;

    RtInstance inst = streams->rt_instances[instanceId];
    Surface surf = streams->surfaces[inst.material_id];
    Placement pl = streams->placements[inst.placement_id];

    uint triBase = inst.first_index + primIdx * 3;
    uint i0 = streams->indices[triBase + 0] + inst.vertex_base;
    uint i1 = streams->indices[triBase + 1] + inst.vertex_base;
    uint i2 = streams->indices[triBase + 2] + inst.vertex_base;
    float w0 = 1.0 - bary.x - bary.y;

    float3 n0 = rtLoadVec3(streams->normals, i0);
    float3 n1 = rtLoadVec3(streams->normals, i1);
    float3 n2 = rtLoadVec3(streams->normals, i2);
    float3 localN = n0 * w0 + n1 * bary.x + n2 * bary.y;
    float3 worldN = normalize(applyMatrix(pl.normal, float4(localN, 0.0)).xyz);
    if (!frontFace || dot(worldN, -rayDir) < 0.0) worldN = -worldN;

    float2 uv0 = streams->uv0[i0] * w0 + streams->uv0[i1] * bary.x + streams->uv0[i2] * bary.y;
    float2 uv1 = streams->uv1[i0] * w0 + streams->uv1[i1] * bary.x + streams->uv1[i2] * bary.y;
    float4 uv = float4(uv0, uv1);
    float4 vCol = streams->colors[i0] * w0 + streams->colors[i1] * bary.x + streams->colors[i2] * bary.y;

    float hitLod = clamp(log2(max(hitT * 0.55, 1.0)), 0.5, 4.5);
    float3 albedo = surf.base.rgb * vCol.rgb;
    if (surf.base_map.image != 0xffffffff)
        albedo *= rtSampleMapLod(surf.base_map, uv, hitLod).rgb;

    float rough = surf.roughness;
    float metal = surf.metallic;
    if (surf.mr_map.image != 0xffffffff)
    {
        float4 mr = rtSampleMapLod(surf.mr_map, uv, hitLod);
        rough *= mr.g;
        metal *= mr.b;
    }
    rough = clamp(rough, 0.06, 1.0);
    metal = saturate(metal);

    float3 emission = surf.emission;
    if (surf.emission_map.image != 0xffffffff)
        emission *= rtSampleMapLod(surf.emission_map, uv, hitLod).rgb;
    float emPeak = max(emission.r, max(emission.g, emission.b));
    float3 emissiveOut = float3(0, 0, 0);
    if (emPeak > 1e-4)
    {
        float nvHit = saturate(dot(worldN, -rayDir));
        float3 hotTint = float3(1.0, 0.88, 0.68) * emPeak;
        float3 shaped = lerp(emission, max(emission * 0.65, hotTint), 0.35 + 0.50 * nvHit);
        emissiveOut = shaped * (hdrUnit * lerp(10.0, 75.0, nvHit * nvHit));
    }

    float3 diffuseCol = albedo * (1.0 - metal);
    float3 f0 = lerp(float3(surf.dielectric_f0), albedo, metal);

    // Direct sun with 1-tap CSM shadow + Lambertian & fast Blinn-GGX lobe.
    float nl = saturate(dot(worldN, frame->sun));
    float3 directLit = float3(0, 0, 0);
    if (nl > 0.0 && frame->sun.y > 0.01)
    {
        float sunVis = rtSunVisibility1Tap(frame, shadowSlots, hitPos, worldN);
        float3 sunIrr = frame->environment[9].rgb * sunVis;
        float3 Vhit = -rayDir;
        float3 Hhit = normalize(Vhit + frame->sun);
        float nh = saturate(dot(worldN, Hhit));
        float a2 = rough * rough * rough * rough;
        float specD = ggx(nh, a2) * 0.25;
        directLit = (diffuseCol * (1.0 - f0) / rtPi + f0 * min(specD, 6.0)) * sunIrr * nl;
    }

    // Existing VCT indirect GI (gives multi-bounce-equivalent secondary illumination with zero extra rays!).
    float3 vctIrr = rtSampleVctDiffuse(frame, hitPos, worldN);
    float3 indirectLit = diffuseCol * (1.0 - f0) * (vctIrr / rtPi);
    if (metal > 0.15)
    {
        float3 hitRefl = reflect(rayDir, worldN);
        indirectLit += sampleSpecular(frame->environment, hitRefl, max(rough, 0.18)) * hdrUnit * f0 * 0.85;
    }

    // Subtle distance haze matching primary view.
    float haze = 1.0 - exp(-hitT * 0.00055);
    float3 skyHorizon = sampleSpecular(frame->environment, rayDir, 0.5) * hdrUnit;
    return lerp(emissiveOut + directLit + indirectLit, skyHorizon, haze * 0.35);
}

// Inline hardware RayQuery reflection trace (mask 0x03 = solid + alpha-mask foliage; skips glass panes).
float3 rtTraceReflection(
    LightingFrame* frame,
    SceneStreams* streams,
    uint4 shadowSlots,
    float3 origin,
    float3 dir,
    float minDist,
    float maxDist,
    float rough,
    out bool didHit)
{
    RayDesc ray;
    ray.Origin = origin;
    ray.TMin = minDist;
    ray.Direction = dir;
    ray.TMax = maxDist;

    RayQuery<RAY_FLAG_NONE> q;
    q.TraceRayInline(sceneTlas, RAY_FLAG_NONE, 0x03u, ray);
    while (q.Proceed())
    {
        if (q.CandidateType() == CANDIDATE_NON_OPAQUE_TRIANGLE)
        {
            if (rtAlphaTest(streams, q.CandidateInstanceID(), q.CandidatePrimitiveIndex(), q.CandidateTriangleBarycentrics()))
                q.CommitNonOpaqueTriangleHit();
        }
    }

    if (q.CommittedStatus() == COMMITTED_TRIANGLE_HIT)
    {
        didHit = true;
        float hitT = q.CommittedRayT();
        float3 hitPos = origin + dir * hitT;
        return rtShadeHit(
            frame, streams, shadowSlots,
            q.CommittedInstanceID(),
            q.CommittedPrimitiveIndex(),
            q.CommittedTriangleBarycentrics(),
            hitT, hitPos, dir,
            q.CommittedTriangleFrontFace());
    }

    didHit = false;
    return sampleSpecular(frame->environment, dir, rough * 0.35) * hdrUnit;
}

// Inline hardware RayQuery shadow ray for Direct Emissive NEE (mask 0x03: skips glass lantern housings!).
float rtTraceShadow(SceneStreams* streams, float3 origin, float3 dir, float tMin, float tMax)
{
    if (tMax <= tMin) return 1.0;
    RayDesc ray;
    ray.Origin = origin;
    ray.TMin = tMin;
    ray.Direction = dir;
    ray.TMax = tMax;

    RayQuery<RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH> q;
    q.TraceRayInline(sceneTlas, RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH, 0x03u, ray);
    while (q.Proceed())
    {
        if (q.CandidateType() == CANDIDATE_NON_OPAQUE_TRIANGLE)
        {
            if (rtAlphaTest(streams, q.CandidateInstanceID(), q.CandidatePrimitiveIndex(), q.CandidateTriangleBarycentrics()))
                q.CommitNonOpaqueTriangleHit();
        }
    }
    return q.CommittedStatus() == COMMITTED_TRIANGLE_HIT ? 0.0 : 1.0;
}
#endif

#if USE_RAY_QUERY && !TRANSPARENT_PASS && !ENABLE_RT_REFLECT
// Physical refractive caustics & Beer-Lambert colored transmission for sunlight passing
// through thick dielectric volumes (TLAS mask 0x04). Returns float3(1.0) if no glass is hit.
float3 rtTraceSunCaustics(SceneStreams* streams, float3 worldPos, float3 geomN, float3 sunDir)
{
    const float bias = 0.002;
    RayDesc ray;
    ray.Origin = worldPos + geomN * bias;
    ray.TMin = bias;
    ray.Direction = sunDir;
    ray.TMax = 40.0;

    // 1. Find closest glass entry interface along sunDir (mask 0x04 = thick transmissive glass)
    RayQuery<RAY_FLAG_NONE> qIn;
    qIn.TraceRayInline(sceneTlas, RAY_FLAG_NONE, 0x04u, ray);
    while (qIn.Proceed())
    {
        if (qIn.CandidateType() == CANDIDATE_NON_OPAQUE_TRIANGLE)
        {
            if (rtAlphaTest(streams, qIn.CandidateInstanceID(), qIn.CandidatePrimitiveIndex(), qIn.CandidateTriangleBarycentrics()))
                qIn.CommitNonOpaqueTriangleHit();
        }
    }
    if (qIn.CommittedStatus() != COMMITTED_TRIANGLE_HIT) return float3(1.0);

    uint hitId = qIn.CommittedInstanceID();
    if (hitId >= streams->rt_instance_count) return float3(1.0);
    RtInstance hit = streams->rt_instances[hitId];
    Surface surf = streams->surfaces[hit.material_id];
    float transmission = saturate(surf.transmission) * (1.0 - saturate(surf.metallic));
    if (transmission <= 0.01) return float3(1.0);

    float ior = max(surf.ior, 1.05);
    Placement placement = streams->placements[hit.placement_id];
    uint tri = hit.first_index + qIn.CommittedPrimitiveIndex() * 3;
    uint i0 = streams->indices[tri] + hit.vertex_base;
    uint i1 = streams->indices[tri + 1] + hit.vertex_base;
    uint i2 = streams->indices[tri + 2] + hit.vertex_base;
    float2 b = qIn.CommittedTriangleBarycentrics();
    float3 localNIn = rtLoadVec3(streams->normals, i0) * (1.0 - b.x - b.y)
        + rtLoadVec3(streams->normals, i1) * b.x + rtLoadVec3(streams->normals, i2) * b.y;
    float3 nIn = normalize(applyMatrix(placement.normal, float4(localNIn, 0.0)).xyz);
    if (dot(nIn, sunDir) > 0.0) nIn = -nIn;

    float tIn = qIn.CommittedRayT();
    float3 entryPos = ray.Origin + sunDir * tIn;
    float cosIn = saturate(-dot(nIn, sunDir));
    float tEntry = 1.0 - fresnelDielectric(cosIn, 1.0, ior);

    // 2. Find exit interface of the same glass volume to measure optical path & lens curvature
    float path = max(surf.thickness, 0.01);
    float3 nOut = -nIn;
    RayDesc rayOut;
    rayOut.Origin = entryPos + sunDir * 0.002;
    rayOut.TMin = 0.001;
    rayOut.Direction = sunDir;
    rayOut.TMax = max(0.05, path * 6.0);

    RayQuery<RAY_FLAG_NONE> qOut;
    qOut.TraceRayInline(sceneTlas, RAY_FLAG_NONE, 0x04u, rayOut);
    while (qOut.Proceed())
    {
        if (qOut.CandidateType() != CANDIDATE_NON_OPAQUE_TRIANGLE) continue;
        uint cid = qOut.CandidateInstanceID();
        if (cid >= streams->rt_instance_count) continue;
        RtInstance cand = streams->rt_instances[cid];
        if (cand.placement_id == hit.placement_id && cand.material_id == hit.material_id &&
            rtAlphaTest(streams, cid, qOut.CandidatePrimitiveIndex(), qOut.CandidateTriangleBarycentrics()))
            qOut.CommitNonOpaqueTriangleHit();
    }
    if (qOut.CommittedStatus() == COMMITTED_TRIANGLE_HIT)
    {
        path = qOut.CommittedRayT() + 0.002;
        uint otri = hit.first_index + qOut.CommittedPrimitiveIndex() * 3;
        uint oi0 = streams->indices[otri] + hit.vertex_base;
        uint oi1 = streams->indices[otri + 1] + hit.vertex_base;
        uint oi2 = streams->indices[otri + 2] + hit.vertex_base;
        float2 ob = qOut.CommittedTriangleBarycentrics();
        float3 localNOut = rtLoadVec3(streams->normals, oi0) * (1.0 - ob.x - ob.y)
            + rtLoadVec3(streams->normals, oi1) * ob.x + rtLoadVec3(streams->normals, oi2) * ob.y;
        nOut = normalize(applyMatrix(placement.normal, float4(localNOut, 0.0)).xyz);
        if (dot(nOut, sunDir) < 0.0) nOut = -nOut;
    }

    float cosOut = saturate(dot(nOut, sunDir));
    float tExit = 1.0 - fresnelDielectric(cosOut, ior, 1.0);

    // Beer-Lambert volume absorption + thin tint fallback
    float3 absorb = surf.attenuation.w > 0.0
        ? volumeAttenuation(surf.attenuation, path)
        : lerp(surf.thin_transmission_tint.rgb, saturate(surf.base.rgb), surf.thin_transmission_tint.w);

    // Energy-conserving refractive lens caustic focusing:
    // Curved opposing faces focus light into a bright core while darkening grazing Fresnel rims;
    // flat panes transmit smoothly without artificial hotspots.
    float curvature = saturate(1.0 - abs(dot(nIn, nOut))) * 0.5 + saturate(-dot(nIn, nOut)) * 0.5;
    float alignment = cosIn * cosOut;
    float rimShadow = lerp(0.18, 1.0, pow(alignment, 1.25));
    float focalGain = 1.0 + curvature * pow(alignment, 3.0) * (ior - 1.0) * 3.2;
    float3 caustic = max(absorb * (tEntry * tExit * rimShadow * focalGain), float3(0.04));
    return lerp(float3(1.0), caustic, transmission);
}
#endif

#if USE_RAY_QUERY && TRANSPARENT_PASS
// Find the exit of the same authored volume. The ordinary opaque ray
// cannot hit mask 0x04, and a nearby window or another material cannot
// stand in for the back wall of this object.
bool rtVolumeExit(
    SceneStreams* streams, uint placementId, uint materialId,
    float3 worldPos, float3 dir, float maxDistance,
    out float path, out float3 exitNormal)
{
    const float bias = 0.001;
    path = 0.0;
    exitNormal = float3(0.0);
    RayDesc ray;
    ray.Origin = worldPos + dir * bias;
    ray.TMin = bias;
    ray.Direction = dir;
    ray.TMax = maxDistance;

    RayQuery<RAY_FLAG_NONE> q;
    q.TraceRayInline(sceneTlas, RAY_FLAG_NONE, 0x04u, ray);
    while (q.Proceed())
    {
        if (q.CandidateType() != CANDIDATE_NON_OPAQUE_TRIANGLE || q.CandidateTriangleFrontFace()) continue;
        uint id = q.CandidateInstanceID();
        if (id >= streams->rt_instance_count) continue;
        RtInstance candidate = streams->rt_instances[id];
        if (candidate.placement_id == placementId && candidate.material_id == materialId &&
            rtAlphaTest(streams, id, q.CandidatePrimitiveIndex(), q.CandidateTriangleBarycentrics()))
            q.CommitNonOpaqueTriangleHit();
    }
    if (q.CommittedStatus() != COMMITTED_TRIANGLE_HIT) return false;

    path = q.CommittedRayT() + bias;
    RtInstance hit = streams->rt_instances[q.CommittedInstanceID()];
    Placement placement = streams->placements[hit.placement_id];
    uint triangle = hit.first_index + q.CommittedPrimitiveIndex() * 3;
    uint i0 = streams->indices[triangle] + hit.vertex_base;
    uint i1 = streams->indices[triangle + 1] + hit.vertex_base;
    uint i2 = streams->indices[triangle + 2] + hit.vertex_base;
    float2 b = q.CommittedTriangleBarycentrics();
    float3 localNormal = rtLoadVec3(streams->normals, i0) * (1.0 - b.x - b.y)
        + rtLoadVec3(streams->normals, i1) * b.x + rtLoadVec3(streams->normals, i2) * b.y;
    exitNormal = normalize(applyMatrix(placement.normal, float4(localNormal, 0.0)).xyz);
    if (dot(exitNormal, dir) > 0.0) exitNormal = -exitNormal;
    return true;
}
#endif

#if !USE_RAY_QUERY

// GTX Fallback: Temporally-jittered 6-step Hi-Z L0 soft area shadow ray + 3D VCT voxel occlusion (zero banding rings!).
float gtxTraceShadow(LightingFrame* frame, uint depthSlot, float3 origin, float3 dir, float maxDist, float lightRadius, float jitter)
{
    if (maxDist <= 0.04) return 1.0;
    float vis = 1.0;

    // 1. 6-step IGN-jittered Hi-Z L0 screen-space soft shadow ray eliminates discrete 4-step rings on walls.
    if (depthSlot != 0xffffffff)
    {
        float2 sizeF = float2(frame->viewport.width, frame->viewport.height);
        int2 maxCoord = int2(frame->viewport.width, frame->viewport.height) - 1;
        float marchMax = min(maxDist, 3.2);
        const int steps = 6;
        [unroll] for (int i = 0; i < steps; ++i)
        {
            float fracT = (float(i) + 0.25 + 0.70 * jitter) / float(steps);
            float t = fracT * marchMax;
            float3 sp = origin + dir * t;
            float4 clip = applyMatrix(frame->vp, float4(sp, 1.0));
            if (clip.w <= 1e-5) continue;
            float3 ndc = clip.xyz / clip.w;
            float2 uv = ndc.xy * 0.5 + 0.5;
            if (any(uv < 0.0) || any(uv >= 1.0) || ndc.z <= 1e-6 || ndc.z >= 1.0) continue;
            int2 px = clamp(int2(uv * sizeF), int2(0, 0), maxCoord);
            float sceneZ = sampledImages[depthSlot].Load(int3(px, 0)).r;
            if (sceneZ >= 64000.0) continue;
            float rayZ = dot(sp - frame->eye, frame->view_direction);
            float delta = rayZ - sceneZ;
            // Penumbra widens naturally with light radius and ray travel distance.
            float penumbra = max(0.055, lightRadius * (0.45 + 0.35 * fracT));
            if (delta > 0.025 && delta < 0.30)
            {
                float occ = smoothstep(0.025, 0.025 + penumbra, delta) * (1.0 - smoothstep(0.18, 0.30, delta));
                vis = min(vis, 1.0 - occ * 0.85);
            }
        }
    }

    // 2. 3-step jittered 3D VCT voxel occlusion for off-screen walls/columns between light and receiver.
    if (vis > 0.05 && maxDist > frame->voxel_size * 1.3)
    {
        float invV = rcp(frame->voxel_size);
        float3 oCell = (origin - frame->grid_origin) * invV;
        float vOcc = 0.0;
        [unroll] for (int j = 0; j < 3; ++j)
        {
            float t = ((float(j) + 0.35 + 0.55 * jitter) / 3.4) * maxDist;
            float3 cell = oCell + dir * (t * invV);
            if (!rtInGrid(cell)) break;
            float a = rtSampleVoxelTrilinear(frame->voxel_mip0, uint3(rtGridX, rtGridY, rtGridZ), cell - 0.5).w;
            vOcc += (1.0 - vOcc) * saturate(a * 1.10);
        }
        vis *= (1.0 - saturate(vOcc) * 0.85);
    }

    return saturate(vis);
}

#endif

float rtIgn(float2 pos)
{
    return frac(52.9829189 * frac(dot(pos, float2(0.06711056, 0.00583715))));
}

// Pillar 4: Noise-free Direct Emissive NEE via zero-seam 128-bit spatial grid + smooth area-light RTX/GTX shadows.
float3 evaluateEmissiveNee(
    LightingFrame* frame,
    SceneStreams* streams,
    ReflectionInfo* refl,
    float3 worldPos,
    float3 n,
    float3 geomN,
    float3 v,
    float nv,
    float rough,
    float3 f0,
    float3 diffuse,
    float3 compensation,
    float sunlitFactor,
    float localAo,
    float2 pixelPos)
{
    if (streams->emissive_count == 0u) return float3(0, 0, 0);

    // The CPU inserts a light in every cell that intersects its influence
    // sphere. Ranking the mask at the receiver keeps the same candidates on
    // either side of a cell face whenever the light still contributes.
    float3 rel = (worldPos - streams->emissive_grid_min) * streams->emissive_grid_inv_size;
    int3 cell = int3(floor(rel));
    if (any(cell < 0) || cell.x >= 16 || cell.y >= 4 || cell.z >= 16) return float3(0, 0, 0);
    uint cellIdx = uint(cell.x) + uint(cell.z) * 16u + uint(cell.y) * 256u;
    uint4 cellMask = streams->emissive_grid[cellIdx];
    if ((cellMask.x | cellMask.y | cellMask.z | cellMask.w) == 0u) return float3(0, 0, 0);

    int bestIdx0 = -1;
    int bestIdx1 = -1;
    float bestScore0 = 0.0;
    float bestScore1 = 0.0;

    uint words[4] = { cellMask.x, cellMask.y, cellMask.z, cellMask.w };
    [unroll] for (int w = 0; w < 4; ++w)
    {
        uint bits = words[w];
        while (bits != 0u)
        {
            uint bit = firstbitlow(bits);
            bits &= bits - 1u;
            uint li = uint(w) * 32u + bit;
            if (li >= streams->emissive_count) break;

            EmissiveLight light = streams->emissive_lights[li];
            float3 toL = light.position - worldPos;
            float distSq = dot(toL, toL);
            float rangeSq = light.range * light.range;
            float nDotDelta = dot(n, toL);
            if (distSq >= rangeSq || distSq < 1e-4 || nDotDelta <= 0.0) continue;

            // Rank in squared-distance space. The range is at least 1.8 m from
            // extractEmissiveLights, so the normalization needs no lower clamp.
            // Back-facing candidates skip the reciprocal square root entirely.
            float nl = nDotDelta * rsqrt(distSq);
            float r2 = distSq / rangeSq;
            float window = saturate(1.0 - r2 * r2);
            window *= window;

            float power = 0.2126 * light.radiance.r + 0.7152 * light.radiance.g + 0.0722 * light.radiance.b;
            float score = power * nl * window / (distSq + light.radius * light.radius);
            if (score > bestScore0)
            {
                bestScore1 = bestScore0;
                bestIdx1 = bestIdx0;
                bestScore0 = score;
                bestIdx0 = int(li);
            }
            else if (score > bestScore1)
            {
                bestScore1 = score;
                bestIdx1 = int(li);
            }
        }
    }

    // Below this floor neither selected light reaches the shading loop.
    if (bestScore0 < 24.0) return float3(0, 0, 0);

    float framePhase = frac(float(frame->frame_index & 63u) * 0.61803398875);
    float j0 = frac(rtIgn(pixelPos) + framePhase);
    float j1 = frac(rtIgn(pixelPos + float2(29.0, 13.0)) + framePhase * 1.61803398875);

    // Smooth C1 shadow-gate ramp eliminates hard visibility boundary rings while keeping sunlit pixels blazing fast.
    float minShadowScore = lerp(180.0, 1800.0, saturate(sunlitFactor));

    float3 total = float3(0, 0, 0);
    int picked[2] = { bestIdx0, bestIdx1 };
    float scores[2] = { bestScore0, bestScore1 };
    [unroll] for (int k = 0; k < 2; ++k)
    {
        int idx = picked[k];
        if (idx < 0 || scores[k] < 24.0) continue;
        EmissiveLight light = streams->emissive_lights[uint(idx)];
        float3 toL = light.position - worldPos;
        float distSq = dot(toL, toL);
        float invDist = rsqrt(max(distSq, 1e-4));
        float dist = distSq * invDist;
        float3 L = toL * invDist;
        float nl = saturate(dot(n, L));
        if (nl <= 0.0) continue;

        float r2 = distSq / (light.range * light.range);
        float window = saturate(1.0 - r2 * r2);
        window *= window;

        float gate = (k == 0) ? minShadowScore : (minShadowScore * 2.5);
        float shadowBlend = smoothstep(gate * 0.55, gate * 1.45, scores[k]);
        float vis = localAo;

        if (shadowBlend > 0.01)
        {
            // Soft area-light shadow target jittered across the spherical bulb disk (eliminates hard laser-cut cap shadows).
            float3 up = abs(L.y) < 0.99 ? float3(0.0, 1.0, 0.0) : float3(1.0, 0.0, 0.0);
            float3 lT = normalize(cross(up, L));
            float3 lB = cross(L, lT);
            float diskR = sqrt(j0) * light.radius * 0.55;
            float diskA = j1 * 2.0 * rtPi;
            float3 targetPos = light.position + (lT * cos(diskA) + lB * sin(diskA)) * diskR;
            float3 rayOrig = worldPos + geomN * 0.025;
            float3 rayVec = targetPos - rayOrig;
            float rayLen = length(rayVec);
            float3 rayDir = rayVec / max(rayLen, 1e-4);
            float tMax = max(rayLen - light.radius * 1.35, 0.02);

            float tracedVis = 1.0;
            if (tMax > 0.03)
            {
#if USE_RAY_QUERY
                tracedVis = rtTraceShadowOpaque(rayOrig, rayDir, 0.02, tMax);
#else
                tracedVis = gtxTraceShadow(frame, refl->depth_image, rayOrig, rayDir, tMax, light.radius, j0);
#endif
            }
            vis = lerp(localAo, tracedVis, shadowBlend);
        }
        if (vis <= 1e-3) continue;

        float3 incident = light.radiance * (vis * window / (distSq + light.radius * light.radius));
        float roughSpec = clamp(rough + light.radius / max(2.0 * dist, 0.1), 0.045, 1.0);
        float a2Spec = roughSpec * roughSpec * roughSpec * roughSpec;
        float3 h = normalize(v + L);
        float nh = saturate(dot(n, h));
        float vh = saturate(dot(v, h));
        float3 fresnel = lerp(f0, float3(1.0), fresnelWeight(vh));
        float3 diffBrdf = (1.0 - fresnel) * diffuse * (1.0 / rtPi);
        float specNorm = (rough * rough) / max(roughSpec * roughSpec, 1e-4);
        float3 specBrdf = fresnel * compensation * (ggx(nh, a2Spec) * smithVisibility(nv, nl, a2Spec) * clamp(specNorm, 0.15, 1.0));
        total += (diffBrdf + specBrdf) * incident * nl;
    }

    return total;
}

#endif
