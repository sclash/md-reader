#version 450
// One shader for every quad kind (DESIGN §7). Output is premultiplied and sRGB-encoded, blended
// with ONE, ONE_MINUS_SRC_ALPHA on a UNORM target: encoded-space blending, as Chrome composites
// (ADR-021). Kinds match `render.draw_list.Kind`.
const uint kind_rect = 0u;
const uint kind_mask_glyph = 1u;
const uint kind_color_glyph = 2u;
const uint kind_gradient = 3u;
const uint kind_shadow = 4u;
const uint kind_image = 5u;

layout(location = 0) in vec2 in_local_px;
layout(location = 1) in vec2 in_texel;
layout(location = 2) flat in vec4 in_color;
layout(location = 3) flat in vec4 in_border_color;
layout(location = 4) flat in vec4 in_size_shape_px;
layout(location = 5) flat in uint in_kind;
layout(location = 6) flat in uint in_corners;

// SDL_GPU's SPIR-V convention: fragment samplers live in set 2.
layout(set = 2, binding = 0) uniform sampler2D mask_atlas;   // R8 coverage
layout(set = 2, binding = 1) uniform sampler2D color_atlas;  // premultiplied, sRGB-encoded RGBA8
layout(set = 2, binding = 2) uniform sampler2D image_texture; // straight alpha, sRGB-encoded RGBA8

layout(location = 0) out vec4 out_color;

// Signed distance from p (relative to the centre) to a rounded rectangle's edge, negative inside.
float roundedRectDistance(vec2 p, vec2 half_size, float radius) {
    vec2 q = abs(p) - half_size + radius;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - radius;
}

vec4 rect() {
    vec2 size = in_size_shape_px.xy;
    vec2 p = in_local_px - 0.5 * size;
    // The quadrant's corner (y down): only the corners in `in_corners` are rounded.
    uint corner = p.y < 0.0 ? (p.x < 0.0 ? 0u : 1u) : (p.x < 0.0 ? 3u : 2u);
    bool rounded = ((in_corners >> corner) & 1u) != 0u;
    float radius = rounded ? min(in_size_shape_px.z, 0.5 * min(size.x, size.y)) : 0.0;
    float border = in_size_shape_px.w;
    float distance_px = roundedRectDistance(p, 0.5 * size, radius);
    // Pixel-centre sampling: an edge on a whole pixel gives exactly 0 or 1 coverage.
    float outer = clamp(0.5 - distance_px, 0.0, 1.0);
    if (border <= 0.0) return in_color * outer;
    float inner = clamp(0.5 - (distance_px + border), 0.0, 1.0);
    return mix(in_border_color, in_color, inner) * outer;
}

// A rounded box filled top to bottom from in_color to in_border_color (a hint label).
vec4 gradient() {
    vec2 size = in_size_shape_px.xy;
    vec2 p = in_local_px - 0.5 * size;
    float radius = min(in_size_shape_px.z, 0.5 * min(size.x, size.y));
    float outer = clamp(0.5 - roundedRectDistance(p, 0.5 * size, radius), 0.0, 1.0);
    float t = clamp(in_local_px.y / size.y, 0.0, 1.0);
    return mix(in_color, in_border_color, t) * outer;
}

// erf, to 4e-4 (Winitzki's approximation): a Gaussian blur of a straight edge.
float erfApprox(float x) {
    const float a = 0.147;
    float x2 = x * x;
    return sign(x) * sqrt(1.0 - exp(-x2 * (1.2732395 + a * x2) / (1.0 + a * x2)));
}

// CSS box-shadow: the quad is the shape grown by the blur radius (in_size_shape_px.w); sigma is
// half the blur radius. The rounded rectangle's distance stands in for the 2-D convolution
// (exact along straight edges, close at the corners).
vec4 shadow() {
    vec2 size = in_size_shape_px.xy;
    float blur = in_size_shape_px.w;
    vec2 half_shape = max(0.5 * size - blur, vec2(0.0));
    vec2 p = in_local_px - 0.5 * size;
    float radius = min(in_size_shape_px.z, min(half_shape.x, half_shape.y));
    float distance_px = roundedRectDistance(p, half_shape, radius);
    float sigma = max(0.5 * blur, 0.001);
    return in_color * (0.5 - 0.5 * erfApprox(distance_px / (sigma * 1.4142136)));
}

void main() {
    uint kind = in_kind;
    // Glyphs are drawn at 1:1 on whole pixels, so the interpolated texel coordinate is a texel
    // centre: fetch it directly, no filtering.
    ivec2 texel = ivec2(floor(in_texel));
    if (kind == kind_mask_glyph) {
        out_color = in_color * texelFetch(mask_atlas, texel, 0).r;
    } else if (kind == kind_color_glyph) {
        // The page stores premultiplied encoded values, as Chrome averages them: exactly what
        // the blend wants. The quad's alpha fades the glyph.
        out_color = texelFetch(color_atlas, texel, 0) * in_color.a;
    } else if (kind == kind_gradient) {
        out_color = gradient();
    } else if (kind == kind_shadow) {
        out_color = shadow();
    } else if (kind == kind_image) {
        // The decoded bitmap stores straight alpha; the blend wants premultiplied encoded values.
        vec4 texel = texture(image_texture, in_texel);
        out_color = vec4(texel.rgb * texel.a, texel.a);
    } else {
        out_color = rect();
    }
}
