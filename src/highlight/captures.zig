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
    // JSON/YAML keys: nvim's grammars capture them as `string.special.key`; GitHub paints a key
    // as `pl-ent` (entity_tag), not as a string literal.
    .{ .name = "string.special.key", .class = .entity_tag },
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
    // GitHub's `pl-smi`/`pl-s1` (locals, parameters, fields, TOML keys) is the default
    // foreground, not `pl-v`; an unmapped capture keeps the block's colour (§18). Languages that
    // paint a specific `property` differently (JSON/YAML/TOML/JS/TS/Go/Python/Bash) override it
    // in `classOf`.
    .{ .name = "label", .class = .entity },
    .{ .name = "uri", .class = .constant_other_reference_link },
};

/// The class for a capture name (without its leading `@`), or null: the span keeps the block's
/// colour. `spell`, `nospell`, `conceal`, `none`, `operator`, `punctuation`, `embedded`, `text`
/// and `special` are deliberately absent.
///
/// A few names mean different things per grammar: a JSON/YAML key is `pl-ent` (entity_tag), a
/// TOML key is `pl-smi` (default foreground), and a JavaScript/TypeScript property is `pl-c1`
/// (constant). The vocabulary is nvim-treesitter's, so the language is part of the mapping.
pub fn classOf(language: []const u8, name: []const u8) ?SyntaxClass {
    if (std.mem.eql(u8, language, "zig")) {
        // GitHub's Zig tokenizer paints locals and `std.*` as `pl-v` (orange), and builtin types
        // (`u32`, `void`) as keywords.
        if (std.mem.eql(u8, name, "variable") or std.mem.startsWith(u8, name, "variable.")) return .variable;
        if (std.mem.eql(u8, name, "type.builtin")) return .keyword;
    } else if (std.mem.eql(u8, language, "go")) {
        // GitHub paints a selected member (`fmt.Printf`) as `pl-c1`, and a function declaration
        // (`main`) as `pl-s1` (default foreground).
        if (std.mem.eql(u8, name, "property")) return .constant;
        if (std.mem.eql(u8, name, "function")) return null;
    } else if (std.mem.eql(u8, language, "python")) {
        // `math.sqrt`: GitHub paints the selected member as `pl-c1`.
        if (std.mem.eql(u8, name, "property")) return .constant;
    } else if (std.mem.eql(u8, language, "bash")) {
        // GitHub's shell tokenizer: builtins (`set`, `echo`) are `pl-c1`, and `$variables` are
        // `pl-smi` (default foreground).
        if (std.mem.eql(u8, name, "property")) return null;
        if (std.mem.eql(u8, name, "function")) return .constant;
    } else if (std.mem.eql(u8, language, "json")) {
        if (std.mem.eql(u8, name, "string.special.key")) return .entity_tag;
    } else if (std.mem.eql(u8, language, "yaml")) {
        if (std.mem.eql(u8, name, "property")) return .entity_tag;
    } else if (std.mem.eql(u8, language, "toml")) {
        if (std.mem.eql(u8, name, "property") or std.mem.eql(u8, name, "type")) return null;
    } else if (std.mem.eql(u8, language, "javascript") or std.mem.eql(u8, language, "typescript")) {
        if (std.mem.eql(u8, name, "property")) return .constant;
    }
    for (rules) |rule| {
        if (std.mem.eql(u8, name, rule.name)) return rule.class;
        // A dot-separated child: `keyword.function` matches `keyword`, `function.call` does not
        // match `functionality`.
        if (name.len > rule.name.len and name[rule.name.len] == '.' and std.mem.startsWith(u8, name, rule.name)) return rule.class;
    }
    return null;
}

/// A key capture that must outrank the generic `(string) @string` on the same node (JSON/YAML).
/// The pass adds 1 to its pattern priority; a plain `@string` keeps 0.
pub fn isKeyCapture(language: []const u8, name: []const u8) bool {
    if (std.mem.eql(u8, language, "json")) return std.mem.eql(u8, name, "string.special.key");
    if (std.mem.eql(u8, language, "yaml")) return std.mem.eql(u8, name, "property");
    return false;
}

