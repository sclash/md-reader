//! mdr build graph. Commands: see AGENTS.md "Commands".
//!
//! Module layout: each subsystem is a *named* module with explicit imports, so the dependency
//! direction (data plane never imports the control plane) is enforced by the compiler, not by
//! review. Each C library goes through exactly one translate-c module `c_<lib>` built from one
//! header in `src/c/`, and is imported by exactly one Zig wrapper module.
const std = @import("std");
const Translator = @import("translate_c").Translator;

/// The package version: `build.zig.zon` is the one source (the flake reads the same field),
/// embedded into the build script at compile time so `mdr --version` can print it.
const mdr_version = blk: {
    const manifest = @embedFile("build.zig.zon");
    const key = ".version = \"";
    const start = std.mem.indexOf(u8, manifest, key) orelse @compileError("build.zig.zon has no .version");
    const rest = manifest[start + key.len ..];
    const end = std.mem.indexOfScalar(u8, rest, '"') orelse @compileError("build.zig.zon .version is unterminated");
    break :blk rest[0..end];
};

/// Every module of the program, built for one (target, optimize) pair.
const Modules = struct {
    limits: *std.Build.Module,
    core: *std.Build.Module,
    c_sdl: *std.Build.Module,
    c_fc: *std.Build.Module,
    c_hb: *std.Build.Module,
    c_ub: *std.Build.Module,
    c_ft: *std.Build.Module,
    c_cmark: *std.Build.Module,
    c_stb: *std.Build.Module,
    c_lunasvg: *std.Build.Module,
    c_ts: *std.Build.Module,
    /// Data plane: tree-sitter runtime, bounded allocator, grammar discovery (DESIGN §11), the
    /// only importer of `c_ts`.
    highlight: *std.Build.Module,
    /// Data plane: image decode and its bounded caches (DESIGN §14), the only importer of `c_stb`
    /// and `c_lunasvg`.
    image: *std.Build.Module,
    /// Data plane: the cmark-gfm bridge (DESIGN §4), the only importer of `c_cmark`.
    md: *std.Build.Module,
    /// The only importer of `c_sdl` (SDL now; inotify, IPC, xdg-open later).
    platform: *std.Build.Module,
    /// fontconfig wrapper (`src/platform/fonts.zig`), the only importer of `c_fc`. Its own module,
    /// not part of `platform`, so the text pipeline can use it without linking SDL.
    fonts: *std.Build.Module,
    /// Data plane: font fallback, shaping, line breaking, glyph atlases (DESIGN §5).
    text: *std.Build.Module,
    /// Data plane: the TeX parser and Appendix-G layout over the MATH table (DESIGN §12).
    math: *std.Build.Module,
    /// Data plane: Mermaid's flowchart parser and dagre's layered layout (DESIGN §13).
    diagram: *std.Build.Module,
    /// Data plane: theme tokens and typography. Pure, imports nothing of ours.
    style: *std.Build.Module,
    /// Control-plane input: the pure key → command machine and command-line parser. Imports `style`.
    vim: *std.Build.Module,
    /// Data plane: draw lists, glyph quads and PNG output. Pure; GPU submission lives in `platform`.
    render: *std.Build.Module,
    /// Data plane: block layout (M1: the plain-text stand-in, DESIGN §6).
    layout: *std.Build.Module,
    /// Control plane: the event loop, scheduling and commands.
    app: *std.Build.Module,
    /// Root of the executable (`src/main.zig`). Deliberately has no `c_*` import.
    main: *std.Build.Module,
};

/// Every fixture in tests/fixtures (the md module's differential test edits each one).
const md_fixtures = [_][]const u8{ "empty.md", "frontmatter.md", "m1-mixed-scripts.md", "m2-alerts.md", "m2-blocks.md", "m2-code.md", "m2-decorations.md", "m2-fallback.md", "m2-footnotes.md", "m2-inline.md", "m2-lists.md", "m2-tables.md", "m5-html.md", "m6-code.md", "m8-flowchart.md", "m8-sequence.md", "m8-pie.md", "math.md" };

