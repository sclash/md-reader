//! Text pipeline (DESIGN §5): font fallback, HarfBuzz shaping and the shape cache, line breaking,
//! glyph atlases. Data plane: pure functions over explicit inputs, no policy. Fonts come from the
//! `fonts` module (fontconfig); HarfBuzz, FreeType and libunibreak are wrapped here, one file each.
pub const fallback = @import("fallback.zig");
pub const FaceMemo = fallback.FaceMemo;
pub const hb = @import("hb.zig");
pub const ShapeCache = @import("shape_cache.zig").ShapeCache;
pub const AdvanceCache = @import("advance_cache.zig").AdvanceCache;
pub const unibreak = @import("unibreak.zig");
pub const FaceTable = @import("faces.zig").FaceTable;
pub const itemize = @import("itemize.zig");
pub const ft = @import("ft.zig");
pub const atlas = @import("atlas.zig");
pub const Atlas = atlas.Atlas;
pub const glyph_cache = @import("glyph_cache.zig");
pub const GlyphCache = glyph_cache.GlyphCache;
pub const glyph_jobs = @import("glyph_jobs.zig");
pub const line_breaks = @import("line_breaks.zig");
pub const lines = @import("lines.zig");
pub const shapes = @import("shapes.zig");
pub const octicons = @import("octicons.zig");
/// Unicode simple case folding (generated: `tools/gen_case_fold.zig`), for smart-case search.
pub const case_fold = @import("case_fold.zig");

test {
    _ = fallback;
    _ = hb;
    _ = @import("shape_cache.zig");
    _ = @import("advance_cache.zig");
    _ = unibreak;
    _ = @import("faces.zig");
    _ = itemize;
    _ = ft;
    _ = atlas;
    _ = glyph_cache;
    _ = glyph_jobs;
    _ = line_breaks;
    _ = lines;
    _ = shapes;
    _ = octicons;
}
