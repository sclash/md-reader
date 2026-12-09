//! OPEN routing (DESIGN §17 `open_routing`, M4 task 5d-2b): where an OPEN or a FOCUS from another
//! process (`mdr file.md`, the Neovim plugin) shows its file. Pure: the app hands in what each
//! open window's tabs show and the focus order, and applies the answer.
//!
//! The policy is Vim's `:drop`: a tab already showing the file is gone to, in whichever window
//! it is; else the active tab of the last focused window shows it (as `vim --remote`). The
//! choices left open by §17, made by Claude (the user may overrule any; each has a test):
//! - Several tabs show it: a window's active tab (on screen) before a parked one (a tab switch),
//!   and among equals the most recently focused window. Within a window, the active tab, then
//!   the others in tab order.
//! - A window still loading the file for its active tab (`pending`) counts as showing it there:
//!   a second OPEN of a slow file doesn't open it again elsewhere.
//! - An OPEN with `new_window` gets a new window even if a tab shows the file (it asked for one),
//!   unless no window is mapped (a daemon's hidden last window is mapped for it instead, or it
//!   would stay hidden for ever) or every slot is taken (routed as without the flag; the app logs
//!   it). A FOCUS never asks for a window.
//! - `raise`: the OPEN asked for focus. A new window is mapped in front anyway.
const std = @import("std");
const windows = @import("windows.zig");
const DocId = @import("scheduler.zig").DocId;

const assert = std.debug.assert;
const Slot = windows.Slot;

/// What one open window shows: each tab's document in tab order (the active tab's included).
pub const WindowTabs = struct {
    docs: []const DocId,
    active: u32,
    /// Opened for its active tab, not loaded yet (`Window.pending_show`).
    pending: ?DocId = null,
    /// False: a daemon's hidden last window.
    mapped: bool = true,
};

pub const Open = struct {
    /// The file's document, null when it isn't in the table yet.
    doc: ?DocId,
    focus: bool,
    new_window: bool = false,
};

pub const Tab = struct { slot: Slot, index: u32 };

pub const Route = struct {
    target: union(enum) {
        /// Show the file in this tab (made active first): one already showing it, or the active
        /// tab of the last focused window.
        tab: Tab,
        /// Open a window for it.
        new_window,
    },
    raise: bool,
};

/// Where the OPEN goes. `tabs[slot]` is read for every open slot of `table` (at least one).
pub fn route(table: *const windows.Table, tabs: *const [windows.slots_max]WindowTabs, open: Open) Route {
    const last = table.lastFocused().?; // An instance always has a window, mapped or hidden.
    if (open.new_window and table.count() < windows.slots_max and anyMapped(table, tabs)) {
        return .{ .target = .new_window, .raise = open.focus };
    }
    const found = if (open.doc) |doc| showing(table, tabs, doc) else null;
    const target = found orelse Tab{ .slot = last, .index = tabs[last].active };
    assert(table.isOpen(target.slot) and target.index < tabs[target.slot].docs.len);
    return .{ .target = .{ .tab = target }, .raise = open.focus };
}

fn anyMapped(table: *const windows.Table, tabs: *const [windows.slots_max]WindowTabs) bool {
    var open = table.iterator();
    while (open.next()) |slot| if (tabs[slot].mapped) return true;
    return false;
}

/// The tab showing `doc` that `:drop` goes to (the order in the header); null: none.
fn showing(table: *const windows.Table, tabs: *const [windows.slots_max]WindowTabs, doc: DocId) ?Tab {
    var best: ?Tab = null;
    var best_rank: u2 = 0; // 2: an active tab, 1: a parked one.
    var open = table.iterator();
    while (open.next()) |index| {
        const slot: Slot = @intCast(index);
        const window = &tabs[slot];
        assert(window.docs.len >= 1 and window.active < window.docs.len);
        const at, const rank: u2 = if (window.docs[window.active] == doc or window.pending == doc)
            .{ window.active, 2 }
        else if (std.mem.indexOfScalar(DocId, window.docs, doc)) |at|
            .{ @as(u32, @intCast(at)), 1 }
        else
            continue;
        const newer = best == null or table.focus_serials[slot] > table.focus_serials[best.?.slot];
        if (rank > best_rank or (rank == best_rank and newer)) {
            best = .{ .slot = slot, .index = at };
            best_rank = rank;
        }
    }
    return best;
}

const testing = std.testing;

/// Windows `0..docs.len` open, the last one claimed the last focused.
fn tableOf(count: usize) windows.Table {
    var table: windows.Table = .{};
    for (0..count) |index| _ = table.claim(@intCast(index + 1));
    return table;
}

fn expectTab(expected: Tab, got: Route) !void {
    try testing.expectEqual(expected, got.target.tab);
}

