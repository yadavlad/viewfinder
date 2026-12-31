#include <metal_stdlib>
using namespace metal;

static uint hash(int3 p) {
    uint n = uint(p.x) * 73856093u ^ uint(p.y) * 19349663u ^ uint(p.z) * 83492791u;
    n = (n ^ (n >> 13)) * 1274126177u;
    return n ^ (n >> 16);
}

/// Smooth 3D gradient noise, about -0.7...0.7.
static float noise(float3 p) {
    float3 cell = floor(p);
    float3 f = p - cell;
    float sum = 0;
    for (int i = 0; i < 8; i++) {
        float3 corner = float3(i & 1, (i >> 1) & 1, i >> 2);
        float3 d = f - corner;
        float3 w = 1 - abs(d);
        w = w * w * w * (w * (w * 6 - 15) + 10);
        uint h = hash(int3(cell + corner));
        float3 gradient = float3(h & 1023, (h >> 10) & 1023, (h >> 20) & 1023) / 511.5 - 1;
        sum += w.x * w.y * w.z * dot(gradient, d);
    }
    return sum;
}

/// Opaque, pale blue cloud texture. It drifts and swirls as `phase` grows; its contrast stays the same.
[[ stitchable ]] half4 clouds(float2 position, half4 color, float phase) {
    float2 p = position / 360 + phase * float2(0.35, -0.5);   // 360 pt per cloud, slow drift
    float2 swirl = float2(noise(float3(p, phase * 0.5)), noise(float3(p + 17.3, phase * 0.5)));
    float cloud = noise(float3(p + swirl, phase * 0.25));
    float3 blue = mix(float3(0.8, 0.922, 1), float3(0.996, 1, 1), smoothstep(-0.45, 0.45, cloud));   // #CCEBFF to #FEFFFF

    // One 8-bit step of grain, so the faint gradients don't show bands.
    blue += (float(hash(int3(int2(position * 3), 0)) & 1023) / 1023 - 0.5) / 255;
    return half4(half3(blue), 1);
}
