//! Markdown parsing (DESIGN §4): the cmark-gfm bridge and the passes over our IR.
//! Data plane: pure functions over explicit inputs. `cmark.zig` is the only importer of
//! `c_cmark`; no cmark type leaves it.
pub const cmark = @import("cmark.zig");
pub const ir = @import("ir.zig");
pub const bridge = @import("bridge.zig");
pub const emoji = @import("emoji.zig");
pub const vs16 = @import("vs16.zig");
pub const html = @import("html.zig");
pub const passes = @import("passes.zig");
pub const slug = @import("slug.zig");
pub const dump = @import("dump.zig");
pub const debug_html = @import("debug_html.zig");
pub const frontmatter = @import("frontmatter.zig");
pub const parse = @import("parse.zig");
pub const incremental = @import("incremental.zig");

test {
    _ = cmark;
    _ = ir;
    _ = bridge;
    _ = emoji;
    _ = vs16;
    _ = html;
    _ = passes;
    _ = slug;
    _ = @import("passes_test.zig");
    _ = dump;
    _ = debug_html;
    _ = @import("bridge_test.zig");
    _ = frontmatter;
    _ = @import("frontmatter_test.zig");
    _ = parse;
    _ = @import("parse_test.zig");
    _ = incremental;
    _ = @import("incremental_test.zig");
    _ = @import("dump_test.zig");
    _ = @import("spec_test.zig");
}