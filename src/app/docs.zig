//! The document table (M4 task 5b, ADR-058; DESIGN §9 "Object model"): every open document, shown
//! or hidden. Hidden documents stay loaded and watched (+4.3 MB RSS for the 50 KB README, measured),
//! so going back to one costs a layout at most.
//!
//! `Buffers` is the table's bookkeeping, pure (no I/O, no allocation): Vim's buffer numbers (from 1,
//! never reused), the paths, which document was shown least recently (the eviction order, the
//! user's choice: a full table unloads the least recently shown hidden document), and the lookups of
//! `:b {n|name}`, `:bn`, `:bp`. `Doc` is one slot's document and live state, indexed by the same
//! `DocId`. All `limits.docs_max` slots are reserved at startup (address space only: 0.52 ms for 64,
//! measured).
const std = @import("std");
const limits = @import("limits");
const scheduler = @import("scheduler.zig");
const document_view = @import("document_view.zig");
const hscroll_mod = @import("hscroll.zig");
const pan_mod = @import("pan.zig");
const edit_trace = @import("edit_trace.zig");
const incoming = @import("incoming.zig");

const assert = std.debug.assert;

pub const DocId = scheduler.DocId;
pub const Pinned = std.StaticBitSet(limits.docs_max);

comptime {
    assert(limits.docs_max <= std.math.maxInt(DocId) + 1);
}

