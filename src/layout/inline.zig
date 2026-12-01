//! Inline content of one leaf block (paragraph, heading, code stand-in, …): its IR runs → one text
//! with styled spans (DESIGN §6) → `lines.layout`. Pure: reads the IR, writes caller-owned
//! scratch. M2 task 5a: fonts and paints per run (bold, italic, monospace code, links); boxes
//! around runs (code backgrounds, underlines, kbd, sup/sub) are task 5b.
//!
//! White space follows CSS `white-space: normal` (`Collapse`): cmark keeps runs of spaces inside a
//! text node and gives soft breaks as their own runs, and GitHub's HTML leaves both to the browser.
const std = @import("std");
const md = @import("md");
const text = @import("text");
const fonts = @import("fonts");
const style = @import("style");
const units = @import("units.zig");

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
    /// Inline `code` shrinks to 85 %, except in headings (`h1 code { font-size: inherit }`).
    code_em: f32 = style.metrics.code_inline.size_em,
    /// Keep white space and line feeds as they are (the code-block stand-in until task 5d).
    preformatted: bool = false,
};

/// Upper bound of the bytes `assemble` writes for `block`, from its runs alone.
pub fn bytesMax(doc: *const ir.Doc, block: ir.Block) u32 {
    var bytes: u32 = 0;
    const kinds = doc.runs.items(.kind)[block.run_start..][0..block.run_len];
    const lens = doc.runs.items(.text_len)[block.run_start..][0..block.run_len];
    for (kinds, lens) |kind, len| bytes += len + generatedBytes(kind);
    return bytes;
}

fn generatedBytes(kind: ir.RunKind) u32 {
    return switch (kind) {
        .soft_break, .hard_break => 1,
        .footnote_ref => 2, // "[" and "]"
        else => 0,
    };
}

/// Scratch for one leaf block's text and spans, sized by `bytesMax` of the largest block.
pub const Scratch = struct {
    text: []u8,
    spans: []lines.Span,
};

/// The text and spans of a block, slices of the scratch.
pub const Assembled = struct {
    text: []const u8,
    spans: []const lines.Span,
};

/// Builds `block`'s text from its runs and one span per change of font, size or paint. The text
/// may be empty (an empty heading, an alert's marker paragraph).
pub fn assemble(doc: *const ir.Doc, block: ir.Block, s: Style, u: units.Units, scratch: Scratch) Assembled {
    assert(scratch.text.len >= bytesMax(doc, block));
    var collapse: Collapse = .{};
    var span_count: u32 = 0;
    for (block.run_start..block.run_start + block.run_len) |index| {
        const run = doc.runs.get(index);
        const start = collapse.len;
        switch (run.kind) {
            .text, .emoji, .image, .math_inline => {
                var bytes = doc.str(run.text_start, run.text_len);
                if (s.preformatted) {
                    // A code block's final line feed ends its last line; it doesn't open another.
                    const last = index + 1 == block.run_start + block.run_len;
                    if (last and bytes.len > 0 and bytes[bytes.len - 1] == '\n') bytes = bytes[0 .. bytes.len - 1];
                    @memcpy(scratch.text[collapse.len..][0..bytes.len], bytes);
                    collapse.len += @intCast(bytes.len);
                } else collapse.append(scratch.text, bytes);
            },
            .soft_break => collapse.append(scratch.text, " "),
            .hard_break => collapse.hardBreak(scratch.text),
            // Task 5b raises it and shrinks it (`sup`); the brackets are GitHub's `::before`/`::after`.
            .footnote_ref => {
                collapse.append(scratch.text, "[");
                collapse.append(scratch.text, doc.str(run.text_start, run.text_len));
                collapse.append(scratch.text, "]");
            },
            .checkbox_unchecked, .checkbox_checked => {}, // Task 5c draws the box.
        }
        if (collapse.len == start) continue;
        const span = spanOf(run, s, u, collapse.len);
        if (span_count > 0 and sameLook(scratch.spans[span_count - 1], span)) {
            scratch.spans[span_count - 1].end = span.end;
        } else {
            scratch.spans[span_count] = span;
            span_count += 1;
        }
    }
    assert(span_count == 0 or scratch.spans[span_count - 1].end == collapse.len);
    return .{ .text = scratch.text[0..collapse.len], .spans = scratch.spans[0..span_count] };
}

fn spanOf(run: ir.Run, s: Style, u: units.Units, end: u32) lines.Span {
    const code = run.style.code or run.style.kbd;
    const bold = s.bold or run.style.bold;
    const italic = run.style.italic;
    const font_css_px = if (run.style.code) s.font_css_px * s.code_em else s.font_css_px;
    const paint: Paint = if (run.style.link or run.kind == .footnote_ref) .fg_accent else s.paint;
    return .{
        .end = end,
        .format = .{
            .family = if (code) .mono else s.family,
            .style = if (bold and italic) .bold_italic else if (bold) .bold else if (italic) .italic else .regular,
        },
        .size_64 = u.fontSize(font_css_px),
        .tag = @intFromEnum(paint),
    };
}

fn sameLook(a: lines.Span, b: lines.Span) bool {
    return std.meta.eql(a.format, b.format) and a.size_64 == b.size_64 and a.tag == b.tag;
}

/// The line box of a block set in `s`: its primary font's content area and the strut.
pub fn strut(faces: *text.FaceTable, s: Style, u: units.Units) lines.Strut {
    const size_64 = u.fontSize(s.font_css_px);
    const font = faces.font(fonts.FontSet.primaryId(s.family, if (s.bold) .bold else .regular));
    return .init(font, size_64, units.lineHeight(size_64, s.line_height));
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
