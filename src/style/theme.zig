//! Theme tokens (DESIGN §10). Colours are stored sRGB-encoded, exactly as github-markdown-css writes
//! them. Conversion to linear light happens only at the GPU boundary (platform/gpu.zig), because the
//! swapchain encoding decides which form the hardware wants.
//!
//! M1 holds only the canvas and text colours. M2 transcribes the full token set from the pinned
//! github-markdown-css and records its version here.
const std = @import("std");

/// The colour scheme a frame is drawn in.
pub const Scheme = enum { light, dark };

/// What the user asked for. `system` follows the desktop (the default, AGENTS.md must-have 4).
/// The `<leader>t` cycle (DESIGN §17) arrives with M4.
pub const Mode = enum { system, light, dark };

/// An sRGB-encoded colour with straight (not premultiplied) alpha, as written in CSS.
pub const Rgba8 = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,
};

/// `--bgColor-default` in github-markdown-css: light `#ffffff`, dark `#0d1117`.
/// *(verify against the pinned CSS in M2)*
pub fn canvasDefault(scheme: Scheme) Rgba8 {
    return switch (scheme) {
        .light => .{ .r = 0xff, .g = 0xff, .b = 0xff },
        .dark => .{ .r = 0x0d, .g = 0x11, .b = 0x17 },
    };
}

/// `--fgColor-default` in github-markdown-css: light `#1f2328`, dark `#f0f6fc`.
/// *(verify against the pinned CSS in M2)*
pub fn textDefault(scheme: Scheme) Rgba8 {
    return switch (scheme) {
        .light => .{ .r = 0x1f, .g = 0x23, .b = 0x28 },
        .dark => .{ .r = 0xf0, .g = 0xf6, .b = 0xfc },
    };
}

/// Resolves the mode to a scheme. `system_scheme` is null when the desktop doesn't report one;
/// DESIGN §10 says unknown → light.
pub fn resolve(mode: Mode, system_scheme: ?Scheme) Scheme {
    return switch (mode) {
        .light => .light,
        .dark => .dark,
        .system => system_scheme orelse .light,
    };
}

test canvasDefault {
    try std.testing.expectEqual(Rgba8{ .r = 255, .g = 255, .b = 255 }, canvasDefault(.light));
    try std.testing.expectEqual(Rgba8{ .r = 0x0d, .g = 0x11, .b = 0x17 }, canvasDefault(.dark));
}

test resolve {
    try std.testing.expectEqual(Scheme.dark, resolve(.system, .dark));
    try std.testing.expectEqual(Scheme.light, resolve(.system, null));
    try std.testing.expectEqual(Scheme.light, resolve(.light, .dark));
    try std.testing.expectEqual(Scheme.dark, resolve(.dark, .light));
}
