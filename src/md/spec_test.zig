//! Spec structure tests (DESIGN §16): every example of cmark-gfm's own spec files (CommonMark
//! spec + GFM extensions + regressions, embedded from the pinned tarball) is parsed once; the
//! tree is rendered by cmark-gfm's HTML renderer (`Tree.renderHtml`) and, through the bridge,
//! by our IR → debug-HTML printer. Both are flattened by `canonicalize` and must be equal: the
//! bridge loses nothing cmark's HTML shows. The spec files are only the input corpus; the
//! oracle is cmark itself under our options, so the extensions can't cause false mismatches.
const std = @import("std");
const core = @import("core");
const limits = @import("limits");
const cmark = @import("cmark.zig");
const bridge = @import("bridge.zig");
const debug_html = @import("debug_html.zig");

const testing = std.testing;
const assert = std.debug.assert;

const fence = "````````````````````````````````";

pub const Example = struct { line: u32, markdown: []const u8 };

/// Iterates a spec file's examples: the Markdown between a fence line that starts with
/// `example` and the lone `.`, with `→` turned back into a tab. The expected HTML (written for
/// cmark's default options, not ours) is skipped.
pub const Examples = struct {
    rest: []const u8,
    line: u32 = 0,

    fn nextLine(self: *Examples) ?[]const u8 {
        if (self.rest.len == 0) return null;
        const n = std.mem.indexOfScalar(u8, self.rest, '\n') orelse self.rest.len;
        const l = self.rest[0..n];
        self.rest = self.rest[@min(n + 1, self.rest.len)..];
        self.line += 1;
        return l;
    }

    /// `buf` receives the Markdown; an example larger than it is a test bug.
    pub fn next(self: *Examples, buf: []u8) ?Example {
        while (self.nextLine()) |opening| {
            if (!std.mem.startsWith(u8, opening, fence ++ " example")) continue;
            const line = self.line;
            var len: usize = 0;
            while (self.nextLine()) |l| {
                if (std.mem.eql(u8, l, ".")) break;
                var parts = std.mem.splitSequence(u8, l, "→");
                var first = true;
                while (parts.next()) |part| : (first = false) {
                    if (!first) {
                        buf[len] = '\t';
                        len += 1;
                    }
                    @memcpy(buf[len..][0..part.len], part);
                    len += part.len;
                }
                buf[len] = '\n';
                len += 1;
            }
            while (self.nextLine()) |l| if (std.mem.eql(u8, l, fence)) break;
            return .{ .line = line, .markdown = buf[0..len] };
        }
        return null;
    }
};

/// Flattens HTML so that inline nesting no longer shows, because the IR keeps inline styles as
/// bits: `<em>a <strong>b</strong></em>`, `<em>a </em><strong><em>b</em></strong>` and
/// `<em>a </em><em><strong>b</strong></em>` all become `{em}a {em strong}b{}`.
/// Rules: `em`, `strong`, `del`, `code` and `a` are styles (a count each, so a nested same tag is
/// one style; `a` keeps its whole opening tag, so href and title are compared); the current set
/// is written as `{…}` just before the next text or tag whenever it differs from the last one
/// written (so splits merge, and a void tag inside a style stays inside it). `g-emoji` is
/// dropped (the VS16 pass's GitHub markup). Every other tag, an unbalanced closing tag (raw
/// HTML) and all text are copied verbatim. cmark's output is well formed; raw HTML is the same
/// bytes on both sides, so any deterministic reading of it compares equal.
pub fn canonicalize(html: []const u8, out: *std.Io.Writer) !void {
    var counts: [styles.len]u32 = @splat(0);
    var link: ?[]const u8 = null; // the opening tag of the enclosing `a`
    var written: Set = .{};
    var i: usize = 0;
    while (i < html.len) {
        const tag = tagAt(html, i);
        if (tag) |t| {
            if (styleIndex(t.name)) |s| {
                if (!t.closing) {
                    counts[s] += 1;
                    if (s == link_style) link = html[i..t.end];
                    i = t.end;
                    continue;
                }
                if (counts[s] > 0) {
                    counts[s] -= 1;
                    if (s == link_style and counts[s] == 0) link = null;
                    i = t.end;
                    continue;
                }
                // Unbalanced: falls through, copied verbatim.
            } else if (std.mem.eql(u8, t.name, "g-emoji")) {
                i = t.end;
                continue;
            }
        }
        const end = if (tag) |t| t.end else std.mem.indexOfScalarPos(u8, html, i + 1, '<') orelse html.len;
        const now: Set = .{ .counts = counts, .link = link };
        if (!now.eql(written)) {
            try now.write(out);
            written = now;
        }
        try out.writeAll(html[i..end]);
        i = end;
    }
    const empty: Set = .{};
    if (!written.eql(empty)) try empty.write(out);
}

