//! The vim key state machine (DESIGN §9): one `Key` in, at most one `Command` out. Pure: no
//! I/O, no SDL, no allocator, fixed-size state. The control plane (`src/app/`) feeds it keys,
//! executes what it returns, and tells it when a hint resolves (`enter`).
//!
//! The grammar is prefix-free: no complete command is also the start of a longer one (`g` is
//! only a prefix, `gg` only a command). So the machine never waits on a timer to find out what
//! a key meant (Vim's `timeoutlen`), and idle stays at 0 % CPU. A pending prefix waits for the
//! next key; Esc or any unbound key cancels it. The config file's mappings (ADR-089) match the
//! same way and expand into generated keys (`feed` then `pump` while `pumping()`), non-recursively.
const std = @import("std");
const limits = @import("limits");
const cmdline = @import("cmdline.zig");
const keymap = @import("keymap.zig");

const assert = std.debug.assert;

/// A key press as the machine sees it (see `keymap.Key`).
pub const Key = keymap.Key;

pub const Mode = enum {
    /// Keys move the viewport.
    normal,
    /// A caret over rendered text (`v` from normal); the viewport follows it.
    caret,
    visual_char,
    visual_line,
    /// Labels on visible actionables; typed characters narrow them (the app matches them).
    hint,
    /// A diagram took the keys: `hjkl` pan, `+`/`-` zoom, `0` reset.
    pan,
    /// A wide table or code block took the keys: `h`/`l` scroll it, `0`/`$` to its ends.
    hscroll,
    /// Typing after `:`.
    command_line,
    /// Typing after `/` or `?`.
    search,
    /// `gO`: a fuzzy filter over the document's headings (M4 task 7, ADR-065). Opens in
    /// navigation (`j`/`k` move; other printable keys or `/` start filter typing); while typing
    /// keys narrow the filter and Esc returns to navigation keeping it; `C-n`/`C-j` and
    /// `C-p`/`C-k` move in both states, Enter jumps, Esc in navigation closes (ADR-093).
    outline,
    /// `:ls`: a fuzzy filter over the buffer table (ADR-097), with the same keys as `gO`: `j`/`k`
    /// move, other printable keys or `/` start filter typing, `C-n`/`C-j`/`C-p`/`C-k` step,
    /// Enter chooses, Esc steps back then closes.
    listing,
};

pub const Motion = enum {
    left,
    down,
    up,
    right,
    word_next,
    word_previous,
    word_end,
    big_word_next,
    big_word_previous,
    big_word_end,
    line_start,
    line_first_char,
    line_end,
    document_start,
    document_end,
    block_previous,
    block_next,
};

pub const Direction = enum { forward, backward };
pub const HintAction = enum { activate, new_tab, yank };
pub const VisualKind = enum { char, line };
pub const CaretView = enum { center, top, bottom };

/// What the app should do. Signed amounts are `count × direction` (positive: down, forward,
/// next); `count` fields are ≥ 1 (a missing count is 1).
pub const Command = union(enum) {
    // Normal mode: the viewport.
    scroll_lines: i32,
    scroll_half_pages: i32,
    scroll_pages: i32,
    top,
    bottom,
    /// `{n}%`, 1…100.
    percent: u32,
    blocks: i32,
    headings: i32,
    /// `n` (+count) / `N` (−count), relative to the last search's direction.
    search_next: i32,
    hint_open: HintAction,
    caret_enter,
    /// `gt`: the next tab.
    tab_next,
    /// `{n}gt`: tab n (1-based).
    tab_goto: u32,
    /// `{n}gT`: n tabs back.
    tab_previous: u32,
    /// `gO`: open the outline overlay (M4 task 7) in navigation (ADR-093).
    outline,
    outline_key: u21,
    outline_backspace,
    outline_step: i32,
    outline_choose,
    outline_close,
    /// `:ls`: the buffer-list overlay (ADR-097), the same keys as `gO`.
    listing_key: u21,
    listing_backspace,
    listing_step: i32,
    listing_choose,
    listing_close,
    jump_back: u32,
    jump_forward: u32,
    mark_set: u8,
    mark_jump: u8,
    details_toggle,
    zoom_in,
    zoom_out,
    zoom_reset,
    reload,
    close_view,
    /// Esc in normal mode with nothing pending: clear search highlights.
    clear_highlights,
    /// `<leader>t`: system → dark → light → system (DESIGN §17).
    theme_cycle,

    // Caret and visual modes.
    caret_move: struct { motion: Motion, count: u32 },
    caret_view: CaretView,
    caret_leave,
    visual_enter: VisualKind,
    visual_leave,
    visual_swap_ends,
    /// `y`: the selection's rendered text. `Y`: the Markdown source behind it (DESIGN §17).
    yank_text,
    yank_source,

    // Hint, pan and h-scroll modes.
    hint_key: u21,
    hint_backspace,
    hint_cancel,
    pan: struct { dx: i32, dy: i32 },
    pan_zoom: i32,
    pan_reset,
    pan_leave,
    hscroll: i32,
    hscroll_start,
    hscroll_end,
    hscroll_leave,

    // The command line and search (the text is `Machine.lineText()`).
    command_line_open,
    command_line_update,
    command_line_complete,
    command_line_cancel,
    /// Enter on the command line. A path inside is a slice of the line: use it before the next key.
    ex: cmdline.Command,
    ex_error: cmdline.ParseError,
    search_open: Direction,
    search_update,
    search_commit,
    search_cancel,
    /// A typed character didn't fit in `limits.command_line_bytes_max`; it was dropped.
    line_full,
};

/// The first key of a two-key sequence, waiting for the second.
const Pending = enum { none, g, z, bracket_open, bracket_close, mark_set, mark_jump, y, leader };

const injected_capacity: usize = @max(limits.keymap_rhs_keys_max, limits.keymap_lhs_keys_max + 1);

