//! Incremental reparse (ADR-044) against the full parse: every version built by splicing must be
//! the IR a full parse of the same text gives, table by table (strings compared by content, since
//! the splice keeps the old arena's offsets). Random edits of every fixture, the nixpkgs README
//! and each cmark spec example (set in plain paragraphs, so its window is a small part of the
//! document), chained as in the app: each version is spliced from the one before.
const std = @import("std");
const core = @import("core");
const limits = @import("limits");
const cmark = @import("cmark.zig");
const ir = @import("ir.zig");
const bridge = @import("bridge.zig");
const md_parse = @import("parse.zig");
const incremental = @import("incremental.zig");
const spec_test = @import("spec_test.zig");
const dump = @import("dump.zig");

const testing = std.testing;
const BoundedArena = core.BoundedArena;

/// One version's arenas, like a `Generation`'s.
const Version = struct {
    ir_arena: BoundedArena,
    strings: BoundedArena,
    source: std.ArrayList(u8) = .empty,
    doc: ir.Doc = undefined,
    filled: bool = false,

    fn init(version: *Version) !void {
        version.* = .{ .ir_arena = try .init(limits.ir_arena_bytes), .strings = undefined };
        errdefer version.ir_arena.deinit();
        version.strings = try .init(limits.ir_strings_bytes);
    }

    fn deinit(version: *Version) void {
        version.clear();
        version.source.deinit(testing.allocator);
        version.strings.deinit();
        version.ir_arena.deinit();
    }

    fn clear(version: *Version) void {
        if (version.filled) version.doc.deinit();
        version.filled = false;
        version.ir_arena.reset(version.ir_arena.usedBytes());
        version.strings.reset(version.strings.usedBytes());
    }

    fn setSource(version: *Version, text: []const u8) !void {
        version.clear();
        version.source.clearRetainingCapacity();
        try version.source.appendSlice(testing.allocator, text);
    }

    fn parseFull(version: *Version, parse_arena: *BoundedArena) !void {
        defer parse_arena.reset(0);
        const parsed = try md_parse.parse(testing.io, parse_arena, version.source.items);
        version.doc = try bridge.buildWithFrontMatter(&version.ir_arena, &version.strings, version.source.items, parsed.tree, parsed.front_matter);
        version.filled = true;
    }

    /// Splices from `previous`, or parses in full when `reparse` says so. Returns the outcome.
    fn parseFrom(version: *Version, previous: *const Version, parse_arena: *BoundedArena) !?incremental.Fallback {
        defer parse_arena.reset(0);
        const outcome = try incremental.reparse(testing.io, parse_arena, &version.ir_arena, &version.strings, &previous.doc, version.source.items);
        switch (outcome) {
            .spliced => |doc| {
                version.doc = doc;
                version.filled = true;
                return null;
            },
            .full => |reason| {
                version.clear();
                try version.parseFull(parse_arena);
                return reason;
            },
        }
    }
};

/// Snippets an edit inserts: Markdown that opens, closes or continues blocks, plus plain text.
const snippets = [_][]const u8{
    "a",     "word ", " ",        "\n",     "\n\n",   "- ",      "* ",    "1. ",   "> ",     "    ", "\t",  "#",       "## ",
    "*",     "**",    "_",        "`",      "```",    "~~~",     "```\n", "[",     "]",      "](u)", "[x]", "]: /u",   "[^1]",
    "|",     "| a |", "|---|",    "---",    "===",    "<!--",    "-->",   "<div>", "</div>", "<pre>", "\r\n", "- [ ] ", ":+1:",
    "[!NOTE]", "é", "\xff", "\u{FEFF}", "\x00", "~~", "https://e.com ", "\\", "&amp;", "  \n",
};

