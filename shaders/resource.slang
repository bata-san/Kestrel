[[vk::binding(0, 0)]] ByteAddressBuffer storageBuffers[];
[[vk::binding(1, 0)]] RWTexture2D<float4> storageImages[];
[[vk::binding(2, 0)]] SamplerState globalSamplers[];
[[vk::binding(3, 0)]] Texture2D<float4> sampledImages[];

struct Resource
{
    static float4 sample(uint textureIndex, uint samplerIndex, float2 uv)
    {
        return sampledImages[NonUniformResourceIndex(textureIndex)].Sample(
            globalSamplers[NonUniformResourceIndex(samplerIndex)], uv);
    }

    static float4 sampleBias(uint textureIndex, uint samplerIndex, float2 uv, float bias)
    {
        return sampledImages[NonUniformResourceIndex(textureIndex)].SampleBias(
            globalSamplers[NonUniformResourceIndex(samplerIndex)], uv, bias);
    }

    static uint loadBuffer(uint bufferIndex, uint byteOffset)
    {
        return storageBuffers[NonUniformResourceIndex(bufferIndex)].Load(byteOffset);
    }
};
