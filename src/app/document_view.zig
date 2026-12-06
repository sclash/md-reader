//! One open document and what it takes to draw it (M2: one window). The control plane's side of
//! rendering: it owns the text system, the document's IR and its layout, decides when to lay out
//! again (width or scale changed) and asks the data plane (`md`, `layout`, `render.block_draw`) to
//! do the work. M3 moves parsing to workers; M4 splits this into `Doc` and `View` (DESIGN §9).
const std = @import("std");
const limits = @import("limits");
const core = @import("core");
const fonts = @import("fonts");
const md = @import("md");
const text = @import("text");
const layout = @import("layout");
const render = @import("render");
const style = @import("style");
const platform = @import("platform");

const gpu = platform.gpu;
const assert = std.debug.assert;
const log = std.log.scoped(.view);

/// The text pipeline's long-lived state (DESIGN §5), created once at startup. It must not move
/// after `init`: the face table points at the font set.
pub const TextSystem = struct {
    set: fonts.FontSet,
    memo: text.FaceMemo,
    faces: text.FaceTable,
    shaper: text.hb.Shaper,
    shapes: text.ShapeCache,
    advances: text.AdvanceCache,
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
        system.advances = text.AdvanceCache.init(.{}) catch return error.ArenaReserve;
        errdefer system.advances.deinit();
        system.glyphs = text.GlyphCache.init() catch return error.ArenaReserve;
    }

    pub fn deinit(system: *TextSystem) void {
        system.glyphs.deinit();
        system.advances.deinit();
        system.shapes.deinit();
        system.shaper.deinit();
        system.faces.deinit();
        system.memo.deinit();
        system.set.deinit();
        system.* = undefined;
    }

    pub fn pipeline(system: *TextSystem) text.lines.Pipeline {
        return .{ .set = &system.set, .memo = &system.memo, .faces = &system.faces, .shaper = &system.shaper, .cache = &system.shapes, .advances = &system.advances };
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
            view.document.arena.usedBytes() + view.ir_arena.usedBytes() + view.strings.usedBytes() + view.parse_arena.usedBytes();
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
    /// The draw list ran out of quads (`limits.draw_instances_max`) or of clip segments
    /// (`limits.draw_segments_max`): the rest of the frame is not drawn.
    instances_full: bool = false,
    segments_full: bool = false,

    pub fn any(shortfall: Shortfall) bool {
        return shortfall.glyphs_skipped > 0 or shortfall.instances_full or shortfall.segments_full;
    }
};

const dirty_rects_max = limits.atlas_dirty_rects_max;

