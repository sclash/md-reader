//! Grammar discovery and the grammar table (DESIGN §11, ADR-073).
//!
//! Search order, first match wins:
//!   1. every `$MDR_GRAMMAR_PATH` entry (colon-separated),
//!   2. `$XDG_DATA_HOME/mdr/grammars`,
//!   3. the directory the Nix package wrapper injects (`$MDR_GRAMMAR_DIR`).
//! nvim-treesitter's parser/queries roots are planned but not implemented: they need a
//! `:set nvimgrammars` option, which does not exist yet.
//!
//! In each root three layouts are tried, in this order:
//!   - `<root>/<lang>/parser` (the dev shell's grammar packages, a shared object despite the
//!     name; queries at `<root>/<lang>/queries/`),
//!   - `<root>/<lang>.so` and `<root>/libtree-sitter-<lang>.so` (queries at
//!     `<root>/queries/<lang>/`).
//! A path is never relative to a document (AGENTS.md "Never"). The first candidate that exists
//! wins; a broken grammar is logged once and recorded as a failure, so later blocks of the same
//! language cost one table lookup, not another `dlopen`.
//!
//! A language whose ABI version is outside the runtime's `[13, 15]` range is skipped with one
//! warning. A missing grammar is silent: plain monospace is the fallback (DESIGN §11).
//!
//! Loading is lazy (the documented exception, ADR-010): the table reserves its slots at startup,
//! and the first code block of a language fills one. Entries never move or disappear, so a
//! returned `*const Grammar` stays valid for the process. `get` is safe from several threads;
//! the returned grammar is immutable afterwards.
const std = @import("std");
const c = @import("c_ts");
const limits = @import("limits");
const aliases = @import("aliases.zig");

const log = std.log.scoped(.highlight);

/// The layout a grammar was found in; tells `queryPath` where its `highlights.scm` lives.
pub const Layout = enum {
    /// `<root>/<lang>/parser` + `<root>/<lang>/queries/`.
    package,
    /// `<root>/<lang>.so` + `<root>/queries/<lang>/`.
    flat,
    /// `<root>/libtree-sitter-<lang>.so` + `<root>/queries/<lang>/`.
    lib_flat,
};

pub const Grammar = struct {
    /// Owned by the shared object, which stays open for the process lifetime.
    language: *const c.TSLanguage,
    abi_version: u32,
    /// The search root this grammar came from (process-lifetime; see `Search`).
    root: []const u8,
    layout: Layout,

    /// `<root>/<lang>/queries/highlights.scm` or `<root>/queries/<lang>/highlights.scm`,
    /// written into `buffer`. Null when the combined path does not fit.
    pub fn queryPath(grammar: *const Grammar, language: []const u8, buffer: []u8) ?[]const u8 {
        return switch (grammar.layout) {
            .package => std.fmt.bufPrint(buffer, "{s}/{s}/queries/highlights.scm", .{ grammar.root, language }) catch null,
            .flat, .lib_flat => std.fmt.bufPrint(buffer, "{s}/queries/{s}/highlights.scm", .{ grammar.root, language }) catch null,
        };
    }
};

pub const Failure = enum {
    /// No candidate path could be opened. Silent (plain monospace).
    not_found,
    /// The file opened but does not export `tree_sitter_<lang>`.
    symbol_missing,
    /// The grammar's language ABI is outside the runtime's range.
    abi,
};