/// Applies one random edit to `text`: insert a snippet, delete up to 24 bytes, or replace them.
/// `focus` (a byte range) receives most edits, so a spec example inside filler gets them.
fn edit(random: std.Random, text: *std.ArrayList(u8), focus: [2]usize) !void {
    const lo = @min(focus[0], text.items.len);
    const hi = @min(focus[1], text.items.len);
    const at = if (random.uintLessThan(u8, 8) == 0 or hi <= lo) random.uintAtMost(usize, text.items.len) else lo + random.uintAtMost(usize, hi - lo);
    const delete = if (random.boolean()) @min(random.uintAtMost(usize, 24), text.items.len - at) else 0;
    const insert: []const u8 = if (delete == 0 or random.boolean()) snippets[random.uintLessThan(usize, snippets.len)] else "";
    try text.replaceRange(testing.allocator, at, delete, insert);
}

const Tally = struct {
    spliced: u32 = 0,
    full: [@typeInfo(incremental.Fallback).@"enum".field_names.len]u32 = @splat(0),
};

/// `edits` random edits of `start`, each version spliced from the one before and compared with a
/// full parse of the same text.
fn fuzz(seed: u64, start: []const u8, focus: [2]usize, edits: u32, tally: *Tally) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    var parse_arena: BoundedArena = try .init(limits.parse_arena_bytes);
    defer parse_arena.deinit();
    var versions: [2]Version = undefined;
    try versions[0].init();
    defer versions[0].deinit();
    try versions[1].init();
    defer versions[1].deinit();
    var full: Version = undefined;
    try full.init();
    defer full.deinit();

    try versions[0].setSource(start);
    try versions[0].parseFull(&parse_arena);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, start);
    var current: u1 = 0;
    for (0..edits) |step| {
        try edit(random, &text, focus);
        const next = &versions[current ^ 1];
        try next.setSource(text.items);
        const reason = try next.parseFrom(&versions[current], &parse_arena);
        if (reason) |r| tally.full[@intFromEnum(r)] += 1 else tally.spliced += 1;
        try full.setSource(text.items);
        try full.parseFull(&parse_arena);
        expectSameIr(&full.doc, &next.doc) catch |err| {
            std.debug.print("seed {d}, edit {d}: the spliced IR differs; before:\n{f}\nafter:\n{f}\n", .{ seed, step, std.zig.fmtString(versions[current].source.items), std.zig.fmtString(text.items) });
            printDump("full", &full.doc);
            printDump("spliced", &next.doc);
            return err;
        };
        current ^= 1;
    }
}

test "incremental reparse gives the full parse's IR: fixtures and the README" {
    var tally: Tally = .{};
    const fixtures = .{ "empty.md", "frontmatter.md", "m1-mixed-scripts.md", "m2-alerts.md", "m2-blocks.md", "m2-code.md", "m2-decorations.md", "m2-fallback.md", "m2-footnotes.md", "m2-inline.md", "m2-lists.md", "m2-tables.md" };
    inline for (fixtures, 0..) |name, i| {
        const text = @embedFile("fixture:" ++ name);
        try fuzz(0x6b00 + i, text, .{ 0, text.len }, 150, &tally);
    }
    const readme = @embedFile("nixpkgs-readme.md");
    try fuzz(0x6b6b, readme, .{ 0, readme.len }, 120, &tally);
    // Both ways are exercised: splices, and the fallbacks a fixture reaches (measured 2026-12-06:
    // 427 spliced, 586 definitions, 317 reference, 22 cut, 418 large). `strings` is a long-splice
    // backstop no short edit reaches; `reference` is shadowed by `html` once a document holds raw
    // HTML (the README does), so both may be 0.
    try testing.expect(tally.spliced * 5 > total(tally));
    try testing.expect(tally.full[1] > 0); // html
    try testing.expect(tally.full[2] > 0); // definitions
    try testing.expect(tally.full[4] > 0); // cut
    try testing.expect(tally.full[5] > 0); // large
}

