//! Smart-case search over a layout's rendered text (DESIGN §9, ADR-052). Pure data plane: the app
//! decides when to search and where the view goes; this finds the matches and their geometry.
//!
//! Text: every `Text`'s kept bytes (`Document.textBytes`), list markers left out (Chrome's find
//! doesn't match `::marker` content). A match never crosses texts: a paragraph's soft breaks are
//! spaces inside one text, but two blocks are two texts, as Chrome's find stops at block edges.
//!
//! Case: smart-case, as Vim's `ignorecase` + `smartcase`: a pattern without an uppercase or
//! title-case letter (Lu, Lt) ignores case; one with any matches exactly. Not "a codepoint folding
//! changes": lowercase ς, ſ and µ fold too, and "οδυσσευς" must ignore case. Folding is
//! Unicode's simple folding (`text/case_fold.zig`), as Vim's `utf_fold`: É finds é, Kelvin's K
//! finds k, and a match may differ in byte length from the pattern.
//!
//! Matches don't overlap (Chrome's find: "aa" in "aaa" is one match), in document order. Hot path
//! estimate (DESIGN workflow): one pass over the text, ≈ 1–2 ns per byte with the ASCII fast path,
//! so ≈ 0.1 ms per keystroke on the 49 KB README and ≈ 0.4 ms on 200 KB (measured by `zig build
//! bench`). Nothing allocates: the caller owns the match array (`limits.search_matches_max`).
const std = @import("std");
const limits = @import("limits");
const text = @import("text");
const document_zig = @import("document.zig");

const assert = std.debug.assert;
const lines = text.lines;
const case_fold = text.case_fold;
const Document = document_zig.Document;

/// One match: bytes `start..end` of text fragment `text` (`Document.textBytes`).
pub const Match = struct {
    text: u32,
    start: u32,
    end: u32,
};

/// A pattern ready to match: its folded codepoints when it ignores case.
pub const Pattern = struct {
    bytes: []const u8,
    ignore_case: bool,
    folded: [limits.command_line_bytes_max]u21 = undefined,
    folded_len: u32 = 0,

    /// `bytes` (typed on the `/` line: valid UTF-8, at most `command_line_bytes_max`) is borrowed.
    pub fn init(bytes: []const u8) Pattern {
        assert(bytes.len <= limits.command_line_bytes_max);
        var pattern: Pattern = .{ .bytes = bytes, .ignore_case = true };
        var index: usize = 0;
        while (index < bytes.len) {
            const decoded = decode(bytes, index);
            index += decoded.len;
            const run = lookup(decoded.cp);
            if (run != null and run.?.upper) pattern.ignore_case = false; // Smart-case.
            pattern.folded[pattern.folded_len] = fold(decoded.cp);
            pattern.folded_len += 1;
        }
        assert(pattern.folded_len <= bytes.len);
        return pattern;
    }
};

/// What `findAll` wrote: `count` matches, and whether that is all of them (`out` may be full).
pub const Found = struct { count: u32, complete: bool };

/// Every match of `pattern` in `document`'s texts, in document order, into `out`. An empty
/// pattern matches nothing.
pub fn findAll(document: *const Document, pattern: *const Pattern, out: []Match) Found {
    var count: u32 = 0;
    if (pattern.bytes.len == 0) return .{ .count = 0, .complete = true };
    for (0..document.counts.texts) |index| {
        if (document.texts[index].marker) continue;
        const bytes = document.textBytes(@intCast(index));
        var at: usize = 0;
        while (findFrom(bytes, at, pattern)) |range| {
            if (count == out.len) return .{ .count = count, .complete = false };
            out[count] = .{ .text = @intCast(index), .start = @intCast(range.start), .end = @intCast(range.end) };
            count += 1;
            assert(range.end > range.start); // A non-empty pattern consumes ≥ 1 byte: this ends.
            at = range.end;
        }
    }
    return .{ .count = count, .complete = true };
}

const Range = struct { start: usize, end: usize };

