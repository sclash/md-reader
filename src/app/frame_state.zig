//! Per-window frame state, and the pure policy that folds platform events into it. This is the
//! control plane deciding *whether* to draw (DESIGN §2). It makes no SDL calls, so the policy is
//! tested without a display.
//!
//! The idle budget (0 % CPU) depends on this file: the loop in app.zig draws only when
//! `wantsFrame()` is true, and `dirty` is set only here. An event that changes nothing visible
//! must leave `dirty` alone, or every mouse motion would cost a frame.
const std = @import("std");
const platform = @import("platform");
const style = @import("style");

const sdl = platform.sdl;
const theme = style.theme;
const assert = std.debug.assert;

pub const FrameState = struct {
    window: sdl.Window,
    size: sdl.SizePx,
    scale: f32,
    mode: theme.Mode,
    /// The scheme the next frame is drawn in.
    scheme: theme.Scheme,
    /// The next frame would look different from the last presented one.
    dirty: bool = true,
    quit: bool = false,
    /// Physical px from the document's top to the viewport's top (M1's temporary scrolling;
    /// M4's vim machine and `View` replace it).
    scroll_px: i32 = 0,
    /// The largest scroll: the document's height minus the viewport's, never negative. The app
    /// sets it after each layout (`setScrollMax`).
    scroll_max_px: i32 = 0,
    /// `g` was pressed and waits for a second `g`.
    pending_g: bool = false,

    /// `j`/`k` move one body line: GitHub's 16 px text at line-height 1.5.
    pub const scroll_line_css_px = 24;

    /// A frame is drawn only when something changed, and never into an empty (minimised) window.
    pub fn wantsFrame(state: FrameState) bool {
        return state.dirty and !state.quit and !state.size.isEmpty();
    }

    /// Folds one event into the state. Sets `dirty` only when the next frame would look different,
    /// so a repeated size, scale or theme (whether or not SDL already filters them) costs nothing.
    /// Events for other windows are ignored: M0 has one window, and M4 routes events by window ID.
    pub fn apply(state: *FrameState, event: sdl.Event) void {
        switch (event) {
            .quit => state.quit = true,
            // M0 has one window, so closing it quits. From M4, closing one window keeps the others.
            .window_close_requested => |window| {
                if (window.id == state.window.id) state.quit = true;
            },
            // The compositor dropped our contents (or just mapped us): always draw.
            .window_exposed => |window| {
                if (window.id == state.window.id) state.dirty = true;
            },
            .window_pixel_size => |resize| {
                if (resize.window.id != state.window.id) return;
                if (std.meta.eql(resize.size, state.size)) return;
                state.size = resize.size;
                state.dirty = true;
            },
            .window_display_scale => |rescale| {
                if (rescale.window.id != state.window.id) return;
                std.debug.assert(rescale.scale > 0);
                if (rescale.scale == state.scale) return;
                state.scale = rescale.scale;
                state.dirty = true;
            },
            // A pinned theme ignores the desktop. When M4 switches back to `.system`, it asks
            // `sdl.systemTheme()` (SDL caches the portal value), so nothing needs storing here.
            .system_theme => |system_theme| {
                if (state.mode != .system) return;
                const scheme = theme.resolve(.system, schemeOf(system_theme));
                if (scheme == state.scheme) return;
                state.scheme = scheme;
                state.dirty = true;
            },
            .key_press => |key| {
                if (key.window.id != state.window.id) return;
                state.applyKey(key);
            },
            .other => {},
        }
    }

    /// After a layout: a shorter document (or a taller window) may pull the scroll back.
    pub fn setScrollMax(state: *FrameState, scroll_max_px: i32) void {
        state.scroll_max_px = @max(scroll_max_px, 0);
        state.scrollTo(state.scroll_px);
        assert(state.scroll_px >= 0 and state.scroll_px <= state.scroll_max_px);
    }

    fn applyKey(state: *FrameState, key: sdl.KeyPress) void {
        const pending_g = state.pending_g;
        state.pending_g = false;
        const line_px: i32 = @intFromFloat(@round(scroll_line_css_px * state.scale));
        switch (key.keycode) {
            'j' => state.scrollTo(state.scroll_px +| line_px),
            'k' => state.scrollTo(state.scroll_px -| line_px),
            'G' => state.scrollTo(state.scroll_max_px),
            'g' => if (key.shift) {
                state.scrollTo(state.scroll_max_px);
            } else if (pending_g) {
                state.scrollTo(0);
            } else {
                state.pending_g = true;
            },
            else => {},
        }
    }

    /// Clamps to [0, scroll_max_px]; a frame only when the scroll actually moved.
    fn scrollTo(state: *FrameState, scroll_px: i32) void {
        const clamped = std.math.clamp(scroll_px, 0, state.scroll_max_px);
        if (clamped == state.scroll_px) return;
        state.scroll_px = clamped;
        state.dirty = true;
    }
};

/// The desktop's theme as a scheme, or null when it doesn't report one.
pub fn schemeOf(system_theme: sdl.SystemTheme) ?theme.Scheme {
    return switch (system_theme) {
        .unknown => null,
        .light => .light,
        .dark => .dark,
    };
}

const testing = std.testing;
const window_test: sdl.Window = .{ .id = 7 };

fn stateTest() FrameState {
    return .{
        .window = window_test,
        .size = .{ .width_px = 1000, .height_px = 1100 },
        .scale = 1.0,
        .mode = .system,
        .scheme = .light,
        .dirty = false,
    };
}

test "an unhandled event never causes a frame (idle = 0 % CPU)" {
    var state = stateTest();
    for (0..1000) |_| state.apply(.other);
    try testing.expect(!state.wantsFrame());
}

