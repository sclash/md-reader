//! Layout (DESIGN §6): the IR → boxes, rects and laid-out text in physical 1/64 px, with Chrome's
//! rounding. Pure data plane: `app/` decides when to lay out, `render/` draws the result.
pub const units = @import("units.zig");
pub const Units = units.Units;
pub const inline_text = @import("inline.zig");
pub const document = @import("document.zig");
pub const fragments = @import("fragments.zig");
pub const decoration = @import("decoration.zig");
pub const marker = @import("marker.zig");
pub const images = @import("images.zig");
pub const syntax = @import("syntax.zig");
pub const Document = document.Document;
pub const Page = @import("page.zig").Page;
pub const dump = @import("dump.zig");
pub const search = @import("search.zig");
pub const hints = @import("hints.zig");
pub const caret = @import("caret.zig");
pub const selection = @import("selection.zig");
pub const yank = @import("yank.zig");
pub const status = @import("status.zig");
pub const tab_bar = @import("tab_bar.zig");

test {
    _ = units;
    _ = inline_text;
    _ = document;
    _ = fragments;
    _ = decoration;
    _ = marker;
    _ = images;
    _ = syntax;
    _ = @import("page.zig");
    _ = @import("table.zig");
    _ = dump;
    _ = search;
    _ = hints;
    _ = caret;
    _ = selection;
    _ = yank;
    _ = status;
    _ = tab_bar;
    _ = @import("layout_test.zig");
}
