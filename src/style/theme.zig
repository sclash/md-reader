//! Theme tokens (DESIGN §10): every colour github-markdown-css defines for light and dark, kept
//! here as literals and checked against the pinned stylesheet by the test at the end (ADR-025).
//! Colours are stored sRGB-encoded with straight alpha, exactly as the CSS writes them. Conversion
//! to linear light happens only at the GPU boundary (platform/gpu.zig), because the swapchain
//! encoding decides which form the hardware wants. Layout never reads colours (DESIGN §6), so a
//! theme change only redraws.
//!
//! Field names follow the CSS custom properties: `--fgColor-accent` → `fg_accent`,
//! `--borderColor-done-emphasis` → `border_done_emphasis`, `--focus-outlineColor` → `focus_outline`,
//! `--color-prettylights-syntax-markup-inserted-bg` → `syntax.markup_inserted_bg`.
//! `var()` references are resolved (`border_neutral_muted` is `--borderColor-muted`'s value).
const std = @import("std");

/// github-markdown-css release the tables were transcribed from (build.zig.zon pins its tarball).
/// Re-run `zig build test` after changing the pin: the drift test names every token that moved.
pub const css_version = "5.9.0";

/// The colour scheme a frame is drawn in.
pub const Scheme = enum { light, dark };

/// What the user asked for. `system` follows the desktop (the default, AGENTS.md must-have 4).
/// The `<leader>t` cycle (DESIGN §17) arrives with M4.
pub const Mode = enum { system, light, dark };

/// An sRGB-encoded colour with straight (not premultiplied) alpha, as written in CSS.
pub const Rgba8 = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,
};

/// GitHub's prettylights syntax palette (`.pl-*` classes), used by M6's highlighter.
pub const Syntax = struct {
    brackethighlighter_angle: Rgba8,
    brackethighlighter_unmatched: Rgba8,
    carriage_return_bg: Rgba8,
    carriage_return_text: Rgba8,
    comment: Rgba8,
    constant: Rgba8,
    constant_other_reference_link: Rgba8,
    entity: Rgba8,
    entity_tag: Rgba8,
    invalid_illegal_bg: Rgba8,
    invalid_illegal_text: Rgba8,
    keyword: Rgba8,
    markup_bold: Rgba8,
    markup_changed_bg: Rgba8,
    markup_changed_text: Rgba8,
    markup_deleted_bg: Rgba8,
    markup_deleted_text: Rgba8,
    markup_heading: Rgba8,
    markup_ignored_bg: Rgba8,
    markup_ignored_text: Rgba8,
    markup_inserted_bg: Rgba8,
    markup_inserted_text: Rgba8,
    markup_italic: Rgba8,
    markup_list: Rgba8,
    meta_diff_range: Rgba8,
    storage_modifier_import: Rgba8,
    string: Rgba8,
    string_regexp: Rgba8,
    sublimelinter_gutter_mark: Rgba8,
    variable: Rgba8,
};

/// One scheme's colours. Where each is used (github-markdown-css rules, DESIGN §6):
pub const Tokens = struct {
    /// `mark` background.
    bg_attention_muted: Rgba8,
    /// Canvas; odd table rows.
    bg_default: Rgba8,
    /// Code blocks, `kbd`, even table rows.
    bg_muted: Rgba8,
    /// Inline code (translucent).
    bg_neutral_muted: Rgba8,
    /// Alert left borders: note, warning, caution, important, tip.
    border_accent_emphasis: Rgba8,
    border_attention_emphasis: Rgba8,
    border_danger_emphasis: Rgba8,
    /// Blockquote and plain alert left border, hr fill, table cell borders, footnotes top rule.
    border_default: Rgba8,
    border_done_emphasis: Rgba8,
    /// h1/h2 bottom rule, table row top border (translucent).
    border_muted: Rgba8,
    /// `kbd` border and inset shadow.
    border_neutral_muted: Rgba8,
    border_success_emphasis: Rgba8,
    /// Links; note alert title.
    fg_accent: Rgba8,
    /// Warning alert title.
    fg_attention: Rgba8,
    /// Caution alert title.
    fg_danger: Rgba8,
    /// Body text.
    fg_default: Rgba8,
    /// Important alert title.
    fg_done: Rgba8,
    /// Blockquote text, h6, footnotes.
    fg_muted: Rgba8,
    /// Tip alert title.
    fg_success: Rgba8,
    /// Focus ring (M4 hints and caret may use it).
    focus_outline: Rgba8,
    syntax: Syntax,
};

fn hex(comptime rgb: u24) Rgba8 {
    return .{ .r = @truncate(rgb >> 16), .g = @truncate(rgb >> 8), .b = @truncate(rgb) };
}

fn hexa(comptime rgba: u32) Rgba8 {
    return .{ .r = @truncate(rgba >> 24), .g = @truncate(rgba >> 16), .b = @truncate(rgba >> 8), .a = @truncate(rgba) };
}

