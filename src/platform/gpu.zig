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

const Window = sdl.Window;

/// GPU objects as they leave this file: opaque Zig types, so no `c_sdl` type is visible outside
/// the platform module. Only this file turns them back into SDL pointers (`sdlDevice`, …).
pub const Device = opaque {};
pub const Texture = opaque {};
pub const TransferBuffer = opaque {};

pub const PresentMode = enum { vsync, mailbox };

pub const FrameResult = enum { presented, skipped };

/// Per-window presentation state chosen when the window is claimed.
pub const Swapchain = struct {
    window: Window,
    /// True when the swapchain images use an sRGB format (`SDR_LINEAR`). The hardware then
    /// encodes on write, so clears and shaders work in linear light (DESIGN §5: linear-light
    /// blending). False means a UNORM image that stores sRGB-encoded values unchanged.
    srgb_target: bool,
    present_mode: PresentMode,
};

pub const Gpu = struct {
    device: *Device,

    /// Creates the Vulkan device. `debug_mode` turns on SDL's checks and, if `VK_LAYER_PATH`
    /// provides them, the Vulkan validation layers.
    pub fn create(debug_mode: bool) error{GpuDevice}!Gpu {
        const device = c.SDL_CreateGPUDevice(c.SDL_GPU_SHADERFORMAT_SPIRV, debug_mode, "vulkan") orelse {
            sdl.logError("SDL_CreateGPUDevice");
            return error.GpuDevice;
        };
        const gpu: Gpu = .{ .device = @ptrCast(device) };
        std.debug.assert(std.mem.eql(u8, gpu.driverName(), "vulkan")); // The only driver we asked for.
        return gpu;
    }

    pub fn destroy(gpu: Gpu) void {
        c.SDL_DestroyGPUDevice(gpu.sdlDevice());
    }

    pub fn driverName(gpu: Gpu) []const u8 {
        const name: ?[*:0]const u8 = c.SDL_GetGPUDeviceDriver(gpu.sdlDevice());
        return if (name) |n| std.mem.span(n) else "unknown";
    }

    /// Creates the window's swapchain: `SDR_LINEAR` when supported (else `SDR`), and `MAILBOX`
    /// when supported (else `VSYNC`, which is always available), as DESIGN §7 asks.
    pub fn claimWindow(gpu: Gpu, window: Window) error{GpuSwapchain}!Swapchain {
        const handle = handleOf(window);
        if (!c.SDL_ClaimWindowForGPUDevice(gpu.sdlDevice(), handle)) {
            sdl.logError("SDL_ClaimWindowForGPUDevice");
            return error.GpuSwapchain;
        }
        const srgb_target = c.SDL_WindowSupportsGPUSwapchainComposition(
            gpu.sdlDevice(),
            handle,
            c.SDL_GPU_SWAPCHAINCOMPOSITION_SDR_LINEAR,
        );
        const mailbox = c.SDL_WindowSupportsGPUPresentMode(gpu.sdlDevice(), handle, c.SDL_GPU_PRESENTMODE_MAILBOX);
        const composition: c.SDL_GPUSwapchainComposition = if (srgb_target) c.SDL_GPU_SWAPCHAINCOMPOSITION_SDR_LINEAR else c.SDL_GPU_SWAPCHAINCOMPOSITION_SDR;
        const present: c.SDL_GPUPresentMode = if (mailbox) c.SDL_GPU_PRESENTMODE_MAILBOX else c.SDL_GPU_PRESENTMODE_VSYNC;
        if (!c.SDL_SetGPUSwapchainParameters(gpu.sdlDevice(), handle, composition, present)) {
            sdl.logError("SDL_SetGPUSwapchainParameters");
            c.SDL_ReleaseWindowFromGPUDevice(gpu.sdlDevice(), handle);
            return error.GpuSwapchain;
        }
        return .{
            .window = window,
            .srgb_target = srgb_target,
            .present_mode = if (mailbox) .mailbox else .vsync,
        };
    }

    pub fn releaseWindow(gpu: Gpu, swapchain: Swapchain) void {
        c.SDL_ReleaseWindowFromGPUDevice(gpu.sdlDevice(), handleOf(swapchain.window));
    }

    /// Clears the whole window to `srgba` (sRGB-encoded bytes, straight alpha) and presents.
    /// Blocks until a swapchain image is free, which bounds the frames in flight (SDL default 2).
    pub fn presentClear(gpu: Gpu, swapchain: Swapchain, srgba: [4]u8) error{GpuFrame}!FrameResult {
        const command_buffer = c.SDL_AcquireGPUCommandBuffer(gpu.sdlDevice()) orelse {
            sdl.logError("SDL_AcquireGPUCommandBuffer");
            return error.GpuFrame;
        };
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
            // Minimised or occluded. SDL's own examples submit the empty buffer in this case.
            if (!c.SDL_SubmitGPUCommandBuffer(command_buffer)) sdl.logError("SDL_SubmitGPUCommandBuffer");
            return .skipped;
        };
        std.debug.assert(width_px > 0 and height_px > 0); // An acquired image always has a size.

        var color_target = std.mem.zeroes(c.SDL_GPUColorTargetInfo);
        color_target.texture = target;
        color_target.clear_color = clearColor(swapchain.srgb_target, srgba);
        color_target.load_op = c.SDL_GPU_LOADOP_CLEAR;
        color_target.store_op = c.SDL_GPU_STOREOP_STORE;
        const pass = c.SDL_BeginGPURenderPass(command_buffer, &color_target, 1, null) orelse {
            sdl.logError("SDL_BeginGPURenderPass");
            // A swapchain texture was acquired, so the buffer can't be cancelled, only submitted.
            _ = c.SDL_SubmitGPUCommandBuffer(command_buffer);
            return error.GpuFrame;
        };
        c.SDL_EndGPURenderPass(pass);
        if (!c.SDL_SubmitGPUCommandBuffer(command_buffer)) {
            sdl.logError("SDL_SubmitGPUCommandBuffer");
            return error.GpuFrame;
        }
        return .presented;
    }

    pub fn createOffscreen(gpu: Gpu, size: sdl.SizePx) error{GpuOffscreen}!Offscreen {
        std.debug.assert(!size.isEmpty());
        const size_bytes = @as(u64, size.width_px) * size.height_px * Offscreen.bytes_per_pixel;
        std.debug.assert(size_bytes <= std.math.maxInt(u32)); // Transfer buffer sizes are u32.

        var texture_info = std.mem.zeroes(c.SDL_GPUTextureCreateInfo);
        texture_info.type = c.SDL_GPU_TEXTURETYPE_2D;
        texture_info.format = c.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM_SRGB;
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

    /// Clears the offscreen target to `srgba`, copies it into the download buffer, waits for the
    /// GPU and maps the buffer. Returns tightly packed RGBA8 rows, sRGB-encoded. The slice is valid
    /// until `unmapOffscreen`.
    pub fn renderClearAndRead(gpu: Gpu, offscreen: Offscreen, srgba: [4]u8) error{GpuFrame}![]const u8 {
        std.debug.assert(!offscreen.size.isEmpty());
        const command_buffer = c.SDL_AcquireGPUCommandBuffer(gpu.sdlDevice()) orelse {
            sdl.logError("SDL_AcquireGPUCommandBuffer");
            return error.GpuFrame;
        };
        var color_target = std.mem.zeroes(c.SDL_GPUColorTargetInfo);
        color_target.texture = offscreen.sdlTexture();
        color_target.clear_color = clearColor(true, srgba);
        color_target.load_op = c.SDL_GPU_LOADOP_CLEAR;
        color_target.store_op = c.SDL_GPU_STOREOP_STORE;
        // No swapchain texture is involved, so cancelling on failure is allowed.
        const pass = c.SDL_BeginGPURenderPass(command_buffer, &color_target, 1, null) orelse {
            sdl.logError("SDL_BeginGPURenderPass");
            _ = c.SDL_CancelGPUCommandBuffer(command_buffer);
            return error.GpuFrame;
        };
        c.SDL_EndGPURenderPass(pass);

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

/// The float clear value for a target. An sRGB-format target encodes on write, so it must be
/// given linear light. A UNORM target stores the value as is, so it gets the encoded value.
/// Alpha is linear in both cases.
fn clearColor(srgb_target: bool, srgba: [4]u8) c.SDL_FColor {
    const decode = if (srgb_target) &srgbToLinear else &unormToFloat;
    return .{
        .r = decode(srgba[0]),
        .g = decode(srgba[1]),
        .b = decode(srgba[2]),
        .a = unormToFloat(srgba[3]),
    };
}

fn unormToFloat(value: u8) f32 {
    return @as(f32, @floatFromInt(value)) / 255.0;
}

/// The sRGB transfer function (IEC 61966-2-1), from an encoded byte to linear light in [0, 1].
pub fn srgbToLinear(encoded: u8) f32 {
    const value = unormToFloat(encoded);
    const linear = if (value <= 0.04045) value / 12.92 else std.math.pow(f32, (value + 0.055) / 1.055, 2.4);
    std.debug.assert(linear >= 0 and linear <= 1);
    return linear;
}

/// Inverse of `srgbToLinear`, rounded to the nearest byte: what an sRGB target stores.
fn linearToSrgb(linear: f32) u8 {
    std.debug.assert(linear >= 0 and linear <= 1);
    const encoded = if (linear <= 0.0031308) linear * 12.92 else 1.055 * std.math.pow(f32, linear, 1.0 / 2.4) - 0.055;
    return @intFromFloat(@round(encoded * 255.0));
}

test srgbToLinear {
    try std.testing.expectEqual(@as(f32, 0), srgbToLinear(0));
    try std.testing.expectApproxEqAbs(@as(f32, 1), srgbToLinear(255), 1e-6);
    // GitHub dark canvas #0d1117: red 0x0d is ~0.4 % of full linear light, not 5 %.
    try std.testing.expectApproxEqAbs(@as(f32, 0.004025), srgbToLinear(0x0d), 1e-5);
}

test "an sRGB target stores the byte we started from, for all 256 values" {
    for (0..256) |byte| {
        const encoded: u8 = @intCast(byte);
        try std.testing.expectEqual(encoded, linearToSrgb(srgbToLinear(encoded)));
    }
}

test clearColor {
    const unorm = clearColor(false, .{ 0x0d, 0x11, 0x17, 0xff });
    try std.testing.expectApproxEqAbs(@as(f32, 13.0 / 255.0), unorm.r, 1e-6);
    const linear = clearColor(true, .{ 0x0d, 0x11, 0x17, 0x80 });
    try std.testing.expectApproxEqAbs(srgbToLinear(0x0d), linear.r, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 128.0 / 255.0), linear.a, 1e-6);
}
