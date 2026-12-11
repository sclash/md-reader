//! Fence info strings → tree-sitter language names (DESIGN §11, ADR-073).
//!
//! GitHub calls a ```` ```js ```` block JavaScript and a ```` ```sh ```` block Bash; tree-sitter
//! grammar packages use `javascript` and `bash`. The table is small and static, and unknown
//! names pass through lowercased so a grammar named exactly like its fence language (zig, c,
//! rust, …) needs no entry. A name too long for the table's key buffer is refused (null): no
//! real language name comes close to `limits.grammar_name_bytes_max`.
const std = @import("std");
const limits = @import("limits");

const map = std.StaticStringMap([]const u8).initComptime(.{
    .{ "js", "javascript" },
    .{ "jsx", "javascript" },
    .{ "mjs", "javascript" },
    .{ "cjs", "javascript" },
    .{ "ts", "typescript" },
    .{ "tsx", "typescript" },
    .{ "mts", "typescript" },
    .{ "cts", "typescript" },
    .{ "sh", "bash" },
    .{ "shell", "bash" },
    .{ "zsh", "bash" },
    .{ "console", "bash" },
    .{ "shell-session", "bash" },
    .{ "py", "python" },
    .{ "python3", "python" },
    .{ "rs", "rust" },
    .{ "yml", "yaml" },
    .{ "md", "markdown" },
    .{ "markdown", "markdown" },
    .{ "c++", "cpp" },
    .{ "cxx", "cpp" },
    .{ "cc", "cpp" },
    .{ "hpp", "cpp" },
    .{ "hh", "cpp" },
    .{ "hxx", "cpp" },
    .{ "h", "c" },
    .{ "c#", "c_sharp" },
    .{ "cs", "c_sharp" },
    .{ "csharp", "c_sharp" },
    .{ "f#", "f_sharp" },
    .{ "fs", "f_sharp" },
    .{ "rb", "ruby" },
    .{ "kt", "kotlin" },
    .{ "kts", "kotlin" },
    .{ "objc", "objc" },
    .{ "objective-c", "objc" },
    .{ "patch", "diff" },
    .{ "udiff", "diff" },
    .{ "dockerfile", "dockerfile" },
    .{ "makefile", "make" },
    .{ "make", "make" },
    .{ "htm", "html" },
    .{ "jsonc", "json" },
    .{ "json5", "json" },
});

/// Resolves the first word of a fence info string to a grammar language name, or null when it
/// is empty or too long. The result is either a static table slice or `lower[0..len]`.
pub fn canonical(info: []const u8, lower: *[limits.grammar_name_bytes_max]u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, info, " \t\r\n");
    const end = std.mem.indexOfAny(u8, trimmed, " \t\r\n") orelse trimmed.len;
    const word = trimmed[0..end];
    if (word.len == 0 or word.len > lower.len) return null;
    for (word, 0..) |byte, index| lower[index] = std.ascii.toLower(byte);
    const key = lower[0..word.len];
    return map.get(key) orelse key;
}

/// The `tree_sitter_<name>` C symbol for a canonical language name, written NUL-terminated into
/// `buffer`. Character hashes replace every byte that cannot appear in a C identifier; canonical
/// names are already identifier-safe, so this only guards a passed-through fence name.
pub fn symbolName(language: []const u8, buffer: *[limits.grammar_name_bytes_max + 16]u8) ?[:0]const u8 {
    const prefix = "tree_sitter_";
    if (prefix.len + language.len > buffer.len - 1) return null;
    @memcpy(buffer[0..prefix.len], prefix);
    for (language, 0..) |byte, index| {
        buffer[prefix.len + index] = if (std.ascii.isAlphanumeric(byte) or byte == '_') byte else '_';
    }
    const end = prefix.len + language.len;
    buffer[end] = 0;
    return buffer[0..end :0];
}

const testing = std.testing;

test "aliases: fence names resolve to tree-sitter language names" {
    var lower: [limits.grammar_name_bytes_max]u8 = undefined;
    try testing.expectEqualStrings("javascript", canonical("js", &lower).?);
    try testing.expectEqualStrings("javascript", canonical("JS", &lower).?);
    try testing.expectEqualStrings("javascript", canonical("jsx extra", &lower).?);
    try testing.expectEqualStrings("cpp", canonical("C++", &lower).?);
    try testing.expectEqualStrings("bash", canonical("sh", &lower).?);
    try testing.expectEqualStrings("bash", canonical("zsh", &lower).?);
    try testing.expectEqualStrings("yaml", canonical("yml", &lower).?);
    try testing.expectEqualStrings("c_sharp", canonical("c#", &lower).?);
    try testing.expectEqualStrings("diff", canonical("patch", &lower).?);
    // No entry: the fence word itself, lowercased.
    try testing.expectEqualStrings("zig", canonical("Zig", &lower).?);
    try testing.expectEqualStrings("rust", canonical("  rust\n", &lower).?);
    try testing.expect(canonical("", &lower) == null);
    try testing.expect(canonical("   ", &lower) == null);
    var too_long: [limits.grammar_name_bytes_max + 1]u8 = undefined;
    @memset(&too_long, 'x');
    try testing.expect(canonical(&too_long, &lower) == null);
}

test "aliases: symbol names are C identifiers" {
    var buffer: [limits.grammar_name_bytes_max + 16]u8 = undefined;
    try testing.expectEqualStrings("tree_sitter_zig", symbolName("zig", &buffer).?);
    try testing.expectEqualStrings("tree_sitter_c_sharp", symbolName("c_sharp", &buffer).?);
    try testing.expectEqualStrings("tree_sitter_verbose", symbolName("verbose", &buffer).?);
    try testing.expectEqualStrings("tree_sitter_a_b", symbolName("a-b", &buffer).?);
    var too_long: [limits.grammar_name_bytes_max + 8]u8 = undefined;
    @memset(&too_long, 'x');
    try testing.expect(symbolName(&too_long, &buffer) == null);
}
