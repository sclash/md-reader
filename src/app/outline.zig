//! `gO`'s outline overlay (DESIGN §9, M4 task 7; the user's choices: Vim message rows, fuzzy
//! filtering with `C-n`/`C-p`). Control plane: the headings of the shown document copied once,
//! the typed filter, the filtered rows and the selection. The app opens it against the shown
//! generation (`Session.openOutline`), lands Enter on the selected heading, and closes it when
//! the layout changes (its positions belong to the layout it opened on).
//!
//! Nothing allocates: every array is a `limits`-sized field of `Outline`, reserved with its
//! `Window`. A document with more headings than `limits.outline_entries_max` shows the first
//! ones and says so (`complete`), never growing.
const std = @import("std");
const limits = @import("limits");
const md = @import("md");

const assert = std.debug.assert;
const ir = md.ir;

pub const Entry = struct {
    /// The heading's top-level IR block: where Enter lands.
    block: u32,
    level: u8,
    /// Its first source line, 1-based (Vim's `:marks`-like numbering).
    line: u32,
    text: [limits.outline_text_bytes_max]u8 = undefined,
    text_len: u8 = 0,

    pub fn textOf(entry: *const Entry) []const u8 {
        return entry.text[0..entry.text_len];
    }
};

pub const Outline = struct {
    entries: [limits.outline_entries_max]Entry = undefined,
    count: u32 = 0,
    /// False: the document had more headings than `limits.outline_entries_max`.
    complete: bool = true,
    /// Indices into `entries` whose text matches the filter (in document order).
    matches: [limits.outline_entries_max]u16 = undefined,
    match_count: u32 = 0,
    selected: u32 = 0,
    filter: [limits.command_line_bytes_max]u8 = undefined,
    filter_len: u32 = 0,
    /// The document it was opened on and that layout's serial; 0: closed.
    doc: @import("scheduler.zig").DocId = 0,
    layout_serial: u32 = 0,

    comptime {
        assert(limits.outline_rows_max <= limits.outline_entries_max);
    }

    pub fn isOpen(outline: *const Outline) bool {
        return outline.layout_serial != 0;
    }

    pub fn filterText(outline: *const Outline) []const u8 {
        return outline.filter[0..outline.filter_len];
    }

    /// Collects the headings of `doc` (the shown IR) and opens the overlay on `layout_serial`.
    /// Returns how many headings it kept; 0 leaves it closed (the caller says there are none).
    pub fn open(outline: *Outline, doc_id: @TypeOf(outline.doc), doc: *const ir.Doc, layout_serial: u32) u32 {
        assert(layout_serial != 0);
        outline.* = .{ .doc = doc_id, .layout_serial = layout_serial };
        const blocks = doc.headings.items(.block);
        const levels = doc.headings.items(.level);
        for (blocks, levels, 0..) |block, level, index| {
            if (outline.count == limits.outline_entries_max) {
                outline.complete = false;
                break;
            }
            const entry = &outline.entries[outline.count];
            entry.block = block;
            entry.level = level;
            entry.line = sourceLine(doc, doc.blocks.items(.src_start)[block]);
            const text = headingText(doc, block, &entry.text);
            entry.text_len = @intCast(text.len);
            outline.count += 1;
            // `index` exists to prove the table walk is in document order; nothing else uses it.
            assert(index < blocks.len);
        }
        outline.refilter();
        if (outline.count == 0) outline.close();
        return outline.count;
    }

    pub fn close(outline: *Outline) void {
        outline.layout_serial = 0;
        outline.count = 0;
        outline.match_count = 0;
        outline.selected = 0;
        outline.filter_len = 0;
    }

    /// Appends one typed character to the filter, then filters again. Returns false when the
    /// filter is full (the key was dropped).
    pub fn feedChar(outline: *Outline, char: u21) bool {
        assert(outline.isOpen());
        var encoded: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(char, &encoded) catch return false;
        if (outline.filter_len + len > outline.filter.len) return false;
        @memcpy(outline.filter[outline.filter_len..][0..len], encoded[0..len]);
        outline.filter_len += len;
        outline.refilter();
        return true;
    }

    /// Backspace: drops the last character (on a UTF-8 boundary).
    pub fn backspace(outline: *Outline) void {
        assert(outline.isOpen());
        if (outline.filter_len == 0) return;
        var start = outline.filter_len - 1;
        while (start > 0 and outline.filter[start] & 0xc0 == 0x80) start -= 1;
        outline.filter_len = start;
        outline.refilter();
    }

    /// `C-n`/`C-j` (+1) and `C-p`/`C-k` (−1): clamps at either end, as Vim's message lists do.
    pub fn step(outline: *Outline, steps: i32) void {
        assert(outline.isOpen());
        if (outline.match_count == 0) return;
        const last: i64 = @intCast(outline.match_count - 1);
        outline.selected = @intCast(std.math.clamp(@as(i64, outline.selected) + steps, 0, last));
    }

    /// Enter: the selected heading's block, or null with no match.
    pub fn chosen(outline: *const Outline) ?u32 {
        assert(outline.isOpen());
        if (outline.match_count == 0) return null;
        assert(outline.selected < outline.match_count);
        return outline.entries[outline.matches[outline.selected]].block;
    }

    /// The row the selection is on in the composed rows: row 0 is the `gO` header.
    pub fn selectedRow(outline: *const Outline) ?u32 {
        if (!outline.isOpen() or outline.match_count == 0) return null;
        return outline.selected + 1;
    }

    /// Composes the rows for the listing renderer (`:ls`'s look: one row per line).
    pub fn compose(outline: *const Outline, out: *std.Io.Writer) std.Io.Writer.Error!void {
        assert(outline.isOpen());
        try out.writeAll("gO");
        if (outline.match_count == 0) return out.writeAll("\n  (no matching headings)");
        for (outline.matches[0..outline.match_count]) |index| {
            const entry = &outline.entries[index];
            try out.writeByte('\n');
            for (0..@as(usize, entry.level) - 1) |_| try out.writeAll("  ");
            try out.writeAll(entry.textOf());
        }
    }

    fn refilter(outline: *Outline) void {
        outline.match_count = 0;
        outline.selected = 0;
        const filter = outline.filterText();
        for (outline.entries[0..outline.count], 0..) |*entry, index| {
            if (!matches(filter, entry.textOf())) continue;
            outline.matches[outline.match_count] = @intCast(index);
            outline.match_count += 1;
        }
        assert(outline.match_count <= outline.count);
    }
};

