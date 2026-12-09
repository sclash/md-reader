//! `stb_image` wrapper (DESIGN §14): encoded bytes → RGBA8. The only importer of `c_stb`.
//!
//! Fault model: arbitrary bytes are safe. A header that is not PNG/JPEG/GIF/BMP is
//! `error.Unsupported`; a truncated or malformed body is `error.DecodeFailed`; dimensions whose
//! pixel area is past `pixels_hard_max` are refused *before* stb allocates (`error.TooManyPixels`).
//! Between `image_pixels_max` and that hard cap the image is decoded, then box-downscaled to fit
//! the pixel budget (DESIGN §14) — the decoder's own temporary is stb's malloc, the flagged C
//! exception (ADR-005).
//!
//! Back-of-envelope (1a): a 1600×900 PNG (≈ 1–2 MB encoded) is 5.8 MB of RGBA and decodes in
//! ≈ 5–10 ms on one core (stb PNG ≈ 150–300 MB/s of pixels); the copy into our allocator is
//! ≈ 0.5 ms. A 64 MP photo is 256 MB and ≈ 200–400 ms, which is why decodes run on workers.
//! Memory: one bitmap ≤ `image_pixels_max` × 4 = 256 MB, the same as the whole cache, so a
//! maximum-size image is evicted alone; the hard cap is 2× that (a 512 MB stb temporary).
//! GPU textures (1c): the same bytes again, ≤ `gpu_texture_bytes`.
//!
//! Known difference from GitHub (DESIGN §18): EXIF orientation is ignored (stb doesn't apply it),
//! and `stb_image` has no WebP/AVIF, so those formats are placeholders until a later decoder.
const std = @import("std");
const limits = @import("limits");
const c = @import("c_stb");

const assert = std.debug.assert;

pub const Error = error{
    /// Not PNG, JPEG, GIF or BMP (or too short to hold a header).
    Unsupported,
    /// A header stb accepts but a body it cannot decode (truncated, corrupt, over its limits).
    DecodeFailed,
    /// `width × height` is past the hard cap; refused before any pixel allocation.
    TooManyPixels,
    OutOfMemory,
};

/// The largest area decoded before downscaling. 2 × `image_pixels_max`: past it the stb temporary
/// alone would be 512 MiB, and no reader needs a bigger picture than a 100 MP photo.
pub const pixels_hard_max: u64 = 2 * limits.image_pixels_max;

pub const Dims = struct {
    width: u32,
    height: u32,
};

/// A decoded image: RGBA8, straight (not premultiplied) alpha, row-major, top row first.
/// `pixels.len == width * height * 4`.
pub const Bitmap = struct {
    width: u32,
    height: u32,
    pixels: []u8,

    pub fn bytes(bitmap: *const Bitmap) u64 {
        assert(bitmap.pixels.len == @as(usize, bitmap.width) * @as(usize, bitmap.height) * 4);
        return bitmap.pixels.len;
    }

    /// Frees the pixels and leaves an empty bitmap, so a second `deinit` is harmless.
    pub fn deinit(bitmap: *Bitmap, allocator: std.mem.Allocator) void {
        allocator.free(bitmap.pixels);
        bitmap.* = .{ .width = 0, .height = 0, .pixels = &.{} };
    }
};

/// The intrinsic size without decoding the body (the reserved box, DESIGN §6).
pub fn info(encoded: []const u8) Error!Dims {
    const len = try encodedLen(encoded);
    var width: c_int = 0;
    var height: c_int = 0;
    var channels: c_int = 0;
    if (c.stbi_info_from_memory(encoded.ptr, len, &width, &height, &channels) == 0) return error.Unsupported;
    if (width <= 0 or height <= 0) return error.DecodeFailed;
    const dims: Dims = .{ .width = @intCast(width), .height = @intCast(height) };
    if (area(dims) > pixels_hard_max) return error.TooManyPixels;
    return dims;
}

/// Decodes `encoded` with the process limits (DESIGN §14, `src/limits.zig`).
pub fn decode(allocator: std.mem.Allocator, encoded: []const u8) Error!Bitmap {
    return decodeLimited(allocator, encoded, limits.image_pixels_max, pixels_hard_max);
}

