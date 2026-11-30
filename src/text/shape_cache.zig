//! Word-level shape cache (DESIGN §5). Maps (face, features, word) to the glyphs HarfBuzz produced
//! for it, in design units, so they serve every pixel size.
//!
//! Granularity (user's choice, 2026-11-30, measured on a 57 KB README with Noto Sans, ReleaseFast):
//! words, as in Chrome. The itemizer splits items after each space (the space stays with its word)
//! and makes each CJK ideograph its own word. Opening the README costs 5.6 ms (5.2 ms shaping whole
//! runs). Shaping it all again (resize, zoom, another tab) costs 0.28 ms (31 ns per word) instead of
//! 5.2 ms, and an edit about 2 µs instead of 13 µs (estimated). Kerning across a space is lost:
//! none of the README's 385 paragraphs changed width.
//!
//! Storage: a log-structured ring. A record is a 16-byte header, the word's text (so a hit is an
//! exact compare, not just a hash match) and its glyphs, 16-byte aligned. New records go in at the
//! head; the oldest are evicted from the tail when the ring or the entry count is full. A hit on a
//! record in the older half of the ring copies it back to the head, so words in use survive and
//! one-off words expire (FIFO with reinsertion, an O(1) approximation of LRU). Records never move
//! otherwise, so a record that doesn't fit before the end of the ring leaves a `wrap` marker.
//! The index is an open-addressing table with linear probing, at most half full, with
//! backward-shift deletion (no tombstones to accumulate). A slot holds a 32-bit tag from the
//! hash and the record's position.
//!
//! Estimates for the hot path: hit = xxh3 of ~11 B (~5 ns) + 1–2 probes into a 1 MiB table
//! (one likely cache miss) + a header/text compare on the record's line ≈ 20–40 ns; the
//! measured hash-map stand-in took 31 ns. Miss = HarfBuzz (~0.5 µs fixed + ~0.1 µs/glyph) + one
//! record copy. Measured (`zig build bench`): a hit costs 24 ns per word. Memory: ring and table
//! reserved at init in a `BoundedArena` (9 MiB of address space), committed on touch; the
//! README's 2 567 words take 0.75 MiB (24-byte glyphs, with the nominal advance: hb.zig).
//!
//! Lifetime: a returned glyph slice is valid until the next `get` or `put` on the cache (either
//! may evict or move records). Layout copies glyphs into its own block right away.
//! Fault model: no errors after `init`. Size preconditions (word length, glyph count) are the
//! itemizer's limits and are asserted.
//! Threads: one owner (the UI thread, which runs layout).
const std = @import("std");
const limits = @import("limits");
const core = @import("core");
const fonts = @import("fonts");
const hb = @import("hb.zig");

const assert = std.debug.assert;
const Glyph = hb.Glyph;

/// OpenType feature sets a word can be shaped with. Only HarfBuzz's defaults for now.
pub const Features = enum(u8) { default };

pub const Key = struct {
    face: fonts.FaceId,
    features: Features = .default,
    text: []const u8,

    pub fn hash(key: Key) u64 {
        const seed = (@as(u64, key.face) << 8) | @intFromEnum(key.features);
        return std.hash.XxHash3.hash(seed, key.text);
    }
};

