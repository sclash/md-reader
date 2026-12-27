//! The worker threads (DESIGN §2): a fixed set, started once, that run parse jobs and glyph
//! raster jobs off the UI thread. UI → workers: two shared MPMC rings (parse jobs, raster jobs)
//! plus a futex word (`posted`) the idle workers sleep on. Workers → UI: two MPSC rings (parse
//! results, finished raster jobs) plus an SDL wake event (`sdl.Waker`).
//!
//! Raster jobs (M3 task 7b, the user's choices): every worker takes them, and a parse never waits
//! behind one: a worker looks at the parse ring before each glyph (a pop on an empty ring is a few
//! ns beside a ≈ 15 µs glyph), so a parse waits at most one glyph's raster. A raster job is a
//! `text.glyph_jobs.Batch` from a fixed pool of `limits.raster_batches`; its index travels on the
//! rings, which hold the whole pool. Each worker has its own FreeType (`Rasterizer`). Prefetch jobs
//! (M3 task 7b-2) have a ring of their own, taken last: parse, then a frame's misses, then
//! prefetch, so a frame's glyphs never wait behind a screen it may not show. A prefetch leaves
//! `limits.raster_batches_frame_reserve` jobs free for the frames.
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
const text = @import("text");
const glyph_jobs = text.glyph_jobs;
const image = @import("image");
const image_jobs = @import("image_jobs.zig");
const highlight = @import("highlight");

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
    /// Image decodes (M5 task 1c): lower priority than parses, one job per image. The app keeps
    /// at most `limits.image_jobs_max` on the ring, so a push never fails. Remote images skip this
    /// ring for `remote_jobs`: their network wait must never hold a parse or raster worker.
    image_jobs: core.ring.MpmcRing(image_jobs.Job, limits.image_jobs_max),
    image_done: core.ring.MpscRing(image_jobs.Result, limits.image_jobs_max),
    /// Remote fetches (M5 task 3): DESIGN §14's four fetch workers, on their own futex. They fetch
    /// and decode, then push on the same `image_done` ring.
    remote_jobs: core.ring.MpmcRing(image_jobs.Job, limits.image_jobs_max),
    remote_posted: std.atomic.Value(u32) align(std.atomic.cache_line),
    remote_threads: [limits.image_fetch_workers_max]std.Thread,
    remote_count: u32,
    /// Futex word: bumped on every submit (and on stop). An idle worker sleeps while it is
    /// unchanged since before its last look at the job ring, so no wake can be lost.
    posted: std.atomic.Value(u32) align(std.atomic.cache_line),
    stopping: std.atomic.Value(bool),
    /// The text epoch (DESIGN §9): bumped once per live font-stack swap. A worker that pops a job
    /// under a newer epoch than it rasterised under closes its FreeType faces before its next
    /// glyph, so nothing it opened keeps reading the old font bytes.
    text_epoch: std.atomic.Value(u32) align(std.atomic.cache_line),
    /// The epoch each worker last reset its faces for; `textResetDone` waits for all to catch up.
    text_epoch_seen: [limits.workers_max]std.atomic.Value(u32),
    /// One per worker: cmark's tree for the parse that worker runs.
    parse_arenas: [limits.workers_max]core.BoundedArena,
    /// One per worker: its tree-sitter state (M6 task 3), so no mutex serialises highlighting.
    /// Every highlighter shares the one span cache (a short mutex only around lookups/puts).
    highlighters: [limits.workers_max]highlight.Highlighter,
    /// One per worker: its FreeType for raster jobs.
    rasterizers: [limits.workers_max]glyph_jobs.Rasterizer,
    threads: [limits.workers_max]std.Thread,
    count: u32,
    raster_jobs: core.ring.MpmcRing(u8, limits.raster_batches),
    prefetch_jobs: core.ring.MpmcRing(u8, limits.raster_batches),
    raster_done: core.ring.MpscRing(u8, limits.raster_batches),
    /// The batches' memory (≈ 4 MiB reserved, committed on touch).
    batch_arena: core.BoundedArena,
    batches: []glyph_jobs.Batch,
    /// UI thread only: batches not on a ring or a worker.
    free: [limits.raster_batches]u8,
    free_len: u32,

    pub const StartError = core.BoundedArena.InitError || std.Thread.SpawnError || glyph_jobs.Rasterizer.InitError || highlight.Highlighter.InitError;

    /// The highlighting the workers get. `.{}` (no roots, no cache) is for tests and tools that
    /// only need the parse; the app passes the process's grammar roots and shared span cache.
    pub const Options = struct {
        grammars: highlight.grammar.Search = .{},
        cache: ?*highlight.Cache = null,
    };

    /// Starts min(`limits.workers_max`, cores − 1) parse/raster workers (at least 1) and
    /// `limits.image_fetch_workers_max` fetch workers, in place (the threads point at `workers`: it
    /// must not move). cmark's extensions must be registered already.
    pub fn start(workers: *Workers, io: std.Io, waker: platform.sdl.Waker, options: Options) StartError!void {
        const cores = std.Thread.getCpuCount() catch 2;
        const count: u32 = @intCast(std.math.clamp(cores -| 1, 1, limits.workers_max));
        workers.* = .{
            .io = io,
            .waker = waker,
            .jobs = undefined,
            .results = undefined,
            .image_jobs = undefined,
            .image_done = undefined,
            .remote_jobs = undefined,
            .remote_posted = .init(0),
            .remote_threads = undefined,
            .remote_count = 0,
            .posted = .init(0),
            .stopping = .init(false),
            .text_epoch = .init(0),
            .text_epoch_seen = undefined,
            .parse_arenas = undefined,
            .highlighters = undefined,
            .rasterizers = undefined,
            .threads = undefined,
            .count = 0,
            .raster_jobs = undefined,
            .prefetch_jobs = undefined,
            .raster_done = undefined,
            .batch_arena = try .init(limits.raster_batches * @sizeOf(glyph_jobs.Batch)),
            .batches = undefined,
            .free = undefined,
            .free_len = limits.raster_batches,
        };
        // Can't fail: the arena is exactly this size. (No errdefer: nothing fails before the
        // `errdefer workers.stop()` below, which frees it.)
        workers.batches = workers.batch_arena.allocSlice(glyph_jobs.Batch, limits.raster_batches) catch unreachable;
        for (&workers.free, 0..) |*free, index| free.* = @intCast(index);
        workers.jobs.init();
        workers.results.init();
        workers.image_jobs.init();
        workers.image_done.init();
        workers.remote_jobs.init();
        workers.raster_jobs.init();
        workers.prefetch_jobs.init();
        workers.raster_done.init();
        errdefer workers.stop();
        while (workers.count < count) {
            const index = workers.count;
            workers.parse_arenas[index] = try .init(limits.parse_arena_bytes);
            workers.text_epoch_seen[index] = .init(0);
            workers.highlighters[index] = highlight.Highlighter.init(io, options.grammars, options.cache) catch |err| {
                workers.parse_arenas[index].deinit();
                return err;
            };
            workers.rasterizers[index].init() catch |err| {
                workers.highlighters[index].deinit();
                workers.parse_arenas[index].deinit();
                return err;
            };
            workers.threads[index] = std.Thread.spawn(.{}, loop, .{ workers, index }) catch |err| {
                workers.rasterizers[index].deinit();
                workers.highlighters[index].deinit();
                workers.parse_arenas[index].deinit();
                return err;
            };
            workers.count += 1;
        }
        assert(workers.count >= 1 and workers.count <= limits.workers_max);
        // The fetch pool starts after the parse workers; `errdefer workers.stop()` joins whichever
        // ones were spawned if a later spawn fails.
        while (workers.remote_count < limits.image_fetch_workers_max) {
            const index = workers.remote_count;
            workers.remote_threads[index] = try std.Thread.spawn(.{}, fetchLoop, .{workers});
            workers.remote_count += 1;
        }
    }

    /// Stops and joins every worker; a job in flight finishes first (a parse is milliseconds, a
    /// remote fetch is bounded by `limits.image_fetch_timeout_ns`). Results not popped yet are
    /// dropped with the rings.
    pub fn stop(workers: *Workers) void {
        workers.stopping.store(true, .release);
        _ = workers.posted.fetchAdd(1, .release);
        workers.io.futexWake(u32, &workers.posted.raw, std.math.maxInt(u32));
        _ = workers.remote_posted.fetchAdd(1, .release);
        workers.io.futexWake(u32, &workers.remote_posted.raw, std.math.maxInt(u32));
        for (workers.threads[0..workers.count], workers.parse_arenas[0..workers.count], workers.rasterizers[0..workers.count], workers.highlighters[0..workers.count]) |thread, *arena, *rasterizer, *highlighter| {
            thread.join();
            highlighter.deinit();
            arena.deinit();
            rasterizer.deinit();
        }
        for (workers.remote_threads[0..workers.remote_count]) |thread| thread.join();
        // Image bitmaps the UI never popped (shutdown): free them with the allocator the worker
        // decoded them with.
        while (workers.image_done.pop()) |result| {
            var outcome = result.outcome;
            image.jobs.deinitOutcome(&outcome, std.heap.smp_allocator);
        }
        workers.count = 0;
        workers.remote_count = 0;
        workers.batch_arena.deinit();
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

    /// UI thread: one image decode or fetch. The app keeps `limits.image_jobs_max` in flight, so
    /// the ring has room. A remote job goes to the fetch pool, whose 10 s budget must not hold a
    /// parse or raster worker.
    pub fn submitImage(workers: *Workers, job: image_jobs.Job) void {
        assert(workers.count > 0);
        switch (job.source) {
            .remote => {
                const pushed = workers.remote_jobs.push(job);
                assert(pushed);
                _ = workers.remote_posted.fetchAdd(1, .release);
                workers.io.futexWake(u32, &workers.remote_posted.raw, 1);
            },
            .local, .data => {
                const pushed = workers.image_jobs.push(job);
                assert(pushed);
                _ = workers.posted.fetchAdd(1, .release);
                workers.io.futexWake(u32, &workers.posted.raw, 1);
            },
        }
    }

    /// UI thread: the next finished image decode, or null.
    pub fn popImageResult(workers: *Workers) ?image_jobs.Result {
        return workers.image_done.pop();
    }

    pub const Sender = enum {
        /// The misses of a frame drawn: taken before any prefetch, may use every free job.
        frame,
        /// A prefetch pass's: taken last, leaves `limits.raster_batches_frame_reserve` jobs free.
        prefetch,
    };

    /// UI thread: sends the misses `cache` queued (`GlyphCache.queuedMisses`) in raster jobs while
    /// free batches last, in the order they were met; the rest are forgotten (the next frame or
    /// prefetch meets them again). Returns how many were sent.
    pub fn sendMisses(workers: *Workers, cache: *text.GlyphCache, sender: Sender) u32 {
        assert(workers.count > 0);
        const misses = cache.queuedMisses();
        const reserve: u32 = switch (sender) {
            .frame => 0,
            .prefetch => limits.raster_batches_frame_reserve,
        };
        const ring = switch (sender) {
            .frame => &workers.raster_jobs,
            .prefetch => &workers.prefetch_jobs,
        };
        var sent: u32 = 0;
        var jobs: u32 = 0;
        while (sent < misses.len and workers.free_len > reserve) {
            workers.free_len -= 1;
            const index = workers.free[workers.free_len];
            const batch = &workers.batches[index];
            batch.reset(sender == .prefetch);
            while (sent < misses.len and !batch.full()) : (sent += 1) batch.add(misses[sent]);
            const pushed = ring.push(index); // The ring holds the whole pool.
            assert(pushed);
            jobs += 1;
        }
        cache.endQueue(sent);
        if (jobs > 0) {
            _ = workers.posted.fetchAdd(1, .release); // After the pushes, as in `submit`.
            workers.io.futexWake(u32, &workers.posted.raw, jobs);
        }
        return sent;
    }

    /// UI thread: stores the glyphs of every finished raster job in `cache`, as used in `epoch`
    /// (the frame last built: nothing it shows is evicted), and frees the jobs.
    pub fn acceptRasters(workers: *Workers, cache: *text.GlyphCache, epoch: u32) text.GlyphCache.Accepted {
        var total: text.GlyphCache.Accepted = .{};
        while (workers.raster_done.pop()) |index| {
            const accepted = cache.accept(&workers.batches[index], epoch);
            total.inserted += accepted.inserted;
            total.full += accepted.full;
            total.undone += accepted.undone;
            assert(workers.free_len < limits.raster_batches);
            workers.free[workers.free_len] = index;
            workers.free_len += 1;
        }
        return total;
    }

    /// UI thread only: every raster batch is free (no glyph job is on a ring or a worker), so a
    /// font-stack swap can ask the workers to close their faces without racing a raster job.
    pub fn rastersIdle(workers: *const Workers) bool {
        return workers.free_len == limits.raster_batches;
    }

    /// UI thread only: bumps the text epoch, waking every worker so it closes its FreeType faces
    /// before its next glyph (`advanceFontReload` then waits for `textResetDone`). The epoch skips
    /// 0, so a fresh start (worker `raster_epoch == 0` against `text_epoch == 0`) is distinct from
    /// the first reset.
    pub fn beginTextReset(workers: *Workers) void {
        assert(workers.count > 0);
        var epoch = workers.text_epoch.load(.acquire);
        epoch +%= 1;
        if (epoch == 0) epoch = 1;
        workers.text_epoch.store(epoch, .release);
        _ = workers.posted.fetchAdd(1, .release);
        workers.io.futexWake(u32, &workers.posted.raw, workers.count);
    }

    /// UI thread only: every worker has closed its faces for the current epoch (each stores its
    /// ack after `resetFaces`, so an equal value means that worker's faces are gone).
    pub fn textResetDone(workers: *const Workers) bool {
        const epoch = workers.text_epoch.load(.acquire);
        for (workers.text_epoch_seen[0..workers.count]) |seen| {
            if (seen.load(.acquire) != epoch) return false;
        }
        return true;
    }

    fn loop(workers: *Workers, index: u32) void {
        const parse_arena = &workers.parse_arenas[index];
        var raster_epoch: u32 = 0;
        while (true) {
            // Read the word before looking at the rings: a submit after the look changes it, and
            // the futex wait below then returns at once instead of sleeping through the job.
            const seen = workers.posted.load(.acquire);
            while (true) {
                // A live font-stack swap bumped the text epoch: close this worker's FreeType
                // faces before its next glyph, so nothing it opened keeps reading the old bytes.
                const epoch = workers.text_epoch.load(.acquire);
                if (epoch != raster_epoch) {
                    raster_epoch = epoch;
                    workers.rasterizers[index].resetFaces();
                    workers.text_epoch_seen[index].store(epoch, .release);
                    workers.waker.wake();
                }
                if (workers.jobs.pop()) |job| {
                    workers.run(index, job, parse_arena);
                } else if (workers.raster_jobs.pop()) |batch| {
                    workers.rasterBatch(index, batch, parse_arena);
                } else if (workers.image_jobs.pop()) |job| {
                    workers.runImage(index, job, parse_arena);
                } else if (workers.prefetch_jobs.pop()) |batch| {
                    workers.rasterBatch(index, batch, parse_arena);
                } else break;
            }
            if (workers.stopping.load(.acquire)) return;
            workers.io.futexWaitUncancelable(u32, &workers.posted.raw, seen);
        }
    }

    fn rasterBatch(workers: *Workers, index: u32, batch_index: u8, parse_arena: *core.BoundedArena) void {
        const batch = &workers.batches[batch_index];
        assert(batch.len > 0);
        for (0..batch.len) |i| {
            // A parse never waits behind a raster job (the user's choice): look before each glyph.
            while (workers.jobs.pop()) |job| workers.run(index, job, parse_arena);
            workers.rasterizers[index].rasterize(batch, @intCast(i));
        }
        const pushed = workers.raster_done.push(batch_index); // The ring holds the whole pool.
        assert(pushed);
        workers.waker.wake();
    }

    /// One image decode (M5 task 1c): a parse that arrived first never waits behind it. The
    /// decoded bitmap travels on the result ring; the UI puts it in the decoded-image LRU.
    fn runImage(workers: *Workers, index: u32, job: image_jobs.Job, parse_arena: *core.BoundedArena) void {
        assert(job.source != .remote); // Remote jobs go to `fetchLoop`.
        while (workers.jobs.pop()) |parse_job| workers.run(index, parse_job, parse_arena);
        workers.finishImage(job, image.jobs.run(workers.io, std.heap.smp_allocator, job.source));
    }

    /// The fetch pool (M5 task 3): a hung server holds one of these four threads, not a parse or
    /// raster worker. A fetch also decodes, so its result is ready like any other image result.
    fn fetchLoop(workers: *Workers) void {
        while (true) {
            // Read the word before looking at the ring, as `loop` does.
            const seen = workers.remote_posted.load(.acquire);
            if (workers.stopping.load(.acquire)) return;
            while (workers.remote_jobs.pop()) |job| {
                workers.finishImage(job, image.jobs.run(workers.io, std.heap.smp_allocator, job.source));
                // Shutdown drops the queued fetches instead of spending up to the budget on each.
                if (workers.stopping.load(.acquire)) return;
            }
            workers.io.futexWaitUncancelable(u32, &workers.remote_posted.raw, seen);
        }
    }

    fn finishImage(workers: *Workers, job: image_jobs.Job, outcome: image.jobs.Outcome) void {
        const result: image_jobs.Result = .{
            .doc = job.doc,
            .index = job.index,
            .plan = job.plan,
            .revision = job.revision,
            .key = job.key,
            .target = job.target,
            .outcome = outcome,
        };
        const pushed = workers.image_done.push(result); // ≤ `limits.image_jobs_max`: room.
        assert(pushed);
        workers.waker.wake();
    }

    fn run(workers: *Workers, index: u32, job: Job, parse_arena: *core.BoundedArena) void {
        var result: Result = .{ .doc = job.doc, .epoch = job.epoch, .err = null, .stamp = job.stamp };
        result.stamp.started_ns = core.trace.nowNs(workers.io);
        load(workers.io, job, parse_arena, &workers.highlighters[index], &result) catch |err| {
            result.err = err;
        };
        assert((result.err == null and result.skipped == null) == job.target.filled);
        const pushed = workers.results.push(result); // ≤ 1 result per document: room (`limits.zig`).
        assert(pushed);
        workers.waker.wake();
    }
};

