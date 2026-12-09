//! Control plane: documents, views, tabs, windows, the command executor and the scheduler
//! (DESIGN §2). M1: one window drawing the document as plain-text paragraphs, with temporary
//! `j k gg G` scrolling, blocking in `SDL_WaitEvent` between frames; or one headless frame of the
//! whole document written as a PNG.
const std = @import("std");
const builtin = @import("builtin");
const limits = @import("limits");
const core = @import("core");
const platform = @import("platform");
const style = @import("style");
const vim = @import("vim");
const render = @import("render");
/// Public for `zig build bench` (frame CPU), which drives a view without a window.
pub const document_view = @import("document_view.zig");

pub const FrameState = @import("frame_state.zig").FrameState;
const schemeOf = @import("frame_state.zig").schemeOf;
const TextSystem = document_view.TextSystem;
const DocumentView = document_view.DocumentView;
const Scheduler = @import("scheduler.zig").Scheduler;
/// Public for `zig build bench` (a jump onto an unseen screen with raster jobs on the workers).
pub const workers_mod = @import("workers.zig");
const Workers = workers_mod.Workers;
const cursor_sync = @import("cursor_sync.zig");
const navigate = @import("navigate.zig");
const search_mod = @import("search.zig");
/// The layout's search (`Session.layout` is a method: the module needs a name of its own here).
const layout_search = @import("layout").search;
const layout_caret = @import("layout").caret;
const layout_selection = @import("layout").selection;
const layout_yank = @import("layout").yank;
const layout_status = @import("layout").status;
pub const status_mod = @import("status.zig");
const LayoutDocument = @import("layout").Document;
const hints_mod = @import("hints.zig");
const hscroll_mod = @import("hscroll.zig");
const caret_mod = @import("caret.zig");
const layout_hints = @import("layout").hints;
/// Public for `zig build bench` (a paced scroll with prefetch).
pub const prefetch_mod = @import("prefetch.zig");
const Prefetch = prefetch_mod.Prefetch;
pub const edit_trace = @import("edit_trace.zig");
const watcher_mod = @import("watcher.zig");
/// Public for main.zig: the single-instance claim and the CLI hand-off run before `run`.
pub const ipc = @import("ipc.zig");
pub const incoming = @import("incoming.zig");
pub const ipc_frame = @import("ipc_frame.zig");
const md = @import("md");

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
    /// `$HOME`: the status line shows a path inside it from `~`.
    home: ?[]const u8 = null,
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

