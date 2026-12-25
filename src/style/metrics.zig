//! Type and box metrics of GitHub's Markdown look (DESIGN §6), transcribed from the pinned
//! github-markdown-css (`theme.css_version`) plus the GitHub.com overrides of ADR-025.
//!
//! Values keep their CSS units, named by suffix: `_px` is a CSS px at 1× (`rem` resolved against
//! 16 px), `_em` is relative to the element's own font size, a bare ratio (`line_height`) multiplies
//! the font size. Layout resolves them at the display scale. They can't be pre-resolved, because the
//! em base changes with context: `li + li` is 4 px in the body, 3 px in the 12 px footnotes, and
//! code inside an h1 is 32 px with 6.4 px side padding.
//!
//! Every value is checked against the pin by the test at the end (`transcribed`), so a pin bump
//! names whatever changed. Colours live in `theme.zig`; the comments name the token each box uses.
//! Chrome UA defaults that GitHub doesn't override are marked "UA" (measured in Chromium 158).
const std = @import("std");

/// `--base-text-weight-*`.
pub const weight = struct {
    pub const normal = 400;
    pub const medium = 500;
    pub const semibold = 600;
};

/// The `.markdown-body` wrapper from github-markdown-css's readme ("GitHub uses 980px width and
/// 45px padding, and 15px padding for mobile"); not in the stylesheet itself.
pub const page = struct {
    pub const width_px_max = 980;
    pub const padding_px = 45;
    pub const padding_narrow_px = 15;
    /// Windows at most this wide use `padding_narrow_px` (`@media (max-width: 767px)`).
    pub const narrow_width_px_max = 767;
    /// `min-width: 200px` of the wrapper (`layout/page.zig`); configurable in the range
    /// `limits.layout_page_min_width_px_min`..`layout_page_min_width_px_max`.
    pub const min_width_px = 200;
};

/// `fg_default` on `bg_default`, `font-weight: 400`.
pub const body = struct {
    pub const size_px = 16;
    pub const line_height = 1.5;
};

/// `margin-bottom` of p, blockquote, ul, ol, dl, table, details, alerts and code blocks
/// (`.highlight`); every block's margin-top is 0. The first child's top and the last child's bottom
/// margin are zeroed in the document, blockquotes and alerts (`>:first-child`, `>:last-child`).
pub const block = struct {
    pub const margin_bottom_px = 16;
};

/// Math (DESIGN §12): display math keeps the surrounding text's em — `\displaystyle` changes
/// fractions, limits and spacing, not the glyph size. GitHub's MathJax then uses `matchFontHeight`:
/// the math font is scaled so its x-height matches the surrounding text's, measured from the two
/// faces (ADR-080). The bounds keep a broken face metric from blowing the size up.
pub const math = struct {
    pub const display_scale: f32 = 1.0;
    pub const x_height_ratio_min: f32 = 0.75;
    pub const x_height_ratio_max: f32 = 1.75;
    /// MathJax's display container pads `.3em` above and below (the surrounding text's em).
    pub const display_padding_em: f32 = 0.3;
};

/// Weight 600. h6 text is `fg_muted`; h1/h2 have a 1 px `border_muted` rule under their padding.
pub const heading = struct {
    /// h1 … h6.
    pub const size_em = [6]f32{ 2, 1.5, 1.25, 1, 0.875, 0.85 };
    pub const line_height = 1.25;
    pub const margin_top_px = 24;
    pub const margin_bottom_px = 16;
    /// h1 and h2 only.
    pub const padding_bottom_em = 0.3;
    pub const rule_px = 1;
    /// Code inside a heading keeps the heading's size (`font-size: inherit`).
    pub const code_padding_x_em = 0.2;
};

/// `code` outside `pre`: `bg_neutral_muted`, monospace stack.
pub const code_inline = struct {
    pub const size_em = 0.85;
    pub const padding_y_em = 0.2;
    pub const padding_x_em = 0.4;
    pub const radius_px = 6;
};

