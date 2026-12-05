//! Hinted advances (ADR-031, amends ADR-022): (face, pixel size, glyph) → the glyph's advance
//! after FreeType's light hinting, in whole pixels. Chrome on Linux advances by it at a device
//! scale ≤ 1. Filled on a miss (`ft.Face.hintedAdvance`, ≈ 2.5 µs); every hit after that is a
//! table probe.
//!
//! Layout: one open-addressing table of `Slot`s (key and advance in one u64, 0 = empty), at most
//! half full, linear probing, no deletion. When it holds `entries_max` entries, the next miss
//! clears it (shed policy): every entry can be computed again and gives the same value, so a
//! clear costs time (re-misses), never a different layout.
//!
//! Estimates (hot path = `get`, once per glyph laid out at 1×): a multiply-shift hash and 1–2
//! probes in a 128 KiB table (L2) ≈ 3–6 ns. A cold 50 KB README misses once per distinct
//! (face, size, glyph), measured in ADR-031.
//! Fault model: a glyph FreeType can't load gets its rounded linear advance (the caller's
//! fallback), cached like any other, so it isn't retried. No errors after `init`.
//! Memory: the table, reserved at init in a `BoundedArena`, committed on touch.
//! Threads: one owner (FreeType faces aren't thread-safe), the one that owns the `FaceTable`.
const std = @import("std");
const limits = @import("limits");
const core = @import("core");
const fonts = @import("fonts");

const assert = std.debug.assert;

pub const AdvanceCache = struct {
    arena: core.BoundedArena,
    table: []Slot,
    table_shift: u6,
    entries_len: u32 = 0,
    entries_max: u32,
    stats: Stats = .{},

    pub const Key = packed struct(u48) {
        glyph: u16,
        /// Pixel size in 1/64 px (FreeType's 26.6); ≥ 64, so a key is never 0.
        size_64: u16,
        face: fonts.FaceId,
    };
    pub const Options = struct { entries_max: u32 = limits.hinted_advances_max };
    pub const Stats = struct { hits: u64 = 0, misses: u64 = 0, clears: u64 = 0 };

    const Slot = packed struct(u64) { key: u48, advance_px: i16 };

    pub fn init(options: Options) core.BoundedArena.InitError!AdvanceCache {
        assert(options.entries_max > 0);
        // Twice as many slots as entries: probes stay short, and an empty slot always exists.
        const slots = std.math.ceilPowerOfTwoAssert(usize, @as(usize, options.entries_max) * 2);
        var arena: core.BoundedArena = try .init(slots * @sizeOf(Slot));
        errdefer arena.deinit();
        // Fresh mmap pages are zero: every slot starts empty. Can't fail: the arena is sized
        // exactly and its base is page-aligned.
        const bytes = arena.alloc(slots * @sizeOf(Slot), .fromByteUnits(@alignOf(Slot))) catch unreachable;
        return .{
            .arena = arena,
            .table = @as([*]Slot, @ptrCast(@alignCast(bytes.ptr)))[0..slots],
            .table_shift = @intCast(64 - @as(u32, std.math.log2_int(usize, slots))),
            .entries_max = options.entries_max,
        };
    }

    pub fn deinit(cache: *AdvanceCache) void {
        cache.arena.deinit();
        cache.* = undefined;
    }

    /// The cached advance for `key`, in whole pixels, or null.
    pub fn get(cache: *AdvanceCache, key: Key) ?i32 {
        const raw: u48 = @bitCast(key);
        assert(raw != 0);
        const mask = cache.table.len - 1;
        var index = cache.home(raw);
        while (true) : (index = (index + 1) & mask) {
            const slot = cache.table[index];
            if (slot.key == raw) {
                cache.stats.hits += 1;
                return slot.advance_px;
            }
            if (@as(u64, @bitCast(slot)) == 0) {
                cache.stats.misses += 1;
                return null;
            }
        }
    }

    /// Stores `advance_px` for `key`, which must not be cached. Clears the table first when full.
    pub fn put(cache: *AdvanceCache, key: Key, advance_px: i32) void {
        const raw: u48 = @bitCast(key);
        assert(raw != 0);
        if (cache.entries_len == cache.entries_max) cache.clear();
        const mask = cache.table.len - 1;
        var index = cache.home(raw);
        while (@as(u64, @bitCast(cache.table[index])) != 0) : (index = (index + 1) & mask) {
            assert(cache.table[index].key != raw);
        }
        cache.table[index] = .{ .key = raw, .advance_px = @intCast(advance_px) };
        cache.entries_len += 1;
        assert(cache.entries_len <= cache.entries_max);
    }

    /// Empties the cache: the shed policy, and the benches' cold passes. Memsets the table (≈ 5 µs).
    pub fn clear(cache: *AdvanceCache) void {
        @memset(cache.table, @bitCast(@as(u64, 0)));
        cache.entries_len = 0;
        cache.stats.clears += 1;
    }

    fn home(cache: *const AdvanceCache, raw: u48) usize {
        return @intCast((@as(u64, raw) *% 0x9E3779B97F4A7C15) >> cache.table_shift);
    }
};

const testing = std.testing;


test "AdvanceCache: get after put, misses, and a full table clears" {
    var cache: AdvanceCache = try .init(.{ .entries_max = 4 });
    defer cache.deinit();
    const o: AdvanceCache.Key = .{ .glyph = 50, .size_64 = 16 * 64, .face = 0 };
    try testing.expectEqual(@as(?i32, null), cache.get(o));
    cache.put(o, 13);
    try testing.expectEqual(@as(?i32, 13), cache.get(o));
    // Same glyph, another size or face: separate entries.
    try testing.expectEqual(@as(?i32, null), cache.get(.{ .glyph = 50, .size_64 = 14 * 64, .face = 0 }));
    try testing.expectEqual(@as(?i32, null), cache.get(.{ .glyph = 50, .size_64 = 16 * 64, .face = 1 }));
    cache.put(.{ .glyph = 1, .size_64 = 64, .face = 0 }, -3);
    try testing.expectEqual(@as(?i32, -3), cache.get(.{ .glyph = 1, .size_64 = 64, .face = 0 }));
    cache.put(.{ .glyph = 2, .size_64 = 64, .face = 0 }, 0);
    cache.put(.{ .glyph = 3, .size_64 = 64, .face = 0 }, 1);
    try testing.expectEqual(@as(u32, 4), cache.entries_len);
    // The fifth entry sheds the other four.
    cache.put(.{ .glyph = 4, .size_64 = 64, .face = 0 }, 2);
    try testing.expectEqual(@as(u64, 1), cache.stats.clears);
    try testing.expectEqual(@as(?i32, null), cache.get(o));
    try testing.expectEqual(@as(?i32, 2), cache.get(.{ .glyph = 4, .size_64 = 64, .face = 0 }));
}
