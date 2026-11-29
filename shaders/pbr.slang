#include "gpu_types.slang"
#include "resource.slang"
#include "pbr_brdf.slang"
#include "sky_common.slang"
#include "rt_common.slang"

[[vk::push_constant]] ConstantBuffer<ScenePush> push;

float4 transform(Matrix m, float4 v)
{
    return m.c0 * v.x + m.c1 * v.y + m.c2 * v.z + m.c3 * v.w;
}

float3 loadVec3(float* data, uint index)
{
    return float3(data[index * 3], data[index * 3 + 1], data[index * 3 + 2]);
}

struct Varying
{
    float4 clip : SV_Position;
    float3 world : TEXCOORD0;
    float3 normal : TEXCOORD1;
    float4 tangent : TEXCOORD2;
    float4 uv : TEXCOORD3;
    float4 color : TEXCOORD4;
};

[shader("vertex")]
Varying sceneVertex(uint index : SV_VertexID)
{
    index += push.vertex_base;
    SceneStreams s = *push.streams;
    Placement instance = s.placements[push.instance_id];
    float4 world = transform(instance.world, float4(loadVec3(s.positions, index), 1));
    float4 tangent = s.tangents[index];
    Varying result;
    result.clip = transform(push.vp, world);
    result.world = world.xyz;
    result.normal = normalize(transform(instance.normal, float4(loadVec3(s.normals, index), 0)).xyz);
    result.tangent = float4(normalize(transform(instance.world, float4(tangent.xyz, 0)).xyz),
        tangent.w * ((instance.flags & 1) != 0 ? -1 : 1));
    result.uv = float4(s.uv0[index], s.uv1[index]);
    result.color = s.colors[index];
    return result;
}

float4 mapSample(SurfaceMap map, float4 uv)
{
    float2 source = map.uv_set == 0 ? uv.xy : uv.zw;
    float2 coord = map.uv_linear.xy * source.x + map.uv_linear.zw * source.y + map.uv_offset;
    return Resource.sample(map.image, map.sampler_index, coord);
}

float4 mapSampleBias(SurfaceMap map, float4 uv, float bias)
{
    float2 source = map.uv_set == 0 ? uv.xy : uv.zw;
    float2 coord = map.uv_linear.xy * source.x + map.uv_linear.zw * source.y + map.uv_offset;
    return Resource.sampleBias(map.image, map.sampler_index, coord, bias);
}

float4 baseColor(Surface surface, Varying input)
{
    float4 base = surface.base * input.color;
    if (surface.base_map.image != 0xffffffff)
        base *= mapSample(surface.base_map, input.uv);
    return base;
}

float4 baseColorBias(Surface surface, Varying input, float bias)
{
    float4 base = surface.base * input.color;
    if (surface.base_map.image != 0xffffffff)
        base *= mapSampleBias(surface.base_map, input.uv, bias);
    return base;
}

[shader("fragment")]
void maskFragment(Varying input)
{
    Surface surface = push.streams->surfaces[push.material_id];
    if (surface.alpha == 1 && baseColor(surface, input).a < surface.cutoff) discard;
}

[shader("fragment")]
float4 prepassFragment(Varying input, bool front : SV_IsFrontFace) : SV_Target
{
    Surface surface = push.streams->surfaces[push.material_id];
    if (surface.alpha == 1 && baseColor(surface, input).a < surface.cutoff) discard;
    float3 n = normalize(input.normal);
    if (!front) n = -n;
    float rough = surface.roughness;
    float metal = surface.metallic;
    if (surface.mr_map.image != 0xffffffff)
    {
        float4 mr = mapSample(surface.mr_map, input.uv);
        rough *= mr.g;
        metal *= mr.b;
    }
    return float4(octEncodePrepass(n), saturate(rough), saturate(metal));
}

float2 dfgSample(float nv, float roughness)
{
    float2 coord = saturate(float2(nv, roughness)) * float(dfgSize - 1);
    uint2 lo = uint2(coord);
    uint2 hi = min(lo + 1, dfgSize - 1);
    float2 fracPart = frac(coord);
    return lerp(lerp(push.dfg[lo.y * dfgSize + lo.x], push.dfg[lo.y * dfgSize + hi.x], fracPart.x),
        lerp(push.dfg[hi.y * dfgSize + lo.x], push.dfg[hi.y * dfgSize + hi.x], fracPart.x), fracPart.y);
}

float3 irradiance(Punctual light, float3 world, out float3 l)
{
    if (light.kind == 0)
    {
        l = -light.direction;
        return light.color * light.intensity;
    }

    float3 delta = light.position - world;
    float distanceSquared = max(dot(delta, delta), 1e-6);
    l = delta * rsqrt(distanceSquared);
    float attenuation = rcp(distanceSquared);
    if (light.range > 0)
    {
        float fractionSquared = distanceSquared / (light.range * light.range);
        attenuation *= saturate(1 - fractionSquared * fractionSquared);
    }
    if (light.kind == 2)
    {
        float cone = saturate((dot(light.direction, -l) - light.outer_cos) / max(light.inner_cos - light.outer_cos, 1e-6));
        attenuation *= cone * cone;
    }
    return light.color * (light.intensity * attenuation);
}

float3 octDecodeGtao(float2 e)
{
    float3 v = float3(e.x, e.y, 1 - abs(e.x) - abs(e.y));
    if (v.z < 0)
    {
        float2 s = float2(v.x >= 0 ? 1 : -1, v.y >= 0 ? 1 : -1);
        v.xy = (1 - abs(v.yx)) * s;
    }
    return normalize(v);
}

