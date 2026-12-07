//! One glyph atlas page (DESIGN §5): the CPU copy of a square texture, a shelf packer with
//! least-recently-used eviction by shelf, and the index from glyph key to rectangle. mdr has two
//! pages: R8 coverage masks and RGBA8 colour glyphs. A page never grows.
//!
//! Layout: the page is cut into horizontal *bands* that cover every row once, kept sorted by y.
//! A band is free or a *shelf*. A shelf holds glyphs of one height class side by side, left to
//! right; the class rounds the height up (to a multiple of 4 px up to 64 px, then to a sixteenth of
//! the next power of two: < 12.5 % waste), so similar glyphs share shelves and every band height is
//! a multiple of 4. A glyph goes on
//! the first shelf of its class with room. Otherwise a new shelf is cut from the top of the first
//! free band tall enough. Otherwise room is made by eviction.
//!
//! Eviction: each shelf carries the newest *epoch* (the caller's frame number) in which one of its
//! glyphs was looked up or inserted. Making room for a shelf of height h evicts a run of adjacent
//! bands, none used in the current epoch, at least h tall, choosing the run whose newest use is
//! oldest (`pickRun`). The run becomes one free band and the new shelf is cut from its top. Every
//! glyph on an evicted shelf leaves the index. A glyph used in the current epoch is never evicted,
//! so the quads a frame has already emitted stay valid until it is drawn. When nothing can be
//! evicted, `insert` fails with `error.AtlasFull`: that frame needs more than the page holds, and
//! what to draw then is the frame builder's policy (task 5).
//!
//! Pixels: the CPU copy is reserved in a `BoundedArena` and committed on touch (the top shelves of
//! a Latin document touch ≈ 0.5 MiB of the 4 MiB R8 page). Each glyph is written with a one-pixel
//! gutter to its right and below, cleared to zero, so a linear filter never reads a neighbour.
//! Writes widen their shelf's dirty span, and `takeDirty` hands the spans to the uploader (task 5):
//! one copy per dirty shelf, not one per glyph.
//!
//! Index: glyph entries live in a fixed pool (stable indices, linked per shelf for eviction). An
//! open-addressing table of (key, entry) slots, at most half full, finds them, with backward-shift
//! deletion as in the shape cache. A slot holds the whole key, so a probe never touches the pool.
//!
//! Estimates (hot path = `get`, once per drawn glyph): a multiply-shift hash, 1–2 probes into a
//! 512 KiB table (L2), one pool read and one stamp write ≈ 10–20 ns. 5 000 glyphs on a 4K frame
//! ≈ 0.1 ms. `insert` (a miss) scans ≤ 512 bands (≈ 1 µs) and copies ≤ one glyph, next to a
//! rasterisation of 5–50 µs. On a full page it first picks bands to evict (`pickRun`): bands ×
//! bands per run, ≈ 2 500 steps for 16 px text, at worst 512 × 144 ≈ 74 k for the tallest class
//! (576 px over 4 px bands), ≈ 70 µs (estimate; M1 review), next to that glyph's rasterisation.
//! Fault model: no errors after `init` except `error.AtlasFull`. Sizes are preconditions (asserted).
//! Threads: one owner (the UI thread, which builds frames).
const std = @import("std");
const limits = @import("limits");
const core = @import("core");

const assert = std.debug.assert;

/// Identifies one rasterised glyph image.
pub const Key = packed struct(u48) {
    glyph: u16,
    /// Pixel size in 1/64 px (FreeType's 26.6), up to 1023.98 px.
    size_64: u16,
    face: u14,
    /// Subpixel x position, in quarter pixels (always 0 for colour glyphs and at 2× scale).
    bin: u2,
};

/// A glyph's place in the page, and where to draw it relative to the pen on the baseline.
pub const Placed = struct {
    x: u16,
    y: u16,
    width: u16,
    height: u16,
    /// Pen → leftmost column, x right.
    left: i16,
    /// Baseline → top row, y up.
    top: i16,
};

/// A rasterised glyph to store: rows packed top to bottom, `width × height × bytes_per_pixel`.
pub const Image = struct {
    width: u16,
    height: u16,
    left: i16,
    top: i16,
    pixels: []const u8,
};

pub const Rect = struct { x: u16, y: u16, width: u16, height: u16 };

