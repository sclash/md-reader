//! `zig build golden [-- --update]`: renders every tests/fixtures/*.md headless with
//! `mdr --render-png` and compares it with tests/golden/<name>.png. Dev-only, never shipped.
//!
//! Usage (wired by build.zig): golden <mdr-exe> <fixtures-dir> <golden-dir> [--update]
//!
//! Status: fixture discovery only. Rendering and the tolerant pixel diff arrive with ROADMAP M0
//! task 6 (`--render-png` + vendored stb_image). Until then a non-empty fixture set fails loudly
//! instead of passing without checking anything.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 4 or args.len > 5) {
        std.debug.print("usage: golden <mdr-exe> <fixtures-dir> <golden-dir> [--update]\n", .{});
        std.process.exit(2);
    }
    const fixtures_path = args[2];

    var fixtures_dir = std.Io.Dir.cwd().openDir(io, fixtures_path, .{ .iterate = true }) catch |err| {
        std.debug.print("golden: cannot open {s}: {s}\n", .{ fixtures_path, @errorName(err) });
        std.process.exit(1);
    };
    defer fixtures_dir.close(io);

    var fixtures_count: u32 = 0;
    var iterator = fixtures_dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".md")) continue;
        fixtures_count += 1;
    }
    if (fixtures_count > 0) {
        std.debug.print("golden: {d} fixtures found, but rendering lands with M0 task 6\n", .{fixtures_count});
        std.process.exit(1);
    }
    std.debug.print("golden: 0 fixtures in {s}\n", .{fixtures_path});
}
