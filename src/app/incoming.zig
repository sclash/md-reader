//! IPC thread → workers: the newest text of every buffer an nvim client streams (DESIGN §8,
//! "Source of truth"; M3 task 5). One slot per buffer path, ≤ `limits.docs_max`, each a reserved
//! `doc_bytes_max` of address space whose pages are touched only as text arrives.
//!
//! Latest wins: a BUFFER frame overwrites its slot's text, and a job copies whatever the slot
//! holds when it starts, so a burst of keystrokes becomes one parse of the newest text (the
//! scheduler folds the requests, `scheduler.zig`). Nothing queues.
//!
//! Ownership: the IPC thread alone assigns and releases slots (path, owner); the per-slot
//! mutex guards the text against the worker that copies it out. A slot's `serial` changes on
//! every release, so a job aimed at a released (or reassigned) slot sees `error.Released`.
//!
//! Estimate (200 KiB buffer, measured with a scratch bench): copy in 3.8 µs + wyhash 9.8 µs on
//! the IPC thread, copy out 3.8 µs on the worker; the mutex is held only for the copies.
const std = @import("std");
const limits = @import("limits");
const core = @import("core");

const assert = std.debug.assert;

pub const SlotId = u16;

/// What a BUFFER put into a slot, for the UI: which slot (and which assignment of it) holds the
/// text, and the hash of that text (to tell an echo of the same text from an edit).
pub const Ticket = struct {
    slot: SlotId,
    serial: u32,
    hash: u64,
};

pub fn hash(text: []const u8) u64 {
    return std.hash.Wyhash.hash(0, text);
}

pub const Incoming = struct {
    io: std.Io,
    slots: [limits.docs_max]Slot,

    const Slot = struct {
        // IPC thread only.
        /// The client index that last streamed into the slot; null: the slot is free.
        owner: ?u32,
        path_len: u16,
        path_buffer: [limits.ipc_path_bytes_max]u8,
        // Guarded by `mutex`.
        mutex: std.Io.Mutex,
        arena: core.BoundedArena,
        text: []const u8,
        text_hash: u64,
        serial: u32,

        fn path(slot: *const Slot) []const u8 {
            return slot.path_buffer[0..slot.path_len];
        }
    };

    pub const InitError = core.BoundedArena.InitError;
    pub const PutError = error{
        /// `limits.docs_max` buffers are streamed already.
        TooManyBuffers,
        /// The text is longer than `limits.doc_bytes_max`.
        BufferTooLarge,
    };

    /// Reserves every slot's address space, in place (the mutexes must not move).
    pub fn init(incoming: *Incoming, io: std.Io) InitError!void {
        incoming.io = io;
        var reserved: u32 = 0;
        errdefer for (incoming.slots[0..reserved]) |*slot| slot.arena.deinit();
        for (&incoming.slots) |*slot| {
            slot.* = .{
                .owner = null,
                .path_len = 0,
                .path_buffer = undefined,
                .mutex = .init,
                .arena = try .init(limits.doc_bytes_max),
                .text = &.{},
                .text_hash = hash(""),
                .serial = 0,
            };
            reserved += 1;
        }
    }

    pub fn deinit(incoming: *Incoming) void {
        for (&incoming.slots) |*slot| slot.arena.deinit();
        incoming.* = undefined;
    }

    /// IPC thread: `text` is now the buffer at `path` (absolute, checked by `ipc_frame`), streamed
    /// by client `owner`. Takes the path's slot, or a free one.
    pub fn put(incoming: *Incoming, owner: u32, path: []const u8, text: []const u8) PutError!Ticket {
        assert(path.len > 0 and path.len <= limits.ipc_path_bytes_max);
        if (text.len > limits.doc_bytes_max) return error.BufferTooLarge;
        const id = incoming.find(path) orelse incoming.free() orelse return error.TooManyBuffers;
        const slot = &incoming.slots[id];
        if (slot.owner == null) {
            @memcpy(slot.path_buffer[0..path.len], path);
            slot.path_len = @intCast(path.len);
        }
        slot.owner = owner;
        const text_hash = hash(text);
        slot.mutex.lockUncancelable(incoming.io);
        defer slot.mutex.unlock(incoming.io);
        // Keeps the pages the previous text touched: the next keystroke's text is the same size.
        slot.arena.reset(slot.arena.usedBytes());
        const copy = slot.arena.allocSlice(u8, text.len) catch unreachable; // ≤ doc_bytes_max, the arena's capacity, checked above.
        @memcpy(copy, text);
        slot.text = copy;
        slot.text_hash = text_hash;
        return .{ .slot = id, .serial = slot.serial, .hash = text_hash };
    }

    /// IPC thread: the slot streaming `path`, if any.
    pub fn find(incoming: *const Incoming, path: []const u8) ?SlotId {
        for (&incoming.slots, 0..) |*slot, id| {
            if (slot.owner != null and std.mem.eql(u8, slot.path(), path)) return @intCast(id);
        }
        return null;
    }

    fn free(incoming: *const Incoming) ?SlotId {
        for (&incoming.slots, 0..) |*slot, id| if (slot.owner == null) return @intCast(id);
        return null;
    }

    /// IPC thread: the buffer was detached (CLOSE, or its client went away). A job aimed at the
    /// slot from now on gets `error.Released`; the touched pages go back to the OS.
    pub fn release(incoming: *Incoming, id: SlotId) void {
        const slot = &incoming.slots[id];
        assert(slot.owner != null);
        slot.owner = null;
        slot.mutex.lockUncancelable(incoming.io);
        defer slot.mutex.unlock(incoming.io);
        slot.serial +%= 1;
        slot.text = &.{};
        slot.text_hash = hash("");
        slot.arena.reset(limits.ipc_client_retain_bytes);
    }

    /// IPC thread: the path of a slot in use (valid until it is released).
    pub fn pathOf(incoming: *const Incoming, id: SlotId) []const u8 {
        assert(incoming.slots[id].owner != null);
        return incoming.slots[id].path();
    }

    /// IPC thread: the slot of client `owner` from `start` on, for releasing them all when it
    /// disconnects.
    pub fn nextOwnedBy(incoming: *const Incoming, owner: u32, start: SlotId) ?SlotId {
        for (incoming.slots[start..], start..) |*slot, id| if (slot.owner == owner) return @intCast(id);
        return null;
    }

    pub const Taken = struct { text: []const u8, hash: u64 };

    /// Worker: copies the slot's newest text into `arena` (the job's generation). The mutex is
    /// held for the copy only (≈ 4 µs at 200 KiB), never for the parse.
    pub fn take(incoming: *Incoming, id: SlotId, serial: u32, arena: *core.BoundedArena) error{ Released, ArenaCapacity }!Taken {
        const slot = &incoming.slots[id];
        slot.mutex.lockUncancelable(incoming.io);
        defer slot.mutex.unlock(incoming.io);
        if (slot.serial != serial) return error.Released;
        const copy = try arena.allocSlice(u8, slot.text.len);
        @memcpy(copy, slot.text);
        return .{ .text = copy, .hash = slot.text_hash };
    }
};

