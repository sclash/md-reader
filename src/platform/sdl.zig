//! SDL3 wrapper for windows, events and the system theme. This file and gpu.zig are the only ones
//! that import `c_sdl`. No SDL type, constant or pointer leaves the platform module. That's why a
//! `Window` is an SDL window *ID*, not a pointer: IDs are plain integers, events carry them, and
//! a stale ID resolves to null instead of a dangling pointer.
//!
//! Fault model: SDL reports failure through return values plus `SDL_GetError()`. Every call site
//! here turns that into a Zig error from an explicit error set, and logs the SDL message once.
//! Thread model: SDL video and events belong to the main thread (SDL_INIT_VIDEO docs), so every
//! function here must be called from it.
const std = @import("std");
const c = @import("c_sdl");
const limits = @import("limits");

const log = std.log.scoped(.sdl);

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

/// Logs the pending SDL error for `what` (the failing SDL call).
pub fn logError(comptime what: []const u8) void {
    log.err(what ++ ": {s}", .{std.mem.span(c.SDL_GetError())});
}

/// Puts `text` on the clipboard (Ctrl+V) and the primary selection (middle click), as DESIGN §17
/// sends every yank to both. SDL copies the bytes; its Wayland backend offers them while a window
/// of ours exists. A failure is logged and returned: the caller tells the user nothing was copied.
pub fn setClipboard(text: [:0]const u8) error{Clipboard}!void {
    if (!c.SDL_SetClipboardText(text.ptr)) {
        logError("SDL_SetClipboardText");
        return error.Clipboard;
    }
    if (!c.SDL_SetPrimarySelectionText(text.ptr)) {
        logError("SDL_SetPrimarySelectionText");
        return error.Clipboard;
    }
}

/// Puts `text` on the primary selection only (visual mode's live selection, DESIGN §9).
pub fn setPrimarySelection(text: [:0]const u8) error{Clipboard}!void {
    if (!c.SDL_SetPrimarySelectionText(text.ptr)) {
        logError("SDL_SetPrimarySelectionText");
        return error.Clipboard;
    }
}

/// Starts SDL's video (and event) subsystem. Call once, from the main thread, before anything else.
pub fn init() error{SdlInit}!void {
    // The identifier becomes the Wayland app_id, which Hyprland window rules match on.
    // Failing to set metadata only loses that name, so it's logged and not fatal.
    if (!c.SDL_SetAppMetadata("mdr", "0.0.0", "mdr")) logError("SDL_SetAppMetadata");
    // Closing the last window is the app's policy (DESIGN §17 `last_window`: the daemon hides it),
    // so `.quit` means only a signal. Failing to set it would quit on that close: logged.
    if (!c.SDL_SetHint(c.SDL_HINT_QUIT_ON_LAST_WINDOW_CLOSE, "0")) logError("SDL_SetHint");
    if (!c.SDL_Init(c.SDL_INIT_VIDEO)) {
        logError("SDL_Init");
        return error.SdlInit;
    }
}

/// Starts SDL for headless rendering with the offscreen video driver. No compositor or portal
/// is involved, so a render doesn't depend on the desktop and works without a display.
pub fn initHeadless() error{SdlInit}!void {
    // OVERRIDE: a normal-priority hint loses to an `SDL_VIDEO_DRIVER` in the environment, and then
    // a "headless" render would depend on the display (and the translate test would open a window).
    if (!c.SDL_SetHintWithPriority(c.SDL_HINT_VIDEO_DRIVER, "offscreen", c.SDL_HINT_OVERRIDE)) {
        logError("SDL_SetHintWithPriority");
    }
    try init();
}

pub fn deinit() void {
    c.SDL_Quit();
}

/// Name of the video backend SDL picked ("wayland", "x11", …).
pub fn videoDriver() []const u8 {
    const name: ?[*:0]const u8 = c.SDL_GetCurrentVideoDriver();
    return if (name) |n| std.mem.span(n) else "none";
}

