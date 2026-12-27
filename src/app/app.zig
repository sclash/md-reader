//! Control plane: documents, views, tabs, windows, the command executor and the scheduler
//! (DESIGN §2): up to `limits.windows_max` OS windows, each with its tabs and views, drawn by one
//! loop that blocks in `SDL_WaitEvent` between frames (`runWindow`); or one headless frame of the
//! whole document written as a PNG.
const std = @import("std");
const builtin = @import("builtin");
const limits = @import("limits");
const core = @import("core");
const platform = @import("platform");
const style = @import("style");
const fonts = @import("fonts");
const vim = @import("vim");
/// The parsed config file (DESIGN §9, ADR-095), public so `main` can load it before the claim.
pub const Config = vim.config.Config;
const render = @import("render");
const image = @import("image");
/// Public for `zig build bench` (frame CPU), which drives a view without a window.
pub const document_view = @import("document_view.zig");
/// The generated default config (`mdr --write-config`, DESIGN §9, ADR-095).
pub const default_config = @import("default_config.zig");

pub const FrameState = @import("frame_state.zig").FrameState;
const View = @import("frame_state.zig").View;
const Jump = @import("frame_state.zig").Jump;
const links = @import("links.zig");
const pan_mod = @import("pan.zig");
const tabs_mod = @import("tabs.zig");
const tab_bar_mod = @import("tab_bar.zig");
const docs = @import("docs.zig");
const Doc = docs.Doc;
const DocId = docs.DocId;
const schemeOf = @import("frame_state.zig").schemeOf;
const TextSystem = document_view.TextSystem;
const DocumentView = document_view.DocumentView;
const Scheduler = @import("scheduler.zig").Scheduler;
/// Public for `zig build bench` (a jump onto an unseen screen with raster jobs on the workers).
pub const workers_mod = @import("workers.zig");
const Workers = workers_mod.Workers;
const cursor_sync = @import("cursor_sync.zig");
const navigate = @import("navigate.zig");
const scroll_anchor = @import("scroll_anchor.zig");
const search_mod = @import("search.zig");
/// The layout's search (`Session.layout` is a method: the module needs a name of its own here).
const layout_search = @import("layout").search;
const layout_caret = @import("layout").caret;
const layout_selection = @import("layout").selection;
const layout_yank = @import("layout").yank;
const layout_status = @import("layout").status;
const layout_tab_bar = @import("layout").tab_bar;
const layout_page = @import("layout").Page;
pub const status_mod = @import("status.zig");
const LayoutDocument = @import("layout").Document;
const hints_mod = @import("hints.zig");
const outline_mod = @import("outline.zig");
const buffers_list_mod = @import("buffers_list.zig");
const hscroll_mod = @import("hscroll.zig");
const caret_mod = @import("caret.zig");
const layout_hints = @import("layout").hints;
/// Public for `zig build bench` (a paced scroll with prefetch).
pub const prefetch_mod = @import("prefetch.zig");
const Prefetch = prefetch_mod.Prefetch;
const windows_mod = @import("windows.zig");
const routing = @import("routing.zig");
pub const edit_trace = @import("edit_trace.zig");
const watcher_mod = @import("watcher.zig");
const images_mod = @import("images.zig");
/// Public for `zig build corpus`: its checker plans, decodes and uploads a document's images
/// without a Session (the same store the app uses).
pub const images = images_mod;
const image_jobs_mod = @import("image_jobs.zig");
/// Public for main.zig: the single-instance claim and the CLI hand-off run before `run`.
pub const ipc = @import("ipc.zig");
pub const incoming = @import("incoming.zig");
pub const ipc_frame = @import("ipc_frame.zig");
const md = @import("md");
const highlight = @import("highlight");

const sdl = platform.sdl;
const Gpu = platform.gpu.Gpu;
const theme = style.theme;
const log = std.log.scoped(.app);
const title_default = "mdr";
const assert = std.debug.assert;

pub const Options = struct {
    /// Null only for `mdr --daemon`: an empty document in a hidden window until the first OPEN.
    path: ?[]const u8,
    /// `.system` follows the desktop in a window. Headless renders never ask the desktop, so
    /// they stay reproducible: there `.system` means light (GitHub's default).
    theme_mode: theme.Mode = .system,
    /// Draw one frame, report the time per startup phase, and exit (cold-start bench, DESIGN §16).
    first_frame_and_exit: bool = false,
    /// `MDR_TRACE=1`: wait for the GPU after a frame that shows a new version and print its
    /// `edit_trace` line to stderr (the edit-to-photon bench, ADR-043).
    trace: bool = false,
    /// Render headless to a PNG instead of opening a window.
    render_png: ?RenderPng = null,
    /// This process is the single instance: serve IPC on its socket (window mode only). Null:
    /// standalone (headless, the cold-start bench, or no socket could be set up).
    instance: ?*const ipc.Instance = null,
    /// This process's identity (version, executable, config), built in `main` before the claim so
    /// a stale instance can be replaced. Kept so `run` can record it in the `Session`.
    identity: ?*ipc.Identity = null,
    /// `$HOME`: the status line shows a path inside it from `~`.
    home: ?[]const u8 = null,
    /// `$XDG_CACHE_HOME/mdr/img` (or `$HOME/.cache/mdr/img`): the remote images' disk cache
    /// (DESIGN §14). Null: no disk cache (the images are still fetched when remote images are on).
    cache_dir: ?[]const u8 = null,
    /// `$MDR_SVG_FONT`: the face lunasvg renders SVG text with (the dev shell pins DejaVu Sans,
    /// ADR-013). Read in `main` before any thread exists; null falls back to the text stack's body
    /// face in `Session.init`.
    svg_font: ?[]const u8 = null,
    /// DESIGN §11's grammar roots, read from the environment in `main` before any thread.
    grammars: GrammarPaths = .{},
    /// `$MDR_CONFIG` or `$XDG_CONFIG_HOME/mdr/config.toml` (or `$HOME/.config/mdr/config.toml`),
    /// from `main`: startup options and keymaps (DESIGN §9, ADR-095, ADR-096). Read in `run`
    /// only when `loadsConfig` is true (windowed runs and `--daemon`), never for headless renders.
    config_path: ?[]const u8 = null,
    /// The path came from `MDR_CONFIG`: skip auto-generation when it is missing (ADR-096).
    config_explicit: bool = false,
    /// `--theme` was passed: it wins over the config file's theme choice.
    theme_given: bool = false,
    /// `--version`: print the version and exit (`main` handles it; `run` never sees it).
    version: bool = false,
    /// `--write-config`: write the default config file and exit (`main` handles it; `run`
    /// never sees it).
    write_config: bool = false,
    /// `--write-config --force`: replace an existing config file.
    write_config_force: bool = false,
};

/// Grammar discovery inputs, in DESIGN §11's order (`grammar.Search` adds the nvim roots only
/// when `:set nvimgrammars` exists, which is not implemented yet).
pub const GrammarPaths = struct {
    /// `$MDR_GRAMMAR_PATH`, colon-separated.
    path: ?[]const u8 = null,
    /// `$XDG_DATA_HOME/mdr/grammars` (or `$HOME/.local/share/mdr/grammars`).
    data: ?[]const u8 = null,
    /// `$MDR_GRAMMAR_DIR`, the directory the Nix wrapper injects.
    injected: ?[]const u8 = null,
};

pub const RenderPng = struct {
    output_path: []const u8,
    /// In CSS px: the PNG is `width_px × scale` physical pixels wide.
    width_px: u32,
    /// Device pixel ratio, as a display's scale (goldens use 1, 1.25 and 2).
    scale: f32 = 1,

    /// Only after `checkRenderSize`: the width and scale are in range, so the product fits.
    fn widthPhysicalPx(render_png: RenderPng) u32 {
        assert(render_png.width_px <= limits.render_png_width_px_max);
        assert(render_png.scale >= limits.display_scale_min and render_png.scale <= limits.display_scale_max);
        return @intFromFloat(@round(@as(f32, @floatFromInt(render_png.width_px)) * render_png.scale));
    }
};

pub const Error = error{
    SdlInit,
    WindowCreate,
    WindowQuery,
    GpuDevice,
    GpuSwapchain,
    GpuPipeline,
    GpuOffscreen,
    GpuFrame,
    EventWait,
    FontsInit,
    WorkersStart,
    DocumentOpen,
    DocumentTooLarge,
    DocumentLayout,
    RenderTooLarge,
    RenderIncomplete,
    OutputCreate,
    PngTooLarge,
    WriteFailed,
    OutOfMemory,
};

/// Runs that load the config file (DESIGN §9, ADR-095): windowed runs and `--daemon`, not
/// headless renders (which stay reproducible from the built-in defaults).
pub fn loadsConfig(options: Options) bool {
    return options.render_png == null and !options.first_frame_and_exit;
}

/// The startup theme mode (DESIGN §9, ADR-095): `--theme` wins, else the config's built-in
/// light/dark choice; `.system` and custom themes follow the desktop.
pub fn startupThemeMode(options: Options, config: *const vim.config.Config) theme.Mode {
    if (options.theme_given) return options.theme_mode;
    return switch (config.theme_choice) {
        .light => .light,
        .dark => .dark,
        .system, .custom => .system,
    };
}

/// What changed between two configs, for a live reload (DESIGN §9): which key groups the new
/// file changed, so `applyConfig` disturbs only the per-window runtime state that needs it. The
/// whole-file settings (palettes, keymap) are always re-synced; the `?T` fields carry the new
/// value when that group changed, null when it did not.
pub const ConfigDiff = struct {
    theme_choice: bool = false,
    remote_images: ?bool = null,
    zoom: ?f32 = null,
    wrap: ?bool = null,
    markdown_only: ?bool = null,
    layout: bool = false,
    fonts: bool = false,
    keymap: bool = false,
};

/// Which key groups differ between `old` and `new`.
pub fn diffConfig(old: *const Config, new: *const Config) ConfigDiff {
    return .{
        .theme_choice = !std.meta.eql(old.theme_choice, new.theme_choice),
        .remote_images = if (old.remote_images != new.remote_images) new.remote_images else null,
        .zoom = if (old.zoom != new.zoom) new.zoom else null,
        .wrap = if (old.wrap != new.wrap) new.wrap else null,
        .markdown_only = if (old.markdown_only != new.markdown_only) new.markdown_only else null,
        .layout = !std.meta.eql(old.layout, new.layout),
        .fonts = !sameFonts(&old.fonts, &new.fonts),
        .keymap = !sameKeymap(&old.keymap, &new.keymap),
    };
}

/// Whether two font stacks name the same families in the same order, by content (a `FontList`'s
/// byte arrays carry unused bytes after each NUL that must not compare).
pub fn sameFonts(a: *const vim.config.FontsConfig, b: *const vim.config.FontsConfig) bool {
    return sameFontList(&a.body, &b.body) and sameFontList(&a.mono, &b.mono) and
        sameFontList(&a.emoji, &b.emoji) and sameFontList(&a.math, &b.math);
}

fn sameFontList(a: *const vim.config.FontList, b: *const vim.config.FontList) bool {
    if (a.len != b.len) return false;
    for (0..@as(usize, a.len)) |index| {
        if (!std.mem.eql(u8, a.slice(index), b.slice(index))) return false;
    }
    return true;
}

fn sameKeymap(a: *const vim.keymap.Keymap, b: *const vim.keymap.Keymap) bool {
    if (a.len != b.len) return false;
    for (0..a.len) |index| {
        if (!sameEntry(a.entries[index], b.entries[index])) return false;
    }
    return true;
}

fn sameEntry(a: vim.keymap.Entry, b: vim.keymap.Entry) bool {
    if (a.lhs_len != b.lhs_len or a.rhs_len != b.rhs_len) return false;
    for (0..@as(usize, a.lhs_len)) |index| if (!a.lhs[index].eql(b.lhs[index])) return false;
    for (0..@as(usize, a.rhs_len)) |index| if (!a.rhs[index].eql(b.rhs[index])) return false;
    return true;
}

/// Whether `path` names a file inside the Nix store (immutable, so it never needs a watch).
fn isNixStorePath(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "/nix/store/");
}

/// Runs until the user quits, or renders one PNG. `start` is when the process began work.
/// `gpa` is used only for startup allocations (document bytes, draw list, PNG scratch). `config`
/// and `config_fp` come from `main` (loaded before the claim, so the identity hashes the same
/// bytes this instance serves with).
pub fn run(io: std.Io, gpa: std.mem.Allocator, start: std.Io.Timestamp, options_in: Options, config: *Config, config_fp: ipc.ConfigFingerprint) Error!void {
    const options = options_in;
    var phases: Phases = .{ .io = io, .start = start };
    // Argument checks first: a bad argument costs microseconds, not an SDL and GPU startup.
    if (options.path) |path| try checkDocument(io, path, config.markdown_only);
    assert(options.path != null or (options.render_png == null and !options.first_frame_and_exit));
    if (options.render_png) |render_png| try checkRenderSize(render_png);
    // Before SDL_Init and before any thread exists (setenv), ADR-016.
    var narrowing = platform.vulkan_drivers.narrowToBootGpu(io);
    phases.mark("gpu select");
    // Every allocation after startup would show up here: frame building asserts it adds none.
    var counting: core.CountingAllocator = .init(gpa);
    var session: Session = undefined;
    if (options.render_png) |render_png| {
        try sdl.initHeadless();
        defer sdl.deinit();
        const gpu = try createGpu(io, &narrowing, null);
        defer gpu.destroy();
        // Headless has no budget: the startup job runs on this thread.
        var startup: Startup = .{ .io = io, .counting = &counting, .path = options.path, .cache_dir = options.cache_dir, .svg_font = options.svg_font, .grammars = options.grammars, .session = &session, .layout_at = null, .config = config };
        startup.run();
        defer startup.deinit();
        try startup.result;
        session.gpu = gpu;
        try runHeadless(io, gpu, &session, theme.resolve(options.theme_mode, null), render_png);
    } else {
        try sdl.init();
        defer sdl.deinit();
        phases.mark("SDL_Init");
        // The daemon's window stays unmapped until the first OPEN, with everything else warm.
        const visibility: sdl.Window.Visibility = if (options.path == null) .hidden else .shown;
        const window = try sdl.Window.create(title_default, sdl.Window.size_default.width, sdl.Window.size_default.height, visibility);
        // `runWindow` takes the window and its swapchain (it closes every window it has).
        var window_handed = false;
        defer if (!window_handed) window.destroy();
        phases.mark("window");
        // Text setup, reading, layout and the first screen's glyphs run on a worker while this
        // thread creates the GPU device (user's choice, M1 task 5; DESIGN §7 "Startup").
        var startup: Startup = .{
            .io = io,
            .counting = &counting,
            .path = options.path,
            .cache_dir = options.cache_dir,
            .svg_font = options.svg_font,
            .grammars = options.grammars,
            .session = &session,
            .layout_at = .{ .size = try window.sizePx(), .scale = window.displayScale() },
            .config = config,
        };
        var worker: Worker = .{ .thread = std.Thread.spawn(.{}, Startup.run, .{&startup}) catch |err| blk: {
            log.warn("no startup thread ({t}): setting up text on the main thread", .{err});
            startup.run();
            break :blk null;
        } };
        defer startup.deinit(); // After the join below (defers run in reverse).
        defer worker.join();
        const gpu = try createGpu(io, &narrowing, &worker);
        defer gpu.destroy();
        phases.mark("gpu device");
        // The swapchain and pipelines need only the device and the window: built while the
        // startup job still runs, they leave the critical path (M3 review: the main thread waited
        // 6–14 ms for the job, then spent 15–35 ms here).
        // (Building the pipelines on another thread during the claim was measured too: the two
        // serialise inside SDL/the driver, so the claim grew by what the pipelines saved.)
        const swapchain = try gpu.claimWindow(window);
        defer if (!window_handed) gpu.releaseWindow(swapchain);
        phases.mark("swapchain");
        var renderer = try gpu.createWindowRenderer(swapchain);
        defer renderer.destroy();
        phases.mark("pipeline");
        worker.join();
        phases.mark("worker wait");
        try startup.result;
        session.gpu = gpu;
        startup.notePhases(&phases);
        // The identity and config the process serves with (DESIGN §8/§9): a later config reload
        // re-writes the lock state from these, so a successor can tell this instance is stale.
        session.config_path = options.config_path;
        session.config_fp = config_fp;
        session.theme_given = options.theme_given;
        session.identity = options.identity;
        session.instance = options.instance;
        // After the first frame's work: the workers serve reloads, the watcher saves, IPC opens.
        try session.startLive(io, options.instance);
        window_handed = true;
        try runWindow(gpu, window, swapchain, &renderer, &session, narrowing, &phases, options);
    }
}

/// What the daemon lays out at startup and never shows: it opens the faces GitHub's styles use
/// (regular, bold, italic, semibold headings, mono) and their hinting, which a cold first OPEN
/// would otherwise pay for (≈ 10 ms measured on the README).
const warm_up_markdown =
    \\# Heading
    \\
    \\## Sub *heading*
    \\
    \\Text with **bold**, *italic*, ***both***, `code`, [a link](x), ~~gone~~.
    \\
    \\- [ ] task
    \\
    \\> quote
    \\
    \\```
    \\code **block**
    \\```
    \\
    \\| a | b |
    \\|---|---|
    \\| c | d |
    \\
;

/// What `publishPrimary` last published: a changed end, kind or layout publishes again.
const Published = struct { anchor: caret_mod.Pos, pos: caret_mod.Pos, kind: layout_selection.Kind, layout_serial: u32 };

/// Every open document (M4 task 5b, ADR-058): the bookkeeping and the documents, by `DocId`.
/// Allocated once at startup (≈ 0.3 MB of paths, plus each slot's reserved address space).
const Table = struct {
    buffers: docs.Buffers,
    docs: [limits.docs_max]Doc,
};

/// Whether a deleted buffer's slot may be released: no parse/reload job in flight and no decode
/// job left reading either generation (`DocumentView.reset` asserts the latter).
fn deleteReady(deleting: bool, in_flight: bool, image_jobs: u32) bool {
    return deleting and !in_flight and image_jobs == 0;
}

/// Document `id` left the table: no jumplist of the window's tabs goes there any more.
fn forgetJumps(win: *Window, id: DocId) void {
    const ofDoc = struct {
        fn gone(doc: DocId, jump: Jump) bool {
            return jump.doc == doc;
        }
    }.gone;
    win.state.view.jumps.forget(id, ofDoc);
    for (win.state.tabs.parked()) |parked| for (parked) |*tab| tab.jumps.forget(id, ofDoc);
}

/// A hint effect that scrolls within the document (`F` splits a tab off for it).
fn isJump(effect: hints_mod.Effect) bool {
    return switch (effect) {
        .jump_anchor, .jump_footnote, .jump_reference => true,
        else => false,
    };
}

/// Where a pending jump lands once its document is laid out (`Session.landPendingJump`).
const PendingJump = struct {
    doc: DocId,
    to: union(enum) {
        anchor: scroll_anchor.Anchor,
        /// A link's `#fragment` (percent-encoded, as `layout.hints.anchorTop` takes it).
        fragment: struct {
            bytes: [links.fragment_bytes_max]u8,
            len: u32,

            fn name(fragment: *const @This()) []const u8 {
                return fragment.bytes[0..fragment.len];
            }
        },
    },
};

/// One OS window (M4 task 5d-2): its SDL window and swapchain, the `FrameState` its keys drive, and
/// what it draws besides the page (search matches, hints, the status line, `:ls`, the tab bar).
/// Every slot's buffers are reserved at startup (`Session.init`); `Session.openWindow` sets the rest.
const Window = struct {
    /// Its slot in `Session.slots`, which is its layout lane (ADR-060).
    lane: document_view.Lane,
    swapchain: platform.gpu.Swapchain = undefined,
    state: FrameState = undefined,
    /// The document this window showed before the current one (Vim's alternate buffer is per
    /// window: `#` in `:ls`).
    alternate: ?DocId = null,
    /// Opened (an OPEN, `:e`) but not loaded yet: the view keeps the document it shows until this
    /// one's first version is in, then switches to it (`showDoc`).
    pending_show: ?DocId = null,
    /// A jump waiting for its document to be shown and laid out in this window (`C-o` into
    /// another document, `other.md#frag`, M4 task 6a): `drawWindow` lands it.
    pending_jump: ?PendingJump = null,
    /// The shown layout's search matches (M4 task 2b, ADR-052), and what the status line says of
    /// them. The pattern is the process's (`Session.shared_search`), the matches this lane's.
    search: search_mod.Results = undefined,
    search_note: search_mod.Note = .none,
    /// Hint mode's targets and labels on the shown layout (M4 task 3a), and the status line's note.
    hints: hints_mod.Hints = .{},
    hint_note: hints_mod.Note = .{},
    /// `gO`'s outline of the shown document (M4 task 7): the heading rows and the filter.
    outline: outline_mod.Outline = .{},
    /// The outline's rows must be composed into `listing` again (the filter changed).
    outline_rows_dirty: bool = false,
    /// `:ls`'s interactive buffer list (ADR-097): the snapshot, filter and selection.
    buffer_list: buffers_list_mod.BuffersList = .{},
    /// The buffer list's rows must be composed into `listing` again (the filter changed).
    buffer_list_rows_dirty: bool = false,
    /// `FrameState.keys_run` when `hint_note` was set: the next key clears it (Vim's messages).
    hint_note_keys: u32 = 0,
    /// The visual selection this window last put on the primary selection (`publishPrimary`).
    /// Per window, so two windows in visual mode don't take it from each other on every event.
    primary_published: ?Published = null,
    /// The last command that failed, shown on the status line until the next key (Vim's messages).
    command_note: ?status_mod.CommandError = null,
    command_note_keys: u32 = 0,
    /// What a buffer command or the table last said (`docs.Message`), until the next key.
    buffer_note: ?docs.Message = null,
    buffer_note_keys: u32 = 0,
    /// The status line (M4 task 5a): what it says, and its row shaped for that.
    status_content: status_mod.Content = .{},
    status_line: status_mod.Line = undefined,
    /// `:ls`'s rows (Vim's message rows, ADR-058), shown over the page until the next key.
    listing: status_mod.Listing = undefined,
    listing_open: bool = false,
    listing_keys: u32 = 0,
    /// The tab bar (M4 task 5c): its labels shaped for the window, with two or more tabs.
    tab_bar: tab_bar_mod.Bar = undefined,
    /// What its last `buildFrame` could not draw (already logged).
    shortfall: document_view.Shortfall = .{},
    prefetch: Prefetch = .{},
    /// Mapped: the daemon's first window is created hidden and shown by the first OPEN.
    mapped: bool = false,
    /// Mapped for an OPEN whose file isn't laid out yet: it maps at once (the compositor's
    /// configure round trip overlaps the parse) but draws nothing until the file is ready (no
    /// empty frame, ≈ 5 ms the first present waits for; no flash of an empty window).
    awaiting_open: bool = false,
    /// Its last presented frame left glyphs for the next one (`Shortfall.glyphs_deferred`).
    catching_up: bool = false,
    /// What its title names (`Session.titleKey`).
    titled: TitleKey = .{ .doc = 0, .number = 0 },
    /// One refresh of its display: an animation's frames are paced by it.
    refresh_period_ms: u31 = 16,
    /// What the last `.wake` asks of this window (`Session.onWake`).
    wake: Session.Wake = .{},

    /// The window's view is about to show something else (another document, another tab): hints,
    /// caret, visual, h-scroll, pan/zoom and overlay modes end (they belong to the layout left),
    /// an animation lands.
    fn leaveView(win: *Window) void {
        win.hints.close();
        win.outline.close();
        win.buffer_list.close();
        win.buffer_list_rows_dirty = false;
        switch (win.state.vim.mode) {
            .hint, .caret, .visual_char, .visual_line, .hscroll, .pan, .listing => win.state.vim.enter(.normal),
            else => {},
        }
        const view = &win.state.view;
        if (view.smooth.active) view.scroll_64 = view.smooth.finish();
        view.caret.leave();
        view.hscroll.focused = null;
        view.pan.leave();
    }

    fn setBufferNote(win: *Window, message: docs.Message) void {
        win.buffer_note = message;
        win.buffer_note_keys = win.state.keys_run;
        win.state.status_dirty = true;
    }

    /// A failed command is shown until the next key (as a hint's note).
    fn noteCommand(win: *Window) void {
        if (win.state.command_error) |err| {
            log.warn("command line: {t}", .{err});
            win.command_note = err;
            win.command_note_keys = win.state.keys_run;
            win.state.status_dirty = true;
        } else if (win.command_note != null and win.state.keys_run != win.command_note_keys) {
            win.command_note = null;
            win.state.status_dirty = true;
        }
        if (win.buffer_note != null and win.state.keys_run != win.buffer_note_keys) {
            win.buffer_note = null;
            win.state.status_dirty = true;
        }
        // Any key dismisses `:ls`'s rows, and runs as well (Vim's hit-enter prompt).
        if (win.listing_open and win.state.keys_run != win.listing_keys) {
            win.listing_open = false;
            win.state.status_dirty = true;
        }
        win.state.command_error = null;
    }

    fn setHintNote(win: *Window, note: hints_mod.Note) void {
        win.hint_note = note;
        win.hint_note_keys = win.state.keys_run;
        win.state.status_dirty = true;
    }

    /// Ends caret (or visual) mode the app's way, with a note in the title.
    fn leaveCaretMode(win: *Window, kind: hints_mod.Note.Kind) void {
        switch (win.state.vim.mode) {
            .caret, .visual_char, .visual_line => win.state.vim.enter(.normal),
            else => {},
        }
        win.state.dirty = true;
        win.setHintNote(.{ .kind = kind });
    }

    /// Reserves the parts with buffers (startup, every slot).
    fn reserve(win: *Window, lane: document_view.Lane, gpa: std.mem.Allocator) Error!void {
        win.* = .{ .lane = lane };
        try win.status_line.init(gpa);
        errdefer win.status_line.deinit(gpa);
        try win.listing.init(gpa);
        errdefer win.listing.deinit(gpa);
        try win.tab_bar.init(gpa);
        errdefer win.tab_bar.deinit(gpa);
        win.search.init() catch return error.OutOfMemory;
    }

    fn release(win: *Window, gpa: std.mem.Allocator) void {
        win.search.deinit();
        win.tab_bar.deinit(gpa);
        win.listing.deinit(gpa);
        win.status_line.deinit(gpa);
        win.* = undefined;
    }

    /// A slot taken by a new window: everything but the reserved parts starts over. Their shaped
    /// rows are keyed by what they say, and the matches by layout serial (unique across lanes),
    /// so nothing of the window that had the slot before shows.
    fn start(win: *Window, swapchain: platform.gpu.Swapchain, state: FrameState) void {
        const kept = .{ .search = win.search, .status_line = win.status_line, .listing = win.listing, .tab_bar = win.tab_bar };
        win.* = .{ .lane = win.lane, .swapchain = swapchain, .state = state, .search = kept.search, .status_line = kept.status_line, .listing = kept.listing, .tab_bar = kept.tab_bar };
        win.search.current = null;
    }
};

const TitleKey = struct { doc: DocId, number: u32 };

/// The fields of Vim's last search a window shares (§17 `search_scope`): not what it is typing.
fn copySearch(to: *FrameState.Search, from: *const FrameState.Search) void {
    @memcpy(to.last[0..from.last_len], from.last[0..from.last_len]);
    to.last_len = from.last_len;
    to.direction = from.direction;
    to.highlight = from.highlight;
}

fn sameSearch(a: *const FrameState.Search, b: *const FrameState.Search) bool {
    return a.direction == b.direction and a.highlight == b.highlight and std.mem.eql(u8, a.lastPattern(), b.lastPattern());
}

/// `:win [path]` from window `origin` (`Session.requestWindow`): the path resolved, or empty. Or
/// an OPEN asking for a new window (`Session.onRequest`): its document, already opened, and
/// `origin` the window it shows in if no window can be opened.
const WindowRequest = struct {
    origin: document_view.Lane,
    open_doc: ?DocId = null,
    path_buffer: [limits.ipc_path_bytes_max]u8 = undefined,
    path_len: u32 = 0,

    fn path(request: *const WindowRequest) []const u8 {
        return request.path_buffer[0..request.path_len];
    }
};

/// The configured family stack for one `[fonts]` list: the list's entries in order, or the
/// built-in default when the config left it empty (DESIGN §5, ADR-095).
fn familySlices(list: *const vim.config.FontList, out: *[limits.font_families_max][:0]const u8, default: []const [:0]const u8) []const [:0]const u8 {
    if (list.len == 0) return default;
    return list.fillSlices(out);
}

/// Where a font-stack reload stands (DESIGN §9). Task 2 only flags the pending swap; Task 3 owns
/// `advanceFontReload`/`swapTextSystem`, which move `.wait_idle` on to the swap and back to idle.
const FontReloadPhase = enum { idle, wait_idle, wait_reset };

