//! (canonical language, content hash) → spans, for syntax highlighting (DESIGN §11, M6 task 3).
//!
//! Highlighting a code block is a tree-sitter parse and query; an edit elsewhere in the document
//! leaves every code block's text unchanged, and incremental reparse (ADR-044) splices those
//! blocks as they were. This cache makes the second and later fills of a block a lookup and a
//! copy instead of a pass.
//!
//! Fixed storage, created with the cache: `entries_max` keys and a `spans_max` pool. The pool is
//! append-only until it fills; `compact` then moves the live spans down. A shared cache serves
//! every parse worker, so the mutex covers one hash lookup plus a copy, orders of magnitude
//! cheaper than the pass it replaces. The key is the canonical language name and a 64-bit content
//! hash (a collision would paint the wrong colours; at 64 bits over ≤ 256 entries it is below
//! 1e-14, the same trade the image and shape caches make).
const std = @import("std");
const limits = @import("limits");
const ir = @import("md").ir;

/// One span inside a code block, block-relative (the shape `ir.Highlight` has after the block
/// index is added).
pub const Span = struct {
    start: u32,
    end: u32,
    class: ir.SyntaxClass,
};

const Entry = struct {
    lang: [limits.grammar_name_bytes_max]u8 = undefined,
    lang_len: u8 = 0,
    content_hash: u64 = 0,
    /// Range in `spans`; `off + len <= limits.highlight_cache_spans_max`.
    off: u32 = 0,
    len: u32 = 0,
    /// Recency: the largest stamp is the most recently used (LRU evicts the smallest).
    stamp: u64 = 0,
};

