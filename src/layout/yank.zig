//! What `y` and `Y` copy (DESIGN §9, §17 `yank_text`/`yank_source`; M4 task 4b). Pure data plane
//! over the IR and a layout: the app picks the range and owns the clipboard.
//!
//! `y` (`renderedText`) gives what Chrome's `selection.toString()` gives for GitHub's HTML,
//! measured on every M2 fixture (`tests/yank/*.txt`): the texts' rendered bytes, joined the way
//! Blink's text iterator joins blocks, modelled as innerText's "required line breaks":
//! - entering a block needs 1 line break; leaving one needs 1, leaving a GitHub `<p>` 2 (a
//!   paragraph outside a tight list item: alert titles and footnote paragraphs included). Needs
//!   between two texts merge as their maximum; at the range's ends they are dropped.
//! - a table cell after another in its row adds a tab; cells and tight paragraphs are no block.
//! - generated content isn't copied: a footnote number's brackets (`Run.generated`), and the
//!   placeholder of an atomic inline (U+FFFC: a checkbox, the list a footnote's back-links
//!   follow), whose white space stays (" unchecked", "\n ↩", as Chrome).
//! - GitHub's hidden `<h2>Footnotes</h2>` is copied when the range crosses into the footnotes.
//! Separators come from walking the IR between two texts, so blocks without text (an empty code
//! block, an empty or padded cell) still count.
//!
//! `Y` (`sourceSpan`) gives the whole source lines from the first leaf block the range touches to
//! the last one's (§17): one contiguous slice of the source. Footnote definitions are drawn at
//! the end but may sit anywhere in the source, so a range crossing into them can take source
//! lines that aren't drawn between (a known simplification, ADR-056).
//!
//! Cost: linear in the selected bytes and the IR blocks between the range's ends. Nothing allocates.
const std = @import("std");
const md = @import("md");
const document_zig = @import("document.zig");
const selection = @import("selection.zig");

const ir = md.ir;
const assert = std.debug.assert;
const Document = document_zig.Document;
const Range = selection.Range;

pub const Error = error{
    /// The text doesn't fit the caller's buffer (`limits.clipboard_bytes_max`).
    YankTooLarge,
};

/// GitHub's visually hidden heading before the footnotes (`h2.sr-only`).
const footnotes_heading = "Footnotes";
const placeholder = "\u{FFFC}";

/// Where a text sits in the IR: in a leaf block, in an alert's title row (before the alert's
/// children), or on the back-link line after a footnote's children.
const Owner = struct {
    block: u32,
    at: enum { leaf, alert_title, after_children },
};

fn ownerOf(doc: *const ir.Doc, document: *const Document, index: u32) ?Owner {
    const t = document.texts[index];
    if (t.marker) return null;
    assert(t.box != ir.none);
    const box = document.boxes[t.box];
    if (box.alert_title) return .{ .block = box.block, .at = .alert_title };
    if (doc.blocks.items(.kind)[box.block] == .footnote_def) return .{ .block = box.block, .at = .after_children };
    return .{ .block = box.block, .at = .leaf };
}

/// `y`: the range's rendered text, written into `out` (see the file comment).
pub fn renderedText(doc: *const ir.Doc, document: *const Document, r: Range, out: []u8) Error![]const u8 {
    var w: Writer = .{ .out = out };
    var previous: ?Owner = null;
    for (r.start.text..r.end.text + 1) |index_usize| {
        const index: u32 = @intCast(index_usize);
        const owner = ownerOf(doc, document, index) orelse continue;
        if (previous) |from| try between(doc, &w, from, owner);
        previous = owner;
        const bytes = selection.bytesOf(document, r, index) orelse continue;
        try putText(doc, document, &w, index, bytes);
    }
    return out[0..w.len];
}

