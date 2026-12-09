//! Hint labels over the page (DESIGN §9, §17: Vimium's look, M4 task 3a). Pure data plane: the
//! app passes the open targets, their labels and the keys typed; this pushes quads, after the
//! document so labels sit on top. A label hides once the typed keys don't start it.
//!
//! Each marker, in CSS px times the layout's scale, as Vimium's stylesheet (`style/hint.zig`):
//! a shadow (0 3px 7px rgba(0,0,0,.3)), a 1 px #c38a22 border with a 3 px radius around a yellow
//! gradient, then the label upper-cased in bold 11 px, typed keys in #d4ac3a. The box is
//! snapped to whole pixels as Chrome snaps a box's edges; the text inside is the label's
//! letters (`layout.hints.Letters`), one glyph each. Code-block labels sit 8 px inside the
//! block's top-right corner (GitHub's copy button: `.zeroclipboard-container`'s `m-2`).
//!
//! Hot path: ≤ `limits.hint_targets_max` labels × (3 quads + ≤ 3 glyphs), nothing allocates.
const std = @import("std");
const layout = @import("layout");
const style = @import("style");
const vim = @import("vim");
const draw_list = @import("draw_list.zig");
const text_draw = @import("text_draw.zig");

const assert = std.debug.assert;
const hint = style.hint;
const Target = layout.hints.Target;
const Label = vim.hint_labels.Label;

/// The open hint mode, as the frame draws it (slices of the app's `hints.Hints`).
pub const Overlay = struct {
    targets: []const Target = &.{},
    labels: []const Label = &.{},
    typed: []const u8 = "",
};

/// GitHub's copy button sits this far inside a code block's top-right corner.
const code_inset_css_px: f32 = 8;

/// Draws `overlay`'s labels whose label starts with the typed keys. `origin_x_64`/`origin_y_64`
/// place the document's content box in the target (1/64 px); `scale` is the layout's.
pub fn draw(target: text_draw.Target, overlay: Overlay, letters: *const layout.hints.Letters, scale: f32, origin_x_64: i32, origin_y_64: i32) text_draw.Error!u32 {
    assert(overlay.targets.len == overlay.labels.len);
    if (overlay.targets.len == 0) return 0;
    try target.list.setClip(null);
    const m = Metrics.init(letters, scale);
    var skipped: u32 = 0;
    for (overlay.targets, overlay.labels) |t, *label| {
        if (!vim.hint_labels.matches(label, overlay.typed)) continue;
        skipped += try drawLabel(target, m, letters, label.slice(), overlay.typed.len, t, origin_x_64, origin_y_64);
    }
    return skipped;
}

/// A marker's box sizes at one scale, in physical px.
const Metrics = struct {
    scale: f32,
    border_px: f32,
    padding_x_64: i32,
    padding_top_64: i32,
    /// The marker's border box height: border, padding and the font's content area.
    height_px: i32,

    fn init(letters: *const layout.hints.Letters, scale: f32) Metrics {
        assert(scale > 0);
        const border_64 = css64(hint.border_css_px, scale);
        const padding_top_64 = css64(hint.padding_top_css_px, scale);
        const content_64 = letters.ascent_64 + letters.descent_64;
        const height_64 = 2 * border_64 + padding_top_64 + css64(hint.padding_bottom_css_px, scale) + content_64;
        return .{
            .scale = scale,
            .border_px = @as(f32, @floatFromInt(border_64)) / 64,
            .padding_x_64 = css64(hint.padding_x_css_px, scale),
            .padding_top_64 = padding_top_64,
            .height_px = text_draw.roundDiv64(height_64),
        };
    }

    fn px(m: Metrics, css_px: f32) f32 {
        return css_px * m.scale;
    }
};

fn css64(css_px: f32, scale: f32) i32 {
    return @intFromFloat(@round(css_px * scale * 64));
}

fn drawLabel(target: text_draw.Target, m: Metrics, letters: *const layout.hints.Letters, label: []const u8, typed_len: usize, t: Target, origin_x_64: i32, origin_y_64: i32) text_draw.Error!u32 {
    const border_64: i32 = @intFromFloat(m.border_px * 64);
    const width_64 = letters.width64(label) + 2 * m.padding_x_64 + 2 * border_64;
    const width_px = text_draw.roundDiv64(width_64);
    // The marker's border box, snapped.
    const offset_64 = css64(hint.offset_css_px, m.scale);
    const inset_64 = css64(code_inset_css_px, m.scale);
    const left_64 = if (t.right) origin_x_64 + t.x_64 - inset_64 - width_px * 64 else origin_x_64 + t.x_64 + offset_64;
    const top_64 = origin_y_64 + t.y_64 + if (t.right) inset_64 else offset_64;
    const x_px = text_draw.roundDiv64(left_64);
    const y_px = text_draw.roundDiv64(top_64);
    if (y_px + m.height_px <= 0 or y_px >= target.viewport_height_px) return 0;
    const x: f32 = @floatFromInt(x_px);
    const y: f32 = @floatFromInt(y_px);
    const w: f32 = @floatFromInt(width_px);
    const h: f32 = @floatFromInt(m.height_px);
    const radius_px = m.px(hint.radius_css_px);
    const blur_px = m.px(hint.shadow_blur_css_px);
    try target.list.push(.{
        .x_px = x - blur_px,
        .y_px = y + m.px(hint.shadow_y_css_px) - blur_px,
        .width_px = w + 2 * blur_px,
        .height_px = h + 2 * blur_px,
        .color = rgba(hint.shadow),
        .radius_px = radius_px,
        .border_px = blur_px,
        .kind = .shadow,
    });
    try target.list.rect(x, y, w, h, rgba(hint.border), .{ .radius_px = radius_px });
    const b = m.border_px;
    try target.list.push(.{
        .x_px = x + b,
        .y_px = y + b,
        .width_px = w - 2 * b,
        .height_px = h - 2 * b,
        .color = rgba(hint.gradient_top),
        .border_color = rgba(hint.gradient_bottom),
        .radius_px = @max(radius_px - b, 0),
        .kind = .gradient,
    });
    // The text: from the padding box's left, its baseline under the top padding.
    const font: text_draw.Font = .{ .face = letters.face, .size_64 = letters.size_64, .fallback = letters.fallback };
    const baseline_px = text_draw.roundDiv64(y_px * 64 + border_64 + m.padding_top_64 + letters.ascent_64);
    var pen_64 = x_px * 64 + border_64 + m.padding_x_64;
    var skipped: u32 = 0;
    for (label, 0..) |char, index| {
        const letter = layout.hints.Letters.of(char).?;
        const color = rgba(if (index < typed_len) hint.typed_text else hint.text);
        text_draw.drawGlyph(target, font, letters.ids[letter], pen_64, baseline_px, color) catch |err| switch (err) {
            error.AtlasFull => skipped += 1,
            error.DrawListFull => return error.DrawListFull,
        };
        pen_64 += letters.advances_64[letter];
    }
    return skipped;
}

fn rgba(color: style.theme.Rgba8) draw_list.Rgba8 {
    return .{ .r = color.r, .g = color.g, .b = color.b, .a = color.a };
}