test "a file no tab shows goes to the active tab of the last focused window" {
    var table = tableOf(2);
    var tabs: [windows.slots_max]WindowTabs = undefined;
    tabs[0] = .{ .docs = &.{ 1, 2 }, .active = 1 };
    tabs[1] = .{ .docs = &.{ 3, 4, 5 }, .active = 2 };
    try expectTab(.{ .slot = 1, .index = 2 }, route(&table, &tabs, .{ .doc = 9, .focus = false }));
    table.noteFocus(0);
    try expectTab(.{ .slot = 0, .index = 1 }, route(&table, &tabs, .{ .doc = null, .focus = false }));
}

test "a file a tab of another window shows goes there (`:drop`), raised only when asked" {
    var table = tableOf(2);
    var tabs: [windows.slots_max]WindowTabs = undefined;
    tabs[0] = .{ .docs = &.{ 1, 2 }, .active = 0 };
    tabs[1] = .{ .docs = &.{3}, .active = 0 };
    const quiet = route(&table, &tabs, .{ .doc = 2, .focus = false }); // nvim's auto-follow.
    try expectTab(.{ .slot = 0, .index = 1 }, quiet);
    try testing.expect(!quiet.raise);
    try testing.expect(route(&table, &tabs, .{ .doc = 2, .focus = true }).raise); // `mdr file.md`
}

test "several tabs show it: an active one first, then the most recently focused window" {
    var table = tableOf(3);
    var tabs: [windows.slots_max]WindowTabs = undefined;
    tabs[0] = .{ .docs = &.{ 7, 1 }, .active = 0 }; // 7 on screen.
    tabs[1] = .{ .docs = &.{ 1, 7 }, .active = 0 }; // 7 parked.
    tabs[2] = .{ .docs = &.{ 7, 2 }, .active = 1 }; // 7 parked, the last focused.
    try expectTab(.{ .slot = 0, .index = 0 }, route(&table, &tabs, .{ .doc = 7, .focus = false }));
    tabs[0].active = 1; // Now parked everywhere: the last focused window's tab.
    try expectTab(.{ .slot = 2, .index = 0 }, route(&table, &tabs, .{ .doc = 7, .focus = false }));
    table.noteFocus(1);
    try expectTab(.{ .slot = 1, .index = 1 }, route(&table, &tabs, .{ .doc = 7, .focus = false }));
}

test "within a window: the active tab, then the first in tab order" {
    var table = tableOf(1);
    var tabs: [windows.slots_max]WindowTabs = undefined;
    tabs[0] = .{ .docs = &.{ 4, 5, 4, 4 }, .active = 2 };
    try expectTab(.{ .slot = 0, .index = 2 }, route(&table, &tabs, .{ .doc = 4, .focus = false }));
    tabs[0].active = 1;
    try expectTab(.{ .slot = 0, .index = 0 }, route(&table, &tabs, .{ .doc = 4, .focus = false }));
}

test "a window still loading the file counts as showing it in its active tab" {
    var table = tableOf(2);
    var tabs: [windows.slots_max]WindowTabs = undefined;
    tabs[0] = .{ .docs = &.{ 1, 2 }, .active = 1, .pending = 6 };
    tabs[1] = .{ .docs = &.{3}, .active = 0 };
    try expectTab(.{ .slot = 0, .index = 1 }, route(&table, &tabs, .{ .doc = 6, .focus = true }));
}

test "new_window: a new window, unless none is mapped or every slot is taken" {
    var table = tableOf(1);
    var tabs: [windows.slots_max]WindowTabs = undefined;
    tabs[0] = .{ .docs = &.{1}, .active = 0 };
    const asked = route(&table, &tabs, .{ .doc = 1, .focus = true, .new_window = true });
    try testing.expectEqual(.new_window, std.meta.activeTag(asked.target));
    try testing.expect(asked.raise);
    // A daemon's hidden last window is mapped for it instead.
    tabs[0].mapped = false;
    try expectTab(.{ .slot = 0, .index = 0 }, route(&table, &tabs, .{ .doc = 1, .focus = true, .new_window = true }));
    // Every slot taken: routed as without the flag.
    var full = tableOf(windows.slots_max);
    var many: [windows.slots_max]WindowTabs = @splat(.{ .docs = &.{1}, .active = 0 });
    many[3] = .{ .docs = &.{ 1, 8 }, .active = 0 };
    try expectTab(.{ .slot = 3, .index = 1 }, route(&full, &many, .{ .doc = 8, .focus = false, .new_window = true }));
}

test "a daemon's hidden last window takes every OPEN" {
    var table = tableOf(1);
    var tabs: [windows.slots_max]WindowTabs = undefined;
    tabs[0] = .{ .docs = &.{ 0, 3 }, .active = 0, .mapped = false };
    try expectTab(.{ .slot = 0, .index = 1 }, route(&table, &tabs, .{ .doc = 3, .focus = true }));
    try expectTab(.{ .slot = 0, .index = 0 }, route(&table, &tabs, .{ .doc = null, .focus = true }));
}