pub const ShapeCache = struct {
    arena: core.BoundedArena,
    table: []Slot,
    ring: []align(record_align) u8,
    /// Copy of a record's glyphs during reinsertion (the old record may be evicted to make room).
    scratch: []Glyph,
    /// Log offsets (bytes ever written): the ring position is `offset & (ring.len - 1)`.
    head: u64 = 0,
    tail: u64 = 0,
    entries_len: u32 = 0,
    entries_max: u32,
    stats: Stats = .{},

    pub const Options = struct {
        ring_bytes: usize = limits.shape_cache_bytes,
        entries_max: u32 = limits.shape_cache_entries,
    };

    pub const Stats = struct { hits: u64 = 0, misses: u64 = 0, evictions: u64 = 0, reinsertions: u64 = 0 };

    const record_align = 16;
    /// `tag` = high hash bits | 1 (0 = empty slot); `record` = ring position / `record_align`.
    const Slot = packed struct(u64) { tag: u32, record: u32 };
    const Header = extern struct {
        hash: u64,
        text_len: u16,
        glyph_len: u16,
        face: fonts.FaceId,
        features: Features,
        kind: Kind,
    };
    const Kind = enum(u8) { dead = 0, live = 1, wrap = 2 };

    comptime {
        assert(@sizeOf(Header) == record_align);
        assert(limits.shape_item_bytes_max <= std.math.maxInt(u16));
        assert(limits.shape_glyphs_max <= std.math.maxInt(u16));
        // The largest record fits a quarter of the default ring, so a wrap always makes progress.
        assert(recordSize(limits.shape_item_bytes_max, limits.shape_glyphs_max) * 4 <= limits.shape_cache_bytes);
    }

    pub fn init(options: Options) core.BoundedArena.InitError!ShapeCache {
        assert(std.math.isPowerOfTwo(options.ring_bytes) and options.ring_bytes >= 64 * record_align);
        assert(options.entries_max > 0);
        // Twice as many slots as entries: probes stay short, and an empty slot always exists.
        const slots = std.math.ceilPowerOfTwoAssert(usize, @as(usize, options.entries_max) * 2);
        const scratch_bytes = @as(usize, limits.shape_glyphs_max) * @sizeOf(Glyph);
        var arena: core.BoundedArena = try .init(options.ring_bytes + slots * @sizeOf(Slot) + scratch_bytes);
        errdefer arena.deinit();
        // Fresh mmap pages are zero: every slot starts empty. Can't fail: the arena is sized exactly
        // and its base is page-aligned, so no padding is needed.
        const ring = arena.alloc(options.ring_bytes, .fromByteUnits(record_align)) catch unreachable;
        const table = arena.alloc(slots * @sizeOf(Slot), .fromByteUnits(@alignOf(Slot))) catch unreachable;
        const scratch = arena.alloc(scratch_bytes, .fromByteUnits(@alignOf(Glyph))) catch unreachable;
        return .{
            .arena = arena,
            .ring = @alignCast(ring),
            .table = @as([*]Slot, @ptrCast(@alignCast(table.ptr)))[0..slots],
            .scratch = @as([*]Glyph, @ptrCast(@alignCast(scratch.ptr)))[0..limits.shape_glyphs_max],
            .entries_max = options.entries_max,
        };
    }

    pub fn deinit(cache: *ShapeCache) void {
        cache.arena.deinit();
        cache.* = undefined;
    }

    /// The cached glyphs for `key`, or null. Valid until the next `get` or `put`.
    pub fn get(cache: *ShapeCache, key: Key) ?[]const Glyph {
        return cache.getHashed(key.hash(), key);
    }

    /// Stores `glyphs` for `key` (which must not be cached) and returns the stored copy.
    pub fn put(cache: *ShapeCache, key: Key, glyphs: []const Glyph) []const Glyph {
        return cache.putHashed(key.hash(), key, glyphs);
    }

    fn getHashed(cache: *ShapeCache, hash: u64, key: Key) ?[]const Glyph {
        const slot_index = cache.find(hash, key) orelse {
            cache.stats.misses += 1;
            return null;
        };
        cache.stats.hits += 1;
        const position = @as(usize, cache.table[slot_index].record) * record_align;
        const glyphs = cache.glyphsAt(position);
        if (cache.ageBytes(position) <= cache.ring.len / 2) return glyphs;
        // Old enough to be evicted soon: move it to the head.
        cache.stats.reinsertions += 1;
        const copy = cache.scratch[0..glyphs.len];
        @memcpy(copy, glyphs);
        cache.headerAt(position).kind = .dead;
        cache.deleteSlot(slot_index);
        cache.entries_len -= 1;
        return cache.putHashed(hash, key, copy);
    }

    fn putHashed(cache: *ShapeCache, hash: u64, key: Key, glyphs: []const Glyph) []const Glyph {
        assert(key.text.len > 0 and key.text.len <= limits.shape_item_bytes_max);
        assert(glyphs.len <= limits.shape_glyphs_max);
        if (std.debug.runtime_safety) assert(cache.find(hash, key) == null);
        const size = recordSize(key.text.len, glyphs.len);
        assert(size * 4 <= cache.ring.len);
        while (cache.entries_len == cache.entries_max) cache.evictOldest();
        const position = cache.reserve(size);

        cache.headerAt(position).* = .{
            .hash = hash,
            .text_len = @intCast(key.text.len),
            .glyph_len = @intCast(glyphs.len),
            .face = key.face,
            .features = key.features,
            .kind = .live,
        };
        @memcpy(cache.ring[position + record_align ..][0..key.text.len], key.text);
        const stored = cache.glyphsAt(position);
        @memcpy(@constCast(stored), glyphs);
        cache.insertSlot(hash, position);
        cache.entries_len += 1;
        assert(cache.entries_len <= cache.entries_max and cache.head - cache.tail <= cache.ring.len);
        return stored;
    }

    fn find(cache: *const ShapeCache, hash: u64, key: Key) ?usize {
        const mask = cache.table.len - 1;
        const tag = tagOf(hash);
        var index: usize = @intCast(hash & mask);
        while (true) : (index = (index + 1) & mask) {
            const slot = cache.table[index];
            if (slot.tag == 0) return null;
            if (slot.tag != tag) continue;
            const position = @as(usize, slot.record) * record_align;
            const header = cache.headerAt(position);
            if (header.hash == hash and header.face == key.face and header.features == key.features and
                std.mem.eql(u8, cache.textAt(position), key.text)) return index;
        }
    }

    /// Room for `size` bytes at the head, evicting from the tail. Returns the ring position.
    fn reserve(cache: *ShapeCache, size: usize) usize {
        assert(size % record_align == 0);
        var position: usize = @intCast(cache.head & (cache.ring.len - 1));
        if (position + size > cache.ring.len) {
            // Doesn't fit before the end: mark the rest as skipped and start again at 0.
            const skip = cache.ring.len - position;
            cache.makeRoom(skip);
            cache.headerAt(position).* = .{ .hash = 0, .text_len = 0, .glyph_len = 0, .face = 0, .features = .default, .kind = .wrap };
            cache.head += skip;
            position = 0;
        }
        cache.makeRoom(size);
        cache.head += size;
        return position;
    }

    fn makeRoom(cache: *ShapeCache, size: usize) void {
        while (cache.head + size - cache.tail > cache.ring.len) cache.evictOldest();
    }

    fn evictOldest(cache: *ShapeCache) void {
        assert(cache.tail < cache.head);
        const position: usize = @intCast(cache.tail & (cache.ring.len - 1));
        const header = cache.headerAt(position);
        switch (header.kind) {
            .wrap => cache.tail += cache.ring.len - position,
            .dead => cache.tail += recordSize(header.text_len, header.glyph_len),
            .live => {
                const slot_index = cache.slotOf(header.hash, position);
                cache.deleteSlot(slot_index);
                cache.entries_len -= 1;
                cache.stats.evictions += 1;
                header.kind = .dead;
                cache.tail += recordSize(header.text_len, header.glyph_len);
            },
        }
        assert(cache.tail <= cache.head);
    }

    fn insertSlot(cache: *ShapeCache, hash: u64, position: usize) void {
        const mask = cache.table.len - 1;
        var index: usize = @intCast(hash & mask);
        while (cache.table[index].tag != 0) index = (index + 1) & mask;
        cache.table[index] = .{ .tag = tagOf(hash), .record = @intCast(position / record_align) };
    }

    /// The slot pointing at the record at `position` (which must be indexed).
    fn slotOf(cache: *const ShapeCache, hash: u64, position: usize) usize {
        const mask = cache.table.len - 1;
        const record: u32 = @intCast(position / record_align);
        var index: usize = @intCast(hash & mask);
        while (cache.table[index].record != record or cache.table[index].tag == 0) {
            assert(cache.table[index].tag != 0); // An indexed record is found before an empty slot.
            index = (index + 1) & mask;
        }
        return index;
    }

    /// Backward-shift deletion: later slots of the same probe run move up into the hole, so
    /// lookups never need tombstones.
    fn deleteSlot(cache: *ShapeCache, slot_index: usize) void {
        const mask = cache.table.len - 1;
        var hole = slot_index;
        var index = (slot_index + 1) & mask;
        while (cache.table[index].tag != 0) : (index = (index + 1) & mask) {
            const position = @as(usize, cache.table[index].record) * record_align;
            const home: usize = @intCast(cache.headerAt(position).hash & mask);
            // The entry may fill the hole if the hole lies on its probe path (home … index).
            if (((index -% home) & mask) >= ((index -% hole) & mask)) {
                cache.table[hole] = cache.table[index];
                hole = index;
            }
        }
        cache.table[hole] = .{ .tag = 0, .record = 0 };
    }

    /// Bytes written since the record at `position` (0 = newest).
    fn ageBytes(cache: *const ShapeCache, position: usize) usize {
        const head_position: usize = @intCast(cache.head & (cache.ring.len - 1));
        return (head_position -% position) & (cache.ring.len - 1);
    }

    fn headerAt(cache: *const ShapeCache, position: usize) *Header {
        assert(position % record_align == 0 and position + record_align <= cache.ring.len);
        return @ptrCast(@alignCast(cache.ring.ptr + position));
    }

    fn textAt(cache: *const ShapeCache, position: usize) []const u8 {
        return cache.ring[position + record_align ..][0..cache.headerAt(position).text_len];
    }

    fn glyphsAt(cache: *const ShapeCache, position: usize) []const Glyph {
        const header = cache.headerAt(position);
        const start = position + record_align + std.mem.alignForward(usize, header.text_len, @alignOf(Glyph));
        const glyphs: [*]const Glyph = @ptrCast(@alignCast(cache.ring.ptr + start));
        return glyphs[0..header.glyph_len];
    }

    fn recordSize(text_len: usize, glyph_len: usize) usize {
        const bytes = record_align + std.mem.alignForward(usize, text_len, @alignOf(Glyph)) + glyph_len * @sizeOf(Glyph);
        return std.mem.alignForward(usize, bytes, record_align);
    }

    fn tagOf(hash: u64) u32 {
        return @as(u32, @truncate(hash >> 32)) | 1;
    }
};

