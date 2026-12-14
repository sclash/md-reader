//! `zig build bench [-Dbench-window]`: benchmarks, always built ReleaseFast. Dev-only, never shipped.
//!
//! Usage (wired by build.zig): bench <mdr-exe> <document.md> [--window]
//!
//! Sections, in order:
//! - core micro-benchmarks (ns/op);
//! - cmark-gfm parse of the document and adversarial expansion probes (bench_parse.zig):
//!   no budgets, the probes size `limits.parse_arena_bytes`;
//! - the text pipeline's stages on the document
//!   (bench_text.zig): no budgets, tracked by eye against each module's header estimates;
//! - frame CPU while scrolling the document at 4K (bench_frame.zig): AGENTS.md budget, enforced;
//! - cold start: runs `mdr --first-frame-and-exit <document>` several times and enforces the
//!   AGENTS.md budget on the median. SDL's offscreen video driver is used on the real GPU, so no
//!   window appears; that skips the Wayland window handshake and reads a few ms low. `--window`
//!   adds a run with real windows (they flash on screen).
//! - live (bench_live.zig): open in running instance and edit-to-photon on ≈ 200 KB, against a
//!   real `mdr --daemon` over IPC (offscreen, `MDR_TRACE=1`): AGENTS.md budgets, enforced.
//! A run over budget fails the step.
const std = @import("std");
const core = @import("core");
const limits = @import("limits");
const bench_text = @import("bench_text.zig");
const bench_frame = @import("bench_frame.zig");
const bench_parse = @import("bench_parse.zig");
const bench_live = @import("bench_live.zig");
const bench_diagram = @import("bench_diagram.zig");

const Bench = struct {
    name: []const u8,
    operations: u64,
    /// Runs `operations` operations and returns a checksum, so the work can't be optimised away.
    run: *const fn (operations: u64) u64,
    ns_per_op_max: ?f64 = null,
};

const benches = [_]Bench{
    .{ .name = "spsc_ring push+pop (1 thread)", .operations = 50_000_000, .run = benchSpsc },
    .{ .name = "mpsc_ring push+pop (1 thread)", .operations = 50_000_000, .run = benchMpsc },
    .{ .name = "bounded_arena alloc 32 B", .operations = 50_000_000, .run = benchArena },
};

/// AGENTS.md: cold start → first frame ≤ 100 ms (50 KB README).
const cold_start_ms_max = 100.0;
/// Odd, so the median is one run. The first run may pay for a cold page cache; the median absorbs it.
const cold_start_runs = 11;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) usage();
    var window = false;
    var live_only = false;
    var diagram_only = false;
    for (args[3..]) |arg| {
        if (std.mem.eql(u8, arg, "--window")) {
            window = true;
        } else if (std.mem.eql(u8, arg, "--live-only")) {
            live_only = true;
        } else if (std.mem.eql(u8, arg, "--diagram-only")) {
            diagram_only = true;
        } else usage();
    }
    var buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.Writer.init(.stdout(), io, &buffer);
    const out = &stdout.interface;
    const document = std.Io.Dir.cwd().readFileAlloc(io, args[2], arena, .limited(limits.doc_bytes_max)) catch |err| {
        std.debug.print("bench: cannot read {s}: {t}\n", .{ args[2], err });
        std.process.exit(2);
    };

    var over_budget: u32 = 0;
    var failed: u32 = 0;
    if (diagram_only) {
        if (try bench_diagram.run(io, arena, out) == .over_budget) over_budget += 1;
        if (over_budget > 0) std.process.exit(1);
        return;
    }
    if (!live_only) {
        try out.print("{s:<36} {s:>12} {s:>10}  {s}\n", .{ "bench", "ops", "ns/op", "budget" });
        for (benches) |bench| {
            const start_ns = core.trace.nowNs(io);
            const checksum = bench.run(bench.operations);
            const elapsed_ns = core.trace.nowNs(io) - start_ns;
            const ns_per_op = @as(f64, @floatFromInt(elapsed_ns)) / @as(f64, @floatFromInt(bench.operations));
            const ok = if (bench.ns_per_op_max) |max| ns_per_op <= max else true;
            if (!ok) over_budget += 1;
            try out.print("{s:<36} {d:>12} {d:>10.2}  {s} (checksum {x})\n", .{
                bench.name, bench.operations, ns_per_op, if (bench.ns_per_op_max == null) "-" else if (ok) "ok" else "OVER", checksum,
            });
            try out.flush();
        }
        try out.print("document: {s} ({d} bytes)\n", .{ args[2], document.len });
        try bench_parse.run(io, arena, out, document);
        try bench_text.run(io, arena, out, document);
        if (try bench_diagram.run(io, arena, out) == .over_budget) over_budget += 1;
        if (try bench_frame.run(io, arena, out, document) == .over_budget) over_budget += 1;
        const cold_start: ColdStart = .{ .io = io, .arena = arena, .environ = init.environ_map, .mdr_path = args[1], .document_path = args[2] };
        for ([_]ColdStart.Mode{ .offscreen, .window }) |mode| {
            if (mode == .window and !window) continue;
            switch (try cold_start.run(out, mode)) {
                .ok, .skipped => {},
                .over_budget => over_budget += 1,
                .failed => failed += 1,
            }
        }
    }
    // The live rows run on the same document as the other rows, so `-Dbench-doc` also measures
    // open and edit-to-photon with that content (e.g. tests/bench/images-readme.md).
    const live: bench_live.Inputs = .{ .io = io, .arena = arena, .environ = init.environ_map, .mdr_path = args[1], .document = document };
    for ([_]bench_live.Mode{ .offscreen, .window }) |mode| {
        if (mode == .window and (!window or init.environ_map.get("WAYLAND_DISPLAY") == null)) continue;
        switch (bench_live.run(live, out, mode) catch |err| blk: {
            std.debug.print("bench (live, {t}): {t}\n", .{ mode, err });
            break :blk .failed;
        }) {
            .ok => {},
            .over_budget => over_budget += 1,
            .failed => failed += 1,
        }
    }
    if (over_budget > 0 or failed > 0) {
        std.debug.print("bench: {d} over budget, {d} failed to run\n", .{ over_budget, failed });
        std.process.exit(1);
    }
}