pub const Atlas = struct {
    arena: core.BoundedArena,
    /// The CPU copy of the texture, `side_px` rows of `side_px × bytes_per_pixel` bytes.
    pixels: []u8,
    side_px: u16,
    bytes_per_pixel: u8,
    entries: []Entry,
    /// Pool slots ever handed out; recycled entries go through `entry_free`.
    entries_used: u32 = 0,
    entries_len: u32 = 0,
    entry_free: u16 = no_entry,
    table: []Slot,
    table_shift: u6,
    /// Band pool (stable ids, recycled through `band_free`) and the bands' ids in y order.
    bands: []Band,
    bands_used: u16 = 0,
    band_free: []u16,
    band_free_len: u16 = 0,
    order: []u16,
    order_len: u16 = 0,
    /// Bands with a dirty span, each listed once.
    dirty: []u16,
    dirty_len: u16 = 0,
    epoch: u32 = 0,
    stats: Stats = .{},

    pub const Options = struct {
        side_px: u16 = limits.glyph_atlas_px,
        bytes_per_pixel: u8,
        entries_max: u32 = limits.glyph_atlas_entries,
    };

    pub const Stats = struct {
        hits: u64 = 0,
        misses: u64 = 0,
        inserts: u64 = 0,
        shelves_evicted: u64 = 0,
        glyphs_evicted: u64 = 0,
        full: u64 = 0,
    };

    pub const InsertError = error{AtlasFull};

    const no_entry = std.math.maxInt(u16);
    /// Every band height is a multiple of this, so a page has at most `side_px / 4` bands.
    const band_quantum = 4;
    const gutter = 1;

    const Entry = struct {
        key: u64,
        x: u16,
        y: u16,
        width: u16,
        height: u16,
        left: i16,
        top: i16,
        band: u16,
        /// Next glyph on the same shelf, or next free entry.
        next: u16,
    };

    /// `entry` = pool index + 1; 0 = empty.
    const Slot = packed struct(u64) { key: u48, entry: u16 };

    const Band = struct {
        y: u16,
        height: u16,
        /// Next free column on a shelf; 0 on a free band.
        x_used: u16 = 0,
        /// First glyph on this shelf (linked through `Entry.next`).
        first: u16 = no_entry,
        /// Newest epoch that used a glyph of this shelf; 0 for a free band.
        stamp: u32 = 0,
        dirty_x0: u16 = 0,
        dirty_x1: u16 = 0,
        kind: Kind,
        listed_dirty: bool = false,
    };
    const Kind = enum(u8) { free, shelf };

    comptime {
        assert(limits.glyph_atlas_px % band_quantum == 0 and limits.glyph_atlas_px <= std.math.maxInt(u16));
        assert(limits.glyph_atlas_entries < no_entry);
        assert(limits.font_faces_max <= 1 << 14);
        // The tallest glyph's class fits a page.
        assert(classHeight(limits.glyph_bitmap_px_max + gutter) <= limits.glyph_atlas_px);
    }

    pub fn init(options: Options) core.BoundedArena.InitError!Atlas {
        const side: usize = options.side_px;
        assert(side % band_quantum == 0 and side >= 64);
        assert(options.bytes_per_pixel == 1 or options.bytes_per_pixel == 4);
        assert(options.entries_max > 0 and options.entries_max < no_entry);
        const bands_max = side / band_quantum;
        const slots = std.math.ceilPowerOfTwoAssert(usize, @as(usize, options.entries_max) * 2);
        const pixel_bytes = side * side * options.bytes_per_pixel;
        const sizes = [_]usize{
            pixel_bytes,
            options.entries_max * @sizeOf(Entry),
            slots * @sizeOf(Slot),
            bands_max * @sizeOf(Band),
            bands_max * 2 * 3, // band_free, order, dirty
        };
        var total: usize = 0;
        for (sizes) |size| total += std.mem.alignForward(usize, size, 64);
        var arena: core.BoundedArena = try .init(total);
        errdefer arena.deinit();
        // Fresh pages are zero: every table slot starts empty and the texture transparent.
        // Can't fail: each piece is padded to 64 bytes above, so the arena is exactly big enough.
        const pixels = arena.alloc(pixel_bytes, .fromByteUnits(64)) catch unreachable;
        const entries = arena.alloc(sizes[1], .fromByteUnits(64)) catch unreachable;
        const table = arena.alloc(sizes[2], .fromByteUnits(64)) catch unreachable;
        const bands = arena.alloc(sizes[3], .fromByteUnits(64)) catch unreachable;
        const ids = arena.alloc(sizes[4], .fromByteUnits(64)) catch unreachable;
        const id_slices: [*]u16 = @ptrCast(@alignCast(ids.ptr));
        var atlas: Atlas = .{
            .arena = arena,
            .pixels = pixels,
            .side_px = options.side_px,
            .bytes_per_pixel = options.bytes_per_pixel,
            .entries = @as([*]Entry, @ptrCast(@alignCast(entries.ptr)))[0..options.entries_max],
            .table = @as([*]Slot, @ptrCast(@alignCast(table.ptr)))[0..slots],
            .table_shift = @intCast(64 - @as(u32, std.math.log2_int(usize, slots))),
            .bands = @as([*]Band, @ptrCast(@alignCast(bands.ptr)))[0..bands_max],
            .band_free = id_slices[0..bands_max],
            .order = id_slices[bands_max..][0..bands_max],
            .dirty = id_slices[2 * bands_max ..][0..bands_max],
        };
        // One free band covers the page.
        atlas.order[0] = atlas.newBand(.{ .y = 0, .height = options.side_px, .kind = .free });
        atlas.order_len = 1;
        return atlas;
    }

    pub fn deinit(atlas: *Atlas) void {
        atlas.arena.deinit();
        atlas.* = undefined;
    }

    /// Bytes from one row of `pixels` to the next.
    pub fn strideBytes(atlas: *const Atlas) usize {
        return @as(usize, atlas.side_px) * atlas.bytes_per_pixel;
    }

    /// The glyph for `key`, or null. A hit marks its shelf as used in `epoch`, which must not
    /// decrease between calls.
    pub fn get(atlas: *Atlas, key: Key, epoch: u32) ?Placed {
        atlas.advance(epoch);
        const slot_index = atlas.find(key) orelse {
            atlas.stats.misses += 1;
            return null;
        };
        atlas.stats.hits += 1;
        const entry = &atlas.entries[atlas.table[slot_index].entry - 1];
        atlas.bands[entry.band].stamp = epoch;
        return placedOf(entry);
    }

    /// The glyph for `key`, or null, without marking it used (a prefetch pass, M3 task 7b-2).
    pub fn peek(atlas: *const Atlas, key: Key) ?Placed {
        const slot_index = atlas.find(key) orelse return null;
        return placedOf(&atlas.entries[atlas.table[slot_index].entry - 1]);
    }

    /// Stores `image` for `key` (which must not be present), evicting the least recently used
    /// shelves if needed. Never evicts a glyph used in `epoch`.
    pub fn insert(atlas: *Atlas, key: Key, image: Image, epoch: u32) InsertError!Placed {
        return atlas.insertKeeping(key, image, epoch, epoch);
    }

    /// `insert`, keeping every glyph used in `keep_since` or later (≤ `epoch`): the glyph cache
    /// keeps the frame before too (M3 task 7b), so drawing a screen in several frames never evicts
    /// what the earlier ones drew of it, and either completes or ends in `AtlasFull`.
    pub fn insertKeeping(atlas: *Atlas, key: Key, image: Image, epoch: u32, keep_since: u32) InsertError!Placed {
        assert(keep_since > 0 and keep_since <= epoch);
        atlas.advance(epoch);
        return atlas.place(key, image, epoch, keep_since);
    }

    /// Stores a glyph nobody has used yet (prefetched, M3 task 7b-2) while `epoch` is shown: it
    /// evicts nothing used in `epoch`, and counts as used one epoch earlier, so the next frame may
    /// evict it (oldest shelves first) instead of finding the page full of glyphs it doesn't show.
    /// A shelf shared with newer glyphs keeps its newer use.
    pub fn insertUnused(atlas: *Atlas, key: Key, image: Image, epoch: u32) InsertError!Placed {
        atlas.advance(epoch);
        return atlas.place(key, image, @max(epoch - 1, 1), epoch);
    }

    fn place(atlas: *Atlas, key: Key, image: Image, stamp: u32, keep_since: u32) InsertError!Placed {
        assert(stamp > 0 and stamp <= atlas.epoch and keep_since <= atlas.epoch);
        if (std.debug.runtime_safety) assert(atlas.find(key) == null);
        assert(image.pixels.len == @as(usize, image.width) * image.height * atlas.bytes_per_pixel);
        // An image without ink (a space) is stored as 0×0: indexed, but no room and no pixels.
        const inked = image.width > 0 and image.height > 0;
        const width: u16 = if (inked) image.width + gutter else 0;
        const height: u16 = if (inked) image.height + gutter else 0;
        assert(width <= atlas.side_px and classHeight(height) <= atlas.side_px);

        if (atlas.entries_len == atlas.entries.len) try atlas.evictForEntry(keep_since);
        const band_id = try atlas.shelfFor(width, classHeight(height), keep_since);
        const band = &atlas.bands[band_id];
        const entry_index = atlas.newEntry();
        const entry = &atlas.entries[entry_index];
        entry.* = .{
            .key = @as(u48, @bitCast(key)),
            .x = band.x_used,
            .y = band.y,
            .width = if (inked) image.width else 0,
            .height = if (inked) image.height else 0,
            .left = image.left,
            .top = image.top,
            .band = band_id,
            .next = band.first,
        };
        band.first = entry_index;
        band.x_used += width;
        band.stamp = @max(band.stamp, stamp);
        if (inked) atlas.writePixels(entry, image.pixels);
        atlas.insertSlot(key, entry_index);
        atlas.stats.inserts += 1;
        assert(band.x_used <= atlas.side_px and atlas.entries_len <= atlas.entries.len);
        return placedOf(entry);
    }

    /// The rectangles written since the last call (one per dirty shelf, full shelf height), for
    /// upload from `pixels`. `out` must hold `side_px / 4` rects.
    pub fn takeDirty(atlas: *Atlas, out: []Rect) []Rect {
        assert(out.len >= atlas.bands.len);
        var len: usize = 0;
        for (atlas.dirty[0..atlas.dirty_len]) |id| {
            const band = &atlas.bands[id];
            band.listed_dirty = false;
            if (band.dirty_x1 <= band.dirty_x0) continue; // Evicted before upload.
            out[len] = .{ .x = band.dirty_x0, .y = band.y, .width = band.dirty_x1 - band.dirty_x0, .height = band.height };
            len += 1;
            band.dirty_x0 = 0;
            band.dirty_x1 = 0;
        }
        atlas.dirty_len = 0;
        return out[0..len];
    }

    fn advance(atlas: *Atlas, epoch: u32) void {
        assert(epoch > 0 and epoch >= atlas.epoch); // 0 is "never used".
        atlas.epoch = epoch;
    }

    /// Height class of a glyph `height` px tall (gutter included): a multiple of 4 px up to
    /// 64 px, then a multiple of a sixteenth of the next power of two, so a class wastes less than
    /// 12.5 % above 32 px. Always a multiple of 4.
    fn classHeight(height: u32) u16 {
        if (height <= band_quantum) return band_quantum;
        const step = @max(band_quantum, std.math.ceilPowerOfTwoAssert(u32, height) / 16);
        return @intCast(std.mem.alignForward(u32, height, step));
    }

    /// A shelf of height `class` with `width` free columns, making one if needed.
    fn shelfFor(atlas: *Atlas, width: u16, class: u16, keep_since: u32) InsertError!u16 {
        for (atlas.order[0..atlas.order_len]) |id| {
            const band = atlas.bands[id];
            if (band.kind == .shelf and band.height == class and band.x_used + width <= atlas.side_px) return id;
        }
        for (atlas.order[0..atlas.order_len], 0..) |id, position| {
            const band = atlas.bands[id];
            if (band.kind == .free and band.height >= class) return atlas.cut(@intCast(position), class);
        }
        const run = pickRun(atlas.bands, atlas.order[0..atlas.order_len], class, keep_since) orelse {
            atlas.stats.full += 1;
            return error.AtlasFull;
        };
        return atlas.cut(atlas.freeRun(run), class);
    }

    /// Makes room for one more entry: evicts the least recently used shelf that has glyphs.
    fn evictForEntry(atlas: *Atlas, keep_since: u32) InsertError!void {
        var oldest: ?u16 = null;
        for (atlas.order[0..atlas.order_len]) |id| {
            const band = atlas.bands[id];
            if (band.kind != .shelf or band.first == no_entry or band.stamp >= keep_since) continue;
            if (oldest == null or band.stamp < atlas.bands[oldest.?].stamp) oldest = id;
        }
        const id = oldest orelse {
            atlas.stats.full += 1;
            return error.AtlasFull;
        };
        atlas.evictShelf(id);
        assert(atlas.entries_len < atlas.entries.len);
    }

    /// Turns the band at `position` (in y order) into a shelf `class` px tall; the rest of it
    /// stays a free band below. Returns the shelf's id.
    fn cut(atlas: *Atlas, position: u16, class: u16) u16 {
        const id = atlas.order[position];
        const band = &atlas.bands[id];
        assert(band.kind == .free and band.height >= class and band.first == no_entry);
        if (band.height > class) {
            const rest = atlas.newBand(.{ .y = band.y + class, .height = band.height - class, .kind = .free });
            const tail = atlas.order[position + 1 .. atlas.order_len];
            std.mem.copyBackwards(u16, atlas.order[position + 2 ..][0..tail.len], tail);
            atlas.order[position + 1] = rest;
            atlas.order_len += 1;
        }
        band.* = .{ .y = band.y, .height = class, .kind = .shelf, .dirty_x0 = band.dirty_x0, .dirty_x1 = band.dirty_x1, .listed_dirty = band.listed_dirty };
        return id;
    }

    /// Evicts every shelf of `run` and merges its bands into one free band. Returns its position.
    fn freeRun(atlas: *Atlas, run: Run) u16 {
        assert(run.start <= run.end and run.end < atlas.order_len);
        var height: u16 = 0;
        for (atlas.order[run.start .. run.end + 1]) |id| {
            if (atlas.bands[id].kind == .shelf) atlas.evictShelf(id);
            height += atlas.bands[id].height;
        }
        const first = &atlas.bands[atlas.order[run.start]];
        first.height = height;
        for (atlas.order[run.start + 1 .. run.end + 1]) |id| atlas.releaseBand(id);
        const removed = run.end - run.start;
        const tail = atlas.order[run.end + 1 .. atlas.order_len];
        std.mem.copyForwards(u16, atlas.order[run.start + 1 ..][0..tail.len], tail);
        atlas.order_len -= removed;
        return run.start;
    }

    /// Drops every glyph of shelf `id` from the index; the band becomes free (same place, size).
    fn evictShelf(atlas: *Atlas, id: u16) void {
        const band = &atlas.bands[id];
        assert(band.kind == .shelf);
        var index = band.first;
        while (index != no_entry) {
            const entry = &atlas.entries[index];
            assert(entry.band == id);
            const next = entry.next;
            atlas.deleteSlot(atlas.slotOf(@bitCast(@as(u48, @intCast(entry.key)))));
            entry.next = atlas.entry_free;
            atlas.entry_free = index;
            atlas.entries_len -= 1;
            atlas.stats.glyphs_evicted += 1;
            index = next;
        }
        atlas.stats.shelves_evicted += 1;
        band.* = .{ .y = band.y, .height = band.height, .kind = .free, .listed_dirty = band.listed_dirty };
    }

    fn writePixels(atlas: *Atlas, entry: *const Entry, source: []const u8) void {
        const bpp: usize = atlas.bytes_per_pixel;
        const stride = atlas.strideBytes();
        const row_bytes = @as(usize, entry.width) * bpp;
        const origin = @as(usize, entry.y) * stride + @as(usize, entry.x) * bpp;
        for (0..entry.height) |row| {
            const dest = atlas.pixels[origin + row * stride ..][0 .. row_bytes + bpp];
            @memcpy(dest[0..row_bytes], source[row * row_bytes ..][0..row_bytes]);
            @memset(dest[row_bytes..], 0); // Right gutter.
        }
        @memset(atlas.pixels[origin + @as(usize, entry.height) * stride ..][0 .. row_bytes + bpp], 0); // Bottom gutter.

        const band = &atlas.bands[entry.band];
        const x1 = entry.x + entry.width + gutter;
        if (band.dirty_x1 <= band.dirty_x0) {
            band.dirty_x0 = entry.x;
            band.dirty_x1 = x1;
        } else {
            band.dirty_x0 = @min(band.dirty_x0, entry.x);
            band.dirty_x1 = @max(band.dirty_x1, x1);
        }
        if (!band.listed_dirty) {
            band.listed_dirty = true;
            atlas.dirty[atlas.dirty_len] = entry.band;
            atlas.dirty_len += 1;
        }
    }

    fn newBand(atlas: *Atlas, band: Band) u16 {
        const id = if (atlas.band_free_len > 0) blk: {
            atlas.band_free_len -= 1;
            break :blk atlas.band_free[atlas.band_free_len];
        } else blk: {
            assert(atlas.bands_used < atlas.bands.len);
            atlas.bands_used += 1;
            break :blk atlas.bands_used - 1;
        };
        // A recycled id may still be in the dirty list: keep the flag so it isn't listed twice.
        // A fresh id reads as zeroed memory (false).
        const listed = atlas.bands[id].listed_dirty;
        atlas.bands[id] = band;
        atlas.bands[id].listed_dirty = listed;
        return id;
    }

    fn releaseBand(atlas: *Atlas, id: u16) void {
        const band = &atlas.bands[id];
        assert(band.kind == .free and band.first == no_entry);
        band.dirty_x0 = 0;
        band.dirty_x1 = 0;
        atlas.band_free[atlas.band_free_len] = id;
        atlas.band_free_len += 1;
    }

    fn newEntry(atlas: *Atlas) u16 {
        atlas.entries_len += 1;
        if (atlas.entry_free != no_entry) {
            const index = atlas.entry_free;
            atlas.entry_free = atlas.entries[index].next;
            return index;
        }
        assert(atlas.entries_used < atlas.entries.len);
        atlas.entries_used += 1;
        return @intCast(atlas.entries_used - 1);
    }

    fn placedOf(entry: *const Entry) Placed {
        return .{ .x = entry.x, .y = entry.y, .width = entry.width, .height = entry.height, .left = entry.left, .top = entry.top };
    }

    // Index: open addressing, linear probing, home = high bits of a multiplicative hash.

    fn home(atlas: *const Atlas, key: u48) usize {
        return @intCast((@as(u64, key) *% 0x9E3779B97F4A7C15) >> atlas.table_shift);
    }

    fn find(atlas: *const Atlas, key: Key) ?usize {
        const raw: u48 = @bitCast(key);
        const mask = atlas.table.len - 1;
        var index = atlas.home(raw);
        while (true) : (index = (index + 1) & mask) {
            const slot = atlas.table[index];
            if (slot.entry == 0) return null;
            if (slot.key == raw) return index;
        }
    }

    fn slotOf(atlas: *const Atlas, key: Key) usize {
        return atlas.find(key).?; // Every pool entry is indexed (checked by `check`).
    }

    fn insertSlot(atlas: *Atlas, key: Key, entry_index: u16) void {
        const mask = atlas.table.len - 1;
        var index = atlas.home(@bitCast(key));
        while (atlas.table[index].entry != 0) index = (index + 1) & mask;
        atlas.table[index] = .{ .key = @bitCast(key), .entry = entry_index + 1 };
    }

    /// Backward-shift deletion (see `ShapeCache.deleteSlot`).
    fn deleteSlot(atlas: *Atlas, slot_index: usize) void {
        const mask = atlas.table.len - 1;
        var hole = slot_index;
        var index = (slot_index + 1) & mask;
        while (atlas.table[index].entry != 0) : (index = (index + 1) & mask) {
            const slot_home = atlas.home(atlas.table[index].key);
            if (((index -% slot_home) & mask) >= ((index -% hole) & mask)) {
                atlas.table[hole] = atlas.table[index];
                hole = index;
            }
        }
        atlas.table[hole] = .{ .key = 0, .entry = 0 };
    }

    /// Asserts every invariant (tests and debug checks; O(page)).
    pub fn check(atlas: *const Atlas) !void {
        var y: u32 = 0;
        var glyphs: u32 = 0;
        for (atlas.order[0..atlas.order_len]) |id| {
            const band = atlas.bands[id];
            try std.testing.expectEqual(y, band.y);
            try std.testing.expect(band.height > 0 and band.height % band_quantum == 0);
            y += band.height;
            if (band.kind == .free) {
                try std.testing.expect(band.first == no_entry and band.x_used == 0);
                continue;
            }
            var index = band.first;
            while (index != no_entry) : (index = atlas.entries[index].next) {
                const entry = atlas.entries[index];
                try std.testing.expectEqual(id, entry.band);
                try std.testing.expectEqual(band.y, entry.y);
                const width = if (entry.width > 0 and entry.height > 0) entry.width + gutter else 0;
                try std.testing.expect(entry.x + width <= band.x_used);
                try std.testing.expect(classHeight(if (entry.height > 0) entry.height + gutter else 0) == band.height);
                const slot = atlas.table[atlas.find(@bitCast(@as(u48, @intCast(entry.key)))) orelse return error.TestUnexpectedResult];
                try std.testing.expectEqual(index + 1, slot.entry);
                glyphs += 1;
            }
        }
        try std.testing.expectEqual(@as(u32, atlas.side_px), y);
        try std.testing.expectEqual(atlas.entries_len, glyphs);
        var slots: u32 = 0;
        for (atlas.table) |slot| slots += @intFromBool(slot.entry != 0);
        try std.testing.expectEqual(glyphs, slots);
    }
};

