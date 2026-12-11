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
const layout = @import("layout");
const platform = @import("platform");
const app = @import("app");

const document_view = app.document_view;
const Gpu = platform.gpu.Gpu;
const assert = std.debug.assert;

const viewport_size: platform.sdl.SizePx = .{ .width_px = 3840, .height_px = 2160 };

/// The document's area: the screen above the status line.
fn documentSize(scale: f32) platform.sdl.SizePx {
    return .{ .width_px = viewport_size.width_px, .height_px = viewport_size.height_px - @as(u32, @intCast(layout.status.heightPx(scale))) };
}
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
        // M4 task 2b: `/e` on the README, its 4 805 matches all highlighted (a rect per match on
        // screen, its glyphs recoloured: a binary search per glyph in texts with matches).
        if (scale == 1) {
            const matches = try arena.alloc(layout.search.Match, limits.search_matches_max);
            const pattern: layout.search.Pattern = .init("e");
            const found = layout.search.findAll(&scene.view.shownConst().document, &pattern, matches);
            scene.highlights = .{
                .matches = matches[0..found.count],
                .current = matches[found.count / 2],
                .match = .{ .r = 0xff, .g = 0xff, .b = 0 },
                .current_fill = .{ .r = 0xff, .g = 0x96, .b = 0x32 },
            };
            if (try scroll(io, out, gpu, offscreen, &renderer, &scene, "\"e\" highlighted") == .over_budget) outcome = .over_budget;
            scene.highlights = .{};
        }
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
        var with_workers: Scene = undefined;
        try with_workers.init(io, try cjkSource(arena, cjk_document_glyphs, cjk_paragraph_glyphs), scale);
        defer with_workers.deinit();
        try jumpWithWorkers(io, out, gpu, offscreen, &renderer, &with_workers, "CJK document");
        for ([_]bool{ false, true }) |prefetching| {
            var paced: Scene = undefined;
            try paced.init(io, try cjkSource(arena, cjk_document_glyphs, cjk_paragraph_glyphs), scale);
            defer paced.deinit();
            try scrollPaced(io, out, gpu, offscreen, &renderer, &paced, "CJK document", prefetching);
        }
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

const Workers = app.workers_mod.Workers;

