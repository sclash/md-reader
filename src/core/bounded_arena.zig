//! Bounded bump arena on reserved virtual memory (DESIGN §3, ADR-012).
//!
//! `init` reserves `capacity_bytes` of *address space* with mmap(MAP_NORESERVE): no physical
//! memory yet. `alloc` bumps an offset; the kernel commits a zero-filled page on first touch.
//! `reset` rewinds to empty and keeps touched pages (warm, fault-free reuse on the next parse),
//! except those above `retain_bytes`, which go back to the OS via madvise(MADV_DONTNEED).
//! There is no per-allocation free.
//!
//! Estimate (hot path): `alloc` is align + compare + add ≈ 1–2 ns: no syscall, no lock.
//! Measured: 0.9 ns per 32 B alloc in a tight loop (`zig build bench`, i5-1035G1). The limit is
//! the dependency chain through `used_bytes`, so keep that chain short (see `alloc`).
//! First touch of a page is a minor fault plus a 4 KiB zero-fill ≈ 0.5–1 µs, so a cold 1 MiB IR
//! costs ≈ 256 faults ≈ 0.1–0.25 ms. After `reset` the same pages are reused with no faults,
//! which is why `reset` retains pages by default.
//!
//! Fault model:
//! - reserve fails (address space exhausted, strict overcommit) → `error.ArenaReserveFailed`
//!   from `init`, at startup, shown to the user.
//! - capacity exceeded → `error.ArenaCapacity`; the arena is unchanged and the caller shows an
//!   explicit "document too large" error. Through `allocator()` this surfaces as OutOfMemory.
//! - no physical memory on first touch → kernel OOM handling, as for any overcommitted
//!   allocation (accepted).
//! Not thread-safe: one owner at a time (the scheduler hands arenas between UI and workers).
const std = @import("std");
const assert_mod = @import("assert.zig");
const assert = assert_mod.assert;

