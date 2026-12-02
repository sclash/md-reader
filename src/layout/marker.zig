//! List markers (DESIGN §6, M2 task 5c): which marker an item gets, its text, and the geometry
//! of a bullet, as Chrome draws an outside `::marker` for GitHub's lists. Pure functions.
//!
//! Styles: the UA sheet makes a `ul` disc, a `ul` inside one list circle, inside two or more square
//! (`ul ul`, `ol ul` …); GitHub makes an `ol` lower-roman inside one list and lower-alpha inside
//! two or more (`ol ol`, `ul ol` / `ul ul ol` …). A task item (`.task-list-item`) has none.
//! Text markers are the counter in its style plus the suffix ". " (CSS Counter Styles: lower-roman
//! covers 1–3999 and lower-alpha 1 and up; outside its range a counter falls back to decimal).
//! Bullets are shapes, not glyphs: Blink lays out the marker as text and paints a disc, circle or
//! square in it from the font's rounded ascent (`ListMarker::RelativeSymbolMarkerRect`, measured to
//! the pixel at 1×, 1.25× and 2×).
const std = @import("std");

const assert = std.debug.assert;

pub const Style = enum {
    none,
    disc,
    circle,
    square,
    decimal,
    lower_roman,
    lower_alpha,

    pub fn isSymbol(s: Style) bool {
        return s == .disc or s == .circle or s == .square;
    }
};

/// The marker style of an item in a list nested inside `depth` other lists.
pub fn styleOf(ordered: bool, depth: u16, task: bool) Style {
    if (task) return .none;
    if (ordered) return switch (depth) {
        0 => .decimal,
        1 => .lower_roman,
        else => .lower_alpha,
    };
    return switch (depth) {
        0 => .disc,
        1 => .circle,
        else => .square,
    };
}

/// The longest marker text: "mmmdccclxxxviii. " (3888) is 17 bytes; decimal up to 10 digits.
pub const text_bytes_max = 17;

/// The marker text of counter `value` in a text style, written into `out` (Chrome's `::marker`
/// content: the counter, then ". "). Written by Claude at the user's request (M2 task 5c).
pub fn text(value: u32, s: Style, out: *[text_bytes_max]u8) []const u8 {
    assert(!s.isSymbol() and s != .none);
    var len: usize = switch (s) {
        .lower_roman => if (value >= 1 and value <= 3999) roman(value, out) else decimal(value, out),
        .lower_alpha => if (value >= 1) alpha(value, out) else decimal(value, out),
        else => decimal(value, out),
    };
    out[len..][0..2].* = ". ".*;
    len += 2;
    assert(len <= text_bytes_max);
    return out[0..len];
}

fn decimal(value: u32, out: *[text_bytes_max]u8) usize {
    return (std.fmt.bufPrint(out, "{d}", .{value}) catch unreachable).len; // ≤ 10 digits < 17.
}

/// Additive: the largest symbol that fits, repeatedly (1–3999, so at most 15 letters).
fn roman(value: u32, out: *[text_bytes_max]u8) usize {
    assert(value >= 1 and value <= 3999);
    const symbols = [_]struct { u32, []const u8 }{
        .{ 1000, "m" }, .{ 900, "cm" }, .{ 500, "d" }, .{ 400, "cd" }, .{ 100, "c" }, .{ 90, "xc" },
        .{ 50, "l" },   .{ 40, "xl" },  .{ 10, "x" },  .{ 9, "ix" },   .{ 5, "v" },   .{ 4, "iv" },
        .{ 1, "i" },
    };
    var rest = value;
    var len: usize = 0;
    for (symbols) |symbol| {
        while (rest >= symbol[0]) : (rest -= symbol[0]) {
            @memcpy(out[len..][0..symbol[1].len], symbol[1]);
            len += symbol[1].len;
        }
    }
    assert(rest == 0 and len <= 15);
    return len;
}

/// Bijective base 26 (a … z, aa … zz, aaa …): digits 1–26, so there is no zero. 2³² − 1 needs
/// 7 letters.
fn alpha(value: u32, out: *[text_bytes_max]u8) usize {
    assert(value >= 1);
    var digits: [7]u8 = undefined;
    var count: usize = 0;
    var rest: u64 = value;
    while (rest > 0) : (count += 1) {
        rest -= 1;
        digits[count] = 'a' + @as(u8, @intCast(rest % 26));
        rest /= 26;
    }
    for (0..count) |index| out[index] = digits[count - 1 - index];
    return count;
}

