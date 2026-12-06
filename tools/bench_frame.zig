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
const limits = @import("limits");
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
/// The CJK document: 20 000 distinct ideographs (most of the URO block) in paragraphs of 400.
const cjk_document_glyphs = 20_000;
const cjk_paragraph_glyphs = 400;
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
    try cjk.init(io, try cjkSource(arena, cjk_glyphs, 1), 1);
    defer cjk.deinit();
    try firstFrame(io, out, gpu, offscreen, &renderer, &cjk, "CJK screen");
    // A first read through a CJK document: paragraphs of ideographs never seen before, screen
    // after screen (DESIGN §7 "Glyph upload"). Reported, measured for M3's last task.
    for (scales) |scale| {
        var document: Scene = undefined;
        try document.init(io, try cjkSource(arena, cjk_document_glyphs, cjk_paragraph_glyphs), scale);
        defer document.deinit();
        try jump(io, out, gpu, offscreen, &renderer, &document, "CJK document");
        if (try scroll(io, out, gpu, offscreen, &renderer, &document, "CJK document") == .over_budget) outcome = .over_budget;
    }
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

/// `count` consecutive ideographs from U+4E00 (each one is a break opportunity), in paragraphs of
/// `paragraph` (1: one paragraph).
fn cjkSource(arena: std.mem.Allocator, count: usize, paragraph: usize) ![]const u8 {
    assert(count <= 0x9FFF - 0x4E00 + 1);
    const bytes_each = 3;
    var source: std.ArrayList(u8) = .empty;
    try source.ensureTotalCapacity(arena, count * (bytes_each + 2));
    for (0..count) |i| {
        var bytes: [4]u8 = undefined;
        const length = try std.unicode.utf8Encode(@intCast(0x4E00 + i), &bytes);
        assert(length == bytes_each);
        source.appendSliceAssumeCapacity(bytes[0..length]);
        if (paragraph > 1 and (i + 1) % paragraph == 0) source.appendSliceAssumeCapacity("\n\n");
    }
    return source.items;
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

    /// One frame at `scroll_px`; `capped`: with the app's rasterisation deadline (M3 task 7a).
    /// Returns the frame and how many glyphs the deadline left for later frames.
    fn build(scene: *Scene, io: std.Io, scroll_px: i32, capped: bool) struct { platform.gpu.Frame, u32 } {
        var shortfall: document_view.Shortfall = .{};
        const frame = scene.view.buildFrame(&scene.system, &scene.list, .{
            .size = viewport_size,
            .scale = scene.scale,
            .scheme = .light,
            .scroll_64 = scroll_px * 64,
            .raster_cap = if (capped) .{ .io = io, .deadline_ns = core.trace.nowNs(io) + limits.frame_raster_ns_max } else null,
        }, &shortfall);
        // A 4K screen of the README or of 4 000 ideographs fits; a ReleaseFast assert wouldn't check it.
        if (shortfall.any()) @panic("bench: the frame didn't fit the atlas or the draw list");
        assert(capped or shortfall.glyphs_deferred == 0);
        return .{ frame, shortfall.glyphs_deferred };
    }

    /// Glyphs rasterised so far (a deferred miss isn't one).
    fn misses(scene: *Scene) u64 {
        return scene.system.glyphs.page(.mask).stats.inserts + scene.system.glyphs.page(.color).stats.inserts;
    }
};

/// The first frame rasterises every glyph on screen, then uploads them with the instances.
fn firstFrame(io: std.Io, out: *std.Io.Writer, gpu: Gpu, offscreen: platform.gpu.Offscreen, renderer: *platform.gpu.QuadRenderer, scene: *Scene, label: []const u8) !void {
    const start_ns = core.trace.nowNs(io);
    const frame, _ = scene.build(io, 0, false);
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

/// A jump onto a screen never seen (`G`, a link, a file opened there), as the window draws it: capped
/// frames back to back until none leaves a glyph for the next (M3 task 7a). Reported, no budget:
/// each frame is within the scroll row's.
fn jump(io: std.Io, out: *std.Io.Writer, gpu: Gpu, offscreen: platform.gpu.Offscreen, renderer: *platform.gpu.QuadRenderer, scene: *Scene, label: []const u8) !void {
    const frames_max = 1000;
    const start_ns = core.trace.nowNs(io);
    var frame_ns_max: u64 = 0;
    var frames: u32 = 0;
    while (frames < frames_max) {
        const frame_start_ns = core.trace.nowNs(io);
        const frame, const deferred = scene.build(io, 0, true);
        try gpu.drawOffscreen(offscreen, renderer, frame);
        frame_ns_max = @max(frame_ns_max, core.trace.nowNs(io) - frame_start_ns);
        try gpu.waitIdle();
        frames += 1;
        if (deferred == 0) break;
    }
    assert(frames < frames_max); // Each frame rasterises ≥ 1 glyph: it converges.
    try out.print("  {s} {d}×, jump to an unseen screen: {d} glyphs in {d} capped frames, complete after {d:.1} ms; " ++
        "frame CPU max {d:.2} ms\n", .{
        label,             scene.scale,                   scene.misses(), frames,
        nsToMs(core.trace.nowNs(io) - start_ns), nsToMs(frame_ns_max),
    });
}

/// Scrolls through the document; returns whether the 99th percentile stayed within the budget.
fn scroll(io: std.Io, out: *std.Io.Writer, gpu: Gpu, offscreen: platform.gpu.Offscreen, renderer: *platform.gpu.QuadRenderer, scene: *Scene, label: []const u8) !Outcome {
    var build_ns: [pass_count * frames_per_pass]u64 = undefined;
    var submit_ns: [pass_count * frames_per_pass]u64 = undefined;
    var total_ns: [pass_count * frames_per_pass]u64 = undefined;
    var quads_max: usize = 0;
    var deferred_frames: u32 = 0;
    const misses_before = scene.misses();
    const allocations_before = scene.counting.count;
    const footprint_before: document_view.Footprint = .of(&scene.system, &scene.view);
    for (0..pass_count) |pass| {
        for (0..frames_per_pass) |i| {
            const at = pass * frames_per_pass + i;
            const scroll_px: i32 = @intCast(@divFloor(@as(i64, scene.scroll_max_px) * @as(i64, @intCast(i + 1)), frames_per_pass));
            const start_ns = core.trace.nowNs(io);
            const frame, const deferred = scene.build(io, scroll_px, true);
            deferred_frames += @intFromBool(deferred > 0);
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
        "{d} glyphs rasterised on the way ({d} frames left some for the next), {d} allocations; budget {d} ms {s}\n", .{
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
        deferred_frames,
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
