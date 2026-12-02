//! CSS lengths at a display scale, as Blink lays out a zoomed page (DESIGN §6, user's choice M2:
//! Chrome's rules). With zoom-for-DSF the display scale is a page zoom: every CSS length is
//! multiplied by it and held in LayoutUnits, 1/64 of a *physical* pixel (`_64` here). Measured in
//! Chromium 158 on tests/fixtures/m2-blocks.md at 1×, 1.25× and 2× (`tools/chrome-boxes.sh`):
//! - positions stay fractional: at 1.25× the page padding is 56.25 px and blocks stack at y = 139.25,
//!   596.125, … Pixels appear only when painting (rect edges round, glyph baselines round);
//! - a length truncates to 1/64 (`LayoutUnit(float)`): h1's `padding-bottom: .3em` at 2× is
//!   19.2 px → 19.1875 (1228.8/64 → 1228/64), not 19.203125;
//! - a font size rounds to 1/64 (`ComputedFontSizeAsFixed`), and a unitless line height is that
//!   size × the ratio, truncated: h6 (13.6 px) is 16.984375 px tall at 1× (870 × 1.25 = 1087.5 →
//!   1087), but 34 px at 2× (27.2 px → 1741/64, × 1.25 = 2176.25 → 2176);
//! - border widths snap to whole device pixels (floor, at least 1): a 1 px border is 1 px at
//!   1.25×, a blockquote's .25em border 5 px. A `height: 1px` (hr) is a length: 1.25 px at 1.25×.
//! Products are taken in f32, as Blink takes them (`float` CSS values times a `float` zoom).
const std = @import("std");
const limits = @import("limits");

const assert = std.debug.assert;

pub const Units = struct {
    scale: f32,

    pub fn init(scale: f32) Units {
        assert(scale >= limits.display_scale_min and scale <= limits.display_scale_max);
        return .{ .scale = scale };
    }

    /// A CSS length in px: css × scale, truncated to 1/64 px.
    pub fn length(units: Units, css_px: f32) i32 {
        assert(css_px >= 0);
        return @intFromFloat(@floor(css_px * units.scale * 64));
    }

    /// An em length of an element whose font size is `font_css_px`.
    pub fn em(units: Units, value_em: f32, font_css_px: f32) i32 {
        return units.length(value_em * font_css_px);
    }

    /// A border width: whole device pixels (floored), at least one for a non-zero width.
    pub fn border(units: Units, css_px: f32) i32 {
        assert(css_px >= 0);
        if (css_px == 0) return 0;
        const device_px = @max(@floor(css_px * units.scale), 1);
        return @as(i32, @intFromFloat(device_px)) * 64;
    }

    /// A font size: css × scale, rounded to 1/64 px: what line heights and font metrics use.
    pub fn fontSize(units: Units, css_px: f32) u32 {
        assert(css_px > 0);
        return @max(@as(u32, @intFromFloat(@round(css_px * units.scale * 64))), 1);
    }

    /// The size glyphs are shaped and drawn at: css × scale truncated to FreeType's 26.6 (Skia's
    /// `SkScalarToFDot6`). It differs from `fontSize` when the fraction is ≥ 1/128 px: inline code
    /// at 2× is 27.2 px, so line heights use 27.203125 and glyphs 27.1875 (measured: Liberation
    /// Mono advances in Chromium are 16.315 px, 1229/2048 × 27.1875).
    pub fn glyphSize(units: Units, css_px: f32) u32 {
        assert(css_px > 0);
        return @max(@as(u32, @intFromFloat(@floor(css_px * units.scale * 64))), 1);
    }
};

/// A unitless `line-height` (1.5, 1.25, …) for a font of `size_64`: the product, truncated.
pub fn lineHeight(size_64: u32, ratio: f32) i32 {
    assert(size_64 > 0 and ratio > 0);
    return @max(@as(i32, @intFromFloat(@floor(@as(f32, @floatFromInt(size_64)) * ratio))), 1);
}

test "lengths, font sizes and line heights follow Chromium's LayoutUnits" {
    const one: Units = .init(1);
    const fractional: Units = .init(1.25);
    const double: Units = .init(2);
    // Page padding and margins.
    try std.testing.expectEqual(@as(i32, 3600), fractional.length(45)); // 56.25 px
    try std.testing.expectEqual(@as(i32, 20 * 64), fractional.length(16));
    // h1 padding-bottom .3em of 32 px: 9.59375 at 1×, 19.1875 at 2× (truncated, not rounded).
    try std.testing.expectEqual(@as(i32, 614), one.em(0.3, 32));
    try std.testing.expectEqual(@as(i32, 1228), double.em(0.3, 32));
    // h2 .3em of 24 px at 2×: 14.390625.
    try std.testing.expectEqual(@as(i32, 921), double.em(0.3, 24));
    // h6: 13.6 px. Line height 1.25: 16.984375 at 1×, 34 at 2×, 21.25 at 1.25×.
    try std.testing.expectEqual(@as(u32, 870), one.fontSize(13.6));
    try std.testing.expectEqual(@as(u32, 870), one.glyphSize(13.6));
    try std.testing.expectEqual(@as(u32, 1741), double.fontSize(13.6));
    try std.testing.expectEqual(@as(u32, 1740), double.glyphSize(13.6));
    try std.testing.expectEqual(@as(i32, 1087), lineHeight(one.fontSize(13.6), 1.25));
    try std.testing.expectEqual(@as(i32, 34 * 64), lineHeight(double.fontSize(13.6), 1.25));
    try std.testing.expectEqual(@as(i32, 1360), lineHeight(fractional.fontSize(13.6), 1.25));
    // h5 at 1×: 14 px × 1.25 = 17.5.
    try std.testing.expectEqual(@as(i32, 1120), lineHeight(one.fontSize(14), 1.25));
    // Borders: whole device pixels.
    try std.testing.expectEqual(@as(i32, 64), fractional.border(1));
    try std.testing.expectEqual(@as(i32, 5 * 64), fractional.border(4));
    try std.testing.expectEqual(@as(i32, 64), Units.init(0.5).border(1));
    try std.testing.expectEqual(@as(i32, 0), double.border(0));
    // hr's 1 px height is a length, not a border.
    try std.testing.expectEqual(@as(i32, 80), fractional.length(1));
}
