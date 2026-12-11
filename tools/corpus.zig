//! `zig build corpus [-- --network --png --fuzz N]`: the M5 exit check (DESIGN §16, ADR-072).
//!
//! Loads every `tests/corpus/<slug>/README.md`, plans and decodes its images, lays it out at
//! 900 CSS px and 1×, and builds the production draw list for every viewport band (2 048 px tall),
//! the way a window scrolling through it would. A band that leaves anything out
//! (`Shortfall.any()`), a local image that does not decode, an unlaid top-level block or a layout
//! failure fails the run. `--network` fetches remote images (the app's disk cache makes reruns
//! cheap); without it they keep the supported placeholder. `--png` writes the top 8 192 px of each
//! README and theme to `zig-out/corpus/` for inspection. `--fuzz N` mutates each README N times
//! and parses + lays it out, proving the corpus cannot crash the readers. Dev-only, never shipped.
//!
//! Usage (wired by build.zig): corpus <corpus-dir> [--network] [--png] [--fuzz N] [--theme light|dark|both]
const std = @import("std");
const core = @import("core");
const limits = @import("limits");
const app = @import("app");
const platform = @import("platform");
const render = @import("render");
const image = @import("image");
const md = @import("md");

const document_view = app.document_view;
const Gpu = platform.gpu.Gpu;
const none = md.ir.none;
const DrawList = render.DrawList;

/// The GitHub README column: 900 CSS px at scale 1 (the goldens' width).
const width_px = 900;
/// One viewport band: smaller than a 4K screen at 2×, so a frame's atlas and draw list see what
/// the window would.
const band_px = 2048;
/// `--png` stitches the top of the document up to here (the PNG encoder's height cap is larger;
/// an 8 192 px page is enough to see every README's header, badges and first sections).
const png_rows_max = 8192;

const Options = struct {
    dir: []const u8,
    network: bool = false,
    png: bool = false,
    fuzz: u32 = 0,
    themes: Themes = .both,
};

const Themes = enum { light, dark, both };

const Totals = struct {
    documents: u32 = 0,
    files_bytes: u64 = 0,
    blocks: u64 = 0,
    images: u64 = 0,
    image_quads: u64 = 0,
    tables: u64 = 0,
    details: u64 = 0,
    code: u64 = 0,
    footnotes: u64 = 0,
    bands: u64 = 0,
    failures: u32 = 0,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) usage();
    var options: Options = .{ .dir = args[1] };
    var index: usize = 2;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--network")) {
            options.network = true;
        } else if (std.mem.eql(u8, arg, "--png")) {
            options.png = true;
        } else if (std.mem.eql(u8, arg, "--fuzz")) {
            index += 1;
            if (index >= args.len) usage();
            options.fuzz = std.fmt.parseInt(u32, args[index], 10) catch usage();
        } else if (std.mem.eql(u8, arg, "--theme")) {
            index += 1;
            if (index >= args.len) usage();
            options.themes = std.meta.stringToEnum(Themes, args[index]) orelse usage();
        } else {
            usage();
        }
    }
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.Writer.init(.stdout(), io, &buffer);
    const out = &stdout.interface;

    // The SVG face, before any thread exists (ADR-013): the corpus has 119 SVG badges.
    if (init.environ_map.get("MDR_SVG_FONT")) |path| {
        if (!image.svg.registerFont(path)) std.debug.print("corpus: cannot register the SVG font {s}\n", .{path});
    } else {
        std.debug.print("corpus: MDR_SVG_FONT is not set; SVG text is dropped (run inside `nix develop`)\n", .{});
    }

    const names = try documentNames(io, arena, options.dir);
    if (options.fuzz > 0) {
        try out.print("fuzz: {d} documents × {d} mutations\n", .{ names.len, options.fuzz });
        try out.flush();
        return fuzzCorpus(io, arena, out, names, options);
    }

    // As `bench_frame` does: the app's GPU choice, then SDL's offscreen driver.
    _ = platform.vulkan_drivers.narrowToBootGpu(io);
    try platform.sdl.initHeadless();
    defer platform.sdl.deinit();
    const gpu: Gpu = try .create(false);
    defer gpu.destroy();
    const offscreen = try gpu.createOffscreen(.{ .width_px = width_px, .height_px = band_px });
    defer gpu.destroyOffscreen(offscreen);
    var renderer = try gpu.createOffscreenRenderer();
    defer renderer.destroy();
    try out.print("corpus: {d} READMEs, {s}, GPU: {s}\n", .{ names.len, if (options.network) "remote images on" else "remote images off", gpu.driverName() });
    if (options.png) try std.Io.Dir.cwd().createDirPath(io, "zig-out/corpus");

    const cache_dir = cacheDir(io, arena, init.environ_map);
    var totals: Totals = .{};
    for (names) |name| {
        checkDocument(io, arena, out, &totals, gpu, offscreen, &renderer, cache_dir, options, name) catch |err| {
            totals.failures += 1;
            try out.print("FAIL {s}: {t}\n", .{ name, err });
        };
        try out.flush();
    }
    try out.print(
        "corpus: {d} READMEs, {d} bytes, {d} blocks, {d} bands; {d} images ({d} quads), {d} tables, {d} code blocks, {d} details, {d} footnote defs; {d} failures\n",
        .{
            totals.documents, totals.files_bytes, totals.blocks, totals.bands,
            totals.images,     totals.image_quads,  totals.tables, totals.code,
            totals.details,    totals.footnotes,   totals.failures,
        },
    );
    try out.flush();
    if (totals.failures > 0) std.process.exit(1);
}

