# mdr: Roadmap

Work top to bottom. Tick a box only when the task meets the Definition of Done in `../AGENTS.md`.
Each milestone ends with **exit criteria** that someone can check. A milestone is closed only when all of them hold.

**Next up:** No scheduled task remains: M9 is closed (2026-12-22) and M0–M9 are complete (v0.1.0). Feature 5 (post-M9, 2026-12-23, ADR-095) is complete: `~/.config/mdr/config.toml` replaces ADR-089's Vim-line config with a bounded TOML schema, auto-generation and `--write-config [--force]`, named custom light/dark themes (116 tokens), custom font stacks, page layout and normal-mode keymaps, loaded once at windowed startup and skipped by headless renders. Feature 5 evidence: `nix develop --command zig build` Debug ok; `zig build test` 99/99 steps (727/727 tests); `zig build golden` 150/150 (0 updated); `zig build bench` within every budget (cold start 55.0 ms, open 3.8 ms, edit-to-photon p50 3.76 / p99 4.27 ms, inline math p50 3.52 / p99 3.91 ms, 4K frame CPU p99 ≤ 0.94 ms with 0 frame allocations); `zig build size` ReleaseSmall stripped 3 047 312 B (2.91 MiB, 101 % of the 3 MB soft target, +47 312 B — the 3 MB target is soft for this feature); CLI smoke in a temp XDG_CONFIG_HOME: `--write-config` created `mdr/config.toml` (exit 0), a second call exited 1 and preserved the file, `--write-config --force` exited 0 and rewrote identical bytes, headless `--render-png` skipped config and wrote a 42 483 B PNG, `--write-config --version` exited 2 usage. The last M9 task finished DESIGN §18 (known differences from GitHub): the list now covers M4 interaction, links and copy, M5–M7 content/HTML/images/math/highlighting, M8 Mermaid, M9 viewport-first layout and the hard caps; the stale M2-era "wait for M5"/`colspan` notes are gone; the header status, §12 display math and §13 Mermaid fallback wording match the implementation, and the corpus note no longer calls math and Mermaid future milestones. Unscheduled work is in "Later" below. **Post-M9 request (2026-12-24, ADR-097) is complete:** `:bd`/`:bd!`/`:bdelete` buffer deletion with automatic tab closure, alternate/lowest/empty-page fallback and deferred slot release; IPC v2 (strict HELLO 2) with `BDELETE`/`QUIT`; Neovim `:MdrClose` → `:bd` and new `:MdrQuit` → `:qa` (never starts mdr); and `:ls` as a navigable fuzzy-filtered buffer overlay sharing the `gO` key grammar (Enter switches buffers, Visual-grey selection, `-- BUFFERS -- {filter}`, closes on buffer-table changes; `:marks` stays static; §17 `ls_look` updated). Evidence: `nix develop --command zig build` Debug and `-Doptimize=ReleaseSmall` ok; `zig build test` 99/99 steps (327/327 tests; app 205/205); `zig build golden` 150/150 (0 updated); `zig build bench` within every budget (cold start 57.7 ms, open 3.7 ms, edit-to-photon p50 3.77 / p99 5.75 ms, inline math p50 3.41 / p99 4.30 ms, scrolling frame CPU p99 ≤ 0.96 ms on the README rows and ≤ 4 ms everywhere, 0 frame allocations); `zig build nvim-test` 13 requests as expected with no spawn marker; mirror `sclash/md-reader.nvim` byte-identical with docs synced by subagent (commits `9d342b9`, `54a0c82`) and pushed; ReleaseSmall stripped 3 065 280 B (2.92 MiB, 102 % of the 3 MB soft target, +17 568 B over the 0800b93 baseline 3 047 712 B, which was already 101 %: `zig build size` reports over the soft budget). Interactive manual smoke passed on Wayland (Hyprland, real window, isolated runtime dir): `:tabnew` opened `doc2.md` in a second tab; `:ls` filtered `1` and `Enter` switched to `doc1.md`; `:bd` on `doc1.md` closed its tab and fell back to `doc2.md`; `:bd` on the last buffer kept the window on the empty page (title `mdr`, process alive); `:ls` + `Esc` closed the overlay; `:qa` exited cleanly. **Post-M9 request (2026-12-25, ADR-098) is complete:** leading YAML frontmatter renders as a bounded scanner + masked cmark parse + `.front_matter` IR container and a two-column metadata card (fallback to ordinary Markdown for malformed/unclosed/empty/over-limit blocks); `y` copies `key<TAB>value` rows, `Y` copies the original source, outline ignores it, cursor lines map to the card, edits after it splice and edits touching it force a full parse; evidence: Debug/ReleaseSmall builds ok, `zig build test` 99/99 steps, `zig build golden` 156/156 (6 new goldens), `zig build bench` within every budget (cold start 58.3 ms, open 2.8 ms, edit-to-photon p50 3.04 / p99 4.27 ms, inline math p50 3.02 / p99 5.34 ms, 4K frame CPU p99 ≤ 2.15 ms, 0 frame allocations), `zig build nvim-test` 13 requests as expected with no plugin changes, `zig build size` ReleaseSmall stripped 3 059 888 B (2.92 MiB, 101 % as reported by `size`, 59 888 B over the 3 000 000 B budget); `v0.2.0` is released. **Post-M9 request (ADR-100, 2026-12-27) is complete:** nested flow/block frontmatter values pretty-print as multi-line card text with quote stripping and preserved indentation; tests/goldens/bench/nvim-test green; `v0.4.0` is released. **Post-M9 request (ADR-101, 2026-12-27) is complete:** `markdown_only` config key (default `true`) restricts opens to `.md`/`.markdown`/`.txt` across CLI, links, `:e`/`:win`/`:tabnew` and IPC `OPEN`; tests green; `v0.5.0` is released.
**Post-M9 request (ADR-099, 2026-12-26) is complete:** live config reload (watcher-driven diff/apply, invalid reload keeps last good config, worker text-epoch font barrier, monotonic layout serials) and stale-instance replacement via lock-file identity + IPC v2 `QUIT` (SIGTERM escalation/fallback), with the Neovim plugin checking for and quietly reconnecting to a replaced daemon. Evidence: Debug/ReleaseSmall builds ok; `zig build test` 99/99 steps (231/231 tests); goldens 156/156 (0 updated); nvim-test 13 requests plus reconnect checks; bench all semantic rows within budget but cold start median 108.0 ms vs 100 ms budget (over); ReleaseSmall 3 075 840 B (2.93 MiB, 102 % of the 3 MB soft target, +75 840 B over); Private Wayland daemon smoke in isolated runtime/config dirs passed: live config reload (direct edit and symlink target edit changed the lock fingerprint), an invalid edit kept the last good config, and a second daemon binary replaced the stale instance (IPC QUIT, old process exited, new one stayed). Visual real-window inspection was not run; nvim-test covers plugin reconnect/no-spawn; `v0.3.0` is released. **Patch release v0.3.1 (2026-12-27):** config.toml now parses multiline string arrays (`[fonts]` stacks), so live reload no longer rejects multiline configs; `v0.3.1` is released. **Post-M9 request (ADR-100, 2026-12-27) is complete:** nested flow/block YAML frontmatter values pretty-print as multi-line text (quotes stripped), emitted as text + hard-break runs with preserved indentation; tests/goldens/bench/nvim-test green; `v0.4.0` is released.
Post-M9 note: the Neovim plugin is published as the installable mirror repo `sclash/md-reader.nvim` (ADR-094); `editors/nvim/` remains canonical and the mirror is synced manually.

*Update this line at the end of every session, so the next fresh session knows where to resume and what's half-done.*

## Traceability: `PROMPT.md` → milestones

| Requirement | Milestone(s) | Proven by |
|---|---|---|
| Renders like a GitHub gist (GFM, tables) | M2 | goldens reviewed side by side with GitHub reference renders |
| Code blocks, syntax highlighting | M2 (blocks), M6 (colours) | golden fixtures per language |
| Math | M7 | math gallery vs GitHub/MathJax reference; box-tree snapshots |
| Graphs / diagrams | M8 | Mermaid corpus vs mermaid-cli references |
| "Eventually interacted with" | M4 (hints), M5 (`<details>`), M8 (diagram pan/zoom) | keymap tests + manual checklist |
| Render as fast as possible | M1–M3 budgets, then every milestone | `zig build bench` within the AGENTS.md budgets |
| Binary as small as possible | M0 `size` step, then every milestone | `zig build size` ≤ 3 MB |
| Continuous live rendering while editing | M3 | edit-to-photon bench + nvim live-typing check |
| Vim motions: scrolling, selecting, etc. | M1 (scroll), M4 (everything) | table-driven Machine tests + manual checklist |
| Multiple documents at once | M4 | tabs + windows checklist |
| Dark/light switch, default = system | M0 (detect), M2 (themes), M4 (toggle key) | live portal switch on Hyprland; goldens in both themes |

---

## M0: Foundation
- [x] `flake.nix` dev shell. Check every attribute with the nixos MCP tool first. Already confirmed:
      `zig_0_17`, `sdl3`, `libunibreak`, `lunasvg`. Still to check: harfbuzz, freetype, fontconfig, vulkan-loader,
      vulkan-headers, vulkan-validation-layers, glslang, mesa (lavapipe ICD), pkg-config, noto-fonts,
      noto-fonts-color-emoji, liberation_ttf, lmmath, hyperfine, gdb, mermaid-cli (dev-only), tree-sitter grammars.
      Set `FONTCONFIG_FILE` to a pinned font set for reproducible goldens.
      *Done: pins nixos-unstable (26.05 has no `zig_0_17`). Pinned fonts include noto-fonts-cjk-sans.
      `MDR_GRAMMAR_DIR` points to the 13 M6 grammars, `MDR_LAVAPIPE_ICD` to `lvp_icd.x86_64.json`.
      mermaid-cli lives in `nix develop .#refs` (it pulls in Chromium). lunasvg is left out (ADR-013).*
- [x] `build.zig` + `build.zig.zon`: translate-c dependency (`docs/zig-0.17.md`), one header per C lib in `src/c/`,
      steps `run`, `test`, `golden`, `bench`, `size`. Record the answer to the pkg-config question in zig-0.17.md.
      *Done: subsystems are named modules (ADR-015). Only `src/c/sdl.h` exists so far; M1 adds the text libs.
      `-Dtest-filter=` is supported. `golden` only discovers fixtures until task 6.*
- [x] `src/limits.zig`. `src/core/`: assertions, `BoundedArena` (mmap reserve), fixed SPSC/MPSC rings, tracing
      timestamps. Each with tests.
      **User contribution:** write the rest of `bounded_arena.zig` and its tests, but leave the body of
      `pub fn alloc(self: *BoundedArena, size_bytes: usize, alignment: std.mem.Alignment) error{ArenaCapacity}![]u8`
      as a `TODO(user)`. Stop and ask the user to implement it (~8 lines: align forward, overflow-safe capacity
      check, bump, return slice), then run the tests on their version.
      *Done: the user chose the design step by step (aligning the address vs the offset, a checked add, one
      write, an alignment assert), and Claude wrote it at their request. A benchmark showed the pure address
      method cost 2.7 ns, so they switched to the hybrid in DESIGN §3 (0.9 ns). 24 tests, including one that
      places the base so aligning the offset would fail on every run. Bench: SPSC 1.4 ns, MPSC 12.9 ns, arena 0.9 ns.*
- [x] SDL3 window on Wayland, SDL_GPU device + swapchain, clear to the theme's canvas colour, `SDL_WaitEvent`
      loop (idle = 0 % CPU), HiDPI / fractional scale handling.
      *Code done and green: `platform/{sdl,gpu}.zig` (a `Window` is an SDL window ID, not a pointer),
      `app/frame_state.zig` (the pure event policy, written by Claude at the user's request; it redraws only
      on a real change), the drain-then-draw loop. Measured: Wayland + Vulkan + MAILBOX + sRGB target, idle 0 CPU
      ticks in 5 s, clean exit on SIGTERM. Cold start was 102–114 ms, so the user chose ADR-016 (45–75 ms).
      Desktop check (Hyprland 0.57, unlocked, run by Claude at the user's request): a focused window reads exactly
      `0d 11 17` on screen (grim, 1 px; sample ≥ 0.3 s after focusing, because Hyprland fades opacity from 0.7);
      tiling resizes redraw at Hyprland's size; HDMI-A-1 at 1.25× gives scale 1.25 and 940×500 px for a
      752×400 window (one `now` line per change), and back to 1; Hyprland's close dispatcher (the Super+Shift+C
      bind) exits 0.*
