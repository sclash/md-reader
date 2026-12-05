//! FreeType wrapper (DESIGN §5): rasterises one glyph at one pixel size and one subpixel x offset.
//! The only importer of `c_ft`; no FreeType type leaves this file.
//!
//! Faces open from the bytes HarfBuzz already mapped (`hb.Font.bytes`), so each font file is mapped
//! once. They get fontconfig's full face index, whose bits 16–30 select the named instance in
//! FreeType's own convention, so FreeType draws the same instance that HarfBuzz shaped.
//!
//! Outline faces: light hinting, which snaps only vertically, so x positions and advances stay
//! linear like HarfBuzz's unhinted advances. Output is 8-bit grayscale coverage, shifted right by
//! `bin / subpixel_bins` px before rendering. Coverage is linear: gamma-correct blending is the
//! shader's job (task 5). Embedded bitmap strikes in outline fonts are ignored, so every size
//! looks the same.
//! Colour bitmap faces (CBDT/sbix; the pinned Noto Color Emoji has one strike, 109 ppem): FreeType
//! decodes the closest strike as premultiplied sRGB BGRA, and `boxFilter` scales it to the
//! requested size as premultiplied RGBA. It averages the encoded values, as Chrome does. These
//! glyphs have no subpixel bins.
//!
//! Fault model: a face FreeType can't parse → `error.FontOpen`. A glyph FreeType can't load or
//! render (broken outline, PNG decode failure) → `error.GlyphLoad`; the caller draws nothing for
//! it. A bitmap over `limits.glyph_bitmap_px_max` on a side → `error.GlyphTooLarge`.
//! Not supported: COLR fonts draw their outlines as plain masks (in the text colour), and
//! bitmap-only fonts without colour fail every glyph with `error.GlyphLoad`. The pinned fonts
//! have neither.
//! Memory: FreeType mallocs internally (ADR-005's flagged exception): per face at open, and in
//! the face's glyph slot, which every load reuses. Output goes into the caller's buffer.
//! Threads: a `Library` and its faces belong to one thread.
const std = @import("std");
const limits = @import("limits");
const c = @import("c_ft");

const assert = std.debug.assert;

pub const Error = error{ FontOpen, GlyphLoad, GlyphTooLarge, OutOfMemory };

/// Horizontal subpixel positions per pixel. DESIGN §5: 4 bins above 1× and below 2×; 1 at ≤ 1×
/// (whole pixels, ADR-022) and at ≥ 2× (the caller passes bin 0 there).
pub const subpixel_bins = 4;
pub const Bin = std.math.IntFittingRange(0, subpixel_bins - 1);

/// Bytes `rasterize` may write into its output buffer: the largest bitmap, RGBA.
pub const scratch_bytes = @as(usize, limits.glyph_bitmap_px_max) * limits.glyph_bitmap_px_max * 4;

pub const Library = struct {
    handle: c.FT_Library,

    pub fn init() Error!Library {
        var handle: c.FT_Library = null;
        if (c.FT_Init_FreeType(&handle) != 0) return error.OutOfMemory;
        assert(handle != null);
        return .{ .handle = handle };
    }

    pub fn deinit(library: *Library) void {
        _ = c.FT_Done_FreeType(library.handle);
        library.* = undefined;
    }
};

/// What `rasterize` produces for a face, and so which atlas its glyphs go to.
pub const Format = enum(u8) {
    /// 8-bit coverage, tinted with the text colour when drawn.
    mask = 1,
    /// Premultiplied sRGB RGBA8, drawn as is.
    rgba = 4,

    pub fn bytesPerPixel(format: Format) u8 {
        return @intFromEnum(format);
    }
};

