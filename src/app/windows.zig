//! The OS windows' table (DESIGN §9 "Object model", M4 task 5d-2): which of the
//! `limits.windows_max` slots hold an open window, the SDL window each one is, and which was
//! focused last. Pure: no SDL calls, no allocator; the app (`app.zig`'s `Window`) keeps each
//! slot's state, reserved at startup, and creates and destroys the SDL windows.
//!
//! A slot's index is its window's layout lane (ADR-060): a document shown in two windows keeps
//! one layout for each. A freed slot's lane is released in every document before the slot is
//! reused, so a new window never finds an old one's layouts.
//!
//! "Last focused" (§17 `open_routing`: an OPEN goes to the active tab of the last focused window)
//! is the slot with the highest focus serial: a window opened counts as focused (it is mapped
//! in front), as does every SDL focus-gained event.
const std = @import("std");
const limits = @import("limits");

const assert = std.debug.assert;

/// A slot index, which is also the window's layout lane.
pub const Slot = u8;
pub const slots_max = limits.windows_max;
comptime {
    assert(slots_max <= std.math.maxInt(Slot) + 1);
}

pub const Table = struct {
    open: std.StaticBitSet(slots_max) = .empty,
    /// The SDL window ID of each open slot (0: free; SDL IDs start at 1).
    sdl_ids: [slots_max]u32 = @splat(0),
    /// When each open slot last gained focus (0: never); `focus_clock` is the last serial given.
    focus_serials: [slots_max]u64 = @splat(0),
    focus_clock: u64 = 0,

    /// The lowest free slot for the SDL window `sdl_id`, now open and the last focused; null: all
    /// `slots_max` are open (the caller says so: `:win` refused, never silent growth).
    pub fn claim(table: *Table, sdl_id: u32) ?Slot {
        assert(sdl_id != 0);
        assert(table.find(sdl_id) == null);
        var free = table.open;
        free.toggleAll();
        const index = free.findFirstSet() orelse return null;
        const slot: Slot = @intCast(index);
        table.open.set(slot);
        table.sdl_ids[slot] = sdl_id;
        table.noteFocus(slot);
        assert(table.isOpen(slot) and table.lastFocused() == slot);
        return slot;
    }

    /// Frees an open slot (its window was destroyed).
    pub fn release(table: *Table, slot: Slot) void {
        assert(table.isOpen(slot));
        table.open.unset(slot);
        table.sdl_ids[slot] = 0;
        table.focus_serials[slot] = 0;
        assert(!table.isOpen(slot));
    }

    pub fn isOpen(table: *const Table, slot: Slot) bool {
        assert(slot < slots_max);
        return table.open.isSet(slot);
    }

    pub fn count(table: *const Table) u32 {
        return @intCast(table.open.count());
    }

    /// The open slot of SDL window `sdl_id`; null: none (an event that outlived its window).
    pub fn find(table: *const Table, sdl_id: u32) ?Slot {
        assert(sdl_id != 0);
        var open = table.open.iterator(.{});
        while (open.next()) |index| if (table.sdl_ids[index] == sdl_id) return @intCast(index);
        return null;
    }

    pub fn noteFocus(table: *Table, slot: Slot) void {
        assert(table.isOpen(slot));
        table.focus_clock += 1;
        table.focus_serials[slot] = table.focus_clock;
    }

    /// The open slot that gained focus last; null: none is open.
    pub fn lastFocused(table: *const Table) ?Slot {
        var best: ?Slot = null;
        var open = table.open.iterator(.{});
        while (open.next()) |index| {
            if (best == null or table.focus_serials[index] > table.focus_serials[best.?]) best = @intCast(index);
        }
        return best;
    }

    /// The open slots, in slot order.
    pub fn iterator(table: *const Table) std.StaticBitSet(slots_max).Iterator(.{}) {
        return table.open.iterator(.{});
    }
};

const testing = std.testing;

test "claim takes the lowest free slot, and a freed one is reused" {
    var table: Table = .{};
    try testing.expectEqual(@as(?Slot, 0), table.claim(11));
    try testing.expectEqual(@as(?Slot, 1), table.claim(12));
    try testing.expectEqual(@as(?Slot, 2), table.claim(13));
    table.release(1);
    try testing.expectEqual(@as(u32, 2), table.count());
    try testing.expectEqual(@as(?Slot, null), table.find(12));
    try testing.expectEqual(@as(?Slot, 1), table.claim(14));
    try testing.expectEqual(@as(?Slot, 1), table.find(14));
    try testing.expectEqual(@as(?Slot, 2), table.find(13));
}

test "a full table refuses another window" {
    var table: Table = .{};
    for (0..slots_max) |index| try testing.expect(table.claim(@intCast(index + 1)) != null);
    try testing.expectEqual(@as(?Slot, null), table.claim(slots_max + 1));
    try testing.expectEqual(slots_max, table.count());
}

test "the last focused window: a new one, then whichever gained focus" {
    var table: Table = .{};
    try testing.expectEqual(@as(?Slot, null), table.lastFocused());
    const a = table.claim(21).?;
    const b = table.claim(22).?;
    try testing.expectEqual(@as(?Slot, b), table.lastFocused());
    table.noteFocus(a);
    try testing.expectEqual(@as(?Slot, a), table.lastFocused());
    // Closing the focused one hands "last focused" to the one focused before it.
    const c = table.claim(23).?;
    table.noteFocus(b);
    table.release(b);
    try testing.expectEqual(@as(?Slot, c), table.lastFocused());
}
