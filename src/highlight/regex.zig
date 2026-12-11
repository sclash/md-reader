//! A bounded regex subset for tree-sitter's `#match?` and `#lua-match?` predicates (DESIGN §11).
//!
//! The grammar queries shipped with nvim-treesitter use these predicates to colour constants,
//! types and builtins by name (`^[A-Z][A-Z\d_]+$`, `^(print|len|append)$`, `^//!`). Treating an
//! unsupported predicate as "passes" (as M6 task 2 did) makes every identifier a constant, so this
//! module compiles the subset those queries actually use: `^`, `$`, `.`, `*`, `+`, `?`, character
//! classes with ranges and negation, groups, alternation, and the escapes `\d \w \s` (regex) and
//! `%a %d %s %w %l %u %x` (Lua). A backslash-letter outside those escapes refuses to compile;
//! other constructs (backreferences like `\1`, `{m,n}`) are not interpreted and match literally.
//! The caller fails the predicate closed (the capture keeps the block's colour) when `init`
//! refuses, instead of colouring everything.
//!
//! Limits are explicit: a 1 KiB pattern, 2 048 nodes, 2 048 child slots, 64 classes, a 256-byte
//! subject and a 32 768-step work budget. The subject is an identifier, a name or a short comment;
//! an end anchor on a longer subject fails closed. Matching is a position-set walk over the
//! compiled tree, and the budget makes nested repeats terminate (fail closed) instead of blowing
//! up exponentially.

const std = @import("std");
const limits = @import("limits");

const max_pattern_bytes = limits.highlight_regex_pattern_bytes_max;
const max_nodes = limits.highlight_regex_nodes_max;
const max_kids = limits.highlight_regex_kids_max;
const max_classes = limits.highlight_regex_classes_max;
const max_nesting = limits.highlight_regex_nesting_max;
/// Positions are counted in bytes; `max_text + 1` of them fit in the position set.
const max_text = limits.highlight_regex_text_bytes_max;
const max_steps = limits.highlight_regex_steps_max;
const pos_words = (max_text + 1 + 63) / 64;
const unbounded: u16 = std.math.maxInt(u16);

const Range = struct { start: u16, len: u16 };
const Repeat = struct { child: u16, min: u16, max: u16 };

const Node = union(enum) {
    empty,
    literal: u8,
    any,
    class: u8,
    concat: Range,
    alt: Range,
    repeat: Repeat,
    anchor_start,
    anchor_end,
};

/// One byte's membership set (8 × 32-byte classes are the usual grammar query's budget).
const Class = [4]u64;

const PosSet = struct {
    bits: [pos_words]u64 = @splat(0),

    fn add(set: *PosSet, position: usize) void {
        if (position > max_text) return;
        set.bits[position / 64] |= @as(u64, 1) << @intCast(position % 64);
    }

    fn unionWith(set: *PosSet, other: *const PosSet) void {
        for (&set.bits, other.bits) |*dst, src| dst.* |= src;
    }

    fn isEmpty(set: *const PosSet) bool {
        for (set.bits) |word| if (word != 0) return false;
        return true;
    }

    fn eql(a: *const PosSet, b: *const PosSet) bool {
        for (a.bits, b.bits) |x, y| if (x != y) return false;
        return true;
    }
};

