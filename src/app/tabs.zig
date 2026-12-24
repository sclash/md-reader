//! Tab pages (DESIGN §9 "Object model", M4 task 5c): a window's list of views and Vim's rules for
//! which tab a command goes to. Pure: no allocator, no SDL; the app runs the commands
//! (`Session.runViewCommand`) and does what a switch means for the rest (modes end, hints close).
//!
//! The active tab's view lives in the window (`FrameState.view`), where every command reads and
//! moves it; the others are parked here. Vim does the same: the current tab page's windows are its
//! globals (`firstwin`, `curwin`), the others' in their `tabpage_T`. So a switch is two copies, and
//! the ≈ 170 places that use the shown view don't go through an index.
//!
//! Vim's rules (`window.c`), each tested below:
//! - `:tabnew` opens the new tab right after the current one;
//! - `gt` goes to the next tab, from the last to the first; `{n}gT` goes back n, wrapping;
//! - `{n}gt` goes to tab n (from 1); past the last, to the last (`goto_tabpage`);
//! - closing the current tab goes to the one on its right, or to the new last one if it was the
//!   last (`alt_tabpage` with the default `'tabclose'`).
const std = @import("std");

const assert = std.debug.assert;

/// `{n}gt`: tab `n` (1-based, ≥ 1) of `len`, as an index; past the last, the last.
pub fn gotoIndex(n: u32, len: u32) u32 {
    assert(n >= 1 and len >= 1);
    return @min(n, len) - 1;
}

/// `gt` (+1) and `{n}gT` (−n) from tab `active` of `len`: steps wrap around the ends.
pub fn stepIndex(active: u32, len: u32, steps: i32) u32 {
    assert(len >= 1 and active < len);
    const moved = @mod(@as(i64, active) + steps, @as(i64, len));
    return @intCast(moved);
}

/// The tab that becomes active when `active` of `len_before` (≥ 2) closes, as an index after the
/// removal: the one on its right (now at `active`), or the new last one.
pub fn afterClose(active: u32, len_before: u32) u32 {
    assert(len_before >= 2 and active < len_before);
    return @min(active, len_before - 2);
}

pub fn Tabs(comptime View: type, comptime capacity: u32) type {
    return struct {
        const Self = @This();

        /// Each tab's view in order. The active one's entry is stale: its live copy is the
        /// caller's `current`, passed to every method that switches.
        views: [capacity]View = undefined,
        len: u32 = 1,
        active: u32 = 0,

        pub const Error = error{TabsFull};

        /// Opens a tab showing `new` right after the active one and makes it active.
        pub fn open(tabs: *Self, current: *View, new: View) Error!void {
            assert(tabs.active < tabs.len);
            if (tabs.len == capacity) return error.TabsFull;
            tabs.views[tabs.active] = current.*;
            const at = tabs.active + 1;
            std.mem.copyBackwards(View, tabs.views[at + 1 .. tabs.len + 1], tabs.views[at..tabs.len]);
            tabs.len += 1;
            tabs.active = at;
            current.* = new;
        }

        /// Makes tab `index` active: `current` is parked and tab `index`'s view takes its place.
        pub fn goto(tabs: *Self, current: *View, index: u32) void {
            assert(index < tabs.len and tabs.active < tabs.len);
            if (index == tabs.active) return;
            tabs.views[tabs.active] = current.*;
            tabs.active = index;
            current.* = tabs.views[index];
        }

        /// Closes the active tab (not the last one: the caller closes the window instead) and
        /// returns its view; the tab that becomes active (`afterClose`) is loaded into `current`.
        pub fn close(tabs: *Self, current: *View) View {
            assert(tabs.len >= 2 and tabs.active < tabs.len);
            const closed = current.*;
            const next = afterClose(tabs.active, tabs.len);
            std.mem.copyForwards(View, tabs.views[tabs.active .. tabs.len - 1], tabs.views[tabs.active + 1 .. tabs.len]);
            tabs.len -= 1;
            tabs.active = next;
            current.* = tabs.views[next];
            return closed;
        }

        /// Removes tab `index` (not the last tab) and returns its view; removing the active tab
        /// behaves like `close` (loading the next active view into `current`).
        pub fn remove(tabs: *Self, current: *View, index: u32) View {
            assert(tabs.len >= 2 and index < tabs.len and tabs.active < tabs.len);
            if (index == tabs.active) return tabs.close(current);
            const removed = tabs.views[index];
            std.mem.copyForwards(View, tabs.views[index .. tabs.len - 1], tabs.views[index + 1 .. tabs.len]);
            tabs.len -= 1;
            if (index < tabs.active) tabs.active -= 1;
            return removed;
        }

        /// The parked views (every tab's but the active one's), in tab order: before and after it.
        pub fn parked(tabs: *Self) [2][]View {
            assert(tabs.active < tabs.len);
            return .{ tabs.views[0..tabs.active], tabs.views[tabs.active + 1 .. tabs.len] };
        }

        pub fn parkedConst(tabs: *const Self) [2][]const View {
            assert(tabs.active < tabs.len);
            return .{ tabs.views[0..tabs.active], tabs.views[tabs.active + 1 .. tabs.len] };
        }

        /// Tab `index`'s view: the live one for the active tab, the parked copy for the others.
        pub fn viewAt(tabs: *const Self, current: *const View, index: u32) *const View {
            assert(index < tabs.len);
            return if (index == tabs.active) current else &tabs.views[index];
        }
    };
}

