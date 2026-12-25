//! Incremental reparse (M3 task 6b, ADR-044): re-parse only the top-level blocks an edit touched
//! and splice their IR between the previous version's unchanged ones, instead of parsing the
//! whole document again. The result must be exactly what a full parse gives (the differential
//! test in `incremental_test.zig` checks it over random edits of every fixture). When that can't
//! be guaranteed cheaply, `reparse` says why and the caller parses in full.
//!
//! How: the common prefix and suffix of the old and new text bound the edit. The *window* is the
//! run of whole top-level blocks around it, cut at line starts where a parse starting fresh gives
//! what the full parse gives (`Window.settle`: the safety rules). The window's new text is parsed
//! alone (`bridge.buildPart`), its blocks and table entries replace the old window's, and the
//! suffix's indices and source offsets move by the differences. Keys and passes then run over the
//! whole document (`bridge.finish`), as after a full parse.
//!
//! Link reference definitions are global: the window is parsed after a *prelude* that defines
//! every one of them again, from the copy cmark itself made of its reference map on the last full
//! parse (`mdr_refs`, `Doc.definitions`; the user's choice after the live bench typed into a
//! paragraph with a reference link). Editing a definition (`]:` in the old or new window) or
//! anything near footnotes (`[^`) means a full parse; so does a document where cmark may have
//! refused a reference (its expansion cap), and, as a backstop, a window whose parse still leaves
//! a literal `]` in text while that cap could differ.
//!
//! Estimate (200 KB, one paragraph edited, warm): diff 2 × 200 KB at ≥ 8 B/cycle ≈ 10 µs; a
//! 1 KB window parsed ≈ 25 µs; strings copied ≈ 200 KB memcpy ≈ 20 µs; tables (≈ 10k blocks,
//! 20k runs, ≈ 0.6 MB) copied and the suffix shifted ≈ 0.1–0.2 ms; keys over 200 KB ≈ 30 µs;
//! passes (slugs) ≈ 20 µs. Total ≈ 0.3 ms against 5.3 ms for a full parse.
//!
//! Memory: every table is rebuilt in `ir_arena`; the window's own IR (also in `ir_arena`) is
//! garbage until the generation resets. The old strings arena is copied whole, so a replaced
//! block's strings stay as garbage; `Doc.strings_full_bytes` bounds it (a full parse past 2×).
const std = @import("std");
const core = @import("core");
const limits = @import("limits");
const cmark = @import("cmark.zig");
const ir = @import("ir.zig");
const bridge = @import("bridge.zig");
const frontmatter = @import("frontmatter.zig");
const passes = @import("passes.zig");

const BoundedArena = core.BoundedArena;
const assert = std.debug.assert;
const none = ir.none;

pub const Error = bridge.Error;

/// Why a full parse is needed instead.
pub const Fallback = enum {
    /// The strings arena holds more than twice a full parse's strings (garbage from splices).
    strings,
    /// The document has raw HTML, or the window does: an HTML element can nest across the
    /// window's cut (`<details>` in one block, Markdown inside, `</details>` in another), which a
    /// window parse can't see whole (M5 task 4).
    html,
    /// The window touches a link reference definition (`]:`) or a footnote (`[^`), a footnote
    /// definition sits next to it, the document's definitions are incomplete (cmark may have
    /// refused a reference), or their prelude is over `prelude_bytes_max`.
    definitions,
    /// The window's parse left a literal `]` in its text while the prelude has definitions: cmark
    /// caps reference expansion per parse, so a window could resolve what the document didn't.
    reference,
    /// No safe cut within `rounds_max` extensions of the window.
    cut,
    /// The window is over half the document: the full parse costs about the same.
    large,
    /// The edit touches or could change leading YAML frontmatter; a full parse rebuilds it.
    frontmatter,
};

pub const Outcome = union(enum) {
    spliced: ir.Doc,
    full: Fallback,
};

const rounds_max = limits.reparse_rounds_max;
const strings_slack_bytes = limits.reparse_strings_slack_bytes;
const prelude_bytes_max = limits.reparse_prelude_bytes_max;

/// Builds the IR of `source` from `old` (the previous version's IR, only read) and a parse of the
/// edited blocks. On `.spliced` the IR is in `ir_arena` and `strings` (both empty on entry); on
/// `.full` they hold garbage the caller resets before a full parse. `parse_arena` holds the
/// window's cmark tree (the caller resets it).
pub fn reparse(io: std.Io, parse_arena: *BoundedArena, ir_arena: *BoundedArena, strings: *BoundedArena, old: *const ir.Doc, source: []const u8) Error!Outcome {
    assert(ir_arena.usedBytes() == 0 and strings.usedBytes() == 0);
    assert(old.blocks.len > 0 and old.blocks.items(.kind)[0] == .document);
    if (old.strings.usedBytes() > 2 * old.strings_full_bytes + strings_slack_bytes) return .{ .full = .strings };
    if (source.len > limits.doc_bytes_max) return error.DocumentTooComplex;
    const prefix = commonPrefix(old.source, source);
    const suffix = commonSuffix(old.source[prefix..], source[prefix..]);
    var window: Window = .init(old, source, prefix, old.source.len - suffix);
    const first_top: u32 = if (old.tops.items.len > 0) old.tops.items[0].block else ir.none;
    if (first_top != ir.none and old.blocks.items(.kind)[first_top] == .front_matter and
        window.start < old.blocks.items(.src_end)[first_top]) return .{ .full = .frontmatter };
    if (window.start == 0 and frontmatter.startsWithDelimiter(source)) return .{ .full = .frontmatter };
    if (hasHtmlTag(source[window.start..window.newEnd()])) return .{ .full = .html };
    if (!old.definitions_complete) return .{ .full = .definitions };
    const prelude = try writePrelude(old, parse_arena) orelse return .{ .full = .definitions };

    // Old strings first, at the same offsets: every reference the unchanged blocks hold stays valid.
    const old_strings = old.strings.memory[0..old.strings.usedBytes()];
    const copy = strings.alloc(old_strings.len, .@"1") catch return error.ArenaCapacity;
    assert(old_strings.len == 0 or copy.ptr == strings.memory.ptr);
    @memcpy(copy, old_strings);

    var round: u32 = 0;
    const part = while (true) : (round += 1) {
        if (round == rounds_max) return .{ .full = .cut };
        if (!window.settle()) continue;
        if (window.fallback()) |reason| return .{ .full = reason };
        // The prelude, then the window's text: one parse, whose blocks all come from the window.
        const text = parse_arena.allocSlice(u8, prelude.len + window.newText().len) catch return error.ArenaCapacity;
        @memcpy(text[0..prelude.len], prelude);
        @memcpy(text[prelude.len..], window.newText());
        const tree = try cmark.parse(io, parse_arena, text);
        var part = try bridge.buildPart(ir_arena, strings, text, tree, .{});
        if (part.tops.items.len > 0 and part.blocks.items(.src_start)[part.tops.items[0].block] < prelude.len) {
            return .{ .full = .definitions }; // a definition didn't read back as one (never seen)
        }
        if (window.end < old.source.len and !closedAtEnd(&part)) {
            window.extendEnd(); // its last block could take in the next one: parse a larger window
            continue;
        }
        if (window.start > 0 and startsUnknown(&part)) {
            window.extendStart(); // its first block has no position: it goes after the one before
            continue;
        }
        break part;
    };
    if (old.definitions.items.len > 0 and leavesBracket(&part)) return .{ .full = .reference };
    var doc = try splice(old, &part, &window, @intCast(prelude.len), ir_arena, strings);
    errdefer doc.deinit();
    const window_tops: [2]u32 = .{ window.first, window.first + @as(u32, @intCast(part.tops.items.len)) };
    try bridge.finishSpliced(&doc, window_tops, old.defs_hash);
    doc.strings_full_bytes = old.strings_full_bytes;
    return .{ .spliced = doc };
}

