//! Bridge tests: parse + build in three borrowed arenas, then assert the IR structure.
const std = @import("std");
const core = @import("core");
const limits = @import("limits");
const cmark = @import("cmark.zig");
const ir = @import("ir.zig");
const bridge = @import("bridge.zig");

const testing = std.testing;
const none = ir.none;

/// Owns the three arenas and the doc; `init` fills a caller-provided `*TestDoc` in place so the
/// doc's arena pointers stay valid (no move).
const TestDoc = struct {
    parse_arena: core.BoundedArena,
    ir_arena: core.BoundedArena,
    strings: core.BoundedArena,
    doc: ir.Doc,

    fn init(self: *TestDoc, source: []const u8) !void {
        self.parse_arena = try core.BoundedArena.init(limits.parse_arena_bytes);
        errdefer self.parse_arena.deinit();
        self.ir_arena = try core.BoundedArena.init(limits.ir_arena_bytes);
        errdefer self.ir_arena.deinit();
        self.strings = try core.BoundedArena.init(limits.ir_strings_bytes);
        errdefer self.strings.deinit();
        const tree = try cmark.parse(&self.parse_arena, source);
        self.doc = try bridge.build(&self.ir_arena, &self.strings, source, tree);
    }

    fn deinit(self: *TestDoc) void {
        self.doc.deinit();
        self.strings.deinit();
        self.ir_arena.deinit();
        self.parse_arena.deinit();
    }

    fn kinds(self: *const TestDoc) []const ir.BlockKind {
        return self.doc.blocks.items(.kind);
    }
};

test "bridge: heading + paragraph with nested inline styles" {
    var td: TestDoc = undefined;
    try td.init("# Title\n\nHello *world* and **bold**.\n");
    defer td.deinit();
    const d = &td.doc;
    try testing.expectEqualSlices(ir.BlockKind, &.{ .document, .heading, .paragraph }, td.kinds());
    // Pre-order contiguity: document's children are heading(1) then paragraph(2).
    try testing.expectEqual(@as(u32, 1), d.blocks.get(0).first_child);
    try testing.expectEqual(@as(u32, 2), d.blocks.get(1).next_sibling);
    try testing.expectEqual(@as(u32, 0), d.blocks.get(1).parent);
    try testing.expectEqual(@as(u32, none), d.blocks.get(2).next_sibling);
    // Heading attr.
    try testing.expectEqual(@as(u8, 1), d.headings.get(d.blocks.get(1).attr).level);
    // Paragraph runs: "Hello ", em("world"), " and ", strong("bold"), ".".
    const p = d.blocks.get(2);
    try testing.expectEqual(@as(u32, 5), p.run_len);
    const texts = [_][]const u8{ "Hello ", "world", " and ", "bold", "." };
    const styles = [_]ir.Style{ .{}, .{ .italic = true }, .{}, .{ .bold = true }, .{} };
    for (0..5) |i| {
        const r = d.runs.get(p.run_start + @as(u32, @intCast(i)));
        try testing.expectEqual(ir.RunKind.text, r.kind);
        try testing.expectEqualStrings(texts[i], d.runText(p.run_start + @as(u32, @intCast(i))));
        try testing.expectEqual(styles[i], r.style);
    }
}

test "bridge: nested lists carry depth, tightness, start" {
    var td: TestDoc = undefined;
    try td.init("3. one\n   - sub\n4. two\n");
    defer td.deinit();
    const d = &td.doc;
    // document, list(ordered), item, paragraph, list(bullet), item, paragraph, item, paragraph
    const lists = d.lists.items(.depth);
    try testing.expect(lists.len >= 2);
    try testing.expectEqual(@as(u16, 0), lists[0]);
    try testing.expectEqual(@as(u16, 1), lists[1]);
    const outer = d.lists.get(0);
    try testing.expect(outer.ordered and outer.tight);
    try testing.expectEqual(@as(u32, 3), outer.start);
    try testing.expectEqual(@as(u8, '.'), outer.delim);
    const inner = d.lists.get(1);
    try testing.expect(!inner.ordered);
}

test "bridge: table columns and alignments" {
    var td: TestDoc = undefined;
    try td.init("| a | b | c |\n| :-- | :-: | --: |\n| 1 | 2 | 3 |\n");
    defer td.deinit();
    const d = &td.doc;
    var table_index: u32 = none;
    for (td.kinds(), 0..) |k, i| {
        if (k == .table) table_index = @intCast(i);
    }
    try testing.expect(table_index != none);
    const attr = d.tables.get(d.blocks.get(table_index).attr);
    try testing.expectEqual(@as(u16, 3), attr.columns);
    const aligns = d.table_aligns.items[attr.aligns_start..][0..attr.aligns_len];
    try testing.expectEqualSlices(u8, &.{ 'l', 'c', 'r' }, aligns);
    // Header row + one body row, three cells each.
    var rows: u32 = 0;
    var cells: u32 = 0;
    for (td.kinds()) |k| {
        if (k == .row) rows += 1;
        if (k == .cell) cells += 1;
    }
    try testing.expectEqual(@as(u32, 2), rows);
    try testing.expectEqual(@as(u32, 6), cells);
}

