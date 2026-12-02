//! Glyph cache (DESIGN §5): a shaped glyph at a pixel size and subpixel bin → its rectangle in an
//! atlas page, rasterised with FreeType on a miss. Owns the two pages (R8 masks, RGBA colour) and
//! FreeType's output buffer. The face's raster format picks the page, so colour emoji go to RGBA.
//!
//! Fault model: a glyph FreeType can't draw (`error.GlyphLoad`, `error.GlyphTooLarge`) is logged
//! once and cached as an empty glyph, so it draws nothing and isn't retried every frame. The only
//! error left for the caller is `error.AtlasFull` (the frame needs more than a page holds; DESIGN §5).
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

    /// The glyph's place in its page, rasterising it on a miss. `epoch` is the frame number
    /// (≥ 1, never decreasing): glyphs returned in the current epoch are never evicted.
    pub fn get(cache: *GlyphCache, faces: *FaceTable, request: Request, epoch: u32) atlas.Atlas.InsertError!Glyph {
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

    /// A vector shape's place in the mask page, filled on a miss (ADR-028). Its bitmap's top-left
    /// is the pixel holding the shape's square's top-left (`left`/`top` are 0).
    pub fn getShape(cache: *GlyphCache, faces: *FaceTable, request: shapes.Request, epoch: u32) atlas.Atlas.InsertError!atlas.Placed {
        comptime assert(shape_face >= limits.font_faces_max);
        const key: atlas.Key = .{ .glyph = request.keyGlyph(), .size_64 = request.size_64, .face = shape_face, .bin = 0 };
        const target = cache.page(.mask);
        if (target.get(key, epoch)) |placed| return placed;
        var points: [ft.polygon_points_max][2]i32 = undefined;
        const side = request.bitmapSide();
        const image: atlas.Image = if (ft.fillPolygon(&faces.library, shapes.polygon(request, &points), side, side, cache.scratch)) |bitmap| .{
            .width = bitmap.width,
            .height = bitmap.height,
            .left = 0,
            .top = 0,
            .pixels = bitmap.pixels,
        } else |err| blk: {
            log.warn("shape {t} at {d}/64 px: {t}; drawn as nothing", .{ request.shape, request.size_64, err });
            break :blk .{ .width = 0, .height = 0, .left = 0, .top = 0, .pixels = &.{} };
        };
        return target.insert(key, image, epoch);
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
                const glyph = try cache.get(&faces, .{ .face = word.face, .glyph = shaped.id, .size_64 = 20 * 64, .bin = 1 }, @intCast(epoch));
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
