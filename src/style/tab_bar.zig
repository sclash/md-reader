//! The tab bar's look (DESIGN §9, §17 `tab_bar_look`: the user's choice, M4 task 5c): GitHub's
//! UnderlineNav, the row of a repository's tabs, as a row at the window's top shown only with two
//! or more tabs. Labels packed left at their natural width, each with Primer's item padding and
//! gap; the active one in `fg.default` and semibold (GitHub's 600, the body's bold face) over a
//! 2 px underline in Primer's `underlineNav-borderColor-active`, rounded at its ends; the others
//! `fg.muted`. A `border.default` rule closes the row under the labels.
//!
//! Sizes are CSS px times the display scale, never zoomed (chrome, as the status line): the row is
//! the status line's height and font, so the window's chrome reads as one system.
const theme = @import("theme.zig");

pub const font_css_px: f32 = 12;
/// The row's height, its bottom rule included.
pub const height_css_px: f32 = 24;
pub const border_css_px: f32 = 1;
/// From the window's left edge to the first item.
pub const padding_x_css_px: f32 = 8;
/// Primer's `.UnderlineNav-item` padding (`0 8px`) and the list's `gap: 8px`.
pub const item_padding_x_css_px: f32 = 8;
pub const item_gap_css_px: f32 = 8;
/// Primer's active indicator: 2 px, `border-radius: 6px` (a pill at 2 px), the item's width, its
/// bottom on the row's rule.
pub const underline_css_px: f32 = 2;
pub const underline_radius_css_px: f32 = 6;

pub const background: theme.Paint = .bg_default;
pub const rule: theme.Paint = .border_default;
pub const active_text: theme.Paint = .fg_default;
pub const text: theme.Paint = .fg_muted;
/// `--underlineNav-borderColor-active` in @primer/primitives 11.10.1's light and dark themes
/// (GitHub's coral: `#fd8c73`, `#f78166`).
pub const underline_light = theme.Rgba8{ .r = 0xfd, .g = 0x8c, .b = 0x73, .a = 0xff };
pub const underline_dark = theme.Rgba8{ .r = 0xf7, .g = 0x81, .b = 0x66, .a = 0xff };
