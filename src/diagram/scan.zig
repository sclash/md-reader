//! Small scanners shared by the structured Mermaid parsers (class, state, ER): line trimming,
//! quoted names and labels, and a bounded text pool. Nothing allocates; a full pool is
//! `error.TooComplex`.
const std = @import("std");
const parser = @import("parser.zig");

pub const TextRef = parser.TextRef;

pub fn skipSpace(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == '\r')) i += 1;
    return i;
}

/// The next whitespace-separated word starting at `start` (or the rest of the line).
pub fn word(s: []const u8, start: usize) struct { text: []const u8, next: usize } {
    var i = skipSpace(s, start);
    const begin = i;
    while (i < s.len and s[i] != ' ' and s[i] != '\t' and s[i] != '\r') i += 1;
    return .{ .text = s[begin..i], .next = i };
}

/// `%%` starts a Mermaid comment; directives (`%%{init: …}%%`) are comments here too. A line's
/// own `%` characters are left alone.
pub fn isComment(line: []const u8) bool {
    const s = std.mem.trim(u8, line, " \t\r");
    return s.len >= 2 and s[0] == '%' and s[1] == '%';
}

/// The text inside a `"…"` or `` `…` `` pair at `start`, or null when no quoted run starts there.
pub fn quoted(s: []const u8, start: usize) ?struct { text: []const u8, next: usize } {
    var i = skipSpace(s, start);
    if (i >= s.len or (s[i] != '"' and s[i] != '`')) return null;
    const quote = s[i];
    const begin = i + 1;
    i = begin;
    while (i < s.len and s[i] != quote) i += 1;
    if (i == s.len) return null;
    return .{ .text = s[begin..i], .next = i + 1 };
}

/// Splits at the first `:` that is not inside a quote. The colon stays out of both halves.
pub fn firstColon(s: []const u8) ?struct { left: []const u8, right: []const u8 } {
    var quote: u8 = 0;
    for (s, 0..) |c, i| {
        if (quote != 0) {
            if (c == quote) quote = 0;
            continue;
        }
        if (c == '"' or c == '`') {
            quote = c;
            continue;
        }
        if (c == ':') return .{ .left = s[0..i], .right = s[i + 1 ..] };
    }
    return null;
}

/// Splits at the first `--` or `..` outside a quote (a class relation's line type). The returned
/// `left`/`right` include any markers attached to the line, which the caller strips.
pub fn relationLine(s: []const u8) ?struct { left: []const u8, right: []const u8, dotted: bool } {
    var quote: u8 = 0;
    var i: usize = 0;
    while (i + 1 < s.len) : (i += 1) {
        const c = s[i];
        if (quote != 0) {
            if (c == quote) quote = 0;
            continue;
        }
        if (c == '"' or c == '`') {
            quote = c;
            continue;
        }
        if ((c == '-' and s[i + 1] == '-') or (c == '.' and s[i + 1] == '.')) {
            return .{ .left = s[0..i], .right = s[i + 2 ..], .dotted = c == '.' };
        }
    }
    return null;
}

/// A fixed stack buffer for assembling one label (a method signature, a comma-joined key list)
/// before it enters the pool. Overflow is `error.TooComplex`.
pub const Builder = struct {
    buf: []u8,
    len: usize = 0,

    pub fn write(builder: *Builder, bytes: []const u8) error{TooComplex}!void {
        if (builder.len + bytes.len > builder.buf.len) return error.TooComplex;
        @memcpy(builder.buf[builder.len..][0..bytes.len], bytes);
        builder.len += bytes.len;
    }

    pub fn writeByte(builder: *Builder, byte: u8) error{TooComplex}!void {
        if (builder.len == builder.buf.len) return error.TooComplex;
        builder.buf[builder.len] = byte;
        builder.len += 1;
    }

    pub fn writeGeneric(builder: *Builder, raw: []const u8) error{TooComplex}!void {
        var open = true;
        for (raw) |c| {
            if (c == '~') {
                try builder.writeByte(if (open) '<' else '>');
                open = !open;
            } else {
                try builder.writeByte(c);
            }
        }
    }

    pub fn slice(builder: *const Builder) []const u8 {
        return builder.buf[0..builder.len];
    }
};

/// A bounded text pool. `append` trims, optionally strips a matching quote pair, and copies the
/// bytes; a full pool is `error.TooComplex` (the diagram is then drawn as its source).
pub const Pool = struct {
    buf: []u8,
    len: u32 = 0,

    pub fn append(pool: *Pool, raw: []const u8, strip: bool) error{TooComplex}!TextRef {
        var s = std.mem.trim(u8, raw, " \t\r\n");
        if (strip and s.len >= 2 and ((s[0] == '"' and s[s.len - 1] == '"') or (s[0] == '`' and s[s.len - 1] == '`'))) {
            s = s[1 .. s.len - 1];
        }
        if (pool.len + s.len > pool.buf.len) return error.TooComplex;
        const start = pool.len;
        @memcpy(pool.buf[start..][0..s.len], s);
        pool.len += @intCast(s.len);
        return .{ .start = start, .len = @intCast(s.len) };
    }

    /// Copies `~T~` generic syntax as `<T>` (Mermaid's `parseGenericTypes` for the simple case).
    pub fn appendGeneric(pool: *Pool, raw: []const u8) error{TooComplex}!TextRef {
        const s = std.mem.trim(u8, raw, " \t\r\n");
        if (std.mem.indexOfScalar(u8, s, '~') == null) return pool.append(s, false);
        if (pool.len + s.len > pool.buf.len) return error.TooComplex;
        const start = pool.len;
        var open = true;
        for (s) |c| {
            const out = if (c == '~') blk: {
                const b: u8 = if (open) '<' else '>';
                open = !open;
                break :blk b;
            } else c;
            pool.buf[pool.len] = out;
            pool.len += 1;
        }
        return .{ .start = start, .len = @intCast(s.len) };
    }

    pub fn slice(pool: *const Pool, ref: TextRef) []const u8 {
        return pool.buf[ref.start..][0..ref.len];
    }
};

test "scan: quoted, colon and relation splits" {
    const testing = std.testing;
    const q = quoted("  \"A B\" rest", 0) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("A B", q.text);
    const c = firstColon("A : label") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("A ", c.left);
    try testing.expectEqualStrings(" label", c.right);
    const r = relationLine("A \"1\" *-- \"many\" B : x") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("A \"1\" *", r.left);
    try testing.expectEqualStrings(" \"many\" B : x", r.right);
    try testing.expect(!r.dotted);
}

test "scan: the pool rejects an overflowing text" {
    const testing = std.testing;
    var buf: [4]u8 = undefined;
    var pool: Pool = .{ .buf = &buf };
    try testing.expectEqual(TextRef{ .start = 0, .len = 4 }, try pool.append("abcd", false));
    try testing.expectError(error.TooComplex, pool.append("e", false));
}
