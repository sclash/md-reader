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
    /// Not about this document's bytes.
    ignore,
    /// A file with the watched name was created (`CREATE`): a config symlink needs an immediate
    /// reload and re-watch; document/image entries ignore it (their bytes follow with close_write).
    created,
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
    if (kind.created) return .created;
    if (kind.removed or kind.dir_gone) return .gone;
    return .ignore;
}

pub fn nameHash(name: []const u8) u64 {
    if (name.len == 0) return 0;
    return std.hash.Wyhash.hash(0, name) | 1; // Never 0: that is the directory itself.
}

fn containsKey(keys: []const u64, key: u64) bool {
    for (keys) |wanted| if (wanted == key) return true;
    return false;
}

/// What an entry watches: a document's own file, a local image its plan uses (M5 task 5), or the
/// config file (Task 2's live reload).
pub const Kind = enum(u8) { document, image, config };

/// Which (directory watch, name) belongs to which document, image or config file. UI thread only.
pub const WatchTable = struct {
    entries: [limits.watches_max]Entry = undefined,
    count: u32 = 0,

    pub const Entry = struct {
        wd: i32,
        name_hash: u64,
        /// The document (0 for a `.config` entry).
        doc: DocId = 0,
        kind: Kind = .document,
        /// For `.image`: the source cache key the event refreshes (0 for a document or config).
        key: u64 = 0,
    };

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

    /// Image watches of `doc` (the per-document cap keeps it at ≤ `image_watches_per_doc_max`).
    pub fn imageCount(table: *const WatchTable, doc: DocId) u32 {
        var count: u32 = 0;
        for (table.entries[0..table.count]) |entry| {
            if (entry.doc == doc and entry.kind == .image) count += 1;
        }
        return count;
    }

    pub fn hasImage(table: *const WatchTable, doc: DocId, key: u64) bool {
        for (table.entries[0..table.count]) |entry| {
            if (entry.doc == doc and entry.kind == .image and entry.key == key) return true;
        }
        return false;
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
        if (watcher.table.count == limits.watches_max) return error.TooManyWatches;
        const name = std.fs.path.basename(path);
        if (name.len == 0) return error.NameTooLong;
        var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const dir = std.fmt.bufPrintSentinel(&dir_buffer, "{s}", .{std.fs.path.dirname(path) orelse "."}, 0) catch return error.NameTooLong;
        const wd = try watcher.inotify.watchDir(dir);
        try watcher.table.add(.{ .wd = wd, .name_hash = nameHash(name), .doc = doc });
    }

    /// UI thread: watch a local image file of `doc` (M5 task 5). A duplicate key is a no-op;
    /// past `limits.image_watches_per_doc_max` the call reports `TooManyWatches` (the app logs
    /// it and leaves the remaining images on the placeholder until the doc is reloaded).
    pub fn watchImage(watcher: *Watcher, doc: DocId, key: u64, path: []const u8) (inotify.Error || error{ TooManyWatches, NameTooLong })!void {
        if (watcher.table.hasImage(doc, key)) return;
        if (watcher.table.imageCount(doc) >= limits.image_watches_per_doc_max) return error.TooManyWatches;
        if (watcher.table.count == limits.watches_max) return error.TooManyWatches;
        const name = std.fs.path.basename(path);
        if (name.len == 0) return error.NameTooLong;
        var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const dir = std.fmt.bufPrintSentinel(&dir_buffer, "{s}", .{std.fs.path.dirname(path) orelse "."}, 0) catch return error.NameTooLong;
        const wd = try watcher.inotify.watchDir(dir);
        try watcher.table.add(.{ .wd = wd, .name_hash = nameHash(name), .doc = doc, .kind = .image, .key = key });
    }

    /// UI thread: drop the image watches of `doc` whose key isn't in `wanted` (the local, visible
    /// entries of its shown plan). The document's own watch stays. This is the diff that keeps a
    /// live edit from re-adding every watch.
    pub fn retainImages(watcher: *Watcher, doc: DocId, wanted: []const u64) void {
        watcher.prune(doc, .{ .images = wanted });
    }

    /// UI thread: watch the config file at `path` (its parent directory, name-matched), for a
    /// config reload (`Session.onConfigAction`). `refreshConfigWatch` unwatches first, so each
    /// call adds at most the config path and, when it is a symlink, its resolved target
    /// (`limits.config_watches_max`).
    pub fn watchConfig(watcher: *Watcher, path: []const u8) (inotify.Error || error{ TooManyWatches, NameTooLong })!void {
        if (watcher.table.count == limits.watches_max) return error.TooManyWatches;
        const name = std.fs.path.basename(path);
        if (name.len == 0) return error.NameTooLong;
        var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const dir = std.fmt.bufPrintSentinel(&dir_buffer, "{s}", .{std.fs.path.dirname(path) orelse "."}, 0) catch return error.NameTooLong;
        const wd = try watcher.inotify.watchDir(dir);
        try watcher.table.add(.{ .wd = wd, .name_hash = nameHash(name), .doc = 0, .kind = .config });
    }

    /// UI thread: drop every `.config` entry (a directory watch shared with a document's stays).
    pub fn unwatchConfig(watcher: *Watcher) void {
        watcher.prune(0, .config);
    }

    const Prune = union(enum) {
        /// The document closed or its slot now holds another file.
        all,
        /// Keep the document entry and the image entries whose key is in the list.
        images: []const u64,
        /// Drop only the config entries (their `doc` is 0, so `all`/`images` never touch them).
        config,
    };

    /// UI thread: remove matching entries; a directory watch is dropped only when no entry uses
    /// it any more.
    fn prune(watcher: *Watcher, doc: DocId, mode: Prune) void {
        var removed_wds: [1 + limits.image_watches_per_doc_max]i32 = undefined;
        var removed_count: u32 = 0;
        var kept: u32 = 0;
        for (watcher.table.entries[0..watcher.table.count]) |entry| {
            const drop = switch (mode) {
                .all => entry.kind != .config and entry.doc == doc,
                .images => |wanted| entry.kind != .config and entry.doc == doc and entry.kind == .image and !containsKey(wanted, entry.key),
                .config => entry.kind == .config,
            };
            if (drop) {
                assert(removed_count < removed_wds.len);
                removed_wds[removed_count] = entry.wd;
                removed_count += 1;
                continue;
            }
            watcher.table.entries[kept] = entry;
            kept += 1;
        }
        watcher.table.count = kept;
        for (removed_wds[0..removed_count]) |wd| {
            var used = false;
            for (watcher.table.entries[0..kept]) |entry| if (entry.wd == wd) {
                used = true;
                break;
            };
            if (!used) watcher.inotify.unwatchDir(wd);
        }
    }

    /// UI thread: stop watching for document `doc` (it now shows another file). Its image
    /// watches and its directory watch go too; a directory still used by another entry stays.
    /// Events already in the ring for it no longer match any entry.
    pub fn unwatch(watcher: *Watcher, doc: DocId) void {
        watcher.prune(doc, .all);
    }

    /// UI thread: every action for every watched document, image or config since the last drain,
    /// in order. `context.onAction(doc, action)` handles document entries,
    /// `context.onImageAction(doc, key, action)` image entries and `context.onConfigAction(action)`
    /// config entries, once per (event, entry) hit.
    pub fn drain(watcher: *Watcher, context: anytype) void {
        if (watcher.overflowed.swap(false, .acquire)) {
            log.warn("the watcher's queue overflowed: reloading every document and image", .{});
            for (watcher.table.entries[0..watcher.table.count]) |entry| dispatch(context, entry, .reload_all);
        }
        while (watcher.events.pop()) |event| {
            const action = classify(event.kind);
            if (action == .ignore) continue;
            for (watcher.table.entries[0..watcher.table.count]) |entry| {
                if (action == .reload_all or WatchTable.hits(entry, event)) dispatch(context, entry, action);
            }
        }
    }

    fn dispatch(context: anytype, entry: WatchTable.Entry, action: Action) void {
        switch (entry.kind) {
            .document => context.onAction(entry.doc, action),
            .image => context.onImageAction(entry.doc, entry.key, action),
            .config => context.onConfigAction(action),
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
                if (classify(raw.kind) == .ignore) continue; // No action for mdr.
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
    try testing.expectEqual(Action.created, classify(.{ .created = true })); // symlink create / bytes follow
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
        fn onImageAction(seen: *@This(), doc: DocId, key: u64, action: Action) void {
            _ = .{ seen, doc, key, action }; // No image watches in this test.
        }
        fn onConfigAction(seen: *@This(), action: Action) void {
            _ = .{ seen, action }; // No config watches in this test.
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
        fn onImageAction(seen: *@This(), doc: DocId, key: u64, action: Action) void {
            _ = .{ seen, doc, key, action };
        }
        fn onConfigAction(seen: *@This(), action: Action) void {
            _ = .{ seen, action };
        }
    };
    var seen: Seen = .{};
    while (seen.reloads < 1) {
        if (try platform.sdl.waitEvent() == .wake) watcher.drain(&seen);
    }
    try testing.expectEqual(1, seen.reloads);
}

test "Watcher: a watched image save reaches the UI as a refresh, a delete as gone (M5 task 5)" {
    try platform.sdl.initHeadless();
    defer platform.sdl.deinit();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.md", .data = "# a\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.png", .data = "one" });
    var doc_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var image_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const doc_path = try std.fmt.bufPrint(&doc_buffer, ".zig-cache/tmp/{s}/doc.md", .{tmp.sub_path});
    const image_path = try std.fmt.bufPrint(&image_buffer, ".zig-cache/tmp/{s}/a.png", .{tmp.sub_path});

    const watcher = try testing.allocator.create(Watcher);
    defer testing.allocator.destroy(watcher);
    try watcher.start(try platform.sdl.registerWake());
    defer watcher.stop();
    try watcher.watch(7, doc_path);
    const key: u64 = 0x1234_5678;
    try watcher.watchImage(7, key, image_path);
    try watcher.watchImage(7, key, image_path); // The same key is one entry.
    try testing.expectEqual(1, watcher.table.imageCount(7));

    try tmp.dir.writeFile(io, .{ .sub_path = "a.png", .data = "two" });
    try tmp.dir.deleteFile(io, "a.png");
    const Seen = struct {
        expected_key: u64,
        actions: [8]Action = undefined,
        count: u32 = 0,
        fn onAction(seen: *@This(), doc: DocId, action: Action) void {
            _ = .{ seen, doc, action };
            std.debug.assert(false); // A named image event never hits the document entry.
        }
        fn onImageAction(seen: *@This(), doc: DocId, event_key: u64, action: Action) void {
            std.debug.assert(doc == 7 and event_key == seen.expected_key);
            seen.actions[seen.count] = action;
            seen.count += 1;
        }
        fn onConfigAction(seen: *@This(), action: Action) void {
            _ = .{ seen, action };
        }
    };
    var seen: Seen = .{ .expected_key = key };
    while (seen.count < 2) {
        if (try platform.sdl.waitEvent() == .wake) watcher.drain(&seen);
    }
    try testing.expectEqualSlices(Action, &.{ .reload, .gone }, seen.actions[0..seen.count]);
}

test "Watcher: retainImages drops stale keys but keeps the document and wanted images" {
    try platform.sdl.initHeadless();
    defer platform.sdl.deinit();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.md", .data = "# a\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.png", .data = "a" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.png", .data = "b" });
    var doc_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var a_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var b_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const doc_path = try std.fmt.bufPrint(&doc_buffer, ".zig-cache/tmp/{s}/doc.md", .{tmp.sub_path});
    const a_path = try std.fmt.bufPrint(&a_buffer, ".zig-cache/tmp/{s}/a.png", .{tmp.sub_path});
    const b_path = try std.fmt.bufPrint(&b_buffer, ".zig-cache/tmp/{s}/b.png", .{tmp.sub_path});

    const watcher = try testing.allocator.create(Watcher);
    defer testing.allocator.destroy(watcher);
    try watcher.start(try platform.sdl.registerWake());
    defer watcher.stop();
    try watcher.watch(7, doc_path);
    try watcher.watchImage(7, 1, a_path);
    try watcher.watchImage(7, 2, b_path);
    watcher.retainImages(7, &[_]u64{2});
    try testing.expectEqual(2, watcher.table.count); // The document and key 2.
    try testing.expectEqual(1, watcher.table.imageCount(7));
    try testing.expect(watcher.table.hasImage(7, 2) and !watcher.table.hasImage(7, 1));

    try tmp.dir.writeFile(io, .{ .sub_path = "a.png", .data = "a2" }); // No longer watched.
    try tmp.dir.writeFile(io, .{ .sub_path = "b.png", .data = "b2" });
    const Seen = struct {
        events: u32 = 0,
        fn onAction(seen: *@This(), doc: DocId, action: Action) void {
            _ = .{ seen, doc, action };
            std.debug.assert(false);
        }
        fn onImageAction(seen: *@This(), doc: DocId, key: u64, action: Action) void {
            std.debug.assert(doc == 7 and key == 2 and action == .reload);
            seen.events += 1;
        }
        fn onConfigAction(seen: *@This(), action: Action) void {
            _ = .{ seen, action };
        }
    };
    var seen: Seen = .{};
    while (seen.events < 1) {
        if (try platform.sdl.waitEvent() == .wake) watcher.drain(&seen);
    }
    try testing.expectEqual(1, seen.events);
}

test "Watcher: a config file save reaches the UI as onConfigAction(.reload)" {
    try platform.sdl.initHeadless();
    defer platform.sdl.deinit();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = "theme = \"light\"\n" });
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/config.toml", .{tmp.sub_path});

    const watcher = try testing.allocator.create(Watcher);
    defer testing.allocator.destroy(watcher);
    try watcher.start(try platform.sdl.registerWake());
    defer watcher.stop();
    try watcher.watchConfig(path);

    try tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = "theme = \"dark\"\n" });
    const Seen = struct {
        actions: [8]Action = undefined,
        count: u32 = 0,
        fn onAction(seen: *@This(), doc: DocId, action: Action) void {
            _ = .{ seen, doc, action };
            std.debug.assert(false); // No document entries.
        }
        fn onImageAction(seen: *@This(), doc: DocId, key: u64, action: Action) void {
            _ = .{ seen, doc, key, action };
            std.debug.assert(false);
        }
        fn onConfigAction(seen: *@This(), action: Action) void {
            seen.actions[seen.count] = action;
            seen.count += 1;
        }
    };
    var seen: Seen = .{};
    while (seen.count < 1) {
        if (try platform.sdl.waitEvent() == .wake) watcher.drain(&seen);
    }
    try testing.expectEqualSlices(Action, &.{.reload}, seen.actions[0..seen.count]);
}

