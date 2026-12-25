//! What the status line says (DESIGN §9, §17 `status_line`: the user's choice, M4 task 5a), and
//! its row shaped only when that changed. Control plane: `compose` picks the texts from the vim
//! machine, the notes and the document (the title used to echo them until 5a); the data plane
//! shapes them (`layout.status`) and draws them (`render.status_draw`).
//!
//! The left part, newest first, as Vim's command row: the open `:`/`/` line (its end kept in
//! view), else a hint's note (it lasts until the next key), a buffer command's message, a command's error, the mode message
//! (`-- VISUAL --`, `-- VISUAL LINE --`, `-- H-SCROLL --`, `-- PAN -- NN%`), else the last search's note. Errors
//! (`E486`, a refused command) are painted as Vim's `ErrorMsg`. The right part: the document's
//! path (`~` for the home directory), `[deleted]` / `[layout failed]`, then Vim's ruler position.
//!
//! Hot path: `compose` runs once a frame (a few formatted writes into fixed buffers, < 1 µs);
//! `Line.update` hashes the texts and shapes again only when they, the width or the scale changed.
//! Nothing allocates after `init`.
const std = @import("std");
const limits = @import("limits");
const layout = @import("layout");
const style = @import("style");
const text = @import("text");
const vim = @import("vim");
const search_mod = @import("search.zig");
const hints_mod = @import("hints.zig");
const docs = @import("docs.zig");
pub const CommandError = @import("frame_state.zig").CommandError;
/// The machine `compose` reads (for tools that compose without the vim module).
pub const Machine = vim.machine.Machine;

const assert = std.debug.assert;
const lines = text.lines;
const log = std.log.scoped(.status);

/// Vim's ruler position (`'ruler'`'s last field): `All` when the whole document is in view, `Top`
/// and `Bot` at the ends, else how far down the view's top is, as a whole percentage.
pub const Position = union(enum) {
    all,
    top,
    bottom,
    percent: u7,

    pub fn write(ruler: Position, out: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (ruler) {
            .all => try out.writeAll("All"),
            .top => try out.writeAll("Top"),
            .bottom => try out.writeAll("Bot"),
            .percent => |value| try out.print("{d}%", .{value}),
        }
    }
};

/// Vim's rule over pixels instead of lines: above = `scroll_64`, below = `scroll_max_64 −
/// scroll_64`, the percentage `above × 100 / (above + below)` rounded down (`get_rel_pos`), so
/// a view one pixel from the top says 0 % and one pixel from the bottom 99 %.
pub fn position(scroll_64: i32, scroll_max_64: i32) Position {
    assert(scroll_max_64 >= 0);
    if (scroll_max_64 == 0) return .all;
    if (scroll_64 <= 0) return .top;
    if (scroll_64 >= scroll_max_64) return .bottom;
    const percent = @divFloor(@as(i64, scroll_64) * 100, scroll_max_64);
    assert(percent >= 0 and percent <= 99);
    return .{ .percent = @intCast(percent) };
}

test position {
    try std.testing.expectEqual(Position.all, position(0, 0)); // Shorter than the view.
    try std.testing.expectEqual(Position.top, position(0, 6400));
    try std.testing.expectEqual(Position.top, position(-64, 6400)); // Rubber-band overshoot.
    try std.testing.expectEqual(Position.bottom, position(6400, 6400));
    try std.testing.expectEqual(Position{ .percent = 0 }, position(1, 6400));
    try std.testing.expectEqual(Position{ .percent = 50 }, position(3200, 6400));
    try std.testing.expectEqual(Position{ .percent = 99 }, position(6399, 6400));
    // A 16 Mpx tall document doesn't overflow.
    try std.testing.expectEqual(Position{ .percent = 49 }, position(std.math.maxInt(i32) / 2 - 1, std.math.maxInt(i32) - 1));
}

/// The document's states the right part flags.
pub const Flags = struct { gone: bool = false, layout_failed: bool = false };

