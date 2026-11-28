#ifndef KESTREL_SKY_COMMON
#define KESTREL_SKY_COMMON

static const float skyPi = 3.141592653589793;
static const uint2 skySize = uint2(192, 108);
static const uint3 aerialSize = uint3(32, 24, 24);
static const float aerialFar = 32000;
static const uint cubeSize = 64;
static const uint cubeLevels = 7;
static const uint environmentOffset = 10;

float4 applyMatrix(Matrix m, float4 v)
{
    return m.c0 * v.x + m.c1 * v.y + m.c2 * v.z + m.c3 * v.w;
}

float3 unproject(LightingFrame* frame, float2 uv, float depth)
{
    float4 p = applyMatrix(frame->inverse_vp, float4(uv * 2 - 1, depth, 1));
    return p.xyz / p.w;
}

float3 viewRay(LightingFrame* frame, float2 uv)
{
    return frame->orthographic != 0 ? frame->view_direction : normalize(unproject(frame, uv, 1) - frame->eye);
}

float4 sampleTable(float4* table, uint2 size, float2 uv)
{
    float2 p = clamp(uv * size - 0.5, 0, float2(size - 1));
    uint2 i = uint2(p);
    uint2 j = min(i + 1, size - 1);
    return lerp(lerp(table[i.y * size.x + i.x], table[i.y * size.x + j.x], frac(p.x)),
        lerp(table[j.y * size.x + i.x], table[j.y * size.x + j.x], frac(p.x)), frac(p.y));
}

float3 skyTangent(float3 left, float3 right)
{
    // Harmonic mean of same-sign slopes preserves monotonicity.
    return select(left * right > 0,
        sign(left) * 2 * abs(left * right) / max(abs(left) + abs(right), 1e-12), float3(0));
}

float3 sampleSky(float4* table, float2 uv)
{
    float2 p = clamp(uv * skySize - 0.5, 0, float2(skySize - 1));
    uint2 i = uint2(p);
    uint x1 = min(i.x + 1, skySize.x - 1);
    float3 samples[4];
    [unroll] for (int j = 0; j < 4; ++j)
    {
        uint row = uint(clamp(int(i.y) + j - 1, 0, int(skySize.y) - 1)) * skySize.x;
        samples[j] = lerp(table[row + i.x].rgb, table[row + x1].rgb, frac(p.x));
    }
    // C1 interpolation in elevation avoids contour bands at LUT row boundaries.
    float3 delta = samples[2] - samples[1];
    float3 m0 = skyTangent(samples[1] - samples[0], delta);
    float3 m1 = skyTangent(delta, samples[3] - samples[2]);
    float t = frac(p.y);
    return samples[1] + t * (m0 + t * (3 * delta - 2 * m0 - m1 + t * (m0 + m1 - 2 * delta)));
}

// The sky-view parameterization concentrates samples near the horizon.
float2 skyCoordinate(float3 direction, float3 sun)
{
    float azimuth = atan2(direction.z, direction.x) - atan2(sun.z, sun.x);
    float elevation = asin(clamp(direction.y, -1, 1)) / (skyPi * 0.5);
    return float2(abs(frac(azimuth / (2 * skyPi) + 0.5) * 2 - 1), 0.5 + 0.5 * sign(elevation) * sqrt(abs(elevation)));
}

float3 cubeDirection(uint face, float2 uv)
{
    float2 p = uv * 2 - 1;
    switch (face)
    {
        case 0: return normalize(float3(1, -p.y, -p.x));
        case 1: return normalize(float3(-1, -p.y, p.x));
        case 2: return normalize(float3(p.x, 1, p.y));
        case 3: return normalize(float3(p.x, -1, -p.y));
        case 4: return normalize(float3(p.x, -p.y, 1));
        default: return normalize(float3(-p.x, -p.y, -1));
    }
}

float3 cubeSample(float4* cube, uint size, float3 d)
{
    float3 a = abs(d);
    uint face;
    float2 p;
    if (a.x >= a.y && a.x >= a.z)
    {
        face = d.x > 0 ? 0 : 1;
        p = float2(d.x > 0 ? -d.z : d.z, -d.y) / a.x;
    }
    else if (a.y >= a.z)
    {
        face = d.y > 0 ? 2 : 3;
        p = float2(d.x, d.y > 0 ? d.z : -d.z) / a.y;
    }
    else
    {
        face = d.z > 0 ? 4 : 5;
        p = float2(d.z > 0 ? d.x : -d.x, -d.y) / a.z;
    }
    return sampleTable(cube + face * size * size, uint2(size), p * 0.5 + 0.5).rgb;
}

