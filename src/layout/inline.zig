//! Inline content of one leaf block (paragraph, heading, code stand-in, …): its IR runs → one text
//! with styled spans (DESIGN §6) → `lines.layout`. Pure: reads the IR, writes caller-owned
//! scratch. Each span carries the font, size and paint of its runs, the inline box of the element
//! it is in (inline code, a footnote reference's `sup`, a VS16 emoji's `g-emoji`), and an `Info`
//! saying what `fragments.zig` draws around it (code background, underline, strike). M2 task 5b.
//! `kbd` and `sub` wait for M5's inline HTML (user's choice): they only come from it. A task item's
//! checkbox is an atomic inline (`lines.Span.atomic_advance_64`), followed by the space GitHub's
//! HTML puts after it (M2 task 5c).
//!
//! White space follows CSS `white-space: normal` (`Collapse`): cmark keeps runs of spaces inside a
//! text node and gives soft breaks as their own runs, and GitHub's HTML leaves both to the browser.
const std = @import("std");
const limits = @import("limits");
const md = @import("md");
const text = @import("text");
const fonts = @import("fonts");
const style = @import("style");
const math_engine = @import("math");
const units = @import("units.zig");
const decoration = @import("decoration.zig");
const images = @import("images.zig");
const syntax = @import("syntax.zig");

const assert = std.debug.assert;
const lines = text.lines;
const ir = md.ir;
const Paint = style.theme.Paint;

/// White-space collapsing across the runs of one block, as CSS `white-space: normal` does it:
/// each sequence of collapsible white space (space, tab, LF, CR) becomes one space, kept at the
/// sequence's first character, so it belongs to the run where the sequence began (a space before
/// a link isn't underlined). Spaces at the start of the block or right after a hard break are
/// dropped. A space at the end of a line is kept: line layout hangs it (it takes no width). Other
/// spaces (NBSP U+00A0, ideographic U+3000) are text. UTF-8 safe: continuation bytes never equal
/// an ASCII space. (M2 task 5a, written by Claude at the user's request.)
pub const Collapse = struct {
    len: u32 = 0,
    /// The last byte written was a collapsible space, or nothing was written since the start or a
    /// hard break: the next collapsible white space is dropped.
    after_space: bool = true,

    /// Appends `bytes` to `out[collapse.len..]`, collapsing white space. `out` must have room for
    /// all of `bytes` (collapsing only ever shrinks them).
    pub fn append(collapse: *Collapse, out: []u8, bytes: []const u8) void {
        assert(out.len >= collapse.len + bytes.len);
        for (bytes) |byte| {
            const white = byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r';
            if (white and collapse.after_space) continue;
            out[collapse.len] = if (white) ' ' else byte;
            collapse.len += 1;
            collapse.after_space = white;
        }
    }

    /// Appends `bytes` as they are (`white-space: break-spaces`, inline code). Its spaces aren't
    /// collapsible, so a space right after them is kept.
    pub fn raw(collapse: *Collapse, out: []u8, bytes: []const u8) void {
        assert(out.len >= collapse.len + bytes.len);
        @memcpy(out[collapse.len..][0..bytes.len], bytes);
        collapse.len += @intCast(bytes.len);
        if (bytes.len > 0) collapse.after_space = false;
    }

    /// A forced line break (`<br>`): a line feed, which line layout turns into a hard break.
    pub fn hardBreak(collapse: *Collapse, out: []u8) void {
        assert(out.len > collapse.len);
        out[collapse.len] = '\n';
        collapse.len += 1;
        collapse.after_space = true;
    }
};

/// How a leaf block sets its text (the CSS properties layout resolves for it).
pub const Style = struct {
    font_css_px: f32,
    line_height: f32,
    family: fonts.Family,
    bold: bool = false,
    paint: Paint,
    /// Inline `code` shrinks to 85 %, except in headings (`h1 code { font-size: inherit }`), and
    /// is padded `.2em .4em` (headings: `0 .2em`).
    code_em: f32 = style.metrics.code_inline.size_em,
    code_padding_x_em: f32 = style.metrics.code_inline.padding_x_em,
    code_padding_y_em: f32 = style.metrics.code_inline.padding_y_em,
    /// `white-space: pre` (a code block): spaces, tabs and line feeds kept, no wrapping (the
    /// caller lays it out unbounded), tab stops every `tab-size` spaces.
    preformatted: bool = false,
    /// Keep text runs' white space verbatim while still wrapping (frontmatter card values with
    /// pretty-printed indentation after hard breaks).
    preserve_spaces: bool = false,
    /// CSS `text-align` (a table cell's: `th` centred, or the column's GFM alignment).
    text_align: lines.Align = .start,
    /// An inline-block laid out elsewhere that starts the text (a footnote's bullet list, before
    /// its back-links): an atomic span its margin box wide, `box` around its last baseline.
    leading_box: ?LeadingBox = null,
    /// Inline-blocks laid out elsewhere that follow the text (a tight footnote item's nested
    /// bullet lists): each gets a collapsible space and an atomic span. Bounded by
    /// `trailing_boxes_max`.
    trailing_boxes: []const LeadingBox = &.{},

    pub const LeadingBox = struct { advance_64: i32, box: lines.Strut };
};

/// Most inline-blocks one tight footnote item's text can carry after it; more fall back to
/// separate lines by the caller.
pub const trailing_boxes_max = 4;

/// Upper bound of the bytes `assemble` writes for `block`, from its runs alone plus the fixed
/// trailing-box slack (`trailing_boxes_max` spaces and atomic placeholders).
pub fn bytesMax(doc: *const ir.Doc, block: ir.Block) u32 {
    var bytes: u32 = trailing_boxes_max * (1 + lines.Span.atomic_text.len);
    const kinds = doc.runs.items(.kind)[block.run_start..][0..block.run_len];
    const lens = doc.runs.items(.text_len)[block.run_start..][0..block.run_len];
    for (kinds, lens) |kind, len| {
        // A math run writes its atomic placeholder, or its TeX source when layout fails.
        if (kind == .math_inline) {
            bytes += @max(len, lines.Span.atomic_text.len);
            continue;
        }
        bytes += len + generatedBytes(kind);
    }
    return bytes;
}