/// Everything the windows and their documents need, created at startup.
const Session = struct {
    counting: *core.CountingAllocator,
    io: std.Io,
    text: TextSystem,
    /// The document table. Slot 0 holds the startup document (the daemon's empty one has no
    /// number and no path: `docs.Buffers` sees a free slot, kept off `claim` while it's shown).
    table: *Table,
    list: render.DrawList,
    /// Decoded images shared by every document (M5 task 1c), and the image textures' owner once
    /// the GPU exists (before that, headless planning still works).
    images: images_mod.Store = undefined,
    /// Syntax highlighting (M6): grammars, compiled queries and the bounded tree-sitter arenas.
    /// Startup, headless renders and tools use this one; parse workers each own theirs (task 3).
    highlighter: highlight.Highlighter = undefined,
    /// DESIGN §11's grammar roots, read from the environment before any thread exists; every
    /// worker's `Highlighter` gets a copy.
    grammar_search: highlight.grammar.Search = undefined,
    /// The process's shared (lang, content hash) → spans cache (M6 task 3), guarded by its own mutex.
    highlight_cache: highlight.Cache = undefined,
    gpu: ?Gpu = null,
    /// Image decode jobs on the workers now; `limits.image_jobs_max` caps them.
    image_jobs_out: u32 = 0,
    /// The frame being built: per-image texture slots, the frame's textures and uploads, and
    /// the image indices its viewport shows. Reused every frame; no allocation.
    frame_slots: [limits.document_images_max]?u16 = @splat(null),
    frame_textures: [limits.document_images_max]*platform.gpu.Texture = undefined,
    frame_uploads: [limits.document_images_max]platform.gpu.ImageUpload = undefined,
    visible_images: [limits.document_images_max]u32 = undefined,
    /// `buildFrame` created a texture: draw once more so the next layout drops the placeholder.
    frame_images_changed: bool = false,
    /// A watched local image changed this drain: queue its re-decode once, after every event.
    image_watch_changed: bool = false,
    scheduler: Scheduler = .{},
    /// Started by `startLive` in window mode; headless renders parse once, at startup.
    workers: Workers = undefined,
    workers_running: bool = false,
    /// Started by `startLive` too. Without it (no inotify) saves aren't seen, but `:e` works.
    watcher: watcher_mod.Watcher = undefined,
    watcher_running: bool = false,
    /// Started by `startLive` when this process is the single instance.
    server: ipc.Server = undefined,
    server_running: bool = false,
    /// Every window's slot (M4 task 5d-2), reserved at startup; `slots` says which are open. A
    /// slot's index is its window's layout lane. Headless renders draw through slot 0's parts.
    windows: *[limits.windows_max]Window,
    slots: windows_mod.Table = .{},
    /// The process's last search (§17 `search_scope`, Vim's last-search register and
    /// `hlsearch`): a window that changes it hands it to the others (`shareSearchAndMode`).
    shared_search: FrameState.Search = .{},
    /// The config file's `[keymap]` mappings (DESIGN §9, ADR-095): one process-wide table;
    /// every window's machine points at it.
    keymap: vim.keymap.Keymap = .{},
    /// The config file's `zoom` (default 1): the initial zoom of every window opened.
    startup_zoom: f32 = 1,
    /// The config file's `wrap` (default false): the initial code-block wrap of every window.
    startup_wrap: bool = false,
    /// The config file's `markdown_only` (default true): accept only `.md`, `.markdown` and
    /// `.txt` documents (`checkDocument`); false opens any regular file.
    markdown_only: bool = true,
    /// The config file's page geometry (DESIGN §9, ADR-095): startup-only, not a layout cache key.
    page_params: layout_page.Params = .{},
    /// The config file's palettes (`[themes]`, DESIGN §9, ADR-095): both schemes, shared by every
    /// window's frames.
    palettes: document_view.Palettes = undefined,
    /// The process's theme mode (§17 `theme_scope`), handed over the same way, and the desktop's
    /// last reported scheme (every window resolves the mode against it).
    mode: theme.Mode = .system,
    system_scheme: ?theme.Scheme = null,
    /// The scheme the image plans were resolved at (M5 task 4): a theme change re-plans every
    /// loaded document's `<picture>` sources.
    image_scheme: theme.Scheme = .light,
    /// Staging for the clipboard (SDL takes a NUL-terminated copy): `limits.clipboard_bytes_max`
    /// + 1 reserved at startup, touched only as far as a yank fills it.
    clipboard_arena: core.BoundedArena = undefined,
    clipboard: []u8 = &.{},
    /// The desktop's handler (`xdg-open`, M4 task 6b), found on `PATH` once at startup: a
    /// document may point elsewhere, but it may not launch a program itself.
    spawner: platform.xdg_open.Spawner = .{},
    /// One argument for it (a URL or an absolute path), NUL-terminated: fixed, so following a
    /// link in a frame allocates nothing.
    open_argument: [limits.open_argument_bytes_max + 1]u8 = undefined,
    /// A `:win` for the loop to open (it holds the GPU), and a `:qa`.
    window_request: ?WindowRequest = null,
    quit_requested: bool = false,
    /// The config file's parsed contents (DESIGN §9), owned by `run`'s stack for the process.
    config: *Config,
    /// The config path this process loaded (DESIGN §9); null when none was usable.
    config_path: ?[]const u8 = null,
    /// The fingerprint of the config bytes (DESIGN §8): what the lock state records.
    config_fp: ipc.ConfigFingerprint = .{},
    /// `--theme` was passed: the startup mode wins over the config file's choice.
    theme_given: bool = false,
    /// This process's identity (DESIGN §8), from `main`; a later config reload re-writes the lock
    /// state from it.
    identity: ?*ipc.Identity = null,
    /// The single-instance record (DESIGN §8), null in headless and standalone runs.
    instance: ?*const ipc.Instance = null,
    /// `$MDR_SVG_FONT` (ADR-013): the face lunasvg renders SVG text with.
    svg_font: ?[]const u8 = null,
    /// The last face path registered with lunasvg (fixed buffer, no allocation): a reload that
    /// leaves the face path unchanged skips re-registering it, since lunasvg's face cache is
    /// append-only (`image/svg.zig`).
    svg_font_registered: [std.fs.max_path_bytes]u8 = undefined,
    svg_font_registered_len: usize = 0,
    /// `text` is an initialized `TextSystem`. False before `init` and after a failed live swap, so
    /// `deinit` never tears down undefined fields.
    text_ready: bool = false,
    /// A font-stack change was applied but the text system hasn't been swapped yet (Task 3).
    font_reload_pending: bool = false,
    font_reload_phase: FontReloadPhase = .idle,

    /// `path` null: the daemon's empty document. Either goes in slot 0. `cache_dir`: the remote
    /// images' disk cache (null disables it). `svg_font`: `$MDR_SVG_FONT`, read in `main` before
    /// any thread existed. `grammars`: DESIGN §11's search roots, likewise read in `main`.
    /// `config`: the config file (DESIGN §9, ADR-095), parsed before the worker: its keymap,
    /// zoom, wrap and remote-images switch are the startup defaults.
    fn init(session: *Session, io: std.Io, counting: *core.CountingAllocator, path: ?[]const u8, cache_dir: ?[]const u8, svg_font: ?[]const u8, grammars: GrammarPaths, config: *Config) Error!void {
        session.* = .{
            .counting = counting,
            .io = io,
            .text = undefined,
            .table = undefined,
            .list = undefined,
            .windows = undefined,
            .config = config,
            .svg_font = svg_font,
            .keymap = config.keymap,
            .startup_zoom = config.zoom,
            .startup_wrap = config.wrap,
            .markdown_only = config.markdown_only,
        };
        // `PATH` is read once (a few stats), never in the frame a link is followed.
        session.spawner = platform.xdg_open.Spawner.init(io);
        // Startup-only: the configured palettes and page geometry are copied into the session
        // (the config's arena and stack need not outlive `run`), and are never layout cache keys.
        const theme_palettes = config.themePalettes();
        session.palettes = .init(&theme_palettes);
        session.page_params = .{
            .width_px_max = config.layout.max_width_px,
            .padding_px = config.layout.padding_px,
            .padding_narrow_px = config.layout.padding_narrow_px,
            .narrow_width_px_max = config.layout.narrow_max_width_px,
            .width_px_min = config.layout.min_width_px,
        };
        if (path) |given| if (given.len > limits.ipc_path_bytes_max) {
            log.err("the path {s} is {d} bytes; the limit is {d}", .{ given, given.len, limits.ipc_path_bytes_max });
            return error.DocumentOpen;
        };
        const gpa = counting.allocator();
        session.images = images_mod.Store.init(io, cache_dir);
        session.images.remote.setEnabled(config.remote_images);
        var body_families: [limits.font_families_max][:0]const u8 = undefined;
        var mono_families: [limits.font_families_max][:0]const u8 = undefined;
        var emoji_families: [limits.font_families_max][:0]const u8 = undefined;
        var math_families: [limits.font_families_max][:0]const u8 = undefined;
        const families: fonts.Families = .{
            .body = familySlices(&config.fonts.body, &body_families, fonts.default_body_families[0..]),
            .mono = familySlices(&config.fonts.mono, &mono_families, fonts.default_mono_families[0..]),
            .emoji = familySlices(&config.fonts.emoji, &emoji_families, fonts.default_emoji_families[0..]),
            .math = familySlices(&config.fonts.math, &math_families, fonts.default_math_families[0..]),
        };
        session.text.initWith(families) catch |err| {
            log.err("cannot set up fonts: {t}", .{err});
            return error.FontsInit;
        };
        session.text_ready = true;
        errdefer {
            session.text.deinit();
            session.text_ready = false;
        }
        // SVG text (ADR-013): register one face before any worker can decode an SVG. The dev
        // shell pins DejaVu Sans in MDR_SVG_FONT; the text stack's body face is the fallback.
        const face_path = svg_font orelse session.text.set.face(fonts.FontSet.primaryId(.body, .regular)).path;
        _ = session.registerSvgFont(face_path);
        // Startup allocation: every slot reserved now (0.52 ms for 64, measured), none later.
        session.table = gpa.create(Table) catch return error.OutOfMemory;
        errdefer gpa.destroy(session.table);
        session.table.buffers = .{};
        var reserved: usize = 0;
        errdefer for (session.table.docs[0..reserved]) |*doc| doc.deinit();
        for (&session.table.docs) |*doc| {
            doc.init() catch return error.OutOfMemory;
            doc.content.setHighlighter(&session.highlighter);
            reserved += 1;
        }
        // Idempotent but not thread-safe (cmark's registry): here, before any worker exists.
        md.cmark.registerExtensions();
        // tree-sitter's allocator callbacks are process-global too: install them before the
        // workers that will enter their bounded arenas (M6, ADR-073).
        highlight.install();
        // The grammar search roots (DESIGN §11), read from the environment in `main`; queries and
        // the parser live here for the process. The span cache is shared with every worker (M6
        // task 3): a block highlighted at startup or by one worker is a hit for the others.
        session.grammar_search = highlight.grammar.Search.init(grammars.path, grammars.data, grammars.injected);
        session.highlight_cache = .init(io);
        session.highlighter = highlight.Highlighter.init(io, session.grammar_search, &session.highlight_cache) catch |err| {
            log.err("cannot set up syntax highlighting: {t}", .{err});
            return error.OutOfMemory;
        };
        errdefer session.highlighter.deinit();
        // Startup's own parse arena: the workers bring theirs.
        var parse_arena = core.BoundedArena.init(limits.parse_arena_bytes) catch return error.OutOfMemory;
        defer parse_arena.deinit();
        const first = &session.table.docs[0].content;
        // checkDocument already refused oversized files; the limit here covers a race with a writer.
        const loaded = if (path) |given| blk: {
            const claimed = session.table.buffers.claim(given, .empty).?; // An empty table.
            assert(claimed.id == 0);
            break :blk first.shown().loadFile(io, given, &parse_arena);
        } else first.shown().loadBytes(io, warm_up_markdown, &parse_arena);
        loaded catch |err| {
            log.err("cannot load {s}: {t}", .{ path orelse "the warm-up document", err });
            return switch (err) {
                error.DocumentOpen, error.DocumentRead => error.DocumentOpen,
                error.DocumentTooLarge => error.DocumentTooLarge,
                error.ArenaCapacity, error.ArenaReserveFailed, error.DocumentTooComplex, error.OutOfMemory => error.OutOfMemory,
            };
        };
        // The first version's image table (M5 task 1c): workers aren't running yet, so plan only
        // resolves sources and reuses cached bitmaps; `startLive` submits the misses.
        if (path) |given| _ = session.images.plan(first.shown(), null, given, session.image_scheme == .dark);
        session.list = try render.DrawList.init(gpa);
        errdefer session.list.deinit(gpa);
        // Startup allocation: every window's parts (≈ 131 KiB a slot, the search matches' arena
        // reserved as address space), none when a window opens.
        session.windows = gpa.create([limits.windows_max]Window) catch return error.OutOfMemory;
        errdefer gpa.destroy(session.windows);
        var windows_reserved: usize = 0;
        errdefer for (session.windows[0..windows_reserved]) |*win| win.release(gpa);
        for (session.windows, 0..) |*win, lane| {
            try win.reserve(@intCast(lane), gpa);
            windows_reserved += 1;
        }
        session.clipboard_arena = core.BoundedArena.init(limits.clipboard_bytes_max + 1 + 4096) catch return error.OutOfMemory;
        errdefer session.clipboard_arena.deinit();
        session.clipboard = session.clipboard_arena.allocSlice(u8, limits.clipboard_bytes_max + 1) catch return error.OutOfMemory;
    }

    fn deinit(session: *Session) void {
        // The server first (it wakes the UI), then the workers: a job in flight writes into a
        // document's back generation.
        if (session.server_running) session.server.stop();
        if (session.workers_running) session.workers.stop();
        if (session.watcher_running) session.watcher.stop();
        const gpa = session.counting.allocator();
        session.clipboard_arena.deinit();
        for (session.windows) |*win| win.release(gpa);
        gpa.destroy(session.windows);
        session.list.deinit(gpa);
        for (&session.table.docs) |*doc| doc.deinit();
        gpa.destroy(session.table);
        session.highlighter.deinit();
        session.images.deinit();
        if (session.text_ready) session.text.deinit();
        session.* = undefined;
    }

    fn slot(session: *Session, id: DocId) *Doc {
        return &session.table.docs[id];
    }

    fn content(session: *Session, id: DocId) *DocumentView {
        return &session.table.docs[id].content;
    }

    /// The status message when the caret is in a refused math expression's source (M7): the
    /// expression is drawn as its TeX in the caution colour, and this says why.
    fn mathErrorNote(session: *Session, win: *const Window) ?[]const u8 {
        const pos = win.state.view.caret.pos orelse return null;
        const view = session.viewIn(win);
        if (win.state.view.caret.layout_serial != view.layout_serial) return null;
        const kind = view.shownConst().document.mathErrorAt(pos.text, pos.byte) orelse return null;
        return switch (kind) {
            .parse => "E: math parse error (showing the TeX source)",
            .too_complex => "E: math expression too complex (showing the TeX source)",
        };
    }

    /// The status note when the caret is in a Mermaid fence drawn as its source: the type is
    /// unsupported, or the diagram could not be drawn.
    fn diagramNote(session: *Session, win: *const Window) ?[]const u8 {
        const pos = win.state.view.caret.pos orelse return null;
        const view = session.viewIn(win);
        if (win.state.view.caret.layout_serial != view.layout_serial) return null;
        const shown = view.shownConst();
        const kind = shown.document.diagramFallbackAt(&shown.doc, pos.text, pos.byte) orelse return null;
        return switch (kind) {
            .unsupported_type => "Mermaid: unsupported diagram type (showing the source)",
            .could_not_draw => "Mermaid: diagram could not be drawn (showing the source)",
        };
    }

    /// The document window `win` shows, with that window's layout lane selected (ADR-060): every
    /// read of its layout fields goes through here (or follows a `selectLane` of its own).
    fn viewIn(session: *Session, win: *const Window) *DocumentView {
        const view = session.content(win.state.view.doc);
        view.selectLane(win.lane);
        return view;
    }

    /// What the window title names: a slot's buffer number changes when it takes another file.
    fn titleKey(session: *const Session, id: DocId) TitleKey {
        const buffers = &session.table.buffers;
        return .{ .doc = id, .number = if (buffers.isUsed(id)) buffers.number(id) else 0 };
    }

    /// The daemon, after laying out the warm-up document: shows the empty one instead.
    fn showEmpty(session: *Session) Error!void {
        try session.loadEmptyDoc(0);
    }

    /// Loads and lays out the bufferless empty page in slot `id` (freed or freshly reset).
    fn loadEmptyDoc(session: *Session, id: DocId) Error!void {
        var parse_arena = core.BoundedArena.init(limits.parse_arena_bytes) catch return error.OutOfMemory;
        defer parse_arena.deinit();
        const empty = session.content(id);
        empty.back().loadBytes(session.io, "", &parse_arena) catch return error.OutOfMemory;
        _ = session.images.plan(empty.back(), null, "", session.image_scheme == .dark);
        _ = empty.showNext(&session.text, 0) catch return error.DocumentLayout;
    }

    /// A theme change re-resolves every loaded document's `<picture>` sources (M5 task 4): plan
    /// bumps `images.generation`, so the next layout stops reusing the blocks that show them.
    fn refreshImageScheme(session: *Session) void {
        const scheme = theme.resolve(session.mode, session.system_scheme);
        if (scheme == session.image_scheme) return;
        session.planImagesAt(scheme);
    }

    /// Plans every loaded document's images for `scheme` (`<picture>` picks its source, and a
    /// theme-only image becomes hidden or visible), before the first draw too:
    /// `--first-frame-and-exit` must not show the light source in dark mode. The plan is both
    /// target and previous, so unchanged images keep their generation number and a real change
    /// (a different source or the hidden bit) bumps it and stops the layout memo.
    fn planImagesAt(session: *Session, scheme: theme.Scheme) void {
        session.image_scheme = scheme;
        for (&session.table.docs, 0..) |*doc, index| {
            if (doc.deleting) continue;
            const target = doc.content.shown();
            if (!target.filled) continue;
            _ = session.images.plan(target, target, session.docPath(@intCast(index)), scheme == .dark);
            if (session.watcher_running) session.syncImageWatches(@intCast(index));
        }
    }

    /// `za`: toggles the `<details>` whose box holds the viewport's top (M5 task 4). The fold is
    /// kept with the document (`docs.Place.details`), so every view of it sees the change; its
    /// serial makes `ensureLayout` lay out again at the same width.
    fn toggleDetails(session: *Session, win: *Window) void {
        const state = &win.state;
        const id = state.view.doc;
        const view = session.viewIn(win);
        if (view.laid_width_px == 0) {
            state.command_error = error.NoDetails;
            return;
        }
        const generation = view.shownConst();
        const doc = &generation.doc;
        const document = &generation.document;
        const y_64 = state.view.scroll_64 - view.page.padding_64;
        // Vim's `za` folds at the cursor: with a caret, the innermost `<details>` above its text.
        var chosen: ?u32 = null;
        if (state.view.caret.pos) |pos| {
            if (pos.text < document.counts.texts and document.texts[pos.text].box != md.ir.none) {
                var at = document.boxes[document.texts[pos.text].box].block;
                while (at != md.ir.none and at != 0) : (at = doc.blocks.items(.parent)[at]) {
                    if (doc.blocks.items(.kind)[at] == .details) {
                        chosen = at;
                        break;
                    }
                }
            }
        }
        var chosen_depth: u16 = 0;
        if (chosen == null) {
            for (document.boxes[0..document.counts.boxes]) |box| {
                if (doc.blocks.items(.kind)[box.block] != .details) continue;
                var top = box.block;
                while (doc.blocks.items(.parent)[top] != 0 and doc.blocks.items(.parent)[top] != md.ir.none) {
                    top = doc.blocks.items(.parent)[top];
                }
                var root_top_64: ?i32 = null;
                for (document.laid[0..document.laid_count]) |entry| {
                    if (entry.block == top) {
                        root_top_64 = entry.top_64;
                        break;
                    }
                }
                const abs_top = (root_top_64 orelse continue) + box.y_64;
                if (y_64 >= abs_top and y_64 < abs_top + box.height_64 and box.depth >= chosen_depth) {
                    chosen = box.block;
                    chosen_depth = box.depth;
                }
            }
        }
        const block = chosen orelse {
            state.command_error = error.NoDetails;
            return;
        };
        const ordinal = doc.detailsOrdinal(block) orelse {
            state.command_error = error.NoDetails;
            return;
        };
        if (ordinal >= limits.details_max) {
            state.command_error = error.DetailsLimit;
            return;
        }
        const open = generation.document.details.isOpen(doc, block);
        session.slot(id).place.details.toggle(ordinal, !open);
        // `ensureLayout` compares the view's copy against the shown layout's serial; updating it
        // here also makes a direct layout call after the toggle see the new state.
        view.details = .{ .states = session.slot(id).place.details.states, .serial = session.slot(id).place.details.serial };
        state.dirty = true;
    }

    /// The document's path; empty for the daemon's empty document.
    fn docPath(session: *const Session, id: DocId) []const u8 {
        const buffers = &session.table.buffers;
        return if (buffers.isUsed(id)) buffers.path(id) else "";
    }

    /// The live-update threads: workers (required), the file watcher and the IPC server (best
    /// effort: without them saves or hand-offs aren't seen, the rest works).
    fn startLive(session: *Session, io: std.Io, instance: ?*const ipc.Instance) Error!void {
        assert(!session.workers_running and !session.watcher_running and !session.server_running);
        const waker = sdl.registerWake() catch return error.WorkersStart;
        session.workers.start(io, waker, .{ .grammars = session.grammar_search, .cache = &session.highlight_cache }) catch |err| {
            log.err("cannot start the worker threads: {t}", .{err});
            return error.WorkersStart;
        };
        session.workers_running = true;
        log.debug("{d} workers", .{session.workers.count});
        // The startup document's images: planned in `init`, decoded now that workers exist.
        session.fillImageJobs();
        if (instance) |serving| {
            if (session.server.start(io, serving, waker)) {
                session.server_running = true;
            } else |err| {
                log.warn("cannot start the IPC server ({t}): `mdr file.md` will start a second instance", .{err});
            }
        }
        session.watcher.start(waker) catch |err| {
            log.warn("cannot watch files ({t}): saves won't show until `:e`", .{err});
            return;
        };
        session.watcher_running = true;
        if (session.table.buffers.isUsed(0)) {
            session.watchDoc(0);
            session.syncImageWatches(0);
        }
        session.refreshConfigWatch();
    }

    fn watchDoc(session: *Session, id: DocId) void {
        assert(session.watcher_running);
        session.watcher.watch(id, session.docPath(id)) catch |err| {
            log.warn("cannot watch {s} ({t}): saves won't show until `:e`", .{ session.docPath(id), err });
        };
    }

    /// What a `.wake` asks of a window (`Window.wake`).
    const Wake = struct {
        redraw: bool = false,
        /// What the status line says of the document changed (`statusNotes`).
        status: bool = false,
        /// An OPEN arrived for it: map it if it is hidden (the daemon's).
        show: bool = false,
        /// An OPEN or FOCUS asked for focus.
        raise: bool = false,
        /// A CURSOR arrived for the document it shows.
        cursor: bool = false,
    };

    /// What `onWake` compares before and after, per window.
    const Before = struct { notes: StatusNotes, gone: u64, doc: DocId, scroll_64: i32 };

    /// After a `.wake`: IPC requests and the watcher's events first (they may request reloads),
    /// then the workers' results. A new version shown moves the views (scroll anchoring, then
    /// cursor sync); a document opened and now loaded replaces the one its window shows
    /// (`showDoc`). Each open window's `wake` says what that asks of it.
    fn onWake(session: *Session) void {
        var before: [limits.windows_max]Before = undefined;
        var open = session.slots.iterator();
        while (open.next()) |lane| {
            const win = &session.windows[lane];
            win.wake = .{};
            const view = &win.state.view;
            before[lane] = .{ .notes = session.statusNotes(win, view.doc), .gone = session.tabsGone(win), .doc = view.doc, .scroll_64 = view.scroll_64 };
        }
        if (session.server_running) {
            while (session.server.popRequest()) |request| session.onRequest(&request);
        }
        if (session.watcher_running) session.watcher.drain(session);
        session.drainResults();
        session.drainImageResults();
        if (session.image_watch_changed) {
            session.image_watch_changed = false;
            session.fillImageJobs();
        }
        // Glyphs back from the workers (M3 task 7b). Only a frame waiting for some is drawn again
        // (ones that came back undone or found the page full are met again by it); a complete
        // frame doesn't change when prefetched glyphs arrive.
        const accepted = if (session.workers_running) session.workers.acceptRasters(&session.text.glyphs, session.text.epoch) else null;
        open = session.slots.iterator();
        while (open.next()) |lane| {
            const win = &session.windows[lane];
            const wake = &win.wake;
            if (accepted) |glyphs| if (glyphs.inserted + glyphs.full + glyphs.undone > 0 and win.shortfall.glyphs_waiting > 0) {
                wake.redraw = true;
            };
            const view = &win.state.view;
            if (wake.redraw or wake.cursor) session.followCursor(win);
            const was = before[lane];
            // Another document shown starts still (`showDoc`); the same one's scroll was moved.
            if (view.doc == was.doc) win.state.scrollShifted(view.scroll_64 - was.scroll_64);
            wake.redraw = wake.redraw or view.scroll_64 != was.scroll_64 or view.doc != was.doc or session.tabsGone(win) != was.gone;
            wake.status = view.doc != was.doc or !std.meta.eql(was.notes, session.statusNotes(win, view.doc));
        }
        // A font-stack reload advances after the finished raster jobs were accepted, so the
        // pending swap sees `rastersIdle` and any new parse that started during the wake.
        session.advanceFontReload();
    }

    /// Cursor sync (`cursor_sync.zig`): moves the window's view so nvim's cursor line in the
    /// shown document is in view, in the version shown (which may trail the buffer by one parse;
    /// the next swap corrects it).
    fn followCursor(session: *Session, win: *Window) void {
        const view = &win.state.view;
        const line = session.slot(view.doc).cursor_line orelse return;
        const shown = session.viewIn(win);
        if (shown.laid_width_px == 0) return; // Not laid out yet: the first frame shows the top.
        const generation = shown.shownConst();
        const view_height_64: i32 = @intCast(@as(u64, win.state.viewSize().height_px) * 64);
        view.scroll_64 = cursor_sync.keepVisible(&generation.document, &generation.doc, generation.source, line, shown.page.padding_64, view.scroll_64, view_height_64);
    }

    /// Where an OPEN or FOCUS goes (`routing.zig`, §17 `open_routing`: Vim's `:drop`), from what
    /// every open window's tabs show. 2 KiB of document ids on the stack, ≤ 16 × 64 compared.
    fn route(session: *const Session, open: routing.Open) routing.Route {
        var docs_buffer: [windows_mod.slots_max][limits.tabs_per_window_max]DocId = undefined;
        var tabs: [windows_mod.slots_max]routing.WindowTabs = undefined;
        var slots = session.slots.iterator();
        while (slots.next()) |lane| {
            const win = &session.windows[lane];
            const window_tabs = &win.state.tabs;
            for (0..window_tabs.len) |index| docs_buffer[lane][index] = window_tabs.viewAt(&win.state.view, @intCast(index)).doc;
            tabs[lane] = .{ .docs = docs_buffer[lane][0..window_tabs.len], .active = window_tabs.active, .pending = win.pending_show, .mapped = win.mapped };
        }
        return routing.route(&session.slots, &tabs, open);
    }

    /// The window of a routed tab, that tab made active, mapped if it is hidden (a daemon's) and
    /// raised if the request asked.
    fn routedTab(session: *Session, tab: routing.Tab, raise: bool) *Window {
        const win = &session.windows[tab.slot];
        session.gotoTab(win, tab.index);
        win.wake.show = true;
        if (raise) win.wake.raise = true;
        return win;
    }

    /// One request from another process (policy, ADR-041, ADR-042, ADR-058 and ADR-097). An OPEN
    /// shows its file in the routed window's view (opening it first if it isn't in the table) and
    /// reloads it unless nvim streams it. FOCUS shows its document and raises that window. BUFFER,
    /// CURSOR, CLOSE and BDELETE apply to their document, shown or hidden; a request for a file
    /// that isn't open is ignored. QUIT ends the process like `:qa`.
    fn onRequest(session: *Session, request: *const ipc.Request) void {
        if (request.kind == .quit) {
            log.info(":qa from IPC: ending the process", .{});
            session.quit_requested = true;
            return;
        }
        const path = request.path();
        if (request.kind == .open and session.markdown_only and !allowedMarkdownPath(path)) {
            log.warn("refused OPEN of {s}: markdown_only accepts .md, .markdown and .txt", .{path});
            return;
        }
        const found = session.table.buffers.find(path);
        if (request.kind != .open) {
            const id = found orelse {
                if (request.kind != .cursor) log.debug("{t} of {s}, which isn't open: ignored", .{ request.kind, path });
                return;
            };
            const target = session.slot(id);
            switch (request.kind) {
                .focus => {
                    const routed = session.route(.{ .doc = id, .focus = true });
                    session.showWhenLoaded(session.routedTab(routed.target.tab, routed.raise), id);
                },
                .buffer => session.onBuffer(id, request),
                .cursor => {
                    target.cursor_line = request.line;
                    var open = session.slots.iterator();
                    while (open.next()) |lane| {
                        const win = &session.windows[lane];
                        if (id == win.state.view.doc) win.wake.cursor = true;
                    }
                },
                .close => if (target.buffer != null) {
                    // Back to the file: a CLOSE with unsaved edits shows the disk's text again.
                    log.info("{s}: nvim let go of its buffer, showing the file", .{path});
                    target.buffer = null;
                    target.buffer_dirty = false;
                    session.requestReload(id);
                },
                .bdelete => {
                    log.info("{s}: nvim deleted its buffer, deleting it", .{path});
                    session.deleteBuffer(id);
                },
                .open, .quit => unreachable, // Handled above.
            }
            return;
        }
        var routed = session.route(.{ .doc = found, .focus = request.flags.focus, .new_window = request.flags.new_window });
        if (routed.target == .new_window and session.window_request != null) {
            log.info("{s}: a second window asked for in one batch, it shows in an open one", .{path});
            routed = session.route(.{ .doc = found, .focus = request.flags.focus });
        }
        // The new window is opened by the loop (it needs the GPU); its notes go to the last focused.
        const win = switch (routed.target) {
            .tab => |tab| session.routedTab(tab, routed.raise),
            .new_window => &session.windows[session.slots.lastFocused().?],
        };
        const id = found orelse session.openDoc(win, path) orelse return;
        const target = session.slot(id);
        target.opened_at = std.Io.Timestamp.now(session.io, .awake);
        target.pending_stamp = .{ .origin = .open, .received_ns = request.received_ns };
        // nvim OPENs on every BufEnter: while its buffer streams, the buffer stays the source (a
        // reload from disk would drop unsaved edits).
        if (target.buffer == null) session.requestReload(id);
        switch (routed.target) {
            .tab => session.showWhenLoaded(win, id),
            .new_window => session.window_request = .{ .origin = win.lane, .open_doc = id },
        }
    }

    /// A BUFFER of document `id`: its text wins from now on (DESIGN §8). The same text again (nvim
    /// sends one after `:w`) is not parsed again.
    fn onBuffer(session: *Session, id: DocId, request: *const ipc.Request) void {
        const target = session.slot(id);
        const ticket = request.ticket;
        if (target.buffer) |current| {
            if (current.slot == ticket.slot and current.serial == ticket.serial and current.hash == ticket.hash) return;
        }
        if (target.buffer == null) log.info("{s}: following nvim's buffer", .{session.docPath(id)});
        target.buffer = .{ .slot = ticket.slot, .serial = ticket.serial, .hash = ticket.hash };
        target.buffer_dirty = true;
        target.pending_stamp = .{ .origin = .buffer, .tick = request.tick, .received_ns = request.received_ns };
        session.requestReload(id);
    }

    /// No document waits to be shown, and the shown one has no job running (the window's first
    /// frame after an OPEN waits for this).
    fn openSettled(session: *const Session, win: *const Window) bool {
        return win.pending_show == null and !session.scheduler.inFlight(win.state.view.doc);
    }

    /// After window `win` presented a frame: the OPEN that asked for the file it shows is served.
    fn notePresented(session: *Session, win: *const Window) void {
        const id = win.state.view.doc;
        const shown = session.slot(id);
        const opened_at = shown.opened_at orelse return;
        if (win.pending_show != null or session.scheduler.inFlight(id)) return;
        log.info("{s} shown {d:.2} ms after its OPEN", .{ session.docPath(id), Phases.milliseconds(opened_at, std.Io.Timestamp.now(session.io, .awake)) });
        shown.opened_at = null;
    }

    /// A slot for `path` (absolute, resolved, not in the table), watched, its first parse not yet
    /// requested. A full table unloads the least recently shown hidden document (the user's
    /// choice, ADR-058) and says so; null when every slot is shown or loading (said too).
    fn openDoc(session: *Session, win: *Window, path: []const u8) ?DocId {
        var pinned: docs.Pinned = .empty;
        // Nothing a tab of any window shows is unloaded (§17 `buffers_full`), parked tabs included.
        var open = session.slots.iterator();
        while (open.next()) |lane| {
            const shown = &session.windows[lane];
            pinned.set(shown.state.view.doc);
            for (shown.state.tabs.parkedConst()) |parked| for (parked) |tab| pinned.set(tab.doc);
            if (shown.pending_show) |pending| pinned.set(pending);
        }
        for (0..limits.docs_max) |id| {
            const doc_id: DocId = @intCast(id);
            if (session.scheduler.inFlight(doc_id)) pinned.set(doc_id);
            // Image jobs read their generation's IR: neither generation may be reset under them.
            const doc_view = &session.slot(doc_id).content;
            if (doc_view.shownConst().image_jobs + doc_view.back().image_jobs > 0) pinned.set(doc_id);
        }
        const buffers = &session.table.buffers;
        // A free slot may still hold the daemon's empty document, shown: pinned too.
        const claimed = buffers.claim(path, pinned) orelse {
            log.warn("cannot open {s}: all {d} documents are shown or loading", .{ path, limits.docs_max });
            win.setBufferNote(.withText(.table_full, 0, path));
            return null;
        };
        const id = claimed.id;
        if (claimed.evicted) |evicted| {
            const old_path = buffers.evictedPath(id, evicted.path_len);
            log.info("unloading buffer {d} ({s}) to open {s}: {d} documents is the limit", .{ evicted.number, old_path, path, limits.docs_max });
            win.setBufferNote(.withText(.evicted, evicted.number, old_path));
            if (session.watcher_running) session.watcher.unwatch(id);
            var windows = session.slots.iterator();
            while (windows.next()) |lane| {
                if (session.windows[lane].alternate == id) session.windows[lane].alternate = null;
                forgetJumps(&session.windows[lane], id);
            }
        }
        assert(!session.scheduler.inFlight(id));
        session.slot(id).reset();
        if (session.watcher_running) session.watchDoc(id);
        return id;
    }

    /// Shows document `id` in the window's view now if a version of it is loaded, else once its
    /// first job finishes (`drainResults`); the view keeps what it shows until then.
    fn showWhenLoaded(session: *Session, win: *Window, id: DocId) void {
        if (session.slot(id).loaded()) return session.showDoc(win, id);
        win.pending_show = id;
    }

    /// The window's view leaves its document for `id` (loaded): the scroll and h-scroll offsets
    /// stay with the document left (`docs.Place`, the user's choice: going back lands there), and
    /// `id`'s come back. Hints, caret and visual mode end (they belong to the layout left).
    fn showDoc(session: *Session, win: *Window, id: DocId) void {
        assert(session.slot(id).loaded());
        win.pending_show = null;
        const view = &win.state.view;
        if (id == view.doc) return;
        win.leaveView();
        session.parkPlace(win, view);
        if (session.table.buffers.isUsed(view.doc)) win.alternate = view.doc;
        const back = session.slot(id).place;
        const jumps = view.jumps; // The tab's, not the document's (3.2 KB).
        view.* = .{ .doc = id, .scroll_64 = back.scroll_64, .hscroll = back.hscroll, .pan = back.pan };
        view.jumps = jumps;
        session.convertArrived(win, back.lane);
        session.enteredView(win);
        log.debug("showing {s}", .{session.docPath(id)});
    }

    /// The view's scroll was measured in lane `from` (a place left in another window, `:win`'s
    /// copy of a view): it moves to the same block in this window's lane, laid out now at the
    /// window's size (the next frame needs that layout anyway). Without a layout in `from` (its
    /// window closed) the scroll stays as it is, clamped by the next frame.
    fn convertArrived(session: *Session, win: *Window, from: document_view.Lane) void {
        if (from == win.lane) return;
        const state = &win.state;
        if (state.size.isEmpty()) return;
        const view = session.viewIn(win);
        view.details = .{ .states = session.slot(state.view.doc).place.details.states, .serial = session.slot(state.view.doc).place.details.serial };
        // A failure is the next frame's to report (it lays out the same width and scale).
        const page = layout_page.initWith(state.size.width_px, state.layoutScale(), session.page_params);
        const focus: LayoutDocument.Focus = .{
            .top_64 = state.view.scroll_64 - page.padding_64,
            .height_64 = @as(i32, @intCast(state.viewSize().height_px)) * 64,
        };
        _ = view.ensureLayoutAt(&session.text, state.size.width_px, state.layoutScale(), focus, state.wrap_code, session.page_params) catch return;
        if (view.convertScroll(from, win.lane, state.view.scroll_64)) |scroll_64| {
            state.view.scroll_64 = scroll_64;
        } else log.debug("lane {d} has no layout of {s} any more: the scroll stays", .{ from, session.docPath(state.view.doc) });
    }

    /// Vim's last position per buffer (ADR-058): where `view` leaves its document (after
    /// `leaveView`: no animation runs).
    fn parkPlace(session: *Session, win: *const Window, view: *const View) void {
        assert(!view.smooth.active);
        var place: docs.Place = .{ .scroll_64 = view.scroll_64, .hscroll = view.hscroll, .pan = view.pan, .lane = win.lane };
        place.hscroll.focused = null;
        place.pan.focused = false;
        session.slot(view.doc).place = place;
    }

    /// The window's view shows something else now (`leaveView` ran): the search's current match
    /// and the published selection were the old one's.
    fn enteredView(session: *Session, win: *Window) void {
        const id = win.state.view.doc;
        if (session.table.buffers.isUsed(id)) session.table.buffers.noteShown(id);
        win.search_note = .none;
        win.search.current = null; // An index into the matches of the document left.
        win.primary_published = null;
        win.state.dirty = true;
        win.state.status_dirty = true;
        session.releaseUnused(win);
    }

    /// The layouts this window's lane keeps of documents it no longer shows (ADR-060): released,
    /// unless the document's place was left in this lane (going back converts through it) or the
    /// window waits for it. 64 documents × the window's tabs: a command, not a frame.
    fn releaseUnused(session: *Session, win: *const Window) void {
        for (0..limits.docs_max) |index| {
            const id: DocId = @intCast(index);
            const view = session.content(id);
            if (view.laneStateOf(win.lane).laid_width_px == 0) continue;
            if (tabShowing(win, id) != null or win.pending_show == id) continue;
            if (session.slot(id).place.lane == win.lane) continue;
            view.releaseLane(win.lane);
        }
    }

    /// `{n}gt`, `gt`, `gT`: tab `index` becomes active (Vim's rules in `tabs.zig`).
    fn gotoTab(session: *Session, win: *Window, index: u32) void {
        if (index == win.state.tabs.active) return;
        win.leaveView();
        win.state.tabs.goto(&win.state.view, index);
        session.enteredView(win);
        log.debug("tab {d} of {d}: {s}", .{ index + 1, win.state.tabs.len, session.docPath(win.state.view.doc) });
    }

    /// `:tabnew [path]`: a tab right after the current one, showing the same document where the
    /// view stands (Vim's `:tab split`), then `path` in it as `:e` would. A path that can't be
    /// opened closes the tab again (the status line says why).
    fn newTab(session: *Session, win: *Window, argument: []const u8, home: ?[]const u8) void {
        win.leaveView();
        // Vim's `:tab split` copies the window's jumplist too.
        var copy: View = .{ .doc = win.state.view.doc, .scroll_64 = win.state.view.scroll_64, .hscroll = win.state.view.hscroll, .pan = win.state.view.pan, .jumps = win.state.view.jumps };
        copy.hscroll.focused = null;
        copy.pan.focused = false;
        win.state.tabs.open(&win.state.view, copy) catch |err| switch (err) {
            error.TabsFull => {
                log.warn(":tabnew: {d} tabs is the limit", .{limits.tabs_per_window_max});
                return win.setBufferNote(.withText(.tabs_full, 0, ""));
            },
        };
        session.enteredView(win);
        if (argument.len > 0 and !session.edit(win, argument, home)) {
            // Back where `:tabnew` was typed: closing would hand over to its right neighbour.
            const from = win.state.tabs.active - 1;
            const closed = session.closeTab(win);
            assert(closed); // Two tabs at least: the one opened and its origin.
            session.gotoTab(win, from);
        }
    }

    /// `q`, `:q`: closes the active tab, its document stays loaded (a hidden buffer once no tab
    /// shows it) and keeps where the tab left it; the tab on its right, or the new last one, becomes
    /// active. The last tab closes the window, as its close button does (`closeRequested`).
    /// Returns whether a tab closed.
    fn closeTab(session: *Session, win: *Window) bool {
        if (win.state.tabs.len == 1) {
            log.info("the last tab closed: closing the window", .{});
            win.state.close = true;
            return false;
        }
        win.leaveView();
        const closed = win.state.tabs.close(&win.state.view);
        session.parkPlace(win, &closed);
        if (win.pending_show) |pending| log.debug("{s} will show in the tab that is active when it loads", .{session.docPath(pending)});
        session.enteredView(win);
        return true;
    }

    /// A tab showing document `id`: one of `win` first, else of another window; null: none.
    fn showing(session: *Session, win: *const Window, id: DocId) ?struct { view: *const View, lane: document_view.Lane } {
        if (tabShowing(win, id)) |view| return .{ .view = view, .lane = win.lane };
        var open = session.slots.iterator();
        while (open.next()) |lane| {
            if (tabShowing(&session.windows[lane], id)) |view| return .{ .view = view, .lane = @intCast(lane) };
        }
        return null;
    }

    /// Document `id` is shown by some tab of the window; its view, or null.
    fn tabShowing(win: *const Window, id: DocId) ?*const View {
        if (win.state.view.doc == id) return &win.state.view;
        for (win.state.tabs.parkedConst()) |parked| for (parked) |*tab| {
            if (tab.doc == id) return tab;
        };
        return null;
    }

    /// `:e {path}`, `:b {n|name}`, `:bn`, `:bp`, `:ls` against the document table (DESIGN §9,
    /// ADR-058), with Vim's messages when they find nothing; the tab commands (M4 task 5c).
    fn runViewCommand(session: *Session, win: *Window, request: FrameState.ViewRequest, home: ?[]const u8) void {
        const buffers = &session.table.buffers;
        const argument = win.state.requestArgument();
        switch (request) {
            .edit => _ = session.edit(win, argument, home),
            .number => |number| if (buffers.byNumber(number)) |id| {
                session.switchTo(win, id);
            } else win.setBufferNote(.withText(.no_buffer, number, "")),
            .name => switch (buffers.match(argument)) {
                .one => |id| session.switchTo(win, id),
                .none => win.setBufferNote(.withText(.no_match, 0, argument)),
                .many => win.setBufferNote(.withText(.many_matches, 0, argument)),
            },
            .bdelete => |which| switch (which) {
                .current => {
                    const id = win.state.view.doc;
                    if (!buffers.isUsed(id)) win.setBufferNote(.withText(.no_buffers, 0, "")) else session.deleteBuffer(id);
                },
                .number => |number| if (buffers.byNumber(number)) |id| session.deleteBuffer(id) else win.setBufferNote(.withText(.no_buffer, number, "")),
                .name => switch (buffers.match(argument)) {
                    .one => |id| session.deleteBuffer(id),
                    .none => win.setBufferNote(.withText(.no_match, 0, argument)),
                    .many => win.setBufferNote(.withText(.many_matches, 0, argument)),
                },
            },
            .step => |steps| {
                const from = win.state.view.doc;
                // The daemon's empty document has no number: `:bn` goes to the first buffer.
                const to = if (!buffers.isUsed(from)) buffers.first() else if (steps == 0) from else buffers.step(from, steps);
                if (to) |id| session.switchTo(win, id) else win.setBufferNote(.withText(.no_buffers, 0, ""));
            },
            .list => session.openListing(win, home),
            .list_marks => session.openMarks(win),
            .tab_new => session.newTab(win, argument, home),
            .tab_goto => |n| session.gotoTab(win, tabs_mod.gotoIndex(n, win.state.tabs.len)),
            .tab_step => |steps| session.gotoTab(win, tabs_mod.stepIndex(win.state.tabs.active, win.state.tabs.len, steps)),
            .close => |count| for (0..count) |_| {
                if (!session.closeTab(win)) break;
            },
            .window_new => session.requestWindow(win, argument, home),
            .quit_all => {
                log.info(":qa: ending the process", .{});
                session.quit_requested = true;
            },
        }
    }

    /// `:b`, `:bn`, `:bp`: another document is a jump (Vim's), then shown as `showWhenLoaded`.
    fn switchTo(session: *Session, win: *Window, id: DocId) void {
        if (id != win.state.view.doc) session.markJump(win);
        session.showWhenLoaded(win, id);
    }

    /// `:win [path]`: the path is resolved now, in this window (a bad one is refused here, as
    /// `:e` refuses it); the loop opens the window, which needs the GPU (`openWindowFor`).
    fn requestWindow(session: *Session, win: *Window, argument: []const u8, home: ?[]const u8) void {
        if (session.slots.count() == limits.windows_max) {
            log.warn(":win: {d} windows is the limit", .{limits.windows_max});
            return win.setBufferNote(.withText(.windows_full, 0, ""));
        }
        var request: WindowRequest = .{ .origin = win.lane };
        if (argument.len > 0) {
            var resolved_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const resolved = session.resolveEdit(win, argument, home, &resolved_buffer) orelse return;
            @memcpy(request.path_buffer[0..resolved.len], resolved);
            request.path_len = @intCast(resolved.len);
        }
        if (session.window_request != null) log.warn(":win twice in one batch of keys: the second one opens", .{});
        session.window_request = request;
    }

    /// `:ls`: a snapshot of the buffer table in number order (ADR-097), opened as an interactive
    /// overlay with the same keys as `gO`; Enter switches buffers. With no buffers, E85.
    fn openListing(session: *Session, win: *Window, home: ?[]const u8) void {
        const buffers = &session.table.buffers;
        var entries: [limits.docs_max]buffers_list_mod.Entry = undefined;
        var count: usize = 0;
        for (0..limits.docs_max) |index| {
            const id: DocId = @intCast(index);
            if (!buffers.isUsed(id)) continue;
            // Shown by a tab of this window, else of another (Vim's `a`: in some window), else
            // hidden: its line where it was left. Each scroll in the lane it was measured in.
            const shown = session.showing(win, id);
            const place = &session.slot(id).place;
            const line = if (shown) |at| session.topLine(id, at.lane, at.view.scroll_64) else session.topLine(id, place.lane, place.scroll_64);
            var entry: buffers_list_mod.Entry = .{
                .doc = id,
                .number = buffers.number(id),
                .current = id == win.state.view.doc,
                .visible = shown != null,
                .alternate = win.alternate == id,
                .line = line,
            };
            const name = status_mod.displayName(buffers.path(id), home, &entry.name);
            entry.name_len = @intCast(name.len);
            entries[count] = entry;
            count += 1;
        }
        if (count == 0) return win.setBufferNote(.withText(.no_buffers, 0, ""));
        std.mem.sortUnstable(buffers_list_mod.Entry, entries[0..count], {}, struct {
            fn lessThan(_: void, a: buffers_list_mod.Entry, b: buffers_list_mod.Entry) bool {
                return a.number < b.number;
            }
        }.lessThan);
        win.listing_open = false; // One overlay at a time; the outline is modal while open.
        win.buffer_list.openOn(entries[0..count], buffers.version);
        win.buffer_list_rows_dirty = true;
        win.state.vim.enter(.listing);
        win.state.dirty = true;
        win.state.status_dirty = true;
        log.debug(":ls: {d} buffers", .{count});
    }

    /// `:marks` (M4 task 7, the user's choice of look): the view's marks as Vim's rows, over the
    /// page until the next key (the same `:ls` overlay). A mark in another document shows its
    /// path (its source line would be another file's).
    fn openMarks(session: *Session, win: *Window) void {
        var entries: [limits.marks_max]status_mod.MarkEntry = undefined;
        var count: usize = 0;
        for (0..limits.marks_max) |index| {
            const mark = win.state.view.marks.entries[index] orelse continue;
            if (!session.table.buffers.isUsed(mark.doc)) continue;
            const generation = session.content(mark.doc).shownConst();
            const line = if (generation.filled) lineOf(generation.doc.line_starts.items, mark.anchor.src_start) else 1;
            var text: []const u8 = session.table.buffers.path(mark.doc);
            if (mark.doc == win.state.view.doc and generation.filled) {
                const starts = generation.doc.line_starts.items;
                const start = starts[line - 1];
                const end = if (line < starts.len) starts[line] else generation.doc.source.len;
                const snippet = std.mem.trim(u8, generation.doc.source[start..end], " \t\r");
                if (snippet.len > 0) text = snippet;
            }
            entries[count] = .{ .letter = @intCast('a' + index), .line = line, .text = text };
            count += 1;
        }
        if (count == 0) return win.setHintNote(.{ .kind = .no_marks });
        var out: std.Io.Writer = .fixed(&win.listing.text_buffer);
        status_mod.composeMarks(&out, entries[0..count]) catch unreachable; // Sized for `marks_max` rows.
        win.listing.setComposed(out.buffered().len);
        win.listing_open = true;
        win.listing_keys = win.state.keys_run;
        win.state.status_dirty = true;
        log.debug(":marks: {d} mark(s)", .{count});
    }

    /// The source line of the block at the top of a view at `scroll_64` (`:ls`'s `line N`); 1 when
    /// the document isn't laid out.
    fn topLine(session: *Session, id: DocId, lane: document_view.Lane, scroll_64: i32) u32 {
        const view = session.content(id);
        view.selectLane(lane);
        if (view.laid_width_px == 0) return 1;
        const generation = view.shownConst();
        const anchor = scroll_anchor.capture(&generation.document, &generation.doc, scroll_64 - view.page.padding_64, false) orelse return 1;
        return lineOf(generation.doc.line_starts.items, anchor.src_start);
    }

    /// The overlay rows for the next frame (null: none, or not shaped): `gO`'s outline while it is
    /// open, else `:ls`'s interactive buffer list, else static `:marks` rows while shown.
    fn listingRows(session: *Session, win: *Window) ?*const layout_status.Listing {
        if (win.outline.isOpen()) {
            if (win.outline_rows_dirty) {
                var out: std.Io.Writer = .fixed(&win.listing.text_buffer);
                win.outline.compose(&out) catch unreachable; // ≤ `outline_entries_max` rows.
                win.listing.setComposed(out.buffered().len);
                win.outline_rows_dirty = false;
            }
            return win.listing.update(session.text.pipeline(), win.state.size.width_px, win.state.scale);
        }
        if (win.buffer_list.isOpen()) {
            if (win.buffer_list_rows_dirty) {
                var out: std.Io.Writer = .fixed(&win.listing.text_buffer);
                win.buffer_list.compose(&out) catch unreachable; // Sized for `docs_max` rows.
                win.listing.setComposed(out.buffered().len);
                win.buffer_list_rows_dirty = false;
            }
            return win.listing.update(session.text.pipeline(), win.state.size.width_px, win.state.scale);
        }
        if (!win.listing_open) return null;
        return win.listing.update(session.text.pipeline(), win.state.size.width_px, win.state.scale);
    }

    /// `:e {path}` (`editPath`), resolved as the command line's paths are (absolute, symlinks
    /// resolved) and refused unless it's a file within `limits.doc_bytes_max`: an open one is
    /// shown, another opened and shown once loaded. A realpath and a stat on the UI thread: a typed
    /// command, a few µs, never in the frame loop. False: refused now (the status line says why);
    /// a file that turns out unreadable is dropped later (`dropUnloaded`).
    fn edit(session: *Session, win: *Window, argument: []const u8, home: ?[]const u8) bool {
        var resolved_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const resolved = session.resolveEdit(win, argument, home, &resolved_buffer) orelse return false;
        if (session.table.buffers.find(resolved) != win.state.view.doc) session.markJump(win);
        return session.showPath(win, resolved) != null;
    }

    /// `:e`'s and `:win`'s argument as an absolute, resolved path in `resolved_buffer` (≤
    /// `limits.ipc_path_bytes_max` bytes); null: refused, the status line of `win` says why.
    fn resolveEdit(session: *Session, win: *Window, argument: []const u8, home: ?[]const u8, resolved_buffer: *[std.fs.max_path_bytes]u8) ?[]const u8 {
        assert(argument.len > 0); // `:e` alone is `.reload`.
        var joined: [limits.ipc_path_bytes_max]u8 = undefined;
        const path = editPath(&joined, argument, session.docPath(win.state.view.doc), home) orelse {
            log.warn(":e {s}: the path is over {d} bytes", .{ argument, limits.ipc_path_bytes_max });
            win.setBufferNote(.withText(.cannot_open, 0, argument));
            return null;
        };
        return session.resolveExisting(win, path, argument, resolved_buffer);
    }

    /// `path` (absolute or from the working directory) resolved, if it is a document mdr opens;
    /// null: refused, the status line of `win` says why, naming `argument` (what was typed or
    /// linked).
    fn resolveExisting(session: *Session, win: *Window, path: []const u8, argument: []const u8, resolved_buffer: *[std.fs.max_path_bytes]u8) ?[]const u8 {
        const resolved = resolved: {
            checkDocument(session.io, path, session.markdown_only) catch break :resolved null; // Logs why.
            const len = std.Io.Dir.cwd().realPathFile(session.io, path, resolved_buffer) catch |err| {
                log.warn("cannot resolve {s}: {t}", .{ path, err });
                break :resolved null;
            };
            if (len > limits.ipc_path_bytes_max) {
                log.warn("{s} resolves to a path of {d} bytes; the limit is {d}", .{ path, len, limits.ipc_path_bytes_max });
                break :resolved null;
            }
            break :resolved resolved_buffer[0..len];
        } orelse {
            win.setBufferNote(.withText(.cannot_open, 0, argument));
            return null;
        };
        assert(resolved.len <= limits.ipc_path_bytes_max);
        return resolved;
    }

    /// Removes tabs showing `id` in `win` while at least one tab remains; a sole remaining view
    /// showing it switches to the fallback buffer when there is one (else it becomes the empty page
    /// when the slot is released).
    fn closeTabsShowing(session: *Session, win: *Window, id: DocId) void {
        const tabs = &win.state.tabs;
        while (tabs.len > 1) {
            var found: ?u32 = null;
            var index: u32 = 0;
            while (index < tabs.len) : (index += 1) {
                if (tabs.viewAt(&win.state.view, index).doc == id) {
                    found = index;
                    break;
                }
            }
            const at = found orelse break;
            if (at == tabs.active) {
                _ = session.closeTab(win);
            } else {
                _ = tabs.remove(&win.state.view, at);
                win.state.dirty = true;
                win.state.status_dirty = true;
            }
        }
        if (win.state.view.doc != id) return;
        if (session.table.buffers.fallback(id, win.alternate)) |other| session.showWhenLoaded(win, other);
    }

    /// `:bd`: deletes buffer `id` (caller checked it is used). Tabs showing it close while at
    /// least one remains; a sole-tab view switches to the alternate/lowest other buffer, or waits
    /// for the empty page when none is left. The slot is released once no parse/image job runs.
    fn deleteBuffer(session: *Session, id: DocId) void {
        const buffers = &session.table.buffers;
        assert(buffers.isUsed(id));
        const target = session.slot(id);
        assert(!target.deleting);
        log.info("deleting buffer {d} ({s})", .{ buffers.number(id), buffers.path(id) });
        var open = session.slots.iterator();
        while (open.next()) |lane| session.closeTabsShowing(&session.windows[lane], id);
        open = session.slots.iterator();
        while (open.next()) |lane| {
            const win = &session.windows[lane];
            if (win.pending_show == id) win.pending_show = null;
            if (win.pending_jump) |pending| {
                if (pending.doc == id) win.pending_jump = null;
            }
            if (win.alternate == id) win.alternate = null;
            forgetJumps(win, id);
            win.state.view.marks.forget(id);
            for (win.state.tabs.parked()) |parked| for (parked) |*tab| tab.marks.forget(id);
        }
        session.scheduler.cancelPending(id);
        if (session.watcher_running) session.watcher.unwatch(id);
        target.buffer = null;
        target.buffer_dirty = false;
        target.job_buffer = null;
        target.cursor_line = null;
        target.pending_stamp = null;
        target.deferred_epoch = null;
        target.reload_blocked = false;
        buffers.release(id);
        target.deleting = true;
        session.finishDeleteIfIdle(id);
    }

    /// Releases a deleted buffer's slot once its parse/reload and image jobs have finished. A
    /// window still showing it (the last buffer) is reset to the bufferless empty page.
    fn finishDeleteIfIdle(session: *Session, id: DocId) void {
        const target = session.slot(id);
        if (!target.deleting) return;
        const image_jobs = target.content.shownConst().image_jobs + target.content.back().image_jobs;
        if (!deleteReady(target.deleting, session.scheduler.inFlight(id), image_jobs)) return;
        assert(!session.table.buffers.isUsed(id));
        target.reset();
        var show_empty = false;
        var open = session.slots.iterator();
        while (open.next()) |lane| {
            const win = &session.windows[lane];
            if (win.state.view.doc != id) continue;
            show_empty = true;
            win.leaveView();
            win.state.view = .{ .doc = id };
            win.alternate = null;
            session.enteredView(win);
        }
        if (show_empty) session.loadEmptyDoc(id) catch |err| {
            log.err("cannot load the empty page after deleting buffer {d}: {t}", .{ id, err });
        };
    }

    /// Shows the file at `resolved` (`resolveEdit`) in `win`: an open one now (or when loaded),
    /// another opened first. False: the document table is full (the status line says so).
    fn showPath(session: *Session, win: *Window, resolved: []const u8) ?DocId {
        if (session.table.buffers.find(resolved)) |id| {
            session.showWhenLoaded(win, id);
            return id;
        }
        const id = session.openDoc(win, resolved) orelse return null;
        session.requestReload(id);
        session.showWhenLoaded(win, id);
        return id;
    }

    /// A document opened for the view whose first job couldn't read it: it leaves the table, and
    /// the status line says so (the worker logged why).
    /// Every window waiting for it stops waiting; `win`'s status line says why.
    fn dropUnloaded(session: *Session, win: *Window, id: DocId) void {
        assert(!session.slot(id).loaded() and !session.scheduler.inFlight(id) and id != win.state.view.doc);
        var open = session.slots.iterator();
        while (open.next()) |index| {
            if (session.windows[index].pending_show == id) session.windows[index].pending_show = null;
        }
        win.setBufferNote(.withText(.cannot_open, 0, session.docPath(id)));
        if (session.watcher_running) session.watcher.unwatch(id);
        session.table.buffers.release(id);
        session.slot(id).reset();
    }

    /// The status line's row for this frame (`app/status.zig`); null: it couldn't be shaped (logged).
    fn statusRow(session: *Session, win: *Window, home: ?[]const u8) ?*const layout_status.Status {
        const id = win.state.view.doc;
        status_mod.compose(&win.status_content, .{
            .machine = &win.state.vim,
            .search = win.search_note,
            .pattern = win.search.pattern(),
            .hint = win.hint_note,
            .command = win.command_note,
            .buffer = if (win.buffer_note) |*note| note else null,
            .math_error = session.mathErrorNote(win),
            .diagram_note = session.diagramNote(win),
            .listing = win.listing_open,
            .buffers_filter = if (win.buffer_list.isOpen()) win.buffer_list.filterText() else null,
            .outline_filter = if (win.outline.isOpen()) win.outline.filterText() else null,
            .pan_zoom = if (win.state.vim.mode == .pan) win.state.view.pan.zoom else null,
            .path = session.docPath(id),
            .home = home,
            .flags = .{ .gone = session.slot(id).gone, .layout_failed = session.content(id).layout_error != null },
            .position = status_mod.position(win.state.view.scroll_64, win.state.view.scroll_max_64),
        });
        return win.status_line.update(session.text.pipeline(), &win.status_content, win.state.size.width_px, win.state.scale);
    }

    /// The tab bar's row for this frame; null: one tab (no bar), or it couldn't be shaped (logged).
    fn tabBarRow(session: *Session, win: *Window) ?*const layout_tab_bar.TabBar {
        if (win.state.tabBarHeightPx() == 0) return null;
        var labels: [limits.tabs_per_window_max]tab_bar_mod.Label = undefined;
        for (labels[0..win.state.tabs.len], 0..) |*label, index| {
            const id = win.state.tabs.viewAt(&win.state.view, @intCast(index)).doc;
            label.* = .{ .path = session.docPath(id), .gone = session.slot(id).gone };
        }
        return win.tab_bar.update(session.text.pipeline(), labels[0..win.state.tabs.len], win.state.tabs.active, win.state.size.width_px, win.state.scale);
    }

    /// Which tabs' documents are deleted (bit i: tab i), what the tab bar's labels flag: a wake
    /// that changes it redraws.
    fn tabsGone(session: *const Session, win: *const Window) u64 {
        comptime assert(limits.tabs_per_window_max <= 64);
        var gone: u64 = 0;
        for (0..win.state.tabs.len) |index| {
            if (session.table.docs[win.state.tabs.viewAt(&win.state.view, @intCast(index)).doc].gone) gone |= @as(u64, 1) << @intCast(index);
        }
        return gone;
    }

    /// What the status line says about the document: a wake that changes it redraws.
    fn statusNotes(session: *const Session, win: *const Window, id: DocId) StatusNotes {
        const shown = &session.table.docs[id];
        return .{ .gone = shown.gone, .layout_failed = shown.content.layout_error != null, .search = win.search_note, .hint = win.hint_note, .buffer = win.buffer_note };
    }

    /// The watcher's verdict on one event for one document (`Watcher.drain`).
    pub fn onAction(session: *Session, id: watcher_mod.DocId, action: watcher_mod.Action) void {
        // Unwatched when its slot was released, but the watcher's ring may still hold its events.
        if (!session.table.buffers.isUsed(id)) return log.debug("a file event for a closed document: ignored", .{});
        const target = session.slot(id);
        switch (action) {
            .ignore, .created => {},
            .reload, .reload_all => session.requestReload(id),
            .gone => if (!target.gone) {
                target.gone = true;
                target.gone_epoch = target.launched_epoch;
                log.warn("{s} was deleted or moved away: showing its last render", .{session.docPath(id)});
            },
        }
    }

    /// The watcher's verdict on one watched local image of `id` (`Watcher.drain`, M5 task 5):
    /// drop its decoded bitmap and GPU texture, return the plan entry to the placeholder
    /// (`missing` when the file was removed), and let the next `onWake` queue the re-decode.
    pub fn onImageAction(session: *Session, id: watcher_mod.DocId, key: u64, action: watcher_mod.Action) void {
        if (!session.table.buffers.isUsed(id)) return log.debug("an image event for a closed document: ignored", .{});
        switch (action) {
            .ignore, .created => return,
            .gone, .reload, .reload_all => {},
        }
        const gone = action == .gone;
        const generation = session.slot(id).content.shown();
        if (!generation.filled) return;
        // An event can still be in the ring after a plan dropped the watch (a theme switch, a
        // reload): don't evict a bitmap or texture another document now uses.
        var known = false;
        for (0..generation.image_plan.count) |index| {
            if (generation.image_plan.keys[index] != key) continue;
            if (generation.image_plan.kinds[index] == .local and generation.image_plan.entries[index].status != .hidden) known = true;
        }
        if (!known) return;
        log.debug("watched image {x} of {s} {s}", .{ key, session.docPath(id), if (gone) "was removed" else "changed: decoding it again" });
        const changed = session.images.refreshLocal(generation, key, gone);
        // A texture keyed by the source survives the bitmap; it must go too or `prepare` would
        // keep drawing the old pixels. Its release is deferred by the texture manager.
        if (session.gpu) |gpu| gpu.imageTextures().remove(key);
        if (gone) return;
        session.image_watch_changed = true;
        if (!changed) return;
        var open = session.slots.iterator();
        while (open.next()) |lane| {
            const win = &session.windows[lane];
            if (win.state.view.doc == id) win.wake.redraw = true;
        }
    }

    /// The watcher's verdict on one event for the config file (`Watcher.drain`, Task 2): a save
    /// (`reload`), a lost event (`reload_all`), the file going away (`gone`, still worth a reload
    /// in case it comes back) and a newly created symlink (`created`) reload the config; a regular
    /// file create waits for its `close_write`, and `ignore` does nothing. The watch is refreshed
    /// as usual so a newly created symlink's target directory becomes watched.
    pub fn onConfigAction(session: *Session, action: watcher_mod.Action) void {
        switch (action) {
            .ignore => {},
            .reload, .reload_all, .gone => session.reloadConfig(),
            .created => if (session.configPathResolvesElsewhere()) session.reloadConfig() else session.refreshConfigWatch(),
        }
    }

    /// Whether the effective config path resolves through a symlink (or elsewhere): a newly
    /// created symlink needs an immediate reload; a regular file create waits for close_write.
    fn configPathResolvesElsewhere(session: *const Session) bool {
        const path = session.config_path orelse return false;
        var resolved_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const resolved_len = std.Io.Dir.cwd().realPathFile(session.io, path, &resolved_buffer) catch return false;
        return !std.mem.eql(u8, resolved_buffer[0..resolved_len], path);
    }

    /// Re-reads the config file and applies what changed, keeping the last good config when the
    /// new file is missing, unreadable, oversized or malformed. Runs on the watcher's say-so
    /// (`onConfigAction`); the watch is refreshed after every attempt, so an editor's rename-then-
    /// create cycle is still seen.
    fn reloadConfig(session: *Session) void {
        const path = session.config_path orelse return;
        var next: Config = .{};
        const fp = readExistingConfig(session.io, path, &next) orelse {
            session.refreshConfigWatch();
            return;
        };
        if (fp.eql(session.config_fp)) {
            session.refreshConfigWatch();
            return;
        }
        const diff = diffConfig(session.config, &next);
        session.applyConfig(&diff, &next);
        session.config.* = next;
        session.config_fp = fp;
        if (session.identity) |identity| {
            identity.config = fp;
            identity.config_clean = true; // A successful reload is a clean read and parse.
            if (session.instance) |instance| instance.writeState(identity);
        }
        session.refreshConfigWatch();
    }

    /// Applies `new` to the session. Palettes and the keymap are whole-file settings (windows point
    /// at `&session.keymap` / `&session.palettes`), so they are always re-synced; the per-window
    /// runtime state (theme mode, remote images, zoom, wrap, markdown-only, page geometry, fonts)
    /// is touched only when `diff` says the file changed it, so a `:set` the user made at runtime
    /// survives a reload that doesn't change that key.
    fn applyConfig(session: *Session, diff: *const ConfigDiff, new: *const Config) void {
        const theme_palettes = new.themePalettes();
        session.palettes = .init(&theme_palettes);
        var open = session.slots.iterator();
        while (open.next()) |lane| session.windows[lane].state.dirty = true;
        session.keymap = new.keymap;
        if (diff.theme_choice and !session.theme_given) {
            session.mode = startupThemeMode(.{ .path = null, .theme_given = false }, new);
            open = session.slots.iterator();
            while (open.next()) |lane| session.windows[lane].state.setMode(session.mode);
            // Re-resolve `<picture>` / theme-conditional image sources for the new scheme now:
            // this wake's later refreshImageScheme runs before onWake's config reload (ADR-099).
            session.refreshImageScheme();
        }
        if (diff.remote_images) |on| session.setRemoteImages(on);
        if (diff.markdown_only) |only| session.markdown_only = only;
        if (diff.zoom) |zoom| {
            session.startup_zoom = zoom;
            open = session.slots.iterator();
            while (open.next()) |lane| session.windows[lane].state.setZoom(zoom);
        }
        if (diff.wrap) |wrap| {
            session.startup_wrap = wrap;
            open = session.slots.iterator();
            while (open.next()) |lane| {
                const state = &session.windows[lane].state;
                if (state.wrap_code != wrap) {
                    state.wrap_code = wrap;
                    state.dirty = true;
                }
            }
        }
        if (diff.layout) {
            session.page_params = .{
                .width_px_max = new.layout.max_width_px,
                .padding_px = new.layout.padding_px,
                .padding_narrow_px = new.layout.padding_narrow_px,
                .narrow_width_px_max = new.layout.narrow_max_width_px,
                .width_px_min = new.layout.min_width_px,
            };
        }
        if (diff.fonts) {
            session.font_reload_pending = true;
            session.font_reload_phase = .wait_idle;
        }
    }

    /// Whether any document has a parse job in flight right now (UI thread). A parse worker calls
    /// `Generation.sizeLane` while filling its back generation, so the font swap must wait for
    /// this to be false (and re-check after the worker reset) or it races `clearLayouts`.
    fn anyParseInFlight(session: *const Session) bool {
        var doc: u32 = 0;
        while (doc < limits.docs_max) : (doc += 1) {
            if (session.scheduler.inFlight(@intCast(doc))) return true;
        }
        return false;
    }

    /// The live font-stack swap's state machine (DESIGN §9), advanced at the end of `onWake` after
    /// the finished raster jobs were accepted. With workers running it first drains every raster
    /// job and waits out any in-flight parse, then asks the workers to close their FreeType faces
    /// (`.wait_idle` → `.wait_reset`), waits for every worker's ack, re-checks no parse started
    /// meanwhile, and only then swaps. Without workers it swaps straight away.
    fn advanceFontReload(session: *Session) void {
        if (!session.font_reload_pending) return;
        if (session.workers_running) {
            switch (session.font_reload_phase) {
                .idle => unreachable, // Pending always sets a phase.
                .wait_idle => {
                    // No raster job in flight and no parse running: `swapTextSystem` runs
                    // `clearLayouts`, which a parse worker's `sizeLane` would race.
                    if (!session.workers.rastersIdle() or session.anyParseInFlight()) return;
                    session.workers.beginTextReset();
                    session.font_reload_phase = .wait_reset;
                    return;
                },
                .wait_reset => {
                    if (!session.workers.textResetDone()) return;
                    // A parse may have been submitted while the workers reset: defer to the next
                    // wake rather than racing it.
                    if (session.anyParseInFlight()) {
                        session.font_reload_phase = .wait_idle;
                        return;
                    }
                },
            }
        }
        session.swapTextSystem();
        session.font_reload_pending = false;
        session.font_reload_phase = .wait_idle;
    }

    /// Tears the text system down and rebuilds it from `config.fonts`, re-registers the SVG font
    /// when its face path changed, and invalidates every document's layout and every window's
    /// frame state so the next frame re-lays the document out with the new faces. The workers have
    /// already closed their faces (`advanceFontReload`), so no glyph job reads the old font bytes.
    ///
    /// Allocation exception (AGENTS.md "Allocate at startup"): this control-plane reload path
    /// allocates through fontconfig/FreeType/HarfBuzz/libunibreak/lunasvg's C libraries and Arena
    /// reservations (the new text system, and `clearLayouts`'s releases). It runs from `onWake`,
    /// outside the `allocations`-asserted frame/input region, only on a changed config file.
    fn swapTextSystem(session: *Session) void {
        assert(session.text_ready);
        // Layout serials are unique across documents, lanes and live swaps (ADR-058): keep the
        // counter monotonic across the rebuilt text system, so state made on the old layout
        // (hints, pan/zoom, h-scroll, caret, search) never matches a serial after the swap.
        const serial_last = session.text.layout_serial_last;
        session.text.deinit();
        session.text_ready = false;
        var body_families: [limits.font_families_max][:0]const u8 = undefined;
        var mono_families: [limits.font_families_max][:0]const u8 = undefined;
        var emoji_families: [limits.font_families_max][:0]const u8 = undefined;
        var math_families: [limits.font_families_max][:0]const u8 = undefined;
        const families: fonts.Families = .{
            .body = familySlices(&session.config.fonts.body, &body_families, fonts.default_body_families[0..]),
            .mono = familySlices(&session.config.fonts.mono, &mono_families, fonts.default_mono_families[0..]),
            .emoji = familySlices(&session.config.fonts.emoji, &emoji_families, fonts.default_emoji_families[0..]),
            .math = familySlices(&session.config.fonts.math, &math_families, fonts.default_math_families[0..]),
        };
        session.text.initWith(families) catch |err| {
            log.err("cannot set up fonts after reload: {t}; falling back to the built-in stacks", .{err});
            session.text.initWith(.{}) catch |fallback| {
                log.err("cannot set up fonts at all: {t}", .{fallback});
                session.quit_requested = true;
                return;
            };
        };
        // Both `initWith` paths reset the counter to 0: restore it before any new layout can ask
        // for a serial. `text_ready` also gates `Session.deinit` on the double-failure path above.
        session.text_ready = true;
        session.text.layout_serial_last = serial_last;
        // SVG text (ADR-013): re-point lunasvg's fallback face only when the path changed; an
        // unchanged path is skipped (the vendored face cache is append-only).
        const face_path = session.svg_font orelse session.text.set.face(fonts.FontSet.primaryId(.body, .regular)).path;
        _ = session.registerSvgFont(face_path);
        for (&session.table.docs) |*doc| doc.content.clearLayouts();
        var open = session.slots.iterator();
        while (open.next()) |lane| {
            const win = &session.windows[lane];
            win.state.dirty = true;
            win.shortfall = .{};
            win.catching_up = false;
            win.prefetch = .{};
        }
    }

    /// Registers `face_path` as lunasvg's fallback face unless it is the last path registered
    /// (startup or an earlier reload). The path is kept in a fixed buffer, so this allocates
    /// nothing; returns whether `image.svg.registerFont` was invoked. Lunasvg's face cache is
    /// append-only, so skipping an unchanged path keeps reload growth to one face per distinct
    /// path (`image/svg.zig` documents the vendor limitation).
    fn registerSvgFont(session: *Session, face_path: []const u8) bool {
        const registered = session.svg_font_registered[0..session.svg_font_registered_len];
        if (face_path.len > 0 and std.mem.eql(u8, registered, face_path)) return false;
        if (!image.svg.registerFont(face_path)) {
            log.warn("cannot register the SVG font {s}", .{face_path});
            return false;
        }
        if (face_path.len <= session.svg_font_registered.len) {
            @memcpy(session.svg_font_registered[0..face_path.len], face_path);
            session.svg_font_registered_len = face_path.len;
        }
        return true;
    }

    /// Rebuilds the config watch from `session.config_path`: the file's own directory, and, when
    /// it is a symlink (or a path that resolves elsewhere), the resolved target's directory too,
    /// so an editor writing through either name is seen. Paths under `/nix/store/` are immutable
    /// and never watched. A no-op when the watcher isn't running (headless and tests).
    fn refreshConfigWatch(session: *Session) void {
        if (!session.watcher_running) return;
        session.watcher.unwatchConfig();
        const path = session.config_path orelse return;
        if (!isNixStorePath(path)) {
            session.watcher.watchConfig(path) catch |err| {
                log.warn("cannot watch config {s} ({t}): config changes won't reload until `:e`", .{ path, err });
            };
        }
        var resolved_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const resolved_len = std.Io.Dir.cwd().realPathFile(session.io, path, &resolved_buffer) catch return;
        const resolved = resolved_buffer[0..resolved_len];
        if (std.mem.eql(u8, resolved, path) or isNixStorePath(resolved)) return;
        session.watcher.watchConfig(resolved) catch |err| {
            log.warn("cannot watch config target {s} ({t}): config changes won't reload until `:e`", .{ resolved, err });
        };
    }

    /// Registers the local image files of `id`'s shown plan (M5 task 5), resolving each href
    /// against the plan's directory. Watches whose key left the plan are dropped first, so a live
    /// edit doesn't churn directory watches; at most `limits.image_watches_per_doc_max` are kept.
    fn syncImageWatches(session: *Session, id: DocId) void {
        assert(session.watcher_running);
        const generation = session.slot(id).content.shownConst();
        if (!generation.filled) return;
        const plan = &generation.image_plan;
        var wanted: [limits.image_watches_per_doc_max]u64 = undefined;
        var count: u32 = 0;
        for (0..plan.count) |index_usize| {
            const index: u32 = @intCast(index_usize);
            if (plan.kinds[index] != .local or plan.entries[index].status == .hidden) continue;
            const key = plan.keys[index];
            var duplicate = false;
            for (wanted[0..count]) |prior| if (prior == key) {
                duplicate = true;
                break;
            };
            if (duplicate) continue; // One watch per file, however often it appears.
            if (count == limits.image_watches_per_doc_max) {
                log.warn("watching the first {d} local images of {s}: the rest won't update live", .{
                    limits.image_watches_per_doc_max, session.docPath(id),
                });
                break;
            }
            wanted[count] = key;
            count += 1;
        }
        session.watcher.retainImages(id, wanted[0..count]);
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        var added: u32 = 0;
        for (0..plan.count) |index_usize| {
            if (added == count) break;
            const index: u32 = @intCast(index_usize);
            if (plan.kinds[index] != .local or plan.entries[index].status == .hidden) continue;
            var duplicate = false;
            for (wanted[0..added]) |prior| if (prior == plan.keys[index]) {
                duplicate = true;
                break;
            };
            if (duplicate) continue;
            added += 1;
            const href = generation.doc.imageHref(index, session.image_scheme == .dark);
            const path = image.source.resolveLocalAt(href, plan.dir, plan.repo_root, &path_buffer) catch continue;
            session.watcher.watchImage(id, plan.keys[index], path) catch |err| switch (err) {
                error.TooManyWatches => log.warn("the watch table is full: {s} won't update live", .{path}),
                else => log.warn("cannot watch {s} ({t}): changes to it won't show until `:e`", .{ path, err }),
            };
        }
    }

    /// The document changed (`:e`, the watcher, an OPEN, a BUFFER, a CLOSE): parse it again on a
    /// worker, or fold the request into the pending one if a parse is running (`launch` picks the
    /// source when the job starts). The daemon's empty document has no file to read.
    /// Where `{ } [[ ]]` put the viewport's top, on the layout on screen (null: nothing laid out).
    fn navigateTarget(session: *Session, win: *const Window, request: navigate.Request) ?i32 {
        const view = session.viewIn(win);
        const scroll_64 = win.state.view.scroll_64;
        const scroll_max_64 = win.state.view.scroll_max_64;
        if (view.laid_width_px == 0) return null;
        const generation = view.shownConst();
        const document = &generation.document;
        return navigate.target(request, document.laid[0..document.laid_count], generation.doc.blocks.items(.kind), view.page.padding_64, scroll_64, scroll_max_64);
    }

    /// Resolves a `/ ? n N` step against the layout on screen (`search.zig`): the current match,
    /// the scroll that shows it, and the title's note.
    fn resolveSearch(session: *Session, win: *Window, request: FrameState.SearchRequest) void {
        const view = session.viewIn(win);
        if (view.laid_width_px == 0) {
            win.state.search_request = null;
            return;
        }
        const document = &view.shownConst().document;
        const results = &win.search;
        results.refresh(document, win.state.searchPattern(), view.layout_serial);
        const found = results.found();
        const padding_64 = view.page.padding_64;
        switch (request) {
            .cancel => {
                results.current = null;
                win.search_note = .none;
                win.state.search_request = null;
                win.state.dirty = true;
            },
            .typed, .commit => {
                const direction = win.state.search.typing_direction;
                const origin_64 = win.state.search.origin_64;
                if (found.len == 0) {
                    results.current = null;
                    const failed = request == .commit and results.pattern_len > 0;
                    win.search_note = if (failed) .{ .not_found = .{ .prompt = promptOf(direction) } } else .none;
                    return win.state.searchTo(origin_64);
                }
                const pick = search_mod.pickFrom(document, found, origin_64 - padding_64, direction);
                // A search that found something is a jump from where it started (Vim).
                if (request == .commit) win.state.view.jumps.push(session.jumpAt(win, origin_64));
                session.showMatch(win, pick, origin_64, direction, direction);
            },
            .next => |steps| {
                assert(steps != 0);
                if (found.len == 0) {
                    win.search_note = .{ .not_found = .{ .prompt = promptOf(win.state.search.direction) } };
                    win.state.search_request = null;
                    win.state.dirty = true;
                    return;
                }
                // `n` goes the last search's way, `N` the other.
                const direction: search_mod.Direction = if ((steps > 0) == (win.state.search.direction == .forward)) .forward else .backward;
                const count: u32 = @abs(steps);
                const count_matches: u32 = @intCast(found.len);
                const on_screen = if (results.current) |current| blk: {
                    const span = layout_search.matchSpan(document, found[current]);
                    const height_64 = viewHeight64(&win.state);
                    break :blk search_mod.reveal(span.top_64 + padding_64, span.bottom_64 + padding_64, win.state.view.scroll_64, height_64, win.state.view.scroll_max_64) == win.state.view.scroll_64;
                } else false;
                const pick: search_mod.Pick = if (on_screen) search_mod.step(count_matches, results.current.?, count, direction) else blk: {
                    // From the viewport's top: its first match (`n`) or the last above it (`N`) is step one.
                    const first = search_mod.pickFrom(document, found, win.state.view.scroll_64 - padding_64, direction);
                    const rest = search_mod.step(count_matches, first.index, count - 1, direction);
                    break :blk .{ .index = rest.index, .wrapped = first.wrapped or rest.wrapped };
                };
                win.state.view.jumps.push(session.jumpAt(win, win.state.view.scroll_64));
                session.showMatch(win, pick, win.state.view.scroll_64, win.state.search.direction, direction);
            },
        }
    }

    /// Makes match `pick` current and scrolls from `from_64` to show it (`search.reveal`). The
    /// note's prompt is the search's direction; its wrap message the step's (`N` after `/` that
    /// wraps says "search hit TOP", as Vim).
    fn showMatch(session: *Session, win: *Window, pick: search_mod.Pick, from_64: i32, search_direction: search_mod.Direction, step_direction: search_mod.Direction) void {
        const results = &win.search;
        const found = results.found();
        assert(pick.index < found.len);
        results.current = pick.index;
        const document = &session.viewIn(win).shownConst().document;
        const span = layout_search.matchSpan(document, found[pick.index]);
        const padding_64 = session.viewIn(win).page.padding_64;
        win.search_note = .{ .found = .{
            .index = pick.index,
            .count = @intCast(found.len),
            .complete = results.complete,
            .wrapped = if (pick.wrapped) step_direction else null,
            .prompt = promptOf(search_direction),
        } };
        win.state.searchTo(search_mod.reveal(span.top_64 + padding_64, span.bottom_64 + padding_64, from_64, viewHeight64(&win.state), win.state.view.scroll_max_64));
    }

    /// The matches the next frame paints: the shown layout searched again if it changed since (a
    /// live edit, a resize, a zoom). Called before `buildFrame`, which asserts nothing changes.
    fn highlights(session: *Session, win: *Window) render.block_draw.Highlights {
        if (session.viewIn(win).laid_width_px == 0) return .{};
        var result = session.searchHighlights(win);
        if (win.state.view.caret.pos) |pos| {
            assert(win.state.view.caret.layout_serial == session.viewIn(win).layout_serial); // `syncCaret` ran.
            const document = &session.viewIn(win).shownConst().document;
            result.caret = .{ .text = pos.text, .cell = layout_caret.cell(document, pos), .cluster = pos.byte };
            if (win.state.view.caret.range(&session.viewIn(win).shownConst().doc, document)) |range| result.selection = .{
                .range = range,
                .fill = drawColor(if (win.state.scheme == .dark) theme.visual_dark else theme.visual_light),
            };
        }
        return result;
    }

    fn searchHighlights(session: *Session, win: *Window) render.block_draw.Highlights {
        const pattern = win.state.searchPattern();
        if (pattern.len == 0) return .{};
        const results = &win.search;
        results.refresh(&session.viewIn(win).shownConst().document, pattern, session.viewIn(win).layout_serial);
        const found = results.found();
        return .{
            .matches = found,
            .current = if (results.current) |current| found[current] else null,
            .match = drawColor(theme.find_match),
            .current_fill = drawColor(theme.find_current),
            .text = drawColor(theme.find_text),
        };
    }

    /// Runs hint mode's queued commands against the layout on screen (`hints.zig`), then closes
    /// a hint mode whose layout was replaced (a live edit, a resize, a zoom) and clears a note
    /// a later key made old.
    fn resolveHints(session: *Session, win: *Window) void {
        for (win.state.hintEvents()) |event| session.hintEvent(win, event);
        win.state.hint_events_len = 0;
        const hints = &win.hints;
        if (hints.isOpen() and hints.layout_serial != session.viewIn(win).layout_serial) {
            hints.close();
            if (win.state.vim.mode == .hint) win.state.vim.enter(.normal);
            win.setHintNote(.{ .kind = .changed });
        }
        if (win.hint_note.kind != .none and !hints.isOpen() and win.state.keys_run != win.hint_note_keys) {
            win.setHintNote(.{});
        }
    }

    fn hintEvent(session: *Session, win: *Window, event: FrameState.HintEvent) void {
        const hints = &win.hints;
        win.state.dirty = true;
        switch (event) {
            .open => |action| {
                const view = session.viewIn(win);
                const count = if (view.laid_width_px == 0) 0 else blk: {
                    const generation = view.shownConst();
                    const top_64 = win.state.view.scroll_64 - view.page.padding_64;
                    const in_view: layout_hints.View = .{ .top_64 = top_64, .bottom_64 = top_64 + viewHeight64(&win.state), .scrolls = win.state.view.hscroll.entries(), .scroll_targets = action != .yank };
                    break :blk hints.open(action, &generation.document, &generation.doc, in_view, view.layout_serial);
                };
                if (count == 0) {
                    win.state.vim.enter(.normal);
                    return win.setHintNote(.{ .kind = .empty });
                }
                win.setHintNote(.{ .kind = .open, .action = action, .count = count, .complete = hints.complete });
            },
            // Closed by an earlier command of this batch (a match): the rest go nowhere.
            .key => |char| if (hints.isOpen()) switch (hints.feed(char)) {
                .narrowed => {},
                .no_match => {
                    win.state.vim.enter(.normal);
                    win.setHintNote(.{});
                },
                .chosen => |index| {
                    // A wide container enters h-scroll mode from hint mode; the rest go to normal.
                    session.activateHint(win, hints.action, hints.targets[index]);
                    if (win.state.vim.mode == .hint) win.state.vim.enter(.normal);
                },
            },
            .backspace => if (hints.isOpen()) hints.backspace(),
            .cancel => {
                hints.close();
                win.setHintNote(.{});
            },
        }
    }

    /// Does what `action` on `target` means (`hints.decide`) on the layout on screen.
    fn activateHint(session: *Session, win: *Window, action: hints_mod.Action, target: layout_hints.Target) void {
        const generation = session.viewIn(win).shownConst();
        const doc = &generation.doc;
        const document = &generation.document;
        const effect = hints_mod.decide(action, target, doc);
        // `F` on a jump within the document: a tab split off this one jumps (a browser's new tab).
        if (action == .new_tab and isJump(effect)) {
            const tabs_before = win.state.tabs.len;
            session.newTab(win, "", null);
            if (win.state.tabs.len == tabs_before) return; // Full: the status line says so.
        }
        switch (effect) {
            // `#` alone is the page's top, as in a browser.
            .jump_anchor => |fragment| if (fragment.len == 0) {
                session.hintJump(win, 0 - session.viewIn(win).page.padding_64);
            } else if (layout_hints.anchorTop(document, doc, fragment)) |top_64| {
                session.hintJump(win, top_64);
            } else win.setHintNote(.withText(.no_anchor, fragment)),
            .jump_footnote => |footnote| session.hintJumpTo(win, layout_hints.blockTop(document, doc.footnote_defs.items(.block)[footnote])),
            .jump_reference => |reference| session.hintJumpTo(win, layout_hints.referenceTop(document, doc, reference.footnote, reference.number)),
            .copy_code => |text_index| {
                const code = document.textBytes(text_index);
                if (session.copyToClipboard(win, code)) {
                    const line_count: u32 = @intCast(std.mem.countScalar(u8, code, '\n') + 1);
                    win.setHintNote(.{ .kind = .copied_code, .count = line_count });
                }
            },
            .copy => |href| if (session.copyToClipboard(win, href)) win.setHintNote(.withText(.copied, href)),
            .copy_footnote_href => |f| {
                var buffer: [limits.command_line_bytes_max * 4]u8 = undefined;
                const href = hints_mod.footnoteHref(doc, f.footnote, f.back, f.number, &buffer) catch {
                    return win.setHintNote(.{ .kind = .too_large, .count = @intCast(buffer.len) });
                };
                if (session.copyToClipboard(win, href)) win.setHintNote(.withText(.copied, href));
            },
            .hscroll => |clip| {
                const max_64 = document.clips[clip].scrollMax64();
                assert(max_64 > 0); // Only wide containers are targets.
                win.state.view.hscroll.synced(session.viewIn(win).layout_serial, session.viewIn(win).laid_scale);
                const focused = win.state.view.hscroll.focus(clip, max_64);
                if (focused.shed) |shed| log.info("{d} blocks are scrolled sideways (the limit): block {d} snaps back to its start", .{ limits.hscroll_blocks_max, shed });
                win.state.vim.enter(.hscroll);
                win.state.dirty = true; // Its thumb.
                win.setHintNote(.{});
            },
            .pan => |diagram| session.enterPan(win, diagram),
            .follow => |follow| session.followLink(win, follow.href, follow.new_tab),
            .open_uri => |href| session.openUri(win, href),
            .open_file => |href| session.openFile(win, href),
            .image_broken => |status| win.setHintNote(.{ .kind = switch (status) {
                .missing => .image_missing,
                .undecodable => .image_undecodable,
                .pending, .ready, .hidden => unreachable,
            } }),
        }
    }

    /// After `showNext` swapped a new version in: the old layout is the back generation until the
    /// follow-up job (launched after this) refills it, so the offsets follow their containers now.
    /// The views a new version of one document moves (`drainResults`): its tabs' and its place.
    const Follows = struct {
        scrolls: [DocumentView.scroll_views_max]*i32 = undefined,
        hscrolls: [DocumentView.scroll_views_max]*hscroll_mod.HScroll = undefined,
        /// The layout lane each scroll is in (ADR-060: its window's).
        lanes: [DocumentView.scroll_views_max]document_view.Lane = undefined,
        len: u32 = 0,

        fn add(follows: *Follows, scroll_64: *i32, hscroll: *hscroll_mod.HScroll, lane: document_view.Lane) void {
            assert(follows.len < follows.scrolls.len); // A tab each and the place.
            follows.scrolls[follows.len] = scroll_64;
            follows.hscrolls[follows.len] = hscroll;
            follows.lanes[follows.len] = lane;
            follows.len += 1;
        }
    };

    /// The offsets follow their containers from the old layout of `lane` to its new one (ADR-060).
    fn carryHScroll(view: *DocumentView, hscroll: *hscroll_mod.HScroll, new_file: bool, lane: document_view.Lane) void {
        const laid = view.laneStateOf(lane);
        if (new_file or laid.laid_width_px == 0) {
            hscroll.reset();
        } else if (hscroll.len > 0) {
            const old = view.back();
            const new = view.shownConst();
            const carried = hscroll.carry(old.laneDocument(lane), &old.doc, new.laneDocument(lane), &new.doc);
            if (carried.dropped > 0) log.debug("h-scroll: {d} scrolled blocks had no place in the new version", .{carried.dropped});
        }
        if (laid.laid_width_px > 0) hscroll.synced(laid.layout_serial, laid.laid_scale);
    }

    /// After `showNext` swapped a new version in, as `carryHScroll`: the caret follows its text.
    fn carryCaret(view: *DocumentView, caret: *caret_mod.Caret, new_file: bool, lane: document_view.Lane) void {
        if (caret.pos == null) return;
        const laid = view.laneStateOf(lane);
        if (new_file or laid.laid_width_px == 0) {
            caret.leave();
            caret.lost = true;
            return;
        }
        const old = view.back();
        const new = view.shownConst();
        if (!caret.carry(old.laneDocument(lane), &old.doc, new.laneDocument(lane), &new.doc, laid.layout_serial)) log.debug("caret: no text left in the new version", .{});
    }

    /// Before a frame: a caret placed on another layout of this version (a resize, a zoom) keeps
    /// its text and byte; a lost one ends the mode, and the title says so.
    fn syncCaret(session: *Session, win: *Window) void {
        const view = session.viewIn(win);
        const caret = &win.state.view.caret;
        if (caret.pos != null and view.laid_width_px > 0 and caret.layout_serial != view.layout_serial) {
            _ = caret.resync(&view.shownConst().document, view.layout_serial);
        }
        if (caret.lost) {
            caret.leave();
            win.leaveCaretMode(.caret_lost);
        }
    }

    /// Runs caret mode's queued commands against the layout on screen (`caret.zig`): places,
    /// moves and leaves the caret, and scrolls (down and sideways) to keep it in view.
    fn resolveCaret(session: *Session, win: *Window) void {
        defer win.state.caret_events_len = 0;
        if (win.state.caret_events_len == 0) return;
        session.syncCaret(win); // A layout since the last frame: the caret points into it first.
        const view = session.viewIn(win);
        for (win.state.caretEvents()) |event| {
            win.state.dirty = true;
            if (event == .leave) {
                win.state.view.caret.leave();
                continue;
            }
            if (view.laid_width_px == 0 or (event != .enter and win.state.view.caret.pos == null)) {
                win.leaveCaretMode(.no_caret);
                continue;
            }
            const document = &view.shownConst().document;
            const padding_64 = view.page.padding_64;
            const height_64 = viewHeight64(&win.state);
            switch (event) {
                .enter => {
                    const top_64 = win.state.scrollSettled() - padding_64;
                    if (!win.state.view.caret.enter(document, top_64, top_64 + height_64, view.layout_serial)) win.leaveCaretMode(.no_caret);
                },
                .move => |move| {
                    _ = win.state.view.caret.move(document, move.motion, move.count, win.state.view.hscroll.entries());
                    session.followCaret(win, document);
                },
                .visual => |kind| {
                    win.state.view.caret.startVisual(switch (kind) {
                        .char => .char,
                        .line => .line,
                    });
                    win.state.status_dirty = true;
                },
                .visual_leave => {
                    win.state.view.caret.endVisual();
                    win.state.status_dirty = true;
                },
                .swap_ends => {
                    win.state.view.caret.swapEnds();
                    session.followCaret(win, document);
                },
                .yank => |what| {
                    session.yankSelection(win, document, what);
                    win.state.view.caret.endVisualAtStart();
                    session.followCaret(win, document);
                },
                .view => |where| {
                    const span = layout_caret.lineSpan(document, win.state.view.caret.pos.?);
                    win.state.caretTo(caret_mod.place(where, span.top_64 + padding_64, span.bottom_64 + padding_64, height_64, win.state.view.scroll_max_64));
                },
                .leave => unreachable, // Handled above.
            }
        }
    }

    /// The view (down and sideways) follows the caret after it moved (`caret.zig`: Vim's way).
    fn followCaret(session: *Session, win: *Window, document: *const LayoutDocument) void {
        const pos = win.state.view.caret.pos.?;
        const padding_64 = session.viewIn(win).page.padding_64;
        const span = layout_caret.lineSpan(document, pos);
        win.state.caretTo(caret_mod.follow(span.top_64 + padding_64, span.bottom_64 + padding_64, win.state.scrollSettled(), viewHeight64(&win.state), win.state.view.scroll_max_64));
        _ = caret_mod.reveal(&win.state.view.hscroll, document, pos, session.viewIn(win).laid_scale);
    }

    /// `y`/`Y` in visual mode (DESIGN §17): the selection's rendered text or its source lines to
    /// the clipboard and the primary selection; the title says how many lines, or why not.
    fn yankSelection(session: *Session, win: *Window, document: *const LayoutDocument, what: FrameState.Yank) void {
        const doc = &session.viewIn(win).shownConst().doc;
        const r = win.state.view.caret.range(doc, document) orelse return; // The machine sends `y` only in visual mode.
        const bytes: []const u8 = switch (what) {
            .text => layout_yank.renderedText(doc, document, r, session.clipboard[0..limits.clipboard_bytes_max]) catch {
                win.setHintNote(.{ .kind = .selection_too_large });
                return;
            },
            .source => layout_yank.sourceSpan(doc, document, r),
        };
        if (!session.copyToClipboard(win, bytes)) return;
        win.primary_published = null; // The clipboard's copy went to primary as well.
        const lines: u32 = @intCast(std.mem.countScalar(u8, bytes, '\n') + 1);
        win.setHintNote(.{ .kind = if (what == .text) .copied_code else .yanked_source, .count = lines });
    }

    /// Visual mode's selection becomes the primary selection as it changes (DESIGN §9, §17: the
    /// user's choice, X11's way: middle click pastes what is selected), at most once a frame.
    /// Its rendered text is built in the clipboard staging; SDL copies it (its internal malloc).
    fn publishPrimary(session: *Session, win: *Window) void {
        const view = session.viewIn(win);
        const caret = &win.state.view.caret;
        const anchor = caret.anchor orelse {
            win.primary_published = null;
            return;
        };
        if (view.laid_width_px == 0 or caret.layout_serial != view.layout_serial) return; // `syncCaret` first.
        const key: Published = .{ .anchor = anchor, .pos = caret.pos.?, .kind = caret.visual, .layout_serial = view.layout_serial };
        if (win.primary_published) |published| if (std.meta.eql(published, key)) return;
        win.primary_published = key;
        const shown = view.shownConst();
        const r = caret.range(&shown.doc, &shown.document).?;
        const bytes = layout_yank.renderedText(&shown.doc, &shown.document, r, session.clipboard[0..limits.clipboard_bytes_max]) catch {
            log.warn("primary selection: the selection is over the clipboard limit", .{});
            return;
        };
        session.clipboard[bytes.len] = 0;
        sdl.setPrimarySelection(session.clipboard[0..bytes.len :0]) catch log.warn("primary selection: SDL refused it", .{});
    }

    /// Focuses diagram `diagram_index` of the shown layout for pan/zoom mode (M8, ADR-087).
    fn enterPan(session: *Session, win: *Window, diagram_index: u32) void {
        const view = session.viewIn(win);
        if (view.laid_width_px == 0) return;
        const generation = view.shownConst();
        if (diagram_index >= generation.document.counts.diagrams) return; // Stale: the layout changed.
        win.state.view.pan.focus(&generation.document, diagram_index, view.layout_serial, view.laid_scale);
        win.state.vim.enter(.pan);
        win.state.dirty = true;
        win.setHintNote(.{});
    }

    /// Before a frame: pan/zoom state made on another layout is reconciled with the shown one
    /// (`pan.sync`); a focused diagram that went away ends pan mode with a note.
    fn syncPan(session: *Session, win: *Window) void {
        const view = session.viewIn(win);
        if (view.laid_width_px == 0) return;
        const pan = &win.state.view.pan;
        if (!pan.active) return;
        const generation = view.shownConst();
        if (pan.sync(&generation.document, view.layout_serial, view.laid_scale)) win.state.dirty = true;
        if (pan.focus_lost) {
            pan.focus_lost = false;
            if (win.state.vim.mode == .pan) win.state.vim.enter(.normal);
            win.setHintNote(.{ .kind = .pan_closed });
        }
    }

    /// Before a frame: offsets made on another layout (a resize or a zoom laid the same document
    /// out again) are rescaled and clamped to it; a focused container that went (or fits now)
    /// ends h-scroll mode, and the title says so.
    fn syncHScroll(session: *Session, win: *Window) void {
        const view = session.viewIn(win);
        const hscroll = &win.state.view.hscroll;
        if (view.laid_width_px > 0 and hscroll.layout_serial != view.layout_serial) {
            if (hscroll.len > 0) {
                const ratio = if (hscroll.laid_scale > 0) view.laid_scale / hscroll.laid_scale else 1;
                _ = hscroll.rescale(&view.shownConst().document, ratio);
            }
            hscroll.synced(view.layout_serial, view.laid_scale);
        }
        if (hscroll.focus_lost) {
            hscroll.focus_lost = false;
            if (win.state.vim.mode == .hscroll) win.state.vim.enter(.normal);
            win.setHintNote(.{ .kind = .hscroll_closed });
        }
    }

    /// `m{a-z}` and `'{a-z}` of the last batch of keys (M4 task 7), against the shown layout: a
    /// set keeps the viewport's landing place as an anchor; a jump lands it on the next frame
    /// (`pending_jump`), after putting where it left from on the jumplist (Vim's).
    fn resolveMarks(session: *Session, win: *Window) void {
        const state = &win.state;
        for (state.markEvents()) |event| switch (event) {
            .set => |letter| {
                state.view.marks.set(letter, .{ .doc = state.view.doc, .anchor = session.jumpAt(win, state.landing64()).anchor });
                log.debug("mark {c} set in document {d}", .{ letter, state.view.doc });
            },
            .jump => |letter| {
                const mark = state.view.marks.get(letter) orelse {
                    const name = [1]u8{letter};
                    win.setHintNote(.withText(.mark_not_set, &name));
                    continue;
                };
                if (mark.doc != state.view.doc) {
                    const name = [1]u8{letter};
                    win.setHintNote(.withText(.mark_not_set, &name));
                    continue;
                }
                session.markJump(win);
                win.pending_jump = .{ .doc = mark.doc, .to = .{ .anchor = mark.anchor } };
                state.dirty = true;
                log.debug("mark {c} jump queued", .{letter});
            },
        };
        state.mark_events_len = 0;
    }

    /// `gO` of the last batch of keys (M4 task 7): open the outline on the shown layout, filter
    /// it, step it, or land Enter on the selected heading. Its positions belong to the layout it
    /// opened on, so a new layout closes it with a note (as hint mode does).
    fn resolveOutline(session: *Session, win: *Window) void {
        const state = &win.state;
        if (win.outline.isOpen() and win.outline.layout_serial != session.viewIn(win).layout_serial) {
            win.outline.close();
            if (state.vim.mode == .outline) state.vim.enter(.normal);
            win.setHintNote(.{ .kind = .outline_changed });
            state.dirty = true;
        }
        for (state.outlineEvents()) |event| switch (event) {
            .open => session.openOutline(win),
            .key => |char| if (win.outline.isOpen()) {
                if (!win.outline.feedChar(char)) win.setHintNote(.{ .kind = .outline_filter_full });
                win.outline_rows_dirty = true;
                state.dirty = true;
                state.status_dirty = true;
            },
            .backspace => if (win.outline.isOpen()) {
                win.outline.backspace();
                win.outline_rows_dirty = true;
                state.dirty = true;
                state.status_dirty = true;
            },
            .step => |steps| if (win.outline.isOpen()) {
                win.outline.step(steps);
                state.dirty = true;
            },
            .choose => {
                if (!win.outline.isOpen()) continue;
                const block = win.outline.chosen();
                win.outline.close();
                state.dirty = true;
                state.status_dirty = true;
                if (block) |target| session.outlineJump(win, target) else win.setHintNote(.{ .kind = .no_headings });
            },
            .close => {
                win.outline.close();
                state.dirty = true;
                state.status_dirty = true;
            },
        };
        state.outline_events_len = 0;
    }

    /// `:ls`'s interactive events (ADR-097): the list closes when the buffer table changes; typed
    /// keys filter it, `C-n`/`C-j`/`C-p`/`C-k` or `j`/`k` step, Enter switches to the chosen
    /// buffer like `:b`, Esc closes.
    fn resolveListing(session: *Session, win: *Window) void {
        const state = &win.state;
        if (win.buffer_list.isOpen() and win.buffer_list.tableChanged(session.table.buffers.version)) {
            win.buffer_list.close();
            win.buffer_list_rows_dirty = false;
            if (state.vim.mode == .listing) state.vim.enter(.normal);
            state.dirty = true;
            state.status_dirty = true;
        }
        for (state.listingEvents()) |event| {
            if (!win.buffer_list.isOpen()) continue;
            switch (event) {
                .key => |char| {
                    if (!win.buffer_list.feedChar(char)) win.setHintNote(.{ .kind = .buffers_filter_full });
                    win.buffer_list_rows_dirty = true;
                    state.dirty = true;
                    state.status_dirty = true;
                },
                .backspace => {
                    win.buffer_list.backspace();
                    win.buffer_list_rows_dirty = true;
                    state.dirty = true;
                    state.status_dirty = true;
                },
                .step => |steps| {
                    win.buffer_list.step(steps);
                    win.buffer_list_rows_dirty = true;
                    state.dirty = true;
                    state.status_dirty = true;
                },
                .choose => {
                    const target = win.buffer_list.chosen();
                    win.buffer_list.close();
                    win.buffer_list_rows_dirty = false;
                    state.dirty = true;
                    state.status_dirty = true;
                    if (target) |id| if (id != state.view.doc) session.switchTo(win, id);
                },
                .close => {
                    win.buffer_list.close();
                    win.buffer_list_rows_dirty = false;
                    state.dirty = true;
                    state.status_dirty = true;
                },
            }
        }
        state.listing_events_len = 0;
    }

    /// `gO`'s first event: copies the shown document's headings and opens the overlay. None means
    /// the key did nothing and the mode goes back to normal (there is nothing to show).
    fn openOutline(session: *Session, win: *Window) void {
        const state = &win.state;
        const view = session.viewIn(win);
        if (view.laid_width_px == 0) {
            state.vim.enter(.normal);
            return win.setHintNote(.{ .kind = .no_headings });
        }
        const generation = view.shownConst();
        if (win.outline.open(state.view.doc, &generation.doc, view.layout_serial) == 0) {
            state.vim.enter(.normal);
            return win.setHintNote(.{ .kind = .no_headings });
        }
        win.buffer_list.close(); // One overlay at a time; the outline has its own rows.
        win.buffer_list_rows_dirty = false;
        win.listing_open = false;
        win.outline_rows_dirty = true;
        state.dirty = true;
        state.status_dirty = true;
        log.debug("gO: {d} headings", .{win.outline.count});
    }

    /// Enter on an outline row: a jump to the heading's top in the shown layout. A heading the
    /// layout left out (the height limit) is said so, never a wrong place.
    fn outlineJump(session: *Session, win: *Window, block: u32) void {
        const view = session.viewIn(win);
        if (view.laid_width_px == 0) return win.setHintNote(.{ .kind = .not_laid_out });
        const document = &view.shownConst().document;
        for (document.laid[0..document.laid_count], 0..) |laid, index| {
            if (laid.block != block) continue;
            session.markJump(win);
            win.state.landJump(view.page.padding_64 + document.laid[index].top_64);
            win.state.dirty = true;
            log.debug("gO: jumped to block {d} at {d}", .{ block, document.laid[index].top_64 });
            return;
        }
        win.setHintNote(.{ .kind = .not_laid_out });
    }

    /// The jump marks and `C-o`/`C-i` of the last batch of keys (`FrameState`), against the shown
    /// layout: each mark goes on the jumplist, then the steps go where the list says.
    fn resolveJumps(session: *Session, win: *Window) void {
        const state = &win.state;
        for (state.jumpMarks()) |from_64| state.view.jumps.push(session.jumpAt(win, from_64));
        state.jump_marks_len = 0;
        const steps = state.jump_steps;
        if (steps == 0) return;
        state.jump_steps = 0;
        const to = state.view.jumps.step(session.jumpAt(win, state.landing64()), steps) orelse return;
        if (to.doc != state.view.doc) {
            assert(session.table.buffers.isUsed(to.doc)); // An unloaded document's entries are forgotten.
            session.showWhenLoaded(win, to.doc);
        }
        win.pending_jump = .{ .doc = to.doc, .to = .{ .anchor = to.anchor } };
        state.dirty = true;
    }

    /// The view at `scroll_64` of the window's shown document, as a jumplist entry.
    fn jumpAt(session: *Session, win: *Window, scroll_64: i32) Jump {
        const id = win.state.view.doc;
        const view = session.viewIn(win);
        if (view.laid_width_px == 0) return .top(id);
        const generation = view.shownConst();
        const at_top = scroll_64 <= 0;
        const anchor = scroll_anchor.capture(&generation.document, &generation.doc, scroll_64 - view.page.padding_64, at_top) orelse return .top(id);
        return .{ .doc = id, .anchor = anchor };
    }

    /// A jump leaves the view's place now (an anchor, a footnote, `{`, a link, `:e`): the jumplist
    /// keeps it.
    fn markJump(session: *Session, win: *Window) void {
        win.state.view.jumps.push(session.jumpAt(win, win.state.landing64()));
    }

    /// In `drawWindow`, once the shown document is laid out: lands a pending jump on it, or drops
    /// one whose document the window no longer goes to (`:b` elsewhere before it loaded).
    fn landPendingJump(session: *Session, win: *Window) void {
        const pending = &(win.pending_jump orelse return);
        if (pending.doc != win.state.view.doc) {
            if (win.pending_show != pending.doc) win.pending_jump = null;
            return;
        }
        defer win.pending_jump = null;
        const view = session.viewIn(win);
        assert(view.laid_width_px > 0); // `drawWindow` laid it out.
        const generation = view.shownConst();
        switch (pending.to) {
            .anchor => |anchor| {
                const restored = scroll_anchor.restore(anchor, &generation.document, &generation.doc);
                win.state.landJump(if (restored) |y_64| @max(y_64 + view.page.padding_64, 0) else 0);
            },
            .fragment => |*fragment| {
                const name = fragment.name();
                if (name.len == 0) return win.state.landJump(0); // `other.md#`: its top.
                if (layout_hints.anchorTop(&generation.document, &generation.doc, name)) |top_64| {
                    win.state.landJump(view.page.padding_64 + top_64);
                } else win.setHintNote(.withText(.no_anchor, name));
            },
        }
    }

    /// A local Markdown link (DESIGN §9 "Links"): its file in this view (a jump: `C-o` comes back,
    /// as Vim's `gf`) or in a new tab (`F`), then its `#fragment` once laid out. Without one the
    /// file shows where its view last left it (§17 `buffer_return`).
    fn followLink(session: *Session, win: *Window, href: []const u8, new_tab: bool) void {
        const parts = links.split(href);
        const doc_path = session.docPath(win.state.view.doc);
        const repo_root = if (parts.path.len > 0 and parts.path[0] == '/') links.repoRoot(session.io, doc_path) else null;
        var joined_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const joined = links.join(&joined_buffer, parts.path, doc_path, repo_root) catch |err| {
            log.warn("link {s}: {t}", .{ href, err });
            return win.setBufferNote(.withText(.cannot_open, 0, href));
        };
        var resolved_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const resolved = session.resolveExisting(win, joined, href, &resolved_buffer) orelse return;
        if (new_tab) {
            const tabs_before = win.state.tabs.len;
            session.newTab(win, resolved, null);
            if (win.state.tabs.len == tabs_before) return; // Refused: the status line says why.
        } else {
            session.markJump(win);
            if (session.showPath(win, resolved) == null) return;
        }
        const fragment = parts.fragment orelse return;
        const id = session.table.buffers.find(resolved) orelse return;
        if (fragment.len > links.fragment_bytes_max) return win.setHintNote(.withText(.no_anchor, fragment));
        win.pending_jump = .{ .doc = id, .to = .{ .fragment = .{ .bytes = undefined, .len = @intCast(fragment.len) } } };
        @memcpy(win.pending_jump.?.to.fragment.bytes[0..fragment.len], fragment);
        win.state.dirty = true;
    }

    /// A URL from a hint (DESIGN §9 "Links", M4 task 6b): `http`, `https` and `mailto` go to the
    /// desktop's handler; every other scheme — and a network-path link, which has none — is
    /// refused with a message (ADR-037: the IR classes every scheme as external; the allow-list
    /// is here, not in the IR).
    fn openUri(session: *Session, win: *Window, href: []const u8) void {
        const scheme_name = links.scheme(href) orelse return win.setHintNote(.withText(.refused_scheme, href));
        if (!links.allowedScheme(scheme_name)) return win.setHintNote(.withText(.refused_scheme, href));
        const argument = session.stageOpenArgument(href) orelse return win.setHintNote(.withText(.open_failed, href));
        // `xdg-open` matches schemes case-sensitively; RFC 3986 makes them case-insensitive.
        for (argument[0..scheme_name.len]) |*byte| byte.* = std.ascii.toLower(byte.*);
        session.spawn(win, argument);
    }

    /// A link to a local file that isn't Markdown (M4 task 6b, §17 `local_files`): the path rules
    /// are a local `.md` link's (§17 `root_links`), and a document may not launch a program.
    fn openFile(session: *Session, win: *Window, href: []const u8) void {
        const parts = links.split(href);
        if (parts.path.len == 0) return win.setHintNote(.withText(.missing_file, href));
        const doc_path = session.docPath(win.state.view.doc);
        const repo_root = if (parts.path[0] == '/') links.repoRoot(session.io, doc_path) else null;
        var joined_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const joined = links.join(&joined_buffer, parts.path, doc_path, repo_root) catch |err| {
            log.warn("file link {s}: {t}", .{ href, err });
            return win.setHintNote(.withText(.missing_file, href));
        };
        // The handler gets an absolute path (so no argument starts with `-`), symlinks resolved,
        // and the name it would open (its `.desktop` check).
        var resolved_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const resolved_len = std.Io.Dir.cwd().realPathFile(session.io, joined, &resolved_buffer) catch |err| {
            log.info("file link {s}: {t}", .{ href, err });
            return win.setHintNote(.withText(.missing_file, href));
        };
        const resolved = resolved_buffer[0..resolved_len];
        const stat = std.Io.Dir.cwd().statFile(session.io, resolved, .{}) catch |err| {
            log.info("file link {s}: {t}", .{ href, err });
            return win.setHintNote(.withText(.missing_file, href));
        };
        if (links.fileProblem(stat.kind, stat.permissions, resolved)) |problem| {
            return win.setHintNote(.withText(switch (problem) {
                .not_file => .refused_not_file,
                .runnable => .refused_runnable,
            }, href));
        }
        const argument = session.stageOpenArgument(resolved) orelse return win.setHintNote(.withText(.open_failed, href));
        session.spawn(win, argument);
    }

    /// `argument` in the fixed staging buffer, NUL-terminated; null if it doesn't fit.
    fn stageOpenArgument(session: *Session, argument: []const u8) ?[:0]u8 {
        assert(argument.len > 0);
        if (argument.len > limits.open_argument_bytes_max) return null;
        @memcpy(session.open_argument[0..argument.len], argument);
        session.open_argument[argument.len] = 0;
        return session.open_argument[0..argument.len :0];
    }

    /// Hands `argument` to the desktop's handler. Success says nothing (the handler's window is
    /// the feedback); a failure says why on the status line.
    fn spawn(session: *Session, win: *Window, argument: [:0]const u8) void {
        session.spawner.spawn(argument) catch |err| switch (err) {
            error.NotFound => win.setHintNote(.{ .kind = .no_handler }),
            error.SpawnFailed => win.setHintNote(.{ .kind = .open_failed }),
        };
    }

    /// A footnote or a reference: laid out unless the layout stopped short (a limit).
    fn hintJumpTo(session: *Session, win: *Window, top_64: ?i32) void {
        if (top_64) |top| session.hintJump(win, top) else win.setHintNote(.{ .kind = .not_laid_out });
    }

    /// Puts content y `top_64` at the viewport's top, as a browser scrolls to an anchor; the place
    /// left goes on the jumplist (`C-o` comes back).
    fn hintJump(session: *Session, win: *Window, top_64: i32) void {
        session.markJump(win);
        win.state.navigateTo(std.math.clamp(session.viewIn(win).page.padding_64 + top_64, 0, win.state.view.scroll_max_64));
    }

    /// Copies `bytes` to the clipboard and the primary selection (DESIGN §17); false, with the
    /// title saying why, if it didn't.
    fn copyToClipboard(session: *Session, win: *Window, bytes: []const u8) bool {
        if (bytes.len > limits.clipboard_bytes_max) {
            win.setHintNote(.{ .kind = .too_large, .count = @intCast(bytes.len) });
            return false;
        }
        // `y` builds its text in the staging itself.
        if (bytes.ptr != session.clipboard.ptr) @memcpy(session.clipboard[0..bytes.len], bytes);
        session.clipboard[bytes.len] = 0;
        sdl.setClipboard(session.clipboard[0..bytes.len :0]) catch {
            win.setHintNote(.{ .kind = .clipboard_failed });
            return false;
        };
        return true;
    }

    /// The labels the next frame draws (none once the layout they were made on is replaced).
    fn hintOverlay(session: *Session, win: *const Window) render.hint_draw.Overlay {
        const hints = &win.hints;
        if (!hints.isOpen() or hints.layout_serial != session.viewIn(win).layout_serial) return .{};
        return .{ .targets = hints.found(), .labels = hints.labelsOf(), .typed = hints.typedKeys() };
    }

    fn requestReload(session: *Session, id: DocId) void {
        assert(session.workers_running);
        if (!session.table.buffers.isUsed(id)) return; // The daemon's empty document has no file.
        const target = session.slot(id);
        // A parse job empties the back generation before reading it. Its image jobs may still be
        // reading that generation's IR (the old front after a swap): wait for their results. The
        // scheduler's pending flag isn't enough, because no job is in flight in that case.
        if (!session.scheduler.inFlight(id) and target.content.back().image_jobs > 0) {
            target.reload_blocked = true;
            log.debug("{s}: a reload waits for {d} image job(s) of the retired version", .{ session.docPath(id), target.content.back().image_jobs });
            return;
        }
        if (target.pending_stamp == null) target.pending_stamp = .{ .origin = .file, .received_ns = core.trace.nowNs(session.io) };
        const epoch = session.scheduler.request(id) orelse return;
        session.launch(id, epoch);
    }

    /// `:set remoteimages=on|off` (§14, §17): one switch for the process. Turning it off returns
    /// every shown remote image to its measured placeholder and stops new fetches (one already on
    /// the wire finishes into the decoded cache); turning it on reuses a cached bitmap or queues
    /// the fetch again. Documents other than a window's are re-planned when they next load.
    fn setRemoteImages(session: *Session, on: bool) void {
        session.images.remote.setEnabled(on);
        log.info("remote images {s}", .{if (on) "on" else "off"});
        var redraw = false;
        var id: u32 = 0;
        while (id < limits.docs_max) : (id += 1) {
            const doc_id: DocId = @intCast(id);
            if (session.slot(doc_id).deleting) continue;
            const target = session.content(doc_id).shown();
            if (!target.filled) continue;
            if (!session.images.setRemoteEnabled(target, on)) continue;
            redraw = true;
            var open = session.slots.iterator();
            while (open.next()) |lane| {
                const win = &session.windows[lane];
                if (win.state.view.doc == doc_id) win.wake.redraw = true;
            }
        }
        // Turning on also queues entries that were already pending placeholders (no layout
        // change yet): `setRemoteEnabled` rewound the plan cursor for those.
        if (on or redraw) session.fillImageJobs();
    }

    /// Submits image decode jobs for the shown versions' plans while the fixed job slots last.
    /// Called after a plan, after results, and once the workers start. The plans' cursors make a
    /// second call cheap; `limits.image_jobs_max` is the hard cap.
    fn fillImageJobs(session: *Session) void {
        if (!session.workers_running) return;
        while (session.image_jobs_out < limits.image_jobs_max) {
            var submitted = false;
            var id: u32 = 0;
            while (id < limits.docs_max) : (id += 1) {
                const doc_id: DocId = @intCast(id);
                if (session.slot(doc_id).deleting) continue;
                const generation = session.content(doc_id).shown();
                if (!generation.filled) continue;
                const job = session.images.nextJob(generation) orelse continue;
                var with_doc = job;
                with_doc.doc = doc_id;
                session.workers.submitImage(with_doc);
                session.image_jobs_out += 1;
                submitted = true;
                break;
            }
            if (!submitted) break;
        }
    }

    /// Takes every finished image job: caches its bitmap, updates the version's table when the
    /// plan is still current, and redraws the windows that show it. A reload that waited for a
    /// retired version's jobs starts when its last one comes back.
    fn drainImageResults(session: *Session) void {
        if (!session.workers_running) return;
        while (session.workers.popImageResult()) |result| {
            assert(session.image_jobs_out > 0);
            session.image_jobs_out -= 1;
            if (result.outcome == .out_of_memory) log.warn("out of memory decoding an image of {s}: the placeholder stays", .{session.docPath(result.doc)});
            const changed = session.images.apply(result);
            const id = result.doc;
            const target = session.slot(id);
            if (target.deleting) {
                session.finishDeleteIfIdle(id);
                continue;
            }
            if (!session.table.buffers.isUsed(id)) continue; // The daemon's unnamed empty slot.
            if (changed) {
                var open = session.slots.iterator();
                while (open.next()) |lane| {
                    const win = &session.windows[lane];
                    if (win.state.view.doc == id) win.wake.redraw = true;
                }
            }
            if (target.content.back().image_jobs == 0) {
                if (target.deferred_epoch) |epoch| {
                    target.deferred_epoch = null;
                    target.reload_blocked = false;
                    session.launch(id, epoch);
                } else if (target.reload_blocked) {
                    target.reload_blocked = false;
                    session.requestReload(id);
                }
            }
        }
        session.fillImageJobs();
    }

    /// Collects the image indices whose fragments meet the viewport and maps them to textures
    /// (M5 task 1c). Fills the shared per-frame arrays; no allocation. A newly created texture
    /// returns `viewport.image_uploads`, which the frame's copy pass fills before it draws.
    fn prepareFrameImages(session: *Session, id: DocId, lane: document_view.Lane, viewport: document_view.Viewport, out: *document_view.Viewport) void {
        const gpu = session.gpu orelse return;
        const view = session.content(id);
        view.selectLane(lane);
        const generation = view.shown();
        const count = generation.image_plan.count;
        if (count == 0) return;
        for (session.frame_slots[0..count]) |*slot_ptr| slot_ptr.* = null;
        const document = &generation.document;
        const origin_y_64 = @as(i32, @intCast(viewport.top_px)) * 64 + view.page.padding_64 - viewport.scroll_64;
        const bottom_64 = @as(i32, @intCast(viewport.top_px + viewport.size.height_px)) * 64;
        const margin_64: i32 = 64 * 64;
        var visible_count: u32 = 0;
        var index = document.firstBelow(-origin_y_64 - margin_64);
        while (index < document.laid_count) : (index += 1) {
            const laid = document.laid[index];
            const top_64 = origin_y_64 + laid.top_64;
            if (top_64 >= bottom_64 + margin_64) break;
            for (document.fragments[laid.from.fragments..laid.to.fragments]) |fragment| {
                if (fragment.kind != .image or fragment.image >= count) continue;
                const y_64 = top_64 + fragment.y_64;
                if (y_64 + fragment.height_64 <= 0 or y_64 >= bottom_64) continue;
                var seen = false;
                for (session.visible_images[0..visible_count]) |previous| if (previous == fragment.image) {
                    seen = true;
                    break;
                };
                if (seen) continue;
                assert(visible_count < limits.document_images_max);
                session.visible_images[visible_count] = fragment.image;
                visible_count += 1;
            }
        }
        var frame: images_mod.FrameTextures = .{
            .slots = session.frame_slots[0..count],
            .textures = &session.frame_textures,
            .uploads = &session.frame_uploads,
        };
        if (session.images.prepare(generation, gpu.imageTextures(), session.visible_images[0..visible_count], frame.slots, &frame)) {
            session.frame_images_changed = true;
        }
        out.images = .{ .slots = frame.slots };
        out.image_textures = frame.textures[0..frame.texture_count];
        out.image_uploads = frame.uploads[0..frame.upload_count];
    }

    fn launch(session: *Session, id: DocId, epoch: u32) void {
        assert(session.scheduler.inFlight(id));
        const target = session.slot(id);
        target.launched_epoch = epoch;
        target.reload_blocked = false;
        // The path can't change under the job: a slot with a job in flight is never claimed.
        const path = session.table.buffers.path(id);
        // A newer buffer wins over the disk (and folds a disk event pending with it: the buffer
        // is the source while nvim streams it). Otherwise the file, unless it holds the buffer's
        // text (`:w`).
        const source: workers_mod.Source = if (target.buffer) |buffer| if (target.buffer_dirty)
            .{ .buffer = .{ .incoming = session.server.buffers(), .slot = buffer.slot, .serial = buffer.serial } }
        else
            .{ .file = .{ .path = path, .unchanged_hash = buffer.hash } } else .{ .file = .{ .path = path } };
        target.buffer_dirty = false;
        target.job_buffer = if (source == .buffer) target.buffer else null;
        // A follow-up nothing asked for since (a CLOSE lost to a full ring) is stamped now.
        const stamp = target.pending_stamp orelse edit_trace.Stamp{ .origin = .file, .received_ns = core.trace.nowNs(session.io) };
        target.pending_stamp = null;
        const shown = target.content.shown();
        session.workers.submit(.{ .doc = id, .epoch = epoch, .target = target.content.back(), .previous = if (shown.filled) shown else null, .source = source, .stamp = stamp });
    }

    /// Takes every finished job: shows each new version (laid out before it is shown; the view, or
    /// the place a hidden document keeps for it, follows what was on screen), keeps the last good
    /// one when a parse or that layout fails, and launches the follow-up a request left pending.
    /// A document opened for a window's view is shown there once its first version is in (or
    /// dropped if it couldn't be read). A window whose view shows something new gets
    /// `wake.redraw`.
    fn drainResults(session: *Session) void {
        while (session.workers.popResult()) |popped| {
            var result = popped;
            result.stamp.popped_ns = core.trace.nowNs(session.io);
            const id = result.doc;
            const target = session.slot(id);
            if (target.deleting) {
                // `:bd` removed it while this job ran: drop the result and release once idle.
                const completion = session.scheduler.complete(id, result.epoch, .failed);
                assert(completion.launch == null); // Its pending request was cancelled at delete.
                session.finishDeleteIfIdle(id);
                continue;
            }
            assert(session.table.buffers.isUsed(id)); // Never released with a job in flight.
            const view = &target.content;
            // A document's first version replaces nothing and starts at its top.
            const first = !target.loaded();
            const filled_empty = result.err == null and view.back().source.len == 0 and view.shown().source.len > 0;
            const outcome: Scheduler.Outcome = if (result.err != null or result.skipped != null) .failed else if (filled_empty and !first) .filled_empty else .filled;
            const released = result.skipped == .buffer_released and target.buffer != null and
                target.job_buffer.?.slot == target.buffer.?.slot and target.job_buffer.?.serial == target.buffer.?.serial;
            if (released) {
                // Its CLOSE was lost (a full request ring): revert to the file all the same.
                target.buffer = null;
                target.buffer_dirty = false;
                _ = session.scheduler.request(id); // Folded into the follow-up launched below.
            }
            const completion = session.scheduler.complete(id, result.epoch, outcome);
            if (result.skipped == .same_as_buffer) log.debug("{s} on disk holds the streamed buffer's text: not parsed again", .{session.docPath(id)});
            if (result.err) |err| log.warn("cannot read {s} ({t}): the last good render stays", .{ session.docPath(id), err });
            // Show before the follow-up: its target is then the generation just retired, and the new
            // layout copies blocks from the shown one, which the follow-up would empty.
            if (completion.show) {
                // Every view of the document follows what it showed, each in its window's lane
                // (ADR-060): every window's active tab and parked tabs, and the place it keeps for
                // going back to it (ADR-058), in the lane it was left in.
                var follows: Follows = .{};
                follows.add(&target.place.scroll_64, &target.place.hscroll, target.place.lane);
                var open = session.slots.iterator();
                while (open.next()) |index| {
                    const win = &session.windows[index];
                    if (win.state.view.doc == id) follows.add(&win.state.view.scroll_64, &win.state.view.hscroll, win.lane);
                    for (win.state.tabs.parked()) |parked| for (parked) |*tab| {
                        if (tab.doc == id) follows.add(&tab.scroll_64, &tab.hscroll, win.lane);
                    };
                }
                // 16 KiB on the stack at most (1025 views × 16 B): a live edit, not a frame.
                var scrolls: [DocumentView.scroll_views_max]DocumentView.LaneScroll = undefined;
                for (follows.scrolls[0..follows.len], follows.lanes[0..follows.len], scrolls[0..follows.len]) |from, from_lane, *to| {
                    to.* = .{ .lane = from_lane, .scroll_64 = if (first) 0 else from.* };
                }
                // The new version's image table before its layout: a cached bitmap reserves its
                // box at once; a miss stays a measured placeholder until its job comes back.
                // The shown version's plan keeps unchanged images drawable and its generation
                // number, so the layout memo still reuses blocks around a text edit.
                _ = session.images.plan(view.back(), view.shown(), session.docPath(id), session.image_scheme == .dark);
                view.details = .{ .states = session.slot(id).place.details.states, .serial = session.slot(id).place.details.serial };
                if (view.showNextAll(&session.text, scrolls[0..follows.len])) |_| {
                    for (follows.scrolls[0..follows.len], follows.hscrolls[0..follows.len], scrolls[0..follows.len]) |scroll_64, hscroll, scroll| {
                        scroll_64.* = scroll.scroll_64;
                        carryHScroll(view, hscroll, first, scroll.lane);
                    }
                    open = session.slots.iterator();
                    var on_screen = false;
                    while (open.next()) |index| {
                        const win = &session.windows[index];
                        if (win.state.view.doc != id) continue;
                        carryCaret(view, &win.state.view.caret, first, win.lane);
                        win.wake.redraw = true;
                        on_screen = true;
                    }
                    if (on_screen) {
                        result.stamp.swapped_ns = core.trace.nowNs(session.io);
                        target.shown_stamp = result.stamp;
                    }
                    // The shown plan's local images: keep the watches that still apply, add
                    // the new ones, drop the rest (M5 task 5).
                    if (session.watcher_running) session.syncImageWatches(id);
                } else |err| {
                    log.warn("cannot lay out the new version of {s} ({t}): the last good render stays", .{ session.docPath(id), err });
                }
                session.fillImageJobs();
            }
            if (target.gone and fileIsBack(.{ .from_file = target.job_buffer == null, .read = result.err == null, .epoch = result.epoch, .gone_epoch = target.gone_epoch })) {
                log.info("{s} is back", .{session.docPath(id)});
                target.gone = false;
            }
            if (completion.launch) |epoch| {
                // The follow-up targets the generation this swap retired. Its image jobs may still
                // be reading that IR; hold the reserved epoch until they finish.
                if (target.content.back().image_jobs > 0) {
                    target.deferred_epoch = epoch;
                    target.reload_blocked = true;
                } else session.launch(id, epoch);
            }
            var open = session.slots.iterator();
            while (open.next()) |index| {
                const win = &session.windows[index];
                if (win.pending_show != id) continue;
                if (target.loaded()) {
                    // Its first version, swapped in for the view's next frame (stamped as its OPEN).
                    result.stamp.swapped_ns = core.trace.nowNs(session.io);
                    target.shown_stamp = result.stamp;
                    session.showDoc(win, id);
                    win.wake.redraw = true;
                } else if (!session.scheduler.inFlight(id)) session.dropUnloaded(win, id);
            }
        }
    }

    /// Lays out for this window width and scale if needed; returns the document height in px.
    /// `focus` (M9 task 2) is the viewport, enabling viewport-first layout for huge documents.
    fn layout(session: *Session, id: DocId, lane: document_view.Lane, width_px: u32, scale: f32, focus: ?LayoutDocument.Focus, wrap_code: bool) Error!u32 {
        const view = session.content(id);
        view.selectLane(lane);
        view.details = .{ .states = session.slot(id).place.details.states, .serial = session.slot(id).place.details.serial };
        const height_px = view.ensureLayoutAt(&session.text, width_px, scale, focus, wrap_code, session.page_params) catch |err| {
            log.err("layout failed: {t}", .{err});
            return error.DocumentLayout;
        };
        if (session.slot(id).shown_stamp) |*stamp| {
            if (stamp.laid_ns == 0) stamp.laid_ns = core.trace.nowNs(session.io);
        }
        return height_px;
    }

    /// Lays out estimated blocks of a viewport-first document (M9 task 2): the visible ones and
    /// a background slice around them, keeping the view on its block (scroll anchoring) and the
    /// caret on its text. Returns whether estimates remain.
    fn refineWindow(session: *Session, win: *Window, height_px: *u32) bool {
        const view = session.viewIn(win);
        const generation = view.shown();
        const document = &generation.document;
        if (document.estimated_count == 0) return false;
        const state = &win.state;
        const focus = refineFocus(state, session.page_params);
        const padding_64 = view.page.padding_64;
        const scroll_64 = state.view.scroll_64;
        const anchor_before = if (scroll_64 > 0) scroll_anchor.capture(document, &generation.doc, scroll_64 - padding_64, false) else null;
        const caret = &state.view.caret;
        const pos_hold = holdCaretPos(document, caret.pos);
        const anchor_hold = holdCaretPos(document, caret.anchor);
        const refined = view.refineViewport(&session.text, focus, limits.layout_refine_blocks_max) catch |err| {
            log.warn("cannot refine the layout around the viewport: {t}", .{err});
            document.estimated_count = 0;
            return false;
        };
        if (refined.refined == 0) return refined.remaining > 0;
        if (refined.remaining == 0) {
            log.debug("viewport-first layout complete: {d} blocks refined in the last slice", .{refined.refined});
        }
        if (caret.pos != null) {
            if (restoreCaretPos(document, pos_hold)) |pos| {
                caret.pos = pos;
                caret.lost = false;
            } else {
                caret.pos = layout_caret.documentEdge(document, true);
                caret.lost = caret.pos == null;
            }
            caret.anchor = restoreCaretPos(document, anchor_hold);
            caret.layout_serial = view.layout_serial;
            caret.want_x_64 = null;
        }
        if (anchor_before) |anchor| {
            if (scroll_anchor.restore(anchor, document, &generation.doc)) |y_64| {
                state.view.scroll_64 = @max(y_64 + padding_64, 0);
            }
        }
        height_px.* = view.pageHeightPx();
        state.dirty = true;
        return refined.remaining > 0;
    }

    /// The frame showing the swapped-in version was presented: its stamp is complete (ADR-043).
    /// `print`: `MDR_TRACE=1`, one line on stderr for the bench.
    fn finishStamp(session: *Session, id: DocId, present: *const platform.gpu.PresentTrace, print: bool) void {
        const shown = session.slot(id);
        var stamp = shown.shown_stamp orelse return;
        shown.shown_stamp = null;
        stamp.acquired_ns = present.acquired_ns;
        stamp.submitted_ns = present.submitted_ns;
        stamp.gpu_done_ns = present.gpu_done_ns;
        stamp.gpu_busy_ns = present.gpu_busy_ns;
        assert(stamp.received_ns <= stamp.started_ns and stamp.built_ns <= stamp.submitted_ns);
        log.debug("{t} shown {d:.2} ms after it arrived (vsync wait excluded)", .{ stamp.origin, @as(f64, @floatFromInt(stamp.photonNs())) / 1e6 });
        if (print) std.debug.print("{f}\n", .{stamp});
    }

    /// Sends the misses the frame left to the workers (M3 task 7b). What doesn't go (no free job,
    /// or a page full of this frame's glyphs, where more would only come back full) stays deferred.
    fn sendMisses(session: *Session, shortfall: *document_view.Shortfall) void {
        const glyphs = &session.text.glyphs;
        const queued: u32 = @intCast(glyphs.queuedMisses().len);
        assert(queued <= shortfall.glyphs_waiting);
        if (queued == 0) return;
        assert(session.workers_running); // Only a budget allowing workers queues.
        var sent: u32 = 0;
        if (session.font_reload_pending) {
            // A font swap is pending: the queued glyphs are about to be dropped anyway, and new
            // raster jobs would race the workers' face teardown. Defer them to after the swap.
            glyphs.endQueue(0);
        } else if (shortfall.glyphs_skipped == 0) {
            sent = session.workers.sendMisses(glyphs, .frame);
        } else {
            glyphs.endQueue(0);
        }
        shortfall.glyphs_waiting -= queued - sent;
        shortfall.glyphs_deferred += queued - sent;
    }

    /// After a presented frame: the glyphs of the screens around it go to the workers when the
    /// policy says so (`prefetch.zig`, M3 task 7b-2). The frame's draw list was submitted, so the
    /// passes may reuse it. Allocates nothing, like a frame.
    fn prefetchAround(session: *Session, win: *Window, viewport: document_view.Viewport) void {
        if (!session.workers_running) return;
        if (session.font_reload_pending) return; // Prefetch is moot and would race the swap.
        const shortfall = win.shortfall;
        const view = session.viewIn(win);
        const frame: Prefetch.Frame = .{
            .scroll_64 = viewport.scroll_64,
            .view_height_64 = @intCast(@as(u64, viewport.size.height_px) * 64),
            .layout_serial = view.layout_serial,
            .incomplete = shortfall.glyphs_deferred + shortfall.glyphs_waiting + shortfall.glyphs_skipped > 0,
        };
        const order = win.prefetch.wanted(frame) orelse return;
        win.prefetch.ran(frame);
        const allocations = session.counting.count;
        for (order) |band| {
            const queued = view.prefetch(&session.text, &session.list, viewport, band);
            const sent = session.workers.sendMisses(&session.text.glyphs, .prefetch);
            if (queued > 0) log.debug("prefetch {t}: {d} glyphs, {d} sent", .{ band, queued, sent });
        }
        assert(session.counting.count == allocations);
    }

    /// Opens window `window` (its swapchain claimed, its format the display's) in the lowest free
    /// slot, showing `view` (a scroll measured in another lane is the caller's to convert,
    /// `convertArrived`, once the window has its size). Callers checked a slot is free.
    fn openWindow(session: *Session, window: sdl.Window, swapchain: platform.gpu.Swapchain, view: View, mapped: bool) Error!*Window {
        assert(swapchain.window.id == window.id);
        const lane = session.slots.claim(window.id).?; // `requestWindow` checked; the first window has slot 0.
        errdefer session.slots.release(lane);
        const win = &session.windows[lane];
        var state: FrameState = .{
            .window = window,
            .size = try window.sizePx(),
            .scale = window.displayScale(),
            .mode = session.mode,
            .system_scheme = session.system_scheme,
            .scheme = theme.resolve(session.mode, session.system_scheme),
            .status_line = true,
            .zoom = session.startup_zoom,
            .wrap_code = session.startup_wrap,
        };
        state.view = view;
        state.vim.keymap = &session.keymap;
        copySearch(&state.search, &session.shared_search);
        win.start(swapchain, state);
        win.mapped = mapped;
        win.refresh_period_ms = @intCast(@max(window.refreshPeriodNs() / std.time.ns_per_ms, 1));
        // The title names the shown file (for the compositor's window lists); the status line says the rest.
        win.titled = session.titleKey(view.doc);
        showTitle(window, session.docPath(view.doc));
        session.enteredView(win);
        assert(session.slots.isOpen(lane) and win.lane == lane);
        return win;
    }

    /// `:win [path]` (`requestWindow`): a new OS window showing the document where the asking
    /// window's view stands (§17 `win_no_path`), then the path in it as `:e` would. What fails is
    /// logged and said on the asking window's status line; nothing else changes. An OPEN's window
    /// (`open_doc`) draws nothing until its document is shown (`awaiting_open`, as the daemon's
    /// first window); if it can't be opened, the document shows in `origin` instead.
    fn openWindowFor(session: *Session, display: Display, request: *const WindowRequest) void {
        const begin = std.Io.Timestamp.now(session.io, .awake);
        if (!session.slots.isOpen(request.origin)) return log.info(":win: its window closed in the same batch of events", .{});
        const origin = &session.windows[request.origin];
        const win = session.createWindowFrom(display, origin) orelse {
            origin.setBufferNote(.withText(.cannot_open_window, 0, ""));
            if (request.open_doc) |id| {
                origin.wake.show = true;
                session.showWhenLoaded(origin, id);
            }
            return;
        };
        session.convertArrived(win, origin.lane);
        if (request.open_doc) |id| {
            win.awaiting_open = true;
            session.showWhenLoaded(win, id);
        } else if (request.path_len > 0) _ = session.showPath(win, request.path()); // A full table says so there.
        log.info("window {d} opened in {d:.2} ms ({d} open)", .{ win.lane, Phases.milliseconds(begin, std.Io.Timestamp.now(session.io, .awake)), session.slots.count() });
    }

    /// A new mapped window showing the document where `origin`'s view stands; null: SDL or the
    /// GPU refused it (logged).
    fn createWindowFrom(session: *Session, display: Display, origin: *Window) ?*Window {
        const window = sdl.Window.create(title_default, sdl.Window.size_default.width, sdl.Window.size_default.height, .shown) catch return null;
        const swapchain = display.gpu.claimWindow(window) catch {
            window.destroy();
            return null;
        };
        if (swapchain.format != display.format) {
            log.err("the new window's swapchain format {d} isn't the shared pipeline's {d}", .{ @backingInt(swapchain.format), @backingInt(display.format) });
            display.gpu.releaseWindow(swapchain);
            window.destroy();
            return null;
        }
        var copy: View = .{ .doc = origin.state.view.doc, .scroll_64 = origin.state.scrollSettled(), .hscroll = origin.state.view.hscroll, .pan = origin.state.view.pan };
        copy.hscroll.focused = null;
        copy.pan.focused = false;
        return session.openWindow(window, swapchain, copy, true) catch {
            display.gpu.releaseWindow(swapchain);
            window.destroy();
            return null;
        };
    }

    fn openRequestedWindow(session: *Session, display: Display) void {
        if (session.window_request) |*request| {
            session.openWindowFor(display, request);
            session.window_request = null;
        }
    }

    /// Closes the windows whose `FrameState.close` is set (close button, `q` on the last tab).
    /// False: the last window was among them in an instance started by `mdr file.md`, and the
    /// process ends. A daemon (`daemon`) keeps the last focused of them, hidden (§17
    /// `last_window`): its tabs and documents stay loaded, the socket serves, and the next OPEN
    /// maps it again, without claiming a window and swapchain anew (5–10 ms).
    fn closeRequested(session: *Session, display: Display, daemon: bool) bool {
        var closing: [limits.windows_max]document_view.Lane = undefined;
        var count: usize = 0;
        var open = session.slots.iterator();
        while (open.next()) |lane| {
            if (!session.windows[lane].state.close) continue;
            closing[count] = @intCast(lane);
            count += 1;
        }
        if (count == 0) return true;
        var kept: ?document_view.Lane = null;
        if (count == session.slots.count()) {
            if (!daemon) {
                log.info("the last window closed: ending the process", .{});
                return false;
            }
            kept = session.slots.lastFocused().?;
        }
        for (closing[0..count]) |lane| {
            if (lane != kept) session.closeWindow(display, &session.windows[lane]);
        }
        if (kept) |lane| session.hideWindow(&session.windows[lane]);
        assert(session.slots.count() >= 1);
        return true;
    }

    /// A daemon's last window, unmapped (`closeRequested`): modes end, an animation lands, and
    /// nothing is drawn into it until an OPEN maps it (`Wake.show`).
    fn hideWindow(session: *Session, win: *Window) void {
        assert(session.slots.count() == 1 and session.slots.isOpen(win.lane));
        win.leaveView();
        win.state.close = false;
        win.awaiting_open = false;
        if (win.mapped) win.state.window.hide();
        win.mapped = false;
        log.info("the last window closed: hidden, the daemon keeps serving", .{});
    }

    /// Destroys a window and frees its slot: its view's place is kept (Vim's last position), and
    /// its lane's layouts are released in every document, so a window taking the slot later finds
    /// none (a place left in this lane keeps its scroll as it is, `convertArrived`).
    fn closeWindow(session: *Session, display: Display, win: *Window) void {
        assert(session.slots.isOpen(win.lane));
        win.leaveView();
        session.parkPlace(win, &win.state.view);
        win.hints.close();
        for (&session.table.docs) |*doc| doc.content.releaseLane(win.lane);
        display.gpu.releaseWindow(win.swapchain);
        win.state.window.destroy();
        session.slots.release(win.lane);
        log.info("window {d} closed ({d} open)", .{ win.lane, session.slots.count() });
    }

    fn closeEveryWindow(session: *Session, display: Display) void {
        var open = session.slots.iterator();
        while (open.next()) |lane| {
            const win = &session.windows[lane];
            display.gpu.releaseWindow(win.swapchain);
            win.state.window.destroy();
        }
        session.slots = .{};
    }

    /// One event from SDL to the window it names, or to all of them. True: the process quits.
    fn dispatch(session: *Session, event: sdl.Event, woken: *bool) bool {
        switch (event) {
            .quit => return true,
            .wake => woken.* = true,
            .other => {},
            // Every window follows the desktop (a pinned mode ignores it until `:set bg=system`).
            .system_theme => |system_theme| {
                session.system_scheme = schemeOf(system_theme);
                var open = session.slots.iterator();
                while (open.next()) |lane| session.windows[lane].state.apply(event);
            },
            .window_focus_gained => |window| if (session.slots.find(window.id)) |lane| session.slots.noteFocus(lane),
            .window_close_requested, .window_exposed => |window| session.applyTo(window, event),
            .window_pixel_size => |resize| session.applyTo(resize.window, event),
            .window_display_scale => |rescale| session.applyTo(rescale.window, event),
            .key_press => |key| session.applyTo(key.window, event),
        }
        return false;
    }

    fn applyTo(session: *Session, window: sdl.Window, event: sdl.Event) void {
        // An event that outlived its window (queued, then `:q` closed it): dropped.
        const lane = session.slots.find(window.id) orelse return;
        session.windows[lane].state.apply(event);
    }

    /// A window's queued commands, run against the layout it shows (its lane).
    fn runCommands(session: *Session, win: *Window, home: ?[]const u8) void {
        const state = &win.state;
        session.resolveMarks(win);
        session.resolveOutline(win);
        session.resolveListing(win);
        session.resolveJumps(win);
        if (state.navigate_request) |request| {
            if (session.navigateTarget(win, request)) |scroll_64| {
                session.markJump(win); // `{ } [[ ]]` are jumps in Vim.
                state.navigateTo(scroll_64);
            } else state.navigate_request = null;
        }
        if (state.search_request) |request| session.resolveSearch(win, request);
        session.resolveHints(win);
        session.resolveCaret(win);
        session.publishPrimary(win);
        // Esc in normal mode hid the highlights: the note about them goes too.
        if (!state.search.highlight and state.vim.mode != .search and win.search_note != .none) {
            win.search_note = .none;
            state.status_dirty = true;
        }
        if (state.reload_requested) session.requestReload(state.view.doc);
        state.reload_requested = false;
        if (state.remote_images_request) |on| {
            session.setRemoteImages(on);
            state.remote_images_request = null;
        }
        if (state.details_toggle_requested) {
            session.toggleDetails(win);
            state.details_toggle_requested = false;
        }
        if (state.view_request) |request| session.runViewCommand(win, request, home);
        state.view_request = null;
    }

    /// One search and one theme mode for the process (§17 `search_scope`, `theme_scope`): what a
    /// window changed this batch goes to every other window, which draws again (its matches are
    /// found in its own layout on its next frame, `searchHighlights`).
    fn shareSearchAndMode(session: *Session) void {
        var open = session.slots.iterator();
        var search_from: ?document_view.Lane = null;
        var mode_from: ?document_view.Lane = null;
        while (open.next()) |lane| {
            const state = &session.windows[lane].state;
            if (!sameSearch(&state.search, &session.shared_search)) search_from = @intCast(lane);
            if (state.mode != session.mode) mode_from = @intCast(lane);
        }
        if (search_from) |from| copySearch(&session.shared_search, &session.windows[from].state.search);
        if (mode_from) |from| {
            session.mode = session.windows[from].state.mode;
            log.info("theme mode {t}", .{session.mode});
        }
        if (search_from == null and mode_from == null) return;
        open = session.slots.iterator();
        while (open.next()) |lane| {
            const state = &session.windows[lane].state;
            if (search_from != null and lane != search_from.?) {
                copySearch(&state.search, &session.shared_search);
                session.windows[lane].search_note = .none;
                state.dirty = true;
            }
            if (state.mode != session.mode) state.setMode(session.mode);
        }
    }

    /// After a batch of events: what the other threads sent (`onWake`, once for all windows) and
    /// the window's notes, status line and title.
    fn afterEvents(session: *Session, win: *Window, woken: bool) void {
        const state = &win.state;
        if (woken) {
            const wake = win.wake;
            if (wake.redraw) state.dirty = true;
            if (wake.status) state.status_dirty = true;
            if (wake.show and !win.mapped) {
                state.window.show();
                win.awaiting_open = true;
                win.mapped = true;
                state.dirty = true;
            }
            if (wake.raise) state.window.raise();
            win.wake = .{};
        }
        win.noteCommand();
        // The status line is composed with every frame: a change to what it says only asks for one.
        if (state.status_dirty) state.dirty = true;
        state.status_dirty = false;
        if (!std.meta.eql(win.titled, session.titleKey(state.view.doc))) {
            win.titled = session.titleKey(state.view.doc);
            showTitle(state.window, session.docPath(state.view.doc));
        }
    }

    /// Draws window `win` if it wants a frame. True: `--first-frame-and-exit` is done.
    fn drawWindow(session: *Session, display: Display, win: *Window, phases: *Phases, options: Options) Error!bool {
        const state = &win.state;
        if (win.awaiting_open) {
            // Keep the shown (empty) layout at the window's size, so the file is laid out once.
            _ = try session.layout(state.view.doc, win.lane, state.size.width_px, state.layoutScale(), refineFocus(state, session.page_params), state.wrap_code);
            if (session.openSettled(win)) win.awaiting_open = false;
        }
        if (!win.mapped or win.awaiting_open or !state.wantsFrame()) return false;
        state.tick(core.trace.nowNs(session.io));
        const shown = state.view.doc;
        var height_px = try session.layout(shown, win.lane, state.size.width_px, state.layoutScale(), refineFocus(state, session.page_params), state.wrap_code);
        const refine_pending = session.refineWindow(win, &height_px);
        session.syncHScroll(win);
        session.syncPan(win);
        session.syncCaret(win);
        state.setScrollMax(@as(i32, @intCast(height_px)) - @as(i32, @intCast(state.viewSize().height_px)));
        session.landPendingJump(win);
        const overlay_selected = if (win.outline.isOpen()) win.outline.selectedRow() else win.buffer_list.selectedRow();
        const viewport: document_view.Viewport = .{
            .size = state.viewSize(),
            .top_px = state.tabBarHeightPx(),
            .scale = state.layoutScale(),
            .scheme = state.scheme,
            .scroll_64 = state.view.scroll_64,
            .palette = &session.palettes,
            .raster_cap = .{
                .io = session.io,
                .deadline_ns = core.trace.nowNs(session.io) + limits.frame_raster_ns_max,
                .workers = session.workers_running,
            },
            .highlights = session.highlights(win),
            .hints = session.hintOverlay(win),
            .listing = session.listingRows(win),
            .listing_highlight = overlay_selected,
            .listing_anchor = overlay_selected,
            .listing_fill = drawColor(if (state.scheme == .dark) theme.visual_dark else theme.visual_light),
            .scrolls = .{ .entries = state.view.hscroll.entries(), .thumb = drawColor(if (state.scheme == .dark) style.scrollbar.thumb_dark else style.scrollbar.thumb_light) },
            .pan = panTransform(&state.view.pan),
            // Composed after everything above changed the frame's state, so it says what's drawn.
            .status = session.statusRow(win, options.home),
            .tab_bar = session.tabBarRow(win),
            .tab_underline = drawColor(if (state.scheme == .dark) style.tab_bar.underline_dark else style.tab_bar.underline_light),
        };
        const frame = session.buildFrame(shown, win.lane, viewport, &win.shortfall);
        // Only a frame showing a new version is timed (and, with MDR_TRACE, waited for).
        var present: platform.gpu.PresentTrace = .{ .io = session.io, .wait_gpu = options.trace };
        const stamp = &session.slot(shown).shown_stamp;
        if (stamp.*) |*pending| pending.built_ns = core.trace.nowNs(session.io);
        const result = try display.gpu.presentFrame(win.swapchain, display.renderer, frame, if (stamp.* != null) &present else null);
        // `.skipped` (minimised or occluded) keeps the frame dirty: it's drawn on the next expose,
        // and only a presented frame ends the cold-start measurement.
        if (result != .presented) return false;
        // Glyphs the deadline left out: draw again without waiting for an event (M3 task 7a),
        // unless the page is full of this screen's glyphs (more frames wouldn't add any). Glyphs
        // left to the workers redraw on their wake instead (M3 task 7b). While viewport-first
        // estimates remain (M9 task 2), draw the next refinement slice right away too.
        win.catching_up = (win.shortfall.glyphs_deferred > 0 and win.shortfall.glyphs_skipped == 0) or refine_pending;
        // A texture created this frame makes the layout stale: draw again so it drops the
        // placeholder (the image is already drawn over it this frame).
        state.dirty = win.catching_up or session.frame_images_changed;
        session.prefetchAround(win, viewport);
        session.notePresented(win);
        session.finishStamp(shown, &present, options.trace);
        if (!options.first_frame_and_exit) return false;
        phases.mark("first frame");
        phases.print();
        return true;
    }

    /// Builds the frame and checks the AGENTS.md rule: no allocation while building it. The
    /// counting allocator sees the app's allocators; the footprint, the arenas and faces that
    /// frame building can reach without one (`document_view.Footprint`). What the frame left out
    /// (already logged) goes to `shortfall_out`. Document `id` in layout lane `lane`.
    fn buildFrame(session: *Session, id: DocId, lane: document_view.Lane, viewport: document_view.Viewport, shortfall_out: *document_view.Shortfall) platform.gpu.Frame {
        const allocations = session.counting.count;
        const view = session.content(id);
        view.selectLane(lane);
        const footprint: document_view.Footprint = .of(&session.text, view);
        var shortfall: document_view.Shortfall = .{};
        session.frame_images_changed = false;
        var prepared = viewport;
        session.prepareFrameImages(id, lane, viewport, &prepared);
        const frame = view.buildFrame(&session.text, &session.list, prepared, &shortfall);
        session.sendMisses(&shortfall);
        assert(session.counting.count == allocations);
        assert(std.meta.eql(document_view.Footprint.of(&session.text, view), footprint));
        session.fillImageJobs(); // `prepare` may have queued a bitmap whose caches were evicted.
        if (shortfall.glyphs_skipped > 0) log.warn("the glyph atlas is full: {d} glyphs of this frame are not drawn", .{shortfall.glyphs_skipped});
        if (shortfall.instances_full) log.warn("the draw list is full ({d} quads): the rest of this frame is not drawn", .{limits.draw_instances_max});
        if (shortfall.segments_full) log.warn("the draw list has no clip segment left ({d}, one per code block or table in view): the rest of this frame is not drawn", .{limits.draw_segments_max});
        shortfall_out.* = shortfall;
        return frame;
    }
};

