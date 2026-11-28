#include "gpu_types.slang"
#include "sky_common.slang"

[[vk::push_constant]] ConstantBuffer<AtmospherePush> atmosphere;

// Earth defaults in inverse kilometers. Ozone is a triangular layer centered at 25 km.
static const float groundRadius = 6360;
static const float topRadius = 6460;
static const float3 rayleigh = float3(0.005802, 0.013558, 0.033100);
static const float mie = 0.003996;
static const float mieExtinction = 0.004440;
static const float3 ozone = float3(0.000650, 0.001881, 0.000085);
static const float groundAlbedo = 0.15;
static const float sunLux = 130000;
static const float sunDiskCos = 0.99998918;
static const float sunSolidAngle = 0.00006799;
static const uint2 transSize = uint2(256, 64);
static const uint2 scatterSize = uint2(32);

float topDistance(float r, float mu)
{
    return max(0, -r * mu + sqrt(max(0, topRadius * topRadius - r * r * (1 - mu * mu))));
}

float groundDistance(float r, float mu)
{
    float discriminant = groundRadius * groundRadius - r * r * (1 - mu * mu);
    return mu < 0 && discriminant >= 0 ? max(0, -r * mu - sqrt(discriminant)) : -1;
}

void medium(float altitude, out float3 r, out float m, out float3 extinction)
{
    altitude = max(0, altitude);
    r = rayleigh * exp(-altitude / 8);
    float md = exp(-altitude / 1.2);
    m = mie * md;
    extinction = r + mieExtinction * md + ozone * saturate(1 - abs(altitude - 25) / 15);
}

float2 transCoordinate(float r, float mu)
{
    float h = sqrt(topRadius * topRadius - groundRadius * groundRadius);
    float rho = sqrt(max(0, r * r - groundRadius * groundRadius));
    float d = topDistance(r, mu);
    float minimum = topRadius - r;
    return float2((d - minimum) / max(rho + h - minimum, 1e-5), rho / h);
}

float3 towardSun(float r, float mu)
{
    if (groundDistance(r, mu) >= 0) return 0;
    return sampleTable(atmosphere.transmittance, transSize, transCoordinate(r, mu)).rgb;
}

float3 stepIntegral(float3 extinction, float stepLength)
{
    return (1 - exp(-extinction * stepLength)) / max(extinction, 1e-8);
}

void integrate(float3 origin, float3 ray, float distance, uint steps, bool multiple,
    out float3 radiance, out float3 transmittance, out float3 scatteredFraction)
{
    radiance = 0;
    transmittance = 1;
    scatteredFraction = 0;
    float cosine = dot(ray, atmosphere.sun);
    float rayleighPhase = 3 / (16 * skyPi) * (1 + cosine * cosine);
    const float g = 0.8;
    float miePhase = (1 - g * g) / (4 * skyPi * pow(1 + g * g - 2 * g * cosine, 1.5));
    float stepLength = distance / steps;
    for (uint i = 0; i < steps; ++i)
    {
        float3 position = origin + ray * (i + 0.5) * stepLength;
        float r = length(position);
        float mu = dot(position, atmosphere.sun) / r;
        float altitude = r - groundRadius;
        float3 rScatter, extinction;
        float mScatter;
        medium(altitude, rScatter, mScatter, extinction);
        float3 weight = transmittance * stepIntegral(extinction, stepLength);
        float3 source = towardSun(r, mu) * (rScatter * rayleighPhase + mScatter * miePhase);
        if (multiple)
            source += sampleTable(atmosphere.scattering, scatterSize, float2(mu * 0.5 + 0.5, altitude / (topRadius - groundRadius))).rgb * (rScatter + mScatter);
        radiance += weight * source;
        scatteredFraction += weight * (rScatter + mScatter);
        transmittance *= exp(-extinction * stepLength);
    }
}