/// Case-insensitive ASCII subsequence matching (a fuzzy finder's rule; bytes past ASCII match
/// exactly, as `f`'s hint labels do).
pub fn matches(filter: []const u8, text: []const u8) bool {
    var at: usize = 0;
    for (filter) |wanted| {
        const lower = std.ascii.toLower(wanted);
        while (at < text.len and std.ascii.toLower(text[at]) != lower) at += 1;
        if (at == text.len) return false;
        at += 1;
    }
    return true;
}

/// The heading's rendered-ish text: its runs' text and emoji, a space for a line break. Inline
/// HTML (`html_inline`) and images are left out; M5's tokenizer gives them text. Cut with "…".
fn headingText(doc: *const ir.Doc, block: u32, out: *[limits.outline_text_bytes_max]u8) []const u8 {
    const info = doc.blocks.get(block);
    assert(info.kind == .heading);
    var len: usize = 0;
    for (info.run_start..info.run_start + info.run_len) |run_index| {
        const kind = doc.runs.items(.kind)[run_index];
        const text = switch (kind) {
            .text, .emoji, .footnote_ref => doc.runText(@intCast(run_index)),
            .soft_break, .hard_break => " ",
            else => continue,
        };
        const room = out.len - len;
        if (text.len > room) {
            // Cut on a UTF-8 boundary and mark it (no room for the mark: cut it all).
            const ellipsis = "…";
            var cut = if (room > ellipsis.len) @min(text.len, room - ellipsis.len) else 0;
            while (cut > 0 and text[cut] & 0xc0 == 0x80) cut -= 1;
            @memcpy(out[len..][0..cut], text[0..cut]);
            var end = len + cut;
            if (room > ellipsis.len) {
                @memcpy(out[end..][0..ellipsis.len], ellipsis);
                end += ellipsis.len;
            }
            return out[0..end];
        }
        @memcpy(out[len..][0..text.len], text);
        len += text.len;
    }
    const trimmed = std.mem.trim(u8, out[0..len], " \t");
    if (trimmed.len != len) std.mem.copyForwards(u8, out[0..trimmed.len], trimmed);
    return out[0..trimmed.len];
}

