//! The inline boxes of a laid-out paragraph (DESIGN §6): code backgrounds, link underlines and
//! strikes as rects, task checkboxes, and one fragment per element per line (`sup`, `a`, `del`,
//! `code`, `g-emoji`, `input`), the rects Chrome's `getClientRects` gives for them: for
//! hit-testing (M4's hints) and the layout dump. Pure: reads the paragraph and its spans, writes caller-owned arrays.
//!
//! Geometry, as measured in Chromium (M2 task 5b): a fragment spans its runs with the element's
//! padding at the ends it starts or finishes on the line (`box-decoration-break: slice`), and its
//! font's content area vertically (code: plus its vertical padding; `g-emoji`: its line box).
//! Backgrounds round only the corners at the element's own ends. Decorations cover each run's
//! text (not padding), in the decorating box's metrics (`decoration.zig`); none reach into a
//! `g-emoji` (an inline-block). Backgrounds come before decorations, so lines draw over them.
const std = @import("std");
const md = @import("md");
const text = @import("text");
const style = @import("style");
const document_zig = @import("document.zig");
const inline_ = @import("inline.zig");
const images = @import("images.zig");
const decoration = @import("decoration.zig");

const assert = std.debug.assert;
const lines = text.lines;
const ir = md.ir;
const Paint = style.theme.Paint;
const Rect = document_zig.Rect;

/// Element kinds, in the order Chrome lists nested ones (outer first) for the same start.
/// `svg`: an alert's octicon (document.zig emits it, not `emit`). `image`: M5's replaced box.
pub const Kind = enum(u8) { sup, sub, link, strike, code, kbd, g_emoji, checkbox, svg, image };

/// One element's box on one line, relative to its top-level block.
pub const Fragment = struct {
    kind: Kind,
    /// The span the element starts in (its document order).
    element: u32,
    /// `sup`, `a`: the link key its spans share (`inline_.Info.link`: an IR link, a footnote
    /// reference or a back-link): what a hint on it activates (M4 task 3). Else `ir.none`.
    key: u32 = ir.none,
    /// An image's index in `ir.Doc.images` (its size-table index), else `ir.none`. The renderer
    /// maps it to a texture slot (M5 task 1c).
    image: u32 = ir.none,
    /// For an image with a reserved box: the byte offset in its paragraph's text of its U+FFFC
    /// atomic placeholder, so `y` can copy the alt text in its place (`ir.none` for the fallback
    /// whose span is the alt text itself).
    placeholder_byte: u32 = ir.none,
    x_64: i32,
    y_64: i32,
    width_64: i32,
    height_64: i32,
    /// The scroll container clipping this box (`Document.clips`), or `ir.none` (an image inside a
    /// table). Set by the table/code clipping passes in `document.zig`.
    clip: u32 = ir.none,
};

/// The paragraph's text style, as the decorating boxes and backgrounds need it.
pub const Context = struct {
    spans: []const lines.Span,
    infos: []const inline_.Info,
    strut: lines.Strut,
    /// The block's font size (the `a` and `del` around its text; their ascent is the strut's).
    size_64: u32,
    scale: f32,
    /// The block's text paint: a strike's colour.
    paint: Paint,
    code_radius_64: i32,
};

/// Where `emit` writes: the document's arrays from their current counts. Inline rects have their
/// own budget, so they never take the room the block rects were promised.
pub const Out = struct {
    rects: []Rect,
    rect_count: *u32,
    inline_rects: *u32,
    inline_rects_max: u32,
    fragments: []Fragment,
    fragment_count: *u32,
};

pub const Error = error{TooManyGlyphs};