test "quit ends the loop" {
    var state = stateTest();
    state.apply(.quit);
    try testing.expect(state.quit);
}

test "closing the only window ends the loop (M0: one window)" {
    var state = stateTest();
    state.apply(.{ .window_close_requested = window_test });
    try testing.expect(state.quit);
}

test "an exposed window is drawn again" {
    var state = stateTest();
    state.apply(.{ .window_exposed = window_test });
    try testing.expect(state.wantsFrame());
}

test "a new pixel size is stored and drawn" {
    var state = stateTest();
    state.apply(.{ .window_pixel_size = .{ .window = window_test, .size = .{ .width_px = 1250, .height_px = 1375 } } });
    try testing.expectEqual(sdl.SizePx{ .width_px = 1250, .height_px = 1375 }, state.size);
    try testing.expect(state.wantsFrame());
}

test "a minimised (empty) window is not drawn, and is drawn once it has a size again" {
    var state = stateTest();
    state.apply(.{ .window_pixel_size = .{ .window = window_test, .size = .{ .width_px = 0, .height_px = 0 } } });
    try testing.expect(!state.wantsFrame());
    state.apply(.{ .window_pixel_size = .{ .window = window_test, .size = .{ .width_px = 800, .height_px = 600 } } });
    try testing.expect(state.wantsFrame());
}

test "a display scale change is stored and drawn" {
    var state = stateTest();
    state.apply(.{ .window_display_scale = .{ .window = window_test, .scale = 1.25 } });
    try testing.expectEqual(@as(f32, 1.25), state.scale);
    try testing.expect(state.wantsFrame());
}

test "following the system: a theme switch redraws in the new scheme" {
    var state = stateTest();
    state.apply(.{ .system_theme = .dark });
    try testing.expectEqual(theme.Scheme.dark, state.scheme);
    try testing.expect(state.wantsFrame());
}

test "following the system: an unknown theme means light (DESIGN §10)" {
    var state = stateTest();
    state.scheme = .dark;
    state.apply(.{ .system_theme = .unknown });
    try testing.expectEqual(theme.Scheme.light, state.scheme);
}

test "a repeated size, scale or theme costs no frame" {
    var state = stateTest();
    state.apply(.{ .window_pixel_size = .{ .window = window_test, .size = state.size } });
    state.apply(.{ .window_display_scale = .{ .window = window_test, .scale = state.scale } });
    state.apply(.{ .system_theme = .light });
    state.apply(.{ .system_theme = .unknown }); // Unknown resolves to light, which is current.
    try testing.expect(!state.wantsFrame());
}

test "a pinned theme ignores the desktop" {
    var state = stateTest();
    state.mode = .light;
    state.apply(.{ .system_theme = .dark });
    try testing.expectEqual(theme.Scheme.light, state.scheme);
    try testing.expect(!state.wantsFrame());
}

test "events for another window change nothing" {
    var state = stateTest();
    const window_other: sdl.Window = .{ .id = window_test.id + 1 };
    state.apply(.{ .window_close_requested = window_other });
    state.apply(.{ .window_exposed = window_other });
    state.apply(.{ .window_pixel_size = .{ .window = window_other, .size = .{ .width_px = 1, .height_px = 1 } } });
    state.apply(.{ .window_display_scale = .{ .window = window_other, .scale = 2.0 } });
    try testing.expect(!state.quit);
    try testing.expect(!state.wantsFrame());
    try testing.expectEqual(stateTest().size, state.size);
}

test schemeOf {
    try testing.expectEqual(@as(?theme.Scheme, null), schemeOf(.unknown));
    try testing.expectEqual(@as(?theme.Scheme, .dark), schemeOf(.dark));
}

fn press(state: *FrameState, keycode: u32, shift: bool) void {
    state.apply(.{ .key_press = .{ .window = window_test, .keycode = keycode, .shift = shift, .repeat = false } });
}

test "j k gg G scroll within [0, scroll_max_px], and a scroll that changes nothing costs no frame" {
    var state = stateTest();
    state.scale = 1.25;
    state.setScrollMax(100);
    press(&state, 'j', false);
    try testing.expectEqual(@as(i32, 30), state.scroll_px); // 24 css px at 1.25×
    try testing.expect(state.wantsFrame());
    press(&state, 'G', false);
    try testing.expectEqual(@as(i32, 100), state.scroll_px);
    state.dirty = false;
    press(&state, 'j', false); // Already at the bottom.
    try testing.expect(!state.wantsFrame());
    press(&state, 'k', false);
    try testing.expectEqual(@as(i32, 70), state.scroll_px);
    press(&state, 'g', false);
    try testing.expectEqual(@as(i32, 70), state.scroll_px); // Waits for the second g.
    press(&state, 'g', false);
    try testing.expectEqual(@as(i32, 0), state.scroll_px);
    press(&state, 'g', true); // Shift+g as SDL may report it.
    try testing.expectEqual(@as(i32, 100), state.scroll_px);
}

test "another key between the two g's cancels gg" {
    var state = stateTest();
    state.setScrollMax(100);
    state.scroll_px = 50;
    press(&state, 'g', false);
    press(&state, 'x', false);
    press(&state, 'g', false);
    try testing.expectEqual(@as(i32, 50), state.scroll_px);
    try testing.expect(state.pending_g);
}

test "a shorter document pulls the scroll back; a document shorter than the window can't scroll" {
    var state = stateTest();
    state.setScrollMax(500);
    state.scroll_px = 400;
    state.setScrollMax(300);
    try testing.expectEqual(@as(i32, 300), state.scroll_px);
    state.setScrollMax(-20);
    try testing.expectEqual(@as(i32, 0), state.scroll_px);
    press(&state, 'j', false);
    try testing.expectEqual(@as(i32, 0), state.scroll_px);
}