pub const Cache = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    entries: [limits.highlight_cache_entries_max]?Entry = @splat(null),
    count: u32 = 0,
    spans: [limits.highlight_cache_spans_max]Span = undefined,
    /// End of the appended region since the last `compact` (dead spans stay until then).
    tail: u32 = 0,
    /// Spans owned by live entries (≤ `tail`).
    live: u32 = 0,
    clock: u64 = 0,
    hits: u64 = 0,
    misses: u64 = 0,

    pub fn init(io: std.Io) Cache {
        return .{ .io = io };
    }

    pub const Stats = struct { hits: u64, misses: u64, entries: u32, spans: u32 };

    /// Copies the cached spans for (`lang`, `content_hash`) into `out`, which is cleared first.
    /// Returns true on a hit; false on a miss, or when the copy does not fit `out`'s allocator
    /// (then `out` is empty). Thread-safe.
    pub fn fetch(cache: *Cache, lang: []const u8, content_hash: u64, out: *std.ArrayList(Span), allocator: std.mem.Allocator) bool {
        if (lang.len == 0 or lang.len > limits.grammar_name_bytes_max) return false;
        cache.mutex.lockUncancelable(cache.io);
        defer cache.mutex.unlock(cache.io);
        out.clearRetainingCapacity();
        const at = cache.indexOf(lang, content_hash) orelse {
            cache.misses += 1;
            return false;
        };
        const entry = &cache.entries[at].?;
        const spans = cache.spans[entry.off..][0..entry.len];
        out.appendSlice(allocator, spans) catch {
            out.clearRetainingCapacity();
            cache.misses += 1;
            return false;
        };
        cache.clock += 1;
        entry.stamp = cache.clock;
        cache.hits += 1;
        return true;
    }

    /// Stores `spans` for (`lang`, `content_hash`), replacing an older entry and making room by
    /// exact LRU. An empty slice is cached too: an unchanged block with no colours still skips
    /// the pass. Returns false when the key or the spans cannot be held (the block stays correct,
    /// just uncached). Thread-safe.
    pub fn put(cache: *Cache, lang: []const u8, content_hash: u64, spans: []const Span) bool {
        if (lang.len == 0 or lang.len > limits.grammar_name_bytes_max) return false;
        if (spans.len > limits.highlight_cache_spans_max) return false;
        const len: u32 = @intCast(spans.len);
        cache.mutex.lockUncancelable(cache.io);
        defer cache.mutex.unlock(cache.io);
        if (cache.indexOf(lang, content_hash)) |at| cache.discard(at);
        const at = cache.makeRoom(len) orelse return false;
        if (cache.tail + len > limits.highlight_cache_spans_max) cache.compact();
        std.debug.assert(cache.tail + len <= limits.highlight_cache_spans_max);
        @memcpy(cache.spans[cache.tail..][0..spans.len], spans);
        var entry: Entry = .{
            .lang_len = @intCast(lang.len),
            .content_hash = content_hash,
            .off = cache.tail,
            .len = len,
            .stamp = cache.clock + 1,
        };
        @memcpy(entry.lang[0..lang.len], lang);
        cache.clock += 1;
        cache.entries[at] = entry;
        cache.tail += len;
        cache.live += len;
        cache.count += 1;
        return true;
    }

    /// Forgets every entry. The pool is reused by the next `put`.
    pub fn clear(cache: *Cache) void {
        cache.mutex.lockUncancelable(cache.io);
        defer cache.mutex.unlock(cache.io);
        cache.entries = @splat(null);
        cache.count = 0;
        cache.tail = 0;
        cache.live = 0;
    }

    pub fn stats(cache: *Cache) Stats {
        cache.mutex.lockUncancelable(cache.io);
        defer cache.mutex.unlock(cache.io);
        return .{ .hits = cache.hits, .misses = cache.misses, .entries = cache.count, .spans = cache.live };
    }

    /// A free slot, evicting LRU entries until the slot exists and `len` more spans fit. Null when
    /// an empty cache cannot hold `len` (the caller refuses the value).
    fn makeRoom(cache: *Cache, len: u32) ?u32 {
        while (true) {
            const slot = cache.freeSlot();
            if (slot != null and cache.live + len <= limits.highlight_cache_spans_max) return slot;
            if (cache.count == 0) return null;
            cache.evictLeastRecent();
        }
    }

    fn indexOf(cache: *const Cache, lang: []const u8, content_hash: u64) ?u32 {
        for (cache.entries, 0..) |slot, at| {
            if (slot) |entry| {
                if (entry.content_hash == content_hash and
                    @as(usize, entry.lang_len) == lang.len and
                    std.mem.eql(u8, entry.lang[0..lang.len], lang)) return @intCast(at);
            }
        }
        return null;
    }

    fn freeSlot(cache: *const Cache) ?u32 {
        for (cache.entries, 0..) |slot, at| {
            if (slot == null) return @intCast(at);
        }
        return null;
    }

    fn discard(cache: *Cache, at: u32) void {
        const entry = &cache.entries[at].?;
        cache.live -= entry.len;
        cache.entries[at] = null;
        cache.count -= 1;
        std.debug.assert(cache.live <= cache.tail);
    }

    fn evictLeastRecent(cache: *Cache) void {
        var oldest: ?u32 = null;
        var oldest_stamp: u64 = std.math.maxInt(u64);
        for (cache.entries, 0..) |slot, at| {
            if (slot) |entry| {
                if (entry.stamp < oldest_stamp) {
                    oldest_stamp = entry.stamp;
                    oldest = @intCast(at);
                }
            }
        }
        cache.discard(oldest.?); // `makeRoom` only calls this with a non-empty cache.
    }

    /// Moves every live entry's spans to the front in offset order. The destination of each range
    /// is at or below its source, so a forward copy never overwrites spans still to be moved.
    fn compact(cache: *Cache) void {
        const Pack = struct { off: u32, slot: u16 };
        var live: [limits.highlight_cache_entries_max]Pack = undefined;
        var len: u32 = 0;
        for (cache.entries, 0..) |slot, at| {
            if (slot) |entry| {
                live[len] = .{ .off = entry.off, .slot = @intCast(at) };
                len += 1;
            }
        }
        const Sort = struct {
            fn lessThan(_: void, a: Pack, b: Pack) bool {
                return a.off < b.off;
            }
        };
        std.mem.sort(Pack, live[0..len], {}, Sort.lessThan);
        var tail: u32 = 0;
        for (live[0..len]) |pack| {
            const entry = &cache.entries[pack.slot].?;
            if (entry.len > 0 and entry.off != tail) {
                std.mem.copyForwards(Span, cache.spans[tail..][0..entry.len], cache.spans[entry.off..][0..entry.len]);
            }
            entry.off = tail;
            tail += entry.len;
        }
        cache.tail = tail;
        std.debug.assert(cache.live == tail);
    }
};

const testing = std.testing;

fn testSpan(start: u32, class: ir.SyntaxClass) Span {
    return .{ .start = start, .end = start + 1, .class = class };
}

