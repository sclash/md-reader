//! `zig build bench`: the live rows (ADR-043), against a real `mdr --daemon` over IPC.
//!
//! The daemon runs with SDL's offscreen video driver on the real GPU (no window appears), in a
//! private runtime dir (so a daemon the user runs is never touched), with `MDR_TRACE=1`: after each
//! frame that shows a new version it waits for the GPU and prints that version's `edit_trace`
//! line on stderr, which this tool reads. Both processes stamp CLOCK_MONOTONIC, so the client's
//! send times and the daemon's stage times compare directly.
//!
//! - **open in running instance → first frame**: OPEN of the README (each time after an OPEN of
//!   a tiny file, so nothing of it is laid out), from the daemon receiving the frame to the GPU
//!   finishing the first frame showing it. AGENTS.md budget, enforced (the user's choice: the
//!   instance's share, nvim's path). `mdr file.md` exec → done is reported, not enforced: that
//!   process's dynamic loading (≈ 11 ms, ADR-041) is a separate cost.
//! - **edit-to-photon**: a ≈ 200 KB document (the document repeated), one paragraph typed into at
//!   nvim's pace (one BUFFER every 16 ms, the plugin's throttle), cursor on it. An edit's latency
//!   runs from before the client sends its BUFFER to the GPU finishing the first frame showing a
//!   version that contains it (a coalesced edit counts at the version that folded it in), minus
//!   the vsync wait and the GPU time queued behind other clients' work (ADR-045: on a shared GPU,
//!   such as an iGPU under a terminal that redraws, most of the fence wait is theirs; the kernel's
//!   DRM statistics give our own share). p50 and p99 enforced; the latency with the queued time
//!   is printed beside it. A second row repeats the run typing inside an inline `$…$` expression
//!   at the top of its document (M7 7a: reparse + math relayout of the edited block).
const std = @import("std");
const app = @import("app");
const platform = @import("platform");
const limits = @import("limits");
const core = @import("core");

const ipc_frame = app.ipc_frame;
const Stamp = app.edit_trace.Stamp;
const socket = platform.ipc_socket;
const linux = std.os.linux;

/// AGENTS.md budgets.
const open_ms_max = 30.0;
const photon_p50_ms_max = 8.0;
const photon_p99_ms_max = 16.0;

const open_runs = 11;
const cli_runs = 5;
/// 4 s of typing at nvim's pace.
const edits = 250;
/// Inline math changes less often; 2 s at nvim's pace is enough for p50/p99.
const math_edits = 125;
const edit_interval_ns = 16 * std.time.ns_per_ms;
const edit_doc_bytes_min = 200_000;
/// How long a version may take to appear before the run is called failed.
const wait_ms_max = 5_000;

pub const Outcome = enum { ok, over_budget, failed };

/// `.offscreen`: SDL's offscreen driver on the real GPU, enforced. It has no event wake-up (SDL
/// polls every ≈ 1 ms), so each of the two wake-ups an edit needs costs ≈ 1 ms instead of ≈ 0.2:
/// the rows read ≈ 1.3 ms high. `.window` (`-Dbench-window`): a real window, which flashes.
pub const Mode = enum { offscreen, window };

pub const Inputs = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    mdr_path: []const u8,
    /// The document the open row opens; the edit row's document repeats it.
    document: []const u8,
};