/// The startup job: everything that needs no GPU, from fonts to the first screen's glyphs.
/// Runs on a worker in window mode (overlapping `SDL_CreateGPUDevice`), inline when headless.
/// The worker owns `session` until it is joined; then the main thread does.
const Startup = struct {
    io: std.Io,
    counting: *core.CountingAllocator,
    path: ?[]const u8,
    cache_dir: ?[]const u8 = null,
    svg_font: ?[]const u8 = null,
    grammars: GrammarPaths = .{},
    session: *Session,
    /// Window mode: lay out and rasterise the first screen at this size. Null: headless.
    layout_at: ?struct { size: sdl.SizePx, scale: f32 },
    /// The parsed config file (DESIGN §9, ADR-095); lives on `run`'s stack until the worker is joined.
    config: *Config,
    result: Error!void = {},
    /// `session` was set up and must be torn down.
    ready: bool = false,
    /// Text setup and reading (Session.init does both), then the first layout and warm-up.
    durations_ms: [2]f64 = .{ 0, 0 },

    fn run(startup: *Startup) void {
        startup.result = startup.work();
        // The daemon never shows its warm-up document, laid out or not (the window was empty).
        if (startup.ready and startup.path == null) {
            if (startup.result) |_| startup.result = startup.session.showEmpty() else |_| {}
        }
    }

    fn work(startup: *Startup) Error!void {
        const begin = std.Io.Timestamp.now(startup.io, .awake);
        assert(!startup.ready); // Runs once.
        try startup.session.init(startup.io, startup.counting, startup.path, startup.cache_dir, startup.svg_font, startup.grammars, startup.config);
        startup.ready = true;
        const set_up = std.Io.Timestamp.now(startup.io, .awake);
        startup.durations_ms[0] = Phases.milliseconds(begin, set_up);
        const at = startup.layout_at orelse return;
        if (at.size.isEmpty()) return;
        const startup_focus: LayoutDocument.Focus = .{ .top_64 = 0, .height_64 = @as(i32, @intCast(at.size.height_px)) * 64 };
        _ = try startup.session.layout(0, 0, at.size.width_px, at.scale, startup_focus, startup.config.wrap);
        startup.session.content(0).warmGlyphs(&startup.session.text, &startup.session.list, .{
            .size = at.size,
            .scale = at.scale,
            .scheme = .light, // Glyph masks don't depend on the colour.
            .scroll_64 = 0,
        });
        startup.durations_ms[1] = Phases.milliseconds(set_up, std.Io.Timestamp.now(startup.io, .awake));
    }

    fn deinit(startup: *Startup) void {
        if (startup.ready) startup.session.deinit();
        startup.ready = false;
    }

    fn notePhases(startup: *const Startup, phases: *Phases) void {
        phases.note("fonts+read", startup.durations_ms[0]);
        phases.note("layout+warm", startup.durations_ms[1]);
    }
};