fn usage() noreturn {
    std.debug.print("usage: bench <mdr-exe> <document.md> [--window] [--live-only] [--diagram-only]\n", .{});
    std.process.exit(2);
}

const ColdStart = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    mdr_path: []const u8,
    document_path: []const u8,

    const Mode = enum { offscreen, window };
    const Outcome = enum { ok, over_budget, failed, skipped };

    /// Prints one row, or why there is none.
    fn run(cold_start: ColdStart, out: *std.Io.Writer, mode: Mode) !Outcome {
        var environ = try cold_start.environ.clone(cold_start.arena);
        switch (mode) {
            .offscreen => try environ.put("SDL_VIDEO_DRIVER", "offscreen"),
            .window => if (environ.get("WAYLAND_DISPLAY") == null and environ.get("DISPLAY") == null) {
                try out.print("cold start (window): skipped, no display\n", .{});
                return .skipped;
            },
        }
        var totals_ms: [cold_start_runs]f64 = undefined;
        for (&totals_ms) |*total_ms| {
            // mdr's `total` then starts here: spawn, exec and dynamic loading count (M2 review).
            const spawn = std.Io.Timestamp.now(cold_start.io, .awake);
            try environ.put("MDR_BENCH_SPAWN_NS", try std.fmt.allocPrint(cold_start.arena, "{d}", .{spawn.nanoseconds}));
            const result = std.process.run(cold_start.arena, cold_start.io, .{
                .argv = &.{ cold_start.mdr_path, "--first-frame-and-exit", cold_start.document_path },
                .environ_map = &environ,
            }) catch |err| {
                std.debug.print("bench: cannot run {s} ({t}): {t}\n", .{ cold_start.mdr_path, mode, err });
                return .failed;
            };
            total_ms.* = if (result.term.success()) parseTotalMs(result.stderr) orelse -1 else -1;
            if (total_ms.* < 0) {
                std.debug.print("bench: mdr --first-frame-and-exit failed ({t}):\n{s}\n", .{ mode, result.stderr });
                return .failed;
            }
        }
        std.mem.sortUnstable(f64, &totals_ms, {}, std.sort.asc(f64));
        const median_ms = totals_ms[cold_start_runs / 2];
        const ok = median_ms <= cold_start_ms_max;
        try out.print("cold start → first frame ({t}, {d} runs): median {d:.1} ms, min {d:.1}, max {d:.1}; budget {d} ms {s}\n", .{
            mode,                         cold_start_runs,   median_ms,                totals_ms[0],
            totals_ms[totals_ms.len - 1], cold_start_ms_max, if (ok) "ok" else "OVER",
        });
        try out.flush();
        return if (ok) .ok else .over_budget;
    }
};

/// The `total: 52.31 ms` line that `--first-frame-and-exit` prints, in ms.
fn parseTotalMs(stderr: []const u8) ?f64 {
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " ");
        const prefix = "total:";
        if (!std.mem.startsWith(u8, trimmed, prefix)) continue;
        const value = std.mem.trim(u8, trimmed[prefix.len..], " ms");
        return std.fmt.parseFloat(f64, value) catch null;
    }
    return null;
}

test parseTotalMs {
    try std.testing.expectEqual(@as(?f64, 52.31), parseTotalMs("  gpu device:   30.10 ms\n       total:   52.31 ms\n"));
    try std.testing.expectEqual(@as(?f64, null), parseTotalMs("error(app): cannot open x.md\n"));
}

test {
    _ = bench_text;
    _ = bench_frame;
    _ = bench_parse;
    _ = bench_live;
}

fn benchSpsc(operations: u64) u64 {
    const Ring = core.ring.SpscRing(u64, limits.job_ring_capacity);
    const ring = std.heap.page_allocator.create(Ring) catch @panic("bench: out of memory");
    defer std.heap.page_allocator.destroy(ring);
    ring.init();
    var checksum: u64 = 0;
    for (0..operations) |i| {
        _ = ring.push(i);
        checksum +%= ring.pop().?;
    }
    return checksum;
}

fn benchMpsc(operations: u64) u64 {
    const Ring = core.ring.MpscRing(u64, limits.job_ring_capacity);
    const ring = std.heap.page_allocator.create(Ring) catch @panic("bench: out of memory");
    defer std.heap.page_allocator.destroy(ring);
    ring.init();
    var checksum: u64 = 0;
    for (0..operations) |i| {
        _ = ring.push(i);
        checksum +%= ring.pop().?;
    }
    return checksum;
}

fn benchArena(operations: u64) u64 {
    var arena = core.BoundedArena.init(64 * 1024 * 1024) catch @panic("bench: reserve failed");
    defer arena.deinit();
    var checksum: u64 = 0;
    for (0..operations) |_| {
        const bytes = arena.alloc(32, .@"8") catch blk: {
            arena.reset(std.math.maxInt(usize)); // keep pages warm: measures alloc, not faults
            break :blk arena.alloc(32, .@"8") catch unreachable; // empty arena ≫ 32 B
        };
        checksum +%= @intFromPtr(bytes.ptr);
    }
    return checksum;
}
