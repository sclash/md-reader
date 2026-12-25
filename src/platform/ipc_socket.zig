//! Unix-domain sockets and the instance lock (DESIGN §8, ADR-041): the only module that touches
//! the socket, flock and peer-credential syscalls. Callers see file descriptors as plain `i32`
//! handles and mdr's own error sets, never Linux constants.
//!
//! - `Lock`: an exclusive `flock` on `mdr.lock`. Holding it is what makes a process *the*
//!   instance; the kernel drops it when the process dies, so a crash never leaves a stale lock.
//! - `Listener`: the server's socket plus an eventfd. `wait` blocks in `poll` on both and on the
//!   clients; `requestStop` (any thread) writes the eventfd.
//! - `connect`/`send`/`receive`: both sides' byte I/O. Server-side client sockets are
//!   non-blocking, and `send` never raises SIGPIPE.
//!
//! Fault model: a failed syscall is an error naming the step. A peer of another user is refused
//! (`peerUid` lets the caller check), on top of the socket's 0600 mode.
const std = @import("std");
const limits = @import("limits");

const linux = std.os.linux;
const assert = std.debug.assert;

pub const Error = error{ Socket, Bind, Listen, Accept, Connect, Send, Receive, Poll, Lock, EventfdInit, PathTooLong, PeerCredentials };

/// Not in Zig's std (Linux `struct ucred`, socket(7)).
const Ucred = extern struct { pid: i32, uid: u32, gid: u32 };

pub fn userId() u32 {
    return linux.getuid();
}

/// The exclusive instance lock (`flock(LOCK_EX | LOCK_NB)` on a 0600 file the user owns).
pub const Lock = struct {
    fd: i32,

    /// Null when another process holds it. Refuses a lock file that isn't a regular file owned by
    /// this user (a planted file or symlink in a shared `/tmp`).
    pub fn acquire(path: [:0]const u8) Error!?Lock {
        const opened = linux.open(path.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true, .NOFOLLOW = true }, 0o600);
        if (linux.errno(opened) != .SUCCESS) return error.Lock;
        const fd: i32 = @intCast(opened);
        errdefer _ = linux.close(fd);
        var stat: linux.Statx = undefined;
        if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .UID = true }, &stat)) != .SUCCESS) return error.Lock;
        if (stat.uid != userId() or !linux.S.ISREG(stat.mode)) return error.Lock;
        const locked = linux.flock(fd, std.posix.LOCK.EX | std.posix.LOCK.NB);
        switch (linux.errno(locked)) {
            .SUCCESS => return .{ .fd = fd },
            .AGAIN => {
                _ = linux.close(fd);
                return null;
            },
            else => return error.Lock,
        }
    }

    /// Closing the file releases the lock. The file itself stays: unlinking it would let a third
    /// process lock a fresh file while a second still waits on this one.
    pub fn release(lock: *Lock) void {
        _ = linux.close(lock.fd);
        lock.* = undefined;
    }

    /// Replaces the lock file's contents with `bytes` (the encoded identity). The state is
    /// fixed-size, so it is written in place with `pwrite` at offset 0 and only then truncated to
    /// the new length: a concurrent reader (a claim checking for a stale instance) sees either the
    /// old record or the new one complete, never a truncated-to-zero or half-written record.
    /// `error.Lock` on any failed syscall (the file still holds the previous contents then, which
    /// is a warning case).
    pub fn replaceContents(lock: *const Lock, bytes: []const u8) Error!void {
        var written: usize = 0;
        while (written < bytes.len) {
            const result = linux.pwrite(lock.fd, bytes[written..].ptr, bytes.len - written, @intCast(written));
            switch (linux.errno(result)) {
                .SUCCESS => written += result,
                .INTR => continue,
                else => return error.Lock,
            }
        }
        if (linux.errno(linux.ftruncate(lock.fd, @intCast(bytes.len))) != .SUCCESS) return error.Lock;
    }
};

fn address(path: []const u8) Error!linux.sockaddr.un {
    var addr: linux.sockaddr.un = .{ .path = @splat(0) };
    if (path.len >= addr.path.len) return error.PathTooLong; // Room for the NUL.
    @memcpy(addr.path[0..path.len], path);
    return addr;
}

