//! `/ ? n N` (DESIGN §9, ADR-052): the matches kept for the shown layout, and where the view goes.
//! Control plane: `layout/search.zig` finds matches and their geometry; this decides which one is
//! current and what the scroll becomes. The app calls it with the generation on screen, as
//! `navigate.zig`, so it never reads a layout a worker may be writing.
//!
//! Vim's rules, with the viewport's top standing in for the cursor (a reader has no cursor in
//! normal mode): typing `/foo` looks from the scroll the line opened at (forward: the first match
//! at or below it; `?`: the last above it) and wraps past the end; `n` steps from the current
//! match while it is on screen, else from the viewport's top; `N` steps the other way. A match
//! already in view doesn't move the view; one outside it is centred (Vim's jump past a screen).
const std = @import("std");
const limits = @import("limits");
const core = @import("core");
const layout = @import("layout");
const vim = @import("vim");

const assert = std.debug.assert;
const Match = layout.search.Match;
const Document = layout.Document;
pub const Direction = vim.machine.Direction;

/// The matches of one pattern in one layout, and the current one. Reserved at startup; a search
/// touches only the pages it fills (`limits.search_matches_max`).
pub const Results = struct {
    arena: core.BoundedArena,
    matches: []Match,
    count: u32 = 0,
    /// False: `matches` filled up and later matches are left out (the note says "N+").
    complete: bool = true,
    pattern_buffer: [limits.command_line_bytes_max]u8 = undefined,
    pattern_len: u32 = 0,
    /// `DocumentView.layout_serial` of the layout searched; 0: none yet.
    layout_serial: u32 = 0,
    /// The match `n` reached last (painted apart), or null.
    current: ?u32 = null,

    pub const InitError = core.BoundedArena.InitError || std.mem.Allocator.Error;

    pub fn init(results: *Results) InitError!void {
        var arena: core.BoundedArena = try .init(limits.search_matches_max * @sizeOf(Match) + 4096);
        errdefer arena.deinit();
        const matches = try arena.allocator().alloc(Match, limits.search_matches_max);
        results.* = .{ .arena = arena, .matches = matches };
    }

    pub fn deinit(results: *Results) void {
        results.arena.deinit();
        results.* = undefined;
    }

    pub fn found(results: *const Results) []const Match {
        assert(results.count <= results.matches.len);
        return results.matches[0..results.count];
    }

    pub fn pattern(results: *const Results) []const u8 {
        return results.pattern_buffer[0..results.pattern_len];
    }

    /// Searches `document` again when the pattern or the layout changed (a live edit, a resize).
    /// A new layout of the same pattern keeps the current match's ordinal, clamped: an edit above
    /// it may shift it by the matches it added or removed (DESIGN §18).
    pub fn refresh(results: *Results, document: *const Document, pattern_bytes: []const u8, layout_serial: u32) void {
        assert(layout_serial != 0);
        assert(pattern_bytes.len <= limits.command_line_bytes_max);
        const same_pattern = std.mem.eql(u8, pattern_bytes, results.pattern());
        if (same_pattern and layout_serial == results.layout_serial) return;
        @memcpy(results.pattern_buffer[0..pattern_bytes.len], pattern_bytes);
        results.pattern_len = @intCast(pattern_bytes.len);
        results.layout_serial = layout_serial;
        const compiled: layout.search.Pattern = .init(pattern_bytes);
        const outcome = layout.search.findAll(document, &compiled, results.matches);
        results.count = outcome.count;
        results.complete = outcome.complete;
        if (!same_pattern or results.count == 0) {
            results.current = null;
        } else if (results.current) |current| results.current = @min(current, results.count - 1);
        assert(results.current == null or results.current.? < results.count);
    }
};

pub const Pick = struct { index: u32, wrapped: bool };

/// From the document content's `from_64`: the first match whose line starts at or below it
/// (forward), or the last one above it (backward); past the end, the other end (wrapped).
pub fn pickFrom(document: *const Document, matches: []const Match, from_64: i32, direction: Direction) Pick {
    assert(matches.len > 0);
    // Matches are in document order, so their tops increase: the first at or below `from_64`.
    var low: usize = 0;
    var high: usize = matches.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (layout.search.matchSpan(document, matches[mid]).top_64 < from_64) low = mid + 1 else high = mid;
    }
    const count: u32 = @intCast(matches.len);
    return switch (direction) {
        .forward => if (low < matches.len) .{ .index = @intCast(low), .wrapped = false } else .{ .index = 0, .wrapped = true },
        .backward => if (low > 0) .{ .index = @intCast(low - 1), .wrapped = false } else .{ .index = count - 1, .wrapped = true },
    };
}

