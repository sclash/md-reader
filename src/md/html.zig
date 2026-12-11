//! The HTML subset of GitHub's sanitizer (DESIGN §14): a tolerant tokenizer for the raw HTML
//! cmark leaves in the IR, the allowlist of tags and attributes, and an entity decoder.
//!
//! Tolerant means: a tag that never closes is dropped, a stray `<` is text, an attribute
//! without a value is empty, a duplicated attribute keeps its first value, comments and
//! declarations are dropped, and unknown tags are dropped while their text is kept (the
//! bridge's job). It never allocates: attributes are written into a caller slice, and decoded
//! text into a caller buffer.
//!
//! Everything here is bounded: `limits.html_attrs_max` attributes per tag, `limits.html_depth_max`
//! open elements in the bridge. The tokenizer walks its input once.
const std = @import("std");
const limits = @import("limits");

const assert = std.debug.assert;

/// The allowlist, in the order of DESIGN §14. `unknown` is every other tag: the bridge drops the
/// tag and keeps its text. `test` and `script`/`style` are not allowed either, but the tokenizer
/// knows their raw-text content (no tags inside).
pub const Element = enum(u8) {
    a,
    b,
    blockquote,
    br,
    code,
    dd,
    del,
    details,
    div,
    dl,
    dt,
    em,
    h1,
    h2,
    h3,
    h4,
    h5,
    h6,
    hr,
    i,
    img,
    ins,
    kbd,
    li,
    ol,
    p,
    picture,
    pre,
    q,
    rp,
    rt,
    ruby,
    s,
    samp,
    source,
    strike,
    strong,
    sub,
    summary,
    sup,
    table,
    tbody,
    td,
    tfoot,
    th,
    thead,
    tr,
    tt,
    ul,
    @"var",
    unknown,

    /// The element a tag name names, ASCII case-insensitively. Unknown names are `.unknown`.
    pub fn fromName(name: []const u8) Element {
        inline for (@typeInfo(Element).@"enum".field_names) |field_name| {
            if (name.len == field_name.len and std.ascii.eqlIgnoreCase(field_name, name)) {
                return @field(Element, field_name);
            }
        }
        return .unknown;
    }

    /// A tag with no end tag and no content.
    pub fn isVoid(self: Element) bool {
        return switch (self) {
            .br, .hr, .img, .source => true,
            else => false,
        };
    }

    /// Content the HTML tokenizer reads as raw text (no tags inside) even though the allowlist
    /// drops the element. `script` and `style` are not `Element`s; the bridge checks the names.
    pub fn isBlock(self: Element) bool {
        return switch (self) {
            .blockquote,
            .details,
            .div,
            .dl,
            .dt,
            .dd,
            .h1,
            .h2,
            .h3,
            .h4,
            .h5,
            .h6,
            .hr,
            .li,
            .ol,
            .p,
            .pre,
            .summary,
            .table,
            .tbody,
            .td,
            .tfoot,
            .th,
            .thead,
            .tr,
            .ul,
            => true,
            else => false,
        };
    }
};

/// One attribute of a start tag: raw name and raw value (entities not decoded; the bridge
/// decodes the few values it keeps). A value-less attribute has an empty value.
pub const Attribute = struct {
    name: []const u8,
    value: []const u8 = "",
};

pub const Tag = struct {
    name: []const u8,
    closing: bool = false,
    self_closing: bool = false,
    attrs: []const Attribute = &.{},
    /// The `<` that starts the tag.
    start: usize,
    /// The first byte after the tag.
    end: usize,

    pub fn element(self_tag: *const Tag) Element {
        return Element.fromName(self_tag.name);
    }

    pub fn attr(self_tag: *const Tag, name: []const u8) ?[]const u8 {
        for (self_tag.attrs) |attribute| {
            if (std.ascii.eqlIgnoreCase(attribute.name, name)) return attribute.value;
        }
        return null;
    }
};

pub const Token = union(enum) {
    text: []const u8,
    /// A start or end tag. The attributes are in the tokenizer's caller slice until the next
    /// `next` call.
    tag: Tag,
    comment,
    declaration,
    /// A `<` that doesn't begin a tag: one text byte, so the caller keeps it.
    literal_less_than,
};

