//! Single instance and the IPC server (DESIGN §8, ADR-041).
//!
//! **Claim** (`claim`, main thread, before any other thread exists): the process that takes the
//! `flock` on `mdr.lock` is the instance; it binds `mdr.sock` (unlinking a dead instance's) and
//! later serves on it. Any other process connects and hands its request over (`HELLO`, `OPEN`),
//! then exits. The lock, not the socket file, decides who serves: two `mdr` started together
//! can't both see a stale socket, unlink each other's and end up as two instances. A process
//! that finds the lock held but nobody listening yet (the instance is between its lock and its
//! bind, ≈ µs) retries until `limits.ipc_hand_off_timeout_ms`.
//!
//! **Server** (one thread): `poll` over the listener and ≤ `limits.ipc_clients_max` clients.
//! Each client slot owns a receive buffer of one maximum frame (reserved address space: pages are
//! touched only as bytes arrive). Frames are parsed in place (`ipc_frame.parse`); OPEN and FOCUS
//! go to the UI thread through an SPSC ring plus one SDL wake per batch. The UI thread owns the
//! policy (what an OPEN does to the shown document); the server only checks and forwards.
//!
//! Fault model: a malformed or oversize frame, a missing HELLO, an unsupported version or a
//! peer of another user gets `ERROR` (where a reply is possible) and the connection is closed;
//! nothing a client sends reaches the UI unchecked. A full request ring answers `ERROR` "busy"
//! and keeps the connection (shed at the edge). BUFFER, CURSOR and CLOSE are valid frames that
//! this version answers with `ERROR` (their handling is M3 task 5's).
//!
//! Estimate (CLI hand-off): connect + 2 frames (≈ 60 B) + one wake ≈ 50–100 µs on the server
//! side, then the UI's reload job (README: ≈ 1.5 ms parse + layout). No allocation: every buffer
//! and ring is reserved when the server starts.
const std = @import("std");
const limits = @import("limits");
const core = @import("core");
const platform = @import("platform");
const ipc_frame = @import("ipc_frame.zig");

const socket = platform.ipc_socket;
const assert = std.debug.assert;
const log = std.log.scoped(.ipc);

pub const protocol_version: u16 = 1;

/// Where the socket and the lock live: `$XDG_RUNTIME_DIR/mdr.{sock,lock}` (a 0700 directory of
/// the user's), else `/tmp/mdr-$UID.{sock,lock}`.
pub const Paths = struct {
    socket_buffer: [socket_path_bytes_max + 1]u8,
    socket_len: u32,
    lock_buffer: [std.fs.max_path_bytes]u8,
    lock_len: u32,

    /// `sockaddr_un.sun_path` is 108 bytes, NUL included.
    const socket_path_bytes_max = 107;

    pub fn init(runtime_dir: ?[]const u8) error{PathTooLong}!Paths {
        var paths: Paths = undefined;
        if (runtime_dir) |dir| if (dir.len > 0 and dir[0] == '/') {
            try paths.set("{s}/mdr.sock", "{s}/mdr.lock", .{dir});
            return paths;
        };
        try paths.set("/tmp/mdr-{d}.sock", "/tmp/mdr-{d}.lock", .{socket.userId()});
        return paths;
    }

    fn set(paths: *Paths, comptime socket_format: []const u8, comptime lock_format: []const u8, args: anytype) error{PathTooLong}!void {
        const socket_path = std.fmt.bufPrintSentinel(&paths.socket_buffer, socket_format, args, 0) catch return error.PathTooLong;
        const lock_path = std.fmt.bufPrintSentinel(&paths.lock_buffer, lock_format, args, 0) catch return error.PathTooLong;
        paths.socket_len = @intCast(socket_path.len);
        paths.lock_len = @intCast(lock_path.len);
    }

    pub fn socketPath(paths: *const Paths) [:0]const u8 {
        return paths.socket_buffer[0..paths.socket_len :0];
    }

    pub fn lockPath(paths: *const Paths) [:0]const u8 {
        return paths.lock_buffer[0..paths.lock_len :0];
    }
};

