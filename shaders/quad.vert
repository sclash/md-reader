#version 450
// One instanced quad per primitive (DESIGN §7). The instance layout is `render.draw_list.Instance`;
// platform/gpu.zig declares the matching vertex attributes from its field offsets.
// Drawn as a 4-vertex triangle strip per instance; the corner comes from gl_VertexIndex.

layout(location = 0) in vec4 in_rect_px;       // x, y (top-left), width, height in physical px
layout(location = 1) in uvec4 in_texel;        // atlas x, y, width, height in texels; an image: slot, -, 1, 1
layout(location = 2) in vec4 in_color;         // sRGB-encoded, straight alpha (UBYTE4_NORM)
layout(location = 3) in vec4 in_border_color;  // sRGB-encoded, straight alpha
layout(location = 4) in vec2 in_shape_px;      // corner radius, border width
layout(location = 5) in uint in_kind;
layout(location = 6) in uint in_corners;        // bits: top-left, top-right, bottom-right, bottom-left
layout(location = 7) in float in_rotation;      // radians, clockwise about the quad's center

// SDL_GPU's SPIR-V convention: vertex uniform buffers live in set 1.
layout(set = 1, binding = 0) uniform Frame {
    vec2 viewport_px;
} frame;

layout(location = 0) out vec2 out_local_px;               // from the quad's top-left
layout(location = 1) out vec2 out_texel;                   // atlas texel coordinates
layout(location = 2) flat out vec4 out_color;              // premultiplied, sRGB-encoded
layout(location = 3) flat out vec4 out_border_color;
layout(location = 4) flat out vec4 out_size_shape_px;     // width, height, radius, border
layout(location = 5) flat out uint out_kind;
layout(location = 6) flat out uint out_corners;
layout(location = 7) flat out vec2 out_angles;          // sector start, sweep (1/65535 turns)

// Colours stay sRGB-encoded: the target is UNORM, so blending happens on encoded values, as in
// Chrome (ADR-021).
vec4 premultiply(vec4 straight) {
    return vec4(straight.rgb * straight.a, straight.a);
}

void main() {
    vec2 corner = vec2(float(gl_VertexIndex & 1), float(gl_VertexIndex >> 1));
    // A rect's quad reaches 1 px past its edges, so the anti-aliased fringe of a fractional edge
    // (a circle bullet's ring, a checkbox at 1.25×) is drawn: the rasteriser only shades pixels
    // whose centre is inside the quad. Whole-pixel edges give the pad zero coverage.
    float pad_px = (in_kind == 0u || in_kind == 3u) ? 1.0 : 0.0; // rects and gradients
    vec2 extent_px = in_rect_px.zw + 2.0 * pad_px;
    vec2 local_px = corner * extent_px - pad_px;
    vec2 centered = local_px - 0.5 * in_rect_px.zw;
    float s = sin(in_rotation);
    float c = cos(in_rotation);
    vec2 rotated = vec2(centered.x * c - centered.y * s, centered.x * s + centered.y * c);
    vec2 position_px = in_rect_px.xy + 0.5 * in_rect_px.zw + rotated;
    // SDL_GPU's NDC has y up: the window's top edge is +1.
    vec2 ndc = position_px / frame.viewport_px * 2.0 - 1.0;
    gl_Position = vec4(ndc.x, -ndc.y, 0.0, 1.0);
    out_local_px = local_px;
    // Glyphs sample 1:1 at their atlas rectangle; an image's unit extent gives UV 0..1. An
    // image's `texel_x` is only the slot of its per-instance texture binding (`quad.zig`), not
    // a UV origin: adding it would make every image after the first sample the right edge.
    const uint kind_image = 5u;
    out_texel = (in_kind == kind_image)
        ? corner * vec2(in_texel.zw)
        : vec2(in_texel.xy) + corner * vec2(in_texel.zw);
    out_color = premultiply(in_color);
    out_border_color = premultiply(in_border_color);
    out_size_shape_px = vec4(in_rect_px.zw, in_shape_px);
    out_kind = in_kind;
    out_corners = in_corners;
    out_angles = vec2(in_texel.xy) * (6.28318530718 / 65535.0);
}