/// Chrome's find-in-page colours (DESIGN §17, the user's choice, M4 task 2b), the same in both
/// themes: Blink's `LayoutTheme` inactive (yellow) and active (orange) text-search highlights, and
/// the text drawn over either in black (`PlatformTextSearchColor`).
pub const find_match = hex(0xffff00);
pub const find_current = hex(0xff9632);
pub const find_text = hex(0x000000);

/// Visual mode's selection (DESIGN §17 `caret_look`, the user's choice, M4 task 4a): Neovim's
/// default `Visual` group (read from `nvim --clean`), the text keeping its own colour.
pub const visual_light = hex(0x9b9ea4);
pub const visual_dark = hex(0x4f5258);

pub const light: Tokens = .{
    .bg_attention_muted = hex(0xfff8c5),
    .bg_default = hex(0xffffff),
    .bg_muted = hex(0xf6f8fa),
    .bg_neutral_muted = hexa(0x818b981f),
    .border_accent_emphasis = hex(0x0969da),
    .border_attention_emphasis = hex(0x9a6700),
    .border_danger_emphasis = hex(0xcf222e),
    .border_default = hex(0xd1d9e0),
    .border_done_emphasis = hex(0x8250df),
    .border_muted = hexa(0xd1d9e0b3),
    .border_neutral_muted = hexa(0xd1d9e0b3),
    .border_success_emphasis = hex(0x1a7f37),
    .fg_accent = hex(0x0969da),
    .fg_attention = hex(0x9a6700),
    .fg_danger = hex(0xd1242f),
    .fg_default = hex(0x1f2328),
    .fg_done = hex(0x8250df),
    .fg_muted = hex(0x59636e),
    .fg_success = hex(0x1a7f37),
    .focus_outline = hex(0x0969da),
    .syntax = .{
        .brackethighlighter_angle = hex(0x59636e),
        .brackethighlighter_unmatched = hex(0x82071e),
        .carriage_return_bg = hex(0xcf222e),
        .carriage_return_text = hex(0xf6f8fa),
        .comment = hex(0x59636e),
        .constant = hex(0x0550ae),
        .constant_other_reference_link = hex(0x0a3069),
        .entity = hex(0x6639ba),
        .entity_tag = hex(0x0550ae),
        // ADR-025: the CSS refers to an undefined --bgColor-danger-muted; GitHub.com: #ffebe9.
        .invalid_illegal_bg = hex(0xffebe9),
        .invalid_illegal_text = hex(0xd1242f),
        .keyword = hex(0xcf222e),
        .markup_bold = hex(0x1f2328),
        .markup_changed_bg = hex(0xffd8b5),
        .markup_changed_text = hex(0x953800),
        .markup_deleted_bg = hex(0xffebe9),
        .markup_deleted_text = hex(0x82071e),
        .markup_heading = hex(0x0550ae),
        .markup_ignored_bg = hex(0x0550ae),
        .markup_ignored_text = hex(0xd1d9e0),
        .markup_inserted_bg = hex(0xdafbe1),
        .markup_inserted_text = hex(0x116329),
        .markup_italic = hex(0x1f2328),
        .markup_list = hex(0x3b2300),
        .meta_diff_range = hex(0x8250df),
        .storage_modifier_import = hex(0x1f2328),
        .string = hex(0x0a3069),
        .string_regexp = hex(0x116329),
        .sublimelinter_gutter_mark = hex(0x818b98),
        .variable = hex(0x953800),
    },
};

pub const dark: Tokens = .{
    .bg_attention_muted = hexa(0xbb800926),
    .bg_default = hex(0x0d1117),
    .bg_muted = hex(0x151b23),
    .bg_neutral_muted = hexa(0x656c7633),
    .border_accent_emphasis = hex(0x1f6feb),
    .border_attention_emphasis = hex(0x9e6a03),
    .border_danger_emphasis = hex(0xda3633),
    .border_default = hex(0x3d444d),
    .border_done_emphasis = hex(0x8957e5),
    .border_muted = hexa(0x3d444db3),
    .border_neutral_muted = hexa(0x3d444db3),
    .border_success_emphasis = hex(0x238636),
    .fg_accent = hex(0x4493f8),
    .fg_attention = hex(0xd29922),
    .fg_danger = hex(0xf85149),
    .fg_default = hex(0xf0f6fc),
    .fg_done = hex(0xab7df8),
    .fg_muted = hex(0x9198a1),
    .fg_success = hex(0x3fb950),
    .focus_outline = hex(0x1f6feb),
    .syntax = .{
        .brackethighlighter_angle = hex(0x9198a1),
        .brackethighlighter_unmatched = hex(0xf85149),
        .carriage_return_bg = hex(0xb62324),
        .carriage_return_text = hex(0xf0f6fc),
        .comment = hex(0x9198a1),
        .constant = hex(0x79c0ff),
        .constant_other_reference_link = hex(0xa5d6ff),
        .entity = hex(0xd2a8ff),
        .entity_tag = hex(0x7ee787),
        // ADR-025: the CSS refers to an undefined --bgColor-danger-muted; GitHub.com: #f851491a.
        .invalid_illegal_bg = hexa(0xf851491a),
        .invalid_illegal_text = hex(0xf85149),
        .keyword = hex(0xff7b72),
        .markup_bold = hex(0xf0f6fc),
        .markup_changed_bg = hex(0x5a1e02),
        .markup_changed_text = hex(0xffdfb6),
        .markup_deleted_bg = hex(0x67060c),
        .markup_deleted_text = hex(0xffdcd7),
        .markup_heading = hex(0x1f6feb),
        .markup_ignored_bg = hex(0x1158c7),
        .markup_ignored_text = hex(0xf0f6fc),
        .markup_inserted_bg = hex(0x033a16),
        .markup_inserted_text = hex(0xaff5b4),
        .markup_italic = hex(0xf0f6fc),
        .markup_list = hex(0xf2cc60),
        .meta_diff_range = hex(0xd2a8ff),
        .storage_modifier_import = hex(0xf0f6fc),
        .string = hex(0xa5d6ff),
        .string_regexp = hex(0x7ee787),
        .sublimelinter_gutter_mark = hex(0x3d444d),
        .variable = hex(0xffa657),
    },
};

