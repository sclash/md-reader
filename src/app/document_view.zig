//! One open document and what it takes to draw it (M1: one window, plain-text paragraphs).
//! The control plane's side of rendering: it owns the text system and the laid-out document,
//! decides when to lay out again (width or scale changed) and asks the data plane
//! (`layout.plain`, `render.text_draw`) to do the work. M2 replaces the plain document with the
//! IR; M4 splits this into `Doc` and `View` (DESIGN §9).
const std = @import("std");
const limits = @import("limits");
const fonts = @import("fonts");
const text = @import("text");
const layout = @import("layout");
const render = @import("render");
const style = @import("style");
const platform = @import("platform");

const gpu = platform.gpu;
const assert = std.debug.assert;
const log = std.log.scoped(.view);

/// GitHub's body text: 16 px at line-height 1.5, 16 px between paragraphs. M1 margins: 32 px.
const body_css_px = 16;
const line_height_css_px = 24;
const paragraph_gap_css_px = 16;
pub const margin_css_px = 32;

/// The text pipeline's long-lived state (DESIGN §5), created once at startup. It must not move
/// after `init`: the face table points at the font set.
pub const TextSystem = struct {
    set: fonts.FontSet,
    memo: text.FaceMemo,
    faces: text.FaceTable,
    shaper: text.hb.Shaper,
    shapes: text.ShapeCache,
    glyphs: text.GlyphCache,

    pub const InitError = fonts.Error || text.FaceTable.Error || text.hb.Error || error{ArenaReserve};

    pub fn init(system: *TextSystem) InitError!void {
        text.unibreak.init();
        try system.set.init();
        errdefer system.set.deinit();
        system.memo = text.FaceMemo.init() catch return error.ArenaReserve;
        errdefer system.memo.deinit();
        try system.faces.init(&system.set);
        errdefer system.faces.deinit();
        system.shaper = try .init();
        errdefer system.shaper.deinit();
        system.shapes = text.ShapeCache.init(.{}) catch return error.ArenaReserve;
        errdefer system.shapes.deinit();
        system.glyphs = text.GlyphCache.init() catch return error.ArenaReserve;
    }

    pub fn deinit(system: *TextSystem) void {
        system.glyphs.deinit();
        system.shapes.deinit();
        system.shaper.deinit();
        system.faces.deinit();
        system.memo.deinit();
        system.set.deinit();
        system.* = undefined;
    }

    pub fn pipeline(system: *TextSystem) text.lines.Pipeline {
        return .{ .set = &system.set, .memo = &system.memo, .faces = &system.faces, .shaper = &system.shaper, .cache = &system.shapes };
    }
};

/// What frame building could allocate without a Zig allocator: bumps of the arenas it can reach,
/// and fallback faces opened (HarfBuzz and FreeType map and malloc). `Session.buildFrame` asserts
/// it doesn't change, next to the counting allocator (which sees only the app's own allocators).
/// FreeType's mallocs while rasterising a new glyph are ADR-005's flagged exception.
pub const Footprint = struct {
    arena_bytes: usize,
    faces_opened: u32,

    pub fn of(system: *const TextSystem, view: *const DocumentView) Footprint {
        var arena_bytes = system.memo.arena.usedBytes() + system.shapes.arena.usedBytes() + system.glyphs.arena.usedBytes() +
            view.document.arena.usedBytes();
        for (&system.glyphs.pages) |*page| arena_bytes += page.arena.usedBytes();
        return .{ .arena_bytes = arena_bytes, .faces_opened = system.faces.openedCount() };
    }
};

/// Where a frame goes and how it looks.
pub const Viewport = struct {
    size: platform.sdl.SizePx,
    scale: f32,
    scheme: style.theme.Scheme,
    scroll_px: i32,
};

/// What the last frame could not draw, for the caller to report (limits are never silent).
pub const Shortfall = struct {
    /// Glyphs left out because an atlas page was full of this frame's glyphs.
    glyphs_skipped: u32 = 0,
    draw_list_full: bool = false,
};

const dirty_rects_max = limits.glyph_atlas_px / 4;

