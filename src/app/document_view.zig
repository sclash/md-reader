//! One open document and what it takes to draw it (M2: one window). The control plane's side of
//! rendering: it owns the text system, the document's IR and its layout, decides when to lay out
//! again (width or scale changed) and asks the data plane (`md`, `layout`, `render.block_draw`) to
//! do the work. Parsing fills a back `Generation` on a worker (M3); M4 splits this into `Doc` and
//! `View` (DESIGN §9).
const std = @import("std");
const limits = @import("limits");
const core = @import("core");
const fonts = @import("fonts");
const image = @import("image");
const md = @import("md");
const highlight = @import("highlight");
const text = @import("text");
const layout = @import("layout");
const render = @import("render");
const style = @import("style");
const platform = @import("platform");
const scroll_anchor = @import("scroll_anchor.zig");

const gpu = platform.gpu;

/// A layout lane (ADR-060): the control plane gives each window one, so a document shown at two
/// widths keeps both layouts and a live edit memo-relays out each.
pub const Lane = u8;
pub const lanes_max = limits.layout_lanes_max;
const LaneSet = std.StaticBitSet(lanes_max);
comptime {
    assert(lanes_max <= std.math.maxInt(Lane) + 1);
}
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
        return system.initWith(.{});
    }

    /// Like `init`, with custom font family stacks (DESIGN §5).
    pub fn initWith(system: *TextSystem, families: fonts.Families) InitError!void {
        text.unibreak.init();
        system.epoch = 0;
        system.layout_serial_last = 0;
        try system.set.initWith(families);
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
        const index = @backingInt(which);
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

/// A scheme's colours as the draw list stores them, indexed by `@intFromEnum(Paint)`.
pub const Palette = [style.theme.paint_count]render.draw_list.Rgba8;

/// Both schemes' palettes from the config file (`Config.themePalettes`), shared by every window.
pub const Palettes = struct {
    light: Palette,
    dark: Palette,

    /// Converts the config's palettes into the draw list's colour type.
    pub fn init(pair: *const style.theme.PalettePair) Palettes {
        return .{
            .light = convertPalette(pair.light),
            .dark = convertPalette(pair.dark),
        };
    }

    /// `scheme`'s palette.
    pub fn of(palettes: *const Palettes, scheme: style.theme.Scheme) *const Palette {
        return switch (scheme) {
            .light => &palettes.light,
            .dark => &palettes.dark,
        };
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
    /// The configured palettes (custom themes, DESIGN §9); null: the built-in GitHub ones.
    palette: ?*const Palettes = null,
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
    /// The diagram pan/zoom mode's transform (M8, ADR-087), if any.
    pan: render.block_draw.Pan = .{},
    /// Image textures ready for this frame (M5 task 1c): the per-image slots, the frame's textures
    /// and the uploads its copy pass performs. Empty: placeholders only.
    images: render.block_draw.Images = .{},
    image_textures: []const *gpu.Texture = &.{},
    image_uploads: []const gpu.ImageUpload = &.{},
    /// The status line (M4 task 5a), drawn last below the document's area (`size`); null: none
    /// (headless renders, prefetch passes).
    status: ?*const layout.status.Status = null,
    /// `:ls`'s rows, over the page above the status line (M4 task 5b): drawn only with `status`.
    listing: ?*const layout.status.Listing = null,
    /// The outline's selected row in `listing` (M4 task 7): its background is `listing_fill`.
    listing_highlight: ?u32 = null,
    /// The row `listing` scrolls to keep in view (the outline's selection); null: its last rows.
    listing_anchor: ?u32 = null,
    listing_fill: render.draw_list.Rgba8 = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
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
    pub const ImagePlan = struct {
        entries: [limits.document_images_max]layout.images.Entry = @splat(.{}),
        keys: [limits.document_images_max]u64 = @splat(0),
        kinds: [limits.document_images_max]image.source.Kind = @splat(.invalid),
        /// One per image: bumped when a watched local file changes, so a decode already in
        /// flight for the old bytes is stale even though the plan serial is unchanged.
        revisions: [limits.document_images_max]u32 = @splat(0),
        count: u32 = 0,
        /// The image `app/images.zig` submits next (its job cursor).
        next: u32 = 0,
        /// A serial for this plan; a job result from another plan is stale.
        plan: u32 = 0,
        /// The document directory local sources resolve against (a slice of the table's path).
        dir: []const u8 = &.{},
        /// The git repository root for root-relative image paths (a slice of the table's path),
        /// or null outside a repository.
        repo_root: ?[]const u8 = null,
    };

    source_arena: core.BoundedArena,
    ir_arena: core.BoundedArena,
    strings: core.BoundedArena,
    source: []const u8 = &.{},
    /// Valid while `filled`. Point at the arenas above: the generation must not move.
    doc: md.ir.Doc = undefined,
    /// The layout of lane `lane` (ADR-060: one per window showing the document, each at its width
    /// and scale). The other lanes' wait in `parked`, whose entry for `lane` is stale: the ≈ 150
    /// readers of `document` see the shown lane without knowing about lanes, as `FrameState.view`
    /// holds the active tab's view (ADR-059). Only the front generation is ever reordered
    /// (`selectLane`); the back one is reached by lane id (`laneDocument`, `laneMut`), so a worker
    /// filling it never races a swap.
    document: layout.Document = undefined,
    parked: [lanes_max]layout.Document = undefined,
    /// The image sizes/statuses of this version (M5 task 1c): the app fills it from the IR; every
    /// lane's layout document points at the same entries and copies this table's generation.
    images: layout.images.Table = .{},
    /// Image decode jobs reading this version's IR (UI thread only). A version with jobs is never
    /// cleared: a parse waits until this reaches 0.
    image_jobs: u32 = 0,
    /// This version's image sources and statuses (M5 task 1c), filled by `app/images.zig` when
    /// the version is about to be shown. One per generation, so planning a back version never
    /// changes what the shown one is drawing.
    image_plan: ImagePlan = .{},
    lane: Lane = 0,
    /// Lanes whose arena exists (kept across versions with its touched pages, ADR-045) and lanes
    /// whose arrays are carved for this generation's IR (`sizeLane`; `clear` forgets them).
    made: LaneSet = .empty,
    sized: LaneSet = .empty,
    filled: bool = false,
    /// Where syntax highlighting comes from for the non-worker parses (startup, tools, tests).
    /// Null: code blocks stay plain. Set once by `Session.init`; a parse worker passes its own
    /// `Highlighter` to `parse` instead, so this one is never used concurrently (M6 task 3).
    highlighter: ?*highlight.Highlighter = null,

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
        var made = generation.made.iterator(.{});
        while (made.next()) |lane| generation.laneMut(@intCast(lane)).deinit();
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
        _ = try generation.parse(io, parse_arena, null, generation.highlighter);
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
        _ = try generation.parse(io, parse_arena, null, generation.highlighter);
    }

    /// Builds the IR of `source`: spliced from `previous`'s when that is safe (incremental
    /// reparse, ADR-044), else parsed in full. `previous` is only read: a worker may read the
    /// shown generation while the UI thread draws it (nothing changes a shown IR or its source).
    /// `highlighter` is the calling thread's: a parse worker passes its own (M6 task 3), startup
    /// and the tools pass `generation.highlighter`.
    pub fn parse(generation: *Generation, io: std.Io, parse_arena: *core.BoundedArena, previous: ?*const Generation, highlighter: ?*highlight.Highlighter) ParseError!edit_trace.Parse {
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
                    if (highlighter) |h| h.fill(&generation.doc);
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
        const parsed = try md.parse.parse(io, parse_arena, generation.source);
        generation.doc = try md.bridge.buildWithFrontMatter(&generation.ir_arena, &generation.strings, generation.source, parsed.tree, parsed.front_matter);
        errdefer generation.doc.deinit();
        if (highlighter) |h| h.fill(&generation.doc);
        try generation.makeDocument();
        generation.filled = true;
        return .full;
    }

    /// Sizes the layout arrays of the lane in `document` for the new `doc` (a worker's parse; the
    /// other lanes are sized when they're laid out, `sizeLane`).
    fn makeDocument(generation: *Generation) layout.Document.InitError!void {
        try generation.sizeLane(generation.lane);
    }

    /// Carves lane `lane`'s layout arrays for this generation's IR, reusing its arena (reserved on
    /// the lane's first use: address space only, ADR-060). Nothing if they're carved already.
    pub fn sizeLane(generation: *Generation, lane: Lane) layout.Document.InitError!void {
        assert(lane < lanes_max);
        if (generation.sized.isSet(lane)) return;
        const document = generation.laneMut(lane);
        if (generation.made.isSet(lane)) {
            generation.made.unset(lane); // Until `reinit` succeeds: on error it holds nothing.
            try document.reinit(&generation.doc);
        } else {
            document.* = try .init(&generation.doc);
        }
        document.images = generation.images;
        generation.made.set(lane);
        generation.sized.set(lane);
    }

    /// Lane `lane`'s layout, wherever it is kept (read-only: the back generation is never reordered).
    pub fn laneDocument(generation: *const Generation, lane: Lane) *const layout.Document {
        assert(lane < lanes_max);
        return if (lane == generation.lane) &generation.document else &generation.parked[lane];
    }

    pub fn laneMut(generation: *Generation, lane: Lane) *layout.Document {
        assert(lane < lanes_max);
        return if (lane == generation.lane) &generation.document else &generation.parked[lane];
    }

    /// Puts lane `lane`'s layout in `document` (the front generation only: `DocumentView.selectLane`).
    /// A swap of two structs of slices: nothing they point at moves.
    fn selectLane(generation: *Generation, lane: Lane) void {
        assert(lane < lanes_max);
        if (lane == generation.lane) return;
        generation.parked[generation.lane] = generation.document;
        generation.document = generation.parked[lane];
        generation.lane = lane;
    }

    /// Empties the generation, keeping the arenas' touched pages for the next load.
    fn clear(generation: *Generation) void {
        generation.clearRetaining(.used);
    }

    /// `used`: the arenas keep their touched pages for the next version; `none`: they give them
    /// back (a slot that takes another document, ADR-058).
    fn clearRetaining(generation: *Generation, retain: enum { used, none }) void {
        if (generation.filled) generation.doc.deinit(); // The layout arenas stay (`sizeLane`).
        generation.filled = false;
        generation.sized = .empty;
        generation.source = &.{};
        generation.images = .{}; // The next version's app plan sets them again.
        generation.image_plan = .{};
        const arenas = [_]*core.BoundedArena{ &generation.strings, &generation.ir_arena, &generation.source_arena };
        for (arenas) |arena| arena.reset(if (retain == .used) arena.usedBytes() else 0);
    }

    /// Drops every lane's layout (its arena and touched pages) while keeping the parsed IR, its
    /// source and their arenas: a live font-stack swap re-lays the document out with the new
    /// faces. A no-op when `made` is empty.
    pub fn clearLayout(generation: *Generation) void {
        var made = generation.made.iterator(.{});
        while (made.next()) |lane| generation.laneMut(@intCast(lane)).deinit();
        generation.made = .empty;
        generation.sized = .empty;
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
    /// `:set wrap` of the shown layout (`Document.wrap_code`).
    laid_wrap_code: bool = false,
    page: layout.Page = undefined,
    /// Why the last layout asked for failed (the shown one is then the last good one), until one
    /// succeeds. The width, scale and wrap it was asked at are not tried again: every frame would.
    layout_error: ?LayoutError = null,
    failed_width_px: u32 = 0,
    failed_scale: f32 = 0,
    failed_wrap_code: bool = false,
    /// The page geometry (`[layout]`) of the shown layout and of the last failed one. A page-params
    /// change is a stale layout, like a width or scale change: the wrapper's padding and content
    /// width change even at the same window width.
    laid_page_params: layout.Page.Params = .{},
    failed_page_params: layout.Page.Params = .{},
    /// A new one for every layout shown (a new version, width or scale; `TextSystem.nextLayoutSerial`,
    /// unique across documents and lanes): what was made on the one before (prefetch, hints, the
    /// caret) may not fit this one. 0: never laid out.
    layout_serial: u32 = 0,
    /// The lane the fields above describe (ADR-060); the front generation holds its layout in
    /// `document`. Invariant: `shownConst().lane == lane`.
    lane: Lane = 0,
    /// Every other lane's fields above (the entry for `lane` is stale). A lane with
    /// `laid_width_px == 0` has no layout: a new version doesn't lay it out.
    lanes: [lanes_max]LaneState = @splat(.{}),
    /// The document's `<details>` toggles the next layout uses (M5 task 4).
    details: DetailsState = .{},

    pub const DetailsState = struct {
        states: [limits.details_max]u8 = @splat(0),
        serial: u32 = 0,
    };

    /// The fields of one lane's layout (the ones above `lane`).
    pub const LaneState = struct {
        laid_width_px: u32 = 0,
        laid_scale: f32 = 0,
        laid_wrap_code: bool = false,
        page: layout.Page = undefined,
        layout_error: ?LayoutError = null,
        failed_width_px: u32 = 0,
        failed_scale: f32 = 0,
        failed_wrap_code: bool = false,
        laid_page_params: layout.Page.Params = .{},
        failed_page_params: layout.Page.Params = .{},
        layout_serial: u32 = 0,
    };

    /// A view's scroll in its lane's layout (`showNextAll`).
    pub const LaneScroll = struct {
        lane: Lane,
        scroll_64: i32,
        /// The viewport's height in 1/64 px (0: use a default screen), so a viewport-first new
        /// version lays out the blocks around this view first.
        view_height_64: i32 = 0,
    };

    /// What one background refinement pass did.
    pub const Refinement = struct {
        refined: u32 = 0,
        remaining: u32 = 0,
        failed: u32 = 0,
    };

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

    /// Points both generations at the process's startup highlighter (M6 task 2). `Session.init`
    /// calls this once; `reset` and `clearRetaining` keep it. Parse workers pass their own.
    pub fn setHighlighter(view: *DocumentView, highlighter: ?*highlight.Highlighter) void {
        for (&view.generations) |*generation| generation.highlighter = highlighter;
    }

    /// Empties both generations, gives their pages back and forgets the layout, so the slot can
    /// take another document (the document table's eviction, ADR-058). No job may be in flight:
    /// its target is the back generation.
    pub fn reset(view: *DocumentView) void {
        // A document with image jobs is pinned by the table (`app.Session.openDoc`): a worker may
        // still be reading either generation's IR.
        assert(view.generations[0].image_jobs == 0 and view.generations[1].image_jobs == 0);
        for (&view.generations) |*generation| generation.clearRetaining(.none);
        view.* = .{ .generations = view.generations, .front = view.front, .lane = view.lane };
        assert(!view.shown().filled and view.laid_width_px == 0);
        assert(view.shownConst().lane == view.lane);
    }

    /// Makes `lane` the one `ensureLayout`, `buildFrame` and the layout fields are about (a window
    /// about to draw; ADR-060). Two struct copies, no layout.
    pub fn selectLane(view: *DocumentView, lane: Lane) void {
        assert(lane < lanes_max);
        assert(view.shownConst().lane == view.lane);
        if (lane == view.lane) return;
        view.lanes[view.lane] = view.laneState();
        view.loadLane(lane);
        view.shown().selectLane(lane);
    }

    /// Forgets lane `lane`'s layout (no window shows the document there any more): a new version no
    /// longer lays it out. Its arena and touched pages stay for the lane's next use.
    pub fn releaseLane(view: *DocumentView, lane: Lane) void {
        assert(lane < lanes_max);
        if (lane != view.lane) {
            view.lanes[lane] = .{};
            return;
        }
        view.lanes[lane] = .{};
        view.loadLane(lane);
        assert(view.laid_width_px == 0);
    }

    /// Drops every lane's layout of both generations and forgets every laid width/scale/wrap, so
    /// the next `ensureLayout` re-lays the shown IR out from scratch (a live font-stack swap: the
    /// old glyph geometry was built with the old faces). Keeps the parsed IR (`shown().filled` and
    /// `doc.blocks` are untouched) and the lane the view's fields describe. `layout_serial` goes
    /// back to 0 ("no layout"): `TextSystem.nextLayoutSerial` never returns 0 and preserves its
    /// counter across a live swap, so the next layout's serial differs from every pre-swap serial
    /// and stale hint/pan/h-scroll/caret state cannot pass as current.
    pub fn clearLayouts(view: *DocumentView) void {
        for (&view.generations) |*generation| generation.clearLayout();
        view.laid_width_px = 0;
        view.laid_scale = 0;
        view.laid_wrap_code = false;
        view.layout_error = null;
        view.failed_width_px = 0;
        view.failed_scale = 0;
        view.failed_wrap_code = false;
        view.laid_page_params = .{};
        view.failed_page_params = .{};
        view.layout_serial = 0;
        view.lanes = @splat(.{});
    }

    /// A scroll measured in lane `from`'s layout, in lane `to`'s (M4 task 5d-2: a place left in
    /// one window, shown in another; `:win` copying a view): the same block at the viewport's
    /// top, as far into it in proportion to its height there. Null when either lane has no
    /// layout (the caller keeps the scroll as it is). Same version in both: the n-th laid block
    /// is the same block, so no key lookup.
    pub fn convertScroll(view: *const DocumentView, from: Lane, to: Lane, scroll_64: i32) ?i32 {
        if (from == to) return scroll_64;
        const from_state = view.laneStateOf(from);
        const to_state = view.laneStateOf(to);
        if (from_state.laid_width_px == 0 or to_state.laid_width_px == 0) return null;
        const generation = view.shownConst();
        const source = generation.laneDocument(from);
        const target = generation.laneDocument(to);
        if (source.laid_count == 0 or target.laid_count == 0) return 0;
        const y_64 = scroll_64 - from_state.page.padding_64;
        // In the page's top padding: as far into the other padding, in proportion.
        if (y_64 <= 0) return scaleBy(scroll_64, to_state.page.padding_64, from_state.page.padding_64);
        const index = @min(source.firstBelow(y_64), source.laid_count - 1);
        const from_block = source.laid[index];
        const to_block = target.laid[@min(index, target.laid_count - 1)];
        const offset_64 = y_64 - from_block.top_64;
        // Inside the block: in proportion to its height. In the gap above it (`firstBelow` gives
        // the first block ending below the top) or past the last one: that far from its edge,
        // scaled by the layouts' scale ratio.
        const scale_ratio = to_state.laid_scale / from_state.laid_scale;
        const to_offset_64 = if (offset_64 < 0)
            gapScaled(offset_64, scale_ratio)
        else if (offset_64 < from_block.height_64)
            scaleBy(offset_64, to_block.height_64, from_block.height_64)
        else
            to_block.height_64 + gapScaled(offset_64 - from_block.height_64, scale_ratio);
        return @max(to_block.top_64 + to_offset_64 + to_state.page.padding_64, 0);
    }

    fn gapScaled(gap_64: i32, ratio: f32) i32 {
        assert(ratio > 0);
        return @intFromFloat(@round(@as(f32, @floatFromInt(gap_64)) * ratio));
    }

    /// `value × numerator / denominator` in 64-bit, rounded toward zero; `value` when the
    /// denominator is 0 (an empty block or padding).
    fn scaleBy(value: i32, numerator: i32, denominator: i32) i32 {
        if (denominator == 0) return value;
        return @intCast(@divTrunc(@as(i64, value) * numerator, denominator));
    }

    /// The layout fields of lane `lane` (the view's own come from the fields).
    pub fn laneStateOf(view: *const DocumentView, lane: Lane) LaneState {
        assert(lane < lanes_max);
        return if (lane == view.lane) view.laneState() else view.lanes[lane];
    }

    fn laneState(view: *const DocumentView) LaneState {
        return .{
            .laid_width_px = view.laid_width_px,
            .laid_scale = view.laid_scale,
            .laid_wrap_code = view.laid_wrap_code,
            .page = view.page,
            .layout_error = view.layout_error,
            .failed_width_px = view.failed_width_px,
            .failed_scale = view.failed_scale,
            .failed_wrap_code = view.failed_wrap_code,
            .laid_page_params = view.laid_page_params,
            .failed_page_params = view.failed_page_params,
            .layout_serial = view.layout_serial,
        };
    }

    fn loadLane(view: *DocumentView, lane: Lane) void {
        const state = view.lanes[lane];
        view.laid_width_px = state.laid_width_px;
        view.laid_scale = state.laid_scale;
        view.laid_wrap_code = state.laid_wrap_code;
        view.page = state.page;
        view.layout_error = state.layout_error;
        view.failed_width_px = state.failed_width_px;
        view.failed_scale = state.failed_scale;
        view.failed_wrap_code = state.failed_wrap_code;
        view.laid_page_params = state.laid_page_params;
        view.failed_page_params = state.failed_page_params;
        view.layout_serial = state.layout_serial;
        view.lane = lane;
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

    /// `layout.Document.InitError`: a lane's first layout reserves its arena (ADR-060).
    pub const LayoutError = error{ ShapeFailed, TooManyGlyphs } || layout.Document.InitError;

    /// Shows the back generation, which a job just filled. Once the shown one has a layout, the new
    /// one is laid out first, at the same width and scale, copying every top-level block whose memo
    /// key didn't change (DESIGN §4.5); then the generations swap and `scroll_64` (1/64 px) follows
    /// the block it was on (`scroll_anchor`), exactly. Returns the scroll for the new layout (the
    /// caller clamps it to the new page). If that layout fails, nothing changes: the last good render stays, and
    /// `layout_error` says why. Either way the back generation is the next job's target.
    pub fn showNext(view: *DocumentView, system: *TextSystem, scroll_64: i32) LayoutError!i32 {
        var scrolls = [1]LaneScroll{.{ .lane = view.lane, .scroll_64 = scroll_64 }};
        try view.showNextAll(system, &scrolls);
        return scrolls[0].scroll_64;
    }

    /// `showNext` for every view of the document at once (its tabs in every window and the place a
    /// hidden one keeps, M4 task 5c): every lane with a layout gets the new version's, memo-copied
    /// from its own (ADR-060), and each scroll in `scrolls` follows the block it was on in its
    /// lane. A scroll in a lane without a layout is left as it is. On an error nothing changes.
    pub fn showNextAll(view: *DocumentView, system: *TextSystem, scrolls: []LaneScroll) LayoutError!void {
        assert(scrolls.len >= 1 and scrolls.len <= scroll_views_max);
        assert(view.shownConst().lane == view.lane);
        view.lanes[view.lane] = view.laneState();
        defer view.loadLane(view.lane);
        var laid: LaneSet = .empty;
        for (view.lanes, 0..) |state, lane| if (state.laid_width_px > 0) laid.set(lane);
        // A new document's first version replaces nothing (ADR-058): it is never laid out yet.
        assert(view.back().filled and (view.shown().filled or laid.count() == 0));
        if (laid.count() == 0) { // Never laid out: the next frame lays the new IR out.
            view.swapGenerations();
            return;
        }
        const current = view.shown();
        const next = view.back();
        var anchors: [scroll_views_max]?scroll_anchor.Anchor = undefined;
        var focuses: [lanes_max]?layout.Document.Focus = @splat(null);
        for (scrolls, anchors[0..scrolls.len]) |scroll, *anchor| {
            anchor.* = if (!laid.isSet(scroll.lane)) null else scroll_anchor.capture(
                current.laneDocument(scroll.lane),
                &current.doc,
                scroll.scroll_64 - view.lanes[scroll.lane].page.padding_64,
                scroll.scroll_64 == 0,
            );
            if (laid.isSet(scroll.lane) and focuses[scroll.lane] == null) {
                const height_64 = @max(scroll.view_height_64, 1080 * 64);
                focuses[scroll.lane] = .{
                    .top_64 = scroll.scroll_64 - view.lanes[scroll.lane].page.padding_64,
                    .height_64 = height_64,
                };
            }
        }
        var lanes = laid.iterator(.{});
        while (lanes.next()) |index| {
            const lane: Lane = @intCast(index);
            const state = &view.lanes[lane];
            const focus: layout.Document.Focus = focuses[lane] orelse .{ .top_64 = 0, .height_64 = 1080 * 64 };
            layoutLane(system, next, current, lane, state.*, view.details, focus) catch |err| {
                state.layout_error = err;
                return err;
            };
        }
        view.swapGenerations();
        lanes = laid.iterator(.{});
        while (lanes.next()) |index| {
            const state = &view.lanes[index];
            state.layout_serial = system.nextLayoutSerial();
            state.layout_error = null;
            state.failed_width_px = 0;
        }
        for (scrolls, anchors[0..scrolls.len]) |*scroll, anchor| {
            if (!laid.isSet(scroll.lane)) continue;
            const document = next.laneDocument(scroll.lane);
            const restored = if (anchor) |a| scroll_anchor.restore(a, document, &next.doc) else null;
            scroll.scroll_64 = if (restored) |y_64| @max(y_64 + view.lanes[scroll.lane].page.padding_64, 0) else 0;
        }
    }

    /// Lane `lane` of `next` laid out at `state`'s width and scale, copying the blocks of `current`'s
    /// layout in that lane whose memo key didn't change.
    fn layoutLane(system: *TextSystem, next: *Generation, current: *const Generation, lane: Lane, state: LaneState, details: DetailsState, focus: layout.Document.Focus) LayoutError!void {
        assert(state.laid_width_px > 0 and current.sized.isSet(lane));
        try next.sizeLane(lane);
        const document = next.laneMut(lane);
        document.images = next.images;
        document.details = .{ .states = details.states[0..], .serial = details.serial };
        document.wrap_code = state.laid_wrap_code;
        const previous = current.laneDocument(lane);
        if (next.doc.source.len >= limits.layout_viewport_first_bytes_min) {
            document.layoutViewportReusing(&next.doc, system.pipeline(), state.page.content_width_64, state.laid_scale, focus, previous) catch |err| switch (err) {
                error.DocumentTooTall => {},
                error.ShapeFailed, error.TooManyGlyphs => |other| return other,
            };
        } else {
            document.layoutReusing(&next.doc, system.pipeline(), state.page.content_width_64, state.laid_scale, previous) catch |err| switch (err) {
                error.DocumentTooTall => {},
                error.ShapeFailed, error.TooManyGlyphs => |other| return other,
            };
        }
        noteLimits(&next.doc, document, state.laid_width_px);
        log.debug("new version, lane {d}: {d} of {d} top-level blocks reused", .{ lane, document.memo_hits, document.laid_count });
    }

    /// The back generation becomes the shown one, with the view's lane in its `document`.
    fn swapGenerations(view: *DocumentView) void {
        view.front ^= 1;
        view.shown().selectLane(view.lane);
    }

    /// The most views one document can have: a tab each in every window, and its place.
    pub const scroll_views_max = limits.windows_max * limits.tabs_per_window_max + 1;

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
        return view.ensureLayoutAt(system, width_px, scale, null, false, .{});
    }

    /// `ensureLayout`, with `focus` (the viewport, content coordinates) enabling viewport-first
    /// layout for documents ≥ `limits.layout_viewport_first_bytes_min` (M9 task 2), `wrap_code`
    /// (`:set wrap`, soft-wrapping code blocks) and the config's page geometry (`page_params`,
    /// startup-only). A null focus lays the whole document out (headless renders, tools and tests).
    pub fn ensureLayoutAt(view: *DocumentView, system: *TextSystem, width_px: u32, scale: f32, focus: ?layout.Document.Focus, wrap_code: bool, page_params: layout.Page.Params) LayoutError!u32 {
        assert(scale >= limits.display_scale_min and scale <= limits.display_scale_max);
        assert(view.shown().filled);
        assert(view.shownConst().lane == view.lane);
        // A lane with a layout has its arrays carved for the shown version (`showNextAll`).
        assert(view.laid_width_px == 0 or view.shownConst().sized.isSet(view.lane));
        const same = width_px == view.laid_width_px and scale == view.laid_scale and wrap_code == view.laid_wrap_code and
            std.meta.eql(page_params, view.laid_page_params);
        const failed = width_px == view.failed_width_px and scale == view.failed_scale and wrap_code == view.failed_wrap_code and
            std.meta.eql(page_params, view.failed_page_params);
        // A decode finished after the last layout (its texture or size arrived): lay out again at
        // the same width, scale and wrap. `layoutUpTo` sees the new image generation and stops reusing
        // blocks whose image boxes may have changed.
        const images_stale = view.laid_width_px > 0 and view.shownConst().document.image_generation != view.shownConst().images.generation;
        const details_stale = view.laid_width_px > 0 and view.shownConst().document.details.serial != view.details.serial;
        if ((!same and !failed) or images_stale or details_stale) {
            if (view.layoutAt(system, width_px, scale, focus, wrap_code, page_params)) {
                view.layout_error = null;
                view.failed_width_px = 0;
            } else |err| {
                if (view.laid_width_px == 0) return err;
                log.warn("cannot lay out at {d} px, scale {d}, wrap {any} ({t}): showing the layout at {d} px, scale {d}, wrap {any}", .{ width_px, scale, wrap_code, err, view.laid_width_px, view.laid_scale, view.laid_wrap_code });
                try view.layoutAt(system, view.laid_width_px, view.laid_scale, null, view.laid_wrap_code, page_params);
                view.layout_error = err;
                view.failed_width_px = width_px;
                view.failed_scale = scale;
                view.failed_wrap_code = wrap_code;
                view.failed_page_params = page_params;
            }
        }
        return view.pageHeightPx();
    }

    /// Lays the shown generation out at `width_px`, `scale`, `wrap_code` and the config's page
    /// geometry; on success they are the laid ones.
    fn layoutAt(view: *DocumentView, system: *TextSystem, width_px: u32, scale: f32, focus: ?layout.Document.Focus, wrap_code: bool, page_params: layout.Page.Params) LayoutError!void {
        const generation = view.shown();
        try generation.sizeLane(view.lane); // A lane's first layout, or its first of this version.
        generation.laneMut(view.lane).images = generation.images;
        generation.laneMut(view.lane).details = .{ .states = view.details.states[0..], .serial = view.details.serial };
        generation.laneMut(view.lane).wrap_code = wrap_code;
        const page: layout.Page = .initWith(width_px, scale, page_params);
        const viewport_first = focus != null and generation.doc.source.len >= limits.layout_viewport_first_bytes_min;
        if (viewport_first) {
            generation.document.layoutViewport(&generation.doc, system.pipeline(), page.content_width_64, scale, focus.?) catch |err| switch (err) {
                error.DocumentTooTall => {},
                error.ShapeFailed, error.TooManyGlyphs => |other| return other,
            };
        } else {
            generation.document.layout(&generation.doc, system.pipeline(), page.content_width_64, scale) catch |err| switch (err) {
                error.DocumentTooTall => {},
                error.ShapeFailed, error.TooManyGlyphs => |other| return other,
            };
        }
        noteLimits(&generation.doc, &generation.document, width_px);
        view.page = page;
        view.laid_width_px = width_px;
        view.laid_scale = scale;
        view.laid_wrap_code = wrap_code;
        view.laid_page_params = page_params;
        view.layout_serial = system.nextLayoutSerial();
    }

    /// Lays out estimated top-level blocks of the shown layout around `focus`: every block in the
    /// viewport, then up to `max_blocks` nearby ones (M9 task 2). Bumps `layout_serial` when a
    /// block was laid out (the text order and geometry can change). Returns how many blocks were
    /// laid out and how many estimates remain.
    pub fn refineViewport(view: *DocumentView, system: *TextSystem, focus: layout.Document.Focus, max_blocks: u32) LayoutError!Refinement {
        assert(view.shown().filled and view.laid_width_px > 0 and view.shownConst().lane == view.lane);
        const generation = view.shown();
        const document = &generation.document;
        if (document.estimated_count == 0) return .{};
        const result = document.refine(&generation.doc, system.pipeline(), view.page.content_width_64, view.laid_scale, focus, max_blocks) catch |err| switch (err) {
            error.DocumentTooTall => return error.ShapeFailed, // not returned by `refine` today
            error.ShapeFailed, error.TooManyGlyphs => |other| return other,
        };
        if (result.refined > 0) view.layout_serial = system.nextLayoutSerial();
        if (result.failed > 0) log.warn("{d} top-level blocks could not be refined; they keep their estimated height", .{result.failed});
        return .{ .refined = result.refined, .remaining = result.remaining, .failed = result.failed };
    }

    /// The height of the page (the laid-out blocks and the wrapper's padding), in physical px.
    pub fn pageHeightPx(view: *const DocumentView) u32 {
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
        var builtin: Palette = undefined;
        const colors = activePalette(viewport, &builtin);
        const canvas = colors[@backingInt(style.theme.Paint.bg_default)];
        return .{
            .instances = list.items(),
            .segments = list.finish(),
            .pages = .{ system.takeDirty(.mask), system.takeDirty(.color) },
            .images = viewport.image_textures,
            .image_uploads = viewport.image_uploads,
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
        shifted.images = .{};
        shifted.image_textures = &.{};
        shifted.image_uploads = &.{};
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
        var builtin: Palette = undefined;
        const colors = activePalette(viewport, &builtin);
        const top_64: i32 = @intCast(viewport.top_px * 64);
        const origin_y_64 = top_64 + view.page.padding_64 - viewport.scroll_64;
        const bottom_px: i32 = @intCast(viewport.top_px + viewport.size.height_px);
        const document = &view.shown().document;
        shortfall.glyphs_skipped = render.block_draw.drawDocument(target, document, view.page.content_x_64, origin_y_64, colors, viewport.highlights, viewport.scrolls, viewport.pan, viewport.images) catch blk: {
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
            shortfall.glyphs_skipped += render.status_draw.drawListing(target, listing, bottom_px, status.rule_px, colors, viewport.listing_highlight, viewport.listing_anchor, viewport.listing_fill) catch blk: {
                shortfall.segments_full = list.segments_dropped > 0;
                shortfall.instances_full = !shortfall.segments_full;
                break :blk 0;
            };
        };
        if (viewport.status) |status| {
            shortfall.glyphs_skipped += render.status_draw.draw(target, status, bottom_px, colors) catch blk: {
                shortfall.segments_full = list.segments_dropped > 0;
                shortfall.instances_full = !shortfall.segments_full;
                break :blk 0;
            };
        }
        if (viewport.tab_bar) |bar| {
            shortfall.glyphs_skipped += render.tab_bar_draw.draw(target, bar, colors, viewport.tab_underline) catch blk: {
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

/// The frame's colours: the configured palette when the viewport has one, else the built-in
/// GitHub palette for its scheme, converted into `builtin`.
fn activePalette(viewport: Viewport, builtin: *Palette) *const Palette {
    if (viewport.palette) |palettes| return palettes.of(viewport.scheme);
    builtin.* = convertPalette(style.theme.palette(viewport.scheme));
    return builtin;
}

/// The theme's colour for every layout paint, as the draw list stores colours.
fn convertPalette(palette: style.theme.Palette) Palette {
    var colors: Palette = undefined;
    for (palette, &colors) |from, *to| to.* = .{ .r = from.r, .g = from.g, .b = from.b, .a = from.a };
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

test "custom palette: the frame clears with the configured canvas colour" {
    var system: TextSystem = undefined;
    try system.init();
    defer system.deinit();
    var view: DocumentView = undefined;
    try view.initFromSource(std.testing.io, "one\n");
    defer view.deinit();
    _ = try view.ensureLayout(&system, 900, 1);
    var pair: style.theme.PalettePair = .{
        .light = style.theme.palette(.light),
        .dark = style.theme.palette(.dark),
    };
    pair.light[@backingInt(style.theme.Paint.bg_default)] = .{ .r = 0x12, .g = 0x34, .b = 0x56 };
    var palettes = Palettes.init(&pair);
    var instances: [2048]render.draw_list.Instance = undefined;
    var segments: [32]render.draw_list.Segment = undefined;
    var list: render.DrawList = .{ .instances = &instances, .segments = &segments };
    var shortfall: Shortfall = .{};
    const frame = view.buildFrame(&system, &list, .{
        .size = .{ .width_px = 900, .height_px = 700 },
        .scale = 1,
        .scheme = .light,
        .scroll_64 = 0,
        .palette = &palettes,
    }, &shortfall);
    try std.testing.expectEqualDeep([4]u8{ 0x12, 0x34, 0x56, 0xff }, frame.clear_srgba);
    try std.testing.expect(!shortfall.any());
}

test "custom page params: ensureLayoutAt uses the configured wrapper geometry" {
    var system: TextSystem = undefined;
    try system.init();
    defer system.deinit();
    var view: DocumentView = undefined;
    try view.initFromSource(std.testing.io, "one\n");
    defer view.deinit();
    const params: layout.Page.Params = .{
        .width_px_max = 600,
        .padding_px = 20,
        .padding_narrow_px = 8,
        .narrow_width_px_max = 400,
        .width_px_min = 200,
    };
    _ = try view.ensureLayoutAt(&system, 900, 1, null, false, params);
    try std.testing.expectEqual(@as(i32, 560 * 64), view.page.content_width_64);
    try std.testing.expectEqual(@as(i32, 20 * 64), view.page.padding_64);
    // Page params are startup-only and not a layout cache key: a fresh view gets GitHub's defaults.
    var defaults: DocumentView = undefined;
    try defaults.initFromSource(std.testing.io, "one\n");
    defer defaults.deinit();
    _ = try defaults.ensureLayout(&system, 900, 1);
    try std.testing.expectEqual(@as(i32, 810 * 64), defaults.page.content_width_64);
    try std.testing.expectEqual(@as(i32, 45 * 64), defaults.page.padding_64);
}

test "DocumentView: a page-params change lays out again at the same width and scale" {
    var system: TextSystem = undefined;
    try system.init();
    defer system.deinit();
    var view: DocumentView = undefined;
    try view.initFromSource(std.testing.io, "one\n\ntwo\n");
    defer view.deinit();
    _ = try view.ensureLayoutAt(&system, 900, 1, null, false, .{});
    const serial_before = view.layout_serial;
    const height_before = view.pageHeightPx();
    const params: layout.Page.Params = .{ .width_px_max = 560, .padding_px = 20 };
    _ = try view.ensureLayoutAt(&system, 900, 1, null, false, params);
    try std.testing.expect(view.layout_serial != serial_before);
    try std.testing.expect(view.pageHeightPx() != height_before);
    const serial_custom = view.layout_serial;
    _ = try view.ensureLayoutAt(&system, 900, 1, null, false, params);
    try std.testing.expectEqual(serial_custom, view.layout_serial);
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
    var scrolls = [_]DocumentView.LaneScroll{
        .{ .lane = 0, .scroll_64 = 0 },
        .{ .lane = 0, .scroll_64 = inside_px * 64 },
        .{ .lane = 0, .scroll_64 = (page_px - 100) * 64 },
    };
    try view.showNextAll(&system, &scrolls);
    try std.testing.expectEqual(@as(i32, 0), scrolls[0].scroll_64);
    try std.testing.expectEqual(@as(i32, (inside_px + 40) * 64), scrolls[1].scroll_64);
    try std.testing.expectEqual(@as(i32, (page_px - 100 + 40) * 64), scrolls[2].scroll_64);
}

test "each lane keeps its own layout (ADR-060): going back to a lane lays nothing out" {
    var system: TextSystem = undefined;
    try system.init();
    defer system.deinit();
    var buffer: [4096]u8 = undefined;
    var view: DocumentView = undefined;
    try view.initFromSource(std.testing.io, (Paragraphs{}).write(&buffer));
    defer view.deinit();
    const narrow_px = try view.ensureLayout(&system, 900, 1);
    const narrow_serial = view.layout_serial;
    view.selectLane(1);
    try std.testing.expectEqual(@as(u32, 0), view.laid_width_px); // Lane 1 has no layout yet.
    const wide_px = try view.ensureLayout(&system, 1125, 1.25);
    const wide_serial = view.layout_serial;
    try std.testing.expect(wide_serial != narrow_serial and wide_px != narrow_px);
    try std.testing.expectEqual(@as(u32, 900), view.laneStateOf(0).laid_width_px);
    // Back to lane 0: its layout, serial and page are as they were, and nothing is laid out again.
    view.selectLane(0);
    try std.testing.expectEqual(narrow_px, try view.ensureLayout(&system, 900, 1));
    try std.testing.expectEqual(narrow_serial, view.layout_serial);
    try std.testing.expectEqual(@as(f32, 1), view.shown().document.scale);
    view.selectLane(1);
    try std.testing.expectEqual(wide_px, try view.ensureLayout(&system, 1125, 1.25));
    try std.testing.expectEqual(wide_serial, view.layout_serial);
    try std.testing.expectEqual(@as(f32, 1.25), view.shown().document.scale);
}

test "clearLayouts drops every lane layout and keeps the IR" {
    var system: TextSystem = undefined;
    try system.init();
    defer system.deinit();
    var view: DocumentView = undefined;
    try view.initFromSource(std.testing.io, "one\n\ntwo\n\nthree");
    defer view.deinit();
    const blocks_before = view.shown().doc.blocks.len;
    _ = try view.ensureLayout(&system, 900, 1);
    view.selectLane(1);
    _ = try view.ensureLayout(&system, 1125, 1.25);
    view.selectLane(0);
    try std.testing.expect(view.shown().filled);
    view.clearLayouts();
    try std.testing.expectEqual(@as(u32, 0), view.laid_width_px);
    for (view.lanes) |state| try std.testing.expectEqual(@as(u32, 0), state.laid_width_px);
    try std.testing.expect(view.shown().filled);
    try std.testing.expectEqual(blocks_before, view.shown().doc.blocks.len);
    _ = try view.ensureLayout(&system, 900, 1);
    try std.testing.expectEqual(@as(u32, 900), view.laid_width_px);
}

/// Where paragraph `index` starts in lane `lane` of the shown layout, scrolled `into_px` into it.
fn paragraphScroll(view: *const DocumentView, lane: Lane, index: u32, into_px: i32) i32 {
    const document = view.shownConst().laneDocument(lane);
    return document.laid[index].top_64 + view.laneStateOf(lane).page.padding_64 + into_px * 64;
}

test "a new version lays out every lane, memo-copied from its own, and each scroll follows its block there" {
    var system: TextSystem = undefined;
    try system.init();
    defer system.deinit();
    var buffer: [4096]u8 = undefined;
    var view: DocumentView = undefined;
    try view.initFromSource(std.testing.io, (Paragraphs{}).write(&buffer));
    defer view.deinit();
    _ = try view.ensureLayout(&system, 900, 1);
    view.selectLane(1);
    _ = try view.ensureLayout(&system, 1125, 1.25);
    view.selectLane(0);
    const serials = [2]u32{ view.laneStateOf(0).layout_serial, view.laneStateOf(1).layout_serial };
    var scrolls = [_]DocumentView.LaneScroll{
        .{ .lane = 0, .scroll_64 = paragraphScroll(&view, 0, 20, 5) },
        .{ .lane = 1, .scroll_64 = paragraphScroll(&view, 1, 20, 7) },
        .{ .lane = 2, .scroll_64 = 777 }, // A lane without a layout: left alone.
    };
    var parse_arena: core.BoundedArena = try .init(limits.parse_arena_bytes);
    defer parse_arena.deinit();
    try view.back().loadBytes(std.testing.io, (Paragraphs{ .insert = "New.\n\n", .insert_at = 3 }).write(&buffer), &parse_arena);
    try view.showNextAll(&system, &scrolls);
    // Paragraph 20 is block 21 now, in both lanes, each at its own width and scale.
    try std.testing.expectEqual(paragraphScroll(&view, 0, 21, 5), scrolls[0].scroll_64);
    try std.testing.expectEqual(paragraphScroll(&view, 1, 21, 7), scrolls[1].scroll_64);
    try std.testing.expectEqual(@as(i32, 777), scrolls[2].scroll_64);
    for ([_]Lane{ 0, 1 }, serials) |lane, serial_before| {
        try std.testing.expectEqual(@as(u32, 40), view.shownConst().laneDocument(lane).memo_hits);
        try std.testing.expect(view.laneStateOf(lane).layout_serial > serial_before);
    }
    try std.testing.expect(view.laneStateOf(0).layout_serial != view.laneStateOf(1).layout_serial);
    // The view's lane is still 0, its layout in `document`.
    try std.testing.expectEqual(@as(Lane, 0), view.lane);
    try std.testing.expectEqual(@as(u32, 900), view.laid_width_px);
    try std.testing.expectEqual(@as(f32, 1), view.shown().document.scale);
    try std.testing.expectEqual(@as(u32, 0), view.laneStateOf(2).laid_width_px);
}

test "a scroll converts between lanes on the block at the top, in proportion inside it (M4 task 5d-2)" {
    var system: TextSystem = undefined;
    try system.init();
    defer system.deinit();
    var buffer: [4096]u8 = undefined;
    var view: DocumentView = undefined;
    try view.initFromSource(std.testing.io, (Paragraphs{}).write(&buffer));
    defer view.deinit();
    _ = try view.ensureLayout(&system, 900, 1);
    view.selectLane(1);
    _ = try view.ensureLayout(&system, 450, 1.25); // Narrower and bigger: paragraphs wrap more.
    // A block's top goes to the same block's top; the page's top stays the top.
    for ([_]u32{ 0, 7, 20 }) |index| {
        try std.testing.expectEqual(paragraphScroll(&view, 1, index, 0), view.convertScroll(0, 1, paragraphScroll(&view, 0, index, 0)).?);
        try std.testing.expectEqual(paragraphScroll(&view, 0, index, 0), view.convertScroll(1, 0, paragraphScroll(&view, 1, index, 0)).?);
    }
    try std.testing.expectEqual(@as(?i32, 0), view.convertScroll(0, 1, 0));
    // Halfway into paragraph 7 in lane 0 is halfway into it in lane 1.
    const document_0 = view.shownConst().laneDocument(0);
    const document_1 = view.shownConst().laneDocument(1);
    const half_0 = @divTrunc(document_0.laid[7].height_64, 2);
    const converted = view.convertScroll(0, 1, paragraphScroll(&view, 0, 7, 0) + half_0).?;
    const into_1 = converted - paragraphScroll(&view, 1, 7, 0);
    try std.testing.expect(@abs(into_1 - @divTrunc(document_1.laid[7].height_64, 2)) <= 1);
    try std.testing.expect(document_1.laid[7].height_64 > document_0.laid[7].height_64);
    // The same lane, unchanged; a lane without a layout: no answer.
    try std.testing.expectEqual(@as(?i32, 1234), view.convertScroll(1, 1, 1234));
    try std.testing.expectEqual(@as(?i32, null), view.convertScroll(0, 2, 1234));
}

test "a released lane isn't laid out by a new version, and is laid out again when a window uses it" {
    var system: TextSystem = undefined;
    try system.init();
    defer system.deinit();
    var buffer: [4096]u8 = undefined;
    var view: DocumentView = undefined;
    try view.initFromSource(std.testing.io, (Paragraphs{}).write(&buffer));
    defer view.deinit();
    _ = try view.ensureLayout(&system, 900, 1);
    view.selectLane(3);
    _ = try view.ensureLayout(&system, 600, 1);
    view.selectLane(0);
    view.releaseLane(3);
    try std.testing.expectEqual(@as(u32, 0), view.laneStateOf(3).laid_width_px);
    var parse_arena: core.BoundedArena = try .init(limits.parse_arena_bytes);
    defer parse_arena.deinit();
    const after: Paragraphs = .{ .append = " More", .append_to = 5 };
    try view.back().loadBytes(std.testing.io, after.write(&buffer), &parse_arena);
    _ = try view.showNext(&system, 0);
    try std.testing.expect(!view.shownConst().sized.isSet(3)); // Not laid out with the new version.
    // Used again: carved for this version and laid out in full, as a fresh document would be.
    view.selectLane(3);
    const height_px = try view.ensureLayout(&system, 600, 1);
    var fresh: DocumentView = undefined;
    try fresh.initFromSource(std.testing.io, after.write(&buffer));
    defer fresh.deinit();
    try std.testing.expectEqual(try fresh.ensureLayout(&system, 600, 1), height_px);
    try std.testing.expectEqual(@as(u32, 0), view.shown().document.memo_hits);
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

test "viewport-first layout: ensureLayoutAt estimates, refineViewport completes and bumps the serial" {
    var system: TextSystem = undefined;
    try system.init();
    defer system.deinit();
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(std.testing.allocator);
    var index: u32 = 0;
    while (source.items.len < limits.layout_viewport_first_bytes_min + 8 * 1024) : (index += 1) {
        var line: [512]u8 = undefined;
        const paragraph = try std.fmt.bufPrint(&line, "Paragraph {d}. The quick brown fox jumps over the lazy dog while a markdown reader lays out the visible viewport first and estimates the heights of the blocks far above and below, refining them in the background as the reader scrolls through a large document. {d}\n\n", .{ index, index });
        try source.appendSlice(std.testing.allocator, paragraph);
    }
    var view: DocumentView = undefined;
    try view.initFromSource(std.testing.io, source.items);
    defer view.deinit();
    const focus: layout.Document.Focus = .{ .top_64 = 0, .height_64 = 800 * 64 };
    _ = try view.ensureLayoutAt(&system, 900, 1, focus, false, .{});
    const document = &view.shown().document;
    try std.testing.expect(document.viewport_first);
    try std.testing.expect(document.estimated_count > 0);
    try std.testing.expect(!document.laid[0].estimated);
    const serial = view.layout_serial;
    var rounds: u32 = 0;
    while (view.shownConst().document.estimated_count > 0) : (rounds += 1) {
        try std.testing.expect(rounds < 10_000);
        const refined = try view.refineViewport(&system, focus, 256);
        try std.testing.expect(refined.refined > 0 or refined.remaining == 0);
    }
    try std.testing.expectEqual(@as(u32, 0), view.shownConst().document.estimated_count);
    try std.testing.expect(view.layout_serial != serial);
}

test "a failed layout keeps the last good one on screen and says why" {
    const log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = log_level;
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