/// Form controls Chrome paints with its own native theme (`ui::NativeThemeBase`), not with
/// GitHub's CSS: the disabled task-list checkbox. Measured in Chromium 158 on GitHub's HTML, as
/// opaque colours over the page background (Chrome blends translucent layers; task lists only sit
/// on it). Light: `rgba(118,118,118,.3)` frame and fill over a near-white control.
pub const Controls = struct {
    /// An unchecked box's 1 px frame.
    control_border: Rgba8,
    /// An unchecked box's inside.
    control_fill: Rgba8,
    /// A checked box (no frame).
    control_accent: Rgba8,
    /// The check mark.
    control_check: Rgba8,
};

pub const light_controls: Controls = .{
    .control_border = hex(0xd1d1d1),
    .control_fill = hex(0xf8f8f8),
    .control_accent = hex(0xd1d1d1),
    .control_check = hex(0xededed),
};

pub const dark_controls: Controls = .{
    .control_border = hex(0x626262),
    .control_fill = hex(0x3b3b3b),
    .control_accent = hex(0x757575),
    .control_check = hex(0x3b3b3b),
};

pub fn controls(scheme: Scheme) *const Controls {
    return switch (scheme) {
        .light => &light_controls,
        .dark => &dark_controls,
    };
}

pub fn tokens(scheme: Scheme) *const Tokens {
    return switch (scheme) {
        .light => &light,
        .dark => &dark,
    };
}

/// A colour role as layout names it (DESIGN §6: layout never reads colours, so a theme switch
/// only redraws). One tag per `Tokens` colour field, then one per `Controls` field, same names;
/// `palette` resolves them.
/// Mermaid's classic `default` (light) and `dark` theme variables with `look: classic` (DESIGN
/// §13): the flowchart, sequence and pie colours. Task 8b added the sequence and pie sets; the
/// slice colours keep their full opacity because the legend uses them solid (a slice's 0.7
/// opacity is a `Rect.fill_alpha`, not a colour).
pub const Diagram = struct {
    diagram_node_fill: Rgba8,
    diagram_node_stroke: Rgba8,
    diagram_edge: Rgba8,
    diagram_text: Rgba8,
    diagram_edge_label_bg: Rgba8,
    diagram_cluster_fill: Rgba8,
    diagram_cluster_stroke: Rgba8,
    // Sequence diagrams (themeVariables: actorBkg/actorBorder/…).
    diagram_sequence_actor_fill: Rgba8,
    diagram_sequence_actor_stroke: Rgba8,
    diagram_sequence_actor_text: Rgba8,
    diagram_sequence_lifeline: Rgba8,
    diagram_sequence_signal: Rgba8,
    diagram_sequence_signal_text: Rgba8,
    diagram_sequence_label_fill: Rgba8,
    diagram_sequence_label_stroke: Rgba8,
    diagram_sequence_label_text: Rgba8,
    diagram_sequence_loop_line: Rgba8,
    diagram_sequence_note_fill: Rgba8,
    diagram_sequence_note_stroke: Rgba8,
    diagram_sequence_note_text: Rgba8,
    diagram_sequence_activation_fill: Rgba8,
    diagram_sequence_activation_stroke: Rgba8,
    diagram_sequence_number_fill: Rgba8,
    diagram_sequence_number_text: Rgba8,
    // Pie charts (pie1..pie12, the title/label/legend and stroke colours).
    diagram_pie_stroke: Rgba8,
    diagram_pie_outer_stroke: Rgba8,
    diagram_pie_title: Rgba8,
    diagram_pie_slice_text: Rgba8,
    diagram_pie_legend_text: Rgba8,
    diagram_pie1: Rgba8,
    diagram_pie2: Rgba8,
    diagram_pie3: Rgba8,
    diagram_pie4: Rgba8,
    diagram_pie5: Rgba8,
    diagram_pie6: Rgba8,
    diagram_pie7: Rgba8,
    diagram_pie8: Rgba8,
    diagram_pie9: Rgba8,
    diagram_pie10: Rgba8,
    diagram_pie11: Rgba8,
    diagram_pie12: Rgba8,
    /// Class and state text (`classText`, Mermaid's #131300 light / #E0DFDF dark).
    diagram_class_text: Rgba8,
    /// ER attribute row backgrounds (Mermaid's `rowEven` is the light alternate, `rowOdd` the
    /// white/black first row).
    diagram_er_row_even: Rgba8,
    diagram_er_row_odd: Rgba8,
    // Gantt charts (Mermaid's classic gantt CSS: section strips, exclude bands, grid, task bars
    // and the task/title/section/axis text colours).
    diagram_gantt_section0: Rgba8,
    diagram_gantt_section1: Rgba8,
    diagram_gantt_section2: Rgba8,
    diagram_gantt_section3: Rgba8,
    diagram_gantt_exclude: Rgba8,
    diagram_gantt_grid: Rgba8,
    diagram_gantt_text_inside: Rgba8,
    diagram_gantt_text_strong: Rgba8,
    diagram_gantt_text_outside: Rgba8,
    diagram_gantt_text_title: Rgba8,
    diagram_gantt_task_fill: Rgba8,
    diagram_gantt_task_stroke: Rgba8,
    diagram_gantt_active_fill: Rgba8,
    diagram_gantt_active_stroke: Rgba8,
    diagram_gantt_done_fill: Rgba8,
    diagram_gantt_done_stroke: Rgba8,
    diagram_gantt_crit_fill: Rgba8,
    diagram_gantt_crit_stroke: Rgba8,
};

