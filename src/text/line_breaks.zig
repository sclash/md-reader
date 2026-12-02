//! Line-break opportunities as Chrome finds them (DESIGN §5; user's choice, M1: GitHub is read in
//! Chrome, and strict UAX #14 broke URLs and paths after every '/'). Blink decides a pair of
//! printable ASCII characters with its own table and never asks ICU about it, so:
//! - after a run of spaces: always a break, whatever follows (UAX #14 forbids one before `!),.:;?]}`
//!   and after `( `; Chrome broke in all 336 measured cases);
//! - between two printable ASCII characters: `ascii_breaks.after` (generated from Chromium);
//!   a '-' before a digit breaks only after a letter or digit (`ab-1` but not ` -1`, a minus sign);
//! - any pair with a non-ASCII character or a control: libunibreak (UAX #14). It agreed with
//!   Chrome's ICU on 3 707 of 3 708 measured pairs (the exception: `€+`).
//! A text made only of printable ASCII, spaces, tabs and hard breaks never calls libunibreak.
//!
//! Measured (57 KB README, `zig build bench`): 5.9 ns/byte overall; ≈ 4.6 on the ASCII path (the
//! estimate was 1–2) and 13 through libunibreak for the 13 % of bytes in paragraphs with non-ASCII
//! text. A compile-time 16 KiB pair table (one load per byte) measured 3.45 ns/byte overall, but
//! only 0.1 ms per README layout, inside the noise: the branches stay (user's choice, M1 task 6).
const std = @import("std");
const unibreak = @import("unibreak.zig");
const ascii_breaks = @import("ascii_breaks.zig");

const assert = std.debug.assert;
const LineBreak = unibreak.LineBreak;

/// `out[i]` says whether a line may break after `text[i]`. The last byte is always `.must`.
pub fn find(text: []const u8, out: []LineBreak) void {
    assert(out.len == text.len and text.len > 0);
    const simple = isSimpleAscii(text);
    if (!simple) unibreak.lineBreaks(text, out);
    for (0..text.len - 1) |i| {
        // A hard break stays one whatever follows (UAX #14 LB4–LB6 come before every other rule):
        // libunibreak's, after NEL, LS or PS, too. Code blocks have hard breaks before spaces.
        if (!simple and out[i] == .must) continue;
        if (pair(text, i, simple)) |decision| out[i] = decision;
    }
    out[text.len - 1] = .must;
}

/// Chrome's decision between `text[i]` and `text[i + 1]`, or null to keep libunibreak's.
fn pair(text: []const u8, i: usize, simple: bool) ?LineBreak {
    assert(i + 1 < text.len);
    const a = text[i];
    const b = text[i + 1];
    if (isAsciiHardBreak(a)) return if (a == '\r' and b == '\n') .no else .must;
    if (isSpace(a)) return if (isSpace(b) or isAsciiHardBreak(b)) .no else .allow;
    if (isSpace(b)) return .no;
    if (isPrintable(a) and isPrintable(b)) {
        if (a == '-' and std.ascii.isDigit(b)) {
            return if (i > 0 and std.ascii.isAlphanumeric(text[i - 1])) .allow else .no;
        }
        const row = ascii_breaks.after[a - ascii_breaks.first];
        return if (row >> @intCast(b - ascii_breaks.first) & 1 != 0) .allow else .no;
    }
    if (!simple) return null;
    // Only a hard break after a printable is left in a simple text: never break before one.
    assert(isAsciiHardBreak(b));
    return .no;
}

fn isSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}

fn isPrintable(byte: u8) bool {
    return byte >= '!' and byte <= '~';
}

fn isAsciiHardBreak(byte: u8) bool {
    return byte == '\n' or byte == '\r' or byte == 0x0B or byte == 0x0C;
}

/// Printable ASCII, spaces, tabs and hard breaks only: Chrome's rules decide every pair.
fn isSimpleAscii(text: []const u8) bool {
    for (text) |byte| {
        if (!(byte >= ' ' and byte <= '~') and byte != '\t' and !isAsciiHardBreak(byte)) return false;
    }
    return true;
}

const testing = std.testing;

/// The texts on each side of every `.allow` / `.must` position.
fn expectBreaks(text: []const u8, expected: []const []const u8) !void {
    var out: [128]LineBreak = undefined;
    find(text, out[0..text.len]);
    var start: usize = 0;
    var index: usize = 0;
    for (out[0..text.len], 0..) |decision, i| {
        if (decision != .allow and decision != .must) continue;
        try testing.expect(index < expected.len);
        try testing.expectEqualStrings(expected[index], text[start .. i + 1]);
        index += 1;
        start = i + 1;
    }
    try testing.expectEqual(expected.len, index);
}

test "find: Chrome's ASCII rules" {
    unibreak.init();
    // No break inside a URL or path (UAX #14 allows one after every '/').
    try expectBreaks("see https://github.com/NixOS", &.{ "see ", "https://github.com/NixOS" });
    // After a space run, always; around hyphens; before an opening bracket after a closing one.
    try expectBreaks("x  !y well-known [a](b)", &.{ "x  ", "!y ", "well-", "known ", "[a]", "(b)" });
    // A minus sign before a digit stays with it, a hyphen between alphanumerics doesn't.
    try expectBreaks("ab-1 (-1", &.{ "ab-", "1 ", "(-1" });
    // Hard breaks, CR LF as one, never a break between a space and a hard break.
    try expectBreaks("a\r\nb \nc", &.{ "a\r\n", "b \n", "c" });
    // A hard break before spaces or a tab (a code block's indented line) is still one.
    try expectBreaks("{\n    x\n\ty", &.{ "{\n", "    ", "x\n", "\t", "y" });
}

test "find: non-ASCII pairs from libunibreak, ASCII pairs still from Chrome's table" {
    unibreak.init();
    // An em dash breaks on both sides (UAX #14 B2; Chrome agrees).
    try expectBreaks("日本 a/b—c", &.{ "日", "本 ", "a/b", "—", "c" });
    try expectBreaks("é https://a/b", &.{ "é ", "https://a/b" });
    // libunibreak's hard breaks before a space survive Chrome's space rule (LF, and LS U+2028).
    try expectBreaks("é\n  a\u{2028} b", &.{ "é\n", "  ", "a\u{2028}", " ", "b" });
}

test "find: the ASCII path and the libunibreak path agree on ASCII pairs" {
    unibreak.init();
    const alphabet = "ab1-/?!.()[]$  \t\n\r";
    var prng: std.Random.DefaultPrng = .init(0x627265616B73); // fixed seed: reproducible
    const random = prng.random();
    var text: [64]u8 = undefined;
    var simple: [64]LineBreak = undefined;
    var prefixed: [66]LineBreak = undefined;
    for (0..5000) |_| {
        const len = 2 + random.uintLessThan(usize, 60);
        const prefixed_text = text[0 .. len + 2];
        prefixed_text[0] = 0xC3; // 'é': forces the libunibreak path.
        prefixed_text[1] = 0xA9;
        for (prefixed_text[2..]) |*byte| byte.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        find(prefixed_text[2..], simple[0..len]);
        find(prefixed_text, prefixed[0 .. len + 2]);
        // Every pair inside the ASCII part (the last byte of each is the text's end).
        try testing.expectEqualSlices(LineBreak, simple[0 .. len - 1], prefixed[2 .. len + 1]);
    }
}