/// The math engine's box-tree snapshots (`tests/math/<case>.tex` → `.box.txt`).
const math_cases = [_][]const u8{ "basic", "fraction", "scripts", "radical", "delimiters", "accents", "alphabet", "text", "environments", "env-cases", "env-aligned", "env-array", "extras", "macros" };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const shaders = compileShaders(b);
    const gemoji = generateGemoji(b);
    const mods = createModules(b, target, optimize, null, shaders, gemoji);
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
        .{ "md", mods.md },
        .{ "highlight", mods.highlight },
        .{ "image", mods.image },
        .{ "platform", mods.platform },
        .{ "fonts", mods.fonts },
        .{ "text", mods.text },
        .{ "math", mods.math },
        .{ "diagram", mods.diagram },
        .{ "style", mods.style },
        .{ "render", mods.render },
        .{ "layout", mods.layout },
        .{ "vim", mods.vim },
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

    // zig build nvim-test: the Neovim plugin against the real IPC server (dev-only, needs nvim).
    const nvim_test_tool = addTool(b, "nvim-test", "tools/nvim_plugin_test.zig", .Debug, &.{
        .{ .name = "app", .module = mods.app },
        .{ .name = "platform", .module = mods.platform },
    });
    const nvim_test_run = b.addRunArtifact(nvim_test_tool);
    nvim_test_run.setCwd(b.path("."));
    nvim_test_run.has_side_effects = true;
    b.step("nvim-test", "Run the Neovim plugin headless against the IPC server (dev-only, needs nvim)").dependOn(&nvim_test_run.step);

    // The dump tools are how hostile inputs get probed: their modules keep safety checks on
    // (ReleaseFast's hid a layout panic from the M2 review's probes).
    const safe = createModules(b, target, .ReleaseSafe, null, shaders, gemoji);

    // zig build gh-compare [-- --scale S --theme T --rows A-B names…]: dev-only side-by-side
    // review (DESIGN §16): our renders vs Chromium screenshots of tools/gh-reference.sh's page.
    // math-spans feeds the MathJax reference with our parser's exact TeX (ADR-079).
    const math_spans_tool = addTool(b, "math-spans", "tools/math_spans.zig", .ReleaseSafe, &.{
        .{ .name = "core", .module = safe.core },
        .{ .name = "limits", .module = safe.limits },
        .{ .name = "md", .module = safe.md },
    });
    const math_spans_run = b.addRunArtifact(math_spans_tool);
    math_spans_run.addPassthruArgs();
    math_spans_run.setCwd(b.path("."));
    math_spans_run.has_side_effects = true;
    b.step("math-spans", "Print every math run's TeX, in document order, as JSON (dev-only)").dependOn(&math_spans_run.step);

    const gh_compare_tool = addTool(b, "gh-compare", "tools/gh_compare.zig", .ReleaseSafe, &.{
        .{ .name = "png", .module = png_host },
    });
    const gh_compare_run = b.addRunArtifact(gh_compare_tool);
    gh_compare_run.addArtifactArg(exe);
    gh_compare_run.addArg("tests/fixtures");
    gh_compare_run.addArtifactArg(math_spans_tool);
    gh_compare_run.addPassthruArgs();
    gh_compare_run.setCwd(b.path("."));
    gh_compare_run.has_side_effects = true;
    b.step("gh-compare", "Diff fixture renders against Chromium screenshots of GitHub's HTML (dev-only)").dependOn(&gh_compare_run.step);

    // zig build bench: always ReleaseFast, regardless of -Doptimize, so numbers are comparable.
    // The cold-start bench runs a ReleaseFast mdr offscreen; -Dbench-window adds real windows.
    const fast = createModules(b, target, .ReleaseFast, null, shaders, gemoji);
    const exe_fast = b.addExecutable(.{ .name = "mdr", .root_module = fast.main });
    const bench_window = b.option(bool, "bench-window", "bench: also time cold start with real windows (they flash)") orelse false;
    const bench_live_only = b.option(bool, "bench-live-only", "bench: only the live open/edit rows (debugging)") orelse false;
    // zig build corpus [-- --network --png --fuzz N]: every tests/corpus README through the
    // production draw path, band by band (M5's exit; DESIGN §16, ADR-072). Dev-only.
    const corpus_tool = addTool(b, "corpus", "tools/corpus.zig", .ReleaseFast, &.{
        .{ .name = "core", .module = fast.core },
        .{ .name = "limits", .module = fast.limits },
        .{ .name = "md", .module = fast.md },
        .{ .name = "text", .module = fast.text },
        .{ .name = "fonts", .module = fast.fonts },
        .{ .name = "layout", .module = fast.layout },
        .{ .name = "render", .module = fast.render },
        .{ .name = "platform", .module = fast.platform },
        .{ .name = "app", .module = fast.app },
        .{ .name = "image", .module = fast.image },
    });
    const corpus_run = b.addRunArtifact(corpus_tool);
    corpus_run.addArg("tests/corpus");
    corpus_run.addPassthruArgs();
    corpus_run.setCwd(b.path("."));
    corpus_run.has_side_effects = true;
    b.step("corpus", "Render every tests/corpus README band by band and check nothing is left out").dependOn(&corpus_run.step);

    const bench_tool = addTool(b, "bench", "tools/bench.zig", .ReleaseFast, &.{
        .{ .name = "core", .module = fast.core },
        .{ .name = "limits", .module = fast.limits },
        .{ .name = "md", .module = fast.md },
        .{ .name = "text", .module = fast.text },
        .{ .name = "fonts", .module = fast.fonts },
        .{ .name = "layout", .module = fast.layout },
        .{ .name = "render", .module = fast.render },
        .{ .name = "platform", .module = fast.platform },
        .{ .name = "app", .module = fast.app },
        .{ .name = "diagram", .module = fast.diagram },
    });
    const bench_run = b.addRunArtifact(bench_tool);
    bench_run.addArtifactArg(exe_fast);
    // The AGENTS.md budgets are set for a 50 KB README (tests/bench/README.md says where it's from).
    // -Dbench-doc times another document (e.g. a CJK one) against the same rows.
    const bench_doc = b.option([]const u8, "bench-doc", "bench: the document to time (default: the 50 KB README)") orelse "tests/bench/nixpkgs-readme.md";
    bench_run.addArg(bench_doc);
    if (bench_window) bench_run.addArg("--window");
    if (bench_live_only) bench_run.addArg("--live-only");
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

    // zig build ir-dump -- <file.md> [--html]: dev-only IR text dump / debug HTML of the bridge.
    const ir_dump_tool = addTool(b, "ir-dump", "tools/ir_dump.zig", .ReleaseSafe, &.{
        .{ .name = "core", .module = safe.core },
        .{ .name = "limits", .module = safe.limits },
        .{ .name = "md", .module = safe.md },
    });
    const ir_dump_run = b.addRunArtifact(ir_dump_tool);
    ir_dump_run.addPassthruArgs();
    ir_dump_run.setCwd(b.path("."));
    ir_dump_run.has_side_effects = true;
    b.step("ir-dump", "Parse + bridge a document and print its IR dump or debug HTML (dev-only)").dependOn(&ir_dump_run.step);

    // zig build math-dump -- <file.tex>…: dev-only box-tree dump of the math engine.
    const math_dump_tool = addTool(b, "math-dump", "tools/math_dump.zig", .ReleaseSafe, &.{
        .{ .name = "limits", .module = safe.limits },
        .{ .name = "fonts", .module = safe.fonts },
        .{ .name = "text", .module = safe.text },
        .{ .name = "math", .module = safe.math },
    });
    const math_dump_run = b.addRunArtifact(math_dump_tool);
    math_dump_run.addPassthruArgs();
    math_dump_run.setCwd(b.path("."));
    math_dump_run.has_side_effects = true;
    b.step("math-dump", "Lay out TeX and print its box tree (dev-only)").dependOn(&math_dump_run.step);

    // zig build layout-dump -- <file.md> [--width 900] [--scale 1]: dev-only, our boxes in the
    // format of tools/chrome-boxes.sh, to diff against Chromium's.
    const layout_dump_tool = addTool(b, "layout-dump", "tools/layout_dump.zig", .ReleaseSafe, &.{
        .{ .name = "limits", .module = safe.limits },
        .{ .name = "core", .module = safe.core },
        .{ .name = "layout", .module = safe.layout },
        .{ .name = "app", .module = safe.app },
        .{ .name = "highlight", .module = safe.highlight },
    });
    const layout_dump_run = b.addRunArtifact(layout_dump_tool);
    layout_dump_run.addPassthruArgs();
    layout_dump_run.setCwd(b.path("."));
    layout_dump_run.has_side_effects = true;
    b.step("layout-dump", "Lay out a document and print its boxes like tools/chrome-boxes.sh (dev-only)").dependOn(&layout_dump_run.step);

    // zig build size: ReleaseSmall + strip, print the size against the 3 MB budget.
    const small = createModules(b, target, .ReleaseSmall, true, shaders, gemoji);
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
    gemoji: std.Build.LazyPath,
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
    const cmark = vendoredCmark(b, target, optimize, strip);
    const c_cmark = translateCmark(b, target, optimize, cmark);
    const stb = vendoredStb(b, target, optimize, strip);
    const c_stb = translateStb(b, target, optimize, stb);
    const lunasvg = vendoredLunasvg(b, target, optimize, strip);
    const c_lunasvg = translateLunasvg(b, target, optimize, lunasvg);
    const tree_sitter = vendoredTreeSitter(b, target, optimize, strip);
    const c_ts = translateTreeSitter(b, target, optimize, tree_sitter);
    const md = b.createModule(.{
        .root_source_file = b.path("src/md/md.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true,
        .imports = &.{
            .{ .name = "limits", .module = limits },
            .{ .name = "core", .module = core },
            .{ .name = "c_cmark", .module = c_cmark },
        },
    });
    // The shortcode table, generated from the pinned gemoji JSON (`src/md/emoji.zig`).
    md.addAnonymousImport("gemoji_table", .{ .root_source_file = gemoji });
    // cmark-gfm's spec files, `@embedFile`d only by the spec structure tests (src/md/spec_test.zig).
    for ([_][]const u8{ "spec.txt", "extensions.txt", "regression.txt" }) |name| {
        md.addAnonymousImport(b.fmt("cmark-{s}", .{name}), .{ .root_source_file = cmark.dep.path(b.fmt("test/{s}", .{name})) });
    }
    md.addAnonymousImport("nixpkgs-readme.md", .{ .root_source_file = b.path("tests/bench/nixpkgs-readme.md") });
    // Test-only: every fixture, for incremental reparse's differential test (src/md/incremental_test.zig).
    for (md_fixtures) |name| {
        md.addAnonymousImport(b.fmt("fixture:{s}", .{name}), .{ .root_source_file = b.path(b.fmt("tests/fixtures/{s}", .{name})) });
    }
    const highlight = b.createModule(.{
        .root_source_file = b.path("src/highlight/highlight.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true, // std.DynLib: dlopen/dlsym for the grammar shared objects.
        .imports = &.{
            .{ .name = "limits", .module = limits },
            .{ .name = "core", .module = core },
            .{ .name = "md", .module = md },
            .{ .name = "c_ts", .module = c_ts },
        },
    });
    const image = b.createModule(.{
        .root_source_file = b.path("src/image/image.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true,
        // The vendored lunasvg is C++; its static lib carries `link_libcpp`, and the test binary
        // that imports `image` must link the C++ runtime too.
        .link_libcpp = true,
        .imports = &.{
            .{ .name = "limits", .module = limits },
            .{ .name = "core", .module = core },
            .{ .name = "c_stb", .module = c_stb },
            .{ .name = "c_lunasvg", .module = c_lunasvg },
        },
    });
    // Test-only: the SVG badge corpus (tests/fixtures/svg/README.md), `@embedFile`d by
    // `src/image/svg.zig`'s decode tests.
    for ([_][]const u8{
        "build-passing-brightgreen.svg",
        "chat-on-discord-7289da.svg",
        "for-the-badge.svg",
        "license-MIT-yellow.svg",
        "logo-github.svg",
        "npm-v1.2.3-blue.svg",
        "stars.svg",
        "tests-42pct-green.svg",
        "unicode.svg",
    }) |name| {
        image.addAnonymousImport(b.fmt("svg:{s}", .{name}), .{ .root_source_file = b.path(b.fmt("tests/fixtures/svg/{s}", .{name})) });
    }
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
    const diagram = b.createModule(.{
        .root_source_file = b.path("src/diagram/diagram.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{.{ .name = "limits", .module = limits }},
    });
    const style = b.createModule(.{
        .root_source_file = b.path("src/style/style.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });
    const math = b.createModule(.{
        .root_source_file = b.path("src/math/math.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "limits", .module = limits },
            .{ .name = "fonts", .module = fonts },
            .{ .name = "text", .module = text },
        },
    });
    // Test-only: the box-tree snapshots (`tests/math/<case>.tex` and `.box.txt`).
    for (math_cases) |name| {
        math.addAnonymousImport(b.fmt("case:{s}.tex", .{name}), .{ .root_source_file = b.path(b.fmt("tests/math/{s}.tex", .{name})) });
        math.addAnonymousImport(b.fmt("case:{s}.box.txt", .{name}), .{ .root_source_file = b.path(b.fmt("tests/math/{s}.box.txt", .{name})) });
    }
    // The pinned github-markdown-css, `@embedFile`d only by tests (src/style/pinned_css.zig), which
    // check the token and metric tables against it. Nothing in `mdr` references it.
    style.addAnonymousImport("github-markdown.css", .{
        .root_source_file = b.dependency("github_markdown_css", .{}).path("github-markdown.css"),
    });
    const layout = b.createModule(.{
        .root_source_file = b.path("src/layout/layout.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "limits", .module = limits },
            .{ .name = "core", .module = core },
            .{ .name = "md", .module = md },
            .{ .name = "fonts", .module = fonts },
            .{ .name = "text", .module = text },
            .{ .name = "style", .module = style },
            .{ .name = "math", .module = math },
            .{ .name = "diagram", .module = diagram },
        },
    });
    // Test-only: each fixture, Chromium's boxes for it at 1×, 1.25× and 2× and what Chromium copies
    // of it all, imported as "<name>.md", "<name>@<scale>x.boxes" and "<name>.yank.txt"
    // (src/layout/layout_test.zig; `tools/chrome-boxes.sh`, `tools/chrome-yank.sh`).
    layout.addAnonymousImport("m5-html.md", .{ .root_source_file = b.path("tests/fixtures/m5-html.md") });
    layout.addAnonymousImport("frontmatter.md", .{ .root_source_file = b.path("tests/fixtures/frontmatter.md") });
    for ([_][]const u8{ "1", "1.25", "2" }) |scale| {
        const boxes_name = b.fmt("m5-html@{s}x.boxes", .{scale});
        layout.addAnonymousImport(boxes_name, .{ .root_source_file = b.path(b.fmt("tests/reference/{s}", .{boxes_name})) });
    }
    for ([_][]const u8{ "m2-blocks", "m2-inline", "m2-lists", "m2-code", "m2-alerts", "m2-footnotes", "m2-tables", "m1-mixed-scripts", "m2-fallback", "m2-decorations" }) |name| {
        const md_name = b.fmt("{s}.md", .{name});
        layout.addAnonymousImport(md_name, .{ .root_source_file = b.path(b.fmt("tests/fixtures/{s}", .{md_name})) });
        const yank_name = b.fmt("{s}.yank.txt", .{name});
        layout.addAnonymousImport(yank_name, .{ .root_source_file = b.path(b.fmt("tests/reference/{s}", .{yank_name})) });
        for ([_][]const u8{ "1", "1.25", "2" }) |scale| {
            const boxes_name = b.fmt("{s}@{s}x.boxes", .{ name, scale });
            layout.addAnonymousImport(boxes_name, .{ .root_source_file = b.path(b.fmt("tests/reference/{s}", .{boxes_name})) });
        }
    }
    const vim = b.createModule(.{
        .root_source_file = b.path("src/vim/vim.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{ .{ .name = "style", .module = style }, .{ .name = "limits", .module = limits } },
    });
    vim.addAnonymousImport("nix-config.toml", .{ .root_source_file = b.path("tests/fixtures/nix-config.toml") });
    const render = b.createModule(.{
        .root_source_file = b.path("src/render/render.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "limits", .module = limits },
            .{ .name = "text", .module = text },
            .{ .name = "layout", .module = layout },
            .{ .name = "style", .module = style },
            .{ .name = "vim", .module = vim },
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
            .{ .name = "image", .module = image },
        },
    });
    // SPIR-V embedded with `@embedFile("<name>")`: each anonymous import's root is a generated .spv.
    for (shaders.names, shaders.spirv) |name, spirv| platform.addAnonymousImport(name, .{ .root_source_file = spirv });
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
            .{ .name = "md", .module = md },
            .{ .name = "highlight", .module = highlight },
            .{ .name = "text", .module = text },
            .{ .name = "layout", .module = layout },
            .{ .name = "vim", .module = vim },
            .{ .name = "image", .module = image },
        },
    });
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", mdr_version);
    const main = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true,
        .imports = &.{
            .{ .name = "app", .module = app },
            .{ .name = "limits", .module = limits },
            .{ .name = "build_options", .module = build_options.createModule() },
        },
    });
    var mods: Modules = .{
        .limits = limits,
        .core = core,
        .c_sdl = c_sdl,
        .c_fc = c_fc,
        .c_hb = c_hb,
        .c_ub = c_ub,
        .c_ft = c_ft,
        .c_cmark = c_cmark,
        .c_stb = c_stb,
        .c_lunasvg = c_lunasvg,
        .c_ts = c_ts,
        .highlight = highlight,
        .image = image,
        .md = md,
        .platform = platform,
        .fonts = fonts,
        .text = text,
        .math = math,
        .diagram = diagram,
        .style = style,
        .vim = vim,
        .render = render,
        .layout = layout,
        .app = app,
        .main = main,
    };
    // The size budget counts the stripped binary; unwind tables are dead weight there (no C++
    // exceptions cross our frames and ReleaseSmall paths never unwind). Debug/ReleaseSafe keep them
    // for panic traces. Saves ~123 KiB of .eh_frame/.gcc_except_table (ADR-086).
    if (optimize == .small) {
        inline for (@typeInfo(Modules).@"struct".field_names) |name| {
            @field(mods, name).unwind_tables = .none;
        }
    }
    return mods;
}

/// GLSL 450 → SPIR-V (DESIGN §7), compiled once: the bytecode doesn't depend on the target.
/// `glslangValidator` comes from the dev shell (flake.nix), found on PATH when the step runs.
/// gemoji's db/emoji.json → a packed, sorted shortcode table module (DESIGN §4.3). Runs the
/// host tool `tools/gen_gemoji.zig` once; every module set imports the same output.
fn generateGemoji(b: *std.Build) std.Build.LazyPath {
    const gen = b.addExecutable(.{
        .name = "gen_gemoji",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/gen_gemoji.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const run = b.addRunArtifact(gen);
    run.addFileArg2(b.dependency("gemoji", .{}).path("db/emoji.json"), .{});
    run.addArg("4.1.0"); // keep in step with build.zig.zon's gemoji URL
    return run.addOutputFileArg2("gemoji_table.zig", .{});
}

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

/// Vendored cmark-gfm (pinned tarball in build.zig.zon), compiled with zig cc as one static
/// library: core + all five core extensions. We attach only table, strikethrough, autolink and
/// tasklist (DESIGN §4.2); tagfilter compiles but is never attached, and the renderers (html,
/// latex, man, commonmark, plaintext, xml) compile but the linker drops them: nothing references
/// `cmark_render_*`. CMake normally generates three headers; `vendoredCmark` writes them for this
/// pinned version and a static build. The source list mirrors src/CMakeLists.txt LIBRARY_SOURCES
/// (minus main.c, the CLI) and extensions/CMakeLists.txt LIBRARY_SOURCES.
const VendoredCmark = struct {
    lib: *std.Build.Step.Compile,
    /// The WriteFiles directory holding the generated headers (also an include path for translate-c).
    generated_dir: std.Build.LazyPath,
    dep: *std.Build.Dependency,
};

/// Must match the tag pinned in build.zig.zon (the tarball has no build.zig.zon of its own).
const cmark_version = .{ .major = 0, .minor = 29, .patch = 0, .gfm = 14 };

fn vendoredCmark(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    strip: ?bool,
) VendoredCmark {
    const dep = b.dependency("cmark_gfm", .{});
    const gen = b.addWriteFiles();
    // config.h.in with the three feature tests true (zig cc on Linux has all of them).
    _ = gen.add("config.h",
        \\#ifndef CMARK_CONFIG_H
        \\#define CMARK_CONFIG_H
        \\#define HAVE_STDBOOL_H 1
        \\#include <stdbool.h>
        \\#define HAVE___BUILTIN_EXPECT 1
        \\#define HAVE___ATTRIBUTE__ 1
        \\#define CMARK_ATTRIBUTE(list) __attribute__ (list)
        \\#ifndef CMARK_INLINE
        \\#define CMARK_INLINE inline
        \\#endif
        \\#endif
    );
    _ = gen.add("cmark-gfm_version.h", b.fmt(
        \\#ifndef CMARK_GFM_VERSION_H
        \\#define CMARK_GFM_VERSION_H
        \\#define CMARK_GFM_VERSION (({d} << 24) | ({d} << 16) | ({d} << 8) | {d})
        \\#define CMARK_GFM_VERSION_STRING "{d}.{d}.{d}.gfm.{d}"
        \\#endif
        \\
    , .{
        cmark_version.major, cmark_version.minor, cmark_version.patch, cmark_version.gfm,
        cmark_version.major, cmark_version.minor, cmark_version.patch, cmark_version.gfm,
    }));
    // generate_export_header output, reduced to the one macro the headers use.
    _ = gen.add("cmark-gfm_export.h",
        \\#ifndef CMARK_GFM_EXPORT_H
        \\#define CMARK_GFM_EXPORT_H
        \\#ifdef CMARK_GFM_STATIC_DEFINE
        \\#define CMARK_GFM_EXPORT
        \\#else
        \\#define CMARK_GFM_EXPORT __attribute__((visibility("default")))
        \\#endif
        \\#endif
    );
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true,
    });
    mod.addIncludePath(dep.path("src"));
    mod.addIncludePath(dep.path("extensions"));
    mod.addIncludePath(gen.getDirectory());
    mod.addCSourceFiles(.{
        .root = dep.path(""),
        .files = &.{
            "src/cmark.c",                  "src/node.c",             "src/iterator.c",
            "src/blocks.c",                 "src/inlines.c",          "src/scanners.c",
            "src/utf8.c",                   "src/buffer.c",           "src/references.c",
            "src/footnotes.c",              "src/map.c",              "src/render.c",
            "src/man.c",                    "src/xml.c",              "src/html.c",
            "src/commonmark.c",             "src/plaintext.c",        "src/latex.c",
            "src/houdini_href_e.c",         "src/houdini_html_e.c",   "src/houdini_html_u.c",
            "src/cmark_ctype.c",            "src/arena.c",            "src/linked_list.c",
            "src/syntax_extension.c",       "src/registry.c",         "src/plugin.c",
            "extensions/core-extensions.c", "extensions/table.c",     "extensions/strikethrough.c",
            "extensions/autolink.c",        "extensions/tagfilter.c", "extensions/ext_scanners.c",
            "extensions/tasklist.c",
        },
        .flags = &.{ "-std=c99", "-DCMARK_GFM_STATIC_DEFINE", "-DCMARK_GFM_EXTENSIONS_STATIC_DEFINE" },
    });
    return .{
        .lib = b.addLibrary(.{ .name = "cmark-gfm", .root_module = mod, .linkage = .static }),
        .generated_dir = gen.getDirectory(),
        .dep = dep,
    };
}

/// Like `translateC`, but for the vendored library: include paths into the tarball and the
/// generated headers, the static-define macro, and our own static lib instead of a system one.
fn translateCmark(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    cmark: VendoredCmark,
) *std.Build.Module {
    const translator: Translator = .init(b.dependency("translate_c", .{}), .{
        .c_source_file = b.path("src/c/cmark.h"),
        .target = target,
        .optimize = optimize,
    });
    translator.addIncludePath(cmark.dep.path("src"));
    translator.addIncludePath(cmark.dep.path("extensions"));
    translator.addIncludePath(cmark.generated_dir);
    translator.defineCMacro("CMARK_GFM_STATIC_DEFINE", null);
    translator.linkLibrary(cmark.lib);
    return translator.mod;
}

/// Vendored stb_image: a source-only tarball pinned in build.zig.zon. Its implementation is one
/// translation unit in `src/c/`; the header there is the translate-c interface (ADR-015).
const VendoredStb = struct {
    lib: *std.Build.Step.Compile,
    dep: *std.Build.Dependency,
};

fn vendoredStb(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    strip: ?bool,
) VendoredStb {
    const dep = b.dependency("stb", .{});
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true,
    });
    mod.addIncludePath(dep.path(""));
    mod.addCSourceFiles(.{
        .root = b.path("src/c"),
        .files = &.{"stb_image_impl.c"},
        .flags = &.{"-std=c99"},
    });
    return .{
        .lib = b.addLibrary(.{ .name = "stb_image", .root_module = mod, .linkage = .static }),
        .dep = dep,
    };
}

