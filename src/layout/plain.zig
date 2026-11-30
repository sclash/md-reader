//! M1 stand-in for M2's block layout (DESIGN §6): the document as plain-text paragraphs. Blank
//! lines separate paragraphs and whitespace collapses as in CSS `white-space: normal` (what the
//! M2 bridge must also do before layout). Every paragraph is body text at one size; they stack
//! with a fixed gap. M2 replaces this file with `layoutBlock()` over the IR.
//!
//! Memory: one `BoundedArena` per document, reserved at load from the source size and committed
//! on touch. Re-layout (resize, scale change) reuses the same arrays: nothing allocates after `init`.
//! Fault model: a paragraph whose glyphs pass the arrays' bound fails with `error.TooManyGlyphs`
//! (the bounds hold 2 glyphs per byte, as `limits.shape_glyphs_max` does per word). A document
//! taller than `limits.layout_height_px_max` stops at the first paragraph that would pass it, with
//! `error.DocumentTooTall`. After any error the paragraphs laid out before it stay valid
//! (`laidCount`), so a caller can still draw them.
const std = @import("std");
const limits = @import("limits");
const core = @import("core");
const text = @import("text");

const assert = std.debug.assert;
const lines = text.lines;

pub const Style = struct {
    size_64: u32,
    line_height_64: i32,
    /// Space between two paragraphs (GitHub: `p { margin-bottom: 16px }`).
    gap_64: i32,
    strut: lines.Strut,
    positioning: lines.Positioning,
};

/// A laid-out paragraph's slices in the document arrays, and its place in the document.
const Laid = struct {
    glyph_start: u32,
    glyph_end: u32,
    run_start: u32,
    run_end: u32,
    line_start: u32,
    line_end: u32,
    top_64: i32,
    height_64: i32,
};

pub const Document = struct {
    arena: core.BoundedArena,
    /// The collapsed paragraphs, one after another.
    text: []const u8,
    /// Each paragraph's end in `text` (the start is the previous end).
    ends: []const u32,
    scratch: lines.Buffers,
    glyphs: []lines.Glyph,
    runs: []lines.Run,
    lines: []lines.Line,
    laid: []Laid,
    /// Paragraphs laid out by the last `layout`, from the first: all of them unless it failed.
    laid_count: u32 = 0,
    /// Of the laid-out paragraphs, ≤ `limits.layout_height_px_max` px.
    height_64: i32 = 0,

    pub const InitError = core.BoundedArena.InitError || error{ArenaCapacity};
    pub const LayoutError = lines.Error || error{ TooManyGlyphs, DocumentTooTall };

    /// Collapses and splits `source`, then reserves everything layout will need.
    pub fn init(source: []const u8) InitError!Document {
        const glyphs_max: u32 = @intCast(2 * source.len + limits.shape_glyphs_max);
        const bytes: u64 = source.len * (1 + @sizeOf(u32)) + scratchBytes(source.len, glyphs_max) +
            glyphs_max * (@sizeOf(lines.Glyph) + @sizeOf(lines.Line)) +
            (source.len + glyphs_max) * @sizeOf(lines.Run) + source.len * @sizeOf(Laid) + 64 * 1024;
        var arena: core.BoundedArena = try .init(bytes);
        errdefer arena.deinit();
        const allocator = arena.allocator();
        const collapsed = allocator.alloc(u8, source.len) catch return error.ArenaCapacity;
        const ends = allocator.alloc(u32, source.len / 2 + 1) catch return error.ArenaCapacity;
        const split = collapseParagraphs(source, collapsed, ends);
        var longest: u32 = 1;
        var start: u32 = 0;
        for (ends[0..split.paragraphs]) |end| {
            longest = @max(longest, end - start);
            start = end;
        }
        return .{
            .arena = arena,
            .text = collapsed[0..split.bytes],
            .ends = ends[0..split.paragraphs],
            .scratch = lines.Buffers.init(allocator, longest, 2 * longest + limits.shape_glyphs_max) catch return error.ArenaCapacity,
            .glyphs = allocator.alloc(lines.Glyph, glyphs_max) catch return error.ArenaCapacity,
            .runs = allocator.alloc(lines.Run, source.len + glyphs_max) catch return error.ArenaCapacity,
            .lines = allocator.alloc(lines.Line, glyphs_max) catch return error.ArenaCapacity,
            .laid = allocator.alloc(Laid, split.paragraphs) catch return error.ArenaCapacity,
        };
    }

    pub fn deinit(document: *Document) void {
        document.arena.deinit();
        document.* = undefined;
    }

    pub fn paragraphCount(document: *const Document) usize {
        return document.ends.len;
    }

    /// The paragraphs `paragraph` may be asked for: the ones the last `layout` laid out.
    pub fn laidCount(document: *const Document) usize {
        return document.laid_count;
    }

    /// Lays every paragraph out at `width_64` (physical 1/64 px), stacking them from y = 0. Sums are
    /// checked in i64 against `limits.layout_height_px_max` before they're stored (fault model).
    pub fn layout(document: *Document, pipeline: lines.Pipeline, width_64: i32, style: Style) LayoutError!void {
        assert(width_64 > 0);
        document.laid_count = 0;
        document.height_64 = 0;
        const height_max_64: i64 = @as(i64, limits.layout_height_px_max) * 64;
        var glyph_count: u32 = 0;
        var run_count: u32 = 0;
        var line_count: u32 = 0;
        var top_64: i64 = 0;
        var start: u32 = 0;
        for (document.ends, document.laid, 0..) |end, *laid, index| {
            const spans = [_]lines.Span{.{ .end = end - start, .format = .{ .family = .body, .style = .regular }, .size_64 = style.size_64 }};
            const laid_out = lines.layout(pipeline, &document.scratch, document.text[start..end], &spans, width_64, style.strut, style.positioning) catch |err| switch (err) {
                error.ParagraphTooTall => return error.DocumentTooTall,
                else => |other| return other,
            };
            if (glyph_count + laid_out.glyphs.len > document.glyphs.len) return error.TooManyGlyphs;
            const bottom_64 = top_64 + laid_out.height_64;
            if (bottom_64 > height_max_64) return error.DocumentTooTall;
            // Runs and lines index the paragraph's own glyphs and runs, so plain copies stay valid.
            laid.* = .{
                .glyph_start = glyph_count,
                .glyph_end = glyph_count + @as(u32, @intCast(laid_out.glyphs.len)),
                .run_start = run_count,
                .run_end = run_count + @as(u32, @intCast(laid_out.runs.len)),
                .line_start = line_count,
                .line_end = line_count + @as(u32, @intCast(laid_out.lines.len)),
                .top_64 = @intCast(top_64),
                .height_64 = laid_out.height_64,
            };
            @memcpy(document.glyphs[laid.glyph_start..laid.glyph_end], laid_out.glyphs);
            @memcpy(document.runs[laid.run_start..laid.run_end], laid_out.runs);
            @memcpy(document.lines[laid.line_start..laid.line_end], laid_out.lines);
            glyph_count = laid.glyph_end;
            run_count = laid.run_end;
            line_count = laid.line_end;
            document.laid_count = @intCast(index + 1);
            document.height_64 = @intCast(bottom_64);
            top_64 = bottom_64 + style.gap_64;
            start = end;
        }
        assert(document.laid_count == document.ends.len);
    }

    /// The paragraph's layout and its top in the document (after `layout`).
    pub fn paragraph(document: *const Document, index: usize) struct { lines.Paragraph, i32 } {
        assert(index < document.laid_count);
        const laid = document.laid[index];
        return .{ .{
            .glyphs = document.glyphs[laid.glyph_start..laid.glyph_end],
            .runs = document.runs[laid.run_start..laid.run_end],
            .lines = document.lines[laid.line_start..laid.line_end],
            .height_64 = laid.height_64,
        }, laid.top_64 };
    }
};

