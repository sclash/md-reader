//! Block layout (DESIGN §6): the IR → boxes, decoration rects and laid-out text, in physical
//! 1/64 px with Chrome's rounding (`units.zig`). Pure data plane: reads the IR and the text
//! pipeline, writes its own arrays; never reads colours (fragments name a `Paint`).
//!
//! Each top-level block is laid out relative to its own top-left (x from the content box's left
//! edge), so it can be reused when it didn't change (M3's memo by block key): only its `top_64`, a
//! prefix sum over the blocks before it, moves. Inside, a block's children stack with CSS margin
//! collapsing (siblings take the larger margin; a margin passes through a parent with no padding or
//! border on that side; GitHub zeroes the first child's top and the last child's bottom margin in
//! the document, quotes and alerts).
//!
//! Task 5a lays out paragraphs, headings, hr and blockquotes exactly, 5c lists (markers, tight and
//! loose items, task checkboxes), 5d code blocks (`white-space: pre`, clipped: `Clip`), alerts and
//! footnotes; tables and HTML blocks get plain stand-ins (their text, stacked, roughly boxed) until
//! task 5e and M5.
//!
//! Memory: one `BoundedArena` per document, reserved by `init` from the IR (every array's bound is
//! computed there) and committed on touch. `layout` reuses the arrays: nothing allocates after
//! `init`. Fault model: a document taller than `limits.layout_height_px_max` stops at the top-level
//! block that would pass it (`error.DocumentTooTall`); the blocks before it stay laid out
//! (`laid_count`). Containers deeper than `limits.layout_nesting_max` are laid out flat.
const std = @import("std");
const builtin = @import("builtin");
const limits = @import("limits");
const core = @import("core");
const md = @import("md");
const text = @import("text");
const fonts = @import("fonts");
const style = @import("style");
const units_zig = @import("units.zig");
const inline_ = @import("inline.zig");
const fragments = @import("fragments.zig");
const images = @import("images.zig");
const math_engine = @import("math");
const diagram = @import("diagram");
const syntax = @import("syntax.zig");
const marker = @import("marker.zig");
const hints = @import("hints.zig");
const table = @import("table.zig");

/// Why a math expression was refused (re-exported for the status line's checks).
pub const MathErrorKind = inline_.MathErrorKind;

const assert = std.debug.assert;
const lines = text.lines;
const ir = md.ir;
const metrics = style.metrics;
pub const Paint = style.theme.Paint;
const Units = units_zig.Units;

/// A laid-out IR block's border box, relative to its top-level block.
pub const Box = struct {
    block: u32,
    /// 0 for the top-level block, +1 per level below it.
    depth: u16,
    x_64: i32,
    y_64: i32,
    width_64: i32,
    height_64: i32,
    /// Its text fragment (index into `Document.texts`), or `ir.none`.
    text: u32 = ir.none,
    /// An alert's title row (GitHub's `p.markdown-alert-title`), which has no IR block of its own:
    /// `block` is the alert.
    alert_title: bool = false,
};

/// No diagram in the layout (`Rect.diagram`, `Text.diagram`): every other primitive.
pub const no_diagram: u32 = std.math.maxInt(u32);

/// A Mermaid diagram that rendered a scene (M8, DESIGN §13), relative to its top-level block.
/// Its viewport is `x_64/y_64/width_64/height_64` (the column, clipped by `clip`); its scene is
/// `content_width_64 × content_height_64` at 1×. Pan/zoom mode (ADR-087) scales and moves the
/// primitives tagged with its index in `Document.diagrams` inside that viewport.
pub const Diagram = struct {
    /// Its IR block (a `.diagram` fence that rendered; fallbacks to source are not recorded).
    block: u32,
    /// The top-level block's memo key: pan/zoom state follows the diagram across layouts.
    top_key: u64,
    /// Its viewport's scroll container (`Document.clips`).
    clip: u32,
    x_64: i32,
    y_64: i32,
    width_64: i32,
    height_64: i32,
    content_width_64: i32,
    content_height_64: i32,
};

/// A filled rectangle (backgrounds, borders, rules, decoration lines, bullets, checkboxes),
/// relative to its top-level block. Drawn with its edges rounded to pixels, as Chrome snaps boxes
/// when painting.
pub const Rect = struct {
    x_64: i32,
    y_64: i32,
    width_64: i32,
    height_64: i32,
    fill: Paint,
    /// A colour outside the theme palette (a math rule under `\color`); null: `fill`.
    fill_color: ?style.theme.Rgba8 = null,
    /// Clamped to half the shorter side when drawn, so a large radius makes an ellipse (a disc).
    radius_64: i32 = 0,
    /// Which corners `radius_64` rounds (a wrapped code span's fragments are square inside).
    corners: Corners = .{},
    /// A border inside the edge (`.ring`: centred on it), in `border_paint`.
    border_64: i32 = 0,
    border_paint: Paint = .border_default,
    /// A colour outside the theme palette (a Mermaid class/style): overrides `border_paint`.
    border_color: ?style.theme.Rgba8 = null,
    /// Multiplies the resolved fill's alpha (a pie slice's 0.7 opacity; 255 keeps it).
    fill_alpha: u8 = 255,
    /// Multiplies the resolved border's alpha.
    border_alpha: u8 = 255,
    /// A diagram edge or arrowhead, rotated about its box's center (radians, y down). Zero for
    /// every other rect.
    rotation: f32 = 0,
    /// A pie sector: its start and sweep (radians, clockwise from 12 o'clock) within the quad's
    /// inscribed circle (`radius_64`).
    arc_start: f32 = 0,
    arc_sweep: f32 = 0,
    shape: Shape = .box,
    /// The scroll container that clips it (`Document.clips`), or `Text.no_clip`: a table's
    /// backgrounds, borders and inline rects.
    clip: u32 = Text.no_clip,
    /// The Mermaid diagram it belongs to (`Document.diagrams`), or `no_diagram`.
    diagram: u32 = no_diagram,
    /// The top (from its top-level block, as `y_64`) of the box whose rounding moves the rect as
    /// it moves text (ADR-034): a line-through follows the text it is painted on (ADR-036).
    /// `no_snap`: none.
    snap_top_64: i32 = no_snap,

    pub const no_snap = std.math.minInt(i32);
};

pub const Shape = enum(u8) {
    /// A rectangle, rounded by `radius_64`.
    box,
    /// An ellipse's outline (a circle bullet): Skia strokes the snapped rect's inscribed ellipse
    /// with `border_64`, centred on it; nothing inside.
    ring,
    /// A task checkbox's border box, painted by Chrome's native theme (`render/block_draw.zig`:
    /// whole CSS px, the `control_*` paints, a check mark when checked).
    checkbox_unchecked,
    checkbox_checked,
    /// An alert's octicon (`text.octicons.Icon`, same order), drawn from the mask atlas in `fill`.
    icon_info,
    icon_light_bulb,
    icon_report,
    icon_alert,
    icon_stop,
    /// Mermaid flowchart shapes (M8), painted by the quad shader's SDF branches.
    diagram_diamond,
    diagram_hexagon,
    diagram_parallelogram,
    diagram_parallelogram_alt,
    diagram_trapezoid,
    diagram_trapezoid_alt,
    diagram_ellipse,
    diagram_triangle,
    /// A pie sector (M8 task 8b): `Rect.arc_start`/`arc_sweep`, painted by the shader's sector SDF.
    diagram_sector,

    pub fn icon(of: text.octicons.Icon) Shape {
        return @fromBackingInt(@intCast(@backingInt(Shape.icon_info) + @backingInt(of)));
    }

    /// The octicon this shape draws, if it is one.
    pub fn octicon(shape: Shape) ?text.octicons.Icon {
        const index = @backingInt(shape);
        if (index < @backingInt(Shape.icon_info)) return null;
        return @fromBackingInt(@intCast(index - @backingInt(Shape.icon_info)));
    }
};

pub const Corners = packed struct(u4) {
    top_left: bool = true,
    top_right: bool = true,
    bottom_right: bool = true,
    bottom_left: bool = true,
};

pub const Fragment = fragments.Fragment;

/// A scroll container (a code block: `overflow: auto`), relative to its top-level block: its
/// padding box, which clips the texts that point at it. Chrome clips to the box snapped to pixels.
pub const Clip = struct {
    x_64: i32,
    y_64: i32,
    width_64: i32,
    height_64: i32,
    /// Its content's width, its padding included (Chrome's scrollable overflow): what M4's
    /// horizontal scroll can reach. At least `width_64`.
    scroll_width_64: i32,

    /// How far it scrolls sideways: its scroll width past its box (0: it fits).
    pub fn scrollMax64(clip: Clip) i32 {
        assert(clip.scroll_width_64 >= clip.width_64);
        return clip.scroll_width_64 - clip.width_64;
    }
};

/// A scroll container scrolled sideways (M4 task 3b, DESIGN §9): `Document.clips[clip]`'s content
/// moves left by `offset_64` (0 ≤ offset ≤ `Clip.scrollMax64`). The view owns them; drawing and
/// hint targets read them.
pub const ClipScroll = struct {
    clip: u32,
    offset_64: i32,

    /// The offset of `clip` in `scrolls` (≤ `limits.hscroll_blocks_max`: a linear scan), 0 if
    /// it isn't scrolled or is `Text.no_clip`.
    pub fn offsetOf(scrolls: []const ClipScroll, clip: u32) i32 {
        if (clip == Text.no_clip) return 0;
        for (scrolls) |scroll| {
            if (scroll.clip == clip) return scroll.offset_64;
        }
        return 0;
    }
};

/// One leaf block's lines, placed at (x, y) relative to its top-level block. The ranges index the
/// document's glyph/run/line arrays; inside, lines and runs index the block's own glyphs and runs
/// (`Document.paragraph` slices them back). Each run's `tag` is its `Paint`.
pub const Text = struct {
    x_64: i32,
    y_64: i32,
    glyph_start: u32,
    glyph_end: u32,
    run_start: u32,
    run_end: u32,
    line_start: u32,
    line_end: u32,
    height_64: i32,
    /// Its inline elements' fragments (`Document.fragments`), in document order.
    fragment_start: u32,
    fragment_end: u32,
    /// A list item's marker ("1. "), not a block's text: no box points at it.
    marker: bool = false,
    /// The scroll container that clips it (`Document.clips`), or `no_clip`.
    clip: u32 = no_clip,
    /// The Mermaid diagram it belongs to (`Document.diagrams`), or `no_diagram`.
    diagram: u32 = no_diagram,
    /// Its rendered text (`Document.chars`): the bytes its glyphs' `cluster`s index. Search reads
    /// it, and from M4 task 4 so does yanking (DESIGN §6 "Text positions").
    char_start: u32 = 0,
    char_end: u32 = 0,
    /// The box whose text it is (`Box.text` points back): which IR block it renders, as a copy
    /// needs it (M4 task 4b). `ir.none` for a marker, which no box owns.
    box: u32 = ir.none,

    pub const no_clip: u32 = ir.none;
};

/// A top-level block: where it sits in the document and its slices of the fragment arrays
/// (`from.boxes..to.boxes`, and so on for every array). Everything in those slices is relative to
/// the block's top-left, so the next layout of an edited document copies it when `key` is
/// unchanged (`Document.copyLaid`), and only `top_64` moves.
pub const Laid = struct {
    block: u32,
    /// The IR's memo key of `block` (DESIGN §4.5).
    key: u64,
    /// Its border box's top, from the top of the document's content box.
    top_64: i32,
    height_64: i32,
    from: Counts,
    to: Counts,
    /// The IR's link, run and image counts before this block (`ir.TopMark`) when it was laid
    /// out: its fragments' keys hold IR link, run or image indices (`Fragment.key`), which a copy
    /// into a document edited above it moves by the difference, as it moves `Box.block`.
    links_base: u32 = 0,
    runs_base: u32 = 0,
    images_base: u32 = 0,
    /// True while this top-level block is not laid out yet (viewport-first, M9 task 2):
    /// `height_64` is an estimate and its slices into the layout arrays are empty. `refine` clears
    /// it, lays the block out and recomputes the prefix-sum tops.
    estimated: bool = false,
    /// The collapsed margins the top-level stacking adds above and below this block (`edgeMargins`),
    /// kept so refining a block out of order can recompute every later `top_64`.
    margin_top_64: i32 = 0,
    margin_bottom_64: i32 = 0,
};

/// How much of each layout array is used: the document's running totals, and the marks a block's
/// slices start and end at.
pub const Counts = struct {
    boxes: u32 = 0,
    rects: u32 = 0,
    texts: u32 = 0,
    glyphs: u32 = 0,
    runs: u32 = 0,
    lines: u32 = 0,
    fragments: u32 = 0,
    clips: u32 = 0,
    /// Mermaid diagrams rendered with a scene (`Document.diagrams`).
    diagrams: u32 = 0,
    chars: u32 = 0,
    /// Rects `fragments.emit` pushed (code backgrounds, decorations).
    inline_rects: u32 = 0,
    /// Refused math expressions' source ranges (`Document.math_errors`).
    math_errors: u32 = 0,
    /// Tables and code blocks wider than `limits.layout_height_px_max` (`too_wide_count`).
    too_wide: u32 = 0,

    /// `to − from`, field by field.
    fn minus(to: Counts, from: Counts) Counts {
        var difference: Counts = .{};
        inline for (@typeInfo(Counts).@"struct".field_names) |name| {
            assert(@field(to, name) >= @field(from, name));
            @field(difference, name) = @field(to, name) - @field(from, name);
        }
        return difference;
    }

    fn plus(a: Counts, b: Counts) Counts {
        var sum: Counts = .{};
        inline for (@typeInfo(Counts).@"struct".field_names) |name| @field(sum, name) = @field(a, name) + @field(b, name);
        return sum;
    }
};

/// The CSS properties children inherit.
const Inherited = struct {
    paint: Paint = .fg_default,
    font_css_px: f32 = metrics.body.size_px,
    line_height: f32 = metrics.body.line_height,
};

/// One block's box model, resolved (DESIGN §6 metrics).
const BoxStyle = struct {
    margin_top_64: i32 = 0,
    margin_bottom_64: i32 = 0,
    padding_top_64: i32 = 0,
    padding_bottom_64: i32 = 0,
    padding_left_64: i32 = 0,
    padding_right_64: i32 = 0,
    border_top_64: i32 = 0,
    border_left_64: i32 = 0,
    border_bottom_64: i32 = 0,
    border_paint: Paint = .border_default,
    background: ?Paint = null,
    radius_64: i32 = 0,
    /// GitHub's `>:first-child { margin-top: 0 }` / `>:last-child { margin-bottom: 0 }`.
    zero_child_edges: bool = false,
    /// What the children (or the inline content) inherit.
    inherited: Inherited,
    /// A leaf block's text style (null: a container, or a leaf without text like hr).
    content: ?inline_.Style = null,
    /// A leaf without text and with a fixed content height (hr).
    fixed_height_64: ?i32 = null,
    fixed_fill: Paint = .border_default,
};

/// A view's `<details>` toggles (M5 task 4): one byte per `ir.Doc.details` entry (0 = the
/// element's own `open`, 1 = open, 2 = closed). `serial` changes with a toggle, so a layout
/// doesn't reuse blocks laid out under another state.
pub const Details = struct {
    states: []const u8 = &.{},
    serial: u32 = 0,

    pub fn isOpen(details: Details, doc: *const ir.Doc, block: u32) bool {
        if (doc.detailsOrdinal(block)) |ordinal| {
            if (ordinal < details.states.len) switch (details.states[ordinal]) {
                1 => return true,
                2 => return false,
                else => {},
            };
        }
        return doc.blocks.items(.attr)[block] != 0;
    }
};

