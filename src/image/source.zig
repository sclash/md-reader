//! Where an image run's source points (DESIGN §14; M5 task 1c): a path relative to the
//! document's directory, a `file:` URL, or a base64 `data:` URL. Remote `http(s):` sources are
//! recognized but not fetched until M5 task 3. Pure: no I/O, no allocation.
//!
//! The cache key of a local source is the document's directory plus the URL as written (no
//! filesystem normalization): the same relative path in two documents is two cache entries,
//! which is harmless, and a source can be hashed before the file is read. A `data:` URL keys on
//! its bytes. 64-bit collisions over ≤ 512 entries are below 1e-14, as `image/cache.zig` says.
//!
//! Fault model: arbitrary hrefs are safe. A path too long for the caller's buffer is
//! `error.NameTooLong`; a `file:` URL with another host, an empty path or another scheme is
//! `error.NotLocal` (the caller marks the image undecodable or pending).
const std = @import("std");

const assert = std.debug.assert;

pub const Kind = enum {
    /// A path, absolute or relative to the document's directory (`file:` accepted).
    local,
    /// A base64 `data:` URL.
    data,
    /// `http:`/`https:`/`//host/...`: fetched in M5 task 3. The placeholder stays until then.
    remote,
    /// Anything else: not an image source a reader may load.
    invalid,
};

pub const PathError = error{
    NameTooLong,
    Empty,
    NotLocal,
};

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
    if (!std.ascii.startsWithIgnoreCase(href, "data:")) return null;
    const comma = std.mem.indexOfScalar(u8, href, ',') orelse return null;
    const metadata = href["data:".len..comma];
    // `;base64` is a parameter anywhere in the metadata (`data:image/png;charset=utf-8;base64,`).
    var params = std.mem.splitScalar(u8, metadata, ';');
    _ = params.next(); // the media type
    var base64 = false;
    while (params.next()) |param| {
        if (std.ascii.eqlIgnoreCase(param, "base64")) base64 = true;
    }
    if (!base64) return null;
    return .{ .payload = href[comma + 1 ..] };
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

/// The path `href` names, relative to `dir` (the document's directory) when it isn't absolute,
/// written into `out`. Query and fragment parts are dropped (`logo.png?raw=true`), as browsers do;
/// percent escapes (`%20`) are decoded. A `file:` URL may be absolute (`file:/a/b`,
/// `file:///a/b`, `file://localhost/a/b`, `file://localhost` only) or relative (`file:a.png`).
/// A `file:` URL with another host is `error.NotLocal`.
pub fn resolveLocal(href: []const u8, dir: []const u8, out: []u8) PathError![]const u8 {
    assert(out.len > 0);
    var rest = trimQueryAndFragment(href);
    var absolute = false;
    if (std.ascii.startsWithIgnoreCase(rest, "file:")) {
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

/// The document directory `path` names (`""` when it has none).
pub fn directory(path: []const u8) []const u8 {
    return std.fs.path.dirname(path) orelse "";
}

/// A cache key for `href` in document directory `dir`. A data URL keys on its bytes alone, so
/// the same inline image is decoded once for every document that carries it.
pub fn key(dir: []const u8, href: []const u8) u64 {
    if (kind(href) == .data) return std.hash.Wyhash.hash(0, href);
    var hasher: std.hash.Wyhash = .init(0);
    hasher.update(dir);
    hasher.update(&[_]u8{0});
    hasher.update(href);
    return hasher.final();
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

test "key: same source and directory compare equal, documents and data differ" {
    try testing.expectEqual(key("/a", "x.png"), key("/a", "x.png"));
    try testing.expect(key("/a", "x.png") != key("/b", "x.png"));
    try testing.expectEqual(key("/a", "data:image/png;base64,AAAA"), key("/b", "data:image/png;base64,AAAA"));
    try testing.expect(key("/a", "x.png") != key("/a", "y.png"));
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
        _ = key("/docs", bytes[0..len]);
    }
}
