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
//! Task 5a lays out paragraphs, headings, hr and blockquotes exactly; lists, code blocks, alerts,
//! tables, footnotes and HTML blocks get plain stand-ins (their text, stacked, roughly boxed) until
//! tasks 5b–5e and M5.
//!
//! Memory: one `BoundedArena` per document, reserved by `init` from the IR (every array's bound is
//! computed there) and committed on touch. `layout` reuses the arrays: nothing allocates after
//! `init`. Fault model: a document taller than `limits.layout_height_px_max` stops at the top-level
//! block that would pass it (`error.DocumentTooTall`); the blocks before it stay laid out
//! (`laid_count`). Containers deeper than `limits.layout_nesting_max` are laid out flat.
const std = @import("std");
const limits = @import("limits");
const core = @import("core");
const md = @import("md");
const text = @import("text");
const fonts = @import("fonts");
const style = @import("style");
const units_zig = @import("units.zig");
const inline_ = @import("inline.zig");
const fragments = @import("fragments.zig");

const assert = std.debug.assert;
const lines = text.lines;
const ir = md.ir;
const metrics = style.metrics;
const Paint = style.theme.Paint;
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
};

/// A filled rectangle (backgrounds, borders, rules, decoration lines), relative to its top-level
/// block. Drawn with its edges rounded to pixels, as Chrome snaps boxes when painting.
pub const Rect = struct {
    x_64: i32,
    y_64: i32,
    width_64: i32,
    height_64: i32,
    fill: Paint,
    radius_64: i32 = 0,
    /// Which corners `radius_64` rounds (a wrapped code span's fragments are square inside).
    corners: Corners = .{},
};

pub const Corners = packed struct(u4) {
    top_left: bool = true,
    top_right: bool = true,
    bottom_right: bool = true,
    bottom_left: bool = true,
};

pub const Fragment = fragments.Fragment;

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
};