/// A single-pass tokenizer. `attrs` is the caller's attribute storage; a tag with more
/// attributes keeps the first `attrs.len` and drops the rest (HTML's duplicate rule keeps the
/// first, and an attacker's 10 000 attributes cost nothing).
pub const Tokenizer = struct {
    input: []const u8,
    pos: usize = 0,
    attrs: []Attribute,

    pub fn init(input: []const u8, attrs: []Attribute) Tokenizer {
        return .{ .input = input, .attrs = attrs };
    }

    pub fn atEnd(self: *const Tokenizer) bool {
        return self.pos >= self.input.len;
    }

    /// The next token, or null at the end.
    pub fn next(self: *Tokenizer) ?Token {
        if (self.pos >= self.input.len) return null;
        if (self.input[self.pos] != '<') return .{ .text = self.text() };
        const rest = self.input[self.pos..];
        if (std.mem.startsWith(u8, rest, "<!--")) return self.comment();
        if (std.mem.startsWith(u8, rest, "<!") or std.mem.startsWith(u8, rest, "<?")) return self.declaration();
        if (rest.len >= 2 and rest[1] == '/') return self.endTag();
        if (rest.len < 2 or !std.ascii.isAlphabetic(rest[1])) {
            self.pos += 1;
            return .literal_less_than;
        }
        return self.startTag();
    }

    fn text(self: *Tokenizer) []const u8 {
        const start = self.pos;
        const end = std.mem.indexOfScalarPos(u8, self.input, start, '<') orelse self.input.len;
        self.pos = end;
        return self.input[start..end];
    }

    fn comment(self: *Tokenizer) Token {
        const start = self.pos;
        const end = std.mem.indexOfPos(u8, self.input, start + 4, "-->");
        self.pos = if (end) |at| at + 3 else self.input.len;
        return .comment;
    }

    fn declaration(self: *Tokenizer) Token {
        const end = std.mem.indexOfScalarPos(u8, self.input, self.pos + 2, '>');
        self.pos = if (end) |at| at + 1 else self.input.len;
        return .declaration;
    }

    fn endTag(self: *Tokenizer) ?Token {
        assert(self.input[self.pos] == '<' and self.pos + 1 < self.input.len and self.input[self.pos + 1] == '/');
        var i = self.pos + 2;
        const name_start = i;
        while (i < self.input.len and (std.ascii.isAlphanumeric(self.input[i]) or self.input[i] == '-' or self.input[i] == ':')) i += 1;
        if (i == name_start) {
            // `</>` or `</ >`: not an end tag; a literal `<`.
            self.pos += 1;
            return .literal_less_than;
        }
        const name = self.input[name_start..i];
        const start = self.pos;
        const end = std.mem.indexOfScalarPos(u8, self.input, i, '>') orelse self.input.len;
        self.pos = if (end < self.input.len) end + 1 else self.input.len;
        return .{ .tag = .{ .name = name, .closing = true, .start = start, .end = self.pos } };
    }

    fn startTag(self: *Tokenizer) Token {
        assert(self.input[self.pos] == '<');
        const start = self.pos;
        var i = self.pos + 1;
        const name_start = i;
        while (i < self.input.len and (std.ascii.isAlphanumeric(self.input[i]) or self.input[i] == '-' or self.input[i] == ':')) i += 1;
        const name = self.input[name_start..i];
        var count: usize = 0;
        var self_closing = false;
        var closed = false;
        while (i < self.input.len) {
            while (i < self.input.len and std.ascii.isWhitespace(self.input[i])) i += 1;
            if (i >= self.input.len) break;
            if (self.input[i] == '>') {
                i += 1;
                closed = true;
                break;
            }
            if (self.input[i] == '/' and i + 1 < self.input.len and self.input[i + 1] == '>') {
                i += 2;
                self_closing = true;
                closed = true;
                break;
            }
            // Attribute name.
            const attr_start = i;
            while (i < self.input.len and !std.ascii.isWhitespace(self.input[i]) and self.input[i] != '=' and self.input[i] != '>' and self.input[i] != '/') i += 1;
            if (i == attr_start) {
                i += 1; // a stray `=`, `/` or quote: skip it and keep going
                continue;
            }
            const attr_name = self.input[attr_start..i];
            while (i < self.input.len and std.ascii.isWhitespace(self.input[i])) i += 1;
            var value: []const u8 = "";
            if (i < self.input.len and self.input[i] == '=') {
                i += 1;
                while (i < self.input.len and std.ascii.isWhitespace(self.input[i])) i += 1;
                if (i < self.input.len and (self.input[i] == '"' or self.input[i] == '\'')) {
                    const quote = self.input[i];
                    i += 1;
                    const value_start = i;
                    while (i < self.input.len and self.input[i] != quote) i += 1;
                    value = self.input[value_start..i];
                    if (i < self.input.len) i += 1; // the closing quote
                } else {
                    const value_start = i;
                    while (i < self.input.len and !std.ascii.isWhitespace(self.input[i]) and self.input[i] != '>') i += 1;
                    value = self.input[value_start..i];
                }
            }
            if (count < self.attrs.len) {
                // First one wins, as HTML's duplicate-attribute rule says.
                var duplicate = false;
                for (self.attrs[0..count]) |existing| {
                    if (std.ascii.eqlIgnoreCase(existing.name, attr_name)) {
                        duplicate = true;
                        break;
                    }
                }
                if (!duplicate) {
                    self.attrs[count] = .{ .name = attr_name, .value = value };
                    count += 1;
                }
            }
        }
        self.pos = if (closed) i else self.input.len;
        return .{ .tag = .{
            .name = name,
            .attrs = self.attrs[0..count],
            .self_closing = self_closing,
            .start = start,
            .end = self.pos,
        } };
    }

    /// Skips raw text up to the matching `</name>` (script/style/textarea/title). Returns false
    /// when the end tag is missing (the rest of the input is raw text).
    pub fn skipRawText(self: *Tokenizer, name: []const u8) void {
        var i = self.pos;
        while (i < self.input.len) {
            const at = std.mem.indexOfScalarPos(u8, self.input, i, '<') orelse {
                self.pos = self.input.len;
                return;
            };
            if (at + 2 + name.len <= self.input.len and self.input[at + 1] == '/' and
                std.ascii.eqlIgnoreCase(self.input[at + 2 ..][0..name.len], name))
            {
                self.pos = at;
                return;
            }
            i = at + 1;
        }
        self.pos = self.input.len;
    }
};