/// Mermaid 12's `default` theme variables with `look: classic` (the GitHub look).
pub const diagram_light: Diagram = .{
    .diagram_node_fill = hex(0xECECFF),
    .diagram_node_stroke = hex(0x9370DB),
    .diagram_edge = hex(0x333333),
    .diagram_text = hex(0x333333),
    .diagram_edge_label_bg = hexa(0xE8E8E8CC),
    .diagram_cluster_fill = hex(0xFFFFDE),
    .diagram_cluster_stroke = hex(0xAAAA33),
    .diagram_sequence_actor_fill = hex(0xECECFF),
    .diagram_sequence_actor_stroke = hex(0x9370DB),
    .diagram_sequence_actor_text = hex(0x000000),
    .diagram_sequence_lifeline = hex(0x9370DB),
    .diagram_sequence_signal = hex(0x333333),
    .diagram_sequence_signal_text = hex(0x333333),
    .diagram_sequence_label_fill = hex(0xECECFF),
    .diagram_sequence_label_stroke = hex(0x9370DB),
    .diagram_sequence_label_text = hex(0x000000),
    .diagram_sequence_loop_line = hex(0x9370DB),
    .diagram_sequence_note_fill = hex(0xFFF5AD),
    .diagram_sequence_note_stroke = hex(0xAAAA33),
    .diagram_sequence_note_text = hex(0x000000),
    .diagram_sequence_activation_fill = hex(0xF4F4F4),
    .diagram_sequence_activation_stroke = hex(0x666666),
    .diagram_sequence_number_fill = hex(0x333333),
    .diagram_sequence_number_text = hex(0xFFFFFF),
    .diagram_pie_stroke = hex(0x000000),
    .diagram_pie_outer_stroke = hex(0x000000),
    .diagram_pie_title = hex(0x000000),
    .diagram_pie_slice_text = hex(0x333333),
    .diagram_pie_legend_text = hex(0x000000),
    .diagram_pie1 = hex(0xECECFF),
    .diagram_pie2 = hex(0xFFFFDE),
    .diagram_pie3 = hex(0xB5FF20),
    .diagram_pie4 = hex(0xB9B9FF),
    .diagram_pie5 = hex(0xFFFF45),
    .diagram_pie6 = hex(0xD7FF86),
    .diagram_pie7 = hex(0xFF86FF),
    .diagram_pie8 = hex(0x20FFFF),
    .diagram_pie9 = hex(0xFF2020),
    .diagram_pie10 = hex(0xFF20FF),
    .diagram_pie11 = hex(0x20FF8F),
    .diagram_pie12 = hex(0xFF5353),
    .diagram_class_text = hex(0x131300),
    .diagram_er_row_even = hex(0xF1F1FF),
    .diagram_er_row_odd = hex(0xFFFFFF),
    .diagram_gantt_section0 = hexa(0x6666FF19),
    .diagram_gantt_section1 = hexa(0xFFFFFF33),
    .diagram_gantt_section2 = hexa(0xFFF40033),
    .diagram_gantt_section3 = hexa(0xFFFFFF33),
    .diagram_gantt_exclude = hex(0xEEEEEE),
    .diagram_gantt_grid = hexa(0xD3D3D3CC),
    .diagram_gantt_text_inside = hex(0xFFFFFF),
    .diagram_gantt_text_strong = hex(0x000000),
    .diagram_gantt_text_outside = hex(0x000000),
    .diagram_gantt_text_title = hex(0x333333),
    .diagram_gantt_task_fill = hex(0x8A90DD),
    .diagram_gantt_task_stroke = hex(0x534FBC),
    .diagram_gantt_active_fill = hex(0xBFC7FF),
    .diagram_gantt_active_stroke = hex(0x534FBC),
    .diagram_gantt_done_fill = hex(0xD3D3D3),
    .diagram_gantt_done_stroke = hex(0x808080),
    .diagram_gantt_crit_fill = hex(0xFF0000),
    .diagram_gantt_crit_stroke = hex(0xFF8888),
};

