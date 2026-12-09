//! Hint labels' alphabet and look (DESIGN §9, §17): Vimium's, the user's choice (M4 task 3). The
//! same in both themes. Transcribed from Vimium's `content_scripts/vimium.css`
//! (`div.internal-vimium-hint-marker` and its `span`):
//!
//! ```css
//! font-size: 11px; padding: 1px 3px 0px 3px; border: solid 1px #c38a22; border-radius: 3px;
//! background: linear-gradient(to bottom, #fff785 0%, #ffc542 100%);
//! box-shadow: 0px 3px 7px 0px rgba(0, 0, 0, 0.3);
//! span { color: #302505; font-weight: bold; font-family: Helvetica, Arial, sans-serif; }
//! .matchingCharacter { color: #d4ac3a; }
//! ```
//!
//! Vimium places the marker at its element's first client rect's top-left, moved by (−1, −1)
//! (`top: -1px; left: -1px`), and upper-cases the label in JavaScript. Helvetica/Arial aren't in
//! the pinned fonts: the label uses the body family's bold face (Noto Sans), as GitHub's stack
//! resolves `sans-serif`. Its `text-shadow` (a 1 px white halo below) is left out.
const theme = @import("theme.zig");

/// DESIGN §17 (user-owned): Vimium's default home-row-first alphabet. Lowercase: typed keys
/// match it; labels draw it upper-cased.
pub const alphabet = "fjdkslaghrueiwoqp";

pub const font_css_px: f32 = 11;
pub const padding_top_css_px: f32 = 1;
pub const padding_x_css_px: f32 = 3;
pub const padding_bottom_css_px: f32 = 0;
pub const border_css_px: f32 = 1;
pub const radius_css_px: f32 = 3;
/// Where the marker's border box sits from its target's corner.
pub const offset_css_px: f32 = -1;

pub const gradient_top = theme.Rgba8{ .r = 0xff, .g = 0xf7, .b = 0x85 };
pub const gradient_bottom = theme.Rgba8{ .r = 0xff, .g = 0xc5, .b = 0x42 };
pub const border = theme.Rgba8{ .r = 0xc3, .g = 0x8a, .b = 0x22 };
pub const text = theme.Rgba8{ .r = 0x30, .g = 0x25, .b = 0x05 };
/// The keys typed so far, in the labels they still match.
pub const typed_text = theme.Rgba8{ .r = 0xd4, .g = 0xac, .b = 0x3a };
pub const shadow = theme.Rgba8{ .r = 0, .g = 0, .b = 0, .a = 77 }; // rgba(0, 0, 0, 0.3)
pub const shadow_y_css_px: f32 = 3;
pub const shadow_blur_css_px: f32 = 7;

comptime {
    for (alphabet) |char| if (char < 'a' or char > 'z') @compileError("hint alphabet: lowercase ASCII letters only");
}
