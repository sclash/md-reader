//! The caret over rendered text (DESIGN §6 "Text positions", §9 caret mode; M4 task 4a, ADR-055).
//! Pure data plane: the app owns the caret and decides where the view goes; this says where a
//! motion lands and which cell the cursor covers.
//!
//! Stops: the caret sits on a glyph cluster (`Glyph.cluster`, a byte of `Document.textBytes`): the
//! first glyph of each cluster on a line, except a hard break's (a line holding nothing else keeps
//! it, so an empty code line is a stop). List markers aren't stops (no box points at them, and
//! Chrome's selection leaves `::marker` out); a text without glyphs (an empty code block) has none.
//!
//! Motions are Vim's with 'wrap', a "line" being a rendered line:
//! - `h` `l`: the previous / next stop of the text, across its rendered lines; they stop at the
//!   text's ends (Vim's default 'whichwrap').
//! - `j` `k`: the nearest rendered line below / above, its stop nearest the wanted x (Vim's
//!   curswant, kept by the app across `j`/`k`), in screen x (a container scrolled sideways counts
//!   its offset). Never sideways into a text beside the current one (a cell of the same table
//!   row): `j` goes to the cell below.
//! - `0` `^` `$`: the line's first stop, first non-blank, last stop (but not the hanging space a
//!   wrapped line ends with: not a place to stand).
//! - `w` `b` `e` `W` `B` `E`: Vim's word motions over the text's bytes, crossing into the next or
//!   previous text as Vim crosses lines (a text's edge acts as a blank). Classes are Vim's
//!   `utf_class`, abridged (`classOf`).
//! - `{` `}`: the previous / next text's first stop (a block's text is Vim's paragraph); `{` first
//!   goes to its own text's start. `gg`, `G`: the first stop of the first text, the first
//!   non-blank of the last text's last line.
//!
//! Left to right only: a line's stops are taken in glyph order (in an RTL run `h`/`l` step
//! backwards; bidi is M9's). Cost: each motion scans the glyphs of the lines it crosses; `j`/`k`
//! scan the lines of the block(s) between the two lines; ≪ 0.1 ms a key. Nothing allocates.
const std = @import("std");
const text = @import("text");
const document_zig = @import("document.zig");

const assert = std.debug.assert;
const lines = text.lines;
const Document = document_zig.Document;
const ClipScroll = document_zig.ClipScroll;

/// A caret position: byte `byte` (a stop's cluster) of text fragment `text`.
pub const Pos = struct { text: u32, byte: u32 };

/// The cell the cursor covers, relative to its text's origin (`Text.x_64`, `Text.y_64`): the
/// stop's glyphs, over the line's text area (as a search highlight). `line` is its line's index.
pub const Cell = struct { x0_64: i32, x1_64: i32, top_64: i32, bottom_64: i32, line: u32 };