/// Everything `compose` reads.
pub const Sources = struct {
    machine: *const vim.machine.Machine,
    search: search_mod.Note = .none,
    /// The pattern `search` is about.
    pattern: []const u8 = "",
    hint: hints_mod.Note = .{},
    command: ?CommandError = null,
    /// A buffer command's message or the document table's (M4 task 5b).
    buffer: ?*const docs.Message = null,
    /// The caret is in a refused math expression's source: the message to show (M7).
    math_error: ?[]const u8 = null,
    /// The caret is in a Mermaid fence that fell back to its source: why (M8's note).
    diagram_note: ?[]const u8 = null,
    /// `:ls`'s rows are over the page: the left part is Vim's hit-enter prompt.
    listing: bool = false,
    /// Interactive `:ls` is open: its typed filter (null: closed). Shown as `-- BUFFERS -- {filter}`.
    buffers_filter: ?[]const u8 = null,
    /// `gO` is open: its typed filter (null: closed). Shown in place of the mode message.
    outline_filter: ?[]const u8 = null,
    /// The diagram pan/zoom mode's zoom (M8, ADR-087), shown as a percentage in its mode message.
    pan_zoom: ?f32 = null,
    path: []const u8 = "",
    /// The user's home directory: a path inside it is shown from `~`.
    home: ?[]const u8 = null,
    flags: Flags = .{},
    position: Position = .all,
};

/// The two texts, in fixed buffers.
pub const Content = struct {
    left_buffer: [layout.status.left_bytes_max]u8 = undefined,
    left_len: u32 = 0,
    left_paint: style.theme.Paint = style.status.text,
    left_tail: bool = false,
    right_buffer: [layout.status.right_bytes_max]u8 = undefined,
    right_len: u32 = 0,

    pub fn input(content: *const Content) layout.status.Input {
        return .{
            .left = content.left_buffer[0..content.left_len],
            .left_paint = content.left_paint,
            .left_tail = content.left_tail,
            .right = content.right_buffer[0..content.right_len],
        };
    }
};

// Sized for the longest of each (`compose` asserts it never cuts).
comptime {
    assert(layout.status.left_bytes_max >= 1 + limits.command_line_bytes_max);
    assert(layout.status.left_bytes_max >= docs.Message.bytes_max);
    assert(layout.status.left_bytes_max >= hints_mod.Note.bytes_max and layout.status.left_bytes_max >= search_mod.Note.bytes_max);
    assert(layout.status.right_bytes_max >= limits.ipc_path_bytes_max + " [deleted] [layout failed]  100%".len);
}

pub fn compose(content: *Content, sources: Sources) void {
    var left: std.Io.Writer = .fixed(&content.left_buffer);
    content.left_paint = style.status.text;
    content.left_tail = false;
    writeLeft(&left, content, sources) catch unreachable; // Sized for the longest (comptime above).
    content.left_len = @intCast(left.buffered().len);
    var right: std.Io.Writer = .fixed(&content.right_buffer);
    writeRight(&right, sources) catch unreachable; // Sized for the longest path (comptime above).
    content.right_len = @intCast(right.buffered().len);
}

fn writeLeft(out: *std.Io.Writer, content: *Content, sources: Sources) std.Io.Writer.Error!void {
    const machine = sources.machine;
    if (machine.linePrompt()) |prompt| {
        content.left_tail = true;
        return out.print("{c}{s}", .{ prompt, machine.lineText() });
    }
    if (sources.buffers_filter) |filter| {
        content.left_paint = style.status.prompt_text;
        return out.print("-- BUFFERS -- {s}", .{filter});
    }
    if (sources.listing) {
        content.left_paint = style.status.prompt_text;
        return out.writeAll("Press any key to continue");
    }
    if (sources.outline_filter) |filter| {
        content.left_paint = style.status.prompt_text;
        return out.print("-- OUTLINE -- {s}", .{filter});
    }
    if (sources.hint.kind != .none) return sources.hint.write(out);
    if (sources.buffer) |message| {
        if (message.isError()) content.left_paint = style.status.error_text;
        return message.write(out);
    }
    if (sources.command) |err| {
        content.left_paint = style.status.error_text;
        return out.writeAll(commandMessage(err));
    }
    if (sources.math_error) |message| {
        content.left_paint = style.status.error_text;
        return out.writeAll(message);
    }
    if (sources.diagram_note) |message| {
        content.left_paint = style.status.error_text;
        return out.writeAll(message);
    }
    // Entering a mode replaces the last search's message, as in Vim.
    switch (machine.mode) {
        .hscroll => return out.writeAll("-- H-SCROLL -- h l 0 $, Esc leaves"),
        .pan => {
            const percent: u32 = if (sources.pan_zoom) |z| @intFromFloat(@round(z * 100)) else 100;
            return out.print("-- PAN -- {d}% hjkl pan, + - zoom, 0 reset, Esc leaves", .{percent});
        },
        .visual_char => return out.writeAll("-- VISUAL --"),
        .visual_line => return out.writeAll("-- VISUAL LINE --"),
        else => {},
    }
    if (sources.search != .none) {
        if (sources.search == .not_found) content.left_paint = style.status.error_text;
        return sources.search.write(sources.pattern, out);
    }
}