/// Where Blink paints a bullet, from the marker font's ascent in whole physical pixels
/// (`FontMetrics::Ascent()`, Linux's descent hack included). All whole pixels.
pub const Symbol = struct {
    /// From the item's content-box left edge to the shape's left edge (negative: in the indent).
    x_px: i32,
    /// From the top of the marker's text (its baseline minus the ascent) to the shape's top.
    y_px: i32,
    /// Width and height.
    size_px: i32,

    /// `InlineMarginsForOutside` puts the marker box at −(ascent·2/3) − 7 − 1 px from the
    /// content edge; `RelativeSymbolMarkerRect` puts the shape 1 px into it, 3·(ascent −
    /// ascent·2/3)/2 px below its top, (ascent·2/3 + 1)/2 px square (C++ integer division).
    pub fn of(ascent_px: i32) Symbol {
        assert(ascent_px > 0);
        const marker_padding_px = 7;
        const offset = @divTrunc(ascent_px * 2, 3);
        return .{
            .x_px = -offset - marker_padding_px - 1 + 1,
            .y_px = @divTrunc(3 * (ascent_px - offset), 2),
            .size_px = @divTrunc(offset + 1, 2),
        };
    }
};

const testing = std.testing;

fn expectText(expected: []const u8, value: u32, s: Style) !void {
    var buffer: [text_bytes_max]u8 = undefined;
    try testing.expectEqualStrings(expected, text(value, s, &buffer));
}

test "text: decimal, roman and alpha counters with Chrome's fallbacks" {
    try expectText("1. ", 1, .decimal);
    try expectText("0. ", 0, .decimal);
    try expectText("123456789. ", 123456789, .decimal);
    try expectText("4294967295. ", std.math.maxInt(u32), .decimal);
    try expectText("i. ", 1, .lower_roman);
    try expectText("iv. ", 4, .lower_roman);
    try expectText("xiv. ", 14, .lower_roman);
    try expectText("mcmxcix. ", 1999, .lower_roman);
    try expectText("mmmdccclxxxviii. ", 3888, .lower_roman); // the longest: 17 bytes
    try expectText("mmmcmxcix. ", 3999, .lower_roman);
    // Outside lower-roman's 1–3999: decimal (measured in Chromium: "4000.").
    try expectText("4000. ", 4000, .lower_roman);
    try expectText("0. ", 0, .lower_roman);
    try expectText("a. ", 1, .lower_alpha);
    try expectText("z. ", 26, .lower_alpha);
    try expectText("aa. ", 27, .lower_alpha);
    try expectText("az. ", 52, .lower_alpha);
    try expectText("ba. ", 53, .lower_alpha);
    try expectText("zz. ", 702, .lower_alpha);
    try expectText("aaa. ", 703, .lower_alpha);
    try expectText("mwlqkwu. ", std.math.maxInt(u32), .lower_alpha);
    // Below lower-alpha's range: decimal.
    try expectText("0. ", 0, .lower_alpha);
}

test "styleOf: UA bullets and GitHub's ordered styles by nesting; task items have none" {
    try testing.expectEqual(Style.disc, styleOf(false, 0, false));
    try testing.expectEqual(Style.circle, styleOf(false, 1, false));
    try testing.expectEqual(Style.square, styleOf(false, 2, false));
    try testing.expectEqual(Style.square, styleOf(false, 9, false));
    try testing.expectEqual(Style.decimal, styleOf(true, 0, false));
    try testing.expectEqual(Style.lower_roman, styleOf(true, 1, false));
    try testing.expectEqual(Style.lower_alpha, styleOf(true, 2, false));
    try testing.expectEqual(Style.lower_alpha, styleOf(true, 5, false));
    try testing.expectEqual(Style.none, styleOf(true, 0, true));
}

test "Symbol: Blink's bullet rects for Noto Sans at 1×, 1.25× and 2× (measured in Chromium)" {
    // 1×: ascent 17 → the 6 px disc at content − 18, 9 px below the text top (rows 162–167 for a
    // line whose text top is 152.59375, content edge 77: columns 59–64).
    try testing.expectEqual(Symbol{ .x_px = -18, .y_px = 9, .size_px = 6 }, Symbol.of(17));
    // 1.25×: ascent 21 → 7 px at content − 21, 10 below (columns 75–81 for the edge at 96.25).
    try testing.expectEqual(Symbol{ .x_px = -21, .y_px = 10, .size_px = 7 }, Symbol.of(21));
    // 2×: ascent 33 (34 before the descent hack) → 11 px at content − 29, 16 below.
    try testing.expectEqual(Symbol{ .x_px = -29, .y_px = 16, .size_px = 11 }, Symbol.of(33));
}
