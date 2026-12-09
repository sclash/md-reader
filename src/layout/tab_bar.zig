//! The tab bar's row (DESIGN §9, §17 `tab_bar_look`, M4 task 5c): every tab's label shaped on one
//! line, placed as GitHub's UnderlineNav places its items. Pure data plane: the app composes the
//! labels (`app/tab_bar.zig`) and decides when to shape them again; `render/tab_bar_draw.zig`
//! draws this.
//!
//! Placement, in physical px from the row's top-left: one span per label, its item padding as the
//! span's insets (so a label's text starts a padding after its item's left edge), items a gap
//! apart. When they don't fit, the line moves left just enough to show the active item's right
//! edge (Vim's tabline scrolls to keep the current tab in view); the row clips the rest. The
//! active item gets the underline, its width, its bottom on the row's bottom (over the rule). The
//! text's line box is centred above the rule on a whole pixel, as the status line's.
//!
//! Hot path: none. The app shapes again only when the labels, the active tab, the width or the
//! scale changed: one line of ≤ `text_bytes_max` bytes through the shape cache, ≈ 5–40 µs.
//! Nothing allocates (the `Buffers` are the caller's, sized at startup).
const std = @import("std");
const limits = @import("limits");
const text = @import("text");
const style = @import("style");
const inline_ = @import("inline.zig");
const units = @import("units.zig");

const assert = std.debug.assert;
const lines = text.lines;
const tab_style = style.tab_bar;

/// A label: the tab's number, a space, the file name (≤ 255 bytes on Linux) and a flag.
pub const label_bytes_max = 4 + 255 + 16;
pub const text_bytes_max = limits.tabs_per_window_max * label_bytes_max;

pub const Input = struct {
    /// Every label, one after the other; label i ends at `ends[i]`.
    text: []const u8,
    ends: []const u32,
    active: u32,
};

pub const TabBar = struct {
    paragraph: lines.Paragraph,
    /// Where the line's left edge goes (negative once it moved to show the active item).
    x_64: i32,
    width_px: i32,
    /// The row's height, its bottom rule included.
    height_px: i32,
    rule_px: i32,
    /// The text's line box top, from the row's top (whole px, in 1/64).
    text_top_64: i32,
    /// The active item's underline, from the row's left edge (its box: text plus padding).
    underline_x_64: i32,
    underline_width_64: i32,
    underline_px: i32,
    underline_radius_px: f32,
};

/// The row's height at `scale` (the app takes it from the window before anything is shaped).
pub fn heightPx(scale: f32) i32 {
    assert(scale > 0);
    return @max(@as(i32, @intFromFloat(@round(tab_style.height_css_px * scale))), 1);
}

/// Shapes `input`'s labels in the tab bar's font at `scale` and places them in a row `width_px`
/// wide. The paragraph points into `buffers` until their next use.
pub fn layoutTabBar(pipeline: lines.Pipeline, buffers: *lines.Buffers, input: Input, width_px: u32, scale: f32) lines.Error!TabBar {
    assert(width_px > 0 and scale > 0);
    assert(input.ends.len >= 2 and input.ends.len <= limits.tabs_per_window_max); // One tab shows no bar.
    assert(input.active < input.ends.len and input.ends[input.ends.len - 1] == input.text.len);
    assert(input.text.len <= text_bytes_max);
    const u: units.Units = .init(scale);
    const positioning: lines.Positioning = .forScale(scale);
    const s: inline_.Style = .{ .font_css_px = tab_style.font_css_px, .line_height = 1, .family = .body, .paint = tab_style.text };
    const strut = inline_.strut(pipeline.faces, s, u, positioning);
    const size_64 = u.glyphSize(s.font_css_px);
    const padding_64 = u.length(tab_style.item_padding_x_css_px);
    const gap_64 = u.length(tab_style.item_gap_css_px);

    var spans: [limits.tabs_per_window_max]lines.Span = undefined;
    for (input.ends, 0..) |end, index| {
        assert(index == 0 or end > input.ends[index - 1]); // Every label has text: its number.
        const active = index == input.active;
        spans[index] = .{
            .end = end,
            .format = .{ .family = .body, .style = if (active) .bold else .regular },
            .size_64 = size_64,
            .tag = @intFromEnum(if (active) tab_style.active_text else tab_style.text),
            .preserve_spaces = true,
            .inset_start_64 = padding_64,
            .inset_end_64 = padding_64 + if (index + 1 < input.ends.len) gap_64 else 0,
        };
    }
    const paragraph = try lines.layout(pipeline, buffers, input.text, spans[0..input.ends.len], std.math.maxInt(i32) / 2, strut, positioning);
    assert(paragraph.lines.len >= 1); // A hard break in a file name makes a second line: only the first is drawn.

    // The active item's box, from the line's left edge: its first run's text start minus the
    // padding, to its last run's text end plus the padding.
    const first_line = paragraph.lines[0];
    var item_start_64: i32 = std.math.maxInt(i32);
    var item_end_64: i32 = std.math.minInt(i32);
    for (paragraph.runs[first_line.run_start..first_line.run_end]) |run| {
        if (run.span != input.active) continue;
        item_start_64 = @min(item_start_64, run.x_64 - padding_64);
        item_end_64 = @max(item_end_64, run.x_64 + run.width_64 + padding_64);
    }
    if (item_start_64 > item_end_64) { // On a second line (a hard break before it): no underline.
        item_start_64 = 0;
        item_end_64 = 0;
    }

    const width_64: i32 = @intCast(@as(u64, width_px) * 64);
    const row_padding_64 = u.length(tab_style.padding_x_css_px);
    // Moved left only as far as showing the active item's right edge needs, never past its left.
    const overflow_64 = @max(row_padding_64 + item_end_64 + row_padding_64 - width_64, 0);
    const x_64 = row_padding_64 - @min(overflow_64, item_start_64);

    const height_px = heightPx(scale);
    const rule_px = @divExact(u.border(tab_style.border_css_px), 64);
    const centred_64 = @divTrunc((height_px - rule_px) * 64 - first_line.height_64, 2);
    const bar: TabBar = .{
        .paragraph = paragraph,
        .x_64 = x_64,
        .width_px = @intCast(width_px),
        .height_px = height_px,
        .rule_px = rule_px,
        .text_top_64 = @divFloor(centred_64 + 32, 64) * 64,
        .underline_x_64 = x_64 + item_start_64,
        .underline_width_64 = item_end_64 - item_start_64,
        .underline_px = @max(@as(i32, @intFromFloat(@round(tab_style.underline_css_px * scale))), 1),
        .underline_radius_px = tab_style.underline_radius_css_px * scale,
    };
    assert(bar.underline_width_64 >= 0 and bar.underline_px < bar.height_px);
    return bar;
}

test heightPx {
    try std.testing.expectEqual(@as(i32, 24), heightPx(1));
    try std.testing.expectEqual(@as(i32, 30), heightPx(1.25));
    try std.testing.expectEqual(@as(i32, 48), heightPx(2));
}
