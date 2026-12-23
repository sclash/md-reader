//! fontconfig wrapper (DESIGN §5). Resolves GitHub's font stacks to font files once, at startup,
//! and afterwards answers one question: does face `id` cover codepoint `cp`? This is the only file
//! that imports `c_fc`. Callers see paths, face indices and `FaceId`s, never a fontconfig type.
//!
//! Faces are numbered once. The 10 primaries come first (body and mono × 4 styles, then emoji and
//! math), followed by every other face of the fallback chain. The chain is fontconfig's sort for the
//! regular body pattern, minus the faces that add no coverage (`FcFontSort` with trim). It is kept as
//! a list of `FaceId`s, so a chain entry that is also a primary (Noto Sans comes first) reuses the
//! primary's id and no font file is ever loaded twice.
//!
//! Patterns are built field by field, never parsed from a string: fontconfig's name syntax reads
//! the `-` in GitHub's `SFMono-Regular` as a point-size separator, and the whole mono stack then
//! silently resolves to the regular weight.
//!
//! Fault model: a font that isn't installed is not an error. fontconfig always returns its best
//! substitute, and we log what each primary resolved to. The errors are fontconfig failing to load
//! its configuration, a match without a file, and allocation failure inside fontconfig. A full face
//! table is not an error either: the rest of the chain is dropped with a warning, and what only
//! those faces cover renders as tofu.
//! Memory: fontconfig mallocs internally (ADR-005's flagged exception). The matched patterns and
//! the sorted set stay alive until `deinit`, because every path and charset points into them.
//! Threads: `init` runs on one thread. Afterwards every query is a read (`FcCharSetHasChar`), so
//! any thread may call `covers` and `face`.
const std = @import("std");
const limits = @import("limits");
const c = @import("c_fc");

const assert = std.debug.assert;
const log = std.log.scoped(.fonts);

/// Index of a face in its `FontSet`. Stable for the lifetime of the set.
pub const FaceId = u16;

pub const Family = enum(u1) { body, mono };
/// `medium` (weight 500) is an alert's title (`.markdown-alert-title`, M2 task 5d): Noto Sans has it
/// as a named instance, and Chromium uses it (measured: "Important" is 79 px at 1×, 78 at 400).
pub const Style = enum(u3) { regular, bold, italic, bold_italic, medium };
pub const styles = [_]Style{ .regular, .bold, .italic, .bold_italic, .medium };
/// Liberation Mono has no medium weight: Chrome draws monospace 500 with the regular face, so mono
/// medium is mono regular, not a face of its own.
const mono_styles = styles[0..4];
const body_styles_len: FaceId = styles.len;

/// A face as FreeType and HarfBuzz want to open it.
pub const Face = struct {
    /// Lives as long as the `FontSet` that returned it.
    path: [:0]const u8,
    /// FreeType's convention, which fontconfig uses too: bits 0–15 select the face in a
    /// collection (`.ttc`), bits 16–30 the named instance of a variable font, plus one
    /// (0 = default instance). Noto Sans SemiBold is `6 << 16`.
    index: u32,
    /// Has colour glyphs (CBDT/COLR/sbix): goes to the RGBA atlas.
    color: bool,
    /// Glyphs are bitmaps, not outlines (CBDT, like the pinned Noto Color Emoji): Chrome positions
    /// them on whole pixels at every scale (M2 task 5b, measured at 1.25× and 2×).
    bitmap: bool = false,
    /// CFF outlines (fontconfig's `fontformat`): Chrome's whole-pixel advance for such a face is
    /// its linear advance rounded, never FreeType's hinted one (ADR-033).
    cff: bool = false,
};

pub const Error = error{ FontConfigLoad, FontMatch, OutOfMemory };