/// The top-level blocks re-parsed: `[first, after)` of the old document's regular top-level blocks
/// (`tops`, the footnotes section left out), and the old source `[start, end)` they span, cut at
/// line starts. The new text of the window is `[start, end + delta)`.
const Window = struct {
    old: *const ir.Doc,
    source: []const u8,
    /// Top-level blocks before the footnotes section (if any): the ones with a place in the text.
    regular: u32,
    first: u32,
    after: u32,
    start: u32,
    end: u32,

    /// The smallest window around the old bytes `[changed_start, changed_end)` (the rest is the
    /// common prefix and suffix): from the line start of the last block starting at or before the
    /// edit, to the line start of the first block starting after it.
    fn init(old: *const ir.Doc, source: []const u8, changed_start: usize, changed_end: usize) Window {
        assert(changed_start <= changed_end and changed_end <= old.source.len);
        const tops = old.tops.items;
        const kinds = old.blocks.items(.kind);
        const regular: u32 = @intCast(if (tops.len > 0 and kinds[tops[tops.len - 1].block] == .footnotes) tops.len - 1 else tops.len);
        var window: Window = .{ .old = old, .source = source, .regular = regular, .first = 0, .after = 0, .start = 0, .end = 0 };
        // Line starts of the blocks' starts increase with them: binary searches.
        var low: u32 = 0;
        var high: u32 = regular;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (window.topLine(middle) <= changed_start) low = middle + 1 else high = middle;
        }
        window.first = low -| 1; // the last one at or before the edit (or the first block)
        window.start = if (low == 0) 0 else window.topLine(window.first);
        high = regular;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (window.topLine(middle) <= changed_end) low = middle + 1 else high = middle;
        }
        window.after = low;
        window.end = window.lineAfter();
        assert(window.start <= changed_start and (window.end > changed_end or window.end == old.source.len));
        return window;
    }

    /// The safety rules (ADR-044). One round: moves each cut that isn't safe out by a block and
    /// returns false, or returns true when both are. A cut is safe when a parse starting there
    /// fresh sees what the full parse sees there:
    /// - a blank line ends the text before it (paragraphs, quotes, tables and HTML blocks of
    ///   types 6–7 close at one: no lazy continuation, setext underline or table body across it);
    /// - the block before the window can't take in what follows the blank line: not a list (a
    ///   next item or indented text continues it), not indented code (it spans blank lines);
    /// - the cut doesn't split a CRLF (the window's first line would gain a line).
    /// The window's own last block is checked after its parse (`closedAtEnd`), and footnote
    /// definitions, which have no place among `tops`, by `fallback`.
    fn settle(window: *Window) bool {
        const old = window.old.source;
        var safe = true;
        if (window.start > 0) {
            // The new text can end exactly at the cut (its last block deleted after a lone `\r`).
            const crlf_split = old[window.start - 1] == '\r' and window.start < window.source.len and
                window.source[window.start] == '\n';
            const before_absorbs = window.first > 0 and window.absorbs(window.first - 1);
            const start_unknown = window.unknown(window.first) or (window.first > 0 and window.unknown(window.first - 1));
            if (!blankBefore(old, window.start) or crlf_split or before_absorbs or start_unknown) {
                window.extendStart();
                safe = false;
            }
        }
        const end_unknown = window.end < old.len and (window.unknown(window.after) or (window.after > 0 and window.unknown(window.after - 1)));
        if (window.end < old.len and (!blankBefore(window.source, window.newEnd()) or end_unknown)) {
            window.extendEnd();
            safe = false;
        }
        return safe;
    }

    /// Top-level block `top` has no position of its own (a paragraph a table interrupted), so
    /// neither it nor its neighbours' starts can be cut at (the table's start is the paragraph's).
    fn unknown(window: *const Window, top: u32) bool {
        if (top >= window.regular) return false;
        return window.old.blocks.items(.pos_unknown)[window.old.tops.items[top].block];
    }

    /// Can top-level block `top` (before the window) continue into the window's first line?
    fn absorbs(window: *const Window, top: u32) bool {
        assert(top < window.regular);
        const old = window.old;
        const block = old.blocks.get(old.tops.items[top].block);
        return switch (block.kind) {
            .list => true,
            .code => !old.codes.items(.fenced)[block.attr],
            else => false,
        };
    }

    /// Takes in the block before the window, or the gap before the first block.
    fn extendStart(window: *Window) void {
        assert(window.start > 0 and window.start == window.topLine(window.first));
        if (window.first > 0) {
            window.first -= 1;
            window.start = window.topLine(window.first);
        } else window.start = 0;
    }

    fn extendEnd(window: *Window) void {
        assert(window.end < window.old.source.len);
        window.after += 1;
        window.end = window.lineAfter();
    }

    /// A reason to parse in full instead, for a settled window.
    fn fallback(window: *const Window) ?Fallback {
        const old_text = window.old.source[window.start..window.end];
        const new_text = window.newText();
        for ([2][]const u8{ old_text, new_text }) |text| {
            if (std.mem.find(u8, text, "]:") != null or std.mem.find(u8, text, "[^") != null) return .definitions;
        }
        // A footnote definition in the gap before the window could take in its first line, and
        // one between the window's blocks is in its text (`[^`) already.
        const old = window.old;
        const gap_start: u32 = if (window.first == 0) 0 else old.blocks.items(.src_end)[old.tops.items[window.first - 1].block];
        for (old.footnote_defs.items(.block)) |block| {
            const range = old.blocks.get(block);
            if (range.src_end >= gap_start and range.src_start <= window.end) return .definitions;
        }
        // cmark drops a byte order mark at the start of the document only.
        if (window.start > 0 and std.mem.startsWith(u8, new_text, "\u{FEFF}")) return .cut;
        if (new_text.len * 2 > window.source.len) return .large;
        return null;
    }

    fn newEnd(window: *const Window) u32 {
        const end: i64 = @as(i64, window.end) + @as(i64, @intCast(window.source.len)) - @as(i64, @intCast(window.old.source.len));
        assert(end >= window.start and end <= window.source.len);
        return @intCast(end);
    }

    fn newText(window: *const Window) []const u8 {
        return window.source[window.start..window.newEnd()];
    }

    /// The line start of regular top-level block `top`'s first line.
    fn topLine(window: *const Window, top: u32) u32 {
        assert(top < window.regular);
        const old = window.old;
        const start = old.blocks.items(.src_start)[old.tops.items[top].block];
        const lines = old.line_starts.items;
        const at = std.sort.upperBound(u32, lines, start, orderU32);
        assert(at > 0); // line_starts[0] == 0
        return lines[at - 1];
    }

    /// Where the window ends: the line start of the first block after it, or the source's end.
    fn lineAfter(window: *const Window) u32 {
        return if (window.after < window.regular) window.topLine(window.after) else @intCast(window.old.source.len);
    }
};