fn generatedBytes(kind: ir.RunKind) u32 {
    return switch (kind) {
        .soft_break, .hard_break => 1,
        .footnote_ref => 2, // "[" and "]"
        .checkbox_unchecked, .checkbox_checked => lines.Span.atomic_text.len + 1, // the box, a space
        else => 0,
    };
}

/// Upper bound of the bytes of `block`'s runs that `fragments.zig` draws something around (code,
/// links, strikes, footnote references, VS16 emoji): it bounds their rects and fragments.
pub fn decoratedBytesMax(doc: *const ir.Doc, block: ir.Block) u32 {
    var bytes: u32 = 0;
    for (block.run_start..block.run_start + block.run_len) |index| {
        const run = doc.runs.get(index);
        if (decorated(run)) bytes += run.text_len + generatedBytes(run.kind);
    }
    return bytes;
}

fn decorated(run: ir.Run) bool {
    const bits = run.style;
    return bits.code or bits.link or bits.strike or bits.g_emoji or bits.kbd or bits.sup or bits.sub or
        run.kind == .footnote_ref or run.kind == .checkbox_unchecked or run.kind == .checkbox_checked;
}

/// What a span's text is inside, for the boxes and lines drawn around it (`fragments.zig`).
pub const Info = struct {
    /// Inline `code`: a background over its box, `code_padding_y_64` above and below its content
    /// area (its horizontal padding is the span's inset).
    code: bool = false,
    code_padding_y_64: i32 = 0,
    /// Inside a link's `a` (underlined): a key shared by the spans of one link, or `ir.none`.
    link: u32 = ir.none,
    /// Inside `del` (struck through).
    strike: bool = false,
    /// The `del` is inside a link: its line takes the link's colour, not the block's.
    strike_in_link: bool = false,
    /// Inline code's own decoration line, inherited from its parent element (GitHub's
    /// `del code { text-decoration: inherit }`: a `del` parent gives a line-through, an `a` one an
    /// underline), in the code's metrics and colour. Null: none.
    code_line: ?decoration.Kind = null,
    /// A footnote reference: a `sup` holding an `a`.
    sup: bool = false,
    /// An HTML `<sub>` (M5 task 4): like `sup`, lowered .25em.
    sub: bool = false,
    /// An HTML `<kbd>`: a bordered inline-block (M5 task 4).
    kbd: bool = false,
    /// A VS16 emoji (`g-emoji`): an inline-block, so no decoration reaches into it.
    g_emoji: bool = false,
    /// A task checkbox (`input.task-list-item-checkbox`): the span is its atomic inline.
    checkbox: ?Checkbox = null,
    /// An image (M5 task 1b): its atomic box (or, when the label couldn't be measured, the alt
    /// text in the flow). `fragments.zig` draws the placeholder, its border and its fragment.
    image: ?Image = null,
    /// A math expression (M7): its atomic box and its box-tree scratch index. The glyphs and
    /// rules are drawn as a marker text `document.zig` emits after the paragraph (`placeMath`).
    math: ?Math = null,

    pub const Checkbox = struct {
        checked: bool,
        /// From the margin box's left edge (the run's pen) to the border box's (negative).
        margin_left_64: i32,
        /// Its border box is this square.
        size_64: i32,
    };

    pub const Image = struct {
        /// Into `ir.Doc.images` (and the size table).
        index: u32,
        /// The reserved box; null: the alt text is the image's span in the flow.
        box: ?images.Box,
        status: images.Status,
        /// A texture exists (M5 task 1c): no placeholder and no label under the image.
        drawable: bool = false,
    };

    pub const Math = struct {
        /// Into `MathScratch.boxes`.
        index: u32,
        box: math_engine.Box,
        display: bool,
    };

    /// Footnote references key their `a` apart from links (`Run.link` indexes footnote defs).
    pub const footnote_key_bit: u32 = 1 << 31;
    /// A footnote's back-links key theirs by number (1, 2, …).
    pub const backlink_key_bit: u32 = 1 << 30;
    /// An image's fragment keys its image index apart from links (M5 task 1b).
    pub const image_key_bit: u32 = 1 << 29;
};

/// A footnote's back-link (cmark-gfm's `a.data-footnote-backref`): the arrow, plain text that
/// Chrome draws with the colour emoji font (measured: 15 px wide at 12 px).
const backlink_arrow = "\u{21A9}";

/// Bytes `assemble` writes for `count` back-links: a space and the arrow each, and from the second
/// on its number (`↩<sup>2</sup>`), and the placeholder of a leading box (`Style.leading_box`).
pub fn backlinkBytesMax(count: u32) u32 {
    const per_link: u32 = 1 + backlink_arrow.len + 10;
    if (count == 0) return 0;
    return count * per_link + @as(u32, lines.Span.atomic_text.len);
}

/// Scratch for one leaf block's text and spans, sized by `bytesMax` of the largest block.
pub const Scratch = struct {
    text: []u8,
    spans: []lines.Span,
    infos: []Info,
    math_errors: []MathErrorRange,
};

/// The text and spans of a block, slices of the scratch; `infos[i]` describes `spans[i]`.
pub const Assembled = struct {
    text: []const u8,
    spans: []const lines.Span,
    infos: []const Info,
    /// Refused expressions' byte ranges in `text` (the source drawn in the caution colour).
    math_errors: []const MathErrorRange,
    /// The span index of each trailing inline-block's atomic placeholder.
    trailing_spans: [trailing_boxes_max]u32 = @splat(ir.none),
    trailing_count: u8 = 0,
};

