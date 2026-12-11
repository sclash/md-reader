//! Image sizes for layout (DESIGN §6, §14; M5 task 1b). Pure data: the app fills the table
//! (from `width`/`height` attributes in M5 task 4, and from `image/decode.zig`'s header once
//! tasks 1c/3 report it); layout only asks for a resolved box.
//!
//! A box comes from the HTML attributes when given, else from the intrinsic size; with one of
//! the two only, the intrinsic ratio fills the other. `max-width: 100%` caps it at the content
//! width (GitHub's `img { max-width: 100% }`) and keeps the ratio. No size at all means the
//! placeholder is measured from its label (the alt text and its source), so it never jumps to an
//! arbitrary default.
//!
//! `generation` changes whenever an entry's size or status does: `Document.layoutUpTo` reuses
//! another layout's blocks only at the same value, so a finished decode re-lays out the blocks
//! that show it (task 1c).
const std = @import("std");
const units_zig = @import("units.zig");

const assert = std.debug.assert;

/// What is known about an image source.
pub const Status = enum {
    /// Not read yet (or remote images are off): the box hugs its label.
    pending,
    /// The header gave a size (pixels may still be decoding).
    ready,
    /// The source doesn't exist or couldn't be read.
    missing,
    /// The bytes aren't an image stb can decode.
    undecodable,
    /// GitHub's `#gh-dark-mode-only` / `#gh-light-mode-only` excludes it at this theme
    /// (`display: none`): no box, no label, no decode (M5 task 5).
    hidden,
};

pub const Size = struct {
    width_css_px: f32 = 0,
    height_css_px: f32 = 0,
    /// `width="50%"`: resolved against the containing block's content width when layout knows it
    /// (0: no percentage; a pixel or intrinsic width wins, as CSS does).
    width_percent: u8 = 0,
};

pub const Entry = struct {
    status: Status = .pending,
    /// The decoded header's size (CSS px; `image/decode.zig` counts image pixels as CSS px, so a
    /// 2× screen shows the image at twice the device pixels, as Chrome does).
    intrinsic: Size = .{},
    /// HTML `width`/`height` attributes, when the HTML subset (M5 task 4) gives them.
    attribute: Size = .{},
    /// A GPU texture exists (M5 task 1c): layout leaves out the placeholder and its label. The
    /// renderer draws the image over the reserved box. False while the header is known but the
    /// pixels or their texture aren't ready yet.
    drawable: bool = false,
};

/// The sizes of a document's images, indexed as `ir.Doc.images` is.
pub const Table = struct {
    /// One per image; an index past the end is a pending image (the layout test path).
    entries: []const Entry = &.{},
    /// Bumped when an entry changes (a size arrived, a source failed); 0 before anything is known.
    generation: u32 = 0,

    pub fn empty() Table {
        return .{};
    }

    pub fn get(table: *const Table, index: u32) Entry {
        return if (index < table.entries.len) table.entries[index] else .{};
    }
};

/// A resolved image box, in physical 1/64 px.
pub const Box = struct {
    width_64: i32,
    height_64: i32,
};

/// The box `entry` reserves in `content_width_64` at `scale`, or null when no dimension is known
/// (the placeholder is measured from its label instead).
pub fn resolve(entry: Entry, content_width_64: i32, scale: f32) ?Box {
    assert(content_width_64 >= 0);
    assert(scale > 0);
    const intrinsic = entry.intrinsic;
    const attribute = entry.attribute;
    // `width="50%"` is a share of the containing block's content width (CSS's `width: 50%` for
    // an inline replaced element). Without a known content width (measuring a table), it falls
    // back to the intrinsic size rather than to zero.
    const content_css_px = if (content_width_64 > 0) @as(f32, @floatFromInt(content_width_64)) / (scale * 64) else 0;
    const attribute_width_css_px = if (attribute.width_percent > 0 and content_css_px > 0)
        content_css_px * @as(f32, @floatFromInt(attribute.width_percent)) / 100
    else
        attribute.width_css_px;
    // An attribute present at all makes the other dimension auto (0) for the intrinsic ratio:
    // `<img width=50>` does not take the image's full intrinsic height.
    const percent_unresolved = attribute.width_percent > 0 and content_css_px <= 0;
    const has_attribute = attribute_width_css_px > 0 or attribute.height_css_px > 0 or attribute.width_percent > 0;
    var width_css_px = if (attribute_width_css_px > 0)
        attribute_width_css_px
    else if (percent_unresolved and attribute.height_css_px <= 0)
        intrinsic.width_css_px
    else if (!has_attribute)
        intrinsic.width_css_px
    else
        0;
    var height_css_px = if (has_attribute) attribute.height_css_px else intrinsic.height_css_px;
    const ratio: f32 = if (intrinsic.width_css_px > 0 and intrinsic.height_css_px > 0)
        intrinsic.height_css_px / intrinsic.width_css_px
    else
        0;
    if (width_css_px <= 0 and height_css_px <= 0) return null;
    if (width_css_px <= 0) {
        // `height` alone: the intrinsic ratio gives the width.
        if (ratio <= 0) return null;
        width_css_px = height_css_px / ratio;
    }
    if (height_css_px <= 0) {
        // `width` alone: the intrinsic ratio gives the height.
        if (ratio <= 0) return null;
        height_css_px = width_css_px * ratio;
    }
    if (content_width_64 > 0) {
        const limit_css_px = @as(f32, @floatFromInt(content_width_64)) / (scale * 64);
        if (width_css_px > limit_css_px) {
            height_css_px *= limit_css_px / width_css_px;
            width_css_px = limit_css_px;
        }
    }
    if (!(width_css_px > 0 and height_css_px > 0)) return null;
    const u: units_zig.Units = .init(scale);
    return .{
        .width_64 = @max(u.length(width_css_px), 1),
        .height_64 = @max(u.length(height_css_px), 1),
    };
}

