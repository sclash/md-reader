//! A laid-out document → quads (DESIGN §7): the top-level blocks in view, found by binary search on
//! their prefix-summed tops (§6), each drawn as its rects (backgrounds, borders, rules) and then its
//! text. Pure data plane: colours come in as a palette indexed by `style.theme.Paint`, so a theme
//! switch redraws without laying out again. Nothing allocates.
//!
//! Rects are snapped as Chrome paints boxes (`ToPixelSnappedRect`): each edge rounds to the
//! nearest pixel, so a 1.25 px rule at y = 736.125 covers row 736 only, and adjacent boxes never
//! overlap or leave a gap. A circle bullet's ring is stroked centred on its snapped rect's edge
//! (Skia's hairline), and a task checkbox is painted as Chrome's native theme paints it (M2 task
//! 5c, `drawCheckbox`).
const std = @import("std");
const text = @import("text");
const layout = @import("layout");
const draw_list = @import("draw_list.zig");
const text_draw = @import("text_draw.zig");

const assert = std.debug.assert;
const roundDiv64 = text_draw.roundDiv64;

pub const Error = draw_list.DrawList.Error;

/// Draws the blocks of `document` that meet the target, with the document's content box at
/// (`origin_x_64`, `origin_y_64`) in the target's physical 1/64 px (scrolling moves the origin up).
/// Returns how many glyphs a full atlas page left out.
const Snapped = struct { x0: i32, y0: i32, x1: i32, y1: i32 };

/// A disabled task checkbox as Chrome paints it (`ThemePainterDefault::ApplyZoomToRect`, then
/// `NativeThemeBase::PaintCheckbox`): the border box, its origin and size each rounded, divided by
/// the zoom and truncated to whole CSS px (16.25 px at 1.25× → 16 → 12 → painted 15 px wide,
/// measured), its largest centred square, then in
/// CSS px × zoom: unchecked, a 1 px frame around the fill with a 2.5 px outer radius; checked, the
/// accent with a 2 px radius and the check mark (`text.shapes`, from the mask atlas). Returns 1
/// when a full atlas page left the mark out.
fn drawCheckbox(target: text_draw.Target, box: Snapped, checked: bool, zoom: f32, colors: []const draw_list.Rgba8) Error!u32 {
    const unzoomed_width: f32 = @floor(@as(f32, @floatFromInt(box.x1 - box.x0)) / zoom);
    const unzoomed_height: f32 = @floor(@as(f32, @floatFromInt(box.y1 - box.y0)) / zoom);
    const side = @min(unzoomed_width, unzoomed_height);
    if (side <= 0) return 0;
    const x_px = @as(f32, @floatFromInt(box.x0)) + (unzoomed_width - side) / 2 * zoom;
    const y_px = @as(f32, @floatFromInt(box.y0)) + (unzoomed_height - side) / 2 * zoom;
    const side_px = side * zoom;
    if (!checked) {
        try target.list.rect(x_px, y_px, side_px, side_px, colors[@intFromEnum(layout.document.Paint.control_fill)], .{
            .radius_px = 2.5 * zoom,
            .border_px = zoom,
            .border_color = colors[@intFromEnum(layout.document.Paint.control_border)],
        });
        return 0;
    }
    try target.list.rect(x_px, y_px, side_px, side_px, colors[@intFromEnum(layout.document.Paint.control_accent)], .{ .radius_px = 2 * zoom });
    const left_px = @floor(x_px);
    const top_px = @floor(y_px);
    const placed = target.glyphs.getShape(target.faces, .{
        .shape = .check,
        .size_64 = @intFromFloat(@round(side_px * 64)),
        .x_64 = @intFromFloat(@round((x_px - left_px) * 64)),
        .y_64 = @intFromFloat(@round((y_px - top_px) * 64)),
    }, target.epoch) catch |err| switch (err) {
        error.AtlasFull => return 1,
    };
    if (placed.width == 0) return 0;
    try target.list.push(.{
        .x_px = left_px,
        .y_px = top_px,
        .width_px = @floatFromInt(placed.width),
        .height_px = @floatFromInt(placed.height),
        .texel_x = placed.x,
        .texel_y = placed.y,
        .texel_width = placed.width,
        .texel_height = placed.height,
        .color = colors[@intFromEnum(layout.document.Paint.control_check)],
        .kind = .mask_glyph,
    });
    return 0;
}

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
            switch (rect.shape) {
                .box => try target.list.rect(@floatFromInt(x0), @floatFromInt(y0), @floatFromInt(x1 - x0), @floatFromInt(y1 - y0), colors[@intFromEnum(rect.fill)], .{
                    .radius_px = @as(f32, @floatFromInt(rect.radius_64)) / 64,
                    .corners = @bitCast(rect.corners),
                    .border_px = @as(f32, @floatFromInt(rect.border_64)) / 64,
                    .border_color = colors[@intFromEnum(rect.border_paint)],
                }),
                .ring => {
                    const half_px = @as(f32, @floatFromInt(rect.border_64)) / 128;
                    var clear = colors[@intFromEnum(rect.fill)];
                    clear.a = 0;
                    try target.list.rect(@as(f32, @floatFromInt(x0)) - half_px, @as(f32, @floatFromInt(y0)) - half_px, @as(f32, @floatFromInt(x1 - x0)) + 2 * half_px, @as(f32, @floatFromInt(y1 - y0)) + 2 * half_px, clear, .{
                        .radius_px = @as(f32, @floatFromInt(@max(x1 - x0, y1 - y0))),
                        .border_px = 2 * half_px,
                        .border_color = colors[@intFromEnum(rect.border_paint)],
                    });
                },
                // Blink rounds a checkbox's origin and size on their own (`ThemePainter::
                // SnapRectForPaint`), so its painted size doesn't depend on where it sits.
                .checkbox_unchecked, .checkbox_checked => skipped += try drawCheckbox(target, .{
                    .x0 = x0,
                    .y0 = y0,
                    .x1 = x0 + roundDiv64(rect.width_64),
                    .y1 = y0 + roundDiv64(rect.height_64),
                }, rect.shape == .checkbox_checked, document.scale, colors),
            }
        }
        for (laid.text_start..laid.text_end) |text_index| {
            const t = document.texts[text_index];
            skipped += try text_draw.drawParagraph(target, document.paragraph(@intCast(text_index)), origin_x_64 + t.x_64, top_64 + t.y_64, colors);
        }
    }
    return skipped;
}