pub const Buffers = struct {
    /// Each slot's buffer number; 0: the slot is free.
    numbers: [limits.docs_max]u32 = @splat(0),
    /// When each slot was last shown (or opened), on `tick`'s clock: the eviction order.
    shown_ticks: [limits.docs_max]u64 = @splat(0),
    path_lens: [limits.docs_max]u16 = @splat(0),
    /// Absolute, symlink-free paths (main.zig and `:e` resolve them), so equal files compare equal.
    paths: [limits.docs_max][limits.ipc_path_bytes_max]u8 = undefined,
    number_last: u32 = 0,
    tick: u64 = 0,
    /// Bumped whenever a buffer is claimed or released; the `:ls` overlay closes when it changes.
    version: u32 = 0,

    comptime {
        assert(limits.ipc_path_bytes_max <= std.math.maxInt(u16));
    }

    fn bumpVersion(buffers: *Buffers) void {
        buffers.version +%= 1;
        if (buffers.version == 0) buffers.version = 1;
    }

    pub fn isUsed(buffers: *const Buffers, id: DocId) bool {
        return buffers.numbers[id] != 0;
    }

    pub fn path(buffers: *const Buffers, id: DocId) []const u8 {
        assert(buffers.isUsed(id));
        return buffers.paths[id][0..buffers.path_lens[id]];
    }

    pub fn number(buffers: *const Buffers, id: DocId) u32 {
        assert(buffers.isUsed(id));
        return buffers.numbers[id];
    }

    pub fn count(buffers: *const Buffers) u32 {
        var used: u32 = 0;
        for (buffers.numbers) |n| used += @intFromBool(n != 0);
        return used;
    }

    pub fn find(buffers: *const Buffers, wanted: []const u8) ?DocId {
        for (buffers.numbers, 0..) |n, id| {
            if (n != 0 and std.mem.eql(u8, buffers.path(@intCast(id)), wanted)) return @intCast(id);
        }
        return null;
    }

    pub fn byNumber(buffers: *const Buffers, wanted: u32) ?DocId {
        if (wanted == 0) return null;
        for (buffers.numbers, 0..) |n, id| if (n == wanted) return @intCast(id);
        return null;
    }

    pub const Claim = struct {
        id: DocId,
        /// The hidden document unloaded to make room (its number and path, for the message).
        evicted: ?struct { number: u32, path_len: u16 } = null,
    };

    /// A slot for `new_path` (not in the table: `find` first), numbered after every buffer so far.
    /// A free slot first, unless `pinned` (a free slot may still hold the daemon's empty document,
    /// shown). A full table unloads the least recently shown slot that isn't `pinned` (shown, or
    /// with a job in flight); its path stays in `paths` until the caller has said so
    /// (`evictedPath`). Null: every slot is pinned.
    pub fn claim(buffers: *Buffers, new_path: []const u8, pinned: Pinned) ?Claim {
        assert(new_path.len > 0 and new_path.len <= limits.ipc_path_bytes_max);
        assert(buffers.find(new_path) == null);
        var result: Claim = undefined;
        const free: ?DocId = for (buffers.numbers, 0..) |n, id| {
            if (n == 0 and !pinned.isSet(id)) break @intCast(id);
        } else null;
        if (free) |id| {
            result = .{ .id = id };
        } else {
            var oldest: ?DocId = null;
            for (buffers.shown_ticks, 0..) |shown, id| {
                if (pinned.isSet(id) or buffers.numbers[id] == 0) continue;
                if (oldest == null or shown < buffers.shown_ticks[oldest.?]) oldest = @intCast(id);
            }
            const id = oldest orelse return null;
            result = .{ .id = id, .evicted = .{ .number = buffers.numbers[id], .path_len = buffers.path_lens[id] } };
            // The evicted path moves to the slot's tail so the message can still quote it.
            std.mem.copyBackwards(u8, buffers.paths[id][buffers.paths[id].len - buffers.path_lens[id] ..], buffers.path(id));
        }
        buffers.number_last += 1;
        buffers.numbers[result.id] = buffers.number_last;
        @memcpy(buffers.paths[result.id][0..new_path.len], new_path);
        buffers.path_lens[result.id] = @intCast(new_path.len);
        buffers.noteShown(result.id);
        buffers.bumpVersion();
        return result;
    }

    /// The path `claim` evicted from `id`, until the slot's next claim. Its tail may overlap the
    /// new path when both are long: the caller quotes it at once.
    pub fn evictedPath(buffers: *const Buffers, id: DocId, path_len: u16) []const u8 {
        const slot = &buffers.paths[id];
        if (@as(usize, buffers.path_lens[id]) + path_len > slot.len) return "(a long path)";
        return slot[slot.len - path_len ..];
    }

    pub fn release(buffers: *Buffers, id: DocId) void {
        assert(buffers.isUsed(id));
        buffers.numbers[id] = 0;
        buffers.path_lens[id] = 0;
        buffers.shown_ticks[id] = 0;
        buffers.bumpVersion();
    }

    /// The buffer a window should show after `deleted` leaves: its alternate when that is another
    /// live buffer, else the lowest-numbered live buffer; null when none is left.
    pub fn fallback(buffers: *const Buffers, deleted: DocId, alternate: ?DocId) ?DocId {
        if (alternate) |alt| if (alt != deleted and buffers.isUsed(alt)) return alt;
        var lowest: ?DocId = null;
        for (buffers.numbers, 0..) |n, id| {
            const doc_id: DocId = @intCast(id);
            if (n == 0 or doc_id == deleted) continue;
            if (lowest == null or n < buffers.numbers[lowest.?]) lowest = doc_id;
        }
        return lowest;
    }

    /// `id` is shown now (or was just opened): it's the last the table would evict.
    pub fn noteShown(buffers: *Buffers, id: DocId) void {
        assert(buffers.isUsed(id));
        buffers.tick += 1;
        buffers.shown_ticks[id] = buffers.tick;
    }

    /// `:bn` (`count` > 0) and `:bp` (< 0): the buffer `|count|` steps away in number order,
    /// wrapping around, as Vim's.
    pub fn step(buffers: *const Buffers, from: DocId, steps: i32) DocId {
        assert(buffers.isUsed(from) and steps != 0);
        var at = from;
        var left = @abs(steps);
        // Each step is a scan for the nearest number above (or below), wrapping to the lowest (highest).
        while (left > 0) : (left -= 1) {
            const current = buffers.numbers[at];
            var best: ?DocId = null;
            var wrap: ?DocId = null;
            for (buffers.numbers, 0..) |n, id| {
                if (n == 0) continue;
                const ahead = if (steps > 0) n > current else n < current;
                if (ahead and (best == null or (if (steps > 0) n < buffers.numbers[best.?] else n > buffers.numbers[best.?]))) best = @intCast(id);
                if (wrap == null or (if (steps > 0) n < buffers.numbers[wrap.?] else n > buffers.numbers[wrap.?])) wrap = @intCast(id);
            }
            at = best orelse wrap.?;
        }
        return at;
    }

    /// The buffer with the lowest number, if any.
    pub fn first(buffers: *const Buffers) ?DocId {
        var lowest: ?DocId = null;
        for (buffers.numbers, 0..) |n, id| {
            if (n != 0 and (lowest == null or n < buffers.numbers[lowest.?])) lowest = @intCast(id);
        }
        return lowest;
    }

    pub const Match = union(enum) { one: DocId, none, many };

    /// `:b {name}`, Vim's way (`buflist_findpat`): the first of these that matches anything decides,
    /// and more than one match there is ambiguous (E93): the whole file name or path, a file name
    /// that starts with `name`, a path that ends with it, then a path that contains it.
    pub fn match(buffers: *const Buffers, name: []const u8) Match {
        assert(name.len > 0);
        const attempts = [_]*const fn ([]const u8, []const u8) bool{ Attempt.whole, Attempt.prefix, Attempt.suffix, Attempt.inside };
        for (attempts) |attempt| {
            var found: ?DocId = null;
            for (buffers.numbers, 0..) |n, id| {
                if (n == 0 or !attempt(buffers.path(@intCast(id)), name)) continue;
                if (found != null) return .many;
                found = @intCast(id);
            }
            if (found) |id| return .{ .one = id };
        }
        return .none;
    }

    const Attempt = struct {
        fn whole(full: []const u8, name: []const u8) bool {
            return std.mem.eql(u8, std.fs.path.basename(full), name) or std.mem.eql(u8, full, name);
        }
        fn prefix(full: []const u8, name: []const u8) bool {
            return std.mem.startsWith(u8, std.fs.path.basename(full), name);
        }
        fn suffix(full: []const u8, name: []const u8) bool {
            return std.mem.endsWith(u8, full, name);
        }
        fn inside(full: []const u8, name: []const u8) bool {
            return std.mem.indexOf(u8, full, name) != null;
        }
    };
};