pub const Face = struct {
    handle: c.FT_Face,
    format: Format,
    /// The size currently set on the face: 1/64 px for outlines, a strike index for bitmaps.
    /// `maxInt` = none yet. Setting a size costs a few µs, so consecutive glyphs skip it.
    current: u32 = std.math.maxInt(u32),

    /// `bytes` must stay valid until `close` (FreeType doesn't copy them).
    pub fn open(library: *const Library, bytes: []const u8, index: u32) Error!Face {
        var handle: c.FT_Face = null;
        if (c.FT_New_Memory_Face(library.handle, bytes.ptr, @intCast(bytes.len), index, &handle) != 0)
            return error.FontOpen;
        errdefer _ = c.FT_Done_Face(handle);
        const flags = handle.*.face_flags;
        const scalable = flags & c.FT_FACE_FLAG_SCALABLE != 0;
        const color = flags & c.FT_FACE_FLAG_COLOR != 0;
        if (!scalable and (!color or handle.*.num_fixed_sizes == 0)) return error.FontOpen;
        return .{ .handle = handle, .format = if (scalable) .mask else .rgba };
    }

    pub fn close(face: *Face) void {
        _ = c.FT_Done_Face(face.handle);
        face.* = undefined;
    }

    /// Rasterises glyph `glyph` at `size_64` / 64 px with its origin shifted right by
    /// `bin / subpixel_bins` px, into `out`. The bitmap's pixels alias `out`.
    pub fn rasterize(face: *Face, glyph: u32, size_64: u32, bin: Bin, out: []u8) Error!Bitmap {
        assert(size_64 >= 64 and size_64 <= std.math.maxInt(u16));
        assert(out.len >= scratch_bytes);
        const bitmap = switch (face.format) {
            .mask => try face.rasterizeOutline(glyph, size_64, bin, out),
            .rgba => try face.rasterizeColor(glyph, size_64, out),
        };
        assert(bitmap.pixels.len == @as(usize, bitmap.width) * bitmap.height * face.format.bytesPerPixel());
        return bitmap;
    }

    /// The advance of outline glyph `glyph` at `size_64` / 64 px after FreeType's light hinting,
    /// in whole pixels: the advance Skia gives Chrome on Linux at a device scale ≤ 1 (ADR-031).
    /// It can differ from the rounded linear advance (Noto Sans `O` at 16 px: 13 px, not 12).
    /// Cost: one hinted glyph load, ≈ 2.5 µs (measured, M2 task 5e); callers cache it.
    pub fn hintedAdvance(face: *Face, glyph: u32, size_64: u32) Error!i32 {
        assert(face.format == .mask);
        assert(size_64 >= 64 and size_64 <= std.math.maxInt(u16));
        try face.setOutlineSize(size_64);
        if (c.FT_Load_Glyph(face.handle, glyph, c.FT_LOAD_TARGET_LIGHT | c.FT_LOAD_NO_BITMAP) != 0)
            return error.GlyphLoad;
        const advance_26_6: i64 = face.handle.*.glyph.*.advance.x;
        // Hinting rounds the advance to whole pixels; round anyway, so a font that bypasses it
        // (FT_FACE_FLAG_HINTER off) still yields a whole pixel.
        return @intCast(@divFloor(advance_26_6 + 32, 64));
    }

    fn setOutlineSize(face: *Face, size_64: u32) Error!void {
        if (face.current == size_64) return;
        // 72 dpi: one point is one pixel, so the char size is the pixel size in 26.6.
        if (c.FT_Set_Char_Size(face.handle, 0, size_64, 72, 72) != 0) return error.GlyphLoad;
        face.current = size_64;
    }

    fn rasterizeOutline(face: *Face, glyph: u32, size_64: u32, bin: Bin, out: []u8) Error!Bitmap {
        try face.setOutlineSize(size_64);
        if (c.FT_Load_Glyph(face.handle, glyph, c.FT_LOAD_TARGET_LIGHT | c.FT_LOAD_NO_BITMAP) != 0)
            return error.GlyphLoad;
        const slot = face.handle.*.glyph;
        if (slot.*.format != c.FT_GLYPH_FORMAT_OUTLINE) return error.GlyphLoad;
        // Hinting moved nothing horizontally, so a shift after it is exact. 26.6 units.
        c.FT_Outline_Translate(&slot.*.outline, @as(c.FT_Pos, bin) * (64 / subpixel_bins), 0);
        if (c.FT_Render_Glyph(slot, c.FT_RENDER_MODE_LIGHT) != 0) return error.GlyphLoad;

        const source = slot.*.bitmap;
        assert(source.pixel_mode == c.FT_PIXEL_MODE_GRAY);
        if (source.width > limits.glyph_bitmap_px_max or source.rows > limits.glyph_bitmap_px_max)
            return error.GlyphTooLarge;
        const width: usize = source.width;
        const height: usize = source.rows;
        if (width > 0 and height > 0) {
            assert(source.pitch >= width); // Rendered outlines flow down.
            const pitch: usize = @intCast(source.pitch);
            for (0..height) |row| {
                @memcpy(out[row * width ..][0..width], source.buffer[row * pitch ..][0..width]);
            }
        }
        return .{
            .width = @intCast(width),
            .height = @intCast(height),
            .left = @intCast(slot.*.bitmap_left),
            .top = @intCast(slot.*.bitmap_top),
            .pixels = out[0 .. width * height],
        };
    }

    fn rasterizeColor(face: *Face, glyph: u32, size_64: u32, out: []u8) Error!Bitmap {
        const strike = bestStrike(face.handle, size_64);
        if (face.current != strike) {
            if (c.FT_Select_Size(face.handle, @intCast(strike)) != 0) return error.GlyphLoad;
            face.current = strike;
        }
        if (c.FT_Load_Glyph(face.handle, glyph, c.FT_LOAD_COLOR) != 0) return error.GlyphLoad;
        const slot = face.handle.*.glyph;
        const source = slot.*.bitmap;
        if (source.pixel_mode != c.FT_PIXEL_MODE_BGRA) return error.GlyphLoad;

        // The strike's ppem in 26.6, so the scale keeps the 1/64 px precision of the request.
        const strike_ppem_64: u32 = @intCast(face.handle.*.available_sizes[strike].y_ppem);
        assert(strike_ppem_64 > 0);
        const scale = @as(f32, @floatFromInt(size_64)) / @as(f32, @floatFromInt(strike_ppem_64));
        const width = scaled(source.width, scale);
        const height = scaled(source.rows, scale);
        if (width > limits.glyph_bitmap_px_max or height > limits.glyph_bitmap_px_max) return error.GlyphTooLarge;
        const pixels = out[0 .. @as(usize, width) * height * 4];
        if (width > 0 and height > 0) {
            assert(source.pitch >= source.width * 4);
            const pitch: usize = @intCast(source.pitch);
            boxFilter(source.buffer[0 .. pitch * source.rows], source.width, source.rows, pitch, pixels, width, height);
        }
        return .{
            .width = @intCast(width),
            .height = @intCast(height),
            .left = @intFromFloat(@round(@as(f32, @floatFromInt(slot.*.bitmap_left)) * scale)),
            .top = @intFromFloat(@round(@as(f32, @floatFromInt(slot.*.bitmap_top)) * scale)),
            .pixels = pixels,
        };
    }
};

