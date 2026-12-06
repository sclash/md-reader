//! `zig build bench`, frame section: frame CPU while scrolling a 4K viewport (AGENTS.md: ≤ 4 ms,
//! 0 allocations), and what the first frame costs to rasterise and upload its glyphs.
//!
//! In-process, on the real GPU the app would pick (ADR-016), drawing into a 3840×2160 offscreen
//! target. A frame's CPU work is what the window loop does: build the draw list
//! (`DocumentView.buildFrame`), then record and submit it (`Gpu.drawOffscreen`: instance and
//! atlas uploads, one render pass). The swapchain acquire (the vsync wait) is left out, as the
//! budget says. The GPU is drained between frames, outside the timed region, so every frame
//! starts from the same state. Two passes scroll top to bottom: the first meets glyphs for the
//! first time (rasterised as they appear), the second is warm. Glyph upload at its worst is a
//! generated screen of distinct CJK ideographs, all new in one frame (no budget: a first frame).
//! Dev-only, never shipped.
const std = @import("std");
const core = @import("core");
const render = @import("render");
const platform = @import("platform");
const app = @import("app");

const document_view = app.document_view;
const Gpu = platform.gpu.Gpu;
const assert = std.debug.assert;

const viewport_size: platform.sdl.SizePx = .{ .width_px = 3840, .height_px = 2160 };
/// 1×: the most glyphs on screen; 2×: what a 4K display usually runs at.
const scales = [_]f32{ 1, 2 };
const frames_per_pass = 240;
/// Distinct ideographs (U+4E00 on) on the glyph-upload screen: 17 lines at 4K 1×, one atlas page.
const cjk_glyphs = 4000;
const pass_count = 2;
/// AGENTS.md: frame CPU while scrolling at 4K. Enforced on the 99th percentile of both passes.
pub const frame_cpu_ms_max = 4.0;

pub const Outcome = enum { ok, over_budget };

pub fn run(io: std.Io, arena: std.mem.Allocator, out: *std.Io.Writer, source: []const u8) !Outcome {
    // As the app does (ADR-016), before SDL_Init and before any thread exists.
    _ = platform.vulkan_drivers.narrowToBootGpu(io);
    try platform.sdl.initHeadless();
    defer platform.sdl.deinit();
    const gpu: Gpu = try .create(false);
    defer gpu.destroy();
    const offscreen = try gpu.createOffscreen(viewport_size);
    defer gpu.destroyOffscreen(offscreen);
    var renderer = try gpu.createOffscreenRenderer();
    defer renderer.destroy();
    try out.print("frames: {d}×{d} offscreen on {s}, {d} passes of {d} frames top to bottom\n", .{
        viewport_size.width_px, viewport_size.height_px, gpu.driverName(), pass_count, frames_per_pass,
    });
    var outcome: Outcome = .ok;
    for (scales) |scale| {
        var scene: Scene = undefined;
        try scene.init(io, source, scale);
        defer scene.deinit();
        try firstFrame(io, out, gpu, offscreen, &renderer, &scene, "document");
        if (try scroll(io, out, gpu, offscreen, &renderer, &scene, "document") == .over_budget) outcome = .over_budget;
    }
    // A code block 2 000 characters wide: its lines run far past the clip, which must cull them
    // sideways (before, every glyph was pushed and scissored: p99 9.5 ms, M2 review).
    const wide = try wideCodeSource(arena);
    for (scales) |scale| {
        var scene: Scene = undefined;
        try scene.init(io, wide, scale);
        defer scene.deinit();
        if (try scroll(io, out, gpu, offscreen, &renderer, &scene, "wide code") == .over_budget) outcome = .over_budget;
    }
    var cjk: Scene = undefined;
    try cjk.init(io, try cjkSource(arena), 1);
    defer cjk.deinit();
    try firstFrame(io, out, gpu, offscreen, &renderer, &cjk, "CJK screen");
    return outcome;
}