/// What `assemble` needs besides the IR: the units and the fonts the inline boxes are made of,
/// plus the image sizes and label scratch (M5 task 1b), and the math engine's scratch (M7).
pub const Fonts = struct {
    faces: *text.FaceTable,
    positioning: lines.Positioning,
    /// Images by `ir.Doc.images` index; empty: every image is pending and its box hugs its label.
    images: images.Table = .{},
    /// The width `max-width: 100%` caps an image at; 0 while measuring a table's intrinsic size.
    image_width_64: i32 = 0,
    /// The scratch an unmeasured image's label is shaped with to size its placeholder. Null: the
    /// alt text stays in the flow (the fallback when there is no room to measure).
    label: ?Label = null,
    /// The math engine's bounded arrays. Null: math renders as its TeX source in the caution
    /// colour (no scratch to lay it out with).
    math: ?*MathScratch = null,

    pub const Label = struct {
        text: []u8,
        buffers: *lines.Buffers,
        pipeline: lines.Pipeline,
    };
};

/// The math engine's per-layout scratch: the parser nodes of one expression (reused), and the box
/// trees and flat items of every expression in the block being assembled. Counts grow as
/// `assemble` meets math runs; `document.zig` reads a box by its `Info.Math.index`.
pub const MathScratch = struct {
    nodes: []math_engine.parser.Node,
    items: []math_engine.Item,
    /// The source + macro expansion text one expression addresses (reused per expression).
    text: []u8,
    boxes: []math_engine.Result,
    /// Refused expressions' byte ranges in the assembled text (one per math run at most).
    math_errors: []MathErrorRange,
    box_count: u32 = 0,
    item_count: u32 = 0,
};

/// Why a math expression was refused (shown on the status line when the caret is in its source).
pub const MathErrorKind = enum(u8) { parse, too_complex };

/// The byte range (in the block's assembled text) a refused expression was drawn as its source.
pub const MathErrorRange = struct { start: u32, end: u32, kind: MathErrorKind };

