//! Decoded-image types shared by the two decoders (DESIGN §14): `decode.zig` (stb_image) and
//! `svg.zig` (lunasvg). Types only, so neither decoder imports the other.
const std = @import("std");
const limits = @import("limits");

const assert = std.debug.assert;

/// The largest area a decoder accepts at all (before an optional downscale). 2 ×
/// `image_pixels_max`: past it a full RGBA temporary would be 512 MiB, and no reader needs a
/// bigger picture than a 100 MP photo.
pub const pixels_hard_max: u64 = 2 * limits.image_pixels_max;

/// The failures both decoders report. The app maps all but `OutOfMemory` to `undecodable`.
pub const Error = error{
    /// Not an image format this decoder handles (or too short to hold a header).
    Unsupported,
    /// A header the decoder accepts but a body it cannot decode (truncated, corrupt, over a cap).
    DecodeFailed,
    /// `width × height` is past a pixel cap; refused before any pixel allocation.
    TooManyPixels,
    OutOfMemory,
};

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

pub fn area(dims: Dims) u64 {
    return @as(u64, dims.width) * dims.height;
}