/// Emits the boxes of `paragraph`, whose top-left sits at (x_64, y_64) in its top-level block.
pub fn emit(ctx: Context, paragraph: lines.Paragraph, x_64: i32, y_64: i32, out: Out) Error!void {
    assert(ctx.spans.len == ctx.infos.len);
    const fragment_start = out.fragment_count.*;
    var starts: ElementStarts = .{};
    for (paragraph.lines) |line| {
        const runs = paragraph.runs[line.run_start..line.run_end];
        const baseline_64 = y_64 + line.baseline_64;
        inline for (comptime std.enums.values(Kind)) |kind| {
            var first: usize = 0;
            while (first < runs.len) {
                if (!has(ctx, kind, runs[first])) {
                    first += 1;
                    continue;
                }
                var last = first;
                while (last + 1 < runs.len and sameElement(ctx, kind, runs[last], runs[last + 1])) last += 1;
                try fragment(ctx, kind, runs[first], runs[last], x_64, baseline_64, out, &starts);
                first = last + 1;
            }
        }
        var previous: ?u32 = null;
        for (runs) |run| {
            const info = ctx.infos[run.span];
            if (run.width_64 == 0 or info.g_emoji) continue;
            const at: Placement = .{ .x_64 = x_64, .y_64 = y_64, .baseline_64 = baseline_64 };
            if (info.link != ir.none) previous = try decorate(ctx, .link, run, at, previous, out);
            if (info.code_line != null) previous = try decorate(ctx, .code, run, at, previous, out);
            if (info.strike) previous = try decorate(ctx, .del, run, at, previous, out);
        }
    }
    // Chrome's order: elements in document order (outer first), each one's fragments line by line.
    std.mem.sortUnstable(Fragment, out.fragments[fragment_start..out.fragment_count.*], {}, before);
}

fn before(_: void, a: Fragment, b: Fragment) bool {
    if (a.element != b.element) return a.element < b.element;
    if (a.kind != b.kind) return @backingInt(a.kind) < @backingInt(b.kind);
    if (a.y_64 != b.y_64) return a.y_64 < b.y_64;
    return a.x_64 < b.x_64;
}

fn has(ctx: Context, kind: Kind, run: lines.Run) bool {
    const info = ctx.infos[run.span];
    return switch (kind) {
        .sup => info.sup,
        .sub => info.sub,
        // An image's enclosing link is its own box: one target, not a zero-width `a` fragment too.
        .link => info.link != ir.none and info.image == null,
        .strike => info.strike,
        .code => info.code,
        .kbd => info.kbd,
        .g_emoji => info.g_emoji,
        .checkbox => info.checkbox != null,
        .svg => false, // an alert's icon: document.zig's, never a run's
        .image => info.image != null,
    };
}

/// Whether two runs, next to each other on a line, belong to the same element of `kind`.
fn sameElement(ctx: Context, kind: Kind, a: lines.Run, b: lines.Run) bool {
    const a_info = ctx.infos[a.span];
    const b_info = ctx.infos[b.span];
    return switch (kind) {
        .code, .kbd, .g_emoji, .checkbox, .image => a.span == b.span,
        // A footnote reference is three spans (`[`, label, `]`) with one key; a plain HTML
        // `sup`/`sub` has no key, so adjacent spans of the same element merge.
        .sup => if (a_info.link != ir.none or b_info.link != ir.none) a_info.link == b_info.link else a_info.sup and b_info.sup,
        .sub => a_info.sub and b_info.sub,
        .link => a_info.link != ir.none and a_info.link == b_info.link,
        .strike => a_info.strike and b_info.strike,
        .svg => unreachable, // `has` is false for it
    };
}

/// The last answer of `elementStart` per kind. `emit` asks in increasing span order (line by
/// line, left to right), so each walk back stops at the previous query: linear per paragraph.
/// Without it, one link over 150 000 spans laid out in 5.1 s, quadratic (M2 review).
const ElementStarts = struct {
    span: [std.enums.values(Kind).len]u32 = @splat(ir.none),
    start: [std.enums.values(Kind).len]u32 = @splat(ir.none),
};

/// The span where the element of `kind` around span `index` starts.
fn elementStart(ctx: Context, kind: Kind, index: u32, starts: *ElementStarts) u32 {
    const k = @backingInt(kind);
    const known = starts.span[k];
    var start = index;
    const result = switch (kind) {
        .code, .kbd, .g_emoji, .checkbox, .image => index,
        .svg => unreachable,
        // A footnote reference's `sup` holds its `a`; a back-link's `a` holds its `sup` (`↩²`).
        .sup => while (start > 0 and ctx.infos[start - 1].sup and ctx.infos[start - 1].link == ctx.infos[index].link) {
            if (start == known) break starts.start[k];
            start -= 1;
        } else start,
        .sub => while (start > 0 and ctx.infos[start - 1].sub) {
            if (start == known) break starts.start[k];
            start -= 1;
        } else start,
        .link => while (start > 0 and ctx.infos[start - 1].link == ctx.infos[index].link) {
            if (start == known) break starts.start[k];
            start -= 1;
        } else start,
        .strike => while (start > 0 and ctx.infos[start - 1].strike) {
            if (start == known) break starts.start[k];
            start -= 1;
        } else start,
    };
    assert(result <= index);
    starts.span[k] = index;
    starts.start[k] = result;
    return result;
}

