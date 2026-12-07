//! Scroll anchoring (DESIGN §8): what the viewport's top is looking at before a new version of
//! the document replaces the layout, and where that is in the new layout. Policy (control plane),
//! over two laid-out documents; it moves nothing itself.
//!
//! The rules, each tested in `document_view.zig`:
//! - the anchor is the top-level block at the viewport's top and the offset into it (negative in
//!   the gap above it, past its height in the page padding after the last one);
//! - the same block (same memo key; the one nearest its old place when blocks repeat) keeps the
//!   offset, so an edit above the viewport doesn't move what is shown;
//! - a block that changed (typing in it) or went is found by its source start: the last block
//!   starting at or before it, the offset clamped to that block's height;
//! - a view at the very top stays there (text inserted above the first block shows, as in an
//!   editor's preview).
const std = @import("std");
const md = @import("md");
const layout = @import("layout");

const assert = std.debug.assert;

pub const Anchor = struct {
    key: u64,
    /// Its place among the laid blocks, to choose between repeats of the same block.
    laid: u32,
    src_start: u32,
    /// From the block's top to the viewport's top.
    offset_64: i32,
    at_top: bool,
};

/// The anchor of a viewport whose top is `y_64` from the top of `document`'s content box (it is
/// negative in the page's top padding); null when nothing is laid out.
pub fn capture(document: *const layout.Document, doc: *const md.ir.Doc, y_64: i32, at_top: bool) ?Anchor {
    if (document.laid_count == 0) return null;
    const index = @min(document.firstBelow(y_64), document.laid_count - 1);
    const laid = document.laid[index];
    assert(laid.block < doc.blocks.len);
    return .{ .key = laid.key, .laid = index, .src_start = doc.blocks.items(.src_start)[laid.block], .offset_64 = y_64 - laid.top_64, .at_top = at_top };
}

/// Where the viewport's top goes in `document` (`doc`'s new layout), from the top of its content
/// box; null for "the very top" (nothing laid out, or the view was there).
pub fn restore(anchor: Anchor, document: *const layout.Document, doc: *const md.ir.Doc) ?i32 {
    if (anchor.at_top or document.laid_count == 0) return null;
    if (document.findLaid(anchor.key, anchor.laid)) |index| return document.laid[index].top_64 + anchor.offset_64;
    const index = lastStartingBy(document, doc, anchor.src_start);
    const laid = document.laid[index];
    return laid.top_64 + @min(anchor.offset_64, laid.height_64);
}

/// The last laid block whose source starts at or before `src_start` (the first one if none does).
/// The regular top-level blocks are in source order, so a binary search finds it; the footnotes
/// section, laid last, starts at its earliest definition wherever that is (M3 review), so it is
/// the answer only when `src_start` falls inside one of its definitions.
pub fn lastStartingBy(document: *const layout.Document, doc: *const md.ir.Doc, src_start: u32) u32 {
    assert(document.laid_count > 0);
    const starts = doc.blocks.items(.src_start);
    const last = document.laid[document.laid_count - 1].block;
    const has_footnotes = doc.blocks.items(.kind)[last] == .footnotes;
    if (has_footnotes and inFootnote(doc, src_start)) return document.laid_count - 1;
    var low: u32 = 0;
    var high: u32 = document.laid_count - @intFromBool(has_footnotes);
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (starts[document.laid[middle].block] <= src_start) low = middle + 1 else high = middle;
    }
    const index = if (low == 0) 0 else low - 1;
    assert(index < document.laid_count);
    return index;
}

/// Whether `src_start` lies in a footnote definition's source (≤ `limits` definitions), from the
/// start of its first line: the definition's own range starts after its `[^label]: ` marker.
fn inFootnote(doc: *const md.ir.Doc, src_start: u32) bool {
    const blocks = doc.blocks.slice();
    for (doc.footnote_defs.items(.block)) |block| {
        const start = blocks.items(.src_start)[block];
        assert(start <= doc.source.len);
        const line_start: u32 = if (std.mem.lastIndexOfScalar(u8, doc.source[0..start], '\n')) |newline| @intCast(newline + 1) else 0;
        if (line_start <= src_start and src_start < blocks.items(.src_end)[block]) return true;
    }
    return false;
}