/// Builds `block`'s text from its runs and one span per change of font, size, paint or element.
/// The text may be empty (an empty heading, an alert's marker paragraph). `block_index` looks up
/// the block's syntax classes (M6): a code block's text is split at highlight boundaries, each
/// piece painted in its class's colour.
pub fn assemble(doc: *const ir.Doc, block: ir.Block, block_index: u32, s: Style, u: units.Units, f: Fonts, scratch: Scratch, backlinks: u32) Assembled {
    assert(scratch.text.len >= bytesMax(doc, block) + backlinkBytesMax(backlinks));
    var collapse: Collapse = .{};
    var span_count: u32 = 0;
    var math_error_count: u32 = 0;
    var trailing_spans: [trailing_boxes_max]u32 = @splat(ir.none);
    var trailing_count: u8 = 0;
    assert(s.trailing_boxes.len <= trailing_boxes_max);
    if (s.leading_box) |leading| {
        // Like a checkbox: a placeholder, and the white space after it doesn't collapse.
        collapse.raw(scratch.text, lines.Span.atomic_text);
        var span = plainSpan(s, u, s.paint, collapse.len, .{});
        span.span.box = leading.box;
        span.span.atomic_advance_64 = leading.advance_64;
        scratch.spans[span_count] = span.span;
        scratch.infos[span_count] = span.info;
        span_count += 1;
    }
    for (block.run_start..block.run_start + block.run_len) |index| {
        const run = doc.runs.get(index);
        const start = collapse.len;
        switch (run.kind) {
            // Math (M7): an atomic box sized by the engine's box tree; its glyphs and rules are
            // drawn as a marker text `document.zig` emits after the paragraph. A parse/layout
            // failure falls back to the TeX source in the caution colour, never a crash.
            .math_inline => {
                const attempt = assembleMath(doc, run, s, u, f, scratch, &collapse, &span_count);
                if (attempt == .ok) continue;
                const source_start = collapse.len;
                collapse.append(scratch.text, doc.str(run.text_start, run.text_len));
                if (collapse.len == source_start) continue;
                if (attempt != .unavailable and math_error_count < scratch.math_errors.len) {
                    scratch.math_errors[math_error_count] = .{
                        .start = source_start,
                        .end = collapse.len,
                        .kind = if (attempt == .parse) .parse else .too_complex,
                    };
                    math_error_count += 1;
                }
                var styled = spanOf(run, @intCast(index), s, u, f, collapse.len);
                styled.span.tag = @backingInt(style.theme.Paint.fg_danger);
                push(scratch, &span_count, styled);
                continue;
            },
            .text, .emoji, .html_inline => { // html_inline: as text until M5
                var bytes = doc.str(run.text_start, run.text_len);
                if (s.preformatted) {
                    // A code block's final line feed ends its last line; it doesn't open another.
                    const last = index + 1 == block.run_start + block.run_len;
                    if (last and bytes.len > 0 and bytes[bytes.len - 1] == '\n') bytes = bytes[0 .. bytes.len - 1];
                    const highlights = if (block.run_len == 1) doc.highlightRange(block_index) else ir.HighlightSlice{};
                    if (highlights.len() > 0 and bytes.len > 0) {
                        emitHighlighted(bytes, highlights, run, @intCast(index), s, u, f, scratch, &collapse, &span_count);
                        continue;
                    }
                    collapse.raw(scratch.text, bytes);
                } else if (run.style.code) {
                    collapse.raw(scratch.text, bytes); // `white-space: break-spaces`
                } else if (s.preserve_spaces) {
                    collapse.raw(scratch.text, bytes);
                } else collapse.append(scratch.text, bytes);
            },
            // An image (M5 task 1b): an atomic inline box from the size table, or a placeholder
            // measured from its label. `fragments.zig` paints the box and `document.zig` the label.
            // A theme-only image hidden at this scheme is `display: none` (M5 task 5): no span, so
            // an image-only paragraph has no text and no line box.
            .image => {
                const image_index = doc.imageIndex(@intCast(index));
                const entry = f.images.get(image_index);
                if (entry.status == .hidden) continue;
                const box = images.resolve(entry, f.image_width_64, u.scale) orelse labelImageBox(doc, run, image_index, entry.status, u, f);
                if (box) |resolved| {
                    collapse.raw(scratch.text, lines.Span.atomic_text);
                    var styled = spanOf(run, @intCast(index), s, u, f, collapse.len);
                    styled.span.box = imageStrut(resolved);
                    styled.span.atomic_advance_64 = resolved.width_64;
                    styled.info.image = .{ .index = image_index, .box = resolved, .status = entry.status, .drawable = entry.drawable };
                    scratch.spans[span_count] = styled.span;
                    scratch.infos[span_count] = styled.info;
                    span_count += 1;
                } else {
                    // No scratch to measure the label with: the alt text stays the image's span.
                    collapse.append(scratch.text, doc.str(run.text_start, run.text_len));
                    if (collapse.len == start) continue;
                    var styled = spanOf(run, @intCast(index), s, u, f, collapse.len);
                    styled.info.image = .{ .index = image_index, .box = null, .status = entry.status, .drawable = entry.drawable };
                    scratch.spans[span_count] = styled.span;
                    scratch.infos[span_count] = styled.info;
                    span_count += 1;
                }
                continue;
            },
            .soft_break => collapse.append(scratch.text, " "),
            .hard_break => collapse.hardBreak(scratch.text),
            // `sup > a`, the brackets are GitHub's `::before`/`::after`: three inline items (each
            // sized on its own), so three spans.
            .footnote_ref => {
                const parts = [3][]const u8{ "[", doc.str(run.text_start, run.text_len), "]" };
                for (parts, 0..) |part, part_index| {
                    const part_start = collapse.len;
                    collapse.append(scratch.text, part);
                    if (collapse.len == part_start) continue;
                    var styled = spanOf(run, @intCast(index), s, u, f, collapse.len);
                    styled.span.generated = part_index != 1; // the brackets: drawn, not copied
                    scratch.spans[span_count] = styled.span;
                    scratch.infos[span_count] = styled.info;
                    span_count += 1;
                }
                continue;
            },
            // `<input type=checkbox> ` at the start of a task item: an atomic inline, then a
            // space that the box keeps from collapsing (a span of its own, so text merges into it).
            .checkbox_unchecked, .checkbox_checked => {
                collapse.raw(scratch.text, lines.Span.atomic_text);
                scratch.spans[span_count] = checkboxSpan(s, u, f, collapse.len);
                scratch.infos[span_count] = .{ .checkbox = .{
                    .checked = run.kind == .checkbox_checked,
                    .margin_left_64 = -u.em(-style.metrics.checkbox.margin_left_em, s.font_css_px),
                    .size_64 = u.length(style.metrics.checkbox.size_px),
                } };
                span_count += 1;
                collapse.append(scratch.text, " ");
            },
        }
        if (collapse.len == start) continue;
        push(scratch, &span_count, spanOf(run, @intCast(index), s, u, f, collapse.len));
    }
    // Trailing inline-blocks (a tight footnote item's nested bullet lists), after the item's
    // text on the same line: each follows a collapsible space and is an atomic box whose baseline
    // is its last line's.
    for (s.trailing_boxes) |box| {
        const space_start = collapse.len;
        collapse.append(scratch.text, " ");
        if (collapse.len > space_start) push(scratch, &span_count, plainSpan(s, u, s.paint, collapse.len, .{}));
        collapse.raw(scratch.text, lines.Span.atomic_text);
        assert(span_count < scratch.spans.len);
        var styled = plainSpan(s, u, s.paint, collapse.len, .{});
        styled.span.box = box.box;
        styled.span.atomic_advance_64 = box.advance_64;
        scratch.spans[span_count] = styled.span;
        scratch.infos[span_count] = styled.info;
        trailing_spans[trailing_count] = span_count;
        span_count += 1;
        trailing_count += 1;
    }
    // A footnote's back-links, after its last paragraph's text (cmark-gfm: ` <a>↩</a>`, then
    // ` <a>↩<sup>2</sup></a>` …): the space is the paragraph's, the rest one link each.
    for (1..@as(usize, backlinks) + 1) |number| {
        const key = Info.backlink_key_bit | @as(u32, @intCast(number));
        const space_start = collapse.len;
        collapse.append(scratch.text, " ");
        if (collapse.len > space_start) push(scratch, &span_count, plainSpan(s, u, s.paint, collapse.len, .{}));
        collapse.append(scratch.text, backlink_arrow);
        push(scratch, &span_count, plainSpan(s, u, .fg_accent, collapse.len, .{ .link = key }));
        if (number < 2) continue;
        var digits: [10]u8 = undefined;
        collapse.append(scratch.text, std.fmt.bufPrint(&digits, "{d}", .{number}) catch unreachable); // ≤ 10 digits
        push(scratch, &span_count, supSpan(s, u, f, collapse.len, key));
    }
    assert(span_count == 0 or scratch.spans[span_count - 1].end == collapse.len);
    return .{
        .text = scratch.text[0..collapse.len],
        .spans = scratch.spans[0..span_count],
        .infos = scratch.infos[0..span_count],
        .math_errors = scratch.math_errors[0..math_error_count],
        .trailing_spans = trailing_spans,
        .trailing_count = trailing_count,
    };
}

const Styled = struct { span: lines.Span, info: Info };

