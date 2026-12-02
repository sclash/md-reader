//! HarfBuzz wrapper (DESIGN §5): opens faces and shapes one item (one face, one script, LTR) at a
//! time. The only importer of `c_hb`; no HarfBuzz type leaves this file.
//!
//! Shaping runs at the font's design units (scale = upem), so a shaped result doesn't depend on the
//! pixel size: one cached result serves body text, headings and every zoom level, and the shape
//! cache key has no size. Layout converts with `units × size_px / upem`. HarfBuzz's own OpenType
//! functions don't hint, so advances are linear in the scale and nothing is lost.
//!
//! Language is fixed to `en` (GitHub pages are `lang="en"`), never the process locale, so renders
//! are reproducible. Direction is always LTR (bidi is a v1 non-goal).
//!
//! Fault model: a file that can't be mapped or has no glyphs at the requested index →
//! `error.FontOpen` when the face is opened. Shaping fails only when HarfBuzz can't allocate
//! (`error.ShapeFailed`) or the result doesn't fit the caller's slice (`error.TooManyGlyphs`).
//! Memory: HarfBuzz mallocs internally (ADR-005's flagged exception). The `Shaper`'s buffer is
//! pre-allocated at init for `limits.shape_item_bytes_max`, so steady-state shaping doesn't allocate.
//! Each opened face maps its file once, by the blob; FreeType (task 3) reads the same bytes through
//! `bytes`. Two faces of one file (Noto Sans regular and its SemiBold instance) map it twice; the
//! page cache shares the bytes.
//! Threads: a `Font` may be shared read-only by threads; a `Shaper` belongs to one thread.
const std = @import("std");
const limits = @import("limits");
const fonts = @import("fonts");
const c = @import("c_hb");

const assert = std.debug.assert;

pub const Error = error{ FontOpen, OutOfMemory };

pub const Font = struct {
    font: *c.hb_font_t,
    /// Kept so FreeType can rasterise from the same mapping.
    blob: *c.hb_blob_t,
    /// Design units per em: the unit of every position `shape` returns.
    upem: u32,
    /// The advance of U+0020, in design units (a quarter em if the font has no space): what a
    /// tab takes until M2 lays out tab stops (`lines.zig`).
    space_advance: i32,

    pub fn open(face: fonts.Face) Error!Font {
        const blob = c.hb_blob_create_from_file_or_fail(face.path.ptr) orelse return error.FontOpen;
        errdefer c.hb_blob_destroy(blob);
        // The low 16 bits select the face in a collection. HarfBuzz must not see the instance bits.
        const hb_face = c.hb_face_create(blob, face.index & 0xFFFF) orelse return error.OutOfMemory;
        defer c.hb_face_destroy(hb_face); // The font keeps its own reference.
        if (c.hb_face_get_glyph_count(hb_face) == 0) return error.FontOpen;
        const font = c.hb_font_create(hb_face) orelse return error.OutOfMemory;
        const instance = face.index >> 16;
        if (instance != 0) c.hb_font_set_var_named_instance(font, instance - 1);
        const upem = c.hb_face_get_upem(hb_face);
        assert(upem >= 16 and upem <= 16_384); // OpenType's range for unitsPerEm.
        c.hb_font_set_scale(font, @intCast(upem), @intCast(upem));
        var space: c.hb_codepoint_t = 0;
        const space_advance: i32 = if (c.hb_font_get_nominal_glyph(font, ' ', &space) != 0)
            c.hb_font_get_glyph_h_advance(font, space)
        else
            @intCast(upem / 4);
        return .{ .font = font, .blob = blob, .upem = upem, .space_advance = space_advance };
    }

    pub fn close(font: *Font) void {
        c.hb_font_destroy(font.font);
        c.hb_blob_destroy(font.blob);
        font.* = undefined;
    }

    /// The glyph's advance before shaping (hmtx, with HVAR for a variable instance), in design
    /// units: what `shape`'s `x_advance` is before GPOS kerning adjusts it. ≈ 10 ns (measured).
    fn nominalAdvance(font: *const Font, glyph: u32) i32 {
        return c.hb_font_get_glyph_h_advance(font.font, glyph);
    }

    /// Horizontal-layout extents in design units: OS/2 typo metrics when the font sets
    /// USE_TYPO_METRICS, else hhea (with MVAR applied to a variable font's instance). The same
    /// choice Skia makes for Chrome, so the line box (half-leading) matches GitHub's.
    pub fn extents(font: *const Font) Extents {
        var raw: c.hb_font_extents_t = undefined;
        // HarfBuzz always fills them (it synthesises from the upem when the tables lack them).
        _ = c.hb_font_get_h_extents(font.font, &raw);
        assert(raw.ascender > 0 and raw.descender <= 0);
        return .{ .ascender = raw.ascender, .descender = raw.descender, .line_gap = raw.line_gap };
    }

    /// The x-height in design units: OS/2 `sxHeight`, as Skia reports it to Chrome (for
    /// `vertical-align: middle`); HarfBuzz measures the 'x' glyph when the table lacks it.
    pub fn xHeight(font: *const Font) i32 {
        var position: c.hb_position_t = 0;
        c.hb_ot_metrics_get_position_with_fallback(font.font, c.HB_OT_METRICS_TAG_X_HEIGHT, &position);
        assert(position >= 0);
        return position;
    }

    /// The whole font file, mapped read-only. Valid until `close`.
    pub fn bytes(font: *const Font) []const u8 {
        var len: c_uint = 0;
        const data = c.hb_blob_get_data(font.blob, &len);
        assert(len > 0);
        return @as([*]const u8, @ptrCast(data))[0..len];
    }
};