/// The definitions as Markdown that defines them again: `[label]: <url> "title"` lines, then a
/// blank line (empty without definitions), in the parse arena. Null past `prelude_bytes_max`.
/// cmark unescapes a destination or title by decoding entities, then backslash escapes
/// (`cmark_clean_url`/`_title`), so the special bytes are written as entities and no backslash
/// at all: `&` `&amp;`, `<` `&lt;`, `>` `&gt;`, `"` `&quot;`, and `\` `&#92;&#92;` (the second step
/// turns that `\\` into one). A backslash would meet a cmark scanner quirk: its title pattern lets
/// `\` match as a plain byte too, and the longest match runs a title ending in `\\"` on to a later
/// line's `"` (found by the round-trip test). The label is cmark's normalized one, which
/// normalizes to itself.
fn writePrelude(old: *const ir.Doc, arena: *BoundedArena) Error!?[]const u8 {
    if (old.definitions.items.len == 0) return "";
    var size: usize = 1;
    // `[` `]: <` `>` ` "` `"` `\n` = 9 bytes, and every escaped byte at most 10 (`&#92;&#92;`).
    for (old.definitions.items) |d| size += d.label.len + 10 * (d.url.len + d.title.len) + 9;
    if (size > prelude_bytes_max) return null;
    const buffer = arena.allocSlice(u8, size) catch return error.ArenaCapacity;
    var writer: std.Io.Writer = .fixed(buffer);
    for (old.definitions.items) |d| {
        writer.print("[{s}]: <", .{old.str(d.label.start, d.label.len)}) catch unreachable; // sized above
        writeEscaped(&writer, old.str(d.url.start, d.url.len)) catch unreachable;
        writer.writeByte('>') catch unreachable;
        if (d.title.len > 0) {
            writer.writeAll(" \"") catch unreachable;
            writeEscaped(&writer, old.str(d.title.start, d.title.len)) catch unreachable;
            writer.writeByte('"') catch unreachable;
        }
        writer.writeByte('\n') catch unreachable;
    }
    writer.writeByte('\n') catch unreachable;
    return writer.buffered();
}

fn writeEscaped(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    for (text) |byte| switch (byte) {
        '&' => try writer.writeAll("&amp;"),
        '<' => try writer.writeAll("&lt;"),
        '>' => try writer.writeAll("&gt;"),
        '"' => try writer.writeAll("&quot;"),
        '\\' => try writer.writeAll("&#92;&#92;"),
        else => try writer.writeByte(byte),
    };
}

/// Is the line before line start `at` blank (spaces and tabs only)?
fn blankBefore(text: []const u8, at: u32) bool {
    assert(at > 0 and at <= text.len);
    var i: usize = at - 1;
    assert(text[i] == '\n' or text[i] == '\r');
    if (text[i] == '\n' and i > 0 and text[i - 1] == '\r') i -= 1;
    while (i > 0) {
        i -= 1;
        switch (text[i]) {
            ' ', '\t' => {},
            '\n', '\r' => return true,
            else => return false,
        }
    }
    return true;
}

/// After the window's parse: is its last block closed, so the next block starts fresh? Not a
/// list (a next item or indented text joins it), not indented code (it spans blank lines), not a
/// fence without its closing fence, not an HTML block of types 1–5 without its end marker (those
/// run until it, across blank lines).
fn closedAtEnd(part: *const ir.Doc) bool {
    const tops = part.tops.items;
    if (tops.len == 0) return true;
    const block = part.blocks.get(tops[tops.len - 1].block);
    if (block.pos_unknown) return false;
    const text = part.source[block.src_start..block.src_end];
    return switch (block.kind) {
        .list, .footnotes => false,
        .code => part.codes.items(.fenced)[block.attr] and fenceClosed(text),
        .html => htmlClosed(text),
        else => true,
    };
}

/// Whether `text` holds an HTML tag (`<` then a letter or `/`): the conservative test that keeps
/// a window parse from splitting an element's nesting (M5 task 4).
fn hasHtmlTag(text: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, i, '<')) |at| {
        if (at + 1 < text.len) {
            const next = text[at + 1];
            if (std.ascii.isAlphabetic(next) or next == '/' or next == '!') return true;
        }
        i = at + 1;
    }
    return false;
}