/// Decodes HTML character references (`&amp;`, `&#38;`, `&#x26;`) into `out`, which must hold
/// at least `input.len` bytes (decoding never grows: the shortest unknown reference is 2 bytes
/// and writes both). Returns the used prefix of `out`.
pub fn decodeEntities(input: []const u8, out: []u8) []u8 {
    assert(out.len >= input.len);
    var i: usize = 0;
    var n: usize = 0;
    while (i < input.len) {
        if (input[i] != '&') {
            out[n] = input[i];
            n += 1;
            i += 1;
            continue;
        }
        if (decodeOne(input[i..], out[n..])) |used| {
            n += used.out;
            i += used.in;
            continue;
        }
        out[n] = '&';
        n += 1;
        i += 1;
    }
    return out[0..n];
}

const Decoded = struct { in: usize, out: usize };

fn decodeOne(input: []const u8, out: []u8) ?Decoded {
    assert(input.len > 0 and input[0] == '&');
    const semicolon = std.mem.indexOfScalar(u8, input[1..], ';') orelse return null;
    const body = input[1..][0..semicolon];
    const end = semicolon + 2;
    if (body.len == 0) return null;
    if (body[0] == '#') {
        const digits = body[1..];
        if (digits.len == 0) return null;
        const hex = digits.len > 1 and (digits[0] == 'x' or digits[0] == 'X');
        const number = if (hex) digits[1..] else digits;
        if (number.len == 0) return null;
        var value: u32 = 0;
        const base: u32 = if (hex) 16 else 10;
        for (number) |byte| {
            const digit: u32 = switch (byte) {
                '0'...'9' => byte - '0',
                'a'...'f' => byte - 'a' + 10,
                'A'...'F' => byte - 'A' + 10,
                else => return null,
            };
            if (value > 0x10FFFF / base) return null;
            value = value * base + digit;
            if (value > 0x10FFFF) return null;
        }
        if (value == 0 or (value >= 0xD800 and value <= 0xDFFF)) {
            const replacement = "\u{FFFD}";
            @memcpy(out[0..replacement.len], replacement);
            return .{ .in = end, .out = replacement.len };
        }
        const written = std.unicode.utf8Encode(@intCast(value), out) catch {
            const replacement = "\u{FFFD}";
            @memcpy(out[0..replacement.len], replacement);
            return .{ .in = end, .out = replacement.len };
        };
        return .{ .in = end, .out = written };
    }
    const replacement = named.get(body) orelse return null;
    @memcpy(out[0..replacement.len], replacement);
    return .{ .in = end, .out = replacement.len };
}

