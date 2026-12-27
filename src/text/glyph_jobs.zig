//! Glyph rasterisation on the worker threads (M3 task 7b, DESIGN §7 "Glyph upload"): what crosses
//! threads, and each worker's own FreeType state. Which glyphs go and when is decided elsewhere:
//! a frame queues the misses its deadline leaves out (`glyph_cache.zig`), the app packs them into
//! jobs and runs them (`app/workers.zig`).
//!
//! A raster job is a `Batch`: the UI thread writes its misses, the one worker that pops it writes
//! the results and the bitmaps, the UI thread reads them after the result ring hands it back (the
//! rings' release/acquire pairs order both hand-offs). Only the UI thread touches the atlas.
//!
//! Fault model: a glyph FreeType can't draw is logged and comes back `failed` (the UI caches it as
//! an empty glyph, as when it rasterises one itself). A face the worker can't open, or a bitmap
//! the job's slab has no room left for, comes back `undone`: nothing is cached, so the next frame
//! meets the miss again and rasterises or queues it anew.
//! Memory: a `Rasterizer` reserves FreeType's 1 MiB output buffer; its faces are FreeType's mallocs
//! (ADR-005's exception), opened on the first glyph of each face (lazy, like the fallback faces of
//! ADR-019: most documents need a handful of the 176). A `Batch` is fixed (`limits.zig`).
//! Threads: a `Rasterizer` belongs to one worker. Its faces read the font bytes the UI thread's
//! `FaceTable` mapped, which stay mapped until the workers have stopped. FreeType is thread-safe
//! with one `FT_Library` per thread (its documentation's rule).
const std = @import("std");
const limits = @import("limits");
const core = @import("core");
const fonts = @import("fonts");
const ft = @import("ft.zig");
const atlas = @import("atlas.zig");

const assert = std.debug.assert;
const log = std.log.scoped(.glyphs);

/// The font file a glyph is drawn from.
pub const Source = struct {
    /// The face whose bytes these are: the request's, or the face drawing in its place when it
    /// failed to open (`FaceTable.fallback_on_error`). A worker keeps one FreeType face per id.
    face: fonts.FaceId,
    bytes: [*]const u8,
    bytes_len: u32,
    /// The face's index in its file (TrueType collections).
    index: u32,
    format: ft.Format,
};

/// A glyph for a worker to rasterise. Its key says which (bin 0 for colour glyphs).
pub const Miss = struct {
    key: atlas.Key,
    source: Source,
};

pub const Status = enum(u8) {
    /// Rasterised: its bitmap is in the batch's slab.
    done,
    /// FreeType can't draw it (logged): cache it as an empty glyph.
    failed,
    /// Not rasterised (no room in the slab, or the face didn't open here): forget it.
    undone,
};

pub const Result = struct {
    status: Status = .undone,
    width: u16 = 0,
    height: u16 = 0,
    left: i16 = 0,
    top: i16 = 0,
    /// Where its pixels start in the slab.
    offset: u32 = 0,
};

pub const Batch = struct {
    len: u32,
    /// Prefetched glyphs (M3 task 7b-2): nothing shown needs them yet.
    prefetch: bool,
    misses: [limits.raster_batch_glyphs]Miss,
    results: [limits.raster_batch_glyphs]Result,
    /// Slab bytes the results use, packed from 0.
    slab_used: u32,
    slab: [limits.raster_batch_bytes]u8,

    /// UI thread, before handing it over: empties it.
    pub fn reset(batch: *Batch, prefetch: bool) void {
        batch.len = 0;
        batch.prefetch = prefetch;
        batch.slab_used = 0;
    }

    pub fn add(batch: *Batch, miss: Miss) void {
        assert(batch.len < limits.raster_batch_glyphs);
        batch.misses[batch.len] = miss;
        batch.results[batch.len] = .{};
        batch.len += 1;
    }

    pub fn full(batch: *const Batch) bool {
        return batch.len == limits.raster_batch_glyphs;
    }

    /// The bitmap of result `i` (status `done` or `failed`; a failed one is empty).
    pub fn image(batch: *const Batch, i: u32) atlas.Image {
        assert(i < batch.len and batch.results[i].status != .undone);
        const result = batch.results[i];
        const bytes = @as(usize, result.width) * result.height * batch.misses[i].source.format.bytesPerPixel();
        assert(result.offset + bytes <= batch.slab_used);
        return .{
            .width = result.width,
            .height = result.height,
            .left = result.left,
            .top = result.top,
            .pixels = batch.slab[result.offset..][0..bytes],
        };
    }
};

