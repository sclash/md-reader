//! Fixed-capacity lock-free rings (DESIGN §2 "Queues"). Capacity is comptime and a power of two.
//! Storage is inline, so they never allocate. A full ring rejects the push (returns `false`):
//! the caller owns the backpressure and shed policy, and the ring never grows or blocks.
//!
//! - `SpscRing`: one producer thread, one consumer thread (UI → one worker's job ring,
//!   watcher → UI). Lamport queue with acquire/release indices.
//! - `MpscRing`: many producers, one consumer (workers → UI result ring). Vyukov's bounded
//!   queue: a per-slot sequence number publishes each slot, producers claim slots with one CAS.
//! - `MpmcRing`: many producers, many consumers (UI → the workers' shared job ring). The same
//!   queue, with consumers also claiming slots with one CAS on `head`.
//!
//! Both are large structs: initialise them in place with `init(self)`, never copy them.
//!
//! Estimate: uncontended push+pop ≈ 5–15 ns on one core (two atomic loads + one release store
//! per side, one CAS for MPSC push). Across cores, each item costs about one cache-line
//! transfer ≈ 50–100 ns. A 256-slot ring of 64 B items is 16 KiB, which fits in L1/L2.
const std = @import("std");
const assert_mod = @import("assert.zig");
const assert = assert_mod.assert;

const cache_line = std.atomic.cache_line;

pub fn SpscRing(comptime T: type, comptime capacity: u32) type {
    assert_mod.comptimeAssert(assert_mod.isPowerOfTwo(capacity), "ring capacity must be a power of two");
    return struct {
        const Self = @This();
        const mask: u64 = capacity - 1;

        /// Next position to read. Written only by the consumer.
        head: std.atomic.Value(u64) align(cache_line),
        /// Next position to write. Written only by the producer.
        tail: std.atomic.Value(u64) align(cache_line),
        items: [capacity]T align(cache_line),

        pub fn init(self: *Self) void {
            self.head = .init(0);
            self.tail = .init(0);
            self.items = undefined;
        }

        /// Producer only. `false` when full: the item was not enqueued.
        pub fn push(self: *Self, item: T) bool {
            const tail = self.tail.load(.monotonic); // our own index
            const head = self.head.load(.acquire); // pairs with pop's release: slot is free
            assert(tail -% head <= capacity);
            if (tail -% head == capacity) return false;
            self.items[tail & mask] = item;
            self.tail.store(tail +% 1, .release); // publishes the item
            return true;
        }

        /// Consumer only. `null` when empty.
        pub fn pop(self: *Self) ?T {
            const head = self.head.load(.monotonic); // our own index
            const tail = self.tail.load(.acquire); // pairs with push's release: item is written
            assert(tail -% head <= capacity);
            if (head == tail) return null;
            const item = self.items[head & mask];
            self.head.store(head +% 1, .release); // frees the slot
            return item;
        }

        /// Items currently queued. Exact only when neither side is running concurrently.
        /// Call it from the producer or the consumer thread only: one of the two indices is then
        /// the caller's own, so 0 <= queued <= capacity holds. From a third thread the two loads
        /// can straddle a push and a pop, and the difference means nothing (the assert would fire).
        pub fn count(self: *const Self) u32 {
            const queued = self.tail.load(.acquire) -% self.head.load(.acquire);
            assert(queued <= capacity);
            return @intCast(queued);
        }
    };
}

pub fn MpscRing(comptime T: type, comptime capacity: u32) type {
    assert_mod.comptimeAssert(assert_mod.isPowerOfTwo(capacity), "ring capacity must be a power of two");
    return struct {
        const Self = @This();
        const mask: u64 = capacity - 1;

        const Slot = struct {
            /// == position: free for the producer of that position.
            /// == position + 1: holds that position's item, ready for the consumer.
            sequence: std.atomic.Value(u64),
            item: T,
        };

        /// Next position to claim. Producers race on it with CAS.
        tail: std.atomic.Value(u64) align(cache_line),
        /// Next position to read. Plain field: only the single consumer touches it.
        head: u64 align(cache_line),
        slots: [capacity]Slot align(cache_line),

        pub fn init(self: *Self) void {
            self.tail = .init(0);
            self.head = 0;
            for (&self.slots, 0..) |*slot, position| {
                slot.sequence = .init(position);
                slot.item = undefined;
            }
        }

        /// Any producer. `false` when full: the item was not enqueued.
        pub fn push(self: *Self, item: T) bool {
            return vyukovPush(Slot, capacity, &self.slots, &self.tail, item);
        }

        /// Single consumer only. `null` when empty (or the next producer is still mid-write).
        pub fn pop(self: *Self) ?T {
            const slot = &self.slots[self.head & mask];
            const sequence = slot.sequence.load(.acquire); // pairs with push's release
            const lag: i64 = @bitCast(sequence -% (self.head +% 1));
            if (lag < 0) return null;
            assert(lag == 0); // a slot can't be published ahead of the consumer by a whole lap
            const item = slot.item;
            slot.sequence.store(self.head +% capacity, .release); // free for the next lap
            self.head +%= 1;
            return item;
        }
    };
}