pub const Regex = struct {
    nodes: [max_nodes]Node = undefined,
    node_len: u16 = 0,
    kids: [max_kids]u16 = undefined,
    kid_len: u16 = 0,
    classes: [max_classes]Class = undefined,
    class_len: u8 = 0,
    root: u16 = 0,
    lua: bool = false,

    /// Compiles `pattern` for `#match?` (`lua == false`) or `#lua-match?` (`lua == true`). Null:
    /// empty, too long, or outside the supported subset; the predicate then fails closed.
    pub fn init(pattern: []const u8, lua: bool) ?Regex {
        if (pattern.len == 0 or pattern.len > max_pattern_bytes) return null;
        var self: Regex = .{ .lua = lua };
        var parser: Parser = .{ .pattern = pattern, .regex = &self };
        var scratch: Scratch = .{};
        self.root = parser.parseAlt(&scratch) orelse return null;
        if (parser.index != pattern.len) return null;
        return self;
    }

    /// True when `text` matches anywhere. Work is capped by `highlight_regex_steps_max`; a
    /// pattern that would exceed it (nested repeats) fails closed.
    pub fn matches(self: *const Regex, text: []const u8) bool {
        const subject = text[0..@min(text.len, max_text)];
        var matcher: Matcher = .{ .regex = self, .text = subject, .full_len = text.len };
        var start: usize = 0;
        while (start <= subject.len) : (start += 1) {
            var out: PosSet = .{};
            matcher.eval(self.root, start, &out);
            if (matcher.exhausted) return false;
            if (!out.isEmpty()) return true;
        }
        return false;
    }

    /// The matching walk with a shared work budget. Every `eval` step costs one unit; exhaustion
    /// marks the whole match failed rather than returning a partial (possibly wrong) answer.
    const Matcher = struct {
        regex: *const Regex,
        text: []const u8,
        full_len: usize,
        budget: u32 = max_steps,
        exhausted: bool = false,

        fn step(self: *Matcher) bool {
            if (self.budget == 0) {
                self.exhausted = true;
                return false;
            }
            self.budget -= 1;
            return true;
        }

        /// The end positions reachable from `start` by `node`; zero-width assertions only add a
        /// position when their condition holds.
        fn eval(self: *Matcher, node_index: u16, start: usize, out: *PosSet) void {
            if (!self.step()) return;
            switch (self.regex.nodes[node_index]) {
                .empty => out.add(start),
                .literal => |byte| if (start < self.text.len and self.text[start] == byte) out.add(start + 1),
                .any => if (start < self.text.len) out.add(start + 1),
                .class => |index| if (start < self.text.len and classHas(&self.regex.classes[index], self.text[start])) out.add(start + 1),
                .anchor_start => if (start == 0) out.add(start),
                .anchor_end => if (start == self.full_len) out.add(start),
                .alt => |range| for (self.regex.kids[range.start..][0..range.len]) |child| self.eval(child, start, out),
                .concat => |range| self.evalConcat(range, start, out),
                .repeat => |repeat| self.evalRepeat(repeat, start, out),
            }
        }

        fn evalConcat(self: *Matcher, range: Range, start: usize, out: *PosSet) void {
            var current: PosSet = .{};
            current.add(start);
            var next: PosSet = .{};
            for (self.regex.kids[range.start..][0..range.len]) |child| {
                next = .{};
                for (0..max_text + 1) |position| {
                    if (current.bits[position / 64] & (@as(u64, 1) << @intCast(position % 64)) == 0) continue;
                    self.eval(child, position, &next);
                }
                if (next.isEmpty()) return;
                current = next;
            }
            out.unionWith(&current);
        }

        fn evalRepeat(self: *Matcher, repeat: Repeat, start: usize, out: *PosSet) void {
            const limit = @min(repeat.max, max_text + 1);
            var current: PosSet = .{};
            current.add(start);
            if (repeat.min == 0) out.add(start);
            var count: u16 = 0;
            while (count < limit) {
                var next: PosSet = .{};
                for (0..max_text + 1) |position| {
                    if (current.bits[position / 64] & (@as(u64, 1) << @intCast(position % 64)) == 0) continue;
                    self.eval(repeat.child, position, &next);
                }
                count += 1;
                if (count >= repeat.min) out.unionWith(&next);
                // A nullable child changes nothing; stop instead of walking to the cap.
                if (next.isEmpty() or next.eql(&current)) return;
                current = next;
            }
        }
    };

    fn addNode(self: *Regex, node: Node) ?u16 {
        if (self.node_len == max_nodes) return null;
        const index = self.node_len;
        self.nodes[index] = node;
        self.node_len += 1;
        return index;
    }

    fn addClass(self: *Regex, class: Class) ?u8 {
        if (self.class_len == max_classes) return null;
        const index = self.class_len;
        self.classes[index] = class;
        self.class_len += 1;
        return index;
    }

    /// Copies `count` child indices from `scratch` into the shared child array, so each node's
    /// range is contiguous even though nested expressions were parsed in between.
    fn storeKids(self: *Regex, scratch: *const Scratch, base: u16, count: u16) ?Range {
        if (count == 0) return null;
        if (self.kid_len + count > max_kids) return null;
        const start = self.kid_len;
        @memcpy(self.kids[start..][0..count], scratch.items[base..][0..count]);
        self.kid_len += count;
        return .{ .start = start, .len = count };
    }

    const Scratch = struct {
        items: [max_kids]u16 = undefined,
        len: u16 = 0,

        fn push(self: *Scratch, index: u16) bool {
            if (self.len == max_kids) return false;
            self.items[self.len] = index;
            self.len += 1;
            return true;
        }
    };

    const Parser = struct {
        pattern: []const u8,
        index: usize = 0,
        depth: u8 = 0,
        regex: *Regex,

        fn peek(self: *const Parser) ?u8 {
            return if (self.index < self.pattern.len) self.pattern[self.index] else null;
        }

        fn parseAlt(self: *Parser, scratch: *Scratch) ?u16 {
            if (self.depth == max_nesting) return null;
            self.depth += 1;
            defer self.depth -= 1;
            const base = scratch.len;
            var count: u16 = 0;
            while (true) {
                const branch = self.parseConcat(scratch) orelse {
                    scratch.len = base;
                    return null;
                };
                if (!scratch.push(branch)) {
                    scratch.len = base;
                    return null;
                }
                count += 1;
                if (self.peek() != '|') break;
                self.index += 1;
            }
            if (count == 1) {
                const only = scratch.items[base];
                scratch.len = base;
                return only;
            }
            const range = self.regex.storeKids(scratch, base, count) orelse {
                scratch.len = base;
                return null;
            };
            scratch.len = base;
            return self.regex.addNode(.{ .alt = range });
        }

        fn parseConcat(self: *Parser, scratch: *Scratch) ?u16 {
            const base = scratch.len;
            var count: u16 = 0;
            while (true) {
                const byte = self.peek() orelse break;
                if (byte == '|' or byte == ')') break;
                const child = self.parseRepeat(scratch) orelse {
                    scratch.len = base;
                    return null;
                };
                if (!scratch.push(child)) {
                    scratch.len = base;
                    return null;
                }
                count += 1;
            }
            if (count == 0) {
                scratch.len = base;
                return self.regex.addNode(.empty);
            }
            if (count == 1) {
                const only = scratch.items[base];
                scratch.len = base;
                return only;
            }
            const range = self.regex.storeKids(scratch, base, count) orelse {
                scratch.len = base;
                return null;
            };
            scratch.len = base;
            return self.regex.addNode(.{ .concat = range });
        }

        fn parseRepeat(self: *Parser, scratch: *Scratch) ?u16 {
            const atom = self.parseAtom(scratch) orelse return null;
            const quantifier = self.peek() orelse return atom;
            const min: u16, const max: u16 = switch (quantifier) {
                '*' => .{ 0, unbounded },
                '+' => .{ 1, unbounded },
                '?' => .{ 0, 1 },
                '-' => if (self.regex.lua) .{ 0, unbounded } else return atom,
                else => return atom,
            };
            // `^` and `$` are zero-width; a quantifier on them is outside the subset.
            switch (self.regex.nodes[atom]) {
                .anchor_start, .anchor_end => return null,
                else => {},
            }
            self.index += 1;
            return self.regex.addNode(.{ .repeat = .{ .child = atom, .min = min, .max = max } });
        }

        fn parseAtom(self: *Parser, scratch: *Scratch) ?u16 {
            const byte = self.peek() orelse return null;
            switch (byte) {
                '(' => {
                    self.index += 1;
                    const inner = self.parseAlt(scratch) orelse return null;
                    if (self.peek() != ')') return null;
                    self.index += 1;
                    return inner;
                },
                '[' => return self.parseClass(),
                '^' => {
                    self.index += 1;
                    return self.regex.addNode(.anchor_start);
                },
                '$' => {
                    self.index += 1;
                    return self.regex.addNode(.anchor_end);
                },
                '.' => {
                    self.index += 1;
                    return self.regex.addNode(.any);
                },
                // A sigil the dialect does not use is a literal byte: `%` in a regex and `\`
                // in a Lua pattern.
                '\\' => {
                    if (self.regex.lua) {
                        self.index += 1;
                        return self.regex.addNode(.{ .literal = '\\' });
                    }
                    return self.parseEscape('\\');
                },
                '%' => {
                    if (!self.regex.lua) {
                        self.index += 1;
                        return self.regex.addNode(.{ .literal = '%' });
                    }
                    return self.parseEscape('%');
                },
                '|', ')' => return null,
                else => {
                    self.index += 1;
                    return self.regex.addNode(.{ .literal = byte });
                },
            }
        }

        /// A class atom or a single-byte class from an escape (`\d`, `%s`, …). Escapes that would
        /// need assertions (`\b`) or Unicode semantics are refused.
        fn parseEscape(self: *Parser, sigil: u8) ?u16 {
            self.index += 1; // the sigil
            const code = self.peek() orelse return null;
            self.index += 1;
            if (code == sigil) return self.regex.addNode(.{ .literal = code }); // `%%` or `\\`
            var class = emptyClass();
            switch (code) {
                'd' => addAscii(&class, std.ascii.isDigit),
                'D' => {
                    addAscii(&class, std.ascii.isDigit);
                    negateClass(&class);
                },
                'w' => addWord(&class),
                'W' => {
                    addWord(&class);
                    negateClass(&class);
                },
                's' => addAscii(&class, std.ascii.isWhitespace),
                'S' => {
                    addAscii(&class, std.ascii.isWhitespace);
                    negateClass(&class);
                },
                'a' => addAscii(&class, std.ascii.isAlphabetic),
                'l' => addAscii(&class, std.ascii.isLower),
                'u' => addAscii(&class, std.ascii.isUpper),
                'x' => addAscii(&class, std.ascii.isHex),
                'n' => return self.regex.addNode(.{ .literal = '\n' }),
                't' => return self.regex.addNode(.{ .literal = '\t' }),
                'r' => return self.regex.addNode(.{ .literal = '\r' }),
                else => {
                    // A punctuation escape (`\.`, `\(`, `\+`) is a literal; an unknown letter
                    // (`\b`, `\p{…}`) may need semantics this engine does not have.
                    if (std.ascii.isAlphabetic(code)) return null;
                    return self.regex.addNode(.{ .literal = code });
                },
            }
            return self.regex.addNode(.{ .class = self.regex.addClass(class) orelse return null });
        }

        /// `[...]`: literals, ranges, escapes, and a leading `^` negation. A `]` immediately after
        /// the opening (or after `^`) is a literal, as in POSIX.
        fn parseClass(self: *Parser) ?u16 {
            if (self.peek() != '[') return null;
            self.index += 1;
            var class = emptyClass();
            var negated = false;
            if (self.peek() == '^') {
                negated = true;
                self.index += 1;
            }
            var first = true;
            while (true) {
                const byte = self.peek() orelse return null;
                if (byte == ']' and !first) {
                    self.index += 1;
                    break;
                }
                first = false;
                self.index += 1;
                var low: u8 = byte;
                const is_escape = (byte == '\\' and !self.regex.lua) or (byte == '%' and self.regex.lua);
                if (is_escape) {
                    const code = self.peek() orelse return null;
                    self.index += 1;
                    const escaped = self.classEscape(byte, code, &class) orelse return null;
                    if (escaped) continue;
                    low = code;
                }
                // A range `a-z`; a `-` just before `]` is a literal.
                if (self.peek() == '-' and self.index + 1 < self.pattern.len and self.pattern[self.index + 1] != ']') {
                    self.index += 1;
                    var high = self.peek() orelse return null;
                    self.index += 1;
                    const high_is_escape = (high == '\\' and !self.regex.lua) or (high == '%' and self.regex.lua);
                    if (high_is_escape) {
                        const code = self.peek() orelse return null;
                        self.index += 1;
                        high = code;
                    }
                    if (low > high) return null;
                    var value: u16 = low;
                    while (value <= high) : (value += 1) addByte(&class, @intCast(value));
                } else {
                    addByte(&class, low);
                }
            }
            if (negated) negateClass(&class);
            return self.regex.addNode(.{ .class = self.regex.addClass(class) orelse return null });
        }

        /// Adds a multi-byte class (`\d`, `%a`, …) inside `[...]`. Returns null for an unsupported
        /// escape, false when `code` is a plain literal, true when it was a class.
        fn classEscape(self: *Parser, sigil: u8, code: u8, class: *Class) ?bool {
            if (sigil == '%' and !self.regex.lua) return false;
            if (sigil == '\\' and self.regex.lua) return false;
            switch (code) {
                'd' => addAscii(class, std.ascii.isDigit),
                'w' => addWord(class),
                's' => addAscii(class, std.ascii.isWhitespace),
                'a' => addAscii(class, std.ascii.isAlphabetic),
                'l' => addAscii(class, std.ascii.isLower),
                'u' => addAscii(class, std.ascii.isUpper),
                'x' => addAscii(class, std.ascii.isHex),
                else => {
                    if (std.ascii.isAlphabetic(code)) return null;
                    return false;
                },
            }
            return true;
        }
    };
};