/// Where a view stood in a document it left, kept with the document so going back lands there
/// (Vim's last position per buffer; the user's choice). A new version of a hidden document moves
/// it as it would move a view (scroll anchoring, h-scroll carried); the caret isn't kept (caret
/// and visual mode end when the view leaves).
pub const Place = struct {
    scroll_64: i32 = 0,
    hscroll: hscroll_mod.HScroll = .{},
    /// The diagram pan/zoom state (M8, ADR-087), kept with the document as h-scroll is.
    pan: pan_mod.Pan = .{},
    /// The layout lane `scroll_64` was measured in (the window that left it, ADR-060): shown in
    /// another window, it converts through a scroll anchor while that lane keeps its layout.
    lane: document_view.Lane = 0,
    /// `<details>` toggles (M5 task 4), one byte per `ir.Doc.details` entry (1 open, 2 closed,
    /// 0 the element's `open`). Kept with the document, as a browser's DOM state is: every view
    /// and lane of it sees the same fold.
    details: DetailsState = .{},
};

pub const DetailsState = struct {
    states: [limits.details_max]u8 = @splat(0),
    serial: u32 = 0,

    pub fn toggle(state: *DetailsState, ordinal: u32, open: bool) void {
        assert(ordinal < limits.details_max);
        state.states[ordinal] = if (open) 1 else 2;
        state.serial +%= 1;
        if (state.serial == 0) state.serial = 1;
    }
};

/// The text an nvim client streams for a document (DESIGN §8 "Source of truth").
pub const StreamedBuffer = struct {
    slot: incoming.SlotId,
    serial: u32,
    /// The newest text's hash: a disk version with the same text isn't parsed, and a BUFFER
    /// repeating it (nvim's after `:w`) isn't either.
    hash: u64,
};

