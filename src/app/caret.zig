//! Caret mode (DESIGN §9, M4 task 4a, ADR-055): the caret a view keeps, where each key puts it,
//! the scroll that keeps it in view, and how it follows a new layout. Control plane over
//! `layout/caret.zig`; the app calls it with the generation on screen, as `search.zig`.
//!
//! - `v` puts it on the first visible line's first non-blank; with nothing visible there is no
//!   caret, and the app leaves the mode.
//! - The view follows it as Vim's does (`follow`): a line just off screen scrolls in by the least,
//!   one more than half a screen away is centred. `zz` `zt` `zb` put its line at the middle, top or
//!   bottom (`place`). Instant, as Vim's.
//! - In a container scrolled sideways (a wide table, a code block) the container scrolls by the
//!   least that shows the cell, plus a margin (`HScroll.reveal`).
//! - `j`/`k` keep the screen x they started from (Vim's curswant); `$` wants the line's end.
//! - Visual mode (M4 task 4b) keeps a second position, the anchor, where `v`/`V` started; the
//!   caret is the other end. `o` swaps them. A yank leaves visual mode with the caret on the
//!   selection's earlier end (Vim's). Both ends are carried and resynced alike.
//! - A new version (`carry`) maps it as h-scroll maps offsets: the same memo key gives the same text
//!   and byte; else the block at its source start, the same text ordinal, the byte clamped and
//!   snapped to a stop. A relayout of the same version (a resize, a zoom) keeps text and byte
//!   (`resync`): the IR and the rendered bytes are the same, only the lines differ.
const std = @import("std");
const md = @import("md");
const layout = @import("layout");
const vim = @import("vim");
const hscroll_mod = @import("hscroll.zig");
const scroll_anchor = @import("scroll_anchor.zig");

const assert = std.debug.assert;
const caret = layout.caret;
const selection = layout.selection;
const Document = layout.Document;
pub const Pos = caret.Pos;

/// `$`'s wanted x: past any line's end, so `j`/`k` keep to line ends.
const want_line_end_64: i32 = std.math.maxInt(i32) / 2;

pub const Caret = struct {
    /// Null outside caret mode.
    pos: ?Pos = null,
    /// The screen x `j`/`k` aim for; null: the caret's own.
    want_x_64: ?i32 = null,
    /// The layout `pos` points into (`DocumentView.layout_serial`).
    layout_serial: u32 = 0,
    /// `carry` or `resync` found no place for it: the app leaves the mode, says so, and clears this.
    lost: bool = false,
    /// Visual mode's other end; null outside visual mode.
    anchor: ?Pos = null,
    visual: selection.Kind = .char,

    /// `v`: the first visible line's first non-blank in content y `top_64..bottom_64`. Returns
    /// whether a caret was placed.
    pub fn enter(c: *Caret, document: *const Document, top_64: i32, bottom_64: i32, layout_serial: u32) bool {
        c.* = .{ .pos = caret.firstVisible(document, top_64, bottom_64), .layout_serial = layout_serial };
        return c.pos != null;
    }

    pub fn leave(c: *Caret) void {
        c.* = .{};
    }

    /// `v`/`V`: starts visual mode at the caret, or switches the kind of a running one (Vim keeps
    /// the anchor when `V` follows `v`).
    pub fn startVisual(c: *Caret, kind: selection.Kind) void {
        assert(c.pos != null);
        if (c.anchor == null) c.anchor = c.pos;
        c.visual = kind;
    }

    pub fn endVisual(c: *Caret) void {
        c.anchor = null;
    }

    /// `o`: the caret goes to the anchor's end, the anchor to where the caret was.
    pub fn swapEnds(c: *Caret) void {
        const anchor = c.anchor orelse return;
        c.anchor = c.pos;
        c.pos = anchor;
        c.want_x_64 = null;
    }

    /// The selected range in visual mode, else null.
    pub fn range(c: *const Caret, doc: *const md.ir.Doc, document: *const Document) ?selection.Range {
        const anchor = c.anchor orelse return null;
        return selection.range(doc, document, anchor, c.pos.?, c.visual);
    }

    /// After a yank: visual mode ends with the caret on the selection's earlier end (Vim's).
    pub fn endVisualAtStart(c: *Caret) void {
        const anchor = c.anchor orelse return;
        if (selection.before(anchor, c.pos.?)) c.pos = anchor;
        c.anchor = null;
        c.want_x_64 = null;
    }

    /// One caret motion, `count` times. Returns whether the caret moved.
    pub fn move(c: *Caret, document: *const Document, motion: vim.machine.Motion, count: u32, scrolls: []const layout.document.ClipScroll) bool {
        const from = c.pos orelse return false;
        assert(count >= 1);
        const n: i32 = @intCast(@min(count, std.math.maxInt(i32)));
        var keep_want = false;
        const to: Pos = switch (motion) {
            .left => caret.step(document, from, -n),
            .right => caret.step(document, from, n),
            .down, .up => blk: {
                keep_want = true;
                const want_64 = c.want_x_64 orelse caret.screenX(document, from, scrolls);
                c.want_x_64 = want_64;
                var at = from;
                for (0..@min(count, 1 << 20)) |_| at = caret.vertical(document, at, want_64, motion == .down, scrolls) orelse break;
                break :blk at;
            },
            .word_next => caret.word(document, from, .next, false, count),
            .word_previous => caret.word(document, from, .previous, false, count),
            .word_end => caret.word(document, from, .end, false, count),
            .big_word_next => caret.word(document, from, .next, true, count),
            .big_word_previous => caret.word(document, from, .previous, true, count),
            .big_word_end => caret.word(document, from, .end, true, count),
            .line_start => caret.lineEdge(document, from, .start),
            .line_first_char => caret.lineEdge(document, from, .first_char),
            .line_end => blk: {
                keep_want = true;
                c.want_x_64 = want_line_end_64;
                break :blk caret.lineEdge(document, from, .end);
            },
            .document_start => caret.documentEdge(document, true) orelse from,
            .document_end => caret.documentEdge(document, false) orelse from,
            .block_previous => caret.blockStep(document, from, -n),
            .block_next => caret.blockStep(document, from, n),
        };
        if (!keep_want) c.want_x_64 = null;
        c.pos = to;
        return !std.meta.eql(to, from);
    }

    /// A new version replaced `old` with `new` (see the file comment). False: the caret has
    /// nowhere to go (no text with stops is left), and the app leaves the mode.
    pub fn carry(c: *Caret, old: *const Document, old_doc: *const md.ir.Doc, new: *const Document, new_doc: *const md.ir.Doc, layout_serial: u32) bool {
        const pos = c.pos orelse return true;
        c.layout_serial = layout_serial;
        c.want_x_64 = null;
        c.pos = carried(pos, old, old_doc, new, new_doc);
        // The anchor follows its own text; with none left, the selection shrinks to the caret.
        if (c.anchor) |anchor| c.anchor = carried(anchor, old, old_doc, new, new_doc) orelse c.pos;
        c.lost = c.pos == null;
        return c.pos != null;
    }

    /// The same version laid out again (another width or scale). False as for `carry`.
    pub fn resync(c: *Caret, document: *const Document, layout_serial: u32) bool {
        const pos = c.pos orelse return true;
        c.layout_serial = layout_serial;
        c.want_x_64 = null;
        c.pos = caret.snap(document, pos) orelse caret.documentEdge(document, true);
        if (c.anchor) |anchor| c.anchor = caret.snap(document, anchor) orelse c.pos;
        c.lost = c.pos == null;
        return c.pos != null;
    }
};