/// Text `index`'s bytes `bytes`, without its generated runs' bytes and placeholders. A reserved
/// image's U+FFFC placeholder is replaced by its alt text when the range covers it.
fn putText(doc: *const ir.Doc, document: *const Document, w: *Writer, index: u32, bytes: selection.Bytes) Error!void {
    const all = document.textBytes(index);
    const paragraph = document.paragraph(index);
    var at = bytes.start;
    for (paragraph.runs) |run| {
        if (!run.generated or run.glyph_start == run.glyph_end) continue;
        const first = paragraph.glyphs[run.glyph_start].cluster;
        const last = paragraph.glyphs[run.glyph_end - 1].cluster;
        const skip_end = last + (std.unicode.utf8ByteSequenceLength(all[last]) catch 1);
        if (skip_end <= at or first >= bytes.end) continue;
        if (first > at) try putVisible(doc, document, w, index, all, at, first);
        at = @max(at, @min(skip_end, bytes.end));
    }
    if (at < bytes.end) try putVisible(doc, document, w, index, all, at, bytes.end);
}

fn putVisible(doc: *const ir.Doc, document: *const Document, w: *Writer, index: u32, all: []const u8, start: usize, end: usize) Error!void {
    var at = start;
    while (at < end) {
        const relative = std.mem.indexOf(u8, all[at..end], placeholder) orelse {
            try w.put(all[at..end]);
            return;
        };
        const found = at + relative;
        try w.put(all[at..found]);
        if (imageAltAt(doc, document, index, @intCast(found))) |alt| try w.put(alt);
        at = found + placeholder.len;
    }
}

fn imageAltAt(doc: *const ir.Doc, document: *const Document, index: u32, byte: u32) ?[]const u8 {
    const t = document.texts[index];
    for (document.fragments[t.fragment_start..t.fragment_end]) |fragment| {
        if (fragment.kind != .image or fragment.placeholder_byte != byte) continue;
        const image = doc.images.get(fragment.image);
        const run = doc.runs.get(image.run);
        return doc.str(run.text_start, run.text_len);
    }
    return null;
}

/// The separators between a text in `from` and the next text, in `to`: the IR walked in
/// pre-order from leaving `from`'s position to entering `to`'s.
fn between(doc: *const ir.Doc, w: *Writer, from: Owner, to: Owner) Error!void {
    const blocks = doc.blocks.slice();
    const first_child = blocks.items(.first_child);
    const next_sibling = blocks.items(.next_sibling);
    const parent = blocks.items(.parent);
    if (from.block == to.block and from.at == to.at) return; // Two texts of one block: none in M2's layout.
    const Step = union(enum) { enter: u32, close: u32 };
    var step: Step = switch (from.at) {
        .leaf, .after_children => .{ .close = from.block },
        .alert_title => blk: {
            w.needBreaks(2); // The title row is a `<p>`.
            const child = first_child[from.block];
            break :blk if (child != ir.none) .{ .enter = child } else .{ .close = from.block };
        },
    };
    var steps: usize = 0;
    while (true) : (steps += 1) {
        assert(steps <= 2 * blocks.len); // Each block is entered and closed at most once.
        switch (step) {
            .close => |block| {
                if (to.at == .after_children and block == to.block) return;
                w.needBreaks(closeBreaks(doc, block));
                if (next_sibling[block] != ir.none) {
                    step = .{ .enter = next_sibling[block] };
                } else {
                    assert(parent[block] != ir.none); // `to` comes later in pre-order.
                    step = .{ .close = parent[block] };
                }
            },
            .enter => |block| {
                try enter(doc, w, block);
                if (block == to.block and to.at != .after_children) {
                    if (to.at == .alert_title) w.needBreaks(1);
                    return;
                }
                step = if (first_child[block] != ir.none) .{ .enter = first_child[block] } else .{ .close = block };
            },
        }
    }
}

fn enter(doc: *const ir.Doc, w: *Writer, block: u32) Error!void {
    const kind = doc.blocks.items(.kind)[block];
    switch (kind) {
        .cell => if (doc.blocks.items(.first_child)[doc.blocks.items(.parent)[block]] != block) try w.tab(),
        .paragraph => if (!inTightItem(doc, block)) w.needBreaks(1),
        .footnotes => {
            w.needBreaks(1);
            try w.put(footnotes_heading);
            w.needBreaks(1);
        },
        else => w.needBreaks(1),
    }
}

fn closeBreaks(doc: *const ir.Doc, block: u32) u8 {
    return switch (doc.blocks.items(.kind)[block]) {
        .document, .cell => 0,
        .paragraph => if (inTightItem(doc, block)) 0 else 2,
        else => 1,
    };
}