const testing = std.testing;

test "captures: nvim names map to GitHub's prettylights classes" {
    const zig = "zig";
    try testing.expectEqual(SyntaxClass.keyword, classOf(zig, "keyword").?);
    try testing.expectEqual(SyntaxClass.keyword, classOf(zig, "keyword.function").?);
    try testing.expectEqual(SyntaxClass.keyword, classOf(zig, "keyword.operator").?);
    try testing.expectEqual(SyntaxClass.string, classOf(zig, "string").?);
    try testing.expectEqual(SyntaxClass.string, classOf(zig, "string.special.path").?);
    try testing.expectEqual(SyntaxClass.string, classOf(zig, "string.regexp").?);
    try testing.expectEqual(SyntaxClass.comment, classOf(zig, "comment.documentation").?);
    try testing.expectEqual(SyntaxClass.constant, classOf(zig, "number.float").?);
    try testing.expectEqual(SyntaxClass.constant, classOf(zig, "constant.builtin").?);
    try testing.expectEqual(SyntaxClass.entity, classOf(zig, "function.call").?);
    // Zig is the one shipped grammar whose variables are `pl-v` and whose builtin types are
    // keywords in GitHub's rendering.
    try testing.expectEqual(SyntaxClass.keyword, classOf(zig, "type.builtin").?);
    try testing.expectEqual(SyntaxClass.variable, classOf(zig, "variable.parameter").?);
    try testing.expectEqual(SyntaxClass.variable, classOf(zig, "variable.member").?);
    try testing.expectEqual(SyntaxClass.entity, classOf(zig, "constructor").?);
    try testing.expectEqual(SyntaxClass.entity_tag, classOf(zig, "tag").?);
    try testing.expect(classOf(zig, "field") == null);
    try testing.expect(classOf("rust", "property") == null); // generic property is plain (§18)
    try testing.expectEqual(SyntaxClass.markup_heading, classOf(zig, "markup.heading.1").?);
    try testing.expectEqual(SyntaxClass.constant_other_reference_link, classOf(zig, "markup.link.url").?);
    try testing.expectEqual(SyntaxClass.markup_inserted, classOf(zig, "diff.plus").?);
    try testing.expectEqual(SyntaxClass.markup_deleted, classOf(zig, "diff.minus").?);
    // No colour.
    try testing.expect(classOf(zig, "spell") == null);
    try testing.expect(classOf(zig, "operator") == null);
    try testing.expect(classOf(zig, "punctuation.bracket") == null);
    try testing.expect(classOf(zig, "punctuation.special") == null);
    try testing.expect(classOf(zig, "embedded") == null);
    try testing.expect(classOf(zig, "none") == null);
    try testing.expect(classOf(zig, "functionality") == null);
}

test "captures: language-specific key and property classes" {
    // Checked against the m6-code GitHub reference (ADR-074, §18).
    try testing.expectEqual(SyntaxClass.entity_tag, classOf("json", "string.special.key").?);
    try testing.expectEqual(SyntaxClass.entity_tag, classOf("yaml", "property").?);
    try testing.expect(classOf("toml", "property") == null);
    try testing.expect(classOf("toml", "type") == null);
    try testing.expectEqual(SyntaxClass.constant, classOf("javascript", "property").?);
    try testing.expectEqual(SyntaxClass.constant, classOf("typescript", "property").?);
    try testing.expectEqual(SyntaxClass.constant, classOf("python", "property").?);
    try testing.expectEqual(SyntaxClass.constant, classOf("go", "property").?);
    try testing.expect(classOf("go", "function") == null);
    try testing.expect(capturesKey("json", "string.special.key"));
    try testing.expect(capturesKey("yaml", "property"));
    try testing.expect(!capturesKey("toml", "property"));
    try testing.expect(!capturesKey("typescript", "property"));
}

fn capturesKey(language: []const u8, name: []const u8) bool {
    return isKeyCapture(language, name);
}
