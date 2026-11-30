//! Dev-only (never shipped): rasterises a mixed paragraph through the real text pipeline
//! (itemize → shape → GlyphCache) at 1×, 1.25× and 2×, then writes
//!   <prefix>-text.png   the paragraph composited on the CPU (black on white, one line per scale),
//!   <prefix>-mask.png   the used part of the R8 page,   <prefix>-color.png  the RGBA page,
//! and prints the rasterisation cost. A preview of what task 5's quad shader must reproduce.
//! Usage: zig build atlas-dump -- <prefix> ["text"]
const std = @import("std");
const text = @import("text");
const fonts = @import("fonts");
const limits = @import("limits");
const png = @import("render").png;

const default_text = "Typography: “fi ffl” AVA Wo — 1.25× 👨‍👩‍👧 👍🏽 🇮🇹 日本語のテキスト 中文 한국어 café";
const scales = [_]f32{ 1, 1.25, 2 };
const body_px = 16;
const canvas_width = 1400;
const line_height = 80;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2 or args.len > 3) fail("usage: atlas-dump <prefix> [text]");
    const prefix = args[1];
    const paragraph = if (args.len == 3) args[2] else default_text;

    text.unibreak.init();
    var set: fonts.FontSet = undefined;
    try set.init();
    defer set.deinit();
    var memo: text.FaceMemo = try .init();
    defer memo.deinit();
    var faces: text.FaceTable = undefined;
    try faces.init(&set);
    defer faces.deinit();
    var shaper: text.hb.Shaper = try .init();
    defer shaper.deinit();
    var shapes: text.ShapeCache = try .init(.{});
    defer shapes.deinit();
    var glyphs: text.GlyphCache = try .init();
    defer glyphs.deinit();
    const scratch = try arena.alloc(text.hb.Glyph, limits.shape_glyphs_max);
    const breaks = try arena.alloc(u8, paragraph.len);
    const words = text.itemize.itemize(&memo, &set, .{ .family = .body, .style = .regular }, paragraph, breaks, try arena.alloc(text.itemize.Word, paragraph.len));

    const canvas = try arena.alloc(u8, canvas_width * line_height * scales.len * 4);
    @memset(canvas, 255);
    var rasterised: u32 = 0;
    var raster_ns: i96 = 0;
    // Per page: rasterisation times in order, to separate first-use costs from the steady state.
    var times: [2]std.ArrayList(u64) = .{ .empty, .empty };
    for (scales, 0..) |scale, line| {
        const size_px = body_px * scale;
        const baseline: i32 = @intCast(line * line_height + line_height * 3 / 4);
        var pen_x: f32 = 8;
        for (words) |word| {
            const upem: f32 = @floatFromInt(faces.font(word.face).upem);
            for (try text.itemize.shapeWord(&shapes, &shaper, &faces, paragraph, word, scratch)) |shaped| {
                const x = pen_x + @as(f32, @floatFromInt(shaped.x_offset)) * size_px / upem;
                // DESIGN §5: 4 subpixel bins below 2×, 1 at 2× and above.
                const bins: f32 = if (scale < 2) 4 else 1;
                const snapped = @floor(x * bins + 0.5) / bins;
                const whole = @floor(snapped);
                const bin: text.ft.Bin = @intFromFloat((snapped - whole) * 4);
                const before = std.Io.Timestamp.now(io, .awake);
                const misses = glyphs.page(.mask).stats.misses + glyphs.page(.color).stats.misses;
                const glyph = try glyphs.get(&faces, .{ .face = word.face, .glyph = shaped.id, .size_64 = @intFromFloat(size_px * 64), .bin = bin }, 1);
                if (glyphs.page(.mask).stats.misses + glyphs.page(.color).stats.misses > misses) {
                    rasterised += 1;
                    const ns = before.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds();
                    raster_ns += ns;
                    try times[@intFromEnum(glyph.page)].append(arena, @intCast(ns));
                }
                const y_offset = @as(f32, @floatFromInt(shaped.y_offset)) * size_px / upem;
                composite(canvas, glyphs.page(glyph.page), glyph, @as(i32, @intFromFloat(whole)), baseline - @as(i32, @intFromFloat(@round(y_offset))));
                pen_x += @as(f32, @floatFromInt(shaped.x_advance)) * size_px / upem;
            }
        }
    }
    std.debug.print("{d} glyphs rasterised, {d:.1} µs each on average (ReleaseFast)\n", .{
        rasterised, @as(f64, @floatFromInt(raster_ns)) / 1000 / @as(f64, @floatFromInt(rasterised)),
    });
    for (times, [_][]const u8{ "mask", "color" }) |list, name| {
        const sorted = try arena.dupe(u64, list.items);
        std.mem.sortUnstable(u64, sorted, {}, std.sort.asc(u64));
        std.debug.print("{s}: {d} glyphs, first {d:.1} µs, median {d:.1} µs, max {d:.1} µs\n", .{
            name, sorted.len, us(list.items[0]), us(sorted[sorted.len / 2]), us(sorted[sorted.len - 1]),
        });
        for (list.items, 0..) |ns, i| if (ns > 100_000) std.debug.print("  #{d}: {d:.1} µs\n", .{ i, us(ns) });
    }
    try writePng(io, arena, prefix, "text", canvas, canvas_width, line_height * scales.len);
    for ([_]text.glyph_cache.Page{ .mask, .color }) |which| {
        const page = glyphs.page(which);
        var rects: [limits.glyph_atlas_px / 4]text.atlas.Rect = undefined;
        var width: u32 = 1;
        var height: u32 = 1;
        for (page.takeDirty(&rects)) |rect| {
            width = @max(width, rect.x + rect.width);
            height = @max(height, rect.y + rect.height);
        }
        const rgba = try arena.alloc(u8, width * height * 4);
        for (0..height) |y| for (0..width) |x| {
            const out = rgba[(y * width + x) * 4 ..][0..4];
            out.* = onWhite(page, @intCast(x), @intCast(y));
        };
        try writePng(io, arena, prefix, @tagName(which), rgba, width, height);
    }
}