pub const Document = struct {
    /// A refused math expression: its text and the byte range of the source drawn there (`Text`'s
    /// bytes), for the status line when the caret is in it.
    pub const MathError = struct { text: u32, start: u32, end: u32, kind: inline_.MathErrorKind };

    arena: core.BoundedArena,
    /// The view's `<details>` state this layout was made with (see `Details`).
    details: Details = .{},
    /// The IR's block count at `init`: `layout` takes that same IR (its arrays are sized for it).
    ir_blocks: usize = 0,
    inline_scratch: inline_.Scratch,
    lines_scratch: lines.Buffers,
    /// The label of an image placeholder (M5 task 1b): alt text, source, reason. `inline.assemble`
    /// measures it and `layoutInline` lays it out; `Sizes.longest` bounds it.
    label_text: []u8 = &.{},
    /// The math engine's scratch (M7): parser nodes reused per expression, and every expression's
    /// box tree and flat items in the last `assemble`. `layoutInline` fills it, `placeMath` reads it.
    math_scratch: inline_.MathScratch,
    /// Mermaid's parser/layout/scene scratch (M8), allocated only when the IR has a diagram.
    diagram_workspace: ?diagram.Workspace = null,
    /// Diagrams rendered with a scene by this layout (bounded by `limits.diagrams_per_doc_max`;
    /// later fences fall back to their source, like an unsupported type).
    diagram_count: u32 = 0,
    /// Refused math expressions of the shown layout, in walk order (`Counts.math_errors` of them).
    math_errors: []MathError,
    /// The image sizes of the last layout; the app fills it (M5 tasks 1c and 3).
    images: images.Table = .{},
    /// `images.generation` at the last layout: a layout reuses another's blocks only at the same
    /// value, so a finished decode re-lays out the blocks that show the image.
    image_generation: u32 = 0,
    boxes: []Box,
    rects: []Rect,
    texts: []Text,
    glyphs: []lines.Glyph,
    runs: []lines.Run,
    lines: []lines.Line,
    fragments: []Fragment,
    clips: []Clip,
    /// Mermaid diagrams rendered with a scene (`limits.diagrams_per_doc_max`).
    diagrams: []Diagram,
    /// Every text's rendered bytes (`Text.char_start..char_end`), ≤ `Sizes.bytes`.
    chars: []u8,
    laid: []Laid,
    /// Table scratch, one entry per column of the widest table (`Sizes.columns`; marks one more).
    column_mins: []i32,
    column_maxes: []i32,
    column_widths: []i32,
    cell_heights: []i32,
    cell_marks: []Counts,
    /// The share of `rects` inline boxes may take (`Sizes.rectsMax`).
    inline_rects_max: u32,
    counts: Counts = .{},
    /// Top-level blocks laid out by the last `layout`, from the first: all of them unless it failed.
    laid_count: u32 = 0,
    /// True when this layout is viewport-first (M9 task 2): top-level blocks away from the
    /// viewport are `estimated` until background `refine` lays them out.
    viewport_first: bool = false,
    /// Top-level blocks of `laid` that are still estimates (`Laid.estimated`).
    estimated_count: u32 = 0,
    /// Top-level blocks whose refinement failed (a block the layout engine refused); left with
    /// their estimated height and empty slices, and counted in `refine_failed_count`.
    refine_failed_count: u32 = 0,
    /// Scratch for `compactTexts` (viewport-first documents only): reorders `texts` back into
    /// document order after blocks are refined out of order. Empty for small documents.
    text_scratch: []Text = &.{},
    /// Of the laid-out blocks, from the first's top to the last's bottom.
    height_64: i32 = 0,
    /// The display scale of the last `layout` (Chrome paints native controls in CSS px).
    scale: f32 = 1,
    /// The content width of the last `layout`; 0 before the first one.
    width_64: i32 = 0,
    /// `:set wrap`: code blocks soft-wrap at the content width instead of extending their clip's
    /// scroll width. The caller sets this before a layout; a reuse requires the same value.
    wrap_code: bool = false,
    /// The laid blocks by key: open addressing, linear probing, a power of two at least twice
    /// `laid.len`; a slot holds a `laid` index + 1 (0: empty). Filled as blocks are laid out, so
    /// the next layout of an edited document finds its unchanged blocks here (`findLaid`).
    memo_slots: []u32,
    /// Top-level blocks the last `layout` copied from the previous one instead of laying out.
    memo_hits: u32 = 0,
    /// Tests only: the next this many layouts fail with `TooManyGlyphs` (a failure no small input
    /// provokes; the app's "keep the last good layout" path is tested with it).
    test_failures: if (builtin.is_test) u32 else void = if (builtin.is_test) 0 else {},
    /// Tables and code blocks of the last `layout` wider than `limits.layout_height_px_max` px:
    /// a table's columns are cut to fit it, a code line wraps at it. The view reports them (a
    /// limit is never silent; M2 review).
    too_wide_count: u32 = 0,
    /// The hint labels' letters at this layout's scale (M4 task 3, `hints.zig`).
    hint_letters: hints.Letters = .{},

    pub const InitError = core.BoundedArena.InitError || error{ArenaCapacity};
    pub const LayoutError = error{ ShapeFailed, TooManyGlyphs, DocumentTooTall };

    /// Reserves everything `layout` will need for `doc` (later layouts must pass the same IR).
    /// The reservation is rounded up to a power of two (address space only), so `reinit` keeps
    /// it while an edited document grows a little.
    pub fn init(doc: *const ir.Doc) InitError!Document {
        const sizes: Sizes = .of(doc);
        var arena: core.BoundedArena = try .init(std.math.ceilPowerOfTwoAssert(usize, sizes.reserveBytes()));
        errdefer arena.deinit();
        return carve(arena, sizes, doc);
    }

    /// `init` for a new IR (a new version of the document), keeping the arena and its touched
    /// pages if the IR fits its reservation: the next layout writes pages that are already there,
    /// not ≈ 900 fresh ones (≈ 1.6 ms of page faults per edit on 200 KB, ADR-045). Else a new
    /// reservation. Every array is carved again: nothing of the previous layout survives.
    pub fn reinit(document: *Document, doc: *const ir.Doc) InitError!void {
        const image_table = document.images;
        const sizes: Sizes = .of(doc);
        if (!document.reinitKeeps(doc)) {
            document.deinit();
            document.* = try .init(doc);
            document.images = image_table;
            return;
        }
        var arena = document.arena;
        arena.reset(arena.usedBytes());
        document.* = carve(arena, sizes, doc) catch |err| {
            arena.deinit();
            document.* = undefined;
            return err;
        };
        document.images = image_table;
    }

    /// Whether `reinit(doc)` keeps the arena (`doc` fits its reservation).
    pub fn reinitKeeps(document: *const Document, doc: *const ir.Doc) bool {
        return Sizes.of(doc).reserveBytes() <= document.arena.capacityBytes();
    }

    /// Lays the arrays for `sizes` out in `arena` (empty), which the document then owns.
    fn carve(arena_in: core.BoundedArena, sizes: Sizes, doc: *const ir.Doc) error{ArenaCapacity}!Document {
        assert(arena_in.usedBytes() == 0);
        var arena = arena_in;
        const allocator = arena.allocator();
        var document: Document = .{
            .arena = undefined,
            .ir_blocks = doc.blocks.len,
            .inline_scratch = .{
                .text = allocator.alloc(u8, sizes.longest) catch return error.ArenaCapacity,
                .spans = allocator.alloc(lines.Span, sizes.longest) catch return error.ArenaCapacity,
                .infos = allocator.alloc(inline_.Info, sizes.longest) catch return error.ArenaCapacity,
                .math_errors = allocator.alloc(inline_.MathErrorRange, @max(sizes.math_boxes, 1)) catch return error.ArenaCapacity,
            },
            .lines_scratch = lines.Buffers.init(allocator, sizes.longest, sizes.paragraphGlyphsMax()) catch return error.ArenaCapacity,
            .label_text = allocator.alloc(u8, sizes.longest) catch return error.ArenaCapacity,
            .math_scratch = .{
                .nodes = allocator.alloc(math_engine.parser.Node, limits.math_nodes_max) catch return error.ArenaCapacity,
                .items = allocator.alloc(math_engine.Item, @max(sizes.math_items, 1)) catch return error.ArenaCapacity,
                .text = allocator.alloc(u8, limits.math_text_bytes_max) catch return error.ArenaCapacity,
                .boxes = allocator.alloc(math_engine.Result, @max(sizes.math_boxes, 1)) catch return error.ArenaCapacity,
                .math_errors = allocator.alloc(inline_.MathErrorRange, @max(sizes.math_boxes, 1)) catch return error.ArenaCapacity,
            },
            .math_errors = allocator.alloc(MathError, @max(sizes.math_boxes, 1)) catch return error.ArenaCapacity,
            .diagram_workspace = if (sizes.diagrams > 0) diagram.Workspace.init(allocator) catch return error.ArenaCapacity else null,
            .boxes = allocator.alloc(Box, sizes.boxesMax()) catch return error.ArenaCapacity,
            .rects = allocator.alloc(Rect, sizes.rectsMax()) catch return error.ArenaCapacity,
            .texts = allocator.alloc(Text, sizes.texts) catch return error.ArenaCapacity,
            .glyphs = allocator.alloc(lines.Glyph, sizes.glyphsMax()) catch return error.ArenaCapacity,
            .runs = allocator.alloc(lines.Run, sizes.runsMax()) catch return error.ArenaCapacity,
            .lines = allocator.alloc(lines.Line, sizes.glyphsMax()) catch return error.ArenaCapacity,
            .fragments = allocator.alloc(Fragment, sizes.fragmentsMax()) catch return error.ArenaCapacity,
            .clips = allocator.alloc(Clip, sizes.clips) catch return error.ArenaCapacity,
            .diagrams = allocator.alloc(Diagram, @max(sizes.diagrams, 1)) catch return error.ArenaCapacity,
            .chars = allocator.alloc(u8, @intCast(sizes.bytes)) catch return error.ArenaCapacity,
            .inline_rects_max = @intCast(4 * sizes.decoratedRunsMax()),
            .laid = allocator.alloc(Laid, sizes.blocks) catch return error.ArenaCapacity,
            .memo_slots = allocator.alloc(u32, std.math.ceilPowerOfTwoAssert(u32, 2 * sizes.blocks)) catch return error.ArenaCapacity,
            .text_scratch = allocator.alloc(Text, sizes.texts) catch return error.ArenaCapacity,
            .column_mins = allocator.alloc(i32, sizes.columns) catch return error.ArenaCapacity,
            .column_maxes = allocator.alloc(i32, sizes.columns) catch return error.ArenaCapacity,
            .column_widths = allocator.alloc(i32, sizes.columns) catch return error.ArenaCapacity,
            .cell_heights = allocator.alloc(i32, sizes.columns) catch return error.ArenaCapacity,
            .cell_marks = allocator.alloc(Counts, sizes.columns + 1) catch return error.ArenaCapacity,
        };
        document.arena = arena;
        return document;
    }

    pub fn deinit(document: *Document) void {
        document.arena.deinit();
        document.* = undefined;
    }

    pub fn topLevelCount(doc: *const ir.Doc) u32 {
        if (doc.blocks.len == 0) return 0;
        var count: u32 = 0;
        var child = doc.blocks.items(.first_child)[0];
        while (child != ir.none) : (child = doc.blocks.items(.next_sibling)[child]) count += 1;
        return count;
    }

    /// The memo key of `doc`'s top-level block that holds `index` (diagrams may be nested in a
    /// quote or a list item, whose own blocks carry no key).
    fn topLevelKey(doc: *const ir.Doc, index: u32) u64 {
        var at = index;
        while (doc.blocks.items(.parent)[at] != 0) at = doc.blocks.items(.parent)[at];
        return doc.blocks.items(.key)[at];
    }

    /// Lays `doc` out at `width_64` (the content box, physical 1/64 px), stacking the top-level
    /// blocks from y = 0, up to `limits.layout_height_px_max`.
    pub fn layout(document: *Document, doc: *const ir.Doc, pipeline: lines.Pipeline, width_64: i32, scale: f32) LayoutError!void {
        return document.layoutUpTo(doc, pipeline, width_64, scale, limits.layout_height_px_max, null);
    }

    /// `layout`, copying every top-level block whose memo key `previous` (another document's
    /// last layout, at the same width and scale) holds instead of laying it out (DESIGN §4.5). At
    /// another width or scale, nothing is reused. `previous` is only read.
    pub fn layoutReusing(document: *Document, doc: *const ir.Doc, pipeline: lines.Pipeline, width_64: i32, scale: f32, previous: *const Document) LayoutError!void {
        assert(previous != document);
        return document.layoutUpTo(doc, pipeline, width_64, scale, limits.layout_height_px_max, previous);
    }

    /// `layout` with another height limit (tests), reusing `previous`'s blocks if given.
    pub fn layoutUpTo(document: *Document, doc: *const ir.Doc, pipeline: lines.Pipeline, width_64: i32, scale: f32, height_px_max: u32, previous: ?*const Document) LayoutError!void {
        assert(width_64 > 0 and height_px_max <= limits.layout_height_px_max);
        assert(doc.blocks.len == document.ir_blocks); // the IR `init` sized the arrays for
        document.counts = .{};
        document.laid_count = 0;
        document.height_64 = 0;
        document.viewport_first = false;
        document.estimated_count = 0;
        document.refine_failed_count = 0;
        document.scale = scale;
        document.width_64 = width_64;
        document.memo_hits = 0;
        document.diagram_count = 0;
        document.image_generation = document.images.generation;
        document.math_scratch.box_count = 0;
        document.math_scratch.item_count = 0;
        @memset(document.memo_slots, 0);
        defer document.too_wide_count = document.counts.too_wide;
        if (builtin.is_test and document.test_failures > 0) {
            document.test_failures -= 1;
            return error.TooManyGlyphs;
        }
        if (doc.blocks.len == 0) return;
        document.hint_letters = hints.layoutLetters(pipeline, &document.lines_scratch, .init(scale), .forScale(scale)) catch |err| switch (err) {
            error.ParagraphTooTall => return error.DocumentTooTall, // One 11 px line: never, at any scale.
            error.ShapeFailed, error.TooManyGlyphs => |other| return other,
        };
        const reuse: ?*const Document = if (previous) |p| (if (p.width_64 == width_64 and p.scale == scale and
            p.wrap_code == document.wrap_code and
            p.image_generation == document.image_generation and p.details.serial == document.details.serial) p else null) else null;
        assert(doc.blocks.items(.kind)[0] == .document);
        var ctx: Context = .{
            .document = document,
            .doc = doc,
            .pipeline = pipeline,
            .units = .init(scale),
            .positioning = .forScale(scale),
            .height_max_64 = @as(i64, height_px_max) * 64,
        };
        // The root is the page's content box: its padding keeps the first child's top margin and the
        // last child's bottom margin inside (GitHub zeroes both, unless they come from deeper).
        const root: BoxStyle = .{ .zero_child_edges = true, .inherited = .{} };
        var cursor_64: i64 = 0;
        var previous_bottom_64: ?i32 = null;
        var child = doc.blocks.items(.first_child)[0];
        while (child != ir.none) : (child = doc.blocks.items(.next_sibling)[child]) {
            const edges = ctx.edgeMargins(child, root, previous_bottom_64 == null, 0);
            const gap_64: i64 = if (previous_bottom_64) |bottom| @max(bottom, edges.top_64) else edges.top_64;
            const top_64 = cursor_64 + gap_64;
            const mark = document.counts;
            const key = doc.blocks.items(.key)[child];
            const hit: ?u32 = if (reuse) |p| p.findLaid(key, document.laid_count) else null;
            const top_mark = doc.tops.items[document.laid_count];
            assert(top_mark.block == child);
            var laid: Laid = undefined;
            if (hit) |index| {
                laid = try document.copyLaid(reuse.?, reuse.?.laid[index], child, doc.subtreeEnd(child), top_mark);
            } else {
                const height_64 = try ctx.layoutBox(child, 0, 0, width_64, root.inherited, 0, 0, &.{});
                document.linkTextBoxes(mark.boxes, document.counts.boxes);
                laid = .{ .block = child, .key = key, .top_64 = 0, .height_64 = height_64, .from = mark, .to = document.counts, .links_base = top_mark.links, .runs_base = top_mark.runs, .images_base = top_mark.images };
            }
            if (top_64 + laid.height_64 > ctx.height_max_64) {
                document.counts = mark;
                return error.DocumentTooTall;
            }
            laid.margin_top_64 = edges.top_64;
            laid.margin_bottom_64 = edges.bottom_64;
            if (hit != null) document.memo_hits += 1;
            laid.top_64 = @intCast(top_64);
            document.pushLaid(laid);
            cursor_64 = top_64 + laid.height_64;
            document.height_64 = @intCast(cursor_64);
            previous_bottom_64 = edges.bottom_64;
        }
        const end_64 = cursor_64 + (previous_bottom_64 orelse 0);
        if (end_64 > ctx.height_max_64) return error.DocumentTooTall;
        document.height_64 = @intCast(end_64);
        assert(document.laid_count == topLevelCount(doc));
    }

    /// The viewport a viewport-first layout focuses on (M9 task 2), in document content
    /// coordinates (1/64 px from the content box's top).
    pub const Focus = struct {
        top_64: i32,
        height_64: i32,
    };

    /// What one `refine` call did.
    pub const Refined = struct {
        /// Top-level blocks laid out for real in this call.
        refined: u32 = 0,
        /// Blocks still only estimated (0: the layout is complete).
        remaining: u32 = 0,
        /// Blocks refused by the layout engine this call (left at their estimated height).
        failed: u32 = 0,
    };

    /// Lays out `doc` viewport-first (M9 task 2, huge documents): every top-level block gets an
    /// estimated height, the blocks around `focus` are laid out for real, and the rest stay
    /// estimates until `refine` reaches them. For small documents `layout` is used instead.
    pub fn layoutViewport(document: *Document, doc: *const ir.Doc, pipeline: lines.Pipeline, width_64: i32, scale: f32, focus: Focus) LayoutError!void {
        return document.layoutViewportWith(doc, pipeline, width_64, scale, focus, null);
    }

    /// `layoutViewport` copying every refined top-level block whose memo key `previous` (same
    /// width, scale, image generation and details state) holds, as `layoutReusing` does.
    pub fn layoutViewportReusing(document: *Document, doc: *const ir.Doc, pipeline: lines.Pipeline, width_64: i32, scale: f32, focus: Focus, previous: *const Document) LayoutError!void {
        assert(previous != document);
        return document.layoutViewportWith(doc, pipeline, width_64, scale, focus, previous);
    }

    fn layoutViewportWith(document: *Document, doc: *const ir.Doc, pipeline: lines.Pipeline, width_64: i32, scale: f32, focus: Focus, previous: ?*const Document) LayoutError!void {
        assert(width_64 > 0);
        assert(doc.blocks.len == document.ir_blocks);
        document.counts = .{};
        document.laid_count = 0;
        document.height_64 = 0;
        document.viewport_first = true;
        document.estimated_count = 0;
        document.refine_failed_count = 0;
        document.scale = scale;
        document.width_64 = width_64;
        document.memo_hits = 0;
        document.diagram_count = 0;
        document.image_generation = document.images.generation;
        document.math_scratch.box_count = 0;
        document.math_scratch.item_count = 0;
        @memset(document.memo_slots, 0);
        defer document.too_wide_count = document.counts.too_wide;
        if (builtin.is_test and document.test_failures > 0) {
            document.test_failures -= 1;
            return error.TooManyGlyphs;
        }
        if (doc.blocks.len == 0) return;
        document.hint_letters = hints.layoutLetters(pipeline, &document.lines_scratch, .init(scale), .forScale(scale)) catch |err| switch (err) {
            error.ParagraphTooTall => return error.DocumentTooTall,
            error.ShapeFailed, error.TooManyGlyphs => |other| return other,
        };
        const reuse: ?*const Document = if (previous) |p| (if (p.width_64 == width_64 and p.scale == scale and
            p.wrap_code == document.wrap_code and
            p.image_generation == document.image_generation and p.details.serial == document.details.serial) p else null) else null;
        assert(doc.blocks.items(.kind)[0] == .document);
        var ctx: Context = .{
            .document = document,
            .doc = doc,
            .pipeline = pipeline,
            .units = .init(scale),
            .positioning = .forScale(scale),
            .height_max_64 = @as(i64, limits.layout_height_px_max) * 64,
        };
        const root: BoxStyle = .{ .zero_child_edges = true, .inherited = .{} };
        var cursor_64: i64 = 0;
        var previous_bottom_64: ?i32 = null;
        var count: u32 = 0;
        var estimated: u32 = 0;
        var child = doc.blocks.items(.first_child)[0];
        while (child != ir.none) : (child = doc.blocks.items(.next_sibling)[child]) {
            const edges = ctx.edgeMargins(child, root, previous_bottom_64 == null, 0);
            const gap_64: i64 = if (previous_bottom_64) |bottom| @max(bottom, edges.top_64) else edges.top_64;
            const top_64 = cursor_64 + gap_64;
            const key = doc.blocks.items(.key)[child];
            const top_mark = doc.tops.items[count];
            assert(top_mark.block == child);
            var laid: Laid = undefined;
            const hit: ?u32 = if (reuse) |p| p.findLaid(key, count) else null;
            if (hit) |index| {
                laid = try document.copyLaid(reuse.?, reuse.?.laid[index], child, doc.subtreeEnd(child), top_mark);
            } else {
                const estimate_64 = @max(ctx.estimateTopLevel(child, width_64, root.inherited, 0), 0);
                laid = .{ .block = child, .key = key, .top_64 = 0, .height_64 = @intCast(@min(estimate_64, std.math.maxInt(i32))), .from = .{}, .to = .{}, .estimated = true };
            }
            if (top_64 + laid.height_64 > ctx.height_max_64) {
                document.laid_count = count;
                document.estimated_count = estimated;
                document.height_64 = @intCast(@min(cursor_64, ctx.height_max_64));
                document.compactTexts();
                return error.DocumentTooTall;
            }
            laid.margin_top_64 = edges.top_64;
            laid.margin_bottom_64 = edges.bottom_64;
            laid.top_64 = @intCast(top_64);
            count += 1;
            document.laid_count = count;
            document.laid[count - 1] = laid;
            if (laid.estimated) {
                estimated += 1;
            } else {
                if (hit != null) document.memo_hits += 1;
                document.insertMemo(count - 1);
            }
            cursor_64 = top_64 + laid.height_64;
            previous_bottom_64 = edges.bottom_64;
        }
        const end_64 = cursor_64 + (previous_bottom_64 orelse 0);
        if (end_64 > ctx.height_max_64) {
            document.estimated_count = estimated;
            document.height_64 = @intCast(@min(cursor_64, ctx.height_max_64));
            document.compactTexts();
            return error.DocumentTooTall;
        }
        document.estimated_count = estimated;
        document.height_64 = @intCast(end_64);
        assert(document.laid_count == topLevelCount(doc));
        // Lay the viewport's own blocks out for real before the first frame; the rest wait for
        // background refinement (`refine`).
        if (estimated > 0) {
            _ = try document.refineInRange(doc, &ctx, focus, 0);
        } else {
            document.compactTexts();
        }
    }

    /// Lays out up to `max_blocks` more estimated top-level blocks, starting with every estimated
    /// block in `focus`'s viewport and then the nearest ones above and below it. `texts` is kept
    /// in document order and the top-level tops are recomputed (scroll anchoring keeps the view
    /// stable). Returns how many blocks were laid out and how many estimates remain.
    pub fn refine(document: *Document, doc: *const ir.Doc, pipeline: lines.Pipeline, width_64: i32, scale: f32, focus: Focus, max_blocks: u32) LayoutError!Refined {
        assert(doc.blocks.len == document.ir_blocks);
        if (document.estimated_count == 0) return .{};
        assert(document.width_64 == width_64 and document.scale == scale);
        var ctx: Context = .{
            .document = document,
            .doc = doc,
            .pipeline = pipeline,
            .units = .init(scale),
            .positioning = .forScale(scale),
            .height_max_64 = @as(i64, limits.layout_height_px_max) * 64,
        };
        return document.refineInRange(doc, &ctx, focus, max_blocks);
    }

    fn refineInRange(document: *Document, doc: *const ir.Doc, ctx: *Context, focus: Focus, max_extra: u32) LayoutError!Refined {
        assert(document.estimated_count > 0);
        const batch_max = limits.layout_refine_blocks_max;
        var result: Refined = .{};
        // Visible blocks first, all of them, in document order.
        while (true) {
            var indices: [limits.layout_refine_blocks_max]u32 = undefined;
            var count: u32 = 0;
            const top_64 = focus.top_64;
            const bottom_64 = @as(i64, focus.top_64) + @max(focus.height_64, 64);
            var index = document.firstBelow(top_64);
            while (index < document.laid_count and count < batch_max) : (index += 1) {
                const laid = document.laid[index];
                if (laid.top_64 >= bottom_64) break;
                if (laid.estimated) {
                    indices[count] = index;
                    count += 1;
                }
            }
            if (count == 0) break;
            try document.refineBatch(ctx, doc, indices[0..count], &result);
        }
        // Then the nearest estimated blocks around the viewport, alternating downward and
        // upward, up to `max_extra`.
        var extra: u32 = 0;
        var indices: [limits.layout_refine_blocks_max]u32 = undefined;
        var count: u32 = 0;
        const center = @min(document.firstBelow(focus.top_64), document.laid_count);
        var down: u32 = center;
        var up: u32 = center;
        var choose_down = true;
        while (extra < max_extra and (down < document.laid_count or up > 0)) {
            if (choose_down or up == 0) {
                while (down < document.laid_count and !document.laid[down].estimated) down += 1;
                if (down < document.laid_count) {
                    indices[count] = down;
                    count += 1;
                    down += 1;
                    extra += 1;
                } else if (up > 0) {
                    choose_down = false;
                    continue;
                }
            } else {
                while (up > 0 and !document.laid[up - 1].estimated) up -= 1;
                if (up > 0) {
                    indices[count] = up - 1;
                    count += 1;
                    up -= 1;
                    extra += 1;
                } else if (down < document.laid_count) {
                    choose_down = true;
                    continue;
                }
            }
            choose_down = !choose_down;
            if (count == batch_max) {
                try document.refineBatch(ctx, doc, indices[0..count], &result);
                count = 0;
            }
        }
        if (count > 0) try document.refineBatch(ctx, doc, indices[0..count], &result);
        result.remaining = document.estimated_count;
        return result;
    }

    fn refineBatch(document: *Document, ctx: *Context, doc: *const ir.Doc, indices: []u32, result: *Refined) LayoutError!void {
        // Sort by document order so new slices are appended in a predictable order (compaction
        // still fixes `texts` for any block refined after its later siblings).
        std.mem.sort(u32, indices, {}, std.sort.asc(u32));
        var refined: u32 = 0;
        for (indices) |index| {
            if (document.refineOne(ctx, doc, index)) {
                refined += 1;
            } else {
                result.failed += 1;
            }
        }
        if (refined == 0) return;
        result.refined += refined;
        document.compactTexts();
        document.recomputeTops(ctx.height_max_64);
    }

    /// Lays out one estimated top-level block for real. False: the layout engine refused it (it
    /// keeps its estimated height and empty slices, and later refinements skip it).
    fn refineOne(document: *Document, ctx: *Context, doc: *const ir.Doc, index: u32) bool {
        assert(index < document.laid_count);
        if (!document.laid[index].estimated) return false;
        const top_mark = doc.tops.items[index];
        assert(top_mark.block == document.laid[index].block);
        const mark = document.counts;
        ctx.current_diagram = no_diagram;
        ctx.backlink_text = ir.none;
        const height_64 = ctx.layoutBox(document.laid[index].block, 0, 0, document.width_64, .{}, 0, 0, &.{}) catch {
            document.counts = mark;
            document.laid[index].estimated = false;
            document.estimated_count -|= 1;
            document.refine_failed_count += 1;
            return false;
        };
        document.linkTextBoxes(mark.boxes, document.counts.boxes);
        var laid = &document.laid[index];
        laid.height_64 = height_64;
        laid.from = mark;
        laid.to = document.counts;
        laid.links_base = top_mark.links;
        laid.runs_base = top_mark.runs;
        laid.images_base = top_mark.images;
        laid.estimated = false;
        document.estimated_count -|= 1;
        document.insertMemo(index);
        return true;
    }

    /// Recomputes every top-level block's `top_64` and the document height from the stored
    /// margins and heights. Caps `height_64` at `height_max_64` if the refined heights pass the
    /// limit (the blocks past it are no longer reachable).
    fn recomputeTops(document: *Document, height_max_64: i64) void {
        var cursor_64: i64 = 0;
        var previous_bottom_64: ?i32 = null;
        for (document.laid[0..document.laid_count]) |*laid| {
            const gap_64: i64 = if (previous_bottom_64) |bottom| @max(bottom, laid.margin_top_64) else laid.margin_top_64;
            const top_64 = cursor_64 + gap_64;
            laid.top_64 = @intCast(std.math.clamp(top_64, std.math.minInt(i32), std.math.maxInt(i32)));
            cursor_64 = top_64 + laid.height_64;
            previous_bottom_64 = laid.margin_bottom_64;
        }
        const end_64 = cursor_64 + (previous_bottom_64 orelse 0);
        document.height_64 = @intCast(std.math.clamp(end_64, 0, height_max_64));
    }

    /// Puts `Document.texts` back into document order after blocks were refined out of order and
    /// fixes every index into `texts` (`Box.text`, `MathError.text`, each `Laid`'s text range).
    /// The other arrays are append-only and each `Laid` points at its own slices, so only `texts`
    /// has to be ordered (search, caret, selection and yank walk it as the document's text).
    fn compactTexts(document: *Document) void {
        const total = document.counts.texts;
        if (total == 0 or document.text_scratch.len == 0) return;
        assert(total <= document.text_scratch.len);
        var new_pos: u32 = 0;
        for (document.laid[0..document.laid_count]) |*laid| {
            const old_start = laid.from.texts;
            const old_end = laid.to.texts;
            const length = old_end - old_start;
            if (length > 0) {
                @memcpy(document.text_scratch[new_pos..][0..length], document.texts[old_start..old_end]);
                const delta: i64 = @as(i64, new_pos) - @as(i64, old_start);
                for (document.boxes[laid.from.boxes..laid.to.boxes]) |*box| {
                    if (box.text != ir.none) box.text = @intCast(@as(i64, box.text) + delta);
                }
                for (document.math_errors[laid.from.math_errors..laid.to.math_errors]) |*error_| {
                    error_.text = @intCast(@as(i64, error_.text) + delta);
                }
            }
            laid.from.texts = new_pos;
            laid.to.texts = new_pos + length;
            new_pos += length;
        }
        assert(new_pos == total);
        @memcpy(document.texts[0..total], document.text_scratch[0..total]);
    }

    /// Points each text a box owns back at it (`Text.box`); markers keep `ir.none`.
    fn linkTextBoxes(document: *Document, box_start: u32, box_end: u32) void {
        for (box_start..box_end) |index| {
            const owned = document.boxes[index].text;
            if (owned == ir.none) continue;
            assert(owned < document.counts.texts and !document.texts[owned].marker);
            document.texts[owned].box = @intCast(index);
        }
    }

    /// Appends a laid top-level block and files it under its key.
    fn pushLaid(document: *Document, laid: Laid) void {
        assert(document.laid_count < document.laid.len);
        assert(std.meta.eql(laid.to, document.counts));
        const index = document.laid_count;
        document.laid[index] = laid;
        document.laid_count += 1;
        document.insertMemo(index);
    }

    /// Files the (now laid-out) top-level block at `index` under its memo key. Estimated blocks
    /// aren't filed: a next layout's reuse must only copy blocks with real geometry.
    fn insertMemo(document: *Document, index: u32) void {
        assert(index < document.laid_count and !document.laid[index].estimated);
        const laid = document.laid[index];
        const mask = document.memo_slots.len - 1;
        var slot: usize = @intCast(laid.key & mask);
        // At most half full (`init` sizes it at twice the blocks): an empty slot is always ahead.
        while (document.memo_slots[slot] != 0) slot = (slot + 1) & mask;
        document.memo_slots[slot] = index + 1;
    }

    /// The laid top-level block with memo key `key` (the one nearest `near` in document order,
    /// when blocks repeat), or null.
    pub fn findLaid(document: *const Document, key: u64, near: u32) ?u32 {
        const mask = document.memo_slots.len - 1;
        var slot: usize = @intCast(key & mask);
        var best: ?u32 = null;
        while (document.memo_slots[slot] != 0) : (slot = (slot + 1) & mask) {
            const index = document.memo_slots[slot] - 1;
            assert(index < document.laid_count);
            if (document.laid[index].key != key) continue;
            if (best == null or distance(index, near) < distance(best.?, near)) best = index;
        }
        return best;
    }

    fn distance(a: u32, b: u32) u32 {
        return @max(a, b) - @min(a, b);
    }

    /// Copies `old`, a top-level block of `previous` whose key `block`'s matches, into this
    /// document's arrays at their counts, as block `block` (its subtree ends at `block_end`).
    /// Positions are relative to the block and stay; the indices it holds into the arrays (and
    /// into the IR: `Box.block`) move by where its slices now start. Returns its `Laid`, at
    /// `top_64` 0. A copy needs what a fresh layout would (the same source bytes), but the glyph
    /// bounds are estimates, so they are checked like a fresh layout's.
    fn copyLaid(document: *Document, previous: *const Document, old: Laid, block: u32, block_end: u32, top_mark: ir.TopMark) LayoutError!Laid {
        const length = old.to.minus(old.from);
        const start = document.counts;
        const end = start.plus(length);
        if (end.glyphs > document.glyphs.len or end.runs > document.runs.len or end.lines > document.lines.len or
            end.chars > document.chars.len or end.fragments > document.fragments.len or end.rects > document.rects.len or end.inline_rects > document.inline_rects_max)
            return error.TooManyGlyphs;
        // Exact bounds (one per block, per code block or table): the same subtree fits again.
        assert(end.boxes <= document.boxes.len and end.texts <= document.texts.len and end.clips <= document.clips.len and end.math_errors <= document.math_errors.len and end.diagrams <= document.diagrams.len);
        const boxes = document.boxes[start.boxes..end.boxes];
        const rects = document.rects[start.rects..end.rects];
        const texts = document.texts[start.texts..end.texts];
        const errors = document.math_errors[start.math_errors..end.math_errors];
        @memcpy(boxes, previous.boxes[old.from.boxes..old.to.boxes]);
        @memcpy(rects, previous.rects[old.from.rects..old.to.rects]);
        @memcpy(texts, previous.texts[old.from.texts..old.to.texts]);
        @memcpy(errors, previous.math_errors[old.from.math_errors..old.to.math_errors]);
        // Glyphs, runs and lines index their own paragraph's; fragments their paragraph's spans;
        // clips nothing: plain copies.
        @memcpy(document.glyphs[start.glyphs..end.glyphs], previous.glyphs[old.from.glyphs..old.to.glyphs]);
        @memcpy(document.runs[start.runs..end.runs], previous.runs[old.from.runs..old.to.runs]);
        @memcpy(document.lines[start.lines..end.lines], previous.lines[old.from.lines..old.to.lines]);
        const fragments_copied = document.fragments[start.fragments..end.fragments];
        @memcpy(fragments_copied, previous.fragments[old.from.fragments..old.to.fragments]);
        @memcpy(document.clips[start.clips..end.clips], previous.clips[old.from.clips..old.to.clips]);
        const diagrams_copied = document.diagrams[start.diagrams..end.diagrams];
        @memcpy(diagrams_copied, previous.diagrams[old.from.diagrams..old.to.diagrams]);
        @memcpy(document.chars[start.chars..end.chars], previous.chars[old.from.chars..old.to.chars]);
        // Wrapping adds: a slice may now start before or after where it was.
        const block_shift = block -% old.block;
        const text_shift = start.texts -% old.from.texts;
        const clip_shift = start.clips -% old.from.clips;
        const diagram_shift = start.diagrams -% old.from.diagrams;
        for (diagrams_copied) |*entry| {
            entry.block +%= block_shift;
            entry.clip +%= clip_shift;
        }
        for (boxes) |*box| {
            box.block +%= block_shift;
            assert(box.block >= block and box.block < block_end);
            if (box.text != ir.none) box.text +%= text_shift;
        }
        for (rects) |*rect| {
            if (rect.clip != Text.no_clip) rect.clip +%= clip_shift;
            if (rect.diagram != no_diagram) rect.diagram +%= diagram_shift;
        }
        rebaseKeys(fragments_copied, top_mark.links -% old.links_base, top_mark.runs -% old.runs_base, top_mark.images -% old.images_base);
        for (fragments_copied) |*fragment| {
            if (fragment.clip != Text.no_clip) fragment.clip +%= clip_shift;
        }
        for (texts) |*t| {
            t.glyph_start +%= start.glyphs -% old.from.glyphs;
            t.glyph_end +%= start.glyphs -% old.from.glyphs;
            t.run_start +%= start.runs -% old.from.runs;
            t.run_end +%= start.runs -% old.from.runs;
            t.line_start +%= start.lines -% old.from.lines;
            t.line_end +%= start.lines -% old.from.lines;
            t.fragment_start +%= start.fragments -% old.from.fragments;
            t.fragment_end +%= start.fragments -% old.from.fragments;
            t.char_start +%= start.chars -% old.from.chars;
            t.char_end +%= start.chars -% old.from.chars;
            if (t.box != ir.none) t.box +%= start.boxes -% old.from.boxes;
            if (t.clip != Text.no_clip) t.clip +%= clip_shift;
            if (t.diagram != no_diagram) t.diagram +%= diagram_shift;
        }
        for (errors) |*error_| error_.text +%= text_shift;
        document.counts = end;
        return .{ .block = block, .key = old.key, .top_64 = 0, .height_64 = old.height_64, .from = start, .to = end, .links_base = top_mark.links, .runs_base = top_mark.runs, .images_base = top_mark.images };
    }

    /// Moves copied fragments' keys by where the block's links, runs and images now start in the
    /// IR: a link's key is its IR link, a footnote reference's its IR run, an image's its index in
    /// `Doc.images`; a back-link's is its number and doesn't move.
    fn rebaseKeys(copied: []Fragment, link_shift: u32, run_shift: u32, image_shift: u32) void {
        const footnote_bit = inline_.Info.footnote_key_bit;
        const image_bit = inline_.Info.image_key_bit;
        for (copied) |*fragment| {
            if (fragment.image != ir.none) fragment.image +%= image_shift;
            if (fragment.key == ir.none or fragment.key & inline_.Info.backlink_key_bit != 0) continue;
            if (fragment.key & image_bit != 0) {
                fragment.key = image_bit | ((fragment.key & ~image_bit) +% image_shift);
            } else if (fragment.key & footnote_bit != 0) {
                fragment.key = footnote_bit | ((fragment.key & ~footnote_bit) +% run_shift);
                assert(fragment.key & inline_.Info.backlink_key_bit == 0);
            } else fragment.key +%= link_shift;
        }
    }

    /// Appends a text fragment; `Sizes.texts` bounds them (a miscount is a bug, never input).
    fn pushText(document: *Document, t: Text) void {
        assert(document.counts.texts < document.texts.len);
        document.texts[document.counts.texts] = t;
        document.counts.texts += 1;
    }

    /// The lines of text fragment `index`.
    pub fn paragraph(document: *const Document, index: u32) lines.Paragraph {
        assert(index < document.counts.texts);
        const t = document.texts[index];
        return .{
            .glyphs = document.glyphs[t.glyph_start..t.glyph_end],
            .runs = document.runs[t.run_start..t.run_end],
            .lines = document.lines[t.line_start..t.line_end],
            .height_64 = t.height_64,
        };
    }

    /// The rendered text of text fragment `index`: what its glyphs' `cluster`s index.
    pub fn textBytes(document: *const Document, index: u32) []const u8 {
        assert(index < document.counts.texts);
        const t = document.texts[index];
        assert(t.char_start <= t.char_end and t.char_end <= document.counts.chars);
        return document.chars[t.char_start..t.char_end];
    }

    /// The refusal covering `byte` of text `index` (a caret's cluster), if any.
    pub fn mathErrorAt(document: *const Document, index: u32, byte: u32) ?inline_.MathErrorKind {
        for (document.math_errors[0..document.counts.math_errors]) |error_| {
            if (error_.text == index and byte >= error_.start and byte < error_.end) return error_.kind;
        }
        return null;
    }

    /// A Mermaid fence that fell back to its source as text `index` (the caret is on it): why.
    pub const DiagramFallback = enum { unsupported_type, could_not_draw };

    pub fn diagramFallbackAt(document: *const Document, doc: *const ir.Doc, index: u32, byte: u32) ?DiagramFallback {
        _ = byte; // A fallback is one source code block: anywhere in it says why.
        if (index >= document.counts.texts) return null;
        const t = document.texts[index];
        if (t.box == ir.none or t.box >= document.counts.boxes) return null;
        const box = document.boxes[t.box];
        if (box.text != index) return null;
        const block = doc.blocks.get(box.block);
        if (block.kind != .diagram) return null;
        for (document.diagrams[0..document.counts.diagrams]) |entry| {
            if (entry.block == box.block) return null;
        }
        const source = doc.runText(block.run_start);
        return if (diagram.headerKind(source) == .other) .unsupported_type else .could_not_draw;
    }

    /// The first laid top-level block whose bottom is below `y_64` (or `laid_count`): blocks are
    /// stacked, so their bottoms increase, and a binary search finds the first one in view.
    pub fn firstBelow(document: *const Document, y_64: i32) u32 {
        var low: u32 = 0;
        var high: u32 = document.laid_count;
        while (low < high) {
            const middle = low + (high - low) / 2;
            const laid = document.laid[middle];
            if (laid.top_64 + laid.height_64 <= y_64) low = middle + 1 else high = middle;
        }
        assert(low == document.laid_count or document.laid[low].top_64 + document.laid[low].height_64 > y_64);
        return low;
    }
};

const Margins = struct { top_64: i32, bottom_64: i32 };

/// The width a line that never wraps is laid out in (a marker, a `pre`): the layout limit, so
/// positions stay within an i32 in 1/64 px.
const unbounded_width_64: i32 = @as(i32, limits.layout_height_px_max) * 64;

/// Mermaid's HTML node labels are 120 px content boxes (`flowchart.wrappingWidth` in classic).
const node_label_width_css: f64 = diagram.metrics.wrapping_width;

fn unitToCss(ctx: *const Context, unit: i32) f64 {
    return @as(f64, @floatFromInt(unit)) / 64.0 / @as(f64, ctx.units.scale);
}

/// A CSS px coordinate from a diagram's top-left, at `fit`, in physical 1/64 px.
fn diagramAt(ctx: *const Context, origin_64: i32, css: f64, fit: f64) i32 {
    const physical = css * fit * @as(f64, ctx.units.scale) * 64.0;
    assert(std.math.isFinite(physical));
    return origin_64 + @as(i32, @intFromFloat(physical));
}

/// A CSS px length at `fit`, in physical 1/64 px (a diagram never lays out a negative box).
fn diagramLength(ctx: *const Context, css: f64, fit: f64) i32 {
    const physical = css * fit * @as(f64, ctx.units.scale) * 64.0;
    assert(std.math.isFinite(physical));
    return @max(@as(i32, @intFromFloat(@round(physical))), 0);
}

/// A Mermaid class/style colour (straight alpha) as the layout's palette override.
fn diagramColor(color: ?diagram.Rgba8) ?style.theme.Rgba8 {
    const c = color orelse return null;
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a };
}

fn strokeColorWithAlpha(color: ?diagram.Rgba8, alpha: u8) ?style.theme.Rgba8 {
    const c = color orelse return null;
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = @intCast(@as(u32, c.a) * alpha / 255) };
}