/// `pre`: `bg_muted`, `fg_default`, no wrapping, horizontal scroll (DESIGN §6).
pub const code_block = struct {
    pub const size_em = 0.85;
    pub const line_height = 1.45;
    pub const padding_px = 16;
    pub const radius_px = 6;
    /// `tab-size`: CSS's initial value (neither the pinned CSS nor GitHub.com sets it); measured
    /// in Chromium as stops every 8 spaces (64 px at 1×).
    pub const tab_size = 8;
};

/// `kbd`: `bg_muted`, 1 px `border_neutral_muted` border plus a 1 px inset bottom shadow of the
/// same colour, monospace stack, `vertical-align: middle`.
pub const kbd = struct {
    pub const size_px = 11;
    pub const line_height_px = 10;
    pub const padding_px = 4;
    pub const border_px = 1;
    pub const shadow_px = 1;
    pub const radius_px = 6;
};

/// `summary`: `display: list-item` with Chrome's `disclosure-closed` marker inside the content
/// box. Measured at 1×: the text starts 16.9375 px after the summary's left edge (the marker's
/// advance in the pinned body font; §18 records the scale-dependent rounding).
pub const summary = struct {
    pub const marker_em = 16.9375 / 16.0;
    /// The drawn triangle (three bars): its box, each bar's thickness, and the inset from the
    /// summary's left edge into the marker space.
    pub const marker_size_px: f32 = 8;
    pub const marker_bar_px: f32 = 2;
    pub const marker_left_px: f32 = 5;
};

/// `sup` / `sub`: `line-height: 0`, so they never grow the line box.
pub const script = struct {
    pub const size_em = 0.75;
    pub const sup_raise_em = 0.5;
    pub const sub_lower_em = 0.25;
};

/// `fg_muted` text, `border_default` left border.
pub const blockquote = struct {
    pub const padding_x_em = 1;
    pub const border_left_em = 0.25;
};

/// GFM alerts: left border and title colour per kind (`border_*_emphasis`, `fg_*`). The title is a
/// flex row (octicon, gap, label) with a paragraph's 16 px bottom margin.
pub const alert = struct {
    pub const padding_y_px = 8;
    pub const padding_x_px = 16;
    pub const border_left_em = 0.25;
    pub const title_weight = weight.medium;
    pub const title_line_height = 1;
    pub const icon_px = 16;
    pub const icon_gap_px = 8;
};

/// Bullets (UA): disc, circle, then square. Numbers: decimal; an `ol` inside another list is
/// lower-roman, inside two lists lower-alpha.
pub const list = struct {
    pub const indent_em = 2;
    /// `li + li`.
    pub const item_gap_em = 0.25;
    /// `.task-list-item + .task-list-item` (a px value: differs from `item_gap_em` in footnotes).
    pub const task_item_gap_px = 4;
    /// `li > p`: loose list items.
    pub const paragraph_margin_top_px = 16;
};

/// Task-list checkbox: 13×13 px (UA), `vertical-align: middle`, pulled into the indent.
pub const checkbox = struct {
    pub const size_px = 13;
    pub const margin_left_em = -1.4;
    pub const margin_right_em = 0.2;
    pub const margin_bottom_em = 0.25;
};

/// Filled with `border_default`, no border.
pub const hr = struct {
    /// GitHub.com: 1 px. The pin says `.25em` (ADR-025).
    pub const height_px = 1;
    pub const margin_y_px = 24;
};

/// Rows alternate `bg_default` / `bg_muted` (even rows); cell borders `border_default`, each row's
/// top border `border_muted` (collapsed). Header cells: weight 600, centred unless the column has an
/// alignment (UA `th { text-align: center }`). `font-variant: tabular-nums`. Wider than the content
/// box → horizontal scroll (`display: block; overflow: auto`).
pub const table = struct {
    pub const cell_padding_y_px = 6;
    pub const cell_padding_x_px = 13;
    pub const border_px = 1;
};

/// The footnotes section: `fg_muted`, a 1 px `border_default` top rule, references drawn `[n]`.
pub const footnotes = struct {
    pub const size_px = 12;
    pub const rule_px = 1;
    pub const list_indent_px = 16;
    /// `.footnotes ol ul`: an inline-block (shrink-wrapped, its margins never collapse), indented
    /// and pushed down 1rem.
    pub const bullet_list_indent_px = 16;
    pub const bullet_list_margin_top_px = 16;
};