/// The page's pixel at (x, y) over white: masks as black ink, colour as premultiplied RGBA.
fn onWhite(page: *const text.Atlas, x: u32, y: u32) [4]u8 {
    const at = @as(usize, y) * page.strideBytes() + @as(usize, x) * page.bytes_per_pixel;
    if (page.bytes_per_pixel == 1) {
        const ink = 255 - page.pixels[at];
        return .{ ink, ink, ink, 255 };
    }
    const p = page.pixels[at..][0..4];
    return .{ p[0] + (255 - p[3]), p[1] + (255 - p[3]), p[2] + (255 - p[3]), 255 };
}

/// Draws a glyph with its top-left at pen + (left, -top). Plain sRGB "over" (a preview only).
fn composite(canvas: []u8, page: *const text.Atlas, glyph: text.glyph_cache.Glyph, pen_x: i32, baseline: i32) void {
    const placed = glyph.placed;
    for (0..placed.height) |row| for (0..placed.width) |column| {
        const x = pen_x + placed.left + @as(i32, @intCast(column));
        const y = baseline - placed.top + @as(i32, @intCast(row));
        if (x < 0 or x >= canvas_width or y < 0 or y >= line_height * scales.len) continue;
        const source = onWhite(page, placed.x + @as(u32, @intCast(column)), placed.y + @as(u32, @intCast(row)));
        const dest = canvas[(@as(usize, @intCast(y)) * canvas_width + @as(usize, @intCast(x))) * 4 ..][0..3];
        // Multiply: ink darkens, white leaves the canvas alone (good enough for overlapping glyphs).
        for (dest, source[0..3]) |*d, s| d.* = @intCast(@as(u32, d.*) * s / 255);
    };
}

fn writePng(io: std.Io, arena: std.mem.Allocator, prefix: []const u8, name: []const u8, rgba: []const u8, width: u32, height: u32) !void {
    const path = try std.fmt.allocPrint(arena, "{s}-{s}.png", .{ prefix, name });
    const header: png.Header = .{ .width_px = width, .height_px = height };
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var writer = std.Io.File.Writer.init(file, io, &buffer);
    try png.encode(&writer.interface, header, rgba, try arena.alloc(u8, png.encodeScratchBytes(header)));
    try writer.interface.flush();
    std.debug.print("wrote {s} ({d}×{d})\n", .{ path, width, height });
}

fn us(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1000;
}

fn fail(message: []const u8) noreturn {
    std.debug.print("{s}\n", .{message});
    std.process.exit(2);
}
