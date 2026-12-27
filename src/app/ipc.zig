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
//! touched only as bytes arrive). Frames are parsed in place (`ipc_frame.parse`); every
//! request goes to the UI thread through an SPSC ring plus one SDL wake per batch. A BUFFER's text
//! goes into its path's incoming slot first (`incoming.zig`, latest wins), and the ring carries
//! only the slot's ticket. The UI thread owns the policy (what an OPEN does to the shown document,
//! which source wins); the server only checks and forwards. A client that disconnects releases
//! its buffers: each becomes a CLOSE.
//!
//! Fault model: a malformed or oversize frame, a missing HELLO, an unsupported version or a
//! peer of another user gets `ERROR` (where a reply is possible) and the connection is closed;
//! nothing a client sends reaches the UI unchecked. A full request ring answers `ERROR` "busy"
//! and keeps the connection (shed at the edge; a BUFFER's text is in its slot all the same, and
//! the next keystroke's request brings it). More than `limits.docs_max` streamed buffers, or one
//! over `limits.doc_bytes_max`, gets `ERROR` and keeps the connection.
//!
//! Estimate (CLI hand-off): connect + 2 frames (≈ 60 B) + one wake ≈ 50–100 µs on the server
//! side, then the UI's reload job (README: ≈ 1.5 ms parse + layout). No allocation: every buffer
//! and ring is reserved when the server starts.
const std = @import("std");
const limits = @import("limits");
const core = @import("core");
const platform = @import("platform");
const ipc_frame = @import("ipc_frame.zig");
const incoming_mod = @import("incoming.zig");

const socket = platform.ipc_socket;
const assert = std.debug.assert;
const log = std.log.scoped(.ipc);

pub const protocol_version: u16 = 2;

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

/// The lock file's fixed record layout (DESIGN §8): magic `"MDRS"` (4) · format `1` (1) ·
/// version length (1) · version (64) · exe inode (8) · exe mtime ns (8) · exe size (8) ·
/// config path hash (8) · config kind (1) · config length (4) · config hash (8). A version past
/// 64 bytes is an invariant violation (build versions are short).
const state_magic = "MDRS";
const state_format: u8 = 1;
const state_version_bytes = 64;
const state_bytes = 4 + 1 + 1 + state_version_bytes + 8 + 8 + 8 + 8 + 1 + 4 + 8; // 115.
comptime {
    std.debug.assert(state_bytes <= limits.ipc_state_bytes_max);
}

/// What we know about the config file an instance started from, hashed so two processes agree
/// without sharing the bytes. `missing`: no usable path or file; `unreadable`: present but not
/// read (oversize, a read error); `read`: the bytes were read, with their length and hash.
pub const ConfigFingerprint = struct {
    kind: Kind = .missing,
    len: u32 = 0,
    hash: u64 = 0,

    pub const Kind = enum(u8) { missing, unreadable, read };

    pub fn ofText(text: []const u8) ConfigFingerprint {
        return .{ .kind = .read, .len = @intCast(text.len), .hash = std.hash.Wyhash.hash(0, text) };
    }

    pub fn eql(a: ConfigFingerprint, b: ConfigFingerprint) bool {
        return a.kind == b.kind and a.len == b.len and a.hash == b.hash;
    }
};

/// Who an instance is: the binary's version and executable, and the config it started from. Two
/// instances with equal identities serve identically, so one of them must go.
pub const Identity = struct {
    version: []const u8,
    exe_inode: u64,
    exe_mtime_ns: i64,
    exe_size: u64,
    config_path: []const u8,
    config: ConfigFingerprint,
    /// The newcomer's config was read and parsed with zero diagnostics and was not implicitly
    /// missing (ADR-099). Not in the lock record: only the process claiming the lock uses it, so a
    /// non-clean newcomer never replaces a healthy instance serving its last good config.
    config_clean: bool = false,

    /// Stats `/proc/self/exe`; on failure the executable fields stay zero (still a valid identity:
    /// two processes that both failed to stat still compare equal on them).
    pub fn init(io: std.Io, version: []const u8, config_path: []const u8, config: ConfigFingerprint) Identity {
        var identity: Identity = .{
            .version = version,
            .exe_inode = 0,
            .exe_mtime_ns = 0,
            .exe_size = 0,
            .config_path = config_path,
            .config = config,
        };
        const stat = std.Io.Dir.cwd().statFile(io, "/proc/self/exe", .{}) catch return identity;
        identity.exe_inode = @intCast(stat.inode);
        identity.exe_mtime_ns = @intCast(std.math.clamp(stat.mtime.nanoseconds, @as(i96, std.math.minInt(i64)), @as(i96, std.math.maxInt(i64))));
        identity.exe_size = stat.size;
        return identity;
    }

    pub fn eql(a: Identity, b: Identity) bool {
        return std.mem.eql(u8, a.version, b.version) and
            a.exe_inode == b.exe_inode and a.exe_mtime_ns == b.exe_mtime_ns and a.exe_size == b.exe_size and
            std.mem.eql(u8, a.config_path, b.config_path) and ConfigFingerprint.eql(a.config, b.config);
    }
};

/// Why a stored state does not match `identity`. `no_state`: no usable record (an old mdr that
/// never wrote one, or an empty/truncated/unreadable file).
pub const StaleReason = enum { no_state, version, executable, config_path, config };