/// The fragment of the element of `kind` made of the runs `first`..`last` of one line, and the
/// background of a code fragment.
fn fragment(ctx: Context, kind: Kind, first: lines.Run, last: lines.Run, x_64: i32, baseline_64: i32, out: Out, starts: *ElementStarts) Error!void {
    const span = ctx.spans[first.span];
    const info = ctx.infos[first.span];
    if (kind == .checkbox) return checkbox(span, info.checkbox.?, first, x_64, baseline_64, out);
    if (kind == .image) return image(ctx, info.image.?, first, last, x_64, baseline_64, out);
    const left_64 = x_64 + first.x_64 - first.inset_start_64;
    const right_64 = x_64 + last.x_64 + last.width_64 + last.inset_end_64;
    assert(right_64 >= left_64);
    const vertical: struct { top_64: i32, height_64: i32 } = switch (kind) {
        .code => blk: {
            const area = span.box.?.area;
            const padding_64 = info.code_padding_y_64;
            break :blk .{ .top_64 = baseline_64 + span.shift_64 - area.ascent_64 - padding_64, .height_64 = area.ascent_64 + area.descent_64 + 2 * padding_64 };
        },
        .g_emoji => .{ .top_64 = baseline_64 + span.shift_64 - span.box.?.baseline_64, .height_64 = span.box.?.line_height_64 },
        // A footnote reference's `a` is inside its `sup`: the sup's font, raised with it.
        .sup, .sub, .link => if (info.sup or info.sub)
            .{ .top_64 = baseline_64 + span.offset_64 - span.box.?.area.ascent_64, .height_64 = areaHeight(span.box.?.area) }
        else
            .{ .top_64 = baseline_64 - ctx.strut.area.ascent_64, .height_64 = areaHeight(ctx.strut.area) },
        .kbd => .{ .top_64 = baseline_64 + span.shift_64 - span.box.?.baseline_64, .height_64 = span.box.?.line_height_64 },
        .strike => .{ .top_64 = baseline_64 - ctx.strut.area.ascent_64, .height_64 = areaHeight(ctx.strut.area) },
        .checkbox, .svg, .image => unreachable,
    };
    if (out.fragment_count.* == out.fragments.len) return error.TooManyGlyphs;
    out.fragments[out.fragment_count.*] = .{
        .kind = kind,
        .element = elementStart(ctx, kind, first.span, starts),
        .key = if (kind == .sup or kind == .link) info.link else ir.none,
        .x_64 = left_64,
        .y_64 = vertical.top_64,
        .width_64 = right_64 - left_64,
        .height_64 = vertical.height_64,
    };
    out.fragment_count.* += 1;
    if (kind == .kbd) {
        const radius_64 = scalePx(ctx.scale, style.metrics.kbd.radius_px);
        const border_64 = scaleBorder(ctx.scale, style.metrics.kbd.border_px);
        _ = try push(out, .{
            .x_64 = left_64,
            .y_64 = vertical.top_64,
            .width_64 = right_64 - left_64,
            .height_64 = vertical.height_64,
            .fill = .bg_muted,
            .radius_64 = radius_64,
            .border_64 = border_64,
            .border_paint = .border_neutral_muted,
        });
        // `box-shadow: inset 0 -1px 0`: one device px just above the bottom border, inside.
        const shadow_64 = scalePx(ctx.scale, style.metrics.kbd.shadow_px);
        _ = try push(out, .{
            .x_64 = left_64 + border_64,
            .y_64 = vertical.top_64 + vertical.height_64 - border_64 - shadow_64,
            .width_64 = @max(right_64 - left_64 - 2 * border_64, 1),
            .height_64 = shadow_64,
            .fill = .border_neutral_muted,
        });
        return;
    }
    if (kind != .code) return;
    // Rounded only where the element itself starts or ends (a wrapped code span is sliced).
    _ = try push(out, .{
        .x_64 = left_64,
        .y_64 = vertical.top_64,
        .width_64 = right_64 - left_64,
        .height_64 = vertical.height_64,
        .fill = .bg_neutral_muted,
        .radius_64 = ctx.code_radius_64,
        .corners = .{
            .top_left = first.inset_start_64 > 0,
            .bottom_left = first.inset_start_64 > 0,
            .top_right = last.inset_end_64 > 0,
            .bottom_right = last.inset_end_64 > 0,
        },
    });
}