/// A run of adjacent bands, as positions in y order (inclusive).
pub const Run = struct { start: u16, end: u16 };

/// Which bands to evict to free `height` contiguous rows. Candidates are runs of adjacent bands
/// (in y order) that are at least `height` tall and contain no shelf used in `keep_since` or
/// later. Picks the
/// run whose newest use is oldest (pure LRU over runs; a free band counts as never used); on a tie
/// the shortest run, so fewer glyphs are lost. Null when every run hits a shelf in use.
/// Cost: O(bands × bands per run) ≈ 512 × 5 for 16 px text, at worst 512 × 144 for the tallest
/// class; only on a miss with a full page.
fn pickRun(bands: []const Atlas.Band, order: []const u16, height: u16, keep_since: u32) ?Run {
    var best: ?Run = null;
    var best_newest: u32 = 0;
    var best_height: u32 = 0;
    for (0..order.len) |start| {
        var run_height: u32 = 0;
        var newest: u32 = 0;
        for (order[start..], start..) |id, end| {
            const band = bands[id];
            if (band.kind == .shelf and band.stamp >= keep_since) break; // Kept (in use).
            run_height += band.height;
            newest = @max(newest, band.stamp);
            if (run_height < height) continue;
            if (best == null or newest < best_newest or (newest == best_newest and run_height < best_height)) {
                best = .{ .start = @intCast(start), .end = @intCast(end) };
                best_newest = newest;
                best_height = run_height;
            }
            break;
        }
    }
    return best;
}