/// GitHub's CSS stacks (github-markdown-css `font-family`), minus the CSS keywords that aren't
/// family names (`-apple-system`, `BlinkMacSystemFont`, `ui-monospace`). The last name is
/// fontconfig's generic family, matching what Chrome on Linux falls back to.
pub const default_body_families = [_][:0]const u8{ "Segoe UI", "Noto Sans", "Helvetica", "Arial", "sans-serif" };
pub const default_mono_families = [_][:0]const u8{ "SFMono-Regular", "SF Mono", "Menlo", "Consolas", "Liberation Mono", "monospace" };
pub const default_emoji_families = [_][:0]const u8{ "Apple Color Emoji", "Segoe UI Emoji", "Noto Color Emoji", "emoji" };
/// NewCM Math's family name has a blank (`fc-query` reports `NewComputerModern Math`); fontconfig
/// ignores blanks when matching, and the substitution check compares the resolved family exactly
/// (case-insensitively), so the default names the face as fontconfig reports it.
pub const default_math_families = [_][:0]const u8{ "NewComputerModern Math", "Latin Modern Math", "STIX Two Math", "math" };
/// The four ordered family stacks a font set is resolved from. Each defaults to GitHub's stacks;
/// a custom stack replaces any of them (DESIGN §5).
pub const Families = struct {
    body: []const [:0]const u8 = default_body_families[0..],
    mono: []const [:0]const u8 = default_mono_families[0..],
    emoji: []const [:0]const u8 = default_emoji_families[0..],
    math: []const [:0]const u8 = default_math_families[0..],
};
/// Fonts declaring the math "language" (`und-zmth`) win if no named math family is installed.
const math_lang = "und-zmth";

/// GitHub draws `strong`, `b` and headings at weight 600 (`--base-text-weight-semibold`).
const weight_bold = c.FC_WEIGHT_SEMIBOLD;