/// The first match in `bytes` at or after byte `from` (a codepoint boundary).
fn findFrom(bytes: []const u8, from: usize, pattern: *const Pattern) ?Range {
    assert(pattern.bytes.len > 0);
    if (!pattern.ignore_case) {
        const start = std.mem.findPos(u8, bytes, from, pattern.bytes) orelse return null;
        return .{ .start = start, .end = start + pattern.bytes.len };
    }
    const first = pattern.folded[0];
    var index = from;
    while (index < bytes.len) {
        const byte = bytes[index];
        // ASCII fast path: a byte that isn't the first codepoint (folded) is no start. Only
        // ASCII letters fold to ASCII from ASCII; K (U+212A) and ſ (U+017F) aren't ASCII bytes.
        if (byte < 0x80) {
            if (asciiFold(byte) == first) {
                if (matchAt(bytes, index, pattern)) |end| return .{ .start = index, .end = end };
            }
            index += 1;
            continue;
        }
        const decoded = decode(bytes, index);
        if (fold(decoded.cp) == first) {
            if (matchAt(bytes, index, pattern)) |end| return .{ .start = index, .end = end };
        }
        index += decoded.len;
    }
    return null;
}

/// The end of a case-folded match of `pattern` starting at `start`, or null.
fn matchAt(bytes: []const u8, start: usize, pattern: *const Pattern) ?usize {
    var index = start;
    for (pattern.folded[0..pattern.folded_len]) |want| {
        if (index >= bytes.len) return null;
        const decoded = decode(bytes, index);
        if (fold(decoded.cp) != want) return null;
        index += decoded.len;
    }
    assert(index > start);
    return index;
}

const Decoded = struct { cp: u21, len: u3 };

/// Codepoint at `index`. A malformed sequence is its first byte alone, as a value past Unicode
/// (0x110000 + byte) that no typed pattern holds, so it never matches and the scan moves on.
fn decode(bytes: []const u8, index: usize) Decoded {
    assert(index < bytes.len);
    const byte = bytes[index];
    if (byte < 0x80) return .{ .cp = byte, .len = 1 };
    const malformed: Decoded = .{ .cp = 0x110000 + @as(u21, byte), .len = 1 };
    const len = std.unicode.utf8ByteSequenceLength(byte) catch return malformed;
    if (index + len > bytes.len) return malformed;
    const cp = std.unicode.utf8Decode(bytes[index..][0..len]) catch return malformed;
    return .{ .cp = cp, .len = len };
}

fn asciiFold(byte: u8) u21 {
    assert(byte < 0x80);
    return if (byte >= 'A' and byte <= 'Z') byte + 32 else byte;
}

/// Unicode simple case folding (CaseFolding.txt C + S); values past Unicode fold to themselves.
pub fn fold(cp: u21) u21 {
    if (cp < 0x80) return asciiFold(@intCast(cp));
    const run = lookup(cp) orelse return cp;
    const folded: u21 = @intCast(@as(i32, cp) + run.delta);
    assert(folded != cp);
    return folded;
}

/// The fold run holding `cp` (one that folds it), or null when folding leaves it alone.
fn lookup(cp: u21) ?case_fold.Fold {
    const folds = &case_fold.folds;
    // The last run starting at or before `cp`.
    var low: usize = 0;
    var high: usize = folds.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (folds[mid].first <= cp) low = mid + 1 else high = mid;
    }
    if (low == 0) return null;
    const run = folds[low - 1];
    if (cp > run.last or (cp - run.first) % run.stride != 0) return null;
    return run;
}

/// A match's highlight on one line, relative to its text's origin (`Text.x_64`, `Text.y_64`):
/// from the first matched glyph's pen to the pen after the last, over the line's text area
/// (`Line.area_top_64..area_bottom_64`, the vertical extent of Chrome's text rects).
pub const Segment = struct { x0_64: i32, x1_64: i32, top_64: i32, bottom_64: i32 };

/// The segments of bytes `start..end` of `paragraph`, one per line it touches (a match may wrap).
/// A glyph is matched when its cluster starts inside the range, so a match starting inside a
/// ligature begins at the next glyph (rare; Chrome splits the ligature's advance).
pub const Segments = struct {
    paragraph: lines.Paragraph,
    start: u32,
    end: u32,
    line: usize,

    pub fn init(paragraph: lines.Paragraph, start: u32, end: u32) Segments {
        assert(start < end);
        // The first line ending after `start` (lines are in byte order).
        var low: usize = 0;
        var high: usize = paragraph.lines.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (paragraph.lines[mid].byte_end <= start) low = mid + 1 else high = mid;
        }
        return .{ .paragraph = paragraph, .start = start, .end = end, .line = low };
    }

    pub fn next(segments: *Segments) ?Segment {
        while (segments.line < segments.paragraph.lines.len) {
            const line = segments.paragraph.lines[segments.line];
            if (line.byte_start >= segments.end) return null;
            segments.line += 1;
            if (lineSegment(segments.paragraph, line, segments.start, segments.end)) |segment| return segment;
        }
        return null;
    }
};

