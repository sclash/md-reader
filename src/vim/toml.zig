const std = @import("std");
const limits = @import("limits");

const assert = std.debug.assert;

/// Every way the bounded TOML subset can fail: malformed syntax, input that does not fit the
/// caller's scratch/name buffers, or more header segments than `config_table_segments_max`.
pub const Error = error{ Syntax, TooLong, TooMany };

/// One decoded scalar value. Strings point into the caller's `out` buffer; numbers are parsed.
pub const Scalar = union(enum) {
    string: []const u8,
    integer: i64,
    float: f64,
    boolean: bool,
};

/// One `key = value` line, both sides slices of the statement's bytes, trimmed.
pub const Pair = struct {
    key: []const u8,
    value: []const u8,
};

/// Trim whitespace and strip a trailing `#` comment that is outside both basic and literal
/// strings. Returns an empty slice for blank and comment-only lines.
pub fn statement(raw: []const u8) []const u8 {
    var start: usize = 0;
    while (start < raw.len and isSpace(raw[start])) start += 1;
    var in_basic = false;
    var in_literal = false;
    var i = start;
    while (i < raw.len) : (i += 1) {
        const c = raw[i];
        if (in_basic) {
            if (c == '\\') {
                if (i + 1 < raw.len) i += 1;
            } else if (c == '"') {
                in_basic = false;
            }
        } else if (in_literal) {
            if (c == '\'') in_literal = false;
        } else if (c == '"') {
            in_basic = true;
        } else if (c == '\'') {
            in_literal = true;
        } else if (c == '#') {
            return trimEnd(raw[start..i]);
        }
    }
    return trimEnd(raw[start..]);
}

/// Parse a trimmed `[a.b."c d"]` table header: decode each bare or quoted segment into
/// `scratch` and store its slice in `out[0..n]`. Whitespace around segments and dots is
/// accepted; empty segments and missing brackets are `error.Syntax`, more than
/// `out.len` segments is `error.TooMany`, and a decoded segment that does not fit `scratch`
/// is `error.TooLong`.
pub fn headerPath(text: []const u8, scratch: []u8, out: *[limits.config_table_segments_max][]const u8) Error!usize {
    const trimmed = trimSpace(text);
    if (trimmed.len < 2 or trimmed[0] != '[' or trimmed[trimmed.len - 1] != ']') return error.Syntax;
    const inner = trimSpace(trimmed[1 .. trimmed.len - 1]);
    if (inner.len == 0) return error.Syntax;

    var count: usize = 0;
    var written: usize = 0;
    var i: usize = 0;
    while (true) {
        while (i < inner.len and isSpace(inner[i])) i += 1;
        if (i >= inner.len) return error.Syntax;
        const start = i;
        var end: usize = undefined;
        if (inner[i] == '"' or inner[i] == '\'') {
            end = scanQuotedEnd(inner, i) orelse return error.Syntax;
            i = end;
        } else {
            while (i < inner.len and isBareChar(inner[i])) i += 1;
            if (i == start) return error.Syntax;
            end = i;
        }
        if (count >= out.len) return error.TooMany;
        const decoded = try decodeToken(inner[start..end], scratch[written..]);
        written += decoded.len;
        out[count] = decoded;
        count += 1;

        while (i < inner.len and isSpace(inner[i])) i += 1;
        if (i == inner.len) break;
        if (inner[i] != '.') return error.Syntax;
        i += 1;
    }
    return count;
}

/// Split a statement at its first `=` outside quotes; both sides are trimmed. Returns null
/// only when there is no unquoted `=` (including an unterminated quote before one).
pub fn splitPair(text: []const u8) ?Pair {
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c == '"' or c == '\'') {
            i = scanQuotedEnd(text, i) orelse return null;
            continue;
        }
        if (c == '=') {
            return .{
                .key = trimSpace(text[0..i]),
                .value = trimSpace(text[i + 1 ..]),
            };
        }
        i += 1;
    }
    return null;
}

/// Decode one bare (`[A-Za-z0-9_-]+`) or quoted key into `out`. Bare keys are ASCII only;
/// quoted keys use the same basic/literal string rules as `scalar`.
pub fn key(raw: []const u8, out: []u8) Error![]const u8 {
    return decodeToken(raw, out);
}