pub const FontSet = struct {
    config: *c.FcConfig,
    /// `FcFontMatch` results for the primaries, owned. Their paths and charsets are borrowed.
    matched: [primaries_len]*c.FcPattern,
    /// `FcFontSort` result for the chain, owned.
    sorted: *c.FcFontSet,
    entries: [limits.font_faces_max]Entry,
    entries_len: u16,
    /// The fallback chain in fontconfig's order, as ids into `entries`.
    chain: [limits.font_faces_max]FaceId,
    chain_len: u16,

    const Entry = struct {
        face: Face,
        /// Borrowed from `matched` or `sorted`.
        charset: *const c.FcCharSet,
    };

    pub const primaries_len = styles.len + mono_styles.len + 2;
    pub const emoji_id: FaceId = styles.len + mono_styles.len;
    pub const math_id: FaceId = emoji_id + 1;
    /// Role name for every primary, in primary-id order, for the logs.
    const names = [primaries_len][]const u8{
        "body regular", "body bold", "body italic", "body bold italic", "body medium",
        "mono regular", "mono bold", "mono italic", "mono bold italic", "emoji",
        "math",
    };

    /// The primary face for a family and style: body 0–4, mono 5–8.
    pub fn primaryId(family: Family, style: Style) FaceId {
        const id: FaceId = switch (family) {
            .body => @intFromEnum(style),
            .mono => body_styles_len + @intFromEnum(if (style == .medium) .regular else style),
        };
        assert(id < emoji_id);
        return id;
    }

    /// Whether GitHub's CSS stack for `family` names face `id` (the primaries; the body stack ends
    /// with the emoji fonts). Chrome reaches every other face through system fallback, and
    /// positions those on whole pixels at every scale (ADR-033): Noto Sans CJK, the math face,
    /// and Noto Sans when it draws a glyph Liberation Mono lacks in code.
    pub fn inStack(family: Family, id: FaceId) bool {
        return switch (family) {
            .body => id < body_styles_len or id == emoji_id,
            .mono => id >= body_styles_len and id < emoji_id,
        };
    }

    /// Loads fontconfig's configuration (it reads `FONTCONFIG_FILE`, which the dev shell pins)
    /// and resolves every primary plus the chain from GitHub's default family stacks. In place,
    /// because the set is ~6 KiB.
    pub fn init(set: *FontSet) Error!void {
        return set.initWith(.{});
    }

    /// Like `init`, resolving `families` instead of the defaults. A primary that fontconfig
    /// substitutes with a family outside its requested stack is logged.
    pub fn initWith(set: *FontSet, families: Families) Error!void {
        const config = c.FcInitLoadConfigAndFonts() orelse return error.FontConfigLoad;
        errdefer c.FcConfigDestroy(config);
        set.config = config;
        set.entries_len = 0;
        set.chain_len = 0;

        var matched_len: usize = 0;
        errdefer for (set.matched[0..matched_len]) |pattern| c.FcPatternDestroy(pattern);
        for ([_]Family{ .body, .mono }) |family| {
            const stack: []const [:0]const u8 = switch (family) {
                .body => families.body,
                .mono => families.mono,
            };
            const family_styles: []const Style = switch (family) {
                .body => &styles,
                .mono => mono_styles,
            };
            for (family_styles) |style| {
                const pattern = try match(config, try stylePattern(stack, style));
                set.matched[matched_len] = pattern;
                warnSubstituted(names[matched_len], pattern, stack);
                matched_len += 1;
            }
        }
        set.matched[matched_len] = try match(config, try familyPattern(families.emoji));
        warnSubstituted(names[matched_len], set.matched[matched_len], families.emoji);
        matched_len += 1;
        set.matched[matched_len] = try match(config, try mathPattern(families.math));
        warnSubstituted(names[matched_len], set.matched[matched_len], families.math);
        matched_len += 1;
        assert(matched_len == primaries_len);
        for (set.matched) |pattern| {
            set.entries[set.entries_len] = try entryOf(pattern);
            set.entries_len += 1;
        }
        assert(set.entries_len == primaries_len);

        set.sorted = try sort(config, try stylePattern(families.body, .regular));
        set.fillChain();
        set.logResolved();
    }

    pub fn deinit(set: *FontSet) void {
        c.FcFontSetDestroy(set.sorted);
        for (set.matched) |pattern| c.FcPatternDestroy(pattern);
        c.FcConfigDestroy(set.config);
        set.* = undefined;
    }

    pub fn len(set: *const FontSet) u16 {
        return set.entries_len;
    }

    pub fn face(set: *const FontSet, id: FaceId) Face {
        assert(id < set.entries_len);
        return set.entries[id].face;
    }

    /// The fallback chain, best first. May contain primary ids.
    pub fn fallbackChain(set: *const FontSet) []const FaceId {
        return set.chain[0..set.chain_len];
    }

    /// Whether face `id` has a glyph for `cp` (its cmap, as fontconfig cached it).
    pub fn covers(set: *const FontSet, id: FaceId, cp: u21) bool {
        assert(id < set.entries_len);
        return c.FcCharSetHasChar(set.entries[id].charset, cp) != 0;
    }

    /// Maps the sorted set to ids. Faces equal to a primary reuse its id; the rest are appended
    /// until the table is full.
    fn fillChain(set: *FontSet) void {
        assert(set.entries_len == primaries_len and set.chain_len == 0);
        const fonts = set.sorted.fonts[0..@intCast(set.sorted.nfont)];
        for (fonts, 0..) |maybe_pattern, position| {
            const pattern = maybe_pattern orelse continue;
            const entry = entryOf(pattern) catch continue; // No file or charset: not usable.
            var id = set.findPrimary(entry.face);
            if (id == null) {
                if (set.entries_len == limits.font_faces_max) {
                    log.warn("font_faces_max ({d}) reached: dropping the last {d} fallback faces", .{
                        limits.font_faces_max, fonts.len - position,
                    });
                    break;
                }
                set.entries[set.entries_len] = entry;
                id = set.entries_len;
                set.entries_len += 1;
            }
            set.chain[set.chain_len] = id.?;
            set.chain_len += 1;
        }
        // Each face appears once in a trimmed sort, so the chain is never longer than the table.
        assert(set.chain_len <= set.entries_len);
    }

    fn findPrimary(set: *const FontSet, wanted: Face) ?FaceId {
        for (set.entries[0..primaries_len], 0..) |entry, id| {
            if (entry.face.index == wanted.index and std.mem.eql(u8, entry.face.path, wanted.path)) {
                return @intCast(id);
            }
        }
        return null;
    }

    fn logResolved(set: *const FontSet) void {
        for (names, set.entries[0..primaries_len]) |name, entry| {
            log.debug("{s}: {s} (index {d})", .{ name, std.fs.path.basename(entry.face.path), entry.face.index });
        }
        log.debug("fallback chain: {d} faces, {d} distinct", .{ set.chain_len, set.entries_len });
    }
};

