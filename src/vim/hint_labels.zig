//! Hint labels (DESIGN §9, §17): Vimium's alphabet hints, the user's choice (M4 task 3).
//!
//! Vimium's `AlphabetHints.hintStrings(n)` grows a breadth-first queue: it starts with "", and
//! while fewer than n strings wait after the queue's head (or only "" exists), pops the head and
//! appends each alphabet character *prepended* to it. The n strings after the head are the
//! labels; they are sorted, then each is reversed. So every label is as short as it can be with
//! none a prefix of another (a popped string became a prefix, and it is no longer a label), most
//! are one key, and sorting before reversing spreads labels that share a first key over the page.
//! 20 targets: `j d k s l a g h r u e i w o q p` and `ff fj fd fk` (the `f` was popped).
//!
//! Here without a queue: after k pops the queue holds 1 + a·k strings (a = alphabet size), so
//! the loop stops at k = max(1, ⌈(n − 1)/(a − 1)⌉), and the string at queue index i ≥ 1 is
//! `alphabet[(i − 1) mod a]` prepended to the string at index (i − 1) / a. Pure, no allocator.
const std = @import("std");
const limits = @import("limits");
const style = @import("style");

const assert = std.debug.assert;

/// DESIGN §17 (user-owned).
pub const alphabet = style.hint.alphabet;

/// The longest label `limits.hint_targets_max` targets need.
pub const label_bytes_max: u8 = labelLength(pops(limits.hint_targets_max) + limits.hint_targets_max - 1);

pub const Label = struct {
    bytes: [label_bytes_max]u8 = undefined,
    len: u8 = 0,

    pub fn slice(label: *const Label) []const u8 {
        return label.bytes[0..label.len];
    }
};

/// Writes the labels of `out.len` targets (at most `limits.hint_targets_max`) into `out`, in the
/// order targets take them (document order: target i gets `out[i]`).
pub fn generate(out: []Label) void {
    assert(out.len <= limits.hint_targets_max);
    const first = pops(@intCast(out.len));
    for (out, first..) |*label, index| {
        // Vimium's string at queue index `index`: its own character, then its parent's string
        // (each character was prepended), so walking up to the root writes it front to back.
        label.* = .{};
        var at: usize = index;
        while (at != 0) : (at = (at - 1) / alphabet.len) {
            label.bytes[label.len] = alphabet[(at - 1) % alphabet.len];
            label.len += 1;
        }
    }
    std.mem.sortUnstable(Label, out, {}, lessThan);
    for (out) |*label| std.mem.reverse(u8, label.bytes[0..label.len]);
}

/// Vimium's queue pops before n labels are available: max(1, ⌈(n − 1)/(a − 1)⌉).
fn pops(count: u32) u32 {
    const per_pop: u32 = alphabet.len - 1;
    if (count <= 1) return 1;
    return @max(1, std.math.divCeil(u32, count - 1, per_pop) catch unreachable); // per_pop > 0.
}

/// The length of the string at queue index `index` (its depth in the tree).
fn labelLength(index: u32) u8 {
    var length: u8 = 0;
    var at = index;
    while (at != 0) : (at = (at - 1) / alphabet.len) length += 1;
    return length;
}

fn lessThan(_: void, a: Label, b: Label) bool {
    return std.mem.lessThan(u8, a.slice(), b.slice());
}

/// The targets a typed prefix leaves: those whose label starts with it.
pub fn matches(label: *const Label, typed: []const u8) bool {
    return std.mem.startsWith(u8, label.slice(), typed);
}

const testing = std.testing;

fn expectLabels(expected: []const []const u8) !void {
    var labels: [limits.hint_targets_max]Label = undefined;
    const out = labels[0..expected.len];
    generate(out);
    for (expected, out) |want, *got| try testing.expectEqualStrings(want, got.slice());
}

test "Vimium's labels: one key while they last, then the first key's subtree" {
    try expectLabels(&.{});
    try expectLabels(&.{"f"}); // One target still takes a key (Vimium pops "" at least once).
    try expectLabels(&.{ "d", "f", "j" });
    // 17 targets: the whole alphabet, sorted.
    try expectLabels(&.{ "a", "d", "e", "f", "g", "h", "i", "j", "k", "l", "o", "p", "q", "r", "s", "u", "w" });
    // 18: "f" is popped; its children "ff" and "fj" (reversed "jf") join.
    try expectLabels(&.{ "a", "d", "e", "ff", "g", "h", "i", "j", "fj", "k", "l", "o", "p", "q", "r", "s", "u", "w" });
    // 20: 16 one-key labels and ff fj fd fk.
    try expectLabels(&.{ "a", "d", "fd", "e", "ff", "g", "h", "i", "j", "fj", "k", "fk", "l", "o", "p", "q", "r", "s", "u", "w" });
}

test "labels are distinct, prefix-free and as short as Vimium's for every count" {
    var labels: [limits.hint_targets_max]Label = undefined;
    var count: u32 = 0;
    while (count <= limits.hint_targets_max) : (count += 1) {
        const out = labels[0..count];
        generate(out);
        var one_key: u32 = 0;
        for (out, 0..) |*a, i| {
            try testing.expect(a.len >= 1 and a.len <= label_bytes_max);
            if (a.len == 1) one_key += 1;
            for (out[i + 1 ..]) |*b| {
                try testing.expect(!matches(a, b.slice()) and !matches(b, a.slice()));
            }
        }
        // After k pops ("" and k − 1 one-key strings), 18 − k one-key labels are left.
        if (count <= 17 * 17) try testing.expectEqual(@min(count, alphabet.len + 1 - pops(count)), one_key);
        if (count > 1 and count <= 17) try testing.expectEqual(count, one_key);
    }
    try testing.expectEqual(@as(u8, 3), label_bytes_max);
}

test "narrowing keeps the labels a prefix starts" {
    var labels: [20]Label = undefined;
    generate(&labels);
    var left: u32 = 0;
    for (&labels) |*label| left += @intFromBool(matches(label, "f"));
    try testing.expectEqual(@as(u32, 4), left);
    left = 0;
    for (&labels) |*label| left += @intFromBool(matches(label, "fd"));
    try testing.expectEqual(@as(u32, 1), left);
}