// Jimenez et al. (2016) multi-bounce indirect diffuse occlusion approximation.
float3 multiBounceAo(float vis, float3 albedo)
{
    float3 a =  2.0404 * albedo - 0.3324;
    float3 b = -4.7951 * albedo + 0.6417;
    float3 c =  2.7552 * albedo + 0.6903;
    return max(vis, ((vis * a + b) * vis + c) * vis);
}

uint cascadeFor(LightingFrame* frame, float3 world)
{
    float z = dot(world - frame->eye, frame->view_direction);
    return uint(z > frame->splits.x) + uint(z > frame->splits.y) + uint(z > frame->splits.z) + uint(z > frame->splits.w);
}

float ignPbr(float2 pos)
{
    return frac(52.9829189 * frac(dot(pos, float2(0.06711056, 0.00583715))));
}

float sunVisibility(uint cascade, float3 world, float3 geometricNormal, float2 pixelPos)
{
    if (cascade >= 4) return 1;
    LightingFrame* frame = push.frame;
    Matrix vp = frame->shadow0;
    switch (cascade)
    {
        case 1: vp = frame->shadow1; break;
        case 2: vp = frame->shadow2; break;
        case 3: vp = frame->shadow3; break;
    }
    float nl = saturate(dot(geometricNormal, frame->sun));
    float3 offset = geometricNormal * frame->texels[cascade] * (0.65 + 1.55 * sqrt(1 - nl * nl));
    float3 clip = applyMatrix(vp, float4(world + offset, 1)).xyz;
    float2 uv = clip.xy * 0.5 + 0.5;
    if (any(uv < 0) || any(uv >= 1) || clip.z < 0 || clip.z > 1) return 1;

    // The unrotated Vogel disk is a constant: for index i, radius is
    // sqrt((i + 0.5) / 8) and angle is i * 2.39996323. Rotate this disk once
    // per fragment instead of evaluating sin and cos separately at each tap.
    const float2 disk[8] = {
        float2( 0.250000000,  0.000000000),
        float2(-0.319290064,  0.292495906),
        float2( 0.048872366, -0.556876550),
        float2( 0.402444619,  0.524917449),
        float2(-0.738535161, -0.130636199),
        float2( 0.699604733, -0.445031703),
        float2(-0.234003692,  0.870483930),
        float2(-0.446271844, -0.859267968),
    };
    float sizeF = float(frame->shadow_size);
    float invSize = rcp(sizeF);
    float radiusTexels = lerp(1.10, 0.72, saturate(float(cascade) * 0.35));
    // Golden-ratio temporal phase rotates the Vogel disk across frames so TAA/DLAA converges noise-free.
    float framePhase = frac(float(frame->frame_index & 63u) * 0.61803398875);
    float rotAngle = frac(ignPbr(pixelPos) + framePhase) * 2.0 * pi;
    float2 dx = float2(cos(rotAngle), sin(rotAngle)) * radiusTexels;
    float2 dy = float2(-dx.y, dx.x);
    float2 center = uv * sizeF;
    float refZ = clip.z + 0.000035;
    float visible = 0.0;
    uint slot = NonUniformResourceIndex(push.shadows[cascade]);
    // 8-tap rotated Vogel disk with 2x2 GatherRed bilinear PCF (32 effective depth compares)
    // eliminates sawtooth shadow stair-stepping while keeping shadow penumbras crisp.
    [unroll] for (int i = 0; i < 8; ++i)
    {
        float2 tapPos = center + disk[i].x * dx + disk[i].y * dy - 0.5;
        float2 f = frac(tapPos);
        float2 gatherUv = saturate((floor(tapPos) + 1.0) * invSize);
        float4 d = sampledImages[slot].GatherRed(globalSamplers[2], gatherUv);
        float4 cmp = select(refZ >= d, float4(1.0), float4(0.0));
        float top = lerp(cmp.w, cmp.z, f.x);
        float bot = lerp(cmp.x, cmp.y, f.x);
        visible += lerp(top, bot, f.y);
    }
    return visible * 0.125;
}

// Fast 1-tap shadow lookup for volumetric sun-shaft raymarching.
float sunVisibilityVolumetric(LightingFrame* frame, float3 world)
{
    uint cascade = cascadeFor(frame, world);
    if (cascade >= 4) return 1.0;
    Matrix vp = frame->shadow0;
    switch (cascade)
    {
        case 1: vp = frame->shadow1; break;
        case 2: vp = frame->shadow2; break;
        case 3: vp = frame->shadow3; break;
    }
    float3 clip = applyMatrix(vp, float4(world, 1.0)).xyz;
    float2 uv = clip.xy * 0.5 + 0.5;
    if (any(uv < 0) || any(uv >= 1) || clip.z < 0 || clip.z > 1) return 1.0;
    int maxTexel = int(frame->shadow_size) - 1;
    int2 p = clamp(int2(floor(uv * float(frame->shadow_size))), int2(0, 0), int2(maxTexel, maxTexel));
    uint slot = NonUniformResourceIndex(push.shadows[cascade]);
    float depth = sampledImages[slot].Load(int3(p, 0)).x;
    return float(clip.z + 0.0002 >= depth);
}