/// Whether `resolved` equals one of `requested` (ASCII case-insensitive).
fn familyInList(resolved: []const u8, requested: []const [:0]const u8) bool {
    for (requested) |family| {
        if (std.ascii.eqlIgnoreCase(resolved, family)) return true;
    }
    return false;
}

/// Logs when fontconfig matched `pattern` to a family outside `requested` (a substitution).
fn warnSubstituted(role: []const u8, pattern: *const c.FcPattern, requested: []const [:0]const u8) void {
    var family: [*c]c.FcChar8 = null;
    if (c.FcPatternGetString(pattern, c.FC_FAMILY, 0, &family) != c.FcResultMatch or family == null) return;
    const resolved = std.mem.span(@as([*:0]const u8, @ptrCast(family)));
    if (!familyInList(resolved, requested)) {
        log.warn("{s}: fontconfig resolved '{s}', which is not in the configured font family stack", .{ role, resolved });
    }
}

fn entryOf(pattern: *const c.FcPattern) Error!FontSet.Entry {
    var file: [*c]c.FcChar8 = null;
    if (c.FcPatternGetString(pattern, c.FC_FILE, 0, &file) != c.FcResultMatch or file == null) {
        return error.FontMatch;
    }
    var index: c_int = 0;
    if (c.FcPatternGetInteger(pattern, c.FC_INDEX, 0, &index) != c.FcResultMatch) index = 0;
    var color: c.FcBool = c.FcFalse;
    if (c.FcPatternGetBool(pattern, c.FC_COLOR, 0, &color) != c.FcResultMatch) color = c.FcFalse;
    var outline: c.FcBool = c.FcTrue;
    if (c.FcPatternGetBool(pattern, c.FC_OUTLINE, 0, &outline) != c.FcResultMatch) outline = c.FcTrue;
    var format: ?*c.FcChar8 = null;
    if (c.FcPatternGetString(pattern, c.FC_FONTFORMAT, 0, &format) != c.FcResultMatch) format = null;
    const cff = if (format) |name| std.mem.eql(u8, std.mem.span(@as([*:0]const u8, @ptrCast(name))), "CFF") else false;
    var charset: ?*c.FcCharSet = null;
    if (c.FcPatternGetCharSet(pattern, c.FC_CHARSET, 0, &charset) != c.FcResultMatch) {
        return error.FontMatch;
    }
    assert(index >= 0);
    return .{
        .face = .{
            .path = std.mem.span(@as([*:0]const u8, @ptrCast(file))),
            .index = @intCast(index),
            .color = color != c.FcFalse,
            .bitmap = outline == c.FcFalse,
            .cff = cff,
        },
        .charset = charset orelse return error.FontMatch,
    };
}

/// A pattern listing `families` in priority order. Caller owns it.
fn familyPattern(families: []const [:0]const u8) Error!*c.FcPattern {
    assert(families.len > 0);
    const pattern = c.FcPatternCreate() orelse return error.OutOfMemory;
    errdefer c.FcPatternDestroy(pattern);
    for (families) |family| {
        if (c.FcPatternAddString(pattern, c.FC_FAMILY, family.ptr) == c.FcFalse) return error.OutOfMemory;
    }
    return pattern;
}