/// Lays one math run out into the scratch and pushes its atomic span. On refusal the caller writes
/// the TeX source in the caution colour and records the range.
fn assembleMath(doc: *const ir.Doc, run: ir.Run, s: Style, u: units.Units, f: Fonts, scratch: Scratch, collapse: *Collapse, span_count: *u32) MathAttempt {
    const math = f.math orelse return .unavailable;
    const tex = doc.str(run.text_start, run.text_len);
    if (tex.len == 0) return .parse;
    if (tex.len > limits.math_tex_bytes_max) return .too_complex;
    const display = run.style.math_display;
    // GitHub's MathJax runs with `matchFontHeight`: the math font is scaled until its x-height
    // matches the surrounding text's. Both faces are measured, so the body font's metrics decide;
    // the em is still the surrounding size, which is why display and inline math share it.
    const parent_font = f.faces.font(fonts.FontSet.primaryId(s.family, fontStyle(s.bold, false)));
    const math_font = f.faces.font(fonts.FontSet.math_id);
    const x_height_ratio = @as(f32, @floatFromInt(parent_font.xHeight())) * @as(f32, @floatFromInt(math_font.upem)) /
        (@as(f32, @floatFromInt(parent_font.upem)) * @as(f32, @floatFromInt(math_font.xHeight())));
    const match_height = std.math.clamp(x_height_ratio, style.metrics.math.x_height_ratio_min, style.metrics.math.x_height_ratio_max);
    const size_css_px = s.font_css_px * match_height * (if (display) style.metrics.math.display_scale else 1.0);
    const size_64 = u.glyphSize(size_css_px);
    if (math.box_count == math.boxes.len) return .too_complex;
    const room = math.items[math.item_count..];
    const result = math_engine.layOutInto(tex, f.faces.font(fonts.FontSet.math_id), size_64, display, math.nodes, room, math.text) catch |err| return switch (err) {
        error.Parse => .parse,
        error.TooComplex => .too_complex,
    };
    const index = math.box_count;
    var stored = result;
    stored.start += math.item_count;
    math.boxes[index] = stored;
    math.box_count += 1;
    math.item_count += result.len;
    collapse.raw(scratch.text, lines.Span.atomic_text);
    var styled = spanOf(run, 0, s, u, f, collapse.len);
    const height_64 = result.box.height_64;
    const depth_64 = result.box.depth_64;
    styled.span.size_64 = size_64;
    // MathJax's display container carries `padding: .3em` (of the surrounding text size) above and
    // below; without it every display equation sits ~10 px tighter than GitHub's (ADR-080).
    var box_height_64 = height_64;
    var box_depth_64 = depth_64;
    if (display) {
        const pad_64: i32 = @intCast(@max(u.glyphSize(s.font_css_px * style.metrics.math.display_padding_em), 1));
        box_height_64 += pad_64;
        box_depth_64 += pad_64;
    }
    styled.span.box = .{
        .line_height_64 = box_height_64 + box_depth_64,
        .baseline_64 = box_height_64,
        .area = .{ .ascent_64 = box_height_64, .descent_64 = box_depth_64 },
    };
    styled.span.atomic_advance_64 = result.box.width_64;
    styled.info.math = .{ .index = index, .box = result.box, .display = display };
    push(scratch, span_count, styled);
    return .ok;
}

/// What `assembleMath` did: `.unavailable` is no scratch (a caller that can't lay math out), not an
/// expression error, so it is not recorded for the status line.
const MathAttempt = enum { ok, unavailable, parse, too_complex };

/// Splits `bytes` at the block's highlight spans: each piece becomes its own span, painted in its
/// class's colour (or the block's when no class covers it). Pieces are cut at token boundaries only,
/// so a split never separates a grapheme; `push` merges neighbours of the same class again.
fn emitHighlighted(bytes: []const u8, highlights: ir.HighlightSlice, run: ir.Run, run_index: u32, s: Style, u: units.Units, f: Fonts, scratch: Scratch, collapse: *Collapse, span_count: *u32) void {
    assert(highlights.len() == highlights.class.len and highlights.len() == highlights.end.len);
    var cursor: usize = 0;
    for (highlights.start, highlights.end, highlights.class) |start, end, class| {
        if (start >= bytes.len) break;
        const from = @max(start, cursor);
        if (from > cursor) pushPiece(bytes[cursor..from], null, run, run_index, s, u, f, scratch, collapse, span_count);
        const to = @min(@as(usize, end), bytes.len);
        if (to > from) pushPiece(bytes[from..to], class, run, run_index, s, u, f, scratch, collapse, span_count);
        cursor = @max(cursor, to);
    }
    if (cursor < bytes.len) pushPiece(bytes[cursor..], null, run, run_index, s, u, f, scratch, collapse, span_count);
}

fn pushPiece(bytes: []const u8, class: ?ir.SyntaxClass, run: ir.Run, run_index: u32, s: Style, u: units.Units, f: Fonts, scratch: Scratch, collapse: *Collapse, span_count: *u32) void {
    if (bytes.len == 0) return;
    assert(span_count.* < scratch.spans.len); // One span per byte at most; `Sizes.longest` bounds it.
    collapse.raw(scratch.text, bytes);
    var styled = spanOf(run, run_index, s, u, f, collapse.len);
    if (class) |value| {
        styled.span.tag = @backingInt(syntax.paint(value));
        if (value.bold() or value.italic()) {
            const bold = s.bold or run.style.bold or value.bold();
            const italic = run.style.italic or value.italic();
            styled.span.format.style = fontStyle(bold, italic);
        }
    }
    push(scratch, span_count, styled);
}

/// Appends a span, merged into the previous one when they look the same.
fn push(scratch: Scratch, span_count: *u32, styled: Styled) void {
    const count = span_count.*;
    if (count > 0 and sameLook(scratch.spans[count - 1], scratch.infos[count - 1], styled.span, styled.info)) {
        scratch.spans[count - 1].end = styled.span.end;
        return;
    }
    scratch.spans[count] = styled.span;
    scratch.infos[count] = styled.info;
    span_count.* = count + 1;
}

