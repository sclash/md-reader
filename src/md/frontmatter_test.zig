const std = @import("std");
const core = @import("core");
const limits = @import("limits");
const frontmatter = @import("frontmatter.zig");

fn parses(arena: *core.BoundedArena, source: []const u8, parsed: *?frontmatter.Parsed) !void {
    arena.reset(0);
    parsed.* = try frontmatter.parse(source, arena);
}

test "frontmatter: parses entries and masks only YAML bytes, preserving newlines" {
    const source = "---\r\ntitle: Test\r\ntags: [a, b]\r\n---\r\n\r\n# H\r\n";
    var arena = try core.BoundedArena.init(limits.parse_arena_bytes);
    defer arena.deinit();
    var parsed: ?frontmatter.Parsed = null;
    try parses(&arena, source, &parsed);
    const fm = parsed.?;
    try std.testing.expectEqual(@as(u32, 0), fm.src_start);
    try std.testing.expectEqualStrings("---", source[fm.src_end - 3 .. fm.src_end]);
    try std.testing.expectEqualStrings("\r\n\r\n# H\r\n", source[fm.src_end..]);
    try std.testing.expectEqual(@as(usize, 2), fm.entries.len);
    try std.testing.expectEqualStrings("title", fm.entries[0].key);
    try std.testing.expectEqualStrings("Test", fm.entries[0].value);
    try std.testing.expectEqualStrings("tags", fm.entries[1].key);
    try std.testing.expectEqualStrings("[a, b]", fm.entries[1].value);
    try std.testing.expectEqual(@as(usize, source.len), fm.masked.len);
    try std.testing.expectEqualStrings("\r\n\r\n# H\r\n", fm.masked[fm.src_end..]);
    for (source, fm.masked, 0..) |a, b, i| {
        if (a == '\r' or a == '\n') try std.testing.expectEqual(a, b)
        else if (i < fm.src_end) try std.testing.expectEqual(@as(u8, ' '), b);
    }
}

test "frontmatter: BOM, comments, blanks and continuation lists normalize values" {
    const source = "\xEF\xBB\xBF---\ntitle: \"Doc: One\"\n# comment\ntags:\n  - a\n  - b\n\n---\n";
    var arena = try core.BoundedArena.init(limits.parse_arena_bytes);
    defer arena.deinit();
    var parsed: ?frontmatter.Parsed = null;
    try parses(&arena, source, &parsed);
    const fm = parsed.?;
    try std.testing.expectEqual(@as(usize, 2), fm.entries.len);
    try std.testing.expectEqualStrings("Doc: One", fm.entries[0].value);
    try std.testing.expectEqualStrings("- a\n- b", fm.entries[1].value);
}

test "frontmatter: duplicates stay in order and lookalikes return null" {
    const dup = "---\nkey: 1\nkey: 2\n---\n";
    var arena = try core.BoundedArena.init(limits.parse_arena_bytes);
    defer arena.deinit();
    var parsed: ?frontmatter.Parsed = null;
    try parses(&arena, dup, &parsed);
    try std.testing.expectEqual(@as(usize, 2), parsed.?.entries.len);
    try std.testing.expectEqualStrings("1", parsed.?.entries[0].value);
    try std.testing.expectEqualStrings("2", parsed.?.entries[1].value);
    const fallbacks = [_][]const u8{
        "\n---\ntitle: x\n---\n",
        " ---\ntitle: x\n---\n",
        "---\ntitle: x\n",
        "---\n---\n",
        "---\nnot a pair\n---\n",
        "---\n  - orphan\n---\n",
    };
    for (fallbacks) |source| {
        parsed = null;
        try parses(&arena, source, &parsed);
        try std.testing.expect(parsed == null);
    }
}

test "frontmatter: over-limit inputs return null" {
    var arena = try core.BoundedArena.init(limits.parse_arena_bytes);
    defer arena.deinit();
    var many = std.ArrayList(u8).empty;
    defer many.deinit(std.testing.allocator);
    try many.appendSlice(std.testing.allocator, "---\n");
    for (0..513) |i| try many.print(std.testing.allocator, "k{d}: v\n", .{i});
    try many.appendSlice(std.testing.allocator, "---\n");
    try std.testing.expect(try frontmatter.parse(many.items, &arena) == null);
    var entries = std.ArrayList(u8).empty;
    defer entries.deinit(std.testing.allocator);
    try entries.appendSlice(std.testing.allocator, "---\n");
    for (0..129) |i| try entries.print(std.testing.allocator, "k{d}: v\n", .{i});
    try entries.appendSlice(std.testing.allocator, "---\n");
    try std.testing.expect(try frontmatter.parse(entries.items, &arena) == null);
    var big = std.ArrayList(u8).empty;
    defer big.deinit(std.testing.allocator);
    try big.appendSlice(std.testing.allocator, "---\nk: ");
    try big.appendNTimes(std.testing.allocator, 'a', limits.frontmatter_bytes_max);
    try big.appendSlice(std.testing.allocator, "\n---\n");
    try std.testing.expect(try frontmatter.parse(big.items, &arena) == null);
}

