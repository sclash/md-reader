//! Control plane: documents, views, tabs, windows, the command executor and the scheduler
//! (DESIGN §2). M0: one window that clears to the theme's canvas colour and blocks in
//! `SDL_WaitEvent` between frames, or one headless frame written as a PNG.
const std = @import("std");
const builtin = @import("builtin");
const limits = @import("limits");
const platform = @import("platform");
const style = @import("style");
const render = @import("render");

pub const FrameState = @import("frame_state.zig").FrameState;
const schemeOf = @import("frame_state.zig").schemeOf;

const sdl = platform.sdl;
const Gpu = platform.gpu.Gpu;
const theme = style.theme;
const log = std.log.scoped(.app);

pub const Options = struct {
    path: []const u8,
    /// `.system` follows the desktop in a window. Headless renders never ask the desktop, so
    /// they stay reproducible: there `.system` means light (GitHub's default).
    theme_mode: theme.Mode = .system,
    /// Draw one frame, report the time per startup phase, and exit (cold-start bench, DESIGN §16).
    first_frame_and_exit: bool = false,
    /// Render headless to a PNG instead of opening a window.
    render_png: ?RenderPng = null,
};

pub const RenderPng = struct {
    output_path: []const u8,
    width_px: u32,
};

/// Until M2 lays out documents, a headless render is this tall.
const headless_height_px_placeholder: u32 = 400;

pub const Error = error{
    SdlInit,
    WindowCreate,
    WindowQuery,
    GpuDevice,
    GpuSwapchain,
    GpuOffscreen,
    GpuFrame,
    EventWait,
    RenderTooLarge,
    OutputCreate,
    PngTooLarge,
    WriteFailed,
    OutOfMemory,
};

/// Runs until the user quits, or renders one PNG. `start` is when the process began work.
/// `gpa` is used only for one-shot startup allocations (the headless PNG scratch).
pub fn run(io: std.Io, gpa: std.mem.Allocator, start: std.Io.Timestamp, options: Options) Error!void {
    var phases: Phases = .{ .io = io, .start = start };
    // Before SDL_Init and before any thread exists (setenv), ADR-016.
    const narrowing = platform.vulkan_drivers.narrowToBootGpu(io);
    phases.mark("gpu select");
    if (options.render_png) |render_png| {
        try sdl.initHeadless();
        defer sdl.deinit();
        const gpu = try createGpu(narrowing);
        defer gpu.destroy();
        try runHeadless(io, gpa, gpu, theme.resolve(options.theme_mode, null), render_png);
    } else {
        try sdl.init();
        defer sdl.deinit();
        phases.mark("SDL_Init");
        const window = try sdl.Window.create("mdr", sdl.Window.size_default.width, sdl.Window.size_default.height);
        defer window.destroy();
        phases.mark("window");
        const gpu = try createGpu(narrowing);
        defer gpu.destroy();
        phases.mark("gpu device");
        try runWindow(gpu, window, narrowing, &phases, options);
    }
}

/// Creates the device; if narrowing the Vulkan drivers left none that works, retries once with all.
fn createGpu(narrowing: platform.vulkan_drivers.Narrowing) Error!Gpu {
    return Gpu.create(builtin.mode == .debug) catch |err| {
        if (narrowing != .narrowed) return err;
        log.warn("no GPU with Vulkan drivers {s}; retrying with all drivers", .{narrowing.narrowed});
        platform.vulkan_drivers.widen();
        return Gpu.create(builtin.mode == .debug);
    };
}

fn runWindow(
    gpu: Gpu,
    window: sdl.Window,
    narrowing: platform.vulkan_drivers.Narrowing,
    phases: *Phases,
    options: Options,
) Error!void {
    const swapchain = try gpu.claimWindow(window);
    defer gpu.releaseWindow(swapchain);
    phases.mark("swapchain");

    var state: FrameState = .{
        .window = window,
        .size = try window.sizePx(),
        .scale = window.displayScale(),
        .mode = options.theme_mode,
        .scheme = theme.resolve(options.theme_mode, schemeOf(sdl.systemTheme())),
    };
    log.debug("vulkan drivers {f}, video {s}, gpu {s}, present {t}, srgb target {}, {d}x{d} px, scale {d}, {t}", .{
        NarrowingFormat{ .narrowing = narrowing }, sdl.videoDriver(),
        gpu.driverName(),
        swapchain.present_mode,
        swapchain.srgb_target,
        state.size.width_px,
        state.size.height_px,
        state.scale,
        state.scheme,
    });

    while (true) {
        if (state.wantsFrame()) {
            const canvas = theme.canvasDefault(state.scheme);
            // `.skipped` (minimised or occluded) keeps the frame dirty: it's drawn on the next expose.
            if (try gpu.presentClear(swapchain, .{ canvas.r, canvas.g, canvas.b, canvas.a }) == .presented) {
                state.dirty = false;
            }
            if (options.first_frame_and_exit) {
                phases.mark("first frame");
                phases.print();
                return;
            }
        }
        // Block for one event, then drain everything already queued before drawing again, so a
        // burst (an interactive resize sends one event per configure) costs one frame, not one each.
        const before = state;
        state.apply(try sdl.waitEvent());
        while (sdl.pollEvent()) |event| state.apply(event);
        if (state.quit) return;
        if (!std.meta.eql(before.size, state.size) or before.scale != state.scale or before.scheme != state.scheme) {
            log.debug("now {d}x{d} px, scale {d}, {t}", .{
                state.size.width_px, state.size.height_px, state.scale, state.scheme,
            });
        }
    }
}