/// After the window's parse: does its first block lack a position? Its place is then the end of
/// the block before it, outside the window (`Block.pos_unknown`).
fn startsUnknown(part: *const ir.Doc) bool {
    const tops = part.tops.items;
    return tops.len > 0 and part.blocks.items(.pos_unknown)[tops[0].block];
}

/// A fenced code block's text: is its last line a closing fence (≤ 3 spaces, at least as many of
/// the opening fence's character, then spaces or tabs only)?
fn fenceClosed(text: []const u8) bool {
    const open = std.mem.trimStart(u8, text, " ");
    assert(open.len >= 3 and (open[0] == '`' or open[0] == '~'));
    const char = open[0];
    const open_len = std.mem.findNone(u8, open, &.{char}) orelse open.len;
    const last_break = std.mem.findLastAny(u8, text, "\r\n") orelse return false; // the opening line alone
    const last = text[last_break + 1 ..];
    const indent = std.mem.findNone(u8, last, " ") orelse last.len;
    if (indent > 3) return false;
    const fence_len = std.mem.findNone(u8, last[indent..], &.{char}) orelse last.len - indent;
    if (fence_len < open_len) return false;
    return std.mem.trim(u8, last[indent + fence_len ..], " \t").len == 0;
}

/// An HTML block's text: closed unless it is of types 1–5 (CommonMark 4.6) and its end marker
/// is missing. Types 6–7 end at a blank line, which the window's text ends with.
fn htmlClosed(text: []const u8) bool {
    const start = std.mem.trimStart(u8, text, " ");
    const Kind = struct { open: []const u8, close: []const u8 };
    const kinds = [_]Kind{
        .{ .open = "<!--", .close = "-->" },
        .{ .open = "<?", .close = "?>" },
        .{ .open = "<![CDATA[", .close = "]]>" },
    };
    for (kinds) |kind| {
        if (std.mem.startsWith(u8, start, kind.open)) return std.mem.findPos(u8, start, kind.open.len, kind.close) != null;
    }
    if (start.len >= 3 and start[0] == '<' and start[1] == '!' and std.ascii.isAlphabetic(start[2])) {
        return std.mem.findScalarPos(u8, start, 2, '>') != null; // type 4
    }
    for ([_][]const u8{ "script", "pre", "style", "textarea" }) |tag| {
        if (start.len > tag.len + 1 and start[0] == '<' and std.ascii.startsWithIgnoreCase(start[1..], tag)) {
            const next = start[1 + tag.len];
            if (next != ' ' and next != '\t' and next != '>' and next != '\r' and next != '\n') continue;
            for ([_][]const u8{ "</script>", "</pre>", "</style>", "</textarea>" }) |close| {
                if (std.ascii.findIgnoreCase(start, close) != null) return true;
            }
            return false;
        }
    }
    return true;
}

/// Does the window's IR keep a literal `]` in text (not code)? An unresolved reference link
/// leaves its brackets as text, and a definition outside the window might resolve it.
/// Only inline content counts: code and HTML blocks hold theirs as one unstyled text run. An
/// alert's marker (`[!NOTE]`, still a text run before the passes) is left out too, so a
/// definition labelled like one (`[!note]: …`) is the one case this misses.
fn leavesBracket(part: *const ir.Doc) bool {
    const blocks = part.blocks.slice();
    const runs = part.runs.slice();
    for (blocks.items(.kind), blocks.items(.run_start), blocks.items(.run_len)) |kind, run_start, run_len| {
        if (kind != .paragraph and kind != .heading and kind != .cell) continue;
        for (run_start..run_start + run_len) |r| {
            const run_kind = runs.items(.kind)[r];
            if ((run_kind != .text and run_kind != .image) or runs.items(.style)[r].code) continue;
            const text = part.str(runs.items(.text_start)[r], runs.items(.text_len)[r]);
            if (std.mem.findScalar(u8, text, ']') == null) continue;
            if (run_kind == .text and passes.alertKind(text) != null) continue;
            return true;
        }
    }
    return false;
}

