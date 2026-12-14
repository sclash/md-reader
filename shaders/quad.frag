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
const uint kind_diamond = 6u;
const uint kind_hexagon = 7u;
const uint kind_parallelogram = 8u;
const uint kind_parallelogram_alt = 9u;
const uint kind_trapezoid = 10u;
const uint kind_trapezoid_alt = 11u;
const uint kind_ellipse = 12u;
const uint kind_triangle = 13u;
const uint kind_sector = 14u;

layout(location = 0) in vec2 in_local_px;
layout(location = 1) in vec2 in_texel;
layout(location = 2) flat in vec4 in_color;
layout(location = 3) flat in vec4 in_border_color;
layout(location = 4) flat in vec4 in_size_shape_px;
layout(location = 5) flat in uint in_kind;
layout(location = 6) flat in uint in_corners;
layout(location = 7) flat in vec2 in_angles;   // sector start, sweep (radians clockwise from 12 o'clock)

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

// --- Mermaid flowchart shapes (M8, DESIGN §13): SDFs from the border box ---

float diamondDistance(vec2 p, vec2 half_size) {
    vec2 q = abs(p);
    // Exact distance to a rhombus (Quilez): (a*|x| + b*|y| - a*b) / sqrt(a² + b²), clamped.
    float d = (q.x * half_size.y + q.y * half_size.x - half_size.x * half_size.y) / length(half_size);
    return d;
}

float ellipseDistance(vec2 p, vec2 half_size) {
    vec2 q = p / half_size;
    return (length(q) - 1.0) * min(half_size.x, half_size.y);
}

// A convex polygon's SDF, for a small vertex array (Quilez's polygon distance).
float polygonDistance(vec2 p, vec2[6] v, int count) {
    float d = dot(p - v[0], p - v[0]);
    float s = 1.0;
    int j = count - 1;
    for (int i = 0; i < 6; ++i) {
        if (i >= count) break;
        vec2 e = v[j] - v[i];
        vec2 w = p - v[i];
        vec2 b = w - e * clamp(dot(w, e) / dot(e, e), 0.0, 1.0);
        d = min(d, dot(b, b));
        bvec3 c = bvec3(p.y >= v[i].y, p.y < v[j].y, e.x * w.y > e.y * w.x);
        if (all(c) || all(not(c))) s *= -1.0;
        j = i;
    }
    return s * sqrt(d);
}

float shapeDistance(uint kind, vec2 p, vec2 half_size) {
    if (kind == kind_diamond) return diamondDistance(p, half_size);
    if (kind == kind_ellipse) return ellipseDistance(p, half_size);
    vec2 v[6];
    int count = 0;
    if (kind == kind_hexagon) {
        float m = half_size.y / 2.0;
        v[0] = vec2(-half_size.x + m, -half_size.y);
        v[1] = vec2(half_size.x - m, -half_size.y);
        v[2] = vec2(half_size.x, 0.0);
        v[3] = vec2(half_size.x - m, half_size.y);
        v[4] = vec2(-half_size.x + m, half_size.y);
        v[5] = vec2(-half_size.x, 0.0);
        count = 6;
    } else if (kind == kind_parallelogram) {
        float s = half_size.y / 2.0;
        v[0] = vec2(-half_size.x + s, -half_size.y);
        v[1] = vec2(half_size.x, -half_size.y);
        v[2] = vec2(half_size.x - s, half_size.y);
        v[3] = vec2(-half_size.x, half_size.y);
        count = 4;
    } else if (kind == kind_parallelogram_alt) {
        float s = half_size.y / 2.0;
        v[0] = vec2(-half_size.x, -half_size.y);
        v[1] = vec2(half_size.x - s, -half_size.y);
        v[2] = vec2(half_size.x, half_size.y);
        v[3] = vec2(-half_size.x + s, half_size.y);
        count = 4;
    } else if (kind == kind_trapezoid) {
        float s = half_size.y / 2.0;
        v[0] = vec2(-half_size.x + s, -half_size.y);
        v[1] = vec2(half_size.x - s, -half_size.y);
        v[2] = vec2(half_size.x, half_size.y);
        v[3] = vec2(-half_size.x, half_size.y);
        count = 4;
    } else if (kind == kind_trapezoid_alt) {
        float s = half_size.y / 2.0;
        v[0] = vec2(-half_size.x, -half_size.y);
        v[1] = vec2(half_size.x, -half_size.y);
        v[2] = vec2(half_size.x - s, half_size.y);
        v[3] = vec2(-half_size.x + s, half_size.y);
        count = 4;
    } else if (kind == kind_triangle) {
        v[0] = vec2(-half_size.x, -half_size.y);
        v[1] = vec2(half_size.x, 0.0);
        v[2] = vec2(-half_size.x, half_size.y);
        count = 3;
    }
    return polygonDistance(p, v, count);
}

