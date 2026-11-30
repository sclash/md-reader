//! libunibreak wrapper: grapheme clusters (UAX #29) now, line break opportunities (UAX #14) in
//! M1 task 4. The only importer of `c_ub`.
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
