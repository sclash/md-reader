//! `zig build math-spans -- <file.md>`: every math run's TeX, in document order, as a JSON array
//! (`[{"tex": "\\frac{1}{2}", "display": false}, …]`). Dev-only, never shipped: the MathJax
//! reference page (tools/mathjax_render.js, DESIGN §16) typesets exactly the TeX our parser
//! accepted, because the GitHub API's `<math-renderer>` text is Markdown-unescaped
//! (`\\` becomes `\`, `\,` becomes `,`) and cannot be used as TeX.
const std = @import("std");
const core = @import("core");
const limits = @import("limits");
const md = @import("md");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) {
        std.debug.print("usage: math-spans <file.md>\n", .{});
        std.process.exit(2);
    }
    const source = std.Io.Dir.cwd().readFileAlloc(io, args[1], arena, .limited(limits.doc_bytes_max)) catch |err| {
        std.debug.print("math-spans: cannot read {s}: {t}\n", .{ args[1], err });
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
    try out.writeAll("[");
    var first = true;
    var index: u32 = 0;
    while (index < doc.runs.len) : (index += 1) {
        const run = doc.runs.get(index);
        if (run.kind != .math_inline) continue;
        if (!first) try out.writeAll(",");
        first = false;
        try out.writeAll("{\"tex\":");
        try writeJsonString(out, doc.runText(index));
        try out.print(",\"display\":{s}}}", .{if (run.style.math_display) "true" else "false"});
    }
    try out.writeAll("]\n");
    try out.flush();
}

/// A JSON string literal: quotes, backslashes and control bytes escaped; UTF-8 passes through.
fn writeJsonString(out: *std.Io.Writer, text: []const u8) !void {
    try out.writeByte('"');
    for (text) |byte| switch (byte) {
        '"' => try out.writeAll("\\\""),
        '\\' => try out.writeAll("\\\\"),
        '\n' => try out.writeAll("\\n"),
        '\r' => try out.writeAll("\\r"),
        '\t' => try out.writeAll("\\t"),
        0...8, 11...12, 14...0x1f => try out.print("\\u{x:0>4}", .{byte}),
        else => try out.writeByte(byte),
    };
    try out.writeByte('"');
}
