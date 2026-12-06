//! Where Chrome draws a text decoration line (underline, line-through), DESIGN §6. Measured on
//! GitHub's page in Chromium at 1×, 1.25× and 2× (link underlines, `del`, `del code`), and matched
//! to Blink's code (`TextDecorationInfo`, `TextDecorationOffset`; M2 task 5b, the line-through
//! rule redone by fidelity follow-up 4, ADR-036; written by Claude at the user's request).
//!
//! A decoration belongs to its decorating box (the `a`, the `del`, or a `code` that inherits its
//! parent's lines) and is painted on each text under it (the target text) in the decorating box's
//! colour and metrics:
//! - thickness (`text-decoration-thickness: auto`): max(1, font size / 10) device px, drawn
//!   `trunc(thickness)` whole rows thick, never anti-aliased;
//! - underline (`text-underline-position: auto` with GitHub's `text-underline-offset: .2rem`): the
//!   top edge at the decorating box's baseline + round(3.2 px × scale);
//! - line-through: the top edge at the *target text's* line-over (the top of its content area,
//!   moved by its paint box's rounding, ADR-034) + 2/3 of the *decorating box's* ascent −
//!   thickness/2 (`ComputeLineThroughLineData`; Blink adds the decorating box's offset to
//!   underlines only). The ascent is the font's rounded one (`FontMetrics::FloatAscent`, Linux's
//!   descent hack included: `lines.ContentArea`). On text in the decorating box's own font this
//!   is the familiar "baseline − ascent/3 − thickness/2"; on inline code in a `del` it lands the
//!   `del`'s line on the code's baseline (the code's ascent is smaller), as Chrome draws it.
//! The top edge snaps to `floor(y + 0.5)` when drawn (`render/block_draw.zig` rounds rect edges
//! that way).
const std = @import("std");
const style = @import("style");

const assert = std.debug.assert;

pub const Kind = enum { underline, line_through };

/// A decoration line: the top edge's offset (1/64 device px, y down, not yet snapped) from its
/// reference (`underline`: the decorating box's baseline; `lineThrough`: the target text's
/// line-over), and the thickness in whole device pixels.
pub const Line = struct {
    offset_64: i32,
    rows: i32,
};

/// The underline of a decorating box whose font is `size_64` (1/64 device px) at device scale
/// `scale`, from that box's baseline.
pub fn underline(size_64: u32, scale: f32) Line {
    assert(size_64 > 0 and scale > 0);
    const offset_px = @round(style.metrics.link.underline_offset_px * scale);
    return .{ .offset_64 = @intFromFloat(offset_px * 64), .rows = rows(size_64) };
}

/// The line-through of a decorating box whose font is `size_64` with a rounded ascent of
/// `ascent_64` (both 1/64 device px), from the line-over of the text it is painted on.
pub fn lineThrough(size_64: u32, ascent_64: i32) Line {
    assert(size_64 > 0 and ascent_64 > 0);
    const offset_64 = @divFloor(2 * ascent_64 + 1, 3) - @as(i32, @intCast(@divFloor(thickness_64(size_64) + 1, 2)));
    assert(offset_64 < ascent_64);
    return .{ .offset_64 = offset_64, .rows = rows(size_64) };
}

/// `text-decoration-thickness: auto`: a tenth of the font size, at least one device pixel.
fn thickness_64(size_64: u32) u32 {
    return @max(64, (size_64 + 5) / 10);
}

fn rows(size_64: u32) i32 {
    const whole: i32 = @intCast(thickness_64(size_64) / 64);
    assert(whole >= 1);
    return whole;
}

/// The device row a line's top edge lands on, as drawn: `floor(y + 0.5)`.
fn topRow(reference_64: i32, l: Line) i32 {
    return @divFloor(reference_64 + l.offset_64 + 32, 64);
}

