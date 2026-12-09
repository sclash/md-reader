# mdr: Roadmap

Work top to bottom. Tick a box only when the task meets the Definition of Done in `../AGENTS.md`.
Each milestone ends with **exit criteria** that someone can check. A milestone is closed only when all of them hold.

**Next up:** M4 task 7, the last of M4: marks, the `gO` outline, zoom, `za` and the theme toggle key (DESIGN §17; `<leader>t` is bound since M2, re-home it), then the M4 exit checklist. Task 6b is done (ADR-064): external links go to `xdg-open` behind the `http`/`https`/`mailto` allow-list — any other scheme, and a network-path `//host/x`, is refused on the status line — and so do other local files (the 6a path rules, then a symlink-resolved absolute path; directories and runnable files, any exec bit or `.desktop`, are refused per §17 `local_files`). `platform/xdg_open.zig` finds `xdg-open` on `PATH` once at startup and runs it by double `fork`/`execve` from fixed buffers (no allocation in input handling, no shell, `setsid`, mdr's fds closed with `close_range`, the middle child reaped with `waitpid`, the grandchild reparented); `links.scheme`/`allowedScheme`/`fileProblem` are pure and tested, and `hints.Effect.open_uri`/`open_file` replace `not_yet_open` with six status-line notes. Live check with a fake `xdg-open` first on `PATH` (Hyprland): `ff` on a link opened exactly the URL, `MAILTO:`/`HTTPS:` arrived lowercased, every refusal never reached the handler, the handler had only fds 0–2, mdr no children, no zombies. Task 6a is done (ADR-063): `app/jumplist.zig` (Vim's rules, a test each), `FrameState.jump_marks/jump_steps/landing64/landJump`, `View.jumps`, `Session.resolveJumps/jumpAt/markJump/landPendingJump/followLink/switchTo`, `Window.pending_jump`, `app/links.zig` (`split`, `join`, `repoRoot`). Live checks: the scratch helper as for 5d-2a, a fixture dir with an empty `.git/` for the root rule; re-read the window's geometry after every restart before `grim` (a stale one captures other windows). Task 5d-2b is done (ADR-062): `app/routing.zig` (Vim's `:drop` over every window's tabs, a test per case), `Session.route/routedTab` in `onRequest` (OPEN and FOCUS), `new_window` via `WindowRequest.open_doc` + `openRequestedWindow` after `onWake` (no sender yet: unit-tested only), `closeRequested(…, daemon)` + `hideWindow` (`sdl.Window.hide`). Live checks: the scratch helper as for 5d-2a (`hand` a file into the daemon, `q` per window, `hand` again: the same window address comes back). Task 5d-2a is done (ADR-061): `app/windows.zig` (`Table`: slots, SDL IDs, focus order), `Window` in app.zig (the window-scoped parts, reserved for all 16 slots at startup), `Session.viewIn(win)` selects a window's lane before any layout read, `runWindow` draws/dispatches/runs commands per window, `shareSearchAndMode`, `:win` via `requestWindow` + `openWindowFor` (path resolved first in the asking window), `DocumentView.convertScroll` + `docs.Place.lane` + `convertArrived` (a scroll moving between lanes), `releaseUnused` (a lane's layouts of documents the window no longer shows), `closeWindow`/`closeEveryWindow` (`runWindow` owns every window, the first included). Live checks: the scratch helper as for 5c, but give mdr an absolute `WAYLAND_DISPLAY=/run/user/1000/wayland-1` when it gets its own `XDG_RUNTIME_DIR` (else SDL falls back to XWayland, where titles don't update); send `=` as `equal`; `hyprctl clients -j` lists the windows (address, title, size, focus); while hyprlock runs, check through the log and titles, not screenshots. Task 5d-1 is done (ADR-060): layout lanes in `document_view.zig` (`Generation.parked/sizeLane/laneDocument`, `DocumentView.selectLane/releaseLane/laneStateOf/LaneScroll`). Per-window state is `FrameState` (its `tabs`) plus the window-scoped parts of `Session` (`status_line`, `tab_bar`, `listing`, hints): split them out first; a second window at another width needs a layout per width (ADR-058's known limit). Task 5c is done (ADR-059): `app/tabs.zig` (`Tabs`: the active view in `FrameState.view`, the others parked; Vim's `gotoIndex`/`stepIndex`/`afterClose`), `FrameState.ViewRequest` (renamed from `BufferRequest`; tab steps and closes add up), `Session.leaveView/enteredView/gotoTab/newTab/closeTab`, `DocumentView.showNextAll` (every view of a document anchored), the tab bar (`style/layout/render/app` `tab_bar.zig`, `Viewport.top_px`). Live checks: the scratch helper as for 5b (`type ':tabnew x.md\n'`, `keys "{key='g'},{mods='SHIFT',key='t'}"`), crops of the top 24 px; check the process with its pid file, not `pgrep -f` (it matches the helper's own command line). Task 5b is done (ADR-058): `app/docs.zig` (`Buffers`: Vim's numbers, paths, LRU eviction, `:b` matching; `Doc` with its `Place`; `Message`), `FrameState.View` + `BufferRequest`, `Session.table/openDoc/showWhenLoaded/showDoc/runBufferCommand/openListing`, the atlas epoch, dirty rects and layout serials moved to `TextSystem` (unique across documents), `:ls` rows (`layout.status.Listing`, `status_draw.drawListing`, mono). Live checks: the scratch helper's `type` step maps text to `send_shortcut`s (`:` = SHIFT+semicolon), its own `XDG_RUNTIME_DIR` so a second `mdr` hands off to it, crops with imagemagick. Cold start: compare A/B against a HEAD worktree when the bench row looks off (load noise: 67.8 ms in the bench, 48.2 vs 48.5 A/B). Task 5a is done (ADR-057): `style/status.zig`, `layout/status.zig`, `render/status_draw.zig`, `app/status.zig` (`compose`, `position`, `Line`), `FrameState.viewSize()`, `Viewport.status`; the title is "mdr — <file name>"; the frame bench composes and re-shapes the row every frame. Live checks: the scratch helper drives keys with `hl.dsp.send_shortcut` and crops the bottom 30 px of a `grim` shot. Task 4b is done (ADR-056): `layout/selection.zig` (`Range`, charwise inclusive, linewise whole rendered lines, a table row whole), `layout/yank.zig` (`renderedText`: Chrome's `selection.toString()` as innerText's required line breaks walked over the IR, `Run.generated` brackets and U+FFFC left out, the hidden "Footnotes" heading; `sourceSpan`: whole source lines, min..max), `Text.box`, `Caret.anchor/visual`, `Session.yankSelection/publishPrimary` (primary follows the selection once a frame), `block_draw.Highlights.selection`; references `tests/reference/*.yank.txt` from `tools/chrome-yank.sh` (all 10 fixtures equal byte for byte). Live checks: a scratch script (not in `tools/`) around `hyprctl eval` + `hl.dsp.send_shortcut` + `grim` + `wl-paste [-p]` (save and restore the user's clipboard and primary). Task 4a is done (ADR-055): `layout/caret.zig`, `app/caret.zig`, `FrameState.caret_events` resolved by `Session.resolveCaret`. Task 3b is done (ADR-054): `app/hscroll.zig` (offsets per `Clip`, carried like scroll anchoring), `scroll` hint targets, `block_draw.Scrolls` + the overlay thumb, `FrameState.animating`; live checks as for 3a (`f`, a label, then `l`/`$`). Follow-ups logged in ADR-054: horizontal reveal of search matches in a scrolled-out region, mouse wheel. Task 3a is done (ADR-053): `vim/hint_labels.zig`, `layout/hints.zig` (targets from `Fragment.key`, rebased on memo copies), `app/hints.zig`, `render/hint_draw.zig` (new `gradient`/`shadow` quad kinds), `sdl.setClipboard`; live checks as below (`f`, then label keys; `wl-paste` reads the yank). Task 2b is done (ADR-052): `Document.chars` keeps each `Text`'s rendered bytes (`textBytes`; task 4's `y` reads them too), `layout/search.zig` + `app/search.zig`; live checks with `hl.dsp.send_shortcut` + `grim`, the title read via `hyprctl clients -j`. Open: one unreproduced bench panic in the paced CJK row ("frame didn't fit the atlas", 1 in ≈ 12 runs, not search-related; see the 4096² mask-page item). Tasks 1 (ADR-050) and 2a (ADR-051) are done: `vim/machine.zig` parses all of §9, `FrameState.run` executes the viewport commands; `app/navigate.zig`, `app/smooth_scroll.zig`. Live keys on Hyprland: `hyprctl eval` + `hl.dsp.send_shortcut` (Shift+`=` types `+`: send `equal` bare for `=`). M3 is closed (review fixes, ADR-049; follow-ups (c)–(g) in the M3 review item). Reading `zig build test` output: `failed command: …/app` above a test's stderr is only the header of a
passing step's stderr dump (the `app` tests log a deliberate `[view] (warn)`); the Build Summary line is the verdict. 6b-1 is done (ADR-044): incremental reparse, parse 0.30 ms live. Task 6 is done (ADR-043): every version carries an `app/edit_trace.zig` stamp
from request to frame; `MDR_TRACE=1` waits for the GPU and prints one `trace:` line per shown version; `zig build bench`
runs `tools/bench_live.zig` against a real `mdr --daemon` (offscreen; `-Dbench-window` adds a window): open in running
instance 7.7 ms (enforced, 30), edit-to-photon reported OVER but not enforced until 6b (flip `photon_enforced`). Where
the time goes (window): parse 5.5 ms (cmark 2.4 + bridge/passes 2.7) and the memo layout 1.6 ms, of which 1.38 is copying
the 738 unchanged blocks (0.37 ms warm in the micro-bench). Seen this session: the windowed cold start was over budget on
the unchanged code too (median 105 ms, min 73; desktop state?), and one `app` test failure that 25 reruns didn't
reproduce (as in task 5). Task 5 is done (ADR-042): nvim
streams BUFFER/CURSOR through `editors/nvim` (`require("mdr").setup{}`; `auto` follows BufEnter), the text goes through
per-path incoming slots (`app/incoming.zig`), the buffer wins until CLOSE or a disconnect, `:w` costs no parse (hash
match), and cursor sync is `app/cursor_sync.zig`. `zig build nvim-test` checks the plugin headless; a live check drives
a headless `nvim --listen` (socket path ≤ 107 bytes: use `$XDG_RUNTIME_DIR`, not the scratchpad) with `--remote-send`.
Task 4 is done (ADR-041): `mdr file.md` hands off to the
running instance (an `flock` on `mdr.lock` decides who serves; OPEN replaces the shown document until M4), `mdr --daemon`
waits warm with a hidden window, `app/ipc_frame.zig` is the fuzzed v1 frame parser, `app/ipc.zig` the claim + server
thread. Test a hand-off live with `WAYLAND_DISPLAY=wayland-1 XDG_RUNTIME_DIR=/run/user/1000` exported (the Bash env
lacks both). M3 tasks 1 (workers, rings, coalescing scheduler, `:e`, ADR-038), 2 (inotify watcher, ADR-039) and 3
(layout memo, scroll anchoring, last good layout, 1/64 px scroll, ADR-040) are done: a save reparses on a worker, the UI re-lays out only the
changed blocks before swapping (0.34 ms at 200 KB for one paragraph), and the view stays on what it showed. Not anchored
yet: a resize (the same IR, laid out in place) keeps `scroll_64` as is. M2 is closed (review fixes, ADR-037).
Follow-ups (1) fallback advances (ADR-033), (2) inline code baseline (ADR-034), (3) run fallback reuse (ADR-035) and
(4) `del code`'s lines (ADR-036) are done. Which face Chromium draws a string with: `CSS.getPlatformFontsForNode` over `chromium --headless=new
--remote-debugging-pipe` (fds 3/4, NUL-separated JSON; a stdlib Python client is enough, ADR-035). Tasks 5 (5a–5f), runtime theme switching, the spec structure tests
(ADR-032) and the side-by-side review (`zig build gh-compare`) are done. The check loop for every sub-task: write a fixture, `tools/chrome-boxes.sh --scale S --width
900·S fixture.md > tests/reference/<name>@Sx.boxes` (inside `nix develop`; after editing a fixture, refresh its cached
GitHub HTML first: `tools/gh-reference.sh --refresh fixture.md > /dev/null`), add its name to `build.zig`'s fixture list
and a one-line `expectFixture` test in `src/layout/layout_test.zig`, `zig build layout-dump` to diff by hand, then
goldens and a pixel diff against a Chromium screenshot of `tools/gh-reference.sh`'s page. Blink's source: `curl
https://chromium.googlesource.com/chromium/src/+/main/<path>?format=TEXT | base64 -d`. Per-glyph advances in Chromium:
a page that measures 10 and 20 repeats of a letter (`chromium --headless=new --dump-dom`, ADR-031). Still open: a nested bullet list in a
footnote's tight item (§18); headless renders stop at
16 384 px (tiling); M3 items (CJK first-scroll rasterisation, FIFO document path). Live checks on Hyprland: send keys to one window with
`hl.dispatch(hl.dsp.send_shortcut({mods='SHIFT', key='semicolon', window='address:0x…'}))` (it can type `:`, unlike wtype).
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
- [ ] Links (split 6a/6b, the user's choice):
  - [x] 6a: anchors + Vim's jumplist (`C-o` `C-i`, §17 `jumplist`), local `.md` (same view / `F` new tab, `#frag`,
        `/` from the git root, §17 `root_links`) (ADR-063).
  - [x] 6b: external links via xdg-open behind a scheme allow-list (`http`, `https`, `mailto`; others, and a
        network-path `//host/x`, refused with a message): the IR classes every scheme, `file:` and `javascript:`
        included, as external (ADR-037); other local files too, runnable ones refused (§17 `local_files`).
        ADR-064: `platform/xdg_open.zig` (startup `PATH` lookup, double `fork`/`execve`, no shell, fds closed, the
        middle child reaped), the scheme and file rules pure in `app/links.zig`, `Session.openUri`/`openFile`, six
        status-line notes.