[shader("compute")]
[numthreads(8, 8, 1)]
void generateTransmittance(uint3 id : SV_DispatchThreadID)
{
    float2 uv = (id.xy + 0.5) / transSize;
    float h = sqrt(topRadius * topRadius - groundRadius * groundRadius);
    float rho = uv.y * h;
    float r = sqrt(groundRadius * groundRadius + rho * rho);
    float d = lerp(topRadius - r, rho + h, uv.x);
    float mu = clamp((topRadius * topRadius - r * r - d * d) / (2 * r * d), -1, 1);
    float3 opticalDepth = 0;
    for (uint i = 0; i < 48; ++i)
    {
        float t = (i + 0.5) * d / 48;
        float altitude = sqrt(r * r + t * t + 2 * r * t * mu) - groundRadius;
        float3 rs, extinction;
        float ms;
        medium(altitude, rs, ms, extinction);
        opticalDepth += extinction * (d / 48);
    }
    atmosphere.transmittance[id.y * transSize.x + id.x] = float4(exp(-opticalDepth), 1);
}

// Hillaire 2020: estimate the isotropic higher orders with L2 / (1 - f_ms).
[shader("compute")]
[numthreads(8, 8, 1)]
void generateScattering(uint3 id : SV_DispatchThreadID)
{
    float2 uv = (id.xy + 0.5) / scatterSize;
    float r = lerp(groundRadius, topRadius, uv.y);
    float muSun = uv.x * 2 - 1;
    float3 sun = float3(sqrt(1 - muSun * muSun), muSun, 0);
    float3 l2 = 0;
    float3 fraction = 0;
    const uint count = 32;
    for (uint i = 0; i < count; ++i)
    {
        float y = 1 - (i + 0.5) * 2 / count;
        float phi = i * 2.39996323;
        float3 d = float3(cos(phi) * sqrt(1 - y * y), y, sin(phi) * sqrt(1 - y * y));
        float ground = groundDistance(r, y);
        float distance = ground >= 0 ? ground : topDistance(r, y);
        float3 tr = 1;
        float3 origin = float3(0, r, 0);
        float stepLength = distance / 16;
        for (uint j = 0; j < 16; ++j)
        {
            float3 p = origin + d * (j + 0.5) * stepLength;
            float radius = length(p);
            float3 rs, extinction;
            float ms;
            medium(radius - groundRadius, rs, ms, extinction);
            float3 weight = tr * (rs + ms) * stepIntegral(extinction, stepLength);
            l2 += weight * towardSun(radius, dot(p, sun) / radius) / (4 * skyPi);
            fraction += weight;
            tr *= exp(-extinction * stepLength);
        }
        if (ground >= 0)
        {
            float solarCos = dot(normalize(origin + d * distance), sun);
            l2 += tr * towardSun(groundRadius + 0.01, solarCos) * saturate(solarCos) * groundAlbedo / skyPi;
        }
    }
    atmosphere.scattering[id.y * scatterSize.x + id.x] = float4(l2 / max(count - fraction, 0.01), 1);
}

[shader("compute")]
[numthreads(8, 4, 1)]
void generateSkyView(uint3 id : SV_DispatchThreadID)
{
    float2 uv = (id.xy + 0.5) / skySize;
    float angle = uv.x * skyPi + atan2(atmosphere.sun.z, atmosphere.sun.x);
    float v = uv.y * 2 - 1;
    float elevation = sign(v) * v * v * skyPi * 0.5;
    float3 d = float3(cos(angle) * cos(elevation), sin(elevation), sin(angle) * cos(elevation));
    float r = groundRadius + atmosphere.altitude;
    float ground = groundDistance(r, d.y);
    float distance = ground >= 0 ? ground : topDistance(r, d.y);
    float3 l, tr, ignored;
    float3 origin = float3(0, r, 0);
    integrate(origin, d, distance, 32, true, l, tr, ignored);
    if (ground >= 0)
    {
        float cosine = dot(normalize(origin + distance * d), atmosphere.sun);
        l += tr * (towardSun(groundRadius + 0.01, cosine) * saturate(cosine) / skyPi +
            sampleTable(atmosphere.scattering, scatterSize, float2(cosine * 0.5 + 0.5, 0)).rgb) * groundAlbedo;
    }
    atmosphere.sky[id.y * skySize.x + id.x] = float4(l * sunLux / hdrUnit, 1);
}