pub const DocumentView = struct {
    document: layout.plain.Document,
    /// The width (physical px) and scale of the current layout; 0 before the first one.
    laid_width_px: u32 = 0,
    laid_scale: f32 = 0,
    /// Frame number, the atlas epoch: ≥ 1 once a frame was built.
    epoch: u32 = 0,
    dirty_atlas: [2][dirty_rects_max]text.atlas.Rect = undefined,
    dirty_gpu: [2][dirty_rects_max]gpu.Rect = undefined,

    pub fn init(source: []const u8) layout.plain.Document.InitError!DocumentView {
        return .{ .document = try .init(source) };
    }

    pub fn deinit(view: *DocumentView) void {
        view.document.deinit();
        view.* = undefined;
    }

    pub const LayoutError = error{ ShapeFailed, TooManyGlyphs };

    /// Lays the document out again if the content width or the scale changed. Returns the
    /// height of what was laid out, including both margins, in physical px. A document taller than
    /// `limits.layout_height_px_max` at this width is laid out up to there and the rest is left
    /// out, with a warning (a limit is never silent); the view still draws what fits.
    pub fn ensureLayout(view: *DocumentView, system: *TextSystem, width_px: u32, scale: f32) LayoutError!u32 {
        assert(scale >= limits.display_scale_min and scale <= limits.display_scale_max);
        if (width_px != view.laid_width_px or scale != view.laid_scale) {
            const margin_px = marginPx(scale);
            // At least one pixel of text width, however narrow the window.
            const content_px = @max(@as(i64, width_px) - 2 * @as(i64, margin_px), 1);
            view.document.layout(system.pipeline(), @intCast(content_px * 64), bodyStyle(system, scale)) catch |err| switch (err) {
                error.DocumentTooTall => log.warn("the document is taller than {d} px at {d} px wide: the last {d} of its {d} paragraphs are left out", .{
                    limits.layout_height_px_max,           width_px,
                    view.document.paragraphCount() - view.document.laidCount(), view.document.paragraphCount(),
                }),
                error.ParagraphTooTall => unreachable, // `Document.layout` maps it to DocumentTooTall.
                error.ShapeFailed, error.TooManyGlyphs => |other| return other,
            };
            view.laid_width_px = width_px;
            view.laid_scale = scale;
        }
        assert(view.document.height_64 <= @as(i64, limits.layout_height_px_max) * 64);
        return 2 * marginPx(view.laid_scale) + @as(u32, @intCast(@divFloor(view.document.height_64 + 63, 64)));
    }

    /// GitHub's body text at `scale` (physical px), as every paragraph is laid out in M1.
    pub fn bodyStyle(system: *TextSystem, scale: f32) layout.plain.Style {
        assert(scale > 0);
        const size_64 = to64(body_css_px, scale);
        const line_height_64: i32 = @intCast(to64(line_height_css_px, scale));
        const body_font = system.faces.font(fonts.FontSet.primaryId(.body, .regular));
        return .{
            .size_64 = size_64,
            .line_height_64 = line_height_64,
            .gap_64 = @intCast(to64(paragraph_gap_css_px, scale)),
            .strut = .init(body_font, size_64, line_height_64),
            .positioning = .forScale(scale),
        };
    }

    /// Builds the frame's draw list and collects the atlas rectangles it rasterised. Nothing
    /// allocates (the list and every buffer exist already). Glyphs that don't fit are reported in
    /// `shortfall` and drawn as nothing; the rest of the frame is still drawn.
    pub fn buildFrame(view: *DocumentView, system: *TextSystem, list: *render.DrawList, viewport: Viewport, shortfall: *Shortfall) gpu.Frame {
        view.drawVisible(system, list, viewport, shortfall);
        const canvas = style.theme.tokens(viewport.scheme).bg_default;
        return .{
            .instances = list.items(),
            .pages = .{ view.takeDirty(system, .mask), view.takeDirty(system, .color) },
            .clear_srgba = .{ canvas.r, canvas.g, canvas.b, canvas.a },
        };
    }

    /// Rasterises the glyphs a frame at `viewport` needs, without taking the atlas's dirty
    /// rectangles: the next `buildFrame` uploads them. The startup worker runs it so the first
    /// frame finds its glyphs (and each face's auto-hinter set up) already.
    pub fn warmGlyphs(view: *DocumentView, system: *TextSystem, list: *render.DrawList, viewport: Viewport) void {
        var shortfall: Shortfall = .{};
        view.drawVisible(system, list, viewport, &shortfall);
        list.reset();
    }

    fn drawVisible(view: *DocumentView, system: *TextSystem, list: *render.DrawList, viewport: Viewport, shortfall: *Shortfall) void {
        assert(viewport.scale == view.laid_scale); // ensureLayout first.
        view.epoch += 1;
        list.reset();
        shortfall.* = .{};
        const margin_px: i32 = @intCast(marginPx(viewport.scale));
        const target: render.text_draw.Target = .{
            .list = list,
            .glyphs = &system.glyphs,
            .faces = &system.faces,
            .epoch = view.epoch,
            // Chrome positions glyphs on whole pixels at ≤ 1× (ADR-022); DESIGN §5 keeps one bin at ≥ 2×.
            .subpixel = viewport.scale > 1 and viewport.scale < 2,
            .viewport_height_px = @intCast(viewport.size.height_px),
        };
        const ink = style.theme.tokens(viewport.scheme).fg_default;
        const color: render.draw_list.Rgba8 = .{ .r = ink.r, .g = ink.g, .b = ink.b, .a = ink.a };
        for (0..view.document.laidCount()) |index| {
            const paragraph, const top_64 = view.document.paragraph(index);
            const top_px = margin_px + @divFloor(top_64, 64) - viewport.scroll_px;
            if (top_px >= target.viewport_height_px) break;
            if (top_px + @divFloor(paragraph.height_64 + 63, 64) <= 0) continue;
            shortfall.glyphs_skipped += render.text_draw.drawParagraph(target, paragraph, margin_px, top_px, color) catch {
                shortfall.draw_list_full = true;
                break;
            };
        }
    }

    fn takeDirty(view: *DocumentView, system: *TextSystem, which: text.glyph_cache.Page) gpu.Page {
        const page = system.glyphs.page(which);
        const index = @intFromEnum(which);
        const rects = page.takeDirty(&view.dirty_atlas[index]);
        for (rects, view.dirty_gpu[index][0..rects.len]) |from, *to| {
            to.* = .{ .x = from.x, .y = from.y, .width = from.width, .height = from.height };
        }
        return .{
            .pixels = page.pixels,
            .side_px = page.side_px,
            .bytes_per_pixel = page.bytes_per_pixel,
            .dirty = view.dirty_gpu[index][0..rects.len],
        };
    }
};

