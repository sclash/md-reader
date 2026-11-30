//! libunibreak wrapper: grapheme clusters (UAX #29) and line break opportunities (UAX #14).
//! The only importer of `c_ub`.
//!
//! Fault model: none. The functions accept any bytes (invalid UTF-8 is treated as single
//! characters) and write one class per input byte.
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
pub fn graphemeBreaks(text: []const u8, out: []u8) void {
    assert(out.len == text.len and text.len > 0);
    c.set_graphemebreaks_utf8(text.ptr, text.len, null, @ptrCast(out.ptr));
    assert(out[out.len - 1] == cluster_end);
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
    c.set_linebreaks_utf8(text.ptr, text.len, null, @ptrCast(out.ptr));
    const last: *u8 = @ptrCast(&out[out.len - 1]);
    assert(last.* == c.LINEBREAK_INDETERMINATE or last.* == c.LINEBREAK_MUSTBREAK);
    last.* = c.LINEBREAK_MUSTBREAK;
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
