//! Leading YAML frontmatter (the metadata card, DESIGN §4.2): a bounded, non-executing scanner.
//! It recognizes `---` … `---` only at byte 0 (optional UTF-8 BOM), parses a deliberately small
//! top-level `key: value` subset into normalized text entries, and returns a same-length masked
//! copy of the source (non-newline bytes replaced by spaces) for cmark.
//!
//! Fault model: absent, malformed, unclosed, empty or over-limit frontmatter returns `null` before
//! allocating; the caller then parses the original source as ordinary Markdown. Only a valid block
//! allocates (entries, normalized text, masked copy) in the caller's bounded arena. No YAML type
//! coercion, anchors, aliases, tags, evaluation or nested-structure parsing happens here.
const std = @import("std");
const core = @import("core");
const limits = @import("limits");

const assert = std.debug.assert;

pub const Entry = struct {
    key: []const u8,
    value: []const u8,
};

pub const Parsed = struct {
    src_start: u32,
    src_end: u32,
    entries: []const Entry,
    masked: []const u8,
};

const Line = struct { start: usize, end: usize, next: usize };

fn lineAt(source: []const u8, start: usize) Line {
    var i = start;
    while (i < source.len and source[i] != '\n' and source[i] != '\r') i += 1;
    const end = i;
    if (i < source.len and source[i] == '\r') {
        const next = if (i + 1 < source.len and source[i + 1] == '\n') i + 2 else i + 1;
        return .{ .start = start, .end = end, .next = next };
    }
    if (i < source.len and source[i] == '\n') return .{ .start = start, .end = end, .next = i + 1 };
    return .{ .start = start, .end = end, .next = source.len };
}

fn bomLen(source: []const u8) usize {
    return if (std.mem.startsWith(u8, source, "\xEF\xBB\xBF")) 3 else 0;
}

/// `---` followed only by spaces/tabs on one line (without its line ending).
fn isDelimiter(line: []const u8) bool {
    if (!std.mem.startsWith(u8, line, "---")) return false;
    for (line[3..]) |byte| if (byte != ' ' and byte != '\t') return false;
    return true;
}

/// True when byte 0 (after an optional UTF-8 BOM) opens a frontmatter delimiter. Does not require
/// a closing delimiter and never allocates; incremental reparse uses it to force a full parse.
pub fn startsWithDelimiter(source: []const u8) bool {
    const start = bomLen(source);
    if (start >= source.len) return false;
    const line = lineAt(source, start);
    return isDelimiter(source[line.start..line.end]);
}

fn trimSpaceTab(bytes: []const u8) []const u8 {
    return std.mem.trim(u8, bytes, " \t");
}

fn isBlankOrComment(trimmed: []const u8) bool {
    return trimmed.len == 0 or trimmed[0] == '#';
}

/// Appends `bytes` to `out` with leading/trailing spaces/tabs trimmed and internal runs collapsed.
/// Returns the appended length. `out` has room (bounded by the raw block's length).
fn appendCollapsed(out: []u8, len: *usize, bytes: []const u8) usize {
    const trimmed = trimSpaceTab(bytes);
    if (trimmed.len == 0) return 0;
    var added: usize = 0;
    var after_space = false;
    for (trimmed) |byte| {
        const white = byte == ' ' or byte == '\t';
        if (white and after_space) continue;
        if (len.* >= out.len) unreachable; // normalized text never exceeds the raw block
        out[len.*] = if (white) ' ' else byte;
        len.* += 1;
        added += 1;
        after_space = white;
    }
    return added;
}

/// The first entry line, or null: returns the trimmed key length and the byte after `:`.
const KeyLine = struct { key: []const u8, rest: []const u8 };

fn keyLine(line: []const u8) ?KeyLine {
    if (line.len == 0 or line[0] == ' ' or line[0] == '\t') return null;
    if (std.mem.startsWith(u8, line, "- ")) return null;
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return null;
    const key = std.mem.trimEnd(u8, line[0..colon], " \t");
    if (key.len == 0) return null;
    return .{ .key = key, .rest = line[colon + 1 ..] };
}