/// Decode one scalar value into `out`: basic/literal string, `true`/`false`, signed integer,
/// or finite decimal float. Rejects trailing junk, arrays, `nan`/`inf`, `_` separators and
/// empty input.
pub fn scalar(raw: []const u8, out: []u8) Error!Scalar {
    const trimmed = trimSpace(raw);
    if (trimmed.len == 0) return error.Syntax;
    if (trimmed[0] == '"' or trimmed[0] == '\'') {
        const decoded = try decodeQuoted(trimmed, out);
        return .{ .string = decoded };
    }
    if (std.mem.eql(u8, trimmed, "true")) return .{ .boolean = true };
    if (std.mem.eql(u8, trimmed, "false")) return .{ .boolean = false };
    return parseNumber(trimmed);
}

/// Parse a single-line `["a", 'b',]` array of quoted strings, decode each into `out` in
/// sequence and fill `names[0..n]`. A trailing comma before `]` is accepted; non-string
/// elements, missing commas, trailing junk or unterminated quotes are `error.Syntax`, more
/// than `names.len` entries is `error.TooMany`, and decoded bytes past `out` are
/// `error.TooLong`.
/// Whether a `key = [...]` statement starts an array whose closing `]` is not on this line
/// (outside quoted strings). Callers join following lines until this returns false.
pub fn arrayUnclosed(text: []const u8) bool {
    const pair = splitPair(text) orelse return false;
    const value = trimSpace(pair.value);
    if (value.len == 0 or value[0] != '[') return false;
    var i: usize = 1;
    while (i < value.len) {
        const c = value[i];
        if (c == '"' or c == '\'') {
            i = scanQuotedEnd(value, i) orelse return false;
            continue;
        }
        if (c == ']') return false;
        i += 1;
    }
    return true;
}

pub fn stringArray(raw: []const u8, out: []u8, names: [][]const u8) Error!usize {
    const trimmed = trimSpace(raw);
    if (trimmed.len < 2 or trimmed[0] != '[' or trimmed[trimmed.len - 1] != ']') return error.Syntax;
    const close_bracket = trimmed.len - 1;

    var i: usize = 1;
    while (i < close_bracket and isSpace(trimmed[i])) i += 1;
    if (i == close_bracket) return 0;

    var written: usize = 0;
    var count: usize = 0;
    while (true) {
        while (i < close_bracket and isSpace(trimmed[i])) i += 1;
        if (i >= close_bracket) return error.Syntax;
        const c = trimmed[i];
        if (c != '"' and c != '\'') return error.Syntax;
        const item_end = scanQuotedEnd(trimmed, i) orelse return error.Syntax;
        if (item_end > close_bracket) return error.Syntax;
        if (count >= names.len) return error.TooMany;
        const decoded = try decodeQuoted(trimmed[i..item_end], out[written..]);
        written += decoded.len;
        names[count] = decoded;
        count += 1;
        i = item_end;

        while (i < close_bracket and isSpace(trimmed[i])) i += 1;
        if (i == close_bracket) break;
        if (trimmed[i] != ',') return error.Syntax;
        i += 1;
        while (i < close_bracket and isSpace(trimmed[i])) i += 1;
        if (i == close_bracket) break; // trailing comma before `]`
    }
    return count;
}

// --- internals -----------------------------------------------------------------------------

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn isBareChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or isDigit(c) or c == '_' or c == '-';
}

