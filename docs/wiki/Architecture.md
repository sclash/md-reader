# Architecture

`mdr` separates a control plane from pure data-plane modules and renders with its own layout and GPU draw list. No webview, Electron, JS engine, or runtime Rust/C++ toolchain is used.

## High-level pipeline

```text
Markdown source
  → frontmatter scan/mask (bounded YAML card) → cmark-gfm parse (vendored GitHub parser, bounded arena)
  → bridge into flat IR (SoA tables, indices instead of pointers)
  → passes (alerts, footnote resolution, slugs, HTML tokenizer, math extension)
  → optional incremental reparse / memoized block layout
  → syntax highlighting (tree-sitter on parse workers)
  → layout (boxes, lines, glyphs, fragments, clips)
  → render draw list (viewport only)
  → SDL_GPU submit
```

## Threads and scheduling

- **UI thread**: SDL events, Vim key state machine, command executor, scheduling, frame build, GPU submit only when dirty.
- **Parse workers**: fixed set, `min(4, cores - 1)` at least 1; parse → IR, highlighting, math, diagram layout, image decode jobs.
- **Image fetch workers**: separate bounded pool (4) so slow networks never hold a parse worker.
- **Watcher thread**: inotify for documents and local images.
- **IPC thread**: Unix socket for single-instance handoff and Neovim buffers.

Queues are fixed-capacity MPSC/SPSC rings. Each document has at most one in-flight and one pending job (latest bytes win), and stale jobs are shed when dequeued. Wakeups use `SDL_PushEvent` for UI notifications and a futex word for UI → workers.

## Modules

| Module | Responsibility |
|---|---|
| `src/main.zig` | CLI parsing, single-instance handoff, environment/config paths |
| `src/limits.zig` | Every capacity limit as comptime constants |
| `src/core/` | Bounded arenas, rings, pools, LRU, hashing, assertions, tracing |
| `src/md/` | Frontmatter scanner/mask, cmark-gfm bridge, IR, alerts/footnotes/slugs, HTML tokenizer, incremental reparse |
| `src/text/` | Font fallback, HarfBuzz shaping + caches, line breaking, glyph atlas |
| `src/style/` | GitHub light/dark tokens, typography metrics, prettylights palette |
| `src/layout/` | Block layout, tables, lists, images, math placement, hit testing, selection, yank |
| `src/render/` | Pure draw list, PNG encode/decode, block/text/status drawing |
| `src/vim/` | Pure key → command state machine, command-line parser, bounded TOML subset parser, typed config, keymaps |
| `src/app/` | Control plane: docs, views, tabs, windows, command execution, scheduler, status, default-config generation |
| `src/highlight/` | tree-sitter loader, query compilation, highlight passes, span cache |
| `src/math/` | TeX parser → math list → OpenType MATH layout |
| `src/diagram/` | Mermaid parsers, dagre port, scene → primitives |
| `src/image/` | Decode, SVG raster, remote fetch + disk cache, source/jobs |
| `src/platform/` | SDL3 window/input/GPU, Vulkan selection, inotify, IPC socket, fontconfig, xdg-open |

## IR and layout

- The IR is data-oriented (`std.MultiArrayList`) with bounded arenas per document, reset per render. Indices replace pointers; SoA tables keep the cache footprint predictable.
- Blocks carry memo keys. On reparse/re-layout, unchanged top-level blocks are copied rather than laid out again; incremental reparse splices unchanged windows.
- Layout stores boxes, rects, text fragments, glyphs, runs, lines, fragments, clips, and diagram records. A `Text` is a laid-out paragraph with glyph clusters indexing rendered bytes; `TextPos { text, byte }` maps caret/selection/search/hints.
- Viewport-first layout for documents ≥ 1 MiB estimates off-screen block heights and refines blocks around the viewport in the background (`layout_refine_blocks_max` = 64 per slice), preserving document text order.
- Leading YAML frontmatter becomes a `.front_matter` IR container (rows/cells) and a memoized two-column metadata card; the source bytes are masked with spaces for cmark so offsets stay exact, and edits touching the frontmatter force a full parse.
- Layout positions are physical 1/64 px at the display scale and use Chrome's rounding rules. Fonts are pinned by the dev shell for reproducible goldens.

## Rendering

- The draw list is pure: rects, rotated SDF quads (Mermaid edges/shapes/markers), glyphs, and clip segments.
- `render/` builds a viewport-only draw list; `platform/gpu.zig` submits it through SDL_GPU. A frame has no allocations.
- Code blocks and tables clip with scissor segments; wide content uses a horizontal scroll offset.
- Glyph atlas: 2048² R8 plus 2048² RGBA8 emoji page; LRU eviction; glyphs are rasterized on workers with prefetch.

## Configuration flow

At windowed startup (and `--daemon`), `main.zig` resolves `$XDG_CONFIG_HOME/mdr/config.toml` (or `$HOME/.config/mdr/config.toml`) and `app/app.zig` loads it once before SDL and workers start: a missing file is generated atomically from `app/default_config.zig` (full defaults), then `vim/config.zig` parses the bounded TOML subset into a fixed-size `Config` with line-numbered diagnostics. The resolved pieces are wired into existing seams at startup only: theme overrides become a `PalettePair` shared by every window, `[fonts]` family lists feed fontconfig in `platform/fonts.zig`, `[layout]` feeds `layout.Page.Params`, and `[keymap]` feeds the pure Vim machine. Headless `--render-png`/`--first-frame-and-exit` skip both loading and generation so renders stay hermetic. Config is never reloaded live and runtime `:set` state is not written back.

## Memory model

- All capacities live in `src/limits.zig`; hitting a limit produces an explicit user-visible error or documented fallback, never silent growth.
- Pools, rings, atlases, caches, and document layout arenas are sized at startup/init.
- Per-document memory comes from bounded arenas reserved as virtual address space and committed on touch; reset per re-render.
- Frame loop, input handling, and unchanged-block re-render paths allocate zero bytes (asserted with a counting allocator in tests).
- Documented allocation exceptions: C library internals, image decoding, and lazy tree-sitter grammar loading.

## Security model

- Documents are untrusted: nothing in them executes. All parsers are bounded and fuzzed.
- Only explicit actions leave the process: `xdg-open` on an explicit keypress, opt-out remote image GETs, and clipboard writes. No telemetry.
- Grammars are native code loaded only from configured grammar roots, never from document-relative paths.
- IPC socket is user-private (0600) with peer uid checks and capped frames.
- Runnable local files (any exec bit or `.desktop`) are refused as link targets.

See [`docs/DESIGN.md`](../DESIGN.md) for the full design and ADR history.