fn usage() noreturn {
    std.debug.print("usage: corpus <corpus-dir> [--network] [--png] [--fuzz N] [--theme light|dark|both]\n", .{});
    std.process.exit(2);
}

/// `$XDG_CACHE_HOME/mdr/img` (the app's own remote cache), else null: the corpus then fetches
/// without a disk cache.
fn cacheDir(io: std.Io, arena: std.mem.Allocator, environ: *const std.process.Environ.Map) ?[]const u8 {
    _ = io;
    const base = environ.get("XDG_CACHE_HOME") orelse return null;
    if (!std.fs.path.isAbsolute(base)) return null;
    return std.fmt.allocPrint(arena, "{s}/mdr/img", .{base}) catch null;
}

/// The corpus's document names (sorted directories that hold a README.md).
fn documentNames(io: std.Io, arena: std.mem.Allocator, dir_path: []const u8) ![]const []const u8 {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| {
        std.debug.print("corpus: cannot open {s}: {t}\n", .{ dir_path, err });
        std.process.exit(2);
    };
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        var readme: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&readme, "{s}/{s}/README.md", .{ dir_path, entry.name }) catch continue;
        const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch continue;
        file.close(io);
        try names.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sortUnstable([]const u8, names.items, {}, lessThan);
    return names.items;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

const Theme = struct { dark: bool, name: []const u8 };

fn themeList(themes: Themes) []const Theme {
    return switch (themes) {
        .light => &.{.{ .dark = false, .name = "light" }},
        .dark => &.{.{ .dark = true, .name = "dark" }},
        .both => &.{ .{ .dark = false, .name = "light" }, .{ .dark = true, .name = "dark" } },
    };
}

const DocCounts = struct {
    blocks: u64 = 0,
    images: u64 = 0,
    image_quads: u64 = 0,
    tables: u64 = 0,
    details: u64 = 0,
    code: u64 = 0,
    footnotes: u64 = 0,
    math: u64 = 0,
    diagrams: u64 = 0,
    raw_html: u64 = 0,
};

