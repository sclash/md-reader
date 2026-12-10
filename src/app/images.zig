//! Image statuses, decode job flow and frame textures (DESIGN §6/§7/§14; M5 tasks 1c/3). The
//! control plane's side: `plan` resolves each IR image against the document's directory or URL,
//! reuses cached bitmaps, and fills `Generation.image_plan`; `nextJob` hands one source at a time
//! to the workers; `apply` stores a result and bumps the layout generation; `prepare` maps the
//! visible entries to GPU textures and the uploads their first frame needs; `setRemoteEnabled`
//! re-resolves remote entries for `:set remoteimages`.
//!
//! Lifetimes: a job's source slices point into its target generation's IR, and a remote job's
//! fetcher points into this store. `Generation.image_jobs` counts them, and
//! `app.Session.requestReload` doesn't launch a parse into a generation with jobs. A plan's serial
//! makes a result stale when a newer version was planned meanwhile; its bitmap is still cached
//! (keyed by source), but it never touches the new plan's entries.
//!
//! Back-of-envelope: a plan reads one href and hashes it per image (≈ 0.1 µs); the decoded cache
//! lookup is a linear scan of 512 stamps (≈ 0.2 µs) per image per version, not per frame. The
//! frame path walks only the visible image fragments (≈ 10) and does one cache lookup each
//! (≈ 2 µs), plus a texture creation only the first time an image is drawn.
const std = @import("std");
const limits = @import("limits");
const core = @import("core");
const image = @import("image");
const layout = @import("layout");
const platform = @import("platform");
const document_view = @import("document_view.zig");
const image_jobs = @import("image_jobs.zig");

const gpu = platform.gpu;
const assert = std.debug.assert;
const log = std.log.scoped(.images);
const Generation = document_view.Generation;

