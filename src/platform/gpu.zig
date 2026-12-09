//! SDL_GPU wrapper: one device for the whole process, one swapchain per claimed window (DESIGN §7).
//! This file and sdl.zig are the only ones that import `c_sdl`. The `src/render/` data plane
//! (M1) builds draw lists, and this file submits them, so render never sees an SDL type.
//!
//! Fault model: failing to create the device or claim a window is fatal at startup (no GPU, no
//! reader), and the SDL message is logged. An acquire that yields *no* swapchain texture (window
//! minimised or occluded) is not an error: the frame returns `.skipped` and the caller keeps the
//! frame dirty. A failed acquire or submit is `error.GpuFrame`.
const std = @import("std");
const c = @import("c_sdl");
const sdl = @import("sdl.zig");
const quad = @import("quad.zig");
const image_textures = @import("image_textures.zig");

const Window = sdl.Window;
pub const QuadRenderer = quad.QuadRenderer;
pub const Frame = quad.Frame;
pub const Page = quad.Page;
pub const Rect = quad.Rect;
pub const ImageUpload = quad.ImageUpload;
pub const ImageTextures = image_textures.ImageTextures;

/// GPU objects as they leave this file: opaque Zig types, so no `c_sdl` type is visible outside
/// the platform module. Only this file turns them back into SDL pointers (`sdlDevice`, …).
pub const Device = quad.Device;
pub const Texture = quad.Texture;
pub const TransferBuffer = quad.TransferBuffer;

pub const PresentMode = enum { vsync, mailbox };

pub const FrameResult = enum { presented, skipped };

/// When a presented frame's steps ended (CLOCK_MONOTONIC ns), for the app's per-version tracing
/// (ADR-043). `wait_gpu`: submit with a fence and wait for it, so `gpu_done_ns` is when the GPU
/// finished (the bench only: it stalls the CPU for the frame's GPU time).
pub const PresentTrace = struct {
    io: std.Io,
    wait_gpu: bool,
    acquired_ns: u64 = 0,
    submitted_ns: u64 = 0,
    gpu_done_ns: u64 = 0,
    /// `wait_gpu` only: of `submitted_ns` → `gpu_done_ns`, the time the GPU spent on this
    /// process's work (`ownGpuBusyNs` before the submit and after the fence); the rest was spent
    /// behind other clients' work on a shared GPU, or on the submit. 0 = unknown (the driver
    /// reports no engine time).
    gpu_busy_ns: u64 = 0,

    fn now(trace: *const PresentTrace) u64 {
        const timestamp = std.Io.Timestamp.now(trace.io, .awake);
        std.debug.assert(timestamp.nanoseconds >= 0);
        return @intCast(timestamp.nanoseconds);
    }
};

/// The GPU time this process has used so far (ns), from the kernel's per-client DRM statistics
/// (`/proc/self/fdinfo`, Linux "DRM client usage stats"): `drm-engine-render` (i915, xe) or
/// `drm-engine-gfx` (amdgpu), counted once per `drm-client-id` (several fds may share one client).
/// null if no fd reports either key. `MDR_TRACE=1` only (ADR-045): ≈ 20 small reads, no
/// allocation. A file that doesn't fit `buffer` is cut, and the keys sit near the top.
fn ownGpuBusyNs(io: std.Io) ?u64 {
    var dir = std.Io.Dir.openDirAbsolute(io, "/proc/self/fdinfo", .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var clients: [8]u64 = undefined;
    var client_count: usize = 0;
    var total_ns: ?u64 = null;
    var iterator = dir.iterate();
    var buffer: [4096]u8 = undefined;
    while (iterator.next(io) catch return total_ns) |entry| {
        const text = dir.readFile(io, entry.name, &buffer) catch continue;
        const client = fdinfoValue(text, "drm-client-id:") orelse continue;
        const busy_ns = fdinfoValue(text, "drm-engine-render:") orelse fdinfoValue(text, "drm-engine-gfx:") orelse continue;
        if (std.mem.indexOfScalar(u64, clients[0..client_count], client) != null) continue;
        if (client_count == clients.len) break; // More clients than any GPU device opens: stop counting.
        clients[client_count] = client;
        client_count += 1;
        total_ns = (total_ns orelse 0) + busy_ns;
    }
    return total_ns;
}

/// The number after `key` on its fdinfo line (`drm-engine-render:\t12345 ns`).
fn fdinfoValue(text: []const u8, key: []const u8) ?u64 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, key)) continue;
        var words = std.mem.tokenizeAny(u8, line[key.len..], " \t");
        return std.fmt.parseInt(u64, words.next() orelse return null, 10) catch null;
    }
    return null;
}

