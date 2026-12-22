# Configuration

## Config file

`mdr` reads one config file at windowed startup:

- `$XDG_CONFIG_HOME/mdr/config` when `XDG_CONFIG_HOME` is absolute, else
- `$HOME/.config/mdr/config`

Headless `--render-png` runs skip the config so renders remain reproducible. A missing file is silent; unreadable or oversized files are logged and ignored. The file is capped at 64 KiB and each line at 256 bytes.

### Syntax

Lines are `:set` commands (with or without a leading `:`) or normal-mode mappings. Later lines win. Lines starting with `"` or `#` are comments.

```vim
" Theme and behavior
set bg=dark
set zoom=1.25
set remoteimages=off
set wrap

" Normal-mode mappings
map J 5j
nmap <C-d> <C-f>
noremap gg G
unmap x
```

### Options

| Option | Meaning |
|---|---|
| `set bg=dark\|light\|system` | Startup theme unless `--theme` was passed. `set bg=` is process-wide. |
| `set zoom=1.25` | Initial zoom of every window opened after startup. |
| `set remoteimages=on\|off` | Applied before the first image plan. |
| `set wrap` / `nowrap` / `wrap!` | Initial code-block soft wrap for every window. |

### Mappings

- Commands: `map`, `nmap`, `noremap`, `nnoremap` for normal-mode maps; `unmap`, `nunmap` to remove.
- LHS: 1–4 keys in Vim notation (`<Esc>`, `<CR>`, `<BS>`, `<Tab>`, `<Space>`, `<leader>`, `<lt>`, `<C-x>`, printable text). No leading count digit.
- Mappings must be prefix-free across the map table and are capped at 64 entries.
- RHS: 0–32 keys; `<Nop>` does nothing. Generated keys run through the state machine in order and are not re-mapped (`noremap` semantics). A count typed before the LHS carries into the RHS.
- A LHS that dead-ends replays through the built-in keys, so mappings do not shadow `gg`, `<Space>t`, or other built-in sequences.

## Environment variables

| Variable | Purpose |
|---|---|
| `MDR_GRAMMAR_PATH` | Colon-separated grammar roots, searched first. |
| `MDR_GRAMMAR_DIR` | Grammar root injected by the Nix package/dev shell (searched last). |
| `XDG_DATA_HOME` / `HOME` | Used to locate `mdr/grammars` under the data directory. |
| `XDG_CONFIG_HOME` / `HOME` | Used to locate `mdr/config`. |
| `XDG_CACHE_HOME` / `HOME` | Used to locate `mdr/img` for the remote-image disk cache. |
| `XDG_RUNTIME_DIR` | Runtime socket directory (`mdr.sock`); fallback is `/tmp/mdr-$UID.sock`. |
| `MDR_SVG_FONT` | Face lunasvg uses for SVG text; falls back to the body face. |
| `MDR_TRACE=1` | Print one `trace:` line per shown version with per-stage timings. |
| `MDR_LAVAPIPE_ICD` | Software Vulkan ICD used by the golden runner. |
| `FONTCONFIG_FILE` | Pinned font set in the dev shell/tests. |

## Grammar discovery

Syntax highlighting loads tree-sitter grammars lazily from the first configured root that contains them, in this order:

1. `$MDR_GRAMMAR_PATH` entries
2. `$XDG_DATA_HOME/mdr/grammars` (or `$HOME/.local/share/mdr/grammars`)
3. `$MDR_GRAMMAR_DIR`

Recognized layouts:

- `<root>/<lang>/parser` with `<root>/<lang>/queries/highlights.scm` (dev shell / Nix grammar packages)
- `<root>/<lang>.so` or `<root>/libtree-sitter-<lang>.so` with `<root>/queries/<lang>/highlights.scm`

A missing grammar is silent: code blocks render in plain monospace. Grammars are never loaded from paths relative to a document.

## Command-line overrides

`--theme` wins over config `set bg=`. `--render-png` and `--first-frame-and-exit` always run standalone and skip the config.

## Remote image cache

Fetched remote images are stored under `$XDG_CACHE_HOME/mdr/img` (or `$HOME/.cache/mdr/img`), keyed by a 64-bit hash of the absolute URL, with a 512 MiB / 16 384-file LRU pruned by mtime. Entries store `ETag` / `Last-Modified` validators for conditional revalidation. `:set remoteimages=off` disables fetching and shows placeholders instead.