pub const BoundedArena = struct {
    /// The whole reservation, page aligned. Its length is the capacity.
    memory: []align(std.heap.page_size_min) u8,
    /// Bytes handed out since the last `reset`. Only grows between resets.
    used_bytes: usize,
    /// Upper bound of pages that may be committed, as of the last `reset`. Bounds `madvise`.
    touched_bytes: usize,

    pub const InitError = error{ArenaReserveFailed};
    pub const Error = error{ArenaCapacity};

    /// The alignment `memory.ptr` has by its type. Up to this, offset and address alignment agree.
    const page_alignment: std.mem.Alignment = .fromByteUnits(std.heap.page_size_min);

    /// Reserves `capacity_bytes`, rounded up to whole pages. Commits nothing.
    pub fn init(capacity_bytes: usize) InitError!BoundedArena {
        assert(capacity_bytes > 0);
        const page_bytes = std.heap.pageSize();
        if (capacity_bytes > std.math.maxInt(usize) - page_bytes) return error.ArenaReserveFailed;
        const length = std.mem.alignForward(usize, capacity_bytes, page_bytes);
        const memory = std.posix.mmap(
            null,
            length,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true },
            -1,
            0,
        ) catch return error.ArenaReserveFailed;
        assert(memory.len == length);
        assert(assert_mod.isAligned(@intFromPtr(memory.ptr), page_bytes));
        return .{ .memory = memory, .used_bytes = 0, .touched_bytes = 0 };
    }

    pub fn deinit(self: *BoundedArena) void {
        std.posix.munmap(self.memory);
        self.* = undefined;
    }

    pub fn capacityBytes(self: *const BoundedArena) usize {
        return self.memory.len;
    }

    pub fn usedBytes(self: *const BoundedArena) usize {
        assert(self.used_bytes <= self.memory.len);
        return self.used_bytes;
    }

    /// Returns `size_bytes` uninitialised bytes whose address is a multiple of `alignment`.
    /// On `error.ArenaCapacity` no field changes. Never wraps, for any `size_bytes`.
    pub fn alloc(self: *BoundedArena, size_bytes: usize, alignment: std.mem.Alignment) error{ArenaCapacity}![]u8 {
        // Up to `page_alignment` the base is aligned, so aligning the offset aligns the address.
        // That keeps the dependency chain between consecutive allocs at `+ (A−1) → & mask`:
        // measured 0.9 ns/alloc, against 2.7 ns for always aligning the address (32 B, tight
        // loop). The compare folds away when `alignment` is comptime-known (allocSlice, create).
        // Neither `+` here can overflow: used ≤ len, and len is the size of a live mapping.
        // Above `page_alignment`, align the *address*. That path is cold, so its rounding is a
        // checked add (A − 1 can be up to 2^63 − 1), which holds on any platform. `base + used`
        // is at most one past the end of a live mapping, so it fits. Rounding up keeps the
        // result ≥ base, so the subtraction can't underflow.
        const start = if (alignment.compare(.lte, page_alignment))
            alignment.forward(self.used_bytes)
        else blk: {
            const base = @intFromPtr(self.memory.ptr);
            const mask = alignment.toByteUnits() - 1;
            const rounded = std.math.add(usize, base + self.used_bytes, mask) catch return error.ArenaCapacity;
            break :blk (rounded & ~mask) - base;
        };
        // The checked add rejects a huge `size_bytes`. It also covers start > len: then
        // end > len too, or the add overflowed.
        const end = std.math.add(usize, start, size_bytes) catch return error.ArenaCapacity;
        if (end > self.memory.len) return error.ArenaCapacity;

        self.used_bytes = end; // The only write, so every failure above leaves the arena unchanged.
        const bytes = self.memory[start..end];
        assert(alignment.check(@intFromPtr(bytes.ptr)));
        return bytes;
    }

    /// `count` uninitialised items of `T`, aligned for `T`.
    pub fn allocSlice(self: *BoundedArena, comptime T: type, count: usize) Error![]T {
        const size_bytes = std.math.mul(usize, @sizeOf(T), count) catch return error.ArenaCapacity;
        const bytes = try self.alloc(size_bytes, .fromByteUnits(@alignOf(T)));
        assert(bytes.len == size_bytes);
        assert(assert_mod.isAligned(@intFromPtr(bytes.ptr), @alignOf(T)));
        const items: [*]T = @ptrCast(@alignCast(bytes.ptr));
        return items[0..count];
    }

    /// One uninitialised `T`.
    pub fn create(self: *BoundedArena, comptime T: type) Error!*T {
        const items = try self.allocSlice(T, 1);
        return &items[0];
    }

    /// Rewinds to empty. Touched pages below `retain_bytes` stay committed for fault-free reuse.
    /// Touched pages above it go back to the OS and read as zero when touched again.
    /// Memory below `retain_bytes` is *not* cleared: allocations are always uninitialised.
    pub fn reset(self: *BoundedArena, retain_bytes: usize) void {
        assert(self.used_bytes <= self.memory.len);
        self.touched_bytes = @max(self.touched_bytes, self.used_bytes);
        self.used_bytes = 0;

        const page_bytes = std.heap.pageSize();
        const keep_bytes = std.mem.alignForward(usize, @min(retain_bytes, self.memory.len), page_bytes);
        const touched_end = std.mem.alignForward(usize, self.touched_bytes, page_bytes);
        assert(touched_end <= self.memory.len);
        if (touched_end <= keep_bytes) return;

        const start: [*]align(std.heap.page_size_min) u8 = @alignCast(self.memory.ptr + keep_bytes);
        // A failure here only means RSS isn't trimmed. Correctness doesn't depend on it, because
        // allocations are uninitialised by contract. So `touched_bytes` keeps its value and
        // the next reset tries again.
        std.posix.madvise(start, touched_end - keep_bytes, std.posix.MADV.DONTNEED) catch return;
        self.touched_bytes = keep_bytes;
    }

    /// `std.mem.Allocator` view, for std containers (e.g. `std.MultiArrayList` for the SoA IR).
    /// `free` is a no-op and `resize`/`remap` only shrink: memory comes back only via `reset`,
    /// so a growing container uses ≤ 2× its final size (geometric growth). Pre-size when you can.
    pub fn allocator(self: *BoundedArena) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = vtableAlloc,
        .resize = vtableResize,
        .remap = vtableRemap,
        .free = std.mem.Allocator.noFree,
    };

    fn vtableAlloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        _ = ret_addr;
        const self: *BoundedArena = @ptrCast(@alignCast(context));
        const bytes = self.alloc(len, alignment) catch return null;
        return bytes.ptr;
    }

    fn vtableResize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        _ = .{ context, alignment, ret_addr };
        return new_len <= memory.len;
    }

    fn vtableRemap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        _ = .{ context, alignment, ret_addr };
        return if (new_len <= memory.len) memory.ptr else null;
    }
};

const testing = std.testing;

