//! TeX Appendix-G math layout (DESIGN §12). A parsed expression (`parser.zig`) becomes a box with
//! a width, a height above the baseline and a depth below it, and a flat list of items (glyphs and
//! rules) in physical 1/64 px, y down from the baseline. The constants come from the font's
//! OpenType MATH table through `text.hb`: sizes, shifts, gaps, italic corrections, stretchy
//! variants and assemblies.
//!
//! Pure and bounded: nodes and items are caller slices (`limits.math_nodes_max` /
//! `limits.math_items_max`); nothing allocates, and recursion stops at `math_depth_max`. A
//! construct 7a doesn't implement is `error.Parse`, which the caller draws as its TeX source in
//! the caution colour — never a crash and never a silently different formula.
const std = @import("std");
const limits = @import("limits");
const text = @import("text");
const parser = @import("parser.zig");
const symbols = @import("symbols.zig");

const assert = std.debug.assert;
const hb = text.hb;

pub const Error = error{ Parse, TooComplex };

pub const Item = struct {
    kind: Kind,
    /// From the expression's left edge and its baseline (y down).
    x_64: i32,
    y_64: i32,
    /// A glyph's index in the math face and the size it is drawn at.
    glyph: u32 = 0,
    size_64: u32 = 0,
    /// The Unicode codepoint a glyph was made from (0 for variants and assembly parts), for dumps.
    cp: u21 = 0,
    /// A rule's box (the fraction bar, the radical's overbar).
    width_64: i32 = 0,
    height_64: i32 = 0,
    /// A glyph's ink above and below its baseline (what centring a delimiter needs).
    ascent_64: i32 = 0,
    descent_64: i32 = 0,
    /// `\color`'s colour as 0xRRGGBBAA (0: the surrounding paint, as for every uncoloured item).
    rgb: u32 = 0,

    pub const Kind = enum(u8) { glyph, rule };
};

pub const Box = struct {
    width_64: i32,
    height_64: i32,
    depth_64: i32,
};

pub const Result = struct {
    box: Box,
    /// The expression's items in `items[start..][0..len]`.
    start: u32,
    len: u32,
};

/// Lays `tex` out at `size_64` (glyph size, physical 1/64 px). `display` selects display style
/// (centred limits, display fractions); the 1.2× display size is the caller's choice.
pub fn layout(tex: []const u8, font: *const hb.Font, size_64: u32, display: bool, nodes: []parser.Node, items: []Item) Error!Result {
    var pool: [limits.math_text_bytes_max]u8 = undefined;
    return layoutInto(tex, font, size_64, display, nodes, items, &pool);
}

/// `layout` with the caller's text pool (source + macro expansions). A caller that lays many
/// expressions out reuses one pool; the result's items are self-contained once returned.
pub fn layoutInto(tex: []const u8, font: *const hb.Font, size_64: u32, display: bool, nodes: []parser.Node, items: []Item, pool: []u8) Error!Result {
    assert(size_64 > 0 and nodes.len > 0 and items.len > 0 and pool.len >= tex.len);
    const parsed = try parser.parseInto(tex, nodes, pool);
    var engine: Engine = .{ .tex = parsed.text, .font = font, .nodes = nodes, .items = items };
    const style: Style = .{ .size_64 = size_64, .display = display, .level = .display, .alphabet = .math };
    const ref = try engine.layoutList(parsed.head, style);
    return .{ .box = .{ .width_64 = ref.width_64, .height_64 = ref.height_64, .depth_64 = ref.depth_64 }, .start = ref.start, .len = ref.len };
}

/// The size class of a style: display and text share a size; script and scriptscript come from the
/// font's `ScriptPercentScaleDown` / `ScriptScriptPercentScaleDown`.
const Level = enum(u2) { display, text, script, scriptscript };

const Style = struct {
    size_64: u32,
    level: Level,
    display: bool,
    cramped: bool = false,
    alphabet: symbols.Alphabet = .math,
};

const Ref = struct {
    start: u32,
    len: u32,
    width_64: i32,
    height_64: i32,
    depth_64: i32,
    /// The expression ends in this glyph (scripts use its italic correction), 0 otherwise.
    glyph: u32 = 0,
};

const GlyphMetrics = struct {
    advance_64: i32,
    height_64: i32,
    depth_64: i32,
    /// Ink bottom relative to the baseline, **up-positive** (negative below it). The clamped
    /// `depth_64` cannot express a glyph that lives entirely above the baseline; accents must be
    /// positioned by their ink, so they need the signed value (M7 exit review).
    ink_bottom_64: i32,
    /// Rightmost ink x relative to the glyph origin (the advance can be wider than the ink; the
    /// radical's overbar must start at the ink edge so it connects to the surd).
    ink_right_64: i32,
};

const Stretched = struct {
    start: u32,
    len: u32,
    width_64: i32,
    ascent_64: i32,
    descent_64: i32,
    /// Ink bottom relative to the emitted origin, up-positive (negative below it). A horizontal
    /// brace lives entirely above its baseline, so `descent_64` (clamped at 0) cannot place it by
    /// ink; the signed value can (ADR-080).
    ink_bottom_64: i32 = 0,
    /// Rightmost ink x of the stretched glyph or assembly.
    ink_right_64: i32 = 0,
};

/// A table column's alignment (`array`'s `l`/`c`/`r`; the other environments fix it by kind).
const Alignment = enum(u2) { center, left, right };

/// One laid-out environment cell, placed after every width and row height is known.
const CellInfo = struct {
    ref: Ref,
    row: u16,
    col: u8,
};