/// Vyukov's bounded-queue push, shared by `MpscRing` and `MpmcRing`: claim `tail` with one CAS,
/// write the item, publish it through the slot's sequence. `false` when full.
fn vyukovPush(comptime Slot: type, comptime capacity: u32, slots: *[capacity]Slot, tail: *std.atomic.Value(u64), item: anytype) bool {
    const mask: u64 = capacity - 1;
    var position = tail.load(.monotonic);
    while (true) {
        const slot = &slots[position & mask];
        const sequence = slot.sequence.load(.acquire); // pairs with pop's release
        const lag: i64 = @bitCast(sequence -% position);
        if (lag == 0) {
            // Free for this lap. Claim it (the sequence handshake orders the data).
            if (tail.cmpxchgWeak(position, position +% 1, .monotonic, .monotonic)) |seen| {
                position = seen;
                continue;
            }
            slot.item = item;
            slot.sequence.store(position +% 1, .release); // publishes the item
            return true;
        }
        // lag < 0: the consumer has not freed this slot since the previous lap → full.
        if (lag < 0) return false;
        // lag > 0: another producer claimed `position` first; reload and retry.
        position = tail.load(.monotonic);
    }
}

pub fn MpmcRing(comptime T: type, comptime capacity: u32) type {
    assert_mod.comptimeAssert(assert_mod.isPowerOfTwo(capacity), "ring capacity must be a power of two");
    return struct {
        const Self = @This();
        const mask: u64 = capacity - 1;

        const Slot = struct {
            /// == position: free for the producer of that position.
            /// == position + 1: holds that position's item, ready for a consumer.
            sequence: std.atomic.Value(u64),
            item: T,
        };

        /// Next position to claim. Producers race on it with CAS.
        tail: std.atomic.Value(u64) align(cache_line),
        /// Next position to read. Consumers race on it with CAS.
        head: std.atomic.Value(u64) align(cache_line),
        slots: [capacity]Slot align(cache_line),

        pub fn init(self: *Self) void {
            self.tail = .init(0);
            self.head = .init(0);
            for (&self.slots, 0..) |*slot, position| {
                slot.sequence = .init(position);
                slot.item = undefined;
            }
        }

        /// Any producer. `false` when full: the item was not enqueued.
        pub fn push(self: *Self, item: T) bool {
            return vyukovPush(Slot, capacity, &self.slots, &self.tail, item);
        }

        /// Any consumer. `null` when empty (or the next producer is still mid-write).
        pub fn pop(self: *Self) ?T {
            var position = self.head.load(.monotonic);
            while (true) {
                const slot = &self.slots[position & mask];
                const sequence = slot.sequence.load(.acquire); // pairs with push's release
                const lag: i64 = @bitCast(sequence -% (position +% 1));
                if (lag == 0) {
                    // Published for this lap. Claim it; the loser of the race retries.
                    if (self.head.cmpxchgWeak(position, position +% 1, .monotonic, .monotonic)) |seen| {
                        position = seen;
                        continue;
                    }
                    const item = slot.item;
                    slot.sequence.store(position +% capacity, .release); // free for the next lap
                    return item;
                }
                // lag < 0: not published yet for this lap → empty.
                if (lag < 0) return null;
                // lag > 0: another consumer took `position` first; reload and retry.
                position = self.head.load(.monotonic);
            }
        }
    };
}

const testing = std.testing;

test "SpscRing: FIFO, full, empty, wraparound" {
    var ring: SpscRing(u32, 4) = undefined;
    ring.init();
    try testing.expectEqual(@as(?u32, null), ring.pop());
    for (0..10) |lap| {
        const base: u32 = @intCast(lap * 4);
        for (0..4) |i| try testing.expect(ring.push(base + @as(u32, @intCast(i))));
        try testing.expect(!ring.push(999)); // full: rejected, not overwritten
        try testing.expectEqual(@as(u32, 4), ring.count());
        for (0..4) |i| try testing.expectEqual(@as(?u32, base + @as(u32, @intCast(i))), ring.pop());
        try testing.expectEqual(@as(?u32, null), ring.pop());
    }
}

test "MpscRing: FIFO, full, empty, wraparound" {
    var ring: MpscRing(u32, 4) = undefined;
    ring.init();
    try testing.expectEqual(@as(?u32, null), ring.pop());
    for (0..10) |lap| {
        const base: u32 = @intCast(lap * 4);
        for (0..4) |i| try testing.expect(ring.push(base + @as(u32, @intCast(i))));
        try testing.expect(!ring.push(999));
        for (0..4) |i| try testing.expectEqual(@as(?u32, base + @as(u32, @intCast(i))), ring.pop());
        try testing.expectEqual(@as(?u32, null), ring.pop());
    }
}

