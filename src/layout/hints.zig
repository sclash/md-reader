//! Hint targets (DESIGN §9, M4 task 3): what `f`/`F`/`yf` label on screen, where each label
//! goes, and where a jump lands. Pure data plane: the app decides when to look and what an
//! activation does; this reads the shown layout and the IR it was laid out from.
//!
//! Targets (3a): links (`a`), footnote references (`sup a`), footnote back-links (`↩`) and code
//! blocks (copy). 3b adds scroll containers wider than their box (wide tables and code: h-scroll
//! mode, labelled at their top-left and kept in the viewport like a code block's copy label); M5
//! adds `<details>` and images, M8 diagrams (pan/zoom mode, ADR-087). Inside a container scrolled sideways, fragments move
//! with its offset (`View.scrolls`), and those scrolled out of its box get no label.
//! A link wrapped over lines is one target at its first visible fragment, as Vimium labels an
//! element once at its first visible client rect. Labels sit at a fragment's top-left; a code
//! block's at its top-right, where GitHub's copy button is, kept inside the viewport when the
//! block's top has scrolled off.
//!
//! The label letters are shaped here too, once per layout (`Letters`): the frame composes labels
//! from them without touching HarfBuzz, and they follow every scale and zoom the layout does.
//!
//! Hot path estimate: `collect` runs once per `f`, over the fragments of the blocks in view (a
//! 4K screen: ≤ 100 blocks, ≤ 2 000 fragments): ≈ 10–30 µs. Nothing allocates.
const std = @import("std");
const limits = @import("limits");
const md = @import("md");
const text = @import("text");
const fonts = @import("fonts");
const style = @import("style");
const document_zig = @import("document.zig");
const inline_ = @import("inline.zig");
const images = @import("images.zig");
const units = @import("units.zig");

const assert = std.debug.assert;
const ir = md.ir;
const lines = text.lines;
const Document = document_zig.Document;
const Info = inline_.Info;

pub const Kind = enum(u8) { link, footnote_ref, backlink, code, scroll, image, diagram };

pub const Target = struct {
    kind: Kind,
    /// link: the IR link; footnote_ref: its IR run (`RunKind.footnote_ref`); backlink: the
    /// footnote's index in `footnote_defs`; code: the code block's IR block; scroll: the
    /// scroll container (`Document.clips`); diagram: its entry in `Document.diagrams`.
    index: u32,
    /// backlink: which reference it goes back to (1-based); else 0.
    number: u32 = 0,
    /// The text it is in (code: the code's text, what a copy takes; scroll: `ir.none`).
    text: u32,
    /// The label's corner, from the document's content box (y from its top, x from its left):
    /// its top-left, or with `right` its top-right.
    x_64: i32,
    y_64: i32,
    right: bool = false,
    /// image: what the size table knows (a broken image says why when its hint is used).
    image_status: images.Status = .ready,
};

/// The viewport in the document's content coordinates: [top_64, bottom_64), with the scroll
/// containers scrolled sideways. `scroll_targets`: label the wide ones (`yf` has nothing to yank
/// from them).
pub const View = struct {
    top_64: i32,
    bottom_64: i32,
    scrolls: []const document_zig.ClipScroll = &.{},
    scroll_targets: bool = true,
};

pub const Collected = struct {
    count: u32,
    /// False: `out` filled up and the targets after it got no label (the caller says so).
    complete: bool,
};

/// The targets in `view`, in document order (boxes in pre-order, a text's fragments by element),
/// as Vimium takes elements in DOM order. Not sorted by position: a footnote reference's raised
/// `sup` sits above its line's other links.
pub fn collect(document: *const Document, doc: *const ir.Doc, view: View, out: []Target) Collected {
    assert(view.top_64 <= view.bottom_64);
    assert(out.len <= limits.hint_targets_max);
    var collector: Collector = .{ .document = document, .doc = doc, .view = view, .out = out };
    const laid = document.laid[0..document.laid_count];
    var index = firstLaidBelow(laid, view.top_64);
    walk: while (index < laid.len and laid[index].top_64 < view.bottom_64) : (index += 1) {
        const block = laid[index];
        if (view.scroll_targets) {
            for (block.from.clips..block.to.clips) |clip| {
                if (!collector.scroll(block, @intCast(clip))) break :walk;
            }
        }
        for (document.boxes[block.from.boxes..block.to.boxes]) |box| {
            if (!collector.box(block, box)) break :walk;
        }
    }
    return .{ .count = collector.count, .complete = collector.complete };
}