const Context = struct {
    document: *Document,
    doc: *const ir.Doc,
    pipeline: lines.Pipeline,
    units: Units,
    positioning: lines.Positioning,
    height_max_64: i64,
    /// The diagram whose primitives are being emitted (for `clipDiagramContent`), or `no_diagram`.
    current_diagram: u32 = no_diagram,
    /// The back-link line `layoutFlow` just laid out for a footnote (its text), for the
    /// footnote's box to own; `ir.none` otherwise.
    backlink_text: u32 = ir.none,
    /// The paragraph most recently laid out by `layoutInline` and its trailing inline-block spans
    /// (for a tight footnote item's nested lists).
    last_text: u32 = ir.none,
    last_trailing_count: u8 = 0,
    last_trailing_spans: [inline_.trailing_boxes_max]u32 = @splat(ir.none),
    /// The source text `layoutDiagramSource` just stored for the diagram block being laid out
    /// (the block's box owns it), or `ir.none` for a rendered scene.
    last_diagram_source_text: u32 = ir.none,

    /// The estimated border-box height (1/64 px) of a top-level block (M9 task 2): cheap and
    /// text-metric based, used until `refineOne` lays the block out for real.
    fn estimateTopLevel(ctx: *Context, index: u32, width_64: i32, inherited: Inherited, depth: u16) i64 {
        const height = ctx.estimateBlock(index, width_64, inherited, depth);
        return std.math.clamp(height, 0, ctx.height_max_64);
    }

    fn estimateBlock(ctx: *Context, index: u32, width_64: i32, inherited: Inherited, depth: u16) i64 {
        const doc = ctx.doc;
        const block = doc.blocks.get(index);
        if (block.kind == .table) return ctx.estimateTable(index, width_64, inherited, depth);
        if (block.kind == .front_matter) return ctx.estimateFrontMatter(index, width_64, inherited, depth);
        const s = ctx.boxStyle(index, inherited);
        const content_width_64 = @max(width_64 - s.border_left_64 - s.padding_left_64 - s.padding_right_64, 64);
        var content: i64 = 0;
        if (block.kind == .diagram) {
            content = ctx.estimateDiagram(block, content_width_64);
        } else if (s.content) |content_style| {
            content = ctx.estimateText(index, block, content_width_64, content_style);
        } else if (s.fixed_height_64) |fixed_64| {
            content = fixed_64;
        } else if (depth + 1 >= limits.layout_nesting_max) {
            content = ctx.estimateFlat(index, content_width_64, s.inherited, depth);
        } else {
            content = ctx.estimateFlow(index, content_width_64, s, depth);
        }
        const height = @as(i64, s.border_top_64) + s.padding_top_64 + content + s.padding_bottom_64 + s.border_bottom_64;
        return std.math.clamp(height, 0, ctx.height_max_64);
    }

    fn estimateFlow(ctx: *Context, parent: u32, width_64: i32, s: BoxStyle, depth: u16) i64 {
        const doc = ctx.doc;
        const through_top = s.padding_top_64 == 0 and s.border_top_64 == 0;
        const through_bottom = s.padding_bottom_64 == 0 and s.border_bottom_64 == 0;
        var cursor: i64 = 0;
        var previous_bottom: ?i32 = null;
        if (doc.blocks.items(.kind)[parent] == .alert) {
            // The title row: one line of the body face plus its 16 px bottom margin.
            cursor += ctx.units.length(metrics.body.size_px * metrics.body.line_height + metrics.block.margin_bottom_px);
            previous_bottom = ctx.units.length(metrics.block.margin_bottom_px);
        }
        const details_closed = doc.blocks.items(.kind)[parent] == .details and !ctx.document.details.isOpen(doc, parent);
        var child = doc.blocks.items(.first_child)[parent];
        while (child != ir.none) : (child = doc.blocks.items(.next_sibling)[child]) {
            if (skipped(doc, child)) continue;
            if (details_closed and doc.blocks.items(.kind)[child] != .summary) continue;
            if (footnoteInlineBlock(doc, child)) {
                cursor += previous_bottom orelse 0;
                cursor += ctx.estimateBlock(child, width_64, s.inherited, depth + 1);
                previous_bottom = 0;
                continue;
            }
            const edges = ctx.edgeMargins(child, s, previous_bottom == null, depth + 1);
            const gap: i64 = if (previous_bottom) |bottom| @max(bottom, edges.top_64) else if (through_top) 0 else edges.top_64;
            const height = ctx.estimateBlock(child, width_64, s.inherited, depth + 1);
            cursor += gap + height;
            if (cursor > ctx.height_max_64) return ctx.height_max_64;
            previous_bottom = edges.bottom_64;
        }
        if (backlinkLine(doc, parent) != null) {
            cursor += previous_bottom orelse 0;
            previous_bottom = 0;
            cursor += ctx.units.length(metrics.body.size_px * metrics.body.line_height);
        }
        if (!through_bottom) cursor += previous_bottom orelse 0;
        return std.math.clamp(cursor, 0, ctx.height_max_64);
    }

    fn estimateFlat(ctx: *Context, parent: u32, width_64: i32, inherited: Inherited, depth: u16) i64 {
        const doc = ctx.doc;
        const gap = ctx.units.length(metrics.block.margin_bottom_px);
        _ = depth;
        const flat_style: inline_.Style = .{ .font_css_px = inherited.font_css_px, .line_height = inherited.line_height, .family = .body, .paint = inherited.paint };
        var cursor: i64 = 0;
        var first = true;
        for (parent + 1..doc.subtreeEnd(parent)) |index| {
            const block = doc.blocks.get(index);
            if (block.run_len == 0) continue;
            if (!first) cursor += gap;
            first = false;
            cursor += ctx.estimateText(@intCast(index), block, width_64, flat_style);
            if (cursor > ctx.height_max_64) return ctx.height_max_64;
        }
        return cursor;
    }

    fn estimateText(ctx: *Context, index: u32, block: ir.Block, width_64: i32, content: inline_.Style) i64 {
        _ = index;
        const doc = ctx.doc;
        if (block.run_len == 0) {
            if (content.leading_box) |leading| return @as(i64, leading.box.line_height_64);
            return 0;
        }
        var bytes: u64 = 0;
        var hard_breaks: u64 = 0;
        var newlines: u64 = 0;
        var image_count: u64 = 0;
        for (block.run_start..block.run_start + block.run_len) |run_index| {
            const run = doc.runs.get(run_index);
            switch (run.kind) {
                .soft_break => {},
                .hard_break => hard_breaks += 1,
                .image => image_count += 1,
                .checkbox_unchecked, .checkbox_checked => {},
                else => {
                    const run_bytes = doc.str(run.text_start, run.text_len);
                    bytes += run_bytes.len;
                    newlines += std.mem.countScalar(u8, run_bytes, '\n');
                },
            }
        }
        if (bytes == 0 and image_count == 0 and hard_breaks == 0) return 0;
        const scale = ctx.units.scale;
        const font_css_px = @max(content.font_css_px, 1);
        const line_px = @max(font_css_px * @max(content.line_height, 0.1) * scale, 1);
        const line_64: i64 = @intFromFloat(@max(@round(line_px * 64), 64));
        if (content.preformatted) {
            const pre_lines = @max(newlines + 1, 1);
            const multiline = std.math.clamp(pre_lines, 1, @as(u64, 1 << 20));
            return @as(i64, @intCast(multiline)) * line_64;
        }
        const available_css = @max(@as(f32, @floatFromInt(width_64)) / 64.0 / @max(scale, 0.01), 1.0);
        const char_factor: f32 = if (content.family == .mono) 0.6 else if (content.bold) 0.55 else 0.52;
        const char_px = @max(font_css_px * char_factor, 1.0);
        const per_line = @max(available_css / char_px, 1.0);
        const text_bytes = bytes + image_count * 12;
        const wrapped: f64 = @ceil(@as(f64, @floatFromInt(text_bytes)) / @as(f64, per_line));
        const line_count: u64 = @max(@as(u64, @intFromFloat(@min(wrapped, @as(f64, 1 << 20)))) + newlines + hard_breaks, 1);
        return @as(i64, @intCast(@min(line_count, 1 << 20))) * line_64;
    }

    fn estimateTable(ctx: *Context, index: u32, width_64: i32, inherited: Inherited, depth: u16) i64 {
        const doc = ctx.doc;
        const block = doc.blocks.get(index);
        const columns: i64 = @max(doc.tables.items(.columns)[block.attr], 1);
        const column_width_64: i32 = @max(@divTrunc(width_64, @as(i32, @intCast(@min(columns, 1024)))), 64);
        const padding = ctx.units.length(metrics.table.cell_padding_y_px * 2) + ctx.units.border(metrics.table.border_px);
        var total: i64 = 0;
        var row = doc.blocks.items(.first_child)[index];
        while (row != ir.none) : (row = doc.blocks.items(.next_sibling)[row]) {
            if (doc.blocks.items(.kind)[row] != .row) continue;
            var row_height: i64 = 0;
            var cell = doc.blocks.items(.first_child)[row];
            while (cell != ir.none) : (cell = doc.blocks.items(.next_sibling)[cell]) {
                if (doc.blocks.items(.kind)[cell] != .cell) continue;
                row_height = @max(row_height, ctx.estimateBlock(cell, column_width_64, inherited, depth + 2));
            }
            total += row_height + padding;
            if (total > ctx.height_max_64) return ctx.height_max_64;
        }
        return @max(total, padding);
    }

    fn estimateFrontMatter(ctx: *Context, index: u32, width_64: i32, inherited: Inherited, depth: u16) i64 {
        _ = depth;
        const doc = ctx.doc;
        const u = ctx.units;
        const border_64 = u.border(metrics.front_matter.border_px);
        const pad_x_64 = u.length(metrics.front_matter.padding_x_px);
        const pad_y_64 = u.length(metrics.front_matter.padding_y_px);
        const gap_x_64 = u.length(metrics.front_matter.column_gap_px);
        const gap_y_64 = u.length(metrics.front_matter.row_gap_px);
        const inner_width_64 = @max(width_64 - 2 * (border_64 + pad_x_64), 64);
        const key_limit_64 = @min(
            @as(i32, @intFromFloat(@as(f64, @floatFromInt(inner_width_64)) * metrics.front_matter.key_max_fraction)),
            @max(inner_width_64 - gap_x_64 - 64, 64),
        );
        const key_width_64 = @min(key_limit_64, @max(@divTrunc(inner_width_64 * 2, 5), 64));
        const value_width_64 = @max(inner_width_64 - gap_x_64 - key_width_64, 64);
        var total: i64 = 2 * (border_64 + pad_y_64);
        var first_row = true;
        var row = doc.blocks.items(.first_child)[index];
        while (row != ir.none) : (row = doc.blocks.items(.next_sibling)[row]) {
            if (doc.blocks.items(.kind)[row] != .row) continue;
            if (!first_row) total += gap_y_64;
            first_row = false;
            var row_height: i64 = 0;
            var cell = doc.blocks.items(.first_child)[row];
            var column: u32 = 0;
            while (cell != ir.none and column < 2) : ({
                cell = doc.blocks.items(.next_sibling)[cell];
                column += 1;
            }) {
                if (doc.blocks.items(.kind)[cell] != .cell) continue;
                const cell_style = frontMatterCellStyle(inherited, column == 0);
                const cell_width_64 = if (column == 0) key_width_64 else value_width_64;
                row_height = @max(row_height, ctx.estimateText(cell, doc.blocks.get(cell), cell_width_64, cell_style));
            }
            total += row_height;
            if (total > ctx.height_max_64) return ctx.height_max_64;
        }
        return std.math.clamp(total, 0, ctx.height_max_64);
    }

    fn estimateDiagram(ctx: *Context, block: ir.Block, width_64: i32) i64 {
        _ = width_64;
        const doc = ctx.doc;
        var source_lines: u64 = 1;
        if (block.run_len > 0) {
            const run = doc.runs.get(block.run_start);
            const source = doc.str(run.text_start, run.text_len);
            source_lines += std.mem.countScalar(u8, source, '\n');
        }
        const css = @min(@as(f64, @floatFromInt(source_lines)), 1 << 16) * 24.0 + 80.0;
        const physical = css * ctx.units.scale * 64.0;
        return std.math.clamp(@as(i64, @intFromFloat(@round(physical))), 64, ctx.height_max_64);
    }

    /// Lays out block `index` with its border box's top-left at (x, y), `width_64` wide; returns
    /// its border-box height. `depth` is its level below the top-level block; `ordinal` its place
    /// among the children its parent shows (a list item's counter).
    fn layoutBox(ctx: *Context, index: u32, x_64: i32, y_64: i64, width_64: i32, inherited: Inherited, depth: u16, ordinal: u32, trailing_boxes: []const inline_.Style.LeadingBox) Document.LayoutError!i32 {
        const document = ctx.document;
        const doc = ctx.doc;
        const block = doc.blocks.get(index);
        if (block.kind == .table) return ctx.layoutTable(index, x_64, y_64, width_64, inherited, depth);
        if (block.kind == .front_matter) return ctx.layoutFrontMatter(index, x_64, y_64, width_64, inherited, depth);
        var s = ctx.boxStyle(index, inherited);
        if (trailing_boxes.len > 0) {
            if (s.content) |content| {
                var content_with_trailing = content;
                content_with_trailing.trailing_boxes = trailing_boxes;
                s.content = content_with_trailing;
            }
        }
        const box_slot = document.counts.boxes;
        document.counts.boxes += 1;
        // The background goes first, so it paints under the children; its height comes after them.
        const background_slot: ?u32 = if (s.background != null) ctx.pushRect(.{ .x_64 = 0, .y_64 = 0, .width_64 = 0, .height_64 = 0, .fill = .bg_default }) else null;
        const content_x_64 = x_64 + s.border_left_64 + s.padding_left_64;
        const content_width_64 = @max(width_64 - s.border_left_64 - s.padding_left_64 - s.padding_right_64, 64);
        const content_y_64 = y_64 + s.border_top_64 + s.padding_top_64;
        if (content_y_64 > ctx.height_max_64) return error.DocumentTooTall;
        var content_64: i64 = 0;
        const text_before = document.counts.texts;
        const content_mark = document.counts;
        ctx.last_diagram_source_text = ir.none;
        if (block.kind == .diagram) {
            content_64 = try ctx.layoutDiagram(index, content_x_64, @intCast(content_y_64), content_width_64);
        } else if (s.content) |content| {
            content_64 = try ctx.layoutInline(index, block, content_x_64, @intCast(content_y_64), content_width_64, content, backlinksAfter(doc, index));
        } else if (s.fixed_height_64) |fixed_64| {
            content_64 = fixed_64;
            _ = ctx.pushRect(.{ .x_64 = content_x_64, .y_64 = @intCast(content_y_64), .width_64 = content_width_64, .height_64 = fixed_64, .fill = s.fixed_fill });
        } else if (depth + 1 >= limits.layout_nesting_max) {
            content_64 = try ctx.layoutFlat(index, content_x_64, content_y_64, content_width_64, s.inherited, depth);
        } else {
            content_64 = try ctx.layoutFlow(index, content_x_64, content_y_64, content_width_64, s, depth);
        }
        if (block.kind == .item or block.kind == .footnote_def) content_64 = try ctx.placeMarker(index, ordinal, content_x_64, content_y_64, content_64, s.inherited, content_mark);
        const content_rect_end = document.counts.rects;
        // `summary` draws Chrome's disclosure marker (a right triangle closed, down open) in the
        // 16.9375 px the list-item marker reserved, centred on its first line.
        if (block.kind == .summary and document.counts.texts > text_before and block.parent != ir.none) {
            ctx.summaryMarker(x_64, &document.texts[text_before], document.details.isOpen(doc, block.parent));
        }
        const height: i64 = s.border_top_64 + s.padding_top_64 + content_64 + s.padding_bottom_64 + s.border_bottom_64;
        if (y_64 + height > ctx.height_max_64) return error.DocumentTooTall;
        const height_64: i32 = @intCast(height);
        const y: i32 = @intCast(y_64);
        if (background_slot) |slot| document.rects[slot] = .{ .x_64 = x_64, .y_64 = y, .width_64 = width_64, .height_64 = height_64, .fill = s.background.?, .radius_64 = s.radius_64 };
        if (s.border_top_64 > 0) _ = ctx.pushRect(.{ .x_64 = x_64, .y_64 = y, .width_64 = width_64, .height_64 = s.border_top_64, .fill = s.border_paint });
        if (s.border_left_64 > 0) _ = ctx.pushRect(.{ .x_64 = x_64, .y_64 = y, .width_64 = s.border_left_64, .height_64 = height_64, .fill = s.border_paint });
        if (s.border_bottom_64 > 0) _ = ctx.pushRect(.{ .x_64 = x_64, .y_64 = y + height_64 - s.border_bottom_64, .width_64 = width_64, .height_64 = s.border_bottom_64, .fill = s.border_paint });
        // A footnote whose last child isn't a paragraph owns the line of its back-links.
        const backlink_text = block.kind == .footnote_def and ctx.backlink_text != ir.none;
        const diagram_source_text = block.kind == .diagram and ctx.last_diagram_source_text != ir.none;
        const own_text = (s.content != null and document.counts.texts > text_before) or backlink_text or diagram_source_text;
        const own_index = if (backlink_text) ctx.backlink_text else if (diagram_source_text) ctx.last_diagram_source_text else text_before;
        ctx.backlink_text = ir.none;
        ctx.last_diagram_source_text = ir.none;
        if (block.kind == .code) ctx.clipTexts(text_before, content_mark.rects, content_rect_end, .{ .x_64 = x_64, .y_64 = y, .width_64 = width_64, .height_64 = height_64, .scroll_width_64 = width_64 }, s);
        document.boxes[box_slot] = .{ .block = index, .depth = depth, .x_64 = x_64, .y_64 = y, .width_64 = width_64, .height_64 = height_64, .text = if (own_text) own_index else ir.none };
        return height_64;
    }

    /// Stacks the children of `parent` from `y_64`; returns their height, including the first
    /// child's top and the last child's bottom margin unless they collapse through the parent.
    fn layoutFlow(ctx: *Context, parent: u32, x_64: i32, y_64: i64, width_64: i32, s: BoxStyle, depth: u16) Document.LayoutError!i64 {
        const doc = ctx.doc;
        const through_top = s.padding_top_64 == 0 and s.border_top_64 == 0;
        const through_bottom = s.padding_bottom_64 == 0 and s.border_bottom_64 == 0;
        var cursor_64 = y_64;
        var previous_bottom_64: ?i32 = null;
        if (doc.blocks.items(.kind)[parent] == .alert) {
            // The title row is the alert's first child: `p`'s bottom margin, and no top margin.
            cursor_64 += try ctx.layoutAlertTitle(parent, x_64, cursor_64, width_64, depth + 1);
            previous_bottom_64 = ctx.units.length(metrics.block.margin_bottom_px);
        }
        var ordinal: u32 = 0;
        var backlinks_laid = false;
        const details_closed = doc.blocks.items(.kind)[parent] == .details and !ctx.document.details.isOpen(doc, parent);
        var child = doc.blocks.items(.first_child)[parent];
        while (child != ir.none) : (child = doc.blocks.items(.next_sibling)[child]) {
            if (skipped(doc, child)) continue;
            // A closed `<details>` lays out only its summary (`details:not([open]) > *:not(summary)`).
            if (details_closed and doc.blocks.items(.kind)[child] != .summary) continue;
            if (footnoteInlineBlock(doc, child)) {
                // On a line of its own (an anonymous block: nothing collapses through it), with
                // the footnote's back-links after it when it ends the footnote.
                cursor_64 += previous_bottom_64 orelse 0;
                const last = doc.blocks.items(.next_sibling)[child] == ir.none;
                const links: u32 = if (last) backlinkLine(doc, parent) orelse 0 else 0;
                cursor_64 += try ctx.layoutInlineBlock(child, x_64, cursor_64, width_64, s, depth + 1, links);
                if (cursor_64 > ctx.height_max_64) return error.DocumentTooTall;
                backlinks_laid = links > 0;
                previous_bottom_64 = 0;
                ordinal += 1;
                continue;
            }
            if (doc.blocks.items(.kind)[parent] == .item and tightParagraph(doc, child)) {
                var trailing: [inline_.trailing_boxes_max]u32 = undefined;
                var trailing_count: usize = 0;
                var probe = child;
                while (true) {
                    probe = doc.blocks.items(.next_sibling)[probe];
                    if (probe == ir.none) break;
                    if (skipped(doc, probe)) continue;
                    if (!footnoteInlineBlock(doc, probe)) break;
                    if (trailing_count == trailing.len) {
                        trailing_count = 0;
                        break;
                    }
                    trailing[trailing_count] = probe;
                    trailing_count += 1;
                }
                if (trailing_count > 0) {
                    const edges = ctx.edgeMargins(child, s, previous_bottom_64 == null, depth + 1);
                    const gap_64: i64 = if (previous_bottom_64) |bottom| @max(bottom, edges.top_64) else if (through_top) 0 else edges.top_64;
                    const height_64 = try ctx.layoutTightFootnoteItem(child, trailing[0..trailing_count], x_64, cursor_64 + gap_64, width_64, s.inherited, depth + 1);
                    ordinal += 1;
                    cursor_64 += gap_64 + height_64;
                    if (cursor_64 > ctx.height_max_64) return error.DocumentTooTall;
                    previous_bottom_64 = edges.bottom_64;
                    child = trailing[trailing_count - 1];
                    continue;
                }
            }
            const edges = ctx.edgeMargins(child, s, previous_bottom_64 == null, depth + 1);
            const gap_64: i64 = if (previous_bottom_64) |bottom| @max(bottom, edges.top_64) else if (through_top) 0 else edges.top_64;
            const height_64 = try ctx.layoutBox(child, x_64, cursor_64 + gap_64, width_64, s.inherited, depth + 1, ordinal, &.{});
            ordinal += 1;
            cursor_64 += gap_64 + height_64;
            if (cursor_64 > ctx.height_max_64) return error.DocumentTooTall;
            previous_bottom_64 = edges.bottom_64;
        }
        if (backlinks_laid) {} else if (backlinkLine(doc, parent)) |count| {
            // An anonymous block after the last child: its margin stays inside, the line has none.
            cursor_64 += previous_bottom_64 orelse 0;
            previous_bottom_64 = 0;
            const text_before = ctx.document.counts.texts;
            const line_style: inline_.Style = .{ .font_css_px = s.inherited.font_css_px, .line_height = s.inherited.line_height, .family = .body, .paint = s.inherited.paint };
            const empty: ir.Block = .{ .kind = .paragraph, .parent = parent, .first_child = ir.none, .next_sibling = ir.none, .src_start = 0, .src_end = 0, .run_start = 0, .run_len = 0, .attr = ir.none, .key = 0 };
            if (cursor_64 > ctx.height_max_64) return error.DocumentTooTall;
            cursor_64 += try ctx.layoutInline(ir.none, empty, x_64, @intCast(cursor_64), width_64, line_style, count);
            if (ctx.document.counts.texts > text_before) ctx.backlink_text = text_before;
        }
        if (!through_bottom) cursor_64 += previous_bottom_64 orelse 0;
        return cursor_64 - y_64;
    }

    /// Past the nesting limit: the leaf blocks of the subtree, stacked like paragraphs.
    fn layoutFlat(ctx: *Context, parent: u32, x_64: i32, y_64: i64, width_64: i32, inherited: Inherited, depth: u16) Document.LayoutError!i64 {
        const doc = ctx.doc;
        const gap_64 = ctx.units.length(metrics.block.margin_bottom_px);
        var cursor_64 = y_64;
        var first = true;
        for (parent + 1..doc.subtreeEnd(parent)) |index| {
            const block = doc.blocks.get(index);
            if (block.run_len == 0) continue;
            if (!first) cursor_64 += gap_64;
            first = false;
            if (cursor_64 > ctx.height_max_64) return error.DocumentTooTall;
            const s: inline_.Style = .{ .font_css_px = inherited.font_css_px, .line_height = inherited.line_height, .family = .body, .paint = inherited.paint };
            const top_64: i32 = @intCast(cursor_64);
            const text_before = ctx.document.counts.texts;
            const height_64 = try ctx.layoutInline(@intCast(index), block, x_64, top_64, width_64, s, 0);
            const own_text = ctx.document.counts.texts > text_before;
            ctx.document.boxes[ctx.document.counts.boxes] = .{
                .block = @intCast(index),
                .depth = depth + 1,
                .x_64 = x_64,
                .y_64 = top_64,
                .width_64 = width_64,
                .height_64 = height_64,
                .text = if (own_text) text_before else ir.none,
            };
            ctx.document.counts.boxes += 1;
            cursor_64 += height_64;
            if (cursor_64 > ctx.height_max_64) return error.DocumentTooTall;
        }
        return cursor_64 - y_64;
    }

    /// `index`'s margins as its parent's flow sees them (`edgeMargin`, each edge).
    fn edgeMargins(ctx: *Context, index: u32, parent: BoxStyle, first: bool, depth: u16) Margins {
        return .{
            .top_64 = ctx.edgeMargin(index, parent, first, depth, .top),
            .bottom_64 = ctx.edgeMargin(index, parent, lastShown(ctx.doc, index, ctx.document.details), depth, .bottom),
        };
    }

    const Edge = enum { top, bottom };

    /// One edge's margin of `index`: its own (zeroed when the parent zeroes its children's margins
    /// at that edge and `at_edge`), collapsed with the margins of the chain of first (last) children
    /// that no padding or border separates from it (CSS 2.1 §8.3.1). Walks the chain, not a tree:
    /// linear in its length, which stops at the nesting limit (past it the subtree is flat and
    /// nothing collapses through; `layoutFlat`). A recursion into both chains was exponential.
    fn edgeMargin(ctx: *Context, index: u32, parent: BoxStyle, at_edge: bool, depth: u16, edge: Edge) i32 {
        const doc = ctx.doc;
        var block = index;
        var container = parent;
        var at = at_edge;
        var level = depth;
        var margin_64: i32 = 0;
        while (true) {
            // An inline-block sits in an anonymous line box: no margin collapses through it.
            if (footnoteInlineBlock(doc, block)) return margin_64;
            const s = ctx.boxStyle(block, container.inherited);
            var own_64 = if (edge == .top) s.margin_top_64 else s.margin_bottom_64;
            if (container.zero_child_edges and at) own_64 = 0;
            margin_64 = @max(margin_64, own_64);
            const flow = s.content == null and s.fixed_height_64 == null;
            if (!flow or level + 1 >= limits.layout_nesting_max) return margin_64;
            const separated = switch (edge) {
                .top => s.padding_top_64 != 0 or s.border_top_64 != 0,
                .bottom => s.padding_bottom_64 != 0 or s.border_bottom_64 != 0,
            };
            if (separated) return margin_64;
            const child = switch (edge) {
                .top => firstShown(doc, block, ctx.document.details),
                .bottom => lastChild(doc, block, ctx.document.details),
            };
            if (child == ir.none) return margin_64;
            container = s;
            block = child;
            at = true;
            level += 1;
        }
    }

    /// Lays out a leaf block's text at (x, y), with its inline boxes and `backlinks` footnote
    /// back-links after it; returns its height (0 without text).
    fn layoutInline(ctx: *Context, index: u32, block: ir.Block, x_64: i32, y_64: i32, width_64: i32, s: inline_.Style, backlinks: u32) Document.LayoutError!i32 {
        const document = ctx.document;
        ctx.last_text = ir.none;
        ctx.last_trailing_count = 0;
        const fonts_in: inline_.Fonts = .{
            .faces = ctx.pipeline.faces,
            .positioning = ctx.positioning,
            .images = document.images,
            .image_width_64 = width_64,
            .label = .{ .text = document.label_text, .buffers = &document.lines_scratch, .pipeline = ctx.pipeline },
            .math = &document.math_scratch,
        };
        const assembled = inline_.assemble(ctx.doc, block, index, s, ctx.units, fonts_in, document.inline_scratch, backlinks);
        if (assembled.text.len == 0) return 0;
        const strut = inline_.strut(ctx.pipeline.faces, s, ctx.units, ctx.positioning);
        // `white-space: pre` without `:set wrap` never wraps: its lines may pass the box (the
        // clip cuts them). With `:set wrap` it soft-wraps at the content width instead.
        const wrap_width_64: i32 = if (s.preformatted and !ctx.document.wrap_code) unbounded_width_64 else width_64;
        const laid_out = lines.layout(ctx.pipeline, &document.lines_scratch, assembled.text, assembled.spans, wrap_width_64, strut, ctx.positioning) catch |err| switch (err) {
            error.ParagraphTooTall => return error.DocumentTooTall,
            error.ShapeFailed, error.TooManyGlyphs => |other| return other,
        };
        // A `pre` line wraps only at the width limit: more lines than the text's own.
        if (s.preformatted and !ctx.document.wrap_code and laid_out.lines.len > std.mem.countScalar(u8, assembled.text, '\n') + 1) document.counts.too_wide += 1;
        lines.alignLines(&document.lines_scratch, laid_out, width_64, s.text_align);
        if (s.preformatted) ctx.codeBackgrounds(assembled, laid_out, x_64, y_64);
        const counts = &document.counts;
        var t = try ctx.storeText(laid_out, assembled.text, x_64, y_64);
        try fragments.emit(ctx.fragmentContext(assembled, strut, s), laid_out, x_64, y_64, .{
            .rects = document.rects,
            .rect_count = &counts.rects,
            .inline_rects = &counts.inline_rects,
            .inline_rects_max = document.inline_rects_max,
            .fragments = document.fragments,
            .fragment_count = &counts.fragments,
        });
        t.fragment_end = counts.fragments;
        document.pushText(t);
        const main_text = counts.texts - 1;
        ctx.last_text = main_text;
        ctx.last_trailing_count = assembled.trailing_count;
        ctx.last_trailing_spans = assembled.trailing_spans;
        try ctx.placeImageLabels(assembled, main_text, x_64, y_64);
        try ctx.placeMath(assembled, main_text, x_64, y_64);
        for (assembled.math_errors) |range| {
            if (counts.math_errors == document.math_errors.len) break; // `Sizes.math_boxes` bounds it
            document.math_errors[counts.math_errors] = .{ .text = main_text, .start = range.start, .end = range.end, .kind = range.kind };
            counts.math_errors += 1;
        }
        return laid_out.height_64;
    }

    /// A measured Mermaid label: the CSS box the layout uses, and the shaped paragraph's height
    /// in 1/64 px (labels are laid out again when they are emitted).
    const DiagramLabel = struct { box: diagram.layered.LabelBox = .{}, height_64: i32 = 0 };

    /// Mermaid's HTML node labels have a fixed 120 px content box (classic `look`); the node's
    /// shape is sized from that box, not from the text's ink. Edge labels are as wide as their
    /// text; both are 24 px per line (16 px at line-height 1.5).
    fn measureDiagramLabel(ctx: *Context, bytes: []const u8, wrap_css: f64, node: bool) Document.LayoutError!DiagramLabel {
        if (bytes.len == 0) return .{};
        // Mermaid's HTML label starts as `table-cell` (nowrap) inside a 120 px box: a short label
        // fills the box, while one unbreakable word wider than it makes the box as wide as the
        // word. A label with spaces then wraps at that width.
        const width_css: f64 = if (node) @max(node_label_width_css, unitToCss(ctx, try ctx.longestDiagramWord(bytes))) else wrap_css;
        const laid = ctx.layoutDiagramText(bytes, width_css) catch |err| switch (err) {
            error.ParagraphTooTall => return error.DocumentTooTall,
            error.ShapeFailed, error.TooManyGlyphs => |other| return other,
        };
        if (laid.lines.len == 0 or laid.height_64 == 0) return .{};
        var width_64: i32 = 0;
        for (laid.lines) |line| width_64 = @max(width_64, line.width_64);
        return .{
            .box = .{
                .width = if (node) width_css else unitToCss(ctx, width_64),
                .height = unitToCss(ctx, laid.height_64),
                .lines = @intCast(laid.lines.len),
            },
            .height_64 = laid.height_64,
        };
    }

    /// The widest whitespace-separated word in a label, as CSS px (a long unbreakable word sets
    /// Mermaid's HTML label width; everything else uses the 120 px box).
    fn longestDiagramWord(ctx: *Context, bytes: []const u8) Document.LayoutError!i32 {
        var widest: i32 = 0;
        var start: usize = 0;
        var i: usize = 0;
        while (i <= bytes.len) : (i += 1) {
            if (i < bytes.len and bytes[i] != ' ' and bytes[i] != '\t' and bytes[i] != '\n' and bytes[i] != '\r') continue;
            if (i > start) {
                const laid = ctx.layoutDiagramText(bytes[start..i], @floatFromInt(limits.layout_height_px_max)) catch |err| switch (err) {
                    error.ParagraphTooTall => return error.DocumentTooTall,
                    error.ShapeFailed, error.TooManyGlyphs => |other| return other,
                };
                widest = @max(widest, maxLineWidth(laid));
            }
            start = i + 1;
        }
        return widest;
    }

    fn layoutDiagramText(ctx: *Context, bytes: []const u8, wrap_css: f64) lines.Error!lines.Paragraph {
        return ctx.layoutDiagramTextStyled(bytes, wrap_css, diagram.metrics.font_css_px, 1.5, .diagram_text, false);
    }

    fn layoutDiagramTextStyled(ctx: *Context, bytes: []const u8, wrap_css: f64, font_css: f64, line_height: f64, paint: Paint, bold: bool) lines.Error!lines.Paragraph {
        const u = ctx.units;
        const s: inline_.Style = .{ .font_css_px = @floatCast(font_css), .line_height = @floatCast(line_height), .family = .body, .paint = paint, .bold = bold };
        const strut = inline_.strut(ctx.pipeline.faces, s, u, ctx.positioning);
        const spans = [1]lines.Span{.{
            .end = @intCast(bytes.len),
            .format = .{ .family = .body, .style = if (bold) .bold else .regular },
            .size_64 = u.glyphSize(@floatCast(font_css)),
            .tag = @backingInt(paint),
        }};
        const wrap_64: i32 = if (wrap_css >= 1_000_000) unbounded_width_64 else u.length(@floatCast(wrap_css));
        return lines.layout(ctx.pipeline, &ctx.document.lines_scratch, bytes, &spans, wrap_64, strut, ctx.positioning);
    }

    /// Lays out one Mermaid fence (M8, DESIGN §13): the header picks the diagram parser. The
    /// flowchart path measures labels, runs dagre, then emits its scene; sequence and pie (8b)
    /// have their own functions. Anything the parser or the layout refuses is drawn as its fence
    /// source, like a code block.
    fn layoutDiagram(ctx: *Context, index: u32, x_64: i32, y_64: i32, width_64: i32) Document.LayoutError!i32 {
        const document = ctx.document;
        const doc = ctx.doc;
        const block = doc.blocks.get(index);
        if (document.diagram_count >= limits.diagrams_per_doc_max or
            document.counts.diagrams >= document.diagrams.len or
            document.diagram_workspace == null)
        {
            return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        }
        const workspace = if (document.diagram_workspace) |*w| w else unreachable;
        const source = doc.runText(block.run_start);
        const diagrams_before = document.counts.diagrams;
        const height_64 = try switch (diagram.headerKind(source)) {
            .flowchart => ctx.layoutFlowchart(index, source, workspace, x_64, y_64, width_64),
            .sequence => ctx.layoutSequence(index, source, workspace, x_64, y_64, width_64),
            .pie => ctx.layoutPie(index, source, workspace, x_64, y_64, width_64),
            .class => ctx.layoutClass(index, source, workspace, x_64, y_64, width_64),
            .state => ctx.layoutState(index, source, workspace, x_64, y_64, width_64),
            .er => ctx.layoutEr(index, source, workspace, x_64, y_64, width_64),
            .gantt => ctx.layoutGantt(index, source, workspace, x_64, y_64, width_64),
            .other => ctx.layoutDiagramSource(index, x_64, y_64, width_64),
        };
        // Only a diagram that actually rendered a scene spends a slot; unsupported or refused
        // fences fall back to their source above and must not starve later valid diagrams.
        if (document.counts.diagrams != diagrams_before) document.diagram_count += 1;
        return height_64;
    }

    /// The flowchart path: cmark's fence text through the flowchart parser, Mermaid's measured
    /// labels through dagre's layered layout, then the scene's node shapes, edge curves and labels.
    /// The scene draws at 1× in a clip and pans/zooms if wider than the content width (ADR-085/087).
    fn layoutFlowchart(ctx: *Context, index: u32, source: []const u8, workspace: *diagram.Workspace, x_64: i32, y_64: i32, width_64: i32) Document.LayoutError!i32 {
        const graph = diagram.parser.parse(source, workspace.parser) catch {
            return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        };
        if (graph.nodes.len == 0) return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        const node_labels = workspace.scene.node_labels[0..graph.nodes.len];
        const edge_labels = workspace.scene.edge_labels[0..graph.edges.len];
        const cluster_labels = workspace.scene.cluster_labels[0..graph.clusters.len];
        for (graph.nodes, 0..) |node, i| {
            const bytes = graph.text[node.label.start..][0..node.label.len];
            node_labels[i] = (try ctx.measureDiagramLabel(bytes, diagram.metrics.wrapping_width, true)).box;
        }
        for (graph.edges, 0..) |edge, i| {
            const bytes = graph.text[edge.label.start..][0..edge.label.len];
            edge_labels[i] = (try ctx.measureDiagramLabel(bytes, diagram.metrics.edge_label_max_width, false)).box;
        }
        for (graph.clusters, 0..) |cluster, i| {
            const bytes = graph.text[cluster.title.start..][0..cluster.title.len];
            cluster_labels[i] = (try ctx.measureDiagramLabel(bytes, 100000.0, false)).box;
        }
        const scene = diagram.scene.build(graph, node_labels, edge_labels, cluster_labels, .{
            .rankdir = graph.rankdir,
            .node_spacing = diagram.metrics.node_spacing,
            .rank_spacing = diagram.metrics.rank_spacing,
            .margin = diagram.metrics.diagram_padding,
        }, &workspace.scene, &workspace.layered) catch {
            return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        };
        const fit: f64 = 1.0;
        const natural_width_64: i32 = @intFromFloat(@ceil(scene.width * @as(f64, ctx.units.scale) * 64.0));
        const height_64: i32 = @intFromFloat(@ceil(scene.height * @as(f64, ctx.units.scale) * 64.0));
        if (height_64 <= 0) return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        const clip = try ctx.diagramClip(index, x_64, y_64, width_64, height_64, natural_width_64);
        const rect_start = ctx.document.counts.rects;
        const text_start = ctx.document.counts.texts;
        for (scene.clusters) |cluster| try ctx.emitDiagramCluster(index, cluster, graph, x_64, y_64, fit);
        for (scene.edges) |edge| try ctx.emitDiagramEdge(index, edge, graph, scene.points, x_64, y_64, fit);
        for (scene.nodes) |node| try ctx.emitDiagramNode(index, node, graph, x_64, y_64, fit);
        for (scene.nodes) |node| {
            const source_node = graph.nodes[node.node];
            const bytes = graph.text[source_node.label.start..][0..source_node.label.len];
            if (bytes.len == 0) continue;
            try ctx.emitDiagramLabelStyled(index, bytes, node.label_x, node.label_y, node.label_width, node.label_height, diagram.metrics.wrapping_width, source_node.style.color, .{ .bold = source_node.style.bold orelse false }, x_64, y_64, fit);
        }
        for (scene.edges) |edge| {
            const source_edge = graph.edges[edge.edge];
            const bytes = graph.text[source_edge.label.start..][0..source_edge.label.len];
            if (bytes.len == 0) continue;
            // Mermaid's edge-label background: 0.4 alpha of its label colour, no rounding.
            try ctx.emitDiagramRect(.{
                .x_64 = diagramAt(ctx, x_64, edge.label_x - edge.label_width / 2, fit),
                .y_64 = diagramAt(ctx, y_64, edge.label_y - edge.label_height / 2, fit),
                .width_64 = diagramLength(ctx, edge.label_width, fit),
                .height_64 = diagramLength(ctx, edge.label_height, fit),
                .fill = .diagram_edge_label_bg,
            });
            try ctx.emitDiagramLabelStyled(index, bytes, edge.label_x, edge.label_y, edge.label_width, edge.label_height, diagram.metrics.edge_label_max_width, source_edge.style.color, .{ .bold = source_edge.style.bold orelse false }, x_64, y_64, fit);
        }
        ctx.clipDiagramContent(clip, rect_start, text_start);
        return height_64;
    }

    fn emitDiagramCluster(ctx: *Context, index: u32, cluster: diagram.scene.PlacedCluster, graph: diagram.parser.Graph, x_64: i32, y_64: i32, fit: f64) Document.LayoutError!void {
        const source = graph.clusters[cluster.cluster];
        const u = ctx.units;
        const left = cluster.x - cluster.width / 2;
        const top = cluster.y - cluster.height / 2;
        const fill = diagramColor(source.style.fill);
        const stroke = diagramColor(source.style.stroke);
        const fill_alpha = source.style.fill_alpha orelse 255;
        const stroke_alpha = source.style.stroke_alpha orelse 255;
        const border_css = source.style.stroke_width orelse 1.0;
        const dashed = source.style.dashed orelse false;
        try ctx.emitDiagramRect(.{
            .x_64 = diagramAt(ctx, x_64, left, fit),
            .y_64 = diagramAt(ctx, y_64, top, fit),
            .width_64 = diagramLength(ctx, cluster.width, fit),
            .height_64 = diagramLength(ctx, cluster.height, fit),
            .fill = .diagram_cluster_fill,
            .fill_color = fill,
            .fill_alpha = fill_alpha,
            .border_64 = if (dashed) 0 else @max(u.border(@floatCast(border_css)), 64),
            .border_paint = .diagram_cluster_stroke,
            .border_color = stroke,
            .border_alpha = stroke_alpha,
        });
        if (dashed) {
            const thickness_64 = @max(u.border(@floatCast(border_css)), 64);
            const dash = source.style.dash_len orelse 3.0;
            var phase: f64 = 0;
            const corners = [_]diagram.scene.Point{
                .{ .x = left, .y = top },
                .{ .x = left + cluster.width, .y = top },
                .{ .x = left + cluster.width, .y = top + cluster.height },
                .{ .x = left, .y = top + cluster.height },
            };
            for (corners, 0..) |a, i| {
                try ctx.emitDiagramLinePaint(a, corners[(i + 1) % corners.len], thickness_64, strokeColorWithAlpha(source.style.stroke, stroke_alpha), dash, &phase, .diagram_cluster_stroke, x_64, y_64, fit);
            }
        }
        const bytes = graph.text[source.title.start..][0..source.title.len];
        if (bytes.len == 0) return;
        try ctx.emitDiagramLabelStyled(index, bytes, cluster.label_x, cluster.label_y, cluster.label_width, cluster.label_height, 100000.0, source.style.color, .{ .bold = source.style.bold orelse false }, x_64, y_64, fit);
    }

    /// A diagram primitive in CSS px (sequence and pie): floats converted at `fit` when emitted.
    const CssRect = struct {
        x: f64,
        y: f64,
        width: f64,
        height: f64,
        fill: Paint,
        fill_color: ?style.theme.Rgba8 = null,
        fill_alpha: u8 = 255,
        border: Paint = .border_default,
        border_color: ?style.theme.Rgba8 = null,
        border_css: f64 = 0,
        border_alpha: u8 = 255,
        radius_css: f64 = 0,
        shape: Shape = .box,
        rotation: f32 = 0,
        arc_start: f32 = 0,
        arc_sweep: f32 = 0,
    };

    fn emitDiagramCssRect(ctx: *Context, css: CssRect, x_64: i32, y_64: i32, fit: f64) Document.LayoutError!void {
        const u = ctx.units;
        try ctx.emitDiagramRect(.{
            .x_64 = diagramAt(ctx, x_64, css.x, fit),
            .y_64 = diagramAt(ctx, y_64, css.y, fit),
            .width_64 = diagramLength(ctx, css.width, fit),
            .height_64 = diagramLength(ctx, css.height, fit),
            .fill = css.fill,
            .fill_color = css.fill_color,
            .fill_alpha = css.fill_alpha,
            .radius_64 = if (css.radius_css > 0) u.length(@floatCast(css.radius_css)) else 0,
            .border_64 = if (css.border_css > 0) @max(u.border(@floatCast(css.border_css)), 64) else 0,
            .border_paint = css.border,
            .border_color = css.border_color,
            .border_alpha = css.border_alpha,
            .shape = css.shape,
            .rotation = css.rotation,
            .arc_start = css.arc_start,
            .arc_sweep = css.arc_sweep,
        });
    }

    fn emitCssLine(ctx: *Context, a: diagram.scene.Point, b: diagram.scene.Point, width_css: f64, dash_css: f64, paint: Paint, x_64: i32, y_64: i32, fit: f64) Document.LayoutError!void {
        const thickness_64 = @max(ctx.units.length(@floatCast(width_css)), 32);
        var phase: f64 = 0;
        try ctx.emitDiagramLinePaint(a, b, thickness_64, null, dash_css, &phase, paint, x_64, y_64, fit);
    }

    /// The diagram label box uses a `u16` line count; the layered layout's uses `u32`.
    fn layeredLabel(box: diagram.LabelBox) diagram.layered.LabelBox {
        return .{ .width = box.width, .height = box.height, .lines = box.lines };
    }

    /// Measures a label that wraps at `wrap_css` with no minimum width (a note): a one-line
    /// label takes its natural width, a wrapped one fills Mermaid's max-width box.
    fn measureWrappedLabel(ctx: *Context, bytes: []const u8, wrap_css: f64, font_css: f64, line_height: f64, bold: bool, paint: Paint) Document.LayoutError!diagram.LabelBox {
        if (bytes.len == 0) return .{};
        const laid = ctx.layoutDiagramTextStyled(bytes, wrap_css, font_css, line_height, paint, bold) catch |err| switch (err) {
            error.ParagraphTooTall => return error.DocumentTooTall,
            error.ShapeFailed, error.TooManyGlyphs => |other| return other,
        };
        if (laid.lines.len == 0) return .{};
        var width_64: i32 = 0;
        for (laid.lines) |line| width_64 = @max(width_64, line.width_64);
        return .{
            .width = if (laid.lines.len > 1) wrap_css else unitToCss(ctx, width_64),
            .height = unitToCss(ctx, laid.height_64),
            .lines = @intCast(laid.lines.len),
        };
    }

    /// Measures a sequence/pie label that never wraps (Mermaid's `wrap: false`).
    fn measureStyledLabel(ctx: *Context, bytes: []const u8, font_css: f64, line_height: f64, paint: Paint, bold: bool) Document.LayoutError!diagram.LabelBox {
        if (bytes.len == 0) return .{};
        const laid = ctx.layoutDiagramTextStyled(bytes, 1e9, font_css, line_height, paint, bold) catch |err| switch (err) {
            error.ParagraphTooTall => return error.DocumentTooTall,
            error.ShapeFailed, error.TooManyGlyphs => |other| return other,
        };
        if (laid.lines.len == 0) return .{};
        var width_64: i32 = 0;
        for (laid.lines) |line| width_64 = @max(width_64, line.width_64);
        return .{
            .width = unitToCss(ctx, width_64),
            .height = unitToCss(ctx, laid.height_64),
            .lines = @intCast(laid.lines.len),
        };
    }

    fn emitSequenceText(ctx: *Context, index: u32, bytes: []const u8, center_x: f64, center_y: f64, box_width: f64, box_height: f64, label_style: DiagramLabelStyle, x_64: i32, y_64: i32, fit: f64) Document.LayoutError!void {
        if (bytes.len == 0) return;
        try ctx.emitDiagramLabelStyled(index, bytes, center_x, center_y, box_width, box_height, 1e9, null, label_style, x_64, y_64, fit);
    }

    /// Lays out a sequence diagram (M8 task 8b): the parser's bounded line model, every label
    /// measured with our shaper, Mermaid's classic sequence layout, then lifelines, blocks,
    /// activations, notes, messages and the mirrored actor row.
    fn layoutSequence(ctx: *Context, index: u32, source: []const u8, workspace: *diagram.Workspace, x_64: i32, y_64: i32, width_64: i32) Document.LayoutError!i32 {
        const model = diagram.sequence.parse(source, workspace.sequence) catch {
            return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        };
        if (model.labels.len > workspace.sequence.label_boxes.len) return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        for (model.labels, 0..) |ref, i| {
            const bytes = model.text[ref.start..][0..ref.len];
            workspace.sequence.label_boxes[i] = try ctx.measureStyledLabel(bytes, diagram.sequence.metrics.font_css_px, diagram.sequence.metrics.line_height, .diagram_sequence_signal_text, false);
        }
        const scene = diagram.sequence.layout(model, workspace.sequence.label_boxes[0..model.labels.len], &workspace.sequence) catch {
            return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        };
        if (scene.width <= 0 or scene.height <= 0) return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        const fit: f64 = 1.0;
        const natural_width_64: i32 = @intFromFloat(@ceil(scene.width * @as(f64, ctx.units.scale) * 64.0));
        const height_64: i32 = @intFromFloat(@ceil(scene.height * @as(f64, ctx.units.scale) * 64.0));
        if (height_64 <= 0) return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        const clip = try ctx.diagramClip(index, x_64, y_64, width_64, height_64, natural_width_64);
        const rect_start = ctx.document.counts.rects;
        const text_start = ctx.document.counts.texts;
        try ctx.emitSequenceScene(index, model, scene, x_64, y_64, fit);
        ctx.clipDiagramContent(clip, rect_start, text_start);
        return height_64;
    }

    fn emitSequenceScene(ctx: *Context, index: u32, model: diagram.sequence.Model, scene: diagram.sequence.Scene, x_64: i32, y_64: i32, fit: f64) Document.LayoutError!void {
        const point = struct {
            fn at(x: f64, y: f64) diagram.scene.Point {
                return .{ .x = x, .y = y };
            }
        }.at;
        // Mermaid paints the lifelines below every other element.
        for (scene.actors) |actor| {
            const center = actor.x + actor.width / 2;
            try ctx.emitCssLine(point(center, actor.lifeline_top), point(center, actor.footer_y), 0.5, 0, .diagram_sequence_lifeline, x_64, y_64, fit);
        }
        for (scene.blocks) |block| {
            try ctx.emitBlockOutline(index, model, block, x_64, y_64, fit);
        }
        for (scene.sections) |section| {
            const block = scene.blocks[section.block];
            try ctx.emitCssLine(point(block.x1, section.y), point(block.x2, section.y), 2, 3, .diagram_sequence_loop_line, x_64, y_64, fit);
            if (section.label_index != diagram.sequence.none) {
                const bytes = model.text[model.labels[section.label_index].start..][0..model.labels[section.label_index].len];
                try ctx.emitSequenceText(index, bytes, (block.x1 + block.x2) / 2, section.y + 18, @max(block.x2 - block.x1, 1), 0, .{ .paint = .diagram_sequence_label_text, .line_height = diagram.sequence.metrics.line_height }, x_64, y_64, fit);
            }
        }
        for (scene.actors) |actor| {
            try ctx.emitSequenceActorBox(model, actor, false, x_64, y_64, fit);
        }
        for (scene.activations) |activation| {
            try ctx.emitDiagramCssRect(.{
                .x = activation.x,
                .y = activation.top,
                .width = diagram.sequence.metrics.activation_width,
                .height = @max(activation.bottom - activation.top, 1),
                .fill = .diagram_sequence_activation_fill,
                .border = .diagram_sequence_activation_stroke,
                .border_css = 1,
            }, x_64, y_64, fit);
        }
        for (scene.notes) |note| {
            try ctx.emitDiagramCssRect(.{
                .x = note.x,
                .y = note.y,
                .width = note.width,
                .height = note.height,
                .fill = .diagram_sequence_note_fill,
                .border = .diagram_sequence_note_stroke,
                .border_css = 1,
            }, x_64, y_64, fit);
            const event = model.events[note.event];
            const bytes = if (event.label_index != diagram.sequence.none) model.text[model.labels[event.label_index].start..][0..model.labels[event.label_index].len] else "";
            try ctx.emitSequenceText(index, bytes, note.x + note.width / 2, note.y + note.height / 2, note.width, note.height, .{ .paint = .diagram_sequence_note_text, .line_height = diagram.sequence.metrics.line_height }, x_64, y_64, fit);
        }
        for (scene.messages) |message| {
            try ctx.emitSequenceMessage(index, model, message, x_64, y_64, fit);
        }
        for (scene.actors) |actor| {
            try ctx.emitSequenceActorBox(model, actor, true, x_64, y_64, fit);
            const center = actor.x + actor.width / 2;
            const label_y = if (model.actors[actor.actor].kind == .actor) actor.y + 67.5 else actor.y + actor.height / 2;
            const footer_y = if (model.actors[actor.actor].kind == .actor) actor.footer_y + 67.5 else actor.footer_y + actor.height / 2;
            const bytes = model.text[model.actors[actor.actor].label.start..][0..model.actors[actor.actor].label.len];
            try ctx.emitSequenceText(index, bytes, center, label_y, actor.width, actor.height, .{ .paint = .diagram_sequence_actor_text, .line_height = diagram.sequence.metrics.line_height }, x_64, y_64, fit);
            try ctx.emitSequenceText(index, bytes, center, footer_y, actor.width, actor.height, .{ .paint = .diagram_sequence_actor_text, .line_height = diagram.sequence.metrics.line_height }, x_64, y_64, fit);
        }
        if (scene.title_index != diagram.sequence.none) {
            const bytes = model.text[model.labels[scene.title_index].start..][0..model.labels[scene.title_index].len];
            const box = ctx.measureStyledLabel(bytes, diagram.sequence.metrics.font_css_px, diagram.sequence.metrics.line_height, .diagram_sequence_signal_text, false) catch diagram.LabelBox{};
            try ctx.emitSequenceText(index, bytes, scene.title_x, scene.title_y + box.height / 2, 0, box.height, .{ .paint = .diagram_sequence_signal_text, .line_height = diagram.sequence.metrics.line_height }, x_64, y_64, fit);
        }
    }

    fn emitBlockOutline(ctx: *Context, index: u32, model: diagram.sequence.Model, block: diagram.sequence.PlacedBlock, x_64: i32, y_64: i32, fit: f64) Document.LayoutError!void {
        const point = struct {
            fn at(x: f64, y: f64) diagram.scene.Point {
                return .{ .x = x, .y = y };
            }
        }.at;
        try ctx.emitCssLine(point(block.x1, block.y1), point(block.x2, block.y1), 2, 2, .diagram_sequence_loop_line, x_64, y_64, fit);
        try ctx.emitCssLine(point(block.x2, block.y1), point(block.x2, block.y2), 2, 2, .diagram_sequence_loop_line, x_64, y_64, fit);
        try ctx.emitCssLine(point(block.x1, block.y2), point(block.x2, block.y2), 2, 2, .diagram_sequence_loop_line, x_64, y_64, fit);
        try ctx.emitCssLine(point(block.x1, block.y1), point(block.x1, block.y2), 2, 2, .diagram_sequence_loop_line, x_64, y_64, fit);
        const label_width = diagram.sequence.metrics.label_box_width;
        const label_height = diagram.sequence.metrics.label_box_height;
        try ctx.emitDiagramCssRect(.{
            .x = block.x1,
            .y = block.y1,
            .width = label_width,
            .height = label_height,
            .fill = .diagram_sequence_label_fill,
            .border = .diagram_sequence_label_stroke,
            .border_css = 1,
        }, x_64, y_64, fit);
        const kind_name = switch (block.kind) {
            .loop => "loop",
            .alt => "alt",
            .opt => "opt",
            .par => "par",
        };
        try ctx.emitSequenceText(index, kind_name, block.x1 + label_width / 2, block.y1 + label_height / 2, label_width, label_height, .{ .paint = .diagram_sequence_label_text, .line_height = diagram.sequence.metrics.line_height }, x_64, y_64, fit);
        if (block.title_index != diagram.sequence.none) {
            const bytes = model.text[model.labels[block.title_index].start..][0..model.labels[block.title_index].len];
            try ctx.emitSequenceText(index, bytes, (block.x1 + block.x2) / 2 + label_width / 2, block.y1 + 18, @max(block.x2 - block.x1 - label_width, 1), 0, .{ .paint = .diagram_sequence_label_text, .line_height = diagram.sequence.metrics.line_height }, x_64, y_64, fit);
        }
    }

    fn emitSequenceActorBox(ctx: *Context, model: diagram.sequence.Model, actor: diagram.sequence.PlacedActor, footer: bool, x_64: i32, y_64: i32, fit: f64) Document.LayoutError!void {
        const y = if (footer) actor.footer_y else actor.y;
        const center = actor.x + actor.width / 2;
        if (model.actors[actor.actor].kind == .actor) {
            // Mermaid's classic stick figure: head r = 15 at +10, arms at +33, legs to +60.
            try ctx.emitDiagramCssRect(.{
                .x = center - 15,
                .y = y + 10 - 15,
                .width = 30,
                .height = 30,
                .fill = .diagram_sequence_actor_text,
                .fill_color = .{ .r = 0, .g = 0, .b = 0, .a = 255 },
                .border = .diagram_sequence_actor_stroke,
                .border_css = 1,
                .shape = .diagram_ellipse,
            }, x_64, y_64, fit);
            const point = struct {
                fn at(px: f64, py: f64) diagram.scene.Point {
                    return .{ .x = px, .y = py };
                }
            }.at;
            try ctx.emitCssLine(point(center, y + 25), point(center, y + 45), 1, 0, .diagram_sequence_actor_stroke, x_64, y_64, fit);
            try ctx.emitCssLine(point(center - 18, y + 33), point(center + 18, y + 33), 1, 0, .diagram_sequence_actor_stroke, x_64, y_64, fit);
            try ctx.emitCssLine(point(center - 18, y + 60), point(center, y + 45), 1, 0, .diagram_sequence_actor_stroke, x_64, y_64, fit);
            try ctx.emitCssLine(point(center, y + 45), point(center + 16, y + 60), 1, 0, .diagram_sequence_actor_stroke, x_64, y_64, fit);
            return;
        }
        try ctx.emitDiagramCssRect(.{
            .x = actor.x,
            .y = y,
            .width = actor.width,
            .height = actor.height,
            .fill = .diagram_sequence_actor_fill,
            .border = .diagram_sequence_actor_stroke,
            .border_css = 1,
            .radius_css = 3,
        }, x_64, y_64, fit);
    }

    fn emitSequenceMessage(ctx: *Context, index: u32, model: diagram.sequence.Model, message: diagram.sequence.PlacedMessage, x_64: i32, y_64: i32, fit: f64) Document.LayoutError!void {
        const point = struct {
            fn at(x: f64, y: f64) diagram.scene.Point {
                return .{ .x = x, .y = y };
            }
        }.at;
        const event = model.events[message.event];
        const rightward = message.x1 <= message.x2;
        const direction: f64 = if (rightward) 1 else -1;
        const bidirectional = event.arrow.startHead() != .none;
        const line_x1 = if (message.numbered) message.x1 + (if (bidirectional and rightward) @as(f64, 12) else 6) else message.x1;
        const dash: f64 = if (event.arrow.dotted()) 3 else 0;
        const thickness: f64 = 1.5;
        if (event.from == event.to) {
            // Mermaid's cubic self-call: out 60 px, down 20 px, back to the lifeline.
            const start_x = if (message.numbered) message.x1 + 6 else message.x1;
            const p0 = point(start_x, message.y);
            const p1 = point(start_x + 60, message.y - 10);
            const p2 = point(start_x + 60, message.y + 30);
            const p3 = point(start_x, message.y + 20);
            var previous = p0;
            var step: u32 = 1;
            while (step <= 12) : (step += 1) {
                const t = @as(f64, @floatFromInt(step)) / 12;
                const u = 1 - t;
                const current = point(
                    u * u * u * p0.x + 3 * u * u * t * p1.x + 3 * u * t * t * p2.x + t * t * t * p3.x,
                    u * u * u * p0.y + 3 * u * u * t * p1.y + 3 * u * t * t * p2.y + t * t * t * p3.y,
                );
                try ctx.emitCssLine(previous, current, thickness, dash, .diagram_sequence_signal, x_64, y_64, fit);
                previous = current;
            }
            try ctx.emitSequenceHead(p3, point(-0.986, -0.164), event.arrow.endHead(), x_64, y_64, fit);
        } else {
            try ctx.emitCssLine(point(line_x1, message.y), point(message.x2, message.y), thickness, dash, .diagram_sequence_signal, x_64, y_64, fit);
            try ctx.emitSequenceHead(point(message.x2, message.y), point(direction, 0), event.arrow.endHead(), x_64, y_64, fit);
            try ctx.emitSequenceHead(point(line_x1, message.y), point(-direction, 0), event.arrow.startHead(), x_64, y_64, fit);
        }
        if (message.numbered) {
            try ctx.emitDiagramCssRect(.{
                .x = message.number_x - 6,
                .y = message.y - 6,
                .width = 12,
                .height = 12,
                .fill = .diagram_sequence_number_fill,
                .shape = .diagram_ellipse,
            }, x_64, y_64, fit);
            var buffer: [24]u8 = undefined;
            const label_text = formatNumber(&buffer, event.number);
            try ctx.emitSequenceText(index, label_text, message.number_x, message.y, 0, 12, .{ .font_css_px = 12, .line_height = 1.0, .paint = .diagram_sequence_number_text }, x_64, y_64, fit);
        }
        const bytes = if (event.label_index != diagram.sequence.none) model.text[model.labels[event.label_index].start..][0..model.labels[event.label_index].len] else "";
        try ctx.emitSequenceText(index, bytes, message.text_x, message.text_y, message.text_width, message.text_height, .{ .paint = .diagram_sequence_signal_text, .line_height = diagram.sequence.metrics.line_height }, x_64, y_64, fit);
    }

    fn emitSequenceHead(ctx: *Context, tip: diagram.scene.Point, direction: diagram.scene.Point, head: diagram.sequence.Arrow.Head, x_64: i32, y_64: i32, fit: f64) Document.LayoutError!void {
        const len = @sqrt(direction.x * direction.x + direction.y * direction.y);
        if (len < 1e-9) return;
        const dx = direction.x / len;
        const dy = direction.y / len;
        const tip_x = tip.x + dx * 2;
        const tip_y = tip.y + dy * 2;
        const angle: f32 = @floatCast(std.math.atan2(dy, dx));
        switch (head) {
            .none => {},
            .filled => {
                const center = diagram.scene.Point{ .x = tip_x - dx * 5.5, .y = tip_y - dy * 5.5 };
                try ctx.emitDiagramCssRect(.{
                    .x = center.x - 5.5,
                    .y = center.y - 5,
                    .width = 11,
                    .height = 10,
                    .fill = .diagram_sequence_signal,
                    .shape = .diagram_triangle,
                    .rotation = angle,
                }, x_64, y_64, fit);
            },
            .open => {
                const back = diagram.scene.Point{ .x = tip_x - dx * 9, .y = tip_y - dy * 9 };
                const px = -dy * 5;
                const py = dx * 5;
                try ctx.emitCssLine(.{ .x = tip_x, .y = tip_y }, .{ .x = back.x + px, .y = back.y + py }, 1.5, 0, .diagram_sequence_signal, x_64, y_64, fit);
                try ctx.emitCssLine(.{ .x = tip_x, .y = tip_y }, .{ .x = back.x - px, .y = back.y - py }, 1.5, 0, .diagram_sequence_signal, x_64, y_64, fit);
            },
            .cross => {
                const center = diagram.scene.Point{ .x = tip.x, .y = tip.y };
                const arm = 5.0;
                for ([_]f64{ std.math.pi / 4.0, -std.math.pi / 4.0 }) |a| {
                    const ax = @cos(a) * arm;
                    const ay = @sin(a) * arm;
                    try ctx.emitCssLine(.{ .x = center.x - ax, .y = center.y - ay }, .{ .x = center.x + ax, .y = center.y + ay }, 1.5, 0, .diagram_sequence_signal, x_64, y_64, fit);
                }
            },
        }
    }

    fn formatNumber(buffer: []u8, value: f64) []const u8 {
        if (value == @floor(value) and @abs(value) < 1e15) {
            return std.fmt.bufPrint(buffer, "{d}", .{@as(i64, @intFromFloat(value))}) catch buffer[0..0];
        }
        return std.fmt.bufPrint(buffer, "{d}", .{value}) catch buffer[0..0];
    }

    /// Lays out a Mermaid pie chart (M8 task 8b): sections, a title, the 450 px chart and the
    /// right-hand legend. Slice and legend colours come from the theme's `pie1`…`pie12` tokens.
    fn layoutPie(ctx: *Context, index: u32, source: []const u8, workspace: *diagram.Workspace, x_64: i32, y_64: i32, width_64: i32) Document.LayoutError!i32 {
        const model = diagram.pie.parse(source, workspace.pie) catch {
            return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        };
        if (model.labels.len > workspace.pie.label_boxes.len or model.sections.len > workspace.pie.legend_boxes.len) {
            return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        }
        for (model.labels, 0..) |ref, i| {
            const bytes = model.text[ref.start..][0..ref.len];
            const font = if (i == model.title_index) diagram.pie.metrics.title_css_px else diagram.pie.metrics.legend_text_css_px;
            workspace.pie.label_boxes[i] = try ctx.measureStyledLabel(bytes, font, 1.2, .diagram_pie_legend_text, false);
        }
        var buffer: [limits.diagram_label_bytes_max + 24]u8 = undefined;
        for (model.sections, 0..) |_, i| {
            const legend = diagram.pie.composeLegend(model, @intCast(i), &buffer);
            workspace.pie.legend_boxes[i] = try ctx.measureStyledLabel(legend, diagram.pie.metrics.legend_text_css_px, 1.2, .diagram_pie_legend_text, false);
        }
        const scene = diagram.pie.layout(model, workspace.pie.label_boxes[0..model.labels.len], workspace.pie.legend_boxes[0..model.sections.len], &workspace.pie) catch {
            return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        };
        const fit: f64 = 1.0;
        const natural_width_64: i32 = @intFromFloat(@ceil(scene.width * @as(f64, ctx.units.scale) * 64.0));
        const height_64: i32 = @intFromFloat(@ceil(scene.height * @as(f64, ctx.units.scale) * 64.0));
        if (height_64 <= 0) return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        const clip = try ctx.diagramClip(index, x_64, y_64, width_64, height_64, natural_width_64);
        const rect_start = ctx.document.counts.rects;
        const text_start = ctx.document.counts.texts;
        try ctx.emitPieScene(index, model, scene, x_64, y_64, fit);
        ctx.clipDiagramContent(clip, rect_start, text_start);
        return height_64;
    }

    fn emitPieScene(ctx: *Context, index: u32, model: diagram.pie.Model, scene: diagram.pie.Scene, x_64: i32, y_64: i32, fit: f64) Document.LayoutError!void {
        // Mermaid strokes the outer circle centred on r = radius + stroke/2; our SDF's border is
        // inset, so the quad reaches one more stroke width to put the ring's outside at 187.
        const outer = scene.radius + diagram.pie.metrics.outer_stroke_width;
        try ctx.emitDiagramCssRect(.{
            .x = scene.center_x - outer,
            .y = scene.center_y - outer,
            .width = 2 * outer,
            .height = 2 * outer,
            .fill = .diagram_pie_stroke,
            .fill_alpha = 0,
            .border = .diagram_pie_outer_stroke,
            .border_css = diagram.pie.metrics.outer_stroke_width,
            .shape = .diagram_ellipse,
        }, x_64, y_64, fit);
        const extent = scene.radius + diagram.pie.metrics.outer_stroke_width / 2;
        for (scene.slices) |slice| {
            try ctx.emitDiagramCssRect(.{
                .x = scene.center_x - extent,
                .y = scene.center_y - extent,
                .width = 2 * extent,
                .height = 2 * extent,
                .fill = style.theme.piePaint(slice.section),
                .fill_alpha = diagram.pie.metrics.slice_opacity,
                .border = .diagram_pie_stroke,
                .border_css = diagram.pie.metrics.outer_stroke_width,
                .border_alpha = diagram.pie.metrics.slice_opacity,
                .radius_css = scene.radius,
                .shape = .diagram_sector,
                .arc_start = @floatCast(slice.start),
                .arc_sweep = @floatCast(slice.sweep),
            }, x_64, y_64, fit);
            var buffer: [8]u8 = undefined;
            const label_text = std.fmt.bufPrint(&buffer, "{d}%", .{slice.percent}) catch "";
            try ctx.emitSequenceText(index, label_text, slice.label_x, slice.label_y + diagram.pie.metrics.slice_label_center_offset, 0, 0, .{ .font_css_px = diagram.pie.metrics.slice_text_css_px, .line_height = 1.2, .paint = .diagram_pie_slice_text }, x_64, y_64, fit);
        }
        if (scene.title_index != diagram.sequence.none) {
            const bytes = model.text[model.labels[scene.title_index].start..][0..model.labels[scene.title_index].len];
            const box = ctx.measurePieTitle(bytes) catch diagram.LabelBox{};
            try ctx.emitSequenceText(index, bytes, scene.title_x, scene.title_y, box.width, box.height, .{ .font_css_px = diagram.pie.metrics.title_css_px, .line_height = 1.2, .paint = .diagram_pie_title }, x_64, y_64, fit);
        }
        var buffer: [limits.diagram_label_bytes_max + 24]u8 = undefined;
        for (scene.legends) |legend| {
            try ctx.emitDiagramCssRect(.{
                .x = legend.x,
                .y = legend.y,
                .width = diagram.pie.metrics.legend_rect_size,
                .height = diagram.pie.metrics.legend_rect_size,
                .fill = style.theme.piePaint(legend.section),
            }, x_64, y_64, fit);
            const legend_text = diagram.pie.composeLegend(model, legend.section, &buffer);
            const box = ctx.measureStyledLabel(legend_text, diagram.pie.metrics.legend_text_css_px, 1.2, .diagram_pie_legend_text, false) catch diagram.LabelBox{};
            try ctx.emitSequenceText(index, legend_text, legend.x + 22 + box.width / 2, legend.y + 8, box.width, box.height, .{ .font_css_px = diagram.pie.metrics.legend_text_css_px, .line_height = 1.2, .paint = .diagram_pie_legend_text }, x_64, y_64, fit);
        }
    }

    /// Measures a pie title (the document's general label measurer, at the title's 25 px).
    fn measurePieTitle(ctx: *Context, bytes: []const u8) Document.LayoutError!diagram.LabelBox {
        return ctx.measureStyledLabel(bytes, diagram.pie.metrics.title_css_px, 1.2, .diagram_pie_title, false);
    }

    /// Lays out one class diagram (M8 task 8c): the class parser's model, every label measured
    /// with its Mermaid font, the classic class-box geometry through dagre, then the primitive
    /// scene's boxes, dividers, relation curves, markers, multiplicities and notes.
    fn layoutClass(ctx: *Context, index: u32, source: []const u8, workspace: *diagram.Workspace, x_64: i32, y_64: i32, width_64: i32) Document.LayoutError!i32 {
        const model = diagram.class.parse(source, workspace.class) catch {
            return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        };
        if (model.labels.len > workspace.class.label_boxes.len) return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        for (model.labels, 0..) |label, i| {
            const bytes = model.text[label.text.start..][0..label.text.len];
            workspace.class.label_boxes[i] = switch (label.kind) {
                .title => layeredLabel(try ctx.measureStyledLabel(bytes, diagram.class.metrics.font_css_px, diagram.class.metrics.line_height, .diagram_class_text, true)),
                .multiplicity => layeredLabel(try ctx.measureStyledLabel(bytes, diagram.class.metrics.terminal_font_css_px, diagram.class.metrics.line_height, .diagram_class_text, false)),
                .note => layeredLabel(try ctx.measureWrappedLabel(bytes, diagram.class.metrics.note_wrap, diagram.class.metrics.font_css_px, diagram.class.metrics.line_height, false, .diagram_sequence_note_text)),
                .annotation, .member, .method, .relation => layeredLabel(try ctx.measureStyledLabel(bytes, diagram.class.metrics.font_css_px, diagram.class.metrics.line_height, .diagram_class_text, false)),
            };
        }
        const scene = diagram.class.layout(model, workspace.class.label_boxes[0..model.labels.len], &workspace.class, &workspace.primitive, &workspace.scene, &workspace.layered) catch {
            return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        };
        const height_64 = try ctx.emitPrimitiveScene(index, model.text, scene, x_64, y_64, width_64);
        if (height_64 <= 0) return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        return height_64;
    }

    /// Lays out one state diagram (M8 task 8c): state labels at Mermaid's 120 px minimum box,
    /// the transitions through dagre, then the pseudo-state circles, arrows, notes and labels.
    fn layoutState(ctx: *Context, index: u32, source: []const u8, workspace: *diagram.Workspace, x_64: i32, y_64: i32, width_64: i32) Document.LayoutError!i32 {
        const model = diagram.state.parse(source, workspace.state) catch {
            return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        };
        if (model.labels.len > workspace.state.label_boxes.len) return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        for (model.labels, 0..) |label, i| {
            const bytes = model.text[label.text.start..][0..label.text.len];
            workspace.state.label_boxes[i] = switch (label.kind) {
                .state => (try ctx.measureDiagramLabel(bytes, diagram.state.metrics.min_width, true)).box,
                .transition => layeredLabel(try ctx.measureStyledLabel(bytes, diagram.state.metrics.font_css_px, diagram.state.metrics.line_height, .diagram_text, false)),
                .note => layeredLabel(try ctx.measureWrappedLabel(bytes, diagram.state.metrics.min_width, diagram.state.metrics.font_css_px, diagram.state.metrics.line_height, false, .diagram_sequence_note_text)),
            };
        }
        const scene = diagram.state.layout(model, workspace.state.label_boxes[0..model.labels.len], &workspace.state, &workspace.primitive, &workspace.scene, &workspace.layered) catch {
            return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        };
        const height_64 = try ctx.emitPrimitiveScene(index, model.text, scene, x_64, y_64, width_64);
        if (height_64 <= 0) return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        return height_64;
    }

    /// Lays out one ER diagram (M8 task 8c): entity names and attribute columns measured at
    /// Mermaid's sizes, the entity boxes through dagre, then the rows, dividers, crow's-foot
    /// cardinalities and relationship labels.
    fn layoutEr(ctx: *Context, index: u32, source: []const u8, workspace: *diagram.Workspace, x_64: i32, y_64: i32, width_64: i32) Document.LayoutError!i32 {
        const model = diagram.er.parse(source, workspace.er) catch {
            return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        };
        if (model.labels.len > workspace.er.label_boxes.len) return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        for (model.labels, 0..) |label, i| {
            const bytes = model.text[label.text.start..][0..label.text.len];
            workspace.er.label_boxes[i] = switch (label.kind) {
                .relation => layeredLabel(try ctx.measureStyledLabel(bytes, diagram.er.metrics.label_font_css_px, diagram.er.metrics.line_height, .diagram_text, false)),
                .name, .attribute_type, .attribute_name, .attribute_keys, .attribute_comment => layeredLabel(try ctx.measureStyledLabel(bytes, diagram.er.metrics.font_css_px, diagram.er.metrics.line_height, .diagram_text, false)),
            };
        }
        const scene = diagram.er.layout(model, workspace.er.label_boxes[0..model.labels.len], &workspace.er, &workspace.primitive, &workspace.scene, &workspace.layered) catch {
            return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        };
        const height_64 = try ctx.emitPrimitiveScene(index, model.text, scene, x_64, y_64, width_64);
        if (height_64 <= 0) return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        return height_64;
    }

    /// Lays out one gantt chart (M8 task 8d): the line model, natural label measurements, the
    /// width-dependent timeline scale and d3 ticks, then the classic bars/grid/title scene at
    /// the column width (Mermaid's `useWidth`).
    fn layoutGantt(ctx: *Context, index: u32, source: []const u8, workspace: *diagram.Workspace, x_64: i32, y_64: i32, width_64: i32) Document.LayoutError!i32 {
        const model = diagram.gantt.parse(source, &workspace.gantt) catch {
            return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        };
        if (model.labels.len > workspace.gantt.label_boxes.len) return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        for (model.labels, 0..) |label, i| {
            const bytes = model.text[label.text.start..][0..label.text.len];
            const font_css: f64 = switch (label.kind) {
                .title => diagram.gantt.metrics.title_font_css_px,
                else => diagram.gantt.metrics.font_css_px,
            };
            workspace.gantt.label_boxes[i] = layeredLabel(try ctx.measureStyledLabel(bytes, font_css, 1.5, .diagram_text, false));
        }
        const width_css = unitToCss(ctx, width_64);
        diagram.gantt.prepareTicks(model, width_css, &workspace.gantt) catch {
            return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        };
        if (workspace.gantt.tick_count > workspace.gantt.tick_boxes.len) return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        for (0..workspace.gantt.tick_count) |tick_index| {
            const tick = workspace.gantt.ticks[tick_index];
            const bytes = workspace.gantt.text_pool[tick.text.start..][0..tick.text.len];
            workspace.gantt.tick_boxes[tick_index] = layeredLabel(try ctx.measureStyledLabel(bytes, diagram.gantt.metrics.tick_font_css_px, 1.5, .diagram_text, false));
        }
        const scene = diagram.gantt.build(model, width_css, workspace.gantt.label_boxes[0..model.labels.len], &workspace.gantt, &workspace.primitive) catch {
            return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        };
        const text_pool = workspace.gantt.text_pool[0..workspace.gantt.text_len];
        const height_64 = try ctx.emitPrimitiveScene(index, text_pool, scene, x_64, y_64, width_64);
        if (height_64 <= 0) return ctx.layoutDiagramSource(index, x_64, y_64, width_64);
        return height_64;
    }

    fn primitivePaint(paint: diagram.primitive.Paint) Paint {
        return switch (paint) {
            .node_fill => .diagram_node_fill,
            .node_stroke => .diagram_node_stroke,
            .edge => .diagram_edge,
            .text => .diagram_text,
            .class_text => .diagram_class_text,
            .edge_label_bg => .diagram_edge_label_bg,
            .node_label_bg => .diagram_node_fill,
            .note_fill => .diagram_sequence_note_fill,
            .note_stroke => .diagram_sequence_note_stroke,
            .note_text => .diagram_sequence_note_text,
            .row_even => .diagram_er_row_even,
            .row_odd => .diagram_er_row_odd,
            .start_fill => .diagram_edge,
            .end_ring => .diagram_edge,
            .end_inner => .diagram_node_stroke,
            .gantt_section0 => .diagram_gantt_section0,
            .gantt_section1 => .diagram_gantt_section1,
            .gantt_section2 => .diagram_gantt_section2,
            .gantt_section3 => .diagram_gantt_section3,
            .gantt_exclude => .diagram_gantt_exclude,
            .gantt_grid => .diagram_gantt_grid,
            .gantt_text_inside => .diagram_gantt_text_inside,
            .gantt_text_strong => .diagram_gantt_text_strong,
            .gantt_text_outside => .diagram_gantt_text_outside,
            .gantt_text_title => .diagram_gantt_text_title,
            .gantt_task_fill => .diagram_gantt_task_fill,
            .gantt_task_stroke => .diagram_gantt_task_stroke,
            .gantt_active_fill => .diagram_gantt_active_fill,
            .gantt_active_stroke => .diagram_gantt_active_stroke,
            .gantt_done_fill => .diagram_gantt_done_fill,
            .gantt_done_stroke => .diagram_gantt_done_stroke,
            .gantt_crit_fill => .diagram_gantt_crit_fill,
            .gantt_crit_stroke => .diagram_gantt_crit_stroke,
        };
    }

    fn primitiveShape(shape: diagram.primitive.Shape) Shape {
        return switch (shape) {
            .rect => .box,
            .ellipse => .diagram_ellipse,
            .triangle => .diagram_triangle,
            .diamond => .diagram_diamond,
        };
    }

    fn themeColor(color: ?diagram.primitive.Rgba8) ?style.theme.Rgba8 {
        const c = color orelse return null;
        return .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a };
    }

    /// A diagram is drawn at 1× in a scroll container (the same `Clip` path as a wide code block),
    /// so its labels never shrink into each other and pan/zoom mode (ADR-087) has a viewport to
    /// clip and pan inside. Narrow diagrams get a clip that fits them (scroll range 0). Records
    /// the diagram in `Document.diagrams` and returns its clip.
    fn diagramClip(ctx: *Context, index: u32, x_64: i32, y_64: i32, width_64: i32, height_64: i32, natural_width_64: i32) Document.LayoutError!u32 {
        const counts = &ctx.document.counts;
        if (counts.diagrams == ctx.document.diagrams.len) return error.TooManyGlyphs;
        const clip = try ctx.pushDiagramClip(.{
            .x_64 = x_64,
            .y_64 = y_64,
            .width_64 = width_64,
            .height_64 = height_64,
            .scroll_width_64 = @max(natural_width_64, width_64),
        });
        const diagram_index = counts.diagrams;
        counts.diagrams += 1;
        ctx.document.diagrams[diagram_index] = .{
            .block = index,
            .top_key = Document.topLevelKey(ctx.doc, index),
            .clip = clip,
            .x_64 = x_64,
            .y_64 = y_64,
            .width_64 = width_64,
            .height_64 = height_64,
            .content_width_64 = natural_width_64,
            .content_height_64 = height_64,
        };
        assert(ctx.current_diagram == no_diagram);
        ctx.current_diagram = diagram_index;
        return clip;
    }

    fn clipDiagramContent(ctx: *Context, clip: u32, rect_start: u32, text_start: u32) void {
        assert(ctx.current_diagram != no_diagram);
        const diagram_index = ctx.current_diagram;
        for (ctx.document.rects[rect_start..ctx.document.counts.rects]) |*rect| {
            rect.clip = clip;
            rect.diagram = diagram_index;
        }
        for (ctx.document.texts[text_start..ctx.document.counts.texts]) |*run_text| {
            run_text.clip = clip;
            run_text.diagram = diagram_index;
        }
        ctx.current_diagram = no_diagram;
    }

    /// Draws a structured diagram's primitive scene: edges first (Mermaid paints relations below
    /// the shapes), then boxes, then label backgrounds and texts. Natural size, scrollable when
    /// wider than the column.
    fn emitPrimitiveScene(ctx: *Context, index: u32, text_pool: []const u8, scene: diagram.primitive.Scene, x_64: i32, y_64: i32, width_64: i32) Document.LayoutError!i32 {
        if (scene.width <= 0 or scene.height <= 0) return 0;
        const fit: f64 = 1.0;
        const natural_width_64: i32 = @intFromFloat(@ceil(scene.width * @as(f64, ctx.units.scale) * 64.0));
        const height_64: i32 = @intFromFloat(@ceil(scene.height * @as(f64, ctx.units.scale) * 64.0));
        if (height_64 <= 0) return 0;
        const clip = try ctx.diagramClip(index, x_64, y_64, width_64, height_64, natural_width_64);
        const rect_start = ctx.document.counts.rects;
        const text_start = ctx.document.counts.texts;
        for (scene.lines) |line| {
            const thickness_64 = @max(ctx.units.length(@floatCast(line.width)), 32);
            var phase: f64 = 0;
            try ctx.emitDiagramLinePaint(line.a, line.b, thickness_64, themeColor(line.color), line.dash, &phase, primitivePaint(line.paint), x_64, y_64, fit);
        }
        for (scene.boxes) |box| {
            try ctx.emitDiagramCssRect(.{
                .x = box.x,
                .y = box.y,
                .width = box.width,
                .height = box.height,
                .fill = if (box.fill) |paint| primitivePaint(paint) else .bg_default,
                .fill_color = themeColor(box.fill_color),
                .fill_alpha = if (box.fill != null) box.fill_alpha else 0,
                .border = if (box.border) |paint| primitivePaint(paint) else .border_default,
                .border_color = themeColor(box.border_color),
                .border_css = box.border_width,
                .border_alpha = if (box.border != null) box.border_alpha else 0,
                .radius_css = box.radius,
                .shape = primitiveShape(box.shape),
                .rotation = box.rotation,
            }, x_64, y_64, fit);
        }
        for (scene.texts) |run| {
            const bytes = text_pool[run.text.start..][0..run.text.len];
            if (bytes.len == 0) continue;
            if (run.background) |paint| {
                try ctx.emitDiagramCssRect(.{
                    .x = run.x - run.width / 2,
                    .y = run.y - run.height / 2,
                    .width = run.width,
                    .height = run.height,
                    .fill = primitivePaint(paint),
                    .fill_color = themeColor(run.background_color),
                }, x_64, y_64, fit);
            }
            try ctx.emitDiagramLabelStyled(index, bytes, run.x, run.y, run.width, run.height, run.wrap, run.color, .{
                .font_css_px = run.style.font_css,
                .line_height = run.style.line_height,
                .paint = primitivePaint(run.paint),
                .bold = run.style.bold,
                .alignment = switch (run.alignment) {
                    .center => .center,
                    .left => .start,
                    .right => .end,
                },
                .baseline_y = run.baseline_y,
            }, x_64, y_64, fit);
        }
        ctx.clipDiagramContent(clip, rect_start, text_start);
        return height_64;
    }

    fn emitDiagramNode(ctx: *Context, index: u32, node: diagram.scene.PlacedNode, graph: diagram.parser.Graph, x_64: i32, y_64: i32, fit: f64) Document.LayoutError!void {
        _ = index;
        const u = ctx.units;
        const source = graph.nodes[node.node];
        const width_64 = diagramLength(ctx, node.width, fit);
        const height_64 = diagramLength(ctx, node.height, fit);
        const left_64 = diagramAt(ctx, x_64, node.x - node.width / 2, fit);
        const top_64 = diagramAt(ctx, y_64, node.y - node.height / 2, fit);
        const dashed = source.style.dashed orelse false;
        const fill_alpha = source.style.fill_alpha orelse 255;
        const stroke_alpha = source.style.stroke_alpha orelse 255;
        const border_css = source.style.stroke_width orelse 1;
        var rect: Rect = .{
            .x_64 = left_64,
            .y_64 = top_64,
            .width_64 = width_64,
            .height_64 = height_64,
            .fill = .diagram_node_fill,
            .fill_color = diagramColor(source.style.fill),
            .fill_alpha = fill_alpha,
            .border_64 = if (dashed) 0 else @max(u.border(@floatCast(border_css)), 64),
            .border_paint = .diagram_node_stroke,
            .border_color = diagramColor(source.style.stroke),
            .border_alpha = stroke_alpha,
        };
        switch (source.shape) {
            .rect => {},
            .round => rect.radius_64 = u.length(5),
            .stadium => rect.radius_64 = @divTrunc(height_64, 2),
            .diamond => rect.shape = .diagram_diamond,
            .hexagon => rect.shape = .diagram_hexagon,
            .parallelogram => rect.shape = .diagram_parallelogram,
            .parallelogram_alt => rect.shape = .diagram_parallelogram_alt,
            .trapezoid => rect.shape = .diagram_trapezoid,
            .trapezoid_alt => rect.shape = .diagram_trapezoid_alt,
            .circle, .double_circle => rect.shape = .diagram_ellipse,
            .cylinder => rect.radius_64 = u.length(8),
            .subroutine, .asymmetric => {},
        }
        try ctx.emitDiagramRect(rect);
        if (dashed) try ctx.emitDiagramDashedNodeOutline(node, source.shape, border_css, dashLen(source.style), strokeColorWithAlpha(source.style.stroke, stroke_alpha), x_64, y_64, fit);
        if (source.shape == .subroutine) {
            const inset_64 = u.length(8);
            try ctx.emitDiagramRect(.{
                .x_64 = left_64 + inset_64,
                .y_64 = top_64,
                .width_64 = @max(u.border(1), 64),
                .height_64 = height_64,
                .fill = .diagram_node_stroke,
                .fill_color = diagramColor(source.style.stroke),
            });
            try ctx.emitDiagramRect(.{
                .x_64 = left_64 + width_64 - inset_64,
                .y_64 = top_64,
                .width_64 = @max(u.border(1), 64),
                .height_64 = height_64,
                .fill = .diagram_node_stroke,
                .fill_color = diagramColor(source.style.stroke),
            });
        } else if (source.shape == .double_circle) {
            const inset_64 = u.length(5);
            try ctx.emitDiagramRect(.{
                .x_64 = left_64 + inset_64,
                .y_64 = top_64 + inset_64,
                .width_64 = @max(width_64 - 2 * inset_64, 64),
                .height_64 = @max(height_64 - 2 * inset_64, 64),
                .fill = .diagram_node_fill,
                .fill_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
                .border_64 = @max(u.border(1), 64),
                .border_paint = .diagram_node_stroke,
                .border_color = diagramColor(source.style.stroke),
                .shape = .diagram_ellipse,
            });
        } else if (source.shape == .cylinder) {
            const width_css = node.width;
            const ry_css = width_css / (2 * (2.5 + width_css / 50));
            const ry_64 = diagramLength(ctx, ry_css, fit);
            const stroke = diagramColor(source.style.stroke);
            for ([_]f64{ node.y - node.height / 2 + ry_css, node.y + node.height / 2 - ry_css }) |cy| {
                try ctx.emitDiagramRect(.{
                    .x_64 = left_64,
                    .y_64 = diagramAt(ctx, y_64, cy - ry_css, fit),
                    .width_64 = width_64,
                    .height_64 = @max(2 * ry_64, 64),
                    .fill = .diagram_node_fill,
                    .fill_color = diagramColor(source.style.fill),
                    .border_64 = @max(u.border(@floatCast(source.style.stroke_width orelse 1)), 64),
                    .border_paint = .diagram_node_stroke,
                    .border_color = stroke,
                    .shape = .diagram_ellipse,
                });
            }
        }
    }

    fn emitDiagramEdge(ctx: *Context, index: u32, edge: diagram.scene.PlacedEdge, graph: diagram.parser.Graph, points: []const diagram.scene.Point, x_64: i32, y_64: i32, fit: f64) Document.LayoutError!void {
        _ = index;
        const source = graph.edges[edge.edge];
        if (source.line == .invisible) return;
        const points_here = points[edge.points_start..][0..edge.points_len];
        if (points_here.len < 2) return;
        const u = ctx.units;
        const width_css: f64 = switch (source.line) {
            .thick => 3.5,
            .solid, .dotted => source.style.stroke_width orelse 1.0,
            .invisible => 0,
        };
        const thickness_64 = @max(u.border(@floatCast(width_css)), 64);
        const color = strokeColorWithAlpha(source.style.stroke, source.style.stroke_alpha orelse 255);
        const dash: f64 = if (source.style.dashed) |dashed|
            (if (dashed) dashLen(source.style) else 0)
        else if (source.line == .dotted)
            2
        else
            0;
        var phase: f64 = 0;
        for (points_here[0 .. points_here.len - 1], points_here[1..]) |a, b| {
            try ctx.emitDiagramLine(a, b, thickness_64, color, dash, &phase, x_64, y_64, fit);
        }
        if (edge.end_marker != .none) {
            const end = points_here[points_here.len - 1];
            const previous = points_here[points_here.len - 2];
            try ctx.emitDiagramMarker(end, previous, edge.end_marker, thickness_64, color, x_64, y_64, fit);
        }
        if (edge.start_marker != .none) {
            const start = points_here[0];
            const next = points_here[1];
            try ctx.emitDiagramMarker(start, next, edge.start_marker, thickness_64, color, x_64, y_64, fit);
        }
    }

    fn dashLen(style_value: diagram.parser.Style) f64 {
        return style_value.dash_len orelse 3.0;
    }

    fn emitDiagramDashedNodeOutline(ctx: *Context, node: diagram.scene.PlacedNode, shape: diagram.parser.Shape, border_css: f64, dash_css: f64, color: ?style.theme.Rgba8, x_64: i32, y_64: i32, fit: f64) Document.LayoutError!void {
        const u = ctx.units;
        const thickness_64 = @max(u.border(@floatCast(border_css)), 64);
        const hw = node.width / 2;
        const hh = node.height / 2;
        var points: [40]diagram.scene.Point = undefined;
        var len: usize = 0;
        switch (shape) {
            .diamond => {
                points[0] = .{ .x = node.x, .y = node.y - hh };
                points[1] = .{ .x = node.x + hw, .y = node.y };
                points[2] = .{ .x = node.x, .y = node.y + hh };
                points[3] = .{ .x = node.x - hw, .y = node.y };
                len = 4;
            },
            .circle, .double_circle => {
                const count: usize = 24;
                for (0..count) |i| {
                    const angle = 2 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(count));
                    points[i] = .{ .x = node.x + @cos(angle) * hw, .y = node.y + @sin(angle) * hh };
                }
                len = count;
            },
            else => {
                points[0] = .{ .x = node.x - hw, .y = node.y - hh };
                points[1] = .{ .x = node.x + hw, .y = node.y - hh };
                points[2] = .{ .x = node.x + hw, .y = node.y + hh };
                points[3] = .{ .x = node.x - hw, .y = node.y + hh };
                len = 4;
            },
        }
        var phase: f64 = 0;
        for (points[0..len], 0..) |a, i| {
            try ctx.emitDiagramLinePaint(a, points[(i + 1) % len], thickness_64, color, dash_css, &phase, .diagram_node_stroke, x_64, y_64, fit);
        }
    }

    fn emitDiagramLine(ctx: *Context, a: diagram.scene.Point, b: diagram.scene.Point, thickness_64: i32, color: ?style.theme.Rgba8, dash_css: f64, phase: *f64, x_64: i32, y_64: i32, fit: f64) Document.LayoutError!void {
        return ctx.emitDiagramLinePaint(a, b, thickness_64, color, dash_css, phase, .diagram_edge, x_64, y_64, fit);
    }

    fn emitDiagramLinePaint(ctx: *Context, a: diagram.scene.Point, b: diagram.scene.Point, thickness_64: i32, color: ?style.theme.Rgba8, dash_css: f64, phase: *f64, paint: Paint, x_64: i32, y_64: i32, fit: f64) Document.LayoutError!void {
        const dx = b.x - a.x;
        const dy = b.y - a.y;
        const len = @sqrt(dx * dx + dy * dy);
        if (len < 0.01) return;
        const on = dash_css;
        const off = dash_css;
        var pos: f64 = 0;
        while (pos < len) {
            if (on <= 0) {
                try ctx.emitDiagramDash(a, dx, dy, len, pos, len - pos, thickness_64, color, paint, x_64, y_64, fit);
                break;
            }
            const cycle = on + off;
            const in_cycle = @mod(phase.*, cycle);
            if (in_cycle < on) {
                const take = @min(on - in_cycle, len - pos);
                try ctx.emitDiagramDash(a, dx, dy, len, pos, take, thickness_64, color, paint, x_64, y_64, fit);
                pos += take;
                phase.* += take;
            } else {
                const take = @min(cycle - in_cycle, len - pos);
                pos += take;
                phase.* += take;
            }
        }
    }

    fn emitDiagramDash(ctx: *Context, a: diagram.scene.Point, dx: f64, dy: f64, len: f64, pos: f64, take: f64, thickness_64: i32, color: ?style.theme.Rgba8, paint: Paint, x_64: i32, y_64: i32, fit: f64) Document.LayoutError!void {
        if (take <= 0.01) return;
        const center_x = a.x + dx * (pos + take / 2) / len;
        const center_y = a.y + dy * (pos + take / 2) / len;
        const length_64 = diagramLength(ctx, take, fit);
        try ctx.emitDiagramRect(.{
            .x_64 = diagramAt(ctx, x_64, center_x, fit) - @divTrunc(length_64, 2),
            .y_64 = diagramAt(ctx, y_64, center_y, fit) - @divTrunc(thickness_64, 2),
            .width_64 = @max(length_64, 1),
            .height_64 = thickness_64,
            .fill = paint,
            .fill_color = color,
            .rotation = @floatCast(std.math.atan2(dy, dx)),
        });
    }

    fn emitDiagramMarker(ctx: *Context, point: diagram.scene.Point, toward: diagram.scene.Point, arrow: diagram.parser.Arrow, thickness_64: i32, color: ?style.theme.Rgba8, x_64: i32, y_64: i32, fit: f64) Document.LayoutError!void {
        return ctx.emitDiagramMarkerPaint(point, toward, arrow, thickness_64, color, .diagram_edge, x_64, y_64, fit);
    }

    fn emitDiagramMarkerPaint(ctx: *Context, point: diagram.scene.Point, toward: diagram.scene.Point, arrow: diagram.parser.Arrow, thickness_64: i32, color: ?style.theme.Rgba8, paint: Paint, x_64: i32, y_64: i32, fit: f64) Document.LayoutError!void {
        const dx = point.x - toward.x;
        const dy = point.y - toward.y;
        const len = @sqrt(dx * dx + dy * dy);
        if (len < 0.01) return;
        const angle: f32 = @floatCast(std.math.atan2(dy, dx));
        switch (arrow) {
            .none => {},
            .arrow => {
                // Mermaid's pointEnd: 8 px wide, the tip 4 px past the line's end.
                const size_64 = diagramLength(ctx, 8, fit);
                try ctx.emitDiagramRect(.{
                    .x_64 = diagramAt(ctx, x_64, point.x, fit) - @divTrunc(size_64, 2),
                    .y_64 = diagramAt(ctx, y_64, point.y, fit) - @divTrunc(size_64, 2),
                    .width_64 = size_64,
                    .height_64 = size_64,
                    .fill = paint,
                    .fill_color = color,
                    .rotation = angle,
                    .shape = .diagram_triangle,
                });
            },
            .circle => {
                const size_64 = diagramLength(ctx, 10, fit);
                const center_x = point.x - dx / len * 5;
                const center_y = point.y - dy / len * 5;
                try ctx.emitDiagramRect(.{
                    .x_64 = diagramAt(ctx, x_64, center_x, fit) - @divTrunc(size_64, 2),
                    .y_64 = diagramAt(ctx, y_64, center_y, fit) - @divTrunc(size_64, 2),
                    .width_64 = size_64,
                    .height_64 = size_64,
                    .fill = paint,
                    .fill_color = color,
                    .shape = .diagram_ellipse,
                });
            },
            .cross => {
                const half_64 = diagramLength(ctx, 5, fit);
                const width = @max(thickness_64, diagramLength(ctx, 2, fit));
                const cx = diagramAt(ctx, x_64, point.x, fit);
                const cy = diagramAt(ctx, y_64, point.y, fit);
                for ([_]f32{ @as(f32, std.math.pi) / 4.0, -@as(f32, std.math.pi) / 4.0 }) |a| {
                    try ctx.emitDiagramRect(.{
                        .x_64 = cx - half_64,
                        .y_64 = cy - @divTrunc(width, 2),
                        .width_64 = 2 * half_64,
                        .height_64 = width,
                        .fill = paint,
                        .fill_color = color,
                        .rotation = a,
                    });
                }
            },
        }
    }

    /// The font a diagram label is drawn with (a Mermaid diagram kind has its own size and colour
    /// token; the layout stays theme-independent because `paint` is a palette tag).
    const DiagramLabelStyle = struct {
        font_css_px: f64 = diagram.metrics.font_css_px,
        line_height: f64 = 1.5,
        paint: Paint = .diagram_text,
        bold: bool = false,
        alignment: lines.Align = .center,
        baseline_y: ?f64 = null,
    };

    fn emitDiagramLabel(ctx: *Context, index: u32, bytes: []const u8, center_x: f64, center_y: f64, box_width: f64, box_height: f64, wrap_css: f64, color: ?diagram.Rgba8, x_64: i32, y_64: i32, fit: f64) Document.LayoutError!void {
        return ctx.emitDiagramLabelStyled(index, bytes, center_x, center_y, box_width, box_height, wrap_css, color, .{}, x_64, y_64, fit);
    }

    fn emitDiagramLabelStyled(ctx: *Context, index: u32, bytes: []const u8, center_x: f64, center_y: f64, box_width: f64, box_height: f64, wrap_css: f64, color: ?diagram.Rgba8, label_style: DiagramLabelStyle, x_64: i32, y_64: i32, fit: f64) Document.LayoutError!void {
        const document = ctx.document;
        const counts = &document.counts;
        const laid = ctx.layoutDiagramTextStyled(bytes, @max(wrap_css, box_width), label_style.font_css_px, label_style.line_height, label_style.paint, label_style.bold) catch |err| switch (err) {
            error.ParagraphTooTall => return error.DocumentTooTall,
            error.ShapeFailed, error.TooManyGlyphs => |other| return other,
        };
        const natural_width_css = unitToCss(ctx, maxLineWidth(laid));
        const used_width = if (box_width > 0) box_width else natural_width_css;
        const width_64 = diagramLength(ctx, used_width, fit);
        lines.alignLines(&document.lines_scratch, laid, width_64, label_style.alignment);
        const left_64 = diagramAt(ctx, x_64, center_x - used_width / 2, fit);
        const box_height_64 = diagramLength(ctx, box_height, fit);
        const top_64 = if (label_style.baseline_y) |baseline|
            diagramAt(ctx, y_64, baseline, fit) - (if (laid.lines.len > 0) laid.lines[0].baseline_64 else 0)
        else if (box_height > 0)
            diagramAt(ctx, y_64, center_y - box_height / 2, fit) + @max(@divTrunc(box_height_64 - laid.height_64, 2), 0)
        else
            diagramAt(ctx, y_64, center_y, fit) - @divTrunc(laid.height_64, 2);
        if (counts.texts == document.texts.len) return error.TooManyGlyphs;
        var stored = try ctx.storeText(laid, bytes, left_64, top_64);
        stored.box = index;
        if (color) |c| {
            const run_color: lines.Color = .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a };
            for (document.runs[stored.run_start..stored.run_end]) |*run| run.color = run_color;
        }
        document.pushText(stored);
    }

    fn maxLineWidth(laid: lines.Paragraph) i32 {
        var width_64: i32 = 0;
        for (laid.lines) |line| width_64 = @max(width_64, line.width_64);
        return width_64;
    }

    /// A refused or unsupported Mermaid fence: its source as a muted code block, so the reader
    /// still shows what the document says (DESIGN §13).
    fn layoutDiagramSource(ctx: *Context, index: u32, x_64: i32, y_64: i32, width_64: i32) Document.LayoutError!i32 {
        const document = ctx.document;
        const doc = ctx.doc;
        const block = doc.blocks.get(index);
        const source = doc.runText(block.run_start);
        if (source.len == 0) return 0;
        const u = ctx.units;
        const pad = u.length(metrics.code_block.padding_px);
        const s: inline_.Style = .{
            .font_css_px = metrics.body.size_px * metrics.code_block.size_em,
            .line_height = metrics.code_block.line_height,
            .family = .mono,
            .paint = .fg_default,
            .preformatted = true,
        };
        const strut = inline_.strut(ctx.pipeline.faces, s, u, ctx.positioning);
        const spans = [1]lines.Span{.{
            .end = @intCast(source.len),
            .format = .{ .family = .mono, .style = .regular },
            .size_64 = u.glyphSize(metrics.body.size_px * metrics.code_block.size_em),
            .tag = @backingInt(Paint.fg_default),
            .preserve_spaces = true,
            .tab_size = 8,
        }};
        const wrap_width_64: i32 = if (ctx.document.wrap_code) @max(width_64 - 2 * pad, 64) else unbounded_width_64;
        const laid = lines.layout(ctx.pipeline, &document.lines_scratch, source, &spans, wrap_width_64, strut, ctx.positioning) catch |err| switch (err) {
            error.ParagraphTooTall => return error.DocumentTooTall,
            error.ShapeFailed, error.TooManyGlyphs => |other| return other,
        };
        const height_64 = laid.height_64 + 2 * pad;
        const counts = &document.counts;
        if (counts.texts == document.texts.len) return error.TooManyGlyphs;
        try ctx.emitDiagramRect(.{
            .x_64 = x_64,
            .y_64 = y_64,
            .width_64 = width_64,
            .height_64 = height_64,
            .fill = .bg_muted,
            .radius_64 = u.length(metrics.code_block.radius_px),
        });
        var stored = try ctx.storeText(laid, source, x_64 + pad, y_64 + pad);
        stored.clip = try ctx.pushDiagramClip(.{ .x_64 = x_64, .y_64 = y_64, .width_64 = width_64, .height_64 = height_64, .scroll_width_64 = width_64 });
        const source_text: u32 = counts.texts;
        document.pushText(stored);
        ctx.last_diagram_source_text = source_text;
        return height_64;
    }

    fn pushDiagramClip(ctx: *Context, clip: Clip) Document.LayoutError!u32 {
        const counts = &ctx.document.counts;
        if (counts.clips == ctx.document.clips.len) return error.TooManyGlyphs;
        ctx.document.clips[counts.clips] = clip;
        counts.clips += 1;
        return counts.clips - 1;
    }

    fn emitDiagramRect(ctx: *Context, rect: Rect) Document.LayoutError!void {
        if (ctx.document.counts.rects == ctx.document.rects.len) return error.TooManyGlyphs;
        _ = ctx.pushRect(rect);
    }

    /// Emits each math expression's glyphs and rules as a marker text and its rects (M7), placed
    /// where its atomic span sits on the paragraph's line. Works on the stored paragraph, so a
    /// math expression draws after (and independently of) the block's text.
    fn placeMath(ctx: *Context, assembled: inline_.Assembled, text_index: u32, x_64: i32, y_64: i32) Document.LayoutError!void {
        const document = ctx.document;
        const counts = &document.counts;
        const paragraph = document.paragraph(text_index);
        const math = &document.math_scratch;
        for (paragraph.lines) |line| {
            for (paragraph.runs[line.run_start..line.run_end]) |run| {
                const info = assembled.infos[run.span];
                const minfo = info.math orelse continue;
                const stored = math.boxes[minfo.index];
                const box = minfo.box;
                const items = math.items[stored.start..][0..stored.len];
                var glyphs: u32 = 0;
                for (items) |item| {
                    if (item.kind == .glyph) glyphs += 1;
                }
                if (counts.glyphs + glyphs > document.glyphs.len) return error.TooManyGlyphs;
                const left_64 = x_64 + run.x_64;
                const baseline_64 = y_64 + line.baseline_64 + assembled.spans[run.span].shift_64;
                const top_64 = baseline_64 - box.height_64;
                const glyph_start = counts.glyphs;
                const run_start = counts.runs;
                var glyph_index = counts.glyphs;
                var item_index: usize = 0;
                while (item_index < items.len) {
                    const item = items[item_index];
                    if (item.kind == .rule) {
                        _ = ctx.pushRect(.{
                            .x_64 = left_64 + item.x_64,
                            .y_64 = top_64 + box.height_64 + item.y_64,
                            .width_64 = item.width_64,
                            .height_64 = item.height_64,
                            .fill = .fg_default,
                            .fill_color = mathFill(item.rgb),
                        });
                        item_index += 1;
                        continue;
                    }
                    const size_64 = item.size_64;
                    const rgb = item.rgb;
                    const first = glyph_index;
                    while (item_index < items.len and items[item_index].kind == .glyph and items[item_index].size_64 == size_64 and items[item_index].rgb == rgb) {
                        assert(glyph_index < document.glyphs.len and counts.runs < document.runs.len);
                        document.glyphs[glyph_index] = .{ .id = items[item_index].glyph, .cluster = 0, .x_64 = items[item_index].x_64, .y_64 = items[item_index].y_64 };
                        glyph_index += 1;
                        item_index += 1;
                    }
                    document.runs[counts.runs] = .{
                        .glyph_start = first - glyph_start,
                        .glyph_end = glyph_index - glyph_start,
                        .size_64 = size_64,
                        .tag = @backingInt(style.theme.Paint.fg_default),
                        .color = mathRunColor(rgb),
                        .face = fonts.FontSet.math_id,
                        .fallback = false,
                        .generated = false,
                        .span = run.span,
                        .x_64 = 0,
                        .width_64 = box.width_64,
                        .inset_start_64 = 0,
                        .inset_end_64 = 0,
                        .snap_top_64 = 0,
                    };
                    counts.runs += 1;
                }
                counts.glyphs = glyph_index;
                if (counts.lines == document.lines.len) return error.TooManyGlyphs;
                document.lines[counts.lines] = .{
                    .glyph_start = 0,
                    .glyph_end = glyph_index - glyph_start,
                    .run_start = 0,
                    .run_end = counts.runs - run_start,
                    .byte_start = 0,
                    .byte_end = 0,
                    .x_64 = 0,
                    .width_64 = box.width_64,
                    .top_64 = 0,
                    .height_64 = box.height_64 + box.depth_64,
                    .baseline_64 = box.height_64,
                    .area_top_64 = 0,
                    .area_bottom_64 = box.height_64 + box.depth_64,
                };
                counts.lines += 1;
                const t: Text = .{
                    .x_64 = left_64,
                    .y_64 = top_64,
                    .glyph_start = glyph_start,
                    .glyph_end = glyph_index,
                    .run_start = run_start,
                    .run_end = counts.runs,
                    .line_start = counts.lines - 1,
                    .line_end = counts.lines,
                    .height_64 = box.height_64 + box.depth_64,
                    .fragment_start = counts.fragments,
                    .fragment_end = counts.fragments,
                    .char_start = counts.chars,
                    .char_end = counts.chars,
                    .marker = true,
                };
                document.pushText(t);
            }
        }
    }

    /// A math item's `\color` (0xRRGGBBAA) as a rect fill, or null for the theme's default.
    fn mathFill(rgb: u32) ?style.theme.Rgba8 {
        if (rgb == 0) return null;
        return .{ .r = @truncate(rgb >> 24), .g = @truncate(rgb >> 16), .b = @truncate(rgb >> 8), .a = @truncate(rgb) };
    }

    /// A math item's `\color` as a run colour, or null for the run's palette tag.
    fn mathRunColor(rgb: u32) ?lines.Color {
        if (rgb == 0) return null;
        return .{ .r = @truncate(rgb >> 24), .g = @truncate(rgb >> 16), .b = @truncate(rgb >> 8), .a = @truncate(rgb) };
    }

    /// Draws each image's label inside its reserved box (M5 task 1b): a marker text (search and
    /// yank skip it), centred and clipped to the box, over the placeholder rect `fragments.emit`
    /// pushed. Works on the stored text, so laying each label out can reuse `lines_scratch`.
    fn placeImageLabels(ctx: *Context, assembled: inline_.Assembled, text_index: u32, x_64: i32, y_64: i32) Document.LayoutError!void {
        const document = ctx.document;
        const counts = &document.counts;
        const paragraph = document.paragraph(text_index);
        const label_style: inline_.Style = .{ .font_css_px = style.metrics.body.size_px, .line_height = style.metrics.body.line_height, .family = .body, .paint = .fg_default };
        const label_strut = inline_.strut(ctx.pipeline.faces, label_style, ctx.units, ctx.positioning);
        const padding_64 = ctx.units.length(style.metrics.image_placeholder.padding_px);
        for (paragraph.lines) |line| {
            for (paragraph.runs[line.run_start..line.run_end]) |run| {
                const info = assembled.infos[run.span];
                const img = info.image orelse continue;
                if (img.drawable) continue; // The image itself covers the box.
                const box = img.box orelse continue;
                const ir_run = ctx.doc.images.items(.run)[img.index];
                const built = inline_.buildImageLabel(ctx.doc, ctx.doc.runs.get(ir_run), img.index, img.status, document.label_text, ctx.units) orelse continue;
                if (built.bytes.len == 0) continue;
                const inner_64 = @max(box.width_64 - 2 * padding_64, 1);
                const laid = lines.layout(ctx.pipeline, &document.lines_scratch, built.bytes, built.spans[0..built.count], inner_64, label_strut, ctx.positioning) catch |err| switch (err) {
                    error.ParagraphTooTall => return error.DocumentTooTall,
                    error.ShapeFailed, error.TooManyGlyphs => |other| return other,
                };
                lines.alignLines(&document.lines_scratch, laid, inner_64, .center);
                const left_64 = x_64 + run.x_64;
                const top_64 = y_64 + line.baseline_64 + assembled.spans[run.span].shift_64 - box.height_64;
                const offset_64 = if (laid.height_64 < box.height_64) @divTrunc(box.height_64 - laid.height_64, 2) else 0;
                assert(counts.clips < document.clips.len); // `Sizes.clips` counts the images.
                const clip_index = counts.clips;
                document.clips[clip_index] = .{ .x_64 = left_64, .y_64 = top_64, .width_64 = box.width_64, .height_64 = box.height_64, .scroll_width_64 = box.width_64 };
                counts.clips += 1;
                var label = try ctx.storeText(laid, built.bytes, left_64 + padding_64, top_64 + offset_64);
                label.marker = true;
                label.clip = clip_index;
                document.pushText(label);
            }
        }
    }

    /// Copies a laid-out paragraph into the document's arrays, as a text at (x, y) with no
    /// fragments yet (the caller stores it in `texts`).
    /// `bytes` is the text `laid_out` was laid out from (its glyphs' `cluster`s index it).
    fn storeText(ctx: *Context, laid_out: lines.Paragraph, bytes: []const u8, x_64: i32, y_64: i32) Document.LayoutError!Text {
        const document = ctx.document;
        const counts = &document.counts;
        if (counts.glyphs + laid_out.glyphs.len > document.glyphs.len) return error.TooManyGlyphs;
        assert(counts.runs + laid_out.runs.len <= document.runs.len and counts.lines + laid_out.lines.len <= document.lines.len);
        // `Sizes.bytes` sums every text's bound (`inline_.bytesMax`, markers, alert titles).
        assert(counts.chars + bytes.len <= document.chars.len);
        assert(laid_out.lines.len == 0 or laid_out.lines[laid_out.lines.len - 1].byte_end <= bytes.len);
        const t: Text = .{
            .x_64 = x_64,
            .y_64 = y_64,
            .glyph_start = counts.glyphs,
            .glyph_end = counts.glyphs + @as(u32, @intCast(laid_out.glyphs.len)),
            .run_start = counts.runs,
            .run_end = counts.runs + @as(u32, @intCast(laid_out.runs.len)),
            .line_start = counts.lines,
            .line_end = counts.lines + @as(u32, @intCast(laid_out.lines.len)),
            .height_64 = laid_out.height_64,
            .fragment_start = counts.fragments,
            .fragment_end = counts.fragments,
            .char_start = counts.chars,
            .char_end = counts.chars + @as(u32, @intCast(bytes.len)),
        };
        @memcpy(document.chars[t.char_start..t.char_end], bytes);
        counts.chars = t.char_end;
        // Runs and lines index the paragraph's own glyphs and runs, so plain copies stay valid.
        @memcpy(document.glyphs[t.glyph_start..t.glyph_end], laid_out.glyphs);
        @memcpy(document.runs[t.run_start..t.run_end], laid_out.runs);
        @memcpy(document.lines[t.line_start..t.line_end], laid_out.lines);
        counts.glyphs = t.glyph_end;
        counts.runs = t.run_end;
        counts.lines = t.line_end;
        return t;
    }

    /// GitHub's `p.markdown-alert-title` (DESIGN §6): a flex row with `line-height: 1`, weight 500 in
    /// the kind's colour, holding the octicon (16 × 16, then `mr-2`'s 8 px) and the kind's name,
    /// each centred in the row. Its box is a `p` with the name as its text and the icon as its
    /// `svg` fragment. Returns the row's height (measured in Chromium: 16 px at 1×, the name's 22 px
    /// text area 3 px above it).
    fn layoutAlertTitle(ctx: *Context, alert: u32, x_64: i32, y_64: i64, width_64: i32, depth: u16) Document.LayoutError!i32 {
        const document = ctx.document;
        const counts = &document.counts;
        const u = ctx.units;
        const kind: ir.AlertKind = @fromBackingInt(@intCast(ctx.doc.blocks.items(.attr)[alert]));
        const paint = alertTitlePaint(kind);
        const font_css_px: f32 = metrics.body.size_px;
        // The strut's metrics are the regular instance's: a variable font's instances share them.
        const text_style: inline_.Style = .{ .font_css_px = font_css_px, .line_height = metrics.alert.title_line_height, .family = .body, .paint = paint };
        const strut = inline_.strut(ctx.pipeline.faces, text_style, u, ctx.positioning);
        const label = alertTitle(kind);
        const spans = [1]lines.Span{.{
            .end = @intCast(label.len),
            .format = .{ .family = .body, .style = .medium },
            .size_64 = u.glyphSize(font_css_px),
            .tag = @backingInt(paint),
        }};
        const laid_out = lines.layout(ctx.pipeline, &document.lines_scratch, label, &spans, unbounded_width_64, strut, ctx.positioning) catch |err| switch (err) {
            error.ParagraphTooTall => return error.DocumentTooTall,
            error.ShapeFailed, error.TooManyGlyphs => |other| return other,
        };
        assert(laid_out.lines.len == 1);
        const icon_64 = u.length(metrics.alert.icon_px);
        const row_64 = @max(icon_64, laid_out.height_64);
        if (y_64 + row_64 > ctx.height_max_64) return error.DocumentTooTall;
        const top_64: i32 = @intCast(y_64);
        // `align-items: center`: each item's spare room halved, in LayoutUnits as Blink does.
        const icon_top_64 = top_64 + @divTrunc(row_64 - icon_64, 2);
        const box_slot = counts.boxes;
        counts.boxes += 1;
        _ = ctx.pushRect(.{ .x_64 = x_64, .y_64 = icon_top_64, .width_64 = icon_64, .height_64 = icon_64, .fill = paint, .shape = .icon(alertIcon(kind)) });
        const text_x_64 = x_64 + icon_64 + u.length(metrics.alert.icon_gap_px);
        var t = try ctx.storeText(laid_out, label, text_x_64, top_64 + @divTrunc(row_64 - laid_out.height_64, 2));
        assert(counts.fragments < document.fragments.len); // `Sizes.fragmentsMax` counts the alerts.
        document.fragments[counts.fragments] = .{ .kind = .svg, .element = 0, .x_64 = x_64, .y_64 = icon_top_64, .width_64 = icon_64, .height_64 = icon_64 };
        counts.fragments += 1;
        t.fragment_end = counts.fragments;
        document.pushText(t);
        document.boxes[box_slot] = .{
            .block = alert,
            .depth = depth,
            .x_64 = x_64,
            .y_64 = top_64,
            .width_64 = width_64,
            .height_64 = row_64,
            .text = counts.texts - 1,
            .alert_title = true,
        };
        return row_64;
    }

    /// Places list item `index`'s outside marker beside its content (laid out from
    /// `content_y_64`; `mark` is the counts before it) and returns the content height, grown as
    /// Blink grows it (`UnpositionedListMarker`, measured in Chromium): the marker's baseline meets
    /// the first line box in the item's content (however deep); when the marker's ascent is the
    /// taller, the content moves down (an `h6` by 4 px at 1×); with no line box at all (an empty
    /// item) the marker sits at the top and the item is at least its line tall.
    /// A GFM table (DESIGN §6, `table.zig`): GitHub's `<table>` box (`display: block`, shrink-wrapped
    /// to the grid's max-content width, at most `width_64`; a scroll container) around a collapsed-
    /// border grid. Each cell carries half of every border on its edges (Blink halves a border's
    /// LayoutUnit, truncating), so the grid starts half a border inside the box. Columns get their
    /// widths from the cells' measured min/max-content sizes (`table.distribute`); a row is as tall
    /// as its tallest cell and centres the others (`vertical-align: middle`, the free space halved
    /// and truncated). Paint: each row's background (odd body rows `bg_muted`), then the cells'
    /// inline rects, then the grid lines in `border_default` (cell borders win the collapse over the
    /// rows' `border_muted`). Everything is clipped to the box. Returns the box's height.
    /// Lays out the leading YAML frontmatter as a compact two-column card: the key column is
    /// measured from the widest key (capped at 40% of the inner width), the value column takes
    /// the rest and wraps, and rows are top-aligned with an 8 px gap. No clip.
    fn layoutFrontMatter(
        ctx: *Context,
        index: u32,
        x_64: i32,
        y_64: i64,
        width_64: i32,
        inherited: Inherited,
        depth: u16,
    ) Document.LayoutError!i32 {
        const doc = ctx.doc;
        const document = ctx.document;
        const u = ctx.units;
        assert(doc.blocks.items(.kind)[index] == .front_matter);
        const border_64 = u.border(metrics.front_matter.border_px);
        const pad_x_64 = u.length(metrics.front_matter.padding_x_px);
        const pad_y_64 = u.length(metrics.front_matter.padding_y_px);
        const gap_x_64 = u.length(metrics.front_matter.column_gap_px);
        const gap_y_64 = u.length(metrics.front_matter.row_gap_px);
        const inner_width_64 = @max(width_64 - 2 * (border_64 + pad_x_64), 64);
        const inner_x_64 = x_64 + border_64 + pad_x_64;
        const key_style = frontMatterCellStyle(inherited, true);
        var value_style = frontMatterCellStyle(inherited, false);
        value_style.preserve_spaces = true;

        var max_key_64: i32 = 0;
        var row = doc.blocks.items(.first_child)[index];
        while (row != ir.none) : (row = doc.blocks.items(.next_sibling)[row]) {
            if (doc.blocks.items(.kind)[row] != .row) continue;
            const key = doc.blocks.items(.first_child)[row];
            if (key == ir.none or doc.blocks.items(.kind)[key] != .cell) continue;
            const measured = try ctx.measureInline(key, doc.blocks.get(key), key_style);
            max_key_64 = @max(max_key_64, measured.max_64);
        }
        const key_limit_64 = @min(
            @as(i32, @intFromFloat(@as(f64, @floatFromInt(inner_width_64)) * metrics.front_matter.key_max_fraction)),
            @max(inner_width_64 - gap_x_64 - 64, 64),
        );
        const key_width_64 = @min(max_key_64, key_limit_64);
        const value_width_64 = @max(inner_width_64 - gap_x_64 - key_width_64, 64);

        const counts = &document.counts;
        const card_slot = counts.boxes;
        counts.boxes += 1;
        const card_rect = ctx.pushRect(.{
            .x_64 = x_64,
            .y_64 = @intCast(y_64),
            .width_64 = width_64,
            .height_64 = 0,
            .fill = .bg_muted,
            .radius_64 = u.length(metrics.front_matter.radius_px),
            .border_64 = border_64,
            .border_paint = .border_default,
        });
        var cursor_64: i64 = y_64 + border_64 + pad_y_64;
        var row_ordinal: u32 = 0;
        row = doc.blocks.items(.first_child)[index];
        while (row != ir.none) : (row = doc.blocks.items(.next_sibling)[row]) {
            if (doc.blocks.items(.kind)[row] != .row) continue;
            if (row_ordinal > 0) cursor_64 += gap_y_64;
            if (cursor_64 > ctx.height_max_64) return error.DocumentTooTall;
            const row_y: i32 = @intCast(cursor_64);
            const row_slot = counts.boxes;
            counts.boxes += 1;
            var row_height_64: i32 = 0;
            var cell = doc.blocks.items(.first_child)[row];
            var column: u32 = 0;
            while (cell != ir.none and column < 2) : ({
                cell = doc.blocks.items(.next_sibling)[cell];
                column += 1;
            }) {
                if (doc.blocks.items(.kind)[cell] != .cell) continue;
                const cell_x_64 = if (column == 0) inner_x_64 else inner_x_64 + key_width_64 + gap_x_64;
                const cell_width_64 = if (column == 0) key_width_64 else value_width_64;
                const cell_style = if (column == 0) key_style else value_style;
                const cell_slot = counts.boxes;
                counts.boxes += 1;
                const text_before = counts.texts;
                const cell_height_64 = try ctx.layoutInline(cell, doc.blocks.get(cell), cell_x_64, row_y, cell_width_64, cell_style, 0);
                row_height_64 = @max(row_height_64, cell_height_64);
                document.boxes[cell_slot] = .{
                    .block = cell,
                    .depth = depth + 2,
                    .x_64 = cell_x_64,
                    .y_64 = row_y,
                    .width_64 = cell_width_64,
                    .height_64 = 0,
                    .text = if (counts.texts > text_before) text_before else ir.none,
                };
            }
            for (document.boxes[row_slot + 1 .. counts.boxes]) |*box| box.height_64 = row_height_64;
            document.boxes[row_slot] = .{
                .block = row,
                .depth = depth + 1,
                .x_64 = inner_x_64,
                .y_64 = row_y,
                .width_64 = inner_width_64,
                .height_64 = row_height_64,
            };
            cursor_64 += row_height_64;
            if (cursor_64 > ctx.height_max_64) return error.DocumentTooTall;
            row_ordinal += 1;
        }
        const height_64: i64 = (cursor_64 - y_64) + border_64 + pad_y_64;
        if (y_64 + height_64 > ctx.height_max_64) return error.DocumentTooTall;
        const height32: i32 = @intCast(height_64);
        document.rects[card_rect].height_64 = height32;
        document.boxes[card_slot] = .{
            .block = index,
            .depth = depth,
            .x_64 = x_64,
            .y_64 = @intCast(y_64),
            .width_64 = width_64,
            .height_64 = height32,
            .text = ir.none,
        };
        return height32;
    }

    fn layoutTable(ctx: *Context, index: u32, x_64: i32, y_64: i64, width_64: i32, inherited: Inherited, depth: u16) Document.LayoutError!i32 {
        const document = ctx.document;
        const doc = ctx.doc;
        const u = ctx.units;
        const attr = doc.tables.get(doc.blocks.items(.attr)[index]);
        const columns: u32 = attr.columns;
        // A raw HTML `<table>` with no rows has no columns (the fuzz corpus found one); it is an
        // empty box, and its margin is all the layout gives it.
        if (columns == 0) return 0;
        assert(columns <= document.column_widths.len);
        const aligns = doc.table_aligns.items[attr.aligns_start..][0..attr.aligns_len];
        const half_64 = @divTrunc(u.border(metrics.table.border_px), 2);
        const padding_x_64 = u.length(metrics.table.cell_padding_x_px);
        const padding_y_64 = u.length(metrics.table.cell_padding_y_px);
        const frame_x_64 = 2 * padding_x_64 + 2 * half_64;
        const frame_y_64 = 2 * padding_y_64 + 2 * half_64;
        // Column min/max-content sizes: the widest of their cells, frame included.
        const mins = document.column_mins[0..columns];
        const maxes = document.column_maxes[0..columns];
        @memset(mins, frame_x_64);
        @memset(maxes, frame_x_64);
        var row = doc.blocks.items(.first_child)[index];
        while (row != ir.none) : (row = doc.blocks.items(.next_sibling)[row]) {
            const header = doc.blocks.items(.attr)[row] != ir.none;
            var cell = doc.blocks.items(.first_child)[row];
            var column: u32 = 0;
            while (cell != ir.none and column < columns) : ({
                cell = doc.blocks.items(.next_sibling)[cell];
                column += 1;
            }) {
                const cell_block = doc.blocks.get(cell);
                const measured = try ctx.measureInline(cell, cell_block, cellStyle(inherited, header, aligns, column, cellOverride(doc, cell_block)));
                mins[column] = @max(mins[column], measured.min_64 + frame_x_64);
                maxes[column] = @max(maxes[column], measured.max_64 + frame_x_64);
            }
        }
        var sum_min_64: i64 = 0;
        var sum_max_64: i64 = 0;
        for (mins, maxes) |min, max| {
            sum_min_64 += min;
            sum_max_64 += max;
        }
        if (sum_min_64 + 2 * half_64 > unbounded_width_64) {
            // Wider than the limit even at min-content: every column is cut to an equal share of
            // it (its cells overflow, clipped by the scroll container), and the view says so.
            const share_64: i32 = @intCast(@divFloor(unbounded_width_64 - 2 * half_64, @as(i32, @intCast(columns))));
            sum_min_64 = 0;
            sum_max_64 = 0;
            for (mins, maxes) |*min, *max| {
                min.* = @min(min.*, share_64);
                max.* = @min(max.*, share_64);
                sum_min_64 += min.*;
                sum_max_64 += max.*;
            }
            document.counts.too_wide += 1;
        }
        const sized = table.widths(sum_min_64, sum_max_64, 2 * half_64, width_64);
        const column_widths = document.column_widths[0..columns];
        table.distribute(mins, maxes, sized.grid_64, column_widths);
        assert(sized.grid_64 + 2 * half_64 <= unbounded_width_64);
        const grid_width_64: i32 = @intCast(sized.grid_64);

        const counts = &document.counts;
        const mark = counts.*;
        const table_slot = counts.boxes;
        counts.boxes += 1;
        var cursor_64: i64 = y_64 + half_64;
        var row_ordinal: u32 = 0;
        row = doc.blocks.items(.first_child)[index];
        while (row != ir.none) : (row = doc.blocks.items(.next_sibling)[row]) {
            if (cursor_64 > ctx.height_max_64) return error.DocumentTooTall;
            const row_y: i32 = @intCast(cursor_64);
            const zebra = row_ordinal > 0 and row_ordinal % 2 == 0; // `tbody tr:nth-child(2n)`
            const background = ctx.pushRect(.{ .x_64 = x_64 + half_64, .y_64 = row_y, .width_64 = grid_width_64, .height_64 = 0, .fill = if (zebra) .bg_muted else .bg_default });
            const row_slot = counts.boxes;
            counts.boxes += 1;
            // Cells, top-aligned first; their marks let each be centred once the row's height is known.
            const cell_marks = document.cell_marks;
            const cell_heights = document.cell_heights;
            var row_height_64: i32 = frame_y_64;
            var cell_x_64 = x_64 + half_64;
            var cell = doc.blocks.items(.first_child)[row];
            var column: u32 = 0;
            while (cell != ir.none and column < columns) : ({
                cell = doc.blocks.items(.next_sibling)[cell];
                column += 1;
            }) {
                cell_marks[column] = counts.*;
                const cell_box = counts.boxes;
                counts.boxes += 1;
                const text_before = counts.texts;
                const content_y_64 = row_y + half_64 + padding_y_64;
                // A column of zero-width text only (`| &shy; |`) is as wide as the cell's frame;
                // lines need a positive width, as `layoutBox` gives its blocks (≥ 1 px).
                const header = doc.blocks.items(.attr)[row] != ir.none;
                const cell_block = doc.blocks.get(cell);
                const content_64 = try ctx.layoutInline(cell, cell_block, cell_x_64 + half_64 + padding_x_64, content_y_64, @max(column_widths[column] - frame_x_64, 64), cellStyle(inherited, header, aligns, column, cellOverride(doc, cell_block)), 0);
                cell_heights[column] = content_64 + frame_y_64;
                row_height_64 = @max(row_height_64, cell_heights[column]);
                document.boxes[cell_box] = .{ .block = cell, .depth = depth + 2, .x_64 = cell_x_64, .y_64 = row_y, .width_64 = column_widths[column], .height_64 = 0, .text = if (counts.texts > text_before) text_before else ir.none };
                cell_x_64 += column_widths[column];
            }
            cell_marks[column] = counts.*;
            for (0..column) |c| {
                const box = &document.boxes[cell_marks[c].boxes];
                box.height_64 = row_height_64;
                var after = cell_marks[c];
                after.boxes += 1; // The cell's own box stays at the row's top.
                ctx.shiftRange(after, cell_marks[c + 1], @divTrunc(row_height_64 - cell_heights[c], 2));
            }
            document.rects[background].height_64 = row_height_64;
            document.boxes[row_slot] = .{ .block = row, .depth = depth + 1, .x_64 = x_64 + half_64, .y_64 = row_y, .width_64 = grid_width_64, .height_64 = row_height_64 };
            cursor_64 += row_height_64;
            row_ordinal += 1;
        }
        const height: i64 = cursor_64 + half_64 - y_64;
        if (y_64 + height > ctx.height_max_64) return error.DocumentTooTall;
        const height_64: i32 = @intCast(height);
        const y: i32 = @intCast(y_64);
        try ctx.tableGrid(document.boxes[table_slot + 1 .. counts.boxes], x_64, y, grid_width_64 + 2 * half_64, 2 * half_64, depth + 1);
        document.boxes[table_slot] = .{ .block = index, .depth = depth, .x_64 = x_64, .y_64 = y, .width_64 = sized.box_64, .height_64 = height_64 };
        // The box is a scroll container: it clips the grid's paint and text.
        assert(counts.clips < document.clips.len); // `Sizes.clips` counts the tables.
        const clip_index = counts.clips;
        document.clips[clip_index] = .{ .x_64 = x_64, .y_64 = y, .width_64 = sized.box_64, .height_64 = height_64, .scroll_width_64 = @max(sized.box_64, grid_width_64 + 2 * half_64) };
        counts.clips += 1;
        for (document.texts[mark.texts..counts.texts]) |*t| {
            t.clip = clip_index;
            // An image in a cell is clipped with the text it is inline in (M5 task 1c).
            for (document.fragments[t.fragment_start..t.fragment_end]) |*fragment| fragment.clip = clip_index;
        }
        for (document.rects[mark.rects..counts.rects]) |*rect| rect.clip = clip_index;
        return height_64;
    }

    /// The collapsed borders of a grid whose row and cell boxes are `boxes` (rows at depth
    /// `row_depth`): one rect per row edge and per column edge, `border_64` thick and centred on
    /// the edge, across the grid's outer width.
    fn tableGrid(ctx: *Context, boxes: []const Box, x_64: i32, y_64: i32, outer_width_64: i32, border_64: i32, row_depth: u16) Document.LayoutError!void {
        const half_64 = @divTrunc(border_64, 2);
        var bottom_64 = y_64 + half_64;
        var first_row: ?Box = null;
        for (boxes) |box| {
            if (box.depth != row_depth) continue;
            _ = ctx.pushRect(.{ .x_64 = x_64, .y_64 = box.y_64 - half_64, .width_64 = outer_width_64, .height_64 = border_64, .fill = .border_default });
            bottom_64 = box.y_64 + box.height_64;
            if (first_row == null) first_row = box;
        }
        _ = ctx.pushRect(.{ .x_64 = x_64, .y_64 = bottom_64 - half_64, .width_64 = outer_width_64, .height_64 = border_64, .fill = .border_default });
        const height_64 = bottom_64 + half_64 - y_64;
        // Column edges from the first row's cells.
        var right_64 = x_64 + half_64;
        if (first_row != null) for (boxes) |box| {
            if (box.depth != row_depth + 1 or box.y_64 != first_row.?.y_64) continue;
            _ = ctx.pushRect(.{ .x_64 = box.x_64 - half_64, .y_64 = y_64, .width_64 = border_64, .height_64 = height_64, .fill = .border_default });
            right_64 = box.x_64 + box.width_64;
        };
        _ = ctx.pushRect(.{ .x_64 = right_64 - half_64, .y_64 = y_64, .width_64 = border_64, .height_64 = height_64, .fill = .border_default });
    }

    const Intrinsic = struct { min_64: i32, max_64: i32 };

    /// A leaf block's min- and max-content inline sizes: its widest line laid out at every break
    /// opportunity (without `break-word`'s grapheme breaks, which CSS leaves out of min-content)
    /// and unbounded. 0 without text.
    fn measureInline(ctx: *Context, index: u32, block: ir.Block, s: inline_.Style) Document.LayoutError!Intrinsic {
        const document = ctx.document;
        const fonts_in: inline_.Fonts = .{
            .faces = ctx.pipeline.faces,
            .positioning = ctx.positioning,
            .images = document.images,
            .image_width_64 = 0,
            .label = .{ .text = document.label_text, .buffers = &document.lines_scratch, .pipeline = ctx.pipeline },
        };
        const assembled = inline_.assemble(ctx.doc, block, index, s, ctx.units, fonts_in, document.inline_scratch, 0);
        if (assembled.text.len == 0) return .{ .min_64 = 0, .max_64 = 0 };
        const strut = inline_.strut(ctx.pipeline.faces, s, ctx.units, ctx.positioning);
        var result: Intrinsic = .{ .min_64 = 0, .max_64 = 0 };
        for ([_]i32{ 1, unbounded_width_64 }, [_]bool{ false, true }) |wrap_64, is_max| {
            const laid_out = lines.layoutWith(ctx.pipeline, &document.lines_scratch, assembled.text, assembled.spans, wrap_64, strut, ctx.positioning, .{ .break_word = false }) catch |err| switch (err) {
                error.ParagraphTooTall => return error.DocumentTooTall,
                error.ShapeFailed, error.TooManyGlyphs => |other| return other,
            };
            var widest_64: i32 = 0;
            for (laid_out.lines) |line| widest_64 = @max(widest_64, lines.lineInlineSize(laid_out, line));
            if (is_max) result.max_64 = widest_64 else result.min_64 = widest_64;
        }
        assert(result.min_64 <= result.max_64);
        return result;
    }

    /// The `summary` marker: three bars make a right-pointing triangle (closed) or a
    /// down-pointing one (open). Chrome's `::marker` is ~8×8 px at 1×; bars scale with the display.
    fn summaryMarker(ctx: *Context, x_64: i32, line_text: *const Text, open: bool) void {
        const u = ctx.units;
        const size_64 = u.length(metrics.summary.marker_size_px);
        const bar_64 = u.length(metrics.summary.marker_bar_px);
        const left_64 = x_64 + u.length(metrics.summary.marker_left_px);
        const top_64 = line_text.y_64 + @divTrunc(line_text.height_64 - size_64, 2);
        if (open) {
            const widths = [_]i32{ size_64, @divTrunc(size_64 * 5, 8), bar_64 };
            for (widths, 0..) |width_64, i| {
                const x = left_64 + @divTrunc(size_64 - width_64, 2);
                _ = ctx.pushRect(.{
                    .x_64 = x,
                    .y_64 = top_64 + @as(i32, @intCast(i)) * bar_64,
                    .width_64 = width_64,
                    .height_64 = bar_64,
                    .fill = .fg_default,
                });
            }
        } else {
            const heights = [_]i32{ size_64, @divTrunc(size_64 * 5, 8), bar_64 };
            for (heights, 0..) |height_64, i| {
                const y = top_64 + @divTrunc(size_64 - height_64, 2);
                _ = ctx.pushRect(.{
                    .x_64 = left_64 + @as(i32, @intCast(i)) * bar_64,
                    .y_64 = y,
                    .width_64 = bar_64,
                    .height_64 = height_64,
                    .fill = .fg_default,
                });
            }
        }
    }

    fn placeMarker(ctx: *Context, index: u32, ordinal: u32, content_x_64: i32, content_y_64: i64, content_64: i64, inherited: Inherited, mark: Counts) Document.LayoutError!i64 {
        const doc = ctx.doc;
        const list = doc.lists.get(doc.blocks.items(.attr)[doc.blocks.items(.parent)[index]]);
        const s = marker.styleOf(list.ordered, list.depth, isTaskItem(doc, index));
        if (s == .none) return content_64;
        // `::marker` inherits the item's font: body text in its size and colour.
        const text_style: inline_.Style = .{ .font_css_px = inherited.font_css_px, .line_height = inherited.line_height, .family = .body, .paint = inherited.paint };
        const strut = inline_.strut(ctx.pipeline.faces, text_style, ctx.units, ctx.positioning);
        var height_64 = content_64;
        var top_64 = content_y_64;
        if (ctx.firstBaseline(mark)) |baseline_64| {
            const adjust_64 = baseline_64 - content_y_64 - strut.baseline_64;
            if (adjust_64 >= 0) {
                top_64 += adjust_64;
            } else {
                ctx.shiftSince(mark, @intCast(-adjust_64));
                height_64 -= adjust_64;
            }
        } else height_64 = @max(height_64, strut.line_height_64);
        if (top_64 + strut.line_height_64 > ctx.height_max_64) return error.DocumentTooTall;
        const marker_top_64: i32 = @intCast(top_64);
        if (s.isSymbol()) {
            const symbol: marker.Symbol = .of(@divExact(strut.area.ascent_64, 64));
            const size_64 = symbol.size_px * 64;
            _ = ctx.pushRect(.{
                .x_64 = content_x_64 + symbol.x_px * 64,
                .y_64 = marker_top_64 + strut.baseline_64 - strut.area.ascent_64 + symbol.y_px * 64,
                .width_64 = size_64,
                .height_64 = size_64,
                .fill = inherited.paint,
                .radius_64 = if (s == .square) 0 else size_64,
                // Skia's hairline: one device pixel at every scale.
                .border_64 = if (s == .circle) 64 else 0,
                .border_paint = inherited.paint,
                .shape = if (s == .circle) .ring else .box,
            });
            return height_64;
        }
        // A text marker ends at the content edge, its trailing space included (`white-space: pre`).
        var buffer: [marker.text_bytes_max]u8 = undefined;
        const label = marker.text(list.start +| ordinal, s, &buffer);
        const spans = [1]lines.Span{.{
            .end = @intCast(label.len),
            .format = .{ .family = .body, .style = .regular },
            .size_64 = ctx.units.glyphSize(inherited.font_css_px),
            .tag = @backingInt(inherited.paint),
            .preserve_spaces = true,
        }};
        const laid_out = lines.layout(ctx.pipeline, &ctx.document.lines_scratch, label, &spans, unbounded_width_64, strut, ctx.positioning) catch |err| switch (err) {
            error.ParagraphTooTall => return error.DocumentTooTall,
            error.ShapeFailed, error.TooManyGlyphs => |other| return other,
        };
        assert(laid_out.lines.len == 1);
        const line = laid_out.lines[0];
        var t = try ctx.storeText(laid_out, label, content_x_64 - (line.x_64 + line.width_64), marker_top_64);
        t.marker = true;
        ctx.document.pushText(t);
        return height_64;
    }

    /// The baseline of the first line laid out since `mark` (markers aside), from the top-level
    /// block's top: what an item's marker aligns with.
    /// `.footnotes ol ul` (`footnoteInlineBlock`): an inline-block on an anonymous line, shrink-
    /// wrapped to its max-content width, its top margin inside the line. With `backlinks`, the
    /// footnote's back-links follow it on that line, on its last baseline (cmark-gfm writes them
    /// after the list; the white space between survives, as after any atomic inline), and the
    /// footnote owns their text. Returns the line's height.
    fn layoutInlineBlock(ctx: *Context, index: u32, x_64: i32, y_64: i64, width_64: i32, parent: BoxStyle, depth: u16, backlinks: u32) Document.LayoutError!i32 {
        const document = ctx.document;
        const s = ctx.boxStyle(index, parent.inherited);
        const content_64 = try ctx.maxContent(index, parent.inherited, depth);
        const box_width_64 = @min(width_64, (content_64 orelse width_64));
        const mark = document.counts;
        const box_y_64 = y_64 + s.margin_top_64;
        const box_height_64 = try ctx.layoutBox(index, x_64, box_y_64, box_width_64, parent.inherited, depth, 0, &.{});
        const margin_box_64: i32 = s.margin_top_64 + box_height_64;
        if (backlinks == 0) return margin_box_64;
        // An inline-block's baseline is its last line box's (CSS 2.1 §10.8.1).
        const baseline_64: i32 = @intCast((ctx.lastBaseline(mark) orelse box_y_64 + box_height_64) - y_64);
        const line_style: inline_.Style = .{
            .font_css_px = parent.inherited.font_css_px,
            .line_height = parent.inherited.line_height,
            .family = .body,
            .paint = parent.inherited.paint,
            .leading_box = .{ .advance_64 = box_width_64, .box = .{
                .line_height_64 = margin_box_64,
                .baseline_64 = baseline_64,
                .area = .{ .ascent_64 = baseline_64, .descent_64 = margin_box_64 - baseline_64 },
            } },
        };
        const empty: ir.Block = .{ .kind = .paragraph, .parent = index, .first_child = ir.none, .next_sibling = ir.none, .src_start = 0, .src_end = 0, .run_start = 0, .run_len = 0, .attr = ir.none, .key = 0 };
        const line_mark = document.counts;
        const text_before = document.counts.texts;
        const line_64 = try ctx.layoutInline(ir.none, empty, x_64, @intCast(y_64), width_64, line_style, backlinks);
        assert(document.counts.texts == text_before + 1);
        ctx.backlink_text = text_before;
        // A strut taller above the baseline than the list lowers the list with the line.
        const t = document.texts[text_before];
        const shift_64 = document.lines[t.line_start].baseline_64 - baseline_64;
        if (shift_64 > 0) ctx.shiftRange(mark, line_mark, shift_64);
        return @max(line_64, margin_box_64 + @max(shift_64, 0));
    }

    /// A tight footnote item's paragraph and its nested bullet lists on one line: the lists are
    /// inline-blocks after the text (space separated, aligned on their last baselines), while
    /// their boxes sit inside the item. The paragraph is laid out first for real, then each
    /// list inside it; first each list is laid out once at the origin to measure its margin box
    /// and baseline, and its effects rolled back. Returns the item's content height.
    fn layoutTightFootnoteItem(ctx: *Context, paragraph_index: u32, lists: []const u32, x_64: i32, y_64: i64, width_64: i32, inherited: Inherited, depth: u16) Document.LayoutError!i32 {
        const document = ctx.document;
        assert(lists.len > 0 and lists.len <= inline_.trailing_boxes_max);
        var leading: [inline_.trailing_boxes_max]inline_.Style.LeadingBox = undefined;
        const saved_counts = document.counts;
        const saved_math_boxes = document.math_scratch.box_count;
        const saved_math_items = document.math_scratch.item_count;
        const saved_diagrams = document.diagram_count;
        const saved_backlink = ctx.backlink_text;
        const saved_diagram = ctx.current_diagram;
        for (lists, 0..) |list_index, i| {
            leading[i] = try ctx.measureInlineBlockShadow(list_index, width_64, inherited, depth);
            document.counts = saved_counts;
            document.math_scratch.box_count = saved_math_boxes;
            document.math_scratch.item_count = saved_math_items;
            document.diagram_count = saved_diagrams;
            ctx.backlink_text = saved_backlink;
            ctx.current_diagram = saved_diagram;
        }
        const height_64 = try ctx.layoutBox(paragraph_index, x_64, y_64, width_64, inherited, depth, 0, leading[0..lists.len]);
        const text_index = ctx.last_text;
        if (text_index == ir.none or ctx.last_trailing_count == 0) return error.TooManyGlyphs;
        const t = document.texts[text_index];
        const paragraph = document.paragraph(text_index);
        for (lists, 0..) |list_index, i| {
            const span_index = ctx.last_trailing_spans[i];
            var hit_run: ?lines.Run = null;
            var hit_baseline: i32 = 0;
            find: for (paragraph.lines) |line| {
                for (line.run_start..line.run_end) |run_index| {
                    const run = paragraph.runs[run_index];
                    if (run.span != span_index) continue;
                    hit_run = run;
                    hit_baseline = line.baseline_64;
                    break :find;
                }
            }
            const run = hit_run orelse return error.TooManyGlyphs;
            const final_left_64 = t.x_64 + run.x_64;
            const final_top_64 = t.y_64 + hit_baseline - leading[i].box.baseline_64;
            const list_s = ctx.boxStyle(list_index, inherited);
            const list_mark = document.counts;
            _ = try ctx.layoutBox(list_index, 0, list_s.margin_top_64, leading[i].advance_64, inherited, depth, 0, &.{});
            ctx.shiftRangeXY(list_mark, document.counts, final_left_64, final_top_64);
        }
        return height_64;
    }

    /// Lays out an inline-block once to measure its margin box and last-line baseline, leaving
    /// the boxes where they are for the caller to roll back; returns its strut for inline flow.
    fn measureInlineBlockShadow(ctx: *Context, index: u32, width_64: i32, inherited: Inherited, depth: u16) Document.LayoutError!inline_.Style.LeadingBox {
        const document = ctx.document;
        const s = ctx.boxStyle(index, inherited);
        const content_64 = try ctx.maxContent(index, inherited, depth);
        const box_width_64 = @min(width_64, content_64 orelse width_64);
        const mark = document.counts;
        const box_y_64 = s.margin_top_64;
        const box_height_64 = try ctx.layoutBox(index, 0, @as(i64, box_y_64), box_width_64, inherited, depth, 0, &.{});
        const margin_box_64: i32 = box_y_64 + box_height_64;
        const baseline_raw = ctx.lastBaseline(mark) orelse (@as(i64, box_y_64) + box_height_64);
        const baseline_64: i32 = @intCast(baseline_raw);
        return .{ .advance_64 = box_width_64, .box = .{
            .line_height_64 = margin_box_64,
            .baseline_64 = baseline_64,
            .area = .{ .ascent_64 = baseline_64, .descent_64 = margin_box_64 - baseline_64 },
        } };
    }

    /// The max-content width of a list and what it holds, when it holds only items, lists and
    /// paragraphs (a footnote's bullet list); null otherwise (the caller takes the width it has).
    fn maxContent(ctx: *Context, index: u32, inherited: Inherited, depth: u16) Document.LayoutError!?i32 {
        const doc = ctx.doc;
        const s = ctx.boxStyle(index, inherited);
        const own_64 = s.padding_left_64 + s.padding_right_64 + s.border_left_64;
        switch (doc.blocks.items(.kind)[index]) {
            .paragraph => return own_64 + (try ctx.measureInline(index, doc.blocks.get(index), s.content.?)).max_64,
            .item => {
                if (try ctx.inlineItemContentWidth(index, inherited, depth)) |width_64| return own_64 + width_64;
            },
            else => {},
        }
        switch (doc.blocks.items(.kind)[index]) {
            .list, .item => {
                if (depth + 1 >= limits.layout_nesting_max) return null;
                var widest_64: i32 = 0;
                var child = doc.blocks.items(.first_child)[index];
                while (child != ir.none) : (child = doc.blocks.items(.next_sibling)[child]) {
                    if (skipped(doc, child)) continue;
                    widest_64 = @max(widest_64, (try ctx.maxContent(child, s.inherited, depth + 1)) orelse return null);
                }
                return own_64 + widest_64;
            },
            else => return null,
        }
    }

    /// The max-content width of a tight footnote item's inline flow: its paragraph, a
    /// collapsible space and each following nested bullet list. Null unless that is its shape.
    fn inlineItemContentWidth(ctx: *Context, index: u32, inherited: Inherited, depth: u16) Document.LayoutError!?i32 {
        const doc = ctx.doc;
        if (depth + 1 >= limits.layout_nesting_max) return null;
        const s = ctx.boxStyle(index, inherited);
        var first = doc.blocks.items(.first_child)[index];
        while (first != ir.none and skipped(doc, first)) first = doc.blocks.items(.next_sibling)[first];
        if (first == ir.none or doc.blocks.items(.kind)[first] != .paragraph or !tightParagraph(doc, first)) return null;
        var trailing_count: usize = 0;
        var probe = doc.blocks.items(.next_sibling)[first];
        while (probe != ir.none) : (probe = doc.blocks.items(.next_sibling)[probe]) {
            if (skipped(doc, probe)) continue;
            if (!footnoteInlineBlock(doc, probe)) return null;
            trailing_count += 1;
            if (trailing_count > inline_.trailing_boxes_max) return null;
        }
        if (trailing_count == 0) return null;
        const para_style = ctx.boxStyle(first, s.inherited).content orelse return null;
        const paragraph = try ctx.measureInline(first, doc.blocks.get(first), para_style);
        const space_64 = try ctx.inlineSpaceWidth64(para_style);
        var width_64: i32 = paragraph.max_64;
        probe = doc.blocks.items(.next_sibling)[first];
        while (probe != ir.none) : (probe = doc.blocks.items(.next_sibling)[probe]) {
            if (skipped(doc, probe)) continue;
            const list_64 = (try ctx.maxContent(probe, s.inherited, depth + 1)) orelse return null;
            if (width_64 > 0) width_64 = std.math.add(i32, width_64, space_64) catch return error.DocumentTooTall;
            width_64 = std.math.add(i32, width_64, list_64) catch return error.DocumentTooTall;
        }
        return width_64;
    }

    /// One body-style space's advance at the current scale, measured the way a line places it.
    fn inlineSpaceWidth64(ctx: *Context, inline_style: inline_.Style) Document.LayoutError!i32 {
        const strut = inline_.strut(ctx.pipeline.faces, inline_style, ctx.units, ctx.positioning);
        const format: text.itemize.Format = .{
            .family = inline_style.family,
            .style = if (inline_style.bold) .bold else .regular,
        };
        const size_64 = ctx.units.glyphSize(inline_style.font_css_px);
        const tag = @backingInt(inline_style.paint);
        const wide_spans = [1]lines.Span{.{ .end = 3, .format = format, .size_64 = size_64, .tag = tag }};
        const narrow_spans = [1]lines.Span{.{ .end = 2, .format = format, .size_64 = size_64, .tag = tag }};
        const wide = lines.layout(ctx.pipeline, &ctx.document.lines_scratch, "a a", &wide_spans, unbounded_width_64, strut, ctx.positioning) catch |err| switch (err) {
            error.ParagraphTooTall => return error.DocumentTooTall,
            error.ShapeFailed, error.TooManyGlyphs => |other| return other,
        };
        const wide_64 = lines.lineInlineSize(wide, wide.lines[0]);
        const narrow = lines.layout(ctx.pipeline, &ctx.document.lines_scratch, "aa", &narrow_spans, unbounded_width_64, strut, ctx.positioning) catch |err| switch (err) {
            error.ParagraphTooTall => return error.DocumentTooTall,
            error.ShapeFailed, error.TooManyGlyphs => |other| return other,
        };
        return @max(wide_64 - lines.lineInlineSize(narrow, narrow.lines[0]), 0);
    }

    /// The last baseline of the text laid out since `mark` (markers skipped), from the top-level
    /// block's top.
    fn lastBaseline(ctx: *const Context, mark: Counts) ?i64 {
        const document = ctx.document;
        var index = document.counts.texts;
        while (index > mark.texts) {
            index -= 1;
            const t = document.texts[index];
            if (t.marker or t.line_end == t.line_start) continue;
            return @as(i64, t.y_64) + document.lines[t.line_end - 1].baseline_64;
        }
        return null;
    }

    fn firstBaseline(ctx: *const Context, mark: Counts) ?i64 {
        const document = ctx.document;
        for (document.texts[mark.texts..document.counts.texts]) |t| {
            if (t.marker or t.line_end == t.line_start) continue;
            return @as(i64, t.y_64) + document.lines[t.line_start].baseline_64;
        }
        return null;
    }

    /// Moves everything laid out since `mark` down by `delta_64`.
    fn shiftSince(ctx: *Context, mark: Counts, delta_64: i32) void {
        assert(delta_64 > 0);
        ctx.shiftRange(mark, ctx.document.counts, delta_64);
    }

    /// Moves down by `delta_64` what was laid out between two marks.
    fn shiftRange(ctx: *Context, mark: Counts, counts: Counts, delta_64: i32) void {
        assert(delta_64 >= 0);
        ctx.shiftRangeXY(mark, counts, 0, delta_64);
    }

    /// Translates the boxes, rects, texts, fragments, clips and diagrams laid out since `mark`.
    fn shiftRangeXY(ctx: *Context, mark: Counts, counts: Counts, dx_64: i32, dy_64: i32) void {
        if (dx_64 == 0 and dy_64 == 0) return;
        const document = ctx.document;
        for (document.boxes[mark.boxes..counts.boxes]) |*box| {
            box.x_64 += dx_64;
            box.y_64 += dy_64;
        }
        for (document.rects[mark.rects..counts.rects]) |*rect| {
            rect.x_64 += dx_64;
            rect.y_64 += dy_64;
        }
        for (document.texts[mark.texts..counts.texts]) |*t| {
            t.x_64 += dx_64;
            t.y_64 += dy_64;
        }
        for (document.fragments[mark.fragments..counts.fragments]) |*fragment| {
            fragment.x_64 += dx_64;
            fragment.y_64 += dy_64;
        }
        for (document.clips[mark.clips..counts.clips]) |*clip| {
            clip.x_64 += dx_64;
            clip.y_64 += dy_64;
        }
        for (document.diagrams[mark.diagrams..counts.diagrams]) |*entry| {
            entry.x_64 += dx_64;
            entry.y_64 += dy_64;
        }
    }

    /// Makes `box` (a scroll container's padding box, with style `s`) the clip of the texts and
    /// rects laid out since `text_start`/`rect_start`, and sets its scroll width from their lines.
    fn clipTexts(ctx: *Context, text_start: u32, rect_start: u32, rect_end: u32, box: Clip, s: BoxStyle) void {
        const document = ctx.document;
        const counts = &document.counts;
        assert(counts.clips < document.clips.len); // `Sizes.clips` counts the code blocks.
        var clip = box;
        for (document.texts[text_start..counts.texts]) |*t| {
            assert(t.clip == Text.no_clip);
            t.clip = counts.clips;
            for (document.fragments[t.fragment_start..t.fragment_end]) |*fragment| fragment.clip = counts.clips;
            for (document.lines[t.line_start..t.line_end]) |line| {
                const right_64 = t.x_64 - box.x_64 + line.x_64 + line.width_64 + s.padding_right_64;
                clip.scroll_width_64 = @max(clip.scroll_width_64, right_64);
            }
        }
        // A code block's line backgrounds scroll with its text too (M6's diff lines).
        for (document.rects[rect_start..rect_end]) |*rect| {
            if (rect.clip == Text.no_clip) rect.clip = counts.clips;
        }
        document.clips[counts.clips] = clip;
        counts.clips += 1;
    }

    /// A code block's syntax backgrounds (M6): one rect per run whose class paints one, so a diff
    /// line's `+`/`-` colour covers exactly the line's text—GitHub's `pl-mi1`/`pl-md`. The runs sit
    /// in their line's content area; the caller clips the rects to the block (`clipTexts`).
    fn codeBackgrounds(ctx: *Context, assembled: inline_.Assembled, paragraph: lines.Paragraph, x_64: i32, y_64: i32) void {
        for (paragraph.lines) |line| {
            const height_64 = line.area_bottom_64 - line.area_top_64;
            if (height_64 <= 0) continue;
            var index = line.run_start;
            while (index < line.run_end) {
                const span_index = paragraph.runs[index].span;
                var left_64 = paragraph.runs[index].x_64;
                var right_64 = left_64 + paragraph.runs[index].width_64;
                index += 1;
                // A font fallback splits one span into several runs; they share one background.
                while (index < line.run_end and paragraph.runs[index].span == span_index) : (index += 1) {
                    const run = paragraph.runs[index];
                    left_64 = @min(left_64, run.x_64);
                    right_64 = @max(right_64, run.x_64 + run.width_64);
                }
                const paint: Paint = @fromBackingInt(@intCast(assembled.spans[span_index].tag));
                const background = syntax.backgroundOfPaint(paint) orelse continue;
                if (right_64 <= left_64) continue;
                _ = ctx.pushRect(.{
                    .x_64 = x_64 + left_64,
                    .y_64 = y_64 + line.area_top_64,
                    .width_64 = right_64 - left_64,
                    .height_64 = height_64,
                    .fill = background,
                });
            }
        }
    }

    fn fragmentContext(ctx: *const Context, assembled: inline_.Assembled, strut: lines.Strut, s: inline_.Style) fragments.Context {
        return .{
            .spans = assembled.spans,
            .infos = assembled.infos,
            .strut = strut,
            .size_64 = ctx.units.fontSize(s.font_css_px),
            .scale = ctx.units.scale,
            .paint = s.paint,
            .code_radius_64 = ctx.units.length(metrics.code_inline.radius_px),
        };
    }

    fn pushRect(ctx: *Context, rect: Rect) u32 {
        const counts = &ctx.document.counts;
        assert(counts.rects < ctx.document.rects.len); // `Sizes.rectsMax` bounds them.
        ctx.document.rects[counts.rects] = rect;
        counts.rects += 1;
        return counts.rects - 1;
    }

    /// The box model of block `index` (DESIGN §6, `style.metrics`).
    fn boxStyle(ctx: *const Context, index: u32, inherited: Inherited) BoxStyle {
        const doc = ctx.doc;
        const u = ctx.units;
        const block = doc.blocks.get(index);
        const font = inherited.font_css_px;
        const paragraph_margin_64 = u.length(metrics.block.margin_bottom_px);
        const body_text: inline_.Style = .{ .font_css_px = font, .line_height = inherited.line_height, .family = .body, .paint = inherited.paint };
        return switch (block.kind) {
            .paragraph, .html, .cell => blk: {
                var margins: Margins = .{ .top_64 = 0, .bottom_64 = if (block.kind == .cell) 0 else paragraph_margin_64 };
                // A tight item's text has no `<p>` (cmark), a loose item's has `li > p`'s top margin.
                if (block.kind == .paragraph and inItem(doc, index)) margins = if (tightParagraph(doc, index))
                    .{ .top_64 = 0, .bottom_64 = 0 }
                else
                    .{ .top_64 = u.length(metrics.list.paragraph_margin_top_px), .bottom_64 = paragraph_margin_64 };
                var content = body_text;
                // A paragraph that is one display expression (`$$…$$`) is centred, as GitHub's
                // `math-renderer[display=block]` is.
                if (displayMathOnly(doc, index)) content.text_align = .center;
                break :blk .{ .margin_top_64 = margins.top_64, .margin_bottom_64 = margins.bottom_64, .inherited = inherited, .content = content };
            },
            .heading => blk: {
                const level = doc.headings.items(.level)[block.attr];
                assert(level >= 1 and level <= 6);
                const size_css_px = font * metrics.heading.size_em[level - 1];
                const ruled = level <= 2;
                break :blk .{
                    .margin_top_64 = u.length(metrics.heading.margin_top_px),
                    .margin_bottom_64 = u.length(metrics.heading.margin_bottom_px),
                    .padding_bottom_64 = if (ruled) u.em(metrics.heading.padding_bottom_em, size_css_px) else 0,
                    .border_bottom_64 = if (ruled) u.border(metrics.heading.rule_px) else 0,
                    .border_paint = .border_muted,
                    .inherited = inherited,
                    .content = .{
                        .font_css_px = size_css_px,
                        .line_height = metrics.heading.line_height,
                        .family = .body,
                        .bold = true,
                        .paint = if (level == 6) .fg_muted else inherited.paint,
                        .code_em = 1,
                        .code_padding_x_em = metrics.heading.code_padding_x_em,
                        .code_padding_y_em = 0,
                    },
                };
            },
            .hr => .{
                .margin_top_64 = u.length(metrics.hr.margin_y_px),
                .margin_bottom_64 = u.length(metrics.hr.margin_y_px),
                .inherited = inherited,
                .fixed_height_64 = u.length(metrics.hr.height_px),
            },
            .front_matter => .{
                .margin_bottom_64 = paragraph_margin_64,
                .inherited = inherited,
            },
            .quote => .{
                .margin_bottom_64 = paragraph_margin_64,
                .padding_left_64 = u.em(metrics.blockquote.padding_x_em, font),
                .padding_right_64 = u.em(metrics.blockquote.padding_x_em, font),
                .border_left_64 = u.border(metrics.blockquote.border_left_em * font),
                .zero_child_edges = true,
                .inherited = .{ .paint = .fg_muted, .font_css_px = font, .line_height = inherited.line_height },
            },
            // The coloured rule and padding; the title row comes first in its flow (`layoutAlertTitle`).
            .alert => .{
                .margin_bottom_64 = paragraph_margin_64,
                .padding_top_64 = u.length(metrics.alert.padding_y_px),
                .padding_bottom_64 = u.length(metrics.alert.padding_y_px),
                .padding_left_64 = u.length(metrics.alert.padding_x_px),
                .padding_right_64 = u.length(metrics.alert.padding_x_px),
                .border_left_64 = u.border(metrics.alert.border_left_em * font),
                .border_paint = alertPaint(@fromBackingInt(@intCast(block.attr))),
                .zero_child_edges = true,
                .inherited = inherited,
            },
            // `pre`: monospace on the muted background, `white-space: pre`, clipped (`clipTexts`).
            .code => .{
                .margin_bottom_64 = paragraph_margin_64,
                .padding_top_64 = u.length(metrics.code_block.padding_px),
                .padding_bottom_64 = u.length(metrics.code_block.padding_px),
                .padding_left_64 = u.length(metrics.code_block.padding_px),
                .padding_right_64 = u.length(metrics.code_block.padding_px),
                .background = .bg_muted,
                .radius_64 = u.length(metrics.code_block.radius_px),
                .inherited = inherited,
                .content = .{
                    .font_css_px = font * metrics.code_block.size_em,
                    .line_height = metrics.code_block.line_height,
                    .family = .mono,
                    .paint = .fg_default,
                    .code_em = 1,
                    .preformatted = true,
                },
            },
            // A list inside another (`ul ul`, `ol ul` …) has no margins. Markers: `placeMarker`.
            // The footnotes' own list is indented 1rem (`.footnotes ol`), not 2em.
            .list => if (footnoteInlineBlock(doc, index)) .{
                .margin_top_64 = u.length(metrics.footnotes.bullet_list_margin_top_px),
                .padding_left_64 = u.length(metrics.footnotes.bullet_list_indent_px),
                .inherited = inherited,
            } else .{
                .margin_bottom_64 = if (doc.lists.items(.depth)[block.attr] > 0) 0 else paragraph_margin_64,
                .padding_left_64 = if (doc.blocks.items(.kind)[block.parent] == .footnotes)
                    u.length(metrics.footnotes.list_indent_px)
                else
                    u.em(metrics.list.indent_em, font),
                .inherited = inherited,
            },
            .item, .footnote_def => .{ .margin_top_64 = itemGap(doc, index, u, font), .inherited = inherited },
            // `section.footnotes`: 12 px, muted, a 1 px rule on top (its `h2` is `sr-only`).
            .footnotes => .{
                .border_top_64 = u.border(metrics.footnotes.rule_px),
                .border_paint = .border_default,
                .inherited = .{ .paint = .fg_muted, .font_css_px = metrics.footnotes.size_px, .line_height = inherited.line_height },
            },
            // Task 5e stand-in: rows and cells stacked.
            .table => .{ .margin_bottom_64 = paragraph_margin_64, .inherited = inherited },
            // Raw HTML's `div`/`p`/`dl` (M5 task 4): no UA margins for a div, 16 px below a p or
            // dl; their own text is centred/right-aligned by `align`. A container with block
            // children flows; `inline.assemble` gives its own runs a paragraph.
            .html_div => blk: {
                const attr = if (block.attr != ir.none) doc.html_attrs.get(block.attr) else ir.HtmlAttr{ .tag = .div };
                var text_style = body_text;
                text_style.text_align = switch (attr.text_align) {
                    .start => .start,
                    .center => .center,
                    .end => .end,
                    .justify => .start, // unsupported: justified text starts like normal text
                };
                break :blk .{
                    .margin_top_64 = u.length(@floatFromInt(attr.margin_top_px)),
                    .margin_bottom_64 = u.length(@floatFromInt(attr.margin_bottom_px)),
                    .inherited = inherited,
                    .content = if (block.run_len > 0) text_style else null,
                };
            },
            // `details`: 16 px below, children flow; closed, only its summary shows (`layoutFlow`).
            .details => .{
                .margin_bottom_64 = paragraph_margin_64,
                .inherited = inherited,
                .content = if (block.run_len > 0) body_text else null,
            },
            // `summary` is `display: list-item` inside; the marker's space is its left padding.
            .summary => blk: {
                var content = body_text;
                content.text_align = .start;
                break :blk .{
                    .padding_left_64 = u.em(metrics.summary.marker_em, font),
                    .inherited = inherited,
                    .content = content,
                };
            },
            // A ```math fence: a display expression, centred (M7).
            .math => blk: {
                var content = body_text;
                content.text_align = .center;
                break :blk .{ .margin_bottom_64 = paragraph_margin_64, .inherited = inherited, .content = content };
            },
            // A Mermaid fence: the scene fills the content box (`layoutDiagram`); no inline text.
            .diagram => .{ .margin_bottom_64 = paragraph_margin_64, .inherited = inherited },
            .document, .row, .image_block => .{
                .inherited = inherited,
                .content = if (block.run_len > 0) body_text else null,
            },
        };
    }
};

