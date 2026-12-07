//! Open faces by `FaceId`: the HarfBuzz font (shaping) and the FreeType face (rasterising) over
//! the same mapping. The 10 primaries open at init. A fallback face opens on the first word that
//! needs it (ADR-019, the documented lazy-init exception): the chain has 176 faces, and a Latin
//! document never touches one.
//!
//! Fault model: a primary that fails to open fails `init`. A fallback face that fails (in either
//! library) is logged once, remembered, and replaced by `fallback_on_error` (the body font) for
//! both shaping and rasterising, so glyph ids always match the face that draws them, and its text
//! renders as tofu instead of retrying the file on every word.
//! Memory: one mapping per opened face (HarfBuzz's blob, ADR-005), read by both libraries; the
//! table itself is fixed.
//! Threads: one owner. FreeType faces are not thread-safe, and opening is lazy.
const std = @import("std");
const limits = @import("limits");
const fonts = @import("fonts");
const hb = @import("hb.zig");
const ft = @import("ft.zig");
const glyph_jobs = @import("glyph_jobs.zig");

const assert = std.debug.assert;
const log = std.log.scoped(.faces);

pub const FaceTable = struct {
    set: *const fonts.FontSet,
    library: ft.Library,
    opened: [limits.font_faces_max]?Opened,
    failed: std.StaticBitSet(limits.font_faces_max),
    /// Faces opened so far (the non-null `opened` slots): frame building asserts it doesn't change.
    opened_count: u32,

    pub const Error = hb.Error || ft.Error;

    pub const Opened = struct {
        shaping: hb.Font,
        raster: ft.Face,

        fn open(library: *const ft.Library, face: fonts.Face) Error!Opened {
            var shaping = try hb.Font.open(face);
            errdefer shaping.close();
            return .{ .shaping = shaping, .raster = try ft.Face.open(library, shaping.bytes(), face.index) };
        }

        fn close(opened: *Opened) void {
            opened.raster.close();
            opened.shaping.close();
        }
    };

    pub const fallback_on_error = fonts.FontSet.primaryId(.body, .regular);

    pub fn init(table: *FaceTable, set: *const fonts.FontSet) Error!void {
        table.set = set;
        table.library = try .init();
        table.opened = @splat(null);
        table.failed = .empty;
        table.opened_count = 0;
        errdefer table.deinit();
        for (0..fonts.FontSet.primaries_len) |id| {
            table.opened[id] = try Opened.open(&table.library, set.face(@intCast(id)));
            table.opened_count += 1;
        }
    }

    pub fn openedCount(table: *const FaceTable) u32 {
        return table.opened_count;
    }

    pub fn deinit(table: *FaceTable) void {
        for (&table.opened) |*slot| if (slot.*) |*opened| {
            opened.close();
            slot.* = null;
        };
        table.library.deinit();
    }

    /// The HarfBuzz font for `id`, opening the face on first use.
    pub fn font(table: *FaceTable, id: fonts.FaceId) *const hb.Font {
        return &table.open(id).shaping;
    }

    /// The FreeType face for `id`, opening the face on first use.
    pub fn raster(table: *FaceTable, id: fonts.FaceId) *ft.Face {
        return &table.open(id).raster;
    }

    /// Where a worker finds the face drawing `id` (M3 task 7b): its own, or `fallback_on_error`
    /// when it failed to open. `id` was rasterised or shaped already (it's open or failed).
    pub fn source(table: *const FaceTable, id: fonts.FaceId) glyph_jobs.Source {
        assert(table.opened[id] != null or table.failed.isSet(id));
        const drawn: fonts.FaceId = if (table.opened[id] != null) id else fallback_on_error;
        const opened = &table.opened[drawn].?;
        const bytes = opened.shaping.bytes();
        return .{
            .face = drawn,
            .bytes = bytes.ptr,
            .bytes_len = @intCast(bytes.len),
            .index = table.set.face(drawn).index,
            .format = opened.raster.format,
        };
    }

    fn open(table: *FaceTable, id: fonts.FaceId) *Opened {
        assert(id < table.set.len());
        if (table.opened[id]) |*opened| return opened;
        if (!table.failed.isSet(id)) {
            if (Opened.open(&table.library, table.set.face(id))) |opened| {
                table.opened[id] = opened;
                table.opened_count += 1;
                return &table.opened[id].?;
            } else |err| {
                log.err("cannot open {s} (index {d}): {t}; its text renders as tofu", .{
                    table.set.face(id).path, table.set.face(id).index, err,
                });
                table.failed.set(id);
            }
        }
        return &table.opened[fallback_on_error].?;
    }
};