/// Points and contours `fillOutline` takes at most (an alert octicon: ≤ 101 points, 4 contours).
pub const outline_points_max = 128;
pub const outline_contours_max = 8;

/// A vector outline in 26.6 px, y down, from the top-left of its bitmap. `contour_ends[i]` is the
/// index of contour i's last point (each contour closes back to its first). A point is on the
/// outline, or one of a cubic Bézier's two control points (`cubic`).
pub const Outline = struct {
    points: []const [2]i32,
    cubic: []const bool,
    contour_ends: []const u16,
};

/// Fills an outline (nonzero winding, as SVG and Skia fill) with FreeType's anti-aliasing
/// rasteriser: exact-area coverage, as Skia draws Chrome's native controls and SVG icons
/// (ADR-028), into a `width` × `height` bitmap written into `out`.
pub fn fillOutline(library: *const Library, outline: Outline, width: u16, height: u16, out: []u8) Error!Bitmap {
    const len = outline.points.len;
    assert(len >= 3 and len <= outline_points_max and outline.cubic.len == len);
    assert(outline.contour_ends.len > 0 and outline.contour_ends.len <= outline_contours_max);
    assert(outline.contour_ends[outline.contour_ends.len - 1] == len - 1);
    if (width > limits.glyph_bitmap_px_max or height > limits.glyph_bitmap_px_max) return error.GlyphTooLarge;
    assert(out.len >= scratch_bytes);
    var vectors: [outline_points_max]c.FT_Vector = undefined;
    var tags: [outline_points_max]u8 = undefined;
    for (outline.points, outline.cubic, vectors[0..len], tags[0..len]) |point, cubic, *vector, *tag| {
        // FreeType's bitmap has y up from its bottom edge.
        vector.* = .{ .x = point[0], .y = @as(c.FT_Pos, height) * 64 - point[1] };
        tag.* = if (cubic) c.FT_CURVE_TAG_CUBIC else c.FT_CURVE_TAG_ON;
    }
    var contour_ends: [outline_contours_max]std.meta.Child(@FieldType(c.FT_Outline, "contours")) = undefined;
    for (outline.contour_ends, contour_ends[0..outline.contour_ends.len]) |end, *slot| slot.* = @intCast(end);
    var ft_outline: c.FT_Outline = std.mem.zeroes(c.FT_Outline);
    ft_outline.n_contours = @intCast(outline.contour_ends.len);
    ft_outline.n_points = @intCast(len);
    ft_outline.points = &vectors;
    ft_outline.tags = @ptrCast(&tags);
    ft_outline.contours = &contour_ends;
    ft_outline.flags = c.FT_OUTLINE_NONE;
    const pixels = out[0 .. @as(usize, width) * height];
    @memset(pixels, 0);
    var bitmap: c.FT_Bitmap = std.mem.zeroes(c.FT_Bitmap);
    bitmap.rows = height;
    bitmap.width = width;
    bitmap.pitch = width;
    bitmap.buffer = pixels.ptr;
    bitmap.num_grays = 256;
    bitmap.pixel_mode = c.FT_PIXEL_MODE_GRAY;
    if (c.FT_Outline_Get_Bitmap(library.handle, &ft_outline, &bitmap) != 0) return error.GlyphLoad;
    return .{ .width = width, .height = height, .left = 0, .top = 0, .pixels = pixels };
}