fn checkDocument(
    io: std.Io,
    arena: std.mem.Allocator,
    out: *std.Io.Writer,
    totals: *Totals,
    gpu: Gpu,
    offscreen: platform.gpu.Offscreen,
    renderer: *platform.gpu.QuadRenderer,
    cache_dir: ?[]const u8,
    options: Options,
    name: []const u8,
) !void {
    const path = try std.fmt.allocPrint(arena, "{s}/{s}/README.md", .{ options.dir, name });
    var system: document_view.TextSystem = undefined;
    try system.init();
    defer system.deinit();
    var view: document_view.DocumentView = undefined;
    try view.init();
    defer view.deinit();
    var parse_arena: core.BoundedArena = try .init(limits.parse_arena_bytes);
    defer parse_arena.deinit();
    try view.shown().loadFile(io, path, &parse_arena);
    var store: app.images.Store = .init(io, cache_dir);
    defer store.deinit();
    store.remote.setEnabled(options.network);

    const data = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(limits.doc_bytes_max));
    totals.documents += 1;
    totals.files_bytes += data.len;
    const doc = &view.shown().doc;
    var doc_counts: DocCounts = .{};
    for (doc.blocks.items(.kind)) |kind| {
        doc_counts.blocks += 1;
        switch (kind) {
            .table => doc_counts.tables += 1,
            .details => doc_counts.details += 1,
            .code => doc_counts.code += 1,
            .math => doc_counts.math += 1,
            .diagram => doc_counts.diagrams += 1,
            .html, .html_div => doc_counts.raw_html += 1,
            else => {},
        }
    }
    doc_counts.images = doc.images.len;
    doc_counts.footnotes = doc.footnote_defs.len;
    if (doc_counts.math > 0 or doc_counts.diagrams > 0) {
        try out.print("{s}: {d} math and {d} diagram blocks are M7/M8 content; they render as their source\n", .{ name, doc_counts.math, doc_counts.diagrams });
    }
    if (doc.images.len > limits.document_images_max) {
        return error.TooManyImages;
    }
    totals.blocks += doc_counts.blocks;
    totals.images += doc_counts.images;
    totals.tables += doc_counts.tables;
    totals.details += doc_counts.details;
    totals.code += doc_counts.code;
    totals.footnotes += doc_counts.footnotes;

    // The app's per-frame image arrays, sized once.
    const slots = try arena.alloc(?u16, limits.document_images_max);
    const textures = try arena.alloc(*platform.gpu.Texture, limits.document_images_max);
    const uploads = try arena.alloc(platform.gpu.ImageUpload, limits.document_images_max);
    const visible = try arena.alloc(u32, limits.document_images_max);
    var list = try DrawList.init(arena);
    defer list.deinit(arena);

    for (themeList(options.themes)) |theme| {
        // Plan and decode this theme's sources (`<picture>`/theme-only markers), then upload.
        _ = store.plan(view.shown(), null, path, theme.dark);
        store.decodeSync(io, view.shown());
        const plan = &view.shown().image_plan;
        var visible_count: u32 = 0;
        var local_missing: u32 = 0;
        var remote_missing: u32 = 0;
        var remote_undecodable: u32 = 0;
        var hidden: u32 = 0;
        var ready: u32 = 0;
        for (0..plan.count) |index_usize| {
            const i: u32 = @intCast(index_usize);
            const entry = plan.entries[i];
            const kind = plan.kinds[i];
            switch (entry.status) {
                .ready => {
                    ready += 1;
                    visible[visible_count] = i;
                    visible_count += 1;
                },
                .pending => {
                    visible[visible_count] = i;
                    visible_count += 1;
                },
                .hidden => hidden += 1,
                .missing => switch (kind) {
                    .local => local_missing += 1,
                    .remote => remote_missing += 1,
                    else => {},
                },
                .undecodable => switch (kind) {
                    .remote => remote_undecodable += 1,
                    else => local_missing += 1,
                },
            }
        }
        @memset(slots, null);
        var frame_textures: app.images.FrameTextures = .{
            .slots = slots,
            .textures = textures,
            .uploads = uploads,
        };
        _ = store.prepare(view.shown(), gpu.imageTextures(), visible[0..visible_count], slots, &frame_textures);
        if (local_missing > 0) {
            try out.print("{s} {s}: {d} local image(s) missing\n", .{ name, theme.name, local_missing });
            return error.LocalImageMissing;
        }
        if (remote_undecodable > 0) {
            try out.print("{s} {s}: {d} remote image body is not decodable\n", .{ name, theme.name, remote_undecodable });
            return error.RemoteImageUndecodable;
        }

        // A decode or upload can change the box: lay out after `prepare` (images_stale re-lays).
        const height = try view.ensureLayout(&system, width_px, 1);
        if (view.layout_error != null) return error.LayoutFailed;
        const shown = view.shown();
        if (shown.document.laid_count != shown.doc.tops.items.len) {
            try out.print("{s} {s}: {d} of {d} top-level blocks laid out\n", .{
                name, theme.name, shown.document.laid_count, shown.doc.tops.items.len,
            });
            return error.BlockNotLaid;
        }
        var bands: u64 = 0;
        var image_quads: u64 = 0;
        const stats = try renderAllBands(&system, &view, &list, gpu, offscreen, renderer, slots, &frame_textures, height, theme.dark, false, &bands, &image_quads, null, null);
        _ = stats;
        totals.bands += bands;
        doc_counts.image_quads = image_quads;
        totals.image_quads += image_quads;
        // Every visible image has a texture: its quad can be drawn. A pending remote image is
        // the supported placeholder, not a failure.
        // A quad can repeat across a band boundary, so only "none at all" is a failure.
        if (ready > 0 and image_quads == 0) {
            var drawable: u64 = 0;
            for (0..plan.count) |i| if (plan.entries[i].drawable) {
                drawable += 1;
            };
            try out.print("{s} {s}: no image quad (ready {d}, drawable {d}, textures {d})\n", .{
                name, theme.name, ready, drawable, frame_textures.texture_count,
            });
            return error.ImageNotDrawn;
        }

        try out.print(
            "{s} {s}: {d} B, {d} blocks, {d} px, {d} bands; images {d} (ready {d}, pending {d}, hidden {d}, missing {d}/{d}), quads {d}; tables {d}, code {d}, details {d}, footnotes {d}, html {d}\n",
            .{
                name,            theme.name, height, shown.document.laid_count, height,
                bands,           plan.count, ready,  visible_count - ready,
                hidden,          local_missing, remote_missing, image_quads,
                doc_counts.tables, doc_counts.code, doc_counts.details, doc_counts.footnotes, doc_counts.raw_html,
            },
        );

        // `--png`: stitch the top of the document (the default `<details>` state).
        if (options.png) {
            const rgba = try arena.alloc(u8, @as(usize, width_px) * png_rows_max * 4);
            var stitched: u32 = 0;
            var stitch_bands: u64 = 0;
            var stitch_quads: u64 = 0;
            _ = try renderAllBands(&system, &view, &list, gpu, offscreen, renderer, slots, &frame_textures, height, theme.dark, true, &stitch_bands, &stitch_quads, rgba, &stitched);
            const output = try std.fmt.allocPrint(arena, "zig-out/corpus/{s}.{s}.png", .{ name, theme.name });
            try writePng(io, arena, output, .{ .width_px = width_px, .height_px = stitched }, rgba[0..@as(usize, width_px) * stitched * 4]);
            try out.print("{s} {s}: wrote {s} ({d}×{d})\n", .{ name, theme.name, output, width_px, stitched });
        }

        // `<details>`: open all of them, then close all, and render every band too (M5 task 4).
        if (doc.details.items.len > 0) {
            const count = @min(doc.details.items.len, @as(usize, limits.details_max));
            @memset(view.details.states[0..count], 1);
            view.details.serial +%= 1;
            const open_height = try view.ensureLayout(&system, width_px, 1);
            var open_bands: u64 = 0;
            var open_quads: u64 = 0;
            _ = try renderAllBands(&system, &view, &list, gpu, offscreen, renderer, slots, &frame_textures, open_height, theme.dark, false, &open_bands, &open_quads, null, null);
            @memset(view.details.states[0..count], 2);
            view.details.serial +%= 1;
            const closed_height = try view.ensureLayout(&system, width_px, 1);
            var closed_bands: u64 = 0;
            var closed_quads: u64 = 0;
            _ = try renderAllBands(&system, &view, &list, gpu, offscreen, renderer, slots, &frame_textures, closed_height, theme.dark, false, &closed_bands, &closed_quads, null, null);
            try out.print("{s} {s}: details {d} open {d} px / closed {d} px ({d} / {d} bands); the content is laid out both ways\n", .{
                name, theme.name, doc.details.items.len, open_height, closed_height, open_bands, closed_bands,
            });
            // Back to the document's own `open` attributes for the next theme.
            @memset(view.details.states[0..count], 0);
            view.details.serial +%= 1;
        }
    }
}