/// Ordered search roots. Storage lives in the caller's `Search` (or points at process-lifetime
/// environment strings), so a `Grammar` returned from its set keeps a valid `root`.
pub const Search = struct {
    storage: [limits.grammar_roots_max][]const u8 = undefined,
    len: u8 = 0,

    /// Splits `MDR_GRAMMAR_PATH` and appends the fixed roots in DESIGN §11's order.
    /// Empty entries are ignored; past `limits.grammar_roots_max` the extra roots are dropped.
    pub fn init(grammar_path: ?[]const u8, data_grammars: ?[]const u8, injected: ?[]const u8) Search {
        var search: Search = .{};
        if (grammar_path) |path| {
            var entries = std.mem.splitScalar(u8, path, ':');
            while (entries.next()) |entry| {
                if (entry.len == 0) continue;
                _ = search.add(entry);
            }
        }
        if (data_grammars) |dir| _ = search.add(dir);
        if (injected) |dir| _ = search.add(dir);
        return search;
    }

    /// Appends one root. False when the table is full (the limit is explicit, never growth).
    pub fn add(search: *Search, root: []const u8) bool {
        if (search.len == limits.grammar_roots_max) return false;
        search.storage[search.len] = root;
        search.len += 1;
        return true;
    }

    pub fn roots(search: *const Search) []const []const u8 {
        return search.storage[0..search.len];
    }
};

const Entry = struct {
    name: [limits.grammar_name_bytes_max]u8 = undefined,
    name_len: u8 = 0,
    state: union(enum) {
        loaded: Grammar,
        failed: Failure,
    } = .{ .failed = .not_found },
};

/// The resident grammar table: fixed slots, one entry per attempted language (loaded or failed).
pub const GrammarSet = struct {
    io: std.Io,
    search: Search,
    entries: [limits.grammars_max]Entry = undefined,
    len: u32 = 0,
    /// `grammars_max` was reached once; log it once, not on every code block.
    full_logged: bool = false,
    mutex: std.Io.Mutex = .init,

    pub fn init(io: std.Io, search: Search) GrammarSet {
        return .{ .io = io, .search = search };
    }

    /// The grammar for a fence's info string, loading it on first use. Null: no usable grammar
    /// (missing, broken or ABI-mismatched); the caller renders plain monospace.
    pub fn get(set: *GrammarSet, info: []const u8) ?*const Grammar {
        var lower: [limits.grammar_name_bytes_max]u8 = undefined;
        const language = aliases.canonical(info, &lower) orelse return null;
        set.mutex.lockUncancelable(set.io);
        defer set.mutex.unlock(set.io);
        if (set.find(language)) |entry| return switch (entry.state) {
            .loaded => |*grammar| grammar,
            .failed => null,
        };
        if (set.len == limits.grammars_max) {
            if (!set.full_logged) {
                set.full_logged = true;
                log.warn("grammar table full ({d}); {s} and later languages render plain", .{ limits.grammars_max, language });
            }
            return null;
        }
        const entry = &set.entries[set.len];
        set.len += 1;
        @memcpy(entry.name[0..language.len], language);
        entry.name_len = @intCast(language.len);
        entry.state = if (set.load(language)) |grammar| .{ .loaded = grammar } else |err| .{ .failed = switch (err) {
            error.not_found => .not_found,
            error.symbol_missing => .symbol_missing,
            error.abi => .abi,
        } };
        return switch (entry.state) {
            .loaded => |*grammar| grammar,
            .failed => null,
        };
    }

    fn find(set: *GrammarSet, language: []const u8) ?*Entry {
        for (set.entries[0..set.len]) |*entry| {
            if (std.mem.eql(u8, entry.name[0..entry.name_len], language)) return entry;
        }
        return null;
    }

    /// Tries every root and layout. The first candidate that `dlopen`s is authoritative: a
    /// wrong symbol or an incompatible ABI there is a configuration error, not a reason to keep
    /// searching. `error` carries the failure kind for the entry.
    fn load(set: *GrammarSet, language: []const u8) error{ not_found, symbol_missing, abi }!Grammar {
        var path_buffer: [limits.grammar_path_bytes_max]u8 = undefined;
        var symbol_buffer: [limits.grammar_name_bytes_max + 16]u8 = undefined;
        const symbol = aliases.symbolName(language, &symbol_buffer) orelse return error.not_found;
        for (set.search.roots()) |root| {
            for ([_]Layout{ .package, .flat, .lib_flat }) |layout| {
                const path = candidatePath(&path_buffer, root, language, layout) orelse continue;
                var lib = std.DynLib.open(path) catch continue;
                const exported = lib.lookup(*const fn () callconv(.c) *const c.TSLanguage, symbol);
                if (exported == null) {
                    log.warn("grammar {s}: {s} has no {s}", .{ language, path, symbol });
                    lib.close();
                    return error.symbol_missing;
                }
                const grammar_language = exported.?();
                const version = c.ts_language_abi_version(grammar_language);
                if (!supportsAbi(version)) {
                    log.warn("grammar {s}: language ABI {d} is outside {d}–{d}", .{
                        language, version, minAbi(), maxAbi(),
                    });
                    lib.close();
                    return error.abi;
                }
                return .{
                    .language = grammar_language,
                    .abi_version = version,
                    .root = root,
                    .layout = layout,
                };
            }
        }
        return error.not_found;
    }
};