pub const Listener = struct {
    fd: i32,
    stop_fd: i32,

    /// Binds a fresh socket at `path` (mode 0600) and listens. The caller holds the `Lock`, so
    /// anything at `path` is a dead instance's socket: it is unlinked first. Call it while the
    /// process has one thread: the 0600 mode comes from a temporary umask, which is process-wide.
    pub fn bind(path: [:0]const u8) Error!Listener {
        const addr = try address(path);
        _ = linux.unlink(path.ptr); // ENOENT is the normal case.
        const opened = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
        if (linux.errno(opened) != .SUCCESS) return error.Socket;
        const fd: i32 = @intCast(opened);
        errdefer _ = linux.close(fd);
        const umask_before = linux.syscall1(.umask, 0o177);
        const bound = linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un));
        _ = linux.syscall1(.umask, umask_before);
        if (linux.errno(bound) != .SUCCESS) return error.Bind;
        if (linux.errno(linux.listen(fd, limits.ipc_clients_max)) != .SUCCESS) return error.Listen;
        const stop_fd = linux.eventfd(0, linux.EFD.CLOEXEC);
        if (linux.errno(stop_fd) != .SUCCESS) return error.EventfdInit;
        return .{ .fd = fd, .stop_fd = @intCast(stop_fd) };
    }

    /// Closes both descriptors and removes the socket file (the caller still holds the `Lock`,
    /// so the file is still its own).
    pub fn deinit(listener: *Listener, path: [:0]const u8) void {
        _ = linux.unlink(path.ptr);
        _ = linux.close(listener.stop_fd);
        _ = linux.close(listener.fd);
        listener.* = undefined;
    }

    /// Any thread: the blocked `wait` returns null, now or at its next call.
    pub fn requestStop(listener: *const Listener) void {
        const one: u64 = 1;
        _ = linux.write(listener.stop_fd, std.mem.asBytes(&one), @sizeOf(u64));
    }

    pub const Ready = struct {
        /// A connection is waiting for `accept`.
        listener: bool,
        /// Bit i: `clients[i]` has bytes, or hung up (a `receive` tells which).
        clients: std.bit_set.IntegerBitSet(limits.ipc_clients_max),
    };

    /// Blocks until a connection, client bytes or a stop request (null). `clients[i] < 0` is a
    /// free slot.
    pub fn wait(listener: *const Listener, clients: []const i32) Error!?Ready {
        assert(clients.len <= limits.ipc_clients_max);
        var fds: [limits.ipc_clients_max + 2]linux.pollfd = undefined;
        fds[0] = .{ .fd = listener.stop_fd, .events = linux.POLL.IN, .revents = 0 };
        fds[1] = .{ .fd = listener.fd, .events = linux.POLL.IN, .revents = 0 };
        // poll(2) skips a negative fd, so free slots stay in place.
        for (clients, fds[2..][0..clients.len]) |client, *fd| fd.* = .{ .fd = client, .events = linux.POLL.IN, .revents = 0 };
        const count = clients.len + 2;
        while (true) {
            const polled = linux.poll(&fds, count, -1);
            switch (linux.errno(polled)) {
                .SUCCESS => {},
                .INTR => continue,
                else => return error.Poll,
            }
            if (fds[0].revents != 0) return null;
            var ready: Ready = .{ .listener = fds[1].revents != 0, .clients = .empty };
            for (fds[2..count], 0..) |fd, i| if (fd.revents != 0) ready.clients.set(i);
            return ready;
        }
    }

    /// A waiting connection as a non-blocking socket, or null when none is left.
    pub fn accept(listener: *const Listener) Error!?i32 {
        while (true) {
            const accepted = linux.accept4(listener.fd, null, null, linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK);
            switch (linux.errno(accepted)) {
                .SUCCESS => return @intCast(accepted),
                .INTR, .CONNABORTED => continue,
                .AGAIN => return null,
                else => return error.Accept,
            }
        }
    }
};

/// The user id of the process at the other end of a connected socket (its credentials at
/// `connect` or `listen` time).
pub fn peerUid(fd: i32) Error!u32 {
    var credentials: Ucred = undefined;
    var len: linux.socklen_t = @sizeOf(Ucred);
    const got = linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.PEERCRED, @ptrCast(&credentials), &len);
    if (linux.errno(got) != .SUCCESS or len != @sizeOf(Ucred)) return error.PeerCredentials;
    return credentials.uid;
}

/// The process id of the peer, from the same `SO_PEERCRED` record as `peerUid` (the credentials
/// captured when the peer connected or listened).
pub fn peerPid(fd: i32) Error!i32 {
    var credentials: Ucred = undefined;
    var len: linux.socklen_t = @sizeOf(Ucred);
    const got = linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.PEERCRED, @ptrCast(&credentials), &len);
    if (linux.errno(got) != .SUCCESS or len != @sizeOf(Ucred)) return error.PeerCredentials;
    return credentials.pid;
}

