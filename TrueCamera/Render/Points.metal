#include <metal_stdlib>
using namespace metal;

// Layouts must match CloudUniforms and LineVertex in PointRenderer.swift.
struct CloudUniforms {
    float4x4 transform;  // portrait camera space (x right, y down, z forward) to clip space
    float4 intrinsics;   // fx, fy, cx, cy in depth-map pixels
    float2 depthSize;    // landscape sensor size
    uint2 grid;          // points along the sensor's long and short sides
    float focalPixels;   // focal length of the virtual camera in output pixels
    float maxZ;          // farther points are not drawn
    float pointScale;    // dot size as a share of the gap between dots
    float relief;        // 0 = flat colour, 1 = full light and shade
    float4 levels[2];    // 8 rising distances that split the view into equal shares of points
    float contrast;      // 0 = colour follows distance evenly, 1 = every colour covers an equal share
    uint palette;        // 0 = white, 1 = cold (rear), 2 = warm (front)
    uint scattered;      // 1 = irregular dots like those of the Face ID projector
    uint padding;
};

struct LineVertex {
    float4 position;
    float4 color;
};

struct PointOut {
    float4 position [[position]];
    float size [[point_size]];
    float diameter [[flat]];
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
        case 1: return gradient(t, float3(1.00, 0.95, 0.30), float3(0.15, 0.90, 0.50),
                                float3(0.15, 0.50, 1.00), float3(0.55, 0.15, 0.85));
        case 2: return gradient(t, float3(1.00, 0.90, 0.45), float3(1.00, 0.50, 0.35),
                                float3(0.90, 0.25, 0.45), float3(0.40, 0.12, 0.55));
        default: return float3(mix(1.0, 0.3, t));
    }
}

// Fast math may drop isfinite(), so look at the bits.
static bool isMissing(float z) {
    return (as_type<uint>(z) & 0x7f800000u) == 0x7f800000u || z < 0.05;
}

struct FilterUniforms {
    float strength;   // 0...1
    float hasHistory; // 0 on the first frame
};

/// Steadies a depth map for display: evens out neighbours on one surface, then blends with the last frame
/// where the surface has not moved. Output is (metres, frames since the sensor last saw this pixel).
kernel void filterDepth(texture2d<float, access::read> source [[texture(0)]],
                        texture2d<float, access::read> history [[texture(1)]],
                        texture2d<float, access::write> result [[texture(2)]],
                        constant FilterUniforms &u [[buffer(0)]],
                        uint2 at [[thread_position_in_grid]]) {
    float z = source.read(at).r;
    float2 last = u.hasHistory > 0 ? history.read(at).rg : float2(0);
    bool wasSeen = last.r > 0.05;
    if (isMissing(z)) {
        // Single pixels drop out and return all the time. Bridge short gaps only, or motion leaves trails.
        bool bridge = wasSeen && last.g < u.strength * 4;
        result.write(bridge ? float4(last.r, last.g + 1, 0, 0) : float4(0), at);
        return;
    }
    int2 edge = int2(source.get_width(), source.get_height()) - 1;
    float sum = 0, total = 0;
    for (int y = -2; y <= 2; y++) {
        for (int x = -2; x <= 2; x++) {
            float n = source.read(uint2(clamp(int2(at) + int2(x, y), int2(0), edge))).r;
            if (isMissing(n)) { continue; }
            float difference = (n - z) / (z * 0.025);
            float weight = max(1 - difference * difference, 0.0) * exp(-float(x * x + y * y) / 5);
            sum += n * weight;
            total += weight;
        }
    }
    z = mix(z, sum / total, u.strength);
    if (wasSeen) {
        // Millimetres are noise, centimetres are motion.
        float still = 1 - smoothstep(0.004, 0.02, abs(z - last.r));
        z = mix(z, last.r, u.strength * 0.85 * still);
    }
    result.write(float4(z, 0, 0, 0), at);
}

/// Mean depth of 3x3 pixels on the same surface as `center`. Evens out sensor noise for the lighting.
static float smoothDepth(texture2d<float, access::read> depth, int2 at, float center) {
    int2 last = int2(depth.get_width(), depth.get_height()) - 1;
    float sum = 0, count = 0;
    for (int y = -1; y <= 1; y++) {
        for (int x = -1; x <= 1; x++) {
            float z = depth.read(uint2(clamp(at + int2(x, y), int2(0), last))).r;
            if (!isMissing(z) && abs(z - center) < center * 0.06) { sum += z; count += 1; }
        }
    }
    return count > 0 ? sum / count : center;
}

