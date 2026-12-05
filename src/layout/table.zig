//! Table column widths (DESIGN §6, M2 task 5e): CSS auto table layout as Blink's LayoutNG computes
//! it for GitHub's tables (no specified widths, no spans, `border-collapse: collapse`). Pure: the
//! caller measures each column's min-/max-content inline size (its cells' widest lines, padding and
//! half borders included) and lays the cells out at the widths this returns.
const std = @import("std");

const assert = std.debug.assert;

/// The table's width as GitHub's CSS resolves it: `<table>` is `display: block; width:
/// max-content; max-width: 100%`, so its box is the grid's max-content width capped by the
/// container, and the anonymous table inside fits its content to that box, never below the grid's
/// min-content width (it then overflows the box, which scrolls). Returns the grid's width (the
/// columns' sum) and the box's.
pub fn widths(sum_min_64: i64, sum_max_64: i64, frame_64: i32, available_64: i32) struct { grid_64: i64, box_64: i32 } {
    assert(sum_min_64 >= 0 and sum_max_64 >= sum_min_64 and frame_64 >= 0);
    const max_content_64 = sum_max_64 + frame_64;
    const box_64: i32 = @intCast(@max(@min(max_content_64, available_64), 0));
    const grid_64 = std.math.clamp(@as(i64, box_64) - frame_64, sum_min_64, sum_max_64);
    return .{ .grid_64 = grid_64, .box_64 = box_64 };
}

/// Blink's `DistributeInlineSizeToComputedInlineSizeAuto` for auto columns: `target_64` (the
/// grid's width) into `widths_64`, one per column, from the columns' min- and max-content sizes.
/// - target ≤ Σmin: every column at its min (the table then overflows).
/// - target ≥ Σmax: every column at its max (exactly: Blink skips the arithmetic, so a column
///   never wraps by a rounding error).
/// - between: each column gets its min plus the excess (target − Σmin) shared in proportion to
///   (max − min), each share truncated to 1/64 px (`LayoutUnit::MulDiv`); the last column that
///   took a share also takes what the truncations left. With Σ(max − min) = 0 (only reachable
///   when target = Σmin) the excess is shared equally.
pub fn distribute(mins_64: []const i32, maxes_64: []const i32, target_64: i64, widths_64: []i32) void {
    assert(mins_64.len == maxes_64.len and widths_64.len == mins_64.len and mins_64.len > 0);
    var sum_min: i64 = 0;
    var sum_max: i64 = 0;
    for (mins_64, maxes_64) |min, max| {
        assert(min >= 0 and max >= min);
        sum_min += min;
        sum_max += max;
    }
    if (target_64 <= sum_min or target_64 >= sum_max) {
        @memcpy(widths_64, if (target_64 >= sum_max) maxes_64 else mins_64);
        return;
    }
    const excess = target_64 - sum_min;
    const increase_total = sum_max - sum_min;
    assert(excess > 0 and excess < increase_total);
    var remaining = excess;
    for (mins_64, maxes_64, widths_64) |min, max, *width| {
        const delta = @divTrunc(excess * (max - min), increase_total);
        remaining -= delta;
        width.* = min + @as(i32, @intCast(delta));
    }
    // Blink adds the remainder to the last column it computed: every column here is auto.
    widths_64[widths_64.len - 1] += @intCast(remaining);
    assert(remaining >= 0 and remaining < @as(i64, @intCast(widths_64.len)));
}

const testing = std.testing;

test "distribute: fits, overflows, shares the excess by max - min" {
    var out: [3]i32 = undefined;
    // Room for everyone's max: exactly the maxes, whatever the slack.
    distribute(&.{ 100, 200, 300 }, &.{ 150, 260, 400 }, 810 * 64, &out);
    try testing.expectEqualSlices(i32, &.{ 150, 260, 400 }, &out);
    // Below Σmin: the mins (the grid overflows its box).
    distribute(&.{ 100, 200, 300 }, &.{ 150, 260, 400 }, 10, &out);
    try testing.expectEqualSlices(i32, &.{ 100, 200, 300 }, &out);
    // Excess 100 shared 50 : 60 : 100 of 210, truncated: 23, 28, 47 → 98, the last takes the 2 left.
    distribute(&.{ 100, 200, 300 }, &.{ 150, 260, 400 }, 700, &out);
    try testing.expectEqualSlices(i32, &.{ 123, 228, 349 }, &out);
    try testing.expectEqual(@as(i64, 700), @as(i64, out[0]) + out[1] + out[2]);
}

test "widths: shrink-wrapped, capped by the container, never below min-content" {
    // Fits: the box is max-content (columns + the outer half borders).
    try testing.expectEqual(@as(i32, 144 * 64), widths(100 * 64, 143 * 64, 64, 810 * 64).box_64);
    // Too wide for max: the box is the container, the grid shares it.
    const between = widths(180 * 64, 1300 * 64, 64, 810 * 64);
    try testing.expectEqual(@as(i32, 810 * 64), between.box_64);
    try testing.expectEqual(@as(i64, 809 * 64), between.grid_64);
    // Too wide for min: the grid overflows the box.
    const over = widths(2030 * 64, 2030 * 64, 64, 810 * 64);
    try testing.expectEqual(@as(i32, 810 * 64), over.box_64);
    try testing.expectEqual(@as(i64, 2030 * 64), over.grid_64);
}