/// This process serves: it holds the lock and a bound, listening socket. `release` unlinks the
/// socket, then drops the lock (in that order, so a successor never finds our file).
pub const Instance = struct {
    paths: Paths,
    lock: socket.Lock,
    listener: socket.Listener,

    pub fn release(instance: *Instance) void {
        instance.listener.deinit(instance.paths.socketPath());
        instance.lock.release();
        instance.* = undefined;
    }
};

/// What the running instance should do with this process's request. Null: nothing (a second
/// `mdr --daemon` only checks that an instance runs).
pub const Open = struct { path: []const u8, flags: ipc_frame.OpenFlags };

pub const Claim = union(enum) {
    instance: Instance,
    /// The running instance took the request: this process is done.
    handed_off,
};

pub const ClaimError = socket.Error || error{
    /// The lock is held but nobody answered on the socket within the timeout.
    InstanceUnreachable,
    /// The socket's owner is another user.
    InstanceForeign,
    /// The instance answered with `ERROR` (already logged).
    InstanceRefused,
};

/// Main thread, while the process has one thread (`Listener.bind` sets a temporary umask).
pub fn claim(io: std.Io, paths: Paths, open: ?Open) ClaimError!Claim {
    const deadline = std.Io.Timestamp.now(io, .awake).addDuration(.fromMilliseconds(limits.ipc_hand_off_timeout_ms));
    while (true) {
        if (try socket.Lock.acquire(paths.lockPath())) |lock_taken| {
            var lock = lock_taken;
            errdefer lock.release();
            const listener = try socket.Listener.bind(paths.socketPath());
            return .{ .instance = .{ .paths = paths, .lock = lock, .listener = listener } };
        }
        if (socket.connect(paths.socketPath())) |fd| {
            defer socket.close(fd);
            if (try socket.peerUid(fd) != socket.userId()) return error.InstanceForeign;
            try handOff(fd, open);
            return .handed_off;
        } else |err| switch (err) {
            // The holder is between its lock and its bind (or exiting): look again shortly.
            error.NoSocket, error.Refused => {},
            else => |other| return other,
        }
        if (std.Io.Timestamp.now(io, .awake).nanoseconds > deadline.nanoseconds) return error.InstanceUnreachable;
        io.sleep(.fromMilliseconds(5), .awake) catch return error.InstanceUnreachable;
    }
}

/// Sends HELLO (+ OPEN), closes the sending side, and reads until the instance closes the
/// connection: any `ERROR` it sent on the way is printed and fails the hand-off.
fn handOff(fd: i32, open: ?Open) ClaimError!void {
    var out: [ipc_frame.header_bytes + 2 + limits.ipc_path_bytes_max + 8]u8 = undefined;
    const hello = ipc_frame.encode(&out, .{ .hello = .{ .version = protocol_version, .client = .cli } }) catch unreachable; // 8 bytes.
    try socket.send(fd, hello);
    if (open) |request| {
        const frame = ipc_frame.encode(&out, .{ .open = .{ .flags = request.flags, .path = request.path } }) catch unreachable; // Sized for the longest path.
        try socket.send(fd, frame);
    }
    socket.shutdownWrite(fd);
    var received: [4096]u8 = undefined;
    var filled: usize = 0;
    var refused = false;
    while (true) {
        if (!try socket.waitReadable(fd, limits.ipc_hand_off_timeout_ms)) return error.InstanceUnreachable;
        // A reply longer than the buffer is cut: the instance's messages are one line.
        if (filled == received.len) filled = 0;
        switch (try socket.receive(fd, received[filled..])) {
            .end => break,
            .would_block => continue,
            .bytes => |count| filled += count,
        }
        while (ipc_frame.parse(received[0..filled]) catch break) |split| {
            switch (split.frame) {
                .@"error" => |message| {
                    log.err("the running mdr refused: {s}", .{message});
                    refused = true;
                },
                else => {},
            }
            std.mem.copyForwards(u8, received[0 .. filled - split.size_bytes], received[split.size_bytes..filled]);
            filled -= split.size_bytes;
        }
    }
    if (refused) return error.InstanceRefused;
}