/// Text in the block's own font and size, painted `paint`.
fn plainSpan(s: Style, u: units.Units, paint: Paint, end: u32, info: Info) Styled {
    return .{ .span = .{
        .end = end,
        .format = .{ .family = s.family, .style = fontStyle(s.bold, false) },
        .size_64 = u.glyphSize(s.font_css_px),
        .tag = @backingInt(paint),
    }, .info = info };
}

/// `sup` in link `key`: 75 %, `line-height: 0` (never grows a line), raised .5em after line
/// layout (GitHub's `sup`, as for a footnote reference).
fn supSpan(s: Style, u: units.Units, f: Fonts, end: u32, key: u32) Styled {
    const size_css_px = s.font_css_px * style.metrics.script.size_em;
    const font = f.faces.font(fonts.FontSet.primaryId(s.family, fontStyle(s.bold, false)));
    var styled = plainSpan(s, u, .fg_accent, end, .{ .sup = true, .link = key });
    styled.span.size_64 = u.glyphSize(size_css_px);
    styled.span.box = .init(font, u.fontSize(size_css_px), 0, f.positioning);
    styled.span.offset_64 = -u.em(style.metrics.script.sup_raise_em, size_css_px);
    styled.span.paint_top_64 = styled.span.box.?.area.ascent_64; // a layer: a box fragment
    return styled;
}

/// An image's label: the alt text (`fg_default`), its source (`fg_muted`) and, for a broken
/// image, the reason (`fg_danger`), as up to three spans of one text with line feeds between.
pub const LabelText = struct {
    bytes: []const u8,
    spans: [3]lines.Span,
    count: u8,
};

/// Builds `image_index`'s label into `out`; null when `out` is too small for it (the caller keeps
/// the alt text in the flow instead). `u` gives the label's font sizes at the display scale.
pub fn buildImageLabel(doc: *const ir.Doc, run: ir.Run, image_index: u32, status: images.Status, out: []u8, u: units.Units) ?LabelText {
    const alt = doc.str(run.text_start, run.text_len);
    // Alt text, two line feeds, the source at most, the reason at most.
    if (out.len < alt.len + 2 + images.source_bytes_max + 2 + "undecodable".len) return null;
    var collapse: Collapse = .{};
    var label: LabelText = .{ .bytes = &.{}, .spans = undefined, .count = 0 };
    collapse.append(out, alt);
    if (collapse.len > 0) {
        label.spans[label.count] = labelSpan(collapse.len, u, style.metrics.body.size_px, .fg_default);
        label.count += 1;
    }
    const image = doc.images.get(image_index);
    const href = doc.linkHref(image.src);
    if (href.len > 0) {
        collapse.hardBreak(out);
        var source_buffer: [images.source_bytes_max]u8 = undefined;
        collapse.raw(out, images.displaySource(href, &source_buffer));
        label.spans[label.count] = labelSpan(collapse.len, u, style.metrics.footnotes.size_px, .fg_muted);
        label.count += 1;
    }
    if (images.reason(status)) |reason| {
        collapse.hardBreak(out);
        collapse.raw(out, reason);
        label.spans[label.count] = labelSpan(collapse.len, u, style.metrics.footnotes.size_px, .fg_danger);
        label.count += 1;
    }
    label.bytes = out[0..collapse.len];
    return label;
}

fn labelSpan(end: u32, u: units.Units, size_css_px: f32, paint: Paint) lines.Span {
    return .{
        .end = end,
        .format = .{ .family = .body, .style = .regular },
        .size_64 = u.glyphSize(size_css_px),
        .tag = @backingInt(paint),
    };
}

/// The placeholder box of an image whose size isn't known: the label's own size plus padding, at
/// most the content width. Null when it can't be measured (no scratch, or no label).
fn labelImageBox(doc: *const ir.Doc, run: ir.Run, image_index: u32, status: images.Status, u: units.Units, f: Fonts) ?images.Box {
    const label = f.label orelse return null;
    const built = buildImageLabel(doc, run, image_index, status, label.text, u) orelse return null;
    if (built.bytes.len == 0) return null;
    const s: Style = .{ .font_css_px = style.metrics.body.size_px, .line_height = style.metrics.body.line_height, .family = .body, .paint = .fg_default };
    const label_strut = strut(f.faces, s, u, f.positioning);
    const paragraph = lines.layout(label.pipeline, label.buffers, built.bytes, built.spans[0..built.count], labelWrap(f.image_width_64, u), label_strut, f.positioning) catch return null;
    var width_64: i32 = 0;
    for (paragraph.lines) |line| width_64 = @max(width_64, lines.lineInlineSize(paragraph, line));
    const padding_64 = u.length(style.metrics.image_placeholder.padding_px);
    var box_width_64 = width_64 + 2 * padding_64;
    if (f.image_width_64 > 0) box_width_64 = @min(box_width_64, f.image_width_64);
    return .{
        .width_64 = @max(box_width_64, 1),
        .height_64 = @max(paragraph.height_64 + 2 * padding_64, 1),
    };
}

/// The width a label wraps at inside its box (the content width less its padding), or effectively
/// none while measuring a table's intrinsic size.
fn labelWrap(image_width_64: i32, u: units.Units) i32 {
    const inner_64 = image_width_64 - 2 * u.length(style.metrics.image_placeholder.padding_px);
    return if (image_width_64 > 0 and inner_64 >= 64) inner_64 else @divTrunc(std.math.maxInt(i32), 2);
}

/// A replaced inline's box: its bottom edge on the baseline, as Blink places an `img`.
fn imageStrut(box: images.Box) lines.Strut {
    return .{ .line_height_64 = box.height_64, .baseline_64 = box.height_64, .area = .{ .ascent_64 = box.height_64, .descent_64 = 0 } };
}