/// The named references READMEs use. HTML5 has 2 231; the ones beyond this table stay literal,
/// which is what an unknown entity is in a browser too. Add a name here when a document needs
/// it (the token is deterministic, so a test pins each one).
const named = std.StaticStringMap([]const u8).initComptime(.{
    .{ "amp", "&" },
    .{ "lt", "<" },
    .{ "gt", ">" },
    .{ "quot", "\"" },
    .{ "apos", "'" },
    .{ "nbsp", "\u{00A0}" },
    .{ "copy", "\u{00A9}" },
    .{ "reg", "\u{00AE}" },
    .{ "trade", "\u{2122}" },
    .{ "hellip", "\u{2026}" },
    .{ "mdash", "\u{2014}" },
    .{ "ndash", "\u{2013}" },
    .{ "laquo", "\u{00AB}" },
    .{ "raquo", "\u{00BB}" },
    .{ "lsquo", "\u{2018}" },
    .{ "rsquo", "\u{2019}" },
    .{ "ldquo", "\u{201C}" },
    .{ "rdquo", "\u{201D}" },
    .{ "bull", "\u{2022}" },
    .{ "middot", "\u{00B7}" },
    .{ "times", "\u{00D7}" },
    .{ "divide", "\u{00F7}" },
    .{ "deg", "\u{00B0}" },
    .{ "plusmn", "\u{00B1}" },
    .{ "frac12", "\u{00BD}" },
    .{ "frac14", "\u{00BC}" },
    .{ "frac34", "\u{00BE}" },
    .{ "sup2", "\u{00B2}" },
    .{ "sup3", "\u{00B3}" },
    .{ "micro", "\u{00B5}" },
    .{ "para", "\u{00B6}" },
    .{ "sect", "\u{00A7}" },
    .{ "dagger", "\u{2020}" },
    .{ "Dagger", "\u{2021}" },
    .{ "permil", "\u{2030}" },
    .{ "prime", "\u{2032}" },
    .{ "Prime", "\u{2033}" },
    .{ "euro", "\u{20AC}" },
    .{ "pound", "\u{00A3}" },
    .{ "yen", "\u{00A5}" },
    .{ "cent", "\u{00A2}" },
    .{ "larr", "\u{2190}" },
    .{ "rarr", "\u{2192}" },
    .{ "uarr", "\u{2191}" },
    .{ "darr", "\u{2193}" },
    .{ "harr", "\u{2194}" },
    .{ "ensp", "\u{2002}" },
    .{ "emsp", "\u{2003}" },
    .{ "thinsp", "\u{2009}" },
    .{ "zwnj", "\u{200C}" },
    .{ "zwj", "\u{200D}" },
    .{ "check", "\u{2713}" },
    .{ "cross", "\u{2717}" },
    .{ "star", "\u{2606}" },
    .{ "hearts", "\u{2665}" },
});

/// The value of a `media` attribute that selects one of a `<picture>`'s sources by theme:
/// `any` (a source without a condition, or one this renderer ignores), `dark`, `light`, or
/// `unsupported` (a media query that isn't a colour-scheme preference: skip the source, as a
/// browser does when the query doesn't match).
pub const Media = enum(u8) { any, dark, light, unsupported };

/// `prefers-color-scheme: dark|light` (case-insensitive) inside a `media` value; other
/// conditions make the source unsupported (mdr doesn't evaluate widths or resolutions).
pub fn media(value: []const u8) Media {
    if (value.len == 0) return .any;
    if (!containsIgnoreCase(value, "prefers-color-scheme")) return .unsupported;
    const after = indexOfIgnoreCase(value, "prefers-color-scheme") + "prefers-color-scheme".len;
    var rest = value[after..];
    // `: dark`, `:dark`, ` : light`; a stray `and (...)` still names only one scheme.
    if (std.mem.indexOfScalar(u8, rest, ':')) |colon| {
        rest = std.mem.trimStart(u8, rest[colon + 1 ..], " \t");
        if (startsWithIgnoreCase(rest, "dark")) return .dark;
        if (startsWithIgnoreCase(rest, "light")) return .light;
    }
    return .unsupported;
}

/// The URL of the first candidate in a `srcset` value (`a.png 1x, b.png 2x` → `a.png`).
/// A `data:` URL contains the comma that separates its metadata from its payload, so for it the
/// candidate ends at whitespace only (the HTML `srcset` grammar says the same).
pub fn srcsetUrl(value: []const u8) []const u8 {
    var i: usize = 0;
    while (i < value.len and std.ascii.isWhitespace(value[i])) i += 1;
    const start = i;
    const is_data = startsWithIgnoreCase(value[start..], "data:");
    while (i < value.len and !std.ascii.isWhitespace(value[i]) and (is_data or value[i] != ',')) i += 1;
    return value[start..i];
}

