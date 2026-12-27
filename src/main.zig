//! mdr entry point: CLI parsing, the single-instance hand-off (DESIGN §8, ADR-041), then starts
//! the App.
const std = @import("std");
const app = @import("app");
const limits = @import("limits");
const build_options = @import("build_options");

const ipc = app.ipc;
const log = std.log.scoped(.main);

const usage =
    \\usage: mdr [--theme system|light|dark] [--] <file.md>
    \\       mdr --daemon [--theme system|light|dark]
    \\       mdr --version
    \\       mdr --write-config [--force]
    \\       mdr --first-frame-and-exit [--theme system|light|dark] [--] <file.md>
    \\       mdr --render-png <out.png> --width <css px> [--scale <ratio>] [--theme light|dark] [--] <file.md>
    \\A running mdr shows <file.md> in place of its document and this process exits; --daemon
    \\starts one without a window until the first file arrives. --version prints the version
    \\and exits. --write-config writes the default config file (--force replaces an existing
    \\one). --first-frame-and-exit and --render-png always run on their own. Each flag at
    \\most once; `--` ends the flags.
    \\
;

/// One line on stdout for `--version`: `mdr <version>`, built from `build.zig.zon`.
fn versionLine(buffer: []u8) []const u8 {
    return std.fmt.bufPrint(buffer, "mdr {s}\n", .{build_options.version}) catch unreachable;
}

pub fn main(init: std.process.Init) !void {
    const start = std.Io.Timestamp.now(init.io, .awake);
    // Startup allocation (argv copy) into the process arena: allowed, happens once.
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var options = parseArgs(args[1..]) catch {
        std.debug.print(usage, .{});
        std.process.exit(2);
    };
    if (options.version) {
        var buffer: [64]u8 = undefined;
        std.Io.File.stdout().writeStreamingAll(init.io, versionLine(&buffer)) catch std.process.exit(1);
        return;
    }
    // The edit-to-photon bench (ADR-043): an environment variable, so a daemon spawned by the
    // nvim plugin inherits it from the editor's environment as well.
    if (init.environ_map.get("MDR_TRACE")) |flag| options.trace = std.mem.eql(u8, flag, "1");
    options.home = init.environ_map.get("HOME");
    options.cache_dir = cacheDir(arena, init.environ_map);
    if (configPath(arena, init.environ_map)) |resolved| {
        options.config_path = resolved.path;
        options.config_explicit = resolved.explicit;
    }
    if (options.write_config) {
        // `--write-config` touches only the config file: no IPC, window or GPU.
        const path = options.config_path orelse {
            std.debug.print("mdr: cannot determine the config path\n", .{});
            std.process.exit(1);
        };
        app.default_config.writeFile(init.io, path, options.write_config_force) catch |err| {
            switch (err) {
                error.PathAlreadyExists => std.debug.print("mdr: {s} already exists (use --force)\n", .{path}),
                else => std.debug.print("mdr: cannot write {s}\n", .{path}),
            }
            std.process.exit(1);
        };
        return;
    }
    // The SVG face: read here, before SDL or any worker thread exists (ADR-013, ADR-018).
    options.svg_font = init.environ_map.get("MDR_SVG_FONT");
    // Grammar discovery (DESIGN §11): the same "read the environment once" rule. nvim-treesitter's
    // roots need `:set nvimgrammars`, which does not exist yet.
    options.grammars = .{
        .path = init.environ_map.get("MDR_GRAMMAR_PATH"),
        .data = dataGrammars(arena, init.environ_map),
        .injected = init.environ_map.get("MDR_GRAMMAR_DIR"),
    };
    // The config file (DESIGN §9, ADR-095): loaded before the claim so the identity can hash it,
    // but an implicit missing file is not generated until this process becomes the instance
    // (ADR-099): a launch that hands off must not rewrite a deleted config.
    var config_state: app.ConfigState = .{};
    app.loadConfigForClaim(init.io, options, &config_state);
    if (!options.theme_given) options.theme_mode = app.startupThemeMode(options, &config_state.config);
    // The instance identity (DESIGN §8): version, executable and config, so a stale instance — an
    // older binary, or one serving a different config — is replaced rather than handed to. Only a
    // clean config may replace a running instance (ADR-099).
    var identity = app.ipc.Identity.init(init.io, build_options.version, options.config_path orelse "", config_state.fingerprint);
    identity.config_clean = config_state.clean;
    options.identity = &identity;
    // The bench and headless renders are measurements: they never talk to a running instance.
    const single_instance = options.render_png == null and !options.first_frame_and_exit;
    var absolute: [std.fs.max_path_bytes]u8 = undefined;
    var instance: ipc.Instance = undefined;
    var serving = false;
    defer if (serving) instance.release();
    if (single_instance) {
        if (options.path) |path| options.path = absolutePath(init.io, path, config_state.config.markdown_only, &absolute) catch std.process.exit(1);
        switch (claimInstance(init.io, init.environ_map, options, &identity)) {
            .handed_off => return,
            .standalone => {},
            .instance => |claimed| {
                instance = claimed;
                serving = true;
                options.instance = &instance;
            },
        }
    }
    app.finishConfigForInstance(init.io, &options, &config_state, &identity, options.instance);
    app.run(init.io, arena, benchStart(init.environ_map, options, start), options, &config_state.config, config_state.fingerprint) catch |err| {
        // The failing call and its message were logged where it happened.
        std.debug.print("mdr: {s}\n", .{@errorName(err)});
        if (serving) instance.release();
        std.process.exit(1);
    };
}

