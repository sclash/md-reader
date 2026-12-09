//! H-scroll mode (DESIGN §9, M4 task 3b, ADR-054): the scroll containers (wide tables and code
//! blocks) a view keeps scrolled sideways, the one h-scroll mode moves, and how both follow a new
//! layout. Control plane: it owns the offsets; drawing and hint targets read `entries()`.
//!
//! - A hint on a wide container focuses it (`focus`); `h`/`l` move it by `step_css_px`, at once
//!   as `j`/`k` do; `0`/`$` go to its start/end with §17's smooth scroll (120 ms ease-out);
//!   Esc leaves (`leave`) and the offset stays, as Chrome keeps a scroller's position.
//! - An entry exists while its offset is not 0 or it is focused (so every entry gets §17's
//!   thumb). At most `limits.hscroll_blocks_max`; past it the oldest unfocused one is shed.
//! - A new version (`carry`) maps each entry to its block in the new layout as scroll anchoring
//!   does (same memo key, nearest repeat; else the block at its source start), then to the same
//!   container in that block; a relayout at another width or scale (`rescale`) keeps the
//!   containers and scales the offsets. Offsets are clamped to the new scroll range; an entry
//!   with nowhere to go is dropped, and a dropped focus ends the mode (the caller says so).
//!
//! Cost: a key is O(1); `carry` is O(entries × log blocks), ≤ 64 × ≈ 12 steps, once per version.
const std = @import("std");
const limits = @import("limits");
const md = @import("md");
const layout = @import("layout");
const SmoothScroll = @import("smooth_scroll.zig").SmoothScroll;
const scroll_anchor = @import("scroll_anchor.zig");

const assert = std.debug.assert;
const ClipScroll = layout.document.ClipScroll;
const Document = layout.Document;

/// `h`/`l`: Chrome's arrow-key step in a focused scroller (≈ 5 monospace characters at 1×).
pub const step_css_px = 40;

