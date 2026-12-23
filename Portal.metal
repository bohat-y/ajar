#include <metal_stdlib>
using namespace metal;
struct Varying {
    float4 position [[position]];
    float2 uv;
};

vertex Varying portalVertex(uint i [[vertex_id]], constant float4 *v [[buffer(0)]]) {
    return {float4(v[i].xy,0,1), v[i].zw};
}

fragment float4 patch(Varying f [[stage_in]], texture2d<float> image [[texture(0)]],
                      constant float4 &edges [[buffer(0)]]) {
    constexpr sampler linearFilter(coord::pixel, filter::linear, address::clamp_to_edge);
    // Clamp to *interior texel centers* before filtering, including on rotated edges.
    float2 pixel = clamp(mix(edges.xy, edges.zw, f.uv), edges.xy+0.5f, edges.zw-0.5f);
    return image.sample(linearFilter, pixel);
}

// Opt-in Grid check only. Measure a small patch of the rendered drawable
// around a known waypoint in neutral grid cells. Pixel centers are top-left.
kernel void measureMarker(texture2d<float, access::read> image [[texture(0)]],
                          constant float4 &target [[buffer(0)]],
                          device float4 &result [[buffer(1)]]) {
    const int2 center = int2(target.xy);
    const int r = int(ceil(target.z * 13.0f));
    const int2 size = int2(image.get_width(), image.get_height());
    float4 sums = 0;
    for (int y = max(0, center.y-r); y < min(size.y, center.y+r); ++y) {
        for (int x = max(0, center.x-r); x < min(size.x, center.x+r); ++x) {
            const float3 c = image.read(uint2(x,y)).rgb;
            if (c.r > 0.70f && c.g < 0.50f && c.b < 0.75f)
                sums.xyz += float3(x+0.5f,y+0.5f,1);
            // A 14 pt ring at this fit is centered about 10 view points out.
            // Compare channels so color conversion can lift red above 0.4.
            const float radius = length((float2(x,y)+0.5f-target.xy)/target.z);
            if (radius >= 7 && radius <= 13 && min(c.g,c.b)-c.r > 0.18f)
                sums.w += 1;
        }
    }
    result = sums;
}
