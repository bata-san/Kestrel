static const float2 positions[3] = {
    float2(-0.5, 0.5),
    float2(0.5, 0.5),
    float2(0.0, -0.5),
};

[shader("vertex")]
float4 vertexMain(uint vertex : SV_VertexID) : SV_Position
{
    return float4(positions[vertex], 0.0, 1.0);
}

[shader("fragment")]
float4 fragmentMain(float4 position : SV_Position) : SV_Target
{
    if (all(uint2(position.xy) == uint2(128, 128)))
        printf("Kestrel triangle fragment");
    return float4(1.0, 128.0 / 255.0, 0.0, 1.0);
}