test "fdinfoValue reads a DRM usage line" {
    const text = "pos:\t0\nflags:\t02100002\ndrm-driver:\ti915\ndrm-client-id:\t41\ndrm-engine-render:\t9870654 ns\n";
    try std.testing.expectEqual(@as(?u64, 41), fdinfoValue(text, "drm-client-id:"));
    try std.testing.expectEqual(@as(?u64, 9870654), fdinfoValue(text, "drm-engine-render:"));
    try std.testing.expectEqual(@as(?u64, null), fdinfoValue(text, "drm-engine-gfx:"));
}

/// Per-window presentation state chosen when the window is claimed.
pub const Swapchain = struct {
    window: Window,
    present_mode: PresentMode,
    format: quad.TextureFormat,
};

pub const Gpu = struct {
    device: *Device,
    /// The process's image texture LRU (M5 task 1c): one GPU, one cache, every window's renderer
    /// samples it. Lives as long as the device.
    textures: *ImageTextures,

    /// Creates the Vulkan device. `debug_mode` turns on SDL's checks and, if `VK_LAYER_PATH`
    /// provides them, the Vulkan validation layers.
    pub fn create(debug_mode: bool) error{GpuDevice}!Gpu {
        const device = c.SDL_CreateGPUDevice(c.SDL_GPU_SHADERFORMAT_SPIRV, debug_mode, "vulkan") orelse {
            sdl.logError("SDL_CreateGPUDevice");
            return error.GpuDevice;
        };
        const textures = std.heap.smp_allocator.create(ImageTextures) catch {
            c.SDL_DestroyGPUDevice(device);
            return error.GpuDevice;
        };
        textures.* = .init(device);
        const gpu: Gpu = .{ .device = @ptrCast(device), .textures = textures };
        std.debug.assert(std.mem.eql(u8, gpu.driverName(), "vulkan")); // The only driver we asked for.
        return gpu;
    }

    pub fn destroy(gpu: Gpu) void {
        gpu.textures.deinit();
        std.heap.smp_allocator.destroy(gpu.textures);
        c.SDL_DestroyGPUDevice(gpu.sdlDevice());
    }

    pub fn imageTextures(gpu: Gpu) *ImageTextures {
        return gpu.textures;
    }

    pub fn driverName(gpu: Gpu) []const u8 {
        const name: ?[*:0]const u8 = c.SDL_GetGPUDeviceDriver(gpu.sdlDevice());
        return if (name) |n| std.mem.span(n) else "unknown";
    }

    /// Creates the window's swapchain: `SDR` (a UNORM image that stores sRGB-encoded values
    /// unchanged, so blending happens on encoded values, ADR-021; always supported), and
    /// `MAILBOX` when supported (else `VSYNC`, which is always available), as DESIGN §7 asks.
    pub fn claimWindow(gpu: Gpu, window: Window) error{GpuSwapchain}!Swapchain {
        const handle = handleOf(window);
        if (!c.SDL_ClaimWindowForGPUDevice(gpu.sdlDevice(), handle)) {
            sdl.logError("SDL_ClaimWindowForGPUDevice");
            return error.GpuSwapchain;
        }
        const mailbox = c.SDL_WindowSupportsGPUPresentMode(gpu.sdlDevice(), handle, c.SDL_GPU_PRESENTMODE_MAILBOX);
        const present: c.SDL_GPUPresentMode = if (mailbox) c.SDL_GPU_PRESENTMODE_MAILBOX else c.SDL_GPU_PRESENTMODE_VSYNC;
        if (!c.SDL_SetGPUSwapchainParameters(gpu.sdlDevice(), handle, c.SDL_GPU_SWAPCHAINCOMPOSITION_SDR, present)) {
            sdl.logError("SDL_SetGPUSwapchainParameters");
            c.SDL_ReleaseWindowFromGPUDevice(gpu.sdlDevice(), handle);
            return error.GpuSwapchain;
        }
        return .{
            .window = window,
            .present_mode = if (mailbox) .mailbox else .vsync,
            .format = @fromBackingInt(@intCast(c.SDL_GetGPUSwapchainTextureFormat(gpu.sdlDevice(), handle))),
        };
    }

    pub fn releaseWindow(gpu: Gpu, swapchain: Swapchain) void {
        c.SDL_ReleaseWindowFromGPUDevice(gpu.sdlDevice(), handleOf(swapchain.window));
    }

    /// The quad pipeline for a window's swapchain (`claimWindow` first).
    pub fn createWindowRenderer(gpu: Gpu, swapchain: Swapchain) error{GpuPipeline}!QuadRenderer {
        return QuadRenderer.create(gpu.device, swapchain.format);
    }

    /// The quad pipeline for offscreen targets (`createOffscreen`).
    pub fn createOffscreenRenderer(gpu: Gpu) error{GpuPipeline}!QuadRenderer {
        return QuadRenderer.create(gpu.device, @fromBackingInt(@intCast(Offscreen.format)));
    }

    /// Draws `frame` into the window and presents it. Blocks until a swapchain image is free,
    /// which bounds the frames in flight (SDL default 2).
    pub fn presentFrame(gpu: Gpu, swapchain: Swapchain, renderer: *QuadRenderer, frame: Frame, trace: ?*PresentTrace) error{GpuFrame}!FrameResult {
        const command_buffer = c.SDL_AcquireGPUCommandBuffer(gpu.sdlDevice()) orelse {
            sdl.logError("SDL_AcquireGPUCommandBuffer");
            return error.GpuFrame;
        };
        gpu.textures.beginFrame();
        var texture: ?*c.SDL_GPUTexture = null;
        var width_px: u32 = 0;
        var height_px: u32 = 0;
        const handle = handleOf(swapchain.window);
        if (!c.SDL_WaitAndAcquireGPUSwapchainTexture(command_buffer, handle, &texture, &width_px, &height_px)) {
            sdl.logError("SDL_WaitAndAcquireGPUSwapchainTexture");
            // No texture was acquired, so cancelling is allowed (and frees the buffer).
            _ = c.SDL_CancelGPUCommandBuffer(command_buffer);
            return error.GpuFrame;
        }
        const target = texture orelse {
            // Minimised or occluded. The atlas rectangles were taken from the pages, so upload them
            // anyway (a skipped upload would leave them missing on the GPU for good), then submit:
            // SDL's own examples submit the buffer in this case.
            const uploaded = renderer.uploadFrame(@ptrCast(command_buffer), frame);
            if (!c.SDL_SubmitGPUCommandBuffer(command_buffer)) sdl.logError("SDL_SubmitGPUCommandBuffer");
            try uploaded;
            return .skipped;
        };
        std.debug.assert(width_px > 0 and height_px > 0); // An acquired image always has a size.
        // Read before `acquired_ns`, so its cost (≈ 0.2 ms) falls in the vsync wait that
        // edit-to-photon leaves out; no work of ours runs on the GPU in between (ADR-045).
        const busy_before_ns: ?u64 = if (trace) |t| (if (t.wait_gpu) ownGpuBusyNs(t.io) else null) else null;
        if (trace) |t| t.acquired_ns = t.now();
        renderer.record(@ptrCast(command_buffer), @ptrCast(target), .{ .width_px = width_px, .height_px = height_px }, frame) catch |err| {
            // A swapchain texture was acquired, so the buffer can't be cancelled, only submitted.
            _ = c.SDL_SubmitGPUCommandBuffer(command_buffer);
            return err;
        };
        if (trace) |t| if (t.wait_gpu) {
            // `submitted_ns` ends the recording; the submit itself is timed with the wait.
            t.submitted_ns = t.now();
            try gpu.submitAndWait(command_buffer);
            t.gpu_done_ns = t.now();
            const busy_after_ns = ownGpuBusyNs(t.io);
            t.gpu_busy_ns = if (busy_before_ns != null and busy_after_ns != null) busy_after_ns.? -| busy_before_ns.? else 0;
            return .presented;
        };
        if (!c.SDL_SubmitGPUCommandBuffer(command_buffer)) {
            sdl.logError("SDL_SubmitGPUCommandBuffer");
            return error.GpuFrame;
        }
        if (trace) |t| t.submitted_ns = t.now();
        return .presented;
    }

    fn submitAndWait(gpu: Gpu, command_buffer: *c.SDL_GPUCommandBuffer) error{GpuFrame}!void {
        const fence = c.SDL_SubmitGPUCommandBufferAndAcquireFence(command_buffer) orelse {
            sdl.logError("SDL_SubmitGPUCommandBufferAndAcquireFence");
            return error.GpuFrame;
        };
        defer c.SDL_ReleaseGPUFence(gpu.sdlDevice(), fence);
        const fences = [_]?*c.SDL_GPUFence{fence};
        if (!c.SDL_WaitForGPUFences(gpu.sdlDevice(), true, &fences, fences.len)) {
            sdl.logError("SDL_WaitForGPUFences");
            return error.GpuFrame;
        }
    }

    pub fn createOffscreen(gpu: Gpu, size: sdl.SizePx) error{GpuOffscreen}!Offscreen {
        std.debug.assert(!size.isEmpty());
        const size_bytes = @as(u64, size.width_px) * size.height_px * Offscreen.bytes_per_pixel;
        std.debug.assert(size_bytes <= std.math.maxInt(u32)); // Transfer buffer sizes are u32.

        var texture_info = std.mem.zeroes(c.SDL_GPUTextureCreateInfo);
        texture_info.type = c.SDL_GPU_TEXTURETYPE_2D;
        texture_info.format = Offscreen.format;
        texture_info.usage = c.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET;
        texture_info.width = size.width_px;
        texture_info.height = size.height_px;
        texture_info.layer_count_or_depth = 1;
        texture_info.num_levels = 1;
        texture_info.sample_count = c.SDL_GPU_SAMPLECOUNT_1;
        const texture = c.SDL_CreateGPUTexture(gpu.sdlDevice(), &texture_info) orelse {
            sdl.logError("SDL_CreateGPUTexture");
            return error.GpuOffscreen;
        };
        var transfer_info = std.mem.zeroes(c.SDL_GPUTransferBufferCreateInfo);
        transfer_info.usage = c.SDL_GPU_TRANSFERBUFFERUSAGE_DOWNLOAD;
        transfer_info.size = @intCast(size_bytes);
        const download = c.SDL_CreateGPUTransferBuffer(gpu.sdlDevice(), &transfer_info) orelse {
            sdl.logError("SDL_CreateGPUTransferBuffer");
            c.SDL_ReleaseGPUTexture(gpu.sdlDevice(), texture);
            return error.GpuOffscreen;
        };
        return .{ .texture = @ptrCast(texture), .download = @ptrCast(download), .size = size };
    }

    pub fn destroyOffscreen(gpu: Gpu, offscreen: Offscreen) void {
        c.SDL_ReleaseGPUTransferBuffer(gpu.sdlDevice(), offscreen.sdlDownload());
        c.SDL_ReleaseGPUTexture(gpu.sdlDevice(), offscreen.sdlTexture());
    }

    /// Draws `frame` into the offscreen target, copies it into the download buffer, waits for
    /// the GPU and maps the buffer. Returns tightly packed RGBA8 rows, sRGB-encoded. The slice is
    /// valid until `unmapOffscreen`.
    pub fn renderAndRead(gpu: Gpu, offscreen: Offscreen, renderer: *QuadRenderer, frame: Frame) error{GpuFrame}![]const u8 {
        std.debug.assert(!offscreen.size.isEmpty());
        const command_buffer = c.SDL_AcquireGPUCommandBuffer(gpu.sdlDevice()) orelse {
            sdl.logError("SDL_AcquireGPUCommandBuffer");
            return error.GpuFrame;
        };
        gpu.textures.beginFrame();
        // No swapchain texture is involved, so cancelling on failure is allowed.
        renderer.record(@ptrCast(command_buffer), @ptrCast(offscreen.sdlTexture()), offscreen.size, frame) catch |err| {
            _ = c.SDL_CancelGPUCommandBuffer(command_buffer);
            return err;
        };

        const copy_pass = c.SDL_BeginGPUCopyPass(command_buffer) orelse {
            sdl.logError("SDL_BeginGPUCopyPass");
            _ = c.SDL_CancelGPUCommandBuffer(command_buffer);
            return error.GpuFrame;
        };
        var source = std.mem.zeroes(c.SDL_GPUTextureRegion);
        source.texture = offscreen.sdlTexture();
        source.w = offscreen.size.width_px;
        source.h = offscreen.size.height_px;
        source.d = 1;
        var destination = std.mem.zeroes(c.SDL_GPUTextureTransferInfo);
        destination.transfer_buffer = offscreen.sdlDownload();
        destination.pixels_per_row = offscreen.size.width_px;
        destination.rows_per_layer = offscreen.size.height_px;
        c.SDL_DownloadFromGPUTexture(copy_pass, &source, &destination);
        c.SDL_EndGPUCopyPass(copy_pass);
        try gpu.submitAndWait(command_buffer);
        const mapped: [*]const u8 = @ptrCast(c.SDL_MapGPUTransferBuffer(gpu.sdlDevice(), offscreen.sdlDownload(), false) orelse {
            sdl.logError("SDL_MapGPUTransferBuffer");
            return error.GpuFrame;
        });
        const rgba = mapped[0..offscreen.sizeBytes()];
        std.debug.assert(rgba.len == @as(usize, offscreen.size.width_px) * offscreen.size.height_px * 4);
        return rgba;
    }

    pub fn unmapOffscreen(gpu: Gpu, offscreen: Offscreen) void {
        c.SDL_UnmapGPUTransferBuffer(gpu.sdlDevice(), offscreen.sdlDownload());
    }

    /// Draws `frame` into the offscreen target and submits it without waiting or reading back:
    /// the same CPU work as `presentFrame` minus the swapchain acquire (the frame-CPU bench).
    pub fn drawOffscreen(gpu: Gpu, offscreen: Offscreen, renderer: *QuadRenderer, frame: Frame) error{GpuFrame}!void {
        std.debug.assert(!offscreen.size.isEmpty());
        const command_buffer = c.SDL_AcquireGPUCommandBuffer(gpu.sdlDevice()) orelse {
            sdl.logError("SDL_AcquireGPUCommandBuffer");
            return error.GpuFrame;
        };
        gpu.textures.beginFrame();
        renderer.record(@ptrCast(command_buffer), @ptrCast(offscreen.sdlTexture()), offscreen.size, frame) catch |err| {
            _ = c.SDL_CancelGPUCommandBuffer(command_buffer);
            return err;
        };
        if (!c.SDL_SubmitGPUCommandBuffer(command_buffer)) {
            sdl.logError("SDL_SubmitGPUCommandBuffer");
            return error.GpuFrame;
        }
    }

    /// Blocks until the GPU has finished everything submitted so far.
    pub fn waitIdle(gpu: Gpu) error{GpuFrame}!void {
        if (!c.SDL_WaitForGPUIdle(gpu.sdlDevice())) {
            sdl.logError("SDL_WaitForGPUIdle");
            return error.GpuFrame;
        }
    }

    fn sdlDevice(gpu: Gpu) *c.SDL_GPUDevice {
        return @ptrCast(gpu.device);
    }
};

/// An offscreen colour target plus a download buffer, for `--render-png` (DESIGN §7). It uses
/// the same sRGB encoding as a window's swapchain, so a headless frame equals an on-screen one.
pub const Offscreen = struct {
    texture: *Texture,
    download: *TransferBuffer,
    size: sdl.SizePx,

    pub const bytes_per_pixel = 4;
    const format = c.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM;

    /// Fits a u32: `createOffscreen` asserts it.
    pub fn sizeBytes(offscreen: Offscreen) u32 {
        return offscreen.size.width_px * offscreen.size.height_px * bytes_per_pixel;
    }

    fn sdlTexture(offscreen: Offscreen) *c.SDL_GPUTexture {
        return @ptrCast(offscreen.texture);
    }

    fn sdlDownload(offscreen: Offscreen) *c.SDL_GPUTransferBuffer {
        return @ptrCast(offscreen.download);
    }
};

/// The live SDL window behind an ID (same invariant as sdl.zig: callers hold live IDs only).
fn handleOf(window: Window) *c.SDL_Window {
    const handle: ?*c.SDL_Window = c.SDL_GetWindowFromID(window.id);
    std.debug.assert(handle != null);
    return handle.?;
}

test {
    _ = quad;
}
