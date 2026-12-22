//! Key mappings for the config file (`map` / `unmap`, DESIGN §9, ADR-089) and Vim-style key
//! notation (`j`, `<Esc>`, `<C-d>`, `<Space>`, …). Pure, fixed-size, no allocator.
//!
//! A mapping's left-hand side is 1–`keymap_lhs_keys_max` keys typed in normal mode; its
//! right-hand side is 0–`keymap_rhs_keys_max` keys (0: `<Nop>`) fed to the machine as if typed,
//! except that generated keys never match another mapping: mappings are non-recursive
//! (`noremap` semantics, also for `map`), so a mapping cannot loop. The lhs set is prefix-free:
//! no mapping's lhs may be a proper prefix of another's, because the machine waits for keys
//! without a timeout (DESIGN §9).
const std = @import("std");
const limits = @import("limits");
const assert = std.debug.assert;

/// A key press as the machine sees it: what the key types under the current layout, Shift
/// applied ('G', '{', ':', 'é'); 0 for keys that type nothing. Matching the typed character
/// (not the physical key) keeps `{ } % $ ^` right on every layout. `named` is set for
/// Esc/CR/BS/Tab and `ctrl` for Ctrl combinations.
pub const Key = struct {
    char: u21 = 0,
    named: Named = .none,
    ctrl: bool = false,

    pub const Named = enum { none, escape, enter, backspace, tab };

    /// Shift, Ctrl, Alt alone: no character and no name. Ignored, so the Shift typed between
    /// `g` and `T` doesn't cancel the pending `g`.
    pub fn isBareModifier(key: Key) bool {
        return key.char == 0 and key.named == .none;
    }

    pub fn eql(a: Key, b: Key) bool {
        return a.char == b.char and a.named == b.named and a.ctrl == b.ctrl;
    }
};

/// A plain digit key (`1`…`9`, `0` without Ctrl): counts are taken before mapping matching, so
/// a mapping's lhs can never start with one. The machine's `takeDigit` decides whether a `0`
/// is a count; rejecting both digits keeps that rule simple.
pub fn isPlainDigit(key: Key) bool {
    return key.named == .none and !key.ctrl and key.char >= '0' and key.char <= '9';
}

pub const Entry = struct {
    lhs_len: u8 = 0,
    lhs: [limits.keymap_lhs_keys_max]Key = undefined,
    rhs_len: u8 = 0,
    rhs: [limits.keymap_rhs_keys_max]Key = undefined,

    pub fn lhsKeys(entry: *const Entry) []const Key {
        return entry.lhs[0..entry.lhs_len];
    }

    pub fn rhsKeys(entry: *const Entry) []const Key {
        return entry.rhs[0..entry.rhs_len];
    }
};

pub const AddError = error{
    /// `keymap_entries_max` mappings are already defined.
    Full,
    /// The lhs equals another mapping's lhs prefix (or the reverse): not prefix-free.
    PrefixConflict,
    /// Empty lhs, or an lhs starting with a plain count digit.
    InvalidLhs,
};