test "SpscRing: two threads, every item arrives once and in order" {
    const items_count: u64 = 200_000;
    const Ring = SpscRing(u64, 64);
    var ring: Ring = undefined;
    ring.init();
    const producer = try std.Thread.spawn(.{}, struct {
        fn run(r: *Ring) void {
            var next: u64 = 0;
            while (next < items_count) {
                if (r.push(next)) next += 1 else std.atomic.spinLoopHint();
            }
        }
    }.run, .{&ring});
    var expected: u64 = 0;
    while (expected < items_count) {
        if (ring.pop()) |item| {
            try testing.expectEqual(expected, item);
            expected += 1;
        } else std.atomic.spinLoopHint();
    }
    producer.join();
    try testing.expectEqual(@as(?u64, null), ring.pop());
}

test "MpscRing: four producers, nothing lost or duplicated, per-producer order kept" {
    const producers_count = 4;
    const items_per_producer: u64 = 50_000;
    const Ring = MpscRing(u64, 64);
    var ring: Ring = undefined;
    ring.init();
    var threads: [producers_count]std.Thread = undefined;
    for (&threads, 0..) |*thread, producer_index| {
        thread.* = try std.Thread.spawn(.{}, struct {
            fn run(r: *Ring, id: u64) void {
                var sequence: u64 = 0;
                while (sequence < items_per_producer) {
                    if (r.push(id << 32 | sequence)) sequence += 1 else std.atomic.spinLoopHint();
                }
            }
        }.run, .{ &ring, @as(u64, producer_index) });
    }
    var next_sequence: [producers_count]u64 = @splat(0);
    var received: u64 = 0;
    while (received < producers_count * items_per_producer) {
        const item = ring.pop() orelse {
            std.atomic.spinLoopHint();
            continue;
        };
        const id = item >> 32;
        try testing.expect(id < producers_count);
        try testing.expectEqual(next_sequence[id], item & 0xffff_ffff);
        next_sequence[id] += 1;
        received += 1;
    }
    for (threads) |thread| thread.join();
    try testing.expectEqual(@as(?u64, null), ring.pop());
}

test "MpmcRing: FIFO, full, empty, wraparound" {
    var ring: MpmcRing(u32, 4) = undefined;
    ring.init();
    try testing.expectEqual(@as(?u32, null), ring.pop());
    for (0..10) |lap| {
        const base: u32 = @intCast(lap * 4);
        for (0..4) |i| try testing.expect(ring.push(base + @as(u32, @intCast(i))));
        try testing.expect(!ring.push(999));
        for (0..4) |i| try testing.expectEqual(@as(?u32, base + @as(u32, @intCast(i))), ring.pop());
        try testing.expectEqual(@as(?u32, null), ring.pop());
    }
}

test "MpmcRing: two producers, three consumers, every item arrives exactly once" {
    const producers_count = 2;
    const consumers_count = 3;
    const items_per_producer: u64 = 50_000;
    const items_count = producers_count * items_per_producer;
    const Ring = MpmcRing(u64, 64);
    var ring: Ring = undefined;
    ring.init();
    // One flag per item: a duplicate sets it twice, a loss leaves it clear.
    var seen: [items_count]std.atomic.Value(u8) = undefined;
    for (&seen) |*flag| flag.* = .init(0);
    var received: std.atomic.Value(u64) = .init(0);
    var threads: [producers_count + consumers_count]std.Thread = undefined;
    for (threads[0..producers_count], 0..) |*thread, producer_index| {
        thread.* = try std.Thread.spawn(.{}, struct {
            fn run(r: *Ring, first: u64) void {
                var item = first;
                while (item < first + items_per_producer) {
                    if (r.push(item)) item += 1 else std.atomic.spinLoopHint();
                }
            }
        }.run, .{ &ring, @as(u64, producer_index) * items_per_producer });
    }
    for (threads[producers_count..]) |*thread| {
        thread.* = try std.Thread.spawn(.{}, struct {
            fn run(r: *Ring, flags: *[items_count]std.atomic.Value(u8), count: *std.atomic.Value(u64)) void {
                while (count.load(.monotonic) < items_count) {
                    const item = r.pop() orelse {
                        std.atomic.spinLoopHint();
                        continue;
                    };
                    _ = flags[item].fetchAdd(1, .monotonic);
                    _ = count.fetchAdd(1, .monotonic);
                }
            }
        }.run, .{ &ring, &seen, &received });
    }
    for (threads) |thread| thread.join();
    try testing.expectEqual(items_count, received.load(.monotonic));
    for (&seen) |*flag| try testing.expectEqual(@as(u8, 1), flag.load(.monotonic));
    try testing.expectEqual(@as(?u64, null), ring.pop());
}
