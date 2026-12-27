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
- **Watcher thread**: inotify for documents, local images and the effective config file (plus its symlink target outside `/nix/store`).
- **IPC thread**: Unix socket for single-instance handoff, stale-instance replacement and Neovim buffers.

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
- Leading YAML frontmatter becomes a `.front_matter` IR container (rows/cells) and a memoized two-column metadata card; nested YAML values are pretty-printed into multi-line cell values, emitted as text runs separated by hard breaks, and the source bytes are masked with spaces for cmark so offsets stay exact. Edits touching the frontmatter force a full parse.
- Layout positions are physical 1/64 px at the display scale and use Chrome's rounding rules. Fonts are pinned by the dev shell for reproducible goldens.

## Rendering

- The draw list is pure: rects, rotated SDF quads (Mermaid edges/shapes/markers), glyphs, and clip segments.
- `render/` builds a viewport-only draw list; `platform/gpu.zig` submits it through SDL_GPU. A frame has no allocations.
- Code blocks and tables clip with scissor segments; wide content uses a horizontal scroll offset.
- Glyph atlas: 2048² R8 plus 2048² RGBA8 emoji page; LRU eviction; glyphs are rasterized on workers with prefetch.

## Single instance and stale replacement

The instance is whoever holds an exclusive `flock` on `$XDG_RUNTIME_DIR/mdr.lock`, next to `mdr.sock` (ADR-041). While holding it, the instance records a fixed 115-byte identity in the lock file: app version, executable inode/mtime/size from `/proc/self/exe`, config path hash and config byte fingerprint (ADR-099). `main.zig` loads the config and computes that identity before claiming the lock, carrying a non-wire `config_clean` flag (read with zero diagnostics and not implicitly missing); a missing implicit config is not generated until the process becomes the instance. A second `mdr file.md` connects, checks the peer uid with `SO_PEERCRED`, and compares identities: a match hands off `HELLO` + `OPEN` and exits; a mismatch (new binary, different `MDR_CONFIG`, or changed config bytes including whitespace/comments) with a clean config asks the old instance to quit with IPC v2 `QUIT`, waits up to 2 s for the lock, then sends `SIGTERM` to the same-user peer pid and waits 0.5 s, falling back to a hand-off with a warning if needed; a non-clean newcomer never replaces (no `QUIT`, lock unchanged) and just hands off, keeping the running instance's last good config. The old instance closes its windows/tabs on quit. The config fingerprint is byte-level; a live reload rewrites the lock record so a later launch compares against what is being served. Headless renders never touch IPC.

## Configuration flow

At windowed startup (and `--daemon`), `main.zig` resolves `$MDR_CONFIG` or `$XDG_CONFIG_HOME/mdr/config.toml` / `$HOME/.config/mdr/config.toml` and `app/app.zig` loads it before the claim, SDL and workers start: `vim/config.zig` parses the bounded TOML subset into a fixed-size `Config` with line-numbered diagnostics. A missing implicit file is not generated before the claim; once this process actually becomes the instance (or runs standalone), it is generated atomically from `app/default_config.zig` (full defaults) and re-loaded, updating the fingerprint, identity, lock record and startup theme. During startup, valid entries apply while bad lines are logged and skipped. The resolved pieces feed existing seams: theme overrides become a `PalettePair` shared by every window, `[fonts]` family lists feed fontconfig in `platform/fonts.zig`, `[layout]` feeds `layout.Page.Params`, and `[keymap]` feeds the pure Vim machine.

After startup the running instance watches the config path's directory and its symlink target's directory (skipping `/nix/store/`, ADR-099). Creation events reach the UI: a config symlink created or recreated reloads and refreshes the watch to the new target, while a regular file create waits for `close_write`. A save triggers `Session.reloadConfig`: the bounded read/parse runs again, compared by a byte-level fingerprint; a missing, unreadable, oversized or *diagnosed* file logs and keeps the last good config (no partial application on reload, unlike startup). Changed key groups are diffed and applied on the UI thread: palettes and `[keymap]` re-sync whole, `theme`/`remote_images`/`zoom`/`wrap`/`[layout]` touch only their runtime state (`theme` also re-resolves `<picture>`/theme-conditional image plans), and a changed `[fonts]` list triggers a live text-system swap: workers drain raster jobs, close their FreeType faces behind a text-epoch barrier and ack, then the UI thread rebuilds the text system (built-in fallback on failure), preserves monotonic layout serials, re-registers the SVG fallback face only when its path changed (vendored lunasvg keeps faces append-only), and clears lane layouts while keeping IR. Runtime `:set` state survives for keys the file did not change; nothing is written back. A successful reload updates the lock identity record; `MDR_CONFIG` path changes and binary updates apply on the next launch through stale replacement. Headless `--render-png`/`--first-frame-and-exit` skip both loading and generation so renders stay hermetic.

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
- IPC socket is user-private (0600) with peer uid checks, locked identity records (owner/regular-file/size checks, `O_NOFOLLOW`) and capped frames. Stale replacement only ever signals a same-uid peer pid from `SO_PEERCRED`, after the grace timeout.
- Runnable local files (any exec bit or `.desktop`) are refused as link targets.

See [`docs/DESIGN.md`](../DESIGN.md) for the full design and ADR history.