/// Reads or copies the job's text, then parses it unless it is known already.
fn load(io: std.Io, job: Job, parse_arena: *core.BoundedArena, highlighter: *highlight.Highlighter, result: *Result) Generation.LoadError!void {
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
    result.stamp.parse_kind = try target.parse(io, parse_arena, job.previous, highlighter);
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
    try workers.start(io, try platform.sdl.registerWake(), .{});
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
    try workers.start(io, try platform.sdl.registerWake(), .{});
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

test "raster jobs: a frame's queued misses come back rasterised and are hits afterwards" {
    try platform.sdl.initHeadless();
    defer platform.sdl.deinit();
    const io = testing.io;
    const fonts = @import("fonts");
    var set: fonts.FontSet = undefined;
    try set.init();
    defer set.deinit();
    var faces: text.FaceTable = undefined;
    try faces.init(&set);
    defer faces.deinit();
    var cache: text.GlyphCache = try .init();
    defer cache.deinit();
    const workers = try testing.allocator.create(Workers);
    defer testing.allocator.destroy(workers);
    try workers.start(io, try platform.sdl.registerWake(), .{});
    defer workers.stop();

    // More misses than one job holds, so they spread over several jobs (and workers).
    const face = fonts.FontSet.primaryId(.body, .regular);
    const glyphs = 3 * limits.raster_batch_glyphs + 5;
    var frame: text.glyph_cache.RasterBudget = .{ .cap = .{ .io = io, .deadline_ns = 0, .workers = true } };
    for (0..glyphs) |i| _ = try cache.get(&faces, .{ .face = face, .glyph = @intCast(3 + i), .size_64 = 20 * 64, .bin = 0 }, 1, &frame);
    try testing.expectEqual(@as(u32, glyphs - 1), frame.waiting); // The first was drawn here (rule 2).
    try testing.expectEqual(@as(u32, glyphs - 1), workers.sendMisses(&cache, .frame));
    try testing.expectEqual(@as(u32, limits.raster_batches - 4), workers.free_len);

    var accepted: text.GlyphCache.Accepted = .{};
    while (accepted.inserted < glyphs - 1) {
        _ = try platform.sdl.waitEvent();
        const more = workers.acceptRasters(&cache, 1);
        accepted.inserted += more.inserted;
        try testing.expectEqual(@as(u32, 0), more.full + more.undone);
    }
    try testing.expectEqual(@as(u32, limits.raster_batches), workers.free_len);
    try testing.expectEqual(@as(u32, 0), cache.pending.len);
    var next: text.glyph_cache.RasterBudget = .{ .cap = .{ .io = io, .deadline_ns = 0, .workers = true } };
    for (0..glyphs) |i| try testing.expect((try cache.get(&faces, .{ .face = face, .glyph = @intCast(3 + i), .size_64 = 20 * 64, .bin = 0 }, 2, &next)) != null);
    try testing.expectEqual(@as(u32, 0), next.rasterised + next.deferred + next.waiting);
}

test "Workers: beginTextReset is acknowledged by every worker" {
    try platform.sdl.initHeadless();
    defer platform.sdl.deinit();
    const io = testing.io;
    const workers = try testing.allocator.create(Workers);
    defer testing.allocator.destroy(workers);
    try workers.start(io, try platform.sdl.registerWake(), .{});
    defer workers.stop();
    workers.beginTextReset();
    var attempts: u32 = 0;
    while (!workers.textResetDone() and attempts < 100_000) : (attempts += 1) {
        io.sleep(.fromMicroseconds(10), .awake) catch {};
    }
    try testing.expect(workers.textResetDone());
}