fn writeRight(out: *std.Io.Writer, sources: Sources) std.Io.Writer.Error!void {
    if (sources.path.len > 0) {
        const home = sources.home orelse "";
        const inside_home = home.len > 1 and std.mem.startsWith(u8, sources.path, home) and
            sources.path.len > home.len and sources.path[home.len] == '/';
        if (inside_home) try out.print("~{s}", .{sources.path[home.len..]}) else try out.writeAll(sources.path);
        if (sources.flags.gone) try out.writeAll(" [deleted]");
        if (sources.flags.layout_failed) try out.writeAll(" [layout failed]");
        try out.writeAll("  ");
    }
    try sources.position.write(out);
}

/// Vim's message for each error, its number where Vim has one.
fn commandMessage(err: CommandError) []const u8 {
    return switch (err) {
        error.UnknownCommand => "E492: Not an editor command",
        error.UnknownOption => "E518: Unknown option",
        error.InvalidValue => "E474: Invalid argument",
        error.TrailingCharacters => "E488: Trailing characters",
        error.ArgumentRequired => "E471: Argument required",
        error.CommandLineFull => "the command line is full: a key was dropped",
        error.NotYetImplemented => "not implemented yet (a later M4 task)",
        error.CaretKeysDropped => "keys came faster than frames: some were dropped",
        error.NoPreviousPattern => "E35: No previous regular expression",
        error.HintKeysDropped => "keys came faster than frames: some were dropped",
        error.JumpMarksDropped => "jumps came faster than frames: some left no jumplist entry",
        error.MarkKeysDropped => "marks came faster than frames: some were dropped",
        error.OutlineKeysDropped => "outline keys came faster than frames: some were dropped",
        error.ListingKeysDropped => "buffer list keys came faster than frames: some were dropped",
        error.NoDetails => "E490: No <details> here",
        error.DetailsLimit => "too many <details> to toggle",
    };
}

/// The status line's shaped row, kept until its texts, width or scale change.
pub const Line = struct {
    buffers: [2]lines.Buffers,
    laid: ?layout.status.Status = null,
    /// What `laid` was shaped from (`hashOf`).
    key: u64 = 0,
    /// The last shaping failed for this key: logged once, not retried every frame.
    failed_key: ?u64 = null,

    /// Startup: the two parts' buffers (≈ 4 KiB of path + 1 KiB of line, a few hundred KiB).
    pub fn init(line: *Line, gpa: std.mem.Allocator) error{OutOfMemory}!void {
        line.* = .{ .buffers = undefined };
        line.buffers[0] = try .init(gpa, layout.status.left_bytes_max, 2 * layout.status.left_bytes_max);
        errdefer line.buffers[0].deinit(gpa);
        line.buffers[1] = try .init(gpa, layout.status.right_bytes_max, 2 * layout.status.right_bytes_max);
    }

    pub fn deinit(line: *Line, gpa: std.mem.Allocator) void {
        line.buffers[1].deinit(gpa);
        line.buffers[0].deinit(gpa);
        line.* = undefined;
    }

    /// The row for `content` at this width and scale, shaped again only if one of them changed.
    /// Null: its shaping failed (logged once per content).
    pub fn update(line: *Line, pipeline: lines.Pipeline, content: *const Content, width_px: u32, scale: f32) ?*const layout.status.Status {
        assert(width_px > 0 and scale > 0);
        const input = content.input();
        const key = hashOf(input, width_px, scale);
        if (line.laid != null and line.key == key) return &line.laid.?;
        if (line.failed_key == key) return null;
        line.laid = layout.status.layoutStatus(pipeline, &line.buffers[0], &line.buffers[1], input, width_px, scale) catch |err| {
            log.err("the status line couldn't be shaped ({t}): not drawn", .{err});
            line.laid = null;
            line.failed_key = key;
            return null;
        };
        line.key = key;
        line.failed_key = null;
        return &line.laid.?;
    }

    fn hashOf(input: layout.status.Input, width_px: u32, scale: f32) u64 {
        var hasher: std.hash.Wyhash = .init(0);
        hasher.update(input.left);
        hasher.update(&.{ 0, @backingInt(input.left_paint), @intFromBool(input.left_tail) });
        hasher.update(input.right);
        hasher.update(std.mem.asBytes(&width_px));
        hasher.update(std.mem.asBytes(&scale));
        return hasher.final();
    }
};