/// One text's lines and bytes.
const Fragment = struct {
    paragraph: lines.Paragraph,
    bytes: []const u8,

    fn of(document: *const Document, index: u32) Fragment {
        return .{ .paragraph = document.paragraph(index), .bytes = document.textBytes(index) };
    }

    fn line(f: Fragment, index: u32) lines.Line {
        return f.paragraph.lines[index];
    }

    /// Whether the byte at `cluster` is a hard break (or past the text: never a place to stand).
    fn isBreak(f: Fragment, cluster: u32) bool {
        return cluster >= f.bytes.len or f.bytes[cluster] == '\n';
    }

    fn isBlank(f: Fragment, cluster: u32) bool {
        return f.isBreak(cluster) or f.bytes[cluster] == ' ' or f.bytes[cluster] == '\t';
    }

    /// Whether glyph `g` of line `l` is a stop: its cluster's first glyph and no hard break, or
    /// the first glyph of a line with no other stop.
    fn isStop(f: Fragment, l: lines.Line, g: u32) bool {
        assert(g >= l.glyph_start and g < l.glyph_end);
        const glyphs = f.paragraph.glyphs;
        if (g > l.glyph_start and glyphs[g - 1].cluster == glyphs[g].cluster) return false;
        if (!f.isBreak(glyphs[g].cluster)) return true;
        if (g != l.glyph_start) return false;
        for (glyphs[l.glyph_start..l.glyph_end]) |other| {
            if (!f.isBreak(other.cluster)) return false;
        }
        return true;
    }

    /// The line holding `byte`: the first ending after it (the last line for the text's end).
    fn lineOf(f: Fragment, byte: u32) u32 {
        const all = f.paragraph.lines;
        assert(all.len > 0);
        var low: usize = 0;
        var high: usize = all.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (all[mid].byte_end <= byte) low = mid + 1 else high = mid;
        }
        return @intCast(@min(low, all.len - 1));
    }

    fn firstStopIn(f: Fragment, l: lines.Line) ?u32 {
        var g = l.glyph_start;
        while (g < l.glyph_end) : (g += 1) if (f.isStop(l, g)) return g;
        return null;
    }

    fn lastStopIn(f: Fragment, l: lines.Line) ?u32 {
        var g = l.glyph_end;
        while (g > l.glyph_start) {
            g -= 1;
            if (f.isStop(l, g)) return g;
        }
        return null;
    }

    /// The stop holding `byte`: the last stop of its line at or before it, else the line's first.
    fn stopAt(f: Fragment, byte: u32) ?Place {
        if (f.paragraph.glyphs.len == 0) return null;
        var line_index = f.lineOf(byte);
        while (true) { // A line without glyphs (none in practice) gives way to the one before.
            const l = f.line(line_index);
            var best: ?u32 = null;
            var g = l.glyph_start;
            while (g < l.glyph_end) : (g += 1) {
                if (!f.isStop(l, g)) continue;
                if (best == null or f.paragraph.glyphs[g].cluster <= byte) best = g;
                if (f.paragraph.glyphs[g].cluster > byte) break;
            }
            if (best) |found| return .{ .line = line_index, .glyph = found };
            if (line_index == 0) return null;
            line_index -= 1;
        }
    }
};

/// A vertical extent, from the document's content top.
pub const Span = struct { top_64: i32, bottom_64: i32 };

/// A stop: its line and glyph (indices into the text's lines and glyphs).
const Place = struct { line: u32, glyph: u32 };

fn posOf(index: u32, f: Fragment, place: Place) Pos {
    return .{ .text = index, .byte = f.paragraph.glyphs[place.glyph].cluster };
}

/// Whether text `index` has stops: not a marker, and laid out with glyphs.
pub fn hasStops(document: *const Document, index: u32) bool {
    assert(index < document.counts.texts);
    const t = document.texts[index];
    return !t.marker and t.glyph_end > t.glyph_start and t.line_end > t.line_start;
}

/// The next (`forward`) or previous text with stops after / before text `from`.
pub fn nextText(document: *const Document, from: u32, forward: bool) ?u32 {
    var index = from;
    while (true) {
        if (forward) {
            if (index + 1 >= document.counts.texts) return null;
            index += 1;
        } else {
            if (index == 0) return null;
            index -= 1;
        }
        if (hasStops(document, index)) return index;
    }
}

/// The first text with stops at or after `from` (`forward`), or at or before it.
fn textFrom(document: *const Document, from: u32, forward: bool) ?u32 {
    if (from < document.counts.texts and hasStops(document, from)) return from;
    if (!forward and from >= document.counts.texts) return if (document.counts.texts == 0) null else textFrom(document, document.counts.texts - 1, false);
    return nextText(document, from, forward);
}

pub fn firstStop(document: *const Document, index: u32) ?Pos {
    if (!hasStops(document, index)) return null;
    const f: Fragment = .of(document, index);
    for (0..f.paragraph.lines.len) |line_index| {
        if (f.firstStopIn(f.line(@intCast(line_index)))) |g| return posOf(index, f, .{ .line = @intCast(line_index), .glyph = g });
    }
    return null;
}