/// A rasterised glyph. Positions are relative to the pen on the baseline, in whole pixels.
pub const Bitmap = struct {
    width: u16,
    height: u16,
    /// Pen → leftmost column, x to the right.
    left: i16,
    /// Baseline → top row, y up (FreeType's `bitmap_top`).
    top: i16,
    /// Rows packed top to bottom, `width × height × bytes per pixel`.
    pixels: []const u8,
};

/// The smallest strike at least as large as the request, else the largest: scaling down keeps
/// detail, scaling up blurs.
fn bestStrike(face: c.FT_Face, size_64: u32) u32 {
    const sizes = face.*.available_sizes[0..@intCast(face.*.num_fixed_sizes)];
    assert(sizes.len > 0);
    var best: usize = 0;
    for (sizes, 0..) |size, i| {
        const ppem = size.y_ppem;
        const best_ppem = sizes[best].y_ppem;
        const fits = ppem >= size_64;
        const best_fits = best_ppem >= size_64;
        if ((fits and (!best_fits or ppem < best_ppem)) or (!fits and !best_fits and ppem > best_ppem)) best = i;
    }
    return @intCast(best);
}

fn scaled(px: c_uint, scale: f32) u32 {
    if (px == 0) return 0;
    return @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(px)) * scale))));
}

