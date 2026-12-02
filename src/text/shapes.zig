//! Vector shapes drawn from the glyph mask atlas (ADR-028): their outlines are filled by FreeType's
//! anti-aliasing rasteriser (`ft.fillPolygon`, exact-area coverage like Skia's) once per size and
//! subpixel offset, then cached and drawn like glyphs (`GlyphCache.getShape`). M2 task 5c: the
//! check mark of a checked task checkbox. Task 5d adds the alert octicons. Pure geometry here.
const std = @import("std");
const ft = @import("ft.zig");

const assert = std.debug.assert;

pub const Shape = enum(u4) {
    /// Chrome's check mark (`NativeThemeBase::PaintCheckbox`): in a checkbox square of side s, the
    /// polyline (0.2s, 0.5s) → (0.4s, 0.7s) → (0.8s, 0.2s) stroked 0.16s wide, with Skia's default
    /// butt caps and miter join.
    check,
};

pub const Request = struct {
    shape: Shape,
    /// The side of the square the shape is drawn in, in device 1/64 px.
    size_64: u16,
    /// Where the square's top-left sits inside its first pixel, in 1/64 px.
    x_64: u6 = 0,
    y_64: u6 = 0,

    /// The atlas key's glyph field: the shape and the subpixel offset.
    pub fn keyGlyph(request: Request) u16 {
        return @as(u16, @intFromEnum(request.shape)) << 12 | @as(u16, request.x_64) << 6 | request.y_64;
    }

    /// The bitmap's side in whole pixels: the square from its subpixel offset, plus one for
    /// coverage that rounding spreads.
    pub fn bitmapSide(request: Request) u16 {
        const extent_64 = @as(u32, @max(request.x_64, request.y_64)) + request.size_64;
        return @intCast((extent_64 + 63) / 64 + 1);
    }
};

/// The shape's outline in 26.6 px, y down, from the top-left of its bitmap (`bitmapSide`).
pub fn polygon(request: Request, out: *[ft.polygon_points_max][2]i32) []const [2]i32 {
    assert(request.size_64 > 0);
    return switch (request.shape) {
        .check => check(request, out),
    };
}

const Vec = struct {
    x: f64,
    y: f64,

    fn add(a: Vec, b: Vec) Vec {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }
    fn sub(a: Vec, b: Vec) Vec {
        return .{ .x = a.x - b.x, .y = a.y - b.y };
    }
    fn scale(a: Vec, k: f64) Vec {
        return .{ .x = a.x * k, .y = a.y * k };
    }
    fn cross(a: Vec, b: Vec) f64 {
        return a.x * b.y - a.y * b.x;
    }
    fn unit(a: Vec) Vec {
        return a.scale(1 / @sqrt(a.x * a.x + a.y * a.y));
    }
    /// The left normal (y down: pointing to the right of the direction of travel, visually).
    fn normal(a: Vec) Vec {
        return .{ .x = -a.y, .y = a.x };
    }
};

/// Where the lines p + t·d and q + u·e meet.
fn intersect(p: Vec, d: Vec, q: Vec, e: Vec) Vec {
    const denominator = d.cross(e);
    assert(@abs(denominator) > 1e-9); // The check's segments aren't parallel.
    return p.add(d.scale(q.sub(p).cross(e) / denominator));
}

/// The stroke of the two segments as one hexagon: each side's offset lines, cut at the caps and
/// joined where they meet (the miter tip outside, the inner corner inside). The join's miter
/// ratio is 1/sin(41.8°) ≈ 1.5, under Skia's limit of 4, so the tip isn't bevelled.
fn check(request: Request, out: *[ft.polygon_points_max][2]i32) []const [2]i32 {
    const s = @as(f64, @floatFromInt(request.size_64)) / 64;
    const origin: Vec = .{ .x = @as(f64, @floatFromInt(request.x_64)) / 64, .y = @as(f64, @floatFromInt(request.y_64)) / 64 };
    const a = origin.add(.{ .x = 0.2 * s, .y = 0.5 * s });
    const b = a.add(.{ .x = 0.2 * s, .y = 0.2 * s });
    const c = origin.add(.{ .x = 0.8 * s, .y = 0.2 * s });
    const half_width = 0.08 * s;
    const d1 = b.sub(a).unit();
    const d2 = c.sub(b).unit();
    const n1 = d1.normal().scale(half_width);
    const n2 = d2.normal().scale(half_width);
    const corners = [6]Vec{
        a.add(n1),
        intersect(a.add(n1), d1, b.add(n2), d2),
        c.add(n2),
        c.sub(n2),
        intersect(a.sub(n1), d1, b.sub(n2), d2),
        a.sub(n1),
    };
    for (corners, out[0..corners.len]) |corner, *point| {
        point.* = .{ @intFromFloat(@round(corner.x * 64)), @intFromFloat(@round(corner.y * 64)) };
    }
    return out[0..corners.len];
}