pub const Keymap = struct {
    entries: [limits.keymap_entries_max]Entry = undefined,
    len: u32 = 0,

    comptime {
        assert(limits.keymap_entries_max <= std.math.maxInt(u32));
        assert(limits.keymap_lhs_keys_max >= 1);
        assert(limits.keymap_lhs_keys_max <= std.math.maxInt(u8));
        assert(limits.keymap_rhs_keys_max <= std.math.maxInt(u8));
    }

    /// Adds a mapping; an existing mapping with the same lhs gets the new rhs (Vim's
    /// redefine). A prefix conflict keeps the existing set and fails.
    pub fn add(map: *Keymap, lhs: []const Key, rhs: []const Key) AddError!void {
        assert(lhs.len <= limits.keymap_lhs_keys_max);
        assert(rhs.len <= limits.keymap_rhs_keys_max);
        if (lhs.len == 0 or isPlainDigit(lhs[0])) return error.InvalidLhs;
        if (map.len > 0) {
            for (map.entries[0..map.len]) |*entry| {
                const existing = entry.lhsKeys();
                if (sameKeys(existing, lhs)) {
                    @memcpy(entry.rhs[0..rhs.len], rhs);
                    entry.rhs_len = @intCast(rhs.len);
                    return;
                }
                if (isPrefix(existing, lhs) or isPrefix(lhs, existing)) return error.PrefixConflict;
            }
        }
        if (map.len >= limits.keymap_entries_max) return error.Full;
        const entry = &map.entries[map.len];
        @memcpy(entry.lhs[0..lhs.len], lhs);
        @memcpy(entry.rhs[0..rhs.len], rhs);
        entry.lhs_len = @intCast(lhs.len);
        entry.rhs_len = @intCast(rhs.len);
        map.len += 1;
    }

    /// Removes the mapping whose lhs equals `lhs`; false: none matched.
    pub fn remove(map: *Keymap, lhs: []const Key) bool {
        for (map.entries[0..map.len], 0..) |*entry, index| {
            if (!sameKeys(entry.lhsKeys(), lhs)) continue;
            map.len -= 1;
            if (index != map.len) map.entries[index] = map.entries[map.len];
            return true;
        }
        return false;
    }

    /// The mapping whose lhs is exactly `keys`, if any.
    pub fn findExact(map: *const Keymap, keys: []const Key) ?*const Entry {
        for (map.entries[0..map.len]) |*entry| {
            if (sameKeys(entry.lhsKeys(), keys)) return entry;
        }
        return null;
    }

    /// Whether some mapping's lhs starts with `keys` (equality included; `findExact` is
    /// checked first by the machine).
    pub fn hasPrefix(map: *const Keymap, keys: []const Key) bool {
        for (map.entries[0..map.len]) |*entry| {
            if (isPrefix(keys, entry.lhsKeys())) return true;
        }
        return false;
    }
};

fn sameKeys(a: []const Key, b: []const Key) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!x.eql(y)) return false;
    return true;
}

/// Whether `prefix` is equal to or a prefix of `seq`.
fn isPrefix(prefix: []const Key, seq: []const Key) bool {
    if (prefix.len > seq.len) return false;
    return sameKeys(prefix, seq[0..prefix.len]);
}

pub const ParseKeyError = error{
    /// An unknown `<...>` name, an unterminated `<`, invalid UTF-8 or a raw control character.
    InvalidKey,
    /// More keys than the output buffer holds.
    TooManyKeys,
};

/// Vim-style key notation → keys: printable text (`j`, `%`, `é`, a raw space = Space) and
/// angle-bracket names `<Esc>`, `<CR>`/`<Enter>`, `<BS>`/`<Backspace>`, `<Tab>`, `<Space>`,
/// `<leader>` (Space, DESIGN §17), `<lt>` (a literal `<`) and `<C-x>` (Ctrl + one character).
/// Names are case-insensitive; a bare `<` is always parsed as a name (use `<lt>` for the key).
/// `<Nop>` is not a key: the config parser handles it as an empty right-hand side.
pub fn parseKeys(text: []const u8, out: []Key) ParseKeyError![]Key {
    var count: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        if (text[at] == '<') {
            const close = std.mem.indexOfScalarPos(u8, text, at + 1, '>') orelse return error.InvalidKey;
            const name = text[at + 1 .. close];
            if (name.len == 0) return error.InvalidKey;
            const key = namedKey(name) orelse return error.InvalidKey;
            at = close + 1;
            if (count == out.len) return error.TooManyKeys;
            out[count] = key;
            count += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(text[at]) catch return error.InvalidKey;
        if (at + len > text.len) return error.InvalidKey;
        const char = std.unicode.utf8Decode(text[at..][0..len]) catch return error.InvalidKey;
        if (char < ' ' or char == 0x7f) return error.InvalidKey;
        at += len;
        if (count == out.len) return error.TooManyKeys;
        out[count] = .{ .char = char };
        count += 1;
    }
    return out[0..count];
}

