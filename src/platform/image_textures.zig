//! The GPU-side image texture LRU (DESIGN §7/§14; M5 task 1c). One instance per GPU device,
//! shared by every window's quad renderer: all windows sample the same image from the same
//! texture. `image/cache.zig` supplies the fixed-slot weighted LRU; this module owns the SDL_GPU
//! textures and the deferred release that keeps a texture alive while frames in flight may still
//! sample it.
//!
//! Fault model: creation failure logs SDL's message and leaves the caller's placeholder in place
//! (`error.GpuTexture`); an image larger than `limits.gpu_texture_bytes` is `error.TooLarge`.
//! Eviction never frees a texture immediately. It goes into a fixed ring and is released
//! `limits.image_texture_grace_frames` frames later; when the ring is full the manager waits for
//! the GPU and releases everything (explicit shed policy: a stall, never unbounded growth).
//!
//! Back-of-envelope: 512 slot records ≈ 32 B = 16 KiB, no allocation after init. Creating a
//! texture costs the driver's first-texture set-up once (≈ 14 ms measured) and ≈ 50–200 µs for a
//! 1 MP texture afterwards; the upload itself is the CPU copy (4 B a pixel) and a DMA.
const std = @import("std");
const c = @import("c_sdl");
const limits = @import("limits");
const image = @import("image");
const quad = @import("quad.zig");
const sdl = @import("sdl.zig");

const assert = std.debug.assert;
const log = std.log.scoped(.image_textures);

pub const Error = error{ GpuTexture, TooLarge };

/// What the LRU holds: the SDL texture and the size the cache budget charges it.
const Value = struct {
    texture: *c.SDL_GPUTexture,
    owner: *ImageTextures,
    width: u32,
    height: u32,

    pub fn bytes(value: *const Value) u64 {
        return @as(u64, value.width) * value.height * 4;
    }

    pub fn deinit(value: *Value, allocator: std.mem.Allocator) void {
        _ = allocator; // The cache's allocator frees no GPU objects.
        value.owner.retire(value.texture);
    }
};

const Cache = image.cache.Cache(Value, limits.image_cache_entries_max);

/// A fixed FIFO of values retired at a frame number (M5 task 1c). The frame difference is
/// unsigned, so it stays right across the counter's wrap. Pure, so the deferred-release policy is
/// unit-tested without a GPU.
pub fn ReleaseQueue(comptime T: type, comptime capacity: u32) type {
    if (!std.math.isPowerOfTwo(capacity)) @compileError("release queue capacity must be a power of two");
    return struct {
        const Self = @This();
        const Entry = struct { value: T, frame: u32 };

        entries: [capacity]Entry = undefined,
        head: u32 = 0,
        len: u32 = 0,

        /// False when full: the caller decides the shed policy.
        pub fn push(queue: *Self, value: T, frame: u32) bool {
            if (queue.len == capacity) return false;
            queue.entries[(queue.head + queue.len) & (capacity - 1)] = .{ .value = value, .frame = frame };
            queue.len += 1;
            return true;
        }

        /// The oldest value once `frame` is at least `grace` frames past its retirement, else null.
        pub fn popExpired(queue: *Self, frame: u32, grace: u32) ?T {
            if (queue.len == 0) return null;
            const entry = queue.entries[queue.head & (capacity - 1)];
            if (frame -% entry.frame < grace) return null;
            queue.head +%= 1;
            queue.len -= 1;
            return entry.value;
        }

        /// The oldest value, whatever its age.
        pub fn pop(queue: *Self) ?T {
            if (queue.len == 0) return null;
            const entry = queue.entries[queue.head & (capacity - 1)];
            queue.head +%= 1;
            queue.len -= 1;
            return entry.value;
        }

        pub fn count(queue: *const Self) u32 {
            return queue.len;
        }
    };
}

