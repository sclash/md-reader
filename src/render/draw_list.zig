//! Draw list (DESIGN §7): one flat array of instanced quads per frame, built on the CPU and
//! submitted by platform/gpu.zig in one draw call. Pure data: no GPU types, no allocation after
//! `init` (the instance array is sized to `limits.draw_instances_max` there).
//!
//! Coordinates are physical pixels with the origin at the target's top-left. Colours are
//! sRGB-encoded with straight alpha, as the theme stores them, and stay encoded to the UNORM target
//! (ADR-021: nothing decodes them; blending happens on encoded values, as in Chrome).
//!
//! Clipping (M2 task 5d, user's choice: scissor segments): the instances form consecutive
//! segments, each drawn with an optional clip rectangle (a scroll container's padding box), which
//! the GPU code turns into one scissored draw per segment. Exact for every primitive and pipeline.
//! Measured on the 4K README bench: 41 segments a frame cost nothing beyond noise (submit p50
//! 0.10–0.12 ms against 0.12 with one draw).
//!
//! Fault model: a full list returns `error.DrawListFull` and keeps what it has, so the frame
//! still draws everything pushed before the limit. The caller reports it (a limit is never silent).
const std = @import("std");
const limits = @import("limits");

const assert = std.debug.assert;

/// Matches the constants in shaders/quad.frag.
pub const Kind = enum(u32) {
    rect = 0,
    mask_glyph = 1,
    color_glyph = 2,
    /// A rounded box filled top to bottom from `color` to `border_color` (no border): a hint
    /// label's background (CSS `linear-gradient(to bottom, …)`).
    gradient = 3,
    /// A blurred rounded box (CSS `box-shadow`): the quad is the shape grown by `border_px`, the
    /// blur radius, on every side; the Gaussian's sigma is half of it, as CSS defines blur.
    shadow = 4,
    /// A decoded image, sampled from the frame's image texture for `texel_x` (M5 task 1c). The
    /// atlas fields are repurposed: `texel_x` is the slot in `gpu.Frame.images` (the GPU binds
    /// that texture for this instance), not a UV origin; the shader turns the quad's corner into
    /// UV 0..1 (`texel_width`/`texel_height` are 1).
    image = 5,
    /// Mermaid flowchart shapes (M8, DESIGN §13), painted by the fragment shader's SDF branches.
    diamond = 6,
    hexagon = 7,
    parallelogram = 8,
    parallelogram_alt = 9,
    trapezoid = 10,
    trapezoid_alt = 11,
    ellipse = 12,
    triangle = 13,
    /// A pie sector (M8 task 8b). The quad is the circle's bounding box; `radius_px` is the
    /// sector's radius and `texel_x`/`texel_y` encode the start and sweep as 1/65535 turns
    /// (clockwise from 12 o'clock). `border_px` is the slice's stroke, centred on the arc.
    sector = 14,
};

/// An sRGB-encoded colour with straight alpha (same bytes as `style.theme.Rgba8`).
pub const Rgba8 = extern struct { r: u8, g: u8, b: u8, a: u8 = 255 };

/// One quad, as the vertex shader reads it (shaders/quad.vert, one attribute per field).
/// 48 B: a 4K screen of text (≈ 10 k glyphs) uploads ≈ 0.5 MB per frame.
pub const Instance = extern struct {
    /// Top-left and size in physical px.
    x_px: f32,
    y_px: f32,
    width_px: f32,
    height_px: f32,
    /// Atlas rectangle in texels (glyphs: same size as the quad, sampled 1:1).
    texel_x: u16 = 0,
    texel_y: u16 = 0,
    texel_width: u16 = 0,
    texel_height: u16 = 0,
    color: Rgba8,
    border_color: Rgba8 = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
    radius_px: f32 = 0,
    border_px: f32 = 0,
    kind: Kind,
    /// Which corners `radius_px` rounds: bit 0 top-left, 1 top-right, 2 bottom-right, 3
    /// bottom-left (a wrapped inline code background is square where it continues).
    corners: u32 = 0b1111,
    /// A rotated shape (a diagram edge/arrowhead), radians clockwise about the quad's center.
    rotation: f32 = 0,

    comptime {
        assert(@sizeOf(Instance) == 52);
        assert(@offsetOf(Instance, "texel_x") == 16);
        assert(@offsetOf(Instance, "color") == 24);
        assert(@offsetOf(Instance, "radius_px") == 32);
        assert(@offsetOf(Instance, "kind") == 40);
        assert(@offsetOf(Instance, "rotation") == 48);
    }
};

/// A clip rectangle in whole physical px, from the target's top-left (a scroll container's padding
/// box, snapped as Chrome snaps it). It may reach past the target: the GPU code clamps it.
pub const ClipRect = struct {
    x_px: i32,
    y_px: i32,
    width_px: i32,
    height_px: i32,
};