/// The startup thread, joined at most once (before the first frame, or before ADR-018's retry).
const Worker = struct {
    thread: ?std.Thread,

    fn join(worker: *Worker) void {
        if (worker.thread) |thread| thread.join();
        worker.thread = null;
    }
};

/// The result of reading the config before or after the single-instance claim (DESIGN §9,
/// ADR-099).
pub const ConfigLoad = struct {
    fingerprint: ipc.ConfigFingerprint = .{},
    /// The file was read and parsed with zero diagnostics and was not implicitly missing. Only a
    /// clean newcomer may replace a running instance on a config mismatch.
    clean: bool = false,
};

/// Reads the config file (DESIGN §9, ADR-095) into `config` and returns its fingerprint (the
/// bytes' hash, or `.missing`/`.unreadable`) and whether it is clean. A missing `config.toml` is
/// auto-generated from `default_config.writeFile` (after noting an existing legacy `mdr/config`)
/// and then read when `allow_generate` is true; an explicit `MDR_CONFIG` path (ADR-096) skips
/// generation and returns built-in defaults with a warning. A write or read failure warns and
/// leaves the internal defaults. Oversized or unreadable files are ignored with a warning; bad
/// lines are logged with their line numbers and skipped. Windowed startup only; the bytes live in
/// a stack buffer (`limits.config_bytes_max` + 1), so reading the config allocates nothing.
/// `clean` is false for a missing/unreadable/oversized file, any parse diagnostic, or a file that
/// was implicitly missing before generation.
pub fn loadConfig(io: std.Io, path: []const u8, allow_generate: bool, config: *Config) ConfigLoad {
    return loadConfigInner(io, path, allow_generate, true, config);
}