/// Area-averaging resample of premultiplied BGRA (`source`, `pitch` bytes per row) into
/// premultiplied RGBA (`dest`, packed). Each output pixel averages the source area it covers,
/// with fractional weights at the edges. Scaling up degenerates to near-nearest sampling, which
/// only happens past the largest strike (109 px for Noto Color Emoji).
/// Estimate: (source area + dest area × 4) multiply-adds per channel; 136×128 → 20×19 ≈ 75 k ≈ 40 µs.
fn boxFilter(source: []const u8, source_width: u32, source_height: u32, pitch: usize, dest: []u8, width: u32, height: u32) void {
    assert(width > 0 and height > 0 and source_width > 0 and source_height > 0);
    assert(dest.len == @as(usize, width) * height * 4);
    const step_x = @as(f32, @floatFromInt(source_width)) / @as(f32, @floatFromInt(width));
    const step_y = @as(f32, @floatFromInt(source_height)) / @as(f32, @floatFromInt(height));
    const area = step_x * step_y;
    for (0..height) |dy| {
        const y0 = @as(f32, @floatFromInt(dy)) * step_y;
        const y1 = @min(y0 + step_y, @as(f32, @floatFromInt(source_height)));
        for (0..width) |dx| {
            const x0 = @as(f32, @floatFromInt(dx)) * step_x;
            const x1 = @min(x0 + step_x, @as(f32, @floatFromInt(source_width)));
            var sum: @Vector(4, f32) = @splat(0);
            var sy: usize = @intFromFloat(y0);
            while (@as(f32, @floatFromInt(sy)) < y1) : (sy += 1) {
                const fy = @as(f32, @floatFromInt(sy));
                const weight_y = @min(y1, fy + 1) - @max(y0, fy);
                var sx: usize = @intFromFloat(x0);
                while (@as(f32, @floatFromInt(sx)) < x1) : (sx += 1) {
                    const fx = @as(f32, @floatFromInt(sx));
                    const weight = (@min(x1, fx + 1) - @max(x0, fx)) * weight_y;
                    const p = source[sy * pitch + sx * 4 ..][0..4];
                    // BGRA → RGBA.
                    const rgba: @Vector(4, f32) = .{ @floatFromInt(p[2]), @floatFromInt(p[1]), @floatFromInt(p[0]), @floatFromInt(p[3]) };
                    sum += rgba * @as(@Vector(4, f32), @splat(weight));
                }
            }
            const average = @round(sum / @as(@Vector(4, f32), @splat(area)));
            const clamped = @min(average, @as(@Vector(4, f32), @splat(255)));
            const pixel = dest[(dy * width + dx) * 4 ..][0..4];
            inline for (0..4) |channel| pixel[channel] = @intFromFloat(clamped[channel]);
        }
    }
}

const testing = std.testing;

test "boxFilter: averages areas, swaps BGRA to RGBA, keeps premultiplication" {
    // 4×2 BGRA: left half opaque blue, right half transparent.
    const blue = [4]u8{ 255, 0, 0, 255 };
    const clear = [4]u8{ 0, 0, 0, 0 };
    const source = blue ++ blue ++ clear ++ clear ++ blue ++ blue ++ clear ++ clear;
    var dest: [2 * 1 * 4]u8 = undefined;
    boxFilter(&source, 4, 2, 16, &dest, 2, 1);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255, 0, 0, 0, 0 }, &dest);
    // 4 → 3 columns over blue, blue, blue, clear: the last output pixel covers 1/3 of a blue
    // column and all of the clear one, so it averages 255 × (1/3) / (4/3) = 63.75.
    const three = blue ++ blue ++ blue ++ clear;
    var thirds: [3 * 4]u8 = undefined;
    boxFilter(&three, 4, 1, 16, &thirds, 3, 1);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255, 0, 0, 255, 255, 0, 0, 64, 64 }, &thirds);
}

test "bestStrike: smallest strike that is large enough, else the largest" {
    var sizes = [_]c.FT_Bitmap_Size{ std.mem.zeroes(c.FT_Bitmap_Size), std.mem.zeroes(c.FT_Bitmap_Size), std.mem.zeroes(c.FT_Bitmap_Size) };
    sizes[0].y_ppem = 32 * 64;
    sizes[1].y_ppem = 109 * 64;
    sizes[2].y_ppem = 64 * 64;
    var face = std.mem.zeroes(c.FT_FaceRec);
    face.available_sizes = &sizes;
    face.num_fixed_sizes = sizes.len;
    try testing.expectEqual(@as(u32, 0), bestStrike(&face, 16 * 64));
    try testing.expectEqual(@as(u32, 2), bestStrike(&face, 40 * 64));
    try testing.expectEqual(@as(u32, 1), bestStrike(&face, 109 * 64));
    try testing.expectEqual(@as(u32, 1), bestStrike(&face, 300 * 64));
}