test "incremental: a document with HTML still splices edits in plain text" {
    var parse_arena: BoundedArena = try .init(limits.parse_arena_bytes);
    defer parse_arena.deinit();
    var old: Version = undefined;
    try old.init();
    defer old.deinit();
    var new: Version = undefined;
    try new.init();
    defer new.deinit();
    var full: Version = undefined;
    try full.init();
    defer full.deinit();
    const before = "Plain one.\n\n<details><summary>Fold</summary>\n\nHidden.\n\n</details>\n\nPlain two.\n";
    const after = "Plain one changed.\n\n<details><summary>Fold</summary>\n\nHidden.\n\n</details>\n\nPlain two.\n";
    try old.setSource(before);
    try old.parseFull(&parse_arena);
    try new.setSource(after);
    const reason = try new.parseFrom(&old, &parse_arena);
    try testing.expectEqual(@as(?incremental.Fallback, null), reason);
    try full.setSource(after);
    try full.parseFull(&parse_arena);
    try expectSameIr(&full.doc, &new.doc);
}

test "incremental: the HTML fixture always matches the full parse" {
    var tally: Tally = .{};
    const text = @embedFile("fixture:m5-html.md");
    try fuzz(0x6b99, text, .{ 0, text.len }, 40, &tally);
    try testing.expect(tally.full[1] > 0);
}

test "incremental: edits after frontmatter splice; edits touching frontmatter force a full parse" {
    const doc_start =
        "---\n" ++
        "title: Doc\n" ++
        "tags: [a, b]\n" ++
        "---\n\n" ++
        "Paragraph one.\n\n" ++
        "Paragraph two.\n\n" ++
        "Paragraph three.\n";
    const edited_body =
        "---\n" ++
        "title: Doc\n" ++
        "tags: [a, b]\n" ++
        "---\n\n" ++
        "Paragraph one.\n\n" ++
        "Paragraph two changed.\n\n" ++
        "Paragraph three.\n";
    try testing.expectEqual(@as(?incremental.Fallback, null), try expectSplice(doc_start, edited_body));
    const edited_fm =
        "---\n" ++
        "title: Changed\n" ++
        "tags: [a, b]\n" ++
        "---\n\n" ++
        "Paragraph one.\n\n" ++
        "Paragraph two.\n\n" ++
        "Paragraph three.\n";
    try testing.expectEqual(@as(?incremental.Fallback, .frontmatter), try expectSplice(doc_start, edited_fm));
    const deleted_fm =
        "Paragraph one.\n\n" ++
        "Paragraph two.\n\n" ++
        "Paragraph three.\n";
    try testing.expectEqual(@as(?incremental.Fallback, .frontmatter), try expectSplice(doc_start, deleted_fm));
}

test "incremental: inserting frontmatter at the start forces a full parse" {
    const before = "# Title\n\nBody.\n";
    const after = "---\ntitle: T\n---\n\n# Title\n\nBody.\n";
    try testing.expectEqual(@as(?incremental.Fallback, .frontmatter), try expectSplice(before, after));
}
/// Splices `after` from a full parse of `before` and compares it with a full parse of `after`.
fn expectSplice(before: []const u8, after: []const u8) !?incremental.Fallback {
    var parse_arena: BoundedArena = try .init(limits.parse_arena_bytes);
    defer parse_arena.deinit();
    var old: Version = undefined;
    try old.init();
    defer old.deinit();
    var new: Version = undefined;
    try new.init();
    defer new.deinit();
    var full: Version = undefined;
    try full.init();
    defer full.deinit();
    try old.setSource(before);
    try old.parseFull(&parse_arena);
    try new.setSource(after);
    const reason = try new.parseFrom(&old, &parse_arena);
    try full.setSource(after);
    try full.parseFull(&parse_arena);
    try expectSameIr(&full.doc, &new.doc);
    return reason;
}

test "incremental reparse: the new text ends at a cut after a lone CR (M3 review)" {
    // Read one byte past the new text when checking for a split CRLF.
    _ = try expectSplice("para\r\rnext\r", "para\r\r");
}

