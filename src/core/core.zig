//! Core building blocks shared by every subsystem: assertions, bounded arenas, fixed rings,
//! tracing. Pure data structures: no I/O except through an explicit `io`, no policy.
pub const assert = @import("assert.zig");
pub const BoundedArena = @import("bounded_arena.zig").BoundedArena;
pub const CountingAllocator = @import("counting_allocator.zig").CountingAllocator;
pub const ring = @import("ring.zig");
pub const trace = @import("trace.zig");

test {
    _ = assert;
    _ = @import("bounded_arena.zig");
    _ = @import("counting_allocator.zig");
    _ = ring;
    _ = trace;
}
