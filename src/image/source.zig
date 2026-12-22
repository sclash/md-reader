//! Where an image run's source points (DESIGN §14; M5 task 1c/3): a path relative to the
//! document's directory, a `file:` URL, a base64 `data:` URL, or a remote `http(s):` URL
//! (fetched by `remote.zig`). Pure: no I/O, no allocation.
//!
//! The cache key of a local source is the document's directory plus the URL as written (no
//! filesystem normalization): the same relative path in two documents is two cache entries,
//! which is harmless, and a source can be hashed before the file is read. A `data:` URL keys on
//! its bytes; a remote URL on its absolute form, so the same badge in two documents is one
//! fetch and one disk-cache entry. 64-bit collisions over ≤ 512 entries are below 1e-14, as
//! `image/cache.zig` says.
//!
//! Fault model: arbitrary hrefs are safe. A path too long for the caller's buffer is
//! `error.NameTooLong`; a `file:` URL with another host, an empty path or another scheme is
//! `error.NotLocal`; a remote URL that doesn't parse is `error.Invalid` (the caller marks the
//! image undecodable or pending).
const std = @import("std");
const limits = @import("limits");

const assert = std.debug.assert;

pub const Kind = enum {
    /// A path, absolute or relative to the document's directory (`file:` accepted).
    local,
    /// A base64 `data:` URL.
    data,
    /// `http:`/`https:`/`//host/...`: fetched by `remote.zig` (M5 task 3).
    remote,
    /// Anything else: not an image source a reader may load.
    invalid,
};

pub const PathError = error{
    NameTooLong,
    Empty,
    NotLocal,
};

/// GitHub's theme-only image suffix (M5 task 5): `#gh-dark-mode-only` or
/// `#gh-light-mode-only` at the end of an image URL. GitHub's stylesheet matches the `src`
/// attribute's **end**, so only a suffix counts and the match is case-sensitive.
pub const ThemeOnly = enum { any, dark, light };

/// The theme `href` is restricted to, from its suffix (`any` when it carries neither marker).
pub fn themeOnly(href: []const u8) ThemeOnly {
    if (std.mem.endsWith(u8, href, "#gh-dark-mode-only")) return .dark;
    if (std.mem.endsWith(u8, href, "#gh-light-mode-only")) return .light;
    return .any;
}

/// Whether GitHub's stylesheet would show an image at `href` in the `dark` scheme.
pub fn visible(href: []const u8, dark: bool) bool {
    return switch (themeOnly(href)) {
        .any => true,
        .dark => dark,
        .light => !dark,
    };
}

/// What `href` is, by its scheme or its first bytes (`data:IMAGE/PNG;base64,...` is `data`).
pub fn kind(href: []const u8) Kind {
    if (href.len == 0) return .invalid;
    if (std.ascii.startsWithIgnoreCase(href, "data:")) return .data;
    if (std.ascii.startsWithIgnoreCase(href, "file:")) return .local;
    if (std.ascii.startsWithIgnoreCase(href, "http:") or std.ascii.startsWithIgnoreCase(href, "https:")) return .remote;
    if (std.mem.startsWith(u8, href, "//")) return .remote;
    // Any other scheme (`ftp:`, `javascript:`, `mailto:`) is not an image source.
    if (std.mem.indexOfScalar(u8, href, ':') != null) return .invalid;
    return .local;
}

/// A `data:` URL's base64 payload, or null when it isn't a base64 data URL at all (a raw or
/// percent-encoded payload isn't supported yet). The payload may contain whitespace, which the
/// decoder ignores.
pub const Data = struct { payload: []const u8 };

pub fn parseData(href: []const u8) ?Data {
    // A URL fragment is not part of the data (a browser never puts `#gh-dark-mode-only` in
    // the payload), so the theme markers work on data URLs too.
    const end = std.mem.indexOfScalar(u8, href, '#') orelse href.len;
    const url = href[0..end];
    if (!std.ascii.startsWithIgnoreCase(url, "data:")) return null;
    const comma = std.mem.indexOfScalar(u8, url, ',') orelse return null;
    const metadata = url["data:".len..comma];
    // `;base64` is a parameter anywhere in the metadata (`data:image/png;charset=utf-8;base64,`).
    var params = std.mem.splitScalar(u8, metadata, ';');
    _ = params.next(); // the media type
    var base64 = false;
    while (params.next()) |param| {
        if (std.ascii.eqlIgnoreCase(param, "base64")) base64 = true;
    }
    if (!base64) return null;
    return .{ .payload = url[comma + 1 ..] };
}