const testing = std.testing;

test gotoIndex {
    try testing.expectEqual(@as(u32, 0), gotoIndex(1, 3));
    try testing.expectEqual(@as(u32, 2), gotoIndex(3, 3));
    try testing.expectEqual(@as(u32, 2), gotoIndex(9, 3)); // Past the last: the last (Vim).
    try testing.expectEqual(@as(u32, 0), gotoIndex(5, 1));
}

test stepIndex {
    try testing.expectEqual(@as(u32, 1), stepIndex(0, 3, 1)); // gt
    try testing.expectEqual(@as(u32, 0), stepIndex(2, 3, 1)); // gt on the last wraps to the first.
    try testing.expectEqual(@as(u32, 2), stepIndex(0, 3, -1)); // gT on the first wraps to the last.
    try testing.expectEqual(@as(u32, 1), stepIndex(0, 3, -5)); // 5gT: five steps back, wrapping.
    try testing.expectEqual(@as(u32, 0), stepIndex(0, 1, 7)); // One tab: nowhere to go.
}

test afterClose {
    try testing.expectEqual(@as(u32, 1), afterClose(1, 3)); // The right neighbour takes its index.
    try testing.expectEqual(@as(u32, 1), afterClose(2, 3)); // The last: the new last.
    try testing.expectEqual(@as(u32, 0), afterClose(0, 2));
    try testing.expectEqual(@as(u32, 0), afterClose(1, 2));
}

test "Tabs: open inserts after the active tab, goto and close keep each tab's view" {
    var tabs: Tabs(u32, 4) = .{};
    var current: u32 = 10; // Tab 1 shows "10".
    try tabs.open(&current, 20); // [10, 20*]
    try testing.expectEqual(@as(u32, 1), tabs.active);
    tabs.goto(&current, 0); // [10*, 20]
    try tabs.open(&current, 30); // [10, 30*, 20]: right after the current one.
    try testing.expectEqual(@as(u32, 3), tabs.len);
    try testing.expectEqual(@as(u32, 30), current);
    try testing.expectEqual(@as(u32, 10), tabs.viewAt(&current, 0).*);
    try testing.expectEqual(@as(u32, 20), tabs.viewAt(&current, 2).*);
    const parked = tabs.parked();
    try testing.expectEqualSlices(u32, &.{10}, parked[0]);
    try testing.expectEqualSlices(u32, &.{20}, parked[1]);

    current = 31; // The active view moves; parking keeps the move.
    tabs.goto(&current, 2);
    tabs.goto(&current, 1);
    try testing.expectEqual(@as(u32, 31), current);

    try testing.expectEqual(@as(u32, 31), tabs.close(&current)); // [10, 20*]: the right neighbour.
    try testing.expectEqual(@as(u32, 20), current);
    try testing.expectEqual(@as(u32, 1), tabs.active);
    try testing.expectEqual(@as(u32, 20), tabs.close(&current)); // [10*]: the new last.
    try testing.expectEqual(@as(u32, 10), current);
    try testing.expectEqual(@as(u32, 1), tabs.len);
}

test "Tabs: remove drops a parked tab before or after the active one" {
    var tabs: Tabs(u32, 4) = .{};
    var current: u32 = 10;
    try tabs.open(&current, 20); // [10, 20*]
    try tabs.open(&current, 30); // [10, 20, 30*]
    tabs.goto(&current, 1); // [10, 20*, 30]
    try testing.expectEqual(@as(u32, 10), tabs.remove(&current, 0)); // Parked before active.
    try testing.expectEqual(@as(u32, 20), current);
    try testing.expectEqual(@as(u32, 0), tabs.active);
    try testing.expectEqual(@as(u32, 2), tabs.len);
    try testing.expectEqual(@as(u32, 30), tabs.viewAt(&current, 1).*);
    // Removing the active tab behaves like close (here the last one).
    try testing.expectEqual(@as(u32, 20), tabs.remove(&current, 0));
    try testing.expectEqual(@as(u32, 30), current);
    try testing.expectEqual(@as(u32, 1), tabs.len);

    var other: Tabs(u32, 4) = .{};
    var other_current: u32 = 10;
    try other.open(&other_current, 20); // [10, 20*]
    try other.open(&other_current, 30); // [10, 20, 30*]
    other.goto(&other_current, 0); // [10*, 20, 30]
    try testing.expectEqual(@as(u32, 30), other.remove(&other_current, 2)); // Parked after active.
    try testing.expectEqual(@as(u32, 0), other.active);
    try testing.expectEqual(@as(u32, 10), other_current);
    try testing.expectEqual(@as(u32, 2), other.len);
}

test "Tabs: a full window refuses another tab and changes nothing" {
    var tabs: Tabs(u32, 2) = .{};
    var current: u32 = 1;
    try tabs.open(&current, 2);
    try testing.expectError(error.TabsFull, tabs.open(&current, 3));
    try testing.expectEqual(@as(u32, 2), tabs.len);
    try testing.expectEqual(@as(u32, 2), current);
}
