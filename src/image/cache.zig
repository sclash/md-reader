//! Bounded LRU caches for decoded images (DESIGN §14). Fixed slot arrays, no allocation after
//! construction; the frame loop only reads the results. `Value` owns its bytes and frees them in
//! `deinit`, so the same cache serves decoded bitmaps (1a) and their GPU textures (1c, a value
//! type in the app that releases the texture).
//!
//! Keys are 64-bit hashes of an image's resolved source (a path, later a URL). A collision would
//! show the wrong image; at 64 bits over ≤ 512 entries, the chance is below 1e-14, the same
//! trade the text system's shape cache makes.
//!
//! Back-of-envelope: `entries_max` = 512 slots × ≈ 40 B = 20 KB a cache. A lookup is a linear
//! scan of 512 stamps (≈ 0.2 µs), paid per visible image per frame (≈ 10), so it stays out of
//! the frame budget. The byte budget is `limits.image_cache_bytes` (256 MiB) for decoded pixels
//! and `limits.gpu_texture_bytes` for textures; the two together cap an image-heavy document at
//! 512 MiB plus its own source.
const std = @import("std");
const limits = @import("limits");

const assert = std.debug.assert;

pub const PutError = error{
    /// The value alone is larger than the whole budget; the caller keeps its placeholder.
    TooLarge,
};

pub fn Cache(comptime Value: type, comptime entries_max: u32) type {
    assert(entries_max > 0);
    return struct {
        const Self = @This();

        pub const Entry = struct {
            key: u64,
            value: Value,
            /// Recency: the largest stamp is the most recently used (LRU evicts the smallest).
            stamp: u64,
        };

        allocator: std.mem.Allocator,
        budget_bytes: u64,
        used_bytes: u64 = 0,
        clock: u64 = 0,
        entries: [entries_max]?Entry = @splat(null),

        pub fn init(allocator: std.mem.Allocator, budget_bytes: u64) Self {
            assert(budget_bytes > 0);
            return .{ .allocator = allocator, .budget_bytes = budget_bytes };
        }

        /// Frees every value. Idempotent (the slots are cleared).
        pub fn deinit(cache: *Self) void {
            cache.clear();
            assert(cache.used_bytes == 0);
        }

        /// The value for `key`, marked most recently used, or null. The pointer stays valid until
        /// that entry is evicted or the cache is deinit'd.
        pub fn get(cache: *Self, key: u64) ?*const Value {
            const at = cache.indexOf(key) orelse return null;
            if (cache.entries[at]) |*entry| {
                cache.clock += 1;
                entry.stamp = cache.clock;
                return &entry.value;
            }
            return null; // Unreachable: indexOf found an entry.
        }

        /// Takes ownership of `value`. Evicts the least recently used entries until it fits; when
        /// the table is full it evicts the LRU entry even if bytes remain. A value larger than the
        /// whole budget is refused with `error.TooLarge` and stays the caller's.
        pub fn put(cache: *Self, key: u64, value: Value) PutError!*const Value {
            const bytes = value.bytes();
            if (bytes > cache.budget_bytes) return error.TooLarge;
            if (cache.indexOf(key)) |at| cache.discard(at);
            cache.makeRoom(bytes);
            const at = cache.freeSlot() orelse blk: {
                cache.evictLeastRecent();
                break :blk cache.freeSlot().?;
            };
            cache.clock += 1;
            cache.entries[at] = .{ .key = key, .value = value, .stamp = cache.clock };
            cache.used_bytes += bytes;
            return &cache.entries[at].?.value;
        }

        /// Drops `key`'s entry if it is there (e.g. the file changed on disk).
        pub fn remove(cache: *Self, key: u64) void {
            if (cache.indexOf(key)) |at| cache.discard(at);
        }

        pub fn clear(cache: *Self) void {
            for (&cache.entries) |*slot| {
                if (slot.*) |*entry| {
                    entry.value.deinit(cache.allocator);
                    slot.* = null;
                }
            }
            cache.used_bytes = 0;
        }

        pub fn bytesUsed(cache: *const Self) u64 {
            return cache.used_bytes;
        }

        pub fn count(cache: *const Self) u32 {
            var n: u32 = 0;
            for (cache.entries) |slot| {
                if (slot != null) n += 1;
            }
            return n;
        }

        fn indexOf(cache: *const Self, key: u64) ?usize {
            for (cache.entries, 0..) |slot, at| {
                if (slot) |entry| if (entry.key == key) return at;
            }
            return null;
        }

        fn freeSlot(cache: *const Self) ?usize {
            for (cache.entries, 0..) |slot, at| {
                if (slot == null) return at;
            }
            return null;
        }

        fn discard(cache: *Self, at: usize) void {
            const entry = &cache.entries[at].?;
            cache.used_bytes -= entry.value.bytes();
            entry.value.deinit(cache.allocator);
            cache.entries[at] = null;
            assert(cache.used_bytes <= cache.budget_bytes);
        }

        fn makeRoom(cache: *Self, bytes: u64) void {
            while (cache.used_bytes + bytes > cache.budget_bytes) cache.evictLeastRecent();
            assert(cache.used_bytes + bytes <= cache.budget_bytes);
        }

        fn evictLeastRecent(cache: *Self) void {
            var oldest: ?usize = null;
            var oldest_stamp: u64 = std.math.maxInt(u64);
            for (cache.entries, 0..) |slot, at| {
                if (slot) |entry| {
                    if (entry.stamp < oldest_stamp) {
                        oldest_stamp = entry.stamp;
                        oldest = at;
                    }
                }
            }
            assert(oldest != null); // The budget check guarantees a non-empty cache here.
            cache.discard(oldest.?);
        }
    };
}