const styles = [_][]const u8{ "em", "strong", "del", "code", "a" };
const link_style = 4;

const Set = struct {
    counts: [styles.len]u32 = @splat(0),
    link: ?[]const u8 = null,

    fn eql(a: Set, b: Set) bool {
        for (a.counts, b.counts) |x, y| if ((x > 0) != (y > 0)) return false;
        if ((a.link == null) != (b.link == null)) return false;
        return a.link == null or std.mem.eql(u8, a.link.?, b.link.?);
    }

    fn write(set: Set, out: *std.Io.Writer) !void {
        try out.writeAll("{");
        var first = true;
        for (styles[0..link_style], set.counts[0..link_style]) |name, count| {
            if (count == 0) continue;
            if (!first) try out.writeAll(" ");
            try out.writeAll(name);
            first = false;
        }
        if (set.link) |tag| {
            if (!first) try out.writeAll(" ");
            try out.writeAll(tag);
        }
        try out.writeAll("}");
    }
};

fn styleIndex(name: []const u8) ?usize {
    for (styles, 0..) |s, index| if (std.mem.eql(u8, s, name)) return index;
    return null;
}

const Tag = struct { name: []const u8, closing: bool, end: usize };

/// The tag starting at `html[i]` (`<name …>` or `</name>`), or null when `html[i]` isn't one.
fn tagAt(html: []const u8, i: usize) ?Tag {
    if (html[i] != '<') return null;
    var j = i + 1;
    const closing = j < html.len and html[j] == '/';
    if (closing) j += 1;
    const name_start = j;
    while (j < html.len and (std.ascii.isAlphanumeric(html[j]) or html[j] == '-')) j += 1;
    if (j == name_start) return null; // `<!--`, `<?`, a stray `<`: text
    const close = std.mem.indexOfScalarPos(u8, html, j, '>') orelse return null;
    return .{ .name = html[name_start..j], .closing = closing, .end = close + 1 };
}

const Arenas = struct {
    parse: core.BoundedArena,
    ir: core.BoundedArena,
    strings: core.BoundedArena,

    fn init(self: *Arenas) !void {
        self.parse = try core.BoundedArena.init(limits.parse_arena_bytes);
        errdefer self.parse.deinit();
        self.ir = try core.BoundedArena.init(limits.ir_arena_bytes);
        errdefer self.ir.deinit();
        self.strings = try core.BoundedArena.init(limits.ir_strings_bytes);
    }

    fn deinit(self: *Arenas) void {
        self.strings.deinit();
        self.ir.deinit();
        self.parse.deinit();
    }
};

/// One example: cmark's HTML and ours, canonical, into `ours`/`theirs`. True when equal.
fn compare(arenas: *Arenas, markdown: []const u8, theirs: *std.Io.Writer.Allocating, ours: *std.Io.Writer.Allocating, raw: *std.Io.Writer.Allocating) !bool {
    arenas.parse.reset(0);
    arenas.ir.reset(0);
    arenas.strings.reset(0);
    theirs.clearRetainingCapacity();
    ours.clearRetainingCapacity();
    raw.clearRetainingCapacity();
    const tree = try cmark.parse(std.testing.io, &arenas.parse, markdown);
    var doc = try bridge.buildRaw(&arenas.ir, &arenas.strings, markdown, tree);
    defer doc.deinit();
    try canonicalize(try tree.renderHtml(), &theirs.writer);
    try debug_html.write(&doc, &raw.writer, testing.allocator);
    try canonicalize(raw.written(), &ours.writer);
    return std.mem.eql(u8, theirs.written(), ours.written());
}

test "spec structure: every cmark-gfm spec example survives the bridge" {
    var arenas: Arenas = undefined;
    try arenas.init();
    defer arenas.deinit();
    var theirs: std.Io.Writer.Allocating = .init(testing.allocator);
    defer theirs.deinit();
    var ours: std.Io.Writer.Allocating = .init(testing.allocator);
    defer ours.deinit();
    var raw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer raw.deinit();

    const files = [_]struct { name: []const u8, text: []const u8, examples: u32 }{
        // Counts pin the splitter: a fence it misreads changes them.
        .{ .name = "spec.txt", .text = @embedFile("cmark-spec.txt"), .examples = 672 },
        .{ .name = "extensions.txt", .text = @embedFile("cmark-extensions.txt"), .examples = 30 },
        .{ .name = "regression.txt", .text = @embedFile("cmark-regression.txt"), .examples = 26 },
    };
    var buf: [16 * 1024]u8 = undefined;
    var failures: u32 = 0;
    for (files) |file| {
        var examples: Examples = .{ .rest = file.text };
        var count: u32 = 0;
        while (examples.next(&buf)) |ex| : (count += 1) {
            if (try compare(&arenas, ex.markdown, &theirs, &ours, &raw)) continue;
            failures += 1;
            if (failures <= 8) std.debug.print(
                "\n=== {s}:{d}\n--- markdown\n{s}--- cmark (canonical)\n{s}\n--- ours (canonical)\n{s}\n--- ours (raw)\n{s}",
                .{ file.name, ex.line, ex.markdown, theirs.written(), ours.written(), raw.written() },
            );
        }
        try testing.expectEqual(file.examples, count);
    }
    try testing.expectEqual(@as(u32, 0), failures);
}

