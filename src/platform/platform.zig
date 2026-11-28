//! Platform layer: everything OS- or library-specific (SDL3 window/input/clipboard/theme,
//! later inotify, the IPC socket, fontconfig and xdg-open). The rest of the program sees only
//! the Zig types declared here, so a port replaces this directory and nothing else.
pub const sdl = @import("sdl.zig");

test {
    _ = sdl;
}