fn emptyClass() Class {
    return .{ 0, 0, 0, 0 };
}

fn addByte(class: *Class, byte: u8) void {
    class[byte / 64] |= @as(u64, 1) << @intCast(byte % 64);
}

fn addAscii(class: *Class, comptime predicate: fn (u8) bool) void {
    var byte: u16 = 0;
    while (byte < 256) : (byte += 1) {
        if (predicate(@intCast(byte))) addByte(class, @intCast(byte));
    }
}

fn addWord(class: *Class) void {
    var byte: u16 = 0;
    while (byte < 256) : (byte += 1) {
        const value: u8 = @intCast(byte);
        if (std.ascii.isAlphanumeric(value) or value == '_') addByte(class, value);
    }
}

fn negateClass(class: *Class) void {
    for (&class.*) |*word| word.* = ~word.*;
}

fn classHas(class: *const Class, byte: u8) bool {
    return class[byte / 64] & (@as(u64, 1) << @intCast(byte % 64)) != 0;
}

const testing = std.testing;

fn matches(pattern: []const u8, lua: bool, text: []const u8) bool {
    const regex = Regex.init(pattern, lua) orelse return false;
    return regex.matches(text);
}

test "regex: literals, anchors and end" {
    try testing.expect(matches("^//!", false, "//! doc"));
    try testing.expect(!matches("^//!", false, " //! doc"));
    try testing.expect(matches("^-", false, "-"));
    try testing.expect(matches("^ab$", false, "ab"));
    try testing.expect(!matches("^ab$", false, "abc"));
    try testing.expect(matches("bc", false, "abcd")); // unanchored search
    try testing.expect(!matches("^bc", false, "abcd"));
}

