//! A laid-out document → quads (DESIGN §7): the top-level blocks in view, found by binary search on
//! their prefix-summed tops (§6), each drawn as its rects (backgrounds, borders, rules) and then its
//! text. Pure data plane: colours come in as a palette indexed by `style.theme.Paint`, so a theme
//! switch redraws without laying out again. Nothing allocates.
//!
//! Rects are snapped as Chrome paints boxes (`ToPixelSnappedRect`): each edge rounds to the
//! nearest pixel, so a 1.25 px rule at y = 736.125 covers row 736 only, and adjacent boxes never
//! overlap or leave a gap. A circle bullet's ring is stroked centred on its snapped rect's edge
//! (Skia's hairline), and a task checkbox is painted as Chrome's native theme paints it (M2 task
//! 5c, `drawCheckbox`). A code block's text is drawn inside its clip (`snapClip`, a draw segment);
//! an alert's octicon from the mask atlas (`drawIcon`). Search matches (`Highlights`) are painted
//! under their text, in the text's clip, and their glyphs recoloured (M4 task 2b). A scroll
//! container scrolled sideways (`Scrolls`, M4 task 3b) draws its clipped rects and text moved left
//! by its offset, and an overlay thumb over its bottom edge (`drawThumb`).
const std = @import("std");
const text = @import("text");
const layout = @import("layout");
const style = @import("style");
const draw_list = @import("draw_list.zig");
const text_draw = @import("text_draw.zig");

const assert = std.debug.assert;
const roundDiv64 = text_draw.roundDiv64;

pub const Error = draw_list.DrawList.Error;

const Snapped = struct { x0: i32, y0: i32, x1: i32, y1: i32 };

/// Search matches to paint (DESIGN §9, §17: Chrome's find colours). `matches` are sorted by text,
/// then start (`layout.search.findAll`); `current` is the one `n` reached, painted apart.
pub const Highlights = struct {
    matches: []const layout.search.Match = &.{},
    current: ?layout.search.Match = null,
    match: draw_list.Rgba8 = .{ .r = 0, .g = 0, .b = 0 },
    current_fill: draw_list.Rgba8 = .{ .r = 0, .g = 0, .b = 0 },
    text: draw_list.Rgba8 = .{ .r = 0, .g = 0, .b = 0 },
    /// Caret mode's cursor (DESIGN §17 `caret_look`: Vim's block, Neovim's `Cursor guifg=bg
    /// guibg=fg`): its cell filled in the text colour, its glyphs in the canvas colour.
    caret: ?Caret = null,
    /// Visual mode's selection (§17 `caret_look`: Neovim's `Visual` grey): a rect per line under
    /// the selected text, which keeps its colour. Over search matches, as Vim draws it.
    selection: ?Selection = null,
};

pub const Selection = struct { range: layout.selection.Range, fill: draw_list.Rgba8 };

/// The cursor on text `text`: its cell (`layout.caret.cell`) and the cluster its glyphs share.
pub const Caret = struct { text: u32, cell: layout.caret.Cell, cluster: u32 };

/// The scroll containers scrolled sideways, or focused by h-scroll mode (DESIGN §9, §17): each
/// draws its content moved by its offset and the overlay thumb in `thumb`.
pub const Scrolls = struct {
    entries: []const layout.document.ClipScroll = &.{},
    thumb: draw_list.Rgba8 = .{ .r = 0, .g = 0, .b = 0 },
};

/// A diagram zoomed or panned by pan/zoom mode (M8, ADR-087): all primitives tagged with
/// `diagram` draw scaled by `zoom` about the diagram's top-left and moved by `offset_*_64`
/// inside its viewport clip. `diagram = no_diagram` or an identity zoom/offset draws normally.
pub const Pan = struct {
    diagram: u32 = layout.document.no_diagram,
    zoom: f32 = 1,
    offset_x_64: i32 = 0,
    offset_y_64: i32 = 0,
};