/// One `:ls` row's facts (`composeListing`).
pub const ListingEntry = struct {
    number: u32,
    /// The window's view shows it (`%`); the one shown before (`#`).
    current: bool,
    /// A tab shows it (`a`, Vim's buffer in a window), else it's hidden (`h`).
    visible: bool,
    alternate: bool,
    path: []const u8,
    /// The source line at the top of where its view stands (Vim's cursor line).
    line: u32,
};

/// A name longer than this is cut at its start, with Vim's `<`.
pub const name_bytes_max = 200;
const listing_row_bytes_max = 3 + 7 + name_bytes_max + 4 + 40 + "line ".len + 10;

comptime {
    assert(layout.status.listing_bytes_max >= ":ls".len + limits.docs_max * (1 + listing_row_bytes_max));
}

/// The name a `:ls` row shows for `path`: from `~` when it's inside `home`, cut at its start
/// with Vim's `<` (on a UTF-8 boundary) when it's over `name_bytes_max`, control characters
/// replaced by `?` (a row is a line). Returns the slice of `out` holding it.
pub fn displayName(path: []const u8, home: ?[]const u8, out: *[name_bytes_max]u8) []const u8 {
    const dir = home orelse "";
    const inside_home = dir.len > 1 and std.mem.startsWith(u8, path, dir) and path.len > dir.len and path[dir.len] == '/';
    const tail = if (inside_home) path[dir.len..] else path;
    var shown = tail;
    var prefix: []const u8 = if (inside_home) "~" else "";
    if (prefix.len + shown.len > name_bytes_max) {
        var from = shown.len - (name_bytes_max - 1);
        while (from < shown.len and shown[from] & 0xC0 == 0x80) from += 1;
        shown = shown[from..];
        prefix = "<";
    }
    @memcpy(out[0..prefix.len], prefix);
    var len: usize = prefix.len;
    for (shown) |byte| {
        out[len] = if (byte < 0x20 or byte == 0x7F) '?' else byte;
        len += 1;
    }
    return out[0..len];
}

fn writeName(row: *std.Io.Writer, path: []const u8, home: ?[]const u8) void {
    var buffer: [name_bytes_max]u8 = undefined;
    const shown = displayName(path, home, &buffer);
    row.writeAll(shown) catch unreachable; // `listing_row_bytes_max` holds the longest.
}