fn namedKey(name: []const u8) ?Key {
    if (name.len >= 3 and (name[0] == 'C' or name[0] == 'c') and name[1] == '-') {
        const rest = name[2..];
        const len = std.unicode.utf8ByteSequenceLength(rest[0]) catch return null;
        if (len != rest.len) return null; // `<C-Space>` or `<C-Esc>`: one character only.
        const char = std.unicode.utf8Decode(rest) catch return null;
        if (char < ' ' or char == 0x7f) return null;
        return .{ .char = char, .ctrl = true };
    }
    if (std.ascii.eqlIgnoreCase(name, "Esc")) return .{ .named = .escape };
    if (std.ascii.eqlIgnoreCase(name, "CR") or std.ascii.eqlIgnoreCase(name, "Enter")) return .{ .named = .enter };
    if (std.ascii.eqlIgnoreCase(name, "BS") or std.ascii.eqlIgnoreCase(name, "Backspace")) return .{ .named = .backspace };
    if (std.ascii.eqlIgnoreCase(name, "Tab")) return .{ .named = .tab };
    if (std.ascii.eqlIgnoreCase(name, "Space") or std.ascii.eqlIgnoreCase(name, "leader")) return .{ .char = ' ' };
    if (std.ascii.eqlIgnoreCase(name, "lt")) return .{ .char = '<' };
    return null;
}

const testing = std.testing;

fn expectKeys(expected: []const Key, actual: []const Key) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |e, a| try testing.expect(e.eql(a));
}

test "parseKeys: printed characters, UTF-8 and a raw space" {
    var out: [8]Key = undefined;
    try expectKeys(&.{.{ .char = 'j' }}, try parseKeys("j", &out));
    try expectKeys(&.{ .{ .char = 'G' }, .{ .char = '%' } }, try parseKeys("G%", &out));
    try expectKeys(&.{.{ .char = 'é' }}, try parseKeys("é", &out));
    try expectKeys(&.{.{ .char = ' ' }}, try parseKeys(" ", &out));
    try expectKeys(&.{ .{ .char = '<' }, .{ .char = '>' } }, try parseKeys("<lt>>", &out));
    try testing.expectEqual(@as(usize, 0), (try parseKeys("", &out)).len);
}

test "parseKeys: Vim key names and Ctrl" {
    var out: [8]Key = undefined;
    try expectKeys(&.{.{ .named = .escape }}, try parseKeys("<Esc>", &out));
    try expectKeys(&.{.{ .named = .escape }}, try parseKeys("<esc>", &out));
    try expectKeys(&.{.{ .named = .enter }}, try parseKeys("<CR>", &out));
    try expectKeys(&.{.{ .named = .enter }}, try parseKeys("<Enter>", &out));
    try expectKeys(&.{.{ .named = .backspace }}, try parseKeys("<BS>", &out));
    try expectKeys(&.{.{ .named = .backspace }}, try parseKeys("<Backspace>", &out));
    try expectKeys(&.{.{ .named = .tab }}, try parseKeys("<Tab>", &out));
    try expectKeys(&.{.{ .char = ' ' }}, try parseKeys("<Space>", &out));
    try expectKeys(&.{.{ .char = ' ' }}, try parseKeys("<leader>", &out));
    try expectKeys(&.{.{ .char = 'd', .ctrl = true }}, try parseKeys("<C-d>", &out));
    try expectKeys(&.{.{ .char = '-', .ctrl = true }}, try parseKeys("<C-->", &out));
    try expectKeys(&.{ .{ .char = 'g' }, .{ .char = 'g' } }, try parseKeys("gg", &out));
}

