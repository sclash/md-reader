//! `zig build nvim-test`: the Neovim plugin (editors/nvim) against the real IPC server, end to
//! end. Dev-only, never shipped; needs `nvim` on PATH (the dev shell has it, ADR-042).
//!
//! The tool claims the single instance in a private runtime dir, serves with `ipc.Server`, and
//! runs `nvim --headless --clean -l tools/nvim_plugin_test.lua doc.md` with `XDG_RUNTIME_DIR`
//! pointing there. The script edits, moves the cursor, writes and unloads the buffer; the tool
//! then checks every request that arrived: the order, the paths, the cursor line, and that each
//! streamed text hashes like the expected text, the last one like the file `:w` wrote (so mdr
//! skips the file event a write causes). nvim's stderr must stay free of "mdr:" notices.
const std = @import("std");
const app = @import("app");
const platform = @import("platform");

const ipc = app.ipc;
const incoming = app.incoming;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    try platform.sdl.initHeadless();
    defer platform.sdl.deinit();

    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.Io.Dir.cwd().realPathFile(io, ".", &cwd_buffer);
    var random: [4]u8 = undefined;
    io.random(&random);
    const dir_path = try std.fmt.allocPrint(arena, "{s}/.zig-cache/tmp/nvim-{x}", .{ cwd_buffer[0..cwd_len], std.mem.readInt(u32, &random, .little) });
    try std.Io.Dir.cwd().createDirPath(io, dir_path);
    defer std.Io.Dir.cwd().deleteTree(io, dir_path) catch {};
    const doc_path = try std.fmt.allocPrint(arena, "{s}/doc.md", .{dir_path});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = doc_path, .data = "# Title\n\nfirst\n" });
    const doc2_path = try std.fmt.allocPrint(arena, "{s}/doc2.md", .{dir_path});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = doc2_path, .data = "# Two\n\nsecond\n" });

    const paths = try ipc.Paths.init(dir_path);
    const identity = ipc.Identity.init(io, "nvim-test", "", .{});
    var claimed = try ipc.claim(io, paths, null, &identity);
    if (claimed != .instance) fail("another process holds {s}", .{paths.lockPath()});
    defer claimed.instance.release();
    const server = try arena.create(ipc.Server);
    try server.start(io, &claimed.instance, try platform.sdl.registerWake());
    defer server.stop();

    var environ = try init.environ_map.clone(arena);
    try environ.put("XDG_RUNTIME_DIR", dir_path);
    const run = try std.process.run(arena, io, .{
        .argv = &.{ "nvim", "--headless", "--clean", "-l", "tools/nvim_plugin_test.lua", doc_path, doc2_path },
        .environ_map = &environ,
    });
    if (!run.term.success()) fail("nvim failed: {any}\n{s}", .{ run.term, run.stderr });
    if (std.mem.indexOf(u8, run.stderr, "mdr:") != null) fail("the plugin complained:\n{s}", .{run.stderr});
    // nvim closed its connection on exit; give the server a moment to see it.
    io.sleep(.fromMilliseconds(100), .awake) catch {};

    const written = try std.Io.Dir.cwd().readFileAlloc(io, doc_path, arena, .limited(1 << 20));
    const text_a = "# Title\n\nfirst\nadded A\n";
    const text_doc2 = "# Two\n\nsecond\nchanged\n";
    const Expected = struct { kind: ipc.Request.Kind, path: []const u8, line: u32 = 0, hash: ?u64 = null };
    const expected = [_]Expected{
        .{ .kind = .quit, .path = "" }, // `:MdrQuit` with no pipe yet: no spawn.
        .{ .kind = .open, .path = doc_path },
        .{ .kind = .cursor, .path = doc_path, .line = 1 },
        .{ .kind = .buffer, .path = doc_path, .hash = incoming.hash(text_a) }, // the first change, sent at once
        .{ .kind = .buffer, .path = doc_path, .hash = incoming.hash(written) }, // the second, on the trailing edge
        .{ .kind = .cursor, .path = doc_path, .line = 4 },
        .{ .kind = .buffer, .path = doc_path, .hash = incoming.hash(written) }, // `:w`'s, equal to the file
        .{ .kind = .bdelete, .path = doc_path }, // `:MdrClose` deletes the buffer like `:bd`.
        .{ .kind = .open, .path = doc2_path },
        .{ .kind = .cursor, .path = doc2_path, .line = 1 },
        .{ .kind = .buffer, .path = doc2_path, .hash = incoming.hash(text_doc2) },
        .{ .kind = .close, .path = doc2_path }, // implicit BufUnload still reverts to disk.
        .{ .kind = .quit, .path = "" }, // `:MdrQuit` on the connected pipe.
    };
    var requests: [32]ipc.Request = undefined;
    var received: usize = 0;
    while (server.popRequest()) |request| : (received += 1) {
        if (received == requests.len) fail("more than {d} requests", .{requests.len});
        requests[received] = request;
        std.debug.print("{t} line {d} hash {x}\n", .{ request.kind, request.line, if (request.kind == .buffer) request.ticket.hash else 0 });
    }
    if (received != expected.len) fail("{d} requests, expected {d}", .{ received, expected.len });
    var count: usize = 0;
    for (requests[0..received]) |*request| {
        defer count += 1;
        const want = expected[count];
        if (request.kind != want.kind) fail("request {d}: {t}, expected {t}", .{ count, request.kind, want.kind });
        if (!std.mem.eql(u8, request.path(), want.path)) fail("request {d}: path {s}, expected {s}", .{ count, request.path(), want.path });
        if (want.kind == .cursor and request.line != want.line) fail("request {d}: line {d}, expected {d}", .{ count, request.line, want.line });
        if (want.hash) |hash| if (request.ticket.hash != hash) fail("request {d}: the text differs from the expected one", .{count});
    }
    // The Lua script asserts no spawn log exists after the first `:MdrQuit` (before any
    // connection); after the Markdown flow the daemon check must have run with `--daemon`.
    var spawn_log_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const spawn_log_path = try std.fmt.bufPrint(&spawn_log_buffer, "{s}/spawned.log", .{dir_path});
    const spawn_log = std.Io.Dir.cwd().readFileAlloc(io, spawn_log_path, arena, .limited(1 << 20)) catch {
        fail("the plugin never spawned the daemon check (no spawned.log)", .{});
    };
    if (std.mem.indexOf(u8, spawn_log, "--daemon") == null) {
        fail("the plugin's daemon check did not pass --daemon: {s}", .{spawn_log});
    }
    if (!std.mem.eql(u8, written, "# Title\n\nfirst\nadded A\nadded B\n")) fail("nvim wrote {s}", .{written});
    std.debug.print("nvim-test: {d} requests as expected; the streamed text matches the written file\n", .{count});

    // Reconnect/no-spawn scenarios: nvim hosts its own fake IPC server (tools/nvim_plugin_test.lua
    // `--reconnect`), since the Zig server is synchronous here.
    const reconnect_dir = try std.fmt.allocPrint(arena, "{s}/reconnect", .{dir_path});
    try std.Io.Dir.cwd().createDirPath(io, reconnect_dir);
    const reconnect_doc = try std.fmt.allocPrint(arena, "{s}/doc.md", .{reconnect_dir});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = reconnect_doc, .data = "# Reconnect\n\nfirst\n" });
    var reconnect_environ = try init.environ_map.clone(arena);
    try reconnect_environ.put("XDG_RUNTIME_DIR", reconnect_dir);
    const reconnect_run = try std.process.run(arena, io, .{
        .argv = &.{ "nvim", "--headless", "--clean", "-l", "tools/nvim_plugin_test.lua", "--reconnect", reconnect_doc },
        .environ_map = &reconnect_environ,
    });
    if (!reconnect_run.term.success()) fail("nvim reconnect test failed: {any}\n{s}", .{ reconnect_run.term, reconnect_run.stderr });
    if (std.mem.indexOf(u8, reconnect_run.stderr, "mdr:") != null) fail("the reconnect test complained:\n{s}", .{reconnect_run.stderr});
    std.debug.print("nvim-test: reconnect checks passed (resend without duplicate spawn, quiet user-close, VimLeavePre)\n", .{});
}

fn fail(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print("nvim-test: " ++ format ++ "\n", args);
    std.process.exit(1);
}
