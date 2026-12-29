#include <metal_stdlib>
using namespace metal;

// Layouts must match CloudUniforms and LineVertex in PointRenderer.swift.
struct CloudUniforms {
    float4x4 transform;  // portrait camera space (x right, y down, z forward) to clip space
    float4 intrinsics;   // fx, fy, cx, cy in depth-map pixels
    float2 depthSize;    // landscape sensor size
    uint2 grid;          // points along the sensor's long and short sides
    float focalPixels;   // focal length of the virtual camera in output pixels
    float nearZ;
    float farZ;
    uint palette;        // 0 = white, 1 = cold (rear), 2 = warm (front)
};

struct LineVertex {
    float4 position;
    float4 color;
};

struct PointOut {
    float4 position [[position]];
    float size [[point_size]];
    float3 color;
};

static float3 gradient(float t, float3 a, float3 b, float3 c, float3 d) {
    t = saturate(t) * 3;
    if (t < 1) { return mix(a, b, t); }
    if (t < 2) { return mix(b, c, t - 1); }
    return mix(c, d, t - 2);
}

static float3 paletteColor(uint palette, float t) {
    switch (palette) {
        case 1: return gradient(t, float3(0.75, 0.95, 0.25), float3(0.15, 0.80, 0.55),
                                float3(0.16, 0.45, 0.75), float3(0.35, 0.15, 0.60));
        case 2: return gradient(t, float3(1.00, 0.90, 0.45), float3(1.00, 0.50, 0.35),
                                float3(0.90, 0.25, 0.45), float3(0.40, 0.12, 0.55));
        default: return float3(mix(1.0, 0.3, t));
    }
}

vertex PointOut pointVertex(uint id [[vertex_id]],
                            constant CloudUniforms &u [[buffer(0)]],
                            texture2d<float, access::read> depth [[texture(0)]]) {
    PointOut out;
    out.position = float4(2, 2, 2, 1);
    out.size = 0;
    out.color = float3(0);

    float2 cell = float2(id % u.grid.x, id / u.grid.x);
    float2 pixel = (cell + 0.5) / float2(u.grid) * u.depthSize;
    float z = depth.read(uint2(pixel)).r;
    // Fast math may drop isfinite(), so look at the bits.
    bool isInvalid = (as_type<uint>(z) & 0x7f800000u) == 0x7f800000u;
    if (isInvalid || z < 0.05 || z > u.farZ) { return out; }

    // The sensor is landscape; turn it 90 degrees clockwise into portrait space.
    float sensorX = (pixel.x - u.intrinsics.z) / u.intrinsics.x * z;
    float sensorY = (pixel.y - u.intrinsics.w) / u.intrinsics.y * z;
    float4 clip = u.transform * float4(-sensorY, sensorX, z, 1);
    if (clip.w < 0.05) { return out; }

    // Size follows the real gap between neighbouring samples, so that the dots never merge.
    float gap = z / u.intrinsics.y * u.depthSize.y / float(u.grid.y);
    out.position = clip;
    out.size = clamp(gap * u.focalPixels / clip.w * 0.6, 1.5, 40.0);
    out.color = paletteColor(u.palette, saturate((z - u.nearZ) / max(u.farZ - u.nearZ, 0.01)));
    return out;
}

fragment float4 pointFragment(PointOut in [[stage_in]], float2 at [[point_coord]]) {
    if (length(at - 0.5) > 0.5) { discard_fragment(); }
    return float4(in.color, 1);
}

struct LineOut {
    float4 position [[position]];
    float4 color;
};

vertex LineOut lineVertex(uint id [[vertex_id]],
                          constant LineVertex *lines [[buffer(0)]],
                          constant float4x4 &transform [[buffer(1)]]) {
    LineOut out;
    out.position = transform * lines[id].position;
    out.color = lines[id].color;
    return out;
}

fragment float4 lineFragment(LineOut in [[stage_in]]) {
    return in.color;
}
