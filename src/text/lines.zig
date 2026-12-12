//! Paragraph layout (DESIGN §5): one paragraph of styled spans → lines of positioned glyphs at a
//! given width. Greedy fill (ADR-014) over Chrome's break opportunities (`line_breaks.zig`), as
//! Chrome fills lines under GitHub's `word-wrap: break-word`:
//! - a line ends at the last opportunity where its text still fits. Spaces at the end of a line
//!   hang: they don't count toward the width (CSS `white-space: normal`);
//! - a hard break (LF, CR, VT, FF, NEL, LS, PS) always ends its line, and its glyph is hidden;
//! - other C0 controls and DEL are hidden and take no width (Blink's TreatAsZeroWidthSpace; fonts
//!   map them to `.notdef`, a tofu box); a tab is hidden and takes a space's advance, as it does
//!   in Chrome's `white-space: normal`, or in a `Span.tab_size` span (`pre`) advances to the next
//!   tab stop (`tabAdvance`, Blink's rule);
//! - when no opportunity on the line fits (an overlong word), the line ends at the last grapheme
//!   boundary that fits, and it always holds at least one grapheme.
//! No hyphenation; a soft hyphen breaks without showing a hyphen (HarfBuzz hides U+00AD).
//!
//! Shaping units stay the itemizer's space-delimited words (user's choice, M1: measured as fast
//! as words cut at every opportunity, and it is Chrome's model). So a line may end inside a shaped
//! word (after a hyphen, slash or dash, or in the break-word fallback). The cut falls at a HarfBuzz
//! cluster boundary, so a ligature is never split, and the glyphs keep the advances they got in the
//! whole word: a kern across a taken break would be counted at the line end (none of the 1 098
//! intra-word opportunities in the 57 KB nixpkgs README has one).
//!
//! Units: advances and pen positions in 1/65536 px (`_16`, the precision HarfBuzz gives Chrome),
//! summed exactly as integers. With `.whole_pixel` positioning each advance is whole pixels: the
//! glyph's light-hinted advance (`AdvanceCache`, ADR-031) plus its kerning rounded on its own, as
//! Chrome does on Linux at a device scale ≤ 1 (ADR-022). Outputs in 1/64 px (`_64`). All physical pixels: the display scale
//! is already in the sizes and the width.
//!
//! Measured (`zig build bench`, ReleaseFast, the 57 KB README at 830 px): a warm re-layout costs
//! 35–42 ns/byte (2.0–2.4 ms), nearly the same at 1× and above (whole-pixel: 1–6 ns more per glyph):
//! itemizer 7.8 ns, break opportunities 5.9 ns (the ASCII path ≈ 4.6, libunibreak 13 for paragraphs
//! with non-ASCII text), word lookups ≈ 3.4 ns (24 ns per word), the rest (advance conversion,
//! greedy fill, runs) ≈ 20 ns. The estimate was ≈ 50 ns/byte; it was 74 before task 6's grapheme
//! fast path and cached nominal advances.
//! Memory: the caller owns every buffer (`Buffers`); nothing allocates here. A shape-cache miss
//! shapes with HarfBuzz (its internal mallocs are ADR-005's flagged exception).
const std = @import("std");
const limits = @import("limits");
const fonts = @import("fonts");
const hb = @import("hb.zig");
const unibreak = @import("unibreak.zig");
const line_breaks = @import("line_breaks.zig");
const itemize = @import("itemize.zig");
const FaceMemo = @import("fallback.zig").FaceMemo;
const FaceTable = @import("faces.zig").FaceTable;
const ShapeCache = @import("shape_cache.zig").ShapeCache;
const AdvanceCache = @import("advance_cache.zig").AdvanceCache;

const assert = std.debug.assert;

/// Text of one format and size. Spans are contiguous: the first starts at 0, each next one where
/// the previous ended, and the last ends at the end of the text.
pub const Span = struct {
    end: u32,
    format: itemize.Format,
    /// Font size in 1/64 px.
    size_64: u32,
    /// The caller's name for how the span is painted (layout: an index into its paint table).
    /// Runs never mix tags, so each run draws in one paint.
    tag: u32 = 0,
    /// The inline box its text sits in (CSS 2.1 §10.8) when it isn't the paragraph's strut: another
    /// font or line height (inline code, `sup`, an emoji box). A line grows to hold the boxes of
    /// the spans on it. Null: the strut's.
    box: ?Strut = null,
    /// `vertical-align` (y down): moves the text and its box.
    shift_64: i32 = 0,
    /// `position: relative` (y down): moves the text only, after the line box is set.
    offset_64: i32 = 0,
    /// When Blink paints the span's text inside a box of its own element (a box fragment: inline
    /// code's background and padding, a `sup`'s layer, an inline-block's line box), how far that
    /// box's top lies above the text's baseline (after `shift_64` and `offset_64`). Blink rounds the
    /// text's baseline against that top (`Run.snap_top_64`). Null: a culled inline, whose text
    /// rounds against its line box's top.
    paint_top_64: ?i32 = null,
    /// Padding and border at the start and the end of the span's element. They take room before
    /// its first glyph and after its last, so a wrapped element has them only on its first and
    /// last fragment (`box-decoration-break: slice`).
    inset_start_64: i32 = 0,
    inset_end_64: i32 = 0,
    /// `white-space: break-spaces`: its spaces and tabs don't hang, and a line may end after each.
    preserve_spaces: bool = false,
    /// `tab-size` in spaces for a text that only breaks at hard breaks (`white-space: pre`): a tab
    /// advances to the next tab stop from its line's start (`tabAdvance`). 0: a tab takes a
    /// space's advance (white space that may wrap, where the line's start isn't known yet).
    tab_size: u8 = 0,
    /// An atomic inline (a replaced element or an inline-block: a task checkbox, M5's images):
    /// the span's text is one placeholder character (U+FFFC, as Blink's text content has), which
    /// isn't shaped. It becomes one hidden glyph that advances the pen by the box's margin-box
    /// width, negative margins included (so it may be negative), and `box` places it vertically.
    /// It isn't text: a line's text extent and content area leave it out.
    atomic_advance_64: ?i32 = null,
    /// CSS generated content (`::before`/`::after`, e.g. GitHub's brackets around a footnote
    /// number): drawn, but not the document's text, so a copy leaves it out (Chrome's
    /// `selection.toString()` does). Its runs say so (`Run.generated`).
    generated: bool = false,

    pub const atomic_text = "\u{FFFC}";
};

/// A font's content area at a size, as Chrome computes it: ascent and descent each rounded to a
/// whole pixel. Text fragments (and their backgrounds) span it.
pub const ContentArea = struct {
    ascent_64: i32,
    descent_64: i32,

    /// With subpixel positioning (Chrome on Linux above 1×), a descent that rounds down borrows a
    /// pixel from the ascent, so descenders aren't cut (Blink's `FontMetrics::
    /// AscentDescentWithHacks`). Measured in Chromium at 2×: Noto Sans 32 px is 33 + 10 (not
    /// 34 + 9), Liberation Mono 27.2 px is 22 + 9; the line boxes of inline code only match with it.
    pub fn init(font: *const hb.Font, size_64: u32, positioning: Positioning) ContentArea {
        assert(size_64 > 0);
        const extents = font.extents();
        var area: ContentArea = .{
            .ascent_64 = roundToPixel(extents.ascender, font.upem, size_64),
            .descent_64 = roundToPixel(-extents.descender, font.upem, size_64),
        };
        const rounded_down = @as(i64, area.descent_64) * font.upem < @as(i64, -extents.descender) * size_64;
        if (positioning == .subpixel and rounded_down and area.ascent_64 >= 64) {
            area.ascent_64 -= 64;
            area.descent_64 += 64;
        }
        return area;
    }
};

/// The box an inline box (or the CSS strut) adds to every line it is on: `line_height_64` tall,
/// its baseline `baseline_64` below its top.
pub const Strut = struct {
    line_height_64: i32,
    /// From the top of the box.
    baseline_64: i32,
    /// Its font's content area (what Chrome reports as the rects of its text).
    area: ContentArea,

    /// Chrome's inline box for a font: the content area, with half the leading above it. Blink
    /// halves the leading in LayoutUnits (C++ division, toward zero), then floors that to a whole
    /// pixel (`FontHeight::AddLeading`). Measured: an h6 at 1× (13.6 px Noto Sans, line height
    /// 16.984375 px, leading -2.015625 px) puts its text 1 px above the line box, not 2. A line
    /// height of 0 (`sup`) gives a box of no height that never grows a line.
    pub fn init(font: *const hb.Font, size_64: u32, line_height_64: i32, positioning: Positioning) Strut {
        assert(size_64 > 0 and line_height_64 >= 0);
        const area: ContentArea = .init(font, size_64, positioning);
        const leading_64 = line_height_64 - (area.ascent_64 + area.descent_64);
        const above_64 = @divFloor(@divTrunc(leading_64, 2), 64) * 64;
        return .{ .line_height_64 = line_height_64, .baseline_64 = above_64 + area.ascent_64, .area = area };
    }
};

/// A glyph placed on its line.
pub const Glyph = struct {
    /// Glyph index in its run's face, or `hidden` (a hard break, a tab or a control: nothing to draw).
    id: u32,
    /// Byte offset in the paragraph's text of the first character the glyph belongs to.
    cluster: u32,
    /// From the line's left edge (pen position plus the glyph's offset).
    x_64: i32,
    /// From the baseline, y down.
    y_64: i32,

    pub const hidden: u32 = std.math.maxInt(u32);
};

/// An explicit run colour (math `\color`), overriding the palette `Run.tag`.
pub const Color = extern struct { r: u8, g: u8, b: u8, a: u8 = 255 };

/// Consecutive glyphs of one line with one face, size and span.
pub const Run = struct {
    glyph_start: u32,
    glyph_end: u32,
    size_64: u32,
    /// The `Span.tag` of the glyphs.
    tag: u32,
    /// A colour outside the theme palette (math `\color`); null: `tag`.
    color: ?Color = null,
    face: fonts.FaceId,
    /// Its face is a system fallback for its span (`FontSet.inStack`): Chrome draws it at whole
    /// pixels (no subpixel bins), as it advances it (ADR-033).
    fallback: bool,
    /// Its span is generated content (`Span.generated`): a copy skips its glyphs' bytes.
    generated: bool,
    /// Its span: an index into the spans `layout` was given.
    span: u32,
    /// Its text on the line, from the line's left edge: the pen before its first glyph to the pen
    /// after its last visible one (hanging spaces don't count), padding excluded.
    x_64: i32,
    width_64: i32,
    /// The span's start (end) padding, when the run holds the span's first (last) glyph: the
    /// element's fragment reaches `inset_start_64` before the text and `inset_end_64` after it.
    inset_start_64: i32,
    inset_end_64: i32,
    /// From the paragraph's top: the box Blink paints the run's text from (its line box's top, or
    /// its element's box with `Span.paint_top_64`). Blink rounds that top to a whole pixel and
    /// moves the text with it (`text_fragment_painter.cc`, `ComputePhysicalBoxGeometry`), then
    /// rounds the baseline: a baseline at .75 px under a padded box at .35 px draws 1 px higher.
    snap_top_64: i32,
};

