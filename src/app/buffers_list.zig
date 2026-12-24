//! `:ls`'s interactive buffer list overlay (ADR-097; the user's choice: navigate it like `gO`).
//! Control plane: a snapshot of the buffer table copied once at open, the typed filter, the
//! filtered rows and the selection. The app opens it against the table's version, closes it when
//! the table changes, and switches to the chosen buffer on Enter.
//!
//! Nothing allocates: every array is a `limits`-sized field of `BuffersList`; the row names come
//! from `status.displayName`.
const std = @import("std");
const limits = @import("limits");
const outline = @import("outline.zig");
const status = @import("status.zig");
const scheduler = @import("scheduler.zig");

const assert = std.debug.assert;
const DocId = scheduler.DocId;

pub const name_bytes_max = status.name_bytes_max;
comptime {
    assert(name_bytes_max <= std.math.maxInt(u8));
}

/// One buffer's snapshot facts, as the app builds them from the table and windows.
pub const Entry = struct {
    doc: DocId,
    number: u32,
    current: bool,
    visible: bool,
    alternate: bool,
    line: u32,
    name: [name_bytes_max]u8 = undefined,
    name_len: u8 = 0,

    pub fn nameText(entry: *const Entry) []const u8 {
        assert(entry.name_len <= name_bytes_max);
        return entry.name[0..entry.name_len];
    }
};

pub const BuffersList = struct {
    entries: [limits.docs_max]Entry = undefined,
    count: u32 = 0,
    /// Indices into `entries` whose "number name" matches the filter (in number order).
    matches: [limits.docs_max]u16 = undefined,
    match_count: u32 = 0,
    selected: u32 = 0,
    filter: [limits.command_line_bytes_max]u8 = undefined,
    filter_len: u32 = 0,
    /// `docs.Buffers.version` the snapshot came from; 0: closed.
    version: u32 = 0,
    is_open: bool = false,

    pub fn isOpen(list: *const BuffersList) bool {
        return list.is_open;
    }

    pub fn filterText(list: *const BuffersList) []const u8 {
        assert(list.filter_len <= list.filter.len);
        return list.filter[0..list.filter_len];
    }

    /// Copies the buffer table snapshot `entries` and opens the overlay on `version`, selecting
    /// the first row with an empty filter.
    pub fn openOn(list: *BuffersList, entries: []const Entry, version: u32) void {
        assert(entries.len >= 1 and entries.len <= limits.docs_max);
        @memcpy(list.entries[0..entries.len], entries);
        list.count = @intCast(entries.len);
        list.filter_len = 0;
        list.version = version;
        list.is_open = true;
        list.refilter();
    }

    pub fn close(list: *BuffersList) void {
        list.is_open = false;
        list.count = 0;
        list.match_count = 0;
        list.selected = 0;
        list.filter_len = 0;
        list.version = 0;
    }

    /// True when the buffer table's version moved past the snapshot: the overlay is stale.
    pub fn tableChanged(list: *const BuffersList, version: u32) bool {
        return list.version != version;
    }

    /// Appends one typed character to the filter, then filters again. Returns false when the
    /// filter is full (the key was dropped).
    pub fn feedChar(list: *BuffersList, char: u21) bool {
        assert(list.is_open);
        var encoded: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(char, &encoded) catch return false;
        if (list.filter_len + len > list.filter.len) return false;
        @memcpy(list.filter[list.filter_len..][0..len], encoded[0..len]);
        list.filter_len += len;
        list.refilter();
        return true;
    }

    /// Backspace: drops the last character (on a UTF-8 boundary).
    pub fn backspace(list: *BuffersList) void {
        assert(list.is_open);
        if (list.filter_len == 0) return;
        var start = list.filter_len - 1;
        while (start > 0 and list.filter[start] & 0xc0 == 0x80) start -= 1;
        list.filter_len = start;
        list.refilter();
    }

    /// `C-n`/`C-j` (+1) and `C-p`/`C-k` (−1): clamps at either end, as the outline does.
    pub fn step(list: *BuffersList, steps: i32) void {
        assert(list.is_open);
        if (list.match_count == 0) return;
        const last: i64 = @intCast(list.match_count - 1);
        list.selected = @intCast(std.math.clamp(@as(i64, list.selected) + steps, 0, last));
    }

    /// Enter: the selected buffer's document, or null with no match.
    pub fn chosen(list: *const BuffersList) ?DocId {
        assert(list.is_open);
        if (list.match_count == 0) return null;
        assert(list.selected < list.match_count);
        return list.entries[list.matches[list.selected]].doc;
    }

    /// The row the selection is on in the composed rows: row 0 is the `:ls` header.
    pub fn selectedRow(list: *const BuffersList) ?u32 {
        if (!list.isOpen() or list.match_count == 0) return null;
        assert(list.selected < list.match_count);
        return list.selected + 1;
    }

    /// Composes the rows for the listing renderer (`:ls`'s look: one row per line).
    pub fn compose(list: *const BuffersList, out: *std.Io.Writer) std.Io.Writer.Error!void {
        assert(list.is_open);
        try out.writeAll(":ls");
        if (list.match_count == 0) return out.writeAll("\n  (no matching buffers)");
        var rows: [limits.docs_max]status.ListingEntry = undefined;
        for (list.matches[0..list.match_count], 0..) |index, slot| {
            const entry = &list.entries[index];
            rows[slot] = .{
                .number = entry.number,
                .current = entry.current,
                .visible = entry.visible,
                .alternate = entry.alternate,
                .path = entry.nameText(),
                .line = entry.line,
            };
        }
        try status.composeListingRows(out, rows[0..list.match_count]);
    }

    fn refilter(list: *BuffersList) void {
        list.match_count = 0;
        list.selected = 0;
        const filter = list.filterText();
        for (list.entries[0..list.count], 0..) |*entry, index| {
            var label_buffer: [16 + name_bytes_max]u8 = undefined;
            const label = std.fmt.bufPrint(&label_buffer, "{d} {s}", .{ entry.number, entry.nameText() }) catch unreachable;
            if (!outline.matches(filter, label)) continue;
            list.matches[list.match_count] = @intCast(index);
            list.match_count += 1;
        }
        assert(list.match_count <= list.count);
    }
};

