//! Chrome's zoom levels (DESIGN §17, the user's choice): fine steps near 100 %. Shared by page
//! zoom (`C-+`/`C--`/`C-0`, `:set zoom=`) and a diagram's pan/zoom mode (ADR-087).
const std = @import("std");
const limits = @import("limits");

const assert = std.debug.assert;

pub const levels = [_]f32{ 0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3 };

comptime {
    assert(levels[0] == limits.zoom_min and levels[levels.len - 1] == limits.zoom_max);
}

pub const Direction = enum { in, out };

/// The next level in that direction; a zoom between levels (`:set zoom=1.3`) goes to the nearest
/// one past it, and the ends stay put.
pub fn step(zoom: f32, direction: Direction) f32 {
    assert(zoom >= limits.zoom_min and zoom <= limits.zoom_max);
    const epsilon = 0.001;
    switch (direction) {
        .in => for (levels) |level| {
            if (level > zoom + epsilon) return level;
        },
        .out => {
            var index = levels.len;
            while (index > 0) {
                index -= 1;
                if (levels[index] < zoom - epsilon) return levels[index];
            }
        },
    }
    return zoom;
}

const testing = std.testing;

test "zoom levels: Chrome's steps, the ends hold, an unlisted zoom goes past" {
    try testing.expectEqual(@as(f32, 1.1), step(1.05, .in));
    try testing.expectEqual(@as(f32, 1.25), step(1.3, .out));
    try testing.expectEqual(@as(f32, 1.1), step(1, .in));
    try testing.expectEqual(@as(f32, 0.9), step(1, .out));
    try testing.expectEqual(@as(f32, limits.zoom_max), step(limits.zoom_max, .in));
    try testing.expectEqual(@as(f32, limits.zoom_min), step(limits.zoom_min, .out));
}
