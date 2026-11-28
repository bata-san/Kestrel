#include "gpu_types.slang"
#include "resource.slang"
#include "pbr_brdf.slang"
#include "sky_common.slang"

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

float4 baseColor(Surface surface, Varying input)
{
    float4 base = surface.base * input.color;
    if (surface.base_map.image != 0xffffffff)
        base *= mapSample(surface.base_map, input.uv);
    return base;
}

[shader("fragment")]
void maskFragment(Varying input)
{
    Surface surface = push.streams->surfaces[push.material_id];
    if (surface.alpha == 1 && baseColor(surface, input).a < surface.cutoff) discard;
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
    float3 offset = geometricNormal * frame->texels[cascade] * (0.45 + 1.45 * sqrt(1 - nl * nl));
    float3 clip = applyMatrix(vp, float4(world + offset, 1)).xyz;
    float2 uv = clip.xy * 0.5 + 0.5;
    if (any(uv < 0) || any(uv >= 1) || clip.z < 0 || clip.z > 1) return 1;

    // The unrotated Vogel disk is a constant: for index i, radius is
    // sqrt((i + 0.5) / 8) and angle is i * 2.39996323. Rotate this disk once
    // per fragment instead of evaluating sin and cos separately at each tap.
    // The sample order, count, reversed-Z comparison and cascade-specific
    // radius remain part of the filter. Float reassociation can move a tap
    // across a texel edge after floor(), so compare shadow silhouettes with
    // TAA settled whenever changing the table or rotation.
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
    int maxTexel = int(frame->shadow_size) - 1;
    float radiusTexels = lerp(1.85, 1.15, saturate(float(cascade) * 0.35));
    float rotAngle = ignPbr(pixelPos) * 2.0 * pi;
    float2 dx = float2(cos(rotAngle), sin(rotAngle)) * radiusTexels;
    float2 dy = float2(-dx.y, dx.x);
    float2 center = uv * sizeF;
    float visible = 0.0;
    uint slot = NonUniformResourceIndex(push.shadows[cascade]);
    [unroll] for (int i = 0; i < 8; ++i)
    {
        float2 offset = disk[i].x * dx + disk[i].y * dy;
        int2 p = clamp(int2(floor(center + offset)), int2(0, 0), int2(maxTexel, maxTexel));
        float depth = sampledImages[slot].Load(int3(p, 0)).x;
        visible += float(clip.z + 0.000035 >= depth);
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
        // Clear architectural air: near-zero ambient fog lift keeps blacks deep while sunlit shafts glow.
        float heightFade = exp(-max(pos.y - 0.5, 0.0) * 0.10);
        float sigmaT = 0.0011 * heightFade;
        float sunVis = (frame->sun.y > 0.01) ? sunVisibilityVolumetric(frame, pos) : 0.0;

        float3 scatter = sigmaT * (sunLight * (sunVis * phase * 0.38));
        float stepT = exp(-sigmaT * dt);
        inScatter += transmittance * scatter * ((1.0 - stepT) / max(sigmaT, 1e-5));
        transmittance *= stepT;
    }

    return radiance * transmittance + inScatter;
}

