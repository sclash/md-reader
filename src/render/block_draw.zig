//! A laid-out document → quads (DESIGN §7): the top-level blocks in view, found by binary search on
//! their prefix-summed tops (§6), each drawn as its rects (backgrounds, borders, rules) and then its
//! text. Pure data plane: colours come in as a palette indexed by `style.theme.Paint`, so a theme
//! switch redraws without laying out again. Nothing allocates.
//!
//! Rects are snapped as Chrome paints boxes (`ToPixelSnappedRect`): each edge rounds to the
//! nearest pixel, so a 1.25 px rule at y = 736.125 covers row 736 only, and adjacent boxes never
//! overlap or leave a gap.
const std = @import("std");
const layout = @import("layout");
const draw_list = @import("draw_list.zig");
const text_draw = @import("text_draw.zig");

const assert = std.debug.assert;
const roundDiv64 = text_draw.roundDiv64;

pub const Error = draw_list.DrawList.Error;

/// Draws the blocks of `document` that meet the target, with the document's content box at
/// (`origin_x_64`, `origin_y_64`) in the target's physical 1/64 px (scrolling moves the origin up).
/// Returns how many glyphs a full atlas page left out.
pub fn drawDocument(target: text_draw.Target, document: *const layout.Document, origin_x_64: i32, origin_y_64: i32, colors: []const draw_list.Rgba8) Error!u32 {
    assert(target.epoch >= 1);
    // Glyphs (emoji, descenders) can spill a little past their block: a block is drawn if its box
    // is within a margin of the target, and the text pass culls line by line.
    const margin_64: i32 = 64 * 64;
    const bottom_64: i32 = target.viewport_height_px * 64 + margin_64;
    var skipped: u32 = 0;
    var index = document.firstBelow(-origin_y_64 - margin_64);
    while (index < document.laid_count) : (index += 1) {
        const laid = document.laid[index];
        const top_64 = origin_y_64 + laid.top_64;
        if (top_64 >= bottom_64) break;
        for (document.rects[laid.rect_start..laid.rect_end]) |rect| {
            assert(@intFromEnum(rect.fill) < colors.len);
            const x0 = roundDiv64(origin_x_64 + rect.x_64);
            const y0 = roundDiv64(top_64 + rect.y_64);
            const x1 = roundDiv64(origin_x_64 + rect.x_64 + rect.width_64);
            const y1 = roundDiv64(top_64 + rect.y_64 + rect.height_64);
            if (x1 <= x0 or y1 <= y0 or y1 <= 0 or y0 >= target.viewport_height_px) continue;
            try target.list.rect(@floatFromInt(x0), @floatFromInt(y0), @floatFromInt(x1 - x0), @floatFromInt(y1 - y0), colors[@intFromEnum(rect.fill)], .{
                .radius_px = @as(f32, @floatFromInt(rect.radius_64)) / 64,
                .corners = @bitCast(rect.corners),
            });
        }
        for (laid.text_start..laid.text_end) |text_index| {
            const t = document.texts[text_index];
            skipped += try text_draw.drawParagraph(target, document.paragraph(@intCast(text_index)), origin_x_64 + t.x_64, top_64 + t.y_64, colors);
        }
    }
    return skipped;
}
