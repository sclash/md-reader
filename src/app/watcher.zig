//! The file watcher (DESIGN §8, ADR-039): one thread that blocks on inotify and forwards raw
//! events to the UI thread, which decides what they mean.
//!
//! Watcher thread → UI: an SPSC ring of `RawEvent` {wd, kind, name hash} and one SDL wake per
//! batch. The thread never maps events to documents: the watch table is the UI thread's alone,
//! so M4 can open and close documents without a lock. If the ring is full, the thread sets
//! `overflowed` instead (shed policy: drop the event, remember that something was dropped), and
//! the UI reloads every watched document, exactly as for the kernel's own `IN_Q_OVERFLOW`.
//!
//! Estimate: an nvim `:w` is ≈ 4 events (MODIFY is not watched, so 2–3 reach us) → 2–3 ring
//! pushes (~50 ns each) + 1 SDL push + a futex wake of the UI ≈ 10–50 µs, then one parse job.
const std = @import("std");
const limits = @import("limits");
const core = @import("core");
const platform = @import("platform");
const scheduler = @import("scheduler.zig");

const inotify = platform.inotify;
pub const DocId = scheduler.DocId;
const assert = std.debug.assert;
const log = std.log.scoped(.watcher);

pub const RawEvent = struct {
    /// -1 for the kernel's overflow event.
    wd: i32,
    kind: inotify.Kind,
    /// Of the entry's name (0 for the directory itself). A 64-bit collision only costs an extra
    /// reload of the colliding document.
    name_hash: u64,
};

/// What a watched document should do about one event.
pub const Action = enum {
    /// Not about this document's bytes (a create: the bytes follow with a close_write).
    ignore,
    /// A complete save landed: parse it again.
    reload,
    /// The file (or its directory) is gone: keep the last render and say "deleted".
    gone,
    /// Events were lost: every watched document may have changed.
    reload_all,
};

/// Event → action, the policy in one place (user's choices, ADR-039). Measured sequences:
/// nvim `:w` (every `backupcopy`) = CLOSE_WRITE; tmp + mv = MOVED_TO; rm = DELETE; vim's
/// rename-then-create = MOVED_FROM, CREATE, CLOSE_WRITE (gone, then back on the close).
pub fn classify(kind: inotify.Kind) Action {
    if (kind.overflow) return .reload_all;
    if (kind.close_write or kind.moved_to) return .reload;
    if (kind.removed or kind.dir_gone) return .gone;
    return .ignore;
}

pub fn nameHash(name: []const u8) u64 {
    if (name.len == 0) return 0;
    return std.hash.Wyhash.hash(0, name) | 1; // Never 0: that is the directory itself.
}

/// Which (directory watch, name) belongs to which document. UI thread only.
pub const WatchTable = struct {
    entries: [limits.watches_max]Entry = undefined,
    count: u32 = 0,

    pub const Entry = struct { wd: i32, name_hash: u64, doc: DocId };

    pub fn add(table: *WatchTable, entry: Entry) error{TooManyWatches}!void {
        if (table.count == limits.watches_max) return error.TooManyWatches;
        assert(entry.name_hash != 0);
        table.entries[table.count] = entry;
        table.count += 1;
    }

    /// Whether `event` concerns the entry: its own name, or its directory as a whole.
    pub fn hits(entry: Entry, event: RawEvent) bool {
        if (event.wd != entry.wd) return false;
        return event.name_hash == entry.name_hash or event.name_hash == 0;
    }
};