test "init reserves whole pages and commits nothing" {
    var arena = try BoundedArena.init(1 << 30); // 1 GiB of address space, ~0 bytes of RSS.
    defer arena.deinit();
    try testing.expectEqual(@as(usize, 1 << 30), arena.capacityBytes());
    try testing.expectEqual(@as(usize, 0), arena.usedBytes());

    var small = try BoundedArena.init(1);
    defer small.deinit();
    try testing.expectEqual(std.heap.pageSize(), small.capacityBytes());
}

test "alloc returns aligned, disjoint, writable memory" {
    var arena = try BoundedArena.init(64 * 1024);
    defer arena.deinit();
    const a = try arena.alloc(1, .@"1");
    const b = try arena.alloc(8, .@"64");
    const c = try arena.alloc(3, .@"16");
    try testing.expectEqual(@as(usize, 1), a.len);
    try testing.expectEqual(@as(usize, 8), b.len);
    try testing.expectEqual(@as(usize, 3), c.len);
    try testing.expect(std.mem.Alignment.@"64".check(@intFromPtr(b.ptr)));
    try testing.expect(std.mem.Alignment.@"16".check(@intFromPtr(c.ptr)));
    try testing.expect(assert_mod.isDisjoint(a, b) and assert_mod.isDisjoint(b, c));
    @memset(a, 0x11);
    @memset(b, 0x22);
    @memset(c, 0x33);
    try testing.expectEqual(@as(u8, 0x11), a[0]);
    try testing.expectEqual(@as(u8, 0x22), b[7]);
    try testing.expect(arena.usedBytes() >= 1 + 8 + 3);
}

test "exact fit succeeds, one byte more is ArenaCapacity, failure changes nothing" {
    var arena = try BoundedArena.init(std.heap.pageSize());
    defer arena.deinit();
    const all = try arena.alloc(arena.capacityBytes(), .@"1");
    try testing.expectEqual(arena.capacityBytes(), all.len);
    try testing.expectError(error.ArenaCapacity, arena.alloc(1, .@"1"));
    try testing.expectEqual(arena.capacityBytes(), arena.usedBytes());
    // A zero-sized allocation at the very end still fits.
    const empty = try arena.alloc(0, .@"1");
    try testing.expectEqual(@as(usize, 0), empty.len);
}

test "huge sizes and alignment padding fail instead of wrapping" {
    var arena = try BoundedArena.init(std.heap.pageSize());
    defer arena.deinit();
    try testing.expectError(error.ArenaCapacity, arena.alloc(std.math.maxInt(usize), .@"1"));
    try testing.expectError(error.ArenaCapacity, arena.alloc(arena.capacityBytes() + 1, .@"1"));
    _ = try arena.alloc(1, .@"1");
    try testing.expectError(error.ArenaCapacity, arena.alloc(std.math.maxInt(usize), .@"1"));
    try testing.expectError(error.ArenaCapacity, arena.alloc(std.math.maxInt(usize) - 1, .@"64"));
    try testing.expectEqual(@as(usize, 1), arena.usedBytes());
    // Padding alone can overflow the capacity: fill to one byte short of the end, then ask for
    // a single 64-aligned byte. The aligned start lands exactly on the end, so it can't fit.
    _ = try arena.alloc(arena.capacityBytes() - 2, .@"1");
    try testing.expectError(error.ArenaCapacity, arena.alloc(1, .@"64"));
    try testing.expectEqual(arena.capacityBytes() - 1, arena.usedBytes());
}

test "alignments above the page size align the address, not the offset" {
    const page_bytes = std.heap.pageSize();
    const big_bytes = 64 * 1024;
    if (page_bytes >= big_bytes) return error.SkipZigTest;
    // Place the arena so its base is page aligned but ≡ one page (mod 64 KiB). Then aligning the
    // offset would give a misaligned address on every run, not just when ASLR is unlucky.
    var reservation = try BoundedArena.init(4 << 20);
    defer reservation.deinit();
    const reservation_base = @intFromPtr(reservation.memory.ptr);
    const skew_bytes = (big_bytes - reservation_base % big_bytes + page_bytes) % big_bytes;
    var arena: BoundedArena = .{ // a view into `reservation`: no deinit of its own
        .memory = @alignCast(reservation.memory[skew_bytes..][0 .. 1 << 20]),
        .used_bytes = 0,
        .touched_bytes = 0,
    };
    const base = @intFromPtr(arena.memory.ptr);
    try testing.expectEqual(page_bytes, base % big_bytes);

    _ = try arena.alloc(1, .@"1");
    const big: std.mem.Alignment = .fromByteUnits(big_bytes);
    const bytes = try arena.alloc(16, big);
    // The next 64 KiB boundary is 60 KiB in. Aligning the offset would have said 64 KiB.
    try testing.expectEqual(base + big_bytes - page_bytes, @intFromPtr(bytes.ptr));
    @memset(bytes, 0x44);

    // Alignments whose next multiple lies beyond the arena fail cleanly, even the largest one
    // (this also exercises the "can't overflow" argument in `alloc`).
    const used_bytes = arena.usedBytes();
    try testing.expectError(error.ArenaCapacity, arena.alloc(1, .fromByteUnits(@as(usize, 1) << 62)));
    try testing.expectError(error.ArenaCapacity, arena.alloc(0, .fromByteUnits(@as(usize, 1) << 63)));
    try testing.expectEqual(used_bytes, arena.usedBytes());
}