/// Encodes `identity` into `buffer` (the fixed `state_bytes` record) and returns the bytes.
fn encodeState(buffer: *[limits.ipc_state_bytes_max]u8, identity: *const Identity) []const u8 {
    assert(identity.version.len <= state_version_bytes);
    var at: usize = 0;
    @memcpy(buffer[at..][0..4], state_magic);
    at += 4;
    buffer[at] = state_format;
    at += 1;
    const version_len: u8 = @intCast(identity.version.len);
    buffer[at] = version_len;
    at += 1;
    @memset(buffer[at..][0..state_version_bytes], 0);
    @memcpy(buffer[at..][0..version_len], identity.version);
    at += state_version_bytes;
    std.mem.writeInt(u64, buffer[at..][0..8], identity.exe_inode, .little);
    at += 8;
    std.mem.writeInt(i64, buffer[at..][0..8], identity.exe_mtime_ns, .little);
    at += 8;
    std.mem.writeInt(u64, buffer[at..][0..8], identity.exe_size, .little);
    at += 8;
    std.mem.writeInt(u64, buffer[at..][0..8], std.hash.Wyhash.hash(0, identity.config_path), .little);
    at += 8;
    buffer[at] = @intFromEnum(identity.config.kind);
    at += 1;
    std.mem.writeInt(u32, buffer[at..][0..4], identity.config.len, .little);
    at += 4;
    std.mem.writeInt(u64, buffer[at..][0..8], identity.config.hash, .little);
    at += 8;
    assert(at == state_bytes);
    return buffer[0..at];
}

