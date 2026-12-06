//! Linux inotify (DESIGN §8 "Watcher"): the only module that touches the inotify, eventfd and
//! poll syscalls. Callers see `Event`s with mdr's own `Kind` flags, never Linux constants.
//!
//! One fd watches the *parent directories* of open documents, for complete saves only:
//! `CLOSE_WRITE` (in-place writers: every nvim `:w` variant, measured in M3 task 2) and `MOVED_TO`
//! (atomic tmp + rename writers), plus what makes a document disappear or reappear. `MODIFY` is
//! left out on purpose: nvim fires it mid-write (twice with `backupcopy=yes`), so reloading on it
//! would parse half-written files (ADR-039).
//!
//! `wait` blocks in `poll` on the inotify fd and an eventfd; `requestStop` (any thread) writes the
//! eventfd, which is how the watcher thread is told to exit. Fault model: a failed syscall is an
//! error naming the step; the kernel's own queue overflow arrives as an event (`Kind.overflow`).
const std = @import("std");
const limits = @import("limits");

const linux = std.os.linux;
const assert = std.debug.assert;

pub const Error = error{ InotifyInit, InotifyWatch, InotifyRead, EventfdInit, Poll };

/// What happened, folded from the kernel's mask into mdr's terms.
pub const Kind = packed struct(u8) {
    /// A writer closed the file after writing (`IN_CLOSE_WRITE`).
    close_write: bool = false,
    /// A file was renamed to this name (`IN_MOVED_TO`): an atomic save.
    moved_to: bool = false,
    /// A file with this name was created (`IN_CREATE`); its bytes come with a later close_write.
    created: bool = false,
    /// This name was deleted (`IN_DELETE`) or renamed away (`IN_MOVED_FROM`).
    removed: bool = false,
    /// The watched directory itself is gone or moved, or its watch was dropped (`IN_DELETE_SELF`,
    /// `IN_MOVE_SELF`, `IN_IGNORED`, `IN_UNMOUNT`): no event will come for it again.
    dir_gone: bool = false,
    /// The kernel dropped events (`IN_Q_OVERFLOW`): anything may have changed.
    overflow: bool = false,
    _: u2 = 0,

    fn of(mask: u32) Kind {
        return .{
            .close_write = mask & linux.IN.CLOSE_WRITE != 0,
            .moved_to = mask & linux.IN.MOVED_TO != 0,
            .created = mask & linux.IN.CREATE != 0,
            .removed = mask & (linux.IN.DELETE | linux.IN.MOVED_FROM) != 0,
            .dir_gone = mask & (linux.IN.DELETE_SELF | linux.IN.MOVE_SELF | linux.IN.IGNORED | linux.IN.UNMOUNT) != 0,
            .overflow = mask & linux.IN.Q_OVERFLOW != 0,
        };
    }
};

pub const Event = struct {
    /// The watch it came from (`watchDir`'s result); -1 for an overflow.
    wd: i32,
    kind: Kind,
    /// The entry's name inside the watched directory; empty for the directory itself.
    name: []const u8,
};

/// The events of one `wait`, in kernel order. Points into the caller's buffer.
pub const Batch = struct {
    bytes: []const u8,
    offset: usize = 0,

    pub fn next(batch: *Batch) ?Event {
        if (batch.offset >= batch.bytes.len) return null;
        assert(batch.bytes.len - batch.offset >= @sizeOf(linux.inotify_event)); // The kernel writes whole events.
        const raw: *align(1) const linux.inotify_event = @ptrCast(batch.bytes[batch.offset..].ptr);
        const name_start = batch.offset + @sizeOf(linux.inotify_event);
        batch.offset = name_start + raw.len;
        assert(batch.offset <= batch.bytes.len);
        // The name is NUL-padded to `len`.
        const padded = batch.bytes[name_start..batch.offset];
        const name = padded[0 .. std.mem.indexOfScalar(u8, padded, 0) orelse padded.len];
        return .{ .wd = raw.wd, .kind = .of(raw.mask), .name = name };
    }
};

/// Room for at least one event with the longest name (NAME_MAX = 255), as inotify(7) requires.
pub const read_buffer_bytes_min = @sizeOf(linux.inotify_event) + 256;

