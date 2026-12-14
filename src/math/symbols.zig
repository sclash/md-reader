//! TeX symbols and atom classes (DESIGN §12): what a command or a character means in a math list.
//! Codepoints target the Unicode math alphanumerics Latin Modern Math carries, so one face draws
//! every style. `spacing` is TeX's inter-atom table (TeXbook p. 170), in 1/18 em units (mu).
const std = @import("std");

/// The atom classes of TeX's math list; spacing between neighbours depends on the pair.
pub const Class = enum(u8) {
    ord,
    op,
    bin,
    rel,
    open,
    close,
    punct,
    inner,
};

/// One symbol: the character to draw, its atom class, and whether a big operator takes limits
/// above and below in display style (`\sum`, `\prod`, `\lim`; not `\int`).
pub const Symbol = struct {
    cp: u21,
    class: Class = .ord,
    limits: bool = false,
};

/// A command's symbol, or null when the command isn't a plain symbol (a construct, spacing, an
/// alphabet switch, or unknown: the parser tells those apart first).
pub fn lookup(name: []const u8) ?Symbol {
    return for (&table) |*entry| {
        if (std.mem.eql(u8, entry.name, name)) break entry.symbol;
    } else null;
}

const Entry = struct { name: []const u8, symbol: Symbol };

/// Greek letters use the math italic codepoints (U+1D6FC…): TeX sets lowercase Greek in italics
/// and uppercase Greek upright. `\varepsilon` and `\varphi` are the curly variants.
const table = [_]Entry{
    // Lowercase Greek.
    .{ .name = "alpha", .symbol = .{ .cp = 0x1D6FC } },
    .{ .name = "beta", .symbol = .{ .cp = 0x1D6FD } },
    .{ .name = "gamma", .symbol = .{ .cp = 0x1D6FE } },
    .{ .name = "delta", .symbol = .{ .cp = 0x1D6FF } },
    .{ .name = "epsilon", .symbol = .{ .cp = 0x1D700 } },
    .{ .name = "varepsilon", .symbol = .{ .cp = 0x03B5 } },
    .{ .name = "zeta", .symbol = .{ .cp = 0x1D701 } },
    .{ .name = "eta", .symbol = .{ .cp = 0x1D702 } },
    .{ .name = "theta", .symbol = .{ .cp = 0x1D703 } },
    .{ .name = "vartheta", .symbol = .{ .cp = 0x03D1 } },
    .{ .name = "iota", .symbol = .{ .cp = 0x1D704 } },
    .{ .name = "kappa", .symbol = .{ .cp = 0x1D705 } },
    .{ .name = "lambda", .symbol = .{ .cp = 0x1D706 } },
    .{ .name = "mu", .symbol = .{ .cp = 0x1D707 } },
    .{ .name = "nu", .symbol = .{ .cp = 0x1D708 } },
    .{ .name = "xi", .symbol = .{ .cp = 0x1D709 } },
    .{ .name = "pi", .symbol = .{ .cp = 0x1D70B } },
    .{ .name = "varpi", .symbol = .{ .cp = 0x03D6 } },
    .{ .name = "rho", .symbol = .{ .cp = 0x1D70C } },
    .{ .name = "varrho", .symbol = .{ .cp = 0x03F1 } },
    .{ .name = "sigma", .symbol = .{ .cp = 0x1D70E } },
    .{ .name = "varsigma", .symbol = .{ .cp = 0x03C2 } },
    .{ .name = "tau", .symbol = .{ .cp = 0x1D70F } },
    .{ .name = "upsilon", .symbol = .{ .cp = 0x1D710 } },
    .{ .name = "phi", .symbol = .{ .cp = 0x1D711 } },
    .{ .name = "varphi", .symbol = .{ .cp = 0x03C6 } },
    .{ .name = "chi", .symbol = .{ .cp = 0x1D712 } },
    .{ .name = "psi", .symbol = .{ .cp = 0x1D713 } },
    .{ .name = "omega", .symbol = .{ .cp = 0x1D714 } },
    // Uppercase Greek (upright).
    .{ .name = "Gamma", .symbol = .{ .cp = 0x0393 } },
    .{ .name = "Delta", .symbol = .{ .cp = 0x0394 } },
    .{ .name = "Theta", .symbol = .{ .cp = 0x0398 } },
    .{ .name = "Lambda", .symbol = .{ .cp = 0x039B } },
    .{ .name = "Xi", .symbol = .{ .cp = 0x039E } },
    .{ .name = "Pi", .symbol = .{ .cp = 0x03A0 } },
    .{ .name = "Sigma", .symbol = .{ .cp = 0x03A3 } },
    .{ .name = "Upsilon", .symbol = .{ .cp = 0x03A5 } },
    .{ .name = "Phi", .symbol = .{ .cp = 0x03A6 } },
    .{ .name = "Psi", .symbol = .{ .cp = 0x03A8 } },
    .{ .name = "Omega", .symbol = .{ .cp = 0x03A9 } },
    // Big operators and relations.
    .{ .name = "sum", .symbol = .{ .cp = 0x2211, .class = .op, .limits = true } },
    .{ .name = "prod", .symbol = .{ .cp = 0x220F, .class = .op, .limits = true } },
    .{ .name = "coprod", .symbol = .{ .cp = 0x2210, .class = .op, .limits = true } },
    .{ .name = "int", .symbol = .{ .cp = 0x222B, .class = .op } },
    .{ .name = "iint", .symbol = .{ .cp = 0x222C, .class = .op } },
    .{ .name = "oint", .symbol = .{ .cp = 0x222E, .class = .op } },
    .{ .name = "bigcup", .symbol = .{ .cp = 0x22C3, .class = .op, .limits = true } },
    .{ .name = "bigcap", .symbol = .{ .cp = 0x22C2, .class = .op, .limits = true } },
    .{ .name = "bigoplus", .symbol = .{ .cp = 0x2A01, .class = .op, .limits = true } },
    .{ .name = "bigotimes", .symbol = .{ .cp = 0x2A02, .class = .op, .limits = true } },
    .{ .name = "lim", .symbol = .{ .cp = 0, .class = .op, .limits = true } }, // operatorname
    // Binary operators.
    .{ .name = "pm", .symbol = .{ .cp = 0x00B1, .class = .bin } },
    .{ .name = "mp", .symbol = .{ .cp = 0x2213, .class = .bin } },
    .{ .name = "times", .symbol = .{ .cp = 0x00D7, .class = .bin } },
    .{ .name = "div", .symbol = .{ .cp = 0x00F7, .class = .bin } },
    .{ .name = "cdot", .symbol = .{ .cp = 0x22C5, .class = .bin } },
    .{ .name = "ast", .symbol = .{ .cp = 0x2217, .class = .bin } },
    .{ .name = "star", .symbol = .{ .cp = 0x22C6, .class = .bin } },
    .{ .name = "circ", .symbol = .{ .cp = 0x2218, .class = .bin } },
    .{ .name = "bullet", .symbol = .{ .cp = 0x2219, .class = .bin } },
    .{ .name = "oplus", .symbol = .{ .cp = 0x2295, .class = .bin } },
    .{ .name = "ominus", .symbol = .{ .cp = 0x2296, .class = .bin } },
    .{ .name = "otimes", .symbol = .{ .cp = 0x2297, .class = .bin } },
    .{ .name = "setminus", .symbol = .{ .cp = 0x2216, .class = .bin } },
    .{ .name = "wedge", .symbol = .{ .cp = 0x2227, .class = .bin } },
    .{ .name = "vee", .symbol = .{ .cp = 0x2228, .class = .bin } },
    .{ .name = "cap", .symbol = .{ .cp = 0x2229, .class = .bin } },
    .{ .name = "cup", .symbol = .{ .cp = 0x222A, .class = .bin } },
    // Relations.
    .{ .name = "le", .symbol = .{ .cp = 0x2264, .class = .rel } },
    .{ .name = "leq", .symbol = .{ .cp = 0x2264, .class = .rel } },
    .{ .name = "ge", .symbol = .{ .cp = 0x2265, .class = .rel } },
    .{ .name = "geq", .symbol = .{ .cp = 0x2265, .class = .rel } },
    .{ .name = "ne", .symbol = .{ .cp = 0x2260, .class = .rel } },
    .{ .name = "neq", .symbol = .{ .cp = 0x2260, .class = .rel } },
    .{ .name = "approx", .symbol = .{ .cp = 0x2248, .class = .rel } },
    .{ .name = "sim", .symbol = .{ .cp = 0x223C, .class = .rel } },
    .{ .name = "simeq", .symbol = .{ .cp = 0x2243, .class = .rel } },
    .{ .name = "cong", .symbol = .{ .cp = 0x2245, .class = .rel } },
    .{ .name = "equiv", .symbol = .{ .cp = 0x2261, .class = .rel } },
    .{ .name = "propto", .symbol = .{ .cp = 0x221D, .class = .rel } },
    .{ .name = "in", .symbol = .{ .cp = 0x2208, .class = .rel } },
    .{ .name = "notin", .symbol = .{ .cp = 0x2209, .class = .rel } },
    .{ .name = "ni", .symbol = .{ .cp = 0x220B, .class = .rel } },
    .{ .name = "subset", .symbol = .{ .cp = 0x2282, .class = .rel } },
    .{ .name = "subseteq", .symbol = .{ .cp = 0x2286, .class = .rel } },
    .{ .name = "supset", .symbol = .{ .cp = 0x2283, .class = .rel } },
    .{ .name = "supseteq", .symbol = .{ .cp = 0x2287, .class = .rel } },
    .{ .name = "perp", .symbol = .{ .cp = 0x22A5, .class = .rel } },
    .{ .name = "parallel", .symbol = .{ .cp = 0x2225, .class = .rel } },
    .{ .name = "to", .symbol = .{ .cp = 0x2192, .class = .rel } },
    .{ .name = "rightarrow", .symbol = .{ .cp = 0x2192, .class = .rel } },
    .{ .name = "leftarrow", .symbol = .{ .cp = 0x2190, .class = .rel } },
    .{ .name = "Rightarrow", .symbol = .{ .cp = 0x21D2, .class = .rel } },
    .{ .name = "Leftarrow", .symbol = .{ .cp = 0x21D0, .class = .rel } },
    .{ .name = "leftrightarrow", .symbol = .{ .cp = 0x2194, .class = .rel } },
    .{ .name = "Leftrightarrow", .symbol = .{ .cp = 0x21D4, .class = .rel } },
    .{ .name = "mapsto", .symbol = .{ .cp = 0x21A6, .class = .rel } },
    // Ordinary symbols.
    .{ .name = "infty", .symbol = .{ .cp = 0x221E } },
    .{ .name = "partial", .symbol = .{ .cp = 0x2202 } },
    .{ .name = "nabla", .symbol = .{ .cp = 0x2207 } },
    .{ .name = "forall", .symbol = .{ .cp = 0x2200 } },
    .{ .name = "exists", .symbol = .{ .cp = 0x2203 } },
    .{ .name = "nexists", .symbol = .{ .cp = 0x2204 } },
    .{ .name = "emptyset", .symbol = .{ .cp = 0x2205 } },
    .{ .name = "varnothing", .symbol = .{ .cp = 0x2205 } },
    .{ .name = "angle", .symbol = .{ .cp = 0x2220 } },
    .{ .name = "triangle", .symbol = .{ .cp = 0x25B3 } },
    .{ .name = "ldots", .symbol = .{ .cp = 0x2026 } },
    .{ .name = "dots", .symbol = .{ .cp = 0x2026 } },
    .{ .name = "cdots", .symbol = .{ .cp = 0x22EF } },
    .{ .name = "vdots", .symbol = .{ .cp = 0x22EE } },
    .{ .name = "ddots", .symbol = .{ .cp = 0x22F1 } },
    .{ .name = "prime", .symbol = .{ .cp = 0x2032 } },
    .{ .name = "degree", .symbol = .{ .cp = 0x00B0 } },
    .{ .name = "aleph", .symbol = .{ .cp = 0x2135 } },
    .{ .name = "hbar", .symbol = .{ .cp = 0x210F } },
    .{ .name = "ell", .symbol = .{ .cp = 0x2113 } },
    .{ .name = "Re", .symbol = .{ .cp = 0x211C } },
    .{ .name = "Im", .symbol = .{ .cp = 0x2111 } },
    .{ .name = "wp", .symbol = .{ .cp = 0x2118 } },
    .{ .name = "top", .symbol = .{ .cp = 0x22A4 } },
    .{ .name = "bot", .symbol = .{ .cp = 0x22A5 } },
    // Delimiters (also used after `\left` / `\right`).
    .{ .name = "langle", .symbol = .{ .cp = 0x27E8, .class = .open } },
    .{ .name = "rangle", .symbol = .{ .cp = 0x27E9, .class = .close } },
    .{ .name = "lfloor", .symbol = .{ .cp = 0x230A, .class = .open } },
    .{ .name = "rfloor", .symbol = .{ .cp = 0x230B, .class = .close } },
    .{ .name = "lceil", .symbol = .{ .cp = 0x2308, .class = .open } },
    .{ .name = "rceil", .symbol = .{ .cp = 0x2309, .class = .close } },
    .{ .name = "lvert", .symbol = .{ .cp = 0x007C, .class = .open } },
    .{ .name = "rvert", .symbol = .{ .cp = 0x007C, .class = .close } },
    .{ .name = "vert", .symbol = .{ .cp = 0x007C } },
    .{ .name = "lVert", .symbol = .{ .cp = 0x2016, .class = .open } },
    .{ .name = "rVert", .symbol = .{ .cp = 0x2016, .class = .close } },
    .{ .name = "Vert", .symbol = .{ .cp = 0x2016 } },
    .{ .name = "mid", .symbol = .{ .cp = 0x2223, .class = .rel } },
    .{ .name = "backslash", .symbol = .{ .cp = 0x005C } },
    .{ .name = "lbrack", .symbol = .{ .cp = 0x005B, .class = .open } },
    .{ .name = "rbrack", .symbol = .{ .cp = 0x005D, .class = .close } },
    .{ .name = "lbrace", .symbol = .{ .cp = 0x007B, .class = .open } },
    .{ .name = "rbrace", .symbol = .{ .cp = 0x007D, .class = .close } },
};

