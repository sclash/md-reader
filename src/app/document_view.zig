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
const scroll_anchor = @import("scroll_anchor.zig");

const gpu = platform.gpu;
const assert = std.debug.assert;
const log = std.log.scoped(.view);
const edit_trace = @import("edit_trace.zig");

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
    /// Shared by every document (M4 task 5b, ADR-058): the frame number, which is the glyph
    /// cache's epoch (≥ 1 once a frame was built), and the atlas rectangles a frame uploads.
    epoch: u32,
    dirty_atlas: [2][dirty_rects_max]text.atlas.Rect,
    dirty_gpu: [2][dirty_rects_max]gpu.Rect,
    /// The last layout serial handed out (`nextLayoutSerial`): unique across documents, so what
    /// was made on one document's layout (hints, the caret, search results, prefetch) never
    /// passes for another's.
    layout_serial_last: u32,

    pub const InitError = fonts.Error || text.FaceTable.Error || text.hb.Error || error{ArenaReserve};

    pub fn init(system: *TextSystem) InitError!void {
        text.unibreak.init();
        system.epoch = 0;
        system.layout_serial_last = 0;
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

    fn takeDirty(system: *TextSystem, which: text.glyph_cache.Page) gpu.Page {
        const page = system.glyphs.page(which);
        const index = @intFromEnum(which);
        const rects = page.takeDirty(&system.dirty_atlas[index]);
        for (rects, system.dirty_gpu[index][0..rects.len]) |from, *to| {
            to.* = .{ .x = from.x, .y = from.y, .width = from.width, .height = from.height };
        }
        return .{
            .pixels = page.pixels,
            .side_px = page.side_px,
            .bytes_per_pixel = page.bytes_per_pixel,
            .dirty = system.dirty_gpu[index][0..rects.len],
        };
    }

    /// A serial for a new layout, never 0 ("none" for the prefetch policy).
    pub fn nextLayoutSerial(system: *TextSystem) u32 {
        system.layout_serial_last +%= 1;
        if (system.layout_serial_last == 0) system.layout_serial_last = 1; // Wraps after 4 G layouts.
        return system.layout_serial_last;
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
    /// The document's area: `top_px` below the window's top (under the tab bar), `size` big.
    size: platform.sdl.SizePx,
    top_px: u32 = 0,
    scale: f32,
    scheme: style.theme.Scheme,
    /// From the page's top to the viewport's top, in physical 1/64 px.
    scroll_64: i32,
    /// The frame's rasterisation deadline (M3 task 7a); null: rasterise every glyph it needs
    /// (headless renders, the startup warm-up).
    raster_cap: ?text.glyph_cache.RasterBudget.Cap = null,
    /// Search matches to paint (M4 task 2b): slices of the app's `search.Results`.
    highlights: render.block_draw.Highlights = .{},
    /// Hint labels to draw over the page (M4 task 3a): slices of the app's `hints.Hints`.
    hints: render.hint_draw.Overlay = .{},
    /// Wide tables and code scrolled sideways, and their thumbs (M4 task 3b): the app's
    /// `hscroll.HScroll` entries.
    scrolls: render.block_draw.Scrolls = .{},
    /// The status line (M4 task 5a), drawn last below the document's area (`size`); null: none
    /// (headless renders, prefetch passes).
    status: ?*const layout.status.Status = null,
    /// `:ls`'s rows, over the page above the status line (M4 task 5b): drawn only with `status`.
    listing: ?*const layout.status.Listing = null,
    /// The tab bar (M4 task 5c), drawn last above the document's area (`top_px` tall); null: one
    /// tab (or a headless render), and `top_px` is 0.
    tab_bar: ?*const layout.tab_bar.TabBar = null,
    tab_underline: render.draw_list.Rgba8 = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
};

/// What the last frame could not draw, for the caller to report (limits are never silent).
pub const Shortfall = struct {
    /// Glyphs left out because an atlas page was full of this frame's glyphs.
    glyphs_skipped: u32 = 0,
    /// Glyphs not rasterised yet, left out because the frame's deadline passed: not a limit met
    /// (so not in `any`), the caller draws another frame at once (M3 task 7a).
    glyphs_deferred: u32 = 0,
    /// Glyphs left out for the workers (queued by this frame, or already on them): the caller
    /// sends the queue and draws again when their jobs come back (M3 task 7b).
    glyphs_waiting: u32 = 0,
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
    /// Laid out while `filled`; kept across versions once made (`document_made`), its arena's
    /// touched pages included (`layout.Document.reinit`, ADR-045).
    document: layout.Document = undefined,
    document_made: bool = false,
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
        if (generation.document_made) generation.document.deinit();
        generation.strings.deinit();
        generation.ir_arena.deinit();
        generation.source_arena.deinit();
        generation.* = undefined;
    }

    /// Reads the file at `path` and parses it in full (startup's, tools'). On error the
    /// generation is left empty. `parse_arena` is the calling thread's: cmark's tree lives there
    /// until the IR has copied what it needs.
    pub fn loadFile(generation: *Generation, io: std.Io, path: []const u8, parse_arena: *core.BoundedArena) LoadError!void {
        try generation.readFile(io, path);
        _ = try generation.parse(io, parse_arena, null);
    }

    /// The first half of `loadFile`: empties the generation and reads the file into its source,
    /// unparsed (`parse` follows, unless the worker finds the text unchanged and stops).
    pub fn readFile(generation: *Generation, io: std.Io, path: []const u8) LoadError!void {
        generation.clear();
        generation.source = try readSource(io, path, &generation.source_arena);
    }

    /// Empties the generation; its source is then set by `setSource` from bytes copied into
    /// `sourceArena()` (an IPC buffer, copied under its slot's lock), and parsed by `parse`.
    pub fn sourceArena(generation: *Generation) *core.BoundedArena {
        generation.clear();
        return &generation.source_arena;
    }

    pub fn setSource(generation: *Generation, source: []const u8) void {
        assert(!generation.filled and generation.source.len == 0);
        generation.source = source;
    }

    /// Drops a source that `readFile` or `setSource` gave without parsing it.
    pub fn discardSource(generation: *Generation) void {
        assert(!generation.filled);
        generation.clear();
    }

    /// Copies `source` and parses it (tools and tests; M3's IPC BUFFER frames).
    pub fn loadBytes(generation: *Generation, io: std.Io, source: []const u8, parse_arena: *core.BoundedArena) LoadError!void {
        generation.clear();
        if (source.len > limits.doc_bytes_max) return error.DocumentTooLarge;
        const copy = generation.source_arena.allocSlice(u8, source.len) catch return error.ArenaCapacity;
        @memcpy(copy, source);
        generation.source = copy;
        _ = try generation.parse(io, parse_arena, null);
    }

    /// Builds the IR of `source`: spliced from `previous`'s when that is safe (incremental
    /// reparse, ADR-044), else parsed in full. `previous` is only read: a worker may read the
    /// shown generation while the UI thread draws it (nothing changes a shown IR or its source).
    pub fn parse(generation: *Generation, io: std.Io, parse_arena: *core.BoundedArena, previous: ?*const Generation) ParseError!edit_trace.Parse {
        assert(!generation.filled);
        assert(previous != generation);
        // cmark's tree goes once the IR has copied it. Up to `parse_arena_retain_bytes` of its
        // pages stay touched for the next parse; a pathological document's go back to the OS.
        defer parse_arena.reset(@min(parse_arena.usedBytes(), limits.parse_arena_retain_bytes));
        if (previous) |p| if (p.filled) {
            switch (try md.incremental.reparse(io, parse_arena, &generation.ir_arena, &generation.strings, &p.doc, generation.source)) {
                .spliced => |doc| {
                    generation.doc = doc;
                    errdefer generation.doc.deinit();
                    try generation.makeDocument();
                    generation.filled = true;
                    return .window;
                },
                .full => |reason| {
                    log.debug("full parse: {t}", .{reason});
                    // What the attempt built is garbage: the full parse starts from empty arenas.
                    generation.ir_arena.reset(generation.ir_arena.usedBytes());
                    generation.strings.reset(generation.strings.usedBytes());
                    parse_arena.reset(@min(parse_arena.usedBytes(), limits.parse_arena_retain_bytes));
                },
            }
        };
        const tree = try md.cmark.parse(io, parse_arena, generation.source);
        generation.doc = try md.bridge.build(&generation.ir_arena, &generation.strings, generation.source, tree);
        errdefer generation.doc.deinit();
        try generation.makeDocument();
        generation.filled = true;
        return .full;
    }

    /// Sizes the layout arrays for the new `doc`, reusing the generation's layout arena.
    fn makeDocument(generation: *Generation) layout.Document.InitError!void {
        if (generation.document_made) {
            generation.document_made = false; // Until `reinit` succeeds: on error it holds nothing.
            try generation.document.reinit(&generation.doc);
        } else {
            generation.document = try .init(&generation.doc);
        }
        generation.document_made = true;
    }

    /// Empties the generation, keeping the arenas' touched pages for the next load.
    fn clear(generation: *Generation) void {
        generation.clearRetaining(.used);
    }

    /// `used`: the arenas keep their touched pages for the next version; `none`: they give them
    /// back (a slot that takes another document, ADR-058).
    fn clearRetaining(generation: *Generation, retain: enum { used, none }) void {
        if (generation.filled) generation.doc.deinit(); // The layout arena stays (`makeDocument`).
        generation.filled = false;
        generation.source = &.{};
        const arenas = [_]*core.BoundedArena{ &generation.strings, &generation.ir_arena, &generation.source_arena };
        for (arenas) |arena| arena.reset(if (retain == .used) arena.usedBytes() else 0);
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
    /// The window width (physical px) and scale of the shown layout; 0 before the first one.
    laid_width_px: u32 = 0,
    laid_scale: f32 = 0,
    page: layout.Page = undefined,
    /// Why the last layout asked for failed (the shown one is then the last good one), until one
    /// succeeds. The width and scale it was asked at are not tried again: every frame would.
    layout_error: ?LayoutError = null,
    failed_width_px: u32 = 0,
    failed_scale: f32 = 0,
    /// A new one for every layout shown (a new version, width or scale; `TextSystem.nextLayoutSerial`,
    /// unique across documents): what was made on the one before (prefetch, hints, the caret) may
    /// not fit this one. 0: never laid out.
    layout_serial: u32 = 0,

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

    /// Empties both generations, gives their pages back and forgets the layout, so the slot can
    /// take another document (the document table's eviction, ADR-058). No job may be in flight:
    /// its target is the back generation.
    pub fn reset(view: *DocumentView) void {
        for (&view.generations) |*generation| generation.clearRetaining(.none);
        view.* = .{ .generations = view.generations };
        assert(!view.shown().filled and view.laid_width_px == 0);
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

    pub const LayoutError = error{ ShapeFailed, TooManyGlyphs };

    /// Shows the back generation, which a job just filled. Once the shown one has a layout, the new
    /// one is laid out first, at the same width and scale, copying every top-level block whose memo
    /// key didn't change (DESIGN §4.5); then the generations swap and `scroll_64` (1/64 px) follows
    /// the block it was on (`scroll_anchor`), exactly. Returns the scroll for the new layout (the
    /// caller clamps it to the new page). If that layout fails, nothing changes: the last good render stays, and
    /// `layout_error` says why. Either way the back generation is the next job's target.
    pub fn showNext(view: *DocumentView, system: *TextSystem, scroll_64: i32) LayoutError!i32 {
        var scrolls = [1]i32{scroll_64};
        try view.showNextAll(system, &scrolls);
        return scrolls[0];
    }

    /// `showNext` for every view of the document at once (M4 task 5c: its tabs and the place a
    /// hidden one keeps): each scroll in `scrolls_64` follows the block it was on. On an error
    /// they're unchanged.
    pub fn showNextAll(view: *DocumentView, system: *TextSystem, scrolls_64: []i32) LayoutError!void {
        // A new document's first version replaces nothing (ADR-058): it is never laid out yet.
        assert(view.back().filled and (view.shown().filled or view.laid_width_px == 0));
        assert(scrolls_64.len >= 1 and scrolls_64.len <= scroll_views_max);
        if (view.laid_width_px == 0) { // Never laid out: the next frame lays the new IR out.
            view.front ^= 1;
            return;
        }
        const current = view.shown();
        const next = view.back();
        const page = view.page;
        var anchors: [scroll_views_max]?scroll_anchor.Anchor = undefined;
        for (scrolls_64, anchors[0..scrolls_64.len]) |scroll_64, *anchor| {
            anchor.* = scroll_anchor.capture(&current.document, &current.doc, scroll_64 - page.padding_64, scroll_64 == 0);
        }
        next.document.layoutReusing(&next.doc, system.pipeline(), page.content_width_64, view.laid_scale, &current.document) catch |err| switch (err) {
            error.DocumentTooTall => {},
            error.ShapeFailed, error.TooManyGlyphs => |other| {
                view.layout_error = other;
                return other;
            },
        };
        noteLimits(&next.doc, &next.document, view.laid_width_px);
        log.debug("new version: {d} of {d} top-level blocks reused", .{ next.document.memo_hits, next.document.laid_count });
        view.front ^= 1;
        view.layout_serial = system.nextLayoutSerial();
        view.layout_error = null;
        view.failed_width_px = 0;
        for (scrolls_64, anchors[0..scrolls_64.len]) |*scroll_64, anchor| {
            const restored = if (anchor) |a| scroll_anchor.restore(a, &next.document, &next.doc) else null;
            scroll_64.* = if (restored) |y_64| @max(y_64 + page.padding_64, 0) else 0;
        }
    }

    /// The most views one document can have: a tab each in a window, and its place.
    pub const scroll_views_max = limits.tabs_per_window_max + 1;

    /// Lays the document out again if the window width or the scale changed. Returns the height of
    /// the page (the laid-out blocks and the wrapper's padding), in physical px. A document taller
    /// than `limits.layout_height_px_max` at this width is laid out up to there and the rest is left
    /// out, with a warning (a limit is never silent); the view still draws what fits.
    ///
    /// If the layout fails, the last good width and scale are laid out again (layout is a pure
    /// function of the IR, the width and the scale, so this repeats a layout that succeeded) and
    /// shown in the new window, `layout_error` says why, and that width and scale aren't tried again
    /// until another is asked for. Fails only when no layout ever succeeded, or the repeat fails too.
    pub fn ensureLayout(view: *DocumentView, system: *TextSystem, width_px: u32, scale: f32) LayoutError!u32 {
        assert(scale >= limits.display_scale_min and scale <= limits.display_scale_max);
        assert(view.shown().filled);
        const same = width_px == view.laid_width_px and scale == view.laid_scale;
        const failed = width_px == view.failed_width_px and scale == view.failed_scale;
        if (!same and !failed) {
            if (view.layoutAt(system, width_px, scale)) {
                view.layout_error = null;
                view.failed_width_px = 0;
            } else |err| {
                if (view.laid_width_px == 0) return err;
                log.warn("cannot lay out at {d} px, scale {d} ({t}): showing the layout at {d} px, scale {d}", .{ width_px, scale, err, view.laid_width_px, view.laid_scale });
                try view.layoutAt(system, view.laid_width_px, view.laid_scale);
                view.layout_error = err;
                view.failed_width_px = width_px;
                view.failed_scale = scale;
            }
        }
        return view.pageHeightPx();
    }

    /// Lays the shown generation out at `width_px` and `scale`; on success they are the laid ones.
    fn layoutAt(view: *DocumentView, system: *TextSystem, width_px: u32, scale: f32) LayoutError!void {
        const generation = view.shown();
        const page: layout.Page = .init(width_px, scale);
        generation.document.layout(&generation.doc, system.pipeline(), page.content_width_64, scale) catch |err| switch (err) {
            error.DocumentTooTall => {},
            error.ShapeFailed, error.TooManyGlyphs => |other| return other,
        };
        noteLimits(&generation.doc, &generation.document, width_px);
        view.page = page;
        view.laid_width_px = width_px;
        view.laid_scale = scale;
        view.layout_serial = system.nextLayoutSerial();
    }

    /// The height of the page (the laid-out blocks and the wrapper's padding), in physical px.
    fn pageHeightPx(view: *const DocumentView) u32 {
        const document = &view.shownConst().document;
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
            .pages = .{ system.takeDirty(.mask), system.takeDirty(.color) },
            .clear_srgba = .{ canvas.r, canvas.g, canvas.b, canvas.a },
        };
    }

    /// Rasterises the glyphs a frame at `viewport` needs, without taking the atlas's dirty
    /// rectangles: the next `buildFrame` uploads them. The startup worker runs it so the first
    /// frame finds its glyphs (and each face's auto-hinter set up) already.
    pub fn warmGlyphs(view: *DocumentView, system: *TextSystem, list: *render.DrawList, viewport: Viewport) void {
        assert(viewport.raster_cap == null); // A warm-up rasterises the whole screen.
        var shortfall: Shortfall = .{};
        view.drawVisible(system, list, viewport, &shortfall);
        list.reset();
    }

    /// Draws at the layout's scale: after a failed layout at a new one, the last good layout keeps
    /// its own (glyph sizes and pixel snapping come from it).
    fn drawVisible(view: *DocumentView, system: *TextSystem, list: *render.DrawList, viewport: Viewport, shortfall: *Shortfall) void {
        system.epoch += 1;
        view.drawAt(system, list, viewport, .{ .cap = viewport.raster_cap }, shortfall);
    }

    pub const Band = enum { above, below };

    /// Queues for the workers the glyphs of the half screen above or below `viewport` that are neither
    /// cached nor pending (M3 task 7b-2): a draw pass at the shown frame's epoch (so its cached
    /// glyphs count as shown, and the bitmaps that come back evict nothing shown), whose budget
    /// rasterises nothing. Returns how many it queued; the caller sends them. `list` is reset.
    pub fn prefetch(view: *DocumentView, system: *TextSystem, list: *render.DrawList, viewport: Viewport, band: Band) u32 {
        assert(system.epoch > 0 and viewport.raster_cap != null); // After a window frame.
        const before = system.glyphs.queuedMisses().len;
        // Half a screen deep (measured, ADR-048): the shown screen and the band fit a page of
        // distinct CJK at 2× (≈ 1.7 screens), and half a screen ahead is ≈ 7 quarter-screen
        // prefetches of lead, where the workers need ≈ 10 ms.
        var shifted = viewport;
        shifted.highlights = .{}; // Glyphs only: nothing of this pass is drawn.
        shifted.hints = .{};
        shifted.status = null;
        shifted.listing = null;
        shifted.tab_bar = null;
        shifted.top_px = 0; // Glyphs only: where the page sits doesn't change which ones.
        shifted.size.height_px = @max(viewport.size.height_px / 2, 1);
        const height_64: i32 = @intCast(@as(u64, viewport.size.height_px) * 64);
        const band_64: i32 = @intCast(@as(u64, shifted.size.height_px) * 64);
        shifted.scroll_64 = switch (band) {
            .above => viewport.scroll_64 -| band_64,
            .below => viewport.scroll_64 +| height_64,
        };
        var shortfall: Shortfall = .{};
        view.drawAt(system, list, shifted, .prefetching(viewport.raster_cap.?.io), &shortfall);
        list.reset();
        assert(shortfall.glyphs_skipped == 0); // Nothing is inserted.
        return @intCast(system.glyphs.queuedMisses().len - before);
    }

    fn drawAt(view: *DocumentView, system: *TextSystem, list: *render.DrawList, viewport: Viewport, budget_start: text.glyph_cache.RasterBudget, shortfall: *Shortfall) void {
        assert(view.laid_scale != 0); // ensureLayout first.
        const scale = view.laid_scale;
        list.reset();
        shortfall.* = .{};
        var budget = budget_start;
        defer {
            shortfall.glyphs_deferred = budget.deferred;
            shortfall.glyphs_waiting = budget.waiting;
        }
        const target: render.text_draw.Target = .{
            .list = list,
            .glyphs = &system.glyphs,
            .faces = &system.faces,
            .epoch = system.epoch,
            .raster = &budget,
            // Chrome positions glyphs on whole pixels at ≤ 1× (ADR-022); DESIGN §5 keeps one bin at ≥ 2×.
            .subpixel = scale > 1 and scale < 2,
            // The page from the window's top: what the tab bar covers is drawn, then covered (one
            // row of glyphs, a few dozen), so culling stays one bound.
            .viewport_height_px = @intCast(viewport.top_px + viewport.size.height_px),
        };
        assert((viewport.tab_bar != null) == (viewport.top_px > 0));
        const colors = paletteOf(viewport.scheme);
        const top_64: i32 = @intCast(viewport.top_px * 64);
        const origin_y_64 = top_64 + view.page.padding_64 - viewport.scroll_64;
        const bottom_px: i32 = @intCast(viewport.top_px + viewport.size.height_px);
        const document = &view.shown().document;
        shortfall.glyphs_skipped = render.block_draw.drawDocument(target, document, view.page.content_x_64, origin_y_64, &colors, viewport.highlights, viewport.scrolls) catch blk: {
            shortfall.segments_full = list.segments_dropped > 0;
            shortfall.instances_full = !shortfall.segments_full;
            break :blk 0;
        };
        // Over everything: the labels' glyphs come after the page's, in the same frame budget.
        shortfall.glyphs_skipped += render.hint_draw.draw(target, viewport.hints, &document.hint_letters, scale, view.page.content_x_64, origin_y_64) catch blk: {
            shortfall.segments_full = list.segments_dropped > 0;
            shortfall.instances_full = !shortfall.segments_full;
            break :blk 0;
        };
        // Last, opaque: the message rows and the status row cover whatever of the page reaches under them.
        if (viewport.status) |status| if (viewport.listing) |listing| {
            shortfall.glyphs_skipped += render.status_draw.drawListing(target, listing, bottom_px, status.rule_px, &colors) catch blk: {
                shortfall.segments_full = list.segments_dropped > 0;
                shortfall.instances_full = !shortfall.segments_full;
                break :blk 0;
            };
        };
        if (viewport.status) |status| {
            shortfall.glyphs_skipped += render.status_draw.draw(target, status, bottom_px, &colors) catch blk: {
                shortfall.segments_full = list.segments_dropped > 0;
                shortfall.instances_full = !shortfall.segments_full;
                break :blk 0;
            };
        }
        if (viewport.tab_bar) |bar| {
            shortfall.glyphs_skipped += render.tab_bar_draw.draw(target, bar, &colors, viewport.tab_underline) catch blk: {
                shortfall.segments_full = list.segments_dropped > 0;
                shortfall.instances_full = !shortfall.segments_full;
                break :blk 0;
            };
        }
    }
};

/// Says which limits the layout just made met (a limit is never silent).
fn noteLimits(doc: *const md.ir.Doc, document: *const layout.Document, width_px: u32) void {
    const blocks = layout.Document.topLevelCount(doc);
    if (document.laid_count < blocks) log.warn("the document is taller than {d} px at {d} px wide: the last {d} of its {d} top-level blocks are left out", .{
        limits.layout_height_px_max, width_px, blocks - document.laid_count, blocks,
    });
    if (document.too_wide_count > 0) log.warn("{d} tables or code blocks are wider than {d} px: they are cut at that width", .{
        document.too_wide_count, limits.layout_height_px_max,
    });
}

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

/// `count` one-line paragraphs "Paragraph i." from `first`, leaving out `skip`, with `insert`
/// before paragraph `insert_at` and `append` added to paragraph `append_to`.
const Paragraphs = struct {
    count: u32 = 40,
    skip: ?u32 = null,
    insert: []const u8 = "",
    insert_at: u32 = 0,
    append: []const u8 = "",
    append_to: ?u32 = null,

    fn write(p: Paragraphs, buffer: []u8) []const u8 {
        var out: std.Io.Writer = .fixed(buffer);
        for (0..p.count) |index| {
            const i: u32 = @intCast(index);
            if (i == p.insert_at) out.print("{s}", .{p.insert}) catch unreachable; // Test buffers fit.
            if (p.skip == i) continue;
            out.print("Paragraph {d}.{s}\n\n", .{ i, if (p.append_to == i) p.append else "" }) catch unreachable;
        }
        return out.buffered();
    }
};

/// Lays `before` out at 900 px, 1×, scrolled to `scroll_px`, then shows `after`; returns the new
/// scroll and the number of blocks the new layout reused.
fn showEdit(system: *TextSystem, before: Paragraphs, after: Paragraphs, scroll_px: i32) !struct { scroll_px: i32, hits: u32 } {
    var buffer: [4096]u8 = undefined;
    var view: DocumentView = undefined;
    try view.initFromSource(std.testing.io, before.write(&buffer));
    defer view.deinit();
    _ = try view.ensureLayout(system, 900, 1);
    var parse_arena: core.BoundedArena = try .init(limits.parse_arena_bytes);
    defer parse_arena.deinit();
    try view.back().loadBytes(std.testing.io, after.write(&buffer), &parse_arena);
    const scroll_64 = try view.showNext(system, scroll_px * 64);
    try std.testing.expectEqual(@as(?DocumentView.LayoutError, null), view.layout_error);
    try std.testing.expectEqual(@as(u32, 900), view.laid_width_px);
    return .{ .scroll_px = @divExact(scroll_64, 64), .hits = view.shown().document.memo_hits };
}

test "a new version keeps the view on the block it showed (scroll anchoring)" {
    var system: TextSystem = undefined;
    try system.init();
    defer system.deinit();
    // At 900 px, 1×: 24 px paragraphs 16 px apart, so paragraph i's top is 40·i, under 45 px of
    // padding. Scrolled 5 px into paragraph 20: 45 + 800 + 5.
    const scroll_px = 45 + 20 * 40 + 5;
    // A paragraph inserted above: the view moves down with paragraph 20; every old block is reused.
    const inserted = try showEdit(&system, .{}, .{ .insert = "New.\n\n", .insert_at = 3 }, scroll_px);
    try std.testing.expectEqual(@as(i32, scroll_px + 40), inserted.scroll_px);
    try std.testing.expectEqual(@as(u32, 40), inserted.hits);
    // Paragraph 20 itself edited (its key changed): found by its source start, same offset.
    const typed = try showEdit(&system, .{}, .{ .append = " More", .append_to = 20 }, scroll_px);
    try std.testing.expectEqual(@as(i32, scroll_px), typed.scroll_px);
    try std.testing.expectEqual(@as(u32, 39), typed.hits);
    // Paragraph 20 deleted: paragraph 21 now starts where it did and takes its place.
    const deleted = try showEdit(&system, .{}, .{ .skip = 20 }, scroll_px);
    try std.testing.expectEqual(@as(i32, scroll_px), deleted.scroll_px);
    // An edit above that makes paragraph 2 wrap moves the view down by whole 24 px lines.
    const long = " and more and more and more and more and more and more and more and more and more and more" ++
        " and more and more and more and more and more and more and more and more and more and more";
    const taller = try showEdit(&system, .{}, .{ .append = long, .append_to = 2 }, scroll_px);
    try std.testing.expect(taller.scroll_px > scroll_px and @rem(taller.scroll_px - scroll_px, 24) == 0);
}

test "every view of a document follows its own block (tabs, M4 task 5c): one at the top, one inside, one at the end" {
    var system: TextSystem = undefined;
    try system.init();
    defer system.deinit();
    var buffer: [4096]u8 = undefined;
    var view: DocumentView = undefined;
    try view.initFromSource(std.testing.io, (Paragraphs{}).write(&buffer));
    defer view.deinit();
    const page_px: i32 = @intCast(try view.ensureLayout(&system, 900, 1));
    var parse_arena: core.BoundedArena = try .init(limits.parse_arena_bytes);
    defer parse_arena.deinit();
    try view.back().loadBytes(std.testing.io, (Paragraphs{ .insert = "New.\n\n", .insert_at = 3 }).write(&buffer), &parse_arena);
    // As `showNext` would move each alone: the top stays, paragraph 20 and the end move by one
    // paragraph (40 px).
    const inside_px = 45 + 20 * 40 + 5;
    var scrolls_64 = [_]i32{ 0, inside_px * 64, (page_px - 100) * 64 };
    try view.showNextAll(&system, &scrolls_64);
    try std.testing.expectEqual(@as(i32, 0), scrolls_64[0]);
    try std.testing.expectEqual(@as(i32, (inside_px + 40) * 64), scrolls_64[1]);
    try std.testing.expectEqual(@as(i32, (page_px - 100 + 40) * 64), scrolls_64[2]);
}

test "a view at the very top stays there when text is inserted above the first block" {
    var system: TextSystem = undefined;
    try system.init();
    defer system.deinit();
    const result = try showEdit(&system, .{}, .{ .insert = "# A new title\n\n", .insert_at = 0 }, 0);
    try std.testing.expectEqual(@as(i32, 0), result.scroll_px);
    // One line below the top is not "the top": that view follows its block.
    const below = try showEdit(&system, .{}, .{ .insert = "New.\n\n", .insert_at = 0 }, 24);
    try std.testing.expectEqual(@as(i32, 24 + 40), below.scroll_px);
}

test "an anchored view keeps its sub-pixel place: a fractional height inserted above moves the scroll by exactly that" {
    var system: TextSystem = undefined;
    try system.init();
    defer system.deinit();
    var buffer: [4096]u8 = undefined;
    var view: DocumentView = undefined;
    try view.initFromSource(std.testing.io, (Paragraphs{}).write(&buffer));
    defer view.deinit();
    _ = try view.ensureLayout(&system, 900, 1);
    const scroll_64: i32 = (45 + 20 * 40 + 5) * 64;
    const old_top_64 = view.shown().document.laid[20].top_64;
    var parse_arena: core.BoundedArena = try .init(limits.parse_arena_bytes);
    defer parse_arena.deinit();
    // An h1: 40 px of line, .3em (9.6 px) of padding and a 1 px rule, then a 16 px margin.
    try view.back().loadBytes(std.testing.io, (Paragraphs{ .insert = "# Title\n\n", .insert_at = 0 }).write(&buffer), &parse_arena);
    const new_scroll_64 = try view.showNext(&system, scroll_64);
    const new_top_64 = view.shown().document.laid[21].top_64;
    try std.testing.expect(@rem(new_top_64 - old_top_64, 64) != 0); // a fraction of a pixel
    try std.testing.expectEqual(scroll_64 + (new_top_64 - old_top_64), new_scroll_64);
}

test "a failed layout keeps the last good one on screen and says why" {
    var system: TextSystem = undefined;
    try system.init();
    defer system.deinit();
    var buffer: [4096]u8 = undefined;
    var view: DocumentView = undefined;
    try view.initFromSource(std.testing.io, (Paragraphs{ .count = 3 }).write(&buffer));
    defer view.deinit();
    const height_px = try view.ensureLayout(&system, 900, 1);
    // A resize whose layout fails: the last good width is laid out again and shown.
    view.shown().document.test_failures = 1;
    try std.testing.expectEqual(height_px, try view.ensureLayout(&system, 1000, 1));
    try std.testing.expectEqual(@as(?DocumentView.LayoutError, error.TooManyGlyphs), view.layout_error);
    try std.testing.expectEqual(@as(u32, 900), view.laid_width_px);
    try std.testing.expectEqual(@as(u32, 3), view.shown().document.laid_count);
    // The failed size isn't tried again on every frame; another size is, and clears the error.
    view.shown().document.test_failures = 1;
    _ = try view.ensureLayout(&system, 1000, 1);
    try std.testing.expectEqual(@as(u32, 1), view.shown().document.test_failures);
    view.shown().document.test_failures = 0;
    _ = try view.ensureLayout(&system, 1100, 1);
    try std.testing.expectEqual(@as(?DocumentView.LayoutError, null), view.layout_error);
    try std.testing.expectEqual(@as(u32, 1100), view.laid_width_px);
    // A new version whose layout fails isn't shown: the old one stays, and the error says why.
    var parse_arena: core.BoundedArena = try .init(limits.parse_arena_bytes);
    defer parse_arena.deinit();
    const old_source = view.shown().source;
    try view.back().loadBytes(std.testing.io, (Paragraphs{ .count = 5 }).write(&buffer), &parse_arena);
    view.back().document.test_failures = 1;
    try std.testing.expectError(error.TooManyGlyphs, view.showNext(&system, 0));
    try std.testing.expectEqual(old_source.ptr, view.shown().source.ptr);
    try std.testing.expectEqual(@as(u32, 3), view.shown().document.laid_count);
    try std.testing.expectEqual(@as(?DocumentView.LayoutError, error.TooManyGlyphs), view.layout_error);
    // The next version that lays out is shown and clears it.
    try view.back().loadBytes(std.testing.io, (Paragraphs{ .count = 6 }).write(&buffer), &parse_arena);
    _ = try view.showNext(&system, 0);
    try std.testing.expectEqual(@as(u32, 6), view.shown().document.laid_count);
    try std.testing.expectEqual(@as(?DocumentView.LayoutError, null), view.layout_error);
}
