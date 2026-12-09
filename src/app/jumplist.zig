//! The jumplist (DESIGN §9, M4 task 6a; §17 `jumplist`: Vim's default model, the user's choice):
//! where each jump left from, per view (a tab, as Vim keeps one per window). Pure: no allocator, no
//! layout; the app captures positions against the shown layout and goes where `back`/`forward`
//! say.
//!
//! Vim's rules (`mark.c`: `setpcmark`, `get_jumplist`, `cleanup_jumplist`), each tested below:
//! - a jump appends the position it left from and moves the index past the end;
//! - a full list drops its oldest entry;
//! - `C-o` at the end first appends where the view is (so `C-i` comes back), then steps back;
//! - a step past either end does nothing (Vim beeps);
//! - a jump after `C-o` appends at the end: the entries ahead stay (no `jumpoptions=stack`);
//! - of two equal entries the later one stays (Vim's cleanup; here on every append).
const std = @import("std");

const assert = std.debug.assert;

/// `Entry` must have `fn same(a: Entry, b: Entry) bool`: one position, for the clean-up.
pub fn Jumplist(comptime Entry: type, comptime capacity: u32) type {
    comptime assert(capacity >= 2);
    return struct {
        const Self = @This();

        entries: [capacity]Entry = undefined,
        len: u32 = 0,
        /// The entry `C-o`/`C-i` last went to; `len` when no step was taken since the last jump.
        index: u32 = 0,

        pub fn items(list: *const Self) []const Entry {
            return list.entries[0..list.len];
        }

        /// A jump left from `from`: it is appended (an equal earlier entry goes), and the next
        /// `C-o` starts from the end.
        pub fn push(list: *Self, from: Entry) void {
            list.append(from);
            list.index = list.len;
            list.check();
        }

        /// `C-o` (`steps` < 0) or `C-i` (> 0) from the view at `current`: the entry to go to, or
        /// null when the list has nothing that far (the list is unchanged then, except that `C-o`
        /// at the end has saved `current`, as Vim does).
        pub fn step(list: *Self, current: Entry, steps: i32) ?Entry {
            assert(steps != 0);
            defer list.check();
            if (list.len == 0) return null;
            if (list.index == list.len) {
                if (steps > 0) return null;
                list.append(current);
                list.index = list.len - 1; // Past the entry just saved: `C-o` goes before it.
            }
            const to = @as(i64, list.index) + steps;
            if (to < 0 or to >= list.len) return null;
            list.index = @intCast(to);
            return list.entries[list.index];
        }

        /// Drops every entry `gone` matches (its document left the table, as Vim drops a wiped
        /// buffer's); the index keeps pointing at the same entry, or past the end.
        pub fn forget(list: *Self, context: anytype, comptime gone: fn (@TypeOf(context), Entry) bool) void {
            var kept: u32 = 0;
            var index = list.index;
            for (0..list.len) |at| {
                if (gone(context, list.entries[at])) {
                    if (at < list.index) index -= 1;
                    continue;
                }
                list.entries[kept] = list.entries[at];
                kept += 1;
            }
            list.len = kept;
            list.index = @min(index, kept);
            list.check();
        }

        fn append(list: *Self, entry: Entry) void {
            // Vim's clean-up: the earlier equal entry goes, the new one stays.
            var kept: u32 = 0;
            for (0..list.len) |at| {
                if (Entry.same(list.entries[at], entry)) {
                    if (at < list.index) list.index -= 1;
                    continue;
                }
                list.entries[kept] = list.entries[at];
                kept += 1;
            }
            list.len = kept;
            if (list.len == capacity) {
                std.mem.copyForwards(Entry, list.entries[0 .. capacity - 1], list.entries[1..capacity]);
                list.len -= 1;
                list.index -|= 1;
            }
            list.entries[list.len] = entry;
            list.len += 1;
        }

        fn check(list: *const Self) void {
            assert(list.len <= capacity);
            assert(list.index <= list.len);
        }
    };
}

const testing = std.testing;

const Spot = struct {
    at: u32,

    fn same(a: Spot, b: Spot) bool {
        return a.at == b.at;
    }
};

fn spots(list: anytype) [8]u32 {
    var out: [8]u32 = @splat(0);
    for (list.items(), 0..) |entry, index| out[index] = entry.at;
    return out;
}

