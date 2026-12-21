//! Laid-out paragraphs → glyph quads (DESIGN §5, §7). Pure data plane: it reads `lines.layout`'s
//! output, looks glyphs up in the `GlyphCache` (rasterising misses into the CPU atlas pages) and
//! pushes instances. The upload of what it rasterised is the caller's job (`Atlas.takeDirty`).
//!
//! Placement, as Chrome paints text: the paragraph's origin stays in 1/64 px (layout positions are
//! fractional at fractional scales), the pen x (origin + glyph x) is snapped to the nearest
//! subpixel bin (a quarter pixel when `subpixel`, else a whole pixel), the glyph's baseline is
//! origin + `line.baseline_64` + `glyph.y_64`, moved by the rounding of the box its text is painted
//! from (`Run.snap_top_64`) and rounded once to a pixel, and the bitmap's top-left is
//! pen + (left, -top). Each run draws in `colors[run.tag]` (layout tags runs with their paint).
//! Hidden glyphs (hard breaks) and empty bitmaps (spaces) push nothing. Nothing allocates.
//!
//! A miss the frame's `raster` budget doesn't admit is left out too (drawn by a later frame, M3
//! task 7a); the budget counts it.
//!
//! A full atlas page (`error.AtlasFull`: the frame needs more distinct glyphs than a page holds,
//! ≈ 3 500–4 000 distinct 32 px CJK glyphs) skips only the glyphs that miss: glyphs already in the
//! atlas still draw. The caller reports the count (user's choice, M1: skip and report).
const std = @import("std");
const text = @import("text");
const layout = @import("layout");
const draw_list = @import("draw_list.zig");

const assert = std.debug.assert;
const lines = text.lines;

pub const Error = draw_list.DrawList.Error;

/// Search matches in one paragraph (sorted by start): their glyphs draw in `color` (Chrome's
/// find draws matched text black over the highlight, DESIGN §17).
pub const Marked = struct {
    matches: []const layout.search.Match = &.{},
    color: draw_list.Rgba8 = .{ .r = 0, .g = 0, .b = 0 },
    /// The caret's cluster (caret mode): its glyphs draw in `caret_color`, over everything.
    caret_cluster: u32 = no_caret,
    caret_color: draw_list.Rgba8 = .{ .r = 0, .g = 0, .b = 0 },

    pub const no_caret: u32 = std.math.maxInt(u32);
};

pub const Target = struct {
    list: *draw_list.DrawList,
    glyphs: *text.GlyphCache,
    faces: *text.FaceTable,
    /// The frame number (≥ 1): glyphs used in this epoch stay in the atlas until the next one.
    epoch: u32,
    /// How many misses this frame may rasterise; it counts the ones it left out.
    raster: *text.glyph_cache.RasterBudget,
    /// Quarter-pixel bins below 2× scale, whole pixels at ≥ 2× (DESIGN §5).
    subpixel: bool,
    /// Lines entirely outside [0, viewport_height_px) are skipped.
    viewport_height_px: i32,
    /// Runs and glyphs entirely outside [x_min_px, x_max_px) are skipped: a scroll container's
    /// clip (a `pre` line of 2 000 characters pushed every glyph, then the scissor dropped them:
    /// frame p99 9.5 ms, M2 review). Unclipped text stays within the page.
    x_min_px: i32 = std.math.minInt(i32),
    x_max_px: i32 = std.math.maxInt(i32),
};