/// One document at one scale: fresh caches, laid out at the viewport's width.
const Scene = struct {
    counting: core.CountingAllocator,
    system: document_view.TextSystem,
    view: document_view.DocumentView,
    list: render.DrawList,
    scale: f32,
    scroll_max_px: i32,
    /// Search matches painted on every frame (M4 task 2b); none by default.
    highlights: render.block_draw.Highlights = .{},
    /// The status line every window frame draws (M4 task 5a), composed and updated per frame as
    /// the app does: its position changes as the view scrolls, so it is shaped again.
    status_line: app.status_mod.Line = undefined,
    status_content: app.status_mod.Content = .{},
    machine: app.status_mod.Machine = .{},

    fn init(scene: *Scene, io: std.Io, source: []const u8, scale: f32) !void {
        scene.* = .{ .counting = .init(std.heap.page_allocator), .scale = scale, .system = undefined, .view = undefined, .list = undefined, .scroll_max_px = 0 };
        try scene.system.init();
        errdefer scene.system.deinit();
        try scene.view.initFromSource(io, source);
        errdefer scene.view.deinit();
        scene.list = try .init(scene.counting.allocator());
        errdefer scene.list.deinit(scene.counting.allocator());
        try scene.status_line.init(scene.counting.allocator());
        errdefer scene.status_line.deinit(scene.counting.allocator());
        const height_px = try scene.view.ensureLayout(&scene.system, viewport_size.width_px, scale);
        scene.scroll_max_px = @max(@as(i32, @intCast(height_px)) - @as(i32, @intCast(documentSize(scale).height_px)), 0);
    }

    fn deinit(scene: *Scene) void {
        scene.status_line.deinit(scene.counting.allocator());
        scene.list.deinit(scene.counting.allocator());
        scene.view.deinit();
        scene.system.deinit();
        scene.* = undefined;
    }

    /// One frame at `scroll_px`; `capped`: with the app's rasterisation deadline (M3 task 7a).
    /// Returns the frame and how many glyphs the deadline left for later frames.
    fn build(scene: *Scene, io: std.Io, scroll_px: i32, capped: bool) struct { platform.gpu.Frame, u32 } {
        const frame, const shortfall = scene.buildWith(io, scroll_px, capped, null);
        return .{ frame, shortfall.glyphs_deferred };
    }

    /// `build`, with `workers` taking the misses the deadline leaves (M3 task 7b), sent as the
    /// app's `Session.sendMisses` does.
    fn buildWith(scene: *Scene, io: std.Io, scroll_px: i32, capped: bool, workers: ?*Workers) struct { platform.gpu.Frame, document_view.Shortfall } {
        var shortfall: document_view.Shortfall = .{};
        app.status_mod.compose(&scene.status_content, .{
            .machine = &scene.machine,
            .path = "~/src/nixpkgs/README.md",
            .position = app.status_mod.position(scroll_px * 64, scene.scroll_max_px * 64),
        });
        const status = scene.status_line.update(scene.system.pipeline(), &scene.status_content, viewport_size.width_px, scene.scale) orelse
            @panic("bench: the status line couldn't be shaped");
        const frame = scene.view.buildFrame(&scene.system, &scene.list, .{
            .size = documentSize(scene.scale),
            .status = status,
            .scale = scene.scale,
            .scheme = .light,
            .scroll_64 = scroll_px * 64,
            .raster_cap = if (capped) .{ .io = io, .deadline_ns = core.trace.nowNs(io) + limits.frame_raster_ns_max, .workers = workers != null } else null,
            .highlights = scene.highlights,
        }, &shortfall);
        // A 4K screen of the README or of 4 000 ideographs fits; a ReleaseFast assert wouldn't check it.
        if (shortfall.any()) @panic("bench: the frame didn't fit the atlas or the draw list");
        assert(capped or shortfall.glyphs_deferred == 0);
        if (workers) |w| {
            const queued: u32 = @intCast(scene.system.glyphs.queuedMisses().len);
            const sent = w.sendMisses(&scene.system.glyphs, .frame);
            shortfall.glyphs_waiting -= queued - sent;
            shortfall.glyphs_deferred += queued - sent;
        }
        return .{ frame, shortfall };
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

/// `jump`, with the misses past each frame's deadline rasterised on the workers (M3 task 7b), as
/// the window draws it: capped frames back to back while the deadline left glyphs here, then one
/// frame per wake (a raster job back). Also times a parse of the README submitted right after the
/// first frame sent its jobs, against the same parse on idle workers: workers look at the parse
/// ring before every glyph (the user's choice), so it should wait one glyph at most.
fn jumpWithWorkers(io: std.Io, out: *std.Io.Writer, gpu: Gpu, offscreen: platform.gpu.Offscreen, renderer: *platform.gpu.QuadRenderer, scene: *Scene, label: []const u8) !void {
    const workers = try std.heap.page_allocator.create(Workers);
    defer std.heap.page_allocator.destroy(workers);
    try workers.start(io, try platform.sdl.registerWake(), .{});
    defer workers.stop();
    var generation: document_view.Generation = undefined;
    try generation.init();
    defer generation.deinit();
    const parse_idle = parseOnWorkers(io, workers, &generation, 1);
    var parse_submitted = false;
    var parse_loaded: ?ParseTimes = null;
    const frames_max = 1000;
    const start_ns = core.trace.nowNs(io);
    var frame_ns_max: u64 = 0;
    var frames: u32 = 0;
    var raster_jobs: u32 = 0;
    while (frames < frames_max) {
        const frame_start_ns = core.trace.nowNs(io);
        const frame, const shortfall = scene.buildWith(io, 0, true, workers);
        try gpu.drawOffscreen(offscreen, renderer, frame);
        frame_ns_max = @max(frame_ns_max, core.trace.nowNs(io) - frame_start_ns);
        try gpu.waitIdle();
        frames += 1;
        if (!parse_submitted) {
            parse_submitted = true;
            workers.submit(parseJob(io, &generation, 2));
        }
        if (shortfall.glyphs_deferred == 0 and shortfall.glyphs_waiting == 0) break;
        // Catching up, the app drains the queued wakes between frames; otherwise it blocks for one.
        if (shortfall.glyphs_deferred == 0) _ = try platform.sdl.waitEvent();
        while (platform.sdl.pollEvent()) |_| {}
        if (workers.popResult()) |result| parse_loaded = .of(result);
        const accepted = workers.acceptRasters(&scene.system.glyphs, scene.system.epoch);
        if (accepted.inserted + accepted.full + accepted.undone > 0) raster_jobs += 1;
    }
    assert(frames < frames_max);
    const done_ns = core.trace.nowNs(io);
    const parse = parse_loaded orelse parseOnWorkers(io, workers, &generation, 0);
    try out.print("  {s} {d}×, jump with {d} workers: {d} glyphs in {d} frames ({d} after raster jobs came back), complete after {d:.1} ms; " ++
        "frame CPU max {d:.2} ms; a README parse meanwhile waited {d:.3} ms for a worker, took {d:.2} ms (idle: {d:.3}, {d:.2})\n", .{
        label,                       scene.scale,          workers.count,          scene.misses(),          frames, raster_jobs,
        nsToMs(done_ns - start_ns),  nsToMs(frame_ns_max), nsToMs(parse.wait_ns),  nsToMs(parse.parse_ns),
        nsToMs(parse_idle.wait_ns),  nsToMs(parse_idle.parse_ns),
    });
}

/// A first read through the document at a reader's pace, as the window draws it: one frame per
/// 16.7 ms (60 Hz), one screen per 30 frames, the workers taking each frame's misses and (with
/// `prefetching`) the screens around it, as `Session.prefetchAround` does (M3 task 7b-2). Reports
/// the frames that left glyphs out (deferred or waiting): without prefetch every new screen edge
/// is drawn a frame or more late; with it, ideally none. Reported, no budget.
fn scrollPaced(io: std.Io, out: *std.Io.Writer, gpu: Gpu, offscreen: platform.gpu.Offscreen, renderer: *platform.gpu.QuadRenderer, scene: *Scene, label: []const u8, prefetching: bool) !void {
    const workers = try std.heap.page_allocator.create(Workers);
    defer std.heap.page_allocator.destroy(workers);
    try workers.start(io, try platform.sdl.registerWake(), .{});
    defer workers.stop();
    const period_ns: u64 = 16_666_667;
    const frames_per_screen = 30;
    const step_px = @divFloor(@as(i32, @intCast(viewport_size.height_px)), frames_per_screen);
    const frames: u32 = @intCast(@divFloor(scene.scroll_max_px, step_px) + 1);
    var incomplete: u32 = 0;
    var frame_ns_max: u64 = 0;
    var passes: u32 = 0;
    var pass_ns: [64]u64 = undefined;
    var prefetch: app.prefetch_mod.Prefetch = .{};
    var next_ns = core.trace.nowNs(io);
    for (0..frames) |i| {
        while (platform.sdl.pollEvent()) |_| {}
        _ = workers.acceptRasters(&scene.system.glyphs, @max(scene.system.epoch, 1));
        const scroll_px: i32 = @min(@as(i32, @intCast(i)) * step_px, scene.scroll_max_px);
        const start_ns = core.trace.nowNs(io);
        const frame, const shortfall = scene.buildWith(io, scroll_px, true, workers);
        try gpu.drawOffscreen(offscreen, renderer, frame);
        frame_ns_max = @max(frame_ns_max, core.trace.nowNs(io) - start_ns);
        try gpu.waitIdle();
        incomplete += @intFromBool(shortfall.glyphs_deferred + shortfall.glyphs_waiting > 0);
        if (prefetching) {
            const viewport: document_view.Viewport = .{
                .size = documentSize(scene.scale),
                .scale = scene.scale,
                .scheme = .light,
                .scroll_64 = scroll_px * 64,
                .raster_cap = .{ .io = io, .deadline_ns = 0, .workers = true },
            };
            const at: app.prefetch_mod.Prefetch.Frame = .{
                .scroll_64 = viewport.scroll_64,
                .view_height_64 = @intCast(documentSize(scene.scale).height_px * 64),
                .layout_serial = scene.view.layout_serial,
                .incomplete = shortfall.glyphs_deferred + shortfall.glyphs_waiting > 0,
            };
            if (prefetch.wanted(at)) |order| {
                prefetch.ran(at);
                const pass_start_ns = core.trace.nowNs(io);
                for (order) |band| {
                    _ = scene.view.prefetch(&scene.system, &scene.list, viewport, band);
                    _ = workers.sendMisses(&scene.system.glyphs, .prefetch);
                }
                if (passes < pass_ns.len) pass_ns[passes] = core.trace.nowNs(io) - pass_start_ns;
                passes += 1;
            }
        }
        next_ns += period_ns;
        const now_ns = core.trace.nowNs(io);
        if (now_ns < next_ns) try io.sleep(.fromNanoseconds(next_ns - now_ns), .awake);
    }
    const recorded = pass_ns[0..@min(passes, pass_ns.len)];
    std.mem.sort(u64, recorded, {}, std.sort.asc(u64));
    try out.print("  {s} {d}×, read at 60 Hz (1 screen / {d} frames) with {d} workers{s}: {d} of {d} frames left glyphs out; " ++
        "frame CPU max {d:.2} ms; {d} glyphs evicted on the way", .{
        label,                  scene.scale, frames_per_screen, workers.count, if (prefetching) " + prefetch" else "", incomplete, frames,
        nsToMs(frame_ns_max),   scene.system.glyphs.page(.mask).stats.glyphs_evicted,
    });
    if (recorded.len > 0) {
        try out.print("; {d} prefetches (2 passes each) p50 {d:.2} ms, max {d:.2} ms", .{ passes, nsToMs(recorded[recorded.len / 2]), nsToMs(recorded[recorded.len - 1]) });
    }
    try out.print("\n", .{});
}

/// A parse job of the README, stamped when submitted.
fn parseJob(io: std.Io, generation: *document_view.Generation, epoch: u32) app.workers_mod.Job {
    return .{ .doc = 0, .epoch = epoch, .target = generation, .source = .{ .file = .{ .path = "tests/bench/README.md" } }, .stamp = .{ .origin = .file, .received_ns = core.trace.nowNs(io) } };
}

/// From a parse result's stamp: submit → a worker takes it, and the read + parse.
const ParseTimes = struct {
    wait_ns: u64,
    parse_ns: u64,

    fn of(result: app.workers_mod.Result) ParseTimes {
        if (result.err) |err| std.debug.panic("bench: the README didn't parse: {t}", .{err});
        const stamp = result.stamp;
        return .{ .wait_ns = stamp.started_ns - stamp.received_ns, .parse_ns = stamp.parsed_ns - stamp.started_ns };
    }
};

/// Submits a parse (unless `epoch` is 0: one is in flight already) and waits for its result.
fn parseOnWorkers(io: std.Io, workers: *Workers, generation: *document_view.Generation, epoch: u32) ParseTimes {
    if (epoch > 0) workers.submit(parseJob(io, generation, epoch));
    while (true) {
        _ = platform.sdl.waitEvent() catch {};
        if (workers.popResult()) |result| return .of(result);
    }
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
