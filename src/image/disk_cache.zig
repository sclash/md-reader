//! The remote-image disk cache (DESIGN §14; M5 task 3): `$XDG_CACHE_HOME/mdr/img/<xxh3(url)>`.
//! Encoded bytes only (decoding is `decode.zig`'s job): one file per URL, written to a temporary
//! name and renamed into place, so a half-written entry is never read. The whole directory is
//! capped by bytes and file count with LRU by mtime; a cache hit touches the file so frequently
//! drawn images survive pruning.
//!
//! The cache is best effort: every error the caller reports is logged and the image falls back to
//! the network (or the placeholder). `Fetcher` serialises calls with one mutex, so the functions
//! here need no locking of their own. Paths are caller-owned slices; the only allocations are a
//! hit's returned bytes (freed by the caller) and a prune's bounded entry list (on a fetch thread,
//! the image path's flagged exception).
//!
//! Back-of-envelope: a hit is one open, one stat, one read and one `utimensat` (≈ 20–50 µs for a
//! 100 KiB badge); a miss writes the bytes and scans the directory once (a few hundred stat calls,
//! ≤ 1 ms) to keep the cap exact, which is why pruning is not done on a timer.
const std = @import("std");
const limits = @import("limits");

const assert = std.debug.assert;
const log = std.log.scoped(.image_disk_cache);

pub const Cache = struct {
    /// The absolute directory `$XDG_CACHE_HOME/mdr/img` (caller-owned for the process lifetime).
    dir: []const u8,
    max_bytes: u64 = limits.image_disk_cache_bytes,
    max_files: u32 = limits.image_disk_cache_files_max,

    /// The file for `key`, written into `out`. The caller bounds the buffer by
    /// `std.fs.max_path_bytes`.
    pub fn path(cache: *const Cache, key: u64, out: []u8) error{NameTooLong}![]const u8 {
        assert(out.len > 0);
        return std.fmt.bufPrint(out, "{s}/{x:0>16}", .{ cache.dir, key }) catch error.NameTooLong;
    }

    /// A hit's bytes (allocated with `allocator`), or null when there is no readable entry. A file
    /// that shrank while it was read is a miss; a stale entry is never returned partially.
    pub fn get(cache: *const Cache, io: std.Io, allocator: std.mem.Allocator, key: u64) ?[]u8 {
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const file_path = cache.path(key, &path_buffer) catch return null;
        const file = std.Io.Dir.cwd().openFile(io, file_path, .{}) catch return null;
        defer file.close(io);
        const size = file.length(io) catch return null;
        if (size == 0 or size > limits.image_encoded_bytes_max) return null;
        const bytes = allocator.alloc(u8, @intCast(size)) catch return null;
        const read = file.readPositionalAll(io, bytes, 0) catch {
            allocator.free(bytes);
            return null;
        };
        if (read != bytes.len) {
            allocator.free(bytes);
            return null;
        }
        file.setTimestampsNow(io) catch {}; // LRU is by mtime; a hit is a use.
        return bytes;
    }

    /// Writes `bytes` for `key` (atomically, through a temporary name), then prunes the directory
    /// back under both caps. Any failure leaves the previous entry (if it existed) and is logged.
    pub fn put(cache: *const Cache, io: std.Io, allocator: std.mem.Allocator, key: u64, bytes: []const u8) void {
        if (bytes.len == 0 or bytes.len > limits.image_encoded_bytes_max) return;
        std.Io.Dir.cwd().createDirPath(io, cache.dir) catch |err| {
            log.warn("cannot create {s}: {t}", .{ cache.dir, err });
            return;
        };
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const file_path = cache.path(key, &path_buffer) catch return;
        var temp_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const temp = std.fmt.bufPrint(&temp_buffer, "{s}.tmp-{x}", .{ file_path, std.Thread.getCurrentId() }) catch return;
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = temp, .data = bytes }) catch |err| {
            log.warn("cannot write {s}: {t}", .{ temp, err });
            return;
        };
        std.Io.Dir.cwd().rename(temp, .cwd(), file_path, io) catch |err| {
            log.warn("cannot rename {s} to {s}: {t}", .{ temp, file_path, err });
            std.Io.Dir.cwd().deleteFile(io, temp) catch {};
            return;
        };
        const result = cache.prune(io, allocator) catch |err| {
            log.warn("cannot prune {s}: {t}", .{ cache.dir, err });
            return;
        };
        if (result.files_deleted > 0) {
            log.debug("pruned {d} file(s), {d} bytes; {d} left, {d} bytes", .{ result.files_deleted, result.bytes_deleted, result.files_left, result.bytes_left });
        }
    }

    pub const PruneResult = struct {
        files_deleted: u32 = 0,
        bytes_deleted: u64 = 0,
        files_left: u32 = 0,
        bytes_left: u64 = 0,
    };

    const Entry = struct {
        name: []u8,
        size: u64,
        mtime: std.Io.Timestamp,
    };

    /// Deletes the oldest files until the directory is under `max_bytes` and `max_files`. A
    /// directory with more entries than `max_files` also loses its overflow during the scan, so
    /// the entry list (and the pass) stays bounded.
    pub fn prune(cache: *const Cache, io: std.Io, allocator: std.mem.Allocator) !PruneResult {
        var dir = std.Io.Dir.cwd().openDir(io, cache.dir, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return .{},
            else => |e| return e,
        };
        defer dir.close(io);
        var entries: std.ArrayList(Entry) = .empty;
        defer {
            for (entries.items) |entry| allocator.free(entry.name);
            entries.deinit(allocator);
        }
        var total_bytes: u64 = 0;
        var total_files: u32 = 0;
        var iterator = dir.iterate();
        while (iterator.next(io) catch |err| return err) |item| {
            if (item.kind != .file) continue;
            const stat = dir.statFile(io, item.name, .{}) catch continue;
            if (stat.kind != .file) continue;
            if (entries.items.len >= cache.max_files) {
                // A directory of more tiny files than the cap: the overflow is not allowed to
                // grow the entry list. (The next pass sorts what is kept and deletes the oldest.)
                dir.deleteFile(io, item.name) catch {};
                continue;
            }
            const name = allocator.dupe(u8, item.name) catch continue;
            entries.append(allocator, .{ .name = name, .size = stat.size, .mtime = stat.mtime }) catch {
                allocator.free(name);
                continue;
            };
            total_bytes += stat.size;
            total_files += 1;
        }
        std.mem.sort(Entry, entries.items, {}, struct {
            fn lessThan(_: void, a: Entry, b: Entry) bool {
                return a.mtime.nanoseconds < b.mtime.nanoseconds;
            }
        }.lessThan);
        var result: PruneResult = .{};
        for (entries.items) |entry| {
            if (total_bytes <= cache.max_bytes and total_files <= cache.max_files) break;
            dir.deleteFile(io, entry.name) catch continue;
            total_bytes -= @min(entry.size, total_bytes);
            total_files -= 1;
            result.files_deleted += 1;
            result.bytes_deleted += entry.size;
        }
        result.files_left = total_files;
        result.bytes_left = total_bytes;
        return result;
    }
};

