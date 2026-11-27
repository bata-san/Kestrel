static const float pi = 3.14159265359;
static const uint dfgSize = 64;

float smithVisibility(float nv, float nl, float a2)
{
    float gv = nl * sqrt(nv * nv * (1 - a2) + a2);
    float gl = nv * sqrt(nl * nl * (1 - a2) + a2);
    return 0.5 / max(gv + gl, 1e-7);
}

float fresnelWeight(float cosine)
{
    float x = 1 - saturate(cosine);
    return x * x * x * x * x;
}

float ggx(float nh, float a2)
{
    float n2 = nh * nh;
    float denominator = (1 - n2) + n2 * a2;
    return a2 / (pi * denominator * denominator);
}