/// `$XDG_CACHE_HOME/mdr/img` (the spec requires an absolute XDG path), else
/// `$HOME/.cache/mdr/img`; null when neither is usable. Allocated once in the process arena.
fn cacheDir(arena: std.mem.Allocator, environ: *const std.process.Environ.Map) ?[]const u8 {
    if (environ.get("XDG_CACHE_HOME")) |base| {
        if (!std.fs.path.isAbsolute(base)) return null;
        return std.fmt.allocPrint(arena, "{s}/mdr/img", .{base}) catch null;
    }
    const home = environ.get("HOME") orelse return null;
    if (!std.fs.path.isAbsolute(home)) return null;
    return std.fmt.allocPrint(arena, "{s}/.cache/mdr/img", .{home}) catch null;
}

/// The resolved startup config path and whether it came from `MDR_CONFIG` (explicit paths
/// skip auto-generation; DESIGN §9, ADR-096).
const ConfigPath = struct { path: []const u8, explicit: bool };

/// `$MDR_CONFIG` when non-empty and absolute (explicit), else
/// `$XDG_CONFIG_HOME/mdr/config.toml` when `XDG_CONFIG_HOME` is absolute and non-empty, else
/// `$HOME/.config/mdr/config.toml` when `HOME` is absolute; null when none is usable.
/// Allocated once in the process arena.
fn configPath(arena: std.mem.Allocator, environ: *const std.process.Environ.Map) ?ConfigPath {
    if (environ.get("MDR_CONFIG")) |explicit| {
        if (explicit.len > 0 and std.fs.path.isAbsolute(explicit)) {
            return .{ .path = explicit, .explicit = true };
        }
    }
    if (environ.get("XDG_CONFIG_HOME")) |base| {
        if (base.len > 0 and std.fs.path.isAbsolute(base)) {
            const path = std.fmt.allocPrint(arena, "{s}/mdr/config.toml", .{base}) catch return null;
            return .{ .path = path, .explicit = false };
        }
    }
    const home = environ.get("HOME") orelse return null;
    if (home.len == 0 or !std.fs.path.isAbsolute(home)) return null;
    const path = std.fmt.allocPrint(arena, "{s}/.config/mdr/config.toml", .{home}) catch return null;
    return .{ .path = path, .explicit = false };
}

/// `$XDG_DATA_HOME/mdr/grammars`, else `$HOME/.local/share/mdr/grammars`; null when neither is an
/// absolute path. Allocated once in the process arena (DESIGN §11's second search root).
fn dataGrammars(arena: std.mem.Allocator, environ: *const std.process.Environ.Map) ?[]const u8 {
    if (environ.get("XDG_DATA_HOME")) |base| {
        if (!std.fs.path.isAbsolute(base)) return null;
        return std.fmt.allocPrint(arena, "{s}/mdr/grammars", .{base}) catch null;
    }
    const home = environ.get("HOME") orelse return null;
    if (!std.fs.path.isAbsolute(home)) return null;
    return std.fmt.allocPrint(arena, "{s}/.local/share/mdr/grammars", .{home}) catch null;
}

/// The document's absolute path with symlinks resolved, so that an instance compares the path
/// a second `mdr` sends with the one it shows. A missing or oversized file is refused here,
/// before a running instance is bothered with it.
fn absolutePath(io: std.Io, path: []const u8, markdown_only: bool, buffer: *[std.fs.max_path_bytes]u8) error{DocumentOpen}![]const u8 {
    app.checkDocument(io, path, markdown_only) catch return error.DocumentOpen;
    const len = std.Io.Dir.cwd().realPathFile(io, path, buffer) catch |err| {
        log.err("cannot resolve {s}: {t}", .{ path, err });
        return error.DocumentOpen;
    };
    if (len > limits.ipc_path_bytes_max) {
        log.err("{s} resolves to a path of {d} bytes; the limit is {d}", .{ path, len, limits.ipc_path_bytes_max });
        return error.DocumentOpen;
    }
    return buffer[0..len];
}