pub const Machine = struct {
    mode: Mode = .normal,
    /// Overlay filter-typing state (`gO` and `:ls`, ADR-093/ADR-097): false = navigation (`j`/`k`
    /// move; other printable keys and `/` start the filter), true = printable keys narrow the
    /// filter (`Esc` returns to navigation keeping the filter). Reset when an overlay opens or
    /// the mode is left.
    overlay_typing: bool = false,
    /// The count typed so far; 0 = none.
    count: u32 = 0,
    pending: Pending = .none,
    line_bytes: [limits.command_line_bytes_max]u8 = undefined,
    line_len: u32 = 0,
    /// What opened the line: ':', '/' or '?'.
    line_prompt: u8 = ':',
    /// The config file's normal-mode key mappings (ADR-089); null = built-ins alone. The app
    /// points every window's machine at the process's one table.
    keymap: ?*const keymap.Keymap = null,
    /// Keys typed while matching a mapping's left-hand side (0: none).
    map_buf: [limits.keymap_lhs_keys_max]Key = undefined,
    map_buf_len: usize = 0,
    /// Generated keys: a matched mapping's right-hand side, or a dead-end prefix replayed
    /// through the built-ins. `pump` feeds one at a time; mappings never match these.
    injected: [injected_capacity]Key = undefined,
    injected_head: usize = 0,
    injected_len: usize = 0,

    comptime {
        assert(injected_capacity <= std.math.maxInt(u8) + 1);
    }

    pub fn feed(machine: *Machine, key: Key) ?Command {
        assert(machine.injected_len == 0); // Callers drain with `pump()` before the next key.
        if (key.isBareModifier()) return null;
        return machine.dispatch(key, true);
    }

    /// Whether a mapping or a replayed prefix left keys for `pump`.
    pub fn pumping(machine: *const Machine) bool {
        return machine.injected_len > 0;
    }

    /// Feeds the next generated key through the built-ins without mapping it again. The app
    /// calls this (collecting each command) until `pumping` is false.
    pub fn pump(machine: *Machine) ?Command {
        assert(machine.injected_len > 0);
        const key = machine.popInjected();
        if (key.isBareModifier()) return null;
        return machine.dispatch(key, false);
    }

    fn dispatch(machine: *Machine, key: Key, allow_map: bool) ?Command {
        const command = switch (machine.mode) {
            .normal => machine.feedNormal(key, allow_map),
            .caret, .visual_char, .visual_line => machine.feedCaret(key),
            .hint => machine.feedHint(key),
            .pan => machine.feedPan(key),
            .hscroll => machine.feedHscroll(key),
            .command_line, .search => machine.feedLine(key),
            .outline => machine.feedOutline(key),
            .listing => machine.feedListing(key),
        };
        assert(machine.count <= limits.vim_count_max);
        assert(machine.pending == .none or machine.mode == .normal or machine.isCaretLike());
        assert(machine.map_buf_len == 0 or (machine.mode == .normal and machine.pending == .none));
        return command;
    }

    /// The text after `:` or `/`. Kept after Enter (until the next `:` or `/`), so a path in
    /// an `.ex` command stays valid while the app executes it.
    pub fn lineText(machine: *const Machine) []const u8 {
        assert(machine.line_len <= machine.line_bytes.len);
        return machine.line_bytes[0..machine.line_len];
    }

    /// The prompt to draw before `lineText()` while a line is open (':', '/', '?'), else null.
    pub fn linePrompt(machine: *const Machine) ?u8 {
        return switch (machine.mode) {
            .command_line, .search => machine.line_prompt,
            else => null,
        };
    }

    /// Transitions the app decides: a hint matched (→ normal, pan or hscroll), or a mode ends
    /// because its target went away (→ normal).
    pub fn enter(machine: *Machine, mode: Mode) void {
        assert(switch (mode) {
            .normal => true,
            .pan, .hscroll => machine.mode == .hint,
            .listing => machine.mode == .normal,
            .caret, .visual_char, .visual_line, .hint, .command_line, .search, .outline => false,
        });
        machine.mode = mode;
        machine.count = 0;
        machine.pending = .none;
        machine.overlay_typing = false;
        // An app-driven mode change drops an unfinished mapping match and any generated keys
        // (the app drains `pump` before it handles commands, so normally both are empty).
        machine.map_buf_len = 0;
        machine.injected_head = 0;
        machine.injected_len = 0;
    }

    fn isCaretLike(machine: *const Machine) bool {
        return switch (machine.mode) {
            .caret, .visual_char, .visual_line => true,
            else => false,
        };
    }

    /// A digit extends the count; returns true if the key was consumed as one. `0` with no count
    /// so far is not a digit (it is the `0` motion in caret mode, unbound in normal mode).
    fn takeDigit(machine: *Machine, key: Key) bool {
        if (key.ctrl or key.named != .none or machine.pending != .none) return false;
        switch (key.char) {
            '1'...'9' => {},
            '0' => if (machine.count == 0) return false,
            else => return false,
        }
        machine.count = accumulateCount(machine.count, @intCast(key.char - '0'));
        return true;
    }

    fn feedNormal(machine: *Machine, key: Key, allow_map: bool) ?Command {
        if (allow_map and machine.map_buf_len > 0) return machine.feedMapping(key);
        if (machine.takeDigit(key)) return null;
        if (allow_map and machine.pending == .none) {
            if (machine.keymap) |km| {
                if (km.len > 0 and machine.startMapping(km, key)) return null;
            }
        }
        const count = machine.count;
        const pending = machine.pending;
        machine.count = 0;
        machine.pending = .none;
        if (key.named == .escape) return if (pending == .none and count == 0) .clear_highlights else null;
        if (pending != .none) {
            const command = normalSecond(pending, count, key) orelse return null;
            // `yf` and `gO` are the sequences that change mode.
            if (command == .hint_open) return machine.openHint(command.hint_open);
            if (command == .outline) return machine.switchTo(.outline, .outline);
            return command;
        }
        const n: i32 = @intCast(@max(count, 1));
        if (key.ctrl) return normalCtrl(key.char, n);
        if (key.named != .none) return null;
        const prefix: Pending = switch (key.char) {
            'g' => .g,
            'z' => .z,
            '[' => .bracket_open,
            ']' => .bracket_close,
            'm' => .mark_set,
            '\'' => .mark_jump,
            'y' => .y,
            ' ' => .leader,
            else => .none,
        };
        if (prefix != .none) {
            machine.pending = prefix;
            machine.count = count; // `3gt`: the count belongs to the whole sequence.
            return null;
        }
        return switch (key.char) {
            'j' => .{ .scroll_lines = n },
            'k' => .{ .scroll_lines = -n },
            'G' => .bottom,
            '%' => if (count == 0) null else .{ .percent = @min(count, 100) },
            '{' => .{ .blocks = -n },
            '}' => .{ .blocks = n },
            'n' => .{ .search_next = n },
            'N' => .{ .search_next = -n },
            'f' => machine.openHint(.activate),
            'F' => machine.openHint(.new_tab),
            'v' => machine.switchTo(.caret, .caret_enter),
            'r' => .reload,
            'q' => .close_view,
            ':' => machine.openLine(':', .command_line_open),
            '/' => machine.openLine('/', .{ .search_open = .forward }),
            '?' => machine.openLine('?', .{ .search_open = .backward }),
            else => null,
        };
    }

    /// The first key of a mapping's lhs: buffers it and fires immediately if some mapping's
    /// lhs is just this key. False: no mapping starts with `key`, so the built-ins take it.
    fn startMapping(machine: *Machine, km: *const keymap.Keymap, key: Key) bool {
        assert(machine.map_buf_len == 0 and machine.pending == .none);
        var starts = false;
        for (km.entries[0..km.len]) |*entry| {
            if (Key.eql(entry.lhs[0], key)) {
                starts = true;
                break;
            }
        }
        if (!starts) return false;
        machine.map_buf[0] = key;
        machine.map_buf_len = 1;
        if (km.findExact(machine.map_buf[0..1])) |entry| {
            machine.fireMapping(entry);
            return true;
        }
        // A prefix only (`Keymap.add` rejects a longer lhs sharing a complete one); wait for
        // the next key, as a built-in prefix does.
        assert(km.hasPrefix(machine.map_buf[0..1]));
        return true;
    }

    /// The next key while a mapping's lhs is buffered: extend, fire on an exact match, or
    /// replay the whole sequence through the built-ins when it was no mapping (no timeout).
    fn feedMapping(machine: *Machine, key: Key) ?Command {
        const km = machine.keymap orelse unreachable; // Only set with a keymap.
        assert(machine.map_buf_len > 0 and machine.pending == .none);
        const at_limit = machine.map_buf_len >= machine.map_buf.len;
        if (!at_limit) {
            machine.map_buf[machine.map_buf_len] = key;
            machine.map_buf_len += 1;
            const sequence = machine.map_buf[0..machine.map_buf_len];
            if (km.findExact(sequence)) |entry| {
                machine.fireMapping(entry);
                return null;
            }
            if (km.hasPrefix(sequence)) return null;
        }
        // Dead end: replay the buffered keys (and this one when it didn't fit) as built-ins.
        const buffered = machine.map_buf_len;
        for (0..buffered) |index| machine.pushInjected(machine.map_buf[index]);
        machine.map_buf_len = 0;
        if (at_limit) machine.pushInjected(key);
        return null;
    }

    fn fireMapping(machine: *Machine, entry: *const keymap.Entry) void {
        assert(machine.map_buf_len > 0);
        assert(machine.injected_len == 0);
        machine.map_buf_len = 0;
        const rhs = entry.rhsKeys();
        if (rhs.len == 0) {
            machine.count = 0; // `<Nop>` consumes the key and any count typed before it.
            return;
        }
        // A count typed before the mapped key stays for the generated keys (as Vim passes it
        // into a mapping); the first generated key that produces a command consumes it.
        for (rhs) |key| machine.pushInjected(key);
    }

    fn pushInjected(machine: *Machine, key: Key) void {
        assert(machine.injected_len < machine.injected.len);
        const index = (machine.injected_head + machine.injected_len) % machine.injected.len;
        machine.injected[index] = key;
        machine.injected_len += 1;
    }

    fn popInjected(machine: *Machine) Key {
        assert(machine.injected_len > 0);
        const key = machine.injected[machine.injected_head];
        machine.injected_head = (machine.injected_head + 1) % machine.injected.len;
        machine.injected_len -= 1;
        return key;
    }

    fn normalCtrl(char: u21, n: i32) ?Command {
        return switch (char) {
            'e' => .{ .scroll_lines = n },
            'y' => .{ .scroll_lines = -n },
            'd' => .{ .scroll_half_pages = n },
            'u' => .{ .scroll_half_pages = -n },
            'f' => .{ .scroll_pages = n },
            'b' => .{ .scroll_pages = -n },
            'o' => .{ .jump_back = @intCast(n) },
            'i' => .{ .jump_forward = @intCast(n) },
            // `C-=` is `C-+` without Shift on US-like layouts.
            '+', '=' => .zoom_in,
            '-' => .zoom_out,
            '0' => .zoom_reset,
            else => null,
        };
    }

    /// The second key of a normal-mode sequence. Anything unbound cancels it (returns null).
    fn normalSecond(pending: Pending, count: u32, key: Key) ?Command {
        assert(pending != .none);
        if (key.ctrl or key.named != .none) return null;
        const n: i32 = @intCast(@max(count, 1));
        const char = key.char;
        return switch (pending) {
            .none => unreachable, // Asserted above.
            .g => switch (char) {
                'g' => .top,
                't' => if (count == 0) .tab_next else .{ .tab_goto = count },
                'T' => .{ .tab_previous = @intCast(n) },
                'O' => .outline,
                else => null,
            },
            .z => if (char == 'a') .details_toggle else null,
            .bracket_open => if (char == '[') .{ .headings = -n } else null,
            .bracket_close => if (char == ']') .{ .headings = n } else null,
            .mark_set => if (isMarkName(char)) .{ .mark_set = @intCast(char) } else null,
            .mark_jump => if (isMarkName(char)) .{ .mark_jump = @intCast(char) } else null,
            .y => if (char == 'f') .{ .hint_open = .yank } else null,
            .leader => if (char == 't') .theme_cycle else null,
        };
    }

    fn feedCaret(machine: *Machine, key: Key) ?Command {
        if (machine.takeDigit(key)) return null;
        const count = machine.count;
        const pending = machine.pending;
        machine.count = 0;
        machine.pending = .none;
        if (key.named == .escape) {
            if (pending != .none or count != 0) return null; // Esc first cancels what's typed.
            return switch (machine.mode) {
                .caret => machine.switchTo(.normal, .caret_leave),
                .visual_char, .visual_line => machine.switchTo(.caret, .visual_leave),
                else => unreachable, // feed() routes only caret-like modes here.
            };
        }
        if (key.ctrl or key.named != .none) return null;
        const n = @max(count, 1);
        if (pending != .none) return caretSecond(pending, key.char, n);
        if (motionOf(key.char)) |motion| return .{ .caret_move = .{ .motion = motion, .count = n } };
        return switch (key.char) {
            'g', 'z' => {
                machine.pending = if (key.char == 'g') .g else .z;
                machine.count = count;
                return null;
            },
            'v' => machine.visualKey(.visual_char),
            'V' => machine.visualKey(.visual_line),
            'o' => if (machine.mode == .caret) null else .visual_swap_ends,
            'y' => if (machine.mode == .caret) null else machine.switchTo(.caret, .yank_text),
            'Y' => if (machine.mode == .caret) null else machine.switchTo(.caret, .yank_source),
            else => null,
        };
    }

    fn caretSecond(pending: Pending, char: u21, n: u32) ?Command {
        return switch (pending) {
            .g => if (char == 'g') .{ .caret_move = .{ .motion = .document_start, .count = n } } else null,
            .z => switch (char) {
                'z' => .{ .caret_view = .center },
                't' => .{ .caret_view = .top },
                'b' => .{ .caret_view = .bottom },
                else => null,
            },
            else => unreachable, // Caret mode sets only `g` and `z`.
        };
    }

    /// `v`/`V`: from caret, start that visual kind; in the same kind, leave it (as Vim does);
    /// in the other kind, switch.
    fn visualKey(machine: *Machine, target: Mode) Command {
        assert(target == .visual_char or target == .visual_line);
        if (machine.mode == target) return machine.switchTo(.caret, .visual_leave);
        const kind: VisualKind = if (target == .visual_char) .char else .line;
        return machine.switchTo(target, .{ .visual_enter = kind });
    }

    fn feedHint(machine: *Machine, key: Key) ?Command {
        if (key.named == .escape) return machine.switchTo(.normal, .hint_cancel);
        if (key.named == .backspace) return .hint_backspace;
        if (key.ctrl or key.named != .none) return null;
        return .{ .hint_key = key.char };
    }

    /// `gO`'s overlay (DESIGN §9, ADR-065, ADR-093), the shared overlay grammar (`OverlayInput`):
    /// in navigation, `j`/`k` step, any other printable key starts filter typing with it, and `/`
    /// starts filter typing without adding a character (so a filter may begin with `j`/`k`). While
    /// typing, every printable key narrows the filter and Esc returns to navigation with the
    /// filter kept. `C-n`/`C-j` and `C-p`/`C-k` always step; Enter jumps; Esc in navigation closes.
    fn feedOutline(machine: *Machine, key: Key) ?Command {
        return OverlayInput.feed(machine, key, struct {
            const close: Command = .outline_close;
            const backspace: Command = .outline_backspace;
            const choose: Command = .outline_choose;
            fn typed(char: u21) Command {
                return .{ .outline_key = char };
            }
            fn step(steps: i32) Command {
                return .{ .outline_step = steps };
            }
        });
    }

    /// `:ls`'s overlay (ADR-097): the same keys as `gO`'s, over the buffer table.
    fn feedListing(machine: *Machine, key: Key) ?Command {
        return OverlayInput.feed(machine, key, struct {
            const close: Command = .listing_close;
            const backspace: Command = .listing_backspace;
            const choose: Command = .listing_choose;
            fn typed(char: u21) Command {
                return .{ .listing_key = char };
            }
            fn step(steps: i32) Command {
                return .{ .listing_step = steps };
            }
        });
    }

    fn feedPan(machine: *Machine, key: Key) ?Command {
        if (key.named == .escape) return machine.switchTo(.normal, .pan_leave);
        if (key.ctrl or key.named != .none) return null;
        return switch (key.char) {
            'h' => .{ .pan = .{ .dx = -1, .dy = 0 } },
            'j' => .{ .pan = .{ .dx = 0, .dy = 1 } },
            'k' => .{ .pan = .{ .dx = 0, .dy = -1 } },
            'l' => .{ .pan = .{ .dx = 1, .dy = 0 } },
            '+', '=' => .{ .pan_zoom = 1 },
            '-' => .{ .pan_zoom = -1 },
            '0' => .pan_reset,
            else => null,
        };
    }

    fn feedHscroll(machine: *Machine, key: Key) ?Command {
        if (key.named == .escape) return machine.switchTo(.normal, .hscroll_leave);
        if (key.ctrl or key.named != .none) return null;
        return switch (key.char) {
            'h' => .{ .hscroll = -1 },
            'l' => .{ .hscroll = 1 },
            '0' => .hscroll_start,
            '$' => .hscroll_end,
            else => null,
        };
    }

    fn feedLine(machine: *Machine, key: Key) ?Command {
        const search = machine.mode == .search;
        const update: Command = if (search) .search_update else .command_line_update;
        switch (key.named) {
            .escape => return machine.switchTo(.normal, if (search) .search_cancel else .command_line_cancel),
            // Vim closes an empty line on Backspace.
            .backspace => return if (machine.line_len == 0)
                machine.switchTo(.normal, if (search) .search_cancel else .command_line_cancel)
            else blk: {
                machine.line_len = previousCodepointStart(machine.lineText());
                break :blk update;
            },
            .enter => {
                if (search) return machine.switchTo(.normal, .search_commit);
                const parsed = cmdline.parse(machine.lineText());
                return machine.switchTo(.normal, if (parsed) |ex| .{ .ex = ex } else |err| .{ .ex_error = err });
            },
            .tab => return if (search) null else .command_line_complete,
            .none => {},
        }
        if (key.ctrl) return switch (key.char) {
            'u' => blk: {
                machine.line_len = 0;
                break :blk update;
            },
            'w' => blk: {
                machine.line_len = previousWordStart(machine.lineText());
                break :blk update;
            },
            else => null,
        };
        if (key.char < ' ' or key.char == 0x7f) return null;
        var encoded: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(key.char, &encoded) catch return null; // A lone surrogate types nothing.
        if (machine.line_len + len > machine.line_bytes.len) return .line_full;
        @memcpy(machine.line_bytes[machine.line_len..][0..len], encoded[0..len]);
        machine.line_len += len;
        return update;
    }

    fn openHint(machine: *Machine, action: HintAction) Command {
        return machine.switchTo(.hint, .{ .hint_open = action });
    }

    fn openLine(machine: *Machine, prompt: u8, command: Command) Command {
        assert(prompt == ':' or prompt == '/' or prompt == '?');
        machine.line_len = 0;
        machine.line_prompt = prompt;
        return machine.switchTo(if (prompt == ':') .command_line else .search, command);
    }

    fn switchTo(machine: *Machine, mode: Mode, command: Command) Command {
        machine.mode = mode;
        machine.count = 0;
        machine.pending = .none;
        machine.overlay_typing = false;
        machine.map_buf_len = 0;
        return command;
    }
};