pub const Line = struct {
    glyph_start: u32,
    glyph_end: u32,
    run_start: u32,
    run_end: u32,
    /// The line's text, hanging spaces and hard breaks included.
    byte_start: u32,
    byte_end: u32,
    /// Its visible text, as Chrome's text rects cover it: from the line's left edge to the first
    /// glyph, and the width to the end of the last one, without hanging spaces or the padding of
    /// an inline box at either end. The width rounds up to 1/64 px, as Blink sizes a text fragment
    /// (measured: Chromium's line widths at 1.25× and 2× are the exact sum rounded up). Wider than
    /// the paragraph only when the line is a single grapheme (or ligature) that doesn't fit.
    x_64: i32,
    width_64: i32,
    /// The line box, from the paragraph's top: tall enough for the strut and every inline box on
    /// the line (`Span.box`).
    top_64: i32,
    height_64: i32,
    /// From the paragraph's top.
    baseline_64: i32,
    /// The union of its runs' content areas (each span's box font, shifted and offset), from the
    /// paragraph's top: the vertical extent of Chrome's text rects for the line.
    area_top_64: i32,
    area_bottom_64: i32,
};

/// Slices into the `Buffers` it was laid out with: valid until the next `layout` on them.
pub const Paragraph = struct {
    glyphs: []const Glyph,
    runs: []const Run,
    lines: []const Line,
    height_64: i32,
};

/// The text pipeline's shared state, as `layout` uses it.
pub const Pipeline = struct {
    set: *const fonts.FontSet,
    memo: *FaceMemo,
    faces: *FaceTable,
    shaper: *hb.Shaper,
    cache: *ShapeCache,
    /// Hinted advances for whole-pixel positioning (ADR-031).
    advances: *AdvanceCache,
};

/// Scratch and output for paragraphs of up to `text_bytes_max` bytes and `glyphs_max` glyphs,
/// allocated once (for M1's tests and tools; M2's layout arena replaces `init`).
pub const Buffers = struct {
    // Scratch, one entry per text byte.
    graphemes: []u8,
    line_breaks: []unibreak.LineBreak,
    words: []itemize.Word,
    /// One per word: a word's glyphs with its face and size (runs before lines cut them).
    pieces: []Piece,
    shaped: []hb.Glyph,
    /// Pen position before each glyph, and after the last.
    pen_16: []i64,
    /// Per glyph: it hangs at the end of a line (collapsible spaces, hard breaks, controls).
    hangs: []bool,
    // Output. Lines hold ≥ 1 glyph and runs are pieces cut by lines, so only glyphs can overflow.
    glyphs: []Glyph,
    runs: []Run,
    lines: []Line,

    pub fn init(allocator: std.mem.Allocator, text_bytes_max: u32, glyphs_max: u32) !Buffers {
        assert(text_bytes_max > 0 and glyphs_max > 0);
        var buffers: Buffers = undefined;
        inline for (@typeInfo(Buffers).@"struct".field_names) |name| @field(buffers, name) = &.{};
        errdefer buffers.deinit(allocator);
        buffers.graphemes = try allocator.alloc(u8, text_bytes_max);
        buffers.line_breaks = try allocator.alloc(unibreak.LineBreak, text_bytes_max);
        buffers.words = try allocator.alloc(itemize.Word, text_bytes_max);
        buffers.pieces = try allocator.alloc(Piece, text_bytes_max);
        buffers.shaped = try allocator.alloc(hb.Glyph, limits.shape_glyphs_max);
        buffers.pen_16 = try allocator.alloc(i64, @as(usize, glyphs_max) + 1);
        buffers.hangs = try allocator.alloc(bool, glyphs_max);
        buffers.glyphs = try allocator.alloc(Glyph, glyphs_max);
        buffers.runs = try allocator.alloc(Run, @as(usize, text_bytes_max) + glyphs_max);
        buffers.lines = try allocator.alloc(Line, glyphs_max);
        return buffers;
    }

    pub fn deinit(buffers: *Buffers, allocator: std.mem.Allocator) void {
        inline for (@typeInfo(Buffers).@"struct".field_names) |name| allocator.free(@field(buffers, name));
        buffers.* = undefined;
    }
};

/// Consecutive glyphs of one span with one face (runs before lines cut them).
pub const Piece = struct {
    glyph_end: u32,
    size_64: u32,
    tag: u32,
    face: fonts.FaceId,
    /// See `Run.fallback`.
    fallback: bool,
    span: u32,
    /// It holds its span's first (last) glyph.
    opens: bool,
    closes: bool,
};

/// `ParagraphTooTall`: its lines would pass `limits.layout_height_px_max` (a huge paragraph in a
/// very narrow column), where positions in 1/64 px could overflow an i32.
pub const Error = error{ ShapeFailed, TooManyGlyphs, ParagraphTooTall };

/// How glyph advances are positioned. Chrome on Linux turns subpixel positioning on only above a
/// device scale of 1; at 1× every advance is the hinted one, a whole pixel (measured in Chromium
/// 158: "supercalifragilisticexpialidocious" is 247 px at 1×, 242.79 px at 1.25×–2×). ADR-022.
pub const Positioning = enum {
    subpixel,
    whole_pixel,

    pub fn forScale(scale: f32) Positioning {
        assert(scale > 0);
        return if (scale > 1) .subpixel else .whole_pixel;
    }
};

/// Lays out `text` (styled by `spans`) in lines at most `width_64` wide.
pub fn layout(
    pipeline: Pipeline,
    buffers: *Buffers,
    text: []const u8,
    spans: []const Span,
    width_64: i32,
    strut: Strut,
    positioning: Positioning,
) Error!Paragraph {
    return layoutWith(pipeline, buffers, text, spans, width_64, strut, positioning, .{});
}

pub const Options = struct {
    /// `word-wrap: break-word`'s fallback: a word wider than the line breaks between graphemes.
    /// CSS leaves it out of min-content sizes (a table column's), so measuring turns it off.
    break_word: bool = true,
};

/// `layout`, with `options`.
pub fn layoutWith(
    pipeline: Pipeline,
    buffers: *Buffers,
    text: []const u8,
    spans: []const Span,
    width_64: i32,
    strut: Strut,
    positioning: Positioning,
    options: Options,
) Error!Paragraph {
    assert(text.len > 0 and text.len <= buffers.graphemes.len);
    assert(spans.len > 0 and spans[spans.len - 1].end == text.len);
    assert(width_64 > 0);
    const shaped = try shapeSpans(pipeline, buffers, text, spans, positioning);
    line_breaks.find(text, buffers.line_breaks[0..text.len]);
    preserveBreaks(text, spans, buffers.line_breaks[0..text.len]);
    const pass: Pass = .{
        .text = text,
        .glyphs = buffers.glyphs[0..shaped.glyph_count],
        .pen_16 = buffers.pen_16[0 .. shaped.glyph_count + 1],
        .hangs = buffers.hangs[0..shaped.glyph_count],
        .graphemes = buffers.graphemes[0..text.len],
        .line_breaks = buffers.line_breaks[0..text.len],
        .spans = spans,
        .width_16 = @as(i64, width_64) * 1024,
        .break_word = options.break_word,
    };
    var line_count: u32 = 0;
    var run_count: u32 = 0;
    var piece: u32 = 0;
    var start: u32 = 0;
    var top_64: i64 = 0;
    const height_max_64: i64 = @as(i64, limits.layout_height_px_max) * 64;
    while (start < shaped.glyph_count) : (line_count += 1) {
        const end = pass.lineEnd(start);
        assert(end > start and end <= shaped.glyph_count);
        const run_start = run_count;
        run_count = cutRuns(buffers, buffers.pieces[0..shaped.piece_count], spans, &piece, start, end, run_count);
        const runs = buffers.runs[run_start..run_count];
        const box = lineBox(runs, spans, strut);
        const height_64 = box.above_64 + box.below_64;
        if (top_64 + height_64 > height_max_64) return error.ParagraphTooTall;
        const baseline_64: i32 = @intCast(top_64 + box.above_64);
        const extent = pass.placeLine(runs, start, end);
        const area = areaOf(runs, spans, strut, baseline_64);
        snapTops(runs, spans, @intCast(top_64), baseline_64);
        buffers.lines[line_count] = .{
            .glyph_start = start,
            .glyph_end = end,
            .run_start = run_start,
            .run_end = run_count,
            .byte_start = if (start == 0) 0 else pass.glyphs[start].cluster,
            .byte_end = if (end == shaped.glyph_count) @intCast(text.len) else pass.glyphs[end].cluster,
            .x_64 = extent.x_64,
            .width_64 = extent.width_64,
            .top_64 = @intCast(top_64),
            .height_64 = height_64,
            .baseline_64 = baseline_64,
            .area_top_64 = area.above_64,
            .area_bottom_64 = area.below_64,
        };
        top_64 += height_64;
        start = end;
    }
    assert(line_count > 0);
    return .{
        .glyphs = buffers.glyphs[0..shaped.glyph_count],
        .runs = buffers.runs[0..run_count],
        .lines = buffers.lines[0..line_count],
        .height_64 = @intCast(top_64),
    };
}

/// The inline size of `line` (Blink's line box contents): from the line's left edge to the end of
/// its last visible run, that run's end padding included (an inline box's). A table column's
/// min/max-content sizes are the widest lines of its cells laid out narrow and unbounded.
pub fn lineInlineSize(paragraph: Paragraph, line: Line) i32 {
    var right_64: i32 = 0;
    for (paragraph.runs[line.run_start..line.run_end]) |run| {
        if (run.width_64 == 0 and run.inset_start_64 == 0 and run.inset_end_64 == 0) continue;
        right_64 = @max(right_64, run.x_64 + run.width_64 + run.inset_end_64);
    }
    assert(right_64 >= 0);
    return right_64;
}

pub const Align = enum { start, center, end };