fn trimSpace(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn trimEnd(s: []const u8) []const u8 {
    var end = s.len;
    while (end > 0 and isSpace(s[end - 1])) end -= 1;
    return s[0..end];
}

/// Index one past the closing quote of the quoted token starting at `start`, honoring
/// backslash escapes in basic strings, or null when unterminated.
fn scanQuotedEnd(s: []const u8, start: usize) ?usize {
    assert(start < s.len);
    const quote = s[start];
    if (quote != '"' and quote != '\'') return null;
    var i = start + 1;
    while (i < s.len) {
        const c = s[i];
        if (quote == '"' and c == '\\') {
            if (i + 1 >= s.len) return null;
            i += 2;
            continue;
        }
        if (c == quote) return i + 1;
        i += 1;
    }
    return null;
}

fn decodeQuoted(raw: []const u8, out: []u8) Error![]const u8 {
    assert(raw.len >= 1);
    if (raw[0] == '"') return decodeBasic(raw, out);
    if (raw[0] == '\'') return decodeLiteral(raw, out);
    return error.Syntax;
}

/// Decode a whole trimmed key/segment token (bare or quoted). Empty decoded keys are
/// rejected; callers that allow empty strings (scalar values, array items) call
/// `decodeQuoted` directly.
fn decodeToken(raw: []const u8, out: []u8) Error![]const u8 {
    const trimmed = trimSpace(raw);
    if (trimmed.len == 0) return error.Syntax;
    if (trimmed[0] == '"' or trimmed[0] == '\'') {
        const decoded = try decodeQuoted(trimmed, out);
        if (decoded.len == 0) return error.Syntax;
        return decoded;
    }
    for (trimmed) |c| {
        if (!isBareChar(c)) return error.Syntax;
    }
    if (trimmed.len > out.len) return error.TooLong;
    @memcpy(out[0..trimmed.len], trimmed);
    return out[0..trimmed.len];
}

fn decodeLiteral(raw: []const u8, out: []u8) Error![]const u8 {
    assert(raw.len >= 1 and raw[0] == '\'');
    var i: usize = 1;
    while (i < raw.len and raw[i] != '\'') : (i += 1) {}
    if (i >= raw.len) return error.Syntax;
    if (i + 1 != raw.len) return error.Syntax; // trailing junk
    const body = raw[1..i];
    if (body.len > out.len) return error.TooLong;
    @memcpy(out[0..body.len], body);
    return out[0..body.len];
}

fn decodeBasic(raw: []const u8, out: []u8) Error![]const u8 {
    assert(raw.len >= 1 and raw[0] == '"');
    var written: usize = 0;
    var i: usize = 1;
    while (i < raw.len) {
        const c = raw[i];
        if (c == '"') {
            if (i + 1 != raw.len) return error.Syntax; // trailing junk
            return out[0..written];
        }
        if (c != '\\') {
            try pushByte(out, &written, c);
            i += 1;
            continue;
        }
        i += 1;
        if (i >= raw.len) return error.Syntax;
        switch (raw[i]) {
            '"' => try pushByte(out, &written, '"'),
            '\\' => try pushByte(out, &written, '\\'),
            'n' => try pushByte(out, &written, '\n'),
            'r' => try pushByte(out, &written, '\r'),
            't' => try pushByte(out, &written, '\t'),
            'b' => try pushByte(out, &written, 0x08),
            'f' => try pushByte(out, &written, 0x0C),
            'u' => {
                if (raw.len - i < 5) return error.Syntax;
                const cp = try parseHex4(raw[i + 1 .. i + 5]);
                if (cp >= 0xD800 and cp <= 0xDFFF) return error.Syntax;
                if (cp > 0x10FFFF) return error.Syntax;
                var tmp: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &tmp) catch return error.Syntax;
                if (written + n > out.len) return error.TooLong;
                @memcpy(out[written..][0..n], tmp[0..n]);
                written += n;
                i += 4;
            },
            else => return error.Syntax,
        }
        i += 1;
    }
    return error.Syntax; // unterminated
}

fn pushByte(out: []u8, written: *usize, byte: u8) Error!void {
    if (written.* >= out.len) return error.TooLong;
    out[written.*] = byte;
    written.* += 1;
}

fn parseHex4(s: []const u8) Error!u21 {
    assert(s.len == 4);
    var value: u21 = 0;
    for (s) |c| {
        const digit: u21 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => return error.Syntax,
        };
        value = value * 16 + digit;
    }
    return value;
}

/// Integer or finite float matching `[+-]?digits(.digits)?([eE][+-]?digits)?`. Anything
/// else (nan, inf, `_` separators, hex, trailing junk) is `error.Syntax`.
fn parseNumber(token: []const u8) Error!Scalar {
    var i: usize = 0;
    if (i < token.len and (token[i] == '+' or token[i] == '-')) i += 1;
    const int_start = i;
    while (i < token.len and isDigit(token[i])) i += 1;
    if (i == int_start) return error.Syntax;

    var is_float = false;
    if (i < token.len and token[i] == '.') {
        is_float = true;
        i += 1;
        const frac_start = i;
        while (i < token.len and isDigit(token[i])) i += 1;
        if (i == frac_start) return error.Syntax;
    }
    if (i < token.len and (token[i] == 'e' or token[i] == 'E')) {
        is_float = true;
        i += 1;
        if (i < token.len and (token[i] == '+' or token[i] == '-')) i += 1;
        const exp_start = i;
        while (i < token.len and isDigit(token[i])) i += 1;
        if (i == exp_start) return error.Syntax;
    }
    if (i != token.len) return error.Syntax;

    if (is_float) {
        const value = std.fmt.parseFloat(f64, token) catch return error.Syntax;
        if (!std.math.isFinite(value)) return error.Syntax;
        return .{ .float = value };
    }
    const value = std.fmt.parseInt(i64, token, 10) catch return error.Syntax;
    return .{ .integer = value };
}

