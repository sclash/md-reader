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

The repository flake also exposes `nixosModules.default` and `homeManagerModules.default`, and the flake checks include `mdr-config`, `mdr-config-eval`, `mdr-config-tokens` and `mdr-modules-eval` (`nix flake check`).

### Install from a GitHub release

The release source (`v0.3.0`, public) can be consumed by a system flake without this checkout, with the pinned hash:

```nix
let
  mdrSrc = pkgs.fetchFromGitHub {
    owner = "sclash";
    repo = "md-reader";
    rev = "v0.3.0";
    hash = "sha256-2yUwUSbWSYf0/8B9bc0rhIf5Dvh147kURSQ2KpGHm1g=";
  };
  mdr = pkgs.callPackage (import (mdrSrc + "/nix/package.nix")) { inherit pkgs; };
in mdr
```

The package expression is `{ lib, pkgs, source ? ../., settings ? null }` (`callPackage` supplies `lib`/`pkgs`; `source` defaults to the release tree root). Nixpkgs must provide `zig_0_17` (nixos-unstable at time of writing).

System-wide install (NixOS module, no system-wide config):

```nix
imports = [ (import (mdrSrc + "/nix/nixos-module.nix")) ];
programs.mdr.enable = true;
```

Per-user install and generated config (home-manager module):

```nix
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

`settings` accepts the full `config.toml` schema (root options, `[layout]`, `[fonts]`, `[keymap]`, named `[themes]` with the 116 tokens) under snake_case names, validated at evaluation time, and writes `$XDG_CONFIG_HOME/mdr/config.toml`. To use a hand-edited file instead, set `programs.mdr.configFile = "${config.home.homeDirectory}/dotfiles/mdr/config.toml"`: it is linked with `mkOutOfStoreSymlink`, must be absolute, and is mutually exclusive with `settings`. `programs.mdr.package` overrides the package. A standalone configured package is `mdr.override { settings = { ... }; }`; it installs `share/mdr/config.toml` and wraps the binary with `MDR_CONFIG`.

### Using a config file from your dotfiles

The `home-manager` module can link an existing `config.toml` with `mkOutOfStoreSymlink`; edits apply live to a running `mdr` without rebuilding Home Manager (the resolved symlink target's directory is watched). A changed `MDR_CONFIG` path or a rebuilt package takes effect on the next launch through stale-instance replacement. The path must be absolute and is mutually exclusive with `settings`:

```nix
programs.mdr = {
  enable = true;
  package = pkgs-unstable.callPackage (import (mdrSrc + "/nix/package.nix")) {
    pkgs = pkgs-unstable;
  };
  configFile = "${config.home.homeDirectory}/dotfiles/mdr/config.toml";
};
```

Build the package with a nixpkgs that has `zig_0_17` (`pkgs-unstable` in this example). A ready-to-edit default `config.toml` can be created with `mdr --write-config` (or taken from a checkout's `mdr/config.toml`); see [Configuration](Configuration).

Or install the package directly and link the file with `home.file`:

```nix
home.packages = [ mdr ];
home.file.".config/mdr/config.toml".source =
  config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/dotfiles/mdr/config.toml";
```

Useful targets:

```sh
zig build              # Debug build → zig-out/bin/mdr
zig build run -- f.md  # build and run
zig build test         # unit and snapshot tests
zig build golden       # 156 golden renders (26 fixtures × 2 themes × 3 scales)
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

- A running `mdr` shows `<file.md>` in place of its current document; the second process exits. If the running instance has a stale identity (a rebuilt binary, different `MDR_CONFIG`, or changed config bytes), the new process replaces it over IPC v2 `QUIT` (closing the old windows/tabs) and then opens the file; see [Troubleshooting](Troubleshooting).
- `--daemon` starts a hidden single instance without a window until the first file arrives; a second `--daemon` with the same identity exits, and one with a stale identity replaces the old instance.
- `--version` prints `mdr <version>` and exits.
- `--write-config` writes the full default TOML config to the effective config path (`$MDR_CONFIG` when set, otherwise `$XDG_CONFIG_HOME/mdr/config.toml` or `$HOME/.config/mdr/config.toml`) and exits; it refuses to overwrite an existing file (exit 1) unless `--force` is passed, and fails if the path is read-only. It takes no file and starts no window/IPC.
- `--first-frame-and-exit` draws one frame (for cold-start measurements) and exits.
- `--render-png` renders headlessly to a PNG; `--width` is in CSS px and `--scale` is the device scale (0.25–4). PNG renders use light theme when `--theme` is omitted, so they stay reproducible.
- `--render-png` and `--first-frame-and-exit` skip the config file entirely (they never read or create it).
- Each flag may appear at most once; `--` ends flag parsing.

`--render-png` and `--first-frame-and-exit` never hand off to a running instance.

## Configuration

Windowed runs read `$MDR_CONFIG` (when a non-empty absolute path) or `$XDG_CONFIG_HOME/mdr/config.toml` (else `$HOME/.config/mdr/config.toml`), auto-generating it with the active defaults when missing on the XDG/HOME path; an explicit `MDR_CONFIG` path is never auto-generated (a missing file warns and uses built-in defaults). The TOML file can select or define named light/dark themes, custom font family stacks, page width/padding, and normal-mode keymaps, plus startup theme/zoom/remote-images/wrap options. A running instance watches and live-reloads the file (invalid edits keep the last good config); headless renders skip it. See [Configuration](Configuration) for the schema, live-reload policy and `--write-config` behavior.