const Claimed = union(enum) { instance: ipc.Instance, handed_off, standalone };

/// Becomes the instance, or hands the file to the running one. If the socket can't be used at
/// all, a window still opens on its own (logged); a daemon without a socket is pointless, so
/// it exits instead.
fn claimInstance(io: std.Io, environ: *const std.process.Environ.Map, options: app.Options, identity: *const ipc.Identity) Claimed {
    const daemon = options.path == null;
    const paths = ipc.Paths.init(environ.get("XDG_RUNTIME_DIR")) catch {
        log.warn("the IPC socket path is too long: running without single instance", .{});
        if (daemon) std.process.exit(1);
        return .standalone;
    };
    const open: ?ipc.Open = if (options.path) |path| .{ .path = path, .flags = .{ .focus = true } } else null;
    const claim = ipc.claim(io, paths, open, identity) catch |err| switch (err) {
        error.InstanceRefused => std.process.exit(1), // The instance's message was printed.
        else => {
            log.warn("cannot reach or become the running mdr at {s} ({t}): running on its own", .{ paths.socketPath(), err });
            if (daemon) std.process.exit(1);
            return .standalone;
        },
    };
    return switch (claim) {
        .instance => |claimed| .{ .instance = claimed },
        .handed_off => {
            if (options.theme_mode != .system) log.info("the running mdr keeps its own theme", .{});
            return .handed_off;
        },
    };
}

/// The cold-start bench times from before it spawns us (exec and loading ~60 shared libraries
/// take 10–20 ms before `main`, M2 review): it passes that instant on the shared monotonic clock.
fn benchStart(environ: *const std.process.Environ.Map, options: app.Options, start: std.Io.Timestamp) std.Io.Timestamp {
    if (!options.first_frame_and_exit) return start;
    const text = environ.get("MDR_BENCH_SPAWN_NS") orelse return start;
    const spawn_ns = std.fmt.parseInt(i96, text, 10) catch return start;
    if (spawn_ns > start.nanoseconds or start.nanoseconds - spawn_ns > std.time.ns_per_s * 10) return start;
    return .{ .nanoseconds = spawn_ns };
}

/// A repeated flag is a usage error rather than "last one wins": `--width 900 … --width 4` is
/// more likely a mistake than a choice.
fn parseArgs(args: []const [:0]const u8) error{Usage}!app.Options {
    var options: app.Options = .{ .path = null };
    var daemon = false;
    var path: ?[]const u8 = null;
    var render_png_path: ?[]const u8 = null;
    var width_px: ?u32 = null;
    var scale: ?f32 = null;
    var theme_mode: ?@TypeOf(options.theme_mode) = null;
    var version = false;
    var write_config = false;
    var write_config_force = false;
    var flags_ended = false;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (flags_ended or !std.mem.startsWith(u8, arg, "-")) {
            if (path != null) return error.Usage;
            path = arg;
        } else if (std.mem.eql(u8, arg, "--")) {
            flags_ended = true;
        } else if (std.mem.eql(u8, arg, "--version")) {
            if (version) return error.Usage;
            version = true;
        } else if (std.mem.eql(u8, arg, "--write-config")) {
            if (write_config) return error.Usage;
            write_config = true;
        } else if (std.mem.eql(u8, arg, "--force")) {
            if (write_config_force) return error.Usage;
            write_config_force = true;
        } else if (std.mem.eql(u8, arg, "--daemon")) {
            if (daemon) return error.Usage;
            daemon = true;
        } else if (std.mem.eql(u8, arg, "--first-frame-and-exit")) {
            if (options.first_frame_and_exit) return error.Usage;
            options.first_frame_and_exit = true;
        } else if (std.mem.eql(u8, arg, "--render-png")) {
            if (render_png_path != null) return error.Usage;
            render_png_path = try value(args, &index);
        } else if (std.mem.eql(u8, arg, "--width")) {
            if (width_px != null) return error.Usage;
            width_px = std.fmt.parseInt(u32, try value(args, &index), 10) catch return error.Usage;
        } else if (std.mem.eql(u8, arg, "--scale")) {
            if (scale != null) return error.Usage;
            scale = std.fmt.parseFloat(f32, try value(args, &index)) catch return error.Usage;
        } else if (std.mem.eql(u8, arg, "--theme")) {
            if (theme_mode != null) return error.Usage;
            theme_mode = std.meta.stringToEnum(@TypeOf(options.theme_mode), try value(args, &index)) orelse
                return error.Usage;
        } else {
            return error.Usage;
        }
    }
    if (write_config or write_config_force) {
        // `--write-config` is a whole invocation: only `--force` may accompany it.
        if (!write_config or version or path != null or daemon or options.first_frame_and_exit or
            render_png_path != null or width_px != null or scale != null or theme_mode != null) return error.Usage;
        options.write_config = true;
        options.write_config_force = write_config_force;
        return options;
    }
    if (version) {
        // `--version` is a whole invocation: no other flag and no file.
        if (path != null or daemon or options.first_frame_and_exit or render_png_path != null or
            width_px != null or scale != null or theme_mode != null) return error.Usage;
        options.version = true;
        return options;
    }
    if (daemon) {
        // A daemon starts empty and waits for OPEN; the measurements need a file.
        if (path != null or options.first_frame_and_exit or render_png_path != null) return error.Usage;
    } else {
        options.path = path orelse return error.Usage;
    }
    if (theme_mode) |mode| {
        options.theme_mode = mode;
        options.theme_given = true;
    }
    if (render_png_path) |output_path| {
        if (options.first_frame_and_exit) return error.Usage;
        options.render_png = .{ .output_path = output_path, .width_px = width_px orelse return error.Usage, .scale = scale orelse 1 };
    } else if (width_px != null or scale != null) {
        return error.Usage;
    }
    // The two modes exclude each other, and a headless render always has a width.
    std.debug.assert(options.render_png == null or !options.first_frame_and_exit);
    return options;
}

