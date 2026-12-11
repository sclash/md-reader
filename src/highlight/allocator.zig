//! The bounded allocator for the vendored tree-sitter runtime (DESIGN §3, §11, ADR-073).
//!
//! `ts_set_allocator` takes process-global callbacks with no context pointer, so they read the
//! calling thread's arena from a thread-local set by `enter`/`leave`. Each worker parses on its
//! own thread with its own `BoundedArena`; the arena is reset between parses, never freed block
//! by block. Every block carries a 16-byte header holding its size (realloc needs the old size;
//! the arena has no per-allocation free), and the user pointer stays 16-aligned (≥ max_align_t).
//!
//! Fault model:
//! - an exhausted arena cannot return null: tree-sitter writes through most allocation results
//!   (`ts_parser_new`, the subtree pool), so a null would crash. When a `JmpScope` is armed the
//!   callback `longjmp`s back to the caller's `setjmp`, which turns it into an explicit error;
//!   without one (direct callback tests) it returns null. Every allocating tree-sitter call must
//!   run inside `enter`/`JmpScope.arm` exactly as cmark's allocating calls do (ADR-023).
//! - a call on a thread that never called `enter` is a bug: in Debug it asserts; in release it
//!   returns null. `install` runs before any worker, and every worker enters before its first
//!   parse.
//! - `free` is a no-op: the arena reclaims whole on `reset` after the parser and tree are gone.
//!   A long-lived parser therefore grows its worker's arena until `reset`; the app owns that
//!   lifecycle (M6 task 3).
const std = @import("std");
const c = @import("c_ts");
const core = @import("core");
const limits = @import("limits");

const BoundedArena = core.BoundedArena;

/// 8 bytes of size + 8 of padding: the user pointer stays 16-aligned, which is what
/// tree-sitter's `Subtree`, `TSParser` and `TSQuery` allocations expect.
const header_bytes = 16;

threadlocal var current_arena: ?*BoundedArena = null;
threadlocal var current_jmp: ?*JmpBuf = null;

var installed: bool = false;

/// Points the runtime's allocator at the callbacks below. Idempotent; call once at startup,
/// before any worker thread exists and before the first tree-sitter call.
pub fn install() void {
    if (installed) return;
    c.ts_set_allocator(cMalloc, cCalloc, cRealloc, cFree);
    installed = true;
}

/// Debug-only visibility for tests and startup assertions.
pub fn isInstalled() bool {
    return installed;
}

/// Makes `arena` the allocation target of this thread. One parse per thread at a time.
pub fn enter(arena: *BoundedArena) void {
    assert(current_arena == null);
    current_arena = arena;
}

pub fn leave() void {
    assert(current_arena != null and current_jmp == null);
    current_arena = null;
}

fn assert(ok: bool) void {
    std.debug.assert(ok);
}

/// glibc's `jmp_buf` is 200 bytes on x86_64 and 320 on aarch64; 512 covers both. Linux-first
/// (AGENTS.md); revisit on a new libc. Same shape as `md.cmark.JmpBuf`.
pub const JmpBuf = extern struct { bytes: [512]u8 align(16) };
pub extern "c" fn setjmp(env: *JmpBuf) c_int;
extern "c" fn longjmp(env: *JmpBuf, val: c_int) noreturn;

/// An exhausted arena jumps back to the `setjmp` in the caller's own frame. `arm`/`end` only
/// manage the thread-local; **setjmp must be invoked directly in the frame that handles the
/// jump** (the C standard requires the setjmp frame to still be active). The caller registers
/// `defer scope.end()` before calling setjmp, so it runs on both paths. Nesting is a bug.
pub const JmpScope = struct {
    env: JmpBuf = undefined,

    pub fn arm(self: *JmpScope) void {
        assert(current_jmp == null);
        current_jmp = &self.env;
    }

    pub fn end(self: *JmpScope) void {
        assert(current_jmp == &self.env);
        current_jmp = null;
    }
};

fn cMalloc(size_bytes: usize) callconv(.c) ?*anyopaque {
    return allocBlock(size_bytes, false);
}

fn cCalloc(count: usize, size_bytes: usize) callconv(.c) ?*anyopaque {
    const total = std.math.mul(usize, count, size_bytes) catch return fail();
    return allocBlock(total, true);
}