/// A fenced code block of 120 lines of 2 000 characters (240 KB).
fn wideCodeSource(arena: std.mem.Allocator) ![]const u8 {
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena, "```\n");
    for (0..120) |line| {
        for (0..2000) |column| try source.append(arena, "abcdefghijklmnopqrstuvwxyz0123456789"[(line + column) % 36]);
        try source.append(arena, '\n');
    }
    try source.appendSlice(arena, "```\n");
    return source.items;
}

/// `cjk_glyphs` consecutive ideographs as one paragraph (each one is a break opportunity).
fn cjkSource(arena: std.mem.Allocator) ![]const u8 {
    const bytes_each = 3;
    const source = try arena.alloc(u8, cjk_glyphs * bytes_each);
    for (0..cjk_glyphs) |i| {
        const length = try std.unicode.utf8Encode(@intCast(0x4E00 + i), source[i * bytes_each ..][0..bytes_each]);
        assert(length == bytes_each);
    }
    return source;
}

/// One document at one scale: fresh caches, laid out at the viewport's width.
const Scene = struct {
    counting: core.CountingAllocator,
    system: document_view.TextSystem,
    view: document_view.DocumentView,
    list: render.DrawList,
    scale: f32,
    scroll_max_px: i32,

    fn init(scene: *Scene, io: std.Io, source: []const u8, scale: f32) !void {
        scene.counting = .init(std.heap.page_allocator);
        scene.scale = scale;
        try scene.system.init();
        errdefer scene.system.deinit();
        try scene.view.initFromSource(io, source);
        errdefer scene.view.deinit();
        scene.list = try .init(scene.counting.allocator());
        errdefer scene.list.deinit(scene.counting.allocator());
        const height_px = try scene.view.ensureLayout(&scene.system, viewport_size.width_px, scale);
        scene.scroll_max_px = @max(@as(i32, @intCast(height_px)) - @as(i32, @intCast(viewport_size.height_px)), 0);
    }

    fn deinit(scene: *Scene) void {
        scene.list.deinit(scene.counting.allocator());
        scene.view.deinit();
        scene.system.deinit();
        scene.* = undefined;
    }

    fn build(scene: *Scene, scroll_px: i32) platform.gpu.Frame {
        var shortfall: document_view.Shortfall = .{};
        const frame = scene.view.buildFrame(&scene.system, &scene.list, .{
            .size = viewport_size,
            .scale = scene.scale,
            .scheme = .light,
            .scroll_64 = scroll_px * 64,
        }, &shortfall);
        // A 4K screen of the README or of 4 000 ideographs fits; a ReleaseFast assert wouldn't check it.
        if (shortfall.any()) @panic("bench: the frame didn't fit the atlas or the draw list");
        return frame;
    }

    fn misses(scene: *Scene) u64 {
        return scene.system.glyphs.page(.mask).stats.misses + scene.system.glyphs.page(.color).stats.misses;
    }
};

/// The first frame rasterises every glyph on screen, then uploads them with the instances.
fn firstFrame(io: std.Io, out: *std.Io.Writer, gpu: Gpu, offscreen: platform.gpu.Offscreen, renderer: *platform.gpu.QuadRenderer, scene: *Scene, label: []const u8) !void {
    const start_ns = core.trace.nowNs(io);
    const frame = scene.build(0);
    const built_ns = core.trace.nowNs(io);
    try gpu.drawOffscreen(offscreen, renderer, frame);
    const submitted_ns = core.trace.nowNs(io);
    try gpu.waitIdle();
    const done_ns = core.trace.nowNs(io);
    var upload_bytes: u64 = 0;
    for (frame.pages) |page| {
        for (page.dirty) |rect| upload_bytes += @as(u64, rect.width) * rect.height * page.bytes_per_pixel;
    }
    const glyphs = scene.misses();
    assert(glyphs > 0);
    try out.print("  {s} {d}×, first frame: {d} glyphs rasterised in {d:.2} ms ({d:.1} µs each), {d} quads; " ++
        "submit {d:.2} ms ({d} KiB of atlas); GPU {d:.2} ms\n", .{
        label,                                     scene.scale,
        glyphs,
        nsToMs(built_ns - start_ns),               nsToUs(built_ns - start_ns) / @as(f64, @floatFromInt(glyphs)),
        frame.instances.len,                       nsToMs(submitted_ns - built_ns),
        upload_bytes / 1024,                       nsToMs(done_ns - submitted_ns),
    });
}

