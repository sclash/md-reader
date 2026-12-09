//! The status line's row (DESIGN §9, §17 `status_line`, M4 task 5a): two texts shaped on one line
//! each, placed in a row at the window's bottom. Pure data plane: the app composes the texts
//! (`app/status.zig`) and decides when to shape them again; `render/status_draw.zig` draws this.
//!
//! Placement, in physical px from the row's top-left: the right text is right-aligned inside the
//! padding and keeps at most half the row (a longer one is clipped at its start, so a long path
//! still shows its file name, Vim's `<` truncation without the `<`). The left text starts at the
//! padding and is clipped `gap` before the right one; with `left_tail` (a line being typed) a text
//! too wide is moved left so its end, where the cursor is, stays in view. The text's line box is
//! centred under the rule and snapped to a whole pixel, so the baseline is crisp.
//!
//! Hot path: none. The app shapes again only when a text, the width or the scale changed (a key
//! typed on the `:` line, a new note, a scroll that changes the percentage): two lines of
//! ≤ `text_bytes_max` bytes through the shape cache, ≈ 5–30 µs. Nothing allocates (`Buffers` are
//! the caller's, sized at startup).
const std = @import("std");
const text = @import("text");
const fonts = @import("fonts");
const style = @import("style");
const inline_ = @import("inline.zig");
const units = @import("units.zig");

const assert = std.debug.assert;
const lines = text.lines;
const status_style = style.status;

/// The longest text either part holds: the left's `:` line or note, the right's path and ruler.
pub const left_bytes_max = 1024;
pub const right_bytes_max = std.fs.max_path_bytes + 64;

pub const Input = struct {
    left: []const u8 = "",
    left_paint: style.theme.Paint = status_style.text,
    /// The left text is a line being typed: if it's too wide, its end stays in view.
    left_tail: bool = false,
    right: []const u8 = "",
};

/// One text of the row: its line, where its left edge goes and the columns it may draw in.
pub const Part = struct {
    paragraph: lines.Paragraph = empty,
    x_64: i32 = 0,
    clip_min_px: i32 = 0,
    clip_max_px: i32 = 0,

    const empty: lines.Paragraph = .{ .glyphs = &.{}, .runs = &.{}, .lines = &.{}, .height_64 = 0 };

    pub fn isEmpty(part: Part) bool {
        return part.paragraph.lines.len == 0;
    }

    fn width64(part: Part) i32 {
        if (part.isEmpty()) return 0;
        const line = part.paragraph.lines[0];
        return line.x_64 + line.width_64;
    }
};

pub const Status = struct {
    width_px: i32,
    /// The row's height, its rule included.
    height_px: i32,
    rule_px: i32,
    /// The text's line box top, from the row's top (whole px, in 1/64).
    text_top_64: i32,
    left: Part,
    right: Part,
};

/// The row's height at `scale` (the app takes it from the window before anything is shaped).
pub fn heightPx(scale: f32) i32 {
    assert(scale > 0);
    return @max(@as(i32, @intFromFloat(@round(status_style.height_css_px * scale))), 1);
}

/// Shapes `input`'s texts in the status font at `scale` and places them in a row `width_px` wide.
/// The parts' paragraphs point into `left_buffers` and `right_buffers` until their next use.
pub fn layoutStatus(pipeline: lines.Pipeline, left_buffers: *lines.Buffers, right_buffers: *lines.Buffers, input: Input, width_px: u32, scale: f32) lines.Error!Status {
    assert(width_px > 0 and scale > 0);
    assert(input.left.len <= left_bytes_max and input.right.len <= right_bytes_max);
    const u: units.Units = .init(scale);
    const positioning: lines.Positioning = .forScale(scale);
    const s: inline_.Style = .{ .font_css_px = status_style.font_css_px, .line_height = 1, .family = .body, .paint = status_style.text };
    const strut = inline_.strut(pipeline.faces, s, u, positioning);
    const size_64 = u.glyphSize(s.font_css_px);

    var left: Part = .{ .paragraph = try shapeLine(pipeline, left_buffers, input.left, .body, input.left_paint, size_64, strut, positioning) };
    var right: Part = .{ .paragraph = try shapeLine(pipeline, right_buffers, input.right, .body, status_style.right_text, size_64, strut, positioning) };

    const width_64: i32 = @intCast(@as(u64, width_px) * 64);
    const padding_64 = u.length(status_style.padding_x_css_px);
    const gap_64 = u.length(status_style.gap_css_px);
    const inner_64 = @max(width_64 - 2 * padding_64, 0);

    // Right: right-aligned, at most half the inner width.
    const right_end_64 = width_64 - padding_64;
    const right_room_64 = @divTrunc(inner_64, 2);
    right.x_64 = right_end_64 - right.width64();
    const right_start_64 = @max(right.x_64, right_end_64 - right_room_64);
    right.clip_min_px = floorPx(right_start_64);
    right.clip_max_px = ceilPx(right_end_64);

    // Left: up to the gap before the right text (or the padding without one).
    const left_end_64 = if (right.isEmpty()) right_end_64 else right_start_64 - gap_64;
    const left_room_64 = @max(left_end_64 - padding_64, 0);
    left.x_64 = padding_64;
    if (input.left_tail and left.width64() > left_room_64) left.x_64 = left_end_64 - left.width64();
    left.clip_min_px = floorPx(padding_64);
    left.clip_max_px = @max(ceilPx(left_end_64), left.clip_min_px);

    const height_px = heightPx(scale);
    const rule_px = @divExact(u.border(status_style.border_css_px), 64);
    const line_64 = if (!left.isEmpty()) left.paragraph.height_64 else right.paragraph.height_64;
    const centred_64 = rule_px * 64 + @divTrunc((height_px - rule_px) * 64 - line_64, 2);
    const status: Status = .{
        .width_px = @intCast(width_px),
        .height_px = height_px,
        .rule_px = rule_px,
        .text_top_64 = @divFloor(centred_64 + 32, 64) * 64,
        .left = left,
        .right = right,
    };
    assert(status.left.clip_min_px <= status.left.clip_max_px and status.right.clip_min_px <= status.right.clip_max_px);
    return status;
}