/// Reads an implicit config path for the single-instance claim without generating a missing file
/// and without warning about it: a launch that hands off to a running instance must not rewrite a
/// deleted implicit config (ADR-099). `finishConfigForInstance` generates the default after this
/// process actually becomes the instance.
pub fn loadConfigDeferred(io: std.Io, path: []const u8, config: *Config) ConfigLoad {
    return loadConfigInner(io, path, false, false, config);
}

fn loadConfigInner(io: std.Io, path: []const u8, allow_generate: bool, warn_missing: bool, config: *Config) ConfigLoad {
    var buffer: [limits.config_bytes_max + 1]u8 = undefined;
    var read = readConfigPath(io, path, &buffer);
    var was_present = switch (read) {
        .text, .failed => true,
        .missing => false,
    };
    switch (read) {
        .missing => {
            if (!allow_generate) {
                if (warn_missing) log.warn("cannot read config {s}: file not found", .{path});
                return .{ .fingerprint = .{ .kind = .missing }, .clean = false };
            }
            noteLegacyConfig(io, path);
            default_config.writeFile(io, path, false) catch |err| {
                switch (err) {
                    error.PathAlreadyExists, error.ConfigTooLong => log.warn("cannot generate config {s}: {t}", .{ path, err }),
                    else => {}, // `writeFile` already logged the failing syscall.
                }
                return .{ .fingerprint = .{ .kind = .missing }, .clean = false };
            };
            read = readConfigPath(io, path, &buffer);
            was_present = false; // Generated: an implicitly missing config is not clean.
        },
        .text, .failed => {},
    }
    const text = switch (read) {
        .text => |bytes| bytes,
        .missing => {
            log.warn("cannot read config {s}: file not found", .{path});
            return .{ .fingerprint = .{ .kind = .missing }, .clean = false };
        },
        .failed => return .{ .fingerprint = .{ .kind = .unreadable }, .clean = false },
    };
    if (text.len > limits.config_bytes_max) {
        log.warn("config {s} is larger than {d} bytes: ignored", .{ path, limits.config_bytes_max });
        return .{ .fingerprint = .{ .kind = .unreadable }, .clean = false };
    }
    const diagnostics = vim.config.parse(text, config);
    for (diagnostics.slice()) |diagnostic| {
        log.warn("{s}:{d}: {s}", .{ path, diagnostic.line, diagnostic.problem.message() });
    }
    if (diagnostics.dropped() > 0) log.warn("{s}: and {d} more config problem(s)", .{ path, diagnostics.dropped() });
    return .{
        .fingerprint = ipc.ConfigFingerprint.ofText(text),
        .clean = was_present and diagnostics.total == 0,
    };
}