test "random allocation sequences keep every invariant" {
    var arena = try BoundedArena.init(256 * 1024);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0x6d6472); // fixed seed: reproducible
    const random = prng.random();
    var previous_end: usize = @intFromPtr(arena.memory.ptr);
    var allocations: u32 = 0;
    while (true) {
        const size_bytes = random.uintLessThan(usize, 4096);
        const alignment: std.mem.Alignment = .fromByteUnits(@as(usize, 1) << random.uintLessThan(u6, 7)); // 1..64
        const bytes = arena.alloc(size_bytes, alignment) catch break;
        const start = @intFromPtr(bytes.ptr);
        try testing.expectEqual(size_bytes, bytes.len);
        try testing.expect(alignment.check(start));
        try testing.expect(start >= previous_end); // bump order, no overlap
        try testing.expect(start + bytes.len <= @intFromPtr(arena.memory.ptr) + arena.capacityBytes());
        previous_end = start + bytes.len;
        allocations += 1;
    }
    try testing.expect(allocations > 64);
}

test "reset reuses retained memory at the same address" {
    var arena = try BoundedArena.init(64 * 1024);
    defer arena.deinit();
    const first = try arena.alloc(100, .@"8");
    arena.reset(std.math.maxInt(usize)); // retain everything
    try testing.expectEqual(@as(usize, 0), arena.usedBytes());
    const second = try arena.alloc(100, .@"8");
    try testing.expectEqual(first.ptr, second.ptr);
}

test "reset decommits touched pages above retain_bytes (they read back as zero)" {
    const page_bytes = std.heap.pageSize();
    var arena = try BoundedArena.init(8 * page_bytes);
    defer arena.deinit();
    const bytes = try arena.alloc(4 * page_bytes, .@"1");
    @memset(bytes, 0xaa);
    arena.reset(page_bytes); // keep page 0, hand pages 1..3 back to the OS
    try testing.expectEqual(page_bytes, arena.touched_bytes);
    const again = try arena.alloc(4 * page_bytes, .@"1");
    try testing.expectEqual(@as(u8, 0xaa), again[0]); // retained: old contents
    try testing.expectEqual(@as(u8, 0), again[page_bytes]); // decommitted: zero-filled
    try testing.expectEqual(@as(u8, 0), again[4 * page_bytes - 1]);
}

test "allocSlice and create are typed, aligned, and overflow-safe" {
    var arena = try BoundedArena.init(64 * 1024);
    defer arena.deinit();
    _ = try arena.alloc(1, .@"1"); // misalign the bump offset on purpose
    const words = try arena.allocSlice(u64, 10);
    try testing.expectEqual(@as(usize, 10), words.len);
    const point = try arena.create(struct { x: f32, y: f32 });
    point.* = .{ .x = 1, .y = 2 };
    try testing.expectEqual(@as(f32, 2), point.y);
    try testing.expectError(error.ArenaCapacity, arena.allocSlice(u64, std.math.maxInt(usize) / 4));
}

test "allocator() backs std containers; exhaustion is OutOfMemory" {
    var arena = try BoundedArena.init(64 * 1024);
    defer arena.deinit();
    const gpa = arena.allocator();
    var list: std.ArrayList(u32) = .empty;
    for (0..1000) |i| try list.append(gpa, @intCast(i));
    try testing.expectEqual(@as(u32, 999), list.items[999]);
    list.deinit(gpa); // free is a no-op: memory is reclaimed only by reset()
    try testing.expectError(error.OutOfMemory, gpa.alloc(u8, 1 << 20));
}