const Engine = struct {
    tex: []const u8,
    font: *const hb.Font,
    nodes: []parser.Node,
    items: []Item,
    count: u32 = 0,
    depth: u32 = 0,
    /// The colour `\color` set for the items being emitted (0: the default paint).
    rgb: u32 = 0,
    variants: [limits.math_variants_max]hb.MathVariant = undefined,
    parts: [limits.math_parts_max]hb.MathPart = undefined,

    fn layoutList(engine: *Engine, head: u32, style: Style) Error!Ref {
        if (engine.depth == limits.math_depth_max) return error.TooComplex;
        engine.depth += 1;
        defer engine.depth -= 1;
        const start = engine.count;
        var pen_64: i32 = 0;
        var height_64: i32 = 0;
        var depth_64: i32 = 0;
        var previous: ?symbols.Class = null;
        var previous_space = false;
        var index = head;
        while (index != parser.none) : (index = engine.nodes[index].next) {
            const node = engine.nodes[index];
            var class = classOf(engine.nodes, index);
            if (class == .bin and (previous == null or previous == .bin or previous == .op or
                previous == .rel or previous == .open or previous == .punct)) class = .ord;
            const is_space = node.kind == .space;
            if (previous) |left| {
                if (!previous_space and !is_space) {
                    const mu = symbols.spacing(left, class) orelse 0;
                    pen_64 += scaleMu(mu, style.size_64);
                }
            }
            const ref = try engine.layoutNode(index, style);
            engine.shift(ref.start, ref.len, pen_64, 0);
            pen_64 += ref.width_64;
            height_64 = @max(height_64, ref.height_64);
            depth_64 = @max(depth_64, ref.depth_64);
            previous = class;
            previous_space = is_space;
        }
        return .{
            .start = start,
            .len = engine.count - start,
            .width_64 = pen_64,
            .height_64 = height_64,
            .depth_64 = depth_64,
            .glyph = if (engine.count > start and engine.items[engine.count - 1].kind == .glyph) engine.items[engine.count - 1].glyph else 0,
        };
    }

    fn layoutNode(engine: *Engine, index: u32, style: Style) Error!Ref {
        const node = engine.nodes[index];
        return switch (node.kind) {
            .list, .group => engine.layoutList(node.a, style),
            .run => engine.layoutRun(node, style),
            .symbol => engine.layoutSymbol(node, style, classOf(engine.nodes, index) == .op),
            .fraction => engine.layoutFraction(node, style),
            .radical => engine.layoutRadical(node, style),
            .scripts => engine.layoutScripts(node, style),
            .accent => engine.layoutAccent(node, style),
            .text => engine.layoutLiteral(node, style, .upright),
            .operatorname => engine.layoutLiteral(engine.nodes[node.a], style, .upright),
            .alphabet => blk: {
                var inner = style;
                inner.alphabet = node.alphabet;
                break :blk engine.layoutList(node.a, inner);
            },
            .left_right => engine.layoutLeftRight(node, style),
            .space => .{ .start = engine.count, .len = 0, .width_64 = scaleMu(node.mu, style.size_64), .height_64 = 0, .depth_64 = 0 },
            .table => engine.layoutTable(node, style),
            .row, .cell => engine.layoutList(node.a, style),
            .frame => engine.layoutFrame(node, style),
            .stack => engine.layoutStack(node, style),
            .brace => engine.layoutBrace(node, style),
            .color => engine.layoutColor(node, style),
        };
    }

    fn layoutRun(engine: *Engine, node: parser.Node, style: Style) Error!Ref {
        const start = engine.count;
        var pen_64: i32 = 0;
        var height_64: i32 = 0;
        var depth_64: i32 = 0;
        var last_glyph: u32 = 0;
        var pos: usize = @intCast(node.text_start);
        const end: usize = pos + node.text_len;
        while (pos < end) {
            const len = std.unicode.utf8ByteSequenceLength(engine.tex[pos]) catch return error.Parse;
            if (pos + len > end) return error.Parse;
            const raw = std.unicode.utf8Decode(engine.tex[pos..][0..len]) catch return error.Parse;
            const cp = symbols.applyAlphabet(style.alphabet, raw);
            const metrics = try engine.pushGlyph(cp, style.size_64, pen_64, 0);
            if (engine.count > start) last_glyph = engine.items[engine.count - 1].glyph;
            pen_64 += metrics.advance_64;
            height_64 = @max(height_64, metrics.height_64);
            depth_64 = @max(depth_64, metrics.depth_64);
            pos += len;
        }
        return .{ .start = start, .len = engine.count - start, .width_64 = pen_64, .height_64 = height_64, .depth_64 = depth_64, .glyph = last_glyph };
    }

    fn layoutSymbol(engine: *Engine, node: parser.Node, style: Style, is_op: bool) Error!Ref {
        const start = engine.count;
        var glyph = engine.font.glyph(node.cp);
        // A large operator has a display-size variant (Latin Modern Math: the integral is 2×, the
        // sum 1.4×). TeX draws the display form in display style; the size variants are sorted
        // smallest first, so the last non-base one is the display form.
        if (is_op and style.display and glyph != 0) {
            const variants = engine.font.mathVariants(glyph, .ttb, &engine.variants);
            if (variants.len > 0 and variants[variants.len - 1].glyph != glyph) glyph = variants[variants.len - 1].glyph;
        }
        if (glyph == 0) return .{ .start = start, .len = 0, .width_64 = 0, .height_64 = 0, .depth_64 = 0 };
        const metrics = try engine.pushGlyphId(glyph, style.size_64, 0, 0);
        engine.items[start].cp = node.cp;
        const len = engine.count - start;
        return .{ .start = start, .len = len, .width_64 = metrics.advance_64, .height_64 = metrics.height_64, .depth_64 = metrics.depth_64, .glyph = if (len == 1) engine.items[start].glyph else 0 };
    }

    fn layoutFraction(engine: *Engine, node: parser.Node, style: Style) Error!Ref {
        const start = engine.count;
        const numerator_style = engine.fractionStyle(style, false);
        const denominator_style = engine.fractionStyle(style, true);
        const numerator = try engine.layoutList(node.a, numerator_style);
        const denominator = try engine.layoutList(node.b, denominator_style);
        const thickness_64 = @max(engine.constant(.fraction_rule_thickness, style.size_64), 1);
        const axis_64 = engine.constant(.axis_height, style.size_64);
        const padding_64 = scaleMu(1, style.size_64);
        const width_64 = @max(numerator.width_64, denominator.width_64) + 2 * padding_64;
        const shift_up = if (style.display) engine.constant(.fraction_numerator_display_style_shift_up, style.size_64) else engine.constant(.fraction_numerator_shift_up, style.size_64);
        const shift_down = if (style.display) engine.constant(.fraction_denominator_display_style_shift_down, style.size_64) else engine.constant(.fraction_denominator_shift_down, style.size_64);
        const num_gap = if (style.display) engine.constant(.fraction_num_display_style_gap_min, style.size_64) else engine.constant(.fraction_numerator_gap_min, style.size_64);
        const den_gap = if (style.display) engine.constant(.fraction_denom_display_style_gap_min, style.size_64) else engine.constant(.fraction_denominator_gap_min, style.size_64);
        // The rule is on the axis; each side is at least its shift up/down and clear of the rule.
        const bar_y_64 = -axis_64;
        const numerator_y_64 = @min(-shift_up, bar_y_64 - @divTrunc(thickness_64, 2) - num_gap - numerator.depth_64);
        const denominator_y_64 = @max(shift_down, bar_y_64 + @divTrunc(thickness_64, 2) + den_gap + denominator.height_64);
        engine.shift(numerator.start, numerator.len, @divTrunc(width_64 - numerator.width_64, 2), numerator_y_64);
        engine.shift(denominator.start, denominator.len, @divTrunc(width_64 - denominator.width_64, 2), denominator_y_64);
        try engine.pushRule(padding_64, bar_y_64 - @divTrunc(thickness_64, 2), width_64 - 2 * padding_64, thickness_64);
        return .{
            .start = start,
            .len = engine.count - start,
            .width_64 = width_64,
            .height_64 = @max(-(numerator_y_64 - numerator.height_64), 0),
            .depth_64 = @max(denominator_y_64 + denominator.depth_64, 0),
        };
    }

    fn layoutRadical(engine: *Engine, node: parser.Node, style: Style) Error!Ref {
        const start = engine.count;
        const radicand = try engine.layoutList(node.a, style);
        const gap_font = if (style.display) engine.constant(.radical_display_style_vertical_gap, style.size_64) else engine.constant(.radical_vertical_gap, style.size_64);
        // The OpenType gap is measured to the radicand's box; NewCM's short glyphs (`2`, `x`) have
        // no top bearing, so the bar lands only 2–3 px above the ink, while MathJax's newcm SVG face
        // leaves 5–6 px (the svg digits' bearing). Add 0.17 em of visual bearing: the bar then sits
        // 6 px above a digit, 5 px above a math italic x and 3 px above a superscript, matching the
        // reference within 1 px and putting a root index back in the surd's crook (ADR-081).
        const bearing = @divTrunc(@as(i32, @intCast(style.size_64)) * 17, 100);
        const gap = gap_font + bearing;
        const thickness = @max(engine.constant(.radical_rule_thickness, style.size_64), 1);
        // The surd must be tall enough to reach below a descender, so the stretch target includes the
        // radicand depth; the overbar, however, sits `gap` above the radicand's height only. Placing
        // the bar at the stretch target pushed it up by the depth (y²'s tail) (ADR-080).
        const target = radicand.height_64 + radicand.depth_64 + gap + thickness;
        const rule_top_64 = radicand.height_64 + gap + thickness;
        const radical = try engine.stretchVertical(0x221A, target, style.size_64);
        const degree: Ref = if (node.b != parser.none)
            try engine.layoutList(node.b, engine.scriptStyle(style, false))
        else
            emptyRef(engine.count);
        const height_64 = rule_top_64;
        // The radical's ink top meets the overbar's top; its baseline follows from its ascent.
        const radical_y = -height_64 + radical.ascent_64;
        engine.shift(radical.start, radical.len, 0, radical_y);
        const body_x = radical.width_64 + scaleMu(1, style.size_64);
        engine.shift(radicand.start, radicand.len, body_x, 0);
        // MathJax's mroot puts the index at the root's left edge (it sits in the surd's upper-left
        // crook, not wholly to its left); placing it at `-width` left it outside the box and too
        // far left (ADR-080). It also sits 2 px higher than the half-em rule: with the newcm
        // OpenType face the n otherwise lands level with the radicand's x and crowds its top
        // (ADR-081).
        const degree_x = @as(i32, @intCast(style.size_64 / 8));
        const degree_y = -height_64 + @as(i32, @intCast(style.size_64 / 2)) + @as(i32, @intCast(style.size_64 / 16)) - @as(i32, @intCast(style.size_64 / 10));
        engine.shift(degree.start, degree.len, degree_x, degree_y);
        // The surd's advance is wider than its ink, so starting the overbar at the advance leaves
        // a visible gap; MathJax's surd, bar and radicand are one connected component. Start at
        // the ink edge instead (ADR-080).
        const rule_end_64 = body_x + radicand.width_64;
        const rule_x_64 = if (radical.ink_right_64 > 0 and radical.ink_right_64 < rule_end_64) radical.ink_right_64 else body_x;
        try engine.pushRule(rule_x_64, -height_64, @max(rule_end_64 - rule_x_64, 1), thickness);
        return .{
            .start = start,
            .len = engine.count - start,
            .width_64 = body_x + radicand.width_64,
            .height_64 = height_64,
            .depth_64 = @max(radicand.depth_64, radical.descent_64 + radical_y),
        };
    }

    fn layoutScripts(engine: *Engine, node: parser.Node, style: Style) Error!Ref {
        const start = engine.count;
        const base: Ref = if (node.a == parser.none) emptyRef(engine.count) else try engine.layoutNode(node.a, style);
        const base_class = if (node.a == parser.none) symbols.Class.ord else classOf(engine.nodes, node.a);
        const base_limits = node.a != parser.none and limitsOf(engine.nodes, node.a);
        // TeX centres an `\overbrace`/`\underbrace` label over/under the brace in every style, not
        // as a side script; the brace is not an operator atom, so it needs this case (ADR-080).
        const is_brace = node.a != parser.none and engine.nodes[node.a].kind == .brace;
        const stacked = is_brace or (base_class == .op and base_limits and style.display);
        const sup: Ref = if (node.b != parser.none) try engine.layoutList(node.b, engine.scriptStyle(style, style.cramped)) else emptyRef(engine.count);
        const sub: Ref = if (node.c != parser.none) try engine.layoutList(node.c, engine.scriptStyle(style, true)) else emptyRef(engine.count);
        if (stacked) return engine.stackLimits(start, base, sup, sub, style);
        const correction = if (base.glyph != 0 and base_class != .op) engine.scaled(engine.font.mathItalicCorrection(base.glyph), style.size_64) else 0;
        // MathJax's msubsup for a single-character base puts the subscript at
        // `advance - italic correction` and the superscript at
        // `advance + 0.05 * italic correction + 0.05 em` (`getAdjustedIc`), not both at the
        // advance: an operator's limits tuck the sub under the glyph's overhang.
        const italic: i32 = if (base_class == .op and base.glyph != 0)
            engine.scaled(engine.font.mathItalicCorrection(base.glyph), style.size_64)
        else
            0;
        const sup_x = if (italic != 0)
            base.width_64 + @divTrunc(italic, 20) + @divTrunc(@as(i32, @intCast(style.size_64)), 20)
        else
            base.width_64 + correction;
        const sub_x = if (italic != 0) base.width_64 - @min(italic, @divTrunc(@as(i32, @intCast(style.size_64)), 3)) else base.width_64 + correction;
        const after_script = engine.constant(.space_after_script, style.size_64);
        const script_end = @max(sup_x + sup.width_64, sub_x + sub.width_64);
        const sup_shift = @max(
            engine.constant(if (style.cramped) .superscript_shift_up_cramped else .superscript_shift_up, style.size_64),
            base.height_64 - engine.constant(.superscript_baseline_drop_max, style.size_64),
        );
        var sub_shift = @max(
            engine.constant(.subscript_shift_down, style.size_64),
            base.depth_64 + engine.constant(.subscript_baseline_drop_min, style.size_64),
        );
        if (sup.len > 0 and sub.len > 0) {
            const gap_min = engine.constant(.sub_superscript_gap_min, style.size_64);
            const overlap = (sub_shift - sub.height_64) - (-sup_shift + sup.depth_64);
            if (overlap < gap_min) sub_shift += gap_min - overlap;
        }
        engine.shift(base.start, base.len, 0, 0);
        engine.shift(sup.start, sup.len, sup_x, -sup_shift);
        engine.shift(sub.start, sub.len, sub_x, sub_shift);
        return .{
            .start = start,
            .len = engine.count - start,
            .width_64 = @max(base.width_64, script_end) + after_script,
            // Only a script that exists contributes its side: a superscript-only node used to
            // report the unused subscript shift as depth (a phantom 0.25 em under `\boxed{E=mc^2}`).
            .height_64 = if (sup.len > 0) @max(base.height_64, sup_shift + sup.height_64) else base.height_64,
            .depth_64 = if (sub.len > 0) @max(base.depth_64, sub_shift + sub.depth_64) else base.depth_64,
        };
    }

    fn stackLimits(engine: *Engine, start: u32, base: Ref, sup: Ref, sub: Ref, style: Style) Error!Ref {
        const width_64 = @max(base.width_64, @max(sup.width_64, sub.width_64));
        engine.shift(base.start, base.len, @divTrunc(width_64 - base.width_64, 2), 0);
        var height_64 = base.height_64;
        var depth_64 = base.depth_64;
        if (sup.len > 0) {
            const shift_up = @max(
                engine.constant(.upper_limit_baseline_rise_min, style.size_64),
                base.height_64 + engine.constant(.upper_limit_gap_min, style.size_64) + sup.depth_64,
            );
            engine.shift(sup.start, sup.len, @divTrunc(width_64 - sup.width_64, 2), -shift_up);
            height_64 = @max(height_64, shift_up + sup.height_64);
        }
        if (sub.len > 0) {
            const shift_down = @max(
                engine.constant(.lower_limit_baseline_drop_min, style.size_64),
                base.depth_64 + engine.constant(.lower_limit_gap_min, style.size_64) + sub.height_64,
            );
            engine.shift(sub.start, sub.len, @divTrunc(width_64 - sub.width_64, 2), shift_down);
            depth_64 = @max(depth_64, shift_down + sub.depth_64);
        }
        return .{ .start = start, .len = engine.count - start, .width_64 = width_64, .height_64 = height_64, .depth_64 = depth_64 };
    }

    fn layoutAccent(engine: *Engine, node: parser.Node, style: Style) Error!Ref {
        const start = engine.count;
        const base = try engine.layoutList(node.a, style);
        const accent = try engine.pushGlyph(node.cp, style.size_64, 0, 0);
        const gap: i32 = @intCast(@max(style.size_64 / 10, 1));
        var accent_x = @divTrunc(base.width_64 - accent.advance_64, 2);
        if (base.glyph != 0) {
            const attachment = engine.scaled(engine.font.mathTopAccentAttachment(base.glyph), style.size_64);
            if (attachment != 0) accent_x = attachment - @divTrunc(accent.advance_64, 2);
        }
        const accent_y = -(base.height_64 + gap) + accent.ink_bottom_64;
        engine.shift(engine.count - 1, 1, accent_x, accent_y);
        return .{
            .start = start,
            .len = engine.count - start,
            .width_64 = @max(base.width_64, accent.advance_64),
            .height_64 = @max(base.height_64, -accent_y + accent.height_64),
            .depth_64 = base.depth_64,
        };
    }

    /// `\text`/`\operatorname`: literal characters, escapes resolved, spaces drawn.
    fn layoutLiteral(engine: *Engine, node: parser.Node, style: Style, alphabet: symbols.Alphabet) Error!Ref {
        const start = engine.count;
        var pen_64: i32 = 0;
        var height_64: i32 = 0;
        var depth_64: i32 = 0;
        var pos: usize = @intCast(node.text_start);
        const end: usize = pos + node.text_len;
        while (pos < end) {
            var cp: u21 = undefined;
            if (engine.tex[pos] == '\\' and pos + 1 < end) pos += 1;
            const len = std.unicode.utf8ByteSequenceLength(engine.tex[pos]) catch return error.Parse;
            if (pos + len > end) return error.Parse;
            cp = std.unicode.utf8Decode(engine.tex[pos..][0..len]) catch return error.Parse;
            pos += len;
            const mapped = if (cp == ' ') 0x00A0 else symbols.applyAlphabet(alphabet, cp);
            const metrics = try engine.pushGlyph(mapped, style.size_64, pen_64, 0);
            pen_64 += metrics.advance_64;
            height_64 = @max(height_64, metrics.height_64);
            depth_64 = @max(depth_64, metrics.depth_64);
        }
        return .{ .start = start, .len = engine.count - start, .width_64 = pen_64, .height_64 = height_64, .depth_64 = depth_64 };
    }

    fn layoutLeftRight(engine: *Engine, node: parser.Node, style: Style) Error!Ref {
        const start = engine.count;
        const body = try engine.layoutList(node.a, style);
        if (node.cp == 0 and node.cp2 == 0) {
            return .{ .start = start, .len = engine.count - start, .width_64 = body.width_64, .height_64 = body.height_64, .depth_64 = body.depth_64 };
        }
        const gap: i32 = @intCast(@max(style.size_64 / 10, 1)); // TeX's delimiter shortfall (≈ 0.1 em)
        const min_height = engine.constant(.delimited_sub_formula_min_height, style.size_64);
        const target = @max(body.height_64 + body.depth_64 + gap, min_height);
        const open: Stretched = if (node.cp != 0)
            try engine.stretchVertical(node.cp, target, style.size_64)
        else
            .{ .start = engine.count, .len = 0, .width_64 = 0, .ascent_64 = 0, .descent_64 = 0 };
        const body_x = open.width_64;
        engine.shift(body.start, body.len, body_x, 0);
        const close: Stretched = if (node.cp2 != 0)
            try engine.stretchVertical(node.cp2, target, style.size_64)
        else
            .{ .start = engine.count, .len = 0, .width_64 = 0, .ascent_64 = 0, .descent_64 = 0 };
        engine.shift(close.start, close.len, body_x + body.width_64, 0);
        // Both delimiters centre their ink on the math axis (TeX's `\left…\right`).
        const axis = engine.constant(.axis_height, style.size_64);
        const top_glyph = @min(-open.ascent_64, -close.ascent_64);
        const bottom_glyph = @max(open.descent_64, close.descent_64);
        const center_shift = -axis - @divTrunc(top_glyph + bottom_glyph, 2);
        engine.shift(open.start, open.len, 0, center_shift);
        engine.shift(close.start, close.len, 0, center_shift);
        return .{
            .start = start,
            .len = engine.count - start,
            .width_64 = body_x + body.width_64 + close.width_64,
            .height_64 = @max(body.height_64, -(top_glyph + center_shift)),
            .depth_64 = @max(body.depth_64, bottom_glyph + center_shift),
        };
    }

    /// An environment (`matrix`, `cases`, `aligned`, `gathered`, `array`): cells laid out first,
    /// then placed on a shared grid of column widths and row baselines and centred on the axis.
    /// Two passes of cells would double nested work, so the laid-out cells are kept in a bounded
    /// local array and moved once the grid is known.
    fn layoutTable(engine: *Engine, node: parser.Node, style: Style) Error!Ref {
        const start = engine.count;
        var columns: u32 = 0;
        var rows: u32 = 0;
        var row = node.a;
        while (row != parser.none) : (row = engine.nodes[row].next) {
            var cells: u32 = 0;
            var cell = engine.nodes[row].a;
            while (cell != parser.none) : (cell = engine.nodes[cell].next) cells += 1;
            if (cells > limits.math_env_columns_max) return error.TooComplex;
            columns = @max(columns, cells);
            rows += 1;
        }
        if (columns == 0 or rows == 0) return emptyRef(engine.count);
        if (rows > limits.math_env_cells_max or rows * columns > limits.math_env_cells_max) return error.TooComplex;

        var alignments: [limits.math_env_columns_max]Alignment = undefined;
        var bar_before: [limits.math_env_columns_max]bool = undefined;
        var init_index: usize = 0;
        while (init_index < alignments.len) : (init_index += 1) {
            alignments[init_index] = .center;
            bar_before[init_index] = false;
        }
        var bar_after = false;
        switch (node.env) {
            .aligned => for (0..columns) |column| {
                alignments[@intCast(column)] = if (column % 2 == 0) .right else .left;
            },
            .cases => for (0..columns) |column| {
                alignments[@intCast(column)] = .left;
            },
            .array => {
                const spec = engine.tex[node.text_start..][0..node.text_len];
                var column: u32 = 0;
                var pending_bar = false;
                for (spec) |byte| switch (byte) {
                    ' ', '\t', '\r', '\n' => {},
                    '|' => pending_bar = true,
                    'l', 'c', 'r' => {
                        if (column == columns) return error.Parse; // more entries than cells
                        if (column < columns) bar_before[@intCast(column)] = pending_bar;
                        alignments[@intCast(column)] = switch (byte) {
                            'l' => .left,
                            'r' => .right,
                            else => .center,
                        };
                        pending_bar = false;
                        column += 1;
                    },
                    else => return error.Parse,
                };
                if (column != columns) return error.Parse;
                bar_after = pending_bar;
            },
            else => {},
        }

        var cells: [limits.math_env_cells_max]CellInfo = undefined;
        var cell_count: u32 = 0;
        var column_width: [limits.math_env_columns_max]i32 = undefined;
        var row_height: [limits.math_env_cells_max]i32 = undefined;
        var row_depth: [limits.math_env_cells_max]i32 = undefined;
        @memset(&column_width, 0);
        @memset(&row_height, 0);
        @memset(&row_depth, 0);
        var row_index: u32 = 0;
        // TeX sets array cells in text style: display-style fractions and limits do not apply
        // inside a matrix, only to the expression around it.
        var cell_style = style;
        cell_style.display = false;
        if (cell_style.level == .display) cell_style.level = .text;
        row = node.a;
        while (row != parser.none) : (row = engine.nodes[row].next) {
            var cell = engine.nodes[row].a;
            var column: u32 = 0;
            while (cell != parser.none) : (cell = engine.nodes[cell].next) {
                if (cell_count == cells.len) return error.TooComplex;
                const ref = try engine.layoutList(engine.nodes[cell].a, cell_style);
                const row_slot: usize = @intCast(row_index);
                const column_slot: usize = @intCast(column);
                cells[@intCast(cell_count)] = .{ .ref = ref, .row = @intCast(row_index), .col = @intCast(column) };
                cell_count += 1;
                column_width[column_slot] = @max(column_width[column_slot], ref.width_64);
                row_height[row_slot] = @max(row_height[row_slot], ref.height_64);
                row_depth[row_slot] = @max(row_depth[row_slot], ref.depth_64);
                column += 1;
            }
            row_index += 1;
        }

        // MathJax's mtable has no outer padding: only a gap between columns, with a table's
        // delimiters and the neighbouring math sitting against the first and last column. TeX's
        // `\arraycolsep` edges made every table ~16 px too wide, and pushed `\qquad` gaps out.
        // `aligned`'s `&` is an alignment point, not a column separator: its two halves are one
        // relation apart (5 mu), not a full em (the old 1 em left a 22 px hole before `=`).
        const size: i32 = @intCast(style.size_64);
        const column_gap = switch (node.env) {
            .aligned => scaleMu(5, style.size_64),
            .gathered => 0,
            else => @max(size, 1),
        };
        var column_x: [limits.math_env_columns_max]i32 = undefined;
        @memset(&column_x, 0);
        var pen_64: i32 = 0;
        for (0..columns) |column| {
            const index: usize = @intCast(column);
            if (index > 0) pen_64 += column_gap;
            column_x[index] = pen_64;
            pen_64 += column_width[index];
        }
        const width_64 = pen_64;

        // MathJax's mtable puts matrix baselines 1.4 em apart (its SVG's `mtr` transforms are
        // ±700/1000 em) but `cases` rows 1.2 em apart (±600/1000 em); TeX's arrays use
        // \baselineskip, and a row taller than the pitch pushes the next by \lineskip. The old
        // 0.2 em gap made every matrix ~25 % shorter than the reference.
        const baseline_numerator: i32 = if (node.env == .cases) 6 else 7;
        const baseline_skip = @max(@divTrunc(size * baseline_numerator, 5), 1);
        const line_skip = @max(@divTrunc(size, 96), 1);
        var baseline: [limits.math_env_cells_max]i32 = undefined;
        @memset(&baseline, 0);
        var previous_baseline: i32 = 0;
        var previous_depth: i32 = 0;
        for (0..rows) |index| {
            const slot: usize = @intCast(index);
            if (index == 0) {
                baseline[slot] = row_height[slot];
            } else {
                const pitch = @max(baseline_skip, previous_depth + row_height[slot] + line_skip);
                baseline[slot] = previous_baseline + pitch;
            }
            previous_baseline = baseline[slot];
            previous_depth = row_depth[slot];
        }
        const body_height_64 = if (rows == 0) 0 else previous_baseline + previous_depth;

        for (cells[0..@intCast(cell_count)]) |cell| {
            const column: usize = cell.col;
            const ref = cell.ref;
            var dx = column_x[column];
            dx += switch (alignments[column]) {
                .center => @divTrunc(column_width[column] - ref.width_64, 2),
                .right => column_width[column] - ref.width_64,
                .left => 0,
            };
            engine.shift(ref.start, ref.len, dx, baseline[cell.row]);
        }
        const thickness = @max(@divTrunc(size, 30), 1); // \arrayrulewidth: 0.4 pt = 0.533 px at 96 dpi
        if (node.env == .array) {
            for (0..columns) |column| {
                const slot: usize = @intCast(column);
                if (bar_before[slot]) {
                    const bar_x: i32 = if (slot == 0) 0 else column_x[slot] - @divTrunc(column_gap, 2);
                    try engine.pushRule(bar_x, 0, thickness, body_height_64);
                }
            }
            if (bar_after) try engine.pushRule(@max(width_64 - thickness, 0), 0, thickness, body_height_64);
        }

        // Centre the grid on the math axis, as TeX's \vcenter does.
        const axis_64 = engine.constant(.axis_height, style.size_64);
        const dy = -axis_64 - @divTrunc(body_height_64, 2);
        engine.shift(start, engine.count - start, 0, dy);
        const body: Ref = .{
            .start = start,
            .len = engine.count - start,
            .width_64 = width_64,
            .height_64 = @max(@divTrunc(body_height_64, 2) + axis_64, 0),
            .depth_64 = @max(body_height_64 - @divTrunc(body_height_64, 2) - axis_64, 0),
        };
        const delimiters: struct { open: u21, close: u21 } = switch (node.env) {
            .pmatrix => .{ .open = '(', .close = ')' },
            .bmatrix => .{ .open = '[', .close = ']' },
            .bmatrix_double => .{ .open = '{', .close = '}' },
            .vmatrix => .{ .open = '|', .close = '|' },
            .vmatrix_double => .{ .open = 0x2016, .close = 0x2016 },
            .cases => .{ .open = '{', .close = 0 },
            else => .{ .open = 0, .close = 0 },
        };
        return engine.wrapDelimiters(start, body, delimiters.open, delimiters.close, style);
    }

    /// Delimiters stretched around a body (the shared part of `\left…\right` and the matrix-like
    /// environments), both centred on the math axis.
    fn wrapDelimiters(engine: *Engine, start: u32, body: Ref, open_cp: u21, close_cp: u21, style: Style) Error!Ref {
        if (open_cp == 0 and close_cp == 0) {
            return .{ .start = start, .len = body.len, .width_64 = body.width_64, .height_64 = body.height_64, .depth_64 = body.depth_64 };
        }
        const gap: i32 = @intCast(@max(style.size_64 / 10, 1)); // TeX's delimiter shortfall (≈ 0.1 em)
        const target = @max(body.height_64 + body.depth_64 + gap, engine.constant(.delimited_sub_formula_min_height, style.size_64));
        const open: Stretched = if (open_cp != 0)
            try engine.stretchVertical(open_cp, target, style.size_64)
        else
            .{ .start = engine.count, .len = 0, .width_64 = 0, .ascent_64 = 0, .descent_64 = 0 };
        const body_x = open.width_64;
        engine.shift(body.start, body.len, body_x, 0);
        const close: Stretched = if (close_cp != 0)
            try engine.stretchVertical(close_cp, target, style.size_64)
        else
            .{ .start = engine.count, .len = 0, .width_64 = 0, .ascent_64 = 0, .descent_64 = 0 };
        engine.shift(close.start, close.len, body_x + body.width_64, 0);
        const axis = engine.constant(.axis_height, style.size_64);
        const top_glyph = @min(-open.ascent_64, -close.ascent_64);
        const bottom_glyph = @max(open.descent_64, close.descent_64);
        const center_shift = -axis - @divTrunc(top_glyph + bottom_glyph, 2);
        engine.shift(open.start, open.len, 0, center_shift);
        engine.shift(close.start, close.len, 0, center_shift);
        return .{
            .start = start,
            .len = engine.count - start,
            .width_64 = body_x + body.width_64 + close.width_64,
            .height_64 = @max(body.height_64, -(top_glyph + center_shift)),
            .depth_64 = @max(body.depth_64, bottom_glyph + center_shift),
        };
    }

    /// `\boxed{…}`: TeX's `\fbox` around the body (3 pt padding, 0.4 pt rules).
    fn layoutFrame(engine: *Engine, node: parser.Node, style: Style) Error!Ref {
        const start = engine.count;
        const body = try engine.layoutList(node.a, style);
        const size: i32 = @intCast(style.size_64);
        const padding = @max(@divTrunc(size * 3, 12), 1); // 3 pt
        const thickness = @max(@divTrunc(size, 30), 1); // 0.4 pt = 0.533 px at 96 dpi
        const width_64 = body.width_64 + 2 * (padding + thickness);
        const inner_height = body.height_64 + body.depth_64 + 2 * padding;
        engine.shift(body.start, body.len, padding + thickness, 0);
        try engine.pushRule(0, -(body.height_64 + padding + thickness), width_64, thickness);
        try engine.pushRule(0, body.depth_64 + padding, width_64, thickness);
        try engine.pushRule(0, -(body.height_64 + padding), thickness, inner_height);
        try engine.pushRule(width_64 - thickness, -(body.height_64 + padding), thickness, inner_height);
        return .{
            .start = start,
            .len = engine.count - start,
            .width_64 = width_64,
            .height_64 = body.height_64 + padding + thickness,
            .depth_64 = body.depth_64 + padding + thickness,
        };
    }

    /// `\stackrel{top}{bottom}`: the top centred over the bottom, like a limit.
    fn layoutStack(engine: *Engine, node: parser.Node, style: Style) Error!Ref {
        const start = engine.count;
        const top = try engine.layoutList(node.a, style);
        const bottom = try engine.layoutList(node.b, style);
        const width_64 = @max(top.width_64, bottom.width_64);
        const gap: i32 = @intCast(@max(style.size_64 / 10, 1));
        const top_y = -(bottom.height_64 + gap + top.depth_64);
        engine.shift(top.start, top.len, @divTrunc(width_64 - top.width_64, 2), top_y);
        engine.shift(bottom.start, bottom.len, @divTrunc(width_64 - bottom.width_64, 2), 0);
        return .{
            .start = start,
            .len = engine.count - start,
            .width_64 = width_64,
            .height_64 = @max(bottom.height_64 + gap + top.height_64, 0),
            .depth_64 = bottom.depth_64,
        };
    }

    /// `\overbrace`/`\underbrace`: a horizontally stretched brace over or under the body.
    fn layoutBrace(engine: *Engine, node: parser.Node, style: Style) Error!Ref {
        const start = engine.count;
        const body = try engine.layoutList(node.a, style);
        const brace = try engine.stretchHorizontal(node.cp, body.width_64, style.size_64);
        const gap: i32 = @intCast(@max(style.size_64 / 10, 1));
        const under = node.cp == 0x23DF;
        // An overbrace's ink lives above its own baseline (`descent` is 0), so place it by its
        // signed ink bottom, as with accents; an underbrace is placed by its ink top (ascent).
        const y_64: i32 = if (under)
            body.depth_64 + gap + brace.ascent_64
        else
            -(body.height_64 + gap) + brace.ink_bottom_64;
        engine.shift(brace.start, brace.len, @divTrunc(body.width_64 - brace.width_64, 2), y_64);
        return .{
            .start = start,
            .len = engine.count - start,
            .width_64 = @max(body.width_64, brace.width_64),
            .height_64 = if (under) body.height_64 else @max(-y_64 + brace.ascent_64, body.height_64),
            .depth_64 = if (under) @max(y_64 + brace.descent_64, body.depth_64) else body.depth_64,
        };
    }

    fn layoutColor(engine: *Engine, node: parser.Node, style: Style) Error!Ref {
        if (node.a == parser.none) return emptyRef(engine.count); // a switch that coloured nothing
        const saved = engine.rgb;
        engine.rgb = node.rgb;
        defer engine.rgb = saved;
        return engine.layoutList(node.a, style);
    }

    /// A vertically stretched glyph (a delimiter or the radical): the smallest variant tall
    /// enough, else an assembly of extenders, else the base glyph.
    fn stretchVertical(engine: *Engine, cp: u21, target_64: i32, size_64: u32) Error!Stretched {
        const base = engine.font.glyph(cp);
        if (base == 0) return .{ .start = engine.count, .len = 0, .width_64 = 0, .ascent_64 = 0, .descent_64 = 0 };
        const variants = engine.font.mathVariants(base, .ttb, &engine.variants);
        var chosen: u32 = base;
        var chosen_advance = engine.scaled(engine.font.advance(base), size_64);
        if (chosen_advance < target_64) {
            for (variants) |variant| {
                const advance = engine.scaled(variant.advance, size_64);
                if (advance >= target_64) {
                    chosen = variant.glyph;
                    chosen_advance = advance;
                    break;
                }
                if (advance > chosen_advance) {
                    chosen = variant.glyph;
                    chosen_advance = advance;
                }
            }
        }
        if (chosen_advance < target_64) {
            if (engine.font.mathAssembly(base, .ttb, &engine.parts)) |assembly| {
                return engine.layoutAssembly(assembly, target_64, size_64);
            }
        }
        const start = engine.count;
        const metrics = try engine.pushGlyphId(chosen, size_64, 0, 0);
        return .{ .start = start, .len = engine.count - start, .width_64 = metrics.advance_64, .ascent_64 = metrics.height_64, .descent_64 = metrics.depth_64, .ink_bottom_64 = metrics.ink_bottom_64, .ink_right_64 = metrics.ink_right_64 };
    }

    fn layoutAssembly(engine: *Engine, assembly: hb.MathAssembly, target_64: i32, size_64: u32) Error!Stretched {
        const start = engine.count;
        var fixed_total: i32 = 0;
        var extender_advance: i32 = 0;
        var extenders: u32 = 0;
        for (assembly.parts) |part| {
            const advance = engine.scaled(part.full_advance, size_64);
            if (part.extender) {
                extender_advance += advance;
                extenders += 1;
            } else fixed_total += advance;
        }
        var repeats: u32 = 1;
        if (extenders > 0 and extender_advance > 0 and fixed_total < target_64) {
            repeats = @intCast(@divTrunc(target_64 - fixed_total + extender_advance - 1, extender_advance));
            repeats = @max(repeats, 1);
        }
        // Glyph origins sit at the bottom of each part's band (`full_advance` tall), so an
        // assembly's items are emitted from its top (y = 0) down; the caller shifts them by the
        // box top. `ascent_64 = 0`: the items already start at the top.
        var y: i32 = 0;
        var width_64: i32 = 0;
        var ink_right_64: i32 = 0;
        const overlap = engine.scaled(engine.font.mathMinConnectorOverlap(.ttb), size_64);
        var placed: u32 = 0;
        for (assembly.parts) |part| {
            const advance = engine.scaled(part.full_advance, size_64);
            var count: u32 = if (part.extender) repeats else 1;
            while (count > 0) : (count -= 1) {
                if (placed > 0) y -= overlap;
                y += advance;
                const metrics = try engine.pushGlyphId(part.glyph, size_64, 0, y);
                width_64 = @max(width_64, metrics.advance_64);
                ink_right_64 = @max(ink_right_64, metrics.ink_right_64);
                placed += 1;
            }
        }
        const descent_64: i32 = @max(y, 0);
        return .{ .start = start, .len = engine.count - start, .width_64 = width_64, .ascent_64 = 0, .descent_64 = descent_64, .ink_bottom_64 = -descent_64, .ink_right_64 = ink_right_64 };
    }

    /// A horizontally stretched glyph (an over/under brace): the smallest variant wide enough,
    /// else an assembly of extenders, else the base glyph.
    fn stretchHorizontal(engine: *Engine, cp: u21, target_64: i32, size_64: u32) Error!Stretched {
        const base = engine.font.glyph(cp);
        if (base == 0) return .{ .start = engine.count, .len = 0, .width_64 = 0, .ascent_64 = 0, .descent_64 = 0 };
        const variants = engine.font.mathVariants(base, .ltr, &engine.variants);
        var chosen: u32 = base;
        var chosen_advance = engine.scaled(engine.font.advance(base), size_64);
        if (chosen_advance < target_64) {
            for (variants) |variant| {
                const advance = engine.scaled(variant.advance, size_64);
                if (advance >= target_64) {
                    chosen = variant.glyph;
                    chosen_advance = advance;
                    break;
                }
                if (advance > chosen_advance) {
                    chosen = variant.glyph;
                    chosen_advance = advance;
                }
            }
        }
        if (chosen_advance < target_64) {
            if (engine.font.mathAssembly(base, .ltr, &engine.parts)) |assembly| {
                return engine.layoutAssemblyHorizontal(assembly, target_64, size_64);
            }
        }
        const start = engine.count;
        const metrics = try engine.pushGlyphId(chosen, size_64, 0, 0);
        return .{ .start = start, .len = engine.count - start, .width_64 = metrics.advance_64, .ascent_64 = metrics.height_64, .descent_64 = metrics.depth_64, .ink_bottom_64 = metrics.ink_bottom_64, .ink_right_64 = metrics.ink_right_64 };
    }

    /// A horizontal assembly: parts laid left to right, their origins at the left of each
    /// `full_advance` band, overlapping by the font's minimum connector overlap.
    fn layoutAssemblyHorizontal(engine: *Engine, assembly: hb.MathAssembly, target_64: i32, size_64: u32) Error!Stretched {
        const start = engine.count;
        var fixed_total: i32 = 0;
        var extender_advance: i32 = 0;
        var extenders: u32 = 0;
        for (assembly.parts) |part| {
            const advance = engine.scaled(part.full_advance, size_64);
            if (part.extender) {
                extender_advance += advance;
                extenders += 1;
            } else fixed_total += advance;
        }
        var repeats: u32 = 1;
        if (extenders > 0 and extender_advance > 0 and fixed_total < target_64) {
            repeats = @intCast(@divTrunc(target_64 - fixed_total + extender_advance - 1, extender_advance));
            repeats = @max(repeats, 1);
        }
        const overlap = engine.scaled(engine.font.mathMinConnectorOverlap(.ltr), size_64);
        var x_64: i32 = 0;
        var width_64: i32 = 0;
        var ascent_64: i32 = 0;
        var descent_64: i32 = 0;
        var ink_right_64: i32 = 0;
        var placed: u32 = 0;
        for (assembly.parts) |part| {
            const advance = engine.scaled(part.full_advance, size_64);
            var count: u32 = if (part.extender) repeats else 1;
            while (count > 0) : (count -= 1) {
                if (placed > 0) x_64 -= overlap;
                const metrics = try engine.pushGlyphId(part.glyph, size_64, x_64, 0);
                width_64 = @max(width_64, x_64 + metrics.advance_64);
                ink_right_64 = @max(ink_right_64, x_64 + metrics.ink_right_64);
                ascent_64 = @max(ascent_64, metrics.height_64);
                descent_64 = @max(descent_64, metrics.depth_64);
                x_64 += advance;
                placed += 1;
            }
        }
        return .{ .start = start, .len = engine.count - start, .width_64 = width_64, .ascent_64 = ascent_64, .descent_64 = descent_64, .ink_bottom_64 = -descent_64, .ink_right_64 = ink_right_64 };
    }

    fn pushGlyph(engine: *Engine, cp: u21, size_64: u32, x_64: i32, y_64: i32) Error!GlyphMetrics {
        const glyph = engine.font.glyph(cp);
        if (glyph == 0) return .{ .advance_64 = 0, .height_64 = 0, .depth_64 = 0, .ink_bottom_64 = 0, .ink_right_64 = 0 };
        const metrics = try engine.pushGlyphId(glyph, size_64, x_64, y_64);
        engine.items[engine.count - 1].cp = cp;
        return metrics;
    }

    fn pushGlyphId(engine: *Engine, glyph: u32, size_64: u32, x_64: i32, y_64: i32) Error!GlyphMetrics {
        if (engine.count == engine.items.len) return error.TooComplex;
        const advance = engine.scaled(engine.font.advance(glyph), size_64);
        const extents = engine.font.glyphExtents(glyph);
        const height: i32 = @max(engine.scaled(extents.y_bearing, size_64), 0);
        const depth: i32 = @max(engine.scaled(-(extents.y_bearing + extents.height), size_64), 0);
        const ink_bottom: i32 = engine.scaled(extents.y_bearing + extents.height, size_64);
        const ink_right: i32 = engine.scaled(extents.x_bearing + extents.width, size_64);
        engine.items[engine.count] = .{ .kind = .glyph, .x_64 = x_64, .y_64 = y_64, .glyph = glyph, .size_64 = size_64, .ascent_64 = height, .descent_64 = depth, .rgb = engine.rgb };
        engine.count += 1;
        return .{ .advance_64 = advance, .height_64 = height, .depth_64 = depth, .ink_bottom_64 = ink_bottom, .ink_right_64 = ink_right };
    }

    fn pushRule(engine: *Engine, x_64: i32, y_64: i32, width_64: i32, height_64: i32) Error!void {
        if (width_64 <= 0 or height_64 <= 0) return;
        if (engine.count == engine.items.len) return error.TooComplex;
        engine.items[engine.count] = .{ .kind = .rule, .x_64 = x_64, .y_64 = y_64, .width_64 = width_64, .height_64 = height_64, .rgb = engine.rgb };
        engine.count += 1;
    }

    fn shift(engine: *Engine, start: u32, len: u32, dx_64: i32, dy_64: i32) void {
        if (dx_64 == 0 and dy_64 == 0) return;
        for (engine.items[start..][0..len]) |*item| {
            item.x_64 += dx_64;
            item.y_64 += dy_64;
        }
    }

    fn scaled(engine: *Engine, design_units: i32, size_64: u32) i32 {
        const upem: i64 = engine.font.upem;
        return @intCast(@divTrunc(@as(i64, design_units) * size_64, upem));
    }

    fn constant(engine: *Engine, constant_name: hb.MathConstant, size_64: u32) i32 {
        return engine.scaled(engine.font.mathConstant(constant_name), size_64);
    }

    fn scriptSize(engine: *Engine, style: Style) u32 {
        const percent = if (style.level == .display or style.level == .text)
            engine.font.mathConstant(.script_percent_scale_down)
        else
            engine.font.mathConstant(.script_script_percent_scale_down);
        const pct: u32 = @intCast(std.math.clamp(percent, 10, 100));
        return @max(style.size_64 * pct / 100, 1);
    }

    fn scriptStyle(engine: *Engine, style: Style, cramped: bool) Style {
        var result = style;
        result.size_64 = engine.scriptSize(style);
        result.level = if (style.level == .display or style.level == .text) .script else .scriptscript;
        result.display = false;
        result.cramped = cramped;
        return result;
    }

    fn fractionStyle(engine: *Engine, style: Style, denominator: bool) Style {
        var result = style;
        result.display = false;
        result.cramped = denominator;
        if (style.display) {
            result.level = .text; // display → text: same size, no limits
        } else {
            result.size_64 = engine.scriptSize(style);
            result.level = if (style.level == .display or style.level == .text) .script else .scriptscript;
        }
        return result;
    }
};

