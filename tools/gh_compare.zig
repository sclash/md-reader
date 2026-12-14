//! `zig build gh-compare [-- options] [fixture names…]`: the side-by-side review of DESIGN §16.
//! Renders each fixture with `mdr --render-png` (lavapipe), screenshots GitHub's HTML for it
//! (`tools/gh-reference.sh`, pinned CSS) in headless Chromium at the same width, scale and theme,
//! and prints one row of pixel-diff numbers per case. Dev-only, never shipped.
//!
//!   zig build gh-compare                                  # every fixture, both themes, 1×/1.25×/2×
//!   zig build gh-compare -- --scale 1 --theme dark m2-lists
//!   zig build gh-compare -- --scale 2 --rows 300-420 m2-lists   # composite of CSS rows 300–420 only
//!
//! A fixture with math gets a MathJax-rendered reference (ADR-079): `math-spans` (our parser's
//! exact TeX, in document order) replaces the GitHub API's Markdown-unescaped `<math-renderer>`
//! text, so the screenshot shows real math; the page then gets a virtual-time budget so the
//! screenshot waits for MathJax. Other fixtures are unchanged.
//!
//! `m6-code` is included like every other fixture: GitHub's `markdown` API returns full
//! prettylights spans (`pl-c1`, `pl-ent`, `pl-md`, …), so its reference page does have syntax
//! colours (ADR-076 corrected ADR-074's opposite claim).
//!
//! Output per case, in zig-out/compare/: `<case>.mdr.png`, `<case>.chrome.png` and `<case>.cmp.png`
//! (ours | Chromium | diff: red where a channel is off by > 2, brighter for a larger delta, over a
//! faded copy of ours). Columns: `diff%` = pixels with a channel off by > 2 (anti-aliasing shows up
//! here), `strong%` = off by > 128 (a glyph, rule or box in one render and not the other),
//! `bottom` = last non-background row in each render (CSS px), then the CSS row bands with the most
//! strong pixels. Run it inside `nix develop` (pinned fonts, lavapipe; Chromium runs without the
//! dev shell's LD_LIBRARY_PATH, which crashes it).
const std = @import("std");
const png = @import("png");

const assert = std.debug.assert;

/// The window width of `zig build golden`, in CSS px (mdr's --width and Chromium's window).
const width_css_px = 900;
const themes = [_][]const u8{ "light", "dark" };
const scales = [_][]const u8{ "1", "1.25", "2" };
const out_dir_path = "zig-out/compare";
const delta_weak_min = 3;
const delta_strong_min = 129;
/// Row bands for the "where" column, in CSS px.
const band_css_px = 20;
const bands_shown = 4;
/// Extra CSS rows Chromium renders below our height, so a taller page shows up in `bottom`.
const chrome_extra_css_px = 400;
const png_bytes_max = 128 * 1024 * 1024;

const Options = struct {
    mdr_path: []const u8,
    fixtures_path: []const u8,
    math_spans_path: []const u8,
    names: []const []const u8,
    themes: []const []const u8,
    scales: []const []const u8,
    rows_css: ?[2]u32,
};

const Image = struct {
    width_px: u32,
    height_px: u32,
    rgba: []u8,

    fn pixel(image: Image, x: u32, y: u32) *const [4]u8 {
        assert(x < image.width_px and y < image.height_px);
        return image.rgba[(@as(usize, y) * image.width_px + x) * 4 ..][0..4];
    }
};