pub const diagram_dark: Diagram = .{
    .diagram_node_fill = hex(0x1F2020),
    .diagram_node_stroke = hex(0xCCCCCC),
    .diagram_edge = hex(0xD3D3D3),
    .diagram_text = hex(0xCCCCCC),
    .diagram_edge_label_bg = hexa(0x585858FF),
    .diagram_cluster_fill = hex(0x474949),
    .diagram_cluster_stroke = hexa(0xFFFFFF40),
    .diagram_sequence_actor_fill = hex(0x1F2020),
    .diagram_sequence_actor_stroke = hex(0xCCCCCC),
    .diagram_sequence_actor_text = hex(0xD3D3D3),
    .diagram_sequence_lifeline = hex(0xCCCCCC),
    .diagram_sequence_signal = hex(0xD3D3D3),
    .diagram_sequence_signal_text = hex(0xD3D3D3),
    .diagram_sequence_label_fill = hex(0x1F2020),
    .diagram_sequence_label_stroke = hex(0xCCCCCC),
    .diagram_sequence_label_text = hex(0xD3D3D3),
    .diagram_sequence_loop_line = hex(0xCCCCCC),
    .diagram_sequence_note_fill = hex(0x474949),
    .diagram_sequence_note_stroke = hex(0x2F2F2F),
    .diagram_sequence_note_text = hex(0xB8B6B6),
    .diagram_sequence_activation_fill = hex(0x474949),
    .diagram_sequence_activation_stroke = hex(0xCCCCCC),
    .diagram_sequence_number_fill = hex(0xD3D3D3),
    .diagram_sequence_number_text = hex(0x000000),
    .diagram_pie_stroke = hex(0x000000),
    .diagram_pie_outer_stroke = hex(0x000000),
    .diagram_pie_title = hex(0xD3D3D3),
    .diagram_pie_slice_text = hex(0xCCCCCC),
    .diagram_pie_legend_text = hex(0xD3D3D3),
    .diagram_pie1 = hex(0x0B0000),
    .diagram_pie2 = hex(0x4D1037),
    .diagram_pie3 = hex(0x3F5258),
    .diagram_pie4 = hex(0x4F2F1B),
    .diagram_pie5 = hex(0x6E0A0A),
    .diagram_pie6 = hex(0x3B0048),
    .diagram_pie7 = hex(0x995A01),
    .diagram_pie8 = hex(0x154706),
    .diagram_pie9 = hex(0x161722),
    .diagram_pie10 = hex(0x00296F),
    .diagram_pie11 = hex(0x01629C),
    // Mermaid's dark theme has no pie12, so its 12th slice falls back to SVG's black fill.
    .diagram_pie12 = hex(0x000000),
    .diagram_class_text = hex(0xE0DFDF),
    .diagram_er_row_even = hex(0x2C2D2D),
    .diagram_er_row_odd = hex(0x060606),
    .diagram_gantt_section0 = hexa(0xB4AC7633),
    .diagram_gantt_section1 = hexa(0x33333333),
    .diagram_gantt_section2 = hexa(0xEAE8D933),
    .diagram_gantt_section3 = hexa(0x33333333),
    .diagram_gantt_exclude = hex(0x9F9758),
    .diagram_gantt_grid = hexa(0xD3D3D3CC),
    .diagram_gantt_text_inside = hex(0xE2DCD6),
    .diagram_gantt_text_strong = hex(0x2C2C2C),
    .diagram_gantt_text_outside = hex(0xD3D3D3),
    .diagram_gantt_text_title = hex(0xF9FFFE),
    .diagram_gantt_task_fill = hex(0x595C5C),
    .diagram_gantt_task_stroke = hex(0xFFFFFF),
    .diagram_gantt_active_fill = hex(0x81B1DB),
    .diagram_gantt_active_stroke = hex(0xFFFFFF),
    .diagram_gantt_done_fill = hex(0xD3D3D3),
    .diagram_gantt_done_stroke = hex(0x808080),
    .diagram_gantt_crit_fill = hex(0xE83737),
    .diagram_gantt_crit_stroke = hex(0xE83737),
};

pub fn diagram(scheme: Scheme) *const Diagram {
    return switch (scheme) {
        .light => &diagram_light,
        .dark => &diagram_dark,
    };
}

