//! Text pipeline (DESIGN §5): font fallback, HarfBuzz shaping and the shape cache, line breaking,
//! glyph atlases. Data plane: pure functions over explicit inputs, no policy. Fonts come from the
//! `fonts` module (fontconfig); HarfBuzz, FreeType and libunibreak are wrapped here, one file each.
pub const fallback = @import("fallback.zig");
pub const FaceMemo = fallback.FaceMemo;

test {
    _ = fallback;
}
