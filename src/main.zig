//! mdr entry point: CLI parsing, (from M3) single-instance hand-off, then starts the App.
const std = @import("std");
const app = @import("app");

const usage =
    \\usage: mdr [--theme system|light|dark] [--first-frame-and-exit] <file.md>
    \\       mdr --render-png <out.png> --width <px> [--theme light|dark] <file.md>
    \\
;

pub fn main(init: std.process.Init) !void {
    const start = std.Io.Timestamp.now(init.io, .awake);
    // Startup allocation (argv copy) into the process arena: allowed, happens once.
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const options = parseArgs(args[1..]) catch {
        std.debug.print(usage, .{});
        std.process.exit(2);
    };
    app.run(init.io, arena, start, options) catch |err| {
        // The failing call and its message were logged where it happened.
        std.debug.print("mdr: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

fn parseArgs(args: []const [:0]const u8) error{Usage}!app.Options {
    var options: app.Options = .{ .path = "" };
    var path: ?[]const u8 = null;
    var render_png_path: ?[]const u8 = null;
    var width_px: ?u32 = null;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--first-frame-and-exit")) {
            options.first_frame_and_exit = true;
        } else if (std.mem.eql(u8, arg, "--render-png")) {
            render_png_path = try value(args, &index);
        } else if (std.mem.eql(u8, arg, "--width")) {
            width_px = std.fmt.parseInt(u32, try value(args, &index), 10) catch return error.Usage;
        } else if (std.mem.eql(u8, arg, "--theme")) {
            options.theme_mode = std.meta.stringToEnum(@TypeOf(options.theme_mode), try value(args, &index)) orelse
                return error.Usage;
        } else if (std.mem.startsWith(u8, arg, "-") or path != null) {
            return error.Usage;
        } else {
            path = arg;
        }
    }
    options.path = path orelse return error.Usage;
    if (render_png_path) |output_path| {
        if (options.first_frame_and_exit) return error.Usage;
        options.render_png = .{ .output_path = output_path, .width_px = width_px orelse return error.Usage };
    } else if (width_px != null) {
        return error.Usage;
    }
    return options;
}

/// The value after a flag (`--width 900`), advancing `index` past it.
fn value(args: []const [:0]const u8, index: *usize) error{Usage}![]const u8 {
    index.* += 1;
    if (index.* >= args.len) return error.Usage;
    return args[index.*];
}

test parseArgs {
    const window = try parseArgs(&.{ "--first-frame-and-exit", "--theme", "dark", "README.md" });
    try std.testing.expectEqualStrings("README.md", window.path);
    try std.testing.expect(window.first_frame_and_exit);
    try std.testing.expectEqual(.dark, window.theme_mode);
    try std.testing.expectEqual(null, window.render_png);

    const headless = try parseArgs(&.{ "--render-png", "out.png", "--width", "900", "a.md" });
    try std.testing.expectEqualStrings("out.png", headless.render_png.?.output_path);
    try std.testing.expectEqual(@as(u32, 900), headless.render_png.?.width_px);
    try std.testing.expectEqual(.system, headless.theme_mode);

    for ([_][]const [:0]const u8{
        &.{},
        &.{ "a.md", "b.md" },
        &.{ "--bogus", "a.md" },
        &.{ "--render-png", "out.png", "a.md" }, // no --width
        &.{ "--width", "900", "a.md" }, // --width without --render-png
        &.{ "--render-png", "out.png", "--width", "wide", "a.md" },
        &.{ "--theme", "sepia", "a.md" },
        &.{"--render-png"},
    }) |bad| try std.testing.expectError(error.Usage, parseArgs(bad));
}
