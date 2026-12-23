# Installation

## Requirements

- Linux / Wayland (Hyprland is the primary tested desktop)
- Vulkan-capable GPU driver
- Zig **0.17.1**
- SDL3, HarfBuzz, FreeType, Fontconfig, libunibreak
- `glslang` (GLSL → SPIR-V at build time) and `pkg-config`
- Pinned fonts for golden tests (the Nix dev shell provides them)
- Tree-sitter grammars for syntax highlighting (`.so` parser + `highlights.scm`; optional, missing grammars fall back to plain monospace)

## Build with Nix (recommended)

```sh
nix develop
zig build
./zig-out/bin/mdr README.md
```

Run directly through the shell:

```sh
nix develop --command zig build run -- README.md
```

Build the packaged ReleaseSmall binary with wrapper, grammar directory, and desktop entry:

```sh
nix build .#mdr
./result/bin/mdr README.md
```

The packaged wrapper sets `MDR_GRAMMAR_DIR` to the bundled 13-language grammar set (`zig`, `c`, `rust`, `python`, `javascript`, `typescript`, `bash`, `json`, `yaml`, `toml`, `lua`, `go`, `diff`). The binary is installed at `result/libexec/mdr`, wrapped at `result/bin/mdr`, with `share/applications/mdr.desktop` and `share/icons/hicolor/scalable/apps/mdr.svg`.

Useful targets:

```sh
zig build              # Debug build → zig-out/bin/mdr
zig build run -- f.md  # build and run
zig build test         # unit and snapshot tests
zig build golden       # 150 golden renders (25 fixtures × 2 themes × 3 scales)
zig build bench        # micro-benchmarks and performance budgets
zig build size         # stripped ReleaseSmall size against the 3 MB budget
```

## Build without Nix

Install Zig 0.17.1 and the development libraries above (with `pkg-config` files available), then:

```sh
zig build
./zig-out/bin/mdr README.md
```

For a ReleaseSmall build:

```sh
zig build -Doptimize=ReleaseSmall
./zig-out/bin/mdr README.md
```

`zig build size` builds a stripped ReleaseSmall binary to measure it, but does not install it to `zig-out/bin`.

### Syntax-highlighting grammars outside Nix

`mdr` searches for grammars in this order:

1. Every colon-separated directory in `$MDR_GRAMMAR_PATH`
2. `$XDG_DATA_HOME/mdr/grammars`, else `$HOME/.local/share/mdr/grammars`
3. `$MDR_GRAMMAR_DIR` (set by the Nix package wrapper and dev shell)

Each root may contain `<lang>/parser` + `<lang>/queries/highlights.scm`, or flat `<lang>.so` / `libtree-sitter-<lang>.so` + `queries/<lang>/highlights.scm`.

If you run `zig-out/bin/mdr` outside the dev shell without any of these roots, code blocks render as plain monospace. For a local setup:

```sh
mkdir -p ~/.local/share/mdr
ln -sfn "$(nix develop --command sh -c 'echo $MDR_GRAMMAR_DIR')" ~/.local/share/mdr/grammars
```

Or pass `MDR_GRAMMAR_DIR=/path/to/grammars` explicitly.

## Neovim plugin

The companion Neovim plugin is published as the installable mirror [`sclash/md-reader.nvim`](https://github.com/sclash/md-reader.nvim) (canonical source: `editors/nvim/lua/mdr/init.lua`). It requires `mdr` installed and on `PATH` (or set `cmd` in `setup()`).

- lazy.nvim: `{ "sclash/md-reader.nvim", main = "mdr", opts = { auto = true } }`
- Native package manager (Neovim 0.12+): `vim.pack.add({ "https://github.com/sclash/md-reader.nvim" })`
- Built-in packages: `git clone https://github.com/sclash/md-reader.nvim ~/.local/share/nvim/site/pack/mdr/start/md-reader.nvim`

See [Live Reload and Neovim](Live-Reload-and-Neovim) for setup, commands and options.

## Command-line options

```text
usage: mdr [--theme system|light|dark] [--] <file.md>
       mdr --daemon [--theme system|light|dark]
       mdr --version
       mdr --write-config [--force]
       mdr --first-frame-and-exit [--theme system|light|dark] [--] <file.md>
       mdr --render-png <out.png> --width <css px> [--scale <ratio>] [--theme light|dark] [--] <file.md>
```

- A running `mdr` shows `<file.md>` in place of its current document; the second process exits.
- `--daemon` starts a hidden single instance without a window until the first file arrives.
- `--version` prints `mdr <version>` and exits.
- `--write-config` writes the full default TOML config to `$XDG_CONFIG_HOME/mdr/config.toml` (or `$HOME/.config/mdr/config.toml`) and exits; it refuses to overwrite an existing file (exit 1) unless `--force` is passed. It takes no file and starts no window/IPC.
- `--first-frame-and-exit` draws one frame (for cold-start measurements) and exits.
- `--render-png` renders headlessly to a PNG; `--width` is in CSS px and `--scale` is the device scale (0.25–4). PNG renders use light theme when `--theme` is omitted, so they stay reproducible.
- `--render-png` and `--first-frame-and-exit` skip the config file entirely (they never read or create it).
- Each flag may appear at most once; `--` ends flag parsing.

`--render-png` and `--first-frame-and-exit` never hand off to a running instance.

## Configuration

Windowed runs read `~/.config/mdr/config.toml` (or `$XDG_CONFIG_HOME/mdr/config.toml`), auto-generating it with the active defaults when missing. The TOML file can select or define named light/dark themes, custom font family stacks, page width/padding, and normal-mode keymaps, plus startup theme/zoom/remote-images/wrap options. See [Configuration](Configuration) for the schema and `--write-config` behavior.