test "bridge: fenced code block language and content" {
    var td: TestDoc = undefined;
    try td.init("```zig\nconst x = 1;\n```\n");
    defer td.deinit();
    const d = &td.doc;
    try testing.expectEqualSlices(ir.BlockKind, &.{ .document, .code }, td.kinds());
    const code = d.blocks.get(1);
    const attr = d.codes.get(code.attr);
    try testing.expect(attr.fenced);
    try testing.expectEqualStrings("zig", d.str(attr.lang_start, attr.lang_len));
    try testing.expectEqual(@as(u32, 1), code.run_len);
    try testing.expectEqualStrings("const x = 1;\n", d.runText(code.run_start));
}

test "bridge: links classified and resolved; reference links share defs_hash" {
    var td: TestDoc = undefined;
    try td.init("[ext](https://e.com) [loc](a.md) [anchor](#s) [ref][r]\n\n[r]: https://ref.com\n");
    defer td.deinit();
    const d = &td.doc;
    try testing.expectEqual(@as(usize, 4), d.links.len);
    try testing.expectEqual(ir.LinkKind.external, d.links.get(0).kind);
    try testing.expectEqual(ir.LinkKind.local_md, d.links.get(1).kind);
    try testing.expectEqual(ir.LinkKind.anchor, d.links.get(2).kind);
    try testing.expectEqual(ir.LinkKind.external, d.links.get(3).kind);
    try testing.expectEqualStrings("https://ref.com", d.linkHref(3));
    // The paragraph uses links → its key includes defs_hash; a plain paragraph's does not.
    try testing.expect(d.blocks.get(1).key != 0);
}

test "bridge: footnote definition and reference" {
    var td: TestDoc = undefined;
    try td.init("Text[^1].\n\n[^1]: the note\n");
    defer td.deinit();
    const d = &td.doc;
    try testing.expectEqual(@as(usize, 1), d.footnote_defs.len);
    try testing.expectEqualStrings("1", d.str(d.footnote_defs.get(0).label_start, d.footnote_defs.get(0).label_len));
    var refs: u32 = 0;
    for (d.runs.items(.kind)) |k| {
        if (k == .footnote_ref) refs += 1;
    }
    try testing.expectEqual(@as(u32, 1), refs);
}

test "bridge: sourcepos byte offsets" {
    var td: TestDoc = undefined;
    const source = "# Head\n\npara one\npara two\n";
    try td.init(source);
    defer td.deinit();
    const d = &td.doc;
    // heading block spans the whole line "# Head" (markers included); its run text is "Head".
    const h = d.blocks.get(1);
    try testing.expectEqualStrings("# Head", source[h.src_start..h.src_end]);
    try testing.expectEqualStrings("Head", d.runText(h.run_start));
    // paragraph spans lines 3-4.
    const p = d.blocks.get(2);
    try testing.expectEqualStrings("para one\npara two", source[p.src_start..p.src_end]);
}

test "bridge: image alt text collected into the image run" {
    var td: TestDoc = undefined;
    try td.init("![a *b* c](img.png)\n");
    defer td.deinit();
    const d = &td.doc;
    var image_run: ?u32 = null;
    for (d.runs.items(.kind), 0..) |k, i| {
        if (k == .image) image_run = @intCast(i);
    }
    const r = d.runs.get(image_run.?);
    try testing.expectEqualStrings("a b c", d.runText(image_run.?));
    try testing.expectEqualStrings("img.png", d.linkHref(d.imageSrc(image_run.?)));
    try testing.expectEqual(none, r.link); // in no link
    // Only the image run, no separate alt text runs.
    try testing.expectEqual(@as(usize, 1), d.runs.len);
}

test "bridge: an image in a link keeps both (a README badge); a nested image adds only its alt" {
    // Found by the spec structure tests: the image's source used to replace the enclosing link,
    // and `![a ![b](u)](v)` panicked (the inner image reset the alt being collected).
    var td: TestDoc = undefined;
    try td.init("[![ci](badge.svg \"t\")](https://ci.example) ![a ![b](u)](v)\n");
    defer td.deinit();
    const d = &td.doc;
    try testing.expectEqual(@as(usize, 2), d.images.len);
    const badge = d.images.get(0);
    try testing.expectEqual(ir.RunKind.image, d.runs.items(.kind)[badge.run]);
    try testing.expectEqualStrings("badge.svg", d.linkHref(badge.src));
    try testing.expectEqualStrings("t", d.linkTitle(badge.src));
    const run = d.runs.get(badge.run);
    try testing.expect(run.style.link);
    try testing.expectEqualStrings("https://ci.example", d.linkHref(run.link));
    const nested = d.images.get(1);
    try testing.expectEqualStrings("a b", d.runText(nested.run));
    try testing.expectEqualStrings("v", d.linkHref(d.imageSrc(nested.run)));
    try testing.expectEqual(none, d.runs.items(.link)[nested.run]);
}