/// `steps` matches on from match `from` (of `count`), wrapping at either end.
pub fn step(count: u32, from: u32, steps: u32, direction: Direction) Pick {
    assert(count > 0 and from < count);
    const total: u64 = switch (direction) {
        .forward => @as(u64, from) + steps,
        // Below zero wraps: add enough whole rounds of `count` to stay non-negative.
        .backward => @as(u64, from) + @as(u64, count) * (@as(u64, steps) / count + 1) - steps,
    };
    const wrapped = switch (direction) {
        .forward => total >= count,
        .backward => steps > from,
    };
    return .{ .index = @intCast(total % count), .wrapped = wrapped };
}

/// The scroll that shows a match spanning `top_64..bottom_64` (from the page's top): `scroll_64`
/// itself when it is in view, else the scroll that centres it, clamped to the document.
pub fn reveal(top_64: i32, bottom_64: i32, scroll_64: i32, view_height_64: i32, scroll_max_64: i32) i32 {
    assert(top_64 <= bottom_64 and view_height_64 >= 0);
    if (top_64 >= scroll_64 and bottom_64 <= scroll_64 + view_height_64) return scroll_64;
    const centred_64 = top_64 - @divTrunc(view_height_64 - (bottom_64 - top_64), 2);
    return std.math.clamp(centred_64, 0, @max(scroll_max_64, 0));
}

/// What the title says after a search (DESIGN §9; Vim's messages, M4's status line later).
pub const Note = union(enum) {
    none,
    found: struct { index: u32, count: u32, complete: bool, wrapped: ?Direction, prompt: u8 },
    not_found: struct { prompt: u8 },

    /// "/foo [3/17]", "/foo [1/17] search hit BOTTOM, continuing at TOP", "/foo [3/65536+]",
    /// "E486: Pattern not found: foo". `pattern` is the one searched.
    pub fn write(note: Note, pattern: []const u8, out: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (note) {
            .none => {},
            .found => |f| {
                assert(f.index < f.count);
                try out.print("{c}{s} [{d}/{d}{s}]", .{ f.prompt, pattern, f.index + 1, f.count, if (f.complete) "" else "+" });
                if (f.wrapped) |direction| try out.writeAll(switch (direction) {
                    .forward => " search hit BOTTOM, continuing at TOP",
                    .backward => " search hit TOP, continuing at BOTTOM",
                });
            },
            .not_found => try out.print("E486: Pattern not found: {s}", .{pattern}),
        }
    }

    /// The longest `write` (a full pattern, 10-digit counts and the wrap message).
    pub const bytes_max = limits.command_line_bytes_max + 80;
};

test step {
    try std.testing.expectEqual(Pick{ .index = 3, .wrapped = false }, step(5, 1, 2, .forward));
    try std.testing.expectEqual(Pick{ .index = 0, .wrapped = true }, step(5, 4, 1, .forward));
    try std.testing.expectEqual(Pick{ .index = 2, .wrapped = true }, step(5, 4, 8, .forward));
    try std.testing.expectEqual(Pick{ .index = 0, .wrapped = false }, step(5, 1, 1, .backward));
    try std.testing.expectEqual(Pick{ .index = 4, .wrapped = true }, step(5, 0, 1, .backward));
    try std.testing.expectEqual(Pick{ .index = 2, .wrapped = true }, step(5, 1, limits.vim_count_max, .backward)); // 1 − 99 999 ≡ 1 − 4 ≡ 2 (mod 5)
    try std.testing.expectEqual(Pick{ .index = 0, .wrapped = false }, step(1, 0, 0, .forward));
    try std.testing.expectEqual(Pick{ .index = 0, .wrapped = true }, step(1, 0, 1, .backward));
}

test reveal {
    // In view: no move. Below or above: centred. Near the ends: clamped.
    try std.testing.expectEqual(@as(i32, 1000), reveal(1100, 1150, 1000, 500, 9000));
    try std.testing.expectEqual(@as(i32, 3000 - 225), reveal(3000, 3050, 1000, 500, 9000));
    try std.testing.expectEqual(@as(i32, 0), reveal(10, 60, 1000, 500, 9000));
    try std.testing.expectEqual(@as(i32, 9000), reveal(9400, 9450, 1000, 500, 9000));
    // Partly in view counts as out of it.
    try std.testing.expectEqual(@as(i32, 1490 - 225), reveal(1490, 1540, 1000, 500, 9000));
}

test "Note.write: Vim's messages" {
    var buffer: [Note.bytes_max]u8 = undefined;
    const cases = .{
        .{ Note{ .found = .{ .index = 2, .count = 17, .complete = true, .wrapped = null, .prompt = '/' } }, "/foo [3/17]" },
        .{ Note{ .found = .{ .index = 0, .count = 17, .complete = true, .wrapped = .forward, .prompt = '/' } }, "/foo [1/17] search hit BOTTOM, continuing at TOP" },
        .{ Note{ .found = .{ .index = 16, .count = 17, .complete = true, .wrapped = .backward, .prompt = '?' } }, "?foo [17/17] search hit TOP, continuing at BOTTOM" },
        .{ Note{ .found = .{ .index = 0, .count = 65536, .complete = false, .wrapped = null, .prompt = '/' } }, "/foo [1/65536+]" },
        .{ Note{ .not_found = .{ .prompt = '/' } }, "E486: Pattern not found: foo" },
        .{ @as(Note, .none), "" },
    };
    inline for (cases) |case| {
        var out: std.Io.Writer = .fixed(&buffer);
        try case[0].write("foo", &out);
        try std.testing.expectEqualStrings(case[1], out.buffered());
    }
    // The longest note fits.
    var out: std.Io.Writer = .fixed(&buffer);
    const longest: Note = .{ .found = .{ .index = std.math.maxInt(u32) - 1, .count = std.math.maxInt(u32), .complete = false, .wrapped = .backward, .prompt = '?' } };
    const full_line: [limits.command_line_bytes_max]u8 = @splat('x');
    try longest.write(&full_line, &out);
}

