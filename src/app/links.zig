//! Following a local Markdown link (DESIGN §9 "Links", M4 task 6a): from an href to the path the
//! document table opens and the `#fragment` to land on. Pure except `repoRoot`, which stats.
//!
//! An href is a URL reference (cmark percent-encodes what it must): the path is what comes before
//! the first `?` or `#`, percent-decoded. A relative path starts at the linking document's
//! directory; a path starting with `/` at its git repository's root, as GitHub resolves it (§17
//! `root_links`, the user's choice), or at `/` outside a repository.
const std = @import("std");
const layout = @import("layout");

const assert = std.debug.assert;

/// The longest `#fragment` a pending jump keeps (as `layout.hints.anchorTop` decodes).
pub const fragment_bytes_max = 1024;

pub const Href = struct {
    /// Still percent-encoded.
    path: []const u8,
    /// After the `#`, still percent-encoded; null without a `#`.
    fragment: ?[]const u8,
};

pub fn split(href: []const u8) Href {
    const hash = std.mem.indexOfScalar(u8, href, '#');
    const before_hash = href[0 .. hash orelse href.len];
    const query = std.mem.indexOfScalar(u8, before_hash, '?');
    return .{
        .path = before_hash[0 .. query orelse before_hash.len],
        .fragment = if (hash) |at| href[at + 1 ..] else null,
    };
}

pub const PathError = error{
    /// A malformed `%` escape, or a decoded NUL (no file has one in its name).
    BadEscape,
    /// Longer than the buffer (a path's limit).
    TooLong,
};

/// The file `path` (from `split`) names, linked from the document at `doc_path`: written into
/// `out`, not resolved (`..` and links stay for `realPath`). `repo_root` is `doc_path`'s
/// repository (`repoRoot`), for a path starting with `/`.
pub fn join(out: []u8, path: []const u8, doc_path: []const u8, repo_root: ?[]const u8) PathError![]const u8 {
    assert(path.len > 0); // A local `.md` link names a file.
    var decoded_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const decoded = layout.hints.percentDecode(path, &decoded_buffer) orelse {
        return if (path.len > decoded_buffer.len) error.TooLong else error.BadEscape;
    };
    if (std.mem.indexOfScalar(u8, decoded, 0) != null) return error.BadEscape;
    const base = if (decoded[0] == '/') repo_root orelse "" else std.fs.path.dirname(doc_path) orelse ".";
    const joined = if (decoded[0] == '/')
        std.fmt.bufPrint(out, "{s}{s}", .{ base, decoded })
    else
        std.fmt.bufPrint(out, "{s}/{s}", .{ base, decoded });
    return joined catch error.TooLong;
}

/// The directory holding `.git` (a directory, or a worktree's file) nearest above `doc_path`
/// (absolute): a slice of `doc_path`; null outside a repository. One stat per level.
pub fn repoRoot(io: std.Io, doc_path: []const u8) ?[]const u8 {
    var dir = std.fs.path.dirname(doc_path) orelse return null;
    var probe_buffer: [std.fs.max_path_bytes]u8 = undefined;
    while (true) {
        const probe = std.fmt.bufPrint(&probe_buffer, "{s}/.git", .{std.mem.trimEnd(u8, dir, "/")}) catch return null;
        if (std.Io.Dir.cwd().statFile(io, probe, .{})) |_| return dir else |_| {}
        dir = std.fs.path.dirname(dir) orelse return null;
    }
}

const testing = std.testing;

test split {
    try testing.expectEqualDeep(Href{ .path = "a.md", .fragment = null }, split("a.md"));
    try testing.expectEqualDeep(Href{ .path = "a.md", .fragment = "x" }, split("a.md#x"));
    try testing.expectEqualDeep(Href{ .path = "a.md", .fragment = "x?y" }, split("a.md?q=1#x?y"));
    try testing.expectEqualDeep(Href{ .path = "a.md", .fragment = "" }, split("a.md#"));
}

test join {
    var out: [64]u8 = undefined;
    try testing.expectEqualStrings("/p/docs/b.md", try join(&out, "docs/b.md", "/p/README.md", null));
    try testing.expectEqualStrings("/p/../c.md", try join(&out, "../c.md", "/p/README.md", null));
    try testing.expectEqualStrings("/p/my file.md", try join(&out, "my%20file.md", "/p/README.md", null));
    try testing.expectEqualStrings("/repo/docs/x.md", try join(&out, "/docs/x.md", "/repo/sub/a.md", "/repo"));
    try testing.expectEqualStrings("/docs/x.md", try join(&out, "/docs/x.md", "/tmp/a.md", null)); // No repository: `/`.
    try testing.expectEqualStrings("./a.md", try join(&out, "a.md", "", null)); // The daemon's: the working directory.
    try testing.expectError(error.BadEscape, join(&out, "a%2.md", "/p/x.md", null));
    try testing.expectError(error.BadEscape, join(&out, "a%00.md", "/p/x.md", null));
    try testing.expectError(error.TooLong, join(out[0..8], "long-name.md", "/p/a.md", null));
}