/// A task checkbox: its border box (the margin box's top, `margin_left` in from the run's pen) as
/// the `input` fragment, and the rect `render` paints the native control in.
fn checkbox(span: lines.Span, box: inline_.Info.Checkbox, run: lines.Run, x_64: i32, baseline_64: i32, out: Out) Error!void {
    const left_64 = x_64 + run.x_64 + box.margin_left_64;
    const top_64 = baseline_64 + span.shift_64 - span.box.?.baseline_64;
    if (out.fragment_count.* == out.fragments.len) return error.TooManyGlyphs;
    out.fragments[out.fragment_count.*] = .{ .kind = .checkbox, .element = run.span, .x_64 = left_64, .y_64 = top_64, .width_64 = box.size_64, .height_64 = box.size_64 };
    out.fragment_count.* += 1;
    _ = try push(out, .{
        .x_64 = left_64,
        .y_64 = top_64,
        .width_64 = box.size_64,
        .height_64 = box.size_64,
        .fill = if (box.checked) .control_accent else .control_fill,
        .shape = if (box.checked) .checkbox_checked else .checkbox_unchecked,
    });
}

fn areaHeight(area: lines.ContentArea) i32 {
    return area.ascent_64 + area.descent_64;
}

/// An image's placeholder (M5 task 1b; §17 `image_placeholder`, `image_broken`): its reserved box
/// and the bordered `img` fragment. With no resolved box (the alt text is the run), the box hugs
/// the run's text plus padding. The broken border is `border_danger_emphasis`.
fn image(ctx: Context, img: inline_.Info.Image, first: lines.Run, last: lines.Run, x_64: i32, baseline_64: i32, out: Out) Error!void {
    const padding_64 = scalePx(ctx.scale, style.metrics.image_placeholder.padding_px);
    const border_64 = scaleBorder(ctx.scale, style.metrics.image_placeholder.border_px);
    const radius_64 = scalePx(ctx.scale, style.metrics.image_placeholder.radius_px);
    var left_64: i32 = undefined;
    var top_64: i32 = undefined;
    var width_64: i32 = undefined;
    var height_64: i32 = undefined;
    if (img.box) |box| {
        left_64 = x_64 + first.x_64;
        top_64 = baseline_64 + ctx.spans[first.span].shift_64 - box.height_64;
        width_64 = box.width_64;
        height_64 = box.height_64;
    } else {
        // The fallback (no label scratch): the image's span is its alt text.
        left_64 = x_64 + first.x_64 - padding_64;
        const right_64 = x_64 + last.x_64 + last.width_64 + padding_64;
        top_64 = baseline_64 - ctx.strut.area.ascent_64 - padding_64;
        width_64 = @max(right_64 - left_64, 1);
        height_64 = areaHeight(ctx.strut.area) + 2 * padding_64;
    }
    if (out.fragment_count.* == out.fragments.len) return error.TooManyGlyphs;
    // An image inside a link is that link's target (its box is the `a`'s client rect); a
    // standalone one targets its own source.
    const link = ctx.infos[first.span].link;
    out.fragments[out.fragment_count.*] = .{
        .kind = .image,
        .element = first.span,
        .key = if (link != ir.none) link else inline_.Info.image_key_bit | img.index,
        .image = img.index,
        .placeholder_byte = if (img.box != null)
            (if (first.span == 0) 0 else ctx.spans[first.span - 1].end)
        else
            ir.none,
        .x_64 = left_64,
        .y_64 = top_64,
        .width_64 = width_64,
        .height_64 = height_64,
    };
    out.fragment_count.* += 1;
    // A texture is ready: the renderer draws the image over the box, no placeholder underneath.
    if (img.drawable) return;
    _ = try push(out, .{
        .x_64 = left_64,
        .y_64 = top_64,
        .width_64 = width_64,
        .height_64 = height_64,
        .fill = .bg_muted,
        .radius_64 = radius_64,
        .border_64 = border_64,
        .border_paint = if (images.broken(img.status)) .border_danger_emphasis else .border_default,
    });
}