/// One open document: its versions and layout, and its live-update state (DESIGN §8).
pub const Doc = struct {
    content: document_view.DocumentView,
    /// When the OPEN that asked for it arrived, until its first frame is presented (logged: the
    /// instance's share of the 30 ms open budget).
    opened_at: ?std.Io.Timestamp = null,
    /// The file was deleted or renamed away: the last render stays, and the status line says so.
    /// Cleared when a file job launched after the delete reads it.
    gone: bool = false,
    /// The epoch launched last when `gone` was set: that job may have read the file before the
    /// delete, so its success doesn't say the file is back.
    gone_epoch: u32 = 0,
    /// The epoch of the job launched last.
    launched_epoch: u32 = 0,
    /// The buffer an nvim client streams for it, which wins over the file until CLOSE.
    buffer: ?StreamedBuffer = null,
    /// What the next job reads: a newer buffer, or the disk (`launch` decides between them).
    buffer_dirty: bool = false,
    /// nvim's cursor line (1-based), kept in view after every new version while shown.
    cursor_line: ?u32 = null,
    /// The buffer the job in flight reads, if it reads one.
    job_buffer: ?StreamedBuffer = null,
    /// What caused the next job, and when (ADR-043): the newest BUFFER or OPEN, else the first
    /// file event or `:e` since the last launch.
    pending_stamp: ?edit_trace.Stamp = null,
    /// The version swapped in and not presented yet: its stamp, finished by the frame showing it.
    shown_stamp: ?edit_trace.Stamp = null,
    /// Where the window's view stood when it left this document (none while it shows it).
    place: Place = .{},
    /// A reload arrived while the back generation's image jobs still read its IR: launch it when
    /// they finish (`app/images.zig`, M5 task 1c). M3's scheduler has no such wait.
    reload_blocked: bool = false,
    /// The scheduler already reserved this follow-up epoch while the previous result was being
    /// shown; it waits for the retired generation's image jobs before clearing it.
    deferred_epoch: ?u32 = null,
    /// `:bd` deleted this buffer while a parse or image job was still running: the slot stays
    /// allocated (no number, not listed) until `Session.finishDeleteIfIdle` resets it.
    deleting: bool = false,

    /// Reserves the document's generations, in place; nothing is loaded.
    pub fn init(doc: *Doc) document_view.DocumentView.InitError!void {
        doc.* = .{ .content = undefined };
        try doc.content.init();
    }

    pub fn deinit(doc: *Doc) void {
        doc.content.deinit();
        doc.* = undefined;
    }

    /// Empty again, for another file (the table's eviction). No job may be in flight.
    pub fn reset(doc: *Doc) void {
        doc.content.reset();
        doc.* = .{ .content = doc.content };
    }

    /// Whether a version of it was ever shown (a document just opened has none until its first
    /// job finishes; the view keeps the previous document until then).
    pub fn loaded(doc: *const Doc) bool {
        return doc.content.shownConst().filled;
    }
};

/// What a buffer command or the table says on the status line, until the next key (Vim's messages;
/// errors are painted as Vim's `ErrorMsg`).
pub const Message = struct {
    kind: Kind,
    /// no_buffer, evicted: the buffer number.
    number: u32 = 0,
    /// no_match, many_matches: the name typed; cannot_open, evicted: the path. Cut at
    /// `text_bytes_max` with "…" at the front (a path's end says most). Zeroed, so two messages
    /// compare equal by value (`std.meta.eql`).
    text_buffer: [text_bytes_max]u8 = @splat(0),
    text_len: u8 = 0,

    pub const Kind = enum { no_buffer, no_match, many_matches, no_buffers, cannot_open, table_full, evicted, tabs_full, windows_full, cannot_open_window };
    pub const text_bytes_max = 160;
    /// The longest `write`.
    pub const bytes_max = text_bytes_max + 64;

    pub fn withText(kind: Kind, number_value: u32, bytes: []const u8) Message {
        var message: Message = .{ .kind = kind, .number = number_value };
        const ellipsis = "…";
        if (bytes.len <= text_bytes_max) {
            @memcpy(message.text_buffer[0..bytes.len], bytes);
            message.text_len = @intCast(bytes.len);
            return message;
        }
        // Keep the end, from a UTF-8 boundary, after the mark.
        var from = bytes.len - (text_bytes_max - ellipsis.len);
        while (from < bytes.len and bytes[from] & 0xC0 == 0x80) from += 1;
        const kept = bytes[from..];
        @memcpy(message.text_buffer[0..ellipsis.len], ellipsis);
        @memcpy(message.text_buffer[ellipsis.len..][0..kept.len], kept);
        message.text_len = @intCast(ellipsis.len + kept.len);
        return message;
    }

    pub fn text(message: *const Message) []const u8 {
        return message.text_buffer[0..message.text_len];
    }

    pub fn isError(message: *const Message) bool {
        return message.kind != .evicted;
    }

    pub fn write(message: *const Message, out: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (message.kind) {
            .no_buffer => try out.print("E86: Buffer {d} does not exist", .{message.number}),
            .no_match => try out.print("E94: No matching buffer for {s}", .{message.text()}),
            .many_matches => try out.print("E93: More than one match for {s}", .{message.text()}),
            .no_buffers => try out.writeAll("E85: There is no listed buffer"),
            .cannot_open => try out.print("E484: Can't open file {s}", .{message.text()}),
            .table_full => try out.print("{d} documents are open and shown or loading: none could make room", .{limits.docs_max}),
            .evicted => try out.print("unloaded buffer {d} \"{s}\" to make room ({d} documents open)", .{ message.number, message.text(), limits.docs_max }),
            // Vim has no limit on tab pages; mdr's is a window's `limits.tabs_per_window_max`.
            .tabs_full => try out.print("{d} tabs are open in this window: close one first", .{limits.tabs_per_window_max}),
            .windows_full => try out.print("{d} windows are open: close one first", .{limits.windows_max}),
            .cannot_open_window => try out.writeAll("cannot open a new window (see the log)"),
        }
    }
};

