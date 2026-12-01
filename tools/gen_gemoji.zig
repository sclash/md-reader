//! Build-time generator (runs on the host, never shipped): turns gemoji's `db/emoji.json`
//! (pinned in build.zig.zon) into the `gemoji_table` module that `src/md/emoji.zig` searches.
//!
//!   gen_gemoji <emoji.json> <version> <out.zig>
//!
//! Layout (packed, ~42 KB for v4.1.0): every alias name concatenated in sorted order into
//! `names`, each emoji's UTF-8 once into `emoji`, and one 6-byte `Entry` per alias. Offsets are
//! u16 and lengths u8; the generator fails the build if gemoji ever outgrows that.
const std = @import("std");

const Record = struct {
    emoji: []const u8 = "",
    aliases: []const []const u8 = &.{},
};

const Alias = struct {
    name: []const u8,
    emoji_off: u16,
    emoji_len: u8,

    fn lessThan(_: void, a: Alias, b: Alias) bool {
        return std.mem.lessThan(u8, a.name, b.name);
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) {
        std.debug.print("usage: gen_gemoji <emoji.json> <version> <out.zig>\n", .{});
        std.process.exit(2);
    }
    const json = try std.Io.Dir.cwd().readFileAlloc(io, args[1], arena, .limited(4 << 20));
    const records = try std.json.parseFromSliceLeaky([]const Record, arena, json, .{ .ignore_unknown_fields = true });

    var emoji_blob: std.ArrayList(u8) = .empty;
    var aliases: std.ArrayList(Alias) = .empty;
    for (records) |record| {
        if (record.emoji.len == 0) continue; // custom image emoji (none in v4.1.0): stay text
        const off = try fit(u16, emoji_blob.items.len);
        try emoji_blob.appendSlice(arena, record.emoji);
        for (record.aliases) |name| {
            for (name) |ch| if (!isNameByte(ch)) return error.UnexpectedAliasByte;
            try aliases.append(arena, .{ .name = name, .emoji_off = off, .emoji_len = try fit(u8, record.emoji.len) });
        }
    }
    std.mem.sort(Alias, aliases.items, {}, Alias.lessThan);
    for (aliases.items[1..], aliases.items[0 .. aliases.items.len - 1]) |b, a| {
        if (std.mem.eql(u8, a.name, b.name)) return error.DuplicateAlias;
    }

    const file = try std.Io.Dir.cwd().createFile(io, args[3], .{});
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var writer = std.Io.File.Writer.init(file, io, &buffer);
    const out = &writer.interface;
    try out.print(
        \\//! Generated at build time by tools/gen_gemoji.zig from gemoji {s} db/emoji.json (MIT).
        \\//! Do not edit. `entries` is sorted by name (byte order) for binary search.
        \\pub const version = "{s}";
        \\pub const Entry = extern struct {{ name_off: u16, emoji_off: u16, name_len: u8, emoji_len: u8 }};
        \\pub const name_len_max = {d};
        \\
    , .{ args[2], args[2], maxNameLen(aliases.items) });
    try out.writeAll("pub const names = \"");
    for (aliases.items) |a| try out.writeAll(a.name); // [a-z0-9_+-] only: no escaping needed
    try out.writeAll("\";\npub const emoji = \"");
    for (emoji_blob.items) |byte| try out.print("\\x{x:0>2}", .{byte});
    try out.writeAll("\";\npub const entries = [_]Entry{\n");
    var name_off: usize = 0;
    for (aliases.items) |a| {
        try out.print("    .{{ .name_off = {d}, .emoji_off = {d}, .name_len = {d}, .emoji_len = {d} }},\n", .{
            try fit(u16, name_off), a.emoji_off, try fit(u8, a.name.len), a.emoji_len,
        });
        name_off += a.name.len;
    }
    try out.writeAll("};\n");
    try out.flush();
}

/// The bytes a shortcode name may contain; `src/md/emoji.zig` scans with the same set.
fn isNameByte(ch: u8) bool {
    return std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '_' or ch == '+' or ch == '-';
}

fn maxNameLen(aliases: []const Alias) usize {
    var max: usize = 0;
    for (aliases) |a| max = @max(max, a.name.len);
    return max;
}

fn fit(comptime T: type, value: usize) !T {
    return std.math.cast(T, value) orelse error.TableOverflow;
}