fn emptyRef(start: u32) Ref {
    return .{ .start = start, .len = 0, .width_64 = 0, .height_64 = 0, .depth_64 = 0 };
}

fn classOf(nodes: []const parser.Node, index: u32) symbols.Class {
    const node = nodes[index];
    return switch (node.kind) {
        .symbol => node.class,
        .operatorname => .op,
        .fraction, .left_right => .inner,
        .scripts => if (node.a == parser.none) .ord else classOf(nodes, node.a),
        .alphabet, .group, .frame, .color => if (node.a == parser.none) .ord else classOfLast(nodes, node.a),
        .list => classOfLast(nodes, node.a),
        .table => .inner,
        .stack => .rel,
        .run => node.class,
        else => .ord,
    };
}

fn classOfLast(nodes: []const parser.Node, head: u32) symbols.Class {
    if (head == parser.none) return .ord;
    var last = head;
    while (nodes[last].next != parser.none) last = nodes[last].next;
    return classOf(nodes, last);
}

/// Whether an atom is an operator that takes limits above/below in display style.
fn limitsOf(nodes: []const parser.Node, index: u32) bool {
    const node = nodes[index];
    return switch (node.kind) {
        .symbol => node.limits,
        .operatorname => node.limits,
        .scripts => if (node.a == parser.none) false else limitsOf(nodes, node.a),
        .alphabet, .group, .frame, .color => if (node.a == parser.none) false else limitsOfLast(nodes, node.a),
        else => false,
    };
}

