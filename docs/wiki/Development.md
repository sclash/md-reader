# Development

## Repository layout

```text
AGENTS.md      working contract for contributors/agents
PROMPT.md      original mission and must-haves
build.zig      build graph, test roots, dev tools, golden/bench/corpus/size steps
flake.nix      Nix package, dev shell, pinned fonts and grammars
docs/          DESIGN.md (architecture + ADRs), ROADMAP.md, zig-0.17.md, wiki/
src/           Zig modules (see Architecture)
tests/         fixtures/, golden/, reference/, math/, mermaid/, corpus/, bench/
tools/         reference render scripts, dumps, bench helpers (dev-only)
vendor/        tree-sitter runtime source
shaders/       GLSL sources compiled to SPIR-V at build time
editors/nvim/  Lua plugin (canonical; installable mirror: sclash/md-reader.nvim, manual sync)
```

## Common commands

Run inside `nix develop`:

```sh
zig build                                  # debug build → zig-out/bin/mdr
zig build run -- README.md                 # run
zig build test                             # all unit + snapshot tests
zig build test -Dtest-filter=Ring          # filtered tests (repeatable)
zig build golden                           # 150 golden comparisons
zig build golden -- --update               # rewrite goldens (only after inspecting PNGs)
zig build bench                            # micro-benchmarks + cold start vs budgets
zig build bench -Dbench-window             # also time cold start with real windows
zig build bench -Dbench-doc=ja.md          # time another document on live rows
zig build size                             # ReleaseSmall + strip size vs 3 MB budget
```

## Debug and inspection tools

```sh
zig build ir-dump -- file.md [--html]                     # IR text dump / debug HTML
zig build layout-dump -- file.md --width 1125 --scale 1.25 # boxes like Chromium's
zig build math-dump -- tests/math/*.tex                   # TeX → box tree snapshots
zig build math-spans -- file.md                           # math TeX in document order (JSON)
zig build atlas-dump -- /tmp/x --width 360                # paragraph atlases + CPU composite
zig build nvim-test                                       # headless Neovim plugin test
```

Headless render:

```sh
zig-out/bin/mdr --render-png out.png --width 900 [--scale 1.25] [--theme light|dark] file.md
```

## Reference renders and comparisons

```sh
tools/gh-reference.sh [--theme dark] [--refresh] file.md > page.html
zig build gh-compare [-- --scale 1.25 --theme dark --rows 100-300 m2-lists]
tools/chrome-boxes.sh --width 1125 --scale 1.25 file.md
tools/chrome-yank.sh file.md > tests/reference/name.yank.txt
tools/mermaid-ref.sh ...            # mermaid-cli reference renders (refs shell)
```

- GitHub's HTML comes from `gh api markdown` wrapped in pinned `github-markdown-css` plus overrides; Chromium screenshots/boxes are cached in `tests/reference/`.
- `gh-compare` renders our PNG and Chromium's page at the same width/scale/theme and reports pixel diff, strong diff, height drift, and worst bands.
- Math references use pinned MathJax 4.1.3 fed our parser's exact spans.

## Corpus and fuzzing

```sh
zig build corpus [-- --network --png --fuzz N]
tools/fetch_corpus.sh --check       # verify pinned hashes offline
tools/fetch_corpus.sh --refresh     # rebuild corpus (dev-only)
```

`tests/corpus/` contains 33 pinned permissively licensed READMEs with local assets. `zig build corpus` runs every README through the production `DocumentView` path and real draw-list bands, failing on shortfalls, unready local images, unlaid blocks, or layout errors. `--fuzz N` mutates inputs to test parse/layout robustness.

## Testing strategy

- Unit and snapshot tests live next to the code; text snapshots cover IR, layout boxes, math boxes, and diagram layouts.
- Spec structure tests run cmark-gfm's CommonMark/GFM spec examples through both cmark's HTML renderer and the IR debug HTML printer to prove the bridge loses nothing.
- Goldens: 25 fixtures × 2 themes × 3 scales (150 images), with fonts pinned by the dev shell.
- Box comparisons: `layout_test.zig` compares our dumps with Chromium's at 1×, 1.25×, 2× (boxes exact, line widths within 1/8 px).
- Pixel review: `zig build gh-compare`.
- Fuzzing: cmark bridge, HTML tokenizer, TeX parser, Mermaid parsers, IPC frames, and corpus mutations.
- Allocation audits: frame/input paths run with a counting allocator and assert zero allocations.

## Documentation workflow

- Tick completed tasks in `docs/ROADMAP.md`.
- Record decisions in `docs/DESIGN.md` as ADRs (append new ones; never silently rewrite history).
- Add verified Zig 0.17 API notes to `docs/zig-0.17.md`.
- **Always update `docs/wiki/` when code changes user-facing behavior, commands, options, limits, architecture, or workflows**, and commit the wiki update in the same commit as the code change; never leave the wiki stale.
- Build in Debug and ReleaseSmall, run tests, inspect updated goldens, and run benchmarks for hot-path changes.
