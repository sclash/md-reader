//! SDL3 wrapper: the only file that imports `c_sdl`. No SDL type, constant or pointer leaves it.
//!
//! Fault model: SDL reports failure through return values plus `SDL_GetError()`. Every call site
//! here turns that into a Zig error from an explicit error set, and logs the SDL message once.
const std = @import("std");
const c = @import("c_sdl");

pub const Version = struct {
    major: u32,
    minor: u32,
    micro: u32,
};

/// Version of the SDL library loaded at runtime (may be newer than the headers).
pub fn versionLinked() Version {
    const number: c_int = c.SDL_GetVersion();
    std.debug.assert(number > 0);
    return decodeVersion(@intCast(number));
}

/// Version of the headers we were translated against.
pub fn versionCompiled() Version {
    return decodeVersion(c.SDL_VERSION);
}

/// SDL packs versions as major * 1_000_000 + minor * 1_000 + micro (SDL_VERSIONNUM).
fn decodeVersion(number: u32) Version {
    const version: Version = .{
        .major = number / 1_000_000,
        .minor = (number / 1_000) % 1_000,
        .micro = number % 1_000,
    };
    std.debug.assert(version.minor < 1_000 and version.micro < 1_000);
    return version;
}

test "SDL3 is linked, and runtime matches the translated headers' major version" {
    const linked = versionLinked();
    const compiled = versionCompiled();
    try std.testing.expectEqual(@as(u32, 3), compiled.major);
    try std.testing.expectEqual(compiled.major, linked.major);
}

test decodeVersion {
    try std.testing.expectEqual(Version{ .major = 3, .minor = 4, .micro = 20 }, decodeVersion(3_004_020));
}
