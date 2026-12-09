//! The desktop's handler for links mdr doesn't show itself (DESIGN §9 "Links", M4 task 6b):
//! `xdg-open`, found on `PATH` once at startup and run with raw fork/execve from buffers built
//! here.
//!
//! Why not `std.process.spawn`: it allocates from the Io's arena and takes locks (Io/Threaded.zig),
//! and a frame's input handling allocates nothing. Why two forks: the handler may run in the
//! foreground until its window closes (zathura on Hyprland), so mdr must not be its parent (no
//! zombie, nothing to wait for); the middle child exits at once and is reaped here (microseconds),
//! and the grandchild is reparented to init. The grandchild detaches from mdr's session (`setsid`)
//! and closes mdr's descriptors, so it can't hold the IPC socket, the watcher or the lock file open.
//! Never a shell: `argv` is built here, and the URL or the absolute path is one argument, so none
//! starts with `-`.
//!
//! Fault model: a `PATH` without `xdg-open` is `error.NotFound` (the status line says so); a failed
//! fork is `error.SpawnFailed`; a failure after `execve` (the program was removed since startup) is
//! written to stderr and ends the grandchild, with no user-visible message.
const std = @import("std");

const linux = std.os.linux;
const assert = std.debug.assert;
const log = std.log.scoped(.xdg_open);

pub const Error = error{
    /// `PATH` had no `xdg-open` when mdr started.
    NotFound,
    /// `fork` failed (out of processes or memory).
    SpawnFailed,
};

/// The program's name on `PATH`, and where to look when `PATH` is unset (`execvp`'s default).
const program_name = "xdg-open";
const default_path = "/usr/bin:/bin";

/// One resolved handler, built at startup. Owns no memory: `path_buffer` is the program's
/// absolute path (a document's link handling runs in a frame, where nothing allocates).
pub const Spawner = struct {
    path_buffer: [std.fs.max_path_bytes]u8 = undefined,
    /// Bytes of `path_buffer` used; 0: no `xdg-open` on `PATH`.
    path_len: usize = 0,

    /// `PATH` is read once, here: finding the program costs a few stats, never a frame's time.
    pub fn init(io: std.Io) Spawner {
        var spawner: Spawner = .{};
        const path_env = if (std.c.getenv("PATH")) |path| std.mem.span(path) else null;
        const len = find(io, path_env, program_name, &spawner.path_buffer) orelse 0;
        if (len == 0) log.warn("no {s} on PATH: links to other programs are refused", .{program_name});
        spawner.path_buffer[len] = 0; // `spawn` hands it out as a sentinel slice.
        spawner.path_len = len;
        return spawner;
    }

    pub fn found(spawner: *const Spawner) bool {
        return spawner.path_len > 0;
    }

    /// Runs the handler on `argument` (a URL or an absolute path, NUL-terminated) and returns as
    /// soon as it started: the handler runs on, in its own session, reparented to init.
    pub fn spawn(spawner: *const Spawner, argument: [:0]const u8) Error!void {
        assert(argument.len > 0);
        if (!spawner.found()) return error.NotFound;
        const program: [:0]const u8 = spawner.path_buffer[0..spawner.path_len :0];
        assert(std.fs.path.isAbsolute(program)); // So no argument xdg-open reads as a flag.

        const argv: [2:null]?[*:0]const u8 = .{ program.ptr, argument.ptr };
        // libc's live environment, which ADR-016's `setenv` (the Vulkan driver choice) updated.
        const envp: [*:null]const ?[*:0]const u8 = @ptrCast(std.c.environ);

        const first = linux.fork();
        switch (linux.errno(first)) {
            .SUCCESS => {},
            else => |err| {
                log.warn("cannot fork for {s} ({t})", .{ program_name, err });
                return error.SpawnFailed;
            },
        }
        if (first == 0) child(program, &argv, envp);

        // The middle child exits at once; reap it here so it leaves no zombie (a few µs).
        const pid: linux.pid_t = @intCast(first);
        var status: i32 = 0;
        while (true) {
            const reaped = linux.waitpid(pid, &status, 0);
            switch (linux.errno(reaped)) {
                .SUCCESS => break,
                .INTR => continue,
                // No child: something else reaps (SIGCHLD is ignored), so no zombie either.
                .CHILD => break,
                else => |err| {
                    log.warn("cannot reap the middle {s} child ({t})", .{ program_name, err });
                    break;
                },
            }
        }
        if (linux.W.IFEXITED(@bitCast(status)) and linux.W.EXITSTATUS(@bitCast(status)) != 0) {
            log.warn("the middle {s} child could not fork the handler", .{program_name});
        }
    }
};

/// The second fork and the exec, in the first child. Only async-signal-safe calls from here on:
/// no allocator, no std lock, no logger.
fn child(program: [:0]const u8, argv: *const [2:null]?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) noreturn {
    const second = linux.fork();
    if (linux.errno(second) != .SUCCESS) linux.exit(1);
    if (second != 0) linux.exit(0); // The middle child: the parent reaps it now.
    _ = linux.setsid(); // Its own session: Ctrl-C in mdr's terminal doesn't reach the handler.
    // Close mdr's descriptors (the socket, the watcher, the lock file, the GPU): the handler must
    // not keep them open. `close_range` is Linux 5.9+; the loop covers an older kernel.
    if (linux.errno(linux.close_range(3, std.math.maxInt(i32), .{ .UNSHARE = false, .CLOEXEC = false })) != .SUCCESS) {
        var fd: i32 = 3;
        while (fd < 1024) : (fd += 1) _ = linux.close(fd);
    }
    _ = linux.execve(program.ptr, argv, envp);
    const message = "mdr: cannot run xdg-open\n";
    _ = linux.write(2, message.ptr, message.len);
    linux.exit(127);
}