/// The candidate path for one layout, or null when it does not fit `buffer`. Separate from the
/// loop so each `bufPrint` format is comptime-known.
fn candidatePath(buffer: []u8, root: []const u8, language: []const u8, layout: Layout) ?[]const u8 {
    return switch (layout) {
        .package => std.fmt.bufPrint(buffer, "{s}/{s}/parser", .{ root, language }) catch null,
        .flat => std.fmt.bufPrint(buffer, "{s}/{s}.so", .{ root, language }) catch null,
        .lib_flat => std.fmt.bufPrint(buffer, "{s}/libtree-sitter-{s}.so", .{ root, language }) catch null,
    };
}

pub fn minAbi() u32 {
    return @intCast(c.TREE_SITTER_MIN_COMPATIBLE_LANGUAGE_VERSION);
}

pub fn maxAbi() u32 {
    return @intCast(c.TREE_SITTER_LANGUAGE_VERSION);
}

/// The runtime's accepted grammar ABI range. Exposed so the boundary is unit-tested without a
/// crafted shared object.
pub fn supportsAbi(version: u32) bool {
    return version >= minAbi() and version <= maxAbi();
}

const testing = std.testing;

test "grammar: the runtime's ABI range brackets current grammars" {
    try testing.expectEqual(@as(u32, 13), minAbi());
    try testing.expectEqual(@as(u32, 15), maxAbi());
    try testing.expect(!supportsAbi(minAbi() - 1));
    try testing.expect(supportsAbi(minAbi()));
    try testing.expect(supportsAbi(maxAbi()));
    try testing.expect(!supportsAbi(maxAbi() + 1));
}

/// The dev shell's zig grammar (`$MDR_GRAMMAR_DIR/zig/parser`), or null outside it.
fn devGrammarPath(buffer: []u8) ?[]const u8 {
    const dir = std.c.getenv("MDR_GRAMMAR_DIR") orelse return null;
    return std.fmt.bufPrint(buffer, "{s}/zig/parser", .{std.mem.span(dir)}) catch null;
}

test "grammar: loads the dev shell's zig grammar and reports its ABI" {
    const dir_c = std.c.getenv("MDR_GRAMMAR_DIR") orelse return error.SkipZigTest;
    const dir = std.mem.span(dir_c);
    var set = GrammarSet.init(testing.io, Search.init(null, null, dir));
    const grammar = set.get("Zig") orelse return error.GrammarNotLoaded;
    try testing.expect(supportsAbi(grammar.abi_version));
    try testing.expect(c.ts_language_symbol_count(grammar.language) > 0);
    var query_buffer: [limits.grammar_path_bytes_max]u8 = undefined;
    const query = grammar.queryPath("zig", &query_buffer) orelse return error.PathTooLong;
    try testing.expect(std.mem.endsWith(u8, query, "/zig/queries/highlights.scm"));
    // The second lookup is the cached entry, not another dlopen.
    try testing.expect(grammar == set.get("zig").?);
}