test "Watcher: a symlinked config target save reaches the UI" {
    try platform.sdl.initHeadless();
    defer platform.sdl.deinit();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "target");
    try tmp.dir.writeFile(io, .{ .sub_path = "target/config.toml", .data = "theme = \"light\"\n" });
    try tmp.dir.symLink(io, "target/config.toml", "config.toml", .{});
    var link_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var target_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const link = try std.fmt.bufPrint(&link_buffer, ".zig-cache/tmp/{s}/config.toml", .{tmp.sub_path});
    const target = try std.fmt.bufPrint(&target_buffer, ".zig-cache/tmp/{s}/target/config.toml", .{tmp.sub_path});

    const watcher = try testing.allocator.create(Watcher);
    defer testing.allocator.destroy(watcher);
    try watcher.start(try platform.sdl.registerWake());
    defer watcher.stop();
    try watcher.watchConfig(link);
    try watcher.watchConfig(target);

    try tmp.dir.writeFile(io, .{ .sub_path = "target/config.toml", .data = "theme = \"dark\"\n" });
    const Seen = struct {
        reloads: u32 = 0,
        fn onAction(seen: *@This(), doc: DocId, action: Action) void {
            _ = .{ seen, doc, action };
            std.debug.assert(false);
        }
        fn onImageAction(seen: *@This(), doc: DocId, key: u64, action: Action) void {
            _ = .{ seen, doc, key, action };
            std.debug.assert(false);
        }
        fn onConfigAction(seen: *@This(), action: Action) void {
            if (action == .reload) seen.reloads += 1;
        }
    };
    var seen: Seen = .{};
    while (seen.reloads < 1) {
        if (try platform.sdl.waitEvent() == .wake) watcher.drain(&seen);
    }
    try testing.expectEqual(1, seen.reloads);
}

