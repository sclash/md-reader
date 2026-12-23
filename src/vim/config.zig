//! The config file (`$XDG_CONFIG_HOME/mdr/config`, DESIGN §9, ADR-089): `set` lines with the
//! same syntax as the command line, and normal-mode key maps (`map`/`unmap`). Pure, fixed-size,
//! no allocator: the app reads the bytes and logs the returned diagnostics; any byte string
//! yields a `Config` and a bounded list of problems, never a crash.
const std = @import("std");
const limits = @import("limits");
const style = @import("style");
const keymap_mod = @import("keymap.zig");
const cmdline = @import("cmdline.zig");

const Key = keymap_mod.Key;
const assert = std.debug.assert;

pub const Config = struct {
    /// `set bg=dark|light|system` (last wins). The CLI `--theme` flag wins over this.
    theme_mode: ?style.theme.Mode = null,
    /// `set zoom=` (last wins): the initial zoom of every window opened after startup.
    zoom: ?f32 = null,
    /// `set remoteimages=on|off` (last wins): the image fetcher's initial state.
    remote_images: ?bool = null,
    /// `set wrap` / `nowrap` / `wrap!`: the initial state of every window's code-block soft wrap
    /// (`FrameState.wrap_code`, default false).
    wrap: bool = false,
    /// `map`/`unmap` overrides for normal-mode keys.
    keymap: keymap_mod.Keymap = .{},
};

pub const Problem = enum {
    /// The line is a valid ex command, but config only takes `set`, `map` and `unmap`.
    unsupported_command,
    unknown_command,
    unknown_option,
    invalid_value,
    trailing_characters,
    argument_required,
    /// The trimmed line is over `limits.config_line_bytes_max`.
    line_too_long,
    /// Malformed `<...>` notation, invalid UTF-8 or a raw control character.
    invalid_key,
    /// More keys in the lhs/rhs than `keymap_lhs_keys_max` / `keymap_rhs_keys_max`.
    too_many_keys,
    /// A mapping's lhs starts with a plain count digit (counts are not mapped).
    map_starts_with_digit,
    /// A mapping's lhs is a prefix of another's (or the reverse): not prefix-free.
    map_prefix_conflict,
    /// `unmap` of an lhs that wasn't mapped.
    map_not_found,
    /// `limits.keymap_entries_max` mappings are already defined.
    map_full,

    pub fn message(problem: Problem) []const u8 {
        return switch (problem) {
            .unsupported_command => "only `set` and `map`/`unmap` lines are allowed",
            .unknown_command => "unknown command",
            .unknown_option => "unknown option",
            .invalid_value => "invalid value",
            .trailing_characters => "trailing characters",
            .argument_required => "argument required",
            .line_too_long => "line is too long",
            .invalid_key => "invalid key notation",
            .too_many_keys => "too many keys in a mapping",
            .map_starts_with_digit => "a mapping can't start with a count digit",
            .map_prefix_conflict => "a mapping prefix is already mapped",
            .map_not_found => "no such mapping",
            .map_full => "too many mappings",
        };
    }
};

pub const Diagnostic = struct {
    /// 1-based line in the file.
    line: u32,
    problem: Problem,
};

/// Diagnostics kept for the caller to log; past this the count still says how many were lost.
pub const diagnostics_max = 8;

pub const Diagnostics = struct {
    items: [diagnostics_max]Diagnostic = undefined,
    len: u32 = 0,
    /// Every problem reported, including those past `diagnostics_max`.
    total: u32 = 0,

    pub fn slice(diags: *const Diagnostics) []const Diagnostic {
        return diags.items[0..diags.len];
    }

    pub fn dropped(diags: *const Diagnostics) u32 {
        assert(diags.total >= diags.len);
        return diags.total - diags.len;
    }

    fn add(diags: *Diagnostics, line: u32, problem: Problem) void {
        if (diags.len < diagnostics_max) {
            diags.items[diags.len] = .{ .line = line, .problem = problem };
            diags.len += 1;
        }
        diags.total += 1;
    }
};

/// Parses `text` (at most `limits.config_bytes_max` bytes) into empty `config`, in order: later
/// `set` lines win, a mapping with an existing lhs replaces it, `unmap` removes one. Blank lines
/// and lines whose first non-blank byte is `"` or `#` are comments; an optional leading `:` is
/// accepted as on the command line. A bad line is skipped and reported; the rest still apply.
pub fn parse(text: []const u8, config: *Config) Diagnostics {
    assert(text.len <= limits.config_bytes_max);
    var diags: Diagnostics = .{};
    var line_start: usize = 0;
    var line_number: u32 = 0;
    while (line_start < text.len) {
        const end = std.mem.indexOfScalarPos(u8, text, line_start, '\n') orelse text.len;
        line_number += 1;
        parseLine(text[line_start..end], line_number, config, &diags);
        if (end == text.len) break;
        line_start = end + 1;
    }
    return diags;
}

