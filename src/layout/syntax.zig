//! A syntax class's paint and decoration (DESIGN §11, M6 task 2). The highlighter stores classes in
//! the IR (`ir.SyntaxClass`), so layout — the only consumer — maps them to GitHub's prettylights
//! palette here. A class's text paint and (for the markup classes) background both exist in
//! `style.theme.Paint` under the custom property's name.
const std = @import("std");
const md = @import("md");
const style = @import("style");

const ir = md.ir;
const Paint = style.theme.Paint;

/// The text colour of `class`.
pub fn paint(class: ir.SyntaxClass) Paint {
    return switch (class) {
        .comment => .comment,
        .constant => .constant,
        .constant_other_reference_link => .constant_other_reference_link,
        .entity => .entity,
        .entity_tag => .entity_tag,
        .keyword => .keyword,
        .markup_bold => .markup_bold,
        .markup_changed => .markup_changed_text,
        .markup_deleted => .markup_deleted_text,
        .markup_heading => .markup_heading,
        .markup_ignored => .markup_ignored_text,
        .markup_inserted => .markup_inserted_text,
        .markup_italic => .markup_italic,
        .markup_list => .markup_list,
        .meta_diff_range => .meta_diff_range,
        .storage_modifier_import => .storage_modifier_import,
        .string => .string,
        .string_regexp => .string_regexp,
        .variable => .variable,
        .invalid_illegal => .invalid_illegal_text,
        .carriage_return => .carriage_return_text,
        .brackethighlighter_unmatched => .brackethighlighter_unmatched,
        .brackethighlighter_angle => .brackethighlighter_angle,
        .sublimelinter_gutter_mark => .sublimelinter_gutter_mark,
    };
}

/// The background `class` paints behind its text, if any (`.pl-md`, `.pl-mi1`, `.pl-mc`, `.pl-mi2`,
/// `.pl-ii`, `.pl-c2`).
pub fn background(class: ir.SyntaxClass) ?Paint {
    return switch (class) {
        .markup_changed => .markup_changed_bg,
        .markup_deleted => .markup_deleted_bg,
        .markup_ignored => .markup_ignored_bg,
        .markup_inserted => .markup_inserted_bg,
        .invalid_illegal => .invalid_illegal_bg,
        .carriage_return => .carriage_return_bg,
        else => null,
    };
}

/// Whether a span painted in `paint` has a background (the reverse of `background`, for layout,
/// which sees only tags): the six background paints, and nothing else.
pub fn backgroundOfPaint(paint_value: Paint) ?Paint {
    return switch (paint_value) {
        .markup_changed_text => .markup_changed_bg,
        .markup_deleted_text => .markup_deleted_bg,
        .markup_ignored_text => .markup_ignored_bg,
        .markup_inserted_text => .markup_inserted_bg,
        .invalid_illegal_text => .invalid_illegal_bg,
        .carriage_return_text => .carriage_return_bg,
        else => null,
    };
}

const testing = std.testing;

test "syntax: every class has a paint, and the markup ones a background" {
    // Every class resolves to a text paint (the markup classes name their `_text` variant).
    inline for (@typeInfo(ir.SyntaxClass).@"enum".field_names) |name| _ = paint(@field(ir.SyntaxClass, name));
    // The classes that carry a background are exactly those `.pl-*` rules with one.
    var with_background: u32 = 0;
    inline for (@typeInfo(ir.SyntaxClass).@"enum".field_names) |name| {
        if (background(@field(ir.SyntaxClass, name)) != null) with_background += 1;
    }
    try testing.expectEqual(@as(u32, 6), with_background);
    try testing.expectEqual(Paint.markup_inserted_bg, background(.markup_inserted).?);
    try testing.expectEqual(null, background(.keyword));
    try testing.expectEqual(Paint.markup_deleted_bg, backgroundOfPaint(.markup_deleted_text).?);
    try testing.expectEqual(null, backgroundOfPaint(.string));
}