const testing = std.testing;

/// A deterministic image for `key`, so a test can tell whether any other glyph overwrote it.
fn testImage(buffer: []u8, key: Key, width: u16, height: u16) Image {
    const pixels = buffer[0 .. @as(usize, width) * height];
    for (pixels, 0..) |*pixel, i| pixel.* = @truncate(@as(u64, @as(u48, @bitCast(key))) *% 31 +% i *% 7 +% 1);
    return .{ .width = width, .height = height, .left = -1, .top = @intCast(height), .pixels = pixels };
}

fn expectPixels(atlas: *const Atlas, placed: Placed, image: Image) !void {
    const stride = atlas.strideBytes();
    for (0..placed.height) |row| {
        const start = (@as(usize, placed.y) + row) * stride + placed.x;
        try testing.expectEqualSlices(u8, image.pixels[row * placed.width ..][0..placed.width], atlas.pixels[start..][0..placed.width]);
        try testing.expectEqual(@as(u8, 0), atlas.pixels[start + placed.width]); // Right gutter.
    }
}

test "Atlas: insert and get, gutters cleared, one dirty rect per shelf" {
    var atlas: Atlas = try .init(.{ .side_px = 64, .bytes_per_pixel = 1, .entries_max = 16 });
    defer atlas.deinit();
    @memset(atlas.pixels, 0xAA); // So the gutters must be written, not just left at zero.
    var buffer: [64 * 64]u8 = undefined;
    const key: Key = .{ .glyph = 36, .size_64 = 16 * 64, .face = 0, .bin = 0 };
    try testing.expectEqual(@as(?Placed, null), atlas.get(key, 1));
    const image = testImage(&buffer, key, 3, 2);
    const placed = try atlas.insert(key, image, 1);
    try testing.expectEqual(Placed{ .x = 0, .y = 0, .width = 3, .height = 2, .left = -1, .top = 2 }, placed);
    try testing.expectEqual(placed, atlas.get(key, 2).?);
    try expectPixels(&atlas, placed, image);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, atlas.pixels[2 * 64 ..][0..4]); // Bottom gutter.

    // A different bin is a different glyph, on the same shelf (class 4).
    const shifted = try atlas.insert(.{ .glyph = 36, .size_64 = 16 * 64, .face = 0, .bin = 2 }, testImage(&buffer, key, 3, 3), 2);
    try testing.expectEqual(@as(u16, 4), shifted.x);
    try testing.expectEqual(@as(u16, 0), shifted.y);

    var rects: [16]Rect = undefined;
    try testing.expectEqualSlices(Rect, &.{.{ .x = 0, .y = 0, .width = 8, .height = 4 }}, atlas.takeDirty(&rects));
    try testing.expectEqual(@as(usize, 0), atlas.takeDirty(&rects).len);
    // An empty glyph (a space) is indexed but takes no room and dirties nothing.
    const space = try atlas.insert(.{ .glyph = 3, .size_64 = 16 * 64, .face = 0, .bin = 0 }, .{ .width = 0, .height = 0, .left = 0, .top = 0, .pixels = &.{} }, 2);
    try testing.expectEqual(@as(u16, 0), space.width);
    try testing.expectEqual(@as(usize, 0), atlas.takeDirty(&rects).len);
    try atlas.check();
}