/// CSS `text-align` on a laid-out paragraph `width_64` wide: moves each line's glyphs, runs and
/// text extent by the free space (`center`: half of it, truncated to 1/64 px as Blink divides a
/// LayoutUnit). A line wider than the box stays at the start (Blink's "safe" alignment for LTR).
pub fn alignLines(buffers: *Buffers, paragraph: Paragraph, width_64: i32, alignment: Align) void {
    assert(width_64 >= 0);
    if (alignment == .start) return;
    for (paragraph.lines, 0..) |line, line_index| {
        const free_64 = width_64 - lineInlineSize(paragraph, line);
        if (free_64 <= 0) continue;
        const shift_64 = if (alignment == .center) @divTrunc(free_64, 2) else free_64;
        for (buffers.glyphs[line.glyph_start..line.glyph_end]) |*glyph| glyph.x_64 += shift_64;
        for (buffers.runs[line.run_start..line.run_end]) |*run| run.x_64 += shift_64;
        buffers.lines[line_index].x_64 += shift_64;
    }
}

/// A vertical extent around a baseline.
const Extent = struct { above_64: i32, below_64: i32 };

/// The line box of a line: the strut's extent, grown to hold the inline box of every span with
/// glyphs on the line, each moved by its `vertical-align` (CSS 2.1 §10.8).
fn lineBox(runs: []const Run, spans: []const Span, strut: Strut) Extent {
    assert(runs.len > 0);
    var extent: Extent = .{ .above_64 = strut.baseline_64, .below_64 = strut.line_height_64 - strut.baseline_64 };
    for (runs) |run| {
        const span = spans[run.span];
        const box = span.box orelse continue;
        extent.above_64 = @max(extent.above_64, box.baseline_64 - span.shift_64);
        extent.below_64 = @max(extent.below_64, box.line_height_64 - box.baseline_64 + span.shift_64);
    }
    assert(extent.above_64 + extent.below_64 >= strut.line_height_64);
    return extent;
}

/// Sets each run's `snap_top_64`: its element's box top when Blink paints it from one, else the
/// line box's top (`line_top_64`, as `baseline_64`, from the paragraph's top).
fn snapTops(runs: []Run, spans: []const Span, line_top_64: i32, baseline_64: i32) void {
    assert(line_top_64 <= baseline_64);
    for (runs) |*run| {
        const span = spans[run.span];
        run.snap_top_64 = if (span.paint_top_64) |above_64|
            baseline_64 + span.shift_64 + span.offset_64 - above_64
        else
            line_top_64;
    }
}

/// The union of the content areas of a line's text runs (top and bottom, from the paragraph's
/// top). A line of atomic inlines alone has the strut's.
fn areaOf(runs: []const Run, spans: []const Span, strut: Strut, baseline_64: i32) Extent {
    assert(runs.len > 0);
    var top_64: i32 = std.math.maxInt(i32);
    var bottom_64: i32 = std.math.minInt(i32);
    for (runs) |run| {
        const span = spans[run.span];
        if (span.atomic_advance_64 != null) continue;
        const area = if (span.box) |box| box.area else strut.area;
        const y_64 = baseline_64 + span.shift_64 + span.offset_64;
        top_64 = @min(top_64, y_64 - area.ascent_64);
        bottom_64 = @max(bottom_64, y_64 + area.descent_64);
    }
    if (top_64 > bottom_64) return .{ .above_64 = baseline_64 - strut.area.ascent_64, .below_64 = baseline_64 + strut.area.descent_64 };
    return .{ .above_64 = top_64, .below_64 = bottom_64 };
}

/// `white-space: break-spaces`: a line may end after any space or tab of such a span.
fn preserveBreaks(text: []const u8, spans: []const Span, breaks: []unibreak.LineBreak) void {
    assert(breaks.len == text.len);
    var span_start: u32 = 0;
    for (spans) |span| {
        if (span.preserve_spaces) for (text[span_start..span.end], breaks[span_start..span.end]) |byte, *opportunity| {
            if ((byte == ' ' or byte == '\t') and opportunity.* != .must) opportunity.* = .allow;
        };
        span_start = span.end;
    }
}

const Shaped = struct { glyph_count: u32, piece_count: u32 };

/// Where a tab sits on its line while the text is shaped. Only meaningful for text that breaks
/// at hard breaks alone (`Span.tab_size`): the line starts after the last hard break, and
/// `placeLine` will move each span's start onto the 1/64 px grid, which this repeats.
const TabLine = struct {
    /// The pen at the line's start.
    origin_16: i64 = 0,
    /// What the item rounding at span boundaries added since.
    grid_16: i64 = 0,

    /// A span (a Blink inline item) ends at `pen_16`: the next one starts on the grid.
    fn itemEnd(line: *TabLine, pen_16: i64) void {
        const boundary_16 = line.position(pen_16);
        line.grid_16 += gridUp(boundary_16) - boundary_16;
    }

    /// The pen's distance from the line's start, as `placeLine` will place it.
    fn position(line: TabLine, pen_16: i64) i64 {
        return pen_16 - line.origin_16 + line.grid_16;
    }
};

/// Up to the next 1/64 px (1024 units of 1/65536 px): a Blink LayoutUnit width.
fn gridUp(value_16: i64) i64 {
    return @divFloor(value_16 + 1023, 1024) * 1024;
}

/// The advance of a tab at `position_16` from its line's start, with tab stops every `tab_size`
/// spaces of `space_16` (Blink's `Font::TabWidth`): to the next stop; a stop nearer than half a
/// space is skipped, so a tab always shows. The pen after the tab lands on the 1/64 px grid,
/// rounded up, as Blink sizes it as an item of its own. Measured in Chromium (`m2-code.md`): at 1×
/// the stops are 64 px (8 spaces of 8 px); at 1.25× and 2× every tab line matches to 1/64 px
/// only with the stop at the exact position, then the rounding.
fn tabAdvance(position_16: i64, space_16: i64, tab_size: u8) i64 {
    assert(position_16 >= 0 and space_16 > 0 and tab_size > 0);
    const stop_16 = space_16 * tab_size;
    var distance_16 = stop_16 - @mod(position_16, stop_16);
    if (2 * distance_16 < space_16) distance_16 += stop_16;
    const advance_16 = gridUp(position_16 + distance_16) - position_16;
    assert(advance_16 * 2 >= space_16 and 2 * advance_16 <= 2 * stop_16 + space_16 + 2048);
    return advance_16;
}

/// Itemizes and shapes every span into `buffers.glyphs` (x_64/y_64 hold the glyph's offset for
/// now), the pen positions, what hangs and the pieces. A span's start padding goes before its
/// first glyph (in that glyph's offset and advance), its end padding after its last.
fn shapeSpans(pipeline: Pipeline, buffers: *Buffers, text: []const u8, spans: []const Span, positioning: Positioning) Error!Shaped {
    var count: u32 = 0;
    var piece_count: u32 = 0;
    var pen_16: i64 = 0;
    var span_start: u32 = 0;
    var tab_line: TabLine = .{};
    for (spans, 0..) |span, span_index| {
        assert(span.end > span_start and span.size_64 > 0);
        assert(span.inset_start_64 >= 0 and span.inset_end_64 >= 0);
        if (span_index > 0) tab_line.itemEnd(pen_16);
        const span_text = text[span_start..span.end];
        const first_glyph = count;
        const first_piece = piece_count;
        if (span.atomic_advance_64) |advance_64| {
            assert(std.mem.eql(u8, span_text, Span.atomic_text) and span.box != null);
            if (count == buffers.glyphs.len) return error.TooManyGlyphs;
            unibreak.graphemeBreaks(span_text, buffers.graphemes[span_start..span.end]);
            buffers.pen_16[count] = pen_16;
            buffers.glyphs[count] = .{ .id = Glyph.hidden, .cluster = span_start, .x_64 = 0, .y_64 = span.shift_64 + span.offset_64 };
            buffers.hangs[count] = false;
            pen_16 += @as(i64, advance_64) * 1024;
            count += 1;
            buffers.pieces[piece_count] = .{
                .glyph_end = count,
                .size_64 = span.size_64,
                .tag = span.tag,
                .face = fonts.FontSet.primaryId(span.format.family, span.format.style),
                .fallback = false,
                .span = @intCast(span_index),
                .opens = true,
                .closes = true,
            };
            piece_count += 1;
            span_start = span.end;
            continue;
        }
        const words = itemize.itemize(pipeline.memo, pipeline.set, span.format, span_text, buffers.graphemes[span_start..span.end], buffers.words);
        for (words) |word| {
            const shaped = try itemize.shapeWord(pipeline.cache, pipeline.shaper, pipeline.faces, span_text, word, buffers.shaped);
            if (shaped.len == 0) continue;
            if (count + shaped.len > buffers.glyphs.len) return error.TooManyGlyphs;
            const font = pipeline.faces.font(word.face);
            const upem = font.upem;
            // Bitmap glyphs (colour emoji) sit on whole pixels at every scale (measured: Noto Color
            // Emoji is 31 px wide at 25 px in Chromium at 1.25×, not 31.13), and so do the faces
            // Chrome reaches through system fallback (ADR-033: Hangul `다` 18 px at 1.25×, not 18.4).
            const face = pipeline.set.face(word.face);
            const fallback = !fonts.FontSet.inStack(span.format.family, word.face);
            const word_positioning: Positioning = if (face.bitmap or fallback) .whole_pixel else positioning;
            for (shaped) |glyph| {
                const cluster = span_start + word.start + glyph.cluster;
                const invisible = invisibility(text[cluster..]);
                const inset_64: i32 = if (count == first_glyph) span.inset_start_64 else 0;
                buffers.pen_16[count] = pen_16;
                pen_16 += @as(i64, inset_64) * 1024;
                buffers.glyphs[count] = .{
                    .id = if (invisible == .visible) glyph.id else Glyph.hidden,
                    .cluster = cluster,
                    .x_64 = scale64(glyph.x_offset, upem, span.size_64) + inset_64,
                    .y_64 = -scale64(glyph.y_offset, upem, span.size_64) + span.shift_64 + span.offset_64,
                };
                buffers.hangs[count] = switch (invisible) {
                    .zero_width => true,
                    .tab => !span.preserve_spaces,
                    .visible => text[cluster] == ' ' and !span.preserve_spaces,
                };
                if (invisible == .tab) {
                    const space_16 = switch (word_positioning) {
                        .subpixel => scale16(font.space_advance, upem, span.size_64),
                        .whole_pixel => roundToPixel16(scale16(font.space_advance, upem, span.size_64)),
                    };
                    pen_16 += if (span.tab_size == 0) space_16 else tabAdvance(tab_line.position(pen_16), space_16, span.tab_size);
                }
                // A hard break's glyph ends its line: the next line starts at the pen after it.
                if (invisible == .zero_width and isHardBreak(text[cluster..])) tab_line = .{ .origin_16 = pen_16 };
                if (invisible == .visible) {
                    const advance_16 = scale16(glyph.x_advance, upem, span.size_64);
                    pen_16 += switch (word_positioning) {
                        .subpixel => advance_16,
                        // Chrome at 1× and for fallback faces: the whole-pixel advance plus the
                        // kerning rounded on its own (ADR-022, ADR-031, ADR-033: `キス`'s −0.59 px
                        // kern is −1 at 1.25×). The nominal advance comes from the shape cache (a
                        // HarfBuzz lookup here cost ≈ 15 ns per glyph).
                        .whole_pixel => blk: {
                            const nominal_16 = scale16(glyph.nominal_advance, upem, span.size_64);
                            const whole_16 = wholePixelAdvance16(pipeline, word.face, face, glyph.id, glyph.nominal_advance, upem, span.size_64);
                            break :blk whole_16 + roundToPixel16(advance_16 - nominal_16);
                        },
                    };
                }
                count += 1;
            }
            const last = if (piece_count > first_piece) &buffers.pieces[piece_count - 1] else null;
            if (last != null and last.?.face == word.face) {
                last.?.glyph_end = count;
            } else {
                buffers.pieces[piece_count] = .{
                    .glyph_end = count,
                    .size_64 = span.size_64,
                    .tag = span.tag,
                    .face = word.face,
                    .fallback = fallback,
                    .span = @intCast(span_index),
                    .opens = piece_count == first_piece,
                    .closes = false,
                };
                piece_count += 1;
            }
        }
        if (piece_count > first_piece) {
            buffers.pieces[piece_count - 1].closes = true;
            pen_16 += @as(i64, span.inset_end_64) * 1024;
        }
        span_start = span.end;
    }
    assert(count > 0 and buffers.glyphs[0].cluster == 0);
    buffers.pen_16[count] = pen_16;
    return .{ .glyph_count = count, .piece_count = piece_count };
}