/// The process's decoded bitmaps, shared by every document, and the remote fetcher (one HTTP
/// client and disk cache for the process). A bitmap is allocated by the worker with
/// `std.heap.smp_allocator` (image decoding is AGENTS.md's flagged allocation exception) and freed
/// here when the LRU evicts it.
pub const Store = struct {
    decoded: image.cache.Cache(image.decode.Bitmap, limits.image_cache_entries_max),
    remote: image.remote.Fetcher,

    /// `cache_dir`: where remote images are cached on disk (null disables only the disk cache).
    pub fn init(io: std.Io, cache_dir: ?[]const u8) Store {
        return .{
            .decoded = .init(std.heap.smp_allocator, limits.image_cache_bytes),
            .remote = .init(io, cache_dir),
        };
    }

    pub fn deinit(store: *Store) void {
        store.remote.deinit();
        store.decoded.deinit();
    }

    /// Resolves every image of `target`'s IR, reusing cached bitmaps, and sets its image table for
    /// the layout that follows. Returns whether any entry changed (so the caller reports it).
    pub fn plan(store: *Store, target: *Generation, previous: ?*const Generation, path: []const u8) bool {
        assert(target.filled);
        const image_plan = &target.image_plan;
        const prior: ?*const Generation.ImagePlan = if (previous) |shown| &shown.image_plan else null;
        const ir = &target.doc;
        const dir = image.source.directory(path);
        const count: u32 = @intCast(@min(ir.images.len, limits.document_images_max));
        if (ir.images.len > limits.document_images_max) {
            log.warn("{d} images; only the first {d} are decoded (the rest stay placeholders)", .{ ir.images.len, limits.document_images_max });
        }
        // A new version keeps the previous version's image generation when every source and box
        // is unchanged, so `layoutUpTo` can still reuse blocks (a live edit with images).
        var changed = if (prior) |shown| count != shown.count else true;
        target.images.generation = if (previous) |shown| shown.images.generation else 0;
        for (0..count) |index_usize| {
            const index: u32 = @intCast(index_usize);
            const href = ir.linkHref(ir.images.items(.src)[index]);
            var kind = image.source.kind(href);
            // A remote URL that doesn't parse (a raw space, no host) is not fetchable: mark it
            // broken now rather than queueing a job that can only fail.
            if (kind == .remote and !image.source.validRemote(href)) kind = .invalid;
            const key = image.source.key(dir, href);
            const same_source = if (prior) |shown| index < shown.count and shown.keys[index] == key else false;
            const prior_entry = if (same_source) prior.?.entries[index] else layout.images.Entry{};
            var entry: layout.images.Entry = .{};
            entry.status = switch (kind) {
                .remote => blk: {
                    // With remote images off the placeholder shows the alt text and host; a
                    // bitmap cached before the switch is not drawn either (DESIGN §17).
                    if (!store.remote.isEnabled()) break :blk .pending;
                    if (store.decoded.get(key)) |bitmap| {
                        entry.intrinsic = .{
                            .width_css_px = @floatFromInt(bitmap.width),
                            .height_css_px = @floatFromInt(bitmap.height),
                        };
                        break :blk .ready;
                    }
                    break :blk .pending;
                },
                .invalid => .undecodable,
                .local, .data => blk: {
                    if (store.decoded.get(key)) |bitmap| {
                        entry.intrinsic = .{
                            .width_css_px = @floatFromInt(bitmap.width),
                            .height_css_px = @floatFromInt(bitmap.height),
                        };
                        break :blk .ready;
                    }
                    break :blk .pending;
                },
            };
            // A texture survives a version if the source didn't change; only a decoded entry can
            // be drawable (from a matched bitmap or texture), so a cache miss falls back to the
            // placeholder rather than a blank frame.
            entry.drawable = same_source and prior_entry.drawable and entry.status == .ready;
            if (!same_source or !sameEntry(entry, prior_entry)) changed = true;
            image_plan.entries[index] = entry;
            image_plan.keys[index] = key;
            image_plan.kinds[index] = kind;
        }
        image_plan.count = count;
        image_plan.next = 0;
        image_plan.dir = dir;
        image_plan.plan +%= 1;
        if (image_plan.plan == 0) image_plan.plan = 1;
        if (changed) bump(target);
        target.images = .{ .entries = image_plan.entries[0..count], .generation = target.images.generation };
        return changed;
    }

    /// The next image `target` should decode, or null when its plan is exhausted. Takes one job
    /// slot: the caller submits it and increments `target.image_jobs` (done here).
    pub fn nextJob(store: *Store, target: *Generation) ?image_jobs.Job {
        const image_plan = &target.image_plan;
        if (image_plan.count == 0) return null;
        while (image_plan.next < image_plan.count) {
            const index = image_plan.next;
            image_plan.next += 1;
            if (image_plan.entries[index].status != .pending) continue;
            const kind = image_plan.kinds[index];
            if (kind == .remote and !store.remote.isEnabled()) continue;
            if (kind != .local and kind != .data and kind != .remote) continue;
            const href = target.doc.linkHref(target.doc.images.items(.src)[index]);
            const source: image.jobs.Source = switch (kind) {
                .local => .{ .local = .{ .href = href, .dir = image_plan.dir } },
                .data => .{ .data = href },
                .remote => .{ .remote = .{ .href = href, .fetcher = &store.remote } },
                else => unreachable,
            };
            target.image_jobs += 1;
            return .{
                .doc = undefined, // The caller sets it: this module doesn't know the table id.
                .index = index,
                .plan = image_plan.plan,
                .key = image_plan.keys[index],
                .target = target,
                .source = source,
            };
        }
        return null;
    }

    /// Stores a finished job's bitmap and updates its plan if it is still current. Returns whether
    /// a layout-visible entry changed (so the caller redraws).
    pub fn apply(store: *Store, result: image_jobs.Result) bool {
        const target = result.target;
        assert(target.image_jobs > 0);
        target.image_jobs -= 1;
        var outcome = result.outcome;
        switch (outcome) {
            .decoded => |*bitmap| {
                _ = store.decoded.put(result.key, bitmap.*) catch |err| switch (err) {
                    error.TooLarge => bitmap.deinit(store.decoded.allocator),
                };
                outcome = .missing; // The cache owns the bitmap now.
            },
            else => {},
        }
        const image_plan = &target.image_plan;
        if (image_plan.plan != result.plan or result.index >= image_plan.count) return false;
        // `:set remoteimages=off` while this job ran: the bytes are cached above, but the plan
        // keeps the placeholder so the off state is what the next layout measures.
        if (image_plan.kinds[result.index] == .remote and !store.remote.isEnabled()) return false;
        const old = image_plan.entries[result.index];
        var entry = old;
        switch (result.outcome) {
            .decoded => |bitmap| {
                entry.status = .ready;
                entry.intrinsic = .{
                    .width_css_px = @floatFromInt(bitmap.width),
                    .height_css_px = @floatFromInt(bitmap.height),
                };
            },
            .missing => {
                entry.status = .missing;
                entry.intrinsic = .{};
                entry.drawable = false;
            },
            .undecodable, .out_of_memory => {
                entry.status = .undecodable;
                entry.intrinsic = .{};
                entry.drawable = false;
            },
        }
        if (sameEntry(entry, old)) return false;
        image_plan.entries[result.index] = entry;
        bump(target);
        return true;
    }

    /// `:set remoteimages=on|off`: flips the fetcher and re-resolves every remote entry of
    /// `target`'s plan. Off returns the entries to the measured placeholder (the box and its
    /// label), on reuses a cached bitmap or rewinds the cursor so `nextJob` fetches it. Returns
    /// whether an entry the layout sees changed. One call per shown document; the plan's serial is
    /// left alone, so in-flight local decodes still land.
    pub fn setRemoteEnabled(store: *Store, target: *Generation, on: bool) bool {
        store.remote.setEnabled(on);
        const image_plan = &target.image_plan;
        var changed = false;
        for (0..image_plan.count) |index_usize| {
            const index: u32 = @intCast(index_usize);
            if (image_plan.kinds[index] != .remote) continue;
            const entry = &image_plan.entries[index];
            const old = entry.*;
            entry.status = .pending;
            entry.intrinsic = .{};
            entry.drawable = false;
            if (on) {
                if (store.decoded.get(image_plan.keys[index])) |bitmap| {
                    entry.status = .ready;
                    entry.intrinsic = .{
                        .width_css_px = @floatFromInt(bitmap.width),
                        .height_css_px = @floatFromInt(bitmap.height),
                    };
                } else {
                    image_plan.next = @min(image_plan.next, index);
                }
            }
            if (!sameEntry(old, entry.*)) changed = true;
        }
        if (changed) bump(target);
        return changed;
    }

    /// Decodes every pending image of `target` on this thread (headless renders have no workers).
    pub fn decodeSync(store: *Store, io: std.Io, target: *Generation) void {
        while (store.nextJob(target)) |job| {
            const outcome = image.jobs.run(io, store.decoded.allocator, job.source);
            _ = store.apply(.{ .doc = job.doc, .index = job.index, .plan = job.plan, .key = job.key, .target = target, .outcome = outcome });
        }
    }

    /// Maps the visible image indices to textures, creating and queueing uploads for the ones
    /// drawn for the first time. `slots` is indexed by IR image index and starts all null.
    /// Returns whether a layout-visible change happened (an entry became drawable, or needs a
    /// re-decode because its bitmap was evicted).
    pub fn prepare(
        store: *Store,
        target: *Generation,
        textures: *gpu.ImageTextures,
        visible: []const u32,
        slots: []?u16,
        out: *FrameTextures,
    ) bool {
        const image_plan = &target.image_plan;
        var changed = false;
        for (visible) |index| {
            if (index >= image_plan.count or index >= slots.len) continue;
            const entry = &image_plan.entries[index];
            if (entry.status != .ready) continue;
            const key = image_plan.keys[index];
            var texture = textures.get(key);
            if (texture == null) {
                const bitmap = store.decoded.get(key) orelse {
                    // Both the pixels and the texture are gone (cache pressure): decode again.
                    if (entry.status == .ready) {
                        entry.status = .pending;
                        entry.drawable = false;
                        image_plan.next = @min(image_plan.next, index);
                        bump(target);
                        changed = true;
                    }
                    continue;
                };
                texture = textures.ensure(key, bitmap.width, bitmap.height) catch continue;
                assert(out.upload_count < out.uploads.len);
                out.uploads[out.upload_count] = .{ .texture = texture.?, .pixels = bitmap.pixels, .width = bitmap.width, .height = bitmap.height };
                out.upload_count += 1;
            }
            if (!entry.drawable) {
                entry.drawable = true;
                bump(target);
                changed = true;
            }
            assert(out.texture_count < out.textures.len);
            slots[index] = @intCast(out.texture_count);
            out.textures[out.texture_count] = texture.?;
            out.texture_count += 1;
        }
        return changed;
    }

    fn sameEntry(a: layout.images.Entry, b: layout.images.Entry) bool {
        return a.status == b.status and a.drawable == b.drawable and
            a.intrinsic.width_css_px == b.intrinsic.width_css_px and a.intrinsic.height_css_px == b.intrinsic.height_css_px and
            a.attribute.width_css_px == b.attribute.width_css_px and a.attribute.height_css_px == b.attribute.height_css_px;
    }

    fn bump(target: *Generation) void {
        target.images.generation +%= 1;
        if (target.images.generation == 0) target.images.generation = 1;
    }
};

