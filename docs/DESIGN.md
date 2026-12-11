# mdr: Design

Status: agreed design; M0 (foundation) is being implemented. Build order is in `ROADMAP.md`. Agent rules are in `../AGENTS.md`.
Numbers marked *(verify)* come from memory or estimates. Confirm them against the source or by measurement
when you implement, then remove the marker.

---

## 0. Scope

**Goals (v1).** A read-only viewer that renders GitHub-flavoured Markdown to look like github.com / Gist:
CommonMark + GFM (tables, task lists, strikethrough, autolinks, footnotes), GitHub alerts, emoji shortcodes,
heading anchors, syntax-highlighted code, LaTeX math, Mermaid (core types), images (local, remote, SVG),
and GitHub's allowlisted inline HTML. It updates live while you edit, is driven entirely by vim keys,
holds many documents at once, and has dark/light/system themes.

**Non-goals (v1).** Editing. Bidi/RTL layout. Printing/export. macOS/Windows builds (the design stays portable).
GitHub repo context (`#123`, `@user`, commit SHAs). GeoJSON/TopoJSON/STL blocks. Mermaid types outside the core set
(rendered as source with a note). Animated GIF (first frame only). WebP/AVIF (placeholder). CSS in documents.

---

## 1. Architecture decision records (ADRs)

Change a decision by adding a new ADR that supersedes the old one. Never edit history silently.

