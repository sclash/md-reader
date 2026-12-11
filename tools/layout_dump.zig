//! Dev-only (never shipped): lays a document out as `mdr` does and prints its boxes in the format
//! of `tools/chrome-boxes.sh`, so the two diff line by line (DESIGN §16):
//!
//!   zig build layout-dump -- tests/fixtures/m2-blocks.md --width 1125 --scale 1.25
//!   tools/chrome-boxes.sh --width 1125 --scale 1.25 tests/fixtures/m2-blocks.md
const std = @import("std");
const limits = @import("limits");
const layout = @import("layout");
const app = @import("app");
const core = @import("core");
const highlight = @import("highlight");

const DocumentView = app.document_view.DocumentView;
const TextSystem = app.document_view.TextSystem;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var path: ?[]const u8 = null;
    var width_px: u32 = 900;
    var scale: f32 = 1;
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--width") and index + 1 < args.len) {
            index += 1;
            width_px = std.fmt.parseInt(u32, args[index], 10) catch usage();
        } else if (std.mem.eql(u8, arg, "--scale") and index + 1 < args.len) {
            index += 1;
            scale = std.fmt.parseFloat(f32, args[index]) catch usage();
        } else if (path == null and !std.mem.startsWith(u8, arg, "--")) {
            path = arg;
        } else usage();
    }
    if (width_px == 0 or !(scale >= limits.display_scale_min and scale <= limits.display_scale_max)) usage();
    const source = std.Io.Dir.cwd().readFileAlloc(io, path orelse usage(), arena, .limited(limits.doc_bytes_max)) catch |err| {
        std.debug.print("layout-dump: cannot read {s}: {t}\n", .{ path.?, err });
        std.process.exit(2);
    };

    const system = try arena.create(TextSystem);
    try system.init();
    defer system.deinit();
    const view = try arena.create(DocumentView);
    try view.init();
    defer view.deinit();
    // Highlight as the app does when the environment names grammars, so a highlighted document's
    // boxes can be diffed against a plain one (M6): the spans must not move anything.
    var highlighter: highlight.Highlighter = try .init(io, grammarSearch(), null);
    defer highlighter.deinit();
    view.setHighlighter(&highlighter);
    var parse_arena: core.BoundedArena = try .init(limits.parse_arena_bytes);
    defer parse_arena.deinit();
    try view.shown().loadBytes(io, source, &parse_arena);
    _ = try view.ensureLayout(system, width_px, scale);

    var buffer: [4096]u8 = undefined;
    var file_writer = std.Io.File.Writer.init(.stdout(), io, &buffer);
    const out = &file_writer.interface;
    try out.print("dpr {d} width {d}\n", .{ scale, width_px });
    try layout.dump.write(&view.shown().document, &view.shown().doc, view.page, out);
    try out.flush();
}

fn grammarSearch() highlight.grammar.Search {
    const path = if (std.c.getenv("MDR_GRAMMAR_PATH")) |value| std.mem.span(value) else null;
    const injected = if (std.c.getenv("MDR_GRAMMAR_DIR")) |value| std.mem.span(value) else null;
    return .init(path, null, injected);
}

fn usage() noreturn {
    std.debug.print("usage: layout-dump <file.md> [--width 900] [--scale 1]\n", .{});
    std.process.exit(2);
}