/// The new document: the old blocks and entries before the window, the window's, then the old
/// ones after it, with indices and source offsets moved.
fn splice(old: *const ir.Doc, part: *const ir.Doc, window: *const Window, prelude_len: u32, ir_arena: *BoundedArena, strings: *BoundedArena) Error!ir.Doc {
    const gpa = ir_arena.allocator();
    var doc: ir.Doc = .{ .source = window.source, .ir_arena = ir_arena, .strings = strings };
    errdefer doc.deinit();
    // The window itself holds no tag (that is a full parse), but the copied blocks may; keep the
    // flag conservative (a false positive costs one full parse, a false negative loses a table).
    doc.has_html = old.has_html or part.has_html;
    assert(part.footnote_defs.len == 0); // `[^` sends the window to a full parse
    assert(part.blocks.len >= 1 and part.blocks.items(.kind)[0] == .document);
    const tops = old.tops.items;
    const old_end = old.mark(@intCast(old.blocks.len));
    const from = if (window.first < tops.len) tops[window.first] else old_end;
    const to = if (window.after < tops.len) tops[window.after] else old_end;
    // A window block or entry at index i of `part` lands at i + `into`; a suffix one moves by
    // `by` (both wrap: a shift can be negative). The part's document block (0) is left out.
    var into = from;
    into.block = from.block -% 1;
    var by = add(part.mark(@intCast(part.blocks.len)), from);
    by.block -%= 1;
    inline for (@typeInfo(ir.TopMark).@"struct".field_names) |name| @field(by, name) -%= @field(to, name);
    const s: Shift = .{ .window = window, .prelude_len = prelude_len, .old_len = @intCast(old.source.len), .new_len = @intCast(window.source.len) };

    try spliceTable(ir.Block, gpa, &doc.blocks, &old.blocks, from.block, to.block, &part.blocks, 1);
    const mid_end: u32 = from.block + @as(u32, @intCast(part.blocks.len - 1));
    if (doc.blocks.len > limits.ir_blocks_max) return error.DocumentTooComplex;
    moveBlocks(&doc, from.block, mid_end, into, s, true);
    moveBlocks(&doc, mid_end, @intCast(doc.blocks.len), by, s, false);
    linkWindow(&doc, old, part, window, from.block, mid_end);

    try spliceTable(ir.Run, gpa, &doc.runs, &old.runs, from.runs, to.runs, &part.runs, 0);
    if (doc.runs.len > limits.ir_runs_max) return error.DocumentTooComplex;
    const mid_runs = from.runs + @as(u32, @intCast(part.runs.len));
    for (doc.runs.items(.kind), doc.runs.items(.link), 0..) |kind, *link, r| {
        if (r < from.runs or link.* == none) continue;
        // A footnote reference's link is its definition, which the footnote pass sets again.
        link.* = if (kind == .footnote_ref) none else link.* +% (if (r < mid_runs) into.links else by.links);
    }
    try spliceTable(ir.Link, gpa, &doc.links, &old.links, from.links, to.links, &part.links, 0);
    if (doc.links.len > limits.ir_links_max) return error.DocumentTooComplex;
    try spliceTable(ir.Image, gpa, &doc.images, &old.images, from.images, to.images, &part.images, 0);
    const mid_images = from.images + @as(u32, @intCast(part.images.len));
    for (doc.images.items(.run)[from.images..], doc.images.items(.src)[from.images..], doc.images.items(.sources_start)[from.images..], from.images..) |*run, *src, *sources_start, i| {
        const shift = if (i < mid_images) into else by;
        run.* +%= shift.runs;
        src.* +%= shift.links;
        if (doc.images.items(.sources_len)[i] > 0) sources_start.* +%= shift.image_sources;
    }
    try spliceTable(ir.Heading, gpa, &doc.headings, &old.headings, from.headings, to.headings, &part.headings, 0);
    if (doc.headings.len > limits.ir_headings_max) return error.DocumentTooComplex;
    const mid_headings = from.headings + @as(u32, @intCast(part.headings.len));
    for (doc.headings.items(.block)[from.headings..], from.headings..) |*block, i| {
        block.* +%= if (i < mid_headings) into.block else by.block;
    }
    try spliceTable(ir.ListAttr, gpa, &doc.lists, &old.lists, from.lists, to.lists, &part.lists, 0);
    try spliceTable(ir.CodeAttr, gpa, &doc.codes, &old.codes, from.codes, to.codes, &part.codes, 0);
    try spliceTable(ir.TableAttr, gpa, &doc.tables, &old.tables, from.tables, to.tables, &part.tables, 0);
    // Raw HTML's side tables: a copied `p`/`div`/`td` block's `attr` indexes `html_attrs`, and a
    // copied `<picture>` image's `sources_start` indexes `image_sources` (ADR-069).
    try spliceTable(ir.HtmlAttr, gpa, &doc.html_attrs, &old.html_attrs, from.html_attrs, to.html_attrs, &part.html_attrs, 0);
    try spliceTable(ir.ImageSource, gpa, &doc.image_sources, &old.image_sources, from.image_sources, to.image_sources, &part.image_sources, 0);
    const mid_sources = from.image_sources + @as(u32, @intCast(part.image_sources.len));
    for (doc.image_sources.items(.src)[from.image_sources..], from.image_sources..) |*src, i| {
        src.* +%= if (i < mid_sources) into.links else by.links;
    }
    const mid_tables = from.tables + @as(u32, @intCast(part.tables.len));
    for (doc.tables.items(.aligns_start)[from.tables..], from.tables..) |*start, i| {
        start.* +%= if (i < mid_tables) into.table_aligns else by.table_aligns;
    }
    try spliceTable(ir.FootnoteDef, gpa, &doc.footnote_defs, &old.footnote_defs, from.footnote_defs, to.footnote_defs, &part.footnote_defs, 0);
    for (doc.footnote_defs.items(.block)[from.footnote_defs..]) |*block| block.* +%= by.block;
    try spliceList(u8, gpa, &doc.table_aligns, old.table_aligns.items, from.table_aligns, to.table_aligns, part.table_aligns.items);
    try spliceLines(&doc, old, part, s);
    doc.blocks.items(.src_end)[0] = documentEnd(old, part, s, doc.line_starts.items);
    try spliceTops(&doc, old, part, window, into, by);
    // The definitions are the old ones (the window has none: `]:` means a full parse), and so
    // are their strings (the old arena was copied whole).
    try doc.definitions.appendSlice(gpa, old.definitions.items);
    doc.definitions_complete = old.definitions_complete;
    return doc;
}

/// How source offsets move: before the window they stay, inside it they come from the window's
/// parse (relative to its start), after it they move with the text's length.
const Shift = struct {
    window: *const Window,
    /// The window's parse began with the definitions' prelude: its offsets start past it.
    prelude_len: u32,
    old_len: u32,
    new_len: u32,

    fn inWindow(s: Shift, offset: u32) u32 {
        assert(offset >= s.prelude_len);
        return offset - s.prelude_len + s.window.start;
    }

    fn after(s: Shift, offset: u32) u32 {
        if (offset < s.window.end) {
            assert(offset <= s.window.start); // nothing outside the window points into it
            return offset;
        }
        return offset +% s.new_len -% s.old_len;
    }
};

fn add(a: ir.TopMark, b: ir.TopMark) ir.TopMark {
    var sum = a;
    inline for (@typeInfo(ir.TopMark).@"struct".field_names) |name| @field(sum, name) +%= @field(b, name);
    return sum;
}

/// Blocks `[lo, hi)` of the new document came from the window (`window`) or the suffix: their
/// indices into blocks and side tables move by `shift`, their offsets as `s` says.
fn moveBlocks(doc: *ir.Doc, lo: u32, hi: u32, shift: ir.TopMark, s: Shift, window: bool) void {
    const b = doc.blocks.slice();
    for (lo..hi) |i| {
        const parent = &b.items(.parent)[i];
        if (parent.* != 0) parent.* +%= shift.block;
        assert(parent.* < i);
        inline for (.{ .first_child, .next_sibling }) |field| {
            const index = &b.items(field)[i];
            if (index.* != none) index.* +%= shift.block;
        }
        inline for (.{ .src_start, .src_end }) |field| {
            const offset = &b.items(field)[i];
            offset.* = if (window) s.inWindow(offset.*) else s.after(offset.*);
        }
        const run_start = &b.items(.run_start)[i];
        if (run_start.* != none) run_start.* +%= shift.runs;
        const attr = &b.items(.attr)[i];
        if (attr.* != none) attr.* +%= switch (b.items(.kind)[i]) {
            .heading => shift.headings,
            .list => shift.lists,
            .code => shift.codes,
            .table => shift.tables,
            .footnote_def => shift.footnote_defs,
            .html_div, .cell => shift.html_attrs,
            else => 0, // `alert` holds its kind, `.row` a header flag, `.details` an open flag
        };
        // The window's top-level blocks are keyed by `bridge.finishSpliced`; the suffix's keep theirs.
        if (window) b.items(.key)[i] = 0;
    }
}

