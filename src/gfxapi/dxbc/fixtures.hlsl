cbuffer Frame : register(b0)
{
    float4x4 mvp;
    float4 tint;
};

struct VSIn
{
    float3 pos : POSITION;
    float4 color : COLOR;
};

struct VSOut
{
    float4 pos : SV_Position;
    float4 color : COLOR;
};

VSOut vs_main(VSIn i)
{
    VSOut o;
    o.pos = mul(float4(i.pos, 1.0), mvp);
    o.color = i.color;
    return o;
}

float4 ps_main(VSOut i) : SV_Target
{
    return i.color * tint;
}

Texture2D tex : register(t0);
SamplerState smp : register(s0);

float4 ps_tex(VSOut i) : SV_Target
{
    float4 c = tex.Sample(smp, i.color.xy);
    if (c.a < 0.5)
        discard;
    float s = 0;
    [loop] for (int k = 0; k < 4; k++)
        s += c[k] * (k + 1);
    return float4(c.rgb * tint.rgb, frac(s));
}

float4 ps_int(VSOut i) : SV_Target
{
    uint x = (uint)(i.color.x * 255.0);
    int y = (int)(i.color.y * 255.0) - 128;
    uint m = (x << 3) ^ (x >> 1) | 7u;
    int d = y / 3;
    return float4(m / 255.0, d / 127.0, abs(y) / 128.0, (x & 1u) ? 1.0 : 0.0);
}

// Early returns: inside an if, and inside a loop (ret inside flow).
float4 ps_early(VSOut i) : SV_Target
{
    if (i.color.r > 0.75)
        return float4(1, 0, 0, 1);
    float4 acc = 0;
    [loop] for (int k = 0; k < 8; k++) {
        acc += i.color * 0.125;
        if (acc.g > i.color.b * 0.5)
            return acc;
    }
    return float4(0, 0, 1, 1);
}

// A pixel shader reading a structured buffer (t1): the entry the colour's
// red names, times the tint.
StructuredBuffer<float4> sb : register(t1);

float4 ps_sbuf(VSOut i) : SV_Target
{
    return sb[(uint)(i.color.x * 3.0 + 0.5)] * tint;
}

// The RTX's texture unit's forms: a 2D array's comparisons (one at a
// texel offset), a mipmapped texture at a level between two, a texel of
// its second level fetched (ld, at an offset), and a cube map across a
// face's edges (its taps fetched through the unit, the filter the
// program's).
Texture2DArray<float> shadow : register(t0);
SamplerComparisonState cmp : register(s0);
Texture2D mipped : register(t1);
SamplerState lin : register(s1);
TextureCube sky : register(t2);

float4 ps_unit(VSOut i) : SV_Target
{
    float2 uv = i.color.xy;
    float s = shadow.SampleCmpLevelZero(cmp, float3(uv, 1), 0.5);
    s += shadow.SampleCmpLevelZero(cmp, float3(uv, 2), 0.5, int2(1, -1));
    float4 m = mipped.SampleLevel(lin, uv, 0.5);
    float4 t = mipped.Load(int3(uv * 4.0, 1), int2(1, 0));
    float4 c = sky.SampleLevel(lin, float3(1.0, uv.y * 2.4 - 1.2, uv.x * 2.4 - 1.2), 0);
    return float4(s * 0.5, m.g, m.b * 0.5 + t.r * 0.5, t.g * 0.5 + c.r * 0.25 + c.b * 0.25);
}

// Implicit levels of detail (derivatives across the quad): the mipmapped
// texture minified (16 repeats over the target: four texels a pixel, level
// 2), once in straight code and once under an if (a constant's, every quad
// one way): both read level 2.
float4 ps_grad(VSOut i) : SV_Target
{
    float a = mipped.Sample(lin, i.color.xy * 16.0).r;
    float b = 0;
    [branch] if (tint.w > 0.5)
        b = mipped.Sample(lin, i.color.yx * 16.0).r;
    return float4(a, b, 0, 1);
}

// A vertex shader reading an input register by a computed index (v[r0.x]):
// v0 the position, v1 the colour; the colour out picked by the
// position's z.
void vs_rel(float4 v[2] : POSITION, out float4 oc : COLOR, out float4 opos : SV_Position)
{
    opos = float4(v[0].xyz, 1);
    uint i = v[0].z > 0.25 ? 1 : 0;
    oc = v[i];
}

// A pixel shader indexing an immediate constant buffer of 100 entries
// (icb[r0.x]): the colour's red picks the entry k, k / 99 in red and
// (99 - k) / 99 in green.
static const float ramp[100] = {
    0.0 / 99, 1.0 / 99, 2.0 / 99, 3.0 / 99, 4.0 / 99, 5.0 / 99, 6.0 / 99, 7.0 / 99, 8.0 / 99, 9.0 / 99,
    10.0 / 99, 11.0 / 99, 12.0 / 99, 13.0 / 99, 14.0 / 99, 15.0 / 99, 16.0 / 99, 17.0 / 99, 18.0 / 99, 19.0 / 99,
    20.0 / 99, 21.0 / 99, 22.0 / 99, 23.0 / 99, 24.0 / 99, 25.0 / 99, 26.0 / 99, 27.0 / 99, 28.0 / 99, 29.0 / 99,
    30.0 / 99, 31.0 / 99, 32.0 / 99, 33.0 / 99, 34.0 / 99, 35.0 / 99, 36.0 / 99, 37.0 / 99, 38.0 / 99, 39.0 / 99,
    40.0 / 99, 41.0 / 99, 42.0 / 99, 43.0 / 99, 44.0 / 99, 45.0 / 99, 46.0 / 99, 47.0 / 99, 48.0 / 99, 49.0 / 99,
    50.0 / 99, 51.0 / 99, 52.0 / 99, 53.0 / 99, 54.0 / 99, 55.0 / 99, 56.0 / 99, 57.0 / 99, 58.0 / 99, 59.0 / 99,
    60.0 / 99, 61.0 / 99, 62.0 / 99, 63.0 / 99, 64.0 / 99, 65.0 / 99, 66.0 / 99, 67.0 / 99, 68.0 / 99, 69.0 / 99,
    70.0 / 99, 71.0 / 99, 72.0 / 99, 73.0 / 99, 74.0 / 99, 75.0 / 99, 76.0 / 99, 77.0 / 99, 78.0 / 99, 79.0 / 99,
    80.0 / 99, 81.0 / 99, 82.0 / 99, 83.0 / 99, 84.0 / 99, 85.0 / 99, 86.0 / 99, 87.0 / 99, 88.0 / 99, 89.0 / 99,
    90.0 / 99, 91.0 / 99, 92.0 / 99, 93.0 / 99, 94.0 / 99, 95.0 / 99, 96.0 / 99, 97.0 / 99, 98.0 / 99, 99.0 / 99,
};

float4 ps_icb(float4 pos : SV_Position, float4 c : COLOR) : SV_Target
{
    uint k = (uint)(c.x * 99.0 + 0.5);
    return float4(ramp[k], ramp[99 - k], 0, 1);
}
