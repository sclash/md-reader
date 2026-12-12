//! TeX tokenizer and parser (DESIGN §12): the subset 7a lays out. Input is the inner text of
//! `$…$` / `$$…$$` / a ```math fence. Output is a node list (a `Node` array supplied by the
//! caller, bounded by `limits.math_nodes_max`) whose linked `next` fields form math lists.
//!
//! Grammar: atoms (`{…}`, symbols, `\frac`, `\sqrt`, `\text`, `\operatorname`, alphabet switches,
//! accents, `\left…\right`, spacing) followed by `^`/`_` scripts. Unknown commands, `&`, `$` and
//! the M7b environments are parse errors: the caller renders the TeX source in the caution colour
//! rather than drawing something wrong. Nothing here allocates or recurses past `math_depth_max`.
const std = @import("std");
const limits = @import("limits");
const symbols = @import("symbols.zig");

pub const none = std.math.maxInt(u32);

pub const Error = error{ Parse, TooComplex };

pub const Kind = enum(u8) {
    /// A linked list of atoms (the whole expression, a group's body, a script argument).
    list,
    /// `{…}`
    group,
    /// A run of literal characters (`text_start..+text_len`; alphabet applied at layout).
    run,
    /// One symbol: `cp` is its codepoint, `class` its atom class.
    symbol,
    /// `\frac{…}{…}`: `a` is the numerator, `b` the denominator.
    fraction,
    /// `\sqrt[n]{…}`: `a` the radicand, `b` the degree (or `none`).
    radical,
    /// A base with scripts: `a` base, `b` superscript, `c` subscript.
    scripts,
    /// `\hat{…}` and friends: `a` the base, `cp` the accent.
    accent,
    /// `\text{…}`: literal text (`text_start..+text_len`), laid out upright with text spacing.
    text,
    /// `\operatorname{…}` (and `\lim`): `a` a text node; `class` is `.op`.
    operatorname,
    /// `\mathbf{…}` and friends: `a` the body, `alphabet` the mapping.
    alphabet,
    /// `\left…\right`: `a` the body, `cp` the opening delimiter, `cp2` the closing one (0: none).
    left_right,
    /// A spacing command, `mu` in 1/18 em.
    space,
};

pub const Node = struct {
    kind: Kind,
    next: u32 = none,
    /// The first child / list head, depending on `kind`.
    a: u32 = none,
    b: u32 = none,
    c: u32 = none,
    class: symbols.Class = .ord,
    cp: u21 = 0,
    cp2: u21 = 0,
    text_start: u32 = 0,
    text_len: u32 = 0,
    alphabet: symbols.Alphabet = .math,
    mu: i16 = 0,
    limits: bool = false,
};

/// Parses `tex` into `nodes`; returns the head of the expression's math list (or `none`).
pub fn parse(tex: []const u8, nodes: []Node) Error!u32 {
    var parser: Parser = .{ .tex = tex, .nodes = nodes };
    return parser.parseList(.eof);
}

const Stop = enum { eof, brace, right, bracket };