/// The instances from the previous segment's `end` to this `end`, drawn inside `clip` (null: the
/// whole target).
pub const Segment = struct {
    end: u32,
    clip: ?ClipRect,
};

pub const DrawList = struct {
    instances: []Instance,
    len: u32 = 0,
    /// Pushes refused since the last `reset` because the list was full.
    dropped: u32 = 0,
    /// Clip changes refused since the last `reset` because every segment was taken (each scroll
    /// container in view takes one: ≈ 1 000 code blocks in one headless render, M2 review).
    segments_dropped: u32 = 0,
    segments: []Segment,
    segment_len: u32 = 0,
    /// The clip of the instances pushed from here on.
    clip: ?ClipRect = null,

    pub const Error = error{DrawListFull};

    /// Startup allocation: `limits.draw_instances_max` instances (12 MiB) and
    /// `limits.draw_segments_max` segments (24 KiB).
    pub fn init(allocator: std.mem.Allocator) error{OutOfMemory}!DrawList {
        const instances = try allocator.alloc(Instance, limits.draw_instances_max);
        errdefer allocator.free(instances);
        return .{ .instances = instances, .segments = try allocator.alloc(Segment, limits.draw_segments_max) };
    }

    pub fn deinit(list: *DrawList, allocator: std.mem.Allocator) void {
        allocator.free(list.instances);
        allocator.free(list.segments);
        list.* = undefined;
    }

    pub fn reset(list: *DrawList) void {
        list.len = 0;
        list.dropped = 0;
        list.segments_dropped = 0;
        list.segment_len = 0;
        list.clip = null;
    }

    /// Instances pushed from here on are drawn inside `clip` (null: unclipped). Closes the current
    /// segment if it holds instances; if it holds none (a code block whose lines were all culled),
    /// the segment before it goes on when it has the same clip. One segment is always kept free
    /// for `finish`.
    pub fn setClip(list: *DrawList, clip: ?ClipRect) Error!void {
        if (std.meta.eql(clip, list.clip)) return;
        if (list.len > list.segmentStart()) {
            if (list.segment_len + 1 >= list.segments.len) {
                list.segments_dropped += 1;
                return error.DrawListFull;
            }
            list.segments[list.segment_len] = .{ .end = list.len, .clip = list.clip };
            list.segment_len += 1;
        } else if (list.segment_len > 0 and std.meta.eql(list.segments[list.segment_len - 1].clip, clip)) {
            list.segment_len -= 1;
        }
        list.clip = clip;
    }

    /// Closes the last segment and returns them all: they cover `items()` in order.
    pub fn finish(list: *DrawList) []const Segment {
        if (list.len > list.segmentStart()) {
            assert(list.segment_len < list.segments.len); // `setClip` kept one free.
            list.segments[list.segment_len] = .{ .end = list.len, .clip = list.clip };
            list.segment_len += 1;
        }
        assert(list.segment_len == 0 or list.segments[list.segment_len - 1].end == list.len);
        return list.segments[0..list.segment_len];
    }

    fn segmentStart(list: *const DrawList) u32 {
        return if (list.segment_len == 0) 0 else list.segments[list.segment_len - 1].end;
    }

    pub fn items(list: *const DrawList) []const Instance {
        assert(list.len <= list.instances.len);
        return list.instances[0..list.len];
    }

    pub fn push(list: *DrawList, instance: Instance) Error!void {
        assert(instance.width_px >= 0 and instance.height_px >= 0);
        if (list.len == list.instances.len) {
            list.dropped += 1;
            return error.DrawListFull;
        }
        list.instances[list.len] = instance;
        list.len += 1;
    }

    /// A filled rectangle, optionally rounded and bordered (the border is drawn inside the edge).
    /// A decoded image's quad, `slot` indexing the frame's image textures (`gpu.Frame.images`).
    /// The image is drawn over its reserved box, after the block's text, so a placeholder and its
    /// label can still be under it while a layout catches up.
    pub fn image(list: *DrawList, x_px: f32, y_px: f32, width_px: f32, height_px: f32, slot: u16) Error!void {
        assert(x_px >= 0 and y_px >= 0 and width_px >= 0 and height_px >= 0);
        try list.push(.{
            .x_px = x_px,
            .y_px = y_px,
            .width_px = width_px,
            .height_px = height_px,
            .texel_x = slot,
            .texel_width = 1,
            .texel_height = 1,
            .color = .{ .r = 255, .g = 255, .b = 255 }, // Unused: the image texture replaces it.
            .kind = .image,
        });
    }

    pub fn rect(list: *DrawList, x_px: f32, y_px: f32, width_px: f32, height_px: f32, fill: Rgba8, options: RectOptions) Error!void {
        assert(options.radius_px >= 0 and options.border_px >= 0);
        try list.push(.{
            .x_px = x_px,
            .y_px = y_px,
            .width_px = width_px,
            .height_px = height_px,
            .color = fill,
            .border_color = options.border_color,
            .radius_px = options.radius_px,
            .border_px = options.border_px,
            .kind = .rect,
            .corners = options.corners,
            .rotation = options.rotation,
        });
    }

    pub const RectOptions = struct {
        radius_px: f32 = 0,
        /// Bits as `Instance.corners`.
        corners: u4 = 0b1111,
        border_px: f32 = 0,
        border_color: Rgba8 = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        rotation: f32 = 0,
    };
};