test "bridge: soft and hard breaks" {
    var td: TestDoc = undefined;
    try td.init("a\nb\\\nc\n");
    defer td.deinit();
    const d = &td.doc;
    var soft: u32 = 0;
    var hard: u32 = 0;
    for (d.runs.items(.kind)) |k| {
        if (k == .soft_break) soft += 1;
        if (k == .hard_break) hard += 1;
    }
    try testing.expectEqual(@as(u32, 1), soft);
    try testing.expectEqual(@as(u32, 1), hard);
}

test "bridge: keys stable across re-parse, change with source, zero below top level" {
    var a: TestDoc = undefined;
    try a.init("# Same\n\nbody\n");
    defer a.deinit();
    var b: TestDoc = undefined;
    try b.init("# Same\n\nbody\n");
    defer b.deinit();
    try testing.expectEqual(a.doc.blocks.get(1).key, b.doc.blocks.get(1).key);
    try testing.expectEqual(a.doc.blocks.get(2).key, b.doc.blocks.get(2).key);
    // Non-top-level blocks (none here besides document) — heading/paragraph are top-level.
    var c: TestDoc = undefined;
    try c.init("# Different\n\nbody\n");
    defer c.deinit();
    try testing.expect(a.doc.blocks.get(1).key != c.doc.blocks.get(1).key);
    try testing.expectEqual(a.doc.blocks.get(2).key, c.doc.blocks.get(2).key);
    // A nested block (list item paragraph) has key 0.
    var n: TestDoc = undefined;
    try n.init("- item\n");
    defer n.deinit();
    for (n.doc.blocks.items(.key), n.doc.blocks.items(.parent)) |key, parent| {
        if (parent != 0) try testing.expectEqual(@as(u64, 0), key);
    }
}

test "bridge: every run text is valid UTF-8, even from malformed source" {
    var td: TestDoc = undefined;
    try td.init("caf\xC3\xA9 \xFF\xFE na\xC3\xAFve\n");
    defer td.deinit();
    for (0..td.doc.runs.len) |i| {
        _ = try std.unicode.utf8CountCodepoints(td.doc.runText(@intCast(i)));
    }
}

test "bridge: blockquote nests a paragraph" {
    var td: TestDoc = undefined;
    try td.init("> quoted\n");
    defer td.deinit();
    const d = &td.doc;
    try testing.expectEqualSlices(ir.BlockKind, &.{ .document, .quote, .paragraph }, td.kinds());
    try testing.expectEqual(@as(u32, 1), d.blocks.get(0).first_child);
    try testing.expectEqual(@as(u32, 2), d.blocks.get(1).first_child);
    try testing.expectEqual(@as(u32, 1), d.blocks.get(2).parent);
    try testing.expectEqualStrings("quoted", d.runText(d.blocks.get(2).run_start));
}

test "bridge: src_end never precedes src_start (cmark HTML-block edge, README bug)" {
    const io = std.testing.io;
    const src = try std.Io.Dir.cwd().readFileAlloc(io, "tests/bench/nixpkgs-readme.md", testing.allocator, .limited(limits.doc_bytes_max));
    defer testing.allocator.free(src);
    var td: TestDoc = undefined;
    try td.init(src);
    defer td.deinit();
    for (0..td.doc.blocks.len) |i| {
        const b = td.doc.blocks.get(i);
        try testing.expect(b.src_end >= b.src_start);
        try testing.expect(b.src_end <= src.len);
    }
}

test "bridge: code under a del records its parent element (GitHub's `del code { text-decoration: inherit }`)" {
    // The five cases measured in Chromium (M2 fidelity follow-up 4): only a `del` or an `a` as the
    // code's parent passes lines on; `strong` in between passes none; a `del` inside a link is
    // marked so its line takes the link's colour.
    const cases = [_]struct { source: []const u8, code: ir.Style }{
        .{ .source = "~~a `x` b~~\n", .code = .{ .strike = true, .code = true, .code_parent = .del } },
        .{ .source = "~~a **`x`** b~~\n", .code = .{ .strike = true, .bold = true, .code = true } },
        .{ .source = "**~~a `x` b~~**\n", .code = .{ .strike = true, .bold = true, .code = true, .code_parent = .del } },
        .{ .source = "~~a [`x`](#y) b~~\n", .code = .{ .strike = true, .link = true, .code = true, .code_parent = .link } },
        .{ .source = "[~~a `x` b~~](#y)\n", .code = .{ .strike = true, .link = true, .strike_in_link = true, .code = true, .code_parent = .del } },
        .{ .source = "a `x` [`y`](#z)\n", .code = .{ .code = true } }, // no del: no inherited lines
    };
    for (cases) |case| {
        var td: TestDoc = undefined;
        try td.init(case.source);
        defer td.deinit();
        const p = td.doc.blocks.get(1);
        var found = false;
        for (p.run_start..p.run_start + p.run_len) |i| {
            const r = td.doc.runs.get(@intCast(i));
            if (!r.style.code) continue;
            try testing.expectEqual(case.code, r.style);
            found = true;
            break;
        }
        try testing.expect(found);
        // The del's own text ("a "): marked as in a link only when the link encloses the del.
        const first = td.doc.runs.get(p.run_start).style;
        try testing.expectEqual(case.code.strike_in_link, first.strike_in_link);
    }
}
