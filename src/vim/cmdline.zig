//! Command-line parser: the text typed after `:` → a `Command` (DESIGN §9 "Command line").
//! Pure and total: any byte string gives a command or a named error, never a crash, and nothing
//! is allocated. A path argument is a slice of the input line, so the caller uses (or copies)
//! it before the line changes.
//!
//! Spellings follow Vim where Vim has the command (`:e`, `:edit`, `:q`, `:quit`, `:bn`,
//! `:bnext`, …). `:win` and `:reload` are mdr's own.
const std = @import("std");
const limits = @import("limits");
const style = @import("style");

const Mode = style.theme.Mode;
const assert = std.debug.assert;

pub const Command = union(enum) {
    /// An empty line (`:` then Enter): Vim does nothing, and neither do we.
    none,
    /// `:e`, `:edit`, `:e!` with no path, `:reload`: read the file again (mdr has no unsaved
    /// changes, so `!` changes nothing).
    reload,
    /// `:e {path}`: open the path in this view, relative to the document's directory.
    edit: []const u8,
    /// `:tabnew [path]`, `:tabe[dit] [path]`: a new tab; without a path it shows the same doc.
    tab_new: ?[]const u8,
    /// `:win [path]`: a new OS window; without a path it shows the same doc.
    window_new: ?[]const u8,
    /// `:b {n}` (1-based, as `:ls` lists them) or `:b {name}` (a unique substring of a path).
    buffer: Buffer,
    /// `:bd`, `:bd!`, `:bdelete`: delete the current buffer (`null`) or `{n}`/`{name}`.
    bdelete: ?Buffer,
    buffer_next,
    buffer_previous,
    /// `:ls`, `:buffers`, `:files`.
    list_buffers,
    /// `:marks`: the view's set marks (`layout` rows, M4 task 7).
    list_marks,
    /// `:q`, `:quit`, `:close` (and `!`): close this view; the last one closes the window.
    quit,
    /// `:qa`, `:qall`, `:quitall` (and `!`): exit mdr.
    quit_all,
    set: Option,

    pub const Buffer = union(enum) { number: u32, name: []const u8 };
};

pub const Option = union(enum) {
    bg: Mode,
    remote_images: bool,
    /// `wrap` / `nowrap` / `wrap!` (`invwrap`): null toggles.
    wrap: ?bool,
    zoom: f32,
};

pub const ParseError = error{
    /// The first word isn't a command mdr knows.
    UnknownCommand,
    /// `:set` without an option, or with one mdr doesn't know.
    UnknownOption,
    /// An option given a value it doesn't take (`bg=sepia`, `zoom=9`, `wrap=on`).
    InvalidValue,
    /// Vim's E488: an argument to a command that takes none (`:ls x`, `:q file`).
    TrailingCharacters,
    /// Vim's E471: a command that needs an argument got none (`:b`).
    ArgumentRequired,
};

pub fn parse(line: []const u8) ParseError!Command {
    assert(line.len <= limits.command_line_bytes_max);
    const trimmed = std.mem.trim(u8, line, " ");
    if (trimmed.len == 0) return .none;
    const name_end = std.mem.indexOfScalar(u8, trimmed, ' ') orelse trimmed.len;
    const name = trimmed[0..name_end];
    const argument = std.mem.trim(u8, trimmed[name_end..], " ");
    const verb = verbOf(name) orelse return error.UnknownCommand;
    const optional: ?[]const u8 = if (argument.len == 0) null else argument;
    return switch (verb) {
        .edit => if (optional) |path| .{ .edit = path } else .reload,
        .reload => if (optional == null) .reload else error.TrailingCharacters,
        .tab_new => .{ .tab_new = optional },
        .window_new => .{ .window_new = optional },
        .buffer => .{ .buffer = try bufferOf(optional orelse return error.ArgumentRequired) },
        .bdelete => .{ .bdelete = if (optional) |arg| try bufferOf(arg) else null },
        .set => .{ .set = try optionOf(optional orelse return error.UnknownOption) },
        .buffer_next, .buffer_previous, .list_buffers, .list_marks, .quit, .quit_all => if (optional != null)
            error.TrailingCharacters
        else switch (verb) {
            .buffer_next => .buffer_next,
            .buffer_previous => .buffer_previous,
            .list_buffers => .list_buffers,
            .list_marks => .list_marks,
            .quit => .quit,
            .quit_all => .quit_all,
            else => unreachable, // The outer prong.
        },
    };
}

const Verb = enum { edit, reload, tab_new, window_new, buffer, bdelete, buffer_next, buffer_previous, list_buffers, list_marks, quit, quit_all, set };