/// Emits the runs of the line [start, end): the pieces it overlaps, cut to it. `piece` is the
/// first piece that may overlap, advanced past the pieces the line finishes. Extents come later
/// (`Pass.measure`).
fn cutRuns(buffers: *Buffers, pieces: []const Piece, spans: []const Span, piece: *u32, start: u32, end: u32, run_count: u32) u32 {
    var count = run_count;
    var glyph = start;
    while (glyph < end) {
        const current = pieces[piece.*];
        assert(current.glyph_end > glyph);
        const piece_start = if (piece.* == 0) 0 else pieces[piece.* - 1].glyph_end;
        const run_end = @min(current.glyph_end, end);
        const span = spans[current.span];
        buffers.runs[count] = .{
            .glyph_start = glyph,
            .glyph_end = run_end,
            .size_64 = current.size_64,
            .tag = current.tag,
            .face = current.face,
            .fallback = current.fallback,
            .generated = span.generated,
            .span = current.span,
            .x_64 = 0,
            .width_64 = 0,
            .inset_start_64 = if (current.opens and glyph == piece_start) span.inset_start_64 else 0,
            .inset_end_64 = if (current.closes and run_end == current.glyph_end) span.inset_end_64 else 0,
            .snap_top_64 = 0, // `snapTops`, once the line's baseline is known
        };
        count += 1;
        glyph = run_end;
        if (run_end == current.glyph_end) piece.* += 1;
    }
    assert(count > run_count);
    return count;
}

/// Where a line may end, before a glyph.
const Cut = enum {
    /// Inside a HarfBuzz cluster or a grapheme: never.
    none,
    /// A grapheme boundary: only when no `allow` on the line fits (`word-wrap: break-word`).
    grapheme,
    /// A UAX #14 opportunity.
    allow,
    /// A hard break, or the end of the text.
    must,
};

/// The glyphs of one paragraph and what the greedy fill needs to know about them.
const Pass = struct {
    text: []const u8,
    glyphs: []Glyph,
    pen_16: []const i64,
    hangs: []const bool,
    graphemes: []const u8,
    line_breaks: []const unibreak.LineBreak,
    spans: []const Span,
    width_16: i64,
    break_word: bool,

    fn cutBefore(pass: *const Pass, glyph: u32) Cut {
        assert(glyph > 0 and glyph <= pass.glyphs.len);
        if (glyph == pass.glyphs.len) return .must;
        const byte = pass.glyphs[glyph].cluster;
        if (byte == pass.glyphs[glyph - 1].cluster) return .none;
        assert(byte > pass.glyphs[glyph - 1].cluster);
        return switch (pass.line_breaks[byte - 1]) {
            .must => .must,
            .allow => .allow,
            .no, .inside_char => if (pass.graphemes[byte - 1] == unibreak.cluster_end) .grapheme else .none,
        };
    }

    /// Width of the glyphs [start, end) without the spaces (and hard breaks) that end them.
    fn visibleWidth(pass: *const Pass, start: u32, end: u32) i64 {
        assert(start < end);
        return pass.pen_16[pass.visibleEnd(start, end)] - pass.pen_16[start];
    }

    /// After the last glyph of [start, end) that doesn't hang (`start` if all of them hang).
    fn visibleEnd(pass: *const Pass, start: u32, end: u32) u32 {
        assert(start < end);
        var last = end;
        while (last > start and pass.hangs[last - 1]) last -= 1;
        return last;
    }

    /// Places line [start, end): turns its glyphs' offsets in `x_64` into positions from the line's
    /// left edge, sets its runs' text extents and returns the line's (from its first visible glyph
    /// to the end of its last, padding at either end and atomic inlines excluded). An atomic run's
    /// extent starts at its pen: its margin box's left edge.
    ///
    /// Each span's part of the line ends on the 1/64 px grid: Blink sizes every inline item in
    /// LayoutUnits, rounded up, and places the next one after it. Measured at 1.25× and 2×: without
    /// it, positions after n spans fell up to n/64 px short of Chromium's.
    /// Only hanging spaces run past the line's width, without bound (millions of them overflowed an
    /// i32, M1 review); they draw nothing, so their positions stop at the layout limit. So do the
    /// extents of an unbounded line (a table cell's max-content pass over a 4 MiB word, M2
    /// review): the caller sees a line 2^24 px wide and reports the limit.
    fn placeLine(pass: *const Pass, runs: []Run, start: u32, end: u32) struct { x_64: i32, width_64: i32 } {
        assert(runs.len > 0 and runs[0].glyph_start == start and runs[runs.len - 1].glyph_end == end);
        const origin_16 = pass.pen_16[start];
        const visible_end = pass.visibleEnd(start, end);
        const x_max_16: i64 = @as(i64, limits.layout_height_px_max) * 65536;
        var grid_16: i64 = 0; // What the item rounding added so far.
        var left_16: ?i64 = null;
        var right_16: i64 = 0;
        for (runs, 0..) |*run, index| {
            if (index > 0 and run.span != runs[index - 1].span) {
                const boundary_16 = pass.pen_16[run.glyph_start] - origin_16 + grid_16;
                grid_16 += gridUp(boundary_16) - boundary_16;
            }
            const pens = pass.pen_16[run.glyph_start..run.glyph_end];
            for (pass.glyphs[run.glyph_start..run.glyph_end], pens) |*glyph, pen_16| {
                glyph.x_64 += to64(@min(pen_16 - origin_16 + grid_16, x_max_16));
            }
            // Hanging glyphs only ever end a line, so a run that starts past the visible end is
            // all hanging: it sits at the visible end, empty.
            const first = @min(run.glyph_start, visible_end);
            const last = @min(run.glyph_end, visible_end);
            var x_16 = pass.pen_16[first] - origin_16 + grid_16;
            if (first == run.glyph_start) x_16 += @as(i64, run.inset_start_64) * 1024;
            x_16 = @min(x_16, x_max_16);
            var end_16 = pass.pen_16[last] - origin_16 + grid_16;
            if (last == run.glyph_end) end_16 -= @as(i64, run.inset_end_64) * 1024;
            end_16 = @min(end_16, x_max_16);
            // An item's end rounds up (its LayoutUnit width), and so does the element's fragment.
            run.x_64 = to64(x_16);
            run.width_64 = @max(to64Ceil(end_16) - run.x_64, 0);
            if (last > first and pass.spans[run.span].atomic_advance_64 == null) {
                if (left_16 == null) left_16 = x_16;
                right_16 = end_16;
            }
        }
        const left = left_16 orelse return .{ .x_64 = 0, .width_64 = 0 };
        return .{ .x_64 = to64(left), .width_64 = to64Ceil(right_16 - left) };
    }

    /// The greedy decision: the line that starts before glyph `start` ends before the returned
    /// glyph. It takes the last opportunity where the line fits; with none, the last grapheme
    /// boundary that fits (break-word); with neither, the first boundary (one grapheme overflows).
    /// Linear in the line's glyphs: the end of its visible part is tracked as the line grows, not
    /// found again for each cut (`visibleWidth` per cut made a run of spaces quadratic: 64 000
    /// spaces took 2 s, M1 review).
    fn lineEnd(pass: *const Pass, start: u32) u32 {
        assert(start < pass.glyphs.len);
        var last_allow: ?u32 = null;
        var last_fit: ?u32 = null;
        // After the last glyph of the line so far that doesn't hang: `visibleWidth`'s `last`.
        var visible_end = start;
        var glyph = start + 1;
        while (glyph <= pass.glyphs.len) : (glyph += 1) {
            if (!pass.hangs[glyph - 1]) visible_end = glyph;
            const cut = pass.cutBefore(glyph);
            if (cut == .none or (cut == .grapheme and !pass.break_word)) continue;
            if (pass.pen_16[visible_end] - pass.pen_16[start] > pass.width_16) return last_allow orelse last_fit orelse glyph;
            switch (cut) {
                .none => unreachable,
                .must => return glyph,
                .allow => last_allow = glyph,
                .grapheme => {},
            }
            last_fit = glyph;
        }
        unreachable; // The end of the text is a `.must` cut.
    }

};

const Invisibility = enum { visible, tab, zero_width };

/// Whether the character at the start of `text` draws: hard breaks and controls don't (and take
/// no width), a tab doesn't (and takes a space's width). Everything else is the font's business.
fn invisibility(text: []const u8) Invisibility {
    assert(text.len > 0);
    if (isHardBreak(text)) return .zero_width;
    return switch (text[0]) {
        '\t' => .tab,
        0x00...0x08, 0x0E...0x1F, 0x7F => .zero_width,
        else => .visible,
    };
}