/// The config loaded before the single-instance claim (DESIGN §8/§9, ADR-099): the parsed config,
/// its fingerprint and whether it is clean. A missing implicit file is not generated here; a
/// launch that hands off must not rewrite a deleted implicit config.
pub const ConfigState = struct {
    config: Config = .{},
    fingerprint: ipc.ConfigFingerprint = .{},
    clean: bool = false,
};

/// Loads the config for the single-instance claim without generating an implicit missing file.
pub fn loadConfigForClaim(io: std.Io, options: Options, state: *ConfigState) void {
    if (!loadsConfig(options)) return;
    const path = options.config_path orelse return;
    const loaded = if (options.config_explicit)
        loadConfig(io, path, false, &state.config) // Explicit MDR_CONFIG: never generated.
    else
        loadConfigDeferred(io, path, &state.config);
    state.fingerprint = loaded.fingerprint;
    state.clean = loaded.clean;
}

/// Runs once this process owns the instance (or runs standalone): generates an implicit missing
/// config and reloads it, updating the fingerprint, identity, lock record and startup theme.
pub fn finishConfigForInstance(io: std.Io, options: *Options, state: *ConfigState, identity: *ipc.Identity, instance: ?*const ipc.Instance) void {
    if (!loadsConfig(options.*)) return;
    const path = options.config_path orelse return;
    if (options.config_explicit or state.fingerprint.kind != .missing) return;
    const loaded = loadConfig(io, path, true, &state.config);
    state.fingerprint = loaded.fingerprint;
    state.clean = loaded.clean;
    if (!options.theme_given) options.theme_mode = startupThemeMode(options.*, &state.config);
    identity.config = loaded.fingerprint;
    identity.config_clean = loaded.clean;
    if (instance) |serving| serving.writeState(identity);
}