/// Links the window's top-level blocks into the document's child list.
fn linkWindow(doc: *ir.Doc, old: *const ir.Doc, part: *const ir.Doc, window: *const Window, mid_start: u32, mid_end: u32) void {
    const b = doc.blocks.slice();
    const total: u32 = @intCast(doc.blocks.len);
    // What follows the prefix: the window's first block, else the suffix's, else nothing.
    const next: u32 = if (mid_start < total) mid_start else none;
    if (window.first == 0) b.items(.first_child)[0] = next else {
        b.items(.next_sibling)[old.tops.items[window.first - 1].block] = next;
    }
    // The window's last top-level block is followed by the suffix's first one.
    const part_tops = part.tops.items;
    if (part_tops.len > 0) {
        const last = part_tops[part_tops.len - 1].block + mid_start - 1;
        b.items(.next_sibling)[last] = if (mid_end < total) mid_end else none;
    }
}

/// Replaces `old[lo..hi)` by `part[skip..]` in `out`, for every field of `T`.
fn spliceTable(comptime T: type, gpa: std.mem.Allocator, out: *std.MultiArrayList(T), old: *const std.MultiArrayList(T), lo: u32, hi: u32, part: *const std.MultiArrayList(T), skip: u32) Error!void {
    assert(lo <= hi and hi <= old.len and skip <= part.len);
    const mid_len = part.len - skip;
    try out.resize(gpa, old.len - (hi - lo) + mid_len);
    const o = old.slice();
    const p = part.slice();
    const n = out.slice();
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        const field = @field(std.MultiArrayList(T).Field, name);
        const dst = n.items(field);
        @memcpy(dst[0..lo], o.items(field)[0..lo]);
        @memcpy(dst[lo..][0..mid_len], p.items(field)[skip..]);
        @memcpy(dst[lo + mid_len ..], o.items(field)[hi..]);
    }
}

fn spliceList(comptime T: type, gpa: std.mem.Allocator, out: *std.ArrayList(T), old: []const T, lo: u32, hi: u32, part: []const T) Error!void {
    assert(lo <= hi and hi <= old.len);
    try out.ensureTotalCapacityPrecise(gpa, old.len - (hi - lo) + part.len);
    out.appendSliceAssumeCapacity(old[0..lo]);
    out.appendSliceAssumeCapacity(part);
    out.appendSliceAssumeCapacity(old[hi..]);
}

/// Line starts: the old ones before the window, the window's, then the old ones after it, moved.
fn spliceLines(doc: *ir.Doc, old: *const ir.Doc, part: *const ir.Doc, s: Shift) Error!void {
    const gpa = doc.ir_arena.allocator();
    const lines = old.line_starts.items;
    const lo = std.sort.lowerBound(u32, lines, s.window.start, orderU32);
    const hi = std.sort.lowerBound(u32, lines, s.window.end, orderU32);
    // The window's lines start at the prelude's end. An empty window has a line start but no line:
    // its end is the suffix's first one.
    const part_lines = part.line_starts.items;
    const window_lines = if (part.source.len == s.prelude_len) part_lines[0..0] else part_lines[std.sort.lowerBound(u32, part_lines, s.prelude_len, orderU32)..];
    try doc.line_starts.ensureTotalCapacityPrecise(gpa, lo + window_lines.len + lines.len - hi + 1);
    doc.line_starts.appendSliceAssumeCapacity(lines[0..lo]);
    for (window_lines) |line| doc.line_starts.appendAssumeCapacity(s.inWindow(line));
    for (lines[hi..]) |line| doc.line_starts.appendAssumeCapacity(s.after(line));
    if (doc.line_starts.items.len == 0) doc.line_starts.appendAssumeCapacity(0); // an empty text has line 1
    assert(doc.line_starts.items.len > 0 and doc.line_starts.items[0] == 0);
}

/// The document's end as cmark's `finalize` sets it: the end of its last line as cmark left it.
/// That isn't a rule over the text alone: a last line holding an ATX heading is trimmed in place
/// (`chop_trailing_hashtags`), unless it is blank after its containers' markers (M3 review). So
/// it is taken from a parse that saw the last line: the old one when the window ends before it
/// (the line is unchanged), the window's own otherwise. A window with no text ends the text at a
/// cut, which follows a blank line: no heading there, only the line break to leave out.
fn documentEnd(old: *const ir.Doc, part: *const ir.Doc, s: Shift, line_starts: []const u32) u32 {
    const window = s.window;
    if (window.end < old.source.len) return s.after(old.blocks.items(.src_end)[0]);
    if (window.newText().len > 0) {
        const end = s.inWindow(part.blocks.items(.src_end)[0]);
        assert(end <= window.source.len);
        return end;
    }
    const source = window.source;
    if (source.len == 0) return 0;
    const base = line_starts[line_starts.len - 1];
    var end = source.len;
    while (end > base and (source[end - 1] == '\n' or source[end - 1] == '\r')) end -= 1;
    return @intCast(end);
}

fn spliceTops(doc: *ir.Doc, old: *const ir.Doc, part: *const ir.Doc, window: *const Window, into: ir.TopMark, by: ir.TopMark) Error!void {
    const gpa = doc.ir_arena.allocator();
    const tops = old.tops.items;
    try doc.tops.ensureTotalCapacityPrecise(gpa, tops.len - (window.after - window.first) + part.tops.items.len);
    doc.tops.appendSliceAssumeCapacity(tops[0..window.first]);
    for (part.tops.items) |mark| doc.tops.appendAssumeCapacity(add(mark, into));
    for (tops[window.after..]) |mark| doc.tops.appendAssumeCapacity(add(mark, by));
}