fn carried(pos: Pos, old: *const Document, old_doc: *const md.ir.Doc, new: *const Document, new_doc: *const md.ir.Doc) ?Pos {
    if (new.laid_count == 0 or pos.text >= old.counts.texts) return null;
    const old_index = caret.laidOfText(old, pos.text);
    const old_laid = old.laid[old_index];
    const ordinal = pos.text - old_laid.from.texts;
    const new_index = new.findLaid(old_laid.key, old_index) orelse
        scroll_anchor.lastStartingBy(new, new_doc, old_doc.blocks.items(.src_start)[old_laid.block]);
    const new_laid = new.laid[new_index];
    const text = @min(new_laid.from.texts + ordinal, new_laid.to.texts -| 1);
    if (text >= new_laid.from.texts and text < new.counts.texts) {
        if (caret.snap(new, .{ .text = text, .byte = pos.byte })) |snapped| return snapped;
    }
    // The block lost its texts (or never had stops): the nearest text after it, else before.
    const after = caret.nextText(new, new_laid.from.texts -| 1, true);
    if (after) |index| return caret.firstStop(new, index);
    return caret.documentEdge(new, false);
}

/// The scroll that shows a line spanning `top_64..bottom_64` (scroll coordinates) in a viewport
/// `height_64` tall at `scroll_64`: unchanged if it is in view; by the least if it is less than
/// half a screen out; else centred (Vim's jump). Clamped to `0..max_64`.
pub fn follow(top_64: i32, bottom_64: i32, scroll_64: i32, height_64: i32, max_64: i32) i32 {
    assert(top_64 <= bottom_64 and height_64 >= 0);
    const half_64 = @divTrunc(height_64, 2);
    var to_64 = scroll_64;
    if (top_64 < scroll_64) {
        to_64 = if (scroll_64 - top_64 <= half_64) top_64 else centred(top_64, bottom_64, height_64);
    } else if (bottom_64 > scroll_64 + height_64) {
        const over_64 = bottom_64 - (scroll_64 + height_64);
        to_64 = if (over_64 <= half_64) scroll_64 + over_64 else centred(top_64, bottom_64, height_64);
    }
    return std.math.clamp(to_64, 0, @max(max_64, 0));
}

/// `zz` (`center`), `zt`, `zb`: the scroll putting a line spanning `top_64..bottom_64` there.
pub fn place(where: vim.machine.CaretView, top_64: i32, bottom_64: i32, height_64: i32, max_64: i32) i32 {
    const to_64 = switch (where) {
        .center => centred(top_64, bottom_64, height_64),
        .top => top_64,
        .bottom => bottom_64 - height_64,
    };
    return std.math.clamp(to_64, 0, @max(max_64, 0));
}

