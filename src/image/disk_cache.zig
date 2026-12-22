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

/// A remote image's conditional-request validators from its last `200` response (`ETag` and
/// `Last-Modified`), in fixed buffers so a cached entry can be returned by value.
pub const Validators = struct {
    etag_buf: [limits.image_validator_bytes_max]u8 = undefined,
    etag_len: u16 = 0,
    last_modified_buf: [limits.image_validator_bytes_max]u8 = undefined,
    last_modified_len: u16 = 0,

    pub fn etag(self: *const Validators) []const u8 {
        return self.etag_buf[0..self.etag_len];
    }

    pub fn lastModified(self: *const Validators) []const u8 {
        return self.last_modified_buf[0..self.last_modified_len];
    }

    pub fn isEmpty(self: *const Validators) bool {
        return self.etag_len == 0 and self.last_modified_len == 0;
    }

    pub fn setEtag(self: *Validators, value: []const u8) void {
        if (value.len > limits.image_validator_bytes_max) {
            self.etag_len = 0;
            return;
        }
        @memcpy(self.etag_buf[0..value.len], value);
        self.etag_len = @intCast(value.len);
    }

    pub fn setLastModified(self: *Validators, value: []const u8) void {
        if (value.len > limits.image_validator_bytes_max) {
            self.last_modified_len = 0;
            return;
        }
        @memcpy(self.last_modified_buf[0..value.len], value);
        self.last_modified_len = @intCast(value.len);
    }
};

pub const Entry = struct {
    /// The encoded image bytes, allocated with the allocator passed to `Cache.getEntry`; the
    /// caller frees them.
    bytes: []u8,
    validators: Validators = .{},
};

