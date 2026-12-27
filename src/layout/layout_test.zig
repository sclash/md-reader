//! Layout against Chromium (DESIGN §16): a fixture laid out at 1×, 1.25× and 2× must dump the same
//! boxes as `tools/chrome-boxes.sh` measured on GitHub's HTML for it (tests/reference/*.boxes, from
//! `tools/chrome-boxes.sh --scale S --width 900·S`). Blocks, inline fragments and the vertical
//! position, height and left edge of every text line match to 1/64 px. Widths differ by kerning
//! (DESIGN §18) and get a 1/8 px tolerance. Needs the pinned fonts (`nix develop`), like every text
//! test.
const std = @import("std");
const limits = @import("limits");
const core = @import("core");
const md = @import("md");
const text = @import("text");
const fonts = @import("fonts");
const layout = @import("layout.zig");

const testing = std.testing;

const Fixture = struct {
    set: fonts.FontSet,
    memo: text.FaceMemo,
    faces: text.FaceTable,
    shaper: text.hb.Shaper,
    cache: text.ShapeCache,
    advances: text.AdvanceCache,

    fn init(f: *Fixture) !void {
        text.unibreak.init();
        try f.set.init();
        f.memo = try .init();
        try f.faces.init(&f.set);
        f.shaper = try .init();
        f.cache = try .init(.{});
        f.advances = try .init(.{});
    }

    fn deinit(f: *Fixture) void {
        f.advances.deinit();
        f.cache.deinit();
        f.shaper.deinit();
        f.faces.deinit();
        f.memo.deinit();
        f.set.deinit();
    }

    fn pipeline(f: *Fixture) text.lines.Pipeline {
        return .{ .set = &f.set, .memo = &f.memo, .faces = &f.faces, .shaper = &f.shaper, .cache = &f.cache, .advances = &f.advances };
    }
};

/// A document parsed into the IR (the arenas the IR points at live here: don't move it).
const Parsed = struct {
    parse_arena: core.BoundedArena,
    ir_arena: core.BoundedArena,
    strings: core.BoundedArena,
    doc: md.ir.Doc,

    fn init(p: *Parsed, source: []const u8) !void {
        p.parse_arena = try .init(64 * 1024 * 1024);
        p.ir_arena = try .init(64 * 1024 * 1024);
        p.strings = try .init(16 * 1024 * 1024);
        md.cmark.registerExtensions();
        const parsed = try md.parse.parse(std.testing.io, &p.parse_arena, source);
        p.doc = try md.bridge.buildWithFrontMatter(&p.ir_arena, &p.strings, source, parsed.tree, parsed.front_matter);
    }

    fn deinit(p: *Parsed) void {
        p.doc.deinit();
        p.strings.deinit();
        p.ir_arena.deinit();
        p.parse_arena.deinit();
    }
};

/// Lays `parsed` out in a window `width_px` wide and dumps it as `tools/chrome_boxes.js` does.
fn dump(f: *Fixture, parsed: *const Parsed, width_px: u32, scale: f32, out: *std.Io.Writer) !void {
    var document: layout.Document = try .init(&parsed.doc);
    defer document.deinit();
    const page: layout.Page = .init(width_px, scale);
    try document.layout(&parsed.doc, f.pipeline(), page.content_width_64, scale);
    try out.print("dpr {d} width {d}\n", .{ scale, width_px });
    try layout.dump.write(&document, &parsed.doc, page, out);
}

/// Compares two dumps: every line equal, except the `w=` of a text line or an inline fragment,
/// which may differ by up to `width_tolerance_px`. With `stop`, the comparison ends at the first
/// expected line that starts with it (what a later task lays out), on both sides. Prints every
/// difference before failing.
fn expectBoxes(expected: []const u8, actual: []const u8, width_tolerance_px: f64, stop: ?[]const u8) !void {
    var expected_lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, expected, "\n"), '\n');
    var actual_lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, actual, "\n"), '\n');
    var differences: u32 = 0;
    var number: u32 = 1;
    while (true) : (number += 1) {
        var want = expected_lines.next();
        var got = actual_lines.next();
        if (stop != null and want != null and std.mem.startsWith(u8, want.?, stop.?)) {
            want = null;
            got = null;
        }
        if (want == null and got == null) break;
        if (want != null and got != null and sameBox(want.?, got.?, width_tolerance_px)) continue;
        std.debug.print("line {d}:\n  chromium: {s}\n  ours:     {s}\n", .{ number, want orelse "(none)", got orelse "(none)" });
        differences += 1;
    }
    try testing.expectEqual(@as(u32, 0), differences);
}

fn sameBox(want: []const u8, got: []const u8, width_tolerance_px: f64) bool {
    if (std.mem.eql(u8, want, got)) return true;
    const want_w = std.mem.lastIndexOf(u8, want, " w=") orelse return false;
    const got_w = std.mem.lastIndexOf(u8, got, " w=") orelse return false;
    const inline_tags = [_][]const u8{ "line ", "a ", "code ", "del ", "sup ", "g-emoji ", "input ", "svg ", "img " };
    for (inline_tags) |inline_tag| {
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, want, " "), inline_tag)) break;
    } else return false;
    if (!std.mem.eql(u8, want[0..want_w], got[0..got_w])) return false;
    const a = std.fmt.parseFloat(f64, want[want_w + 3 ..]) catch return false;
    const b = std.fmt.parseFloat(f64, got[got_w + 3 ..]) catch return false;
    return @abs(a - b) <= width_tolerance_px;
}

/// Lays fixture `name` out at 1×, 1.25× and 2× and compares each dump with Chromium's
/// (`tests/reference/<name>@<scale>x.boxes`), up to `stop`.
fn expectFixture(comptime name: []const u8, stop: ?[]const u8) !void {
    return expectFixtureAt(name, stop, true, 0.125);
}

/// `expectFixture` for a fixture whose inline boxes legitimately widen a line (the kbd border).
fn expectFixtureWide(comptime name: []const u8, stop: ?[]const u8) !void {
    return expectFixtureAt(name, stop, true, 8.0);
}

/// `expectFixture`, optionally without the 1× case (a known difference listed in DESIGN §18).
fn expectFixtureAt(comptime name: []const u8, stop: ?[]const u8, comptime at_1x: bool, width_tolerance_px: f64) !void {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var parsed: Parsed = undefined;
    try parsed.init(@embedFile(name ++ ".md"));
    defer parsed.deinit();
    const cases = .{
        .{ 1.0, 900, @embedFile(name ++ "@1x.boxes") },
        .{ 1.25, 1125, @embedFile(name ++ "@1.25x.boxes") },
        .{ 2.0, 1800, @embedFile(name ++ "@2x.boxes") },
    };
    inline for (cases) |case| {
        if (!at_1x and case[0] == 1.0) continue;
        var buffer: [32 * 1024]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buffer);
        try dump(&f, &parsed, case[1], case[0], &out);
        // Kerning differences (DESIGN §18) reach 5/64 px on the longest lines.
        try expectBoxes(case[2], out.buffered(), width_tolerance_px, stop);
    }
}

/// Lays `m5-html.md` out with `details` state and dumps it (the HTML subset's own test: Chromium
/// has no border on the reference `kbd`, so its boxes are not compared line by line).
fn dumpHtml(f: *Fixture, parsed: *const Parsed, states: []const u8, out: *std.Io.Writer, fold_boxes: *u32) !void {
    var document: layout.Document = try .init(&parsed.doc);
    defer document.deinit();
    document.details = .{ .states = states };
    const page: layout.Page = .init(900, 1);
    try document.layout(&parsed.doc, f.pipeline(), page.content_width_64, 1);
    // The boxes under the first `<details>`: its summary, and its content when open.
    const fold = parsed.doc.details.items[0];
    fold_boxes.* = 0;
    for (document.boxes[0..document.counts.boxes]) |box| {
        var at = parsed.doc.blocks.items(.parent)[box.block];
        while (at != md.ir.none and at != 0) : (at = parsed.doc.blocks.items(.parent)[at]) {
            if (at == fold) {
                fold_boxes.* += 1;
                break;
            }
        }
    }
    try out.print("boxes {d}\n", .{document.counts.boxes});
    try layout.dump.write(&document, &parsed.doc, page, out);
}

test "m5-html: the blocks up to the inline kbd's line match Chromium at 1×, 1.25× and 2×" {
    // The kbd's 1 px border widens its line by 4 px, a known difference; the next test checks the
    // kbd and the rest of the HTML subset exactly.
    try expectFixtureWide("m5-html", "  kbd ");
}

test "m5-html: kbd geometry, closed and open details, header cells and aligned cells" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var parsed: Parsed = undefined;
    try parsed.init(@embedFile("m5-html.md"));
    defer parsed.deinit();

    var states: [limits.details_max]u8 = @splat(0);
    var buffer: [64 * 1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    var before: u32 = 0;
    try dumpHtml(&f, &parsed, &states, &out, &before);
    const closed = out.buffered();
    // `kbd`: 11 px mono, 4 px padding, 1 px border and the inset shadow's 1 px extra. Chrome's
    // box is 36×18 at x=95, y=116.3125; the border widens it by 2 and lifts it 1 px.
    try testing.expect(std.mem.indexOf(u8, closed, "kbd y=115.3125 h=20 x=95 w=38") != null);
    try testing.expect(std.mem.indexOf(u8, closed, "kbd y=115.3125 h=20 x=142 w=17") != null);
    // `sub`/`sup` are 75 % and shifted; the kbd borders move them 4 px right of Chromium's boxes.
    try testing.expect(std.mem.indexOf(u8, closed, "sub y=119.59375 h=17 x=179 w=7") != null);
    try testing.expect(std.mem.indexOf(u8, closed, "sup y=110.59375 h=17 x=214 w=7") != null);
    // The summary's marker (a list-item bullet) is a 16.9375 px left padding.
    try testing.expect(std.mem.indexOf(u8, closed, "line y=283.984375 h=22 x=61.9375 w=105") != null);
    // The first row's cells are `th`; the last row's second cell is right-aligned.
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, closed, "th "));
    try testing.expectEqual(@as(usize, 4), std.mem.count(u8, closed, "td "));
    try testing.expect(std.mem.indexOf(u8, closed, "line y=468.984375 h=22 x=166 w=9") != null);

    // The first `<details>` is closed: only its summary is a box. Opening it adds its paragraph.
    try testing.expectEqual(@as(u32, 1), before);
    states[0] = 1;
    out = .fixed(&buffer);
    var after: u32 = 0;
    try dumpHtml(&f, &parsed, &states, &out, &after);
    const opened = out.buffered();
    try testing.expectEqual(@as(u32, 2), after);
    try testing.expect(std.mem.indexOf(u8, opened, "boxes ") != null);
    // Opening moves the second details down by the paragraph's 24 px.
    try testing.expect(std.mem.indexOf(u8, opened, "details y=346.984375") != null);
}

test "m2-blocks: boxes and text lines match Chromium's at 1×, 1.25× and 2×" {
    try expectFixture("m2-blocks", null);
}

test "m2-inline: code, links, strikes, footnote refs and emoji match Chromium's at 1×, 1.25× and 2×" {
    try expectFixture("m2-inline", null);
}

test "m2-decorations: code under del, strong and links matches Chromium's boxes at 1×, 1.25× and 2×" {
    try expectFixture("m2-decorations", null);
}