/// Every spelling, Vim's abbreviations included. A trailing `!` is accepted where Vim accepts it
/// and means nothing more here (mdr never has unsaved changes to force past).
const spellings = [_]struct { []const u8, Verb }{
    .{ "e", .edit },          .{ "edit", .edit },          .{ "reload", .reload },
    .{ "tabnew", .tab_new },  .{ "tabe", .tab_new },       .{ "tabedit", .tab_new },
    .{ "win", .window_new },  .{ "b", .buffer },           .{ "buffer", .buffer },
    .{ "bd", .bdelete },      .{ "bdelete", .bdelete },
    .{ "bn", .buffer_next },  .{ "bnext", .buffer_next },  .{ "bp", .buffer_previous },
    .{ "bN", .buffer_previous }, .{ "bprevious", .buffer_previous }, .{ "bNext", .buffer_previous },
    .{ "ls", .list_buffers }, .{ "buffers", .list_buffers }, .{ "files", .list_buffers },
    .{ "marks", .list_marks },
    .{ "q", .quit },          .{ "quit", .quit },          .{ "close", .quit },
    .{ "qa", .quit_all },     .{ "qall", .quit_all },      .{ "quitall", .quit_all },
    .{ "se", .set },          .{ "set", .set },
};

fn verbOf(name: []const u8) ?Verb {
    const bare = if (std.mem.endsWith(u8, name, "!")) name[0 .. name.len - 1] else name;
    const banged = bare.len != name.len;
    for (spellings) |spelling| {
        if (!std.mem.eql(u8, bare, spelling[0])) continue;
        const verb = spelling[1];
        // Vim takes `!` on these only; `:set!` or `:ls!` mean something else there.
        const bang_ok = switch (verb) {
            .edit, .tab_new, .buffer, .bdelete, .buffer_next, .buffer_previous, .quit, .quit_all => true,
            .reload, .window_new, .list_buffers, .list_marks, .set => false,
        };
        return if (banged and !bang_ok) null else verb;
    }
    return null;
}

fn bufferOf(argument: []const u8) ParseError!Command.Buffer {
    assert(argument.len > 0);
    for (argument) |byte| {
        if (!std.ascii.isDigit(byte)) return .{ .name = argument };
    }
    const number = std.fmt.parseUnsigned(u32, argument, 10) catch return error.InvalidValue;
    if (number == 0) return error.InvalidValue; // `:ls` numbers from 1, as Vim's do.
    return .{ .number = number };
}

fn optionOf(argument: []const u8) ParseError!Option {
    assert(argument.len > 0);
    if (std.mem.indexOfScalar(u8, argument, ' ') != null) return error.UnknownOption; // `bg = dark`: Vim's E518.
    const equals = std.mem.indexOfScalar(u8, argument, '=');
    const name = argument[0 .. equals orelse argument.len];
    const value: ?[]const u8 = if (equals) |at| argument[at + 1 ..] else null;
    if (eqlAny(name, &.{ "bg", "background" })) {
        const mode = std.meta.stringToEnum(Mode, value orelse return error.InvalidValue);
        return .{ .bg = mode orelse return error.InvalidValue };
    }
    if (eqlAny(name, &.{"remoteimages"})) {
        const text = value orelse return error.InvalidValue;
        if (std.mem.eql(u8, text, "on")) return .{ .remote_images = true };
        if (std.mem.eql(u8, text, "off")) return .{ .remote_images = false };
        return error.InvalidValue;
    }
    if (eqlAny(name, &.{ "wrap", "nowrap", "wrap!", "invwrap" })) {
        if (value != null) return error.InvalidValue; // A boolean option takes no `=`.
        if (std.mem.eql(u8, name, "wrap")) return .{ .wrap = true };
        if (std.mem.eql(u8, name, "nowrap")) return .{ .wrap = false };
        return .{ .wrap = null };
    }
    if (eqlAny(name, &.{"zoom"})) {
        const text = value orelse return error.InvalidValue;
        const zoom = std.fmt.parseFloat(f32, text) catch return error.InvalidValue;
        // `!(a <= z)` also rejects NaN, which parseFloat accepts ("nan").
        if (!(zoom >= limits.zoom_min and zoom <= limits.zoom_max)) return error.InvalidValue;
        return .{ .zoom = zoom };
    }
    return error.UnknownOption;
}

fn eqlAny(text: []const u8, candidates: []const []const u8) bool {
    for (candidates) |candidate| {
        if (std.mem.eql(u8, text, candidate)) return true;
    }
    return false;
}

const testing = std.testing;

fn expectParse(expected: Command, line: []const u8) !void {
    const actual = parse(line) catch |err| {
        std.debug.print("\"{s}\": {t}\n", .{ line, err });
        return error.TestUnexpectedError;
    };
    errdefer std.debug.print("\"{s}\"\n", .{line});
    try testing.expectEqualDeep(expected, actual);
}

test "set bg= in every spelling Vim accepts" {
    try expectParse(.{ .set = .{ .bg = .dark } }, "set bg=dark");
    try expectParse(.{ .set = .{ .bg = .light } }, "se bg=light");
    try expectParse(.{ .set = .{ .bg = .system } }, "set background=system");
    try expectParse(.{ .set = .{ .bg = .dark } }, "  set   bg=dark ");
}

test "the other options" {
    try expectParse(.{ .set = .{ .remote_images = false } }, "set remoteimages=off");
    try expectParse(.{ .set = .{ .remote_images = true } }, "set remoteimages=on");
    try expectParse(.{ .set = .{ .wrap = true } }, "set wrap");
    try expectParse(.{ .set = .{ .wrap = false } }, "set nowrap");
    try expectParse(.{ .set = .{ .wrap = null } }, "set wrap!");
    try expectParse(.{ .set = .{ .wrap = null } }, "set invwrap");
    try expectParse(.{ .set = .{ .zoom = 1.25 } }, "set zoom=1.25");
    try expectParse(.{ .set = .{ .zoom = 3 } }, "set zoom=3");
}