test "toml: statement trims and strips a trailing comment outside strings" {
    try std.testing.expectEqualStrings("a = 1", statement("  a = 1 # comment"));
    try std.testing.expectEqualStrings("", statement("# comment"));
    try std.testing.expectEqualStrings("", statement("   "));
    try std.testing.expectEqualStrings("", statement(""));
    try std.testing.expectEqualStrings("'a # b = \"c\"'", statement("  'a # b = \"c\"'  "));
    try std.testing.expectEqualStrings("x = \"a#b\"", statement("x = \"a#b\""));
    try std.testing.expectEqualStrings("x = \"a\\\"#b\"", statement("x = \"a\\\"#b\" # tail"));
    try std.testing.expectEqualStrings("a = 1", statement("\ta = 1\r\n"));
}

test "toml: headerPath decodes dotted and quoted segments" {
    var scratch: [128]u8 = undefined;
    var out: [limits.config_table_segments_max][]const u8 = undefined;

    try std.testing.expectEqual(@as(usize, 1), try headerPath("[layout]", &scratch, &out));
    try std.testing.expectEqualStrings("layout", out[0]);

    try std.testing.expectEqual(@as(usize, 4), try headerPath("[themes.\"my theme\".light.syntax]", &scratch, &out));
    try std.testing.expectEqualStrings("themes", out[0]);
    try std.testing.expectEqualStrings("my theme", out[1]);
    try std.testing.expectEqualStrings("light", out[2]);
    try std.testing.expectEqualStrings("syntax", out[3]);

    try std.testing.expectEqual(@as(usize, 3), try headerPath(" [ a . 'b c' . d-e_1 ] ", &scratch, &out));
    try std.testing.expectEqualStrings("a", out[0]);
    try std.testing.expectEqualStrings("b c", out[1]);
    try std.testing.expectEqualStrings("d-e_1", out[2]);

    try std.testing.expectError(error.Syntax, headerPath("layout", &scratch, &out));
    try std.testing.expectError(error.Syntax, headerPath("[a", &scratch, &out));
    try std.testing.expectError(error.Syntax, headerPath("a]", &scratch, &out));
    try std.testing.expectError(error.Syntax, headerPath("[]", &scratch, &out));
    try std.testing.expectError(error.Syntax, headerPath("[  ]", &scratch, &out));
    try std.testing.expectError(error.Syntax, headerPath("[a..b]", &scratch, &out));
    try std.testing.expectError(error.Syntax, headerPath("[.a]", &scratch, &out));
    try std.testing.expectError(error.Syntax, headerPath("[a.]", &scratch, &out));
    try std.testing.expectError(error.Syntax, headerPath("[\"\"]", &scratch, &out));
    try std.testing.expectError(error.Syntax, headerPath("[a b]", &scratch, &out));
    try std.testing.expectError(error.Syntax, headerPath("[[a]]", &scratch, &out));
    try std.testing.expectError(error.Syntax, headerPath("[a] junk", &scratch, &out));
    try std.testing.expectError(error.TooMany, headerPath("[a.b.c.d.e.f.g.h.i]", &scratch, &out));

    var tiny: [3]u8 = undefined;
    try std.testing.expectError(error.TooLong, headerPath("[abcd]", &tiny, &out));
    try std.testing.expectError(error.TooLong, headerPath("[a.b.c.d]", &tiny, &out));
}