pub fn run(inputs: Inputs, out: *std.Io.Writer, mode: Mode) !Outcome {
    const io = inputs.io;
    const arena = inputs.arena;
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.Io.Dir.cwd().realPathFile(io, ".", &cwd_buffer);
    var random: [4]u8 = undefined;
    io.random(&random);
    // ≤ 107 bytes for the socket path under it (sun_path).
    const dir = try std.fmt.allocPrint(arena, "{s}/.zig-cache/tmp/live-{x}", .{ cwd_buffer[0..cwd_len], std.mem.readInt(u32, &random, .little) });
    try std.Io.Dir.cwd().createDirPath(io, dir);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    const files: Files = try .write(io, arena, dir, inputs.document);
    var daemon: Daemon = try .spawn(inputs, dir, mode);
    defer daemon.stop(io);

    const client: Client = try .connect(io, arena, dir);
    defer socket.close(client.fd);
    try client.send(.{ .hello = .{ .version = app.ipc.protocol_version, .client = .nvim } });

    const big_at = paragraphEnd(files.big_text, files.big_text.len / 2) orelse return .failed;

    var over_budget = false;
    try out.print("live ({t}):\n", .{mode});
    if (try openRow(inputs, out, &daemon, client, files, dir)) |ok| {
        if (!ok) over_budget = true;
    } else return .failed;
    if (try editRow(inputs, out, &daemon, client, .{ .path = files.big, .text = files.big_text, .at = big_at, .edits = edits, .label = "one paragraph" })) |ok| {
        if (!ok) over_budget = true;
    } else return .failed;
    if (try editRow(inputs, out, &daemon, client, .{ .path = files.math, .text = files.math_text, .at = files.math_at, .edits = math_edits, .label = "one inline-math paragraph" })) |ok| {
        if (!ok) over_budget = true;
    } else return .failed;
    return if (over_budget) .over_budget else .ok;
}

const EditTarget = struct {
    path: []const u8,
    text: []const u8,
    /// Where the typed keys go (inside the math expression for the math row).
    at: usize,
    edits: u32,
    label: []const u8,
};

const Files = struct {
    tiny: []const u8,
    document: []const u8,
    big: []const u8,
    big_text: []const u8,
    /// A ≈ 200 KB document whose first paragraph holds inline math; the edit lands inside it.
    math: []const u8,
    math_text: []const u8,
    math_at: usize,

    fn write(io: std.Io, arena: std.mem.Allocator, dir: []const u8, document: []const u8) !Files {
        // The README repeated past 200 KB, cut at the first blank line after it.
        var big: std.ArrayList(u8) = .empty;
        while (big.items.len < edit_doc_bytes_min) {
            try big.appendSlice(arena, document);
            try big.appendSlice(arena, "\n\n");
        }
        const cut = std.mem.indexOfPos(u8, big.items, edit_doc_bytes_min, "\n\n") orelse big.items.len;
        const math_prefix = "# Math\n\nInline math $x^2 + \\frac{1}{2}$ stays fast.\n\n";
        var math: std.ArrayList(u8) = .empty;
        try math.appendSlice(arena, math_prefix);
        try math.appendSlice(arena, big.items[0 .. cut + 1]);
        const open = std.mem.indexOfScalar(u8, math_prefix, '$').?;
        const close = std.mem.indexOfPos(u8, math_prefix, open + 1, "$").?;
        const files: Files = .{
            .tiny = try std.fmt.allocPrint(arena, "{s}/tiny.md", .{dir}),
            .document = try std.fmt.allocPrint(arena, "{s}/document.md", .{dir}),
            .big = try std.fmt.allocPrint(arena, "{s}/big.md", .{dir}),
            .big_text = big.items[0 .. cut + 1],
            .math = try std.fmt.allocPrint(arena, "{s}/math.md", .{dir}),
            .math_text = math.items,
            .math_at = close,
        };
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = files.tiny, .data = "# Tiny\n\nNothing of the README.\n" });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = files.document, .data = document });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = files.big, .data = files.big_text });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = files.math, .data = files.math_text });
        return files;
    }
};