pub const HScroll = struct {
    scrolls: [limits.hscroll_blocks_max]ClipScroll = undefined,
    /// Each entry's scroll range (`Clip.scrollMax64`) in the shown layout.
    maxes_64: [limits.hscroll_blocks_max]i32 = undefined,
    /// Entries, oldest first (the shed order).
    len: u32 = 0,
    /// The entry h-scroll mode moves, or null outside the mode.
    focused: ?u32 = null,
    /// `0`/`$` on the focused entry.
    smooth: SmoothScroll = .{},
    /// The layout the entries point into (`DocumentView.layout_serial`, its scale): a layout
    /// that isn't this one needs `carry` or `rescale` first.
    layout_serial: u32 = 0,
    laid_scale: f32 = 0,
    /// `carry`, `rescale` or `reset` dropped the focused entry: the app leaves h-scroll mode,
    /// says so, and clears this.
    focus_lost: bool = false,

    pub fn entries(hscroll: *const HScroll) []const ClipScroll {
        return hscroll.scrolls[0..hscroll.len];
    }

    /// The focused container's index in `Document.clips`, or null.
    pub fn focusedClip(hscroll: *const HScroll) ?u32 {
        const index = hscroll.focused orelse return null;
        return hscroll.scrolls[index].clip;
    }

    pub const Focused = struct {
        /// The oldest entry was dropped to make room (it snapped back to its start).
        shed: ?u32 = null,
    };

    /// Enters h-scroll mode on `clip`, whose scroll range is `max_64` (> 0: only wide containers
    /// are hint targets). Keeps its offset if it was left scrolled.
    pub fn focus(hscroll: *HScroll, clip: u32, max_64: i32) Focused {
        assert(hscroll.focused == null and !hscroll.smooth.active);
        assert(max_64 > 0);
        var result: Focused = .{};
        const index = hscroll.find(clip) orelse blk: {
            if (hscroll.len == limits.hscroll_blocks_max) {
                result.shed = hscroll.scrolls[0].clip;
                hscroll.removeAt(0);
            }
            hscroll.scrolls[hscroll.len] = .{ .clip = clip, .offset_64 = 0 };
            hscroll.len += 1;
            break :blk hscroll.len - 1;
        };
        hscroll.maxes_64[index] = max_64;
        hscroll.scrolls[index].offset_64 = @min(hscroll.scrolls[index].offset_64, max_64);
        hscroll.focused = index;
        hscroll.checkInvariants();
        return result;
    }

    /// Caret mode (ADR-055): scrolls `clip` (its range `max_64`, its box `width_64` wide) by the
    /// least that shows `x0_64..x1_64` (from the container's left edge, unscrolled), plus a
    /// `margin_64` when it must move, as Chrome scrolls a caret into view. Adds the entry (the
    /// oldest one is shed at the limit, as `focus` sheds) or drops one back at its start. Outside
    /// h-scroll mode only. Returns whether the offset changed.
    pub fn reveal(hscroll: *HScroll, clip: u32, x0_64: i32, x1_64: i32, width_64: i32, max_64: i32, margin_64: i32) bool {
        assert(hscroll.focused == null and x0_64 <= x1_64 and margin_64 >= 0);
        const index_found = hscroll.find(clip);
        const offset_64: i32 = if (index_found) |index| hscroll.scrolls[index].offset_64 else 0;
        var to_64 = offset_64;
        if (x0_64 < offset_64) to_64 = x0_64 - margin_64;
        if (x1_64 > to_64 + width_64) to_64 = x1_64 - width_64 + margin_64;
        to_64 = std.math.clamp(to_64, 0, @max(max_64, 0));
        if (to_64 == offset_64) return false;
        if (index_found) |index| {
            if (to_64 == 0) hscroll.removeAt(index) else hscroll.scrolls[index].offset_64 = to_64;
        } else {
            if (hscroll.len == limits.hscroll_blocks_max) hscroll.removeAt(0);
            hscroll.scrolls[hscroll.len] = .{ .clip = clip, .offset_64 = to_64 };
            hscroll.maxes_64[hscroll.len] = max_64;
            hscroll.len += 1;
        }
        hscroll.checkInvariants();
        return true;
    }

    /// Leaves h-scroll mode: an animation lands, and an entry back at its start goes.
    pub fn leave(hscroll: *HScroll) void {
        const index = hscroll.focused orelse return;
        if (hscroll.smooth.active) hscroll.scrolls[index].offset_64 = hscroll.smooth.finish();
        hscroll.focused = null;
        if (hscroll.scrolls[index].offset_64 == 0) hscroll.removeAt(index);
        hscroll.checkInvariants();
    }

    /// `h`/`l`: an instant move by `delta_64`, after an animation lands. Returns whether it moved.
    pub fn stepBy(hscroll: *HScroll, delta_64: i32) bool {
        const index = hscroll.focused orelse return false;
        const entry = &hscroll.scrolls[index];
        const from_64 = if (hscroll.smooth.active) hscroll.smooth.finish() else entry.offset_64;
        const to_64 = std.math.clamp(from_64 +| delta_64, 0, hscroll.maxes_64[index]);
        const moved = to_64 != entry.offset_64;
        entry.offset_64 = to_64;
        return moved;
    }

    /// `0` (start) or `$` (end): animated over `duration_ns` (0: instant). Returns whether it
    /// will move.
    pub const End = enum { start, end };

    pub fn glideTo(hscroll: *HScroll, end: End, duration_ns: u64) bool {
        const index = hscroll.focused orelse return false;
        const entry = &hscroll.scrolls[index];
        const to_64 = switch (end) {
            .start => 0,
            .end => hscroll.maxes_64[index],
        };
        if (duration_ns == 0) {
            if (hscroll.smooth.active) _ = hscroll.smooth.finish();
            const moved = to_64 != entry.offset_64;
            entry.offset_64 = to_64;
            return moved;
        }
        hscroll.smooth.retarget(entry.offset_64, to_64);
        return hscroll.smooth.active;
    }

    /// Advances `0`/`$`'s animation to `now_ns`; returns whether the offset may have moved.
    pub fn tick(hscroll: *HScroll, now_ns: u64, duration_ns: u64) bool {
        if (!hscroll.smooth.active) return false;
        const index = hscroll.focused.?; // Only the focused entry animates; `leave` lands it.
        hscroll.scrolls[index].offset_64 = std.math.clamp(hscroll.smooth.position(now_ns, duration_ns), 0, hscroll.maxes_64[index]);
        return true;
    }

    pub const Carried = struct {
        /// The focused container has no place in the new layout: the mode ended.
        lost_focus: bool = false,
        dropped: u32 = 0,
    };

    /// The entries now point into layout `layout_serial`, laid out at `laid_scale`.
    pub fn synced(hscroll: *HScroll, layout_serial: u32, laid_scale: f32) void {
        assert(layout_serial != 0 and laid_scale > 0);
        hscroll.layout_serial = layout_serial;
        hscroll.laid_scale = laid_scale;
    }

    /// Another document replaced this one (a new file): nothing carries over.
    pub fn reset(hscroll: *HScroll) void {
        if (hscroll.focused != null) hscroll.focus_lost = true;
        if (hscroll.smooth.active) _ = hscroll.smooth.finish();
        hscroll.focused = null;
        hscroll.len = 0;
    }

    /// The same document laid out again at another width or scale (`ratio` = new scale / old):
    /// the containers are the same ones (`Document.clips` indices), their offsets scale with the
    /// content and are clamped to the new ranges. A container now laid out of reach (a document
    /// cut by `layout_height_px_max`) or that fits now is dropped.
    pub fn rescale(hscroll: *HScroll, document: *const Document, ratio: f32) Carried {
        assert(ratio > 0);
        hscroll.land();
        var carried: Carried = .{};
        var kept: u32 = 0;
        for (0..hscroll.len) |index| {
            const entry = hscroll.scrolls[index];
            const offset_64: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(entry.offset_64)) * ratio));
            const max_64 = if (entry.clip < document.counts.clips) document.clips[entry.clip].scrollMax64() else 0;
            hscroll.settle(@intCast(index), &kept, entry.clip, offset_64, max_64, &carried);
        }
        hscroll.len = kept;
        hscroll.checkInvariants();
        return carried;
    }

    /// A new version of the document replaced `old` with `new` (DESIGN §8): each entry follows its
    /// container to the new layout, as scroll anchoring follows the viewport's block.
    pub fn carry(hscroll: *HScroll, old: *const Document, old_doc: *const md.ir.Doc, new: *const Document, new_doc: *const md.ir.Doc) Carried {
        hscroll.land();
        var carried: Carried = .{};
        var kept: u32 = 0;
        for (0..hscroll.len) |index| {
            const entry = hscroll.scrolls[index];
            const clip = containerIn(old, old_doc, new, new_doc, entry.clip);
            const max_64 = if (clip) |c| new.clips[c].scrollMax64() else 0;
            hscroll.settle(@intCast(index), &kept, clip orelse layout.document.Text.no_clip, entry.offset_64, max_64, &carried);
        }
        hscroll.len = kept;
        hscroll.checkInvariants();
        return carried;
    }

    /// Writes entry `index` to slot `kept.*` with its new container, offset and range, or drops
    /// it: no container, nothing to scroll, back at its start while unfocused, or a container an
    /// earlier entry already took (two blocks that became one).
    fn settle(hscroll: *HScroll, index: u32, kept: *u32, clip: u32, offset_64: i32, max_64: i32, carried: *Carried) void {
        assert(kept.* <= index);
        const focused = hscroll.focused != null and hscroll.focused.? == index;
        const taken = for (hscroll.scrolls[0..kept.*]) |earlier| {
            if (earlier.clip == clip) break true;
        } else false;
        const offset_clamped_64 = std.math.clamp(offset_64, 0, @max(max_64, 0));
        if (clip == layout.document.Text.no_clip or max_64 <= 0 or taken or (offset_clamped_64 == 0 and !focused)) {
            carried.dropped += 1;
            if (focused) {
                hscroll.focused = null;
                hscroll.focus_lost = true;
                carried.lost_focus = true;
            }
            return;
        }
        if (focused) hscroll.focused = kept.*;
        hscroll.scrolls[kept.*] = .{ .clip = clip, .offset_64 = offset_clamped_64 };
        hscroll.maxes_64[kept.*] = max_64;
        kept.* += 1;
    }

    fn land(hscroll: *HScroll) void {
        if (!hscroll.smooth.active) return;
        hscroll.scrolls[hscroll.focused.?].offset_64 = hscroll.smooth.finish();
    }

    fn find(hscroll: *const HScroll, clip: u32) ?u32 {
        for (hscroll.entries(), 0..) |entry, index| {
            if (entry.clip == clip) return @intCast(index);
        }
        return null;
    }

    fn removeAt(hscroll: *HScroll, index: u32) void {
        assert(index < hscroll.len);
        assert(hscroll.focused != index);
        std.mem.copyForwards(ClipScroll, hscroll.scrolls[index .. hscroll.len - 1], hscroll.scrolls[index + 1 .. hscroll.len]);
        std.mem.copyForwards(i32, hscroll.maxes_64[index .. hscroll.len - 1], hscroll.maxes_64[index + 1 .. hscroll.len]);
        hscroll.len -= 1;
        if (hscroll.focused) |focused| {
            if (focused > index) hscroll.focused = focused - 1;
        }
    }

    fn checkInvariants(hscroll: *const HScroll) void {
        assert(hscroll.len <= limits.hscroll_blocks_max);
        if (hscroll.focused) |focused| assert(focused < hscroll.len);
        if (hscroll.smooth.active) assert(hscroll.focused != null);
        for (hscroll.entries(), hscroll.maxes_64[0..hscroll.len], 0..) |entry, max_64, index| {
            assert(entry.offset_64 >= 0 and entry.offset_64 <= max_64);
            assert(entry.offset_64 > 0 or (hscroll.focused != null and hscroll.focused.? == index));
        }
    }
};