fn lastStop(document: *const Document, index: u32) ?Pos {
    if (!hasStops(document, index)) return null;
    const f: Fragment = .of(document, index);
    var line_index = f.paragraph.lines.len;
    while (line_index > 0) {
        line_index -= 1;
        if (f.lastStopIn(f.line(@intCast(line_index)))) |g| return posOf(index, f, .{ .line = @intCast(line_index), .glyph = g });
    }
    return null;
}

/// `pos` moved to its text's stop holding its byte (a caret carried into a changed text, or a
/// word motion's landing byte). Null if the text has no stops.
pub fn snap(document: *const Document, pos: Pos) ?Pos {
    if (pos.text >= document.counts.texts or !hasStops(document, pos.text)) return null;
    const f: Fragment = .of(document, pos.text);
    const place = f.stopAt(@min(pos.byte, @as(u32, @intCast(f.bytes.len)))) orelse return null;
    return posOf(pos.text, f, place);
}

fn placeOf(document: *const Document, pos: Pos) struct { f: Fragment, place: Place } {
    assert(hasStops(document, pos.text));
    const f: Fragment = .of(document, pos.text);
    const place = f.stopAt(pos.byte).?; // A text with stops has one at or before any byte.
    return .{ .f = f, .place = place };
}

/// `count` stops forward (> 0) or back (< 0) within `pos`'s text, stopping at its ends (`l`, `h`).
pub fn step(document: *const Document, pos: Pos, count: i32) Pos {
    const at = placeOf(document, pos);
    const f = at.f;
    var place = at.place;
    var left = @abs(count);
    while (left > 0) : (left -= 1) {
        const moved = if (count > 0) nextStop(f, place) else previousStop(f, place);
        place = moved orelse break;
    }
    return posOf(pos.text, f, place);
}

fn nextStop(f: Fragment, place: Place) ?Place {
    var line_index = place.line;
    var g = place.glyph + 1;
    while (line_index < f.paragraph.lines.len) : (line_index += 1) {
        const l = f.line(line_index);
        if (line_index != place.line) g = l.glyph_start;
        while (g < l.glyph_end) : (g += 1) if (f.isStop(l, g)) return .{ .line = line_index, .glyph = g };
    }
    return null;
}

fn previousStop(f: Fragment, place: Place) ?Place {
    var line_index = place.line;
    var g = place.glyph;
    while (true) {
        const l = f.line(line_index);
        if (line_index != place.line) g = l.glyph_end;
        while (g > l.glyph_start) {
            g -= 1;
            if (f.isStop(l, g)) return .{ .line = line_index, .glyph = g };
        }
        if (line_index == 0) return null;
        line_index -= 1;
    }
}

pub const LineEdge = enum { start, first_char, end };

/// `0`, `^`, `$` on `pos`'s rendered line.
pub fn lineEdge(document: *const Document, pos: Pos, edge: LineEdge) Pos {
    const at = placeOf(document, pos);
    const f = at.f;
    const l = f.line(at.place.line);
    const first = f.firstStopIn(l).?; // The caret's line has a stop: the caret's.
    const last = f.lastStopIn(l).?;
    const glyphs = f.paragraph.glyphs;
    const g: u32 = switch (edge) {
        .start => first,
        .first_char => blk: { // Vim's `^` on a blank line: its last character.
            var g = first;
            while (g <= last) : (g += 1) {
                if (f.isStop(l, g) and !f.isBlank(glyphs[g].cluster)) break :blk g;
            }
            break :blk last;
        },
        .end => blk: {
            // A soft-wrapped line (not the last, no hard break) ends in a hanging space.
            const wrapped = at.place.line + 1 < f.paragraph.lines.len and !f.isBreak(l.byte_end -| 1);
            if (!wrapped) break :blk last;
            var g = last + 1;
            while (g > first) {
                g -= 1;
                if (f.isStop(l, g) and !f.isBlank(glyphs[g].cluster)) break :blk g;
            }
            break :blk last;
        },
    };
    return posOf(pos.text, f, .{ .line = at.place.line, .glyph = g });
}