const testing = std.testing;

/// Deterministic fake glyphs for a word: one per byte, id = byte, advance = length.
fn fakeGlyphs(text: []const u8, out: []Glyph) []Glyph {
    for (text, out[0..text.len], 0..) |byte, *glyph, i| {
        glyph.* = .{ .id = byte, .cluster = @intCast(i), .x_advance = @intCast(text.len), .nominal_advance = byte, .x_offset = 0, .y_offset = 0 };
    }
    return out[0..text.len];
}

test "ShapeCache: hit returns the stored glyphs; face and text are part of the key" {
    var cache: ShapeCache = try .init(.{ .ring_bytes = 1 << 16, .entries_max = 64 });
    defer cache.deinit();
    var buffer: [64]Glyph = undefined;

    try testing.expect(cache.get(.{ .face = 0, .text = "word " }) == null);
    _ = cache.put(.{ .face = 0, .text = "word " }, fakeGlyphs("word ", &buffer));
    const hit = cache.get(.{ .face = 0, .text = "word " }) orelse return error.TestUnexpectedResult;
    try testing.expectEqualSlices(Glyph, fakeGlyphs("word ", &buffer), hit);
    try testing.expect(cache.get(.{ .face = 1, .text = "word " }) == null);
    try testing.expect(cache.get(.{ .face = 0, .text = "word" }) == null);
    try testing.expectEqual(@as(u64, 1), cache.stats.hits);
}

