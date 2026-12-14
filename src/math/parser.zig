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
    /// `\begin{…}…\end{…}`: `a` is the row list, `env` the environment, and `text_start..+text_len`
    /// an `array`'s alignment spec (`l`, `c`, `r`, `|`).
    table,
    /// One environment row: `a` is the cell list.
    row,
    /// One environment cell: `a` is its math list.
    cell,
    /// `\boxed{…}` (and `\fbox`): a rule border around `a`.
    frame,
    /// `\stackrel{a}{b}`: `a` above `b`.
    stack,
    /// `\overbrace`/`\underbrace`: `a` the body, `cp` the brace (U+23DE over, U+23DF under).
    brace,
    /// `\color`/`\textcolor`: `a` the body, `rgb` its 0xRRGGBBAA colour.
    color,
};

/// The environments 7b lays out. `align`/`align*`/`split` share `aligned`'s alternating
/// right/left columns; `gather`/`gather*` share `gathered`'s single centred one.
pub const Env = enum(u8) {
    none,
    matrix,
    pmatrix,
    bmatrix,
    bmatrix_double,
    vmatrix,
    vmatrix_double,
    cases,
    aligned,
    gathered,
    array,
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
    env: Env = .none,
    /// `\color`'s colour as 0xRRGGBBAA (0: no colour, the surrounding paint).
    rgb: u32 = 0,
};

/// A user macro (`\newcommand`, `\renewcommand`, `\providecommand`, `\def`): its name and
/// replacement text, copied into the table so a definition made inside an expansion stays valid.
const Macro = struct {
    name: [limits.math_macro_name_max]u8 = undefined,
    name_len: u8 = 0,
    body: [limits.math_macro_body_max]u8 = undefined,
    body_len: u16 = 0,
    params: u8 = 0,
};

const MacroTable = struct {
    entries: [limits.math_macros_max]Macro = undefined,
    count: u32 = 0,
};

/// A parsed expression: the math-list head and the effective text its nodes address (the source
/// at offset 0, then every macro expansion appended).
pub const Parsed = struct {
    head: u32,
    text: []const u8,
};

/// Parses `tex` into `nodes`; returns the head of the expression's math list (or `none`). `pool`
/// receives the source and its expansions; callers that lay the result out must keep it alive and
/// pass `Parsed.text` to layout.
pub fn parseInto(tex: []const u8, nodes: []Node, pool: []u8) Error!Parsed {
    if (tex.len > pool.len) return error.TooComplex;
    @memcpy(pool[0..tex.len], tex);
    var macros: MacroTable = .{};
    var parser: Parser = .{
        .tex = pool[0..tex.len],
        .nodes = nodes,
        .pool = pool,
        .pool_len = @intCast(tex.len),
        .macros = &macros,
    };
    const head = try parser.parseList(.eof);
    return .{ .head = head, .text = pool[0..parser.pool_len] };
}

/// Parses with a local text pool: for callers that only inspect the node list (parser tests).
pub fn parse(tex: []const u8, nodes: []Node) Error!u32 {
    var pool: [limits.math_text_bytes_max]u8 = undefined;
    return (try parseInto(tex, nodes, &pool)).head;
}

const Stop = enum { eof, brace, right, bracket, cell };

