//! Data plane: images (DESIGN §14). `decode.zig` turns encoded bytes into RGBA8 (the only
//! importer of `c_stb`); `cache.zig` holds the bounded decoded-image and GPU-texture LRUs.
//! M5 task 1b adds the reserved boxes and placeholders to layout, 1c the texture upload and the
//! draw path; nothing here knows about SDL, the app or the document model.
const std = @import("std");

pub const decode = @import("decode.zig");
pub const cache = @import("cache.zig");
pub const source = @import("source.zig");
pub const jobs = @import("jobs.zig");

test {
    std.testing.refAllDecls(@This());
}