/// Like `translateC`, but for the vendored decoder: the include path into the tarball and our own
/// static library instead of a system one.
fn translateStb(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    stb: VendoredStb,
) *std.Build.Module {
    const translator: Translator = .init(b.dependency("translate_c", .{}), .{
        .c_source_file = b.path("src/c/stb_image.h"),
        .target = target,
        .optimize = optimize,
    });
    translator.addIncludePath(stb.dep.path(""));
    translator.linkLibrary(stb.lib);
    return translator.mod;
}

/// Vendored lunasvg 3.5.0 (ADR-013): a tarball pinned in build.zig.zon, built with Zig's libc++.
/// Its bundled plutovg is C; our one C++ file is the C ABI shim. `LUNASVG_DISABLE_LOAD_SYSTEM_FONTS`
/// keeps font resolution to the face `image/svg.zig` registers (the pinned DejaVu Sans).
const VendoredLunasvg = struct {
    lib: *std.Build.Step.Compile,
    dep: *std.Build.Dependency,
};

fn vendoredLunasvg(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    strip: ?bool,
) VendoredLunasvg {
    const dep = b.dependency("lunasvg", .{});
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true,
        .link_libcpp = true,
    });
    mod.addIncludePath(dep.path("include"));
    mod.addIncludePath(dep.path("plutovg/include"));
    mod.addIncludePath(b.path("src/c"));
    mod.addCSourceFiles(.{
        .root = dep.path("source"),
        .files = &.{
            "lunasvg.cpp",
            "graphics.cpp",
            "svgelement.cpp",
            "svggeometryelement.cpp",
            "svglayoutstate.cpp",
            "svgpaintelement.cpp",
            "svgparser.cpp",
            "svgproperty.cpp",
            "svgrenderstate.cpp",
            "svgtextelement.cpp",
        },
        .flags = &.{
            "-std=c++17",
            "-fno-exceptions",
            "-fno-rtti",
            "-DLUNASVG_BUILD_STATIC",
            "-DLUNASVG_DISABLE_LOAD_SYSTEM_FONTS",
        },
    });
    mod.addCSourceFiles(.{
        .root = dep.path("plutovg/source"),
        .files = &.{
            "plutovg-blend.c",
            "plutovg-canvas.c",
            "plutovg-font.c",
            "plutovg-matrix.c",
            "plutovg-paint.c",
            "plutovg-path.c",
            "plutovg-rasterize.c",
            "plutovg-surface.c",
            "plutovg-ft-math.c",
            "plutovg-ft-raster.c",
            "plutovg-ft-stroker.c",
        },
        .flags = &.{
            "-std=c11",
            "-DPLUTOVG_BUILD_STATIC",
            "-DHAVE_THREADS_H",
            "-D_GNU_SOURCE",
            // A nested base64 raster in an SVG is decoded by plutovg's stb copy. Its default
            // per-side cap is 2^24 (a 1 TB allocation for a crafted header); 4096 px is far past
            // any icon or embedded logo and bounds the raster to 64 MiB. Kept in step with
            // `limits.image_svg_embedded_dimension_max`.
            "-DSTBI_MAX_DIMENSIONS=4096",
        },
    });
    mod.addCSourceFiles(.{
        .root = b.path("src/c"),
        .files = &.{"lunasvg_shim.cpp"},
        .flags = &.{ "-std=c++17", "-fno-exceptions", "-fno-rtti", "-DLUNASVG_BUILD_STATIC" },
    });
    mod.linkSystemLibrary("m", .{});
    return .{
        .lib = b.addLibrary(.{ .name = "lunasvg", .root_module = mod, .linkage = .static }),
        .dep = dep,
    };
}