- [x] System theme: `SDL_GetSystemTheme` + `SDL_EVENT_SYSTEM_THEME_CHANGED`. Confirm it follows the portal on Hyprland.
      *The startup value matches the portal. Live: `gsettings … color-scheme prefer-light` → portal reads 2,
      mdr logs `now … light` and reads `ff ff ff` on screen; `prefer-dark` → back to dark. A second window
      with `--theme light` logged nothing and stayed `ff ff ff` while the desktop was dark.*
- [x] Headless `--render-png` (offscreen texture → readback → PNG) working under lavapipe.
      *Done: an `R8G8B8A8_UNORM_SRGB` offscreen texture, a download transfer buffer and a fence, with SDL's
      `offscreen` video driver (works with no display). The PNG encoder is pure Zig (ADR-017, user's choice).
      All 360 000 pixels are exact in both themes, and lavapipe and Intel give byte-identical files.
      `zig build golden` renders each fixture × {light, dark} into zig-out/golden/ and diffs it (tolerance
      2/255 per channel). Swapping the two goldens fails with 1 080 000 differing values.
      Fixture `empty.md`, goldens inspected.*
- [x] `zig build size` prints the stripped ReleaseSmall size.
      *Done since task 2: 186 656 bytes now (6 % of the budget). The PNG path costs 28 KB of it.*

**Exit:** the window opens and follows a live system theme switch · `--render-png` writes a PNG filled with the
canvas colour · idle CPU is 0 % · `zig build test` is green · size step reports.

**M0 closed (2026-11-30).** A fresh-context reviewer found every exit criterion met and no blockers ("tick after
fixes"). Its 14 findings were fixed in the M0 review-fix commit, and a second fresh reviewer checked the fixes:
- The cold-start budget is now enforced by `zig build bench`: the median of 11 offscreen runs on the real GPU
  (34 ms); `-Dbench-window` adds real windows (user's choice).
- The PNG decoder is safe on arbitrary bytes: sizes are bounded by the limits, and it checks the Adler-32 and the
  end of the stream.
- The Vulkan narrowing leaves alone any GPU or driver choice the user made (`DRI_PRIME` and the other variables
  in ADR-018). It retries only while mdr has one thread (user's choice; measured: it does).
- Bad arguments fail before SDL starts (about 20 ms). The PNG is written atomically.
- GPU handles are opaque Zig types. The CLI rejects a repeated flag and accepts `--`. The flake's lavapipe path
  no longer hard-codes the CPU. The flake itself still targets only x86_64-linux.
- New tests: `translate`, the driver-variable precedence, hostile PNG inputs, the CLI, and a real unit check on
  `nowNs`.
- Second review: headless SDL now forces the `offscreen` driver over an `SDL_VIDEO_DRIVER` in the environment.
  Accepted as they are: a GPU failure unrelated to drivers still tries the widened retry (it doubles only the time
  to fail), and the atomic PNG write needs a regular-file output (not `/dev/stdout`, and a symlink is replaced).

## M1: Text pipeline
- [x] fontconfig wrapper: GitHub body/mono stacks, emoji and math fonts, fixed codepoint→font fallback table.
      *Done: module `fonts` (`src/platform/fonts.zig`) resolves the 10 primaries and the 176-face fallback chain
      (≈ 8 ms warm, 13 ms cold; it joins the startup sequence in task 5). `text.FaceMemo` is a flat
      codepoint→face table (user's choice after a bench: 0.5–1 ns per lookup, no misses). The dev shell's
      `fonts.conf` is now hermetic: the old one leaked the host's fonts and fontconfig preferences.
      6 tests (2 against the real pinned fonts).*
- [x] HarfBuzz shaping + `ShapeCache` (LRU, fixed entries).
      *Done: `text/hb.zig` shapes at design units, so results serve every size. The itemizer
      (`text/itemize.zig`) cuts spans into words by grapheme cluster, face and script, and sends emoji clusters
      to the emoji face whole (table generated from Unicode 17.0). The cache stores words (user's choice after a
      bench: reshaping a 57 KB README costs 0.28 ms instead of 5.2 ms), in a ring with FIFO-with-reinsertion
      eviction. Fallback faces open on first use (ADR-019). 18 tests in `text`, including a 20 000-operation
      random workload against a reference model.*
- [x] FreeType rasterisation + R8/RGBA atlases (shelf packer, LRU frame stamps, never grows).
      *Done: `text/ft.zig` rasterises from HarfBuzz's mapping (light hinting, 4 subpixel bins; CBDT emoji
      area-averaged from the 109 ppem strike), and `FaceTable` opens both libraries' faces together.
      `text/atlas.zig`: bands and height-class shelves with a 1 px gutter; the LRU stamp is per shelf (epoch = frame);
      eviction frees the oldest run of adjacent bands not used this frame; `error.AtlasFull` when nothing is evictable;
      one dirty rect per shelf for upload. `text/glyph_cache.zig` picks the page by the face's format.
      Measured (ReleaseFast): a hit costs 5.7 ns; a miss 8.7 µs (median); the auto-hinter costs 1.2–1.5 ms on a face's
      first glyph; an emoji costs ~150 µs warm. Inspected with `zig build atlas-dump`: Latin, ZWJ emoji, flags, CJK
      and Hangul share one baseline at 1×, 1.25× and 2×. 8 new tests, including a 20 000-step random workload
      that checks every live glyph's pixels after evictions.*
- [x] libunibreak line breaking + greedy wrap; one paragraph laid out at a given width.
      *Done: `text/line_breaks.zig` finds opportunities as Chrome does (ADR-020, user's choice after comparing
      with Chromium: Blink's ASCII pair table generated by `tools/gen-ascii-breaks.sh`, a break after every space
      run, the minus rule; libunibreak for non-ASCII pairs). `text/lines.zig` lays out styled spans: greedy fill
      with hanging spaces, hard breaks, the break-word fallback at grapheme boundaries, runs per face and size,
      Chrome's half-leading strut. Words stay space-delimited (user's choice after a measurement). Against
      Chromium 158 with the pinned fonts, 25 of 25 paragraphs break identically line by line (strict UAX #14:
      13 of 20). Measured: a warm re-layout of the 57 KB README costs 3.6–4.9 ms; libunibreak's grapheme pass is
      26 ns/byte of it (the itemizer's estimate is corrected). 11 new tests, including 2 000 random paragraphs
      against the greedy invariants and 5 000 random texts through both break paths.*
- [x] `quad` shader pipeline (rect SDF + glyph + image); draw paragraphs; temporary `j k gg G` scrolling.
      *Done: `shaders/quad.{vert,frag}` → SPIR-V at build time, `platform/quad.zig` (one instanced draw, uploads from
      `takeDirty`, atlas written without cycling: DESIGN §7), `render/{draw_list,text_draw}.zig`, the plain-text
      stand-in `layout/plain.zig`, `app/document_view.zig`; `--scale` for headless renders; goldens at 1×, 1.25×, 2×
      in both themes (inspected). The `image` kind waits for M5's decoder (DESIGN §7). Four choices, each measured
      first, all the user's: startup work on a worker overlapping GPU device creation (57 KB README: 50–60 ms to the
      first frame); a full atlas skips and reports (a page holds 3 500–4 000 distinct 32 px CJK glyphs per frame);
      ADR-021, blending on encoded values (linear light drew 17–20 % less ink than Chrome); ADR-022, Chrome's
      whole-pixel advances at ≤ 1× (at 900 px the fixture's lines now match Chrome's extents exactly). Desktop check
      (Hyprland, Intel, run by Claude): the README draws in a real window; `G`, `gg` and `jj` scroll, and `gg` returns
      to a capture byte-identical to the first. 10 new tests (scroll policy, paragraph splitting, Chrome's widths at
      1× and 2×, counting allocator, draw list, embedded SPIR-V); the 2 sRGB-decode tests went with the linear path.*
- [x] Benches: shaping MB/s, glyph upload, cold start to first frame.
      *Done: `zig build bench` runs on `tests/bench/nixpkgs-readme.md` (the 57 KB README, committed with its MIT
      notice: user's choice over a generated text). `tools/bench_text.zig` times each text stage; `tools/bench_frame.zig`
      scrolls the README through a 4K offscreen target (frame CPU p99 0.5 ms at 1× and 2×, 0 allocations; enforced
      against 4 ms) and times glyph upload (a 4 000-ideograph CJK screen: rasterisation 65 ms, upload 1.3 ms); cold
      start opens the README (median 52 ms; enforced against 100 ms). Decided with the numbers (user's choices): an
      ASCII fast path for grapheme clusters (25.7 → 0.21 ns/byte), nominal advances stored in the shape cache (1×
      whole-pixel layout 4.2 → 2.1 ms, now equal to subpixel), and no pair table for break opportunities (−0.1 ms,
      within the noise). Found and fixed: libunibreak doesn't validate UTF-8, and a paragraph ending in a truncated
      sequence crashed Debug builds (undefined behaviour in release); the wrapper now holds its fault model. 4 new
      tests (the fast path against libunibreak on 5 000 random texts, malformed UTF-8 through both wrappers and the
      fast path, the bench's nearest-rank percentile); the 2 000-paragraph layout test now mixes in malformed bytes.*
- [x] Review (AGENTS.md: two fresh-context Opus reviewers, high effort; text pipeline / GPU, app, build and tools).
      *Exit criteria held (both inspected the goldens; cold start 48.7–55 ms; frame CPU p99 < 1 ms at 4K). Fixed:
      crashes on hostile input: a document or paragraph taller than an i32 in 1/64 px (a 2.7 MB file of short
      paragraphs at 900 px; now `layout_height_px_max`, what fits is drawn and the rest reported), `--width
      4294967295` and `--scale 0.06` (now `display_scale_min/max`, checked before multiplying; desktop scales
      clamped), x overflow after millions of hanging spaces (clamped); line filling quadratic on space runs (2 s for
      64 000 spaces, now 2.8 ms); tabs and C0 controls drawn as tofu (now hidden, as in Chrome); the zero-allocation
      assert couldn't fail (now also asserts `Footprint`: arena bytes and faces opened); SDL types visible outside
      `platform` (now opaque); docs (SDL's buffer cycling: up to 3 copies, 132 MiB of address space; measured RSS
      38 / 43.6 MiB; stale comments). 6 new tests (render-size checks, height limit at paragraph and document level,
      hanging-space clamp, a 1 000-space run, tabs and controls).*

**Exit:** a paragraph mixing Latin, emoji ZWJ sequences and CJK renders crisply at 1×, 1.25× and 2× (goldens,
inspected) · frame building does zero allocations (asserted) · cold-start number recorded against its budget.

## M2: Markdown core + GitHub look
- [x] Vendor cmark-gfm through `build.zig.zon` and compile it with zig. `cmark_mem` → arena. Extensions:
      table, strikethrough, autolink, tasklist.
      *Done: tarball 0.29.0.gfm.14 pinned (the Nov 2026 release: autolink overflow + footnote fixes),
      compiled with zig cc as one static library; CMake's three generated headers written by the build;
      renderers compile but the linker drops them (no cmark symbols in the binary until task 2 wires it).
      `src/md/cmark.zig` wraps parse/tree/iterator: arena callbacks through a thread-local (cmark_mem has
      no ctx), 16 B size headers for realloc, and a longjmp fault model — cmark never checks its allocator,
      so exhaustion returns `error.ArenaCapacity` instead of crashing (ADR-023; `parse_arena_bytes` 2 GiB).
      Measured (`zig build bench`, new parse section + 10 expansion probes): README parse+warm walk
      0.83 ms / 70.7 MB/s / 17.6× expansion; worst probe 328× (dense tables). 11 tests, including both
      exhaustion paths watched crash first (a setjmp-in-a-wrapper-frame UB found and fixed on the way).*
- [x] Bridge → SoA IR (§4.4) with block keys (§4.5). IR text dump + debug-HTML printer.
      *Done: `src/md/ir.zig` (MultiArrayLists + two arenas: IR structures, text copies; `strings_flag`
      distinguishes source slices from copies; explicit `ir_*_max` caps → `error.DocumentTooComplex`).
      `bridge.zig`: one pre-order walk, children contiguous, inline nesting → style bits + link index,
      sourcepos→byte offsets via a line-start table, top-level xxh3 keys (list context included,
      `defs_hash` folded in for blocks using links/footnote refs), link classification, image alt text
      collected, code lang/info + fenced. Found on the way: cmark's iterator emits **no EXIT for leaf
      nodes**; its getters (`url`, `title`, footnote labels) **lazily allocate through the arena**, so the
      walk runs under the same enter/leave + jump scope; cmark reports an HTML block's end column one before
      its start on the same line (README) → `src_end = max(start, end)`. `dump.zig` + `debug_html.zig`
      (snapshot-tested; debug HTML matches GitHub's structure) and `zig build ir-dump -- file.md [--html]`.
      Measured: parse + bridge → IR of the 57 KB README 1.28 ms (45.9 MB/s, 896 blocks, 1 642 runs).
      20 new tests (15 bridge + 3 dump/html + 2 wrapper). Gaps until task 3/M5, listed in §18.*
- [x] Passes: alerts, footnotes, task items, heading slugs, emoji shortcodes (comptime gemoji table).
      *Done (ADR-024): checkbox + emoji runs emitted by the bridge (cmark eats `[ ]`; emoji splits runs);
      `src/md/passes.zig` (alerts, footnotes, slugs) runs at the end of `bridge.build`. Every rule measured
      against `gh api markdown` first: alerts top-level only, marker alone on its line + content after;
      footnote ordinals come from cmark (refs carry them, defs pre-sorted), the pass adds `ref_count` and the
      ref → def index; slugs = GitHub's Ruby regex with exact `\p{Word}` + lowercase (generated
      `src/md/unicode_word.zig`, Unicode 17) and per-base dedupe; shortcodes from gemoji v4.1.0 (= GitHub's
      Unicode 14 cutoff), case-sensitive, alnum-boundary rule, packed table built by `tools/gen_gemoji.zig`.
      Measured: tables 53 KB in ReleaseSmall (not yet in `mdr`: md isn't linked until layout uses it);
      README parse + bridge + passes 1.30 ms (1.28 before, noise). 10 new tests (snapshots of every
      GitHub-measured case, lookup/boundary/slug/table-order unit tests).*
- [x] Style tokens from the pinned github-markdown-css (light + dark), with the version recorded.
      *Done (ADR-025): npm tarball 5.9.0 pinned in `build.zig.zon` (`theme.css_version`). Measured first with
      Chromium computed styles of GitHub's HTML under the pin vs GitHub.com's live stylesheets: 3 differences
      (links underlined, hr 1 px, `g-emoji` 1.25em) + 1 undefined colour (`--bgColor-danger-muted`); the user
      chose GitHub.com. `src/style/theme.zig`: 50 colours × light/dark (`theme.tokens(scheme)`), literals
      produced by a script from the CSS. `src/style/metrics.zig`: type and box metrics in CSS units, each tied to
      its declaration. Drift tests read the embedded pin (`src/style/pinned_css.zig`, test-only) and name every
      changed value; both were watched failing on a mutated colour and a mutated metric. `mdr` ReleaseSmall
      unchanged at 289 632 B; goldens unchanged. 8 new tests (`canvasDefault`'s removed).*
- Layout (headings, paragraphs, inline styles, lists, blockquotes, alerts with octicons, code blocks, hr, tables,
  footnotes, line breaks), split into five sub-tasks (user's choice, 2026-12-01), one commit each:
  - [x] 5a. Block skeleton: fragment types, the document stack (prefix sums + binary search), the layout arena;
        paragraphs, headings, hr, blockquotes, margin collapsing, line breaks; bold/italic/monospace fonts and link
        colour; `render/block_draw.zig`; `mdr` links `md`. Chromium box probe for the rounding.
        *Done (ADR-026: Chrome's LayoutUnit rounding, user's choice of the measured option). `tools/chrome-boxes.sh`
        + `chrome_boxes.js` dump Chromium's boxes and lines (GitHub's HTML, pinned CSS, 1/64 physical px);
        `tools/gh-reference.sh` (task 7's script, started early) works around `mode=gfm` turning soft breaks into
        `<br>`. `src/layout/`: `units.zig`, `page.zig` (readme wrapper), `inline.zig` (run assembly, `Collapse`
        written by Claude at the user's request), `document.zig` (box styles per kind, collapsing flows, nesting
        limit, flat fragment arrays), `dump.zig` + `zig build layout-dump`; `plain.zig` removed. `lines`: span tags
        → runs (paint per run), half-leading toward zero (h6 at 1×), widths rounded up. `style.theme.Paint` +
        `palette`. Result: **at 1× our dump of `m2-blocks.md` is identical to Chromium's; at 1.25× and 2× every box and
        line position matches to 1/64 px**, widths within 5/64 px (kerning); pixel diff at 1× 0.28 %, glyph edges
        only. Bench: warm layout of the README 1.99 ms (2.2 µs/block), frame p99 0.42 ms, 0 allocations, cold start
        45.7 ms; `mdr` ReleaseSmall 588 008 B (was 289 632: cmark, pass tables and layout now linked). 9 new tests,
        including the Chromium comparison at three scales, the height limit and 128-deep quotes (that test found an
        exponential margin recursion, fixed). Goldens: `m2-blocks` added; `empty` and `m1-mixed-scripts` changed
        (page padding 32 → 45 px, autolinks coloured), inspected.*
  - [x] 5b. Inline boxes: inline code background and padding, link underline (offset 3.2 px), strike, footnote
        refs as `sup` `[n]`, VS16 emoji at 1.25em (the bridge marks them). `kbd` and `sub` moved to M5 (user's
        choice: only inline HTML makes them).
        *Done (ADR-027). Measured first in Chromium (`chrome_boxes.js` now dumps inline fragments) at 1×, 1.25×, 2×,
        then 4 questions (recommended option each): `break-spaces` in code, the stock-desktop emoji alias in the pinned
        fonts.conf, kbd/sub to M5, `decoration.zig` written by Claude. `text/lines.zig`: spans carry an inline box
        (line boxes grow per line: code lines are 25.390625 px at 1×), `vertical-align` shift, relative offset, start/end
        padding (sliced across lines), `break-spaces`; runs carry text extents and insets; Linux's descent hack at scale
        > 1 (**5a's 2× baselines were 1 device px low**); bitmap fonts on whole pixels; glyphs at FreeType's truncated
        26.6 size; each span's end on the 1/64 grid (Blink's items). `md/vs16.zig` + `g_emoji` bit (debug HTML prints
        `<g-emoji>`). `layout/fragments.zig`: code backgrounds with per-corner radius (new instance attribute, shader
        corner mask), underlines/strikes in the decorating box's metrics, fragments for hit-testing. Result: **at 1× and
        2× every box, line and inline fragment of `m2-inline.md` matches Chromium to 1/64 px; at 1.25× one line width is
        1/64 px off**; the six decoration rows match pixel for pixel; pixel diff 1.8–2.2 % (glyph edges). Bench (A/B
        against 5a on the same machine, best of 3): warm layout 2.1–2.3 ms vs 1.9–2.0 (+10–15 %), frame p99 0.68 ms,
        0 allocations, cold start 46.8 ms; `mdr` ReleaseSmall 600 632 B (+12.6 KB). 8 new tests (Strut, units, fonts
        extended). Goldens: `m2-inline` added; `m2-blocks`, `m1-mixed-scripts` changed (underlines, 2× baselines,
        emoji advances), inspected.*
  - [x] 5c. Lists: disc/circle/square bullets (Chrome paints them as shapes), decimal/roman/alpha numbers,
        tight and loose (`li > p` margins collapse through `li`), nesting, task checkboxes.
        *Done (ADR-028). Measured first: `chrome_boxes.js` now lists `input`; screenshot pixel scans at 1×, 1.25×, 2×;
        Blink's marker, theme-painter and native-theme source read (googlesource; GitHub's mirror rate-limits). Two
        questions: vector paths through the mask atlas with FreeType's rasteriser (picked over a shader distance field:
        6–17 % vs 15–29 % max per-pixel error on Chromium's check mark), and `marker.text` written by Claude. New:
        `layout/marker.zig` (styles, counters with Chrome's range fallbacks, Blink's bullet geometry), `text/shapes.zig`
        + `ft.fillPolygon` + `GlyphCache.getShape` (the check mark, 5d's octicons), atomic inlines in `text/lines.zig`
        (the checkbox; M5's images), `placeMarker` (first-baseline alignment, push-down, empty items), tight/loose
        margins, `Rect` shapes and borders, `style.theme.Controls` (Chrome's native checkbox colours, measured), quad
        rects padded 1 px for fractional edges. Fixed on the way: a paragraph whose lines differ in height (inline code
        on one line only, since 5b) panicked in `text_draw` (`@divExact`); `m2-lists.md` now holds one. Result: on
        `m2-lists.md` every box, line and `input` matches Chromium to 1/64 px at 1×, 1.25×, 2× (three widths 1/64 off);
        bullets and checkboxes match in position and size, pixel for pixel on the check mark (±2 levels); page pixel
        diff 0.7–1.25 %. Bench A/B with 5b (best of 3): warm README layout 2.20 vs 2.17 ms, frame p99 0.38 ms, 0
        allocations, cold start 44.6 ms; ReleaseSmall 610 696 B (+10 000). 9 new tests (marker text/styles/geometry,
        atomic span, check polygon, check coverage vs Chromium, the Chromium comparison at 3 scales). Goldens:
        `m2-lists` added; the other 24 unchanged.*
  - [x] 5d. Code blocks (no wrap, tab stops, horizontal scroll: needs clipping, the quad pipeline has none),
        alerts with the title row and octicons (decide: `path` pipeline vs rasterising into the mask atlas),
        footnotes section (12 px, rule, back-links `↩`).
        *Done (ADR-029). Measured first: Chromium boxes for three new fixtures (`m2-code`, `m2-alerts`, `m2-footnotes`) at
        1×, 1.25×, 2× (`chrome_boxes.js` dumps `svg`; `gh-reference.sh` gains Primer's `.sr-only`, ADR-025's rule), and a
        bench of the clipping options (41 scissored draws a frame and 64 B instances both within noise). Four questions,
        recommended option each: scissor segments, no scrollbar until M4 (§17), lists in footnotes deferred to 5e, Claude
        writes `tabAdvance`. Code blocks: `white-space: pre` unbounded, Blink's tab stops (`lines.tabAdvance`, all 18 tab
        lines exact), `Clip` + `DrawList.setClip`/`finish` → one scissored draw per segment. Alerts: title row (Noto Sans
        Medium, a new `fonts.Style.medium`: widths match only at 500), octicons parsed from GitHub's SVG at compile time
        (`text/octicons.zig`, arcs → cubics) and filled by `ft.fillOutline` (curves, contours). Footnotes: IR kind
        `footnotes` + a synthetic ordered loose list (the pass folds reference counts into its key), back-links from
        `ref_count` (` ↩`, ` ↩²`; a line of their own after a non-paragraph), body text tries the emoji face before the
        system fallback (GitHub's stack ends with the emoji families: `↩` is 15 px). Fixed on the way: `line_breaks`
        dropped the forced break after LF before spaces (M1). Result: the three fixtures and `m2-inline`'s footnotes match
        Chromium's boxes at 1×, 1.25×, 2×; pixel diff at 1× 1.5–2.6 %. Bench (A/B with 5c, best of 3): warm README layout
        2.52 vs 2.38 ms (inside 5c's own 2.36–2.80 spread), frame p99 ≤ 0.63 ms, 0 allocations, cold start 46.5–50 ms;
        ReleaseSmall 629 496 B (+18 800). New tests: tabAdvance + Chromium tab widths, line breaks after LF, draw segments
        (2), octicon outlines (2), the medium face, the emoji face in body fallback, the section key, three fixtures at
        3 scales. Goldens: 18 added, `m2-inline`'s 6 changed (footnotes section), inspected; the other 24 unchanged.*
  - [x] 5e. Tables: auto layout (min/max-content per column), horizontal scroll, zebra rows, borders, centred
        headers. Also a bullet list in a footnote (`.footnotes ol ul`: an inline-block, shrink-wrapped, `margin-top:
        1rem`, the back-link beside its last line), which needs the same max-content widths: add the case back to
        `m2-footnotes.md`.
        *Done (ADR-030). Measured first: Chromium's boxes for `m2-tables.md` at 1×, 1.25×, 2× (`chrome_boxes.js` looks
        through `markdown-accessiblity-table`/`thead`/`tbody`), Blink's table code read by a lookup agent. The user had
        Claude write `table.distribute` (Blink's truncation and remainder rule, pinned by tests). Tables: cells measured
        (`lines.layoutWith` without `break-word`, `lineInlineSize`), Blink's widths and distribution, collapsed borders
        halved, `th`/GFM alignment (`lines.alignLines`), `vertical-align: middle`, zebra rows, grid lines, the box a
        scroll container that clips its rects too (`Rect.clip`). Footnote bullet list: an inline-block
        (`layoutInlineBlock`, `maxContent`, `Style.leading_box` for the back-links on its last baseline). Fixed on the
        way: min-content measuring cut words at graphemes (`lineEnd` checked the overflow before skipping grapheme cuts
        when `break_word` is off). Found and measured, left for 5f (user's choice): Chrome's 1× advances are FreeType's
        light-hinted ones (DESIGN §18), so `m2-tables` is compared at 1.25× (every line exact) and 2× (one width 1/64
        px) only; `m2-footnotes` with the list matches at all three. A hostile document (tables in lists, quotes and
        footnotes, 200 columns, a 3000-letter word, header-only) renders at 3 scales in Debug and matches Chromium at 1×
        except the nested-list case in §18. Bench: warm README layout 2.32 ms (5d: 2.52; the README has no tables), frame
        p99 ≤ 0.53 ms, 0 allocations, cold start 46.1 ms; ReleaseSmall 638 104 B (+8 608). New tests: distribution and
        widths (2), min-content without break-word, alignment, the tables fixture at 2 scales, footnotes at 3. Goldens:
        `m2-tables` added (6), `m2-footnotes` changed (6, list added), inspected; the other 42 unchanged.*
  - [x] 5f. 1× advances as Chrome's: FreeType's light-hinted advance per (face, size, glyph) in a bounded cache, filled
        once per glyph and size (2.5 µs per `FT_Load_Glyph`, measured), amending ADR-022 (DESIGN §18 has the measured
        glyphs). Then compare `m2-tables` at 1× again (`expectFixtureAt(..., true)`) and re-run every fixture: expect
        the 1× goldens of text with `O`, `Q`, semibold `t` to change. Bench the cold start and warm layout (A/B).
        *Done (ADR-031). `text/advance_cache.zig` (u64 slots, 8 192 entries, clears itself when full),
        `ft.Face.hintedAdvance`, `lines.Pipeline.advances`; bitmap faces and tabs keep rounded advances (the space's
        hinted advance never differs: 10 faces × 8–48 px). Chromium's per-glyph advances at 1× (`O`, `Q` 13, SemiBold
        `t` 7, `` ` `` 5, `a` 9, `t` 6) all match, pinned by a test. `m2-tables` matches Chromium's boxes at 1× again;
        every other fixture unchanged (only `m2-tables` has `O`/`Q` in body text); goldens: `m2-tables` @1× light/dark
        changed, inspected; page pixel diff 1.57 % → 1.30 %. Bench A/B (2 runs each): warm 1× layout 2.33–2.42 →
        2.46–2.52 ms (noise); cold start 47.7 → 52.6 ms: the startup worker's layout pays 486 misses (+1.5 ms) and ≈
        5.3 ms of FreeType's per-face hinting setup (new bench rows); the user accepted it (budget 100 ms).
        ReleaseSmall 638 824 B (+720).*
- [x] Runtime theme switching (system/light/dark) + `:set bg=` (temporary, until M4's command line).
      *Done (DESIGN §10). The user chose a blind `:` line (recommended) and asked Claude to write `setMode`.
      `src/vim/command.zig` (new `vim` module: pure `parse`, `se`/`background` spellings, named errors, fuzzed),
      `FrameState.setMode` + `system_scheme` (the desktop's last report, kept while pinned: `:set bg=system`
      needs no SDL call), `FrameState.command_line` (`limits.command_line_bytes_max` = 64; past it the key is
      dropped and logged), title echo (`sdl.Window.setTitle`). Measured live under Hyprland: SDL3 key events
      carry the *unshifted* keycode (Shift+`;` → `';'`, mod 0x3), so `KeyPress.char` (`SDL_GetKeyFromScancode`
      with the event's modifiers) is what the command line reads. `wtype` can't produce shifted characters
      (its uploaded keymap has one level per key), so the user typed `:` by hand: the line opened, the
      letters and Enter (sent by `wtype`) switched the page to light. With no title bars on Hyprland the echo is
      invisible, so the user also chose to bind `<leader>t` now (§17 cycle; checked live: system → dark draws no
      frame on a dark desktop, → light redraws, → system goes back to dark). A switch
      is one redraw (no layout, no atlas upload); bench unchanged (cold start 50.4 ms, 4K scroll frame 0.19 ms
      p50), goldens 54/54 unchanged (headless doesn't take this path), ReleaseSmall 642 200 B (+3 376).*
- [x] Spec structure tests (CommonMark + GFM).
      *Done (ADR-032). Measured first with a prototype over the pinned cmark-gfm's 728 spec examples: 289 raw
      mismatches, then categorised (printer formatting, inline nesting the IR keeps as bits, 33 inline raw HTML, 2 real
      losses). Four questions, recommended option each: a printer faithful to cmark + a shared flattening canonicaliser
      (Claude wrote `canonicalize`), an `html_inline` run kind, an `images` side table. `cmark.Tree.renderHtml` (the
      oracle, same tree), `debug_html.zig` rewritten after `html.c` and the extensions, `src/md/spec_test.zig`. Fixed:
      `![a ![b](u)](v)` panicked the bridge; an image in a link lost the link (layout coloured and would have followed
      the image URL). Result: 728/728 examples and the bench README (alerts defused) match; a planted mutation fails 7.
      Bench A/B: parse + bridge 1.26 vs 1.28 ms, cold start 52.9–56.6 vs 54.2 ms, frame p99 ≤ 0.72 ms, 0 allocations;
      goldens 54/54 unchanged; ReleaseSmall 642 680 B (+480). New tests: the spec corpus, the README, 6 canonicaliser
      pins, the badge/nested-image bridge test; snapshots updated (tight items, task inputs, `src=`).*
- [x] Golden fixtures and `tools/gh-reference.sh` (pinned CSS + the ADR-025 overrides, DESIGN §16) exist since 5a–5f:
      review them side by side for the exit criteria. Fill DESIGN §18.
      *Done 2026-12-06: `zig build gh-compare` (`tools/gh_compare.zig`, DESIGN §16) over 8 fixtures × 2 themes × 3
      scales; heights, breaks and boxes match everywhere; glyph-edge differences measured and accepted (§18 "Side-by-side
      review"). Two open fidelity items, scoped by the user into the next task.*
- [x] Fidelity follow-up (1), **fallback advances** (ADR-033): faces outside GitHub's CSS stack sit on whole pixels
      at every scale (hinted for TrueType, rounded linear for CFF), kerning rounded apart, CJK runs shaped whole;
      `m1-mixed-scripts` and the new `m2-fallback` match Chromium's boxes at 3 scales; `→`/`∑` accepted (§18).
- [x] Fidelity follow-up (2), **inline code baseline** (ADR-034): a run's baseline rounds against the box Blink
      paints it from (code's padded box, sup's layer, an inline-block's line; else the line box). m2-inline's
      `strong%` 0.105/0.226/0.218 → 0.051/0.078/0.197 at 1×/1.25×/2×, the table cell fixed, nothing else moved.
- [x] Fidelity follow-up (3), **a run's fallback face is reused** (ADR-035): Blink's hint rule per script run,
      checked on 29 strings with DevTools' platform fonts; `m2-fallback` gains a paragraph of such runs (boxes match
      Chromium at 3 scales). Runs stopping at span edges accepted (§18).
- [x] Fidelity follow-up (4), **`del code`'s lines** (ADR-036): a line-through is placed from the text it is
      painted on (its snapped line-over + 2/3 of the decorating box's rounded ascent), code under a `del` inherits
      its parent's lines, a decoration takes its decorating box's colour. New fixture `m2-decorations` (5 nestings,
      boxes and decoration rows match Chromium); m2-inline `strong%` 0.051/0.078/0.197 → 0.040/0.058/0.178; m2-tables'
      struck cell 1 px high at 1× fixed.

- [x] M2 review (ADR-037): three fresh reviewers (md / text+layout / render+app+tools, separate worktrees) found
      20 issues; every one is fixed with its probe as a regression test, except the two noted below.
      *Crashes on small inputs: four footnotes ending in a heading or code block overflowed `texts` (corruption in
      ReleaseSmall); `| &shy; |` hit a zero-width assert; `- [ ] Title\n  ---` hit a bridge assert (GitHub keeps
      `[ ]` as heading text: so does the IR). cmark-gfm's global inline tables made parallel parses corrupt each
      other (now a process-wide parse mutex, user's choice). Wrong offsets/keys: bare CR, NUL/invalid UTF-8,
      footnote order. Silent limits made explicit: tables/code wider than 2^24 px, the draw list's segments,
      `--render-png` exits non-zero on a shortfall. Speed: horizontal culling (wide code p99 9.5 → 1.1 ms, new bench
      rows), a long link laid out linearly (150 000 spans: 5.1 → 0.66 s, 0.56 s without the link). The cold-start bench times from spawn
      (65 ms median). `classifyLink` parses RFC 3986 schemes (user's choice: the allow-list waits for M4).
      Deferred: a layout error after a resize still quits (not reproduced; M3's live update needs the same
      "keep the last good layout"), and four functions past ~70 lines (`layoutTable`, `boxStyle`,
      `inline.assemble`, `lines.layoutWith`).*

**Exit:** fixtures match the GitHub references when reviewed side by side, with every accepted difference listed
in DESIGN §18 · spec structure tests pass · cold open of a 50 KB README ≤ 100 ms.

**M2 closed (2026-12-06).** Exit criteria met: goldens 66/66, the 728 spec structure tests pass, cold start 65 ms from
spawn. A second fresh reviewer re-probed the fixes over three rounds and found three more bugs in the new offset
mapping: quadratic on a dirty source; a NUL is U+FFFD before cmark validates UTF-8; an invalid 4-byte sequence
shrinks to 3 bytes, so shifts are signed. All three are fixed with tests. The final fuzz (3 600 documents, ReleaseSafe,
paragraph + table-cell oracle) found 0 crashes and 0 wrong spans.

## M3: Live update
- [x] Worker threads + job/result rings + scheduler with coalescing (≤ 1 in flight + 1 pending per doc). ADR-038;
      bare `:e` reloads from disk (the manual trigger until the watcher).
- [x] inotify watcher on parent dirs (in-place, rename and delete patterns). ADR-039; "deleted" shows in the title
      until M4's status line (the M3 exit check reads it there and in the log).
- [x] Layout memoisation by block key; scroll anchoring (§8). A layout that fails (resize or edit) keeps the last
      good one on screen and says why. ADR-040; 1/64 px scrolling; one paragraph edited in 200 KB: 0.34 ms.
- [x] Single-instance IPC server, CLI hand-off, `--daemon`, wire protocol v1. Fuzz the frame parser. ADR-041: an `flock`
      decides the instance; until M4 an OPEN replaces the shown document; BUFFER/CURSOR/CLOSE answer "not yet" (task 5);
      the daemon's first OPEN is shown in 6 ms (small file) / 21 ms (59 KB README).
- [x] Neovim plugin `editors/nvim/` (BUFFER streaming, CURSOR sync, daemon auto-spawn) and the server side of BUFFER,
      CURSOR and CLOSE (per-doc incoming slot, buffer-wins source of truth, DESIGN §8). ADR-042; `zig build nvim-test`
      runs the plugin headless against the real server; live: `:w` with both `backupcopy` settings isn't reparsed.
- [x] Per-stage tracing + edit-to-photon benchmark, and a bench row for the 30 ms open-in-running-instance budget.
      ADR-043: a stamp per version, `MDR_TRACE=1`, `tools/bench_live.zig` against a real daemon; open 7.7 ms (ok);
      edit-to-photon p50 10.5 / p99 22 ms in a window: over, not enforced until 6b.
- [x] 6b-1: Incremental reparse (the user's choice over speeding up the bridge or a new budget): diff old and new
      text, reparse only the changed top-level blocks and splice them into the IR. ADR-044: cut rules, cmark's own
      definitions as a prelude (`mdr_refs`), a differential test against full parses; one character typed in
      200 KB: 0.11 ms warm (full 5.3), live parse 0.30 ms; p50 4.9 ms offscreen / 5.9 window.
- [x] 6b-2: The rest of the edit row. ADR-045: the p99 tail was GPU time queued behind other clients on a shared
      iGPU (our own ≈ 0.3 ms, from the kernel's DRM fdinfo), left out like the vsync wait; the memo layout's 1.6 ms
      was page faults into a fresh arena per version (a generation now keeps it: 0.68 ms). Edit row enforced:
      p50 3.34 / p99 8.13 ms offscreen, 2.42 / 5.24 window.
- [x] 7a: Glyph rasterisation off the critical path, the cap (the user split the task: cap first, workers next).
      ADR-046: a window frame stops rasterising 2 ms after it starts and the next frames, drawn at once, add the
      rest; CJK scroll at 4K p99 4.42 → 2.4 ms, a jump onto an unseen screen complete in 19–35 frames (87–205 ms).
- [x] 7b-1: Raster jobs on the workers for the misses a frame's deadline leaves (the user split 7b: workers first,
      prefetch next). ADR-047: each worker has its own `FT_Library` and faces over the shared font bytes, takes
      jobs of 32 glyphs and looks at the parse ring before each glyph (a parse waited 2–35 µs during a jump); an
      insert keeps the frame before's glyphs, so drawing a screen over several frames converges. A jump onto an
      unseen 4K CJK screen completes after 15–47 ms (was 80–187).
- [x] 7b-2: Prefetch around the viewport on the workers (DESIGN §7 "Glyph upload"). ADR-048: half a screen ahead
      (both sides on a new layout), every quarter screen, low-priority jobs leaving 16 free for frames, inserted as
      unused glyphs (measured: as used, they filled the page); `app/prefetch.zig` (Claude's, a test per rule).
      A 60 Hz read through distinct 4K CJK: 2 of 116 frames short at 1× (the opening screen), 20 of 261 at 2×.
- [x] M3 review (fresh reviewer, Opus high, `78ebc7a..HEAD`): edit-to-photon met and enforced; threading, scheduler
      and the IPC parser held. Fixed, each with a regression test: *a crash* in `Window.settle` (a text ending at a
      cut after a lone CR read one byte past it); *"deleted"* cleared by any shown version, even a streamed buffer's,
      and never by a `:w` read skipped as `same_as_buffer` (now only a file read launched after the delete clears it,
      `fileIsBack`); *cursor sync / scroll anchoring* binary-searched the laid blocks, whose last (the footnotes
      section) starts at its earliest definition (the last paragraph resolved to the footnotes); *the spliced
      document's end* differed from cmark's after an ATX heading on the last line (taken now from the parse that saw
      that line); capacities moved into `limits.zig`; a server test of split frames, garbage after HELLO, a BUFFER
      over the limit and a full ring ("busy"). The differential fuzz gained long chains (other seeds, 400–600 edits:
      the fixed seeds had missed both reparse bugs). Windowed cold start: ADR-049 (median 127 → 102–108 ms, budget
      kept). The plugin recovers from "busy" (`on_busy`: the current buffer's text and cursor resent once,
      4 throttle periods later; checked headless against a server that refuses the first BUFFER: resent after 64 ms).
      Follow-ups (not blocking): (c) the enforced edit row needs DRM fdinfo; without it the raw p99 (≈ 20 ms here)
      is enforced; (d) the plugin joins lines with `\n`, so with `fileformat=dos`/`bomb` every `:w` parses again;
      (e) `runWindow` ≈ 115 lines; (f) the `strings` fallback is never exercised by a test; (g) cold start: the
      Vulkan device (≥ 30 ms), pipelines (≈ 12 ms) and dynamic loading (≈ 11 ms) are what's left (ADR-049).

**Exit:** p50 ≤ 8 ms / p99 ≤ 16 ms edit-to-photon on the 200 KB fixture · nvim `:w` works with the default
`backupcopy` and with `backupcopy=yes` · typing in nvim updates the render without saving · cursor sync keeps the
edited block visible · deleting the file shows the "deleted" state.

**M3 closed (2026-12-07).** Exit criteria met: edit-to-photon p50 3.37 / p99 8.19 ms offscreen, 2.37 / 5.05 window
(enforced; ADR-045's exclusions); nvim `:w` with the default `backupcopy` (nvim-test) and `backupcopy=yes` (inotify
checked by the reviewer: `CLOSE_WRITE` only); typing streams without saving (bench edit row + nvim-test); cursor sync
keeps the edited block in view (unit tests, the footnotes case fixed); a deleted file shows "(deleted)", now also
while nvim streams (`fileIsBack`). The windowed cold start remains over by a few ms under load (ADR-049).

## M4: Vim and multiple documents
- [x] `src/vim/machine.zig` (pure) + table-driven tests. `cmdline.zig` parser (ADR-050). `FrameState` runs the
      viewport, theme and `:set bg`/`:e` commands through it; the rest report `NotYetImplemented` until their task.
- [x] 2a: full normal mode (§9): smooth page keys, `{ } [[ ]]`, zoom, `r` (ADR-051).
- [x] 2b: incremental smart-case search with highlights (`/ ? n N`, wrap-around, Esc clears) (ADR-052).
- [x] 3a: hint mode core (ADR-053): Vimium labels and markers, links / anchors / footnote refs and back-links /
      code-block copy, `f` `yf` (`F` and opening external or `.md` links say "not yet" until tasks 5–6).
- [x] 3b: h-scroll mode for wide tables and code from a hint (`h` `l` `0` `$`, §17's overlay thumb) (ADR-054). `<details>`,
      images and diagrams join hint mode in M5 and M8.
- [x] 4a: caret mode (ADR-055): glyph-cluster stops, Vim's motions over rendered lines (`j`/`k` geometric, to the
      cell below in a table), the view and a wide container following it, carried across live edits; Vim's block
      cursor (§17 `caret_look`).
- [x] 4b: charwise/linewise visual (§17's Neovim `Visual` grey), `y` with Chrome's copy separators, `Y` as whole
      blocks' source lines (§17), clipboard + primary selection (ADR-056). `y` of each M2 fixture selected whole
      equals Chromium's `selection.toString()` byte for byte (`tests/reference/*.yank.txt`).
- [x] Doc/View/Tab/Window model (split 5a–5d, the user's choice):
  - [x] 5a: the status line (ADR-057, §17 `status_line`): one always-on row, Vim's messages, path and ruler; the title's
        echoes moved there.
  - [x] 5b: Doc/View split, document table, `:e :b :bn :bp :ls` (ADR-058; §17 `buffer_return`, `buffers_full`,
        `ls_look`, `zoom_scope`).
  - [x] 5c: tabs and the tab bar, `gt gT {n}gt :tabnew q :q` (ADR-059; §17 `tab_bar_look`, `tab_label`).
  - [x] 5d: OS windows `:win :qa`, IPC OPEN routing (split 5d-1/5d-2, the user's choice; §17 `open_routing`,
        `last_window`, `theme_scope`):
    - [x] 5d-1: layout lanes: a document keeps one layout per window that shows it (width × scale), a live edit
          memo-relays out each lane in use, every view anchors in its own lane (ADR-060).
    - [x] 5d-2: windows, `:win`, `:qa`, OPEN routing, the daemon hiding its last window (split 2a/2b, the user's
          choice; §17 `search_scope`, `win_no_path`):
      - [x] 5d-2a: a window table (`FrameState` + the window-scoped `Session` parts per slot, one shared quad
            pipeline, the slot is the lane), events routed by window, `:win [path]`, `:qa`, closing a window, the
            focus order, one search and one theme mode for the process (ADR-061).
      - [x] 5d-2b: OPEN routing as Vim's `:drop` (§17 `open_routing`; Claude writes the policy, with a test per
            case), the daemon hiding its last window (§17 `last_window`), OPEN's `new_window` flag.
- [x] Links (split 6a/6b, the user's choice):
  - [x] 6a: anchors + Vim's jumplist (`C-o` `C-i`, §17 `jumplist`), local `.md` (same view / `F` new tab, `#frag`,
        `/` from the git root, §17 `root_links`) (ADR-063).
  - [x] 6b: external links via xdg-open behind a scheme allow-list (`http`, `https`, `mailto`; others, and a
        network-path `//host/x`, refused with a message): the IR classes every scheme, `file:` and `javascript:`
        included, as external (ADR-037); other local files too, runnable ones refused (§17 `local_files`).
        ADR-064: `platform/xdg_open.zig` (startup `PATH` lookup, double `fork`/`execve`, no shell, fds closed, the
        middle child reaped), the scheme and file rules pure in `app/links.zig`, `Session.openUri`/`openFile`, six
        status-line notes.
- [x] 7: Marks, `gO` outline, zoom, `za`, theme toggle key (DESIGN §17; `<leader>t` keeps its home, ADR-065).
      `m{a-z}`/`'{a-z}` (per view, an anchor like a jump; a jump pushes the jumplist; a mark in another document says E20),
      `:marks` in the `:ls` message rows, the `gO` fuzzy outline over the page (rows + selected-row visual grey, `C-n`/`C-p`
      and `C-j`/`C-k`, Enter jumps, Esc closes, a layout change closes it with a note). `za` reports that `<details>`
      parsing arrives with M5's HTML subset; zoom and `<leader>t` were already exercised by ADR-051/057.

**Exit:** Machine tests green · input handling does zero allocations (asserted) · manual checklist passes: open 3 docs
in tabs and 2 windows, follow links in both directions, select a paragraph across lines and paste it elsewhere,
search wraps around, theme toggle cycles through all three modes.

**M4 closed (2026-12-09): every exit criterion holds.** `nix develop -c zig build test --summary all` → 72/72 steps
succeeded (453 tests at task 7: app 154, vim 23, platform 25, md 74, layout 52, text 71, …); the input zero-allocation
assert is in place; `zig build size` → 1 270 264 B (1.21 MiB, 42 % of 3 MB). The manual list was driven live on
Hyprland 0.57.2 with `hl.dispatch(hl.dsp.send_shortcut({…, window="address:0x…"}))`, focusing by address with
`hl.dsp.focus({window=…})` (both work once the compositor is live; see below), and checked with `grim` pixels:
- **3 tabs and 2 windows:** `:tabnew` twice, then `1gt`/`2gt`/`3gt`/`gt`: titles cycle a.md→b.md→c.md→a.md. The
  tab bar is on screen: border `#3d444d` (61,68,77) and the active underline `#f78166` (247,129,102) at x ≈ 71 for
  tab 2 and x ≈ 133 for tab 3. `:win` logs `window 1 opened … (2 open)`; both windows render (their region hashes
  differ) in one 1920×1080 capture.
- **Links both ways:** a.md→b.md through hint `d`, b.md→a.md through `f` (titles and captures changed); hint mode
  draws its yellow Vimium markers (373 yellow px vs 0). The `#bottom` anchor scrolls c.md (capture changed) and `gg`
  restores the identical full-screen hash. Not verified live: `C-o`/`C-i` — a synthetic Ctrl+o did not reach the
  machine, so the jumplist stays on its unit tests.
- **Select and paste:** caret `v`, `2j` (the third rendered line list), `V`, `2j`, `y` yanked the whole paragraph
  (259 B: soft-wrapped lines joined with spaces, Chrome's `selection.toString()` text); `wl-paste > pasted.md`
  pasted it into another process. No GUI text field is installed, so "elsewhere" was that reader.
- **Search wraps:** `/white<CR>`, `n`, `n`. The page region after the wrap is byte-identical to the first match's
  (`8b5aba2fde9bdf14`), while the status line's hash changes: the "search hit BOTTOM, continuing at TOP" note.
- **Theme toggle:** `Space t` ×3 gives canvas `#0d1117` → `#0d1117` (dark) → `#ffffff` (light) → `#0d1117` (system,
  the portal's dark); the two dark frames hash identically.
The compositor was stuck on one frozen frame at first (all outputs and regions captured the same pre-lock image,
even after moving and fullscreening windows) while `hyprlock` had already exited and `loginctl` said
`LockedHint=no`: `hyprctl repl 'hl.clear_crashed_lockscreen()'` released it.

## M5: Images and the HTML subset
- [x] Image workers (split 1a/1b/1c, the user's choice):
  - [x] 1a: vendored `stb_image` (pinned tarball, one impl unit in `src/c/`) + `src/image/decode.zig`
        (RGBA8; PNG/JPEG/GIF first frame/BMP; header check before any pixel allocation; box downscale
        past `image_pixels_max`; a 2× hard cap; fuzz-threshold bytes) and `src/image/cache.zig` (fixed-slot
        weighted LRU, zero allocation after init; the texture cache reuses it in 1c). 13 image tests;
        `zig build test --summary all` 77/77 steps, size unchanged (not linked into `mdr` yet).
  - [x] 1b: `layout/images.zig` resolves the box from `width`/`height`, the intrinsic size or a
        label measured at layout (no arbitrary default; `max-width: 100%` keeps the ratio), and an
        unknown image becomes a real atomic box. `fragments.zig` draws the §17 placeholder
        (`bg_muted`, 1 px border, 6 px radius) and its `img` fragment; `document.zig` centres the
        alt/source/reason label, a marker text clipped to the box. Broken boxes take
        `border_danger_emphasis`; image hint targets carry the reason to the status line. The
        `m5-images` fixture and 6 goldens (1×, 1.25×, 2× × light/dark) were probed (fill, border,
        fg-default alt, fg-muted source). ADR-066; `zig build test` 77/77 steps, `zig build golden`
        72/72.
  - [x] 1c: `Kind.image` in the quad shader (RGBA8, linear sampler, per-image draw), the shared
        texture LRU with a three-frame deferred release and a 16 MiB tiled upload buffer;
        `image/source.zig` (local/`file:`/base64 `data:` resolution, keys), `image/jobs.zig` (read
        and decode on the workers, 64 jobs, parse priority), per-generation plans with lifetimes
        and memo-preserving generations. `m5-images` now carries a real 16×16 PNG (all four
        quadrants) and an 8×8 data URL; pixel-probed at 1×/1.25×/2× in light/dark and live on
        Hyprland; 6 goldens updated, 72 pass. ADR-067; `zig build test` 455/455, bench budgets
        unchanged, ReleaseSmall 1 378 840 B.
- [x] **SVG spike** → ADR-013: **lunasvg 3.5.0** (vendored, built with `zig c++`) over plutosvg 0.0.8.
      *Done (2026-12-09): plutosvg's element table has no `<text>`/`<tspan>`/`<style>` (no text
      handler: 0 white pixels on the five flat-colour badges); lunasvg renders all 9 badges, intrinsic
      sizes exact, flat fills
      within 1/255 of Chromium, text-only 2.8–4.8 % diff at 4× (9.1–11.8 % at 1×; `stars` 11.3/22.3
      because its nested SVG icon is blank). +616 KB stripped (≈ 2.0 MB projected), ≈ 25 s cold build;
      its font/glyph caches are mutexed. Guards found by fuzzing: 50 000 nested `<g>` segfaults and
      `<use>` chains are exponential (depth 12 ≈ 2.8 s), while plutosvg hangs on a self-`<use>`.
      Corpus: `tests/fixtures/svg/`. Integration follow-up: the tarball + C shim, the pre-scan caps
      (4 MiB, depth 256, 65 536 elements, 16 Ki text chars, `<use>` depth 8), `MDR_SVG_FONT`
      registration before workers, and the `feGaussianBlur`/nested-icon differences in §18.*
- [x] **SVG integration** (ADR-071): the 3.5.0 tarball in `build.zig.zon`; `src/c/lunasvg_shim.{h,cpp}`
      (the C ABI translate-c reads and the only C++ file) over lunasvg + plutovg, built with Zig's
      libc++ and `-fno-exceptions -fno-rtti`; `src/image/svg.zig`'s pre-scan (all `image_svg_*` caps,
      `<use>` graph depth/cycles via memoised DFS, filtered and non-`data:` `<image>` subtrees dropped,
      text dropped until a face is registered) and a direct render into the caller's RGBA8;
      `decode.zig`'s `sniff` routing; `Session.init` registers `MDR_SVG_FONT` (else the body face)
      before any worker. The 9-badge corpus decodes at exact sizes with white text pixels; a
      fixed-seed mutation fuzz (1 500 cases) is clean; `m5-svg` fixture + 6 goldens; 90/90 goldens,
      `zig build test` green, ReleaseSmall 2 458 880 B (81 % of 3 MB), bench cold start 71.1 ms,
      open 2.7 ms, edit-to-photon p50 3.55 / p99 4.51 ms.
- [x] Remote fetch (M5 task 3, ADR-068): one shared `std.http.Client` with the system CA bundle (scanned
      lazily on the first HTTPS request), ≤ 5 redirects, `User-Agent mdr/0.0.0` and `Accept: image/*` only,
      `keep_alive=false`; the request and a timer run as two `std.Io.Select` tasks, so the 10 s budget covers
      DNS, connect, TLS, headers and body (cancelling interrupts a hung server: a 500 ms test budget returned
      at 500.8 ms); the body is capped at `image_encoded_bytes_max` while the custom `Io.Writer` copies it
      (a huge length or a gzip bomb is never buffered), with a 512-byte writer buffer and a flush after
      `fetch`. `image/source.zig` normalizes `//host/x` → https, drops fragments, lowercases the scheme and
      refuses raw spaces/control bytes; `remoteKey` = xxh3 of the absolute URL, so a badge in two documents is
      one fetch. `image/disk_cache.zig`: `$XDG_CACHE_HOME/mdr/img/<xxh3(url)>` (fallback `$HOME/.cache`),
      temp-file + rename, mtime touch on a hit, 512 MiB / 16 384 files with LRU-by-mtime pruning after each
      write (one bounded scan; errors logged, the fetch still works). `images.Store` owns the fetcher;
      `plan` reuses a cached remote bitmap only while enabled, `nextJob` queues a remote source while enabled,
      `apply` caches a late bitmap but keeps the placeholder when off, and `:set remoteimages=on|off`
      (a `FrameState` request → `Session.setRemoteImages`) re-resolves every shown remote entry, bumps the
      image generation and redraws (off: pending/no intrinsic/not drawable even for a cached bitmap; on: cached
      → ready, else the cursor rewinds and jobs are queued). Remote jobs skip the parse/raster workers
      for a dedicated 4-thread fetch pool (`limits.image_fetch_workers_max`), so a 10 s hung fetch can't
      starve a live edit; headless `decodeSync` fetches synchronously.
      Tests: URL normalization/key/fuzz; a local HTTP server (200 + disk hit with the server gone, 302→200,
      404, body cap, hang/timeout, disabled/malformed); disk put/get/prune/oversize; a disabled remote job; the
      plan/queue/off/apply flow; `:set remoteimages` in the key machine. End to end: a headless render of a
      remote `logo.png` drew it at exact pixels, the cache file was byte-equal, and a second render with the
      server killed was pixel-identical. `zig build test` 80/80 steps and 469/469 tests, `zig build golden` 72/72, bench budgets
      unchanged (cold start 56.8 ms, edit-to-photon p50 3.76 / p99 4.30 ms), ReleaseSmall 1 790 040 B
      (1.71 MiB, 59 % of 3 MB).
- [x] HTML tokenizer + allowlist → IR (`img`, theme-aware `picture/source`, `details/summary` — which enables `za`,
      ADR-065 — `p/div align`, `kbd`, `sup/sub`, `br`, HTML tables). Fuzz it. Layout for `kbd` (11 px mono, 4 px padding, 1 px border + inset shadow,
      `vertical-align: middle`) and `sub` (75 %, 0.25em down, `line-height: 0`) moved here from M2 task 5b: a span
      style each on 5b's inline-box mechanism (ADR-027), checked against Chromium like `m2-inline.md`.
      *Done (2026-12-10, ADR-069): `src/md/html.zig` (tolerant tokenizer, entities, GitHub's allowlist,
      `srcset`/media/size helpers, fixed-seed fuzz), the bridge walks raw HTML at block and inline level
      with a bounded stack (details/summary, p/div align, headings, lists, code, HTML tables with
      `thead` headers and cell align, `<picture>` sources and `img` dimensions), `Doc.details` +
      `HtmlAttr` + image sources, and `za` toggles the `<details>` at the viewport's top through a
      per-document state. `kbd`/`sup`/`sub` use ADR-027's spans; `kbd`'s `vertical-align: middle`
      matches Chrome's line height (26 px at 1×), the 1 px border is the only width difference from
      its reference. The `m5-html` fixture, 6 goldens (theme-aware `<picture>` pixel-probed) and a
      layout test; Chrome boxes checked by hand; incremental reparse falls back to a full parse when
      the window holds HTML and splices plain-text windows while copying `html_attrs`/`image_sources`
      (the M5 exit found those tables were dropped).*
- [x] `#gh-dark-mode-only` / `#gh-light-mode-only`. Watch local images for changes.
      *Done (2026-12-10, ADR-070): `image/source.zig` recognizes GitHub's markers only as case-sensitive URL
      suffixes and treats `#` as a fragment in `data:` URLs; `images.plan` marks the other scheme's entries
      `.hidden`, layout drops the run (an image-only paragraph keeps only its margins) and it is never decoded or
      watched. `planImagesAt` re-plans the shown generation as its own previous, so a changed source or hidden bit
      bumps `images.generation` and the memo re-measures. Found while probing: `texel_x` (the per-instance texture
      slot) was also the UV origin, so every image after the first sampled its right edge (uniform-colour test
      images had hidden it); the vertex shader now maps image quads to UV 0..1. Local watches: watcher entries are
      document or image `{doc, key}`, `watchImage`/`retainImages` diff the shown plan's local visible images (32 per
      doc), and `onImageAction` drops the decoded bitmap and GPU texture, bumps a per-entry revision (rejecting an
      in-flight old decode and keeping its pixels out of the cache) and makes a removed file `missing`; the next
      wake re-decodes. The `m5-theme-images`
      fixture has 6 goldens (three forms in Markdown and raw HTML, a 16×16 logo and an 8×8 dot); pixel probes:
      dark 3× four logo quadrants (192/243/675 px per colour at 1×/1.25×/2×), light 3× dots (192/300/768), no
      cross-theme colour. A real-Hyprland `--daemon` check (`video wayland`) captured the 16×16 logo, overwrote the
      file, and captured the 8×8 magenta dot at (55,684)–(62,691) plus the watcher refresh line; an offscreen run
      reproduced it. New source/plan/layout/watcher/store/refresh tests; `zig build test` 80/80 steps,
      `zig build golden` 84/84, old `m5-images`/`m5-html` bytes unchanged; bench budgets hold (cold
      start 64.3 ms, open 2.6 ms, edit-to-photon p50 3.70 / p99 11.68 ms, 0 frame allocations); ReleaseSmall
      1 831 960 B (1.75 MiB, 61 % of 3 MB).*

**Exit:** a corpus of ~30 real READMEs renders with no missing supported content · fuzzing is clean · M3 budgets
still hold with images present.

**Closed (2026-12-10, ADR-072):** `tests/corpus/` holds 33 permissively licensed READMEs (pinned commits,
`MANIFEST.tsv`, `SHA256SUMS`, `SOURCES.md`, 3.8 MB with their local assets); `tools/fetch_corpus.sh` rebuilds or
checks it, and `zig build corpus` runs every README through the production path at 900 CSS px/1×: parse, image
plan/decode, GPU textures, layout, then the real draw list for each 2 048-px band. Offline: 33 READMEs × 2 themes,
0 failures, every local image ready, no `Shortfall`, every top-level block laid out, details open and closed.
`--network`: 33 READMEs, every remote image fetched and ready, 0 missing/undecodable. `--fuzz 50`: 1 650 mutations,
0 parse errors, 0 layout errors, no crash. The corpus check found and fixed: a root HTML block taking its
child/sibling runs' span (duplicate images), `width="500px"`/`width="50%"` being
ignored, incremental reparse dropping `html_attrs`/`image_sources` (a second OPEN of a document with
`<p align=center>` panicked in `boxStyle`), and an empty HTML `<table>` asserting on zero columns. Evidence:
`zig build test` 503/503, `zig build golden` 90/90, `zig build size` 2 470 768 B (2.36 MiB, 82 % of 3 MB), bench
with `tests/bench/images-readme.md` (50 412 B, three data-URL images): cold start 60.3 ms (budget 100), open
3.6 ms (30), edit-to-photon p50 3.44 / p99 4.00 ms (8/16), frame CPU p99 0.40–2.46 ms (4), 0 frame allocations.

## M6: Syntax highlighting
- [x] Vendor the tree-sitter runtime with a bounded allocator. Grammar discovery + ABI check (§11). *(ADR-073:
      tree-sitter 0.26.8 in `vendor/tree-sitter/` as one TU, the thread-local `BoundedArena` behind
      `ts_set_allocator` with the cmark `JmpScope` fault model, discovery over `MDR_GRAMMAR_PATH`/XDG/injected
      dirs in the nix `<lang>/parser` and flat `.so` layouts, aliases, ABI 13–15, a cached 64-entry table.)*
- [x] highlights.scm → capture → prettylights mapping (light/dark). `diff` line backgrounds. Alias table.
      *(ADR-074: `ir.SyntaxClass`/`Doc.highlights`, `captures.zig`, `pass.zig` with `#eq?`/`#any-of?` and
      `#set! priority`, diff `pl-mdr`/`pl-mi1`/`pl-md`/`pl-mc` lines, per-token spans and clipped background
      rects in layout, the `m6-code` 13-language + no-grammar fixture, 6 new goldens; bench within budget,
      ReleaseSmall 2 649 168 B.)*
- [x] Highlighting on workers, cached by (lang, hash). Dev shell provides grammars for the tests.
      *(ADR-075: each parse worker owns a `Highlighter` (no mutex) built from the process's grammar
      search; `Generation.parse` takes the calling thread's highlighter; the shared `cache.Cache`
      keys (canonical language, Wyhash of the block) → block-relative spans in a fixed 256-entry /
      32 768-span pool, exact-LRU and compacted in place; `fill` hits skip tree-sitter and
      incremental reparse's spliced blocks hit. Tests/goldens/bench/size green; ReleaseSmall
      2 648 384 B.)*

**Exit:** goldens for zig, c, rust, python, javascript, typescript, bash, json, yaml, toml, lua, go and diff are
reviewed against GitHub · a missing grammar degrades to plain monospace · binary size budget still met.

**Review (2026-12-11, ADR-076):** the fresh-context gate review failed on one blocker and six majors: a fence
word could reach `dlopen` through `../../../tmp/evil`; diff headers had the wrong classes/backgrounds; ignored
`#match?` predicates made every identifier a constant; the TypeScript overlay covered no strings/templates/
variables; JSON/YAML/TOML keys and the diff `index` line differed; `gh-compare`/ADR-074 wrongly claimed the
GitHub API returns no spans; and nvim-treesitter discovery was documented but absent. All are fixed except the
nvim roots, now documented as planned. Evidence: 574/574 tests, 96/96 goldens (the six `m6-code` PNGs updated,
the other 90 byte-identical), gh-compare dark@1.25x 1.31 % diff / 0.016 % strong (was 1.51/0.069) and light@1x
1.50/0.058 (was 1.63/0.127), ReleaseSmall 2 659 344 B, bench cold start 59.8 ms, edit-to-photon p50 3.63 / p99
6.49 ms (16 ms budget). Round 2 re-review: PASS on all 15 findings and the regex blocker; no new blockers/majors.
**M6 closed (2026-12-11).**

## M7: Math
- [x] **7a:** tokenizer, parser, atoms, Appendix-G layout with `hb_ot_math_*`, inline + display integration,
      error rendering, box-tree snapshots, fuzzing.
      **Done (2026-12-11, ADR-077):** the engine, IR/bridge integration and rendering are implemented and green
      (`zig build test`, ReleaseSmall 2 687 056 B, `zig build golden` 102/102, all bench rows within budget). The
      gallery was reviewed and its 6 goldens are in; a caret on a refused expression shows its error on the status
      line, and the new inline-math edit row measures p50 3.45 / p99 6.45 ms (budget 8/16).
- [x] **7b:** environments and extras (DESIGN §12).
      **Done (2026-12-12, ADR-078):** `matrix`/`pmatrix`/`bmatrix`/`Bmatrix`/`vmatrix`/`Vmatrix`, `cases`,
      `aligned`/`align*`/`split`, `gathered`/`gather*`, `array` (`l`/`c`/`r`/`|`), `\overbrace`/`\underbrace`
      (LTR MATH variants/assemblies), `\stackrel`, `\boxed`/`\fbox`, `\color`/`\textcolor` (named and hex), and
      `\newcommand`/`\renewcommand`/`\providecommand`/`\def` with parameters, expanded into a shared text pool.
      Six new box-tree snapshots, parser/layout tests, the expanded gallery (102/102 goldens), `zig build test`
      green, ReleaseSmall 2 699 376 B (89 % of 3 MB), bench all within budget (inline-math edit p50 3.41 /
      p99 3.86 ms). (The M7 exit review later replaced the grid's 5 pt outer edges / 0.2 em rows with no outer
      padding, a 1 em column gap, 1.4 em matrix rows and 1.2 em `cases` rows; ADR-080.)

**Exit:** the `tests/fixtures/math.md` gallery is reviewed against the GitHub reference · fuzzing is clean ·
editing inline math stays within the edit-to-photon budget.
**M7 exit review (2026-12-13, ADR-079/080):** the reference is no longer the API's raw-TeX page. `tools/math_spans.zig`
feeds our parser's 43 exact spans (37 inline, 6 display) to a MathJax 4.1.3 page (`gh-reference.sh --mathjax`,
pinned in the dev shell), and `gh-compare math` measures glyphs against glyphs. The review found and fixed, in
order: (a) `\arrayrulewidth`/`\fbox` rules ten times too thin and sub-pixel rects collapsing to zero at some
phases (ADR-079); (b) variables ~20 % too small because GitHub's MathJax matches the text face's x-height, not
its em — our math is now scaled by the two faces' x-height ratio (≈1.24×) (ADR-080); (c) top accents ~10 px too
high because spacing accents were placed by their baseline instead of their ink (ADR-080); (d) `\int`/`\sum`
drew the text-size glyphs instead of the MATH table's display variants (∫ is now 2×, the sum 1.4×), matrix rows
used a 0.2 em gap instead of MathJax's 1.4 em baseline pitch, over/underbrace labels were side scripts instead of
stacked, and a superscript-only scripts node reported a phantom subscript depth (which had made the `\boxed`
frame 7 px too tall); (e) the display integral's 0.59 em italic correction pushed its limits 14 px right (ops use
the advance; now 3–4 px from the ink), and display blocks lacked MathJax's 0.3 em padding; (f) tables kept
`\arraycolsep` outer edges and a 5 pt column gap (the matrix trio was 83/73/74 px, the `\qquad` gap before the
array over-wide), cases used the matrix 1.4 em row pitch instead of 1.2 em, and the radical overbar included the
radicand depth (ADR-080); (g) literal math was one `.ord` run, so `=` and `+` never reached the spacing table,
and an operator's side limits shared one x. Runs now split at operators and carry their class, the table returns
mu (5/4/3), and op limits follow MathJax's msubsup rule (sub at advance − ic, sup at advance + 0.05·ic + 0.05 em)
(ADR-080), with the sub tuck capped at 1/3 em; the radical's overbar now starts at the surd's ink edge, so the
sign, bar and radicand are one connected component like the reference (long √ 80 px vs 79, `√2` 26 vs 25), and
`aligned`'s `&` uses a relation's 5 mu gap (8 px before `=` like the reference, was 22); (h) the math face is now
New Computer Modern Math (ADR-081, the user's choice): the MathJax newcm package is SVG-only, so the nixpkgs
OpenType MATH face is pinned, with Latin Modern as fallback, and the roots take the reference's widths; the OpenType short glyphs have no top
bearing, so `layoutRadical` adds 0.17 em (the overbar sits 4–6 px above the ink, reference 5/6/4, and the index
n is 2 px above the x's top). Final
numbers: integrals 18×44 px vs 17×43, matrices 62/53/53 vs the reference's 60/51/53, cases brace
42 vs 41, the accents line 156 px wide in both; the page is 1166 px tall vs 1164. `gh-compare math` light@1×
4.49 % diff / 1.721 % strong, all six cases 3.57–4.50 / 1.721–2.003 (the remaining diff is metrics/positions, not the typeface),
`m2-lists` unchanged. Only the six `math.*` goldens changed; all 14 box snapshots were regenerated. `zig build test` green,
`zig build golden` 102/102, bench within budget (edit-to-photon p50 3.84 / p99 5.49 ms, inline-math p50 3.66 /
p99 6.06 ms), ReleaseSmall 2 700 880 B. The user's visual pass on the composite passed on 2026-12-14, closing M7.
**M7 closed (2026-12-14).** Exit criteria met: the `tests/fixtures/math.md` gallery is reviewed against the MathJax
reference (the user's pass on `zig-out/compare/math.light@1x.cmp.png` and the 8× radical crop), fuzzing is clean,
and editing inline math stays within the edit-to-photon budget (p50 3.66 / p99 6.06 ms).

## M8: Mermaid
- [x] **8a:** Scene infrastructure + flowchart parser + layered layout (dagre port, §13 steps 1–7) + themes.
      *Done 2026-12-14, ADR-082: 426×609.376 scene matches mermaid-cli dagre/classic; 50-node parse+layout 101.3 µs; 108/108 goldens; ReleaseSmall 2 856 832 B (95 % of 3 MB).*
- [x] **8b:** sequence + pie.
      *Done 2026-12-14, ADR-083: Mermaid 12 classic sequence geometry (650×1109 and 550×571 references), pie 612×450 with the sector SDF, 34 theme tokens, 12 goldens (120/120), 11 new tests and parser fuzzing; ReleaseSmall 2 898 656 B (96 % of 3 MB).*
- [x] **8c:** class, state (v2), ER.
      *Done 2026-12-14, ADR-084: Mermaid 12 class boxes/markers/multiplicities, state pseudo-states and notes, ER columns/cardinalities; the class/state/ER heights match the references (718/360/542, 412, 602.75); 18 goldens (138/138); bench rows 163/156/179 µs; ReleaseSmall 2 956 256 B (98 % of 3 MB). Wide diagrams keep 1× text in an h-scroll clip instead of shrinking (ADR-085). Known differences: Noto metrics, compact state notes, and one disconnected-component rank ordering.*
- [x] **8d:** gantt, subgraphs (compound layout), wider `classDef`/`style` coverage.
      *Done 2026-12-14, ADR-086: bounded gantt scene matching Mermaid's 784×364 reference (18 theme tokens), dagre nesting-graph compound layout with cluster clipping/title widening, and opacity/dash/bold/rgb/cluster styles across flowchart/class/state/ER; 12 new goldens (150/150); bench 50-task gantt 41.1 µs; ReleaseSmall 2 913 024 B (97 % of 3 MB) with ReleaseSmall unwind tables off. Known differences: Noto metrics, today marker omitted, per-subgraph direction ignored, cluster-endpoint edges anchored to the first descendant, dashed non-rect shapes approximated.*
- [x] Diagram pan/zoom mode (from hint mode).
      *Done 2026-12-21, ADR-087: every rendered diagram has a viewport clip and a `Document.diagram` record (primitive tags copied by memo reuse); `f`/`F` hint targets it and enters pan mode (`src/app/pan.zig`, one diagram per view): `hjkl` pan 40 CSS px, `+`/`=`/`-` Chrome's zoom levels anchored at the viewport centre, `0` reset, Esc keeps the transform; layouts follow the diagram by top-level memo key and close the mode with a note if gone. Drawing scales tagged rects and label text about the diagram origin and clips to its viewport (normal frames unchanged). 150/150 goldens (0 updated), tests green, bench within every budget (50-node rows 110.3/123.0/116.0/145.8/38.4 µs, 4K frame p99 ≤ 2.40 ms, cold start 57.6 ms, edit p50 3.84 / p99 4.26 ms), ReleaseSmall 2 925 584 B (97 % of 3 MB).*

**Exit (per sub-milestone):** the `tests/mermaid/` corpus is reviewed against mermaid-cli references · a 50-node
flowchart lays out in ≤ 5 ms · fuzzing is clean · unsupported types fall back to source.

**M8 exit review (2026-12-21, fresh-context reviewer, ADR-088):** verdict no until one blocker was fixed: a crafted
gantt chart with a huge duration panicked in `niceTickStep` (`@intFromFloat` past `u32`), with a reachable
`catch unreachable` in `formatDateFixed` and an effectively unbounded `checkTaskDates` scan on the same input.
Fixed together: `diagram_gantt_span_days_max` (36 525 days) bounds durations, task spans and the chart span
(`error.TooComplex` → fence source), tick/date helpers gained finite/range guards, the gantt fuzz test now seeds
huge durations and runs ticks+build, the cluster parser fuzz scratch includes the cluster arrays, diagram slots
count only rendered scenes, and the build.zig unwind-table comment matches ADR-086's 123 KiB. Re-verified: the
crash input exits 0 and draws its fence source, `zig build test` green, `zig build golden` 150/150 (0 updated),
bench within every budget (mermaid 50-node rows 109.2/121.2/114.9/142.4/37.0 µs, 4K frame p99 ≤ 2.40 ms, cold
start 58.6 ms, open 3.7 ms, edit-to-photon p50 3.84 / p99 4.21 ms, 0 frame allocations), ReleaseSmall 2 926 224 B
(97 % of 3 MB). The mermaid-cli visual comparisons remain the ones recorded in ADR-082/083/086 (not re-run here;
the reference renders need the `refs` shell and network).
**M8 closed (2026-12-21).** Exit criteria met: the `tests/mermaid/` corpus is reviewed against mermaid-cli
references, the 50-node flowchart lays out in ≤ 5 ms (109.2 µs), fuzzing is clean (including the new gantt
magnitude seeds), and unsupported types fall back to source.

## M9: Polish and packaging
- [x] Config file `~/.config/mdr/config` (same syntax as `:set` lines) + keymap overrides.
      *Done 2026-12-22, ADR-089: 64 KiB config, `:set` lines + `map`/`unmap`, limits and tests green; golden 150/150, bench within budget, ReleaseSmall 2 938 128 B (97 % of 3 MB).*
- [x] Viewport-first layout for documents ≥ 1 MB (estimated heights, refined in the background).
      *Done 2026-12-22, ADR-090: `Document.layoutViewport`/`layoutViewportReusing` estimate off-screen top-level heights and lay out the focus viewport; `Document.refine` + `Session.refineWindow` lay out 64-block background slices with scroll anchoring and caret remapping; `compactTexts` keeps `texts` in document order. 266/266 tests, golden 150/150 (0 updated), bench within budget, ReleaseSmall 2 955 728 B (98 % of 3 MB); 1.1 MB doc first frame ReleaseFast 5.51 ms (layout+warm 5.01 ms).*
- [x] Nix package (flake output) with a wrapper that sets the grammar dir; desktop entry; `mdr --version`.
      *Done 2026-12-22, ADR-091: `packages.x86_64-linux.default`/`mdr` (+ `checks`), ReleaseSmall baseline, offline pre-fetched Zig deps in `$ZIG_LOCAL_PKG_DIR`, SDL3/libdecor trimmed (closure 139.2 MiB vs 957 MiB), wrapper sets `MDR_GRAMMAR_DIR` + dlopen libs, desktop entry + SVG icon, install check on `mdr --version`; `mdr --version` prints 0.1.0 from `build.zig.zon`. `nix build`/`nix flake check` pass, packaged `--render-png` writes a valid PNG, tests/goldens/bench green, ReleaseSmall 2 956 336 B.*
- [x] Finish DESIGN §18 (known differences from GitHub).
      *Done 2026-12-22: §18 rewritten as the complete v0.1.0 list (M2–M9: bridge/HTML/images/math/highlighting, interaction/links/copy, Mermaid, viewport-first layout and hard caps), stale M2-era notes and M5 "wait" statements removed; header status, §12 display math and §13 Mermaid fallback wording aligned; corpus note updated. Tests 99/99 steps, goldens 150/150 (0 updated), bench within budget, ReleaseSmall 2 956 336 B.*
- [x] Close high-value §18 gaps (code-block wrapping, root-relative images, image alt in `y`, remote-image
      ETag/Last-Modified revalidation, nested footnote-list inline blocks, unsupported-Mermaid status note).
      *Done 2026-12-22, ADR-092: `:set wrap` soft-wraps code blocks and invalidates memo reuse; `/images/x.png`
      resolves against the repository root; `y` copies reserved-image alt text; conditional GET revalidates cached
      remote images (304/200/offline fallback); tight footnote items lay nested lists inline on their last-line
      baseline (matching Chromium boxes); fallback Mermaid sources show a status-line note. Tests green, goldens
      150/150 (0 updated), bench within every budget, ReleaseSmall 2 967 408 B (98 % of 3 MB).*

**M9 closed (2026-12-22).** All four tasks are done: the config file and keymap overrides (ADR-089), viewport-first layout for documents ≥ 1 MiB (ADR-090), the Nix package with wrapper, desktop entry and `mdr --version` (ADR-091), and the finished DESIGN §18 known-differences list (tests 99/99 steps, goldens 150/150, bench within every budget, ReleaseSmall 2 956 336 B).

## Post-M9 features
- [x] Feature 5: TOML config (`~/.config/mdr/config.toml`) with custom themes, custom keymaps, custom fonts and page layout (FEATURES.md #5).
      *Done 2026-12-23, ADR-095: replaces ADR-089's Vim-line `mdr/config` (path/syntax superseded; keymap semantics retained). A bounded TOML-subset parser (`src/vim/toml.zig`) feeds a fixed-size typed `Config` (`src/vim/config.zig`): root `theme`/`zoom`/`remote_images`/`wrap`, `[layout]` max/min width, padding and narrow threshold, `[fonts]` body/mono/emoji/math family stacks, `[keymap]` normal-mode mappings, and named `[themes.<name>.light|dark]` (+ `.syntax`/`.diagram`) overrides for all 116 `Paint` tokens (strict hex, built-in inheritance, missing-variant mirroring). `src/app/default_config.zig` generates the full active snapshot atomically (`--write-config [--force]`; windowed startup auto-creates a missing file with 0700 dirs and never overwrites); legacy `mdr/config` is never parsed (one deprecation warning). Loaded once at windowed startup/`--daemon`; headless `--render-png` and `--first-frame-and-exit` skip it. Limits: 64 KiB file / 1 KiB line, 8 table segments, 8 themes, 256 overrides/variant, 32 B theme names, 16 families × 128 B, keymap 64/4/32, layout 200–16 384 / 64–16 384 / 0–4 096 / 0–16 384 px. Runtime `:set bg=|zoom=|remoteimages=|wrap` unchanged; `--theme` still wins for the startup mode. Docs: DESIGN ADR-095 and §3/§5/§6/§9/§10; Configuration/Troubleshooting/Limits/Usage/Installation/Home/Architecture/Keybindings wiki pages; zig-0.17 atomic-write API notes.*
      *Evidence (2026-12-23): Debug build ok; `zig build test` 99/99 steps (727/727 tests); `zig build golden` 150/150 (0 updated); `zig build bench` within every budget (cold start 55.0 ms, open 3.8 ms, edit-to-photon p50 3.76 / p99 4.27 ms, inline math p50 3.52 / p99 3.91 ms, 4K frame CPU p99 ≤ 0.94 ms with 0 frame allocations); ReleaseSmall stripped 3 047 312 B (2.91 MiB, 101 % of the 3 MB soft target, +47 312 B). CLI smoke in a temp `XDG_CONFIG_HOME`: `--write-config` created `mdr/config.toml` (exit 0), a second call exited 1 preserving bytes, `--write-config --force` exited 0 and rewrote identical bytes (7 475 B), headless `--render-png --width 900 tests/fixtures/m2-blocks.md` skipped config and wrote a 42 483 B PNG, and `--write-config --version` exited 2 with usage.*
- [x] Feature 4: Nix package from a GitHub release source tarball, typed config options/modules and `MDR_CONFIG` (FEATURES.md #4).
      *Done 2026-12-24, ADR-096: `nix/package.nix` (callable from a release tarball via `fetchFromGitHub` + `pkgs.callPackage`, `source ? ../.`, `settings` override with `MDR_CONFIG` wrapper), `nix/config.nix` (full ADR-095 settings schema validation + deterministic minimal bounded-TOML renderer), `nix/tokens.nix` (116 names), `nix/test-config.nix`; flake outputs `nixosModules.default` (install-only) and `homeManagerModules.default` (`programs.mdr.{enable,package,settings,configFile}`, `mkOutOfStoreSymlink`, mutual-exclusion assertions); `MDR_CONFIG` (non-empty absolute) precedence over XDG/HOME, explicit path skips auto-generation and `--write-config` targets the effective path; no `--config` flag; headless renders still skip config. Flake checks: `mdr-config`, `mdr-config-eval`, `mdr-config-tokens`, `mdr-modules-eval`. Release `v0.1.0` published; `v0.1.1` fixes the Home Manager helper spelling (`mkOutOfStoreSymlink`), and `v0.1.2` adds dbus to the wrapper runtime libraries for system theme detection. Docs include the release `fetchFromGitHub` flow. `zig build test` green (new ConfigPath/loadConfig/fixture tests), `zig build golden` 150/150 (0 updated), `zig build bench` within every budget (cold start 59.9 ms, open 3.2 ms, edit-to-photon p50 3.60 / p99 4.02 ms, inline math p50 3.46 / p99 3.89 ms, 0 frame allocations), `nix build .#mdr` and `nix flake check` pass. ReleaseSmall stripped 3 047 712 B (2.91 MiB, 101 % of the 3 MB soft target, +400 B over Feature 5; `zig build size` flags the soft target).*

- [x] Frontmatter nested YAML pretty-printing and multi-line value cells (ADR-100, 2026-12-27).
      *Done: bounded flow/block YAML tree parser + canonical pretty-printer in `src/md/frontmatter.zig`, quote stripping, new limits `frontmatter_depth_max` 16 / `frontmatter_nodes_max` 1024 / `frontmatter_output_bytes_max` 256 KiB; `src/md/bridge.zig` emits `.text`/`.hard_break` runs for multi-line cells; `inline.Style.preserve_spaces` keeps indentation in rendering and `y`; tests/goldens/bench/nvim-test green, ReleaseSmall 3 135 872 B.*

## Later (not scheduled)
Write-back interactions (toggle a task checkbox at its sourcepos: through nvim when attached, otherwise a file
write) · bidi/RTL · macOS port · animated GIF · WebP/AVIF · ```` ```geojson ````/```` ```stl ```` · a pure-Zig GFM
parser replacing cmark-gfm.