fn lineSegment(paragraph: lines.Paragraph, line: lines.Line, start: u32, end: u32) ?Segment {
    var x0_64: i32 = std.math.maxInt(i32);
    var x1_64: i32 = std.math.minInt(i32);
    for (paragraph.runs[line.run_start..line.run_end]) |run| {
        const glyphs = paragraph.glyphs[run.glyph_start..run.glyph_end];
        for (glyphs, 0..) |glyph, index| {
            if (glyph.cluster < start or glyph.cluster >= end) continue;
            // A glyph spans from its pen to the next glyph's, the last to the run's end.
            const right_64 = if (index + 1 < glyphs.len) glyphs[index + 1].x_64 else run.x_64 + run.width_64;
            x0_64 = @min(x0_64, glyph.x_64);
            x1_64 = @max(x1_64, right_64, glyph.x_64);
        }
    }
    if (x0_64 > x1_64) return null; // Only hidden or hanging glyphs of the range on this line.
    assert(line.area_top_64 <= line.area_bottom_64);
    // Glyph and run x are from the paragraph's left edge (alignment already applied), as drawn.
    return .{ .x0_64 = x0_64, .x1_64 = x1_64, .top_64 = line.area_top_64, .bottom_64 = line.area_bottom_64 };
}

/// Whether byte `cluster` of a text is inside one of `matches` (that text's, sorted by start).
pub fn covers(matches: []const Match, cluster: u32) bool {
    var low: usize = 0;
    var high: usize = matches.len;
    while (low < high) { // The first match ending after `cluster`.
        const mid = low + (high - low) / 2;
        if (matches[mid].end <= cluster) low = mid + 1 else high = mid;
    }
    return low < matches.len and matches[low].start <= cluster;
}

/// The matches of texts `first..last` (sorted by text): a slice of `matches`.
pub fn ofTexts(matches: []const Match, first: u32, last: u32) []const Match {
    assert(first <= last);
    const from = lowerBound(matches, first);
    const to = lowerBound(matches, last);
    return matches[from..to];
}

fn lowerBound(matches: []const Match, text_index: u32) usize {
    var low: usize = 0;
    var high: usize = matches.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (matches[mid].text < text_index) low = mid + 1 else high = mid;
    }
    return low;
}

/// The top-level block (`Document.laid` index) holding text fragment `text_index`.
pub fn laidOfText(document: *const Document, text_index: u32) u32 {
    assert(text_index < document.counts.texts);
    var low: u32 = 0;
    var high: u32 = document.laid_count;
    while (low < high) { // The first block whose texts end after it.
        const mid = low + (high - low) / 2;
        if (document.laid[mid].to.texts <= text_index) low = mid + 1 else high = mid;
    }
    assert(low < document.laid_count and document.laid[low].from.texts <= text_index);
    return low;
}

/// A match's first line, from the document's content top: its text area's top and bottom.
pub fn matchSpan(document: *const Document, match: Match) struct { top_64: i32, bottom_64: i32 } {
    const laid = document.laid[laidOfText(document, match.text)];
    const t = document.texts[match.text];
    const paragraph = document.paragraph(match.text);
    const segments: Segments = .init(paragraph, match.start, match.end);
    assert(segments.line < paragraph.lines.len); // A match is inside its text's lines.
    const line = paragraph.lines[segments.line];
    const base_64 = laid.top_64 + t.y_64;
    return .{ .top_64 = base_64 + line.area_top_64, .bottom_64 = base_64 + line.area_bottom_64 };
}

test fold {
    try std.testing.expectEqual(@as(u21, 'a'), fold('A'));
    try std.testing.expectEqual(@as(u21, 'a'), fold('a'));
    try std.testing.expectEqual(@as(u21, '1'), fold('1'));
    try std.testing.expectEqual(@as(u21, 0xE9), fold(0xC9)); // É → é
    try std.testing.expectEqual(@as(u21, 0x101), fold(0x100)); // Ā → ā (a stride-2 run)
    try std.testing.expectEqual(@as(u21, 0x101), fold(0x101)); // ā stays (between the run's steps)
    try std.testing.expectEqual(@as(u21, 'k'), fold(0x212A)); // Kelvin sign → k
    try std.testing.expectEqual(@as(u21, 's'), fold(0x17F)); // long s → s
    try std.testing.expectEqual(@as(u21, 0x3C3), fold(0x3A3)); // Σ → σ
    try std.testing.expectEqual(@as(u21, 0x3C3), fold(0x3C2)); // final ς → σ
    try std.testing.expectEqual(@as(u21, 0x430), fold(0x410)); // Cyrillic А → а
    try std.testing.expectEqual(@as(u21, 0x4E00), fold(0x4E00)); // CJK: unchanged
    try std.testing.expectEqual(@as(u21, 0x110041), fold(0x110041)); // a malformed byte's value
    // Every run folds each of its codepoints somewhere else, and the runs are sorted.
    var previous: u21 = 0;
    for (case_fold.folds) |run| {
        try std.testing.expect(run.first >= previous and run.first <= run.last and run.stride >= 1);
        previous = run.last + 1;
    }
}

