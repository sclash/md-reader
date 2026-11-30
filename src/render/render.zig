//! Render data plane: draw lists (M1) and headless PNG output. Pure: GPU submission lives in
//! platform/gpu.zig, so nothing here touches SDL (ADR-015).
pub const png = @import("png.zig");

test {
    _ = png;
}