fn stylePattern(families: []const [:0]const u8, style: Style) Error!*c.FcPattern {
    const pattern = try familyPattern(families);
    errdefer c.FcPatternDestroy(pattern);
    const weight: c_int = switch (style) {
        .regular, .italic => c.FC_WEIGHT_REGULAR,
        .bold, .bold_italic => weight_bold,
        .medium => c.FC_WEIGHT_MEDIUM,
    };
    const slant: c_int = switch (style) {
        .regular, .bold, .medium => c.FC_SLANT_ROMAN,
        .italic, .bold_italic => c.FC_SLANT_ITALIC,
    };
    if (c.FcPatternAddInteger(pattern, c.FC_WEIGHT, weight) == c.FcFalse) return error.OutOfMemory;
    if (c.FcPatternAddInteger(pattern, c.FC_SLANT, slant) == c.FcFalse) return error.OutOfMemory;
    return pattern;
}

fn mathPattern(families: []const [:0]const u8) Error!*c.FcPattern {
    const pattern = try familyPattern(families);
    errdefer c.FcPatternDestroy(pattern);
    const langs = c.FcLangSetCreate() orelse return error.OutOfMemory;
    defer c.FcLangSetDestroy(langs);
    if (c.FcLangSetAdd(langs, math_lang) == c.FcFalse) return error.OutOfMemory;
    if (c.FcPatternAddLangSet(pattern, c.FC_LANG, langs) == c.FcFalse) return error.OutOfMemory;
    return pattern;
}

/// Best match for `pattern`, which this consumes. Caller owns the result.
fn match(config: *c.FcConfig, pattern: *c.FcPattern) Error!*c.FcPattern {
    defer c.FcPatternDestroy(pattern);
    try substitute(config, pattern);
    var result: c.FcResult = c.FcResultNoMatch;
    const matched = c.FcFontMatch(config, pattern, &result) orelse return error.FontMatch;
    assert(result == c.FcResultMatch);
    return matched;
}

/// Every face in fontconfig's order for `pattern` (consumed), minus those that add no coverage.
fn sort(config: *c.FcConfig, pattern: *c.FcPattern) Error!*c.FcFontSet {
    defer c.FcPatternDestroy(pattern);
    try substitute(config, pattern);
    var result: c.FcResult = c.FcResultNoMatch;
    const sorted = c.FcFontSort(config, pattern, c.FcTrue, null, &result) orelse return error.FontMatch;
    assert(sorted.*.nfont >= 0);
    return sorted;
}

/// The two steps fontconfig requires before matching: config rules, then defaults.
fn substitute(config: *c.FcConfig, pattern: *c.FcPattern) Error!void {
    if (c.FcConfigSubstitute(config, pattern, c.FcMatchPattern) == c.FcFalse) return error.OutOfMemory;
    c.FcDefaultSubstitute(pattern);
}

// Tests run in the dev shell, where FONTCONFIG_FILE pins the font set (flake.nix).
const testing = std.testing;

fn expectFile(set: *const FontSet, id: FaceId, basename: []const u8) !void {
    try testing.expectEqualStrings(basename, std.fs.path.basename(set.face(id).path));
}

