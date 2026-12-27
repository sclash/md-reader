# Markdown Features

`mdr` parses Markdown with vendored cmark-gfm (GitHub's parser) and converts it into a flat IR. It aims to match GitHub / Gist rendering, with intentional differences documented in [Known Differences](Known-Differences).

## CommonMark + GFM

Supported:

- Headings, paragraphs, blockquotes, thematic breaks, hard/soft breaks, emphasis, strong, links, images, inline code, code blocks
- GFM tables with column alignment
- Task lists (`- [ ]`, `- [x]`) rendered with Chrome-like checkboxes (read-only)
- Strikethrough (`~~text~~`)
- GFM autolinks (URLs, `www.`, e-mail); GitHub repo-context references (`#123`, `@user`, commit SHAs) are not created
- Footnotes: `[^label]` references, back-links (`↩`, `↩²`, …), definitions rendered in GitHub's `section.footnotes > ol` structure, including nested bullet lists inside tight footnote items
- GitHub alerts (`> [!NOTE]`, `> [!TIP]`, `> [!IMPORTANT]`, `> [!WARNING]`, `> [!CAUTION]`) with title icons
- Emoji shortcodes (`:smile:`, etc.) from the pinned gemoji table
- Heading anchors with GitHub-style slugs and `user-content-` prefix support
- GitHub's allowlisted inline/block HTML subset (see below)
- `<details>` / `<summary>` folding with `za`
- LaTeX math (see [Math](Math))
- Mermaid fences (see [Mermaid](Mermaid))
- Images (see [Images](Images))

## YAML frontmatter

A document starting with a valid YAML frontmatter block (`---` on the first line, or after a UTF-8 BOM, and a closing `---`) renders it as a compact two-column metadata card at the top instead of GitHub's `hr` + setext heading.

- **Detection:** YAML only; CRLF and LF line endings are accepted. The opener and closer must be at the start of the document; leading blank lines or indentation make it ordinary Markdown. The block must have at least one `key: value` line; malformed, unclosed, empty or over-limit blocks fall back to normal Markdown. Limits: `frontmatter_bytes_max` (64 KiB), `frontmatter_lines_max` (512), `frontmatter_entries_max` (128), `frontmatter_depth_max` (16), `frontmatter_nodes_max` (1024), `frontmatter_output_bytes_max` (256 KiB).
- **Parsed values:** top-level `key: value` entries are kept in document order. Nested flow and block mappings/sequences are pretty-printed as multi-line text in the value cell (2-space indentation; `[a, b]` flow scalar lists stay inline; block lists become `- item` lines; mapping items in sequences start `- key: value`); duplicate keys stay in order. Matching surrounding quotes on simple scalars (including keys) are stripped with no escape decoding. Plain continuation lines join with spaces, and comments/blank lines are dropped. YAML is never executed: anchors, aliases, tags and type coercion are not interpreted.
- **Card look:** `bg_muted` fill, 1 px `border_default` border, 6 px radius, 16×12 px padding, 16 px column gap, 8 px row gap. The key column is measured from the widest key and capped at 40% of the inner width; values wrap and keep their pretty-printed indentation. Keys are semibold `fg_muted`, values regular `fg_default`, rows top-aligned. No extra "Front matter" heading.
- **Search, selection and copy:** the card is normal visible content. `y` copies `key<TAB>value` rows (one per line; a multi-line value keeps its own line breaks); `Y` copies the original frontmatter source lines including both `---` delimiters. The outline ignores the card, and `title:` affects only the card (not tab/window titles).
- **Cursor sync:** a line inside the frontmatter maps to the card block; edits after it splice incrementally, while edits touching it force a full parse.

## Code blocks and syntax highlighting

Fenced and indented code blocks render in GitHub's monospace style with clipping and horizontal scrolling. `:set wrap` soft-wraps code blocks at the content width.

Syntax highlighting uses tree-sitter at runtime. The Nix package/dev shell ships 13 grammars:

`zig`, `c`, `rust`, `python`, `javascript`, `typescript`, `bash`, `json`, `yaml`, `toml`, `lua`, `go`, `diff`

Fence aliases resolve to canonical languages (`js`/`jsx`/`mjs`/`cjs` → `javascript`, `ts`/`tsx` → `typescript`, `py`/`python3` → `python`, `sh`/`shell`/`zsh`/`console`/`shell-session` → `bash`, `yml` → `yaml`, `patch`/`udiff` → `diff`, `c++`/`cxx`/`cc`/`hpp`/`hh`/`hxx` → `cpp`, etc.).

- Colors and backgrounds come from GitHub's pinned prettylights palette (`pl-*` classes), including diff line backgrounds.
- Highlighting runs on parse workers; each worker owns a tree-sitter highlighter, with a shared bounded span cache keyed by `(language, content hash)`.
- Queries support `#eq?`, `#any-of?`, and a bounded `#match?`/`#lua-match?` subset; unsupported predicates fail closed.
- A missing grammar or highlighting failure never fails the document: the block falls back to plain monospace. If you run `zig-out/bin/mdr` outside the Nix dev shell/package without a grammar root, no highlighting is shown; see [Installation](Installation) and [Troubleshooting](Troubleshooting).
- Limits: `highlight_captures_max`, `highlight_patterns_max`, `highlight_captures_per_block_max`, `highlight_block_bytes_max`, `grammars_max` (64).

## HTML subset

A tolerant HTML tokenizer handles GitHub's allowlist:

`a b blockquote br code dd del details div dl dt em h1–h6 hr i img ins kbd li ol p picture pre q rp rt ruby s samp source strike strong sub summary sup table tbody td tfoot th thead tr tt ul var`

Allowed attributes:

`align alt height href name open src srcset media title width colspan rowspan`

Behavior:

- Unknown tags are dropped while their text is kept.
- `<details>` is collapsed unless it has `open`; `za` toggles it.
- `<p align="center">` / `<div align="center">` produce centered blocks.
- HTML tables share the IR table/row/cell model.
- `<picture>` picks the first `<source>` whose `media` matches the current scheme (`prefers-color-scheme: dark|light`; no media matches either; other media queries are skipped); `srcset` uses only its first candidate.
- `width`/`height` accept CSS px (`500`, `500px`) or whole percent (`50%`, capped at 100%).
- Inline `<kbd>`, `<sup>`, `<sub>`, `<del>`, `<ins>`, `<q>`, `<samp>`, `<tt>`, `<var>`, `<ruby>` etc. are styled according to GitHub's CSS subset.

## Footnotes

- Footnotes are rendered at the end in GitHub's layout.
- Back-links follow the footnote's last paragraph, or occupy a line of their own when the last child is not a paragraph.
- `[^1]` references show generated brackets/numbers; `y` omits generated footnote brackets as Chrome does.
- A nested bullet list in a tight footnote item is laid out inline after the item's text, aligned on the nested list's last-line baseline, matching Chromium's geometry (ADR-092).

## Alerts

GitHub's five alert types render with their icon, title color, and left rule:

- `[!NOTE]`
- `[!TIP]`
- `[!IMPORTANT]`
- `[!WARNING]`
- `[!CAUTION]`

Alert titles are drawn in Noto Sans Medium 500, matching Chromium's measured layout.

## Themes

GitHub's pinned `github-markdown-css` tokens are transcribed for light and dark schemes, with GitHub.com overrides (underlined links, 1 px `hr`, 1.25em `g-emoji`, danger-muted background). Theme follows the system by default; see [Usage](Usage) and [Configuration](Configuration).
