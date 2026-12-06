//! Per-window frame state, and the pure policy that folds platform events into it. This is the
//! control plane deciding *whether* to draw (DESIGN §2). It makes no SDL calls, so the policy is
//! tested without a display.
//!
//! The idle budget (0 % CPU) depends on this file: the loop in app.zig draws only when
//! `wantsFrame()` is true, and `dirty` is set only here. An event that changes nothing visible
//! must leave `dirty` alone, or every mouse motion would cost a frame.
const std = @import("std");
const limits = @import("limits");
const platform = @import("platform");
const style = @import("style");
const vim = @import("vim");

const sdl = platform.sdl;
const theme = style.theme;
const assert = std.debug.assert;

pub const FrameState = struct {
    window: sdl.Window,
    size: sdl.SizePx,
    scale: f32,
    mode: theme.Mode,
    /// What the desktop last reported (null: unknown). Kept while the mode is pinned, so
    /// `:set bg=system` resolves without asking SDL (this file makes no SDL calls).
    system_scheme: ?theme.Scheme,
    /// The scheme the next frame is drawn in.
    scheme: theme.Scheme,
    /// The next frame would look different from the last presented one.
    dirty: bool = true,
    quit: bool = false,
    /// From the document's top to the viewport's top, in physical 1/64 px (M1's temporary
    /// scrolling; M4's vim machine and `View` replace it). Keys move it by whole pixels; scroll
    /// anchoring (DESIGN §8) may leave a fraction, so content anchored across an edit above it
    /// keeps its exact place and lands on the same pixels.
    scroll_64: i32 = 0,
    /// The largest scroll: the document's height minus the viewport's, never negative. The app
    /// sets it after each layout (`setScrollMax`).
    scroll_max_64: i32 = 0,
    /// `g` was pressed and waits for a second `g`.
    pending_g: bool = false,
    /// The leader (`<Space>`, DESIGN §17) was pressed and waits for its second key.
    pending_leader: bool = false,
    /// The blind command line, open between `:` and Enter/Esc (M2's temporary input for
    /// `:set bg=`; M4's vim machine and on-screen command line replace it).
    command_line: ?CommandLine = null,
    /// The window title must show the command line again (the app sets it, then clears this).
    title_dirty: bool = false,
    /// The last command that failed to parse (the app logs it, then clears this).
    command_error: ?CommandError = null,
    /// `:e` was entered: the app asks the scheduler to read the file again, then clears this.
    reload_requested: bool = false,
    /// A worker (or, from M3 tasks 2 and 4, the watcher or IPC) has something for the UI: the app
    /// drains its queues, then clears this. Draining may set `dirty`; the wake alone doesn't.
    woken: bool = false,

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
            // Always stored; a pinned mode ignores it until `:set bg=system`.
            .system_theme => |system_theme| {
                state.system_scheme = schemeOf(system_theme);
                state.setMode(state.mode);
            },
            .key_press => |key| {
                if (key.window.id != state.window.id) return;
                state.applyKey(key);
            },
            .wake => state.woken = true,
            .other => {},
        }
    }

    /// After a layout: a shorter document (or a taller window) may pull the scroll back.
    pub fn setScrollMax(state: *FrameState, scroll_max_px: i32) void {
        state.scroll_max_64 = @max(scroll_max_px, 0) * 64;
        state.scrollTo(state.scroll_64);
        assert(state.scroll_64 >= 0 and state.scroll_64 <= state.scroll_max_64);
    }

    /// Sets the theme mode (`:set bg=`, later `<leader>t`) and resolves it against the desktop's
    /// last reported scheme. A frame only when the resolved scheme changes.
    pub fn setMode(state: *FrameState, mode: theme.Mode) void {
        state.mode = mode;
        // `.system` with an unknown desktop resolves to light (DESIGN §10); a pinned mode ignores
        // the desktop but `system_scheme` keeps tracking it for the switch back.
        const scheme = theme.resolve(mode, state.system_scheme);
        assert(switch (mode) {
            .system => true,
            .light => scheme == .light,
            .dark => scheme == .dark,
        });
        if (scheme == state.scheme) return; // Same colours: no frame (idle = 0 % CPU).
        state.scheme = scheme;
        state.dirty = true;
    }

    fn applyKey(state: *FrameState, key: sdl.KeyPress) void {
        if (state.command_line != null) return state.applyCommandKey(key);
        const pending_g = state.pending_g;
        const pending_leader = state.pending_leader;
        state.pending_g = false;
        state.pending_leader = false;
        const line_64: i32 = 64 * @as(i32, @intFromFloat(@round(scroll_line_css_px * state.scale)));
        if (key.char == ':') {
            state.command_line = .{};
            state.title_dirty = true;
            return;
        }
        if (pending_leader) {
            if (key.keycode == 't') state.setMode(nextMode(state.mode));
            return; // An unbound leader sequence does nothing, as in Vim.
        }
        switch (key.keycode) {
            ' ' => state.pending_leader = true,
            'j' => state.scrollTo(state.scroll_64 +| line_64),
            'k' => state.scrollTo(state.scroll_64 -| line_64),
            // `G` arrives as 'g' + shift: SDL key codes are unshifted (measured, M2).
            'g' => if (key.shift) {
                state.scrollTo(state.scroll_max_64);
            } else if (pending_g) {
                state.scrollTo(0);
            } else {
                state.pending_g = true;
            },
            else => {},
        }
    }

    /// While the command line is open every key edits it: printable ASCII appends, Backspace
    /// deletes (and closes an empty line, as Vim does), Esc cancels, Enter runs it.
    fn applyCommandKey(state: *FrameState, key: sdl.KeyPress) void {
        const line = &state.command_line.?; // The caller checked that it is open.
        state.title_dirty = true;
        switch (key.keycode) {
            key_escape => state.command_line = null,
            key_backspace => if (line.len == 0) {
                state.command_line = null;
            } else {
                line.len -= 1;
            },
            key_return, key_keypad_enter => {
                const result = vim.command.parse(line.text());
                state.command_line = null;
                const command = result catch |err| {
                    state.command_error = err;
                    return;
                };
                switch (command) {
                    .none => {},
                    .set_bg => |mode| state.setMode(mode),
                    .reload => state.reload_requested = true,
                }
            },
            else => switch (key.char) {
                ' '...'~' => line.append(@intCast(key.char)) catch {
                    state.command_error = error.CommandLineFull;
                },
                else => state.title_dirty = false, // Shift, arrows, non-ASCII: nothing changed.
            },
        }
    }

    /// Clamps to [0, scroll_max_64]; a frame only when the scroll actually moved.
    fn scrollTo(state: *FrameState, scroll_64: i32) void {
        const clamped = std.math.clamp(scroll_64, 0, state.scroll_max_64);
        if (clamped == state.scroll_64) return;
        state.scroll_64 = clamped;
        state.dirty = true;
    }
};