/// `src_start`'s 1-based source line (its line's first byte is at or above it).
pub fn sourceLine(doc: *const ir.Doc, src_start: u32) u32 {
    const starts = doc.line_starts.items;
    assert(starts.len > 0 and starts[0] == 0 and src_start <= doc.source.len);
    var low: usize = 0;
    var high = starts.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (starts[middle] <= src_start) low = middle + 1 else high = middle;
    }
    return @intCast(low); // 1-based: starts[0] is line 1.
}

const testing = std.testing;

test "fuzzy matching is a case-insensitive subsequence" {
    try testing.expect(matches("", "anything"));
    try testing.expect(matches("gs", "Getting Started"));
    try testing.expect(matches("GS", "getting started"));
    try testing.expect(!matches("sg", "Getting Started")); // Order matters.
    try testing.expect(!matches("getting started!", "getting started"));
}

test "open copies a document's headings with their text and source lines" {
    const DocumentView = @import("document_view.zig").DocumentView;
    var view: DocumentView = undefined;
    try view.initFromSource(std.testing.io, "# One\n\n## Two *bold*\n\n### `code`\n");
    defer view.deinit();
    const generation = view.shownConst();
    var outline: Outline = .{};
    try testing.expectEqual(@as(u32, 3), outline.open(0, &generation.doc, 7));
    try testing.expectEqual(@as(u32, 0), outline.selected);
    try testing.expectEqual(@as(u32, 3), outline.match_count);
    try testing.expectEqualStrings("One", outline.entries[0].textOf());
    try testing.expectEqualStrings("Two bold", outline.entries[1].textOf());
    try testing.expectEqual(@as(u32, 5), outline.entries[2].line); // `### code` on line 5.
    try testing.expectEqual(@as(u8, 3), outline.entries[2].level);
    _ = outline.feedChar('c');
    _ = outline.feedChar('o');
    try testing.expectEqual(@as(u32, 1), outline.match_count);
    try testing.expectEqual(outline.entries[2].block, outline.chosen().?);
}

test "filter, step and choose over copied entries" {    var outline: Outline = .{};
    outline.layout_serial = 1;
    const texts = [_][]const u8{ "Install", "Install on Linux", "Usage", "License" };
    for (texts, 0..) |text, index| {
        const entry = &outline.entries[index];
        entry.block = @intCast(index + 1);
        entry.level = @intCast(index % 3 + 1);
        entry.line = @intCast(index + 1);
        @memcpy(entry.text[0..text.len], text);
        entry.text_len = @intCast(text.len);
    }
    outline.count = texts.len;
    outline.refilter();
    try testing.expectEqual(@as(u32, 4), outline.match_count);
    try testing.expectEqual(@as(?u32, 1), outline.chosen()); // Selection starts at the first.
    _ = outline.feedChar('i');
    _ = outline.feedChar('n');
    _ = outline.feedChar('s');
    _ = outline.feedChar('t');
    try testing.expectEqual(@as(u32, 2), outline.match_count);
    outline.step(1);
    try testing.expectEqual(@as(?u32, 2), outline.chosen()); // "Install on Linux" is block 2.
    outline.step(9);
    try testing.expectEqual(@as(?u32, 2), outline.chosen());
    outline.backspace();
    outline.backspace();
    outline.backspace();
    outline.backspace();
    try testing.expectEqual(@as(u32, 4), outline.match_count); // Empty filter: every heading.
    _ = outline.feedChar('z');
    try testing.expectEqual(@as(u32, 0), outline.match_count);
    try testing.expectEqual(@as(?u32, null), outline.chosen());
    try testing.expectEqual(@as(?u32, null), outline.selectedRow());
}

test "outline ignores frontmatter title and lists only real headings" {
    const DocumentView = @import("document_view.zig").DocumentView;
    var view: DocumentView = undefined;
    try view.initFromSource(std.testing.io, "---\ntitle: Fake Heading\n---\n\n# Real Heading\n");
    defer view.deinit();
    const generation = view.shownConst();
    var outline: Outline = .{};
    try testing.expectEqual(@as(u32, 1), outline.open(0, &generation.doc, 1));
    try testing.expectEqualStrings("Real Heading", outline.entries[0].textOf());
}
