<p align="center">
  <img src="assets/mdr.svg" width="96" height="96" alt="mdr application icon">
</p>

# mdr

**A native GPU Markdown reader for Linux that renders GitHub-flavored Markdown without a browser engine.**

`mdr` is a read-only Markdown viewer written in Zig. It parses documents with vendored `cmark-gfm`, lays them out with its own text and block layout engine, and draws them with SDL3 + SDL_GPU (Vulkan). There is no embedded browser, JavaScript runtime, or webview.

## Contents

- [Highlights](#highlights)
- [Requirements](#requirements)
- [Build](#build)
  - [With the Nix flake](#with-the-nix-flake)
  - [From source](#from-source)
  - [Syntax-highlighting grammars](#syntax-highlighting-grammars)
- [Command-line interface](#command-line-interface)
- [In-app commands](#in-app-commands)
- [Default keybindings](#default-keybindings)
  - [Normal mode](#normal-mode)
  - [Caret mode](#caret-mode)
  - [Visual mode](#visual-mode)
  - [Hint mode](#hint-mode)
  - [H-scroll mode](#h-scroll-mode)
  - [Pan and zoom mode](#pan-and-zoom-mode)
  - [Outline overlay](#outline-overlay)
  - [Search and command line](#search-and-command-line)
- [Configuration](#configuration)
- [Environment variables](#environment-variables)
- [Live reload and Neovim](#live-reload-and-neovim)
- [Development](#development)
- [Documentation](#documentation)

## Highlights

- **GitHub-flavored Markdown** — GFM tables, task lists, strikethrough, autolinks, footnotes, GitHub alerts, emoji shortcodes, heading anchors, raw HTML subset, `<details>` folding, and tree-sitter syntax highlighting.
- **Rich content** — LaTeX math through an OpenType MATH layout engine, Mermaid diagrams (flowchart, sequence, pie, class, state, ER, gantt), and local, root-relative, remote, data-URL, and SVG images.
- **Live update** — inotify reloads saved files, local images and the TOML config (theme, zoom, layout, keymap, palettes, fonts); the bundled Neovim plugin streams unsaved buffer edits and cursor position.
- **Vim-style interaction** — scrolling, incremental smart-case search, hints, caret and visual selection, yanking rendered text or Markdown source, marks, jumplist, outline, tabs, buffers, and OS windows.
- **Themes and zoom** — GitHub light and dark styles, following the system by default and switchable at runtime; page zoom and Mermaid pan/zoom.
- **Single instance** — `mdr file.md` hands the file to a running instance; a rebuilt binary or changed config replaces a stale instance; `--daemon` keeps a hidden instance ready for fast opens.
- **Bounded and fast** — explicit limits for memory and input, no frame-loop allocations, and enforced performance and binary-size budgets.

## Requirements

- Linux with a Vulkan-capable GPU driver. Wayland with Hyprland is the primary tested environment.
- Runtime: `xdg-open` on `PATH` for opening external links and local files with desktop applications.
- Source build: Zig **0.17.1**, SDL3, HarfBuzz, FreeType, Fontconfig, libunibreak, Vulkan loader/headers, `glslang` (GLSL → SPIR-V at build time), and `pkg-config`.
- Optional: tree-sitter grammars for syntax highlighting, and Neovim for the live buffer plugin.

The Nix flake provides the toolchain, build and runtime libraries, and grammars; its development shell also pins the test fonts.

## Build

### With the Nix flake

```sh
# Build the packaged ReleaseSmall binary, wrapper, desktop entry and icon
nix build .#mdr
./result/bin/mdr README.md
```

`nix build .#mdr` produces:

- `result/bin/mdr` — wrapper around `result/libexec/mdr`; it sets `MDR_GRAMMAR_DIR` to the bundled 13-language grammar set and supplies the libraries SDL loads at runtime.
- `result/share/applications/mdr.desktop` — desktop entry for the Markdown file types.
- `result/share/icons/hicolor/scalable/apps/mdr.svg` — the application icon.

For development, enter the flake's development shell:

```sh
nix develop
zig build
./zig-out/bin/mdr README.md
```

Or build and run in one command:

```sh
nix develop --command zig build run -- README.md
```

The development shell includes Zig 0.17.1, the system libraries, `glslang`, pinned fonts for tests, the grammar set, and a software Vulkan driver for headless tests. `nix build` without `.#mdr` builds the same default package.

### Install from a release (system flake / home-manager)

Release `v0.5.0` can be consumed from a system flake without this checkout. Fetch the public release source tarball (pinned hash for `v0.5.0`):

```nix
let
  mdrSrc = pkgs.fetchFromGitHub {
    owner = "sclash";
    repo = "md-reader";
    rev = "v0.5.0";
    hash = "sha256-ginpHiuW/X1YNK3vSATtRnB+rzJwxeRR93hqGwGdLwk=";
  };
  mdr = pkgs.callPackage (import (mdrSrc + "/nix/package.nix")) { inherit pkgs; };
in mdr
```

```nix
# NixOS: system-wide install (no system-wide config)
imports = [ (import (mdrSrc + "/nix/nixos-module.nix")) ];
programs.mdr.enable = true;
```

```nix
# home-manager: install and write ~/.config/mdr/config.toml from typed options
imports = [ (import (mdrSrc + "/nix/home-manager-module.nix")) ];
programs.mdr = {
  enable = true;
  settings = {
    theme = "solar";
    zoom = 1.25;
    remote_images = false;
    wrap = true;
    layout.max_width_px = 980;
    fonts.body = [ "Noto Sans" "Arial" ];
    keymap."<C-d>" = "<C-f>";
    themes.solar.light.bg_default = "#fdf6e3";
  };
};
```

To keep a hand-edited config in `~/dotfiles/mdr/config.toml` instead, set
`programs.mdr.configFile = "${config.home.homeDirectory}/dotfiles/mdr/config.toml"`; the module
links it to `~/.config/mdr/config.toml` with `mkOutOfStoreSymlink` and it is mutually exclusive
with `settings`. The package can also be configured standalone with
`(mdr.override { settings = { ... }; })`, which installs `share/mdr/config.toml` and sets
`MDR_CONFIG` in the wrapper. Option keys match the `config.toml` schema in
[docs/wiki/Configuration.md](docs/wiki/Configuration.md) and are validated at evaluation time.
The repository flake also exposes `nixosModules.default` and `homeManagerModules.default` for
flake-input consumption. Building the package from source needs a nixpkgs with `zig_0_17`
(nixos-unstable at time of writing).

### From source

Install the build dependencies listed under [Requirements](#requirements), make sure they are visible to `pkg-config`, and run:

```sh
zig build
./zig-out/bin/mdr README.md
```

`zig build run -- README.md` builds and runs in one step. For an optimized build:

```sh
zig build -Doptimize=ReleaseSmall
./zig-out/bin/mdr README.md
```

### Syntax-highlighting grammars

Syntax highlighting is optional and loaded lazily. `mdr` searches for grammar roots in this order:

1. Every colon-separated directory in `MDR_GRAMMAR_PATH`
2. `$XDG_DATA_HOME/mdr/grammars`, else `$HOME/.local/share/mdr/grammars`
3. `$MDR_GRAMMAR_DIR` (set by the Nix package wrapper and development shell)

Each root may contain `<lang>/parser` with `<lang>/queries/highlights.scm`, or a flat `<lang>.so` / `libtree-sitter-<lang>.so` with `queries/<lang>/highlights.scm`.

The Nix package ships grammars for `zig`, `c`, `rust`, `python`, `javascript`, `typescript`, `bash`, `json`, `yaml`, `toml`, `lua`, `go`, and `diff`. A language without a grammar renders as plain monospace. Grammars are never loaded from paths relative to a document.

## Command-line interface

```text
usage: mdr [--theme system|light|dark] [--] <file.md>
       mdr --daemon [--theme system|light|dark]
       mdr --version
       mdr --write-config [--force]
       mdr --first-frame-and-exit [--theme system|light|dark] [--] <file.md>
       mdr --render-png <out.png> --width <css px> [--scale <ratio>] [--theme light|dark] [--] <file.md>
```

| Command                                                                                              | Description                                                                                                                                                                                                 |
| ---------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `mdr [--theme system\|light\|dark] [--] <file.md>`                                                   | Open a Markdown document. If an instance is already running, hand the file to it and exit; if that instance has a stale identity (new binary, different `MDR_CONFIG`, or changed config bytes), replace it first (old windows close); otherwise open a window. |
| `mdr --daemon [--theme system\|light\|dark]`                                                         | Start a hidden single instance without a window; a second `--daemon` exits if the identity matches and replaces a stale instance otherwise. The first file opens it; closing its last window hides it again while documents stay loaded. `:qa` exits the process. |
| `mdr --version`                                                                                      | Print `mdr <version>` and exit. Must be the only argument.                                                                                                                                                  |
| `mdr --write-config [--force]`                                                                       | Write the full default TOML config (`$XDG_CONFIG_HOME/mdr/config.toml` or `$HOME/.config/mdr/config.toml`) and exit without IPC, SDL, or a window. `--force` replaces an existing file atomically.            |
| `mdr --first-frame-and-exit [--theme system\|light\|dark] [--] <file.md>`                            | Draw one frame and exit (used for cold-start measurements). Always runs standalone and skips the config file.                                                                                                |
| `mdr --render-png <out.png> --width <css px> [--scale <ratio>] [--theme light\|dark] [--] <file.md>` | Render headlessly to a PNG and exit. Always runs standalone and skips the config file.                                                                                                                       |
| `--`                                                                                                 | End flag parsing; use before a file name that begins with `-`.                                                                                                                                              |

Additional CLI notes:

- Each flag may appear at most once. Unknown flags, repeated flags, or invalid combinations print the usage text and exit with status 2.
- `--write-config` is a whole invocation: only `--force` may accompany it (no file or other flag), and it never hands off to a running instance. It exits 0 after writing, 1 when the file already exists without `--force` (contents preserved) or the write fails, and 2 on usage errors such as `--write-config --version`.
- `--theme` defaults to `system` for windows and overrides the config file's `theme` startup mode; headless `--render-png` renders default to light for reproducibility, so pass `--theme dark` for dark output.
- `--render-png` requires `--width` between 1 and 8192 CSS px and optional `--scale` between 0.25 and 4 (default 1). The physical width (`--width × --scale`) must be at most 8192 px, and the rendered height must be at most 16384 px.
- `--render-png` and `--first-frame-and-exit` never hand off to a running instance and never read or generate the config file. `--first-frame-and-exit`, `--render-png`, and `--daemon` are mutually exclusive.
- A stale-instance replacement sends IPC v2 `QUIT` and waits 2 s; if ignored it sends `SIGTERM` to the same-user peer pid and waits 0.5 s, then falls back to a hand-off with a warning. The old instance closes its windows/tabs.

Examples:

```sh
mdr README.md
mdr --theme dark README.md
mdr --daemon
mdr --write-config --force
mdr --render-png out.png --width 900 --scale 1.25 --theme dark README.md
```

## In-app commands

Press `:` in normal mode, type a command, and press `Enter`. Path arguments to `:e`, `:tabnew`, and `:win` resolve relative to the current document's directory. `:se` is accepted as an abbreviation for `:set`. An empty command line does nothing.

| Command                                  | Action                                                                                                                                                                    |
| ---------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `:e [path]`, `:edit [path]`              | With a path, open it in the current view (relative to the current document's directory); without a path, reload the current file.                                         |
| `:reload`                                | Reload the current file from disk.                                                                                                                                        |
| `:tabnew [path]`, `:tabe[dit] [path]`    | Open a new tab. Without a path, show the current document in the new tab; with a path, open that path.                                                                    |
| `:win [path]`                            | Open a new OS window. Without a path, show the current document; with a path, open that path.                                                                             |
| `:b {n}`, `:buffer {n}`                  | Switch to buffer number `n` (1-based, as listed by `:ls`).                                                                                                                |
| `:b {name}`, `:buffer {name}`            | Switch to a buffer by name using Vim's match order: exact file name or path, basename prefix, path suffix, then path substring. Ambiguous or missing matches are refused. |
| `:bn`, `:bnext`                          | Switch to the next buffer.                                                                                                                                                |
| `:bp`, `:bprevious`, `:bN`, `:bNext`     | Switch to the previous buffer.                                                                                                                                            |
| `:bd [n\|name]`, `:bd!`, `:bdelete`      | Delete the current buffer, or buffer `n` / a buffer matching `name`. Tabs showing it close while at least one tab remains; a sole tab switches to another buffer or the empty page. |
| `:ls`, `:buffers`, `:files`              | List buffers in a navigable overlay (same keys as `gO`; Enter switches, Esc closes).                                                                                      |
| `:marks`                                 | List the current view's lowercase marks in an overlay.                                                                                                                    |
| `:q`, `:quit`, `:close`                  | Close the current view/tab. Closing the last tab closes the window; a `--daemon` window hides and keeps its buffers loaded.                                               |
| `:qa`, `:qall`, `:quitall`               | Exit `mdr`, including a daemon.                                                                                                                                           |
| `:set bg=dark\|light\|system`            | Set the theme mode (`:set background=...` is also accepted).                                                                                                              |
| `:set zoom=<value>`                      | Set page zoom; valid range is 0.5–3.                                                                                                                                      |
| `:set remoteimages=on\|off`              | Enable or disable remote image fetching.                                                                                                                                  |
| `:set wrap`, `:set nowrap`, `:set wrap!` | Enable, disable, or toggle code-block soft wrap for the current window. `:set invwrap` is an alias for `:set wrap!`.                                                      |

A trailing `!` is accepted where Vim allows it on these commands (`:e!`, `:tabnew!`, `:b!`, `:bd!`, `:q!`, `:qa!`, and similar) and has no additional effect here.

## Default keybindings

Bindings use Vim notation: `C-x` means `Ctrl+x`, `{n}` is an optional count (for example `5j`, `2C-d`, or `3gt`), and `<leader>` is `Space`. The keymap is prefix-free and has no timeout: a pending prefix waits for the next key, and `Esc` cancels it. The mouse is optional; every action has a keyboard path.

### Normal mode

| Keys                          | Action                                                                       |
| ----------------------------- | ---------------------------------------------------------------------------- |
| `j` / `k`, `C-e` / `C-y`      | Scroll down / up one line (count supported).                                 |
| `C-d` / `C-u`                 | Scroll half a page down / up.                                                |
| `C-f` / `C-b`                 | Scroll a page down / up.                                                     |
| `gg` / `G` / `{n}%`           | Jump to the top / bottom / percentage of the document.                       |
| `{` / `}`                     | Previous / next block.                                                       |
| `[[` / `]]`                   | Previous / next heading.                                                     |
| `/` / `?`                     | Search forward / backward (incremental, smart-case).                         |
| `n` / `N`                     | Next / previous search match.                                                |
| `f` / `F` / `yf`              | Hints: activate target / activate in a new tab / yank target.                |
| `v`                           | Enter caret mode at the first visible word.                                  |
| `gt` / `gT` / `{n}gt`         | Next tab / previous tab / go to tab `n` (1-based).                           |
| `gO`                          | Open the outline overlay.                                                    |
| `C-o` / `C-i`                 | Jumplist back / forward.                                                     |
| `m{a-z}` / `'{a-z}`           | Set a mark at the viewport top / jump to a mark.                             |
| `za`                          | Toggle the `<details>` element at the caret, or containing the viewport top. |
| `C-+` / `C-=` / `C--` / `C-0` | Zoom page in (`C-+` or `C-=`) / zoom out (`C--`) / reset zoom (`C-0`).       |
| `r`                           | Reload the current file from disk.                                           |
| `q`                           | Close the current view/tab.                                                  |
| `Esc`                         | Cancel a pending prefix or count; when idle, clear search highlights.        |
| `<leader>t` (`Space t`)       | Cycle theme: system → dark → light → system.                                 |

`Space` is the leader, so it does not page.

### Caret mode

Entered with `v` from normal mode. Motions accept counts.

| Keys               | Action                                                             |
| ------------------ | ------------------------------------------------------------------ |
| `h` `j` `k` `l`    | Move the caret left / down / up / right over rendered text.        |
| `w` `b` `e`        | Next word / previous word / end of word.                           |
| `W` `B` `E`        | Next WORD / previous WORD / end of WORD.                           |
| `0` `^` `$`        | Line start / first non-blank / line end.                           |
| `gg` `G`           | Document top / bottom.                                             |
| `{` `}`            | Previous / next block.                                             |
| `zz` / `zt` / `zb` | Place the caret line at the center / top / bottom of the viewport. |
| `v`                | Start a charwise visual selection.                                 |
| `V`                | Start a linewise visual selection.                                 |
| `Esc`              | Cancel a pending prefix or count; otherwise return to normal mode. |

Caret stops are glyph clusters. `j`/`k` move to the nearest line at the wanted screen column, and wide containers scroll to keep the caret visible. Yank keys (`y`/`Y`) apply only once a visual selection is active.

### Visual mode

Start with `v` (charwise) or `V` (linewise) from caret mode. Caret motions extend the selection.

| Keys      | Action                                                                                          |
| --------- | ----------------------------------------------------------------------------------------------- |
| `o`       | Swap the selection ends.                                                                        |
| `y`       | Yank the rendered text of the selection.                                                        |
| `Y`       | Yank the Markdown source lines behind the selection.                                            |
| `v` / `V` | Switch between charwise and linewise selection; pressing the active kind returns to caret mode. |
| `Esc`     | Leave visual mode to caret mode; press `Esc` again to return to normal mode.                    |

`y` copies rendered text the way Chrome copies a selection: paragraph breaks are preserved, table cells are tab-separated, image alt text replaces image placeholders, and generated footnote brackets, checkbox placeholders, and math markup are omitted. `Y` copies the Markdown source lines of touched leaf blocks. Both `y` and `Y` set the clipboard and primary selection. `V` followed by `y` adds no trailing newline. A yank larger than 32 MiB fails with a message instead of truncating.

### Hint mode

Entered with `f` (activate), `F` (activate in a new tab where applicable), or `yf` (yank target). Labels use the alphabet `fjdkslaghrueiwoqp`.

- Type a label to narrow matches; letters match case-insensitively. A unique match activates immediately.
- `Backspace` deletes the last typed key.
- `Esc` cancels; a key that does not continue any label also leaves hint mode.
- A new layout closes hint mode.

Targets include:

- Links, anchors, footnote references, and footnote back-links.
- Code blocks (copy the code text).
- Standalone images (`f` opens the source with the desktop handler; `yf` copies its href). Images inside links target the link.
- Mermaid diagrams (enter pan/zoom mode).
- Wide tables and code blocks (enter h-scroll mode).

Task-list checkboxes are read-only and are not hint targets.

### H-scroll mode

Entered from a hint on a wide table or code block. The full-width content stays in a clipped viewport with an overlay thumb showing horizontal position.

| Keys      | Action                              |
| --------- | ----------------------------------- |
| `h` / `l` | Scroll left / right by 40 CSS px.   |
| `0` / `$` | Smoothly scroll to the start / end. |
| `Esc`     | Leave h-scroll mode.                |

### Pan and zoom mode

Entered from a hint on a Mermaid diagram. One diagram per view is focused; its transform survives layout changes and is dropped with a status note if the diagram disappears.

| Keys            | Action                                                  |
| --------------- | ------------------------------------------------------- |
| `h` `j` `k` `l` | Pan left / down / up / right by 40 CSS px.              |
| `+` / `=`       | Zoom in to the next Chrome zoom level.                  |
| `-`             | Zoom out to the previous Chrome zoom level.             |
| `0`             | Reset zoom to 1× and the top-left position.             |
| `Esc`           | Leave pan and zoom mode, keeping the current transform. |

The status line shows `-- PAN -- NN% hjkl pan, + - zoom, 0 reset, Esc leaves`.

### Outline overlay

Open the current document's heading list with `gO`. The outline opens in navigation; typing any printable key other than `j`/`k` (or `/` first) starts the fuzzy heading filter.

| Keys | Action |
| --- | --- |
| `j` / `k` | Move down / up (navigation). |
| Typing / `Backspace` | Edit the fuzzy heading filter (while typing, `j`/`k` filter too). |
| `/` | Start filter typing without adding a character, so a filter can begin with `j`/`k`. |
| `C-n` / `C-j` | Move down. |
| `C-p` / `C-k` | Move up. |
| `Enter` | Jump to the selected heading. |
| `Esc` | Leave filter typing, keeping the filter; in navigation, close the outline. |

The status line shows `-- OUTLINE -- {filter}`. A layout change also closes the outline.

### Search and command line

| Keys        | Action                                                                               |
| ----------- | ------------------------------------------------------------------------------------ |
| `:`         | Open the command line.                                                               |
| `/` / `?`   | Start incremental smart-case search forward / backward.                              |
| `Enter`     | Execute the command, or commit the search. An empty search repeats the last pattern. |
| `Esc`       | Cancel the line. Cancelling a search restores the previous scroll position.          |
| `Backspace` | Delete the previous character; on an empty line, close the line.                     |
| `C-u`       | Clear the line.                                                                      |
| `C-w`       | Delete the previous word.                                                            |

Search matches wrap around with a status-line message. Command and search lines hold up to 256 bytes; keys past the limit are dropped with a message. `n`/`N` move to the next/previous match in normal mode.

## Configuration

At windowed startup, `mdr` reads one optional TOML config file and watches it for live reload:

1. `$MDR_CONFIG` when set to a non-empty absolute path, otherwise
2. `$XDG_CONFIG_HOME/mdr/config.toml` when `XDG_CONFIG_HOME` is an absolute path, otherwise
3. `$HOME/.config/mdr/config.toml`.

The old `mdr/config` Vim-line file is never parsed; if it exists while `config.toml` is missing, startup logs one deprecation notice. `--render-png` and `--first-frame-and-exit` skip the config entirely (they neither read nor generate it) so renders stay reproducible. When no explicit `MDR_CONFIG` is set, a missing file is auto-created with the full active defaults only after the new launch becomes the instance (never by a launch that hands off to a running instance; parents `0700`, atomic, never overwriting; a write failure warns and startup continues with built-in defaults). An explicit `MDR_CONFIG` path is never auto-generated: if it is missing, startup logs the read warning and uses built-in defaults. There is no `--config` flag; use `MDR_CONFIG` (changing it takes effect on the next launch, replacing the stale instance when the newcomer's config is clean).

A running windowed or `--daemon` instance watches the effective config path's directory and, when it is a symlink, the resolved target's directory too (`/nix/store/` paths are not watched). Creating/recreating the config as a symlink is picked up immediately and watches the new target; a regular-file create waits for the save to close. Saving re-reads and applies changed keys live without restart: `theme` (unless `--theme` was given; also re-resolves `<picture>`/theme-conditional images), `zoom`, `remote_images`, `wrap`, `[layout]`, `[keymap]`, named palettes and `[fonts]`. Unchanged keys preserve runtime `:set` state. Any parse diagnostic (or a missing, unreadable or > 64 KiB file) keeps the last good config rather than partially applying valid entries; a successful reload updates the instance's lock-file identity record so a later launch hands off instead of replacing it. A new launch replaces a running instance only when its own config is clean (present, zero diagnostics, not implicitly missing); a missing or diagnosed config launch hands off instead, keeping the running instance's last good config. See [docs/wiki/Configuration.md](docs/wiki/Configuration.md) for the live-reload policy.

`mdr --write-config` writes the generated full active snapshot (root options, `[layout]`, default `[fonts]`, a commented `[keymap]` example, and all 116 palette tokens for both schemes under `[themes.default.light]`/`.dark`) to the effective config path (`MDR_CONFIG` when set, otherwise the XDG/HOME path) and exits without starting SDL, GPU, or IPC. It fails with status 1 if the file already exists (preserving it) unless `--force` is passed; `--force` replaces it atomically. Combine it with no other argument except `--force` (otherwise status 2).

The file is parsed as a bounded TOML subset: `#` comments, `[table.path]` headers, bare or quoted keys, single-line basic/literal strings, booleans, signed integers/finite floats, and single-line arrays of quoted strings. Limits are 64 KiB per file and 1 KiB per line. At startup, invalid syntax, unknown tables/keys, wrong types, invalid colours/keys and out-of-range values are logged with their line number and skipped while valid entries still apply; duplicates warn and the later value wins. Unreadable or oversized files are logged and ignored wholesale. On live reload, any diagnostic at all (or a missing/unreadable/oversized file) keeps the last good config instead of partially applying the file.

```toml
theme = "mine"         # "system", "light", "dark", or a named custom theme
zoom = 1.25            # 0.5..3.0, initial zoom of new windows
remote_images = true   # fetch remote images (runtime :set remoteimages=... still works)
wrap = false           # initial code-block soft wrap (runtime :set wrap/nowrap/wrap! still works)

[layout]               # CSS px, applied at startup and live reload
max_width_px = 980     # 200..16384
padding_px = 45        # 0..4096 (wide windows)
padding_narrow_px = 15 # 0..4096 (windows <= narrow_max_width_px)
narrow_max_width_px = 767
min_width_px = 200     # 64..16384, must be <= max_width_px

[fonts]                # ordered installed family names via fontconfig; no paths or sizes
body = ["Segoe UI", "Noto Sans", "Helvetica", "Arial", "sans-serif"]
mono = ["SFMono-Regular", "SF Mono", "Menlo", "Consolas", "Liberation Mono", "monospace"]
emoji = ["Apple Color Emoji", "Segoe UI Emoji", "Noto Color Emoji", "emoji"]
math = ["NewComputerModern Math", "Latin Modern Math", "STIX Two Math", "math"]

[keymap]               # normal-mode mappings in Vim key notation
"J" = "5j"
"<C-d>" = "<C-f>"
"<Space>t" = "<Nop>"

[themes.mine.light]    # optional named custom theme, selected by theme = "mine"
bg_default = "#fdf6e3"
fg_default = "#657b83"
[themes.mine.light.syntax]
keyword = "#859900"
[themes.mine.light.diagram]
node_fill = "#eee8d5"
```

- **Root keys:** `theme` (`system`, `light`, `dark` or a defined theme name; unknown names warn and fall back to `system`), `zoom` (0.5–3.0), `remote_images` (bool), and `wrap` (bool). `--theme` overrides the config's startup theme mode and pins it across live reloads.
- **`[layout]`:** page wrapper geometry in CSS px (`max_width_px`, `min_width_px`, `padding_px`, `padding_narrow_px`, `narrow_max_width_px`); applied at startup and live reload, not a layout cache key.
- **`[fonts]`:** `body`, `mono`, `emoji`, and `math` are ordered single-line arrays of installed fontconfig family names (at most 16 families × 128 bytes per role). Omitted/empty uses the built-in stack; fontconfig substitutions still render and log a startup warning. A changed stack rebuilds the text system live (workers close their faces behind a barrier, then documents re-layout).
- **`[keymap]`:** quoted normal-mode left-hand side → quoted right-hand side, using Vim key notation (`<Esc>`, `<CR>`/`<Enter>`, `<BS>`/`<Tab>`, `<Space>`, `<leader>`, `<lt>`, `<C-x>`, printable text). LHS is 1–4 keys and cannot start with a count digit; RHS is 0–32 keys, with `""` or `<Nop>` doing nothing. At most 64 mappings, prefix-free across the table; duplicate LHS warns and last wins. Generated keys are not re-mapped (`noremap` semantics), a typed count carries into the RHS, and a dead-end LHS replays built-ins. Mappings apply in normal mode only.
- **Named themes:** `[themes.<name>.light]` and/or `[themes.<name>.dark]` with optional `.syntax` and `.diagram` nested tables. Names are `[A-Za-z0-9_-]{1,32}`, at most 8 per file; `system`, `light`, and `dark` are reserved. Values are strict `#rrggbb` or `#rrggbbaa` (straight sRGB, alpha last); other values/keys warn and skip. Root tables override the 24 UI/control tokens, `.syntax` the 30 HTML/code syntax tokens, and `.diagram` the 62 Mermaid tokens with the `diagram_` prefix dropped. Omitted tokens inherit the built-in light/dark scheme; a missing variant applies the other variant's overrides to its own built-in scheme. A custom theme follows the desktop; `:set bg=` and `<leader>t` still switch the light/dark/system axis (picking the configured variant), `--theme` overrides the startup mode and pins it across live reloads, and there is no runtime palette switch (a live reload re-syncs the configured palette pair).

The generated file is a full active snapshot with all 116 tokens per scheme (about 7.5 KiB). The Nix package/home-manager module can instead generate a minimal `config.toml` from typed `settings` (ADR-096); the home-manager module's `configFile` can link an external file via `mkOutOfStoreSymlink`. The full snapshot is what `mdr --write-config` writes; see [docs/wiki/Configuration.md](docs/wiki/Configuration.md) for the complete token lists, all limits, precedence, and diagnostics details.

## Environment variables

| Variable                   | Purpose                                                                                |
| -------------------------- | -------------------------------------------------------------------------------------- |
| `MDR_CONFIG`               | Explicit config.toml path (non-empty absolute); wins over XDG/HOME and skips auto-generation. Changing it takes effect on the next launch (replacing the stale instance). |
| `MDR_GRAMMAR_PATH`         | Colon-separated grammar roots, searched first.                                         |
| `MDR_GRAMMAR_DIR`          | Grammar root injected by the Nix package wrapper and development shell, searched last. |
| `MDR_SVG_FONT`             | Font file used for SVG text; defaults to the body face.                                |
| `MDR_TRACE=1`              | Print one `trace:` line per shown version with per-stage timings.                      |
| `XDG_CONFIG_HOME` / `HOME` | Locate `mdr/config.toml`.                                                              |
| `XDG_DATA_HOME` / `HOME`   | Locate `mdr/grammars`.                                                                 |
| `XDG_CACHE_HOME` / `HOME`  | Locate the remote-image disk cache (`mdr/img`).                                        |
| `XDG_RUNTIME_DIR`          | Directory for the IPC socket (`mdr.sock`); fallback is `/tmp/mdr-$UID.sock`.           |

Remote images are fetched by default and can be disabled with `:set remoteimages=off`. Fetched images are cached under `$XDG_CACHE_HOME/mdr/img` (or `$HOME/.cache/mdr/img`) with a 512 MiB / 16,384-file LRU cap; `ETag` and `Last-Modified` validators are kept for conditional revalidation.

## Live reload and Neovim

- File saves are detected with inotify. The changed document is re-parsed and re-laid out while unchanged blocks are reused; local image files for the first 32 images of the shown plan are watched too.
- The effective config file (and its symlink target outside `/nix/store`) is watched: saving reloads changed keys live, while invalid edits keep the last good config. Changing `MDR_CONFIG` or the binary is picked up on the next launch, when a clean new process replaces a stale running instance over IPC v2 `QUIT` (its old windows close; `SIGTERM` follows after the timeout if it does not exit); a new launch with a missing or diagnosed config hands off instead, preserving the last good config.
- The Lua plugin in `editors/nvim/lua/mdr/init.lua` streams unsaved buffer text and cursor position to `mdr` over the single-instance IPC socket. It can start `mdr --daemon` automatically if no instance is listening, and periodically runs `mdr --daemon` (default every 5 s on show/save) so a rebuilt mdr replaces a stale daemon; after such a replacement it reconnects quietly and resends the buffer. The plugin is published as the installable mirror [`sclash/md-reader.nvim`](https://github.com/sclash/md-reader.nvim) (canonical source `editors/nvim/lua/mdr/init.lua`, synced manually).

Install it with lazy.nvim:

```lua
{
  "sclash/md-reader.nvim",
  main = "mdr",
  opts = { auto = true },
}
```

Or with Neovim 0.12+'s native package manager (or clone the same URL into `~/.local/share/nvim/site/pack/mdr/start/md-reader.nvim`):

```lua
vim.pack.add({ "https://github.com/sclash/md-reader.nvim" })
```

Then configure it:

```lua
require("mdr").setup({
  auto = true, -- show Markdown buffers on BufEnter
  cmd = "mdr", -- executable used to start the daemon
  check_daemon_ms = 5000, -- how often show/save may run `cmd --daemon` to replace a stale instance (0 disables)
})
```

Plugin commands:

| Command          | Action                                                                 |
| ---------------- | ---------------------------------------------------------------------- |
| `:MdrOpen`       | Show and follow the current buffer, raising `mdr`'s window.            |
| `:MdrClose`      | Delete this buffer in `mdr` (`:bd`): stop following it and close its tab(s). |
| `:MdrQuit`       | Quit `mdr` (`:qa`), including a daemon; never starts `mdr`.            |
| `:MdrToggleSync` | Pause or resume buffer streaming.                                      |

See [Live Reload and Neovim](docs/wiki/Live-Reload-and-Neovim.md) for setup details and options.

## Development

Run these inside `nix develop` (or with the build dependencies installed):

| Command               | Purpose                                                              |
| --------------------- | -------------------------------------------------------------------- |
| `zig build test`      | Run all unit and snapshot tests. Use `-Dtest-filter=Name` to filter. |
| `zig build golden`    | Render fixtures headless and compare them with the golden PNGs.      |
| `zig build bench`     | Run micro-benchmarks and check performance budgets.                  |
| `zig build size`      | Build a stripped ReleaseSmall binary and check the 3 MB budget.      |
| `zig build corpus`    | Render the pinned 33-README corpus through the production path.      |
| `zig build nvim-test` | Test the Neovim plugin headless against the real IPC server.         |

Additional development targets include `ir-dump`, `layout-dump`, `math-dump`, `math-spans`, `atlas-dump`, `gh-compare`, and `nvim-test`. The `nix develop .#refs` shell adds Chromium-based reference tooling and `mermaid-cli`. See [Development](docs/wiki/Development.md) and [Architecture](docs/wiki/Architecture.md) for details.

## Documentation

- [Wiki home](docs/wiki/Home.md)
- [Installation](docs/wiki/Installation.md) · [Usage](docs/wiki/Usage.md) · [Keybindings](docs/wiki/Keybindings.md) · [Configuration](docs/wiki/Configuration.md)
- [Markdown Features](docs/wiki/Markdown-Features.md) · [Math](docs/wiki/Math.md) · [Mermaid](docs/wiki/Mermaid.md) · [Images](docs/wiki/Images.md)
- [Live Reload and Neovim](docs/wiki/Live-Reload-and-Neovim.md) · [Known Differences](docs/wiki/Known-Differences.md) · [Troubleshooting](docs/wiki/Troubleshooting.md)
- [Architecture](docs/wiki/Architecture.md) · [Development](docs/wiki/Development.md) · [Limits and Performance](docs/wiki/Limits-and-Performance.md)
- Design and decisions: [`docs/DESIGN.md`](docs/DESIGN.md) · [`docs/ROADMAP.md`](docs/ROADMAP.md)
