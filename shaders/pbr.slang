#include "gpu_types.slang"
#include "resource.slang"
#include "pbr_brdf.slang"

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
    float3 n = normalize(input.normal);
    if (surface.normal_map.image != 0xffffffff)
    {
        float3 map = mapSample(surface.normal_map, input.uv).xyz * 2 - 1;
        if (surface.normal_map.reconstruct_z != 0)
            map.z = sqrt(saturate(1 - dot(map.xy, map.xy)));
        map.xy *= surface.normal_scale;
        float3 t = normalize(input.tangent.xyz);
        float3 b = cross(n, t) * (input.tangent.w < 0 ? -1 : 1);
        n = normalize(t * map.x + b * map.y + n * map.z);
    }
    if (!front) n = -n;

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

    rough = clamp(rough, 0.045, 1);
    float a2 = rough * rough * rough * rough;
    float3 v = push.orthographic != 0 ? -push.view_direction : normalize(push.eye - input.world);
    float nv = max(dot(n, v), 1e-4);
    float3 f0 = lerp(float3(0.04), base.rgb, metal);
    float2 dfg = dfgSample(nv, rough);
    // Directional single-scatter albedo for a perfectly reflecting surface.
    float energy = max(dfg.x + dfg.y, 1e-3);
    float3 compensation = 1 + f0 * (rcp(energy) - 1);
    float3 diffuse = base.rgb * (1 - metal);
    const float3 ground = float3(370, 290, 225);
    const float3 sky = float3(1500, 1920, 2800);
    float3 ambientDiffuse = lerp(ground, sky, n.y * 0.5 + 0.5) * diffuse * (1 - f0);
    float reflectionY = lerp(reflect(-v, n).y, n.y, rough * rough);
    float3 ambientSpecular = lerp(ground, sky, reflectionY * 0.5 + 0.5) * (f0 * dfg.x + dfg.y) * compensation;
    float3 result = emission + ao * (ambientDiffuse + ambientSpecular);
    for (uint i = 0; i < push.streams->light_count; ++i)
    {
        float3 l;
        float3 incident = irradiance(push.streams->lights[i], input.world, l);
        float nl = saturate(dot(n, l));
        if (nl <= 0) continue;
        float3 h = normalize(v + l);
        float nh = saturate(dot(n, h));
        float3 fresnel = lerp(f0, float3(1), fresnelWeight(dot(v, h)));
        float3 diffuseBRDF = (1 - fresnel) * diffuse / pi;
        float3 specular = fresnel * compensation * (ggx(nh, a2) * smithVisibility(nv, nl, a2));
        result += (diffuseBRDF + specular) * incident * nl;
    }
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