/// Runs until the user quits, or renders one PNG. `start` is when the process began work.
/// `gpa` is used only for startup allocations (document bytes, draw list, PNG scratch).
pub fn run(io: std.Io, gpa: std.mem.Allocator, start: std.Io.Timestamp, options: Options) Error!void {
    var phases: Phases = .{ .io = io, .start = start };
    // Argument checks first: a bad argument costs microseconds, not an SDL and GPU startup.
    if (options.path) |path| try checkDocument(io, path);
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
        var startup: Startup = .{ .io = io, .counting = &counting, .path = options.path, .session = &session, .layout_at = null };
        startup.run();
        defer startup.deinit();
        try startup.result;
        try runHeadless(io, gpu, &session, theme.resolve(options.theme_mode, null), render_png);
    } else {
        try sdl.init();
        defer sdl.deinit();
        phases.mark("SDL_Init");
        // The daemon's window stays unmapped until the first OPEN, with everything else warm.
        const visibility: sdl.Window.Visibility = if (options.path == null) .hidden else .shown;
        const window = try sdl.Window.create(title_default, sdl.Window.size_default.width, sdl.Window.size_default.height, visibility);
        defer window.destroy();
        phases.mark("window");
        // Text setup, reading, layout and the first screen's glyphs run on a worker while this
        // thread creates the GPU device (user's choice, M1 task 5; DESIGN §7 "Startup").
        var startup: Startup = .{
            .io = io,
            .counting = &counting,
            .path = options.path,
            .session = &session,
            .layout_at = .{ .size = try window.sizePx(), .scale = window.displayScale() },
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
        defer gpu.releaseWindow(swapchain);
        phases.mark("swapchain");
        var renderer = try gpu.createWindowRenderer(swapchain);
        defer renderer.destroy();
        phases.mark("pipeline");
        worker.join();
        phases.mark("worker wait");
        try startup.result;
        startup.notePhases(&phases);
        // After the first frame's work: the workers serve reloads, the watcher saves, IPC opens.
        try session.startLive(io, options.instance);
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

/// Everything one document needs, created at startup (M1: one document, one window).
/// What `publishPrimary` last published: a changed end, kind or layout publishes again.
const Published = struct { anchor: caret_mod.Pos, pos: caret_mod.Pos, kind: layout_selection.Kind, layout_serial: u32 };

const Session = struct {
    counting: *core.CountingAllocator,
    /// The shown document's path (UI thread). An OPEN from another `mdr` replaces it (until M4's
    /// tabs, ADR-041). Empty: the daemon before its first OPEN.
    path_buffer: [limits.ipc_path_bytes_max]u8 = undefined,
    path_len: u32 = 0,
    /// The in-flight job's copy of the path: written at launch, when no job runs (≤ 1 in flight),
    /// so an OPEN can change `path_buffer` while a worker reads this one.
    job_path_buffer: [limits.ipc_path_bytes_max]u8 = undefined,
    /// Bumped by every OPEN that switches files. A result whose job started under an older
    /// serial is the previous file's: dropped. The shown IR's serial tells whether a result is
    /// a new file (scroll to the top) or a new version (scroll anchoring).
    open_serial: u32 = 0,
    job_serial: u32 = 0,
    shown_serial: u32 = 0,
    io: std.Io,
    /// When the last OPEN arrived, until its file's first frame is presented (logged: the
    /// instance's share of the 30 ms open budget).
    opened_at: ?std.Io.Timestamp = null,
    text: TextSystem,
    view: DocumentView,
    list: render.DrawList,
    /// What the last `buildFrame` could not draw (already logged).
    shortfall: document_view.Shortfall = .{},
    prefetch: Prefetch = .{},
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
    /// The file was deleted or renamed away: the last render stays, and the title says so
    /// (M4's status line will). Cleared when a file job launched after the delete reads it.
    gone: bool = false,
    /// The epoch launched last when `gone` was set: that job may have read the file before the
    /// delete, so its success doesn't say the file is back.
    gone_epoch: u32 = 0,
    /// The epoch of the job launched last.
    launched_epoch: u32 = 0,
    /// Where the document's text comes from (DESIGN §8 "Source of truth"): its file, or the
    /// buffer an nvim client streams for it, which wins until CLOSE.
    buffer: ?StreamedBuffer = null,
    /// What the next job reads: a newer buffer, or the disk (`launch` decides between them).
    buffer_dirty: bool = false,
    /// nvim's cursor line in the document (1-based), kept in view after every new version.
    cursor_line: ?u32 = null,
    /// The buffer the job in flight reads, if it reads one.
    job_buffer: ?StreamedBuffer = null,
    /// What caused the next job, and when (ADR-043): the newest BUFFER or OPEN, else the first
    /// file event or `:e` since the last launch.
    pending_stamp: ?edit_trace.Stamp = null,
    /// The version swapped in and not presented yet: its stamp, finished by the frame showing it.
    shown_stamp: ?edit_trace.Stamp = null,
    /// The shown layout's search matches (M4 task 2b, ADR-052), and what the title says of them.
    search: search_mod.Results = undefined,
    search_note: search_mod.Note = .none,
    /// Hint mode's targets and labels on the shown layout (M4 task 3a), and the title's note.
    hints: hints_mod.Hints = .{},
    hint_note: hints_mod.Note = .{},
    /// `FrameState.keys_run` when `hint_note` was set: the next key clears it (Vim's messages).
    hint_note_keys: u32 = 0,
    /// Staging for the clipboard (SDL takes a NUL-terminated copy): `limits.clipboard_bytes_max`
    /// + 1 reserved at startup, touched only as far as a yank fills it.
    clipboard_arena: core.BoundedArena = undefined,
    clipboard: []u8 = &.{},
    /// The visual selection last put on the primary selection (`publishPrimary`); null: none.
    primary_published: ?Published = null,
    /// The last command that failed, shown on the status line until the next key (Vim's messages).
    command_note: ?status_mod.CommandError = null,
    command_note_keys: u32 = 0,
    /// The status line (M4 task 5a): what it says, and its row shaped for that.
    status_content: status_mod.Content = .{},
    status_line: status_mod.Line = undefined,

    const StreamedBuffer = struct {
        slot: incoming.SlotId,
        serial: u32,
        /// The newest text's hash: a disk version with the same text isn't parsed, and a BUFFER
        /// repeating it (nvim's after `:w`) isn't either.
        hash: u64,
    };

    /// M3 has one document; M4's document table gives each its own id.
    const doc_id = 0;

    /// `path` null: the daemon's empty document.
    fn init(session: *Session, io: std.Io, counting: *core.CountingAllocator, path: ?[]const u8) Error!void {
        session.* = .{ .counting = counting, .io = io, .text = undefined, .view = undefined, .list = undefined };
        if (path) |given| {
            if (given.len > session.path_buffer.len) {
                log.err("the path {s} is {d} bytes; the limit is {d}", .{ given, given.len, session.path_buffer.len });
                return error.DocumentOpen;
            }
            @memcpy(session.path_buffer[0..given.len], given);
            session.path_len = @intCast(given.len);
        }
        const gpa = counting.allocator();
        session.text.init() catch |err| {
            log.err("cannot set up fonts: {t}", .{err});
            return error.FontsInit;
        };
        errdefer session.text.deinit();
        session.view.init() catch return error.OutOfMemory;
        errdefer session.view.deinit();
        // Idempotent but not thread-safe (cmark's registry): here, before any worker exists.
        md.cmark.registerExtensions();
        // Startup's own parse arena: the workers bring theirs.
        var parse_arena = core.BoundedArena.init(limits.parse_arena_bytes) catch return error.OutOfMemory;
        defer parse_arena.deinit();
        // checkDocument already refused oversized files; the limit here covers a race with a writer.
        const loaded = if (path) |given|
            session.view.shown().loadFile(io, given, &parse_arena)
        else
            session.view.shown().loadBytes(io, warm_up_markdown, &parse_arena);
        loaded catch |err| {
            log.err("cannot load {s}: {t}", .{ session.docPath(), err });
            return switch (err) {
                error.DocumentOpen, error.DocumentRead => error.DocumentOpen,
                error.DocumentTooLarge => error.DocumentTooLarge,
                error.ArenaCapacity, error.ArenaReserveFailed, error.DocumentTooComplex, error.OutOfMemory => error.OutOfMemory,
            };
        };
        session.list = try render.DrawList.init(gpa);
        errdefer session.list.deinit(gpa);
        try session.status_line.init(gpa);
        errdefer session.status_line.deinit(gpa);
        session.search.init() catch return error.OutOfMemory;
        errdefer session.search.deinit();
        session.clipboard_arena = core.BoundedArena.init(limits.clipboard_bytes_max + 1 + 4096) catch return error.OutOfMemory;
        errdefer session.clipboard_arena.deinit();
        session.clipboard = session.clipboard_arena.allocSlice(u8, limits.clipboard_bytes_max + 1) catch return error.OutOfMemory;
    }

    fn deinit(session: *Session) void {
        // The server first (it wakes the UI), then the workers: a job in flight writes into the
        // view's back generation.
        if (session.server_running) session.server.stop();
        if (session.workers_running) session.workers.stop();
        if (session.watcher_running) session.watcher.stop();
        session.clipboard_arena.deinit();
        session.search.deinit();
        session.status_line.deinit(session.counting.allocator());
        session.list.deinit(session.counting.allocator());
        session.view.deinit();
        session.text.deinit();
        session.* = undefined;
    }

    /// The daemon, after laying out the warm-up document: shows the empty one instead.
    fn showEmpty(session: *Session) Error!void {
        var parse_arena = core.BoundedArena.init(limits.parse_arena_bytes) catch return error.OutOfMemory;
        defer parse_arena.deinit();
        session.view.back().loadBytes(session.io, "", &parse_arena) catch return error.OutOfMemory;
        _ = session.view.showNext(&session.text, 0) catch return error.DocumentLayout;
    }

    fn docPath(session: *const Session) []const u8 {
        return session.path_buffer[0..session.path_len];
    }

    /// The live-update threads: workers (required), the file watcher and the IPC server (best
    /// effort: without them saves or hand-offs aren't seen, the rest works).
    fn startLive(session: *Session, io: std.Io, instance: ?*const ipc.Instance) Error!void {
        assert(!session.workers_running and !session.watcher_running and !session.server_running);
        const waker = sdl.registerWake() catch return error.WorkersStart;
        session.workers.start(io, waker) catch |err| {
            log.err("cannot start the worker threads: {t}", .{err});
            return error.WorkersStart;
        };
        session.workers_running = true;
        log.debug("{d} workers", .{session.workers.count});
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
        if (session.path_len > 0) session.watchPath();
    }

    fn watchPath(session: *Session) void {
        assert(session.watcher_running and session.path_len > 0);
        session.watcher.watch(doc_id, session.docPath()) catch |err| {
            log.warn("cannot watch {s} ({t}): saves won't show until `:e`", .{ session.docPath(), err });
        };
    }

    /// What a `.wake` asks of the window.
    const Wake = struct {
        redraw: bool = false,
        /// What the status line says of the document changed (`statusNotes`).
        status: bool = false,
        /// An OPEN arrived: map the window if it is hidden (the daemon's).
        show: bool = false,
        /// An OPEN or FOCUS asked for focus.
        raise: bool = false,
        /// A CURSOR arrived for the shown document.
        cursor: bool = false,
    };

    /// After a `.wake`: IPC requests and the watcher's events first (they may request reloads),
    /// then the workers' results. `scroll_64` is the view's; a new version shown moves it (scroll
    /// anchoring, then cursor sync), a new file resets it, and the frame or the title may have to
    /// change. `view_height_px`: the window's, for cursor sync.
    fn onWake(session: *Session, scroll_64: *i32, hscroll: *hscroll_mod.HScroll, caret: *caret_mod.Caret, view_height_px: u32) Wake {
        const notes = session.statusNotes();
        const scroll_before = scroll_64.*;
        var wake: Wake = .{};
        if (session.server_running) {
            while (session.server.popRequest()) |request| session.onRequest(&request, &wake);
        }
        if (session.watcher_running) session.watcher.drain(session);
        wake.redraw = session.drainResults(scroll_64, hscroll, caret);
        if (session.workers_running) {
            // Glyphs back from the workers (M3 task 7b). Only a frame waiting for some is drawn
            // again (ones that came back undone or found the page full are met again by it); a
            // complete frame doesn't change when prefetched glyphs arrive.
            const accepted = session.workers.acceptRasters(&session.text.glyphs, session.view.epoch);
            if (accepted.inserted + accepted.full + accepted.undone > 0 and session.shortfall.glyphs_waiting > 0) wake.redraw = true;
        }
        if (wake.redraw or wake.cursor) session.followCursor(scroll_64, view_height_px);
        wake.redraw = wake.redraw or scroll_64.* != scroll_before;
        wake.status = !std.meta.eql(notes, session.statusNotes());
        return wake;
    }

    /// Cursor sync (`cursor_sync.zig`): moves `scroll_64` so nvim's cursor line is in view, in the
    /// version shown (which may trail the buffer by one parse; the next swap corrects it).
    fn followCursor(session: *Session, scroll_64: *i32, view_height_px: u32) void {
        const line = session.cursor_line orelse return;
        if (session.view.laid_width_px == 0) return; // Not laid out yet: the first frame shows the top.
        if (session.shown_serial != session.open_serial) return; // The previous file is still shown.
        const shown = session.view.shownConst();
        scroll_64.* = cursor_sync.keepVisible(&shown.document, &shown.doc, shown.source, line, session.view.page.padding_64, scroll_64.*, @intCast(@as(u64, view_height_px) * 64));
    }

    /// One request from another process (policy, ADR-041 and ADR-042). Until M4's tabs an OPEN
    /// replaces the shown document; an OPEN of the shown file reloads it. A FOCUS, BUFFER, CURSOR
    /// or CLOSE of another file is ignored (it isn't shown anywhere; nvim's plugin OPENs a buffer
    /// on entering it, so the one being edited is the one shown).
    fn onRequest(session: *Session, request: *const ipc.Request, wake: *Wake) void {
        const path = request.path();
        const shown = std.mem.eql(u8, path, session.docPath());
        if (!shown and request.kind != .open) {
            if (request.kind != .cursor) log.debug("{t} of {s}, which isn't shown: ignored", .{ request.kind, path });
            return;
        }
        switch (request.kind) {
            .focus => wake.raise = true,
            .buffer => session.onBuffer(request),
            .cursor => {
                session.cursor_line = request.line;
                wake.cursor = true;
            },
            .close => if (session.buffer != null) {
                // Back to the file: a CLOSE with unsaved edits shows the disk's text again.
                log.info("{s}: nvim let go of its buffer, showing the file", .{path});
                session.buffer = null;
                session.buffer_dirty = false;
                session.requestReload();
            },
            .open => {
                session.opened_at = std.Io.Timestamp.now(session.io, .awake);
                session.pending_stamp = .{ .origin = .open, .received_ns = request.received_ns };
                if (request.flags.new_window) log.info("new windows come with M4: {s} replaces the shown document", .{path});
                wake.show = true;
                if (request.flags.focus) wake.raise = true;
                if (!shown) session.switchTo(path);
                // nvim OPENs on every BufEnter: while its buffer streams, the buffer stays the
                // source (a reload from disk would drop unsaved edits).
                if (session.buffer == null) session.requestReload();
            },
        }
    }

    /// A BUFFER of the shown document: its text wins from now on (DESIGN §8). The same text again
    /// (nvim sends one after `:w`) is not parsed again.
    fn onBuffer(session: *Session, request: *const ipc.Request) void {
        const ticket = request.ticket;
        if (session.buffer) |current| {
            if (current.slot == ticket.slot and current.serial == ticket.serial and current.hash == ticket.hash) return;
        }
        if (session.buffer == null) log.info("{s}: following nvim's buffer", .{session.docPath()});
        session.buffer = .{ .slot = ticket.slot, .serial = ticket.serial, .hash = ticket.hash };
        session.buffer_dirty = true;
        session.pending_stamp = .{ .origin = .buffer, .tick = request.tick, .received_ns = request.received_ns };
        session.requestReload();
    }

    /// The last OPEN's file is shown, or its job ended without one (the last good render stays).
    fn openSettled(session: *const Session) bool {
        return !session.scheduler.inFlight(doc_id);
    }

    /// After a presented frame: the OPEN that asked for this file is served.
    fn notePresented(session: *Session) void {
        const opened_at = session.opened_at orelse return;
        if (session.shown_serial != session.open_serial or session.scheduler.inFlight(doc_id)) return;
        log.info("{s} shown {d:.2} ms after its OPEN", .{ session.docPath(), Phases.milliseconds(opened_at, std.Io.Timestamp.now(session.io, .awake)) });
        session.opened_at = null;
    }

    /// Points the document at another file. Its first result is shown from the top; until then
    /// the previous file stays on screen, and if the new one can't be read it stays (logged).
    fn switchTo(session: *Session, path: []const u8) void {
        assert(path.len <= session.path_buffer.len);
        if (session.watcher_running and session.path_len > 0) session.watcher.unwatch(doc_id);
        @memcpy(session.path_buffer[0..path.len], path);
        session.path_len = @intCast(path.len);
        session.open_serial +%= 1;
        session.gone = false;
        // Another file: its own buffer (if nvim streams one) follows the OPEN.
        session.buffer = null;
        session.buffer_dirty = false;
        session.cursor_line = null;
        if (session.watcher_running) session.watchPath();
        log.debug("switching to {s}", .{path});
    }

    /// The status line's row for this frame (`app/status.zig`); null: it couldn't be shaped (logged).
    fn statusRow(session: *Session, state: *const FrameState, home: ?[]const u8) ?*const layout_status.Status {
        status_mod.compose(&session.status_content, .{
            .machine = &state.vim,
            .search = session.search_note,
            .pattern = session.search.pattern(),
            .hint = session.hint_note,
            .command = session.command_note,
            .path = session.docPath(),
            .home = home,
            .flags = .{ .gone = session.gone, .layout_failed = session.view.layout_error != null },
            .position = status_mod.position(state.scroll_64, state.scroll_max_64),
        });
        return session.status_line.update(session.text.pipeline(), &session.status_content, state.size.width_px, state.scale);
    }

    /// What the status line says about the document: a wake that changes it redraws.
    fn statusNotes(session: *const Session) StatusNotes {
        return .{ .gone = session.gone, .layout_failed = session.view.layout_error != null, .search = session.search_note, .hint = session.hint_note };
    }

    /// A failed command is shown until the next key (as a hint's note).
    fn noteCommand(session: *Session, state: *FrameState) void {
        if (state.command_error) |err| {
            log.warn("command line: {t}", .{err});
            session.command_note = err;
            session.command_note_keys = state.keys_run;
            state.status_dirty = true;
        } else if (session.command_note != null and state.keys_run != session.command_note_keys) {
            session.command_note = null;
            state.status_dirty = true;
        }
        state.command_error = null;
    }

    /// The watcher's verdict on one event for one document (`Watcher.drain`).
    pub fn onAction(session: *Session, doc: watcher_mod.DocId, action: watcher_mod.Action) void {
        assert(doc == doc_id);
        switch (action) {
            .ignore => {},
            .reload, .reload_all => session.requestReload(),
            .gone => if (!session.gone) {
                session.gone = true;
                session.gone_epoch = session.launched_epoch;
                log.warn("{s} was deleted or moved away: showing its last render", .{session.docPath()});
            },
        }
    }

    /// The document changed (`:e`, the watcher, an OPEN, a BUFFER, a CLOSE): parse it again on a
    /// worker, or fold the request into the pending one if a parse is running (`launch` picks the
    /// source when the job starts). The daemon's empty document has no file to read.
    /// Where `{ } [[ ]]` put the viewport's top, on the layout on screen (null: nothing laid out).
    fn navigateTarget(session: *const Session, request: navigate.Request, scroll_64: i32, scroll_max_64: i32) ?i32 {
        const view = &session.view;
        if (view.laid_width_px == 0) return null;
        const generation = view.shownConst();
        const document = &generation.document;
        return navigate.target(request, document.laid[0..document.laid_count], generation.doc.blocks.items(.kind), view.page.padding_64, scroll_64, scroll_max_64);
    }

    /// Resolves a `/ ? n N` step against the layout on screen (`search.zig`): the current match,
    /// the scroll that shows it, and the title's note.
    fn resolveSearch(session: *Session, state: *FrameState, request: FrameState.SearchRequest) void {
        const view = &session.view;
        if (view.laid_width_px == 0) {
            state.search_request = null;
            return;
        }
        const document = &view.shownConst().document;
        const results = &session.search;
        results.refresh(document, state.searchPattern(), view.layout_serial);
        const found = results.found();
        const padding_64 = view.page.padding_64;
        switch (request) {
            .cancel => {
                results.current = null;
                session.search_note = .none;
                state.search_request = null;
                state.dirty = true;
            },
            .typed, .commit => {
                const direction = state.search.typing_direction;
                const origin_64 = state.search.origin_64;
                if (found.len == 0) {
                    results.current = null;
                    const failed = request == .commit and results.pattern_len > 0;
                    session.search_note = if (failed) .{ .not_found = .{ .prompt = promptOf(direction) } } else .none;
                    return state.searchTo(origin_64);
                }
                const pick = search_mod.pickFrom(document, found, origin_64 - padding_64, direction);
                session.showMatch(state, pick, origin_64, direction, direction);
            },
            .next => |steps| {
                assert(steps != 0);
                if (found.len == 0) {
                    session.search_note = .{ .not_found = .{ .prompt = promptOf(state.search.direction) } };
                    state.search_request = null;
                    state.dirty = true;
                    return;
                }
                // `n` goes the last search's way, `N` the other.
                const direction: search_mod.Direction = if ((steps > 0) == (state.search.direction == .forward)) .forward else .backward;
                const count: u32 = @abs(steps);
                const count_matches: u32 = @intCast(found.len);
                const on_screen = if (results.current) |current| blk: {
                    const span = layout_search.matchSpan(document, found[current]);
                    const height_64 = viewHeight64(state);
                    break :blk search_mod.reveal(span.top_64 + padding_64, span.bottom_64 + padding_64, state.scroll_64, height_64, state.scroll_max_64) == state.scroll_64;
                } else false;
                const pick: search_mod.Pick = if (on_screen) search_mod.step(count_matches, results.current.?, count, direction) else blk: {
                    // From the viewport's top: its first match (`n`) or the last above it (`N`) is step one.
                    const first = search_mod.pickFrom(document, found, state.scroll_64 - padding_64, direction);
                    const rest = search_mod.step(count_matches, first.index, count - 1, direction);
                    break :blk .{ .index = rest.index, .wrapped = first.wrapped or rest.wrapped };
                };
                session.showMatch(state, pick, state.scroll_64, state.search.direction, direction);
            },
        }
    }

    /// Makes match `pick` current and scrolls from `from_64` to show it (`search.reveal`). The
    /// note's prompt is the search's direction; its wrap message the step's (`N` after `/` that
    /// wraps says "search hit TOP", as Vim).
    fn showMatch(session: *Session, state: *FrameState, pick: search_mod.Pick, from_64: i32, search_direction: search_mod.Direction, step_direction: search_mod.Direction) void {
        const results = &session.search;
        const found = results.found();
        assert(pick.index < found.len);
        results.current = pick.index;
        const document = &session.view.shownConst().document;
        const span = layout_search.matchSpan(document, found[pick.index]);
        const padding_64 = session.view.page.padding_64;
        session.search_note = .{ .found = .{
            .index = pick.index,
            .count = @intCast(found.len),
            .complete = results.complete,
            .wrapped = if (pick.wrapped) step_direction else null,
            .prompt = promptOf(search_direction),
        } };
        state.searchTo(search_mod.reveal(span.top_64 + padding_64, span.bottom_64 + padding_64, from_64, viewHeight64(state), state.scroll_max_64));
    }

    /// The matches the next frame paints: the shown layout searched again if it changed since (a
    /// live edit, a resize, a zoom). Called before `buildFrame`, which asserts nothing changes.
    fn highlights(session: *Session, state: *const FrameState) render.block_draw.Highlights {
        if (session.view.laid_width_px == 0) return .{};
        var result = session.searchHighlights(state);
        if (state.caret.pos) |pos| {
            assert(state.caret.layout_serial == session.view.layout_serial); // `syncCaret` ran.
            const document = &session.view.shownConst().document;
            result.caret = .{ .text = pos.text, .cell = layout_caret.cell(document, pos), .cluster = pos.byte };
            if (state.caret.range(&session.view.shownConst().doc, document)) |range| result.selection = .{
                .range = range,
                .fill = drawColor(if (state.scheme == .dark) theme.visual_dark else theme.visual_light),
            };
        }
        return result;
    }

    fn searchHighlights(session: *Session, state: *const FrameState) render.block_draw.Highlights {
        const pattern = state.searchPattern();
        if (pattern.len == 0) return .{};
        const results = &session.search;
        results.refresh(&session.view.shownConst().document, pattern, session.view.layout_serial);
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
    fn resolveHints(session: *Session, state: *FrameState) void {
        for (state.hintEvents()) |event| session.hintEvent(state, event);
        state.hint_events_len = 0;
        const hints = &session.hints;
        if (hints.isOpen() and hints.layout_serial != session.view.layout_serial) {
            hints.close();
            if (state.vim.mode == .hint) state.vim.enter(.normal);
            session.setHintNote(state, .{ .kind = .changed });
        }
        if (session.hint_note.kind != .none and !hints.isOpen() and state.keys_run != session.hint_note_keys) {
            session.setHintNote(state, .{});
        }
    }

    fn hintEvent(session: *Session, state: *FrameState, event: FrameState.HintEvent) void {
        const hints = &session.hints;
        state.dirty = true;
        switch (event) {
            .open => |action| {
                const view = &session.view;
                const count = if (view.laid_width_px == 0) 0 else blk: {
                    const generation = view.shownConst();
                    const top_64 = state.scroll_64 - view.page.padding_64;
                    const in_view: layout_hints.View = .{ .top_64 = top_64, .bottom_64 = top_64 + viewHeight64(state), .scrolls = state.hscroll.entries(), .scroll_targets = action != .yank };
                    break :blk hints.open(action, &generation.document, &generation.doc, in_view, view.layout_serial);
                };
                if (count == 0) {
                    state.vim.enter(.normal);
                    return session.setHintNote(state, .{ .kind = .empty });
                }
                session.setHintNote(state, .{ .kind = .open, .action = action, .count = count, .complete = hints.complete });
            },
            // Closed by an earlier command of this batch (a match): the rest go nowhere.
            .key => |char| if (hints.isOpen()) switch (hints.feed(char)) {
                .narrowed => {},
                .no_match => {
                    state.vim.enter(.normal);
                    session.setHintNote(state, .{});
                },
                .chosen => |index| {
                    // A wide container enters h-scroll mode from hint mode; the rest go to normal.
                    session.activateHint(state, hints.action, hints.targets[index]);
                    if (state.vim.mode == .hint) state.vim.enter(.normal);
                },
            },
            .backspace => if (hints.isOpen()) hints.backspace(),
            .cancel => {
                hints.close();
                session.setHintNote(state, .{});
            },
        }
    }

    fn setHintNote(session: *Session, state: *FrameState, note: hints_mod.Note) void {
        session.hint_note = note;
        session.hint_note_keys = state.keys_run;
        state.status_dirty = true;
    }

    /// Does what `action` on `target` means (`hints.decide`) on the layout on screen.
    fn activateHint(session: *Session, state: *FrameState, action: hints_mod.Action, target: layout_hints.Target) void {
        const generation = session.view.shownConst();
        const doc = &generation.doc;
        const document = &generation.document;
        switch (hints_mod.decide(action, target, doc)) {
            // `#` alone is the page's top, as in a browser.
            .jump_anchor => |fragment| if (fragment.len == 0) {
                session.hintJump(state, 0 - session.view.page.padding_64);
            } else if (layout_hints.anchorTop(document, doc, fragment)) |top_64| {
                session.hintJump(state, top_64);
            } else session.setHintNote(state, .withText(.no_anchor, fragment)),
            .jump_footnote => |footnote| session.hintJumpTo(state, layout_hints.blockTop(document, doc.footnote_defs.items(.block)[footnote])),
            .jump_reference => |reference| session.hintJumpTo(state, layout_hints.referenceTop(document, doc, reference.footnote, reference.number)),
            .copy_code => |text_index| {
                const code = document.textBytes(text_index);
                if (session.copyToClipboard(state, code)) {
                    const line_count: u32 = @intCast(std.mem.countScalar(u8, code, '\n') + 1);
                    session.setHintNote(state, .{ .kind = .copied_code, .count = line_count });
                }
            },
            .copy => |href| if (session.copyToClipboard(state, href)) session.setHintNote(state, .withText(.copied, href)),
            .copy_footnote_href => |f| {
                var buffer: [limits.command_line_bytes_max * 4]u8 = undefined;
                const href = hints_mod.footnoteHref(doc, f.footnote, f.back, f.number, &buffer) catch {
                    return session.setHintNote(state, .{ .kind = .too_large, .count = @intCast(buffer.len) });
                };
                if (session.copyToClipboard(state, href)) session.setHintNote(state, .withText(.copied, href));
            },
            .hscroll => |clip| {
                const max_64 = document.clips[clip].scrollMax64();
                assert(max_64 > 0); // Only wide containers are targets.
                state.hscroll.synced(session.view.layout_serial, session.view.laid_scale);
                const focused = state.hscroll.focus(clip, max_64);
                if (focused.shed) |shed| log.info("{d} blocks are scrolled sideways (the limit): block {d} snaps back to its start", .{ limits.hscroll_blocks_max, shed });
                state.vim.enter(.hscroll);
                state.dirty = true; // Its thumb.
                session.setHintNote(state, .{});
            },
            .not_yet => |what| session.setHintNote(state, .{ .kind = switch (what) {
                .open_link => .not_yet_link,
                .new_tab => .not_yet_tab,
            } }),
        }
    }

    /// After `showNext` swapped a new version in: the old layout is the back generation until the
    /// follow-up job (launched after this) refills it, so the offsets follow their containers now.
    fn carryHScroll(session: *Session, hscroll: *hscroll_mod.HScroll, new_file: bool) void {
        const view = &session.view;
        if (new_file or view.laid_width_px == 0) {
            hscroll.reset();
        } else if (hscroll.len > 0) {
            const old = view.back();
            const new = view.shownConst();
            const carried = hscroll.carry(&old.document, &old.doc, &new.document, &new.doc);
            if (carried.dropped > 0) log.debug("h-scroll: {d} scrolled blocks had no place in the new version", .{carried.dropped});
        }
        if (view.laid_width_px > 0) hscroll.synced(view.layout_serial, view.laid_scale);
    }

    /// After `showNext` swapped a new version in, as `carryHScroll`: the caret follows its text.
    fn carryCaret(session: *Session, caret: *caret_mod.Caret, new_file: bool) void {
        if (caret.pos == null) return;
        const view = &session.view;
        if (new_file or view.laid_width_px == 0) {
            caret.leave();
            caret.lost = true;
            return;
        }
        const old = view.back();
        const new = view.shownConst();
        if (!caret.carry(&old.document, &old.doc, &new.document, &new.doc, view.layout_serial)) log.debug("caret: no text left in the new version", .{});
    }

    /// Before a frame: a caret placed on another layout of this version (a resize, a zoom) keeps
    /// its text and byte; a lost one ends the mode, and the title says so.
    fn syncCaret(session: *Session, state: *FrameState) void {
        const view = &session.view;
        const caret = &state.caret;
        if (caret.pos != null and view.laid_width_px > 0 and caret.layout_serial != view.layout_serial) {
            _ = caret.resync(&view.shownConst().document, view.layout_serial);
        }
        if (caret.lost) {
            caret.leave();
            session.leaveCaretMode(state, .caret_lost);
        }
    }

    /// Ends caret (or visual) mode the app's way, with a note in the title.
    fn leaveCaretMode(session: *Session, state: *FrameState, kind: hints_mod.Note.Kind) void {
        switch (state.vim.mode) {
            .caret, .visual_char, .visual_line => state.vim.enter(.normal),
            else => {},
        }
        state.dirty = true;
        session.setHintNote(state, .{ .kind = kind });
    }

    /// Runs caret mode's queued commands against the layout on screen (`caret.zig`): places,
    /// moves and leaves the caret, and scrolls (down and sideways) to keep it in view.
    fn resolveCaret(session: *Session, state: *FrameState) void {
        defer state.caret_events_len = 0;
        if (state.caret_events_len == 0) return;
        session.syncCaret(state); // A layout since the last frame: the caret points into it first.
        const view = &session.view;
        for (state.caretEvents()) |event| {
            state.dirty = true;
            if (event == .leave) {
                state.caret.leave();
                continue;
            }
            if (view.laid_width_px == 0 or (event != .enter and state.caret.pos == null)) {
                session.leaveCaretMode(state, .no_caret);
                continue;
            }
            const document = &view.shownConst().document;
            const padding_64 = view.page.padding_64;
            const height_64 = viewHeight64(state);
            switch (event) {
                .enter => {
                    const top_64 = state.scrollSettled() - padding_64;
                    if (!state.caret.enter(document, top_64, top_64 + height_64, view.layout_serial)) session.leaveCaretMode(state, .no_caret);
                },
                .move => |move| {
                    _ = state.caret.move(document, move.motion, move.count, state.hscroll.entries());
                    session.followCaret(state, document);
                },
                .visual => |kind| {
                    state.caret.startVisual(switch (kind) {
                        .char => .char,
                        .line => .line,
                    });
                    state.status_dirty = true;
                },
                .visual_leave => {
                    state.caret.endVisual();
                    state.status_dirty = true;
                },
                .swap_ends => {
                    state.caret.swapEnds();
                    session.followCaret(state, document);
                },
                .yank => |what| {
                    session.yankSelection(state, document, what);
                    state.caret.endVisualAtStart();
                    session.followCaret(state, document);
                },
                .view => |where| {
                    const span = layout_caret.lineSpan(document, state.caret.pos.?);
                    state.caretTo(caret_mod.place(where, span.top_64 + padding_64, span.bottom_64 + padding_64, height_64, state.scroll_max_64));
                },
                .leave => unreachable, // Handled above.
            }
        }
    }

    /// The view (down and sideways) follows the caret after it moved (`caret.zig`: Vim's way).
    fn followCaret(session: *Session, state: *FrameState, document: *const LayoutDocument) void {
        const pos = state.caret.pos.?;
        const padding_64 = session.view.page.padding_64;
        const span = layout_caret.lineSpan(document, pos);
        state.caretTo(caret_mod.follow(span.top_64 + padding_64, span.bottom_64 + padding_64, state.scrollSettled(), viewHeight64(state), state.scroll_max_64));
        _ = caret_mod.reveal(&state.hscroll, document, pos, session.view.laid_scale);
    }

    /// `y`/`Y` in visual mode (DESIGN §17): the selection's rendered text or its source lines to
    /// the clipboard and the primary selection; the title says how many lines, or why not.
    fn yankSelection(session: *Session, state: *FrameState, document: *const LayoutDocument, what: FrameState.Yank) void {
        const doc = &session.view.shownConst().doc;
        const r = state.caret.range(doc, document) orelse return; // The machine sends `y` only in visual mode.
        const bytes: []const u8 = switch (what) {
            .text => layout_yank.renderedText(doc, document, r, session.clipboard[0..limits.clipboard_bytes_max]) catch {
                session.setHintNote(state, .{ .kind = .selection_too_large });
                return;
            },
            .source => layout_yank.sourceSpan(doc, document, r),
        };
        if (!session.copyToClipboard(state, bytes)) return;
        session.primary_published = null; // The clipboard's copy went to primary as well.
        const lines: u32 = @intCast(std.mem.countScalar(u8, bytes, '\n') + 1);
        session.setHintNote(state, .{ .kind = if (what == .text) .copied_code else .yanked_source, .count = lines });
    }

    /// Visual mode's selection becomes the primary selection as it changes (DESIGN §9, §17: the
    /// user's choice, X11's way: middle click pastes what is selected), at most once a frame.
    /// Its rendered text is built in the clipboard staging; SDL copies it (its internal malloc).
    fn publishPrimary(session: *Session, state: *const FrameState) void {
        const view = &session.view;
        const caret = &state.caret;
        const anchor = caret.anchor orelse {
            session.primary_published = null;
            return;
        };
        if (view.laid_width_px == 0 or caret.layout_serial != view.layout_serial) return; // `syncCaret` first.
        const key: Published = .{ .anchor = anchor, .pos = caret.pos.?, .kind = caret.visual, .layout_serial = view.layout_serial };
        if (session.primary_published) |published| if (std.meta.eql(published, key)) return;
        session.primary_published = key;
        const shown = view.shownConst();
        const r = caret.range(&shown.doc, &shown.document).?;
        const bytes = layout_yank.renderedText(&shown.doc, &shown.document, r, session.clipboard[0..limits.clipboard_bytes_max]) catch {
            log.warn("primary selection: the selection is over the clipboard limit", .{});
            return;
        };
        session.clipboard[bytes.len] = 0;
        sdl.setPrimarySelection(session.clipboard[0..bytes.len :0]) catch log.warn("primary selection: SDL refused it", .{});
    }

    /// Before a frame: offsets made on another layout (a resize or a zoom laid the same document
    /// out again) are rescaled and clamped to it; a focused container that went (or fits now)
    /// ends h-scroll mode, and the title says so.
    fn syncHScroll(session: *Session, state: *FrameState) void {
        const view = &session.view;
        const hscroll = &state.hscroll;
        if (view.laid_width_px > 0 and hscroll.layout_serial != view.layout_serial) {
            if (hscroll.len > 0) {
                const ratio = if (hscroll.laid_scale > 0) view.laid_scale / hscroll.laid_scale else 1;
                _ = hscroll.rescale(&view.shownConst().document, ratio);
            }
            hscroll.synced(view.layout_serial, view.laid_scale);
        }
        if (hscroll.focus_lost) {
            hscroll.focus_lost = false;
            if (state.vim.mode == .hscroll) state.vim.enter(.normal);
            session.setHintNote(state, .{ .kind = .hscroll_closed });
        }
    }

    /// A footnote or a reference: laid out unless the layout stopped short (a limit).
    fn hintJumpTo(session: *Session, state: *FrameState, top_64: ?i32) void {
        if (top_64) |top| session.hintJump(state, top) else session.setHintNote(state, .{ .kind = .not_laid_out });
    }

    /// Puts content y `top_64` at the viewport's top, as a browser scrolls to an anchor. The
    /// jumplist (`C-o`) arrives with task 6.
    fn hintJump(session: *Session, state: *FrameState, top_64: i32) void {
        state.navigateTo(std.math.clamp(session.view.page.padding_64 + top_64, 0, state.scroll_max_64));
    }

    /// Copies `bytes` to the clipboard and the primary selection (DESIGN §17); false, with the
    /// title saying why, if it didn't.
    fn copyToClipboard(session: *Session, state: *FrameState, bytes: []const u8) bool {
        if (bytes.len > limits.clipboard_bytes_max) {
            session.setHintNote(state, .{ .kind = .too_large, .count = @intCast(bytes.len) });
            return false;
        }
        // `y` builds its text in the staging itself.
        if (bytes.ptr != session.clipboard.ptr) @memcpy(session.clipboard[0..bytes.len], bytes);
        session.clipboard[bytes.len] = 0;
        sdl.setClipboard(session.clipboard[0..bytes.len :0]) catch {
            session.setHintNote(state, .{ .kind = .clipboard_failed });
            return false;
        };
        return true;
    }

    /// The labels the next frame draws (none once the layout they were made on is replaced).
    fn hintOverlay(session: *const Session) render.hint_draw.Overlay {
        const hints = &session.hints;
        if (!hints.isOpen() or hints.layout_serial != session.view.layout_serial) return .{};
        return .{ .targets = hints.found(), .labels = hints.labelsOf(), .typed = hints.typedKeys() };
    }

    fn requestReload(session: *Session) void {
        assert(session.workers_running);
        if (session.path_len == 0) return;
        if (session.pending_stamp == null) session.pending_stamp = .{ .origin = .file, .received_ns = core.trace.nowNs(session.io) };
        const epoch = session.scheduler.request(doc_id) orelse return;
        session.launch(epoch);
    }

    fn launch(session: *Session, epoch: u32) void {
        assert(session.scheduler.inFlight(doc_id));
        assert(session.path_len > 0);
        session.job_serial = session.open_serial;
        session.launched_epoch = epoch;
        // A newer buffer wins over the disk (and folds a disk event pending with it: the buffer
        // is the source while nvim streams it). Otherwise the file, unless it holds the buffer's
        // text (`:w`).
        const source: workers_mod.Source = if (session.buffer) |buffer| if (session.buffer_dirty)
            .{ .buffer = .{ .incoming = session.server.buffers(), .slot = buffer.slot, .serial = buffer.serial } }
        else
            .{ .file = .{ .path = session.jobPath(), .unchanged_hash = buffer.hash } }
        else
            .{ .file = .{ .path = session.jobPath() } };
        session.buffer_dirty = false;
        session.job_buffer = if (source == .buffer) session.buffer else null;
        // A follow-up nothing asked for since (a CLOSE lost to a full ring) is stamped now.
        const stamp = session.pending_stamp orelse edit_trace.Stamp{ .origin = .file, .received_ns = core.trace.nowNs(session.io) };
        session.pending_stamp = null;
        const shown = session.view.shown();
        session.workers.submit(.{ .doc = doc_id, .epoch = epoch, .target = session.view.back(), .previous = if (shown.filled) shown else null, .source = source, .stamp = stamp });
    }

    /// The path for a job: the previous job finished (≤ 1 in flight), so nothing reads the copy.
    fn jobPath(session: *Session) []const u8 {
        const job_path = session.job_path_buffer[0..session.path_len];
        @memcpy(job_path, session.docPath());
        return job_path;
    }

    /// Takes every finished job: shows each new IR (laid out before it is shown, `scroll_64` moved
    /// to follow what was on screen), keeps the last good one when a parse or that layout fails,
    /// and launches the follow-up a request left pending. Returns whether a new IR is shown.
    /// `hscroll` follows its containers into each new layout (a new file drops them).
    fn drainResults(session: *Session, scroll_64: *i32, hscroll: *hscroll_mod.HScroll, caret: *caret_mod.Caret) bool {
        var swapped = false;
        while (session.workers.popResult()) |popped| {
            var result = popped;
            result.stamp.popped_ns = core.trace.nowNs(session.io);
            assert(result.doc == doc_id);
            // The previous file's job, finished after an OPEN switched files: never shown (the
            // OPEN's own request is pending behind it).
            const stale = session.job_serial != session.open_serial;
            const new_file = session.job_serial != session.shown_serial;
            const filled_empty = result.err == null and session.view.back().source.len == 0 and session.view.shown().source.len > 0;
            const outcome: Scheduler.Outcome = if (result.err != null or result.skipped != null or stale) .failed else if (filled_empty and !new_file) .filled_empty else .filled;
            const released = result.skipped == .buffer_released and session.buffer != null and
                session.job_buffer.?.slot == session.buffer.?.slot and session.job_buffer.?.serial == session.buffer.?.serial;
            if (released and !stale) {
                // Its CLOSE was lost (a full request ring): revert to the file all the same.
                session.buffer = null;
                session.buffer_dirty = false;
                _ = session.scheduler.request(doc_id); // Folded into the follow-up launched below.
            }
            const completion = session.scheduler.complete(result.doc, result.epoch, outcome);
            assert(!stale or completion.launch != null);
            if (result.skipped == .same_as_buffer) log.debug("{s} on disk holds the streamed buffer's text: not parsed again", .{session.docPath()});
            if (result.err != null and !stale) log.warn("cannot read {s} ({t}): the last good render stays", .{ session.docPath(), result.err.? });
            // Show before the follow-up: its target is then the generation just retired, and the new
            // layout copies blocks from the shown one, which the follow-up would empty.
            if (completion.show) {
                // A new file starts at its top; a new version keeps what was on screen.
                if (session.view.showNext(&session.text, if (new_file) 0 else scroll_64.*)) |scroll| {
                    scroll_64.* = scroll;
                    session.carryHScroll(hscroll, new_file);
                    session.carryCaret(caret, new_file);
                    session.shown_serial = session.job_serial;
                    swapped = true;
                    result.stamp.swapped_ns = core.trace.nowNs(session.io);
                    session.shown_stamp = result.stamp;
                } else |err| {
                    log.warn("cannot lay out the new version of {s} ({t}): the last good render stays", .{ session.docPath(), err });
                }
            }
            if (session.gone and fileIsBack(.{ .from_file = session.job_buffer == null, .read = result.err == null and !stale, .epoch = result.epoch, .gone_epoch = session.gone_epoch })) {
                log.info("{s} is back", .{session.docPath()});
                session.gone = false;
            }
            if (completion.launch) |epoch| session.launch(epoch);
        }
        return swapped;
    }

    /// Lays out for this window width and scale if needed; returns the document height in px.
    fn layout(session: *Session, width_px: u32, scale: f32) Error!u32 {
        const height_px = session.view.ensureLayout(&session.text, width_px, scale) catch |err| {
            log.err("layout failed: {t}", .{err});
            return error.DocumentLayout;
        };
        if (session.shown_stamp) |*stamp| {
            if (stamp.laid_ns == 0) stamp.laid_ns = core.trace.nowNs(session.io);
        }
        return height_px;
    }

    /// The frame showing the swapped-in version was presented: its stamp is complete (ADR-043).
    /// `print`: `MDR_TRACE=1`, one line on stderr for the bench.
    fn finishStamp(session: *Session, present: *const platform.gpu.PresentTrace, print: bool) void {
        var stamp = session.shown_stamp orelse return;
        session.shown_stamp = null;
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
        if (shortfall.glyphs_skipped == 0) sent = session.workers.sendMisses(glyphs, .frame) else glyphs.endQueue(0);
        shortfall.glyphs_waiting -= queued - sent;
        shortfall.glyphs_deferred += queued - sent;
    }

    /// After a presented frame: the glyphs of the screens around it go to the workers when the
    /// policy says so (`prefetch.zig`, M3 task 7b-2). The frame's draw list was submitted, so the
    /// passes may reuse it. Allocates nothing, like a frame.
    fn prefetchAround(session: *Session, viewport: document_view.Viewport) void {
        if (!session.workers_running) return;
        const shortfall = session.shortfall;
        const frame: Prefetch.Frame = .{
            .scroll_64 = viewport.scroll_64,
            .view_height_64 = @intCast(@as(u64, viewport.size.height_px) * 64),
            .layout_serial = session.view.layout_serial,
            .incomplete = shortfall.glyphs_deferred + shortfall.glyphs_waiting + shortfall.glyphs_skipped > 0,
        };
        const order = session.prefetch.wanted(frame) orelse return;
        session.prefetch.ran(frame);
        const allocations = session.counting.count;
        for (order) |band| {
            const queued = session.view.prefetch(&session.text, &session.list, viewport, band);
            const sent = session.workers.sendMisses(&session.text.glyphs, .prefetch);
            if (queued > 0) log.debug("prefetch {t}: {d} glyphs, {d} sent", .{ band, queued, sent });
        }
        assert(session.counting.count == allocations);
    }

    /// Builds the frame and checks the AGENTS.md rule: no allocation while building it. The
    /// counting allocator sees the app's allocators; the footprint, the arenas and faces that
    /// frame building can reach without one (`document_view.Footprint`).
    fn buildFrame(session: *Session, viewport: document_view.Viewport) platform.gpu.Frame {
        const allocations = session.counting.count;
        const footprint: document_view.Footprint = .of(&session.text, &session.view);
        var shortfall: document_view.Shortfall = .{};
        const frame = session.view.buildFrame(&session.text, &session.list, viewport, &shortfall);
        session.sendMisses(&shortfall);
        assert(session.counting.count == allocations);
        assert(std.meta.eql(document_view.Footprint.of(&session.text, &session.view), footprint));
        if (shortfall.glyphs_skipped > 0) log.warn("the glyph atlas is full: {d} glyphs of this frame are not drawn", .{shortfall.glyphs_skipped});
        if (shortfall.instances_full) log.warn("the draw list is full ({d} quads): the rest of this frame is not drawn", .{limits.draw_instances_max});
        if (shortfall.segments_full) log.warn("the draw list has no clip segment left ({d}, one per code block or table in view): the rest of this frame is not drawn", .{limits.draw_segments_max});
        session.shortfall = shortfall;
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
    session: *Session,
    /// Window mode: lay out and rasterise the first screen at this size. Null: headless.
    layout_at: ?struct { size: sdl.SizePx, scale: f32 },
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
        try startup.session.init(startup.io, startup.counting, startup.path);
        startup.ready = true;
        const set_up = std.Io.Timestamp.now(startup.io, .awake);
        startup.durations_ms[0] = Phases.milliseconds(begin, set_up);
        const at = startup.layout_at orelse return;
        if (at.size.isEmpty()) return;
        _ = try startup.session.layout(at.size.width_px, at.scale);
        startup.session.view.warmGlyphs(&startup.session.text, &startup.session.list, .{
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

/// A missing, unreadable or oversized file is reported before any SDL or GPU work (and, from
/// main.zig, before handing it to a running instance).
pub fn checkDocument(io: std.Io, path: []const u8) Error!void {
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

    const system_scheme = schemeOf(sdl.systemTheme());
    var state: FrameState = .{
        .window = window,
        .size = try window.sizePx(),
        .scale = window.displayScale(),
        .mode = options.theme_mode,
        .system_scheme = system_scheme,
        .scheme = theme.resolve(options.theme_mode, system_scheme),
        .status_line = true,
    };
    // The title names the shown file (for the compositor's window lists); the status line says the rest.
    var titled_serial = session.open_serial;
    showTitle(window, session.docPath());
    log.debug("vulkan drivers {f}, video {s}, gpu {s}, present {t}, {d}x{d} px, scale {d}, {t}", .{
        NarrowingFormat{ .narrowing = narrowing }, sdl.videoDriver(),
        gpu.driverName(),
        swapchain.present_mode,
        state.size.width_px,
        state.size.height_px,
        state.scale,
        state.scheme,
    });

    // The daemon's window is unmapped until the first OPEN: nothing to draw into until then.
    var mapped = options.path != null;
    // Mapped for an OPEN whose file isn't laid out yet. The window maps at once (the compositor's
    // configure round trip overlaps the parse) but draws nothing until the file is ready: no empty
    // frame (≈ 5 ms the first present waits for), no flash of an empty window.
    var awaiting_open = false;
    // The last presented frame left glyphs for the next one (`Shortfall.glyphs_deferred`).
    var catching_up = false;
    const refresh_period_ms: u31 = @intCast(@max(window.refreshPeriodNs() / std.time.ns_per_ms, 1));
    while (true) {
        if (awaiting_open) {
            // Keep the shown (empty) layout at the window's size, so the file is laid out once.
            _ = try session.layout(state.size.width_px, state.layoutScale());
            if (session.openSettled()) awaiting_open = false;
        }
        if (mapped and !awaiting_open and state.wantsFrame()) {
            state.tick(core.trace.nowNs(session.io));
            const height_px = try session.layout(state.size.width_px, state.layoutScale());
            session.syncHScroll(&state);
            session.syncCaret(&state);
            state.setScrollMax(@as(i32, @intCast(height_px)) - @as(i32, @intCast(state.viewSize().height_px)));
            const viewport: document_view.Viewport = .{
                .size = state.viewSize(),
                .scale = state.layoutScale(),
                .scheme = state.scheme,
                .scroll_64 = state.scroll_64,
                .raster_cap = .{
                    .io = session.io,
                    .deadline_ns = core.trace.nowNs(session.io) + limits.frame_raster_ns_max,
                    .workers = session.workers_running,
                },
                .highlights = session.highlights(&state),
                .hints = session.hintOverlay(),
                .scrolls = .{ .entries = state.hscroll.entries(), .thumb = drawColor(if (state.scheme == .dark) style.scrollbar.thumb_dark else style.scrollbar.thumb_light) },
                // Composed after everything above changed the frame's state, so it says what's drawn.
                .status = session.statusRow(&state, options.home),
            };
            const frame = session.buildFrame(viewport);
            // Only a frame showing a new version is timed (and, with MDR_TRACE, waited for).
            var present: platform.gpu.PresentTrace = .{ .io = session.io, .wait_gpu = options.trace };
            if (session.shown_stamp) |*stamp| stamp.built_ns = core.trace.nowNs(session.io);
            const result = try gpu.presentFrame(swapchain, renderer, frame, if (session.shown_stamp != null) &present else null);
            // `.skipped` (minimised or occluded) keeps the frame dirty: it's drawn on the next expose,
            // and only a presented frame ends the cold-start measurement.
            if (result == .presented) {
                // Glyphs the deadline left out: draw again without waiting for an event (M3 task 7a),
                // unless the page is full of this screen's glyphs (more frames wouldn't add any).
                // Glyphs left to the workers redraw on their wake instead (M3 task 7b).
                catching_up = session.shortfall.glyphs_deferred > 0 and session.shortfall.glyphs_skipped == 0;
                state.dirty = catching_up;
                session.prefetchAround(viewport);
                session.notePresented();
                session.finishStamp(&present, options.trace);
            }
            if (options.first_frame_and_exit and result == .presented) {
                phases.mark("first frame");
                phases.print();
                return;
            }
        }
        // Block for one event, then drain everything already queued before drawing again, so a
        // burst (an interactive resize sends one event per configure) costs one frame, not one each.
        // While catching up on deferred glyphs, only take what is queued (each such frame
        // rasterises ≥ 1 glyph, so this ends); idle, block (0 % CPU).
        const before = state;
        if (catching_up) {
            catching_up = false;
        } else if (state.animating() and mapped) {
            // Animating: the next frame one refresh from now (a mailbox swapchain doesn't wait for
            // vsync), or sooner if a key arrives.
            if (sdl.waitEventTimeout(refresh_period_ms)) |event| state.apply(event);
        } else state.apply(try sdl.waitEvent());
        while (sdl.pollEvent()) |event| state.apply(event);
        if (state.quit) return;
        if (state.navigate_request) |request| {
            if (session.navigateTarget(request, state.scroll_64, state.scroll_max_64)) |scroll_64| state.navigateTo(scroll_64) else state.navigate_request = null;
        }
        if (state.search_request) |request| session.resolveSearch(&state, request);
        session.resolveHints(&state);
        session.resolveCaret(&state);
        session.publishPrimary(&state);
        // Esc in normal mode hid the highlights: the note about them goes too.
        if (!state.search.highlight and state.vim.mode != .search and session.search_note != .none) {
            session.search_note = .none;
            state.status_dirty = true;
        }
        if (state.reload_requested) session.requestReload();
        state.reload_requested = false;
        if (state.woken) {
            const scroll_before_64 = state.scroll_64;
            const woke = session.onWake(&state.scroll_64, &state.hscroll, &state.caret, state.viewSize().height_px);
            state.scrollShifted(state.scroll_64 - scroll_before_64);
            if (woke.redraw) state.dirty = true;
            if (woke.status) state.status_dirty = true;
            if (woke.show and !mapped) {
                window.show();
                awaiting_open = true;
                mapped = true;
                state.dirty = true;
            }
            if (woke.raise) window.raise();
        }
        state.woken = false;
        session.noteCommand(&state);
        // The status line is composed with every frame: a change to what it says only asks for one.
        if (state.status_dirty) state.dirty = true;
        state.status_dirty = false;
        if (titled_serial != session.open_serial) {
            titled_serial = session.open_serial;
            showTitle(window, session.docPath());
        }
        if (before.mode != state.mode) log.info("theme mode {t}", .{state.mode});
        if (!std.meta.eql(before.size, state.size) or before.scale != state.scale or before.scheme != state.scheme) {
            log.debug("now {d}x{d} px, scale {d}, {t}", .{
                state.size.width_px, state.size.height_px, state.scale, state.scheme,
            });
        }
    }
}

fn promptOf(direction: search_mod.Direction) u8 {
    return if (direction == .forward) '/' else '?';
}

/// The window's height in physical 1/64 px (no window is taller than the largest render).
fn viewHeight64(state: *const FrameState) i32 {
    return @as(i32, @min(state.size.height_px, limits.render_png_height_px_max)) * 64;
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

const StatusNotes = struct { gone: bool, layout_failed: bool, search: search_mod.Note, hint: hints_mod.Note };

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
    const height_px = try session.layout(width_px, render_png.scale);
    if (height_px > limits.render_png_height_px_max) {
        log.err("the document is {d} px tall; headless renders stop at {d} px until M2 tiles them", .{ height_px, limits.render_png_height_px_max });
        return error.RenderTooLarge;
    }
    const size: sdl.SizePx = .{ .width_px = width_px, .height_px = @max(height_px, 1) };
    const offscreen = try gpu.createOffscreen(size);
    defer gpu.destroyOffscreen(offscreen);
    var renderer = try gpu.createOffscreenRenderer();
    defer renderer.destroy();
    const frame = session.buildFrame(.{ .size = size, .scale = render_png.scale, .scheme = scheme, .scroll_64 = 0 });
    const rgba = try gpu.renderAndRead(offscreen, &renderer, frame);
    defer gpu.unmapOffscreen(offscreen);
    try writePng(io, session.counting.allocator(), render_png.output_path, size, rgba);
    // The PNG is written for inspection, but a render that left something out fails (goldens
    // and scripts must not pass on a truncated image; the warning above says what).
    if (session.shortfall.any()) return error.RenderIncomplete;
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

test {
    _ = navigate;
    _ = search_mod;
    _ = @import("smooth_scroll.zig");
    _ = @import("hscroll.zig");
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
    _ = edit_trace;
    _ = watcher_mod;
    _ = document_view;
}