test "cache: put then fetch, in any order and across languages" {
    var cache: Cache = .init(testing.io);
    const zig = [_]Span{ testSpan(0, .keyword), testSpan(4, .string) };
    const rust = [_]Span{testSpan(2, .comment)};
    try testing.expect(cache.put("zig", 11, &zig));
    try testing.expect(cache.put("rust", 11, &rust)); // Same content hash, different language.

    var out: std.ArrayList(Span) = .empty;
    defer out.deinit(testing.allocator);
    try testing.expect(cache.fetch("zig", 11, &out, testing.allocator));
    try testing.expectEqual(@as(usize, 2), out.items.len);
    try testing.expectEqual(@as(u32, 4), out.items[1].start);
    try testing.expectEqual(ir.SyntaxClass.string, out.items[1].class);

    try testing.expect(cache.fetch("rust", 11, &out, testing.allocator));
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try testing.expectEqual(ir.SyntaxClass.comment, out.items[0].class);

    try testing.expect(!cache.fetch("rust", 12, &out, testing.allocator));
    try testing.expectEqual(@as(usize, 0), out.items.len);
    try testing.expect(!cache.fetch("python", 11, &out, testing.allocator));
    const stats = cache.stats();
    try testing.expectEqual(@as(u64, 2), stats.hits);
    try testing.expectEqual(@as(u64, 2), stats.misses);
    try testing.expectEqual(@as(u32, 2), stats.entries);
    try testing.expectEqual(@as(u32, 3), stats.spans);
}

test "cache: an empty span list is cached and still skips the pass" {
    var cache: Cache = .init(testing.io);
    try testing.expect(cache.put("zig", 7, &.{}));
    var out: std.ArrayList(Span) = .empty;
    defer out.deinit(testing.allocator);
    try testing.expect(cache.fetch("zig", 7, &out, testing.allocator));
    try testing.expectEqual(@as(usize, 0), out.items.len);
    try testing.expectEqual(@as(u64, 1), cache.stats().hits);
}

test "cache: replacing a key keeps one entry and the newest spans" {
    var cache: Cache = .init(testing.io);
    const first = [_]Span{testSpan(0, .keyword)};
    const second = [_]Span{ testSpan(1, .string), testSpan(2, .comment) };
    try testing.expect(cache.put("zig", 5, &first));
    try testing.expect(cache.put("zig", 5, &second));
    try testing.expectEqual(@as(u32, 1), cache.stats().entries);
    try testing.expectEqual(@as(u32, 2), cache.stats().spans);
    var out: std.ArrayList(Span) = .empty;
    defer out.deinit(testing.allocator);
    try testing.expect(cache.fetch("zig", 5, &out, testing.allocator));
    try testing.expectEqual(@as(usize, 2), out.items.len);
    try testing.expectEqual(ir.SyntaxClass.comment, out.items[1].class);
}

test "cache: the LRU entry makes room when the key table fills" {
    var cache: Cache = .init(testing.io);
    const one = [_]Span{testSpan(0, .constant)};
    var key: u64 = 0;
    while (key < limits.highlight_cache_entries_max + 8) : (key += 1) {
        try testing.expect(cache.put("zig", key, &one));
    }
    try testing.expectEqual(limits.highlight_cache_entries_max, cache.stats().entries);
    var out: std.ArrayList(Span) = .empty;
    defer out.deinit(testing.allocator);
    try testing.expect(!cache.fetch("zig", 0, &out, testing.allocator)); // The oldest went.
    try testing.expect(cache.fetch("zig", key - 1, &out, testing.allocator));
}

test "cache: the span pool compacts instead of refusing live entries" {
    var cache: Cache = .init(testing.io);
    var source: [1000]Span = undefined;
    for (&source, 0..) |*span, index| span.* = testSpan(@intCast(index), .variable);
    // 40 × 1000 spans exceed the pool; exact LRU eviction and `compact` keep the newest ones.
    var key: u64 = 0;
    while (key < 40) : (key += 1) {
        try testing.expect(cache.put("zig", key, &source));
        try testing.expect(cache.stats().spans <= limits.highlight_cache_spans_max);
    }
    var out: std.ArrayList(Span) = .empty;
    defer out.deinit(testing.allocator);
    try testing.expect(cache.fetch("zig", 39, &out, testing.allocator));
    try testing.expectEqual(@as(usize, 1000), out.items.len);
    try testing.expectEqual(@as(u32, 0), out.items[0].start);
    try testing.expectEqual(@as(u32, 999), out.items[999].start);
    try testing.expect(!cache.fetch("zig", 0, &out, testing.allocator));
}

test "cache: a block larger than the pool, or a key that cannot be held, is refused" {
    var cache: Cache = .init(testing.io);
    var too_many: [limits.highlight_cache_spans_max + 1]Span = undefined;
    for (&too_many) |*span| span.* = testSpan(0, .comment);
    try testing.expect(!cache.put("zig", 1, &too_many));
    var too_long: [limits.grammar_name_bytes_max + 1]u8 = undefined;
    @memset(&too_long, 'x');
    try testing.expect(!cache.put(&too_long, 1, &.{}));
    try testing.expectEqual(@as(u32, 0), cache.stats().entries);
}