/// The frame's image slots, textures and first-frame uploads: arrays owned by the caller (the
/// app's session, sized `limits.document_images_max`).
pub const FrameTextures = struct {
    slots: []?u16,
    textures: []*gpu.Texture,
    uploads: []gpu.ImageUpload,
    texture_count: u32 = 0,
    upload_count: u32 = 0,
};

const testing = std.testing;

/// A 1×1 PNG as a data URL, the same bytes the IMAGE tests use.
const data_url = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAFgwJ/lG+0WQAAAABJRU5ErkJggg==";

test "images: plan, a stale result, decode, and the box the layout reserves" {
    var system: document_view.TextSystem = undefined;
    try system.init();
    defer system.deinit();
    var view: document_view.DocumentView = undefined;
    try view.initFromSource(testing.io, "![dot](data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAFgwJ/lG+0WQAAAABJRU5ErkJggg==)\n");
    defer view.deinit();
    var store: Store = .init(testing.io, null);
    defer store.deinit();
    const generation = view.shown();
    try testing.expect(store.plan(generation, null, ""));
    try testing.expectEqual(layout.images.Status.pending, generation.image_plan.entries[0].status);
    try testing.expect(generation.images.generation > 0);

    const job = store.nextJob(generation).?;
    try testing.expect(job.source == .data);
    // A result from another plan only fills the cache: it must not touch the current entries.
    _ = store.apply(.{ .doc = 0, .index = job.index, .plan = job.plan -% 1, .key = job.key, .target = generation, .outcome = .missing });
    try testing.expectEqual(layout.images.Status.pending, generation.image_plan.entries[0].status);
    try testing.expectEqual(@as(u32, 0), generation.image_jobs);
    generation.image_jobs += 1; // The stale result consumed the counted slot; this is the real one.
    const outcome = image.jobs.run(testing.io, store.decoded.allocator, job.source);
    try testing.expect(store.apply(.{ .doc = 0, .index = job.index, .plan = job.plan, .key = job.key, .target = generation, .outcome = outcome }));
    try testing.expectEqual(layout.images.Status.ready, generation.image_plan.entries[0].status);
    try testing.expectEqual(@as(f32, 1), generation.image_plan.entries[0].intrinsic.width_css_px);
    try testing.expectEqual(@as(u32, 0), generation.image_jobs);

    _ = try view.ensureLayout(&system, 900, 1);
    try testing.expectEqual(generation.images.generation, generation.document.image_generation);
    const fragment = for (generation.document.fragments[0..generation.document.counts.fragments]) |candidate| {
        if (candidate.kind == .image) break candidate;
    } else unreachable;
    try testing.expectEqual(@as(i32, 64), fragment.width_64);
    try testing.expectEqual(@as(i32, 64), fragment.height_64);
    try testing.expectEqual(@as(u32, 0), fragment.image);
}