/// The value after a flag (`--width 900`), advancing `index` past it.
fn value(args: []const [:0]const u8, index: *usize) error{Usage}![]const u8 {
    index.* += 1;
    if (index.* >= args.len) return error.Usage;
    return args[index.*];
}

test parseArgs {
    const window = try parseArgs(&.{ "--first-frame-and-exit", "--theme", "dark", "README.md" });
    try std.testing.expectEqualStrings("README.md", window.path.?);
    try std.testing.expect(window.first_frame_and_exit);
    try std.testing.expectEqual(.dark, window.theme_mode);
    try std.testing.expectEqual(null, window.render_png);

    const dashed = try parseArgs(&.{ "--theme", "light", "--", "-notes.md" });
    try std.testing.expectEqualStrings("-notes.md", dashed.path.?);

    const daemon = try parseArgs(&.{ "--daemon", "--theme", "dark" });
    try std.testing.expectEqual(null, daemon.path);
    try std.testing.expectEqual(.dark, daemon.theme_mode);
    try std.testing.expectEqual(.light, dashed.theme_mode);

    const headless = try parseArgs(&.{ "--render-png", "out.png", "--width", "900", "a.md" });
    try std.testing.expectEqualStrings("out.png", headless.render_png.?.output_path);
    try std.testing.expectEqual(@as(u32, 900), headless.render_png.?.width_px);
    try std.testing.expectEqual(.system, headless.theme_mode);
    try std.testing.expect(!headless.theme_given);
    try std.testing.expectEqual(@as(f32, 1), headless.render_png.?.scale);
    const themed = try parseArgs(&.{ "--theme", "light", "a.md" });
    try std.testing.expect(themed.theme_given);

    const scaled = try parseArgs(&.{ "--render-png", "out.png", "--width", "900", "--scale", "1.25", "a.md" });
    try std.testing.expectEqual(@as(f32, 1.25), scaled.render_png.?.scale);

    const version = try parseArgs(&.{"--version"});
    try std.testing.expect(version.version);
    try std.testing.expectEqual(null, version.path);

    const written = try parseArgs(&.{"--write-config"});
    try std.testing.expect(written.write_config and !written.write_config_force);
    try std.testing.expectEqual(null, written.path);
    const forced = try parseArgs(&.{ "--write-config", "--force" });
    try std.testing.expect(forced.write_config and forced.write_config_force);
    for ([_][]const [:0]const u8{
        &.{"--force"},
        &.{ "--write-config", "a.md" },
        &.{ "--write-config", "--daemon" },
        &.{ "--write-config", "--version" },
        &.{ "--write-config", "--write-config" },
        &.{ "--write-config", "--force", "--force" },
    }) |bad| try std.testing.expectError(error.Usage, parseArgs(bad));

    for ([_][]const [:0]const u8{
        &.{},
        &.{ "a.md", "b.md" },
        &.{ "--bogus", "a.md" },
        &.{ "--render-png", "out.png", "a.md" }, // no --width
        &.{ "--width", "900", "a.md" }, // --width without --render-png
        &.{ "--scale", "2", "a.md" }, // --scale without --render-png
        &.{ "--render-png", "o.png", "--width", "9", "--scale", "x", "a.md" },
        &.{ "--render-png", "out.png", "--width", "wide", "a.md" },
        &.{ "--theme", "sepia", "a.md" },
        &.{"--render-png"},
        &.{ "--theme", "dark", "--theme", "light", "a.md" },
        &.{ "--first-frame-and-exit", "--first-frame-and-exit", "a.md" },
        &.{ "--render-png", "h.png", "--render-png", "i.png", "--width", "900", "a.md" },
        &.{ "--render-png", "h.png", "--width", "900", "--width", "4", "a.md" },
        &.{ "--", "a.md", "b.md" },
        &.{"-"},
        &.{ "--daemon", "a.md" },
        &.{ "--daemon", "--daemon" },
        &.{ "--daemon", "--first-frame-and-exit" },
        &.{ "--daemon", "--render-png", "o.png", "--width", "9" },
        &.{ "--version", "a.md" },
        &.{ "--version", "--version" },
        &.{ "--version", "--daemon" },
        &.{ "--version", "--theme", "dark" },
        &.{ "--render-png", "o.png", "--width", "9", "--version" },
    }) |bad| try std.testing.expectError(error.Usage, parseArgs(bad));
}

