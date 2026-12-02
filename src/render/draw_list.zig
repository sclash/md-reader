//! Draw list (DESIGN §7): one flat array of instanced quads per frame, built on the CPU and
//! submitted by platform/gpu.zig in one draw call. Pure data: no GPU types, no allocation after
//! `init` (the instance array is sized to `limits.draw_instances_max` there).
//!
//! Coordinates are physical pixels with the origin at the target's top-left. Colours are
//! sRGB-encoded with straight alpha, as the theme stores them, and stay encoded to the UNORM target
//! (ADR-021: nothing decodes them; blending happens on encoded values, as in Chrome).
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

    comptime {
        assert(@sizeOf(Instance) == 48);
        assert(@offsetOf(Instance, "texel_x") == 16);
        assert(@offsetOf(Instance, "color") == 24);
        assert(@offsetOf(Instance, "radius_px") == 32);
        assert(@offsetOf(Instance, "kind") == 40);
    }
};

pub const DrawList = struct {
    instances: []Instance,
    len: u32 = 0,
    /// Pushes refused since the last `reset` because the list was full.
    dropped: u32 = 0,

    pub const Error = error{DrawListFull};

    /// Startup allocation: `limits.draw_instances_max` instances (12 MiB).
    pub fn init(allocator: std.mem.Allocator) error{OutOfMemory}!DrawList {
        return .{ .instances = try allocator.alloc(Instance, limits.draw_instances_max) };
    }

    pub fn deinit(list: *DrawList, allocator: std.mem.Allocator) void {
        allocator.free(list.instances);
        list.* = undefined;
    }

    pub fn reset(list: *DrawList) void {
        list.len = 0;
        list.dropped = 0;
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
        });
    }

    pub const RectOptions = struct {
        radius_px: f32 = 0,
        /// Bits as `Instance.corners`.
        corners: u4 = 0b1111,
        border_px: f32 = 0,
        border_color: Rgba8 = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
    };
};

test "DrawList: pushes up to its capacity, then refuses and counts" {
    var backing: [3]Instance = undefined;
    var list: DrawList = .{ .instances = &backing };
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