fn limitsOfLast(nodes: []const parser.Node, head: u32) bool {
    if (head == parser.none) return false;
    var last = head;
    while (nodes[last].next != parser.none) last = nodes[last].next;
    return limitsOf(nodes, last);
}

fn scaleMu(mu: i16, size_64: u32) i32 {
    return @intCast(@divTrunc(@as(i64, size_64) * mu, 18));
}

/// A readable box tree for `tests/math/*.box.txt` snapshots: the box metrics, then every item in
/// drawing order with its codepoint (or glyph index for variants), size and position.
pub fn writeDump(result: Result, items: []const Item, out: *std.Io.Writer) !void {
    try out.print("box w={d} h={d} d={d}\n", .{ result.box.width_64, result.box.height_64, result.box.depth_64 });
    for (items[result.start..][0..result.len]) |item| {
        switch (item.kind) {
            .glyph => {
                if (item.cp != 0)
                    try out.print("  glyph U+{X:0>4} size={d} x={d} y={d}", .{ item.cp, item.size_64, item.x_64, item.y_64 })
                else
                    try out.print("  glyph #{d} size={d} x={d} y={d}", .{ item.glyph, item.size_64, item.x_64, item.y_64 });
                if (item.rgb != 0) try out.print(" rgb={X:0>8}", .{item.rgb});
                try out.writeByte('\n');
            },
            .rule => {
                try out.print("  rule x={d} y={d} w={d} h={d}", .{ item.x_64, item.y_64, item.width_64, item.height_64 });
                if (item.rgb != 0) try out.print(" rgb={X:0>8}", .{item.rgb});
                try out.writeByte('\n');
            },
        }
    }
}