/// Where container `clip` of `old` is in `new`: its top-level block found as scroll anchoring finds
/// it (`scroll_anchor`: the same memo key, the repeat nearest its old place; else the last block
/// starting at or before its source start), then the container at the same place among that
/// block's own. Null when that block has fewer containers.
fn containerIn(old: *const Document, old_doc: *const md.ir.Doc, new: *const Document, new_doc: *const md.ir.Doc, clip: u32) ?u32 {
    if (new.laid_count == 0 or clip >= old.counts.clips) return null;
    const old_index = laidOfClip(old, clip);
    const old_laid = old.laid[old_index];
    const ordinal = clip - old_laid.from.clips;
    const new_index = new.findLaid(old_laid.key, old_index) orelse
        scroll_anchor.lastStartingBy(new, new_doc, old_doc.blocks.items(.src_start)[old_laid.block]);
    const new_laid = new.laid[new_index];
    const new_clip = new_laid.from.clips + ordinal;
    return if (new_clip < new_laid.to.clips) new_clip else null;
}

/// The top-level block whose containers include `clip` (their ranges are prefix sums).
fn laidOfClip(document: *const Document, clip: u32) u32 {
    var low: u32 = 0;
    var high: u32 = document.laid_count;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (document.laid[middle].to.clips <= clip) low = middle + 1 else high = middle;
    }
    assert(low < document.laid_count);
    assert(document.laid[low].from.clips <= clip and clip < document.laid[low].to.clips);
    return low;
}