/// `mdr --daemon` and the `trace:` lines on its stderr.
const Daemon = struct {
    child: std.process.Child,
    stderr_fd: i32,
    buffer: [64 * 1024]u8 = undefined,
    filled: usize = 0,
    /// `MDR_BENCH_LIVE_DEBUG`: print every daemon line (stamps aside) while debugging a run.
    debug_lines: bool = false,

    fn spawn(inputs: Inputs, dir: []const u8, mode: Mode) !Daemon {
        var environ = try inputs.environ.clone(inputs.arena);
        try environ.put("XDG_RUNTIME_DIR", dir);
        switch (mode) {
            .offscreen => try environ.put("SDL_VIDEO_DRIVER", "offscreen"),
            // The runtime dir is the private one: a relative WAYLAND_DISPLAY would resolve there.
            .window => if (inputs.environ.get("WAYLAND_DISPLAY")) |display| if (!std.fs.path.isAbsolute(display)) {
                const runtime_dir = inputs.environ.get("XDG_RUNTIME_DIR") orelse return error.NoRuntimeDir;
                try environ.put("WAYLAND_DISPLAY", try std.fs.path.join(inputs.arena, &.{ runtime_dir, display }));
            },
        }
        try environ.put("MDR_TRACE", "1");
        const child = try std.process.spawn(inputs.io, .{
            .argv = &.{ inputs.mdr_path, "--daemon" },
            .environ_map = &environ,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .pipe,
        });
        return .{ .child = child, .stderr_fd = child.stderr.?.handle, .debug_lines = inputs.environ.get("MDR_BENCH_LIVE_DEBUG") != null };
    }

    fn stop(daemon: *Daemon, io: std.Io) void {
        // Close the read end before killing: a daemon that panicked while its stderr pipe was full
        // would otherwise sit in an unwritable pipe and the kill's wait would never return.
        if (daemon.child.stderr) |stderr| {
            stderr.close(io);
            daemon.child.stderr = null;
        }
        daemon.child.kill(io);
    }

    /// The next stamp the daemon prints, or null if none comes within `timeout_ms` (or it exits).
    /// Other lines (logs) are dropped, but warnings and errors are passed on.
    fn next(daemon: *Daemon, io: std.Io, timeout_ms: u32) !?Stamp {
        const deadline_ns = core.trace.nowNs(io) + @as(u64, timeout_ms) * std.time.ns_per_ms;
        while (true) {
            if (std.mem.indexOfScalar(u8, daemon.buffer[0..daemon.filled], '\n')) |end| {
                const line = daemon.buffer[0..end];
                const stamp = Stamp.parse(line);
                if (stamp == null and (daemon.debug_lines or std.mem.startsWith(u8, line, "warning") or std.mem.startsWith(u8, line, "error"))) {
                    std.debug.print("mdr: {s}\n", .{line});
                }
                std.mem.copyForwards(u8, daemon.buffer[0 .. daemon.filled - end - 1], daemon.buffer[end + 1 .. daemon.filled]);
                daemon.filled -= end + 1;
                if (stamp) |found| return found;
                continue;
            }
            if (daemon.filled == daemon.buffer.len) daemon.filled = 0; // A line longer than the buffer: not a stamp.
            const now_ns = core.trace.nowNs(io);
            if (now_ns >= deadline_ns) return null;
            const left_ms: u32 = @intCast(@max(1, (deadline_ns - now_ns) / std.time.ns_per_ms));
            if (!try socket.waitReadable(daemon.stderr_fd, left_ms)) return null;
            const result = linux.read(daemon.stderr_fd, daemon.buffer[daemon.filled..].ptr, daemon.buffer.len - daemon.filled);
            switch (linux.errno(result)) {
                .SUCCESS => if (result == 0) return null else {
                    daemon.filled += result;
                },
                .INTR => {},
                else => return error.ReadStderr,
            }
        }
    }

    /// The next stamp of `origin`, skipping others (a version shown in between).
    fn nextOf(daemon: *Daemon, io: std.Io, origin: app.edit_trace.Origin) !?Stamp {
        while (try daemon.next(io, wait_ms_max)) |stamp| {
            if (stamp.origin == origin) return stamp;
        }
        return null;
    }
};