test "images: an unchanged image keeps its generation and drawable state across versions" {
    var system: document_view.TextSystem = undefined;
    try system.init();
    defer system.deinit();
    const source_text = "![dot](data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAFgwJ/lG+0WQAAAABJRU5ErkJggg==)\n";
    var view: document_view.DocumentView = undefined;
    try view.initFromSource(testing.io, source_text);
    defer view.deinit();
    var store: Store = .init(testing.io, null);
    defer store.deinit();
    const shown = view.shown();
    _ = store.plan(shown, null, "");
    store.decodeSync(testing.io, shown);
    // What `prepare` does once a texture exists for the image.
    shown.image_plan.entries[0].drawable = true;
    shown.images.generation +%= 1;
    var parse_arena: core.BoundedArena = try .init(limits.parse_arena_bytes);
    defer parse_arena.deinit();
    try view.back().loadBytes(testing.io, source_text, &parse_arena);
    const changed = store.plan(view.back(), shown, "");
    try testing.expect(!changed);
    try testing.expect(view.back().image_plan.entries[0].drawable);
    try testing.expectEqual(shown.images.generation, view.back().images.generation);
}

test "images: remote entries queue only while enabled, and off keeps the placeholder" {
    var system: document_view.TextSystem = undefined;
    try system.init();
    defer system.deinit();
    var view: document_view.DocumentView = undefined;
    try view.initFromSource(testing.io, "![badge](https://example.com/badge.png)\n");
    defer view.deinit();
    var store: Store = .init(testing.io, null);
    defer store.deinit();
    const generation = view.shown();
    store.remote.setEnabled(false);
    _ = store.plan(generation, null, "");
    try testing.expectEqual(layout.images.Status.pending, generation.image_plan.entries[0].status);
    try testing.expect(store.nextJob(generation) == null);

    // On: the same entry is re-armed; `nextJob` produces a remote source (not run here).
    _ = store.setRemoteEnabled(generation, true);
    const job = store.nextJob(generation).?;
    try testing.expect(job.source == .remote);
    // Off again while that job is "in flight": its result must not make the entry ready.
    _ = store.setRemoteEnabled(generation, false);
    try testing.expect(!store.apply(.{ .doc = 0, .index = job.index, .plan = job.plan, .key = job.key, .target = generation, .outcome = .missing }));
    try testing.expectEqual(layout.images.Status.pending, generation.image_plan.entries[0].status);
    try testing.expectEqual(@as(u32, 0), generation.image_jobs);
}