test "DrawList: pushes up to its capacity, then refuses and counts" {
    var backing: [3]Instance = undefined;
    var segments: [2]Segment = undefined;
    var list: DrawList = .{ .instances = &backing, .segments = &segments };
    const ink: Rgba8 = .{ .r = 1, .g = 2, .b = 3 };
    try list.rect(0, 0, 10, 10, ink, .{});
    try list.rect(5, 5, 1, 1, ink, .{ .radius_px = 2, .border_px = 1 });
    try list.push(.{ .x_px = 1, .y_px = 2, .width_px = 3, .height_px = 4, .color = ink, .kind = .mask_glyph });
    try std.testing.expectError(error.DrawListFull, list.rect(0, 0, 1, 1, ink, .{}));
    try std.testing.expectEqual(@as(usize, 3), list.items().len);
    try std.testing.expectEqual(@as(u32, 1), list.dropped);
    try std.testing.expectEqual(Kind.mask_glyph, list.items()[2].kind);
    list.reset();
    try std.testing.expectEqual(@as(usize, 0), list.items().len);
    try std.testing.expectEqual(@as(u32, 0), list.dropped);
}

test "DrawList: an image instance carries its texture slot and unit atlas extent" {
    var backing: [1]Instance = undefined;
    var segments: [1]Segment = undefined;
    var list: DrawList = .{ .instances = &backing, .segments = &segments };
    try list.image(1, 2, 30, 20, 7);
    try std.testing.expectEqual(Kind.image, list.items()[0].kind);
    try std.testing.expectEqual(@as(u16, 7), list.items()[0].texel_x);
    try std.testing.expectEqual(@as(u16, 1), list.items()[0].texel_width);
    try std.testing.expectEqual(@as(u16, 1), list.items()[0].texel_height);
    try std.testing.expectEqual(@as(f32, 30), list.items()[0].width_px);
}

test "DrawList: clips split the instances into segments, empty ones left out" {
    var backing: [8]Instance = undefined;
    var segments: [4]Segment = undefined;
    var list: DrawList = .{ .instances = &backing, .segments = &segments };
    const ink: Rgba8 = .{ .r = 1, .g = 2, .b = 3 };
    const box: ClipRect = .{ .x_px = 10, .y_px = 20, .width_px = 30, .height_px = 40 };
    try list.setClip(box); // nothing before it: no empty segment
    try list.rect(0, 0, 1, 1, ink, .{});
    try list.rect(0, 0, 1, 1, ink, .{});
    try list.setClip(box); // the same clip: the segment goes on
    try list.setClip(null);
    try list.rect(0, 0, 1, 1, ink, .{});
    try list.setClip(.{ .x_px = 0, .y_px = 0, .width_px = 1, .height_px = 1 });
    try list.setClip(null); // a clip with nothing drawn in it leaves no segment
    try list.rect(0, 0, 1, 1, ink, .{});
    const done = list.finish();
    try std.testing.expectEqual(@as(usize, 2), done.len);
    try std.testing.expectEqual(Segment{ .end = 2, .clip = box }, done[0]);
    try std.testing.expectEqual(Segment{ .end = 4, .clip = null }, done[1]);
    try std.testing.expectEqual(@as(usize, 2), list.finish().len); // idempotent
    list.reset();
    try std.testing.expectEqual(@as(usize, 0), list.finish().len);
}

test "DrawList: a full segment list refuses a new clip and keeps one segment for finish" {
    var backing: [8]Instance = undefined;
    var segments: [2]Segment = undefined;
    var list: DrawList = .{ .instances = &backing, .segments = &segments };
    const ink: Rgba8 = .{ .r = 1, .g = 2, .b = 3 };
    const box: ClipRect = .{ .x_px = 0, .y_px = 0, .width_px = 1, .height_px = 1 };
    try list.rect(0, 0, 1, 1, ink, .{});
    try list.setClip(box);
    try list.rect(0, 0, 1, 1, ink, .{});
    try std.testing.expectError(error.DrawListFull, list.setClip(null));
    try std.testing.expectEqual(@as(u32, 1), list.segments_dropped);
    try std.testing.expectEqual(@as(u32, 0), list.dropped); // quads and segments are reported apart
    try std.testing.expectEqual(@as(?ClipRect, box), list.clip);
    const done = list.finish();
    try std.testing.expectEqual(@as(usize, 2), done.len);
    try std.testing.expectEqual(Segment{ .end = 2, .clip = box }, done[1]);
}