const testing = std.testing;

fn testEntry(doc: DocId, number: u32, name: []const u8, line: u32) Entry {
    var entry: Entry = .{ .doc = doc, .number = number, .current = false, .visible = true, .alternate = false, .line = line };
    @memcpy(entry.name[0..name.len], name);
    entry.name_len = @intCast(name.len);
    return entry;
}

test "open, fuzzy filter by number and name, step clamps, choose returns the doc" {
    var list: BuffersList = .{};
    const entries = [_]Entry{
        testEntry(4, 1, "~/README.md", 1),
        testEntry(9, 2, "~/docs/DESIGN.md", 737),
        testEntry(2, 3, "~/notes.md", 12),
    };
    try testing.expect(!list.isOpen());
    list.openOn(&entries, 7);
    try testing.expect(list.isOpen());
    try testing.expectEqual(@as(u32, 3), list.match_count);
    try testing.expectEqualStrings("", list.filterText());
    try testing.expectEqual(@as(?DocId, 4), list.chosen());
    try testing.expectEqual(@as(?u32, 1), list.selectedRow());

    // `s` is a subsequence of "2 ~/docs/DESIGN.md" and "3 ~/notes.md" (not "1 ~/README.md").
    try testing.expect(list.feedChar('s'));
    try testing.expectEqualStrings("s", list.filterText());
    try testing.expectEqual(@as(u32, 2), list.match_count);
    try testing.expectEqual(@as(?DocId, 9), list.chosen());
    list.step(9);
    try testing.expectEqual(@as(?DocId, 2), list.chosen());
    try testing.expectEqual(@as(?u32, 2), list.selectedRow());

    list.backspace();
    try testing.expectEqual(@as(u32, 3), list.match_count);
    try testing.expectEqual(@as(?DocId, 4), list.chosen()); // A new filter selects the first match.

    // The number is part of what the filter matches.
    try testing.expect(list.feedChar('2'));
    try testing.expectEqual(@as(u32, 1), list.match_count);
    try testing.expectEqual(@as(?DocId, 9), list.chosen());
    list.step(-9);
    try testing.expectEqual(@as(?DocId, 9), list.chosen());

    list.backspace();
    try testing.expect(list.feedChar('z'));
    try testing.expectEqual(@as(u32, 0), list.match_count);
    try testing.expectEqual(@as(?DocId, null), list.chosen());
    try testing.expectEqual(@as(?u32, null), list.selectedRow());
    list.step(1); // No matches: stepping is a no-op.
    try testing.expectEqual(@as(?DocId, null), list.chosen());
    list.backspace();
    try testing.expectEqual(@as(u32, 3), list.match_count);

    list.close();
    try testing.expect(!list.isOpen());
    try testing.expectEqual(@as(?u32, null), list.selectedRow());
}