/// `li + li { margin-top: .25em }`, or `.task-list-item + .task-list-item`'s 4 px (a px value:
/// they differ where the font isn't 16 px, in footnotes).
/// Frontmatter card cell text: keys are semibold `fg_muted`, values regular `fg_default`.
fn frontMatterCellStyle(inherited: Inherited, key: bool) inline_.Style {
    return .{
        .font_css_px = inherited.font_css_px,
        .line_height = inherited.line_height,
        .family = .body,
        .bold = key,
        .paint = if (key) .fg_muted else .fg_default,
    };
}

/// A table cell's text: a header cell (`th`) is semibold and centred, unless its column has a GFM
/// alignment (`aligns`: 0, 'l', 'c', 'r' per column), which every cell of the column takes.
fn cellStyle(inherited: Inherited, header: bool, aligns: []const u8, column: u32, override: ?ir.HtmlAttr.Align) inline_.Style {
    const column_align: u8 = if (column < aligns.len) aligns[column] else 0;
    const text_align: lines.Align = if (override) |own| switch (own) {
        .start => .start,
        .center => .center,
        .end => .end,
        .justify => .start,
    } else switch (column_align) {
        'l' => .start,
        'c' => .center,
        'r' => .end,
        else => if (header) .center else .start,
    };
    return .{
        .font_css_px = inherited.font_css_px,
        .line_height = inherited.line_height,
        .family = .body,
        .bold = header,
        .paint = inherited.paint,
        .text_align = text_align,
    };
}