pub fn marginPx(scale: f32) u32 {
    return @intFromFloat(@round(margin_css_px * scale));
}

/// CSS px at `scale` in physical 1/64 px.
fn to64(css_px: comptime_int, scale: f32) u32 {
    return @intFromFloat(@round(@as(f32, css_px) * scale * 64));
}

test "a document taller than the layout limit keeps the paragraphs that fit" {
    var system: TextSystem = undefined;
    try system.init();
    defer system.deinit();
    var view: DocumentView = try .init("one\n\ntwo\n\nthree");
    defer view.deinit();
    var tall = DocumentView.bodyStyle(&system, 1);
    // Line boxes of 40 % of the limit: two paragraphs fit, the third would pass it.
    tall.strut.line_height_64 = @intCast(@as(i64, limits.layout_height_px_max) * 64 * 2 / 5);
    tall.gap_64 = 0;
    try std.testing.expectError(error.DocumentTooTall, view.document.layout(system.pipeline(), 900 * 64, tall));
    try std.testing.expectEqual(@as(usize, 2), view.document.laidCount());
    try std.testing.expectEqual(2 * tall.strut.line_height_64, view.document.height_64);
    // A normal layout lays out all three again.
    try view.document.layout(system.pipeline(), 900 * 64, DocumentView.bodyStyle(&system, 1));
    try std.testing.expectEqual(@as(usize, 3), view.document.laidCount());
}

test to64 {
    try std.testing.expectEqual(@as(u32, 1024), to64(16, 1));
    try std.testing.expectEqual(@as(u32, 1280), to64(16, 1.25));
    try std.testing.expectEqual(@as(u32, 3072), to64(24, 2));
    try std.testing.expectEqual(@as(u32, 40), marginPx(1.25));
}