const testing = std.testing;

test "Incoming: latest wins per path, a released slot refuses its old jobs, owners are tracked" {
    const incoming = try testing.allocator.create(Incoming);
    defer testing.allocator.destroy(incoming);
    try incoming.init(testing.io);
    defer incoming.deinit();
    var arena: core.BoundedArena = try .init(1 << 20);
    defer arena.deinit();

    const first = try incoming.put(3, "/a.md", "one");
    const second = try incoming.put(3, "/a.md", "one two");
    try testing.expectEqual(first.slot, second.slot);
    try testing.expectEqual(first.serial, second.serial);
    try testing.expect(first.hash != second.hash);
    const other = try incoming.put(5, "/b.md", "b");
    try testing.expect(other.slot != first.slot);

    // A job launched for the first put copies the newest text.
    const taken = try incoming.take(first.slot, first.serial, &arena);
    try testing.expectEqualStrings("one two", taken.text);
    try testing.expectEqual(second.hash, taken.hash);
    try testing.expectEqualStrings("/a.md", incoming.pathOf(first.slot));
    try testing.expectEqual(@as(?SlotId, first.slot), incoming.nextOwnedBy(3, 0));
    try testing.expectEqual(@as(?SlotId, null), incoming.nextOwnedBy(3, first.slot + 1));

    incoming.release(first.slot);
    try testing.expectError(error.Released, incoming.take(first.slot, first.serial, &arena));
    try testing.expectEqual(@as(?SlotId, null), incoming.find("/a.md"));
    // The path comes back in a fresh assignment, which old tickets can't reach.
    const again = try incoming.put(4, "/a.md", "three");
    try testing.expect(again.serial != first.serial or again.slot != first.slot);
    try testing.expectEqualStrings("three", (try incoming.take(again.slot, again.serial, &arena)).text);
}

test "Incoming: limits are errors, not growth" {
    const incoming = try testing.allocator.create(Incoming);
    defer testing.allocator.destroy(incoming);
    try incoming.init(testing.io);
    defer incoming.deinit();
    var path: [16]u8 = undefined;
    for (0..limits.docs_max) |index| _ = try incoming.put(0, try std.fmt.bufPrint(&path, "/{d}.md", .{index}), "x");
    try testing.expectError(error.TooManyBuffers, incoming.put(0, "/one-more.md", "x"));
    // A path already streamed still updates.
    _ = try incoming.put(0, "/0.md", "y");
}