const testing = std.testing;

const TestFonts = struct {
    set: @import("fonts").FontSet,
    table: text.FaceTable,

    fn init(t: *TestFonts) !void {
        try t.set.init();
        errdefer t.set.deinit();
        try t.table.init(&t.set);
    }

    fn deinit(t: *TestFonts) void {
        t.table.deinit();
        t.set.deinit();
    }
};

test "layout: a single italic letter, a fraction and a script have sane boxes" {
    var t: TestFonts = undefined;
    try t.init();
    defer t.deinit();
    const font = t.table.font(@import("fonts").FontSet.math_id);
    var nodes: [128]parser.Node = undefined;
    var items: [512]Item = undefined;

    const x = try layout("x", font, 16 * 64, false, &nodes, &items);
    try testing.expect(x.box.width_64 > 0 and x.box.height_64 > 0 and x.box.depth_64 >= 0);
    try testing.expectEqual(@as(u32, 1), x.len);

    const f = try layout("\\frac{1}{2}", font, 16 * 64, false, &nodes, &items);
    try testing.expect(f.box.width_64 > 0 and f.box.height_64 > 0 and f.box.depth_64 > 0);
    try testing.expect(f.len >= 3); // two glyphs and the rule

    const s = try layout("x^2", font, 16 * 64, false, &nodes, &items);
    try testing.expect(s.box.height_64 > x.box.height_64);

    const d = try layout("\\sum_{i=1}^{n}", font, 16 * 64, true, &nodes, &items);
    try testing.expect(d.box.height_64 > s.box.height_64);
    try testing.expect(d.box.depth_64 > 0);
}

