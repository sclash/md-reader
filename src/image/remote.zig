//! Remote image fetch (DESIGN §14; M5 task 3): `std.http.Client` with the system CA bundle, the
//! image byte cap, a total 10 s budget and the disk cache. One fetcher is shared by the dedicated
//! fetch pool (the client is thread-safe; its CA bundle is scanned once, lazily, on the first
//! HTTPS request).
//!
//! A fetch runs as two concurrent `std.Io.Select` tasks: the request and a timer. If the timer
//! wins, cancelling the request unblocks DNS, connect, TLS or a body read at its next cancellation
//! point, so a server that accepts and never answers costs one fetch thread for the budget, never
//! forever. `limits.image_fetch_workers_max` (4) caps concurrent fetches.
//!
//! `:set remoteimages=off` flips `enabled`; a request already on the wire finishes (its bytes are
//! cached but not shown), and no new one starts. The caller (`image/jobs.zig`) maps errors to the
//! placeholder's "missing"/"undecodable" statuses.
//!
//! Back-of-envelope: a cache hit is one mutex, one open/read and an `utimensat` (≈ 20–50 µs for a
//! 100 KiB badge, on a fetch thread); a miss adds DNS/TLS/first-byte (50–300 ms on a warm
//! connection) and a bounded body copy. Nothing here runs on the UI thread.
const std = @import("std");
const limits = @import("limits");
const source = @import("source.zig");
const disk_cache = @import("disk_cache.zig");

const assert = std.debug.assert;

/// What the fetch reports to the image pipeline. A timeout and a network error both become the
/// placeholder's "missing" reason; bytes that are too large or undecodable become "undecodable".
pub const Error = error{
    Disabled,
    InvalidUrl,
    TooLarge,
    HttpStatus,
    Timeout,
    Network,
    OutOfMemory,
};

/// Sent with every request; DESIGN §14 allows no other identifying header. Keep the version in
/// step with `build.zig.zon` (M9's `--version` will replace the literal).
pub const user_agent = "mdr/0.0.0";