/// Ink-weighted mean column of a mask bitmap, in px from the pen (`left` included).
fn inkCentroidX(bitmap: Bitmap) f64 {
    var sum: f64 = 0;
    var weighted: f64 = 0;
    for (0..bitmap.height) |row| for (0..bitmap.width) |column| {
        const ink: f64 = @floatFromInt(bitmap.pixels[row * bitmap.width + column]);
        sum += ink;
        weighted += ink * (@as(f64, @floatFromInt(column)) + 0.5);
    };
    return @as(f64, @floatFromInt(bitmap.left)) + weighted / sum;
}

test "Face: real fonts — light-hinted masks, subpixel bins, colour emoji strikes" {
    const fonts = @import("fonts");
    const hb = @import("hb.zig");
    var set: fonts.FontSet = undefined;
    try set.init();
    defer set.deinit();
    var library: Library = try .init();
    defer library.deinit();
    const out = try testing.allocator.alloc(u8, scratch_bytes);
    defer testing.allocator.free(out);

    var body_hb = try hb.Font.open(set.face(fonts.FontSet.primaryId(.body, .regular)));
    defer body_hb.close();
    var body = try Face.open(&library, body_hb.bytes(), set.face(fonts.FontSet.primaryId(.body, .regular)).index);
    defer body.close();
    try testing.expectEqual(Format.mask, body.format);
    const h_glyph = c.FT_Get_Char_Index(body.handle, 'H');
    try testing.expect(h_glyph != 0);

    // Noto Sans cap height is 0.714 em: 11.4 px at 16 px, snapped to whole rows by light hinting.
    const h16 = try body.rasterize(h_glyph, 16 * 64, 0, out);
    try testing.expect(h16.height == 11 or h16.height == 12);
    try testing.expectEqual(@as(i16, @intCast(h16.height)), h16.top); // Sits on the baseline.
    try testing.expect(h16.width >= 8 and h16.width <= 11);
    const centroid0 = inkCentroidX(h16);

    // Bin 2 is half a pixel to the right: the same ink, moved by 0.5 px.
    const h16_half = try body.rasterize(h_glyph, 16 * 64, 2, out);
    try testing.expectApproxEqAbs(centroid0 + 0.5, inkCentroidX(h16_half), 0.05);
    try testing.expectEqual(h16.height, h16_half.height); // Vertical hinting doesn't depend on x.

    const h32 = try body.rasterize(h_glyph, 32 * 64, 0, out);
    try testing.expect(h32.height >= 2 * h16.height - 1 and h32.height <= 2 * h16.height + 1);

    // A space has no ink.
    const space = try body.rasterize(c.FT_Get_Char_Index(body.handle, ' '), 16 * 64, 0, out);
    try testing.expectEqual(@as(u16, 0), space.width);

    // Noto Color Emoji: one 109 ppem strike of 136×128 PNGs, scaled to the requested size.
    var emoji_hb = try hb.Font.open(set.face(fonts.FontSet.emoji_id));
    defer emoji_hb.close();
    var emoji = try Face.open(&library, emoji_hb.bytes(), set.face(fonts.FontSet.emoji_id).index);
    defer emoji.close();
    try testing.expectEqual(Format.rgba, emoji.format);
    const grin = try emoji.rasterize(c.FT_Get_Char_Index(emoji.handle, 0x1F600), 16 * 64, 0, out);
    try testing.expect(grin.width >= 19 and grin.width <= 21);
    try testing.expect(grin.height >= 18 and grin.height <= 20);
    const center = grin.pixels[(grin.height / 2 * grin.width + grin.width / 2) * 4 ..][0..4];
    try testing.expectEqual(@as(u8, 255), center[3]); // Opaque in the middle of the face.
    for (0..@as(usize, grin.width) * grin.height) |i| {
        const p = grin.pixels[i * 4 ..][0..4];
        try testing.expect(p[0] <= p[3] and p[1] <= p[3] and p[2] <= p[3]); // Premultiplied.
    }
}