const Client = struct {
    fd: i32,
    /// One maximum frame, encoded in place.
    frame_buffer: []u8,

    fn connect(io: std.Io, arena: std.mem.Allocator, dir: []const u8) !Client {
        const paths = try app.ipc.Paths.init(dir);
        // The daemon binds its socket once it has set up: retry until then.
        const deadline_ns = core.trace.nowNs(io) + @as(u64, wait_ms_max) * std.time.ns_per_ms;
        const fd = while (true) {
            if (socket.connect(paths.socketPath())) |fd| break fd else |_| {}
            if (core.trace.nowNs(io) > deadline_ns) return error.DaemonNotListening;
            try io.sleep(.fromMilliseconds(5), .awake);
        };
        return .{ .fd = fd, .frame_buffer = try arena.alloc(u8, limits.ipc_frame_bytes_max) };
    }

    fn send(client: Client, frame: ipc_frame.Frame) !void {
        try socket.send(client.fd, try ipc_frame.encode(client.frame_buffer, frame));
    }

    fn open(client: Client, path: []const u8) !void {
        try client.send(.{ .open = .{ .flags = .{}, .path = path } });
    }
};

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

/// Null: a run failed (said why). Else whether it is within budget.
fn openRow(inputs: Inputs, out: *std.Io.Writer, daemon: *Daemon, client: Client, files: Files, dir: []const u8) !?bool {
    const io = inputs.io;
    var instance_ns: [open_runs]u64 = undefined;
    var client_ns: [open_runs]u64 = undefined;
    for (&instance_ns, &client_ns) |*instance, *total| {
        try client.open(files.tiny);
        _ = try daemon.nextOf(io, .open) orelse return failed("the tiny file's OPEN was never shown");
        const sent_ns = core.trace.nowNs(io);
        try client.open(files.document);
        const stamp = try daemon.nextOf(io, .open) orelse return failed("the README's OPEN was never shown");
        instance.* = stamp.photonNs();
        total.* = stamp.doneNs() - stamp.vsyncWaitNs() - sent_ns;
    }
    std.mem.sortUnstable(u64, &instance_ns, {}, std.sort.asc(u64));
    std.mem.sortUnstable(u64, &client_ns, {}, std.sort.asc(u64));
    const median_ms = ms(instance_ns[open_runs / 2]);
    const ok = median_ms <= open_ms_max;
    try out.print("open in running instance → first frame ({d} runs, README): median {d:.1} ms, min {d:.1}, max {d:.1} (client send → done: {d:.1}); budget {d} ms {s}\n", .{
        open_runs, median_ms, ms(instance_ns[0]), ms(instance_ns[open_runs - 1]), ms(client_ns[open_runs / 2]), open_ms_max, if (ok) "ok" else "OVER",
    });

    // The same through `mdr file.md`: exec and loading its libraries count (reported only).
    var environ = try inputs.environ.clone(inputs.arena);
    try environ.put("XDG_RUNTIME_DIR", dir);
    var cli_ns: [cli_runs]u64 = undefined;
    for (&cli_ns) |*total| {
        try client.open(files.tiny);
        _ = try daemon.nextOf(io, .open) orelse return failed("the tiny file's OPEN was never shown");
        const spawned_ns = core.trace.nowNs(io);
        const result = try std.process.run(inputs.arena, io, .{ .argv = &.{ inputs.mdr_path, files.document }, .environ_map = &environ });
        if (!result.term.success()) return failed("`mdr file.md` failed to hand the file off");
        const stamp = try daemon.nextOf(io, .open) orelse return failed("the hand-off's OPEN was never shown");
        total.* = stamp.doneNs() - stamp.vsyncWaitNs() - spawned_ns;
    }
    std.mem.sortUnstable(u64, &cli_ns, {}, std.sort.asc(u64));
    try out.print("open via `mdr file.md` exec → first frame ({d} runs): median {d:.1} ms, min {d:.1}, max {d:.1}; no budget (process start, ADR-041)\n", .{
        cli_runs, ms(cli_ns[cli_runs / 2]), ms(cli_ns[0]), ms(cli_ns[cli_runs - 1]),
    });
    try out.flush();
    return ok;
}

