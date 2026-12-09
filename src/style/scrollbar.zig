//! The overlay thumb of a wide table or code block scrolled sideways (DESIGN §17 `code_scrollbar`,
//! M4 task 3b): macOS's overlay scroller, as GitHub shows on macOS (ADR-029: Chrome on Linux
//! would add a 15 px classic bar instead). Never layout space: it is drawn over the container's
//! bottom edge (a code block's 16 px padding, a table's last row) while the container is focused
//! by h-scroll mode or scrolled.
const theme = @import("theme.zig");

/// Thickness and inset from the container's bottom and side edges, in CSS px.
pub const thickness_css_px: f32 = 7;
pub const margin_css_px: f32 = 2;
/// 50 % black on light, 50 % white on dark (macOS's overlay knob).
pub const thumb_light = theme.Rgba8{ .r = 0, .g = 0, .b = 0, .a = 128 };
pub const thumb_dark = theme.Rgba8{ .r = 255, .g = 255, .b = 255, .a = 128 };