test "images: missing and undecodable sources become broken entries" {
    var system: document_view.TextSystem = undefined;
    try system.init();
    defer system.deinit();
    var view: document_view.DocumentView = undefined;
    try view.initFromSource(testing.io, "![gone](gone.png)\n\n![bad](data:image/png;base64,AAAA)\n");
    defer view.deinit();
    var store: Store = .init(testing.io, null);
    defer store.deinit();
    const generation = view.shown();
    _ = store.plan(generation, null, "");
    store.decodeSync(testing.io, generation);
    try testing.expectEqual(layout.images.Status.missing, generation.image_plan.entries[0].status);
    try testing.expectEqual(layout.images.Status.undecodable, generation.image_plan.entries[1].status);
    try testing.expectEqual(@as(u32, 0), generation.image_jobs);
    _ = try view.ensureLayout(&system, 900, 1);
    // Both keep the placeholder (no texture) and the broken border.
    var broken = false;
    for (generation.document.rects[0..generation.document.counts.rects]) |rect| {
        if (rect.fill == .bg_muted and rect.border_paint == .border_danger_emphasis) broken = true;
    }
    try testing.expect(broken);
}

test "images: the data URL helper and key are shared with the job module" {
    try testing.expect(image.source.parseData(data_url) != null);
    const key = image.source.key("", data_url);
    try testing.expectEqual(key, image.source.key("/other", data_url));
}
