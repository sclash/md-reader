//! Visual mode's selection (DESIGN §9, M4 task 4b): the bytes an anchor and the caret select over
//! the rendered texts. Pure data plane: the app keeps the two positions (`app/caret.zig`); drawing
//! (`render/block_draw.zig`) and yanking (`yank.zig`) read the `Range` this gives.
//!
//! - Charwise (`v`): from the earlier position's cluster through the later one's, both whole
//!   (Vim's inclusive visual).
//! - Linewise (`V`): from the start of the earlier position's rendered line to the end of the
//!   later one's last stop (`$`'s: a wrapped line's hanging space and a hard break are left out,
//!   so a yank doesn't end in white space the line only hangs). In a table, the cells of a row
//!   sit side by side on one screen line: an end in a cell widens to its whole row.
//!
//! Positions order by text, then byte (document order: texts are laid out in it). A range spans
//! every text from `start.text` to `end.text`; a marker inside it is skipped by its readers.
//! Cost: a few glyph scans of the two lines. Nothing allocates.
const std = @import("std");
const md = @import("md");
const document_zig = @import("document.zig");
const caret = @import("caret.zig");

const ir = md.ir;
const assert = std.debug.assert;
const Document = document_zig.Document;
const Pos = caret.Pos;

pub const Kind = enum { char, line };

/// `start` is a byte of `start.text`; `end` is one past the last selected byte of `end.text`.
pub const Range = struct { start: Pos, end: Pos };

/// The selected bytes of one text.
pub const Bytes = struct { start: u32, end: u32 };

pub fn before(a: Pos, b: Pos) bool {
    return a.text < b.text or (a.text == b.text and a.byte < b.byte);
}

/// The range `anchor` and `cursor` (both stops) select.
pub fn range(doc: *const ir.Doc, document: *const Document, anchor: Pos, cursor: Pos, kind: Kind) Range {
    const first = if (before(cursor, anchor)) cursor else anchor;
    const last = if (before(cursor, anchor)) anchor else cursor;
    const r: Range = switch (kind) {
        .char => .{ .start = first, .end = .{ .text = last.text, .byte = caret.clusterEnd(document, last) } },
        .line => blk: {
            const start_row = rowTexts(doc, document, first.text);
            const end_row = rowTexts(doc, document, last.text);
            break :blk .{
                .start = if (start_row) |row| .{ .text = row.first, .byte = 0 } else .{ .text = first.text, .byte = caret.lineStart(document, first) },
                .end = if (end_row) |row|
                    .{ .text = row.last, .byte = @intCast(document.textBytes(row.last).len) }
                else
                    .{ .text = last.text, .byte = lineEnd(document, last) },
            };
        },
    };
    assert(r.start.text < r.end.text or r.start.byte <= r.end.byte);
    return r;
}

/// The first and last texts of the table row holding text `index`, if it is a cell's.
fn rowTexts(doc: *const ir.Doc, document: *const Document, index: u32) ?struct { first: u32, last: u32 } {
    const row = rowOf(doc, document, index) orelse return null;
    var first = index;
    while (first > 0 and rowOf(doc, document, first - 1) == row) first -= 1;
    var last = index;
    while (last + 1 < document.counts.texts and rowOf(doc, document, last + 1) == row) last += 1;
    return .{ .first = first, .last = last };
}

fn rowOf(doc: *const ir.Doc, document: *const Document, index: u32) ?u32 {
    const box = document.texts[index].box;
    if (box == ir.none) return null; // A marker.
    const block = document.boxes[box].block;
    if (doc.blocks.items(.kind)[block] != .cell) return null;
    return doc.blocks.items(.parent)[block];
}

/// The end of `pos`'s line for `V`: after its last stop, unless that stop is a hard break (an
/// empty line: nothing of it is text).
fn lineEnd(document: *const Document, pos: Pos) u32 {
    const last = caret.lineEdge(document, pos, .end);
    const bytes = document.textBytes(pos.text);
    if (last.byte < bytes.len and bytes[last.byte] == '\n') return last.byte;
    return caret.clusterEnd(document, last);
}

/// The bytes of text `index` inside `r`, or null when it has none there.
pub fn bytesOf(document: *const Document, r: Range, index: u32) ?Bytes {
    if (index < r.start.text or index > r.end.text) return null;
    const len: u32 = @intCast(document.textBytes(index).len);
    const start = if (index == r.start.text) r.start.byte else 0;
    const end = if (index == r.end.text) r.end.byte else len;
    assert(end <= len);
    if (start >= end) return null;
    return .{ .start = start, .end = end };
}

const testing = std.testing;

test before {
    try testing.expect(before(.{ .text = 1, .byte = 9 }, .{ .text = 2, .byte = 0 }));
    try testing.expect(before(.{ .text = 2, .byte = 3 }, .{ .text = 2, .byte = 4 }));
    try testing.expect(!before(.{ .text = 2, .byte = 4 }, .{ .text = 2, .byte = 4 }));
}
