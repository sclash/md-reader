//! The config file (`$XDG_CONFIG_HOME/mdr/config.toml`, DESIGN §9, ADR-095): a bounded
//! TOML subset (`toml.zig`) parsed into a typed, fixed-size `Config`. Pure, no allocator: the
//! app reads the bytes and logs the returned diagnostics; any byte string yields a `Config`
//! and a bounded list of problems, never a crash.
const std = @import("std");
const assert = std.debug.assert;
const limits = @import("limits");
const style = @import("style");
const keymap_mod = @import("keymap.zig");
const toml = @import("toml.zig");

const Key = keymap_mod.Key;
const theme = style.theme;
const testing = std.testing;

pub const Problem = enum {
    syntax,
    line_too_long,
    unknown_table,
    unknown_key,
    invalid_value,
    duplicate_key,
    invalid_theme_name,
    too_many_themes,
    too_many_overrides,
    unknown_theme,
    invalid_color,
    invalid_key,
    too_many_keys,
    map_starts_with_digit,
    map_prefix_conflict,
    map_full,

    pub fn message(problem: Problem) []const u8 {
        return switch (problem) {
            .syntax => "malformed TOML line",
            .line_too_long => "line is too long",
            .unknown_table => "unknown table",
            .unknown_key => "unknown key",
            .invalid_value => "invalid value",
            .duplicate_key => "duplicate key",
            .invalid_theme_name => "invalid theme name",
            .too_many_themes => "too many themes",
            .too_many_overrides => "too many theme token overrides",
            .unknown_theme => "unknown theme",
            .invalid_color => "invalid colour (expected #rrggbb or #rrggbbaa)",
            .invalid_key => "invalid key notation",
            .too_many_keys => "too many keys in a mapping",
            .map_starts_with_digit => "a mapping can't start with a count digit",
            .map_prefix_conflict => "a mapping prefix is already mapped",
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

/// An ordered font-family stack from `[fonts]`, NUL-terminated per entry for fontconfig.
pub const FontList = struct {
    bytes: [limits.font_families_max][limits.font_family_bytes_max + 1]u8 = undefined,
    lens: [limits.font_families_max]u8 = @splat(0),
    len: u8 = 0,

    pub fn slice(list: *const FontList, index: usize) [:0]const u8 {
        assert(index < @as(usize, list.len));
        const len: usize = list.lens[index];
        assert(len <= @as(usize, limits.font_family_bytes_max));
        assert(list.bytes[index][len] == 0);
        return list.bytes[index][0..len :0];
    }

    pub fn fillSlices(list: *const FontList, out: *[limits.font_families_max][:0]const u8) []const [:0]const u8 {
        assert(@as(u32, list.len) <= limits.font_families_max);
        const count: usize = list.len;
        for (0..count) |index| out[index] = list.slice(index);
        return out[0..count];
    }
};

pub const FontsConfig = struct {
    body: FontList = .{},
    mono: FontList = .{},
    emoji: FontList = .{},
    math: FontList = .{},
};

pub const LayoutConfig = struct {
    max_width_px: u32 = style.metrics.page.width_px_max,
    padding_px: u32 = style.metrics.page.padding_px,
    padding_narrow_px: u32 = style.metrics.page.padding_narrow_px,
    narrow_max_width_px: u32 = style.metrics.page.narrow_width_px_max,
    min_width_px: u32 = style.metrics.page.min_width_px,
};

pub const ThemeChoice = union(enum) {
    system,
    light,
    dark,
    custom: u8,
};

pub const Variant = struct {
    overrides: [limits.config_theme_overrides_max]theme.Override = undefined,
    len: u16 = 0,

    pub fn slice(variant: *const Variant) []const theme.Override {
        return variant.overrides[0..variant.len];
    }
};

pub const Theme = struct {
    name_len: u8 = 0,
    name: [limits.config_theme_name_bytes_max]u8 = undefined,
    light: Variant = .{},
    dark: Variant = .{},
    has_light: bool = false,
    has_dark: bool = false,

    pub fn nameSlice(theme_value: *const Theme) []const u8 {
        return theme_value.name[0..theme_value.name_len];
    }
};

pub const Config = struct {
    theme_choice: ThemeChoice = .system,
    zoom: f32 = 1,
    remote_images: bool = true,
    wrap: bool = false,
    markdown_only: bool = true,
    keymap: keymap_mod.Keymap = .{},
    layout: LayoutConfig = .{},
    fonts: FontsConfig = .{},
    themes: [limits.config_themes_max]Theme = undefined,
    themes_len: u8 = 0,

    pub fn themePalettes(config: *const Config) theme.PalettePair {
        switch (config.theme_choice) {
            .system, .light, .dark => return .{
                .light = theme.palette(.light),
                .dark = theme.palette(.dark),
            },
            .custom => |index| {
                assert(@as(u32, index) < limits.config_themes_max);
                assert(index < config.themes_len);
                const chosen = &config.themes[index];
                return .{
                    .light = theme.paletteWith(.light, if (chosen.has_light) chosen.light.slice() else chosen.dark.slice()),
                    .dark = theme.paletteWith(.dark, if (chosen.has_dark) chosen.dark.slice() else chosen.light.slice()),
                };
            },
        }
    }
};

/// Parses `text` (at most `limits.config_bytes_max` bytes) into `config`, resetting the
/// logical defaults first. A bad entry is skipped and reported; valid entries still apply.
pub fn parse(text: []const u8, config: *Config) Diagnostics {
    assert(text.len <= limits.config_bytes_max);
    config.theme_choice = .system;
    config.zoom = 1;
    config.remote_images = true;
    config.wrap = false;
    config.markdown_only = true;
    config.keymap = .{};
    config.layout = .{};
    config.fonts = .{};
    config.themes_len = 0;

    var state: ParseState = .{ .config = config };
    var line_start: usize = 0;
    var line_number: u32 = 0;
    var logical: [limits.config_statement_bytes_max]u8 = undefined;
    while (line_start < text.len) {
        const line_end = std.mem.indexOfScalarPos(u8, text, line_start, '\n') orelse text.len;
        line_number += 1;
        const raw_line = text[line_start..line_end];
        line_start = if (line_end == text.len) text.len else line_end + 1;
        if (raw_line.len > @as(usize, limits.config_line_bytes_max)) {
            state.diags.add(line_number, .line_too_long);
            continue;
        }
        const statement = toml.statement(raw_line);
        if (statement.len == 0) continue;
        if (!toml.arrayUnclosed(statement)) {
            parseStatement(statement, line_number, &state);
            continue;
        }
        // A multiline array: join its continuation lines (comments/blank lines skipped) until
        // the closing `]` appears, then parse the single logical statement with the opening
        // line for diagnostics.
        const start_line = line_number;
        var logical_len = statement.len;
        @memcpy(logical[0..logical_len], statement);
        while (line_start < text.len and toml.arrayUnclosed(logical[0..logical_len])) {
            const next_end = std.mem.indexOfScalarPos(u8, text, line_start, '\n') orelse text.len;
            line_number += 1;
            const cont_raw = text[line_start..next_end];
            line_start = if (next_end == text.len) text.len else next_end + 1;
            if (cont_raw.len > @as(usize, limits.config_line_bytes_max)) {
                state.diags.add(line_number, .line_too_long);
                continue;
            }
            const cont = toml.statement(cont_raw);
            if (cont.len == 0) continue;
            if (logical_len + 1 + cont.len > logical.len) {
                state.diags.add(start_line, .syntax);
                logical_len = statement.len; // Re-parse the opening line as malformed.
                break;
            }
            logical[logical_len] = ' ';
            logical_len += 1;
            @memcpy(logical[logical_len..][0..cont.len], cont);
            logical_len += cont.len;
        }
        parseStatement(logical[0..logical_len], start_line, &state);
    }
    finish(&state);
    return state.diags;
}

// --- parser internals ----------------------------------------------------------------------

const ThemeTable = struct {
    theme_index: u8,
    scheme: theme.Scheme,
    section: theme.Section,
};

const Table = union(enum) {
    root,
    layout,
    fonts,
    keymap,
    unknown,
    theme_variant: ThemeTable,
};

const root_theme: u8 = 1 << 0;
const root_zoom: u8 = 1 << 1;
const root_remote_images: u8 = 1 << 2;
const root_wrap: u8 = 1 << 3;
const root_markdown_only: u8 = 1 << 4;

const ParseState = struct {
    config: *Config,
    diags: Diagnostics = .{},
    table: Table = .root,
    seen_root: u8 = 0,
    seen_layout: u8 = 0,
    seen_fonts: u8 = 0,
    theme_key_seen: bool = false,
    theme_name: [limits.config_theme_name_bytes_max]u8 = undefined,
    theme_name_len: u8 = 0,
    theme_name_overflow: bool = false,
    theme_line: u32 = 0,
    layout_max_line: u32 = 0,
    layout_min_line: u32 = 0,
    key_scratch: [limits.config_line_bytes_max]u8 = undefined,
    value_scratch: [limits.config_statement_bytes_max]u8 = undefined,
};

fn parseStatement(statement: []const u8, line: u32, state: *ParseState) void {
    if (statement.len == 0) return;
    if (statement[0] == '[') {
        parseHeader(statement, line, state);
        return;
    }
    switch (state.table) {
        .unknown => return,
        else => {},
    }
    const pair = toml.splitPair(statement) orelse {
        state.diags.add(line, .syntax);
        return;
    };
    switch (state.table) {
        .root => parseRootPair(pair, line, state),
        .layout => parseLayoutPair(pair, line, state),
        .fonts => parseFontsPair(pair, line, state),
        .keymap => parseKeymapPair(pair, line, state),
        .theme_variant => |variant_table| parseThemePair(pair, variant_table, line, state),
        .unknown => unreachable, // Returned above.
    }
}

fn parseHeader(statement: []const u8, line: u32, state: *ParseState) void {
    var segments: [limits.config_table_segments_max][]const u8 = undefined;
    const count = toml.headerPath(statement, &state.key_scratch, &segments) catch {
        state.diags.add(line, .syntax);
        return;
    };
    assert(count >= 1 and count <= limits.config_table_segments_max);
    if (count == 1) {
        if (std.mem.eql(u8, segments[0], "layout")) {
            state.table = .layout;
        } else if (std.mem.eql(u8, segments[0], "fonts")) {
            state.table = .fonts;
        } else if (std.mem.eql(u8, segments[0], "keymap")) {
            state.table = .keymap;
        } else {
            enterUnknown(line, state);
        }
        return;
    }
    if (std.mem.eql(u8, segments[0], "themes")) {
        if (count == 3) {
            if (schemeOf(segments[2])) |scheme| {
                enterThemeVariant(segments[1], scheme, .root, line, state);
                return;
            }
        } else if (count == 4) {
            if (schemeOf(segments[2])) |scheme| {
                if (sectionOf(segments[3])) |section| {
                    enterThemeVariant(segments[1], scheme, section, line, state);
                    return;
                }
            }
        }
    }
    enterUnknown(line, state);
}

fn enterUnknown(line: u32, state: *ParseState) void {
    state.table = .unknown;
    state.diags.add(line, .unknown_table);
}

fn schemeOf(name: []const u8) ?theme.Scheme {
    if (std.mem.eql(u8, name, "light")) return .light;
    if (std.mem.eql(u8, name, "dark")) return .dark;
    return null;
}

fn sectionOf(name: []const u8) ?theme.Section {
    if (std.mem.eql(u8, name, "syntax")) return .syntax;
    if (std.mem.eql(u8, name, "diagram")) return .diagram;
    return null;
}

fn validThemeName(name: []const u8) bool {
    if (name.len == 0 or name.len > @as(usize, limits.config_theme_name_bytes_max)) return false;
    if (std.mem.eql(u8, name, "system") or std.mem.eql(u8, name, "light") or std.mem.eql(u8, name, "dark")) return false;
    for (name) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
            (c >= '0' and c <= '9') or c == '_' or c == '-';
        if (!ok) return false;
    }
    return true;
}

fn enterThemeVariant(raw_name: []const u8, scheme: theme.Scheme, section: theme.Section, line: u32, state: *ParseState) void {
    assert(raw_name.len <= limits.config_line_bytes_max);
    if (!validThemeName(raw_name)) {
        state.table = .unknown;
        state.diags.add(line, .invalid_theme_name);
        return;
    }
    const config = state.config;
    var index: usize = 0;
    while (index < @as(usize, config.themes_len)) : (index += 1) {
        if (std.mem.eql(u8, config.themes[index].nameSlice(), raw_name)) break;
    }
    if (index == config.themes_len) {
        if (@as(u32, config.themes_len) >= limits.config_themes_max) {
            state.table = .unknown;
            state.diags.add(line, .too_many_themes);
            return;
        }
        config.themes[index] = .{};
        if (raw_name.len > 0) @memcpy(config.themes[index].name[0..raw_name.len], raw_name);
        config.themes[index].name_len = @intCast(raw_name.len);
        config.themes_len += 1;
    }
    assert(index < config.themes_len);
    switch (scheme) {
        .light => config.themes[index].has_light = true,
        .dark => config.themes[index].has_dark = true,
    }
    state.table = .{ .theme_variant = .{
        .theme_index = @intCast(index),
        .scheme = scheme,
        .section = section,
    } };
}

fn decodeKey(raw: []const u8, state: *ParseState, line: u32) ?[]const u8 {
    return toml.key(raw, &state.key_scratch) catch {
        state.diags.add(line, .syntax);
        return null;
    };
}

fn scalarOf(raw: []const u8, state: *ParseState, line: u32) ?toml.Scalar {
    return toml.scalar(raw, &state.value_scratch) catch {
        state.diags.add(line, .syntax);
        return null;
    };
}

fn markRootSeen(state: *ParseState, bit: u8, line: u32) void {
    if ((state.seen_root & bit) != 0) state.diags.add(line, .duplicate_key);
    state.seen_root |= bit;
}

fn parseRootPair(pair: toml.Pair, line: u32, state: *ParseState) void {
    const key = decodeKey(pair.key, state, line) orelse return;
    const config = state.config;
    if (std.mem.eql(u8, key, "theme")) {
        markRootSeen(state, root_theme, line);
        const value = scalarOf(pair.value, state, line) orelse return;
        switch (value) {
            .string => |name| {
                state.theme_key_seen = true;
                state.theme_line = line;
                if (name.len > @as(usize, limits.config_theme_name_bytes_max)) {
                    state.theme_name_overflow = true;
                    state.theme_name_len = 0;
                } else {
                    state.theme_name_overflow = false;
                    state.theme_name_len = @intCast(name.len);
                    if (name.len > 0) @memcpy(state.theme_name[0..name.len], name);
                }
            },
            else => state.diags.add(line, .invalid_value),
        }
        return;
    }
    if (std.mem.eql(u8, key, "zoom")) {
        markRootSeen(state, root_zoom, line);
        const value = scalarOf(pair.value, state, line) orelse return;
        const number: f64 = switch (value) {
            .integer => |n| @floatFromInt(n),
            .float => |f| f,
            else => {
                state.diags.add(line, .invalid_value);
                return;
            },
        };
        if (!std.math.isFinite(number) or number < @as(f64, limits.zoom_min) or number > @as(f64, limits.zoom_max)) {
            state.diags.add(line, .invalid_value);
            return;
        }
        config.zoom = @floatCast(number);
        return;
    }
    if (std.mem.eql(u8, key, "remote_images")) {
        markRootSeen(state, root_remote_images, line);
        applyBool(pair.value, line, state, &config.remote_images);
        return;
    }
    if (std.mem.eql(u8, key, "wrap")) {
        markRootSeen(state, root_wrap, line);
        applyBool(pair.value, line, state, &config.wrap);
        return;
    }
    if (std.mem.eql(u8, key, "markdown_only")) {
        markRootSeen(state, root_markdown_only, line);
        applyBool(pair.value, line, state, &config.markdown_only);
        return;
    }
    state.diags.add(line, .unknown_key);
}

fn applyBool(raw: []const u8, line: u32, state: *ParseState, out: *bool) void {
    const value = scalarOf(raw, state, line) orelse return;
    switch (value) {
        .boolean => |enabled| out.* = enabled,
        else => state.diags.add(line, .invalid_value),
    }
}

const LayoutField = enum { max_width_px, padding_px, padding_narrow_px, narrow_max_width_px, min_width_px };

fn layoutField(name: []const u8) ?LayoutField {
    if (std.mem.eql(u8, name, "max_width_px")) return .max_width_px;
    if (std.mem.eql(u8, name, "padding_px")) return .padding_px;
    if (std.mem.eql(u8, name, "padding_narrow_px")) return .padding_narrow_px;
    if (std.mem.eql(u8, name, "narrow_max_width_px")) return .narrow_max_width_px;
    if (std.mem.eql(u8, name, "min_width_px")) return .min_width_px;
    return null;
}

fn inRange(value: i64, min_value: u32, max_value: u32) bool {
    return value >= @as(i64, min_value) and value <= @as(i64, max_value);
}

fn parseLayoutPair(pair: toml.Pair, line: u32, state: *ParseState) void {
    const key = decodeKey(pair.key, state, line) orelse return;
    const field = layoutField(key) orelse {
        state.diags.add(line, .unknown_key);
        return;
    };
    const bit: u8 = @as(u8, 1) << @backingInt(field);
    if ((state.seen_layout & bit) != 0) state.diags.add(line, .duplicate_key);
    state.seen_layout |= bit;
    const value = scalarOf(pair.value, state, line) orelse return;
    const number = switch (value) {
        .integer => |n| n,
        else => {
            state.diags.add(line, .invalid_value);
            return;
        },
    };
    const valid = switch (field) {
        .max_width_px => inRange(number, limits.layout_page_max_width_px_min, limits.layout_page_max_width_px_max),
        .min_width_px => inRange(number, limits.layout_page_min_width_px_min, limits.layout_page_min_width_px_max),
        .padding_px, .padding_narrow_px => inRange(number, 0, limits.layout_page_padding_px_max),
        .narrow_max_width_px => inRange(number, 0, limits.layout_page_narrow_width_px_max),
    };
    if (!valid) {
        state.diags.add(line, .invalid_value);
        return;
    }
    assert(number >= 0);
    const px: u32 = @intCast(number);
    switch (field) {
        .max_width_px => {
            state.config.layout.max_width_px = px;
            state.layout_max_line = line;
        },
        .min_width_px => {
            state.config.layout.min_width_px = px;
            state.layout_min_line = line;
        },
        .padding_px => state.config.layout.padding_px = px,
        .padding_narrow_px => state.config.layout.padding_narrow_px = px,
        .narrow_max_width_px => state.config.layout.narrow_max_width_px = px,
    }
}

const FontField = enum { body, mono, emoji, math };

fn fontsField(name: []const u8) ?FontField {
    if (std.mem.eql(u8, name, "body")) return .body;
    if (std.mem.eql(u8, name, "mono")) return .mono;
    if (std.mem.eql(u8, name, "emoji")) return .emoji;
    if (std.mem.eql(u8, name, "math")) return .math;
    return null;
}

fn fontList(config: *Config, field: FontField) *FontList {
    return switch (field) {
        .body => &config.fonts.body,
        .mono => &config.fonts.mono,
        .emoji => &config.fonts.emoji,
        .math => &config.fonts.math,
    };
}

fn parseFontsPair(pair: toml.Pair, line: u32, state: *ParseState) void {
    const key = decodeKey(pair.key, state, line) orelse return;
    const field = fontsField(key) orelse {
        state.diags.add(line, .unknown_key);
        return;
    };
    const bit: u8 = @as(u8, 1) << @backingInt(field);
    if ((state.seen_fonts & bit) != 0) state.diags.add(line, .duplicate_key);
    state.seen_fonts |= bit;
    const target = fontList(state.config, field);
    var names: [limits.font_families_max][]const u8 = undefined;
    const count = toml.stringArray(pair.value, &state.value_scratch, &names) catch {
        state.diags.add(line, .invalid_value);
        return;
    };
    assert(count <= limits.font_families_max);
    for (names[0..count]) |name| {
        if (name.len > @as(usize, limits.font_family_bytes_max) or std.mem.indexOfScalar(u8, name, 0) != null) {
            state.diags.add(line, .invalid_value);
            return;
        }
    }
    applyFontList(target, names[0..count]);
}

fn applyFontList(list: *FontList, names: []const []const u8) void {
    assert(names.len <= limits.font_families_max);
    list.len = @intCast(names.len);
    for (names, 0..) |name, index| {
        assert(name.len <= @as(usize, limits.font_family_bytes_max));
        @memcpy(list.bytes[index][0..name.len], name);
        list.bytes[index][name.len] = 0;
        list.lens[index] = @intCast(name.len);
    }
}

fn parseKeyProblem(err: keymap_mod.ParseKeyError) Problem {
    return switch (err) {
        error.InvalidKey => .invalid_key,
        error.TooManyKeys => .too_many_keys,
    };
}

fn addMapProblem(err: keymap_mod.AddError) Problem {
    return switch (err) {
        error.Full => .map_full,
        error.PrefixConflict => .map_prefix_conflict,
        error.InvalidLhs => .map_starts_with_digit,
    };
}

fn parseKeymapPair(pair: toml.Pair, line: u32, state: *ParseState) void {
    const lhs_text = decodeKey(pair.key, state, line) orelse return;
    const value = scalarOf(pair.value, state, line) orelse return;
    const rhs_text = switch (value) {
        .string => |s| s,
        else => {
            state.diags.add(line, .invalid_value);
            return;
        },
    };
    var lhs_buffer: [limits.keymap_lhs_keys_max]Key = undefined;
    const lhs = keymap_mod.parseKeys(lhs_text, &lhs_buffer) catch |err| {
        state.diags.add(line, parseKeyProblem(err));
        return;
    };
    if (lhs.len == 0) {
        state.diags.add(line, .invalid_key);
        return;
    }
    if (keymap_mod.isPlainDigit(lhs[0])) {
        state.diags.add(line, .map_starts_with_digit);
        return;
    }
    var rhs_buffer: [limits.keymap_rhs_keys_max]Key = undefined;
    const rhs: []const Key = if (rhs_text.len == 0 or std.ascii.eqlIgnoreCase(rhs_text, "<Nop>"))
        &.{}
    else
        keymap_mod.parseKeys(rhs_text, &rhs_buffer) catch |err| {
            state.diags.add(line, parseKeyProblem(err));
            return;
        };
    if (state.config.keymap.findExact(lhs) != null) state.diags.add(line, .duplicate_key);
    state.config.keymap.add(lhs, rhs) catch |err| {
        state.diags.add(line, addMapProblem(err));
    };
}

fn parseThemePair(pair: toml.Pair, variant_table: ThemeTable, line: u32, state: *ParseState) void {
    const key = decodeKey(pair.key, state, line) orelse return;
    const paint = theme.paintFor(variant_table.section, key) orelse {
        state.diags.add(line, .unknown_key);
        return;
    };
    const value = scalarOf(pair.value, state, line) orelse return;
    const text = switch (value) {
        .string => |s| s,
        else => {
            state.diags.add(line, .invalid_value);
            return;
        },
    };
    const color = parseColor(text) orelse {
        state.diags.add(line, .invalid_color);
        return;
    };
    assert(variant_table.theme_index < state.config.themes_len);
    const chosen = &state.config.themes[variant_table.theme_index];
    const variant = switch (variant_table.scheme) {
        .light => &chosen.light,
        .dark => &chosen.dark,
    };
    for (variant.overrides[0..variant.len]) |*existing| {
        if (existing.paint == paint) {
            state.diags.add(line, .duplicate_key);
            existing.color = color;
            return;
        }
    }
    if (variant.len >= @as(u16, limits.config_theme_overrides_max)) {
        state.diags.add(line, .too_many_overrides);
        return;
    }
    variant.overrides[variant.len] = .{ .paint = paint, .color = color };
    variant.len += 1;
}

fn parseColor(text: []const u8) ?theme.Rgba8 {
    if (text.len != 7 and text.len != 9) return null;
    if (text[0] != '#') return null;
    const r = hexByte(text[1..3]) orelse return null;
    const g = hexByte(text[3..5]) orelse return null;
    const b = hexByte(text[5..7]) orelse return null;
    const a = if (text.len == 9) hexByte(text[7..9]) orelse return null else 255;
    return .{ .r = r, .g = g, .b = b, .a = a };
}

fn hexByte(pair: []const u8) ?u8 {
    assert(pair.len == 2);
    const high = hexNibble(pair[0]) orelse return null;
    const low = hexNibble(pair[1]) orelse return null;
    return (high << 4) | low;
}

fn hexNibble(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn finish(state: *ParseState) void {
    finishLayout(state);
    resolveTheme(state);
}

fn finishLayout(state: *ParseState) void {
    const layout = &state.config.layout;
    if (layout.min_width_px <= layout.max_width_px) return;
    const later_line = if (state.layout_max_line > state.layout_min_line) state.layout_max_line else state.layout_min_line;
    assert(later_line > 0);
    state.diags.add(later_line, .invalid_value);
    layout.min_width_px = style.metrics.page.min_width_px;
}

fn resolveTheme(state: *ParseState) void {
    if (!state.theme_key_seen) return;
    const config = state.config;
    if (state.theme_name_overflow) {
        state.diags.add(state.theme_line, .unknown_theme);
        config.theme_choice = .system;
        return;
    }
    const name = state.theme_name[0..state.theme_name_len];
    if (std.mem.eql(u8, name, "system")) {
        config.theme_choice = .system;
        return;
    }
    if (std.mem.eql(u8, name, "light")) {
        config.theme_choice = .light;
        return;
    }
    if (std.mem.eql(u8, name, "dark")) {
        config.theme_choice = .dark;
        return;
    }
    for (config.themes[0..config.themes_len], 0..) |*chosen, index| {
        if (std.mem.eql(u8, chosen.nameSlice(), name)) {
            config.theme_choice = .{ .custom = @intCast(index) };
            return;
        }
    }
    state.diags.add(state.theme_line, .unknown_theme);
    config.theme_choice = .system;
}

fn expectClean(text: []const u8, config: *Config) !void {
    const diags = parse(text, config);
    for (diags.slice()) |diag| std.debug.print("line {d}: {s}\n", .{ diag.line, diag.problem.message() });
    try testing.expectEqual(@as(u32, 0), diags.total);
}

fn expectProblem(text: []const u8, problem: Problem) !void {
    var config: Config = .{};
    const diags = parse(text, &config);
    try testing.expect(diags.total >= 1);
    try testing.expectEqual(problem, diags.slice()[0].problem);
}

fn expectKeys(expected: []const Key, actual: []const Key) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |e, a| try testing.expect(e.eql(a));
}

fn expectMapping(config: *const Config, lhs_text: []const u8, expected_rhs: []const Key) !void {
    var lhs_buffer: [limits.keymap_lhs_keys_max]Key = undefined;
    const lhs = try keymap_mod.parseKeys(lhs_text, &lhs_buffer);
    const entry = config.keymap.findExact(lhs) orelse return error.MissingMapping;
    try expectKeys(expected_rhs, entry.rhsKeys());
}

test "config: empty file gives the built-in defaults" {
    var config: Config = .{};
    try expectClean("", &config);
    try testing.expectEqual(@as(f32, 1), config.zoom);
    try testing.expectEqual(true, config.remote_images);
    try testing.expectEqual(false, config.wrap);
    try testing.expectEqual(true, config.markdown_only);
    try testing.expectEqualDeep(ThemeChoice.system, config.theme_choice);
    const default_layout: LayoutConfig = .{
        .max_width_px = style.metrics.page.width_px_max,
        .padding_px = style.metrics.page.padding_px,
        .padding_narrow_px = style.metrics.page.padding_narrow_px,
        .narrow_max_width_px = style.metrics.page.narrow_width_px_max,
        .min_width_px = style.metrics.page.min_width_px,
    };
    try testing.expectEqualDeep(default_layout, config.layout);
    try testing.expectEqual(@as(u8, 0), config.fonts.body.len);
    try testing.expectEqual(@as(u8, 0), config.fonts.mono.len);
    try testing.expectEqual(@as(u8, 0), config.fonts.emoji.len);
    try testing.expectEqual(@as(u8, 0), config.fonts.math.len);
    try testing.expectEqual(@as(u32, 0), config.keymap.len);
    try testing.expectEqual(@as(u8, 0), config.themes_len);
    try testing.expectEqualDeep(theme.PalettePair{
        .light = theme.palette(.light),
        .dark = theme.palette(.dark),
    }, config.themePalettes());
}

test "config: parse resets previous values to defaults" {
    var config: Config = .{};
    try expectClean(
        \\theme = "mine"
        \\zoom = 2
        \\remote_images = false
        \\wrap = true
        \\markdown_only = false
        \\[layout]
        \\padding_px = 10
        \\[fonts]
        \\body = ["Arial"]
        \\[keymap]
        \\"x" = "j"
        \\[themes.mine.light]
        \\bg_default = "#010203"
    , &config);
    try testing.expectEqual(@as(f32, 2), config.zoom);
    try testing.expectEqual(false, config.remote_images);
    try testing.expectEqual(true, config.wrap);
    try testing.expectEqual(false, config.markdown_only);
    try testing.expectEqual(@as(u8, 1), config.themes_len);
    try testing.expectEqual(@as(u32, 1), config.keymap.len);

    try expectClean("", &config);
    try testing.expectEqual(@as(f32, 1), config.zoom);
    try testing.expectEqual(true, config.remote_images);
    try testing.expectEqual(false, config.wrap);
    try testing.expectEqual(true, config.markdown_only);
    try testing.expectEqualDeep(ThemeChoice.system, config.theme_choice);
    try testing.expectEqual(style.metrics.page.padding_px, config.layout.padding_px);
    try testing.expectEqual(@as(u8, 0), config.fonts.body.len);
    try testing.expectEqual(@as(u32, 0), config.keymap.len);
    try testing.expectEqual(@as(u8, 0), config.themes_len);
}

test "config: a full TOML file sets every field and theme override" {
    // TOML scopes keys to the preceding table header, so the root `theme` is written
    // before the theme tables: it must still be resolved after the whole file is read.
    const full =
        \\# full config
        \\theme = "mine"
        \\zoom = 1.25
        \\remote_images = false
        \\wrap = true
        \\
        \\[layout]
        \\max_width_px = 1200
        \\padding_px = 20
        \\padding_narrow_px = 10
        \\narrow_max_width_px = 600
        \\min_width_px = 300
        \\
        \\[fonts]
        \\body = ["Noto Sans", "Arial", "sans-serif"]
        \\mono = ["Liberation Mono", 'monospace']
        \\emoji = ["Noto Color Emoji"]
        \\math = ["NewComputerModernMath", "Latin Modern Math"]
        \\
        \\[keymap]
        \\"J" = "5j"
        \\"<C-d>" = "<C-f>"
        \\"<Space>t" = "<Nop>"
        \\"x" = ""
        \\"gg" = "G"
        \\
        \\[themes.mine.light]
        \\bg_default = "#ffeedd"
        \\fg_accent = "#11223344"
        \\control_accent = "#010203"
        \\
        \\[themes.mine.light.syntax]
        \\keyword = "#00FF00"
        \\
        \\[themes.mine.light.diagram]
        \\node_fill = "#123456"
        \\
        \\[themes.mine.dark]
        \\bg_default = "#010101"
        \\fg_accent = "#aabbcc"
        \\
        \\[themes.mine.dark.syntax]
        \\string = "#ABCDEF"
        \\
        \\[themes.mine.dark.diagram]
        \\edge = "#654321"
    ;
    var config: Config = .{};
    try expectClean(full, &config);
    try testing.expectEqual(@as(f32, 1.25), config.zoom);
    try testing.expectEqual(false, config.remote_images);
    try testing.expectEqual(true, config.wrap);
    try testing.expectEqualDeep(ThemeChoice{ .custom = 0 }, config.theme_choice);
    try testing.expectEqualDeep(LayoutConfig{
        .max_width_px = 1200,
        .padding_px = 20,
        .padding_narrow_px = 10,
        .narrow_max_width_px = 600,
        .min_width_px = 300,
    }, config.layout);

    try testing.expectEqual(@as(u8, 1), config.themes_len);
    try testing.expectEqualStrings("mine", config.themes[0].nameSlice());
    try testing.expect(config.themes[0].has_light and config.themes[0].has_dark);

    try testing.expectEqual(@as(u8, 3), config.fonts.body.len);
    try testing.expectEqualStrings("Noto Sans", config.fonts.body.slice(0));
    try testing.expectEqualStrings("Arial", config.fonts.body.slice(1));
    try testing.expectEqualStrings("sans-serif", config.fonts.body.slice(2));
    try testing.expectEqual(@as(u8, 2), config.fonts.mono.len);
    try testing.expectEqualStrings("Liberation Mono", config.fonts.mono.slice(0));
    try testing.expectEqualStrings("monospace", config.fonts.mono.slice(1));
    try testing.expectEqual(@as(u8, 1), config.fonts.emoji.len);
    try testing.expectEqualStrings("Noto Color Emoji", config.fonts.emoji.slice(0));
    try testing.expectEqual(@as(u8, 2), config.fonts.math.len);
    try testing.expectEqualStrings("NewComputerModernMath", config.fonts.math.slice(0));
    try testing.expectEqualStrings("Latin Modern Math", config.fonts.math.slice(1));

    var filled: [limits.font_families_max][:0]const u8 = undefined;
    const family_slices = config.fonts.body.fillSlices(&filled);
    try testing.expectEqual(@as(usize, 3), family_slices.len);
    try testing.expectEqualStrings("Noto Sans", family_slices[0]);
    try testing.expectEqualStrings("Arial", family_slices[1]);
    try testing.expectEqualStrings("sans-serif", family_slices[2]);

    try testing.expectEqual(@as(u32, 5), config.keymap.len);
    try expectMapping(&config, "J", &.{ .{ .char = '5' }, .{ .char = 'j' } });
    try expectMapping(&config, "<C-d>", &.{.{ .char = 'f', .ctrl = true }});
    try expectMapping(&config, "<Space>t", &.{});
    try expectMapping(&config, "x", &.{});
    try expectMapping(&config, "gg", &.{.{ .char = 'G' }});

    const pair = config.themePalettes();
    try testing.expectEqual(theme.Rgba8{ .r = 0xff, .g = 0xee, .b = 0xdd }, pair.light[@backingInt(theme.Paint.bg_default)]);
    try testing.expectEqual(theme.Rgba8{ .r = 0x11, .g = 0x22, .b = 0x33, .a = 0x44 }, pair.light[@backingInt(theme.Paint.fg_accent)]);
    try testing.expectEqual(theme.Rgba8{ .r = 1, .g = 2, .b = 3 }, pair.light[@backingInt(theme.Paint.control_accent)]);
    try testing.expectEqual(theme.Rgba8{ .r = 0, .g = 0xff, .b = 0 }, pair.light[@backingInt(theme.Paint.keyword)]);
    try testing.expectEqual(theme.Rgba8{ .r = 0x12, .g = 0x34, .b = 0x56 }, pair.light[@backingInt(theme.Paint.diagram_node_fill)]);
    try testing.expectEqual(theme.palette(.light)[@backingInt(theme.Paint.bg_muted)], pair.light[@backingInt(theme.Paint.bg_muted)]);
    try testing.expectEqual(theme.palette(.light)[@backingInt(theme.Paint.string)], pair.light[@backingInt(theme.Paint.string)]);
    try testing.expectEqual(theme.palette(.light)[@backingInt(theme.Paint.diagram_edge)], pair.light[@backingInt(theme.Paint.diagram_edge)]);

    try testing.expectEqual(theme.Rgba8{ .r = 1, .g = 1, .b = 1 }, pair.dark[@backingInt(theme.Paint.bg_default)]);
    try testing.expectEqual(theme.Rgba8{ .r = 0xaa, .g = 0xbb, .b = 0xcc }, pair.dark[@backingInt(theme.Paint.fg_accent)]);
    try testing.expectEqual(theme.Rgba8{ .r = 0xab, .g = 0xcd, .b = 0xef }, pair.dark[@backingInt(theme.Paint.string)]);
    try testing.expectEqual(theme.Rgba8{ .r = 0x65, .g = 0x43, .b = 0x21 }, pair.dark[@backingInt(theme.Paint.diagram_edge)]);
    try testing.expectEqual(theme.palette(.dark)[@backingInt(theme.Paint.keyword)], pair.dark[@backingInt(theme.Paint.keyword)]);
    try testing.expectEqual(theme.palette(.dark)[@backingInt(theme.Paint.diagram_node_fill)], pair.dark[@backingInt(theme.Paint.diagram_node_fill)]);
}

test "config: a dark-only theme mirrors its overrides on the light base" {
    var config: Config = .{};
    try expectClean(
        \\theme = "darkonly"
        \\[themes.darkonly.dark]
        \\bg_default = "#010203"
        \\control_accent = "#040506"
        \\[themes.darkonly.dark.syntax]
        \\keyword = "#070809"
    , &config);
    try testing.expectEqualDeep(ThemeChoice{ .custom = 0 }, config.theme_choice);
    try testing.expect(!config.themes[0].has_light);
    try testing.expect(config.themes[0].has_dark);
    const pair = config.themePalettes();
    const changed_bg = theme.Rgba8{ .r = 1, .g = 2, .b = 3 };
    const changed_control = theme.Rgba8{ .r = 4, .g = 5, .b = 6 };
    const changed_keyword = theme.Rgba8{ .r = 7, .g = 8, .b = 9 };
    try testing.expectEqual(changed_bg, pair.light[@backingInt(theme.Paint.bg_default)]);
    try testing.expectEqual(changed_control, pair.light[@backingInt(theme.Paint.control_accent)]);
    try testing.expectEqual(changed_keyword, pair.light[@backingInt(theme.Paint.keyword)]);
    try testing.expectEqual(changed_bg, pair.dark[@backingInt(theme.Paint.bg_default)]);
    try testing.expectEqual(changed_control, pair.dark[@backingInt(theme.Paint.control_accent)]);
    try testing.expectEqual(changed_keyword, pair.dark[@backingInt(theme.Paint.keyword)]);
    try testing.expectEqual(theme.palette(.light)[@backingInt(theme.Paint.fg_accent)], pair.light[@backingInt(theme.Paint.fg_accent)]);
    try testing.expectEqual(theme.palette(.dark)[@backingInt(theme.Paint.fg_accent)], pair.dark[@backingInt(theme.Paint.fg_accent)]);
}

test "config: a light-only theme mirrors its overrides on the dark base" {
    var config: Config = .{};
    try expectClean(
        \\theme = "lightonly"
        \\[themes.lightonly.light]
        \\bg_default = "#0a0b0c"
        \\[themes.lightonly.light.diagram]
        \\node_fill = "#0d0e0f"
    , &config);
    try testing.expectEqualDeep(ThemeChoice{ .custom = 0 }, config.theme_choice);
    try testing.expect(config.themes[0].has_light);
    try testing.expect(!config.themes[0].has_dark);
    const pair = config.themePalettes();
    const changed_bg = theme.Rgba8{ .r = 0x0a, .g = 0x0b, .b = 0x0c };
    const changed_node = theme.Rgba8{ .r = 0x0d, .g = 0x0e, .b = 0x0f };
    try testing.expectEqual(changed_bg, pair.light[@backingInt(theme.Paint.bg_default)]);
    try testing.expectEqual(changed_node, pair.light[@backingInt(theme.Paint.diagram_node_fill)]);
    try testing.expectEqual(changed_bg, pair.dark[@backingInt(theme.Paint.bg_default)]);
    try testing.expectEqual(changed_node, pair.dark[@backingInt(theme.Paint.diagram_node_fill)]);
    try testing.expectEqual(theme.palette(.light)[@backingInt(theme.Paint.fg_accent)], pair.light[@backingInt(theme.Paint.fg_accent)]);
    try testing.expectEqual(theme.palette(.dark)[@backingInt(theme.Paint.fg_accent)], pair.dark[@backingInt(theme.Paint.fg_accent)]);
}

test "config: duplicate root keys are reported and the last wins" {
    var config: Config = .{};
    const diags = parse(
        \\zoom = 1.5
        \\remote_images = false
        \\zoom = 2
        \\remote_images = true
    , &config);
    try testing.expectEqual(@as(u32, 2), diags.total);
    try testing.expectEqual(Problem.duplicate_key, diags.slice()[0].problem);
    try testing.expectEqual(@as(u32, 3), diags.slice()[0].line);
    try testing.expectEqual(Problem.duplicate_key, diags.slice()[1].problem);
    try testing.expectEqual(@as(u32, 4), diags.slice()[1].line);
    try testing.expectEqual(@as(f32, 2), config.zoom);
    try testing.expectEqual(true, config.remote_images);
}

test "config: duplicate theme overrides are reported and the last hex wins" {
    var config: Config = .{};
    const diags = parse(
        \\theme = "mine"
        \\[themes.mine.light]
        \\bg_default = "#010203"
        \\bg_default = "#040506"
    , &config);
    try testing.expectEqual(@as(u32, 1), diags.total);
    try testing.expectEqual(Problem.duplicate_key, diags.slice()[0].problem);
    try testing.expectEqual(@as(u32, 4), diags.slice()[0].line);
    try testing.expectEqual(@as(u16, 1), config.themes[0].light.len);
    const pair = config.themePalettes();
    try testing.expectEqual(theme.Rgba8{ .r = 4, .g = 5, .b = 6 }, pair.light[@backingInt(theme.Paint.bg_default)]);
}

test "config: unknown keys in root and every table are reported" {
    try expectProblem("bogus = 1", .unknown_key);
    try expectProblem("[layout]\nbogus = 1", .unknown_key);
    try expectProblem("[fonts]\nbogus = [\"Arial\"]", .unknown_key);
    try expectProblem("[themes.mine.light]\nbogus = \"#000000\"", .unknown_key);
    try expectProblem("[themes.mine.light.syntax]\nbg_default = \"#000000\"", .unknown_key);
    try expectProblem("[themes.mine.light.diagram]\ndiagram_node_fill = \"#000000\"", .unknown_key);
    var config: Config = .{};
    const diags = parse("[layout]\nbogus = 1", &config);
    try testing.expectEqual(@as(u32, 1), diags.total);
    try testing.expectEqual(@as(u32, 2), diags.slice()[0].line);
}

test "config: an unknown table reports once and its pairs are skipped silently" {
    var config: Config = .{};
    const diags = parse(
        \\[whatever]
        \\x = 1
        \\not a pair
        \\theme = "dark"
        \\[themes.mine.light]
        \\bg_default = "#010203"
        \\[also.bad]
        \\y = []
    , &config);
    try testing.expectEqual(@as(u32, 2), diags.total);
    try testing.expectEqual(@as(usize, 2), diags.slice().len);
    try testing.expectEqual(Problem.unknown_table, diags.slice()[0].problem);
    try testing.expectEqual(@as(u32, 1), diags.slice()[0].line);
    try testing.expectEqual(Problem.unknown_table, diags.slice()[1].problem);
    try testing.expectEqual(@as(u32, 7), diags.slice()[1].line);
    try testing.expectEqual(@as(u8, 1), config.themes_len);
    try testing.expectEqualDeep(ThemeChoice.system, config.theme_choice);
}

test "config: wrong types and out-of-range values are refused, prior values stay" {
    var config: Config = .{};
    const diags = parse(
        \\zoom = 9
        \\remote_images = "no"
        \\wrap = 1
        \\[layout]
        \\padding_px = 5000
        \\padding_narrow_px = -1
        \\max_width_px = "wide"
        \\min_width_px = 20000
        \\narrow_max_width_px = 16385
    , &config);
    try testing.expectEqual(@as(u32, 8), diags.total);
    try testing.expectEqual(@as(usize, 8), diags.slice().len);
    try testing.expectEqual(@as(u32, 0), diags.dropped());
    const expected_lines = [_]u32{ 1, 2, 3, 5, 6, 7, 8, 9 };
    for (diags.slice(), expected_lines) |diag, line| {
        try testing.expectEqual(Problem.invalid_value, diag.problem);
        try testing.expectEqual(line, diag.line);
    }
    try testing.expectEqual(@as(f32, 1), config.zoom);
    try testing.expectEqual(true, config.remote_images);
    try testing.expectEqual(false, config.wrap);
    try testing.expectEqual(style.metrics.page.padding_px, config.layout.padding_px);
    try testing.expectEqual(style.metrics.page.padding_narrow_px, config.layout.padding_narrow_px);
    try testing.expectEqual(style.metrics.page.width_px_max, config.layout.max_width_px);
    try testing.expectEqual(style.metrics.page.min_width_px, config.layout.min_width_px);
    try testing.expectEqual(style.metrics.page.narrow_width_px_max, config.layout.narrow_max_width_px);
}

test "config: duplicate layout keys warn and the last valid value wins" {
    var config: Config = .{};
    const diags = parse(
        \\[layout]
        \\padding_px = 20
        \\padding_px = 30
        \\max_width_px = 1000
        \\max_width_px = 1100
        \\padding_narrow_px = 10
        \\padding_narrow_px = 5000
    , &config);
    try testing.expectEqual(@as(u32, 4), diags.total);
    try testing.expectEqual(@as(usize, 4), diags.slice().len);
    const expected = [_]struct { line: u32, problem: Problem }{
        .{ .line = 3, .problem = .duplicate_key },
        .{ .line = 5, .problem = .duplicate_key },
        .{ .line = 7, .problem = .duplicate_key },
        .{ .line = 7, .problem = .invalid_value },
    };
    for (diags.slice(), expected) |diag, want| {
        try testing.expectEqual(want.line, diag.line);
        try testing.expectEqual(want.problem, diag.problem);
    }
    try testing.expectEqual(@as(u32, 30), config.layout.padding_px);
    try testing.expectEqual(@as(u32, 1100), config.layout.max_width_px);
    try testing.expectEqual(@as(u32, 10), config.layout.padding_narrow_px);
}

test "config: min_width_px over max_width_px resets min to the metrics default" {
    var config: Config = .{};
    var diags = parse(
        \\[layout]
        \\max_width_px = 900
        \\min_width_px = 1200
    , &config);
    try testing.expectEqual(@as(u32, 1), diags.total);
    try testing.expectEqual(Problem.invalid_value, diags.slice()[0].problem);
    try testing.expectEqual(@as(u32, 3), diags.slice()[0].line);
    try testing.expectEqual(@as(u32, 900), config.layout.max_width_px);
    try testing.expectEqual(style.metrics.page.min_width_px, config.layout.min_width_px);

    config = .{};
    diags = parse(
        \\[layout]
        \\min_width_px = 1200
        \\max_width_px = 900
    , &config);
    try testing.expectEqual(@as(u32, 1), diags.total);
    try testing.expectEqual(@as(u32, 3), diags.slice()[0].line);
    try testing.expectEqual(@as(u32, 900), config.layout.max_width_px);
    try testing.expectEqual(style.metrics.page.min_width_px, config.layout.min_width_px);

    config = .{};
    diags = parse(
        \\[layout]
        \\min_width_px = 1200
    , &config);
    try testing.expectEqual(@as(u32, 1), diags.total);
    try testing.expectEqual(@as(u32, 2), diags.slice()[0].line);
    try testing.expectEqual(style.metrics.page.width_px_max, config.layout.max_width_px);
    try testing.expectEqual(style.metrics.page.min_width_px, config.layout.min_width_px);
}

test "config: invalid colours are refused and leave the palette unchanged" {
    var config: Config = .{};
    const diags = parse(
        \\theme = "mine"
        \\[themes.mine.light]
        \\bg_default = "#fff"
        \\fg_accent = "blue"
        \\control_accent = "#gg0000"
        \\bg_muted = 5
    , &config);
    try testing.expectEqual(@as(u32, 4), diags.total);
    try testing.expectEqual(Problem.invalid_color, diags.slice()[0].problem);
    try testing.expectEqual(@as(u32, 3), diags.slice()[0].line);
    try testing.expectEqual(Problem.invalid_color, diags.slice()[1].problem);
    try testing.expectEqual(@as(u32, 4), diags.slice()[1].line);
    try testing.expectEqual(Problem.invalid_color, diags.slice()[2].problem);
    try testing.expectEqual(@as(u32, 5), diags.slice()[2].line);
    try testing.expectEqual(Problem.invalid_value, diags.slice()[3].problem);
    try testing.expectEqual(@as(u32, 6), diags.slice()[3].line);
    try testing.expectEqual(@as(u16, 0), config.themes[0].light.len);
    const pair = config.themePalettes();
    try testing.expectEqualDeep(theme.palette(.light), pair.light);
    try testing.expectEqualDeep(theme.palette(.dark), pair.dark);
}

test "config: malformed TOML lines are reported and the rest still applies" {
    var config: Config = .{};
    const diags = parse(
        \\zoom = 2
        \\not a pair
        \\wrap = true
        \\[broken
        \\remote_images = false
        \\theme = "unterminated
    , &config);
    try testing.expectEqual(@as(u32, 3), diags.total);
    const expected_lines = [_]u32{ 2, 4, 6 };
    for (diags.slice(), expected_lines) |diag, line| {
        try testing.expectEqual(Problem.syntax, diag.problem);
        try testing.expectEqual(line, diag.line);
    }
    try testing.expectEqual(@as(f32, 2), config.zoom);
    try testing.expectEqual(true, config.wrap);
    try testing.expectEqual(false, config.remote_images);
    try testing.expectEqualDeep(ThemeChoice.system, config.theme_choice);
}

test "config: reserved theme names are refused and their pairs skipped" {
    for ([_][]const u8{
        "[themes.system.light]\nbg_default = \"#010203\"\n",
        "[themes.light.light]\nbg_default = \"#010203\"\n",
        "[themes.dark.dark]\nbg_default = \"#010203\"\n",
    }) |text| {
        var config: Config = .{};
        const diags = parse(text, &config);
        try testing.expectEqual(@as(u32, 1), diags.total);
        try testing.expectEqual(Problem.invalid_theme_name, diags.slice()[0].problem);
        try testing.expectEqual(@as(u32, 1), diags.slice()[0].line);
        try testing.expectEqual(@as(u8, 0), config.themes_len);
    }
}

test "config: bad theme names are refused; 32 bytes is the limit" {
    for ([_][]const u8{
        "[themes.\"bad name\".light]\nbg_default = \"#000000\"\n",
        "[themes.\"bad.name\".light]\n",
        "[themes.\"é\".light]\n",
    }) |text| {
        var config: Config = .{};
        const diags = parse(text, &config);
        try testing.expectEqual(@as(u32, 1), diags.total);
        try testing.expectEqual(Problem.invalid_theme_name, diags.slice()[0].problem);
        try testing.expectEqual(@as(u8, 0), config.themes_len);
    }
    const too_long_name = "aaaaaaaaaa" ++ "aaaaaaaaaa" ++ "aaaaaaaaaa" ++ "aaa";
    const max_name = "aaaaaaaaaa" ++ "aaaaaaaaaa" ++ "aaaaaaaaaa" ++ "aa";
    try testing.expectEqual(@as(usize, 33), too_long_name.len);
    try testing.expectEqual(@as(usize, 32), max_name.len);
    var text: [160]u8 = undefined;
    const too_long = try std.fmt.bufPrint(&text, "[themes.{s}.light]\n", .{too_long_name});
    var config: Config = .{};
    var diags = parse(too_long, &config);
    try testing.expectEqual(@as(u32, 1), diags.total);
    try testing.expectEqual(Problem.invalid_theme_name, diags.slice()[0].problem);
    try testing.expectEqual(@as(u8, 0), config.themes_len);

    const max_text = try std.fmt.bufPrint(&text, "[themes.{s}.light]\nbg_default = \"#010203\"\n", .{max_name});
    config = .{};
    diags = parse(max_text, &config);
    try testing.expectEqual(@as(u32, 0), diags.total);
    try testing.expectEqual(@as(u8, 1), config.themes_len);
    try testing.expectEqualStrings(max_name, config.themes[0].nameSlice());
}

test "config: a ninth unique theme is refused" {
    var config: Config = .{};
    const diags = parse(
        \\[themes.t1.light]
        \\bg_default = "#000000"
        \\[themes.t2.light]
        \\bg_default = "#000000"
        \\[themes.t3.light]
        \\bg_default = "#000000"
        \\[themes.t4.light]
        \\bg_default = "#000000"
        \\[themes.t5.light]
        \\bg_default = "#000000"
        \\[themes.t6.light]
        \\bg_default = "#000000"
        \\[themes.t7.light]
        \\bg_default = "#000000"
        \\[themes.t8.light]
        \\bg_default = "#000000"
        \\[themes.t9.light]
        \\bg_default = "#111111"
    , &config);
    try testing.expectEqual(@as(u32, 1), diags.total);
    try testing.expectEqual(Problem.too_many_themes, diags.slice()[0].problem);
    try testing.expectEqual(@as(u32, 17), diags.slice()[0].line);
    try testing.expectEqual(@as(u8, @intCast(limits.config_themes_max)), config.themes_len);
}

test "config: root theme names resolve builtins and unknown falls back to system" {
    var config: Config = .{};
    try expectClean("theme = \"system\"", &config);
    try testing.expectEqualDeep(ThemeChoice.system, config.theme_choice);
    config = .{};
    try expectClean("theme = \"light\"", &config);
    try testing.expectEqualDeep(ThemeChoice.light, config.theme_choice);
    config = .{};
    try expectClean("theme = \"dark\"", &config);
    try testing.expectEqualDeep(ThemeChoice.dark, config.theme_choice);

    config = .{};
    const diags = parse("theme = \"nope\"", &config);
    try testing.expectEqual(@as(u32, 1), diags.total);
    try testing.expectEqual(Problem.unknown_theme, diags.slice()[0].problem);
    try testing.expectEqual(@as(u32, 1), diags.slice()[0].line);
    try testing.expectEqualDeep(ThemeChoice.system, config.theme_choice);
}

test "config: quoted keys and theme names work" {
    var config: Config = .{};
    try expectClean(
        \\"theme" = "mine"
        \\"zoom" = 2
        \\"wrap" = true
        \\"remote_images" = false
        \\[layout]
        \\"padding_px" = 10
        \\[fonts]
        \\"body" = ["Arial"]
        \\[keymap]
        \\"J" = "5j"
        \\[themes."mine".light]
        \\"bg_default" = "#010203"
    , &config);
    try testing.expectEqualDeep(ThemeChoice{ .custom = 0 }, config.theme_choice);
    try testing.expectEqual(@as(f32, 2), config.zoom);
    try testing.expectEqual(true, config.wrap);
    try testing.expectEqual(false, config.remote_images);
    try testing.expectEqual(@as(u32, 10), config.layout.padding_px);
    try testing.expectEqualStrings("Arial", config.fonts.body.slice(0));
    try expectMapping(&config, "J", &.{ .{ .char = '5' }, .{ .char = 'j' } });
    const pair = config.themePalettes();
    try testing.expectEqual(theme.Rgba8{ .r = 1, .g = 2, .b = 3 }, pair.light[@backingInt(theme.Paint.bg_default)]);
}

test "config: reopening a theme table merges overrides" {
    var config: Config = .{};
    try expectClean(
        \\theme = "merge"
        \\[themes.merge.light]
        \\bg_default = "#010203"
        \\[themes.merge.dark]
        \\bg_default = "#040506"
        \\[themes.merge.light]
        \\fg_accent = "#070809"
    , &config);
    try testing.expectEqual(@as(u8, 1), config.themes_len);
    try testing.expectEqual(@as(u16, 2), config.themes[0].light.len);
    try testing.expectEqual(@as(u16, 1), config.themes[0].dark.len);
    const pair = config.themePalettes();
    try testing.expectEqual(theme.Rgba8{ .r = 1, .g = 2, .b = 3 }, pair.light[@backingInt(theme.Paint.bg_default)]);
    try testing.expectEqual(theme.Rgba8{ .r = 7, .g = 8, .b = 9 }, pair.light[@backingInt(theme.Paint.fg_accent)]);
    try testing.expectEqual(theme.Rgba8{ .r = 4, .g = 5, .b = 6 }, pair.dark[@backingInt(theme.Paint.bg_default)]);
}

test "config: font family lists reject too many, too long and NUL entries" {
    var config: Config = .{};
    const too_many = parse(
        \\[fonts]
        \\body = ["Arial", "Helvetica"]
        \\body = ["f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12", "f13", "f14", "f15", "f16", "f17"]
    , &config);
    try testing.expectEqual(@as(u32, 2), too_many.total);
    try testing.expectEqual(Problem.duplicate_key, too_many.slice()[0].problem);
    try testing.expectEqual(@as(u32, 3), too_many.slice()[0].line);
    try testing.expectEqual(Problem.invalid_value, too_many.slice()[1].problem);
    try testing.expectEqual(@as(u32, 3), too_many.slice()[1].line);
    try testing.expectEqual(@as(u8, 2), config.fonts.body.len);
    try testing.expectEqualStrings("Arial", config.fonts.body.slice(0));
    try testing.expectEqualStrings("Helvetica", config.fonts.body.slice(1));

    config = .{};
    var text: [512]u8 = undefined;
    var long_family: [129]u8 = undefined;
    @memset(long_family[0..], 'x');
    const long_text = try std.fmt.bufPrint(&text, "[fonts]\nbody = [\"Arial\"]\nbody = [\"{s}\"]\n", .{long_family[0..]});
    const long_diags = parse(long_text, &config);
    try testing.expectEqual(@as(u32, 2), long_diags.total);
    try testing.expectEqual(Problem.duplicate_key, long_diags.slice()[0].problem);
    try testing.expectEqual(@as(u32, 3), long_diags.slice()[0].line);
    try testing.expectEqual(Problem.invalid_value, long_diags.slice()[1].problem);
    try testing.expectEqual(@as(u32, 3), long_diags.slice()[1].line);
    try testing.expectEqual(@as(u8, 1), config.fonts.body.len);
    try testing.expectEqualStrings("Arial", config.fonts.body.slice(0));

    config = .{};
    const nul_diags = parse("[fonts]\nbody = [\"Ar\\u0000ial\"]\n", &config);
    try testing.expectEqual(@as(u32, 1), nul_diags.total);
    try testing.expectEqual(Problem.invalid_value, nul_diags.slice()[0].problem);
    try testing.expectEqual(@as(u32, 2), nul_diags.slice()[0].line);
    try testing.expectEqual(@as(u8, 0), config.fonts.body.len);

    config = .{};
    try expectClean("[fonts]\nbody = []\n", &config);
    try testing.expectEqual(@as(u8, 0), config.fonts.body.len);

    config = .{};
    const type_diags = parse("[fonts]\nbody = \"Arial\"", &config);
    try testing.expectEqual(@as(u32, 1), type_diags.total);
    try testing.expectEqual(Problem.invalid_value, type_diags.slice()[0].problem);
    try testing.expectEqual(@as(u8, 0), config.fonts.body.len);
}

test "config: multiline font arrays parse with comments and trailing commas" {
    var config: Config = .{};
    const diags = parse(
        \\[fonts]
        \\mono = [
        \\  "SFMono-Regular", # inline comment
        \\  "Menlo",
        \\]
        \\body = [
        \\  "Noto Sans",
        \\]
    , &config);
    try testing.expectEqual(@as(u32, 0), diags.total);
    try testing.expectEqual(@as(u8, 2), config.fonts.mono.len);
    try testing.expectEqualStrings("SFMono-Regular", config.fonts.mono.slice(0));
    try testing.expectEqualStrings("Menlo", config.fonts.mono.slice(1));
    try testing.expectEqual(@as(u8, 1), config.fonts.body.len);
    try testing.expectEqualStrings("Noto Sans", config.fonts.body.slice(0));
}

test "config: an unterminated multiline font array is diagnosed" {
    var config: Config = .{};
    const diags = parse("[fonts]\nmono = [\n  \"Menlo\",\n", &config);
    try testing.expect(diags.total > 0);
    try testing.expectEqual(@as(u8, 0), config.fonts.mono.len);
}

test "config: duplicate font keys warn and the last valid list wins" {
    var config: Config = .{};
    const diags = parse(
        \\[fonts]
        \\body = ["Arial"]
        \\body = ["Helvetica", "Verdana"]
        \\mono = ["Liberation Mono"]
        \\mono = ["DejaVu Sans Mono"]
        \\emoji = ["Noto Color Emoji"]
        \\emoji = ["Segoe UI Emoji"]
    , &config);
    try testing.expectEqual(@as(u32, 3), diags.total);
    try testing.expectEqual(@as(usize, 3), diags.slice().len);
    const expected_lines = [_]u32{ 3, 5, 7 };
    for (diags.slice(), expected_lines) |diag, line| {
        try testing.expectEqual(Problem.duplicate_key, diag.problem);
        try testing.expectEqual(line, diag.line);
    }
    try testing.expectEqual(@as(u8, 2), config.fonts.body.len);
    try testing.expectEqualStrings("Helvetica", config.fonts.body.slice(0));
    try testing.expectEqualStrings("Verdana", config.fonts.body.slice(1));
    try testing.expectEqual(@as(u8, 1), config.fonts.mono.len);
    try testing.expectEqualStrings("DejaVu Sans Mono", config.fonts.mono.slice(0));
    try testing.expectEqual(@as(u8, 1), config.fonts.emoji.len);
    try testing.expectEqualStrings("Segoe UI Emoji", config.fonts.emoji.slice(0));
}

test "config: keymap diagnostics and the mapping limit" {
    try expectProblem("[keymap]\n\"<Bad>\" = \"j\"", .invalid_key);
    try expectProblem("[keymap]\n\"abcde\" = \"j\"", .too_many_keys);
    try expectProblem("[keymap]\n\"x\" = \"abcdefghijklmnopqrstuvwxyz1234567\"", .too_many_keys);
    try expectProblem("[keymap]\n\"1\" = \"j\"", .map_starts_with_digit);
    try expectProblem("[keymap]\n\"x\" = \"j\"\n\"xy\" = \"k\"", .map_prefix_conflict);
    try expectProblem("[keymap]\n\"x\" = 5", .invalid_value);

    var config: Config = .{};
    const duplicate = parse("[keymap]\n\"J\" = \"5j\"\n\"J\" = \"6j\"", &config);
    try testing.expectEqual(@as(u32, 1), duplicate.total);
    try testing.expectEqual(Problem.duplicate_key, duplicate.slice()[0].problem);
    try testing.expectEqual(@as(u32, 3), duplicate.slice()[0].line);
    try testing.expectEqual(@as(u32, 1), config.keymap.len);
    try expectMapping(&config, "J", &.{ .{ .char = '6' }, .{ .char = 'j' } });

    var text: [4096]u8 = undefined;
    const header = "[keymap]\n";
    @memcpy(text[0..header.len], header);
    var len: usize = header.len;
    for (0..limits.keymap_entries_max + 1) |index| {
        const first: u8 = 'a' + @as(u8, @intCast(index / 26));
        const second: u8 = 'a' + @as(u8, @intCast(index % 26));
        const line = try std.fmt.bufPrint(text[len..], "\"{c}{c}\" = \"j\"\n", .{ first, second });
        len += line.len;
    }
    config = .{};
    const full = parse(text[0..len], &config);
    try testing.expectEqual(@as(u32, 1), full.total);
    try testing.expectEqual(Problem.map_full, full.slice()[0].problem);
    try testing.expectEqual(@as(u32, limits.keymap_entries_max + 2), full.slice()[0].line);
    try testing.expectEqual(limits.keymap_entries_max, config.keymap.len);
}

test "config: a line past config_line_bytes_max is refused and skipped" {
    var text: [limits.config_line_bytes_max + 64]u8 = undefined;
    const long_len: usize = @as(usize, limits.config_line_bytes_max) + 1;
    @memset(text[0..long_len], 'x');
    text[long_len] = '\n';
    const tail = "zoom = 2\n";
    @memcpy(text[long_len + 1 ..][0..tail.len], tail);
    var config: Config = .{};
    const diags = parse(text[0 .. long_len + 1 + tail.len], &config);
    try testing.expectEqual(@as(u32, 1), diags.total);
    try testing.expectEqual(Problem.line_too_long, diags.slice()[0].problem);
    try testing.expectEqual(@as(u32, 1), diags.slice()[0].line);
    try testing.expectEqual(@as(f32, 2), config.zoom);
}

test "config: only the first eight diagnostics are stored and the rest counted" {
    var config: Config = .{};
    const diags = parse(
        \\a1 = 1
        \\a2 = 1
        \\a3 = 1
        \\a4 = 1
        \\a5 = 1
        \\a6 = 1
        \\a7 = 1
        \\a8 = 1
        \\a9 = 1
        \\a10 = 1
        \\a11 = 1
    , &config);
    try testing.expectEqual(@as(u32, 11), diags.total);
    try testing.expectEqual(@as(usize, 8), diags.slice().len);
    try testing.expectEqual(@as(u32, 3), diags.dropped());
    for (diags.slice(), 0..) |diag, index| {
        try testing.expectEqual(@as(u32, @intCast(index + 1)), diag.line);
        try testing.expectEqual(Problem.unknown_key, diag.problem);
    }
}

test "config: diagnostic line numbers count every physical line" {
    var config: Config = .{};
    const diags = parse("# comment\n\nzoom = \"1.5\"\n[layout]\npadding_px = -1\n", &config);
    try testing.expectEqual(@as(u32, 2), diags.total);
    try testing.expectEqual(@as(u32, 3), diags.slice()[0].line);
    try testing.expectEqual(Problem.invalid_value, diags.slice()[0].problem);
    try testing.expectEqual(@as(u32, 5), diags.slice()[1].line);
    try testing.expectEqual(Problem.invalid_value, diags.slice()[1].problem);
}

test "config: arbitrary bytes never crash" {
    var prng: std.Random.DefaultPrng = .init(0x636667);
    const random = prng.random();
    var text: [1024]u8 = undefined;
    for (0..20_000) |_| {
        const len = random.uintAtMost(usize, text.len);
        for (text[0..len]) |*b| b.* = random.uintLessThan(u8, 128);
        var config: Config = .{};
        _ = parse(text[0..len], &config);
        try std.testing.expect(config.themes_len <= limits.config_themes_max);
        try std.testing.expect(config.keymap.len <= limits.keymap_entries_max);
        _ = config.themePalettes();
    }
}

test "config: parses the Nix package's generated fixture" {
    var config: Config = .{};
    const diags = parse(@embedFile("nix-config.toml"), &config);
    try testing.expectEqual(@as(u32, 0), diags.total);
    try testing.expectEqualDeep(ThemeChoice{ .custom = 0 }, config.theme_choice);
    try testing.expectEqual(@as(f32, 1.25), config.zoom);
    try testing.expect(!config.remote_images and config.wrap);
    try testing.expectEqual(@as(u32, 980), config.layout.max_width_px);
    try testing.expectEqual(@as(u32, 200), config.layout.min_width_px);
    try testing.expectEqual(@as(u32, 45), config.layout.padding_px);
    try testing.expectEqual(@as(u32, 15), config.layout.padding_narrow_px);
    try testing.expectEqual(@as(u32, 767), config.layout.narrow_max_width_px);
    try testing.expectEqual(@as(u8, 2), config.fonts.body.len);
    try testing.expectEqualStrings("Noto Sans", config.fonts.body.slice(0));
    try testing.expectEqualStrings("Arial", config.fonts.body.slice(1));
    try testing.expectEqual(@as(u32, 2), config.keymap.len);
    try testing.expectEqual(@as(u32, 1), config.themes_len);
    try testing.expectEqualStrings("solar", config.themes[0].nameSlice());
    try testing.expect(config.themes[0].has_light and config.themes[0].has_dark);
}