/// IPC thread → UI: an OPEN or a FOCUS, with its path copied out of the client's buffer.
pub const Request = struct {
    kind: enum { open, focus },
    flags: ipc_frame.OpenFlags,
    path_len: u16,
    path_buffer: [limits.ipc_path_bytes_max]u8,

    pub fn path(request: *const Request) []const u8 {
        return request.path_buffer[0..request.path_len];
    }
};

const Client = struct {
    /// Reserved address space for one maximum frame; touched as bytes arrive.
    arena: core.BoundedArena,
    buffer: []u8,
    filled: usize,
    hello: bool,
};

pub const Server = struct {
    listener: *const socket.Listener,
    waker: platform.sdl.Waker,
    requests: core.ring.SpscRing(Request, limits.ipc_requests_ring_capacity),
    thread: std.Thread,
    /// Server thread only. `fds[i] < 0`: slot i is free.
    fds: [limits.ipc_clients_max]i32,
    clients: [limits.ipc_clients_max]Client,
    /// Server thread only: a request was pushed since the last wake.
    pushed: bool,

    pub const StartError = core.BoundedArena.InitError || core.BoundedArena.Error || std.Thread.SpawnError;

    /// In place (the thread points at `server`: it must not move). Serves on `instance`'s
    /// listener, which must outlive the server.
    pub fn start(server: *Server, instance: *const Instance, waker: platform.sdl.Waker) StartError!void {
        server.listener = &instance.listener;
        server.waker = waker;
        server.requests.init();
        server.fds = @splat(-1);
        server.pushed = false;
        var reserved: u32 = 0;
        errdefer for (server.clients[0..reserved]) |*client| client.arena.deinit();
        for (&server.clients) |*client| {
            client.arena = try .init(limits.ipc_frame_bytes_max);
            reserved += 1;
            client.buffer = try client.arena.alloc(limits.ipc_frame_bytes_max, .@"1");
            client.filled = 0;
            client.hello = false;
        }
        server.thread = try std.Thread.spawn(.{}, loop, .{server});
    }

    pub fn stop(server: *Server) void {
        server.listener.requestStop();
        server.thread.join();
        for (&server.fds, &server.clients) |*fd, *client| {
            if (fd.* >= 0) socket.close(fd.*);
            fd.* = -1;
            client.arena.deinit();
        }
    }

    /// UI thread: the next OPEN or FOCUS a client sent, in arrival order.
    pub fn popRequest(server: *Server) ?Request {
        return server.requests.pop();
    }

    fn loop(server: *Server) void {
        while (true) {
            const ready = (server.listener.wait(&server.fds) catch |err| {
                log.err("the IPC server stopped ({t}): `mdr file.md` now starts a second instance", .{err});
                return;
            }) orelse return;
            if (ready.listener) server.acceptAll();
            var clients = ready.clients.iterator(.{});
            while (clients.next()) |slot| server.service(@intCast(slot));
            if (server.pushed) server.waker.wake();
            server.pushed = false;
        }
    }

    fn acceptAll(server: *Server) void {
        while (true) {
            const fd = (server.listener.accept() catch |err| {
                log.warn("accept failed: {t}", .{err});
                return;
            }) orelse return;
            const uid = socket.peerUid(fd) catch null;
            if (uid != socket.userId()) {
                log.warn("refused a connection from user {?d}", .{uid});
                socket.close(fd);
                continue;
            }
            const slot = std.mem.indexOfScalar(i32, &server.fds, -1) orelse {
                reply(fd, "too many clients", .{});
                socket.close(fd);
                continue;
            };
            server.fds[slot] = fd;
            server.clients[slot].filled = 0;
            server.clients[slot].hello = false;
        }
    }

    /// One receive (so a client streaming a large frame doesn't starve the others), then every
    /// complete frame in the buffer.
    fn service(server: *Server, slot: u32) void {
        const fd = server.fds[slot];
        const client = &server.clients[slot];
        assert(fd >= 0);
        assert(client.filled < client.buffer.len); // Complete frames were consumed; a part is < max.
        switch (socket.receive(fd, client.buffer[client.filled..]) catch .end) {
            .end => return server.drop(slot),
            .would_block => return,
            .bytes => |count| client.filled += count,
        }
        var consumed: usize = 0;
        while (true) {
            const split = (ipc_frame.parse(client.buffer[consumed..client.filled]) catch |err| {
                reply(fd, "bad frame: {t}", .{err});
                return server.drop(slot);
            }) orelse break;
            if (!server.handle(slot, split.frame)) return server.drop(slot);
            consumed += split.size_bytes;
        }
        std.mem.copyForwards(u8, client.buffer[0 .. client.filled - consumed], client.buffer[consumed..client.filled]);
        client.filled -= consumed;
    }

    /// Returns whether to keep the connection.
    fn handle(server: *Server, slot: u32, frame: ipc_frame.Frame) bool {
        const fd = server.fds[slot];
        const client = &server.clients[slot];
        if (!client.hello and frame != .hello) {
            reply(fd, "the first frame must be HELLO", .{});
            return false;
        }
        switch (frame) {
            .hello => |hello| {
                if (hello.version != protocol_version) {
                    reply(fd, "protocol version {d} is not supported; this mdr speaks {d}", .{ hello.version, protocol_version });
                    return false;
                }
                client.hello = true;
            },
            .open => |open| server.forward(fd, .open, open.flags, open.path),
            .focus => |path| server.forward(fd, .focus, .{}, path),
            .buffer, .cursor, .close => reply(fd, "{t} is not supported by this mdr yet", .{std.meta.activeTag(frame)}),
            .@"error" => return false,
        }
        return true;
    }

    fn forward(server: *Server, fd: i32, kind: @FieldType(Request, "kind"), flags: ipc_frame.OpenFlags, path: []const u8) void {
        assert(path.len <= limits.ipc_path_bytes_max); // ipc_frame checked it.
        var request: Request = .{ .kind = kind, .flags = flags, .path_len = @intCast(path.len), .path_buffer = undefined };
        @memcpy(request.path_buffer[0..path.len], path);
        if (!server.requests.push(request)) return reply(fd, "busy: try again", .{});
        server.pushed = true;
    }

    fn drop(server: *Server, slot: u32) void {
        socket.close(server.fds[slot]);
        server.fds[slot] = -1;
        const client = &server.clients[slot];
        // Gives back the pages a large BUFFER touched; the slot keeps its reservation.
        client.arena.reset(limits.ipc_client_retain_bytes);
        client.buffer = client.arena.alloc(limits.ipc_frame_bytes_max, .@"1") catch unreachable; // Its own capacity, just rewound.
        client.filled = 0;
        client.hello = false;
    }
};