/// Draws `paragraph` with its top-left at (`x_64`, `top_64`), in the target's physical 1/64 px.
/// `colors` is indexed by run tag; `marked` glyphs draw in its colour instead. Returns how many
/// glyphs a full atlas page left out.
pub fn drawParagraph(target: Target, paragraph: lines.Paragraph, x_64: i32, top_64: i32, colors: []const draw_list.Rgba8, marked: Marked) Error!u32 {
    assert(target.epoch >= 1);
    assert(target.viewport_height_px >= 0);
    if (paragraph.lines.len == 0) return 0;
    var skipped: u32 = 0;
    for (paragraph.lines) |line| {
        // Cull with the line's height of margin each side: glyphs may overflow their box (emoji).
        // Lines differ in height since inline boxes grow them (a line with code is taller).
        const baseline_px = roundDiv64(top_64 + line.baseline_64);
        const margin_px = ceilDiv64(line.height_64);
        if (baseline_px + margin_px <= 0 or baseline_px - margin_px >= target.viewport_height_px) continue;
        // The same margin sideways (an emoji or an italic overhang spills past its advance).
        const lo_64: i64 = (@as(i64, target.x_min_px) - margin_px) * 64 - x_64;
        const hi_64: i64 = (@as(i64, target.x_max_px) + margin_px) * 64 - x_64;
        for (paragraph.runs[line.run_start..line.run_end]) |run| {
            assert(run.tag < colors.len);
            if (run.x_64 + @as(i64, run.width_64) < lo_64 or run.x_64 > hi_64) continue;
            const color: draw_list.Rgba8 = if (run.color) |c| .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a } else colors[run.tag];
            // Blink moves the text by its box's rounding (`Run.snap_top_64`), then rounds the baseline.
            const box_top_64 = top_64 + run.snap_top_64;
            const snap_64 = roundDiv64(box_top_64) * 64 - box_top_64;
            assert(snap_64 > -32 and snap_64 <= 32);
            const glyphs = paragraph.glyphs[run.glyph_start..run.glyph_end];
            const visible = visibleRange(glyphs, lo_64, hi_64);
            for (glyphs[visible.start..visible.end]) |placed| {
                if (placed.id == lines.Glyph.hidden) continue;
                if (placed.x_64 < lo_64 or placed.x_64 > hi_64) continue;
                // A binary search per glyph, only in a paragraph with matches on screen.
                const marked_glyph = marked.matches.len > 0 and layout.search.covers(marked.matches, placed.cluster);
                const glyph_color = if (placed.cluster == marked.caret_cluster) marked.caret_color else if (marked_glyph) marked.color else color;
                drawGlyph(target, .{ .face = run.face, .size_64 = run.size_64, .fallback = run.fallback }, placed.id, x_64 + placed.x_64, roundDiv64(top_64 + line.baseline_64 + placed.y_64 + snap_64), glyph_color) catch |err| switch (err) {
                    error.AtlasFull => skipped += 1,
                    error.DrawListFull => return error.DrawListFull,
                };
            }
        }
    }
    return skipped;
}

/// Draws `paragraph` scaled by `zoom` about its own origin at (`x_64`, `top_64`): the diagram
/// pan/zoom mode (M8, ADR-087). Positions inside the paragraph and the glyph sizes scale together;
/// a zoom of 1 takes the ordinary path unchanged.
pub fn drawParagraphScaled(target: Target, paragraph: lines.Paragraph, x_64: i32, top_64: i32, colors: []const draw_list.Rgba8, marked: Marked, zoom: f32) Error!u32 {
    if (zoom == 1) return drawParagraph(target, paragraph, x_64, top_64, colors, marked);
    assert(target.epoch >= 1);
    assert(target.viewport_height_px >= 0);
    assert(zoom > 0 and std.math.isFinite(zoom));
    if (paragraph.lines.len == 0) return 0;
    var skipped: u32 = 0;
    for (paragraph.lines) |line| {
        const baseline_local_64 = scale64(line.baseline_64, zoom);
        const baseline_px = roundDiv64(top_64 + baseline_local_64);
        const margin_px = ceilDiv64(scale64(line.height_64, zoom));
        if (baseline_px + margin_px <= 0 or baseline_px - margin_px >= target.viewport_height_px) continue;
        const lo_64: i64 = (@as(i64, target.x_min_px) - margin_px) * 64 - x_64;
        const hi_64: i64 = (@as(i64, target.x_max_px) + margin_px) * 64 - x_64;
        for (paragraph.runs[line.run_start..line.run_end]) |run| {
            assert(run.tag < colors.len);
            const run_x: i64 = scale64(run.x_64, zoom);
            if (run_x + @as(i64, scale64(run.width_64, zoom)) < lo_64 or run_x > hi_64) continue;
            const color: draw_list.Rgba8 = if (run.color) |c| .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a } else colors[run.tag];
            const box_top_64 = top_64 + scale64(run.snap_top_64, zoom);
            const snap_64 = roundDiv64(box_top_64) * 64 - box_top_64;
            assert(snap_64 > -32 and snap_64 <= 32);
            const font: Font = .{ .face = run.face, .size_64 = scaledFontSize(run.size_64, zoom), .fallback = run.fallback };
            for (paragraph.glyphs[run.glyph_start..run.glyph_end]) |placed| {
                if (placed.id == lines.Glyph.hidden) continue;
                const placed_x = scale64(placed.x_64, zoom);
                if (placed_x < lo_64 or placed_x > hi_64) continue;
                const marked_glyph = marked.matches.len > 0 and layout.search.covers(marked.matches, placed.cluster);
                const glyph_color = if (placed.cluster == marked.caret_cluster) marked.caret_color else if (marked_glyph) marked.color else color;
                drawGlyph(target, font, placed.id, x_64 + placed_x, roundDiv64(top_64 + baseline_local_64 + scale64(placed.y_64, zoom) + snap_64), glyph_color) catch |err| switch (err) {
                    error.AtlasFull => skipped += 1,
                    error.DrawListFull => return error.DrawListFull,
                };
            }
        }
    }
    return skipped;
}