/// Vim's `:ls` rows without the `:ls` header: each entry's `path` is already its displayed name
/// (`displayName`), one row per buffer, `{n:3}{u}{%#}{ah}{ro}{+} "name"` padded to column 40 and
/// `line N`. mdr has no unlisted, read-only-flagged or modified buffers, so those columns are
/// blank; every listed buffer is loaded, so it's `a` (in a tab) or `h` (hidden).
pub fn composeListingRows(out: *std.Io.Writer, entries: []const ListingEntry) std.Io.Writer.Error!void {
    for (entries) |entry| {
        assert(entry.path.len <= name_bytes_max);
        try out.writeByte('\n');
        var row_buffer: [listing_row_bytes_max]u8 = undefined;
        var row: std.Io.Writer = .fixed(&row_buffer);
        const flag: u8 = if (entry.current) '%' else if (entry.alternate) '#' else ' ';
        const active: u8 = if (entry.visible) 'a' else 'h';
        row.print("{d:>3} {c}{c}   \"", .{ entry.number, flag, active }) catch unreachable; // Sized for it.
        row.writeAll(entry.path) catch unreachable;
        row.writeByte('"') catch unreachable;
        // Vim's column 40, counted in characters, at least one space.
        const width = std.unicode.utf8CountCodepoints(row.buffered()) catch row.buffered().len;
        for (0..if (width < 40) 40 - width else 1) |_| row.writeByte(' ') catch unreachable;
        row.print("line {d}", .{entry.line}) catch unreachable;
        try out.writeAll(row.buffered());
    }
}

/// Vim's `:ls` (`buflist_list`), the user's choice of look (ADR-058): the command typed, then per
/// buffer `{n:3}{u}{%#}{ah}{ro}{+} "name"` padded to column 40 and `line N`. Paths are shown with
/// `displayName` (`~`, cuts, control characters as `?`).
pub fn composeListing(out: *std.Io.Writer, entries: []const ListingEntry, home: ?[]const u8) std.Io.Writer.Error!void {
    try out.writeAll(":ls");
    for (entries) |entry| {
        var name_buffer: [name_bytes_max]u8 = undefined;
        var shown = entry;
        shown.path = displayName(entry.path, home, &name_buffer);
        try composeListingRows(out, &.{shown});
    }
}

/// One `:marks` row's facts (M4 task 7): Vim's `{letter} {line} {text}`.
pub const MarkEntry = struct {
    letter: u8,
    /// The source line the mark's anchor block starts on, 1-based.
    line: u32,
    /// The source line's text, or the document's path when it isn't the shown one. Control
    /// characters become `?`.
    text: []const u8,
};

/// Vim's `:marks` (`marks.c`), the user's choice of look: the command typed, then one row per
/// mark, `{letter} {line:>5} {text}`. A mark in another document shows that document's path.
/// The text is cut to `mark_text_bytes_max` on a UTF-8 boundary.
pub fn composeMarks(out: *std.Io.Writer, entries: []const MarkEntry) std.Io.Writer.Error!void {
    try out.writeAll(":marks");
    if (entries.len == 0) return out.writeAll("\n  no marks");
    for (entries) |entry| {
        try out.writeAll("\n ");
        try out.writeByte(entry.letter);
        try out.print(" {d:>5}  ", .{entry.line});
        var shown = entry.text[0..@min(entry.text.len, mark_text_bytes_max)];
        while (shown.len < entry.text.len and shown.len > 0 and entry.text[shown.len] & 0xC0 == 0x80) {
            shown = entry.text[0 .. shown.len - 1];
        }
        for (shown) |byte| try out.writeByte(if (byte < 0x20 or byte == 0x7F) '?' else byte);
        if (shown.len < entry.text.len) try out.writeAll("…");
    }
}

const mark_text_bytes_max = 80;

