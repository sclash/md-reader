//! Render data plane: draw lists, glyph quads from laid-out text, and headless PNG output. Pure:
//! GPU submission lives in platform/gpu.zig, so nothing here touches SDL (ADR-015).
pub const png = @import("png.zig");
pub const draw_list = @import("draw_list.zig");
pub const DrawList = draw_list.DrawList;
pub const text_draw = @import("text_draw.zig");
pub const block_draw = @import("block_draw.zig");
pub const hint_draw = @import("hint_draw.zig");
pub const status_draw = @import("status_draw.zig");
pub const tab_bar_draw = @import("tab_bar_draw.zig");

test {
    _ = png;
    _ = draw_list;
    _ = text_draw;
    _ = block_draw;
    _ = hint_draw;
    _ = status_draw;
    _ = tab_bar_draw;
}
