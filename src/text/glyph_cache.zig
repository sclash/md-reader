//! Glyph cache (DESIGN §5): a shaped glyph at a pixel size and subpixel bin → its rectangle in an
//! atlas page, rasterised with FreeType on a miss. Owns the two pages (R8 masks, RGBA colour) and
//! FreeType's output buffer. The face's raster format picks the page, so colour emoji go to RGBA.
//!
//! Fault model: a glyph FreeType can't draw (`error.GlyphLoad`, `error.GlyphTooLarge`) is logged
//! once and cached as an empty glyph, so it draws nothing and isn't retried every frame. The only
//! error left for the caller is `error.AtlasFull` (the frame needs more than a page holds; DESIGN §5).
//! A miss is rasterised only if the caller's `RasterBudget` admits it; otherwise `get` returns null
//! and the glyph is left for a later frame (M3 task 7a, DESIGN §7 "Glyph upload").
//! Memory: the pages (4 MiB R8 + 16 MiB RGBA of address space, committed on touch) and a 1 MiB
//! raster buffer, all reserved at init.
//! Threads: one owner, the thread that builds frames (FreeType faces aren't thread-safe).
const std = @import("std");
const limits = @import("limits");
const core = @import("core");
const fonts = @import("fonts");
const ft = @import("ft.zig");
const atlas = @import("atlas.zig");
const shapes = @import("shapes.zig");
const FaceTable = @import("faces.zig").FaceTable;

const assert = std.debug.assert;
const log = std.log.scoped(.glyphs);

pub const Page = enum(u1) { mask, color };

pub const Request = struct {
    face: fonts.FaceId,
    /// Glyph index from HarfBuzz (OpenType fonts have at most 65 535).
    glyph: u32,
    /// Pixel size in 1/64 px (the em size times the scale), 1–1023 px.
    size_64: u32,
    /// Subpixel x position (ignored for colour glyphs, which have one).
    bin: ft.Bin,
};

pub const Glyph = struct {
    page: Page,
    placed: atlas.Placed,
};

/// How much rasterising one frame may still do (M3 task 7a, the user's choice: a time cap). A frame
/// meeting more new glyphs than it can rasterise in time (a first scroll through CJK text: ≈ 15 µs
/// each, ≈ 115 per line at 1080p) draws the ones it reached and leaves the rest as nothing; the
/// caller draws another frame at once, which finds the rasterised ones cached and goes on. Each
/// frame rasterises at least one glyph, so this converges (unlike a full atlas, DESIGN §5).
pub const RasterBudget = struct {
    /// Null: no cap, every miss is rasterised (headless renders, goldens, the startup warm-up).
    cap: ?Cap,
    /// Misses rasterised so far in this frame.
    rasterised: u32 = 0,
    /// Misses left for a later frame.
    deferred: u32 = 0,

    pub const Cap = struct {
        io: std.Io,
        /// Monotonic clock (`core.trace.nowNs`): no miss starts rasterising at or after it.
        deadline_ns: u64,
    };

    pub const unlimited: RasterBudget = .{ .cap = null };

    /// Whether the frame may rasterise one more miss now; counts the answer. The clock is read
    /// before rasterising, so a frame overshoots its deadline by at most one glyph (≈ 15 µs CJK,
    /// ≤ 0.8 ms a cold colour emoji). Reading it costs ≈ 20 ns beside a ≥ 8 µs raster.
    pub fn admit(budget: *RasterBudget) bool {
        // Policy (user's choice, M3 task 7a; each rule has a test below):
        // 1. No cap: always.
        // 2. The frame's first miss: always, even past the deadline, so every frame makes progress.
        // 3. Once one miss is deferred, every later one is too, without reading the clock again
        //    (time only moves forward, and the frame stays one cut: glyphs before it, none after).
        // 4. Otherwise, while the clock is before the deadline.
        const cap = budget.cap orelse return budget.count(true);
        if (budget.deferred > 0) return budget.count(false);
        if (budget.rasterised == 0) return budget.count(true);
        return budget.count(core.trace.nowNs(cap.io) < cap.deadline_ns);
    }

    fn count(budget: *RasterBudget, admitted: bool) bool {
        if (admitted) budget.rasterised += 1 else budget.deferred += 1;
        return admitted;
    }
};

