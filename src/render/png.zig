//! PNG encoder for headless renders and goldens (ADR-017), plus a decoder for the same subset
//! (the golden diff reads our own PNGs back). Subset: 8-bit RGBA, no interlace, filter type 0
//! (None) on every row, one IDAT chunk, zlib from `std.compress.flate`. Pure: the caller provides
//! pixels, scratch memory and the writer.
//!
//! Fault model: wrong buffer sizes are caller bugs (asserted; the `*Bytes` functions give the
//! sizes). Compressed output past the reserved bound (only pathological noise gets near it) is
//! `error.PngTooLarge`. The decoder rejects anything outside the subset with `error.Unsupported`,
//! and bad signatures, CRCs or zlib data with `error.Corrupt`. It never reads out of bounds.
const std = @import("std");
const flate = std.compress.flate;
const Crc32 = std.hash.Crc32;

const assert = std.debug.assert;

pub const EncodeError = error{ PngTooLarge, WriteFailed };
pub const DecodeError = error{ Corrupt, Unsupported };

pub const Header = struct { width_px: u32, height_px: u32 };

const signature = "\x89PNG\r\n\x1a\n";
const bytes_per_pixel = 4;
/// IHDR tail: bit depth 8, colour type 6 (RGBA), deflate, filter method 0, no interlace.
const ihdr_format = [5]u8{ 8, 6, 0, 0, 0 };
const filter_none: u8 = 0;

/// Bytes of the filtered scanlines: one filter byte, then the row.
fn scanlinesBytes(header: Header) usize {
    return (1 + @as(usize, header.width_px) * bytes_per_pixel) * header.height_px;
}

/// A bound on the zlib stream. std's compressor falls back to stored blocks only for blocks
/// without matches, so there is no tight bound. Huffman-coded literals cost at most 9 bits in
/// fixed blocks, so 1.25× plus headers is generous.
fn compressedBytesMax(header: Header) usize {
    const raw = scanlinesBytes(header);
    return raw + raw / 4 + 4096;
}

/// Scratch `encode` needs: the compressor's window plus the compressed stream.
pub fn encodeScratchBytes(header: Header) usize {
    return flate.max_window_len + compressedBytesMax(header);
}

/// Scratch `decode` needs: the decompressor's window plus the filtered scanlines.
pub fn decodeScratchBytes(header: Header) usize {
    return flate.max_window_len + scanlinesBytes(header);
}

pub fn encode(writer: *std.Io.Writer, header: Header, rgba: []const u8, scratch: []u8) EncodeError!void {
    assert(header.width_px > 0 and header.height_px > 0);
    const row_bytes = @as(usize, header.width_px) * bytes_per_pixel;
    assert(rgba.len == row_bytes * header.height_px);
    assert(scratch.len >= encodeScratchBytes(header));

    const window = scratch[0..flate.max_window_len];
    var compressed: std.Io.Writer = .fixed(scratch[flate.max_window_len..][0..compressedBytesMax(header)]);
    // A full `compressed` buffer surfaces as WriteFailed from the compressor: the bound was hit.
    var compress = flate.Compress.init(&compressed, window, .zlib, .fastest) catch return error.PngTooLarge;
    for (0..header.height_px) |row| {
        compress.writer.writeByte(filter_none) catch return error.PngTooLarge;
        compress.writer.writeAll(rgba[row * row_bytes ..][0..row_bytes]) catch return error.PngTooLarge;
    }
    compress.finish() catch return error.PngTooLarge;

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], header.width_px, .big);
    std.mem.writeInt(u32, ihdr[4..8], header.height_px, .big);
    ihdr[8..13].* = ihdr_format;
    try writer.writeAll(signature);
    try writeChunk(writer, "IHDR", &ihdr);
    try writeChunk(writer, "IDAT", compressed.buffered());
    try writeChunk(writer, "IEND", "");
}

/// length (big-endian u32) · kind · data · CRC-32 of kind and data.
fn writeChunk(writer: *std.Io.Writer, kind: *const [4]u8, data: []const u8) error{WriteFailed}!void {
    assert(data.len <= std.math.maxInt(i32)); // PNG's chunk length limit is 2^31 - 1.
    var crc: Crc32 = .init();
    crc.update(kind);
    crc.update(data);
    try writer.writeInt(u32, @intCast(data.len), .big);
    try writer.writeAll(kind);
    try writer.writeAll(data);
    try writer.writeInt(u32, crc.final(), .big);
}

const Chunk = struct { kind: [4]u8, data: []const u8 };

/// Splits `png` into its chunks, checking each CRC. Returns null after IEND.
const ChunkIterator = struct {
    bytes: []const u8,
    offset: usize = signature.len,

    fn next(iterator: *ChunkIterator) DecodeError!?Chunk {
        const rest = iterator.bytes[iterator.offset..];
        if (rest.len < 12) return error.Corrupt;
        const length = std.mem.readInt(u32, rest[0..4], .big);
        if (length > rest.len - 12) return error.Corrupt;
        const chunk: Chunk = .{ .kind = rest[4..8].*, .data = rest[8..][0..length] };
        if (Crc32.hash(rest[4 .. 8 + length]) != std.mem.readInt(u32, rest[8 + length ..][0..4], .big)) {
            return error.Corrupt;
        }
        iterator.offset += 12 + length;
        return if (std.mem.eql(u8, &chunk.kind, "IEND")) null else chunk;
    }
};

