//! When to prefetch the glyphs around the viewport, and in which order (M3 task 7b-2, DESIGN §7
//! "Glyph upload"). Pure control-plane state: the window loop asks after each presented frame,
//! and runs the passes (`DocumentView.prefetch`) only when told to.
//!
//! A pass walks the half screen above or below the viewport as if drawing it, queueing what isn't
//! cached or pending for the workers (ADR-048): p50 0.12–0.17 ms, max 0.35 ms at 4K (`zig build
//! bench`), once per quarter screen scrolled, not every frame. The workers take prefetch
//! jobs after the frames' own misses, and a prefetch leaves jobs free for them (`workers.zig`).
const std = @import("std");

const assert = std.debug.assert;

pub const Band = @import("document_view.zig").DocumentView.Band;

/// The passes to run, in order: nearest the reader's next screen first.
pub const Order = []const Band;

pub const Prefetch = struct {
    /// The viewport's top (1/64 px) at the last prefetch.
    center_64: i32 = 0,
    /// `DocumentView.layout_serial` at the last prefetch; 0 before the first (serials start at 1).
    layout_serial: u32 = 0,

    pub const Frame = struct {
        /// The viewport's top, 1/64 px.
        scroll_64: i32,
        view_height_64: i32,
        /// The shown layout's serial (≥ 1).
        layout_serial: u32,
        /// The frame left glyphs out (deferred here, or waiting on the workers).
        incomplete: bool,
    };

    /// Whether to prefetch after `frame` was presented, and in which order. Rules (each has a test):
    /// 1. Not while the frame shown is incomplete: its own glyphs come first (the workers and the
    ///    raster jobs are shared), and the frame that completes it asks again.
    /// 2. A layout not prefetched for (a new version, width or scale; the first frame): prefetch
    ///    both sides, below first (reading goes down).
    /// 3. The viewport moved a quarter screen or more since the last prefetch: prefetch, the side
    ///    it moved towards first. A prefetch sends at most 48 jobs (1 536 glyphs), less than a
    ///    screen of new CJK at 4K (2 055 at 2×, 4 110 at 1×): with half a screen, a 60 Hz read left
    ///    frames late at each half-screen mark (measured). Only that side: the screen behind was
    ///    just shown, and where a page can't hold three screens (distinct CJK at 2×) prefetching it
    ///    again evicted the side ahead in turn (3.4× the evictions, measured).
    pub fn wanted(prefetch: *const Prefetch, frame: Frame) ?Order {
        assert(frame.layout_serial != 0 and frame.view_height_64 > 0);
        if (frame.incomplete) return null;
        if (frame.layout_serial != prefetch.layout_serial) return &.{ .below, .above };
        const moved_64 = @as(i64, frame.scroll_64) - prefetch.center_64;
        if (@abs(moved_64) * 4 < frame.view_height_64) return null;
        return if (moved_64 > 0) &.{.below} else &.{.above};
    }

    /// The passes for `frame` ran: the next prefetch is measured from here.
    pub fn ran(prefetch: *Prefetch, frame: Frame) void {
        prefetch.center_64 = frame.scroll_64;
        prefetch.layout_serial = frame.layout_serial;
    }
};

const testing = std.testing;
const screen_64 = 1000 * 64;

fn at(scroll_px: i32, serial: u32) Prefetch.Frame {
    return .{ .scroll_64 = scroll_px * 64, .view_height_64 = screen_64, .layout_serial = serial, .incomplete = false };
}

test "prefetch rule 1: never while the shown frame is incomplete" {
    const prefetch: Prefetch = .{};
    var frame = at(0, 1);
    frame.incomplete = true;
    try testing.expectEqual(@as(?Order, null), prefetch.wanted(frame));
    frame.incomplete = false;
    try testing.expect(prefetch.wanted(frame) != null);
}

test "prefetch rule 2: a layout not prefetched for, below first" {
    var prefetch: Prefetch = .{};
    try testing.expectEqualSlices(Band, &.{ .below, .above }, prefetch.wanted(at(0, 1)).?); // The first frame.
    prefetch.ran(at(0, 1));
    try testing.expectEqual(@as(?Order, null), prefetch.wanted(at(0, 1)));
    // A new version (or width, or scale) where the reader is: again, though nothing moved.
    try testing.expectEqualSlices(Band, &.{ .below, .above }, prefetch.wanted(at(0, 2)).?);
}

test "prefetch rule 3: a quarter screen moved, only the side it moved to" {
    var prefetch: Prefetch = .{};
    prefetch.ran(at(5000, 1));
    try testing.expectEqual(@as(?Order, null), prefetch.wanted(at(5249, 1)));
    try testing.expectEqual(@as(?Order, null), prefetch.wanted(at(4751, 1)));
    try testing.expectEqualSlices(Band, &.{.below}, prefetch.wanted(at(5250, 1)).?);
    try testing.expectEqualSlices(Band, &.{.above}, prefetch.wanted(at(4750, 1)).?);
    // A jump far away (`G`, `gg`): the same rule.
    try testing.expectEqualSlices(Band, &.{.above}, prefetch.wanted(at(0, 1)).?);
}