const Parser = struct {
    tex: []const u8,
    pos: usize = 0,
    nodes: []Node,
    count: u32 = 0,
    depth: u32 = 0,

    fn parseList(parser: *Parser, stop: Stop) Error!u32 {
        if (parser.depth == limits.math_depth_max) return error.TooComplex;
        parser.depth += 1;
        defer parser.depth -= 1;
        var head: u32 = none;
        var tail: u32 = none;
        while (true) {
            parser.skipSpace();
            if (parser.pos == parser.tex.len) break;
            switch (stop) {
                .brace => if (parser.peek() == '}') break,
                .right => if (parser.atRightCommand()) break,
                .bracket => if (parser.peek() == ']') break,
                .eof => {},
            }
            const atom = try parser.parseAtom();
            if (atom == none) continue;
            if (head == none) head = atom else parser.node(tail).next = atom;
            var last = atom;
            while (parser.node(last).next != none) last = parser.node(last).next;
            tail = last;
        }
        return head;
    }

    fn parseAtom(parser: *Parser) Error!u32 {
        const base = try parser.parseBase();
        var sup: u32 = none;
        var sub: u32 = none;
        while (true) {
            parser.skipSpace();
            const c = parser.peek();
            if (c == '^') {
                parser.pos += 1;
                if (sup != none) return error.Parse; // double superscript
                sup = try parser.parseArgument();
            } else if (c == '_') {
                parser.pos += 1;
                if (sub != none) return error.Parse; // double subscript
                sub = try parser.parseArgument();
            } else break;
        }
        if (sup == none and sub == none) return base;
        if (base == none) return parser.add(.{ .kind = .scripts, .b = sup, .c = sub });
        return parser.add(.{ .kind = .scripts, .a = base, .b = sup, .c = sub });
    }

    fn parseBase(parser: *Parser) Error!u32 {
        parser.skipSpace();
        if (parser.pos == parser.tex.len) return none;
        const c = parser.peek();
        switch (c) {
            '{' => {
                parser.pos += 1;
                const body = try parser.parseList(.brace);
                try parser.expect('}');
                return parser.add(.{ .kind = .group, .a = body });
            },
            '\\' => return parser.parseCommand(),
            '}', ']' => return error.Parse,
            '&', '#', '$' => return error.Parse,
            '^', '_' => return none, // an empty base: the script attaches to an empty group
            else => {},
        }
        return parser.parseRun();
    }

    /// A run of ordinary characters (everything up to white space, an escape, a brace, a script
    /// marker or another special). The layout maps letters through the current alphabet.
    fn parseRun(parser: *Parser) Error!u32 {
        const start = parser.pos;
        while (parser.pos < parser.tex.len) {
            const byte = parser.tex[parser.pos];
            if (byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r') break;
            if (byte == '%') break; // a comment starts here
            if (byte == '\\' or byte == '{' or byte == '}' or byte == '^' or byte == '_' or
                byte == '&' or byte == '#' or byte == '$' or byte == ']' or byte == '[') break;
            const len = utf8Len(byte);
            if (parser.pos + len > parser.tex.len) return error.Parse;
            parser.pos += len;
        }
        if (parser.pos == start) return error.Parse;
        return parser.add(.{ .kind = .run, .text_start = @intCast(start), .text_len = @intCast(parser.pos - start) });
    }

    fn parseCommand(parser: *Parser) Error!u32 {
        parser.pos += 1; // the backslash
        const start = parser.pos;
        const first = parser.peek();
        if (isAsciiLetter(first)) {
            while (parser.pos < parser.tex.len and isAsciiLetter(parser.tex[parser.pos])) parser.pos += 1;
        } else if (parser.pos < parser.tex.len) {
            parser.pos += utf8Len(first);
        }
        const name = parser.tex[start..parser.pos];
        if (std.mem.eql(u8, name, "frac") or std.mem.eql(u8, name, "dfrac") or std.mem.eql(u8, name, "tfrac")) {
            const numerator = try parser.parseArgument();
            const denominator = try parser.parseArgument();
            return parser.add(.{ .kind = .fraction, .a = numerator, .b = denominator });
        }
        if (std.mem.eql(u8, name, "sqrt")) {
            parser.skipSpace();
            var degree: u32 = none;
            if (parser.peek() == '[') {
                parser.pos += 1;
                degree = try parser.parseList(.bracket);
                try parser.expect(']');
            }
            const radicand = try parser.parseArgument();
            return parser.add(.{ .kind = .radical, .a = radicand, .b = degree });
        }
        if (std.mem.eql(u8, name, "text") or std.mem.eql(u8, name, "textrm") or std.mem.eql(u8, name, "mbox")) {
            const ref = try parser.parseRawArgument();
            return parser.add(.{ .kind = .text, .text_start = ref.start, .text_len = ref.len });
        }
        if (std.mem.eql(u8, name, "operatorname")) {
            var limits_flag = false;
            if (parser.peek() == '*') {
                parser.pos += 1;
                limits_flag = true;
            }
            const ref = try parser.parseRawArgument();
            const text = try parser.add(.{ .kind = .text, .text_start = ref.start, .text_len = ref.len });
            return parser.add(.{ .kind = .operatorname, .a = text, .class = .op, .limits = limits_flag });
        }
        if (alphabetOf(name)) |alphabet| {
            const body = try parser.parseArgument();
            return parser.add(.{ .kind = .alphabet, .a = body, .alphabet = alphabet });
        }
        if (accentOf(name)) |accent| {
            const body = try parser.parseArgument();
            return parser.add(.{ .kind = .accent, .a = body, .cp = accent });
        }
        if (std.mem.eql(u8, name, "left")) {
            const open = try parser.parseDelimiter();
            const body = try parser.parseList(.right);
            if (!parser.atRightCommand()) return error.Parse; // unmatched \left
            parser.pos += "\\right".len;
            const close = try parser.parseDelimiter();
            return parser.add(.{ .kind = .left_right, .a = body, .cp = open, .cp2 = close });
        }
        if (std.mem.eql(u8, name, "right")) return error.Parse; // \right without \left
        if (symbols.spacingCommand(name)) |mu| return parser.add(.{ .kind = .space, .mu = mu });
        // Named functions set upright with operator spacing (`\sin`, `\log`, …).
        if (functionOf(name)) |function_name| {
            const limits_flag = isLimitFunction(function_name);
            const text = try parser.add(.{ .kind = .text, .text_start = @intCast(start), .text_len = @intCast(function_name.len) });
            return parser.add(.{ .kind = .operatorname, .a = text, .class = .op, .limits = limits_flag });
        }
        if (symbols.lookup(name)) |symbol| {
            if (symbol.cp == 0) {
                // `\lim`: an operator name that takes limits.
                const text = try parser.add(.{ .kind = .text, .text_start = @intCast(start), .text_len = @intCast(name.len) });
                return parser.add(.{ .kind = .operatorname, .a = text, .class = .op, .limits = symbol.limits });
            }
            return parser.add(.{ .kind = .symbol, .cp = symbol.cp, .class = symbol.class, .limits = symbol.limits });
        }
        // Escaped literal characters: `\{`, `\}`, `\%`, `\$`, `\&`, `\#`, `\_`, `\|`, `\\`.
        if (name.len == 1) {
            const cp: u21 = switch (name[0]) {
                '{', '}', '%', '$', '&', '#', '_' => name[0],
                '|' => 0x2016,
                else => return error.Parse, // `\\` (a line break) is M7b's aligned
            };
            return parser.add(.{ .kind = .symbol, .cp = cp, .class = symbols.charClass(cp) });
        }
        return error.Parse;
    }

    /// An argument: a braced group or one atom (`\frac12` is legal TeX).
    fn parseArgument(parser: *Parser) Error!u32 {
        parser.skipSpace();
        if (parser.pos == parser.tex.len) return error.Parse;
        if (parser.peek() == '{') {
            parser.pos += 1;
            const body = try parser.parseList(.brace);
            try parser.expect('}');
            return body;
        }
        if (parser.peek() == '\\') return parser.parseCommand();
        return parser.parseRunOne();
    }

    /// One literal character (a `\text` argument's or a single-character argument's).
    fn parseRunOne(parser: *Parser) Error!u32 {
        const start = parser.pos;
        parser.pos += utf8Len(parser.tex[parser.pos]);
        if (parser.pos > parser.tex.len) return error.Parse;
        return parser.add(.{ .kind = .run, .text_start = @intCast(start), .text_len = @intCast(parser.pos - start) });
    }

    /// `{…}` kept verbatim (escapes and all) for `\text` and `\operatorname`.
    fn parseRawArgument(parser: *Parser) Error!Ref {
        parser.skipSpace();
        try parser.expect('{');
        const start = parser.pos;
        var depth: u32 = 1;
        while (parser.pos < parser.tex.len) {
            const c = parser.tex[parser.pos];
            if (c == '\\') {
                parser.pos += 2;
                continue;
            }
            if (c == '{') depth += 1;
            if (c == '}') {
                depth -= 1;
                if (depth == 0) {
                    const ref: Ref = .{ .start = @intCast(start), .len = @intCast(parser.pos - start) };
                    parser.pos += 1;
                    return ref;
                }
            }
            parser.pos += 1;
        }
        return error.Parse;
    }

    fn parseDelimiter(parser: *Parser) Error!u21 {
        parser.skipSpace();
        if (parser.pos == parser.tex.len) return error.Parse;
        if (parser.peek() == '\\') {
            const command = try parser.parseCommand();
            const entry = parser.node(command);
            if (entry.kind != .symbol) return error.Parse;
            return entry.cp;
        }
        const byte = parser.peek();
        const len = utf8Len(byte);
        if (parser.pos + len > parser.tex.len) return error.Parse;
        const cp = std.unicode.utf8Decode(parser.tex[parser.pos..][0..len]) catch return error.Parse;
        if (!symbols.delimiter(cp)) return error.Parse;
        parser.pos += len;
        return cp;
    }

    fn atRightCommand(parser: *const Parser) bool {
        return std.mem.startsWith(u8, parser.tex[parser.pos..], "\\right") and
            (parser.pos + 6 == parser.tex.len or !isAsciiLetter(parser.tex[parser.pos + 6]));
    }

    fn skipSpace(parser: *Parser) void {
        while (parser.pos < parser.tex.len) : (parser.pos += 1) {
            switch (parser.tex[parser.pos]) {
                ' ', '\t', '\n', '\r' => {},
                '%' => {
                    // A TeX comment runs to the end of the line.
                    while (parser.pos < parser.tex.len and parser.tex[parser.pos] != '\n') parser.pos += 1;
                },
                else => return,
            }
        }
    }

    fn peek(parser: *const Parser) u8 {
        return if (parser.pos < parser.tex.len) parser.tex[parser.pos] else 0;
    }

    fn expect(parser: *Parser, byte: u8) Error!void {
        if (parser.peek() != byte) return error.Parse;
        parser.pos += 1;
    }

    fn node(parser: *const Parser, index: u32) *Node {
        std.debug.assert(index < parser.count);
        return &parser.nodes[index];
    }

    fn add(parser: *Parser, item: Node) Error!u32 {
        if (parser.count == parser.nodes.len) return error.TooComplex;
        const index = parser.count;
        parser.nodes[index] = item;
        parser.count += 1;
        return index;
    }
};

const Ref = struct { start: u32, len: u32 };

fn utf8Len(first: u8) usize {
    return std.unicode.utf8ByteSequenceLength(first) catch 1;
}

fn isAsciiLetter(byte: u8) bool {
    return (byte >= 'a' and byte <= 'z') or (byte >= 'A' and byte <= 'Z');
}

fn alphabetOf(name: []const u8) ?symbols.Alphabet {
    const Entry = struct { name: []const u8, alphabet: symbols.Alphabet };
    const entries = [_]Entry{
        .{ .name = "mathbf", .alphabet = .bold },
        .{ .name = "mathrm", .alphabet = .upright },
        .{ .name = "mathit", .alphabet = .italic },
        .{ .name = "mathbb", .alphabet = .blackboard },
        .{ .name = "mathcal", .alphabet = .calligraphic },
        .{ .name = "mathsf", .alphabet = .sans },
        .{ .name = "mathtt", .alphabet = .mono },
    };
    for (entries) |entry| if (std.mem.eql(u8, name, entry.name)) return entry.alphabet;
    return null;
}

fn accentOf(name: []const u8) ?u21 {
    const Entry = struct { name: []const u8, cp: u21 };
    const entries = [_]Entry{
        .{ .name = "hat", .cp = 0x02C6 },
        .{ .name = "bar", .cp = 0x00AF },
        .{ .name = "vec", .cp = 0x20D7 },
        .{ .name = "tilde", .cp = 0x02DC },
        .{ .name = "dot", .cp = 0x02D9 },
        .{ .name = "ddot", .cp = 0x00A8 },
    };
    for (entries) |entry| if (std.mem.eql(u8, name, entry.name)) return entry.cp;
    return null;
}

/// The standard named functions TeX sets upright: `\sin x`, `\log n`. Returns the name to draw.
fn functionOf(name: []const u8) ?[]const u8 {
    const functions = [_][]const u8{
        "sin",  "cos",  "tan",  "cot", "sec", "csc", "arcsin", "arccos", "arctan",
        "sinh", "cosh", "tanh", "log", "ln",  "lg",  "exp",    "max",    "min",
        "sup",  "inf",  "det",  "dim", "ker", "deg", "gcd",    "hom",    "arg",
    };
    for (functions) |function| if (std.mem.eql(u8, name, function)) return function;
    return null;
}

/// The named functions TeX sets as operators with limits in display style.
fn isLimitFunction(name: []const u8) bool {
    const limited = [_][]const u8{ "max", "min", "sup", "inf", "det" };
    for (limited) |function| if (std.mem.eql(u8, name, function)) return true;
    return false;
}

const testing = std.testing;

fn dump(tex: []const u8, nodes: []Node, buffer: []u8) ![]const u8 {
    const head = try parse(tex, nodes);
    var out: std.Io.Writer = .fixed(buffer);
    try writeList(nodes, head, &out);
    return out.buffered();
}

fn writeList(nodes: []const Node, head: u32, out: *std.Io.Writer) !void {
    var index = head;
    var first = true;
    while (index != none) : (index = nodes[index].next) {
        if (!first) try out.writeByte(' ');
        first = false;
        const entry = nodes[index];
        switch (entry.kind) {
            .list, .group => {
                try out.writeAll(@tagName(entry.kind));
                try out.writeByte('(');
                try writeList(nodes, entry.a, out);
                try out.writeByte(')');
            },
            .run => try out.writeAll("run"),
            .symbol => try out.print("sym:{X}", .{entry.cp}),
            .fraction => {
                try out.writeAll("frac(");
                try writeList(nodes, entry.a, out);
                try out.writeByte(';');
                try writeList(nodes, entry.b, out);
                try out.writeByte(')');
            },
            .radical => {
                try out.writeAll("sqrt(");
                try writeList(nodes, entry.b, out);
                try out.writeByte(';');
                try writeList(nodes, entry.a, out);
                try out.writeByte(')');
            },
            .scripts => {
                try out.writeAll("scripts(");
                try writeList(nodes, entry.a, out);
                if (entry.b != none) {
                    try out.writeAll("^(");
                    try writeList(nodes, entry.b, out);
                    try out.writeByte(')');
                }
                if (entry.c != none) {
                    try out.writeAll("_(");
                    try writeList(nodes, entry.c, out);
                    try out.writeByte(')');
                }
                try out.writeByte(')');
            },
            .accent => {
                try out.print("accent:{X}(", .{entry.cp});
                try writeList(nodes, entry.a, out);
                try out.writeByte(')');
            },
            .text => try out.writeAll("text"),
            .operatorname => {
                try out.writeAll("op(");
                try writeList(nodes, entry.a, out);
                try out.writeByte(')');
            },
            .alphabet => {
                try out.print("alphabet:{s}(", .{@tagName(entry.alphabet)});
                try writeList(nodes, entry.a, out);
                try out.writeByte(')');
            },
            .left_right => {
                try out.print("left:{X}/{X}(", .{ entry.cp, entry.cp2 });
                try writeList(nodes, entry.a, out);
                try out.writeByte(')');
            },
            .space => try out.print("space({d})", .{entry.mu}),
        }
    }
}

test "parser: scripts, fractions, radicals, groups and spacing" {
    var nodes: [64]Node = undefined;
    var buffer: [512]u8 = undefined;
    try testing.expectEqualStrings("frac(run;scripts(run^(run)))", try dump("\\frac{1}{x^2}", &nodes, &buffer));
    try testing.expectEqualStrings("sqrt(run;run)", try dump("\\sqrt[3]{x}", &nodes, &buffer));
    try testing.expectEqualStrings("scripts(sym:2211^(run)_(run))", try dump("\\sum_{i}^{n}", &nodes, &buffer));
    try testing.expectEqualStrings("space(3) run", try dump("\\,a", &nodes, &buffer));
    try testing.expectEqualStrings("accent:2C6(run)", try dump("\\hat{x}", &nodes, &buffer));
}

test "parser: alphabet switches, text and \\left\\right" {
    var nodes: [64]Node = undefined;
    var buffer: [512]u8 = undefined;
    try testing.expectEqualStrings("alphabet:blackboard(run)", try dump("\\mathbb{R}", &nodes, &buffer));
    try testing.expectEqualStrings("text", try dump("\\text{if }", &nodes, &buffer));
    try testing.expectEqualStrings("left:28/29(run)", try dump("\\left( x \\right)", &nodes, &buffer));
    try testing.expectEqualStrings("op(text)", try dump("\\operatorname{lim}", &nodes, &buffer));
    try testing.expectEqualStrings("op(text)", try dump("\\sin", &nodes, &buffer));
}

test "parser: bad input is an error, never a crash" {
    var nodes: [32]Node = undefined;
    try testing.expectError(error.Parse, parse("\\frac{1}", &nodes));
    try testing.expectError(error.Parse, parse("{x", &nodes));
    try testing.expectError(error.Parse, parse("\\unknown", &nodes));
    try testing.expectError(error.Parse, parse("a & b", &nodes));
    try testing.expectError(error.Parse, parse("\\right)", &nodes));
    try testing.expectError(error.Parse, parse("}", &nodes));
    try testing.expectError(error.Parse, parse("\\left( x", &nodes));
}

test "parser: exhaustion is TooComplex" {
    var small: [1]Node = undefined;
    try testing.expectError(error.TooComplex, parse("{a}{b}", &small));
}

test "parser: random input never crashes" {
    const alphabet = "\\{}^_$&abc123+-=()[] frac sqrt text left right alpha sum ne .,;:";
    var prng: std.Random.DefaultPrng = .init(0x6d617468);
    const random = prng.random();
    var nodes: [256]Node = undefined;
    var buffer: [256]u8 = undefined;
    var round: u32 = 0;
    while (round < 5000) : (round += 1) {
        const len = random.uintLessThan(usize, buffer.len - 1);
        random.bytes(buffer[0..len]);
        // Keep the bytes printable TeX-ish: random binary is mostly invalid UTF-8, still a parse
        // error, but exercising escapes and braces matters more here.
        for (buffer[0..len]) |*byte| byte.* = alphabet[byte.* % alphabet.len];
        _ = parse(buffer[0..len], &nodes) catch {};
    }
}