pub const DocumentView = struct {
    /// cmark's tree for one parse; reset once the bridge has copied it into the IR.
    parse_arena: core.BoundedArena,
    ir_arena: core.BoundedArena,
    strings: core.BoundedArena,
    /// Points at the arenas above: the view must not move after `init`.
    doc: md.ir.Doc,
    document: layout.Document,
    /// The window width (physical px) and scale of the current layout; 0 before the first one.
    laid_width_px: u32 = 0,
    laid_scale: f32 = 0,
    page: layout.Page = undefined,
    /// Frame number, the atlas epoch: ≥ 1 once a frame was built.
    epoch: u32 = 0,
    dirty_atlas: [2][dirty_rects_max]text.atlas.Rect = undefined,
    dirty_gpu: [2][dirty_rects_max]gpu.Rect = undefined,

    pub const InitError = core.BoundedArena.InitError || error{ ArenaCapacity, DocumentTooComplex, OutOfMemory };

    /// Parses `source` (which must outlive the view) into the IR and reserves its layout, in place.
    pub fn init(view: *DocumentView, io: std.Io, source: []const u8) InitError!void {
        view.* = .{ .parse_arena = undefined, .ir_arena = undefined, .strings = undefined, .doc = undefined, .document = undefined };
        view.parse_arena = try .init(limits.parse_arena_bytes);
        errdefer view.parse_arena.deinit();
        view.ir_arena = try .init(limits.ir_arena_bytes);
        errdefer view.ir_arena.deinit();
        view.strings = try .init(limits.ir_strings_bytes);
        errdefer view.strings.deinit();
        // Idempotent; cmark's registry isn't thread-safe, and this is the only parsing thread until
        // M3's workers (which must register before they start).
        md.cmark.registerExtensions();
        const tree = try md.cmark.parse(io, &view.parse_arena, source);
        view.doc = try md.bridge.build(&view.ir_arena, &view.strings, source, tree);
        errdefer view.doc.deinit();
        // The IR copied what it needs: cmark's tree goes, and its pages go back to the OS.
        view.parse_arena.reset(0);
        view.document = try .init(&view.doc);
    }

    pub fn deinit(view: *DocumentView) void {
        view.document.deinit();
        view.doc.deinit();
        view.strings.deinit();
        view.ir_arena.deinit();
        view.parse_arena.deinit();
        view.* = undefined;
    }

    pub const LayoutError = error{ ShapeFailed, TooManyGlyphs };

    /// Lays the document out again if the window width or the scale changed. Returns the height of
    /// the page (the laid-out blocks and the wrapper's padding), in physical px. A document taller
    /// than `limits.layout_height_px_max` at this width is laid out up to there and the rest is left
    /// out, with a warning (a limit is never silent); the view still draws what fits.
    pub fn ensureLayout(view: *DocumentView, system: *TextSystem, width_px: u32, scale: f32) LayoutError!u32 {
        assert(scale >= limits.display_scale_min and scale <= limits.display_scale_max);
        if (width_px != view.laid_width_px or scale != view.laid_scale) {
            view.page = .init(width_px, scale);
            view.document.layout(&view.doc, system.pipeline(), view.page.content_width_64, scale) catch |err| switch (err) {
                error.DocumentTooTall => log.warn("the document is taller than {d} px at {d} px wide: the last {d} of its {d} top-level blocks are left out", .{
                    limits.layout_height_px_max,                                     width_px,
                    layout.Document.topLevelCount(&view.doc) - view.document.laid_count, layout.Document.topLevelCount(&view.doc),
                }),
                error.ShapeFailed, error.TooManyGlyphs => |other| return other,
            };
            if (view.document.too_wide_count > 0) log.warn("{d} tables or code blocks are wider than {d} px: they are cut at that width", .{
                view.document.too_wide_count, limits.layout_height_px_max,
            });
            view.laid_width_px = width_px;
            view.laid_scale = scale;
        }
        assert(view.document.height_64 <= @as(i64, limits.layout_height_px_max) * 64);
        const page_64: i64 = 2 * @as(i64, view.page.padding_64) + view.document.height_64;
        return @intCast(@divFloor(page_64 + 63, 64));
    }

    /// Builds the frame's draw list and collects the atlas rectangles it rasterised. Nothing
    /// allocates (the list and every buffer exist already). Glyphs that don't fit are reported in
    /// `shortfall` and drawn as nothing; the rest of the frame is still drawn.
    pub fn buildFrame(view: *DocumentView, system: *TextSystem, list: *render.DrawList, viewport: Viewport, shortfall: *Shortfall) gpu.Frame {
        view.drawVisible(system, list, viewport, shortfall);
        const canvas = style.theme.tokens(viewport.scheme).bg_default;
        return .{
            .instances = list.items(),
            .segments = list.finish(),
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
        const target: render.text_draw.Target = .{
            .list = list,
            .glyphs = &system.glyphs,
            .faces = &system.faces,
            .epoch = view.epoch,
            // Chrome positions glyphs on whole pixels at ≤ 1× (ADR-022); DESIGN §5 keeps one bin at ≥ 2×.
            .subpixel = viewport.scale > 1 and viewport.scale < 2,
            .viewport_height_px = @intCast(viewport.size.height_px),
        };
        const colors = paletteOf(viewport.scheme);
        const origin_y_64 = view.page.padding_64 - viewport.scroll_px * 64;
        shortfall.glyphs_skipped = render.block_draw.drawDocument(target, &view.document, view.page.content_x_64, origin_y_64, &colors) catch blk: {
            shortfall.segments_full = list.segments_dropped > 0;
            shortfall.instances_full = !shortfall.segments_full;
            break :blk 0;
        };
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

/// The theme's colour for every layout paint, as the draw list stores colours.
fn paletteOf(scheme: style.theme.Scheme) [style.theme.paint_count]render.draw_list.Rgba8 {
    var colors: [style.theme.paint_count]render.draw_list.Rgba8 = undefined;
    for (style.theme.palette(scheme), &colors) |from, *to| to.* = .{ .r = from.r, .g = from.g, .b = from.b, .a = from.a };
    return colors;
}

test "the page height covers the laid-out blocks and the wrapper's padding" {
    var system: TextSystem = undefined;
    try system.init();
    defer system.deinit();
    var view: DocumentView = undefined;
    try view.init(std.testing.io, "one\n\ntwo\n\nthree");
    defer view.deinit();
    // Three 24 px paragraphs with 16 px between them, 45 px of padding above and below.
    try std.testing.expectEqual(@as(u32, 45 + 3 * 24 + 2 * 16 + 45), try view.ensureLayout(&system, 900, 1));
    try std.testing.expectEqual(@as(u32, 3), view.document.laid_count);
    // At 1.25× (56.25 px padding, 30 px lines, 20 px gaps): 112.5 + 130 = 242.5 → 243.
    try std.testing.expectEqual(@as(u32, 243), try view.ensureLayout(&system, 1125, 1.25));
}
