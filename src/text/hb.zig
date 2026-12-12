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
    fn nominalAdvance(font: *const Font, glyph_index: u32) i32 {
        return c.hb_font_get_glyph_h_advance(font.font, glyph_index);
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

    /// The glyph for `cp`, or 0 when the face doesn't map it.
    pub fn glyph(font: *const Font, cp: u21) u32 {
        var index: c.hb_codepoint_t = 0;
        return if (c.hb_font_get_nominal_glyph(font.font, cp, &index) != 0) index else 0;
    }

    /// A glyph's advance in design units (hmtx, before kerning).
    pub fn advance(font: *const Font, glyph_index: u32) i32 {
        return c.hb_font_get_glyph_h_advance(font.font, glyph_index);
    }

    /// A glyph's ink extents in design units (y up: `y_bearing` is the top, `height` is negative
    /// going down from it).
    pub fn glyphExtents(font: *const Font, glyph_index: u32) GlyphExtents {
        var raw: c.hb_glyph_extents_t = undefined;
        _ = c.hb_font_get_glyph_extents(font.font, glyph_index, &raw);
        return .{ .x_bearing = raw.x_bearing, .y_bearing = raw.y_bearing, .width = raw.width, .height = raw.height };
    }

    /// An OpenType MATH constant in design units (DESIGN §12). Constants the font omits are 0.
    pub fn mathConstant(font: *const Font, constant: MathConstant) i32 {
        return c.hb_ot_math_get_constant(font.font, @intFromEnum(constant));
    }

    /// The italic correction of a glyph in design units (the gap between its ink and its advance
    /// an upright neighbour or a script needs).
    pub fn mathItalicCorrection(font: *const Font, glyph_index: u32) i32 {
        return c.hb_ot_math_get_glyph_italics_correction(font.font, glyph_index);
    }

    /// Where an accent attaches over a glyph, in design units from its origin (0 when the font
    /// gives none: callers centre the accent themselves).
    pub fn mathTopAccentAttachment(font: *const Font, glyph_index: u32) i32 {
        return c.hb_ot_math_get_glyph_top_accent_attachment(font.font, glyph_index);
    }

    /// The MATH-table kerning `kern` of a glyph at `correction_height` (design units).
    pub fn mathKerning(font: *const Font, glyph_index: u32, kern: MathKern, correction_height: i32) i32 {
        return c.hb_ot_math_get_glyph_kerning(font.font, glyph_index, @intFromEnum(kern), correction_height);
    }

    /// The direction a stretchy glyph grows in: `ttb` for delimiters and radicals, `ltr` for an
    /// over/under brace. HarfBuzz queries variants and assemblies per direction.
    pub const MathDirection = enum(u8) { ttb, ltr };

    /// The font's variants of a glyph, best first, up to `out.len`; returns the filled prefix.
    /// Advances are design units. The font is scaled to its upem, so a variant's advance is its
    /// size in design units. Vertical direction: the engine stretches glyphs up and down;
    /// horizontal: left and right.
    pub fn mathVariants(font: *const Font, glyph_index: u32, direction: MathDirection, out: []MathVariant) []MathVariant {
        var count: c_uint = @intCast(out.len);
        var raw: [limits.math_variants_max]c.hb_ot_math_glyph_variant_t = undefined;
        assert(out.len <= raw.len);
        const total = c.hb_ot_math_get_glyph_variants(font.font, glyph_index, cDirection(direction), 0, &count, &raw);
        const n = @min(@as(usize, count), @min(@as(usize, total), out.len));
        for (out[0..n], raw[0..n]) |*item, variant| item.* = .{ .glyph = variant.glyph, .advance = variant.advance };
        return out[0..n];
    }

    /// The font's assembly for a glyph (the pieces a stretchy glyph is built from), or null when
    /// the font has none. Parts and the italics correction are design units.
    pub fn mathAssembly(font: *const Font, glyph_index: u32, direction: MathDirection, parts: []MathPart) ?MathAssembly {
        var count: c_uint = @intCast(parts.len);
        var raw: [limits.math_parts_max]c.hb_ot_math_glyph_part_t = undefined;
        assert(parts.len <= raw.len);
        var italics: c.hb_position_t = 0;
        const total = c.hb_ot_math_get_glyph_assembly(font.font, glyph_index, cDirection(direction), 0, &count, &raw, &italics);
        const n = @min(@as(usize, count), @min(@as(usize, total), parts.len));
        if (n == 0) return null;
        for (parts[0..n], raw[0..n]) |*item, part| item.* = .{
            .glyph = part.glyph,
            .start_connector = part.start_connector_length,
            .end_connector = part.end_connector_length,
            .full_advance = part.full_advance,
            .extender = part.flags & c.HB_OT_MATH_GLYPH_PART_FLAG_EXTENDER != 0,
        };
        return .{ .parts = parts[0..n], .italics_correction = italics };
    }

    /// The minimum overlap of two assembly parts, in design units (0 when the font doesn't say).
    pub fn mathMinConnectorOverlap(font: *const Font, direction: MathDirection) i32 {
        return c.hb_ot_math_get_min_connector_overlap(font.font, cDirection(direction));
    }

    fn cDirection(direction: MathDirection) c.hb_direction_t {
        return switch (direction) {
            .ttb => c.HB_DIRECTION_TTB,
            .ltr => c.HB_DIRECTION_LTR,
        };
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

/// A glyph's ink extents in design units (HarfBuzz's convention: y up, `height` negative below
/// the bearing).
pub const GlyphExtents = struct {
    x_bearing: i32,
    y_bearing: i32,
    width: i32,
    height: i32,
};

/// OpenType MATH constants the engine reads (DESIGN §12). Names are HarfBuzz's, in snake case.
pub const MathConstant = enum(u32) {
    script_percent_scale_down = c.HB_OT_MATH_CONSTANT_SCRIPT_PERCENT_SCALE_DOWN,
    script_script_percent_scale_down = c.HB_OT_MATH_CONSTANT_SCRIPT_SCRIPT_PERCENT_SCALE_DOWN,
    delimited_sub_formula_min_height = c.HB_OT_MATH_CONSTANT_DELIMITED_SUB_FORMULA_MIN_HEIGHT,
    display_operator_min_height = c.HB_OT_MATH_CONSTANT_DISPLAY_OPERATOR_MIN_HEIGHT,
    math_leading = c.HB_OT_MATH_CONSTANT_MATH_LEADING,
    axis_height = c.HB_OT_MATH_CONSTANT_AXIS_HEIGHT,
    accent_base_height = c.HB_OT_MATH_CONSTANT_ACCENT_BASE_HEIGHT,
    flattened_accent_base_height = c.HB_OT_MATH_CONSTANT_FLATTENED_ACCENT_BASE_HEIGHT,
    subscript_shift_down = c.HB_OT_MATH_CONSTANT_SUBSCRIPT_SHIFT_DOWN,
    subscript_top_max = c.HB_OT_MATH_CONSTANT_SUBSCRIPT_TOP_MAX,
    subscript_baseline_drop_min = c.HB_OT_MATH_CONSTANT_SUBSCRIPT_BASELINE_DROP_MIN,
    superscript_shift_up = c.HB_OT_MATH_CONSTANT_SUPERSCRIPT_SHIFT_UP,
    superscript_shift_up_cramped = c.HB_OT_MATH_CONSTANT_SUPERSCRIPT_SHIFT_UP_CRAMPED,
    superscript_bottom_min = c.HB_OT_MATH_CONSTANT_SUPERSCRIPT_BOTTOM_MIN,
    superscript_baseline_drop_max = c.HB_OT_MATH_CONSTANT_SUPERSCRIPT_BASELINE_DROP_MAX,
    sub_superscript_gap_min = c.HB_OT_MATH_CONSTANT_SUB_SUPERSCRIPT_GAP_MIN,
    superscript_bottom_max_with_subscript = c.HB_OT_MATH_CONSTANT_SUPERSCRIPT_BOTTOM_MAX_WITH_SUBSCRIPT,
    space_after_script = c.HB_OT_MATH_CONSTANT_SPACE_AFTER_SCRIPT,
    upper_limit_gap_min = c.HB_OT_MATH_CONSTANT_UPPER_LIMIT_GAP_MIN,
    upper_limit_baseline_rise_min = c.HB_OT_MATH_CONSTANT_UPPER_LIMIT_BASELINE_RISE_MIN,
    lower_limit_gap_min = c.HB_OT_MATH_CONSTANT_LOWER_LIMIT_GAP_MIN,
    lower_limit_baseline_drop_min = c.HB_OT_MATH_CONSTANT_LOWER_LIMIT_BASELINE_DROP_MIN,
    fraction_numerator_shift_up = c.HB_OT_MATH_CONSTANT_FRACTION_NUMERATOR_SHIFT_UP,
    fraction_numerator_display_style_shift_up = c.HB_OT_MATH_CONSTANT_FRACTION_NUMERATOR_DISPLAY_STYLE_SHIFT_UP,
    fraction_denominator_shift_down = c.HB_OT_MATH_CONSTANT_FRACTION_DENOMINATOR_SHIFT_DOWN,
    fraction_denominator_display_style_shift_down = c.HB_OT_MATH_CONSTANT_FRACTION_DENOMINATOR_DISPLAY_STYLE_SHIFT_DOWN,
    fraction_numerator_gap_min = c.HB_OT_MATH_CONSTANT_FRACTION_NUMERATOR_GAP_MIN,
    fraction_num_display_style_gap_min = c.HB_OT_MATH_CONSTANT_FRACTION_NUM_DISPLAY_STYLE_GAP_MIN,
    fraction_rule_thickness = c.HB_OT_MATH_CONSTANT_FRACTION_RULE_THICKNESS,
    fraction_denominator_gap_min = c.HB_OT_MATH_CONSTANT_FRACTION_DENOMINATOR_GAP_MIN,
    fraction_denom_display_style_gap_min = c.HB_OT_MATH_CONSTANT_FRACTION_DENOM_DISPLAY_STYLE_GAP_MIN,
    radical_vertical_gap = c.HB_OT_MATH_CONSTANT_RADICAL_VERTICAL_GAP,
    radical_display_style_vertical_gap = c.HB_OT_MATH_CONSTANT_RADICAL_DISPLAY_STYLE_VERTICAL_GAP,
    radical_rule_thickness = c.HB_OT_MATH_CONSTANT_RADICAL_RULE_THICKNESS,
    radical_extra_ascender = c.HB_OT_MATH_CONSTANT_RADICAL_EXTRA_ASCENDER,
    radical_kern_before_degree = c.HB_OT_MATH_CONSTANT_RADICAL_KERN_BEFORE_DEGREE,
    radical_kern_after_degree = c.HB_OT_MATH_CONSTANT_RADICAL_KERN_AFTER_DEGREE,
    radical_degree_bottom_raise_percent = c.HB_OT_MATH_CONSTANT_RADICAL_DEGREE_BOTTOM_RAISE_PERCENT,
};

/// The corner a MATH-table kern applies to (scripts against a base).
pub const MathKern = enum(u32) {
    top_right = c.HB_OT_MATH_KERN_TOP_RIGHT,
    top_left = c.HB_OT_MATH_KERN_TOP_LEFT,
    bottom_right = c.HB_OT_MATH_KERN_BOTTOM_RIGHT,
    bottom_left = c.HB_OT_MATH_KERN_BOTTOM_LEFT,
};

pub const MathVariant = struct {
    glyph: u32,
    /// Design units: the glyph's height when stretched vertically.
    advance: i32,
};

pub const MathPart = struct {
    glyph: u32,
    start_connector: i32,
    end_connector: i32,
    full_advance: i32,
    extender: bool,
};

pub const MathAssembly = struct {
    parts: []const MathPart,
    italics_correction: i32,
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