uint cubeOffset(uint level)
{
    return environmentOffset + 6 * (cubeSize * cubeSize * 4 - ((cubeSize * cubeSize * 4) >> (2 * level))) / 3;
}

float3 sampleSpecular(float4* environment, float3 direction, float roughness)
{
    float mip = roughness * (cubeLevels - 1);
    uint a = uint(mip);
    uint b = min(a + 1, cubeLevels - 1);
    return lerp(cubeSample(environment + cubeOffset(a), cubeSize >> a, direction),
        cubeSample(environment + cubeOffset(b), cubeSize >> b, direction), frac(mip));
}

float shBasis(uint band, float3 n)
{
    switch (band)
    {
        case 0: return 0.28209479;
        case 1: return 0.48860251 * n.y;
        case 2: return 0.48860251 * n.z;
        case 3: return 0.48860251 * n.x;
        case 4: return 1.09254843 * n.x * n.y;
        case 5: return 1.09254843 * n.y * n.z;
        case 6: return 0.31539157 * (3 * n.z * n.z - 1);
        case 7: return 1.09254843 * n.x * n.z;
        default: return 0.54627422 * (n.x * n.x - n.y * n.y);
    }
}

float3 sampleDiffuse(float4* environment, float3 n)
{
    float3 result = 0;
    [unroll] for (uint i = 0; i < 9; ++i)
        result += environment[i].rgb * shBasis(i, n);
    return max(result, 0);
}

AerialSample sampleAerialSlice(AerialSample* volume, float2 p, uint z)
{
    uint2 i = uint2(p);
    uint2 j = min(i + 1, aerialSize.xy - 1);
    uint offset = z * aerialSize.x * aerialSize.y;
    AerialSample a = volume[offset + i.y * aerialSize.x + i.x];
    AerialSample b = volume[offset + i.y * aerialSize.x + j.x];
    AerialSample c = volume[offset + j.y * aerialSize.x + i.x];
    AerialSample d = volume[offset + j.y * aerialSize.x + j.x];
    AerialSample result;
    result.radiance = lerp(lerp(a.radiance, b.radiance, frac(p.x)), lerp(c.radiance, d.radiance, frac(p.x)), frac(p.y));
    result.transmittance = lerp(lerp(a.transmittance, b.transmittance, frac(p.x)), lerp(c.transmittance, d.transmittance, frac(p.x)), frac(p.y));
    return result;
}

float3 applyAerial(LightingFrame* frame, float2 pixel, float3 world, float3 radiance)
{
    float3 delta = world - frame->eye;
    float distance = frame->orthographic != 0 ? dot(delta, frame->view_direction) - frame->near_plane : length(delta);
    // Keep foreground and street/courtyard scale (0..32m) crystal clear like a clean-air daylight renderer;
    // gently introduce subtle physical aerial perspective for distant architecture (>32m).
    float strength = smoothstep(32.0, 260.0, distance) * 0.22;
    if (strength <= 1e-4) return radiance;
    float slice1Dist = aerialFar / float((aerialSize.z - 1) * (aerialSize.z - 1));
    float slice = distance < slice1Dist
        ? (distance / slice1Dist)
        : (sqrt(saturate(distance / aerialFar)) * (aerialSize.z - 1));
    float2 p = clamp(pixel / float2(frame->viewport.width, frame->viewport.height) * aerialSize.xy - 0.5, 0, aerialSize.xy - 1);
    AerialSample a = sampleAerialSlice(frame->aerial, p, uint(slice));
    AerialSample b = sampleAerialSlice(frame->aerial, p, min(uint(slice) + 1, aerialSize.z - 1));
    float3 aerialColor = radiance * lerp(a.transmittance.rgb, b.transmittance.rgb, frac(slice)) + lerp(a.radiance.rgb, b.radiance.rgb, frac(slice));
    return lerp(radiance, aerialColor, strength);
}

#endif