pub const ImageTextures = struct {
    device: *c.SDL_GPUDevice,
    cache: Cache,
    /// Retired textures not released yet, oldest first.
    releases: ReleaseQueue(*c.SDL_GPUTexture, limits.image_texture_releases_max) = .{},
    /// The frame number, bumped by `beginFrame` before each recorded frame.
    frame: u32 = 0,
    shutting_down: bool = false,

    pub fn init(device: *c.SDL_GPUDevice) ImageTextures {
        return .{
            .device = device,
            .cache = Cache.init(std.heap.smp_allocator, limits.gpu_texture_bytes),
        };
    }

    /// Releases every texture, including ones a frame in flight could still sample: the device is
    /// about to go, so the GPU is drained first.
    pub fn deinit(textures: *ImageTextures) void {
        textures.shutting_down = true;
        if (!c.SDL_WaitForGPUIdle(textures.device)) sdl.logError("SDL_WaitForGPUIdle");
        textures.cache.deinit(); // Each value's deinit releases its texture at once now.
        textures.releaseAll();
        textures.* = undefined;
    }

    /// The texture for `key`, marked most recently used, or null.
    pub fn get(textures: *ImageTextures, key: u64) ?*quad.Texture {
        const value = textures.cache.get(key) orelse return null;
        return @ptrCast(value.texture);
    }

    /// Drops `key` (e.g. its file changed on disk, M5 task 5). The texture is retired like an
    /// eviction: frames already in flight may still sample it until the grace period passes.
    pub fn remove(textures: *ImageTextures, key: u64) void {
        textures.cache.remove(key);
    }

    /// The texture for `key`, created (zero-initialized on the GPU) if missing. A texture that
    /// came back is the caller's to upload in this frame's copy pass; `get` after the upload
    /// finds it.
    pub fn ensure(textures: *ImageTextures, key: u64, width: u32, height: u32) Error!*quad.Texture {
        assert(width > 0 and height > 0);
        if (textures.get(key)) |existing| return existing;
        const bytes = @as(u64, width) * height * 4;
        if (bytes > textures.cache.budget_bytes) return error.TooLarge;
        textures.drain();
        var info = std.mem.zeroes(c.SDL_GPUTextureCreateInfo);
        info.type = c.SDL_GPU_TEXTURETYPE_2D;
        info.format = c.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM;
        info.usage = c.SDL_GPU_TEXTUREUSAGE_SAMPLER;
        info.width = width;
        info.height = height;
        info.layer_count_or_depth = 1;
        info.num_levels = 1;
        info.sample_count = c.SDL_GPU_SAMPLECOUNT_1;
        const texture = c.SDL_CreateGPUTexture(textures.device, &info) orelse {
            sdl.logError("SDL_CreateGPUTexture");
            return error.GpuTexture;
        };
        errdefer c.SDL_ReleaseGPUTexture(textures.device, texture); // Not sampled yet: immediate is safe.
        _ = textures.cache.put(key, .{ .texture = texture, .owner = textures, .width = width, .height = height }) catch |err| switch (err) {
            error.TooLarge => return error.TooLarge,
        };
        return @ptrCast(texture);
    }

    /// Bumps the frame number and releases the textures older than the grace period.
    pub fn beginFrame(textures: *ImageTextures) void {
        textures.frame +%= 1;
        textures.drain();
    }

    fn retire(textures: *ImageTextures, texture: *c.SDL_GPUTexture) void {
        if (textures.shutting_down) {
            c.SDL_ReleaseGPUTexture(textures.device, texture);
            return;
        }
        if (!textures.releases.push(texture, textures.frame)) {
            // Explicit shed policy for a queue that three frames of 1 024-image churn can't fill:
            // one GPU-idle wait releases everything (a stall, but bounded memory).
            log.warn("deferred texture releases are full ({d}); waiting for the GPU", .{limits.image_texture_releases_max});
            if (!c.SDL_WaitForGPUIdle(textures.device)) sdl.logError("SDL_WaitForGPUIdle");
            textures.releaseAll();
            const pushed = textures.releases.push(texture, textures.frame);
            assert(pushed);
        }
    }

    fn drain(textures: *ImageTextures) void {
        while (textures.releases.popExpired(textures.frame, limits.image_texture_grace_frames)) |texture| {
            c.SDL_ReleaseGPUTexture(textures.device, texture);
        }
    }

    fn releaseAll(textures: *ImageTextures) void {
        while (textures.releases.pop()) |texture| c.SDL_ReleaseGPUTexture(textures.device, texture);
    }
};

test "the release queue holds its capacity and drains only after the grace frames" {
    var queue: ReleaseQueue(u32, 4) = .{};
    try std.testing.expect(queue.push(10, 0));
    try std.testing.expect(queue.push(11, 1));
    try std.testing.expect(queue.push(12, 2));
    try std.testing.expect(queue.push(13, 3));
    try std.testing.expect(!queue.push(14, 4)); // Full: the caller must shed.
    // At frame 4 the 3-frame grace has passed for frames 0 and 1 only.
    try std.testing.expectEqual(@as(?u32, 10), queue.popExpired(4, 3));
    try std.testing.expectEqual(@as(?u32, 11), queue.popExpired(4, 3));
    try std.testing.expectEqual(@as(?u32, null), queue.popExpired(4, 3));
    try std.testing.expectEqual(@as(?u32, 12), queue.popExpired(5, 3));
    try std.testing.expectEqual(@as(?u32, 13), queue.popExpired(6, 3));
    try std.testing.expectEqual(@as(?u32, null), queue.pop());
    try std.testing.expectEqual(@as(u32, 0), queue.count());
    // The frame counter wraps; the unsigned difference still orders the entries.
    var wrapped: ReleaseQueue(u32, 4) = .{};
    try std.testing.expect(wrapped.push(7, std.math.maxInt(u32) - 1));
    try std.testing.expectEqual(@as(?u32, 7), wrapped.popExpired(1, 3));
}

test "the production release queue covers a full cache clear" {
    try std.testing.expect(std.math.isPowerOfTwo(limits.image_texture_releases_max));
    try std.testing.expect(limits.image_texture_releases_max >= limits.image_cache_entries_max);
}
