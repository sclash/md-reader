# Usage

## Opening documents

```sh
mdr README.md
mdr --daemon                 # hidden single instance; waits for a file
mdr --write-config [--force] # write/replace the default config.toml and exit
```

`mdr` is single-instance by default: if an instance is already running, `mdr file.md` hands the file to it (usually showing it in the last focused window) and exits. If the running instance has a stale identity (a rebuilt binary, a different `MDR_CONFIG`, or changed config bytes), the new process replaces it first (its old windows close). `--render-png` and `--first-frame-and-exit` always run standalone.

Documents are read-only. Changes on disk are picked up automatically through inotify; the Neovim plugin can additionally stream unsaved buffer edits.

## Configuration

`mdr` reads `~/.config/mdr/config.toml` (or `$XDG_CONFIG_HOME/mdr/config.toml` when set to an absolute path) at windowed startup and watches it for live reload while running. The TOML file can set theme mode, initial zoom, remote images, code-block wrap, page width/padding, custom font family stacks, normal-mode keymaps, and named light/dark themes. A missing file is auto-generated with the active defaults; `mdr --write-config [--force]` writes or replaces it explicitly. Invalid live edits keep the last good config; headless `--render-png` and `--first-frame-and-exit` runs skip the config. See [Configuration](Configuration) for the full schema, live-reload policy and theme token lists.

## The interface

- **Page**: the document rendered with GitHub's light or dark styling, centered in the window.
- **Tab bar**: appears when a window has two or more tabs. Labels are `{n} {file name}`, with `[deleted]` for a missing file.
- **Status line**: always visible at the bottom. Left side shows the command/search line, mode messages, errors, and notes; right side shows the document path (`~` for home), flags, and Vim's ruler position (`Top`, `Bot`, `All`, or `NN%`).
- **Outline**: `gO` opens a fuzzy-filtered heading list over the page.
- **Buffer list**: `:ls` opens a fuzzy-filtered buffer list over the page, navigated like the outline.
- **Hints**: `f`/`F`/`yf` label visible interactive targets.
- **Mouse**: optional; every action has a keyboard path.

## Documents, tabs, and windows

- `:e {path}` opens a path relative to the current document's directory; without a path it reloads.
- `:tabnew {path}` opens a new tab; `gt`/`gT`/`{n}gt` switch tabs.
- `:win {path}` opens a new OS window; `:win` without a path shows the current document there.
- `:b {n|name}`, `:bn`, `:bp`, `:bd [n|name]`, `:ls` manage Vim-style buffers. `:bd` deletes the current buffer (or the numbered/named one); tabs showing it close while at least one tab remains, and a sole tab switches to another buffer or the empty page. `:ls` opens a navigable buffer list with the same keys as `gO` (`j`/`k`, `C-n`/`C-j`/`C-p`/`C-k` step; typing or `/` fuzzy-filters by buffer number and displayed name; `Backspace` edits; `Esc` steps out of typing then closes; `Enter` switches to the selected buffer); the status line shows `-- BUFFERS -- {filter}` and the list closes if the buffer table changes.
- `:q` closes the current view; `:qa` exits the process (including a daemon).
- Closing the last window of a `--daemon` hides it and keeps documents loaded; an instance started with `mdr file.md` exits.
- Up to 64 documents are tracked; opening a 65th unloads the least recently shown hidden buffer. Shown documents are never unloaded.

## Vim interaction

Everything is driven by the Vim state machine in `src/vim/`. See [Keybindings](Keybindings) for the complete tables. The main groups are:

- **Normal mode**: scrolling, search, hints, tabs, outline, marks/jumplist, details toggling, zoom, reload, close.
- **Caret and visual mode**: move over rendered text, select characters or rendered lines, yank rendered text (`y`) or Markdown source (`Y`).
- **Hint mode**: activate links, anchors, footnote references/back-links, code-block copy, image source, diagrams (pan/zoom), wide tables/code (h-scroll).
- **H-scroll mode**: horizontally scroll wide code blocks and tables.
- **Pan/zoom mode**: pan and zoom a Mermaid diagram viewport.
- **Command line**: `:` ex commands, `/` and `?` search.