/// Parses leading YAML frontmatter. Returns null before allocating for anything that is not a
/// valid, bounded block; a valid block allocates its entries, normalized text and masked source in
/// `arena` (`error.ArenaCapacity` on exhaustion).
pub fn parse(source: []const u8, arena: *core.BoundedArena) error{ArenaCapacity}!?Parsed {
    const start = bomLen(source);
    if (start >= source.len) return null;
    const open = lineAt(source, start);
    if (!isDelimiter(source[open.start..open.end])) return null;
    if (open.next >= source.len) return null;

    // Locate the closing delimiter first, within both limits.
    var pos = open.next;
    var line_count: u32 = 1; // opener
    var close: ?Line = null;
    while (pos < source.len) {
        if (line_count >= limits.frontmatter_lines_max) return null;
        if (pos >= limits.frontmatter_bytes_max) return null;
        const line = lineAt(source, pos);
        line_count += 1;
        if (line.end > limits.frontmatter_bytes_max) return null;
        if (isDelimiter(source[line.start..line.end])) {
            close = line;
            break;
        }
        pos = line.next;
    }
    const closing = close orelse return null;
    const src_end = closing.end;
    if (src_end > limits.frontmatter_bytes_max) return null;
    if (closing.start <= open.next) return null; // empty frontmatter (no body lines)

    // Validate the body and count entries before allocating.
    var entry_count: u32 = 0;
    var has_current = false;
    var body_line = lineAt(source, open.next);
    while (body_line.start < closing.start) : (body_line = lineAt(source, body_line.next)) {
        const text = source[body_line.start..body_line.end];
        const trimmed = trimSpaceTab(text);
        if (isBlankOrComment(trimmed)) continue;
        if (keyLine(text)) |kl| {
            _ = kl;
            entry_count += 1;
            if (entry_count > limits.frontmatter_entries_max) return null;
            has_current = true;
        } else {
            // A continuation is allowed only after an entry (indented or a `- ` list item).
            const continuation = (text.len > 0 and (text[0] == ' ' or text[0] == '\t')) or std.mem.startsWith(u8, text, "- ");
            if (!continuation or !has_current) return null;
        }
    }
    if (entry_count == 0) return null;

    const allocator = arena.allocator();
    const entries = allocator.alloc(Entry, entry_count) catch return error.ArenaCapacity;
    const body_len = closing.start - open.next;
    const normalized = allocator.alloc(u8, body_len) catch return error.ArenaCapacity;
    const masked = allocator.alloc(u8, source.len) catch return error.ArenaCapacity;

    // Write normalized key/value bytes and fill the entries.
    var out_len: usize = 0;
    var entry_index: usize = 0;
    var current: ?usize = null;
    var value_start: usize = 0;
    var value_len: usize = 0;
    body_line = lineAt(source, open.next);
    while (body_line.start < closing.start) : (body_line = lineAt(source, body_line.next)) {
        const text = source[body_line.start..body_line.end];
        const trimmed = trimSpaceTab(text);
        if (isBlankOrComment(trimmed)) continue;
        if (keyLine(text)) |kl| {
            if (current) |c| entries[c].value = normalized[value_start..][0..value_len];
            const key_start = out_len;
            _ = appendCollapsed(normalized, &out_len, kl.key);
            entries[entry_index] = .{ .key = normalized[key_start..out_len], .value = &.{} };
            current = entry_index;
            entry_index += 1;
            value_start = out_len;
            value_len = 0;
            const added = appendCollapsed(normalized, &out_len, kl.rest);
            value_len = added;
        } else {
            const c = current.?; // validated above
            _ = c;
            if (value_len > 0 and out_len < normalized.len) {
                normalized[out_len] = ' ';
                out_len += 1;
                value_len += 1;
            }
            value_len += appendCollapsed(normalized, &out_len, trimmed);
        }
    }
    if (current) |c| entries[c].value = normalized[value_start..][0..value_len];
    assert(entry_index == entry_count);

    @memcpy(masked, source);
    for (masked[0..src_end]) |*byte| {
        if (byte.* != '\r' and byte.* != '\n') byte.* = ' ';
    }

    return .{
        .src_start = 0,
        .src_end = @intCast(src_end),
        .entries = entries,
        .masked = masked,
    };
}
