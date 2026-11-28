//! `zig build bench`: benchmarks, always built ReleaseFast. Dev-only, never shipped.
//!
//! Each bench runs a fixed number of operations and prints ns/op. A bench with a budget fails
//! the step when it is over it. The AGENTS.md budgets (cold start, edit-to-photon, frame CPU) are
//! end-to-end and arrive with M1/M3. Until then these are core micro-benchmarks: no budget, the
//! numbers are tracked by eye against the estimates in each module's header comment.
const std = @import("std");
const core = @import("core");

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

pub fn main(init: std.process.Init) !void {
    const io = init.io;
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
    if (over_budget > 0) {
        std.debug.print("bench: {d} over budget\n", .{over_budget});
        std.process.exit(1);
    }
}

fn benchSpsc(operations: u64) u64 {
    const Ring = core.ring.SpscRing(u64, 256);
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
    const Ring = core.ring.MpscRing(u64, 256);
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