test "m2-lists: markers' boxes, tight and loose items, nesting and task checkboxes match Chromium's at 1×, 1.25× and 2×" {
    try expectFixture("m2-lists", null);
}

test "m2-code: code blocks (no wrap, tab stops, blank lines, empty) match Chromium's at 1×, 1.25× and 2×" {
    try expectFixture("m2-code", null);
}

test "m2-footnotes: the section, its list, back-links and a footnote ending in a block match Chromium's at 1×, 1.25× and 2×" {
    try expectFixture("m2-footnotes", null);
}

test "m2-alerts: title rows (octicon, medium weight), rules and content match Chromium's at 1×, 1.25× and 2×" {
    try expectFixture("m2-alerts", null);
}

test "each text keeps its rendered bytes: collapsed, markers and alert titles included (search reads them)" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var parsed: Parsed = undefined;
    try parsed.init("A *b*   c\nd `e`\n\n3. item\n\n> [!NOTE]\n> body\n");
    defer parsed.deinit();
    var document: layout.Document = try .init(&parsed.doc);
    defer document.deinit();
    const page: layout.Page = .init(900, 1);
    try document.layout(&parsed.doc, f.pipeline(), page.content_width_64, 1);
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(testing.allocator);
    for (0..document.counts.texts) |index| {
        const t = document.texts[index];
        const bytes = document.textBytes(@intCast(index));
        // Every glyph's cluster is inside its text's bytes.
        for (document.glyphs[t.glyph_start..t.glyph_end]) |glyph| try testing.expect(glyph.cluster < bytes.len);
        try all.appendSlice(testing.allocator, bytes);
        try all.append(testing.allocator, '|');
    }
    // Whitespace collapsed, the soft break a space; the marker and the alert's title are texts too.
    // A marker is stored after its item's first text (placed from that text's first line).
    try testing.expectEqualStrings("A b c d e|item|3. |Note|body|", all.items);
    try testing.expectEqual(document.counts.chars, @as(u32, @intCast(all.items.len - document.counts.texts)));
}

test "layout stops at the height limit and keeps the blocks before it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var parsed: Parsed = undefined;
    try parsed.init("one\n\ntwo\n\nthree");
    defer parsed.deinit();
    var document: layout.Document = try .init(&parsed.doc);
    defer document.deinit();
    // 24 px lines and 16 px gaps: "two" ends at 64 px, "three" would end at 104.
    try testing.expectError(error.DocumentTooTall, document.layoutUpTo(&parsed.doc, f.pipeline(), 900 * 64, 1, 100, null));
    try testing.expectEqual(@as(u32, 2), document.laid_count);
    try testing.expectEqual(@as(i32, 64 * 64), document.height_64);
    // The full limit lays out all three again, and the binary search finds each block.
    try document.layout(&parsed.doc, f.pipeline(), 900 * 64, 1);
    try testing.expectEqual(@as(u32, 3), document.laid_count);
    try testing.expectEqual(@as(u32, 0), document.firstBelow(0));
    try testing.expectEqual(@as(u32, 1), document.firstBelow(24 * 64));
    try testing.expectEqual(@as(u32, 2), document.firstBelow(64 * 64));
    try testing.expectEqual(@as(u32, 3), document.firstBelow(104 * 64));
}

test "viewport-first layout: estimates for off-screen blocks, refinement converges to the full layout" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(testing.allocator);
    var count: u32 = 0;
    while (source.items.len < limits.layout_viewport_first_bytes_min + 8 * 1024) : (count += 1) {
        var line: [512]u8 = undefined;
        const paragraph = try std.fmt.bufPrint(&line, "Paragraph {d}. The quick brown fox jumps over the lazy dog while a markdown reader lays out the visible viewport first and estimates the heights of the blocks far above and below, refining them in the background as the reader scrolls through a large document. {d}\n\n", .{ count, count });
        try source.appendSlice(testing.allocator, paragraph);
    }
    try testing.expect(source.items.len >= limits.layout_viewport_first_bytes_min);
    var parsed: Parsed = undefined;
    try parsed.init(source.items);
    defer parsed.deinit();
    const width_64 = layout.Page.init(900, 1).content_width_64;

    var full: layout.Document = try .init(&parsed.doc);
    defer full.deinit();
    try full.layout(&parsed.doc, f.pipeline(), width_64, 1);
    try testing.expect(full.laid_count > 100);

    var document: layout.Document = try .init(&parsed.doc);
    defer document.deinit();
    try document.layoutViewport(&parsed.doc, f.pipeline(), width_64, 1, .{ .top_64 = 0, .height_64 = 800 * 64 });
    try testing.expect(document.viewport_first);
    try testing.expectEqual(full.laid_count, document.laid_count);
    try testing.expect(document.estimated_count > 0);
    // The first screen's blocks are laid out now; the last ones are still estimates.
    try testing.expect(!document.laid[0].estimated);
    try testing.expect(document.laid[document.laid_count - 1].estimated);
    try testing.expectEqual(full.laid[0].height_64, document.laid[0].height_64);

    // Jump into the middle (an estimated region): refinement lays that block out out of order,
    // keeps texts in document order, and leaves the rest estimated for the next slice.
    const middle = document.laid_count / 2;
    const focus: layout.Document.Focus = .{ .top_64 = document.laid[middle].top_64, .height_64 = 400 * 64 };
    const jumped = try document.refine(&parsed.doc, f.pipeline(), width_64, 1, focus, 8);
    try testing.expect(jumped.refined > 0 and jumped.remaining > 0);
    try testing.expect(!document.laid[middle].estimated);
    try testing.expectEqual(full.laid[middle].height_64, document.laid[middle].height_64);

    // Finish the background refinement.
    var rounds: u32 = 0;
    while (document.estimated_count > 0) : (rounds += 1) {
        try testing.expect(rounds < 10_000);
        _ = try document.refine(&parsed.doc, f.pipeline(), width_64, 1, focus, 128);
    }
    try testing.expectEqual(@as(u32, 0), document.estimated_count);
    try testing.expectEqual(full.laid_count, document.laid_count);
    try testing.expectEqual(full.height_64, document.height_64);
    for (document.laid[0..document.laid_count], full.laid[0..full.laid_count]) |a, b| {
        try testing.expect(!a.estimated);
        try testing.expectEqual(b.top_64, a.top_64);
        try testing.expectEqual(b.height_64, a.height_64);
    }
    try testing.expectEqual(full.counts.texts, document.counts.texts);
    for (0..full.counts.texts) |index| {
        try testing.expectEqualStrings(full.textBytes(@intCast(index)), document.textBytes(@intCast(index)));
    }
    var full_dump: std.Io.Writer.Allocating = .init(testing.allocator);
    defer full_dump.deinit();
    try layout.dump.write(&full, &parsed.doc, .init(900, 1), &full_dump.writer);
    var refined_dump: std.Io.Writer.Allocating = .init(testing.allocator);
    defer refined_dump.deinit();
    try layout.dump.write(&document, &parsed.doc, .init(900, 1), &refined_dump.writer);
    try testing.expectEqualStrings(full_dump.written(), refined_dump.written());

    // A new layout reusing the refined one copies every block and lays none out again.
    var next: layout.Document = try .init(&parsed.doc);
    defer next.deinit();
    try next.layoutViewportReusing(&parsed.doc, f.pipeline(), width_64, 1, .{ .top_64 = 0, .height_64 = 800 * 64 }, &document);
    try testing.expectEqual(@as(u32, 0), next.estimated_count);
    try testing.expectEqual(full.laid_count, next.memo_hits);
    try testing.expectEqual(full.height_64, next.height_64);
}

test "containers past the nesting limit are laid out flat" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // Twice as many `>` as the limit allows, then a paragraph: it is still laid out, at the limit's
    // indent, and the recursion stays bounded.
    const depth = 2 * limits.layout_nesting_max;
    var source: [2 * depth + 4]u8 = undefined;
    for (0..depth) |level| @memcpy(source[2 * level ..][0..2], "> ");
    @memcpy(source[2 * depth ..], "deep");
    var parsed: Parsed = undefined;
    try parsed.init(&source);
    defer parsed.deinit();
    var document: layout.Document = try .init(&parsed.doc);
    defer document.deinit();
    try document.layout(&parsed.doc, f.pipeline(), 100_000 * 64, 1);
    try testing.expectEqual(@as(u32, 1), document.counts.texts);
    try testing.expectEqual(@as(i32, 24 * 64), document.height_64);
    // Each quote level indents by its 4 px border and 16 px padding, up to the limit: the quote at
    // the last level still has its box; only its subtree is flat.
    const indent_64 = limits.layout_nesting_max * 20 * 64;
    try testing.expectEqual(@as(i32, indent_64), document.texts[0].x_64);
}

test "math: inline, display and fenced expressions emit marker texts with glyphs" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var parsed: Parsed = undefined;
    try parsed.init("# Math\n\nInline $x^2 + \\frac{1}{2}$ and display $$\\sum_{i=1}^{n} i$$.\n\n$$\\int_0^1 x \\, dx$$\n\n```math\n\\sqrt{x}\n```\n");
    defer parsed.deinit();
    var document: layout.Document = try .init(&parsed.doc);
    defer document.deinit();
    try document.layout(&parsed.doc, f.pipeline(), 900 * 64, 1);

    var markers: u32 = 0;
    var glyphs: u32 = 0;
    for (document.texts[0..document.counts.texts]) |t| {
        if (!t.marker) continue;
        markers += 1;
        glyphs += t.glyph_end - t.glyph_start;
    }
    try testing.expectEqual(@as(u32, 4), markers); // inline, two displays and the fence
    try testing.expect(glyphs >= 10);
    // The display paragraph's only content is the atomic math box: its line is centred.
    var centred: u32 = 0;
    for (document.texts[0..document.counts.texts], 0..) |t, index| {
        if (t.marker) continue;
        const paragraph = document.paragraph(@intCast(index));
        if (paragraph.lines.len == 1 and paragraph.glyphs.len == 1 and paragraph.glyphs[0].id == text.lines.Glyph.hidden) {
            try testing.expect(paragraph.lines[0].x_64 > 0);
            centred += 1;
        }
    }
    try testing.expect(centred >= 2); // the $$ paragraph and the fence
    var math_rules: u32 = 0;
    for (document.rects[0..document.counts.rects]) |rect| {
        if (rect.fill == .fg_default and rect.height_64 <= 2 * 64 and rect.width_64 > 0) math_rules += 1;
    }
    try testing.expect(math_rules >= 1); // the fraction bar
}

test "math: memo reuse copies a refused expression's error range" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var parsed: Parsed = undefined;
    try parsed.init("Before $\\unknown{x}$ after.\n\nOther paragraph.\n");
    defer parsed.deinit();
    var previous: layout.Document = try .init(&parsed.doc);
    defer previous.deinit();
    try previous.layout(&parsed.doc, f.pipeline(), 900 * 64, 1);
    try testing.expectEqual(@as(u32, 1), previous.counts.math_errors);

    var reused: layout.Document = try .init(&parsed.doc);
    defer reused.deinit();
    try reused.layoutReusing(&parsed.doc, f.pipeline(), 900 * 64, 1, &previous);
    try testing.expect(reused.memo_hits > 0);
    try testing.expectEqual(previous.counts.math_errors, reused.counts.math_errors);
    const error_ = reused.math_errors[0];
    try testing.expectEqual(@as(u32, 0), error_.text);
    try testing.expectEqual(layout.document.MathErrorKind.parse, reused.mathErrorAt(error_.text, error_.start).?);
}