/// `gg` (`start`) or `G`: the first stop of the first text, or the first non-blank of the last
/// text's last line. Null when no text has stops.
pub fn documentEdge(document: *const Document, start: bool) ?Pos {
    if (document.counts.texts == 0) return null;
    if (start) return firstStop(document, textFrom(document, 0, true) orelse return null);
    const index = textFrom(document, document.counts.texts - 1, false) orelse return null;
    return lineEdge(document, lastStop(document, index).?, .first_char);
}

/// `}` (`count` > 0) and `{`: the next texts' first stops; `{` first goes back to its own text's.
pub fn blockStep(document: *const Document, pos: Pos, count: i32) Pos {
    var current = pos;
    var left = @abs(count);
    while (left > 0) : (left -= 1) {
        const own = firstStop(document, current.text).?;
        if (count < 0 and own.byte != current.byte) {
            current = own;
            continue;
        }
        const index = nextText(document, current.text, count > 0) orelse break;
        current = firstStop(document, index).?;
    }
    return current;
}

/// The cell the cursor at `pos` covers (relative to its text's origin). An empty line's cell, or a
/// hanging space's, is half the text area's height wide, so the cursor stays visible.
pub fn cell(document: *const Document, pos: Pos) Cell {
    const at = placeOf(document, pos);
    const f = at.f;
    const l = f.line(at.place.line);
    const glyphs = f.paragraph.glyphs;
    const cluster = glyphs[at.place.glyph].cluster;
    var x0_64: i32 = glyphs[at.place.glyph].x_64;
    var x1_64: i32 = x0_64;
    for (f.paragraph.runs[l.run_start..l.run_end]) |run| {
        if (at.place.glyph >= run.glyph_end or run.glyph_start >= l.glyph_end) continue;
        var g = @max(run.glyph_start, at.place.glyph);
        while (g < run.glyph_end and glyphs[g].cluster == cluster) : (g += 1) {
            const right_64 = if (g + 1 < run.glyph_end) glyphs[g + 1].x_64 else run.x_64 + run.width_64;
            x0_64 = @min(x0_64, glyphs[g].x_64);
            x1_64 = @max(x1_64, right_64);
        }
        if (g < run.glyph_end) break; // The next cluster starts in this run.
    }
    const height_64 = l.area_bottom_64 - l.area_top_64;
    if (x1_64 - x0_64 < @divTrunc(height_64, 4) or f.isBreak(cluster)) x1_64 = x0_64 + @divTrunc(height_64, 2);
    assert(x1_64 > x0_64 or height_64 <= 1);
    return .{ .x0_64 = x0_64, .x1_64 = x1_64, .top_64 = l.area_top_64, .bottom_64 = l.area_bottom_64, .line = at.place.line };
}

/// The byte after `pos`'s cluster: the next cluster's first byte in glyph order, else the text's
/// end (left to right only, as the motions). A visual selection takes the caret's cluster whole.
pub fn clusterEnd(document: *const Document, pos: Pos) u32 {
    const at = placeOf(document, pos);
    const glyphs = at.f.paragraph.glyphs;
    const cluster = glyphs[at.place.glyph].cluster;
    for (glyphs[at.place.glyph + 1 ..]) |glyph| {
        if (glyph.cluster > cluster) return glyph.cluster;
    }
    return @intCast(at.f.bytes.len);
}

/// The first byte of `pos`'s rendered line (`V` widens a selection to whole lines).
pub fn lineStart(document: *const Document, pos: Pos) u32 {
    const at = placeOf(document, pos);
    return at.f.line(at.place.line).byte_start;
}