/// A pie section's palette entry: Mermaid's `pie1`…`pie12`, wrapping after 12 (the legend uses
/// the same token as its slice).
pub fn piePaint(index: u32) Paint {
    return @fromBackingInt(@intCast(@as(u8, @intCast(@backingInt(Paint.diagram_pie1) + index % 12))));
}

test "piePaint: the palette wraps after twelve" {
    const testing = std.testing;
    try testing.expectEqual(Paint.diagram_pie1, piePaint(0));
    try testing.expectEqual(Paint.diagram_pie12, piePaint(11));
    try testing.expectEqual(Paint.diagram_pie1, piePaint(12));
    try testing.expectEqual(Paint.diagram_pie4, piePaint(15));
}

pub const Paint = enum(u8) {
    bg_attention_muted,
    bg_default,
    bg_muted,
    bg_neutral_muted,
    border_accent_emphasis,
    border_attention_emphasis,
    border_danger_emphasis,
    border_default,
    border_done_emphasis,
    border_muted,
    border_neutral_muted,
    border_success_emphasis,
    fg_accent,
    fg_attention,
    fg_danger,
    fg_default,
    fg_done,
    fg_muted,
    fg_success,
    focus_outline,
    control_border,
    control_fill,
    control_accent,
    control_check,
    // The prettylights syntax palette (M6), in `Syntax` declaration order: text colours and the
    // backgrounds of the markup classes. `layout/syntax.zig` maps a span's class to these.
    brackethighlighter_angle,
    brackethighlighter_unmatched,
    carriage_return_bg,
    carriage_return_text,
    comment,
    constant,
    constant_other_reference_link,
    entity,
    entity_tag,
    invalid_illegal_bg,
    invalid_illegal_text,
    keyword,
    markup_bold,
    markup_changed_bg,
    markup_changed_text,
    markup_deleted_bg,
    markup_deleted_text,
    markup_heading,
    markup_ignored_bg,
    markup_ignored_text,
    markup_inserted_bg,
    markup_inserted_text,
    markup_italic,
    markup_list,
    meta_diff_range,
    storage_modifier_import,
    string,
    string_regexp,
    sublimelinter_gutter_mark,
    variable,
    // Mermaid's classic theme (M8, DESIGN §13), in `Diagram` declaration order.
    diagram_node_fill,
    diagram_node_stroke,
    diagram_edge,
    diagram_text,
    diagram_edge_label_bg,
    diagram_cluster_fill,
    diagram_cluster_stroke,
    diagram_sequence_actor_fill,
    diagram_sequence_actor_stroke,
    diagram_sequence_actor_text,
    diagram_sequence_lifeline,
    diagram_sequence_signal,
    diagram_sequence_signal_text,
    diagram_sequence_label_fill,
    diagram_sequence_label_stroke,
    diagram_sequence_label_text,
    diagram_sequence_loop_line,
    diagram_sequence_note_fill,
    diagram_sequence_note_stroke,
    diagram_sequence_note_text,
    diagram_sequence_activation_fill,
    diagram_sequence_activation_stroke,
    diagram_sequence_number_fill,
    diagram_sequence_number_text,
    diagram_pie_stroke,
    diagram_pie_outer_stroke,
    diagram_pie_title,
    diagram_pie_slice_text,
    diagram_pie_legend_text,
    diagram_pie1,
    diagram_pie2,
    diagram_pie3,
    diagram_pie4,
    diagram_pie5,
    diagram_pie6,
    diagram_pie7,
    diagram_pie8,
    diagram_pie9,
    diagram_pie10,
    diagram_pie11,
    diagram_pie12,
    diagram_class_text,
    diagram_er_row_even,
    diagram_er_row_odd,
    diagram_gantt_section0,
    diagram_gantt_section1,
    diagram_gantt_section2,
    diagram_gantt_section3,
    diagram_gantt_exclude,
    diagram_gantt_grid,
    diagram_gantt_text_inside,
    diagram_gantt_text_strong,
    diagram_gantt_text_outside,
    diagram_gantt_text_title,
    diagram_gantt_task_fill,
    diagram_gantt_task_stroke,
    diagram_gantt_active_fill,
    diagram_gantt_active_stroke,
    diagram_gantt_done_fill,
    diagram_gantt_done_stroke,
    diagram_gantt_crit_fill,
    diagram_gantt_crit_stroke,
};

pub const paint_count = @typeInfo(Paint).@"enum".field_names.len;

/// One scheme's colours, indexed by `@intFromEnum(paint)`.
pub const Palette = [paint_count]Rgba8;

/// Both schemes' palettes after config overrides (`Config.themePalettes`).
pub const PalettePair = struct { light: Palette, dark: Palette };

/// One configured token replacement: `paint` is set to `color`.
pub const Override = struct { paint: Paint, color: Rgba8 };

/// The `[themes.<name>.<variant>]` table a token key came from. `root` holds `Tokens` (minus
/// `syntax`) and `Controls` names; `syntax` holds `Syntax` names; `diagram` holds `Diagram` names
/// without the `diagram_` prefix.
pub const Section = enum { root, syntax, diagram };

