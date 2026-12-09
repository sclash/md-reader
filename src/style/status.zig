//! The status line's look (DESIGN §9, §17 `status_line`: the user's choice, M4 task 5a): one row
//! always shown at the window's bottom, Vim's `laststatus` + ruler in GitHub's colours. Left: the
//! open `:`/`/` line, a note or the mode message; right: the document's path, its flags and the
//! position (`Top`/`Bot`/`All`/`NN%`).
//!
//! Sizes are CSS px times the display scale (not the zoom: the status line is the reader's chrome,
//! as a browser's isn't zoomed with its page). Colours are the page's paints: Primer's
//! `canvas.subtle` background (`bg_muted`) under a `border.default` rule, `fg.default` text, the
//! right part `fg.muted`, errors (`E486: …`) `fg.danger` as Vim's `ErrorMsg`. The font is the
//! body family at Primer's `text-small` size (12 px).
const theme = @import("theme.zig");

pub const font_css_px: f32 = 12;
/// The row's height, its top rule included.
pub const height_css_px: f32 = 24;
pub const border_css_px: f32 = 1;
pub const padding_x_css_px: f32 = 8;
/// The least room between the left text and the right one.
pub const gap_css_px: f32 = 16;

pub const background: theme.Paint = .bg_muted;
pub const rule: theme.Paint = .border_default;
pub const text: theme.Paint = .fg_default;
pub const right_text: theme.Paint = .fg_muted;
pub const error_text: theme.Paint = .fg_danger;
/// `:ls`'s rows over the page (Vim's message rows, M4 task 5b, ADR-058): GitHub's `text-small`
/// line height per row, the status line's background and rule, and its "Press any key" prompt
/// in `fg.success` (Vim's `Question` is green).
pub const listing_row_css_px: f32 = 20;
pub const prompt_text: theme.Paint = .fg_success;
