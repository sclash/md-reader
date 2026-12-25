//! Cursor sync (DESIGN §8): where to scroll so that the block holding nvim's cursor line is in
//! view. Policy (control plane) over one laid-out document; it moves nothing itself. The user
//! chose "minimal + in-block" (M3 task 5):
//!
//! - the target is the top-level block whose source holds the cursor's line (the last block
//!   starting at or before it, so a blank line between blocks belongs to the block above);
//! - a block that fits the viewport is the target whole; a taller one (a long code block or
//!   table) is cut into as many equal bands as it has source lines, and the cursor line's band
//!   is the target, so the view still follows the cursor inside it;
//! - the view moves only when the target isn't fully in view, and then by just enough: the
//!   target's top edge to the viewport's top when it is above, its bottom edge to the
//!   viewport's bottom when it is below;
//! - the first block's target starts at the page's top (its padding included), so line 1 shows
//!   the page as it opens instead of the heading flush with the window's edge.
//!
//! Estimate (200 KiB, ≈ 4 500 lines): two newline counts over at most the whole source
//! (2.6 µs measured for 200 KiB) and a binary search over the top-level blocks: ≈ 3 µs per
//! CURSOR, no allocation.
const std = @import("std");
const md = @import("md");
const layout = @import("layout");
const scroll_anchor = @import("scroll_anchor.zig");

const assert = std.debug.assert;

/// The scroll (1/64 px, from the top of the page as `FrameState.scroll_64`) that keeps line
/// `line` (1-based; past the end means the last line) of `source` in a viewport `view_height_64`
/// tall, now at `scroll_64`. `padding_64` is the page's top padding (the content box's top).
/// The caller clamps the result to the page.
pub fn keepVisible(
    document: *const layout.Document,
    doc: *const md.ir.Doc,
    source: []const u8,
    line: u32,
    padding_64: i32,
    scroll_64: i32,
    view_height_64: i32,
) i32 {
    assert(line >= 1);
    assert(view_height_64 >= 0);
    if (document.laid_count == 0) return scroll_64;
    const offset = lineStart(source, line);
    const index = scroll_anchor.lastStartingBy(document, doc, offset);
    const laid = document.laid[index];
    var top_64 = padding_64 + laid.top_64;
    var bottom_64 = top_64 + laid.height_64;
    if (laid.height_64 > view_height_64) {
        // A block taller than the view: the cursor line's band of it.
        const start = @min(doc.blocks.items(.src_start)[laid.block], offset);
        const end = @max(doc.blocks.items(.src_end)[laid.block], offset);
        const lines = std.mem.count(u8, source[start..@min(end, source.len)], "\n") + 1;
        const before = @min(std.mem.count(u8, source[start..offset], "\n"), lines - 1);
        const height: i64 = laid.height_64;
        const band_top_64: i32 = @intCast(@divFloor(height * @as(i64, @intCast(before)), @as(i64, @intCast(lines))));
        const band_bottom_64: i32 = @intCast(@divFloor(height * @as(i64, @intCast(before + 1)), @as(i64, @intCast(lines))));
        bottom_64 = top_64 + band_bottom_64;
        top_64 += band_top_64;
    }
    // The first block (or its first band): from the page's top.
    if (index == 0 and top_64 == padding_64 + laid.top_64) top_64 = 0;
    assert(top_64 <= bottom_64);
    if (top_64 < scroll_64) return top_64;
    if (bottom_64 > scroll_64 + view_height_64) return bottom_64 - view_height_64;
    return scroll_64;
}

/// The byte offset where 1-based `line` starts; `source.len` past the last line.
pub fn lineStart(source: []const u8, line: u32) u32 {
    assert(line >= 1);
    var start: usize = 0;
    var remaining = line - 1;
    while (remaining > 0) : (remaining -= 1) {
        const newline = std.mem.indexOfScalarPos(u8, source, start, '\n') orelse return @intCast(source.len);
        start = newline + 1;
    }
    return @intCast(start);
}

test "lineStart: 1-based lines, clamped to the end" {
    try std.testing.expectEqual(@as(u32, 0), lineStart("a\nbc\n", 1));
    try std.testing.expectEqual(@as(u32, 2), lineStart("a\nbc\n", 2));
    try std.testing.expectEqual(@as(u32, 5), lineStart("a\nbc\n", 3));
    try std.testing.expectEqual(@as(u32, 5), lineStart("a\nbc\n", 99));
    try std.testing.expectEqual(@as(u32, 0), lineStart("", 4));
}

const document_view = @import("document_view.zig");

/// Lays `source` out at 900 px, 1×, and returns the scroll (whole px) `keepVisible` asks for.
fn scrollFor(system: *document_view.TextSystem, source: []const u8, line: u32, scroll_px: i32, view_px: i32) !i32 {
    var view: document_view.DocumentView = undefined;
    try view.initFromSource(std.testing.io, source);
    defer view.deinit();
    _ = try view.ensureLayout(system, 900, 1);
    const shown = view.shownConst();
    const scroll_64 = keepVisible(&shown.document, &shown.doc, shown.source, line, view.page.padding_64, scroll_px * 64, view_px * 64);
    return @divFloor(scroll_64, 64);
}