const Collector = struct {
    document: *const Document,
    doc: *const ir.Doc,
    view: View,
    out: []Target,
    count: u32 = 0,
    complete: bool = true,

    /// Adds a scroll container wider than its box, if it meets the view; false once `out` is full.
    /// Before its block's boxes: a container comes before what it holds, in document order.
    /// A diagram's clip is its pan/zoom viewport, not a scroll target (the diagram box is).
    fn scroll(c: *Collector, laid: document_zig.Laid, clip: u32) bool {
        const box_clip = c.document.clips[clip];
        if (box_clip.scrollMax64() == 0) return true;
        for (c.document.diagrams[0..c.document.counts.diagrams]) |diagram| {
            if (diagram.clip == clip) return true;
        }
        const top_64 = laid.top_64 + box_clip.y_64;
        if (top_64 >= c.view.bottom_64 or top_64 + box_clip.height_64 <= c.view.top_64) return true;
        return c.push(.{ .kind = .scroll, .index = clip, .text = ir.none, .x_64 = box_clip.x_64, .y_64 = @max(top_64, c.view.top_64) });
    }

    /// The rendered diagram of IR block `block`, if it has one (a fence fallback to source does
    /// not: it stays a code-like block, with no pan/zoom).
    fn diagramOf(c: *Collector, block: u32) ?u32 {
        for (c.document.diagrams[0..c.document.counts.diagrams], 0..) |diagram, index| {
            if (diagram.block == block) return @intCast(index);
        }
        return null;
    }

    /// Adds the targets of one box; false once `out` is full.
    fn box(c: *Collector, laid: document_zig.Laid, b: document_zig.Box) bool {
        const top_64 = laid.top_64 + b.y_64;
        if (top_64 >= c.view.bottom_64 or top_64 + b.height_64 <= c.view.top_64) return true;
        if (c.doc.blocks.items(.kind)[b.block] == .diagram) {
            // `yf` has nothing to yank from a diagram, as from a scroll container.
            if (!c.view.scroll_targets) return true;
            const diagram_index = c.diagramOf(b.block) orelse return true;
            const diagram = c.document.diagrams[diagram_index];
            return c.push(.{ .kind = .diagram, .index = diagram_index, .text = ir.none, .x_64 = diagram.x_64, .y_64 = @max(laid.top_64 + diagram.y_64, c.view.top_64) });
        }
        if (b.text == ir.none) return true;
        if (c.doc.blocks.items(.kind)[b.block] == .code) {
            // Inside the viewport when its top has scrolled off.
            return c.push(.{ .kind = .code, .index = b.block, .text = b.text, .x_64 = b.x_64 + b.width_64, .y_64 = @max(top_64, c.view.top_64), .right = true });
        }
        const t = c.document.texts[b.text];
        const first_target = c.count;
        for (c.document.fragments[t.fragment_start..t.fragment_end]) |fragment| {
            if (fragment.key == ir.none) continue;
            const y_64 = laid.top_64 + fragment.y_64;
            if (y_64 >= c.view.bottom_64 or y_64 + fragment.height_64 <= c.view.top_64) continue;
            const x_64 = fragment.x_64 - document_zig.ClipScroll.offsetOf(c.view.scrolls, t.clip);
            if (t.clip != document_zig.Text.no_clip) {
                const clip = c.document.clips[t.clip];
                if (x_64 >= clip.x_64 + clip.width_64 or x_64 + fragment.width_64 <= clip.x_64) continue;
            }
            // Once per element: a footnote reference's `sup` and `a`, a wrapped link's lines.
            const seen = for (c.out[first_target..c.count]) |earlier| {
                if (earlier.text == b.text and keyOf(earlier) == fragment.key) break true;
            } else false;
            if (seen) continue;
            var target: Target = .{ .kind = .link, .index = fragment.key, .text = b.text, .x_64 = x_64, .y_64 = y_64 };
            if (fragment.key & Info.image_key_bit != 0) {
                target.kind = .image;
                target.index = fragment.key & ~Info.image_key_bit;
                target.image_status = c.document.images.get(target.index).status;
            } else if (fragment.key & Info.footnote_key_bit != 0) {
                target.kind = .footnote_ref;
                target.index = fragment.key & ~Info.footnote_key_bit;
            } else if (fragment.key & Info.backlink_key_bit != 0) {
                target.kind = .backlink;
                target.number = fragment.key & ~Info.backlink_key_bit;
                target.index = footnoteOf(c.doc, b.block) orelse continue;
            }
            if (!c.push(target)) return false;
        }
        return true;
    }

    fn push(c: *Collector, target: Target) bool {
        if (c.count == c.out.len) {
            c.complete = false;
            return false;
        }
        c.out[c.count] = target;
        c.count += 1;
        return true;
    }
};