/// The overlay list grammar shared by `gO` and `:ls` (ADR-093/ADR-097): `j`/`k` step in
/// navigation; typing (any other printable key, or `/` with no key) filters; while typing every
/// printable key narrows the filter and Esc returns to navigation; `C-n`/`C-j`/`C-p`/`C-k` step in
/// both states; Enter chooses; Esc in navigation closes. `ops` is a comptime struct type with
/// `close`, `backspace`, `choose` commands and `typed(u21)`/`step(i32)` constructors.
const OverlayInput = struct {
    fn feed(machine: *Machine, key: Key, comptime ops: anytype) ?Command {
        switch (key.named) {
            .escape => {
                if (machine.overlay_typing) {
                    machine.overlay_typing = false;
                    return null;
                }
                return machine.switchTo(.normal, ops.close);
            },
            .backspace => return ops.backspace,
            .enter => return machine.switchTo(.normal, ops.choose),
            else => {},
        }
        if (key.ctrl) return switch (key.char) {
            'n', 'j' => ops.step(1),
            'p', 'k' => ops.step(-1),
            else => null,
        };
        if (key.named != .none) return null;
        if (machine.overlay_typing) return ops.typed(key.char);
        switch (key.char) {
            'j' => return ops.step(1),
            'k' => return ops.step(-1),
            '/' => {
                machine.overlay_typing = true;
                return null;
            },
            else => {
                machine.overlay_typing = true;
                return ops.typed(key.char);
            },
        }
    }
};