/// `pos`'s line box, from the document's content top (where the view must show it).
pub fn lineSpan(document: *const Document, pos: Pos) Span {
    const at = placeOf(document, pos);
    const l = at.f.line(at.place.line);
    const top_64 = textTop(document, pos.text) + l.top_64;
    return .{ .top_64 = top_64, .bottom_64 = top_64 + l.height_64 };
}

/// Text `index`'s origin, from the document's content top.
pub fn textTop(document: *const Document, index: u32) i32 {
    const laid = document.laid[laidOfText(document, index)];
    return laid.top_64 + document.texts[index].y_64;
}

/// `pos`'s cell's left edge on screen, from the content box's left (a scrolled container's offset
/// taken off): what `j`/`k` keep (Vim's curswant).
pub fn screenX(document: *const Document, pos: Pos, scrolls: []const ClipScroll) i32 {
    const t = document.texts[pos.text];
    return t.x_64 + cell(document, pos).x0_64 - ClipScroll.offsetOf(scrolls, t.clip);
}

/// The top-level block (`Document.laid` index) holding text `index`.
pub fn laidOfText(document: *const Document, index: u32) u32 {
    assert(index < document.counts.texts);
    var low: u32 = 0;
    var high: u32 = document.laid_count;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (document.laid[mid].to.texts <= index) low = mid + 1 else high = mid;
    }
    assert(low < document.laid_count and document.laid[low].from.texts <= index);
    return low;
}

/// The first stop at or below content y `top_64` and above `bottom_64` (`v`: the first visible
/// word, its line's first non-blank). Null if no line starts in that band.
pub fn firstVisible(document: *const Document, top_64: i32, bottom_64: i32) ?Pos {
    var laid_index = document.firstBelow(top_64);
    while (laid_index < document.laid_count) : (laid_index += 1) {
        const laid = document.laid[laid_index];
        if (laid.top_64 >= bottom_64) return null;
        var index = laid.from.texts;
        while (index < laid.to.texts) : (index += 1) {
            if (!hasStops(document, index)) continue;
            const f: Fragment = .of(document, index);
            const y_64 = laid.top_64 + document.texts[index].y_64;
            for (f.paragraph.lines, 0..) |l, line_index| {
                if (y_64 + l.top_64 < top_64) continue;
                if (y_64 + l.top_64 >= bottom_64) break;
                const g = f.firstStopIn(l) orelse continue;
                return lineEdge(document, posOf(index, f, .{ .line = @intCast(line_index), .glyph = g }), .first_char);
            }
        }
    }
    return null;
}

/// `j` (`down`) or `k`: the stop nearest screen x `want_x_64` on the nearest rendered line below
/// (above) `pos`'s, in any text but one beside `pos`'s (see the file comment). Null: none.
pub fn vertical(document: *const Document, pos: Pos, want_x_64: i32, down: bool, scrolls: []const ClipScroll) ?Pos {
    const current = lineSpan(document, pos);
    const own_laid = laidOfText(document, pos.text);
    const own = boxSpan(document, own_laid, pos.text);
    var best: ?Candidate = null;
    var laid_index = own_laid;
    while (true) {
        scanBlock(document, laid_index, pos, current, own, want_x_64, down, scrolls, &best);
        if (best != null) break; // Blocks are stacked: a later one's lines are all farther.
        if (down) {
            laid_index += 1;
            if (laid_index >= document.laid_count) break;
        } else {
            if (laid_index == 0) break;
            laid_index -= 1;
        }
    }
    const found = best orelse return null;
    return nearestOnLine(document, found.text, found.line, want_x_64, scrolls);
}

const Candidate = struct { text: u32, line: u32, edge_64: i32, distance_64: i32 };