/// An HTML cell's own `align` attribute (M5 task 4), which wins over its column's.
fn cellOverride(doc: *const ir.Doc, block: ir.Block) ?ir.HtmlAttr.Align {
    if (block.attr == ir.none) return null;
    return doc.html_attrs.items(.text_align)[block.attr];
}

/// A bullet list in a footnote (`.footnotes ol ul`, GitHub's CSS): an inline-block.
fn footnoteInlineBlock(doc: *const ir.Doc, index: u32) bool {
    const blocks = doc.blocks.slice();
    if (blocks.items(.kind)[index] != .list or doc.lists.items(.ordered)[blocks.items(.attr)[index]]) return false;
    var ancestor = blocks.items(.parent)[index];
    while (ancestor != ir.none) : (ancestor = blocks.items(.parent)[ancestor]) {
        if (blocks.items(.kind)[ancestor] == .footnotes) return true;
    }
    return false;
}

fn itemGap(doc: *const ir.Doc, index: u32, u: Units, font_css_px: f32) i32 {
    const previous = previousSibling(doc, index);
    if (previous == ir.none) return 0;
    if (isTaskItem(doc, previous) and isTaskItem(doc, index)) return u.length(metrics.list.task_item_gap_px);
    return u.em(metrics.list.item_gap_em, font_css_px);
}