/// Reads the config file at `path` for a live reload: the same bounded read and parse as
/// `loadConfig`, but it never generates a missing file and returns null when the last good config
/// should be kept — the file is missing, unreadable, oversized, or reports any parse problem
/// (a typo mid-edit must not wipe the running settings). The bytes live in a stack buffer, so
/// reloading allocates nothing.
pub fn readExistingConfig(io: std.Io, path: []const u8, config: *Config) ?ipc.ConfigFingerprint {
    var buffer: [limits.config_bytes_max + 1]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(io, path, &buffer) catch |err| switch (err) {
        error.FileNotFound => {
            log.warn("cannot reload config {s}: file not found", .{path});
            return null;
        },
        else => {
            log.warn("cannot reload config {s}: {t}", .{ path, err });
            return null;
        },
    };
    if (text.len > limits.config_bytes_max) {
        log.warn("config {s} is larger than {d} bytes: ignored", .{ path, limits.config_bytes_max });
        return null;
    }
    const diagnostics = vim.config.parse(text, config);
    for (diagnostics.slice()) |diagnostic| {
        log.warn("{s}:{d}: {s}", .{ path, diagnostic.line, diagnostic.problem.message() });
    }
    if (diagnostics.dropped() > 0) log.warn("{s}: and {d} more config problem(s)", .{ path, diagnostics.dropped() });
    if (diagnostics.total > 0) return null; // Malformed: keep the last good config.
    return ipc.ConfigFingerprint.ofText(text);
}

const ConfigRead = union(enum) {
    text: []const u8,
    missing,
    failed,
};

/// Reads `path` into `buffer`; `.missing` is a normal absent file, other errors log a warning.
fn readConfigPath(io: std.Io, path: []const u8, buffer: *[limits.config_bytes_max + 1]u8) ConfigRead {
    const text = std.Io.Dir.cwd().readFile(io, path, buffer) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => {
            log.warn("cannot read config {s}: {t}", .{ path, err });
            return .failed;
        },
    };
    return .{ .text = text };
}

/// Logs the one-line deprecation notice when a legacy `mdr/config` sits beside `config.toml`.
/// The old file is never parsed.
fn noteLegacyConfig(io: std.Io, path: []const u8) void {
    const suffix = ".toml";
    if (!std.mem.endsWith(u8, path, suffix)) return;
    const legacy = path[0 .. path.len - suffix.len];
    const stat = std.Io.Dir.cwd().statFile(io, legacy, .{}) catch return;
    if (stat.kind != .file) return;
    log.warn("the legacy config file {s} is no longer read; {s} replaces it", .{ legacy, path });
}

test "familySlices: an empty list uses the default stack, a configured list copies in order" {
    var config: vim.config.Config = .{};
    var out: [limits.font_families_max][:0]const u8 = undefined;
    const defaults = familySlices(&config.fonts.body, &out, fonts.default_body_families[0..]);
    try std.testing.expectEqual(fonts.default_body_families.len, defaults.len);
    try std.testing.expectEqual(fonts.default_body_families[0..].ptr, defaults.ptr);
    _ = vim.config.parse("[fonts]\nbody = [\"Fira Sans\", \"Arial\"]\n", &config);
    const configured = familySlices(&config.fonts.body, &out, fonts.default_body_families[0..]);
    try std.testing.expectEqual(@as(usize, 2), configured.len);
    try std.testing.expectEqualStrings("Fira Sans", configured[0]);
    try std.testing.expectEqualStrings("Arial", configured[1]);
}

test "loadConfig reads options and keymaps from TOML" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/config.toml", .{tmp.sub_path});
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = path,
        .data = "theme = \"dark\"\nzoom = 1.25\nremote_images = false\nwrap = true\nmarkdown_only = false\n[keymap]\n\"J\" = \"5j\"\n",
    });
    var config: Config = .{};
    const loaded = loadConfig(io, path, true, &config);
    try std.testing.expectEqual(ipc.ConfigFingerprint.Kind.read, loaded.fingerprint.kind);
    try std.testing.expect(loaded.clean);
    try std.testing.expectEqualDeep(vim.config.ThemeChoice.dark, config.theme_choice);
    try std.testing.expectEqual(@as(f32, 1.25), config.zoom);
    try std.testing.expectEqual(false, config.remote_images);
    try std.testing.expectEqual(true, config.wrap);
    try std.testing.expectEqual(false, config.markdown_only);
    try std.testing.expectEqual(@as(u32, 1), config.keymap.len);
}

test "loadConfig generates a missing config.toml once and then reads it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/mdr/config.toml", .{tmp.sub_path});
    var config: Config = .{};
    const loaded = loadConfig(io, path, true, &config);
    try std.testing.expectEqual(ipc.ConfigFingerprint.Kind.read, loaded.fingerprint.kind);
    try std.testing.expect(!loaded.clean); // An implicitly missing (generated) config is not clean.
    // The generated snapshot selects `theme = "default"` — custom theme 0, not `.system`.
    try std.testing.expectEqualDeep(vim.config.ThemeChoice{ .custom = 0 }, config.theme_choice);
    try std.testing.expectEqual(@as(f32, 1), config.zoom);
    try std.testing.expect(config.remote_images and !config.wrap and config.markdown_only and config.keymap.len == 0);
    try std.testing.expectEqual(@as(u8, 1), config.themes_len);
    try std.testing.expectEqualStrings("default", config.themes[0].nameSlice());
    var read_buffer: [limits.config_bytes_max]u8 = undefined;
    const written = try std.Io.Dir.cwd().readFile(io, path, &read_buffer);
    try std.testing.expect(std.mem.indexOf(u8, written, "theme = \"default\"") != null);
    // A second load reads the edited file instead of regenerating over it.
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "zoom = 2.0\n" });
    var reloaded: Config = .{};
    const reread = loadConfig(io, path, true, &reloaded);
    try std.testing.expect(reread.clean);
    try std.testing.expectEqual(@as(f32, 2), reloaded.zoom);
    try std.testing.expectEqualDeep(vim.config.ThemeChoice.system, reloaded.theme_choice);
}

test "loadConfig ignores the legacy mdr/config and generates config.toml" {
    const log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = log_level;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/mdr/config.toml", .{tmp.sub_path});
    var legacy_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const legacy = try std.fmt.bufPrint(&legacy_buffer, ".zig-cache/tmp/{s}/mdr/config", .{tmp.sub_path});
    try tmp.dir.createDirPath(io, "mdr");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = legacy, .data = "set bg=dark\n" });
    var config: Config = .{};
    _ = loadConfig(io, path, true, &config);
    try std.testing.expectEqualDeep(vim.config.ThemeChoice{ .custom = 0 }, config.theme_choice);
    var read_buffer: [limits.config_bytes_max]u8 = undefined;
    const generated = try std.Io.Dir.cwd().readFile(io, path, &read_buffer);
    try std.testing.expect(std.mem.indexOf(u8, generated, "theme = \"default\"") != null);
    var old_buffer: [32]u8 = undefined;
    const old = try std.Io.Dir.cwd().readFile(io, legacy, &old_buffer);
    try std.testing.expectEqualStrings("set bg=dark\n", old);
}

test "loadConfig with allow_generate=false does not create a missing config" {
    const log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = log_level;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/explicit/config.toml", .{tmp.sub_path});
    var config: Config = .{};
    const loaded = loadConfig(io, path, false, &config);
    try std.testing.expectEqual(ipc.ConfigFingerprint.Kind.missing, loaded.fingerprint.kind);
    try std.testing.expect(!loaded.clean);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, path, .{}));
    try std.testing.expectEqualDeep(vim.config.ThemeChoice.system, config.theme_choice);
    try std.testing.expectEqual(@as(f32, 1), config.zoom);
    try std.testing.expect(config.remote_images and config.markdown_only);
    try std.testing.expectEqual(@as(u32, 0), config.keymap.len);
}

test "claim: a new launch with a diagnosed config hands off and leaves the lock fingerprint" {
    try platform.sdl.initHeadless();
    defer platform.sdl.deinit();
    const io = std.testing.io;
    const log_level = std.testing.log_level;
    std.testing.log_level = .err; // Expected config diagnostics and hand-off info.
    defer std.testing.log_level = log_level;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try std.Io.Dir.cwd().realPathFile(io, ".zig-cache/tmp", &root_buffer);
    const root = root_buffer[0..root_len];
    var run_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = try std.fmt.bufPrint(&run_buffer, "{s}/{s}/run", .{ root, tmp.sub_path });
    try std.Io.Dir.cwd().createDirPath(io, run_dir);
    var config_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const config_path = try std.fmt.bufPrint(&config_buffer, "{s}/{s}/mdr/config.toml", .{ root, tmp.sub_path });
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(config_path).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = config_path, .data = "this is not valid toml\n" });

    // The running instance serves clean config A ("zoom = 1.25\n").
    const valid_fp = ipc.ConfigFingerprint.ofText("zoom = 1.25\n");
    var running_identity = ipc.Identity.init(io, "1.0", config_path, valid_fp);
    running_identity.config_clean = true;
    var paths = try ipc.Paths.init(run_dir);
    var first = try ipc.claim(io, paths, null, &running_identity);
    try std.testing.expect(first == .instance);
    defer first.instance.release();
    const server = try std.testing.allocator.create(ipc.Server);
    defer std.testing.allocator.destroy(server);
    try server.start(io, &first.instance, try platform.sdl.registerWake());
    defer server.stop();

    // The newcomer loads the diagnosed file: fingerprint of the invalid bytes, not clean.
    var state: ConfigState = .{};
    const options: Options = .{ .path = "/tmp/doc.md", .config_path = config_path };
    loadConfigForClaim(io, options, &state);
    try std.testing.expectEqual(ipc.ConfigFingerprint.Kind.read, state.fingerprint.kind);
    try std.testing.expect(!state.clean);
    var newcomer = ipc.Identity.init(io, "1.0", config_path, state.fingerprint);
    newcomer.config_clean = state.clean;
    // A short replace timeout with no SIGTERM keeps a regression from signalling this test process.
    const result = try ipc.claimWithTimeouts(io, paths, .{ .path = "/tmp/doc.md", .flags = .{ .focus = true } }, &newcomer, .{
        .hand_off_ms = 500,
        .replace_ms = 50,
        .term_ms = 0,
        .signal = false,
    });
    try std.testing.expectEqual(ipc.Claim.handed_off, result);
    // The server received the handoff OPEN, never QUIT.
    var saw_open = false;
    var saw_quit = false;
    var guard: u32 = 0;
    while (!saw_open) : (guard += 1) {
        _ = try platform.sdl.waitEvent();
        while (server.popRequest()) |request| switch (request.kind) {
            .open => {
                saw_open = true;
                try std.testing.expectEqualStrings("/tmp/doc.md", request.path());
            },
            .quit => saw_quit = true,
            else => {},
        };
        try std.testing.expect(guard < 1000);
    }
    try std.testing.expect(!saw_quit);
    // The lock still holds config A.
    var stored_buffer: [limits.ipc_state_bytes_max]u8 = undefined;
    const stored = platform.ipc_socket.readContents(paths.lockPath(), &stored_buffer) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?ipc.StaleReason, null), ipc.staleReason(stored, &running_identity));
    try std.testing.expectEqual(ipc.StaleReason.config, ipc.staleReason(stored, &newcomer));
}

test "claim: an implicit missing config is not generated on handoff and is generated as instance" {
    try platform.sdl.initHeadless();
    defer platform.sdl.deinit();
    const io = std.testing.io;
    const log_level = std.testing.log_level;
    std.testing.log_level = .err; // Expected config diagnostics and hand-off info.
    defer std.testing.log_level = log_level;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try std.Io.Dir.cwd().realPathFile(io, ".zig-cache/tmp", &root_buffer);
    const root = root_buffer[0..root_len];
    var config_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const config_path = try std.fmt.bufPrint(&config_buffer, "{s}/{s}/xdg/mdr/config.toml", .{ root, tmp.sub_path });
    var run1_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const run1 = try std.fmt.bufPrint(&run1_buffer, "{s}/{s}/run1", .{ root, tmp.sub_path });
    try std.Io.Dir.cwd().createDirPath(io, run1);

    // A running instance serves config A, then the implicit config file is deleted.
    var running_identity = ipc.Identity.init(io, "1.0", config_path, ipc.ConfigFingerprint.ofText("zoom = 1.25\n"));
    running_identity.config_clean = true;
    var paths1 = try ipc.Paths.init(run1);
    var first = try ipc.claim(io, paths1, null, &running_identity);
    try std.testing.expect(first == .instance);
    var first_live = true;
    defer if (first_live) first.instance.release();
    const server = try std.testing.allocator.create(ipc.Server);
    defer std.testing.allocator.destroy(server);
    try server.start(io, &first.instance, try platform.sdl.registerWake());
    var server_live = true;
    defer if (server_live) server.stop();

    var options: Options = .{ .path = "/tmp/doc.md", .config_path = config_path };
    var state: ConfigState = .{};
    loadConfigForClaim(io, options, &state);
    try std.testing.expectEqual(ipc.ConfigFingerprint.Kind.missing, state.fingerprint.kind);
    try std.testing.expect(!state.clean);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, config_path, .{}));
    var newcomer = ipc.Identity.init(io, "1.0", config_path, state.fingerprint);
    newcomer.config_clean = state.clean;
    const result = try ipc.claimWithTimeouts(io, paths1, .{ .path = "/tmp/doc.md", .flags = .{ .focus = true } }, &newcomer, .{
        .hand_off_ms = 500,
        .replace_ms = 50,
        .term_ms = 0,
        .signal = false,
    });
    try std.testing.expectEqual(ipc.Claim.handed_off, result);
    var saw_open = false;
    var guard: u32 = 0;
    while (!saw_open) : (guard += 1) {
        _ = try platform.sdl.waitEvent();
        while (server.popRequest()) |request| {
            if (request.kind == .open) saw_open = true;
        }
        try std.testing.expect(guard < 1000);
    }
    // A handed-off launch never writes the missing implicit config.
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, config_path, .{}));
    var stored_buffer: [limits.ipc_state_bytes_max]u8 = undefined;
    const stored = platform.ipc_socket.readContents(paths1.lockPath(), &stored_buffer) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?ipc.StaleReason, null), ipc.staleReason(stored, &running_identity));

    server.stop();
    server_live = false;
    first.instance.release();
    first_live = false;

    // Once this process becomes the instance, the implicit default is generated and loaded, and
    // the fingerprint, identity, lock record and startup theme are updated.
    var run2_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const run2 = try std.fmt.bufPrint(&run2_buffer, "{s}/{s}/run2", .{ root, tmp.sub_path });
    try std.Io.Dir.cwd().createDirPath(io, run2);
    var paths2 = try ipc.Paths.init(run2);
    var state2: ConfigState = .{};
    loadConfigForClaim(io, options, &state2);
    try std.testing.expectEqual(ipc.ConfigFingerprint.Kind.missing, state2.fingerprint.kind);
    try std.testing.expect(!state2.clean);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, config_path, .{}));
    var second_identity = ipc.Identity.init(io, "1.0", config_path, state2.fingerprint);
    second_identity.config_clean = state2.clean;
    var second = try ipc.claim(io, paths2, null, &second_identity);
    try std.testing.expect(second == .instance);
    defer second.instance.release();
    options.theme_mode = .light; // The pre-claim missing config left the startup mode at system.
    finishConfigForInstance(io, &options, &state2, &second_identity, &second.instance);
    const generated = try std.Io.Dir.cwd().statFile(io, config_path, .{});
    try std.testing.expectEqual(std.Io.File.Kind.file, generated.kind);
    try std.testing.expectEqual(ipc.ConfigFingerprint.Kind.read, state2.fingerprint.kind);
    try std.testing.expectEqualDeep(vim.config.ThemeChoice{ .custom = 0 }, state2.config.theme_choice);
    try std.testing.expect(!state2.clean); // Generated from an implicitly missing file.
    try std.testing.expect(ipc.ConfigFingerprint.eql(second_identity.config, state2.fingerprint));
    try std.testing.expectEqual(theme.Mode.system, options.theme_mode); // default snapshot follows desktop
    var stored2_buffer: [limits.ipc_state_bytes_max]u8 = undefined;
    const stored2 = platform.ipc_socket.readContents(paths2.lockPath(), &stored2_buffer) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?ipc.StaleReason, null), ipc.staleReason(stored2, &second_identity));
}

test "startupThemeMode maps config choices and keeps the CLI theme" {
    var config: vim.config.Config = .{};
    const windowed: Options = .{ .path = "a.md" };
    try std.testing.expectEqual(theme.Mode.system, startupThemeMode(windowed, &config));
    config.theme_choice = .light;
    try std.testing.expectEqual(theme.Mode.light, startupThemeMode(windowed, &config));
    config.theme_choice = .dark;
    try std.testing.expectEqual(theme.Mode.dark, startupThemeMode(windowed, &config));
    config.theme_choice = .{ .custom = 0 };
    try std.testing.expectEqual(theme.Mode.system, startupThemeMode(windowed, &config));
    const cli: Options = .{ .path = "a.md", .theme_mode = .light, .theme_given = true };
    try std.testing.expectEqual(theme.Mode.light, startupThemeMode(cli, &config));
}

test "loadsConfig skips headless renders" {
    try std.testing.expect(loadsConfig(.{ .path = "a.md" }));
    try std.testing.expect(loadsConfig(.{ .path = null }));
    try std.testing.expect(!loadsConfig(.{ .path = "a.md", .first_frame_and_exit = true }));
    try std.testing.expect(!loadsConfig(.{
        .path = "a.md",
        .render_png = .{ .output_path = "out.png", .width_px = 900 },
    }));
}

/// Whether `path` has one of the extensions `markdown_only` accepts: `.md`, `.markdown` or
/// `.txt`, compared case-insensitively on the file name.
pub fn allowedMarkdownPath(path: []const u8) bool {
    const name = std.fs.path.basename(path);
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return false;
    const ext = name[dot + 1 ..];
    return std.ascii.eqlIgnoreCase(ext, "md") or
        std.ascii.eqlIgnoreCase(ext, "markdown") or
        std.ascii.eqlIgnoreCase(ext, "txt");
}

/// A missing, unreadable, non-Markdown (when `markdown_only`) or oversized file is reported
/// before any SDL or GPU work (and, from main.zig, before handing it to a running instance).
pub fn checkDocument(io: std.Io, path: []const u8, markdown_only: bool) Error!void {
    if (markdown_only and !allowedMarkdownPath(path)) {
        log.warn("{s} is not a Markdown file (markdown_only accepts .md, .markdown and .txt)", .{path});
        return error.DocumentOpen;
    }
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| {
        log.err("cannot open {s}: {t}", .{ path, err });
        return error.DocumentOpen;
    };
    if (stat.kind != .file) {
        log.err("{s} is not a file ({t})", .{ path, stat.kind });
        return error.DocumentOpen;
    }
    if (stat.size > limits.doc_bytes_max) {
        log.err("{s} is {d} bytes; the limit is {d}", .{ path, stat.size, limits.doc_bytes_max });
        return error.DocumentTooLarge;
    }
}

/// A limit, not an assert: the width and scale come from the command line.
fn checkRenderSize(render_png: RenderPng) Error!void {
    const problem = renderSizeProblem(render_png) orelse return;
    switch (problem) {
        .scale => log.err("--scale must be in [{d}, {d}] (got {d})", .{ limits.display_scale_min, limits.display_scale_max, render_png.scale }),
        .width => log.err("--width must be 1..{d} px (got {d})", .{ limits.render_png_width_px_max, render_png.width_px }),
        .physical_width => log.err("--width × --scale must be 1..{d} px (got {d})", .{ limits.render_png_width_px_max, render_png.widthPhysicalPx() }),
    }
    return error.RenderTooLarge;
}

const RenderSizeProblem = enum { scale, width, physical_width };

/// Which bound `render_png` breaks, if any. Each value is checked on its own before they're
/// multiplied, so no input can overflow the product (a NaN scale fails the first check).
fn renderSizeProblem(render_png: RenderPng) ?RenderSizeProblem {
    if (!(render_png.scale >= limits.display_scale_min and render_png.scale <= limits.display_scale_max)) return .scale;
    if (render_png.width_px == 0 or render_png.width_px > limits.render_png_width_px_max) return .width;
    const width_px = render_png.widthPhysicalPx();
    if (width_px == 0 or width_px > limits.render_png_width_px_max) return .physical_width;
    return null;
}

test renderSizeProblem {
    const at = struct {
        fn size(width_px: u32, scale: f32) RenderPng {
            return .{ .output_path = "x.png", .width_px = width_px, .scale = scale };
        }
    };
    try std.testing.expectEqual(null, renderSizeProblem(at.size(900, 1.25)));
    // Each of these crashed or overflowed before being refused (M1 review).
    try std.testing.expectEqual(.width, renderSizeProblem(at.size(std.math.maxInt(u32), 1)));
    try std.testing.expectEqual(.width, renderSizeProblem(at.size(2_000_000_000, 4)));
    try std.testing.expectEqual(.scale, renderSizeProblem(at.size(900, 0.06)));
    try std.testing.expectEqual(.scale, renderSizeProblem(at.size(900, std.math.nan(f32))));
    try std.testing.expectEqual(.width, renderSizeProblem(at.size(0, 1)));
    try std.testing.expectEqual(.physical_width, renderSizeProblem(at.size(8000, 2)));
}

/// Creates the device. If narrowing the Vulkan drivers left none that works, retries once with
/// all of them, but only while that is still safe (ADR-018: no other thread may call getenv).
/// The startup worker calls getenv (fontconfig), so it is joined first. Measured with a glob that
/// matches nothing: mdr then has one thread again, so the retry runs.
fn createGpu(io: std.Io, narrowing: *platform.vulkan_drivers.Narrowing, worker: ?*Worker) Error!Gpu {
    return Gpu.create(builtin.mode == .debug) catch |err| {
        const glob = switch (narrowing.*) {
            .narrowed => |glob| glob,
            .user_choice, .unknown, .widened => return err,
        };
        if (worker) |running| running.join();
        platform.vulkan_drivers.widen(io) catch {
            log.err("no GPU with Vulkan drivers {s}, and other threads are running, so retrying " ++
                "with all drivers isn't safe; run with VK_LOADER_DRIVERS_SELECT='*'", .{glob});
            return err;
        };
        narrowing.* = .{ .widened = glob };
        log.warn("no GPU with Vulkan drivers {s}; retrying with all drivers", .{glob});
        return Gpu.create(builtin.mode == .debug);
    };
}

/// What the loop needs to open, draw and close windows: one quad pipeline serves every window
/// (M4 task 5d-2: a window costs its swapchain, not a pipeline), so every swapchain must have the
/// format it was built for.
const Display = struct {
    gpu: Gpu,
    renderer: *platform.gpu.QuadRenderer,
    format: @FieldType(platform.gpu.Swapchain, "format"),
};

/// The window loop (M4 task 5d-2): draws every window that wants a frame, blocks for events
/// (idle = 0 % CPU), routes each to its window, runs each window's commands, then opens and
/// closes windows and takes what the other threads sent. Owns every window from here: the first
/// one (`window`, `swapchain`) and those `:win` opens are all closed when it returns.
fn runWindow(
    gpu: Gpu,
    window: sdl.Window,
    swapchain: platform.gpu.Swapchain,
    renderer: *platform.gpu.QuadRenderer,
    session: *Session,
    narrowing: platform.vulkan_drivers.Narrowing,
    phases: *Phases,
    options: Options,
) Error!void {
    const display: Display = .{ .gpu = gpu, .renderer = renderer, .format = swapchain.format };
    session.mode = options.theme_mode;
    session.system_scheme = schemeOf(sdl.systemTheme());
    const image_scheme = theme.resolve(session.mode, session.system_scheme);
    if (image_scheme != session.image_scheme) session.planImagesAt(image_scheme);
    // The daemon's window is unmapped until the first OPEN: nothing to draw into until then.
    const first = session.openWindow(window, swapchain, .{}, options.path != null) catch |err| {
        gpu.releaseWindow(swapchain);
        window.destroy();
        return err;
    };
    defer session.closeEveryWindow(display);
    log.debug("vulkan drivers {f}, video {s}, gpu {s}, present {t}, {d}x{d} px, scale {d}, {t}", .{
        NarrowingFormat{ .narrowing = narrowing }, sdl.videoDriver(),
        gpu.driverName(),                          swapchain.present_mode,
        first.state.size.width_px,                 first.state.size.height_px,
        first.state.scale,                         first.state.scheme,
    });
    while (true) {
        if (session.quit_requested) return;
        var open = session.slots.iterator();
        while (open.next()) |lane| {
            if (try session.drawWindow(display, &session.windows[lane], phases, options)) return; // `--first-frame-and-exit`
        }
        // Block for one event, then drain everything already queued before drawing again, so a
        // burst (an interactive resize sends one event per configure) costs one frame, not one each.
        // While a window catches up on deferred glyphs, only take what is queued (each such frame
        // rasterises ≥ 1 glyph, so this ends); while one animates, wait one refresh at most.
        var catching_up = false;
        var wait_ms: ?u31 = null;
        open = session.slots.iterator();
        while (open.next()) |lane| {
            const win = &session.windows[lane];
            catching_up = catching_up or win.catching_up;
            win.catching_up = false;
            if (win.mapped and win.state.animating()) wait_ms = @min(wait_ms orelse win.refresh_period_ms, win.refresh_period_ms);
        }
        var woken = false;
        var quit = false;
        const allocations = session.counting.count; // Input handling allocates nothing (M4 exit).
        if (!catching_up) {
            if (wait_ms) |timeout_ms| {
                // Animating: the next frame one refresh from now (a mailbox swapchain doesn't wait
                // for vsync), or sooner if a key arrives.
                if (sdl.waitEventTimeout(timeout_ms)) |event| quit = session.dispatch(event, &woken);
            } else quit = session.dispatch(try sdl.waitEvent(), &woken);
        }
        while (sdl.pollEvent()) |event| quit = session.dispatch(event, &woken) or quit;
        if (quit) return log.info("asked to quit: closing every window", .{});
        open = session.slots.iterator();
        while (open.next()) |lane| session.runCommands(&session.windows[lane], options.home);
        assert(session.counting.count == allocations);
        session.shareSearchAndMode();
        session.refreshImageScheme();
        session.openRequestedWindow(display); // `:win`
        if (!session.closeRequested(display, options.path == null)) return; // The last window closed.
        if (woken) session.onWake();
        if (session.quit_requested) return;
        session.openRequestedWindow(display); // An OPEN asking for a new window.
        open = session.slots.iterator();
        while (open.next()) |lane| session.afterEvents(&session.windows[lane], woken);
    }
}

/// `:e`'s argument as a path to resolve (DESIGN §9): absolute as typed, `~/…` from `home`, else
/// relative to the directory of `base` (the shown document; the working directory without one).
/// Null: longer than `buffer`.
fn editPath(buffer: []u8, argument: []const u8, base: []const u8, home: ?[]const u8) ?[]const u8 {
    assert(argument.len > 0);
    if (argument[0] == '/') return if (argument.len <= buffer.len) argument else null;
    if (home) |dir| if (std.mem.startsWith(u8, argument, "~/")) {
        return std.fmt.bufPrint(buffer, "{s}{s}", .{ dir, argument[1..] }) catch null;
    };
    const dir = std.fs.path.dirname(base) orelse return if (argument.len <= buffer.len) argument else null;
    return std.fmt.bufPrint(buffer, "{s}/{s}", .{ dir, argument }) catch null;
}

test "a deleting buffer waits until no job is in flight and no image job remains" {
    try std.testing.expect(deleteReady(true, false, 0));
    try std.testing.expect(!deleteReady(true, true, 0));
    try std.testing.expect(!deleteReady(true, false, 1));
    try std.testing.expect(!deleteReady(false, false, 0));
}

test editPath {
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("/p/docs/b.md", editPath(&buffer, "docs/b.md", "/p/README.md", "/home/u").?);
    try std.testing.expectEqualStrings("/p/../c.md", editPath(&buffer, "../c.md", "/p/README.md", null).?);
    try std.testing.expectEqualStrings("/abs/x.md", editPath(&buffer, "/abs/x.md", "/p/README.md", "/home/u").?);
    try std.testing.expectEqualStrings("/home/u/notes.md", editPath(&buffer, "~/notes.md", "/p/README.md", "/home/u").?);
    try std.testing.expectEqualStrings("/p/~/notes.md", editPath(&buffer, "~/notes.md", "/p/a.md", null).?); // No home known: a name.
    try std.testing.expectEqualStrings("a.md", editPath(&buffer, "a.md", "", null).?); // The daemon: the working directory.
    try std.testing.expectEqual(null, editPath(buffer[0..8], "long-name.md", "/p/a.md", null));
}

/// The 1-based line holding byte `offset`, from each line's first byte (`line_starts[0] == 0`).
fn lineOf(line_starts: []const u32, offset: u32) u32 {
    assert(line_starts.len > 0 and line_starts[0] == 0);
    // The number of line starts ≤ offset, by bisection.
    var low: usize = 0;
    var high: usize = line_starts.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (line_starts[middle] <= offset) low = middle + 1 else high = middle;
    }
    return @intCast(low);
}

test lineOf {
    const starts = [_]u32{ 0, 10, 11, 30 };
    try std.testing.expectEqual(@as(u32, 1), lineOf(&starts, 0));
    try std.testing.expectEqual(@as(u32, 1), lineOf(&starts, 9));
    try std.testing.expectEqual(@as(u32, 2), lineOf(&starts, 10));
    try std.testing.expectEqual(@as(u32, 3), lineOf(&starts, 11));
    try std.testing.expectEqual(@as(u32, 4), lineOf(&starts, 500));
}

fn promptOf(direction: search_mod.Direction) u8 {
    return if (direction == .forward) '/' else '?';
}

/// The window's viewport in the document's content coordinates (M9 task 2), for viewport-first
/// layout and refinement.
fn refineFocus(state: *const FrameState, page_params: layout_page.Params) LayoutDocument.Focus {
    const page = layout_page.initWith(state.size.width_px, state.layoutScale(), page_params);
    return .{
        .top_64 = state.view.scroll_64 - page.padding_64,
        .height_64 = @as(i32, @intCast(state.viewSize().height_px)) * 64,
    };
}

/// A caret end held across in-place layout refinement (M9 task 2): the top-level block's memo key
/// and its place, the text's ordinal within the block, and the byte. Compaction can move a text's
/// index, so `restoreCaretPos` finds it again by the block and ordinal.
const HeldCaretPos = struct { key: u64, near: u32, ordinal: u32, byte: u32 };

fn holdCaretPos(document: *const LayoutDocument, pos: ?layout_caret.Pos) ?HeldCaretPos {
    const p = pos orelse return null;
    if (p.text >= document.counts.texts) return null;
    const index = layout_caret.laidOfText(document, p.text);
    const laid = document.laid[index];
    return .{ .key = laid.key, .near = index, .ordinal = p.text - laid.from.texts, .byte = p.byte };
}

