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
const layout = @import("layout");
const vim = @import("vim");
const navigate = @import("navigate.zig");
const SmoothScroll = @import("smooth_scroll.zig").SmoothScroll;
const hscroll_mod = @import("hscroll.zig");
const pan_mod = @import("pan.zig");
const zoom_mod = @import("zoom.zig");
const caret_mod = @import("caret.zig");
const docs = @import("docs.zig");
const tabs_mod = @import("tabs.zig");
const jumplist_mod = @import("jumplist.zig");
const scroll_anchor = @import("scroll_anchor.zig");

const sdl = platform.sdl;
const theme = style.theme;
const assert = std.debug.assert;
const log = std.log.scoped(.frame_state);

/// One view of a document (DESIGN §9 "Object model", ADR-058): which one, and where in it. When it
/// leaves a document, the scroll and the h-scroll offsets stay with the document (`docs.Place`).
pub const View = struct {
    /// The document table's slot it shows (`docs.Buffers`).
    doc: docs.DocId = 0,
    /// From the document's top to the viewport's top, in physical 1/64 px. Keys move it by whole
    /// pixels; scroll anchoring (DESIGN §8) may leave a fraction, so content anchored across an
    /// edit above it keeps its exact place and lands on the same pixels.
    scroll_64: i32 = 0,
    /// The largest scroll: the document's height minus the viewport's, never negative. The app
    /// sets it after each layout (`setScrollMax`).
    scroll_max_64: i32 = 0,
    /// The page keys' animation (DESIGN §17); `scroll_64` follows it on each `tick`.
    smooth: SmoothScroll = .{},
    /// Wide tables and code scrolled sideways, and the one h-scroll mode moves (M4 task 3b). The
    /// app focuses it from a hint and carries it across layouts (`Session.syncHScroll`).
    hscroll: hscroll_mod.HScroll = .{},
    /// The diagram pan/zoom mode focuses (M8, ADR-087): its zoom and pan inside the diagram's
    /// viewport. The app focuses it from a hint and reconciles it with layouts (`Session.syncPan`).
    pan: pan_mod.Pan = .{},
    /// Caret mode's caret (M4 task 4a, ADR-055): the app places, moves and carries it against the
    /// shown layout (`caret_events`, `Session.resolveCaret`).
    caret: caret_mod.Caret = .{},
    /// Where its jumps left from (M4 task 6a, §17 `jumplist`): kept when the view shows another
    /// document (a link, `:e`, `:b`), copied into a tab split off it (Vim's `:tab split`).
    jumps: Jumps = .{},
    /// Its lowercase marks (`m{a-z}` / `'{a-z}`, M4 task 7): one per letter, with the document
    /// they were set in. Per view, as DESIGN §9's object model says; a mark in another document
    /// is not jumped to (Vim's buffer-local lowercase marks).
    marks: Marks = .{},
};

/// Where a lowercase mark points: the document and a place in it, anchored like a jump.
pub const Mark = struct { doc: docs.DocId, anchor: scroll_anchor.Anchor };

pub const Marks = struct {
    entries: [limits.marks_max]?Mark = @splat(null),

    /// `letter` is 'a'…'z' (the machine only emits those).
    pub fn letterIndex(letter: u8) u5 {
        assert(letter >= 'a' and letter <= 'z');
        return @intCast(letter - 'a');
    }

    pub fn set(marks: *Marks, letter: u8, mark: Mark) void {
        marks.entries[letterIndex(letter)] = mark;
    }

    pub fn get(marks: *const Marks, letter: u8) ?Mark {
        return marks.entries[letterIndex(letter)];
    }

    pub fn count(marks: *const Marks) u32 {
        var used: u32 = 0;
        for (marks.entries) |entry| used += @intFromBool(entry != null);
        return used;
    }

    /// Clears every mark set in `doc` (a deleted buffer's marks must not follow its reused slot).
    pub fn forget(marks: *Marks, doc: docs.DocId) void {
        for (&marks.entries) |*entry| {
            if (entry.*) |mark| {
                if (mark.doc == doc) entry.* = null;
            }
        }
    }
};

/// A jumplist entry: a document and a place in it, as scroll anchoring keeps one (a block and the
/// offset into it), so a live edit, a resize or a zoom since the jump still lands on the same text.
pub const Jump = struct {
    doc: docs.DocId,
    anchor: scroll_anchor.Anchor,

    /// The page's top of `doc`, also where a jump lands without a layout to anchor in.
    pub fn top(doc: docs.DocId) Jump {
        return .{ .doc = doc, .anchor = .{ .key = 0, .laid = 0, .src_start = 0, .offset_64 = 0, .at_top = true } };
    }

    /// Vim's "same line": the same block, at the same offset (the earlier one is dropped).
    pub fn same(a: Jump, b: Jump) bool {
        if (a.doc != b.doc or a.anchor.at_top != b.anchor.at_top) return false;
        return a.anchor.at_top or (a.anchor.key == b.anchor.key and a.anchor.offset_64 == b.anchor.offset_64);
    }
};

pub const Jumps = jumplist_mod.Jumplist(Jump, limits.jumplist_entries_max);

pub const Tabs = tabs_mod.Tabs(View, limits.tabs_per_window_max);

