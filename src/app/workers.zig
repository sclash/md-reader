//! The worker threads (DESIGN §2): a fixed set, started once, that run parse jobs off the UI
//! thread. UI → workers: one shared MPMC job ring plus a futex word (`posted`) the idle workers
//! sleep on. Workers → UI: one MPSC result ring plus an SDL wake event (`sdl.Waker`).
//!
//! Which job runs when is the scheduler's business (`scheduler.zig`); a worker only executes.
//! A job owns its target generation from `submit` until the UI pops its result.
//!
//! Estimate (README, 59 KB): a job is read ≈ 20 µs + parse → IR 1.50 ms (bench) + layout arrays
//! reserved ≈ 10 µs; the hand-offs (ring push/pop, futex wake, SDL push) are ≈ 10–50 µs in all,
//! noise beside the parse. Parses run one at a time (ADR-037's process-wide cmark mutex).
const std = @import("std");
const limits = @import("limits");
const core = @import("core");
const platform = @import("platform");
const document_view = @import("document_view.zig");
const scheduler = @import("scheduler.zig");
const incoming_mod = @import("incoming.zig");
const edit_trace = @import("edit_trace.zig");

const Generation = document_view.Generation;
const assert = std.debug.assert;
const log = std.log.scoped(.workers);

pub const Job = struct {
    doc: scheduler.DocId,
    epoch: scheduler.Epoch,
    /// The back generation to fill. The job owns it until its result is popped.
    target: *Generation,
    /// The shown generation, whose IR the new one is spliced from when safe (ADR-044), or null.
    /// Only read: the UI thread doesn't change a shown IR, and swaps only when this job's result
    /// is popped (≤ 1 job per document).
    previous: ?*const Generation = null,
    source: Source,
    /// What caused this version and when (ADR-043); the worker adds its own stages.
    stamp: edit_trace.Stamp,
};

/// Where a job's text comes from (DESIGN §8 "Source of truth").
pub const Source = union(enum) {
    file: struct {
        /// Must outlive the job (the app's copy of the document path).
        path: []const u8,
        /// While an nvim client streams the document, the hash of its last buffer: a file with
        /// the same text (the buffer just written) isn't parsed again.
        unchanged_hash: ?u64 = null,
    },
    /// The newest text of an IPC buffer slot (`incoming.zig`), copied when the job starts.
    buffer: struct {
        incoming: *incoming_mod.Incoming,
        slot: incoming_mod.SlotId,
        serial: u32,
    },
};

pub const Result = struct {
    doc: scheduler.DocId,
    epoch: scheduler.Epoch,
    /// Null: `target` is filled, unless `skipped` says why not. Otherwise it is empty, and the last
    /// good IR stays on screen.
    err: ?Generation.LoadError,
    skipped: ?Skip = null,
    /// The hash of the text taken (buffer jobs; the file's when `unchanged_hash` was given).
    hash: u64 = 0,
    /// The job's stamp with `started_ns`, `taken_ns` and `parsed_ns` filled in.
    stamp: edit_trace.Stamp,

    pub const Skip = enum {
        /// The file holds the text of the buffer last streamed: nothing to show.
        same_as_buffer,
        /// The buffer slot was released (CLOSE, or its client went away) before the job took it.
        buffer_released,
    };
};

