#include "resource.slang"

struct Vertex
{
    float4 position;
    float4 surface;
};

struct Instance
{
    float3 center;
    uint image;
};

struct Draw
{
    Vertex* vertices;
    Instance* instances;
    uint* meshIndices;
    float inverseAspect;
    uint samplerIndex;
};

[[vk::push_constant]] ConstantBuffer<Draw> drawData;

struct Varyings
{
    float4 position : SV_Position;
    float2 uv : TEXCOORD0;
    nointerpolation float brightness : TEXCOORD1;
    nointerpolation uint image : TEXCOORD2;
};

[shader("vertex")]
Varyings vertexMain(uint vertexID : SV_VertexID, uint instanceID : SV_InstanceID)
{
    Vertex vertex = drawData.vertices[drawData.meshIndices[vertexID]];
    Instance instance = drawData.instances[instanceID];
    float3 world = vertex.position.xyz + instance.center;
    Varyings output;
    // Infinite far plane, near = 1. Clip depth / W is therefore 1 / view Z.
    output.position = float4(world.x * (2.0 * drawData.inverseAspect), world.y * 2.0, 1.0, world.z);
    output.uv = vertex.surface.xy;
    output.brightness = vertex.surface.z;
    output.image = instance.image;
    return output;
}

[shader("fragment")]
float4 fragmentMain(Varyings input) : SV_Target
{
    float4 color = Resource.sample(input.image, drawData.samplerIndex, input.uv);
    return float4(color.rgb * input.brightness, 1.0);
}
