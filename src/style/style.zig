//! Style: GitHub light/dark tokens, typography and box metrics, and the prettylights syntax
//! palette (DESIGN §6, §10), transcribed from the pinned github-markdown-css with the GitHub.com
//! overrides of ADR-025. Pure data plane: no I/O, no policy.
pub const theme = @import("theme.zig");
pub const metrics = @import("metrics.zig");
pub const hint = @import("hint.zig");
pub const scrollbar = @import("scrollbar.zig");
pub const status = @import("status.zig");
pub const tab_bar = @import("tab_bar.zig");

test {
    _ = theme;
    _ = metrics;
    _ = hint;
    _ = scrollbar;
    _ = status;
    _ = tab_bar;
    _ = @import("pinned_css.zig");
}
