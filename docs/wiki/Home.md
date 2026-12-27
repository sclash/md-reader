# mdr — Native GPU Markdown Reader

`mdr` is a read-only Markdown viewer that renders documents the way GitHub / Gist does, without a browser engine. It uses its own layout and GPU renderer, is driven by Vim keys, updates live while you edit, and keeps multiple documents open in tabs and OS windows.

## Highlights

- **GitHub-flavoured Markdown**: CommonMark + GFM tables, task lists, strikethrough, autolinks, footnotes, GitHub alerts, emoji shortcodes, heading anchors, raw HTML subset, and syntax-highlighted code.
- **Rich content**: LaTeX math (inline, display, and fenced), Mermaid diagrams (flowchart, sequence, pie, class, state, ER, gantt), images (local, repository-relative, remote, data URLs, SVG), and `<details>` folding.
- **Native GPU rendering**: SDL3 + SDL_GPU (Vulkan on Linux), HarfBuzz/FreeType text layout, own block layout and draw list.
- **Live update**: inotify file watching (documents, local images and live config reload) plus a Neovim plugin that streams the unsaved buffer and cursor and replaces a stale daemon.
- **Vim everywhere**: scrolling, searching, hints, caret/visual selection, yanking, marks, jumplist, outline, tabs, windows, and command-line options.
- **Multiple documents**: tabs and separate OS windows in one process, with a single-instance IPC daemon.
- **Themes**: GitHub light and dark, following the system by default and switchable at runtime; a TOML config (`~/.config/mdr/config.toml`) adds named custom light/dark palettes (all 116 colour tokens overridable), custom font stacks, page width/padding, and normal-mode keymaps.
- **Small and fast**: bounded memory, no frame-loop allocations, enforced performance budgets, ReleaseSmall binary ≈ 2.9 MiB (3 MB soft target).

## Quick start

```sh
# Development shell (Zig 0.17.1, libraries, pinned fonts, grammars)
nix develop --command zig build
nix develop --command zig build run -- README.md

# Packaged ReleaseSmall build with grammar wrapper and desktop entry
nix build .#mdr
./result/bin/mdr README.md

# Or consume a tagged release from a system flake / home-manager
# (fetchFromGitHub + nix/package.nix, modules, typed config; see Installation)
```

Without Nix, install the dependencies listed in [Installation](Installation) and run `zig build`.

## Wiki pages

- [Installation](Installation) — dependencies, Nix and non-Nix builds, CLI flags, packaging
- [Usage](Usage) — opening documents, commands, links, tabs/windows, live reload, status line
- [Keybindings](Keybindings) — normal, caret, visual, hint, outline, h-scroll, pan/zoom
- [Configuration](Configuration) — `~/.config/mdr/config.toml`: TOML schema, named custom themes, font stacks, page layout, keymaps, `--write-config`, environment variables
- [Markdown Features](Markdown-Features) — GFM, alerts, footnotes, HTML subset, code highlighting, details
- [Math](Math) — TeX syntax, supported commands/environments/macros, errors
- [Mermaid](Mermaid) — supported diagram types, fallbacks, pan/zoom, limits
- [Images](Images) — local/root-relative/remote images, SVG, placeholders, caching
- [Live Reload and Neovim](Live-Reload-and-Neovim) — watcher, IPC, `mdr.nvim` plugin
- [Architecture](Architecture) — pipeline, IR, layout, rendering, memory model, security
- [Development](Development) — tests, goldens, benchmarks, corpus, reference renders
- [Limits and Performance](Limits-and-Performance) — capacity limits and budgets
- [Known Differences](Known-Differences) — intentional differences from GitHub
- [Troubleshooting](Troubleshooting) — common issues such as missing syntax highlighting

## Project docs

The full design and decision records live in [`docs/DESIGN.md`](../DESIGN.md), the build order in [`docs/ROADMAP.md`](../ROADMAP.md), and contributor rules in [`AGENTS.md`](../../AGENTS.md).

## Status

M0–M9 are complete (v0.1.0). The implementation includes the six post-M9 §18 gap fixes recorded in ADR-092: `:set wrap` code-block soft wrapping, root-relative image paths, image alt text in `y`, remote `ETag`/`Last-Modified` revalidation, nested footnote-list inline blocks, and Mermaid fallback status notes.

Feature 5 (ADR-095) is complete: `~/.config/mdr/config.toml` replaces the old Vim-line config with a bounded TOML schema, auto-generation and `mdr --write-config [--force]`, named custom light/dark themes, custom font family stacks, page layout overrides, and normal-mode keymaps. Headless renders skip the config.

Feature 4 (ADR-096) is complete: a release-ready Nix package expression (`nix/package.nix`) callable from a GitHub release source tarball, `mdr.override { settings }` and home-manager/NixOS modules that validate the full `config.toml` schema at evaluation time and generate `$XDG_CONFIG_HOME/mdr/config.toml`, plus the `MDR_CONFIG` env override (absolute paths win over XDG/HOME; explicit paths skip auto-generation). Nix flake checks cover the generated config, token drift and module evaluation.

Post-M9 config reload and stale-instance replacement (ADR-099) is complete: `config.toml` is watched and reloaded live (theme/zoom/wrap/remote-images/layout/keymap/palettes/fonts; invalid edits keep the last good config), and a new `mdr` with a different binary, `MDR_CONFIG` path or config fingerprint replaces a stale running instance over IPC v2 `QUIT` (with SIGTERM escalation). The Neovim plugin checks for and quietly reconnects to a replaced daemon.