/// The image textures of this frame (M5 task 1c), indexed by `ir.Doc.images` index. Null: that
/// image has no texture yet and its placeholder (if any) stays. The slot indexes
/// `gpu.Frame.images`.
pub const Images = struct {
    slots: []const ?u16 = &.{},
};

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
        try target.list.rect(x_px, y_px, side_px, side_px, colors[@backingInt(layout.document.Paint.control_fill)], .{
            .radius_px = 2.5 * zoom,
            .border_px = zoom,
            .border_color = colors[@backingInt(layout.document.Paint.control_border)],
        });
        return 0;
    }
    try target.list.rect(x_px, y_px, side_px, side_px, colors[@backingInt(layout.document.Paint.control_accent)], .{ .radius_px = 2 * zoom });
    const left_px = @floor(x_px);
    const top_px = @floor(y_px);
    const placed = target.glyphs.getShape(target.faces, .{
        .shape = .check,
        .size_64 = @intFromFloat(@round(side_px * 64)),
        .x_64 = @intFromFloat(@round((x_px - left_px) * 64)),
        .y_64 = @intFromFloat(@round((y_px - top_px) * 64)),
    }, target.epoch, target.raster) catch |err| switch (err) {
        error.AtlasFull => return 1,
    } orelse return 0; // Left for a later frame: the budget counts it.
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
        .color = colors[@backingInt(layout.document.Paint.control_check)],
        .kind = .mask_glyph,
    });
    return 0;
}

/// An alert's octicon as Blink paints an SVG root: the view box mapped onto the pixel-snapped
/// border box (`SVGRootPainter`; `xMidYMid meet` centres a square in it), filled from the mask
/// atlas (`text.shapes`, ADR-028). Returns 1 when a full atlas page left it out.
fn drawIcon(target: text_draw.Target, box: Snapped, icon: text.octicons.Icon, color: draw_list.Rgba8) Error!u32 {
    const width = box.x1 - box.x0;
    const height = box.y1 - box.y0;
    const side = @min(width, height);
    if (side <= 0) return 0;
    const placed = target.glyphs.getShape(target.faces, .{
        .shape = .octicon(icon),
        .size_64 = @intCast(side * 64),
    }, target.epoch, target.raster) catch |err| switch (err) {
        error.AtlasFull => return 1,
    } orelse return 0; // Left for a later frame: the budget counts it.
    if (placed.width == 0) return 0;
    try target.list.push(.{
        .x_px = @floatFromInt(box.x0 + @divFloor(width - side, 2)),
        .y_px = @floatFromInt(box.y0 + @divFloor(height - side, 2)),
        .width_px = @floatFromInt(placed.width),
        .height_px = @floatFromInt(placed.height),
        .texel_x = placed.x,
        .texel_y = placed.y,
        .texel_width = placed.width,
        .texel_height = placed.height,
        .color = color,
        .kind = .mask_glyph,
    });
    return 0;
}

/// A diagram primitive's physical 1/64 px position scaled by `zoom` about the diagram's top-left
/// `base_64`, then moved left/up by `offset_64`. Rounded once as the renderer lays out.
fn mapDiagram(value_64: i32, base_64: i32, zoom: f32, offset_64: i32) i32 {
    assert(zoom > 0 and std.math.isFinite(zoom));
    const delta = @as(f64, @floatFromInt(value_64)) - @as(f64, @floatFromInt(base_64));
    const mapped = @as(f64, @floatFromInt(base_64)) + @round(delta * @as(f64, zoom)) - @as(f64, @floatFromInt(offset_64));
    return @intFromFloat(std.math.clamp(mapped, @as(f64, std.math.minInt(i32)), @as(f64, std.math.maxInt(i32))));
}

/// A 1/64 px length scaled by `zoom`, rounded as `mapDiagram` rounds (non-negative, as box sizes).
fn scaleLength(value_64: i32, zoom: f32) i32 {
    assert(zoom > 0 and std.math.isFinite(zoom));
    const scaled = @round(@as(f64, @floatFromInt(value_64)) * @as(f64, zoom));
    return @intFromFloat(std.math.clamp(scaled, 0, @as(f64, std.math.maxInt(i32))));
}

const testing = std.testing;