/// Best effort: a client that can't take a short `ERROR` is about to be dropped anyway.
fn reply(fd: i32, comptime format: []const u8, args: anytype) void {
    var message: [256]u8 = undefined;
    const text = std.fmt.bufPrint(&message, format, args) catch message[0..];
    var out: [message.len + ipc_frame.header_bytes + 1]u8 = undefined;
    const frame = ipc_frame.encode(&out, .{ .@"error" = text }) catch unreachable; // Sized for it.
    socket.send(fd, frame) catch |err| log.debug("cannot send ERROR to a client: {t}", .{err});
}

const testing = std.testing;

test "Paths: the runtime dir when it is absolute, else /tmp with the uid" {
    const runtime = try Paths.init("/run/user/1000");
    try testing.expectEqualStrings("/run/user/1000/mdr.sock", runtime.socketPath());
    try testing.expectEqualStrings("/run/user/1000/mdr.lock", runtime.lockPath());
    var expected: [64]u8 = undefined;
    for ([_]?[]const u8{ null, "", "relative/dir" }) |dir| {
        const fallback = try Paths.init(dir);
        try testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "/tmp/mdr-{d}.sock", .{socket.userId()}), fallback.socketPath());
    }
    try testing.expectError(error.PathTooLong, Paths.init("/" ++ @as([100]u8, @splat('d'))));
}

