//! libunibreak wrapper: grapheme clusters (UAX #29) and line break opportunities (UAX #14).
//! The only importer of `c_ub`. Grapheme clusters take an ASCII fast path; libunibreak sees only
//! the non-ASCII stretches (`graphemeBreaks`).
//!
//! Fault model: the functions accept any bytes and write one class per input byte; the last byte
//! always ends a cluster and a line. libunibreak 7.0 doesn't validate UTF-8: a lead byte takes the
//! bytes after it whatever they are (`E3 81 'b'` is one character), and a sequence cut short by
//! the end of the text stops it, leaving the tail unwritten. So every output is filled with
//! "inside a character" first (the tail joins the last cluster) and its last byte is set here,
//! never trusted from the library. A swallowed byte may be a hard break (`x E3 '\n' '\n' abc`
//! lays out as one line): wrong but bounded, and M2's cmark bridge hands over valid UTF-8 only.
//! Memory: libunibreak doesn't allocate. `init` builds its lookup indexes in static tables.
//! Threads: call `init` once at startup, before any thread uses the other functions.
const std = @import("std");
const c = @import("c_ub");

const assert = std.debug.assert;

/// The class libunibreak writes after each byte: a cluster ends after a byte marked `cluster_end`.
pub const cluster_end: u8 = c.GRAPHEMEBREAK_BREAK;

/// Builds libunibreak's property indexes. Without it, lookups of large codepoints (CJK) are slow.
pub fn init() void {
    c.init_graphemebreak();
    c.init_linebreak();
}

/// `out[i]` says whether a grapheme cluster ends after `text[i]`. The last byte always ends one.
///
/// ASCII fast path (user's choice, M1 task 6): between two ASCII bytes a cluster always ends,
/// except CR × LF (UAX #29 GB3–GB5, GB999), since no ASCII character is Extend, ZWJ, SpacingMark,
/// Prepend, Regional_Indicator, Hangul or Extended_Pictographic. So only the non-ASCII stretches go
/// to libunibreak, each with one ASCII byte of context on either side: a rule that joins an ASCII
/// character to a non-ASCII one (GB9 × Extend/ZWJ, GB9a × SpacingMark, GB9b Prepend ×) depends on
/// that pair alone, and every multi-character rule (GB11–GB13) lives inside the stretch.
/// Measured on the 57 KB README (99.7 % ASCII): 0.22 ns/byte instead of libunibreak's 25.7.
/// Identical to `graphemeBreaksUax` on valid UTF-8 (tested on 5 000 random texts).
pub fn graphemeBreaks(text: []const u8, out: []u8) void {
    assert(out.len == text.len and text.len > 0);
    var i: usize = 0;
    while (true) {
        i = asciiClusters(text, out, i);
        if (i == text.len) break;
        const start = i;
        while (i < text.len and text[i] >= 0x80) i += 1;
        // The context byte after the stretch is classed again by the next ASCII pass.
        const lo = start -| 1;
        const hi = @min(i + 1, text.len);
        graphemeBreaksUax(text[lo..hi], out[lo..hi]);
    }
    assert(out[out.len - 1] == cluster_end);
}

/// libunibreak alone on the whole text: the reference `graphemeBreaks` must match (public for
/// `zig build bench`, which tracks both).
pub fn graphemeBreaksUax(text: []const u8, out: []u8) void {
    assert(out.len == text.len and text.len > 0);
    @memset(out, c.GRAPHEMEBREAK_INSIDEACHAR);
    c.set_graphemebreaks_utf8(text.ptr, text.len, null, @ptrCast(out.ptr));
    out[out.len - 1] = cluster_end; // Already so for valid UTF-8; see the fault model.
}

