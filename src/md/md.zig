//! Markdown parsing (DESIGN §4): the cmark-gfm bridge and the passes over our IR.
//! Data plane: pure functions over explicit inputs. `cmark.zig` is the only importer of
//! `c_cmark`; no cmark type leaves it.
pub const cmark = @import("cmark.zig");
pub const ir = @import("ir.zig");
pub const bridge = @import("bridge.zig");
pub const dump = @import("dump.zig");
pub const debug_html = @import("debug_html.zig");

test {
    _ = cmark;
    _ = ir;
    _ = bridge;
    _ = dump;
    _ = debug_html;
    _ = @import("bridge_test.zig");
    _ = @import("dump_test.zig");
}