/// `pixels_max`: the largest accepted area after the optional downscale. `hard_max`: the largest
/// area decoded at all, before it. Tests pass small values to exercise both paths cheaply.
pub fn decodeLimited(
    allocator: std.mem.Allocator,
    encoded: []const u8,
    pixels_max: u64,
    hard_max: u64,
) Error!Bitmap {
    assert(pixels_max >= 1 and pixels_max <= hard_max);
    const len = try encodedLen(encoded);
    if (len == 0) return error.DecodeFailed;

    var width: c_int = 0;
    var height: c_int = 0;
    var channels: c_int = 0;
    if (c.stbi_info_from_memory(encoded.ptr, len, &width, &height, &channels) == 0) return error.Unsupported;
    if (width <= 0 or height <= 0) return error.DecodeFailed;
    const declared: Dims = .{ .width = @intCast(width), .height = @intCast(height) };
    if (area(declared) > hard_max) return error.TooManyPixels;

    var decoded_width: c_int = 0;
    var decoded_height: c_int = 0;
    var decoded_channels: c_int = 0;
    const raw = c.stbi_load_from_memory(encoded.ptr, len, &decoded_width, &decoded_height, &decoded_channels, 4) orelse
        return error.DecodeFailed;
    defer c.stbi_image_free(raw);
    if (decoded_width <= 0 or decoded_height <= 0) return error.DecodeFailed;
    const full: Dims = .{ .width = @intCast(decoded_width), .height = @intCast(decoded_height) };
    const full_area = area(full);
    if (full_area > hard_max) return error.TooManyPixels;
    const rgba = raw[0..try bytesFor(full_area)];

    if (full_area <= pixels_max) {
        const pixels = try allocator.alloc(u8, rgba.len);
        errdefer allocator.free(pixels);
        @memcpy(pixels, rgba);
        return .{ .width = full.width, .height = full.height, .pixels = pixels };
    }
    return downscale(allocator, rgba, full, pixels_max);
}

fn encodedLen(encoded: []const u8) Error!c_int {
    if (encoded.len == 0) return error.Unsupported;
    return std.math.cast(c_int, encoded.len) orelse return error.DecodeFailed;
}

fn area(dims: Dims) u64 {
    return @as(u64, dims.width) * dims.height;
}

fn bytesFor(pixel_count: u64) Error!usize {
    assert(pixel_count <= pixels_hard_max);
    const bytes = std.math.mul(u64, pixel_count, 4) catch return error.TooManyPixels;
    return std.math.cast(usize, bytes) orelse error.TooManyPixels;
}

/// Integer box filter: the smallest `k` whose `⌈w/k⌉ × ⌈h/k⌉` fits `pixels_max`, averaging each
/// k×k block. Alpha is averaged straight (not premultiplied), as stb decodes it; the error only
/// shows on transparent edges of downscaled images.
fn downscale(
    allocator: std.mem.Allocator,
    rgba: []const u8,
    full: Dims,
    pixels_max: u64,
) Error!Bitmap {
    assert(rgba.len == @as(usize, full.width) * @as(usize, full.height) * 4);
    var factor: u32 = 1;
    while (@as(u64, divCeil(full.width, factor)) * divCeil(full.height, factor) > pixels_max) {
        factor += 1;
        if (factor > full.width and factor > full.height) return error.TooManyPixels;
    }
    const out: Dims = .{ .width = divCeil(full.width, factor), .height = divCeil(full.height, factor) };
    const pixels = try allocator.alloc(u8, try bytesFor(area(out)));
    errdefer allocator.free(pixels);
    var oy: u32 = 0;
    while (oy < out.height) : (oy += 1) {
        const y0 = oy * factor;
        const y1 = @min(full.height, y0 + factor);
        var ox: u32 = 0;
        while (ox < out.width) : (ox += 1) {
            const x0 = ox * factor;
            const x1 = @min(full.width, x0 + factor);
            var sums: [4]u32 = @splat(0);
            var count: u32 = 0;
            var y = y0;
            while (y < y1) : (y += 1) {
                var x = x0;
                while (x < x1) : (x += 1) {
                    const at = (@as(usize, y) * @as(usize, full.width) + @as(usize, x)) * 4;
                    for (0..4) |channel| sums[channel] += rgba[at + channel];
                    count += 1;
                }
            }
            const to = (@as(usize, oy) * @as(usize, out.width) + @as(usize, ox)) * 4;
            for (0..4) |channel| pixels[to + channel] = @intCast(sums[channel] / count);
        }
    }
    return .{ .width = out.width, .height = out.height, .pixels = pixels };
}

fn divCeil(value: u32, by: u32) u32 {
    assert(by >= 1);
    return @intCast(std.math.divCeil(u32, value, by) catch unreachable);
}

