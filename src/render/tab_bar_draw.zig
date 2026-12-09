//! The tab bar's row → quads (DESIGN §9, §17 `tab_bar_look`, M4 task 5c). Pure data plane: the
//! app lays the row out (`layout.tab_bar`); this draws it at the window's top after the page,
//! opaque, so nothing of the page drawn under the row shows.
//!
//! Hot path: one frame's row is 3 rects + 2 clip changes + the visible glyphs (≈ 60 for a few
//! tabs). Nothing allocates.
const std = @import("std");
const layout = @import("layout");
const style = @import("style");
const draw_list = @import("draw_list.zig");
const text_draw = @import("text_draw.zig");

const assert = std.debug.assert;
const TabBar = layout.tab_bar.TabBar;

/// Draws `bar` at the window's top. `colors` is the page's palette (indexed by
/// `style.theme.Paint`, as the labels' runs are tagged); `underline` is the active item's colour.
/// Returns how many glyphs a full atlas page left out. Leaves the clip unset.
pub fn draw(target: text_draw.Target, bar: *const TabBar, colors: []const draw_list.Rgba8, underline: draw_list.Rgba8) text_draw.Error!u32 {
    assert(bar.height_px > 0 and bar.rule_px < bar.height_px);
    assert(colors.len == style.theme.paint_count);
    const list = target.list;
    try list.setClip(null);
    const width_px: f32 = @floatFromInt(bar.width_px);
    const height_px: f32 = @floatFromInt(bar.height_px);
    try list.rect(0, 0, width_px, height_px, colors[@intFromEnum(style.tab_bar.background)], .{});
    try list.rect(0, height_px - @as(f32, @floatFromInt(bar.rule_px)), width_px, @floatFromInt(bar.rule_px), colors[@intFromEnum(style.tab_bar.rule)], .{});
    var row = target;
    row.viewport_height_px = bar.height_px;
    row.x_min_px = 0;
    row.x_max_px = bar.width_px;
    try list.setClip(.{ .x_px = 0, .y_px = 0, .width_px = bar.width_px, .height_px = bar.height_px });
    // Only the first line: a hard break in a file name would make a second.
    var first = bar.paragraph;
    first.lines = first.lines[0..1];
    const skipped = try text_draw.drawParagraph(row, first, bar.x_64, bar.text_top_64, colors, .{});
    if (bar.underline_width_64 > 0) {
        const underline_px: f32 = @floatFromInt(bar.underline_px);
        try list.rect(
            @as(f32, @floatFromInt(bar.underline_x_64)) / 64,
            height_px - underline_px,
            @as(f32, @floatFromInt(bar.underline_width_64)) / 64,
            underline_px,
            underline,
            .{ .radius_px = @min(bar.underline_radius_px, underline_px / 2) },
        );
    }
    try list.setClip(null);
    return skipped;
}