test "Atlas: height classes share shelves, a full shelf opens the next one" {
    try testing.expectEqual(@as(u16, 4), Atlas.classHeight(1));
    try testing.expectEqual(@as(u16, 12), Atlas.classHeight(9));
    try testing.expectEqual(@as(u16, 32), Atlas.classHeight(32));
    try testing.expectEqual(@as(u16, 36), Atlas.classHeight(33)); // Steps of 4 up to 64.
    try testing.expectEqual(@as(u16, 72), Atlas.classHeight(65)); // Steps of 8 up to 128.
    try testing.expectEqual(@as(u16, 576), Atlas.classHeight(513)); // Steps of 64 up to 1024.

    var atlas: Atlas = try .init(.{ .side_px = 64, .bytes_per_pixel = 1, .entries_max = 16 });
    defer atlas.deinit();
    var buffer: [64 * 64]u8 = undefined;
    // Four 15×10 glyphs (16×11 with gutters, class 12) fill one 64 px shelf.
    for (0..5) |i| {
        const key: Key = .{ .glyph = @intCast(i), .size_64 = 64, .face = 0, .bin = 0 };
        const placed = try atlas.insert(key, testImage(&buffer, key, 15, 10), 1);
        try testing.expectEqual(@as(u16, @intCast(i % 4 * 16)), placed.x);
        try testing.expectEqual(@as(u16, if (i < 4) 0 else 12), placed.y);
    }
    try atlas.check();
}