/// TeX's spacing table (TeXbook p. 170), in mu. `null` marks an impossible pair, which TeX
/// treats as `ord` (the class of a binary operator with no left operand is `ord` too).
pub fn spacing(left: Class, right: Class) ?i8 {
    // TeX's spacing table, in mu (not categories): thin 3, medium 4, thick 5. The old table
    // returned 0–3 and the caller used them as mu, so relations got 3 mu instead of 5 and
    // binary operators 2 instead of 4 (the tight `=` the visual pass flagged).
    const table_mu = [8][8]?i8{
        // ord  op  bin  rel open close punct inner
        .{ 0, 3, 4, 5, 0, 0, 0, 3 },
        .{ 3, 3, null, 5, 0, 0, 0, 3 },
        .{ 4, 4, null, null, 4, null, null, 4 },
        .{ 5, 5, null, 0, 5, 0, 0, 5 },
        .{ 0, 0, null, 0, 0, 0, 0, 0 },
        .{ 0, 3, 4, 5, 0, 0, 0, 3 },
        .{ 3, 3, null, 3, 3, 3, 3, 3 },
        .{ 3, 3, 4, 5, 3, 0, 3, 3 },
    };
    return table_mu[@backingInt(left)][@backingInt(right)];
}

/// The class of a literal character in math mode (TeX's mathcode categories).
pub fn charClass(cp: u21) Class {
    return switch (cp) {
        '+', '-', 0x2212, '*', 0x00B1, 0x00D7, 0x00F7, 0x22C5, 0x2217 => .bin,
        '=', '<', '>', ':', 0x2264, 0x2265, 0x2192, 0x2190 => .rel,
        '(', '[', 0x007B => .open,
        ')', ']', 0x007D => .close,
        ',', ';' => .punct,
        else => .ord,
    };
}