test "ShapeCache: a hash collision is a miss, not someone else's glyphs" {
    var cache: ShapeCache = try .init(.{ .ring_bytes = 1 << 16, .entries_max = 64 });
    defer cache.deinit();
    var buffer: [64]Glyph = undefined;

    const forced: u64 = 0xDEAD_BEEF_0000_0007;
    _ = cache.putHashed(forced, .{ .face = 0, .text = "alpha" }, fakeGlyphs("alpha", &buffer));
    try testing.expect(cache.getHashed(forced, .{ .face = 0, .text = "omega" }) == null);
    _ = cache.putHashed(forced, .{ .face = 0, .text = "omega" }, fakeGlyphs("omega", &buffer));
    const alpha = cache.getHashed(forced, .{ .face = 0, .text = "alpha" }) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u32, 'a'), alpha[0].id);
    const omega = cache.getHashed(forced, .{ .face = 0, .text = "omega" }) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u32, 'o'), omega[0].id);
}

test "ShapeCache: oldest words are evicted first, and a hit word survives longer" {
    // 8 entries max: the entry cap, not the ring, drives eviction here.
    var cache: ShapeCache = try .init(.{ .ring_bytes = 1 << 16, .entries_max = 8 });
    defer cache.deinit();
    var buffer: [64]Glyph = undefined;
    var name: [8]u8 = undefined;

    for (0..8) |i| {
        const text = try std.fmt.bufPrint(&name, "w{d} ", .{i});
        _ = cache.put(.{ .face = 0, .text = text }, fakeGlyphs(text, &buffer));
    }
    _ = cache.put(.{ .face = 0, .text = "w8 " }, fakeGlyphs("w8 ", &buffer));
    try testing.expect(cache.get(.{ .face = 0, .text = "w0 " }) == null); // FIFO: oldest out.
    try testing.expect(cache.get(.{ .face = 0, .text = "w8 " }) != null);
    try testing.expectEqual(@as(u32, 8), cache.entries_len);
    try testing.expectEqual(@as(u64, 1), cache.stats.evictions);
}

