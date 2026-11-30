//! mdr build graph. Commands: see AGENTS.md "Commands".
//!
//! Module layout: each subsystem is a *named* module with explicit imports, so the dependency
//! direction (data plane never imports the control plane) is enforced by the compiler, not by
//! review. Each C library goes through exactly one translate-c module `c_<lib>` built from one
//! header in `src/c/`, and is imported by exactly one Zig wrapper module.
const std = @import("std");
const Translator = @import("translate_c").Translator;

/// Every module of the program, built for one (target, optimize) pair.
const Modules = struct {
    limits: *std.Build.Module,
    core: *std.Build.Module,
    c_sdl: *std.Build.Module,
    c_fc: *std.Build.Module,
    c_hb: *std.Build.Module,
    c_ub: *std.Build.Module,
    c_ft: *std.Build.Module,
    /// The only importer of `c_sdl` (SDL now; inotify, IPC, xdg-open later).
    platform: *std.Build.Module,
    /// fontconfig wrapper (`src/platform/fonts.zig`), the only importer of `c_fc`. Its own module,
    /// not part of `platform`, so the text pipeline can use it without linking SDL.
    fonts: *std.Build.Module,
    /// Data plane: font fallback, shaping, line breaking, glyph atlases (DESIGN §5).
    text: *std.Build.Module,
    /// Data plane: theme tokens and typography. Pure, imports nothing of ours.
    style: *std.Build.Module,
    /// Data plane: draw lists, glyph quads and PNG output. Pure; GPU submission lives in `platform`.
    render: *std.Build.Module,
    /// Data plane: block layout (M1: the plain-text stand-in, DESIGN §6).
    layout: *std.Build.Module,
    /// Control plane: the event loop, scheduling and commands.
    app: *std.Build.Module,
    /// Root of the executable (`src/main.zig`). Deliberately has no `c_*` import.
    main: *std.Build.Module,
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const shaders = compileShaders(b);
    const mods = createModules(b, target, optimize, null, shaders);
    const exe = b.addExecutable(.{ .name = "mdr", .root_module = mods.main });
    b.installArtifact(exe);

    // zig build run -- <args>
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run mdr").dependOn(&run_cmd.step);

    // zig build test: one test binary per module root, so a module's tests compile against
    // only what that module imports (a missing import is a compile error, not a silent pass).
    const test_step = b.step("test", "Run all unit and snapshot tests");
    const test_filters = b.option([]const []const u8, "test-filter", "Only run tests whose name contains this") orelse &.{};
    const test_roots = [_]struct { []const u8, *std.Build.Module }{
        .{ "limits", mods.limits },
        .{ "core", mods.core },
        .{ "platform", mods.platform },
        .{ "fonts", mods.fonts },
        .{ "text", mods.text },
        .{ "style", mods.style },
        .{ "render", mods.render },
        .{ "layout", mods.layout },
        .{ "app", mods.app },
        .{ "main", mods.main },
    };
    for (test_roots) |root| {
        const t = b.addTest(.{ .name = root[0], .root_module = root[1], .filters = test_filters });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    // zig build golden [-- --update]: headless renders of tests/fixtures/*.md vs tests/golden/*.png.
    // The golden diff decodes PNGs with our own decoder (render/png.zig), built for the host.
    const limits_host = b.createModule(.{
        .root_source_file = b.path("src/limits.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const png_host = b.createModule(.{
        .root_source_file = b.path("src/render/png.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
        .imports = &.{.{ .name = "limits", .module = limits_host }},
    });
    const golden_tool = addTool(b, "golden", "tools/golden.zig", .ReleaseSafe, &.{
        .{ .name = "png", .module = png_host },
    });
    const golden_run = b.addRunArtifact(golden_tool);
    golden_run.addArtifactArg(exe);
    golden_run.addArgs(&.{ "tests/fixtures", "tests/golden" });
    golden_run.addPassthruArgs();
    golden_run.setCwd(b.path("."));
    golden_run.has_side_effects = true;
    b.step("golden", "Render fixtures headless and diff against goldens").dependOn(&golden_run.step);

    // zig build bench: always ReleaseFast, regardless of -Doptimize, so numbers are comparable.
    // The cold-start bench runs a ReleaseFast mdr offscreen; -Dbench-window adds real windows.
    const fast = createModules(b, target, .ReleaseFast, null, shaders);
    const exe_fast = b.addExecutable(.{ .name = "mdr", .root_module = fast.main });
    const bench_window = b.option(bool, "bench-window", "bench: also time cold start with real windows (they flash)") orelse false;
    const bench_tool = addTool(b, "bench", "tools/bench.zig", .ReleaseFast, &.{
        .{ .name = "core", .module = fast.core },
        .{ .name = "limits", .module = fast.limits },
        .{ .name = "text", .module = fast.text },
        .{ .name = "layout", .module = fast.layout },
        .{ .name = "render", .module = fast.render },
        .{ .name = "platform", .module = fast.platform },
        .{ .name = "app", .module = fast.app },
    });
    const bench_run = b.addRunArtifact(bench_tool);
    bench_run.addArtifactArg(exe_fast);
    // The AGENTS.md budgets are set for a 50 KB README (tests/bench/README.md says where it's from).
    bench_run.addArg("tests/bench/nixpkgs-readme.md");
    if (bench_window) bench_run.addArg("--window");
    bench_run.setCwd(b.path("."));
    bench_run.has_side_effects = true;
    const bench_test = b.addTest(.{ .name = "bench", .root_module = bench_tool.root_module, .filters = test_filters });
    test_step.dependOn(&b.addRunArtifact(bench_test).step);
    b.step("bench", "Run benchmarks against the AGENTS.md budgets").dependOn(&bench_run.step);

    // zig build atlas-dump -- <prefix> ["text"]: dev-only preview of the text pipeline's glyphs.
    const atlas_dump_tool = addTool(b, "atlas-dump", "tools/atlas_dump.zig", .ReleaseFast, &.{
        .{ .name = "text", .module = fast.text },
        .{ .name = "fonts", .module = fast.fonts },
        .{ .name = "limits", .module = fast.limits },
        .{ .name = "render", .module = fast.render },
    });
    const atlas_dump_run = b.addRunArtifact(atlas_dump_tool);
    atlas_dump_run.addPassthruArgs();
    atlas_dump_run.setCwd(b.path("."));
    atlas_dump_run.has_side_effects = true;
    b.step("atlas-dump", "Rasterise a paragraph and dump the glyph atlases as PNG (dev-only)").dependOn(&atlas_dump_run.step);

    // zig build size: ReleaseSmall + strip, print the size against the 3 MB budget.
    const small = createModules(b, target, .ReleaseSmall, true, shaders);
    const exe_small = b.addExecutable(.{ .name = "mdr", .root_module = small.main });
    const size_tool = addTool(b, "size", "tools/size.zig", .ReleaseSafe, &.{});
    const size_run = b.addRunArtifact(size_tool);
    size_run.addArtifactArg(exe_small);
    size_run.has_side_effects = true;
    b.step("size", "Build ReleaseSmall + stripped and print the binary size").dependOn(&size_run.step);
}

fn createModules(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    strip: ?bool,
    shaders: Shaders,
) Modules {
    const limits = b.createModule(.{
        .root_source_file = b.path("src/limits.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });
    const core = b.createModule(.{
        .root_source_file = b.path("src/core/core.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{.{ .name = "limits", .module = limits }},
    });
    const c_sdl = translateC(b, target, optimize, "src/c/sdl.h", "sdl3");
    const c_fc = translateC(b, target, optimize, "src/c/fontconfig.h", "fontconfig");
    const fonts = b.createModule(.{
        .root_source_file = b.path("src/platform/fonts.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true,
        .imports = &.{
            .{ .name = "limits", .module = limits },
            .{ .name = "c_fc", .module = c_fc },
        },
    });
    const c_hb = translateC(b, target, optimize, "src/c/harfbuzz.h", "harfbuzz");
    const c_ub = translateC(b, target, optimize, "src/c/unibreak.h", "libunibreak");
    const c_ft = translateC(b, target, optimize, "src/c/freetype.h", "freetype2");
    const text = b.createModule(.{
        .root_source_file = b.path("src/text/text.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "limits", .module = limits },
            .{ .name = "core", .module = core },
            .{ .name = "fonts", .module = fonts },
            .{ .name = "c_hb", .module = c_hb },
            .{ .name = "c_ub", .module = c_ub },
            .{ .name = "c_ft", .module = c_ft },
        },
    });
    const render = b.createModule(.{
        .root_source_file = b.path("src/render/render.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "limits", .module = limits },
            .{ .name = "text", .module = text },
        },
    });
    const platform = b.createModule(.{
        .root_source_file = b.path("src/platform/platform.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true,
        .imports = &.{
            .{ .name = "limits", .module = limits },
            .{ .name = "core", .module = core },
            .{ .name = "c_sdl", .module = c_sdl },
            .{ .name = "render", .module = render },
        },
    });
    // SPIR-V embedded with `@embedFile("<name>")`: each anonymous import's root is a generated .spv.
    for (shaders.names, shaders.spirv) |name, spirv| platform.addAnonymousImport(name, .{ .root_source_file = spirv });
    const style = b.createModule(.{
        .root_source_file = b.path("src/style/style.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });
    const layout = b.createModule(.{
        .root_source_file = b.path("src/layout/layout.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "limits", .module = limits },
            .{ .name = "core", .module = core },
            .{ .name = "text", .module = text },
        },
    });
    const app = b.createModule(.{
        .root_source_file = b.path("src/app/app.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true,
        .imports = &.{
            .{ .name = "limits", .module = limits },
            .{ .name = "core", .module = core },
            .{ .name = "platform", .module = platform },
            .{ .name = "style", .module = style },
            .{ .name = "render", .module = render },
            .{ .name = "fonts", .module = fonts },
            .{ .name = "text", .module = text },
            .{ .name = "layout", .module = layout },
        },
    });
    const main = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true,
        .imports = &.{.{ .name = "app", .module = app }},
    });
    return .{
        .limits = limits,
        .core = core,
        .c_sdl = c_sdl,
        .c_fc = c_fc,
        .c_hb = c_hb,
        .c_ub = c_ub,
        .c_ft = c_ft,
        .platform = platform,
        .fonts = fonts,
        .text = text,
        .style = style,
        .render = render,
        .layout = layout,
        .app = app,
        .main = main,
    };
}

/// GLSL 450 → SPIR-V (DESIGN §7), compiled once: the bytecode doesn't depend on the target.
/// `glslangValidator` comes from the dev shell (flake.nix), found on PATH when the step runs.
const Shaders = struct {
    const sources = [_][]const u8{ "quad.vert", "quad.frag" };
    names: [sources.len][]const u8,
    spirv: [sources.len]std.Build.LazyPath,
};

fn compileShaders(b: *std.Build) Shaders {
    var shaders: Shaders = undefined;
    for (Shaders.sources, &shaders.names, &shaders.spirv) |source, *name, *spirv| {
        name.* = b.fmt("{s}.spv", .{source});
        const glslang = b.addSystemCommand(&.{ "glslangValidator", "--quiet", "-V", "--target-env", "vulkan1.0", "-g0", "-Os", "-o" });
        spirv.* = glslang.addOutputFileArg2(name.*, .{});
        glslang.addFileArg2(b.path(b.fmt("shaders/{s}", .{source})), .{});
    }
    return shaders;
}

/// One C header → one Zig module, linked through pkg-config (the Nix dev shell provides the
/// `.pc` files; their `-Wl,-rpath,…` becomes the binary's RPATH). Not `.force`: Zig rejects
/// nixpkgs' extra `-Wl,--enable-new-dtags` under `.force`, and ignores it under `.yes`. A missing
/// `.pc` still fails, at link time, because the fallback `-l<pkg-config name>` doesn't exist.
fn translateC(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    header: []const u8,
    pkg_config_name: []const u8,
) *std.Build.Module {
    const translator: Translator = .init(b.dependency("translate_c", .{}), .{
        .c_source_file = b.path(header),
        .target = target,
        .optimize = optimize,
        .link_system_libs = &.{.{
            .name = pkg_config_name,
            .options = .{ .use_pkg_config = .yes },
        }},
    });
    return translator.mod;
}

/// Dev-only host tool under tools/ (never installed, never shipped).
fn addTool(
    b: *std.Build,
    name: []const u8,
    root: []const u8,
    optimize: std.builtin.OptimizeMode,
    imports: []const std.Build.Module.Import,
) *std.Build.Step.Compile {
    return b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(root),
            .target = b.graph.host,
            .optimize = optimize,
            .imports = imports,
        }),
    });
}