pub const Watcher = struct {
    inotify: inotify.Inotify,
    waker: platform.sdl.Waker,
    events: core.ring.SpscRing(RawEvent, limits.watch_events_ring_capacity),
    overflowed: std.atomic.Value(bool),
    thread: std.Thread,
    buffer: [limits.watcher_read_bytes]u8 align(@alignOf(std.os.linux.inotify_event)),
    /// UI thread only.
    table: WatchTable,

    pub const StartError = inotify.Error || std.Thread.SpawnError;

    /// In place (the thread points at `watcher`: it must not move).
    pub fn start(watcher: *Watcher, waker: platform.sdl.Waker) StartError!void {
        watcher.inotify = try .init();
        errdefer watcher.inotify.deinit();
        watcher.waker = waker;
        watcher.events.init();
        watcher.overflowed = .init(false);
        watcher.table = .{};
        watcher.thread = try std.Thread.spawn(.{}, loop, .{watcher});
    }

    pub fn stop(watcher: *Watcher) void {
        watcher.inotify.requestStop();
        watcher.thread.join();
        watcher.inotify.deinit();
    }

    /// UI thread: watch `path`'s parent directory for document `doc`. A path ending in `/` or
    /// naming a directory fails here or never fires; checkDocument refuses those first.
    pub fn watch(watcher: *Watcher, doc: DocId, path: []const u8) (inotify.Error || error{ TooManyWatches, NameTooLong })!void {
        const name = std.fs.path.basename(path);
        if (name.len == 0) return error.NameTooLong;
        var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const dir = std.fmt.bufPrintSentinel(&dir_buffer, "{s}", .{std.fs.path.dirname(path) orelse "."}, 0) catch return error.NameTooLong;
        const wd = try watcher.inotify.watchDir(dir);
        try watcher.table.add(.{ .wd = wd, .name_hash = nameHash(name), .doc = doc });
    }

    /// UI thread: stop watching for document `doc` (it now shows another file). Its directory's
    /// watch is removed unless another document still uses it. Events already in the ring for
    /// it no longer match any entry.
    pub fn unwatch(watcher: *Watcher, doc: DocId) void {
        var removed_wd: ?i32 = null;
        var kept: u32 = 0;
        for (watcher.table.entries[0..watcher.table.count]) |entry| {
            if (entry.doc == doc) {
                removed_wd = entry.wd;
                continue;
            }
            watcher.table.entries[kept] = entry;
            kept += 1;
        }
        watcher.table.count = kept;
        const wd = removed_wd orelse return;
        for (watcher.table.entries[0..kept]) |entry| if (entry.wd == wd) return;
        watcher.inotify.unwatchDir(wd);
    }

    /// UI thread: every action for every watched document since the last drain, in order.
    /// `context.onAction(doc, action)` is called once per (event, document) hit.
    pub fn drain(watcher: *Watcher, context: anytype) void {
        if (watcher.overflowed.swap(false, .acquire)) {
            log.warn("the watcher's queue overflowed: reloading every document", .{});
            for (watcher.table.entries[0..watcher.table.count]) |entry| context.onAction(entry.doc, .reload_all);
        }
        while (watcher.events.pop()) |event| {
            const action = classify(event.kind);
            if (action == .ignore) continue;
            for (watcher.table.entries[0..watcher.table.count]) |entry| {
                if (action == .reload_all or WatchTable.hits(entry, event)) context.onAction(entry.doc, action);
            }
        }
    }

    fn loop(watcher: *Watcher) void {
        while (true) {
            var batch = (watcher.inotify.wait(&watcher.buffer) catch |err| {
                log.err("the file watcher stopped ({t}): save events are no longer seen; `:e` still reloads", .{err});
                return;
            }) orelse return;
            var pushed = false;
            while (batch.next()) |event| {
                const raw: RawEvent = .{ .wd = event.wd, .kind = event.kind, .name_hash = nameHash(event.name) };
                if (classify(raw.kind) == .ignore) continue; // Creates: nothing to wake the UI for.
                if (!watcher.events.push(raw)) watcher.overflowed.store(true, .release);
                pushed = true;
            }
            if (pushed) watcher.waker.wake();
        }
    }
};

const testing = std.testing;

test "classify: the measured save patterns" {
    try testing.expectEqual(Action.reload, classify(.{ .close_write = true })); // nvim :w, any backupcopy
    try testing.expectEqual(Action.reload, classify(.{ .moved_to = true })); // tmp + mv
    try testing.expectEqual(Action.gone, classify(.{ .removed = true })); // rm, or vim's rename-away
    try testing.expectEqual(Action.ignore, classify(.{ .created = true })); // bytes follow with the close
    try testing.expectEqual(Action.gone, classify(.{ .dir_gone = true }));
    try testing.expectEqual(Action.reload_all, classify(.{ .overflow = true, .dir_gone = true }));
}