fn orderU32(key: u32, item: u32) std.math.Order {
    return std.math.order(key, item);
}

/// Length of the common prefix, 32 bytes at a time.
fn commonPrefix(a: []const u8, b: []const u8) usize {
    const n = @min(a.len, b.len);
    const V = @Vector(32, u8);
    var i: usize = 0;
    while (i + 32 <= n) : (i += 32) {
        const x: V = a[i..][0..32].*;
        const y: V = b[i..][0..32].*;
        if (!@reduce(.And, x == y)) break;
    }
    while (i < n and a[i] == b[i]) i += 1;
    return i;
}

/// Length of the common suffix, 32 bytes at a time.
fn commonSuffix(a: []const u8, b: []const u8) usize {
    const n = @min(a.len, b.len);
    const V = @Vector(32, u8);
    var i: usize = 0;
    while (i + 32 <= n) : (i += 32) {
        const x: V = a[a.len - i - 32 ..][0..32].*;
        const y: V = b[b.len - i - 32 ..][0..32].*;
        if (!@reduce(.And, x == y)) break;
    }
    while (i < n and a[a.len - 1 - i] == b[b.len - 1 - i]) i += 1;
    return i;
}

const testing = std.testing;

/// The settled window for `new` over a full parse of `old` (null: no safe cut).
fn settledWindow(old_text: []const u8, new_text: []const u8) !struct { start: u32, end: u32, first: u32, after: u32 } {
    var parse_arena: BoundedArena = try .init(limits.parse_arena_bytes);
    defer parse_arena.deinit();
    var ir_arena: BoundedArena = try .init(limits.ir_arena_bytes);
    defer ir_arena.deinit();
    var strings: BoundedArena = try .init(limits.ir_strings_bytes);
    defer strings.deinit();
    var old = try bridge.build(&ir_arena, &strings, old_text, try cmark.parse(testing.io, &parse_arena, old_text));
    defer old.deinit();
    const prefix = commonPrefix(old_text, new_text);
    const suffix = commonSuffix(old_text[prefix..], new_text[prefix..]);
    var window: Window = .init(&old, new_text, prefix, old_text.len - suffix);
    var round: u32 = 0;
    while (!window.settle()) : (round += 1) try testing.expect(round < rounds_max);
    return .{ .start = window.start, .end = window.end, .first = window.first, .after = window.after };
}

test "the window is the edited block, cut at the blank lines around it" {
    const w = try settledWindow("one\n\ntwo\n\nthree\n", "one\n\ntwo!\n\nthree\n");
    try testing.expectEqual(.{ 5, 10, 1, 2 }, .{ w.start, w.end, w.first, w.after });
}

test "a cut needs a blank line: an edit joining two paragraphs takes in the one before" {
    // `one\ntwo` is one paragraph now: the window starts at `one` (block 0), not at `two`.
    const w = try settledWindow("one\n\ntwo\n\nthree\n", "one\ntwo\n\nthree\n");
    try testing.expectEqual(.{ 0, 0, 2 }, .{ w.start, w.first, w.after });
    // Typing at the end of `one` reaches the blank line, so `two`'s cut is checked on the new text.
    const typed = try settledWindow("one\n\ntwo\n\nthree\n", "one x\ntwo\n\nthree\n");
    try testing.expectEqual(.{ 0, 2 }, .{ typed.first, typed.after });
}

test "a list or indented code before the window joins it (a next item or indented line continues them)" {
    const list = try settledWindow("- a\n\nb\n", "- a\n\nb!\n");
    try testing.expectEqual(.{ 0, 0 }, .{ list.start, list.first });
    const code = try settledWindow("    code\n\nb\n", "    code\n\nb!\n");
    try testing.expectEqual(.{ 0, 0 }, .{ code.start, code.first });
    // A fenced block and a quote close for good: the window stays the paragraph.
    const fence = try settledWindow("```\nx\n```\n\nb\n", "```\nx\n```\n\nb!\n");
    try testing.expectEqual(@as(u32, 1), fence.first);
    const quote = try settledWindow("> q\n\nb\n", "> q\n\nb!\n");
    try testing.expectEqual(@as(u32, 1), quote.first);
}

test "a cut never splits CRLF" {
    // CR-only line ends; an LF typed at the window's start would make `\r\n` one line end.
    const w = try settledWindow("a\r\rb\r\rc\r", "a\r\r\nb\r\rc\r");
    try testing.expectEqual(@as(u32, 0), w.start);
}

test "the window's last block must be closed: a fence or HTML block of types 1-5 runs on" {
    try testing.expect(fenceClosed("```\nx\n```"));
    try testing.expect(fenceClosed("  ~~~~ zig\nx\n ~~~~~  "));
    try testing.expect(!fenceClosed("```\nx"));
    try testing.expect(!fenceClosed("````\nx\n```"));
    try testing.expect(!fenceClosed("```\nx\n    ```")); // 4 spaces: code, not a fence
    try testing.expect(htmlClosed("<!-- a\nb -->"));
    try testing.expect(!htmlClosed("<!-- a\nb"));
    try testing.expect(htmlClosed("<div>\nunclosed is fine: it ends at a blank line"));
    try testing.expect(!htmlClosed("<pre>\nx"));
    try testing.expect(htmlClosed("<PRE>\nx</pre>"));
    try testing.expect(!htmlClosed("<?php x"));
    try testing.expect(!htmlClosed("<!DOCTYPE html"));
}

/// `reparse`'s outcome for an edit, as a fallback reason (null: spliced).
fn outcomeOf(old_text: []const u8, new_text: []const u8) !?Fallback {
    var parse_arena: BoundedArena = try .init(limits.parse_arena_bytes);
    defer parse_arena.deinit();
    var arenas: [4]BoundedArena = undefined;
    for (&arenas, 0..) |*arena, i| arena.* = try .init(if (i % 2 == 0) limits.ir_arena_bytes else limits.ir_strings_bytes);
    defer for (&arenas) |*arena| arena.deinit();
    var old = try bridge.build(&arenas[0], &arenas[1], old_text, try cmark.parse(testing.io, &parse_arena, old_text));
    defer old.deinit();
    switch (try reparse(testing.io, &parse_arena, &arenas[2], &arenas[3], &old, new_text)) {
        .spliced => |doc| {
            var spliced = doc;
            spliced.deinit();
            return null;
        },
        .full => |reason| return reason,
    }
}

