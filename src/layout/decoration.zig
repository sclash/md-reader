//! Where Chrome draws a text decoration line (underline, line-through), DESIGN §6. Measured on
//! GitHub's page in Chromium at 1×, 1.25× and 2× (link underlines, `del`), and matched to Blink's
//! code (`TextDecorationInfo`, `TextDecorationOffset`, M2 task 5b; written by Claude at the user's
//! request):
//! - thickness (`text-decoration-thickness: auto`): max(1, font size / 10) device px, and the line
//!   is drawn `trunc(thickness)` whole rows thick, never anti-aliased;
//! - underline (`text-underline-position: auto` with GitHub's `text-underline-offset: .2rem`): the
//!   top edge at the baseline + round(3.2 px × scale) (a fixed offset means no extra gap);
//! - line-through: centred 2/3 of the ascent below the text's top: baseline − ascent/3 −
//!   thickness/2, with the font's unrounded ascent (the rounded one is 1 px off at 2×).
//! The top edge snaps to `floor(y + 0.5)` when drawn (`render/block_draw.zig` rounds rect edges
//! that way); the metrics are those of the decorating box (the `a` or `del`), not of the text
//! under the line, so a link's underline under inline code keeps the link's thickness.
const std = @import("std");
const style = @import("style");

const assert = std.debug.assert;

pub const Kind = enum { underline, line_through };

/// A decoration line relative to its decorating box's baseline: the top edge (1/64 device px,
/// y down, not yet snapped) and the thickness in whole device pixels.
pub const Line = struct {
    offset_64: i32,
    rows: i32,
};

/// The line of a decorating box whose font is `size_64` (1/64 device px) with an unrounded
/// ascent of `ascent_em` per em, at device scale `scale`.
pub fn line(kind: Kind, size_64: u32, ascent_em: f32, scale: f32) Line {
    assert(size_64 > 0 and ascent_em > 0 and scale > 0);
    const size_px = @as(f32, @floatFromInt(size_64)) / 64;
    const thickness_px = @max(1, size_px / 10);
    const rows: i32 = @intFromFloat(@trunc(thickness_px));
    const offset_px: f32 = switch (kind) {
        .underline => @round(style.metrics.link.underline_offset_px * scale),
        .line_through => -(ascent_em * size_px / 3 + thickness_px / 2),
    };
    assert(rows >= 1);
    return .{ .offset_64 = @intFromFloat(@round(offset_px * 64)), .rows = rows };
}

/// The device row a line's top edge lands on, as drawn: `floor(y + 0.5)`.
fn topRow(baseline_64: i32, l: Line) i32 {
    return @divFloor(baseline_64 + l.offset_64 + 32, 64);
}

test "underline and line-through rows match Chromium at 1×, 1.25× and 2×" {
    // Noto Sans (ascender 1069/1000), 16 CSS px. Baselines are the layout's (Chromium's boxes),
    // rows those of GitHub's page in Chromium screenshots: `link` and `Strikethrough` in
    // tests/fixtures/m2-inline.md.
    const ascent_em: f32 = 1.069;
    const cases = [_]struct { scale: f32, size_64: u32, underline_baseline_64: i32, underline_row: i32, strike_baseline_64: i32, strike_row: i32, rows: i32 }{
        .{ .scale = 1, .size_64 = 16 * 64, .underline_baseline_64 = 12824, .underline_row = 203, .strike_baseline_64 = 17098, .strike_row = 261, .rows = 1 },
        .{ .scale = 1.25, .size_64 = 20 * 64, .underline_baseline_64 = 16016, .underline_row = 254, .strike_baseline_64 = 21328, .strike_row = 325, .rows = 2 },
        .{ .scale = 2, .size_64 = 32 * 64, .underline_baseline_64 = 25458, .underline_row = 404, .strike_baseline_64 = 33880, .strike_row = 516, .rows = 3 },
    };
    for (cases) |case| {
        const under = line(.underline, case.size_64, ascent_em, case.scale);
        const through = line(.line_through, case.size_64, ascent_em, case.scale);
        try std.testing.expectEqual(case.rows, under.rows);
        try std.testing.expectEqual(case.rows, through.rows);
        try std.testing.expectEqual(case.underline_row, topRow(case.underline_baseline_64, under));
        try std.testing.expectEqual(case.strike_row, topRow(case.strike_baseline_64, through));
    }
    // Inline code under a link (13.6 px at 2×) still takes the link's 3 rows: thickness comes from
    // the decorating box. Code at its own size would be 2.
    try std.testing.expectEqual(@as(i32, 2), line(.underline, 1741, ascent_em, 2).rows);
}
