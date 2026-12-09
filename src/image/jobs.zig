//! One image decode job (DESIGN §14; M5 task 1c): the worker side of a local path or base64
//! `data:` URL. Pure with respect to the app: the caller passes the document directory, the
//! worker reads and decodes, and the result owns its bitmap until the caller stores or frees it.
//!
//! Fault model: arbitrary bytes and hrefs are safe. A file that is missing or unreadable is
//! `missing`; bytes that aren't an image stb accepts (or a `data:` payload that isn't base64) are
//! `undecodable`; allocation failure is `out_of_memory`. The encoded bytes are capped at
//! `limits.image_encoded_bytes_max` before a buffer is allocated.
//!
//! Back-of-envelope (1c): reading a 1.6 MB PNG is ≈ 0.5 ms; decoding is 5–10 ms for 1.4 MP and
//! 200–400 ms for a 64 MP photo (the decoder's stb temporary is the flagged C exception). A job
//! allocates the encoded bytes plus the decoded bitmap (≤ 256 MiB, the cache budget); both are
//! freed by the caller once the bitmap is in the decoded-image LRU.
const std = @import("std");
const limits = @import("limits");
const decode = @import("decode.zig");
const source = @import("source.zig");

const assert = std.debug.assert;

pub const Source = union(enum) {
    /// `href` resolved against `dir` (the document's directory) on the worker.
    local: struct { href: []const u8, dir: []const u8 },
    /// The whole `data:` URL; the worker checks it is base64 and decodes it.
    data: []const u8,
};

pub const Outcome = union(enum) {
    /// RGBA8, allocated with the allocator passed to `run`.
    decoded: decode.Bitmap,
    missing,
    undecodable,
    out_of_memory,
};

/// Reads (or base64-decodes) and decodes an image. `allocator` owns both the temporary encoded
/// bytes (freed here) and the returned bitmap (freed by the caller).
pub fn run(io: std.Io, allocator: std.mem.Allocator, source_in: Source) Outcome {
    return switch (source_in) {
        .local => |local| runLocal(io, allocator, local.href, local.dir),
        .data => |href| runData(allocator, href),
    };
}

fn runLocal(io: std.Io, allocator: std.mem.Allocator, href: []const u8, dir: []const u8) Outcome {
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = source.resolveLocal(href, dir, &path_buffer) catch return .missing;
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return .missing;
    defer file.close(io);
    const size_bytes = file.length(io) catch return .missing;
    if (size_bytes == 0 or size_bytes > limits.image_encoded_bytes_max) return .undecodable;
    const encoded = allocator.alloc(u8, @intCast(size_bytes)) catch return .out_of_memory;
    defer allocator.free(encoded);
    var read_bytes: usize = 0;
    while (read_bytes < encoded.len) {
        const count = file.readPositional(io, &.{encoded[read_bytes..]}, read_bytes) catch return .missing;
        if (count == 0) break; // Shrank since `length`.
        read_bytes += count;
    }
    if (read_bytes == 0) return .undecodable;
    return decodeOutcome(allocator, encoded[0..read_bytes]);
}

fn runData(allocator: std.mem.Allocator, href: []const u8) Outcome {
    const data = source.parseData(href) orelse return .undecodable;
    // Base64 is 4 source bytes per 3 decoded ones; the +3 covers a final partial group.
    const bound = data.payload.len / 4 * 3 + 3;
    if (bound > limits.image_encoded_bytes_max) return .undecodable;
    if (bound == 0) return .undecodable;
    const encoded = allocator.alloc(u8, bound) catch return .out_of_memory;
    defer allocator.free(encoded);
    const len = source.decodeBase64(href, encoded) catch return .undecodable;
    if (len == 0) return .undecodable;
    return decodeOutcome(allocator, encoded[0..len]);
}

fn decodeOutcome(allocator: std.mem.Allocator, encoded: []const u8) Outcome {
    const bitmap = decode.decode(allocator, encoded) catch |err| switch (err) {
        error.Unsupported, error.DecodeFailed, error.TooManyPixels => return .undecodable,
        error.OutOfMemory => return .out_of_memory,
    };
    assert(bitmap.width > 0 and bitmap.height > 0);
    return .{ .decoded = bitmap };
}

/// Frees an outcome's bitmap (if it has one) with the allocator `run` decoded it with.
pub fn deinitOutcome(outcome: *Outcome, allocator: std.mem.Allocator) void {
    switch (outcome.*) {
        .decoded => |*bitmap| bitmap.deinit(allocator),
        else => {},
    }
    outcome.* = .missing;
}

const testing = std.testing;

/// A 1×1 opaque black PNG, the same image the `m5-images` fixture's data URL carries.
const png_1x1 = [_]u8{
    137, 80, 78, 71,  13, 10,  26,  10,  0,   0,   0,   13,
    73,  72, 68, 82,  0,  0,   0,   1,   0,   0,   0,   1,
    8,   6,  0,  0,   0,  31,  21,  196, 137, 0,   0,   0,
    13,  73, 68, 65,  84, 120, 218, 99,  252, 207, 192, 80,
    15,  0,  5,  131, 2,  127, 148, 111, 180, 89,  0,   0,
    0,   0,  73, 69,  78, 68,  174, 66,  96,  130,
};

const data_url = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAFgwJ/lG+0WQAAAABJRU5ErkJggg==";

test "a data URL decodes to a bitmap" {
    const outcome = run(testing.io, testing.allocator, .{ .data = data_url });
    try testing.expect(outcome == .decoded);
    var bitmap = outcome.decoded;
    defer bitmap.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 1), bitmap.width);
    try testing.expectEqual(@as(u32, 1), bitmap.height);
    try testing.expectEqual(@as(usize, 4), bitmap.pixels.len);
}

test "a local file decodes relative to the document's directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "image.png", .data = &png_1x1 });
    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const outcome = run(testing.io, testing.allocator, .{ .local = .{ .href = "image.png", .dir = dir } });
    try testing.expect(outcome == .decoded);
    var bitmap = outcome.decoded;
    defer bitmap.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 1), bitmap.width);
}

test "missing files, junk and unsupported data URLs are reported, never crash" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "junk.bin", .data = "not an image" });
    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try testing.expectEqual(Outcome.missing, run(testing.io, testing.allocator, .{ .local = .{ .href = "gone.png", .dir = dir } }));
    try testing.expectEqual(Outcome.undecodable, run(testing.io, testing.allocator, .{ .local = .{ .href = "junk.bin", .dir = dir } }));
    try testing.expectEqual(Outcome.undecodable, run(testing.io, testing.allocator, .{ .data = "data:image/png,not base64" }));
    try testing.expectEqual(Outcome.undecodable, run(testing.io, testing.allocator, .{ .data = "data:image/png;base64,%%%%" }));
    try testing.expectEqual(Outcome.undecodable, run(testing.io, testing.allocator, .{ .data = "data:image/png;base64," }));
}

test "arbitrary data URLs neither crash nor leak a bitmap" {
    var prng: std.Random.DefaultPrng = .init(0x1c_2c_3c);
    const random = prng.random();
    var bytes: [2048]u8 = undefined;
    var round: usize = 0;
    while (round < 3000) : (round += 1) {
        const len = random.uintLessThan(usize, bytes.len);
        random.bytes(bytes[0..len]);
        var outcome = run(testing.io, testing.allocator, .{ .data = bytes[0..len] });
        deinitOutcome(&outcome, testing.allocator);
    }
}