fn parseLine(raw: []const u8, line: u32, config: *Config, diags: *Diagnostics) void {
    var text = std.mem.trim(u8, raw, " \t\r");
    if (text.len == 0) return;
    if (text[0] == '"' or text[0] == '#') return;
    if (text[0] == ':') {
        text = std.mem.trim(u8, text[1..], " \t");
        if (text.len == 0) return;
    }
    // The legacy Vim-line format predates `limits.config_line_bytes_max`'s widening:
    // `vim.cmdline.parse` and the keymap parsers take at most `limits.command_line_bytes_max`.
    if (text.len > limits.command_line_bytes_max) {
        diags.add(line, .line_too_long);
        return;
    }
    const verb_end = std.mem.indexOfAny(u8, text, " \t") orelse text.len;
    const verb = text[0..verb_end];
    const rest = std.mem.trim(u8, text[verb_end..], " \t");
    if (isVerb(verb, &.{ "map", "nmap", "noremap", "nnoremap" })) {
        parseMap(rest, line, config, diags);
        return;
    }
    if (isVerb(verb, &.{ "unmap", "nunmap" })) {
        parseUnmap(rest, line, config, diags);
        return;
    }
    // Everything else is a command-line `set` line (`set`/`se` and its argument), tabs as spaces.
    var normalized: [limits.command_line_bytes_max]u8 = undefined;
    for (text, 0..) |byte, index| normalized[index] = if (byte == '\t') ' ' else byte;
    const command = cmdline.parse(normalized[0..text.len]) catch |err| {
        diags.add(line, switch (err) {
            error.UnknownCommand => .unknown_command,
            error.UnknownOption => .unknown_option,
            error.InvalidValue => .invalid_value,
            error.TrailingCharacters => .trailing_characters,
            error.ArgumentRequired => .argument_required,
        });
        return;
    };
    switch (command) {
        .none => {},
        .set => |option| applyOption(config, option),
        else => diags.add(line, .unsupported_command),
    }
}

fn applyOption(config: *Config, option: cmdline.Option) void {
    switch (option) {
        .bg => |mode| config.theme_mode = mode,
        .remote_images => |on| config.remote_images = on,
        .wrap => |wrap| config.wrap = wrap orelse !config.wrap,
        .zoom => |zoom| config.zoom = zoom,
    }
}

fn parseMap(rest: []const u8, line: u32, config: *Config, diags: *Diagnostics) void {
    assert(rest.len <= limits.config_line_bytes_max);
    const lhs_end = std.mem.indexOfAny(u8, rest, " \t") orelse {
        diags.add(line, .argument_required);
        return;
    };
    const lhs_text = rest[0..lhs_end];
    const rhs_text = std.mem.trim(u8, rest[lhs_end..], " \t");
    if (rhs_text.len == 0) {
        diags.add(line, .argument_required);
        return;
    }
    var lhs_buffer: [limits.keymap_lhs_keys_max]Key = undefined;
    const lhs = keymap_mod.parseKeys(lhs_text, &lhs_buffer) catch |err| {
        diags.add(line, problemOfKey(err));
        return;
    };
    if (lhs.len == 0) {
        diags.add(line, .argument_required);
        return;
    }
    if (keymap_mod.isPlainDigit(lhs[0])) {
        diags.add(line, .map_starts_with_digit);
        return;
    }
    var rhs_buffer: [limits.keymap_rhs_keys_max]Key = undefined;
    const rhs: []const Key = if (std.ascii.eqlIgnoreCase(rhs_text, "<Nop>"))
        &.{}
    else blk: {
        const keys = keymap_mod.parseKeys(rhs_text, &rhs_buffer) catch |err| {
            diags.add(line, problemOfKey(err));
            return;
        };
        if (keys.len == 0) {
            diags.add(line, .argument_required);
            return;
        }
        break :blk keys;
    };
    config.keymap.add(lhs, rhs) catch |err| {
        diags.add(line, switch (err) {
            error.Full => .map_full,
            error.PrefixConflict => .map_prefix_conflict,
            error.InvalidLhs => .map_starts_with_digit,
        });
    };
}

fn parseUnmap(rest: []const u8, line: u32, config: *Config, diags: *Diagnostics) void {
    const lhs_end = std.mem.indexOfAny(u8, rest, " \t") orelse rest.len;
    if (lhs_end == 0) {
        diags.add(line, .argument_required);
        return;
    }
    if (std.mem.trim(u8, rest[lhs_end..], " \t").len > 0) {
        diags.add(line, .trailing_characters);
        return;
    }
    var lhs_buffer: [limits.keymap_lhs_keys_max]Key = undefined;
    const lhs = keymap_mod.parseKeys(rest[0..lhs_end], &lhs_buffer) catch |err| {
        diags.add(line, problemOfKey(err));
        return;
    };
    if (!config.keymap.remove(lhs)) diags.add(line, .map_not_found);
}