test "C-o at the end saves the current position, then C-i comes back to it" {
    var list: Jumplist(Spot, 8) = .{};
    list.push(.{ .at = 10 }); // At 10, `G` went to 90.
    try testing.expectEqual(@as(?Spot, .{ .at = 10 }), list.step(.{ .at = 90 }, -1));
    try testing.expectEqual(@as(u32, 2), list.len);
    try testing.expectEqual(@as(?Spot, .{ .at = 90 }), list.step(.{ .at = 10 }, 1));
    try testing.expectEqual(@as(?Spot, null), list.step(.{ .at = 90 }, 1)); // Past the end.
}

test "a step past either end does nothing; C-i at the end saves nothing" {
    var list: Jumplist(Spot, 8) = .{};
    try testing.expectEqual(@as(?Spot, null), list.step(.{ .at = 1 }, -1)); // Empty.
    list.push(.{ .at = 1 });
    try testing.expectEqual(@as(?Spot, null), list.step(.{ .at = 5 }, 1));
    try testing.expectEqual(@as(u32, 1), list.len);
    try testing.expectEqual(@as(?Spot, null), list.step(.{ .at = 5 }, -3)); // Saved 5, but not that far.
    try testing.expectEqual(@as(u32, 2), list.len);
    try testing.expectEqual(@as(?Spot, .{ .at = 1 }), list.step(.{ .at = 5 }, -1));
}

test "a count steps several entries" {
    var list: Jumplist(Spot, 8) = .{};
    for ([_]u32{ 1, 2, 3 }) |at| list.push(.{ .at = at });
    try testing.expectEqual(@as(?Spot, .{ .at = 1 }), list.step(.{ .at = 4 }, -3));
    try testing.expectEqual(@as(?Spot, .{ .at = 3 }), list.step(.{ .at = 1 }, 2));
}

test "a jump after C-o appends at the end and keeps the entries ahead (Vim, not a stack)" {
    var list: Jumplist(Spot, 8) = .{};
    for ([_]u32{ 1, 2, 3 }) |at| list.push(.{ .at = at });
    _ = list.step(.{ .at = 4 }, -2); // [1 2 3 4], at 2.
    list.push(.{ .at = 2 }); // A jump from 2: the earlier 2 goes, 2 is appended.
    try testing.expectEqual([8]u32{ 1, 3, 4, 2, 0, 0, 0, 0 }, spots(&list));
    try testing.expectEqual(list.len, list.index);
    try testing.expectEqual(@as(?Spot, .{ .at = 2 }), list.step(.{ .at = 7 }, -1));
}

test "an equal earlier entry goes, the later stays" {
    var list: Jumplist(Spot, 8) = .{};
    for ([_]u32{ 1, 2, 1 }) |at| list.push(.{ .at = at });
    try testing.expectEqual([8]u32{ 2, 1, 0, 0, 0, 0, 0, 0 }, spots(&list));
}

test "a full list drops its oldest entry" {
    var list: Jumplist(Spot, 3) = .{};
    for ([_]u32{ 1, 2, 3, 4 }) |at| list.push(.{ .at = at });
    try testing.expectEqual(@as(u32, 3), list.len);
    try testing.expectEqual(@as(u32, 2), list.items()[0].at);
    // C-o at the end of a full list: the oldest goes for the saved position.
    try testing.expectEqual(@as(?Spot, .{ .at = 4 }), list.step(.{ .at = 9 }, -1));
    try testing.expectEqual(@as(u32, 3), list.items()[0].at);
}

test "forget drops matching entries and keeps the index on its entry" {
    var list: Jumplist(Spot, 8) = .{};
    for ([_]u32{ 10, 21, 30, 41 }) |at| list.push(.{ .at = at });
    _ = list.step(.{ .at = 50 }, -2); // At 30 (index 2).
    const odd = struct {
        fn gone(_: void, spot: Spot) bool {
            return spot.at % 2 == 1;
        }
    }.gone;
    list.forget({}, odd);
    try testing.expectEqual([8]u32{ 10, 30, 50, 0, 0, 0, 0, 0 }, spots(&list));
    try testing.expectEqual(@as(u32, 1), list.index);
    try testing.expectEqual(@as(?Spot, .{ .at = 10 }), list.step(.{ .at = 30 }, -1));
}