/// Why the stored record differs from `identity`, or null when it matches (the instance is the
/// same and may serve). `stored` is what `platform.ipc_socket.readContents` returned.
pub fn staleReason(stored: ?[]const u8, identity: *const Identity) ?StaleReason {
    const bytes = stored orelse return .no_state;
    if (bytes.len < state_bytes) return .no_state;
    if (!std.mem.eql(u8, bytes[0..4], state_magic) or bytes[4] != state_format) return .no_state;
    const version_len: usize = bytes[5];
    if (version_len > state_version_bytes) return .no_state;
    if (!std.mem.eql(u8, bytes[6 .. 6 + version_len], identity.version)) return .version;
    if (std.mem.readInt(u64, bytes[70..78], .little) != identity.exe_inode or
        std.mem.readInt(i64, bytes[78..86], .little) != identity.exe_mtime_ns or
        std.mem.readInt(u64, bytes[86..94], .little) != identity.exe_size) return .executable;
    if (std.mem.readInt(u64, bytes[94..102], .little) != std.hash.Wyhash.hash(0, identity.config_path)) return .config_path;
    const kind = std.enums.fromInt(ConfigFingerprint.Kind, bytes[102]) orelse return .config;
    const len = std.mem.readInt(u32, bytes[103..107], .little);
    const hash = std.mem.readInt(u64, bytes[107..115], .little);
    if (kind != identity.config.kind or len != identity.config.len or hash != identity.config.hash) return .config;
    return null;
}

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

    /// Rewrites the lock file's record with `identity` (a later config change re-runs this so a
    /// successor can see what this instance is serving now). A failure is a warning, not an error:
    /// the lock still decides who serves, only the stale-detection hint is missing.
    pub fn writeState(instance: *const Instance, identity: *const Identity) void {
        var buffer: [limits.ipc_state_bytes_max]u8 = undefined;
        instance.lock.replaceContents(encodeState(&buffer, identity)) catch |err|
            log.warn("cannot write the instance state: {t}", .{err});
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

/// The time budgets for a claim: `hand_off_ms` for reaching and handing to a live instance,
/// `replace_ms` for a stale one to quit after being asked, `term_ms` after a SIGTERM, and
/// `signal` whether a stuck stale instance is SIGTERMed before falling back to a hand-off.
pub const ClaimTimeouts = struct {
    hand_off_ms: u32,
    replace_ms: u32,
    term_ms: u32,
    signal: bool,
};

/// Main thread, while the process has one thread (`Listener.bind` sets a temporary umask). Uses
/// the limits' default timeouts and SIGTERMs a stale instance that won't quit.
pub fn claim(io: std.Io, paths: Paths, open: ?Open, identity: *const Identity) ClaimError!Claim {
    return claimWithTimeouts(io, paths, open, identity, .{
        .hand_off_ms = limits.ipc_hand_off_timeout_ms,
        .replace_ms = limits.ipc_replace_timeout_ms,
        .term_ms = limits.ipc_replace_term_ms,
        .signal = true,
    });
}

/// Becomes the instance, or hands `open` to the running one — unless the holder's identity is
/// stale, in which case it is asked to quit (HELLO + QUIT), SIGTERMed if it ignores that past
/// `replace_ms`, and only then handed to as a last resort.
pub fn claimWithTimeouts(io: std.Io, paths: Paths, open: ?Open, identity: *const Identity, timeouts: ClaimTimeouts) ClaimError!Claim {
    const deadline = std.Io.Timestamp.now(io, .awake).addDuration(.fromMilliseconds(timeouts.hand_off_ms));
    while (true) {
        if (try socket.Lock.acquire(paths.lockPath())) |lock_taken| {
            return becomeInstance(paths, lock_taken, identity);
        }
        // Lock held: connect to the holder and either hand off or replace it.
        const fd = socket.connect(paths.socketPath()) catch |err| switch (err) {
            // The holder is between its lock and its bind (or exiting): look again shortly.
            error.NoSocket, error.Refused => {
                if (std.Io.Timestamp.now(io, .awake).nanoseconds > deadline.nanoseconds) return error.InstanceUnreachable;
                io.sleep(.fromMilliseconds(5), .awake) catch return error.InstanceUnreachable;
                continue;
            },
            else => |other| return other,
        };
        if (try socket.peerUid(fd) != socket.userId()) {
            socket.close(fd);
            return error.InstanceForeign;
        }
        const peer_pid = socket.peerPid(fd) catch 0;
        var stored_buffer: [limits.ipc_state_bytes_max]u8 = undefined;
        const stored = socket.readContents(paths.lockPath(), &stored_buffer);
        if (staleReason(stored, identity)) |reason| {
            // A newcomer whose config is missing or diagnosed cannot know it is the better
            // instance: the running one may still be serving its last good config (ADR-099).
            // Hand off instead of replacing it (no QUIT, lock unchanged).
            if (!identity.config_clean) {
                log.info("not replacing the running instance ({t}): the newcomer's config is not clean; handing off", .{reason});
                defer socket.close(fd);
                try handOff(fd, open);
                return .handed_off;
            }
            log.info("replacing stale instance ({t})", .{reason});
            sendFrames(fd, null, true) catch |err| log.debug("cannot QUIT the stale instance: {t}", .{err});
            socket.close(fd);
            if (try replaceOrTakeLock(io, paths, identity, peer_pid, timeouts)) |claimed| return claimed;
            // The stale instance is still serving: hand the request over as a last resort.
            log.warn("the stale instance ignored QUIT; handing the request over", .{});
            const again = socket.connect(paths.socketPath()) catch return error.InstanceUnreachable;
            defer socket.close(again);
            if (try socket.peerUid(again) != socket.userId()) return error.InstanceForeign;
            try handOff(again, open);
            return .handed_off;
        }
        defer socket.close(fd);
        try handOff(fd, open);
        return .handed_off;
    }
}

/// Takes the acquired lock, writes the identity record, and binds the listener. The caller owns
/// `lock` from here on.
fn becomeInstance(paths: Paths, lock: socket.Lock, identity: *const Identity) ClaimError!Claim {
    var held = lock;
    errdefer held.release();
    var buffer: [limits.ipc_state_bytes_max]u8 = undefined;
    held.replaceContents(encodeState(&buffer, identity)) catch |err| log.warn("cannot write the instance state: {t}", .{err});
    const listener = try socket.Listener.bind(paths.socketPath());
    return .{ .instance = .{ .paths = paths, .lock = held, .listener = listener } };
}

/// Polls the lock for `replace_ms` after the stale holder was QUIT, then SIGTERMs it and polls
/// for `term_ms` when `signal` allows. Returns the new instance if the lock was taken, else null.
fn replaceOrTakeLock(io: std.Io, paths: Paths, identity: *const Identity, peer_pid: i32, timeouts: ClaimTimeouts) ClaimError!?Claim {
    if (try pollLock(io, paths, identity, timeouts.replace_ms)) |claimed| return claimed;
    if (timeouts.signal and timeouts.term_ms > 0 and peer_pid > 0) {
        socket.signalTerm(peer_pid);
        if (try pollLock(io, paths, identity, timeouts.term_ms)) |claimed| return claimed;
    }
    return null;
}

/// Acquires the lock within `ms`, or returns null when it stays held.
fn pollLock(io: std.Io, paths: Paths, identity: *const Identity, ms: u32) ClaimError!?Claim {
    const until = std.Io.Timestamp.now(io, .awake).addDuration(.fromMilliseconds(ms));
    while (true) {
        if (try socket.Lock.acquire(paths.lockPath())) |lock_taken| {
            return try becomeInstance(paths, lock_taken, identity);
        }
        if (std.Io.Timestamp.now(io, .awake).nanoseconds > until.nanoseconds) return null;
        io.sleep(.fromMilliseconds(5), .awake) catch return null;
    }
}

/// Sends HELLO, then OPEN (`open`) or QUIT (`quit`), then closes this side's writing.
fn sendFrames(fd: i32, open: ?Open, quit: bool) ClaimError!void {
    var out: [ipc_frame.header_bytes + 2 + limits.ipc_path_bytes_max + 8]u8 = undefined;
    const hello = ipc_frame.encode(&out, .{ .hello = .{ .version = protocol_version, .client = .cli } }) catch unreachable; // 8 bytes.
    try socket.send(fd, hello);
    if (quit) {
        const frame = ipc_frame.encode(&out, .{ .quit = {} }) catch unreachable;
        try socket.send(fd, frame);
    } else if (open) |request| {
        const frame = ipc_frame.encode(&out, .{ .open = .{ .flags = request.flags, .path = request.path } }) catch unreachable; // Sized for the longest path.
        try socket.send(fd, frame);
    }
    socket.shutdownWrite(fd);
}

/// Sends HELLO (+ OPEN), closes the sending side, and reads until the instance closes the
/// connection: any `ERROR` it sent on the way is printed and fails the hand-off.
fn handOff(fd: i32, open: ?Open) ClaimError!void {
    try sendFrames(fd, open, false);
    var received: [limits.ipc_hand_off_reply_bytes]u8 = undefined;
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

/// IPC thread → UI: one request, with its path copied out of the client's buffer.
pub const Request = struct {
    kind: Kind,
    flags: ipc_frame.OpenFlags = .{},
    /// `.buffer`: where its text is.
    ticket: incoming_mod.Ticket = undefined,
    /// `.buffer`: nvim's changedtick (edit-to-photon tracing, ADR-043).
    tick: u32 = 0,
    /// When the IPC thread had the whole frame (CLOCK_MONOTONIC ns, `edit_trace.Stamp.received_ns`).
    received_ns: u64 = 0,
    /// `.cursor`: 1-based line, 0-based byte column (nvim's).
    line: u32 = 0,
    column: u32 = 0,
    path_len: u16,
    path_buffer: [limits.ipc_path_bytes_max]u8,

    pub const Kind = enum {
        open,
        focus,
        buffer,
        cursor,
        /// The buffer at the path was detached (CLOSE, or its client disconnected): its slot is
        /// released, and the disk is the source again.
        close,
        /// BDELETE (v2): delete the buffer at the path like `:bd`.
        bdelete,
        /// QUIT (v2): end the process like `:qa` (no path).
        quit,
    };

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
    io: std.Io,
    listener: *const socket.Listener,
    /// The buffers clients stream (IPC thread: slots; workers: their text).
    incoming: incoming_mod.Incoming,
    waker: platform.sdl.Waker,
    requests: core.ring.SpscRing(Request, limits.ipc_requests_ring_capacity),
    thread: std.Thread,
    /// Server thread only. `fds[i] < 0`: slot i is free.
    fds: [limits.ipc_clients_max]i32,
    clients: [limits.ipc_clients_max]Client,
    /// Server thread only: a request was pushed since the last wake.
    pushed: bool,

    pub const StartError = core.BoundedArena.InitError || core.BoundedArena.Error || std.Thread.SpawnError;

    /// Worker jobs read buffer text from here (`workers.Source.buffer`).
    pub fn buffers(server: *Server) *incoming_mod.Incoming {
        return &server.incoming;
    }

    /// In place (the thread points at `server`: it must not move). Serves on `instance`'s
    /// listener, which must outlive the server.
    pub fn start(server: *Server, io: std.Io, instance: *const Instance, waker: platform.sdl.Waker) StartError!void {
        try server.incoming.init(io);
        errdefer server.incoming.deinit();
        server.io = io;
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
        server.incoming.deinit();
    }

    /// UI thread: the next request a client sent, in arrival order.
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
            .open => |open| server.forward(fd, .{ .kind = .open, .flags = open.flags, .path_len = undefined, .path_buffer = undefined }, open.path),
            .focus => |path| server.forward(fd, .{ .kind = .focus, .path_len = undefined, .path_buffer = undefined }, path),
            .buffer => |buffer| {
                // The whole frame is here: copying it into its slot is part of the edit's latency.
                const received_ns = core.trace.nowNs(server.io);
                const ticket = server.incoming.put(slot, buffer.path, buffer.text) catch |err| {
                    reply(fd, "cannot take the buffer of {s}: {t}", .{ buffer.path, err });
                    return true;
                };
                server.forward(fd, .{ .kind = .buffer, .ticket = ticket, .tick = buffer.changedtick, .received_ns = received_ns, .path_len = undefined, .path_buffer = undefined }, buffer.path);
            },
            .cursor => |cursor| server.forward(fd, .{ .kind = .cursor, .line = cursor.line, .column = cursor.column, .path_len = undefined, .path_buffer = undefined }, cursor.path),
            .close => |path| if (server.incoming.find(path)) |id| server.closeBuffer(fd, id),
            .bdelete => |path| {
                if (server.incoming.find(path)) |id| server.incoming.release(id);
                server.forward(fd, .{ .kind = .bdelete, .path_len = undefined, .path_buffer = undefined }, path);
            },
            .quit => server.forward(fd, .{ .kind = .quit, .path_len = undefined, .path_buffer = undefined }, ""),
            .@"error" => return false,
        }
        return true;
    }

    /// `fd` null: the client is gone, nobody to tell that the ring is full.
    fn forward(server: *Server, fd: ?i32, request_without_path: Request, path: []const u8) void {
        assert(path.len <= limits.ipc_path_bytes_max); // ipc_frame checked it.
        var request = request_without_path;
        if (request.received_ns == 0) request.received_ns = core.trace.nowNs(server.io);
        request.path_len = @intCast(path.len);
        @memcpy(request.path_buffer[0..path.len], path);
        if (!server.requests.push(request)) {
            if (fd) |open_fd| reply(open_fd, "busy: try again", .{}) else log.warn("request ring full: {t} of {s} lost", .{ request.kind, path });
            return;
        }
        server.pushed = true;
    }

    /// Releases a buffer slot and tells the UI (the disk is the source again). A CLOSE lost to a
    /// full ring is still safe: the UI's next job for the slot finds it released and reverts.
    fn closeBuffer(server: *Server, fd: ?i32, id: incoming_mod.SlotId) void {
        var request: Request = .{ .kind = .close, .path_len = undefined, .path_buffer = undefined };
        const path = server.incoming.pathOf(id);
        request.path_len = @intCast(path.len);
        @memcpy(request.path_buffer[0..path.len], path);
        server.incoming.release(id);
        server.forward(fd, request, request.path());
    }

    fn drop(server: *Server, slot: u32) void {
        // nvim quit or crashed without CLOSE: its buffers go back to their files.
        var next: incoming_mod.SlotId = 0;
        while (server.incoming.nextOwnedBy(slot, next)) |id| : (next = id + 1) server.closeBuffer(null, id);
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
    var message: [limits.ipc_error_text_bytes]u8 = undefined;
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
    var bytes: [4096]u8 = undefined;
    var filled: usize = 0;
    for (frames) |frame| filled += (try ipc_frame.encode(bytes[filled..], frame)).len;
    return talkRaw(paths, &.{bytes[0..filled]}, replies);
}

/// Sends each of `sends` with its own `send`, closes the writing side, and returns the `ERROR`
/// texts the server answered, each followed by `|`.
fn talkRaw(paths: *const Paths, sends: []const []const u8, replies: []u8) ![]const u8 {
    const fd = try socket.connect(paths.socketPath());
    defer socket.close(fd);
    for (sends) |bytes| try socket.send(fd, bytes);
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
    const identity = testIdentity(io, 0);

    var first = try claim(io, paths, null, &identity);
    try testing.expect(first == .instance);
    defer first.instance.release();
    const server = try testing.allocator.create(Server);
    defer testing.allocator.destroy(server);
    try server.start(io, &first.instance, try platform.sdl.registerWake());
    defer server.stop();

    // A second `mdr /x/doc.md`: its OPEN arrives at the UI with a wake.
    try testing.expectEqual(.handed_off, try claim(io, paths, .{ .path = "/x/doc.md", .flags = .{ .focus = true } }, &identity));
    while (try platform.sdl.waitEvent() != .wake) {}
    const request = server.popRequest().?;
    try testing.expectEqual(.open, request.kind);
    try testing.expect(request.flags.focus);
    try testing.expectEqualStrings("/x/doc.md", request.path());

    var replies: [1024]u8 = undefined;
    // HELLO first; versions other than 2 are refused.
    try testing.expectEqualStrings("the first frame must be HELLO|", try talk(&paths, &.{.{ .focus = "/a" }}, &replies));
    try testing.expectEqualStrings("protocol version 1 is not supported; this mdr speaks 2|", try talk(&paths, &.{
        .{ .hello = .{ .version = 1, .client = .nvim } },
    }, &replies));
    try testing.expectEqualStrings("protocol version 3 is not supported; this mdr speaks 2|", try talk(&paths, &.{
        .{ .hello = .{ .version = 3, .client = .nvim } },
    }, &replies));
    // An nvim session: BUFFER puts its text in a slot, CURSOR and FOCUS pass through, CLOSE
    // releases the slot. The second buffer is never closed: the disconnect releases it.
    try testing.expectEqualStrings("", try talk(&paths, &.{
        .{ .hello = .{ .version = protocol_version, .client = .nvim } },
        .{ .buffer = .{ .path = "/a", .changedtick = 1, .text = "x" } },
        .{ .cursor = .{ .path = "/a", .line = 4, .column = 2 } },
        .{ .buffer = .{ .path = "/b", .changedtick = 9, .text = "b" } },
        .{ .close = "/a" },
        .{ .close = "/never-streamed" },
        .{ .focus = "/a" },
    }, &replies));
    var kinds: [8]Request.Kind = undefined;
    var paths_seen: [8][8]u8 = undefined;
    var count: usize = 0;
    var buffer_ticket: ?incoming_mod.Ticket = null;
    while (count < 6) {
        _ = try platform.sdl.waitEvent();
        while (server.popRequest()) |got| : (count += 1) {
            kinds[count] = got.kind;
            @memcpy(paths_seen[count][0..got.path_len], got.path());
            if (got.kind == .buffer and buffer_ticket == null) buffer_ticket = got.ticket;
            if (got.kind == .cursor) try testing.expectEqual(@as(u32, 4), got.line);
        }
    }
    try testing.expectEqualSlices(Request.Kind, &.{ .buffer, .cursor, .buffer, .close, .focus, .close }, kinds[0..6]);
    try testing.expectEqualStrings("/b", paths_seen[5][0..2]);
    try testing.expectEqual(@as(?incoming_mod.SlotId, null), server.incoming.find("/a"));
    try testing.expectEqual(@as(?incoming_mod.SlotId, null), server.incoming.find("/b"));
    var arena: core.BoundedArena = try .init(4096);
    defer arena.deinit();
    try testing.expectError(error.Released, server.incoming.take(buffer_ticket.?.slot, buffer_ticket.?.serial, &arena));

    // A malformed frame is answered and closes the connection.
    const fd = try socket.connect(paths.socketPath());
    defer socket.close(fd);
    try socket.send(fd, "\x01\x00\x00\x00\x09");
    try testing.expect(try socket.waitReadable(fd, 2000));
    var raw: [128]u8 = undefined;
    const got = try socket.receive(fd, &raw);
    try testing.expectEqualStrings("bad frame: UnknownType", (try ipc_frame.parse(raw[0..got.bytes])).?.frame.@"error");
}

test "Server: BDELETE releases the streamed slot and QUIT forwards an empty-path request" {
    try platform.sdl.initHeadless();
    defer platform.sdl.deinit();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try std.Io.Dir.cwd().realPathFile(io, ".zig-cache/tmp", &dir_buffer);
    var runtime_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const paths = try Paths.init(try std.fmt.bufPrint(&runtime_buffer, "{s}/{s}", .{ dir_buffer[0..dir_len], tmp.sub_path }));
    const identity = testIdentity(io, 0);
    var first = try claim(io, paths, null, &identity);
    try testing.expect(first == .instance);
    defer first.instance.release();
    const server = try testing.allocator.create(Server);
    defer testing.allocator.destroy(server);
    try server.start(io, &first.instance, try platform.sdl.registerWake());
    defer server.stop();

    var replies: [256]u8 = undefined;
    try testing.expectEqualStrings("", try talk(&paths, &.{
        .{ .hello = .{ .version = protocol_version, .client = .nvim } },
        .{ .buffer = .{ .path = "/a", .changedtick = 1, .text = "x" } },
        .{ .bdelete = "/a" },
        .{ .quit = {} },
    }, &replies));
    const expected = [_]Request.Kind{ .buffer, .bdelete, .quit };
    var got: [3]Request = undefined;
    var count: usize = 0;
    while (count < expected.len) {
        _ = try platform.sdl.waitEvent();
        while (server.popRequest()) |request| : (count += 1) got[count] = request;
    }
    for (expected, 0..) |kind, index| {
        try testing.expectEqual(kind, got[index].kind);
        try testing.expectEqualStrings(if (kind == .quit) "" else "/a", got[index].path());
    }
    try testing.expectEqual(@as(?incoming_mod.SlotId, null), server.incoming.find("/a"));
}

test "Server: frames split across receives, garbage after HELLO, an oversized BUFFER, a full ring (M3 review)" {
    try platform.sdl.initHeadless();
    defer platform.sdl.deinit();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try std.Io.Dir.cwd().realPathFile(io, ".zig-cache/tmp", &dir_buffer);
    var runtime_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const paths = try Paths.init(try std.fmt.bufPrint(&runtime_buffer, "{s}/{s}", .{ dir_buffer[0..dir_len], tmp.sub_path }));
    const identity = testIdentity(io, 0);
    var first = try claim(io, paths, null, &identity);
    try testing.expect(first == .instance);
    defer first.instance.release();
    const server = try testing.allocator.create(Server);
    defer testing.allocator.destroy(server);
    try server.start(io, &first.instance, try platform.sdl.registerWake());
    defer server.stop();
    var replies: [4096]u8 = undefined;

    // A frame cut in two sends (and a third mid-header) arrives whole.
    var bytes: [256]u8 = undefined;
    const hello_bytes = (try ipc_frame.encode(&bytes, .{ .hello = .{ .version = protocol_version, .client = .nvim } })).len;
    var filled: usize = hello_bytes;
    filled += (try ipc_frame.encode(bytes[filled..], .{ .cursor = .{ .path = "/split", .line = 7, .column = 3 } })).len;
    // HELLO and 2 bytes of the CURSOR's header; most of it; its last 5 bytes.
    try testing.expectEqualStrings("", try talkRaw(&paths, &.{ bytes[0 .. hello_bytes + 2], bytes[hello_bytes + 2 .. filled - 5], bytes[filled - 5 .. filled] }, &replies));
    while (try platform.sdl.waitEvent() != .wake) {}
    const split = server.popRequest().?;
    try testing.expectEqual(.cursor, split.kind);
    try testing.expectEqual(@as(u32, 7), split.line);
    try testing.expectEqualStrings("/split", split.path());
    try testing.expectEqual(@as(?Request, null), server.popRequest());

    // Garbage after HELLO is answered and ends the connection; nothing reaches the UI.
    const hello = bytes[0..hello_bytes];
    try testing.expectEqualStrings("bad frame: UnknownType|", try talkRaw(&paths, &.{ hello, "\x01\x00\x00\x00\x09" }, &replies));

    // A BUFFER one byte over the document limit (within the frame limit) is refused; the
    // connection stays, so the CURSOR after it passes.
    const big: ipc_frame.Frame = .{ .buffer = .{ .path = "/big", .changedtick = 1, .text = "" } };
    const big_text_bytes = limits.doc_bytes_max + 1;
    const big_frame = try testing.allocator.alloc(u8, ipc_frame.encodedBytes(big) + big_text_bytes + ipc_frame.encodedBytes(.{ .cursor = .{ .path = "/big", .line = 1, .column = 0 } }) + 9);
    defer testing.allocator.free(big_frame);
    const text = try testing.allocator.alloc(u8, big_text_bytes);
    defer testing.allocator.free(text);
    @memset(text, 'x');
    var at: usize = 0;
    at += (try ipc_frame.encode(big_frame[at..], .{ .hello = .{ .version = protocol_version, .client = .nvim } })).len;
    at += (try ipc_frame.encode(big_frame[at..], .{ .buffer = .{ .path = "/big", .changedtick = 1, .text = text } })).len;
    at += (try ipc_frame.encode(big_frame[at..], .{ .cursor = .{ .path = "/big", .line = 1, .column = 0 } })).len;
    try testing.expectEqualStrings("cannot take the buffer of /big: BufferTooLarge|", try talkRaw(&paths, &.{big_frame[0..at]}, &replies));
    while (try platform.sdl.waitEvent() != .wake) {}
    try testing.expectEqual(.cursor, server.popRequest().?.kind);
    try testing.expectEqual(@as(?incoming_mod.SlotId, null), server.incoming.find("/big"));

    // The UI not keeping up: past the ring's capacity, each request is answered "busy".
    const extra = 3; // HELLO + 2 CURSORs past the ring: 2 answers.
    var many: [limits.ipc_requests_ring_capacity + extra]ipc_frame.Frame = undefined;
    many[0] = .{ .hello = .{ .version = protocol_version, .client = .nvim } };
    for (many[1..]) |*frame| frame.* = .{ .cursor = .{ .path = "/a", .line = 1, .column = 0 } };
    try testing.expectEqualStrings("busy: try again|busy: try again|", try talk(&paths, &many, &replies));
    var popped: u32 = 0;
    while (server.popRequest()) |_| popped += 1;
    try testing.expectEqual(limits.ipc_requests_ring_capacity, popped);
}

/// The identity the instance tests below use; the version is short and the fingerprint distinct,
/// so a change in any field is a distinct stale reason.
fn testIdentity(io: std.Io, hash: u64) Identity {
    var identity = Identity.init(io, "1.0", "/tmp/mdr-test/config.toml", .{ .kind = .read, .len = 10, .hash = hash });
    identity.config_clean = true;
    return identity;
}

/// Builds the Paths for a fresh `.zig-cache/tmp/<name>` directory (the socket and lock live in it).
fn testPaths(io: std.Io, tmp: anytype) !Paths {
    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try std.Io.Dir.cwd().realPathFile(io, ".zig-cache/tmp", &dir_buffer);
    var runtime_buffer: [std.fs.max_path_bytes]u8 = undefined;
    return Paths.init(try std.fmt.bufPrint(&runtime_buffer, "{s}/{s}", .{ dir_buffer[0..dir_len], tmp.sub_path }));
}

/// Runs `claim` on a thread and reports the outcome through out-params (an error union cannot be
/// the direct result, since the test must keep it alive past the thread).
fn claimOnThread(io: std.Io, paths: Paths, identity: *const Identity, out: *?Claim, err: *?ClaimError) std.Thread {
    return std.Thread.spawn(.{}, struct {
        fn run(io_value: std.Io, paths_value: Paths, identity_value: *const Identity, out_value: *?Claim, err_value: *?ClaimError) void {
            out_value.* = claim(io_value, paths_value, null, identity_value) catch |e| {
                err_value.* = e;
                return;
            };
        }
    }.run, .{ io, paths, identity, out, err }) catch unreachable;
}

test "Identity: encode/decode round-trips and staleReason names each difference" {
    const io = testing.io;
    const identity = testIdentity(io, 42);
    var buffer: [limits.ipc_state_bytes_max]u8 = undefined;
    const encoded = encodeState(&buffer, &identity);
    // The record decodes back to no stale reason, and every field names its own difference.
    try testing.expectEqual(@as(?StaleReason, null), staleReason(encoded, &identity));
    var changed = identity;
    changed.version = "2.0";
    try testing.expectEqual(StaleReason.version, staleReason(encoded, &changed));
    changed = identity;
    changed.exe_inode +%= 1;
    try testing.expectEqual(StaleReason.executable, staleReason(encoded, &changed));
    changed = identity;
    changed.config_path = "/tmp/mdr-test/other.toml";
    try testing.expectEqual(StaleReason.config_path, staleReason(encoded, &changed));
    changed = identity;
    changed.config.hash +%= 1;
    try testing.expectEqual(StaleReason.config, staleReason(encoded, &changed));
    // A missing, empty or truncated record is `no_state`.
    try testing.expectEqual(StaleReason.no_state, staleReason(null, &identity));
    try testing.expectEqual(StaleReason.no_state, staleReason(&[_]u8{}, &identity));
    try testing.expectEqual(StaleReason.no_state, staleReason(encoded[0..5], &identity));
}

test "ConfigFingerprint: missing, unreadable and read compare by kind, length and hash" {
    const a = ConfigFingerprint.ofText("a");
    const b = ConfigFingerprint.ofText("b");
    try testing.expect(!ConfigFingerprint.eql(a, b));
    try testing.expect(ConfigFingerprint.eql(a, ConfigFingerprint.ofText("a")));
    try testing.expectEqual(ConfigFingerprint.Kind.read, a.kind);
    try testing.expectEqual(@as(u32, 1), a.len);
    try testing.expect(!ConfigFingerprint.eql(.{}, a)); // `.missing` != `.read`.
}

test "claim: same identity hands off, stale identity replaces the instance" {
    try platform.sdl.initHeadless();
    defer platform.sdl.deinit();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(io, tmp);
    const identity = testIdentity(io, 42);

    var first = try claim(io, paths, null, &identity);
    try testing.expect(first == .instance);
    var instance_live = true;
    defer if (instance_live) first.instance.release();
    const server = try testing.allocator.create(Server);
    defer testing.allocator.destroy(server);
    try server.start(io, &first.instance, try platform.sdl.registerWake());
    var server_live = true;
    defer if (server_live) server.stop();

    // The same identity is a hand-off, and the OPEN arrives at the UI.
    try testing.expectEqual(Claim.handed_off, try claim(io, paths, .{ .path = "/x/doc.md", .flags = .{ .focus = true } }, &identity));
    while (try platform.sdl.waitEvent() != .wake) {}
    try testing.expectEqual(.open, server.popRequest().?.kind);

    // A changed config fingerprint is stale: the claim QUITs the instance and replaces it. The
    // claim runs on a thread while this test waits for the QUIT request, then drops the old
    // instance, which releases the lock for the claimant.
    const stale = testIdentity(io, 43);
    var claimed: ?Claim = null;
    var claim_err: ?ClaimError = null;
    const thread = claimOnThread(io, paths, &stale, &claimed, &claim_err);
    var saw_quit = false;
    var guard: u32 = 0;
    while (!saw_quit) : (guard += 1) {
        _ = try platform.sdl.waitEvent();
        while (server.popRequest()) |request| {
            if (request.kind == .quit) saw_quit = true;
        }
        try testing.expect(guard < 1000);
    }
    server.stop();
    server_live = false;
    first.instance.release();
    instance_live = false;
    thread.join();
    try testing.expect(claim_err == null);
    const replaced = claimed.?;
    try testing.expect(replaced == .instance);
    var new_instance = replaced.instance;
    defer new_instance.release();
    // The new lock file holds the new identity.
    var stored_buffer: [limits.ipc_state_bytes_max]u8 = undefined;
    const stored = socket.readContents(paths.lockPath(), &stored_buffer) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(?StaleReason, null), staleReason(stored, &stale));
}