test "math: a refused expression renders its source in the caution colour" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var parsed: Parsed = undefined;
    try parsed.init("Before $\\unknown{x}$ after.\n");
    defer parsed.deinit();
    var document: layout.Document = try .init(&parsed.doc);
    defer document.deinit();
    try document.layout(&parsed.doc, f.pipeline(), 900 * 64, 1);
    const main = document.texts[0];
    try testing.expect(main.glyph_end > main.glyph_start); // "Before " and " after." are text
    var markers: u32 = 0;
    for (document.texts[0..document.counts.texts]) |t| {
        if (t.marker) markers += 1;
    }
    try testing.expectEqual(@as(u32, 0), markers); // no math box: the source stays in the flow
    try testing.expect(std.mem.indexOf(u8, document.textBytes(0), "\\unknown{x}") != null);
    const at = std.mem.indexOf(u8, document.textBytes(0), "\\unknown{x}").?;
    try testing.expectEqual(layout.document.MathErrorKind.parse, document.mathErrorAt(0, @intCast(at)).?);
    try testing.expect(document.mathErrorAt(0, 0) == null);
}

test "images: a reserved box, a label, a broken border and hint targets (M5 task 1b)" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var parsed: Parsed = undefined;
    try parsed.init("a ![logo](assets/logo.png) b\n\n![gone](gone.png)\n\n![todo](later.png)\n");
    defer parsed.deinit();
    var document: layout.Document = try .init(&parsed.doc);
    defer document.deinit();
    const entries = [_]layout.images.Entry{
        .{ .status = .ready, .intrinsic = .{ .width_css_px = 120, .height_css_px = 60 } },
        .{ .status = .missing, .intrinsic = .{ .width_css_px = 40, .height_css_px = 20 } },
        .{}, // pending: no size
    };
    document.images = .{ .entries = &entries, .generation = 1 };
    const page: layout.Page = .init(900, 1);
    try document.layout(&parsed.doc, f.pipeline(), page.content_width_64, 1);

    // Three image fragments, in document order, one per image.
    var seen: u32 = 0;
    for (document.fragments[0..document.counts.fragments]) |fragment| {
        if (fragment.kind != .image) continue;
        seen += 1;
        try testing.expectEqual(@as(u32, 0x2000_0000 | (seen - 1)), fragment.key);
        try testing.expect(fragment.width_64 > 0 and fragment.height_64 > 0);
    }
    try testing.expectEqual(@as(u32, 3), seen);
    // The first two boxes come from the table; the third hugs its label.
    const intrinsic = for (document.fragments[0..document.counts.fragments]) |fragment| {
        if (fragment.kind == .image and fragment.key == 0x2000_0000) break fragment;
    } else unreachable;
    try testing.expectEqual(@as(i32, 120 * 64), intrinsic.width_64);
    try testing.expectEqual(@as(i32, 60 * 64), intrinsic.height_64);

    // One placeholder rect per image, and the broken one has the danger border.
    var rects: u32 = 0;
    var dangerous: u32 = 0;
    for (document.rects[0..document.counts.rects]) |rect| {
        if (rect.fill != .bg_muted) continue;
        rects += 1;
        if (rect.border_paint == .border_danger_emphasis) dangerous += 1;
        try testing.expectEqual(@as(i32, 64), rect.border_64); // 1 px
        try testing.expectEqual(@as(i32, 6 * 64), rect.radius_64);
    }
    try testing.expectEqual(@as(u32, 3), rects);
    try testing.expectEqual(@as(u32, 1), dangerous);

    // Each label is a marker (search and yank skip it) with the alt text, source and reason.
    var labels: u32 = 0;
    var saw_missing = false;
    for (0..document.counts.texts) |index| {
        if (!document.texts[index].marker) continue;
        labels += 1;
        const bytes = document.textBytes(@intCast(index));
        if (std.mem.indexOf(u8, bytes, "logo") != null) try testing.expect(std.mem.indexOf(u8, bytes, "assets/logo.png") != null);
        if (std.mem.indexOf(u8, bytes, "gone") != null) {
            try testing.expect(std.mem.indexOf(u8, bytes, "missing") != null);
            saw_missing = true;
        }
    }
    try testing.expectEqual(@as(u32, 3), labels);
    try testing.expect(saw_missing);

    // Hints see each image once; the broken one carries its reason to the status line.
    var targets: [16]layout.hints.Target = undefined;
    const collected = layout.hints.collect(&document, &parsed.doc, .{ .top_64 = 0, .bottom_64 = 100_000 }, &targets);
    var image_targets: u32 = 0;
    var missing_target: ?layout.hints.Target = null;
    for (targets[0..collected.count]) |target| {
        if (target.kind != .image) continue;
        image_targets += 1;
        if (target.index == 1) missing_target = target;
    }
    try testing.expectEqual(@as(u32, 3), image_targets);
    try testing.expectEqual(layout.images.Status.missing, missing_target.?.image_status);
}

test "images: a drawable entry leaves no placeholder and no label (M5 task 1c)" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var parsed: Parsed = undefined;
    try parsed.init("![logo](assets/logo.png)\n");
    defer parsed.deinit();
    var document: layout.Document = try .init(&parsed.doc);
    defer document.deinit();
    const entries = [_]layout.images.Entry{
        .{ .status = .ready, .intrinsic = .{ .width_css_px = 120, .height_css_px = 60 }, .drawable = true },
    };
    document.images = .{ .entries = &entries, .generation = 1 };
    try document.layout(&parsed.doc, f.pipeline(), 100_000 * 64, 1);
    // The fragment still carries the image index for the renderer's texture slot.
    var image_fragments: u32 = 0;
    for (document.fragments[0..document.counts.fragments]) |fragment| {
        if (fragment.kind != .image) continue;
        image_fragments += 1;
        try testing.expectEqual(@as(u32, 0), fragment.image);
    }
    try testing.expectEqual(@as(u32, 1), image_fragments);
    // The texture covers the box: no grey placeholder, no centred alt/source label.
    for (document.rects[0..document.counts.rects]) |rect| try testing.expect(rect.fill != .bg_muted);
    for (0..document.counts.texts) |index| try testing.expect(!document.texts[index].marker);
}

test "images: a theme-only entry hidden at this scheme leaves no box, label or fragment (M5 task 5)" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var parsed: Parsed = undefined;
    try parsed.init("before ![off](a.png) after\n\n![only](b.png)\n\nend\n");
    defer parsed.deinit();
    var document: layout.Document = try .init(&parsed.doc);
    defer document.deinit();
    const entries = [_]layout.images.Entry{
        .{ .status = .hidden },
        .{ .status = .hidden },
    };
    document.images = .{ .entries = &entries, .generation = 1 };
    try document.layout(&parsed.doc, f.pipeline(), 100_000 * 64, 1);

    for (document.fragments[0..document.counts.fragments]) |fragment| try testing.expect(fragment.kind != .image);
    for (document.rects[0..document.counts.rects]) |rect| try testing.expect(rect.fill != .bg_muted);
    for (0..document.counts.texts) |index| try testing.expect(!document.texts[index].marker);
    // The image-only paragraph is empty: it has no line box of its own, only its margins.
    var found_before_after = false;
    var found_end = false;
    for (0..document.counts.texts) |index| {
        const bytes = document.textBytes(@intCast(index));
        if (std.mem.indexOf(u8, bytes, "before after") != null) found_before_after = true;
        if (std.mem.eql(u8, bytes, "end")) found_end = true;
    }
    try testing.expect(found_before_after and found_end);
}

test "images: a new image generation stops memo reuse (M5 task 1c)" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var parsed: Parsed = undefined;
    try parsed.init("![logo](assets/logo.png)\n\nrest\n");
    defer parsed.deinit();
    const old_entries = [_]layout.images.Entry{
        .{ .status = .ready, .intrinsic = .{ .width_css_px = 120, .height_css_px = 60 } },
    };
    var previous: layout.Document = try .init(&parsed.doc);
    defer previous.deinit();
    previous.images = .{ .entries = &old_entries, .generation = 1 };
    try previous.layout(&parsed.doc, f.pipeline(), 100_000 * 64, 1);
    const new_entries = [_]layout.images.Entry{
        .{ .status = .ready, .intrinsic = .{ .width_css_px = 60, .height_css_px = 30 } },
    };
    var fresh: layout.Document = try .init(&parsed.doc);
    defer fresh.deinit();
    fresh.images = .{ .entries = &new_entries, .generation = 2 };
    try fresh.layout(&parsed.doc, f.pipeline(), 100_000 * 64, 1);
    var reused: layout.Document = try .init(&parsed.doc);
    defer reused.deinit();
    reused.images = .{ .entries = &new_entries, .generation = 2 };
    try reused.layoutReusing(&parsed.doc, f.pipeline(), 100_000 * 64, 1, &previous);
    try testing.expectEqual(@as(u32, 0), reused.memo_hits); // The image box changed: nothing reused.
    try expectSameLayout(&fresh, &reused);
    const fragment = for (fresh.fragments[0..fresh.counts.fragments]) |candidate| {
        if (candidate.kind == .image) break candidate;
    } else unreachable;
    try testing.expectEqual(@as(i32, 60 * 64), fragment.width_64);
    try testing.expectEqual(@as(i32, 30 * 64), fragment.height_64);
}

test "images: an image in a table cell carries the table's scroll clip (M5 task 1c)" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var parsed: Parsed = undefined;
    try parsed.init("| a |\n|---|\n| ![x](x.png) |\n");
    defer parsed.deinit();
    var document: layout.Document = try .init(&parsed.doc);
    defer document.deinit();
    const entries = [_]layout.images.Entry{
        .{ .status = .ready, .intrinsic = .{ .width_css_px = 20, .height_css_px = 20 } },
    };
    document.images = .{ .entries = &entries, .generation = 1 };
    try document.layout(&parsed.doc, f.pipeline(), 900 * 64, 1);
    const fragment = for (document.fragments[0..document.counts.fragments]) |candidate| {
        if (candidate.kind == .image) break candidate;
    } else unreachable;
    try testing.expect(fragment.clip != layout.document.Text.no_clip);
    const clip = document.clips[fragment.clip];
    try testing.expect(clip.width_64 > 0 and clip.height_64 > 0);
}

test "images: memo reuse rebases an image's table index (a new image above)" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const page: layout.Page = .init(900, 1);
    const entries = [_]layout.images.Entry{ .{}, .{} };
    const table: layout.images.Table = .{ .entries = &entries, .generation = 1 };
    var before: Parsed = undefined;
    try before.init("![logo](a.png)\n\nrest\n");
    defer before.deinit();
    var previous: layout.Document = try .init(&before.doc);
    defer previous.deinit();
    previous.images = table;
    try previous.layout(&before.doc, f.pipeline(), page.content_width_64, 1);
    var after: Parsed = undefined;
    try after.init("![top](t.png)\n\n![logo](a.png)\n\nrest\n");
    defer after.deinit();
    var fresh: layout.Document = try .init(&after.doc);
    defer fresh.deinit();
    fresh.images = table;
    try fresh.layout(&after.doc, f.pipeline(), page.content_width_64, 1);
    var reused: layout.Document = try .init(&after.doc);
    defer reused.deinit();
    reused.images = table;
    try reused.layoutReusing(&after.doc, f.pipeline(), page.content_width_64, 1, &previous);
    try testing.expect(reused.memo_hits > 0); // The logo block was reused, not laid out again.
    try expectSameLayout(&fresh, &reused);
    // The reused logo block's fragment now names image 1, not the index it had when laid out.
    var renamed = false;
    for (reused.fragments[0..reused.counts.fragments]) |fragment| {
        if (fragment.kind == .image and fragment.key == (layout.inline_text.Info.image_key_bit | 1)) {
            renamed = true;
            try testing.expectEqual(@as(u32, 1), fragment.image); // The renderer's table index moved too.
        }
    }
    try testing.expect(renamed);
}