const testing = std.testing;

test "check: Chrome's polyline stroked into a hexagon with a miter tip" {
    // 13 px at 1×: the polyline (2.6, 6.5) → (5.2, 9.1) → (10.4, 2.6), 2.08 px wide.
    var buffer: [ft.polygon_points_max][2]i32 = undefined;
    const request: Request = .{ .shape = .check, .size_64 = 13 * 64 };
    const points = polygon(request, &buffer);
    try testing.expectEqual(@as(usize, 6), points.len);
    try testing.expectEqual(@as(u16, 14), request.bitmapSide());
    // The caps are square to their segments, 1.04 px each side of the ends.
    const half_64 = 1.04 * 64.0 / @sqrt(2.0);
    try testing.expectApproxEqAbs(2.6 * 64.0 - half_64, @as(f64, @floatFromInt(points[0][0])), 1);
    try testing.expectApproxEqAbs(6.5 * 64.0 + half_64, @as(f64, @floatFromInt(points[0][1])), 1);
    // The miter tip is below the joint, the inner corner above it, both on the bisector side.
    const joint_y = 9.1 * 64.0;
    try testing.expect(@as(f64, @floatFromInt(points[1][1])) > joint_y + 64 and @as(f64, @floatFromInt(points[4][1])) < joint_y - 64);
    // Every corner fits the bitmap.
    for (points) |point| try testing.expect(point[0] >= 0 and point[1] >= 0 and point[0] <= 14 * 64 and point[1] <= 14 * 64);
}

test "fillPolygon: a check mark's coverage is the exact area Chrome's Skia paints" {
    var library: ft.Library = try .init();
    defer library.deinit();
    const scratch = try testing.allocator.alloc(u8, ft.scratch_bytes);
    defer testing.allocator.free(scratch);
    var buffer: [ft.polygon_points_max][2]i32 = undefined;
    const request: Request = .{ .shape = .check, .size_64 = 13 * 64 };
    const side = request.bitmapSide();
    const bitmap = try ft.fillPolygon(&library, polygon(request, &buffer), side, side, scratch);
    try testing.expectEqual(side, bitmap.width);
    // Chromium 158 at 1× (light, a checked box at whole pixels: #ededed over #d1d1d1, so coverage
    // = (v − 0xd1) · 255 / 0x1c), its rows and columns 2–10, where only the mark varies.
    const chrome = [9][9]u8{
        .{ 0, 0, 0, 0, 0, 0, 0, 182, 73 },
        .{ 0, 0, 0, 0, 0, 0, 155, 255, 228 },
        .{ 0, 0, 0, 0, 0, 100, 255, 246, 55 },
        .{ 0, 9, 0, 0, 55, 246, 255, 100, 0 },
        .{ 91, 228, 46, 18, 228, 255, 164, 0, 0 },
        .{ 200, 255, 237, 219, 255, 200, 0, 0, 0 },
        .{ 18, 209, 255, 255, 237, 27, 0, 0, 0 },
        .{ 0, 18, 219, 246, 64, 0, 0, 0, 0 },
        .{ 0, 0, 18, 91, 0, 0, 0, 0, 0 },
    };
    // Skia's analytic AA and FreeType's exact area differ by a few percent at the edges (measured
    // before choosing: max 6 %, mean 1 %).
    var error_sum: u32 = 0;
    for (chrome, 2..) |row, y| {
        for (row, 2..) |want, x| {
            const got = bitmap.pixels[y * bitmap.width + x];
            const difference = @abs(@as(i32, got) - want);
            if (difference > 26) std.debug.print("({d}, {d}): chrome {d}, ours {d}\n", .{ x, y, want, got });
            try testing.expect(difference <= 26);
            error_sum += difference;
        }
    }
    try testing.expect(error_sum <= 81 * 255 / 50); // mean ≤ 2 %
}