/// Portrait camera space (x right, y down, z forward) for a pixel of the landscape sensor.
static float3 unproject(float2 pixel, float z, constant CloudUniforms &u) {
    return float3(-(pixel.y - u.intrinsics.w) / u.intrinsics.y, (pixel.x - u.intrinsics.z) / u.intrinsics.x, 1) * z;
}

/// Position in the palette, 0...1.
static float paletteShare(float z, constant CloudUniforms &u) {
    float nearest = u.levels[0].x, farthest = u.levels[1].w;
    float even = saturate((z - nearest) / max(farthest - nearest, 0.01));
    float equal = z >= farthest ? 1 : 0;
    for (int i = 0; i < 7; i++) {
        float a = u.levels[i / 4][i % 4], b = u.levels[(i + 1) / 4][(i + 1) % 4];
        if (z >= a && z < b) { equal = (float(i) + (z - a) / max(b - a, 0.001)) / 7; }
    }
    return mix(even, equal, u.contrast);
}

/// Light from the upper left. Without it a face is one flat patch of colour.
static float lighting(texture2d<float, access::read> depth, float2 pixel, float z, constant CloudUniforms &u) {
    int step = max(2, int(u.depthSize.y / 110));
    int2 at = int2(pixel);
    float3 p[4];
    int2 offsets[4] = { int2(step, 0), int2(-step, 0), int2(0, step), int2(0, -step) };
    for (int i = 0; i < 4; i++) {
        p[i] = unproject(pixel + float2(offsets[i]), smoothDepth(depth, at + offsets[i], z), u);
    }
    float3 normal = normalize(cross(p[0] - p[1], p[2] - p[3]));
    if (normal.z > 0) { normal = -normal; }
    float light = max(dot(normal, normalize(float3(-0.55, -0.6, -0.6))), 0.0);
    return 0.15 + 0.95 * light;
}

vertex PointOut pointVertex(uint id [[vertex_id]],
                            constant CloudUniforms &u [[buffer(0)]],
                            texture2d<float, access::read> depth [[texture(0)]]) {
    PointOut out;
    out.position = float4(2, 2, 2, 1);
    out.size = 0;
    out.diameter = 1;
    out.color = float3(0);

    float2 cell = float2(id % u.grid.x, id / u.grid.x);
    float2 offset = 0.5;
    if (u.scattered == 1) {
        // Fixed for every dot, so that the pattern does not flicker.
        uint2 seed = uint2(cell) * uint2(1597334677u, 3812015801u);
        uint hash = (seed.x ^ seed.y) * 1597334677u;
        hash ^= hash >> 15;
        offset = 0.05 + 0.9 * float2(hash & 0xffffu, hash >> 16) / 65535.0;
    }
    float2 pixel = (cell + offset) / float2(u.grid) * u.depthSize;
    float z = depth.read(uint2(pixel)).r;
    if (isMissing(z) || z > u.maxZ) { return out; }

    float4 clip = u.transform * float4(unproject(pixel, z, u), 1);
    if (clip.w < 0.05) { return out; }

    // Size follows the real gap between neighbouring samples, so that the dots never merge.
    float gap = z / u.intrinsics.y * u.depthSize.y / float(u.grid.y);
    out.position = clip;
    out.size = clamp(gap * u.focalPixels / clip.w * u.pointScale, 1.5, 40.0);
    out.diameter = out.size;
    out.color = paletteColor(u.palette, paletteShare(z, u));
    out.color = saturate(out.color * mix(1.0, lighting(depth, pixel, z, u), u.relief));
    return out;
}

fragment float4 pointFragment(PointOut in [[stage_in]], float2 at [[point_coord]]) {
    // Soft rims, one pixel wide, keep small dots from twinkling.
    float alpha = saturate((0.5 - length(at - 0.5)) * in.diameter + 0.5);
    if (alpha < 0.05) { discard_fragment(); }
    return float4(in.color, alpha);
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