const BandStats = struct { instances: u64 = 0 };

/// Builds one frame per `band_px` slice of the page (M5's exit). `collect` copies the readback
/// rows into `png` (the top of the document) and advances `png_rows`; without it the frame is
/// submitted and drained, which still records and runs the production draw path.
fn renderAllBands(
    system: *document_view.TextSystem,
    view: *document_view.DocumentView,
    list: *DrawList,
    gpu: Gpu,
    offscreen: platform.gpu.Offscreen,
    renderer: *platform.gpu.QuadRenderer,
    slots: []?u16,
    frame_textures: *app.images.FrameTextures,
    height: u32,
    dark: bool,
    collect: bool,
    bands_out: *u64,
    image_quads_out: *u64,
    png: ?[]u8,
    png_rows: ?*u32,
) !BandStats {
    var stats: BandStats = .{};
    var start: u32 = 0;
    var first = true;
    while (start < height) {
        const rows = @min(band_px, height - start);
        const viewport: document_view.Viewport = .{
            .size = .{ .width_px = width_px, .height_px = rows },
            .scale = 1,
            .scheme = if (dark) .dark else .light,
            .scroll_64 = @as(i32, @intCast(start)) * 64,
            .images = .{ .slots = slots },
            .image_textures = frame_textures.textures[0..frame_textures.texture_count],
            .image_uploads = if (first) frame_textures.uploads[0..frame_textures.upload_count] else &.{},
        };
        var shortfall: document_view.Shortfall = .{};
        const frame = view.buildFrame(system, list, viewport, &shortfall);
        if (shortfall.any()) {
            std.debug.print("band at {d} px ({d} rows): glyphs_skipped {d}, instances_full {}, segments_full {}\n", .{
                start, rows, shortfall.glyphs_skipped, shortfall.instances_full, shortfall.segments_full,
            });
            return error.BandIncomplete;
        }
        var quads: u64 = 0;
        for (frame.instances) |instance| {
            if (instance.kind == .image) quads += 1;
        }
        stats.instances += frame.instances.len;
        image_quads_out.* += quads;
        if (collect and start < png_rows_max) {
            const rgba = try gpu.renderAndRead(offscreen, renderer, frame);
            defer gpu.unmapOffscreen(offscreen);
            const copy = @min(rows, png_rows_max - start);
            const row_bytes = @as(usize, width_px) * 4;
            const offset = @as(usize, png_rows.?.*) * row_bytes;
            @memcpy(png.?[offset..][0 .. @as(usize, copy) * row_bytes], rgba[0 .. @as(usize, copy) * row_bytes]);
            png_rows.?.* += copy;
        } else {
            try gpu.drawOffscreen(offscreen, renderer, frame);
            try gpu.waitIdle();
        }
        first = false;
        start += rows;
        bands_out.* += 1;
    }
    return stats;
}