/// `<leader>t` cycles system → dark → light → system (DESIGN §17).
fn nextMode(mode: theme.Mode) theme.Mode {
    return switch (mode) {
        .system => .dark,
        .dark => .light,
        .light => .system,
    };
}

/// Keys the command line reads by `keycode` (named by `platform.sdl`); typed characters come from
/// `KeyPress.char`.
const key_return = sdl.keycode.enter;
const key_escape = sdl.keycode.escape;
const key_backspace = sdl.keycode.backspace;
const key_keypad_enter = sdl.keycode.keypad_enter;

pub const CommandError = vim.command.ParseError || error{CommandLineFull};

/// The text typed after `:`, in a fixed buffer (`limits.command_line_bytes_max`).
pub const CommandLine = struct {
    bytes: [limits.command_line_bytes_max]u8 = undefined,
    len: u32 = 0,

    pub fn text(line: *const CommandLine) []const u8 {
        assert(line.len <= line.bytes.len);
        return line.bytes[0..line.len];
    }

    fn append(line: *CommandLine, byte: u8) error{CommandLineFull}!void {
        assert(byte >= ' ' and byte <= '~');
        if (line.len == line.bytes.len) return error.CommandLineFull;
        line.bytes[line.len] = byte;
        line.len += 1;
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
        .system_scheme = .light,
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

test "setMode: pinning redraws only when the colours change; system resolves to the desktop's last report" {
    var state = stateTest(); // Desktop light, following it.
    state.setMode(.light);
    try testing.expectEqual(theme.Mode.light, state.mode);
    try testing.expect(!state.wantsFrame()); // Already light: same colours.
    state.setMode(.dark);
    try testing.expectEqual(theme.Scheme.dark, state.scheme);
    try testing.expect(state.wantsFrame());
    state.dirty = false;
    state.apply(.{ .system_theme = .dark }); // Pinned: no frame, but remembered.
    try testing.expect(!state.wantsFrame());
    state.setMode(.light);
    state.dirty = false;
    state.setMode(.system); // Picks up the dark switch that happened while pinned.
    try testing.expectEqual(theme.Scheme.dark, state.scheme);
    try testing.expect(state.wantsFrame());
}

test "setMode(.system) with an unknown desktop is light (DESIGN §10)" {
    var state = stateTest();
    state.system_scheme = null;
    state.setMode(.dark);
    state.setMode(.system);
    try testing.expectEqual(theme.Scheme.light, state.scheme);
}

fn typeLine(state: *FrameState, text: []const u8) void {
    for (text) |byte| typeChar(state, byte);
}

test ":set bg=dark Enter switches the theme; the keys typed don't scroll" {
    var state = stateTest();
    state.setScrollMax(1000);
    typeLine(&state, ":set bg=dark");
    try testing.expectEqualStrings("set bg=dark", state.command_line.?.text());
    try testing.expectEqual(@as(i32, 0 * 64), state.scroll_64); // `k`, `g` were text, not motions.
    try testing.expect(state.title_dirty);
    try testing.expectEqual(theme.Scheme.light, state.scheme); // Nothing runs before Enter.
    press(&state, key_return, false);
    try testing.expectEqual(@as(?CommandLine, null), state.command_line);
    try testing.expectEqual(theme.Mode.dark, state.mode);
    try testing.expectEqual(theme.Scheme.dark, state.scheme);
    try testing.expect(state.wantsFrame());
    typeLine(&state, ":set bg=system");
    press(&state, key_keypad_enter, false);
    try testing.expectEqual(theme.Scheme.light, state.scheme);
}

test ":e Enter asks for a reload and draws nothing yet; a wake is noted and draws nothing either" {
    var state = stateTest();
    state.dirty = false;
    typeLine(&state, ":e");
    press(&state, key_return, false);
    try testing.expect(state.reload_requested);
    try testing.expect(!state.wantsFrame()); // The new IR, when it arrives, is what redraws.
    state.apply(.wake);
    try testing.expect(state.woken);
    try testing.expect(!state.wantsFrame());
}

test "Esc cancels the command line; Backspace edits it and closes it when empty" {
    var state = stateTest();
    typeLine(&state, ":set bg=dark");
    press(&state, key_escape, false);
    try testing.expectEqual(@as(?CommandLine, null), state.command_line);
    try testing.expectEqual(theme.Scheme.light, state.scheme);
    typeLine(&state, ":set bg=darkk");
    press(&state, key_backspace, false);
    try testing.expectEqualStrings("set bg=dark", state.command_line.?.text());
    for (0.."set bg=dark".len) |_| press(&state, key_backspace, false);
    try testing.expectEqualStrings("", state.command_line.?.text());
    press(&state, key_backspace, false);
    try testing.expectEqual(@as(?CommandLine, null), state.command_line);
    press(&state, 'j', false); // A motion again.
    try testing.expectEqual(@as(i32, 0 * 64), state.scroll_64); // scroll_max is 0 here; no crash, no frame.
}

test "a bad command or a full line is reported, never applied" {
    var state = stateTest();
    typeLine(&state, ":set bg=sepia");
    press(&state, key_return, false);
    try testing.expectEqual(@as(?CommandError, error.InvalidValue), state.command_error);
    try testing.expectEqual(theme.Mode.system, state.mode);
    try testing.expect(!state.wantsFrame());
    state.command_error = null;
    typeChar(&state, ':');
    for (0..limits.command_line_bytes_max + 5) |_| typeChar(&state, 'x');
    try testing.expectEqual(@as(?CommandError, error.CommandLineFull), state.command_error);
    try testing.expectEqual(limits.command_line_bytes_max, state.command_line.?.len);
}

test "`:` opens the command line by the character typed, not the key: Shift+; on US, Shift+. on Italian" {
    var state = stateTest();
    state.apply(.{ .key_press = .{ .window = window_test, .keycode = ';', .char = ':', .shift = true, .repeat = false } });
    try testing.expect(state.command_line != null);
    state.command_line = null;
    state.apply(.{ .key_press = .{ .window = window_test, .keycode = '.', .char = ':', .shift = true, .repeat = false } });
    try testing.expect(state.command_line != null);
    state.command_line = null;
    state.apply(.{ .key_press = .{ .window = window_test, .keycode = ';', .char = ';', .shift = false, .repeat = false } });
    try testing.expectEqual(@as(?CommandLine, null), state.command_line);
}

test "<Space>t cycles system → dark → light → system; another key cancels the leader" {
    var state = stateTest(); // Desktop light.
    state.setScrollMax(1000);
    press(&state, ' ', false);
    press(&state, 't', false);
    try testing.expectEqual(theme.Mode.dark, state.mode);
    try testing.expectEqual(theme.Scheme.dark, state.scheme);
    try testing.expect(state.wantsFrame());
    press(&state, ' ', false);
    press(&state, 't', false);
    try testing.expectEqual(theme.Mode.light, state.mode);
    press(&state, ' ', false);
    press(&state, 't', false);
    try testing.expectEqual(theme.Mode.system, state.mode);
    try testing.expectEqual(theme.Scheme.light, state.scheme);
    press(&state, ' ', false);
    press(&state, 'j', false); // Not bound after the leader: neither a theme change nor a scroll.
    try testing.expectEqual(@as(i32, 0 * 64), state.scroll_64);
    try testing.expect(!state.pending_leader);
    press(&state, 't', false); // A bare `t` is not the toggle.
    try testing.expectEqual(theme.Mode.system, state.mode);
}

test "a modifier key alone leaves the command line and the title alone" {
    var state = stateTest();
    typeChar(&state, ':');
    state.title_dirty = false;
    state.apply(.{ .key_press = .{ .window = window_test, .keycode = 0x4000_00e1, .char = 0x4000_00e1, .shift = true, .repeat = false } }); // SDLK_LSHIFT
    try testing.expect(!state.title_dirty);
    try testing.expect(state.command_line != null);
}

test schemeOf {
    try testing.expectEqual(@as(?theme.Scheme, null), schemeOf(.unknown));
    try testing.expectEqual(@as(?theme.Scheme, .dark), schemeOf(.dark));
}

/// A key as SDL reports it on a US layout: `char` is the shifted character for Shift+letter.
fn press(state: *FrameState, keycode: u32, shift: bool) void {
    const char = if (shift and keycode >= 'a' and keycode <= 'z') keycode - 32 else keycode;
    state.apply(.{ .key_press = .{ .window = window_test, .keycode = keycode, .char = char, .shift = shift, .repeat = false } });
}

/// A typed character: what `char` reports, whichever key and modifiers made it.
fn typeChar(state: *FrameState, char: u8) void {
    state.apply(.{ .key_press = .{ .window = window_test, .keycode = char, .char = char, .shift = false, .repeat = false } });
}

test "j k gg G scroll within [0, scroll_max_64], and a scroll that changes nothing costs no frame" {
    var state = stateTest();
    state.scale = 1.25;
    state.setScrollMax(100);
    press(&state, 'j', false);
    try testing.expectEqual(@as(i32, 30 * 64), state.scroll_64); // 24 css px at 1.25×
    try testing.expect(state.wantsFrame());
    press(&state, 'g', true); // G: SDL sends 'g' + shift (key codes are unshifted)
    try testing.expectEqual(@as(i32, 100 * 64), state.scroll_64);
    state.dirty = false;
    press(&state, 'j', false); // Already at the bottom.
    try testing.expect(!state.wantsFrame());
    press(&state, 'k', false);
    try testing.expectEqual(@as(i32, 70 * 64), state.scroll_64);
    press(&state, 'g', false);
    try testing.expectEqual(@as(i32, 70 * 64), state.scroll_64); // Waits for the second g.
    press(&state, 'g', false);
    try testing.expectEqual(@as(i32, 0 * 64), state.scroll_64);
    press(&state, 'g', true); // Shift+g as SDL may report it.
    try testing.expectEqual(@as(i32, 100 * 64), state.scroll_64);
}

test "another key between the two g's cancels gg" {
    var state = stateTest();
    state.setScrollMax(100);
    state.scroll_64 = 50 * 64;
    press(&state, 'g', false);
    press(&state, 'x', false);
    press(&state, 'g', false);
    try testing.expectEqual(@as(i32, 50 * 64), state.scroll_64);
    try testing.expect(state.pending_g);
}

test "a shorter document pulls the scroll back; a document shorter than the window can't scroll" {
    var state = stateTest();
    state.setScrollMax(500);
    state.scroll_64 = 400 * 64;
    state.setScrollMax(300);
    try testing.expectEqual(@as(i32, 300 * 64), state.scroll_64);
    state.setScrollMax(-20);
    try testing.expectEqual(@as(i32, 0 * 64), state.scroll_64);
    press(&state, 'j', false);
    try testing.expectEqual(@as(i32, 0 * 64), state.scroll_64);
}