test "regex: classes, ranges, negation and quantifiers" {
    try testing.expect(matches("^[A-Z]$", false, "Q"));
    try testing.expect(!matches("^[A-Z]$", false, "q"));
    try testing.expect(matches("^[a-z0-9_]+$", false, "snake_case_42"));
    try testing.expect(!matches("^[a-z0-9_]+$", false, "has space"));
    try testing.expect(matches("^[^0-9]+$", false, "abc"));
    try testing.expect(!matches("^[^0-9]+$", false, "ab3"));
    try testing.expect(matches("^a*$", false, ""));
    try testing.expect(matches("^a+$", false, "aaa"));
    try testing.expect(!matches("^a+$", false, ""));
    try testing.expect(matches("^ab?c$", false, "ac"));
}

test "regex: groups and alternation" {
    const builtins = "^(append|cap|close|print|println|len)$";
    try testing.expect(matches(builtins, false, "print"));
    try testing.expect(matches(builtins, false, "append"));
    try testing.expect(!matches(builtins, false, "printer"));
    try testing.expect(!matches(builtins, false, "Print"));
}

test "regex: escapes and Lua patterns" {
    try testing.expect(matches("^[A-Z][A-Z\\d_]+$", false, "FOO_42"));
    try testing.expect(matches("^\\d+$", false, "123"));
    try testing.expect(!matches("^\\d+$", false, "12a"));
    try testing.expect(matches("^a\\nb$", false, "a\nb"));
    try testing.expect(matches("^a\\tb$", false, "a\tb"));
    try testing.expect(matches("^a\\rb$", false, "a\rb"));
    // A dialect's unused sigil is literal inside a class too.
    try testing.expect(matches("^[%]$", false, "%"));
    try testing.expect(matches("^[\\]$", true, "\\"));
    try testing.expect(matches("^%d+$", true, "123"));
    try testing.expect(matches("^[A-Z][A-Z_0-9]+$", true, "ABC_9"));
    try testing.expect(matches("^%a+$", true, "abcXYZ"));
    try testing.expect(!matches("^%a+$", true, "abc9"));
    // A dialect's unused sigil is a literal byte, not a dropped escape.
    try testing.expect(matches("^100%$", false, "100%"));
    try testing.expect(matches("^a%%b$", true, "a%b"));
    try testing.expect(Regex.init("^a%b$", true) == null); // Lua's %b is balanced-pair, not literal
}