/// A worker's FreeType: its own library and faces, and an output buffer.
pub const Rasterizer = struct {
    library: ft.Library,
    faces: [limits.font_faces_max]?ft.Face,
    /// Faces that didn't open here: their glyphs come back `undone` (logged once).
    failed: std.StaticBitSet(limits.font_faces_max),
    arena: core.BoundedArena,
    scratch: []u8,

    pub const InitError = ft.Error || core.BoundedArena.InitError;

    /// In place: 12 KiB of face slots.
    pub fn init(rasterizer: *Rasterizer) InitError!void {
        rasterizer.arena = try .init(ft.scratch_bytes);
        errdefer rasterizer.arena.deinit();
        // Can't fail: the arena is exactly this size and page-aligned.
        rasterizer.scratch = rasterizer.arena.alloc(ft.scratch_bytes, .fromByteUnits(64)) catch unreachable;
        rasterizer.library = try .init();
        rasterizer.faces = @splat(null);
        rasterizer.failed = .empty;
    }

    pub fn deinit(rasterizer: *Rasterizer) void {
        for (&rasterizer.faces) |*slot| if (slot.*) |*face| face.close();
        rasterizer.library.deinit();
        rasterizer.arena.deinit();
        rasterizer.* = undefined;
    }

    /// Closes every face the worker opened and forgets which failed, so the next glyph of each
    /// face opens it again from the bytes the (possibly new) `FaceTable` now maps. Called on a
    /// worker before its next job when the text epoch moved on (a live font-stack swap).
    pub fn resetFaces(rasterizer: *Rasterizer) void {
        for (&rasterizer.faces) |*slot| if (slot.*) |*face| face.close();
        rasterizer.faces = @splat(null);
        rasterizer.failed = .empty;
    }

    /// Rasterises the batch's miss `i` into its slab and fills its result.
    pub fn rasterize(rasterizer: *Rasterizer, batch: *Batch, i: u32) void {
        assert(i < batch.len);
        const miss = batch.misses[i];
        const result = &batch.results[i];
        const face = rasterizer.faceFor(miss.source) orelse {
            result.* = .{ .status = .undone };
            return;
        };
        assert(face.format == miss.source.format);
        const bitmap = face.rasterize(miss.key.glyph, miss.key.size_64, miss.key.bin, rasterizer.scratch) catch |err| {
            log.warn("face {d} glyph {d} at {d}/64 px: {t}; drawn as nothing", .{ miss.key.face, miss.key.glyph, miss.key.size_64, err });
            result.* = .{ .status = .failed, .offset = batch.slab_used };
            return;
        };
        const bytes: u32 = @intCast(bitmap.pixels.len);
        if (bytes > batch.slab.len - batch.slab_used) {
            result.* = .{ .status = .undone };
            return;
        }
        @memcpy(batch.slab[batch.slab_used..][0..bytes], bitmap.pixels);
        result.* = .{
            .status = .done,
            .width = bitmap.width,
            .height = bitmap.height,
            .left = bitmap.left,
            .top = bitmap.top,
            .offset = batch.slab_used,
        };
        batch.slab_used += bytes;
    }

    fn faceFor(rasterizer: *Rasterizer, source: Source) ?*ft.Face {
        assert(source.face < limits.font_faces_max);
        if (rasterizer.faces[source.face]) |*opened| return opened;
        if (rasterizer.failed.isSet(source.face)) return null;
        // ≈ 0.6 ms with the library's set-up (ADR-046's prototype), once per face and worker.
        if (ft.Face.open(&rasterizer.library, source.bytes[0..source.bytes_len], source.index)) |opened| {
            rasterizer.faces[source.face] = opened;
            return &rasterizer.faces[source.face].?;
        } else |err| {
            log.warn("a worker cannot open face {d} ({t}): the UI thread rasterises its glyphs", .{ source.face, err });
            rasterizer.failed.set(source.face);
            return null;
        }
    }
};