/// UAX #14's hard-break characters (classes BK, CR, LF, NL) at the start of `text`.
fn isHardBreak(text: []const u8) bool {
    assert(text.len > 0);
    return switch (text[0]) {
        '\n', '\r', 0x0B, 0x0C => true,
        0xC2 => text.len > 1 and text[1] == 0x85, // NEL
        0xE2 => text.len > 2 and text[1] == 0x80 and (text[2] == 0xA8 or text[2] == 0xA9), // LS, PS
        else => false,
    };
}

/// Chrome's advance before kerning when a glyph sits on whole pixels (at a device scale ≤ 1, and
/// in bitmap and fallback faces at every scale), in 1/65536 px. Measured in Chromium 158 on 48
/// glyphs whose two candidates differ (ADR-033): a TrueType face takes FreeType's light-hinted
/// advance (ADR-031: Noto Sans `O` 13 px at 16 px), a CFF face its linear advance rounded
/// (Noto Sans Symbols 2 `❀` 14 px, hinted 15; `∬` 23 px, its linear advance a hair under 23.5,
/// `freetypeLinear16`), and a bitmap face its nominal advance rounded (it has no hinting). The CFF
/// and bitmap paths never touch FreeType.
fn wholePixelAdvance16(pipeline: Pipeline, id: fonts.FaceId, face: fonts.Face, glyph: u32, units: i32, upem: u32, size_64: u32) i64 {
    assert(size_64 > 0);
    const nominal_16 = scale16(units, upem, size_64);
    if (face.bitmap) return roundToPixel16(nominal_16);
    if (face.cff) return roundToPixel16(freetypeLinear16(units, upem, size_64));
    const advance_16 = hintedAdvance16(pipeline, id, glyph, size_64, nominal_16);
    assert(@mod(advance_16, 65536) == 0);
    return advance_16;
}

/// FreeType's `linearHoriAdvance` of `units` design units at `size_64`, in 1/65536 px: its scale
/// is a rounded 16.16 ratio (`FT_DivFix`) and the product rounds again (`FT_MulDiv`), so 1175
/// units at 20 px in a 1000-unit em come to 23.49999 px, not 23.5, which Chrome rounds to 23
/// (Noto Sans Math `∬` at 1.25×, measured). Skia takes this value for a CFF face.
fn freetypeLinear16(units: i32, upem: u32, size_64: u32) i64 {
    assert(units >= 0 and upem > 0);
    const x_scale: i64 = @divFloor(@as(i64, size_64) * 65536 + upem / 2, upem);
    return @divFloor(@as(i64, units) * x_scale + 32, 64);
}

/// FreeType's light-hinted advance of `glyph` in `face` at `size_64`, in 1/65536 px, from the
/// advance cache. A miss loads the glyph (≈ 2.5 µs); a glyph FreeType can't load keeps its rounded
/// `nominal_16`.
fn hintedAdvance16(pipeline: Pipeline, face: fonts.FaceId, glyph: u32, size_64: u32, nominal_16: i64) i64 {
    const key: AdvanceCache.Key = .{ .glyph = @intCast(glyph), .size_64 = @intCast(size_64), .face = face };
    if (pipeline.advances.get(key)) |advance_px| return @as(i64, advance_px) * 65536;
    const advance_px: i32 = pipeline.faces.raster(face).hintedAdvance(glyph, size_64) catch
        @intCast(@divExact(roundToPixel16(nominal_16), 65536));
    pipeline.advances.put(key, advance_px);
    return @as(i64, advance_px) * 65536;
}

/// To the nearest whole pixel (halves up), as FreeType rounds a hinted advance.
fn roundToPixel16(value_16: i64) i64 {
    return @divFloor(value_16 + 32768, 65536) * 65536;
}

/// Design units to 1/65536 px, rounded as HarfBuzz rounds a scaled position.
fn scale16(units: i32, upem: u32, size_64: u32) i64 {
    return @divFloor(@as(i64, units) * size_64 * 1024 + upem / 2, upem);
}

fn scale64(units: i32, upem: u32, size_64: u32) i32 {
    return @intCast(@divFloor(@as(i64, units) * size_64 + upem / 2, upem));
}

/// Design units to whole pixels (in 1/64 px), in one rounding.
fn roundToPixel(units: i32, upem: u32, size_64: u32) i32 {
    const pixels = @divFloor(@as(i64, units) * size_64 + @as(i64, upem) * 32, @as(i64, upem) * 64);
    return @intCast(pixels * 64);
}

fn to64(value_16: i64) i32 {
    return @intCast(@divFloor(value_16 + 512, 1024));
}

fn to64Ceil(value_16: i64) i32 {
    return @intCast(@divFloor(value_16 + 1023, 1024));
}

const testing = std.testing;

const body: itemize.Format = .{ .family = .body, .style = .regular };
const size_16px: u32 = 16 * 64;

const Fixture = struct {
    set: fonts.FontSet,
    memo: FaceMemo,
    faces: FaceTable,
    shaper: hb.Shaper,
    cache: ShapeCache,
    advances: AdvanceCache,
    buffers: Buffers,
    /// `run`'s one span, kept for `pass`.
    body_span: [1]Span = undefined,

    fn init(f: *Fixture) !void {
        unibreak.init();
        try f.set.init();
        f.memo = try .init();
        try f.faces.init(&f.set);
        f.shaper = try .init();
        f.cache = try .init(.{});
        f.advances = try .init(.{});
        f.buffers = try .init(testing.allocator, 1024, 2048);
    }

    fn deinit(f: *Fixture) void {
        f.buffers.deinit(testing.allocator);
        f.advances.deinit();
        f.cache.deinit();
        f.shaper.deinit();
        f.faces.deinit();
        f.memo.deinit();
        f.set.deinit();
    }

    fn pipeline(f: *Fixture) Pipeline {
        return .{ .set = &f.set, .memo = &f.memo, .faces = &f.faces, .shaper = &f.shaper, .cache = &f.cache, .advances = &f.advances };
    }

    fn strut(f: *Fixture) Strut {
        return .init(f.faces.font(fonts.FontSet.primaryId(.body, .regular)), size_16px, 24 * 64, .subpixel);
    }

    /// Body text at 16 px.
    fn run(f: *Fixture, text: []const u8, width_64: i32) !Paragraph {
        f.body_span = .{.{ .end = @intCast(text.len), .format = body, .size_64 = size_16px }};
        return layout(f.pipeline(), &f.buffers, text, &f.body_span, width_64, f.strut(), .subpixel);
    }

    /// The pass `layout` just ran (its scratch is still in the buffers), for the checks.
    fn pass(f: *Fixture, text: []const u8, paragraph: Paragraph, width_64: i32) Pass {
        const count = paragraph.glyphs.len;
        return .{
            .text = text,
            .glyphs = f.buffers.glyphs[0..count],
            .pen_16 = f.buffers.pen_16[0 .. count + 1],
            .hangs = f.buffers.hangs[0..count],
            .graphemes = f.buffers.graphemes[0..text.len],
            .line_breaks = f.buffers.line_breaks[0..text.len],
            .spans = &f.body_span,
            .width_16 = @as(i64, width_64) * 1024,
            .break_word = true,
        };
    }
};

fn expectLines(text: []const u8, paragraph: Paragraph, expected: []const []const u8) !void {
    try testing.expectEqual(expected.len, paragraph.lines.len);
    for (paragraph.lines, expected) |line, string| try testing.expectEqualStrings(string, text[line.byte_start..line.byte_end]);
}

const unbounded: i32 = 1 << 24;

test "Strut: Chrome's half-leading and Linux's descent hack for Noto Sans at 1×, 1.25× and 2×" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const font = f.faces.font(fonts.FontSet.primaryId(.body, .regular));
    // 16 px at 1×: ascent 17.1 → 17, descent 4.69 → 5, leading 24 − 22 = 2, 1 above: baseline 18.
    const one = Strut.init(font, 16 * 64, 24 * 64, .whole_pixel);
    try testing.expectEqual(Strut{ .line_height_64 = 24 * 64, .baseline_64 = 18 * 64, .area = .{ .ascent_64 = 17 * 64, .descent_64 = 5 * 64 } }, one);
    // 20 px at 1.25×: 21.4 → 21, 5.86 → 6 (rounds up: no hack), leading 3, floor(1.5) = 1 above: 22.
    try testing.expectEqual(@as(i32, 22 * 64), Strut.init(font, 20 * 64, 30 * 64, .subpixel).baseline_64);
    // 32 px at 2×: 34.2 → 34, 9.38 → 9 rounds down, so the descent borrows a pixel: 33 + 10,
    // leading 5, 2 above: baseline 35 (measured in Chromium; 36 without the hack).
    const double = Strut.init(font, 32 * 64, 48 * 64, .subpixel);
    try testing.expectEqual(ContentArea{ .ascent_64 = 33 * 64, .descent_64 = 10 * 64 }, double.area);
    try testing.expectEqual(@as(i32, 35 * 64), double.baseline_64);
    // At 1× there is no subpixel positioning, so no hack: 34 + 9.
    try testing.expectEqual(ContentArea{ .ascent_64 = 34 * 64, .descent_64 = 9 * 64 }, ContentArea.init(font, 32 * 64, .whole_pixel));
    // Negative leading (headings), measured in Chromium. h1 at 1×: 32 px in a 40 px line, content
    // 43 px, leading -3 → -1.5 → floor -2: baseline 34 - 2 = 32.
    try testing.expectEqual(@as(i32, 32 * 64), Strut.init(font, 32 * 64, 40 * 64, .whole_pixel).baseline_64);
    // h6 at 1×: 13.6 px (870/64) in a 16.984375 px line (1087/64), content 15 + 4 = 19 px; the
    // leading -129/64 halves toward zero to -64/64 = -1 px, so the text sits 1 px up (not 2).
    try testing.expectEqual(ContentArea{ .ascent_64 = 15 * 64, .descent_64 = 4 * 64 }, ContentArea.init(font, 870, .whole_pixel));
    try testing.expectEqual(@as(i32, 14 * 64), Strut.init(font, 870, 1087, .whole_pixel).baseline_64);
    // `sup` (line-height 0, 12 px): a box of no height, 4 px above the baseline, inside any strut.
    const sup = Strut.init(font, 12 * 64, 0, .whole_pixel);
    try testing.expectEqual(@as(i32, 0), sup.line_height_64);
    try testing.expectEqual(@as(i32, 4 * 64), sup.baseline_64);
}