test "keepVisible: a block in view stays put; one above or below moves the view by just enough" {
    var system: document_view.TextSystem = undefined;
    try system.init();
    defer system.deinit();
    // "Paragraph i.\n\n" × 40: paragraph i is line 2i + 1, its top 45 + 40·i px, 24 px tall.
    var buffer: [2048]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    for (0..40) |i| try out.print("Paragraph {d}.\n\n", .{i});
    const source = out.buffered();
    // Paragraph 5 (line 11) is in a 400 px view at the top: nothing moves.
    try std.testing.expectEqual(@as(i32, 0), try scrollFor(&system, source, 11, 0, 400));
    // Paragraph 20 (line 41) is below it: its bottom (45 + 800 + 24) comes to the view's bottom.
    try std.testing.expectEqual(@as(i32, 869 - 400), try scrollFor(&system, source, 41, 0, 400));
    // Paragraph 0 (line 1) above the view: the page's top, padding included.
    try std.testing.expectEqual(@as(i32, 0), try scrollFor(&system, source, 1, 1000, 400));
    // Paragraph 3 (line 7) is above a view scrolled to 1000 px: its top comes to the view's top.
    try std.testing.expectEqual(@as(i32, 45 + 120), try scrollFor(&system, source, 7, 1000, 400));
    // The blank line after paragraph 3 (line 8) belongs to it.
    try std.testing.expectEqual(@as(i32, 45 + 120), try scrollFor(&system, source, 8, 1000, 400));
    // Past the last line: the last paragraph.
    try std.testing.expectEqual(@as(i32, 45 + 39 * 40 + 24 - 400), try scrollFor(&system, source, 999, 0, 400));
}

test "keepVisible: footnotes, laid last but starting early, don't capture the last paragraph (M3 review)" {
    var system: document_view.TextSystem = undefined;
    try system.init();
    defer system.deinit();
    // A definition on lines 3–4, then "Paragraph i.\n\n" × 40 from line 5: paragraph 39 is line 83.
    var buffer: [2048]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try out.writeAll("Intro[^1].\n\n[^1]: The note.\n\n");
    for (0..40) |i| try out.print("Paragraph {d}.\n\n", .{i});
    const source = out.buffered();
    var view: document_view.DocumentView = undefined;
    try view.initFromSource(std.testing.io, source);
    defer view.deinit();
    _ = try view.ensureLayout(&system, 900, 1);
    const shown = view.shownConst();
    const laid_count = shown.document.laid_count;
    try std.testing.expectEqual(@as(u32, 42), laid_count); // intro, 40 paragraphs, footnotes
    const offset_last = lineStart(shown.source, 83);
    try std.testing.expectEqual(laid_count - 2, scroll_anchor.lastStartingBy(&shown.document, &shown.doc, offset_last));
    // The definition's own line is in the footnotes section; the intro is the first block.
    try std.testing.expectEqual(laid_count - 1, scroll_anchor.lastStartingBy(&shown.document, &shown.doc, lineStart(shown.source, 3)));
    try std.testing.expectEqual(@as(u32, 0), scroll_anchor.lastStartingBy(&shown.document, &shown.doc, lineStart(shown.source, 2)));
}

test "keepVisible: inside a block taller than the view, the cursor line's band is kept in view" {
    var system: document_view.TextSystem = undefined;
    try system.init();
    defer system.deinit();
    // A 60-line code block (lines 2–61 inside the fences at lines 1 and 62) in a 200 px view.
    var buffer: [2048]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try out.writeAll("```\n");
    for (0..60) |i| try out.print("line {d}\n", .{i});
    try out.writeAll("```\n");
    const source = out.buffered();
    const at_5 = try scrollFor(&system, source, 5, 0, 200);
    const at_50 = try scrollFor(&system, source, 50, 0, 200);
    // Line 5 is in the first view already; line 50 pulls the view down, but not to the block's end.
    try std.testing.expectEqual(@as(i32, 0), at_5);
    try std.testing.expect(at_50 > 0);
    const end = try scrollFor(&system, source, 62, 0, 200);
    try std.testing.expect(at_50 < end);
    // From there, line 45 is still in view (no move), and line 20 is above it (the view goes up).
    try std.testing.expectEqual(at_50, try scrollFor(&system, source, 45, at_50, 200));
    try std.testing.expect(try scrollFor(&system, source, 20, at_50, 200) < at_50);
}

test "keepVisible: cursor lines inside frontmatter map to the metadata card" {
    var system: document_view.TextSystem = undefined;
    try system.init();
    defer system.deinit();
    const source =
        "---\n" ++
        "title: Doc\n" ++
        "tags: [a, b]\n" ++
        "---\n\n" ++
        "# Heading\n\n" ++
        "Paragraph one.\n\n" ++
        "Paragraph two.\n";
    var view: document_view.DocumentView = undefined;
    try view.initFromSource(std.testing.io, source);
    defer view.deinit();
    _ = try view.ensureLayout(&system, 900, 1);
    const shown = view.shownConst();
    try std.testing.expectEqual(@as(u32, 4), shown.document.laid_count); // card, heading, two paragraphs
    // Line 2 is inside the YAML block: its block is the card (laid 0).
    try std.testing.expectEqual(@as(u32, 0), scroll_anchor.lastStartingBy(&shown.document, &shown.doc, lineStart(shown.source, 2)));
    // A later paragraph maps to its own block, not the card.
    try std.testing.expectEqual(@as(u32, 3), scroll_anchor.lastStartingBy(&shown.document, &shown.doc, lineStart(shown.source, 10)));
}