test "toml: key decodes bare and quoted keys" {
    var buf: [64]u8 = undefined;

    try std.testing.expectEqualStrings("layout", try key("layout", &buf));
    try std.testing.expectEqualStrings("<Space>t", try key("\"<Space>t\"", &buf));
    try std.testing.expectEqualStrings("é", try key("'é'", &buf));
    try std.testing.expectEqualStrings("a\nb", try key("\"a\\nb\"", &buf));
    try std.testing.expectEqualStrings("a\"b", try key("\"a\\\"b\"", &buf));
    try std.testing.expectEqualStrings("a\\b", try key("\"a\\\\b\"", &buf));
    try std.testing.expectEqualStrings("é", try key("\"\\u00e9\"", &buf));
    try std.testing.expectEqualStrings("k-1_A", try key("k-1_A", &buf));
    try std.testing.expectEqualStrings("x", try key("  \"x\"  ", &buf));

    try std.testing.expectError(error.Syntax, key("", &buf));
    try std.testing.expectError(error.Syntax, key("\"\"", &buf));
    try std.testing.expectError(error.Syntax, key("''", &buf));
    try std.testing.expectError(error.Syntax, key("\"a", &buf));
    try std.testing.expectError(error.Syntax, key("'a", &buf));
    try std.testing.expectError(error.Syntax, key("\"\\q\"", &buf));
    try std.testing.expectError(error.Syntax, key("\"\\uD800\"", &buf));
    try std.testing.expectError(error.Syntax, key("\"\\u110G\"", &buf));
    try std.testing.expectError(error.Syntax, key("\"\\U00110000\"", &buf));
    try std.testing.expectError(error.Syntax, key("\"\\u12\"", &buf));
    try std.testing.expectError(error.Syntax, key("a b", &buf));
    try std.testing.expectError(error.Syntax, key("\"a\" junk", &buf));
    try std.testing.expectError(error.Syntax, key("\"\"\"a\"\"\"", &buf));
    try std.testing.expectError(error.Syntax, key("'''a'''", &buf));

    var small: [2]u8 = undefined;
    try std.testing.expectError(error.TooLong, key("abc", &small));
    var one: [1]u8 = undefined;
    try std.testing.expectError(error.TooLong, key("\"\\u00e9\"", &one));
}

test "toml: scalar decodes strings, booleans and numbers" {
    var buf: [64]u8 = undefined;

    const s1 = try scalar("\"a\\nb\"", &buf);
    try std.testing.expectEqualStrings("a\nb", s1.string);
    const s2 = try scalar("'literal'", &buf);
    try std.testing.expectEqualStrings("literal", s2.string);
    const s3 = try scalar("\"\"", &buf);
    try std.testing.expectEqualStrings("", s3.string);

    try std.testing.expect((try scalar("true", &buf)).boolean);
    try std.testing.expect(!(try scalar("false", &buf)).boolean);

    try std.testing.expectEqual(@as(i64, -12), (try scalar("-12", &buf)).integer);
    try std.testing.expectEqual(@as(i64, 7), (try scalar("+7", &buf)).integer);
    try std.testing.expectEqual(@as(f64, 1.25), (try scalar("1.25", &buf)).float);
    try std.testing.expectEqual(@as(f64, 1000.0), (try scalar("1e3", &buf)).float);

    try std.testing.expectError(error.Syntax, scalar("nan", &buf));
    try std.testing.expectError(error.Syntax, scalar("inf", &buf));
    try std.testing.expectError(error.Syntax, scalar("-inf", &buf));
    try std.testing.expectError(error.Syntax, scalar("1_000", &buf));
    try std.testing.expectError(error.Syntax, scalar("1.2.3", &buf));
    try std.testing.expectError(error.Syntax, scalar("\"x\" junk", &buf));
    try std.testing.expectError(error.Syntax, scalar("[1]", &buf));
    try std.testing.expectError(error.Syntax, scalar("", &buf));
    try std.testing.expectError(error.Syntax, scalar("1e999", &buf));
    try std.testing.expectError(error.Syntax, scalar(".5", &buf));
    try std.testing.expectError(error.Syntax, scalar("1.", &buf));
    try std.testing.expectError(error.Syntax, scalar("\"unterminated", &buf));
    try std.testing.expectError(error.Syntax, scalar("\"\\x\"", &buf));
    try std.testing.expectError(error.Syntax, scalar("'a", &buf));
    try std.testing.expectError(error.Syntax, scalar("9223372036854775808", &buf));

    var small: [2]u8 = undefined;
    try std.testing.expectError(error.TooLong, scalar("\"abc\"", &small));
}