/// Decode a data URL's base64 payload into `out`. Returns the number of bytes. The caller bounds
/// `out` by `limits.image_encoded_bytes_max`; a payload that can't fit is `error.NoSpaceLeft`.
pub fn decodeBase64(href: []const u8, out: []u8) error{ Invalid, NoSpaceLeft }!usize {
    assert(out.len > 0);
    const data = parseData(href) orelse return error.Invalid;
    const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
    // The upper bound is source bytes × 3/4; one extra byte covers a payload whose length isn't a
    // multiple of four (invalid base64, refused by decode).
    const needed = decoder.calcSizeUpperBound(data.payload.len);
    if (needed > out.len) return error.NoSpaceLeft;
    return decoder.decode(out, data.payload) catch error.Invalid;
}

pub const RemoteError = error{
    NameTooLong,
    Invalid,
};

/// The absolute `http(s)` URL `href` names, written into `out`: a network-path reference
/// (`//host/x`, which GitHub resolves against https) gets its `https:` prefix, the fragment is
/// dropped (it is never sent), and the scheme is lowercased. Anything that doesn't parse with a
/// host, or isn't http(s), is `error.Invalid`.
pub fn remoteUrl(href: []const u8, out: []u8) RemoteError![]const u8 {
    assert(out.len > 0);
    var end = href.len;
    if (std.mem.indexOfScalar(u8, href, '#')) |at| end = at;
    const rest = href[0..end];
    if (rest.len == 0) return error.Invalid;
    var url: []u8 = undefined;
    if (std.mem.startsWith(u8, rest, "//")) {
        const prefix = "https:";
        if (rest.len + prefix.len > out.len) return error.NameTooLong;
        @memcpy(out[0..prefix.len], prefix);
        @memcpy(out[prefix.len..][0..rest.len], rest);
        url = out[0 .. prefix.len + rest.len];
    } else {
        if (kind(rest) != .remote) return error.Invalid;
        if (rest.len > out.len) return error.NameTooLong;
        @memcpy(out[0..rest.len], rest);
        url = out[0..rest.len];
    }
    const uri = std.Uri.parse(url) catch return error.Invalid;
    const host = uri.host orelse return error.Invalid;
    if (host.isEmpty()) return error.Invalid;
    // `Uri.parse` is tolerant; a raw space or control byte in a URL is never what a document
    // meant (it must be percent-encoded), and std's HTTP request writer asserts on header bytes.
    for (url) |c| if (c <= ' ' or c == 0x7F) return error.Invalid;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) return error.Invalid;
    for (url[0..uri.scheme.len]) |*c| c.* = std.ascii.toLower(c.*);
    return url;
}

/// The cache key of a remote URL: xxh3 of its absolute form (the same function names its disk
/// cache file, DESIGN §14). A URL that doesn't normalize keys on the text as written, so two
/// malformed forms don't share an entry.
pub fn remoteKey(href: []const u8) u64 {
    var buffer: [limits.image_url_bytes_max]u8 = undefined;
    const url = remoteUrl(href, &buffer) catch href;
    return std.hash.XxHash3.hash(0, url);
}

/// Whether `href` is a remote URL a reader may fetch (an absolute `http(s)` URL with a host).
pub fn validRemote(href: []const u8) bool {
    var buffer: [limits.image_url_bytes_max]u8 = undefined;
    _ = remoteUrl(href, &buffer) catch return false;
    return true;
}

