//! mdr entry point: CLI parsing, (from M3) single-instance hand-off, then starts the App.
const std = @import("std");
const platform = @import("platform");

pub fn main(init: std.process.Init) !void {
    // Startup allocation (argv copy) into the process arena: allowed, happens once.
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) {
        std.debug.print("usage: mdr <file.md>\n", .{});
        std.process.exit(2);
    }
    const sdl_version = platform.sdl.versionLinked();
    // Transitional: the window and event loop arrive with ROADMAP M0 task 4.
    std.debug.print("mdr: {s} (SDL {d}.{d}.{d}); no window yet\n", .{
        args[1], sdl_version.major, sdl_version.minor, sdl_version.micro,
    });
}

