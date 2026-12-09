//! The tab bar's labels (DESIGN §9, §17 `tab_label`, M4 task 5c) and its row, shaped only when they
//! change. Control plane: what each tab says; `layout/tab_bar.zig` places it.
//!
//! A label is "{n} {file name}": n is the tab's number, what `{n}gt` takes; the name is the
//! document's file name (the daemon's empty document: Vim's `[No Name]`), and a deleted file adds
//! " [deleted]" as the status line does. Control characters become `?` (a label is one line) and a
//! name past 255 bytes is cut (Linux's NAME_MAX: only a path we didn't get from the file system).
//!
//! Hot path: composing runs once a frame with the tab bar shown (≤ 64 labels of a few dozen
//! bytes, ≈ 1 µs); shaping only when the hash of the labels, the active tab, the width and the
//! scale changed. Nothing allocates after `init`.
const std = @import("std");
const limits = @import("limits");
const text = @import("text");
const layout = @import("layout");

const assert = std.debug.assert;
const lines = text.lines;
const log = std.log.scoped(.tab_bar);

/// What a tab's label says about its document.
pub const Label = struct {
    /// Absolute; empty for the daemon's empty document.
    path: []const u8,
    gone: bool = false,
};

const name_bytes_max = 255;
const no_name = "[No Name]";
const deleted = " [deleted]";

comptime {
    // "{n} " for n ≤ 64, the name, the flag: a label always fits the layout's bound.
    assert(3 + name_bytes_max + deleted.len <= layout.tab_bar.label_bytes_max);
}

/// Writes tab `number`'s label into `out` (≥ `layout.tab_bar.label_bytes_max` bytes).
pub fn composeLabel(out: []u8, number: u32, label: Label) []const u8 {
    assert(number >= 1 and number <= limits.tabs_per_window_max);
    assert(out.len >= layout.tab_bar.label_bytes_max);
    var writer: std.Io.Writer = .fixed(out);
    writer.print("{d} ", .{number}) catch unreachable; // Sized for it (comptime above).
    const base = std.fs.path.basenamePosix(label.path);
    var cut = @min(base.len, name_bytes_max);
    while (cut < base.len and cut > 0 and base[cut] & 0xc0 == 0x80) cut -= 1; // Not inside a character.
    const name = if (base.len == 0) no_name else base[0..cut];
    const start = writer.end;
    writer.writeAll(name) catch unreachable;
    for (writer.buffered()[start..]) |*byte| {
        if (byte.* < 0x20 or byte.* == 0x7f) byte.* = '?';
    }
    if (label.gone) writer.writeAll(deleted) catch unreachable;
    return writer.buffered();
}

pub const Bar = struct {
    buffers: lines.Buffers,
    text: [layout.tab_bar.text_bytes_max]u8 = undefined,
    ends: [limits.tabs_per_window_max]u32 = undefined,
    laid: ?layout.tab_bar.TabBar = null,
    /// What `laid` was shaped from (`hashOf`).
    key: u64 = 0,
    /// The last shaping failed for this key: logged once, not retried every frame.
    failed_key: ?u64 = null,

    /// Startup: the shaping buffers for 64 labels (≈ 18 KiB of text).
    pub fn init(bar: *Bar, gpa: std.mem.Allocator) error{OutOfMemory}!void {
        bar.* = .{ .buffers = try .init(gpa, layout.tab_bar.text_bytes_max, 2 * layout.tab_bar.text_bytes_max) };
    }

    pub fn deinit(bar: *Bar, gpa: std.mem.Allocator) void {
        bar.buffers.deinit(gpa);
        bar.* = undefined;
    }

    /// The row for these labels (one per tab, in order, ≥ 2) with tab `active` active, shaped again
    /// only if something changed. Null: its shaping failed (logged once per content).
    pub fn update(bar: *Bar, pipeline: lines.Pipeline, labels: []const Label, active: u32, width_px: u32, scale: f32) ?*const layout.tab_bar.TabBar {
        assert(labels.len >= 2 and labels.len <= limits.tabs_per_window_max and active < labels.len);
        assert(width_px > 0 and scale > 0);
        var len: usize = 0;
        for (labels, 0..) |label, index| {
            len += composeLabel(bar.text[len..], @intCast(index + 1), label).len;
            bar.ends[index] = @intCast(len);
        }
        const input: layout.tab_bar.Input = .{ .text = bar.text[0..len], .ends = bar.ends[0..labels.len], .active = active };
        const key = hashOf(input, width_px, scale);
        if (bar.laid != null and bar.key == key) return &bar.laid.?;
        if (bar.failed_key == key) return null;
        bar.laid = layout.tab_bar.layoutTabBar(pipeline, &bar.buffers, input, width_px, scale) catch |err| {
            log.err("the tab bar couldn't be shaped ({t}): not drawn", .{err});
            bar.laid = null;
            bar.failed_key = key;
            return null;
        };
        bar.key = key;
        bar.failed_key = null;
        return &bar.laid.?;
    }

    fn hashOf(input: layout.tab_bar.Input, width_px: u32, scale: f32) u64 {
        var hasher: std.hash.Wyhash = .init(0);
        hasher.update(input.text);
        hasher.update(std.mem.sliceAsBytes(input.ends));
        hasher.update(std.mem.asBytes(&input.active));
        hasher.update(std.mem.asBytes(&width_px));
        hasher.update(std.mem.asBytes(&scale));
        return hasher.final();
    }
};

const testing = std.testing;

test composeLabel {
    var out: [layout.tab_bar.label_bytes_max]u8 = undefined;
    try testing.expectEqualStrings("2 DESIGN.md", composeLabel(&out, 2, .{ .path = "/p/docs/DESIGN.md" }));
    try testing.expectEqualStrings("12 notes.md [deleted]", composeLabel(&out, 12, .{ .path = "/n/notes.md", .gone = true }));
    try testing.expectEqualStrings("1 [No Name]", composeLabel(&out, 1, .{ .path = "" })); // The daemon's empty document.
    try testing.expectEqualStrings("3 a?b.md", composeLabel(&out, 3, .{ .path = "/p/a\nb.md" })); // One line.
    const long: [400]u8 = @splat('n');
    const cut = composeLabel(&out, 64, .{ .path = &long, .gone = true });
    try testing.expectEqual(@as(usize, 3 + name_bytes_max + deleted.len), cut.len);
    var wide: [300]u8 = undefined; // "é" × 150: a 2-byte character across byte 255, cut before it.
    for (0..150) |index| wide[2 * index ..][0..2].* = "é".*;
    try testing.expectEqual(@as(usize, 2 + 254), composeLabel(&out, 1, .{ .path = &wide }).len);
}
