//! `zig build math-dump -- <file.tex>…`: parse and lay out TeX with the pinned math face and print
//! each expression's box tree (`math.layout.writeDump`). Dev-only; generates and reviews the
//! `tests/math/*.box.txt` snapshots.
const std = @import("std");
const limits = @import("limits");
const fonts = @import("fonts");
const text = @import("text");
const math = @import("math");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) {
        std.debug.print("usage: math-dump <file.tex>…\n", .{});
        std.process.exit(2);
    }
    var set: fonts.FontSet = undefined;
    try set.init();
    defer set.deinit();
    var faces: text.FaceTable = undefined;
    try faces.init(&set);
    defer faces.deinit();
    const font = faces.font(fonts.FontSet.math_id);

    var nodes: [limits.math_nodes_max]math.parser.Node = undefined;
    var items: [limits.math_items_max]math.Item = undefined;
    var buffer: [4096]u8 = undefined;
    var file_writer = std.Io.File.Writer.init(.stdout(), io, &buffer);
    const out = &file_writer.interface;
    for (args[1..]) |path| {
        const tex = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(limits.math_tex_bytes_max)) catch |err| {
            std.debug.print("math-dump: cannot read {s}: {t}\n", .{ path, err });
            std.process.exit(2);
        };
        try out.print("== {s}\n", .{path});
        const result = math.layOut(tex, font, 16 * 64, true, &nodes, &items) catch |err| {
            try out.print("error: {t}\n", .{err});
            continue;
        };
        try math.layout.writeDump(result, &items, out);
    }
    try out.flush();
}