/// `:ls`'s rows shaped (`layout.status.layoutListing`), kept until the text, width or scale change.
pub const Listing = struct {
    buffers: lines.Buffers,
    text_buffer: [layout.status.listing_bytes_max]u8 = undefined,
    text_len: u32 = 0,
    laid: ?layout.status.Listing = null,
    key: u64 = 0,
    failed_key: ?u64 = null,

    /// Startup: the rows' shaping buffers (a few MiB of address space, touched as rows are shaped).
    pub fn init(listing: *Listing, gpa: std.mem.Allocator) error{OutOfMemory}!void {
        listing.* = .{ .buffers = try .init(gpa, layout.status.listing_bytes_max, 2 * layout.status.listing_bytes_max) };
    }

    pub fn deinit(listing: *Listing, gpa: std.mem.Allocator) void {
        listing.buffers.deinit(gpa);
        listing.* = undefined;
    }

    /// Composes the rows for `entries` (shaped by the next `update`).
    pub fn set(listing: *Listing, entries: []const ListingEntry, home: ?[]const u8) void {
        var out: std.Io.Writer = .fixed(&listing.text_buffer);
        composeListing(&out, entries, home) catch unreachable; // Sized for `docs_max` rows (comptime above).
        listing.text_len = @intCast(out.buffered().len);
    }

    /// The rows were composed into `text_buffer` itself (`:marks`, `gO` write there directly);
    /// keeps `len` of it. The next `update` shapes them.
    pub fn setComposed(listing: *Listing, len: usize) void {
        assert(len > 0 and len <= listing.text_buffer.len);
        listing.text_len = @intCast(len);
    }

    pub fn update(listing: *Listing, pipeline: lines.Pipeline, width_px: u32, scale: f32) ?*const layout.status.Listing {
        assert(width_px > 0 and scale > 0 and listing.text_len > 0);
        const bytes = listing.text_buffer[0..listing.text_len];
        var hasher: std.hash.Wyhash = .init(1);
        hasher.update(bytes);
        hasher.update(std.mem.asBytes(&width_px));
        hasher.update(std.mem.asBytes(&scale));
        const key = hasher.final();
        if (listing.laid != null and listing.key == key) return &listing.laid.?;
        if (listing.failed_key == key) return null;
        listing.laid = layout.status.layoutListing(pipeline, &listing.buffers, bytes, width_px, scale) catch |err| {
            log.err(":ls couldn't be shaped ({t}): not drawn", .{err});
            listing.laid = null;
            listing.failed_key = key;
            return null;
        };
        listing.key = key;
        listing.failed_key = null;
        return &listing.laid.?;
    }
};

test "displayName: home shortening, UTF-8 cuts with <, control characters become ?" {
    var buffer: [name_bytes_max]u8 = undefined;
    try testing.expectEqualStrings("~/docs/README.md", displayName("/home/u/docs/README.md", "/home/u", &buffer));
    try testing.expectEqualStrings("/srv/a.md", displayName("/srv/a.md", "/home/u", &buffer));
    try testing.expectEqualStrings("/home/user2/a.md", displayName("/home/user2/a.md", "/home/u", &buffer)); // Not inside home.
    try testing.expectEqualStrings("/p/a?b.md", displayName("/p/a\nb.md", null, &buffer));
    // A name far too long is cut at its start with `<`, never inside a UTF-8 character.
    var long: [260]u8 = undefined;
    long[0] = '/';
    @memset(long[1..], 'n');
    long[5] = 0xC3;
    long[6] = 0xA9;
    const shown = displayName(&long, null, &buffer);
    try testing.expect(shown.len <= name_bytes_max);
    try testing.expect(std.mem.startsWith(u8, shown, "<"));
    try testing.expect(std.unicode.utf8ValidateSlice(shown));
    // Inside the home the `~` prefix counts toward the limit too.
    var home_long: [260]u8 = undefined;
    @memcpy(home_long[0.."/home/u/".len], "/home/u/");
    @memset(home_long["/home/u/".len..], 'x');
    const home_shown = displayName(&home_long, "/home/u", &buffer);
    try testing.expect(home_shown.len <= name_bytes_max);
    try testing.expect(std.mem.startsWith(u8, home_shown, "<"));
}

test "composeListingRows writes rows without the header, one per line" {
    var buffer: [2048]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try composeListingRows(&out, &.{
        .{ .number = 1, .current = true, .visible = true, .alternate = false, .path = "~/README.md", .line = 1 },
        .{ .number = 2, .current = false, .visible = false, .alternate = true, .path = "~/docs/DESIGN.md", .line = 737 },
    });
    try testing.expect(std.mem.startsWith(u8, out.buffered(), "\n  1 %a   \"~/README.md\""));
    try testing.expect(std.mem.indexOf(u8, out.buffered(), "\n  2 #h   \"~/docs/DESIGN.md\"") != null);
    try testing.expect(std.mem.indexOf(u8, out.buffered(), ":ls") == null);
    var empty: [16]u8 = undefined;
    var empty_out: std.Io.Writer = .fixed(&empty);
    try composeListingRows(&empty_out, &.{});
    try testing.expectEqualStrings("", empty_out.buffered());
}