test "spec structure: a real README (the bench's 57 KB nixpkgs README) survives the bridge" {
    var arenas: Arenas = undefined;
    try arenas.init();
    defer arenas.deinit();
    var theirs: std.Io.Writer.Allocating = .init(testing.allocator);
    defer theirs.deinit();
    var ours: std.Io.Writer.Allocating = .init(testing.allocator);
    defer ours.deinit();
    var raw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer raw.deinit();
    // The alerts pass turns `> [!NOTE]` quotes into GitHub's alerts, which cmark doesn't know
    // (passes_test.zig checks them against GitHub): `[ !NOTE]` keeps them quotes on both sides.
    const source = try std.mem.replaceOwned(u8, testing.allocator, @embedFile("nixpkgs-readme.md"), "> [!", "> [ !");
    defer testing.allocator.free(source);
    try testing.expect(source.len > @embedFile("nixpkgs-readme.md").len); // it has alerts to defuse
    if (!try compare(&arenas, source, &theirs, &ours, &raw)) {
        try testing.expectEqualStrings(theirs.written(), ours.written()); // prints the first difference
    }
}

fn expectCanonical(expected: []const u8, html: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try canonicalize(html, &out.writer);
    try testing.expectEqualStrings(expected, out.written());
}

test "canonicalize: nesting order and splits don't matter, styles become sets" {
    const want = "<p>{em}a {em strong}b{}</p>\n";
    try expectCanonical(want, "<p><em>a <strong>b</strong></em></p>\n");
    try expectCanonical(want, "<p><em>a </em><strong><em>b</em></strong></p>\n");
    try expectCanonical(want, "<p><em>a </em><em><strong>b</strong></em></p>\n");
}

test "canonicalize: a nested same tag is one style; adjacent runs of a style merge" {
    try expectCanonical("<p>{em}(foo){}</p>", "<p><em>(<em>foo</em>)</em></p>");
    try expectCanonical("<p>{em}ab{}</p>", "<p><em>a</em><em>b</em></p>");
}

test "canonicalize: a link is a style carrying its whole opening tag" {
    try expectCanonical(
        "<p>{em <a href=\"/u\" title=\"t\">}x {<a href=\"/u\" title=\"t\">}y{}</p>",
        "<p><a href=\"/u\" title=\"t\"><em>x </em>y</a></p>",
    );
    // Two different links side by side stay two.
    try expectCanonical("{<a href=\"/a\">}x{<a href=\"/b\">}y{}", "<a href=\"/a\">x</a><a href=\"/b\">y</a>");
}

test "canonicalize: other tags, text and whitespace are kept verbatim" {
    try expectCanonical("<ul>\n<li>a<br />\n{code}b{}</li>\n</ul>\n", "<ul>\n<li>a<br />\n<code>b</code></li>\n</ul>\n");
    // A style around a void tag spans it, so `<em>a<br />b</em>` = `<em>a</em><em><br /></em><em>b</em>`.
    try expectCanonical("{em}a<br />b{}", "<em>a<br />b</em>");
    try expectCanonical("{em}a<br />b{}", "<em>a</em><em><br /></em><em>b</em>");
}

test "canonicalize: g-emoji is dropped (a pass's GitHub markup, not cmark's)" {
    try expectCanonical("<p>a ✌️</p>", "<p>a <g-emoji>✌️</g-emoji></p>");
}

test "canonicalize: an unbalanced closing tag (raw HTML) is kept as is" {
    try expectCanonical("a</em>b", "a</em>b");
    try expectCanonical("{<a href=\"`\">}`{}</a>", "<a href=\"`\">`</a></a>");
    // A void tag between two styled runs, outside them, stays outside.
    try expectCanonical("{em}a{}<br />{em}b{}", "<em>a</em><br /><em>b</em>");
}