test "layout: bad TeX is an error and \text is upright" {
    var t: TestFonts = undefined;
    try t.init();
    defer t.deinit();
    const font = t.table.font(@import("fonts").FontSet.math_id);
    var nodes: [32]parser.Node = undefined;
    var items: [128]Item = undefined;
    try testing.expectError(error.Parse, layout("\\unknown", font, 16 * 64, false, &nodes, &items));
    const txt = try layout("\\text{hi}", font, 16 * 64, false, &nodes, &items);
    try testing.expect(txt.box.width_64 > 0);
}

test "layout: environments, extras and colours lay out" {
    var t: TestFonts = undefined;
    try t.init();
    defer t.deinit();
    const font = t.table.font(@import("fonts").FontSet.math_id);
    var nodes: [512]parser.Node = undefined;
    var items: [1024]Item = undefined;

    const matrix = try layout("\\begin{pmatrix} a & b \\\\ c & d \\end{pmatrix}", font, 16 * 64, true, &nodes, &items);
    try testing.expect(matrix.box.width_64 > 0 and matrix.box.height_64 > 0 and matrix.box.depth_64 > 0);
    try testing.expect(matrix.len >= 6); // four cells plus the delimiters

    const cases = try layout("\\begin{cases} x & x>0 \\\\ -x & x<0 \\end{cases}", font, 16 * 64, true, &nodes, &items);
    try testing.expect(cases.box.width_64 > 0);

    const array = try layout("\\begin{array}{c|c} 1 & 2 \\end{array}", font, 16 * 64, true, &nodes, &items);
    try testing.expect(array.len >= 3); // two glyphs and the vertical rule

    const aligned = try layout("\\begin{aligned} f(x) &= x^2 \\\\ g(x) &= 2x \\end{aligned}", font, 16 * 64, true, &nodes, &items);
    try testing.expect(aligned.box.height_64 > @divTrunc(matrix.box.height_64, 2));

    const braced = try layout("\\overbrace{a+b}^{n}", font, 16 * 64, true, &nodes, &items);
    try testing.expect(braced.box.width_64 > 0 and braced.box.height_64 > 0);
    const under = try layout("\\underbrace{x+y}_{m}", font, 16 * 64, true, &nodes, &items);
    try testing.expect(under.box.depth_64 > 0);

    const stack = try layout("\\stackrel{def}{=}", font, 16 * 64, true, &nodes, &items);
    try testing.expect(stack.box.height_64 > 0);

    const frame = try layout("\\boxed{E=mc^2}", font, 16 * 64, true, &nodes, &items);
    try testing.expect(frame.len >= 5); // the body's glyphs and four rules

    const colored = try layout("\\color{red}{x}", font, 16 * 64, true, &nodes, &items);
    try testing.expectEqual(@as(u32, 0xFF0000FF), items[colored.start].rgb);

    const macro = try layout("\\newcommand{\\R}{\\mathbb{R}}\\R^n", font, 16 * 64, true, &nodes, &items);
    try testing.expect(macro.box.width_64 > 0);

    try testing.expectError(error.Parse, layout("\\begin{matrix} a", font, 16 * 64, true, &nodes, &items));
    try testing.expectError(error.Parse, layout("\\begin{array}{cx} a \\end{array}", font, 16 * 64, true, &nodes, &items));
}