fn editRow(inputs: Inputs, out: *std.Io.Writer, daemon: *Daemon, client: Client, target: EditTarget) !?bool {
    const io = inputs.io;
    const arena = inputs.arena;
    const text = target.text;
    const at = target.at;
    try client.open(target.path);
    _ = try daemon.nextOf(io, .open) orelse return failed("the 200 KB document's OPEN was never shown");

    // With nvim's cursor on the edited paragraph.
    const line: u32 = @intCast(std.mem.count(u8, text[0..at], "\n") + 1);
    try client.send(.{ .cursor = .{ .path = target.path, .line = line, .column = 0 } });
    const typed = try arena.alloc(u8, text.len + target.edits);
    @memcpy(typed[0..at], text[0..at]);

    const edits_max = edits;
    std.debug.assert(target.edits <= edits_max);
    var sent_ns: [edits_max + 1]u64 = undefined;
    var latency_ns: [edits_max + 1]u64 = undefined;
    var own_ns: [edits_max + 1]u64 = undefined;
    var stamps: std.ArrayList(Stamp) = .empty;
    var resolved: u32 = 0; // Ticks ≤ this have a latency.
    const start_ns = core.trace.nowNs(io);
    for (1..target.edits + 1) |tick| {
        // nvim's pace: wait for this edit's turn, reading stamps meanwhile.
        const due_ns = start_ns + (tick - 1) * edit_interval_ns;
        while (true) {
            const now_ns = core.trace.nowNs(io);
            if (now_ns >= due_ns) break;
            const stamp = try daemon.next(io, @intCast(@max(1, (due_ns - now_ns) / std.time.ns_per_ms))) orelse continue;
            try note(arena, &stamps, stamp, sent_ns[0 .. target.edits + 1], latency_ns[0 .. target.edits + 1], own_ns[0 .. target.edits + 1], &resolved);
        }
        @memset(typed[at .. at + tick], 'x');
        @memcpy(typed[at + tick .. text.len + tick], text[at..]);
        sent_ns[tick] = core.trace.nowNs(io);
        try client.send(.{ .buffer = .{ .path = target.path, .changedtick = @intCast(tick), .text = typed[0 .. text.len + tick] } });
    }
    while (resolved < target.edits) {
        const stamp = try daemon.next(io, wait_ms_max) orelse return failed("the last edits were never shown");
        try note(arena, &stamps, stamp, sent_ns[0 .. target.edits + 1], latency_ns[0 .. target.edits + 1], own_ns[0 .. target.edits + 1], &resolved);
    }

    // Enforced: without the GPU time queued behind other clients (ADR-045); the raw latency,
    // which includes it, is printed beside it and not bounded.
    const own = percentiles(own_ns[1 .. target.edits + 1]);
    const raw = percentiles(latency_ns[1 .. target.edits + 1]);
    const within = own.p50_ms <= photon_p50_ms_max and own.p99_ms <= photon_p99_ms_max;
    try out.print("edit-to-photon, {d} KB doc, {s} typed at 16 ms ({d} edits, {d} versions shown): p50 {d:.2} ms, p99 {d:.2}, max {d:.2}; budget p50 {d} / p99 {d} ms {s}\n", .{
        text.len / 1000, target.label, target.edits, stamps.items.len, own.p50_ms, own.p99_ms, own.max_ms, photon_p50_ms_max, photon_p99_ms_max, if (within) "ok" else "OVER",
    });
    const gpu = gpuShare(stamps.items);
    if (gpu.known == 0) {
        try out.print("  the GPU driver reports no engine time (DRM fdinfo): GPU time queued behind other clients is counted in\n", .{});
    } else {
        try out.print("  with the GPU time queued behind other clients (not enforced): p50 {d:.2} ms, p99 {d:.2}, max {d:.2}; {d:.0} % of the fence waits were queued\n", .{
            raw.p50_ms, raw.p99_ms, raw.max_ms, gpu.queued_percent,
        });
    }
    try printStages(arena, out, stamps.items);
    try out.flush();
    return within;
}