/// A spacing command (`\,` … `\qquad`), in mu; `\quad` and `\qquad` are 18 and 36 mu (1 em, 2 em).
pub fn spacingCommand(name: []const u8) ?i16 {
    const Command = struct { name: []const u8, mu: i16 };
    const commands = [_]Command{
        .{ .name = ",", .mu = 3 },      .{ .name = ":", .mu = 4 }, .{ .name = ";", .mu = 5 },
        .{ .name = "!", .mu = -3 },     .{ .name = " ", .mu = 6 }, .{ .name = "quad", .mu = 18 },
        .{ .name = "qquad", .mu = 36 },
    };
    for (commands) |command| if (std.mem.eql(u8, name, command.name)) return command.mu;
    return null;
}

/// `\color`'s specification to 0xRRGGBBAA: a standard name or `#RGB`/`#RRGGBB`. Null: unknown
/// (a parse error, so the expression shows its source rather than a wrong colour).
pub fn color(spec: []const u8) ?u32 {
    const name = std.mem.trim(u8, spec, " \t\r\n");
    if (name.len > 0 and name[0] == '#') {
        var rgb: u32 = 0;
        if (name.len == 4) {
            for (name[1..]) |digit| {
                const value = hexDigit(digit) orelse return null;
                rgb = (rgb << 4) | value;
                rgb = (rgb << 4) | value;
            }
            return rgb << 8 | 0xFF;
        }
        if (name.len == 7) {
            for (name[1..]) |digit| rgb = (rgb << 4) | (hexDigit(digit) orelse return null);
            return rgb << 8 | 0xFF;
        }
        return null;
    }
    const ColorName = struct { name: []const u8, rgb: u32 };
    const entries = [_]ColorName{
        .{ .name = "black", .rgb = 0x000000 },
        .{ .name = "white", .rgb = 0xFFFFFF },
        .{ .name = "red", .rgb = 0xFF0000 },
        .{ .name = "green", .rgb = 0x00FF00 },
        .{ .name = "blue", .rgb = 0x0000FF },
        .{ .name = "cyan", .rgb = 0x00FFFF },
        .{ .name = "magenta", .rgb = 0xFF00FF },
        .{ .name = "yellow", .rgb = 0xFFFF00 },
        .{ .name = "gray", .rgb = 0x808080 },
        .{ .name = "grey", .rgb = 0x808080 },
        .{ .name = "darkgray", .rgb = 0xA9A9A9 },
        .{ .name = "lightgray", .rgb = 0xD3D3D3 },
        .{ .name = "orange", .rgb = 0xFF8000 },
        .{ .name = "purple", .rgb = 0x800080 },
        .{ .name = "brown", .rgb = 0xBF4040 },
        .{ .name = "lime", .rgb = 0xBFFF00 },
        .{ .name = "olive", .rgb = 0x808000 },
        .{ .name = "teal", .rgb = 0x008080 },
        .{ .name = "violet", .rgb = 0x8000FF },
        .{ .name = "pink", .rgb = 0xFFC0CB },
        .{ .name = "navy", .rgb = 0x000080 },
        .{ .name = "maroon", .rgb = 0x800000 },
        .{ .name = "aqua", .rgb = 0x00FFFF },
        .{ .name = "fuchsia", .rgb = 0xFF00FF },
        .{ .name = "silver", .rgb = 0xC0C0C0 },
    };
    for (entries) |entry| if (std.mem.eql(u8, name, entry.name)) return entry.rgb << 8 | 0xFF;
    return null;
}

