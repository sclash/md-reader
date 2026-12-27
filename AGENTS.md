# AGENTS.md — `mdr`, a native GPU Markdown reader in Zig

This is the working contract for every agent that builds this project. Read it fully at the
start of each session. The *what* and *why* live in `docs/DESIGN.md`, the *order of work* in
`docs/ROADMAP.md`, and verified Zig 0.17 API facts in `docs/zig-0.17.md`.

## Mission
A Markdown **reader** (not an editor) that renders documents **like GitHub / Gist**: GFM, tables,
task lists, footnotes, alerts, syntax-highlighted code, LaTeX math, Mermaid diagrams and images.
It draws everything itself on the GPU, with no browser engine. The goal is the fastest possible
render and the smallest possible binary.

Must-haves (from `PROMPT.md`, do not drop any):
1. **Live**: every change to an open file is re-rendered automatically and continuously
   (inotify on save + Neovim plugin streaming the unsaved buffer on every keystroke).
2. **Vim everywhere**: scrolling, searching, following links, *selecting and yanking text*, all
   through vim motions and modes. The mouse is optional.
3. **Multiple documents** in one process: tabs and OS windows.
4. **Dark / light** themes, toggleable at runtime. The **default follows the system**.

## Current status
M0 done: dev shell, build graph, `src/core/`, the SDL window + SDL_GPU loop, headless
`--render-png` and golden diffs exist. M1 done: the text pipeline draws plain-text paragraphs through the
quad shader (window and headless, 1×/1.25×/2× goldens). M2 in progress: cmark-gfm → IR → passes, GitHub's
style tokens, the block layout skeleton (task 5a: Chrome's rounding, checked box by box against Chromium), inline
boxes (5b), lists (5c), code blocks, alerts and footnotes (5d: clipping by scissor segments), tables (5e), 1× hinted advances (5f) and runtime
theme switching (`:set bg=`), the spec structure tests and the side-by-side pixel review (`zig build gh-compare`) are done; M2 is closed (review, ADR-037).
M3 in progress: workers + coalescing scheduler, inotify watcher, layout memo + scroll anchoring, and the single-instance
IPC server with `--daemon`, the Neovim plugin with buffer streaming and cursor sync, and per-version tracing with the
live benchmarks (ADR-038–043), incremental reparse and the enforced edit-to-photon row (ADR-044–045), the per-frame raster deadline (ADR-046) and
raster jobs on the workers with prefetch (ADR-047–048) are done; M3 is closed (review, ADR-049).
M4 done (review-free per the user's checklist task; ADR-050–065): the vim machine, normal mode, search, hint and h-scroll modes, caret and visual mode with `y`/`Y`
(ADR-050–056), the status line (task 5a, ADR-057), the document table with buffers (task 5b, ADR-058), tabs with
the tab bar (task 5c, ADR-059), layout lanes (task 5d-1, ADR-060), OS windows (task 5d-2a, ADR-061), OPEN routing with
the daemon's last window (task 5d-2b, ADR-062), links 6a/6b (ADR-063–064) and task 7 (ADR-065). M4 is closed
(2026-12-09): the manual exit checklist was verified live (3 tabs, 2 windows, links both ways, a 259 B paragraph
yank pasted through `wl-paste`, search wrap-around, and the theme cycle dark→dark→light→dark). M5 is in progress:
task 1 is done: 1a (`src/image/decode.zig` over the pinned stb_image and `src/image/cache.zig`,
23 tests), 1b (ADR-066: `src/layout/images.zig` size table, atomic reserved boxes, measured label
placeholders, broken border, image hint targets, the `m5-images` fixture and 6 goldens) and 1c
(ADR-067: `Kind.image` in the quad shader, `src/platform/image_textures.zig` with a shared texture
LRU and three-frame deferred release, `src/image/source.zig` + `src/image/jobs.zig` for local files
and base64 `data:` URLs, per-generation image plans, headless synchronous decode). Task 2 (the SVG
spike) is done (ADR-013: vendored lunasvg 3.5.0, built with `zig c++`, over plutosvg 0.0.8, which has
no `<text>`; the 9-badge corpus is `tests/fixtures/svg/`; SVG decode integration is the follow-up).
Task 3 (remote fetch) is done (ADR-068: one shared `std.http.Client` with the system CA bundle and a
`std.Io.Select` request+timer watchdog for the 10 s budget, a dedicated 4-thread fetch pool so a
hung fetch never holds a parse worker, the body capped while copying, a
512 MiB / 16 384-file disk cache at `$XDG_CACHE_HOME/mdr/img/<xxh3(url)>` pruned by mtime, and
`:set remoteimages=on|off`; a headless render of a remote PNG was pixel-checked and the second,
offline render came from the cache). Task 4 (HTML) is done (ADR-069: `src/md/html.zig`'s tolerant
tokenizer and GitHub allowlist, raw HTML walked into the IR as details/summary, p/div align, HTML
tables, inline styles and theme-aware `picture/source`, `Doc.details` with `za`'s per-document
toggle, one Chromium-matched `kbd`/`sup`/`sub` span style, the `m5-html` fixture with 6 goldens,
and a fixed incremental-reparse regression for HTML elsewhere). Task 5 is done (ADR-070:
`#gh-dark-mode-only` / `#gh-light-mode-only`, the image-shader UV fix, and local-image watches).
The SVG integration follow-up is done (ADR-071: the lunasvg tarball + C shim, the bounded
pre-scan, `MDR_SVG_FONT` registration, the 9-badge corpus and `m5-svg` goldens). M5 is closed
(2026-12-10, ADR-072): the pinned 33-README corpus (`tests/corpus/`) renders offline and online
through the production path with 0 failures, 1 650 corpus mutations are clean, 90/90 goldens and
503/503 tests pass, and the M3 budgets hold with images (cold start 60.3 ms, open 3.6 ms,
edit-to-photon p50 3.44 / p99 4.00 ms); ReleaseSmall 2 470 768 B (82 % of 3 MB). M6 is
closed (2026-12-11): task 1 is done (ADR-073: tree-sitter 0.26.8 vendored in `vendor/tree-sitter/` as one
translation unit, the thread-local `BoundedArena` behind `ts_set_allocator` with the cmark
`JmpScope` fault model, grammar discovery over `MDR_GRAMMAR_PATH`/XDG/injected roots in the nix
`<lang>/parser` and flat `.so` layouts, fence aliases, the ABI 13–15 check, and a cached 64-entry
table; ReleaseSmall 2 601 184 B, 86 % of 3 MB) and task 2 is done (ADR-074: `ir.SyntaxClass` +
`Doc.highlights`, the `highlights.scm` → capture → prettylights pass with `#eq?`/`#any-of?` and
`#set! priority`, diff line backgrounds, layout's per-token spans and clipped background rects, the
`m6-code` fixture with 13 languages plus a no-grammar fallback and 6 goldens; ReleaseSmall
2 649 168 B, 88 % of 3 MB). Task 3 is done (ADR-075: each parse worker owns a `Highlighter` built
from the process grammar search; `Generation.parse` takes the calling thread's highlighter; a shared
bounded `cache.Cache` keys (canonical language, Wyhash of the block) → block-relative spans in a
fixed 256-entry / 32 768-span pool, exact-LRU and compacted in place, so unchanged blocks and
incremental reparse's spliced blocks skip tree-sitter; tests, 96/96 goldens, bench and size green,
ReleaseSmall 2 648 384 B, 88 % of 3 MB). The gate review is done (ADR-076: fence-name validation
before `dlopen`, a compiled `#match?`/`#lua-match?` subset with a step budget, per-language key
classes, corrected diff headers and the TypeScript overlay; 574/574 tests, 96/96 goldens,
ReleaseSmall 2 659 344 B). M7 task 7a (math) is done (ADR-077: the `mdr_math` cmark inline
extension, `src/math/`'s bounded parser and Appendix-G layout over the OpenType MATH table, atomic
math spans drawn as marker texts and rule rects, error fallback to the caution-coloured source with
a status-line message when the caret is in it, 8 `tests/math/*.box.txt` snapshots and parser/layout
fuzzing; `zig build golden` 102/102, ReleaseSmall 2 687 056 B, and the inline-math edit row at p50
3.45 / p99 6.45 ms, all within budget).
M7 task 7b (environments and extras) is done (ADR-078: `matrix`/`pmatrix`/`bmatrix`/`Bmatrix`/`vmatrix`/
`Vmatrix`, `cases`, `aligned`/`align*`, `gathered`, `array` with bars, `\overbrace`/`\underbrace`, `\stackrel`,
`\boxed`, `\color`/`\textcolor`, and `\newcommand`/`\def` with a shared expanded-text pool; 6 new box snapshots,
102/102 goldens, ReleaseSmall 2 699 376 B, inline-math edit p50 3.41 / p99 3.86 ms). M7 is closed (2026-12-14);
its exit review has a real MathJax reference (2026-12-13, ADR-079/080): `tools/math_spans.zig` feeds our
parser's 43 exact spans to a pinned MathJax 4.1.3 page (`gh-reference.sh --mathjax`), so `gh-compare math`
measures glyphs against glyphs (light@1× 4.49 % diff / 1.721 % strong; the remaining diff is metrics/positions). The review
fixed the rule thickness/sub-pixel bugs (ADR-079); the ~20 % small variables (math now matches the text face's
x-height like MathJax's `matchFontHeight`, ≈1.24×); accents and overbraces placed by ink; display operator
variants (∫ 2×, ∑ 1.4×); limits placed by advance, not italic correction; the 1.4 em matrix baseline pitch and
1.2 em cases pitch; table columns with a 1 em gap and no outer padding, and `aligned`'s `&` on a 5 mu
alignment gap; the radical overbar above the height, not
the depth, starting at the surd's ink so the root is one connected shape, with a 0.17 em visual bearing for the
newcm OpenType face's short glyphs and the index raised into the crook; stacked brace labels; display
padding; phantom script extents that made `\boxed` too tall; TeX's 4/5 mu binary/relation spacing (literal atoms
are classed now); and op limits placed by the font's italic correction with the sub tuck capped at 1/3 em
(ADR-080). The math face is New Computer Modern Math (ADR-081), with Latin Modern as fallback; the remaining
difference is MathJax's own error rendering and its SVG font's slightly different optical metrics. The user's visual pass
on the composite passed on 2026-12-14, closing M7. M8 8a is done (2026-12-14, ADR-082): the bounded Mermaid
flowchart parser, dagre steps 1–7 (50 px spacing, label-rank dummy, `curveBasis`), the parser→scene→rotated-SDF-quad
path in `src/diagram/`, Mermaid's classic light/dark `theme.Diagram`, the `m8-flowchart` fixture and six goldens,
`tests/mermaid/{flowchart,shapes}.mmd` with `tools/mermaid-ref.sh`, and a 50-node parse+layout bench row (101.3 µs against the
5 ms budget). 108/108 goldens, tests green, ReleaseSmall 2 856 832 B (95 % of 3 MB).
M8 8b is done (2026-12-14, ADR-083): the bounded sequence parser and Mermaid 12's classic layout
(participants/actors, all ten arrow kinds, activations, notes, `loop`/`alt`/`opt`/`par`, autonumber),
the pie parser/layout (fixed 450 px chart, right legend, `showData`), a sector SDF kind (with
`Rect.arc_start`/`arc_sweep` and `fill_alpha`), Mermaid's sequence and pie palettes as 34 theme tokens,
the `m8-sequence`/`m8-pie` fixtures, 12 goldens (120/120) and 11 tests with parser mutation fuzzing. ReleaseSmall
2 898 656 B (96 % of 3 MB); bench within every budget.
M8 8c is done (2026-12-14, ADR-084): bounded class, state-v2 and ER parsers over one shared primitive scene and the
existing dagre port; Mermaid 12's class boxes, markers and multiplicities, state pseudo-states/notes, and ER columns and
cardinalities; three theme tokens; `m8-class`/`m8-state`/`m8-er` fixtures and 18 goldens (138/138); wide diagrams keep 1× text in an h-scroll clip (ADR-085). Heights match the
references (class 718/360/542, state 412, ER 602.75); bench rows 163/156/179 µs (5 ms each); ReleaseSmall
2 956 256 B (98 % of 3 MB). Known differences: Noto metrics, compact state notes, one disconnected-component rank order.
M8 8d is done (2026-12-14, ADR-086): bounded gantt parser and Mermaid 12 time-axis scene (`src/diagram/gantt.zig`, 18 theme tokens, 41.1 µs for 50 tasks), dagre's nesting-graph compound subgraph layout with cluster boundary clipping and title widening, and wider `classDef`/`style` coverage (rgb/rgba, opacity, dash, bold, clusters, default/multi-class); 2 fixtures and 12 goldens (150/150), tests/bench green, ReleaseSmall 2 913 024 B (97 % of 3 MB; ReleaseSmall omits unwind tables in `build.zig`). Known differences: Noto metrics, gantt today marker omitted, per-subgraph direction ignored, cluster-endpoint edges anchored to the first descendant, dashed non-rect shapes approximated.
M8 diagram pan/zoom (from hint mode) is done (2026-12-21, ADR-087): every rendered diagram records its viewport clip and
primitive tags; `f`/`F` enters pan mode (`src/app/pan.zig`): `hjkl` pan 40 CSS px, `+`/`=`/`-` Chrome's zoom levels
(`app/zoom.zig`) anchored at the viewport centre, `0` reset, Esc keeps the transform; one diagram per view, followed
across layouts by its top-level memo key and dropped with a note if gone. 150/150 goldens (0 updated), tests/bench
green, ReleaseSmall 2 925 584 B (97 % of 3 MB). M8 is closed (2026-12-21, ADR-082–088): its fresh-context exit
review found one blocker, a huge gantt duration panicking in `niceTickStep` (plus the `formatDateFixed` unreachable
and unbounded `checkTaskDates` scan), fixed by `diagram_gantt_span_days_max` = 36 525 days (`error.TooComplex` →
fence source) and finite/range guards; the review's other findings (gantt fuzz coverage of parse+ticks+build, the
cluster parser fuzz scratch, diagram slots counting only rendered scenes, the build.zig 123 KiB comment) are fixed
too. `zig build golden` 150/150, bench within every budget, ReleaseSmall 2 926 224 B (97 % of 3 MB).
M9 is closed (2026-12-22): the config file with keymap overrides (task 1, ADR-089), viewport-first layout for
documents ≥ 1 MiB (task 2, ADR-090), the Nix package, grammar wrapper, desktop entry and `mdr --version`
(task 3, ADR-091), and the finished DESIGN §18 known-differences list (task 4: M4 interaction/links/copy,
M5–M7 content/HTML/images/math/highlighting, M8 Mermaid, M9 viewport-first layout and hard caps, stale
M2-era notes removed; header status, §12/§13 and the corpus note aligned). Evidence: tests 99/99 steps, goldens 150/150
(0 updated), bench within every budget, ReleaseSmall 2 956 336 B (98 % of 3 MB). M0–M9 are complete
(v0.1.0); post-M9 gap closure (ADR-092) added code-block soft wrap (`:set wrap`), root-relative images,
image alt text in `y`, remote ETag/Last-Modified revalidation, nested footnote-list inline blocks and the
Mermaid fallback status note. **Feature 5 (post-M9, ADR-095) is complete (2026-12-23):** `~/.config/mdr/config.toml` replaces ADR-089's Vim-line config (path/syntax superseded; keymap semantics retained) with bounded TOML, auto-generation and `mdr --write-config [--force]`, named custom light/dark palettes (116 tokens), custom font stacks, page layout and normal-mode keymaps; loaded once at windowed startup, skipped by headless renders. Evidence: Debug build ok, tests 99/99 steps (727/727 tests), goldens 150/150 (0 updated), bench within every budget (cold start 55.0 ms, edit-to-photon p50 3.76 / p99 4.27 ms, 0 frame allocations), ReleaseSmall 3 047 312 B (2.91 MiB; the 3 MB target is soft for this feature). **Feature 4 (post-M9, ADR-096) is complete (2026-12-24):** release-ready callable `nix/package.nix`, typed Nix `settings` for the full `config.toml` schema with eval-time validation and minimal bounded-TOML rendering, `mdr.override { settings }` (wrapper `MDR_CONFIG`), `nixosModules.default` and `homeManagerModules.default` (`programs.mdr.{enable,package,settings,configFile}` with `mkOutOfStoreSymlink`), `MDR_CONFIG` path precedence (explicit paths skip auto-generation; `--write-config` targets the effective path; no `--config` flag), and flake checks for config/fixture/token/module evaluation. Evidence: Debug/ReleaseSmall builds ok, `zig build test` green, goldens 150/150 (0 updated), bench within budgets (cold start 59.9 ms, open 3.2 ms, edit-to-photon p50 3.60 / p99 4.02 ms, 0 frame allocations), `nix build .#mdr` and `nix flake check` pass; ReleaseSmall 3 047 712 B (2.91 MiB, 101 % of the 3 MB soft target, +400 B over Feature 5). Releases `v0.1.0`, `v0.1.1` and `v0.1.2` are published; `v0.1.1` fixes the Home Manager helper spelling (`mkOutOfStoreSymlink`), and `v0.1.2` adds dbus to the wrapper runtime libraries so packaged SDL detects the desktop theme. **Post-M9 request (ADR-097, v0.1.3) is complete (2026-12-24):** `:bd`/`:bd!`/`:bdelete` buffer deletion with automatic tab closure, fallback and deferred slot release; strict IPC v2 with `BDELETE`/`QUIT`; Neovim `:MdrClose` → `:bd` and `:MdrQuit` → `:qa`; and the navigable fuzzy-filtered `:ls` buffer overlay; Wayland interactive smoke passed, and `v0.1.3` is released with the synced `sclash/md-reader.nvim` mirror. **Post-M9 request (ADR-098, v0.2.0) is complete (2026-12-25):** leading YAML frontmatter renders as a bounded scanner, masked cmark parse, `.front_matter` IR container and two-column metadata card (malformed/unclosed/empty/over-limit falls back to ordinary Markdown); card text is searchable/selectable, `y` copies `key<TAB>value` rows, `Y` copies the original source, outline ignores it, cursor lines map to the card, edits after it splice and edits touching it force a full parse. Evidence: Debug/ReleaseSmall builds ok, tests 99/99 steps, goldens 156/156 (6 new), bench within every budget (cold start 58.3 ms, open 2.8 ms, edit-to-photon p50 3.04 / p99 4.27 ms, inline math p50 3.02 / p99 5.34 ms, 4K frame CPU p99 ≤ 2.15 ms, 0 frame allocations), nvim-test 13 requests as expected with no plugin changes, ReleaseSmall 3 059 888 B (2.92 MiB, 101 % as reported by `size`, 59 888 B over the 3 000 000 B budget); `v0.2.0` is released.  **Post-M9 request (ADR-099) is complete (2026-12-26):** live config reload watches `config.toml` (including symlink targets outside `/nix/store`) and applies changed theme/zoom/wrap/remote-images/layout/keymap/palette/font keys on the UI thread (invalid live edits keep the last good config; unchanged keys preserve runtime `:set` state), with a worker text-epoch barrier for font swaps and monotonic layout serials; stale-instance replacement writes a 115-byte identity record in `mdr.lock` and replaces on version, executable, config-path or byte-fingerprint changes via IPC v2 `QUIT` (SIGTERM escalation/fallback), and the Neovim plugin runs a throttled `mdr --daemon` check with a spawn-free quiet reconnect. Evidence: Debug/ReleaseSmall ok; `zig build test` 99/99 steps (231/231 tests); goldens 156/156 (0 updated); nvim-test 13 requests plus reconnect checks; bench all rows except cold start (median 108.0 ms vs 100 ms budget) within budget; ReleaseSmall 3 124 848 B (2.98 MiB, 104 % of the 3 MB soft budget); Private Wayland daemon smoke in isolated runtime/config dirs passed: live config reload (direct edit and symlink target edit changed the lock fingerprint), an invalid edit kept the last good config, and a second daemon binary replaced the stale instance (IPC QUIT, old process exited, new one stayed). Visual real-window inspection was not run; nvim-test covers plugin reconnect/no-spawn; `v0.3.0` is released. **Patch release v0.3.1 (2026-12-27):** config.toml now parses multiline string arrays (`[fonts]` stacks), so live reload no longer rejects multiline configs; `v0.3.1` is released. **Post-M9 request (ADR-100) is complete (2026-12-27):** frontmatter nested flow/block YAML is pretty-printed as multi-line text in the metadata card (2-space indentation, inline `[a, b]` scalar flow lists, `- item` block lists, matching outer quotes stripped without escape decoding); new limits `frontmatter_depth_max` 16, `frontmatter_nodes_max` 1024, `frontmatter_output_bytes_max` 256 KiB; frontmatter cells emit text runs separated by `.hard_break` runs and `inline.Style.preserve_spaces` keeps indentation in layout and `y`. Evidence: Debug/ReleaseSmall builds ok, `zig build test` green, goldens 156/156 (6 updated), bench within every budget (cold start 58.8 ms, open 2.8 ms, edit-to-photon p50 2.99 / p99 4.24 ms, inline math p50 2.96 / p99 4.98 ms, 4K frame CPU p99 ≤ 2.28 ms, 0 frame allocations), nvim-test 13 requests as expected (no Neovim integration impact), ReleaseSmall 3 135 872 B (2.99 MiB, 104 % of the 3 MB soft budget, +11 024 B over v0.3.0); `v0.4.0` is released. **Post-M9 request (ADR-101, 2026-12-27) is complete:** `markdown_only` config key (default `true`) restricts opens to `.md`/`.markdown`/`.txt` across CLI, links, `:e`/`:win`/`:tabnew` and IPC `OPEN`; `v0.5.0` is released. See the "Later" list in ROADMAP for unscheduled work.
**Start at the "Next up" line in `docs/ROADMAP.md`.** All commands below work.

## Decisions (settled; change only by adding an ADR in `docs/DESIGN.md`)
| Area | Decision |
|---|---|
| Language | Zig **0.17.1** (nixpkgs `zig_0_17`) |
| Engine | Own layout + GPU renderer. **No webview, no Electron, no JS/Rust at runtime** |
| Window/input/GPU | SDL3 + SDL_GPU (Vulkan on Linux), GLSL → SPIR-V at build time (`glslang`) |
| Text | fontconfig + HarfBuzz + FreeType + libunibreak (system libs, dynamically linked); math face New Computer Modern Math (ADR-081), Latin Modern fallback |
| Markdown parse | vendored `cmark-gfm` (GitHub's parser) → converted at once into **our flat IR** |
| Math | own Zig TeX engine using the OpenType MATH table via `hb_ot_math_*` |
| Diagrams | own Zig Mermaid parsers (flowchart, sequence, pie, class, state, ER, gantt) + Zig port of dagre layout |
| Code highlight | vendored tree-sitter runtime; grammars `.so` + `highlights.scm` **loaded at runtime** |
| Images | vendored `stb_image`; SVG via vendored lunasvg 3.5.0 built with `zig c++` (ADR-013) |
| Remote images | fetched by default (bounded pool, disk cache), `:set remoteimages=off` |
| Live update | inotify watcher + Unix socket IPC (`$XDG_RUNTIME_DIR/mdr.sock`) + Neovim Lua plugin |
| Process model | single instance; `mdr file.md` hands the file to the running instance |
| Platform | Linux / Wayland (Hyprland) first; keep platform code behind `src/platform/` |

## Repo map (target layout, created incrementally)
```
AGENTS.md  CLAUDE.md  PROMPT.md  flake.nix  build.zig  build.zig.zon
docs/        DESIGN.md (architecture + ADRs) · ROADMAP.md · zig-0.17.md · wiki/ (user-facing feature wiki)
src/main.zig       CLI, single-instance hand-off, starts App
src/limits.zig     every capacity limit, as comptime constants
src/core/          bounded arenas, rings, pools, LRU, hashing, asserts, tracing
src/c/             one tiny .h per C library, fed to translate-c (nothing else lives here)
vendor/            in-tree C sources whose release tarball ships an incompatible build.zig
                   (tree-sitter 0.26.8, ADR-073)
src/platform/      SDL3 window/input/clipboard/theme, SDL_GPU device/swapchain/offscreen (the only SDL importer),
                   Vulkan driver selection, inotify, IPC socket, fontconfig, xdg-open
src/md/            cmark-gfm bridge, math/alert/emoji/slug passes, HTML-subset tokenizer, IR
src/text/          font fallback, HarfBuzz shaping + shape cache, line breaking, glyph atlas
src/style/         GitHub light/dark tokens, typography metrics, prettylights syntax palette
src/layout/        layoutBlock(), tables, lists, hit-testing, selection geometry
src/render/        draw list (pure; platform/gpu.zig submits it), PNG encode/decode
src/vim/           pure key→command state machine, command-line parser
src/app/           control plane: docs, views, tabs, windows, command executor, scheduler
src/highlight/     tree-sitter loader, query → token spans
src/math/          TeX parser → math list → layout → glyphs + rules
src/diagram/       mermaid parsers, layered graph layout, scene → primitives
src/image/         decode, SVG raster, remote fetch + disk cache
shaders/           GLSL sources
editors/nvim/      Lua plugin (lua/mdr/init.lua; canonical; installable mirror sclash/md-reader.nvim, ADR-094)
tests/             fixtures/*.md · golden/*.png · math/ · mermaid/ · corpus/ (33 pinned READMEs, ADR-072)
tools/             gh-reference.sh, bench helpers (dev-only, never shipped)
```

## Commands (created in M0)
```sh
nix develop                          # dev shell: zig, SDL3, harfbuzz, freetype, fontconfig, glslang, lavapipe, fonts
nix build .#mdr                      # the Nix package: wrapper setting MDR_GRAMMAR_DIR (+ optional MDR_CONFIG) + desktop entry (ADR-091/096)
zig build                            # debug build → zig-out/bin/mdr
zig build run -- README.md           # run (a second `mdr file.md` hands the file to the running one)
zig-out/bin/mdr --version            # prints `mdr <version>` from build.zig.zon and exits
zig-out/bin/mdr --daemon             # single instance, warm, hidden window until the first file arrives (ADR-041)
zig build test                       # all unit + snapshot tests (must stay green)
zig build test -Dtest-filter=Ring    # only tests whose name contains "Ring" (repeatable)
nix develop .#refs                   # dev shell + mermaid-cli (heavy, for reference renders)
zig build golden                     # render tests/fixtures/*.md headless, diff against tests/golden/*.png
zig build golden -- --update         # rewrite goldens (only after LOOKING at the new PNGs)
zig build bench                      # micro-benchmarks + cold start (median of 11, offscreen) vs budgets below
zig build bench -Dbench-window       # also time cold start with real windows (they flash on screen)
zig build bench -Dbench-doc=ja.md    # time another document (e.g. a CJK one) against the same rows
MDR_TRACE=1 zig-out/bin/mdr --daemon # print one `trace:` line (per-stage times) per shown version (ADR-043)
zig build size                       # ReleaseSmall + strip, print binary size
zig build atlas-dump -- /tmp/x --width 360   # lay out + rasterise a paragraph at 1×/1.25×/2×, print its lines, write atlases + a CPU composite (dev-only)
zig build ir-dump -- file.md [--html]        # parse + bridge a document, print its IR text dump or debug HTML (dev-only)
zig build layout-dump -- file.md --width 1125 --scale 1.25   # our block boxes + text lines, chrome-boxes format (highlights when the grammar env is set; dev-only)
zig build math-dump -- tests/math/*.tex       # TeX → box tree (`tests/math/*.box.txt` snapshots; dev-only)
zig build math-spans -- file.md               # every math run's TeX, in document order, as JSON (dev-only)
zig build gh-compare [-- --scale 1.25 --theme dark --rows 100-300 m2-lists]   # pixel review vs Chromium on GitHub's HTML → zig-out/compare/ (dev-only)
zig build corpus [-- --network --png --fuzz N]   # every tests/corpus README through the real path, band by band (dev-only)
tools/fetch_corpus.sh --check                    # verify the pinned corpus hashes offline; --refresh rebuilds it
zig build nvim-test                  # editors/nvim plugin, headless nvim against the real IPC server (dev-only)
tools/chrome-boxes.sh --width 1125 --scale 1.25 file.md      # Chromium's boxes for GitHub's HTML (inside nix develop)
tools/chrome-yank.sh file.md > tests/reference/name.yank.txt  # what Chromium copies of it all, `y`'s reference (inside nix develop)
tools/gen-ascii-breaks.sh > src/text/ascii_breaks.zig   # regenerate Chrome's ASCII line-break table (dev-only, needs chromium)
zig run tools/gen_unicode_word.zig -- $U/UnicodeData.txt $U/DerivedCoreProperties.txt > src/md/unicode_word.zig   # slug tables; U = unicode-character-database share/unicode (see the tool header)
zig-out/bin/mdr --render-png out.png --width 900 [--scale 1.25] file.md   # headless render (Vulkan via lavapipe ok)
tools/gh-reference.sh [--theme dark] [--refresh] file.md > page.html   # GitHub's HTML in the pinned CSS (cached in tests/reference/)
```

## Workflow for every task
1. Pick the first unchecked task in `docs/ROADMAP.md`. Read the matching `docs/DESIGN.md` section.
2. If you touch a hot path, write a **back-of-envelope estimate** first (in a comment or the commit
   message): bytes, counts, expected µs. Use the 4 resources × 2 textures framing (CPU / memory /
   storage / network × sequential / concurrent).
3. Implement in small steps; run `zig build test` after each one. Keep `-fincremental --watch` running.
4. For anything visible, run `--render-png` and **look at the PNG** (open it with your image-reading
   tool). Compare with the GitHub reference render for the same fixture.
5. Run `zig build bench` when you touch parse, layout, text, render or live-update code.
   A regression past a budget is a failing test.
6. Update the docs and wiki as part of the task: tick the ROADMAP box, update DESIGN.md (add an
   ADR if a decision changed), add newly verified APIs to `docs/zig-0.17.md`, and **always update
   `docs/wiki/` when code changes user-facing behavior, commands, options, limits, architecture,
   or workflows**. Keep the wiki in sync before committing.
7. Commit only when the user or session allows it. One task per commit, message says what and why.
   Include the `docs/wiki/` update in the same commit as the code change it documents; never leave
   the wiki stale.

## Sessions, context and subagents
The repo files are the memory: this file, `docs/ROADMAP.md` (ticks + "Next up"), `docs/zig-0.17.md`,
`docs/DESIGN.md`, `docs/wiki/` and the commit messages. Nothing from an earlier chat should be needed.
- **One milestone per session** by default. Start each session fresh and read the files above.
  If the context gets heavy or a compaction happens: finish the current task, commit, update the
  "Next up" line in ROADMAP, and tell the user to start a fresh session.
- **The main implementer works natively and sequentially** (strongest available model). A milestone
  usually revolves around shared files such as `build.zig`. Parallel writers there cost more than they save.
- **Use subagents to keep noise out of the main context, not to split the work:**
  - Zig std/build API lookups → read-only search subagent, cheaper model, low effort. Brief:
    "return the exact signature, quoted verbatim with file:line". The main agent then records it in
    `docs/zig-0.17.md`. Raw std source should never land in the main context.
  - Mechanical checks (nixpkgs attributes, running size/bench, summarising long logs) → cheapest model.
  - **Milestone review** → a fresh-context reviewer (strongest model, high effort, or `/code-review`)
    checks the diff against the Definition of Done and the milestone's exit criteria. The implementer
    never grades its own work. Fix the findings before ticking the milestone.
- **Keep the context lean:** truncate build output (`zig build … 2>&1 | head -60`), read files by
  line range, and don't paste large generated files.
- **Parallel agents (separate git worktrees, one per module) only once interfaces are frozen.**
  After M2 fixes the IR and layout-fragment types, M6, M7 and M8 can run in parallel. A multi-agent
  workflow needs the user's explicit opt-in and a cost estimate first.

## Zig 0.17 rules (critical, because your memory of Zig is out of date)
- **Never write std or build-system calls from memory.** Find the signature in the local std source
  (`zig env | grep std_dir`, then grep) or `docs/zig-0.17.md`. Add what you verified to that file.
- `@cImport` is **removed**. C headers go through the **translate-c package** (`Translator.init`,
  import `translator.mod`). One header per library in `src/c/`. See `docs/zig-0.17.md`.
- Entry point is `pub fn main(init: std.process.Init) !void`. All I/O takes an **`io: std.Io`**.
  Pass `io` and allocators explicitly. No global mutable state.
- `std.Thread.Pool` no longer exists, and mutex/condition/event now live in `std.Io`.
  Workers are our own fixed threads (`std.Thread.spawn`).
- `std.ArrayList` is unmanaged (it takes the allocator per call). `@bitCast` semantics changed
  (logical bits). `void{}` and `errdefer |err|` are gone.
- ZLS doesn't support 0.17 yet, so compiler errors are your feedback loop. Build often.

## Engineering rules (TigerStyle, from the high-perf-systems skill)
- **Limits are explicit.** Every capacity is a comptime constant in `src/limits.zig`. Hitting a
  limit is an explicit, user-visible error, never silent growth. Every queue has a size, a
  backpressure strategy and a shed policy.
- **Allocate at startup.** Pools, rings, atlases and caches are sized at init. Per-document memory
  comes from **bounded arenas on reserved virtual memory** (reset per re-render, double-buffered).
  **Zero allocations** in the frame loop, in input handling, and when re-rendering unchanged blocks.
  Any other allocation must be visible, intentional and commented. Known, flagged exceptions:
  internal mallocs of C libraries, and image decoding.
- **Control plane / data plane.** `src/app/` decides (scheduling, policy, commands);
  `src/{md,text,layout,render,math,diagram}` do the work as pure functions over explicit inputs.
  Never let policy leak into the data plane.
- **Logical interfaces at every boundary.** Each C library is wrapped by exactly one Zig module.
  No C types leak past it. Fault models are written down (what happens on bad input or failure).
- **Assertions are documentation that runs.** Assert preconditions, postconditions and invariants
  (aim for ~2 per function). Don't write `catch unreachable` unless an invariant is proven and the
  reason is in a comment.
- **Units in names**, qualifier last: `width_px`, `latency_ns_max`, `size_bytes`. Functions ≤ ~70
  lines; explicit error sets at module boundaries.
- **Batch and stay sequential.** SoA (`std.MultiArrayList`) for the IR and draw lists, indices
  instead of pointers, prefix sums instead of linked walks.
- **Don't initialise lazily** except where an ADR documents it (e.g. a tree-sitter grammar is
  loaded on the first code block of that language).

## Performance budgets (enforced by `zig build bench` once measurable: cold start from M0, the rest as their milestones land; tune only with an ADR)
| Metric | Budget |
|---|---|
| Cold start → first frame, 50 KB README | ≤ 100 ms |
| Open in running instance (IPC) → first frame | ≤ 30 ms |
| Edit-to-photon, 200 KB doc, one paragraph changed | p50 ≤ 8 ms, p99 ≤ 16 ms (excl. vsync wait) |
| Frame CPU while scrolling at 4K | ≤ 4 ms, 0 allocations |
| Idle CPU | 0 % (no timers unless animating) |
| Binary (ReleaseSmall, stripped, excl. system libs) | ≤ 3 MB |
| RSS, 50 KB README open | ≤ 60 MB (excluding GPU driver) |

## Verification loop
- **Unit / snapshot tests** next to the code (`test` blocks) and in `tests/`. Snapshot dumps (IR,
  layout boxes, math boxes, diagram layouts) are text, so diffs are reviewable.
- **Golden images**: `tests/fixtures/*.md` → `tests/golden/*.png`, compared with a small tolerance.
  Fonts are pinned by the Nix dev shell so renders are reproducible.
- **GitHub reference**: `tools/gh-reference.sh` gets GitHub's HTML (`gh api markdown`) and wraps it
  with the pinned github-markdown-css. Screenshot it (Playwright MCP) and compare side by side with
  our PNG. GitHub's rendering is the spec. Mermaid references come from mermaid-cli (dev-only).
- **Fuzzing**: parsers (cmark bridge, HTML tokenizer, TeX parser, Mermaid parsers, IPC frames) must
  never crash or exceed their limits on arbitrary input.
- **Manual**: run under Hyprland at fractional scale; check light/dark/system switching.

## Definition of done (per task)
Builds in Debug and ReleaseSmall · `zig build test` green · goldens updated *and inspected* ·
bench within budget · no new allocation in hot paths · docs updated (ROADMAP tick, DESIGN/ADR,
zig-0.17 notes) · `docs/wiki/` updated for every user-facing change, committed with the code.

## Never
- Add a browser engine, a JS engine, or a Rust/C++ toolchain requirement at runtime.
- Add a new system dependency without an ADR (vendored C/C++ built by `zig build` is preferred).
- Execute code from documents, or load grammars/plugins from paths relative to a document.
- Let a queue, cache or arena grow without a cap.
- Rewrite goldens without looking at them.
- Use the network for anything except opt-out remote images (no telemetry, ever).

## User-owned decisions
`docs/DESIGN.md` §17 holds the UX choices the user made: `y` = rendered text / `Y` = Markdown source,
theme cycle on `<leader>t`, hint alphabet `fjdkslaghrueiwoqp`, smooth scroll 120 ms, leader `<Space>`.
Don't change them. If a new taste question comes up, add it to §17 as `TODO` and ask the user.
