//! Tree-sitter capture names → GitHub prettylights classes (DESIGN §11, M6 task 2).
//!
//! The grammars' `highlights.scm` files are nvim-treesitter's, whose capture names are a wider
//! vocabulary (`keyword.function`, `function.call`, `string.special.path`, …) than GitHub's
//! tokenizer emits. Each rule here matches a name or one of its dot-separated children, so
//! `markup.heading` covers `markup.heading.1`; the table is ordered most specific first.
//!
//! Names not in the table colour nothing: the span keeps the code block's own colour
//! (`fg_default`). That is GitHub's rendering for operators and punctuation, which its tokenizer
//! leaves plain. `@spell` and friends are directives, not colours.
const std = @import("std");
const md = @import("md");

const ir = md.ir;
const SyntaxClass = ir.SyntaxClass;

const Rule = struct { name: []const u8, class: SyntaxClass };

/// Ordered: a longer, more specific name wins over its prefix (`string.regexp` before `string`).
const rules = [_]Rule{
    .{ .name = "diff.plus", .class = .markup_inserted },
    .{ .name = "diff.minus", .class = .markup_deleted },
    .{ .name = "diff.delta", .class = .meta_diff_range },
    .{ .name = "markup.heading", .class = .markup_heading },
    .{ .name = "markup.italic", .class = .markup_italic },
    .{ .name = "markup.bold", .class = .markup_bold },
    .{ .name = "markup.list", .class = .markup_list },
    .{ .name = "markup.link.url", .class = .constant_other_reference_link },
    .{ .name = "markup.link", .class = .string },
    .{ .name = "markup.raw", .class = .string },
    .{ .name = "markup.quote", .class = .comment },
    .{ .name = "markup", .class = .string },
    .{ .name = "title", .class = .markup_heading },
    .{ .name = "cImport", .class = .entity },
    .{ .name = "comment", .class = .comment },
    .{ .name = "keyword", .class = .keyword },
    .{ .name = "preproc", .class = .keyword },
    .{ .name = "include", .class = .keyword },
    .{ .name = "define", .class = .keyword },
    .{ .name = "import", .class = .keyword },
    .{ .name = "string.regexp", .class = .string },
    .{ .name = "string.escape", .class = .string },
    .{ .name = "string.special", .class = .string },
    .{ .name = "string", .class = .string },
    .{ .name = "character", .class = .string },
    .{ .name = "escape", .class = .string },
    .{ .name = "number", .class = .constant },
    .{ .name = "boolean", .class = .constant },
    .{ .name = "constant", .class = .constant },
    .{ .name = "function", .class = .entity },
    .{ .name = "method", .class = .entity },
    .{ .name = "constructor", .class = .entity },
    .{ .name = "type", .class = .entity },
    .{ .name = "class", .class = .entity },
    .{ .name = "struct", .class = .entity },
    .{ .name = "enum", .class = .entity },
    .{ .name = "interface", .class = .entity },
    .{ .name = "namespace", .class = .entity },
    .{ .name = "module", .class = .entity },
    .{ .name = "tag", .class = .entity_tag },
    .{ .name = "attribute", .class = .entity },
    .{ .name = "property", .class = .variable },
    .{ .name = "field", .class = .variable },
    .{ .name = "variable", .class = .variable },
    .{ .name = "label", .class = .entity },
    .{ .name = "uri", .class = .constant_other_reference_link },
};

/// The class for a capture name (without its leading `@`), or null: the span keeps the block's
/// colour. `spell`, `nospell`, `conceal`, `none`, `operator`, `punctuation`, `embedded`, `text`
/// and `special` are deliberately absent.
pub fn classOf(name: []const u8) ?SyntaxClass {
    for (rules) |rule| {
        if (std.mem.eql(u8, name, rule.name)) return rule.class;
        // A dot-separated child: `keyword.function` matches `keyword`, `function.call` does not
        // match `functionality`.
        if (name.len > rule.name.len and name[rule.name.len] == '.' and std.mem.startsWith(u8, name, rule.name)) return rule.class;
    }
    return null;
}

const testing = std.testing;

test "captures: nvim names map to GitHub's prettylights classes" {
    try testing.expectEqual(SyntaxClass.keyword, classOf("keyword").?);
    try testing.expectEqual(SyntaxClass.keyword, classOf("keyword.function").?);
    try testing.expectEqual(SyntaxClass.keyword, classOf("keyword.operator").?);
    try testing.expectEqual(SyntaxClass.string, classOf("string").?);
    try testing.expectEqual(SyntaxClass.string, classOf("string.special.path").?);
    try testing.expectEqual(SyntaxClass.string, classOf("string.regexp").?);
    try testing.expectEqual(SyntaxClass.comment, classOf("comment.documentation").?);
    try testing.expectEqual(SyntaxClass.constant, classOf("number.float").?);
    try testing.expectEqual(SyntaxClass.constant, classOf("constant.builtin").?);
    try testing.expectEqual(SyntaxClass.entity, classOf("function.call").?);
    try testing.expectEqual(SyntaxClass.entity, classOf("type.builtin").?);
    try testing.expectEqual(SyntaxClass.entity, classOf("constructor").?);
    try testing.expectEqual(SyntaxClass.entity_tag, classOf("tag").?);
    try testing.expectEqual(SyntaxClass.variable, classOf("variable.parameter").?);
    try testing.expectEqual(SyntaxClass.variable, classOf("variable.member").?);
    try testing.expectEqual(SyntaxClass.markup_heading, classOf("markup.heading.1").?);
    try testing.expectEqual(SyntaxClass.constant_other_reference_link, classOf("markup.link.url").?);
    try testing.expectEqual(SyntaxClass.markup_inserted, classOf("diff.plus").?);
    try testing.expectEqual(SyntaxClass.markup_deleted, classOf("diff.minus").?);
    // No colour.
    try testing.expect(classOf("spell") == null);
    try testing.expect(classOf("operator") == null);
    try testing.expect(classOf("punctuation.bracket") == null);
    try testing.expect(classOf("punctuation.special") == null);
    try testing.expect(classOf("embedded") == null);
    try testing.expect(classOf("none") == null);
    try testing.expect(classOf("functionality") == null);
}