pub const SizePx = struct {
    width_px: u32,
    height_px: u32,

    pub fn isEmpty(size: SizePx) bool {
        return size.width_px == 0 or size.height_px == 0;
    }
};

/// A window, by SDL window ID. Copy it freely: it is just the ID.
pub const Window = struct {
    id: u32,

    /// Logical size of a new window, in desktop units (SDL scales it by the display scale).
    pub const size_default: struct { width: u32, height: u32 } = .{ .width = 1000, .height = 1100 };
    /// Bounds the sizes mdr's own code passes (constants, so not an input limit for limits.zig).
    const size_max = 16_384;

    /// Creates a resizable window. `HIGH_PIXEL_DENSITY` asks for a back buffer at the display's
    /// real resolution, so a 1.25 fractional scale gives 1250 px for 1000 units instead of a
    /// blurry upscale by the compositor.
    /// `hidden`: created unmapped (`mdr --daemon`), shown later by `show`.
    pub const Visibility = enum { shown, hidden };

    pub fn create(title: [:0]const u8, width: u32, height: u32, visibility: Visibility) error{WindowCreate}!Window {
        std.debug.assert(width > 0 and width <= size_max);
        std.debug.assert(height > 0 and height <= size_max);
        var flags: c.SDL_WindowFlags = c.SDL_WINDOW_RESIZABLE | c.SDL_WINDOW_HIGH_PIXEL_DENSITY;
        if (visibility == .hidden) flags |= c.SDL_WINDOW_HIDDEN;
        const handle = c.SDL_CreateWindow(title.ptr, @intCast(width), @intCast(height), flags) orelse {
            logError("SDL_CreateWindow");
            return error.WindowCreate;
        };
        const id: u32 = c.SDL_GetWindowID(handle);
        std.debug.assert(id != 0);
        return .{ .id = id };
    }

    pub fn destroy(window: Window) void {
        c.SDL_DestroyWindow(handleOf(window));
    }

    /// Size of the drawable area in physical pixels (what the swapchain image will be).
    pub fn sizePx(window: Window) error{WindowQuery}!SizePx {
        var width: c_int = 0;
        var height: c_int = 0;
        if (!c.SDL_GetWindowSizeInPixels(handleOf(window), &width, &height)) {
            logError("SDL_GetWindowSizeInPixels");
            return error.WindowQuery;
        }
        return .{ .width_px = clampToU32(width), .height_px = clampToU32(height) };
    }

    /// Maps a hidden window. Best effort, like `raise`: a failure is logged.
    pub fn show(window: Window) void {
        if (!c.SDL_ShowWindow(handleOf(window))) logError("SDL_ShowWindow");
    }

    /// Unmaps a window, keeping it and its swapchain (`show` maps it again). Best effort: a
    /// failure is logged, and the window stays on screen.
    pub fn hide(window: Window) void {
        if (!c.SDL_HideWindow(handleOf(window))) logError("SDL_HideWindow");
    }

    /// Asks the compositor to bring the window forward and focus it. Wayland compositors may
    /// only mark it urgent instead (focus-stealing prevention): that is their policy, not an error.
    pub fn raise(window: Window) void {
        if (!c.SDL_RaiseWindow(handleOf(window))) logError("SDL_RaiseWindow");
    }

    /// Best effort: a failed title change is logged, nothing else depends on it.
    pub fn setTitle(window: Window, title: [:0]const u8) void {
        if (!c.SDL_SetWindowTitle(handleOf(window), title.ptr)) logError("SDL_SetWindowTitle");
    }

    /// Content scale: physical pixels per CSS pixel (1.0, 1.25, 2.0, …). Includes fractional scale.
    pub fn displayScale(window: Window) f32 {
        return displayScaleOf(handleOf(window));
    }

    /// One refresh of the display the window is on, in ns (an animation paces its frames by it:
    /// a mailbox swapchain doesn't wait for vsync). 60 Hz when SDL doesn't know.
    pub fn refreshPeriodNs(window: Window) u64 {
        const fallback_ns: u64 = std.time.ns_per_s / 60;
        const display = c.SDL_GetDisplayForWindow(handleOf(window));
        if (display == 0) return fallback_ns;
        const mode: *const c.SDL_DisplayMode = c.SDL_GetCurrentDisplayMode(display) orelse return fallback_ns;
        if (!(mode.refresh_rate >= 24 and mode.refresh_rate <= 1000)) return fallback_ns;
        return @intFromFloat(@as(f64, std.time.ns_per_s) / mode.refresh_rate);
    }
};