const Tools = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    mdr_environ: *const std.process.Environ.Map,
    chrome_environ: *const std.process.Environ.Map,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const options = try parseOptions(io, arena, args);
    const lavapipe_icd = init.environ_map.get("MDR_LAVAPIPE_ICD") orelse
        fail("gh-compare: MDR_LAVAPIPE_ICD is not set; run inside `nix develop`", .{});
    var mdr_environ = try init.environ_map.clone(arena);
    try mdr_environ.put("VK_DRIVER_FILES", lavapipe_icd);
    var chrome_environ = try init.environ_map.clone(arena);
    _ = chrome_environ.swapRemove("LD_LIBRARY_PATH");
    const tools: Tools = .{ .io = io, .arena = arena, .mdr_environ = &mdr_environ, .chrome_environ = &chrome_environ };

    try std.Io.Dir.cwd().createDirPath(io, out_dir_path);
    std.debug.print("{s:<34} {s:>6} {s:>8}  {s:>13}  worst bands (CSS y: strong px)\n", .{ "case", "diff%", "strong%", "bottom ours/gh" });
    for (options.names) |name| for (options.themes) |theme| for (options.scales) |scale| {
        try compareOne(tools, options, name, theme, scale);
    };
}

fn parseOptions(io: std.Io, arena: std.mem.Allocator, args: []const [:0]const u8) !Options {
    if (args.len < 4) fail("usage: gh-compare <mdr-exe> <fixtures-dir> <math-spans-exe> [--scale S] [--theme T] [--rows A-B] [names…]", .{});
    var options: Options = .{
        .mdr_path = args[1],
        .fixtures_path = args[2],
        .math_spans_path = args[3],
        .names = &.{},
        .themes = &themes,
        .scales = &scales,
        .rows_css = null,
    };
    var names: std.ArrayList([]const u8) = .empty;
    var index: usize = 4;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        const is_option = std.mem.eql(u8, arg, "--scale") or std.mem.eql(u8, arg, "--theme") or std.mem.eql(u8, arg, "--rows");
        if (is_option and index + 1 == args.len) fail("gh-compare: {s} needs a value", .{arg});
        if (std.mem.eql(u8, arg, "--scale")) {
            index += 1;
            options.scales = try arena.dupe([]const u8, &.{args[index]});
        } else if (std.mem.eql(u8, arg, "--theme")) {
            index += 1;
            options.themes = try arena.dupe([]const u8, &.{args[index]});
        } else if (std.mem.eql(u8, arg, "--rows")) {
            index += 1;
            var parts = std.mem.splitScalar(u8, args[index], '-');
            const first = try std.fmt.parseInt(u32, parts.first(), 10);
            const last = try std.fmt.parseInt(u32, parts.next() orelse fail("gh-compare: --rows A-B", .{}), 10);
            if (last <= first) fail("gh-compare: --rows A-B needs A < B", .{});
            options.rows_css = .{ first, last };
        } else {
            try names.append(arena, arg);
        }
    }
    options.names = if (names.items.len > 0) names.items else try fixtureNames(io, arena, options.fixtures_path);
    return options;
}