/// A version shown: every edit it contains that had no latency yet gets one (coalesced edits
/// count at the first version that folded them in).
/// `own_ns`: the same, less the GPU time queued behind other clients (`Stamp.gpuQueuedNs`).
fn note(arena: std.mem.Allocator, stamps: *std.ArrayList(Stamp), stamp: Stamp, sent_ns: []const u64, latency_ns: []u64, own_ns: []u64, resolved: *u32) !void {
    if (stamp.origin != .buffer) return;
    std.debug.assert(stamp.tick < sent_ns.len);
    try stamps.append(arena, stamp);
    const done_ns = stamp.doneNs() - stamp.vsyncWaitNs();
    while (resolved.* < stamp.tick) {
        resolved.* += 1;
        latency_ns[resolved.*] = done_ns - sent_ns[resolved.*];
        own_ns[resolved.*] = latency_ns[resolved.*] - stamp.gpuQueuedNs();
    }
}

const Percentiles = struct { p50_ms: f64, p99_ms: f64, max_ms: f64 };

/// Sorts `latency_ns` in place.
fn percentiles(latency_ns: []u64) Percentiles {
    std.debug.assert(latency_ns.len > 0);
    std.mem.sortUnstable(u64, latency_ns, {}, std.sort.asc(u64));
    return .{
        .p50_ms = ms(latency_ns[latency_ns.len / 2]),
        .p99_ms = ms(latency_ns[(latency_ns.len * 99) / 100]),
        .max_ms = ms(latency_ns[latency_ns.len - 1]),
    };
}

/// How many shown versions had their GPU engine time measured, and the share of all their fence
/// waits spent queued behind other clients.
fn gpuShare(stamps: []const Stamp) struct { known: usize, queued_percent: f64 } {
    var known: usize = 0;
    var queued_ns: u64 = 0;
    var fence_ns: u64 = 0;
    for (stamps) |stamp| {
        if (stamp.gpu_busy_ns == 0) continue;
        known += 1;
        queued_ns += stamp.gpuQueuedNs();
        fence_ns += stamp.gpu_done_ns -| stamp.submitted_ns;
    }
    const percent = 100 * @as(f64, @floatFromInt(queued_ns)) / @as(f64, @floatFromInt(@max(fence_ns, 1)));
    return .{ .known = known, .queued_percent = percent };
}

/// The median of each stage over the versions shown.
fn printStages(arena: std.mem.Allocator, out: *std.Io.Writer, stamps: []const Stamp) !void {
    const Stage = struct { name: []const u8, from: []const u8, to: []const u8 };
    const stages = [_]Stage{
        .{ .name = "wait for worker", .from = "received", .to = "started" },
        .{ .name = "copy text", .from = "started", .to = "taken" },
        .{ .name = "parse", .from = "taken", .to = "parsed" },
        .{ .name = "wake UI", .from = "parsed", .to = "popped" },
        .{ .name = "layout (memo) + swap", .from = "popped", .to = "swapped" },
        .{ .name = "to frame", .from = "swapped", .to = "built" },
        .{ .name = "record", .from = "acquired", .to = "submitted" },
        .{ .name = "GPU", .from = "submitted", .to = "gpu_done" },
    };
    const durations = try arena.alloc(u64, stamps.len);
    var p99: [stages.len]f64 = undefined;
    try out.print("  stages (median of {d}):", .{stamps.len});
    inline for (stages, 0..) |stage, i| {
        for (stamps, durations) |stamp, *duration| duration.* = field(stamp, stage.to) -| field(stamp, stage.from);
        std.mem.sortUnstable(u64, durations, {}, std.sort.asc(u64));
        try out.print(" {s} {d:.2}", .{ stage.name, ms(durations[durations.len / 2]) });
        p99[i] = ms(durations[(durations.len * 99) / 100]);
    }
    var windows: usize = 0;
    for (stamps) |stamp| windows += @intFromBool(stamp.parse_kind == .window);
    try out.print(" ms; {d} of {d} versions spliced from a parsed window (ADR-044)\n", .{ windows, stamps.len });
    try out.print("  stages (p99 each):", .{});
    inline for (stages, p99) |stage, value| try out.print(" {s} {d:.2}", .{ stage.name, value });
    try out.print(" ms\n", .{});
}