/// The live SDL window behind an ID. Asserts the window still exists: callers only hold IDs of
/// windows they haven't destroyed yet.
fn handleOf(window: Window) *c.SDL_Window {
    const handle: ?*c.SDL_Window = c.SDL_GetWindowFromID(window.id);
    std.debug.assert(handle != null);
    return handle.?;
}

/// The window's display scale, always in `limits.display_scale_min..display_scale_max`.
fn displayScaleOf(handle: *c.SDL_Window) f32 {
    const scale = c.SDL_GetWindowDisplayScale(handle);
    // 0 means SDL failed to answer. 1.0 is the safe default; it only costs sharpness.
    if (!(scale > 0)) {
        logError("SDL_GetWindowDisplayScale");
        return 1.0;
    }
    const clamped = std.math.clamp(scale, limits.display_scale_min, limits.display_scale_max);
    if (clamped != scale) log.warn("display scale {d} is outside [{d}, {d}]: drawing at {d}", .{ scale, limits.display_scale_min, limits.display_scale_max, clamped });
    return clamped;
}

fn clampToU32(value: c_int) u32 {
    return @intCast(@max(value, 0));
}

pub const SystemTheme = enum { unknown, light, dark };

/// What the desktop reports right now (on Linux: the xdg-desktop-portal `color-scheme`).
pub fn systemTheme() SystemTheme {
    return switch (c.SDL_GetSystemTheme()) {
        c.SDL_SYSTEM_THEME_LIGHT => .light,
        c.SDL_SYSTEM_THEME_DARK => .dark,
        else => .unknown,
    };
}

pub const WindowSize = struct { window: Window, size: SizePx };
pub const WindowScale = struct { window: Window, scale: f32 };

/// A key press in a window. `keycode` is SDL's layout-dependent key code without modifiers (a
/// Unicode codepoint for character keys: Shift+`;` arrives as `';'` with `shift`, measured on
/// Wayland). `char` is what the key types with the current modifiers on the current layout
/// (`':'` for Shift+`;` on US, Shift+`.` on Italian), for M2's command line. M1's temporary
/// scroll keys read `keycode`; M4's vim machine replaces both with text input.
/// `keycode` is SDL's unshifted key; `char` is what the key types under the current layout with
/// Shift and AltGr applied (Ctrl and Super are not: Ctrl+d types 'd'). `super` is the compositor's
/// modifier (Hyprland binds it), so the control plane ignores keys pressed with it.
pub const KeyPress = struct { window: Window, keycode: u32, char: u32, shift: bool, ctrl: bool = false, super: bool = false, repeat: bool };

/// The `KeyPress.keycode`s the control plane names (SDL's `SDLK_*`), so no SDL value is
/// hard-coded past this module. Letters and digits are their own unshifted ASCII codes.
pub const keycode = struct {
    pub const enter: u32 = c.SDLK_RETURN;
    pub const keypad_enter: u32 = c.SDLK_KP_ENTER;
    pub const escape: u32 = c.SDLK_ESCAPE;
    pub const backspace: u32 = c.SDLK_BACKSPACE;
    pub const tab: u32 = c.SDLK_TAB;
};