test "Atlas: evicts the least recently used shelf, never one used this epoch" {
    var atlas: Atlas = try .init(.{ .side_px = 64, .bytes_per_pixel = 1, .entries_max = 64 });
    defer atlas.deinit();
    var buffer: [64 * 64]u8 = undefined;
    // Four 16 px shelves (one 63×15 glyph each) fill the page; shelf i inserted in epoch i + 1.
    var keys: [4]Key = undefined;
    for (&keys, 0..) |*key, i| {
        key.* = .{ .glyph = @intCast(i), .size_64 = 64, .face = 0, .bin = 0 };
        _ = try atlas.insert(key.*, testImage(&buffer, key.*, 63, 15), @intCast(i + 1));
    }
    // Epoch 5 uses shelves 0 and 2. A new shelf must evict shelf 1, the oldest unused.
    _ = atlas.get(keys[0], 5).?;
    _ = atlas.get(keys[2], 5).?;
    const fresh: Key = .{ .glyph = 9, .size_64 = 64, .face = 0, .bin = 0 };
    const placed = try atlas.insert(fresh, testImage(&buffer, fresh, 10, 15), 5);
    try testing.expectEqual(@as(u16, 16), placed.y);
    try testing.expectEqual(@as(?Placed, null), atlas.get(keys[1], 5));
    try testing.expect(atlas.get(keys[3], 5) != null); // Now used in epoch 5 too.
    // Every shelf is in use this epoch: a 32 px glyph can't be placed.
    const tall: Key = .{ .glyph = 10, .size_64 = 64, .face = 0, .bin = 0 };
    try testing.expectError(error.AtlasFull, atlas.insert(tall, testImage(&buffer, tall, 10, 30), 5));
    // Next epoch, nothing is pinned: it evicts the oldest adjacent pair (shelves 0 and 1 → rows 0–31).
    const tall_placed = try atlas.insert(tall, testImage(&buffer, tall, 10, 30), 6);
    try testing.expectEqual(@as(u16, 0), tall_placed.y);
    try testing.expectEqual(@as(?Placed, null), atlas.get(keys[0], 6));
    try testing.expectEqual(@as(?Placed, null), atlas.get(fresh, 6));
    try testing.expectEqual(@as(u64, 1), atlas.stats.full);
    try atlas.check();
}