/// Appends one decimal digit to a count, saturating at `limits.vim_count_max`.
fn accumulateCount(count: u32, digit: u4) u32 {
    assert(digit <= 9);
    assert(count <= limits.vim_count_max);
    const extended = @as(u64, count) * 10 + digit;
    return @intCast(@min(extended, limits.vim_count_max));
}

fn motionOf(char: u21) ?Motion {
    return switch (char) {
        'h' => .left,
        'j' => .down,
        'k' => .up,
        'l' => .right,
        'w' => .word_next,
        'b' => .word_previous,
        'e' => .word_end,
        'W' => .big_word_next,
        'B' => .big_word_previous,
        'E' => .big_word_end,
        '0' => .line_start,
        '^' => .line_first_char,
        '$' => .line_end,
        'G' => .document_end,
        '{' => .block_previous,
        '}' => .block_next,
        else => null,
    };
}

fn isMarkName(char: u21) bool {
    return char >= 'a' and char <= 'z';
}

/// Where the last codepoint of a valid UTF-8 string starts.
fn previousCodepointStart(text: []const u8) u32 {
    assert(text.len > 0);
    var start = text.len - 1;
    while (start > 0 and text[start] & 0xc0 == 0x80) start -= 1;
    return @intCast(start);
}

/// Vim's `C-w` on the command line: drop trailing spaces, then the word before them.
fn previousWordStart(text: []const u8) u32 {
    var end = text.len;
    while (end > 0 and text[end - 1] == ' ') end -= 1;
    while (end > 0 and text[end - 1] != ' ') end -= 1;
    return @intCast(end);
}

const testing = std.testing;