pub const Inotify = struct {
    fd: i32,
    stop_fd: i32,

    const watch_mask: u32 = linux.IN.CLOSE_WRITE | linux.IN.MOVED_TO | linux.IN.CREATE | linux.IN.DELETE |
        linux.IN.MOVED_FROM | linux.IN.DELETE_SELF | linux.IN.MOVE_SELF | linux.IN.ONLYDIR;

    pub fn init() Error!Inotify {
        const fd = linux.inotify_init1(linux.IN.CLOEXEC);
        if (linux.errno(fd) != .SUCCESS) return error.InotifyInit;
        errdefer _ = linux.close(@intCast(fd));
        const stop_fd = linux.eventfd(0, linux.EFD.CLOEXEC);
        if (linux.errno(stop_fd) != .SUCCESS) return error.EventfdInit;
        return .{ .fd = @intCast(fd), .stop_fd = @intCast(stop_fd) };
    }

    pub fn deinit(inotify: *Inotify) void {
        _ = linux.close(inotify.stop_fd);
        _ = linux.close(inotify.fd);
        inotify.* = undefined;
    }

    /// Watches a directory (any thread). The same directory twice returns the same descriptor.
    pub fn watchDir(inotify: *const Inotify, dir_path: [:0]const u8) Error!i32 {
        const wd = linux.inotify_add_watch(inotify.fd, dir_path.ptr, watch_mask);
        if (linux.errno(wd) != .SUCCESS) return error.InotifyWatch;
        return @intCast(wd);
    }

    /// Stops watching a directory. Its last event is `dir_gone` (`IN_IGNORED`), which no table
    /// entry matches any more. A descriptor already gone (its directory was deleted) is not an error.
    pub fn unwatchDir(inotify: *const Inotify, wd: i32) void {
        const removed = linux.inotify_rm_watch(inotify.fd, wd);
        assert(linux.errno(removed) == .SUCCESS or linux.errno(removed) == .INVAL);
    }

    /// Any thread: the blocked `wait` returns null, now or at its next call.
    pub fn requestStop(inotify: *const Inotify) void {
        const one: u64 = 1;
        _ = linux.write(inotify.stop_fd, std.mem.asBytes(&one), @sizeOf(u64));
    }

    /// Blocks until events arrive (a batch over `buffer`) or a stop was requested (null).
    pub fn wait(inotify: *const Inotify, buffer: []align(@alignOf(linux.inotify_event)) u8) Error!?Batch {
        assert(buffer.len >= read_buffer_bytes_min);
        var fds = [2]linux.pollfd{
            .{ .fd = inotify.fd, .events = linux.POLL.IN },
            .{ .fd = inotify.stop_fd, .events = linux.POLL.IN },
        };
        while (true) {
            const polled = linux.poll(&fds, fds.len, -1);
            switch (linux.errno(polled)) {
                .SUCCESS => {},
                .INTR => continue,
                else => return error.Poll,
            }
            if (fds[1].revents != 0) return null;
            if (fds[0].revents == 0) continue;
            const read = linux.read(inotify.fd, buffer.ptr, buffer.len);
            switch (linux.errno(read)) {
                .SUCCESS => {},
                .INTR, .AGAIN => continue,
                else => return error.InotifyRead,
            }
            assert(read > 0 and read <= buffer.len);
            return .{ .bytes = buffer[0..read] };
        }
    }
};

const testing = std.testing;

test "Kind: the kernel's mask folds into mdr's flags" {
    try testing.expectEqual(Kind{ .close_write = true }, Kind.of(linux.IN.CLOSE_WRITE));
    try testing.expectEqual(Kind{ .removed = true }, Kind.of(linux.IN.MOVED_FROM));
    try testing.expectEqual(Kind{ .dir_gone = true }, Kind.of(linux.IN.IGNORED));
    try testing.expectEqual(Kind{ .overflow = true }, Kind.of(linux.IN.Q_OVERFLOW));
}

test "Inotify: a write, an atomic rename and a delete in a watched directory, then stop" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path}, 0);
    var inotify: Inotify = try .init();
    defer inotify.deinit();
    const wd = try inotify.watchDir(dir_path);
    try testing.expectEqual(wd, try inotify.watchDir(dir_path)); // Same directory, same watch.

    try tmp.dir.writeFile(io, .{ .sub_path = "doc.md", .data = "# a\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.tmp", .data = "# b\n" });
    try tmp.dir.rename("doc.tmp", tmp.dir, "doc.md", io);
    try tmp.dir.deleteFile(io, "doc.md");

    var buffer: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
    var seen: Kind = .{};
    var doc_md: Kind = .{};
    while (!doc_md.removed) {
        var batch = (try inotify.wait(&buffer)).?;
        while (batch.next()) |event| {
            try testing.expectEqual(wd, event.wd);
            seen = @bitCast(@as(u8, @bitCast(seen)) | @as(u8, @bitCast(event.kind)));
            if (std.mem.eql(u8, event.name, "doc.md")) doc_md = @bitCast(@as(u8, @bitCast(doc_md)) | @as(u8, @bitCast(event.kind)));
        }
    }
    try testing.expect(doc_md.created and doc_md.close_write and doc_md.moved_to and doc_md.removed);
    inotify.requestStop();
    try testing.expectEqual(@as(?Batch, null), try inotify.wait(&buffer));
}