// The box-tree snapshots (`tests/math/*.box.txt`, `zig build math-dump` regenerates a dump for
// review; a diff here is a rendering change). All cases use display style at 16 px.
test "layout: box-tree snapshots" {
    var t: TestFonts = undefined;
    try t.init();
    defer t.deinit();
    const font = t.table.font(@import("fonts").FontSet.math_id);
    const cases = [_][]const u8{ "basic", "fraction", "scripts", "radical", "delimiters", "accents", "alphabet", "text", "environments", "env-cases", "env-aligned", "env-array", "extras", "macros" };
    inline for (cases) |name| {
        const tex = @embedFile("case:" ++ name ++ ".tex");
        const expected = @embedFile("case:" ++ name ++ ".box.txt");
        var nodes: [limits.math_nodes_max]parser.Node = undefined;
        var items: [limits.math_items_max]Item = undefined;
        const result = try layout(tex, font, 16 * 64, true, &nodes, &items);
        var buffer: [8192]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try writeDump(result, &items, &writer);
        try testing.expectEqualStrings(expected, writer.buffered());
    }
}

test "layout: random TeX never crashes" {
    var t: TestFonts = undefined;
    try t.init();
    defer t.deinit();
    const font = t.table.font(@import("fonts").FontSet.math_id);
    const alphabet = "\\{}^_[]abc12+-=() frac sqrt text left right alpha sum ne .,;:";
    var prng: std.Random.DefaultPrng = .init(0x6c61796f);
    const random = prng.random();
    var buffer: [128]u8 = undefined;
    var nodes: [limits.math_nodes_max]parser.Node = undefined;
    var items: [limits.math_items_max]Item = undefined;
    var round: u32 = 0;
    while (round < 2000) : (round += 1) {
        const len = random.uintLessThan(usize, buffer.len - 1);
        random.bytes(buffer[0..len]);
        for (buffer[0..len]) |*byte| byte.* = alphabet[byte.* % alphabet.len];
        _ = layout(buffer[0..len], font, 16 * 64, round % 2 == 0, &nodes, &items) catch {};
    }
}