/// A 1/64 px distance scaled by `zoom`, rounded; clamped to the i32 range.
fn scale64(value_64: i32, zoom: f32) i32 {
    const scaled = @round(@as(f64, @floatFromInt(value_64)) * @as(f64, zoom));
    return @intFromFloat(std.math.clamp(scaled, @as(f64, std.math.minInt(i32)), @as(f64, std.math.maxInt(i32))));
}

/// A glyph size scaled by `zoom`, kept within what FreeType/the cache accept.
fn scaledFontSize(size_64: u32, zoom: f32) u32 {
    const scaled = @round(@as(f64, @floatFromInt(size_64)) * @as(f64, zoom));
    return @intFromFloat(std.math.clamp(scaled, 64, @as(f64, std.math.maxInt(u16))));
}

/// The glyphs of a run whose pen x may fall in [lo_64, hi_64]. A left-to-right run's pens
/// increase, so two binary searches bound it; any other run (RTL, marks) is scanned whole and
/// the caller filters each glyph.
fn visibleRange(glyphs: []const lines.Glyph, lo_64: i64, hi_64: i64) struct { start: usize, end: usize } {
    if (glyphs.len < 32 or glyphs[0].x_64 > glyphs[glyphs.len - 1].x_64) return .{ .start = 0, .end = glyphs.len };
    var start: usize = 0;
    var end: usize = glyphs.len;
    var low: usize = 0;
    var high: usize = glyphs.len;
    while (low < high) { // the first pen ≥ lo
        const mid = low + (high - low) / 2;
        if (glyphs[mid].x_64 < lo_64) low = mid + 1 else high = mid;
    }
    start = low;
    high = glyphs.len;
    while (low < high) { // the first pen > hi
        const mid = low + (high - low) / 2;
        if (glyphs[mid].x_64 <= hi_64) low = mid + 1 else high = mid;
    }
    end = low;
    assert(start <= end and end <= glyphs.len);
    return .{ .start = start, .end = end };
}

/// The face and size a glyph is drawn in (a run's; hint labels' letters).
pub const Font = struct {
    face: @FieldType(lines.Run, "face"),
    size_64: u32,
    fallback: bool,
};

/// Draws glyph `id` of `font` with its pen at `pen_x_64` (the target's 1/64 px, snapped to the
/// target's bins here) on the baseline `baseline_px`.
pub fn drawGlyph(target: Target, font: Font, id: u32, pen_x_64: i32, baseline_px: i32, color: draw_list.Rgba8) (text.Atlas.InsertError || Error)!void {
    // A fallback face isn't subpixel-positioned in Chrome, and Skia rounds such a glyph's origin to a
    // whole pixel (ADR-033).
    const bin_64: i32 = if (target.subpixel and !font.fallback) 16 else 64;
    const snapped_64 = @divFloor(pen_x_64 + @divFloor(bin_64, 2), bin_64) * bin_64;
    const bin: text.ft.Bin = @intCast(@mod(snapped_64, 64) >> 4);
    assert(target.subpixel or bin == 0);
    const glyph = try target.glyphs.get(target.faces, .{
        .face = font.face,
        .glyph = id,
        .size_64 = font.size_64,
        .bin = bin,
    }, target.epoch, target.raster) orelse return;
    const bitmap = glyph.placed;
    if (bitmap.width == 0 or bitmap.height == 0) return;
    const left_px = @divFloor(snapped_64, 64) + bitmap.left;
    const top_px = baseline_px - bitmap.top;
    try target.list.push(.{
        .x_px = @floatFromInt(left_px),
        .y_px = @floatFromInt(top_px),
        .width_px = @floatFromInt(bitmap.width),
        .height_px = @floatFromInt(bitmap.height),
        .texel_x = bitmap.x,
        .texel_y = bitmap.y,
        .texel_width = bitmap.width,
        .texel_height = bitmap.height,
        .color = color,
        .kind = switch (glyph.page) {
            .mask => .mask_glyph,
            .color => .color_glyph,
        },
    });
}

pub fn roundDiv64(value_64: i32) i32 {
    return @divFloor(value_64 + 32, 64);
}

fn ceilDiv64(value_64: i32) i32 {
    return @divFloor(value_64 + 63, 64);
}

test roundDiv64 {
    try std.testing.expectEqual(@as(i32, 18), roundDiv64(18 * 64));
    try std.testing.expectEqual(@as(i32, 19), roundDiv64(18 * 64 + 32));
    try std.testing.expectEqual(@as(i32, -1), roundDiv64(-64));
    try std.testing.expectEqual(@as(i32, 2), ceilDiv64(65));
}
