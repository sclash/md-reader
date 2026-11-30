//! Tracing timestamps (benchmarks now, per-stage edit-to-photon tracing in M3).
//!
//! `nowNs` reads CLOCK_MONOTONIC through `io` (`std.Io.Clock.awake` on Linux: doesn't tick while
//! suspended, which is what latency measurements want). A `SpanRing` is a fixed ring of
//! completed spans owned by one thread, so it needs no atomics. When full it overwrites the
//! oldest span and counts it as dropped: tracing never blocks, allocates or grows.
//!
//! Estimate: `nowNs` ≈ 20–30 ns (vDSO clock_gettime). `record` ≈ 2 ns (one 24 B store).
const std = @import("std");
const assert_mod = @import("assert.zig");
const assert = assert_mod.assert;

/// Monotonic nanoseconds since an arbitrary fixed point (boot, on Linux).
pub fn nowNs(io: std.Io) u64 {
    const timestamp = std.Io.Timestamp.now(io, .awake);
    assert(timestamp.nanoseconds >= 0);
    return @intCast(timestamp.nanoseconds);
}

/// `Stage` is the caller's enum of traced stages (core doesn't know the pipeline).
pub fn SpanRing(comptime Stage: type, comptime capacity: u32) type {
    assert_mod.comptimeAssert(@typeInfo(Stage) == .@"enum", "Stage must be an enum");
    assert_mod.comptimeAssert(assert_mod.isPowerOfTwo(capacity), "SpanRing capacity must be a power of two");
    return struct {
        const Self = @This();
        const mask: u64 = capacity - 1;

        pub const Span = struct {
            stage: Stage,
            start_ns: u64,
            duration_ns: u64,
        };

        spans: [capacity]Span,
        /// Spans ever recorded. The newest is at (spans_written - 1) & mask.
        spans_written: u64,

        pub fn init(self: *Self) void {
            self.spans = undefined;
            self.spans_written = 0;
        }

        pub fn record(self: *Self, stage: Stage, start_ns: u64, end_ns: u64) void {
            assert(end_ns >= start_ns);
            self.spans[self.spans_written & mask] = .{
                .stage = stage,
                .start_ns = start_ns,
                .duration_ns = end_ns - start_ns,
            };
            self.spans_written += 1;
        }

        /// Spans currently retained (≤ capacity).
        pub fn len(self: *const Self) u32 {
            return @intCast(@min(self.spans_written, capacity));
        }

        /// Spans overwritten because the ring was full.
        pub fn spansDropped(self: *const Self) u64 {
            return self.spans_written -| capacity;
        }

        /// The `index`-th oldest retained span (0 = oldest).
        pub fn get(self: *const Self, index: u32) Span {
            assert(index < self.len());
            const oldest = self.spans_written - self.len();
            return self.spans[(oldest + index) & mask];
        }
    };
}

const testing = std.testing;

test "nowNs counts nanoseconds" {
    // A 2 ms sleep must read as at least 2,000,000 ns, and well under a second: this catches a
    // clock in the wrong unit (µs or ms) or one that doesn't advance.
    const before_ns = nowNs(testing.io);
    try testing.io.sleep(.fromMilliseconds(2), .awake);
    const elapsed_ns = nowNs(testing.io) - before_ns;
    try testing.expect(elapsed_ns >= 2 * std.time.ns_per_ms);
    try testing.expect(elapsed_ns < std.time.ns_per_s);
}

test "SpanRing keeps the newest spans in order and counts drops" {
    const Stage = enum { parse, layout };
    const Ring = SpanRing(Stage, 4);
    var ring: Ring = undefined;
    ring.init();
    try testing.expectEqual(@as(u32, 0), ring.len());
    for (0..6) |i| {
        const start: u64 = i * 10;
        ring.record(if (i % 2 == 0) .parse else .layout, start, start + i);
    }
    try testing.expectEqual(@as(u32, 4), ring.len());
    try testing.expectEqual(@as(u64, 2), ring.spansDropped());
    // Oldest retained is span #2 (start 20, duration 2); newest is #5.
    try testing.expectEqual(Ring.Span{ .stage = .parse, .start_ns = 20, .duration_ns = 2 }, ring.get(0));
    try testing.expectEqual(Ring.Span{ .stage = .layout, .start_ns = 50, .duration_ns = 5 }, ring.get(3));
}