test "on a real layout: document order, smart-case, markers left out, wrap-around, the current match kept" {
    const document_view = @import("document_view.zig");
    var system: document_view.TextSystem = undefined;
    try system.init();
    defer system.deinit();
    var view: document_view.DocumentView = undefined;
    try view.initFromSource(std.testing.io,
        \\Needle one.
        \\
        \\1. needle in an item
        \\
        \\> needle in a quote, NEEDLE shouting
        \\
        \\```
        \\code needle
        \\```
    );
    defer view.deinit();
    _ = try view.ensureLayout(&system, 900, 1);
    const document = &view.shownConst().document;
    var results: Results = undefined;
    try results.init();
    defer results.deinit();
    results.refresh(document, "needle", 1);
    try std.testing.expectEqual(@as(u32, 5), results.count); // Smart-case: every spelling.
    var previous_top: i32 = std.math.minInt(i32);
    for (results.found()) |match| {
        try std.testing.expect(!document.texts[match.text].marker); // "1. " is no match source.
        try std.testing.expect(std.ascii.eqlIgnoreCase("needle", document.textBytes(match.text)[match.start..match.end]));
        const top_64 = layout.search.matchSpan(document, match).top_64;
        try std.testing.expect(top_64 >= previous_top); // Document order is top to bottom.
        previous_top = top_64;
    }
    results.refresh(document, "NEEDLE", 1);
    try std.testing.expectEqual(@as(u32, 1), results.count);
    results.refresh(document, "needle", 1);
    // Forward from the top: the first; from below the last: wraps to the first. `?` from the top wraps.
    try std.testing.expectEqual(Pick{ .index = 0, .wrapped = false }, pickFrom(document, results.found(), 0, .forward));
    try std.testing.expectEqual(Pick{ .index = 0, .wrapped = true }, pickFrom(document, results.found(), document.height_64 + 1, .forward));
    try std.testing.expectEqual(Pick{ .index = 4, .wrapped = true }, pickFrom(document, results.found(), 0, .backward));
    // The same layout and pattern: no new search, the current match stays; a new layout of the
    // same pattern keeps its ordinal; another pattern drops it.
    results.current = 3;
    results.refresh(document, "needle", 1);
    try std.testing.expectEqual(@as(?u32, 3), results.current);
    results.refresh(document, "needle", 2);
    try std.testing.expectEqual(@as(?u32, 3), results.current);
    results.refresh(document, "one", 2);
    try std.testing.expectEqual(@as(?u32, null), results.current);
}

test "a match across a line break has a segment on each line, left to right within each" {
    const document_view = @import("document_view.zig");
    var system: document_view.TextSystem = undefined;
    try system.init();
    defer system.deinit();
    var view: document_view.DocumentView = undefined;
    try view.initFromSource(std.testing.io, "lorem ipsum dolor sit amet consectetur adipiscing elit");
    defer view.deinit();
    var results: Results = undefined;
    try results.init();
    defer results.deinit();
    var wrapped_widths: u32 = 0;
    var serial: u32 = 1;
    var width_px: u32 = 120;
    while (width_px < 400) : (width_px += 7) {
        _ = try view.ensureLayout(&system, width_px, 1);
        const document = &view.shownConst().document;
        results.refresh(document, "dolor sit amet", serial);
        serial += 1;
        try std.testing.expectEqual(@as(u32, 1), results.count);
        const match = results.found()[0];
        var segments: layout.search.Segments = .init(document.paragraph(match.text), match.start, match.end);
        var lines_touched: u32 = 0;
        var previous_bottom_64: i32 = std.math.minInt(i32);
        while (segments.next()) |segment| {
            try std.testing.expect(segment.x0_64 < segment.x1_64 and segment.top_64 < segment.bottom_64);
            try std.testing.expect(segment.top_64 >= previous_bottom_64); // The next line is below.
            previous_bottom_64 = segment.bottom_64;
            lines_touched += 1;
        }
        try std.testing.expect(lines_touched >= 1);
        if (lines_touched > 1) wrapped_widths += 1;
    }
    try std.testing.expect(wrapped_widths > 0); // Some width breaks inside the match.
}