test "claim: legacy empty lock state is replaced" {
    try platform.sdl.initHeadless();
    defer platform.sdl.deinit();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(io, tmp);
    const identity = testIdentity(io, 42);

    var first = try claim(io, paths, null, &identity);
    try testing.expect(first == .instance);
    var instance_live = true;
    defer if (instance_live) first.instance.release();
    // Simulate a pre-state instance: truncate the lock file to nothing.
    first.instance.lock.replaceContents(&[_]u8{}) catch return error.TestUnexpectedResult;
    const server = try testing.allocator.create(Server);
    defer testing.allocator.destroy(server);
    try server.start(io, &first.instance, try platform.sdl.registerWake());
    var server_live = true;
    defer if (server_live) server.stop();

    // An empty lock record is `no_state`, so a claim of any identity replaces it.
    const stale = testIdentity(io, 7);
    var claimed: ?Claim = null;
    var claim_err: ?ClaimError = null;
    const thread = claimOnThread(io, paths, &stale, &claimed, &claim_err);
    var saw_quit = false;
    var guard: u32 = 0;
    while (!saw_quit) : (guard += 1) {
        _ = try platform.sdl.waitEvent();
        while (server.popRequest()) |request| {
            if (request.kind == .quit) saw_quit = true;
        }
        try testing.expect(guard < 1000);
    }
    server.stop();
    server_live = false;
    first.instance.release();
    instance_live = false;
    thread.join();
    try testing.expect(claim_err == null);
    const replaced = claimed.?;
    try testing.expect(replaced == .instance);
    var legacy_replaced = replaced.instance;
    legacy_replaced.release();
}

