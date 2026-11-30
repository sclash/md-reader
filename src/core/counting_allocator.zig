//! Wraps an allocator and counts the calls that may take memory (alloc, resize, remap), so a
//! hot path can assert it made none: `const before = counting.count; …; assert(counting.count == before)`.
//! AGENTS.md: zero allocations in the frame loop. C libraries' internal mallocs are not seen
//! (the flagged exception); bump allocations from a `BoundedArena` are not allocations.
const std = @import("std");

pub const CountingAllocator = struct {
    backing: std.mem.Allocator,
    count: u64 = 0,

    pub fn init(backing: std.mem.Allocator) CountingAllocator {
        return .{ .backing = backing };
    }

    pub fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        self.count += 1;
        return self.backing.vtable.alloc(self.backing.ptr, len, alignment, ret_addr);
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        self.count += 1;
        return self.backing.vtable.resize(self.backing.ptr, memory, alignment, new_len, ret_addr);
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        self.count += 1;
        return self.backing.vtable.remap(self.backing.ptr, memory, alignment, new_len, ret_addr);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        self.backing.vtable.free(self.backing.ptr, memory, alignment, ret_addr);
    }
};

test CountingAllocator {
    var counting: CountingAllocator = .init(std.testing.allocator);
    const gpa = counting.allocator();
    const bytes = try gpa.alloc(u8, 10);
    try std.testing.expectEqual(@as(u64, 1), counting.count);
    gpa.free(bytes);
    try std.testing.expectEqual(@as(u64, 1), counting.count); // Freeing takes nothing.
}