const testing = std.testing;
const core = @import("core");
const document_view = @import("document_view.zig");

test "keys: h/l step and clamp, 0/$ glide, Esc keeps a scrolled entry and drops one at its start" {
    var hscroll: HScroll = .{};
    _ = hscroll.focus(7, 100 * 64);
    try testing.expectEqual(@as(?u32, 7), hscroll.focusedClip());
    try testing.expect(!hscroll.stepBy(-40 * 64)); // At the start already.
    try testing.expect(hscroll.stepBy(40 * 64));
    try testing.expect(hscroll.stepBy(80 * 64)); // Clamped to the range.
    try testing.expectEqual(@as(i32, 100 * 64), hscroll.entries()[0].offset_64);
    // `0`, animated: halfway after 60 of 120 ms (ease-out is past halfway), then exactly 0.
    const ms = std.time.ns_per_ms;
    try testing.expect(hscroll.glideTo(.start, 120 * ms));
    try testing.expect(hscroll.tick(1_000 * ms, 120 * ms));
    try testing.expect(hscroll.tick(1_060 * ms, 120 * ms));
    try testing.expect(hscroll.entries()[0].offset_64 < 50 * 64);
    try testing.expect(hscroll.tick(1_200 * ms, 120 * ms));
    try testing.expectEqual(@as(i32, 0), hscroll.entries()[0].offset_64);
    try testing.expect(!hscroll.tick(1_300 * ms, 120 * ms));
    // `$` mid-flight, then `h`: the animation lands first, so `h` steps back from the end.
    _ = hscroll.glideTo(.end, 120 * ms);
    try testing.expect(hscroll.stepBy(-40 * 64));
    try testing.expectEqual(@as(i32, 60 * 64), hscroll.entries()[0].offset_64);
    // Esc: scrolled, so it stays (with its thumb); focused again, it keeps its offset.
    hscroll.leave();
    try testing.expectEqual(@as(u32, 1), hscroll.len);
    try testing.expectEqual(@as(?u32, null), hscroll.focusedClip());
    _ = hscroll.focus(7, 100 * 64);
    try testing.expectEqual(@as(i32, 60 * 64), hscroll.entries()[0].offset_64);
    _ = hscroll.glideTo(.start, 0); // Smooth scrolling off: instant.
    try testing.expectEqual(@as(i32, 0), hscroll.entries()[0].offset_64);
    hscroll.leave();
    try testing.expectEqual(@as(u32, 0), hscroll.len);
}

