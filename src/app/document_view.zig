//! One open document and what it takes to draw it (M2: one window). The control plane's side of
//! rendering: it owns the text system, the document's IR and its layout, decides when to lay out
//! again (width or scale changed) and asks the data plane (`md`, `layout`, `render.block_draw`) to
//! do the work. Parsing fills a back `Generation` on a worker (M3); M4 splits this into `Doc` and
//! `View` (DESIGN §9).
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

    /// Only the shown generation: a worker may be filling the back one meanwhile.
    pub fn of(system: *const TextSystem, view: *const DocumentView) Footprint {
        const shown = view.shownConst();
        var arena_bytes = system.memo.arena.usedBytes() + system.shapes.arena.usedBytes() + system.glyphs.arena.usedBytes() +
            shown.document.arena.usedBytes() + shown.ir_arena.usedBytes() + shown.strings.usedBytes() + shown.source_arena.usedBytes();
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

/// One parsed version of the document: its source bytes, its IR (zero-copy into the source) and
/// the layout arrays sized for that IR. A view has two. The front one is shown; the back one
/// belongs to a worker while a job fills it (the scheduler keeps ≤ 1 job per document), then the
/// UI thread swaps them. Each arena is reset, not unmapped, between loads: re-parsing while the
/// user types touches pages that are already there.
pub const Generation = struct {
    source_arena: core.BoundedArena,
    ir_arena: core.BoundedArena,
    strings: core.BoundedArena,
    source: []const u8 = &.{},
    /// Valid while `filled`. Point at the arenas above: the generation must not move.
    doc: md.ir.Doc = undefined,
    document: layout.Document = undefined,
    filled: bool = false,

    pub const InitError = core.BoundedArena.InitError;
    pub const LoadError = error{ DocumentOpen, DocumentRead, DocumentTooLarge } || ParseError;
    pub const ParseError = error{ ArenaCapacity, DocumentTooComplex, OutOfMemory } || layout.Document.InitError;

    /// Reserves the arenas (address space only), in place. Nothing is loaded.
    pub fn init(generation: *Generation) InitError!void {
        generation.* = .{ .source_arena = undefined, .ir_arena = undefined, .strings = undefined };
        generation.source_arena = try .init(limits.doc_bytes_max);
        errdefer generation.source_arena.deinit();
        generation.ir_arena = try .init(limits.ir_arena_bytes);
        errdefer generation.ir_arena.deinit();
        generation.strings = try .init(limits.ir_strings_bytes);
    }

    pub fn deinit(generation: *Generation) void {
        generation.clear();
        generation.strings.deinit();
        generation.ir_arena.deinit();
        generation.source_arena.deinit();
        generation.* = undefined;
    }

    /// Reads the file at `path` and parses it (a worker's job, or startup's). On error the
    /// generation is left empty. `parse_arena` is the calling thread's: cmark's tree lives there
    /// until the IR has copied what it needs.
    pub fn loadFile(generation: *Generation, io: std.Io, path: []const u8, parse_arena: *core.BoundedArena) LoadError!void {
        generation.clear();
        generation.source = try readSource(io, path, &generation.source_arena);
        try generation.parse(io, parse_arena);
    }

    /// Copies `source` and parses it (tools and tests; M3's IPC BUFFER frames).
    pub fn loadBytes(generation: *Generation, io: std.Io, source: []const u8, parse_arena: *core.BoundedArena) LoadError!void {
        generation.clear();
        if (source.len > limits.doc_bytes_max) return error.DocumentTooLarge;
        const copy = generation.source_arena.allocSlice(u8, source.len) catch return error.ArenaCapacity;
        @memcpy(copy, source);
        generation.source = copy;
        try generation.parse(io, parse_arena);
    }

    fn parse(generation: *Generation, io: std.Io, parse_arena: *core.BoundedArena) ParseError!void {
        assert(!generation.filled);
        // cmark's tree goes once the IR has copied it. Up to `parse_arena_retain_bytes` of its
        // pages stay touched for the next parse; a pathological document's go back to the OS.
        defer parse_arena.reset(@min(parse_arena.usedBytes(), limits.parse_arena_retain_bytes));
        const tree = try md.cmark.parse(io, parse_arena, generation.source);
        generation.doc = try md.bridge.build(&generation.ir_arena, &generation.strings, generation.source, tree);
        errdefer generation.doc.deinit();
        generation.document = try .init(&generation.doc);
        generation.filled = true;
    }

    /// Empties the generation, keeping the arenas' touched pages for the next load.
    fn clear(generation: *Generation) void {
        if (generation.filled) {
            generation.document.deinit();
            generation.doc.deinit();
        }
        generation.filled = false;
        generation.source = &.{};
        generation.strings.reset(generation.strings.usedBytes());
        generation.ir_arena.reset(generation.ir_arena.usedBytes());
        generation.source_arena.reset(generation.source_arena.usedBytes());
    }
};

/// The whole file, in one allocation of its exact size from `arena`. A file that grows between
/// the size check and the read is cut at the size checked (the watcher's next event reloads it);
/// one that shrinks is taken as read. Logs the OS error: the worker's result carries only its kind.
fn readSource(io: std.Io, path: []const u8, arena: *core.BoundedArena) Generation.LoadError![]const u8 {
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| {
        log.warn("cannot open {s}: {t}", .{ path, err });
        return error.DocumentOpen;
    };
    defer file.close(io);
    const size_bytes = file.length(io) catch |err| {
        log.warn("cannot read {s}: {t}", .{ path, err });
        return error.DocumentRead;
    };
    if (size_bytes > limits.doc_bytes_max) {
        log.warn("{s} is {d} bytes; the limit is {d}", .{ path, size_bytes, limits.doc_bytes_max });
        return error.DocumentTooLarge;
    }
    const buffer = arena.allocSlice(u8, @intCast(size_bytes)) catch return error.ArenaCapacity;
    var read_bytes: usize = 0;
    while (read_bytes < buffer.len) {
        const count = file.readPositional(io, &.{buffer[read_bytes..]}, read_bytes) catch |err| {
            log.warn("cannot read {s}: {t}", .{ path, err });
            return error.DocumentRead;
        };
        if (count == 0) break; // Shrank since `length`.
        read_bytes += count;
    }
    assert(read_bytes <= size_bytes);
    return buffer[0..read_bytes];
}

pub const DocumentView = struct {
    generations: [2]Generation,
    /// Index of the shown generation; the other is the back one.
    front: u1 = 0,
    /// The window width (physical px) and scale of the current layout; 0 before the first one,
    /// and after a swap (the new IR has never been laid out).
    laid_width_px: u32 = 0,
    laid_scale: f32 = 0,
    page: layout.Page = undefined,
    /// Frame number, the atlas epoch: ≥ 1 once a frame was built.
    epoch: u32 = 0,
    dirty_atlas: [2][dirty_rects_max]text.atlas.Rect = undefined,
    dirty_gpu: [2][dirty_rects_max]gpu.Rect = undefined,

    pub const InitError = Generation.InitError;

    /// Reserves both generations, in place; nothing is loaded (`shown().filled` is false).
    pub fn init(view: *DocumentView) InitError!void {
        view.* = .{ .generations = undefined };
        try view.generations[0].init();
        errdefer view.generations[0].deinit();
        try view.generations[1].init();
    }

    /// `init`, then parses `source` into the shown generation with a parse arena of its own
    /// (tools and tests; the app loads from a path).
    pub fn initFromSource(view: *DocumentView, io: std.Io, source: []const u8) (InitError || Generation.LoadError)!void {
        try view.init();
        errdefer view.deinit();
        var parse_arena: core.BoundedArena = try .init(limits.parse_arena_bytes);
        defer parse_arena.deinit();
        try view.shown().loadBytes(io, source, &parse_arena);
    }

    pub fn deinit(view: *DocumentView) void {
        view.generations[1].deinit();
        view.generations[0].deinit();
        view.* = undefined;
    }

    pub fn shown(view: *DocumentView) *Generation {
        return &view.generations[view.front];
    }

    pub fn shownConst(view: *const DocumentView) *const Generation {
        return &view.generations[view.front];
    }

    /// The generation a job may fill: never the one on screen.
    pub fn back(view: *DocumentView) *Generation {
        return &view.generations[view.front ^ 1];
    }

    /// Shows the back generation (a job just filled it); the next `ensureLayout` lays it out.
    /// The retired one becomes the back: the next job's target.
    pub fn swap(view: *DocumentView) void {
        assert(view.back().filled);
        view.front ^= 1;
        view.laid_width_px = 0;
        view.laid_scale = 0;
        assert(view.shown().filled);
    }

    pub const LayoutError = error{ ShapeFailed, TooManyGlyphs };

    /// Lays the document out again if the window width or the scale changed. Returns the height of
    /// the page (the laid-out blocks and the wrapper's padding), in physical px. A document taller
    /// than `limits.layout_height_px_max` at this width is laid out up to there and the rest is left
    /// out, with a warning (a limit is never silent); the view still draws what fits.
    pub fn ensureLayout(view: *DocumentView, system: *TextSystem, width_px: u32, scale: f32) LayoutError!u32 {
        assert(scale >= limits.display_scale_min and scale <= limits.display_scale_max);
        const generation = view.shown();
        assert(generation.filled);
        const document = &generation.document;
        const doc = &generation.doc;
        if (width_px != view.laid_width_px or scale != view.laid_scale) {
            view.page = .init(width_px, scale);
            document.layout(doc, system.pipeline(), view.page.content_width_64, scale) catch |err| switch (err) {
                error.DocumentTooTall => log.warn("the document is taller than {d} px at {d} px wide: the last {d} of its {d} top-level blocks are left out", .{
                    limits.layout_height_px_max,                                     width_px,
                    layout.Document.topLevelCount(doc) - document.laid_count, layout.Document.topLevelCount(doc),
                }),
                error.ShapeFailed, error.TooManyGlyphs => |other| return other,
            };
            if (document.too_wide_count > 0) log.warn("{d} tables or code blocks are wider than {d} px: they are cut at that width", .{
                document.too_wide_count, limits.layout_height_px_max,
            });
            view.laid_width_px = width_px;
            view.laid_scale = scale;
        }
        assert(document.height_64 <= @as(i64, limits.layout_height_px_max) * 64);
        const page_64: i64 = 2 * @as(i64, view.page.padding_64) + document.height_64;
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
        shortfall.glyphs_skipped = render.block_draw.drawDocument(target, &view.shown().document, view.page.content_x_64, origin_y_64, &colors) catch blk: {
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
    try view.initFromSource(std.testing.io, "one\n\ntwo\n\nthree");
    defer view.deinit();
    // Three 24 px paragraphs with 16 px between them, 45 px of padding above and below.
    try std.testing.expectEqual(@as(u32, 45 + 3 * 24 + 2 * 16 + 45), try view.ensureLayout(&system, 900, 1));
    try std.testing.expectEqual(@as(u32, 3), view.shown().document.laid_count);
    // At 1.25× (56.25 px padding, 30 px lines, 20 px gaps): 112.5 + 130 = 242.5 → 243.
    try std.testing.expectEqual(@as(u32, 243), try view.ensureLayout(&system, 1125, 1.25));
}
