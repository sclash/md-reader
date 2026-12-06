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
        p.doc = try md.bridge.build(&p.ir_arena, &p.strings, source, try md.cmark.parse(std.testing.io, &p.parse_arena, source));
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
    const inline_tags = [_][]const u8{ "line ", "a ", "code ", "del ", "sup ", "g-emoji ", "input ", "svg " };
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
    return expectFixtureAt(name, stop, true);
}

/// `expectFixture`, optionally without the 1× case (a known difference listed in DESIGN §18).
fn expectFixtureAt(comptime name: []const u8, stop: ?[]const u8, comptime at_1x: bool) !void {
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
        try expectBoxes(case[2], out.buffered(), 0.125, stop);
    }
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
    try testing.expectError(error.DocumentTooTall, document.layoutUpTo(&parsed.doc, f.pipeline(), 900 * 64, 1, 100));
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
