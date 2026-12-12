//! Math engine (DESIGN §12): TeX tokenizer/parser, atom list and Appendix-G layout over the
//! font's OpenType MATH table. Data plane: pure functions over explicit inputs (the TeX bytes,
//! the math face, and caller-owned node/item slices), no policy and no allocation.
pub const parser = @import("parser.zig");
pub const symbols = @import("symbols.zig");
pub const layout = @import("layout.zig");

pub const Item = layout.Item;
pub const Box = layout.Box;
pub const Result = layout.Result;
/// The engine's entry point (`layout.zig`'s `layout`; re-exported under a name that doesn't
/// collide with the module).
pub const layOut = layout.layout;
/// `layOut` with the caller's source+expansion text pool (`limits.math_text_bytes_max` bytes).
pub const layOutInto = layout.layoutInto;

/// Upper bound of the glyph/rule items one expression can produce, from its TeX length: a glyph
/// per visible character plus rules and stretched pieces. Past `math_items_max` the expression
/// renders as its source (the error path), never a truncated formula.
pub fn itemsBound(tex_len: u32) u32 {
    return @min(limits.math_items_max, tex_len * 4 + 64);
}

/// Upper bound of the parser nodes of one expression (groups, atoms and their arguments).
pub fn nodesBound(tex_len: u32) u32 {
    return @min(limits.math_nodes_max, tex_len * 2 + 32);
}

const limits = @import("limits");

test {
    _ = parser;
    _ = symbols;
    _ = layout;
}