vec4 diagramShape() {
    vec2 size = in_size_shape_px.xy;
    vec2 half_size = 0.5 * size;
    vec2 p = in_local_px - half_size;
    float border = in_size_shape_px.w;
    float outer = clamp(0.5 - shapeDistance(in_kind, p, half_size), 0.0, 1.0);
    if (border <= 0.0) return in_color * outer;
    vec2 inner_half = max(half_size - vec2(border), vec2(0.001));
    float inner = clamp(0.5 - shapeDistance(in_kind, p, inner_half), 0.0, 1.0);
    return mix(in_border_color, in_color, inner) * outer;
}

// --- Mermaid pie sectors (M8 task 8b): an annular sector centred on the quad ---

const float TAU = 6.28318530718;

// Signed distance to a sector of `radius`, from `start` clockwise for `sweep` radians. Exact
// along the arc and the two radial edges; the corner where they meet reads as the farther edge.
float sectorDistance(vec2 p, float radius, float start, float sweep) {
    float r = length(p);
    float arc = r - radius;
    if (sweep >= TAU - 0.0001) return arc;
    float phi = atan(p.x, -p.y);
    if (phi < 0.0) phi += TAU;
    float delta = mod(phi - start + TAU, TAU);
    // Signed: inside the wedge the nearer radial edge is a negative distance.
    float angular = (delta <= sweep)
        ? -min(delta, sweep - delta) * r
        : min(delta - sweep, TAU - delta) * r;
    return max(arc, angular);
}

vec4 diagramSector() {
    vec2 half_size = 0.5 * in_size_shape_px.xy;
    vec2 p = in_local_px - half_size;
    float border = in_size_shape_px.w;
    float radius = in_size_shape_px.z > 0.0 ? in_size_shape_px.z : half_size.x;
    float start = in_angles.x;
    float sweep = in_angles.y;
    float half_stroke = 0.5 * border;
    // The stroke straddles the path: the outer edge reaches radius + border/2 with the radial
    // bounds widened by the same perpendicular distance, the fill stops at radius - border/2.
    float outer_radius = radius + half_stroke;
    float widen = (sweep >= TAU - 0.0001) ? 0.0 : half_stroke / max(radius, 1.0);
    float outer = clamp(0.5 - sectorDistance(p, outer_radius, start - widen, sweep + 2.0 * widen), 0.0, 1.0);
    if (border <= 0.0) return in_color * outer;
    float inner_radius = max(radius - half_stroke, 0.5);
    float narrow = (sweep >= TAU - 0.0001) ? 0.0 : half_stroke / max(inner_radius, 1.0);
    float inner = clamp(0.5 - sectorDistance(p, inner_radius, start + narrow, max(sweep - 2.0 * narrow, 0.0)), 0.0, 1.0);
    return mix(in_border_color, in_color, inner) * outer;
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
    } else if (kind == kind_sector) {
        out_color = diagramSector();
    } else if (kind >= kind_diamond) {
        out_color = diagramShape();
    } else {
        out_color = rect();
    }
}