/// Fixture base names (without `.md`), sorted; `empty` has nothing to compare.
fn fixtureNames(io: std.Io, arena: std.mem.Allocator, fixtures_path: []const u8) ![]const []const u8 {
    var dir = std.Io.Dir.cwd().openDir(io, fixtures_path, .{ .iterate = true }) catch |err|
        fail("gh-compare: cannot open {s}: {t}", .{ fixtures_path, err });
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".md")) continue;
        const name = entry.name[0 .. entry.name.len - 3];
        if (std.mem.eql(u8, name, "empty")) continue;
        try names.append(arena, try arena.dupe(u8, name));
    }
    std.mem.sortUnstable([]const u8, names.items, {}, lessThan);
    return names.items;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn compareOne(tools: Tools, options: Options, name: []const u8, theme: []const u8, scale_text: []const u8) !void {
    const arena = tools.arena;
    const scale = try std.fmt.parseFloat(f32, scale_text);
    const case = try std.fmt.allocPrint(arena, "{s}.{s}@{s}x", .{ name, theme, scale_text });
    const fixture = try std.fmt.allocPrint(arena, "{s}/{s}.md", .{ options.fixtures_path, name });
    const ours_path = try std.fmt.allocPrint(arena, "{s}/{s}.mdr.png", .{ out_dir_path, case });
    const chrome_path = try std.fmt.allocPrint(arena, "{s}/{s}.chrome.png", .{ out_dir_path, case });
    const page_path = try std.fmt.allocPrint(arena, "{s}/{s}.{s}.html", .{ out_dir_path, name, theme });

    try run(tools, tools.mdr_environ, &.{ options.mdr_path, "--render-png", ours_path, "--width", "900", "--scale", scale_text, "--theme", theme, fixture }, null);
    const ours = try readPng(tools, ours_path);

    // Our parser's exact TeX, in document order, for the MathJax reference (ADR-079).
    const spans_path = try std.fmt.allocPrint(arena, "{s}/{s}.math.json", .{ out_dir_path, name });
    try run(tools, tools.mdr_environ, &.{ options.math_spans_path, fixture }, spans_path);
    const spans = try std.Io.Dir.cwd().readFileAlloc(tools.io, spans_path, arena, .limited(1 << 20));
    const has_math = !std.mem.eql(u8, std.mem.trim(u8, spans, " \t\r\n"), "[]");

    var reference_args: std.ArrayList([]const u8) = .empty;
    try reference_args.appendSlice(arena, &.{ "tools/gh-reference.sh", "--theme", theme });
    if (has_math) try reference_args.appendSlice(arena, &.{ "--mathjax", spans_path });
    try reference_args.append(arena, fixture);
    try run(tools, tools.mdr_environ, reference_args.items, page_path);

    const height_css = @as(u32, @intFromFloat(@ceil(@as(f32, @floatFromInt(ours.height_px)) / scale))) + chrome_extra_css_px;
    const window = try std.fmt.allocPrint(arena, "--window-size={d},{d}", .{ width_css_px, height_css });
    const scale_flag = try std.fmt.allocPrint(arena, "--force-device-scale-factor={s}", .{scale_text});
    const shot_flag = try std.fmt.allocPrint(arena, "--screenshot={s}", .{chrome_path});
    const profile_flag = try std.fmt.allocPrint(arena, "--user-data-dir={s}/chrome-profile", .{out_dir_path});
    const cwd_path = try std.process.currentPathAlloc(tools.io, arena);
    const url = try std.fmt.allocPrint(arena, "file://{s}/{s}", .{ cwd_path, page_path });
    var chrome_args: std.ArrayList([]const u8) = .empty;
    try chrome_args.appendSlice(arena, &.{ "chromium", "--headless=new", "--disable-gpu", "--hide-scrollbars", profile_flag, scale_flag, window, shot_flag });
    // MathJax typesets asynchronously: a virtual-time budget holds the screenshot until it settles.
    if (has_math) try chrome_args.append(arena, "--virtual-time-budget=20000");
    try chrome_args.append(arena, url);
    try run(tools, tools.chrome_environ, chrome_args.items, null);
    const chrome = try readPng(tools, chrome_path);
    if (chrome.width_px != ours.width_px) {
        std.debug.print("{s:<34} width {d} vs Chromium {d}: not compared\n", .{ case, ours.width_px, chrome.width_px });
        return;
    }
    try report(tools, options, case, scale, ours, chrome);
}

fn report(tools: Tools, options: Options, case: []const u8, scale: f32, ours: Image, chrome: Image) !void {
    const arena = tools.arena;
    const background = ours.pixel(0, 0).*;
    const rows_px = @min(ours.height_px, chrome.height_px);
    const band_px: u32 = @intFromFloat(@round(band_css_px * scale));
    const bands = try arena.alloc(u32, rows_px / band_px + 1);
    @memset(bands, 0);
    var weak_count: u64 = 0;
    var strong_count: u64 = 0;
    for (0..rows_px) |y| for (0..ours.width_px) |x| {
        const delta = deltaMax(ours.pixel(@intCast(x), @intCast(y)), chrome.pixel(@intCast(x), @intCast(y)));
        if (delta >= delta_weak_min) weak_count += 1;
        if (delta >= delta_strong_min) {
            strong_count += 1;
            bands[y / band_px] += 1;
        }
    };
    const pixels: f64 = @floatFromInt(@as(u64, rows_px) * ours.width_px);
    std.debug.print("{s:<34} {d:>6.2} {d:>8.3}  {d:>6.0}/{d:<6.0} ", .{
        case,
        100 * @as(f64, @floatFromInt(weak_count)) / pixels,
        100 * @as(f64, @floatFromInt(strong_count)) / pixels,
        @as(f32, @floatFromInt(contentBottom(ours, background))) / scale,
        @as(f32, @floatFromInt(contentBottom(chrome, background))) / scale,
    });
    for (0..bands_shown) |_| {
        const worst = std.mem.indexOfMax(u32, bands);
        if (bands[worst] == 0) break;
        std.debug.print(" {d}:{d}", .{ worst * band_css_px, bands[worst] });
        bands[worst] = 0;
    }
    std.debug.print("\n", .{});
    try writeComposite(tools, options, case, scale, ours, chrome, rows_px);
}

