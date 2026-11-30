//! Style: GitHub light/dark tokens, typography metrics and the prettylights syntax palette
//! (DESIGN §10). Pure data plane: no I/O, no policy. M0 has only the canvas colour.
pub const theme = @import("theme.zig");

test {
    _ = theme;
}