/// The fragment key a target came from (`collect`'s dedupe).
fn keyOf(target: Target) u32 {
    return switch (target.kind) {
        .link => target.index,
        .footnote_ref => target.index | Info.footnote_key_bit,
        .backlink => target.number | Info.backlink_key_bit,
        .image => target.index | Info.image_key_bit,
        .code, .scroll, .diagram => ir.none,
    };
}

/// The first top-level block whose bottom is below `y_64` (tops increase).
fn firstLaidBelow(laid: []const document_zig.Laid, y_64: i32) usize {
    var low: usize = 0;
    var high: usize = laid.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (laid[mid].top_64 + laid[mid].height_64 <= y_64) low = mid + 1 else high = mid;
    }
    return low;
}

/// The footnote (index into `footnote_defs`) block `block` is in, or null.
fn footnoteOf(doc: *const ir.Doc, block: u32) ?u32 {
    const kinds = doc.blocks.items(.kind);
    const parents = doc.blocks.items(.parent);
    var at = block;
    while (at != ir.none) : (at = parents[at]) {
        if (kinds[at] == .footnote_def) return doc.blocks.items(.attr)[at];
    }
    return null;
}

/// The top of IR block `block`'s first box, from the content top; null if it has none.
pub fn blockTop(document: *const Document, block: u32) ?i32 {
    for (document.laid[0..document.laid_count]) |laid| {
        for (document.boxes[laid.from.boxes..laid.to.boxes]) |b| {
            if (b.block == block) return laid.top_64 + b.y_64;
        }
    }
    return null;
}

/// Where back-link `number` of footnote `footnote` goes: the top of that reference's first
/// fragment (cmark-gfm numbers a footnote's references in document order, as the IR's runs are).
pub fn referenceTop(document: *const Document, doc: *const ir.Doc, footnote: u32, number: u32) ?i32 {
    assert(number >= 1);
    const kinds = doc.runs.items(.kind);
    const links = doc.runs.items(.link);
    var seen: u32 = 0;
    const run = for (kinds, links, 0..) |kind, link, index| {
        if (kind != .footnote_ref or link != footnote) continue;
        seen += 1;
        if (seen == number) break index;
    } else return null;
    const key = Info.footnote_key_bit | @as(u32, @intCast(run));
    for (document.laid[0..document.laid_count]) |laid| {
        for (document.fragments[laid.from.fragments..laid.to.fragments]) |fragment| {
            if (fragment.key == key) return laid.top_64 + fragment.y_64;
        }
    }
    return null;
}

/// The heading `#fragment` names (GitHub's `user-content-` ids are the slugs): the top of its box,
/// or null. `fragment` is the href after `#`, percent-decoded here; an exact match wins, then one
/// ignoring ASCII case (GitHub's own anchor script lower-cases a hash it can't find).
pub fn anchorTop(document: *const Document, doc: *const ir.Doc, fragment: []const u8) ?i32 {
    var buffer: [limits.command_line_bytes_max * 4]u8 = undefined;
    const name = percentDecode(fragment, &buffer) orelse return null;
    const slugs = doc.headings.items(.slug_start);
    const lens = doc.headings.items(.slug_len);
    const blocks = doc.headings.items(.block);
    var folded: ?u32 = null;
    for (slugs, lens, blocks) |start, len, block| {
        const slug = doc.str(start, len);
        if (std.mem.eql(u8, slug, name)) return blockTop(document, block);
        if (folded == null and std.ascii.eqlIgnoreCase(slug, name)) folded = block;
    }
    return if (folded) |block| blockTop(document, block) else null;
}

/// `%XX` → the byte; null if it doesn't fit `out` or an escape is malformed.
pub fn percentDecode(in: []const u8, out: []u8) ?[]const u8 {
    var len: usize = 0;
    var index: usize = 0;
    while (index < in.len) : (len += 1) {
        if (len == out.len) return null;
        if (in[index] != '%') {
            out[len] = in[index];
            index += 1;
            continue;
        }
        if (index + 3 > in.len) return null;
        out[len] = std.fmt.parseInt(u8, in[index + 1 .. index + 3], 16) catch return null;
        index += 3;
    }
    return out[0..len];
}