/// A numeric HTML width/height attribute in CSS px, or 0 when it isn't one (percentages,
/// `auto`, negative values).
pub fn dimension(value: []const u8) u16 {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0) return 0;
    // `<img width="500">` and `width="500px"` are pixels; `%` is `dimensionPercent`'s.
    const digits = if (trimmed.len > 2 and std.ascii.eqlIgnoreCase(trimmed[trimmed.len - 2 ..], "px"))
        trimmed[0 .. trimmed.len - 2]
    else
        trimmed;
    if (digits.len == 0) return 0;
    for (digits) |byte| if (byte < '0' or byte > '9') return 0;
    const number = std.fmt.parseInt(u32, digits, 10) catch return 0;
    return @intCast(@min(number, std.math.maxInt(u16)));
}

/// `width="50%"` as a whole percent (0 when it isn't one; 100 % caps at 100).
pub fn dimensionPercent(value: []const u8) u8 {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len < 2 or trimmed[trimmed.len - 1] != '%') return 0;
    const digits = trimmed[0 .. trimmed.len - 1];
    for (digits) |byte| if (byte < '0' or byte > '9') return 0;
    const number = std.fmt.parseInt(u32, digits, 10) catch return 0;
    return @intCast(@min(number, 100));
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return indexOfIgnoreCase(haystack, needle) != haystack.len;
}

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) usize {
    if (needle.len == 0 or needle.len > haystack.len) return haystack.len;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return i;
    }
    return haystack.len;
}

fn startsWithIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return haystack.len >= needle.len and std.ascii.eqlIgnoreCase(haystack[0..needle.len], needle);
}

const testing = std.testing;

test "tokenizer: tags, attributes, text, comments and malformed input" {
    var attrs: [limits.html_attrs_max]Attribute = undefined;
    const input =
        \\<p align="center" class=hero data-x>Hello &amp; <b>world</b></p>
        \\<!-- a comment --><img src=a.png width=100 />
        \\<a href='https://e x'>link</a> 3 < 4 </nope>
    ;
    var tok: Tokenizer = .init(input, &attrs);
    var tags: u32 = 0;
    var text_bytes: usize = 0;
    while (tok.next()) |token| switch (token) {
        .tag => |tag| {
            tags += 1;
            if (!tag.closing and std.mem.eql(u8, tag.name, "p")) {
                try testing.expectEqualStrings("center", tag.attr("align").?);
                try testing.expectEqualStrings("hero", tag.attr("class").?);
                try testing.expectEqualStrings("", tag.attr("data-x").?);
            }
            if (!tag.closing and std.mem.eql(u8, tag.name, "img")) {
                try testing.expect(tag.self_closing);
                try testing.expectEqualStrings("a.png", tag.attr("src").?);
                try testing.expectEqualStrings("100", tag.attr("width").?);
            }
            if (!tag.closing and std.mem.eql(u8, tag.name, "a")) try testing.expectEqualStrings("https://e x", tag.attr("href").?);
        },
        .text => |bytes| text_bytes += bytes.len,
        .comment, .declaration => {},
        .literal_less_than => text_bytes += 1,
    };
    try testing.expectEqual(@as(u32, 8), tags); // p, b, /b, /p, img, a, /a, /nope
    try testing.expect(text_bytes > 0);
}

test "tokenizer: unterminated tags, quotes and stray `<`" {
    var attrs: [limits.html_attrs_max]Attribute = undefined;
    const input = "<div class=\"x>y\">a < b</div";
    var tok: Tokenizer = .init(input, &attrs);
    const first = tok.next().?;
    try testing.expectEqualStrings("div", first.tag.name);
    try testing.expectEqualStrings("x>y", first.tag.attr("class").?); // `>` inside quotes
    var saw_less_than = false;
    while (tok.next()) |token| switch (token) {
        .literal_less_than => saw_less_than = true,
        else => {},
    };
    try testing.expect(saw_less_than); // `a < b` keeps the `<`
}

test "tokenizer: duplicate attributes keep the first, over capacity is dropped" {
    var attrs: [2]Attribute = undefined;
    var tok: Tokenizer = .init("<p id=one id=two a=1 b=2 c=3>", &attrs);
    const tag = tok.next().?.tag;
    try testing.expectEqual(@as(usize, 2), tag.attrs.len);
    try testing.expectEqualStrings("one", tag.attr("id").?);
    try testing.expectEqualStrings("1", tag.attr("a").?);
    try testing.expect(tag.attr("b") == null);
    try testing.expect(tag.attr("c") == null);
}

