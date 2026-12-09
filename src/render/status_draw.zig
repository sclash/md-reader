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

/// `:ls`'s rows (`layout.status.Listing`) above the status line, whose top is `bottom_px`: the
/// status line's background and top rule, a row per line. Rows that would start above the
/// window aren't drawn (the oldest buffers; Vim would page them). `anchor` keeps that row in
/// view (the outline's selection); `highlight` paints that row's background in `fill` (Vim's
/// `Visual` grey).
pub fn drawListing(target: text_draw.Target, listing: *const layout.status.Listing, bottom_px: i32, rule_px: i32, colors: []const draw_list.Rgba8, highlight: ?u32, anchor: ?u32, fill: draw_list.Rgba8) text_draw.Error!u32 {
    assert(bottom_px >= 0 and listing.rows() > 0);
    const list = target.list;
    try list.setClip(null);
    const shown_rows: u32 = @intCast(@min(@as(i32, @intCast(listing.rows())), @divFloor(bottom_px, listing.row_height_px)));
    if (shown_rows == 0) return 0;
    const top_px = bottom_px - @as(i32, @intCast(shown_rows)) * listing.row_height_px;
    const width_px: f32 = @floatFromInt(listing.width_px);
    try list.rect(0, @floatFromInt(top_px), width_px, @floatFromInt(bottom_px - top_px), colors[@intFromEnum(style.status.background)], .{});
    try list.rect(0, @floatFromInt(top_px), width_px, @floatFromInt(rule_px), colors[@intFromEnum(style.status.rule)], .{});
    var row = target;
    row.viewport_height_px = bottom_px;
    row.x_min_px = 0;
    row.x_max_px = listing.width_px;
    // The rows shown: the last `shown_rows` unless the anchor asks for another run.
    const limit = listing.rows() - shown_rows;
    const first = if (anchor) |selected| @min(selected -| shown_rows / 2, limit) else limit;
    if (highlight) |selected| if (selected >= first and selected < first + shown_rows) {
        const y_px = top_px + @as(i32, @intCast(selected - first)) * listing.row_height_px;
        try list.rect(0, @floatFromInt(y_px), width_px, @floatFromInt(listing.row_height_px), fill, .{});
    };
    var skipped: u32 = 0;
    for (first..first + shown_rows) |line| {
        var one = listing.paragraph;
        one.lines = one.lines[line..][0..1];
        const row_top_64 = (top_px + @as(i32, @intCast(line - first)) * listing.row_height_px) * 64 + listing.text_top_64;
        skipped += try text_draw.drawParagraph(row, one, listing.x_64, row_top_64 - listing.lineOffset64(@intCast(line)), colors, .{});
    }
    return skipped;
}
