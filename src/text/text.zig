//! Text pipeline (DESIGN §5): font fallback, HarfBuzz shaping and the shape cache, line breaking,
//! glyph atlases. Data plane: pure functions over explicit inputs, no policy. Fonts come from the
//! `fonts` module (fontconfig); HarfBuzz, FreeType and libunibreak are wrapped here, one file each.
pub const fallback = @import("fallback.zig");
pub const FaceMemo = fallback.FaceMemo;
pub const hb = @import("hb.zig");
pub const ShapeCache = @import("shape_cache.zig").ShapeCache;
pub const unibreak = @import("unibreak.zig");
pub const FaceTable = @import("faces.zig").FaceTable;
pub const itemize = @import("itemize.zig");

test {
    _ = fallback;
    _ = hb;
    _ = @import("shape_cache.zig");
    _ = unibreak;
    _ = @import("faces.zig");
    _ = itemize;
}