fn expectMatches(haystack: []const u8, needle: []const u8, expected: []const [2]u32) !void {
    const pattern: Pattern = .init(needle);
    var found: [16][2]u32 = undefined;
    var count: usize = 0;
    var at: usize = 0;
    while (findFrom(haystack, at, &pattern)) |range| {
        found[count] = .{ @intCast(range.start), @intCast(range.end) };
        count += 1;
        at = range.end;
    }
    try std.testing.expectEqualSlices([2]u32, expected, found[0..count]);
}

test "smart-case: lowercase ignores case, an uppercase letter matches exactly" {
    try std.testing.expect(Pattern.init("readme").ignore_case);
    try std.testing.expect(Pattern.init("read me 2.0!").ignore_case); // no letters with a case to fold
    try std.testing.expect(!Pattern.init("README").ignore_case);
    try std.testing.expect(!Pattern.init("rÉsumé").ignore_case); // a non-ASCII capital counts
    try std.testing.expect(!Pattern.init("ǅ").ignore_case); // title case (Lt) counts
    // Lowercase letters that fold (final sigma, long s, micro sign) don't.
    try std.testing.expect(Pattern.init("οδυσσευς").ignore_case);
    try std.testing.expect(Pattern.init("ſ µ").ignore_case);
    try expectMatches("Readme, README and readme", "readme", &.{ .{ 0, 6 }, .{ 8, 14 }, .{ 19, 25 } });
    try expectMatches("Readme, README and readme", "README", &.{.{ 8, 14 }});
    try expectMatches("Readme, README and readme", "Readme", &.{.{ 0, 6 }});
}

test "folding is Unicode's simple folding; a match may be longer or shorter than the pattern" {
    try expectMatches("RÉSUMÉ résumé", "résumé", &.{ .{ 0, 8 }, .{ 9, 17 } });
    // Kelvin's K is 3 bytes and folds to 'k': "kg" finds "\u{212A}g" (4 bytes).
    try expectMatches("5 \u{212A}g, 5 kg", "kg", &.{ .{ 2, 6 }, .{ 10, 12 } });
    try expectMatches("ΟΔΥΣΣΕΥΣ οδυσσευς", "οδυσσευς", &.{ .{ 0, 16 }, .{ 17, 33 } });
    // Not accent-insensitive (the user's choice over Chrome's): 'e' doesn't find 'é'.
    try expectMatches("café", "cafe", &.{});
}

test "matches don't overlap; malformed bytes and the text's end are safe" {
    try expectMatches("aaaa", "aa", &.{ .{ 0, 2 }, .{ 2, 4 } });
    try expectMatches("ab\xffab\xc3", "ab", &.{ .{ 0, 2 }, .{ 3, 5 } });
    try expectMatches("\xc3", "a", &.{});
    try expectMatches("abc", "abcd", &.{});
    try expectMatches("", "a", &.{});
}

test covers {
    const matches = [_]Match{ .{ .text = 0, .start = 2, .end = 4 }, .{ .text = 0, .start = 7, .end = 8 } };
    for ([_]u32{ 0, 1, 4, 5, 6, 8, 9 }) |outside| try std.testing.expect(!covers(&matches, outside));
    for ([_]u32{ 2, 3, 7 }) |inside| try std.testing.expect(covers(&matches, inside));
    try std.testing.expect(!covers(&.{}, 0));
}

test ofTexts {
    const matches = [_]Match{ .{ .text = 1, .start = 0, .end = 1 }, .{ .text = 3, .start = 0, .end = 1 }, .{ .text = 3, .start = 2, .end = 3 }, .{ .text = 5, .start = 0, .end = 1 } };
    try std.testing.expectEqual(@as(usize, 0), ofTexts(&matches, 0, 1).len);
    try std.testing.expectEqual(@as(usize, 3), ofTexts(&matches, 1, 5).len);
    try std.testing.expectEqual(@as(usize, 2), ofTexts(&matches, 2, 4).len);
    try std.testing.expectEqual(@as(usize, 1), ofTexts(&matches, 4, 9).len);
}