test "WatchTable: a name hits its own entry, a directory event hits every entry in it" {
    const a: WatchTable.Entry = .{ .wd = 1, .name_hash = nameHash("a.md"), .doc = 0 };
    try testing.expect(WatchTable.hits(a, .{ .wd = 1, .kind = .{ .close_write = true }, .name_hash = nameHash("a.md") }));
    try testing.expect(!WatchTable.hits(a, .{ .wd = 1, .kind = .{ .close_write = true }, .name_hash = nameHash("b.md") }));
    try testing.expect(!WatchTable.hits(a, .{ .wd = 2, .kind = .{ .close_write = true }, .name_hash = nameHash("a.md") }));
    try testing.expect(WatchTable.hits(a, .{ .wd = 1, .kind = .{ .dir_gone = true }, .name_hash = 0 }));
}

test "Watcher: a save in the watched directory reaches the UI as a reload, a delete as gone" {
    try platform.sdl.initHeadless();
    defer platform.sdl.deinit();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.md", .data = "# a\n" });
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/doc.md", .{tmp.sub_path});

    const watcher = try testing.allocator.create(Watcher);
    defer testing.allocator.destroy(watcher);
    try watcher.start(try platform.sdl.registerWake());
    defer watcher.stop();
    try watcher.watch(7, path);

    try tmp.dir.writeFile(io, .{ .sub_path = "other.md", .data = "x" }); // Same directory, not ours.
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.md", .data = "# b\n" });
    try tmp.dir.deleteFile(io, "doc.md");
    const Seen = struct {
        actions: [8]Action = undefined,
        count: u32 = 0,
        fn onAction(seen: *@This(), doc: DocId, action: Action) void {
            std.debug.assert(doc == 7);
            seen.actions[seen.count] = action;
            seen.count += 1;
        }
    };
    var seen: Seen = .{};
    while (seen.count < 2) {
        if (try platform.sdl.waitEvent() == .wake) watcher.drain(&seen);
    }
    try testing.expectEqualSlices(Action, &.{ .reload, .gone }, seen.actions[0..seen.count]);
}

test "Watcher: unwatch, then watch another file (an OPEN replacing the document)" {
    try platform.sdl.initHeadless();
    defer platform.sdl.deinit();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "old");
    try tmp.dir.writeFile(io, .{ .sub_path = "old/a.md", .data = "a" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.md", .data = "b" });
    var a_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var b_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const a_path = try std.fmt.bufPrint(&a_buffer, ".zig-cache/tmp/{s}/old/a.md", .{tmp.sub_path});
    const b_path = try std.fmt.bufPrint(&b_buffer, ".zig-cache/tmp/{s}/b.md", .{tmp.sub_path});

    const watcher = try testing.allocator.create(Watcher);
    defer testing.allocator.destroy(watcher);
    try watcher.start(try platform.sdl.registerWake());
    defer watcher.stop();
    try watcher.watch(3, a_path);
    watcher.unwatch(3);
    try testing.expectEqual(0, watcher.table.count);
    try watcher.watch(3, b_path);

    try tmp.dir.writeFile(io, .{ .sub_path = "old/a.md", .data = "a2" }); // Not watched any more.
    try tmp.dir.writeFile(io, .{ .sub_path = "b.md", .data = "b2" });
    const Seen = struct {
        reloads: u32 = 0,
        fn onAction(seen: *@This(), doc: DocId, action: Action) void {
            std.debug.assert(doc == 3);
            if (action == .reload) seen.reloads += 1;
        }
    };
    var seen: Seen = .{};
    while (seen.reloads < 1) {
        if (try platform.sdl.waitEvent() == .wake) watcher.drain(&seen);
    }
    try testing.expectEqual(1, seen.reloads);
}