test "regex: an anchored branch does not anchor the whole alternation" {
    try testing.expect(matches("^a|b", false, "xb"));
    try testing.expect(matches("^(a|b)$", false, "b"));
    try testing.expect(!matches("^a|b", false, "xa"));
}

test "regex: nested repeats terminate within the work budget" {
    var subject: [max_text]u8 = undefined;
    @memset(&subject, 'a');
    // This shape is in the grammar's subset; without a budget it walks 257^depth states.
    try testing.expect(!matches("((a*)*)*b", false, &subject));
    try testing.expect(Regex.init("^*", false) == null); // a quantifier on an anchor is refused
}

test "regex: outside the subset fails closed" {
    try testing.expect(Regex.init("", false) == null);
    try testing.expect(Regex.init("\\bword\\b", false) == null);
    try testing.expect(Regex.init("(unclosed", false) == null);
    try testing.expect(Regex.init("[z-a]", false) == null);
    var long: [max_pattern_bytes + 1]u8 = undefined;
    @memset(&long, 'a');
    try testing.expect(Regex.init(&long, false) == null);
    // An end anchor cannot hold when the subject is truncated at `max_text`.
    var subject: [max_text + 10]u8 = undefined;
    @memset(&subject, 'a');
    try testing.expect(!matches("^a+$", false, &subject));
}