/// The events mdr reacts to, as plain Zig values. Anything that needs a follow-up query
/// (scale, theme) is resolved here, so the control plane can fold events with a pure function.
pub const Event = union(enum) {
    /// SIGINT/SIGTERM (`init` turns SDL_HINT_QUIT_ON_LAST_WINDOW_CLOSE off: closing windows is policy).
    quit,
    /// The user or compositor asks to close one window. Whether that ends the app is policy.
    window_close_requested: Window,
    /// The window's contents were lost or it was just mapped: it must be drawn again.
    window_exposed: Window,
    /// The window gained keyboard focus (an OPEN goes to the last focused window, §17).
    window_focus_gained: Window,
    /// The drawable size in physical pixels changed (resize, or a scale change).
    window_pixel_size: WindowSize,
    /// The content scale changed (moved to another monitor, or the scale setting changed).
    window_display_scale: WindowScale,
    system_theme: SystemTheme,
    key_press: KeyPress,
    /// A thread asked the UI thread to look at its queues (`Waker.wake`): worker results today,
    /// the watcher and IPC from M3 tasks 2 and 4. Carries nothing: the queues hold the data.
    wake,
    /// Everything mdr doesn't handle yet (mouse motion, focus, key releases, …).
    other,
};

/// Wakes the UI thread from any thread (`SDL_PushEvent` is thread-safe): it then returns from
/// `waitEvent` with `.wake`. A plain value, so worker threads can hold a copy.
pub const Waker = struct {
    event_type: u32,

    /// Pushes one `.wake` event. SDL's queue holds 65 535 events, and a full queue fails the push:
    /// that is logged and harmless, because the UI drains every queue on any `.wake` and the
    /// queue being full means one is already waiting.
    pub fn wake(waker: Waker) void {
        var event: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
        event.user.type = waker.event_type;
        if (!c.SDL_PushEvent(&event)) logError("SDL_PushEvent");
    }
};

/// Reserves mdr's wake event type (after `init`). mdr registers exactly one user event, so every
/// event in SDL's user range translates to `.wake`.
pub fn registerWake() error{SdlInit}!Waker {
    const event_type = c.SDL_RegisterEvents(1);
    if (event_type == 0) {
        logError("SDL_RegisterEvents");
        return error.SdlInit;
    }
    std.debug.assert(event_type >= c.SDL_EVENT_USER and event_type < c.SDL_EVENT_LAST);
    return .{ .event_type = event_type };
}

/// Blocks until an event arrives. This is how the idle app uses 0 % CPU.
pub fn waitEvent() error{EventWait}!Event {
    var raw: c.SDL_Event = undefined;
    if (!c.SDL_WaitEvent(&raw)) {
        logError("SDL_WaitEvent");
        return error.EventWait;
    }
    return translate(&raw);
}

/// Blocks until an event arrives or `timeout_ms` passes (null: the time passed). An animation
/// waits this way between its frames, so keys still arrive at once.
pub fn waitEventTimeout(timeout_ms: u31) ?Event {
    var raw: c.SDL_Event = undefined;
    if (!c.SDL_WaitEventTimeout(&raw, timeout_ms)) return null;
    return translate(&raw);
}

/// Returns the next pending event without blocking, or null when the queue is empty.
pub fn pollEvent() ?Event {
    var raw: c.SDL_Event = undefined;
    if (!c.SDL_PollEvent(&raw)) return null;
    return translate(&raw);
}