test "frontmatter: nested multi-line flow metadata pretty prints and strips quotes" {
    const source =
        "---\n" ++
        "name: tmux\n" ++
        "description: \"Control tmux sessions\"\n" ++
        "metadata:\n" ++
        "  {\n" ++
        "    \"openclaw\":\n" ++
        "      {\n" ++
        "        \"emoji\": \"🧵\",\n" ++
        "        \"os\": [\"darwin\", \"linux\"],\n" ++
        "        \"requires\": { \"bins\": [\"tmux\"] },\n" ++
        "        \"install\":\n" ++
        "          [\n" ++
        "            {\n" ++
        "              \"id\": \"brew\",\n" ++
        "              \"kind\": \"brew\",\n" ++
        "              \"formula\": \"tmux\",\n" ++
        "              \"bins\": [\"tmux\"],\n" ++
        "              \"label\": \"Install tmux (brew)\",\n" ++
        "            },\n" ++
        "          ],\n" ++
        "      },\n" ++
        "  }\n" ++
        "---\n";
    var arena = try core.BoundedArena.init(limits.parse_arena_bytes);
    defer arena.deinit();
    var parsed: ?frontmatter.Parsed = null;
    try parses(&arena, source, &parsed);
    const fm = parsed.?;
    try std.testing.expectEqualStrings("tmux", fm.entries[0].value);
    try std.testing.expectEqualStrings("Control tmux sessions", fm.entries[1].value);
    try std.testing.expectEqualStrings(
        "openclaw:\n" ++
            "  emoji: 🧵\n" ++
            "  os: [darwin, linux]\n" ++
            "  requires:\n" ++
            "    bins: [tmux]\n" ++
            "  install:\n" ++
            "    - id: brew\n" ++
            "      kind: brew\n" ++
            "      formula: tmux\n" ++
            "      bins: [tmux]\n" ++
            "      label: Install tmux (brew)",
        fm.entries[2].value,
    );
}

test "frontmatter: block mappings and sequences pretty print" {
    const source =
        "---\n" ++
        "tags:\n" ++
        "  - a\n" ++
        "  - b\n" ++
        "metadata:\n" ++
        "  openclaw:\n" ++
        "    emoji: 🧵\n" ++
        "    os:\n" ++
        "      - darwin\n" ++
        "      - linux\n" ++
        "    requires:\n" ++
        "      bins: [tmux]\n" ++
        "---\n";
    var arena = try core.BoundedArena.init(limits.parse_arena_bytes);
    defer arena.deinit();
    var parsed: ?frontmatter.Parsed = null;
    try parses(&arena, source, &parsed);
    try std.testing.expectEqualStrings("- a\n- b", parsed.?.entries[0].value);
    try std.testing.expectEqualStrings(
        "openclaw:\n" ++
            "  emoji: 🧵\n" ++
            "  os:\n" ++
            "    - darwin\n" ++
            "    - linux\n" ++
            "  requires:\n" ++
            "    bins: [tmux]",
        parsed.?.entries[1].value,
    );
}

test "frontmatter: over-limit nesting depth and node count return null" {
    var arena = try core.BoundedArena.init(limits.parse_arena_bytes);
    defer arena.deinit();
    var deep = std.ArrayList(u8).empty;
    defer deep.deinit(std.testing.allocator);
    try deep.appendSlice(std.testing.allocator, "---\nmetadata:\n  ");
    for (0..limits.frontmatter_depth_max + 1) |_| try deep.appendSlice(std.testing.allocator, "{a: ");
    try deep.appendSlice(std.testing.allocator, "1");
    for (0..limits.frontmatter_depth_max + 1) |_| try deep.appendSlice(std.testing.allocator, "}");
    try deep.appendSlice(std.testing.allocator, "\n---\n");
    try std.testing.expect(try frontmatter.parse(deep.items, &arena) == null);

    var many = std.ArrayList(u8).empty;
    defer many.deinit(std.testing.allocator);
    try many.appendSlice(std.testing.allocator, "---\nmetadata:\n  [");
    for (0..limits.frontmatter_nodes_max + 1) |i| {
        if (i > 0) try many.appendSlice(std.testing.allocator, ", ");
        try many.appendSlice(std.testing.allocator, "a");
    }
    try many.appendSlice(std.testing.allocator, "]\n---\n");
    try std.testing.expect(try frontmatter.parse(many.items, &arena) == null);
}

test "frontmatter: startsWithDelimiter accepts BOM/CRLF and rejects indentation/leading blanks" {
    try std.testing.expect(frontmatter.startsWithDelimiter("---\n"));
    try std.testing.expect(frontmatter.startsWithDelimiter("\xEF\xBB\xBF---\r\n"));
    try std.testing.expect(frontmatter.startsWithDelimiter("---"));
    try std.testing.expect(frontmatter.startsWithDelimiter("---  \n"));
    try std.testing.expect(!frontmatter.startsWithDelimiter("\n---\n"));
    try std.testing.expect(!frontmatter.startsWithDelimiter(" ---\n"));
    try std.testing.expect(!frontmatter.startsWithDelimiter("----\n"));
}

test "frontmatter: fixed-seed fuzz preserves bounds and newlines" {
    var prng: std.Random.DefaultPrng = .init(0x66726d);
    const random = prng.random();
    var arena = try core.BoundedArena.init(limits.parse_arena_bytes);
    defer arena.deinit();
    var source: [1024]u8 = undefined;
    const alphabet = "-:\n\r #abc[]\",'{}`\x00\xff";
    for (0..500) |_| {
        arena.reset(0);
        const len = random.uintAtMost(usize, source.len);
        for (source[0..len]) |*byte| byte.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        const parsed = try frontmatter.parse(source[0..len], &arena);
        if (parsed) |fm| {
            try std.testing.expect(fm.src_end <= len);
            try std.testing.expectEqual(@as(usize, len), fm.masked.len);
            try std.testing.expect(fm.entries.len <= limits.frontmatter_entries_max);
            for (source[0..len], fm.masked, 0..) |a, b, i| {
                if ((a == '\r' or a == '\n') or i >= fm.src_end) try std.testing.expectEqual(a, b);
            }
        }
    }
}