/// `:ls`'s rows (M4 task 5b, ADR-058): ≤ `limits.docs_max` + 1 rows of a few hundred bytes each.
pub const listing_bytes_max = 24 * 1024;

/// Message rows over the page, above the status line (Vim's message area as it grows for `:ls`):
/// one shaped paragraph, a row per line (its hard breaks), never wrapped. Monospace, as Vim's
/// columns are.
pub const Listing = struct {
    paragraph: lines.Paragraph,
    width_px: i32,
    row_height_px: i32,
    /// A row's text line box top, from the row's top (whole px, in 1/64).
    text_top_64: i32,
    x_64: i32,

    pub fn rows(listing: *const Listing) u32 {
        return @intCast(listing.paragraph.lines.len);
    }

    pub fn heightPx(listing: *const Listing) i32 {
        return @as(i32, @intCast(listing.paragraph.lines.len)) * listing.row_height_px;
    }

    /// From the paragraph's top to line `row`'s: drawing that line alone at a row's top subtracts it.
    pub fn lineOffset64(listing: *const Listing, row: u32) i32 {
        const all = listing.paragraph.lines;
        return all[row].baseline_64 - all[0].baseline_64;
    }
};

/// Shapes `bytes` (rows separated by LF) in the status font at `scale`, a row per line.
pub fn layoutListing(pipeline: lines.Pipeline, buffers: *lines.Buffers, bytes: []const u8, width_px: u32, scale: f32) lines.Error!Listing {
    assert(width_px > 0 and scale > 0);
    assert(bytes.len > 0 and bytes.len <= listing_bytes_max);
    const u: units.Units = .init(scale);
    const positioning: lines.Positioning = .forScale(scale);
    const s: inline_.Style = .{ .font_css_px = status_style.font_css_px, .line_height = 1, .family = .mono, .paint = status_style.text };
    const strut = inline_.strut(pipeline.faces, s, u, positioning);
    const paragraph = try shapeLine(pipeline, buffers, bytes, .mono, status_style.text, u.glyphSize(s.font_css_px), strut, positioning);
    const row_height_px = @max(@as(i32, @intFromFloat(@round(status_style.listing_row_css_px * scale))), 1);
    const line_64 = paragraph.lines[0].height_64;
    const centred_64 = @divTrunc(row_height_px * 64 - line_64, 2);
    return .{
        .paragraph = paragraph,
        .width_px = @intCast(width_px),
        .row_height_px = row_height_px,
        .text_top_64 = @divFloor(centred_64 + 32, 64) * 64,
        .x_64 = u.length(status_style.padding_x_css_px),
    };
}

/// `bytes` on one line (never wrapped), its spaces kept, painted in `paint`.
fn shapeLine(pipeline: lines.Pipeline, buffers: *lines.Buffers, bytes: []const u8, family: fonts.Family, paint: style.theme.Paint, size_64: u32, strut: lines.Strut, positioning: lines.Positioning) lines.Error!lines.Paragraph {
    if (bytes.len == 0) return Part.empty;
    const spans = [1]lines.Span{.{
        .end = @intCast(bytes.len),
        .format = .{ .family = family, .style = .regular },
        .size_64 = size_64,
        .tag = @intFromEnum(paint),
        .preserve_spaces = true,
    }};
    const paragraph = try lines.layout(pipeline, buffers, bytes, &spans, std.math.maxInt(i32) / 2, strut, positioning);
    assert(paragraph.lines.len >= 1); // A hard break in a file name makes a second line: only the first is drawn.
    return paragraph;
}

fn floorPx(value_64: i32) i32 {
    return @divFloor(value_64, 64);
}

fn ceilPx(value_64: i32) i32 {
    return @divFloor(value_64 + 63, 64);
}

test heightPx {
    try std.testing.expectEqual(@as(i32, 24), heightPx(1));
    try std.testing.expectEqual(@as(i32, 30), heightPx(1.25));
    try std.testing.expectEqual(@as(i32, 48), heightPx(2));
}