- [ ] 7: Marks, `gO` outline, zoom, `za`, theme toggle key (DESIGN §17; `<leader>t` is bound since M2, re-home it).

**Exit:** Machine tests green · input handling does zero allocations (asserted) · manual checklist passes: open 3 docs
in tabs and 2 windows, follow links in both directions, select a paragraph across lines and paste it elsewhere,
search wraps around, theme toggle cycles through all three modes.

## M5: Images and the HTML subset
- [ ] Image workers: stb_image decode, texture upload, decoded/texture LRU caches, reserved boxes, placeholders.
- [ ] **SVG spike** → write ADR-013 (lunasvg built with `zig c++` vs plutosvg; shields.io badge corpus must render
      its text).
- [ ] Remote fetch (std.http.Client, CA bundle, caps, timeouts, disk cache), `:set remoteimages`.
- [ ] HTML tokenizer + allowlist → IR (`img`, theme-aware `picture/source`, `details/summary`, `p/div align`, `kbd`,
      `sup/sub`, `br`, HTML tables). Fuzz it. Layout for `kbd` (11 px mono, 4 px padding, 1 px border + inset shadow,
      `vertical-align: middle`) and `sub` (75 %, 0.25em down, `line-height: 0`) moved here from M2 task 5b: a span
      style each on 5b's inline-box mechanism (ADR-027), checked against Chromium like `m2-inline.md`.