/// The short reason shown for a broken image (§17 `image_broken`), or null when it isn't broken.
pub fn reason(status: Status) ?[]const u8 {
    return switch (status) {
        .pending, .ready, .hidden => null,
        .missing => "missing",
        .undecodable => "undecodable",
    };
}

/// Whether the placeholder gets the danger border (§17 `image_broken`).
pub fn broken(status: Status) bool {
    return reason(status) != null;
}

/// How much of a source the placeholder shows.
pub const source_bytes_max = 120;

/// `href` as the placeholder shows it (§17 `image_placeholder`: the host or path): a URL without
/// its scheme (`https://github.com/a/b` -> `github.com/a/b`), `data:` with its media type only,
/// or the path as written. Truncated to `out` with "…", on a UTF-8 boundary.
pub fn displaySource(href: []const u8, out: []u8) []const u8 {
    assert(out.len >= 4);
    if (href.len == 0) return "";
    var rest = href;
    if (std.ascii.startsWithIgnoreCase(rest, "https://")) {
        rest = rest["https://".len..];
    } else if (std.ascii.startsWithIgnoreCase(rest, "http://")) {
        rest = rest["http://".len..];
    } else if (std.ascii.startsWithIgnoreCase(rest, "data:")) {
        // A data URL's payload is noise; its media type identifies it (`data:image/png;base64,…`).
        const comma = std.mem.indexOfScalar(u8, rest, ',') orelse rest.len;
        const params = std.mem.indexOfScalar(u8, rest, ';') orelse comma;
        const media = rest[0..@min(@min(comma, params), out.len)];
        @memcpy(out[0..media.len], media);
        return out[0..media.len];
    }
    if (rest.len <= out.len) {
        @memcpy(out[0..rest.len], rest);
        return out[0..rest.len];
    }
    // Cut on a character boundary, then say so.
    const ellipsis = "…";
    var cut: usize = out.len - ellipsis.len;
    while (cut > 0 and rest[cut] & 0xC0 == 0x80) cut -= 1;
    @memcpy(out[0..cut], rest[0..cut]);
    @memcpy(out[cut..][0..ellipsis.len], ellipsis);
    return out[0 .. cut + ellipsis.len];
}

const testing = std.testing;

