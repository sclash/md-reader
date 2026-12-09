//! Style: GitHub light/dark tokens, typography and box metrics, and the prettylights syntax
//! palette (DESIGN §6, §10), transcribed from the pinned github-markdown-css with the GitHub.com
//! overrides of ADR-025. Pure data plane: no I/O, no policy.
pub const theme = @import("theme.zig");
pub const metrics = @import("metrics.zig");
pub const hint = @import("hint.zig");

test {
    _ = theme;
    _ = metrics;
    _ = hint;
    _ = @import("pinned_css.zig");
}