/// Vim notation → keys: plain characters, `<Esc>` `<CR>` `<BS>` `<Tab>` `<Space>`, `<C-x>`.
fn keysOf(notation: []const u8, out: []Key) []const Key {
    var count: usize = 0;
    var at: usize = 0;
    while (at < notation.len) : (count += 1) {
        if (notation[at] == '<') {
            const close = std.mem.indexOfScalarPos(u8, notation, at, '>').?;
            const name = notation[at + 1 .. close];
            at = close + 1;
            out[count] = if (std.mem.startsWith(u8, name, "C-"))
                .{ .char = name[2], .ctrl = true }
            else if (std.mem.eql(u8, name, "Space"))
                .{ .char = ' ' }
            else if (std.mem.eql(u8, name, "Shift"))
                .{} // A bare modifier press.
            else
                .{ .named = namedOf(name) };
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(notation[at]) catch unreachable;
        out[count] = .{ .char = std.unicode.utf8Decode(notation[at..][0..len]) catch unreachable };
        at += len;
    }
    return out[0..count];
}

fn namedOf(name: []const u8) Key.Named {
    const names = [_]struct { []const u8, Key.Named }{ .{ "Esc", .escape }, .{ "CR", .enter }, .{ "BS", .backspace }, .{ "Tab", .tab } };
    for (names) |entry| {
        if (std.mem.eql(u8, name, entry[0])) return entry[1];
    }
    unreachable; // A typo in a test row.
}

const Row = struct {
    from: Mode = .normal,
    keys: []const u8,
    /// The commands the keys produce, in order (keys that produce none add nothing).
    expected: []const Command,
    to: ?Mode = null, // null: same as `from`
};

fn runRow(row: Row) !void {
    var machine: Machine = .{ .mode = row.from };
    var key_buffer: [64]Key = undefined;
    var produced: [16]Command = undefined;
    var produced_len: usize = 0;
    for (keysOf(row.keys, &key_buffer)) |key| {
        if (machine.feed(key)) |command| {
            produced[produced_len] = command;
            produced_len += 1;
        }
    }
    errdefer std.debug.print("row {t} \"{s}\"\n", .{ row.from, row.keys });
    try testing.expectEqualDeep(row.expected, produced[0..produced_len]);
    try testing.expectEqual(row.to orelse row.from, machine.mode);
}

test "normal mode: the viewport keys of DESIGN §9" {
    const rows = [_]Row{
        .{ .keys = "j", .expected = &.{.{ .scroll_lines = 1 }} },
        .{ .keys = "5k", .expected = &.{.{ .scroll_lines = -5 }} },
        .{ .keys = "<C-e><C-y>", .expected = &.{ .{ .scroll_lines = 1 }, .{ .scroll_lines = -1 } } },
        .{ .keys = "2<C-d><C-u>", .expected = &.{ .{ .scroll_half_pages = 2 }, .{ .scroll_half_pages = -1 } } },
        .{ .keys = "<C-f><C-b>", .expected = &.{ .{ .scroll_pages = 1 }, .{ .scroll_pages = -1 } } },
        .{ .keys = "ggG", .expected = &.{ .top, .bottom } },
        .{ .keys = "50%", .expected = &.{.{ .percent = 50 }} },
        .{ .keys = "250%", .expected = &.{.{ .percent = 100 }} },
        .{ .keys = "%", .expected = &.{} }, // Vim's bracket match: nothing to match in a reader.
        .{ .keys = "{3}", .expected = &.{ .{ .blocks = -1 }, .{ .blocks = 3 } } },
        .{ .keys = "[[2]]", .expected = &.{ .{ .headings = -1 }, .{ .headings = 2 } } },
        .{ .keys = "nN", .expected = &.{ .{ .search_next = 1 }, .{ .search_next = -1 } } },
        .{ .keys = "gt3gt2gT", .expected = &.{ .tab_next, .{ .tab_goto = 3 }, .{ .tab_previous = 2 } } },
        .{ .keys = "g<Shift>T", .expected = &.{.{ .tab_previous = 1 }} }, // Shift between the keys.
        .{ .keys = "gO", .expected = &.{.outline}, .to = .outline },
        .{ .keys = "<Esc>", .from = .outline, .expected = &.{.outline_close}, .to = .normal },
        .{ .keys = "<C-o>2<C-i>", .expected = &.{ .{ .jump_back = 1 }, .{ .jump_forward = 2 } } },
        .{ .keys = "ma'a", .expected = &.{ .{ .mark_set = 'a' }, .{ .mark_jump = 'a' } } },
        .{ .keys = "mA'1", .expected = &.{} }, // Only a–z name a mark.
        .{ .keys = "za", .expected = &.{.details_toggle} },
        .{ .keys = "<C-+><C-=><C-->", .expected = &.{ .zoom_in, .zoom_in, .zoom_out } },
        .{ .keys = "<C-0>", .expected = &.{.zoom_reset} }, // Ctrl turns `0` into a key, not a count.
        .{ .keys = "rq", .expected = &.{ .reload, .close_view } },
        .{ .keys = "<Esc>", .expected = &.{.clear_highlights} },
        .{ .keys = "<Space>t", .expected = &.{.theme_cycle} },
        .{ .keys = "<Space>x<Space>t", .expected = &.{.theme_cycle} }, // An unbound leader key cancels.
        .{ .keys = "<Space><Space>t", .expected = &.{} }, // The cancelling key is swallowed, as in Vim.
    };
    for (rows) |row| try runRow(row);
}

test "gO: j/k move, typing filters, / starts typing, Esc steps back, Enter chooses" {
    const rows = [_]Row{
        .{ .keys = "jk", .from = .outline, .expected = &.{ .{ .outline_step = 1 }, .{ .outline_step = -1 } } },
        .{ .keys = "abc", .from = .outline, .expected = &.{ .{ .outline_key = 'a' }, .{ .outline_key = 'b' }, .{ .outline_key = 'c' } } },
        .{ .keys = "ajk", .from = .outline, .expected = &.{ .{ .outline_key = 'a' }, .{ .outline_key = 'j' }, .{ .outline_key = 'k' } } },
        .{ .keys = "/jk", .from = .outline, .expected = &.{ .{ .outline_key = 'j' }, .{ .outline_key = 'k' } } },
        .{ .keys = "a<Esc>j", .from = .outline, .expected = &.{ .{ .outline_key = 'a' }, .{ .outline_step = 1 } } },
        .{ .keys = "/<Esc>k", .from = .outline, .expected = &.{.{ .outline_step = -1 }} },
        .{ .keys = "a<BS>j", .from = .outline, .expected = &.{ .{ .outline_key = 'a' }, .outline_backspace, .{ .outline_key = 'j' } } },
        .{ .keys = "a<C-n><C-j><C-p><C-k>", .from = .outline, .expected = &.{ .{ .outline_key = 'a' }, .{ .outline_step = 1 }, .{ .outline_step = 1 }, .{ .outline_step = -1 }, .{ .outline_step = -1 } } },
        .{ .keys = "a<CR>", .from = .outline, .expected = &.{ .{ .outline_key = 'a' }, .outline_choose }, .to = .normal },
        .{ .keys = "a<Esc><Esc>", .from = .outline, .expected = &.{ .{ .outline_key = 'a' }, .outline_close }, .to = .normal },
        .{ .keys = "gOj", .from = .normal, .expected = &.{ .outline, .{ .outline_step = 1 } }, .to = .outline },
        .{ .keys = "gOa<Esc><Esc>gOjk", .from = .normal, .expected = &.{ .outline, .{ .outline_key = 'a' }, .outline_close, .outline, .{ .outline_step = 1 }, .{ .outline_step = -1 } }, .to = .outline },
        .{ .keys = "<BS>", .from = .outline, .expected = &.{.outline_backspace} },
        .{ .keys = "<C-n><C-j><C-p><C-k>", .from = .outline, .expected = &.{ .{ .outline_step = 1 }, .{ .outline_step = 1 }, .{ .outline_step = -1 }, .{ .outline_step = -1 } } },
        .{ .keys = "<CR>", .from = .outline, .expected = &.{.outline_choose}, .to = .normal },
        .{ .keys = "<Esc>", .from = .outline, .expected = &.{.outline_close}, .to = .normal },
        .{ .keys = "<Tab>", .from = .outline, .expected = &.{} },
    };
    for (rows) |row| try runRow(row);
}

test "gO: enter(normal) after a layout change resets the outline to navigation" {
    var machine: Machine = .{};
    _ = machine.feed(.{ .char = 'g' });
    _ = machine.feed(.{ .char = 'O' });
    _ = machine.feed(.{ .char = 'a' }); // Starts filter typing.
    machine.enter(.normal); // The app closes the outline on a layout change.
    _ = machine.feed(.{ .char = 'g' });
    _ = machine.feed(.{ .char = 'O' });
    const command = machine.feed(.{ .char = 'j' }) orelse return error.TestExpectedCommand;
    try testing.expectEqualDeep(Command{ .outline_step = 1 }, command);
}

test ":ls: j/k move, typing filters, / starts typing, Esc steps back, Enter chooses" {
    const rows = [_]Row{
        .{ .keys = "jk", .from = .listing, .expected = &.{ .{ .listing_step = 1 }, .{ .listing_step = -1 } } },
        .{ .keys = "abc", .from = .listing, .expected = &.{ .{ .listing_key = 'a' }, .{ .listing_key = 'b' }, .{ .listing_key = 'c' } } },
        .{ .keys = "ajk", .from = .listing, .expected = &.{ .{ .listing_key = 'a' }, .{ .listing_key = 'j' }, .{ .listing_key = 'k' } } },
        .{ .keys = "/jk", .from = .listing, .expected = &.{ .{ .listing_key = 'j' }, .{ .listing_key = 'k' } } },
        .{ .keys = "a<Esc>j", .from = .listing, .expected = &.{ .{ .listing_key = 'a' }, .{ .listing_step = 1 } } },
        .{ .keys = "/<Esc>k", .from = .listing, .expected = &.{.{ .listing_step = -1 }} },
        .{ .keys = "a<BS>j", .from = .listing, .expected = &.{ .{ .listing_key = 'a' }, .listing_backspace, .{ .listing_key = 'j' } } },
        .{ .keys = "a<C-n><C-j><C-p><C-k>", .from = .listing, .expected = &.{ .{ .listing_key = 'a' }, .{ .listing_step = 1 }, .{ .listing_step = 1 }, .{ .listing_step = -1 }, .{ .listing_step = -1 } } },
        .{ .keys = "a<CR>", .from = .listing, .expected = &.{ .{ .listing_key = 'a' }, .listing_choose }, .to = .normal },
        .{ .keys = "a<Esc><Esc>", .from = .listing, .expected = &.{ .{ .listing_key = 'a' }, .listing_close }, .to = .normal },
        .{ .keys = "<BS>", .from = .listing, .expected = &.{.listing_backspace} },
        .{ .keys = "<C-n><C-j><C-p><C-k>", .from = .listing, .expected = &.{ .{ .listing_step = 1 }, .{ .listing_step = 1 }, .{ .listing_step = -1 }, .{ .listing_step = -1 } } },
        .{ .keys = "<CR>", .from = .listing, .expected = &.{.listing_choose}, .to = .normal },
        .{ .keys = "<Esc>", .from = .listing, .expected = &.{.listing_close}, .to = .normal },
        .{ .keys = "<Tab>", .from = .listing, .expected = &.{} },
    };
    for (rows) |row| try runRow(row);
}

test ":ls: enter(listing) from normal is accepted and resets overlay typing" {
    var machine: Machine = .{};
    machine.overlay_typing = true;
    machine.enter(.listing);
    try testing.expectEqual(Mode.listing, machine.mode);
    try testing.expect(!machine.overlay_typing);
    const command = machine.feed(.{ .char = 'j' }) orelse return error.TestExpectedCommand;
    try testing.expectEqualDeep(Command{ .listing_step = 1 }, command);
}

test "a pending prefix or a count is cancelled, never half-run" {
    const rows = [_]Row{
        .{ .keys = "g<Esc>j", .expected = &.{.{ .scroll_lines = 1 }} }, // Esc cancels without clearing highlights.
        .{ .keys = "3<Esc>j", .expected = &.{.{ .scroll_lines = 1 }} },
        .{ .keys = "gxj", .expected = &.{.{ .scroll_lines = 1 }} }, // `x` is unbound: `g` dropped, `j` runs alone.
        .{ .keys = "g3gg", .expected = &.{.top} }, // The digit cancels the `g`, then `3gg` = `gg`.
        .{ .keys = "3xj", .expected = &.{.{ .scroll_lines = 1 }} }, // An unbound key drops the count too.
        .{ .keys = "0j", .expected = &.{.{ .scroll_lines = 1 }} }, // A leading `0` is no count.
        .{ .keys = "10j", .expected = &.{.{ .scroll_lines = 10 }} },
        .{ .keys = "9999999j", .expected = &.{.{ .scroll_lines = limits.vim_count_max }} }, // Saturates.
        .{ .keys = "g<C-d>j", .expected = &.{.{ .scroll_lines = 1 }} },
    };
    for (rows) |row| try runRow(row);
}

test "caret and visual modes" {
    const rows = [_]Row{
        .{ .keys = "v", .expected = &.{.caret_enter}, .to = .caret },
        .{ .from = .caret, .keys = "3w0$", .expected = &.{
            .{ .caret_move = .{ .motion = .word_next, .count = 3 } },
            .{ .caret_move = .{ .motion = .line_start, .count = 1 } },
            .{ .caret_move = .{ .motion = .line_end, .count = 1 } },
        } },
        .{ .from = .caret, .keys = "10l", .expected = &.{.{ .caret_move = .{ .motion = .right, .count = 10 } }} },
        .{ .from = .caret, .keys = "ggG", .expected = &.{
            .{ .caret_move = .{ .motion = .document_start, .count = 1 } },
            .{ .caret_move = .{ .motion = .document_end, .count = 1 } },
        } },
        .{ .from = .caret, .keys = "zzztzb", .expected = &.{ .{ .caret_view = .center }, .{ .caret_view = .top }, .{ .caret_view = .bottom } } },
        .{ .from = .caret, .keys = "oyY", .expected = &.{} }, // Need a selection.
        .{ .from = .caret, .keys = "<Esc>", .expected = &.{.caret_leave}, .to = .normal },
        .{ .from = .caret, .keys = "v", .expected = &.{.{ .visual_enter = .char }}, .to = .visual_char },
        .{ .from = .caret, .keys = "V", .expected = &.{.{ .visual_enter = .line }}, .to = .visual_line },
        .{ .from = .visual_char, .keys = "V", .expected = &.{.{ .visual_enter = .line }}, .to = .visual_line },
        .{ .from = .visual_char, .keys = "v", .expected = &.{.visual_leave}, .to = .caret },
        .{ .from = .visual_line, .keys = "<Esc>", .expected = &.{.visual_leave}, .to = .caret },
        .{ .from = .visual_char, .keys = "2<Esc>", .expected = &.{}, .to = .visual_char }, // Esc cancels the count first.
        .{ .from = .visual_char, .keys = "o", .expected = &.{.visual_swap_ends} },
        .{ .from = .visual_char, .keys = "y", .expected = &.{.yank_text}, .to = .caret },
        .{ .from = .visual_line, .keys = "Y", .expected = &.{.yank_source}, .to = .caret },
    };
    for (rows) |row| try runRow(row);
}

test "hints, pan and h-scroll" {
    const rows = [_]Row{
        .{ .keys = "f", .expected = &.{.{ .hint_open = .activate }}, .to = .hint },
        .{ .keys = "F", .expected = &.{.{ .hint_open = .new_tab }}, .to = .hint },
        .{ .keys = "yf", .expected = &.{.{ .hint_open = .yank }}, .to = .hint },
        .{ .keys = "3f", .expected = &.{.{ .hint_open = .activate }}, .to = .hint }, // The count is dropped.
        .{ .from = .hint, .keys = "fj<BS>", .expected = &.{ .{ .hint_key = 'f' }, .{ .hint_key = 'j' }, .hint_backspace } },
        .{ .from = .hint, .keys = "<Esc>", .expected = &.{.hint_cancel}, .to = .normal },
        .{ .from = .pan, .keys = "hjkl+-0", .expected = &.{
            .{ .pan = .{ .dx = -1, .dy = 0 } }, .{ .pan = .{ .dx = 0, .dy = 1 } },
            .{ .pan = .{ .dx = 0, .dy = -1 } }, .{ .pan = .{ .dx = 1, .dy = 0 } },
            .{ .pan_zoom = 1 },                 .{ .pan_zoom = -1 },
            .pan_reset,
        } },
        .{ .from = .pan, .keys = "<Esc>", .expected = &.{.pan_leave}, .to = .normal },
        .{ .from = .hscroll, .keys = "hl0$", .expected = &.{ .{ .hscroll = -1 }, .{ .hscroll = 1 }, .hscroll_start, .hscroll_end } },
        .{ .from = .hscroll, .keys = "<Esc>", .expected = &.{.hscroll_leave}, .to = .normal },
    };
    for (rows) |row| try runRow(row);
}

test "the command line runs through cmdline.parse" {
    const rows = [_]Row{
        .{ .keys = ":", .expected = &.{.command_line_open}, .to = .command_line },
        .{ .keys = ":q<CR>", .expected = &.{ .command_line_open, .command_line_update, .{ .ex = .quit } } },
        .{ .keys = ":e a.md<CR>", .expected = &.{ .command_line_open, .command_line_update, .command_line_update, .command_line_update, .command_line_update, .command_line_update, .command_line_update, .{ .ex = .{ .edit = "a.md" } } } },
        .{ .keys = ":zz<CR>", .expected = &.{ .command_line_open, .command_line_update, .command_line_update, .{ .ex_error = error.UnknownCommand } } },
        .{ .keys = ":<BS>", .expected = &.{ .command_line_open, .command_line_cancel } }, // Backspace on an empty line closes it.
        .{ .keys = ":x<Esc>", .expected = &.{ .command_line_open, .command_line_update, .command_line_cancel } },
        .{ .keys = ":e<Tab>", .expected = &.{ .command_line_open, .command_line_update, .command_line_complete }, .to = .command_line },
        .{ .keys = "/ab<CR>", .expected = &.{ .{ .search_open = .forward }, .search_update, .search_update, .search_commit } },
        .{ .keys = "?a<Esc>", .expected = &.{ .{ .search_open = .backward }, .search_update, .search_cancel } },
        .{ .keys = "3:", .expected = &.{.command_line_open}, .to = .command_line },
    };
    for (rows) |row| try runRow(row);
}

test "line editing: UTF-8, C-u, C-w, the byte limit" {
    var machine: Machine = .{};
    var key_buffer: [64]Key = undefined;
    for (keysOf("/café x", &key_buffer)) |key| _ = machine.feed(key);
    try testing.expectEqualStrings("café x", machine.lineText());
    for (keysOf("<BS><BS>", &key_buffer)) |key| _ = machine.feed(key);
    try testing.expectEqualStrings("café", machine.lineText());
    _ = machine.feed(.{ .named = .backspace }); // `é` is two bytes and goes as one.
    try testing.expectEqualStrings("caf", machine.lineText());
    for (keysOf(" foo  <C-w>", &key_buffer)) |key| _ = machine.feed(key);
    try testing.expectEqualStrings("caf ", machine.lineText());
    _ = machine.feed(.{ .char = 'u', .ctrl = true });
    try testing.expectEqualStrings("", machine.lineText());
    try testing.expectEqual(Mode.search, machine.mode);
    for (0..limits.command_line_bytes_max) |_| try testing.expectEqual(Command.search_update, machine.feed(.{ .char = 'a' }).?);
    try testing.expectEqual(Command.line_full, machine.feed(.{ .char = 'a' }).?);
    try testing.expectEqual(Command.line_full, machine.feed(.{ .char = 'é' }).?);
    try testing.expectEqual(limits.command_line_bytes_max, machine.lineText().len);
}

test "accumulateCount saturates and treats digits in order" {
    try testing.expectEqual(@as(u32, 7), accumulateCount(0, 7));
    try testing.expectEqual(@as(u32, 120), accumulateCount(12, 0));
    try testing.expectEqual(limits.vim_count_max, accumulateCount(limits.vim_count_max, 9));
    try testing.expectEqual(limits.vim_count_max, accumulateCount(limits.vim_count_max / 10 + 1, 0));
}

/// Every key the sweeps try: printable ASCII, a non-ASCII letter, Ctrl+each of those, the
/// named keys, and a bare modifier.
fn sweepKeys() [2 * 96 + 6]Key {
    var keys: [2 * 96 + 6]Key = undefined;
    var at: usize = 0;
    for ([_]bool{ false, true }) |ctrl| {
        for (' '..'~' + 1) |char| {
            keys[at] = .{ .char = @intCast(char), .ctrl = ctrl };
            at += 1;
        }
        keys[at] = .{ .char = 'é', .ctrl = ctrl };
        at += 1;
    }
    for ([_]Key.Named{ .escape, .enter, .backspace, .tab }) |named| {
        keys[at] = .{ .named = named };
        at += 1;
    }
    keys[at] = .{};
    keys[at + 1] = .{ .char = 'x' };
    return keys;
}

/// Every reachable (mode, pending, count) start state, in a form the sweeps can loop over.
fn sweepStarts() [64]Machine {
    var starts: [64]Machine = undefined;
    var len: usize = 0;
    for (std.enums.values(Mode)) |mode| {
        const caret_like = switch (mode) {
            .normal, .caret, .visual_char, .visual_line => true,
            else => false,
        };
        for (std.enums.values(Pending)) |pending| {
            const reachable = pending == .none or mode == .normal or
                (caret_like and (pending == .g or pending == .z));
            if (!reachable) continue;
            for ([_]u32{ 0, 3 }) |count| {
                if (count != 0 and !caret_like) continue;
                starts[len] = .{ .mode = mode, .pending = pending, .count = count };
                len += 1;
            }
        }
    }
    @memset(starts[len..], .{ .mode = .normal });
    return starts;
}

test "exhaustive: every key from every state keeps the invariants" {
    const keys = sweepKeys();
    for (sweepStarts()) |start| {
        for (keys) |key| {
            var machine = start;
            const command = machine.feed(key);
            errdefer std.debug.print("{t}/{t}/{d} + {any} → {any}\n", .{ start.mode, start.pending, start.count, key, command });
            // A bare modifier changes nothing at all.
            if (key.isBareModifier()) try testing.expectEqualDeep(start, machine);
            // A command always consumes the pending prefix and the count.
            if (command != null) {
                try testing.expectEqual(Pending.none, machine.pending);
                try testing.expectEqual(@as(u32, 0), machine.count);
            }
            // A key that produced nothing left at most a prefix or a count behind, and only in
            // the modes that have them.
            if (machine.pending != .none) try testing.expect(start.mode == .normal or machine.isCaretLike());
            // Esc never leaves a prefix or a count, from anywhere.
            if (key.named == .escape) {
                try testing.expectEqual(Pending.none, machine.pending);
                try testing.expectEqual(@as(u32, 0), machine.count);
            }
        }
    }
}

test "exhaustive: two Escs reach normal mode from every state but hint-entered ones" {
    for (sweepStarts()) |start| {
        var machine = start;
        _ = machine.feed(.{ .named = .escape });
        _ = machine.feed(.{ .named = .escape });
        _ = machine.feed(.{ .named = .escape }); // visual → caret → normal, plus a cancelled count.
        try testing.expectEqual(Mode.normal, machine.mode);
    }
}

test "exhaustive: the grammar is prefix-free (no key is both a command and a prefix)" {
    // From a clean state, each key either produces a command, leaves a prefix, or does nothing:
    // never a command *and* a later different meaning. Two-key sequences then always resolve.
    const keys = sweepKeys();
    for ([_]Mode{ .normal, .caret, .visual_char, .visual_line }) |mode| {
        for (keys) |first| {
            var machine: Machine = .{ .mode = mode };
            const command = machine.feed(first);
            if (machine.pending == .none) continue;
            try testing.expect(command == null);
            for (keys) |second| {
                if (second.isBareModifier()) continue; // Keeps the prefix by design.
                var after = machine;
                _ = after.feed(second);
                // The second key always resolves the prefix: no third key is ever needed.
                try testing.expectEqual(Pending.none, after.pending);
            }
        }
    }
}

test "random key streams never break an invariant" {
    var prng: std.Random.DefaultPrng = .init(0x76696d);
    const random = prng.random();
    const keys = sweepKeys();
    var machine: Machine = .{};
    for (0..200_000) |_| {
        const key = keys[random.uintLessThan(usize, keys.len)];
        _ = machine.feed(key);
        // The app drives hint resolution; emulate it now and then.
        if (machine.mode == .hint and random.uintLessThan(u8, 8) == 0) {
            machine.enter(switch (random.uintLessThan(u8, 3)) {
                0 => .normal,
                1 => .pan,
                else => .hscroll,
            });
        }
        try testing.expect(machine.lineText().len <= limits.command_line_bytes_max);
        _ = std.unicode.utf8CountCodepoints(machine.lineText()) catch return error.TestUnexpectedResult;
    }
}

fn addMap(map: *keymap.Keymap, lhs_text: []const u8, rhs_text: []const u8) void {
    var lhs_buffer: [limits.keymap_lhs_keys_max]Key = undefined;
    var rhs_buffer: [limits.keymap_rhs_keys_max]Key = undefined;
    const lhs = keymap.parseKeys(lhs_text, &lhs_buffer) catch unreachable;
    const rhs = keymap.parseKeys(rhs_text, &rhs_buffer) catch unreachable;
    map.add(lhs, rhs) catch unreachable;
}

/// Feeds `keys` through `machine`, pumping generated keys after each one, and collects every
/// command (one per key at most, plus one per generated key).
fn expectCommands(expected: []const Command, actual: []const Command) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |e, a| try testing.expectEqualDeep(e, a);
}

