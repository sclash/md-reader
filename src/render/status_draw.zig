//! The status line's row → quads (DESIGN §9, §17 `status_line`, M4 task 5a). Pure data plane: the
//! app lays the row out (`layout.status`); this draws it last in the frame, opaque, so nothing of
//! the page drawn under the row shows.
//!
//! Hot path: one frame's row is 2 rects + ≤ 2 clip changes + the visible glyphs (≈ 100 at 4K).
//! Nothing allocates.
const std = @import("std");
const layout = @import("layout");
const style = @import("style");
const draw_list = @import("draw_list.zig");
const text_draw = @import("text_draw.zig");

const assert = std.debug.assert;
const Status = layout.status.Status;

/// Draws `status` with its top at `top_px` (the document area's height). `colors` is the page's
/// palette (indexed by `style.theme.Paint`, as the row's runs are tagged). Returns how many glyphs
/// a full atlas page left out. Leaves the clip unset.
pub fn draw(target: text_draw.Target, status: *const Status, top_px: i32, colors: []const draw_list.Rgba8) text_draw.Error!u32 {
    assert(top_px >= 0 and status.height_px > 0);
    assert(colors.len == style.theme.paint_count);
    const list = target.list;
    try list.setClip(null);
    const x_px: f32 = 0;
    const y_px: f32 = @floatFromInt(top_px);
    const width_px: f32 = @floatFromInt(status.width_px);
    try list.rect(x_px, y_px, width_px, @floatFromInt(status.height_px), colors[@intFromEnum(style.status.background)], .{});
    try list.rect(x_px, y_px, width_px, @floatFromInt(status.rule_px), colors[@intFromEnum(style.status.rule)], .{});
    var row = target;
    row.viewport_height_px = top_px + status.height_px;
    var skipped: u32 = 0;
    const text_top_64 = top_px * 64 + status.text_top_64;
    for ([_]*const layout.status.Part{ &status.left, &status.right }) |part| {
        if (part.isEmpty() or part.clip_max_px <= part.clip_min_px) continue;
        try list.setClip(.{ .x_px = part.clip_min_px, .y_px = top_px, .width_px = part.clip_max_px - part.clip_min_px, .height_px = status.height_px });
        row.x_min_px = part.clip_min_px;
        row.x_max_px = part.clip_max_px;
        // Only the first line: a hard break in a file name would make a second.
        var first = part.paragraph;
        first.lines = first.lines[0..1];
        skipped += try text_draw.drawParagraph(row, first, part.x_64, text_top_64, colors, .{});
    }
    try list.setClip(null);
    return skipped;
}