test "diagram mapping scales about the diagram's top-left and moves by the pan offset" {
    // 100 px origin; a point 50 px right of it at 1.1× is 55 px right; 10 px of pan moves it left.
    try testing.expectEqual(@as(i32, 145 * 64), mapDiagram(150 * 64, 100 * 64, 1.1, 10 * 64));
    // Without a pan or zoom it is the identity, and lengths scale the same way.
    try testing.expectEqual(@as(i32, 42 * 64), mapDiagram(42 * 64, 0, 1, 0));
    try testing.expectEqual(@as(i32, 55 * 64), scaleLength(50 * 64, 1.1));
    try testing.expectEqual(@as(i32, 0), scaleLength(0, 3));
}

/// How far a rect moves with its paint box's rounding (`Rect.snap_top_64`), as `text_draw` moves
/// a run's text: the box top rounded to a whole pixel, minus the box top.
fn snapOf(top_64: i32, rect: layout.document.Rect) i32 {
    if (rect.snap_top_64 == layout.document.Rect.no_snap) return 0;
    const box_top_64 = top_64 + rect.snap_top_64;
    const snap_64 = roundDiv64(box_top_64) * 64 - box_top_64;
    assert(snap_64 > -32 and snap_64 <= 32);
    return snap_64;
}

/// A scroll container's clip in target pixels: its padding box with each edge rounded, as Chrome
/// snaps the overflow clip (`PixelSnappedIntRect`). Its rounded corners don't clip: text never
/// reaches them (16 px of padding against a 6 px radius).
fn snapClip(clip: layout.document.Clip, origin_x_64: i32, top_64: i32) draw_list.ClipRect {
    const x0 = roundDiv64(origin_x_64 + clip.x_64);
    const y0 = roundDiv64(top_64 + clip.y_64);
    const x1 = roundDiv64(origin_x_64 + clip.x_64 + clip.width_64);
    const y1 = roundDiv64(top_64 + clip.y_64 + clip.height_64);
    assert(x1 >= x0 and y1 >= y0);
    return .{ .x_px = x0, .y_px = y0, .width_px = x1 - x0, .height_px = y1 - y0 };
}

/// One paragraph's match highlights, with its top-left at (`x_64`, `top_64`): a rect per line a
/// match touches, its edges rounded to pixels as Chrome snaps a marker's rect.
fn drawMatches(target: text_draw.Target, paragraph: text.lines.Paragraph, matches: []const layout.search.Match, x_64: i32, top_64: i32, highlights: Highlights) Error!void {
    for (matches) |match| {
        assert(match.start < match.end);
        const fill = if (highlights.current != null and std.meta.eql(highlights.current.?, match)) highlights.current_fill else highlights.match;
        try drawBytes(target, paragraph, match.start, match.end, x_64, top_64, fill);
    }
}

/// A rect per line under the paragraph's bytes `start..end` (a match, a selection), with its
/// top-left at (`x_64`, `top_64`), its edges rounded to pixels as Chrome snaps a marker's rect.
fn drawBytes(target: text_draw.Target, paragraph: text.lines.Paragraph, start: u32, end: u32, x_64: i32, top_64: i32, fill: draw_list.Rgba8) Error!void {
    var segments: layout.search.Segments = .init(paragraph, start, end);
    while (segments.next()) |segment| {
        const y0 = roundDiv64(top_64 + segment.top_64);
        const y1 = roundDiv64(top_64 + segment.bottom_64);
        if (y1 <= 0 or y0 >= target.viewport_height_px) continue;
        const x0 = roundDiv64(x_64 + segment.x0_64);
        const x1 = roundDiv64(x_64 + segment.x1_64);
        if (x1 <= x0 or y1 <= y0 or x1 < target.x_min_px or x0 > target.x_max_px) continue;
        try target.list.rect(@floatFromInt(x0), @floatFromInt(y0), @floatFromInt(x1 - x0), @floatFromInt(y1 - y0), fill, .{});
    }
}