/// The glyphs queued for or rasterising on the workers, by atlas key: a frame that meets one
/// leaves it to them instead of rasterising it twice. Open addressing, linear probing, deletion
/// by backward shift (no tombstones), at most half full. UI thread only.
pub const KeySet = struct {
    /// 0: empty; otherwise the key's 48 bits + 1.
    slots: []u64,
    len: u32,

    pub const capacity = limits.raster_in_flight_max;
    pub const slots_len = 2 * capacity;
    const shift: u6 = @intCast(64 - @as(u32, std.math.log2_int(u64, slots_len)));

    comptime {
        assert(std.math.isPowerOfTwo(slots_len));
    }

    /// `slots`: `slots_len` of them, from an arena that outlives the set.
    pub fn init(slots: []u64) KeySet {
        assert(slots.len == slots_len);
        @memset(slots, 0);
        return .{ .slots = slots, .len = 0 };
    }

    pub fn contains(set: *const KeySet, key: atlas.Key) bool {
        return set.find(key) != null;
    }

    /// Adds `key`, which must not be in the set; the caller keeps `len` below `capacity`.
    pub fn put(set: *KeySet, key: atlas.Key) void {
        assert(set.len < capacity);
        const value = encode(key);
        var i = home(value);
        while (set.slots[i] != 0) : (i = (i + 1) & (slots_len - 1)) assert(set.slots[i] != value);
        set.slots[i] = value;
        set.len += 1;
    }

    /// Removes `key`, which must be in the set.
    pub fn remove(set: *KeySet, key: atlas.Key) void {
        var hole = set.find(key).?;
        set.slots[hole] = 0;
        set.len -= 1;
        // Backward shift: move each later entry of the cluster into the hole unless its home lies
        // cyclically in (hole, i], where a lookup starting at its home would never pass the hole.
        var i = (hole + 1) & (slots_len - 1);
        while (set.slots[i] != 0) : (i = (i + 1) & (slots_len - 1)) {
            const at = home(set.slots[i]);
            const reachable = if (hole <= i) (at > hole and at <= i) else (at > hole or at <= i);
            if (reachable) continue;
            set.slots[hole] = set.slots[i];
            set.slots[i] = 0;
            hole = i;
        }
    }

    fn find(set: *const KeySet, key: atlas.Key) ?usize {
        const value = encode(key);
        var i = home(value);
        while (set.slots[i] != 0) : (i = (i + 1) & (slots_len - 1)) {
            if (set.slots[i] == value) return i;
        }
        return null;
    }

    fn encode(key: atlas.Key) u64 {
        return @as(u64, @as(u48, @bitCast(key))) + 1;
    }

    fn home(value: u64) usize {
        return @intCast((value *% 0x9E37_79B9_7F4A_7C15) >> shift);
    }
};

const testing = std.testing;

test "KeySet: put, contains, remove keep every other key findable" {
    const slots = try testing.allocator.alloc(u64, KeySet.slots_len);
    defer testing.allocator.free(slots);
    var set: KeySet = .init(slots);
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    // A model: which of 3 000 keys are in. Random puts and removes up to capacity.
    const keys_len = 3000;
    var keys: [keys_len]atlas.Key = undefined;
    for (&keys, 0..) |*key, i| key.* = .{ .glyph = @intCast(i), .size_64 = 16 * 64, .face = @intCast(i % 7), .bin = @intCast(i % 4) };
    var in: std.StaticBitSet(keys_len) = .empty;
    for (0..50_000) |_| {
        const i = random.uintLessThan(usize, keys_len);
        if (in.isSet(i)) {
            set.remove(keys[i]);
            in.unset(i);
        } else if (set.len < KeySet.capacity) {
            set.put(keys[i]);
            in.set(i);
        }
    }
    try testing.expectEqual(@as(u32, @intCast(in.count())), set.len);
    for (keys, 0..) |key, i| try testing.expectEqual(in.isSet(i), set.contains(key));
}

test "Rasterizer: a batch's bitmaps match the UI thread's, an unopenable face comes back undone" {
    var set: fonts.FontSet = undefined;
    try set.init();
    defer set.deinit();
    var faces: @import("faces.zig").FaceTable = undefined;
    try faces.init(&set);
    defer faces.deinit();
    const rasterizer = try testing.allocator.create(Rasterizer);
    defer testing.allocator.destroy(rasterizer);
    try rasterizer.init();
    defer rasterizer.deinit();
    const batch = try testing.allocator.create(Batch);
    defer testing.allocator.destroy(batch);
    const scratch = try testing.allocator.alloc(u8, ft.scratch_bytes);
    defer testing.allocator.free(scratch);

    const id = fonts.FontSet.primaryId(.body, .regular);
    const bytes = faces.font(id).bytes();
    const source: Source = .{ .face = id, .bytes = bytes.ptr, .bytes_len = @intCast(bytes.len), .index = set.face(id).index, .format = .mask };
    batch.reset(false);
    for (36..40) |glyph| batch.add(.{ .key = .{ .glyph = @intCast(glyph), .size_64 = 16 * 64, .face = @intCast(id), .bin = 1 }, .source = source });
    // Bytes that aren't a font: the worker gives the glyph back.
    batch.add(.{ .key = .{ .glyph = 36, .size_64 = 16 * 64, .face = 9, .bin = 0 }, .source = .{ .face = 9, .bytes = "not a font".ptr, .bytes_len = 10, .index = 0, .format = .mask } });
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    for (0..batch.len) |i| rasterizer.rasterize(batch, @intCast(i));

    for (0..4) |i| {
        try testing.expectEqual(Status.done, batch.results[i].status);
        const expected = try faces.raster(id).rasterize(batch.misses[i].key.glyph, 16 * 64, 1, scratch);
        const got = batch.image(@intCast(i));
        try testing.expectEqual(expected.width, got.width);
        try testing.expectEqual(expected.top, got.top);
        try testing.expectEqualSlices(u8, expected.pixels, got.pixels);
    }
    try testing.expectEqual(Status.undone, batch.results[4].status);
}