test "incremental: HTML attributes and picture sources outside the window are spliced" {
    // A plain-text edit between raw HTML blocks: the splice keeps the blocks, and their `attr`
    // indexes `html_attrs`/`image_sources`; before M5's exit those tables were dropped (layout
    // then read an empty table and panicked on the second OPEN of such a document).
    const before =
        "<p align=\"center\"><img src=\"a.png\" width=\"50%\"></p>\n\n" ++
        "Plain one.\n\n" ++
        "<p align=\"right\">Two</p>\n\n" ++
        "<picture><source media=\"(prefers-color-scheme: dark)\" srcset=\"dark.png\"><img src=\"light.png\" alt=\"a logo\"></picture>\n";
    const after =
        "<p align=\"center\"><img src=\"a.png\" width=\"50%\"></p>\n\n" ++
        "Plain [one](changed).\n\n" ++
        "<p align=\"right\">Two</p>\n\n" ++
        "<picture><source media=\"(prefers-color-scheme: dark)\" srcset=\"dark.png\"><img src=\"light.png\" alt=\"a logo\"></picture>\n";
    const reason = try expectSplice(before, after);
    try testing.expectEqual(@as(?incremental.Fallback, null), reason);
}

test "incremental reparse gives the full parse's IR: long chains of edits (M3 review)" {
    // The fixed seeds above missed two divergences the M3 review found with other seeds and
    // longer chains (a read past a text ending at a cut; the document's end after an ATX heading
    // on the last line). Long chains drift into bracket-heavy text, so mostly full parses: only
    // the IR is checked here, not the share of splices.
    var tally: Tally = .{};
    const fixtures = .{ "m2-blocks.md", "m2-code.md", "m2-lists.md", "m2-tables.md" };
    inline for (fixtures, 0..) |name, i| {
        const text = @embedFile("fixture:" ++ name);
        try fuzz(0xbeef00 + i, text, .{ 0, text.len }, 600, &tally);
    }
    const readme = @embedFile("nixpkgs-readme.md");
    try fuzz(0xbeef, readme, .{ 0, readme.len }, 400, &tally);
    try testing.expect(tally.spliced > 0);
}

test "incremental reparse gives the full parse's IR: cmark's spec examples among paragraphs" {
    var tally: Tally = .{};
    var buffer: [16 * 1024]u8 = undefined;
    var doc: std.ArrayList(u8) = .empty;
    defer doc.deinit(testing.allocator);
    const filler = "Filler paragraph one.\n\nFiller paragraph two.\n\n# Filler heading\n\nFiller three.\n\n";
    var seed: u64 = 0x9a11;
    for ([_][]const u8{ @embedFile("cmark-spec.txt"), @embedFile("cmark-extensions.txt"), @embedFile("cmark-regression.txt") }) |spec| {
        var examples: spec_test.Examples = .{ .rest = spec };
        while (examples.next(&buffer)) |example| : (seed += 1) {
            doc.clearRetainingCapacity();
            try doc.appendSlice(testing.allocator, filler);
            try doc.appendSlice(testing.allocator, example.markdown);
            try doc.appendSlice(testing.allocator, "\n" ++ filler);
            fuzz(seed, doc.items, .{ filler.len, filler.len + example.markdown.len }, 40, &tally) catch |err| {
                std.debug.print("spec example at line {d}\n", .{example.line});
                return err;
            };
        }
    }
    try testing.expect(tally.spliced * 2 > total(tally));
}

fn printDump(name: []const u8, doc: *const ir.Doc) void {
    var buffer: [8192]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    dump.write(doc, &writer) catch {};
    std.debug.print("--- {s} (line starts {any}):\n{s}\n", .{ name, doc.line_starts.items[0..@min(doc.line_starts.items.len, 24)], writer.buffered() });
}

fn total(tally: Tally) u32 {
    var sum = tally.spliced;
    for (tally.full) |count| sum += count;
    return sum;
}