/// The vertical extent of the box owning text `index` (its block's), from the content top.
fn boxSpan(document: *const Document, laid_index: u32, index: u32) Span {
    const laid = document.laid[laid_index];
    for (document.boxes[laid.from.boxes..laid.to.boxes]) |box| {
        if (box.text == index) return .{ .top_64 = laid.top_64 + box.y_64, .bottom_64 = laid.top_64 + box.y_64 + box.height_64 };
    }
    const top_64 = textTop(document, index); // A text without a box (none but markers): its own lines.
    return .{ .top_64 = top_64, .bottom_64 = top_64 + document.texts[index].height_64 };
}

fn scanBlock(document: *const Document, laid_index: u32, pos: Pos, current: Span, own: Span, want_x_64: i32, down: bool, scrolls: []const ClipScroll, best: *?Candidate) void {
    const laid = document.laid[laid_index];
    var index = laid.from.texts;
    while (index < laid.to.texts) : (index += 1) {
        if (!hasStops(document, index)) continue;
        if (index != pos.text) {
            const span = boxSpan(document, laid_index, index);
            if (span.top_64 < own.bottom_64 and span.bottom_64 > own.top_64) continue; // Beside it.
        }
        const t = document.texts[index];
        const f: Fragment = .of(document, index);
        const y_64 = laid.top_64 + t.y_64;
        const dx_64 = t.x_64 - ClipScroll.offsetOf(scrolls, t.clip);
        for (f.paragraph.lines, 0..) |l, line_index| {
            if (l.glyph_end == l.glyph_start) continue;
            const top_64 = y_64 + l.top_64;
            const bottom_64 = top_64 + l.height_64;
            if (down and top_64 < current.bottom_64) continue;
            if (!down and bottom_64 > current.top_64) continue;
            const edge_64 = if (down) top_64 else -bottom_64; // Smaller is nearer.
            const x0_64 = dx_64 + l.x_64;
            const x1_64 = x0_64 + l.width_64;
            const distance_64 = if (want_x_64 < x0_64) x0_64 - want_x_64 else if (want_x_64 > x1_64) want_x_64 - x1_64 else 0;
            const candidate: Candidate = .{ .text = index, .line = @intCast(line_index), .edge_64 = edge_64, .distance_64 = distance_64 };
            if (best.* == null or better(candidate, best.*.?)) best.* = candidate;
        }
    }
}

/// The nearer line wins; lines level with each other (≤ 1 px apart: cells of one row), the one
/// nearer the wanted x.
fn better(a: Candidate, b: Candidate) bool {
    if (@abs(a.edge_64 - b.edge_64) > 64) return a.edge_64 < b.edge_64;
    return a.distance_64 < b.distance_64;
}

fn nearestOnLine(document: *const Document, index: u32, line_index: u32, want_x_64: i32, scrolls: []const ClipScroll) Pos {
    const f: Fragment = .of(document, index);
    const l = f.line(line_index);
    const t = document.texts[index];
    const dx_64 = t.x_64 - ClipScroll.offsetOf(scrolls, t.clip);
    var best: ?u32 = null;
    var best_distance: i64 = std.math.maxInt(i64);
    var g = l.glyph_start;
    while (g < l.glyph_end) : (g += 1) {
        if (!f.isStop(l, g)) continue;
        const x_64 = dx_64 + f.paragraph.glyphs[g].x_64;
        // The stop whose cell holds the x: the last one starting at or before it.
        const distance: i64 = if (x_64 <= want_x_64) want_x_64 - x_64 else @as(i64, x_64 - want_x_64) + (1 << 40);
        if (distance < best_distance) {
            best = g;
            best_distance = distance;
        }
    }
    return posOf(index, f, .{ .line = line_index, .glyph = best.? }); // The line has glyphs.
}

// Word motions ------------------------------------------------------------------------------