test "messages: each kind fits `bytes_max`; a long path keeps its end" {
    var long: [300]u8 = undefined;
    @memset(&long, 'x');
    long[300 - 158] = 0xC3; // "é" across the cut.
    long[300 - 157] = 0xA9;
    for (std.enums.values(Message.Kind)) |kind| {
        const message = Message.withText(kind, std.math.maxInt(u32), &long);
        var buffer: [Message.bytes_max]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buffer);
        try message.write(&out);
        try testing.expect(std.unicode.utf8ValidateSlice(message.text()));
        try testing.expect(std.mem.startsWith(u8, message.text(), "…"));
        try testing.expect(std.mem.endsWith(u8, message.text(), "xxx"));
    }
}

const testing = std.testing;

fn testBuffers() !*Buffers {
    const buffers = try testing.allocator.create(Buffers);
    buffers.* = .{};
    return buffers;
}

test "claim numbers buffers from 1, never reusing a number, and find returns the slot" {
    const buffers = try testBuffers();
    defer testing.allocator.destroy(buffers);
    const a = buffers.claim("/d/a.md", .empty).?;
    const b = buffers.claim("/d/b.md", .empty).?;
    try testing.expectEqual(null, a.evicted);
    try testing.expectEqual(@as(u32, 1), buffers.number(a.id));
    try testing.expectEqual(@as(u32, 2), buffers.number(b.id));
    try testing.expectEqual(b.id, buffers.find("/d/b.md").?);
    try testing.expectEqual(null, buffers.find("/d/c.md"));
    buffers.release(a.id);
    const c = buffers.claim("/d/c.md", .empty).?;
    try testing.expectEqual(a.id, c.id); // The slot is reused, the number isn't (Vim's).
    try testing.expectEqual(@as(u32, 3), buffers.number(c.id));
    try testing.expectEqual(c.id, buffers.byNumber(3).?);
    try testing.expectEqual(null, buffers.byNumber(1));
    try testing.expectEqual(@as(u32, 2), buffers.count());
}

test "a full table evicts the least recently shown slot that isn't pinned, and quotes its path" {
    const buffers = try testBuffers();
    defer testing.allocator.destroy(buffers);
    var path_buffer: [32]u8 = undefined;
    for (0..limits.docs_max) |i| _ = buffers.claim(try std.fmt.bufPrint(&path_buffer, "/d/{d}.md", .{i}), .empty).?;
    const first = buffers.find("/d/0.md").?;
    const second = buffers.find("/d/1.md").?;
    buffers.noteShown(first); // Shown again: now the most recent.
    var pinned: Pinned = .empty;
    pinned.set(buffers.find("/d/2.md").?); // The oldest after `second`, but shown.
    const claimed = buffers.claim("/d/new.md", pinned).?;
    try testing.expectEqual(second, claimed.id);
    try testing.expectEqual(@as(u32, 2), claimed.evicted.?.number);
    try testing.expectEqualStrings("/d/1.md", buffers.evictedPath(claimed.id, claimed.evicted.?.path_len));
    try testing.expectEqualStrings("/d/new.md", buffers.path(claimed.id));
    try testing.expectEqual(null, buffers.find("/d/1.md"));
    // A pinned free slot isn't taken (the daemon's empty document, shown).
    buffers.release(second);
    var pinned_free: Pinned = .empty;
    pinned_free.set(second);
    const elsewhere = buffers.claim("/d/other.md", pinned_free).?;
    try testing.expect(elsewhere.id != second and elsewhere.evicted != null);
    // Everything pinned: nothing to evict.
    try testing.expectEqual(null, buffers.claim("/d/x.md", .full));
}