/// The placeholder and broken-image box (§17 `image_placeholder`, `image_broken`; M5 task 1b):
/// `bg_muted` (canvas-subtle), a 1 px border, a 6 px radius and 6 px of padding around the label.
/// The broken box's border is `border_danger_emphasis`.
pub const image_placeholder = struct {
    pub const padding_px = 6;
    pub const radius_px = 6;
    pub const border_px = 1;
};

/// `fg_accent`.
pub const link = struct {
    /// GitHub.com underlines Markdown links (ADR-025); the pin doesn't.
    pub const underline = true;
    pub const underline_offset_px = 3.2;
};

/// Emoji GitHub wraps in `<g-emoji>`: only sequences with VS16 (U+FE0F), like ☺️ ✈️ ⚠️. Other emoji
/// are plain text at the surrounding size.
pub const g_emoji = struct {
    /// GitHub.com: 1.25em. The pin says 1em (ADR-025).
    pub const size_em = 1.25;
    pub const line_height = 1;
    pub const baseline_shift_em = -0.075;
};

/// Frontmatter metadata card (mdr's own §17 look, not from the pinned CSS): a compact
/// `bg_muted` card with a 1 px `border_default` border and 6 px radius around two columns.
pub const front_matter = struct {
    pub const padding_x_px: f32 = 16;
    pub const padding_y_px: f32 = 12;
    pub const row_gap_px: f32 = 8;
    pub const column_gap_px: f32 = 16;
    pub const border_px: f32 = 1;
    pub const radius_px: f32 = 6;
    pub const key_max_fraction: f32 = 0.4;
};