/// A tight list item's paragraph: cmark-gfm writes its text without a `<p>`.
fn inTightItem(doc: *const ir.Doc, block: u32) bool {
    const blocks = doc.blocks.slice();
    const item = blocks.items(.parent)[block];
    if (item == ir.none or blocks.items(.kind)[item] != .item) return false;
    const list = blocks.items(.parent)[item];
    assert(blocks.items(.kind)[list] == .list);
    return doc.lists.items(.tight)[blocks.items(.attr)[list]];
}

/// innerText's items: text, tabs, and pending required line breaks (merged as a maximum, dropped
/// before the first text and after the last).
const Writer = struct {
    out: []u8,
    len: usize = 0,
    breaks: u8 = 0,

    fn needBreaks(w: *Writer, count: u8) void {
        w.breaks = @max(w.breaks, count);
    }

    fn flush(w: *Writer) Error!void {
        defer w.breaks = 0;
        if (w.len == 0) return;
        if (w.len + w.breaks > w.out.len) return error.YankTooLarge;
        @memset(w.out[w.len..][0..w.breaks], '\n');
        w.len += w.breaks;
    }

    fn put(w: *Writer, bytes: []const u8) Error!void {
        if (bytes.len == 0) return;
        try w.flush();
        if (w.len + bytes.len > w.out.len) return error.YankTooLarge;
        @memcpy(w.out[w.len..][0..bytes.len], bytes);
        w.len += bytes.len;
    }

    fn tab(w: *Writer) Error!void {
        try w.flush();
        if (w.len == 0) return; // A range starting in a later cell: nothing before it to separate.
        if (w.len + 1 > w.out.len) return error.YankTooLarge;
        w.out[w.len] = '\t';
        w.len += 1;
    }
};

/// `Y`: the source lines of every leaf block the range touches (see the file comment).
pub fn sourceSpan(doc: *const ir.Doc, document: *const Document, r: Range) []const u8 {
    const src_start = doc.blocks.items(.src_start);
    const src_end = doc.blocks.items(.src_end);
    var start: u32 = std.math.maxInt(u32);
    var end: u32 = 0;
    for (r.start.text..r.end.text + 1) |index| {
        const owner = ownerOf(doc, document, @intCast(index)) orelse continue;
        // An alert's title is its first line; a back-link line, its definition's label line.
        const block_end = if (owner.at == .leaf) src_end[owner.block] else src_start[owner.block];
        start = @min(start, src_start[owner.block]);
        end = @max(end, block_end);
    }
    if (start > end) return doc.source[0..0]; // Only markers: nothing behind them.
    return wholeLines(doc.source, start, end);
}

/// `start..end` widened to whole lines, without the last line's line feed.
fn wholeLines(source: []const u8, start: u32, end: u32) []const u8 {
    assert(start <= end and end <= source.len);
    const line_start = if (std.mem.lastIndexOfScalar(u8, source[0..start], '\n')) |nl| nl + 1 else 0;
    const line_end = std.mem.indexOfScalarPos(u8, source, end, '\n') orelse source.len;
    return source[line_start..line_end];
}

const testing = std.testing;

test wholeLines {
    const source = "# a\n\npara one\nline two\n\nnext\n";
    try testing.expectEqualStrings("para one\nline two", wholeLines(source, 7, 18));
    try testing.expectEqualStrings("# a", wholeLines(source, 0, 3));
    try testing.expectEqualStrings("next", wholeLines(source, 26, 26));
}

test "Writer: breaks merge as a maximum and drop at both ends; tabs separate" {
    var buffer: [64]u8 = undefined;
    var w: Writer = .{ .out = &buffer };
    w.needBreaks(2); // Leading: dropped.
    try w.put("a");
    w.needBreaks(1);
    w.needBreaks(2);
    try w.put("b");
    try w.tab();
    try w.put("c");
    w.needBreaks(1); // Trailing: dropped.
    try testing.expectEqualStrings("a\n\nb\tc", buffer[0..w.len]);
    var tiny: [2]u8 = undefined;
    var full: Writer = .{ .out = &tiny };
    try full.put("ab");
    try testing.expectError(error.YankTooLarge, full.put("c"));
}