pub const Fetcher = struct {
    io: std.Io,
    /// Thread-safe by contract; `allocator` is `std.heap.smp_allocator`.
    client: std.http.Client,
    cache: ?disk_cache.Cache,
    /// Serialises the cache's reads/writes and its pruning scan (the network runs unlocked).
    disk_mutex: std.Io.Mutex = .init,
    enabled: std.atomic.Value(bool) = .init(true),
    timeout_ns: u64 = limits.image_fetch_timeout_ns,
    /// The encoded body's cap; production is `limits.image_encoded_bytes_max`, tests shrink it.
    body_max: u64 = limits.image_encoded_bytes_max,
    /// One-shot requests: no pooled connection outlives a job (and the tests' server, which closes
    /// after its reply, can't leave one half-open in the client).
    keep_alive: bool = false,

    pub fn init(io: std.Io, cache_dir: ?[]const u8) Fetcher {
        return .{
            .io = io,
            .client = .{ .allocator = std.heap.smp_allocator, .io = io },
            .cache = if (cache_dir) |dir| .{ .dir = dir } else null,
        };
    }

    /// Releases the HTTP client (no request may be in flight: the workers are joined first).
    pub fn deinit(fetcher: *Fetcher) void {
        fetcher.client.deinit();
        fetcher.* = undefined;
    }

    pub fn setEnabled(fetcher: *Fetcher, on: bool) void {
        fetcher.enabled.store(on, .release);
    }

    pub fn isEnabled(fetcher: *const Fetcher) bool {
        return fetcher.enabled.load(.acquire);
    }

    /// The encoded bytes of `href` (allocated with `allocator`), from the disk cache when
    /// possible, else one HTTP GET. A cached entry with validators is revalidated with
    /// `If-None-Match` / `If-Modified-Since`: `304` returns the cached bytes, `200` replaces the
    /// cache, and a network error or timeout falls back to the cached bytes (so an offline
    /// render still works). A cached entry without validators is returned directly.
    pub fn fetch(fetcher: *Fetcher, allocator: std.mem.Allocator, href: []const u8) Error![]u8 {
        if (!fetcher.isEnabled()) return error.Disabled;
        var normalized: [limits.image_url_bytes_max]u8 = undefined;
        const url = source.remoteUrl(href, &normalized) catch return error.InvalidUrl;
        const key = std.hash.XxHash3.hash(0, url);
        if (fetcher.cacheGetEntry(allocator, key)) |entry| {
            const cached = entry.bytes;
            if (entry.validators.isEmpty()) return cached;
            const result = fetcher.download(allocator, url, &entry.validators) catch |err| switch (err) {
                error.Timeout, error.Network => return cached,
                else => {
                    allocator.free(cached);
                    return err;
                },
            };
            if (result.not_modified) return cached;
            allocator.free(cached);
            fetcher.cachePut(key, result.bytes, result.validators);
            return result.bytes;
        }
        const result = try fetcher.download(allocator, url, null);
        assert(!result.not_modified);
        fetcher.cachePut(key, result.bytes, result.validators);
        return result.bytes;
    }

    fn cacheGetEntry(fetcher: *Fetcher, allocator: std.mem.Allocator, key: u64) ?disk_cache.Entry {
        const cache = if (fetcher.cache) |*cache| cache else return null;
        fetcher.disk_mutex.lockUncancelable(fetcher.io);
        defer fetcher.disk_mutex.unlock(fetcher.io);
        return cache.getEntry(fetcher.io, allocator, key);
    }

    fn cachePut(fetcher: *Fetcher, key: u64, bytes: []const u8, validators: disk_cache.Validators) void {
        const cache = if (fetcher.cache) |*cache| cache else return;
        fetcher.disk_mutex.lockUncancelable(fetcher.io);
        defer fetcher.disk_mutex.unlock(fetcher.io);
        cache.putWithValidators(fetcher.io, std.heap.smp_allocator, key, bytes, validators);
    }

    const Event = union(enum) {
        fetched: FetchError!void,
        timed_out: void,
    };
    const FetchError = Error;

    const Body = struct {
        allocator: std.mem.Allocator,
        list: std.ArrayList(u8) = .empty,
        limit: u64,
        failure: enum { none, too_large, out_of_memory } = .none,
        /// A writer buffer lets `std.Io.Reader.stream` write in chunks without a trailing
        /// unbuffered `writableSlice` fallback (the HTTP body reader uses that API). `drain`
        /// consumes this buffer first.
        buffer: [512]u8 = undefined,
        writer: std.Io.Writer = undefined,

        fn init(body: *Body, allocator: std.mem.Allocator, limit: u64) void {
            body.* = .{ .allocator = allocator, .limit = limit };
            body.writer = .{ .vtable = &.{ .drain = drain }, .buffer = &body.buffer };
        }

        fn deinit(body: *Body) void {
            body.list.deinit(body.allocator);
            body.list = .empty;
        }

        /// Hands the bytes to the caller; the body is left empty.
        fn take(body: *Body) ![]u8 {
            return body.list.toOwnedSlice(body.allocator);
        }

        fn append(body: *Body, bytes: []const u8) std.Io.Writer.Error!void {
            const projected = std.math.add(usize, body.list.items.len, bytes.len) catch {
                body.failure = .too_large;
                return error.WriteFailed;
            };
            if (projected > body.limit) {
                body.failure = .too_large;
                return error.WriteFailed;
            }
            body.list.appendSlice(body.allocator, bytes) catch {
                body.failure = .out_of_memory;
                return error.WriteFailed;
            };
        }

        fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const body: *Body = @alignCast(@fieldParentPtr("writer", w));
            // The writer's own buffer is logically written first.
            if (w.end != 0) {
                defer w.end = 0;
                try body.append(w.buffer[0..w.end]);
            }
            if (data.len == 0) return 0;
            var added: usize = 0;
            for (data[0 .. data.len - 1]) |slice| {
                added = std.math.add(usize, added, slice.len) catch {
                    body.failure = .too_large;
                    return error.WriteFailed;
                };
            }
            const pattern = data[data.len - 1];
            const repeated = std.math.mul(usize, pattern.len, splat) catch {
                body.failure = .too_large;
                return error.WriteFailed;
            };
            added = std.math.add(usize, added, repeated) catch {
                body.failure = .too_large;
                return error.WriteFailed;
            };
            const projected = std.math.add(usize, body.list.items.len, added) catch {
                body.failure = .too_large;
                return error.WriteFailed;
            };
            if (projected > body.limit) {
                body.failure = .too_large;
                return error.WriteFailed;
            }
            for (data[0 .. data.len - 1]) |slice| try body.append(slice);
            var left = splat;
            while (left > 0) : (left -= 1) try body.append(pattern);
            return added;
        }
    };

    const Context = struct {
        fetcher: *Fetcher,
        url: []const u8,
        body: *Body,
        /// Sent as conditional headers (empty on the first fetch).
        validators: disk_cache.Validators = .{},
        /// The final `200` response's validators.
        response_validators: disk_cache.Validators = .{},
        not_modified: bool = false,
    };

    const Downloaded = struct {
        bytes: []u8 = &.{},
        validators: disk_cache.Validators = .{},
        not_modified: bool = false,
    };

    fn download(fetcher: *Fetcher, allocator: std.mem.Allocator, url: []const u8, validators: ?*const disk_cache.Validators) Error!Downloaded {
        var body: Body = undefined;
        body.init(allocator, fetcher.body_max);
        defer body.deinit();
        var context: Context = .{
            .fetcher = fetcher,
            .url = url,
            .body = &body,
            .validators = if (validators) |v| v.* else .{},
        };
        var results: [2]Event = undefined;
        var select: std.Io.Select(Event) = .init(fetcher.io, &results);
        select.async(.fetched, fetchTask, .{&context});
        select.async(.timed_out, timerTask, .{ fetcher.io, fetcher.timeout_ns });
        const first = select.await() catch return error.Network;
        var outcome: Error!void = error.Timeout;
        switch (first) {
            .fetched => |result| {
                outcome = result;
                _ = select.cancel(); // The timer.
            },
            .timed_out => {
                // Cancelling the request unblocks it at its next cancellation point; the loop
                // collects a request that finished in the race.
                while (select.cancel()) |late| switch (late) {
                    .fetched => |result| result catch {},
                    .timed_out => {},
                };
            },
        }
        try outcome;
        if (context.not_modified) return .{ .not_modified = true };
        const bytes = body.take() catch return error.OutOfMemory;
        return .{ .bytes = bytes, .validators = context.response_validators };
    }

    fn fetchTask(context: *Context) FetchError!void {
        const fetcher = context.fetcher;
        const uri = std.Uri.parse(context.url) catch return error.InvalidUrl;
        var extra: [3]std.http.Header = undefined;
        var extra_count: usize = 0;
        extra[extra_count] = .{ .name = "Accept", .value = "image/*" };
        extra_count += 1;
        const etag = context.validators.etag();
        if (etag.len > 0) {
            extra[extra_count] = .{ .name = "If-None-Match", .value = etag };
            extra_count += 1;
        }
        const last_modified = context.validators.lastModified();
        if (last_modified.len > 0) {
            extra[extra_count] = .{ .name = "If-Modified-Since", .value = last_modified };
            extra_count += 1;
        }
        var req = fetcher.client.request(.GET, uri, .{
            .redirect_behavior = .init(limits.image_fetch_redirects_max),
            .headers = .{ .user_agent = .{ .override = user_agent } },
            .extra_headers = extra[0..extra_count],
            .keep_alive = fetcher.keep_alive,
        }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled, error.Timeout => error.Timeout,
            error.UnsupportedUriScheme, error.UriMissingHost, error.InvalidHostName => error.InvalidUrl,
            else => error.Network,
        };
        defer req.deinit();
        req.sendBodiless() catch return error.Network;
        var redirect_buffer: [8 * 1024]u8 = undefined;
        var response = req.receiveHead(&redirect_buffer) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled, error.Timeout => error.Timeout,
            error.UnsupportedUriScheme, error.UriMissingHost => error.InvalidUrl,
            else => error.Network,
        };
        const status = response.head.status;
        if (!context.validators.isEmpty() and status == .not_modified) {
            // A 304 has no body; the cached bytes stay valid.
            context.not_modified = true;
            return;
        }
        if (status != .ok) return error.HttpStatus;
        captureValidators(response.head, &context.response_validators);
        const decompress_buffer: []u8 = switch (response.head.content_encoding) {
            .identity => &.{},
            .zstd => fetcher.client.allocator.alloc(u8, std.compress.zstd.default_window_len) catch return error.OutOfMemory,
            .deflate, .gzip => fetcher.client.allocator.alloc(u8, std.compress.flate.max_window_len) catch return error.OutOfMemory,
            .compress => return error.Network,
        };
        defer if (decompress_buffer.len != 0) fetcher.client.allocator.free(decompress_buffer);
        var transfer_buffer: [64]u8 = undefined;
        var decompress: std.http.Decompress = undefined;
        const reader = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);
        _ = reader.streamRemaining(&context.body.writer) catch |err| switch (err) {
            error.ReadFailed => return error.Network,
            else => return bodyFailure(context.body),
        };
        context.body.writer.flush() catch return bodyFailure(context.body);
    }

    fn bodyFailure(body: *const Body) Error {
        return switch (body.failure) {
            .too_large => error.TooLarge,
            .out_of_memory => error.OutOfMemory,
            .none => error.Network,
        };
    }

    fn captureValidators(head: std.http.Client.Response.Head, out: *disk_cache.Validators) void {
        var it = head.iterateHeaders();
        while (it.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "etag") and out.etag_len == 0) {
                out.setEtag(header.value);
            } else if (std.ascii.eqlIgnoreCase(header.name, "last-modified") and out.last_modified_len == 0) {
                out.setLastModified(header.value);
            }
        }
    }

    fn timerTask(io: std.Io, timeout_ns: u64) void {
        io.sleep(.{ .nanoseconds = @intCast(timeout_ns) }, .awake) catch {};
    }
};