test "m2-tables: column widths, collapsed borders, alignment, overflow and short rows match Chromium's at 1×, 1.25× and 2×" {
    // At 1× the headers need hinted advances (ADR-031): Chrome's light-hinted SemiBold `t` is
    // 7 px where the rounded linear advance is 6, which made the header columns 1 px narrow.
    try expectFixture("m2-tables", null);
}

test "m1-mixed-scripts: Hangul, kana and emoji lines match Chromium's at 1×, 1.25× and 2×" {
    // Before ADR-033 the Hangul lines were 2.2–4.8 px wide of Chrome's above 1×: Noto Sans CJK is a
    // system fallback face, which Chrome advances by whole pixels at every scale.
    try expectFixture("m1-mixed-scripts", null);
}

test "m2-fallback: fallback faces advance by whole pixels at every scale, hinted for TrueType, rounded linear for CFF" {
    try expectFixture("m2-fallback", null);
}

// --- M2 review regressions: each input is the reviewer's probe ---

/// Lays `source` out at `width_px` and `scale` in a fresh document; returns it for inspection.
fn layOut(f: *Fixture, parsed: *Parsed, source: []const u8, width_px: u32, scale: f32) !layout.Document {
    try parsed.init(source);
    errdefer parsed.deinit();
    var document: layout.Document = try .init(&parsed.doc);
    errdefer document.deinit();
    const page: layout.Page = .init(width_px, scale);
    try document.layout(&parsed.doc, f.pipeline(), page.content_width_64, scale);
    return document;
}

test "footnotes ending in a heading or code block: each takes a marker, its text and a back-link line" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // 4 such footnotes overflowed `texts` (sized one per block): a panic, or memory corruption
    // in ReleaseSmall.
    for ([_][]const u8{ "# h", "```\n    code\n    ```" }) |last_child| { // continuation lines indented into the footnote
        var source: std.ArrayList(u8) = .empty;
        defer source.deinit(testing.allocator);
        try source.appendSlice(testing.allocator, "a[^1][^2][^3][^4][^5][^6]\n");
        for (1..7) |n| try source.print(testing.allocator, "\n[^{d}]: {s}\n", .{ n, last_child });
        var parsed: Parsed = undefined;
        var document = try layOut(&f, &parsed, source.items, 900, 1);
        defer parsed.deinit();
        defer document.deinit();
        try testing.expect(document.counts.texts <= document.texts.len);
        try testing.expectEqual(@as(u32, 1 + 3 * 6), document.counts.texts);
    }
}

test "images: y replaces a reserved image's placeholder with its alt text" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var parsed: Parsed = undefined;
    try parsed.init("before ![logo](assets/logo.png) after\n");
    defer parsed.deinit();
    var document: layout.Document = try .init(&parsed.doc);
    defer document.deinit();
    const entries = [_]layout.images.Entry{
        .{ .status = .ready, .intrinsic = .{ .width_css_px = 120, .height_css_px = 60 } },
    };
    document.images = .{ .entries = &entries, .generation = 1 };
    try document.layout(&parsed.doc, f.pipeline(), 900 * 64, 1);
    var found: ?u32 = null;
    for (0..document.counts.texts) |index| {
        if (std.mem.indexOf(u8, document.textBytes(@intCast(index)), "before") != null) {
            found = @intCast(index);
            break;
        }
    }
    const index = found orelse return error.TestExpectedEqual;
    const length = document.textBytes(index).len;
    var out: [128]u8 = undefined;
    const range: layout.selection.Range = .{
        .start = .{ .text = index, .byte = 0 },
        .end = .{ .text = index, .byte = @intCast(length) },
    };
    const copied = try layout.yank.renderedText(&parsed.doc, &document, range, &out);
    try testing.expectEqualStrings("before logo after", copied);
}

test "a tight footnote item's nested bullet list sits inline after its text on its last-line baseline" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const source =
        "# Nested footnote list\n\n" ++
        "A footnote with a nested list[^1].\n\n" ++
        "[^1]: Intro text before the list:\n\n" ++
        "    - first item\n" ++
        "        - nested one\n" ++
        "        - nested two\n" ++
        "    - second item\n";
    var parsed: Parsed = undefined;
    var document = try layOut(&f, &parsed, source, 900, 1);
    defer parsed.deinit();
    defer document.deinit();
    var bullet_boxes: [2]@TypeOf(document.boxes[0]) = undefined;
    var bullet_count: usize = 0;
    var first_item_box: ?@TypeOf(document.boxes[0]) = null;
    for (document.boxes[0..document.counts.boxes]) |box| {
        if (parsed.doc.blocks.items(.kind)[box.block] == .list and
            !parsed.doc.lists.items(.ordered)[parsed.doc.blocks.items(.attr)[box.block]])
        {
            if (bullet_count < bullet_boxes.len) bullet_boxes[bullet_count] = box;
            bullet_count += 1;
        } else if (parsed.doc.blocks.items(.kind)[box.block] == .item and first_item_box == null and
            bullet_count > 0 and box.depth == bullet_boxes[0].depth + 1)
        {
            first_item_box = box;
        }
    }
    try testing.expectEqual(@as(usize, 2), bullet_count);
    const outer = bullet_boxes[0];
    const nested = bullet_boxes[1];
    const first_item = first_item_box orelse return error.TestExpectedEqual;
    // GitHub's Chromium boxes at 900 px: outer ul w147 h76, first li w131 h55, nested ul
    // x=130 (69 px into the outer ul) y=+16 w78 h39, on the item's text line (y aligned with its
    // second line), not stacked below it.
    try testing.expectEqual(@as(i32, 147 * 64), outer.width_64);
    try testing.expectEqual(@as(i32, 76 * 64), outer.height_64);
    try testing.expectEqual(@as(i32, 131 * 64), first_item.width_64);
    try testing.expectEqual(@as(i32, 55 * 64), first_item.height_64);
    try testing.expectEqual(@as(i32, 69 * 64), nested.x_64 - outer.x_64);
    try testing.expectEqual(@as(i32, 16 * 64), nested.y_64 - outer.y_64);
    try testing.expectEqual(@as(i32, 78 * 64), nested.width_64);
    try testing.expectEqual(@as(i32, 39 * 64), nested.height_64);
}

test ":set wrap soft-wraps a code block, and changing it invalidates memo reuse" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(testing.allocator);
    try source.appendSlice(testing.allocator, "```zig\nlet long = ");
    for (0..120) |_| try source.appendSlice(testing.allocator, "word ");
    try source.appendSlice(testing.allocator, "\n```\n");
    var parsed: Parsed = undefined;
    try parsed.init(source.items);
    defer parsed.deinit();
    const page: layout.Page = .init(900, 1);
    var plain: layout.Document = try .init(&parsed.doc);
    defer plain.deinit();
    try plain.layout(&parsed.doc, f.pipeline(), page.content_width_64, 1);
    const plain_box = for (plain.boxes[0..plain.counts.boxes]) |box| {
        if (parsed.doc.blocks.items(.kind)[box.block] == .code) break box;
    } else return error.TestExpectedEqual;
    const plain_lines = plain.paragraph(plain_box.text).lines.len;
    try testing.expectEqual(@as(usize, 1), plain_lines);

    var wrapped: layout.Document = try .init(&parsed.doc);
    defer wrapped.deinit();
    wrapped.wrap_code = true;
    try wrapped.layout(&parsed.doc, f.pipeline(), page.content_width_64, 1);
    const wrapped_box = for (wrapped.boxes[0..wrapped.counts.boxes]) |box| {
        if (parsed.doc.blocks.items(.kind)[box.block] == .code) break box;
    } else return error.TestExpectedEqual;
    const wrapped_lines = wrapped.paragraph(wrapped_box.text).lines.len;
    try testing.expect(wrapped_lines > plain_lines);
    try testing.expect(wrapped_box.height_64 > plain_box.height_64);
    const content_width_64 = wrapped_box.width_64 - 2 * layout.units.Units.init(1).length(16);
    for (wrapped.paragraph(wrapped_box.text).lines) |line| {
        try testing.expect(line.width_64 <= content_width_64);
    }

    var reused: layout.Document = try .init(&parsed.doc);
    defer reused.deinit();
    reused.wrap_code = false;
    try reused.layoutReusing(&parsed.doc, f.pipeline(), page.content_width_64, 1, &wrapped);
    try testing.expectEqual(@as(u32, 0), reused.memo_hits);
    var same: layout.Document = try .init(&parsed.doc);
    defer same.deinit();
    same.wrap_code = true;
    try same.layoutReusing(&parsed.doc, f.pipeline(), page.content_width_64, 1, &wrapped);
    try testing.expectEqual(@as(u32, 1), same.memo_hits);
}

test "diagrams: a source fallback tells the status line why when the caret is in it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    for ([_][]const u8{
        "```mermaid\nsankey-beta\nA,B,1\n```\n",
        "```mermaid\nflowchart TD\nA --> \n```\n",
    }, [_]layout.Document.DiagramFallback{ .unsupported_type, .could_not_draw }) |source, expected| {
        var parsed: Parsed = undefined;
        try parsed.init(source);
        defer parsed.deinit();
        var document: layout.Document = try .init(&parsed.doc);
        defer document.deinit();
        try document.layout(&parsed.doc, f.pipeline(), 900 * 64, 1);
        try testing.expectEqual(@as(u32, 0), document.counts.diagrams);
        var found: ?u32 = null;
        for (0..document.counts.texts) |index| {
            const text_index: u32 = @intCast(index);
            const t = document.texts[text_index];
            if (t.box == md.ir.none or t.box >= document.counts.boxes) continue;
            const box = document.boxes[t.box];
            if (box.text != text_index) continue;
            if (parsed.doc.blocks.items(.kind)[box.block] == .diagram) found = text_index;
        }
        const text_index = found orelse return error.TestExpectedEqual;
        try testing.expectEqual(expected, document.diagramFallbackAt(&parsed.doc, text_index, 0).?);
    }
    // A rendered diagram is not a fallback (its source block has no fallback source text box).
    var parsed: Parsed = undefined;
    try parsed.init("```mermaid\nflowchart TD\nA --> B\n```\n");
    defer parsed.deinit();
    var document: layout.Document = try .init(&parsed.doc);
    defer document.deinit();
    try document.layout(&parsed.doc, f.pipeline(), 900 * 64, 1);
    try testing.expectEqual(@as(u32, 1), document.counts.diagrams);
    for (0..document.counts.texts) |index| {
        try testing.expect(document.diagramFallbackAt(&parsed.doc, @intCast(index), 0) == null);
    }
}

test "a table column of zero-width text lays out (content width ≥ 1 px)" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    for ([_][]const u8{ "| &shy; |\n|---|\n", "| &#8203; |\n|---|\n", "| \u{2060} |\n|---|\n" }) |source| {
        var parsed: Parsed = undefined;
        var document = try layOut(&f, &parsed, source, 900, 1);
        defer parsed.deinit();
        defer document.deinit();
        try testing.expectEqual(@as(u32, 1), document.laid_count);
    }
}