pub const Workers = struct {
    io: std.Io,
    waker: platform.sdl.Waker,
    jobs: core.ring.MpmcRing(Job, limits.job_ring_capacity),
    results: core.ring.MpscRing(Result, limits.result_ring_capacity),
    /// Futex word: bumped on every submit (and on stop). An idle worker sleeps while it is
    /// unchanged since before its last look at the job ring, so no wake can be lost.
    posted: std.atomic.Value(u32) align(std.atomic.cache_line),
    stopping: std.atomic.Value(bool),
    /// One per worker: cmark's tree for the parse that worker runs.
    parse_arenas: [limits.workers_max]core.BoundedArena,
    threads: [limits.workers_max]std.Thread,
    count: u32,

    pub const StartError = core.BoundedArena.InitError || std.Thread.SpawnError;

    /// Starts min(`limits.workers_max`, cores − 1) workers, at least 1, in place (the threads
    /// point at `workers`: it must not move). cmark's extensions must be registered already.
    pub fn start(workers: *Workers, io: std.Io, waker: platform.sdl.Waker) StartError!void {
        const cores = std.Thread.getCpuCount() catch 2;
        const count: u32 = @intCast(std.math.clamp(cores -| 1, 1, limits.workers_max));
        workers.* = .{
            .io = io,
            .waker = waker,
            .jobs = undefined,
            .results = undefined,
            .posted = .init(0),
            .stopping = .init(false),
            .parse_arenas = undefined,
            .threads = undefined,
            .count = 0,
        };
        workers.jobs.init();
        workers.results.init();
        errdefer workers.stop();
        while (workers.count < count) {
            const index = workers.count;
            workers.parse_arenas[index] = try .init(limits.parse_arena_bytes);
            workers.threads[index] = std.Thread.spawn(.{}, loop, .{ workers, index }) catch |err| {
                workers.parse_arenas[index].deinit();
                return err;
            };
            workers.count += 1;
        }
        assert(workers.count >= 1 and workers.count <= limits.workers_max);
    }

    /// Stops and joins every worker; a job in flight finishes first (a parse is milliseconds).
    /// Results not popped yet are dropped with the rings.
    pub fn stop(workers: *Workers) void {
        workers.stopping.store(true, .release);
        _ = workers.posted.fetchAdd(1, .release);
        workers.io.futexWake(u32, &workers.posted.raw, std.math.maxInt(u32));
        for (workers.threads[0..workers.count], workers.parse_arenas[0..workers.count]) |thread, *arena| {
            thread.join();
            arena.deinit();
        }
        workers.count = 0;
    }

    /// UI thread. The scheduler allows ≤ 1 job per document, so the ring has room (`limits.zig`).
    pub fn submit(workers: *Workers, job: Job) void {
        assert(workers.count > 0);
        assert(job.epoch > 0);
        const pushed = workers.jobs.push(job);
        assert(pushed);
        _ = workers.posted.fetchAdd(1, .release); // After the push: a worker that sees it sees the job.
        workers.io.futexWake(u32, &workers.posted.raw, 1);
    }

    /// UI thread: the next finished job, or null.
    pub fn popResult(workers: *Workers) ?Result {
        return workers.results.pop();
    }

    fn loop(workers: *Workers, index: u32) void {
        const parse_arena = &workers.parse_arenas[index];
        while (true) {
            // Read the word before looking at the ring: a submit after the look changes it, and
            // the futex wait below then returns at once instead of sleeping through the job.
            const seen = workers.posted.load(.acquire);
            while (workers.jobs.pop()) |job| workers.run(job, parse_arena);
            if (workers.stopping.load(.acquire)) return;
            workers.io.futexWaitUncancelable(u32, &workers.posted.raw, seen);
        }
    }

    fn run(workers: *Workers, job: Job, parse_arena: *core.BoundedArena) void {
        var result: Result = .{ .doc = job.doc, .epoch = job.epoch, .err = null, .stamp = job.stamp };
        result.stamp.started_ns = core.trace.nowNs(workers.io);
        load(workers.io, job, parse_arena, &result) catch |err| {
            result.err = err;
        };
        assert((result.err == null and result.skipped == null) == job.target.filled);
        const pushed = workers.results.push(result); // ≤ 1 result per document: room (`limits.zig`).
        assert(pushed);
        workers.waker.wake();
    }
};

/// Reads or copies the job's text, then parses it unless it is known already.
fn load(io: std.Io, job: Job, parse_arena: *core.BoundedArena, result: *Result) Generation.LoadError!void {
    const target = job.target;
    switch (job.source) {
        .file => |file| {
            try target.readFile(io, file.path);
            if (file.unchanged_hash) |buffer_hash| {
                result.hash = incoming_mod.hash(target.source);
                if (result.hash == buffer_hash) {
                    target.discardSource();
                    result.skipped = .same_as_buffer;
                    return;
                }
            }
        },
        .buffer => |buffer| {
            const taken = buffer.incoming.take(buffer.slot, buffer.serial, target.sourceArena()) catch |err| switch (err) {
                error.Released => {
                    result.skipped = .buffer_released;
                    return;
                },
                error.ArenaCapacity => return error.ArenaCapacity,
            };
            target.setSource(taken.text);
            result.hash = taken.hash;
        },
    }
    result.stamp.taken_ns = core.trace.nowNs(io);
    result.stamp.parse_kind = try target.parse(io, parse_arena, job.previous);
    result.stamp.parsed_ns = core.trace.nowNs(io);
}

const testing = std.testing;