fn writePng(io: std.Io, arena: std.mem.Allocator, path: []const u8, header: render.png.Header, rgba: []const u8) !void {
    const scratch = try arena.alloc(u8, render.png.encodeScratchBytes(header));
    var file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var writer = std.Io.File.Writer.init(file, io, &buffer);
    try render.png.encode(&writer.interface, header, rgba, scratch);
    try writer.interface.flush();
}

fn fuzzCorpus(io: std.Io, arena: std.mem.Allocator, out: *std.Io.Writer, names: []const []const u8, options: Options) !void {
    var system: document_view.TextSystem = undefined;
    try system.init();
    defer system.deinit();
    var view: document_view.DocumentView = undefined;
    try view.init();
    defer view.deinit();
    var parse_arena: core.BoundedArena = try .init(limits.parse_arena_bytes);
    defer parse_arena.deinit();
    const buffer = try arena.alloc(u8, limits.doc_bytes_max);

    var parsed: u64 = 0;
    var parse_errors: u64 = 0;
    var layout_errors: u64 = 0;
    var layouts: u64 = 0;
    for (names, 0..) |name, doc_index| {
        const path = try std.fmt.allocPrint(arena, "{s}/{s}/README.md", .{ options.dir, name });
        const source = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(limits.doc_bytes_max));
        var prng = std.Random.DefaultPrng.init(0x6d647220 + doc_index);
        const random = prng.random();
        for (0..options.fuzz) |i| {
            const len = mutate(random, source, buffer);
            view.shown().loadBytes(io, buffer[0..len], &parse_arena) catch |err| {
                parse_errors += 1;
                if (i == 0) try out.print("  {s}: parse error on mutation 0: {t}\n", .{ name, err });
                continue;
            };
            parsed += 1;
            // A fresh parse does not bump the layout key; force a layout (and forget a failed
            // width the previous mutation left, or `ensureLayout` would keep the old layout).
            view.laid_width_px = 0;
            view.laid_scale = 0;
            view.failed_width_px = 0;
            view.failed_scale = 0;
            view.layout_error = null;
            _ = view.ensureLayout(&system, width_px, 1) catch |err| {
                layout_errors += 1;
                if (i == 0) try out.print("  {s}: layout error on mutation 0: {t}\n", .{ name, err });
                continue;
            };
            layouts += 1;
        }
        try out.print("fuzz {s}: {d} mutations\n", .{ name, options.fuzz });
    }
    try out.print(
        "fuzz: {d} parsed, {d} layouts, {d} parse errors, {d} layout errors (all explicit; no crash)\n",
        .{ parsed, layouts, parse_errors, layout_errors },
    );
    try out.flush();
}