/// Every paint's colour in `scheme`, indexed by `@intFromEnum(paint)`.
pub fn palette(scheme: Scheme) Palette {
    const t = tokens(scheme);
    const native = controls(scheme);
    const mermaid = diagram(scheme);
    var colors: [paint_count]Rgba8 = undefined;
    inline for (@typeInfo(Paint).@"enum".field_names, 0..) |name, index| {
        colors[index] = if (comptime @hasField(Diagram, name))
            @field(mermaid, name)
        else if (@hasField(Controls, name))
            @field(native, name)
        else if (@hasField(Syntax, name))
            @field(t.syntax, name)
        else
            @field(t, name);
    }
    return colors;
}

/// `palette(scheme)` with `replacements` applied in order (later entries win).
pub fn paletteWith(scheme: Scheme, replacements: []const Override) Palette {
    var colors = palette(scheme);
    for (replacements) |o| colors[@intFromEnum(o.paint)] = o.color;
    return colors;
}

/// The paint a config token key names in `section`, or null when it belongs elsewhere (or is
/// not a paint at all). `diagram` accepts `Diagram` names without their `diagram_` prefix.
pub fn paintFor(section: Section, name: []const u8) ?Paint {
    switch (section) {
        .root => {
            inline for (@typeInfo(Tokens).@"struct".field_names) |field| {
                if (comptime std.mem.eql(u8, field, "syntax")) continue;
                if (std.mem.eql(u8, name, field)) return @field(Paint, field);
            }
            inline for (@typeInfo(Controls).@"struct".field_names) |field| {
                if (std.mem.eql(u8, name, field)) return @field(Paint, field);
            }
        },
        .syntax => inline for (@typeInfo(Syntax).@"struct".field_names) |field| {
            if (std.mem.eql(u8, name, field)) return @field(Paint, field);
        },
        .diagram => inline for (@typeInfo(Diagram).@"struct".field_names) |field| {
            if (comptime std.mem.startsWith(u8, field, "diagram_")) {
                if (std.mem.eql(u8, name, field["diagram_".len..])) return @field(Paint, field);
            }
        },
    }
    return null;
}

test "Paint names every colour token once" {
    // Every Tokens field but the syntax palette, then every Controls field, then the 30 syntax
    // colours, in declaration order.
    const token_fields = @typeInfo(Tokens).@"struct".field_names;
    const fields = token_fields[0 .. token_fields.len - 1] ++
        @typeInfo(Controls).@"struct".field_names ++
        @typeInfo(Syntax).@"struct".field_names ++
        @typeInfo(Diagram).@"struct".field_names;
    try std.testing.expectEqual(fields.len, paint_count);
    inline for (@typeInfo(Paint).@"enum".field_names, 0..) |name, index| {
        try std.testing.expectEqualStrings(fields[index], name);
    }
    try std.testing.expectEqual(dark_controls.control_accent, palette(.dark)[@backingInt(Paint.control_accent)]);
    try std.testing.expectEqual(dark.fg_muted, palette(.dark)[@backingInt(Paint.fg_muted)]);
    try std.testing.expectEqual(dark.syntax.keyword, palette(.dark)[@backingInt(Paint.keyword)]);
    try std.testing.expectEqual(light.syntax.markup_inserted_bg, palette(.light)[@backingInt(Paint.markup_inserted_bg)]);
}

test "custom palette overrides one token and keeps the rest" {
    const changed = Rgba8{ .r = 1, .g = 2, .b = 3 };
    const p = paletteWith(.light, &.{.{ .paint = .bg_default, .color = changed }});
    try std.testing.expectEqual(changed, p[@intFromEnum(Paint.bg_default)]);
    try std.testing.expectEqual(light.fg_accent, p[@intFromEnum(Paint.fg_accent)]);
    try std.testing.expectEqual(palette(.light).len, p.len);
}
test "paintFor maps every section name and rejects cross-section names" {
    try std.testing.expectEqual(Paint.bg_default, paintFor(.root, "bg_default").?);
    try std.testing.expectEqual(Paint.control_accent, paintFor(.root, "control_accent").?);
    try std.testing.expectEqual(Paint.keyword, paintFor(.syntax, "keyword").?);
    try std.testing.expectEqual(Paint.diagram_node_fill, paintFor(.diagram, "node_fill").?);
    try std.testing.expectEqual(@as(?Paint, null), paintFor(.root, "keyword"));
    try std.testing.expectEqual(@as(?Paint, null), paintFor(.syntax, "bg_default"));
    try std.testing.expectEqual(@as(?Paint, null), paintFor(.diagram, "diagram_node_fill"));
}

/// Resolves the mode to a scheme. `system_scheme` is null when the desktop doesn't report one;
/// DESIGN §10 says unknown → light.
pub fn resolve(mode: Mode, system_scheme: ?Scheme) Scheme {
    return switch (mode) {
        .light => .light,
        .dark => .dark,
        .system => system_scheme orelse .light,
    };
}