[shader("compute")]
[numthreads(8, 8, 1)]
void generateSkyCube(uint3 id : SV_DispatchThreadID)
{
    float3 direction = cubeDirection(id.z, (id.xy + 0.5) / cubeSize);
    float3 sky = sampleSky(atmosphere.sky, skyCoordinate(direction, atmosphere.sun));
    // Shape the IBL cubemap with realistic urban/outdoor reflection contrast (without altering visible drawSky):
    // dark shadowed lower ground and a subtle architectural skyline horizon band let chrome, lacquer,
    // and vertical glass windows reflect crisp bright-sky vs dark-street contrast instead of uniform white haze.
    float az = atan2(direction.z, direction.x);
    float skylineH = 0.14 + 0.05 * sin(az * 3.0 + 0.7) + 0.03 * cos(az * 7.0 - 1.1);
    float skyOpen = smoothstep(skylineH - 0.08, skylineH + 0.14, direction.y);
    float groundFade = smoothstep(-0.22, 0.06, direction.y);
    float horizonShade = lerp(0.14, lerp(0.28, 1.0, skyOpen), groundFade);
    sky *= horizonShade;
    // Smooth physical solar corona highlight so glossy paint, glass, and chrome reflect crisp sun glints.
    float sunCos = saturate(dot(direction, atmosphere.sun));
    float corona = pow(sunCos, 160.0) * 18.0 + pow(sunCos, 700.0) * 65.0;
    if (atmosphere.sun.y > 0.0)
        sky += towardSun(groundRadius + 0.002, atmosphere.sun.y) * (corona * sunLux / (hdrUnit * 24.0));
    atmosphere.cube[(id.z * cubeSize + id.y) * cubeSize + id.x] = float4(sky, 1);
}

groupshared float3 diffusePartial[32];

void reduceDiffuse(uint band, uint tid, float3 sum)
{
    diffusePartial[tid] = sum;
    GroupMemoryBarrierWithGroupSync();
    for (uint stride = 16; stride > 0; stride >>= 1)
    {
        if (tid < stride) diffusePartial[tid] += diffusePartial[tid + stride];
        GroupMemoryBarrierWithGroupSync();
    }
    if (tid == 0)
    {
        float convolution = band == 0 ? 1 : (band < 4 ? 2.0 / 3.0 : 0.25);
        atmosphere.environment[band] = float4(diffusePartial[0] * convolution, 0);
        if (band == 0)
            atmosphere.environment[9] = float4(sunLux * towardSun(groundRadius + 0.002, atmosphere.sun.y), 0);
    }
}

[shader("compute")]
[numthreads(32, 1, 1)]
void projectDiffuse(uint3 group : SV_GroupID, uint tid : SV_GroupIndex)
{
    uint band = group.x;
    float3 sum = 0;
    for (uint i = tid; i < 6 * cubeSize * cubeSize; i += 32)
    {
        uint2 xy = uint2(i % cubeSize, (i / cubeSize) % cubeSize);
        float2 uv = (xy + 0.5) / cubeSize;
        float3 direction = cubeDirection(i / (cubeSize * cubeSize), uv);
        float2 p = uv * 2 - 1;
        float solidAngle = 4.0 / (cubeSize * cubeSize * pow(1 + dot(p, p), 1.5));
        sum += atmosphere.cube[i].rgb * shBasis(band, direction) * solidAngle;
    }
    reduceDiffuse(band, tid, sum);
}

[shader("compute")]
[numthreads(8, 8, 1)]
void prefilterSpecular(uint3 id : SV_DispatchThreadID)
{
    uint face = id.z % 6;
    uint level = id.z / 6;
    uint size = cubeSize >> level;
    if (any(id.xy >= size)) return;
    uint index = cubeOffset(level) + (face * size + id.y) * size + id.x;
    if (level == 0)
    {
        atmosphere.environment[index] = atmosphere.cube[index - environmentOffset];
        return;
    }
    float roughness = float(level) / (cubeLevels - 1);
    float a2 = pow(roughness, 4);
    float3 n = cubeDirection(face, (id.xy + 0.5) / size);
    float3 t = normalize(cross(abs(n.y) > 0.99 ? float3(1, 0, 0) : float3(0, 1, 0), n));
    float3 b = cross(n, t);
    float3 sum = 0;
    float weight = 0;
    for (uint i = 0; i < 64; ++i)
    {
        float u = (i + 0.5) / 64;
        float phi = 2 * skyPi * float(reversebits(i)) * 2.3283064365386963e-10;
        float nh = sqrt((1 - u) / (1 + (a2 - 1) * u));
        float st = sqrt(saturate(1 - nh * nh));
        float3 h = n * nh + st * (t * cos(phi) + b * sin(phi));
        float3 l = 2 * nh * h - n;
        float nl = saturate(dot(n, l));
        if (nl > 0)
        {
            sum += cubeSample(atmosphere.cube, cubeSize, l) * nl;
            weight += nl;
        }
    }
    atmosphere.environment[index] = float4(sum / max(weight, 1e-6), 1);
}