const testing = std.testing;

/// A local HTTP server for the tests: one listener, up to two sequential requests. Not part of
/// the app's path; no test ever touches the network.
const TestServer = struct {
    io: std.Io,
    listener: std.Io.net.Server,
    thread: ?std.Thread = null,
    stop: std.atomic.Value(bool) = .init(false),

    fn start(io: std.Io) !TestServer {
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        return .{ .io = io, .listener = try address.listen(io, .{ .mode = .stream, .reuse_address = true }) };
    }

    fn port(server: *const TestServer) u16 {
        return server.listener.socket.address.getPort();
    }

    /// Serves each (head, body) pair in order, then returns. `hang` reads the request and holds
    /// the connection until `stop` is set (the timeout test's unresponsive server). `require`
    /// lists substrings that must appear in the request line/headers (else a 400 is sent), so a
    /// test can assert conditional headers were sent.
    const Reply = struct { head: []const u8, body: []const u8 = "", require: []const []const u8 = &.{} };

    fn serve(server: *TestServer, replies: []const Reply, hang: bool) void {
        replies: for (replies) |reply| {
            const stream = server.listener.accept(server.io) catch return;
            defer stream.close(server.io);
            var request_buffer: [8192]u8 = undefined;
            const request = readRequest(server.io, stream, &request_buffer);
            if (hang) {
                while (!server.stop.load(.acquire)) server.io.sleep(.{ .nanoseconds = 5 * std.time.ns_per_ms }, .awake) catch return;
                return;
            }
            for (reply.require) |needed| {
                if (std.mem.indexOf(u8, request, needed) == null) {
                    writeAll(server.io, stream, "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                    continue :replies;
                }
            }
            writeAll(server.io, stream, reply.head);
            writeAll(server.io, stream, reply.body);
        }
    }

    fn spawn(server: *TestServer, replies: []const Reply, hang: bool) !void {
        server.thread = try std.Thread.spawn(.{}, serve, .{ server, replies, hang });
    }

    fn deinit(server: *TestServer) void {
        server.stop.store(true, .release);
        server.listener.deinit(server.io); // Unblocks an accept the client never made.
        if (server.thread) |thread| thread.join();
        server.thread = null;
    }
};

fn readRequest(io: std.Io, stream: std.Io.net.Stream, buffer: []u8) []const u8 {
    var len: usize = 0;
    while (len < buffer.len) {
        var iov = [_][]u8{buffer[len..]};
        const count = stream.read(io, &iov) catch return buffer[0..len];
        if (count == 0) return buffer[0..len];
        len += count;
        if (std.mem.indexOf(u8, buffer[0..len], "\r\n\r\n") != null) return buffer[0..len];
    }
    return buffer[0..len];
}

fn writeAll(io: std.Io, stream: std.Io.net.Stream, bytes: []const u8) void {
    if (bytes.len == 0) return;
    var buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    writer.interface.writeAll(bytes) catch return;
    writer.interface.flush() catch return;
}

/// A 1×1 opaque black PNG, the same image the `m5-images` fixture carries.
const png_1x1 = [_]u8{
    137, 80, 78, 71,  13, 10,  26,  10,  0,   0,   0,   13,
    73,  72, 68, 82,  0,  0,   0,   1,   0,   0,   0,   1,
    8,   6,  0,  0,   0,  31,  21,  196, 137, 0,   0,   0,
    13,  73, 68, 65,  84, 120, 218, 99,  252, 207, 192, 80,
    15,  0,  5,  131, 2,  127, 148, 111, 180, 89,  0,   0,
    0,   0,  73, 69,  78, 68,  174, 66,  96,  130,
};

fn responseHead(buffer: []u8, status: []const u8, content_length: usize, extra: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "HTTP/1.1 {s}\r\nContent-Length: {d}\r\n{s}Connection: close\r\n\r\n", .{ status, content_length, extra });
}