/// Reads the fixed-size state record at `path` into `buffer`. Null when the file is absent, not a
/// regular file owned by this user, larger than `buffer`, or unreadable: the state is fixed-size,
/// so a record that does not fit is not a valid one. Returns the bytes read (≤ `buffer.len`).
pub fn readContents(path: [:0]const u8, buffer: []u8) ?[]const u8 {
    const opened = linux.open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true }, 0);
    if (linux.errno(opened) != .SUCCESS) return null;
    const fd: i32 = @intCast(opened);
    defer _ = linux.close(fd);
    var stat: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .UID = true, .SIZE = true }, &stat)) != .SUCCESS) return null;
    if (stat.uid != userId() or !linux.S.ISREG(stat.mode)) return null;
    if (stat.size > buffer.len) return null;
    var filled: usize = 0;
    while (filled < buffer.len) {
        const result = linux.read(fd, buffer[filled..].ptr, buffer.len - filled);
        switch (linux.errno(result)) {
            .SUCCESS => {
                if (result == 0) return buffer[0..filled]; // End of file: the whole record fit.
                filled += result;
            },
            .INTR => continue,
            else => return null,
        }
    }
    // The buffer filled: one more byte (not end-of-file) means the file is larger than the record
    // — a newer, longer format, or it grew mid-read — so it is not a valid state record.
    var probe: [1]u8 = undefined;
    while (true) {
        const extra = linux.read(fd, &probe, 1);
        switch (linux.errno(extra)) {
            .SUCCESS => return if (extra == 0) buffer else null,
            .INTR => continue,
            else => return null,
        }
    }
}

/// Sends SIGTERM to `pid` (best effort: the process may already be gone, which is fine).
pub fn signalTerm(pid: i32) void {
    _ = linux.kill(pid, linux.SIG.TERM);
}

pub const ConnectError = error{
    /// No socket file: no instance has ever listened here, or it exited cleanly.
    NoSocket,
    /// A socket file nobody listens on: a dead instance's, or one starting up right now.
    Refused,
} || Error;

/// A blocking connection to the socket at `path`.
pub fn connect(path: []const u8) ConnectError!i32 {
    const addr = try address(path);
    const opened = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(opened) != .SUCCESS) return error.Socket;
    const fd: i32 = @intCast(opened);
    errdefer _ = linux.close(fd);
    while (true) {
        const connected = linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un));
        switch (linux.errno(connected)) {
            .SUCCESS => return fd,
            .INTR => continue,
            .NOENT => return error.NoSocket,
            .CONNREFUSED => return error.Refused,
            else => return error.Connect,
        }
    }
}

pub fn close(fd: i32) void {
    _ = linux.close(fd);
}

/// Ends this side's writing: the peer reads end-of-file after the bytes already sent.
pub fn shutdownWrite(fd: i32) void {
    _ = linux.shutdown(fd, linux.SHUT.WR);
}

/// Sends all of `bytes` without raising SIGPIPE. On a non-blocking socket a full send buffer is
/// `error.Send` too: the server only sends short `ERROR` frames, and a client that cannot take one
/// is dropped rather than waited for.
pub fn send(fd: i32, bytes: []const u8) Error!void {
    var sent: usize = 0;
    while (sent < bytes.len) {
        const result = linux.sendto(fd, bytes[sent..].ptr, bytes.len - sent, linux.MSG.NOSIGNAL, null, 0);
        switch (linux.errno(result)) {
            .SUCCESS => sent += result,
            .INTR => continue,
            else => return error.Send,
        }
    }
}

pub const Received = union(enum) {
    bytes: usize,
    /// The peer closed its side (or reset the connection).
    end,
    /// Non-blocking socket, nothing to read now.
    would_block,
};

pub fn receive(fd: i32, buffer: []u8) Error!Received {
    assert(buffer.len > 0);
    while (true) {
        const result = linux.recvfrom(fd, buffer.ptr, buffer.len, 0, null, null);
        switch (linux.errno(result)) {
            .SUCCESS => return if (result == 0) .end else .{ .bytes = result },
            .INTR => continue,
            .AGAIN => return .would_block,
            .CONNRESET => return .end,
            else => return error.Receive,
        }
    }
}

/// Blocks until `fd` has bytes or end-of-file (true), or `timeout_ms` passes (false).
pub fn waitReadable(fd: i32, timeout_ms: u32) Error!bool {
    var fds = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    while (true) {
        const polled = linux.poll(&fds, 1, @intCast(timeout_ms));
        switch (linux.errno(polled)) {
            .SUCCESS => return polled > 0,
            .INTR => continue,
            else => return error.Poll,
        }
    }
}