test "FontSet resolves GitHub's stacks to the pinned fonts" {
    var set: FontSet = undefined;
    try set.init();
    defer set.deinit();

    try expectFile(&set, FontSet.primaryId(.body, .regular), "NotoSans.ttf");
    try expectFile(&set, FontSet.primaryId(.body, .bold), "NotoSans.ttf");
    try expectFile(&set, FontSet.primaryId(.body, .italic), "NotoSans-Italic.ttf");
    try expectFile(&set, FontSet.primaryId(.mono, .regular), "LiberationMono-Regular.ttf");
    // The pitfall from the header comment: parsed from a string, this was the regular file.
    try expectFile(&set, FontSet.primaryId(.mono, .bold), "LiberationMono-Bold.ttf");
    try expectFile(&set, FontSet.primaryId(.mono, .bold_italic), "LiberationMono-BoldItalic.ttf");
    try expectFile(&set, FontSet.emoji_id, "NotoColorEmoji.ttf");
    try expectFile(&set, FontSet.math_id, "NewCMMath-Regular.otf");

    // Noto Sans is one variable font: bold is the SemiBold named instance, not another file.
    try testing.expectEqual(@as(u32, 0), set.face(FontSet.primaryId(.body, .regular)).index);
    try testing.expect(set.face(FontSet.primaryId(.body, .bold)).index >> 16 != 0);
    // Medium (an alert's title) is another named instance of it: Thin, ExtraLight, Light, Regular,
    // then Medium.
    try expectFile(&set, FontSet.primaryId(.body, .medium), "NotoSans.ttf");
    try testing.expectEqual(@as(u32, 5 << 16), set.face(FontSet.primaryId(.body, .medium)).index);
    try testing.expect(set.face(FontSet.emoji_id).color);
    try testing.expect(set.face(FontSet.emoji_id).bitmap);
    try testing.expect(!set.face(FontSet.primaryId(.mono, .regular)).bitmap);
    try testing.expect(!set.face(FontSet.primaryId(.body, .regular)).color);
}

test "FontSet coverage and the fallback chain" {
    var set: FontSet = undefined;
    try set.init();
    defer set.deinit();

    const body = FontSet.primaryId(.body, .regular);
    try testing.expect(set.covers(body, 'A'));
    try testing.expect(set.covers(body, 0x00E9)); // é
    try testing.expect(!set.covers(body, 0x3042)); // あ
    try testing.expect(set.covers(FontSet.emoji_id, 0x1F600)); // 😀
    try testing.expect(set.covers(FontSet.primaryId(.mono, .regular), '{'));

    // The chain starts with the body font and reaches a CJK face for あ.
    const chain = set.fallbackChain();
    try testing.expect(chain.len > 10);
    try testing.expectEqual(body, chain[0]);
    const cjk = for (chain) |id| {
        if (set.covers(id, 0x3042)) break id;
    } else return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, set.face(cjk).path, "CJK") != null);

    // Every chain entry is a valid id, and no face appears twice in the table.
    for (chain) |id| try testing.expect(id < set.len());
    for (0..set.len()) |i| for (i + 1..set.len()) |j| {
        const a = set.face(@intCast(i));
        const b = set.face(@intCast(j));
        try testing.expect(a.index != b.index or !std.mem.eql(u8, a.path, b.path));
    };
}

test "familyInList compares ASCII families case-insensitively" {
    const list: []const [:0]const u8 = &.{ "Noto Sans", "Arial" };
    try std.testing.expect(familyInList("noto sans", list));
    try std.testing.expect(familyInList("ARIAL", list));
    try std.testing.expect(!familyInList("Liberation Mono", list));
}

test "FontSet initWith resolves a custom family stack" {
    var set: FontSet = undefined;
    try set.initWith(.{ .body = &.{ "Noto Sans", "Helvetica", "Arial", "sans-serif" }, .mono = &.{ "Liberation Mono", "monospace" } });
    defer set.deinit();
    try expectFile(&set, FontSet.primaryId(.body, .regular), "NotoSans.ttf");
    try expectFile(&set, FontSet.primaryId(.mono, .regular), "LiberationMono-Regular.ttf");
}

test "FontSet initWith threads each role's family stack" {
    // Cross-role stacks: the defaults resolve body to Noto Sans and mono to Liberation Mono, so
    // only a set that actually uses `families` swaps them.
    var set: FontSet = undefined;
    try set.initWith(.{ .body = &.{"Liberation Mono"}, .mono = &.{"Noto Sans"} });
    defer set.deinit();
    try expectFile(&set, FontSet.primaryId(.body, .regular), "LiberationMono-Regular.ttf");
    try expectFile(&set, FontSet.primaryId(.mono, .regular), "NotoSans.ttf");
}