test "toml: arrayUnclosed detects an array spanning lines" {
    const t = std.testing;
    try t.expect(arrayUnclosed("mono = ["));
    try t.expect(arrayUnclosed("mono = [\"a\","));
    try t.expect(!arrayUnclosed("mono = [\"a\"]"));
    try t.expect(!arrayUnclosed("mono = [\"a]\"]"));
    try t.expect(!arrayUnclosed("zoom = 1"));
    try t.expect(!arrayUnclosed("only a key"));
}

test "toml: stringArray parses quoted lists" {
    var buf: [64]u8 = undefined;
    var names: [4][]const u8 = undefined;

    try std.testing.expectEqual(@as(usize, 2), try stringArray("[\"Noto Sans\", 'Arial',]", &buf, &names));
    try std.testing.expectEqualStrings("Noto Sans", names[0]);
    try std.testing.expectEqualStrings("Arial", names[1]);

    try std.testing.expectEqual(@as(usize, 0), try stringArray("[]", &buf, &names));
    try std.testing.expectEqual(@as(usize, 0), try stringArray("  [  ]  ", &buf, &names));

    try std.testing.expectEqual(@as(usize, 1), try stringArray("[\"a,b\\nc\"]", &buf, names[0..1]));
    try std.testing.expectEqualStrings("a,b\nc", names[0]);

    try std.testing.expectError(error.Syntax, stringArray("[\"a\"] junk", &buf, &names));
    try std.testing.expectError(error.Syntax, stringArray("[1]", &buf, &names));
    try std.testing.expectError(error.Syntax, stringArray("[a]", &buf, &names));
    try std.testing.expectError(error.Syntax, stringArray("[1, \"a\"]", &buf, &names));
    try std.testing.expectError(error.Syntax, stringArray("[\"a\" \"b\"]", &buf, &names));
    try std.testing.expectError(error.Syntax, stringArray("[\"a\"", &buf, &names));
    try std.testing.expectError(error.Syntax, stringArray("\"a\"", &buf, &names));
    try std.testing.expectError(error.Syntax, stringArray("[\"a\",,]", &buf, &names));
    try std.testing.expectError(error.Syntax, stringArray("[\"\\q\"]", &buf, &names));

    var two: [2][]const u8 = undefined;
    try std.testing.expectError(error.TooMany, stringArray("[\"a\", \"b\", \"c\"]", &buf, &two));

    var tiny: [3]u8 = undefined;
    try std.testing.expectError(error.TooLong, stringArray("[\"abcd\"]", &tiny, &names));
}

test "toml: splitPair splits at the first unquoted equals" {
    const p = splitPair("a = 1").?;
    try std.testing.expectEqualStrings("a", p.key);
    try std.testing.expectEqualStrings("1", p.value);

    const q = splitPair("  \"a=b\" = \"c=d\" ").?;
    try std.testing.expectEqualStrings("\"a=b\"", q.key);
    try std.testing.expectEqualStrings("\"c=d\"", q.value);

    const r = splitPair("x = \"a\\\"=b\"").?;
    try std.testing.expectEqualStrings("x", r.key);
    try std.testing.expectEqualStrings("\"a\\\"=b\"", r.value);

    const e = splitPair("= 1").?;
    try std.testing.expectEqualStrings("", e.key);
    try std.testing.expectEqualStrings("1", e.value);

    try std.testing.expect(splitPair("no equals") == null);
    try std.testing.expect(splitPair("\"a=b\"") == null);
}

test "toml: arbitrary bytes never crash" {
    var prng: std.Random.DefaultPrng = .init(0x746f6d6c);
    const random = prng.random();
    var raw: [128]u8 = undefined;
    var scratch: [256]u8 = undefined;
    var names: [limits.font_families_max][]const u8 = undefined;
    var out: [8][]const u8 = undefined;
    for (0..20_000) |_| {
        const len = random.uintAtMost(usize, raw.len);
        for (raw[0..len]) |*b| b.* = random.uintLessThan(u8, 128);
        const s = statement(raw[0..len]);
        _ = headerPath(s, &scratch, &out) catch {};
        if (splitPair(s)) |pair| {
            _ = key(pair.key, &scratch) catch {};
            _ = scalar(pair.value, &scratch) catch {};
            _ = stringArray(pair.value, &scratch, &names) catch {};
        }
    }
}