test "grammar: flat and lib-flat layouts, in search order" {
    var source_buffer: [limits.grammar_path_bytes_max]u8 = undefined;
    const source = devGrammarPath(&source_buffer) orelse return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "a");
    try tmp.dir.createDirPath(testing.io, "b");
    try std.Io.Dir.cwd().copyFile(source, tmp.dir, "a/zig.so", testing.io, .{});
    try std.Io.Dir.cwd().copyFile(source, tmp.dir, "b/libtree-sitter-zig.so", testing.io, .{});

    var root_buffer: [limits.grammar_path_bytes_max]u8 = undefined;
    const root_a = try std.fmt.bufPrint(&root_buffer, ".zig-cache/tmp/{s}/a", .{tmp.sub_path});
    var root_buffer_b: [limits.grammar_path_bytes_max]u8 = undefined;
    const root_b = try std.fmt.bufPrint(&root_buffer_b, ".zig-cache/tmp/{s}/b", .{tmp.sub_path});

    var flat_set = GrammarSet.init(testing.io, Search.init(null, null, root_a));
    const flat = flat_set.get("zig") orelse return error.GrammarNotLoaded;
    try testing.expectEqual(Layout.flat, flat.layout);
    try testing.expect(std.mem.endsWith(u8, flat.root, "/a"));
    var query_buffer: [limits.grammar_path_bytes_max]u8 = undefined;
    const query = flat.queryPath("zig", &query_buffer) orelse return error.PathTooLong;
    try testing.expect(std.mem.endsWith(u8, query, "/queries/zig/highlights.scm"));

    var lib_set = GrammarSet.init(testing.io, Search.init(null, null, root_b));
    const lib_flat = lib_set.get("zig") orelse return error.GrammarNotLoaded;
    try testing.expectEqual(Layout.lib_flat, lib_flat.layout);
    try testing.expect(std.mem.endsWith(u8, lib_flat.root, "/b"));

    // A first root without the grammar falls through to the second.
    var fallback = Search.init(null, null, root_a);
    _ = fallback.add(root_b);
    var fallback_set = GrammarSet.init(testing.io, fallback);
    try testing.expectEqual(Layout.flat, fallback_set.get("zig").?.layout);

    // Package layout wins over a flat file in the same root.
    try tmp.dir.createDirPath(testing.io, "c/zig");
    try std.Io.Dir.cwd().copyFile(source, tmp.dir, "c/zig/parser", testing.io, .{});
    try std.Io.Dir.cwd().copyFile(source, tmp.dir, "c/zig.so", testing.io, .{});
    var package_root_buffer: [limits.grammar_path_bytes_max]u8 = undefined;
    const package_root = try std.fmt.bufPrint(&package_root_buffer, ".zig-cache/tmp/{s}/c", .{tmp.sub_path});
    var package_set = GrammarSet.init(testing.io, Search.init(null, null, package_root));
    try testing.expectEqual(Layout.package, package_set.get("zig").?.layout);
}

test "grammar: a missing grammar is a silent null, cached as one failure" {
    var set = GrammarSet.init(testing.io, Search.init(null, null, "/nonexistent/mdr/grammars"));
    try testing.expect(set.get("no_such_language") == null);
    try testing.expect(set.get("no_such_language") == null);
    try testing.expectEqual(@as(u32, 1), set.len);
}

test "grammar: the table refuses a 65th language and logs once" {
    var set = GrammarSet.init(testing.io, Search.init(null, null, "/nonexistent/mdr/grammars"));
    var name_buffer: [limits.grammar_name_bytes_max]u8 = undefined;
    var index: u32 = 0;
    while (index < limits.grammars_max) : (index += 1) {
        const name = try std.fmt.bufPrint(&name_buffer, "l{d}", .{index});
        try testing.expect(set.get(name) == null); // no grammar there; the entry is a failure
    }
    try testing.expectEqual(limits.grammars_max, set.len);
    try testing.expect(set.get("overflow") == null);
    try testing.expect(set.full_logged);
    try testing.expectEqual(limits.grammars_max, set.len);
}