/// One frame into an offscreen texture, read back and written as a PNG (DESIGN §7).
fn runHeadless(io: std.Io, gpa: std.mem.Allocator, gpu: Gpu, scheme: theme.Scheme, render_png: RenderPng) Error!void {
    const size: sdl.SizePx = .{ .width_px = render_png.width_px, .height_px = headless_height_px_placeholder };
    // A limit, not an assert: the width comes from the command line.
    if (size.width_px == 0 or size.width_px > limits.render_png_width_px_max or
        size.height_px > limits.render_png_height_px_max)
    {
        log.err("--width must be 1..{d} px (got {d})", .{ limits.render_png_width_px_max, size.width_px });
        return error.RenderTooLarge;
    }
    const offscreen = try gpu.createOffscreen(size);
    defer gpu.destroyOffscreen(offscreen);
    const canvas = theme.canvasDefault(scheme);
    const rgba = try gpu.renderClearAndRead(offscreen, .{ canvas.r, canvas.g, canvas.b, canvas.a });
    defer gpu.unmapOffscreen(offscreen);

    const header: render.png.Header = .{ .width_px = size.width_px, .height_px = size.height_px };
    // One-shot mode: the scratch lives until the process exits (startup allocation, allowed).
    const scratch = try gpa.alloc(u8, render.png.encodeScratchBytes(header));
    var file = std.Io.Dir.cwd().createFile(io, render_png.output_path, .{}) catch |err| {
        log.err("cannot create {s}: {t}", .{ render_png.output_path, err });
        return error.OutputCreate;
    };
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var file_writer = std.Io.File.Writer.init(file, io, &buffer);
    try render.png.encode(&file_writer.interface, header, rgba, scratch);
    try file_writer.interface.flush();
}

const NarrowingFormat = struct {
    narrowing: platform.vulkan_drivers.Narrowing,

    pub fn format(value: NarrowingFormat, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (value.narrowing) {
            .user_choice => try writer.writeAll("(user's choice)"),
            .unknown => try writer.writeAll("(all)"),
            .narrowed => |glob| try writer.writeAll(glob),
        }
    }
};

/// Startup phase timestamps for `--first-frame-and-exit`. Fixed capacity, on the stack.
const Phases = struct {
    io: std.Io,
    start: std.Io.Timestamp,
    names: [phases_max][]const u8 = undefined,
    times: [phases_max]std.Io.Timestamp = undefined,
    count: u8 = 0,

    const phases_max = 8;

    fn mark(phases: *Phases, name: []const u8) void {
        std.debug.assert(phases.count < phases_max);
        phases.names[phases.count] = name;
        phases.times[phases.count] = std.Io.Timestamp.now(phases.io, .awake);
        phases.count += 1;
    }

    /// Prints each phase's own duration, then the total since `start`.
    fn print(phases: *const Phases) void {
        std.debug.assert(phases.count > 0);
        var previous = phases.start;
        for (phases.names[0..phases.count], phases.times[0..phases.count]) |name, time| {
            std.debug.print("{s:>12}: {d:7.2} ms\n", .{ name, milliseconds(previous, time) });
            previous = time;
        }
        std.debug.print("{s:>12}: {d:7.2} ms\n", .{ "total", milliseconds(phases.start, previous) });
    }

    fn milliseconds(from: std.Io.Timestamp, to: std.Io.Timestamp) f64 {
        return @as(f64, @floatFromInt(from.durationTo(to).toNanoseconds())) / 1e6;
    }
};

test {
    _ = @import("frame_state.zig");
}