test "parseKeys: malformed notation is InvalidKey and a full buffer is TooManyKeys" {
    var out: [2]Key = undefined;
    for ([_][]const u8{ "<", "<>", "<Foo>", "<C>", "<C->", "<C-Space>", "<C-Esc>", "\x01", "\x7f", "\xff", "<Esc" }) |bad| {
        try testing.expectError(error.InvalidKey, parseKeys(bad, &out));
    }
    try testing.expectError(error.TooManyKeys, parseKeys("abc", &out));
    try testing.expectError(error.TooManyKeys, parseKeys("<Esc><CR><Tab>", &out));
}

test "add, redefine, unmap and prefix-free conflicts" {
    var map: Keymap = .{};
    var lhs_a: [1]Key = .{.{ .char = 'J' }};
    var lhs_b: [1]Key = .{.{ .char = 'x' }};
    var rhs_5j: [2]Key = .{ .{ .char = '5' }, .{ .char = 'j' } };
    var rhs_k: [1]Key = .{.{ .char = 'k' }};

    try map.add(&lhs_a, &rhs_5j);
    try testing.expectEqual(@as(u32, 1), map.len);
    try expectKeys(&rhs_5j, map.findExact(&lhs_a).?.rhsKeys());

    // Redefining the same lhs replaces its rhs.
    try map.add(&lhs_a, &rhs_k);
    try testing.expectEqual(@as(u32, 1), map.len);
    try expectKeys(&rhs_k, map.findExact(&lhs_a).?.rhsKeys());

    // A longer lhs sharing a prefix and a shorter prefix of an existing one both conflict.
    var lhs_xx: [2]Key = .{ .{ .char = 'x' }, .{ .char = 'x' } };
    var lhs_xy: [2]Key = .{ .{ .char = 'x' }, .{ .char = 'y' } };
    try map.add(&lhs_b, &rhs_k);
    try testing.expectError(error.PrefixConflict, map.add(&lhs_xx, &rhs_k));
    try testing.expect(map.remove(&lhs_b));
    try map.add(&lhs_xx, &rhs_k);
    try testing.expectError(error.PrefixConflict, map.add(&lhs_b, &rhs_k));
    try map.add(&lhs_xy, &rhs_k); // Same length: no prefix relation.
    try testing.expect(map.hasPrefix(lhs_xx[0..1]));

    // A count digit as the first key is refused.
    var lhs_digit: [1]Key = .{.{ .char = '1' }};
    try testing.expectError(error.InvalidLhs, map.add(&lhs_digit, &rhs_k));
    try testing.expectError(error.InvalidLhs, map.add(&.{}, &rhs_k));
    try testing.expect(!map.remove(&lhs_b));
}

test "the table is bounded by keymap_entries_max" {
    var map: Keymap = .{};
    var rhs: [1]Key = .{.{ .char = 'j' }};
    // Printable ASCII minus the ten digits: 84 candidate single-key lhs values.
    var code: u8 = 33;
    for (0..limits.keymap_entries_max) |_| {
        while (code >= '0' and code <= '9') code += 1;
        var lhs: [1]Key = .{.{ .char = code }};
        try map.add(&lhs, &rhs);
        code += 1;
    }
    try testing.expectEqual(limits.keymap_entries_max, map.len);
    while (code >= '0' and code <= '9') code += 1;
    var lhs_extra: [1]Key = .{.{ .char = code }};
    try testing.expectError(error.Full, map.add(&lhs_extra, &rhs));
    try testing.expectError(error.InvalidLhs, map.add(&.{.{ .char = '1' }}, &rhs));
}

test "random notation text never crashes parseKeys" {
    var prng: std.Random.DefaultPrng = .init(0x6b657973);
    const random = prng.random();
    const alphabet = "abcG%<>C- EscCRBkTablte\n\xff\x00";
    var text: [32]u8 = undefined;
    var out: [limits.keymap_lhs_keys_max]Key = undefined;
    for (0..20_000) |_| {
        const len = random.uintAtMost(usize, text.len);
        for (text[0..len]) |*byte| byte.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        _ = parseKeys(text[0..len], &out) catch {};
    }
}