fn deltaMax(a: *const [4]u8, b: *const [4]u8) u8 {
    var delta: u8 = 0;
    for (0..3) |channel| delta = @max(delta, @max(a[channel], b[channel]) - @min(a[channel], b[channel]));
    return delta;
}

/// One past the last row with a pixel that isn't the page background.
fn contentBottom(image: Image, background: [4]u8) u32 {
    var y = image.height_px;
    while (y > 0) : (y -= 1) {
        for (0..image.width_px) |x| {
            if (deltaMax(image.pixel(@intCast(x), y - 1), &background) >= delta_weak_min) return y;
        }
    }
    return 0;
}

/// ours | Chromium | diff, side by side, over `--rows` (CSS px) or every common row.
fn writeComposite(tools: Tools, options: Options, case: []const u8, scale: f32, ours: Image, chrome: Image, rows_px: u32) !void {
    const arena = tools.arena;
    var first_px: u32 = 0;
    var last_px: u32 = rows_px;
    if (options.rows_css) |rows| {
        first_px = @min(rows_px, @as(u32, @intFromFloat(@as(f32, @floatFromInt(rows[0])) * scale)));
        last_px = @min(rows_px, @as(u32, @intFromFloat(@as(f32, @floatFromInt(rows[1])) * scale)));
    }
    if (last_px <= first_px) return;
    const header: png.Header = .{ .width_px = ours.width_px * 3, .height_px = last_px - first_px };
    const rgba = try arena.alloc(u8, @as(usize, header.width_px) * header.height_px * 4);
    for (first_px..last_px) |y| for (0..ours.width_px) |x| {
        const a = ours.pixel(@intCast(x), @intCast(y));
        const b = chrome.pixel(@intCast(x), @intCast(y));
        const row = rgba[(y - first_px) * header.width_px * 4 ..];
        row[x * 4 ..][0..4].* = .{ a[0], a[1], a[2], 255 };
        row[(ours.width_px + x) * 4 ..][0..4].* = .{ b[0], b[1], b[2], 255 };
        const delta = deltaMax(a, b);
        const faded: u8 = @intCast(128 + @as(u16, (@as(u16, a[0]) + a[1] + a[2]) / 3) / 2);
        row[(2 * ours.width_px + x) * 4 ..][0..4].* = if (delta >= delta_weak_min)
            .{ 255, @intCast(255 - @min(255, @as(u16, delta) * 2)), 0, 255 }
        else
            .{ faded, faded, faded, 255 };
    };
    const scratch = try arena.alloc(u8, png.encodeScratchBytes(header));
    var out: std.Io.Writer.Allocating = .init(arena);
    try png.encode(&out.writer, header, rgba, scratch);
    const path = try std.fmt.allocPrint(arena, "{s}/{s}.cmp.png", .{ out_dir_path, case });
    try std.Io.Dir.cwd().writeFile(tools.io, .{ .sub_path = path, .data = out.written() });
}

/// Runs a child to completion; its stdout goes to `stdout_path` when given.
fn run(tools: Tools, environ: *const std.process.Environ.Map, argv: []const []const u8, stdout_path: ?[]const u8) !void {
    const result = try std.process.run(tools.arena, tools.io, .{ .argv = argv, .environ_map = environ });
    if (!result.term.success()) fail("gh-compare: {s} failed: {any}\n{s}", .{ argv[0], result.term, result.stderr });
    if (stdout_path) |path| try std.Io.Dir.cwd().writeFile(tools.io, .{ .sub_path = path, .data = result.stdout });
}