/// The path `href` names, relative to `dir` (the document's directory) when it isn't absolute,
/// written into `out`. Query and fragment parts are dropped (`logo.png?raw=true`), as browsers do;
/// percent escapes (`%20`) are decoded. A root-relative path (`/images/a.png`, not a `file:` URL)
/// starts at `repo_root` when one is given (GitHub resolves against the repository root, §17
/// `root_links`), else at `/`. A `file:` URL may be absolute (`file:/a/b`, `file:///a/b`,
/// `file://localhost/a/b`, `file://localhost` only) or relative (`file:a.png`). A `file:` URL with
/// another host is `error.NotLocal`.
pub fn resolveLocalAt(href: []const u8, dir: []const u8, repo_root: ?[]const u8, out: []u8) PathError![]const u8 {
    assert(out.len > 0);
    var rest = trimQueryAndFragment(href);
    var file_scheme = false;
    var absolute = false;
    if (std.ascii.startsWithIgnoreCase(rest, "file:")) {
        file_scheme = true;
        rest = rest["file:".len..];
        if (std.mem.startsWith(u8, rest, "//")) {
            rest = rest[2..];
            if (std.ascii.startsWithIgnoreCase(rest, "localhost")) {
                const after = rest["localhost".len..];
                if (after.len > 0 and after[0] != '/') return error.NotLocal;
                rest = after;
            } else {
                const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return error.NotLocal;
                if (slash != 0) return error.NotLocal; // A host other than localhost.
                rest = rest[slash..];
            }
        }
        // `file:/a/b` and `file:///a/b` leave an absolute path; `file:a.png` stays relative.
    }
    if (rest.len > 0 and rest[0] == '/') absolute = true;
    // Decode first: an escaped slash (`%2F`) is still a path separator to the filesystem.
    var decoded: [std.fs.max_path_bytes]u8 = undefined;
    const path = percentDecode(rest, &decoded) catch |err| switch (err) {
        error.NameTooLong => return error.NameTooLong,
    };
    if (path.len == 0) return error.Empty;
    if (absolute or path[0] == '/') {
        if (!file_scheme) if (repo_root) |root| {
            const trimmed = std.mem.trimEnd(u8, root, "/");
            if (trimmed.len > 0) {
                const relative = if (path[0] == '/') path[1..] else path;
                if (trimmed.len + 1 + relative.len > out.len) return error.NameTooLong;
                @memcpy(out[0..trimmed.len], trimmed);
                out[trimmed.len] = '/';
                @memcpy(out[trimmed.len + 1 ..][0..relative.len], relative);
                return out[0 .. trimmed.len + 1 + relative.len];
            }
        };
        if (path.len > out.len) return error.NameTooLong;
        @memcpy(out[0..path.len], path);
        return out[0..path.len];
    }
    if (dir.len == 0) {
        if (path.len > out.len) return error.NameTooLong;
        @memcpy(out[0..path.len], path);
        return out[0..path.len];
    }
    const separator: usize = @intFromBool(dir[dir.len - 1] != '/');
    if (dir.len + separator + path.len > out.len) return error.NameTooLong;
    @memcpy(out[0..dir.len], dir);
    if (separator == 1) out[dir.len] = '/';
    @memcpy(out[dir.len + separator ..][0..path.len], path);
    return out[0 .. dir.len + separator + path.len];
}

/// `resolveLocalAt` without a repository root (`/` for a root-relative path).
pub fn resolveLocal(href: []const u8, dir: []const u8, out: []u8) PathError![]const u8 {
    return resolveLocalAt(href, dir, null, out);
}

/// The document directory `path` names (`""` when it has none).
pub fn directory(path: []const u8) []const u8 {
    return std.fs.path.dirname(path) orelse "";
}

/// The cache key of a local source in `dir`: `repo_root` resolves a root-relative href
/// (`/images/a.png`) the way `resolveLocalAt` does, so documents in one repository share the
/// entry. Data URLs and remote URLs ignore both.
pub fn keyAt(dir: []const u8, repo_root: ?[]const u8, href: []const u8) u64 {
    const source_kind = kind(href);
    if (source_kind == .data) return std.hash.Wyhash.hash(0, href);
    if (source_kind == .remote) return remoteKey(href);
    const rooted = source_kind == .local and !std.ascii.startsWithIgnoreCase(href, "file:") and isRootedPath(href);
    const base = if (rooted) (repo_root orelse dir) else dir;
    var hasher: std.hash.Wyhash = .init(0);
    hasher.update(base);
    hasher.update(&[_]u8{0});
    hasher.update(href);
    return hasher.final();
}

/// The cache key of a local source in `dir` when there is no repository root.
pub fn key(dir: []const u8, href: []const u8) u64 {
    return keyAt(dir, null, href);
}

fn isRootedPath(href: []const u8) bool {
    const rest = trimQueryAndFragment(href);
    if (rest.len == 0) return false;
    if (rest[0] == '/') return true;
    var decoded: [std.fs.max_path_bytes]u8 = undefined;
    const path = percentDecode(rest, &decoded) catch return false;
    return path.len > 0 and path[0] == '/';
}

fn trimQueryAndFragment(href: []const u8) []const u8 {
    var end = href.len;
    if (std.mem.indexOfScalar(u8, href, '?')) |at| end = @min(end, at);
    if (std.mem.indexOfScalar(u8, href, '#')) |at| end = @min(end, at);
    return href[0..end];
}