test "Atlas: insertKeeping keeps the glyphs of the epochs from keep_since on" {
    var atlas: Atlas = try .init(.{ .side_px = 64, .bytes_per_pixel = 1, .entries_max = 64 });
    defer atlas.deinit();
    var buffer: [64 * 64]u8 = undefined;
    // Four 16 px shelves fill the page: shelves 0–1 used in epoch 1, shelves 2–3 in epoch 2.
    var keys: [4]Key = undefined;
    for (&keys, 0..) |*key, i| {
        key.* = .{ .glyph = @intCast(i), .size_64 = 64, .face = 0, .bin = 0 };
        _ = try atlas.insert(key.*, testImage(&buffer, key.*, 63, 15), @intCast(1 + i / 2));
    }
    // Epoch 3 keeping epoch 2: only the shelves of epoch 1 may go.
    const a: Key = .{ .glyph = 10, .size_64 = 64, .face = 0, .bin = 0 };
    const b: Key = .{ .glyph = 11, .size_64 = 64, .face = 0, .bin = 0 };
    const c: Key = .{ .glyph = 12, .size_64 = 64, .face = 0, .bin = 0 };
    _ = try atlas.insertKeeping(a, testImage(&buffer, a, 63, 15), 3, 2);
    _ = try atlas.insertKeeping(b, testImage(&buffer, b, 63, 15), 3, 2);
    try testing.expectError(error.AtlasFull, atlas.insertKeeping(c, testImage(&buffer, c, 63, 15), 3, 2));
    for (keys[2..]) |key| try testing.expect(atlas.get(key, 3) != null);
    try atlas.check();
}