/// A test client: connects, sends `frames`, closes its side, returns the ERROR messages joined.
fn talk(paths: *const Paths, frames: []const ipc_frame.Frame, replies: []u8) ![]const u8 {
    const fd = try socket.connect(paths.socketPath());
    defer socket.close(fd);
    var out: [512]u8 = undefined;
    for (frames) |frame| try socket.send(fd, try ipc_frame.encode(&out, frame));
    socket.shutdownWrite(fd);
    var raw: [1024]u8 = undefined;
    var filled: usize = 0;
    while (try socket.waitReadable(fd, 2000)) {
        switch (try socket.receive(fd, raw[filled..])) {
            .end => break,
            .would_block => {},
            .bytes => |count| filled += count,
        }
    }
    var joined: usize = 0;
    var rest = raw[0..filled];
    while (try ipc_frame.parse(rest)) |split| : (rest = rest[split.size_bytes..]) {
        const message = split.frame.@"error";
        @memcpy(replies[joined..][0..message.len], message);
        replies[joined + message.len] = '|';
        joined += message.len + 1;
    }
    return replies[0..joined];
}

test "claim + Server: the first process serves, a second hands its OPEN over and exits" {
    try platform.sdl.initHeadless();
    defer platform.sdl.deinit();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try std.Io.Dir.cwd().realPathFile(io, ".zig-cache/tmp", &dir_buffer);
    var runtime_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const runtime = try std.fmt.bufPrint(&runtime_buffer, "{s}/{s}", .{ dir_buffer[0..dir_len], tmp.sub_path });
    const paths = try Paths.init(runtime);

    var first = try claim(io, paths, null);
    try testing.expect(first == .instance);
    defer first.instance.release();
    const server = try testing.allocator.create(Server);
    defer testing.allocator.destroy(server);
    try server.start(&first.instance, try platform.sdl.registerWake());
    defer server.stop();

    // A second `mdr /x/doc.md`: its OPEN arrives at the UI with a wake.
    try testing.expectEqual(.handed_off, try claim(io, paths, .{ .path = "/x/doc.md", .flags = .{ .focus = true } }));
    while (try platform.sdl.waitEvent() != .wake) {}
    const request = server.popRequest().?;
    try testing.expectEqual(.open, request.kind);
    try testing.expect(request.flags.focus);
    try testing.expectEqualStrings("/x/doc.md", request.path());

    var replies: [1024]u8 = undefined;
    // HELLO first; versions other than 1 are refused.
    try testing.expectEqualStrings("the first frame must be HELLO|", try talk(&paths, &.{.{ .focus = "/a" }}, &replies));
    try testing.expectEqualStrings("protocol version 2 is not supported; this mdr speaks 1|", try talk(&paths, &.{
        .{ .hello = .{ .version = 2, .client = .nvim } },
    }, &replies));
    // Task 5's frames are answered, and the connection stays usable for the FOCUS after them.
    try testing.expectEqualStrings("buffer is not supported by this mdr yet|", try talk(&paths, &.{
        .{ .hello = .{ .version = 1, .client = .nvim } },
        .{ .buffer = .{ .path = "/a", .changedtick = 1, .text = "x" } },
        .{ .focus = "/a" },
    }, &replies));
    while (try platform.sdl.waitEvent() != .wake) {}
    try testing.expectEqualStrings("/a", server.popRequest().?.path());
    try testing.expectEqual(null, server.popRequest());

    // A malformed frame is answered and closes the connection.
    const fd = try socket.connect(paths.socketPath());
    defer socket.close(fd);
    try socket.send(fd, "\x01\x00\x00\x00\x09");
    try testing.expect(try socket.waitReadable(fd, 2000));
    var raw: [128]u8 = undefined;
    const got = try socket.receive(fd, &raw);
    try testing.expectEqualStrings("bad frame: UnknownType", (try ipc_frame.parse(raw[0..got.bytes])).?.frame.@"error");
}