/// Realloc in a bump arena: a shrink keeps the block, a grow allocates fresh and copies. The
/// old block stays dead until the arena is reset (no-op free), which is why a worker resets
/// between parses rather than between allocations.
fn cRealloc(ptr: ?*anyopaque, new_size: usize) callconv(.c) ?*anyopaque {
    const old: [*]u8 = @ptrCast(ptr orelse return allocBlock(new_size, false));
    if (new_size == 0) return ptr; // C allows either; keeping the block is the safe choice.
    const header: *const usize = @ptrCast(@alignCast(old - header_bytes));
    const old_size = header.*;
    if (new_size <= old_size) return ptr;
    const new: [*]u8 = @ptrCast(allocBlock(new_size, false) orelse return null);
    @memcpy(new[0..old_size], old[0..old_size]);
    return new;
}

/// The arena reclaims whole on reset; tree-sitter's frees are no-ops. Reads no thread-local, so
/// it is safe to call after `leave` (e.g. `ts_parser_delete` after the arena's parse).
fn cFree(_: ?*anyopaque) callconv(.c) void {}

/// Allocation failure: under a jump scope, jump back to it — tree-sitter would crash on a null
/// result. With no scope (direct callback tests), return null.
fn fail() ?*anyopaque {
    if (current_jmp) |env| longjmp(env, 1);
    return null;
}

/// On failure the arena is unchanged (`BoundedArena`'s contract). Returns the user pointer, past
/// the size header.
fn allocBlock(size_bytes: usize, zero: bool) ?*anyopaque {
    const arena = current_arena orelse {
        assert(false); // Proven by the app: enter() precedes every allocating call.
        return null;
    };
    const total = std.math.add(usize, size_bytes, header_bytes) catch return fail();
    const bytes = arena.alloc(total, .@"16") catch return fail();
    const header: *usize = @ptrCast(@alignCast(bytes[0..@sizeOf(usize)].ptr));
    header.* = size_bytes;
    const user: *anyopaque = @ptrCast(bytes[header_bytes..].ptr);
    if (zero) @memset(bytes[header_bytes..], 0);
    return user;
}

const testing = std.testing;

test "allocator: calloc zeroes, realloc copies, free is a no-op" {
    install();
    var arena: BoundedArena = try .init(64 * 1024);
    defer arena.deinit();
    enter(&arena);
    defer leave();

    const first: [*]u8 = @ptrCast(cCalloc(16, 4) orelse return error.OutOfMemory);
    var zeros: [64]u8 = undefined;
    @memset(&zeros, 0);
    try testing.expectEqualSlices(u8, &zeros, first[0..64]);
    @memset(first[0..64], 0xAB);
    const grown: [*]u8 = @ptrCast(cRealloc(first, 256) orelse return error.OutOfMemory);
    var expected: [64]u8 = undefined;
    @memset(&expected, 0xAB);
    try testing.expectEqualSlices(u8, &expected, grown[0..64]);
    cFree(grown);
    try testing.expect(arena.usedBytes() > 64);
}

test "allocator: exhaustion without a jump scope returns null and leaves the arena unchanged" {
    install();
    var arena: BoundedArena = try .init(4 * 1024);
    defer arena.deinit();
    enter(&arena);
    defer leave();

    const before = arena.usedBytes();
    try testing.expect(cMalloc(1024 * 1024) == null);
    try testing.expectEqual(before, arena.usedBytes());
}

test "allocator: exhaustion longjmps to the armed scope" {
    install();
    var arena: BoundedArena = try .init(4 * 1024);
    defer arena.deinit();
    var scope: JmpScope = .{};
    enter(&arena);
    defer leave();
    scope.arm();
    defer scope.end();

    if (setjmp(&scope.env) == 0) {
        _ = cMalloc(1024 * 1024);
        return error.ExpectedJump;
    }
    try testing.expect(arena.usedBytes() <= arena.capacityBytes());
}

test "allocator: a parser is allocated from and freed by the arena" {
    install();
    var arena: BoundedArena = try .init(limits.grammar_arena_bytes);
    defer arena.deinit();
    enter(&arena);
    defer leave();

    const parser = c.ts_parser_new() orelse return error.OutOfMemory;
    try testing.expect(arena.usedBytes() > 0);
    c.ts_parser_delete(parser);
    try testing.expect(arena.usedBytes() > 0); // free is a no-op; reset reclaims.
}