test "an HTML table with no rows lays out (zero columns)" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var parsed: Parsed = undefined;
    var document = try layOut(&f, &parsed, "<table></table>\n", 900, 1);
    defer parsed.deinit();
    defer document.deinit();
    try testing.expectEqual(@as(u32, 1), document.laid_count);
}

test "a table or code line wider than the layout limit is cut, counted, and the rest laid out" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // At 4×, 300 000 body `W` (≈ 58 px each) pass 2^24 px: a cell's max-content line overflowed an i32,
    // and a grid past the limit reported "too tall" and dropped what followed (M2 review).
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(testing.allocator);
    try source.appendSlice(testing.allocator, "before\n\n| a |\n|---|\n| ");
    try source.appendNTimes(testing.allocator, 'W', 300_000);
    try source.appendSlice(testing.allocator, " |\n\n```\n");
    try source.appendNTimes(testing.allocator, 'W', 600_000); // monospace: ≈ 33 px each at 4×
    try source.appendSlice(testing.allocator, "\n```\n\nafter\n");
    var parsed: Parsed = undefined;
    var document = try layOut(&f, &parsed, source.items, 900, 4);
    defer parsed.deinit();
    defer document.deinit();
    try testing.expectEqual(@as(u32, 4), document.laid_count);
    try testing.expectEqual(@as(u32, 2), document.too_wide_count);
}

/// Every array of two layouts, element by element: a layout that reused another's blocks must be
/// the layout it replaces, indices included.
fn expectSameLayout(expected: *const layout.Document, actual: *const layout.Document) !void {
    try testing.expectEqual(expected.laid_count, actual.laid_count);
    try testing.expectEqual(expected.height_64, actual.height_64);
    try testing.expectEqual(expected.too_wide_count, actual.too_wide_count);
    try testing.expect(std.meta.eql(expected.counts, actual.counts));
    const c = expected.counts;
    try expectSameItems(expected.laid[0..expected.laid_count], actual.laid[0..actual.laid_count]);
    try expectSameItems(expected.boxes[0..c.boxes], actual.boxes[0..c.boxes]);
    try expectSameItems(expected.rects[0..c.rects], actual.rects[0..c.rects]);
    try expectSameItems(expected.texts[0..c.texts], actual.texts[0..c.texts]);
    try expectSameItems(expected.glyphs[0..c.glyphs], actual.glyphs[0..c.glyphs]);
    try expectSameItems(expected.runs[0..c.runs], actual.runs[0..c.runs]);
    try expectSameItems(expected.lines[0..c.lines], actual.lines[0..c.lines]);
    try expectSameItems(expected.fragments[0..c.fragments], actual.fragments[0..c.fragments]);
    try expectSameItems(expected.clips[0..c.clips], actual.clips[0..c.clips]);
    try expectSameItems(expected.diagrams[0..c.diagrams], actual.diagrams[0..c.diagrams]);
    try testing.expectEqualStrings(expected.chars[0..c.chars], actual.chars[0..c.chars]);
}

fn expectSameItems(expected: anytype, actual: @TypeOf(expected)) !void {
    for (expected, actual, 0..) |e, a, index| {
        if (!std.meta.eql(e, a)) {
            std.debug.print("item {d} differs:\n  expected {any}\n  actual   {any}\n", .{ index, e, a });
            return error.TestExpectedEqual;
        }
    }
}

/// Lays out `source`, then `edited` twice: from scratch and reusing the first layout. Returns the
/// reused layout's hits after checking the two layouts of `edited` are identical.
fn expectMemoEdit(f: *Fixture, source: []const u8, edited: []const u8, width_px: u32, scale: f32) !u32 {
    const page: layout.Page = .init(width_px, scale);
    var before: Parsed = undefined;
    try before.init(source);
    defer before.deinit();
    var previous: layout.Document = try .init(&before.doc);
    defer previous.deinit();
    try previous.layout(&before.doc, f.pipeline(), page.content_width_64, scale);
    var after: Parsed = undefined;
    try after.init(edited);
    defer after.deinit();
    var fresh: layout.Document = try .init(&after.doc);
    defer fresh.deinit();
    try fresh.layout(&after.doc, f.pipeline(), page.content_width_64, scale);
    try testing.expectEqual(@as(u32, 0), fresh.memo_hits);
    var reused: layout.Document = try .init(&after.doc);
    defer reused.deinit();
    try reused.layoutReusing(&after.doc, f.pipeline(), page.content_width_64, scale, &previous);
    try expectSameLayout(&fresh, &reused);
    // A generation's document is recycled (ADR-045): one that held the old version's layout,
    // `reinit` for the new IR, lays it out the same; its pages hold the old layout's bytes.
    var recycled: layout.Document = try .init(&before.doc);
    defer recycled.deinit();
    try recycled.layout(&before.doc, f.pipeline(), page.content_width_64, scale);
    const kept = layout.Document.reinitKeeps(&recycled, &after.doc);
    const memory_before = recycled.arena.memory.ptr;
    try recycled.reinit(&after.doc);
    try testing.expectEqual(kept, recycled.arena.memory.ptr == memory_before);
    try recycled.layoutReusing(&after.doc, f.pipeline(), page.content_width_64, scale, &previous);
    try expectSameLayout(&fresh, &recycled);
    // At another width nothing is reused, and the layout is still right.
    const other: layout.Page = .init(width_px + 100, scale);
    try fresh.layout(&after.doc, f.pipeline(), other.content_width_64, scale);
    var mismatched: layout.Document = try .init(&after.doc);
    defer mismatched.deinit();
    try mismatched.layoutReusing(&after.doc, f.pipeline(), other.content_width_64, scale, &previous);
    try testing.expectEqual(@as(u32, 0), mismatched.memo_hits);
    try expectSameLayout(&fresh, &mismatched);
    return reused.memo_hits;
}

test "a layout reusing the previous one's unchanged blocks equals a fresh layout (every fixture, 4 edits, 3 scales)" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const gpa = testing.allocator;
    const names = .{ "m2-blocks", "m2-inline", "m2-decorations", "m2-lists", "m2-code", "m2-alerts", "m2-footnotes", "m2-tables", "m1-mixed-scripts", "m2-fallback", "frontmatter" };
    inline for (names) |name| {
        const source: []const u8 = @embedFile(name ++ ".md");
        const first_gap = (std.mem.indexOf(u8, source, "\n\n") orelse source.len - 2) + 2;
        const middle_gap = std.mem.indexOfPos(u8, source, source.len / 2, "\n\n") orelse source.len;
        const edits = [_][]const u8{
            try std.mem.concat(gpa, u8, &.{ "Inserted first.\n\n", source }), // everything moves down
            try std.mem.concat(gpa, u8, &.{ source[0..middle_gap], " edited", source[middle_gap..] }), // one block changes
            try gpa.dupe(u8, source[first_gap..]), // the first block goes
            try std.mem.concat(gpa, u8, &.{ source, "\n\nThe end.\n" }),
        };
        defer for (edits) |edited| gpa.free(edited);
        for (edits, 0..) |edited, edit| {
            inline for (.{ .{ 1.0, 900 }, .{ 1.25, 1125 }, .{ 2.0, 1800 } }) |case| {
                const hits = expectMemoEdit(&f, source, edited, case[1], case[0]) catch |err| {
                    std.debug.print("{s}, edit {d}, {d}x\n", .{ name, edit, case[0] });
                    return err;
                };
                // Every fixture has several blocks, and each edit keeps most of them.
                try testing.expect(hits > 0);
            }
        }
    }
}

test "hints: the targets in view, in document order, and where their jumps land" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var parsed: Parsed = undefined;
    try parsed.init(
        \\# Intro
        \\
        \\See [docs](https://example.com) and [the end](#The-End) and a note[^n].
        \\
        \\```zig
        \\const x = 1;
        \\```
        \\
        \\## The End
        \\
        \\[^n]: A note.
        \\
    );
    defer parsed.deinit();
    var document: layout.Document = try .init(&parsed.doc);
    defer document.deinit();
    const page: layout.Page = .init(900, 1);
    try document.layout(&parsed.doc, f.pipeline(), page.content_width_64, 1);
    const hints = layout.hints;
    var out: [limits.hint_targets_max]hints.Target = undefined;
    const all = hints.collect(&document, &parsed.doc, .{ .top_64 = 0, .bottom_64 = document.height_64 }, &out);
    try testing.expect(all.complete);
    const found = out[0..all.count];
    const kinds = [_]hints.Kind{ .link, .link, .footnote_ref, .code, .backlink };
    try testing.expectEqual(kinds.len, found.len);
    for (kinds, found) |kind, target| try testing.expectEqual(kind, target.kind);
    try testing.expectEqualStrings("https://example.com", parsed.doc.linkHref(found[0].index));
    try testing.expectEqualStrings("#The-End", parsed.doc.linkHref(found[1].index));
    try testing.expect(found[0].y_64 == found[1].y_64 and found[0].x_64 < found[1].x_64);
    try testing.expect(found[3].right);
    try testing.expectEqual(@as(u32, 1), found[4].number);
    // `#The-End` finds `the-end` ignoring case; the back-link goes to the reference's line.
    const heading_top = hints.anchorTop(&document, &parsed.doc, "The-End").?;
    try testing.expect(heading_top > found[3].y_64);
    try testing.expectEqual(heading_top, hints.anchorTop(&document, &parsed.doc, "the-end").?);
    try testing.expect(hints.anchorTop(&document, &parsed.doc, "nowhere") == null);
    try testing.expectEqual(found[2].y_64, hints.referenceTop(&document, &parsed.doc, found[4].index, 1).?);
    try testing.expect(hints.referenceTop(&document, &parsed.doc, found[4].index, 2) == null);
    const footnote_block = parsed.doc.footnote_defs.items(.block)[found[4].index];
    try testing.expect(hints.blockTop(&document, footnote_block).? > heading_top);
    // A view of the first line alone holds the heading: no targets.
    const top_only = hints.collect(&document, &parsed.doc, .{ .top_64 = 0, .bottom_64 = 10 * 64 }, &out);
    try testing.expectEqual(@as(u32, 0), top_only.count);
    // A full `out` keeps the first targets and says so.
    const two = hints.collect(&document, &parsed.doc, .{ .top_64 = 0, .bottom_64 = document.height_64 }, out[0..2]);
    try testing.expect(!two.complete and two.count == 2);
    // The letters: shaped, bold, 11 px, every one with an advance.
    const letters = &document.hint_letters;
    try testing.expectEqual(@as(u32, 11 * 64), letters.size_64);
    for (letters.advances_64) |advance_64| try testing.expect(advance_64 >= 2 * 64 and advance_64 < 12 * 64);
    try testing.expect(letters.width64("fj") == letters.advances_64[0] + letters.advances_64[1]);
}