test "layout: a line takes the last opportunity that fits; trailing spaces hang" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const text = "aaa aaa aaa";
    const one_line = try f.run(text, unbounded);
    try expectLines(text, one_line, &.{text});
    // "aaa aaa" ends where the second space starts (glyph 7).
    const fit_64 = one_line.glyphs[7].x_64;

    // Fits within 1/64 px, without counting the space after it: the space hangs.
    const fits = try f.run(text, fit_64 + 1);
    try expectLines(text, fits, &.{ "aaa aaa ", "aaa" });
    // The width rounds up to 1/64 px, a glyph position to the nearest: they differ by at most 1.
    try testing.expect(fits.lines[0].width_64 - fit_64 >= 0 and fits.lines[0].width_64 - fit_64 <= 1);
    try testing.expectEqual(@as(i32, 0), fits.glyphs[fits.lines[1].glyph_start].x_64);
    try testing.expectEqual(fits.lines[0].baseline_64 + 24 * 64, fits.lines[1].baseline_64);
    try testing.expectEqual(@as(i32, 2 * 24 * 64), fits.height_64);

    const short = try f.run(text, fit_64 - 1);
    try expectLines(text, short, &.{ "aaa ", "aaa ", "aaa" });
}

test "layout: an overlong word breaks at grapheme boundaries, only when nothing else fits" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const text = "ab abcde\u{0301}fghijkl";
    const one_line = try f.run(text, unbounded);
    const three_letters_64 = one_line.glyphs[6].x_64 - one_line.glyphs[3].x_64; // "abc"
    const paragraph = try f.run(text, three_letters_64 + 1);
    // "ab " ends at the space; then the word is cut where it no longer fits, é stays whole.
    try expectLines(text, paragraph, &.{ "ab ", "abc", "de\u{0301}f", "ghi", "jkl" });
    for (paragraph.lines) |line| try testing.expect(line.width_64 <= three_letters_64 + 1);

    // Narrower than any grapheme: one grapheme per line, wider than the line.
    const narrow = try f.run("de\u{0301}", 64);
    try expectLines("de\u{0301}", narrow, &.{ "d", "e\u{0301}" });
    try testing.expect(narrow.lines[0].width_64 > 64);
}

test "layoutWith: without break-word a line ends only at opportunities (min-content), whole words overflow" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const text = "ab abcdefghijkl x";
    f.body_span = .{.{ .end = @intCast(text.len), .format = body, .size_64 = size_16px }};
    const narrow = try layoutWith(f.pipeline(), &f.buffers, text, &f.body_span, 1, f.strut(), .subpixel, .{ .break_word = false });
    try expectLines(text, narrow, &.{ "ab ", "abcdefghijkl ", "x" });
    // The widest line is the column's min-content size: the longest word, its hanging space left out.
    var widest_64: i32 = 0;
    for (narrow.lines) |line| widest_64 = @max(widest_64, lineInlineSize(narrow, line));
    const word = try f.run("abcdefghijkl", unbounded);
    try testing.expectEqual(word.lines[0].width_64, widest_64);
}

test "alignLines: centre halves the free space (truncated to 1/64 px), end takes it all, wide lines stay" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const text = "ab abcdefghijkl";
    const paragraph = try f.run(text, unbounded);
    const width_64 = lineInlineSize(paragraph, paragraph.lines[0]);
    const x_before = paragraph.glyphs[0].x_64;
    alignLines(&f.buffers, paragraph, width_64 + 101, .center);
    try testing.expectEqual(x_before + 50, paragraph.glyphs[0].x_64);
    try testing.expectEqual(@as(i32, 50), paragraph.lines[0].x_64);
    alignLines(&f.buffers, paragraph, width_64 + 101 + 50, .end); // 101 + 50 free, 50 already taken
    try testing.expectEqual(x_before + 151, paragraph.glyphs[0].x_64);
    // A line wider than the box stays where it is (Blink's safe alignment, LTR).
    alignLines(&f.buffers, paragraph, 64, .center);
    try testing.expectEqual(x_before + 151, paragraph.glyphs[0].x_64);
}

test "layout: hard breaks end lines and hide their glyph" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const one = try f.run("a\nb", unbounded);
    try expectLines("a\nb", one, &.{ "a\n", "b" });
    try testing.expectEqual(Glyph.hidden, one.glyphs[1].id);
    // The newline adds no width (the width rounds up, the position to the nearest 1/64 px).
    try testing.expect(one.lines[0].width_64 - one.glyphs[1].x_64 >= 0 and one.lines[0].width_64 - one.glyphs[1].x_64 <= 1);

    const two = try f.run("a\r\n\nb", unbounded);
    try expectLines("a\r\n\nb", two, &.{ "a\r\n", "\n", "b" });
    try testing.expectEqual(@as(i32, 0), two.lines[1].width_64);
}

test "layout: cuts inside a shaped word after a hyphen; CJK and emoji sequences" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const hyphen = "well-well";
    const one_line = try f.run(hyphen, unbounded);
    try testing.expectEqual(@as(usize, 1), one_line.runs.len); // One shaped word.
    const paragraph = try f.run(hyphen, one_line.glyphs[5].x_64 + 1);
    try expectLines(hyphen, paragraph, &.{ "well-", "well" });

    const cjk = "日本語";
    const cjk_line = try f.run(cjk, unbounded);
    try expectLines(cjk, try f.run(cjk, cjk_line.glyphs[1].x_64 + 1), &.{ "日", "本", "語" });

    const family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}";
    try expectLines(family ++ family, try f.run(family ++ family, 64), &.{ family, family });
}

test "layout: runs follow faces and sizes across spans and lines" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const text = "foobar baz";
    const regular = fonts.FontSet.primaryId(.body, .regular);
    const bold = fonts.FontSet.primaryId(.body, .bold);
    const mono = fonts.FontSet.primaryId(.mono, .regular);
    const spans = [_]Span{
        .{ .end = 3, .format = body, .size_64 = size_16px },
        .{ .end = 7, .format = .{ .family = .body, .style = .bold }, .size_64 = size_16px },
        .{ .end = 10, .format = .{ .family = .mono, .style = .regular }, .size_64 = 870 }, // 85 %: 13.6 px
    };
    const wide = try layout(f.pipeline(), &f.buffers, text, &spans, unbounded, f.strut(), .subpixel);
    try testing.expectEqual(@as(usize, 3), wide.runs.len);
    try testing.expectEqual(regular, wide.runs[0].face);
    try testing.expectEqual(bold, wide.runs[1].face);
    try testing.expectEqual(mono, wide.runs[2].face);
    try testing.expectEqual(@as(u32, 870), wide.runs[2].size_64);

    // "foobar" has no opportunity at the span boundary: it moves to its own line whole.
    const foobar_64 = wide.glyphs[6].x_64;
    const narrow = try layout(f.pipeline(), &f.buffers, text, &spans, foobar_64 + 1, f.strut(), .subpixel);
    try expectLines(text, narrow, &.{ "foobar ", "baz" });
    try testing.expectEqual(@as(u32, 0), narrow.lines[0].run_start);
    try testing.expectEqual(@as(u32, 2), narrow.lines[0].run_end);
    try testing.expectEqual(mono, narrow.runs[narrow.lines[1].run_start].face);

    // A run never crosses a span boundary, even between spans of the same look (each run names
    // its span; the caller merges spans that look the same).
    const same = [_]Span{ .{ .end = 3, .format = body, .size_64 = size_16px }, .{ .end = 10, .format = body, .size_64 = size_16px } };
    const two = try layout(f.pipeline(), &f.buffers, text, &same, unbounded, f.strut(), .subpixel);
    try testing.expectEqual(@as(usize, 2), two.runs.len);
    try testing.expectEqual(@as(u32, 1), two.runs[1].span);
    // Unless their tags differ (a link next to plain text): each run keeps its span's tag.
    const tagged = [_]Span{ .{ .end = 3, .format = body, .size_64 = size_16px, .tag = 7 }, .{ .end = 10, .format = body, .size_64 = size_16px } };
    const split = try layout(f.pipeline(), &f.buffers, text, &tagged, unbounded, f.strut(), .subpixel);
    try testing.expectEqual(@as(usize, 2), split.runs.len);
    try testing.expectEqual(@as(u32, 7), split.runs[0].tag);
    try testing.expectEqual(@as(u32, 3), split.runs[1].glyph_start);
    try testing.expectEqual(@as(u32, 0), split.runs[1].tag);
}

test "layout: inline padding takes room at an element's ends only, sliced across lines" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const text = "ab cd ef";
    const mono: itemize.Format = .{ .family = .mono, .style = .regular };
    // "ab " | "cd ef" padded 5 px on each side.
    const spans = [_]Span{
        .{ .end = 3, .format = body, .size_64 = size_16px },
        .{ .end = 8, .format = mono, .size_64 = size_16px, .inset_start_64 = 5 * 64, .inset_end_64 = 5 * 64 },
    };
    const wide = try layout(f.pipeline(), &f.buffers, text, &spans, unbounded, f.strut(), .whole_pixel);
    try testing.expectEqual(@as(usize, 2), wide.runs.len);
    const padded = wide.runs[1];
    try testing.expectEqual(@as(i32, 5 * 64), padded.inset_start_64);
    try testing.expectEqual(@as(i32, 5 * 64), padded.inset_end_64);
    // The first glyph sits after the padding; the run's text starts there.
    try testing.expectEqual(wide.glyphs[3].x_64, padded.x_64);
    try testing.expectEqual(wide.runs[0].x_64 + wide.runs[0].width_64 + 5 * 64, padded.x_64);
    // The line's text ends where the last glyph ends, before the end padding.
    try testing.expectEqual(padded.x_64 + padded.width_64, wide.lines[0].x_64 + wide.lines[0].width_64);

    // Narrow enough to wrap inside the padded element (after "cd ", which doesn't hang there:
    // only collapsible spaces hang, and these are ordinary text spaces of the element).
    const narrow = try layout(f.pipeline(), &f.buffers, text, &spans, padded.x_64 + padded.width_64 - 64, f.strut(), .whole_pixel);
    try expectLines(text, narrow, &.{ "ab cd ", "ef" });
    const first = narrow.runs[narrow.lines[0].run_end - 1];
    const second = narrow.runs[narrow.lines[1].run_start];
    try testing.expectEqual(@as(i32, 5 * 64), first.inset_start_64);
    try testing.expectEqual(@as(i32, 0), first.inset_end_64);
    try testing.expectEqual(@as(i32, 0), second.inset_start_64);
    try testing.expectEqual(@as(i32, 5 * 64), second.inset_end_64);
    // The second line starts with the element's text, no padding before it.
    try testing.expectEqual(@as(i32, 0), narrow.lines[1].x_64);
}

