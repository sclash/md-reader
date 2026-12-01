//! The page around the document (DESIGN §6): github-markdown-css's readme wrapper,
//! `.markdown-body { box-sizing: border-box; min-width: 200px; max-width: 980px; margin: 0 auto;
//! padding: 45px }` with `padding: 15px` when the window is at most 767 CSS px wide. The window is
//! the viewport (body margin 0). Same LayoutUnit rules as the rest of layout (`units.zig`).
const std = @import("std");
const style = @import("style");
const units_zig = @import("units.zig");

const assert = std.debug.assert;
const metrics = style.metrics;

pub const Page = struct {
    /// The content box's left edge and width, in physical 1/64 px from the window's left.
    content_x_64: i32,
    content_width_64: i32,
    /// Above and below the content (the wrapper's padding).
    padding_64: i32,

    pub fn init(window_width_px: u32, scale: f32) Page {
        const u: units_zig.Units = .init(scale);
        const viewport_64: i32 = @intCast(@as(u64, window_width_px) * 64);
        const narrow = @as(f32, @floatFromInt(window_width_px)) / scale <= metrics.page.narrow_width_px_max;
        const padding_64 = u.length(if (narrow) metrics.page.padding_narrow_px else metrics.page.padding_px);
        const article_64 = std.math.clamp(viewport_64, u.length(page_width_css_px_min), u.length(metrics.page.width_px_max));
        // `margin: 0 auto`: half the free space each side (LayoutUnit division truncates); none
        // when the 200 px minimum overflows the window.
        const left_64 = @divTrunc(@max(viewport_64 - article_64, 0), 2);
        const page: Page = .{
            .content_x_64 = left_64 + padding_64,
            .content_width_64 = @max(article_64 - 2 * padding_64, 64),
            .padding_64 = padding_64,
        };
        assert(page.content_x_64 >= 0 and page.content_width_64 > 0);
        return page;
    }
};

/// The wrapper's `min-width`.
const page_width_css_px_min = 200;

test "Page: the readme wrapper at 1×, 1.25× and 2×" {
    // 900 px at 1×: 45 px padding, 810 px of content (Chromium's boxes for m2-blocks.md).
    try std.testing.expectEqual(Page{ .content_x_64 = 45 * 64, .content_width_64 = 810 * 64, .padding_64 = 45 * 64 }, Page.init(900, 1));
    // 1125 px at 1.25× (900 CSS px): 56.25 px padding, 1012.5 px of content.
    try std.testing.expectEqual(Page{ .content_x_64 = 3600, .content_width_64 = 64800, .padding_64 = 3600 }, Page.init(1125, 1.25));
    // Wider than 980 CSS px: centred.
    try std.testing.expectEqual(@as(i32, (100 + 45) * 64), Page.init(1180, 1).content_x_64);
    // 767 CSS px and narrower: 15 px padding.
    try std.testing.expectEqual(@as(i32, 15 * 64), Page.init(767, 1).padding_64);
    try std.testing.expectEqual(@as(i32, 45 * 64), Page.init(768, 1).padding_64);
    try std.testing.expectEqual(@as(i32, 15 * 128), Page.init(1534, 2).padding_64);
    // Below the 200 px minimum the page overflows the window, from its left edge.
    try std.testing.expectEqual(Page{ .content_x_64 = 15 * 64, .content_width_64 = 170 * 64, .padding_64 = 15 * 64 }, Page.init(120, 1));
}