// Henyey-Greenstein Mie phase function for forward-scattered volumetric sun shafts.
float phaseHG(float cosTheta, float g)
{
    float g2 = g * g;
    float denom = max(1.0 + g2 - 2.0 * g * cosTheta, 1e-3);
    return (1.0 - g2) / (4.0 * pi * denom * sqrt(denom));
}

// Architectural-scale volumetric sunlight scattering (god rays) + height-falloff atmospheric haze.
float3 applyLocalAtmosphere(LightingFrame* frame, float4* env, float2 pixel, float3 world, float3 radiance)
{
    float3 delta = world - frame->eye;
    float totalDist = length(delta);
    // Keep foreground crystal clear; subtle atmospheric depth begins beyond 3.5m.
    const float startDist = 4.0;
    if (totalDist <= startDist) return radiance;
    float3 rayDir = delta / totalDist;
    float marchDist = min(totalDist, 48.0) - startDist;

    const int steps = 8;
    float dt = marchDist / float(steps);
    float jitter = ignPbr(pixel + float2(17.0, 31.0));

    float cosTheta = dot(rayDir, frame->sun);
    float phase = lerp(0.25 / pi, phaseHG(cosTheta, 0.72), 0.85);
    const float3 warmSunTint = float3(1.08, 0.99, 0.86);
    float3 sunLight = env[9].rgb * warmSunTint;
    float transmittance = 1.0;
    float3 inScatter = float3(0, 0, 0);

    // These steps are dependent: each uses the transmittance left by the
    // preceding sample. Keep the loop rolled so the cascade selector and
    // matrix/texture lookup do not expand eight times in the pixel shader.
    // Rolling keeps the original jitter and sample order. The extinction
    // still applies with the sun down, when inScatter remains zero.
    [loop] for (int i = 0; i < steps; ++i)
    {
        float t = startDist + (float(i) + jitter) * dt;
        float3 pos = frame->eye + rayDir * t;
        // Clear architectural air: subtle sunlit shafts without lifting shadows or hazing far walls.
        float heightFade = exp(-max(pos.y - 0.5, 0.0) * 0.12);
        float sigmaT = 0.00055 * heightFade;
        float sunVis = (frame->sun.y > 0.01) ? sunVisibilityVolumetric(frame, pos) : 0.0;

        float3 scatter = sigmaT * (sunLight * (sunVis * phase * 0.38));
        float stepT = exp(-sigmaT * dt);
        inScatter += transmittance * scatter * ((1.0 - stepT) / max(sigmaT, 1e-5));
        transmittance *= stepT;
    }

    return radiance * transmittance + inScatter;
}

float3 directBrdf(float3 incident, float3 l, float3 n, float3 v, float nv,
    float rough, float a2, float3 f0, float3 diffuse, float3 compensation)
{
    float nl = saturate(dot(n, l));
    if (nl <= 0) return float3(0, 0, 0);
    float3 h = normalize(v + l);
    float nh = saturate(dot(n, h));
    float vh = saturate(dot(v, h));
    float3 fresnel = lerp(f0, float3(1), fresnelWeight(vh));
    // Energy-normalized Frostbite/Burley diffuse (Lagarde & de Rousiers 2014) strictly coupled
    // with (1 - F) * (1 - metallic) energy split and Turquin multiple-scattering GGX specular.
    float energyBias = lerp(0.0, 0.5, rough);
    float energyFactor = lerp(1.0, 1.0 / 1.51, rough);
    float fd90 = energyBias + 2.0 * vh * vh * rough;
    float fl = 1.0 + (fd90 - 1.0) * fresnelWeight(nl);
    float fv = 1.0 + (fd90 - 1.0) * fresnelWeight(nv);
    float3 diffuseBRDF = (1.0 - fresnel) * diffuse * (fl * fv * energyFactor / pi);
    float3 specular = fresnel * compensation * (ggx(nh, a2) * smithVisibility(nv, nl, a2));
    return (diffuseBRDF + specular) * incident * nl;
}

static const uint specGridX = 128;
static const uint specGridY = 64;
static const uint specGridZ = 128;
static const uint specMip1X = 64;
static const uint specMip1Y = 32;
static const uint specMip1Z = 64;

float4 sampleVoxelTrilinearPbr(float4* mip, uint3 dims, float3 p)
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

bool inSpecGrid(float3 cellPos)
{
    return all(cellPos >= 0.0) && cellPos.x < float(specGridX) && cellPos.y < float(specGridY) && cellPos.z < float(specGridZ);
}