| # | Decision | Why | Consequences |
|---|---|---|---|
| 001 | Own layout + GPU renderer, no webview | max speed, small binary, full control | we own text layout, selection, tables. Fidelity is measured against GitHub reference renders |
| 002 | Zig 0.17.1 | small binaries, explicit allocators, C interop | the std API changes between releases → `docs/zig-0.17.md` is mandatory reading. Pin the version in the flake |
| 003 | Vendored `cmark-gfm` → our flat IR | it is GitHub's own parser, so parsing matches from day one | C AST lives only inside `src/md/cmark.zig`. A pure-Zig parser can replace it later without touching layout |
| 004 | SDL3 + SDL_GPU (Vulkan) | windows, input, clipboard, HiDPI, system theme, one GPU API that also covers macOS later | SPIR-V shaders built with `glslang`. Headless rendering through lavapipe |
| 005 | fontconfig + HarfBuzz + FreeType + libunibreak, dynamically linked | standard on Linux, high quality, `hb_ot_math_*` for math | system dependencies. Their internal mallocs are an accepted, flagged exception |
| 006 | Single-instance process, tabs and OS windows | instant open of a second doc, shared GPU device and caches | IPC socket doubles as the single-instance lock |
| 007 | inotify + Unix-socket IPC + Neovim plugin | works with any editor on save, and with nvim per keystroke + cursor sync | wire protocol v1 (§8) |
| 008 | Own TeX math engine in Zig | pure Zig; emits glyphs + rules into the text pipeline | ~4–6k LOC, M7 |
| 009 | Mermaid core types in Zig + port of dagre's layered layout | same algorithm Mermaid uses → looks like GitHub | M8, broken into stages. Other types fall back to source |
| 010 | tree-sitter runtime vendored, grammars loaded at runtime | tiny binary, any language | **documented lazy-init exception**: a grammar loads on the first block of its language |
| 011 | Remote images fetched by default | badges and screenshots look like GitHub | bounded pool, caps, disk cache, `:set remoteimages=off` |
| 012 | Bounded arenas on reserved virtual memory | static-allocation discipline with variable document sizes | address space reserved at startup, physical pages committed on touch, hard cap |
| 013 | **SVG rendering: vendored lunasvg 3.5.0, built with `zig c++`** (M5 task 2, settles the TBD; integrated in ADR-071) | plutosvg 0.0.8 cannot draw a shield: its element table has no `<text>`, `<tspan>` or `<style>`, so it renders the five flat-colour badges' fills with 0 white text pixels. lunasvg 3.5.0 renders all 9 badges in `tests/fixtures/svg/`: intrinsic sizes exact, flat fills within 1/255 of Chromium, and (with the blurred shadow copies removed on both sides) text differs from Chromium 158 headless in 2.8–4.8 % of pixels at 4× and 9.1–11.8 % at 1×, max channel delta 35–64. `stars` is 11.3 %/22.3 % because its nested `data:image/svg+xml` icon is blank. lunasvg is MIT (the bundled plutovg rasteriser is FreeType-derived, FTL.TXT included), C++17, mutex-locks its font/glyph caches, and costs 616 KB stripped over a C++ stub (lunasvg + bundled plutovg + Zig's static libc++; projected ≈ 2.0 MB of the 3 MB budget); plutosvg is 202 KB but cannot render text. Cold build ≈ 25 s vs 9 s | Vendor the 3.5.0 tarball (`N-V-__8AALTnFAB93VPkBtGKCE69YdGkTIrugOr7GYqsTi4U`); build with `zig c++ -std=c++17 -fno-exceptions -fno-rtti`, `LUNASVG_BUILD_STATIC`, `LUNASVG_DISABLE_LOAD_SYSTEM_FONTS` and Zig's libc++ (`link_libcpp`), never nixpkgs' libstdc++ build. translate-c is C-only: `src/c/lunasvg_shim.{h,cpp}` will be the C ABI and the only C++ file; `src/image/svg.zig` will own it. Register the SVG face once at init, before workers start: `MDR_SVG_FONT` (the dev shell pins DejaVu Sans outside the text stack's fontconfig set), else fontconfig's DejaVu Sans, else the body face. Guards (ADR-013 pre-scan): ≤ 4 MiB encoded, XML depth ≤ 256, elements ≤ 65 536, text ≤ 16 Ki characters (the glyph cache has no eviction), `<use>` chain depth ≤ 8 or a cycle, and render area ≤ `image_pixels_max` (lunasvg allocates w×h×4 itself). Known differences (§18): filters are unsupported (shields' `filter="url(#blur)"` shadow copies will be dropped in the pre-pass), nested `data:image/svg+xml` icons stay blank (pre-inline follow-up), colour emoji need a monochrome face |
| 014 | Greedy line breaking (like browsers), not Knuth–Plass | match GitHub's look, cheaper | — |
| 015 | Each subsystem is a **named Zig module** with explicit imports in `build.zig` (M0) | the compiler enforces the dependency direction: data plane can't import `app`, and only `platform` (or the one wrapper module) can import a `c_*` translate-c module | one test binary per module root (each module's tests compile against only its own imports). Adding a subsystem means adding a module + its imports + a test root in `build.zig` |
| 016 | At startup, **narrow the Vulkan loader to the boot GPU's drivers** (`VK_LOADER_DRIVERS_SELECT` from `/sys/class/drm/card*/device/{boot_vga,vendor}`) unless the user set `VK_DRIVER_FILES`, `VK_ICD_FILENAMES` or `VK_LOADER_DRIVERS_SELECT` (M0) | NixOS's Mesa installs 13 Vulkan drivers, and the loader scans all of them on each of the ~10 loader calls inside `SDL_CreateGPUDevice`: 83–92 ms against 27–35 ms with Intel's two (i5-1035G1, ReleaseFast, 5 runs). That alone broke the 100 ms cold-start budget | `platform/vulkan_drivers.zig`, runs before `SDL_Init` (setenv is not thread-safe). Reading sysfs costs 0.07–0.17 ms. If no device can be created with the narrowed set, mdr retries once with every driver. Hybrid laptops get the boot (integrated) GPU, which is what a reader wants |
| 017 | **PNG encoder in pure Zig** on `std.compress.flate` (zlib) + `std.hash.Crc32`, supersedes "vendored `stb_image_write`" (M0) | 0.17's std has a zlib compressor, so a ~70-line encoder needs no C, no translate-c module and no new dependency. The decoder for the same subset lets the golden diff read our PNGs | `render/png.zig`: 8-bit RGBA, filter 0, one IDAT. Costs 28 KB of binary (ReleaseSmall, measured). `stb_image` for *decoding* document images is still planned for M5 |
| 019 | **Fallback faces open on first use** (M1), the second documented lazy-init exception after ADR-010 | the fallback chain has 176 faces (a mapping and a parse each), and a Latin document needs none of them | `text/faces.zig`: the 10 primaries open at init and fail it if they can't. A fallback face that fails to open is logged once, remembered, and drawn with the body font (tofu) |
| 018 | **Amends ADR-016 and ADR-017 after the M0 review** (M0). ADR-016: also leave the loader alone when the user set `VK_ADD_DRIVER_FILES`, `VK_LOADER_DRIVERS_DISABLE`, `DRI_PRIME`, `MESA_VK_DEVICE_SELECT` or `__NV_PRIME_RENDER_OFFLOAD`; retry with all drivers only while mdr has one thread. ADR-017: the decoder takes arbitrary bytes | `DRI_PRIME=1` on Intel + AMD needs RADV, which `*intel*` would hide. `unsetenv` after `SDL_Init` could race with `getenv` in a thread SDL or a driver started. A CRC-valid header of 2³²−1 px overflowed the size computation, and std 0.17's zlib decoder never checks the Adler-32 | The retry reads `Threads:` from `/proc/self/status` (refusing if the read is cut off); with more than one thread it fails with an error naming `VK_LOADER_DRIVERS_SELECT='*'`. Measured with a glob that matches nothing: one thread, the retry works (90 ms device). Children spawned through `std.process` get the startup environment, so the narrowing never reaches them; don't spawn through libc or `SDL_OpenURL`. The decoder bounds sizes by the `render_png_*` limits and checks the Adler-32 and the end of the stream itself. User's choice: the checked retry |
| 020 | **Line-break opportunities follow Chrome** (M1), refining §5's "libunibreak break opportunities": Blink's ASCII pair table (generated from Chromium), a break after every run of spaces, Blink's minus-before-digit rule; libunibreak (UAX #14) only for pairs with a non-ASCII character or a control | GitHub is read in Chrome. Strict UAX #14 breaks after every `/`, so URLs and paths wrapped differently in 7 of 20 README paragraphs. User's choice over strict UAX #14 and a `/`-only patch | `src/text/ascii_breaks.zig` is generated by `tools/gen-ascii-breaks.sh` (dev-only, needs `chromium`; rerun when Chrome changes). A pure-ASCII paragraph never calls libunibreak. Firefox breaks closer to UAX #14; we follow Chrome |
| 021 | **Blend in sRGB-encoded space** (M1 task 5, user's choice), amends §5/§7's "linear-light blending": targets are UNORM (`SDR` swapchain, `R8G8B8A8_UNORM` offscreen), colours stay encoded end to end, the quad shader outputs premultiplied encoded values | measured against Chromium 158 on the same paragraph: linear blending drew 17–20 % less ink per line on white; encoded blending, which is how Chrome composites, is within +2–4 % on light and −3–4 % on dark. Deletes the shader's decode paths |
| 022 | **At a device scale ≤ 1, whole-pixel advances and positions, as Chrome on Linux** (M1 task 5, user's choice), refines ADR-014/§5: `lines.Positioning.forScale`; each glyph's advance is its nominal advance rounded (since ADR-031: its hinted advance) plus its kerning rounded on its own; 1 raster bin. Above 1×: fractional advances, 4 bins below 2× | measured: Chrome turns subpixel positioning on only above 1× ("supercalifragilisticexpialidocious" 247 px at 1×, 242.79 at 1.25×–2×). Fractional advances made 1× lines ~2 % narrower than GitHub-in-Chrome and moved breaks. The rule reproduces 8 of 9 measured words exactly (the 9th is an L–T kerning gap, §18) and the fixture's lines at 900 px |
| 023 | **cmark-gfm memory: arena through a thread-local `cmark_mem`, size-header realloc, `longjmp` on exhaustion** (M2 task 1) | `cmark_mem` carries no context pointer, and cmark never checks its allocator for failure (it writes through the calloc/realloc result). Measured expansion: 17.6× for the 57 KB README, up to 328× for pathological input (dense tables), so no reservation provably covers 32 MiB of the worst input | `src/md/cmark.zig`: the callbacks read a thread-local arena set for each allocating call; every block carries a 16 B size header (realloc gets no old size); free is a no-op. `parse` and `Iterator.init` call `setjmp` **in their own frame** (jumping into a wrapper frame that already returned is undefined behaviour — observed as garbage return values) and return `error.ArenaCapacity` when the arena exhausts: the explicit "document too complex" limit, `parse_arena_bytes` = 2 GiB. One-time extension registration allocates a few structs with the system allocator, before workers start. Tarball 0.29.0.gfm.14 pinned in `build.zig.zon`, compiled with zig cc; the renderers compile but the linker drops them |
| 024 | **Task-3 transforms split between the bridge and `passes.zig`; build-time gemoji table; generated Unicode slug tables** (M2 task 3, user's choice of the measured/recommended options) | Emoji splits one text run into several and the checkbox state exists only in the cmark tree (cmark eats `[ ]`), so both are emitted by the bridge as runs are appended (a post-pass would rebuild the SoA run list). Alerts, footnote resolution and slugs only read or narrow the IR → `src/md/passes.zig`, run at the end of `bridge.build`. Shortcodes: gemoji v4.1.0 pinned in `build.zig.zon`, turned into a packed sorted table by the host tool `tools/gen_gemoji.zig` at build time (comptime JSON parse rejected for build time; ≈ 42 KB). Slugs: exact GitHub `\\p{Word}` + simple lowercase from a checked-in generated `src/md/unicode_word.zig` (`tools/gen_unicode_word.zig`, Unicode 17; ≈ 9 KB) so `md` needs no C library. Both tables measured together at 53 KB in ReleaseSmall. |
| 025 | **Style = pinned github-markdown-css 5.9.0 + the GitHub.com overrides; hand-readable tables checked against the pin by tests** (M2 task 4, user's choice of the recommended options) | The npm stylesheet is a generated snapshot of GitHub's CSS. Chromium computed styles of the same GitHub HTML (≈ 140 properties, 2026-12-01) under the pin and under GitHub.com's live stylesheets (`primer`, `global`, `github`, in page order) differ in exactly 3 places: GitHub.com **underlines links** (`<html data-a11y-link-underlines="true">` is the default, also on Gist; the generator drops that attribute selector, so the pin's later `a { text-decoration: none }` wins), **hr is 1 px** (pin: `.25em`), and **`g-emoji` is 1.25em** (pin: 1em; GitHub wraps only VS16 emoji in `<g-emoji>`). Colours: 49 of 50 tokens per scheme equal GitHub.com's resolved values; the pin's `--color-prettylights-syntax-invalid-illegal-bg` refers to a `--bgColor-danger-muted` it never defines (GitHub.com: light `#ffebe9`, dark `#f851491a`). "GitHub's rendering is the spec" → GitHub.com wins those 4 | npm tarball pinned in `build.zig.zon`; `src/style/theme.zig` (50 colours × light/dark, `css_version`) and `src/style/metrics.zig` (CSS units: `_px`, `_em`, ratios; layout resolves them because the em base changes in footnotes and headings) are literals. Tests read the embedded pin (`src/style/pinned_css.zig`, test-only, so `mdr` doesn't grow) and fail naming every colour or declaration that differs, and also fail if an overridden pin value changes (the override may then be redundant). A pin bump = edit the URL/hash, fix what the tests name, re-check the 4 overrides against GitHub.com. `tools/gh-reference.sh` (M2 task 7) must apply the same overrides so references match GitHub.com |
| 026 | **Layout in Blink's LayoutUnits: Chrome's rounding at every display scale** (M2 task 5a, user's choice of the measured option), settles §6's "decide the rounding by measuring Chromium" | Measured with `tools/chrome-boxes.sh` (GitHub's HTML under the pinned CSS, Chromium 158) on `m2-blocks.md` at 1×, 1.25× and 2×: positions stay fractional in 1/64 *physical* px (page padding 56.25 px at 1.25×); a length truncates to 1/64 (h1's .3em padding at 2× = 19.1875, not 19.203125); a font size rounds to 1/64 and a unitless line height truncates size × ratio (h6 = 16.984375 px at 1× but 34 at 2×); border widths snap to whole device px (floor, ≥ 1); half-leading divides toward zero, then floors (h6 at 1×: −1 px, not −2); a text fragment's width rounds up. Whole-pixel rounding instead drifts ≈ 1.9 px by the end of that fixture at 1.25×, ≈ 0.25 px more per h3. Both cost the same integer ops | `src/layout/units.zig`, `lines.Strut` (half-leading), `lines.Line.width_64` (rounded up). Rect edges and glyph baselines round only when drawn (`render/block_draw.zig`, `text_draw.zig`), as Chrome snaps when painting. `layout_test.zig` checks our dump against Chromium's at the three scales: every box and every line's y, height and x equal to 1/64 px, widths within 1/8 px (kerning, §18). At 1× the dumps are identical |
| 027 | **Inline boxes follow Blink, measured at 1×, 1.25× and 2×; inline code keeps `white-space: break-spaces`; `g-emoji` uses the stock-desktop emoji alias; `kbd`/`sub` wait for M5** (M2 task 5b, the user picked the recommended option on the 3 design questions and asked Claude to write `decoration.zig`) | `tools/chrome-boxes.sh` (now dumping every `code`/`a`/`del`/`sup`/`g-emoji` fragment) and screenshot row scans on `m2-inline.md` showed rules ADR-026 didn't cover: each inline box has its own line box (Liberation Mono's descent makes a code line 25.390625 px at 1×); on Linux with subpixel positioning (scale > 1) a descent that rounds down borrows a pixel from the ascent (Blink's `AscentDescentWithHacks`: 5a's 2× baselines were 1 device px low), except in bitmap fonts, which also keep whole-pixel advances; glyphs are sized at FreeType's truncated 26.6 size (27.2 px → 27.1875) while line heights use the rounded size; every inline item ends on the 1/64 grid (rounded up); decorations take the decorating box's font (thickness max(1, size/10), drawn `trunc` rows; underline at baseline + round(3.2 px × scale); line-through at baseline − ascent/3 − thickness/2) and skip padding and `g-emoji`. GitHub's code is `break-spaces` (`two  spaces` is 98.875 px, not 90.875). GitHub's `g-emoji` names fonts the pinned fonts.conf lacked, so Chromium used Liberation Mono metrics (+0.5 px per emoji line at 1×); a stock desktop maps them to Noto Color Emoji. `kbd`/`sub` only come from inline HTML | `lines.Span` gains `box`, `shift_64`, `offset_64`, insets, `preserve_spaces`; `Line` gains its box (`top_64`, `height_64`), text extent (`x_64`) and area; `Run` gains its span, text extent and insets; `ContentArea`/`Strut` take the positioning; `units.glyphSize`; `FontSet.Face.bitmap` (fontconfig `outline`); `md/vs16.zig` + the `g_emoji` style bit; `layout/fragments.zig` (code backgrounds with a per-corner radius: `Instance.corners`, vertex attribute 6), `layout/decoration.zig`. flake.nix's fonts.conf gains three `<alias>` rules (Apple Color Emoji, Segoe UI Emoji, Segoe UI Symbol → Noto Color Emoji); mdr's own matching is unchanged. Known gaps in §18 |
| 028 | **List markers and task checkboxes as Blink paints them; vector paths drawn through the mask atlas by FreeType's rasteriser** (M2 task 5c; the user chose the mask atlas over a shader distance field, and asked Claude to write the marker text) | Measured in Chromium 158 first (box dumps now listing `input`, screenshot pixel scans at 1×, 1.25×, 2×, Blink's source read): bullets are shapes from integer formulas on the font's rounded ascent (`ListMarker::InlineMarginsForOutside`, `RelativeSymbolMarkerRect`, Linux's descent hack included), and the prediction hits every bullet pixel; text markers ("iv. ") end at the content edge; an outside marker aligns its baseline with the item's first line box, pushes taller-ascent content down (an `h6` by 4 px at 1×) and makes an empty item a line tall (`UnpositionedListMarker`). The checkbox is a native control (`NativeThemeBase::PaintCheckbox`), painted in CSS px on a zoomed canvas after `ThemePainter::SnapRectForPaint` rounds its origin and size apart and the unzoomed size truncates (16.25 px at 1.25× → 15 px). Its check mark is a stroked polyline: per-pixel coverage against Chromium's, max error 6 / 14 / 17 % at 1× / 1.25× / 2× for exact area (FreeType), 15 / 18 / 29 % for a shader distance field. The alert octicons of 5d are curve fills, which a distance field can't draw. Bullets stay in the quad shader: a disc's distance-field coverage is as close as exact area (mean 1–2 %) | `text/shapes.zig` (outlines), `ft.fillPolygon` (`FT_Outline_Get_Bitmap`, gray), `GlyphCache.getShape` (atlas face id `maxInt(u14)`, the subpixel offset in the glyph field): rasterised once per size, drawn as a mask glyph; 5d's octicons go the same way. `layout/marker.zig` (styles, text, `Symbol`), `lines.Span.atomic_advance_64` (an atomic inline: M5's images reuse it), `Rect.shape` + border, `style.theme.Controls` (Chrome's native colours, measured; outside the CSS drift test). Rect quads reach 1 px past their edges so fractional edges keep their fringe. Measured: warm README layout 2.20 ms vs 2.17 for 5b (best of 3, A/B), ReleaseSmall +10 000 B |
| 029 | **Code blocks clipped by scissor segments; alerts and footnotes laid out as GitHub's HTML nests them** (M2 task 5d; the user chose scissor segments, no scrollbar until M4, lists in footnotes deferred to 5e, and asked Claude to write `tabAdvance`) | Measured first: Chromium's boxes for `m2-code.md`, `m2-alerts.md`, `m2-footnotes.md` at 1×, 1.25×, 2×; on the 4K README bench, 41 scissored draws a frame and 64 B instances both cost nothing beyond noise, so the choice is exactness and reach: a scissor clips every primitive of every pipeline (M8's paths too) with no per-instance bytes, where CPU cutting is exact only for 1:1 glyphs and plain rects. Tabs follow Blink's `Font::TabWidth` (stops every 8 spaces from the line's start, half a space minimum) with the pen after a tab rounded up to 1/64 px: all 18 measured tab lines match. The alert title is weight 500, Noto Sans's Medium instance (title widths match only at 500). GitHub's body stack ends with the emoji families, which Blink tries before system fallback: a back-link `↩` is Noto Color Emoji (15 px at 12 px). GitHub's HTML wraps footnotes in `section.footnotes > ol > li` | `DrawList.setClip`/`finish` → `Frame.segments` → `SDL_SetGPUScissor` per segment (`limits.draw_segments_max` 1024); `layout.document.Clip` + `Text.clip` (padding box, scroll width for M4); `lines.Span.tab_size`; `fonts.Style.medium` (body only: mono 500 is mono regular), FaceMemo mask `u10` (emoji face after the body primary); `text/octicons.zig` (GitHub's paths parsed at compile time, arcs → cubics) + `ft.fillOutline` (curves, contours; replaces `fillPolygon`); `Box.alert_title`, `Shape.icon_*`, fragment `svg`; IR kind `footnotes` holding a synthetic ordered loose `list` (the footnote pass folds reference counts into its key); back-links from `ref_count` in `inline.assemble`; `line_breaks` keeps a hard break before spaces (an M1 bug). Measured: warm README layout 2.52 vs 2.38 ms for 5c (best of 3, A/B, inside 5c's own 2.36–2.80 spread), frame p99 ≤ 0.63 ms, 0 allocations, ReleaseSmall +18 800 B |
| 030 | **Tables as Blink's LayoutNG lays out GitHub's: auto column widths from measured min/max-content, collapsed borders halved, cells centred vertically; a footnote's bullet list as an inline-block** (M2 task 5e; the user asked Claude to write the distribution, and chose to fix 1× hinted advances in a separate task) | Measured first: Chromium's boxes for `m2-tables.md` at 1×, 1.25×, 2× (`chrome_boxes.js` now looks through `markdown-accessiblity-table`, `thead`, `tbody`), and Blink's `table_layout_utils.cc` / `table_borders.cc` / `length_utils.cc` read: a column's min/max is its widest cell's (text + padding + both half borders, each half `LayoutUnit / 2`, truncated); `<table>` is `display: block; width: max-content; max-width: 100%`, so its box is min(Σmax + frame, container) and the anonymous grid fits that, never below Σmin (it then overflows the box, which clips); between Σmin and Σmax each column gets min + (target − Σmin)·(max − min)/Σ(max − min) truncated to 1/64 px, the last column the remainder; at Σmax exactly the maxes; `vertical-align: middle` moves a cell's content by (row − cell)/2 truncated; `th` centred unless the column is aligned; min-content ignores `break-word`. `.footnotes ol ul` is `display: inline-block; padding-left: 1rem; margin-top: 1rem`: shrink-wrapped, its margins never collapse, and cmark-gfm's back-links sit on its last baseline, after the white space it keeps | `layout/table.zig` (`widths`, `distribute`), `Context.layoutTable`/`tableGrid`/`measureInline`, `lines.layoutWith(.{ .break_word = false })`, `lines.lineInlineSize`, `lines.alignLines` (`inline_.Style.text_align`), `Rect.clip` (a table's paint is clipped like its text: one scissored segment), arena scratch per column (`Sizes.columns`). Row backgrounds, then cell inline rects, then the grid lines (`border_default`: cell borders win the collapse over the rows' `border_muted`). Inline-block lists: `Context.layoutInlineBlock` (`maxContent` of lists, items and paragraphs) and `inline_.Style.leading_box`, an atomic span the list's margin box wide carrying its box around the last baseline (as 5c's checkbox). Result: `m2-tables` matches at 1.25× (every line) and 2× (one width 1/64 px, kerning); at 1× all differences are the hinted-advance gap (§18). Footnotes with the list match at 3 scales |
| 031 | **At a device scale ≤ 1 a glyph's advance before kerning is FreeType's light-hinted advance, cached per (face, pixel size, glyph); amends ADR-022** (M2 task 5f, the user's choice to split it from 5e and to accept its cold-start cost) | Chrome on Linux at 1× takes Skia's hinted advance (`FT_Load_Glyph(FT_LOAD_TARGET_LIGHT)`'s `advance.x`, whole px), not the rounded linear one. Chromium 158, Noto Sans 16 px: regular `O`, `Q` 13 px (rounded linear 12), SemiBold `t` 7 (6); `` ` `` 5, `a` 9, regular `t` 6 agree. HarfBuzz's advances and `FT_Get_Advance` are linear, and a sub-font asks its already-rounded parent, so neither helps. The space's hinted advance never differs from its rounded one (10 primaries, 8–48 px in ¼ px steps), so tabs keep it. Cost, A/B on the 57 KB README: warm 1× layout unchanged within noise (2.33–2.42 → 2.46–2.52 ms); a cold 1× layout misses 486 times (≈ 3 µs each, +1.5 ms), plus ≈ 5.3 ms the first time each face is hinted (FreeType's per-face setup, a bench row); cold start 47.7 → 52.6 ms of 100. Accepted: in M3's single instance only the first launch pays. Faces could be warmed on parallel threads (≤ 5.3 ms) if cold start ever nears its budget | `text/advance_cache.zig`: one open-addressing table of u64 slots (48-bit key, i16 px), ≤ half full, `limits.hinted_advances_max` = 8 192 entries (128 KiB); a full cache clears itself (every entry recomputes to the same value, so a clear never changes a layout). Filled on a miss during layout (lazy, documented here: the glyphs are those the document uses). `ft.Face.hintedAdvance`; `lines.Pipeline.advances`; a glyph FreeType can't load keeps its rounded linear advance, cached. Bitmap faces keep the rounded nominal advance at every scale. `m2-tables` is compared at 1× again |
| 032 | **Spec structure tests compare cmark-gfm's own HTML with the IR's, flattened; the IR gains `html_inline` runs and an `images` table** (M2 spec structure tests; the user picked the recommended option on all four questions and asked Claude to write `canonicalize`) | Measured first with a prototype over cmark-gfm's 728 spec examples (`spec.txt`, `extensions.txt`, `regression.txt` from the pinned tarball): 289 raw mismatches, most of them printer formatting; after flattening, 33 left (all inline raw HTML) plus 2 real losses. Found on the way: `![a ![b](u)](v)` panicked the bridge (a nested image reset the alt being collected), and an image in a link (`[![ci](badge.svg)](url)`, the README badge) lost the link: the run's one `link` field held the image source, so layout coloured it and hit-testing would have followed the image URL. Inline raw HTML was plain text, so `\<b>` and `<b>` gave the same IR | The oracle is the same tree, rendered by `cmark.Tree.renderHtml` (UNSAFE, no sourcepos; dropped from `mdr` by the linker); the spec files are only the input. `debug_html.zig` prints cmark's markup construct by construct (`cr()` rule, tight lists, `thead`/`tbody`/`align`, titles, `houdini_escape_href`, task inputs, footnote refs and back-links). `spec_test.canonicalize` turns `em`/`strong`/`del`/`code`/`a` into a style set written when it changes, because the IR keeps styles as bits (nesting order and `em` in `em` aren't representable and don't render differently); everything else stays verbatim. `RunKind.html_inline` (drawn as text until M5); `Run.link` = the enclosing link for every kind; `Doc.images` ({run, src}, 8 B per image, `imageSrc` by binary search: M5's loader walks it). Result: 728/728 examples and the bench README (alerts defused) match; a planted mutation (no strikethrough) fails 7 |
| 033 | **Faces Chrome reaches through system fallback sit on whole pixels at every scale; a whole-pixel advance is hinted for TrueType, rounded linear for CFF; CJK runs are shaped whole** (M2 fidelity follow-ups; the user chose the full rule, to accept `→`/`∑` as a reference artefact, and to log the run-fallback rule below) | Measured in Chromium 158 (pages timing 10 and 20 repeats of a glyph): a face outside GitHub's CSS stack for the text's family gets whole-pixel advances at 1.25× and 2× too (Hangul `다` 18 / 29 px, linear 18.4 / 29.44; named in CSS or with `geometricPrecision` it is fractional), and its GPOS kerning is rounded on its own (`キス` −30/1000 em: −1 px at 1.25× and 2×, 0 at 1×). It's not CFF that matters: TrueType fallback faces do it too. On 48 glyphs whose candidates differ, the whole-pixel advance is FreeType's light-hinted one in TrueType faces (17 of 19; the 2 others are variable-font glyphs whose named linear advance itself differs) and the linear advance rounded in CFF faces (19 of 19, at 1× as well: Noto Sans Symbols 2 `❀` 14 px, hinted 15), taken as FreeType computes `linearHoriAdvance` (a rounded 16.16 scale, so `∬`'s 23.5 is 23.49999 → 23). Skia rounds a non-subpixel font's glyph origin to a whole pixel. The itemizer cut every Han/kana character into a word of its own, so the 487 kerned kana pairs of Noto Sans CJK (1.6 %) never kerned; shaping CJK runs whole is cheaper (20 KB Japanese README: 2 052 HarfBuzz calls instead of 4 307, 2.1 ms vs 2.7 uncached, 811 cached words vs 745) | `fonts.Face.cff` (fontconfig `fontformat`), `FontSet.inStack(family, id)` (body: the body primaries and the emoji face; mono: the mono primaries); `lines.wholePixelAdvance16`/`freetypeLinear16` (the CFF and bitmap paths never touch FreeType); `Piece`/`Run.fallback`, which `text_draw` snaps to whole pixels; `itemize` drops the per-character rule (`alone` is emoji only). Fixtures `m1-mixed-scripts` and `m2-fallback` compared with Chromium's boxes at 3 scales (`layout_test.zig`). `zig build bench -Dbench-doc=` times another document. A/B warm README layout: 2.44–2.55 ms vs 2.69–2.80 at HEAD (noise); cold start 55.7 ms |
| 034 | **A text run's baseline rounds against the box Blink paints it from: its element's box fragment (inline `code`, `sup`, an inline-block's line), else its line box** (M2 fidelity follow-up 2; mechanics read from Blink, no taste involved) | `TextFragmentPainter` (`ComputePhysicalBoxGeometry`) rounds the top of the box the text is painted from (`line_top.Round()`) and moves the text by that rounding before Skia rounds the baseline; `BoxFragmentPainter` passes a non-culled inline box's own offset as that top (`box_fragment_painter.cc`, `inline_box_cursor_` path), a culled inline its line box's. Blink culls an inline unless it has a background, padding, margin or a layer (`LayoutInline::ComputeInitialShouldCreateBoxFragment`), so of ours only `code` and `sup` keep a box. Inline code's padding (0.2em = 3.4 px at 1.25×) puts its top at .35 when the baseline is at .75: the text moves −.35 and draws 1 device px higher than the plain rounding. `gh-compare` strong%: m2-inline 0.105/0.226/0.218 → 0.051/0.078/0.197 at 1×/1.25×/2×, m2-tables 0.029 → 0.024 at 1.25×, every other case unchanged | `lines.Span.paint_top_64` (layout sets it for code, sup, g-emoji), `lines.Run.snap_top_64` (from the paragraph's top, set per line by `snapTops`), `text_draw` adds `round(top) − top` before rounding. 4 bytes per run; bench unchanged (warm README layout 2.63 ms, cold start 55 ms) |
| 035 | **A script run reuses the system fallback faces it found: Blink's hint character (the first hole, or the first real-script hole after leading Common ones) picks a face, which draws every later hole of the run it covers** (M2 fidelity follow-up 3; the user chose the full rule over reuse without look-ahead and over accepting the difference, and accepted that runs stop at span edges) | Measured with `CSS.getPlatformFontsForNode` (DevTools protocol over `--remote-debugging-pipe`, headless Chromium 158, pinned fonts) on 29 strings: `한국어 ✓`, `다. ✓`, `日本 ✓` draw `✓` with Noto Sans CJK (reused); `다a✓`, `a ✓ 다` (a Latin run) with Noto Sans Math; `✓ 다`, `✓다`, `★ 다` with CJK, not Math as §18 first said: `CollectFallbackHintChars` collects holes up to the first non-Common one and `ChooseHintIndex` prefers it (crbug.com/618178); `ไทย ✓ ★`: Noto Sans Thai lacks both, the Math face found for `✓` draws `★`; an emoji splits the run (`다 😄 ✓`: Math). Each hint is asked once per run (`previously_asked_for_hint_`). Cost (A/B, 3 alternating runs): the Latin README within noise (warm layout HEAD 2.48–3.19 ms, new 2.69–2.94); a 20 KB CJK + symbol stress document +0.15 ms warm layout (itemize 22–25 → 31–35 ns/byte) | `itemize.RunFaces` (≤ 4 faces and 4 asked hints per run, fixed arrays), a look-ahead scan only when a hole needs a new face; the run follows the script as `Words` does (Common and Inherited join) and resets at emoji clusters. Our run never crosses a span (§18). `m2-fallback` gains a paragraph of such runs (Chromium's boxes at 3 scales; without the rule two lines are 1 and 4 px too wide) |
| 036 | **A line-through is placed from the text it is painted on: the target text's snapped line-over + 2/3 of the decorating box's rounded ascent − thickness/2; inline code under a `del` inherits its parent's lines; a decoration takes its decorating box's colour** (M2 fidelity follow-up 4; mechanics read from Blink, scope and authorship the user's: full rule, Claude writes it) | Blink's `TextDecorationInfo::ComputeLineThroughLineData` offsets a line-through from the target text's `local_origin_` (its line-over, already moved by the paint box's rounding, ADR-034) by `2 × used_font.FloatAscent() / 3 − thickness / 2`, where `used_font` is the decorating box's and `FloatAscent` the rounded ascent (Linux descent hack included); `offset_from_decorating_box` is added to underlines only. So on GitHub's `~~a `code` b~~` the `del`'s line lands on the code's baseline (Noto Sans' 2/3 ascent from Liberation Mono's smaller line-over), and `del code { text-decoration: inherit }` adds the code's own line in its metrics: rows 266/262, 333/328, 528/521 at 1×/1.25×/2×, all predicted. 5b's fit (unrounded ascent, no snap) matched only text in the `del`'s own font and drew m2-tables' struck cell 1 px high at 1× (450 vs Chromium's 451). A probe of 5 nestings showed `inherit` takes the parent's lines (`~~**`x`**~~`: none, `strong` has none; `~~[`x`](#)~~`: the `a`'s underline) and the `del` in `[~~x~~](#)` draws in the link colour | `ir.Style` gains `strike_in_link` and `code_parent` (other/del/link, set by the bridge only under a `del`); `inline.Info` gains `strike_in_link`, `code_line`; `decoration.zig` splits into `underline` (from the decorating box's baseline) and `lineThrough` (from the target's line-over); `Rect.snap_top_64` lets block_draw move a rect with its text's paint-box rounding; `fragments.Context.ascent_em` removed. New fixture `m2-decorations` (boxes match Chromium at 3 scales; decoration rows and colours of all 5 cases identical at 2×). gh-compare strong%: m2-inline 0.051/0.078/0.197 → 0.040/0.058/0.178. Bench unchanged (warm README layout 2.60 ms) |
| 037 | **Amends ADR-023 and fixes the M2 review's findings** (M2 review; the user chose a process-wide parse mutex, and RFC 3986 link classification now with the scheme allow-list left to link following) | (1) cmark-gfm writes the process-global `SPECIAL_CHARS`/`SKIP_CHARS` tables during inline parsing, so ADR-023's "parallel parses are safe" was wrong (4 threads: 6 482 of 12 000 parses wrong). `cmark.parse(io, …)` holds a `std.Io.Mutex` (≈ 1.3 ms per README); the bridge, layout and shaping still run in parallel. A jump during inline parsing leaves the extensions' characters in those tables; every parse adds the same ones. The getters that may allocate (`literal`, `url`, `title`) assert an arena and jump scope. `setjmp` is declared without LLVM's `returns_twice`: the jump path must stay minimal (read no local written after `setjmp`). (2) Source offsets follow cmark's lines and columns: a bare CR ends a line; a NUL or invalid UTF-8 sequence counts as U+FFFD's 3 bytes in cmark's columns and is mapped back to raw bytes (cmark's `utf8proc_valid` ported, run line by line as cmark validates; a dirty source records one point per replaced sequence and `offset` binary-searches them, since a walk from the line's start was quadratic under deep nesting (re-probe: 160 KB, 278 s); clean sources keep the identity fast path). The footnote section's key folds in its definitions' order. List depth rides on the block stack and saturates. (3) Limits are explicit: a table wider than 2^24 px is cut to equal column shares, and a code line wraps at it; both are counted (`Document.too_wide_count`) and the view warns. The draw list reports quads and clip segments apart, and `--render-png` exits non-zero on any shortfall. (4) Text and rects are culled horizontally against their scroll container's clip (a 2 000-character code block: p99 9.5 → 1.1 ms; new `wide code` bench rows). (5) The cold-start bench times from spawn (`MDR_BENCH_SPAWN_NS` on the shared monotonic clock): +10 ms of exec and loading. (6) `tools/gh-reference.sh` re-fetches when the sent Markdown's hash (`<name>.gh.sha256`) changes; the dump tools build with ReleaseSafe | `md/cmark.zig`, `md/bridge.zig`, `md/passes.zig`, `layout/document.zig`, `layout/fragments.zig`, `text/lines.zig`, `render/{text_draw,block_draw,draw_list}.zig`, `app/{app,document_view,frame_state}.zig`, `platform/sdl.zig`, `main.zig`, `tools/{bench,bench_frame,gh-reference.sh}`, `build.zig` |
| 038 | **Workers, job/result rings and the coalescing scheduler** (M3 task 1; the user chose a shared MPMC job ring, workers that read the file, `:e` as the manual trigger, and Claude writing the policy) | (1) **Rings:** one shared `core.ring.MpmcRing` (Vyukov's bounded queue with a CAS on `head` too) carries jobs UI → workers, so any idle worker takes the next job (load balancing for M6+ asset jobs); an `MpscRing` carries results back. Idle workers sleep on a futex word (`posted`, bumped after every push; a worker reads it *before* looking at the ring, so no wake is lost). Workers → UI: `sdl.Waker` pushes one SDL user event (`Event.wake`). (2) **Coalescing** (`app/scheduler.zig`, pure): ≤ 1 job in flight + 1 pending bit per document. The pending job stores no bytes: it reads the newest version when it starts (disk, or from task 4 the IPC "latest" slot). Every successful result is shown, even with a follow-up pending (progressive while typing); a failed one keeps the last good IR and logs why. With `docs_max` ≤ both ring capacities neither ring can fill: a full ring is an assert (`limits.zig`), not a shed case. (3) **Generations:** a view holds two `Generation`s (source arena, IR arenas, layout arrays sized for that IR); the back one belongs to the in-flight job, which reads the file into it (exact-size, `readPositional`), parses and reserves its layout arrays, so all mmap work is off the UI thread. The UI thread swaps on the result and lays out (the text system is single-threaded). Arenas are reset keeping their touched pages. (4) **Parse arenas** belong to the parsing thread (one per worker, one transient one at startup), retaining up to `parse_arena_retain_bytes` (64 MiB) of pages. Workers = min(`workers_max` 4, cores − 1); parses still run one at a time (ADR-037's mutex). Headless renders start no workers. Measured: cold start median 61.2 ms (63.3 before, noise); `:e` checked live on Hyprland, including a burst of 5 and a deleted file. |
| 039 | **The file watcher** (M3 task 2; the user chose complete-save events only, raw events in a ring with a UI-owned watch table, "deleted" in the title until M4's status line, and Claude writing the policy) | **Measured first** (`inotifywait` on the parent dir): every nvim `:w` (`backupcopy=auto`/`yes`/`no`, also `backupdir=.`) writes in place, `MODIFY` ×1–2 then `CLOSE_WRITE`; tmp + `mv` gives `MOVED_TO`; `rm` gives `DELETE`. So (1) the watch mask is `CLOSE_WRITE | MOVED_TO | CREATE | DELETE | MOVED_FROM | DELETE_SELF | MOVE_SELF` (`ONLYDIR`), **no `MODIFY`**: it fires mid-write and would parse half-written files. (2) `platform/inotify.zig` is the only syscall user (inotify fd + an eventfd for stop, blocking `poll`; mdr's own `Kind` flags). (3) `app/watcher.zig`: the watcher thread pushes `{wd, kind, name hash}` into an SPSC ring (1024) and wakes the UI once per batch; a full ring sets `overflowed` and the UI reloads every document, like `IN_Q_OVERFLOW`. The (wd, name) → doc table is the UI thread's alone (M4 opens and closes documents without a lock). (4) Policy, `watcher.classify`: overflow → reload all; close_write / moved_to → reload; removed / dir gone → "deleted" (last render stays, title `mdr (deleted)`, a log line); create → ignore (bytes follow with the close). A successful reload clears "deleted". (5) The §8 empty-read rule is `Scheduler.Outcome.filled_empty`: a 0-byte result while the shown IR has content is skipped only if a newer request is pending, so a file emptied on purpose still shows empty. (6) Failure to start inotify is a warning: `:e` still reloads. Checked live on Hyprland: nvim saves with both `backupcopy` settings, rm (title "deleted"), tmp + mv back; idle CPU 0 ticks in 3 s (workers in futex, watcher in `poll`). Open: a document reached through a symlink is watched in the link's directory, not the target's. |
| 040 | **Layout memoisation, scroll anchoring and the last good layout** (M3 task 3; the user chose the previous layout as the cache over a separate LRU region, a title + log note for a failed layout, 1/64 px scrolling after a live check, and Claude writing the anchor policy) | (1) **Memo:** the previous layout *is* the cache. A result is laid out into the back generation **before** the swap (`DocumentView.showNext`), at the shown layout's width and scale, with `Document.layoutReusing(previous = shown)`: a top-level block whose IR key (§4.5) the shown layout holds is copied (`copyLaid`: memcpy of its slices, then `Box.block/text`, the `Text` ranges and clip indices shifted; glyphs, runs, lines and fragments are paragraph-local and copy as they are), else laid out. `Laid` carries its key and a `Counts` mark at both ends; each layout files its blocks in an open-addressing table (`memo_slots`, ≥ 2× blocks, filled on push), and `findLaid` picks the repeat nearest the block's place. A swap-first design would have lost the cache: the follow-up job empties the retired generation at once. Measured (`zig build bench`, new row): one paragraph edited, 200 KB doc 9.24 → **0.34 ms** (749/750 blocks copied), 50 KB README 2.60 → 0.08 ms; a separate cache region would copy twice and cost ≈ 10–20 MB per document. Checked by a test laying out 4 edits of every fixture at 3 scales both ways: identical arrays, indices included. (2) **Anchoring** (`app/scroll_anchor.zig`, policy): the block at the viewport's top and the offset into it; the same key (nearest repeat) keeps the offset; a changed or deleted block is found by source start (the last block starting at or before it, offset clamped to its height); a view at scroll 0 stays there. (3) **Scroll in 1/64 px** (`FrameState.scroll_64`, `Viewport.scroll_64`): live, a 50.6 px h1 inserted above moved some rows 1 px with whole-pixel scrolling (the content's sub-pixel phase changed); with 1/64 px three inserts gave pixel-identical grim captures. Keys still move by whole pixels. (4) **Failure:** a new version whose layout fails isn't shown (the last good render stays, `layout_error`, title `mdr (layout failed)`, a log line). A resize that fails lays the last good width and scale out again (layout is pure, so the repeat succeeds) and draws at that scale; the failed size isn't retried until another is asked for. Only a first layout that fails still ends the app. Tested with a test-only `Document.test_failures` (compiled out of release builds) |
| 041 | **Single instance, the IPC server and `--daemon`** (M3 task 4; the user chose: BUFFER/CURSOR/CLOSE handled in task 5, an OPEN replacing the shown document until M4, a warm daemon with a hidden window, and Claude writing the frame validation) | (1) **The lock decides, not the socket file** (amends ADR-006's "the socket doubles as the lock" and §8): the process holding `flock(LOCK_EX|LOCK_NB)` on `mdr.lock` (next to `mdr.sock`; opened `O_NOFOLLOW`, refused unless a regular file of this user) is the instance; it unlinks any `mdr.sock` (a dead instance's, since the kernel drops a dead holder's lock) and binds a fresh one under a temporary `umask 0177` (main thread, before any other thread). Every other process connects and hands over (`HELLO`, `OPEN` with the `realpath`, focus bit), half-closes and reads until the instance closes: an `ERROR` on the way is printed and exits 1. Lock held but nobody listening (the holder is between lock and bind) → retry every 5 ms up to `ipc_hand_off_timeout_ms`. §8's "`ECONNREFUSED` → unlink and bind" alone lets two simultaneous starts unlink each other's socket. Measured on Hyprland: a SIGKILLed instance's socket is taken over; 3 rounds of 3 simultaneous starts leave exactly 1 instance. Both ends check `SO_PEERCRED` uid (on top of the 0600 mode, for `/tmp/mdr-$UID.sock`). `--first-frame-and-exit` and `--render-png` never touch IPC (measurements stay standalone). (2) **Server** (`app/ipc.zig`, syscalls in `platform/ipc_socket.zig`): one thread, `poll` over an eventfd (stop), the listener and ≤ `ipc_clients_max` non-blocking clients; one `recv` per ready client per turn (a long BUFFER can't starve the others); each slot reserves one maximum frame of address space (`BoundedArena`, reset to `ipc_client_retain_bytes` on disconnect). The first frame must be HELLO v1. OPEN/FOCUS → an SPSC ring of 4 KiB `Request`s (`ipc_requests_ring_capacity` 64) + one SDL wake per turn; full ring → `ERROR` "busy", connection kept. BUFFER/CURSOR/CLOSE → `ERROR` "not supported yet", connection kept (task 5). (3) **Frames** (`app/ipc_frame.zig`, pure): exact sizes for fixed payloads (trailing bytes are an error), reserved OPEN flag bits must be 0, paths absolute + UTF-8 + NUL-free + ≤ `ipc_path_bytes_max`, CURSOR line ≥ 1, ERROR valid UTF-8, BUFFER text unchecked; length refused from the 4-byte header alone. Fuzzed with `std.testing.fuzz` (corpus) and a seeded 200 000-stream loop: parse never crashes and every accepted frame re-encodes to its own bytes. (4) **OPEN until M4:** it replaces the shown document (watcher moved with `Watcher.unwatch`, path copied for the job at launch so an OPEN never races a worker, an `open_serial` drops the previous file's late result, the new file starts at scroll 0); an OPEN of the shown file reloads it; `new_window` is logged and ignored; FOCUS of the shown file raises the window. (5) **Daemon:** `mdr --daemon` sets up everything at startup with a hidden window (`SDL_WINDOW_HIDDEN`; claiming a swapchain on it works), lays out a built-in warm-up document (opens the bold/italic/mono/heading faces and their hinting) and swaps in an empty one. The first OPEN maps the window at once (the compositor's configure overlaps the parse) but draws nothing until that file is laid out, at the size the compositor gave: no empty frame, one layout. A second `--daemon` exits 0. **Measured** (ReleaseFast, Hyprland, `… shown N ms after its OPEN` in the log): daemon's first OPEN 6.0–6.3 ms (small file) and 20.5–20.8 ms (59 KB README, cold shape cache), against 42 ms before the gating (≈ 5 ms empty present + ≈ 5 ms second layout) and the warm-up (≈ 10 ms of face setup); warm-up costs +2.9 MiB RSS (44.5 → 47.4). An instance already showing a file: 1.4–6.5 ms. The CLI process costs ≈ 11 ms from exec to exit, the same as `mdr --bogus` (vs 2.8 ms for `/bin/true`): loading the binary's 64 shared libraries, not the hand-off; the nvim plugin spawns no process per open. Cold start (bench path, no IPC): A/B against the previous commit, interleaved, no regression. |
| 042 | **nvim buffers: incoming slots, the buffer wins, cursor sync and the plugin** (M3 task 5; the user chose incoming slots over a zero-copy hand-over, BufEnter following for `auto`, "minimal + in-block" cursor sync, and Claude writing the cursor policy) | (1) **Incoming slots** (`app/incoming.zig`, owned by `ipc.Server`): ≤ `docs_max` slots keyed by path, each a reserved `doc_bytes_max` of address space. The IPC thread alone assigns and releases them; a BUFFER overwrites its slot's text under a per-slot `std.Io.Mutex` (latest wins) and forwards a `Ticket` (slot, serial, wyhash of the text) through the request ring. A parse job (`workers.Source.buffer`) copies the slot's newest text into its generation under the same mutex (never held for the parse), so a burst of keystrokes is one parse of the newest text. Release (CLOSE, or the client disconnecting) bumps the slot's serial: a job aimed at it finds `Released`, and the UI reverts to the file even if the CLOSE itself was lost to a full ring. Measured (200 KiB, scratch bench): copy in 3.8 µs + hash 9.8 µs on the IPC thread, copy out 3.8 µs; a zero-copy hand-over would save one copy but stall the socket behind the parse. (2) **The buffer wins** (Session): the first BUFFER of the shown path makes the buffer the source; a newer buffer is parsed in place of a pending disk event; a disk event then becomes a file job with `unchanged_hash` = the last buffer's hash, and a file with that text isn't parsed (`same_as_buffer`). So `:w` costs no parse: the BUFFER nvim sends after it repeats the hash (dropped by the UI) and the write's inotify event finds the same text. An OPEN of the shown path doesn't reload it while a buffer streams (the plugin OPENs on every BufEnter; a reload would show the disk without the unsaved edits). An OPEN of another path forgets the buffer and the cursor. A BUFFER, CURSOR or CLOSE of a path that isn't shown is ignored until M4's tabs. (3) **Cursor sync** (`app/cursor_sync.zig`, policy): line → byte offset → the last top-level block starting at or before it (blank lines belong to the block above). A block that fits the view is the target whole; a taller one is cut into as many equal bands as it has source lines, and the line's band is the target. The view moves only if the target isn't fully visible, and by just enough (top edge to the view's top, or bottom edge to its bottom); the first block's target starts at the page's top, padding included. It is applied on every CURSOR and again after every new version shown (after scroll anchoring), and not while an OPEN's file is still loading. (4) **Plugin** (`editors/nvim/lua/mdr/init.lua`): `auto` follows BufEnter of Markdown buffers (OPEN without focus, then the unsaved text if modified, then the cursor); BUFFER and CURSOR are throttled leading + trailing at 16 ms; the buffer is serialised as `:w` writes it (`eol`/`fixeol`), so its hash matches the file. A connection counter stops a reconnect from showing a buffer twice: `:edit` can run the event loop, so the pipe may connect before the BufEnter that asked for it. Nothing queues while disconnected (the current buffer is sent whole on connect). Unsent writes over 8 MiB skip BUFFERs until they drain. `mdr --daemon` is spawned once if nobody listens, retried every 10 ms for 2 s. **Checked:** `zig build nvim-test` runs headless nvim (now in the dev shell) with the plugin against the real `ipc.Server`: 7 requests in order, and the streamed texts hash like the expected ones and like the file `:w` wrote. Live on Hyprland (59 KB README, `mdr --daemon` + headless nvim driven by `--remote-send`): typing gives one version per throttle window (223 of 224 blocks reused); `:w` with the default `backupcopy` and with `backupcopy=yes` both log "not parsed again"; `:qa!` with unsaved text reverts to the file; cursor sync after `G`+typing, `gg` and `50%` behaves as the policy says (`50%` → line 667: a test on the same document computes scroll 15 301 px, the block's top 662 px down the view, where the screenshot shows it). |
| 043 | **Per-version tracing and the live benchmarks** (M3 task 6; the user chose a real daemon over IPC, a stamp per version over per-thread span rings, the instance's share for the open budget, nvim's 16 ms pace, an unenforced edit row until task 6b, offscreen like cold start, and GPU-done as photon) | (1) **Stamp** (`app/edit_trace.zig`): one fixed record per version, copied along request → job → result → shown version, each stage writing its own CLOCK_MONOTONIC field: received (the IPC thread has the whole frame, before the BUFFER's slot copy; or the UI saw a file event or `:e`), started/taken/parsed (worker), popped, swapped (memo layout + anchor), laid (a version swapped in before any layout), built, acquired (swapchain image: the vsync wait ends), submitted, gpu_done. A BUFFER or OPEN replaces the pending stamp (latest wins, as the text does); a file event keeps an older one. Always on (≈ 10 clock reads per version). (2) **`MDR_TRACE=1`** (environment, so a daemon spawned by nvim inherits it): a frame showing a new version is submitted with a fence and waited for (`gpu.PresentTrace`), and `trace: origin=… tick=… received=… …` is printed to stderr. Photon = GPU done minus the vsync wait. The wait blocks the UI thread for the frame's GPU time, so a slow GPU frame delays the next edit too: slightly pessimistic, accepted. (3) **Bench** (`tools/bench_live.zig`, in `zig build bench`): spawns `mdr --daemon` in a private runtime dir (offscreen; `-Dbench-window` adds a real window), connects as nvim. *Open*: OPEN of the README after an OPEN of a tiny file, received → done, median of 11, **budget 30 ms enforced**; `mdr file.md` exec → done reported only (its ≈ 11 ms of dynamic loading, ADR-041). *Edit*: the README repeated to ≈ 200 KB, cursor on a mid-document paragraph, 250 one-character edits as full BUFFERs every 16 ms; an edit's latency runs from before the client's send to the first version containing it (coalesced edits count there), minus the vsync wait. **Measured** (ReleaseFast): open 7.7 ms offscreen, 10 ms window; edit p50 10.4 / p99 29 ms offscreen, 10.5 / 22 ms window: **over budget**, reported, not enforced until task 6b. Stage medians (window): wait 0.26, copy 0.4, **parse 5.5** (cmark 2.4 + bridge/passes 2.7 warm), wake 0.2, **memo layout 1.6** (1.38 of it copying 738 unchanged blocks; 0.37 ms warm in the micro-bench), frame 0.08, GPU 1.0 (p90 5, max 12: not our draw, ≈ 0.7 ms at 4K). Offscreen SDL has no event wake-up (it polls ≈ every ms): each wake costs ≈ 1 ms instead of 0.2, so offscreen rows read ≈ 1.3 ms high. `core.trace.SpanRing` stays for later per-frame tracing |
| 044 | **Incremental reparse** (M3 task 6b-1; the user chose a full parse for global state over speeding up the bridge, then, after the live bench typed into a paragraph with a reference link (247 of 250 edits fell back), a definitions prelude from cmark's own reference map over that fallback; IR first, layout measured after) | `md/incremental.zig`: a new version is built from the shown one's IR (the worker reads the shown generation: nothing changes a shown IR, and it swaps only when this job's result is popped). (1) **Window**: the common prefix and suffix (32-byte vector compares) bound the edit; the window is whole top-level blocks around it, cut at line starts. **Cut rules** (`Window.settle`, a block out per round, ≤ 8 rounds): a blank line before each cut (no lazy continuation, setext underline or table body across it); the block before the window isn't a list or indented code (they continue past a blank line); no CRLF split; no block without a position beside a cut; after the parse, the window's last block is closed (not a list, indented code, a fence without its closing fence, an HTML block of types 1–5 without its end marker) and its first has a position. (2) **Global state**: link reference definitions come from cmark itself: our `mdr_refs` extension's postprocess callback copies `parser->refmap` (private headers `parser.h`/`references.h`/`registry.h` in `src/c/cmark.h`) into `Doc.definitions` on a full parse; a window is parsed after a prelude that defines them again (`[label]: <url> "title"`, written with entities only: `&amp;` `&lt;` `&gt;` `&quot;`, and `&#92;&#92;` for `\`, because cmark decodes entities before backslash escapes; a written backslash would meet a cmark title-scanner quirk, where the longest match runs a title ending in `\\"` on to a later line's `"`, found by the prelude's round-trip test). A full parse instead when the window's old or new text holds `]:` or `[^` (definitions, footnotes), a footnote definition touches its gap, cmark may have refused a reference (expansion cap: `ref_size + largest > max_ref_size`), the prelude is over 64 KiB, the window is over half the text, a literal `]` stays in the window's text with definitions present (backstop: the cap is per parse), or the strings arena holds over 2× a full parse's (the old arena is copied whole, so replaced strings are garbage; unchanged slugs are now kept, not copied again). (3) **Splice**: each table is old prefix + window + old suffix by per-top-level marks (`Doc.tops`: the tables' lengths when each top-level block began); suffix indices move by the count differences, offsets after the window by the length difference; the document's end is its last line's, as cmark's `finalize` sets it. Keys: only the window's blocks and the footnotes section are keyed again unless `defs_hash` changed (an alert is keyed as the quote it parsed as, like a full parse, which keys before the passes); then the passes. **Found on the way**: cmark-gfm gives no position to the paragraph a table interrupts (line 0 → `[0..0]`), so its memo key ignored its text and the layout memo would have shown it stale: such a block is now `pos_unknown`, anchored after its previous sibling, and its top-level key hashes its runs. **Checked** by a differential test: ≈ 10 500 chained random edits of every fixture, the README and each spec example among paragraphs; every spliced IR equals a full parse's, table by table. **Measured** (ReleaseFast): one character typed, 200 KB, warm: 0.11 ms (full: 5.3); live (offscreen) parse stage 5.34 → 0.30 ms median, 250 of 250 versions spliced; edit-to-photon p50 11.4 → 4.9 ms offscreen, 10.5 → 5.9 window; p99 22.5 offscreen / 18.0 window, now the frame's record + GPU stage (`submitted` is stamped after the fence: p99 18.5 / 13.4 ms), not the parse |
| 045 | **Edit-to-photon: our own GPU time, and the layout arena kept per generation** (M3 task 6b-2; the user chose to leave out GPU time queued behind other clients over enforcing the raw fence wait or stopping at the submit, to keep the layout arena over splicing the layout or prefaulting it, and Claude writing the bench's rule) | Measured first. (1) **The p99 tail was not ours.** Split from the record (`submitted_ns` now ends the recording, `gpu_done_ns` follows the fence), the tail was the fence wait: median 1.1, p99 17.9 ms, against ≈ 0.6 ms for a 4K frame in the micro-bench. The kernel's DRM client statistics (`/proc/<pid>/fdinfo`, `drm-engine-render`) showed our own GPU time at ≈ 0.3 ms on every frame, the 18 ms ones included, while Ghostty used ≈ 30 % of the iGPU (Intel UHD, ICL GT1) whenever Claude Code streamed into it; a sysfs clock trace showed the slow frames starting at the 300 MHz floor after ≈ 15 ms idle, ramped to 1050 during the frame. 85 % of all fence waiting was queued behind other clients. **Rule:** under `MDR_TRACE=1`, `platform.gpu` reads this process's engine time (`drm-engine-render`, or amdgpu's `drm-engine-gfx`, once per `drm-client-id`) before the `acquired` stamp (its ≈ 0.2 ms falls in the vsync wait) and after the fence: `Stamp.gpu_busy_ns`, printed as `gpu_busy=`. Edit-to-photon leaves out `gpuQueuedNs` = fence wait − our busy time, like the vsync wait: time the GPU spent on other processes' work. Unknown (0: no such key, another driver) counts nothing out, so the raw latency is enforced; busy past the wait clamps to 0. The raw latency is printed beside it, not bounded. Our own GPU work (a slow shader, a big upload) still counts in full. (2) **The memo layout was page faults.** `Document.init` mapped a new arena per version, so copying 738 unchanged blocks (3.5 MB: 166 k glyphs) touched ≈ 890 fresh pages, ≈ 1.7 µs each: 1.57 ms of the 1.6. The micro-bench reuses its destination, so it never faulted after the first pass (0.09 ms). Now a generation keeps its `layout.Document` across versions: `Document.reinit` resets the arena keeping touched pages and carves the arrays again if the new IR fits the reservation (rounded up to a power of two at `init`, address space only), else maps a new one. Faults 890 → 1, layout 1.57 → 0.68 ms; the job's `clear` no longer unmaps 3.5 MB ("copy text" 0.43 → 0.02 ms). RSS: the back generation keeps its layout pages (≈ 3.5 MB at 200 KB), as its other arenas already did. Checked by the memo test laying every edit into a recycled document: identical arrays. **Measured** (ReleaseFast, enforced row): offscreen p50 3.34 / p99 8.13 ms (raw 4.20 / 21.2); window p50 2.42 / p99 5.24 (raw 2.90 / 13.6). A layout splice (moving the suffix in place) is no longer needed |
| 046 | **A rasterisation deadline per window frame; missed glyphs are drawn by the frames right after** (M3 task 7a; the user chose to split the task into a deadline (7a) and worker prefetch (7b), to draw a missing glyph as nothing and redraw at once over holding the frame or a placeholder, a time cap over a glyph count, and Claude writing the policy) | Measured first. A first scroll through distinct CJK ideographs (new `zig build bench` rows, 20 000 from U+4E00 in paragraphs of 400) met up to 57 ms frames and p99 4.42 ms at 2× (OVER): rasterising costs ≈ 15 µs per 16 px ideograph (21 µs at 32 px), ≈ 115 per line at 1080p, so only ≈ 60 px of unseen text per frame fits 4 ms. A prototype split the rasterising over threads, each with its own `FT_Library` and faces (set-up 0.6 ms, first CJK glyph 0.3 ms): 2 threads 1.7×, 3 threads 2.6×, 4–8 threads 2.1–3× on this 4-core i5 (Ghostty and the compositor share it). So threads can't bound a frame (a jump onto an unseen 1080p screen is still ≈ 30 ms), only a cap can; workers are for running ahead of the viewport (7b) | `GlyphCache.get`/`getShape` take a `RasterBudget` and return null for a miss it doesn't admit (not cached, drawn as nothing). The budget: no cap (headless, goldens, the startup warm-up) admits all; otherwise the frame's first miss always (progress, so it converges), then each miss while the clock is before `deadline = frame start + limits.frame_raster_ns_max` (2 ms; the clock read ≈ 20 ns), and once one is deferred all later ones are. `Shortfall.glyphs_deferred` (not a limit met, so not in `any`); the window loop draws again without blocking while it is > 0 (MAILBOX: back to back), then blocks (idle 0 %, checked live). Measured at 4K: CJK scroll p99 2.43 ms at 1× / 2.39 at 2× (max ≈ 2.6), a jump onto an unseen screen complete after 19–35 capped frames (87–205 ms), frame CPU max 2.56 ms; the README and wide-code rows unchanged |
| 047 | **Glyph raster jobs on the workers; a frame's inserts keep the frame before** (M3 task 7b-1; the user chose to split 7b into the frame's misses on the workers (7b-1) and prefetch (7b-2), every worker taking raster jobs with the parse ring looked at before each glyph over polling between batches or reserving a parse worker, prefetch inserting at the shown frame's epoch as best effort over a page fraction, and Claude writing the prefetch trigger) | A jump onto an unseen 4K screen of CJK took 19–35 capped frames (80–205 ms, ADR-046). Now the misses a window frame's deadline refuses are queued (`RasterBudget.Cap.workers`, `GlyphCache.queuedMisses`), sent after the frame in raster jobs (`text.glyph_jobs.Batch`: 32 glyphs, a 64 KiB bitmap slab; a fixed pool of 64, its index on an MPMC ring, back on an MPSC ring + the SDL wake), and rasterised by each worker's own FreeType (`Rasterizer`: its own `FT_Library`, faces opened lazily over the font bytes the UI's `FaceTable` mapped). The UI thread alone inserts them (`GlyphCache.accept`, at the epoch of the frame last built, so nothing it shows is evicted) and redraws on the wake. A glyph queued or on a worker is *pending* (`glyph_jobs.KeySet`, ≤ 2 048): a frame meeting it leaves it to them (`Shortfall.glyphs_waiting`) instead of rasterising it twice; one the pool has no room for stays deferred (7a's back-to-back frames). Bit-identical to the UI thread's bitmaps (tested). Convergence: an insert now keeps the frame before's glyphs as well as the frame's own (`Atlas.insertKeeping`), so a screen drawn over several frames never evicts what is drawn of it and either completes or meets `AtlasFull`; a frame that met it sends nothing and doesn't catch up (before, a screen needing more than a page redrew forever at 100 % CPU). Measured (`zig build bench`, 4K offscreen, 4 workers on the 4-core/8-thread i5): jump complete after 23–47 ms at 1× (4 110 glyphs, was 140–187) and 15–25 ms at 2× (2 055, was 79–114), frame CPU max ≤ 3.4 ms; a README parse submitted meanwhile waited 2–35 µs for a worker (idle 28–64 µs); cold start, edit row and goldens unchanged. Live (Hyprland, Debug): `G` through 20 000 distinct ideographs complete in < 250 ms, then 0 CPU ticks over 2 s |
| 048 | **Glyph prefetch: half a screen ahead on the workers, as unused glyphs** (M3 task 7b-2; the user's choices are ADR-047's: shown epoch, best effort, nearest first, Claude writing the trigger. Measurement changed three details of them, each below) | After each presented frame, `app/prefetch.zig` (pure) decides: (1) not while the frame shown is incomplete (deferred, waiting or skipped glyphs: its own come first); (2) on a layout not prefetched for (first frame, new version, width, scale: `DocumentView.layout_serial`), both sides, below first; (3) once the viewport has moved a quarter screen from the last prefetch, the side it moved towards only. A pass (`DocumentView.prefetch`) walks the half screen beyond the viewport as if drawing it, at the shown epoch, with a budget that rasterises nothing, queues every miss and looks cached glyphs up without marking them used (`RasterBudget.prefetching`, `Atlas.peek`). Prefetch jobs have their own ring, taken after the frames' misses, and leave 16 of the 64 jobs free (`limits.raster_batches_frame_reserve`); a prefetch thus sends ≤ 1 536 glyphs. Measured changes to the plan: (a) prefetched bitmaps inserted *as used* in the shown epoch filled the page with glyphs the next frame couldn't evict (it keeps the frame before, ADR-047): `AtlasFull` at 2×. They are now inserted keeping the shown epoch but stamped one older (`Atlas.insertUnused`), so nothing shown is evicted and the next frame may evict them. (b) Half a screen between prefetches left frames late at each half-screen mark (one prefetch sends less than a screen of distinct 4K CJK): a quarter. (c) A screen deep on both sides tripled the evictions at 2× (a page holds ≈ 1.7 screens of distinct 32 px ideographs, and LRU evicted the nearest prefetched glyphs first): half a screen, ahead only after a move (the workers need ≈ 10 ms of lead, half a screen at a brisk read is ≈ 250 ms). A complete frame isn't redrawn when prefetched glyphs arrive. `zig build bench` "read at 60 Hz" rows (one screen per 30 frames, distinct CJK at 4K): frames leaving glyphs out 92 → 2 of 116 at 1× (the 2 are the opening screen, evictions unchanged) and 92 → 20 of 261 at 2× (the page's limit; evictions 16 k → 27 k); two passes p50 0.12–0.17 ms, max 0.35 ms; frame CPU max ≤ 2.6 ms; other rows unchanged. Live (Hyprland): prefetch logged on open and after `G`, then 0 CPU ticks over 3 s |
| 049 | **Windowed cold start: our own wait taken off the critical path; the 100 ms budget kept** (M3 review finding 5; the user chose "profile, then decide", then "one more overlap, then ADR") | The windowed row (spawn → first presented frame, 50 KB README) measured a median of 110–127 ms against 100. Profiled per phase from spawn (`MDR_BENCH_SPAWN_NS`, 8 runs each): exec + dynamic loading 10–19 ms, Vulkan device 30–54 ms, the main thread then *waited* 6–14 ms for the startup job, swapchain (the compositor's configure included) 5–23 ms, pipelines 10–14 ms, first frame ≈ 3 ms. The compositor was not the main cost, so excluding it (as ADR-045 excluded vsync) would not have been honest. Fix: the swapchain and the pipelines need only the device and the window, so they are built before joining the startup job (`app.run`): `worker wait` 6–14 → 0 ms. Measured and rejected: building the pipelines on another thread during the claim (`SDL_CreateGPUGraphicsPipeline` has no thread restriction). The two serialise inside SDL/the driver, so the claim grew by what the pipelines saved (17–52 ms), and the thread was removed | the windowed median went 126.7 → 102–108 ms (min 64–87, max 141–146) on a loaded desktop (the Vulkan device alone swings 30–54 ms with load). The row stays enforced at 100 ms and stays opt-in (`-Dbench-window`); offscreen 55–68 ms (ok). What remains is driver work (device ≥ 30 ms, pipelines ≈ 12 ms despite Mesa's shader cache) and process start (≈ 11 ms of dynamic loading): ROADMAP follow-ups |
| 050 | **The vim machine: typed characters, a prefix-free grammar, the whole §9 grammar at once** (M4 task 1; the user chose all three, and "Claude writes" `accumulateCount`) | `vim/machine.zig` takes `Key { char, named, ctrl }`: `char` is what the layout types with Shift/AltGr (`SDL_GetKeyFromScancode(sc, mod, false)`; Ctrl doesn't change it, checked live: Ctrl+d → `'d'`), `named` covers Esc/Enter/Backspace/Tab, and Super (Hyprland's modifier) or a key that types nothing becomes a bare key the machine ignores *without touching its state* (Shift between `g` and `T` used to cancel the `g`). Matching the typed character keeps `{ } % $ ^ : ? /` right on any layout (the user's desktop has `us, it`). No complete command is also a prefix of a longer one, so the machine never needs Vim's `timeoutlen` timer (idle stays 0 %); an exhaustive test checks that the second key always resolves a prefix. The key that cancels a prefix is swallowed, as in Vim. Counts saturate at `limits.vim_count_max` (99 999); a leading `0` is the `0` motion (caret) or unbound (normal). The `:`/`/`/`?` line lives in the machine (fixed `command_line_bytes_max` = 256 B, UTF-8, Backspace/C-u/C-w); Enter on `:` returns `cmdline.parse`'s result, whose paths are slices of that line. The whole §9 grammar (normal, caret, visual, hint, pan, h-scroll, line modes) parses now, so tasks 2–7 write executors only. No registers: `y`/`Y` always go to the clipboard and the primary selection (§17), so the `"` prefix of the first sketch is gone | `FrameState` owns one `Machine` per window and runs the viewport, theme and `:set bg`/`:e` commands; the rest log `NotYetImplemented` until their task, and caret/hint modes are left at once so a stray `v`/`f` can't trap the keys. The title echoes `:` and `/` lines. 11 machine tests (table rows in Vim notation, sweeps over every key × every reachable state, 200 k random keys) and 7 parser tests |
| 051 | **Normal-mode executors: smooth page keys, zoom levels, block/heading stops** (M4 task 2a; the user chose the 2a/2b split, Chrome's zoom levels, retargeting ease-out, and "Claude writes" the easing) | `app/smooth_scroll.zig` (pure): `C-d C-u C-f C-b gg G` animate 120 ms with an ease-out cubic; a page key mid-animation adds to the *target* and starts a fresh leg from where the view is (held keys lose no distance, the position stays continuous); `j`/`k`/`{n}%`/`{ }` are instant and first land any animation. The frame loop ticks it before drawing and, while it runs, waits for events with a timeout of one display refresh (`Window.refreshPeriodNs`): the swapchain is mailbox, which doesn't wait for vsync, so an unpaced animation would spin. A scroll the app makes itself mid-animation (anchoring across an edit, nvim's cursor) shifts the animation's legs by the same delta. Zoom: Chrome's levels 50–300 %, a factor on the display scale (`FrameState.layoutScale`, clamped to what layout takes), the scroll keeps its fraction of the document. `{ }` stop at top-level blocks, `[[ ]]` at top-level headings (`app/navigate.zig`, pure); the page's top padding counts as the first block's, so `}` from the top goes to the second block; past the ends they go to the top/bottom. FrameState records them as a request that the app resolves on the *shown* generation (never holding slices into a layout a worker may rewrite) | live (Hyprland): every key checked by frame hashes; idle CPU 0 ticks over 2 s after an animation; `zig build bench` unchanged (frame CPU p99 ≤ 2.5 ms, edit-to-photon p50 3.4 ms) |
| 052 | **Search: the layout keeps each text's rendered bytes; smart-case with Unicode simple folding; Chrome's find colours** (M4 task 2b; the user picked the recommended option on all four questions: keep the text in layout, simple Unicode fold, Chrome's find colours, Claude writes the matcher) | Layout threw each block's assembled text away (`inline.assemble` writes scratch), and the glyphs' `cluster`s indexed nothing kept. Measured on the 49 KB README before and after keeping it: warm layout 2.89 → 2.83 ms and memo re-layout 0.09 → 0.09 ms (noise), 49 445 bytes kept (the leaf blocks' 48 939 plus markers and alert titles). Re-assembling per keystroke would have needed the IR and fonts at search time, and task 4's `y` the same again; searching the IR's source runs isn't the rendered text (collapsed whitespace, markers, footnote numbers) and doesn't map onto glyphs | `Document.chars` (bounded by `Sizes.bytes`, which already summed every text's bound) and `Text.char_start..char_end`, written by `storeText` and copied by the memo (`copyLaid`; the memo test compares the bytes). `layout/search.zig` (pure): smart-case as Vim's `ignorecase` + `smartcase` (case-sensitive iff the pattern has an Lu/Lt letter: not "folding changes it", since ς, ſ and µ fold too: found by a Greek test), Unicode simple folding from `text/case_fold.zig` (generated by `tools/gen_case_fold.zig` from CaseFolding.txt C+S and UnicodeData.txt: 212 runs, ≈ 3.4 KB), not accent-insensitive; matches don't overlap and never cross texts; list markers aren't searched (Chrome doesn't find `::marker` text). Measured: 1.0–2.2 ns/byte, 0.05–0.11 ms per keystroke on the README. `app/search.zig`: the per-view `Results` (`limits.search_matches_max` = 65 536, 768 KiB reserved, touched as filled; past it the note says "N+"), recomputed when the pattern or `DocumentView.layout_serial` changes (live edits, resizes); the viewport's top stands in for Vim's cursor; a match in view doesn't move the view, one outside it is centred; Esc on the line goes back to where it opened. Highlights: Chrome's yellow `#ffff00` / orange `#ff9632` under the text, the matched glyphs black (both themes), a rect per line a match touches over `Line.area_top..area_bottom`. Frame bench, every "e" highlighted at 1×: p50 0.20 → 0.28 ms, p99 0.60 → 0.64 ms (4 ms budget). The title shows Vim's messages until M4's status line |
| 053 | **Hint mode 3a: Vimium's labels and look, targets from the layout's fragments, letters shaped per layout** (M4 task 3a; the user chose the 3a/3b split, Vimium's mixed-length labels, Vimium's yellow markers, and "Claude writes" the label generator) | (1) **Labels** (`vim/hint_labels.zig`, pure): Vimium's `AlphabetHints.hintStrings` without its queue: after k = max(1, ⌈(n − 1)/16⌉) pops, queue index i ≥ 1 is `alphabet[(i − 1) mod 17]` prepended to index (i − 1)/17; the n strings after the head are sorted, then reversed. Prefix-free and as short as possible (20 targets: 16 one-key labels and `ff fj fd fk`); `limits.hint_targets_max` = 1 024 needs ≤ 3 keys. A test sweeps every count 0…1 024. (2) **Targets** (`layout/hints.zig`): each `Fragment` keeps its link key (`Info.link`: an IR link, a footnote reference's run with `footnote_key_bit`, a back-link's number with `backlink_key_bit`); `collect` walks the boxes of the top-level blocks in view in pre-order (document order, as Vimium takes the DOM; sorting by position put a raised footnote `sup` first) and takes each element once, at its first visible fragment, inside its text's clip; a code block is one target at its top-right (8 px in, GitHub's copy button), held in the viewport when its top scrolled off. Keys hold absolute IR indices, so `Laid` records the IR's link/run bases and `copyLaid` rebases a reused block's keys as it rebases `Box.block` (the memo test caught it: a footnote's key was one run off after an edit above). (3) **Actions** (`app/hints.zig` `decide`): `f`/`F` on `#anchor` → the heading whose slug matches (exact, then ASCII case-insensitive; `%XX` decoded; `user-content-` dropped; `#` alone → top), on a footnote reference → its definition, on a back-link → its n-th reference (cmark-gfm numbers them in document order), on a code block → copy; `yf` → the href (footnotes: GitHub's `#user-content-fn-L` / `#user-content-fnref-L[-N]`), a code block's code. External and local links say "not there yet (task 6)", `F` on a `.md` link "(task 5)". A jump puts the target at the viewport's top (no jumplist until task 6). Copies go to the clipboard and the primary selection (§17) through a buffer reserved at startup (`limits.clipboard_bytes_max` = a document's size); SDL copies it again (its internal malloc). (4) **Keys**: Vimium's alphabet mode: a unique prefix activates at once, a key no label starts leaves, Backspace takes one back, Esc leaves, letters match case-insensitively. `FrameState` queues hint commands in order (≤ 8 per batch, the rest dropped and logged) and the app resolves them on the shown layout; a new layout (live edit, resize, zoom) closes the mode ("hints closed: the layout changed"). The title says "-- HINT -- N targets", then the result, until the next key (Vim's messages). (5) **Look** (`style/hint.zig`, `render/hint_draw.zig`): Vimium's `vimium.css` in CSS px × the layout scale: a shadow (`0 3px 7px rgba(0,0,0,.3)`, a new `shadow` quad: Gaussian with σ = blur/2 via an erf approximation), a `#c38a22` 1 px border at 3 px radius around a new `gradient` quad (`#fff785` → `#ffc542`), bold 11 px letters upper-cased in `#302505`, typed ones `#d4ac3a`; box snapped to pixels, at (−1, −1) from the target. Helvetica isn't pinned: Noto Sans Bold. The letters are shaped once per layout (`Document.hint_letters`, 34 bytes, cached shapes: no measurable cost) and drawn glyph by glyph, so labels never kern (≤ 1 px). **Measured**: collecting the densest 4K screen of the README (29 targets) 0.45 µs (estimate was 10–30 µs; bench row); frame and live budgets unchanged; ReleaseSmall 812 KB. Checked live on Hyprland: labels, narrowing, jumps, `yf` on code (4 lines on both selections), Esc, no-match | `vim/hint_labels.zig`, `style/hint.zig`, `layout/hints.zig` (`collect`, `anchorTop`, `blockTop`, `referenceTop`, `Letters`), `Fragment.key`, `Laid.links_base/runs_base`, `app/hints.zig` (`Hints`, `decide`, `Note`), `FrameState.hint_events`, `Session.resolveHints`, `render/hint_draw.zig`, `draw_list.Kind.gradient/shadow`, `sdl.setClipboard`. 3b (h-scroll mode for wide tables/code) is next |
| 054 | **H-scroll mode: a label per wide container, offsets per clip carried like scroll anchoring, macOS's overlay thumb** (M4 task 3b; the user chose an own label per wide container, 40 px steps with `0`/`$` smooth, the thumb while focused or scrolled, and "Claude writes" the carry policy) | (1) **Targets**: every `Clip` (code block, table) with `scroll_width_64 > width_64` in view is a `scroll` hint target at its top-left (held in the viewport like a code block's copy label), before its block's boxes in document order; a wide code block has both labels. `yf` labels none (`View.scroll_targets`), `F` scrolls as `f`. Links inside a container scrolled sideways move with it, and those scrolled out of its box get no label. (2) **Keys** (`FrameState`): `h`/`l` move 40 CSS px × the layout scale (Chrome's arrow step in a focused scroller), at once as `j`/`k`; `0`/`$` glide to the start/end with §17's 120 ms ease-out (`SmoothScroll`, retargeted the same way); Esc leaves and keeps the offset (Chrome keeps a scroller's position). The title says "-- H-SCROLL -- h l 0 $, Esc leaves". (3) **State** (`app/hscroll.zig`, in `FrameState` beside `scroll_64`; becomes `View`'s in task 5): ≤ `limits.hscroll_blocks_max` (64) `ClipScroll { clip, offset_64 }` with their ranges, oldest first; an entry exists iff its offset ≠ 0 or it is focused; past the limit the oldest unfocused one snaps back (logged). (4) **Across layouts**: a new version (`carry`, inside `drainResults` before the follow-up job refills the old generation) maps each entry's block as scroll anchoring does (same memo key, nearest repeat; else the last block starting at or before its source start), then the same container ordinal in it; a relayout at another width/scale (`rescale`, before the frame) keeps the clip indices and scales offsets by new/old scale. Offsets clamp to the new range; an entry that fits now, has no container, or collides with an earlier one is dropped; a dropped focus ends the mode ("h-scroll closed: its block changed or fits now"). A new file drops all. (5) **Draw** (`block_draw`): rects and texts with a clip shift left by its offset (one scan of ≤ 64 entries per clip change; text culling against the clip already existed); search highlights shift with them. The thumb (`style/scrollbar.zig`): 7 CSS px thick, 2 px inside the bottom and side edges, fully rounded, 50 % black (light) / 50 % white (dark); length the box's share of the scroll width (≥ 2 × thickness), place the offset's share of the travel; drawn over the code block's bottom padding or a table's last row, never layout space. No fade (idle stays 0 %). (6) The loop's "animating" check covers both smooth scrolls (`FrameState.animating`): the live check caught `$` waiting for the next event. **Measured**: frame and live budgets unchanged (4K scrolling p99 ≤ 0.93 ms, 0 allocations; edit-to-photon p50 3.35 / p99 4.44 ms); ReleaseSmall 816 696 B (+4 KB). Checked live on Hyprland: labels, `l`×3 on a table (borders scroll with the cells), `$` animated, a live edit above keeps the offset and the mode, Esc keeps the thumb, light/dark thumbs. Not done: horizontal reveal of a search match inside a scrolled-out region (Chrome's find scrolls the container), the mouse wheel (no wheel input yet) | `layout.document.ClipScroll`, `Clip.scrollMax64`, `layout.hints.Kind.scroll`, `View.scrolls/scroll_targets`, `app/hscroll.zig` (`HScroll`: `focus`, `leave`, `stepBy`, `glideTo`, `tick`, `carry`, `rescale`, `reset`, `synced`), `FrameState.hscroll/animating`, `Session.carryHScroll/syncHScroll`, `hints.Effect.hscroll`, `render.block_draw.Scrolls` + `drawThumb`, `style/scrollbar.zig`, `limits.hscroll_blocks_max` |
| 055 | **Caret mode 4a: glyph-cluster stops, Vim's motions over rendered lines, a Vim block cursor, carried like h-scroll offsets** (M4 task 4a; the user chose the 4a/4b split, Vim's look over Chrome's caret bar, Chrome's copy separators for `y` and whole blocks' source lines for `Y` (both 4b), and "Claude writes" the separator policy) | (1) **Stops** (`layout/caret.zig`, pure): a `Pos { text, byte }` sits on a glyph cluster of `Document.textBytes`: each cluster's first glyph on a line, no hard break, except that a line holding only one (an empty code line) keeps it. Markers and glyphless texts have none. (2) **Motions**: `h`/`l` within the text, across its lines, stopping at its ends (Vim's 'whichwrap'); `0` `^` `$` on the rendered line, `$` skipping a soft-wrapped line's hanging space; `w b e W B E` are Vim's over the text's bytes with Vim's `utf_class` abridged (blank, punctuation, word, Hiragana/Katakana/Han/Hangul runs, emoji), a text's edge acting as a blank, so they cross texts as Vim crosses lines; `{`/`}` the previous/next text's first stop (`{` first to its own); `gg` the first stop, `G` the last line's first non-blank (counts on `gg`/`G` are ignored: the machine can't tell `1G` from `G`). `j`/`k` are geometric: the nearest line below/above whose line box clears the current one, any text but one whose box sits beside the current text's (a cell of the same row: `j` goes to the cell below, not into a taller neighbour's second line), lines level within 1 px ranked by distance to the wanted x; on it, the last stop starting at or before that x. The wanted x is screen x (a container's offset taken off), kept across `j`/`k` (Vim's curswant); `$` wants the line end. Left to right only (RTL runs step backwards; bidi is M9's). (3) **Control** (`app/caret.zig`, `FrameState.caret`): `FrameState` queues caret commands (≤ 16 a batch, the rest dropped and reported) and the app resolves them on the shown layout. `v` takes the first line starting in view, its first non-blank; none: the mode ends ("no text on screen for the caret"). The view follows as Vim's: in view stays; less than half a screen out scrolls by the least; farther is centred; `zz zt zb` place the line; instant. A caret in a wide table/code scrolls its container by the least plus 16 CSS px (`HScroll.reveal`, which adds or drops the entry). (4) **Across layouts**: a new version maps it as h-scroll maps offsets (same memo key → same text ordinal and byte; else the block at its source start, ordinal and byte clamped, snapped; a block without texts → the next text); a relayout keeps text and byte (same IR and bytes), snapped; a new file or no text left ends the mode ("caret mode closed: no text left"). (5) **Look** (§17 `caret_look`): Neovim's `Cursor guifg=bg guibg=fg`: the cell (the cluster's glyphs over the line's text area; an empty line's or hanging space's half the area's height wide) filled with `fg_default`, its glyphs drawn in `bg_default`; no blink (idle stays 0 %). Visual mode reports "not yet" and stays in caret mode until 4b. **Measured**: `j` from top to bottom of the README 976 keys at 0.36 µs, `w` through it 10 252 keys at 0.26 µs (bench rows; estimate was ≪ 100 µs; both walks reach the end); frame and live budgets unchanged; ReleaseSmall 832 808 B. Checked live on Hyprland: `v`, `j` into and through a code block, `$` revealing a wide line's end with the thumb, `0` back, `w`, Esc, and a paragraph inserted above the caret on disk (it stays on its letter) | `layout/caret.zig` (`Pos`, `Cell`, `snap`, `step`, `lineEdge`, `word`, `vertical`, `blockStep`, `documentEdge`, `firstVisible`, `cell`, `lineSpan`, `screenX`), `app/caret.zig` (`Caret`, `follow`, `place`, `reveal`), `HScroll.reveal`, `FrameState.caret/caret_events/caretTo/scrollSettled`, `Session.resolveCaret/carryCaret/syncCaret`, `block_draw.Highlights.caret`, `text_draw.Marked.caret_cluster`, bench rows "caret: j/w through the README". 4b (visual mode, `y`/`Y`, primary selection) is next |
| 056 | **Visual mode and yank 4b: Chrome's copy text from an IR walk, generated content flagged on glyph runs, primary follows the selection** (M4 task 4b; the user chose primary updated live once a frame, no trailing newline for a linewise `y`, and "Claude writes" the `Y` span policy: min..max) | (1) **Selection** (`layout/selection.zig`, pure): the caret's `anchor` (where `v`/`V` started; `V` after `v` keeps it) and the caret, ordered by (text, byte). Charwise takes both ends' clusters (`caret.clusterEnd`); linewise from the first line's start to the last line's last stop (`$`'s: no hanging space or hard break), and an end in a table cell widens to its whole row (the cells share the screen line: found by the live check, `V` on a row stopped after its first cell). `o` swaps the ends; `y`/`Y` leave visual mode with the caret on the earlier end (Vim's). Both ends are carried across versions and relayouts as the caret is (a lost anchor collapses onto the caret). (2) **`y`** (`layout/yank.zig` `renderedText`): measured first with `tools/chrome-yank.sh` (`getSelection().toString()` after selecting all of GitHub's HTML) on the 10 M2 fixtures; one model fits all: innerText's required line breaks, entering a block 1, leaving a GitHub `<p>` 2 (outside a tight list item: alert titles and footnote paragraphs included), other blocks 1, a tight paragraph and a cell none, a cell after a sibling a tab; merged as a maximum, dropped at both ends. Separators come from walking the IR in pre-order between the owners of two consecutive texts (new `Text.box`, set in one pass per laid block and rebased by the memo copy), so blocks without text (an empty code block, padded cells: `only one\t\t`) count. Generated content isn't copied: GitHub's footnote brackets (`::before`/`::after`) are flagged on their spans and glyph runs (`lines.Span/Run.generated`; the memo copies runs verbatim, nothing to rebase), and U+FFFC placeholders (a checkbox, the list a back-link follows) drop while their white space stays (` unchecked`, `\n ↩`, as Chrome). Entering the footnotes section writes GitHub's hidden `h2` "Footnotes". All 10 fixtures equal Chromium byte for byte (test), plus partial ranges (cells, rows, brackets, the heading). Too large for `limits.clipboard_bytes_max`: an error and a note, never a cut copy. (3) **`Y`** (`sourceSpan`): the whole source lines from the earliest to the latest leaf block the range touches (an alert title: its first line; a back-link line: its definition's label line); one slice of the source. Footnote definitions can sit anywhere in the source, so a range crossing into them may take lines drawn elsewhere (accepted: simplest, the user may overrule). (4) **Clipboard**: `y`/`Y` set the clipboard and primary (§17); while visual mode lasts, `Session.publishPrimary` rebuilds the text and sets only primary when an end, the kind or the layout changed, at most once a frame (SDL copies it: its internal malloc, the flagged exception). (5) **Look**: §17's Neovim `Visual` grey (`theme.visual_light/dark`) under the selected bytes of each text (`block_draw.drawBytes`, shared with search matches, drawn over them as Vim does), the text keeping its colour, the block cursor at the caret end; the title shows Vim's `-- VISUAL --` / `-- VISUAL LINE --` until task 5's status line. **Measured**: `y` of the whole README 0.05 ms (0.96 ns/byte, 50 145 bytes; estimate 50–100 µs; bench row); frame and live budgets unchanged (4K scrolling p99 ≤ 1.06 ms, 0 allocations; edit-to-photon p50 3.50 ms); goldens unchanged; ReleaseSmall 838 584 B (+5.8 KB). Checked live on Hyprland (dark and light): `v` `j` `e` then primary and `y` (`Tables\nA small table:\n\nName\tValue`), `V` on a row (`two\t2`), `Y` (8 source lines), `o` `y` | `layout/selection.zig` (`Kind`, `Range`, `range`, `bytesOf`, `before`), `layout/yank.zig` (`renderedText`, `sourceSpan`), `layout.caret.clusterEnd/lineStart`, `Text.box`, `lines.Span/Run.generated`, `Caret.anchor/visual/startVisual/endVisual/swapEnds/range/endVisualAtStart`, `FrameState.CaretEvent.visual/visual_leave/swap_ends/yank`, `Session.followCaret/yankSelection/publishPrimary`, `sdl.setPrimarySelection`, `block_draw.Highlights.selection`, `tools/chrome-yank.sh` + `chrome_yank.js`, `tests/reference/*.yank.txt`, bench row "yank: the whole README's text". Task 5 (docs, views, tabs, windows) is next |
| 057 | **Status line 5a: one always-on row, Vim's messages and ruler, shaped only when its text changes** (M4 task 5a; the user chose the 5a–5d split of task 5, an always-on row over an auto-hiding HUD or Neovim's two rows, and "Claude writes" the ruler position) | The title echoed the `:`/`/` line, mode messages and notes since M4 task 1, but the user's Hyprland draws no title bars, so none of it was visible; `:ls` (5b) and the tab model need a surface too. (1) **Look** (`style/status.zig`, §17 `status_line`): a 24 CSS px row at the window's bottom, scaled by the display scale but not the zoom (chrome, as a browser's); Primer's `canvas.subtle` (`bg_muted`) under a 1 px `border.default` rule; the body font at 12 px; left text `fg.default`, errors `fg.danger` (Vim's `ErrorMsg`), right text `fg.muted`. (2) **Content** (`app/status.zig` `compose`, pure): left, newest first: the open `:`/`/` line, a hint's note, a failed command (Vim's numbered messages, E492/E518/E474/E488/E471/E35; shown until the next key, as hint notes), the mode message (entering a mode replaces the last search's message, as in Vim), the search's note. Right: the path (`~` for `$HOME`), `[deleted]`, `[layout failed]`, Vim's ruler position: `All`/`Top`/`Bot`/`NN%`, `get_rel_pos` over pixels (above × 100 / (above + below), floored). (3) **Placement** (`layout/status.zig`, pure): each text shaped as one unwrapped line; the right part right-aligned in at most half the row, clipped at its start (a long path keeps its file name); the left part clipped a 16 px gap before it, and a typed line too wide moves left so its end (the cursor) stays in view; the line box centred under the rule on a whole pixel. (4) **Frame**: `FrameState.viewSize()` is the window minus the row (page keys, scroll max, cursor sync use it); `Viewport.status` is drawn last and opaque, so nothing of the page shows under it; headless renders and prefetch passes have none (goldens unchanged). `Line.update` re-shapes only when the texts, width or scale changed (a hash): while scrolling the percentage changes, so the frame bench now composes and re-shapes it every frame. The window title is "mdr — <file name>" (compositor window lists). **Measured**: 4K scrolling p50 0.23 → 0.24 ms, p99 ≤ 0.65 ms, 0 allocations; edit-to-photon p50 3.73 / p99 4.35 ms; ReleaseSmall 851 KB. Checked live on Hyprland (dark and light): `:set bg`, E486 and E492 in red, `G` → `Bot`, `-- VISUAL LINE --` over a search's error | `style/status.zig`, `layout/status.zig` (`layoutStatus`, `heightPx`), `render/status_draw.zig`, `app/status.zig` (`position`, `compose`, `Line`), `FrameState.status_line/viewSize/status_dirty` (was `title_dirty`), `Session.statusRow/noteCommand/command_note`, `Options.home`. The tab bar (5c) will take its row from `viewSize` the same way |
| 058 | **Docs and views 5b: a document table of `docs_max` slots reserved at startup, one `View` per window, Vim's buffers** (M4 task 5b; the user chose: going back to a document lands where the view left it, a full table unloads the least recently shown hidden document, `:ls` as Vim's message rows, zoom per window) | (1) **Table** (`app/docs.zig`): `Buffers` (pure: Vim's buffer numbers from 1, never reused; absolute resolved paths; a shown-tick per slot; `find`, `byNumber`, `match`, `step`, `first`, `claim`) and `Doc` (the slot's `DocumentView` and its live-update state: `gone`, the streamed nvim buffer, `cursor_line`, stamps, and `Place`). All 64 slots are reserved at startup (address space only, measured 0.52 ms; cold start A/B 48.2 vs 48.5 ms median); the table is one startup allocation. Hidden documents stay loaded and watched; a new version of one is shown into it (laid out at its last width) and moves its `Place` as it would move a view. (2) **View** (`FrameState.View`): the doc it shows, scroll, scroll max, smooth, h-scroll and caret. Leaving a document parks its scroll and h-scroll offsets in the document's `Place` (Vim's last position per buffer); hints, caret, visual and h-scroll mode end (they belong to the layout left). Search pattern and `hlsearch` stay global (Vim's); results follow the layout serial. (3) **Shared counters**: the atlas epoch, the dirty rectangles and the layout serial moved from `DocumentView` to `TextSystem`, so the glyph cache's clock never runs backwards on a switch and a serial is unique across documents (hints, caret, search results and prefetch made on one document's layout never pass for another's). (4) **Opening**: an OPEN or `:e` of a file not in the table claims a slot (a free one, else the least recently shown slot that isn't shown, waiting to be shown or loading; unloaded with an `unloaded buffer N` message and a log line), watches it, parses it, and the view switches only when its first version is in (the previous document stays on screen until then; a failed first read drops the slot with E484). An OPEN of an open file shows it and reloads it unless nvim streams it; FOCUS shows its document; BUFFER/CURSOR/CLOSE apply to their document, shown or hidden. Until 5d's routing every OPEN goes to the one window. (5) **Commands**: `:e {path}` (relative to the shown document's directory, `~/` from `$HOME`, resolved and checked as `mdr file.md` does: a realpath and a stat on the UI thread, a few µs, never in the frame loop), `:b {n}` (E86), `:b {name}` (Vim's `buflist_findpat` order: whole name, file-name prefix, path suffix, substring; E93/E94), `:bn`/`:bp` (number order, wrapping; two in one batch add up), `:ls`. Messages (`docs.Message`) last until the next key, errors in `ErrorMsg` red. (6) **`:ls`**: Vim's `buflist_list` rows (`{n:3} {%#}{ah}   "name"`, padded to column 40, `line N` = the source line of the block at the view's top) above the status line, which says "Press any key to continue" in `fg.success`; shaped once in the mono family (columns line up), drawn over the page; any key dismisses them and runs. Rows that don't fit the window's height aren't drawn (the oldest; Vim would page them). **Known limits**: one layout per document, so a second view at another width (5c) lays it out again (2.6 ms warm, README; lifted by ADR-060's lanes); the daemon's empty document sits in slot 0 without a number. **Measured**: 4K scrolling p99 ≤ 0.73 ms, 0 allocations; edit-to-photon p50 3.69 / p99 11.54 ms; open in a running instance median 2.5 ms; goldens unchanged; ReleaseSmall 872 120 B (+21 KB). Checked live on Hyprland: `:e`, `G`, `:bp`, `:bn` back at `Bot`, `:b 2`, `:ls` (flags and columns), E86, an OPEN from a second `mdr` (buffer 5, shown 6.2 ms after its OPEN) | `app/docs.zig` (`Buffers`, `Doc`, `Place`, `Message`, `StreamedBuffer`), `FrameState.View/BufferRequest/requestBuffer/bufferArgument`, `Session.table/slot/content/openDoc/showWhenLoaded/showDoc/dropUnloaded/runBufferCommand/edit/openListing/topLine`, `editPath`, `lineOf`, `TextSystem.epoch/takeDirty/nextLayoutSerial`, `DocumentView.reset`, `layout.status.Listing/layoutListing`, `status_draw.drawListing`, `status_mod.composeListing/Listing`, `Viewport.listing`. Tabs (5c) give each tab its own `View` |
| 059 | **Tabs 5c: the active tab's view in the window, the others parked; GitHub's UnderlineNav as the tab bar** (M4 task 5c; the user chose GitHub's UnderlineNav look and "{n} {file name}" labels (§17 `tab_bar_look`, `tab_label`), and asked Claude to write the tab policy) | (1) **Model** (`app/tabs.zig`, pure): `Tabs(View, tabs_per_window_max)` holds every tab's view; the active one's lives in `FrameState.view` (its entry in the array is stale), as Vim keeps the current tab page's windows in its globals (`firstwin`, `curwin`). A switch is two 912 B copies, and the ≈ 170 places that read or move the shown view stay as they were. The 64 parked views make `FrameState` 60 KiB, so the event loop's per-iteration `before` copy now keeps only the four fields it compares. (2) **Vim's rules** (`window.c`), tested: `:tabnew` inserts after the current tab; `gt` steps forward and wraps, `{n}gT` back n, wrapping; `{n}gt` past the last goes to the last (`goto_tabpage`); closing hands over to the right neighbour, or the new last tab (`alt_tabpage`, default `'tabclose'`). (3) **Commands** go through the buffer commands' channel, now `FrameState.ViewRequest` (renamed from `BufferRequest`), so a `:b` typed after `gt` in one batch goes to the tab `gt` went to; a key repeat adds up (`gt gt` = 2 steps, `q q` closes 2). `:tabnew` shows the same document where the view stands (Vim's `:tab split`); `:tabnew {path}` then runs `:e` in the new tab, and a path refused at once (E484) closes it and goes back to the tab it was typed in. `q`/`:q` close the tab; the document stays loaded and keeps where the tab left it (`Place`); the last tab closes the window, as its close button does (5d decides what that means for the daemon). Over 64 tabs: a message, nothing opens. (4) **Switching** (`Session.leaveView`/`enteredView`, shared with `showDoc`): hints close, hint, caret, visual and h-scroll mode end, a running animation lands on its target, the caret leaves; the search's current match and the published selection reset. An OPEN, FOCUS and a pending `:e` show in the tab active when they land (5d routes them). (5) **Live updates**: a new version moves every view of its document: the active tab's, each parked tab's and its `Place` (`DocumentView.showNextAll` captures an anchor per scroll before the layout and restores each after it; `showNext` is the one-view case). Nothing a parked tab shows is unloaded (§17 `buffers_full`); `:ls` says `a` for a document any tab shows, `h` otherwise. (6) **Tab bar** (`style/tab_bar.zig`, `layout/tab_bar.zig`, `render/tab_bar_draw.zig`, `app/tab_bar.zig`): shown with two or more tabs in a window with chrome (headless renders: none, goldens unchanged); `FrameState.tabBarHeightPx()` comes out of `viewSize()` and `Viewport.top_px` moves the page's origin down (code clips, hint labels and h-scroll thumbs follow from that one origin). One shaped line, a span per label with Primer's item padding as the span's insets (`Span.inset_start_64/end_64`) and the gap after it; the active label bold (GitHub's 600) in `fg.default`, the others `fg.muted`; the underline is the active item's box (text + padding), 2 px, rounded, its bottom on the row's `border.default` rule; colours from @primer/primitives 11.10.1 (`#fd8c73`, `#f78166`). Labels that don't fit move the line left just enough to show the active item (Vim's tabline). Shaped again only when the hash of labels, active tab, width and scale changes; a document deleted in another tab redraws its label (`Session.tabsGone`, a bit per tab). **Measured**: 4K scrolling p50 0.25 / p99 0.63 ms, 0 allocations; edit-to-photon p50 3.52 / p99 9.28 ms; open in a running instance median 3.7 ms; cold start median 67.1 ms (load noise, as in 5b); ReleaseSmall 939 752 B. Checked live on Hyprland (dark): `:tabnew path`, `:tabnew`, `gT`/`gt` keeping each tab's scroll (`Top` vs `Bot`), `q` to the new last tab, `:ls` (`#a`, `%a`), the bar gone with one tab, `q` on the last tab closing the window, a live edit inserting 21 blocks above a parked tab's view (it reopens on the same block), `:tabnew nope.md` (E484, back on its tab) | `app/tabs.zig` (`Tabs`, `gotoIndex`, `stepIndex`, `afterClose`), `app/tab_bar.zig` (`Bar`, `Label`, `composeLabel`), `layout/tab_bar.zig`, `render/tab_bar_draw.zig`, `style/tab_bar.zig`, `FrameState.tabs/tabBarHeightPx/ViewRequest/requestView/requestArgument`, `Session.leaveView/enteredView/parkPlace/gotoTab/newTab/closeTab/tabShowing/tabBarRow/tabsGone/runViewCommand`, `Session.edit` returns whether it was refused, `DocumentView.showNextAll/scroll_views_max`, `Viewport.top_px/tab_bar/tab_underline`, `docs.Message.tabs_full`, `status_mod.ListingEntry.visible` |
| 060 | **Layout lanes 5d-1: a document keeps one layout per window that shows it, each memo-laid out on a live edit** (M4 task 5d-1; the user chose to split 5d into lanes then windows, up to `windows_max` lanes, and the routing and closing policy of §17 `open_routing`, `last_window`, `theme_scope` for 5d-2) | (1) **Why** (measured before the choice): one layout per document (ADR-058's known limit) would make two windows of different widths showing an edited document lay it out in full for one of them on every version and then again for the other: ≈ 13 ms each on the 200 KB document (67 ns/byte, estimated from the README's 3.28 ms), so ≈ 15–27 ms per edit against the 16 ms p99 budget, and every other view's scroll anchored in the wrong layout. (2) **Lanes** (`limits.layout_lanes_max` = `windows_max`; the control plane gives each window one, 5d-2): a `Generation` keeps lane `lane`'s layout in `document` and the others in `parked` (its entry for `lane` stale), as ADR-059 keeps the active tab in `FrameState.view`, so the ≈ 150 readers of `shown().document` are unchanged. `DocumentView` parks its per-layout fields the same way (`LaneState`: laid width and scale, page, error, failed width/scale, serial; `selectLane`, `releaseLane`, `laneStateOf`). A lane reserves its arena on its first layout (address space; `layout.Document.InitError` joins `LayoutError`) and keeps it, touched pages included, across versions and releases. (3) **Only the front is reordered**: `selectLane` swaps structs in the shown generation; the back one, which a worker may be filling, is reached by lane id (`laneDocument`, `laneMut`). A worker's parse carves the arrays of the back's `document` lane (`sizeLane`; a bit per lane says which are carved for the generation's IR, cleared with it); `showNextAll` carves the others on the UI thread. (4) **A new version** (`showNextAll(scrolls: []LaneScroll)`): every lane with a layout is laid out reusing its own previous layout's unchanged blocks, each scroll is anchored in its own lane before and restored there after, the serials renew per lane; a scroll in a lane without a layout is left as it is; any lane failing leaves everything as it was (the error is that lane's). A released lane isn't laid out by new versions and is carved and laid out in full on its next use. h-scroll and caret carry between the old and new layout of their own lane (`carryHScroll`/`carryCaret` take it). `scroll_views_max` is now a tab in every window and the place (1025). Until 5d-2 every view is in lane 0. **Measured**: the README edit re-laid out in a 2nd lane at 1.25×: 0.09 ms (lane 0 at 1×: 0.11 ms; both 0.20 ms, a whole layout 2.55–2.69 ms); edit-to-photon p50 3.46 / p99 10.03 ms (memo layout + swap stage 0.74 vs 0.73 ms at HEAD); cold start median 60.6 ms; open in a running instance 2.8 ms; 4K scrolling p99 ≤ 0.73 ms, 0 allocations; `Document` 736 B, so a `Generation` holds 12.3 KiB more and the startup table 1.6 MiB more address space: RSS on the README 53.0 → 53.4 MB; goldens unchanged; ReleaseSmall 941 336 B | `document_view.Lane/lanes_max`, `Generation.parked/lane/made/sized/sizeLane/laneDocument/laneMut/selectLane`, `DocumentView.lane/lanes/LaneState/LaneScroll/selectLane/releaseLane/laneStateOf/layoutLane/swapGenerations`, `limits.layout_lanes_max`, `Session.Follows.lanes`, bench row "re-layout, the same edit in a 2nd lane" |
| 061 | **Windows 5d-2a: a table of `windows_max` window slots reserved at startup, one shared quad pipeline, each window's lane its slot** (M4 task 5d-2a; the user chose to split 5d-2 into windows (2a) and OPEN routing with the daemon's last window (2b), Vim's shared search (§17 `search_scope`), `:win` alone copying the view (§17 `win_no_path`), and Claude writing 2b's routing policy) | (1) **Model**: `Window` (app.zig) holds what was window-scoped in `Session` (search matches and note, hints, the command/buffer notes, the status line, `:ls`, the tab bar, the alternate buffer, `pending_show`, the frame's shortfall and prefetch state, the published primary selection) plus its `FrameState`, SDL window and swapchain. `windows.zig` (`Table`, pure) says which slots are open, maps SDL window IDs to slots and keeps the focus order (`noteFocus` on SDL's new `window_focus_gained` and on open; `lastFocused`). A slot's index is its layout lane (ADR-060). All 16 slots' buffers are reserved in `Session.init` (≈ 131 KiB each, the search arenas as address space); opening a window allocates nothing. The ≈ 40 `Session` methods that took the `FrameState` take the `Window`; those that only touched window state moved onto it (`leaveView`, `setBufferNote`, `setHintNote`, `noteCommand`, `leaveCaretMode`). Every read of a window's layout goes through `Session.viewIn(win)` (selects its lane). (2) **Loop** (`runWindow`): draw each open window that wants a frame (`drawWindow`); block for events (poll only while a window catches up on glyphs, wait one refresh at most while one animates); route each event to the window it names (`dispatch`; an event outliving its window is dropped; `.system_theme` to all; `.quit` ends the process); run each window's commands (`runCommands`); share the search and the theme mode (`shareSearchAndMode`: the window that changed them hands them to the others, which draw again); `:qa`; open a `:win`; close the windows asking to; then one `onWake` for every window (IPC, watcher, `drainResults` following every window's views in their lanes, raster acceptance) and each window's notes and title (`afterEvents`). (3) **One pipeline**: `QuadRenderer` is built for the first swapchain; a new window whose swapchain format differs is refused (logged, the asking window says so), never drawn wrong. (4) **`:win [path]`**: the path is resolved first in the asking window (`resolveEdit`, split from `:e`; a bad path is refused there and no window opens), then the window opens with a copy of the view, whose scroll moves to the new lane through `DocumentView.convertScroll` (the block at the top, the offset in proportion to its height); a full table of windows is a status-line message. A place left in one window and shown in another converts the same way (`docs.Place.lane`, `convertArrived`); a lane is released when its window no longer shows the document and the place isn't there (`releaseUnused`), and every lane of a closing window is released (a place left there keeps its scroll as it is). (5) **Close**: `q` on a window's last tab or its close button closes that window (its view's place kept, the slot freed); the last window still ends the process until 5d-2b (`SDL_HINT_QUIT_ON_LAST_WINDOW_CLOSE` is off, so closing is ours); `:qa` ends it at once. **Measured**: `:win` opens in 17.9–19.1 ms on Wayland (window + swapchain + the copy's layout of AGENTS.md at the new size), 24.6–27.9 ms under XWayland; RSS on the bench README 51.3 → 52.1 MB (A/B, ReleaseFast, 3 runs each: the slots' default fields are written at startup); cold start median 59.3 ms; open in a running instance 3.3 ms; edit-to-photon p50 3.49 / p99 9.30 ms; 4K scrolling p99 ≤ 1.29 ms, 0 allocations; ReleaseSmall 954 648 B; goldens unchanged. Live (Hyprland): `:win`, `:win path`, `q` closing the first window while the second stays, `/lane` in one window then `n` in the other ([2/5] there), `:set bg=light` in one switching both, a hand-off OPEN going to the last opened window, the daemon's hidden window mapped by an OPEN then `:win`, `:qa` with two windows, SIGTERM | `app/windows.zig` (`Table`), `Window`, `Display`, `WindowRequest`, `Session.windows/slots/shared_search/mode/system_scheme/viewIn/openWindow/openWindowFor/closeWindow/closeRequested/dispatch/runCommands/shareSearchAndMode/afterEvents/drawWindow/convertArrived/releaseUnused/showing/resolveEdit/showPath/requestWindow`, `DocumentView.convertScroll`, `docs.Place.lane`, `docs.Message.windows_full/cannot_open_window`, `FrameState.close` (was `quit`), `ViewRequest.window_new/quit_all`, `sdl.Event.window_focus_gained` |
| 062 | **OPEN routing as Vim's `:drop`, and a daemon hides its last window** (M4 task 5d-2b; §17 `open_routing` and `last_window` are the user's, the routing details are Claude's, which the user asked to write and may overrule) | (1) **Routing** (`app/routing.zig`, pure, a test per case): an OPEN or FOCUS goes to a tab already showing its file in any window, made active; else to the active tab of the last focused window. Claude's choices: a window's active tab (on screen) before a parked one (a tab switch), ties to the most recently focused window; within a window the active tab, then tab order; a window still loading the file (`pending_show`) counts as showing it in its active tab, so a second OPEN of a slow file isn't opened twice. `raise` when the OPEN asks for focus (FOCUS always); Wayland compositors may refuse to move focus (focus-stealing prevention), as before. nvim's auto-follow (an OPEN without focus) takes the same path: a parked tab is switched to, no window raised. `Session.route` collects every window's tab documents on the stack (2 KiB, ≤ 16 × 64 compared: per request, not per frame). (2) **`new_window`**: a new window even if a tab shows the file (it asked for one), unless no window is mapped (the daemon's hidden window is mapped instead, else it would stay hidden for ever) or every slot is taken (routed as without the flag). The window is opened by the loop after `onWake` (`openRequestedWindow`, it needs the GPU), reusing `:win`'s creation (`createWindowFrom`); it draws nothing until the file is shown (`awaiting_open`), and if it can't be opened the file shows in the last focused window. A second one in the same batch is routed as without the flag. Nothing sends the flag yet (the CLI and the plugin don't): it is covered by the unit test only. (3) **Last window**: in a `--daemon`, closing every window (close button, `q` on the last tab) closes all but the last focused, which is hidden (`sdl.Window.hide`, `Window.mapped = false`; window and swapchain kept, its tabs too) and mapped again by the next OPEN or FOCUS (`Wake.show`); an instance started by `mdr file.md` ends. `:qa` and SIGINT/SIGTERM always end the process. **Measured** (Hyprland, Debug): the daemon's re-shown window showed a new file 6.4 ms after its OPEN (same SDL window, no swapchain claim); OPEN to a parked tab of another window 4.9 ms; bench: open in a running instance 2.6 ms, edit-to-photon p50 3.86 / p99 4.38 ms, cold start 55.5 ms, 4K scrolling p99 ≤ 2.44 ms, 0 allocations; ReleaseSmall 956 760 B | `routing.route/WindowTabs/Open/Route/Tab`, `Session.route/routedTab/openRequestedWindow/createWindowFrom/hideWindow`, `WindowRequest.open_doc`, `closeRequested(…, daemon)`, `sdl.Window.hide` |
| 063 | **Links 6a: Vim's jumplist per view, anchors stored as scroll anchors, local `.md` links like `gf`, `/` from the git root** (M4 task 6a; the user chose the 6a/6b split, Vim's default jumplist model (§17 `jumplist`), GitHub's repository root for `/` links (§17 `root_links`) and refusing runnable files for 6b (§17 `local_files`); the rest is Claude's) | (1) **Jumplist** (`app/jumplist.zig`, pure, a test per Vim rule): `View.jumps`, 100 entries (`limits.jumplist_entries_max`, Vim's), 32 B each (3.2 KB a view, copied with it: two copies a tab switch). A jump appends where it left from (an equal earlier entry goes: Vim's clean-up, done on every append); `C-o` at the end first saves where the view is; a step past either end does nothing; a jump after `C-o` appends at the end and keeps the entries ahead. Jumps: `gg G {n}%` (marked by `FrameState` at the view's landing, an animation's target, queued ≤ 16 a batch, more is a status-line error), `{ } [[ ]]`, a committed `/`/`?` that found something (from where it started), `n N`, an anchor/footnote/back-link hint, a local `.md` link, `:e`/`:b`/`:bn`/`:bp` to another document. Not jumps: nvim's auto-follow and OPENs (they'd flood it), `C-d`/`C-f` and `j`/`k` (as Vim). (2) **Entries are scroll anchors** (`Jump = { doc, scroll_anchor.Anchor }`), not scroll offsets: a live edit, a resize or a zoom since the jump lands on the same block; "the same position" is the same block at the same offset. A document leaving the table (LRU eviction) drops its entries from every view, parked tabs included (Vim drops a wiped buffer's). (3) **Landing**: a `Window.pending_jump` (an anchor, or a link's `#fragment`, ≤ 1 KiB) is landed by `drawWindow` once its document is shown and laid out in the window's lane; one path for `C-o` within a document, `C-o` into another one (shown through `showWhenLoaded`) and `other.md#frag`. A pending jump whose document the window no longer goes to is dropped. (4) **Local `.md` links** (`app/links.zig`): the path before `?`/`#`, percent-decoded (a bad escape or a decoded NUL is refused), relative to the linking document's directory; a leading `/` starts at the nearest directory above holding `.git` (a stat per level, on the keypress), or `/` outside a repository; then `:e`'s checks (`resolveExisting`). `f` opens it in the view as a jump; without a `#fragment` it lands where the view last left that document (§17 `buffer_return`). `F` opens a tab split off the view (Vim's `:tab split`, so the jumplist is copied) and edits it there; `F` on an anchor, footnote or back-link jumps in such a tab too (a browser's new tab). (5) External links and other local files still say "not yet" (task 6b) | `app/{jumplist,links,frame_state,app,hints,status}.zig`, `layout/hints.zig` (`percentDecode` public), `limits.zig` |
| 064 | **External links 6b: `xdg-open` behind a scheme allow-list, spawned by a double `fork`/`execve` from startup buffers** (M4 task 6b; the 6a/6b split and §17 `local_files` — xdg-open for local non-Markdown files except runnable ones — were the user's; the rest is Claude's) | (1) **What may open**: only `http`, `https` and `mailto`, the scheme matched case-insensitively (RFC 3986) and lowercased before the handler sees it, because `xdg-open`'s script compares it case-sensitively. Every other scheme the IR classes external (`file:`, `javascript:`, `vscode:`, `data:`, …) is refused on the status line, and so is a network-path reference (`//host/x`): it is external in the IR but has no scheme, mdr has no base URL to resolve it against, and an implicit https isn't on the allow-list. (2) **Local files**: the path rules of 6a (`links.split`, percent-decoding, relative to the document, `/` from the git root), then `realPathFile`, so the handler gets an absolute path with symlinks resolved and no argument can start with `-`. The resolved path's `stat` (which follows symlinks: a symlink to a program is a program) refuses anything that isn't a regular file, and any runnable file — any of the three exec bits, or a `.desktop` name (GitHub's installers have none) — per §17: a document may not launch a program. Missing files, bad escapes and arguments over `limits.open_argument_bytes_max` (4 KiB) each get a status-line message. (3) **Spawning** (`platform/xdg_open.zig`, the only module that forks): `xdg-open` is looked up on `PATH` at `Session.init` (a few stats; `std.c.getenv`, whose libc-live block ADR-016's `setenv` updated), never in a frame. Following a link builds one NUL-terminated argument in a fixed `Session` buffer (zero allocation in input handling), then forks; the first child forks again and exits at once, so the handler is nobody's child (zathura on Hyprland blocks until its window closes; mdr must not wait for it). The grandchild `setsid`s (Ctrl-C in mdr's terminal doesn't reach the handler), closes every descriptor ≥ 3 (`close_range`; a loop fallback for older kernels), so it can't hold the IPC socket, the lock file, the watcher or the GPU open, and `execve`s `{xdg-open, argument}` — never a shell. The UI thread reaps the middle child with `waitpid` (microseconds: it exits immediately): no zombie, no blocked input. `std.process.spawn` was rejected: it allocates from the Io's arena and forks anyway. Fault model: no `xdg-open` → "not opened: no xdg-open on PATH"; fork failure → "xdg-open could not start (see the log)"; failure after `execve` (the program vanished since startup) → one line on stderr, no UI message. | `platform/xdg_open.zig` (`find` + `spawn`, 3 tests: PATH order with an executable and a plain file, a real `/bin/sh` script proving argv and the detached grandchild, `NotFound`); `links.scheme`/`allowedScheme`/`fileProblem` (pure, tested); `hints.Effect.open_uri`/`open_file` replacing `not_yet_open`, six note kinds; `Session.openUri`/`openFile`/`stageOpenArgument`/`spawn`; `limits.open_argument_bytes_max`. Live (Hyprland, a fake `xdg-open` first on `PATH` so no browser opens): one link per document, `f` then its label — `https://…` and `MAILTO:` reached the handler and came back `https://…` / `mailto:…`; `javascript:`, `file:`, `//host/x`, a missing path, a 0755 script, a `.desktop` and a directory never did; a regular `notes.txt` arrived as its absolute path; the handler's `/proc/self/fd` held only 0–2 plus its own, its ppid was not mdr's pid and its session was its own, mdr had no children and the system no zombies. |
| 065 | **Marks, the `gO` outline and `za`'s dependency** (M4 task 7; the user chose Vim message rows, fuzzy filtering with `C-n`/`C-p`, `:marks` in the same rows, and keeping `<leader>t`; the rest is Claude's) | (1) **Marks** (`FrameState.Marks`): `m{a-z}` stores the viewport's landing place as a `{doc, scroll_anchor.Anchor}` in the view (DESIGN §9's object model), so a live edit, resize or zoom since the mark still lands on the same block; `'{a-z}` pushes where it leaves from on the jumplist (Vim's), then lands through `Window.pending_jump`. A mark names its document: `'a` in another document says `E20: mark a not set (in this document)` (Vim's buffer-local lowercase marks; §17 `marks_look`). The machine queues mark events (`mark_events`) that the app resolves against the shown layout; a burst past 8 is a status-line error. `:marks` (`app/status.composeMarks`) lists each set mark as `{letter} {line:>5} {source line}` (another document's path when the mark isn't from the shown one) in the `:ls` rows, and any key dismisses them. (2) **`gO`** (`app/outline.zig`, pure): opening copies the first `limits.outline_entries_max` (128) headings of the shown IR once — level, source line, up to 96 bytes of rendered-ish text (runs' text/emoji, a space for a break; inline HTML and images wait for M5) — and records the layout serial. Typing appends to a byte filter and re-filters by case-insensitive ASCII subsequence (`C-u` is unbound); `C-n`/`C-j` step down and `C-p`/`C-k` up, clamped; Enter lands the selected heading's top (a jump; the block's `Laid` top in the shown layout), Esc closes. The rows are Vim's message area over the page (`gO` header, indented by level, the selected row in Neovim's `Visual` grey, scrolling to keep it in view; §17 `outline_look`, `outline_keys`), shaped by the `:ls` renderer; the status line shows `-- OUTLINE -- {filter}`. A layout change closes it with a note, as hint mode's positions belong to the layout they opened on. A document with no headings leaves the mode and says so. (3) **`za`** is reported as M5's: cmark leaves `<details>` as a raw HTML block and the IR has no details/summary content yet (M5's tokenizer), so the key shows `not yet: <details> parsing arrives with M5's HTML subset` rather than inventing a toggle (ADR-069 implements it). (4) **Theme**: `<leader>t` stays where §17 put it; the vim machine already emits `theme_cycle` (ADR-050) and `shareSearchAndMode` hands the mode to every window (ADR-061), checked live. Input handling stays allocation-free: `runWindow` asserts the counting allocator is unchanged across a batch's dispatch and `runCommands`. | `src/app/{frame_state,outline,status,app,document_view}.zig`, `src/vim/{machine,cmdline}.zig`, `src/render/status_draw.zig`, `src/limits.zig`, docs |
| 066 | **Images 1b: image runs become atomic boxes, the size table resolves them, and an unknown image's placeholder is measured from its label** (M5 task 1b; §17's placeholder/broken look is the user's; the box and label mechanics are Claude's) | (1) **IR and table**: `src/layout/images.zig` maps each `ir.Doc.images` index to `{status, intrinsic, attribute}`; `resolve` prefers HTML attributes, fills a missing dimension from the intrinsic ratio, and caps at `max-width: 100%` (the content width, ratio kept), in 1/64 physical px at the display scale. `Document.images` is input data, not IR; `images.generation` is part of the memo's reuse condition, so a finished decode re-lays out only from a new generation (1c/3 fill it; the app leaves it empty in 1b, so every image is a pending placeholder). (2) **Layout**: an image run is one atomic inline span whose `box` is the reserved box (bottom on the baseline, so the line grows by the image plus the strut's descent, as Blink does); when no size is known, `assemble` shapes the label in `Document.label_text` with the layout's own line buffers and makes the box the label's size plus 6 px padding, at most the content width, so no arbitrary default is invented. `document.zig` lays the label out again as a marker text (`Text.marker`, search/yank skip it), centres it in the box and clips it to the box (inside a table the table's scroll clip wins, so a wide table moves the label with its cell); `fragments.zig` adds the `img` fragment (key: the enclosing link's, else `image_key_bit | index`) and one placeholder rect (`bg_muted`, 1 px `border_default`, 6 px radius; `border_danger_emphasis` when broken). (3) **Hints**: an image inside a link targets the link; a standalone image targets its source (`f` opens it with the desktop, `yf` copies it). A broken image's hint does not open anything and says `missing`/`undecodable` on the status line (§17 `image_broken`). (4) **Costs**: each image reserves one label text, one clip, one fragment and one rect in `Sizes`; an unknown image costs one extra shaping pass (only while its size is unknown); no allocation, and the frame loop only draws the results. The alt text of an image with a reserved box is not part of the rendered text (a known difference until images carry their alt into selection, §18). |
| 067 | **Images 1c: the image draw kind, a shared texture LRU with deferred release, decode jobs on the workers, and per-generation image plans** (M5 task 1c; the texture/draw mechanics and the job flow are Claude's, the placeholder/broken look stays §17's) | (1) **Draw kind**: `Kind.image = 5` reuses the instance's `texel_x` as a slot into `gpu.Frame.images` and its unit extent as UV 0..1; the fragment shader samples RT set 2 binding 2 with a linear/clamped sampler and premultiplies the decoded straight-alpha RGBA8 (sRGB-encoded values, ADR-021). One image per draw call (the texture changes per instance); glyph/rect runs between images stay batched. Image quads are pushed after their block's text, from `Fragment.image` (the `ir.Doc.images` index) and `Fragment.clip` (a table cell's clip), so a placeholder/label a stale layout still carries is covered while the texture is known. (2) **Textures**: `platform/image_textures.zig` is one LRU per GPU device over `image/cache.zig`, keyed by the resolved source hash, budget `limits.gpu_texture_bytes`; a 16 MiB cycled transfer buffer uploads in tiles (rows and columns), so a 64 MP image costs no second 256 MiB. Eviction never releases immediately: `ReleaseQueue` holds retired textures `image_texture_grace_frames` (3) frames (SDL's default is 2 in flight); a full queue waits for the GPU and releases everything (explicit stall, never unbounded). `layout.images.Entry.drawable` suppresses the placeholder and label only once a texture exists; `prepare` creates textures for visible fragments and queues their first upload in the same frame, so the first texture frame already draws the image. (3) **Jobs and lifetime**: `image/source.zig` classifies local/`file:`/base64 `data:`/remote/invalid and hashes a source before I/O; `image/jobs.zig` reads at most `image_encoded_bytes_max` and decodes on a worker. The app keeps ≤ `image_jobs_max` (64) jobs; parse jobs go first; `Generation.image_plan` owns the entries, keys, kind and cursor, so planning a back version never touches the shown one. `Generation.image_jobs` counts readers of its IR; a reload into a generation with jobs is held (`reload_blocked`/`deferred_epoch`) until their results, and a stale plan's result only fills the decoded cache. A new version compares against the shown plan and keeps its generation number when every source/box is unchanged, so `layoutUpTo` still reuses blocks around a text edit. `limits.document_images_max` (1 024) caps a document with a warning; headless renders decode synchronously before layout. (4) **Verification**: 455 tests (source/data-URL fuzz, job results, release queue, plan/apply/stale-plan, layout drawable/memo invalidation); a 16×16 local PNG and an 8×8 base64 data URL in `m5-images` render at exact pixels at 1×/1.25×/2× in light/dark (probed), 72 goldens pass, the live Hyprland window shows the same pixels; ReleaseSmall 1 378 840 B (budget 3 MB), bench budgets unchanged. |
| 068 | **Images 3: remote fetch — a shared HTTP client, a Select watchdog for the 10 s budget, and a bounded disk cache keyed by xxh3(url)** (M5 task 3; the transport and cache mechanics are Claude's; the one-switch scheme policy, §17's placeholder and `remoteimages=off` look are the user's) | (1) **Sources**: `image/source.zig`'s `remoteUrl` resolves a `//host/x` against https, drops a fragment (never sent), lowercases the scheme, and refuses a non-http(s) scheme, a missing or empty host, or a raw space/control byte (`Uri.parse` alone is lenient: it accepts a space in the host); `remoteKey` is xxh3 of that absolute form, so a badge in two documents is one fetch and one cache entry; `validRemote` runs the same check in `Store.plan`, so a malformed remote URL becomes an `undecodable` entry (danger border) instead of a job that can only fail. `http:` is fetched like `https:` (GitHub's image proxy fetches both; the user chose this one-switch policy over a second `insecureimages` gate, §17 `remote_image_schemes`), and `:set remoteimages=off` is the single switch. (2) **Transport** (`image/remote.zig`): one `std.http.Client` per process in `images.Store`, `std.heap.smp_allocator`, shared by the fetch pool (the client and `fetch` are thread-safe); the CA bundle is the system one, scanned lazily under the client's lock on the first HTTPS request. `fetch` follows ≤ 5 redirects, sends `User-Agent mdr/0.0.0` and `Accept: image/*` only, uses `keep_alive=false` (one-shot requests leave no pooled socket for a server or a later deinit to trip on), and lets std decompress gzip/deflate before the cap. The body goes through a custom `Io.Writer` whose `drain` refuses past `image_encoded_bytes_max` (32 MiB) while copying, so a huge `Content-Length` or a gzip bomb is refused without buffering it; the writer needs a 512-byte buffer (std's body reader calls `writableSliceGreedy(1)`; a zero-length buffer asserts in `defaultRebase`) and the task flushes it after `fetch` (std does not flush the response writer). (3) **10 s budget**: `std.Io.Select` runs the request and a timer as two tasks; `await` returns whichever finishes first and the loser is cancelled. Cancelling the request interrupts DNS, connect, TLS or a body read at a cancellation point, so an accept-and-never-answer server costs one fetch thread for the budget, not forever (measured: a 500 ms budget returned `error.Timeout` at 500.8 ms with the server holding the socket). Remote jobs go to a dedicated fetch pool of `limits.image_fetch_workers_max` (4) threads, so at most 4 fetches run at once and a hung server never holds a parse or raster worker; the 64 image job slots are the queue, and parses still go first on the main workers (ADR-067). (4) **Disk cache** (`image/disk_cache.zig`): `$XDG_CACHE_HOME/mdr/img/<xxh3:016x>` (main computes `$HOME/.cache` as the fallback; no absolute base means no disk cache), encoded bytes only, written as `<name>.tmp-<thread id>` then renamed (a reader never sees a partial file), a hit reads at most the cap and touches mtime. The directory is capped at 512 MiB and 16 384 files; after each successful write `prune` scans it and deletes the oldest mtimes until both fit, with the entry list bounded by the file cap (a pathological directory loses its overflow during the scan). That is one pass per fetched image (≈ 1 ms at the cap), not per frame; any cache error is logged and the image still fetches. (5) **App flow**: `Store.plan` resolves remote entries through the decoded LRU exactly like local/data *when enabled* (off forces the measured placeholder even for a cached bitmap); `nextJob` queues a remote source only while enabled and carries `&store.remote`; `apply` caches a late bitmap but leaves the entry pending when remote images went off. `:set remoteimages=on\|off` is a `FrameState` request (no longer `NotYetImplemented`) consumed by `Session.setRemoteImages`: flip the atomic, re-resolve every shown document's remote entries (off: pending, no intrinsic, not drawable; on: a cached bitmap becomes ready, else the plan cursor rewinds and jobs are submitted), bump `images.generation` so the memo re-measures, redraw, and fill jobs. Headless renders fetch synchronously in `decodeSync`. (6) **Checked**: `zig build test` 80/80 steps and 469/469 tests green; new tests cover URL normalization/key/fuzz, a local HTTP server (200 + disk hit with the server gone, 302→200, 404, body cap, hang/timeout, disabled/malformed), disk put/get/prune/oversize, a disabled remote job, the remote plan/queue/off/apply flow, and `:set remoteimages` in the key machine. End to end: `mdr --render-png` on `![Remote logo](http://127.0.0.1:18777/logo.png)` drew the 16×16 PNG at exact pixels (4 × 64-pixel quadrants, bbox 15–30 × 84–99), the cache file was byte-equal to `logo.png`, and a second render after killing the server was pixel-identical; an HTTPS URL (raw.githubusercontent.com) fetched through the system CA bundle and drew its 288×288 logo, the 9 784-byte cache file byte-equal to a `curl` download; live on Hyprland, a daemon opened a document with a remote `logo.png` and a `grim` capture of its window showed the same four 8×8 quadrants at exact pixels (bbox 55–70 × 156–171), which exercises the fetch pool rather than headless `decodeSync`; `zig build golden` 72/72; `zig build bench` budgets hold (cold start 56.8 ms, edit-to-photon p50 3.76 / p99 4.30 ms, 0 frame allocations); ReleaseSmall 1 790 040 B (1.71 MiB, 59 % of 3 MB; +411 KB for std's HTTP/TLS), and the projected SVG integration still fits the budget. |
| 069 | **HTML subset: a tolerant tokenizer over GitHub's allowlist, walked into the IR, and the details/kbd inline geometry** (M5 task 4; the allowlist and the look come from GitHub's CSS and the user's earlier choices; the IR shape and the tolerant-stack mechanics are Claude's) | (1) **Tokenizing** (`src/md/html.zig`, pure): a tolerant tokenizer reads tags (quoted/unquoted/valueless attributes, self-closing), comments (dropped), and character references (`&amp;`, `&#38;`, `&#x26;`, the named table) without cmark's Houdini API; the element set is exactly DESIGN §14's allowlist, unknown tags are dropped with their text kept. `srcsetUrl` returns the first candidate and, for a `data:` URL, keeps the comma that separates its metadata from its payload (a `srcset` comma is otherwise a candidate separator: this made `<picture>` data-URL sources undecodable). `media` accepts `(prefers-color-scheme: dark|light)`, `any`, and `unsupported`; `dimension` accepts a bare non-negative integer and refuses percentages/0. A fixed-seed fuzz feeds arbitrary bytes and asserts the step and attribute caps. (2) **Walking** (`bridge.zig`): raw HTML is tokenized in place, both a whole cmark `html_block` (including the Markdown inside `<details>`) and `html_inline` runs; a bounded block stack (64) and inline stack carry element, block, leaf, runs and source spans across cmark's separate leaves, so `<div>` before one paragraph and `</div>` after the next close the same box; mismatched/unclosed tags close tolerantly at the block/document end. Containers map to `details`, `summary`, `html_div` (`p`, `div`, `dl`, `dt`, `dd`), `heading`, `quote`, `list`/`item`, `code`, `table`/`row`/`cell`; presentation attributes live in `Doc.html_attrs` (`HtmlAttr`: source tag, `text_align`, UA block margins). HTML tables share GFM's row/cell IR: a `thead` row is the header, `td/th align` overrides the inherited alignment, and `colspan` is ignored (GitHub's README tables don't use it). `<details open>` stores its default in the block's `attr`; `Doc.details` (document order, `detailsOrdinal` by binary search) is the view's toggle index. Images carry `<picture>` candidates (`Image.sources_start/len`, `ImageSource.media`) and `width`/`height` attributes; `imageHref(index, dark)` picks the matching source and falls back to `img src`. `buildRaw` keeps the verbatim-HTML oracle for the spec tests. `incremental` falls back to a full parse when the edited window contains a tag; a window in plain text still splices even when HTML lives elsewhere, and the spliced doc keeps `Doc.has_html` (a first version of this task made any HTML in the document force a full parse and cost the 200 KB bench 7.7 ms parse and its 8 ms p50 budget: fixed). (3) **Layout** (`document.zig`, `inline.zig`, `fragments.zig`): a closed `<details>` lays out only its summary; opening it lays out its content, and the 16 px bottom margin is outside the fold. The summary's list-item marker is 16.9375 px of left padding at 1× (Chrome's marker), with the marker triangle drawn as three bars (right closed, down open) centred on the first line; GitHub's marker is the same shape. `kbd` is an inline-block: mono 11 px, line-height 10 px, 4 px padding, 1 px border, 6 px radius, the inset bottom shadow, and `vertical-align: middle` computed as `baseline_in_box - height/2 - x-height/2` (the earlier sign grew the line to 31.7 px; Chrome's 26 px now matches). `sup`/`sub` are 75 %, `line-height: 0`, 0.5 em/0.25 em offsets. `sub` and `kbd` are fragment kinds so hints/search/yank see them; rects add the kbd border, background and shadow. HTML tables reuse table layout; `th` is bold, the header row's `th`/`td` style follows the row attr, and cell `text_align` overrides the inherited alignment. `html_div`'s `align` sets the block's text align; `p`/`dl` get GitHub's 0/16 px margins, `div` none. (4) **App**: `docs.Place.details` (256 bytes, serial) is per document, so a fold follows the document into every tab/window and survives a reload; `DocumentView.details` copies its slice into the layout, and the memo's reuse condition includes `details.serial`. `za` (`FrameState.details_toggle_requested`) resolves against the shown layout: with a caret, the innermost `<details>` above its text; else the `<details>` whose absolute box holds the viewport's top (a closed fold's 24 px summary band is the target). It toggles the per-document state, bumps the serial and sets dirty; no fold → `E490`, more than `limits.details_max` → a status message. `plan` picks `<picture>` sources from `store.dark`; headless and the window loop both re-plan after resolving `--theme` (otherwise a dark render, or `--first-frame-and-exit`, kept the light source). (5) **Checked**: `zig build test` green (80/80 steps; new bridge, tokenizer fuzz, layout and incremental tests); `m5-html` (13 fixtures × 2 themes × 3 scales) 78 goldens, with the local logo and the `<picture>` bitmap pixel-probed to the exact 16×16 and 4×4 colours in light (blue) and dark (red); Chrome's boxes for the same fixture match to 1/64 px up to the `kbd`, whose 1 px border widens its line by 4 px at 1× (8 px at 2×) and lifts it 1 px, and the missing-image reference (the reference HTML can't resolve `assets/logo.png`); `m5-images` bytes unchanged. Bench: edit-to-photon p50 3.35 / p99 5.70 ms (250/250 versions spliced), cold start 59.5 ms, open in a running instance 4.9 ms; ReleaseSmall 1 822 824 B (1.74 MiB, 60 % of 3 MB). | `src/md/{html,bridge,ir,passes,incremental,dump}.zig`, `src/layout/{document,inline,fragments,dump}.zig`, `src/app/{app,frame_state,docs,document_view,status}.zig`, `src/style/metrics.zig`, `src/limits.zig`, `tests/fixtures/m5-html.md`, 6 goldens, docs |
| 070 | **Theme-only images and live local-image watches** (M5 task 5; the suffix semantics come from GitHub's docs and CSS, the plan/watcher mechanics are Claude's) | (1) **Theme-only images**: `image/source.zig`'s `themeOnly` recognizes `#gh-dark-mode-only` or `#gh-light-mode-only` only as a case-sensitive URL suffix (GitHub's CSS matches the `src` attribute's end), and `visible(href, dark)` decides. `parseData` treats `#` as a fragment for `data:` URLs, so the markers work there too. `images.plan` marks the other scheme's entry `layout.images.Status.hidden`; `inline.assemble` skips a hidden run, so it takes no box, label or fragment (an image-only paragraph has no line box and keeps only its margins), and `nextJob`, `prepare`, `setRemoteEnabled` and `refreshLocal` ignore it. `planImagesAt` passes the shown generation as both target and previous, so an unchanged plan keeps its numbers while a real change (a different `<picture>` source or the hidden bit) bumps `images.generation` and the memo re-lays those blocks. (2) **Shader fix found on the way**: `texel_x` is the GPU's per-instance texture slot, but the vertex shader also added it as the UV origin, so every image after the first sampled its right edge; the uniform-colour test images had hidden it. `shaders/quad.vert` now gives image quads `UV = corner * texel_size` (0..1) and keeps the atlas offset for glyphs (`draw_list.zig` says so). (3) **Watches**: `app/watcher.zig` entries are `{wd, name_hash, doc, kind = document or image, key}`. `watchImage` de-dupes by key and caps 32 per document (`limits.image_watches_per_doc_max`; `watches_max = docs_max × 33`); `retainImages` drops image entries whose key left the shown plan without churning the document or directory watches (a directory watch goes only when no entry uses it). `Session.syncImageWatches` resolves each visible local href against the plan's dir (skipping hidden, remote and data sources) and runs after a shown version, after `planImagesAt`, and at `startLive`. On a save or delete, `Session.onImageAction` calls `images.refreshLocal`: drop the decoded LRU entry, bump a per-entry `revision` (a new plan inherits it for the same source; `apply` rejects a decode already in flight for the old bytes and does not cache its pixels), set the entry pending (or `missing` for DELETE; the old intrinsic box stays until the new header arrives, so nothing jumps), and `ImageTextures.remove(key)` retires the old GPU texture after the usual three-frame grace. One `fillImageJobs` after the watcher drain queues the fresh decode; windows showing the document redraw. (4) **Checked**: `zig build test` 80/80 steps (new source, plan/hidden/theme-switch, layout, watcher event/prune and store/refresh tests); `zig build golden` 84/84 with `m5-theme-images` (14 fixtures × 2 themes × 3 scales) adding 6 goldens. Pixel probes on those goldens: dark shows 3 full 16×16 logos (192 px per colour at 1×, 243 at 1.25×, 675 at 2×), light 3 8×8 dots (192/300/768), and neither theme shows the other's image; the existing `m5-images` and `m5-html` goldens are byte-unchanged. End to end, a `--daemon` on the real Wayland/Hyprland session (`video wayland`, Vulkan, 944×508 tiled) opened a document with a local `a.png`; `grim` of the HDMI output showed the 16×16 logo, and after overwriting the file the refreshed window showed the 8×8 magenta dot at (55,684)–(62,691) (64 px) while the log said `watched image … changed: decoding it again`. An offscreen daemon run reproduced the same watcher line. Bench (latest clean run): cold start 64.3 ms, open in a running instance 2.6 ms, edit-to-photon p50 3.70 / p99 11.68 ms, 0 frame allocations. ReleaseSmall 1 831 960 B (1.75 MiB, 61 % of 3 MB). | `src/image/source.zig`, `src/layout/{images,inline,layout_test}.zig`, `src/app/{images,document_view,image_jobs,workers,watcher,app}.zig`, `src/platform/image_textures.zig`, `shaders/quad.vert`, `src/render/draw_list.zig`, `src/limits.zig`, `tests/fixtures/m5-theme-images.md`, `tests/fixtures/assets/dot.png`, 6 goldens, docs |


| 071 | **SVG integration: vendored lunasvg behind a C shim, a bounded pre-scan, and a direct render** (M5 task 2 follow-up; the renderer choice is ADR-013, the pre-scan and fault guards are Claude's) | (1) **Build**: `build.zig.zon` pins lunasvg 3.5.0 (`N-V-__8AALTnFAB93VPkBtGKCE69YdGkTIrugOr7GYqsTi4U`); `vendoredLunasvg` compiles its 10 C++ and 10 plutovg C sources plus `src/c/lunasvg_shim.cpp` into one static library with Zig's libc++ (`link_libcpp`), `-std=c++17 -fno-exceptions -fno-rtti`, `LUNASVG_BUILD_STATIC`, `LUNASVG_DISABLE_LOAD_SYSTEM_FONTS`, and `-D_GNU_SOURCE` for plutovg's `PATH_MAX` (strict `-std=c11` hides it). `src/c/lunasvg_shim.h` is the pure-C interface translate-c reads (`c_lunasvg`); its `extern "C"` guards make the C++ definitions match. The 7 s cold build and +627 KB (ReleaseSmall 2 458 880 B, 81 % of 3 MB) match ADR-013's projection. (2) **Pre-scan** (`src/image/svg.zig`): `sniff` routes a prologue-tolerant `<svg>` root before stb. `prepare` always copies (≤ `image_svg_bytes_max` = 4 MiB) and walks the XML with a bounded stack: `image_svg_depth_max` 256, `image_svg_elements_max` 65 536, `image_svg_text_chars_max` 16 Ki (UTF-8 codepoints), `image_svg_use_refs_max` 4 096. A nested base64 raster reaches plutovg's stb with `STBI_MAX_DIMENSIONS=4096` (its 2^24 default would let a crafted header allocate a terabyte; 4096² × 4 B = 64 MiB). A memoised DFS over id→`<use>` edges rejects a chain deeper than `image_svg_use_depth_max` 8 or a cycle (a cycle previously hung/expanded forever; depth 12 measured 2.8 s). It drops an element carrying a `filter` attribute other than `none` (lunasvg has no filters; shields' blurred shadow text would otherwise draw sharp), an `<image>` whose `href` is not a `data:` URL (an embedded SVG must not read local files), and, until a face is registered, `<text>`/`<tspan>` (below). The intrinsic `width × height` is `ceil`ed; an area past `pixels_hard_max` is `TooManyPixels`, otherwise the target is fitted to `image_pixels_max` with the aspect ratio and rendered directly into the caller's `width × height × 4` buffer (no second raster allocation; lunasvg's premultiplied ARGB is converted in place). (3) **Fonts**: `registerFont` adds the file as lunasvg's empty-family fallback, so any family list that finds nothing reaches it; `Session.init` passes `MDR_SVG_FONT` (read in `main`, before threads, ADR-018) or the text stack's body face, before any worker. lunasvg 3.5.0 calls `bsearch` on a null array when a `<text>` lays out with an empty font cache (aborts under a null check); the no-face text drop is the fault guard, and `registerFont` only admits a file lunasvg actually loaded. (4) **Verified**: all 9 corpus badges decode at exact sizes and carry white text pixels (the corpus test skips only the text assertion outside the dev shell); shape/cap/use/cycle/filter/external-image tests; a fixed-seed mutation fuzz of a badge (1 500 cases) is clean; `m5-svg` fixture (four local badges, a data URL, a broken payload and a missing file) + 6 goldens, 90/90 goldens, `zig build test` green; bench cold start 71.1 ms (budget 100), open 2.7 ms, edit-to-photon p50 3.55 / p99 4.51 ms (budgets 8/16; runs overlapped by another session's golden run measured 105/20/64 and are not attributable to this change). | `src/c/lunasvg_shim.{h,cpp}`, `src/image/{svg,bitmap,decode,jobs,image}.zig`, `src/app/app.zig`, `src/main.zig`, `src/limits.zig`, `build.zig`, `build.zig.zon`, `tests/fixtures/m5-svg.md`, 6 goldens, docs |
| 072 | **M5 exit: a pinned 33-README corpus, `zig build corpus`, and the bugs it found** (M5 exit; the corpus layout and checks are Claude's, the sample is license-compatible READMEs) | (1) **Corpus**: `tests/corpus/<slug>/README.md` plus its local assets for 33 permissively licensed READMEs, pinned by commit in `MANIFEST.tsv`, `SHA256SUMS` and `SOURCES.md` (3.8 MB with images); `tools/fetch_corpus.sh` rebuilds it (`--refresh`) or verifies it offline (`--check`) and is dev-only. Per-slug directories keep relative images resolving, and a README's local assets are copied with it so the offline run is self-contained. (2) **Check** (`tools/corpus.zig`, `zig build corpus`): every README through `DocumentView` (parse, image plan/decode, GPU textures, `layout`, `buildFrame`) at 900 CSS px and 1×, then the production draw list for each 2 048-px band; it fails on `Shortfall.any()`, an unready local image, an unlaid top-level block or a layout error, and lays out `<details>` both open and closed. `--network` fetches remote images, `--png` writes the top 8 192 px of each README and theme for inspection, and `--fuzz N` mutates each README N times and parses plus lays it out. (3) **Evidence (2026-12-10)**: offline 33 READMEs × 2 themes, 0 failures, every local image ready, no shortfall, every top-level block laid out; network 33, every remote image ready, 0 missing/undecodable; fuzz 1 650 mutations, 0 parse errors, 0 layout errors, no crash; `zig build test` 503/503, `zig build golden` 90/90, `zig build size` 2 470 768 B (2.36 MiB, 82 % of 3 MB); bench with `tests/bench/images-readme.md` (50 412 B, three data-URL images) cold start 60.3 ms, open 3.6 ms, edit-to-photon p50 3.44 / p99 4.00 ms, frame CPU p99 0.40–2.46 ms, 0 frame allocations. (4) **Found and fixed**: `finishHtmlBlock` recomputed a root HTML block's run span from all runs, giving a child's or sibling's image run to the parent and drawing it twice (fill only an empty span with no child); HTML `width="500px"` and `width="50%"` were ignored (`Image.width_percent`, `html.dimensionPercent`, `Size.width_percent`, resolve; rust's 50 % logo is 405 × 201.65 px, nixpkgs' 500px box now matches); incremental reparse dropped `html_attrs`/`image_sources` when a plain-text window spliced HTML blocks (the second OPEN of a document with `<p align=center>` panicked in `boxStyle`; splice both tables, shift `.html_div`/`.cell` attrs and image `sources_start`/`ImageSource.src`, and compare them in `expectSameIr`); an empty HTML `<table>` asserted on zero columns (empty box plus its margin). (5) **Bench**: `tests/bench/images-readme.md` is self-contained data-URL images because the live row writes its document into a temp directory, `-Dbench-doc` now feeds the live rows too, and `--live-only` / `MDR_BENCH_LIVE_DEBUG` speed up debugging; `Daemon.stop` closes the stderr read end before killing so a panicking daemon cannot leave the bench blocked on a full pipe. | `tests/corpus/`, `tools/{corpus.zig,fetch_corpus.sh}`, `src/md/{bridge,html,incremental,ir}.zig`, `src/layout/{images,document}.zig`, `src/app/images.zig`, `tools/{bench,bench_live}.zig`, `tests/bench/images-readme.md`, docs |
| 073 | **M6 task 1: tree-sitter 0.26.8 vendored in-tree, a bounded per-thread allocator, grammar discovery and the ABI check** (M6 task 1; the allocator fault model and the extra nix layout are Claude's) | (1) **Runtime**: `vendor/tree-sitter/{include,src}` is upstream 0.26.8's `lib/` (MIT, `VERSION`/`README.md` record the tarball hash). It is in-tree rather than a `build.zig.zon` tarball because the release ships a `build.zig` written for a different Zig API, which the package manager would run and fail; `vendoredTreeSitter` compiles `src/lib.c` as one translation unit with the upstream Makefile's flags (`-std=c11 -fPIC -fvisibility=hidden -D_POSIX_C_SOURCE=200112L -D_DEFAULT_SOURCE -D_BSD_SOURCE -D_DARWIN_C_SOURCE`) and `src/c/tree_sitter.h` is the translate-c interface (`c_ts`). `TREE_SITTER_LANGUAGE_VERSION` is 15, `TREE_SITTER_MIN_COMPATIBLE_LANGUAGE_VERSION` 13. (2) **Allocator** (`src/highlight/allocator.zig`): `ts_set_allocator` is process-global and carries no context, so its four callbacks read the calling thread's `BoundedArena` from a thread-local set by `enter`/`leave`; `install` runs once at startup, before workers. Every block has a 16-byte size header (realloc copies; the user pointer stays 16-aligned), `free` is a no-op, and `reset` reclaims after the parser and tree are gone. Exhaustion cannot return null (tree-sitter writes through most results): an armed `JmpScope` `longjmp`s back to the caller's `setjmp`, as cmark does (ADR-023); without one (direct callback tests) it returns null. One scratch arena per worker, 256 MiB reserved / 8 MiB retained (`limits.highlight_scratch_*`; `grammar_arena_*` sizes the allocator's own test arena). (3) **Discovery** (`src/highlight/grammar.zig`, `aliases.zig`): first match wins over `$MDR_GRAMMAR_PATH` entries, `$XDG_DATA_HOME/mdr/grammars`, the injected `$MDR_GRAMMAR_DIR` (nvim-treesitter roots are planned; `:set nvimgrammars` does not exist yet). Each root tries `<root>/<lang>/parser` (the dev shell's nix grammar package: a shared object despite the name, queries in `<root>/<lang>/queries/`), `<root>/<lang>.so`, and `<root>/libtree-sitter-<lang>.so` (queries in `<root>/queries/<lang>/`); never a path relative to a document. `Grammar.get` canonicalises the fence's first word (`js`→`javascript`, `c++`→`cpp`, `c#`→`c_sharp`, …, lowercased pass-through only when `[a-z0-9_-]`, otherwise refused), `dlopen`s, resolves `tree_sitter_<lang>`, and rejects an ABI outside `[13, 15]` with one warning. Failures are cached in one 64-entry table (`limits.grammars_max`), so a missing grammar stays silent and costs no second `dlopen`; entries never move, so a returned `*const Grammar` lives for the process. `queryPath` gives task 2 its `highlights.scm`. (4) **Evidence**: 11 new tests (ABI bounds, symbol names, flat/lib-flat/package layouts and their precedence, missing-grammar caching, the 64-entry cap, allocator zeroing/realloc/exhaustion/`longjmp`, a real parser lifecycle, and the dev shell's zig grammar at ABI 15); `zig build test` green; ReleaseSmall 2 601 184 B (2.48 MiB, 86 % of 3 MB) with the runtime linked. No code block loads a grammar yet (task 2), so documents render as before and the 90 goldens are unchanged. | `vendor/tree-sitter/`, `src/c/tree_sitter.h`, `src/highlight/{highlight,allocator,aliases,grammar}.zig`, `src/limits.zig`, `build.zig`, `build.zig.zon`, `src/app/app.zig`, `docs/zig-0.17.md` |
| 074 | **M6 task 2: `highlights.scm` → captures → prettylights classes, diff line backgrounds, and layout's per-token spans** (M6 task 2; the class table, predicates and diff rules are Claude's, the palette is ADR-025's) | (1) **Data**: `ir.SyntaxClass` (24 values mirroring the CSS custom properties) and `ir.Highlight { block, start, end, class }` sorted by (block, start), appended to `Doc.highlights` in the IR arena; a block's text bytes are the tree-sitter input, so its spans are block-relative. `style.theme.Paint` grows by all 30 `Syntax` tokens (text and background) and `palette` resolves them from `tokens(scheme).syntax`; `layout/syntax.zig` maps class → text paint and (six markup classes) background, and the pinned `.pl-*` rules decide bold (`pl-mh`, `pl-mb`, `pl-mdr`) and italic (`pl-mi`). `pl-corl`'s underline is not drawn yet: no shipped grammar emits it (markdown's is not among the 13). (2) **Captures** (`src/highlight/captures.zig`): rules ordered most specific first, matching a name or its dot-separated children: comment→comment, keyword/preproc/include/define/import→keyword, string/regexp/escape/character→string, number/boolean/constant→constant, function/method/type/class/struct/enum/interface/namespace/module/attribute→entity, tag→entity_tag, variable/field/property/parameter→variable, markup/title→their classes, diff.plus/minus/delta→markup inserted/deleted/heading. `spell`, `operator`, `punctuation`, `embedded`, `text`, `special` and unknown names colour nothing (GitHub leaves operators and brackets plain). (3) **Queries** (`src/highlight/pass.zig`): one compiled query per grammar, cached (missing or invalid too); capture ids are pre-mapped to classes, `#set! priority N` is read per pattern, `#eq?` and `#any-of?` are evaluated against the captured node's text; this task treated `#match?`/`#lua-match?` as passing, which ADR-076 replaced with the compiled subset and fail-closed semantics; `#is?`/unknown predicates pass. (4) **Resolution**: a boundary sweep over start/end events keeps the active capture with the highest priority, then the latest order, so nested captures paint over outer ones; a 64-entry active stack and `limits.highlight_captures_per_block_max` 16 384 bound memory (past them the block keeps what it has), and consecutive equal classes merge. (5) **Diff**: after ADR-076's review against the reference, `diff --git`→`pl-c1` (constant), `@@`→`pl-mdr` (meta_diff_range, bold), `---`→`pl-md` (markup_deleted background), `+++`→`pl-mi1` (markup_inserted background), `+`/`-`/`!`→inserted/deleted/changed, and `index` is forced plain; each is a whole-line capture at max priority, and context lines keep the diff grammar's own colours. (ADR-074 originally mapped every header to `meta_diff_range`, which lost the `pl-md`/`pl-mi1` backgrounds.) (6) **Layout**: a code block's one text run is split at highlight boundaries in `inline.assemble` (each piece a span with its class's paint and bold/italic; `push` merges equal neighbours), bytes with no span keep `fg_default`, and shaping geometry is unchanged (monospace, `white-space: pre`). `codeBackgrounds` merges a span's runs per line (font fallback) into one rect over the line's content area, `clipTexts` gives those rects the block's scroll clip, and `Sizes.backgrounds` counts exactly the span's line segments so `rectsMax` stays a real bound. (7) **Lifetimes**: a parser and query cursor are created per block in the scratch arena and deleted before `scratch.reset`; a parser surviving a reset corrupted the next parse (tree-sitter keeps its parse stacks in the arena: the live `stack_node_retain` assertion that found this). Compiled queries and their names live in a resident arena never reset. `Highlighter.fill` runs after parse on the parse worker under one mutex (one shared parser state) and never fails the document: a missing grammar is silent, an invalid query or an exhausted arena logs once and leaves the block plain; block text is capped at `limits.highlight_block_bytes_max` 32 MiB. (8) **Evidence (2026-12-11)**: `tests/fixtures/m6-code.md` has one block each for zig, c, rust, python, javascript, typescript, bash, json, yaml, toml, lua, go and diff, plus a `haskell` block with no grammar; `zig build golden` 96/96 (90 + 6 new, m6-code at 1×/1.25×/2× × light/dark, rendered and pixel-checked), `zig build test` green, `zig build size` 2 649 168 B (2.53 MiB, 88 % of 3 MB), bench cold start 61.9 ms (100), open 3.8 ms (30), edit-to-photon p50 3.71 / p99 8.22 ms (8/16; p99 varies by run), 4K frame CPU p99 ≤ 2.46 ms with 0 allocations. Task 3 remains: per-worker highlighter state and the (lang, content hash) cache. ADR-074 originally claimed `gh api markdown` returns no highlight spans; that was wrong (the reference has `pl-c1`, `pl-ent`, `pl-md`, …), and ADR-076 adds `m6-code` to `gh-compare` and reviews it there. nixpkgs' `tree-sitter-typescript` package installs only `parser`; the dev shell overlays the JavaScript query plus upstream's TypeScript query, which covered types/keywords but left strings, templates and variables plain (found by the ADR-076 review). | `src/md/ir.zig`, `src/style/theme.zig`, `src/layout/{syntax,inline,document,layout}.zig`, `src/highlight/{highlight,pass,captures}.zig`, `src/app/{app,document_view}.zig`, `src/main.zig`, `src/limits.zig`, `build.zig`, `tests/fixtures/m6-code.md` |
| 075 | **M6 task 3: per-worker highlighters and the (canonical language, content hash) span cache** (M6 task 3; the cache layout and LRU are Claude's) | (1) **Per-worker state**: `Highlighter` no longer has a mutex. Each parse worker owns one (`Workers.highlighters`), built in `Workers.start` from the process's `grammar.Search` and the shared `Cache`; the startup/headless/tool parse uses `Session.highlighter`. `Generation.parse` takes the calling thread's highlighter as a parameter, so `generation.highlighter` is only the non-worker (startup/tools/tests) path. `Query` stores its capture/priority tables as slices in the resident arena, so the cached-entry table is a few pointers per grammar; the resident arena is still reserved per highlighter. `GrammarSet` is per worker (thread-safe, immutable grammars; the OS refcounts the shared object). (2) **Cache** (`src/highlight/cache.zig`): `Cache` holds up to `highlight_cache_entries_max` (256) keys {canonical language, 64-bit Wyhash of the block text} and a fixed `highlight_cache_spans_max` (32 768; ≈384 KiB) span pool. `fetch` copies the cached spans into the block's scratch list under a short mutex; `put` replaces a key, evicts exact LRU when the table or pool is full, and compacts live spans to the front (a forward copy in offset order, safe because each destination is at or below its source) when the append tail would overflow. An empty span list is cached too, so an unchanged plain block also skips the pass; a block whose spans exceed the pool is simply not cached. (3) **Path**: `fill` canonicalizes the fence language and hashes the block before touching the grammar or tree-sitter; a hit appends the block-relative spans to `Doc.highlights` and returns. Incremental reparse (ADR-044) splices unchanged blocks, so their text hash matches and they skip the parse; changed and new blocks miss once. A missing grammar or query failure is not cached (it is the documented plain-monospace fallback). (4) **Evidence**: `zig build test` 94/94 steps, 574/574 tests after ADR-076 (the task-3 additions were the new cache, fill-hit and rebased-block tests), `zig build golden` 96/96, bench cold start 62.7 ms (100), open 2.7 ms (30), edit-to-photon p50 3.57 / p99 4.39 ms (8/16), 4K frame CPU p99 ≤ 2.59 ms, 0 allocations; ReleaseSmall 2 648 384 B (88 % of 3 MB). | `src/highlight/{cache,highlight,pass}.zig`, `src/app/{app,workers,document_view}.zig`, `src/limits.zig`, `tools/{layout_dump,bench_frame}.zig` |
| 076 | **M6 review fixes: fence-name validation, real `#match?` predicates, per-language key classes, and the diff/TypeScript corrections** (M6 gate review; the findings are the reviewer's, the fixes are Claude's) | (1) **Blocker**: a fence word reached `candidatePath`/`dlopen` unchecked (```` ```../../../tmp/evil ```` could load `/tmp/evil.so`). `aliases.canonical` now accepts a pass-through name only when every byte is `[a-z0-9_-]`; alias hits stay. Tests cover `../../tmp/evil`, `/tmp/evil`, `a/b`, `evil.so`. (2) **Predicates**: `src/highlight/regex.zig` compiles `#match?`/`#lua-match?` (anchors, `.`, `* + ?`, classes/ranges/negation, groups/alternation, `\d \w \s`, Lua `%a %d %s %w %l %u %x`; 1 KiB pattern, 256-byte subject, a position-set matcher); a pattern outside the subset is cached as null and fails closed. Before, every identifier under such a rule became a constant (Zig/C/Rust had no variable pixels). (3) **Classes**: `captures.classOf(language, name)` maps JSON `string.special.key` and YAML `property` to `entity_tag` (with a +1 priority boost so the key beats the generic `@string`), TOML keys to plain, JS/TS/Go/Python `property` to `constant`, Zig `variable*` to `variable` and `type.builtin` to `keyword`; `variable`/`field` are plain elsewhere (GitHub's `pl-smi`/`pl-s1`). (4) **Diff**: `diff --git`→constant, `---`/`+++`→deleted/inserted backgrounds, `@@`→meta_diff_range, and `index` plain (a class-0 capture shadows the query; `emit` skips it). (5) **TypeScript**: the dev-shell overlay is the JavaScript query followed by the TypeScript one, so strings, templates and variables are covered. (6) **Code**: `fill` clears `doc.highlights` (a second fill no longer duplicates spans); the match limit 4096, the 64-entry active stack and the 64 compiled patterns moved to `limits.zig`; the nonexistent `vendor/tree-sitter/src/wasm` include path was removed; `gh-compare` now includes `m6-code` (ADR-074's "the API returns no spans" was false). (7) **Evidence (2026-12-11)**: `zig build test` 574/574 (fresh cache), `zig build golden` 96/96 (the 6 `m6-code` goldens updated, the other 90 byte-identical), `zig build gh-compare` dark@1.25× 1.31 % diff / 0.016 % strong (was 1.51/0.069) and light@1× 1.50/0.058 (was 1.63/0.127), identical content bottoms; ReleaseSmall 2 659 344 B (88 % of 3 MB); bench still within every budget (cold start 59.8 ms, edit-to-photon p50 3.63 / p99 6.49 ms). The review's remaining class differences are in §18. | `src/highlight/{aliases,regex,pass,captures,grammar}.zig`, `src/limits.zig`, `flake.nix`, `tools/gh_compare.zig`, `build.zig`, `docs/DESIGN.md` |

---

## 2. System overview

```
                 ┌──────────────────── UI thread: control plane + frame ───────────────────┐
  SDL events ───►│ vim.Machine.feed(key) → Command → app.Executor → View state               │
                 │ app.Scheduler: dirty docs → jobs        layout.layoutBlock(dirty blocks)  │──► SDL_GPU present
                 │ results ◄─ result ring ◄─┐              render.DrawList(viewport only)    │    (only when dirty)
                 └──────────────────────────┼───────────────────────────────────────────────┘
  watcher thread (inotify) ─────────────────┤  per-doc atomic dirty flag + SDL_PushEvent
  IPC thread (unix socket) ─────────────────┤  per-doc "incoming" buffer slot (latest wins) + SDL_PushEvent
  workers ×N (fixed) ───────────────────────┘  parse→IR · highlight · math · diagram layout · image decode/fetch
```

- **Threads are fixed at startup.** N workers = min(4, cores − 1) *(tune)*. Image fetches use a separate
  bounded set of fetch workers (4), so slow networks never block parsing.
- **Queues.** Job ring and result ring are fixed-capacity MPSC/SPSC rings. Coalescing allows ≤ 1 job in flight
  and ≤ 1 pending *per document* (latest bytes win), so a fast typist cannot grow a queue. Shed policy: a job
  whose document epoch is stale is dropped when dequeued. Asset jobs for blocks far outside every viewport are
  deprioritised, and dropped when the ring is full.
- **Wakeups.** Worker/watcher/IPC → UI via `SDL_PushEvent` (thread-safe; `sdl.Waker`, one registered user
  event). UI → workers via a futex word bumped on every submit (`io.futexWait`/`futexWake`, ADR-038).
- **Control plane** (`src/app/`): scheduling, priorities (focused doc > visible docs > background), commands, config.
  **Data plane** (`md`, `text`, `layout`, `render`, `math`, `diagram`, `highlight`, `image`): pure functions over
  explicit inputs. They take no policy decisions.

---

## 3. Limits and memory model

All limits are comptime constants in `src/limits.zig`. Hitting one produces an explicit user-visible error
(banner/toast), never silent growth. Starting values *(tune with measurements)*:

| Limit | Value | Note |
|---|---|---|
| `docs_max` | 64 | open documents |
| `windows_max` / `tabs_per_window_max` | 16 / 64 | |
| `layout_lanes_max` | `windows_max` | layouts one document keeps (a lane per window showing it); arenas reserved on a lane's first use (ADR-060) |
| `doc_bytes_max` | 32 MiB | larger files are refused with a message |
| `parse_arena_bytes` | 2 GiB | one cmark parse arena (ADR-023); exhaustion is a clean "too complex" error. The README expands 17.6×, the worst bench probe 328× |
| `ir_arena_bytes` / `ir_strings_bytes` | 1 GiB / 64 MiB | the IR's MultiArrayLists, and the text copies (run text, links, code info, labels) |
| `ir_blocks_max` / `ir_runs_max` / `ir_links_max` / `ir_headings_max` | 8 M / 16 M / 2 M / 512 k | explicit IR count caps: hitting one is `error.DocumentTooComplex` |
| `marks_max` / `outline_entries_max` / `outline_rows_max` / `outline_text_bytes_max` | 26 / 128 / 128 / 96 | a view's lowercase marks; `gO`'s collected and composed heading rows and one row's text (ADR-065) |
| `ipc_clients_max` | 16 | one more is told "too many clients" |
| `ipc_frame_bytes_max` / `ipc_path_bytes_max` | `doc_bytes_max` + 4 KiB / 4095 | a longer frame is refused from its header (ADR-041) |
| `ipc_requests_ring_capacity` / `ipc_client_retain_bytes` / `ipc_hand_off_timeout_ms` | 64 / 256 KiB / 2000 | full ring → `ERROR` "busy" |
| `job_ring_capacity` / `result_ring_capacity` | 256 / 256 | ≥ `docs_max`: with ≤ 1 job per document neither can fill (ADR-038) |
| `workers_max` | 4 | min(4, cores − 1) workers, at least 1 |
| `watches_max` / `image_watches_per_doc_max` / `watch_events_ring_capacity` / `watcher_read_bytes` | `docs_max × 33` / 32 / 1024 / 4 KiB | document and local-image entries; a full event ring sheds and reloads every document and image (ADR-039, ADR-070) |
| `parse_arena_retain_bytes` | 64 MiB | parse-arena pages a worker keeps touched between parses (a 200 KB doc uses ≈ 3.5 MiB) |
| `glyph_atlas_px` | 2048² R8 (4 MiB) + 2048² RGBA8 (16 MiB) for color emoji | no growth: LRU eviction by shelf |
| `glyph_atlas_entries` | 32 768 per page | ≈ 21 k 16 px Latin glyphs fill an R8 page; room for small ones |
| `glyph_bitmap_px_max` | 512 | per side; bigger glyphs are drawn as nothing, with a log line |
| `shape_cache_entries` | 65 536 | LRU |
| `font_faces_max` | 512 | primaries + fallback chain; faces past it are dropped with a warning (tofu) |
| `shape_item_bytes_max` / `shape_glyphs_max` | 4096 / 8192 | one shaped word; longer words and clusters are cut |
| `shape_cache_bytes` | 8 MiB | shape cache ring, ≈ 28 k Latin words (the 57 KB README needs 0.75 MiB) |
| `layout_height_px_max` | 2²⁴ px | a laid-out document (and a paragraph): positions are i32 in 1/64 px. Past it the rest isn't laid out, with a warning (M1 review: an `a\n\n` × 900 000 file overflowed at 900 px) |
| `layout_nesting_max` | 64 | containers nested deeper are laid out flat (their leaf blocks stacked at that depth): layout recurses once per level and cmark doesn't limit `>` nesting |
| `image_cache_bytes` / `gpu_texture_bytes` | 256 MiB / 256 MiB | LRU |
| `image_encoded_bytes_max` / `image_pixels_max` | 32 MiB / 64 MP | downscale on decode |
| `display_scale_min` / `display_scale_max` | 0.25 / 4 | `--scale` outside is refused; a desktop scale outside is clamped, with a warning |
| `draw_instances_max` | 262 144 per frame | ≈ 12–16 MiB instance buffer |
| `render_png_width_px_max` / `render_png_height_px_max` | 8192 / 16 384 | headless: one offscreen texture. Taller documents need tiling (M2) |
| `grammars_max` | 64 | resident tree-sitter languages |
| `trace_spans_max` | 4096 | per-thread trace ring; oldest spans overwritten and counted as dropped |

**Bounded arena (`core/BoundedArena`).** At init, reserve `cap` bytes of address space (`mmap` with
`MAP_NORESERVE`, rounded up to pages). Allocation bumps a pointer. Physical pages are committed when first
touched. `reset(retain_bytes)` rewinds and keeps touched pages below `retain_bytes` (so a re-parse doesn't
fault again), and `madvise(MADV_DONTNEED)`s the touched pages above it. Overflow returns `error.ArenaCapacity`
and leaves the arena unchanged. No per-allocation free. `allocator()` gives a `std.mem.Allocator` view for
std containers (free is a no-op, resize only shrinks, capacity errors surface as `OutOfMemory`).
`alloc` aligns the *address*, so every power-of-two alignment works. For alignments up to the page size,
where the page-aligned base makes the two agree, it aligns the offset instead: that keeps the dependency
chain between consecutive allocations at two instructions. Measured 0.9 ns against 2.7 ns for always aligning
the address. The capacity check is a checked add (`std.math.add`) followed by `end > len`, so no `size_bytes`
can wrap. The path for alignments above the page size also rounds with a checked add, so no alignment can wrap
on any platform. The single write to `used_bytes` comes after every check.

**Per document:** two generations (ADR-038), each a source arena, IR arenas and layout arrays (front = shown,
back = being built by a worker, laid out on the UI thread reusing the front's blocks, then swapped; ADR-040); from
M3 task 5 an IPC incoming slot while nvim streams it (ADR-042). **IPC:** one receive buffer per client slot (a maximum frame of reserved address space) and `docs_max` incoming slots of `doc_bytes_max` reserved address space each, touched only as buffer text arrives and given back (to `ipc_client_retain_bytes`) on release. There is no separate layout cache: the shown layout is the next one's (ADR-040). Parse arenas are per worker, not per document.
**Shared:** atlases, shape cache, image cache, grammar table, all allocated at startup.

**C libraries:** `cmark-gfm` uses `cmark_mem` → the per-parse arena (free is a no-op, a size
header serves realloc, exhaustion longjmps to a clean error; ADR-023). Its one-time extension
registration allocates a few small structs with the system allocator: accepted, flagged, before
workers start. tree-sitter uses `ts_set_allocator` → a bounded per-worker allocator. HarfBuzz,
FreeType, fontconfig and SDL malloc internally: this is the accepted, flagged exception.

**Hot paths that must not allocate:** frame building, input handling, re-layout of unchanged blocks,
watcher/IPC loops (they write into preallocated slots).

---

## 4. Document pipeline

### 4.1 Getting the source
Disk: `readPositional` of the whole file into the doc's incoming buffer (size checked with `length` first;
over `doc_bytes_max` → error). IPC: a `BUFFER` frame is copied straight into the incoming slot. Both mark the
doc dirty. The scheduler dispatches a parse job.

### 4.2 Parse (cmark-gfm)
Vendored **0.29.0.gfm.14** through `build.zig.zon`, compiled with zig cc (`build.zig`
`vendoredCmark`: core + the five core extensions as one static library; CMake's three generated
headers are written by the build). Options: `CMARK_OPT_SOURCEPOS | CMARK_OPT_FOOTNOTES |
CMARK_OPT_VALIDATE_UTF8` *(names verified against the pinned header)*. Extensions attached:
`table`, `strikethrough`, `autolink`, `tasklist` (tagfilter compiles but is never attached: it
only affects HTML output). `src/md/cmark.zig` wraps the tree (memory model: ADR-023);
`registerExtensions` runs once at startup, before workers. Later, ours: **`mdr_math`** (inline
extension written in Zig with `export fn` callbacks, §12). We never use cmark's HTML renderer,
so `tagfilter` and `unsafe` don't matter. Raw HTML nodes go to our HTML-subset tokenizer (§14).
Only block-level sourcepos is relied on (cmark-gfm's inline positions are unreliable).

### 4.3 Passes (on our IR)
Placement (ADR-024): checkboxes and emoji are emitted by the bridge; the rest is `src/md/passes.zig`,
run at the end of `bridge.build`. Rules below were measured against `gh api markdown` (2026-12-01).
- **Alerts:** a *top-level* blockquote whose first paragraph starts with an unstyled text run that is exactly
  `[!NOTE]`, `[!TIP]`, `[!IMPORTANT]`, `[!WARNING]` or `[!CAUTION]` (ASCII case-insensitive), followed either
  by a soft/hard break and more text, or by more blocks. → `alert` with `Block.attr` = `AlertKind`; the
  paragraph is narrowed past marker + break (no run moves), or emptied (`run_len` 0, renders nothing) when the
  marker was its only line. Stay blockquotes: `> [!TIP] text` on one line, a bare `> [!WARNING]`,
  `> **[!NOTE]**`, and any alert inside a list item.
- **Footnotes:** cmark-gfm already numbers references by first use (the `footnote_ref` run text is the
  ordinal), sorts definitions in that order and drops unreferenced ones. The pass sets
  `FootnoteDef.ordinal` (k + 1) and `ref_count` (GitHub's `↩ ↩² …` back-links), and points each reference
  run's `link` at its definition index. A reference without a definition stays literal text (cmark).
- **Heading slugs**, GitHub's TOC filter: `downcase.gsub(/[^\p{Word}\- ]/u, '').tr(' ', '-')`, then the n-th
  repeat of a base gets `-n` (counted per base: `Foo`, `Foo`, `Foo 1` → foo, foo-1, foo-1). Text comes from
  text, emoji and footnote-ref runs (not image alt). `\p{Word}` = Alphabetic ∪ M ∪ Nd ∪ Pc ∪ Join_Control,
  from the generated `unicode_word.zig`. Slugs are not in memo keys (never drawn).
- **Emoji shortcodes** `:rocket:` → an `emoji` run, gemoji v4.1.0 (Unicode 14, MIT), case-sensitive; an
  ASCII letter/digit touching either colon blocks the match (`a:smile:b`); never in code.
- **Task items**: a `checkbox_unchecked`/`checkbox_checked` run first in the item's first paragraph (cmark's
  `tasklist` type string). Read-only in v1.

### 4.4 IR schema (data-oriented, indices not pointers)
```
Doc
  source: []const u8                       // the doc's current source buffer; text slices point into it
  blocks: MultiArrayList(Block)            // pre-order; children are contiguous after their parent
    kind: BlockKind (u8)                   // paragraph heading list item quote alert code math diagram table row
                                           // cell hr html details summary footnote_def image_block
    parent, first_child, next_sibling: u32 // NONE = maxInt(u32)
    src_start, src_end: u32                // byte range in source (block sourcepos)
    run_start, run_len: u32                // into runs (leaf text blocks only)
    attr: u32                              // index into the kind-specific side table
    key: u64                               // memo key (top-level blocks; 0 otherwise)
  runs: MultiArrayList(Run)                // flattened inline content; nesting → style bits
    kind: text | soft_break | hard_break | math_inline | image | footnote_ref | checkbox | emoji | html_inline
    text_start, text_len: u32              // into source (zero-copy) or the strings arena (flag bit)
    style: StyleBits (u16)                 // bold italic strike code sup sub mark kbd underline link
    link: u32                              // the link the run is in, images too (NONE if none; ADR-032)
  images:   { run, src: link index }       // an image run's own source, sorted by run (ADR-032)
  strings: arena bytes                     // unescaped entities, emoji, generated text
  links:    { href, title, kind: external | anchor | local_md | local_file }
  headings: { level, slug, block }         // outline, ]] [[, gO, anchors
  assets:   { kind: image | math | diagram | highlight, content_hash: u64, block, state }
  side tables: heading, list(start, tight, marker, depth), code(lang, info), table(aligns), alert(kind), html(tag, attrs)
```
Flattening inline nesting into style bits plus a link index makes shaping one linear pass over `runs`.

**Implemented as `src/md/ir.zig`** (task 2). Notes on the choices left open above:
- **Text copies.** cmark unescapes entities (`&amp;` → `&`) and handles backslash escapes, so most
  literal runs are *not* source slices. Every run's text is copied into the `strings` arena and referenced
  with the `strings_flag` bit (source-slice zero-copy remains possible for a future fast path). Unknown
  blocks (`unknown` cmark node types) are dropped by the bridge with their children reparented.
- **Line starts.** `line_starts` (byte offset of each line) turns cmark's 1-based line/column sourcepos
  into byte offsets, so `src_start..src_end` are exact block offsets including markers (a heading's span
  starts at `#`). `src_end = max(src_start, end)` because cmark can report an HTML block's end column one
  before its start on the same line.
- **Memo keys.** Top-level blocks only (parent = document). `key = xxh3(kind ‖ source[src_start..src_end] ‖
  list start/tight/depth for lists ‖ defs_hash if any run in the subtree is a link or footnote reference)`.
  `defs_hash` = xxh3 over every link href+title and footnote label. `Doc.subtreeEnd(i)` gives the
  contiguous [i, end) subtree range (first block whose parent is outside).
- **cmark helpers allocate.** `cmark_node_get_url/_title` and footnote labels lazily `calloc` a copy
  through the arena, so the whole walk runs under the same `enter`/`leave` + jump scope as `parse`.
- **Printer.** `md.dump` writes the deterministic text dump (snapshot-tested); `md.debug_html` writes
  structural HTML (first table row = `<th>`, raw HTML blocks verbatim, inline HTML escaped as text until
  M5). `zig build ir-dump -- file.md [--html]` runs both.

### 4.5 Memo keys and incremental updates
`key = xxh3(kind ‖ block source bytes ‖ list context (ordinal start, tight, depth) ‖ theme bit if
theme-conditional ‖ defs_hash if the block uses reference links or footnotes)`.
`defs_hash` = hash of all link reference definitions + footnote ordering, so editing one definition invalidates
only the blocks that depend on definitions.
On each new IR: for each top-level block, look up `LayoutCache[(key, content_width_px, scale)]`. Misses are laid
out; hits are reused. Y offsets are recomputed as a prefix sum (O(blocks), trivial). **Implemented (M3 task 3,
ADR-040):** the cache is the shown layout itself (`Document.layoutReusing`, same width and scale or nothing), hits are
copied with their indices shifted; one paragraph edited in 200 KB re-lays out in 0.34 ms instead of 9.24. Each
generation keeps its layout arena and its touched pages across versions (`Document.reinit`, ADR-045): live, a fresh
arena per version cost ≈ 890 page faults (1.6 ms) on 200 KB. **The IR
itself is incremental too (M3 task 6b-1, ADR-044):** only the edited top-level blocks are parsed again (after a prelude of
the document's link reference definitions) and spliced between the unchanged ones, whose keys stand. Asset results (highlight,
math, diagrams, images) are cached by content hash, so moving a block never recomputes them.

---

## 5. Text pipeline

**Font stacks** (GitHub CSS → fontconfig):
- body: `-apple-system, BlinkMacSystemFont, "Segoe UI", "Noto Sans", Helvetica, Arial, sans-serif` → on Linux: Noto Sans
- mono: `ui-monospace, SFMono-Regular, "SF Mono", Menlo, Consolas, "Liberation Mono", monospace` → Liberation Mono
- emoji: Noto Color Emoji (CBDT/COLR → RGBA atlas). Math: `:lang=und-zmth` → Latin Modern Math, STIX Two Math as fallback
- Mermaid: `"trebuchet ms", verdana, arial, sans-serif` (Mermaid's default) → whatever fontconfig resolves

**Resolution (module `fonts`, `src/platform/fonts.zig`, M1).** At startup fontconfig resolves 10 primaries
(body and mono × regular/bold/italic/bold italic, then emoji and math) and the fallback chain: `FcFontSort` of
the regular body pattern with trim (176 faces in the dev shell, 172 on a full NixOS desktop). Every face gets a
stable `FaceId`; a chain face equal to a primary reuses the primary's id, so no face is opened twice (two faces of
one file, such as Noto Sans regular and its SemiBold instance, each map it: the page cache shares the bytes). Bold is
weight 600 (GitHub's semibold): on Noto Sans that's a named instance of the variable font, encoded in FC_INDEX
bits 16–30 (FreeType's convention). Patterns are built field by field: fontconfig's name syntax reads the `-` in
`SFMono-Regular` as a point-size separator, and the mono stack then silently resolved to the regular weight.
The module is separate from `platform` (ADR-015's "one wrapper module"), so `text` uses it without linking SDL.
Measured (ReleaseFast, warm cache): config load 3.8 ms, 10 matches 3.0 ms (7.4 ms on a first run), sort 1.1 ms,
so ≈ 8 ms warm and 13 ms cold. Where it goes in the startup sequence is decided in task 5 (it could overlap
GPU device creation). The dev shell's `fonts.conf` is hermetic (no `<include>`): nixpkgs' `makeFontsConf`
included `/etc/fonts/conf.d`, which leaked the host's fonts and `~/.config/fontconfig` into the goldens.

**Fallback (`text.FaceMemo`, `src/text/fallback.zig`, M1).** A flat table with one `u32` per codepoint: an 8-bit
mask of the style primaries that cover it, a resolved bit, and the first covering chain face. 0x110000 × 4 B =
4.25 MiB of reserved address space in its own `BoundedArena`, committed on first touch; all-zero means "not
resolved yet", so nothing is initialised (a Latin document commits 4 KiB). Coverage is exact per style. A primary
that lacks the codepoint falls down the chain in fontconfig's order, and a codepoint no face covers uses the
primary, whose `.notdef` draws the tofu box (as Chrome does). Measured: 0.5–1.0 ns per lookup and no misses after
the first sight; a resolve costs 8 coverage checks plus 8 ns per chain face walked (`A` 8 ns, `あ` 413 ns,
uncovered 1.5 µs). User's choice (M1) over a two-level table with a fixed page pool and a direct-mapped hash
cache, which cost 1.4–6.3 ns per lookup plus 8–178 ms of chain walks per 1 M-codepoint pass of CJK text.
Grapheme clusters with emoji presentation (VS16, ZWJ sequences, flags, skin tones) go to the emoji font as a whole
(the itemizer, M1 task 2).

**Itemisation → shaping (M1, `text/itemize.zig`).** A styled span is cut into *words*: runs of grapheme clusters
(UAX #29, `unibreak.graphemeBreaks`) with one face and one script, ending after each U+0020 (the space stays with its word), at a face or
script change, or at `shape_item_bytes_max`. Emoji clusters are words of their own; CJK runs are ordinary words
since ADR-033 (kana kerning), and lines break inside them. Common/Inherited clusters join the current word. A cluster takes the face of its first
codepoint (`FaceMemo`), so marks stay with their base. An emoji-presentation cluster (UTS #51: VS16, a ZWJ followed
by an Extended_Pictographic, skin tones, tag sequences, regional indicators, or an Emoji_Presentation base without
VS15) goes to the emoji face whole. The two properties come from `src/text/emoji_data.zig`, generated from Unicode
17.0's `emoji-data.txt` by `tools/gen_emoji_data.zig` (dev-only; rerun when Unicode changes).

**Shaping (`text/hb.zig`).** HarfBuzz shapes one word at the font's design units (scale = upem), language `en`,
LTR. A result doesn't depend on the pixel size, so one entry serves body text, headings and every zoom level, and
the cache key has no size. Layout converts with `units × size_px / upem`. HarfBuzz's OpenType functions don't
hint, so this loses nothing. Named instances are applied with `hb_font_set_var_named_instance` (HarfBuzz sees only
the low 16 bits of the face index). Each face's file is mapped once, by HarfBuzz's blob; FreeType reads the same bytes.

**`ShapeCache` (`text/shape_cache.zig`).** Key = (face, features, xxh3(word)) → glyph ids, clusters, advances,
nominal advances (before kerning, for ADR-022's whole-pixel positioning) and offsets. Word granularity is the user's choice (M1), measured on a 57 KB README (nixpkgs `pkgs/README.md`:
385 paragraphs, 9 142 words, 2 556 distinct) with Noto Sans, ReleaseFast: first open 5.6 ms (5.2 ms shaping whole
runs), reshaping everything again 0.28 ms (31 ns per word; 5.2 ms without a cache), editing one paragraph ~2 µs
(estimate; 13 µs for a whole-run reshape). The cost is kerning or ligatures across a space; no paragraph of the
README changed width. Storage: a log-structured ring (16-byte header, the word's text for an exact compare, the
glyphs) indexed by an open-addressing table at most half full, with backward-shift deletion. Eviction is FIFO
with reinsertion: a hit on a record in the older half of the ring moves it to the head, an O(1) approximation of
LRU. A returned glyph slice is valid until the next cache call; layout copies it right away.
`zig build bench` (M1 task 6, README): HarfBuzz shapes its 7 858 words in 7.3–8.6 ms uncached (6.6–7.7 MB/s), a
hit costs 22–24 ns per word (≈ 300 MB/s), and the README's 2 567 distinct words take 0.75 MiB of the ring. A glyph
is 24 bytes: the nominal advance is stored with it (user's choice, task 6), because looking it up in HarfBuzz on
every layout (`hb_font_get_glyph_h_advance`, 9.6–10.5 ns, ≈ 15 ns per glyph in context; the estimate was 20–40)
cost 0.8–1.0 ms of a 2.7 ms layout at 1×. It is computed on a miss, in design units like the rest.

**Line breaking (`text/line_breaks.zig`, M1).** Opportunities follow Chrome (ADR-020): a break after every run
of spaces, whatever follows; between two printable ASCII characters, Blink's pair table, generated from Chromium
into `src/text/ascii_breaks.zig` (241 of 8 836 pairs break: after `-` and `?` before most characters, after other
punctuation only before `( < [ {`, never after `/`); a `-` before a digit breaks only after a letter or digit
(`ab-1`, not the minus sign in `(-1`); every other pair from libunibreak (UAX #14, no language tailoring).
Measured against Chromium 158 (width-0 divs, every opportunity becomes a line end): Chrome broke after all 336 space
runs (UAX #14 forbids `x !` and `( x`), the minus rule reproduces the 10 measured contexts, and libunibreak agreed
with Chrome's ICU on 3 707 of 3 708 pairs with a non-ASCII character (`€+` differs). Whole paragraphs: 25 of 25
(20 README paragraphs and a punctuation-heavy one, 150–640 px) break identically line by line; strict UAX #14 alone
matched 13 of 20. Measured (`zig build bench`, README): 5.7–5.9 ns/byte, of which ≈ 1.7 is libunibreak (13 ns/byte)
on the 13 % of bytes in paragraphs with any non-ASCII character. A compile-time 16 KiB pair table for all-ASCII
paragraphs measured 3.45 ns/byte overall but −0.1 ms per README layout, within the run-to-run noise: the branches stay
(user's choice, task 6). Chunking libunibreak to non-ASCII stretches, as graphemes do, would need UAX #14's
longer contexts (spaces between pairs, quotation and numeric rules): not attempted.

**Grapheme clusters (`text/unibreak.zig`, M1 task 6).** An ASCII fast path (user's choice): between two ASCII bytes
a cluster always ends, except CR × LF, so ASCII runs are classified 16 bytes per step and libunibreak sees only the
non-ASCII stretches, each with one ASCII byte of context on both sides (a rule joining an ASCII character to a
non-ASCII one, GB9/GB9a/GB9b, depends on that pair alone; GB11–GB13 live inside the stretch). Identical to
libunibreak on 5 000 random texts of marks, ZWJ sequences, keycaps, flags, Prepend, SpacingMark, Hangul and CR LF.
Measured on the README (99.7 % ASCII): 0.21 ns/byte instead of 25.7–27.3, the itemizer 7.8 ns/byte instead of 33.
Fault model: libunibreak 7.0 doesn't validate UTF-8 (a lead byte swallows the next bytes, a sequence cut short by
the end of the text stops it, leaving the tail unwritten, and the line breaker then writes INDETERMINATE inside the
text). The wrapper pre-fills its outputs, maps INDETERMINATE to "no break" and sets the last byte itself. A
swallowed byte may be a hard break (`x E3 \n \n abc` is one line): wrong, but bounded, and unreachable from M2's
valid UTF-8 (M1 review). Found in
task 6: a paragraph ending in a truncated sequence crashed Debug builds on an assertion (undefined behaviour in
release). M2's cmark bridge hands over valid UTF-8 (cmark replaces invalid sequences with U+FFFD); the wrapper
holds the boundary anyway, and the layout's random test now includes malformed bytes.

**Paragraph layout (`text/lines.zig`, M1).** `lines.layout(pipeline, buffers, text, spans, width, strut)`: spans →
words (itemizer) → shaped glyphs in one flat array with pen positions as prefix sums in 1/65536 px (HarfBuzz's
rounding at the precision Chrome gets, summed as exact integers) → greedy fill (ADR-014). A line ends at the last
opportunity where its width without the hanging spaces (U+0020, tab) fits; a hard break always ends it and its glyph
is hidden (`Glyph.hidden`); with no opportunity that fits, it ends at the last grapheme boundary that fits
(`word-wrap: break-word`), and it always holds at least one grapheme. No hyphenation. Words stay space-delimited
(user's choice: measured as fast as words cut at every opportunity, 9 017 vs 10 115 words, identical widths), so a
cut may fall inside a shaped word, at a HarfBuzz cluster boundary (a ligature is never split). Output, all in
physical 1/64 px: glyphs (id, cluster byte, x from the line start, y from the baseline), runs (one face and size
inside one line), lines (glyph, run and byte ranges, width without hanging spaces, baseline). The line box is
Chrome's half-leading around the strut (the block's primary font): ascent and descent rounded to whole pixels, half
the leading floored to a pixel above (Noto Sans at 16/24 px: baseline 18 px; 20/30: 22; 32/48: 36). Every buffer
belongs to the caller (`lines.Buffers`), so nothing allocates.
Measured (ReleaseFast, the 57 KB README's paragraphs at 830 px, M1 task 4): opportunities 4.9 ns/byte on the ASCII
path (estimate 1–2) and 13–16 ns/byte through libunibreak; a warm re-layout 63–87 ns/byte (3.6–4.9 ms), of which
the itemizer took 38 (libunibreak's grapheme pass 26; the estimate was 5–8). After task 6's grapheme fast path and
cached nominal advances, `zig build bench` measures a warm re-layout at 35–42 ns/byte (2.0–2.4 ms; it was 4.0–4.2 ms
at 1× and 3.2–3.5 ms above), nearly the same at 1× and above (whole-pixel adds 1–6 ns per glyph, run to run); cold
(first shaping, fallback faces opening) 8.6–15 ms. The fill is linear in a line's glyphs: it tracks where the line's
visible part ends instead of rescanning hanging spaces per cut (M1 review: 64 000 spaces took 2 s, now 2.8 ms, a
bench row). Heights are bounded by `layout_height_px_max` (`error.ParagraphTooTall`), and a hanging glyph's x stops
there. C0 controls and DEL are hidden and take no width (Blink's TreatAsZeroWidthSpace: fonts map them to a tofu
box); a tab is hidden and takes the font's space advance (Chrome's `white-space: normal`; tab stops for `pre` in M2). `zig build atlas-dump -- <prefix> --width <px>` draws a
wrapped paragraph and prints its lines.

**Rasterisation (`text/ft.zig`, M1):** FreeType grayscale AA with light hinting *(match GitHub's Chrome-on-Linux
look by comparison)*. Subpixel x positioning in 4 bins above 1× and below 2×; 1 bin at ≤ 1× (Chrome positions on
whole pixels there, ADR-022) and at ≥ 2×. Coverage blends on sRGB-encoded values, as Chrome does (ADR-021). FreeType opens each face from the bytes HarfBuzz mapped, with
fontconfig's full index (named-instance bits included), and `FaceTable` keeps both next to each other: they open
together and fail together (ADR-019). Light hinting snaps only vertically, so the outline is shifted by
`bin / 4` px after hinting and HarfBuzz's unhinted advances stay valid. Embedded bitmaps in outline fonts are
ignored. For TrueType fonts FreeType 2.14 routes `FT_LOAD_TARGET_LIGHT` to the **auto-hinter**, exactly what Chrome
gets with fontconfig's default `hintslight`. Colour bitmap fonts (CBDT/sbix; the pinned Noto Color Emoji has a
single 109 ppem strike of 136×128 PNGs) use the smallest strike ≥ the size (else the largest), decoded as
premultiplied sRGB BGRA and area-averaged to the requested size as premultiplied RGBA (averaging encoded values,
as Chrome does). COLR fonts draw their outlines as masks (not supported: none is pinned). A glyph FreeType can't
draw is logged once and cached as empty.
Measured (ReleaseFast, i5-1035G1, Noto Sans 16 px): steady state 8.7 µs per glyph (median of 131, load + hint +
render). The **first** glyph of a face costs 1.2–1.5 ms (Liberation Mono 0.43 ms): the auto-hinter analyses the
whole face once. The font's own TrueType hints (`FT_LOAD_NO_AUTOHINT`) would cost 4 µs first and 2 µs after (load
only), unhinted 2 µs / 1 µs: the alternative if the M2 side-by-side comparison prefers that look. Task 5 can hide
the first-use cost by warming the primaries on a worker while `SDL_CreateGPUDevice` blocks (27–38 ms). Emoji: 450–780
µs per glyph cold (4.5 ms for the first, mostly libpng inside FreeType), ~150 µs warm, of which the area filter is
56–86 µs.

**Atlas (`text/atlas.zig`, `text/glyph_cache.zig`, M1):** one page per format, R8 masks and RGBA8 colour, each
2048² with a CPU copy (reserved in a `BoundedArena`, committed on touch: a Latin document touches ≈ 0.5 MiB of the
R8 page). The page is cut into horizontal bands sorted by y; a band is free or a *shelf* holding glyphs of one
height class (a multiple of 4 px up to 64 px, then a sixteenth of the next power of two: < 12.5 % waste) left to
right, each with a cleared 1 px gutter right and below. A glyph goes on the first shelf of its class with room,
else a shelf is cut from the first free band tall enough, else eviction makes room. The LRU stamp is per shelf:
the newest *epoch* (frame number) in which one of its glyphs was looked up. Eviction frees the run of adjacent
bands, at least as tall as needed and with no shelf used in the current epoch, whose newest use is oldest
(`pickRun`); its glyphs leave the index. A full entry pool (`glyph_atlas_entries`) evicts the oldest shelf. A glyph
used in the current epoch is never evicted, so quads already emitted stay valid. The atlas never grows past its cap.
When nothing is evictable, `insert` returns `error.AtlasFull`. The earlier plan, "draw the rest next frame", never
converges: the next frame needs the same glyphs. So what the frame builder does then (skip and report, or flush
the draw list and continue in a second pass) is decided in task 5. Writes widen their shelf's dirty span;
`takeDirty` returns one rect per dirty shelf for upload. The index is a pool of entries (stable indices, linked per
shelf) plus an open-addressing table holding the whole 48-bit key (glyph, size in 1/64 px, face, bin), at most half
full. Measured: a hit costs 5.7 ns (3 000 glyphs, random order, ReleaseFast). `zig build atlas-dump -- <prefix>`
rasterises a mixed paragraph at 1×, 1.25× and 2× and writes the pages and a CPU composite as PNG (dev-only).

---

## 6. Layout

**Style tokens** come from the pinned **github-markdown-css 5.9.0** plus GitHub.com's overrides (ADR-025):
colours in `src/style/theme.zig`, metrics in `src/style/metrics.zig` (CSS units, checked against the pin by
tests). Summary (all verified against Chromium computed styles of GitHub's HTML):
- content max-width 980 px, padding 45 px (window ≥ 768 px) / 15 px; base 16 px, line-height 1.5
- h1 2em / h2 1.5em with padding-bottom .3em + 1 px bottom border; h3 1.25em; h4 1em; h5 .875em; h6 .85em (muted);
  headings weight 600, line-height 1.25, margin 24 px top / 16 px bottom
- p, blockquote, ul, ol, dl, table, code blocks, details, alerts: margin-bottom 16 px; first/last child margins zeroed
- inline code 85 %, padding .2em .4em (headings: `0 .2em`, size inherited), radius 6 px, translucent
  `bg_neutral_muted`, `white-space: break-spaces`; its line-height inherits the ratio (20.390625 px at 1×, measured),
  so a line with code grows to 25.390625 px; pre padding 16 px, 85 %, line-height 1.45 (19.72 px), radius 6 px
- blockquote: padding 0 1em, .25em left border, muted fg; alerts: padding 8 px 16 px, .25em coloured left border,
  title row weight 500, line-height 1, 16 px octicon + 8 px gap, then a paragraph's 16 px margin
- lists: padding-left 2em, no margins when nested, `li + li` margin-top .25em, task items 4 px, `li > p` 16 px;
  checkbox 13 px (UA), margin 0 .2em .25em -1.4em, `vertical-align: middle`
- tables: cell padding 6 px 13 px, 1 px borders, zebra rows; **header cells are centred** unless the column has
  an alignment (UA `th` default; GitHub doesn't override it)
- **links underlined** (offset .2rem); **hr 1 px** filled with the border colour, margin 24 px; VS16 emoji
  (`g-emoji`) 1.25em; footnotes 12 px muted with a 1 px top rule; images: max-width 100 %

**Box model:** vertical stacking with simplified CSS margin collapsing (adjacent siblings → max).

**Implemented (M2 task 5a, `src/layout/`).** Units and rounding are Blink's (ADR-026, `units.zig`): every length is
CSS px × scale in 1/64 physical px. `page.zig` is the readme wrapper (980 px max, centred, 45/15 px padding at
768 CSS px). `document.zig` lays out each top-level block relative to its own top-left (x from the content box), into
flat arrays: `Box` (every laid IR block: hit-testing later, the dump now), `Rect` (backgrounds, borders, rules: a
`Paint` and an optional radius), `Text` (a leaf block's lines; each run's tag is its `Paint`), `Laid` (a top-level
block's prefix-summed `top_64` and its slices). Per kind, `boxStyle` resolves margins, padding, borders and the
inherited colour/size from `style.metrics`. A flow stacks children with collapsing margins: siblings take the larger
margin; a first child's top (last child's bottom) margin passes through a parent without padding or border on that
side (`edgeMargin` walks the chain of first/last children; a recursion into both chains was exponential); GitHub's
`>:first-child`/`>:last-child` zeroing applies in the document, quotes and alerts; the page padding keeps the root's
edge margins inside. `inline.zig` assembles a leaf block's text from its runs: CSS `white-space: normal` collapsing
(`Collapse`: a sequence keeps its first space, so the space stays in the earlier run; dropped at the start and after a
hard break; NBSP is text), soft break → space, hard break → LF, `footnote_ref` → `[n]`; one span per change of font
(body/mono × bold/italic), size (inline code 85 %, except in headings) or paint (links → `fg_accent`). Fonts per
run, then `lines.layout` with the block's strut. Exact in 5a: paragraphs, headings (sizes, weight 600, h1/h2 padding
and 1 px `border_muted` rule, h6 muted), hr, blockquotes (nested; border and padding in em, muted text), line breaks.
Stand-ins until 5b–5e: lists (indent, no markers), code blocks (muted rounded box, monospace, preformatted but
wrapped), alerts (coloured rule and padding, no title), tables (rows and cells stacked), footnote definitions, HTML
blocks (their source as a paragraph, M5). Memory: one arena per document, every bound computed by `init` from the IR
(glyphs ≤ 2 per assembled byte + one shaped word, runs ≤ bytes + glyphs, ≤ 3 rects per block); `layout` reuses it.
Measured (`zig build bench`, 57 KB README at 830 px): warm layout 1.99 ms at 1×, 1.95 ms at 1.25× (40 ns/byte,
2.2 µs per block; M1's plain paragraphs took 2.0–2.4 ms). `render/block_draw.zig` finds the first block in view by
binary search (`Document.firstBelow`), draws its rects with edges rounded to pixels (Chrome's `ToPixelSnappedRect`)
and its text from a 1/64 px origin (the baseline rounds once), colours from `style.theme.palette(scheme)` indexed by
`Paint`.

**Implemented (M2 task 5b, ADR-027): inline boxes.** `inline.zig` gives each span its element's inline box: inline
code (Liberation Mono at 85 %, its own line box from the inherited ratio, `.4em` start/end padding, spaces preserved),
a footnote reference (`sup`: 75 %, `line-height: 0`, raised `.5em` after line layout; three spans, as `[`, the label
and `]` are three Blink items), a VS16 emoji (`g-emoji`: an inline-block at 1.25em with Noto Color Emoji's line box,
lowered `.075em`). Spans of one look merge unless they are separate elements. `lines.layout` sets each line's box
from the strut and the boxes of the spans on it, adds padding to the first and last glyph of a span (so a wrapped
element is sliced), breaks after every preserved space and never hangs it, ends each span on the 1/64 grid (Blink's
items), and reports per run its text extent and insets, per line its box and text area. `fragments.zig` turns a laid
paragraph into code backgrounds (rounded only at the element's own ends), decoration rects (`decoration.zig`, in the
decorating box's metrics) and one fragment per element per line (`sup`, `a`, `del`, `code`, `g-emoji`: hit-testing for
M4, and the dump), sorted in document order. `render/block_draw.zig` draws decorations as rects (whole rows, snapped
`floor(y + 0.5)`), backgrounds with a corner mask. Measured on `m2-inline.md`: every box, line and fragment matches
Chromium to 1/64 px at 1× and 2× (one line width 1/64 px off at 1.25×); warm layout of the README 2.1–2.3 ms
(+10–15 % over 5a: per-line boxes, item rounding, fragments).

**Implemented (M2 task 5c, ADR-028): lists.** `boxStyle` gives a list `padding-left: 2em` and, nested in another list
(`ListAttr.depth` > 0), no margins; an item `li + li`'s .25em, or 4 px between two task items; a paragraph in an item of a
tight list no margins (cmark writes no `<p>`, and the dump prints its lines as the item's), in a loose one `li > p`'s
16 px top margin, which collapses through the item. `placeMarker` runs after an item's content: the marker style by
nesting (`marker.styleOf`: disc, circle, square; decimal, lower-roman, lower-alpha; none for a task item), its line box
the item's font (`inline.strut`), its baseline on the first line laid out in the item (`firstBaseline`, markers
skipped), the content shifted down when the marker's ascent is taller (`shiftSince`), and at least one line of height
without any line box. A bullet is a `Rect` (`marker.Symbol`: disc and square in the quad shader, circle a `.ring`
stroked one device px wide, centred on the snapped edge); a counter is a one-line `Text` laid out with `preserve_spaces`
(the trailing space counts, `white-space: pre`), flagged `marker`, ending at the content edge (wide ones hang into the
page padding, as in Chrome). A task checkbox is an atomic inline (`lines.Span.atomic_advance_64`): U+FFFC in the text,
one hidden glyph advancing by the margin box (−22.390625 + 13 + 3.1875 px at 1×, so the text after it starts left of the
content edge), `vertical-align: middle` from the parent's x-height (`hb.Font.xHeight`, rounded to 1/64 as Blink does),
and the space GitHub's HTML puts after it; `fragments.zig` emits its `input` fragment and a `checkbox_*` rect, which
`render/block_draw.zig` paints as Chrome's native theme does (`drawCheckbox`; the check mark from the mask atlas, ADR-028).
Measured on `m2-lists.md`: every box, line and `input` matches Chromium to 1/64 px at 1×, 1.25× and 2× (three line widths
1/64 px off, kerning); bullets, rings and checkboxes match pixel for pixel in position and size; page pixel diff
0.7–1.25 %. Warm layout of the README 2.20 ms (5b: 2.17, A/B best of 3); frame p99 0.38 ms, 0 allocations.

**Implemented (M2 task 5d, ADR-029): code blocks, alerts, footnotes.** A `pre` is `white-space: pre`: its spans keep
spaces and tabs (`preserve_spaces`, `tab_size` 8, CSS's initial value), its text is laid out unbounded (no wrapping), and
`clipTexts` makes its padding box the clip of its text (`Clip`, with the scroll width M4 needs); a blank line keeps its
height, an empty block is its padding, the final line feed opens no line. A tab advances to the next stop from its line's
start (`lines.tabAdvance`, Blink's `Font::TabWidth`, the pen after it rounded up to 1/64 px; positions include the item
rounding at span boundaries, so M6's highlight spans keep them). An alert's flow starts with its title row
(`layoutAlertTitle`: a `p` box flagged `alert_title`, 16 px tall with `line-height: 1`; the octicon at the content edge as
a `Rect` of shape `icon_*` and an `svg` fragment; the kind's name 24 px right of it in Noto Sans Medium and the title
paint), then the title's 16 px margin. The bridge wraps the footnote definitions in a `footnotes` block (`section`: 12 px,
`fg_muted`, a 1 px top border, so margins don't collapse through its top) holding an ordered loose `list` (1rem indent),
so the definitions are items: decimal markers, `li > p` margins, `li + li` 3 px. Back-links come from `ref_count`:
` ↩`, ` ↩²` … after the last paragraph (`inline.assemble`: the space is the paragraph's, each arrow its own `a`, the
number a `sup` inside it), or on a line the `li` owns after a last child that isn't a paragraph (an anonymous block: the
child's bottom margin stays inside). Measured: `m2-code.md`, `m2-alerts.md` and `m2-footnotes.md` match Chromium's
boxes, lines and fragments at 1×, 1.25× and 2× (`m2-inline.md`'s footnotes too); page pixel diff at 1× 1.5–2.6 %;
warm README layout 2.52 ms (5c: 2.38, A/B best of 3, inside the noise).

**Implemented (M2 task 5e, ADR-030): tables, a footnote's bullet list.** `Context.layoutTable` measures every cell
(`measureInline`: its text laid out at every opportunity without `break-word`, and unbounded; `lines.lineInlineSize`
of the widest line, inline padding included), keeps each column's widest min and max plus the cell frame (26 px of
padding and two half borders), sizes the box and the grid (`table.widths`) and shares the grid's width
(`table.distribute`). Rows stack from half a border below the box's top; a cell's text is laid out at its column's
width less the frame, aligned (`th` centred, else the column's GFM alignment: `lines.alignLines`), and centred
vertically in the row once its height is known (`shiftRange` between per-cell marks). Paint: a row background per row
(`bg_muted` for even body rows: `tbody tr:nth-child(2n)`), the cells' inline rects, then one `border_default` rect per
row edge and column edge, centred on it. The box is a scroll container: a `Clip` (scroll width = the grid's) that its
texts and rects (`Rect.clip`) point at. The dump prints the first row's cells as `th`. A footnote's bullet list
(`.footnotes ol ul`) is laid out as an inline-block on a line of its own (`layoutInlineBlock`): `maxContent` wide (lists,
items and paragraphs; otherwise the available width), 1rem down and in, no margin collapsing through it
(`edgeMargin` stops there); when it ends the footnote, the back-links follow on that line, after an atomic span the
list's width (`Style.leading_box`). Measured: `m2-tables.md` matches Chromium's boxes at 1.25× and 2×, `m2-footnotes.md`
(with the list) at 1×, 1.25×, 2×; page pixel diff at 1× 1.58 % (tables) and 1.31 % (footnotes).

**`layoutBlock(ir, block, content_width_px, scale, style, caches) → LayoutBlock`** is pure, deterministic and
thread-safe. Output: `height_px`, lines, fragments (glyph runs, rects, images, paths, math boxes), and a hit index.
Layout never reads colours, so a theme change only redraws (§10).

**Tables:** CSS auto layout as Blink computes it (ADR-030, implemented in 5e below). If Σmax fits, every column
gets its max; otherwise the spare width above Σmin is shared in proportion to (max − min). If Σmin overflows, the
grid keeps Σmin and the table box scrolls horizontally (M4: a per-view offset; GitHub uses `overflow: auto`).
**Code blocks:** no wrapping; horizontal scroll per block (`:set wrap` soft-wraps them).
**Images:** the box is reserved from `width`/`height` attributes (px, or a whole percent of the content width;
ADR-072), or from the intrinsic size once known (M5 task 1b: `layout/images.zig`, `max-width: 100%` keeps the
ratio); until then the placeholder is measured
from its label (alt text, source and reason) plus 6 px padding, so it never uses an arbitrary default. An image
is one atomic inline span; its label is a marker text centred and clipped in the box (`fragments.zig` paints the
`img` fragment and the placeholder rect). §17 `image_placeholder`, `image_broken`; ADR-066.
Once a texture exists (M5 task 1c) the entry is `drawable`: the placeholder and its label are left
out, and `render/block_draw.zig` draws the image quad over the same reserved box, after the block's
text. The `img` fragment carries the image index and its clip (ADR-067).
**Viewport:** first visible block found by binary search on the prefix-summed y offsets. Visible blocks
± one screen are drawn.
**Text positions:** `TextPos { block, byte }` in each block's *rendered text*. Layout maps TextPos ↔ (line, x)
for hit testing. Caret, selection, search and hints all use it.
**Huge documents (M9):** lay out the viewport first, estimate the height of off-screen blocks, and refine in the
background. The scroll anchor keeps the view stable while refining.

---

## 7. Rendering

- One SDL_GPU device shared by all windows, a swapchain per window. VSYNC present (MAILBOX when available).
  The swapchain is `SDR` (UNORM: blending happens on sRGB-encoded values, ADR-021), and colours stay encoded
  bytes end to end. All SDL_GPU calls live in `platform/` (`gpu.zig`: device, swapchain, offscreen; `quad.zig`:
  the quad pipeline; ADR-015: one wrapper module per C library). `render/` stays pure: it builds draw lists and
  encodes PNGs.
- **Quad pipeline (M1, `platform/quad.zig`):** one instanced draw per frame, a 4-vertex triangle strip per
  `render.draw_list.Instance` (48 B, fields checked against the shader by comptime offsets), two samplers (R8 mask
  page, RGBA colour page, nearest, `texelFetch` at 1:1). Per frame, one command buffer: a copy pass uploads the
  instances and each page's `takeDirty` rectangles (rows packed, offsets aligned to 4 for Vulkan), then one
  render pass clears and draws. Transfer buffers are mapped with `cycle = true`; atlas textures are written with
  `cycle = false` (cycling would make the whole page undefined). That is safe because the atlas only rewrites free
  or evicted shelves (no instance of the frame being built samples them), and a frame still in flight is ordered
  before the copy by the barrier SDL's Vulkan backend puts on the texture (one queue). A frame with no swapchain
  image (minimised) still uploads, or its rectangles would be lost. Everything is created once: the instance
  buffer (12 MiB, `draw_instances_max`), its transfer buffer, a page-sized transfer buffer per page (4 + 16 MiB);
  host-visible memory is touched only as far as a frame writes. Writes with `cycle = true` give a resource still
  used by a frame in flight a new internal copy (SDL's contract), so with SDL's default of 2 frames in flight a
  window holds at most 3 copies: 132 MiB of address space, not 44 (M1 review). Measured peak RSS at the first frame
  (offscreen, Intel, GPU driver included): 38 MiB empty, 43.6 MiB with the 57 KB README (budget: 60 MB without
  the driver). RSS while scrolling in a window is measured with M3's tracing. Measured: pipeline 0.4 ms (Mesa's shader cache);
  the process's **first texture** costs 14–15 ms (driver set-up, not size: the 16 MiB page after it costs 1.3 ms).
- **Clipping (M2 task 5d, ADR-029, user's choice):** the draw list is a run of segments, each an instance range and an
  optional clip rect in whole pixels (`DrawList.setClip`, `finish`); `QuadRenderer.record` issues one draw per segment
  after `SDL_SetGPUScissor` (the clip clamped to the target; an empty one is skipped). A code block's text is one
  segment, clipped to its padding box snapped to pixels (`block_draw.snapClip`). A segment with nothing drawn merges back.
  At most `limits.draw_segments_max` (1024) a frame; past it, `DrawListFull`. Measured: 41 segments a frame on the 4K
  README bench: submit p50 0.10–0.12 ms, as with one draw.
- **Frame building (M1, `render/text_draw.zig`, `app/document_view.zig`):** visible paragraphs → glyph quads,
  epoch = frame number. `Session.buildFrame` asserts that it made no allocation: `core.CountingAllocator` wraps
  every allocator the app has, and `document_view.Footprint` covers what frame building reaches without one (the
  used bytes of every arena of the text system and the document, and the faces opened), since none of those
  structures holds an allocator (M1 review: the counter alone couldn't fail). FreeType's own mallocs while
  rasterising a new glyph are ADR-005's flagged exception. `zig build bench` checks the same while scrolling.
  `drawVisible` finds the first block in view by binary search on the prefix-summed tops (M2 task 5a; M1 walked
  the paragraphs from the top: 0.9 ms p99 at 4K on 380 000 paragraphs). A full atlas page skips only the glyphs that miss (cached ones still draw) and
  logs the count (user's choice: skip and report; measured: a page holds 3 500–4 000 distinct 32 px CJK glyphs in
  one frame, a 4K screen at 2× ≈ 4 900 CJK positions, so only near-all-distinct screens overflow).
- **Frame CPU (M1 task 6, `zig build bench`, enforced):** in-process on the boot GPU, a 3840×2160 offscreen target,
  the README scrolled top to bottom twice in 240 frames per pass; a frame's CPU = `DocumentView.buildFrame` +
  `Gpu.drawOffscreen` (record, uploads, submit; the swapchain acquire is left out, as the budget says), with the GPU
  drained between frames outside the timing. Measured: at 1× (10 400 quads) p50 0.25 ms, p99 0.51–0.52 ms; at 2×
  (6 100 quads) p50 0.18–0.20 ms, p99 0.36–0.48 ms; 0 allocations. The budget (4 ms) is enforced on the p99.
- **Glyph upload (M1 task 6, measured, no budget):** the README's first frame rasterises 74–90 glyphs (25–30 µs
  each, every face's auto-hinter set-up included); the process's first upload costs 2.6–5.3 ms of driver set-up,
  later ones 0.25 ms. Worst case, one 4K screen of 4 000 distinct CJK ideographs: rasterisation 65 ms (16 µs per
  glyph), upload of 1.26 MiB of atlas 1.3 ms, GPU 1 ms. So rasterisation, not upload, is what can break the frame
  budget: a first scroll through a CJK document meeting ≳ 250 new glyphs in one frame passes 4 ms. **Open (M3,
  with the scheduler and workers):** rasterise ahead of the viewport on a worker, or cap rasterisation per frame
  and draw the missing glyphs on the next frames (unlike a full atlas, this converges: drawn glyphs stay cached).
  **M3 task 7a (ADR-046):** a window frame stops rasterising 2 ms after it starts (`limits.frame_raster_ns_max`) and
  the frames right after draw the rest; CJK scrolling at 4K is now p99 ≈ 2.4 ms. **7b (open):** raster jobs on the
  workers (each with its own `FT_Library` and faces over the shared font bytes), prefetching a screen ahead and
  behind the viewport, so a continuous scroll meets no missing glyph (3 workers ≈ 2 700 glyphs per 16.7 ms).
  **7b-1 (ADR-047):** the misses a window frame's deadline refuses go to the workers in raster jobs (32 glyphs each,
  ≤ 2 048 pending), the UI thread inserts the bitmaps and redraws on their wake; a jump onto an unseen 4K CJK screen
  completes after 15–47 ms instead of 80–187. An insert keeps the frame before's glyphs too, so drawing a screen over
  several frames converges. **7b-2 (ADR-048):** after each complete frame, the half screen ahead (both sides on a new
  layout) is walked every quarter screen scrolled and its misses go to the workers as low-priority jobs, inserted as
  unused glyphs; a 60 Hz read through distinct 4K CJK leaves 2 of 116 frames short at 1× (the opening screen) and
  20 of 261 at 2×, where the 4 MiB mask page holds ≈ 1.7 screens (was 92 of each without prefetch).
- **Startup (M0, measured, ReleaseFast, i5-1035G1):** GPU select 0.1 ms · `SDL_Init` 5–8 ms · window 0.4 ms ·
  GPU device 27–38 ms (ADR-016) · swapchain 5–16 ms · first clear-and-present 5–10 ms. Total 45–75 ms before
  any document work. `mdr --first-frame-and-exit` prints this breakdown, and `zig build bench` enforces the
  100 ms budget on the median of 11 runs with SDL's offscreen driver on the real GPU (M0, empty document: 34 ms;
  no Wayland handshake, so a few ms low). Since M1 task 6 it opens the 57 KB README (`tests/bench/`). `-Dbench-window` adds real windows (user's choice, M0 review).
  Since the M2 review (ADR-037) the total starts when the bench spawns mdr (`MDR_BENCH_SPAWN_NS`), so exec and
  loading the shared libraries count: ≈ +10 ms, 65 ms median.
- **Startup (M1 task 5, user's choice):** after the window exists (its size and scale are known), a worker thread
  sets up the text system, reads the document, lays it out and rasterises the first screen's glyphs
  (`DocumentView.warmGlyphs`, which leaves the dirty rectangles for the first frame to upload), while the main
  thread creates the GPU device. ADR-018's driver retry joins the worker before `setenv` (fontconfig calls
  `getenv`). Measured on the 57 KB README (ReleaseFast, offscreen, real GPU): worker 30–35 ms, hidden behind the
  device's 28–38 ms (main thread waits 0–3.5 ms); first frame 4–6 ms; total 50–60 ms (sequential, on a 400-byte
  fixture: 67–82 ms). Headless runs the same job inline. `zig build bench` (task 6, README): median 51.7–52.6 ms.
  The critical path is now GPU device 28–33 ms, then "pipeline" 17–20 ms (the process's first texture, 14–15 ms
  of it), then the first frame 4–6 ms; the worker's 28–33 ms stays hidden behind the device.
- **Hidden windows:** a frame presented while the screen was locked (MAILBOX) returned without blocking. Recheck
  under VSYNC and on hidden workspaces in M3, where live updates draw while the window may be hidden.
- **Primitives** (one instance format, 48 B): `rect` (SDF rounded rect + border), `glyph` (R8 mask or RGBA
  color page), and `image` (M5 task 1c, ADR-067: `Instance.texel_x` indexes `Frame.images`, a linear
  sampler in fragment slot 2, UV 0..1, decoded RGBA8 premultiplied in the shader; one draw per image
  because the texture changes). Plus `path`: pre-tessellated triangles with per-vertex coverage for AA,
  used for diagram edges/shapes (octicons and the check mark go through the mask atlas: ADR-028, ADR-029).
- **Shaders:** `shaders/quad.{vert,frag}` (one shader that branches on kind) and `shaders/path.{vert,frag}`.
  GLSL 450 → SPIR-V via `glslangValidator` in a build step (`-Os -g0`, 3.3 KB each), embedded with `@embedFile`
  of an anonymous import whose root is the `.spv`.
- **Frame:** only when dirty (input, animation, new layout, asset ready). Build the draw list from visible
  LayoutBlocks + overlays (selection, search hits, hint labels, caret, tab bar, status line, command line,
  outline), upload through a preallocated transfer buffer, run one render pass. Overlays use the same primitives.
- **Animation:** smooth scroll (see §17) requests frames until it settles, then the loop goes back to blocking
  in `SDL_WaitEvent`.
- **Headless:** `--render-png out.png --width N [--theme light|dark]` renders the whole document height to an
  offscreen `R8G8B8A8_UNORM` texture holding sRGB-encoded values, as a window's SDR swapchain does (ADR-021); at
  most 16 384 px tall until M2 tiles it,
  downloads it through a transfer buffer, and writes a PNG (ADR-017) under a temporary name, renamed when complete,
  so a failure never leaves a partial file (the output must be a regular file: not `/dev/stdout`). The document path and `--width` are checked before SDL starts (an
  error costs ~20 ms, not a GPU device). SDL runs with the `offscreen` video
  driver, so no display or compositor is involved. Headless never asks the desktop for its theme: `system`
  means light there, so renders are reproducible. Lavapipe and the Intel driver produce byte-identical PNGs for
  the M0 canvas. Goldens and agents depend on this.
- **Chrome:** tab bar (only with > 1 tab; GitHub's UnderlineNav at the top, ADR-059), status line (mode · doc · position % · live/stale/deleted indicator),
  command line, hint labels, outline overlay, toasts. All themed.

---

## 8. Live update and IPC

**Watcher.** One inotify fd. For every open doc, watch its *parent directory* with
`IN_CLOSE_WRITE | IN_MOVED_TO | IN_CREATE | IN_DELETE | IN_MOVED_FROM | IN_DELETE_SELF`.
A fixed table maps (wd, name) → doc ids. This catches in-place writes (`CLOSE_WRITE`), atomic rename saves
(`MOVED_TO`) and vim's rename-original-then-create pattern. `MODIFY` is not watched (it fires mid-write; ADR-039).
The watcher thread forwards raw events through a ring; the table and the policy live on the UI thread. A deleted file keeps its last render and the
status line shows "deleted". A 0-byte read of a previously non-empty file with no `CLOSE_WRITE` yet → wait
for the next event. Local images of the shown plan are watched too (M5 task 5, ADR-070): one (directory,
name) entry per file keyed by its source, at most `image_watches_per_doc_max` (32) per document and
diffed against each shown plan. A complete save drops the decoded bitmap and GPU texture and re-decodes;
a delete shows the missing placeholder.

**Single instance.** Socket at `$XDG_RUNTIME_DIR/mdr.sock` (fallback `/tmp/mdr-$UID.sock`), mode 0600, next to
`mdr.lock`. Whoever holds an exclusive `flock` on `mdr.lock` is the instance: it unlinks a stale socket, binds and serves.
`mdr file.md` otherwise connects → sends `HELLO`, `OPEN` (realpath, focus) → exits 0 (1 if the instance answers `ERROR`).
The lock makes two simultaneous starts safe, and a crash releases it (ADR-041). `mdr --daemon` starts warm with a hidden
window, mapped by the first `OPEN` (used by the nvim plugin). Until M4 task 5d-2's routing, an `OPEN` shows its document in the
active tab (ADR-058, ADR-059).
The bench and headless renders never use IPC.

**Wire protocol v1.** Frame = `u32 LE length (type + payload) | u8 type | payload`. Max frame =
`doc_bytes_max + 4 KiB`. Paths are absolute UTF-8.
| type | name | payload |
|---|---|---|
| 0x01 | HELLO | u16 protocol version, u8 client kind (cli=0, nvim=1) |
| 0x02 | OPEN | u8 flags (bit0 new window, bit1 focus) ‖ path |
| 0x03 | BUFFER | path ‖ 0x00 ‖ u32 changedtick ‖ full buffer text |
| 0x04 | CURSOR | path ‖ 0x00 ‖ u32 line (1-based) ‖ u32 col |
| 0x05 | CLOSE | path. The buffer was detached, so revert to the disk contents |
| 0x06 | FOCUS | path |
| 0x7F | ERROR | (server → client) UTF-8 message |
An unknown type, an oversize or malformed frame, or a first frame other than `HELLO` → `ERROR`, then close the
connection. The frame parser is fuzzed. Validation rules: ADR-041 (3).

**Source of truth.** While an nvim client streams `BUFFER` for a doc, its contents win. A later disk event is
applied only if its content hash differs from the last buffer. `CLOSE` reverts to disk, and so does the client
disconnecting without one. The text travels through a per-path incoming slot (latest wins), not the request ring
(ADR-042).

**Scroll anchoring.** Before swapping in a new layout, record (top-visible block key, offset inside it). After,
restore it, falling back to the nearest block by source offset. Implemented in `app/scroll_anchor.zig` (ADR-040): the
nearest repeat of the key; else the last block starting at or before the old source start, offset clamped to its
height; scroll 0 stays 0. The scroll is kept in 1/64 px, so anchored content lands on the same pixels. With CURSOR sync: line → block via binary search
over `src_start`, then scroll just enough to keep that block visible; a block taller than the view is cut into one
band per source line and the line's band is kept visible instead (`app/cursor_sync.zig`, ADR-042).

**Neovim plugin** (`editors/nvim/lua/mdr/init.lua`): `require("mdr").setup{ auto = true }` (`auto`: entering a
Markdown buffer OPENs it without focus; otherwise only `:MdrOpen`'s buffers are followed). Commands `:MdrOpen`,
`:MdrClose`, `:MdrToggleSync`. On markdown buffers: `TextChanged`/`TextChangedI` → `BUFFER`, throttled to one
per 16 ms (leading edge at once, then one trailing-edge `vim.uv` timer). `CursorMoved`/`CursorMovedI` → `CURSOR` (throttled).
`BufWritePost` → final `BUFFER`. `BufUnload` → `CLOSE`. Transport: `vim.uv.new_pipe()`; if the socket is missing,
spawn `mdr --daemon` and retry. Frames are built with `string.char` + `bit`, because LuaJIT has no `string.pack`.

---

## 9. Interaction (vim)

**Object model.** `Doc` (content, shared) ← `View` (per tab: scroll, caret, selection, per-table/code
h-scroll, marks, jumplist) ← `Tab` ← `Window` (SDL window, tab list, active tab). A document's `<details>`
open states live with its `Place`, not the view (ADR-069): every tab and window of the document sees the fold.
One doc can be shown in several views. ADR-058 (task 5b): the document table (`app/docs.zig`, `docs_max` slots
reserved at startup, Vim's buffer numbers), hidden documents loaded and watched, a full table unloading the least
recently shown hidden one; a document keeps the `Place` (scroll, h-scroll) a view left it at. ADR-059 (task 5c): a
`View` per tab, the active one's in the window and the others parked (`app/tabs.zig`, Vim's rules), the tab bar
(§17 `tab_bar_look`); a live edit moves every view of its document. ADR-060 (task 5d-1): a document keeps a layout per window that shows it (a lane: that window's width and scale), and a live edit memo-relays out each.

**Machine** (`src/vim/machine.zig`): pure, no allocator. Input `Key { char, named, ctrl }` (the typed
character, ADR-050). State: mode, count, pending prefix (`g z [ ] m ' y <leader>`; caret/visual: `g z`) and the
`:`/`/` line. Output `?Command`; the app reports back only when a hint resolves (`Machine.enter`). The grammar is
prefix-free, so no key waits on a timer. The command line (`:`) is parsed by `src/vim/cmdline.zig`. Both are covered
by exhaustive table-driven tests and never allocate. Hint mode passes typed characters through (`hint_key`): the app
owns the labels. Pan mode: `hjkl`, `+`/`=`/`-`, `0`. H-scroll mode (wide tables/code, ADR-054): `h` `l` 40 px, `0` `$` smooth. Esc leaves
each mode one level (visual → caret → normal), after first cancelling a typed count or prefix.

**Normal mode (moves the viewport):**
| keys | action |
|---|---|
| `j` `k` / `C-e` `C-y` | scroll one line (count) |
| `C-d` `C-u` | half page · `C-f` `C-b`: page (`Space` is the leader, so it does not page) |
| `gg` `G` `{n}%` | top · bottom · percent |
| `{` `}` | previous / next block · `[[` `]]`: previous / next heading |
| `/` `?` `n` `N` | incremental smart-case search over rendered text, all matches highlighted (ADR-052: from the viewport's top, wraps with Vim's messages, `/<CR>` repeats, Esc on the line goes back) |
| `f` · `F` · `yf` | hint: activate · activate in a new tab · yank the target (URL / code text) |
| `v` | caret mode at the first visible word |
| `gt` `gT` `{n}gt` | tabs |
| `gO` | outline overlay: type to fuzzy-filter headings, `C-n`/`C-p` (`C-j`/`C-k`) move, Enter jumps, Esc closes (ADR-065) |
| `C-o` `C-i` · `m{a-z}` `'{a-z}` | jumplist · marks (per view; `:marks` lists them, ADR-065) |
| `za` | toggle the `<details>` at the caret, else containing the viewport's top (ADR-069; per document, every view follows) |
| `C-+` `C--` `C-0` | zoom |
| `r` | reload from disk · `q`: close view · `Esc`: clear highlights / leave mode |
| `<leader>t` (`Space t`) | cycle theme: system → dark → light → system (§17) |

**Caret mode:** `h j k l w b e W B E 0 ^ $ gg G { }` move the caret over rendered text; the viewport follows
(ADR-055: stops are glyph clusters, `j`/`k` go to the nearest line below/above at the wanted screen x, a wide
container scrolls to show the caret, a live edit carries it).
`zz zt zb` position it. `v` starts charwise visual, `V` linewise visual (a line is a *rendered* line; a table row
is one line). `o` swaps the selection ends. `y` yanks the **rendered text** of the selection as Chrome copies it
(ADR-056), `Y` yanks the **Markdown source** lines behind it (from the first touched leaf block's line to the
last's). Both go to the clipboard and the primary selection (§17); while visual mode lasts, primary follows the
selection.
`Esc` returns to normal mode.

**Hint mode:** labels from the hint alphabet (§17) go on visible actionables: links, anchors, footnote
refs/backrefs, code blocks (copy), images (zoom view), diagrams (pan/zoom mode: `hjkl` pan, `+`/`-` zoom,
`0` reset), `<details>` (toggle), wide tables/code (h-scroll mode). Checkboxes are read-only in v1.
Typing narrows the labels; a unique match activates; a key no label starts leaves (Vimium's alphabet mode, ADR-053).
Labels sit at a target's first visible fragment; a code block's 8 px inside its top-right corner (GitHub's copy button).

**Command line:** `:e {path}` (relative to the doc's dir, tab completion) · `:tabnew {path}` · `:win {path}`
(new OS window) · `:b {n|name}` `:bn` `:bp` `:ls` `:marks` · `:q` `:qa` · `:reload` ·
`:set bg=dark|light|system` · `:set remoteimages=on|off` · `:set wrap` · `:set zoom=1.25`.

**Links:** `#anchor` → jump (pushes the jumplist). A relative `.md` → opens in the same view with a jumplist push
(like `gf`; `C-o` goes back); `F` opens it in a new tab; `other.md#frag` lands on the heading once laid out; a
leading `/` starts at the git repository's root (ADR-063). `http`, `https` and `mailto` links and other local files →
`xdg-open`, only on an explicit keypress: any other scheme (and a network-path `//host/x`) is refused with a message,
local paths resolve to an absolute path, and directories and runnable files (any exec bit, `.desktop`) are refused
(§17 `local_files`). The handler is found on `PATH` at startup and runs by double `fork`/`execve` from fixed buffers —
no allocation, no shell, no zombie, and it doesn't hold mdr's descriptors (ADR-064). The jumplist (`C-o` `C-i`) is
Vim's, per view (ADR-063).

**Status line** (ADR-057, §17 `status_line`): one row at the window's bottom, always shown. Left, newest first: the
open `:`/`/` line (its end in view), `:ls`'s prompt, a hint's note, a buffer command's message (ADR-058), a failed command's message (until the next key), the mode message
(`-- VISUAL --`, `-- VISUAL LINE --`, `-- H-SCROLL --`), the last search's note; errors in `fg.danger`. Right: the
document's path (`~` for home), `[deleted]` / `[layout failed]`, and Vim's ruler position `Top`/`Bot`/`All`/`NN%`.

**Clipboard:** `SDL_SetClipboardText` + `SDL_SetPrimarySelectionText` on a yank; `SDL_SetPrimarySelectionText`
alone as a visual selection changes (at most once a frame, ADR-056).

---

## 10. Theme

Modes: `system` (default), `light`, `dark`. At startup, `SDL_GetSystemTheme()`; afterwards
`SDL_EVENT_SYSTEM_THEME_CHANGED`. On Linux SDL reads the xdg-desktop-portal `org.freedesktop.appearance
color-scheme` over D-Bus. Verified in M0: on the dev machine the portal answers 1 and SDL reports dark at startup
(a live switch is checked by hand, see ROADMAP M0). If SDL reports unknown → light. A pinned mode ignores theme
events for drawing but still records them (`FrameState.system_scheme`), so switching back to `system` resolves
without an SDL call from the pure policy (`FrameState.setMode`). A switch only redraws: layout is cached by width
and scale and never reads colours, the atlases hold colourless masks (and emoji), so it costs one frame like a
scroll (≈ 0.2 ms CPU at 4K, M1 frame bench). Runtime switching (M2): `:set bg=dark|light|system` (also `se`,
`background`) through a blind command line until M4 draws one: `:` opens it, Enter runs it, Esc cancels,
Backspace on an empty line closes it, the window title echoes it ("mdr — :set bg=dar"), and an error is logged
(`vim/cmdline.zig` parses, and since M4 task 1 the vim machine drives the line, ADR-050). `:` is matched by the character the key types
(`KeyPress.char` = `SDL_GetKeyFromScancode(scancode, mod, false)`): SDL3's key events carry the unshifted
keycode (Shift+`;` arrives as `;` with Shift held, measured on Wayland), and the shifted key differs by layout.
The title is the only echo, and Hyprland draws no title bars, so the line is effectively blind until M4 draws
it; `<leader>t` (§17) was therefore bound in M2 too (the user's choice): `pending_leader`, then `t` cycles the mode,
and any other key cancels the leader.
Tokens (`src/style/theme.zig`, `theme.tokens(scheme)`): all 50 colours github-markdown-css 5.9.0 defines
per scheme: 20 UI colours (`bg_*`, `fg_*`, `border_*`, `focus_outline`, incl. the alert pairs) and the 30-colour
prettylights syntax palette (`syntax.*`). Names mirror the CSS custom properties; a test checks every value
against the pin (ADR-025). Stored sRGB-encoded with straight alpha (`border_muted` and `bg_neutral_muted` are
translucent). Colours are applied at draw time only.
Theme-conditional content (`#gh-dark-mode-only`, `#gh-light-mode-only`,
`<picture><source media="(prefers-color-scheme: dark)">`) is resolved when the image plan is made for the
effective scheme (ADR-070): `<picture>` picks its source, a suffix marker makes the entry `hidden` so layout
drops the run and its box changes, and `images.generation` carries the change into the memo key. Switching
the scheme re-plans the shown generation in place.

---

## 11. Syntax highlighting

- Vendor tree-sitter **0.26.8** in `vendor/tree-sitter/{include,src}` (upstream's `lib/`; MIT; the in-tree
  choice and flags are ADR-073) and compile `src/lib.c` as a single translation unit. The runtime is static:
  grammars are `.so` files loaded with `dlopen`, never linked.
- `ts_set_allocator` → a bounded allocator (`src/highlight/allocator.zig`, ADR-073): the callbacks are
  process-global but read a thread-local `BoundedArena`, so each worker parses into its own 256 MiB reservation
  (8 MiB retained; `limits.highlight_scratch_*`, allocated by `Highlighter`). Blocks carry a 16-byte size header; `free` is a no-op and `reset` reclaims after the
  parser and tree are gone. An exhausted arena `longjmp`s to an armed `JmpScope` (the cmark model, ADR-023).
- **Grammar discovery**, first match wins: `$MDR_GRAMMAR_PATH` (colon-separated) → `$XDG_DATA_HOME/mdr/grammars`
  → the directory injected by the Nix package wrapper (`$MDR_GRAMMAR_DIR`). nvim-treesitter's
  parser/queries roots are planned but not implemented: `:set nvimgrammars` does not exist yet. Each root
  tries `<root>/<lang>/parser` (nix grammar packages: a shared
  object, queries in `<root>/<lang>/queries/`), `<root>/<lang>.so` and `<root>/libtree-sitter-<lang>.so`
  (queries in `<root>/queries/<lang>/`). Never relative to a document. A fence word is only used as a
  path/symbol component when it is `[a-z0-9_-]` (`aliases.canonical`): a document cannot choose a
  path outside the roots (`../../../tmp/evil` is refused before `candidatePath`).
- **ABI check:** the runtime accepts grammar ABI 13–15 (`TREE_SITTER_MIN_COMPATIBLE_LANGUAGE_VERSION`..
  `TREE_SITTER_LANGUAGE_VERSION`). Grammars outside the range are skipped, logged once and cached as a
  failure; a missing grammar is silent (plain monospace).
- **Aliases:** `js→javascript`, `ts→typescript`, `sh|shell|zsh|console→bash`, `py→python`, `rs→rust`,
  `yml→yaml`, `md→markdown`, `c++|cxx→cpp`, `h→c`, `patch→diff`, …
- **Captures → GitHub prettylights classes** (`src/highlight/captures.zig`), light and dark through
  `theme.Paint`: the names mirror the CSS custom properties, and `layout/syntax.zig` maps a class to
  its text paint and background. Rules match a capture name or its dot-separated children
  (`markup.heading.1`), most specific first; `spell`, `operator`, `punctuation` and unknown names
  colour nothing, as GitHub leaves them plain. The pinned `.pl-*` rules decide the classes' bold and
  italic. `diff` blocks also get GitHub's line classes (ADR-074, corrected by ADR-076): `diff --git`
  is `pl-c1` (constant), `@@` is `pl-mdr` (bold), `---`/`+++` take the `pl-md`/`pl-mi1` deleted/
  inserted backgrounds, `index` is forced plain, and `+`/`-`/`!` whole lines are
  `pl-mi1`/`pl-md`/`pl-mc`, all at maximum priority.
- **Pass** (`src/highlight/pass.zig`): `Highlighter` caches one compiled query per grammar in a
  resident arena (a missing or invalid query is cached as a failure too), pre-maps capture ids to
  classes, reads `#set! priority N` per pattern, and resolves overlaps with a boundary sweep
  (highest priority, then latest order, so nested captures win). A parser and a query cursor are
  created per block in a scratch arena and deleted before it is reset (a parser keeps its parse
  stacks in the arena). Limits: `highlight_captures_max`, `highlight_patterns_max`,
  `highlight_captures_per_block_max`, `highlight_block_bytes_max`. `fill` runs after the parse on
  the parse worker; each worker owns one `Highlighter` (M6 task 3), so no mutex serialises the
  pass. A missing grammar is the documented plain-monospace fallback, and no highlight failure
  fails the document.
- **Span cache** (`src/highlight/cache.zig`, M6 task 3): the process keeps one bounded cache keyed
  by (canonical language, 64-bit Wyhash of the block text). A hit copies the block-relative spans
  into the IR without touching tree-sitter; an empty list is a hit too. A fixed key table
  (`highlight_cache_entries_max`) and a fixed span pool (`highlight_cache_spans_max`) are evicted
  by exact LRU and compacted in place, so the memory is bounded at startup and a block larger than
  the pool is simply not cached. Incremental reparse splices unchanged blocks, so they hit.
- **Predicates:** `#eq?`, `#any-of?`, and `#match?`/`#lua-match?` (ADR-076). The latter two compile
  into a bounded subset in `src/highlight/regex.zig`: anchors, `.`, `*`, `+`, `?`, classes with
  ranges and negation, groups/alternation, `\d \w \s` and Lua `%a %d %s %w %l %u %x`; a 1 KiB
  pattern, a 256-byte subject and a 32 768-step work budget (nested repeats such as `((a*)*)*b`
  terminate; exhaustion fails the predicate closed). A pattern outside the subset fails closed (its
  captures keep the block's colour), never "passes for every identifier". `#is?`/`#is-not?`/`#contains?` still pass
  (no analogue); `#set!` is read when the query is loaded.
- **Layout:** a code block's text run is split at highlight boundaries into spans, each painted in
  its class's colour; the markup backgrounds are rects per line segment, clipped with the block
  (ADR-074). A missing grammar falls back to plain monospace with no error.

---

## 12. Math engine

**Syntax (GitHub):** inline `$…$` (the opening `$` is not followed by whitespace; the closing `$` is not preceded
by whitespace and not followed by a digit) and `` $`…`$ ``. Display `$$…$$`. Fenced ```` ```math ```` blocks.
`\$` is a literal dollar. Implemented as a cmark-gfm inline extension, so emphasis never sees `_` or `*`
inside math.

**Pipeline:** tokenize → parse (target = KaTeX's supported-functions list; macro table; environments) →
math list (ord, op, bin, rel, open, close, punct, inner; fractions, radicals, scripts, accents, over/under,
delimiters, spacing; styles D/T/S/SS, cramped) → TeX Appendix G layout with constants from the OpenType MATH
table:
- `hb_ot_math_get_constant` (AxisHeight, FractionRuleThickness, numerator/denominator shifts and gaps,
  sub/superscript shifts, ScriptPercentScaleDown, RadicalVerticalGap, …)
- `hb_ot_math_get_glyph_italics_correction`, `…_top_accent_attachment`, `…_kerning`
- `hb_ot_math_get_glyph_variants` + `hb_ot_math_get_glyph_assembly` for stretchy delimiters and radicals

Output: `MathBox { width, height, depth, items: [glyph | rule] }`. Inline boxes sit on the text baseline.
Display boxes are centred, and scroll horizontally if wider than the column.

**Font:** fontconfig `:lang=und-zmth` (Latin Modern Math, then STIX Two Math). Inline size = surrounding text;
display ≈ 1.2× *(verify against GitHub/MathJax references)*.
**Errors:** never crash. Show the TeX source in the caution colour; the status line shows the parse error
when the caret or a hint is on it.
**Tests:** `tests/math/*.tex` → box-tree snapshots (`.box.txt`), `tests/fixtures/math.md` golden gallery,
parser fuzzing.
**7a (core):** ord/op/bin/rel spacing, `\frac`, `\sqrt[n]`, `^ _`, `\left…\right`, Greek, `\mathbf \mathrm
\mathit \mathbb \mathcal` (Unicode math alphanumerics), accents (`\hat \bar \vec \tilde \dot`), big operators
with limits, `\text`, spacing, `\operatorname`.
**7b:** matrix/pmatrix/bmatrix/vmatrix, cases, aligned/align*, gathered, array, `\overbrace`/`\underbrace`,
`\stackrel`, `\color`, `\boxed`, `\newcommand`.

---

## 13. Mermaid

**Dispatch:** a fenced block with info `mermaid`. Its header keyword picks the diagram type. Unsupported → shown
as a code block with a small "unsupported diagram type: X" note.
**Shared infra:** lexer helpers; `Scene { nodes (shape, bounds, label), edges (spline, markers, label),
clusters, decorations }` → path/rect/glyph primitives. Colours and fonts come from Mermaid's `default` (light)
and `dark` themes, which is what GitHub shows. Text is measured with our own shaper, which is exact.

**Layered layout** (`src/diagram/layered.zig`, a port of dagre):
1. acyclic: greedy feedback-arc-set → reverse those edges
2. rank: network simplex (longest-path init → feasible tight tree → cut values → exchange)
3. normalize: dummy nodes on edges that span more than one rank
4. order: DFS init, barycenter sweeps down/up + transpose, stop after 4 sweeps with no improvement
5. position: Brandes–Köpf (4 alignments, balanced)
6. route: points through the dummy nodes → `curveBasis` cubic B-spline (as Mermaid does)
7. `rankdir` TB/BT/LR/RL by coordinate transform
8. compound graphs (subgraphs) via dagre's nesting-graph approach (M8d)

**Order of diagram types:** flowchart/graph (all common node shapes; `-->`, `---`, `-.->`, `==>`, labels, `o`/`x`
heads; `classDef`/`style`/`class`/`linkStyle` subset) → sequence (participants/actors, all arrow kinds,
activations, notes, loop/alt/opt/par, autonumber; own layout) → pie → class → state (v2) → ER → gantt
(dateFormat subset, sections, tasks; timeline layout) → subgraphs.
**Performance:** runs on workers, cached by (content hash, font scale). ≤ 5 ms for a 50-node flowchart.
The previous render stays visible while a re-layout runs.
**References:** `tools/mermaid-ref.sh` (dev-only, mermaid-cli from the dev shell) renders `tests/mermaid/*.mmd`
for side-by-side review.

---

## 14. Images, HTML subset, network

**Sources:** local paths (relative to the doc's directory, or `file:`), `http(s):` (fetched by default, like
GitHub's image proxy; `:set remoteimages=off` is the single switch), `data:` (base64 PNG/JPEG/SVG).
Plain `http:` is fetched too: the user chose one switch for both schemes (§17 `remote_image_schemes`), so there
is no separate `insecureimages` option.
**Decoding:** `stb_image` (PNG, JPEG, GIF first frame, BMP) on workers. SVG via the ADR-013 winner.
Downscale at decode when over `image_pixels_max`.
**M5 task 1a (implemented):** `src/image/decode.zig` wraps the pinned stb_image (a source-only tarball; one
implementation unit in `src/c/`, so one translate-c module `c_stb` and one importer). Strokes are RGBA8, straight
alpha, top row first; `info` reads the header only (the reserved box) and `decode` checks the area *before* stb
allocates. Between `image_pixels_max` (64 MP) and a 2× hard cap the image is box-downscaled to fit; past the cap it
is refused with `error.TooManyPixels` (the stb temporary alone would be 512 MiB). `src/image/cache.zig` is the bounded
LRU both caches use: 512 fixed slots, `image_cache_bytes` for decoded pixels and `gpu_texture_bytes` for textures,
least-recently-used eviction, no allocation after `init`, 64-bit source hashes as keys. EXIF orientation is not
applied (stb doesn't); WebP/AVIF are placeholders until a later decoder.
**M5 task 1b (implemented):** `src/layout/images.zig` is the size table — status (pending/ready/missing/
undecodable), intrinsic and HTML sizes, `max-width: 100%` with the ratio kept. `Document.images` holds it and
`images.generation` invalidates memo reuse. Layout turns an image run into an atomic box; an image with no known
size gets a box measured from its label (alt, source, reason) and 6 px padding. The label is a marker text
(search and yank skip it), centred and clipped; `fragments.zig` adds an `img` fragment and a placeholder rect
(`bg_muted`, 1 px `border_default`, 6 px radius, `border_danger_emphasis` when broken). Hints on a standalone
image target its source; on an image inside a link, the link. The app leaves the table empty until task 1c fills
it, so the `m5-images` fixture shows pending placeholders. ADR-066.
**M5 task 1c (implemented):** `image/source.zig` resolves local paths (relative to the document,
query/fragment dropped, `%XX` decoded) and `file:`/base64 `data:` URLs into source keys;
`image/jobs.zig` reads and decodes them on the workers (≤ `image_encoded_bytes_max`, one job per
image, 64 in flight). The app owns `Generation.image_plan` (entries, keys, kinds, per-image cursor)
and the shared decoded-bitmap LRU (`image_cache_bytes`). `Generation.image_jobs` keeps a parse from
clearing an IR that jobs are reading; headless decodes synchronously. A finished decode bumps
`images.generation`, which re-lays out only from the new generation; a new version of an unchanged
image keeps the generation number, so the memo still reuses blocks. `platform/image_textures.zig`
caches GPU textures (`gpu_texture_bytes`) and retires evicted ones for three frames (ADR-067).
The placeholder stays until a texture exists; `missing`/`undecodable` keep the danger border and
reason. Remote `http(s)` sources were pending until task 3 (ADR-068).
**M5 task 2 (SVG spike, ADR-013):** the winner is vendored **lunasvg 3.5.0**, built with `zig c++`
and Zig's libc++, over plutosvg 0.0.8 whose element table has no `<text>`/`<tspan>`/`<style>` and
which therefore renders the badges' fills but no text (0 white pixels on the five flat-colour
badges). The spike built both with `zig cc`/`zig c++` at `-O2`/`-Os`, rendered `tests/fixtures/svg/`
at 1× and 4×, and compared with Chromium 158 headless on the same pinned DejaVu Sans: lunasvg's
intrinsic sizes are exact, its flat fills within 1/255, and with the shadow copies removed on both
sides its text differs from Chromium in 2.8–4.8 % of pixels at 4× (9.1–11.8 % at 1×; the residue is
glyph rasterisation/hinting; the `stars` badge is 11.3 %/22.3 % because its nested icon is missing). Full badges differ more (22–32 % at 1×) because `feGaussianBlur` is
unsupported and the two shadow `<text>` copies draw sharp; the integrated pre-pass drops
elements carrying an unrenderable `filter`, which measured closer to Chromium. Size: +616 KB
stripped over a C++ stub (lunasvg + plutovg + libc++; projected ≈ 2.0 MB of the 3 MB budget), cold
build ≈ 25 s. plutosvg is smaller (202 KB) but cannot render a badge.
**M5 task 2 integration (ADR-071):** the tarball in `build.zig.zon`, `src/c/lunasvg_shim.{h,cpp}`
(C ABI; translate-c cannot import C++), and `src/image/svg.zig` are in the build. `decode.zig`'s
`sniff` sends a prologue-tolerant `<svg>` root to `svg.zig`, whose pre-scan enforces the ADR-013 caps
(4 MiB encoded, depth 256, 65 536 elements, 16 Ki text characters, `<use>` depth 8 and no cycles,
render area fitted to `image_pixels_max`), drops filtered subtrees and non-`data:` `<image>` hrefs,
and renders directly into the caller's RGBA8 at the fitted size. `Session.init` registers
`MDR_SVG_FONT` (pinned DejaVu Sans; read in `main` before threads) as lunasvg's empty-family
fallback, else the body face; until a face is registered `<text>` is dropped (lunasvg 3.5.0's font
cache calls `bsearch` on a null array). Fault model measured: 546 truncation/bit-flip cases, 0
crashes; 50 000 nested `<g>` segfaults (hence the depth cap); `<use>` chains expand exponentially
(depth 12 ≈ 2.8 s), while a self-referential `<use>` hangs plutosvg. The corpus decodes at exact
sizes with text, and a 1 500-case mutation fuzz of a badge is clean.
**M5 task 3 (implemented, ADR-068):** `image/remote.zig` is one `std.http.Client` per process (thread-safe,
inside `images.Store`) with the system CA bundle, ≤ 5 redirects, `User-Agent mdr/0.0.0` and `Accept: image/*`
only; the request and a timer run as two `std.Io.Select` tasks, so the 10 s budget covers DNS, connect, TLS,
headers and body, and cancelling the request unblocks a hung server. The body is capped at
`image_encoded_bytes_max` while it is copied (a huge length or a gzip bomb is refused unread). ≤ 4 fetches run
at once on a dedicated fetch pool, so a hung server never holds a parse or raster worker. `image/disk_cache.zig`
caches encoded bytes at `$XDG_CACHE_HOME/mdr/img/<xxh3(url)>` (or `$HOME/.cache`, none without an absolute
base), written through a temporary name and renamed; 512 MiB / 16 384 files, LRU by mtime, pruned after each
write. `:set remoteimages=off` disables fetching and returns remote entries to the measured placeholder (alt
text and host), even a bitmap already cached; on re-uses a cached bitmap or queues the fetch again. Remote jobs
run on the fetch pool, decode there, and land on the same image result ring.
**M5 task 5 (implemented, ADR-070):** `#gh-dark-mode-only` / `#gh-light-mode-only` at the end of an image
URL hide it at the other scheme, as GitHub's CSS does: the plan entry becomes `hidden`, layout emits no
atomic box or label (an image-only paragraph keeps only its margins), and the source is neither fetched nor
decoded. `<picture><source media>` and the suffix compose (the winning source is checked too). Local image
files of the shown plan are watched (≤ 32 per document): a complete save drops the decoded bitmap and the
GPU texture and re-decodes it, a delete shows the missing placeholder; a per-entry revision rejects a decode
that was already in flight for the old bytes (and keeps those pixels out of the shared cache). The vertex
shader's image UV is 0..1 per quad (`texel_x` is
only the texture-slot binding), so several different images in one frame sample their own textures.
**HTML subset:** a tolerant tokenizer (tags, attributes, entities; comments dropped). The allowlist mirrors
GitHub's sanitizer:
`a b blockquote br code dd del details div dl dt em h1–h6 hr i img ins kbd li ol p picture pre q rp rt ruby s
samp source strike strong sub summary sup table tbody td tfoot th thead tr tt ul var`. Attributes:
`align alt height href name open src srcset media title width colspan rowspan`. Unknown tags are dropped and their
text kept. `<details>` is collapsed unless it has `open`. `<p align="center">` / `<div align="center">` → a
centred block (very common in READMEs).

---

## 15. Security model

- Documents are untrusted. Nothing in them can execute. Every parser is bounded and fuzzed.
- Only these leave the process: `xdg-open` (only on an explicit keypress), remote image GETs (opt-out), and
  clipboard writes. No telemetry.
- Grammars are native code: loaded only from the configured grammar dirs, never from document-relative paths.
- The IPC socket is 0600 in the user's runtime dir; both ends also check the peer's uid (`SO_PEERCRED`), and the lock
  file is opened `O_NOFOLLOW` and must be the user's own regular file (ADR-041). Frames are length-capped, paths must be
  absolute UTF-8.

---

## 16. Testing strategy

- **Unit and snapshot tests** next to the code. Text snapshots: IR dumps, layout box dumps, math box trees,
  diagram layouts.
- **Spec structure tests:** CommonMark + GFM spec examples. Compare cmark-gfm's own HTML renderer with
  `IR → debug-HTML printer` to prove the bridge loses nothing. Since M2 (ADR-032): `src/md/spec_test.zig` runs every
  example of the pinned cmark-gfm's `spec.txt`, `extensions.txt` and `regression.txt` (672 + 30 + 26, counts pinned)
  and the bench README through both; `canonicalize` flattens inline nesting on both sides; all must be equal.
- **Goldens:** `tests/fixtures/` holds commonmark, gfm, tables, alerts, footnotes, code, math, mermaid-*,
  images, html, a set of real-world READMEs (license-compatible), and a generated 1 MB `huge.md` for benches.
  Fonts are pinned by the Nix shell (`FONTCONFIG_FILE`) so renders are reproducible.
- **Corpus (M5 exit, ADR-072):** `tests/corpus/` holds 33 permissively licensed real READMEs with their local
  images, pinned by commit (`MANIFEST.tsv`, `SHA256SUMS`, `SOURCES.md`); `tools/fetch_corpus.sh --check` verifies it
  offline and `--refresh` rebuilds it (dev-only). `zig build corpus` runs every README through the production
  `DocumentView` path at 900 CSS px/1× and builds the real draw list band by band (2 048 px), failing on a
  `Shortfall`, an unready local image, an unlaid block or a layout error; `--network`, `--png` and `--fuzz N` add
  remote images, page PNGs and parse/layout fuzzing.
- **GitHub references:** `tools/gh-reference.sh` → `gh api markdown -f mode=gfm` → wrapped in the pinned CSS plus the
  ADR-025 overrides (link underline, 1 px hr, 1.25em `g-emoji`, `--bgColor-danger-muted`) on an
  `<html data-a11y-link-underlines="true">` page → screenshot via Playwright MCP (or headless chromium). Differences we accept are listed in §18.
  Only `mode=gfm` has task lists, alerts and GitHub's footnotes markup, but it is the *comment* renderer: every soft
  break becomes `<br>` (`mode=markdown` keeps them as spaces but drops task lists and alerts). So the script first
  rewrites real hard breaks as a literal `<br>`, then turns every `<br>` GitHub puts at a line end back into a
  newline (rule and limits in the script). GitHub's HTML is cached in `tests/reference/<name>.gh.html` (`--refresh`).
- **Box comparisons (M2):** `tools/chrome-boxes.sh` dumps Chromium's block boxes and text lines (`chrome_boxes.js`:
  physical px at 1/64, the body sized to `--width` because headless windows come out a few px off) and
  `zig build layout-dump` prints ours in the same format. Committed dumps (`tests/reference/<name>@<scale>x.boxes`)
  are compared by `src/layout/layout_test.zig`: boxes exact, text lines exact but for width (1/8 px).
- **Pixel review (M2):** `zig build gh-compare [-- --scale S --theme T --rows A-B names…]` renders each fixture with
  `mdr --render-png` (lavapipe) and screenshots the `gh-reference.sh` page in headless Chromium at the same width,
  scale and theme (`tools/gh_compare.zig`, its own general PNG decoder: Chromium's PNGs are RGB and filtered). One
  row per case: `diff%` (a channel off by > 2: anti-aliasing), `strong%` (off by > 128: something drawn in one render
  only), the last non-background row of each (a height drift) and the CSS row bands with the most strong pixels.
  `zig-out/compare/<case>.cmp.png` is ours | Chromium | diff. `strong%` and the bands find real differences;
  `diff%` is glyph edges. A whole-pixel shift of a line shows as a full line of strong pixels; compare row ink
  profiles inside the line's box (from the `.boxes` dump) to tell a shift from softer edges.
- **Benchmarks:** parse MB/s, IR build, shaping MB/s, layout µs per block, frame CPU, cold start
  (`--first-frame-and-exit`), edit-to-photon (inject `BUFFER`, timestamp → present), binary size, RSS.
  Since M3 task 6 (`tools/bench_live.zig`, ADR-043): open in running instance and edit-to-photon on ≈ 200 KB
  against a real `mdr --daemon` over IPC, timed by the per-version stamps it prints under `MDR_TRACE=1`. Since M3
  task 6b-2 (ADR-045) the edit row is enforced without the GPU time queued behind other clients (the kernel's DRM
  fdinfo gives our own engine time); the raw latency is printed beside it.
  `-Dbench-doc=<file>` runs the live rows on that document too; `tests/bench/images-readme.md` (50 412 B, three
  data-URL images) is the M5 check that images do not move the budgets. `-Dbench-live-only` runs only the live rows.
  Since M1 (`tools/bench*.zig`, on `tests/bench/nixpkgs-readme.md`): core micro-benchmarks, the text stages
  (graphemes, break opportunities, itemize, shaping uncached and cached, warm layout at 1× and above), frame CPU
  while scrolling at 4K (enforced; the README and, since the M2 review, a 2 000-column code block) with the first
  frame's glyph upload, and cold start (enforced).
- **Fuzzing:** cmark bridge, HTML tokenizer, TeX parser, Mermaid parsers, IPC frame parser, and (since M5's exit)
  every corpus README under 1–4 random byte edits (`zig build corpus -- --fuzz N`; 33 × 50 was clean).
- **Allocation audits:** tests run the frame/input paths with a counting allocator and assert zero allocations.

---

## 17. User-owned decisions (decided by the user, 2026-11-28)

UX choices that depend on personal taste. Agents must not change them. If a new taste question comes up,
add it here as `TODO` and ask the user.

```text
yank_semantics:  both: y = rendered text, Y = Markdown source span
theme_toggle:    "<leader>t", cycles system → dark → light → system (2026-12-09, kept by ADR-065)
hint_alphabet:   "fjdkslaghrueiwoqp" (Vimium default)
smooth_scroll:   on, 120 ms for C-d/C-u/C-f/C-b/gg/G (configurable; 0 = off); a key mid-animation retargets
                 (targets add up) with a fresh ease-out (cubic) leg from the current position (2026-12-07, ADR-051)
zoom_steps:      Chrome's levels 50 67 75 80 90 100 110 125 150 175 200 250 300 %; C-0 = 100 % (2026-12-07, ADR-051)
leader:          "<Space>" (so Space/S-Space are not page keys)
style_spec:      GitHub.com wins where it disagrees with the pinned github-markdown-css (2026-12-01, ADR-025)
code_scrollbar:  none until M4, then a thin overlay thumb over the bottom padding while a code block is scrolled or
                 focused; never layout space (2026-12-02, ADR-029). Also on wide tables; macOS's look: 7 px, 2 px inset,
                 rounded, 50 % black/white; shown while focused by h-scroll mode or scrolled, no fade (2026-12-09, ADR-054)
hscroll_keys:    an own hint label per wide table/code (top-left); h/l 40 px at once, 0/$ smooth 120 ms; Esc keeps
                 the offset (2026-12-09, ADR-054)
search_look:     Chrome's find colours in both themes: every match yellow #ffff00, the current one orange #ff9632,
                 matched text black (2026-12-07, ADR-052)
search_case:     smart-case with Unicode simple case folding (Vim's utf_fold), not accent-insensitive (2026-12-07, ADR-052)
hint_labels:     Vimium's alphabet hints: shortest prefix-free labels, mixed length, sorted then reversed (2026-12-09, ADR-053)
hint_look:       Vimium's markers in both themes: yellow gradient, #c38a22 border, bold 11 px dark upper-case text (2026-12-09, ADR-053)
caret_look:      Vim's, not Chrome's caret bar: a block cursor over one cluster, Neovim's `Cursor guifg=bg guibg=fg` (text
                 colour cell, canvas-coloured glyph), no blink; visual selection in Neovim's default `Visual`: #9b9ea4
                 (light) / #4f5258 (dark), text colour unchanged (2026-12-09, ADR-055)
yank_text:       `y` copies what Chrome's selection.toString() gives for GitHub's HTML: a <p> leaves a blank line,
                 headings, list items and code one newline, cells a tab, rows a newline; list markers left out (2026-12-09)
yank_source:     `Y` copies the whole source lines of every leaf block the selection touches (2026-12-09): one span
                 from the first to the last (a range into the footnotes may take source lines drawn elsewhere) (ADR-056)
primary:         a visual selection is the primary selection as it changes (X11's way), rebuilt at most once a frame;
                 `y`/`Y` set clipboard and primary (2026-12-09, ADR-056)
yank_linewise:   `V` + `y` adds no trailing newline (as charwise and Chrome; safe to paste into a shell) (2026-12-09)
status_line:     one always-on row at the bottom (Vim's laststatus + ruler, not an auto-hiding HUD nor Neovim's two rows):
                 messages left, path + flags + Top/Bot/All/NN% right; GitHub's canvas-subtle row under a border-default
                 rule, 12 px body font (2026-12-09, ADR-057)
buffer_return:   going back to a document (`:b`, `:bn`, `:bp`, an OPEN) lands where the view left it, Vim's last
                 position per buffer (2026-12-09, ADR-058)
buffers_full:    a 65th document unloads the least recently shown hidden one, with a message; nothing shown is ever
                 unloaded (2026-12-09, ADR-058)
ls_look:         Vim's message rows over the page, one per buffer with Vim's flags and columns, "Press any key to
                 continue"; any key dismisses them (2026-12-09, ADR-058)
zoom_scope:      one zoom per window, whatever document it shows (2026-12-09, ADR-058)
tab_bar_look:    GitHub's UnderlineNav (the repo tabs) as a row at the window's top, only with 2+ tabs: labels packed
                 left at their natural width, the active one fg.default semibold over a 2 px underline in Primer's
                 underlineNav-borderColor-active (#fd8c73 light, #f78166 dark), the others fg.muted; a border.default
                 rule under the row; 24 px, 12 px body font, unzoomed, as the status line (2026-12-09)
tab_label:       "{n} {file name}" (n is what {n}gt takes), plus " [deleted]" for a deleted file; a long name is
                 clipped at its end (2026-12-09)
open_routing:    an OPEN goes where Vim's `:drop` would: to the tab (of any window) already showing the file, its
                 window raised when the OPEN asks for focus; else the active tab of the last focused window shows it
                 (as `vim --remote`). nvim's auto-follow takes the same path (2026-12-09)
last_window:     closing the last window (its close button, `q` on its last tab) hides it in a `--daemon` (documents
                 stay loaded, the socket serves, the next OPEN shows it); an instance started by `mdr file.md` quits.
                 `:qa` always ends the process, daemon included (Vim's meaning; nvim respawns it) (2026-12-09)
theme_scope:     one theme mode for the process: `:set bg=` and `Space t` in any window switch every window (2026-12-09)
search_scope:    one search for the process, as Vim's last-search register and `hlsearch`: `/foo` in one window, `n`
                 in another finds foo there; each window finds the matches in its own layout (2026-12-09)
jumplist:        Vim's default model, per view (tab): a jump after C-o appends at the end and keeps the entries ahead
                 (not Neovim's jumpoptions=stack / a browser's history); an equal earlier entry is dropped; 100 entries
                 (2026-12-09, ADR-063)
root_links:      a link path starting with `/` starts at the linking document's git repository root (GitHub's meaning),
                 or at `/` outside a repository (2026-12-09, ADR-063)
local_files:     links to local non-Markdown files go to xdg-open, except runnable ones (an exec bit, `.desktop`), which
                 are refused with a message: a document can't launch a program (2026-12-09, task 6b)
marks_look:      marks are per view (DESIGN §9's object model), anchored like jumps; `m{a-z}` sets at the viewport's
                 top, `'{a-z}` jumps within the same document (E20 otherwise). `:marks` lists them in the `:ls` message
                 rows, one row per mark, nothing on the page (2026-12-09, ADR-065)
outline_look:    Vim's message rows over the page (`:ls`'s look), the selected row in Neovim's `Visual` grey, level
                 indentation, the status line showing `-- OUTLINE -- {filter}` (2026-12-09, ADR-065)
outline_keys:    fuzzy case-insensitive subsequence filter from typing; `C-n`/`C-j` down, `C-p`/`C-k` up (clamped);
                 Enter jumps, Esc closes; a layout change closes it (2026-12-09, ADR-065)
win_no_path:     `:win` without a path shows the same document where the view stands (as `:tabnew`, Vim's
                 `:split`), laid out in the new window's own lane (2026-12-09)
image_placeholder: a GitHub-like bordered box while an image decodes, and with `:set remoteimages=off`: 1 px
                 border-default, canvas-subtle fill, 6 px radius, the alt text in fg.default and the host/path in
                 fg.muted, centred in the reserved box (2026-12-09, M5 task 1)
image_broken:    the same box for a missing or undecodable image, with a danger-coloured border and a short reason
                 ("missing", "undecodable"); the status line carries the reason when the image's hint is used
                 (2026-12-09, M5 task 1)
image_placeholder_padding: 6 px around the label inside the bordered box (2026-12-09, M5 1b/1c; confirmed)
image_hint:      a standalone image's f/yf target its source; inside a link, the link (2026-12-09, M5 1b/1c; confirmed)
remote_image_schemes: `http:` images are fetched like `https:` under the one `:set remoteimages=on|off` switch;
                 there is no `insecureimages` option. The user chose this (one switch, GitHub's proxy fetches
                 both) over gating plain http. (2026-12-10, M5 task 3; ADR-068; confirmed)
```

---

## 18. Known differences from GitHub (filled in during M2+)

Bridge/IR gaps at M2 task 2 (each is a later task or milestone, listed so they are not mistaken for bugs):
- Raw HTML (M5 task 4, ADR-069): the GitHub allowlist is supported with `align`, `open`, `src/srcset/media`,
  `width/height` and table `thead`/cell `align`; other attributes are ignored (GitHub's sanitizer drops most too).
  `width`/`height` take CSS px (`500`, `500px`) or a whole percent (`50%`, capped at 100); a percent is of the
  containing block's content width and keeps the intrinsic ratio (ADR-072). An empty `<table>` has no columns and
  lays out as an empty box.
  `colspan` is parsed but not laid out, unknown tags keep their text, and a `data:` URL in `srcset` is the one
  place its comma is not a candidate separator. `align="justify"` starts like left (no justified lines yet).
  The `<summary>` marker is three bars, not Chrome's font/path glyph: same 8×8 px shape and position, slightly
  harder edges at fractional scales. The `kbd` reference box
  is 2 px narrower because the pinned reference page's `--borderColor-neutral-muted` does not resolve in
  headless Chromium; mdr draws GitHub.com's 1 px border. A heading's slug still includes its inline HTML's text,
  as before (GitHub's slug of a heading with tags not measured yet).
- Images are one run carrying the alt text (its `link` is the enclosing link, ADR-032); the source and title are in
  `Doc.images`. HTML `width`/`height` attributes (px or percent, ADR-072) win over the intrinsic size; a missing
  dimension comes from the intrinsic ratio, and `max-width: 100%` still caps the box. Since M5 task 1b (ADR-066) an image with a reserved box is an atomic placeholder (U+FFFC) and its
  alt/source/reason are a marker label: the alt text is drawn but is not in `y` or search. An image with no known
  size is measured from the same label, so its alt text is not in the flow either.
- Since M5 task 1c (ADR-067) local, `file:` and base64 `data:` images draw, and since task 3 (ADR-068) remote
  `http(s)` images do too (fetched and cached on disk; no ETag/Last-Modified revalidation yet, so a changed
  remote image stays stale until the 512 MiB LRU prunes its file). SVG rendering is integrated (ADR-071);
  WebP/AVIF and EXIF orientation still don't. A local image save or delete is
  noticed by the image watcher (M5 task 5, ADR-070): its bitmap and GPU texture are dropped and it
  re-decodes, or shows the missing placeholder. `#gh-dark-mode-only` / `#gh-light-mode-only` hide the
  other scheme's image entirely (no box, label or decode). A reserved image's alt text still isn't part
  of selection or `y`.
- Remote fetch (ADR-068): `http:` is fetched like `https:` (the user's one-switch choice, §17
  `remote_image_schemes`); proxy environment variables are not read (std's `Client.initDefaultProxies` is not
  used); a non-200, a timeout or a network error is the "missing" placeholder and a body over 32 MiB is
  "undecodable"; the server's `Content-Type` is not checked (stb's header check decides), and redirects are
  followed up to five.
- SVG (ADR-013, integrated in ADR-071): filters are unsupported (`feGaussianBlur`), so the pre-pass
  drops elements with a `filter` attribute other than `none`: a shields.io badge loses its soft shadow
  rather than drawing a sharp ghost. Nested `data:image/svg+xml` `<image>` icons are not decoded (the
  `stars` badge's icon is blank); raster data URLs work. An `<image>` with a non-`data:` href is dropped
  (an embedded SVG must not read local files). Colour emoji in SVG text need a monochrome face. Text is
  dropped until a face is registered (lunasvg's empty font cache would abort) — the app registers
  `MDR_SVG_FONT` or the body face at startup. An SVG past ADR-013's pre-scan caps is refused with a
  reason. An SVG is rasterised once at its intrinsic size and then scaled like a bitmap, so at 1.25×
  and 2× it is softer than Chromium's device-scale vector render (the image cache is per source, not
  per scale).
- Syntax highlighting (M6, ADR-074 and ADR-076): colours and line backgrounds come from the pinned
  `.pl-*` rules and GitHub's real prettylights spans (`gh api markdown` does return them, contrary
  to ADR-074's original claim). `zig build gh-compare` includes `m6-code`: dark@1.25× differs in
  1.31 % of pixels (0.016 % strong) and light@1× in 1.50 % (0.058 % strong), with identical content
  bottoms. Remaining class differences: GitHub paints locals, parameters and fields as
  `pl-smi`/`pl-s1` (default foreground), so `variable`/`field` are plain except Zig, whose `pl-v`
  variables and keyword builtin types are special-cased; TOML keys are plain (`pl-smi`) while
  JSON/YAML keys are `pl-ent` (`entity_tag`); JS/TS/Go/Python properties are `pl-c1`; in `diff`, `index` is
  forced plain and `diff --git` is `pl-c1`. A code block's text is split into spans at token
  boundaries, so a fallback face or ligature across a boundary can differ by a glyph run from
  Chromium's single run (the §18 "runs stop at our span edges" rule, now inside code too).
  `pl-corl`'s underline is not drawn (no shipped fixture emits it).

Passes (M2 task 3):
- GitHub's custom image emoji (`:octocat:`, `:shipit:`, …) stay literal text (not in gemoji's JSON).
- Emoji newer than Unicode 14 (gemoji v4.1.0): same as GitHub today (`:face_with_bags_under_eyes:` stays text).
- The emoji boundary check sees one cmark text node, so `*a*:smile:` converts (GitHub not verified).
- Slugs use the simple lowercase mapping: `İ` (U+0130) → `i`, where Ruby's full mapping gives `i̇`.
- A task item whose first child is not a paragraph (e.g. a code block) shows no checkbox.
- Tables carry columns + alignments; a cell's header-ness and spans wait for the table layout task.

Layout (M2 task 5a, against `tools/chrome-boxes.sh` and screenshots of the reference page):
- Boxes and line positions match Chromium to 1/64 px at 1×, 1.25× and 2× (ADR-026). Line widths differ by up to
  5/64 px at 1.25× and 2× on lines with many kerned pairs or font switches (the kerning items below).
- Glyph anti-aliasing differs at the edges: 0.28 % of the pixels of `m2-blocks.md` at 1×, all on glyphs (ADR-021).
- Stand-in until 5e: tables as stacked cells. HTML blocks show their source as a paragraph and images their alt text
  (M5); `kbd` and `sub` come with them (M5).

Inline boxes (M2 task 5b, ADR-027, against `m2-inline.md`):
- Pixel diff against Chromium 1.8 % at 1×, 1.8 % at 1.25×, 2.2 % at 2× (rows above the footnotes), all on glyph
  edges: a 1.11 % baseline for the same measure on `m2-blocks.md`; denser text and monospace account for the rest.
- `~~a `code` b~~`: fixed by ADR-036 (the code's own line-through, and the `del`'s line on the code's baseline).
  Paint order isn't Blink's (it paints underlines before the text and line-throughs after it; we paint every line
  before the text): only visible where a line crosses glyphs of another colour (a dark `del` line over link text).
- `g-emoji` is any VS16 sequence with a non-ASCII (or keycap) base; GitHub wraps gemoji's sequences, so a VS16 after
  a character that isn't an emoji differs. Its `min-width: 1ch` is ignored (every emoji is wider).
- Line breaking decides with exact widths; Chrome's items round up to 1/64 px first, so a line within n/64 px of
  the width (n spans on it) may break differently.
- The reference page needs fontconfig's emoji alias (flake.nix): without it Chromium sizes `g-emoji` with Liberation
  Mono (an emoji line 24.5 px at 1×, not 24).
- A line feed between two CJK characters becomes a space (CSS Text 3 removes some; Chrome not compared yet).

Lists (M2 task 5c, ADR-028, against `m2-lists.md`):
- Pixel diff against Chromium 1.08 % at 1×, 0.69–0.76 % at 1.25×, 1.23 % at 2× (both themes), on glyph edges; three
  line widths are 1/64 px off (kerning).
- Bullet anti-aliasing: a disc's corner pixels get ≤ 9 % less coverage than Skia gives them (mean 1–2 %); a circle's
  ring is a little softer on the diagonals (Skia's hairline; mean 8 %). Positions and sizes are exact.
- Checkbox colours are Chrome's native-theme layers composited over the page background, stored opaque: exact on
  GitHub's page, off on another background (GFM puts task lists nowhere else). The frame's corner pixels differ by a
  few levels (one rounded quad instead of Skia's fill + inset stroke).
- A list in a footnote is `ol ul` on GitHub (circle bullets, depth 1 since 5d's footnotes list); its inline-block
  display is task 5e's (see the 5d notes).
- `ol[type]`, `ul.no-list` and lists from inline HTML wait for M5.

Code blocks, alerts, footnotes (M2 task 5d, ADR-029, against `m2-code.md`, `m2-alerts.md`, `m2-footnotes.md`):
- Pixel diff against Chromium at 1×: 1.50 % (code), 1.63 % (alerts), 1.94 % (footnotes), on glyph edges. Octicon
  coverage differs by up to ≈ 7 % on anti-aliased edges (FreeType's exact area against Skia's, as for the check mark).
- No scrollbar on a code block that overflows (user's choice, §17): GitHub on macOS has overlay scrollbars; Chrome on
  Linux would add a 15 px bar under the block. From M4 task 3b an overlay thumb shows while it is scrolled or focused
  (ADR-054). A code block's rounded corners don't clip its text (scissors are
  rectangles; 16 px of padding keeps text away from a 6 px radius).
- A tab in inline code advances a space, where Chrome (`white-space: break-spaces`) uses tab stops from its line's start.
- A bullet list in a footnote (`.footnotes ol ul`): done in 5e (ADR-030).
- GitHub highlights fenced code in languages it knows inside `div.highlight` (no `code`, no final line feed): same
  geometry; colours are M6's.
- Fallback faces (settled by ADR-033): the rounded advances were every system fallback face's, not CFF's. `→`, `∑`
  come from Liberation Mono in the reference only because the pinned fonts.conf defines no generic families
  (`fc-match sans-serif` is Liberation Mono, which has arrows); our chain takes Noto Sans Math. Accepted: an artefact of
  the reference environment's fontconfig, not GitHub behaviour.

Tables and footnote lists (M2 task 5e, ADR-030, against `m2-tables.md`, `m2-footnotes.md`):
- 1× advances (fixed in M2 task 5f, ADR-031): Chrome at 1× advances each glyph by FreeType's light-hinted advance, where
  ADR-022 rounded the linear one (regular `O`, `Q` 13 px, not 12; SemiBold `t` 7, not 6; 1–3 of the 94 ASCII glyphs at
  other sizes and weights). `m2-tables` now matches at 1× too.
- A nested bullet list in a tight item of a footnote's list is an inline-block after the item's text on GitHub (on that
  text's line, its baseline on the nested list's last line); ours stacks it below the text.
- `font-variant: tabular-nums` isn't applied: Noto Sans's default figures matched Chromium's on the fixture.
- Page pixel diff at 1×: 1.30 % (tables; 1.58 % before ADR-031's hinted advances), 1.31 % (footnotes), on glyph edges.

Side-by-side review (M2, 2026-12-06, `zig build gh-compare`: 8 fixtures × light/dark × 1×/1.25×/2×, Chromium 158):
- Every page ends at the same height as GitHub's (±1 CSS px, the last row's anti-aliasing); line breaks and boxes
  match (`layout_test.zig`). `strong%` (pixels off by > 128) is 0.002–0.03 % at 1×, 0.01–0.03 % at 1.25× and
  0.08–0.15 % at 2× on every fixture but the two below and m2-inline (0.10–0.23 %: `del code`'s second line, fixed by
  ADR-036, and the inline-code item fixed by ADR-034). Light and dark give the same numbers to ±0.03 %.
- Glyph edges (the `diff%` column, a channel off by > 2: 1.3–4.1 % of the page): no line is shifted at 1× and 1.25×
  (column ink profiles cross-correlated in windows along each line: 0.0 px). Our glyphs carry 1–8 % more ink at 1×
  (Liberation Mono's stems the most) and ≤ 5 % at 2×. At 2× Chrome's horizontal edges sit about half a device pixel
  lower and softer (an x-height top spread over 3 rows where ours spans 2), on most lines; both sides use slight
  hinting with subpixel positioning (Chromium's `kSlightHintingWithSubpixelPositioning`, on by default), so this is
  rasteriser detail, not a hinting mode.
- Fixed (ADR-033): **fallback advances.** Hangul lines were 2.2–4.8 px wider than Chrome's above 1× and `日本語のテキスト`
  1 px (a kana kern we never shaped). `m1-mixed-scripts` now matches Chromium's boxes at 3 scales; at 1.25× and 2× no
  glyph is shifted after the Hangul, and its `strong%` (0.10 / 0.33) is the 2× edge softness above.
- Fixed (ADR-035): **a run's fallback face is reused.** Blink segments text into script runs (Common characters
  join the run in progress) and reuses the fallback face a run found for every later hole that face covers: in
  code, `한국어 ✓` draws `✓` with Noto Sans CJK (14 px at 1.25×, 1 px narrower than Noto Sans Math's 16). The
  earlier note that `✓ 다` draws Math was wrong: the hint is `다` (DevTools' platform fonts, ADR-035).
- Accepted: **runs stop at our span edges.** Blink shapes consecutive inline items with the same font together, so
  in `[다](#x) ✓` (a link: another span for us, the same font for Blink) Chrome reuses CJK for `✓` and we start a
  new run (Math). Bold, italic and code change the font, so `<b>다</b> ✓` matches (Math in both). User's choice:
  a corner case not worth threading run state through layout's span loop.
- Fixed (ADR-034): **inline code baseline.** At 1.25× Chrome drew an inline `code`'s text 1 device px higher than
  ours when the line's baseline fell at .75 px (3 boxes: 2 in m2-inline, 1 table cell). Blink rounds the top of the
  padded code box, not the baseline, and moves the text with it. m2-inline's `strong%` is now 0.05 / 0.08 / 0.20
  at 1× / 1.25× / 2×; `del code`'s lines (ADR-036) then took it to 0.040 / 0.058 / 0.178; what's left is the 2× edge softness.

Text layout (M1, measured against Chromium 158 with the pinned fonts):
- A soft hyphen (U+00AD) breaks without showing a hyphen (Chrome shows one).
- A cut inside a shaped word keeps the advances the word was shaped with, so a kern across a taken break (after
  `-`, `?`, …) would be counted at the line end. None of the 1 098 opportunities inside words of the 57 KB README
  has one.
- Only U+0020 and tabs hang at a line end; other space separators (U+3000, U+2002…) count toward the width
  (not compared with Chrome yet).
- `€` followed by `+`: the one non-ASCII pair (of 3 708 measured) where libunibreak and Chrome's ICU disagree.
- A line grows for inline boxes (code, emoji, ADR-027) but not for fallback glyphs taller than the strut: Chrome does
  the same with a fixed line-height (images in M5).
- Kerning (M1 task 5): Chrome applies no L–T kerning in Noto Sans where HarfBuzz here applies ≈ 0.18 px per pair
  ("LTLTLTLTLT": 1 px narrower at 1×, 1.6 px at 2×); other kerned pairs at 2× come out up to 0.07 device px per
  pair narrower (AVAV: 0.32 px over 9 pairs). Every non-kerned word measured matches to 1/32 px.
- Tabs (M1 review): a tab takes one space's advance wherever it reaches layout. Chrome collapses it to a space in
  normal text (the same), but `pre` blocks advance to tab stops (`tab-size`): M2's code blocks.
- Glyph tops (M1 task 5): on the fixture at 1×, the ink of each paragraph's second line starts 1 px lower than
  Chrome's (same baselines, same extents). Ink per line: +3–4 % on light, −3–4 % on dark (ADR-021).

Search (M4 task 2b, ADR-052; GitHub's find is the browser's, so Chrome's Ctrl+F is the reference):
- Not accent-insensitive: Chrome's find matches "cafe" in "café"; ours (the user's choice, Vim's rule) doesn't.
- A highlight covers its line's text area (`Line.area_top..area_bottom`, the union of the line's runs): Chrome paints
  each text fragment's own font box, so a match inside smaller inline `code` is drawn as tall as the line's text.
- A match starting inside a ligature starts at the next glyph (Chrome splits the ligature's advance).
- After a live edit, the current match keeps its ordinal (clamped): an edit above it that adds or removes matches
  moves the orange highlight to a neighbour.
- Matches never cross blocks, as in Chrome; markers ("1. ") aren't searched, as Chrome doesn't find `::marker` text.