fn hexDigit(byte: u8) ?u32 {
    return switch (byte) {
        '0'...'9' => byte - '0',
        'a'...'f' => byte - 'a' + 10,
        'A'...'F' => byte - 'A' + 10,
        else => null,
    };
}

/// The math alphabet a run of letters is set in (`\mathbf`, `\mathrm`, …). `.math` is TeX's
/// default: ASCII letters map to the math italic codepoints, digits stay upright.
pub const Alphabet = enum(u8) { math, bold, upright, italic, blackboard, calligraphic, sans, mono };

/// Maps an ASCII letter or digit into `alphabet`'s Unicode block; other characters unchanged.
/// The exceptions (ℂ, ℋ, …) are the codepoints Unicode reserves outside the Blackboard block.
pub fn applyAlphabet(alphabet: Alphabet, cp: u21) u21 {
    if (alphabet == .math) {
        if (cp >= 'A' and cp <= 'Z') return 0x1D434 + (cp - 'A');
        if (cp >= 'a' and cp <= 'z') return 0x1D44E + (cp - 'a');
        return cp;
    }
    if (cp >= 'A' and cp <= 'Z') return capital(alphabet, cp);
    if (cp >= 'a' and cp <= 'z') return small(alphabet, cp);
    if (cp >= '0' and cp <= '9') return switch (alphabet) {
        .bold => 0x1D7CE + (cp - '0'),
        .blackboard => 0x1D7D8 + (cp - '0'),
        .sans => 0x1D7E2 + (cp - '0'),
        else => cp,
    };
    return cp;
}

