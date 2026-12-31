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

/// Soft cloud shade (black, low alpha) for a white screen; `strength` is the darkest alpha.
/// Each octave is half as strong, half as wide and twice as fast.
[[ stitchable ]] half4 clouds(float2 position, half4 color, float time, float strength) {
    float3 p = float3(position / 320, time / 16);   // 320 pt and 16 s per cloud
    float sum = noise(p) + noise(p * 2 + 17.3) / 2 + noise(p * 4 + 41.7) / 4;
    float cloud = smoothstep(-0.7, 0.7, sum);

    // One 8-bit step of grain, so the faint gradients don't show bands.
    float grain = (float(hash(int3(int2(position * 3), 0)) & 1023) / 1023 - 0.5) / 255;
    return half4(0, 0, 0, half(max(0.0, strength * cloud + grain)));
}