fn restoreCaretPos(document: *const LayoutDocument, held: ?HeldCaretPos) ?layout_caret.Pos {
    const h = held orelse return null;
    const index = document.findLaid(h.key, h.near) orelse return null;
    const laid = document.laid[index];
    const text = laid.from.texts + h.ordinal;
    if (text < laid.from.texts or text >= laid.to.texts) return null;
    return layout_caret.snap(document, .{ .text = text, .byte = h.byte });
}

/// The window's height in physical 1/64 px (no window is taller than the largest render).
fn viewHeight64(state: *const FrameState) i32 {
    return @as(i32, @min(state.size.height_px, limits.render_png_height_px_max)) * 64;
}

/// The next frame's diagram transform (`render.block_draw.Pan`): an identity pan draws nothing
/// special, so the renderer keeps its ordinary path.
fn panTransform(pan: *const pan_mod.Pan) render.block_draw.Pan {
    if (!pan.transformed()) return .{};
    return .{ .diagram = pan.diagram, .zoom = pan.zoom, .offset_x_64 = pan.offset_x_64, .offset_y_64 = pan.offset_y_64 };
}

fn drawColor(color: theme.Rgba8) render.draw_list.Rgba8 {
    return .{ .r = color.r, .g = color.g, .b = color.b, .a = color.a };
}

/// The document's states the title shows (`showTitle`).
/// One finished job, as `fileIsBack` sees it.
const JobRead = struct { from_file: bool, read: bool, epoch: u32, gone_epoch: u32 };

/// Whether a finished job shows that a file reported gone is back. Only reading the file does: a
/// streamed buffer's version says nothing about the disk, while a read that found the buffer's
/// text (`same_as_buffer`, not shown) does. The job launched last before the delete may have read
/// the file before it went.
fn fileIsBack(job: JobRead) bool {
    return job.from_file and job.read and job.epoch != job.gone_epoch;
}

test fileIsBack {
    // nvim streams, the file is rm'd: the next keystroke's version doesn't bring it back.
    try std.testing.expect(!fileIsBack(.{ .from_file = false, .read = true, .epoch = 8, .gone_epoch = 7 }));
    // `:w` recreates it with the buffer's text: the read (skipped as `same_as_buffer`) does.
    try std.testing.expect(fileIsBack(.{ .from_file = true, .read = true, .epoch = 8, .gone_epoch = 7 }));
    // A save's reload in flight when the file went: read before the delete.
    try std.testing.expect(!fileIsBack(.{ .from_file = true, .read = true, .epoch = 7, .gone_epoch = 7 }));
    // Still missing on disk.
    try std.testing.expect(!fileIsBack(.{ .from_file = true, .read = false, .epoch = 8, .gone_epoch = 7 }));
}

const StatusNotes = struct { gone: bool, layout_failed: bool, search: search_mod.Note, hint: hints_mod.Note, buffer: ?docs.Message };

/// "mdr — README.md": the shown file's name (the daemon's empty document: "mdr").
fn showTitle(window: sdl.Window, path: []const u8) void {
    var title: [title_default.len + " — ".len + limits.ipc_path_bytes_max + 1]u8 = undefined;
    const name = std.fs.path.basename(path);
    const shown = if (name.len == 0)
        std.mem.printSentinel(&title, "{s}", .{title_default}, 0) catch unreachable // Sized for the longest name.
    else
        std.mem.printSentinel(&title, "{s} — {s}", .{ title_default, name }, 0) catch unreachable;
    window.setTitle(shown);
}

/// The whole document in one offscreen frame, read back and written as a PNG (DESIGN §7).
fn runHeadless(io: std.Io, gpu: Gpu, session: *Session, scheme: theme.Scheme, render_png: RenderPng) Error!void {
    const width_px = render_png.widthPhysicalPx();
    assert(width_px > 0 and width_px <= limits.render_png_width_px_max); // checkRenderSize
    // The startup job planned images before the theme was known (`--theme` is resolved here):
    // re-plan so a `<picture>` picks the source for the requested scheme (M5 task 4).
    session.planImagesAt(scheme);
    // Headless has no worker threads: decode the document's images here, before the layout whose
    // reserved boxes they size (M5 task 1c).
    session.images.decodeSync(io, session.content(0).shown());
    const height_px = try session.layout(0, 0, width_px, render_png.scale, null, false);
    if (height_px > limits.render_png_height_px_max) {
        log.err("the document is {d} px tall; headless renders stop at {d} px (tiling is not implemented)", .{ height_px, limits.render_png_height_px_max });
        return error.RenderTooLarge;
    }
    const size: sdl.SizePx = .{ .width_px = width_px, .height_px = @max(height_px, 1) };
    const offscreen = try gpu.createOffscreen(size);
    defer gpu.destroyOffscreen(offscreen);
    var renderer = try gpu.createOffscreenRenderer();
    defer renderer.destroy();
    var shortfall: document_view.Shortfall = .{};
    const frame = session.buildFrame(0, 0, .{ .size = size, .scale = render_png.scale, .scheme = scheme, .scroll_64 = 0, .palette = &session.palettes }, &shortfall);
    const rgba = try gpu.renderAndRead(offscreen, &renderer, frame);
    defer gpu.unmapOffscreen(offscreen);
    try writePng(io, session.counting.allocator(), render_png.output_path, size, rgba);
    // The PNG is written for inspection, but a render that left something out fails (goldens
    // and scripts must not pass on a truncated image; the warning above says what).
    if (shortfall.any()) return error.RenderIncomplete;
}

fn writePng(io: std.Io, gpa: std.mem.Allocator, path: []const u8, size: sdl.SizePx, rgba: []const u8) Error!void {
    assert(!size.isEmpty());
    assert(rgba.len == @as(usize, size.width_px) * size.height_px * 4);
    const header: render.png.Header = .{ .width_px = size.width_px, .height_px = size.height_px };
    // One-shot mode: the scratch lives until the process exits (startup allocation, allowed).
    const scratch_bytes = render.png.encodeScratchBytes(header);
    const scratch = gpa.alloc(u8, scratch_bytes) catch {
        log.err("out of memory for the PNG encoder's {d} bytes of scratch", .{scratch_bytes});
        return error.OutOfMemory;
    };
    defer gpa.free(scratch);
    // Written under a temporary name and renamed at the end, so a failure leaves no partial file.
    var atomic = std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true }) catch |err| {
        log.err("cannot create {s}: {t}", .{ path, err });
        return error.OutputCreate;
    };
    defer atomic.deinit(io);
    var buffer: [64 * 1024]u8 = undefined;
    var file_writer = std.Io.File.Writer.init(atomic.file, io, &buffer);
    render.png.encode(&file_writer.interface, header, rgba, scratch) catch |err| switch (err) {
        error.PngTooLarge => {
            log.err("{s}: the compressed image passed the encoder's bound", .{path});
            return error.PngTooLarge;
        },
        error.WriteFailed => return logWriteFailed(path, file_writer.err),
    };
    file_writer.interface.flush() catch return logWriteFailed(path, file_writer.err);
    atomic.replace(io) catch |err| {
        log.err("cannot rename the finished PNG to {s}: {t}", .{ path, err });
        return error.OutputCreate;
    };
}

fn logWriteFailed(path: []const u8, cause: ?std.Io.File.Writer.Error) error{WriteFailed} {
    if (cause) |err| log.err("cannot write {s}: {t}", .{ path, err }) else log.err("cannot write {s}", .{path});
    return error.WriteFailed;
}

const NarrowingFormat = struct {
    narrowing: platform.vulkan_drivers.Narrowing,

    pub fn format(value: NarrowingFormat, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (value.narrowing) {
            .user_choice => |name| try writer.print("(user's choice: {s} is set)", .{name}),
            .unknown => try writer.writeAll("(all)"),
            .narrowed => |glob| try writer.writeAll(glob),
            .widened => |glob| try writer.print("(all, after {s} found no device)", .{glob}),
        }
    }
};

/// Startup phase timestamps for `--first-frame-and-exit`. Fixed capacity, on the stack.
const Phases = struct {
    io: std.Io,
    start: std.Io.Timestamp,
    names: [phases_max][]const u8 = undefined,
    times: [phases_max]std.Io.Timestamp = undefined,
    count: u8 = 0,
    /// Work that ran on the startup worker, in parallel with the phases above.
    note_names: [notes_max][]const u8 = undefined,
    note_ms: [notes_max]f64 = undefined,
    note_count: u8 = 0,

    const notes_max = 4;

    fn note(phases: *Phases, name: []const u8, duration_ms: f64) void {
        std.debug.assert(phases.note_count < notes_max);
        phases.note_names[phases.note_count] = name;
        phases.note_ms[phases.note_count] = duration_ms;
        phases.note_count += 1;
    }

    /// Not an input-driven capacity (so not in limits.zig): bounded by the `mark` calls in `run`.
    const phases_max = 12;

    fn mark(phases: *Phases, name: []const u8) void {
        std.debug.assert(phases.count < phases_max);
        phases.names[phases.count] = name;
        phases.times[phases.count] = std.Io.Timestamp.now(phases.io, .awake);
        phases.count += 1;
    }

    /// Prints each phase's own duration, then the total since `start`.
    fn print(phases: *const Phases) void {
        std.debug.assert(phases.count > 0);
        var previous = phases.start;
        for (phases.names[0..phases.count], phases.times[0..phases.count]) |name, time| {
            std.debug.print("{s:>12}: {d:7.2} ms\n", .{ name, milliseconds(previous, time) });
            previous = time;
        }
        std.debug.print("{s:>12}: {d:7.2} ms\n", .{ "total", milliseconds(phases.start, previous) });
        for (phases.note_names[0..phases.note_count], phases.note_ms[0..phases.note_count]) |name, duration_ms| {
            std.debug.print("{s:>12}: {d:7.2} ms (startup worker, in parallel)\n", .{ name, duration_ms });
        }
    }

    fn milliseconds(from: std.Io.Timestamp, to: std.Io.Timestamp) f64 {
        return @as(f64, @floatFromInt(from.durationTo(to).toNanoseconds())) / 1e6;
    }
};

/// A minimal `Session` for the config-reload tests: only the fields `reloadConfig` and
/// `applyConfig` reach are set. The document table is zeroed (every slot empty, so `setRemoteImages`
/// walks over no loaded document), no window is open (so the per-window loops do nothing), the
/// watcher and workers are off (so `refreshConfigWatch` and `fillImageJobs` are no-ops), and the
/// config pointer lives on the caller's stack. `deinit` releases the store and the table.
const ReloadSession = struct {
    session: Session,
    table: *Table,

    fn init(io: std.Io, config: *Config) !ReloadSession {
        const table = try std.testing.allocator.create(Table);
        errdefer std.testing.allocator.destroy(table);
        table.* = undefined;
        @memset(std.mem.asBytes(table), 0);
        return .{
            .session = .{
                .counting = undefined,
                .io = io,
                .text = undefined,
                .list = undefined,
                .windows = undefined,
                .config = config,
                .table = table,
                .images = images_mod.Store.init(io, null),
                .keymap = .{},
                .startup_zoom = 1,
                .startup_wrap = false,
                .page_params = .{},
                .mode = .system,
                .theme_given = false,
                .workers_running = false,
                .watcher_running = false,
                .slots = .{},
                .font_reload_pending = false,
                .font_reload_phase = .idle,
            },
            .table = table,
        };
    }

    fn deinit(self: *ReloadSession) void {
        self.session.images.deinit();
        std.testing.allocator.destroy(self.table);
    }
};

test "diffConfig reports only changed key groups" {
    const old: Config = .{};
    // Each `parse` resets the config to defaults first, so `new` changes exactly one group.
    var new: Config = .{};
    _ = vim.config.parse("theme = \"dark\"\n", &new);
    var diff = diffConfig(&old, &new);
    try std.testing.expect(diff.theme_choice);
    try std.testing.expect(diff.remote_images == null and diff.zoom == null and diff.wrap == null and !diff.layout and !diff.fonts and !diff.keymap);

    new = .{};
    _ = vim.config.parse("remote_images = false\n", &new);
    diff = diffConfig(&old, &new);
    try std.testing.expect(!diff.theme_choice and diff.zoom == null and diff.wrap == null and !diff.layout and !diff.fonts and !diff.keymap);
    try std.testing.expectEqual(@as(?bool, false), diff.remote_images);

    new = .{};
    _ = vim.config.parse("zoom = 1.25\n", &new);
    diff = diffConfig(&old, &new);
    try std.testing.expect(!diff.theme_choice and diff.remote_images == null and diff.wrap == null and !diff.layout and !diff.fonts and !diff.keymap);
    try std.testing.expectEqual(@as(?f32, 1.25), diff.zoom);

    new = .{};
    _ = vim.config.parse("wrap = true\n", &new);
    diff = diffConfig(&old, &new);
    try std.testing.expect(!diff.theme_choice and diff.remote_images == null and diff.zoom == null and !diff.layout and !diff.fonts and !diff.keymap);
    try std.testing.expectEqual(@as(?bool, true), diff.wrap);

    new = .{};
    _ = vim.config.parse("markdown_only = false\n", &new);
    diff = diffConfig(&old, &new);
    try std.testing.expectEqual(@as(?bool, false), diff.markdown_only);

    new = .{};
    _ = vim.config.parse("[layout]\nmax_width_px = 700\n", &new);
    diff = diffConfig(&old, &new);
    try std.testing.expect(diff.layout);
    try std.testing.expect(!diff.theme_choice and diff.remote_images == null and diff.zoom == null and diff.wrap == null and !diff.fonts and !diff.keymap);

    new = .{};
    _ = vim.config.parse("[fonts]\nbody = [\"Fira Sans\"]\n", &new);
    diff = diffConfig(&old, &new);
    try std.testing.expect(diff.fonts);
    try std.testing.expect(!diff.theme_choice and diff.remote_images == null and diff.zoom == null and diff.wrap == null and !diff.layout and !diff.keymap);

    new = .{};
    _ = vim.config.parse("[keymap]\n\"J\" = \"5j\"\n", &new);
    diff = diffConfig(&old, &new);
    try std.testing.expect(diff.keymap);
    try std.testing.expect(!diff.theme_choice and diff.remote_images == null and diff.zoom == null and diff.wrap == null and !diff.layout and !diff.fonts);

    // An unchanged config reports every field false/null.
    new = .{};
    diff = diffConfig(&old, &new);
    try std.testing.expect(!diff.theme_choice and diff.remote_images == null and diff.zoom == null and diff.wrap == null and diff.markdown_only == null and !diff.layout and !diff.fonts and !diff.keymap);
}

test "allowedMarkdownPath accepts .md, .markdown and .txt, case-insensitively" {
    try std.testing.expect(allowedMarkdownPath("/a/b/README.md"));
    try std.testing.expect(allowedMarkdownPath("notes.MARKDOWN"));
    try std.testing.expect(allowedMarkdownPath("x.Txt"));
    try std.testing.expect(!allowedMarkdownPath("README"));
    try std.testing.expect(!allowedMarkdownPath("image.png"));
    try std.testing.expect(!allowedMarkdownPath("dir.md/file"));
    try std.testing.expect(!allowedMarkdownPath("md"));
}

test "checkDocument enforces the markdown_only extension policy" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var txt_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const txt = try std.fmt.bufPrint(&txt_buffer, ".zig-cache/tmp/{s}/notes.txt", .{tmp.sub_path});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = txt, .data = "# hi\n" });
    try checkDocument(io, txt, true);
    var code_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const code = try std.fmt.bufPrint(&code_buffer, ".zig-cache/tmp/{s}/code.rs", .{tmp.sub_path});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = code, .data = "fn main() {}\n" });
    try std.testing.expectError(error.DocumentOpen, checkDocument(io, code, true));
    try checkDocument(io, code, false);
}

test "sameFonts compares family lists by content" {
    var a: vim.config.FontsConfig = .{};
    var b: vim.config.FontsConfig = .{};
    try std.testing.expect(sameFonts(&a, &b));
    const family = "Fira Sans";
    @memcpy(a.body.bytes[0][0..family.len], family);
    a.body.bytes[0][family.len] = 0;
    a.body.lens[0] = @intCast(family.len);
    a.body.len = 1;
    // b has the same family, but different bytes in the unused slots after the NUL sentinel.
    @memcpy(b.body.bytes[0][0..family.len], family);
    b.body.bytes[0][family.len] = 0;
    b.body.lens[0] = @intCast(family.len);
    b.body.len = 1;
    @memset(b.body.bytes[0][family.len + 1 ..], 0xEE);
    try std.testing.expect(sameFonts(&a, &b));
    // Changing one family compares false.
    const other = "Roboto";
    @memcpy(b.body.bytes[0][0..other.len], other);
    b.body.bytes[0][other.len] = 0;
    b.body.lens[0] = @intCast(other.len);
    try std.testing.expect(!sameFonts(&a, &b));
}

test "reloadConfig applies changed keys and keeps runtime toggles" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/config.toml", .{tmp.sub_path});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "zoom = 1\n" });

    var config: Config = .{};
    var rs = try ReloadSession.init(io, &config);
    defer rs.deinit();
    const session = &rs.session;
    session.config_path = path;
    session.config_fp = ipc.ConfigFingerprint.ofText("zoom = 1\n");
    const defaults = config.themePalettes();
    session.palettes = document_view.Palettes.init(&defaults);
    const palettes_before = session.palettes;
    const page_before = session.page_params;

    // Change zoom, wrap, remote_images, the keymap, the page layout and the palette.
    const changed =
        \\theme = "custom"
        \\zoom = 1.25
        \\wrap = true
        \\remote_images = false
        \\markdown_only = false
        \\[layout]
        \\max_width_px = 700
        \\[keymap]
        \\"J" = "5j"
        \\[themes.custom.light]
        \\bg_default = "#010203"
    ;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = changed });
    session.reloadConfig();
    try std.testing.expectEqual(@as(f32, 1.25), session.startup_zoom);
    try std.testing.expect(session.startup_wrap);
    try std.testing.expect(!session.markdown_only);
    try std.testing.expectEqual(@as(u32, 1), session.keymap.len);
    try std.testing.expect(!session.images.remote.isEnabled());
    try std.testing.expectEqual(@as(u32, 700), session.page_params.width_px_max);
    try std.testing.expect(!std.meta.eql(palettes_before, session.palettes));
    try std.testing.expect(!std.meta.eql(page_before, session.page_params));

    // A later save changing only zoom (everything else re-stated) leaves the other runtime values
    // as they are: only `diff.zoom` is set, so wrap, remote images and the page geometry survive.
    const second =
        \\theme = "custom"
        \\zoom = 2
        \\wrap = true
        \\remote_images = false
        \\markdown_only = false
        \\[layout]
        \\max_width_px = 700
        \\[keymap]
        \\"J" = "5j"
        \\[themes.custom.light]
        \\bg_default = "#010203"
    ;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = second });
    session.reloadConfig();
    try std.testing.expectEqual(@as(f32, 2), session.startup_zoom);
    try std.testing.expect(session.startup_wrap);
    try std.testing.expect(!session.markdown_only);
    try std.testing.expect(!session.images.remote.isEnabled());
    try std.testing.expectEqual(@as(u32, 700), session.page_params.width_px_max);
}

test "reloadConfig theme change refreshes the image scheme unless --theme pinned it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/config.toml", .{tmp.sub_path});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "theme = \"dark\"\nzoom = 1\n" });

    var config: Config = .{};
    var rs = try ReloadSession.init(io, &config);
    defer rs.deinit();
    const session = &rs.session;
    session.config_path = path;
    session.config_fp = ipc.ConfigFingerprint.ofText("zoom = 1\n");
    session.mode = .light;
    session.image_scheme = .light;
    session.reloadConfig();
    try std.testing.expectEqual(theme.Mode.dark, session.mode);
    try std.testing.expectEqual(theme.Scheme.dark, session.image_scheme);

    // `--theme` pins the mode: a later theme change leaves both the mode and image scheme alone.
    session.theme_given = true;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "theme = \"light\"\nzoom = 1\n" });
    session.reloadConfig();
    try std.testing.expectEqual(theme.Mode.dark, session.mode);
    try std.testing.expectEqual(theme.Scheme.dark, session.image_scheme);
}

test "onConfigAction(.created): a symlink reloads and re-watches its target; a regular file waits for close_write" {
    try platform.sdl.initHeadless();
    defer platform.sdl.deinit();
    const io = std.testing.io;
    const log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = log_level;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try std.Io.Dir.cwd().realPathFile(io, ".zig-cache/tmp", &root_buffer);
    const root = root_buffer[0..root_len];
    try tmp.dir.createDirPath(io, "target1");
    try tmp.dir.createDirPath(io, "target2");
    try tmp.dir.writeFile(io, .{ .sub_path = "target1/config.toml", .data = "zoom = 1.25\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "target2/config.toml", .data = "zoom = 1.5\n" });
    try tmp.dir.symLink(io, "target1/config.toml", "config.toml", .{});
    var config_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const config_path = try std.fmt.bufPrint(&config_buffer, "{s}/{s}/config.toml", .{ root, tmp.sub_path });
    var target2_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const target2 = try std.fmt.bufPrint(&target2_buffer, "{s}/{s}/target2/config.toml", .{ root, tmp.sub_path });

    var config: Config = .{};
    const loaded = loadConfig(io, config_path, false, &config);
    try std.testing.expect(loaded.clean);
    try std.testing.expectEqual(@as(f32, 1.25), config.zoom);
    var rs = try ReloadSession.init(io, &config);
    defer rs.deinit();
    const session = &rs.session;
    session.config_path = config_path;
    session.config_fp = loaded.fingerprint;
    session.startup_zoom = config.zoom;
    try session.watcher.start(try platform.sdl.registerWake());
    defer session.watcher.stop();
    session.watcher_running = true;
    session.refreshConfigWatch();
    try std.testing.expectEqual(@as(u32, 2), session.watcher.table.count); // link + target1

    // Replace the symlink with one to target2 and deliver the create event: `.created` reloads
    // because the path resolves elsewhere, and the refreshed watch covers target2.
    try std.Io.Dir.cwd().deleteFile(io, config_path);
    try tmp.dir.symLink(io, "target2/config.toml", "config.toml", .{});
    session.onConfigAction(.created);
    try std.testing.expectEqual(@as(f32, 1.5), session.startup_zoom);
    try std.testing.expectEqual(@as(u32, 2), session.watcher.table.count); // link + target2

    // Saving the new target reaches reload through the refreshed watch (noise wakes from
    // re-added watches are tolerated).
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = target2, .data = "zoom = 1.75\n" });
    var guard: u32 = 0;
    while (session.startup_zoom != 1.75 and guard < 50) : (guard += 1) {
        if (platform.sdl.waitEventTimeout(100)) |event| {
            if (event == .wake) session.watcher.drain(session);
        }
    }
    try std.testing.expectEqual(@as(f32, 1.75), session.startup_zoom);
}

test "onConfigAction(.created): a regular config file does not reload before close_write" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try std.Io.Dir.cwd().realPathFile(io, ".zig-cache/tmp", &root_buffer);
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}/config.toml", .{ root_buffer[0..root_len], tmp.sub_path });
    try tmp.dir.writeFile(io, .{ .sub_path = "config.toml", .data = "zoom = 2.5\n" });

    var config: Config = .{};
    _ = vim.config.parse("zoom = 1\n", &config);
    var rs = try ReloadSession.init(io, &config);
    defer rs.deinit();
    const session = &rs.session;
    session.config_path = path;
    session.config_fp = ipc.ConfigFingerprint.ofText("zoom = 1\n");
    session.startup_zoom = 1;
    session.onConfigAction(.created);
    try std.testing.expectEqual(@as(f32, 1), session.startup_zoom);
    try std.testing.expect(ipc.ConfigFingerprint.eql(session.config_fp, ipc.ConfigFingerprint.ofText("zoom = 1\n")));
    session.onConfigAction(.reload);
    try std.testing.expectEqual(@as(f32, 2.5), session.startup_zoom);
}

test "reloadConfig keeps the last good config on a malformed or oversized file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/config.toml", .{tmp.sub_path});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "zoom = 1.25\n" });

    var config: Config = .{};
    var rs = try ReloadSession.init(io, &config);
    defer rs.deinit();
    const session = &rs.session;
    session.config_path = path;
    session.config_fp = ipc.ConfigFingerprint.ofText("zoom = 1\n");
    session.reloadConfig(); // Applies zoom = 1.25: the last good config.
    try std.testing.expectEqual(@as(f32, 1.25), session.startup_zoom);
    const good_fp = session.config_fp;

    // Malformed TOML: keep the last good config and its fingerprint.
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "this is not valid\n" });
    session.reloadConfig();
    try std.testing.expectEqual(@as(f32, 1.25), session.startup_zoom);
    try std.testing.expect(ipc.ConfigFingerprint.eql(good_fp, session.config_fp));

    // Oversized: keep the last good config and its fingerprint.
    var big: [70 * 1024]u8 = undefined;
    @memset(&big, 'x');
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = &big });
    session.reloadConfig();
    try std.testing.expectEqual(@as(f32, 1.25), session.startup_zoom);
    try std.testing.expect(ipc.ConfigFingerprint.eql(good_fp, session.config_fp));

    // Valid again: it is applied.
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "zoom = 2\n" });
    session.reloadConfig();
    try std.testing.expectEqual(@as(f32, 2), session.startup_zoom);
}

test "reloadConfig updates the instance state fingerprint" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const config_path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/config.toml", .{tmp.sub_path});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = config_path, .data = "zoom = 1\n" });

    var config: Config = .{};
    var rs = try ReloadSession.init(io, &config);
    defer rs.deinit();
    const session = &rs.session;
    session.config_path = config_path;
    session.config_fp = ipc.ConfigFingerprint.ofText("zoom = 1\n");

    // No instance: the identity's fingerprint is updated in place.
    var identity: ipc.Identity = ipc.Identity.init(io, "9.9", config_path, ipc.ConfigFingerprint.ofText("zoom = 1\n"));
    session.identity = &identity;
    session.instance = null;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = config_path, .data = "zoom = 1.25\n" });
    session.reloadConfig();
    try std.testing.expectEqual(ipc.ConfigFingerprint.ofText("zoom = 1.25\n"), identity.config);

    // With an instance, the lock file is rewritten to the new fingerprint.
    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try std.Io.Dir.cwd().realPathFile(io, ".zig-cache/tmp", &dir_buffer);
    var runtime_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const runtime_dir = try std.fmt.bufPrint(&runtime_buffer, "{s}/{s}", .{ dir_buffer[0..dir_len], tmp.sub_path });
    var paths = try ipc.Paths.init(runtime_dir);
    var claim = try ipc.claim(io, paths, null, &identity);
    try std.testing.expect(claim == .instance);
    defer claim.instance.release();
    session.instance = &claim.instance;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = config_path, .data = "zoom = 2\n" });
    session.reloadConfig();
    var stored_buffer: [limits.ipc_state_bytes_max]u8 = undefined;
    const stored = platform.ipc_socket.readContents(paths.lockPath(), &stored_buffer) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?ipc.StaleReason, null), ipc.staleReason(stored, &identity));
}

test "reloadConfig with changed fonts swaps the text system and re-lays out documents" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var doc_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const doc_path = try std.fmt.bufPrint(&doc_buffer, ".zig-cache/tmp/{s}/doc.md", .{tmp.sub_path});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = doc_path, .data = "# Title\n\none paragraph\n" });
    var config_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const config_path = try std.fmt.bufPrint(&config_buffer, ".zig-cache/tmp/{s}/config.toml", .{tmp.sub_path});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = config_path, .data = "zoom = 1\n" });

    var config: Config = .{};
    var counting: core.CountingAllocator = .init(std.testing.allocator);
    var session: Session = undefined;
    try session.init(io, &counting, doc_path, null, null, .{}, &config);
    defer session.deinit();
    session.config_path = config_path;
    session.config_fp = ipc.ConfigFingerprint.ofText("zoom = 1\n");

    // Doc 0 laid out before the swap, so `clearLayouts` has something to drop.
    _ = try session.layout(0, 0, 900, 1, null, false);
    try std.testing.expectEqual(@as(u32, 900), session.content(0).laid_width_px);
    const serial_before = session.content(0).layout_serial;
    try std.testing.expect(serial_before > 0);
    // The face path lives only as long as the FontSet that returned it: copy it before the swap.
    var before_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const before_src = session.text.set.face(fonts.FontSet.primaryId(.body, .regular)).path;
    const before = before_buffer[0..before_src.len];
    @memcpy(before, before_src);
    // Startup registered (and remembered) the initial face path; the same path is skipped.
    try std.testing.expectEqual(before.len, session.svg_font_registered_len);
    try std.testing.expectEqualStrings(before, session.svg_font_registered[0..session.svg_font_registered_len]);
    try std.testing.expect(!session.registerSvgFont(before));

    // Change the body stack; the reload flags a pending font swap but does not swap yet.
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = config_path, .data = "[fonts]\nbody = [\"Liberation Sans\"]\n" });
    session.reloadConfig();
    try std.testing.expect(session.font_reload_pending);
    try std.testing.expectEqual(@as(u32, 900), session.content(0).laid_width_px);

    session.advanceFontReload();
    try std.testing.expect(!session.font_reload_pending);
    var after_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const after_src = session.text.set.face(fonts.FontSet.primaryId(.body, .regular)).path;
    const after = after_buffer[0..after_src.len];
    @memcpy(after, after_src);
    try std.testing.expect(!std.mem.eql(u8, before, after));
    try std.testing.expectEqual(@as(u32, 0), session.content(0).laid_width_px);
    try std.testing.expectEqual(@as(u32, 0), session.content(0).layout_serial);
    // The changed face was registered and remembered; re-registering it is skipped.
    try std.testing.expectEqual(after.len, session.svg_font_registered_len);
    try std.testing.expectEqualStrings(after, session.svg_font_registered[0..session.svg_font_registered_len]);
    try std.testing.expect(!session.registerSvgFont(after));

    // Relayout after the swap: the serial is strictly past the pre-swap one (never reused).
    _ = try session.layout(0, 0, 900, 1, null, false);
    const serial_after = session.content(0).layout_serial;
    try std.testing.expect(serial_after != serial_before);
    try std.testing.expect(serial_after > serial_before);

    // Another font change that resolves the same body face path: the SVG face is not re-registered
    // (append-only vendor cache), and the layout serial advances again.
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = config_path, .data = "[fonts]\nbody = [\"Liberation Sans\", \"Noto Sans\"]\n" });
    session.reloadConfig();
    try std.testing.expect(session.font_reload_pending);
    session.advanceFontReload();
    const again = session.text.set.face(fonts.FontSet.primaryId(.body, .regular)).path;
    try std.testing.expectEqualStrings(after, again);
    try std.testing.expectEqual(after.len, session.svg_font_registered_len);
    try std.testing.expectEqualStrings(after, session.svg_font_registered[0..session.svg_font_registered_len]);
    try std.testing.expect(!session.registerSvgFont(after));
    _ = try session.layout(0, 0, 900, 1, null, false);
    try std.testing.expect(session.content(0).layout_serial > serial_after);
}

test {
    _ = navigate;
    _ = search_mod;
    _ = @import("smooth_scroll.zig");
    _ = @import("hscroll.zig");
    _ = @import("pan.zig");
    _ = @import("zoom.zig");
    _ = @import("frame_state.zig");
    _ = @import("scroll_anchor.zig");
    _ = @import("scheduler.zig");
    _ = @import("workers.zig");
    _ = @import("prefetch.zig");
    _ = @import("ipc_frame.zig");
    _ = @import("ipc.zig");
    _ = @import("incoming.zig");
    _ = @import("cursor_sync.zig");
    _ = @import("status.zig");
    _ = @import("buffers_list.zig");
    _ = @import("tabs.zig");
    _ = @import("jumplist.zig");
    _ = @import("links.zig");
    _ = @import("routing.zig");
    _ = @import("tab_bar.zig");
    _ = edit_trace;
    _ = watcher_mod;
    _ = document_view;
    _ = docs;
    _ = images_mod;
    _ = image_jobs_mod;
    _ = default_config;
}
