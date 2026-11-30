//! `zig build bench [-Dbench-window]`: benchmarks, always built ReleaseFast. Dev-only, never shipped.
//!
//! Usage (wired by build.zig): bench <mdr-exe> <document.md> [--window]
//!
//! Core micro-benchmarks print ns/op. They have no budget: the numbers are tracked by eye against
//! the estimates in each module's header comment. The AGENTS.md cold-start budget is enforced: it
//! runs `mdr --first-frame-and-exit` several times and fails the step when the median is over.
//! By default SDL's offscreen video driver is used on the real GPU, so no window appears; that
//! skips the Wayland window handshake and reads a few ms low. `--window` adds a run with real
//! windows (they flash on screen). Edit-to-photon and frame CPU arrive with M3 and M1.
const std = @import("std");
const core = @import("core");
const limits = @import("limits");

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

/// AGENTS.md: cold start → first frame ≤ 100 ms (50 KB README; M0 draws no document yet).
const cold_start_ms_max = 100.0;
/// Odd, so the median is one run. The first run may pay for a cold page cache; the median absorbs it.
const cold_start_runs = 11;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3 or args.len > 4 or (args.len == 4 and !std.mem.eql(u8, args[3], "--window"))) {
        std.debug.print("usage: bench <mdr-exe> <document.md> [--window]\n", .{});
        std.process.exit(2);
    }
    var buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.Writer.init(.stdout(), io, &buffer);
    const out = &stdout.interface;

    var over_budget: u32 = 0;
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
    const cold_start: ColdStart = .{ .io = io, .arena = arena, .environ = init.environ_map, .mdr_path = args[1], .document_path = args[2] };
    var failed: u32 = 0;
    for ([_]ColdStart.Mode{ .offscreen, .window }) |mode| {
        if (mode == .window and args.len < 4) continue;
        switch (try cold_start.run(out, mode)) {
            .ok, .skipped => {},
            .over_budget => over_budget += 1,
            .failed => failed += 1,
        }
    }
    if (over_budget > 0 or failed > 0) {
        std.debug.print("bench: {d} over budget, {d} failed to run\n", .{ over_budget, failed });
        std.process.exit(1);
    }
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
            mode,                     cold_start_runs,                       median_ms, totals_ms[0],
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