/// Classes the ASCII bytes from `start` to the first non-ASCII byte or the end; returns where it
/// stopped. 16 bytes at a time while there's no CR (the one ASCII byte that may join a cluster).
fn asciiClusters(text: []const u8, out: []u8, start: usize) usize {
    const lanes = 16;
    const V = @Vector(lanes, u8);
    var i = start;
    while (i + lanes <= text.len) : (i += lanes) {
        const block: V = text[i..][0..lanes].*;
        if (@reduce(.Or, block >= @as(V, @splat(0x80))) or @reduce(.Or, block == @as(V, @splat('\r')))) break;
        out[i..][0..lanes].* = @splat(cluster_end);
    }
    while (i < text.len and text[i] < 0x80) : (i += 1) {
        const crlf = text[i] == '\r' and i + 1 < text.len and text[i + 1] == '\n';
        out[i] = if (crlf) c.GRAPHEMEBREAK_NOBREAK else cluster_end;
    }
    return i;
}

/// What libunibreak says about the position after a byte (UAX #14).
pub const LineBreak = enum(u8) {
    /// A hard break (after LF, CR LF, NEL, LS, PS, …) or the end of the text.
    must = c.LINEBREAK_MUSTBREAK,
    allow = c.LINEBREAK_ALLOWBREAK,
    no = c.LINEBREAK_NOBREAK,
    /// Inside a UTF-8 sequence.
    inside_char = c.LINEBREAK_INSIDEACHAR,
};

/// `out[i]` says whether a line may break after `text[i]`, by UAX #14 alone: `line_breaks.find`
/// applies Chrome's rules on top and is what layout uses. No language tailoring: the default
/// UAX #14 rules (libunibreak's "en" turns curly quotes into open/close punctuation, ICU and
/// Chrome don't). The last byte is always `.must`: libunibreak 7.0 marks the end of a text that
/// doesn't end in a newline `LINEBREAK_INDETERMINATE` (more text could follow), and a paragraph's
/// text is whole.
pub fn lineBreaks(text: []const u8, out: []LineBreak) void {
    assert(out.len == text.len and text.len > 0);
    comptime assert(@sizeOf(LineBreak) == 1);
    // Every byte holds a valid `LineBreak` even where libunibreak stops early (fault model).
    @memset(out, .inside_char);
    const raw: []u8 = @ptrCast(out);
    c.set_linebreaks_utf8(text.ptr, text.len, null, raw.ptr);
    // Before a sequence cut short, libunibreak marks the last character it decoded
    // INDETERMINATE, which no `LineBreak` holds: no break there (Chrome's U+FFFD is class AI).
    for (raw) |*class| {
        if (class.* > c.LINEBREAK_INSIDEACHAR) class.* = c.LINEBREAK_NOBREAK;
    }
    out[out.len - 1] = .must;
}

test "lineBreaks: after spaces, around CJK, hard breaks, never inside a sequence" {
    init();
    const text = "go-to a\u{00A0}b 日本\nx";
    var out: [text.len]LineBreak = undefined;
    lineBreaks(text, &out);
    // Positions (byte index of the last byte before the opportunity).
    const go_dash = 2; // "go-" | "to": break after a hyphen.
    const space = 5; // "to " | "a"
    const nbsp_end = 8; // "a\u{00A0}" | "b": no break after a no-break space.
    const ri = 13; // "日" | "本" (3 bytes each from 11).
    const newline = 17;
    try std.testing.expectEqual(LineBreak.allow, out[go_dash]);
    try std.testing.expectEqual(LineBreak.allow, out[space]);
    try std.testing.expectEqual(LineBreak.no, out[nbsp_end]);
    try std.testing.expectEqual(LineBreak.inside_char, out[11]);
    try std.testing.expectEqual(LineBreak.allow, out[ri]);
    try std.testing.expectEqual(LineBreak.must, out[newline]);
    try std.testing.expectEqual(LineBreak.no, out[0]);
}

test "graphemeBreaks: combining marks and ZWJ sequences stay together" {
    init();
    var out: [32]u8 = undefined;
    const text = "e\u{0301}x\u{1F468}\u{200D}\u{1F469}"; // é (decomposed), x, 👨‍👩
    graphemeBreaks(text, out[0..text.len]);
    var ends: [4]usize = undefined;
    var count: usize = 0;
    for (out[0..text.len], 0..) |class, i| {
        if (class == cluster_end) {
            ends[count] = i + 1;
            count += 1;
        }
    }
    try std.testing.expectEqualSlices(usize, &.{ 3, 4, text.len }, ends[0..count]);
}