fn urlFor(buffer: []u8, port: u16, path: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "http://127.0.0.1:{d}{s}", .{ port, path });
}

test "remote: a local server's bytes, then a disk-cache hit with the server gone" {
    var server = try TestServer.start(testing.io);
    var head_buffer: [256]u8 = undefined;
    const head = try responseHead(&head_buffer, "200 OK", png_1x1.len, "");
    var replies = [_]TestServer.Reply{.{ .head = head, .body = &png_1x1 }};
    try server.spawn(&replies, false);
    var url_buffer: [128]u8 = undefined;
    const url = try urlFor(&url_buffer, server.port(), "/badge.png");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cache_dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}/img", .{tmp.sub_path});
    var fetcher = Fetcher.init(testing.io, cache_dir);
    defer fetcher.deinit();

    const first = try fetcher.fetch(testing.allocator, url);
    defer testing.allocator.free(first);
    try testing.expectEqualSlices(u8, &png_1x1, first);
    server.listener.deinit(testing.io); // Prove the second fetch never touches the network.
    server.thread.?.join();
    server.thread = null;

    const second = try fetcher.fetch(testing.allocator, url);
    defer testing.allocator.free(second);
    try testing.expectEqualSlices(u8, &png_1x1, second);
}

test "remote: redirects are followed and a non-200 is an error" {
    var server = try TestServer.start(testing.io);
    var redirect_buffer: [256]u8 = undefined;
    var ok_buffer: [256]u8 = undefined;
    const redirect = try responseHead(&redirect_buffer, "302 Found", 0, "Location: /second\r\n");
    const ok = try responseHead(&ok_buffer, "200 OK", png_1x1.len, "");
    var replies = [_]TestServer.Reply{
        .{ .head = redirect },
        .{ .head = ok, .body = &png_1x1 },
    };
    try server.spawn(&replies, false);
    var url_buffer: [128]u8 = undefined;
    const url = try urlFor(&url_buffer, server.port(), "/first");

    var fetcher = Fetcher.init(testing.io, null);
    defer fetcher.deinit();
    const bytes = try fetcher.fetch(testing.allocator, url);
    defer testing.allocator.free(bytes);
    try testing.expectEqualSlices(u8, &png_1x1, bytes);
    server.deinit();

    var second_server = try TestServer.start(testing.io);
    var second_head: [256]u8 = undefined;
    var missing = [_]TestServer.Reply{.{ .head = try responseHead(&second_head, "404 Not Found", 0, "") }};
    try second_server.spawn(&missing, false);
    const missing_url = try urlFor(&url_buffer, second_server.port(), "/gone");
    try testing.expectError(error.HttpStatus, fetcher.fetch(testing.allocator, missing_url));
    second_server.deinit();
}