/// A top-level block: where it sits in the document and its slices of the fragment arrays.
pub const Laid = struct {
    block: u32,
    /// Its border box's top, from the top of the document's content box.
    top_64: i32,
    height_64: i32,
    box_start: u32,
    box_end: u32,
    rect_start: u32,
    rect_end: u32,
    text_start: u32,
    text_end: u32,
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

pub const Document = struct {
    arena: core.BoundedArena,
    inline_scratch: inline_.Scratch,
    lines_scratch: lines.Buffers,
    boxes: []Box,
    rects: []Rect,
    texts: []Text,
    glyphs: []lines.Glyph,
    runs: []lines.Run,
    lines: []lines.Line,
    fragments: []Fragment,
    laid: []Laid,
    /// The share of `rects` inline boxes may take (`Sizes.rectsMax`).
    inline_rects_max: u32,
    counts: Counts = .{},
    /// Top-level blocks laid out by the last `layout`, from the first: all of them unless it failed.
    laid_count: u32 = 0,
    /// Of the laid-out blocks, from the first's top to the last's bottom.
    height_64: i32 = 0,

    const Counts = struct {
        boxes: u32 = 0,
        rects: u32 = 0,
        texts: u32 = 0,
        glyphs: u32 = 0,
        runs: u32 = 0,
        lines: u32 = 0,
        fragments: u32 = 0,
        /// Rects `fragments.emit` pushed (code backgrounds, decorations).
        inline_rects: u32 = 0,
    };

    pub const InitError = core.BoundedArena.InitError || error{ArenaCapacity};
    pub const LayoutError = error{ ShapeFailed, TooManyGlyphs, DocumentTooTall };

    /// Reserves everything `layout` will need for `doc` (later layouts must pass the same IR).
    pub fn init(doc: *const ir.Doc) InitError!Document {
        const sizes: Sizes = .of(doc);
        var arena: core.BoundedArena = try .init(sizes.reserveBytes());
        errdefer arena.deinit();
        const allocator = arena.allocator();
        var document: Document = .{
            .arena = undefined,
            .inline_scratch = .{
                .text = allocator.alloc(u8, sizes.longest) catch return error.ArenaCapacity,
                .spans = allocator.alloc(lines.Span, sizes.longest) catch return error.ArenaCapacity,
                .infos = allocator.alloc(inline_.Info, sizes.longest) catch return error.ArenaCapacity,
            },
            .lines_scratch = lines.Buffers.init(allocator, sizes.longest, sizes.paragraphGlyphsMax()) catch return error.ArenaCapacity,
            .boxes = allocator.alloc(Box, sizes.blocks) catch return error.ArenaCapacity,
            .rects = allocator.alloc(Rect, sizes.rectsMax()) catch return error.ArenaCapacity,
            .texts = allocator.alloc(Text, sizes.blocks) catch return error.ArenaCapacity,
            .glyphs = allocator.alloc(lines.Glyph, sizes.glyphsMax()) catch return error.ArenaCapacity,
            .runs = allocator.alloc(lines.Run, sizes.runsMax()) catch return error.ArenaCapacity,
            .lines = allocator.alloc(lines.Line, sizes.glyphsMax()) catch return error.ArenaCapacity,
            .fragments = allocator.alloc(Fragment, sizes.fragmentsMax()) catch return error.ArenaCapacity,
            .inline_rects_max = @intCast(3 * sizes.decoratedRunsMax()),
            .laid = allocator.alloc(Laid, sizes.blocks) catch return error.ArenaCapacity,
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

    /// Lays `doc` out at `width_64` (the content box, physical 1/64 px), stacking the top-level
    /// blocks from y = 0, up to `limits.layout_height_px_max`.
    pub fn layout(document: *Document, doc: *const ir.Doc, pipeline: lines.Pipeline, width_64: i32, scale: f32) LayoutError!void {
        return document.layoutUpTo(doc, pipeline, width_64, scale, limits.layout_height_px_max);
    }

    /// `layout` with another height limit (tests).
    pub fn layoutUpTo(document: *Document, doc: *const ir.Doc, pipeline: lines.Pipeline, width_64: i32, scale: f32, height_px_max: u32) LayoutError!void {
        assert(width_64 > 0 and height_px_max <= limits.layout_height_px_max);
        document.counts = .{};
        document.laid_count = 0;
        document.height_64 = 0;
        if (doc.blocks.len == 0) return;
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
            const height_64 = try ctx.layoutBox(child, 0, 0, width_64, root.inherited, 0);
            if (top_64 + height_64 > ctx.height_max_64) {
                document.counts = mark;
                return error.DocumentTooTall;
            }
            document.laid[document.laid_count] = .{
                .block = child,
                .top_64 = @intCast(top_64),
                .height_64 = height_64,
                .box_start = mark.boxes,
                .box_end = document.counts.boxes,
                .rect_start = mark.rects,
                .rect_end = document.counts.rects,
                .text_start = mark.texts,
                .text_end = document.counts.texts,
            };
            document.laid_count += 1;
            cursor_64 = top_64 + height_64;
            document.height_64 = @intCast(cursor_64);
            previous_bottom_64 = edges.bottom_64;
        }
        const end_64 = cursor_64 + (previous_bottom_64 orelse 0);
        if (end_64 > ctx.height_max_64) return error.DocumentTooTall;
        document.height_64 = @intCast(end_64);
        assert(document.laid_count == topLevelCount(doc));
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

const Context = struct {
    document: *Document,
    doc: *const ir.Doc,
    pipeline: lines.Pipeline,
    units: Units,
    positioning: lines.Positioning,
    height_max_64: i64,

    /// Lays out block `index` with its border box's top-left at (x, y), `width_64` wide; returns
    /// its border-box height. `depth` is its level below the top-level block.
    fn layoutBox(ctx: *Context, index: u32, x_64: i32, y_64: i64, width_64: i32, inherited: Inherited, depth: u16) Document.LayoutError!i32 {
        const document = ctx.document;
        const doc = ctx.doc;
        const block = doc.blocks.get(index);
        const s = ctx.boxStyle(index, inherited);
        const box_slot = document.counts.boxes;
        document.counts.boxes += 1;
        // The background goes first, so it paints under the children; its height comes after them.
        const background_slot: ?u32 = if (s.background != null) ctx.pushRect(.{ .x_64 = 0, .y_64 = 0, .width_64 = 0, .height_64 = 0, .fill = .bg_default }) else null;
        const content_x_64 = x_64 + s.border_left_64 + s.padding_left_64;
        const content_width_64 = @max(width_64 - s.border_left_64 - s.padding_left_64 - s.padding_right_64, 64);
        const content_y_64 = y_64 + s.padding_top_64;
        if (content_y_64 > ctx.height_max_64) return error.DocumentTooTall;
        var content_64: i64 = 0;
        const text_before = document.counts.texts;
        if (s.content) |content| {
            content_64 = try ctx.layoutInline(block, content_x_64, @intCast(content_y_64), content_width_64, content);
        } else if (s.fixed_height_64) |fixed_64| {
            content_64 = fixed_64;
            _ = ctx.pushRect(.{ .x_64 = content_x_64, .y_64 = @intCast(content_y_64), .width_64 = content_width_64, .height_64 = fixed_64, .fill = s.fixed_fill });
        } else if (depth + 1 >= limits.layout_nesting_max) {
            content_64 = try ctx.layoutFlat(index, content_x_64, content_y_64, content_width_64, s.inherited, depth);
        } else {
            content_64 = try ctx.layoutFlow(index, content_x_64, content_y_64, content_width_64, s, depth);
        }
        const height: i64 = s.padding_top_64 + content_64 + s.padding_bottom_64 + s.border_bottom_64;
        if (y_64 + height > ctx.height_max_64) return error.DocumentTooTall;
        const height_64: i32 = @intCast(height);
        const y: i32 = @intCast(y_64);
        if (background_slot) |slot| document.rects[slot] = .{ .x_64 = x_64, .y_64 = y, .width_64 = width_64, .height_64 = height_64, .fill = s.background.?, .radius_64 = s.radius_64 };
        if (s.border_left_64 > 0) _ = ctx.pushRect(.{ .x_64 = x_64, .y_64 = y, .width_64 = s.border_left_64, .height_64 = height_64, .fill = s.border_paint });
        if (s.border_bottom_64 > 0) _ = ctx.pushRect(.{ .x_64 = x_64, .y_64 = y + height_64 - s.border_bottom_64, .width_64 = width_64, .height_64 = s.border_bottom_64, .fill = s.border_paint });
        const own_text = s.content != null and document.counts.texts > text_before;
        document.boxes[box_slot] = .{ .block = index, .depth = depth, .x_64 = x_64, .y_64 = y, .width_64 = width_64, .height_64 = height_64, .text = if (own_text) text_before else ir.none };
        return height_64;
    }

    /// Stacks the children of `parent` from `y_64`; returns their height, including the first
    /// child's top and the last child's bottom margin unless they collapse through the parent.
    fn layoutFlow(ctx: *Context, parent: u32, x_64: i32, y_64: i64, width_64: i32, s: BoxStyle, depth: u16) Document.LayoutError!i64 {
        const doc = ctx.doc;
        const through_top = s.padding_top_64 == 0;
        const through_bottom = s.padding_bottom_64 == 0 and s.border_bottom_64 == 0;
        var cursor_64 = y_64;
        var previous_bottom_64: ?i32 = null;
        var child = doc.blocks.items(.first_child)[parent];
        while (child != ir.none) : (child = doc.blocks.items(.next_sibling)[child]) {
            if (skipped(doc, child)) continue;
            const edges = ctx.edgeMargins(child, s, previous_bottom_64 == null, depth + 1);
            const gap_64: i64 = if (previous_bottom_64) |bottom| @max(bottom, edges.top_64) else if (through_top) 0 else edges.top_64;
            const height_64 = try ctx.layoutBox(child, x_64, cursor_64 + gap_64, width_64, s.inherited, depth + 1);
            cursor_64 += gap_64 + height_64;
            if (cursor_64 > ctx.height_max_64) return error.DocumentTooTall;
            previous_bottom_64 = edges.bottom_64;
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
            const height_64 = try ctx.layoutInline(block, x_64, top_64, width_64, s);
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
            .bottom_64 = ctx.edgeMargin(index, parent, lastShown(ctx.doc, index), depth, .bottom),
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
            const s = ctx.boxStyle(block, container.inherited);
            var own_64 = if (edge == .top) s.margin_top_64 else s.margin_bottom_64;
            if (container.zero_child_edges and at) own_64 = 0;
            margin_64 = @max(margin_64, own_64);
            const flow = s.content == null and s.fixed_height_64 == null;
            if (!flow or level + 1 >= limits.layout_nesting_max) return margin_64;
            const separated = switch (edge) {
                .top => s.padding_top_64 != 0,
                .bottom => s.padding_bottom_64 != 0 or s.border_bottom_64 != 0,
            };
            if (separated) return margin_64;
            const child = switch (edge) {
                .top => firstShown(doc, block),
                .bottom => lastChild(doc, block),
            };
            if (child == ir.none) return margin_64;
            container = s;
            block = child;
            at = true;
            level += 1;
        }
    }

    /// Lays out a leaf block's text at (x, y), with its inline boxes; returns its height (0
    /// without text).
    fn layoutInline(ctx: *Context, block: ir.Block, x_64: i32, y_64: i32, width_64: i32, s: inline_.Style) Document.LayoutError!i32 {
        const document = ctx.document;
        const fonts_in: inline_.Fonts = .{ .faces = ctx.pipeline.faces, .positioning = ctx.positioning };
        const assembled = inline_.assemble(ctx.doc, block, s, ctx.units, fonts_in, document.inline_scratch);
        if (assembled.text.len == 0) return 0;
        const strut = inline_.strut(ctx.pipeline.faces, s, ctx.units, ctx.positioning);
        const laid_out = lines.layout(ctx.pipeline, &document.lines_scratch, assembled.text, assembled.spans, width_64, strut, ctx.positioning) catch |err| switch (err) {
            error.ParagraphTooTall => return error.DocumentTooTall,
            error.ShapeFailed, error.TooManyGlyphs => |other| return other,
        };
        const counts = &document.counts;
        if (counts.glyphs + laid_out.glyphs.len > document.glyphs.len) return error.TooManyGlyphs;
        assert(counts.runs + laid_out.runs.len <= document.runs.len and counts.lines + laid_out.lines.len <= document.lines.len);
        var t: Text = .{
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
        };
        // Runs and lines index the paragraph's own glyphs and runs, so plain copies stay valid.
        @memcpy(document.glyphs[t.glyph_start..t.glyph_end], laid_out.glyphs);
        @memcpy(document.runs[t.run_start..t.run_end], laid_out.runs);
        @memcpy(document.lines[t.line_start..t.line_end], laid_out.lines);
        counts.glyphs = t.glyph_end;
        counts.runs = t.run_end;
        counts.lines = t.line_end;
        try fragments.emit(ctx.fragmentContext(assembled, strut, s), laid_out, x_64, y_64, .{
            .rects = document.rects,
            .rect_count = &counts.rects,
            .inline_rects = &counts.inline_rects,
            .inline_rects_max = document.inline_rects_max,
            .fragments = document.fragments,
            .fragment_count = &counts.fragments,
        });
        t.fragment_end = counts.fragments;
        document.texts[counts.texts] = t;
        counts.texts += 1;
        return laid_out.height_64;
    }

    fn fragmentContext(ctx: *const Context, assembled: inline_.Assembled, strut: lines.Strut, s: inline_.Style) fragments.Context {
        const font = ctx.pipeline.faces.font(fonts.FontSet.primaryId(s.family, if (s.bold) .bold else .regular));
        const extents = font.extents();
        return .{
            .spans = assembled.spans,
            .infos = assembled.infos,
            .strut = strut,
            .size_64 = ctx.units.fontSize(s.font_css_px),
            .ascent_em = @as(f32, @floatFromInt(extents.ascender)) / @as(f32, @floatFromInt(font.upem)),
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
            .paragraph, .html, .cell => .{ .margin_bottom_64 = if (block.kind == .cell) 0 else paragraph_margin_64, .inherited = inherited, .content = body_text },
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
            .quote => .{
                .margin_bottom_64 = paragraph_margin_64,
                .padding_left_64 = u.em(metrics.blockquote.padding_x_em, font),
                .padding_right_64 = u.em(metrics.blockquote.padding_x_em, font),
                .border_left_64 = u.border(metrics.blockquote.border_left_em * font),
                .zero_child_edges = true,
                .inherited = .{ .paint = .fg_muted, .font_css_px = font, .line_height = inherited.line_height },
            },
            // Task 5d stand-in: the alert's coloured rule and padding, no title row yet.
            .alert => .{
                .margin_bottom_64 = paragraph_margin_64,
                .padding_top_64 = u.length(metrics.alert.padding_y_px),
                .padding_bottom_64 = u.length(metrics.alert.padding_y_px),
                .padding_left_64 = u.length(metrics.alert.padding_x_px),
                .padding_right_64 = u.length(metrics.alert.padding_x_px),
                .border_left_64 = u.border(metrics.alert.border_left_em * font),
                .border_paint = alertPaint(@enumFromInt(block.attr)),
                .zero_child_edges = true,
                .inherited = inherited,
            },
            // Task 5d stand-in: monospace on the muted background, wrapped.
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
            // Task 5c stand-in: indented, no markers.
            .list => .{ .margin_bottom_64 = paragraph_margin_64, .padding_left_64 = u.em(metrics.list.indent_em, font), .inherited = inherited },
            .item => .{ .margin_top_64 = if (firstShown(doc, block.parent) == index) 0 else u.em(metrics.list.item_gap_em, font), .inherited = inherited },
            // Task 5e stand-in: rows and cells stacked.
            .table => .{ .margin_bottom_64 = paragraph_margin_64, .inherited = inherited },
            .document, .row, .footnote_def, .details, .summary, .math, .diagram, .image_block => .{
                .inherited = inherited,
                .content = if (block.run_len > 0) body_text else null,
            },
        };
    }
};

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

fn firstShown(doc: *const ir.Doc, parent: u32) u32 {
    var child = doc.blocks.items(.first_child)[parent];
    while (child != ir.none and skipped(doc, child)) child = doc.blocks.items(.next_sibling)[child];
    return child;
}

fn lastChild(doc: *const ir.Doc, parent: u32) u32 {
    var child = doc.blocks.items(.first_child)[parent];
    if (child == ir.none) return ir.none;
    while (doc.blocks.items(.next_sibling)[child] != ir.none) child = doc.blocks.items(.next_sibling)[child];
    return if (skipped(doc, child)) ir.none else child;
}

fn lastShown(doc: *const ir.Doc, index: u32) bool {
    return doc.blocks.items(.next_sibling)[index] == ir.none;
}

/// Every bound `init` reserves, from one pass over the IR.
const Sizes = struct {
    blocks: u32,
    /// Bytes of all leaf blocks' assembled text, and of the longest one (≥ 1).
    bytes: u64,
    longest: u32,
    /// Bytes of the runs with inline boxes or decorations (`inline_.decoratedBytesMax`).
    decorated: u64,

    fn of(doc: *const ir.Doc) Sizes {
        var sizes: Sizes = .{ .blocks = @intCast(@max(doc.blocks.len, 1)), .bytes = 0, .longest = 1, .decorated = 0 };
        for (0..doc.blocks.len) |index| {
            const block = doc.blocks.get(index);
            if (block.run_len == 0) continue;
            const bytes = inline_.bytesMax(doc, block);
            sizes.bytes += bytes;
            sizes.longest = @max(sizes.longest, bytes);
            sizes.decorated += inline_.decoratedBytesMax(doc, block);
        }
        return sizes;
    }

    /// Output runs of decorated spans: like `glyphsMax`, ≤ 2 glyphs per byte plus one shaped word
    /// (a run holds ≥ 1 glyph). Past it (glyph-heavy scripts), layout fails with TooManyGlyphs.
    fn decoratedRunsMax(sizes: Sizes) usize {
        if (sizes.decorated == 0) return 0;
        return @intCast(2 * sizes.decorated + limits.shape_glyphs_max);
    }

    /// A decorated run is in at most 3 elements with fragments (`sup > a`; `del`, `a` and
    /// `code` or `g-emoji`).
    fn fragmentsMax(sizes: Sizes) usize {
        return 3 * sizes.decoratedRunsMax();
    }

    /// `lines.Buffers`'s bound for one paragraph: 2 glyphs per byte, as `limits.shape_glyphs_max`
    /// is per shaped word, plus one word's worth.
    fn paragraphGlyphsMax(sizes: Sizes) u32 {
        return 2 * sizes.longest + limits.shape_glyphs_max;
    }

    fn glyphsMax(sizes: Sizes) usize {
        return @intCast(2 * sizes.bytes + limits.shape_glyphs_max);
    }

    /// Runs are pieces (≤ one per byte) cut by lines (≤ one per glyph).
    fn runsMax(sizes: Sizes) usize {
        return @as(usize, @intCast(sizes.bytes)) + sizes.glyphsMax();
    }

    /// A box draws at most a background and two borders, or one fixed fill; a decorated run at
    /// most a code background, an underline and a strike.
    fn rectsMax(sizes: Sizes) usize {
        return 3 * @as(usize, sizes.blocks) + 3 * sizes.decoratedRunsMax();
    }

    fn reserveBytes(sizes: Sizes) usize {
        const longest: usize = sizes.longest;
        const paragraph_glyphs: usize = sizes.paragraphGlyphsMax();
        const scratch = longest * (1 + @sizeOf(lines.Span) + @sizeOf(inline_.Info) + 1 + @sizeOf(text.unibreak.LineBreak) + @sizeOf(text.itemize.Word) + @sizeOf(lines.Piece) + @sizeOf(lines.Run)) +
            paragraph_glyphs * (@sizeOf(i64) + @sizeOf(bool) + @sizeOf(lines.Glyph) + @sizeOf(lines.Run) + @sizeOf(lines.Line)) +
            limits.shape_glyphs_max * @sizeOf(text.hb.Glyph);
        const per_block = @as(usize, sizes.blocks) * (@sizeOf(Box) + @sizeOf(Text) + @sizeOf(Laid));
        const output = sizes.glyphsMax() * (@sizeOf(lines.Glyph) + @sizeOf(lines.Line)) + sizes.runsMax() * @sizeOf(lines.Run) +
            sizes.rectsMax() * @sizeOf(Rect) + sizes.fragmentsMax() * @sizeOf(Fragment);
        // Each array's alignment padding, and the pages the reservation rounds up to.
        return scratch + per_block + output + 64 * 1024;
    }
};