fn readPng(tools: Tools, path: []const u8) !Image {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(tools.io, path, tools.arena, .limited(png_bytes_max));
    return decodeAnyPng(tools.arena, bytes) catch |err| fail("gh-compare: cannot decode {s}: {t}", .{ path, err });
}

/// A general 8-bit PNG decoder (RGB or RGBA, every filter, no interlace): Chromium's screenshots
/// are outside render/png.zig's subset, which only reads back our own renders.
fn decodeAnyPng(arena: std.mem.Allocator, bytes: []const u8) !Image {
    const signature = "\x89PNG\r\n\x1a\n";
    if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..8], signature)) return error.Corrupt;
    var offset: usize = 8;
    var width_px: u32 = 0;
    var height_px: u32 = 0;
    var channels: usize = 0;
    var idat: std.ArrayList(u8) = .empty;
    while (offset + 12 <= bytes.len) {
        const length = std.mem.readInt(u32, bytes[offset..][0..4], .big);
        const kind = bytes[offset + 4 ..][0..4];
        if (offset + 12 + length > bytes.len) return error.Corrupt;
        const data = bytes[offset + 8 ..][0..length];
        if (std.mem.eql(u8, kind, "IHDR")) {
            width_px = std.mem.readInt(u32, data[0..4], .big);
            height_px = std.mem.readInt(u32, data[4..8], .big);
            if (data[8] != 8 or data[12] != 0) return error.Unsupported;
            channels = switch (data[9]) {
                2 => 3,
                6 => 4,
                else => return error.Unsupported,
            };
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            try idat.appendSlice(arena, data);
        }
        offset += 12 + length;
    }
    if (channels == 0) return error.Corrupt;
    const stride = width_px * channels;
    const scanlines = try arena.alloc(u8, (1 + stride) * height_px);
    var input: std.Io.Reader = .fixed(idat.items);
    const window = try arena.alloc(u8, std.compress.flate.max_window_len);
    var decompress: std.compress.flate.Decompress = .init(&input, .zlib, window);
    try decompress.reader.readSliceAll(scanlines);
    const rgba = try arena.alloc(u8, @as(usize, width_px) * height_px * 4);
    try unfilter(scanlines, stride, channels, height_px);
    for (0..height_px) |y| for (0..width_px) |x| {
        const source = scanlines[y * (1 + stride) + 1 + x * channels ..];
        rgba[(y * width_px + x) * 4 ..][0..4].* = .{ source[0], source[1], source[2], if (channels == 4) source[3] else 255 };
    };
    return .{ .width_px = width_px, .height_px = height_px, .rgba = rgba };
}

/// Undoes the per-row filters in place (PNG spec §9).
fn unfilter(scanlines: []u8, stride: usize, bytes_per_pixel: usize, height_px: u32) !void {
    for (0..height_px) |y| {
        const row = scanlines[y * (1 + stride) ..][0 .. 1 + stride];
        const previous: ?[]const u8 = if (y == 0) null else scanlines[(y - 1) * (1 + stride) + 1 ..][0..stride];
        const filter = row[0];
        const line = row[1..];
        for (0..stride) |i| {
            const left: u8 = if (i >= bytes_per_pixel) line[i - bytes_per_pixel] else 0;
            const up: u8 = if (previous) |p| p[i] else 0;
            const up_left: u8 = if (previous != null and i >= bytes_per_pixel) previous.?[i - bytes_per_pixel] else 0;
            line[i] +%= switch (filter) {
                0 => 0,
                1 => left,
                2 => up,
                3 => @intCast((@as(u16, left) + up) / 2),
                4 => paeth(left, up, up_left),
                else => return error.Corrupt,
            };
        }
    }
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p = @as(i16, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

fn fail(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print(format ++ "\n", args);
    std.process.exit(1);
}
