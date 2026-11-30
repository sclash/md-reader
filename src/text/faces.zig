//! Open HarfBuzz fonts by `FaceId`. The 10 primaries open at init. A fallback face opens on the
//! first word that needs it (ADR-019, the documented lazy-init exception): the chain has 176
//! faces, and a Latin document never touches one.
//!
//! Fault model: a primary that fails to open fails `init`. A fallback face that fails is logged
//! once, remembered, and replaced by `fallback_on_error` (the body font), so its text renders as
//! tofu instead of retrying the file on every word.
//! Memory: one mapping per opened face (HarfBuzz's blob, ADR-005); the table itself is fixed.
const std = @import("std");
const limits = @import("limits");
const fonts = @import("fonts");
const hb = @import("hb.zig");

const assert = std.debug.assert;
const log = std.log.scoped(.faces);

pub const FaceTable = struct {
    set: *const fonts.FontSet,
    fonts: [limits.font_faces_max]?hb.Font,
    failed: std.StaticBitSet(limits.font_faces_max),

    pub const fallback_on_error = fonts.FontSet.primaryId(.body, .regular);

    pub fn init(table: *FaceTable, set: *const fonts.FontSet) hb.Error!void {
        table.set = set;
        table.fonts = @splat(null);
        table.failed = .empty;
        errdefer table.deinit();
        for (0..fonts.FontSet.primaries_len) |id| {
            table.fonts[id] = try hb.Font.open(set.face(@intCast(id)));
        }
    }

    pub fn deinit(table: *FaceTable) void {
        for (&table.fonts) |*slot| if (slot.*) |*opened| {
            opened.close();
            slot.* = null;
        };
    }

    /// The font for `id`, opening it on first use.
    pub fn font(table: *FaceTable, id: fonts.FaceId) *const hb.Font {
        assert(id < table.set.len());
        if (table.fonts[id]) |*opened| return opened;
        if (!table.failed.isSet(id)) {
            if (hb.Font.open(table.set.face(id))) |opened| {
                table.fonts[id] = opened;
                return &table.fonts[id].?;
            } else |err| {
                log.err("cannot open {s} (index {d}): {t}; its text renders as tofu", .{
                    table.set.face(id).path, table.set.face(id).index, err,
                });
                table.failed.set(id);
            }
        }
        return &table.fonts[fallback_on_error].?;
    }
};