test "hint targets: a wide table and a wide code block are scroll targets; links scrolled out of a table get none" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var parsed: Parsed = undefined;
    const long = "a_very_long_cell_value_that_keeps_going_and_going_and_going_and_going_and_going";
    try parsed.init(
        \\```
        \\
    ++ long ++ long ++ "\n" ++
        \\```
        \\
        \\```
        \\short
        \\```
        \\
        \\| one | two | three |
        \\|-----|-----|-------|
        \\| [first](#a) |
    ++ " " ++ long ++ " | " ++ long ++ " [last](#b) |\n");
    defer parsed.deinit();
    var document: layout.Document = try .init(&parsed.doc);
    defer document.deinit();
    const page: layout.Page = .init(900, 1);
    try document.layout(&parsed.doc, f.pipeline(), page.content_width_64, 1);
    const hints = layout.hints;
    var out: [limits.hint_targets_max]hints.Target = undefined;
    const view: hints.View = .{ .top_64 = 0, .bottom_64 = document.height_64 };
    // Clips: 0 the wide code, 1 the short code (no scroll target), 2 the table. A container
    // comes before what it holds; the short code keeps only its copy label.
    const all = hints.collect(&document, &parsed.doc, view, &out);
    const kinds = [_]hints.Kind{ .scroll, .code, .code, .scroll, .link, .link };
    try testing.expectEqual(kinds.len, all.count);
    for (kinds, out[0..all.count]) |kind, target| try testing.expectEqual(kind, target.kind);
    try testing.expectEqual(@as(u32, 0), out[0].index);
    try testing.expectEqual(@as(u32, 2), out[3].index);
    try testing.expect(!out[0].right and out[0].x_64 == document.clips[0].x_64);
    const last_x_64 = out[5].x_64;
    // `yf`: no scroll targets.
    var yank_view = view;
    yank_view.scroll_targets = false;
    try testing.expectEqual(@as(u32, 4), hints.collect(&document, &parsed.doc, yank_view, &out).count);
    // The table scrolled to its end: "first" is out of its box, "last" moved left by the offset.
    const table = document.clips[2];
    var scrolled = view;
    scrolled.scrolls = &.{.{ .clip = 2, .offset_64 = table.scrollMax64() }};
    const moved = hints.collect(&document, &parsed.doc, scrolled, &out);
    try testing.expectEqual(@as(u32, 5), moved.count);
    try testing.expectEqual(hints.Kind.link, out[4].kind);
    try testing.expectEqualStrings("#b", parsed.doc.linkHref(out[4].index));
    try testing.expectEqual(last_x_64 - table.scrollMax64(), out[4].x_64);
}

/// The text fragment whose rendered bytes start with `prefix` (the first, in document order).
fn textStarting(document: *const layout.Document, prefix: []const u8) u32 {
    for (0..document.counts.texts) |index| {
        if (std.mem.startsWith(u8, document.textBytes(@intCast(index)), prefix)) return @intCast(index);
    }
    std.debug.panic("no text starts with \"{s}\"", .{prefix});
}

fn caretAt(document: *const layout.Document, prefix: []const u8, byte: u32) layout.caret.Pos {
    return layout.caret.snap(document, .{ .text = textStarting(document, prefix), .byte = byte }).?;
}

/// The rendered bytes from `pos` to its text's end (what the caret sits on, and after).
fn under(document: *const layout.Document, pos: layout.caret.Pos) []const u8 {
    return document.textBytes(pos.text)[pos.byte..];
}

const caret_source =
    \\# Title
    \\
    \\Hello world, this is a paragraph long enough to wrap onto a second line in a narrow window.
    \\
    \\| head a | head b |
    \\| ------ | ------ |
    \\| one two three four five six seven eight nine ten eleven twelve thirteen | x |
    \\| below a | below b |
    \\
    \\```
    \\code
    \\
    \\end
    \\```
    \\
    \\- item
;

test "caret: stops, h/l at the text's ends, 0 ^ $, gg G, and the first visible word" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var parsed: Parsed = undefined;
    var document = try layOut(&f, &parsed, caret_source, 400, 1);
    defer parsed.deinit();
    defer document.deinit();
    const caret = layout.caret;
    const title = caret.documentEdge(&document, true).?;
    try testing.expectEqualStrings("Title", under(&document, title));
    try testing.expectEqualStrings("le", under(&document, caret.step(&document, title, 3)));
    try testing.expectEqualStrings("e", under(&document, caret.step(&document, title, 100))); // stops at the end
    try testing.expectEqual(title, caret.step(&document, caret.step(&document, title, 2), -10));
    // A wrapped paragraph: `$` stops before the hanging space, `l` crosses into line 2.
    const hello = caretAt(&document, "Hello", 0);
    const end = caret.lineEdge(&document, hello, .end);
    try testing.expect(document.textBytes(end.text)[end.byte] != ' ');
    const after = caret.step(&document, end, 2); // the space, then line 2's first stop
    try testing.expectEqual(@as(u32, 1), caret.cell(&document, after).line);
    try testing.expectEqual(@as(u32, 1), caret.cell(&document, caret.lineEdge(&document, after, .start)).line);
    // `G`: the last text's last line's first non-blank: the list item (its marker isn't a stop).
    const last = caret.documentEdge(&document, false).?;
    try testing.expectEqualStrings("item", under(&document, last));
    try testing.expectEqual(title, caret.firstVisible(&document, 0, 1 << 20).?);
    try testing.expectEqualStrings("Hello world", under(&document, caret.firstVisible(&document, caret.lineSpan(&document, title).bottom_64, 1 << 20).?)[0..11]);
}

test "caret: w b e W cross texts; j k go to the line below, the cell below, an empty code line" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var parsed: Parsed = undefined;
    var document = try layOut(&f, &parsed, caret_source, 400, 1);
    defer parsed.deinit();
    defer document.deinit();
    const caret = layout.caret;
    const hello = caretAt(&document, "Hello", 0);
    try testing.expectEqualStrings("world,", under(&document, caret.word(&document, hello, .next, false, 1))[0..6]);
    try testing.expectEqualStrings(", this", under(&document, caret.word(&document, hello, .next, false, 2))[0..6]);
    try testing.expectEqualStrings("this", under(&document, caret.word(&document, hello, .next, true, 2))[0..4]); // W skips "world,"
    try testing.expectEqualStrings("o world", under(&document, caret.word(&document, hello, .end, false, 1))[0..7]);
    try testing.expectEqualStrings("Hello", under(&document, caret.word(&document, caret.word(&document, hello, .next, false, 1), .previous, false, 1))[0..5]);
    // Across texts: `w` on the title's only word goes to the paragraph; `b` comes back.
    const title = caret.documentEdge(&document, true).?;
    try testing.expectEqual(hello, caret.word(&document, title, .next, false, 1));
    try testing.expectEqual(title, caret.word(&document, hello, .previous, false, 1));
    try testing.expectEqual(hello, caret.blockStep(&document, title, 1));
    try testing.expectEqual(title, caret.blockStep(&document, caret.step(&document, hello, 3), -2));
    // `j` from the title: the paragraph's first line; from its last line, the table's header.
    const no_scrolls: []const layout.document.ClipScroll = &.{};
    const x_title = caret.screenX(&document, title, no_scrolls);
    try testing.expectEqual(hello, caret.vertical(&document, title, x_title, true, no_scrolls).?);
    try testing.expectEqual(title, caret.vertical(&document, hello, x_title, false, no_scrolls).?);
    // `j` from "x" (beside a cell that wraps) goes to "below b", not to the wrapped cell's line 2.
    const x = caretAt(&document, "x", 0);
    try testing.expect(caret.cell(&document, caretAt(&document, "one two", 0)).line == 0);
    const below = caret.vertical(&document, x, caret.screenX(&document, x, no_scrolls), true, no_scrolls).?;
    try testing.expectEqualStrings("below b", under(&document, below));
    const head_b = caret.vertical(&document, x, caret.screenX(&document, x, no_scrolls), false, no_scrolls).?;
    try testing.expectEqualStrings("head b", under(&document, head_b));
    // A code block's empty line is a stop between its neighbours.
    const code = caretAt(&document, "code", 0);
    const x_code = caret.screenX(&document, code, no_scrolls);
    const blank = caret.vertical(&document, code, x_code, true, no_scrolls).?;
    try testing.expectEqual(code.text, blank.text);
    try testing.expectEqual(@as(u8, '\n'), document.textBytes(blank.text)[blank.byte]);
    const cell = caret.cell(&document, blank);
    try testing.expect(cell.x1_64 > cell.x0_64 and cell.bottom_64 > cell.top_64);
    try testing.expectEqualStrings("end", under(&document, caret.vertical(&document, blank, x_code, true, no_scrolls).?)[0..3]);
    // `w` from "code" crosses the empty line (a blank) to "end".
    try testing.expectEqualStrings("end", under(&document, caret.word(&document, code, .next, false, 1))[0..3]);
}

test "y: selecting all of each fixture copies what Chromium copies (tests/reference/*.yank.txt)" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const names = .{ "m2-blocks", "m2-inline", "m2-decorations", "m2-lists", "m2-code", "m2-alerts", "m2-footnotes", "m2-tables", "m1-mixed-scripts", "m2-fallback" };
    var out: [8 * 1024]u8 = undefined;
    inline for (names) |name| {
        var parsed: Parsed = undefined;
        var document = try layOut(&f, &parsed, @embedFile(name ++ ".md"), 900, 1);
        defer parsed.deinit();
        defer document.deinit();
        const last: u32 = document.counts.texts - 1;
        const all: layout.selection.Range = .{
            .start = .{ .text = 0, .byte = 0 },
            .end = .{ .text = last, .byte = @intCast(document.textBytes(last).len) },
        };
        const copied = try layout.yank.renderedText(&parsed.doc, &document, all, &out);
        testing.expectEqualStrings(@embedFile(name ++ ".yank.txt"), copied) catch |err| {
            std.debug.print("fixture {s}\n", .{name});
            return err;
        };
    }
}

test "visual ranges: charwise is inclusive, linewise takes whole rendered lines, Y whole source lines" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var parsed: Parsed = undefined;
    var document = try layOut(&f, &parsed, caret_source ++ "\n\nA note[^n] here.\n\n[^n]: Its text.\n", 400, 1);
    defer parsed.deinit();
    defer document.deinit();
    const selection = layout.selection;
    const yank = layout.yank;
    var out: [1024]u8 = undefined;
    // Charwise: both ends' clusters, whichever end comes first.
    const world = caretAt(&document, "Hello", 6);
    const d = caretAt(&document, "Hello", 10);
    try testing.expectEqualStrings("world", try yank.renderedText(&parsed.doc, &document, selection.range(&parsed.doc, &document, d, world, .char), &out));
    // Linewise: the wrapped paragraph's first rendered line, without the space it hangs.
    const first_line = try yank.renderedText(&parsed.doc, &document, selection.range(&parsed.doc, &document, d, d, .line), &out);
    try testing.expect(std.mem.startsWith(u8, first_line, "Hello world, this is"));
    try testing.expect(first_line[first_line.len - 1] != ' ');
    const line_two = layout.caret.vertical(&document, d, 0, true, &.{}).?;
    try testing.expectEqual(d.text, line_two.text);
    const both = try yank.renderedText(&parsed.doc, &document, selection.range(&parsed.doc, &document, line_two, world, .line), &out);
    try testing.expectEqualStrings("Hello world, this is a paragraph long enough to wrap onto a second line in a narrow window.", both);
    // From a header cell into the next row: a row break, then a tab between cells; no tab first.
    const head_b = caretAt(&document, "head b", 0);
    const x = caretAt(&document, "x", 0);
    try testing.expectEqualStrings(
        "head b\none two three four five six seven eight nine ten eleven twelve thirteen\tx",
        try yank.renderedText(&parsed.doc, &document, selection.range(&parsed.doc, &document, head_b, x, .char), &out),
    );
    // Linewise in a table: the row's cells share the screen line, so `V` takes the whole row.
    try testing.expectEqualStrings(
        "one two three four five six seven eight nine ten eleven twelve thirteen\tx",
        try yank.renderedText(&parsed.doc, &document, selection.range(&parsed.doc, &document, x, x, .line), &out),
    );
    // A footnote number's brackets are drawn, not copied; crossing into the footnotes copies
    // GitHub's hidden heading.
    const note = caretAt(&document, "A note", 0);
    const its = caretAt(&document, "Its text", 2);
    try testing.expectEqualStrings("A note1 here.\n\nFootnotes\nIts", try yank.renderedText(&parsed.doc, &document, selection.range(&parsed.doc, &document, note, its, .char), &out));
    // Y: whole source lines of the leaf blocks touched, from the first to the last.
    try testing.expectEqualStrings(
        "Hello world, this is a paragraph long enough to wrap onto a second line in a narrow window.",
        yank.sourceSpan(&parsed.doc, &document, selection.range(&parsed.doc, &document, world, d, .char)),
    );
    try testing.expectEqualStrings(
        "| head a | head b |\n| ------ | ------ |\n| one two three four five six seven eight nine ten eleven twelve thirteen | x |",
        yank.sourceSpan(&parsed.doc, &document, selection.range(&parsed.doc, &document, x, caretAt(&document, "head a", 0), .char)),
    );
    // A buffer too small: an error, never a cut copy.
    var tiny: [4]u8 = undefined;
    try testing.expectError(error.YankTooLarge, yank.renderedText(&parsed.doc, &document, selection.range(&parsed.doc, &document, world, d, .line), &tiny));
}