test "a job parses its file on a worker, and its result wakes the UI thread" {
    try platform.sdl.initHeadless();
    defer platform.sdl.deinit();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.md", .data = "# Title\n\none paragraph\n" });
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/doc.md", .{tmp.sub_path});

    const workers = try testing.allocator.create(Workers);
    defer testing.allocator.destroy(workers);
    var generations: [2]Generation = undefined;
    for (&generations) |*generation| try generation.init();
    defer for (&generations) |*generation| generation.deinit();
    @import("md").cmark.registerExtensions();
    try workers.start(io, try platform.sdl.registerWake());
    defer workers.stop();

    // The missing file's warning is expected: keep the test's output clean.
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    workers.submit(.{ .doc = 0, .epoch = 1, .target = &generations[0], .source = .{ .file = .{ .path = path } }, .stamp = .{ .origin = .file, .received_ns = 0 } });
    workers.submit(.{ .doc = 1, .epoch = 1, .target = &generations[1], .source = .{ .file = .{ .path = "no/such/file.md" } }, .stamp = .{ .origin = .file, .received_ns = 0 } });
    var results: [2]?Result = .{ null, null };
    var woken = false;
    while (results[0] == null or results[1] == null) {
        const event = try platform.sdl.waitEvent();
        woken = woken or event == .wake;
        while (workers.popResult()) |result| results[result.doc] = result;
    }
    try testing.expect(woken);
    try testing.expectEqual(@as(?Generation.LoadError, null), results[0].?.err);
    try testing.expect(generations[0].filled);
    try testing.expectEqual(@as(usize, 3), generations[0].doc.blocks.len); // document, heading, paragraph
    try testing.expectEqual(@as(?Generation.LoadError, error.DocumentOpen), results[1].?.err);
    try testing.expect(!generations[1].filled);
}

test "a buffer job parses its slot's newest text; a file equal to the buffer, or a released slot, is skipped" {
    try platform.sdl.initHeadless();
    defer platform.sdl.deinit();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "doc.md", .data = "# Saved\n" });
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/doc.md", .{tmp.sub_path});

    const workers = try testing.allocator.create(Workers);
    defer testing.allocator.destroy(workers);
    const incoming = try testing.allocator.create(incoming_mod.Incoming);
    defer testing.allocator.destroy(incoming);
    try incoming.init(io);
    defer incoming.deinit();
    var generation: Generation = undefined;
    try generation.init();
    defer generation.deinit();
    @import("md").cmark.registerExtensions();
    try workers.start(io, try platform.sdl.registerWake());
    defer workers.stop();

    const untraced: edit_trace.Stamp = .{ .origin = .file, .received_ns = 0 };
    const Run = struct {
        fn once(w: *Workers, job: Job) !Result {
            w.submit(job);
            while (true) {
                _ = try platform.sdl.waitEvent();
                if (w.popResult()) |result| return result;
            }
        }
    };
    _ = try incoming.put(0, "/doc.md", "# Typed\n\nunsaved");
    const ticket = try incoming.put(0, "/doc.md", "# Typed\n\nunsaved text");
    const typed = try Run.once(workers, .{ .doc = 0, .epoch = 1, .target = &generation, .source = .{ .buffer = .{ .incoming = incoming, .slot = ticket.slot, .serial = ticket.serial } }, .stamp = untraced });
    try testing.expectEqual(@as(?Result.Skip, null), typed.skipped);
    try testing.expectEqual(ticket.hash, typed.hash);
    try testing.expectEqualStrings("# Typed\n\nunsaved text", generation.source);
    try testing.expect(generation.filled);

    // `:w` wrote the buffer: the file's text hashes like it, and isn't parsed again.
    const saved = incoming_mod.hash("# Saved\n");
    const same = try Run.once(workers, .{ .doc = 0, .epoch = 2, .target = &generation, .source = .{ .file = .{ .path = path, .unchanged_hash = saved } }, .stamp = untraced });
    try testing.expectEqual(@as(?Result.Skip, .same_as_buffer), same.skipped);
    try testing.expect(!generation.filled);
    // Another program wrote something else: parsed.
    const other = try Run.once(workers, .{ .doc = 0, .epoch = 3, .target = &generation, .source = .{ .file = .{ .path = path, .unchanged_hash = ticket.hash } }, .stamp = untraced });
    try testing.expectEqual(@as(?Result.Skip, null), other.skipped);
    try testing.expect(generation.filled);

    incoming.release(ticket.slot);
    const released = try Run.once(workers, .{ .doc = 0, .epoch = 4, .target = &generation, .source = .{ .buffer = .{ .incoming = incoming, .slot = ticket.slot, .serial = ticket.serial } }, .stamp = untraced });
    try testing.expectEqual(@as(?Result.Skip, .buffer_released), released.skipped);
    try testing.expectEqual(@as(?Generation.LoadError, null), released.err);
    try testing.expect(!generation.filled);
}