test versionLine {
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("mdr " ++ build_options.version ++ "\n", versionLine(&buffer));
}

test configPath {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Env = std.process.Environ.Map;

    // An absolute XDG_CONFIG_HOME wins over HOME.
    {
        var environ = Env.init(std.testing.allocator);
        defer environ.deinit();
        try environ.put("XDG_CONFIG_HOME", "/tmp/xdg");
        try environ.put("HOME", "/home/user");
        const resolved = configPath(arena, &environ).?;
        try std.testing.expectEqualStrings("/tmp/xdg/mdr/config.toml", resolved.path);
        try std.testing.expect(!resolved.explicit);
    }
    // MDR_CONFIG (absolute, non-empty) wins over XDG_CONFIG_HOME and HOME.
    {
        var environ = Env.init(std.testing.allocator);
        defer environ.deinit();
        try environ.put("MDR_CONFIG", "/tmp/override.toml");
        try environ.put("XDG_CONFIG_HOME", "/tmp/xdg");
        try environ.put("HOME", "/home/user");
        const resolved = configPath(arena, &environ).?;
        try std.testing.expectEqualStrings("/tmp/override.toml", resolved.path);
        try std.testing.expect(resolved.explicit);
    }
    // Unset, empty or relative MDR_CONFIG falls back to XDG/HOME with explicit=false.
    for ([_]?[]const u8{ null, "", "relative/config.toml" }) |override_path| {
        var environ = Env.init(std.testing.allocator);
        defer environ.deinit();
        if (override_path) |path| try environ.put("MDR_CONFIG", path);
        try environ.put("XDG_CONFIG_HOME", "/tmp/xdg");
        try environ.put("HOME", "/home/user");
        const resolved = configPath(arena, &environ).?;
        try std.testing.expectEqualStrings("/tmp/xdg/mdr/config.toml", resolved.path);
        try std.testing.expect(!resolved.explicit);
    }
    // Unset, relative or empty XDG_CONFIG_HOME falls back to HOME (ADR-095).
    for ([_]?[]const u8{ null, "relative/xdg", "" }) |base| {
        var environ = Env.init(std.testing.allocator);
        defer environ.deinit();
        if (base) |xdg| try environ.put("XDG_CONFIG_HOME", xdg);
        try environ.put("HOME", "/home/user");
        const resolved = configPath(arena, &environ).?;
        try std.testing.expectEqualStrings("/home/user/.config/mdr/config.toml", resolved.path);
        try std.testing.expect(!resolved.explicit);
    }
    // Missing, empty or relative HOME leaves no usable path when XDG_CONFIG_HOME is unusable.
    for ([_]?[]const u8{ null, "", "relative/home" }) |home| {
        var environ = Env.init(std.testing.allocator);
        defer environ.deinit();
        try environ.put("XDG_CONFIG_HOME", "relative/xdg");
        if (home) |dir| try environ.put("HOME", dir);
        try std.testing.expectEqual(null, configPath(arena, &environ));
    }
}
