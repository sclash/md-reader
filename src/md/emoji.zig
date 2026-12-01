//! Emoji shortcodes (DESIGN §4.3): `:rocket:` → 🚀, using the gemoji table generated at build
//! time (`tools/gen_gemoji.zig`, module `gemoji_table`). Pure; no allocation.
//!
//! Matching rules, measured against GitHub's renderer (gh api markdown, 2026-12-01):
//! - case-sensitive (`:SMILE:` stays text), names from gemoji only (Unicode 14: `:melting_face:`
//!   converts, Unicode 16 names don't);
//! - an ASCII letter or digit touching either colon blocks the match (`a:smile:b` stays text),
//!   but adjacent shortcodes convert (`:smile::smile:` → 😄😄, `::smile::` → `:😄:`);
//! - never inside code (the caller skips code runs). GitHub's custom image emoji (`:octocat:`)
//!   are not in gemoji's JSON and stay text (DESIGN §18).
//! The boundary check sees one cmark text node at a time, so `*a*:smile:` converts here (the `a`
//! is in another run); GitHub's result for that case is not verified.
const std = @import("std");
const table = @import("gemoji_table");

const assert = std.debug.assert;

pub const gemoji_version = table.version;

/// The emoji's UTF-8 bytes for a shortcode name (without colons), or null. Binary search over
/// the sorted names: ⌈log2(1913)⌉ = 11 comparisons for v4.1.0.
pub fn lookup(name: []const u8) ?[]const u8 {
    if (name.len == 0 or name.len > table.name_len_max) return null;
    var lo: usize = 0;
    var hi: usize = table.entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const e = table.entries[mid];
        switch (std.mem.order(u8, table.names[e.name_off..][0..e.name_len], name)) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => return table.emoji[e.emoji_off..][0..e.emoji_len],
        }
    }
    return null;
}

pub const Match = struct {
    /// `text[start..end]` is the whole `:name:` including both colons.
    start: usize,
    end: usize,
    emoji: []const u8,
};

/// The first shortcode in `text` at or after byte `from`, or null.
pub fn findNext(text: []const u8, from: usize) ?Match {
    var i = from;
    while (std.mem.indexOfScalarPos(u8, text, i, ':')) |open| {
        i = open + 1;
        if (open > 0 and std.ascii.isAlphanumeric(text[open - 1])) continue;
        var close = open + 1;
        while (close < text.len and close - open - 1 <= table.name_len_max and isNameByte(text[close])) close += 1;
        if (close >= text.len or text[close] != ':' or close == open + 1) continue;
        if (close + 1 < text.len and std.ascii.isAlphanumeric(text[close + 1])) continue;
        const emoji = lookup(text[open + 1 .. close]) orelse continue;
        assert(close > open + 1);
        return .{ .start = open, .end = close + 1, .emoji = emoji };
    }
    return null;
}

/// Bytes a shortcode name may contain (the generator rejects any other byte in gemoji).
fn isNameByte(ch: u8) bool {
    return std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '_' or ch == '+' or ch == '-';
}

const testing = std.testing;

test "lookup finds aliases and rejects near misses" {
    try testing.expectEqualStrings("🚀", lookup("rocket").?);
    try testing.expectEqualStrings("👍", lookup("+1").?);
    try testing.expectEqualStrings("👍", lookup("thumbsup").?); // second alias, same emoji
    try testing.expectEqualStrings("🫠", lookup("melting_face").?); // Unicode 14
    try testing.expect(lookup("face_with_bags_under_eyes") == null); // Unicode 16: not in 4.1.0
    try testing.expect(lookup("SMILE") == null);
    try testing.expect(lookup("octocat") == null); // GitHub custom image emoji
    try testing.expect(lookup("") == null);
}

test "table is sorted, so binary search is valid" {
    for (table.entries[1..], table.entries[0 .. table.entries.len - 1]) |b, a| {
        const na = table.names[a.name_off..][0..a.name_len];
        const nb = table.names[b.name_off..][0..b.name_len];
        try testing.expect(std.mem.lessThan(u8, na, nb));
    }
}

fn expectMatches(text: []const u8, expected: []const []const u8) !void {
    var from: usize = 0;
    var n: usize = 0;
    while (findNext(text, from)) |m| : (from = m.end) {
        try testing.expect(n < expected.len);
        try testing.expectEqualStrings(expected[n], text[m.start..m.end]);
        n += 1;
    }
    try testing.expectEqual(expected.len, n);
}

test "findNext follows GitHub's boundary rules" {
    // The line sent to gh api markdown on 2026-12-01, minus the code span and the link.
    try expectMatches("a:smile:b :SMILE: :+1: :octocat: :melting_face: :smile::smile: ::smile:: :smi le:", &.{
        ":+1:", ":melting_face:", ":smile:", ":smile:", ":smile:",
    });
    try expectMatches(":rocket:", &.{":rocket:"});
    try expectMatches("x :rocket:, ok", &.{":rocket:"});
    try expectMatches("10:30:45", &.{}); // times are not shortcodes
    try expectMatches(":", &.{});
    try expectMatches("::", &.{});
    try expectMatches(":" ++ @as([64]u8, @splat('a')) ++ ":", &.{}); // longer than any name: bounded scan
}