test "step goes by number order and wraps, both ways (:bn :bp)" {
    const buffers = try testBuffers();
    defer testing.allocator.destroy(buffers);
    const one = buffers.claim("/a", .empty).?.id;
    const two = buffers.claim("/b", .empty).?.id;
    const three = buffers.claim("/c", .empty).?.id;
    buffers.release(two);
    const four = buffers.claim("/d", .empty).?.id; // Reuses slot `two`, number 4.
    try testing.expectEqual(three, buffers.step(one, 1));
    try testing.expectEqual(four, buffers.step(three, 1));
    try testing.expectEqual(one, buffers.step(four, 1)); // Wraps.
    try testing.expectEqual(four, buffers.step(one, -1));
    try testing.expectEqual(four, buffers.step(one, 5)); // 5 steps over 3 buffers: 3 4 1 3 4.
    try testing.expectEqual(one, buffers.first());
    const lone = try testBuffers();
    defer testing.allocator.destroy(lone);
    const only = lone.claim("/x", .empty).?.id;
    try testing.expectEqual(only, lone.step(only, 1));
}

test "release bumps the buffer-table version; fallback prefers alternate then lowest other" {
    const buffers = try testBuffers();
    defer testing.allocator.destroy(buffers);
    const a = buffers.claim("/a", .empty).?.id;
    const b = buffers.claim("/b", .empty).?.id;
    const c = buffers.claim("/c", .empty).?.id;
    try testing.expectEqual(@as(u32, 3), buffers.version);
    try testing.expectEqual(a, buffers.fallback(b, a).?);
    try testing.expectEqual(c, buffers.fallback(b, c).?);
    try testing.expectEqual(a, buffers.fallback(b, null).?); // Lowest other.
    try testing.expectEqual(a, buffers.fallback(b, b).?); // The deleted one isn't a fallback.
    buffers.release(b);
    try testing.expectEqual(@as(u32, 4), buffers.version);
    buffers.release(a);
    buffers.release(c);
    try testing.expectEqual(@as(u32, 6), buffers.version);
    try testing.expectEqual(null, buffers.fallback(c, null)); // No other buffer left.
}

test "reset clears the deleting mark" {
    var doc: Doc = undefined;
    try doc.init();
    defer doc.deinit();
    doc.deleting = true;
    doc.reset();
    try testing.expect(!doc.deleting);
}

test "details: a toggle sets its ordinal and bumps the serial (the layout's memo key)" {
    var state: DetailsState = .{};
    state.toggle(3, true);
    try testing.expectEqual(@as(u8, 1), state.states[3]);
    try testing.expectEqual(@as(u32, 1), state.serial);
    state.toggle(3, false);
    try testing.expectEqual(@as(u8, 2), state.states[3]);
    try testing.expectEqual(@as(u32, 2), state.serial);
}

test "match: whole name, then file-name prefix, then path suffix, then substring; ambiguity is E93's" {
    const buffers = try testBuffers();
    defer testing.allocator.destroy(buffers);
    const readme = buffers.claim("/p/README.md", .empty).?.id;
    const design = buffers.claim("/p/docs/DESIGN.md", .empty).?.id;
    const read = buffers.claim("/p/docs/READ.md", .empty).?.id;
    try testing.expectEqual(Buffers.Match{ .one = readme }, buffers.match("README.md"));
    try testing.expectEqual(Buffers.Match{ .one = design }, buffers.match("DES"));
    try testing.expectEqual(Buffers.Match.many, buffers.match("READ")); // Both file names start so.
    try testing.expectEqual(Buffers.Match{ .one = read }, buffers.match("READ.md")); // Whole name wins.
    try testing.expectEqual(Buffers.Match{ .one = design }, buffers.match("docs/DESIGN.md"));
    try testing.expectEqual(Buffers.Match.many, buffers.match("docs"));
    try testing.expectEqual(Buffers.Match.none, buffers.match("nothing"));
}