/// Vim's character classes (`utf_class`), abridged: 0 blank, 1 punctuation, 2 word, and a class
/// of their own for CJK scripts (a run of one script is one word) and emoji. `W` words: blank or not.
pub fn classOf(cp: u21) u32 {
    if (cp < 0x80) {
        if (cp == ' ' or cp == '\t' or cp == '\n' or cp == '\r' or cp == 0x0c) return 0;
        if ((cp >= '0' and cp <= '9') or (cp >= 'a' and cp <= 'z') or (cp >= 'A' and cp <= 'Z') or cp == '_') return 2;
        return 1;
    }
    return switch (cp) {
        0xa0, 0x1680, 0x2000...0x200b, 0x202f, 0x205f, 0x3000, 0xfeff => 0,
        0xa1...0xbf, 0xd7, 0xf7, 0x2010...0x2027, 0x2030...0x205e, 0x2190...0x2bff, 0x3001...0x3020, 0xff01...0xff0f, 0xff1a...0xff20, 0xff3b...0xff40, 0xff5b...0xff65 => 1,
        0x3040...0x309f => 0x3040, // Hiragana
        0x30a0...0x30ff => 0x30a0, // Katakana
        0x3400...0x4dbf, 0x4e00...0x9fff, 0xf900...0xfaff, 0x20000...0x3ffff => 0x4e00, // Han
        0xac00...0xd7a3 => 0xac00, // Hangul syllables
        0x1f000...0x1faff => 3, // Emoji
        else => 2,
    };
}

pub const WordMotion = enum { next, previous, end };

/// `w` `b` `e` (`big`: `W` `B` `E`), `count` times, from `pos`.
pub fn word(document: *const Document, pos: Pos, motion: WordMotion, big: bool, count: u32) Pos {
    var at: Cursor = .{ .document = document, .text = pos.text, .byte = pos.byte, .big = big };
    var left = count;
    while (left > 0) : (left -= 1) {
        const moved = switch (motion) {
            .next => at.wordNext(),
            .previous => at.wordPrevious(),
            .end => at.wordEnd(),
        };
        if (!moved) break;
    }
    return snap(document, .{ .text = at.text, .byte = at.byte }).?;
}

/// A byte position walked over the texts with stops; a text's edge is a blank between texts.
const Cursor = struct {
    document: *const Document,
    text: u32,
    byte: u32,
    big: bool,

    fn bytes(c: *const Cursor) []const u8 {
        return c.document.textBytes(c.text);
    }

    fn class(c: *const Cursor) u32 {
        const b = c.bytes();
        if (c.byte >= b.len) return 0;
        const cls = classOf(decode(b, c.byte).cp);
        return if (c.big and cls != 0) 1 else cls;
    }

    /// One character forward, into the next text past the end. False at the document's end.
    fn forward(c: *Cursor) bool {
        const b = c.bytes();
        if (c.byte < b.len) {
            const next = c.byte + decode(b, c.byte).len;
            if (next < b.len) {
                c.byte = next;
                return true;
            }
        }
        const index = nextText(c.document, c.text, true) orelse return false;
        c.text = index;
        c.byte = 0;
        return true;
    }

    /// One character back, into the previous text past the start. False at the document's start.
    fn backward(c: *Cursor) bool {
        if (c.byte > 0) {
            c.byte = previousStart(c.bytes(), c.byte);
            return true;
        }
        const index = nextText(c.document, c.text, false) orelse return false;
        c.text = index;
        const b = c.bytes();
        c.byte = if (b.len == 0) 0 else previousStart(b, @intCast(b.len));
        return true;
    }

    /// Whether the next character (in this text) is of class `cls`.
    fn nextIs(c: *const Cursor, cls: u32) bool {
        const b = c.bytes();
        if (c.byte >= b.len) return false;
        const next = c.byte + decode(b, c.byte).len;
        if (next >= b.len) return false;
        var probe = c.*;
        probe.byte = next;
        return probe.class() == cls;
    }

    fn previousIs(c: *const Cursor, cls: u32) bool {
        if (c.byte == 0) return false;
        var probe = c.*;
        probe.byte = previousStart(c.bytes(), c.byte);
        return probe.class() == cls;
    }

    /// Vim's `w`: past the current word, then past blanks (a text's edge is one).
    fn wordNext(c: *Cursor) bool {
        const cls = c.class();
        if (cls != 0) {
            while (c.nextIs(cls)) _ = c.forward();
        }
        if (!c.forward()) return false;
        while (c.class() == 0) {
            if (!c.forward()) return true; // Blanks to the end: stay on the last.
        }
        return true;
    }

    /// Vim's `e`: one forward, past blanks, then to the end of that word.
    fn wordEnd(c: *Cursor) bool {
        if (!c.forward()) return false;
        while (c.class() == 0) {
            if (!c.forward()) return true;
        }
        const cls = c.class();
        while (c.nextIs(cls)) _ = c.forward();
        return true;
    }

    /// Vim's `b`: one back, past blanks, then to the start of that word.
    fn wordPrevious(c: *Cursor) bool {
        if (!c.backward()) return false;
        while (c.class() == 0) {
            if (!c.backward()) return true;
        }
        const cls = c.class();
        while (c.previousIs(cls)) _ = c.backward();
        return true;
    }
};