float hash21(float2 p)
{
    p = frac(p * float2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return frac(p.x * p.y);
}

float valueNoise2D(float2 p)
{
    float2 i = floor(p);
    float2 f = frac(p);
    f = f * f * (3.0 - 2.0 * f);
    float a = hash21(i);
    float b = hash21(i + float2(1, 0));
    float c = hash21(i + float2(0, 1));
    float d = hash21(i + float2(1, 1));
    return lerp(lerp(a, b, f.x), lerp(c, d, f.x), f.y);
}

float3 directBrdf(float3 incident, float3 l, float3 n, float3 v, float nv,
    float rough, float a2, float3 f0, float3 diffuse, float3 compensation, float clothMask)
{
    float rawNl = dot(n, l);
    float nl = saturate(rawNl);
    float3 outColor = float3(0, 0, 0);

    // Soft wrap diffuse & view-dependent backlit subsurface translucency for fabric/velvet curtains.
    if (clothMask > 0.01)
    {
        float wrapNl = saturate((rawNl + 0.32) / 1.32);
        float backLight = pow(saturate(dot(v, -l + n * 0.40)), 3.0);
        float3 sss = diffuse * (backLight * 0.24 + max(wrapNl - nl, 0.0) * 0.55) / pi;
        outColor += sss * incident * clothMask;
    }

    if (nl <= 0) return outColor;
    float3 h = normalize(v + l);
    float nh = saturate(dot(n, h));
    float vh = saturate(dot(v, h));
    float3 fresnel = lerp(f0, float3(1), fresnelWeight(vh));
    // Burley / Disney roughness-aware retro-reflective diffuse (energy-normalized).
    float fd90 = 0.5 + 2.0 * rough * vh * vh;
    float fl = 1.0 + (fd90 - 1.0) * fresnelWeight(nl);
    float fv = 1.0 + (fd90 - 1.0) * fresnelWeight(nv);
    float3 diffuseBRDF = (1.0 - fresnel) * diffuse * (fl * fv / pi);
    // Turquin / Fdez-Aguera multiple-scattering GGX specular compensation.
    float3 specular = fresnel * compensation * (ggx(nh, a2) * smithVisibility(nv, nl, a2));
    return outColor + (diffuseBRDF + specular) * incident * nl;
}

[shader("fragment")]
[earlydepthstencil]
float4 sceneFragment(Varying input, bool front : SV_IsFrontFace) : SV_Target
{
    Surface surface = push.streams->surfaces[push.material_id];
    float4 base = baseColor(surface, input);
    if (surface.alpha == 1 && base.a < surface.cutoff) discard;
    float alpha = surface.alpha == 2 ? base.a : 1;

    float rough = surface.roughness;
    float metal = surface.metallic;
    if (surface.mr_map.image != 0xffffffff)
    {
        float2 mr = mapSample(surface.mr_map, input.uv).gb;
        rough *= mr.x;
        metal *= mr.y;
    }
    float3 geometricNormal = normalize(input.normal);
    float3 n = geometricNormal;
    if (surface.normal_map.image != 0xffffffff)
    {
        float3 map = mapSample(surface.normal_map, input.uv).xyz * 2 - 1;
        if (surface.normal_map.reconstruct_z != 0)
            map.z = sqrt(saturate(1 - dot(map.xy, map.xy)));
        map.xy *= surface.normal_scale * 1.15;
        float3 t = normalize(input.tangent.xyz);
        float3 b = cross(n, t) * (input.tangent.w < 0 ? -1 : 1);
        n = normalize(t * map.x + b * map.y + n * map.z);
    }
    if (!front) { n = -n; geometricNormal = -geometricNormal; }

    float ao = 1;
    if (surface.ao_map.image != 0xffffffff)
        ao = lerp(1, mapSample(surface.ao_map, input.uv).r, surface.occlusion_strength);
    float3 emission = surface.emission;
    if (surface.emission_map.image != 0xffffffff)
        emission *= mapSample(surface.emission_map, input.uv).rgb;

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

    // Subtle world-space micro-roughness variation on stone floors adds realistic wear & reflection depth.
    float floorMask = saturate((abs(geometricNormal.y) - 0.78) / 0.22) * (1.0 - metal);
    if (floorMask > 0.01)
    {
        float n1 = valueNoise2D(input.world.xz * 0.65);
        float n2 = valueNoise2D(input.world.xz * 2.85 + 13.7);
        float wear = (n1 * 0.65 + n2 * 0.35) - 0.5;
        rough = clamp(rough + wear * 0.26 * floorMask, 0.16, 0.92);
    }
    rough = clamp(rough, 0.045, 1);
    float a2 = rough * rough * rough * rough;
    float3 v = push.frame->orthographic != 0 ? -push.frame->view_direction : normalize(push.frame->eye - input.world);
    float nv = max(dot(n, v), 1e-4);
    float3 f0 = lerp(float3(0.04), base.rgb, metal);
    float2 dfg = dfgSample(nv, rough);
    // Directional single-scatter albedo for a perfectly reflecting surface.
    float energy = max(dfg.x + dfg.y, 1e-3);
    float3 compensation = 1 + f0 * (rcp(energy) - 1);
    float3 diffuse = base.rgb * (1 - metal);
    LightingFrame* frame = push.frame;
    float4* environment = frame->environment;
    uint cascade = cascadeFor(frame, input.world);
    float visibility = 1;
    // Both mapped normals and back-lit cloth can receive sunlight; retain occlusion for geometric backfaces.
    if (frame->sun.y > 0)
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
    if (push.gtao_image != 0xffffffff)
    {
        float4 gtaoData = sampledImages[push.gtao_image].Load(int3(int2(input.clip.xy), 0));
        gtaoVis = saturate(gtaoData.z);
        contactShadow = saturate(gtaoData.w);
        float3 worldBent = octDecodeGtao(gtaoData.xy);
        // Blend shading normal toward bent normal proportional to occlusion so fine normal-map detail stays sharp.
        bentN = normalize(lerp(n, worldBent, saturate(1.0 - gtaoVis) * 0.30));
    }

    float combinedAo = ao * gtaoVis;
    float3 diffuseAo = multiBounceAo(combinedAo, base.rgb);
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
    // Fdez-Aguera (2019) Multiple-Scattering PBR for IBL & Indirect GI:
    // recovers lost microfacet energy on rough metals/stone and conserves specular-diffuse coupling.
    // The forward pass mixes local voxel radiance with sky reflection using
    // skyVis. Diffuse and specular intentionally share the local GI scale.
    // Check glossy floors and curtains independently when testing changes:
    // a negligible average error can hide a localized shadow-edge shift.
    float3 fssEss = f0 * dfg.x + dfg.y;
    float ess = dfg.x + dfg.y;
    float ems = max(1.0 - ess, 0.0);
    float3 favg = f0 + (1.0 - f0) / 21.0;
    float3 fms = fssEss * favg / max(1.0 - ems * favg, 1e-4);
    float3 fmsEms = fms * ems;
    float3 kD = diffuse * max(1.0 - (fssEss + fmsEms), 0.0);

    // Deep chiaroscuro + warm/cool color temperature split:
    // restrain shadowed GI/skylight (0.36x) with cool blue skylight tint while boosting golden sunlight (2.20x)
    // to maximize dynamic range and crisp light-vs-shadow separation.
    float normalRelief = 0.48 + 0.52 * saturate(dot(n, bentN));
    float3 coolShadowTint = lerp(float3(0.88, 0.95, 1.11), float3(0.78, 0.91, 1.19), skyVis);
    float3 giIrr = indirectIrr * (0.36 * normalRelief) * coolShadowTint;
    float3 ambientDiffuse = giIrr * kD;
    float3 specDir = normalize(lerp(reflect(-v, n), bentN, rough * (1.0 - gtaoVis) * 0.5));
    float3 skySpec = sampleSpecular(environment, specDir, rough) * hdrUnit * float3(0.82, 0.93, 1.16);
    // Replace occluded sky reflection with local bounced GI radiance so shaded metals & stone stay grounded.
    float3 indirectSpecRadiance = lerp(giIrr * lerp(0.50, 0.95, rough), skySpec * 0.54, skyVis);
    float3 ambientSpecular = indirectSpecRadiance * fssEss + giIrr * fmsEms;
    float specOcclusion = saturate(pow(nv + combinedAo, exp2(-16 * rough - 1)) - 1 + combinedAo);
    float3 result = emission + diffuseAo * ambientDiffuse + specOcclusion * ambientSpecular;

    // Identify soft cloth/fabric surfaces (rough non-metallic vertical/draped geometry) for wrap + SSS + sheen.
    float clothMask = saturate((rough - 0.62) / 0.30) * (1.0 - metal) * (1.0 - floorMask);
    const float3 warmSunTint = float3(1.08, 0.99, 0.86);
    result += directBrdf(environment[9].rgb * warmSunTint * (2.20 * visibility * contactShadow), frame->sun, n, v, nv, rough, a2, f0, diffuse, compensation, clothMask);
    for (uint i = 0; i < push.streams->light_count; ++i)
    {
        float3 l;
        float3 incident = irradiance(push.streams->lights[i], input.world, l);
        result += directBrdf(incident, l, n, v, nv, rough, a2, f0, diffuse, compensation, clothMask);
    }
    // Charlie microfiber grazing sheen softens hard polygonal curtain folds into plush velvet.
    float sheenFresnel = pow(saturate(1.0 - nv), 3.5);
    result += diffuseAo * giIrr * lerp(base.rgb, float3(1.0), 0.30) * (clothMask * sheenFresnel * 0.22);

    result = applyAerial(frame, input.clip.xy, input.world, result);
    if (push.debug_view == 0)
        result = applyLocalAtmosphere(frame, environment, input.clip.xy, input.world, result);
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