/// A run's span: its font, size and paint, and the inline box of its element (DESIGN §6).
fn spanOf(run: ir.Run, run_index: u32, s: Style, u: units.Units, f: Fonts, end: u32) Styled {
    const bits = run.style;
    const bold = s.bold or bits.bold;
    const font_style = fontStyle(bold, bits.italic);
    const footnote = run.kind == .footnote_ref;
    const paint: Paint = if (bits.link or footnote) .fg_accent else s.paint;
    var span: lines.Span = .{
        .end = end,
        .format = .{ .family = if (bits.kbd) .mono else s.family, .style = font_style },
        .size_64 = u.glyphSize(s.font_css_px),
        .tag = @backingInt(paint),
    };
    var info: Info = .{ .strike = bits.strike, .strike_in_link = bits.strike_in_link, .link = if (bits.link) run.link else ir.none };
    if (s.preformatted) {
        span.preserve_spaces = true;
        span.tab_size = style.metrics.code_block.tab_size;
    }
    if (bits.kbd and !s.preformatted) {
        // `kbd`: an inline-block, 11 px mono, `line-height: 10px`, 4 px padding, a 1 px border and
        // a 1 px inset bottom shadow, `vertical-align: middle` (M5 task 4; metrics §6).
        const size_css_px: f32 = @floatFromInt(style.metrics.kbd.size_px);
        span.format = .{ .family = .mono, .style = .regular };
        span.size_64 = u.glyphSize(size_css_px);
        const font = f.faces.font(fonts.FontSet.primaryId(.mono, .regular));
        const font_64 = u.fontSize(size_css_px);
        const line_height_64 = u.length(@floatFromInt(style.metrics.kbd.line_height_px));
        const inner: lines.Strut = .init(font, font_64, line_height_64, f.positioning);
        const edge_64 = u.length(@floatFromInt(style.metrics.kbd.padding_px)) + u.border(style.metrics.kbd.border_px);
        span.box = .{
            .line_height_64 = inner.line_height_64 + 2 * edge_64,
            .baseline_64 = edge_64 + inner.baseline_64,
            .area = .{
                .ascent_64 = edge_64 + inner.baseline_64,
                .descent_64 = edge_64 + inner.line_height_64 - inner.baseline_64,
            },
        };
        span.inset_start_64 = edge_64;
        span.inset_end_64 = edge_64;
        const box_height_64 = span.box.?.line_height_64;
        const parent_font = f.faces.font(fonts.FontSet.primaryId(s.family, font_style));
        const x_height_px = @as(f32, @floatFromInt(parent_font.xHeight())) * @as(f32, @floatFromInt(u.fontSize(s.font_css_px))) / 64 / @as(f32, @floatFromInt(parent_font.upem));
        const half_x_height_64: i32 = @intFromFloat(@round(x_height_px / 2 * 64));
        // `vertical-align: middle`: the box's centre at the parent baseline minus half its
        // x-height (screen y), so the shift is `baseline_in_box - height/2 - x-height/2`.
        span.shift_64 = span.box.?.baseline_64 - @divTrunc(box_height_64, 2) - half_x_height_64;
        span.paint_top_64 = span.box.?.area.ascent_64;
        info.kbd = true;
    } else if (bits.code) {
        // `code`: monospace, its own line box (the inherited line-height ratio), padded.
        const size_css_px = s.font_css_px * s.code_em;
        span.format.family = .mono;
        span.size_64 = u.glyphSize(size_css_px);
        const font = f.faces.font(fonts.FontSet.primaryId(.mono, font_style));
        const font_64 = u.fontSize(size_css_px);
        span.box = .init(font, font_64, units.lineHeight(font_64, s.line_height), f.positioning);
        span.inset_start_64 = u.em(s.code_padding_x_em, size_css_px);
        span.inset_end_64 = span.inset_start_64;
        span.preserve_spaces = true;
        info.code = true;
        info.code_line = switch (bits.code_parent) {
            .other => null,
            .del => .line_through,
            .link => .underline,
        };
        info.code_padding_y_64 = u.em(s.code_padding_y_em, size_css_px);
        // A box fragment (background, padding): its top is the padding's.
        span.paint_top_64 = span.box.?.area.ascent_64 + info.code_padding_y_64;
    } else if (footnote) {
        // `sup`: 75 %, `line-height: 0` (never grows a line), raised .5em after line layout.
        const size_css_px = s.font_css_px * style.metrics.script.size_em;
        span.size_64 = u.glyphSize(size_css_px);
        const font = f.faces.font(fonts.FontSet.primaryId(s.family, font_style));
        span.box = .init(font, u.fontSize(size_css_px), 0, f.positioning);
        span.offset_64 = -u.em(style.metrics.script.sup_raise_em, size_css_px);
        span.paint_top_64 = span.box.?.area.ascent_64; // `position: relative`: a layer, so a box fragment
        assert(run_index & Info.footnote_key_bit == 0);
        info.sup = true;
        info.link = Info.footnote_key_bit | run_index;
    } else if (bits.sup or bits.sub) {
        // HTML `<sup>`/`<sub>` (M5 task 4): 75 %, `line-height: 0`, raised .5em or lowered .25em;
        // never grows the line box.
        const size_css_px = s.font_css_px * style.metrics.script.size_em;
        span.size_64 = u.glyphSize(size_css_px);
        const font = f.faces.font(fonts.FontSet.primaryId(s.family, font_style));
        span.box = .init(font, u.fontSize(size_css_px), 0, f.positioning);
        if (bits.sup) {
            span.offset_64 = -u.em(style.metrics.script.sup_raise_em, size_css_px);
            info.sup = true;
        } else {
            span.offset_64 = u.em(style.metrics.script.sub_lower_em, size_css_px);
            info.sub = true;
        }
        span.paint_top_64 = span.box.?.area.ascent_64;
    } else if (bits.g_emoji) {
        // `g-emoji`: an inline-block at 1.25em, line-height 1, lowered .075em, upright and regular.
        // Its box is the emoji font's (the stock fontconfig alias of GitHub's Apple/Segoe names).
        const size_css_px = s.font_css_px * style.metrics.g_emoji.size_em;
        span.format.style = .regular;
        span.size_64 = u.glyphSize(size_css_px);
        const font_64 = u.fontSize(size_css_px);
        const line_height_64 = units.lineHeight(font_64, style.metrics.g_emoji.line_height);
        // A bitmap font: no subpixel positioning, so no descent hack (measured: the box sits 1 px
        // higher than with it at 1.25×).
        span.box = .init(f.faces.font(fonts.FontSet.emoji_id), font_64, line_height_64, .whole_pixel);
        span.shift_64 = u.em(-style.metrics.g_emoji.baseline_shift_em, size_css_px);
        // An inline-block: its text is painted from its own line box, the box's top.
        span.paint_top_64 = span.box.?.baseline_64;
        info.g_emoji = true;
    }
    return .{ .span = span, .info = info };
}

