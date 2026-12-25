//! The Markdown parse pipeline (DESIGN §4.2): detect leading YAML frontmatter, feed cmark a
//! same-length masked copy when present, and return the tree plus the parsed metadata for the
//! bridge. Pure over explicit inputs; all allocations go in `parse_arena`, which the tree borrows.
const std = @import("std");
const core = @import("core");
const cmark = @import("cmark.zig");
const frontmatter = @import("frontmatter.zig");

pub const Parsed = struct {
    tree: cmark.Tree,
    front_matter: ?frontmatter.Parsed,
};

pub fn parse(io: std.Io, parse_arena: *core.BoundedArena, source: []const u8) error{ArenaCapacity}!Parsed {
    const front_matter = try frontmatter.parse(source, parse_arena);
    const input = if (front_matter) |parsed| parsed.masked else source;
    const tree = try cmark.parse(io, parse_arena, input);
    return .{ .tree = tree, .front_matter = front_matter };
}