// Compact 360-degree Specular Voxel Cone Trace (4 near mip0 + 4 far mip1 steps):
// reflects off-screen buildings, awnings, and streets behind the camera with low Forward-pass cost.
void traceSpecularVoxelCone(LightingFrame* frame, float3 worldPos, float3 geomN, float3 R, float rough, out float3 outRad, out float outOcc)
{
    float3 originCell = (worldPos + geomN * (frame->voxel_size * 0.90) - frame->grid_origin) / frame->voxel_size;
    float3 rad = float3(0, 0, 0);
    float occ = 0.0;
    float mipBias = saturate((rough - 0.14) * 2.5);

    const float nearDists[4] = { 1.1, 2.5, 4.4, 6.8 };
    [loop] for (int i = 0; i < 4; ++i)
    {
        float3 pos = originCell + R * nearDists[i];
        if (!inSpecGrid(pos)) break;
        float4 v = sampleVoxelTrilinearPbr(frame->voxel_mip0, uint3(specGridX, specGridY, specGridZ), pos - 0.5);
        if (mipBias > 0.15)
        {
            float4 v1 = sampleVoxelTrilinearPbr(frame->voxel_mip1, uint3(specMip1X, specMip1Y, specMip1Z), pos * 0.5 - 0.5);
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
            if (!inSpecGrid(pos)) break;
            float4 v = sampleVoxelTrilinearPbr(frame->voxel_mip1, uint3(specMip1X, specMip1Y, specMip1Z), pos * 0.5 - 0.5);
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

// Per-pixel normal-mapped Screen-Space Reflections for transparent glass (pbr_blend),
// raymarched against linear view-space depth in meters and sampled from the previous lit HDR frame.
void traceGlassSsr(LightingFrame* frame, ReflectionInfo* refl, float3 worldPos, float3 N, float3 R, float2 pixelPos, out float3 outRad, out float outConf)
{
    outRad = float3(0, 0, 0);
    outConf = 0.0;
    if ((refl->flags & 1u) == 0u || refl->depth_image == 0xffffffff || refl->color_image == 0xffffffff) return;

    float rayForward = dot(R, frame->view_direction);
    if (rayForward < -0.70) return;

    float2 sizeF = float2(frame->viewport.width, frame->viewport.height);
    int2 maxCoord = int2(int(frame->viewport.width) - 1, int(frame->viewport.height) - 1);
    float viewZ = max(dot(worldPos - frame->eye, frame->view_direction), 0.1);
    float3 rayOrigin = worldPos + N * max(0.03, viewZ * 0.005);
    float maxDist = clamp(viewZ * 2.5, 10.0, 42.0);
    float framePhase = frac(float(frame->frame_index & 63u) * 0.61803398875);
    float jitter = frac(ignPbr(pixelPos) + framePhase);

    const int steps = 22;
    float prevT = 0.0;
    [loop] for (int i = 0; i < steps; ++i)
    {
        float f = (float(i) + 0.2 + 0.8 * jitter) / float(steps);
        float t = maxDist * pow(f, 1.6);
        float stepLen = max(t - prevT, 0.05);
        float3 sampleWorld = rayOrigin + R * t;
        float4 clip = applyMatrix(frame->vp, float4(sampleWorld, 1.0));
        if (clip.w <= 1e-5) break;
        float3 ndc = clip.xyz / clip.w;
        float2 suv = ndc.xy * 0.5 + 0.5;
        if (any(suv < 0.0) || any(suv >= 1.0) || ndc.z <= 1e-6 || ndc.z >= 1.0) break;

        int2 px = clamp(int2(suv * sizeF), int2(0, 0), maxCoord);
        float sceneViewZ = sampledImages[refl->depth_image].Load(int3(px, 0)).x;
        if (sceneViewZ <= 0.001 || sceneViewZ >= 64000.0) { prevT = t; continue; }

        float rayViewZ = dot(sampleWorld - frame->eye, frame->view_direction);
        float delta = rayViewZ - sceneViewZ;
        float thickness = max(0.16, stepLen * 1.5 + sceneViewZ * 0.02);
        if (delta > 0.01 && delta < thickness)
        {
            float lo = prevT;
            float hi = t;
            float bestDelta = delta;
            [unroll] for (int b = 0; b < 4; ++b)
            {
                float mid = 0.5 * (lo + hi);
                float3 mw = rayOrigin + R * mid;
                float4 mc = applyMatrix(frame->vp, float4(mw, 1.0));
                if (mc.w <= 1e-5) break;
                float2 muv = (mc.xy / mc.w) * 0.5 + 0.5;
                if (any(muv < 0.0) || any(muv >= 1.0)) break;
                int2 mpx = clamp(int2(muv * sizeF), int2(0, 0), maxCoord);
                float mz = sampledImages[refl->depth_image].Load(int3(mpx, 0)).x;
                float rmz = dot(mw - frame->eye, frame->view_direction);
                if (mz > 0.001 && mz < 64000.0 && rmz > mz) { hi = mid; bestDelta = rmz - mz; } else lo = mid;
            }
            float3 hitWorld = rayOrigin + R * hi;
            float4 pClip = applyMatrix(frame->prev_vp, float4(hitWorld, 1.0));
            if (pClip.w > 1e-5)
            {
                float2 pUv = (pClip.xy / pClip.w) * 0.5 + 0.5;
                if (all(pUv > 0.002) && all(pUv < 0.998))
                {
                    outRad = max(sampledImages[refl->color_image].SampleLevel(globalSamplers[2], pUv, 0).rgb, 0.0) * hdrUnit;
                    float edgeDist = min(min(pUv.x, 1.0 - pUv.x), min(pUv.y, 1.0 - pUv.y));
                    float thickFade = 1.0 - smoothstep(thickness * 0.55, thickness, bestDelta);
                    outConf = saturate(smoothstep(0.0, 0.09, edgeDist) * thickFade * (1.0 - smoothstep(0.72, 1.0, hi / maxDist)) * smoothstep(-0.70, -0.15, rayForward));
                }
            }
            break;
        }
        prevT = t;
    }
}

#if TRANSPARENT_PASS
float3 sampleTransmissionBackdrop(LightingFrame* frame, float2 pixel, float3 world, float3 view,
    float3 internalRay, float path, float rough)
{
    float2 size = float2(frame->viewport.width, frame->viewport.height);
    float2 uv = pixel / size;
    if (path > 0.0)
    {
        // Both inputs are current-frame data. The projection difference cancels
        // camera jitter and gives a displacement from the rasterized pixel.
        float4 straight = applyMatrix(frame->vp, float4(world - view * path, 1.0));
        float4 bent = applyMatrix(frame->vp, float4(world + internalRay * path, 1.0));
        if (min(straight.w, bent.w) > 1e-5)
        {
            float2 candidate = uv + (bent.xy / bent.w - straight.xy / straight.w) * 0.5;
            if (all(candidate > 0.0) && all(candidate < 1.0))
            {
                int2 p = clamp(int2(candidate * size), int2(0), int2(size) - 1);
                float bgDepth = sampledImages[frame->reflection->depth_image].Load(int3(p, 0)).r;
                float glassDepth = dot(world - frame->eye, frame->view_direction);
                if (bgDepth > glassDepth + 0.001) uv = candidate;
            }
        }
    }
    uint slot = push.gtao_or_backdrop_image;
    float3 color = sampledImages[slot].SampleLevel(globalSamplers[2], uv, 0).rgb;
    if (rough <= 0.08) return color * hdrUnit;
    // Spend the extra taps only on rough transmission. The finite footprint
    // bounds the screen-space approximation to the local opaque background.
    float2 r = (14.0 * rough * rough) / size;
    color = color * 0.4
        + sampledImages[slot].SampleLevel(globalSamplers[2], uv + float2(r.x, 0), 0).rgb * 0.15
        + sampledImages[slot].SampleLevel(globalSamplers[2], uv - float2(r.x, 0), 0).rgb * 0.15
        + sampledImages[slot].SampleLevel(globalSamplers[2], uv + float2(0, r.y), 0).rgb * 0.15
        + sampledImages[slot].SampleLevel(globalSamplers[2], uv - float2(0, r.y), 0).rgb * 0.15;
    return color * hdrUnit;
}
#endif

[shader("fragment")]
[earlydepthstencil]
float4 sceneFragment(Varying input, bool front : SV_IsFrontFace) : SV_Target
{
    Surface surface = push.streams->surfaces[push.material_id];
    float mipBias = push.frame->mip_bias;
    float4 base = baseColorBias(surface, input, mipBias);
    if (surface.alpha == 1 && base.a < surface.cutoff) discard;
    float alpha = surface.alpha == 2 ? base.a : 1;
#if TRANSPARENT_PASS
    float transmission = surface.transmission;
    if (transmission > 0.0 && surface.transmission_map.image != 0xffffffff)
        transmission *= mapSampleBias(surface.transmission_map, input.uv, mipBias).r;
#endif

    float rough = surface.roughness;
    float metal = surface.metallic;
    if (surface.mr_map.image != 0xffffffff)
    {
        float2 mr = mapSampleBias(surface.mr_map, input.uv, mipBias).gb;
        rough *= mr.x;
        metal *= mr.y;
    }
    float3 geometricNormal = normalize(input.normal);
    float3 n = geometricNormal;
    if (surface.normal_map.image != 0xffffffff)
    {
        float3 map = mapSampleBias(surface.normal_map, input.uv, mipBias).xyz * 2 - 1;
        if (surface.normal_map.reconstruct_z != 0)
        {
            float xyLen2 = dot(map.xy, map.xy);
            if (xyLen2 > 0.98)
                map.xy *= rsqrt(xyLen2) * 0.98995;
            map.z = sqrt(saturate(1 - dot(map.xy, map.xy)));
        }
        map.xy *= surface.normal_scale * 1.28;
        // Gram-Schmidt orthonormalization guards against degenerate tangents and non-orthogonal interpolation.
        float3 orthoT = input.tangent.xyz - n * dot(n, input.tangent.xyz);
        float tLen2 = dot(orthoT, orthoT);
        if (tLen2 > 1e-8)
        {
            float3 t = orthoT * rsqrt(tLen2);
            float3 b = cross(n, t) * (input.tangent.w < 0 ? -1 : 1);
            n = normalize(t * map.x + b * map.y + n * map.z);
        }
    }
    if (!front) { n = -n; geometricNormal = -geometricNormal; }

    float ao = 1;
    if (surface.ao_map.image != 0xffffffff)
        ao = lerp(1, mapSampleBias(surface.ao_map, input.uv, mipBias).r, surface.occlusion_strength);
    float3 emission = surface.emission;
    if (surface.emission_map.image != 0xffffffff)
        emission *= mapSampleBias(surface.emission_map, input.uv, mipBias).rgb;

    switch (push.debug_view)
    {
        case 1: return float4(base.rgb, alpha);
        case 2: return float4(n * 0.5 + 0.5, alpha);
        case 3: return float4(rough.xxx, alpha);
        case 4: return float4(metal.xxx, alpha);
        case 5: return float4(ao.xxx, alpha);
        case 6: return float4(1 - exp(-max(emission, 0)), alpha);
        case 8: return float4(frac(input.uv.xy), 0, alpha);
    }
    if (push.debug_view == 7)
    {
        base.rgb = 1;
        metal = 0;
        emission = 0;
    }

    rough = clamp(rough, 0.045, 1.0);
    // Tokuyoshi & Kaplanyan (2019) Specular Anti-Aliasing from screen-space normal variance:
    // eliminates sub-pixel specular shimmering on distant metals & cobblestones without blurring textures.
    float3 dndu = ddx(n);
    float3 dndv = ddy(n);
    float normalVar = min(0.25 * (dot(dndu, dndu) + dot(dndv, dndv)), 0.18);
    rough = sqrt(clamp(rough * rough + normalVar, 0.002025, 1.0));
    float a2 = rough * rough * rough * rough;
    float3 v = push.frame->orthographic != 0 ? -push.frame->view_direction : normalize(push.frame->eye - input.world);
    float nv = max(dot(n, v), 1e-4);
    float3 f0 = lerp(float3(surface.dielectric_f0), base.rgb, metal);
    float2 dfg = dfgSample(nv, rough);
    // Directional single-scatter albedo for a perfectly reflecting surface.
    float energy = max(dfg.x + dfg.y, 1e-3);
    float3 compensation = 1 + f0 * (rcp(energy) - 1);
    float3 diffuse = base.rgb * (1 - metal);
    LightingFrame* frame = push.frame;
    float4* environment = frame->environment;
    uint cascade = cascadeFor(frame, input.world);
    float visibility = 0;
    // Skip expensive PCF shadow fetches on opaque faces turned strictly away from the sun.
    if (frame->sun.y > 0 && (surface.alpha == 1 || dot(geometricNormal, frame->sun) > -0.05 || push.debug_view == 9))
    {
        visibility = sunVisibility(cascade, input.world, geometricNormal, input.clip.xy);
        // Smooth cascade transition blend (inspired by nagakagachi/sample_project df_light_pass_ps).
        if (cascade < 3)
        {
            float z = dot(input.world - frame->eye, frame->view_direction);
            float splitNear = cascade == 0 ? 0.0 : (cascade == 1 ? frame->splits.x : frame->splits.y);
            float splitFar = cascade == 0 ? frame->splits.x : (cascade == 1 ? frame->splits.y : frame->splits.z);
            float blendBand = max((splitFar - splitNear) * 0.12, 0.5);
            float blendT = saturate((z - (splitFar - blendBand)) / blendBand);
            if (blendT > 0.001)
                visibility = lerp(visibility, sunVisibility(cascade + 1, input.world, geometricNormal, input.clip.xy), blendT);
        }
    }
    if (push.debug_view == 9)
    {
        const float3 colors[5] = { float3(1, 0.23, 0.21), float3(0.22, 1, 0.3),
            float3(0.26, 0.43, 1), float3(1, 0.77, 0.22), float3(0.35) };
        return float4(colors[cascade] * lerp(0.33, 0.9, visibility), alpha);
    }

    float gtaoVis = 1.0;
    float contactShadow = 1.0;
    float3 bentN = n;
#if !TRANSPARENT_PASS
    if (push.gtao_or_backdrop_image != 0xffffffff)
    {
        float4 gtaoData = sampledImages[push.gtao_or_backdrop_image].Load(int3(int2(input.clip.xy), 0));
        gtaoVis = saturate(gtaoData.z);
        contactShadow = saturate(gtaoData.w);
        float3 worldBent = octDecodeGtao(gtaoData.xy);
        // Blend shading normal gently toward bent normal so fine normal-map detail stays sharp and curved meshes never facet.
        bentN = normalize(lerp(n, worldBent, saturate(1.0 - gtaoVis) * 0.22));
    }
#endif

    float3 indirectIrr;
    float skyVis = 1.0;
    if (push.gi_image != 0xffffffff)
    {
        float4 giData = sampledImages[push.gi_image].Load(int3(int2(input.clip.xy), 0));
        indirectIrr = giData.rgb * hdrUnit;
        skyVis = saturate(giData.a);
    }
    else
    {
        // Evaluate the spherical-harmonic sky only as the fallback for
        // views without the traced GI texture. giData already includes sky
        // visibility, so adding the fallback here would count it twice.
        indirectIrr = sampleDiffuse(environment, bentN) * hdrUnit;
    }
    // Avoid double-occluding deep corners where Voxel GI already attenuates skylight;
    // add subtle normal-gradient micro-cavity for crisp cobblestone mortar & carved relief.
    float gtaoCurved = pow(gtaoVis, 1.15);
    float effectiveGtao = lerp(1.0, gtaoCurved, lerp(0.55, 1.0, skyVis));
    float normCavity = lerp(1.0, saturate(dot(n, geometricNormal) * 0.5 + 0.5), 0.22);
    float combinedAo = ao * effectiveGtao * normCavity;
    float3 diffuseAo = multiBounceAo(combinedAo, base.rgb);
    // Fdez-Aguera (2019) Multiple-Scattering PBR for IBL & Indirect GI:
    // recovers lost microfacet energy on rough metals/stone and conserves specular-diffuse coupling.
    float3 fssEss = f0 * dfg.x + dfg.y;
    float ess = dfg.x + dfg.y;
    float ems = max(1.0 - ess, 0.0);
    float3 favg = f0 + (1.0 - f0) / 21.0;
    float3 fms = fssEss * favg / max(1.0 - ems * favg, 1e-4);
    float3 fmsEms = fms * ems;
    float3 kD = diffuse * max(1.0 - (fssEss + fmsEms), 0.0);

    // Strictly energy-conserving Fdez-Aguera (2019) Multiple-Scattering Split-Sum IBL +
    // Hybrid Real-Time Reflections (Full-Res Hi-Z SSR -> 360-degree Specular VCT -> 64x64 Sky IBL).
    float3 giIrr = indirectIrr;
    float3 ambientDiffuse = giIrr * kD;
    float3 specDir = normalize(lerp(reflect(-v, n), bentN, rough * (1.0 - gtaoVis) * 0.45));
    float3 skySpec = sampleSpecular(environment, specDir, rough) * hdrUnit;

    float3 indirectSpecRadiance = lerp(giIrr, skySpec, lerp(skyVis, sqrt(skyVis), saturate(1.0 - rough * 1.5)));
#if TRANSPARENT_PASS
    bool wantSsr = false;
    bool wantSvct = transmission > 0.0 || rough <= 0.36 || (metal >= 0.45 && rough <= 0.60);
#else
    bool wantSsr = (metal >= 0.30 && rough <= 0.55) || (rough <= 0.35);
    bool wantSvct = (rough <= 0.36) || (metal >= 0.45 && rough <= 0.60);
#endif
    if (wantSsr || wantSvct)
    {
        ReflectionInfo* refl = frame->reflection;
        float3 ssrRad = float3(0, 0, 0);
        float ssrConf = 0.0;
#if TRANSPARENT_PASS
#if !USE_RAY_QUERY
        if (transmission > 0.0 && rough < 0.35)
        {
            traceGlassSsr(frame, refl, input.world, n, specDir, input.clip.xy, ssrRad, ssrConf);
            ssrConf *= (1.0 - smoothstep(0.24, 0.35, rough));
        }
#endif
#else
        if (wantSsr && refl->ssr_image != 0xffffffff && ((refl->flags & 5u) != 0u))
        {
            float4 ssrSample = sampledImages[refl->ssr_image].Load(int3(int2(input.clip.xy), 0));
            ssrRad = ssrSample.rgb * hdrUnit;
            ssrConf = saturate(ssrSample.a);
        }
#endif

        float3 envFallback = indirectSpecRadiance;
        bool wantForwardCone = wantSvct && ssrConf < 0.99;
#if !USE_RAY_QUERY && !TRANSPARENT_PASS
        // For opaque GTX pixels, a nonzero alpha marks a resolved compute sample. Its RGB
        // already includes the offscreen voxel/sky fallback; alpha only fades by roughness.
        // Frames without a valid compute sample still trace here.
        wantForwardCone = wantForwardCone && ssrConf == 0.0;
#endif
        if (wantForwardCone && (refl->flags & 2u) != 0u)
        {
            float3 svctRad;
            float svctOcc;
            traceSpecularVoxelCone(frame, input.world, geometricNormal, specDir, rough, svctRad, svctOcc);
            envFallback = svctRad + (1.0 - svctOcc) * skySpec;
        }
        indirectSpecRadiance = lerp(envFallback, ssrRad, ssrConf);
    }

    float3 ambientSpecular = indirectSpecRadiance * fssEss + giIrr * fmsEms;
    float specOcclusion = saturate(pow(nv + combinedAo, exp2(-16 * rough - 1)) - 1 + combinedAo);

    // Physical incandescent/frosted-glass emissive shading: true HDR white-gold filament core facing viewer,
    // colored glass rim at grazing angles -> triggers genuine soft PBR bloom without flat 2D neon stickers.
    float3 emissiveOut = float3(0, 0, 0);
    float emissivePeak = max(emission.r, max(emission.g, emission.b));
    if (emissivePeak > 1e-4)
    {
        float core = pow(saturate(nv), 1.35);
        float3 hotTint = float3(1.0, 0.88, 0.68) * emissivePeak;
        float3 shaped = lerp(emission, max(emission * 0.65, hotTint), 0.35 + 0.50 * core);
        emissiveOut = shaped * (hdrUnit * lerp(10.0, 120.0, core * core));
    }

    float3 result = emissiveOut + diffuseAo * ambientDiffuse + specOcclusion * ambientSpecular;

    // Lightweight Micro-Shadowing (Chan / Activision SIGGRAPH 2018) from AO + normal gradient:
    // adds crisp grounding in cobblestone seams, brick joints, and fine moldings under direct sun.
    float aperture = 2.0 * combinedAo * combinedAo;
    float microShadow = lerp(1.0, saturate(saturate(dot(n, frame->sun)) + aperture - 1.0), 0.52);

    // Exact physical CIE/Hillaire direct solar irradiance (environment[9].rgb) with CSM + contact + micro shadow.
    float3 sunIncident = environment[9].rgb * (visibility * contactShadow * microShadow);
#if USE_RAY_QUERY && !TRANSPARENT_PASS
    if (visibility > 0.01 && dot(geometricNormal, frame->sun) > 0.0)
        sunIncident *= rtTraceSunCaustics(push.streams, input.world, geometricNormal, frame->sun);
#endif
    result += directBrdf(sunIncident, frame->sun, n, v, nv, rough, a2, f0, diffuse, compensation);
    // Thin-leaf backlit translucency (SSS) for alpha-cutout foliage.
    if (surface.alpha == 1 && metal < 0.1)
    {
        float backNl = saturate(dot(-geometricNormal, frame->sun));
        result += diffuse * sunIncident * (backNl * 0.26 / pi);
    }
    for (uint i = 0; i < push.streams->light_count; ++i)
    {
        float3 l;
        float3 incident = irradiance(push.streams->lights[i], input.world, l);
        result += directBrdf(incident, l, n, v, nv, rough, a2, f0, diffuse, compensation);
    }
    // Direct Emissive Next Event Estimation (NEE): zero-seam 128-bit grid + soft area-light RTX / GTX shadows.
    if (push.streams->emissive_count > 0u)
    {
        float sunlitFactor = visibility * contactShadow * saturate(dot(n, frame->sun));
        result += evaluateEmissiveNee(
            frame, push.streams, frame->reflection,
            input.world, n, geometricNormal, v, nv, rough, f0, diffuse, compensation, sunlitFactor, combinedAo, input.clip.xy);
    }

    result = applyAerial(frame, input.clip.xy, input.world, result);
#if TRANSPARENT_PASS
    transmission = saturate(transmission) * (1.0 - metal);
    if (transmission > 0.0 && push.gtao_or_backdrop_image != 0xffffffff)
    {
        // Geometric coverage still controls fixed-function alpha blending.
        // Optical transmission is an energy mix inside the covered fragment.
        float3 glassN = dot(n, v) >= 0.0 ? n : -n;
        float nvGlass = saturate(dot(glassN, v));
        float ior = surface.ior;
        float safeIor = max(ior, 1.0);
        float fresnel = ior == 0.0 ? 1.0 : fresnelDielectric(nvGlass, 1.0, safeIor);
        float3 reflected = indirectSpecRadiance;
#if USE_RAY_QUERY
        float rayWeight = 1.0 - smoothstep(0.10, 0.42, rough);
        uint4 shadowSlots = uint4(push.shadows[0], push.shadows[1], push.shadows[2], push.shadows[3]);
        if (rayWeight > 0.0 && fresnel > 0.0)
        {
            bool hit;
            float3 ray = reflect(-v, glassN);
            float3 spec = rtTraceReflection(frame, push.streams, shadowSlots, input.world + geometricNormal * 0.008, ray, 0.015, 55.0, rough, hit);
            reflected = lerp(reflected, spec, rayWeight);
        }
#endif

        float3 optical = applyAerial(frame, input.clip.xy, input.world, fresnel * reflected + emissiveOut);
        if (fresnel < 1.0)
        {
            float thickness = surface.thickness;
            if (thickness > 0.0 && surface.thickness_map.image != 0xffffffff)
                thickness *= mapSampleBias(surface.thickness_map, input.uv, mipBias).g;
            float3 internalRay = -v;
            float path = 0.0;
            if (thickness > 0.0)
            {
                // Convert the separation between parallel local planes to
                // world units. This also handles nonuniform model scale.
                Matrix model = push.streams->placements[push.instance_id].world;
                float3 localPlaneNormal = float3(dot(glassN, model.c0.xyz), dot(glassN, model.c1.xyz), dot(glassN, model.c2.xyz));
                internalRay = refract(-v, glassN, rcp(safeIor));
                if (dot(internalRay, internalRay) < 1e-6) internalRay = -v;
                path = thickness * length(localPlaneNormal) / max(0.15, -dot(glassN, internalRay));
            }
            float3 background = sampleTransmissionBackdrop(frame, input.clip.xy, input.world, v, internalRay, path, rough);
            float4 thinTint = surface.thin_transmission_tint;
            float3 tint = thickness > 0.0 ? volumeAttenuation(surface.attenuation, path) : lerp(thinTint.rgb, saturate(base.rgb), thinTint.w);
#if USE_RAY_QUERY
            if (path > 0.0 && rayWeight > 0.0)
            {
                float exitPath;
                float3 exitNormal;
                if (rtVolumeExit(push.streams, push.instance_id, push.material_id, input.world, internalRay, max(0.05, path * 4.0), exitPath, exitNormal))
                {
                    float3 exitPos = input.world + internalRay * exitPath;
                    float3 exitRay = refract(internalRay, exitNormal, safeIor);
                    float exitWeight = 1.0 - fresnelDielectric(saturate(dot(exitNormal, -internalRay)), safeIor, 1.0);
                    bool tirHit;
                    float3 tirDir = reflect(internalRay, exitNormal);
                    float3 internalRefl = rtTraceReflection(frame, push.streams, shadowSlots, exitPos + exitNormal * 0.002, tirDir, 0.001, 55.0, rough, tirHit);
                    tint = volumeAttenuation(surface.attenuation, lerp(path, exitPath, rayWeight));
                    if (dot(exitRay, exitRay) > 1e-6 && exitWeight > 0.0)
                    {
                        bool hit;
                        float3 traced = rtTraceReflection(frame, push.streams, shadowSlots, exitPos + exitRay * 0.002, exitRay, 0.001, 55.0, rough, hit);
                        background = lerp(background, lerp(internalRefl, traced, exitWeight), rayWeight);
                    }
                    else
                    {
                        // True internal reflection at the exit interface (TIR).
                        background = lerp(background, internalRefl, rayWeight);
                    }
                }
            }
#endif
            optical += (1.0 - fresnel) * background * tint;
        }
        result = lerp(result, optical, transmission);
    }
#endif
    return float4(min(result / hdrUnit, 65504), alpha);
}

struct LineVarying
{
    float4 clip : SV_Position;
    float3 color : TEXCOORD0;
};

[shader("vertex")]
LineVarying linesVertex(uint index : SV_VertexID)
{
    DebugVertex vertex = push.streams->lines[index];
    LineVarying result;
    result.clip = transform(push.vp, float4(vertex.position, 1));
    result.color = vertex.color;
    return result;
}

[shader("fragment")]
float4 linesFragment(LineVarying input) : SV_Target
{
    return float4(input.color * (push.debug_view == 0 || push.debug_view == 7 ? 12000 / hdrUnit : 1), 1);
}