/// The hint alphabet upper-cased in the label font (`style.hint`), shaped one letter at a time:
/// a label draws letter by letter, so no kerning between its letters (Vimium's labels are one
/// to three letters; the difference is at most a pixel).
pub const Letters = struct {
    face: fonts.FaceId = 0,
    size_64: u32 = 0,
    fallback: bool = false,
    ids: [style.hint.alphabet.len]u32 = @splat(lines.Glyph.hidden),
    advances_64: [style.hint.alphabet.len]i32 = @splat(0),
    /// The label font's content area (whole pixels, as Chrome rounds them).
    ascent_64: i32 = 0,
    descent_64: i32 = 0,

    /// The letter of `char` (a lowercase alphabet character), as an index into `ids`.
    pub fn of(char: u8) ?usize {
        return std.mem.indexOfScalar(u8, style.hint.alphabet, char);
    }

    /// A label's text width: its letters' advances.
    pub fn width64(letters: *const Letters, label: []const u8) i32 {
        var width_64: i32 = 0;
        for (label) |char| width_64 += letters.advances_64[of(char).?];
        return width_64;
    }
};

pub const letters_text = blk: {
    // "F J D …" with a space after each letter: one glyph each, and its advance up to the space.
    var bytes: [2 * style.hint.alphabet.len]u8 = undefined;
    for (style.hint.alphabet, 0..) |char, index| {
        bytes[2 * index] = std.ascii.toUpper(char);
        bytes[2 * index + 1] = ' ';
    }
    const final = bytes;
    break :blk &final;
};

/// Shapes the alphabet in the label font at `u`'s scale (the layout calls it once per layout).
pub fn layoutLetters(pipeline: lines.Pipeline, buffers: *lines.Buffers, u: units.Units, positioning: lines.Positioning) lines.Error!Letters {
    const s: inline_.Style = .{ .font_css_px = style.hint.font_css_px, .line_height = 1, .family = .body, .bold = true, .paint = .fg_default };
    const strut = inline_.strut(pipeline.faces, s, u, positioning);
    const spans = [1]lines.Span{.{
        .end = letters_text.len,
        .format = .{ .family = .body, .style = .bold },
        .size_64 = u.glyphSize(s.font_css_px),
        .preserve_spaces = true,
    }};
    const paragraph = try lines.layout(pipeline, buffers, letters_text, &spans, std.math.maxInt(i32) / 2, strut, positioning);
    assert(paragraph.lines.len == 1);
    var letters: Letters = .{ .size_64 = spans[0].size_64, .ascent_64 = strut.area.ascent_64, .descent_64 = strut.area.descent_64 };
    const run = paragraph.runs[0];
    letters.face = run.face;
    letters.fallback = run.fallback;
    for (paragraph.runs) |other| assert(other.face == run.face); // Noto Sans has A–Z.
    for (paragraph.glyphs, 0..) |glyph, index| {
        if (glyph.cluster % 2 != 0) continue; // A space.
        const letter = glyph.cluster / 2;
        assert(index + 1 < paragraph.glyphs.len and paragraph.glyphs[index + 1].cluster == glyph.cluster + 1);
        letters.ids[letter] = glyph.id;
        letters.advances_64[letter] = paragraph.glyphs[index + 1].x_64 - glyph.x_64;
    }
    for (letters.ids) |id| assert(id != lines.Glyph.hidden);
    return letters;
}

test percentDecode {
    var buffer: [16]u8 = undefined;
    try std.testing.expectEqualStrings("a b", percentDecode("a%20b", &buffer).?);
    try std.testing.expectEqualStrings("日", percentDecode("%E6%97%A5", &buffer).?);
    try std.testing.expect(percentDecode("%2", &buffer) == null);
    try std.testing.expect(percentDecode("%zz", &buffer) == null);
    try std.testing.expect(percentDecode("0123456789abcdefg", &buffer) == null);
}

test firstLaidBelow {
    const at = struct {
        fn laid(top_64: i32, height_64: i32) document_zig.Laid {
            return .{ .block = 0, .key = 0, .top_64 = top_64, .height_64 = height_64, .from = .{}, .to = .{} };
        }
    };
    const laid = [_]document_zig.Laid{ at.laid(0, 100), at.laid(150, 100), at.laid(300, 100) };
    try std.testing.expectEqual(@as(usize, 0), firstLaidBelow(&laid, 0));
    try std.testing.expectEqual(@as(usize, 1), firstLaidBelow(&laid, 100)); // The gap: the next one.
    try std.testing.expectEqual(@as(usize, 1), firstLaidBelow(&laid, 249));
    try std.testing.expectEqual(@as(usize, 3), firstLaidBelow(&laid, 400));
}
