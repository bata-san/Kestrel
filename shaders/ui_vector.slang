#include "gpu_types.slang"

[[vk::push_constant]] ConstantBuffer<UiVectorPush> push;

struct UiVectorVarying
{
    float4 clip : SV_Position;
    float4 color : TEXCOORD0;
};

[shader("vertex")]
UiVectorVarying uiVectorVertex(uint vertex_id : SV_VertexID)
{
    UiVectorVertex v = push.vertices[vertex_id];
    float2 ndc = (v.pos / max(push.viewport, float2(1.0, 1.0))) * 2.0 - 1.0;

    UiVectorVarying o;
    o.clip = float4(ndc.x, ndc.y, 0.0, 1.0);
    o.color = v.color;
    return o;
}

[shader("fragment")]
float4 uiVectorFragment(UiVectorVarying input) : SV_Target
{
    if (input.color.a <= 1e-4) discard;
    return input.color;
}