fn problemOfKey(err: keymap_mod.ParseKeyError) Problem {
    return switch (err) {
        error.InvalidKey => .invalid_key,
        error.TooManyKeys => .too_many_keys,
    };
}

fn isVerb(verb: []const u8, names: []const []const u8) bool {
    for (names) |name| if (std.mem.eql(u8, verb, name)) return true;
    return false;
}

const testing = std.testing;

fn expectConfig(text: []const u8) Config {
    var config: Config = .{};
    const diags = parse(text, &config);
    if (diags.total != 0) {
        for (diags.slice()) |diag| std.debug.print("{d}: {t}\n", .{ diag.line, diag.problem });
        std.debug.print("unexpected config diagnostics\n", .{});
        @panic("config test diagnostic");
    }
    return config;
}

fn expectProblem(text: []const u8, expected: Problem) !void {
    var config: Config = .{};
    const diags = parse(text, &config);
    try testing.expect(diags.total >= 1);
    try testing.expectEqual(expected, diags.slice()[0].problem);
}

fn expectKeys(expected: []const Key, actual: []const Key) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |e, a| try testing.expect(e.eql(a));
}

test "config: set lines, comments, leading colon, later lines win" {
    var config: Config = .{};
    const diags = parse(
        \\" a Vim comment
        \\# a hash comment
        \\
        \\set bg=dark
        \\se zoom=1.25
        \\:set remoteimages=off
        \\  set background=light  
        \\:set zoom=2
        \\set zoom=1.5
    , &config);
    try testing.expectEqual(@as(u32, 0), diags.total);
    try testing.expectEqual(style.theme.Mode.light, config.theme_mode.?);
    try testing.expectEqual(@as(f32, 1.5), config.zoom.?);
    try testing.expectEqual(false, config.remote_images.?);
    try testing.expectEqual(false, config.wrap);
}

test "config: wrap is recorded with toggles" {
    try testing.expectEqual(true, expectConfig("set wrap").wrap);
    try testing.expectEqual(false, expectConfig("set wrap\nset nowrap").wrap);
    try testing.expectEqual(true, expectConfig("set wrap!").wrap);
    try testing.expectEqual(false, expectConfig("set wrap!\nset wrap!").wrap);
    try testing.expectEqual(true, expectConfig("set invwrap").wrap);
    try testing.expectEqual(false, expectConfig("set wrap\nset invwrap").wrap);
}

test "config: map lines parse Vim notation and <Nop>" {
    const config = expectConfig(
        \\" <Space>t is remapped
        \\map J 5j
        \\nmap <C-d> <C-f>
        \\noremap gg G
        \\:nnoremap <Space>t <Nop>
        \\map <lt> <leader>x
    );
    try testing.expectEqual(@as(u32, 5), config.keymap.len);

    var one: [1]Key = .{.{ .char = 'J' }};
    const j_map = config.keymap.findExact(&one).?;
    try expectKeys(&.{ .{ .char = '5' }, .{ .char = 'j' } }, j_map.rhsKeys());

    var ctrl_d: [1]Key = .{.{ .char = 'd', .ctrl = true }};
    try expectKeys(&.{.{ .char = 'f', .ctrl = true }}, config.keymap.findExact(&ctrl_d).?.rhsKeys());

    var gg: [2]Key = .{ .{ .char = 'g' }, .{ .char = 'g' } };
    try expectKeys(&.{.{ .char = 'G' }}, config.keymap.findExact(&gg).?.rhsKeys());

    var space_t: [2]Key = .{ .{ .char = ' ' }, .{ .char = 't' } };
    try testing.expectEqual(@as(usize, 0), config.keymap.findExact(&space_t).?.rhsKeys().len);

    var lt: [1]Key = .{.{ .char = '<' }};
    try expectKeys(&.{ .{ .char = ' ' }, .{ .char = 'x' } }, config.keymap.findExact(&lt).?.rhsKeys());
}

test "config: redefining and unmapping" {
    var config: Config = .{};
    const diags = parse(
        \\map x j
        \\map x k
        \\map y <Nop>
        \\unmap y
        \\unmap nope
    , &config);
    try testing.expectEqual(@as(u32, 1), diags.total);
    try testing.expectEqual(Problem.map_not_found, diags.slice()[0].problem);
    try testing.expectEqual(@as(u32, 5), diags.slice()[0].line);
    try testing.expectEqual(@as(u32, 1), config.keymap.len);
    var x_key: [1]Key = .{.{ .char = 'x' }};
    try expectKeys(&.{.{ .char = 'k' }}, config.keymap.findExact(&x_key).?.rhsKeys());
}