test "underline rows match Chromium at 1×, 1.25× and 2×" {
    // Baselines are the layout's (Chromium's boxes), rows those of GitHub's page in Chromium
    // screenshots: `link` in tests/fixtures/m2-inline.md (Noto Sans, 16 CSS px).
    const cases = [_]struct { scale: f32, size_64: u32, baseline_64: i32, row: i32, rows: i32 }{
        .{ .scale = 1, .size_64 = 16 * 64, .baseline_64 = 12824, .row = 203, .rows = 1 },
        .{ .scale = 1.25, .size_64 = 20 * 64, .baseline_64 = 16016, .row = 254, .rows = 2 },
        .{ .scale = 2, .size_64 = 32 * 64, .baseline_64 = 25458, .row = 404, .rows = 3 },
    };
    for (cases) |case| {
        const l = underline(case.size_64, case.scale);
        try std.testing.expectEqual(case.rows, l.rows);
        try std.testing.expectEqual(case.row, topRow(case.baseline_64, l));
    }
    // Inline code under a link (13.6 px at 2×) still takes the link's 3 rows: thickness comes from
    // the decorating box. Code at its own size would be 2.
    try std.testing.expectEqual(@as(i32, 2), underline(1741, 2).rows);
}

test "line-through rows match Chromium at 1×, 1.25× and 2× (del, del over code, code's own)" {
    // m2-inline.md's `Strikethrough` and `~~a strike with `code` inside~~`. The line-over is the
    // target text's content-area top after its paint box's rounding (ADR-034): a plain run's line
    // box top rounds by −.15625 / −.25 / −.375 px; the code's padded box by −.4375 / +.140625 /
    // +.0625 px. Ascents are the rounded content-area ones: Noto Sans 17 / 21 / 33 px (the Linux
    // descent hack takes one at 2×), Liberation Mono 11 / 13 / 22 px at 13.6 CSS px.
    const del_1x = .{ 16 * 64, 17 * 64 };
    const del_125x = .{ 20 * 64, 21 * 64 };
    const del_2x = .{ 32 * 64, 33 * 64 };
    const cases = [_]struct { line_over_64: i32, size_64: u32, ascent_64: i32, row: i32, rows: i32 }{
        // The del's line on its own text.
        .{ .line_over_64 = 250 * 64, .size_64 = del_1x[0], .ascent_64 = del_1x[1], .row = 261, .rows = 1 },
        .{ .line_over_64 = 312 * 64, .size_64 = del_125x[0], .ascent_64 = del_125x[1], .row = 325, .rows = 2 },
        .{ .line_over_64 = 496 * 64, .size_64 = del_2x[0], .ascent_64 = del_2x[1], .row = 516, .rows = 3 },
        // The del's line on the code's text: on the code's baseline (267, 333.39, 529.44 px).
        .{ .line_over_64 = 16366, .size_64 = del_1x[0], .ascent_64 = del_1x[1], .row = 266, .rows = 1 },
        .{ .line_over_64 = 20505, .size_64 = del_125x[0], .ascent_64 = del_125x[1], .row = 333, .rows = 2 },
        .{ .line_over_64 = 32476, .size_64 = del_2x[0], .ascent_64 = del_2x[1], .row = 528, .rows = 3 },
        // The code's own line (`del code { text-decoration: inherit }`), in the code's metrics.
        .{ .line_over_64 = 16366, .size_64 = 870, .ascent_64 = 11 * 64, .row = 262, .rows = 1 },
        .{ .line_over_64 = 20505, .size_64 = 17 * 64, .ascent_64 = 13 * 64, .row = 328, .rows = 1 },
        .{ .line_over_64 = 32476, .size_64 = 1740, .ascent_64 = 22 * 64, .row = 521, .rows = 2 },
    };
    for (cases) |case| {
        const l = lineThrough(case.size_64, case.ascent_64);
        try std.testing.expectEqual(case.rows, l.rows);
        try std.testing.expectEqual(case.row, topRow(case.line_over_64, l));
    }
}