test "layout: a run's text rounds against its element's box, or its line box when culled" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const text = "ab cd ef";
    const mono: itemize.Format = .{ .family = .mono, .style = .regular };
    // "ab " culled; "cd ef" a box fragment whose top is 13.4 px above its baseline (wraps).
    const spans = [_]Span{
        .{ .end = 3, .format = body, .size_64 = size_16px },
        .{ .end = 8, .format = mono, .size_64 = size_16px, .paint_top_64 = 13 * 64 + 26 },
    };
    const paragraph = try layout(f.pipeline(), &f.buffers, text, &spans, unbounded, f.strut(), .subpixel);
    try testing.expectEqual(@as(usize, 1), paragraph.lines.len);
    const line = paragraph.lines[0];
    try testing.expectEqual(line.top_64, paragraph.runs[0].snap_top_64);
    try testing.expectEqual(line.baseline_64 - (13 * 64 + 26), paragraph.runs[1].snap_top_64);
    // On a second line each run takes that line's tops.
    const narrow = try layout(f.pipeline(), &f.buffers, text, &spans, paragraph.runs[1].x_64, f.strut(), .subpixel);
    try testing.expect(narrow.lines.len >= 2);
    const last = narrow.lines[narrow.lines.len - 1];
    try testing.expectEqual(last.baseline_64 - (13 * 64 + 26), narrow.runs[last.run_start].snap_top_64);
}

test "layout: break-spaces keeps spaces, breaks after each and never hangs them" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const text = "aa  aa";
    const normal = [_]Span{.{ .end = 6, .format = body, .size_64 = size_16px }};
    const kept = [_]Span{.{ .end = 6, .format = body, .size_64 = size_16px, .preserve_spaces = true }};
    const one_line = try layout(f.pipeline(), &f.buffers, text, &kept, unbounded, f.strut(), .whole_pixel);
    const aa_space_64 = one_line.glyphs[3].x_64;
    // Room for "aa" and one space: collapsible spaces hang, so the line holds both of them.
    try expectLines(text, try layout(f.pipeline(), &f.buffers, text, &normal, aa_space_64, f.strut(), .whole_pixel), &.{ "aa  ", "aa" });
    // Preserved, they take room: the line ends after the first space, which counts in its width.
    const preserved = try layout(f.pipeline(), &f.buffers, text, &kept, aa_space_64, f.strut(), .whole_pixel);
    try expectLines(text, preserved, &.{ "aa ", " aa" });
    try testing.expectEqual(aa_space_64, preserved.lines[0].width_64);
    try testing.expectEqual(aa_space_64, preserved.lines[1].width_64);
}

test "layout: a line grows for a taller inline box; text offsets move glyphs only" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const strut = f.strut(); // 24 px, baseline 18
    const tall: Strut = .{ .line_height_64 = 20 * 64, .baseline_64 = 12 * 64, .area = .{ .ascent_64 = 10 * 64, .descent_64 = 8 * 64 } };
    const text = "ab cd";
    const spans = [_]Span{
        .{ .end = 3, .format = body, .size_64 = size_16px },
        // 8 px below its baseline, lowered 1 px: 9 px below the line's, past the strut's 6.
        .{ .end = 5, .format = body, .size_64 = size_16px, .box = tall, .shift_64 = 64, .offset_64 = -3 * 64 },
    };
    const paragraph = try layout(f.pipeline(), &f.buffers, text, &spans, unbounded, strut, .whole_pixel);
    const line = paragraph.lines[0];
    try testing.expectEqual(@as(i32, 18 * 64), line.baseline_64);
    try testing.expectEqual(@as(i32, (18 + 9) * 64), line.height_64);
    try testing.expectEqual(line.height_64, paragraph.height_64);
    // Glyphs of the boxed span move by shift + offset; the area union follows them.
    try testing.expectEqual(@as(i32, -2 * 64), paragraph.glyphs[3].y_64 - paragraph.glyphs[0].y_64);
    try testing.expectEqual(@as(i32, (18 - 17) * 64), line.area_top_64); // the strut's text
    try testing.expectEqual(@as(i32, (18 - 2 + 8) * 64), line.area_bottom_64); // the boxed text, moved up 2
    // Without the boxed span on it, a line keeps the strut's height.
    const two = try layout(f.pipeline(), &f.buffers, text, &spans, paragraph.runs[0].width_64 + 64, strut, .whole_pixel);
    try testing.expectEqual(@as(i32, 24 * 64), two.lines[0].height_64);
    try testing.expectEqual(@as(i32, 24 * 64), two.lines[1].top_64);
    try testing.expectEqual(@as(i32, (24 + 18 + 9) * 64), two.height_64);
}

test "layout: an atomic inline advances by its margin box, even backwards, and isn't text" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const strut = f.strut(); // 24 px, baseline 18
    // GitHub's task checkbox at 1×: 13 px with margins -22.390625 / 3.1875 px, so the pen moves
    // back 6.203125 px; `vertical-align: middle` puts its 17 px margin box 12.78125 px above the
    // baseline (measured in Chromium: the text after it starts 6.203125 px left of the content).
    const checkbox: Strut = .{ .line_height_64 = 17 * 64, .baseline_64 = 17 * 64, .area = .{ .ascent_64 = 17 * 64, .descent_64 = 0 } };
    const text = Span.atomic_text ++ " done";
    const spans = [_]Span{
        .{ .end = Span.atomic_text.len, .format = body, .size_64 = size_16px, .box = checkbox, .shift_64 = 274, .atomic_advance_64 = -397 },
        .{ .end = text.len, .format = body, .size_64 = size_16px },
    };
    const paragraph = try layout(f.pipeline(), &f.buffers, text, &spans, unbounded, strut, .whole_pixel);
    try testing.expectEqual(@as(usize, 1), paragraph.lines.len);
    const line = paragraph.lines[0];
    // One hidden glyph for the box, then the space and the word.
    try testing.expectEqual(Glyph.hidden, paragraph.glyphs[0].id);
    try testing.expectEqual(@as(u32, Span.atomic_text.len), paragraph.glyphs[1].cluster);
    // The box doesn't grow the line (12.78 px above the baseline, 4.22 below, within the strut).
    try testing.expectEqual(@as(i32, 24 * 64), line.height_64);
    // The line's text starts at the space, where the box left the pen; its area is the text's.
    try testing.expectEqual(@as(i32, -397), line.x_64);
    try testing.expectEqual(paragraph.glyphs[1].x_64, line.x_64);
    try testing.expectEqual(@as(i32, (18 - 17) * 64), line.area_top_64);
    try testing.expectEqual(@as(i32, (18 + 5) * 64), line.area_bottom_64);
    // The box's run starts at its pen (its margin box's left edge); the text run after it.
    try testing.expectEqual(@as(i32, 0), paragraph.runs[0].x_64);
    try testing.expectEqual(@as(i32, -397), paragraph.runs[1].x_64);
}

/// What any greedy fill must satisfy, checked line by line: lines tile the glyphs and end at cut
/// points, never step over a hard break, overflow only when they hold a single unbreakable unit,
/// can't be extended to the next usable cut, and use a grapheme cut only without an opportunity.
fn expectGreedy(pass: *const Pass, lines: []const Line) !void {
    const count: u32 = @intCast(pass.glyphs.len);
    var start: u32 = 0;
    for (lines) |line| {
        try testing.expectEqual(start, line.glyph_start);
        const end = line.glyph_end;
        try testing.expect(end > start);
        const end_cut = pass.cutBefore(end);
        try testing.expect(end_cut != .none);
        var inner_cut = false;
        var inner_allow = false;
        for (start + 1..end) |glyph| {
            const cut = pass.cutBefore(@intCast(glyph));
            try testing.expect(cut != .must);
            inner_cut = inner_cut or cut != .none;
            inner_allow = inner_allow or cut == .allow;
        }
        if (pass.visibleWidth(start, end) > pass.width_16) try testing.expect(!inner_cut);
        if (end_cut == .grapheme) try testing.expect(!inner_allow);
        if (end_cut != .must) {
            // The next cut that would have extended this line overflows it.
            var next = end + 1;
            while (next <= count) : (next += 1) {
                const cut = pass.cutBefore(next);
                if (cut == .none or (end_cut == .allow and cut == .grapheme)) continue;
                break;
            }
            try testing.expect(next <= count);
            try testing.expect(pass.visibleWidth(start, next) > pass.width_16);
        }
        start = end;
    }
    try testing.expectEqual(count, start);
}

test "layout: random paragraphs at random widths satisfy the greedy invariants" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // The last three are malformed UTF-8 (a lone continuation byte, sequences cut short): layout
    // must hold its invariants on any bytes (unibreak.zig's fault model).
    const pieces = [_][]const u8{ "a", "bc", "W", "fi", " ", " ", " ", "-", "x/y", "日", "\u{1F600}", "e\u{0301}", "\n", "\u{00A0}", "\x80", "\xE3\x81", "\xF0" };
    var prng: std.Random.DefaultPrng = .init(0x6C696E6573); // fixed seed: reproducible
    const random = prng.random();
    var text_buffer: [256]u8 = undefined;
    for (0..2000) |_| {
        var len: usize = 0;
        for (0..1 + random.uintLessThan(usize, 40)) |_| {
            const piece = pieces[random.uintLessThan(usize, pieces.len)];
            @memcpy(text_buffer[len..][0..piece.len], piece);
            len += piece.len;
        }
        const text = text_buffer[0..len];
        const width_64: i32 = 1 + random.intRangeAtMost(i32, 0, 300 * 64);
        const paragraph = try f.run(text, width_64);
        const pass = f.pass(text, paragraph, width_64);
        try expectGreedy(&pass, paragraph.lines);
        try testing.expectEqual(@as(u32, @intCast(text.len)), paragraph.lines[paragraph.lines.len - 1].byte_end);
    }
}

test "layout: a tab draws nothing and takes a space's width; controls take nothing" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // Each pair is laid out in turn (results live in the shared buffers), so compare widths and ids.
    for ([_][2][]const u8{ .{ "a\tb", "a b" }, .{ "a\x01b", "ab" }, .{ "a\x7Fb\x1Bc", "abc" } }) |pair| {
        const with = try f.run(pair[0], unbounded);
        const width_64 = with.lines[0].width_64;
        for (with.glyphs) |glyph| {
            const byte = pair[0][glyph.cluster];
            try testing.expectEqual(byte < 0x20 or byte == 0x7F, glyph.id == Glyph.hidden);
        }
        try testing.expectEqual((try f.run(pair[1], unbounded)).lines[0].width_64, width_64);
    }
    // At 1×, the tab takes the space's whole-pixel advance.
    const spans = [_]Span{.{ .end = 3, .format = body, .size_64 = size_16px }};
    const tab = (try layout(f.pipeline(), &f.buffers, "a\tb", &spans, unbounded, f.strut(), .whole_pixel)).lines[0].width_64;
    try testing.expectEqual((try layout(f.pipeline(), &f.buffers, "a b", &spans, unbounded, f.strut(), .whole_pixel)).lines[0].width_64, tab);
}