test "the limit: the oldest unfocused entry is shed, the others keep their order" {
    var hscroll: HScroll = .{};
    for (0..limits.hscroll_blocks_max) |clip| {
        try testing.expectEqual(@as(?u32, null), hscroll.focus(@intCast(clip), 64).shed);
        _ = hscroll.stepBy(64);
        hscroll.leave();
    }
    try testing.expectEqual(limits.hscroll_blocks_max, hscroll.len);
    // Focusing one already there sheds nothing; a new one sheds clip 0.
    try testing.expectEqual(@as(?u32, null), hscroll.focus(5, 64).shed);
    hscroll.leave();
    try testing.expectEqual(@as(?u32, 0), hscroll.focus(1000, 64).shed);
    try testing.expectEqual(@as(u32, 1), hscroll.entries()[0].clip);
    try testing.expectEqual(@as(u32, 1000), hscroll.focusedClip().?);
}

/// "Intro.", a code block with one long line, "Middle.", a wide table, then "End.": two wide
/// containers at 900 px. `code_line` replaces the code's line.
fn wideSource(buffer: []u8, above: []const u8, code_line: []const u8, table: bool) []const u8 {
    const long = &@as([300]u8, @splat('x'));
    var out: std.Io.Writer = .fixed(buffer);
    out.print("{s}Intro.\n\n```\n{s}\n```\n\nMiddle.\n\n", .{ above, code_line }) catch unreachable; // Test buffers fit.
    if (table) out.print("| a | b |\n|---|---|\n| {s} | {s} |\n\n", .{ long, long }) catch unreachable;
    out.writeAll("End.\n") catch unreachable;
    return out.buffered();
}

/// Lays `before` out at 900 px, 1×, then shows `after` and
/// carries the entries over.
fn carryAcross(system: *document_view.TextSystem, hscroll: *HScroll, before: []const u8, after: []const u8) !HScroll.Carried {
    var view: document_view.DocumentView = undefined;
    try view.initFromSource(testing.io, before);
    defer view.deinit();
    _ = try view.ensureLayout(system, 900, 1);
    var arena: core.BoundedArena = try .init(limits.parse_arena_bytes);
    defer arena.deinit();
    try view.back().loadBytes(testing.io, after, &arena);
    _ = try view.showNext(system, 0);
    const old = view.back();
    const new = view.shownConst();
    return hscroll.carry(&old.document, &old.doc, &new.document, &new.doc);
}

