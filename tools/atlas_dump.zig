//! Dev-only (never shipped): lays out a mixed paragraph through the real text pipeline
//! (itemize → shape → line breaking → GlyphCache) at 1×, 1.25× and 2×, then writes
//!   <prefix>-text.png   the paragraphs composited on the CPU (black on white, one per scale),
//!   <prefix>-mask.png   the used part of the R8 page,   <prefix>-color.png  the RGBA page,
//! and prints each line of the 1× layout and the rasterisation cost. A preview of what task 5's
//! quad shader must reproduce.
//! Usage: zig build atlas-dump -- <prefix> [--width <css px>] ["text"]   (default width 360 px)
const std = @import("std");
const text = @import("text");
const fonts = @import("fonts");
const limits = @import("limits");
const png = @import("render").png;

const default_text = "Typography: “fi ffl” AVA Wo — 1.25× 👨‍👩‍👧 👍🏽 🇮🇹 日本語のテキスト 中文 한국어 café, well-known https://example.com/a/b supercalifragilisticexpialidocious";
const scales = [_]f32{ 1, 1.25, 2 };
const body_px = 16;
const margin_px = 8;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) fail("usage: atlas-dump <prefix> [--width <css px>] [text]");
    const prefix = args[1];
    var width_px: f32 = 360;
    var paragraph: []const u8 = default_text;
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--width") and i + 1 < args.len) {
            width_px = std.fmt.parseFloat(f32, args[i + 1]) catch fail("--width takes a number");
            i += 1;
        } else paragraph = args[i];
    }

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
    var advances: text.AdvanceCache = try .init(.{});
    defer advances.deinit();
    var glyphs: text.GlyphCache = try .init();
    defer glyphs.deinit();
    const pipeline: text.lines.Pipeline = .{ .set = &set, .memo = &memo, .faces = &faces, .shaper = &shaper, .cache = &shapes, .advances = &advances };
    const body_font = faces.font(fonts.FontSet.primaryId(.body, .regular));

    // One layout per scale (each keeps its own buffers), then a canvas tall enough for all.
    var layouts: [scales.len]text.lines.Paragraph = undefined;
    var canvas_width: u32 = 0;
    var canvas_height: u32 = 0;
    for (scales, &layouts) |scale, *laid| {
        var buffers: text.lines.Buffers = try .init(arena, @intCast(paragraph.len), @intCast(2 * paragraph.len + limits.shape_glyphs_max));
        const size_64: u32 = @intFromFloat(body_px * scale * 64);
        const line_height_64: i32 = @intFromFloat(@round(body_px * 1.5 * scale * 64));
        const width_64: i32 = @intFromFloat(width_px * scale * 64);
        const spans = [_]text.lines.Span{.{ .end = @intCast(paragraph.len), .format = .{ .family = .body, .style = .regular }, .size_64 = size_64 }};
        laid.* = try text.lines.layout(pipeline, &buffers, paragraph, &spans, width_64, .init(body_font, size_64, line_height_64, .forScale(scale)), .forScale(scale));
        canvas_width = @max(canvas_width, @as(u32, @intFromFloat(width_px * scale)) + 2 * margin_px);
        canvas_height += @intCast(@divFloor(laid.height_64, 64) + margin_px);
    }
    for (layouts[0].lines, 0..) |line, n| {
        std.debug.print("line {d}: {d:.2} px |{s}|\n", .{ n, @as(f64, @floatFromInt(line.width_64)) / 64, paragraph[line.byte_start..line.byte_end] });
    }

    const canvas: Canvas = .{ .pixels = try arena.alloc(u8, canvas_width * canvas_height * 4), .width = canvas_width, .height = canvas_height };
    @memset(canvas.pixels, 255);
    var rasterised: u32 = 0;
    var raster_ns: i96 = 0;
    // Per page: rasterisation times in order, to separate first-use costs from the steady state.
    var times: [2]std.ArrayList(u64) = .{ .empty, .empty };
    var top: i32 = 0;
    for (scales, layouts) |scale, laid| {
        // The width limit, as a grey rule under each paragraph.
        const rule_y: u32 = @intCast(top + @divFloor(laid.height_64, 64));
        for (margin_px..margin_px + @as(u32, @intFromFloat(width_px * scale))) |x| canvas.pixels[(rule_y * canvas_width + x) * 4 ..][0..3].* = .{ 200, 200, 200 };
        for (laid.lines) |line| for (laid.runs[line.run_start..line.run_end]) |run| for (laid.glyphs[run.glyph_start..run.glyph_end]) |placed| {
            if (placed.id == text.lines.Glyph.hidden) continue;
            // DESIGN §5: 4 subpixel bins above 1× and below 2×, else 1 (rounded to the nearest bin).
            const bin_64: i32 = if (scale > 1 and scale < 2) 16 else 64;
            const snapped_64 = @divFloor(placed.x_64 + @divFloor(bin_64, 2), bin_64) * bin_64;
            const bin: text.ft.Bin = @intCast(@mod(snapped_64, 64) >> 4);
            const before = std.Io.Timestamp.now(io, .awake);
            const misses = glyphs.page(.mask).stats.misses + glyphs.page(.color).stats.misses;
            var budget: text.glyph_cache.RasterBudget = .unlimited;
            const glyph = (try glyphs.get(&faces, .{ .face = run.face, .glyph = placed.id, .size_64 = run.size_64, .bin = bin }, 1, &budget)).?;
            if (glyphs.page(.mask).stats.misses + glyphs.page(.color).stats.misses > misses) {
                rasterised += 1;
                const ns = before.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds();
                raster_ns += ns;
                try times[@intFromEnum(glyph.page)].append(arena, @intCast(ns));
            }
            const baseline = top + @divFloor(line.baseline_64 + placed.y_64 + 32, 64);
            composite(canvas, glyphs.page(glyph.page), glyph, margin_px + @divFloor(snapped_64, 64), baseline);
        };
        top += @divFloor(laid.height_64, 64) + margin_px;
    }
    std.debug.print("{d} glyphs rasterised, {d:.1} µs each on average (ReleaseFast)\n", .{
        rasterised, @as(f64, @floatFromInt(raster_ns)) / 1000 / @as(f64, @floatFromInt(rasterised)),
    });
    for (times, [_][]const u8{ "mask", "color" }) |list, name| {
        if (list.items.len == 0) continue;
        const sorted = try arena.dupe(u64, list.items);
        std.mem.sortUnstable(u64, sorted, {}, std.sort.asc(u64));
        std.debug.print("{s}: {d} glyphs, first {d:.1} µs, median {d:.1} µs, max {d:.1} µs\n", .{
            name, sorted.len, us(list.items[0]), us(sorted[sorted.len / 2]), us(sorted[sorted.len - 1]),
        });
        for (list.items, 0..) |ns, n| if (ns > 100_000) std.debug.print("  #{d}: {d:.1} µs\n", .{ n, us(ns) });
    }
    try writePng(io, arena, prefix, "text", canvas.pixels, canvas.width, canvas.height);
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

const Canvas = struct { pixels: []u8, width: u32, height: u32 };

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
fn composite(canvas: Canvas, page: *const text.Atlas, glyph: text.glyph_cache.Glyph, pen_x: i32, baseline: i32) void {
    const placed = glyph.placed;
    for (0..placed.height) |row| for (0..placed.width) |column| {
        const x = pen_x + placed.left + @as(i32, @intCast(column));
        const y = baseline - placed.top + @as(i32, @intCast(row));
        if (x < 0 or x >= canvas.width or y < 0 or y >= canvas.height) continue;
        const source = onWhite(page, placed.x + @as(u32, @intCast(column)), placed.y + @as(u32, @intCast(row)));
        const dest = canvas.pixels[(@as(usize, @intCast(y)) * canvas.width + @as(usize, @intCast(x))) * 4 ..][0..3];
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
