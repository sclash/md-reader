//! GitHub heading slugs (DESIGN §4.3). GitHub's TOC filter does, in Ruby:
//!   name = text.downcase.gsub(/[^\p{Word}\- ]/u, '').tr(' ', '-')
//!   name += "-#{seen[name]}" if seen[name] > 0;  seen[name] += 1
//! `appendBase` is the first line over one piece of heading text; the duplicate counter lives in
//! `passes.zig` (it needs the whole document). Pure; tables from `unicode_word.zig` (generated).
const std = @import("std");
const tables = @import("unicode_word.zig");

const assert = std.debug.assert;

/// Appends the slug form of `text` to `out`: lowercase, keep \p{Word} and `-`, U+0020 → `-`,
/// drop everything else (punctuation, symbols, emoji, tabs, other spaces). Invalid UTF-8 bytes
/// are dropped (cmark validates, so they don't occur in practice).
pub fn appendBase(out: *std.ArrayList(u8), gpa: std.mem.Allocator, text: []const u8) !void {
    var i: usize = 0;
    while (i < text.len) {
        const byte = text[i];
        if (byte < 0x80) { // ASCII fast path: most headings never leave it
            i += 1;
            if (std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-') {
                try out.append(gpa, std.ascii.toLower(byte));
            } else if (byte == ' ') {
                try out.append(gpa, '-');
            }
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(byte) catch {
            i += 1;
            continue;
        };
        if (i + len > text.len) break;
        const cp = std.unicode.utf8Decode(text[i..][0..len]) catch {
            i += 1;
            continue;
        };
        i += len;
        const lower = toLower(cp);
        if (!isWord(lower)) continue;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(lower, &buf) catch unreachable; // a table value is a scalar
        try out.appendSlice(gpa, buf[0..n]);
    }
}

/// Onigmo's \p{Word}: binary search over 802 sorted ranges (Unicode 17).
pub fn isWord(cp: u21) bool {
    var lo: usize = 0;
    var hi: usize = tables.word.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = tables.word[mid];
        if (cp < r.first) {
            hi = mid;
        } else if (cp > r.last) {
            lo = mid + 1;
        } else return true;
    }
    return false;
}

/// Simple Unicode lowercase (one codepoint → one codepoint).
pub fn toLower(cp: u21) u21 {
    var lo: usize = 0;
    var hi: usize = tables.lower.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = tables.lower[mid];
        if (cp < r.first) {
            hi = mid;
        } else if (cp > r.last) {
            lo = mid + 1;
        } else {
            if ((cp - r.first) % r.stride != 0) return cp; // between two mapped codepoints
            const mapped: i32 = @as(i32, cp) + r.delta;
            assert(mapped >= 0 and mapped <= 0x10FFFF);
            return @intCast(mapped);
        }
    }
    return cp;
}

const testing = std.testing;

fn expectBase(expected: []const u8, text: []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try appendBase(&out, testing.allocator, text);
    try testing.expectEqualStrings(expected, out.items);
}

test "appendBase: ASCII rules" {
    try expectBase("hello-world-", "Hello, World! "); // trailing space → trailing dash (kept, as GitHub)
    try expectBase("a_b-c--d", "a_b-c  d"); // two spaces → two dashes, `_` and `-` kept
    try expectBase("-", "!!! ???"); // the space survives as `-`
    try expectBase("tabgone", "tab\tgone"); // only U+0020 becomes `-`
}

test "appendBase: Unicode downcase and \\p{Word}" {
    try expectBase("äöü-straße-ωμέγα-привет-日本語テスト", "ÄÖÜ Straße Ωμέγα Привет 日本語、テスト");
    try expectBase("--", "① ½ ²"); // No (other numbers) are not \p{Word}: dropped
    try expectBase("-", "🚀 "); // emoji dropped
    try expectBase("e\u{301}", "E\u{301}"); // combining marks (Mn) kept
}

test "toLower and isWord spot checks" {
    try testing.expectEqual(@as(u21, 'a'), toLower('A'));
    try testing.expectEqual(@as(u21, 0x0101), toLower(0x0100)); // stride-2 run (Ā → ā)
    try testing.expectEqual(@as(u21, 0x0101), toLower(0x0101)); // already lower, inside the run
    try testing.expectEqual(@as(u21, 0x0069), toLower(0x0130)); // İ → i (simple mapping; §18)
    try testing.expectEqual(@as(u21, 0x03C9), toLower(0x03A9)); // Ω → ω
    try testing.expect(isWord('_') and isWord('7') and isWord(0x65E5) and !isWord('-') and !isWord(0x2460));
}