/// The sibling before `index`, or `ir.none`. Pre-order with contiguous subtrees: `index − 1` is
/// the previous sibling or its last descendant, so walking up from it is bounded by the nesting.
fn previousSibling(doc: *const ir.Doc, index: u32) u32 {
    const parents = doc.blocks.items(.parent);
    const parent = parents[index];
    if (parent == ir.none or doc.blocks.items(.first_child)[parent] == index) return ir.none;
    var sibling = index - 1;
    while (parents[sibling] != parent) sibling = parents[sibling];
    assert(doc.blocks.items(.next_sibling)[sibling] == index);
    return sibling;
}

/// GitHub's `li.task-list-item`: its first child is a paragraph that starts with a checkbox.
pub fn isTaskItem(doc: *const ir.Doc, item: u32) bool {
    const kind = doc.blocks.items(.kind)[item];
    assert(kind == .item or kind == .footnote_def);
    if (kind == .footnote_def) return false;
    const first = doc.blocks.items(.first_child)[item];
    if (first == ir.none) return false;
    const block = doc.blocks.get(first);
    if (block.kind != .paragraph or block.run_len == 0) return false;
    const first_run = doc.runs.items(.kind)[block.run_start];
    return first_run == .checkbox_unchecked or first_run == .checkbox_checked;
}