test "remote: a body past the cap is refused before it is buffered whole" {
    const body: [64]u8 = @splat('x');
    var server = try TestServer.start(testing.io);
    var head_buffer: [256]u8 = undefined;
    var replies = [_]TestServer.Reply{.{ .head = try responseHead(&head_buffer, "200 OK", body.len, ""), .body = &body }};
    try server.spawn(&replies, false);
    var url_buffer: [128]u8 = undefined;
    const url = try urlFor(&url_buffer, server.port(), "/big");
    var fetcher = Fetcher.init(testing.io, null);
    defer fetcher.deinit();
    fetcher.body_max = 16;
    try testing.expectError(error.TooLarge, fetcher.fetch(testing.allocator, url));
    server.deinit();
}

test "remote: a server that accepts and never answers hits the timeout" {
    var server = try TestServer.start(testing.io);
    var replies = [_]TestServer.Reply{.{ .head = "" }};
    try server.spawn(&replies, true);
    var url_buffer: [128]u8 = undefined;
    const url = try urlFor(&url_buffer, server.port(), "/hang");
    var fetcher = Fetcher.init(testing.io, null);
    defer fetcher.deinit();
    fetcher.timeout_ns = 150 * std.time.ns_per_ms;
    const start = std.Io.Timestamp.now(testing.io, .awake);
    try testing.expectError(error.Timeout, fetcher.fetch(testing.allocator, url));
    const elapsed = start.durationTo(std.Io.Timestamp.now(testing.io, .awake));
    try testing.expect(elapsed.nanoseconds < 2 * std.time.ns_per_s);
    server.deinit();
}