fn capital(alphabet: Alphabet, cp: u21) u21 {
    const offset = cp - 'A';
    return switch (alphabet) {
        .bold => 0x1D400 + offset,
        .upright => cp,
        .italic => 0x1D434 + offset,
        .sans => 0x1D5A0 + offset,
        .mono => 0x1D670 + offset,
        .blackboard => switch (cp) {
            'C' => 0x2102,
            'H' => 0x210D,
            'N' => 0x2115,
            'P' => 0x2119,
            'Q' => 0x211A,
            'R' => 0x211D,
            'Z' => 0x2124,
            else => 0x1D538 + offset,
        },
        .calligraphic => switch (cp) {
            'B' => 0x212C,
            'E' => 0x2130,
            'F' => 0x2131,
            'H' => 0x210B,
            'I' => 0x2110,
            'L' => 0x2112,
            'M' => 0x2133,
            'R' => 0x211B,
            else => 0x1D49C + offset,
        },
        .math => unreachable,
    };
}

fn small(alphabet: Alphabet, cp: u21) u21 {
    const offset = cp - 'a';
    return switch (alphabet) {
        .bold => 0x1D41A + offset,
        .upright => cp,
        .italic, .math => 0x1D44E + offset,
        .sans => 0x1D5BA + offset,
        .mono => 0x1D68A + offset,
        .blackboard => 0x1D552 + offset,
        .calligraphic => 0x1D4B6 + offset,
    };
}