/// Like `translateC`, but for the vendored SVG renderer: our C shim is the interface, and the
/// static library (lunasvg + plutovg + the shim) is what it links.
fn translateLunasvg(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    lunasvg: VendoredLunasvg,
) *std.Build.Module {
    const translator: Translator = .init(b.dependency("translate_c", .{}), .{
        .c_source_file = b.path("src/c/lunasvg_shim.h"),
        .target = target,
        .optimize = optimize,
    });
    translator.addIncludePath(b.path("src/c"));
    translator.linkLibrary(lunasvg.lib);
    return translator.mod;
}

/// Vendored tree-sitter 0.26.8 (DESIGN §11, ADR-073): the runtime as one translation unit,
/// `src/lib.c`. `TREE_SITTER_LANGUAGE_VERSION` is 15 and the minimum accepted grammar ABI is 13,
/// which covers the dev shell's grammars (checked by `src/highlight/grammar.zig`). The runtime is
/// static: a grammar `.so` is loaded with `dlopen` and resolves against these symbols.
///
/// The sources live in `vendor/tree-sitter/` rather than a `build.zig.zon` tarball: the release
/// tarball ships a `build.zig` for a different Zig API, and Zig's package manager would run it.
/// `vendor/tree-sitter/README.md` records the version and the update procedure.
const VendoredTreeSitter = struct {
    lib: *std.Build.Step.Compile,
};