fn field(stamp: Stamp, comptime name: []const u8) u64 {
    return @field(stamp, name ++ "_ns");
}

/// The end of the first paragraph (a block starting with a letter) after `from`.
fn paragraphEnd(text: []const u8, from: usize) ?usize {
    var at = from;
    while (std.mem.indexOfPos(u8, text, at, "\n\n")) |gap| {
        const start = gap + 2;
        if (start < text.len and std.ascii.isAlphabetic(text[start])) {
            return std.mem.indexOfPos(u8, text, start, "\n\n") orelse return null;
        }
        at = start;
    }
    return null;
}

fn failed(why: []const u8) ?bool {
    std.debug.print("bench (live): {s}\n", .{why});
    return null;
}

test paragraphEnd {
    // Skips the code block and the list: the paragraph starts at 22 and ends at 32.
    try std.testing.expectEqual(@as(?usize, 32), paragraphEnd("```\ncode\n```\n\n- item\n\nWord here.\n\n", 0));
    try std.testing.expectEqual(@as(?usize, null), paragraphEnd("# only a heading\n", 0));
}

test "a version shown resolves every edit it folded in, at its own time" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var stamps: std.ArrayList(Stamp) = .empty;
    const sent_ns = [_]u64{ 0, 100, 200, 300, 400 };
    var latency_ns: [5]u64 = @splat(0);
    var own_ns: [5]u64 = @splat(0);
    var resolved: u32 = 0;
    // Edit 1 shown alone; edits 2 and 3 folded into one version (tick 3), done at 1 000 with 50 of vsync wait.
    const shown_1: Stamp = .{ .origin = .buffer, .tick = 1, .received_ns = 110, .built_ns = 400, .acquired_ns = 400, .submitted_ns = 500 };
    const shown_3: Stamp = .{ .origin = .buffer, .tick = 3, .received_ns = 310, .built_ns = 900, .acquired_ns = 950, .submitted_ns = 1_000 };
    const open: Stamp = .{ .origin = .open, .received_ns = 0, .submitted_ns = 1 };
    for ([_]Stamp{ shown_1, open, shown_3 }) |stamp| try note(arena_state.allocator(), &stamps, stamp, &sent_ns, &latency_ns, &own_ns, &resolved);
    try std.testing.expectEqual(@as(u32, 3), resolved);
    try std.testing.expectEqualSlices(u64, &.{ 400, 750, 650 }, latency_ns[1..4]);
    try std.testing.expectEqualSlices(u64, &.{ 400, 750, 650 }, own_ns[1..4]); // No GPU wait: nothing queued.
    // Edit 4 shown by a frame whose fence wait was 500, 100 of it on our own GPU work.
    const shown_4: Stamp = .{ .origin = .buffer, .tick = 4, .received_ns = 410, .built_ns = 1_100, .acquired_ns = 1_100, .submitted_ns = 1_200, .gpu_done_ns = 1_700, .gpu_busy_ns = 100 };
    try note(arena_state.allocator(), &stamps, shown_4, &sent_ns, &latency_ns, &own_ns, &resolved);
    try std.testing.expectEqual(@as(u64, 1_300), latency_ns[4]);
    try std.testing.expectEqual(@as(u64, 900), own_ns[4]);
    const share = gpuShare(stamps.items);
    try std.testing.expectEqual(@as(usize, 1), share.known);
    try std.testing.expectEqual(@as(f64, 80), share.queued_percent);
}
