# Known Differences from GitHub

`mdr` aims to match GitHub / Gist rendering, but some deliberate or accepted differences remain. This page summarizes the complete list in [`docs/DESIGN.md` §18](../DESIGN.md#18-known-differences-from-github-complete-for-v010-filled-in-during-m2m9).

## General and interaction

- `mdr` is a viewer: no editing, write-back, hover, tooltips, link preview, context menu, or persistent copy button. GitHub's DOM state (such as `<details>`) is replaced by per-document state that survives reloads.
- `y` copies rendered text like Chrome's `selection.toString()`, except a reserved image's alt text is copied in place of its placeholder (intentional). Math contributes nothing (`y` drops its U+FFFC placeholder; TeX is not copied).
- `Y` copies one contiguous Markdown source slice of touched leaf blocks; a range reaching footnote definitions may include lines drawn elsewhere.
- `V` + `y` adds no trailing newline (like Chrome).
- Hints, tabs, windows, status line, marks, outline, jumplist, config file, keymaps, and pan/zoom are viewer features with no GitHub page counterpart.
- A Mermaid diagram wider than the column keeps 1× text in a clipped viewport and pans/zooms; GitHub's `useMaxWidth` shrinks it instead.
- Search is over rendered text; image alt text is not searchable, markers (list numbers) are not searched, and math TeX is not searched.

## Markdown and HTML

- Leading YAML frontmatter renders as a metadata card (ADR-098, [`Markdown Features`](Markdown-Features#yaml-frontmatter)): GitHub's API renders the same `---…---` block as an `hr` plus a setext heading. Detection is YAML only; malformed, unclosed, empty or over-limit blocks fall back to GitHub's rendering.
- GitHub repository-context autolinks (`@user`, `#123`, commit SHAs) are not created.
- Emoji newer than Unicode 14 (gemoji v4.1.0) stay literal text.
- GitHub's custom image emoji (`:octocat:`, `:shipit:`, …) stay literal text.
- Slugs use a simple lowercase mapping (`İ` → `i`).
- Raw HTML subset is GitHub's allowlist; unknown tags are dropped and their text kept. `<q>` gets no browser quote marks; `<samp>`, `<tt>`, `<var>` get no monospace/italic styling; `<ruby>`/`<rt>`/`<rp>` are plain text; `<dl>`/`<dt>`/`<dd>` get simplified margins. `align="justify"` starts like left.
- `<details open="false">` is treated as closed (HTML treats any `open` value as open).
- `<picture>` picks the first matching scheme source; `srcset` uses only its first candidate; `sizes` is ignored. At most 8 `<source>`s per image are kept.
- The `<summary>` marker is drawn as three bars rather than Chrome's glyph.
- `kbd` border is 2 px narrower than the pinned reference page because of a reference CSS resolution quirk; mdr draws GitHub.com's 1 px border.
- A task item whose first child is not a paragraph shows no checkbox.

## Code, highlighting, and math

- Syntax highlighting needs a tree-sitter grammar on the grammar roots. Any other language or fence alias renders as plain monospace where GitHub would color it. The Nix package ships 13 languages; unsupported query predicates fail closed.
- Inline code is never highlighted (as on GitHub).
- Code-block text is split at token boundaries, so a fallback face or ligature across a boundary can differ by a glyph run from Chromium's single run.
- `pl-corl` underline is not drawn.
- Inline math in a paragraph with text stays inline (GitHub makes `$$…$$` a block); a display expression wider than the column overflows instead of scrolling.
- Math is scaled to match the text face's x-height (≈1.24×, like MathJax `matchFontHeight`); remaining MathJax differences are metrics/positions and MathJax's own error rendering.
- Refused math shows its TeX source in `fg_danger` with a status-line message when the caret is in it.

## Images

- Remote `http:` is fetched like `https:` under the one `:set remoteimages` switch; proxy environment variables are not read.
- A non-200, timeout, or network error becomes the missing placeholder unless cached bytes exist for network/timeout fallback; body > 32 MiB is `undecodable`; `Content-Type` is not checked; redirects follow up to five.
- SVG filters (`feGaussianBlur`) are unsupported and dropped; nested `data:image/svg+xml` `<image>` icons stay blank; colour emoji in SVG text need a monochrome face.
- SVG is rasterized once at intrinsic size and scaled, so high-DPI views of a small SVG can be softer than Chromium's vector render.
- Images are not re-rasterized per scale; a high-DPI view of a small raster can be softer than a browser choosing a 2× source.
- WebP/AVIF are placeholders (`undecodable`); animated GIFs show only the first frame; EXIF orientation is ignored.
- Placeholder and broken-image boxes are mdr's own §17 design, not GitHub's blank/broken-image icon.
- `#gh-dark-mode-only` / `#gh-light-mode-only` hide the other scheme's image entirely.
- A local image save/delete is watched only for the first 32 local images of the shown plan.

## Mermaid

- Seven types are drawn: `flowchart`/`graph`, `sequenceDiagram`, `pie`, `classDiagram`, `stateDiagram-v2`, `erDiagram`, `gantt`. Anything else, a parse error, an unsupported statement, or a limit falls back to the fence source with a status-line note.
- Diagram labels use mdr's body face (Noto Sans), not Mermaid's Trebuchet MS/browser fallback, so widths/wraps can differ.
- Cylinder, double-circle, and asymmetric flowchart shapes and dashed strokes on non-rectangular shapes are approximations.
- Per-subgraph `direction` is ignored; cluster-endpoint edges anchor to the first descendant; disconnected components can rank one step differently from Mermaid.
- Sequence uses our shaper's 1.2 line height; pie uses fixed 450 px chart and folds out slices under 1%.
- Gantt omits `todayMarker`; some date/axis options fall back to source; subgraph direction is ignored.
- Class/state/ER: namespaces, generics, composites, forks/choices, `cssClass` and similar unsupported statements fall back to source; state notes are compact; dagre can order disconnected components differently.

## Viewport-first and caps

- Documents ≥ 1 MiB lay out viewport-first: off-screen blocks have estimated heights until refined; search finds matches only in refined blocks until background refinement reaches them.
- Hitting any capacity in `src/limits.zig` yields an explicit error, fallback, or logged warning rather than unbounded growth. Large documents stop laying out past `layout_height_px_max` with a warning.