test "carry: an edit above keeps both offsets; typing in the code keeps its; a container gone ends the mode" {
    var system: document_view.TextSystem = undefined;
    try system.init();
    defer system.deinit();
    var before_buffer: [4096]u8 = undefined;
    var after_buffer: [4096]u8 = undefined;
    const long_code = &@as([400]u8, @splat('y'));
    const before = wideSource(&before_buffer, "", long_code, true);
    // Clips: 0 the code block, 1 the table (document order). Code scrolled 100 px, the table
    // focused at 50 px.
    var hscroll: HScroll = .{};
    _ = hscroll.focus(0, 1000 * 64);
    _ = hscroll.stepBy(100 * 64);
    hscroll.leave();
    _ = hscroll.focus(1, 1000 * 64);
    _ = hscroll.stepBy(50 * 64);

    // A paragraph inserted above: same blocks (memo keys), same containers, same offsets.
    var carried = try carryAcross(&system, &hscroll, before, wideSource(&after_buffer, "New.\n\n", long_code, true));
    try testing.expectEqual(HScroll.Carried{}, carried);
    try testing.expectEqual(@as(u32, 2), hscroll.len);
    try testing.expectEqual(ClipScroll{ .clip = 0, .offset_64 = 100 * 64 }, hscroll.entries()[0]);
    try testing.expectEqual(ClipScroll{ .clip = 1, .offset_64 = 50 * 64 }, hscroll.entries()[1]);
    try testing.expectEqual(@as(?u32, 1), hscroll.focusedClip());

    // Typing in the code (its key changes): found by its source start, offset kept.
    carried = try carryAcross(&system, &hscroll, before, wideSource(&after_buffer, "", long_code ++ "z", true));
    try testing.expectEqual(HScroll.Carried{}, carried);
    try testing.expectEqual(ClipScroll{ .clip = 0, .offset_64 = 100 * 64 }, hscroll.entries()[0]);

    // The code shortened to fit: dropped. The table deleted: the focus goes, the mode ends.
    carried = try carryAcross(&system, &hscroll, before, wideSource(&after_buffer, "", "short", false));
    try testing.expectEqual(HScroll.Carried{ .lost_focus = true, .dropped = 2 }, carried);
    try testing.expectEqual(@as(u32, 0), hscroll.len);
    try testing.expect(hscroll.focus_lost);
    try testing.expectEqual(@as(?u32, null), hscroll.focusedClip());
}

test "rescale: a zoom scales the offsets; a scale at which the container fits drops it" {
    var system: document_view.TextSystem = undefined;
    try system.init();
    defer system.deinit();
    var buffer: [4096]u8 = undefined;
    var view: document_view.DocumentView = undefined;
    // 80 monospace characters: wide at 900 px and 2× (450 CSS px), they fit at 1×.
    try view.initFromSource(testing.io, wideSource(&buffer, "", &@as([80]u8, @splat('y')), false));
    defer view.deinit();
    _ = try view.ensureLayout(&system, 900, 2);
    const code = view.shownConst().document.clips[0];
    try testing.expect(code.scrollMax64() > 80 * 64);
    var hscroll: HScroll = .{};
    _ = hscroll.focus(0, code.scrollMax64());
    _ = hscroll.stepBy(40 * 64);
    _ = try view.ensureLayout(&system, 900, 4);
    try testing.expectEqual(HScroll.Carried{}, hscroll.rescale(&view.shownConst().document, 2));
    try testing.expectEqual(@as(i32, 80 * 64), hscroll.entries()[0].offset_64);
    _ = try view.ensureLayout(&system, 900, 1);
    try testing.expectEqual(@as(i32, 0), view.shownConst().document.clips[0].scrollMax64());
    try testing.expectEqual(HScroll.Carried{ .lost_focus = true, .dropped = 1 }, hscroll.rescale(&view.shownConst().document, 0.25));
}