[shader("compute")]
[numthreads(8, 8, 1)]
void generateAerial(uint3 id : SV_DispatchThreadID)
{
    float2 uv = (id.xy + 0.5) / aerialSize.xy;
    float3 ray = viewRay(atmosphere.frame, uv);
    float slice = float(id.z) / (aerialSize.z - 1);
    float3 start = atmosphere.frame->orthographic != 0 ? unproject(atmosphere.frame, uv, 1) : atmosphere.frame->eye;
    float3 origin = float3(0, groundRadius + clamp(start.y * 0.001, 0.002, 99.9), 0);
    float distance = aerialFar * 0.001 * slice * slice;
    float ground = groundDistance(origin.y, ray.y);
    if (ground >= 0) distance = min(distance, ground);
    distance = min(distance, topDistance(origin.y, ray.y));
    float3 l, tr, ignored;
    integrate(origin, ray, distance, 12, true, l, tr, ignored);
    AerialSample result;
    result.radiance = float4(l * sunLux, 0);
    result.transmittance = float4(tr, 1);
    atmosphere.aerial[(id.z * aerialSize.y + id.y) * aerialSize.x + id.x] = result;
}

[shader("fragment")]
[earlydepthstencil]
float4 drawSky(float4 pixel : SV_Position) : SV_Target
{
    if (atmosphere.debug_view != 0 && atmosphere.debug_view != 7)
        return float4(0, 0, 0, 1);
    float2 uv = pixel.xy / float2(atmosphere.frame->viewport.width, atmosphere.frame->viewport.height);
    float3 ray = viewRay(atmosphere.frame, uv);
    float3 color = sampleSky(atmosphere.sky, skyCoordinate(ray, atmosphere.sun));
    if (dot(ray, atmosphere.sun) >= sunDiskCos)
        color += towardSun(groundRadius + atmosphere.altitude, ray.y) * sunLux / (sunSolidAngle * hdrUnit);
    return float4(min(color, 65504), 1);
}


// The headless test samples the generated LUT through the runtime solar lookup.
[shader("compute")]
[numthreads(1, 1, 1)]
void probeAtmosphere()
{
    float r = groundRadius + 0.002;
    atmosphere.environment[0] = float4(towardSun(r, 1), 0);
    atmosphere.environment[1] = float4(towardSun(r, 0), 0);
    atmosphere.environment[2] = float4(towardSun(r, -0.1) * sunLux, 0);
    atmosphere.environment[3] = float4(towardSun(r, 1) * sunLux, 0);
    // Compare the one-sided radiance slopes at each sky-side texel center.
    // The finite difference stays inside one cell and bypasses HDR and post.
    const float3 luma = float3(0.2126, 0.7152, 0.0722);
    const float epsilon = 1.0 / 64;
    float4 result = 0;
    for (uint x = 0; x < skySize.x; x += 24)
    {
        for (uint y = skySize.y / 2 + 2; y < skySize.y - 2; ++y)
        {
            float2 uv = (float2(x, y) + 0.5) / skySize;
            float2 dy = float2(0, epsilon / skySize.y);
            float a = dot(sampleSky(atmosphere.sky, uv - dy), luma);
            float b = dot(sampleSky(atmosphere.sky, uv), luma);
            float c = dot(sampleSky(atmosphere.sky, uv + dy), luma);
            float jump = abs((c - b) - (b - a)) / (epsilon * max(0.0001, b));
            if (jump > result.x) result = float4(jump, x, y, b);
        }
    }
    atmosphere.environment[4] = result;
}