fn feedAllKeys(machine: *Machine, keys: []const Key, out: []Command) []Command {
    var len: usize = 0;
    for (keys) |key| {
        var command = machine.feed(key);
        while (true) {
            if (command) |c| {
                out[len] = c;
                len += 1;
            }
            if (!machine.pumping()) break;
            command = machine.pump();
        }
    }
    return out[0..len];
}

fn feedNotation(machine: *Machine, text: []const u8, out: []Command) []Command {
    var keys_buffer: [32]Key = undefined;
    const keys = keymap.parseKeys(text, &keys_buffer) catch unreachable;
    return feedAllKeys(machine, keys, out);
}

test "mappings: single-key overrides, counts and <Nop>" {
    var map: keymap.Keymap = .{};
    addMap(&map, "J", "5j");
    addMap(&map, "K", "j");
    addMap(&map, "j", "k");
    addMap(&map, "x", "");
    var machine: Machine = .{ .keymap = &map };
    var commands: [16]Command = undefined;

    try expectCommands(&.{.{ .scroll_lines = 5 }}, feedNotation(&machine, "J", &commands));
    try expectCommands(&.{.{ .scroll_lines = 3 }}, feedNotation(&machine, "3K", &commands));
    try expectCommands(&.{.{ .scroll_lines = -1 }}, feedNotation(&machine, "j", &commands));
    try testing.expectEqual(@as(usize, 0), feedNotation(&machine, "x", &commands).len);
    try testing.expectEqual(@as(u32, 0), machine.count);
    // The built-ins the mapping replaced are still there for keys it didn't name.
    try expectCommands(&.{.{ .scroll_lines = -2 }}, feedNotation(&machine, "2k", &commands));
}