test "entities: named, numeric, invalid and unknown" {
    var out: [128]u8 = undefined;
    try testing.expectEqualStrings("a & b < c \u{00A0}\u{2026}", decodeEntities("a &amp; b &lt; c &nbsp;&hellip;", &out));
    try testing.expectEqualStrings("A\u{1F600}\u{00E9}", decodeEntities("A&#x1F600;&#233;", &out));
    try testing.expectEqualStrings("\u{FFFD}", decodeEntities("&#0;", &out));
    try testing.expectEqualStrings("&bogus; &;&#;", decodeEntities("&bogus; &;&#;", &out));
    try testing.expectEqualStrings("&amp", decodeEntities("&amp", &out)); // no semicolon: literal
    try testing.expectEqualStrings("&LT;", decodeEntities("&LT;", &out)); // names are case-sensitive
}

test "media: colour schemes and unsupported queries" {
    try testing.expectEqual(Media.any, media(""));
    try testing.expectEqual(Media.dark, media("(prefers-color-scheme: dark)"));
    try testing.expectEqual(Media.light, media("(prefers-color-scheme:light)"));
    try testing.expectEqual(Media.dark, media("screen and (prefers-color-scheme: dark)"));
    try testing.expectEqual(Media.unsupported, media("(min-width: 600px)"));
    try testing.expectEqual(Media.unsupported, media("(prefers-color-scheme: no-preference)"));
}

test "srcset and dimensions" {
    try testing.expectEqualStrings("a.png", srcsetUrl(" a.png 1x, b.png 2x"));
    try testing.expectEqualStrings("a.png", srcsetUrl("a.png"));
    try testing.expectEqualStrings("", srcsetUrl("   "));
    // The comma in a data URL's metadata is not a candidate separator.
    try testing.expectEqualStrings("data:image/png;base64,AAAA", srcsetUrl("data:image/png;base64,AAAA 1x, b.png 2x"));
    try testing.expectEqual(@as(u16, 100), dimension("100"));
    try testing.expectEqual(@as(u16, 500), dimension("500px"));
    try testing.expectEqual(@as(u16, 500), dimension("500PX"));
    try testing.expectEqual(@as(u16, 0), dimension("50%"));
    try testing.expectEqual(@as(u16, 0), dimension("-3"));
    try testing.expectEqual(@as(u16, 0), dimension("auto"));
    try testing.expectEqual(@as(u16, 65535), dimension("999999"));
    try testing.expectEqual(@as(u8, 50), dimensionPercent("50%"));
    try testing.expectEqual(@as(u8, 100), dimensionPercent(" 150% "));
    try testing.expectEqual(@as(u8, 0), dimensionPercent("500px"));
    try testing.expectEqual(@as(u8, 0), dimensionPercent("%"));
}

test "element names: allowlist, case and unknown" {
    try testing.expectEqual(Element.img, Element.fromName("IMG"));
    try testing.expectEqual(Element.strong, Element.fromName("strong"));
    try testing.expectEqual(Element.unknown, Element.fromName("script"));
    try testing.expect(Element.br.isVoid() and !Element.p.isVoid());
    try testing.expect(Element.details.isBlock() and !Element.kbd.isBlock());
}

// A fixed-seed fuzz: arbitrary bytes must terminate and never read out of bounds. The bridge's
// fuzz feeds the same bytes through the IR (M5 task 4).
test "fuzz: arbitrary bytes tokenize within the bounds" {
    var prng: std.Random.DefaultPrng = .init(0x68746d6c); // "html"
    const random = prng.random();
    var buffer: [512]u8 = undefined;
    var attrs: [limits.html_attrs_max]Attribute = undefined;
    for (0..2_000) |_| {
        const len = random.uintLessThan(usize, buffer.len + 1);
        random.bytes(buffer[0..len]);
        var tok: Tokenizer = .init(buffer[0..len], &attrs);
        var steps: u32 = 0;
        while (tok.next()) |token| {
            steps += 1;
            try testing.expect(steps <= len + 2);
            switch (token) {
                .tag => |tag| for (tag.attrs) |attribute| try testing.expect(attribute.name.len > 0),
                else => {},
            }
        }
        try testing.expect(tok.atEnd());
    }
}