const testing = std.testing;

/// 2×2 RGBA: red, green / blue, half-transparent yellow.
const png_2x2 = [_]u8{
    137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13,
    73, 72, 68, 82, 0, 0, 0, 2, 0, 0, 0, 2,
    8, 6, 0, 0, 0, 114, 182, 13, 36, 0, 0, 0,
    20, 73, 68, 65, 84, 120, 218, 99, 248, 207, 192, 240,
    31, 12, 129, 52, 16, 48, 52, 0, 0, 71, 75, 8,
    121, 195, 37, 135, 235, 0, 0, 0, 0, 73, 69, 78,
    68, 174, 66, 96, 130,
};

/// 4×4 RGBA in four uniform 2×2 blocks (10,20,30), (40,50,60), (70,80,90), (100,110,120).
const png_4x4 = [_]u8{
    137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13,
    73, 72, 68, 82, 0, 0, 0, 4, 0, 0, 0, 4,
    8, 6, 0, 0, 0, 169, 241, 158, 126, 0, 0, 0,
    34, 73, 68, 65, 84, 120, 218, 99, 224, 18, 145, 251,
    15, 194, 26, 70, 54, 96, 204, 128, 33, 224, 22, 16,
    245, 31, 132, 83, 242, 42, 192, 24, 67, 0, 0, 62,
    193, 28, 33, 74, 217, 72, 141, 0, 0, 0, 0, 73,
    69, 78, 68, 174, 66, 96, 130,
};

test "info and decode a PNG: size, RGBA order, alpha" {
    const dims = try info(&png_2x2);
    try testing.expectEqual(@as(u32, 2), dims.width);
    try testing.expectEqual(@as(u32, 2), dims.height);

    var bitmap = try decode(testing.allocator, &png_2x2);
    defer bitmap.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 2), bitmap.width);
    try testing.expectEqual(@as(u32, 2), bitmap.height);
    try testing.expectEqual(@as(usize, 16), bitmap.pixels.len);
    try testing.expectEqualSlices(u8, &.{
        255, 0,   0,   255,
        0,   255, 0,   255,
        0,   0,   255, 255,
        255, 255, 0,   128,
    }, bitmap.pixels);
}

test "a 4×4 decodes to 2×2 by box averaging when over the pixel budget" {
    var bitmap = try decodeLimited(testing.allocator, &png_4x4, 4, 16);
    defer bitmap.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 2), bitmap.width);
    try testing.expectEqual(@as(u32, 2), bitmap.height);
    try testing.expectEqualSlices(u8, &.{
        10,  20,  30,  255,
        40,  50,  60,  255,
        70,  80,  90,  255,
        100, 110, 120, 255,
    }, bitmap.pixels);
}

test "the hard pixel cap refuses before decoding" {
    try testing.expectError(error.TooManyPixels, decodeLimited(testing.allocator, &png_4x4, 15, 15));
    // `info` uses the production hard cap (128 MP), so only `decodeLimited` can exercise the
    // check without a huge fixture; the same `area(declared) > hard_max` runs there.
}

test "not an image: empty, junk, and a bare header" {
    try testing.expectError(error.Unsupported, decode(testing.allocator, &.{}));
    try testing.expectError(error.Unsupported, decode(testing.allocator, "not a png at all"));
    try testing.expectError(error.Unsupported, decode(testing.allocator, png_2x2[0..8]));
    try testing.expectError(error.DecodeFailed, decode(testing.allocator, png_2x2[0 .. png_2x2.len - 12]));
}

test "arbitrary bytes neither crash nor allocate past a small cap" {
    var prng = std.Random.DefaultPrng.init(0x5eed_1234);
    const random = prng.random();
    var buffer: [2048]u8 = undefined;
    var round: usize = 0;
    while (round < 4000) : (round += 1) {
        const len = random.uintLessThan(usize, buffer.len);
        random.bytes(buffer[0..len]);
        // A 1 MP hard cap keeps a crafted header's allocation under 4 MiB.
        if (decodeLimited(testing.allocator, buffer[0..len], 1024, 1 << 20)) |decoded| {
            var bitmap = decoded;
            try testing.expect(bitmap.width <= 1024 and bitmap.height <= 1024);
            bitmap.deinit(testing.allocator);
        } else |err| switch (err) {
            error.Unsupported, error.DecodeFailed, error.TooManyPixels => {},
            error.OutOfMemory => return err,
        }
    }
}