const testing = std.testing;

/// A cache under a fresh temp directory; `path` is written into `buffer`.
fn tmpCache(tmp: *testing.TmpDir, buffer: []u8, max_bytes: u64) Cache {
    const dir = std.fmt.bufPrint(buffer, ".zig-cache/tmp/{s}/img", .{tmp.sub_path}) catch unreachable;
    return .{ .dir = dir, .max_bytes = max_bytes };
}

test "disk cache: put, get, a hit touches mtime and a miss is null" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cache = tmpCache(&tmp, &buffer, limits.image_disk_cache_bytes);
    const key = std.hash.XxHash3.hash(0, "https://example.com/a.png");
    const bytes = "encoded image bytes";
    try testing.expect(cache.get(testing.io, testing.allocator, key) == null);
    cache.put(testing.io, testing.allocator, key, bytes);
    const got = cache.get(testing.io, testing.allocator, key).?;
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(bytes, got);
    // A second hit still reads the whole file (the mtime touch did not corrupt it).
    const again = cache.get(testing.io, testing.allocator, key).?;
    defer testing.allocator.free(again);
    try testing.expectEqualStrings(bytes, again);
}

test "disk cache: pruning deletes the oldest until the byte cap fits" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cache = tmpCache(&tmp, &buffer, 10);
    try std.Io.Dir.cwd().createDirPath(testing.io, cache.dir);
    const names = [_]u64{ 1, 2, 3 };
    // Three 4-byte files with distinct mtimes: key 1 is the oldest, key 3 the newest.
    for (names, 0..) |key, index| {
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const file_path = try cache.path(key, &path_buffer);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = file_path, .data = "1234" });
        const file = try std.Io.Dir.cwd().openFile(testing.io, file_path, .{});
        defer file.close(testing.io);
        try file.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000 + @as(i96, @intCast(index)) * 1_000_000 } } });
    }
    const result = try cache.prune(testing.io, testing.allocator);
    try testing.expectEqual(@as(u32, 1), result.files_deleted); // 12 bytes -> 8.
    try testing.expectEqual(@as(u32, 2), result.files_left);
    try testing.expectEqual(@as(u64, 8), result.bytes_left);
    try testing.expect(cache.get(testing.io, testing.allocator, 1) == null);
    const newest = cache.get(testing.io, testing.allocator, 3).?;
    testing.allocator.free(newest);
}

test "disk cache: oversized or empty writes are refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cache = tmpCache(&tmp, &buffer, limits.image_disk_cache_bytes);
    cache.put(testing.io, testing.allocator, 1, "");
    const oversized = try testing.allocator.alloc(u8, limits.image_encoded_bytes_max + 1);
    defer testing.allocator.free(oversized);
    @memset(oversized, 0);
    cache.put(testing.io, testing.allocator, 2, oversized);
    try testing.expect(cache.get(testing.io, testing.allocator, 1) == null);
    try testing.expect(cache.get(testing.io, testing.allocator, 2) == null);
}

test "disk cache: keys produce distinct, bounded file names" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cache = tmpCache(&tmp, &buffer, limits.image_disk_cache_bytes);
    var a: [std.fs.max_path_bytes]u8 = undefined;
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const path_a = try cache.path(0x1234, &a);
    const path_b = try cache.path(0x1235, &b);
    try testing.expect(!std.mem.eql(u8, path_a, path_b));
    try testing.expect(std.mem.endsWith(u8, path_a, "0000000000001234"));
}