test "global state means a full parse: definitions, footnotes, unresolved brackets, large windows" {
    const filler = "p1\n\np2\n\np3\n\np4\n\n";
    try testing.expectEqual(@as(?Fallback, null), try outcomeOf(filler ++ "a\n\n" ++ filler, filler ++ "a!\n\n" ++ filler));
    // Typing a definition, or next to one (the gap before the next block is in the window).
    try testing.expectEqual(@as(?Fallback, .definitions), try outcomeOf(filler ++ "a\n\n" ++ filler, filler ++ "[a]: /u\n\n" ++ filler));
    try testing.expectEqual(@as(?Fallback, .definitions), try outcomeOf(filler ++ "a\n\n[x]: /u\n\n" ++ filler, filler ++ "a!\n\n[x]: /u\n\n" ++ filler));
    try testing.expectEqual(@as(?Fallback, .definitions), try outcomeOf(filler ++ "a\n\n" ++ filler, filler ++ "a[^1]\n\n" ++ filler));
    // `[x]` resolves through the definitions' prelude; a bracket nothing defines (`[y]`) is the
    // backstop's full parse; `[x](u)` and `- [ ]` resolve alone.
    try testing.expectEqual(@as(?Fallback, null), try outcomeOf("[x]: /u\n\n" ++ filler ++ "a\n\n" ++ filler, "[x]: /u\n\n" ++ filler ++ "a [x]\n\n" ++ filler));
    try testing.expectEqual(@as(?Fallback, .reference), try outcomeOf("[x]: /u\n\n" ++ filler ++ "a\n\n" ++ filler, "[x]: /u\n\n" ++ filler ++ "a [y]\n\n" ++ filler));
    try testing.expectEqual(@as(?Fallback, null), try outcomeOf(filler ++ "a\n\n" ++ filler, filler ++ "a [y]\n\n" ++ filler)); // no definitions at all
    try testing.expectEqual(@as(?Fallback, null), try outcomeOf(filler ++ "a\n\n" ++ filler, filler ++ "a [x](u)\n\n" ++ filler));
    try testing.expectEqual(@as(?Fallback, null), try outcomeOf(filler ++ "- [ ] a\n\n" ++ filler, filler ++ "- [x] a\n\n" ++ filler));
    try testing.expectEqual(@as(?Fallback, null), try outcomeOf(filler ++ "> [!NOTE]\n> a\n\n" ++ filler, filler ++ "> [!NOTE]\n> a!\n\n" ++ filler));
    try testing.expectEqual(@as(?Fallback, null), try outcomeOf(filler ++ "```\na\n```\n\n" ++ filler, filler ++ "```\na[0]\n```\n\n" ++ filler));
    // Half the document or more: no gain.
    try testing.expectEqual(@as(?Fallback, .large), try outcomeOf("a\n\nb\n", "a!\n\nb\n"));
}

test "a paragraph a table interrupted (no position from cmark) is never next to a cut" {
    const text = "p1\n\np2\n\n123\n| a |\n| - |\n\np3\n\np4\n\np5\n";
    const w = try settledWindow(text, "p1\n\np2\n\n124\n| a |\n| - |\n\np3\n\np4\n\np5\n");
    // Blocks: p1 p2 paragraph table p3 … The cuts beside the paragraph move out, so `p2` joins (the
    // table's start is the paragraph's); the table's end is its own, so the cut before `p3` holds.
    try testing.expectEqual(.{ 1, 4 }, .{ w.first, w.after });
}

test "the definitions' prelude defines exactly what cmark kept (escapes, duplicates, order)" {
    const text =
        \\[Foo  Bar]: <a b&amp;c\<d\>e\\f> "t \"q\" &amp; \\"
        \\[x]: /first
        \\[X]: /second-is-ignored
        \\[ent]: /&copy;?a=1&amp;b=2 'single'
        \\
        \\[foo bar] [x] [ent]
        \\
    ;
    var parse_arena: BoundedArena = try .init(limits.parse_arena_bytes);
    defer parse_arena.deinit();
    var arenas: [4]BoundedArena = undefined;
    for (&arenas, 0..) |*arena, i| arena.* = try .init(if (i % 2 == 0) limits.ir_arena_bytes else limits.ir_strings_bytes);
    defer for (&arenas) |*arena| arena.deinit();
    var doc = try bridge.build(&arenas[0], &arenas[1], text, try cmark.parse(testing.io, &parse_arena, text));
    defer doc.deinit();
    try testing.expect(doc.definitions_complete);
    try testing.expectEqual(@as(usize, 4), doc.definitions.items.len);
    const first = doc.definitions.items[0];
    try testing.expectEqualStrings("foo bar", doc.str(first.label.start, first.label.len));
    try testing.expectEqualStrings("a b&c<d>e\\f", doc.str(first.url.start, first.url.len));
    try testing.expectEqualStrings("t \"q\" & \\", doc.str(first.title.start, first.title.len));

    // The prelude, parsed alone, gives cmark the same map: same entries in the same order.
    var scratch: BoundedArena = try .init(1 << 20);
    defer scratch.deinit();
    const prelude = (try writePrelude(&doc, &scratch)).?;
    var again = try bridge.build(&arenas[2], &arenas[3], prelude, try cmark.parse(testing.io, &parse_arena, prelude));
    defer again.deinit();
    try testing.expectEqual(@as(usize, 0), again.tops.items.len); // definitions only: no block
    try testing.expectEqual(doc.definitions.items.len, again.definitions.items.len);
    for (doc.definitions.items, again.definitions.items) |a, b| {
        inline for (.{ "label", "url", "title" }) |name| {
            const x = @field(a, name);
            const y = @field(b, name);
            try testing.expectEqualStrings(doc.str(x.start, x.len), again.str(y.start, y.len));
        }
    }
    // And the paragraph's links resolved to the first definitions.
    try testing.expectEqualStrings("a b&c<d>e\\f", doc.linkHref(0));
    try testing.expectEqualStrings("/first", doc.linkHref(1));
    try testing.expectEqualStrings("/©?a=1&b=2", doc.linkHref(2));
}