/// Reads the size so the caller can size `rgba` and the scratch for `decode`.
pub fn decodeHeader(png: []const u8) DecodeError!Header {
    if (png.len < signature.len or !std.mem.eql(u8, png[0..signature.len], signature)) return error.Corrupt;
    var chunks: ChunkIterator = .{ .bytes = png };
    const first = try chunks.next() orelse return error.Corrupt;
    if (!std.mem.eql(u8, &first.kind, "IHDR") or first.data.len != 13) return error.Corrupt;
    if (!std.mem.eql(u8, first.data[8..13], &ihdr_format)) return error.Unsupported;
    const header: Header = .{
        .width_px = std.mem.readInt(u32, first.data[0..4], .big),
        .height_px = std.mem.readInt(u32, first.data[4..8], .big),
    };
    if (header.width_px == 0 or header.height_px == 0) return error.Corrupt;
    return header;
}

/// Decodes a PNG of our subset into `rgba` (tightly packed rows, sized from `decodeHeader`).
pub fn decode(png: []const u8, rgba: []u8, scratch: []u8) DecodeError!Header {
    const header = try decodeHeader(png);
    const row_bytes = @as(usize, header.width_px) * bytes_per_pixel;
    assert(rgba.len == row_bytes * header.height_px);
    assert(scratch.len >= decodeScratchBytes(header));

    var chunks: ChunkIterator = .{ .bytes = png };
    _ = try chunks.next(); // IHDR, checked by decodeHeader.
    var idat: ?[]const u8 = null;
    while (try chunks.next()) |chunk| {
        if (!std.mem.eql(u8, &chunk.kind, "IDAT")) continue; // Ancillary chunks don't matter here.
        if (idat != null) return error.Unsupported; // `encode` writes exactly one IDAT.
        idat = chunk.data;
    }
    var input: std.Io.Reader = .fixed(idat orelse return error.Corrupt);
    var decompress: flate.Decompress = .init(&input, .zlib, scratch[0..flate.max_window_len]);
    const scanlines = scratch[flate.max_window_len..][0..scanlinesBytes(header)];
    decompress.reader.readSliceAll(scanlines) catch return error.Corrupt;
    for (0..header.height_px) |row| {
        const scanline = scanlines[row * (1 + row_bytes) ..][0 .. 1 + row_bytes];
        if (scanline[0] != filter_none) return error.Unsupported;
        @memcpy(rgba[row * row_bytes ..][0..row_bytes], scanline[1..]);
    }
    return header;
}

const testing = std.testing;

test "encode then decode gives back the same pixels" {
    const header: Header = .{ .width_px = 3, .height_px = 2 };
    const rgba = [_]u8{
        0x0d, 0x11, 0x17, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0x00, 0x00,
        0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde, 0xf0, 0x01, 0x02, 0x03, 0x04,
    };
    var png_buffer: [512]u8 = undefined;
    var png: std.Io.Writer = .fixed(&png_buffer);
    const scratch = try testing.allocator.alloc(u8, @max(encodeScratchBytes(header), decodeScratchBytes(header)));
    defer testing.allocator.free(scratch);
    try encode(&png, header, &rgba, scratch);

    try testing.expectEqualStrings(signature, png.buffered()[0..8]);
    var decoded: [rgba.len]u8 = undefined;
    try testing.expectEqual(header, try decode(png.buffered(), &decoded, scratch));
    try testing.expectEqualSlices(u8, &rgba, &decoded);
}

test "a flipped byte is caught by the chunk CRC" {
    const header: Header = .{ .width_px = 1, .height_px = 1 };
    var png_buffer: [256]u8 = undefined;
    var png: std.Io.Writer = .fixed(&png_buffer);
    const scratch = try testing.allocator.alloc(u8, @max(encodeScratchBytes(header), decodeScratchBytes(header)));
    defer testing.allocator.free(scratch);
    try encode(&png, header, &.{ 1, 2, 3, 4 }, scratch);
    var corrupted = png_buffer;
    corrupted[signature.len + 8] ^= 0x01; // First byte of the IHDR width.
    var decoded: [4]u8 = undefined;
    try testing.expectError(error.Corrupt, decode(corrupted[0..png.end], &decoded, scratch));
}

test "a solid 900x400 canvas compresses to a few KiB" {
    const header: Header = .{ .width_px = 900, .height_px = 400 };
    const rgba = try testing.allocator.alloc(u8, 900 * 400 * 4);
    defer testing.allocator.free(rgba);
    for (0..900 * 400) |pixel| rgba[pixel * 4 ..][0..4].* = .{ 0x0d, 0x11, 0x17, 0xff };
    const scratch = try testing.allocator.alloc(u8, encodeScratchBytes(header));
    defer testing.allocator.free(scratch);
    var png: std.Io.Writer.Allocating = .init(testing.allocator);
    defer png.deinit();
    try encode(&png.writer, header, rgba, scratch);
    try testing.expect(png.written().len < 8 * 1024); // 1.44 MB of pixels.
}