pub const GlyphCache = struct {
    pages: [2]atlas.Atlas,
    arena: core.BoundedArena,
    scratch: []u8,

    pub fn init() core.BoundedArena.InitError!GlyphCache {
        var mask: atlas.Atlas = try .init(.{ .bytes_per_pixel = 1 });
        errdefer mask.deinit();
        var color: atlas.Atlas = try .init(.{ .bytes_per_pixel = 4 });
        errdefer color.deinit();
        var arena: core.BoundedArena = try .init(ft.scratch_bytes);
        errdefer arena.deinit();
        // Can't fail: the arena is exactly this size and page-aligned.
        const scratch = arena.alloc(ft.scratch_bytes, .fromByteUnits(64)) catch unreachable;
        return .{ .pages = .{ mask, color }, .arena = arena, .scratch = scratch };
    }

    pub fn deinit(cache: *GlyphCache) void {
        for (&cache.pages) |*atlas_page| atlas_page.deinit();
        cache.arena.deinit();
        cache.* = undefined;
    }

    pub fn page(cache: *GlyphCache, which: Page) *atlas.Atlas {
        return &cache.pages[@intFromEnum(which)];
    }

    /// The glyph's place in its page, rasterising it on a miss if `budget` admits it; null when it
    /// doesn't (the glyph isn't drawn this frame). `epoch` is the frame number (≥ 1, never
    /// decreasing): glyphs returned in the current epoch are never evicted.
    pub fn get(cache: *GlyphCache, faces: *FaceTable, request: Request, epoch: u32, budget: *RasterBudget) atlas.Atlas.InsertError!?Glyph {
        assert(request.glyph <= std.math.maxInt(u16));
        assert(request.size_64 >= 64 and request.size_64 <= std.math.maxInt(u16));
        const face = faces.raster(request.face);
        const which: Page = switch (face.format) {
            .mask => .mask,
            .rgba => .color,
        };
        const bin: ft.Bin = if (which == .color) 0 else request.bin;
        const key: atlas.Key = .{
            .glyph = @intCast(request.glyph),
            .size_64 = @intCast(request.size_64),
            .face = @intCast(request.face),
            .bin = bin,
        };
        const target = cache.page(which);
        if (target.get(key, epoch)) |placed| return .{ .page = which, .placed = placed };
        if (!budget.admit()) return null;

        const image: atlas.Image = if (face.rasterize(request.glyph, request.size_64, bin, cache.scratch)) |bitmap| .{
            .width = bitmap.width,
            .height = bitmap.height,
            .left = bitmap.left,
            .top = bitmap.top,
            .pixels = bitmap.pixels,
        } else |err| blk: {
            log.warn("face {d} glyph {d} at {d}/64 px: {t}; drawn as nothing", .{ request.face, request.glyph, request.size_64, err });
            break :blk .{ .width = 0, .height = 0, .left = 0, .top = 0, .pixels = &.{} };
        };
        return .{ .page = which, .placed = try target.insert(key, image, epoch) };
    }

    /// The atlas key's face for vector shapes (`shapes.zig`): above every font's id.
    pub const shape_face = std.math.maxInt(@FieldType(atlas.Key, "face"));

    /// A vector shape's place in the mask page, filled on a miss if `budget` admits it (ADR-028),
    /// else null. Its bitmap's top-left is the pixel holding the shape's square's top-left
    /// (`left`/`top` are 0).
    pub fn getShape(cache: *GlyphCache, faces: *FaceTable, request: shapes.Request, epoch: u32, budget: *RasterBudget) atlas.Atlas.InsertError!?atlas.Placed {
        comptime assert(shape_face >= limits.font_faces_max);
        const key: atlas.Key = .{ .glyph = request.keyGlyph(), .size_64 = request.size_64, .face = shape_face, .bin = 0 };
        const target = cache.page(.mask);
        if (target.get(key, epoch)) |placed| return placed;
        if (!budget.admit()) return null;
        var buffer: shapes.OutlineBuffer = undefined;
        const side = request.bitmapSide();
        const image: atlas.Image = if (ft.fillOutline(&faces.library, shapes.outline(request, &buffer), side, side, cache.scratch)) |bitmap| .{
            .width = bitmap.width,
            .height = bitmap.height,
            .left = 0,
            .top = 0,
            .pixels = bitmap.pixels,
        } else |err| blk: {
            log.warn("shape {t} at {d}/64 px: {t}; drawn as nothing", .{ request.shape, request.size_64, err });
            break :blk .{ .width = 0, .height = 0, .left = 0, .top = 0, .pixels = &.{} };
        };
        return try target.insert(key, image, epoch);
    }
};

const testing = std.testing;

