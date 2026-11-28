#include "gpu_types.slang"
#include "resource.slang"

[[vk::push_constant]] ConstantBuffer<ExposurePush> exposure;
static const uint binCount = 256;
static const float minLog = -12;
static const float logRange = 32;

[shader("compute")]
[numthreads(256, 1, 1)]
void clearHistogram(uint thread : SV_GroupIndex)
{
    exposure.histogram[thread] = 0;
}

groupshared uint localHistogram[binCount];

[shader("compute")]
[numthreads(16, 16, 1)]
void buildHistogram(uint3 id : SV_DispatchThreadID, uint thread : SV_GroupIndex)
{
    localHistogram[thread] = 0;
    GroupMemoryBarrierWithGroupSync();
    if (id.x < exposure.size.width && id.y < exposure.size.height)
    {
        float3 color = sampledImages[exposure.image].Load(int3(id.xy, 0)).rgb;
        float luminance = dot(color, float3(0.2126, 0.7152, 0.0722)) * hdrUnit;
        float logLum = log2(max(luminance, exp2(minLog)));
        uint bin = min(uint(saturate((logLum - minLog) / logRange) * binCount), binCount - 1);
        InterlockedAdd(localHistogram[bin], 1);
    }
    GroupMemoryBarrierWithGroupSync();
    uint count = localHistogram[thread];
    if (count != 0)
        InterlockedAdd(exposure.histogram[thread], count);
}

[shader("compute")]
[numthreads(1, 1, 1)]
void adaptExposure()
{
    float total = float(exposure.size.width * exposure.size.height);
    float first = total * 0.18;
    float last = total * 0.96;
    float prefix = 0;
    float sum = 0;
    uint peak = 1;
    for (uint i = 0; i < binCount; ++i)
    {
        uint bin = exposure.histogram[i];
        peak = max(peak, bin);
        float end = prefix + bin;
        float count = max(0, min(last, end) - max(first, prefix));
        sum += count * (minLog + (i + 0.5) * (logRange / binCount));
        prefix = end;
    }
    // Highlight-weighted metering preserves crisp sunlit stone/cobblestones while keeping shadows deep.
    float target = sum / max(last - first, 1) - log2(1.2 * 0.135);
    float2 state = *exposure.adapted;
    float speed = target > state.x ? 3.0 : 1.0;
    *exposure.adapted = float2(state.y == 0 ? target : lerp(state.x, target, 1 - exp(-speed * exposure.delta_seconds)), peak);
}