## Searching

`/` and `?` start incremental smart-case search over rendered text. All matches are highlighted; `n`/`N` move between matches and wrap with Vim-style messages. Search is shared process-wide (the last search register), but each window finds matches in its own layout. Esc cancels the line and restores the previous search position.

Search matches are not reached in blocks that are only estimated in a viewport-first document until background refinement reaches them.

## Links and external handlers

Following links is always explicit (`f`/`F`/hint or yank):

- `#anchor` jumps within the document and pushes the jumplist.
- Relative `.md`/`.markdown` links open in the same view (`F` opens a new tab); `other.md#frag` lands on the heading after layout.
- A path starting with `/` starts at the nearest enclosing git repository root (`.git`), or at `/` outside a repository.
- `http:`, `https:`, and `mailto:` links and local non-Markdown files are passed to `xdg-open`, found on `PATH` at startup.
- Other schemes (`file:`, `javascript:`, `vscode:`, `data:`, …), network-path references (`//host/x`), directories, non-regular files, and runnable files (any exec bit or `.desktop`) are refused with a status message.

## Copying (`y` and `Y`)

- `y` in visual mode copies rendered text the way Chrome's `selection.toString()` does for GitHub HTML: paragraph breaks, tabs between table cells, generated footnote brackets and checkbox placeholders omitted. A reserved image's U+FFFC placeholder is replaced by its alt text (intentional viewer difference from Chromium, which omits alt). A math expression contributes nothing (its placeholder is dropped; TeX is not copied).
- `Y` copies the Markdown source lines of the leaf blocks touched by the selection.
- Both clipboard and primary selection are set; while visual mode is active, primary follows the selection at most once per frame.
- `V` + `y` adds no trailing newline.
- A yank over `clipboard_bytes_max` (32 MiB) fails with a message instead of truncating.

## Wide content and diagrams

- Code blocks and tables wider than the column keep their full width in a clipped container and scroll horizontally when focused (`h`/`l` 40 px, `0`/`$` smooth). A thin overlay thumb appears while scrolled or focused.
- `:set wrap` soft-wraps code blocks at the content width (also applies to Mermaid fallback source blocks).
- Mermaid diagrams wider than the column keep 1× text in a clipped viewport and pan/zoom with `f`/`F`: `hjkl` pan 40 CSS px, `+`/`=`/`-` step Chrome zoom levels, `0` resets, Esc keeps the transform. One diagram per view.

## Details and folds

`za` toggles the `<details>` at the caret, or the one containing the viewport's top. Open/closed state belongs to the document and is shared by every tab and window; up to 256 details remember a toggle across reloads. A closed `<details>` lays out only its summary.

## Themes and zoom

- Theme modes: `system` (default), `light`, `dark`.
- `:set bg=dark|light|system` or `<leader>t` (`Space t`) cycles system → dark → light → system.
- Theme choice is process-wide: changing it in one window updates every window.
- The config file's `theme` key can start in a built-in mode (`system`/`light`/`dark`) or select a named custom light/dark palette (`[themes.<name>]`); `--theme` overrides the startup mode and pins it across live reloads. Switching `bg` selects the configured theme's light or dark variant, and custom themes follow the desktop in `system` mode. A running instance picks up config changes live; changing `MDR_CONFIG` or the binary takes effect on the next launch through stale-instance replacement.
- `C-+`, `C--`, `C-0` or `:set zoom=1.25` apply Chrome zoom levels to page content/layout; one zoom per window, leaving tab bar and status line unzoomed. The config `zoom` key sets each new window's initial zoom.

## Live reload

- File saves are noticed by inotify; the changed document is re-parsed and re-laid out, reusing unchanged blocks through memo keys.
- Local image files are watched for the first 32 images of the shown plan.
- The config file's effective path (and, for a symlink, its resolved target outside `/nix/store`) is watched; saving reloads changed keys live while invalid edits keep the last good config.
- `MDR_TRACE=1` prints one `trace:` line per shown version with per-stage timings.
- See [Live Reload and Neovim](Live-Reload-and-Neovim).