test "remote: ETag/Last-Modified revalidation sends conditionals, takes 304, replaces on 200 and falls back offline" {
    const updated = "updated encoded bytes";
    const validators = "ETag: \"v1\"\r\nLast-Modified: Wed, 21 Oct 2015 07:28:00 GMT\r\n";
    var first_head: [512]u8 = undefined;
    var not_modified_head: [256]u8 = undefined;
    var updated_head: [512]u8 = undefined;
    const first_reply = try responseHead(&first_head, "200 OK", png_1x1.len, validators);
    const not_modified = try responseHead(&not_modified_head, "304 Not Modified", 0, "");
    const updated_reply = try responseHead(&updated_head, "200 OK", updated.len, "ETag: \"v2\"\r\n");
    var replies = [_]TestServer.Reply{
        .{ .head = first_reply, .body = &png_1x1 },
        .{
            .head = not_modified,
            .require = &.{
                "If-None-Match: \"v1\"",
                "If-Modified-Since: Wed, 21 Oct 2015 07:28:00 GMT",
            },
        },
        .{
            .head = updated_reply,
            .body = updated,
            .require = &.{ "If-None-Match: \"v1\"" },
        },
    };
    var active = try TestServer.start(testing.io);
    try active.spawn(&replies, false);
    var url_buffer: [128]u8 = undefined;
    const url = try urlFor(&url_buffer, active.port(), "/badge.png");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cache_dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}/img", .{tmp.sub_path});
    var fetcher = Fetcher.init(testing.io, cache_dir);
    defer fetcher.deinit();

    const first = try fetcher.fetch(testing.allocator, url);
    defer testing.allocator.free(first);
    try testing.expectEqualSlices(u8, &png_1x1, first);

    const second = try fetcher.fetch(testing.allocator, url);
    defer testing.allocator.free(second);
    try testing.expectEqualSlices(u8, &png_1x1, second);

    const third = try fetcher.fetch(testing.allocator, url);
    defer testing.allocator.free(third);
    try testing.expectEqualStrings(updated, third);

    active.deinit(); // Server gone: a revalidation failure uses the cached bytes.
    const offline = try fetcher.fetch(testing.allocator, url);
    defer testing.allocator.free(offline);
    try testing.expectEqualStrings(updated, offline);
}

test "remote: disabled, malformed and unsupported sources never touch the network" {
    var fetcher = Fetcher.init(testing.io, null);
    defer fetcher.deinit();
    fetcher.setEnabled(false);
    try testing.expectError(error.Disabled, fetcher.fetch(testing.allocator, "https://example.com/a.png"));
    fetcher.setEnabled(true);
    try testing.expectError(error.InvalidUrl, fetcher.fetch(testing.allocator, "logo.png"));
    try testing.expectError(error.InvalidUrl, fetcher.fetch(testing.allocator, "https://exa mple.com/a.png"));
    try testing.expectError(error.InvalidUrl, fetcher.fetch(testing.allocator, "ftp://example.com/a.png"));
}