/// The declaration each value above comes from: `.{ selector, declaration }`. The selector is one
/// of the rule's comma-separated selectors. Where several rules set the property, this is the one
/// that wins the cascade (the later rule of equal specificity).
const transcribed = [_][2][]const u8{
    .{ ".markdown-body", "--base-text-weight-normal: 400" },
    .{ ".markdown-body", "--base-text-weight-medium: 500" },
    .{ ".markdown-body", "--base-text-weight-semibold: 600" },
    .{ ".markdown-body", "--base-size-4: 0.25rem" },
    .{ ".markdown-body", "--base-size-8: 0.5rem" },
    .{ ".markdown-body", "--base-size-16: 1rem" },
    .{ ".markdown-body", "--base-size-24: 1.5rem" },
    .{ ".markdown-body", "font-size: 16px" },
    .{ ".markdown-body", "line-height: 1.5" },
    .{ ".markdown-body p", "margin-bottom: var(--base-size-16)" },
    .{ ".markdown-body .highlight", "margin-bottom: var(--base-size-16)" },
    .{ ".markdown-body>*:first-child", "margin-top: 0 !important" },
    .{ ".markdown-body>*:last-child", "margin-bottom: 0 !important" },
    .{ ".markdown-body h1", "font-size: 2em" },
    .{ ".markdown-body h2", "font-size: 1.5em" },
    .{ ".markdown-body h3", "font-size: 1.25em" },
    .{ ".markdown-body h4", "font-size: 1em" },
    .{ ".markdown-body h5", "font-size: .875em" },
    .{ ".markdown-body h6", "font-size: .85em" },
    .{ ".markdown-body h6", "color: var(--fgColor-muted)" },
    .{ ".markdown-body h1", "line-height: 1.25" },
    .{ ".markdown-body h1", "margin-top: var(--base-size-24)" },
    .{ ".markdown-body h1", "margin-bottom: var(--base-size-16)" },
    .{ ".markdown-body h1", "font-weight: var(--base-text-weight-semibold, 600)" },
    .{ ".markdown-body h1", "padding-bottom: .3em" },
    .{ ".markdown-body h1", "border-bottom: 1px solid var(--borderColor-muted)" },
    .{ ".markdown-body h2", "padding-bottom: .3em" },
    .{ ".markdown-body h2", "border-bottom: 1px solid var(--borderColor-muted)" },
    .{ ".markdown-body h1 code", "padding: 0 .2em" },
    .{ ".markdown-body h1 code", "font-size: inherit" },
    .{ ".markdown-body code", "font-size: 85%" },
    .{ ".markdown-body code", "padding: .2em .4em" },
    .{ ".markdown-body code", "border-radius: 6px" },
    .{ ".markdown-body code", "background-color: var(--bgColor-neutral-muted)" },
    .{ ".markdown-body pre", "font-size: 85%" },
    .{ ".markdown-body pre", "line-height: 1.45" },
    .{ ".markdown-body pre", "padding: var(--base-size-16)" },
    .{ ".markdown-body pre", "border-radius: 6px" },
    .{ ".markdown-body pre", "background-color: var(--bgColor-muted)" },
    .{ ".markdown-body pre code", "font-size: 100%" },
    .{ ".markdown-body kbd", "padding: var(--base-size-4)" },
    .{ ".markdown-body kbd", "line-height: 10px" },
    .{ ".markdown-body kbd", "border: solid 1px var(--borderColor-neutral-muted)" },
    .{ ".markdown-body kbd", "border-radius: 6px" },
    .{ ".markdown-body kbd", "box-shadow: inset 0 -1px 0 var(--borderColor-neutral-muted)" },
    .{ ".markdown-body kbd", "background-color: var(--bgColor-muted)" },
    .{ ".markdown-body kbd", "vertical-align: middle" },
    .{ ".markdown-body sup", "font-size: 75%" },
    .{ ".markdown-body sup", "line-height: 0" },
    .{ ".markdown-body sup", "top: -0.5em" },
    .{ ".markdown-body sub", "bottom: -0.25em" },
    .{ ".markdown-body blockquote", "padding: 0 1em" },
    .{ ".markdown-body blockquote", "color: var(--fgColor-muted)" },
    .{ ".markdown-body blockquote", "border-left: .25em solid var(--borderColor-default)" },
    .{ ".markdown-body .markdown-alert", "padding: var(--base-size-8) var(--base-size-16)" },
    .{ ".markdown-body .markdown-alert", "margin-bottom: var(--base-size-16)" },
    .{ ".markdown-body .markdown-alert", "border-left: .25em solid var(--borderColor-default)" },
    .{ ".markdown-body .markdown-alert .markdown-alert-title", "font-weight: var(--base-text-weight-medium, 500)" },
    .{ ".markdown-body .markdown-alert .markdown-alert-title", "line-height: 1" },
    .{ ".markdown-body .mr-2", "margin-right: var(--base-size-8, 8px) !important" },
    .{ ".markdown-body .markdown-alert.markdown-alert-note", "border-left-color: var(--borderColor-accent-emphasis)" },
    .{ ".markdown-body .markdown-alert.markdown-alert-note .markdown-alert-title", "color: var(--fgColor-accent)" },
    .{ ".markdown-body .markdown-alert.markdown-alert-tip", "border-left-color: var(--borderColor-success-emphasis)" },
    .{ ".markdown-body .markdown-alert.markdown-alert-tip .markdown-alert-title", "color: var(--fgColor-success)" },
    .{ ".markdown-body .markdown-alert.markdown-alert-important", "border-left-color: var(--borderColor-done-emphasis)" },
    .{ ".markdown-body .markdown-alert.markdown-alert-important .markdown-alert-title", "color: var(--fgColor-done)" },
    .{ ".markdown-body .markdown-alert.markdown-alert-warning", "border-left-color: var(--borderColor-attention-emphasis)" },
    .{ ".markdown-body .markdown-alert.markdown-alert-warning .markdown-alert-title", "color: var(--fgColor-attention)" },
    .{ ".markdown-body .markdown-alert.markdown-alert-caution", "border-left-color: var(--borderColor-danger-emphasis)" },
    .{ ".markdown-body .markdown-alert.markdown-alert-caution .markdown-alert-title", "color: var(--fgColor-danger)" },
    .{ ".markdown-body ul", "padding-left: 2em" },
    .{ ".markdown-body ol ol", "list-style-type: lower-roman" },
    .{ ".markdown-body ul ol", "list-style-type: lower-roman" },
    .{ ".markdown-body ul ul ol", "list-style-type: lower-alpha" },
    .{ ".markdown-body ol ol ol", "list-style-type: lower-alpha" },
    .{ ".markdown-body li+li", "margin-top: .25em" },
    .{ ".markdown-body li>p", "margin-top: var(--base-size-16)" },
    .{ ".markdown-body .task-list-item", "list-style-type: none" },
    .{ ".markdown-body .task-list-item+.task-list-item", "margin-top: var(--base-size-4)" },
    .{ ".markdown-body .task-list-item-checkbox", "margin: 0 .2em .25em -1.4em" },
    .{ ".markdown-body .task-list-item-checkbox", "vertical-align: middle" },
    .{ ".markdown-body hr", "margin: var(--base-size-24) 0" },
    .{ ".markdown-body hr", "background-color: var(--borderColor-default)" },
    .{ ".markdown-body table", "font-variant: tabular-nums" },
    .{ ".markdown-body table", "overflow: auto" },
    .{ ".markdown-body table th", "font-weight: var(--base-text-weight-semibold, 600)" },
    .{ ".markdown-body table td", "padding: 6px 13px" },
    .{ ".markdown-body table td", "border: 1px solid var(--borderColor-default)" },
    .{ ".markdown-body table tr", "background-color: var(--bgColor-default)" },
    .{ ".markdown-body table tr", "border-top: 1px solid var(--borderColor-muted)" },
    .{ ".markdown-body table tr:nth-child(2n)", "background-color: var(--bgColor-muted)" },
    .{ ".markdown-body .footnotes", "font-size: 12px" },
    .{ ".markdown-body .footnotes", "color: var(--fgColor-muted)" },
    .{ ".markdown-body .footnotes", "border-top: 1px solid var(--borderColor-default)" },
    .{ ".markdown-body .footnotes ol", "padding-left: var(--base-size-16)" },
    .{ ".markdown-body .footnotes ol ul", "display: inline-block" },
    .{ ".markdown-body .footnotes ol ul", "padding-left: var(--base-size-16)" },
    .{ ".markdown-body .footnotes ol ul", "margin-top: var(--base-size-16)" },
    .{ ".markdown-body [data-footnote-ref]::before", "content: \"[\"" },
    .{ ".markdown-body [data-footnote-ref]::after", "content: \"]\"" },
    .{ ".markdown-body a", "color: var(--fgColor-accent)" },
    .{ ".markdown-body a", "text-underline-offset: .2rem" },
    .{ ".markdown-body g-emoji", "line-height: 1" },
    .{ ".markdown-body g-emoji", "vertical-align: -0.075em" },
};