const testing = std.testing;

fn tmpPath(buffer: []u8, tmp: anytype, name: []const u8) ![:0]const u8 {
    return std.fmt.bufPrintSentinel(buffer, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path, name }, 0);
}

test "Lock: one holder at a time; released, it can be taken again" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(&buffer, tmp, "mdr.lock");
    var first = (try Lock.acquire(path)).?;
    try testing.expectEqual(null, try Lock.acquire(path)); // flock locks are per open file.
    first.release();
    var again = (try Lock.acquire(path)).?;
    again.release();
}

test "Lock: a symlink in place of the lock file is refused" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "target", .data = "" });
    try tmp.dir.symLink(io, "target", "mdr.lock", .{});
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expectError(error.Lock, Lock.acquire(try tmpPath(&buffer, tmp, "mdr.lock")));
}

test "replaceContents: a reader sees the complete new record, no stale tail" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(&buffer, tmp, "mdr.lock");
    var lock = (try Lock.acquire(path)).?;
    defer lock.release();

    // The state is fixed-size, so it is rewritten in place (pwrite at offset 0), never truncated
    // to zero first: a reader that opens the file mid-update sees the old record or the new one
    // complete, not a partial or empty record. Two same-length records read back whole and exact.
    var record: [115]u8 = @splat('A');
    try lock.replaceContents(&record);
    var read_buffer: [limits.ipc_state_bytes_max]u8 = undefined;
    var got = (readContents(path, &read_buffer)).?;
    try testing.expectEqual(@as(usize, 115), got.len);
    try testing.expect(std.mem.eql(u8, got, &record));

    const next: [115]u8 = @splat('B');
    try lock.replaceContents(&next);
    got = (readContents(path, &read_buffer)).?;
    try testing.expectEqual(@as(usize, 115), got.len);
    try testing.expect(std.mem.eql(u8, got, &next));

    // A shorter record is truncated to its length: nothing of the previous one survives.
    try lock.replaceContents("MDRS-short");
    got = (readContents(path, &read_buffer)).?;
    try testing.expectEqualStrings("MDRS-short", got);
}

test "Listener: connect, peer uid, bytes both ways, end of file, stop" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(&buffer, tmp, "mdr.sock");
    try testing.expectError(error.NoSocket, connect(path));
    var listener: Listener = try .bind(path);
    defer listener.deinit(path);
    const client = try connect(path);
    defer close(client);
    try testing.expectEqual(userId(), try peerUid(client));

    var clients: [2]i32 = @splat(-1);
    var ready = (try listener.wait(&clients)).?;
    try testing.expect(ready.listener);
    clients[1] = (try listener.accept()).?;
    defer close(clients[1]);
    try testing.expectEqual(null, try listener.accept());
    try testing.expectEqual(userId(), try peerUid(clients[1]));

    try send(client, "hello");
    shutdownWrite(client);
    ready = (try listener.wait(&clients)).?;
    try testing.expect(ready.clients.isSet(1) and !ready.clients.isSet(0));
    var received: [16]u8 = undefined;
    try testing.expectEqual(Received{ .bytes = 5 }, try receive(clients[1], &received));
    try testing.expectEqualStrings("hello", received[0..5]);
    try testing.expectEqual(Received.end, try receive(clients[1], &received));

    try send(clients[1], "ok");
    try testing.expect(try waitReadable(client, 1000));
    try testing.expectEqual(Received{ .bytes = 2 }, try receive(client, &received));

    listener.requestStop();
    try testing.expectEqual(null, try listener.wait(&clients));
}

test "connect: a socket file nobody listens on is refused (a dead instance's)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(&buffer, tmp, "mdr.sock");
    const listener: Listener = try .bind(path);
    // Close without unlinking, as a crash would.
    _ = linux.close(listener.stop_fd);
    _ = linux.close(listener.fd);
    try testing.expectError(error.Refused, connect(path));
    // The next instance binds over it.
    var next: Listener = try .bind(path);
    next.deinit(path);
}

test "signalTerm ends a child process" {
    const io = testing.io;
    const argv = [_][]const u8{ "sleep", "30" };
    var child = try std.process.spawn(io, .{ .argv = &argv });
    const pid = child.id orelse return error.TestUnexpectedResult;
    signalTerm(@intCast(pid));
    const term = try child.wait(io);
    try testing.expect(term == .signal);
}