fn vendoredTreeSitter(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    strip: ?bool,
) VendoredTreeSitter {
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true, // calloc/realloc/free defaults, dl* is only used by us.
    });
    mod.addIncludePath(b.path("vendor/tree-sitter/include"));
    mod.addIncludePath(b.path("vendor/tree-sitter/src"));
    mod.addCSourceFiles(.{
        .root = b.path("vendor/tree-sitter"),
        .files = &.{"src/lib.c"},
        // Mirrors the upstream Makefile's flags (minus the warning set: vendored C is not ours
        // to clean). `-fPIC` is what grammar shared objects and PIE executables expect.
        .flags = &.{
            "-std=c11",
            "-fPIC",
            "-fvisibility=hidden",
            "-D_POSIX_C_SOURCE=200112L",
            "-D_DEFAULT_SOURCE",
            "-D_BSD_SOURCE",
            "-D_DARWIN_C_SOURCE",
        },
    });
    return .{
        .lib = b.addLibrary(.{ .name = "tree-sitter", .root_module = mod, .linkage = .static }),
    };
}

/// Like `translateC`, but for the vendored runtime: one include path into the tarball and our
/// static library instead of a system one. No grammar header is included here: grammars are
/// loaded at runtime, never linked.
fn translateTreeSitter(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    tree_sitter: VendoredTreeSitter,
) *std.Build.Module {
    const translator: Translator = .init(b.dependency("translate_c", .{}), .{
        .c_source_file = b.path("src/c/tree_sitter.h"),
        .target = target,
        .optimize = optimize,
    });
    translator.addIncludePath(b.path("vendor/tree-sitter/include"));
    translator.linkLibrary(tree_sitter.lib);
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