const testing = std.testing;

const TestValue = struct {
    n: u32,
    frees: *u32,

    fn bytes(value: *const TestValue) u64 {
        return value.n;
    }

    fn deinit(value: *TestValue, allocator: std.mem.Allocator) void {
        _ = allocator;
        value.frees.* += 1;
        value.* = undefined;
    }
};

fn testValue(n: u32, frees: *u32) TestValue {
    return .{ .n = n, .frees = frees };
}

test "put and get; the pointer marks the entry most recently used" {
    var frees: u32 = 0;
    var cache = Cache(TestValue, 4).init(testing.allocator, 100);
    defer cache.deinit();
    const a = try cache.put(1, testValue(10, &frees));
    _ = try cache.put(2, testValue(20, &frees));
    try testing.expectEqual(@as(u32, 10), a.n);
    try testing.expect(cache.get(1) != null);
    try testing.expectEqual(@as(u64, 30), cache.bytesUsed());
    try testing.expectEqual(@as(u32, 2), cache.count());
}

test "the LRU entry is evicted when bytes run out, in least-recent order" {
    var frees: u32 = 0;
    var cache = Cache(TestValue, 4).init(testing.allocator, 30);
    defer cache.deinit();
    _ = try cache.put(1, testValue(10, &frees));
    _ = try cache.put(2, testValue(10, &frees));
    _ = try cache.put(3, testValue(10, &frees));
    try testing.expectEqual(@as(u32, 3), cache.count());
    _ = cache.get(1); // 2 is now the least recent.
    _ = try cache.put(4, testValue(10, &frees));
    try testing.expect(cache.get(1) != null);
    try testing.expect(cache.get(2) == null);
    try testing.expect(cache.get(3) != null);
    try testing.expect(cache.get(4) != null);
    try testing.expectEqual(@as(u64, 30), cache.bytesUsed());
    try testing.expectEqual(@as(u32, 1), frees); // Only entry 2 went.
}

test "a full table evicts its LRU entry even with bytes to spare" {
    var frees: u32 = 0;
    var cache = Cache(TestValue, 2).init(testing.allocator, 1000);
    defer cache.deinit();
    _ = try cache.put(1, testValue(1, &frees));
    _ = try cache.put(2, testValue(1, &frees));
    _ = try cache.put(3, testValue(1, &frees));
    try testing.expect(cache.get(1) == null);
    try testing.expect(cache.get(2) != null);
    try testing.expect(cache.get(3) != null);
    try testing.expectEqual(@as(u32, 2), cache.count());
    try testing.expectEqual(@as(u32, 1), frees);
}

test "a value bigger than the budget is refused and stays the caller's" {
    var frees: u32 = 0;
    var cache = Cache(TestValue, 2).init(testing.allocator, 10);
    defer cache.deinit();
    try testing.expectError(error.TooLarge, cache.put(1, testValue(11, &frees)));
    try testing.expectEqual(@as(u32, 0), cache.count());
    try testing.expectEqual(@as(u64, 0), cache.bytesUsed());
    try testing.expectEqual(@as(u32, 0), frees); // The caller still owns it.
}

test "putting the same key replaces the value and counts once" {
    var frees: u32 = 0;
    var cache = Cache(TestValue, 2).init(testing.allocator, 100);
    defer cache.deinit();
    _ = try cache.put(7, testValue(10, &frees));
    _ = try cache.put(7, testValue(20, &frees));
    try testing.expectEqual(@as(u32, 1), cache.count());
    try testing.expectEqual(@as(u64, 20), cache.bytesUsed());
    try testing.expectEqual(@as(u32, 20), cache.get(7).?.n);
    try testing.expectEqual(@as(u32, 1), frees);
}

test "remove and clear free every value exactly once" {
    var frees: u32 = 0;
    var cache = Cache(TestValue, 4).init(testing.allocator, 100);
    defer cache.deinit();
    _ = try cache.put(1, testValue(5, &frees));
    _ = try cache.put(2, testValue(5, &frees));
    cache.remove(1);
    try testing.expect(cache.get(1) == null);
    try testing.expectEqual(@as(u64, 5), cache.bytesUsed());
    cache.clear();
    try testing.expectEqual(@as(u32, 0), cache.count());
    try testing.expectEqual(@as(u64, 0), cache.bytesUsed());
    try testing.expectEqual(@as(u32, 2), frees);
}

test "the production budgets can hold one maximum-size decoded image" {
    try testing.expect(limits.image_cache_bytes >= limits.image_pixels_max * 4);
    try testing.expect(limits.gpu_texture_bytes >= limits.image_pixels_max * 4);
    try testing.expect(limits.image_cache_entries_max >= 1);
}