test "claim: stale instance ignoring QUIT falls back to handoff after the timeout" {
    try platform.sdl.initHeadless();
    defer platform.sdl.deinit();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try testPaths(io, tmp);
    const identity = testIdentity(io, 42);

    var first = try claim(io, paths, null, &identity);
    try testing.expect(first == .instance);
    defer first.instance.release();
    const server = try testing.allocator.create(Server);
    defer testing.allocator.destroy(server);
    try server.start(io, &first.instance, try platform.sdl.registerWake());
    defer server.stop();

    // The stale instance ignores QUIT (this test never releases the lock): after the replace
    // timeout (50 ms) with no SIGTERM, the claim falls back to a hand-off.
    const stale = testIdentity(io, 99);
    const result = try claimWithTimeouts(io, paths, .{ .path = "/y.md", .flags = .{ .focus = true } }, &stale, .{
        .hand_off_ms = 2000,
        .replace_ms = 50,
        .term_ms = 0,
        .signal = false,
    });
    try testing.expectEqual(Claim.handed_off, result);
    // The server received the QUIT (which it ignored) and then the fallback OPEN.
    var saw_quit = false;
    var saw_open = false;
    var guard: u32 = 0;
    while (!saw_quit or !saw_open) : (guard += 1) {
        _ = try platform.sdl.waitEvent();
        while (server.popRequest()) |request| switch (request.kind) {
            .quit => saw_quit = true,
            .open => {
                saw_open = true;
                try testing.expectEqualStrings("/y.md", request.path());
            },
            else => {},
        };
        try testing.expect(guard < 1000);
    }
}
