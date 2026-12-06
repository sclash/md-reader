//! mdr entry point: CLI parsing, (from M3) single-instance hand-off, then starts the App.
const std = @import("std");
const app = @import("app");

const usage =
    \\usage: mdr [--theme system|light|dark] [--first-frame-and-exit] [--] <file.md>
    \\       mdr --render-png <out.png> --width <css px> [--scale <ratio>] [--theme light|dark] [--] <file.md>
    \\Each flag at most once. `--` ends the flags, for a file name that starts with `-`.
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
    app.run(init.io, arena, benchStart(init.environ_map, options, start), options) catch |err| {
        // The failing call and its message were logged where it happened.
        std.debug.print("mdr: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

/// The cold-start bench times from before it spawns us (exec and loading ~60 shared libraries
/// take 10–20 ms before `main`, M2 review): it passes that instant on the shared monotonic clock.
fn benchStart(environ: *const std.process.Environ.Map, options: app.Options, start: std.Io.Timestamp) std.Io.Timestamp {
    if (!options.first_frame_and_exit) return start;
    const text = environ.get("MDR_BENCH_SPAWN_NS") orelse return start;
    const spawn_ns = std.fmt.parseInt(i96, text, 10) catch return start;
    if (spawn_ns > start.nanoseconds or start.nanoseconds - spawn_ns > std.time.ns_per_s * 10) return start;
    return .{ .nanoseconds = spawn_ns };
}

/// A repeated flag is a usage error rather than "last one wins": `--width 900 … --width 4` is
/// more likely a mistake than a choice.
fn parseArgs(args: []const [:0]const u8) error{Usage}!app.Options {
    var options: app.Options = .{ .path = "" };
    var path: ?[]const u8 = null;
    var render_png_path: ?[]const u8 = null;
    var width_px: ?u32 = null;
    var scale: ?f32 = null;
    var theme_mode: ?@TypeOf(options.theme_mode) = null;
    var flags_ended = false;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (flags_ended or !std.mem.startsWith(u8, arg, "-")) {
            if (path != null) return error.Usage;
            path = arg;
        } else if (std.mem.eql(u8, arg, "--")) {
            flags_ended = true;
        } else if (std.mem.eql(u8, arg, "--first-frame-and-exit")) {
            if (options.first_frame_and_exit) return error.Usage;
            options.first_frame_and_exit = true;
        } else if (std.mem.eql(u8, arg, "--render-png")) {
            if (render_png_path != null) return error.Usage;
            render_png_path = try value(args, &index);
        } else if (std.mem.eql(u8, arg, "--width")) {
            if (width_px != null) return error.Usage;
            width_px = std.fmt.parseInt(u32, try value(args, &index), 10) catch return error.Usage;
        } else if (std.mem.eql(u8, arg, "--scale")) {
            if (scale != null) return error.Usage;
            scale = std.fmt.parseFloat(f32, try value(args, &index)) catch return error.Usage;
        } else if (std.mem.eql(u8, arg, "--theme")) {
            if (theme_mode != null) return error.Usage;
            theme_mode = std.meta.stringToEnum(@TypeOf(options.theme_mode), try value(args, &index)) orelse
                return error.Usage;
        } else {
            return error.Usage;
        }
    }
    options.path = path orelse return error.Usage;
    if (theme_mode) |mode| options.theme_mode = mode;
    if (render_png_path) |output_path| {
        if (options.first_frame_and_exit) return error.Usage;
        options.render_png = .{ .output_path = output_path, .width_px = width_px orelse return error.Usage, .scale = scale orelse 1 };
    } else if (width_px != null or scale != null) {
        return error.Usage;
    }
    // The two modes exclude each other, and a headless render always has a width.
    std.debug.assert(options.render_png == null or !options.first_frame_and_exit);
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

    const dashed = try parseArgs(&.{ "--theme", "light", "--", "-notes.md" });
    try std.testing.expectEqualStrings("-notes.md", dashed.path);
    try std.testing.expectEqual(.light, dashed.theme_mode);

    const headless = try parseArgs(&.{ "--render-png", "out.png", "--width", "900", "a.md" });
    try std.testing.expectEqualStrings("out.png", headless.render_png.?.output_path);
    try std.testing.expectEqual(@as(u32, 900), headless.render_png.?.width_px);
    try std.testing.expectEqual(.system, headless.theme_mode);
    try std.testing.expectEqual(@as(f32, 1), headless.render_png.?.scale);

    const scaled = try parseArgs(&.{ "--render-png", "out.png", "--width", "900", "--scale", "1.25", "a.md" });
    try std.testing.expectEqual(@as(f32, 1.25), scaled.render_png.?.scale);

    for ([_][]const [:0]const u8{
        &.{},
        &.{ "a.md", "b.md" },
        &.{ "--bogus", "a.md" },
        &.{ "--render-png", "out.png", "a.md" }, // no --width
        &.{ "--width", "900", "a.md" }, // --width without --render-png
        &.{ "--scale", "2", "a.md" }, // --scale without --render-png
        &.{ "--render-png", "o.png", "--width", "9", "--scale", "x", "a.md" },
        &.{ "--render-png", "out.png", "--width", "wide", "a.md" },
        &.{ "--theme", "sepia", "a.md" },
        &.{"--render-png"},
        &.{ "--theme", "dark", "--theme", "light", "a.md" },
        &.{ "--first-frame-and-exit", "--first-frame-and-exit", "a.md" },
        &.{ "--render-png", "h.png", "--render-png", "i.png", "--width", "900", "a.md" },
        &.{ "--render-png", "h.png", "--width", "900", "--width", "4", "a.md" },
        &.{ "--", "a.md", "b.md" },
        &.{"-"},
    }) |bad| try std.testing.expectError(error.Usage, parseArgs(bad));
}