test "Watcher: config delete is gone, symlink create is created, and a refreshed target save reloads" {
    try platform.sdl.initHeadless();
    defer platform.sdl.deinit();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "newtarget");
    try tmp.dir.writeFile(io, .{ .sub_path = "newtarget/config.toml", .data = "zoom = 2\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = "zoom = 1\n" });
    var link_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var target_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const link = try std.fmt.bufPrint(&link_buffer, ".zig-cache/tmp/{s}/config.toml", .{tmp.sub_path});
    const target = try std.fmt.bufPrint(&target_buffer, ".zig-cache/tmp/{s}/newtarget/config.toml", .{tmp.sub_path});

    const watcher = try testing.allocator.create(Watcher);
    defer testing.allocator.destroy(watcher);
    try watcher.start(try platform.sdl.registerWake());
    defer watcher.stop();
    try watcher.watchConfig(link);

    const Seen = struct {
        actions: [8]Action = undefined,
        count: u32 = 0,
        fn onAction(seen: *@This(), doc: DocId, action: Action) void {
            _ = .{ seen, doc, action };
            std.debug.assert(false);
        }
        fn onImageAction(seen: *@This(), doc: DocId, key: u64, action: Action) void {
            _ = .{ seen, doc, key, action };
            std.debug.assert(false);
        }
        fn onConfigAction(seen: *@This(), action: Action) void {
            seen.actions[seen.count] = action;
            seen.count += 1;
        }
    };
    var seen: Seen = .{};

    // Delete: a gone action reaches the UI.
    try tmp.dir.deleteFile(io, "config.toml");
    var guard: u32 = 0;
    while (seen.count < 1 and guard < 50) : (guard += 1) {
        if (platform.sdl.waitEventTimeout(100)) |event| if (event == .wake) watcher.drain(&seen);
    }
    try testing.expectEqualSlices(Action, &.{.gone}, seen.actions[0..seen.count]);

    // Recreate as a symlink to a new target: IN_CREATE must reach the UI as created.
    try tmp.dir.symLink(io, "newtarget/config.toml", "config.toml", .{});
    guard = 0;
    while (seen.count < 2 and guard < 50) : (guard += 1) {
        if (platform.sdl.waitEventTimeout(100)) |event| if (event == .wake) watcher.drain(&seen);
    }
    try testing.expectEqualSlices(Action, &.{ .gone, .created }, seen.actions[0..seen.count]);

    // Refreshing the watch adds the new target; saving it reaches reload.
    try watcher.watchConfig(target);
    try tmp.dir.writeFile(io, .{ .sub_path = "newtarget/config.toml", .data = "zoom = 3\n" });
    guard = 0;
    while (seen.count < 3 and guard < 50) : (guard += 1) {
        if (platform.sdl.waitEventTimeout(100)) |event| if (event == .wake) watcher.drain(&seen);
    }
    try testing.expectEqualSlices(Action, &.{ .gone, .created, .reload }, seen.actions[0..seen.count]);
}

test "Watcher: a regular config create is created, then reloads on close_write" {
    try platform.sdl.initHeadless();
    defer platform.sdl.deinit();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var link_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const link = try std.fmt.bufPrint(&link_buffer, ".zig-cache/tmp/{s}/config.toml", .{tmp.sub_path});

    const watcher = try testing.allocator.create(Watcher);
    defer testing.allocator.destroy(watcher);
    try watcher.start(try platform.sdl.registerWake());
    defer watcher.stop();
    try watcher.watchConfig(link);

    const Seen = struct {
        actions: [8]Action = undefined,
        count: u32 = 0,
        fn onAction(seen: *@This(), doc: DocId, action: Action) void {
            _ = .{ seen, doc, action };
            std.debug.assert(false);
        }
        fn onImageAction(seen: *@This(), doc: DocId, key: u64, action: Action) void {
            _ = .{ seen, doc, key, action };
            std.debug.assert(false);
        }
        fn onConfigAction(seen: *@This(), action: Action) void {
            seen.actions[seen.count] = action;
            seen.count += 1;
        }
    };
    var seen: Seen = .{};

    // An editor's create emits CREATE while the file is still open for writing.
    const file = try tmp.dir.createFile(io, "config.toml", .{});
    var guard: u32 = 0;
    while (seen.count < 1 and guard < 50) : (guard += 1) {
        if (platform.sdl.waitEventTimeout(100)) |event| if (event == .wake) watcher.drain(&seen);
    }
    try testing.expectEqualSlices(Action, &.{.created}, seen.actions[0..seen.count]);
    try file.writeStreamingAll(io, "zoom = 2\n");
    // Writing while open emits no watched event; only closing emits close_write → reload.
    if (platform.sdl.waitEventTimeout(50)) |event| if (event == .wake) watcher.drain(&seen);
    try testing.expectEqualSlices(Action, &.{.created}, seen.actions[0..seen.count]);
    file.close(io);
    guard = 0;
    while (seen.count < 2 and guard < 50) : (guard += 1) {
        if (platform.sdl.waitEventTimeout(100)) |event| if (event == .wake) watcher.drain(&seen);
    }
    try testing.expectEqualSlices(Action, &.{ .created, .reload }, seen.actions[0..seen.count]);
}