/// The codepoints `\left`/`\right` accept as raw characters, with their stretched counterparts
/// looked up by codepoint (the MATH table keys variants by glyph, and the base glyph is this one).
pub fn delimiter(cp: u21) bool {
    return switch (cp) {
        '(', ')', '[', ']', 0x007B, 0x007D, 0x007C, 0x2016, '/', '.', 0x27E8, 0x27E9, 0x230A, 0x230B, 0x2308, 0x2309, 0x2223 => true,
        else => false,
    };
}

test "spacing table and alphabets" {
    try std.testing.expectEqual(@as(?i8, 5), spacing(.ord, .rel)); // thickmuskip
    try std.testing.expectEqual(@as(?i8, 4), spacing(.bin, .ord)); // medmuskip
    try std.testing.expectEqual(@as(?i8, 3), spacing(.op, .ord)); // thinmuskip
    try std.testing.expectEqual(@as(?i8, 0), spacing(.open, .ord));
    try std.testing.expectEqual(@as(?i8, null), spacing(.bin, .bin));
    try std.testing.expectEqual(@as(u21, 0x1D400), applyAlphabet(.bold, 'A'));
    try std.testing.expectEqual(@as(u21, 0x211D), applyAlphabet(.blackboard, 'R'));
    try std.testing.expectEqual(@as(u21, 0x1D49C), applyAlphabet(.calligraphic, 'A'));
    try std.testing.expectEqual(@as(u21, 0x1D44E), applyAlphabet(.math, 'a'));
    try std.testing.expectEqual(@as(?i16, 36), spacingCommand("qquad"));
    try std.testing.expect(lookup("sum").?.limits);
    try std.testing.expectEqual(Class.bin, lookup("times").?.class);
}
