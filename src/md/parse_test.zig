const std = @import("std");
const core = @import("core");
const limits = @import("limits");
const ir = @import("ir.zig");
const bridge = @import("bridge.zig");
const md_parse = @import("parse.zig");

const testing = std.testing;

const Case = struct {
    parse_arena: core.BoundedArena,
    ir_arena: core.BoundedArena,
    strings: core.BoundedArena,
    doc: ir.Doc,

    fn init(self: *Case, source: []const u8) !void {
        self.parse_arena = try core.BoundedArena.init(limits.parse_arena_bytes);
        errdefer self.parse_arena.deinit();
        self.ir_arena = try core.BoundedArena.init(limits.ir_arena_bytes);
        errdefer self.ir_arena.deinit();
        self.strings = try core.BoundedArena.init(limits.ir_strings_bytes);
        errdefer self.strings.deinit();
        const parsed = try md_parse.parse(testing.io, &self.parse_arena, source);
        self.doc = try bridge.buildWithFrontMatter(&self.ir_arena, &self.strings, source, parsed.tree, parsed.front_matter);
    }

    fn deinit(self: *Case) void {
        self.doc.deinit();
        self.strings.deinit();
        self.ir_arena.deinit();
        self.parse_arena.deinit();
    }
};

test "md.parse: frontmatter becomes one front_matter subtree and masks cmark's YAML output" {
    const source = "---\ntitle: Test\n---\n\n# Heading\n\nBody.\n";
    var case: Case = undefined;
    try case.init(source);
    defer case.deinit();
    const doc = &case.doc;
    try testing.expectEqualSlices(ir.BlockKind, &.{
        .document, .front_matter, .row, .cell, .cell, .heading, .paragraph,
    }, doc.blocks.items(.kind));
    const fm = doc.blocks.get(1);
    try testing.expectEqual(@as(u32, 1), fm.attr);
    try testing.expectEqual(@as(u32, 0), fm.src_start);
    try testing.expectEqualStrings("---", source[fm.src_end - 3 .. fm.src_end]);
    const key = doc.blocks.get(3);
    const value = doc.blocks.get(4);
    try testing.expectEqualStrings("title", doc.runText(key.run_start));
    try testing.expectEqualStrings("Test", doc.runText(value.run_start));
    try testing.expectEqualStrings("Heading", doc.runText(doc.blocks.get(5).run_start));
}

test "md.parse: heading offsets after frontmatter match the original source" {
    const source = "---\ntitle: \xff\n---\n\n# H\n";
    var case: Case = undefined;
    try case.init(source);
    defer case.deinit();
    const doc = &case.doc;
    const heading = doc.blocks.get(5);
    try testing.expectEqual(@as(u32, @intCast(std.mem.indexOf(u8, source, "# H").?)), heading.src_start);
}

test "md.parse: malformed frontmatter falls back to ordinary Markdown" {
    const source = "---\nnot a pair\n---\n";
    var case: Case = undefined;
    try case.init(source);
    defer case.deinit();
    const doc = &case.doc;
    try testing.expect(std.mem.indexOfScalar(ir.BlockKind, doc.blocks.items(.kind), .front_matter) == null);
    try testing.expect(std.mem.indexOfScalar(ir.BlockKind, doc.blocks.items(.kind), .hr) != null);
}

test "md.parse: multi-line frontmatter value emits text and hard-break runs" {
    const source =
        "---\nmetadata:\n  openclaw:\n    emoji: 🧵\n    os:\n      - darwin\n      - linux\n---\n\nBody\n";
    var case: Case = undefined;
    try case.init(source);
    defer case.deinit();
    const doc = &case.doc;
    const value = doc.blocks.get(4);
    const kinds = doc.runs.items(.kind)[value.run_start..][0..value.run_len];
    try testing.expectEqualSlices(ir.RunKind, &.{
        .text, .hard_break, .text, .hard_break, .text, .hard_break, .text, .hard_break, .text,
    }, kinds);
    try testing.expectEqualStrings("openclaw:", doc.runText(value.run_start));
    try testing.expectEqualStrings("  emoji: 🧵", doc.runText(value.run_start + 2));
    try testing.expectEqualStrings("    - darwin", doc.runText(value.run_start + 6));
}
