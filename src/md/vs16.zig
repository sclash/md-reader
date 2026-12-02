//! Emoji GitHub wraps in `<g-emoji>`: sequences with the emoji variation selector U+FE0F (VS16),
//! like ⚠️ ✈️ ❤️‍🔥 1️⃣, whether typed or from a `:shortcode:`. Emoji without it (😄 👍) stay plain
//! text (measured with `gh api markdown`, M2 task 5b). Layout draws a `g_emoji` run at 1.25em in
//! its own box (DESIGN §6).
//!
//! The sequence around a VS16: back from it to its base (through `ZWJ base` links and the
//! modifiers before them), forward over keycap, skin tone, tag and ZWJ continuations. A base must
//! be non-ASCII, except a keycap's (`#`, `*`, `0`–`9` followed by U+20E3). GitHub matches gemoji's
//! list instead, so a non-emoji character followed by VS16 differs (DESIGN §18). Pure, no tables.
const std = @import("std");

const assert = std.debug.assert;

const vs16 = "\u{FE0F}";
const zwj = "\u{200D}";

pub const Range = struct { start: usize, end: usize };

/// The first VS16 sequence in `text` that starts at or after byte `from`, or null.
pub fn findNext(text: []const u8, from: usize) ?Range {
    var search = from;
    while (std.mem.indexOfPos(u8, text, search, vs16)) |selector| {
        search = selector + vs16.len;
        const base = previousStart(text, from, selector) orelse continue;
        const end = sequenceEnd(text, selector + vs16.len);
        if (text[base] < 0x80 and !isKeycap(text, base, end)) continue;
        const start = sequenceStart(text, from, base);
        assert(start >= from and start <= base and end > selector);
        return .{ .start = start, .end = end };
    }
    return null;
}

/// The start of the code point that ends at `end`, if it starts at or after `floor`.
fn previousStart(text: []const u8, floor: usize, end: usize) ?usize {
    if (end <= floor) return null;
    var start = end - 1;
    while (start > floor and text[start] & 0xC0 == 0x80) start -= 1;
    if (text[start] & 0xC0 == 0x80) return null;
    return start;
}

/// Back from `base` over `ZWJ`-joined elements and their modifiers (👩🏽‍✈️ starts at 👩).
fn sequenceStart(text: []const u8, floor: usize, base: usize) usize {
    var start = base;
    while (start >= floor + zwj.len and std.mem.eql(u8, text[start - zwj.len .. start], zwj)) {
        var element = previousStart(text, floor, start - zwj.len) orelse break;
        while (isModifier(codePoint(text, element))) element = previousStart(text, floor, element) orelse break;
        start = element;
    }
    return start;
}

/// Forward from just after a VS16 over what continues the sequence.
fn sequenceEnd(text: []const u8, after: usize) usize {
    var end = after;
    while (end < text.len) {
        const cp = codePoint(text, end);
        if (cp == 0xFE0F or cp == 0x20E3 or isModifier(cp)) {
            end += codePointLen(text[end]);
        } else if (cp == 0x200D) {
            const next = end + zwj.len;
            if (next >= text.len) break;
            end = next + codePointLen(text[next]);
        } else break;
    }
    return @min(end, text.len);
}

fn isKeycap(text: []const u8, base: usize, end: usize) bool {
    const ch = text[base];
    const keycap_base = ch == '#' or ch == '*' or (ch >= '0' and ch <= '9');
    return keycap_base and std.mem.indexOf(u8, text[base..end], "\u{20E3}") != null;
}

/// Skin tones, tag characters (flag sequences) and VS16 itself.
fn isModifier(cp: u21) bool {
    return (cp >= 0x1F3FB and cp <= 0x1F3FF) or (cp >= 0xE0020 and cp <= 0xE007F) or cp == 0xFE0F;
}

/// The code point at `index`, or U+FFFD for a malformed or truncated sequence.
fn codePoint(text: []const u8, index: usize) u21 {
    const len = codePointLen(text[index]);
    if (index + len > text.len) return 0xFFFD;
    return std.unicode.utf8Decode(text[index..][0..len]) catch 0xFFFD;
}

fn codePointLen(first: u8) usize {
    return std.unicode.utf8ByteSequenceLength(first) catch 1;
}

const testing = std.testing;

fn expectFound(text: []const u8, expected: []const u8) !void {
    const range = findNext(text, 0) orelse return error.TestExpectedEqual;
    try testing.expectEqualStrings(expected, text[range.start..range.end]);
}

test "findNext: VS16 sequences, the way GitHub wraps them in g-emoji" {
    // Measured with gh api markdown: ⚠️ and ✈️ wrapped, 😄 and 👍 not.
    try expectFound("Emoji: \u{26A0}\u{FE0F} \u{1F604}", "\u{26A0}\u{FE0F}");
    try testing.expectEqual(@as(?Range, null), findNext("\u{1F604} \u{1F44D} plain", 0));
    try expectFound("a\u{2708}\u{FE0F}b", "\u{2708}\u{FE0F}");
    // Keycaps have an ASCII base; other ASCII + VS16 isn't an emoji.
    try expectFound("press 1\u{FE0F}\u{20E3} now", "1\u{FE0F}\u{20E3}");
    try testing.expectEqual(@as(?Range, null), findNext("a\u{FE0F} b", 0));
    // ZWJ sequences: the whole sequence, from its first element (with its skin tone).
    try expectFound("x\u{2764}\u{FE0F}\u{200D}\u{1F525}y", "\u{2764}\u{FE0F}\u{200D}\u{1F525}");
    try expectFound("\u{1F469}\u{1F3FD}\u{200D}\u{2708}\u{FE0F}!", "\u{1F469}\u{1F3FD}\u{200D}\u{2708}\u{FE0F}");
    try expectFound("\u{1F3F3}\u{FE0F}\u{200D}\u{1F308}", "\u{1F3F3}\u{FE0F}\u{200D}\u{1F308}");
    // A second one after the first; nothing before `from` is taken.
    const two = "\u{26A0}\u{FE0F}\u{2708}\u{FE0F}";
    const first = findNext(two, 0).?;
    try testing.expectEqualStrings("\u{2708}\u{FE0F}", two[findNext(two, first.end).?.start..findNext(two, first.end).?.end]);
    try testing.expectEqual(@as(?Range, null), findNext("\u{FE0F}", 0)); // no base
}

test "findNext: arbitrary bytes never crash or leave the text" {
    var prng: std.Random.DefaultPrng = .init(0x7673_3136);
    const random = prng.random();
    const pieces = [_][]const u8{ "\u{FE0F}", "\u{200D}", "\u{2764}", "\u{1F3FD}", "1", "\u{20E3}", "a", "\x80", "\xEF\xB8", "\xF0\x9F" };
    var buffer: [64]u8 = undefined;
    for (0..5000) |_| {
        var len: usize = 0;
        for (0..random.uintLessThan(usize, 12)) |_| {
            const piece = pieces[random.uintLessThan(usize, pieces.len)];
            if (len + piece.len > buffer.len) break;
            @memcpy(buffer[len..][0..piece.len], piece);
            len += piece.len;
        }
        var from: usize = 0;
        while (findNext(buffer[0..len], from)) |range| {
            try testing.expect(range.start >= from and range.end <= len and range.start < range.end);
            from = range.end;
        }
    }
}