/// `name` in the first `path_env` directory that holds a regular executable file, as an absolute
/// path written into `out` (a candidate is `dir/name`, an empty entry is the working directory).
/// Null: none. One stat per entry, once per process.
pub fn find(io: std.Io, path_env: ?[]const u8, name: []const u8, out: *[std.fs.max_path_bytes]u8) ?usize {
    assert(name.len > 0);
    var candidate_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var entries = std.mem.splitScalar(u8, path_env orelse default_path, ':');
    while (entries.next()) |entry| {
        const dir = if (entry.len == 0) "." else entry;
        const candidate = std.fmt.bufPrint(&candidate_buffer, "{s}/{s}", .{ dir, name }) catch continue;
        const stat = std.Io.Dir.cwd().statFile(io, candidate, .{}) catch continue;
        if (stat.kind != .file or stat.permissions.toMode() & 0o111 == 0) continue;
        const len = std.Io.Dir.cwd().realPathFile(io, candidate, out) catch continue;
        // Room for the NUL the caller writes (`spawn` hands the path out as a sentinel slice).
        return if (len < out.len) len else null;
    }
    return null;
}

const testing = std.testing;

test "find: PATH order, an empty entry is the working directory, a non-executable file is skipped" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    // A plain file named xdg-open isn't a program.
    try tmp.dir.writeFile(io, .{ .sub_path = "xdg-open", .data = "#!/bin/sh\n" });
    var out: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expectEqual(null, find(io, dir, "xdg-open", &out));

    // With an exec bit it is, and its absolute path comes back.
    const file = try tmp.dir.createFile(io, "xdg-open", .{});
    defer file.close(io);
    try file.setPermissions(io, .fromMode(0o755));
    const found_at = find(io, dir, "xdg-open", &out) orelse return error.TestUnexpectedResult;
    try testing.expect(std.fs.path.isAbsolute(out[0..found_at]));
    try testing.expect(std.mem.endsWith(u8, out[0..found_at], "/xdg-open"));

    // An empty PATH entry is the working directory (the test's is the repository root), which has
    // no xdg-open; a later entry still counts.
    try testing.expectEqual(null, find(io, "", "xdg-open", &out));
    var empty_first: [std.fs.max_path_bytes]u8 = undefined;
    const not_there = try std.fmt.bufPrint(&empty_first, ":{s}", .{dir});
    try testing.expectEqual(found_at, find(io, not_there, "xdg-open", &out).?);
    var later: [std.fs.max_path_bytes]u8 = undefined;
    const after = try std.fmt.bufPrint(&later, "/nonexistent:{s}", .{dir});
    try testing.expectEqual(found_at, find(io, after, "xdg-open", &out).?);
}

test "spawn: runs the program with one argument and the live environment, and leaves no zombie" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    // A script, not a compiled program: the test only checks that argv and the exec reach it.
    var marker_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const marker = try std.fmt.bufPrint(&marker_buffer, "{s}/marker", .{dir});
    var source: [std.fs.max_path_bytes]u8 = undefined;
    const text = try std.fmt.bufPrint(&source, "#!/bin/sh\nprintf %s \"$0\" > '{s}'\n", .{marker});
    try tmp.dir.writeFile(io, .{ .sub_path = "handler", .data = text });
    var script_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const script = try std.fmt.bufPrint(&script_buffer, "{s}/handler", .{dir});

    // `/bin/sh` as the program and the script as its one argument: the handler gets one argv
    // element, never a shell command line.
    var spawner: Spawner = .{ .path_buffer = undefined, .path_len = "/bin/sh".len };
    @memcpy(spawner.path_buffer[0.."/bin/sh".len], "/bin/sh");
    spawner.path_buffer[spawner.path_len] = 0;
    try testing.expect(spawner.found());
    var argument_buffer: [std.fs.max_path_bytes + 1]u8 = undefined;
    const argument = try std.fmt.bufPrintSentinel(&argument_buffer, "{s}", .{script}, 0);
    try spawner.spawn(argument);

    // The grandchild runs on its own: wait for its marker (bounded), then read the script back.
    var marker_bytes: [std.fs.max_path_bytes]u8 = undefined;
    var waited_ms: u32 = 0;
    while (waited_ms <= 2000) : (waited_ms += 5) {
        const bytes = tmp.dir.readFile(io, "marker", &marker_bytes) catch {
            try io.sleep(.fromMilliseconds(5), .awake);
            continue;
        };
        if (bytes.len > 0) {
            try testing.expectEqualStrings(script, bytes);
            return;
        }
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.TestUnexpectedResult;
}

test "spawn without a handler is NotFound, not a crash" {
    const spawner: Spawner = .{};
    try testing.expectEqual(false, spawner.found());
    try testing.expectError(error.NotFound, spawner.spawn("https://example.com"));
}