test resolve {
    try std.testing.expectEqual(Scheme.dark, resolve(.system, .dark));
    try std.testing.expectEqual(Scheme.light, resolve(.system, null));
    try std.testing.expectEqual(Scheme.light, resolve(.light, .dark));
    try std.testing.expectEqual(Scheme.dark, resolve(.dark, .light));
}

/// Tokens whose CSS value we replace with GitHub.com's (ADR-025). The test checks that the pin
/// still has the gap each one fills, so an upstream fix shows up as a failure to clean up.
const overrides = [_]struct { css_name: []const u8, undefined_var: []const u8 }{
    .{ .css_name = "--color-prettylights-syntax-invalid-illegal-bg", .undefined_var = "--bgColor-danger-muted" },
};

/// The CSS custom property a field mirrors (see the module comment).
/// Call it at comptime.
fn cssName(comptime prefix: []const u8, comptime field: []const u8) []const u8 {
    {
        @setEvalBranchQuota(10_000);
        const top = [_]struct { []const u8, []const u8 }{
            .{ "bg_", "--bgColor-" }, .{ "fg_", "--fgColor-" }, .{ "border_", "--borderColor-" },
        };
        var head: []const u8 = prefix;
        var rest: []const u8 = field;
        if (std.mem.eql(u8, field, "focus_outline")) return "--focus-outlineColor";
        for (top) |pair| {
            if (prefix.len == 0 and std.mem.startsWith(u8, field, pair[0])) {
                head = pair[1];
                rest = field[pair[0].len..];
            }
        }
        var buf: [rest.len]u8 = rest[0..rest.len].*;
        for (&buf) |*c| {
            if (c.* == '_') c.* = '-';
        }
        const tail = buf;
        return head ++ &tail;
    }
}

fn byCssName(t: *const Tokens, name: []const u8) ?Rgba8 {
    inline for (@typeInfo(Tokens).@"struct".field_names) |field| {
        if (comptime std.mem.eql(u8, field, "syntax")) continue;
        if (std.mem.eql(u8, name, comptime cssName("", field))) return @field(t, field);
    }
    inline for (@typeInfo(Syntax).@"struct".field_names) |field| {
        if (std.mem.eql(u8, name, comptime cssName("--color-prettylights-syntax-", field))) return @field(t.syntax, field);
    }
    return null;
}

test cssName {
    try std.testing.expectEqualStrings("--fgColor-accent", comptime cssName("", "fg_accent"));
    try std.testing.expectEqualStrings("--borderColor-done-emphasis", comptime cssName("", "border_done_emphasis"));
    try std.testing.expectEqualStrings("--focus-outlineColor", comptime cssName("", "focus_outline"));
    try std.testing.expectEqualStrings("--color-prettylights-syntax-markup-inserted-bg", comptime cssName("--color-prettylights-syntax-", "markup_inserted_bg"));
}

test "the token tables match the pinned github-markdown-css" {
    const pinned_css = @import("pinned_css.zig");
    const token_count = @typeInfo(Tokens).@"struct".field_names.len - 1 + @typeInfo(Syntax).@"struct".field_names.len;
    const schemes = [_]struct { []const u8, *const Tokens }{ .{ "/*light */", &light }, .{ "/*dark */", &dark } };
    for (schemes) |scheme| {
        const block = try pinned_css.Block.find(scheme[0]);
        var seen: usize = 0;
        var it = block.properties();
        while (it.next()) |property| : (seen += 1) {
            const ours = byCssName(scheme[1], property.name) orelse {
                std.debug.print("{s} {s}: in the CSS but not in the table\n", .{ scheme[0], property.name });
                return error.TestUnexpectedResult;
            };
            switch (try block.color(property.name)) {
                .color => |css| if (!std.meta.eql(css, ours)) {
                    std.debug.print("{s} {s}: table {any}, CSS {any}\n", .{ scheme[0], property.name, ours, css });
                    return error.TestUnexpectedResult;
                },
                .undefined_var => |target| {
                    const listed = for (overrides) |o| {
                        if (std.mem.eql(u8, o.css_name, property.name) and std.mem.eql(u8, o.undefined_var, target)) break true;
                    } else false;
                    if (!listed) {
                        std.debug.print("{s} {s}: refers to undefined {s}\n", .{ scheme[0], property.name, target });
                        return error.TestUnexpectedResult;
                    }
                },
            }
        }
        // Every table field was matched by exactly one CSS property (names are unique per block).
        try std.testing.expectEqual(token_count, seen);
    }
}

test "the overrides still fill a gap in the pin" {
    const pinned_css = @import("pinned_css.zig");
    for ([_][]const u8{ "/*light */", "/*dark */" }) |marker| {
        const block = try pinned_css.Block.find(marker);
        for (overrides) |o| {
            const resolved = try block.color(o.css_name);
            try std.testing.expectEqualStrings(o.undefined_var, resolved.undefined_var);
        }
    }
}