/// Copies `source` into `out` and applies 1–4 edits: a byte flip, a deletion, random bytes, or
/// a duplicated range. Never empty, never past `out.len`.
fn mutate(random: std.Random, source: []const u8, out: []u8) usize {
    const source_len = @min(source.len, out.len);
    @memcpy(out[0..source_len], source[0..source_len]);
    var len = @max(source_len, 1);
    const edits = 1 + random.uintLessThan(u8, 4);
    for (0..edits) |_| {
        switch (random.uintLessThan(u8, 5)) {
            0 => {
                if (len > 0) out[random.uintLessThan(usize, len)] = random.int(u8);
            },
            1 => {
                if (len > 1) {
                    const at = random.uintLessThan(usize, len);
                    const count = 1 + random.uintLessThan(usize, @min(len - at, 32));
                    std.mem.copyForwards(u8, out[at..][0 .. len - at - count], out[at + count .. len]);
                    len -= count;
                }
            },
            2 => {
                const room = out.len - len;
                if (room > 0) {
                    const at = random.uintAtMost(usize, len);
                    const count = 1 + random.uintLessThan(usize, @min(@as(usize, 16), room));
                    std.mem.copyBackwards(u8, out[at + count .. len + count], out[at..len]);
                    for (out[at..][0..count]) |*byte| byte.* = random.int(u8);
                    len += count;
                }
            },
            3 => {
                if (len > 0) {
                    const at = random.uintLessThan(usize, len);
                    const count = 1 + random.uintLessThan(usize, @min(len - at, 64));
                    const room = out.len - len;
                    const copy = @min(count, room);
                    if (copy > 0) {
                        std.mem.copyBackwards(u8, out[len..][0..copy], out[at..][0..copy]);
                        len += copy;
                    }
                }
            },
            else => {
                if (len > 0) {
                    const at = random.uintLessThan(usize, len);
                    const count = 1 + random.uintLessThan(usize, @min(len - at, 8));
                    @memset(out[at..][0..count], random.int(u8));
                }
            },
        }
    }
    return len;
}