const Parser = struct {
    tex: []const u8,
    pos: usize = 0,
    nodes: []Node,
    count: u32 = 0,
    depth: u32 = 0,
    /// The expression's whole text (source + expansions); `tex` is a slice of it and `base` its
    /// offset, so every stored text range is absolute in `pool`.
    pool: []u8,
    pool_len: u32,
    base: u32 = 0,
    macros: *MacroTable,
    expansion_depth: u32 = 0,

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
                // An environment cell ends at `&`, a row break (`\\`) or its `\end`.
                .cell => if (parser.peek() == '&' or parser.atRowBreak() or parser.atEndCommand()) break,
                .eof => {},
            }
            const atom = try parser.parseAtom();
            if (atom == none) continue;
            // A `\color{c}` switch colours the rest of this group: wrap it in the color node.
            if (parser.node(atom).kind == .color and parser.node(atom).a == none) {
                parser.node(atom).a = try parser.parseList(stop);
                if (head == none) head = atom else parser.node(tail).next = atom;
                break;
            }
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
            const cp = std.unicode.utf8Decode(parser.tex[parser.pos..][0..len]) catch return error.Parse;
            const class = symbols.charClass(cp);
            if (class != .ord) {
                // Operators, relations and punctuation are atoms of their own: a run like
                // `a+b=c` must not be laid out as ord text, or the spacing table never sees
                // the binary/relation classes.
                if (parser.pos == start) {
                    parser.pos += len;
                    return parser.add(.{ .kind = .run, .text_start = @intCast(parser.base + start), .text_len = @intCast(len), .class = class });
                }
                break;
            }
            parser.pos += len;
        }
        if (parser.pos == start) return error.Parse;
        return parser.add(.{ .kind = .run, .text_start = @intCast(parser.base + start), .text_len = @intCast(parser.pos - start) });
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
            return parser.add(.{ .kind = .text, .text_start = parser.base + ref.start, .text_len = ref.len });
        }
        if (std.mem.eql(u8, name, "operatorname")) {
            var limits_flag = false;
            if (parser.peek() == '*') {
                parser.pos += 1;
                limits_flag = true;
            }
            const ref = try parser.parseRawArgument();
            const text = try parser.add(.{ .kind = .text, .text_start = parser.base + ref.start, .text_len = ref.len });
            return parser.add(.{ .kind = .operatorname, .a = text, .class = .op, .limits = limits_flag });
        }
        if (std.mem.eql(u8, name, "begin")) return parser.parseEnvironment();
        if (std.mem.eql(u8, name, "end")) return error.Parse; // \end without \begin
        if (std.mem.eql(u8, name, "overbrace") or std.mem.eql(u8, name, "underbrace")) {
            const body = try parser.parseArgument();
            const brace: u21 = if (name[0] == 'o') 0x23DE else 0x23DF;
            return parser.add(.{ .kind = .brace, .a = body, .cp = brace });
        }
        if (std.mem.eql(u8, name, "stackrel")) {
            const top = try parser.parseArgument();
            const bottom = try parser.parseArgument();
            return parser.add(.{ .kind = .stack, .a = top, .b = bottom });
        }
        if (std.mem.eql(u8, name, "boxed") or std.mem.eql(u8, name, "fbox")) {
            const body = try parser.parseArgument();
            return parser.add(.{ .kind = .frame, .a = body });
        }
        if (std.mem.eql(u8, name, "color") or std.mem.eql(u8, name, "textcolor")) {
            parser.skipSpace();
            const spec = try parser.parseRawArgument();
            const rgb = symbols.color(parser.tex[spec.start..][0..spec.len]) orelse return error.Parse;
            // `\textcolor{c}{body}` takes its body; `\color{c}` is a switch: `parseList` wraps the
            // rest of the current group into the node (`a == none` here).
            const body = if (name[0] == 't') try parser.parseArgument() else none;
            return parser.add(.{ .kind = .color, .a = body, .rgb = rgb });
        }
        if (std.mem.eql(u8, name, "newcommand") or std.mem.eql(u8, name, "renewcommand") or std.mem.eql(u8, name, "providecommand")) {
            const mode: DefinitionMode = if (name[0] == 'n') .new else if (name[0] == 'r') .renew else .provide;
            return parser.parseMacroDefinition(mode);
        }
        if (std.mem.eql(u8, name, "def")) return parser.parseDef();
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
            const text = try parser.add(.{ .kind = .text, .text_start = @intCast(parser.base + start), .text_len = @intCast(function_name.len) });
            return parser.add(.{ .kind = .operatorname, .a = text, .class = .op, .limits = limits_flag });
        }
        if (symbols.lookup(name)) |symbol| {
            if (symbol.cp == 0) {
                // `\lim`: an operator name that takes limits.
                const text = try parser.add(.{ .kind = .text, .text_start = @intCast(parser.base + start), .text_len = @intCast(name.len) });
                return parser.add(.{ .kind = .operatorname, .a = text, .class = .op, .limits = symbol.limits });
            }
            return parser.add(.{ .kind = .symbol, .cp = symbol.cp, .class = symbol.class, .limits = symbol.limits });
        }
        if (parser.findMacro(name)) |macro| return parser.expandMacro(macro);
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
        return parser.add(.{ .kind = .run, .text_start = @intCast(parser.base + start), .text_len = @intCast(parser.pos - start) });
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

    /// `\begin{name}`: the environment's rows, then its `\end{name}`. `array` also takes its
    /// alignment spec. A missing or mismatched `\end` is a parse error.
    fn parseEnvironment(parser: *Parser) Error!u32 {
        parser.skipSpace();
        const name_ref = try parser.parseRawArgument();
        const env_name = parser.tex[name_ref.start..][0..name_ref.len];
        const env = envOf(env_name) orelse return error.Parse;
        var spec: Ref = .{ .start = 0, .len = 0 };
        if (env == .array) spec = try parser.parseRawArgument();
        const rows = try parser.parseRows(env_name);
        return parser.add(.{
            .kind = .table,
            .a = rows,
            .env = env,
            .text_start = parser.base + spec.start,
            .text_len = spec.len,
        });
    }

    /// The rows of one environment, each split into cells at `&` and separated by `\\`.
    fn parseRows(parser: *Parser, expected: []const u8) Error!u32 {
        var head: u32 = none;
        var tail: u32 = none;
        var rows: u32 = 0;
        while (true) {
            parser.skipSpace();
            if (parser.atEndCommand()) {
                try parser.consumeEnd(expected);
                break;
            }
            if (parser.pos == parser.tex.len) return error.Parse; // missing \end
            const cells = try parser.parseCells();
            const row = try parser.add(.{ .kind = .row, .a = cells });
            if (head == none) head = row else parser.node(tail).next = row;
            tail = row;
            rows += 1;
            if (rows > limits.math_env_cells_max) return error.TooComplex;
            parser.skipSpace();
            if (parser.atRowBreak()) {
                parser.consumeRowBreak();
                continue;
            }
            if (parser.atEndCommand()) {
                try parser.consumeEnd(expected);
                break;
            }
            return error.Parse; // a row ended by anything but `\\` or `\end`
        }
        return head;
    }

    fn parseCells(parser: *Parser) Error!u32 {
        var head: u32 = none;
        var tail: u32 = none;
        var cells: u32 = 0;
        while (true) {
            const body = try parser.parseList(.cell);
            const cell = try parser.add(.{ .kind = .cell, .a = body });
            if (head == none) head = cell else parser.node(tail).next = cell;
            tail = cell;
            cells += 1;
            if (cells > limits.math_env_columns_max) return error.TooComplex;
            parser.skipSpace();
            if (parser.peek() == '&') {
                parser.pos += 1;
                continue;
            }
            return head;
        }
    }

    fn atRowBreak(parser: *const Parser) bool {
        return std.mem.startsWith(u8, parser.tex[parser.pos..], "\\\\");
    }

    /// `\\` and its optional `*` or `[length]` argument (which only affects spacing here).
    fn consumeRowBreak(parser: *Parser) void {
        parser.pos += 2;
        if (parser.peek() == '*') parser.pos += 1;
        parser.skipSpace();
        if (parser.peek() == '[') {
            while (parser.pos < parser.tex.len and parser.tex[parser.pos] != ']') parser.pos += 1;
            if (parser.pos < parser.tex.len) parser.pos += 1;
        }
    }

    fn atEndCommand(parser: *const Parser) bool {
        return std.mem.startsWith(u8, parser.tex[parser.pos..], "\\end") and
            (parser.pos + 4 == parser.tex.len or !isAsciiLetter(parser.tex[parser.pos + 4]));
    }

    fn consumeEnd(parser: *Parser, expected: []const u8) Error!void {
        parser.pos += "\\end".len;
        const ref = try parser.parseRawArgument();
        if (!std.mem.eql(u8, parser.tex[ref.start..][0..ref.len], expected)) return error.Parse;
    }

    /// `\newcommand{\name}[n]{body}` (and `\renewcommand`, `\providecommand`, with their optional
    /// `*`). `mode` decides whether an existing definition is replaced or kept.
    fn parseMacroDefinition(parser: *Parser, mode: DefinitionMode) Error!u32 {
        parser.skipSpace();
        if (parser.peek() == '*') parser.pos += 1; // a "long" macro; the same here
        parser.skipSpace();
        var name_buffer: [limits.math_macro_name_max]u8 = undefined;
        const name = try parser.parseMacroName(&name_buffer);
        parser.skipSpace();
        var params: u8 = 0;
        if (parser.peek() == '[') {
            parser.pos += 1;
            const start = parser.pos;
            while (parser.pos < parser.tex.len and parser.tex[parser.pos] >= '0' and parser.tex[parser.pos] <= '9') parser.pos += 1;
            if (parser.pos == start or parser.peek() != ']') return error.Parse;
            const value = std.fmt.parseInt(u8, parser.tex[start..parser.pos], 10) catch return error.Parse;
            if (value > 9) return error.Parse;
            params = value;
            parser.pos += 1;
        }
        const body_ref = try parser.parseRawArgument();
        try parser.defineMacro(mode, name, parser.tex[body_ref.start..][0..body_ref.len], params);
        return none;
    }

    /// `\def\name#1#2{body}`: the parameter count is the highest `#n` before the body.
    fn parseDef(parser: *Parser) Error!u32 {
        parser.skipSpace();
        var name_buffer: [limits.math_macro_name_max]u8 = undefined;
        const name = try parser.parseMacroName(&name_buffer);
        var params: u8 = 0;
        while (true) {
            parser.skipSpace();
            if (parser.peek() == '{') break;
            if (parser.peek() != '#') return error.Parse;
            parser.pos += 1;
            if (parser.pos == parser.tex.len or parser.tex[parser.pos] < '1' or parser.tex[parser.pos] > '9') return error.Parse;
            params = @max(params, parser.tex[parser.pos] - '0');
            parser.pos += 1;
        }
        const body_ref = try parser.parseRawArgument();
        try parser.defineMacro(.new, name, parser.tex[body_ref.start..][0..body_ref.len], params);
        return none;
    }

    /// The name of a macro to define, without its backslash (and its optional braces, as in
    /// `\newcommand{\name}`), copied out of `buffer`.
    fn parseMacroName(parser: *Parser, buffer: *[limits.math_macro_name_max]u8) Error![]const u8 {
        parser.skipSpace();
        const braced = parser.peek() == '{';
        if (braced) {
            parser.pos += 1;
            parser.skipSpace();
        }
        if (parser.peek() != '\\') return error.Parse;
        parser.pos += 1;
        const start = parser.pos;
        if (parser.pos == parser.tex.len) return error.Parse;
        if (isAsciiLetter(parser.tex[parser.pos])) {
            while (parser.pos < parser.tex.len and isAsciiLetter(parser.tex[parser.pos])) parser.pos += 1;
        } else {
            parser.pos += utf8Len(parser.tex[parser.pos]);
        }
        const name = parser.tex[start..parser.pos];
        if (name.len == 0 or name.len > buffer.len) return error.Parse;
        @memcpy(buffer[0..name.len], name);
        if (braced) {
            parser.skipSpace();
            try parser.expect('}');
        }
        return buffer[0..name.len];
    }

    fn findMacro(parser: *Parser, name: []const u8) ?*Macro {
        for (parser.macros.entries[0..parser.macros.count]) |*macro| {
            if (std.mem.eql(u8, macro.name[0..@as(usize, macro.name_len)], name)) return macro;
        }
        return null;
    }

    fn defineMacro(parser: *Parser, mode: DefinitionMode, name: []const u8, body: []const u8, params: u8) Error!void {
        if (name.len > limits.math_macro_name_max or body.len > limits.math_macro_body_max) return error.TooComplex;
        var slot: *Macro = undefined;
        if (parser.findMacro(name)) |existing| {
            if (mode == .provide) return;
            slot = existing;
        } else {
            if (parser.macros.count == parser.macros.entries.len) return error.TooComplex;
            slot = &parser.macros.entries[parser.macros.count];
            parser.macros.count += 1;
        }
        slot.name_len = @intCast(name.len);
        @memcpy(slot.name[0..name.len], name);
        slot.body_len = @intCast(body.len);
        @memcpy(slot.body[0..body.len], body);
        slot.params = params;
    }

    /// Expands one macro use: parses its arguments, substitutes `#n` into this depth's buffer and
    /// parses that as a math list on the shared node array.
    fn expandMacro(parser: *Parser, macro: *const Macro) Error!u32 {
        if (parser.expansion_depth == limits.math_macro_depth_max) return error.TooComplex;
        var args: [9]Ref = undefined;
        var arg_index: usize = 0;
        while (arg_index < macro.params) : (arg_index += 1) args[arg_index] = try parser.parseMacroArgument();
        const offset: usize = parser.pool_len;
        const room = parser.pool.len -| offset;
        var len: usize = 0;
        const body = macro.body[0..@as(usize, macro.body_len)];
        var index: usize = 0;
        while (index < body.len) {
            if (body[index] != '#') {
                if (len == room) return error.TooComplex;
                parser.pool[offset + len] = body[index];
                len += 1;
                index += 1;
                continue;
            }
            if (index + 1 == body.len) return error.Parse;
            const next = body[index + 1];
            if (next == '#') {
                if (len == room) return error.TooComplex;
                parser.pool[offset + len] = '#';
                len += 1;
                index += 2;
                continue;
            }
            if (next < '1' or next > '9') return error.Parse;
            const argument = args[next - '1'];
            const text = parser.tex[argument.start..][0..argument.len];
            if (len + text.len > room) return error.TooComplex;
            @memcpy(parser.pool[offset + len..][0..text.len], text);
            len += text.len;
            index += 2;
        }
        var child: Parser = .{
            .tex = parser.pool[offset..][0..len],
            .nodes = parser.nodes,
            .count = parser.count,
            .depth = parser.depth,
            .pool = parser.pool,
            .pool_len = @intCast(offset + len),
            .base = @intCast(offset),
            .macros = parser.macros,
            .expansion_depth = parser.expansion_depth + 1,
        };
        const head = try child.parseList(.eof);
        parser.count = child.count;
        parser.pool_len = child.pool_len;
        return head;
    }

    /// One macro argument, kept as a source slice: a braced group's content or one token.
    fn parseMacroArgument(parser: *Parser) Error!Ref {
        parser.skipSpace();
        if (parser.peek() == '{') return parser.parseRawArgument();
        const start = parser.pos;
        if (parser.pos == parser.tex.len) return error.Parse;
        if (parser.peek() == '\\') {
            parser.pos += 1;
            if (parser.pos == parser.tex.len) return error.Parse;
            if (isAsciiLetter(parser.tex[parser.pos])) {
                while (parser.pos < parser.tex.len and isAsciiLetter(parser.tex[parser.pos])) parser.pos += 1;
            } else parser.pos += utf8Len(parser.tex[parser.pos]);
        } else parser.pos += utf8Len(parser.tex[parser.pos]);
        if (parser.pos > parser.tex.len) return error.Parse;
        return .{ .start = @intCast(start), .len = @intCast(parser.pos - start) };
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

const DefinitionMode = enum { new, renew, provide };

fn envOf(name: []const u8) ?Env {
    const Entry = struct { name: []const u8, env: Env };
    const entries = [_]Entry{
        .{ .name = "matrix", .env = .matrix },
        .{ .name = "pmatrix", .env = .pmatrix },
        .{ .name = "bmatrix", .env = .bmatrix },
        .{ .name = "Bmatrix", .env = .bmatrix_double },
        .{ .name = "vmatrix", .env = .vmatrix },
        .{ .name = "Vmatrix", .env = .vmatrix_double },
        .{ .name = "cases", .env = .cases },
        .{ .name = "aligned", .env = .aligned },
        .{ .name = "align", .env = .aligned },
        .{ .name = "align*", .env = .aligned },
        .{ .name = "split", .env = .aligned },
        .{ .name = "gathered", .env = .gathered },
        .{ .name = "gather", .env = .gathered },
        .{ .name = "gather*", .env = .gathered },
        .{ .name = "array", .env = .array },
    };
    for (entries) |entry| if (std.mem.eql(u8, name, entry.name)) return entry.env;
    return null;
}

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
            .table => {
                try out.print("table:{s}(", .{@tagName(entry.env)});
                var row = entry.a;
                var first_row = true;
                while (row != none) : (row = nodes[row].next) {
                    if (!first_row) try out.writeAll(";");
                    first_row = false;
                    var cell = nodes[row].a;
                    var first_cell = true;
                    while (cell != none) : (cell = nodes[cell].next) {
                        if (!first_cell) try out.writeAll(",");
                        first_cell = false;
                        try out.writeByte('[');
                        try writeList(nodes, nodes[cell].a, out);
                        try out.writeByte(']');
                    }
                }
                try out.writeByte(')');
            },
            .row, .cell => {
                // Only reachable through a malformed dump; keep the switch exhaustive.
                try out.writeAll(@tagName(entry.kind));
            },
            .frame => {
                try out.writeAll("frame(");
                try writeList(nodes, entry.a, out);
                try out.writeByte(')');
            },
            .stack => {
                try out.writeAll("stack(");
                try writeList(nodes, entry.a, out);
                try out.writeByte(';');
                try writeList(nodes, entry.b, out);
                try out.writeByte(')');
            },
            .brace => {
                try out.print("brace:{X}(", .{entry.cp});
                try writeList(nodes, entry.a, out);
                try out.writeByte(')');
            },
            .color => {
                try out.print("color:{X:0>8}(", .{entry.rgb});
                try writeList(nodes, entry.a, out);
                try out.writeByte(')');
            },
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

test "parser: environments, extras and macros" {
    var nodes: [256]Node = undefined;
    var buffer: [1024]u8 = undefined;
    try testing.expectEqualStrings(
        "table:pmatrix([run],[run];[run],[run])",
        try dump("\\begin{pmatrix} a & b \\\\ c & d \\end{pmatrix}", &nodes, &buffer),
    );
    try testing.expectEqualStrings(
        "table:cases([run],[run run run];[run run],[run run run])",
        try dump("\\begin{cases} x & x>0 \\\\ -x & x<0 \\end{cases}", &nodes, &buffer),
    );
    try testing.expectEqualStrings(
        "table:array([run],[run])",
        try dump("\\begin{array}{c|c} 1 & 2 \\end{array}", &nodes, &buffer),
    );
    try testing.expectEqualStrings("scripts(brace:23DE(run run run)^(run))", try dump("\\overbrace{a+b}^{n}", &nodes, &buffer));
    try testing.expectEqualStrings("stack(run;run)", try dump("\\stackrel{def}{=}", &nodes, &buffer));
    try testing.expectEqualStrings("frame(run)", try dump("\\boxed{x}", &nodes, &buffer));
    try testing.expectEqualStrings("color:FF0000FF(group(run))", try dump("\\color{red}{x}", &nodes, &buffer));
    try testing.expectEqualStrings("alphabet:blackboard(run)", try dump("\\newcommand{\\R}{\\mathbb{R}}\\R", &nodes, &buffer));
    try testing.expectEqualStrings("run run run run run", try dump("\\def\\pair#1#2{(#1,#2)}\\pair{a}{b}", &nodes, &buffer));
    try testing.expectEqualStrings("color:3366FFFF(run)", try dump("\\textcolor{#36f}{z}", &nodes, &buffer));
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