/// In a list item, or a footnote (an item of the footnotes' list).
fn inItem(doc: *const ir.Doc, index: u32) bool {
    const parent = doc.blocks.items(.parent)[index];
    if (parent == ir.none) return false;
    const kind = doc.blocks.items(.kind)[parent];
    return kind == .item or kind == .footnote_def;
}

/// The back-links (`↩`, `↩²` …) to append to block `index`: a footnote's references, when it is
/// the footnote's last child and a paragraph (cmark-gfm puts them inside its `<p>`).
fn backlinksAfter(doc: *const ir.Doc, index: u32) u32 {
    const parent = doc.blocks.items(.parent)[index];
    if (parent == ir.none or doc.blocks.items(.kind)[parent] != .footnote_def) return 0;
    if (doc.blocks.items(.kind)[index] != .paragraph or doc.blocks.items(.next_sibling)[index] != ir.none) return 0;
    return doc.footnote_defs.items(.ref_count)[doc.blocks.items(.attr)[parent]];
}

/// A footnote whose last child isn't a paragraph ends with its back-links in an anonymous block
/// (cmark-gfm writes them after that child): their count, or null.
fn backlinkLine(doc: *const ir.Doc, index: u32) ?u32 {
    if (doc.blocks.items(.kind)[index] != .footnote_def) return null;
    const last = lastChildRaw(doc, index, .{});
    if (last != ir.none and doc.blocks.items(.kind)[last] == .paragraph) return null;
    const count = doc.footnote_defs.items(.ref_count)[doc.blocks.items(.attr)[index]];
    return if (count > 0) count else null;
}