/// What the pin says where ADR-025 follows GitHub.com instead. Checked so an upstream change shows
/// up as a failure: the override may then be redundant.
const overridden = [_][2][]const u8{
    .{ ".markdown-body hr", "height: .25em" },
    .{ ".markdown-body a", "text-decoration: none" },
    .{ ".markdown-body g-emoji", "font-size: 1em" },
};

test "the metrics match the pinned github-markdown-css" {
    const pinned_css = @import("pinned_css.zig");
    var missing: usize = 0;
    for (transcribed ++ overridden) |pair| {
        if (!pinned_css.hasDeclaration(pair[0], pair[1])) {
            std.debug.print("pinned CSS has no `{s} {{ {s} }}`\n", .{ pair[0], pair[1] });
            missing += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), missing);
}

test "metrics resolve to the sizes Chromium computes" {
    // Spot checks against Chromium 158 computed styles of GitHub's HTML (ADR-025 probe).
    try std.testing.expectApproxEqAbs(@as(f32, 13.6), body.size_px * code_block.size_em, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 19.72), body.size_px * code_block.size_em * code_block.line_height, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 9.6), body.size_px * heading.size_em[0] * heading.padding_bottom_em, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 2.72), body.size_px * code_inline.size_em * code_inline.padding_y_em, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, -22.4), body.size_px * checkbox.margin_left_em, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 3), footnotes.size_px * list.item_gap_em, 1e-4);
}