/// A CSS length in physical 1/64 px at `scale`, truncated as `units.length` does.
fn scalePx(scale: f32, css_px: f32) i32 {
    return @intFromFloat(@floor(css_px * scale * 64));
}

/// A border width: whole device pixels, at least one for a non-zero width (`units.border`).
fn scaleBorder(scale: f32, css_px: f32) i32 {
    if (css_px == 0) return 0;
    const device_px = @max(@floor(css_px * scale), 1);
    return @as(i32, @intFromFloat(device_px)) * 64;
}

/// The decorating box a line belongs to: a link's `a` (underline), a `del` (line-through), or
/// inline code that inherits its parent's line (`Info.code_line`).
const Decorator = enum { link, del, code };

/// Where a line's run sits: the paragraph's top-left in its top-level block and the line's
/// baseline (from the block's top).
const Placement = struct { x_64: i32, y_64: i32, baseline_64: i32 };

/// The line `decorator` paints on one run's text (`decoration.zig`). It extends the previous
/// decoration rect when that one ends where this starts at the same height (a link across spans).
fn decorate(ctx: Context, decorator: Decorator, run: lines.Run, at: Placement, previous: ?u32, out: Out) Error!u32 {
    const span = ctx.spans[run.span];
    const info = ctx.infos[run.span];
    const kind: decoration.Kind = switch (decorator) {
        .link => .underline,
        .del => .line_through,
        .code => info.code_line.?,
    };
    // The decorating box's font: the block's for `a` and `del`, except a footnote reference's
    // `a`, inside its `sup` (the sup's size, moved with it); the code's own for code.
    const sup = decorator == .link and info.sup;
    const own = decorator == .code or sup;
    const size_64 = if (own) span.size_64 else ctx.size_64;
    const area = if (own) span.box.?.area else ctx.strut.area;
    var rect: Rect = .{
        .x_64 = at.x_64 + run.x_64,
        .y_64 = undefined,
        .width_64 = run.width_64,
        .height_64 = undefined,
        .fill = switch (decorator) {
            .link => .fg_accent,
            .del => if (info.strike_in_link) .fg_accent else ctx.paint,
            .code => @fromBackingInt(@intCast(span.tag)), // the code's colour (a link's, inside one)
        },
    };
    switch (kind) {
        .underline => {
            // From the decorating box's baseline: the line's, or the code's or sup's own.
            const geometry = decoration.underline(size_64, ctx.scale);
            const baseline_64 = at.baseline_64 + (if (own) span.shift_64 + span.offset_64 else 0);
            rect.y_64 = baseline_64 + geometry.offset_64;
            rect.height_64 = geometry.rows * 64;
        },
        .line_through => {
            // From the run's own text's line-over, which moves with its paint box (ADR-034).
            const geometry = decoration.lineThrough(size_64, area.ascent_64);
            const text_area = if (span.box) |box| box.area else ctx.strut.area;
            const line_over_64 = at.baseline_64 + span.shift_64 + span.offset_64 - text_area.ascent_64;
            rect.y_64 = line_over_64 + geometry.offset_64;
            rect.height_64 = geometry.rows * 64;
            rect.snap_top_64 = at.y_64 + run.snap_top_64;
        },
    }
    if (previous) |index| {
        const last = &out.rects[index];
        if (last.y_64 == rect.y_64 and last.height_64 == rect.height_64 and last.fill == rect.fill and
            last.snap_top_64 == rect.snap_top_64 and last.x_64 + last.width_64 == rect.x_64)
        {
            last.width_64 += rect.width_64;
            return index;
        }
    }
    return push(out, rect);
}

fn push(out: Out, rect: Rect) Error!u32 {
    if (out.inline_rects.* == out.inline_rects_max) return error.TooManyGlyphs;
    assert(out.rect_count.* < out.rects.len); // The budget is part of `rects`' length.
    out.rects[out.rect_count.*] = rect;
    out.rect_count.* += 1;
    out.inline_rects.* += 1;
    return out.rect_count.* - 1;
}