- [ ] `#gh-dark-mode-only` / `#gh-light-mode-only`. Watch local images for changes.

**Exit:** a corpus of ~30 real READMEs renders with no missing supported content · fuzzing is clean · M3 budgets
still hold with images present.

## M6: Syntax highlighting
- [ ] Vendor the tree-sitter runtime with a bounded allocator. Grammar discovery + ABI check (§11).
- [ ] highlights.scm → capture → prettylights mapping (light/dark). `diff` line backgrounds. Alias table.
- [ ] Highlighting on workers, cached by (lang, hash). Dev shell provides grammars for the tests.

**Exit:** goldens for zig, c, rust, python, javascript, typescript, bash, json, yaml, toml, lua, go and diff are
reviewed against GitHub · a missing grammar degrades to plain monospace · binary size budget still met.

## M7: Math
- [ ] **7a:** tokenizer, parser, atoms, Appendix-G layout with `hb_ot_math_*`, inline + display integration,
      error rendering, box-tree snapshots, fuzzing.
- [ ] **7b:** environments and extras (DESIGN §12).

**Exit:** the `tests/fixtures/math.md` gallery is reviewed against the GitHub reference · fuzzing is clean ·
editing inline math stays within the edit-to-photon budget.

## M8: Mermaid
- [ ] **8a:** Scene infrastructure + flowchart parser + layered layout (dagre port, §13 steps 1–7) + themes.
- [ ] **8b:** sequence + pie.
- [ ] **8c:** class, state (v2), ER.
- [ ] **8d:** gantt, subgraphs (compound layout), wider `classDef`/`style` coverage.
- [ ] Diagram pan/zoom mode (from hint mode).

**Exit (per sub-milestone):** the `tests/mermaid/` corpus is reviewed against mermaid-cli references · a 50-node
flowchart lays out in ≤ 5 ms · fuzzing is clean · unsupported types fall back to source.

## M9: Polish and packaging
- [ ] Config file `~/.config/mdr/config` (same syntax as `:set` lines) + keymap overrides.
- [ ] Viewport-first layout for documents ≥ 1 MB (estimated heights, refined in the background).
- [ ] Nix package (flake output) with a wrapper that sets the grammar dir; desktop entry; `mdr --version`.
- [ ] Finish DESIGN §18 (known differences from GitHub).

## Later (not scheduled)
Write-back interactions (toggle a task checkbox at its sourcepos: through nvim when attached, otherwise a file
write) · bidi/RTL · macOS port · animated GIF · WebP/AVIF · ```` ```geojson ````/```` ```stl ```` · a pure-Zig GFM
parser replacing cmark-gfm.