test "truncated or malformed UTF-8 never leaves a byte unclassified" {
    init();
    // A sequence cut short at the end stops libunibreak; a lead byte swallows a following ASCII byte.
    const texts = [_][]const u8{ "ab\xE3", "ab\xE3\x81", "\xF0\x9F\x98", "a\xE3\x81b", "\xC3", "x\xC3a\x80\xFF" };
    for (texts) |text| {
        var graphemes: [8]u8 = @splat(0xAA);
        var breaks: [8]LineBreak = undefined;
        @memset(std.mem.asBytes(&breaks), 0xAA);
        graphemeBreaks(text, graphemes[0..text.len]);
        lineBreaks(text, breaks[0..text.len]);
        for (graphemes[0..text.len]) |class| try std.testing.expect(class <= c.GRAPHEMEBREAK_INSIDEACHAR);
        for (std.mem.asBytes(&breaks)[0..text.len]) |class| try std.testing.expect(std.enums.fromInt(LineBreak, class) != null);
        try std.testing.expectEqual(cluster_end, graphemes[text.len - 1]);
        try std.testing.expectEqual(LineBreak.must, breaks[text.len - 1]);
    }
}

test "graphemeBreaks (ASCII fast path) matches libunibreak on random valid UTF-8" {
    init();
    // ASCII next to everything that can join it, or that joins across a stretch: combining marks,
    // ZWJ sequences, a keycap, flags (RI pairs), Prepend, SpacingMark, Hangul jamo, CR LF, VS16.
    const pieces = [_][]const u8{
        "a",        "Zq",        " ",        "\r",        "\n",          "\r\n",      "\t", "1", "#",
        "\u{0301}", "\u{200D}",  "\u{FE0F}", "\u{20E3}",  "\u{1F468}",   "\u{1F3FD}", "\u{1F1EF}",
        "\u{1F1F5}", "\u{0600}", "\u{0903}", "\u{0915}",  "\u{094D}",    "\u{1100}",  "\u{1161}",
        "\u{11A8}", "\u{AC00}",  "日",       "é",         "\u{00A0}",    "\u{2764}",  "\u{E0067}",
    };
    var prng: std.Random.DefaultPrng = .init(0x6772617068); // fixed seed: reproducible
    const random = prng.random();
    var text_buffer: [512]u8 = undefined;
    var expected: [512]u8 = undefined;
    var actual: [512]u8 = undefined;
    for (0..5000) |_| {
        var len: usize = 0;
        for (0..1 + random.uintLessThan(usize, 60)) |_| {
            const piece = pieces[random.uintLessThan(usize, pieces.len)];
            @memcpy(text_buffer[len..][0..piece.len], piece);
            len += piece.len;
        }
        const text = text_buffer[0..len];
        graphemeBreaksUax(text, expected[0..len]);
        graphemeBreaks(text, actual[0..len]);
        try std.testing.expectEqualSlices(u8, expected[0..len], actual[0..len]);
    }
    // Long ASCII runs take the 16-byte path; a CR inside one drops to the byte loop.
    const long = "The quick brown fox jumps over the lazy dog,\r\nand then\u{0301} again over 32 more bytes...";
    graphemeBreaksUax(long, expected[0..long.len]);
    graphemeBreaks(long, actual[0..long.len]);
    try std.testing.expectEqualSlices(u8, expected[0..long.len], actual[0..long.len]);
}

test "graphemeBreaks (ASCII fast path) keeps the fault model on malformed UTF-8" {
    init();
    const texts = [_][]const u8{ "ab\xE3", "a\xE3\x81b", "\xF0ab", "x\xC3a\x80\xFFz", "\x80", "\r\xE3\n" };
    for (texts) |text| {
        var out: [8]u8 = @splat(0xAA);
        graphemeBreaks(text, out[0..text.len]);
        for (out[0..text.len]) |class| try std.testing.expect(class <= c.GRAPHEMEBREAK_INSIDEACHAR);
        try std.testing.expectEqual(cluster_end, out[text.len - 1]);
    }
}
