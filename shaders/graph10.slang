#include "gpu_types.slang"

[[vk::binding(1, 0)]] [[vk::image_format("rgba8")]] RWTexture2D<float4> outputs[];
[[vk::binding(3, 0)]] Texture2D<float4> inputs[];

[[vk::push_constant]] ConstantBuffer<PostPush> post;

float3 loadSource(uint2 xy)
{
    uint2 size = uint2(post.input_size.width, post.input_size.height);
    return inputs[NonUniformResourceIndex(post.source)].Load(int3(min(xy, size - 1), 0)).rgb;
}

[shader("compute")]
[numthreads(8, 8, 1)]
void computeMain(uint3 id : SV_DispatchThreadID)
{
    uint2 xy = id.xy;
    if (any(xy >= uint2(post.output_size.width, post.output_size.height)))
        return;

    float3 color;
    if (post.mode == 1)
    {
        uint2 p = xy * 2;
        color = (loadSource(p) + loadSource(p + uint2(1, 0))
            + loadSource(p + uint2(0, 1)) + loadSource(p + uint2(1, 1))) * 0.25;
    }
    else if (post.mode == 2)
    {
        color = loadSource(xy / 2);
    }
    else
    {
        bool reducedSource = post.input_size.width != post.output_size.width
            || post.input_size.height != post.output_size.height;
        // Glow uses the sixth mip. This is the same nearest lookup as six successive /2 steps.
        color = loadSource(reducedSource ? xy / 64 : xy);
        if (post.mode == 0)
            color = max(color - 0.35, 0.0);
        else
            color = inputs[NonUniformResourceIndex(post.base)].Load(int3(xy, 0)).rgb + color * 0.65;
    }
    outputs[NonUniformResourceIndex(post.destination)][xy] = float4(color, 1.0);
}

[shader("vertex")]
float4 vertexMain(uint id : SV_VertexID) : SV_Position
{
    return float4(float2((id << 1) & 2, id & 2) * 2 - 1, 0, 1);
}

[shader("fragment")]
float4 fragmentMain(float4 position : SV_Position) : SV_Target
{
    float3 color = loadSource(uint2(position.xy));
    return float4(color / (color + 0.7), 1.0);
}