pub const FrameState = struct {
    window: sdl.Window,
    /// The window's size; the document gets `viewSize()`, what the chrome leaves.
    size: sdl.SizePx,
    scale: f32,
    /// The status line takes a row at the window's bottom (M4 task 5a; headless renders and
    /// tests have none).
    status_line: bool = false,
    mode: theme.Mode,
    /// What the desktop last reported (null: unknown). Kept while the mode is pinned, so
    /// `:set bg=system` resolves without asking SDL (this file makes no SDL calls).
    system_scheme: ?theme.Scheme,
    /// The scheme the next frame is drawn in.
    scheme: theme.Scheme,
    /// The next frame would look different from the last presented one.
    dirty: bool = true,
    /// The window closes (its close button, `q` on its last tab; the app decides what that means
    /// for the process, DESIGN §17 `last_window`).
    close: bool = false,
    /// The active tab's view (DESIGN §9 "Object model", M4 tasks 5b–5c): the document it shows and
    /// where. Every command moves this one; the other tabs' views are parked in `tabs`.
    view: View = .{},
    /// The window's tabs (M4 task 5c): the others' views, which one is active, how many.
    tabs: Tabs = .{},
    /// `C-+`/`C--`/`C-0`, `:set zoom=`: a factor on the display scale (`layoutScale`). One per
    /// window, whatever document it shows (the user's choice, ADR-058).
    zoom: f32 = 1,
    /// `:set wrap`: soft-wrap code blocks at the content width (initially the config's value).
    wrap_code: bool = false,
    /// 0 turns smooth scrolling off (DESIGN §17: configurable).
    smooth_scroll_ns: u64 = 120 * std.time.ns_per_ms,
    /// Caret commands in the order typed, as `hint_events` (a key repeat may bring several in
    /// one batch of events); the app resolves them, then empties this.
    caret_events: [caret_events_max]CaretEvent = undefined,
    caret_events_len: u8 = 0,
    /// `{ } [[ ]]` wait for the app, which resolves them against the shown layout (`navigate`).
    navigate_request: ?navigate.Request = null,
    /// Where the jumps run here (`gg`, `G`, `{n}%`) left from, in the order typed: the app turns
    /// each into a `Jump` against the shown layout (`Session.resolveJumps`), then empties this.
    jump_marks: [jump_marks_max]i32 = undefined,
    jump_marks_len: u8 = 0,
    /// `C-o` (−count) and `C-i` (+count) typed since the app last resolved them; they add up.
    jump_steps: i32 = 0,
    /// `m{a-z}` and `'{a-z}` in the order typed (M4 task 7): the app resolves each against the
    /// shown layout (`Session.resolveMarks`), then empties this.
    mark_events: [mark_events_max]MarkEvent = undefined,
    mark_events_len: u8 = 0,
    /// `/ ? n N`: the last pattern and the highlights' state (DESIGN §9, ADR-052).
    search: Search = .{},
    /// A search step waiting for the app, which resolves it against the shown layout (`search`).
    search_request: ?SearchRequest = null,
    /// The vim machine (DESIGN §9): modes, counts, pending prefixes and the `:`/`/` line. One per
    /// window, as Vim keeps one per window.
    vim: vim.machine.Machine = .{},
    /// Hint mode's commands in the order typed (`f` then its keys may arrive in one batch of
    /// events): the app owns the targets and resolves them against the shown layout
    /// (`app/hints.zig`), then empties this. A key past the queue is dropped and reported.
    hint_events: [hint_events_max]HintEvent = undefined,
    hint_events_len: u8 = 0,
    /// `gO` and its keys (M4 task 7): the app builds the heading rows and resolves each against
    /// the shown layout (`app/outline.zig`), then empties this.
    outline_events: [outline_events_max]OutlineEvent = undefined,
    outline_events_len: u8 = 0,
    /// `:ls` and its keys (ADR-097): the app builds the buffer rows and resolves each against the
    /// buffer table (`app/buffers_list.zig`), then empties this.
    listing_events: [listing_events_max]ListingEvent = undefined,
    listing_events_len: u8 = 0,
    /// Key commands run so far: a note in the title (a hint's result) lasts until the next one,
    /// as Vim's messages do.
    keys_run: u32 = 0,
    /// The window title must show the command line again (the app sets it, then clears this).
    status_dirty: bool = false,
    /// The last command that failed to parse (the app logs it, then clears this).
    command_error: ?CommandError = null,
    /// `:e` was entered: the app asks the scheduler to read the file again, then clears this.
    reload_requested: bool = false,
    /// `:set remoteimages=on|off`: the app flips the process's fetcher and re-plans the shown
    /// documents' remote entries, then clears this (`remote images` is process-wide).
    remote_images_request: ?bool = null,
    /// `za` asked to toggle the `<details>` under the caret or the viewport's top (M5 task 4);
    /// the app resolves it against the shown layout (it needs the IR and the document's place).
    details_toggle_requested: bool = false,
    /// `:e {path}`, `:b`, `:bn`, `:bp`, `:ls` (M4 task 5b), the tab commands (5c): the app resolves
    /// it against the document table and the tabs (`Session.runViewCommand`), then clears this. One
    /// channel, so a buffer command typed after `gt` goes to the tab `gt` went to. The argument is
    /// copied (the machine's line is reused).
    view_request: ?ViewRequest = null,
    request_argument: [limits.command_line_bytes_max]u8 = undefined,
    request_argument_len: u32 = 0,
    /// A worker (or, from M3 tasks 2 and 4, the watcher or IPC) has something for the UI: the app
    /// drains its queues, then clears this. Draining may set `dirty`; the wake alone doesn't.
    woken: bool = false,

    pub const BDelete = union(enum) { current, number: u32, name };

    pub const ViewRequest = union(enum) {
        /// `:e {path}`: the argument is the path.
        edit,
        /// `:b {n}`.
        number: u32,
        /// `:b {name}`: the argument is the name.
        name,
        /// `:bd [n|name]`: delete the current buffer or one named by number/name.
        bdelete: BDelete,
        /// `:bn` (+), `:bp` (−): steps in buffer-number order. Two in one batch of events add up.
        step: i32,
        /// `:ls`.
        list,
        /// `:marks`: the view's set marks in the same message rows (M4 task 7).
        list_marks,
        /// `:tabnew [path]`: a tab after the current one, showing the path (the argument) or, with
        /// none, the same document.
        tab_new,
        /// `{n}gt`: tab n (from 1).
        tab_goto: u32,
        /// `gt` (+1), `{n}gT` (−n): steps through the tabs, wrapping. Two in one batch add up.
        tab_step: i32,
        /// `q`, `:q`: close this many tabs, the current one first (two in one batch add up); the
        /// last tab closes the window.
        close: u32,
        /// `:win [path]`: a new OS window showing the path (the argument) or, with none, the same
        /// document where this view stands (§17 `win_no_path`).
        window_new,
        /// `:qa`: the process ends, daemon included (§17 `last_window`).
        quit_all,
    };

    /// The request's argument (`view_request`): a path or a buffer name.
    pub fn requestArgument(state: *const FrameState) []const u8 {
        return state.request_argument[0..state.request_argument_len];
    }

    fn requestView(state: *FrameState, request: ViewRequest, argument: []const u8) void {
        assert(argument.len <= state.request_argument.len); // The command line's own limit.
        if (state.view_request) |pending| {
            // A key repeat (`gt` held, `q q`) adds up instead of dropping a step.
            const folded: ?ViewRequest = switch (pending) {
                .step => |steps| if (request == .step) .{ .step = steps +| request.step } else null,
                .tab_step => |steps| if (request == .tab_step) .{ .tab_step = steps +| request.tab_step } else null,
                .close => |count| if (request == .close) .{ .close = count +| request.close } else null,
                else => null,
            };
            if (folded) |sum| {
                state.view_request = sum;
                return;
            }
            log.warn("two buffer or tab commands in one batch of keys: {t} replaces {t}", .{ request, pending });
        }
        @memcpy(state.request_argument[0..argument.len], argument);
        state.request_argument_len = @intCast(argument.len);
        state.view_request = request;
    }

    /// Vim's last search pattern and direction, and what the highlights show.
    pub const Search = struct {
        /// The last pattern entered with `/` or `?` (`n`, `N` and the highlights use it).
        last: [limits.command_line_bytes_max]u8 = undefined,
        last_len: u32 = 0,
        /// The last `/` or `?`: `n` goes that way, `N` the other.
        direction: vim.machine.Direction = .forward,
        /// The line being typed: its direction, and the scroll it opened at (matches are looked
        /// for from there, and Esc goes back to it).
        typing_direction: vim.machine.Direction = .forward,
        origin_64: i32 = 0,
        /// Highlights are shown: Esc in normal mode hides them until the next search or `n`.
        highlight: bool = false,

        pub fn lastPattern(search: *const Search) []const u8 {
            return search.last[0..search.last_len];
        }
    };

    pub const HintEvent = union(enum) {
        open: vim.machine.HintAction,
        key: u21,
        backspace,
        cancel,
    };
    /// A label is ≤ 3 keys (`vim.hint_labels.label_bytes_max`): `f`, 3 keys and a spare.
    pub const hint_events_max = 8;

    pub const OutlineEvent = union(enum) {
        open,
        key: u21,
        backspace,
        step: i32,
        choose,
        close,
    };
    pub const outline_events_max = 16;

    pub fn outlineEvents(state: *const FrameState) []const OutlineEvent {
        return state.outline_events[0..state.outline_events_len];
    }

    fn pushOutline(state: *FrameState, event: OutlineEvent) void {
        if (state.outline_events_len == outline_events_max) {
            state.command_error = error.OutlineKeysDropped;
            return;
        }
        state.outline_events[state.outline_events_len] = event;
        state.outline_events_len += 1;
    }

    pub const ListingEvent = union(enum) {
        key: u21,
        backspace,
        step: i32,
        choose,
        close,
    };
    pub const listing_events_max = 16;

    pub fn listingEvents(state: *const FrameState) []const ListingEvent {
        return state.listing_events[0..state.listing_events_len];
    }

    fn pushListing(state: *FrameState, event: ListingEvent) void {
        if (state.listing_events_len == listing_events_max) {
            state.command_error = error.ListingKeysDropped;
            return;
        }
        state.listing_events[state.listing_events_len] = event;
        state.listing_events_len += 1;
    }

    pub const CaretEvent = union(enum) {
        enter,
        move: struct { motion: vim.machine.Motion, count: u32 },
        view: vim.machine.CaretView,
        leave,
        /// Visual mode (M4 task 4b): start or switch kind, back to caret mode, `o`, `y`/`Y`.
        visual: vim.machine.VisualKind,
        visual_leave,
        swap_ends,
        yank: Yank,
    };
    /// `y`: the rendered text; `Y`: the Markdown source lines (DESIGN §17).
    pub const Yank = enum { text, source };
    /// A key repeat at 40 Hz brings ≤ 2 keys a frame; 16 leaves room for a stalled frame.
    pub const caret_events_max = 16;
    /// As `caret_events_max`: `gg`/`G` held is ≤ 2 jumps a frame.
    pub const jump_marks_max = 16;
    /// `ma mb` arrives far slower than a frame; 8 holds a burst.
    pub const mark_events_max = 8;

    pub const MarkEvent = union(enum) { set: u8, jump: u8 };

    pub fn markEvents(state: *const FrameState) []const MarkEvent {
        return state.mark_events[0..state.mark_events_len];
    }

    fn pushMark(state: *FrameState, event: MarkEvent) void {
        if (state.mark_events_len == mark_events_max) {
            state.command_error = error.MarkKeysDropped;
            return;
        }
        state.mark_events[state.mark_events_len] = event;
        state.mark_events_len += 1;
    }

    pub fn jumpMarks(state: *const FrameState) []const i32 {
        return state.jump_marks[0..state.jump_marks_len];
    }

    /// A jump is about to leave the view's place: where it would settle (an animation's target).
    fn markJump(state: *FrameState) void {
        if (state.jump_marks_len == jump_marks_max) {
            state.command_error = error.JumpMarksDropped;
            return;
        }
        state.jump_marks[state.jump_marks_len] = state.landing64();
        state.jump_marks_len += 1;
    }

    /// Where the view settles: an animation's target, else where it is.
    pub fn landing64(state: *const FrameState) i32 {
        return if (state.view.smooth.active) state.view.smooth.to_64 else state.view.scroll_64;
    }

    /// The app lands a jump (`C-o`, an anchor in a document just shown): instant, as a browser's.
    pub fn landJump(state: *FrameState, scroll_64: i32) void {
        state.jumpTo(scroll_64);
    }

    pub fn caretEvents(state: *const FrameState) []const CaretEvent {
        return state.caret_events[0..state.caret_events_len];
    }

    fn pushCaret(state: *FrameState, event: CaretEvent) void {
        if (state.caret_events_len == caret_events_max) {
            state.command_error = error.CaretKeysDropped;
            return;
        }
        state.caret_events[state.caret_events_len] = event;
        state.caret_events_len += 1;
    }

    pub fn hintEvents(state: *const FrameState) []const HintEvent {
        return state.hint_events[0..state.hint_events_len];
    }

    fn pushHint(state: *FrameState, event: HintEvent) void {
        if (state.hint_events_len == hint_events_max) {
            state.command_error = error.HintKeysDropped;
            return;
        }
        state.hint_events[state.hint_events_len] = event;
        state.hint_events_len += 1;
    }

    pub const SearchRequest = union(enum) {
        /// The `/` line changed: show the first match of what is typed, from `origin_64`.
        typed,
        /// Enter: the typed pattern is the last one; its first match from `origin_64` is current.
        commit,
        /// Esc on the line: back to `origin_64`, the last pattern's highlights again.
        cancel,
        /// `n` (> 0) / `N` (< 0) with a count, relative to `Search.direction`.
        next: i32,
    };

    /// The pattern the highlights show: the one being typed, else the last one while shown.
    pub fn searchPattern(state: *const FrameState) []const u8 {
        if (state.vim.mode == .search) return state.vim.lineText();
        return if (state.search.highlight) state.search.lastPattern() else "";
    }

    /// Where the app resolved a `search_request`: an instant jump, as Vim's search moves at once.
    /// Caret mode keeps its caret in view: an instant move, as Vim's (an animation lands first).
    pub fn caretTo(state: *FrameState, scroll_64: i32) void {
        state.jumpTo(scroll_64);
        state.dirty = true;
    }

    /// Where the view rests: a running animation landed now (the caret is placed against it).
    pub fn scrollSettled(state: *FrameState) i32 {
        if (state.view.smooth.active) state.scrollTo(state.view.smooth.finish());
        return state.view.scroll_64;
    }

    pub fn searchTo(state: *FrameState, scroll_64: i32) void {
        state.search_request = null;
        state.jumpTo(scroll_64);
        state.dirty = true; // The highlights or the current match changed, even if the view didn't.
    }

    /// `j`/`k` move one body line: GitHub's 16 px text at line-height 1.5.
    pub const scroll_line_css_px = 24;

    /// A frame is drawn only when something changed, and never into an empty (minimised) window.
    /// The status line's and the tab bar's heights at the window's scale (not zoomed: they're
    /// chrome), or 0.
    pub fn chromeHeightPx(state: *const FrameState) u32 {
        if (!state.status_line) return 0;
        return @as(u32, @intCast(layout.status.heightPx(state.scale))) + state.tabBarHeightPx();
    }

    /// The tab bar's height: shown with two or more tabs (DESIGN §7 "Chrome", Vim's
    /// `showtabline=1`), in a window with chrome; else 0.
    pub fn tabBarHeightPx(state: *const FrameState) u32 {
        if (!state.status_line or state.tabs.len < 2) return 0;
        return @intCast(layout.tab_bar.heightPx(state.scale));
    }

    /// The document's area: the window minus the chrome (empty in a window shorter than it). It
    /// starts `tabBarHeightPx()` below the window's top.
    pub fn viewSize(state: *const FrameState) sdl.SizePx {
        return .{ .width_px = state.size.width_px, .height_px = state.size.height_px -| state.chromeHeightPx() };
    }

    pub fn wantsFrame(state: FrameState) bool {
        return (state.dirty or state.animating()) and !state.close and !state.size.isEmpty();
    }

    /// A smooth scroll is moving (the page's or an h-scroll's `0`/`$`): the loop draws the next
    /// frame one refresh from now instead of blocking for an event.
    pub fn animating(state: FrameState) bool {
        return state.view.smooth.active or state.view.hscroll.smooth.active;
    }

    /// The scale the document is laid out and drawn at: the display's, zoomed, within what the
    /// layout takes (`limits.display_scale_*`).
    pub fn layoutScale(state: *const FrameState) f32 {
        assert(state.zoom >= limits.zoom_min and state.zoom <= limits.zoom_max);
        return std.math.clamp(state.scale * state.zoom, limits.display_scale_min, limits.display_scale_max);
    }

    /// Advances the smooth scrolls to `now_ns` (the frame loop calls it before drawing).
    pub fn tick(state: *FrameState, now_ns: u64) void {
        if (state.view.hscroll.tick(now_ns, state.smooth_scroll_ns)) state.dirty = true;
        if (!state.view.smooth.active) return;
        const at_64 = state.view.smooth.position(now_ns, state.smooth_scroll_ns);
        state.view.scroll_64 = std.math.clamp(at_64, 0, state.view.scroll_max_64);
        state.dirty = true;
    }

    /// The app moved `scroll_64` itself (scroll anchoring across an edit, nvim's cursor): an
    /// animation in flight moves with it, so it doesn't pull the view back.
    pub fn scrollShifted(state: *FrameState, delta_64: i32) void {
        if (delta_64 == 0 or !state.view.smooth.active) return;
        state.view.smooth.from_64 +|= delta_64;
        state.view.smooth.to_64 = std.math.clamp(state.view.smooth.to_64 +| delta_64, 0, state.view.scroll_max_64);
    }

    /// Where the app resolved a `navigate_request`: an instant jump, as `{ }` aren't page keys.
    pub fn navigateTo(state: *FrameState, scroll_64: i32) void {
        state.navigate_request = null;
        state.jumpTo(scroll_64);
    }

    /// Folds one event into the state. Sets `dirty` only when the next frame would look different,
    /// so a repeated size, scale or theme (whether or not SDL already filters them) costs nothing.
    /// Events for other windows are ignored (the app routes each event to its window already).
    pub fn apply(state: *FrameState, event: sdl.Event) void {
        switch (event) {
            // The process ends: every window closes (the app's loop sees `.quit` first).
            .quit => state.close = true,
            .window_close_requested => |window| {
                if (window.id == state.window.id) state.close = true;
            },
            // The app's window table keeps the focus order (`windows.Table.noteFocus`).
            .window_focus_gained => {},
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
        state.view.scroll_max_64 = @max(scroll_max_px, 0) * 64;
        if (state.view.smooth.active) state.view.smooth.to_64 = @min(state.view.smooth.to_64, state.view.scroll_max_64);
        state.view.scroll_64 = std.math.clamp(state.view.scroll_64, 0, state.view.scroll_max_64);
        assert(state.view.scroll_64 >= 0 and state.view.scroll_64 <= state.view.scroll_max_64);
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

    fn applyKey(state: *FrameState, key_press: sdl.KeyPress) void {
        // A mapped key can expand into several keys (ADR-089), each producing at most one
        // command: feed the key, run its command, then pump generated keys until none remain.
        var command = state.vim.feed(keyOf(key_press));
        while (true) {
            if (command) |c| {
                state.keys_run +%= 1;
                state.run(c);
            }
            if (!state.vim.pumping()) break;
            command = state.vim.pump();
        }
    }

    /// Executes one machine command. The viewport, theme and command-line commands run here;
    /// the rest get their executors in later M4 tasks (ROADMAP), and until then a mode with
    /// nothing on screen to show for it (caret, hint) is left at once.
    fn run(state: *FrameState, command: vim.machine.Command) void {
        const line_64 = state.lineHeight64();
        // No window is taller than the largest render; `@min` narrows to u15 here, so widen first.
        const height_64 = @as(i32, @min(state.viewSize().height_px, limits.render_png_height_px_max)) * 64;
        const page_64 = @max(height_64 - 2 * line_64, line_64); // Vim: a screen minus two lines.
        switch (command) {
            .scroll_lines => |lines| state.scrollBy(lines *| line_64),
            .scroll_half_pages => |halves| state.smoothBy(halves *| @divTrunc(height_64, 2)),
            .scroll_pages => |pages| state.smoothBy(pages *| page_64),
            .top => {
                state.markJump();
                state.smoothTo(0);
            },
            .bottom => {
                state.markJump();
                state.smoothTo(state.view.scroll_max_64);
            },
            .jump_back => |count| state.jump_steps -|= @intCast(@min(count, limits.vim_count_max)),
            .jump_forward => |count| state.jump_steps +|= @intCast(@min(count, limits.vim_count_max)),
            .blocks => |count| state.navigate_request = .{ .stops = .blocks, .count = count },
            .headings => |count| state.navigate_request = .{ .stops = .headings, .count = count },
            .reload => state.reload_requested = true,
            .zoom_in => state.setZoom(zoom_mod.step(state.zoom, .in)),
            .zoom_out => state.setZoom(zoom_mod.step(state.zoom, .out)),
            .zoom_reset => state.setZoom(1),
            .clear_highlights => if (state.search.highlight) {
                state.search.highlight = false;
                state.dirty = true;
                state.status_dirty = true;
            },
            .search_open => |direction| {
                state.search.typing_direction = direction;
                // An animation lands on its target first: Esc comes back to where the view settles.
                if (state.view.smooth.active) state.scrollTo(state.view.smooth.finish());
                state.search.origin_64 = state.view.scroll_64;
                state.status_dirty = true;
            },
            .search_update => {
                state.search_request = .typed;
                state.status_dirty = true;
            },
            .search_commit => state.commitSearch(),
            .search_cancel => {
                state.jumpTo(state.search.origin_64);
                state.search_request = .cancel;
                state.dirty = true;
                state.status_dirty = true;
            },
            .search_next => |steps| {
                state.status_dirty = true;
                if (state.search.last_len == 0) {
                    state.command_error = error.NoPreviousPattern;
                    return;
                }
                state.search.highlight = true;
                state.search_request = .{ .next = steps };
            },
            .percent => |percent| {
                state.markJump();
                state.jumpTo(@intCast(@divTrunc(@as(i64, state.view.scroll_max_64) * percent, 100)));
            },
            .theme_cycle => state.setMode(nextMode(state.mode)),
            .mark_set => |letter| state.pushMark(.{ .set = letter }),
            .mark_jump => |letter| state.pushMark(.{ .jump = letter }),
            .outline => state.pushOutline(.open),
            .outline_key => |char| state.pushOutline(.{ .key = char }),
            .outline_backspace => state.pushOutline(.backspace),
            .outline_step => |steps| state.pushOutline(.{ .step = steps }),
            .outline_choose => state.pushOutline(.choose),
            .outline_close => state.pushOutline(.close),
            .listing_key => |char| state.pushListing(.{ .key = char }),
            .listing_backspace => state.pushListing(.backspace),
            .listing_step => |steps| state.pushListing(.{ .step = steps }),
            .listing_choose => state.pushListing(.choose),
            .listing_close => state.pushListing(.close),
            .details_toggle => {
                state.details_toggle_requested = true;
                state.dirty = true;
            },
            .command_line_open, .command_line_update, .command_line_cancel => state.status_dirty = true,
            .line_full => state.command_error = error.CommandLineFull,
            .ex_error => |err| {
                state.status_dirty = true;
                state.command_error = err;
            },
            .ex => |ex| {
                state.status_dirty = true;
                switch (ex) {
                    .none => {},
                    .set => |option| switch (option) {
                        .bg => |mode| state.setMode(mode),
                        .zoom => |zoom| state.setZoom(zoom),
                        .remote_images => |on| state.remote_images_request = on,
                        .wrap => |maybe| {
                            const on = maybe orelse !state.wrap_code;
                            if (state.wrap_code != on) {
                                state.wrap_code = on;
                                state.dirty = true;
                            }
                        },
                    },
                    .reload => state.reload_requested = true,
                    .edit => |path| state.requestView(.edit, path),
                    .buffer => |which| switch (which) {
                        .number => |number| state.requestView(.{ .number = number }, ""),
                        .name => |name| state.requestView(.name, name),
                    },
                    .bdelete => |maybe| if (maybe) |which| switch (which) {
                        .number => |number| state.requestView(.{ .bdelete = .{ .number = number } }, ""),
                        .name => |name| state.requestView(.{ .bdelete = .name }, name),
                    } else state.requestView(.{ .bdelete = .current }, ""),
                    .buffer_next => state.requestView(.{ .step = 1 }, ""),
                    .buffer_previous => state.requestView(.{ .step = -1 }, ""),
                    .list_buffers => state.requestView(.list, ""),
                    .list_marks => state.requestView(.list_marks, ""),
                    .tab_new => |path| state.requestView(.tab_new, path orelse ""),
                    .quit => state.requestView(.{ .close = 1 }, ""),
                    .window_new => |path| state.requestView(.window_new, path orelse ""),
                    .quit_all => state.requestView(.quit_all, ""),
                }
            },
            .tab_next => state.requestView(.{ .tab_step = 1 }, ""),
            .tab_previous => |count| state.requestView(.{ .tab_step = -@as(i32, @intCast(@min(count, std.math.maxInt(i32)))) }, ""),
            .tab_goto => |n| state.requestView(.{ .tab_goto = n }, ""),
            .close_view => state.requestView(.{ .close = 1 }, ""),
            .hint_open => |action| state.pushHint(.{ .open = action }),
            .hint_key => |char| state.pushHint(.{ .key = char }),
            .hint_backspace => state.pushHint(.backspace),
            .hint_cancel => state.pushHint(.cancel),
            .caret_enter => state.pushCaret(.enter),
            .caret_move => |move| state.pushCaret(.{ .move = .{ .motion = move.motion, .count = move.count } }),
            .caret_view => |where| state.pushCaret(.{ .view = where }),
            .caret_leave => state.pushCaret(.leave),
            .visual_enter => |kind| state.pushCaret(.{ .visual = kind }),
            .visual_leave => state.pushCaret(.visual_leave),
            .visual_swap_ends => state.pushCaret(.swap_ends),
            .yank_text => state.pushCaret(.{ .yank = .text }),
            .yank_source => state.pushCaret(.{ .yank = .source }),
            .hscroll => |direction| {
                const step_64 = 64 * @as(i32, @intFromFloat(@round(hscroll_mod.step_css_px * state.layoutScale())));
                if (state.view.hscroll.stepBy(direction *| step_64)) state.dirty = true;
            },
            .hscroll_start, .hscroll_end => {
                const end: @TypeOf(state.view.hscroll).End = if (command == .hscroll_start) .start else .end;
                if (state.view.hscroll.glideTo(end, state.smooth_scroll_ns)) state.dirty = true;
            },
            .hscroll_leave => {
                state.view.hscroll.leave();
                state.dirty = true; // Its thumb goes if it is back at its start.
                state.status_dirty = true;
            },
            .pan => |direction| {
                const step_64 = 64 * @as(i32, @intFromFloat(@round(pan_mod.step_css_px * state.layoutScale())));
                if (state.view.pan.panBy(direction.dx, direction.dy, step_64)) state.dirty = true;
            },
            .pan_zoom => |direction| {
                const which: zoom_mod.Direction = if (direction > 0) .in else .out;
                if (state.view.pan.zoomBy(which)) {
                    state.dirty = true;
                    state.status_dirty = true;
                }
            },
            .pan_reset => {
                if (state.view.pan.reset()) {
                    state.dirty = true;
                    state.status_dirty = true;
                }
            },
            .pan_leave => {
                state.view.pan.leave();
                state.dirty = true;
                state.status_dirty = true;
            },
            else => {}, // M4 tasks 2–7.
        }
    }

    /// Enter on the `/` line: the typed pattern becomes the last one (an empty line repeats the
    /// last, as Vim's `/<CR>`), in the line's direction.
    fn commitSearch(state: *FrameState) void {
        state.status_dirty = true;
        const typed = state.vim.lineText();
        if (typed.len == 0) {
            if (state.search.last_len == 0) {
                state.command_error = error.NoPreviousPattern;
                return;
            }
        } else {
            assert(typed.len <= state.search.last.len);
            @memcpy(state.search.last[0..typed.len], typed);
            state.search.last_len = @intCast(typed.len);
        }
        state.search.direction = state.search.typing_direction;
        state.search.highlight = true;
        state.search_request = .commit;
    }

    /// `j`/`k` move one body line, in physical 1/64 px.
    fn lineHeight64(state: *const FrameState) i32 {
        return 64 * @as(i32, @intFromFloat(@round(scroll_line_css_px * state.layoutScale())));
    }

    /// An instant move by `delta_64`, after any animation lands (no distance is lost).
    fn scrollBy(state: *FrameState, delta_64: i32) void {
        const from_64 = if (state.view.smooth.active) state.view.smooth.finish() else state.view.scroll_64;
        state.scrollTo(from_64 +| delta_64);
    }

    /// An instant move to `scroll_64`, cancelling any animation.
    fn jumpTo(state: *FrameState, scroll_64: i32) void {
        if (state.view.smooth.active) _ = state.view.smooth.finish();
        state.scrollTo(scroll_64);
    }

    /// A page key: animated from where the view is, towards the previous target plus `delta_64`.
    fn smoothBy(state: *FrameState, delta_64: i32) void {
        const base_64 = if (state.view.smooth.active) state.view.smooth.to_64 else state.view.scroll_64;
        state.smoothTo(base_64 +| delta_64);
    }

    fn smoothTo(state: *FrameState, scroll_64: i32) void {
        const target_64 = std.math.clamp(scroll_64, 0, state.view.scroll_max_64);
        if (state.smooth_scroll_ns == 0) {
            if (state.view.smooth.active) _ = state.view.smooth.finish();
            return state.scrollTo(target_64);
        }
        state.view.smooth.retarget(state.view.scroll_64, target_64);
    }

    /// Zooms around the viewport's top: the scroll keeps its fraction of the document (the next
    /// layout's `setScrollMax` clamps it). A frame only when the zoom changes.
    pub fn setZoom(state: *FrameState, zoom: f32) void {
        assert(zoom >= limits.zoom_min and zoom <= limits.zoom_max);
        if (zoom == state.zoom) return;
        const ratio = zoom / state.zoom;
        if (state.view.smooth.active) _ = state.view.smooth.finish();
        state.view.scroll_64 = @intFromFloat(@round(@as(f32, @floatFromInt(state.view.scroll_64)) * ratio));
        state.zoom = zoom;
        state.dirty = true;
    }

    /// Clamps to [0, scroll_max_64]; a frame only when the scroll actually moved.
    fn scrollTo(state: *FrameState, scroll_64: i32) void {
        assert(!state.view.smooth.active);
        const clamped = std.math.clamp(scroll_64, 0, state.view.scroll_max_64);
        if (clamped == state.view.scroll_64) return;
        state.view.scroll_64 = clamped;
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

pub const CommandError = vim.cmdline.ParseError || error{
    /// A key didn't fit in `limits.command_line_bytes_max` and was dropped.
    CommandLineFull,
    /// A command the parser knows whose executor arrives in a later M4 task.
    NotYetImplemented,
    /// More caret keys arrived between two frames than `caret_events_max`: the rest were dropped.
    CaretKeysDropped,
    /// `n`, `N` or an empty `/` line before any search (Vim's E35).
    NoPreviousPattern,
    /// More hint keys arrived in one batch than `FrameState.hint_events_max`.
    HintKeysDropped,
    /// More jumps arrived in one batch than `FrameState.jump_marks_max`: the rest left no mark.
    JumpMarksDropped,
    /// More `m`/`'` keys arrived in one batch than `FrameState.mark_events_max`.
    MarkKeysDropped,
    /// More `gO` keys arrived in one batch than `FrameState.outline_events_max`.
    OutlineKeysDropped,
    /// More `:ls` keys arrived in one batch than `FrameState.listing_events_max`.
    ListingKeysDropped,
    /// `za` with no `<details>` under the caret or the viewport's top.
    NoDetails,
    /// `za` past `limits.details_max` in one document (the extras have no toggle state).
    DetailsLimit,
};

/// An SDL key press as the vim machine sees it: the typed character (layout-correct), the keys
/// it matches by name, and Ctrl. A key typed with Super (the compositor's modifier) or one that
/// types nothing (Shift alone, F-keys, arrows) becomes a bare key, which the machine ignores.
pub fn keyOf(key_press: sdl.KeyPress) vim.machine.Key {
    if (key_press.super) return .{};
    const named: vim.machine.Key.Named = switch (key_press.keycode) {
        sdl.keycode.escape => .escape,
        sdl.keycode.enter, sdl.keycode.keypad_enter => .enter,
        sdl.keycode.backspace => .backspace,
        sdl.keycode.tab => .tab,
        else => .none,
    };
    if (named != .none) return .{ .named = named, .ctrl = key_press.ctrl };
    // SDL marks keys without a character with bit 30 (SDLK_SCANCODE_MASK): past any codepoint.
    const typed = key_press.char >= ' ' and key_press.char != 0x7f and key_press.char <= 0x10ffff and
        !(key_press.char >= 0xd800 and key_press.char <= 0xdfff);
    if (!typed) return .{};
    return .{ .char = @intCast(key_press.char), .ctrl = key_press.ctrl };
}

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

test "quit closes the window" {
    var state = stateTest();
    state.apply(.quit);
    try testing.expect(state.close);
}

test "its close button closes the window" {
    var state = stateTest();
    state.apply(.{ .window_close_requested = window_test });
    try testing.expect(state.close);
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
    try testing.expect(!state.close);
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
    try testing.expectEqualStrings("set bg=dark", state.vim.lineText());
    try testing.expectEqual(@as(i32, 0 * 64), state.view.scroll_64); // `k`, `g` were text, not motions.
    try testing.expect(state.status_dirty);
    try testing.expectEqual(theme.Scheme.light, state.scheme); // Nothing runs before Enter.
    press(&state, sdl.keycode.enter, false);
    try testing.expect(state.vim.linePrompt() == null);
    try testing.expectEqual(theme.Mode.dark, state.mode);
    try testing.expectEqual(theme.Scheme.dark, state.scheme);
    try testing.expect(state.wantsFrame());
    typeLine(&state, ":set bg=system");
    press(&state, sdl.keycode.keypad_enter, false);
    try testing.expectEqual(theme.Scheme.light, state.scheme);
}

test ":set remoteimages=off Enter asks the app to flip the fetcher; on asks again" {
    var state = stateTest();
    typeLine(&state, ":set remoteimages=off");
    press(&state, sdl.keycode.enter, false);
    try testing.expectEqual(@as(?bool, false), state.remote_images_request);
    state.remote_images_request = null;
    typeLine(&state, ":set remoteimages=on");
    press(&state, sdl.keycode.enter, false);
    try testing.expectEqual(@as(?bool, true), state.remote_images_request);
    try testing.expect(state.command_error == null);
}

test ":e Enter asks for a reload and draws nothing yet; a wake is noted and draws nothing either" {
    var state = stateTest();
    state.dirty = false;
    typeLine(&state, ":e");
    press(&state, sdl.keycode.enter, false);
    try testing.expect(state.reload_requested);
    try testing.expect(!state.wantsFrame()); // The new IR, when it arrives, is what redraws.
    state.apply(.wake);
    try testing.expect(state.woken);
    try testing.expect(!state.wantsFrame());
}

test "Esc cancels the command line; Backspace edits it and closes it when empty" {
    var state = stateTest();
    typeLine(&state, ":set bg=dark");
    press(&state, sdl.keycode.escape, false);
    try testing.expect(state.vim.linePrompt() == null);
    try testing.expectEqual(theme.Scheme.light, state.scheme);
    typeLine(&state, ":set bg=darkk");
    press(&state, sdl.keycode.backspace, false);
    try testing.expectEqualStrings("set bg=dark", state.vim.lineText());
    for (0.."set bg=dark".len) |_| press(&state, sdl.keycode.backspace, false);
    try testing.expectEqualStrings("", state.vim.lineText());
    press(&state, sdl.keycode.backspace, false);
    try testing.expect(state.vim.linePrompt() == null);
    press(&state, 'j', false); // A motion again.
    try testing.expectEqual(@as(i32, 0 * 64), state.view.scroll_64); // scroll_max is 0 here; no crash, no frame.
}

test "a bad command or a full line is reported, never applied" {
    var state = stateTest();
    typeLine(&state, ":set bg=sepia");
    press(&state, sdl.keycode.enter, false);
    try testing.expectEqual(@as(?CommandError, error.InvalidValue), state.command_error);
    try testing.expectEqual(theme.Mode.system, state.mode);
    try testing.expect(!state.wantsFrame());
    state.command_error = null;
    typeChar(&state, ':');
    for (0..limits.command_line_bytes_max + 5) |_| typeChar(&state, 'x');
    try testing.expectEqual(@as(?CommandError, error.CommandLineFull), state.command_error);
    try testing.expectEqual(limits.command_line_bytes_max, state.vim.lineText().len);
}

test "`:` opens the command line by the character typed, not the key: Shift+; on US, Shift+. on Italian" {
    var state = stateTest();
    state.apply(.{ .key_press = .{ .window = window_test, .keycode = ';', .char = ':', .shift = true, .repeat = false } });
    try testing.expect(state.vim.linePrompt() != null);
    state.vim.enter(.normal);
    state.apply(.{ .key_press = .{ .window = window_test, .keycode = '.', .char = ':', .shift = true, .repeat = false } });
    try testing.expect(state.vim.linePrompt() != null);
    state.vim.enter(.normal);
    state.apply(.{ .key_press = .{ .window = window_test, .keycode = ';', .char = ';', .shift = false, .repeat = false } });
    try testing.expect(state.vim.linePrompt() == null);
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
    try testing.expectEqual(@as(i32, 0 * 64), state.view.scroll_64);
    try testing.expect(state.vim.pending == .none);
    press(&state, 't', false); // A bare `t` is not the toggle.
    try testing.expectEqual(theme.Mode.system, state.mode);
}

test "a modifier key alone leaves the command line and the title alone" {
    var state = stateTest();
    typeChar(&state, ':');
    state.status_dirty = false;
    state.apply(.{ .key_press = .{ .window = window_test, .keycode = 0x4000_00e1, .char = 0x4000_00e1, .shift = true, .repeat = false } }); // SDLK_LSHIFT
    try testing.expect(!state.status_dirty);
    try testing.expect(state.vim.linePrompt() != null);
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
    state.smooth_scroll_ns = 0; // The positions alone (smooth scrolling has its own tests).
    state.setScrollMax(100);
    press(&state, 'j', false);
    try testing.expectEqual(@as(i32, 30 * 64), state.view.scroll_64); // 24 css px at 1.25×
    try testing.expect(state.wantsFrame());
    press(&state, 'g', true); // G: SDL sends 'g' + shift (key codes are unshifted)
    try testing.expectEqual(@as(i32, 100 * 64), state.view.scroll_64);
    state.dirty = false;
    press(&state, 'j', false); // Already at the bottom.
    try testing.expect(!state.wantsFrame());
    press(&state, 'k', false);
    try testing.expectEqual(@as(i32, 70 * 64), state.view.scroll_64);
    press(&state, 'g', false);
    try testing.expectEqual(@as(i32, 70 * 64), state.view.scroll_64); // Waits for the second g.
    press(&state, 'g', false);
    try testing.expectEqual(@as(i32, 0 * 64), state.view.scroll_64);
    press(&state, 'g', true); // Shift+g as SDL may report it.
    try testing.expectEqual(@as(i32, 100 * 64), state.view.scroll_64);
}

test "gg, G and {n}% leave a jump mark where the view settles; C-o and C-i add up" {
    var state = stateTest();
    state.setScrollMax(1000);
    press(&state, 'j', false);
    const after_j = state.view.scroll_64;
    press(&state, 'g', true); // G: animated, so the mark is where it was going.
    press(&state, 'g', false);
    press(&state, 'g', false); // gg mid-animation: from G's target.
    try testing.expectEqualSlices(i32, &.{ after_j, 1000 * 64 }, state.jumpMarks());
    press(&state, '5', false);
    press(&state, '%', true);
    try testing.expectEqual(@as(usize, 3), state.jumpMarks().len);
    try testing.expectEqual(@as(i32, 0), state.jumpMarks()[2]); // gg landed it at once (`%` finishes it).
    pressCtrl(&state, 'o');
    pressCtrl(&state, 'o');
    pressCtrl(&state, 'i');
    try testing.expectEqual(@as(i32, -1), state.jump_steps);
    press(&state, 'j', false); // Not a jump.
    try testing.expectEqual(@as(usize, 3), state.jumpMarks().len);
}

test "another key between the two g's cancels gg" {
    var state = stateTest();
    state.setScrollMax(100);
    state.view.scroll_64 = 50 * 64;
    press(&state, 'g', false);
    press(&state, 'x', false);
    press(&state, 'g', false);
    try testing.expectEqual(@as(i32, 50 * 64), state.view.scroll_64);
    try testing.expect(state.vim.pending == .g);
}

test "a shorter document pulls the scroll back; a document shorter than the window can't scroll" {
    var state = stateTest();
    state.setScrollMax(500);
    state.view.scroll_64 = 400 * 64;
    state.setScrollMax(300);
    try testing.expectEqual(@as(i32, 300 * 64), state.view.scroll_64);
    state.setScrollMax(-20);
    try testing.expectEqual(@as(i32, 0 * 64), state.view.scroll_64);
    press(&state, 'j', false);
    try testing.expectEqual(@as(i32, 0 * 64), state.view.scroll_64);
}

test "keyOf: the typed character, named keys, Ctrl; Super and keys that type nothing are bare" {
    const base: sdl.KeyPress = .{ .window = window_test, .keycode = 'g', .char = 'G', .shift = true, .repeat = false };
    try testing.expectEqual(vim.machine.Key{ .char = 'G' }, keyOf(base));
    var ctrl = base;
    ctrl.keycode = 'd';
    ctrl.char = 'd';
    ctrl.ctrl = true;
    try testing.expectEqual(vim.machine.Key{ .char = 'd', .ctrl = true }, keyOf(ctrl));
    var super = base;
    super.super = true;
    try testing.expectEqual(vim.machine.Key{}, keyOf(super)); // Hyprland's bindings never reach vim.
    var shift_alone = base;
    shift_alone.keycode = 0x4000_00e1; // SDLK_LSHIFT
    shift_alone.char = 0x4000_00e1;
    try testing.expectEqual(vim.machine.Key{}, keyOf(shift_alone));
    var escape = base;
    escape.keycode = sdl.keycode.escape;
    escape.char = sdl.keycode.escape;
    try testing.expectEqual(vim.machine.Key{ .named = .escape }, keyOf(escape));
    var keypad_enter = base;
    keypad_enter.keycode = sdl.keycode.keypad_enter;
    try testing.expectEqual(vim.machine.Key{ .named = .enter }, keyOf(keypad_enter));
}

test "a mapped key runs every command its expansion produces" {
    var map: vim.keymap.Keymap = .{};
    var lhs_buffer: [limits.keymap_lhs_keys_max]vim.machine.Key = undefined;
    var rhs_buffer: [limits.keymap_rhs_keys_max]vim.machine.Key = undefined;
    const lhs = try vim.keymap.parseKeys("Q", &lhs_buffer);
    const rhs = try vim.keymap.parseKeys(":set bg=dark<CR>", &rhs_buffer);
    try map.add(lhs, rhs);
    var state = stateTest();
    try testing.expectEqual(theme.Mode.system, state.mode);
    state.vim.keymap = &map;
    // One physical key expands to `:` (open line), the characters, and CR (`:set bg=dark`).
    state.apply(.{ .key_press = .{ .window = window_test, .keycode = 'q', .char = 'Q', .shift = true, .repeat = false } });
    try testing.expectEqual(theme.Mode.dark, state.mode);
    try testing.expectEqual(theme.Scheme.dark, state.scheme);
    try testing.expect(!state.vim.pumping());
    try testing.expectEqual(vim.machine.Mode.normal, state.vim.mode);
}

fn pressCtrl(state: *FrameState, char: u8) void {
    state.apply(.{ .key_press = .{ .window = window_test, .keycode = char, .char = char, .shift = false, .ctrl = true, .repeat = false } });
}

test "C-d C-u half pages, C-f C-b pages (a screen minus two lines), {n}% percent" {
    var state = stateTest(); // 1100 px tall at 1×: half = 550 px, page = 1100 − 2 × 24 = 1052 px.
    state.smooth_scroll_ns = 0; // Instant: the distances alone.
    state.setScrollMax(5000);
    pressCtrl(&state, 'd');
    try testing.expectEqual(@as(i32, 550 * 64), state.view.scroll_64);
    pressCtrl(&state, 'f');
    try testing.expectEqual(@as(i32, (550 + 1052) * 64), state.view.scroll_64);
    pressCtrl(&state, 'b');
    pressCtrl(&state, 'u');
    try testing.expectEqual(@as(i32, 0), state.view.scroll_64);
    for ("50%") |char| typeChar(&state, char);
    try testing.expectEqual(@as(i32, 2500 * 64), state.view.scroll_64);
    for ("3j") |char| typeChar(&state, char);
    try testing.expectEqual(@as(i32, (2500 + 3 * 24) * 64), state.view.scroll_64);
}

test "smooth: page keys animate over 120 ms, targets add up, j lands the animation first" {
    var state = stateTest();
    state.setScrollMax(5000);
    state.dirty = false;
    pressCtrl(&state, 'd');
    try testing.expectEqual(@as(i32, 0), state.view.scroll_64); // Nothing moves until the frame loop ticks.
    try testing.expect(state.wantsFrame());
    state.tick(1_000_000_000);
    state.tick(1_000_000_000 + 60 * std.time.ns_per_ms);
    const mid = state.view.scroll_64;
    try testing.expect(mid > 0 and mid < 550 * 64);
    pressCtrl(&state, 'd'); // Retarget: 2 × 550 from the start, starting where the view is.
    state.tick(2_000_000_000);
    try testing.expectEqual(mid, state.view.scroll_64);
    state.tick(2_000_000_000 + 120 * std.time.ns_per_ms);
    try testing.expectEqual(@as(i32, 1100 * 64), state.view.scroll_64);
    try testing.expect(!state.view.smooth.active);
    pressCtrl(&state, 'd');
    typeChar(&state, 'j'); // Lands on 1650 px, then one line.
    try testing.expectEqual(@as(i32, (1650 + 24) * 64), state.view.scroll_64);
    try testing.expect(!state.view.smooth.active);
    typeChar(&state, 'G');
    state.setScrollMax(3000); // A shorter document mid-animation: the target follows.
    state.tick(3_000_000_000);
    state.tick(3_000_000_000 + 200 * std.time.ns_per_ms);
    try testing.expectEqual(@as(i32, 3000 * 64), state.view.scroll_64);
}

test "smooth: a scroll the app makes mid-animation (anchoring) moves the animation with it" {
    var state = stateTest();
    state.setScrollMax(5000);
    typeChar(&state, 'G');
    state.tick(0);
    state.view.scroll_64 += 100 * 64;
    state.scrollShifted(100 * 64);
    try testing.expectEqual(@as(i32, 100 * 64), state.view.smooth.from_64);
    try testing.expectEqual(@as(i32, 5000 * 64), state.view.smooth.to_64); // Clamped.
}

test "zoom: Chrome's levels, the ends hold, C-0 resets; the layout scale and line height follow" {
    var state = stateTest();
    state.scale = 1.25;
    state.setScrollMax(10_000);
    state.view.scroll_64 = 1000 * 64;
    pressCtrl(&state, '+');
    try testing.expectEqual(@as(f32, 1.1), state.zoom);
    try testing.expectEqual(@as(i32, 1100 * 64), state.view.scroll_64); // Keeps its place in the document.
    try testing.expectApproxEqAbs(@as(f32, 1.375), state.layoutScale(), 1e-6);
    for (0..20) |_| pressCtrl(&state, '+');
    try testing.expectEqual(@as(f32, 3), state.zoom);
    try testing.expectEqual(@as(f32, 3.75), state.layoutScale());
    state.scale = 2;
    try testing.expectEqual(limits.display_scale_max, state.layoutScale()); // 6× clamps to what layout takes.
    state.scale = 1.25;
    pressCtrl(&state, '0');
    try testing.expectEqual(@as(f32, 1), state.zoom);
    for (0..20) |_| pressCtrl(&state, '-');
    try testing.expectEqual(@as(f32, 0.5), state.zoom);
    try testing.expectEqual(@as(f32, 1.1), zoom_mod.step(1.05, .in));
    try testing.expectEqual(@as(f32, 1.25), zoom_mod.step(1.3, .out));
    typeLine(&state, ":set zoom=1.75");
    press(&state, sdl.keycode.enter, false);
    try testing.expectEqual(@as(f32, 1.75), state.zoom);
}

test "{ } [[ ]] become a request the app resolves on the shown layout" {
    var state = stateTest();
    for ("2}") |char| typeChar(&state, char);
    try testing.expectEqual(@as(?navigate.Request, .{ .stops = .blocks, .count = 2 }), state.navigate_request);
    state.setScrollMax(100);
    state.navigateTo(40 * 64);
    try testing.expectEqual(@as(?navigate.Request, null), state.navigate_request);
    try testing.expectEqual(@as(i32, 40 * 64), state.view.scroll_64);
    for ("[[") |char| typeChar(&state, char);
    try testing.expectEqual(@as(?navigate.Request, .{ .stops = .headings, .count = -1 }), state.navigate_request);
}

test "caret keys queue for the app in order; a full queue drops and reports" {
    var state = stateTest();
    state.setScrollMax(1000);
    for ("v3jzz") |char| typeChar(&state, char);
    press(&state, sdl.keycode.escape, false);
    const expected = [_]FrameState.CaretEvent{ .enter, .{ .move = .{ .motion = .down, .count = 3 } }, .{ .view = .center }, .leave };
    try testing.expectEqualSlices(FrameState.CaretEvent, &expected, state.caretEvents());
    try testing.expectEqual(vim.machine.Mode.normal, state.vim.mode);
    try testing.expectEqual(@as(i32, 0), state.view.scroll_64); // `j` moved the caret, not the view.
    state.caret_events_len = 0;
    typeChar(&state, 'v');
    for (0..FrameState.caret_events_max) |_| typeChar(&state, 'l');
    try testing.expectEqual(@as(?CommandError, error.CaretKeysDropped), state.command_error);
    // Visual mode's keys queue in order too; `y` leaves it for caret mode.
    state.command_error = null;
    state.caret_events_len = 0;
    for ("vVoy") |char| typeChar(&state, char);
    const visual = [_]FrameState.CaretEvent{ .{ .visual = .char }, .{ .visual = .line }, .swap_ends, .{ .yank = .text } };
    try testing.expectEqualSlices(FrameState.CaretEvent, &visual, state.caretEvents());
    try testing.expectEqual(vim.machine.Mode.caret, state.vim.mode);
    try testing.expectEqual(@as(?CommandError, null), state.command_error);
}

test "hint mode queues its commands in order for the app; a full queue drops and reports" {
    var state = stateTest();
    typeChar(&state, 'f');
    typeChar(&state, 'j');
    typeChar(&state, 'k');
    press(&state, sdl.keycode.backspace, false);
    press(&state, sdl.keycode.escape, false);
    const expected = [_]FrameState.HintEvent{ .{ .open = .activate }, .{ .key = 'j' }, .{ .key = 'k' }, .backspace, .cancel };
    try testing.expectEqualSlices(FrameState.HintEvent, &expected, state.hintEvents());
    try testing.expectEqual(vim.machine.Mode.normal, state.vim.mode);
    try testing.expectEqual(@as(u32, 5), state.keys_run);
    typeChar(&state, 'f');
    for (0..4) |_| typeChar(&state, 'a');
    try testing.expectEqual(@as(?CommandError, error.HintKeysDropped), state.command_error);
    try testing.expectEqual(@as(u8, FrameState.hint_events_max), state.hint_events_len);
}

test "Marks.forget clears only the deleted document's marks" {
    var marks: Marks = .{};
    const anchor: scroll_anchor.Anchor = .{ .key = 1, .laid = 0, .src_start = 0, .offset_64 = 0, .at_top = true };
    marks.set('a', .{ .doc = 1, .anchor = anchor });
    marks.set('b', .{ .doc = 2, .anchor = anchor });
    marks.forget(1);
    try testing.expectEqual(@as(?Mark, null), marks.get('a'));
    try testing.expect(marks.get('b') != null);
}

test ":ls mode queues listing events" {
    var state = stateTest();
    state.vim.enter(.listing);
    try testing.expectEqual(vim.machine.Mode.listing, state.vim.mode);
    typeChar(&state, 'j');
    typeChar(&state, 'a');
    pressCtrl(&state, 'n');
    press(&state, sdl.keycode.enter, false);
    const events = [_]FrameState.ListingEvent{ .{ .step = 1 }, .{ .key = 'a' }, .{ .step = 1 }, .choose };
    try testing.expectEqualSlices(FrameState.ListingEvent, &events, state.listingEvents());
    try testing.expectEqual(vim.machine.Mode.normal, state.vim.mode);
}

test "gO queues its keys; marks queue sets and jumps; za queues a details toggle" {
    var state = stateTest();
    typeChar(&state, 'm');
    typeChar(&state, 'a');
    typeChar(&state, '\'');
    typeChar(&state, 'b');
    const marks = [_]FrameState.MarkEvent{ .{ .set = 'a' }, .{ .jump = 'b' } };
    try testing.expectEqualSlices(FrameState.MarkEvent, &marks, state.markEvents());
    state.mark_events_len = 0;
    typeChar(&state, 'g');
    typeChar(&state, 'O');
    try testing.expectEqual(vim.machine.Mode.outline, state.vim.mode);
    typeChar(&state, 'j');
    typeChar(&state, 'k');
    typeChar(&state, 'a');
    pressCtrl(&state, 'n');
    press(&state, sdl.keycode.enter, false);
    const outline = [_]FrameState.OutlineEvent{ .open, .{ .step = 1 }, .{ .step = -1 }, .{ .key = 'a' }, .{ .step = 1 }, .choose };
    try testing.expectEqualSlices(FrameState.OutlineEvent, &outline, state.outlineEvents());
    try testing.expectEqual(vim.machine.Mode.normal, state.vim.mode);
    state.outline_events_len = 0;
    typeChar(&state, 'g');
    typeChar(&state, 'O');
    press(&state, sdl.keycode.escape, false);
    try testing.expectEqualSlices(FrameState.OutlineEvent, &[_]FrameState.OutlineEvent{ .open, .close }, state.outlineEvents());
    try testing.expectEqual(vim.machine.Mode.normal, state.vim.mode);
    typeChar(&state, 'z');
    typeChar(&state, 'a');
    try testing.expect(state.details_toggle_requested);
    try testing.expect(state.dirty);
}

test "`/` echoes in the title like `:`; a known command without an executor yet is reported" {
    var state = stateTest();
    typeLine(&state, "/abc");
    try testing.expectEqual(@as(?u8, '/'), state.vim.linePrompt());
    try testing.expectEqualStrings("abc", state.vim.lineText());
    try testing.expect(state.status_dirty);
    press(&state, sdl.keycode.escape, false);
    try testing.expect(state.vim.linePrompt() == null);
    typeLine(&state, ":set wrap");
    press(&state, sdl.keycode.enter, false);
    try testing.expect(state.wrap_code);
    try testing.expect(state.dirty);
    try testing.expect(state.command_error == null);
    typeLine(&state, ":set nowrap");
    press(&state, sdl.keycode.enter, false);
    try testing.expect(!state.wrap_code);
    typeLine(&state, ":set wrap!");
    press(&state, sdl.keycode.enter, false);
    try testing.expect(state.wrap_code);
}

test "windows: :win [path] and :qa ask the app" {
    var state = stateTest();
    typeLine(&state, ":win");
    press(&state, sdl.keycode.enter, false);
    try testing.expectEqual(@as(?FrameState.ViewRequest, .window_new), state.view_request);
    try testing.expectEqualStrings("", state.requestArgument());
    state.view_request = null;
    typeLine(&state, ":win b.md");
    press(&state, sdl.keycode.enter, false);
    try testing.expectEqual(@as(?FrameState.ViewRequest, .window_new), state.view_request);
    try testing.expectEqualStrings("b.md", state.requestArgument());
    state.view_request = null;
    typeLine(&state, ":qa");
    press(&state, sdl.keycode.enter, false);
    try testing.expectEqual(@as(?FrameState.ViewRequest, .quit_all), state.view_request);
    try testing.expect(state.command_error == null);
}

test ":bd asks the app to delete the current, numbered or named buffer" {
    var state = stateTest();
    typeLine(&state, ":bd");
    press(&state, sdl.keycode.enter, false);
    try testing.expectEqual(@as(?FrameState.ViewRequest, .{ .bdelete = .current }), state.view_request);
    try testing.expectEqualStrings("", state.requestArgument());
    state.view_request = null;
    typeLine(&state, ":bd 3");
    press(&state, sdl.keycode.enter, false);
    try testing.expectEqual(@as(?FrameState.ViewRequest, .{ .bdelete = .{ .number = 3 } }), state.view_request);
    state.view_request = null;
    typeLine(&state, ":bdelete read");
    press(&state, sdl.keycode.enter, false);
    try testing.expectEqual(@as(?FrameState.ViewRequest, .{ .bdelete = .name }), state.view_request);
    try testing.expectEqualStrings("read", state.requestArgument());
}

test "tabs: gt, gT, {n}gt, q and :tabnew ask the app; a key repeat adds up" {
    var state = stateTest();
    typeLine(&state, "gtgt");
    try testing.expectEqual(@as(?FrameState.ViewRequest, .{ .tab_step = 2 }), state.view_request);
    state.view_request = null;
    typeLine(&state, "3gT");
    try testing.expectEqual(@as(?FrameState.ViewRequest, .{ .tab_step = -3 }), state.view_request);
    state.view_request = null;
    typeLine(&state, "2gt");
    try testing.expectEqual(@as(?FrameState.ViewRequest, .{ .tab_goto = 2 }), state.view_request);
    state.view_request = null;
    typeLine(&state, "qq");
    try testing.expectEqual(@as(?FrameState.ViewRequest, .{ .close = 2 }), state.view_request);
    state.view_request = null;
    typeLine(&state, ":q");
    press(&state, sdl.keycode.enter, false);
    try testing.expectEqual(@as(?FrameState.ViewRequest, .{ .close = 1 }), state.view_request);
    state.view_request = null;
    typeLine(&state, ":tabnew ../b.md");
    press(&state, sdl.keycode.enter, false);
    try testing.expectEqual(@as(?FrameState.ViewRequest, .tab_new), state.view_request);
    try testing.expectEqualStrings("../b.md", state.requestArgument());
    // The tab bar takes a row only with two tabs, and only in a window with chrome.
    try state.tabs.open(&state.view, .{});
    try testing.expectEqual(@as(u32, 0), state.tabBarHeightPx()); // Headless: no chrome.
    state.status_line = true;
    try testing.expectEqual(@as(u32, 24), state.tabBarHeightPx());
    try testing.expectEqual(@as(u32, 2), state.tabs.len);
    _ = state.tabs.close(&state.view);
    try testing.expectEqual(@as(u32, 0), state.tabBarHeightPx()); // One tab: no bar.
    try state.tabs.open(&state.view, .{});
    try testing.expectEqual(state.size.height_px - 48, state.viewSize().height_px);
}

test "search: typing asks for incremental steps from where the line opened; Esc goes back there" {
    var state = stateTest();
    state.smooth_scroll_ns = 0;
    state.setScrollMax(5000);
    state.scrollTo(300 * 64);
    typeLine(&state, "/ab");
    try testing.expectEqual(@as(i32, 300 * 64), state.search.origin_64);
    try testing.expectEqual(FrameState.SearchRequest.typed, state.search_request.?);
    try testing.expectEqualStrings("ab", state.searchPattern()); // The typed text is highlighted.
    state.searchTo(2000 * 64); // The app moved to the first match.
    try testing.expect(state.search_request == null);
    press(&state, sdl.keycode.escape, false);
    try testing.expectEqual(@as(i32, 300 * 64), state.view.scroll_64);
    try testing.expectEqual(FrameState.SearchRequest.cancel, state.search_request.?);
    try testing.expectEqual(@as(u32, 0), state.search.last_len); // Nothing was entered.
    try testing.expectEqualStrings("", state.searchPattern());
}

test "search: Enter makes the pattern the last one; n N follow its direction; an empty line repeats it" {
    var state = stateTest();
    typeLine(&state, "?Foo");
    press(&state, sdl.keycode.enter, false);
    try testing.expectEqual(FrameState.SearchRequest.commit, state.search_request.?);
    try testing.expectEqualStrings("Foo", state.search.lastPattern());
    try testing.expectEqual(vim.machine.Direction.backward, state.search.direction);
    try testing.expectEqualStrings("Foo", state.searchPattern());
    state.search_request = null;
    typeLine(&state, "3n");
    try testing.expectEqual(FrameState.SearchRequest{ .next = 3 }, state.search_request.?);
    press(&state, 'n', true); // N
    try testing.expectEqual(FrameState.SearchRequest{ .next = -1 }, state.search_request.?);
    // `/` Enter: the last pattern again, now forward.
    typeChar(&state, '/');
    press(&state, sdl.keycode.enter, false);
    try testing.expectEqualStrings("Foo", state.search.lastPattern());
    try testing.expectEqual(vim.machine.Direction.forward, state.search.direction);
}

test "search: Esc in normal mode hides the highlights until n; n before any search is E35" {
    var state = stateTest();
    typeChar(&state, 'n');
    try testing.expectEqual(@as(?CommandError, error.NoPreviousPattern), state.command_error);
    try testing.expect(state.search_request == null);
    state.command_error = null;
    typeChar(&state, '/');
    press(&state, sdl.keycode.enter, false); // An empty line with no last pattern: E35 too.
    try testing.expectEqual(@as(?CommandError, error.NoPreviousPattern), state.command_error);
    typeLine(&state, "/x");
    press(&state, sdl.keycode.enter, false);
    state.dirty = false;
    press(&state, sdl.keycode.escape, false);
    try testing.expect(!state.search.highlight and state.dirty);
    try testing.expectEqualStrings("", state.searchPattern());
    state.dirty = false;
    press(&state, sdl.keycode.escape, false); // Already hidden: no frame.
    try testing.expect(!state.dirty);
    typeChar(&state, 'n');
    try testing.expect(state.search.highlight);
    try testing.expectEqualStrings("x", state.searchPattern());
}

test "search: `/` typed mid-animation lands the animation on its target, which Esc returns to" {
    var state = stateTest();
    state.setScrollMax(5000);
    pressCtrl(&state, 'd'); // Half a page, animated.
    try testing.expect(state.view.smooth.active);
    const target_64 = state.view.smooth.to_64;
    state.tick(std.time.ns_per_s); // The first frame starts the animation's clock.
    state.tick(std.time.ns_per_s + 10 * std.time.ns_per_ms); // Part of the way.
    try testing.expect(state.view.scroll_64 < target_64);
    typeChar(&state, '/');
    try testing.expect(!state.view.smooth.active);
    try testing.expectEqual(target_64, state.view.scroll_64);
    try testing.expectEqual(target_64, state.search.origin_64);
    press(&state, sdl.keycode.escape, false);
    try testing.expectEqual(target_64, state.view.scroll_64);
}

test "h-scroll mode: l h move 40 css px, $ glides to the end, j does nothing, Esc leaves with the offset kept" {
    var state = stateTest();
    state.scale = 1.25;
    // What the app does when a hint picks a wide container (clip 3, 200 px of range).
    typeChar(&state, 'f');
    state.hint_events_len = 0;
    _ = state.view.hscroll.focus(3, 200 * 64);
    state.vim.enter(.hscroll);
    state.dirty = false;
    typeChar(&state, 'l');
    try testing.expectEqual(@as(i32, 50 * 64), state.view.hscroll.entries()[0].offset_64); // 40 css px at 1.25×
    try testing.expect(state.wantsFrame());
    typeChar(&state, 'h');
    typeChar(&state, 'h'); // At the start already: no frame.
    state.dirty = false;
    typeChar(&state, 'h');
    try testing.expect(!state.wantsFrame());
    typeChar(&state, '$');
    try testing.expect(state.wantsFrame()); // Animating.
    const ms = std.time.ns_per_ms;
    state.tick(1_000 * ms);
    state.tick(1_000 * ms + state.smooth_scroll_ns);
    try testing.expectEqual(@as(i32, 200 * 64), state.view.hscroll.entries()[0].offset_64);
    typeChar(&state, 'j'); // Not an h-scroll key: the page stays.
    try testing.expectEqual(@as(i32, 0), state.view.scroll_64);
    press(&state, sdl.keycode.escape, false);
    try testing.expectEqual(vim.machine.Mode.normal, state.vim.mode);
    try testing.expectEqual(@as(?u32, null), state.view.hscroll.focusedClip());
    try testing.expectEqual(@as(u32, 1), state.view.hscroll.len); // Still scrolled: its thumb stays.
    try testing.expect(state.status_dirty);
}

test "pan mode: hjkl move 40 css px, + - zoom, 0 resets, Esc keeps the transform" {
    var state = stateTest();
    state.scale = 1.25;
    // What the app does when a hint picks a diagram: 1000×900 px of content in a 900×300 viewport.
    typeChar(&state, 'f');
    state.hint_events_len = 0;
    state.view.pan = .{
        .active = true,
        .focused = true,
        .key = 7,
        .width_64 = 900 * 64,
        .height_64 = 300 * 64,
        .content_width_64 = 1000 * 64,
        .content_height_64 = 900 * 64,
    };
    state.vim.enter(.pan);
    state.dirty = false;
    typeChar(&state, 'l');
    try testing.expectEqual(@as(i32, 50 * 64), state.view.pan.offset_x_64); // 40 css px at 1.25×
    try testing.expect(state.wantsFrame());
    typeChar(&state, 'j');
    try testing.expectEqual(@as(i32, 50 * 64), state.view.pan.offset_y_64);
    typeChar(&state, 'h');
    typeChar(&state, 'k');
    try testing.expectEqual(@as(i32, 0), state.view.pan.offset_x_64);
    try testing.expectEqual(@as(i32, 0), state.view.pan.offset_y_64);
    typeChar(&state, '+');
    try testing.expectEqual(@as(f32, 1.1), state.view.pan.zoom);
    try testing.expect(state.status_dirty);
    typeChar(&state, '0');
    try testing.expectEqual(@as(f32, 1), state.view.pan.zoom);
    try testing.expectEqual(@as(i32, 0), state.view.pan.offset_x_64);
    typeChar(&state, 'l');
    state.dirty = false;
    press(&state, sdl.keycode.escape, false);
    try testing.expectEqual(vim.machine.Mode.normal, state.vim.mode);
    try testing.expect(!state.view.pan.focused);
    try testing.expect(state.view.pan.active); // The pan stays on screen, as h-scroll's offset does.
    try testing.expectEqual(@as(i32, 50 * 64), state.view.pan.offset_x_64);
    try testing.expect(state.wantsFrame());
}

test "buffer commands wait for the app with their argument copied; :bn :bp in one batch add up" {
    var state = stateTest();
    typeLine(&state, ":e docs/my notes.md");
    press(&state, sdl.keycode.enter, false);
    try testing.expectEqual(@as(?FrameState.ViewRequest, .edit), state.view_request);
    try testing.expectEqualStrings("docs/my notes.md", state.requestArgument());
    state.view_request = null;
    typeLine(&state, ":b 3");
    press(&state, sdl.keycode.enter, false);
    try testing.expectEqual(@as(?FrameState.ViewRequest, .{ .number = 3 }), state.view_request);
    state.view_request = null;
    typeLine(&state, ":b READ");
    press(&state, sdl.keycode.enter, false);
    try testing.expectEqual(@as(?FrameState.ViewRequest, .name), state.view_request);
    try testing.expectEqualStrings("READ", state.requestArgument());
    state.view_request = null;
    for ([_][]const u8{ ":bn", ":bn", ":bp", ":bn" }) |line| {
        typeLine(&state, line);
        press(&state, sdl.keycode.enter, false);
    }
    try testing.expectEqual(@as(?FrameState.ViewRequest, .{ .step = 2 }), state.view_request);
    state.view_request = null;
    typeLine(&state, ":ls");
    press(&state, sdl.keycode.enter, false);
    try testing.expectEqual(@as(?FrameState.ViewRequest, .list), state.view_request);
    try testing.expectEqual(@as(?CommandError, null), state.command_error);
}