fn translate(raw: *const c.SDL_Event) Event {
    switch (raw.type) {
        c.SDL_EVENT_QUIT => return .quit,
        c.SDL_EVENT_SYSTEM_THEME_CHANGED => return .{ .system_theme = systemTheme() },
        c.SDL_EVENT_KEY_DOWN => {
            if (raw.key.windowID == 0 or c.SDL_GetWindowFromID(raw.key.windowID) == null) return .other;
            return .{ .key_press = .{
                .window = .{ .id = raw.key.windowID },
                .keycode = raw.key.key,
                .char = c.SDL_GetKeyFromScancode(raw.key.scancode, raw.key.mod, false),
                .shift = raw.key.mod & c.SDL_KMOD_SHIFT != 0,
                .ctrl = raw.key.mod & c.SDL_KMOD_CTRL != 0,
                .super = raw.key.mod & c.SDL_KMOD_GUI != 0,
                .repeat = raw.key.repeat,
            } };
        },
        c.SDL_EVENT_WINDOW_CLOSE_REQUESTED,
        c.SDL_EVENT_WINDOW_EXPOSED,
        c.SDL_EVENT_WINDOW_FOCUS_GAINED,
        c.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED,
        c.SDL_EVENT_WINDOW_DISPLAY_SCALE_CHANGED,
        => {},
        c.SDL_EVENT_USER...c.SDL_EVENT_LAST - 1 => return .wake,
        else => return .other,
    }
    std.debug.assert(raw.window.windowID != 0); // SDL window events always name their window.
    const window: Window = .{ .id = raw.window.windowID };
    // An event can outlive its window (queued, then the window was destroyed): drop it.
    const handle: *c.SDL_Window = c.SDL_GetWindowFromID(window.id) orelse return .other;
    return switch (raw.type) {
        c.SDL_EVENT_WINDOW_CLOSE_REQUESTED => .{ .window_close_requested = window },
        c.SDL_EVENT_WINDOW_EXPOSED => .{ .window_exposed = window },
        c.SDL_EVENT_WINDOW_FOCUS_GAINED => .{ .window_focus_gained = window },
        c.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED => .{ .window_pixel_size = .{
            .window = window,
            .size = .{ .width_px = clampToU32(raw.window.data1), .height_px = clampToU32(raw.window.data2) },
        } },
        c.SDL_EVENT_WINDOW_DISPLAY_SCALE_CHANGED => .{ .window_display_scale = .{
            .window = window,
            .scale = displayScaleOf(handle),
        } },
        else => unreachable, // The first switch only lets the five window events through.
    };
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

test clampToU32 {
    try std.testing.expectEqual(@as(u32, 0), clampToU32(-5));
    try std.testing.expectEqual(@as(u32, 1250), clampToU32(1250));
}

test "translate: window events name live windows, and a destroyed window's events are dropped" {
    try initHeadless(); // The offscreen driver: no display needed, nothing appears.
    defer deinit();
    const window = try Window.create("translate test", 64, 48, .shown);
    var raw = std.mem.zeroes(c.SDL_Event);
    raw.window.windowID = window.id;

    raw.type = c.SDL_EVENT_WINDOW_EXPOSED;
    try std.testing.expectEqual(Event{ .window_exposed = window }, translate(&raw));
    raw.type = c.SDL_EVENT_WINDOW_CLOSE_REQUESTED;
    try std.testing.expectEqual(Event{ .window_close_requested = window }, translate(&raw));
    raw.type = c.SDL_EVENT_WINDOW_FOCUS_GAINED;
    try std.testing.expectEqual(Event{ .window_focus_gained = window }, translate(&raw));
    raw.type = c.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED;
    raw.window.data1 = 1250;
    raw.window.data2 = -1; // Clamped, never wrapped.
    try std.testing.expectEqual(
        Event{ .window_pixel_size = .{ .window = window, .size = .{ .width_px = 1250, .height_px = 0 } } },
        translate(&raw),
    );

    window.destroy();
    raw.type = c.SDL_EVENT_WINDOW_EXPOSED;
    try std.testing.expectEqual(Event.other, translate(&raw));

    raw = std.mem.zeroes(c.SDL_Event);
    raw.type = c.SDL_EVENT_QUIT;
    try std.testing.expectEqual(Event.quit, translate(&raw));
    raw.type = c.SDL_EVENT_MOUSE_MOTION;
    try std.testing.expectEqual(Event.other, translate(&raw));
}

test "Waker: a wake pushed from another thread arrives as .wake" {
    try initHeadless();
    defer deinit();
    const waker = try registerWake();
    while (pollEvent()) |_| {} // Startup events (display added, …).
    const thread = try std.Thread.spawn(.{}, Waker.wake, .{waker});
    thread.join();
    var woke = false;
    while (pollEvent()) |event| woke = woke or event == .wake;
    try std.testing.expect(woke);
}