test "compose writes the header, columns and the no-match row" {
    const entries = [_]Entry{
        testEntry(4, 1, "~/README.md", 1),
        testEntry(9, 2, "~/docs/DESIGN.md", 737),
        testEntry(2, 3, "~/notes.md", 12),
    };
    var current = entries[0];
    current.current = true;
    var hidden = entries[1];
    hidden.visible = false;
    hidden.alternate = true;
    const table = [3]Entry{ current, hidden, entries[2] };
    const raw = [3]status.ListingEntry{
        .{ .number = 1, .current = true, .visible = true, .alternate = false, .path = "/home/u/README.md", .line = 1 },
        .{ .number = 2, .current = false, .visible = false, .alternate = true, .path = "/home/u/docs/DESIGN.md", .line = 737 },
        .{ .number = 3, .current = false, .visible = true, .alternate = false, .path = "/home/u/notes.md", .line = 12 },
    };
    var list: BuffersList = .{};
    list.openOn(&table, 1);
    var buffer: [8 * 1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try list.compose(&out);
    var expected_buffer: [8 * 1024]u8 = undefined;
    var expected: std.Io.Writer = .fixed(&expected_buffer);
    try status.composeListing(&expected, &raw, "/home/u");
    try testing.expectEqualStrings(expected.buffered(), out.buffered());
    try testing.expect(std.mem.startsWith(u8, out.buffered(), ":ls\n  1 %a   \"~/README.md\""));
    try testing.expect(std.mem.indexOf(u8, out.buffered(), "2 #h   \"~/docs/DESIGN.md\"") != null);

    // Filtered: only matching rows, still under the header.
    _ = list.feedChar('s');
    var filtered_buffer: [8 * 1024]u8 = undefined;
    var filtered: std.Io.Writer = .fixed(&filtered_buffer);
    try list.compose(&filtered);
    try testing.expect(std.mem.startsWith(u8, filtered.buffered(), ":ls\n"));
    try testing.expect(std.mem.indexOf(u8, filtered.buffered(), "README.md") == null);
    try testing.expect(std.mem.indexOf(u8, filtered.buffered(), "~/docs/DESIGN.md") != null);
    try testing.expect(std.mem.indexOf(u8, filtered.buffered(), "~/notes.md") != null);

    // No match: the explicit row instead of an empty list.
    _ = list.feedChar('z');
    var none_buffer: [128]u8 = undefined;
    var none: std.Io.Writer = .fixed(&none_buffer);
    try list.compose(&none);
    try testing.expectEqualStrings(":ls\n  (no matching buffers)", none.buffered());
}

test "a version mismatch marks the snapshot stale" {
    var list: BuffersList = .{};
    const entries = [_]Entry{testEntry(0, 1, "~/README.md", 1)};
    list.openOn(&entries, 7);
    try testing.expect(!list.tableChanged(7));
    try testing.expect(list.tableChanged(8));
}
