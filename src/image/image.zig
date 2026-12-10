//! Data plane: images (DESIGN §14). `decode.zig` turns encoded bytes into RGBA8 (the only
//! importer of `c_stb`); `svg.zig` pre-scans and renders SVG through lunasvg (the only importer
//! of `c_lunasvg`, ADR-013); `cache.zig` holds the bounded decoded-image and GPU-texture LRUs;
//! `remote.zig` fetches `http(s)` sources through the shared client and its disk cache (M5 task
//! 3). M5 task 1b adds the reserved boxes and placeholders to layout, 1c the texture upload and
//! the draw path; nothing here knows about SDL, the app or the document model.
const std = @import("std");

pub const bitmap = @import("bitmap.zig");
pub const decode = @import("decode.zig");
pub const svg = @import("svg.zig");
pub const cache = @import("cache.zig");
pub const source = @import("source.zig");
pub const jobs = @import("jobs.zig");
pub const remote = @import("remote.zig");
pub const disk_cache = @import("disk_cache.zig");

test {
    std.testing.refAllDecls(@This());
}