/// A font's vertical metrics in design units (y up: `descender` ≤ 0).
pub const Extents = struct {
    ascender: i32,
    descender: i32,
    line_gap: i32,
};

/// One shaped glyph, in design units of its font.
pub const Glyph = struct {
    /// Glyph index in the font (not a codepoint).
    id: u32,
    /// Byte offset in the shaped text of the first character this glyph belongs to.
    cluster: u32,
    x_advance: i32,
    /// The advance before kerning (`Font.nominalAdvance`). Chrome rounds it and the kerning
    /// separately at 1× (ADR-022). Stored with the glyph so the shape cache serves it: looking it
    /// up per glyph on every layout cost 0.8–1.0 ms of a 2.7 ms README layout (user's choice, M1).
    nominal_advance: i32,
    x_offset: i32,
    y_offset: i32,
};

/// A Unicode script as HarfBuzz's ISO 15924 tag (`Latn`, `Hani`, `Zyyy` = Common, …).
pub const Script = enum(u32) {
    common = c.HB_SCRIPT_COMMON,
    inherited = c.HB_SCRIPT_INHERITED,
    unknown = c.HB_SCRIPT_UNKNOWN,
    latin = c.HB_SCRIPT_LATIN,
    han = c.HB_SCRIPT_HAN,
    hiragana = c.HB_SCRIPT_HIRAGANA,
    katakana = c.HB_SCRIPT_KATAKANA,
    bopomofo = c.HB_SCRIPT_BOPOMOFO,
    _,

    pub fn of(cp: u21) Script {
        return @enumFromInt(c.hb_unicode_script(c.hb_unicode_funcs_get_default(), cp));
    }

    /// Common and Inherited characters (spaces, punctuation, combining marks) take the script
    /// of their neighbours, so they never start a new item.
    pub fn isNeutral(script: Script) bool {
        return script == .common or script == .inherited or script == .unknown;
    }
};

pub const Shaper = struct {
    buffer: *c.hb_buffer_t,
    language: c.hb_language_t,

    pub fn init() Error!Shaper {
        const buffer = c.hb_buffer_create() orelse return error.OutOfMemory;
        errdefer c.hb_buffer_destroy(buffer);
        if (c.hb_buffer_pre_allocate(buffer, limits.shape_item_bytes_max) == 0) return error.OutOfMemory;
        const language = c.hb_language_from_string("en", -1);
        assert(language != null);
        return .{ .buffer = buffer, .language = language };
    }

    pub fn deinit(shaper: *Shaper) void {
        c.hb_buffer_destroy(shaper.buffer);
        shaper.* = undefined;
    }

    /// Shapes `text` (one item) with `font` into `out`, and returns the filled prefix. Clusters are
    /// byte offsets into `text`, in increasing order (LTR, HarfBuzz's default cluster level).
    pub fn shape(
        shaper: *Shaper,
        font: *const Font,
        script: Script,
        text: []const u8,
        out: []Glyph,
    ) error{ ShapeFailed, TooManyGlyphs }![]Glyph {
        assert(text.len > 0 and text.len <= limits.shape_item_bytes_max);
        const buffer = shaper.buffer;
        c.hb_buffer_clear_contents(buffer);
        c.hb_buffer_add_utf8(buffer, text.ptr, @intCast(text.len), 0, @intCast(text.len));
        c.hb_buffer_set_direction(buffer, c.HB_DIRECTION_LTR);
        c.hb_buffer_set_script(buffer, @intFromEnum(script));
        c.hb_buffer_set_language(buffer, shaper.language);
        c.hb_shape(font.font, buffer, null, 0);
        if (c.hb_buffer_allocation_successful(buffer) == 0) return error.ShapeFailed;

        var count: c_uint = 0;
        const infos = c.hb_buffer_get_glyph_infos(buffer, &count);
        const positions = c.hb_buffer_get_glyph_positions(buffer, &count);
        if (count > out.len) return error.TooManyGlyphs;
        for (out[0..count], infos[0..count], positions[0..count]) |*glyph, info, position| {
            assert(info.cluster < text.len);
            glyph.* = .{
                .id = info.codepoint,
                .cluster = info.cluster,
                .x_advance = position.x_advance,
                .nominal_advance = font.nominalAdvance(info.codepoint),
                .x_offset = position.x_offset,
                .y_offset = position.y_offset,
            };
        }
        return out[0..count];
    }
};

