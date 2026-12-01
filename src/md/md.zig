//! Markdown parsing (DESIGN §4): the cmark-gfm bridge and the passes over our IR.
//! Data plane: pure functions over explicit inputs. `cmark.zig` is the only importer of
//! `c_cmark`; no cmark type leaves it.
pub const cmark = @import("cmark.zig");

test {
    _ = cmark;
}