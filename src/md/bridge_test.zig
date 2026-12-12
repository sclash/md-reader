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
        const tree = try cmark.parse(std.testing.io, &self.parse_arena, source);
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

test "bridge: GitHub's math delimiters become math runs (M7)" {
    var td: TestDoc = undefined;
    try td.init("Inline $x^2$ and $`a_b`$ and $$\\frac{1}{2}$$.\n\n```math\n\\mathbb{R}\n```\n\nNot math: \\$5, $ 6$.\n");
    defer td.deinit();
    const d = &td.doc;
    try testing.expectEqualSlices(ir.BlockKind, &.{ .document, .paragraph, .math, .paragraph }, td.kinds());
    const p = d.blocks.get(1);
    try testing.expectEqual(@as(u32, 7), p.run_len);
    const texts = [_][]const u8{ "Inline ", "x^2", " and ", "a_b", " and ", "\\frac{1}{2}", "." };
    for (0..7) |i| {
        const r = d.runs.get(p.run_start + @as(u32, @intCast(i)));
        if (i % 2 == 0) {
            try testing.expectEqual(ir.RunKind.text, r.kind);
        } else {
            try testing.expectEqual(ir.RunKind.math_inline, r.kind);
        }
        try testing.expectEqualStrings(texts[i], d.runText(p.run_start + @as(u32, @intCast(i))));
    }
    // `$$…$$` is display; the fence is a `math` block whose one run is display too.
    try testing.expect(!d.runs.get(p.run_start + 1).style.math_display);
    try testing.expect(d.runs.get(p.run_start + 5).style.math_display);
    const block = d.blocks.get(2);
    try testing.expectEqual(ir.RunKind.math_inline, d.runs.get(block.run_start).kind);
    try testing.expect(d.runs.get(block.run_start).style.math_display);
    // `\$5` and `$ 6$` (a space after the opener) are text.
    const tail = d.blocks.get(3);
    var math_runs: u32 = 0;
    for (tail.run_start..tail.run_start + tail.run_len) |r| {
        if (d.runs.items(.kind)[r] == .math_inline) math_runs += 1;
    }
    try testing.expectEqual(@as(u32, 0), math_runs);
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

test "bridge: image dimensions take pixels with a unit and percentages" {
    // The README corpus: rust's logo is `width="50%"`, nixpkgs' is `width="500px"`.
    var td: TestDoc = undefined;
    try td.init(
        \\<img src="px.png" width="500px" height="28">
        \\<img src="percent.png" width="50%">
    );
    defer td.deinit();
    const d = &td.doc;
    try testing.expectEqual(@as(usize, 2), d.images.len);
    const px = d.images.get(0);
    try testing.expectEqual(@as(u16, 500), px.width_px);
    try testing.expectEqual(@as(u16, 28), px.height_px);
    try testing.expectEqual(@as(u8, 0), px.width_percent);
    const percent = d.images.get(1);
    try testing.expectEqual(@as(u16, 0), percent.width_px);
    try testing.expectEqual(@as(u8, 50), percent.width_percent);
}

test "bridge: HTML subset builds details, picture sources, align and table header cells" {
    var td: TestDoc = undefined;
    try td.init(
        \\<p align="center"><img src="a.png" width="16" height="9" alt="logo"></p>
        \\
        \\<details><summary>Closed</summary>
        \\
        \\hidden
        \\
        \\</details>
        \\<details open><summary>Open</summary>
        \\
        \\shown
        \\
        \\</details>
        \\<table><thead><tr><th align="right">H</th></tr></thead>
        \\<tbody><tr><td>c</td></tr></tbody></table>
        \\<picture><source media="(prefers-color-scheme: dark)" srcset="dark.png 1x">
        \\<img src="fallback.png" alt="theme"></picture>
    );
    defer td.deinit();
    const d = &td.doc;
    // `details` lists both folds in document order; the `open` attribute is the block's attr.
    try testing.expectEqualSlices(u32, &.{ 2, 5 }, d.details.items);
    try testing.expectEqual(@as(u32, 0), d.blocks.items(.attr)[2]);
    try testing.expectEqual(@as(u32, 1), d.blocks.items(.attr)[5]);
    // The first image's size comes from the HTML attributes; its source is the fallback.
    const div = d.blocks.get(1);
    try testing.expectEqual(ir.BlockKind.html_div, div.kind);
    try testing.expectEqual(ir.HtmlAttr.Align.center, d.html_attrs.get(div.attr).text_align);
    const logo = d.images.get(0);
    try testing.expectEqual(@as(u16, 16), logo.width_px);
    try testing.expectEqual(@as(u16, 9), logo.height_px);
    try testing.expectEqualStrings("a.png", d.imageHref(0, false));
    // The `<picture>`'s dark source is chosen in dark mode; light falls back to `<img src>`.
    const theme = d.images.get(1);
    try testing.expectEqual(@as(u16, 1), theme.sources_len);
    try testing.expectEqualStrings("dark.png", d.imageHref(1, true));
    try testing.expectEqualStrings("fallback.png", d.imageHref(1, false));
    // A `thead` row marks its cells as headers; `align=right` is the cell's text align.
    var header = false;
    var right = false;
    for (d.blocks.items(.kind), 0..) |kind, index| {
        if (kind != .cell) continue;
        const attr = d.blocks.items(.attr)[index];
        if (attr != none and d.html_attrs.get(attr).text_align == .end) right = true;
        if (d.blocks.items(.parent)[index] != none and d.blocks.items(.kind)[d.blocks.items(.parent)[index]] == .row and
            d.blocks.items(.attr)[d.blocks.items(.parent)[index]] == 1) header = true;
    }
    try testing.expect(right and header);
}

test "bridge: HTML block run spans never overlap a later block's (no image drawn twice)" {
    // Found by the README corpus (hoppscotch): `<p>` content, a `<br/>` and a second `<p>` in one
    // HTML block left the first `<p>`'s run span covering runs emitted for the later blocks, so
    // layout drew the banner twice (and with two image entries in the first shape tried). The
    // root's span is computed only when it never got one; a closed leaf keeps what it had.
    var td: TestDoc = undefined;
    try td.init(
        \\<div align="center">
        \\  <a href="https://example.com"><img src="avatar.png" alt="avatar"></a>
        \\  <h3>Title</h3>
        \\  <p>
        \\
        \\[![badge](b.svg)](https://ci.example)
        \\
        \\  </p>
        \\  <p><sub>Built with ...</sub></p>
        \\  <br />
        \\  <p><a href="https://example.com"><picture>
        \\    <source media="(prefers-color-scheme: dark)" srcset="dark.png">
        \\    <img alt="banner" src="dark.png"></picture></a></p>
        \\</div>
    );
    defer td.deinit();
    const d = &td.doc;
    try testing.expectEqual(@as(usize, 3), d.images.len);
    // One image run, in exactly one block's run span. An overlapping span would draw it twice.
    var owners: [3]u32 = @splat(0);
    for (0..d.blocks.len) |i| {
        const block = d.blocks.get(@intCast(i));
        if (block.run_start == none or block.run_len == 0) continue;
        for (block.run_start..block.run_start + block.run_len) |run| {
            if (d.runs.items(.kind)[run] != .image) continue;
            owners[d.imageIndex(@intCast(run))] += 1;
        }
    }
    for (owners) |count| try testing.expectEqual(@as(u32, 1), count);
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

// --- M2 review regressions: each input is the reviewer's probe ---

/// The top-level block `n` (0-based) of a parsed document.
fn topLevel(d: *const ir.Doc, n: u32) ir.Block {
    var index = d.blocks.get(0).first_child;
    for (0..n) |_| index = d.blocks.get(index).next_sibling;
    return d.blocks.get(index);
}

test "bridge: a task item whose first child is a setext heading keeps the marker as text (GitHub)" {
    var td: TestDoc = undefined;
    try td.init("- [ ] Title\n  ---\n  more\n"); // asserted at bridge.zig:192 (M2 review)
    defer td.deinit();
    const d = &td.doc;
    try testing.expectEqualSlices(ir.BlockKind, &.{ .document, .list, .item, .heading, .paragraph }, td.kinds());
    // `<h2>[ ] Title</h2>` on GitHub: the marker is the heading's text; no checkbox anywhere.
    const heading = d.blocks.get(3);
    try testing.expectEqual(ir.RunKind.text, d.runs.get(heading.run_start).kind);
    const marker = d.runs.get(heading.run_start);
    try testing.expectEqualStrings("[ ] ", d.str(marker.text_start, marker.text_len));
    for (d.runs.items(.kind)) |kind| try testing.expect(kind != .checkbox_checked and kind != .checkbox_unchecked);
}

test "bridge: list nesting past cmark's per-line cap (≈ 300 levels across lines) builds with exact depths" {
    // cmark caps list nesting at 100 per line; tab-indented continuations stack it further. The
    // depth used to be a scan of the whole stack per list (quadratic), overflowing u16 at 65 536;
    // it now rides on the block stack and saturates (`+|`). This size guards the bookkeeping, not
    // the overflow (65 536 levels need ≈ 2 GB of tabs) nor the old cost (M2 review re-probe).
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(testing.allocator);
    for (0..6) |k| {
        try source.appendNTimes(testing.allocator, '\t', k * 99 / 2);
        for (0..99) |_| try source.appendSlice(testing.allocator, "- ");
        try source.appendSlice(testing.allocator, "x\n");
    }
    var td: TestDoc = undefined;
    try td.init(source.items);
    defer td.deinit();
    // Lists come in pre-order, and each one here nests in the one before: depths 0, 1, 2, …
    for (td.doc.lists.items(.depth), 0..) |depth, i| try testing.expectEqual(@as(u16, @intCast(i)), depth);
    try testing.expect(td.doc.lists.len >= 200);
}

test "bridge: a bare CR ends a line (offsets and keys follow the right block)" {
    var a: TestDoc = undefined;
    try a.init("a\r\rbbb\r");
    defer a.deinit();
    var b: TestDoc = undefined;
    try b.init("a\r\rccc\r");
    defer b.deinit();
    const second_a = topLevel(&a.doc, 1);
    try testing.expectEqual(@as(u32, 3), second_a.src_start);
    try testing.expectEqual(@as(u32, 6), second_a.src_end);
    try testing.expect(second_a.key != topLevel(&b.doc, 1).key);
}

test "bridge: offsets past NULs and invalid UTF-8 are raw bytes (cmark counts U+FFFD's 3)" {
    var td: TestDoc = undefined;
    try td.init("a\x00\x00\x00\x00\x00\x00\x00\x00b\n\nsecond\n\n| a\xff | b |\n|---|---|\n| \x00c | d |\n");
    defer td.deinit();
    const first = topLevel(&td.doc, 0);
    try testing.expectEqual(@as(u32, 0), first.src_start);
    try testing.expectEqual(@as(u32, 10), first.src_end);
    const second = topLevel(&td.doc, 1);
    try testing.expectEqualStrings("second", td.doc.source[second.src_start..second.src_end]);
    // The cell after a NUL on its row: `d`, at its raw columns.
    const table = topLevel(&td.doc, 2);
    const body_row = td.doc.blocks.get(table.first_child).next_sibling;
    const last_cell = td.doc.blocks.get(td.doc.blocks.get(td.doc.blocks.get(body_row).first_child).next_sibling);
    try testing.expectEqualStrings(" d ", td.doc.source[last_cell.src_start..last_cell.src_end]);
}

test "bridge: a dirty source maps offsets in O(log n), and a sequence cut by the line's end swallows the rest of it as cmark does" {
    // `\xF0` then `A` at a line's end: cmark's check sees the line only, so U+FFFD takes both bytes.
    var td: TestDoc = undefined;
    try td.init("ab\xF0A\n\nnext\n");
    defer td.deinit();
    const first = topLevel(&td.doc, 0);
    try testing.expectEqual(@as(u32, 4), first.src_end);
    try testing.expectEqualStrings("next", td.doc.source[topLevel(&td.doc, 1).src_start..topLevel(&td.doc, 1).src_end]);
    // 3 000 nested quotes, one invalid byte later: offsets used to re-walk the line per block.
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(testing.allocator);
    for (0..3000) |_| try source.appendSlice(testing.allocator, "> ");
    try source.appendSlice(testing.allocator, "x\n\nend \xff\n");
    var deep: TestDoc = undefined;
    try deep.init(source.items);
    defer deep.deinit();
    const last = topLevel(&deep.doc, 1);
    try testing.expectEqual(@as(u32, @intCast(source.items.len - 1)), last.src_end);
}

test "bridge: a NUL after a cut UTF-8 lead is U+FFFD before validation, as in cmark (M2 re-probe)" {
    // cmark sees `ab F0 EF BF BD c`: F0 is invalid (EF is no continuation), the NUL's U+FFFD
    // stays: 9 processed bytes for 5 raw ones.
    var td: TestDoc = undefined;
    try td.init("ab\xF0\x00c\n\nnext\n");
    defer td.deinit();
    const first = topLevel(&td.doc, 0);
    try testing.expectEqual(@as(u32, 0), first.src_start);
    try testing.expectEqual(@as(u32, 5), first.src_end);
    const second = topLevel(&td.doc, 1);
    try testing.expectEqualStrings("next", td.doc.source[second.src_start..second.src_end]);
}

test "bridge: an invalid 4-byte sequence is one 3-byte U+FFFD: processed shorter than raw (M2 re-probe)" {
    for ([_][]const u8{ "\xF0\x80\x80\x80", "\xF4\x90\x80\x80", "\xF5\x8F\x90\x8F" }) |bad| {
        for ([_]bool{ true, false }) |at_line_start| {
            var source: std.ArrayList(u8) = .empty;
            defer source.deinit(testing.allocator);
            try source.appendSlice(testing.allocator, "x\n\n");
            if (!at_line_start) try source.appendSlice(testing.allocator, "ab");
            try source.appendSlice(testing.allocator, bad);
            try source.appendSlice(testing.allocator, "b\n\nnext\n");
            var td: TestDoc = undefined;
            try td.init(source.items);
            defer td.deinit();
            const second = topLevel(&td.doc, 1);
            try testing.expectEqual(@as(u32, 3), second.src_start);
            try testing.expectEqualStrings(source.items[3 .. std.mem.indexOfScalarPos(u8, source.items, 3, '\n').?], td.doc.source[second.src_start..second.src_end]);
            try testing.expectEqualStrings("next", td.doc.source[topLevel(&td.doc, 2).src_start..topLevel(&td.doc, 2).src_end]);
        }
    }
    var lone: TestDoc = undefined;
    try lone.init("\xF5\x8F\x90\x8F"); // the reviewer's minimal fuzz input
    defer lone.deinit();
}