/// Scrolls through the document; returns whether the 99th percentile stayed within the budget.
fn scroll(io: std.Io, out: *std.Io.Writer, gpu: Gpu, offscreen: platform.gpu.Offscreen, renderer: *platform.gpu.QuadRenderer, scene: *Scene, label: []const u8) !Outcome {
    var build_ns: [pass_count * frames_per_pass]u64 = undefined;
    var submit_ns: [pass_count * frames_per_pass]u64 = undefined;
    var total_ns: [pass_count * frames_per_pass]u64 = undefined;
    var quads_max: usize = 0;
    const misses_before = scene.misses();
    const allocations_before = scene.counting.count;
    const footprint_before: document_view.Footprint = .of(&scene.system, &scene.view);
    for (0..pass_count) |pass| {
        for (0..frames_per_pass) |i| {
            const at = pass * frames_per_pass + i;
            const scroll_px: i32 = @intCast(@divFloor(@as(i64, scene.scroll_max_px) * @as(i64, @intCast(i + 1)), frames_per_pass));
            const start_ns = core.trace.nowNs(io);
            const frame = scene.build(scroll_px);
            const built_ns = core.trace.nowNs(io);
            try gpu.drawOffscreen(offscreen, renderer, frame);
            const submitted_ns = core.trace.nowNs(io);
            try gpu.waitIdle();
            build_ns[at] = built_ns - start_ns;
            submit_ns[at] = submitted_ns - built_ns;
            total_ns[at] = submitted_ns - start_ns;
            quads_max = @max(quads_max, frame.instances.len);
        }
    }
    // Allocator calls, plus arena bumps and faces opened (`document_view.Footprint`), as the app asserts.
    const footprint_after: document_view.Footprint = .of(&scene.system, &scene.view);
    const allocations = scene.counting.count - allocations_before +
        @intFromBool(!std.meta.eql(footprint_after, footprint_before));
    const p99_ms = nsToMs(percentile(&total_ns, 99));
    const ok = p99_ms <= frame_cpu_ms_max and allocations == 0;
    try out.print("  {s} {d}×, scrolling: frame CPU p50 {d:.2} ms, p99 {d:.2} ms, max {d:.2} ms " ++
        "(build p50 {d:.2} / p99 {d:.2}, submit p50 {d:.2} / p99 {d:.2}); ≤ {d} quads, " ++
        "{d} glyphs rasterised on the way, {d} allocations; budget {d} ms {s}\n", .{
        label,
        scene.scale,
        nsToMs(percentile(&total_ns, 50)),
        p99_ms,
        nsToMs(percentile(&total_ns, 100)),
        nsToMs(percentile(&build_ns, 50)),
        nsToMs(percentile(&build_ns, 99)),
        nsToMs(percentile(&submit_ns, 50)),
        nsToMs(percentile(&submit_ns, 99)),
        quads_max,
        scene.misses() - misses_before,
        allocations,
        frame_cpu_ms_max,
        if (ok) "ok" else "OVER",
    });
    try out.flush();
    return if (ok) .ok else .over_budget;
}

/// Nearest-rank percentile; sorts `samples` in place.
fn percentile(samples: []u64, rank: u32) u64 {
    assert(samples.len > 0 and rank >= 1 and rank <= 100);
    std.mem.sortUnstable(u64, samples, {}, std.sort.asc(u64));
    const index = (samples.len * rank + 99) / 100 - 1;
    return samples[index];
}

test percentile {
    var samples = [_]u64{ 5, 1, 4, 2, 3, 10, 9, 8, 7, 6 };
    try std.testing.expectEqual(@as(u64, 5), percentile(&samples, 50));
    try std.testing.expectEqual(@as(u64, 10), percentile(&samples, 99));
    try std.testing.expectEqual(@as(u64, 10), percentile(&samples, 100));
    try std.testing.expectEqual(@as(u64, 1), percentile(&samples, 1));
}

fn nsToMs(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

fn nsToUs(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e3;
}