/// The span of a task checkbox (DESIGN §6): 13 px (UA), `margin: 0 .2em .25em -1.4em`,
/// `vertical-align: middle`. Its baseline is its margin box's bottom edge (a replaced element), so
/// `middle` moves it down by half its margin box less half the parent's x-height, which Blink
/// rounds to 1/64 px (`LayoutUnit::FromFloatRound`; measured: 549/64 px at 2×, where truncating
/// gives 548). The advance is the margin box: −22.390625 + 13 + 3.1875 px at 1×, backwards.
fn checkboxSpan(s: Style, u: units.Units, f: Fonts, end: u32) lines.Span {
    const metrics = style.metrics.checkbox;
    const size_64 = u.length(metrics.size_px);
    const margin_left_64 = -u.em(-metrics.margin_left_em, s.font_css_px); // toward zero, as Blink
    const margin_box_height_64 = size_64 + u.em(metrics.margin_bottom_em, s.font_css_px);
    const font = f.faces.font(fonts.FontSet.primaryId(s.family, if (s.bold) .bold else .regular));
    const x_height_px = @as(f32, @floatFromInt(font.xHeight())) * @as(f32, @floatFromInt(u.fontSize(s.font_css_px))) / 64 / @as(f32, @floatFromInt(font.upem));
    const half_x_height_64: i32 = @intFromFloat(@round(x_height_px / 2 * 64));
    return .{
        .end = end,
        .format = .{ .family = s.family, .style = .regular },
        .size_64 = u.glyphSize(s.font_css_px),
        .tag = @backingInt(s.paint),
        .box = .{
            .line_height_64 = margin_box_height_64,
            .baseline_64 = margin_box_height_64,
            .area = .{ .ascent_64 = margin_box_height_64, .descent_64 = 0 },
        },
        .shift_64 = @divTrunc(margin_box_height_64, 2) - half_x_height_64,
        .atomic_advance_64 = margin_left_64 + size_64 + u.em(metrics.margin_right_em, s.font_css_px),
    };
}

fn fontStyle(bold: bool, italic: bool) fonts.Style {
    return if (bold and italic) .bold_italic else if (bold) .bold else if (italic) .italic else .regular;
}

/// Spans merge only when nothing tells them apart: the same font, size and paint, inside the
/// same elements, and neither has a box of its own (each code span or emoji is one element).
fn sameLook(a: lines.Span, a_info: Info, b: lines.Span, b_info: Info) bool {
    const plain = a.box == null and b.box == null and !a.preserve_spaces and !b.preserve_spaces and a.generated == b.generated;
    return plain and std.meta.eql(a.format, b.format) and a.size_64 == b.size_64 and a.tag == b.tag and std.meta.eql(a_info, b_info);
}

/// The line box of a block set in `s`: its primary font's content area and the strut.
pub fn strut(faces: *text.FaceTable, s: Style, u: units.Units, positioning: lines.Positioning) lines.Strut {
    const size_64 = u.fontSize(s.font_css_px);
    const font = faces.font(fonts.FontSet.primaryId(s.family, if (s.bold) .bold else .regular));
    return .init(font, size_64, units.lineHeight(size_64, s.line_height), positioning);
}

const testing = std.testing;

fn collapsed(parts: []const []const u8) ![]const u8 {
    const State = struct {
        var out: [256]u8 = undefined;
    };
    var collapse: Collapse = .{};
    for (parts) |part| {
        if (std.mem.eql(u8, part, "<br>")) collapse.hardBreak(&State.out) else collapse.append(&State.out, part);
    }
    return State.out[0..collapse.len];
}

test "Collapse: CSS white-space: normal across runs" {
    // Runs of spaces, tabs and line feeds become one space.
    try testing.expectEqualStrings("a b c d", try collapsed(&.{"a  b\t\tc \n d"}));
    // Across run boundaries the first space of a sequence wins: it stays in the earlier run.
    try testing.expectEqualStrings("foo bar", try collapsed(&.{ "foo ", " bar" }));
    try testing.expectEqualStrings("foo bar", try collapsed(&.{ "foo ", " ", " ", "bar" }));
    // Leading white space is dropped, at the start and after a hard break.
    try testing.expectEqualStrings("a\nb", try collapsed(&.{ "  a", "<br>", "  b" }));
    // A space before a hard break or at the end stays: line layout hangs it.
    try testing.expectEqualStrings("a \nb ", try collapsed(&.{ "a ", "<br>", "b  " }));
    // NBSP and other non-ASCII spaces are text; multi-byte sequences pass through whole.
    try testing.expectEqualStrings("a\u{a0}\u{a0}b \u{3000}c", try collapsed(&.{"a\u{a0}\u{a0}b  \u{3000}c"}));
    // Nothing but white space: nothing.
    try testing.expectEqualStrings("", try collapsed(&.{ " \t", "\n" }));
}
