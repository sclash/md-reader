//! Smooth scrolling (DESIGN §17: 120 ms for C-d/C-u/C-f/C-b/gg/G, ADR-051). Pure: the caller
//! gives the time. A new target mid-animation starts a fresh ease-out leg from where the view is
//! now (continuous position, no lost distance); the caller adds relative moves to `to_64`.
//!
//! Cost: one f64 cubic per frame while active; nothing at all when idle (`active` is false and
//! the window loop blocks again).
const std = @import("std");

const assert = std.debug.assert;

pub const SmoothScroll = struct {
    from_64: i32 = 0,
    to_64: i32 = 0,
    /// When the current leg started. Null: retargeted by a key, not stamped yet; the next
    /// `position` stamps it (key handling has no clock, the frame loop does).
    start_ns: ?u64 = null,
    active: bool = false,

    /// Starts a leg from `current_64` to `to_64`. A zero-length leg ends any animation.
    pub fn retarget(smooth: *SmoothScroll, current_64: i32, to_64: i32) void {
        smooth.from_64 = current_64;
        smooth.to_64 = to_64;
        smooth.start_ns = null;
        smooth.active = current_64 != to_64;
    }

    /// The scroll at `now_ns`, eased out (cubic: fast start, gentle landing). The last call of a
    /// leg returns exactly `to_64` and ends it.
    pub fn position(smooth: *SmoothScroll, now_ns: u64, duration_ns: u64) i32 {
        assert(smooth.active);
        assert(duration_ns > 0);
        const start_ns = smooth.start_ns orelse now_ns;
        smooth.start_ns = start_ns;
        const elapsed_ns = now_ns -| start_ns;
        if (elapsed_ns >= duration_ns) {
            smooth.active = false;
            return smooth.to_64;
        }
        const t = @as(f64, @floatFromInt(elapsed_ns)) / @as(f64, @floatFromInt(duration_ns));
        const remaining = 1 - t;
        const eased = 1 - remaining * remaining * remaining;
        const distance: f64 = @floatFromInt(@as(i64, smooth.to_64) - smooth.from_64);
        const at = @as(f64, @floatFromInt(smooth.from_64)) + @round(distance * eased);
        assert(@min(smooth.from_64, smooth.to_64) <= at and at <= @max(smooth.from_64, smooth.to_64));
        return @intFromFloat(at);
    }

    /// Ends the animation where it is going (an instant move arrived: no distance is lost).
    pub fn finish(smooth: *SmoothScroll) i32 {
        assert(smooth.active);
        smooth.active = false;
        return smooth.to_64;
    }
};

const testing = std.testing;
const ms = std.time.ns_per_ms;

test "a leg starts where it is, lands exactly on the target, and stamps its start on the first frame" {
    var smooth: SmoothScroll = .{};
    smooth.retarget(0, 6400);
    try testing.expect(smooth.active);
    try testing.expectEqual(@as(i32, 0), smooth.position(1000 * ms, 120 * ms)); // Stamped now: t = 0.
    try testing.expectEqual(@as(i32, 6400), smooth.position(1120 * ms, 120 * ms));
    try testing.expect(!smooth.active);
}

test "ease-out: monotonic, and past the halfway distance at a third of the time" {
    var smooth: SmoothScroll = .{};
    smooth.retarget(1000, -5000);
    var last: i32 = smooth.position(0, 120 * ms);
    var at_ms: u64 = 1;
    while (smooth.active) : (at_ms += 1) {
        const now = smooth.position(at_ms * ms, 120 * ms);
        try testing.expect(now <= last); // Going up the page: never back down.
        if (at_ms == 40) try testing.expect(now < 1000 - 3000); // 1 − (2/3)³ = 70 % of 6000.
        last = now;
    }
    try testing.expectEqual(@as(i32, -5000), last);
}

test "retargeting mid-way starts from the current position (continuous), finish jumps to the target" {
    var smooth: SmoothScroll = .{};
    smooth.retarget(0, 1000);
    _ = smooth.position(0, 120 * ms);
    const mid = smooth.position(60 * ms, 120 * ms);
    smooth.retarget(mid, smooth.to_64 + 1000); // A second C-d: the targets add up.
    try testing.expectEqual(mid, smooth.position(60 * ms, 120 * ms));
    try testing.expectEqual(@as(i32, 2000), smooth.finish());
    try testing.expect(!smooth.active);
}

test "a zero-length leg is no animation" {
    var smooth: SmoothScroll = .{};
    smooth.retarget(500, 500);
    try testing.expect(!smooth.active);
}
