//! `zig build ir-dump -- <file.md> [--html]`: parse + bridge a document and print its IR text
//! dump (default) or debug HTML. Dev-only, never shipped — makes the bridge output reviewable.
const std = @import("std");
const core = @import("core");
const limits = @import("limits");
const md = @import("md");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2 or args.len > 3 or (args.len == 3 and !std.mem.eql(u8, args[2], "--html"))) {
        std.debug.print("usage: ir-dump <file.md> [--html]\n", .{});
        std.process.exit(2);
    }
    const source = std.Io.Dir.cwd().readFileAlloc(io, args[1], arena, .limited(limits.doc_bytes_max)) catch |err| {
        std.debug.print("ir-dump: cannot read {s}: {t}\n", .{ args[1], err });
        std.process.exit(2);
    };

    var parse_arena = try core.BoundedArena.init(limits.parse_arena_bytes);
    defer parse_arena.deinit();
    var ir_arena = try core.BoundedArena.init(limits.ir_arena_bytes);
    defer ir_arena.deinit();
    var strings = try core.BoundedArena.init(limits.ir_strings_bytes);
    defer strings.deinit();

    md.cmark.registerExtensions();
    const parsed = try md.parse.parse(io, &parse_arena, source);
    var doc = try md.bridge.buildWithFrontMatter(&ir_arena, &strings, source, parsed.tree, parsed.front_matter);
    defer doc.deinit();

    var buffer: [4096]u8 = undefined;
    var file_writer = std.Io.File.Writer.init(.stdout(), io, &buffer);
    const out = &file_writer.interface;
    if (args.len == 3) {
        try md.debug_html.write(&doc, out, arena);
    } else {
        try md.dump.write(&doc, out);
    }
    try out.flush();
}