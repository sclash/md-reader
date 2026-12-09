//! Platform layer: everything OS- or library-specific (SDL3 window/input/clipboard/theme and
//! SDL_GPU, inotify, the IPC socket, fontconfig and xdg-open). The rest of the program sees
//! only the Zig types declared here, so a port replaces this directory and nothing else.
pub const sdl = @import("sdl.zig");
pub const gpu = @import("gpu.zig");
pub const vulkan_drivers = @import("vulkan_drivers.zig");
pub const inotify = @import("inotify.zig");
pub const ipc_socket = @import("ipc_socket.zig");
pub const xdg_open = @import("xdg_open.zig");

test {
    _ = sdl;
    _ = gpu;
    _ = vulkan_drivers;
    _ = inotify;
    _ = ipc_socket;
    _ = xdg_open;
}