test "composeListing: Vim's columns, flags, ~ and cut names, one row per buffer" {
    var buffer: [2048]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    var long: [300]u8 = undefined;
    @memset(&long, 'n');
    long[0] = '/';
    try composeListing(&out, &.{
        .{ .number = 1, .current = true, .visible = true, .alternate = false, .path = "/home/u/README.md", .line = 1 },
        .{ .number = 2, .current = false, .visible = false, .alternate = true, .path = "/p/docs/DESIGN.md", .line = 737 },
        .{ .number = 13, .current = false, .visible = true, .alternate = false, .path = "/p/a\nb.md", .line = 12 }, // In another tab.
        .{ .number = 14, .current = false, .visible = false, .alternate = false, .path = &long, .line = 3 },
    }, "/home/u");
    var rows = std.mem.splitScalar(u8, out.buffered(), '\n');
    try testing.expectEqualStrings(":ls", rows.next().?);
    const expected = [_][]const u8{ "  1 %a   \"~/README.md\"", "  2 #h   \"/p/docs/DESIGN.md\"", " 13  a   \"/p/a?b.md\"" };
    const lines_shown = [_][]const u8{ "line 1", "line 737", "line 12" };
    for (expected, lines_shown) |start, end| {
        const row = rows.next().?;
        try testing.expect(std.mem.startsWith(u8, row, start));
        try testing.expect(std.mem.endsWith(u8, row, end));
        try testing.expectEqual(@as(?usize, 40), std.mem.indexOf(u8, row, "line ")); // Vim's column 40.
    }
    const cut = rows.next().?;
    try testing.expect(std.mem.startsWith(u8, cut, " 14  h   \"<nnn"));
    try testing.expect(std.mem.endsWith(u8, cut, "\" line 3"));
    try testing.expectEqual(null, rows.next());
}

test "composeMarks: letter, line, text; control characters; a cut row" {
    var buffer: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    var long: [200]u8 = undefined;
    @memset(&long, 'x');
    long[90] = 0xC3; // "é" across the cut.
    long[91] = 0xA9;
    try composeMarks(&out, &.{
        .{ .letter = 'a', .line = 12, .text = "## A heading" },
        .{ .letter = 'b', .line = 340, .text = "/p/a\nb.md" },
        .{ .letter = 'c', .line = 5, .text = &long },
    });
    var rows = std.mem.splitScalar(u8, out.buffered(), '\n');
    try testing.expectEqualStrings(":marks", rows.next().?);
    try testing.expectEqualStrings(" a    12  ## A heading", rows.next().?);
    try testing.expectEqualStrings(" b   340  /p/a?b.md", rows.next().?);
    const cut = rows.next().?;
    try testing.expect(std.mem.startsWith(u8, cut, " c     5  "));
    try testing.expect(std.mem.endsWith(u8, cut, "…"));
    try testing.expect(std.unicode.utf8ValidateSlice(cut)); // Never cut inside a character.
    try testing.expectEqual(null, rows.next());
    var empty: [64]u8 = undefined;
    var empty_out: std.Io.Writer = .fixed(&empty);
    try composeMarks(&empty_out, &.{});
    try testing.expectEqualStrings(":marks\n  no marks", empty_out.buffered());
}

const testing = std.testing;

fn composed(sources: Sources) Content {
    var content: Content = .{};
    compose(&content, sources);
    return content;
}

test "compose: the open line wins and keeps its end in view; the ruler always shows" {
    var machine: vim.machine.Machine = .{};
    for (":set bg=dark") |char| _ = machine.feed(.{ .char = char });
    const content = composed(.{ .machine = &machine, .search = .{ .not_found = .{ .prompt = '/' } }, .pattern = "x", .path = "/home/u/docs/README.md", .home = "/home/u", .position = .{ .percent = 42 } });
    try testing.expectEqualStrings(":set bg=dark", content.input().left);
    try testing.expect(content.left_tail);
    try testing.expectEqual(style.status.text, content.left_paint);
    try testing.expectEqualStrings("~/docs/README.md  42%", content.input().right);
}