/// Every table equal, strings by content.
fn expectSameIr(want: *const ir.Doc, got: *const ir.Doc) !void {
    try testing.expectEqualStrings(want.source, got.source);
    try testing.expectEqual(want.blocks.len, got.blocks.len);
    for (0..want.blocks.len) |i| try testing.expectEqual(want.blocks.get(i), got.blocks.get(i));
    try testing.expectEqual(want.runs.len, got.runs.len);
    for (0..want.runs.len) |i| {
        const a = want.runs.get(i);
        const b = got.runs.get(i);
        try testing.expectEqual(a.kind, b.kind);
        try testing.expectEqual(a.style, b.style);
        try testing.expectEqual(a.link, b.link);
        try testing.expectEqualStrings(want.str(a.text_start, a.text_len), got.str(b.text_start, b.text_len));
    }
    try testing.expectEqual(want.links.len, got.links.len);
    for (0..want.links.len) |i| {
        try testing.expectEqual(want.links.items(.kind)[i], got.links.items(.kind)[i]);
        try testing.expectEqualStrings(want.linkHref(@intCast(i)), got.linkHref(@intCast(i)));
        try testing.expectEqualStrings(want.linkTitle(@intCast(i)), got.linkTitle(@intCast(i)));
    }
    try testing.expectEqualSlices(u32, want.images.items(.run), got.images.items(.run));
    try testing.expectEqualSlices(u32, want.images.items(.src), got.images.items(.src));
    try testing.expectEqualSlices(u32, want.images.items(.sources_start), got.images.items(.sources_start));
    try testing.expectEqualSlices(u16, want.images.items(.sources_len), got.images.items(.sources_len));
    try testing.expectEqual(want.image_sources.len, got.image_sources.len);
    for (0..want.image_sources.len) |i| try testing.expectEqual(want.image_sources.get(i), got.image_sources.get(i));
    try testing.expectEqual(want.html_attrs.len, got.html_attrs.len);
    for (0..want.html_attrs.len) |i| try testing.expectEqual(want.html_attrs.get(i), got.html_attrs.get(i));
    try testing.expectEqualSlices(u32, want.details.items, got.details.items);
    // `has_html` is a conservative hint: a splice may keep a document flagged after its last tag
    // was edited out, but it must never lose a flag a full parse has (that would skip a needed
    // full parse on the next edit).
    if (want.has_html) try testing.expect(got.has_html);
    try testing.expectEqual(want.headings.len, got.headings.len);
    for (0..want.headings.len) |i| {
        const a = want.headings.get(i);
        const b = got.headings.get(i);
        try testing.expectEqual(a.level, b.level);
        try testing.expectEqual(a.block, b.block);
        try testing.expectEqualStrings(want.str(a.slug_start, a.slug_len), got.str(b.slug_start, b.slug_len));
    }
    try testing.expectEqual(want.lists.len, got.lists.len);
    for (0..want.lists.len) |i| try testing.expectEqual(want.lists.get(i), got.lists.get(i));
    try testing.expectEqual(want.codes.len, got.codes.len);
    for (0..want.codes.len) |i| {
        const a = want.codes.get(i);
        const b = got.codes.get(i);
        try testing.expectEqual(a.fenced, b.fenced);
        try testing.expectEqualStrings(want.str(a.lang_start, a.lang_len), got.str(b.lang_start, b.lang_len));
        try testing.expectEqualStrings(want.str(a.info_start, a.info_len), got.str(b.info_start, b.info_len));
    }
    try testing.expectEqual(want.tables.len, got.tables.len);
    for (0..want.tables.len) |i| try testing.expectEqual(want.tables.get(i), got.tables.get(i));
    try testing.expectEqual(want.footnote_defs.len, got.footnote_defs.len);
    for (0..want.footnote_defs.len) |i| {
        const a = want.footnote_defs.get(i);
        const b = got.footnote_defs.get(i);
        try testing.expectEqual(.{ a.ordinal, a.ref_count, a.block }, .{ b.ordinal, b.ref_count, b.block });
        try testing.expectEqualStrings(want.str(a.label_start, a.label_len), got.str(b.label_start, b.label_len));
    }
    try testing.expectEqualSlices(u8, want.table_aligns.items, got.table_aligns.items);
    try testing.expectEqualSlices(u32, want.line_starts.items, got.line_starts.items);
    try testing.expectEqualSlices(ir.TopMark, want.tops.items, got.tops.items);
    try testing.expectEqual(want.defs_hash, got.defs_hash);
}