test "Atlas: a prefetched glyph evicts nothing shown, and the next frame may evict it" {
    var atlas: Atlas = try .init(.{ .side_px = 64, .bytes_per_pixel = 1, .entries_max = 64 });
    defer atlas.deinit();
    var buffer: [64 * 64]u8 = undefined;
    // Shelves 0–1 shown in epoch 5 (the frame before kept too), shelves 2–3 prefetched while it is shown.
    var keys: [4]Key = undefined;
    for (&keys, 0..) |*key, i| key.* = .{ .glyph = @intCast(i), .size_64 = 64, .face = 0, .bin = 0 };
    for (keys[0..2]) |key| _ = try atlas.insert(key, testImage(&buffer, key, 63, 15), 5);
    for (keys[2..]) |key| _ = try atlas.insertUnused(key, testImage(&buffer, key, 63, 15), 5);
    // More prefetch evicts older prefetched glyphs (unused too), never a shown one.
    const more: Key = .{ .glyph = 10, .size_64 = 64, .face = 0, .bin = 0 };
    _ = try atlas.insertUnused(more, testImage(&buffer, more, 63, 15), 5);
    for (keys[0..2]) |key| try testing.expect(atlas.peek(key) != null);
    try testing.expect(atlas.peek(keys[2]) == null); // The oldest unused shelf (y order breaks the tie).
    // A peek (a prefetch pass meeting a cached glyph) doesn't make it shown.
    try testing.expect(atlas.peek(keys[3]) != null);
    // Frame 6 keeps epoch 5: it evicts a prefetched shelf, not a shown one.
    const seen: Key = .{ .glyph = 11, .size_64 = 64, .face = 0, .bin = 0 };
    _ = try atlas.insertKeeping(seen, testImage(&buffer, seen, 63, 15), 6, 5);
    for (keys[0..2]) |key| try testing.expect(atlas.get(key, 6) != null);
    try testing.expect(atlas.peek(keys[3]) == null or atlas.peek(more) == null);
    try atlas.check();
}

test "Atlas: random workload keeps every live glyph intact" {
    var atlas: Atlas = try .init(.{ .side_px = 128, .bytes_per_pixel = 1, .entries_max = 96 });
    defer atlas.deinit();
    var buffer: [64 * 64]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(0x61746c6173);
    const random = prng.random();
    const keys_len = 400;
    // The model: what each key's image is (sizes fixed per key) and where it was placed.
    var sizes: [keys_len][2]u16 = undefined;
    for (&sizes) |*size| size.* = .{ random.uintAtMost(u16, 40), random.uintAtMost(u16, 40) };
    var placed: [keys_len]?Placed = @splat(null);
    var epoch: u32 = 1;
    for (0..20_000) |step| {
        if (step % 50 == 0) epoch += 1;
        // Frames draw from a window of keys that drifts, like scrolling.
        const window_start = (epoch * 3) % (keys_len - 60);
        const index = window_start + random.uintLessThan(usize, 60);
        const key: Key = .{ .glyph = @intCast(index), .size_64 = 64, .face = 1, .bin = 0 };
        if (atlas.get(key, epoch)) |hit| {
            try testing.expectEqual(placed[index].?, hit);
            continue;
        }
        placed[index] = null;
        const image = testImage(&buffer, key, sizes[index][0], sizes[index][1]);
        placed[index] = atlas.insert(key, image, epoch) catch |err| switch (err) {
            error.AtlasFull => null, // This epoch's window doesn't fit; allowed, counted.
        };
        if (step % 1000 == 0) try atlas.check();
    }
    try atlas.check();
    // Evicted keys are gone from the index; live ones still have their own pixels.
    for (placed, 0..) |maybe, index| {
        const key: Key = .{ .glyph = @intCast(index), .size_64 = 64, .face = 1, .bin = 0 };
        const live = atlas.get(key, epoch + 1) orelse continue;
        try testing.expectEqual(maybe.?, live);
        if (live.width > 0 and live.height > 0) try expectPixels(&atlas, live, testImage(&buffer, key, sizes[index][0], sizes[index][1]));
    }
    try testing.expect(atlas.stats.shelves_evicted > 0);
}