test "status_line: a typed line too wide keeps its end in view; a long path keeps its file name" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const status = layout.status;
    var left_buffers = try text.lines.Buffers.init(testing.allocator, status.left_bytes_max, 2 * status.left_bytes_max);
    defer left_buffers.deinit(testing.allocator);
    var right_buffers = try text.lines.Buffers.init(testing.allocator, status.right_bytes_max, 2 * status.right_bytes_max);
    defer right_buffers.deinit(testing.allocator);
    const long_line: []const u8 = ":" ++ &@as([200]u8, @splat('x'));
    const long_path = "/directory/directory/directory/directory/directory/directory/directory/directory/directory/directory/directory/directory/directory/directory/directory/directory/directory/README.md  42%";
    for ([_]f32{ 1, 1.25, 2 }) |scale| {
        const width_px: u32 = @intFromFloat(600 * scale);
        const row = try status.layoutStatus(f.pipeline(), &left_buffers, &right_buffers, .{ .left = long_line, .left_tail = true, .right = long_path }, width_px, scale);
        try testing.expectEqual(status.heightPx(scale), row.height_px);
        // The right part: right-aligned at the padding, clipped to half the row, so its start is cut.
        const right_line = row.right.paragraph.lines[0];
        const padding_px: i32 = @intFromFloat(@floor(8 * scale));
        try testing.expectApproxEqAbs(@as(f64, @floatFromInt(row.width_px - padding_px)), @as(f64, @floatFromInt(row.right.x_64 + right_line.x_64 + right_line.width_64)) / 64, 1);
        try testing.expect(row.right.x_64 < row.right.clip_min_px * 64);
        try testing.expect(row.right.clip_min_px >= @divTrunc(row.width_px, 2) - padding_px);
        // The left part: its end at the clip's end (the cursor stays in view), its start cut.
        const left_line = row.left.paragraph.lines[0];
        try testing.expect(row.left.x_64 < row.left.clip_min_px * 64);
        try testing.expectApproxEqAbs(@as(f64, @floatFromInt(row.left.clip_max_px)), @as(f64, @floatFromInt(row.left.x_64 + left_line.x_64 + left_line.width_64)) / 64, 1);
        try testing.expect(row.left.clip_max_px < row.right.clip_min_px); // The gap between them.
        // Without `left_tail` (a note), the start shows and the end is cut.
        const note = try status.layoutStatus(f.pipeline(), &left_buffers, &right_buffers, .{ .left = long_line, .right = "Top" }, width_px, scale);
        try testing.expectEqual(note.left.clip_min_px * 64, @divFloor(note.left.x_64, 64) * 64);
        // The text's line box is centred under the rule on a whole pixel.
        try testing.expectEqual(@as(i32, 0), @mod(note.text_top_64, 64));
        try testing.expect(note.text_top_64 >= note.rule_px * 64 and note.text_top_64 + note.left.paragraph.height_64 <= note.height_px * 64);
    }
}

test "tab_bar: labels packed left, the active item underlined; too many tabs move the row to show the active one" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const tab_bar = layout.tab_bar;
    var buffers = try text.lines.Buffers.init(testing.allocator, tab_bar.text_bytes_max, 2 * tab_bar.text_bytes_max);
    defer buffers.deinit(testing.allocator);
    const labels = "1 README.md" ++ "2 DESIGN.md" ++ "3 notes.md";
    const ends = [_]u32{ 11, 22, 32 };
    for ([_]f32{ 1, 1.25, 2 }) |scale| {
        const width_px: u32 = @intFromFloat(600 * scale);
        const padding_64: i32 = @intFromFloat(@round(8 * scale * 64));
        const bar = try tab_bar.layoutTabBar(f.pipeline(), &buffers, .{ .text = labels, .ends = &ends, .active = 1 }, width_px, scale);
        try testing.expectEqual(tab_bar.heightPx(scale), bar.height_px);
        try testing.expectEqual(@as(usize, 1), bar.paragraph.lines.len);
        // Fits: the row's padding before the first item, nothing moved.
        try testing.expectApproxEqAbs(@as(f64, @floatFromInt(padding_64)), @as(f64, @floatFromInt(bar.x_64)), 1);
        // The underline spans the active item: its text and the padding on both sides, after the
        // first item and its gap.
        const runs = bar.paragraph.runs;
        var text_start_64: i32 = std.math.maxInt(i32);
        var text_end_64: i32 = 0;
        for (runs) |run| if (run.span == 1) {
            text_start_64 = @min(text_start_64, run.x_64);
            text_end_64 = @max(text_end_64, run.x_64 + run.width_64);
        };
        try testing.expectEqual(bar.x_64 + text_start_64 - padding_64, bar.underline_x_64);
        try testing.expectEqual(text_end_64 - text_start_64 + 2 * padding_64, bar.underline_width_64);
        try testing.expect(bar.underline_x_64 > bar.x_64 + 3 * padding_64); // Item 1, its padding and the gap.
        // Centred above the rule on a whole pixel.
        try testing.expectEqual(@as(i32, 0), @mod(bar.text_top_64, 64));
        try testing.expect(bar.text_top_64 + bar.paragraph.height_64 <= (bar.height_px - bar.rule_px) * 64);

        // A narrow window and the last tab active: the line moves left until its right edge shows.
        const narrow_px: u32 = @intFromFloat(150 * scale);
        const last = try tab_bar.layoutTabBar(f.pipeline(), &buffers, .{ .text = labels, .ends = &ends, .active = 2 }, narrow_px, scale);
        try testing.expect(last.x_64 < 0);
        try testing.expectApproxEqAbs(@as(f64, @floatFromInt(narrow_px * 64)) - @as(f64, @floatFromInt(padding_64)), @as(f64, @floatFromInt(last.underline_x_64 + last.underline_width_64)), 1);
        // The first tab active in that window: nothing moves.
        const first = try tab_bar.layoutTabBar(f.pipeline(), &buffers, .{ .text = labels, .ends = &ends, .active = 0 }, narrow_px, scale);
        try testing.expectEqual(first.x_64, bar.x_64);
    }
}

test "layout: a diagram wider than the column gets a scroll clip" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var parsed: Parsed = undefined;
    try parsed.init(
        \\```mermaid
        \\flowchart LR
        \\A[Alpha] --> B[Beta] --> C[Gamma] --> D[Delta] --> E[Epsilon]
        \\E --> F[Zeta] --> G[Eta] --> H[Theta] --> I[Iota] --> J[Kappa]
        \\```
        \\
    );
    defer parsed.deinit();
    var document: layout.Document = try .init(&parsed.doc);
    defer document.deinit();
    const page: layout.Page = .init(900, 1);
    try document.layout(&parsed.doc, f.pipeline(), page.content_width_64, 1);
    var scrolled = false;
    for (document.clips[0..document.counts.clips]) |clip| {
        if (clip.scrollMax64() > 0) {
            scrolled = true;
            try testing.expect(clip.scroll_width_64 > clip.width_64);
        }
    }
    try testing.expect(scrolled);
    var clipped_text = false;
    for (document.texts[0..document.counts.texts]) |t| {
        if (t.clip != layout.document.Text.no_clip) {
            clipped_text = true;
            break;
        }
    }
    try testing.expect(clipped_text);
}

test "diagrams: a rendered diagram is recorded with its clip, primitive tags and one hint target (M8 pan/zoom)" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var parsed: Parsed = undefined;
    try parsed.init(
        \\```mermaid
        \\flowchart LR
        \\A[Alpha] --> B[Beta] --> C[Gamma] --> D[Delta] --> E[Epsilon]
        \\E --> F[Zeta] --> G[Eta] --> H[Theta] --> I[Iota] --> J[Kappa]
        \\```
        \\
    );
    defer parsed.deinit();
    var document: layout.Document = try .init(&parsed.doc);
    defer document.deinit();
    const page: layout.Page = .init(900, 1);
    try document.layout(&parsed.doc, f.pipeline(), page.content_width_64, 1);
    try testing.expectEqual(@as(u32, 1), document.counts.diagrams);
    const diagram = document.diagrams[0];
    try testing.expectEqual(md.ir.BlockKind.diagram, parsed.doc.blocks.items(.kind)[diagram.block]);
    try testing.expect(diagram.clip < document.counts.clips);
    try testing.expect(diagram.content_width_64 > diagram.width_64);
    try testing.expectEqual(diagram.content_width_64, document.clips[diagram.clip].scroll_width_64);
    try testing.expectEqual(diagram.width_64, document.clips[diagram.clip].width_64);
    // Every primitive the diagram emitted carries its index and viewport clip; no other primitive does.
    var tagged_rects: u32 = 0;
    var tagged_texts: u32 = 0;
    for (document.rects[0..document.counts.rects]) |rect| {
        if (rect.diagram == layout.document.no_diagram) continue;
        try testing.expectEqual(@as(u32, 0), rect.diagram);
        try testing.expectEqual(diagram.clip, rect.clip);
        tagged_rects += 1;
    }
    for (document.texts[0..document.counts.texts]) |t| {
        if (t.diagram == layout.document.no_diagram) continue;
        try testing.expectEqual(@as(u32, 0), t.diagram);
        try testing.expectEqual(diagram.clip, t.clip);
        tagged_texts += 1;
    }
    try testing.expect(tagged_rects > 0 and tagged_texts > 0);
    // The hint target is the diagram itself; its clip is its pan/zoom viewport, not a scroll target.
    const hints = layout.hints;
    var out: [limits.hint_targets_max]hints.Target = undefined;
    const all = hints.collect(&document, &parsed.doc, .{ .top_64 = 0, .bottom_64 = document.height_64 }, &out);
    try testing.expectEqual(@as(u32, 1), all.count);
    try testing.expectEqual(hints.Kind.diagram, out[0].kind);
    try testing.expectEqual(@as(u32, 0), out[0].index);
    try testing.expectEqual(diagram.x_64, out[0].x_64);
    // `yf` labels no container, diagrams included.
    const yank = hints.collect(&document, &parsed.doc, .{ .top_64 = 0, .bottom_64 = document.height_64, .scroll_targets = false }, &out);
    try testing.expectEqual(@as(u32, 0), yank.count);
    // Scrolled partway past its top: the label stays at the viewport's top.
    const cut = hints.collect(&document, &parsed.doc, .{ .top_64 = 20 * 64, .bottom_64 = document.height_64 }, &out);
    try testing.expectEqual(@as(u32, 1), cut.count);
    try testing.expectEqual(@as(i32, 20 * 64), out[0].y_64);
}