fn scratchBytes(text_bytes: usize, glyphs_max: u32) u64 {
    // lines.Buffers.init for the longest paragraph, bounded by the whole text, plus alignment.
    const per_byte = 1 + @sizeOf(text.unibreak.LineBreak) + @sizeOf(text.itemize.Word) + @sizeOf(lines.Piece) + @sizeOf(lines.Run);
    const per_glyph = @sizeOf(i64) + @sizeOf(lines.Glyph) + @sizeOf(lines.Run) + @sizeOf(lines.Line);
    return text_bytes * per_byte + @as(u64, glyphs_max) * per_glyph + limits.shape_glyphs_max * @sizeOf(text.hb.Glyph) + 4096;
}

const Split = struct { bytes: u32, paragraphs: u32 };

/// Splits `source` into paragraphs at blank lines and collapses each paragraph's whitespace
/// (space, tab, CR, LF) to single spaces, trimmed at both ends. Writes the paragraphs one after
/// another into `out` and each one's end into `ends`. `out` must be as long as `source`, and
/// `ends` must hold `source.len / 2 + 1` (a paragraph takes at least 2 bytes with its separator).
fn collapseParagraphs(source: []const u8, out: []u8, ends: []u32) Split {
    assert(out.len >= source.len and ends.len >= source.len / 2 + 1);
    var len: u32 = 0;
    var count: u32 = 0;
    var paragraph_start: u32 = 0;
    var pending_space = false;
    var newlines: u32 = 0;
    for (source) |byte| {
        const blank = byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n';
        if (blank) {
            if (byte == '\n') newlines += 1;
            pending_space = len > paragraph_start;
            continue;
        }
        if (newlines >= 2 and len > paragraph_start) {
            ends[count] = len;
            count += 1;
            paragraph_start = len;
            pending_space = false;
        }
        newlines = 0;
        if (pending_space) {
            out[len] = ' ';
            len += 1;
            pending_space = false;
        }
        out[len] = byte;
        len += 1;
    }
    if (len > paragraph_start) {
        ends[count] = len;
        count += 1;
    }
    assert(len <= source.len);
    return .{ .bytes = len, .paragraphs = count };
}

test collapseParagraphs {
    const source = "  One\ttwo\n three  \n\n\n Four\r\n\r\nfive \n";
    var out: [source.len]u8 = undefined;
    var ends: [source.len / 2 + 1]u32 = undefined;
    const split = collapseParagraphs(source, &out, &ends);
    try std.testing.expectEqualStrings("One two threeFourfive", out[0..split.bytes]);
    try std.testing.expectEqualSlices(u32, &.{ 13, 17, 21 }, ends[0..split.paragraphs]);

    const blank = "\n \t\n";
    var out_blank: [blank.len]u8 = undefined;
    var ends_blank: [blank.len / 2 + 1]u32 = undefined;
    try std.testing.expectEqual(Split{ .bytes = 0, .paragraphs = 0 }, collapseParagraphs(blank, &out_blank, &ends_blank));

    // Worst case for `ends`: one-byte paragraphs, each followed by a blank line.
    const dense = "a\n\nb\n\nc";
    var out_dense: [dense.len]u8 = undefined;
    var ends_dense: [dense.len / 2 + 1]u32 = undefined;
    try std.testing.expectEqual(@as(u32, 3), collapseParagraphs(dense, &out_dense, &ends_dense).paragraphs);
}