test "ShapeCache: reinsertion keeps a used word through a ring lap" {
    // A small ring: each record is 16 + 8 + 4 × 20 = 112 → 112 B, so ~36 fit in 4 KiB.
    var cache: ShapeCache = try .init(.{ .ring_bytes = 4096, .entries_max = 1024 });
    defer cache.deinit();
    var buffer: [64]Glyph = undefined;
    var name: [8]u8 = undefined;

    _ = cache.put(.{ .face = 0, .text = "hot " }, fakeGlyphs("hot ", &buffer));
    _ = cache.put(.{ .face = 0, .text = "cold" }, fakeGlyphs("cold", &buffer));
    for (0..200) |i| {
        const text = try std.fmt.bufPrint(&name, "{d:0>4}", .{i});
        _ = cache.put(.{ .face = 0, .text = text }, fakeGlyphs(text, &buffer));
        // The reader keeps using "hot", as a paragraph full of "the" would.
        const hot = cache.get(.{ .face = 0, .text = "hot " }) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(@as(u32, 'h'), hot[0].id);
    }
    try testing.expect(cache.get(.{ .face = 0, .text = "cold" }) == null);
    try testing.expect(cache.stats.reinsertions > 0);
}

test "ShapeCache: random workload agrees with a reference model" {
    var cache: ShapeCache = try .init(.{ .ring_bytes = 8192, .entries_max = 48 });
    defer cache.deinit();
    var prng = std.Random.DefaultPrng.init(0x5EED);
    const random = prng.random();
    var buffer: [128]Glyph = undefined;
    var name: [64]u8 = undefined;

    for (0..20_000) |_| {
        // 300 distinct words of 1–40 bytes, some long enough to force wraps.
        const word = random.uintLessThan(u32, 300);
        const len = 1 + word % 40;
        const text = name[0..len];
        @memset(text, @intCast('a' + word % 26));
        text[0] = @intCast(word & 0xFF);
        text[len - 1] = @intCast(word >> 8);
        const face: fonts.FaceId = @intCast(word % 3);
        const expected = fakeGlyphs(text, &buffer);
        if (cache.get(.{ .face = face, .text = text })) |glyphs| {
            try testing.expectEqualSlices(Glyph, expected, glyphs);
        } else {
            const stored = cache.put(.{ .face = face, .text = text }, expected);
            try testing.expectEqualSlices(Glyph, expected, stored);
            try testing.expect(cache.get(.{ .face = face, .text = text }) != null);
        }
        try testing.expect(cache.entries_len <= 48 and cache.head - cache.tail <= 8192);
    }
    // The live records in the ring and the table agree.
    var occupied: u32 = 0;
    for (cache.table) |slot| occupied += @intFromBool(slot.tag != 0);
    try testing.expectEqual(cache.entries_len, occupied);
    try testing.expect(cache.stats.evictions > 1000);
}