test "a recalled diagram block copies its record and primitive tags with its shifted indices" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const mermaid =
        \\```mermaid
        \\flowchart LR
        \\A[Alpha] --> B[Beta] --> C[Gamma]
        \\```
        \\
    ;
    const before = "Intro.\n\n" ++ mermaid;
    const after = "New intro.\n\n" ++ mermaid;
    const hits = try expectMemoEdit(&f, before, after, 900, 1);
    try testing.expect(hits >= 1); // The diagram block was copied, not laid out again.
}

test "frontmatter card: background/border, two columns, key paint and a wrapped value" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const source =
        "---\n" ++
        "title: Test\n" ++
        "tags: [a, b]\n" ++
        "description: " ++
        "long metadata value that must wrap across more than one line inside the value column " ++
        "long metadata value that must wrap across more than one line inside the value column " ++
        "long metadata value that must wrap across more than one line inside the value column\n" ++
        "---\n\n" ++
        "# Heading\n\n" ++
        "Body.\n";
    var parsed: Parsed = undefined;
    var document = try layOut(&f, &parsed, source, 900, 1);
    defer parsed.deinit();
    defer document.deinit();
    var fm_block: u32 = md.ir.none;
    for (parsed.doc.blocks.items(.kind), 0..) |kind, i| {
        if (kind == .front_matter) {
            fm_block = @intCast(i);
            break;
        }
    }
    try testing.expect(fm_block != md.ir.none);
    var card: ?@TypeOf(document.boxes[0]) = null;
    for (document.boxes[0..document.counts.boxes]) |box| {
        if (box.block == fm_block) {
            card = box;
            break;
        }
    }
    try testing.expect(card != null);
    try testing.expectEqual(@as(i32, 810 * 64), card.?.width_64);
    var found_rect = false;
    for (document.rects[0..document.counts.rects]) |rect| {
        if (rect.fill == .bg_muted and rect.border_64 == 64 and rect.radius_64 == 6 * 64 and rect.border_paint == .border_default) {
            found_rect = true;
            break;
        }
    }
    try testing.expect(found_rect);
    const Texts = struct { title: u32 = md.ir.none, test_value: u32 = md.ir.none, desc: u32 = md.ir.none };
    var texts: Texts = .{};
    for (0..document.counts.texts) |i| {
        const bytes = document.textBytes(@intCast(i));
        if (std.mem.eql(u8, bytes, "title")) texts.title = @intCast(i);
        if (std.mem.eql(u8, bytes, "Test")) texts.test_value = @intCast(i);
        if (std.mem.startsWith(u8, bytes, "long metadata value")) texts.desc = @intCast(i);
    }
    try testing.expect(texts.title != md.ir.none and texts.test_value != md.ir.none and texts.desc != md.ir.none);
    const key_box = document.boxes[document.texts[texts.title].box];
    const value_box = document.boxes[document.texts[texts.test_value].box];
    const desc_box = document.boxes[document.texts[texts.desc].box];
    try testing.expect(value_box.x_64 > key_box.x_64 and value_box.width_64 > key_box.width_64);
    const inner_width_64: i32 = 810 * 64 - 2 * (64 + 16 * 64);
    try testing.expect(key_box.width_64 * 5 <= inner_width_64 * 2);
    try testing.expectEqual(@as(u32, @backingInt(layout.document.Paint.fg_muted)), document.paragraph(texts.title).runs[0].tag);
    try testing.expectEqual(@as(u32, @backingInt(layout.document.Paint.fg_default)), document.paragraph(texts.test_value).runs[0].tag);
    try testing.expectEqual(@as(usize, 3), document.paragraph(texts.desc).runs.len);
    try testing.expect(document.paragraph(texts.desc).lines.len > 1);
    try testing.expect(desc_box.y_64 >= card.?.y_64);
}

test "frontmatter card: y copies rows with tabs, Y copies full frontmatter source, search finds metadata" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const source = "---\ntitle: Test\ntags: [a, b]\n---\n\n# Heading\n";
    var parsed: Parsed = undefined;
    var document = try layOut(&f, &parsed, source, 900, 1);
    defer parsed.deinit();
    defer document.deinit();
    var out: [256]u8 = undefined;
    const last: u32 = document.counts.texts - 1;
    const all: layout.selection.Range = .{
        .start = .{ .text = 0, .byte = 0 },
        .end = .{ .text = last, .byte = @intCast(document.textBytes(last).len) },
    };
    try testing.expectEqualStrings("title\tTest\ntags\t[a, b]\nHeading", try layout.yank.renderedText(&parsed.doc, &document, all, &out));
    const card_range: layout.selection.Range = .{
        .start = .{ .text = 0, .byte = 0 },
        .end = .{ .text = 3, .byte = @intCast(document.textBytes(3).len) },
    };
    try testing.expectEqualStrings("---\ntitle: Test\ntags: [a, b]\n---", layout.yank.sourceSpan(&parsed.doc, &document, card_range));
    var pattern = layout.search.Pattern.init("Test");
    var matches: [8]layout.search.Match = undefined;
    const found = layout.search.findAll(&document, &pattern, &matches);
    try testing.expectEqual(@as(u32, 1), found.count);
    try testing.expectEqualStrings("Test", document.textBytes(matches[0].text)[matches[0].start..matches[0].end]);
    try testing.expectEqual(@as(usize, 1), parsed.doc.headings.len); // frontmatter title is not a heading
}

test "frontmatter card: multi-line nested value lays out wrapped lines and yanks newlines" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const source =
        "---\nmetadata:\n  openclaw:\n    emoji: 🧵\n    os:\n      - darwin\n      - linux\n---\n\nBody.\n";
    var parsed: Parsed = undefined;
    var document = try layOut(&f, &parsed, source, 900, 1);
    defer parsed.deinit();
    defer document.deinit();
    var value_text: u32 = md.ir.none;
    for (0..document.counts.texts) |i| {
        const index: u32 = @intCast(i);
        if (std.mem.startsWith(u8, document.textBytes(index), "openclaw:")) value_text = index;
    }
    try testing.expect(value_text != md.ir.none);
    try testing.expect(document.paragraph(value_text).lines.len > 1);
    var fm_block: u32 = md.ir.none;
    for (parsed.doc.blocks.items(.kind), 0..) |kind, i| {
        if (kind == .front_matter) fm_block = @intCast(i);
    }
    var card: ?@TypeOf(document.boxes[0]) = null;
    for (document.boxes[0..document.counts.boxes]) |box| {
        if (box.block == fm_block) card = box;
    }
    try testing.expect(card != null);
    const value_box = document.boxes[document.texts[value_text].box];
    try testing.expect(value_box.y_64 >= card.?.y_64);
    try testing.expect(value_box.y_64 + value_box.height_64 <= card.?.y_64 + card.?.height_64);
    var out: [256]u8 = undefined;
    const last: u32 = document.counts.texts - 1;
    const all: layout.selection.Range = .{
        .start = .{ .text = 0, .byte = 0 },
        .end = .{ .text = last, .byte = @intCast(document.textBytes(last).len) },
    };
    const yanked = try layout.yank.renderedText(&parsed.doc, &document, all, &out);
    try testing.expect(std.mem.indexOf(u8, yanked, "metadata\topenclaw:\n  emoji: 🧵") != null);
}

test "viewport-first layout: frontmatter estimates and refinement converge to the full layout" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(testing.allocator);
    try source.appendSlice(testing.allocator,
        "---\n" ++
        "title: Large Document\n" ++
        "description: A metadata card at the top of a viewport-first layout\n" ++
        "author: Alice\n" ++
        "tags: [mdr, yaml, frontmatter, viewport]\n" ++
        "created: 2026-12-25\n" ++
        "---\n\n");
    var count: u32 = 0;
    while (source.items.len < limits.layout_viewport_first_bytes_min + 8 * 1024) : (count += 1) {
        var line: [512]u8 = undefined;
        const paragraph = try std.fmt.bufPrint(&line, "Paragraph {d}. The quick brown fox jumps over the lazy dog while a markdown reader lays out the visible viewport first and estimates the heights of the blocks far above and below, refining them in the background as the reader scrolls through a large document. {d}\n\n", .{ count, count });
        try source.appendSlice(testing.allocator, paragraph);
    }
    try testing.expect(source.items.len >= limits.layout_viewport_first_bytes_min);
    var parsed: Parsed = undefined;
    try parsed.init(source.items);
    defer parsed.deinit();
    const width_64 = layout.Page.init(900, 1).content_width_64;

    var full: layout.Document = try .init(&parsed.doc);
    defer full.deinit();
    try full.layout(&parsed.doc, f.pipeline(), width_64, 1);
    try testing.expect(full.laid_count > 100);

    var document: layout.Document = try .init(&parsed.doc);
    defer document.deinit();
    try document.layoutViewport(&parsed.doc, f.pipeline(), width_64, 1, .{ .top_64 = 0, .height_64 = 800 * 64 });
    try testing.expect(document.viewport_first);
    try testing.expectEqual(full.laid_count, document.laid_count);
    try testing.expect(document.estimated_count > 0);
    try testing.expectEqual(md.ir.BlockKind.front_matter, parsed.doc.blocks.items(.kind)[document.laid[0].block]);
    try testing.expect(!document.laid[0].estimated);
    try testing.expectEqual(full.laid[0].height_64, document.laid[0].height_64);

    // Jump into the middle (an estimated region), then finish the background refinement.
    const middle = document.laid_count / 2;
    const focus: layout.Document.Focus = .{ .top_64 = document.laid[middle].top_64, .height_64 = 400 * 64 };
    const jumped = try document.refine(&parsed.doc, f.pipeline(), width_64, 1, focus, 8);
    try testing.expect(jumped.refined > 0 and jumped.remaining > 0);
    try testing.expect(!document.laid[middle].estimated);
    try testing.expectEqual(full.laid[middle].height_64, document.laid[middle].height_64);
    var rounds: u32 = 0;
    while (document.estimated_count > 0) : (rounds += 1) {
        try testing.expect(rounds < 10_000);
        _ = try document.refine(&parsed.doc, f.pipeline(), width_64, 1, focus, 128);
    }
    try testing.expectEqual(@as(u32, 0), document.estimated_count);
    try testing.expectEqual(full.height_64, document.height_64);
    var full_dump: std.Io.Writer.Allocating = .init(testing.allocator);
    defer full_dump.deinit();
    try layout.dump.write(&full, &parsed.doc, .init(900, 1), &full_dump.writer);
    var refined_dump: std.Io.Writer.Allocating = .init(testing.allocator);
    defer refined_dump.deinit();
    try layout.dump.write(&document, &parsed.doc, .init(900, 1), &refined_dump.writer);
    try testing.expectEqualStrings(full_dump.written(), refined_dump.written());
}