test tabAdvance {
    const px: i64 = 65536;
    // At 1× (8 px spaces): stops every 64 px from the line's start.
    try testing.expectEqual(64 * px, tabAdvance(0, 8 * px, 8));
    try testing.expectEqual(56 * px, tabAdvance(8 * px, 8 * px, 8));
    // Exactly on a stop: the next one (Blink's fmod is 0, a whole tab remains).
    try testing.expectEqual(64 * px, tabAdvance(64 * px, 8 * px, 8));
    // Less than half a space before a stop: that stop is skipped.
    try testing.expectEqual(64 * px + 3 * px, tabAdvance(61 * px, 8 * px, 8));
    try testing.expectEqual(4 * px, tabAdvance(60 * px, 8 * px, 8));
    // A fractional stop (1.25×: 81.61328125 px) ends on the 1/64 px grid, rounded up.
    const space_16: i64 = 668_576; // 10.20166 px
    try testing.expectEqual(@as(i64, 81 * 65536 + 40960), tabAdvance(0, space_16, 8)); // 81.625 px
    try testing.expectEqual(@as(i64, 0), @mod(tabAdvance(12_345, space_16, 8) + 12_345, 1024));
}

test "layout: tabs in `pre` advance to tab stops, as Chromium measured them at 1×, 1.25× and 2×" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // tests/fixtures/m2-code.md's tab block; widths from tests/reference/m2-code@*.boxes.
    const source = "\tone tab\na\tb\nab\tc\nabcdefg\th\nabcdefgh\ti\nx\t\ttwo tabs";
    const Case = struct { size_64: u32, positioning: Positioning, widths_64: [6]i32 };
    const cases = [_]Case{
        // 13.6 px Liberation Mono at FreeType's 26.6 size: 870/64, 1088/64 and 1740/64 px.
        .{ .size_64 = 870, .positioning = .whole_pixel, .widths_64 = .{ 120 * 64, 72 * 64, 72 * 64, 72 * 64, 136 * 64, 192 * 64 } },
        .{ .size_64 = 1088, .positioning = .subpixel, .widths_64 = .{ 9795, 5877, 5877, 5877, 11100, 15671 } },
        .{ .size_64 = 1740, .positioning = .subpixel, .widths_64 = .{ 15664, 9399, 9399, 9399, 17752, 25061 } },
    };
    const mono: itemize.Format = .{ .family = .mono, .style = .regular };
    for (cases) |case| {
        const spans = [_]Span{.{ .end = source.len, .format = mono, .size_64 = case.size_64, .preserve_spaces = true, .tab_size = 8 }};
        const laid_out = try layout(f.pipeline(), &f.buffers, source, &spans, unbounded, f.strut(), case.positioning);
        try testing.expectEqual(@as(usize, 6), laid_out.lines.len);
        for (laid_out.lines, case.widths_64) |line, width_64| {
            try testing.expectEqual(@as(i32, 0), line.x_64);
            try testing.expectEqual(width_64, line.width_64);
        }
    }
}

test "layout: a run of spaces hangs whole, however long" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // The fill used to rescan the run for every cut inside it (quadratic, M1 review).
    var text: [1000]u8 = @splat(' ');
    text[0] = 'a';
    text[text.len - 1] = 'b';
    const paragraph = try f.run(&text, 100 * 64);
    try expectLines(&text, paragraph, &.{ text[0 .. text.len - 1], "b" });
}

test "layout: hanging spaces stop at the layout limit instead of overflowing x" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // ≈ 260 px per space at a 1000 px font: 70 000 of them reach 18 M px, past the 2^24 px clamp.
    // (130 000 overflowed an i32 in 1/64 px before the clamp, M1 review.)
    const count = 70_000;
    var buffers: Buffers = try .init(testing.allocator, count + 1, count + 1);
    defer buffers.deinit(testing.allocator);
    const text = try testing.allocator.alloc(u8, count + 1);
    defer testing.allocator.free(text);
    @memset(text, ' ');
    text[count] = 'b';
    const spans = [_]Span{.{ .end = count + 1, .format = body, .size_64 = 1000 * 64 }};
    const strut: Strut = .{ .line_height_64 = 1500 * 64, .baseline_64 = 1100 * 64, .area = .{ .ascent_64 = 1100 * 64, .descent_64 = 300 * 64 } };
    const paragraph = try layout(f.pipeline(), &buffers, text, &spans, 100 * 64, strut, .subpixel);
    const spaces = paragraph.lines[0];
    try testing.expectEqual(@as(u32, count), spaces.glyph_end);
    const x_max_64: i32 = @intCast(@as(i64, limits.layout_height_px_max) * 64);
    try testing.expectEqual(x_max_64, paragraph.glyphs[count - 1].x_64);
    for (paragraph.glyphs[0..count]) |glyph| try testing.expect(glyph.x_64 >= 0 and glyph.x_64 <= x_max_64);
}

test "layout: a paragraph taller than the layout limit fails instead of overflowing" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // Line boxes of 40 % of the limit: two lines fit, the third would pass it.
    const tall: Strut = .{ .line_height_64 = @intCast(@as(i64, limits.layout_height_px_max) * 64 * 2 / 5), .baseline_64 = 0, .area = .{ .ascent_64 = 0, .descent_64 = 0 } };
    const two = [_]Span{.{ .end = 2, .format = body, .size_64 = size_16px }};
    const three = [_]Span{.{ .end = 3, .format = body, .size_64 = size_16px }};
    // Width 1/64 px: one grapheme per line.
    try testing.expectEqual(@as(usize, 2), (try layout(f.pipeline(), &f.buffers, "ab", &two, 1, tall, .subpixel)).lines.len);
    try testing.expectError(error.ParagraphTooTall, layout(f.pipeline(), &f.buffers, "abc", &three, 1, tall, .subpixel));
}

test "positioning: whole pixels at 1× reproduce Chrome's widths, subpixels its 2× widths" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // Chromium 158, Noto Sans 16 px, getBoundingClientRect().width at device scale 1 and 2.
    // The width is where a following "a" starts, so a trailing space counts as Chrome counts it.
    // At 2× kerned pairs come out up to 0.07 device px per pair narrower than Chrome (AVAV: 0.32
    // px over 9 pairs). Chrome applies no L–T kerning where HarfBuzz here applies ≈ 0.18 px per
    // pair, so "LTLTLTLTLT" is 1 px narrower at 1× and 1.6 px at 2×. Known gaps, left for M2's
    // side-by-side (DESIGN §18). Fields: word, 1× px, 1× tolerance px, 2× px, 2× tolerance px.
    const cases = [_]struct { []const u8, i32, i32, f64, f64 }{
        .{ "supercalifragilisticexpialidocious", 247, 0, 242.7891, 1.0 / 32.0 },
        .{ "Typography", 91, 0, 89.25, 1.0 / 32.0 },
        .{ "well-known ", 91, 0, 89.4297, 1.0 / 32.0 },
        .{ "https://example.com/a/b ", 192, 0, 190.7266, 1.0 / 32.0 },
        // Kerned pairs: Chrome kerns at 1× too, rounding each pair's adjustment to whole pixels.
        .{ "AVAVAVAVAV", 91, 0, 93.3672, 0.33 },
        .{ "TyTyTyTyTy", 85, 0, 83.6875, 0.33 },
        .{ "WAWAWAWAWA", 116, 0, 119.7656, 0.33 },
        .{ "LTLTLTLTLT", 85, 1, 85.125, 1.7 },
        .{ "To Yo Va", 63, 0, 61.9688, 0.33 },
    };
    var text_buffer: [64]u8 = undefined;
    for (cases) |case| {
        const word, const whole_px, const whole_tolerance_px, const subpixel_px, const tolerance_px = case;
        const text = try std.fmt.bufPrint(&text_buffer, "{s}a", .{word});
        const spans = [_]Span{.{ .end = @intCast(text.len), .format = body, .size_64 = size_16px }};
        const whole = try layout(f.pipeline(), &f.buffers, text, &spans, unbounded, f.strut(), .whole_pixel);
        const whole_64 = whole.glyphs[whole.glyphs.len - 1].x_64;
        try testing.expectEqual(@as(i32, 0), @mod(whole_64, 64)); // Whole pixels.
        try testing.expect(@abs(whole_64 - whole_px * 64) <= whole_tolerance_px * 64);
        const sub = try layout(f.pipeline(), &f.buffers, text, &spans, unbounded, f.strut(), .subpixel);
        const sub_px = @as(f64, @floatFromInt(sub.glyphs[sub.glyphs.len - 1].x_64)) / 64;
        try testing.expectApproxEqAbs(subpixel_px, sub_px, tolerance_px);
    }
}


test "positioning: at 1× each glyph advances by its light-hinted advance, as Chrome's (ADR-031)" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // Chromium 158 at 1×, Noto Sans 16 px, the step between 10 and 20 repeats of a letter (DESIGN
    // §18): regular O and Q are 13 px where the rounded linear advance is 12, SemiBold t (a table
    // header's) 7 where it is 6, ` 5. A repeated letter has no kerning, so the step between two of
    // them is the advance.
    const cases = [_]struct { []const u8, fonts.Style, i32 }{
        .{ "OO", .regular, 13 }, .{ "QQ", .regular, 13 }, .{ "``", .regular, 5 }, .{ "tt", .bold, 7 },
        // Unchanged by hinting: the rounded linear advance.
        .{ "aa", .regular, 9 }, .{ "tt", .regular, 6 },
    };
    for (cases) |case| {
        const text, const style, const advance_px = case;
        const spans = [_]Span{.{ .end = @intCast(text.len), .format = .{ .family = .body, .style = style }, .size_64 = size_16px }};
        const whole = try layout(f.pipeline(), &f.buffers, text, &spans, unbounded, f.strut(), .whole_pixel);
        try testing.expectEqual(advance_px * 64, whole.glyphs[1].x_64 - whole.glyphs[0].x_64);
    }
    // Every distinct (face, size, glyph) was loaded once; the second layout only hit.
    const misses = f.advances.stats.misses;
    _ = try layout(f.pipeline(), &f.buffers, "OOQQ", &.{.{ .end = 4, .format = body, .size_64 = size_16px }}, unbounded, f.strut(), .whole_pixel);
    try testing.expectEqual(misses, f.advances.stats.misses);
}