test "compose: notes newest first, errors painted as Vim's ErrorMsg, the mode message over a search's" {
    var machine: vim.machine.Machine = .{};
    var content = composed(.{ .machine = &machine, .search = .{ .not_found = .{ .prompt = '/' } }, .pattern = "zzq" });
    try testing.expectEqualStrings("E486: Pattern not found: zzq", content.input().left);
    try testing.expectEqual(style.status.error_text, content.left_paint);
    try testing.expectEqualStrings("All", content.input().right); // No path: the daemon's empty document.

    content = composed(.{ .machine = &machine, .search = .{ .not_found = .{ .prompt = '/' } }, .pattern = "zzq", .command = error.UnknownCommand });
    try testing.expectEqualStrings("E492: Not an editor command", content.input().left);

    content = composed(.{ .machine = &machine, .search = .{ .not_found = .{ .prompt = '/' } }, .hint = .{ .kind = .empty }, .command = error.UnknownCommand });
    try testing.expectEqualStrings("no hint targets in view", content.input().left);
    try testing.expectEqual(style.status.text, content.left_paint);

    machine.mode = .visual_line;
    content = composed(.{ .machine = &machine, .search = .{ .not_found = .{ .prompt = '/' } }, .pattern = "zzq" });
    try testing.expectEqualStrings("-- VISUAL LINE --", content.input().left); // The mode replaces the search's message.
    try testing.expectEqual(style.status.text, content.left_paint);
    machine.mode = .pan;
    content = composed(.{ .machine = &machine, .pan_zoom = 1.25 });
    try testing.expectEqualStrings("-- PAN -- 125% hjkl pan, + - zoom, 0 reset, Esc leaves", content.input().left);
    machine.mode = .normal;
    content = composed(.{ .machine = &machine });
    try testing.expectEqualStrings("", content.input().left);
}

test "compose: buffers filter shows -- BUFFERS --" {
    const machine: vim.machine.Machine = .{};
    const content = composed(.{ .machine = &machine, .buffers_filter = "des" });
    try testing.expectEqualStrings("-- BUFFERS -- des", content.input().left);
    try testing.expectEqual(style.status.prompt_text, content.left_paint);
    const empty = composed(.{ .machine = &machine, .buffers_filter = "" });
    try testing.expectEqualStrings("-- BUFFERS -- ", empty.input().left);
    try testing.expectEqual(style.status.prompt_text, empty.left_paint);
}

test "compose: a caret on a refused math expression shows its error" {
    var machine: vim.machine.Machine = .{};
    const content = composed(.{ .machine = &machine, .math_error = "E: math parse error (showing the TeX source)" });
    try testing.expectEqualStrings("E: math parse error (showing the TeX source)", content.input().left);
    try testing.expectEqual(style.status.error_text, content.left_paint);
}

test "compose: a caret in a Mermaid source fallback shows its note" {
    var machine: vim.machine.Machine = .{};
    const content = composed(.{ .machine = &machine, .diagram_note = "Mermaid: diagram could not be drawn (showing the source)" });
    try testing.expectEqualStrings("Mermaid: diagram could not be drawn (showing the source)", content.input().left);
    try testing.expectEqual(style.status.error_text, content.left_paint);
}

test "compose: the right part's path and flags" {
    var machine: vim.machine.Machine = .{};
    const flags: Flags = .{ .gone = true, .layout_failed = true };
    var content = composed(.{ .machine = &machine, .path = "/srv/a.md", .home = "/home/u", .flags = flags, .position = .top });
    try testing.expectEqualStrings("/srv/a.md [deleted] [layout failed]  Top", content.input().right);
    // A sibling directory that only starts like the home isn't inside it.
    content = composed(.{ .machine = &machine, .path = "/home/user2/a.md", .home = "/home/u", .position = .bottom });
    try testing.expectEqualStrings("/home/user2/a.md  Bot", content.input().right);
    // The longest path fits.
    const long: [limits.ipc_path_bytes_max]u8 = @splat('a');
    content = composed(.{ .machine = &machine, .path = &long, .flags = flags, .position = .{ .percent = 99 } });
    try testing.expect(std.mem.endsWith(u8, content.input().right, "[layout failed]  99%"));
}