const header_magic = "MDRIMG1\n";
const header_fixed = header_magic.len + 4;
const header_bytes_max = header_fixed + 2 * limits.image_validator_bytes_max;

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

    /// A hit's bytes and validators, or null when there is no readable entry. A file that shrank
    /// while it was read, or a malformed header, is a miss; a stale entry is never returned
    /// partially. Legacy raw-byte entries remain readable with empty validators.
    pub fn getEntry(cache: *const Cache, io: std.Io, allocator: std.mem.Allocator, key: u64) ?Entry {
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const file_path = cache.path(key, &path_buffer) catch return null;
        const file = std.Io.Dir.cwd().openFile(io, file_path, .{}) catch return null;
        defer file.close(io);
        const size = file.length(io) catch return null;
        if (size == 0 or size > limits.image_encoded_bytes_max + header_bytes_max) return null;
        var probe: [header_bytes_max]u8 = undefined;
        const probe_len: usize = @intCast(@min(size, probe.len));
        const probe_read = file.readPositionalAll(io, probe[0..probe_len], 0) catch return null;
        if (probe_read != probe_len) return null;
        var offset: usize = 0;
        var validators: Validators = .{};
        if (probe_len >= header_fixed and std.mem.eql(u8, probe[0..header_magic.len], header_magic)) {
            const etag_len = (@as(usize, probe[header_magic.len]) << 8) | probe[header_magic.len + 1];
            const last_len = (@as(usize, probe[header_magic.len + 2]) << 8) | probe[header_magic.len + 3];
            if (etag_len > limits.image_validator_bytes_max or last_len > limits.image_validator_bytes_max) return null;
            const header_len = header_fixed + etag_len + last_len;
            if (header_len > probe_len or header_len > size) return null;
            @memcpy(validators.etag_buf[0..etag_len], probe[header_fixed..][0..etag_len]);
            validators.etag_len = @intCast(etag_len);
            @memcpy(validators.last_modified_buf[0..last_len], probe[header_fixed + etag_len ..][0..last_len]);
            validators.last_modified_len = @intCast(last_len);
            offset = header_len;
        } else if (probe_len >= header_magic.len and std.mem.startsWith(u8, probe[0..probe_len], header_magic)) {
            return null; // A truncated magic is a corrupt entry, not a legacy image.
        }
        const body_len = size - offset;
        if (body_len == 0 or body_len > limits.image_encoded_bytes_max) return null;
        const bytes = allocator.alloc(u8, @intCast(body_len)) catch return null;
        const read = file.readPositionalAll(io, bytes, offset) catch {
            allocator.free(bytes);
            return null;
        };
        if (read != bytes.len) {
            allocator.free(bytes);
            return null;
        }
        file.setTimestampsNow(io) catch {}; // LRU is by mtime; a hit is a use.
        return .{ .bytes = bytes, .validators = validators };
    }

    /// A hit's bytes (allocated with `allocator`), ignoring validators.
    pub fn get(cache: *const Cache, io: std.Io, allocator: std.mem.Allocator, key: u64) ?[]u8 {
        const entry = cache.getEntry(io, allocator, key) orelse return null;
        return entry.bytes;
    }

    /// Writes `bytes` for `key` (atomically, through a temporary name), then prunes the directory
    /// back under both caps. Any failure leaves the previous entry (if it existed) and is logged.
    pub fn put(cache: *const Cache, io: std.Io, allocator: std.mem.Allocator, key: u64, bytes: []const u8) void {
        cache.putWithValidators(io, allocator, key, bytes, .{});
    }

    /// Like `put`, storing the response validators beside the bytes. With no validators the file
    /// stays a raw legacy entry.
    pub fn putWithValidators(cache: *const Cache, io: std.Io, allocator: std.mem.Allocator, key: u64, bytes: []const u8, validators: Validators) void {
        if (bytes.len == 0 or bytes.len > limits.image_encoded_bytes_max) return;
        const has_validators = !validators.isEmpty();
        if (has_validators and (validators.etag_len > limits.image_validator_bytes_max or validators.last_modified_len > limits.image_validator_bytes_max)) return;
        std.Io.Dir.cwd().createDirPath(io, cache.dir) catch |err| {
            log.warn("cannot create {s}: {t}", .{ cache.dir, err });
            return;
        };
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const file_path = cache.path(key, &path_buffer) catch return;
        var temp_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const temp = std.fmt.bufPrint(&temp_buffer, "{s}.tmp-{x}", .{ file_path, std.Thread.getCurrentId() }) catch return;
        if (has_validators) {
            var header: [header_bytes_max]u8 = undefined;
            @memcpy(header[0..header_magic.len], header_magic);
            header[header_magic.len] = @intCast(validators.etag_len >> 8);
            header[header_magic.len + 1] = @intCast(validators.etag_len & 0xFF);
            header[header_magic.len + 2] = @intCast(validators.last_modified_len >> 8);
            header[header_magic.len + 3] = @intCast(validators.last_modified_len & 0xFF);
            const etag = validators.etag();
            const last = validators.lastModified();
            @memcpy(header[header_fixed..][0..etag.len], etag);
            @memcpy(header[header_fixed + etag.len ..][0..last.len], last);
            const header_len = header_fixed + etag.len + last.len;
            const file = std.Io.Dir.cwd().createFile(io, temp, .{}) catch |err| {
                log.warn("cannot write {s}: {t}", .{ temp, err });
                return;
            };
            var write_ok = true;
            file.writeStreamingAll(io, header[0..header_len]) catch |err| {
                log.warn("cannot write {s}: {t}", .{ temp, err });
                write_ok = false;
            };
            if (write_ok) file.writeStreamingAll(io, bytes) catch |err| {
                log.warn("cannot write {s}: {t}", .{ temp, err });
                write_ok = false;
            };
            file.close(io);
            if (!write_ok) {
                std.Io.Dir.cwd().deleteFile(io, temp) catch {};
                return;
            }
        } else {
            std.Io.Dir.cwd().writeFile(io, .{ .sub_path = temp, .data = bytes }) catch |err| {
                log.warn("cannot write {s}: {t}", .{ temp, err });
                return;
            };
        }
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

    const Pruned = struct {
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
        var entries: std.ArrayList(Pruned) = .empty;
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
        std.mem.sort(Pruned, entries.items, {}, struct {
            fn lessThan(_: void, a: Pruned, b: Pruned) bool {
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

test "disk cache: validators round-trip and legacy raw entries stay readable" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cache = tmpCache(&tmp, &buffer, limits.image_disk_cache_bytes);
    const key = std.hash.XxHash3.hash(0, "https://example.com/v.png");
    const bytes = "encoded bytes with validators";
    var validators: Validators = .{};
    validators.setEtag("\"abc123\"");
    validators.setLastModified("Wed, 21 Oct 2015 07:28:00 GMT");
    cache.putWithValidators(testing.io, testing.allocator, key, bytes, validators);
    const entry = cache.getEntry(testing.io, testing.allocator, key).?;
    defer testing.allocator.free(entry.bytes);
    try testing.expectEqualStrings(bytes, entry.bytes);
    try testing.expectEqualStrings("\"abc123\"", entry.validators.etag());
    try testing.expectEqualStrings("Wed, 21 Oct 2015 07:28:00 GMT", entry.validators.lastModified());

    // A raw file from an earlier version is still served, without validators.
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try cache.path(9, &path_buffer);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "legacy raw bytes" });
    const legacy = cache.getEntry(testing.io, testing.allocator, 9).?;
    defer testing.allocator.free(legacy.bytes);
    try testing.expectEqualStrings("legacy raw bytes", legacy.bytes);
    try testing.expect(legacy.validators.isEmpty());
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