test "resolve: intrinsic size, attributes, ratio and max-width" {
    const intrinsic: Entry = .{ .status = .ready, .intrinsic = .{ .width_css_px = 200, .height_css_px = 100 } };
    // Intrinsic at 1×.
    const one = resolve(intrinsic, 0, 1).?;
    try testing.expectEqual(@as(i32, 200 * 64), one.width_64);
    try testing.expectEqual(@as(i32, 100 * 64), one.height_64);
    // max-width: 100 % of a 100 px content box keeps the ratio.
    const capped = resolve(intrinsic, 100 * 64, 1).?;
    try testing.expectEqual(@as(i32, 100 * 64), capped.width_64);
    try testing.expectEqual(@as(i32, 50 * 64), capped.height_64);
    // At 1.25× the CSS size scales with the page; 200.5 px truncates to 1/64 (as Chrome does).
    const fractional = resolve(intrinsic, 0, 1.25).?;
    try testing.expectEqual(@as(i32, 250 * 64), fractional.width_64);
    try testing.expectEqual(@as(i32, 125 * 64), fractional.height_64);
    // An attribute width alone uses the intrinsic ratio.
    const wide: Entry = .{ .status = .ready, .intrinsic = .{ .width_css_px = 200, .height_css_px = 100 }, .attribute = .{ .width_css_px = 50 } };
    const by_width = resolve(wide, 0, 1).?;
    try testing.expectEqual(@as(i32, 50 * 64), by_width.width_64);
    try testing.expectEqual(@as(i32, 25 * 64), by_width.height_64);
    // An attribute height alone uses it too.
    const tall: Entry = .{ .status = .ready, .intrinsic = .{ .width_css_px = 200, .height_css_px = 100 }, .attribute = .{ .height_css_px = 30 } };
    const by_height = resolve(tall, 0, 1).?;
    try testing.expectEqual(@as(i32, 60 * 64), by_height.width_64);
    try testing.expectEqual(@as(i32, 30 * 64), by_height.height_64);
    // Both attributes win over the intrinsic size.
    const both: Entry = .{ .status = .ready, .intrinsic = .{ .width_css_px = 200, .height_css_px = 100 }, .attribute = .{ .width_css_px = 20, .height_css_px = 40 } };
    const overridden = resolve(both, 0, 1).?;
    try testing.expectEqual(@as(i32, 20 * 64), overridden.width_64);
    try testing.expectEqual(@as(i32, 40 * 64), overridden.height_64);
    // `width="50%"` of an 800 px content box keeps the intrinsic ratio (rust's README logo).
    const percent: Entry = .{ .status = .ready, .intrinsic = .{ .width_css_px = 200, .height_css_px = 100 }, .attribute = .{ .width_percent = 50 } };
    const half = resolve(percent, 800 * 64, 1).?;
    try testing.expectEqual(@as(i32, 400 * 64), half.width_64);
    try testing.expectEqual(@as(i32, 200 * 64), half.height_64);
    // Without a known content width (a table's intrinsic measurement) it falls back to intrinsic.
    const measured = resolve(percent, 0, 1).?;
    try testing.expectEqual(@as(i32, 200 * 64), measured.width_64);
    try testing.expectEqual(@as(i32, 100 * 64), measured.height_64);
}

test "resolve: no known size is null; status doesn't change the box" {
    try testing.expect(resolve(.{}, 900 * 64, 1) == null);
    try testing.expect(resolve(.{ .status = .missing }, 900 * 64, 1) == null);
    const broken_entry: Entry = .{ .status = .missing, .intrinsic = .{ .width_css_px = 40, .height_css_px = 40 } };
    try testing.expectEqual(@as(i32, 40 * 64), resolve(broken_entry, 900 * 64, 1).?.width_64);
}

test "displaySource: scheme, path, data and truncation" {
    var buffer: [source_bytes_max]u8 = undefined;
    try testing.expectEqualStrings("github.com/a/b", displaySource("https://github.com/a/b", &buffer));
    try testing.expectEqualStrings("example.com/x", displaySource("HTTP://example.com/x", &buffer));
    try testing.expectEqualStrings("assets/logo.png", displaySource("assets/logo.png", &buffer));
    try testing.expectEqualStrings("data:image/png", displaySource("data:image/png;base64,AAAA", &buffer));
    var long: [source_bytes_max + 20]u8 = undefined;
    @memset(&long, 'a');
    const cut = displaySource(&long, &buffer);
    try testing.expectEqual(source_bytes_max, cut.len);
    try testing.expect(std.mem.endsWith(u8, cut, "…"));
    // A cut inside a multibyte character backs up to its start.
    @memset(&long, 'a');
    long[source_bytes_max - 2] = 0xC3;
    long[source_bytes_max - 1] = 0xA9;
    const unicode = displaySource(&long, &buffer);
    try testing.expect(std.unicode.utf8ValidateSlice(unicode));
}

test "reason and broken" {
    try testing.expect(reason(.pending) == null);
    try testing.expect(reason(.ready) == null);
    try testing.expect(reason(.hidden) == null);
    try testing.expectEqualStrings("missing", reason(.missing).?);
    try testing.expectEqualStrings("undecodable", reason(.undecodable).?);
    try testing.expect(!broken(.ready) and !broken(.hidden) and broken(.missing) and broken(.undecodable));
}