test "GlyphCache: a mixed paragraph rasterises once per glyph, emoji go to the colour page" {
    const unibreak = @import("unibreak.zig");
    const hb = @import("hb.zig");
    const itemize = @import("itemize.zig");
    const ShapeCache = @import("shape_cache.zig").ShapeCache;
    unibreak.init();
    var set: fonts.FontSet = undefined;
    try set.init();
    defer set.deinit();
    var memo: @import("fallback.zig").FaceMemo = try .init();
    defer memo.deinit();
    var faces: FaceTable = undefined;
    try faces.init(&set);
    defer faces.deinit();
    var shaper: hb.Shaper = try .init();
    defer shaper.deinit();
    var shape_cache: ShapeCache = try .init(.{});
    defer shape_cache.deinit();
    var cache: GlyphCache = try .init();
    defer cache.deinit();
    const scratch = try testing.allocator.alloc(hb.Glyph, limits.shape_glyphs_max);
    defer testing.allocator.free(scratch);

    const text = "Hello \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} 日本 Hello ";
    var breaks: [text.len]u8 = undefined;
    var words_buffer: [text.len]itemize.Word = undefined;
    const words = itemize.itemize(&memo, &set, .{ .family = .body, .style = .regular }, text, &breaks, &words_buffer);
    var color_glyphs: usize = 0;
    for (1..3) |epoch| {
        for (words) |word| {
            for (try itemize.shapeWord(&shape_cache, &shaper, &faces, text, word, scratch)) |shaped| {
                var budget: RasterBudget = .unlimited;
                const glyph = (try cache.get(&faces, .{ .face = word.face, .glyph = shaped.id, .size_64 = 20 * 64, .bin = 1 }, @intCast(epoch), &budget)).?;
                if (glyph.page == .color) {
                    color_glyphs += 1;
                    try testing.expect(glyph.placed.width >= 24 and glyph.placed.width <= 27); // 136 × 20/109 ≈ 25
                }
            }
        }
    }
    try testing.expectEqual(@as(usize, 2), color_glyphs); // The ZWJ family is one glyph, seen twice.
    const mask = cache.page(.mask);
    // Distinct masks: H e l o (space), 日 本, and the space of the body font. The second pass hits.
    try testing.expectEqual(mask.stats.inserts, mask.stats.misses);
    try testing.expect(mask.stats.inserts >= 6 and mask.stats.inserts <= 8);
    try testing.expectEqual(@as(u64, 1), cache.page(.color).stats.inserts);
    try mask.check();
}

test "RasterBudget: no cap admits every miss" {
    var budget: RasterBudget = .unlimited;
    for (0..1000) |_| try testing.expect(budget.admit());
    try testing.expectEqual(@as(u32, 1000), budget.rasterised);
    try testing.expectEqual(@as(u32, 0), budget.deferred);
}

test "RasterBudget: past the deadline, the frame still rasterises its first miss, then defers the rest" {
    var budget: RasterBudget = .{ .cap = .{ .io = testing.io, .deadline_ns = 0 } };
    try testing.expect(budget.admit()); // Rule 2: progress, so a run of frames converges.
    for (0..5) |_| try testing.expect(!budget.admit());
    try testing.expectEqual(@as(u32, 1), budget.rasterised);
    try testing.expectEqual(@as(u32, 5), budget.deferred);
}

test "RasterBudget: before the deadline every miss is admitted; once one is deferred, all later ones are" {
    var budget: RasterBudget = .{ .cap = .{ .io = testing.io, .deadline_ns = std.math.maxInt(u64) } };
    for (0..100) |_| try testing.expect(budget.admit());
    // The deadline passes mid-frame (moved here by hand): the rest of the frame is deferred,
    // even if the clock were to say otherwise (rule 3).
    budget.cap.?.deadline_ns = 0;
    try testing.expect(!budget.admit());
    budget.cap.?.deadline_ns = std.math.maxInt(u64);
    try testing.expect(!budget.admit());
    try testing.expectEqual(@as(u32, 100), budget.rasterised);
    try testing.expectEqual(@as(u32, 2), budget.deferred);
}

test "GlyphCache: a deferred miss isn't cached, a hit never asks the budget" {
    var set: fonts.FontSet = undefined;
    try set.init();
    defer set.deinit();
    var faces: FaceTable = undefined;
    try faces.init(&set);
    defer faces.deinit();
    var cache: GlyphCache = try .init();
    defer cache.deinit();
    const face = fonts.FontSet.primaryId(.body, .regular);
    const a: Request = .{ .face = face, .glyph = 36, .size_64 = 16 * 64, .bin = 0 };
    const b: Request = .{ .face = face, .glyph = 37, .size_64 = 16 * 64, .bin = 0 };
    var past: RasterBudget = .{ .cap = .{ .io = testing.io, .deadline_ns = 0 } };
    try testing.expect((try cache.get(&faces, a, 1, &past)) != null);
    try testing.expect((try cache.get(&faces, b, 1, &past)) == null);
    try testing.expect((try cache.get(&faces, a, 1, &past)) != null); // A hit: drawn, not counted.
    try testing.expectEqual(@as(u32, 1), past.rasterised);
    try testing.expectEqual(@as(u32, 1), past.deferred);
    // The next frame rasterises it.
    var next: RasterBudget = .{ .cap = .{ .io = testing.io, .deadline_ns = 0 } };
    try testing.expect((try cache.get(&faces, b, 2, &next)) != null);
    try testing.expectEqual(@as(u64, 2), cache.page(.mask).stats.inserts);
}
