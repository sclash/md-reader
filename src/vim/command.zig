//! Command-line parser: the text typed after `:` → a `Command` (DESIGN §9 "Command line").
//! Pure and total: any byte string gives a command or a named error, never a crash.
//! M2 knows `:set bg=dark|light|system` (and Vim's spellings `se`, `background`); M3 adds a bare
//! `:e` (reload from disk); M4 adds `:e {path}`, `:tabnew`, `:q`, the other options and their
//! completions.
const std = @import("std");
const style = @import("style");

const Mode = style.theme.Mode;
const assert = std.debug.assert;

pub const Command = union(enum) {
    /// An empty line (`:` then Enter): Vim does nothing, and neither do we.
    none,
    set_bg: Mode,
    /// `:e`, `:edit` (and `:e!`: mdr has no unsaved changes to discard): read the file again.
    reload,
};

pub const ParseError = error{
    /// The first word isn't a command mdr knows.
    UnknownCommand,
    /// `:set` without an option, or with one mdr doesn't know.
    UnknownOption,
    /// `bg` without `=value`, or a value that isn't `dark`, `light` or `system`.
    InvalidValue,
    /// Vim's E488: an argument to a command that takes none here (`:e {path}` arrives in M4).
    TrailingCharacters,
};

pub fn parse(line: []const u8) ParseError!Command {
    const trimmed = std.mem.trim(u8, line, " ");
    if (trimmed.len == 0) return .none;
    const name_end = std.mem.indexOfScalar(u8, trimmed, ' ') orelse trimmed.len;
    const name = trimmed[0..name_end];
    const argument = std.mem.trim(u8, trimmed[name_end..], " ");
    for ([_][]const u8{ "e", "edit", "e!", "edit!" }) |spelling| {
        if (!std.mem.eql(u8, name, spelling)) continue;
        if (argument.len > 0) return error.TrailingCharacters;
        return .reload;
    }
    if (!std.mem.eql(u8, name, "set") and !std.mem.eql(u8, name, "se")) return error.UnknownCommand;
    const equals = std.mem.indexOfScalar(u8, argument, '=');
    const option = argument[0 .. equals orelse argument.len];
    if (!std.mem.eql(u8, option, "bg") and !std.mem.eql(u8, option, "background")) return error.UnknownOption;
    const value = argument[(equals orelse return error.InvalidValue) + 1 ..];
    const mode = std.meta.stringToEnum(Mode, value) orelse return error.InvalidValue;
    assert(option.len > 0 and value.len > 0);
    return .{ .set_bg = mode };
}

const testing = std.testing;

test "set bg= in every spelling Vim accepts" {
    try testing.expectEqual(Command{ .set_bg = .dark }, try parse("set bg=dark"));
    try testing.expectEqual(Command{ .set_bg = .light }, try parse("se bg=light"));
    try testing.expectEqual(Command{ .set_bg = .system }, try parse("set background=system"));
    try testing.expectEqual(Command{ .set_bg = .dark }, try parse("  set   bg=dark "));
}

test "e reloads, in every spelling Vim accepts; a path is M4's" {
    for ([_][]const u8{ "e", "edit", "e!", "edit!", "  e  " }) |line| try testing.expectEqual(Command.reload, try parse(line));
    try testing.expectError(error.TrailingCharacters, parse("e README.md"));
    try testing.expectError(error.UnknownCommand, parse("ed"));
    try testing.expectError(error.UnknownCommand, parse("e!!"));
}

test "an empty line does nothing" {
    try testing.expectEqual(Command.none, try parse(""));
    try testing.expectEqual(Command.none, try parse("   "));
}

test "every malformed line names what's wrong" {
    try testing.expectError(error.UnknownCommand, parse("sett bg=dark"));
    try testing.expectError(error.UnknownCommand, parse("q"));
    try testing.expectError(error.UnknownOption, parse("set"));
    try testing.expectError(error.UnknownOption, parse("set wrap"));
    try testing.expectError(error.UnknownOption, parse("set =dark"));
    try testing.expectError(error.InvalidValue, parse("set bg"));
    try testing.expectError(error.InvalidValue, parse("set bg="));
    try testing.expectError(error.InvalidValue, parse("set bg=sepia"));
    try testing.expectError(error.UnknownOption, parse("set bg = dark")); // Vim: "E518: Unknown option: bg".
}

test "arbitrary bytes never crash the parser" {
    var prng: std.Random.DefaultPrng = .init(0x6d6472);
    const random = prng.random();
    const alphabet = "setbg=darklighsym !\x00\xff";
    var line: [64]u8 = undefined;
    for (0..20_000) |_| {
        const len = random.uintAtMost(usize, line.len);
        for (line[0..len]) |*byte| byte.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        _ = parse(line[0..len]) catch {};
    }
}