test "mappings: multi-key lhs, overrides and dead-end replay keep the built-ins" {
    var map: keymap.Keymap = .{};
    addMap(&map, "gg", "G");
    addMap(&map, "gx", "j");
    addMap(&map, "<Space>q", "G");
    var machine: Machine = .{ .keymap = &map };
    var commands: [16]Command = undefined;

    try expectCommands(&.{.bottom}, feedNotation(&machine, "gg", &commands)); // Mapped.
    try expectCommands(&.{.{ .scroll_lines = 1 }}, feedNotation(&machine, "gx", &commands));
    try expectCommands(&.{.bottom}, feedNotation(&machine, "<Space>q", &commands));
    // `g` followed by something that isn't a mapping replays `g` then that key through the
    // built-ins: a sibling map `gx` leaves the built-in `gg` and `<leader>t` working.
    var map2: keymap.Keymap = .{};
    addMap(&map2, "gx", "j");
    addMap(&map2, "<Space>q", "G");
    var machine2: Machine = .{ .keymap = &map2 };
    try expectCommands(&.{.top}, feedNotation(&machine2, "gg", &commands));
    try expectCommands(&.{.theme_cycle}, feedNotation(&machine2, "<Space>t", &commands));
    try testing.expectEqual(@as(usize, 0), feedNotation(&machine2, "gj", &commands).len);
}