/// A paragraph that is one display-math run (`$$…$$`): GitHub centres it as a block.
fn displayMathOnly(doc: *const ir.Doc, index: u32) bool {
    const block = doc.blocks.get(index);
    if (block.run_len != 1) return false;
    const run = doc.runs.get(block.run_start);
    return run.kind == .math_inline and run.style.math_display;
}

/// A paragraph directly in an item of a tight list: cmark renders its text without `<p>`, so it
/// has no margins and its lines are the item's (the dump prints them so).
pub fn tightParagraph(doc: *const ir.Doc, index: u32) bool {
    if (doc.blocks.items(.kind)[index] != .paragraph or !inItem(doc, index)) return false;
    const list = doc.blocks.items(.parent)[doc.blocks.items(.parent)[index]];
    assert(list != ir.none and doc.blocks.items(.kind)[list] == .list);
    return doc.lists.items(.tight)[doc.blocks.items(.attr)[list]];
}

/// GitHub's alert titles and their octicons.
fn alertTitle(kind: ir.AlertKind) []const u8 {
    return switch (kind) {
        .note => "Note",
        .tip => "Tip",
        .important => "Important",
        .warning => "Warning",
        .caution => "Caution",
    };
}

fn alertIcon(kind: ir.AlertKind) text.octicons.Icon {
    return switch (kind) {
        .note => .info,
        .tip => .light_bulb,
        .important => .report,
        .warning => .alert,
        .caution => .stop,
    };
}

/// `.markdown-alert-<kind> .markdown-alert-title { color }` (the caution title is `fg_danger`,
/// a shade off its rule's `border_danger_emphasis`).
fn alertTitlePaint(kind: ir.AlertKind) Paint {
    return switch (kind) {
        .note => .fg_accent,
        .tip => .fg_success,
        .important => .fg_done,
        .warning => .fg_attention,
        .caution => .fg_danger,
    };
}

fn alertPaint(kind: ir.AlertKind) Paint {
    return switch (kind) {
        .note => .border_accent_emphasis,
        .tip => .border_success_emphasis,
        .important => .border_done_emphasis,
        .warning => .border_attention_emphasis,
        .caution => .border_danger_emphasis,
    };
}

/// Blocks that render nothing and take no space: an alert's marker-only first paragraph (the
/// title row replaces it, task 5d).
fn skipped(doc: *const ir.Doc, index: u32) bool {
    const block = doc.blocks.get(index);
    return block.kind == .paragraph and block.run_len == 0 and block.parent != ir.none and
        doc.blocks.items(.kind)[block.parent] == .alert;
}

fn detailsClosed(doc: *const ir.Doc, parent: u32, details: Details) bool {
    return doc.blocks.items(.kind)[parent] == .details and !details.isOpen(doc, parent);
}

fn firstShown(doc: *const ir.Doc, parent: u32, details: Details) u32 {
    const closed = detailsClosed(doc, parent, details);
    var child = doc.blocks.items(.first_child)[parent];
    while (child != ir.none) : (child = doc.blocks.items(.next_sibling)[child]) {
        if (skipped(doc, child)) continue;
        if (closed and doc.blocks.items(.kind)[child] != .summary) continue;
        return child;
    }
    return ir.none;
}

/// The last child a parent's bottom margin may collapse with (none past a footnote's back-link
/// line, an anonymous block without margins).
fn lastChild(doc: *const ir.Doc, parent: u32, details: Details) u32 {
    if (backlinkLine(doc, parent) != null) return ir.none;
    const child = lastChildRaw(doc, parent, details);
    return if (child != ir.none and skipped(doc, child)) ir.none else child;
}

fn lastChildRaw(doc: *const ir.Doc, parent: u32, details: Details) u32 {
    const closed = detailsClosed(doc, parent, details);
    var child = doc.blocks.items(.first_child)[parent];
    if (child == ir.none) return ir.none;
    var last = ir.none;
    while (child != ir.none) : (child = doc.blocks.items(.next_sibling)[child]) {
        if (closed and doc.blocks.items(.kind)[child] != .summary) continue;
        last = child;
    }
    return last;
}

fn lastShown(doc: *const ir.Doc, index: u32, details: Details) bool {
    const parent = doc.blocks.items(.parent)[index];
    if (parent != ir.none and detailsClosed(doc, parent, details)) return doc.blocks.items(.kind)[index] == .summary;
    return doc.blocks.items(.next_sibling)[index] == ir.none;
}

/// The longest alert title ("Important").
const alert_title_bytes_max = 9;

/// Every bound `init` reserves, from one pass over the IR.
const Sizes = struct {
    blocks: u32,
    /// Bytes of all leaf blocks' assembled text, and of the longest one (at least the hint
    /// letters', which every layout shapes: `hints.layoutLetters`).
    bytes: u64,
    longest: u32,
    /// Bytes of the runs with inline boxes or decorations (`inline_.decoratedBytesMax`).
    decorated: u64,
    /// Scroll containers: code blocks and tables (≥ 1).
    clips: u32,
    /// Alerts: each adds a title row's box, its text and its `svg` fragment.
    alerts: u32,
    /// Columns of the widest table (≥ 1).
    columns: u32,
    /// Text fragments: one per block at most (a leaf's lines, an item's marker, an alert's
    /// title), plus a footnote's back-link line when its last child isn't a paragraph (the
    /// footnote also has its marker), plus one label per image and one marker text per math box.
    texts: u32,
    /// Math expressions in the document (one marker text each) and the item bound of all of them.
    math_boxes: u32,
    math_items: u32,
    /// One rect per highlighted run that paints a background (M6's diff lines; a line is one run
    /// in a code block, so this is ≤ the number of markup spans).
    backgrounds: u32,
    /// Mermaid diagrams that get a layout, and the output they may add: labels, their bytes, and
    /// the shape/edge quads (`limits.diagram_rects_max` each).
    diagrams: u32,
    diagram_rects: u32,

    fn of(doc: *const ir.Doc) Sizes {
        var sizes: Sizes = .{ .blocks = @intCast(@max(doc.blocks.len, 1)), .bytes = 0, .longest = hints.letters_text.len, .decorated = 0, .clips = 1, .alerts = 0, .columns = 1, .texts = @intCast(@max(doc.blocks.len, 1)), .math_boxes = 0, .math_items = 0, .backgrounds = 0, .diagrams = 0, .diagram_rects = 0 };
        for (0..doc.blocks.len) |index| {
            const block = doc.blocks.get(index);
            if (block.kind == .code) {
                sizes.clips += 1;
                // Each highlighted line segment paints one background rect (`codeBackgrounds`).
                if (block.run_len == 1) {
                    const run = doc.runs.get(block.run_start);
                    const code_text = doc.str(run.text_start, run.text_len);
                    const highlights = doc.highlightRange(@intCast(index));
                    for (highlights.start, highlights.end, highlights.class) |start, end, class| {
                        if (syntax.background(class) == null) continue;
                        const from = @min(@as(usize, start), code_text.len);
                        const to = @min(@as(usize, end), code_text.len);
                        if (to <= from) continue;
                        sizes.backgrounds += 1 + @as(u32, @intCast(std.mem.countScalar(u8, code_text[from..to], '\n')));
                    }
                }
            }
            if (block.kind == .diagram and sizes.diagrams < limits.diagrams_per_doc_max) {
                sizes.diagrams += 1;
                sizes.clips += 1;
                sizes.diagram_rects += limits.diagram_rects_max;
                // A diagram's labels and ids all come from its fence; node and edge labels
                // together are bounded by twice its bytes (an id can be a label too).
                if (block.run_len > 0) {
                    const source_len: u32 = doc.runs.items(.text_len)[block.run_start];
                    sizes.bytes += 2 * @as(u64, source_len);
                    sizes.longest = @max(sizes.longest, @min(source_len, limits.diagram_label_bytes_max));
                    const labels = @min(limits.diagram_nodes_max + limits.diagram_edges_max, 2 * source_len + 2);
                    sizes.texts += labels;
                }
            }
            if (block.kind == .table) {
                sizes.clips += 1;
                sizes.columns = @max(sizes.columns, doc.tables.items(.columns)[block.attr]);
            }
            if (block.kind == .alert) {
                sizes.alerts += 1;
                sizes.bytes += alert_title_bytes_max;
                sizes.longest = @max(sizes.longest, alert_title_bytes_max);
            }
            if (block.kind == .item) {
                // A marker's text ("mmmdccclxxxviii. "), laid out like a paragraph's.
                sizes.bytes += marker.text_bytes_max;
                sizes.longest = @max(sizes.longest, marker.text_bytes_max);
            }
            // A footnote's back-links: after its last paragraph, or on a line of their own.
            const backlink_bytes = if (block.kind == .footnote_def)
                inline_.backlinkBytesMax(doc.footnote_defs.items(.ref_count)[block.attr])
            else
                0;
            sizes.bytes += backlink_bytes;
            sizes.decorated += backlink_bytes;
            if (backlinkLine(doc, @intCast(index)) != null) sizes.texts += 1;
            const last_paragraph = backlinksAfter(doc, @intCast(index)) > 0;
            if (backlink_bytes > 0 and !last_paragraph) sizes.longest = @max(sizes.longest, backlink_bytes);
            if (block.run_len == 0) continue;
            const own_backlinks = if (last_paragraph) inline_.backlinkBytesMax(backlinksAfter(doc, @intCast(index))) else 0;
            const bytes = inline_.bytesMax(doc, block) + own_backlinks;
            sizes.bytes += bytes - own_backlinks;
            sizes.longest = @max(sizes.longest, bytes);
            sizes.decorated += inline_.decoratedBytesMax(doc, block);
            // Each image: a label text (alt text, source and reason copied into `chars`), a clip,
            // and an atomic span or a label-shaped box (its fragment and placeholder rect).
            const kinds = doc.runs.items(.kind)[block.run_start..][0..block.run_len];
            const lens = doc.runs.items(.text_len)[block.run_start..][0..block.run_len];
            const label_extra: u32 = 2 + images.source_bytes_max + 2 + "undecodable".len;
            for (kinds, lens) |kind, len| {
                if (kind == .image) {
                    sizes.bytes += len + label_extra;
                    sizes.longest = @max(sizes.longest, len + label_extra);
                    sizes.decorated += len + label_extra;
                    sizes.texts += 1;
                    sizes.clips += 1;
                } else if (kind == .math_inline) {
                    sizes.math_boxes += 1;
                    sizes.math_items += math_engine.itemsBound(len);
                    sizes.texts += 1;
                }
            }
        }
        return sizes;
    }

    /// Output runs of decorated spans: like `glyphsMax`, ≤ 2 glyphs per byte plus one shaped word
    /// (a run holds ≥ 1 glyph). Past it (glyph-heavy scripts), layout fails with TooManyGlyphs.
    fn decoratedRunsMax(sizes: Sizes) usize {
        if (sizes.decorated == 0) return 0;
        return @intCast(2 * sizes.decorated + limits.shape_glyphs_max);
    }

    /// A decorated run is in at most 4 elements with fragments (`sup > a`, `del`, `a` and
    /// `code`/`g-emoji`/`kbd`).
    fn fragmentsMax(sizes: Sizes) usize {
        return 4 * sizes.decoratedRunsMax() + sizes.alerts;
    }

    fn boxesMax(sizes: Sizes) usize {
        return @as(usize, sizes.blocks) + sizes.alerts;
    }

    /// `lines.Buffers`'s bound for one paragraph: 2 glyphs per byte, as `limits.shape_glyphs_max`
    /// is per shaped word, plus one word's worth.
    fn paragraphGlyphsMax(sizes: Sizes) u32 {
        return 2 * sizes.longest + limits.shape_glyphs_max;
    }

    fn glyphsMax(sizes: Sizes) usize {
        return @intCast(2 * sizes.bytes + limits.shape_glyphs_max + sizes.math_items);
    }

    /// Runs are pieces (≤ one per byte) cut by lines (≤ one per glyph).
    fn runsMax(sizes: Sizes) usize {
        return @as(usize, @intCast(sizes.bytes)) + sizes.glyphsMax();
    }

    /// A box draws at most a background and two borders, or one fixed fill; a decorated run at
    /// most a code background, an underline, a strike and a kbd's shadow.
    fn rectsMax(sizes: Sizes) usize {
        return 3 * @as(usize, sizes.blocks) + 4 * sizes.decoratedRunsMax() + sizes.backgrounds + sizes.math_items + sizes.diagram_rects;
    }

    fn reserveBytes(sizes: Sizes) usize {
        const longest: usize = sizes.longest;
        const paragraph_glyphs: usize = sizes.paragraphGlyphsMax();
        const scratch = longest * (2 + @sizeOf(lines.Span) + @sizeOf(inline_.Info) + 1 + @sizeOf(text.unibreak.LineBreak) + @sizeOf(text.itemize.Word) + @sizeOf(lines.Piece) + @sizeOf(lines.Run)) +
            paragraph_glyphs * (@sizeOf(i64) + @sizeOf(bool) + @sizeOf(lines.Glyph) + @sizeOf(lines.Run) + @sizeOf(lines.Line)) +
            limits.shape_glyphs_max * @sizeOf(text.hb.Glyph);
        const per_block = @as(usize, @intCast(sizes.bytes)) + @as(usize, sizes.texts) * @sizeOf(Text) + @as(usize, sizes.blocks) * @sizeOf(Laid) + sizes.boxesMax() * @sizeOf(Box) + @as(usize, sizes.clips) * @sizeOf(Clip) +
            @as(usize, @max(sizes.diagrams, 1)) * @sizeOf(Diagram) +
            @as(usize, sizes.columns) * (4 * @sizeOf(i32) + @sizeOf(Counts)) + @sizeOf(Counts) +
            @as(usize, sizes.texts) * @sizeOf(Text);
        const output = sizes.glyphsMax() * (@sizeOf(lines.Glyph) + @sizeOf(lines.Line)) + sizes.runsMax() * @sizeOf(lines.Run) +
            sizes.rectsMax() * @sizeOf(Rect) + sizes.fragmentsMax() * @sizeOf(Fragment) +
            @as(usize, sizes.math_items) * @sizeOf(math_engine.Item) +
            @as(usize, sizes.math_boxes) * @sizeOf(math_engine.Result) +
            @as(usize, sizes.math_boxes) * (@sizeOf(Document.MathError) + @sizeOf(inline_.MathErrorRange)) +
            @as(usize, limits.math_nodes_max) * @sizeOf(math_engine.parser.Node) +
            @as(usize, limits.math_text_bytes_max);
        // Each array's alignment padding, the diagram workspace (laid out of this same arena,
        // there only when the IR has a `mermaid` fence), and the pages the reservation rounds up to.
        const diagrams: usize = if (sizes.diagrams > 0) limits.diagram_workspace_bytes_max else 0;
        return scratch + per_block + output + diagrams + 64 * 1024;
    }
};