/// The cursor's cell, with its text's top-left at (`x_64`, `top_64`), snapped as a highlight is.
fn drawCaret(target: text_draw.Target, cell: layout.caret.Cell, x_64: i32, top_64: i32, fill: draw_list.Rgba8) Error!void {
    const y0 = roundDiv64(top_64 + cell.top_64);
    const y1 = roundDiv64(top_64 + cell.bottom_64);
    const x0 = roundDiv64(x_64 + cell.x0_64);
    const x1 = @max(roundDiv64(x_64 + cell.x1_64), x0 + 1);
    if (y1 <= 0 or y0 >= target.viewport_height_px or y1 <= y0) return;
    try target.list.rect(@floatFromInt(x0), @floatFromInt(y0), @floatFromInt(x1 - x0), @floatFromInt(y1 - y0), fill, .{});
}

/// A rect's border colour: an explicit diagram class/style colour, or the palette paint.
fn borderColor(rect: layout.document.Rect, colors: []const draw_list.Rgba8) draw_list.Rgba8 {
    if (rect.border_color) |c| return .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a };
    return colors[@backingInt(rect.border_paint)];
}

/// Draws the blocks of `document` that meet the target, with the document's content box at
/// (`origin_x_64`, `origin_y_64`) in the target's physical 1/64 px (scrolling moves the origin up),
/// each scroll container's content moved left by its offset in `scrolls`, and `pan`'s diagram
/// scaled/panned inside its viewport. Returns how many glyphs a full atlas page left out.
pub fn drawDocument(target: text_draw.Target, document: *const layout.Document, origin_x_64: i32, origin_y_64: i32, colors: []const draw_list.Rgba8, highlights: Highlights, scrolls: Scrolls, pan: Pan, images: Images) Error!u32 {
    assert(target.epoch >= 1);
    // Glyphs (emoji, descenders) can spill a little past their block: a block is drawn if its box
    // is within a margin of the target, and the text pass culls line by line.
    const margin_64: i32 = 64 * 64;
    const bottom_64: i32 = target.viewport_height_px * 64 + margin_64;
    const pan_diagram: ?layout.document.Diagram = if (pan.diagram != layout.document.no_diagram and
        pan.diagram < document.counts.diagrams and (pan.zoom != 1 or pan.offset_x_64 != 0 or pan.offset_y_64 != 0))
        document.diagrams[pan.diagram]
    else
        null;
    var skipped: u32 = 0;
    var index = document.firstBelow(-origin_y_64 - margin_64);
    while (index < document.laid_count) : (index += 1) {
        const laid = document.laid[index];
        const top_64 = origin_y_64 + laid.top_64;
        if (top_64 >= bottom_64) break;
        const pan_base_x_64: i32 = if (pan_diagram) |diagram| origin_x_64 + diagram.x_64 else 0;
        const pan_base_y_64: i32 = if (pan_diagram) |diagram| top_64 + diagram.y_64 else 0;
        // A table's rects are clipped to its box: one draw segment for the run of them.
        var rect_clip: u32 = layout.document.Text.no_clip;
        var rect_dx_64: i32 = 0;
        var clip_x0: i32 = std.math.minInt(i32);
        var clip_x1: i32 = std.math.maxInt(i32);
        for (document.rects[laid.from.rects..laid.to.rects]) |rect| {
            assert(@backingInt(rect.fill) < colors.len);
            if (rect.clip != rect_clip) {
                const clip: ?draw_list.ClipRect = if (rect.clip == layout.document.Text.no_clip) null else snapClip(document.clips[rect.clip], origin_x_64, top_64);
                try target.list.setClip(clip);
                clip_x0 = if (clip) |c| c.x_px else std.math.minInt(i32);
                clip_x1 = if (clip) |c| c.x_px + c.width_px else std.math.maxInt(i32);
                rect_clip = rect.clip;
                rect_dx_64 = layout.document.ClipScroll.offsetOf(scrolls.entries, rect.clip);
            }
            const pan_rect = pan_diagram != null and rect.diagram == pan.diagram;
            var x_64 = origin_x_64 - rect_dx_64 + rect.x_64;
            var y_64 = top_64 + rect.y_64 + snapOf(top_64, rect);
            var width_64 = rect.width_64;
            var height_64 = rect.height_64;
            const item_zoom: f32 = if (pan_rect) pan.zoom else 1;
            if (pan_rect) {
                x_64 = mapDiagram(origin_x_64 + rect.x_64, pan_base_x_64, pan.zoom, pan.offset_x_64);
                y_64 = mapDiagram(top_64 + rect.y_64, pan_base_y_64, pan.zoom, pan.offset_y_64);
                width_64 = scaleLength(rect.width_64, pan.zoom);
                height_64 = scaleLength(rect.height_64, pan.zoom);
            }
            const x0 = roundDiv64(x_64);
            const y0 = roundDiv64(y_64);
            // A sub-pixel rule (0.4 pt = 0.53 px) must still paint one pixel: rounding both edges
            // independently can give x1 == x0 (or y1 == y0) and drop it entirely, which made
            // `array`'s bars and one side of a `\boxed` frame disappear at some positions.
            const x1 = @max(roundDiv64(x_64 + width_64), x0 + @as(i32, @intFromBool(width_64 > 0)));
            const y1 = @max(roundDiv64(y_64 + height_64), y0 + @as(i32, @intFromBool(height_64 > 0)));
            if (x1 <= x0 or y1 <= y0 or y1 <= 0 or y0 >= target.viewport_height_px) continue;
            if (x1 < clip_x0 -| 1 or x0 > clip_x1 +| 1) continue; // a wide table's cells out of its clip
            const fill: draw_list.Rgba8 = if (rect.fill_color) |c| .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a } else colors[@backingInt(rect.fill)];
            var fill_scaled = fill;
            fill_scaled.a = @intCast(@as(u32, fill.a) * rect.fill_alpha / 255);
            var border_scaled = borderColor(rect, colors);
            border_scaled.a = @intCast(@as(u32, border_scaled.a) * rect.border_alpha / 255);
            const radius_px: f32 = @as(f32, @floatFromInt(rect.radius_64)) / 64 * item_zoom;
            const border_px: f32 = @as(f32, @floatFromInt(rect.border_64)) / 64 * item_zoom;
            switch (rect.shape) {
                .box => try target.list.rect(@floatFromInt(x0), @floatFromInt(y0), @floatFromInt(x1 - x0), @floatFromInt(y1 - y0), fill_scaled, .{
                    .radius_px = radius_px,
                    .corners = @bitCast(rect.corners),
                    .border_px = border_px,
                    .border_color = border_scaled,
                    .rotation = rect.rotation,
                }),
                .diagram_diamond, .diagram_hexagon, .diagram_parallelogram, .diagram_parallelogram_alt, .diagram_trapezoid, .diagram_trapezoid_alt, .diagram_ellipse, .diagram_triangle, .diagram_sector => {
                    const kind: draw_list.Kind = switch (rect.shape) {
                        .diagram_diamond => .diamond,
                        .diagram_hexagon => .hexagon,
                        .diagram_parallelogram => .parallelogram,
                        .diagram_parallelogram_alt => .parallelogram_alt,
                        .diagram_trapezoid => .trapezoid,
                        .diagram_trapezoid_alt => .trapezoid_alt,
                        .diagram_ellipse => .ellipse,
                        .diagram_triangle => .triangle,
                        .diagram_sector => .sector,
                        else => unreachable,
                    };
                    const angle_units = struct {
                        fn of(radians: f32) u16 {
                            const turns = @mod(radians, 2.0 * std.math.pi) / (2.0 * std.math.pi);
                            return @intFromFloat(@round(turns * 65535.0));
                        }
                        fn sweep(radians: f32) u16 {
                            if (radians >= 2.0 * std.math.pi - 1e-5) return 65535;
                            return of(radians);
                        }
                    };
                    try target.list.push(.{
                        .x_px = @floatFromInt(x0),
                        .y_px = @floatFromInt(y0),
                        .width_px = @floatFromInt(x1 - x0),
                        .height_px = @floatFromInt(y1 - y0),
                        .texel_x = if (rect.shape == .diagram_sector) angle_units.of(rect.arc_start) else 0,
                        .texel_y = if (rect.shape == .diagram_sector) angle_units.sweep(rect.arc_sweep) else 0,
                        .color = fill_scaled,
                        .border_color = border_scaled,
                        .radius_px = radius_px,
                        .border_px = border_px,
                        .kind = kind,
                        .rotation = rect.rotation,
                    });
                },
                .ring => {
                    const half_px = border_px / 2;
                    var clear = fill_scaled;
                    clear.a = 0;
                    try target.list.rect(@as(f32, @floatFromInt(x0)) - half_px, @as(f32, @floatFromInt(y0)) - half_px, @as(f32, @floatFromInt(x1 - x0)) + 2 * half_px, @as(f32, @floatFromInt(y1 - y0)) + 2 * half_px, clear, .{
                        .radius_px = @as(f32, @floatFromInt(@max(x1 - x0, y1 - y0))),
                        .border_px = 2 * half_px,
                        .border_color = border_scaled,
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
                .icon_info, .icon_light_bulb, .icon_report, .icon_alert, .icon_stop => skipped += try drawIcon(target, .{
                    .x0 = x0,
                    .y0 = y0,
                    .x1 = x1,
                    .y1 = y1,
                }, rect.shape.octicon().?, colors[@backingInt(rect.fill)]),
            }
        }
        if (rect_clip != layout.document.Text.no_clip) try target.list.setClip(null);
        for (laid.from.texts..laid.to.texts) |text_index| {
            const t = document.texts[text_index];
            const clipped = t.clip != layout.document.Text.no_clip;
            var text_target = target;
            if (clipped) {
                const clip = snapClip(document.clips[t.clip], origin_x_64, top_64);
                try target.list.setClip(clip);
                text_target.x_min_px = clip.x_px;
                text_target.x_max_px = clip.x_px + clip.width_px;
            }
            const paragraph = document.paragraph(@intCast(text_index));
            const matches = layout.search.ofTexts(highlights.matches, @intCast(text_index), @intCast(text_index + 1));
            const pan_text = pan_diagram != null and t.diagram == pan.diagram;
            var x_64 = origin_x_64 - layout.document.ClipScroll.offsetOf(scrolls.entries, t.clip) + t.x_64;
            var y_text_64 = top_64 + t.y_64;
            var text_zoom: f32 = 1;
            if (pan_text) {
                x_64 = mapDiagram(origin_x_64 + t.x_64, pan_base_x_64, pan.zoom, pan.offset_x_64);
                y_text_64 = mapDiagram(top_64 + t.y_64, pan_base_y_64, pan.zoom, pan.offset_y_64);
                text_zoom = pan.zoom;
            }
            // Search, selection and caret marks are placed in the layout's coordinates; a scaled
            // diagram skips them (its glyphs still draw), while a pure pan at 1× keeps them.
            const interactive = text_zoom == 1;
            if (interactive) {
                try drawMatches(text_target, paragraph, matches, x_64, y_text_64, highlights);
                if (highlights.selection) |selection| if (!t.marker) {
                    if (layout.selection.bytesOf(document, selection.range, @intCast(text_index))) |bytes| {
                        try drawBytes(text_target, paragraph, bytes.start, bytes.end, x_64, y_text_64, selection.fill);
                    }
                };
            }
            var marked: text_draw.Marked = .{ .matches = if (interactive) matches else &.{}, .color = highlights.text };
            if (interactive) if (highlights.caret) |caret| if (caret.text == text_index) {
                try drawCaret(text_target, caret.cell, x_64, y_text_64, colors[@backingInt(style.theme.Paint.fg_default)]);
                marked.caret_cluster = caret.cluster;
                marked.caret_color = colors[@backingInt(style.theme.Paint.bg_default)];
            };
            skipped += try if (text_zoom == 1)
                text_draw.drawParagraph(text_target, paragraph, x_64, y_text_64, colors, marked)
            else
                text_draw.drawParagraphScaled(text_target, paragraph, x_64, y_text_64, colors, marked, text_zoom);
            if (clipped) try target.list.setClip(null);
        }
        // Decoded images (M5 task 1c) go over the block's text, so a placeholder and its label
        // that a layout still carries (the texture arrived after it) are covered by the pixels.
        for (document.fragments[laid.from.fragments..laid.to.fragments]) |fragment| {
            if (fragment.kind != .image or fragment.image >= images.slots.len) continue;
            const slot = images.slots[fragment.image] orelse continue;
            const y_64 = top_64 + fragment.y_64;
            const y0 = roundDiv64(y_64);
            const y1 = roundDiv64(y_64 + fragment.height_64);
            if (y1 <= 0 or y0 >= target.viewport_height_px or y1 <= y0) continue;
            var dx_64: i32 = 0;
            if (fragment.clip != layout.document.Text.no_clip) {
                try target.list.setClip(snapClip(document.clips[fragment.clip], origin_x_64, top_64));
                dx_64 = layout.document.ClipScroll.offsetOf(scrolls.entries, fragment.clip);
            }
            const x0 = roundDiv64(origin_x_64 - dx_64 + fragment.x_64);
            const x1 = roundDiv64(origin_x_64 - dx_64 + fragment.x_64 + fragment.width_64);
            if (x1 > x0) try target.list.image(@floatFromInt(x0), @floatFromInt(y0), @floatFromInt(x1 - x0), @floatFromInt(y1 - y0), slot);
            if (fragment.clip != layout.document.Text.no_clip) try target.list.setClip(null);
        }
        for (scrolls.entries) |scroll| {
            if (scroll.clip < laid.from.clips or scroll.clip >= laid.to.clips) continue;
            try drawThumb(target, document.clips[scroll.clip], scroll.offset_64, document.scale, origin_x_64, top_64, scrolls.thumb);
        }
    }
    return skipped;
}

/// The overlay thumb of a scroll container scrolled sideways or focused (DESIGN §17: macOS's
/// overlay scroller, `style.scrollbar`): inside its box's bottom and side edges, fully rounded, never layout space. Its length is the box's share of the scroll width
/// (at least twice its thickness); its place, the offset's share of the scroll range. Snapped to
/// pixels as a box is.
fn drawThumb(target: text_draw.Target, clip: layout.document.Clip, offset_64: i32, scale: f32, origin_x_64: i32, top_64: i32, color: draw_list.Rgba8) Error!void {
    const max_64 = clip.scrollMax64();
    assert(offset_64 >= 0 and offset_64 <= max_64);
    const thick_64: i32 = @intFromFloat(@round(style.scrollbar.thickness_css_px * scale * 64));
    const margin_64: i32 = @intFromFloat(@round(style.scrollbar.margin_css_px * scale * 64));
    const track_64 = clip.width_64 - 2 * margin_64;
    if (track_64 <= 2 * thick_64 or clip.height_64 <= thick_64 + 2 * margin_64) return; // No room: no thumb.
    const share_64: i32 = @intCast(@divTrunc(@as(i64, track_64) * clip.width_64, clip.scroll_width_64));
    const length_64 = std.math.clamp(share_64, 2 * thick_64, track_64);
    const travel_64: i64 = track_64 - length_64;
    const along_64: i32 = if (max_64 == 0) 0 else @intCast(@divTrunc(travel_64 * offset_64, max_64));
    const x0 = roundDiv64(origin_x_64 + clip.x_64 + margin_64 + along_64);
    const x1 = roundDiv64(origin_x_64 + clip.x_64 + margin_64 + along_64 + length_64);
    const y1 = roundDiv64(top_64 + clip.y_64 + clip.height_64 - margin_64);
    const y0 = y1 - roundDiv64(thick_64);
    if (y1 <= 0 or y0 >= target.viewport_height_px or x1 <= x0) return;
    const height_px: f32 = @floatFromInt(y1 - y0);
    try target.list.rect(@floatFromInt(x0), @floatFromInt(y0), @floatFromInt(x1 - x0), height_px, color, .{ .radius_px = height_px / 2 });
}
