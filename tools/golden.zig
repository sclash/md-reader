//! `zig build golden [-- --update]`: renders every tests/fixtures/*.md headless with
//! `mdr --render-png` under lavapipe, in both themes at 1×, 1.25× and 2×, and compares each render
//! with tests/golden/<name>.<theme>@<scale>x.png. Dev-only, never shipped.
//!
//! Usage (wired by build.zig): golden <mdr-exe> <fixtures-dir> <golden-dir> [--update]
//!
//! Renders land in zig-out/golden/ so they can be inspected. `--update` copies them over the
//! goldens and prints each path: AGENTS.md says look at every one before committing it.
//! Lavapipe (software Vulkan, pinned by flake.lock) makes renders identical on every machine,
//! so the tolerance only absorbs floating-point noise.
const std = @import("std");
const png = @import("png");

const width_px = 900;
const themes = [_][]const u8{ "light", "dark" };
/// The M1 exit scales: crisp text at 1×, a fractional scale, and 2× (DESIGN §5 bins differ in each).
const scales = [_][]const u8{ "1", "1.25", "2" };
const out_dir_path = "zig-out/golden";
/// A pixel differs when any channel is off by more than this.
const channel_delta_max = 2;
const png_bytes_max = 64 * 1024 * 1024;

const Outcome = enum { pass, fail, updated };

const Context = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    mdr_path: []const u8,
    fixtures_path: []const u8,
    golden_path: []const u8,
    update: bool,
    environ: *const std.process.Environ.Map,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 4 or args.len > 5 or (args.len == 5 and !std.mem.eql(u8, args[4], "--update"))) {
        fail("usage: golden <mdr-exe> <fixtures-dir> <golden-dir> [--update]", .{});
    }
    // Lavapipe only: the real GPU's driver would make goldens machine-dependent.
    const lavapipe_icd = init.environ_map.get("MDR_LAVAPIPE_ICD") orelse
        fail("golden: MDR_LAVAPIPE_ICD is not set; run inside `nix develop`", .{});
    var environ = try init.environ_map.clone(arena);
    try environ.put("VK_DRIVER_FILES", lavapipe_icd);

    const context: Context = .{
        .io = io,
        .arena = arena,
        .mdr_path = args[1],
        .fixtures_path = args[2],
        .golden_path = args[3],
        .update = args.len == 5,
        .environ = &environ,
    };
    try std.Io.Dir.cwd().createDirPath(io, out_dir_path);
    const names = try fixtureNames(context);
    var counts = std.EnumArray(Outcome, u32).initFill(0);
    for (names) |name| {
        for (themes) |theme| for (scales) |scale| {
            counts.getPtr(try checkOne(context, name, theme, scale)).* += 1;
        };
    }
    std.debug.print("golden: {d} passed, {d} failed, {d} updated ({d} fixtures × {d} themes × {d} scales)\n", .{
        counts.get(.pass), counts.get(.fail), counts.get(.updated), names.len, themes.len, scales.len,
    });
    if (counts.get(.fail) > 0) std.process.exit(1);
}

/// Fixture base names (without `.md`), sorted so the output order is stable.
fn fixtureNames(context: Context) ![]const []const u8 {
    var dir = std.Io.Dir.cwd().openDir(context.io, context.fixtures_path, .{ .iterate = true }) catch |err|
        fail("golden: cannot open {s}: {t}", .{ context.fixtures_path, err });
    defer dir.close(context.io);
    var names: std.ArrayList([]const u8) = .empty;
    var iterator = dir.iterate();
    while (try iterator.next(context.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".md")) continue;
        try names.append(context.arena, try context.arena.dupe(u8, entry.name[0 .. entry.name.len - 3]));
    }
    std.mem.sortUnstable([]const u8, names.items, {}, lessThan);
    return names.items;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn checkOne(context: Context, name: []const u8, theme: []const u8, scale: []const u8) !Outcome {
    const io = context.io;
    const fixture = try std.fmt.allocPrint(context.arena, "{s}/{s}.md", .{ context.fixtures_path, name });
    const actual = try std.fmt.allocPrint(context.arena, "{s}/{s}.{s}@{s}x.png", .{ out_dir_path, name, theme, scale });
    const expected = try std.fmt.allocPrint(context.arena, "{s}/{s}.{s}@{s}x.png", .{ context.golden_path, name, theme, scale });
    try render(context, fixture, actual, theme, scale);

    const cwd = std.Io.Dir.cwd();
    if (context.update) {
        try cwd.copyFile(actual, cwd, expected, io, .{});
        std.debug.print("updated {s}: LOOK at it before committing\n", .{expected});
        return .updated;
    }
    const expected_bytes = cwd.readFileAlloc(io, expected, context.arena, .limited(png_bytes_max)) catch |err| {
        std.debug.print("FAIL {s}: no golden ({t}); inspect {s}, then run with --update\n", .{ expected, err, actual });
        return .fail;
    };
    const actual_bytes = try cwd.readFileAlloc(io, actual, context.arena, .limited(png_bytes_max));
    return compare(context.arena, expected, expected_bytes, actual, actual_bytes);
}

fn render(context: Context, fixture: []const u8, output: []const u8, theme: []const u8, scale: []const u8) !void {
    var width_buffer: [16]u8 = undefined;
    const width = try std.fmt.bufPrint(&width_buffer, "{d}", .{width_px});
    const result = try std.process.run(context.arena, context.io, .{
        .argv = &.{ context.mdr_path, "--render-png", output, "--width", width, "--scale", scale, "--theme", theme, fixture },
        .environ_map = context.environ,
    });
    if (!result.term.success()) {
        fail("golden: mdr failed on {s} ({s}): {any}\n{s}", .{ fixture, theme, result.term, result.stderr });
    }
}

fn compare(
    arena: std.mem.Allocator,
    expected_path: []const u8,
    expected_bytes: []const u8,
    actual_path: []const u8,
    actual_bytes: []const u8,
) !Outcome {
    const expected = try decode(arena, expected_bytes);
    const actual = try decode(arena, actual_bytes);
    if (!std.meta.eql(expected.header, actual.header)) {
        std.debug.print("FAIL {s}: size {d}x{d}, render is {d}x{d} ({s})\n", .{
            expected_path,              expected.header.width_px, expected.header.height_px,
            actual.header.width_px,     actual.header.height_px,  actual_path,
        });
        return .fail;
    }
    var differing_count: u64 = 0;
    var delta_max: u8 = 0;
    for (expected.rgba, actual.rgba) |want, got| {
        const delta = @max(want, got) - @min(want, got);
        delta_max = @max(delta_max, delta);
        if (delta > channel_delta_max) differing_count += 1;
    }
    if (differing_count > 0) {
        std.debug.print("FAIL {s}: {d} channel values differ by > {d} (max {d}); render: {s}\n", .{
            expected_path, differing_count, channel_delta_max, delta_max, actual_path,
        });
        return .fail;
    }
    return .pass;
}

const Image = struct { header: png.Header, rgba: []u8 };

fn decode(arena: std.mem.Allocator, bytes: []const u8) !Image {
    const header = try png.decodeHeader(bytes);
    const rgba = try arena.alloc(u8, @as(usize, header.width_px) * header.height_px * 4);
    const scratch = try arena.alloc(u8, png.decodeScratchBytes(header));
    _ = try png.decode(bytes, rgba, scratch);
    return .{ .header = header, .rgba = rgba };
}

fn fail(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print(format ++ "\n", args);
    std.process.exit(1);
}