const Decoded = struct { cp: u21, len: u32 };

/// The codepoint at `index` (a malformed byte stands for itself, one byte long).
fn decode(bytes: []const u8, index: usize) Decoded {
    assert(index < bytes.len);
    const len = std.unicode.utf8ByteSequenceLength(bytes[index]) catch return .{ .cp = bytes[index], .len = 1 };
    if (index + len > bytes.len) return .{ .cp = bytes[index], .len = 1 };
    const cp = std.unicode.utf8Decode(bytes[index..][0..len]) catch return .{ .cp = bytes[index], .len = 1 };
    return .{ .cp = cp, .len = len };
}

/// The start of the character before byte `index` (> 0): back over continuation bytes, at most 3.
fn previousStart(bytes: []const u8, index: u32) u32 {
    assert(index > 0 and index <= bytes.len);
    var start = index - 1;
    var steps: u32 = 0;
    while (start > 0 and steps < 3 and bytes[start] & 0xc0 == 0x80) : (steps += 1) start -= 1;
    // A lead byte that doesn't reach `index` exactly means malformed bytes: step one byte.
    if (decode(bytes, start).len != index - start) return index - 1;
    return start;
}

test classOf {
    try std.testing.expectEqual(@as(u32, 0), classOf(' '));
    try std.testing.expectEqual(@as(u32, 2), classOf('a'));
    try std.testing.expectEqual(@as(u32, 2), classOf('_'));
    try std.testing.expectEqual(@as(u32, 1), classOf('.'));
    try std.testing.expectEqual(@as(u32, 2), classOf(0xe9)); // é
    try std.testing.expectEqual(@as(u32, 1), classOf(0x2014)); // —
    try std.testing.expectEqual(@as(u32, 0), classOf(0xa0)); // NBSP
    try std.testing.expectEqual(@as(u32, 0x4e00), classOf(0x65e5)); // 日
    try std.testing.expectEqual(@as(u32, 0x3040), classOf(0x3042)); // あ
    try std.testing.expectEqual(@as(u32, 3), classOf(0x1f600));
}

test previousStart {
    const bytes = "aé日\xff";
    try std.testing.expectEqual(@as(u32, 6), previousStart(bytes, 7)); // the malformed byte
    try std.testing.expectEqual(@as(u32, 3), previousStart(bytes, 6)); // 日
    try std.testing.expectEqual(@as(u32, 1), previousStart(bytes, 3)); // é
    try std.testing.expectEqual(@as(u32, 0), previousStart(bytes, 1));
    try std.testing.expectEqual(@as(u32, 1), previousStart("a\x80", 2)); // a stray continuation byte
}