const testing = std.testing;

const TestFonts = struct {
    set: fonts.FontSet,
    shaper: Shaper,

    fn init(t: *TestFonts) !void {
        try t.set.init();
        t.shaper = try .init();
    }

    fn deinit(t: *TestFonts) void {
        t.shaper.deinit();
        t.set.deinit();
    }

    fn open(t: *TestFonts, id: fonts.FaceId) !Font {
        return Font.open(t.set.face(id));
    }

    fn width(t: *TestFonts, font: *const Font, text: []const u8) !i32 {
        var out: [64]Glyph = undefined;
        var sum: i32 = 0;
        for (try t.shaper.shape(font, Script.of(text[0]), text, &out)) |glyph| sum += glyph.x_advance;
        return sum;
    }
};

test "Shaper: Latin glyphs, clusters, kerning and the semibold instance" {
    var t: TestFonts = undefined;
    try t.init();
    defer t.deinit();
    var regular = try t.open(fonts.FontSet.primaryId(.body, .regular));
    defer regular.close();
    var bold = try t.open(fonts.FontSet.primaryId(.body, .bold));
    defer bold.close();

    var out: [16]Glyph = undefined;
    const glyphs = try t.shaper.shape(&regular, .latin, "Hello", &out);
    try testing.expectEqual(@as(usize, 5), glyphs.len);
    for (glyphs, 0..) |glyph, i| {
        try testing.expectEqual(@as(u32, @intCast(i)), glyph.cluster);
        try testing.expect(glyph.x_advance > 0 and glyph.id != 0);
    }
    try testing.expectEqual(@as(u32, 1000), regular.upem);
    // Kerning pulls V under A.
    try testing.expect(try t.width(&regular, "AV") < try t.width(&regular, "A") + try t.width(&regular, "V"));
    // The named instance is applied: SemiBold is wider than Regular (same file).
    try testing.expect(try t.width(&bold, "Hello") > try t.width(&regular, "Hello"));
    try testing.expect(regular.bytes().len > 100_000);
    // Noto Sans (pinned): ascender 1069, descender -293, no line gap.
    try testing.expectEqual(Extents{ .ascender = 1069, .descender = -293, .line_gap = 0 }, regular.extents());
}

test "Shaper: an emoji ZWJ sequence is one glyph, CJK one glyph per character" {
    var t: TestFonts = undefined;
    try t.init();
    defer t.deinit();
    var emoji = try t.open(fonts.FontSet.emoji_id);
    defer emoji.close();

    var out: [16]Glyph = undefined;
    const family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"; // 👨‍👩‍👧
    const glyphs = try t.shaper.shape(&emoji, Script.of(0x1F468), family, &out);
    try testing.expectEqual(@as(usize, 1), glyphs.len);
    try testing.expectEqual(@as(u32, 0), glyphs[0].cluster);

    const cjk_id = for (t.set.fallbackChain()) |id| {
        if (t.set.covers(id, 0x65E5)) break id;
    } else return error.TestUnexpectedResult;
    var cjk = try t.open(cjk_id);
    defer cjk.close();
    const nihongo = try t.shaper.shape(&cjk, Script.of(0x65E5), "日本語", &out);
    try testing.expectEqual(Script.han, Script.of(0x65E5));
    try testing.expectEqual(@as(usize, 3), nihongo.len);
    try testing.expectEqual(@as(u32, 3), nihongo[1].cluster); // UTF-8: 3 bytes per character.
    try testing.expectError(error.TooManyGlyphs, t.shaper.shape(&cjk, .han, "日本語", out[0..2]));
}

test "Script: neutral characters" {
    try testing.expectEqual(Script.latin, Script.of('a'));
    try testing.expect(Script.of(' ').isNeutral());
    try testing.expect(Script.of(0x0301).isNeutral()); // combining acute: inherited
    try testing.expect(!Script.of(0x3042).isNeutral());
}