test "mappings: rhs can enter a mode, open the command line, and never re-maps" {
    var map: keymap.Keymap = .{};
    addMap(&map, "Q", ":q<CR>");
    addMap(&map, "vj", "2j"); // lhs is `vj`; rhs is `2j` in normal mode.
    addMap(&map, "a", "b");
    addMap(&map, "b", "j");
    var machine: Machine = .{ .keymap = &map };
    var commands: [32]Command = undefined;

    try expectCommands(&.{
        .command_line_open,
        .command_line_update,
        .{ .ex = .quit },
    }, feedNotation(&machine, "Q", &commands));
    try testing.expectEqual(Mode.normal, machine.mode);

    try expectCommands(&.{.{ .scroll_lines = 2 }}, feedNotation(&machine, "vj", &commands));

    // `a` expands to `b`; `b` is itself mapped to `j`, but generated keys bypass mappings.
    try testing.expectEqual(@as(usize, 0), feedNotation(&machine, "a", &commands).len);
    try expectCommands(&.{.{ .scroll_lines = 1 }}, feedNotation(&machine, "b", &commands));
}

test "mappings: rhs in a new mode is fed in that mode (caret movement)" {
    var map: keymap.Keymap = .{};
    addMap(&map, "c", "vj");
    var machine: Machine = .{ .keymap = &map };
    var commands: [16]Command = undefined;
    try expectCommands(&.{
        .caret_enter,
        .{ .caret_move = .{ .motion = .down, .count = 1 } },
    }, feedNotation(&machine, "c", &commands));
    try testing.expectEqual(Mode.caret, machine.mode);
}

test "mappings: Esc cancels a buffered lhs and alone still clears highlights" {
    var map: keymap.Keymap = .{};
    addMap(&map, "gg", "G");
    var machine: Machine = .{ .keymap = &map };
    var commands: [16]Command = undefined;
    // `g` buffers; Esc makes it a dead end and replays `g` then Esc: the `g` prefix is cancelled.
    try testing.expectEqual(@as(usize, 0), feedNotation(&machine, "g<Esc>", &commands).len);
    try testing.expectEqual(Pending.none, machine.pending);
    try testing.expectEqual(@as(u32, 0), machine.count);
    try testing.expectEqual(@as(usize, 0), machine.map_buf_len);
    try expectCommands(&.{.clear_highlights}, feedNotation(&machine, "<Esc>", &commands));
    try expectCommands(&.{.bottom}, feedNotation(&machine, "gg", &commands));
}

test "mappings: generated keys are capped and drained before the next physical key" {
    var map: keymap.Keymap = .{};
    addMap(&map, "x", "jjjjjjjjjjjjjjjjjjjjjjjjjjjjjjjj"); // 32 keys = keymap_rhs_keys_max
    var machine: Machine = .{ .keymap = &map };
    var commands: [40]Command = undefined;
    const produced = feedNotation(&machine, "x", &commands);
    try testing.expectEqual(@as(usize, limits.keymap_rhs_keys_max), produced.len);
    for (produced) |command| try expectCommands(&.{.{ .scroll_lines = 1 }}, &.{command});
    try testing.expect(!machine.pumping());
}

test "exhaustive: random key streams with a keymap keep every invariant" {
    var map: keymap.Keymap = .{};
    addMap(&map, "gg", "G");
    addMap(&map, "gx", "j");
    addMap(&map, "<Space>q", "G");
    addMap(&map, "<C-d>", "<C-f>");
    addMap(&map, "Q", ":set bg=dark<CR>");
    addMap(&map, "x", "");
    addMap(&map, "ab", "vj");
    var prng: std.Random.DefaultPrng = .init(0x6d6170);
    const random = prng.random();
    const keys = sweepKeys();
    var machine: Machine = .{ .keymap = &map };
    for (0..100_000) |_| {
        const key = keys[random.uintLessThan(usize, keys.len)];
        _ = machine.feed(key);
        while (machine.pumping()) _ = machine.pump();
        try testing.expect(machine.count <= limits.vim_count_max);
        try testing.expect(machine.pending == .none or machine.mode == .normal or machine.isCaretLike());
        try testing.expect(machine.map_buf_len <= limits.keymap_lhs_keys_max);
        try testing.expect(machine.map_buf_len == 0 or machine.pending == .none);
        try testing.expect(!machine.pumping());
        try testing.expect(machine.lineText().len <= limits.command_line_bytes_max);
        if (machine.mode == .hint and random.uintLessThan(u8, 8) == 0) {
            machine.enter(.normal);
        }
        if (machine.mode == .outline and random.uintLessThan(u8, 8) == 0) {
            machine.enter(.normal);
        }
    }
}