test "config: bad lines are reported by line and skipped, good ones still apply" {
    var config: Config = .{};
    const diags = parse(
        \\edit file.md
        \\set spell
        \\set bg=sepia
        \\set wrap=on
        \\b
        \\map
        \\map <Bad> j
        \\map 1 j
        \\map gg G
        \\map g x
        \\unmap x
        \\set bg=dark
    , &config);
    try testing.expectEqual(@as(u32, 10), diags.total);
    try testing.expectEqual(@as(usize, 8), diags.slice().len);
    try testing.expectEqual(Problem.unsupported_command, diags.slice()[0].problem);
    try testing.expectEqual(@as(u32, 1), diags.slice()[0].line);
    try testing.expectEqual(Problem.unknown_option, diags.slice()[1].problem);
    try testing.expectEqual(Problem.invalid_value, diags.slice()[2].problem);
    try testing.expectEqual(Problem.invalid_value, diags.slice()[3].problem);
    try testing.expectEqual(Problem.argument_required, diags.slice()[4].problem);
    try testing.expectEqual(Problem.argument_required, diags.slice()[5].problem);
    try testing.expectEqual(Problem.invalid_key, diags.slice()[6].problem);
    try testing.expectEqual(Problem.map_starts_with_digit, diags.slice()[7].problem);
    try testing.expectEqual(@as(u32, 2), diags.dropped());
    // `map gg G` applied; `map g x` conflicts with it; `unmap x` has nothing to remove.
    try testing.expectEqual(@as(u32, 1), config.keymap.len);
    try testing.expectEqual(style.theme.Mode.dark, config.theme_mode.?);
}

test "config: a line over the command-line bound is reported, not parsed" {
    var text: [limits.config_line_bytes_max + 12]u8 = undefined;
    @memcpy(text[0..7], "set bg=");
    @memset(text[7..], 'd');
    var config: Config = .{};
    const diags = parse(text[0..], &config);
    try testing.expectEqual(@as(u32, 1), diags.total);
    try testing.expectEqual(Problem.line_too_long, diags.slice()[0].problem);
}

test "config: too many lhs/rhs keys, prefix conflicts, and the mapping limit" {
    try expectProblem("map abcde j", .too_many_keys);
    try expectProblem("map x abcdefghijklmnopqrstuvwxyzabcdefg", .too_many_keys);
    try expectProblem("map x y\nmap xy z", .map_prefix_conflict);
    try expectProblem("map xy z\nmap x y", .map_prefix_conflict);
    try expectProblem("map x", .argument_required);
    try expectProblem("unmap x y", .trailing_characters);

    var text: [4096]u8 = undefined;
    var len: usize = 0;
    for (0..limits.keymap_entries_max + 1) |index| {
        const first: u8 = 'a' + @as(u8, @intCast(index / 26));
        const second: u8 = 'a' + @as(u8, @intCast(index % 26));
        const line = try std.fmt.bufPrint(text[len..], "map {c}{c} j\n", .{ first, second });
        len += line.len;
    }
    var config: Config = .{};
    const diags = parse(text[0..len], &config);
    try testing.expectEqual(@as(u32, 1), diags.total);
    try testing.expectEqual(Problem.map_full, diags.slice()[0].problem);
    try testing.expectEqual(@as(u32, limits.keymap_entries_max + 1), diags.slice()[0].line);
    try testing.expectEqual(@as(u32, limits.keymap_entries_max), config.keymap.len);
}

test "config: diagnostics past the cap are counted, not stored" {
    var text: [4096]u8 = undefined;
    var len: usize = 0;
    for (0..diagnostics_max + 3) |_| {
        @memcpy(text[len..][0..9], "set bogus");
        text[len + 9] = '\n';
        len += 10;
    }
    var config: Config = .{};
    const diags = parse(text[0..len], &config);
    try testing.expectEqual(@as(u32, diagnostics_max + 3), diags.total);
    try testing.expectEqual(@as(usize, diagnostics_max), diags.slice().len);
    try testing.expectEqual(@as(u32, 3), diags.dropped());
}

test "config: arbitrary bytes never crash the parser" {
    var prng: std.Random.DefaultPrng = .init(0x636667);
    const random = prng.random();
    const alphabet = "mapunset bg=darklightzoom10.<>C-xEscSpace\n\r#\" :é\x00\xff";
    var text: [512]u8 = undefined;
    var config: Config = undefined;
    for (0..20_000) |_| {
        const len = random.uintAtMost(usize, text.len);
        for (text[0..len]) |*byte| byte.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        config = .{};
        _ = parse(text[0..len], &config);
        if (config.zoom) |zoom| try testing.expect(zoom >= limits.zoom_min and zoom <= limits.zoom_max);
        try testing.expect(config.keymap.len <= limits.keymap_entries_max);
    }
}