test "e reloads without a path and opens one with it" {
    for ([_][]const u8{ "e", "edit", "e!", "edit!", "  e  ", "reload" }) |line| try expectParse(.reload, line);
    try expectParse(.{ .edit = "README.md" }, "e README.md");
    try expectParse(.{ .edit = "docs/my notes.md" }, "e!  docs/my notes.md "); // The rest of the line, inner spaces kept.
    try testing.expectError(error.TrailingCharacters, parse("reload x"));
}

test "tabs, windows and buffers" {
    try expectParse(.{ .tab_new = null }, "tabnew");
    try expectParse(.{ .tab_new = "a.md" }, "tabe a.md");
    try expectParse(.{ .tab_new = "a.md" }, "tabedit a.md");
    try expectParse(.{ .window_new = null }, "win");
    try expectParse(.{ .window_new = "../b.md" }, "win ../b.md");
    try expectParse(.{ .buffer = .{ .number = 3 } }, "b 3");
    try expectParse(.{ .buffer = .{ .name = "read" } }, "buffer read");
    try expectParse(.{ .buffer = .{ .name = "2a" } }, "b 2a");
    for ([_][]const u8{ "bn", "bnext", "bn!" }) |line| try expectParse(.buffer_next, line);
    for ([_][]const u8{ "bp", "bN", "bprevious", "bNext" }) |line| try expectParse(.buffer_previous, line);
    for ([_][]const u8{ "ls", "buffers", "files" }) |line| try expectParse(.list_buffers, line);
    try expectParse(.list_marks, "marks");
    try testing.expectError(error.TrailingCharacters, parse("marks a"));
    for ([_][]const u8{ "q", "quit", "q!", "close" }) |line| try expectParse(.quit, line);
    for ([_][]const u8{ "qa", "qall", "quitall", "qa!" }) |line| try expectParse(.quit_all, line);
}

test "bd deletes the current buffer or one named by number or name" {
    for ([_][]const u8{ "bd", "bd!", "bdelete", "bdelete!" }) |line| try expectParse(.{ .bdelete = null }, line);
    try expectParse(.{ .bdelete = .{ .number = 3 } }, "bd 3");
    try expectParse(.{ .bdelete = .{ .name = "read" } }, "bdelete read");
    try testing.expectError(error.InvalidValue, parse("bd 0"));
    try testing.expectError(error.InvalidValue, parse("bdelete 99999999999"));
}

test "an empty line does nothing" {
    try expectParse(.none, "");
    try expectParse(.none, "   ");
}

test "every malformed line names what's wrong" {
    try testing.expectError(error.UnknownCommand, parse("sett bg=dark"));
    try testing.expectError(error.UnknownCommand, parse("ed"));
    try testing.expectError(error.UnknownCommand, parse("e!!"));
    try testing.expectError(error.UnknownCommand, parse("set! bg=dark"));
    try testing.expectError(error.UnknownCommand, parse("ls!"));
    try testing.expectError(error.UnknownOption, parse("set"));
    try testing.expectError(error.UnknownOption, parse("set spell"));
    try testing.expectError(error.UnknownOption, parse("set =dark"));
    try testing.expectError(error.UnknownOption, parse("set bg = dark")); // Vim: "E518: Unknown option: bg".
    try testing.expectError(error.InvalidValue, parse("set bg"));
    try testing.expectError(error.InvalidValue, parse("set bg="));
    try testing.expectError(error.InvalidValue, parse("set bg=sepia"));
    try testing.expectError(error.InvalidValue, parse("set wrap=on"));
    try testing.expectError(error.InvalidValue, parse("set remoteimages"));
    try testing.expectError(error.InvalidValue, parse("set zoom=9"));
    try testing.expectError(error.InvalidValue, parse("set zoom=nan"));
    try testing.expectError(error.InvalidValue, parse("set zoom=inf"));
    try testing.expectError(error.InvalidValue, parse("set zoom=big"));
    try testing.expectError(error.InvalidValue, parse("b 0"));
    try testing.expectError(error.InvalidValue, parse("b 99999999999"));
    try testing.expectError(error.ArgumentRequired, parse("b"));
    try testing.expectError(error.TrailingCharacters, parse("ls x"));
    try testing.expectError(error.TrailingCharacters, parse("q file.md"));
}

test "arbitrary bytes never crash the parser" {
    var prng: std.Random.DefaultPrng = .init(0x6d6472);
    const random = prng.random();
    const alphabet = "setbgwrapzom=0.9qlnbx!e/ \x00\xff";
    var line: [limits.command_line_bytes_max]u8 = undefined;
    for (0..50_000) |_| {
        const len = random.uintAtMost(usize, 24);
        for (line[0..len]) |*byte| byte.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        _ = parse(line[0..len]) catch {};
    }
}