fn hexDigit(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn percentDecode(input: []const u8, out: []u8) error{NameTooLong}![]const u8 {
    var written: usize = 0;
    var index: usize = 0;
    while (index < input.len) {
        if (input[index] == '%' and index + 2 < input.len) {
            if (hexDigit(input[index + 1])) |high| {
                if (hexDigit(input[index + 2])) |low| {
                    if (written == out.len) return error.NameTooLong;
                    out[written] = high << 4 | low;
                    written += 1;
                    index += 3;
                    continue;
                }
            }
        }
        if (written == out.len) return error.NameTooLong;
        out[written] = input[index];
        written += 1;
        index += 1;
    }
    return out[0..written];
}

const testing = std.testing;

test "themeOnly: GitHub's suffix markers, suffix-only and case-sensitive" {
    try testing.expectEqual(ThemeOnly.any, themeOnly("a.png"));
    try testing.expectEqual(ThemeOnly.any, themeOnly("a.png#other"));
    try testing.expectEqual(ThemeOnly.dark, themeOnly("a.png#gh-dark-mode-only"));
    try testing.expectEqual(ThemeOnly.light, themeOnly("a.png#gh-light-mode-only"));
    try testing.expectEqual(ThemeOnly.any, themeOnly("a.png?x#gh-dark-mode-only.png"));
    try testing.expectEqual(ThemeOnly.any, themeOnly("a.png#GH-DARK-MODE-ONLY"));
    try testing.expectEqual(ThemeOnly.dark, themeOnly("data:image/png;base64,AAAA#gh-dark-mode-only"));
    try testing.expect(visible("a.png", true));
    try testing.expect(visible("a.png#gh-dark-mode-only", true));
    try testing.expect(!visible("a.png#gh-dark-mode-only", false));
    try testing.expect(visible("a.png#gh-light-mode-only", false));
    try testing.expect(!visible("a.png#gh-light-mode-only", true));
}

test "kind: local paths, data, remote and other schemes" {
    try testing.expectEqual(Kind.local, kind("logo.png"));
    try testing.expectEqual(Kind.local, kind("../assets/logo.png"));
    try testing.expectEqual(Kind.local, kind("file:///tmp/a.png"));
    try testing.expectEqual(Kind.data, kind("DATA:image/png;base64,AAAA"));
    try testing.expectEqual(Kind.remote, kind("https://example.com/a.png"));
    try testing.expectEqual(Kind.remote, kind("HTTP://example.com/a.png"));
    try testing.expectEqual(Kind.remote, kind("//example.com/a.png"));
    try testing.expectEqual(Kind.invalid, kind("javascript:alert(1)"));
    try testing.expectEqual(Kind.invalid, kind("ftp://example.com/a.png"));
    try testing.expectEqual(Kind.invalid, kind(""));
}

test "parseData: base64 parameter, media type and payload" {
    const data = parseData("data:image/png;base64,AAAA").?;
    try testing.expectEqualStrings("AAAA", data.payload);
    try testing.expectEqualStrings("AA\nAA", parseData("data:image/png;charset=utf-8;BASE64,AA\nAA").?.payload);
    try testing.expectEqualStrings("AAAA", parseData("data:image/png;base64,AAAA#gh-dark-mode-only").?.payload);
    try testing.expect(parseData("data:image/png,AAAA") == null);
    try testing.expect(parseData("data:image/png;base64") == null);
    try testing.expect(parseData("not a data URL") == null);
}

test "resolveLocal: relative, absolute, file variants, query and percent escapes" {
    var out: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings("/docs/a.png", try resolveLocal("a.png", "/docs", &out));
    try testing.expectEqualStrings("/docs/sub/a.png", try resolveLocal("sub/a.png", "/docs", &out));
    try testing.expectEqualStrings("/docs/../a.png", try resolveLocal("../a.png", "/docs", &out));
    try testing.expectEqualStrings("/etc/a.png", try resolveLocal("/etc/a.png", "/docs", &out));
    try testing.expectEqualStrings("/repo/images/a.png", try resolveLocalAt("/images/a.png", "/repo/docs", "/repo", &out));
    try testing.expectEqualStrings("/images/a.png", try resolveLocalAt("/images/a.png", "/repo/docs", null, &out));
    try testing.expectEqualStrings("/repo/images/a b.png", try resolveLocalAt("/images/a%20b.png", "/repo/docs", "/repo", &out));
    try testing.expectEqualStrings("/tmp/a.png", try resolveLocalAt("file:///tmp/a.png", "/repo/docs", "/repo", &out));
    try testing.expectEqualStrings("/docs/a.png", try resolveLocal("a.png?raw=true#frag", "/docs", &out));
    try testing.expectEqualStrings("/docs/a b.png", try resolveLocal("a%20b.png", "/docs", &out));
    try testing.expectEqualStrings("/tmp/a.png", try resolveLocal("file:///tmp/a.png", "/docs", &out));
    try testing.expectEqualStrings("/tmp/a.png", try resolveLocal("file:/tmp/a.png", "/docs", &out));
    try testing.expectEqualStrings("/tmp/a.png", try resolveLocal("file://localhost/tmp/a.png", "/docs", &out));
    try testing.expectEqualStrings("/docs/a.png", try resolveLocal("file:a.png", "/docs", &out));
    try testing.expectEqualStrings("/a.png", try resolveLocal("file:///a.png", "", &out));
    try testing.expectError(error.NotLocal, resolveLocal("file://host/tmp/a.png", "/docs", &out));
    try testing.expectError(error.Empty, resolveLocal("", "/docs", &out));
    try testing.expectError(error.Empty, resolveLocal("#frag", "/docs", &out));
}

test "resolveLocal: a long path is refused, not truncated" {
    var out: [8]u8 = undefined;
    try testing.expectError(error.NameTooLong, resolveLocal("a-very-long-name.png", "/docs", &out));
}

test "remoteUrl: absolute, protocol-relative, fragment, scheme case and invalid forms" {
    var out: [limits.image_url_bytes_max]u8 = undefined;
    try testing.expectEqualStrings("https://example.com/a.png", try remoteUrl("https://example.com/a.png", &out));
    try testing.expectEqualStrings("https://example.com/a.png", try remoteUrl("HTTPS://example.com/a.png", &out));
    try testing.expectEqualStrings("https://example.com/a.png", try remoteUrl("//example.com/a.png", &out));
    try testing.expectEqualStrings("http://example.com/a.png", try remoteUrl("http://example.com/a.png", &out));
    try testing.expectEqualStrings("https://example.com/a.png", try remoteUrl("https://example.com/a.png#frag", &out));
    try testing.expectEqualStrings("https://example.com/a.png?x=1", try remoteUrl("https://example.com/a.png?x=1#frag", &out));
    try testing.expectError(error.Invalid, remoteUrl("", &out));
    try testing.expectError(error.Invalid, remoteUrl("logo.png", &out));
    try testing.expectError(error.Invalid, remoteUrl("ftp://example.com/a.png", &out));
    try testing.expectError(error.Invalid, remoteUrl("https:///a.png", &out));
    try testing.expectError(error.Invalid, remoteUrl("https://exa mple.com/a.png", &out));
    try testing.expectError(error.Invalid, remoteUrl("#frag", &out));
    try testing.expectError(error.Invalid, remoteUrl("//", &out));
    var small: [16]u8 = undefined;
    try testing.expectError(error.NameTooLong, remoteUrl("https://example.com/a.png", &small));
}

test "key: same source and directory compare equal, documents and data differ" {
    try testing.expectEqual(key("/a", "x.png"), key("/a", "x.png"));
    try testing.expectEqual(keyAt("/a", "/repo", "/images/x.png"), keyAt("/b", "/repo", "/images/x.png"));
    try testing.expect(keyAt("/a", "/repo", "/images/x.png") != keyAt("/a", "/repo", "images/x.png"));
    try testing.expect(key("/a", "x.png") != key("/b", "x.png"));
    try testing.expectEqual(key("/a", "data:image/png;base64,AAAA"), key("/b", "data:image/png;base64,AAAA"));
    try testing.expect(key("/a", "x.png") != key("/a", "y.png"));
    // A remote image keys on its absolute URL: one fetch for every document showing it, and a
    // protocol-relative form shares the https entry.
    try testing.expectEqual(key("/a", "https://example.com/x.png"), key("/b", "https://example.com/x.png"));
    try testing.expectEqual(key("/a", "//example.com/x.png"), key("/a", "https://example.com/x.png"));
    try testing.expect(key("/a", "https://example.com/x.png") != key("/a", "https://example.com/y.png"));
}

test "arbitrary hrefs neither crash nor leak an out-of-bounds write" {
    var prng: std.Random.DefaultPrng = .init(0x1c_1c_1c);
    const random = prng.random();
    var bytes: [512]u8 = undefined;
    var round: usize = 0;
    while (round < 5000) : (round += 1) {
        const len = random.uintLessThan(usize, bytes.len);
        random.bytes(bytes[0..len]);
        _ = kind(bytes[0..len]);
        _ = parseData(bytes[0..len]);
        var out: [std.fs.max_path_bytes]u8 = undefined;
        _ = resolveLocal(bytes[0..len], "/docs", &out) catch {};
        _ = resolveLocalAt(bytes[0..len], "/docs", "/repo", &out) catch {};
        _ = key("/docs", bytes[0..len]);
        _ = keyAt("/docs", "/repo", bytes[0..len]);
        _ = remoteUrl(bytes[0..len], &out) catch {};
        _ = remoteKey(bytes[0..len]);
    }
}
