//! Assertions: documentation that runs. Aim for ~2 per function (AGENTS.md).
//!
//! `assert` is checked in Debug and ReleaseSafe. In ReleaseFast/ReleaseSmall it becomes an
//! optimizer hint (`unreachable`), so it must never have side effects.
const std = @import("std");

pub const assert = std.debug.assert;

/// Compile-time invariant with a message. Costs nothing at runtime in any build mode.
pub inline fn comptimeAssert(comptime ok: bool, comptime message: []const u8) void {
    if (!ok) @compileError(message);
}

/// `n` is a power of two: the precondition of every mask-indexed ring.
pub fn isPowerOfTwo(n: anytype) bool {
    return n != 0 and (n & (n - 1)) == 0;
}

/// `address` is a multiple of `alignment_bytes` (itself a power of two).
pub fn isAligned(address: usize, alignment_bytes: usize) bool {
    assert(isPowerOfTwo(alignment_bytes));
    return address & (alignment_bytes - 1) == 0;
}

/// The two byte ranges do not overlap (precondition of `@memcpy`).
pub fn isDisjoint(a: []const u8, b: []const u8) bool {
    const a_start = @intFromPtr(a.ptr);
    const b_start = @intFromPtr(b.ptr);
    return a_start + a.len <= b_start or b_start + b.len <= a_start;
}

test isPowerOfTwo {
    try std.testing.expect(isPowerOfTwo(@as(u32, 1)));
    try std.testing.expect(isPowerOfTwo(@as(u64, 4096)));
    try std.testing.expect(!isPowerOfTwo(@as(u32, 0)));
    try std.testing.expect(!isPowerOfTwo(@as(u32, 96)));
}

test isAligned {
    try std.testing.expect(isAligned(0, 8));
    try std.testing.expect(isAligned(4096, 4096));
    try std.testing.expect(!isAligned(4097, 2));
}

test isDisjoint {
    var buffer: [16]u8 = undefined;
    try std.testing.expect(isDisjoint(buffer[0..8], buffer[8..16]));
    try std.testing.expect(!isDisjoint(buffer[0..9], buffer[8..16]));
    try std.testing.expect(isDisjoint(buffer[0..0], buffer[0..16]));
}