fn centred(top_64: i32, bottom_64: i32, height_64: i32) i32 {
    return top_64 + @divTrunc(bottom_64 - top_64, 2) - @divTrunc(height_64, 2);
}

/// After a move: the container holding the caret (if any) scrolls by the least that shows its
/// cell, with a 16 px margin at 1× (`scale`). Returns whether an offset changed.
pub fn reveal(hscroll: *hscroll_mod.HScroll, document: *const Document, pos: Pos, scale: f32) bool {
    const t = document.texts[pos.text];
    if (t.clip == layout.document.Text.no_clip or hscroll.focused != null) return false;
    const clip = document.clips[t.clip];
    const max_64 = clip.scrollMax64();
    if (max_64 <= 0) return false;
    const cell = caret.cell(document, pos);
    const x0_64 = t.x_64 + cell.x0_64 - clip.x_64;
    const x1_64 = t.x_64 + cell.x1_64 - clip.x_64;
    const margin_64: i32 = @intFromFloat(@round(16 * scale * 64));
    return hscroll.reveal(t.clip, x0_64, x1_64, clip.width_64, max_64, @min(margin_64, @divTrunc(clip.width_64, 4)));
}

const testing = std.testing;

test follow {
    const h = 1000;
    try testing.expectEqual(@as(i32, 500), follow(600, 620, 500, h, 10_000)); // in view
    try testing.expectEqual(@as(i32, 520), follow(1500, 1520, 500, h, 10_000)); // just below: by the least
    try testing.expectEqual(@as(i32, 480), follow(480, 500, 500, h, 10_000)); // just above
    try testing.expectEqual(@as(i32, 4010), follow(4500, 4520, 500, h, 10_000)); // far: centred
    try testing.expectEqual(@as(i32, 0), follow(10, 30, 3000, h, 10_000)); // far up, clamped
    try testing.expectEqual(@as(i32, 200), follow(9500, 9520, 0, h, 200)); // clamped to the end
}

test place {
    try testing.expectEqual(@as(i32, 1010), place(.center, 1500, 1520, 1000, 10_000));
    try testing.expectEqual(@as(i32, 1500), place(.top, 1500, 1520, 1000, 10_000));
    try testing.expectEqual(@as(i32, 520), place(.bottom, 1500, 1520, 1000, 10_000));
    try testing.expectEqual(@as(i32, 0), place(.bottom, 10, 30, 1000, 10_000));
}

test "reveal: scrolls a container by the least plus a margin, adds and drops its entry" {
    var hscroll: hscroll_mod.HScroll = .{};
    // A 100 px wide container with 400 px of scroll range; the caret's cell at 150..160.
    try testing.expect(hscroll.reveal(7, 150 * 64, 160 * 64, 100 * 64, 400 * 64, 10 * 64));
    try testing.expectEqual(@as(i32, 70 * 64), hscroll.entries()[0].offset_64);
    try testing.expect(!hscroll.reveal(7, 100 * 64, 110 * 64, 100 * 64, 400 * 64, 10 * 64)); // in view
    try testing.expect(hscroll.reveal(7, 0, 8 * 64, 100 * 64, 400 * 64, 10 * 64)); // back at the start
    try testing.expectEqual(@as(usize, 0), hscroll.entries().len);
    try testing.expect(hscroll.reveal(7, 495 * 64, 500 * 64, 100 * 64, 400 * 64, 10 * 64)); // clamped
    try testing.expectEqual(@as(i32, 400 * 64), hscroll.entries()[0].offset_64);
}

test "visual: v keeps its anchor when V follows, o swaps the ends, a yank lands on the earlier end" {
    var c: Caret = .{ .pos = .{ .text = 3, .byte = 5 } };
    c.startVisual(.char);
    try testing.expectEqual(Pos{ .text = 3, .byte = 5 }, c.anchor.?);
    c.pos = .{ .text = 1, .byte = 2 }; // moved back past the anchor
    c.startVisual(.line); // `V` after `v`: same anchor, now linewise
    try testing.expectEqual(Pos{ .text = 3, .byte = 5 }, c.anchor.?);
    try testing.expectEqual(selection.Kind.line, c.visual);
    c.swapEnds();
    try testing.expectEqual(Pos{ .text = 3, .byte = 5 }, c.pos.?);
    try testing.expectEqual(Pos{ .text = 1, .byte = 2 }, c.anchor.?);
    c.endVisualAtStart();
    try testing.expectEqual(Pos{ .text = 1, .byte = 2 }, c.pos.?);
    try testing.expectEqual(@as(?Pos, null), c.anchor);
    c.startVisual(.char);
    c.endVisual();
    try testing.expectEqual(@as(?Pos, null), c.anchor);
    try testing.expectEqual(Pos{ .text = 1, .byte = 2 }, c.pos.?); // Esc keeps the caret where it is.
}
