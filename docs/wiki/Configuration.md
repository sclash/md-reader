# Configuration

`mdr` reads one TOML configuration file at **windowed startup** and watches it for **live reload** while a windowed or `--daemon` instance runs. The file is optional and auto-generated with the active defaults if missing (only after the launch becomes the instance).

## Path and compatibility

The config path is:

1. `$MDR_CONFIG` when set to a non-empty absolute path
2. `$XDG_CONFIG_HOME/mdr/config.toml` when `XDG_CONFIG_HOME` is set to an absolute path
3. otherwise `$HOME/.config/mdr/config.toml`

The file is loaded at windowed startup (`mdr file.md`) and by `--daemon`, then watched for live reload (ADR-099). There is no `--config` flag; use `MDR_CONFIG` to select another path. Changing which path `MDR_CONFIG` names takes effect on the next launch (the new process replaces the old instance because its config path identity differs).

- **Live reload watches** the effective config path's directory and, when the path is a symlink (or resolves elsewhere, such as Home Manager's `mkOutOfStoreSymlink`), the resolved target's directory too. Paths under `/nix/store/` are immutable and never watched. A failed watch logs a warning; restart `mdr` if edits stop applying. Creating or recreating the config as a symlink (for example `rm` then `ln -s` to a new target) is picked up immediately and watches the new target; a regular file create waits for the save's close before reloading.

- Headless `--render-png` and `--first-frame-and-exit` runs **skip the config entirely** (they neither read nor create it), so renders and golden images stay reproducible from the built-in defaults.
- The old `mdr/config` file (ADR-089 Vim `:set` and `map` syntax) is **never read**. If it exists while `config.toml` is missing, startup logs one deprecation warning and generates `config.toml`; delete or migrate the old file.
- A missing implicit `config.toml` is auto-created with the full active snapshot only after the new launch becomes the instance (directories created with mode `0700`, written atomically, never overwriting an existing file). A launch that hands off to a running instance never writes it, so deleting the config while mdr runs is not undone by a hand-off. If writing fails, startup logs a warning and continues with built-in defaults. An explicit `MDR_CONFIG` path is **never auto-generated**: if it is missing, startup logs the read warning and continues with built-in defaults. That launch is not clean, so it also hands off rather than replacing a running instance (see [Troubleshooting](Troubleshooting)).
- An unreadable config, or a file larger than 64 KiB, is logged and ignored wholesale at startup (startup continues with built-in defaults). On live reload the same missing/unreadable/oversized file keeps the last good config.

## Live reload

While a windowed or `--daemon` instance runs, saving the config file re-reads and applies it without restarting:

- **Live-applied keys:** all of them — `theme` (the startup theme mode changes unless `--theme` was given, and `<picture>`/theme-conditional images re-plan for the new scheme), `zoom`, `remote_images`, `wrap`, `markdown_only`, `[layout]` page geometry (each lane re-lays out), `[keymap]`, the named palettes and `[fonts]` stacks. The palette pair and `[keymap]` are re-synced as whole tables; other keys touch runtime state only when their file value changed.
- **Runtime `:set` preservation:** `:set bg=`, `:set zoom=`, `:set remoteimages=`, and `:set wrap`/`nowrap`/`wrap!` stay in effect across a reload as long as the config file did not change that key. Runtime changes are never written back to the file.
- **Invalid reload policy:** any parse diagnostic at all (malformed syntax, unknown key/table, wrong type, bad colour/key, out-of-range value, duplicate) treats the file as malformed: the diagnostics are logged and the **last good config is kept**. Unlike startup, live reload does **not** partially apply the valid entries of a file with any diagnostic. A missing, unreadable, or > 64 KiB file also keeps the last good config. Fix the file and save again to apply it.
- **Fingerprint:** reload compares the file's bytes (byte length and hash), so a whitespace- or comment-only edit is detected and re-applied. A successful reload updates this instance's identity record in `mdr.lock`, so a later launch sees an identical identity and hands off instead of replacing it. A later launch only replaces the running instance when its own config is **clean** (present, readable, zero diagnostics, not implicitly missing); a launch with a missing or diagnosed config hands off instead, preserving the running instance's last good config.
- **Fonts:** a changed `[fonts]` list rebuilds the text system on the UI thread after workers drain raster jobs and close their FreeType faces; documents are laid out again with the new faces. The first layout after the swap may take one refresh. SVG text's fallback face is re-registered when its path changes; the vendored SVG renderer keeps one face per distinct path for the process (append-only cache).
- **Not reloaded live:** a different `MDR_CONFIG` path resolves only on the next launch, and a rebuilt/replaced `mdr` binary is picked up on the next launch, when its new identity replaces the running instance (see [Troubleshooting](Troubleshooting) for stale-instance replacement). Headless `--render-png`/`--first-frame-and-exit` still skip the file entirely.

## Generating a default config

```sh
mdr --write-config          # write the full default config; fails if the file already exists
mdr --write-config --force  # atomically replace an existing config
```

`--write-config` writes to the effective config path (`MDR_CONFIG` when set, otherwise the XDG/HOME path), does not start SDL, the GPU, IPC, or a window, and never hands off to a running instance. It exits 0 on success, 1 when the file already exists (existing contents are preserved), when the effective path is read-only, or when the write fails, and 2 on usage errors (for example `--write-config --version`, or combining `--write-config` with a file or another flag other than `--force`). If the config path cannot be determined it exits 1.

The Nix package's `mdr.override { settings }` and the home-manager module generate a *minimal* `config.toml` from typed Nix options (ADR-096), containing only the keys you set; `--write-config` still writes the full snapshot above.

The generated file is a **full active snapshot**: the root options, `[layout]`, all four default font family stacks, a commented `[keymap]` example, and both `[themes.default.light]` and `[themes.default.dark]` with every palette token (116 per scheme, split across the root, `.syntax`, and `.diagram` tables). `theme = "default"` selects that built-in-equivalent custom theme (it follows the desktop like the built-in default).

## Syntax: bounded TOML subset

`mdr` parses a deliberately bounded TOML subset, line by line, with fixed-size buffers (no allocator):

- `#` starts a comment (outside strings); blank lines are ignored.
- Table headers `[a.b.c]` with bare (`[A-Za-z0-9_-]+`) or quoted segments, up to 8 segments. Supported tables are `[layout]`, `[fonts]`, `[keymap]`, and `[themes.<name>.light|dark]` with optional `.syntax` / `.diagram` sub-tables.
- `key = value` pairs with bare or quoted keys.
- Values: basic strings `"..."` (standard escapes `\" \\ \n \r \t \b \f \uXXXX`), literal strings `'...'` (no escapes), booleans `true`/`false`, signed decimal integers, finite decimal floats, and arrays of quoted strings (`["a", "b"]`; an empty array and a trailing comma are accepted). A string array may span lines (`key = [` followed by quoted entries and `]`), with comments and blank lines between entries.
- Not supported: multi-line strings, inline tables, arrays of non-strings, dates, `nan`/`inf`, or `_` digit separators. Unsupported or malformed entries produce a diagnostic and are skipped.
- Limits: file ≤ 64 KiB, line ≤ 1 KiB, table header ≤ 8 segments, ≤ 8 named themes, ≤ 256 overrides per theme variant, theme name ≤ 32 bytes, ≤ 16 font families × 128 bytes per role, keymap ≤ 64 mappings with lhs ≤ 4 keys and rhs ≤ 32 keys.

## Diagnostics and error policy

At startup a bad config never crashes or aborts; valid parts always apply. On live reload, any diagnostic keeps the last good config instead (see Live reload above).

- Malformed syntax, unknown tables or keys, wrong types, invalid colours or key notation, out-of-range values, and duplicate keys are logged with the file path and 1-based line number. The first 8 problems are logged individually, followed by one summary line for any remaining problems.
- At startup, a duplicate key (including a redefined `[keymap]` key) warns and the later value wins.
- A line longer than 1 KiB is diagnosed and skipped. A file over 64 KiB (or unreadable) is logged and ignored wholesale.
- At startup, an unknown `theme` name warns and falls back to `system`. At startup, if `min_width_px > max_width_px`, the later line is diagnosed and `min_width_px` resets to its default. On live reload any diagnostic keeps the last good config instead.
- Invalid values keep the built-in default for that option; they do not affect other entries.

## Schema

### Root options

| Key | Type | Default | Meaning |
|---|---|---|---|
| `theme` | string | `"system"` | Built-in mode `system`, `light`, `dark`, or a named custom theme defined under `[themes]`. `light`/`dark` pins the startup mode; `system` and custom themes follow the desktop. At startup, unknown names warn and fall back to `system`; on live reload any diagnostic keeps the last good config. `--theme` overrides this for the startup mode and pins the mode across live reloads. |
| `zoom` | number 0.5–3.0 | `1.0` | Initial zoom of every new window. Runtime `:set zoom=` and `C-+`/`C--` still work. |
| `remote_images` | bool | `true` | Enables remote image fetching before the first image plan. Runtime `:set remoteimages=on|off` still works. |
| `wrap` | bool | `false` | Initial code-block soft wrap for every new window. Runtime `:set wrap`/`nowrap`/`wrap!` still works. |
| `markdown_only` | bool | `true` | Accept only documents whose file name ends in `.md`, `.markdown` or `.txt` (case-insensitive) for CLI opens, links, `:e`/`:win`/`:tabnew` and IPC `OPEN`. Set `false` to open any regular file, as before. |

The config is watched live after startup. Runtime `:set` changes are not written back to the file; a reload overrides a runtime setting only when the file's value for that key changed, so unchanged keys keep their runtime state.

### `[layout]`

Page wrapper geometry in CSS px (applied at startup and live reload; the window's default size is unchanged):

| Key | Range | Default | Meaning |
|---|---|---|---|
| `max_width_px` | 200–16 384 | 980 | Maximum content wrapper width (the article is centred). |
| `min_width_px` | 64–16 384 | 200 | Minimum wrapper width; must be ≤ `max_width_px`. |
| `padding_px` | 0–4 096 | 45 | Horizontal wrapper padding when the window is wider than `narrow_max_width_px`. |
| `padding_narrow_px` | 0–4 096 | 15 | Horizontal wrapper padding at or below `narrow_max_width_px`. |
| `narrow_max_width_px` | 0–16 384 | 767 | Window width threshold (CSS px) for the narrow padding. |

### `[fonts]`

Each key is an ordered single-line array of installed font **family names** resolved through fontconfig:

```toml
[fonts]
body  = ["Segoe UI", "Noto Sans", "Helvetica", "Arial", "sans-serif"]
mono  = ["SFMono-Regular", "SF Mono", "Menlo", "Consolas", "Liberation Mono", "monospace"]
emoji = ["Apple Color Emoji", "Segoe UI Emoji", "Noto Color Emoji", "emoji"]
math  = ["NewComputerModern Math", "Latin Modern Math", "STIX Two Math", "math"]
```

- Up to 16 families per role, each up to 128 bytes. Only installed family names are allowed — no file paths, no font sizes, and no `svg` role.
- Omitted or empty roles use the built-in stacks shown above.
- If fontconfig substitutes a family outside the configured list, `mdr` still renders with the substitute and logs a startup warning naming the role and resolved family. Missing families do not abort startup.

### `[keymap]`

Normal-mode mappings, written as TOML string keys and values using Vim key notation:

```toml
[keymap]
"J" = "5j"                 # a normal-mode key sequence feeding 5j
"<C-d>" = "<C-f>"          # Ctrl-D becomes page down
"<Space>t" = "<Nop>"       # disable the leader-t theme cycle
```

- The left-hand side (key) is 1–4 keys; the right-hand side (value) is 0–32 keys. `""` or `<Nop>` as the right-hand side does nothing.
- Key notation: printable text (including a raw space for Space) and `<Esc>`, `<CR>`/`<Enter>`, `<BS>`/`<Backspace>`, `<Tab>`, `<Space>`, `<leader>` (Space), `<lt>` (a literal `<`), and `<C-x>` (Ctrl + one character); names are case-insensitive. A bare `<` always starts a key name — use `<lt>` for `<`.
- A mapping's lhs cannot start with a plain count digit. The mapping table is prefix-free (no lhs may be a prefix of another), holds at most 64 mappings, and duplicate lhs keys warn and replace the earlier right-hand side (last wins). A prefix conflict or a full table is logged and rejected.
- Generated keys run through the input state machine in order, so a right-hand side may open the command line (`:set bg=dark<CR>`) or enter another mode. They are **not** re-mapped (`noremap` semantics), and a count typed before the lhs carries into them.
- An lhs that dead-ends replays through the built-ins, so a mapping cannot shadow `gg`, `<Space>t`, or another built-in sequence.

### Named custom themes (`[themes.<name>]`)

Define a palette under `[themes.<name>.light]` and/or `[themes.<name>.dark]`, with optional `.syntax` and `.diagram` sub-tables, and select it with the root `theme` key:

```toml
theme = "solar"

[themes.solar.light]
bg_default = "#fdf6e3"
fg_default = "#657b83"
fg_accent  = "#268bd2"

[themes.solar.light.syntax]
keyword = "#859900"
string  = "#2aa198"

[themes.solar.light.diagram]
node_fill = "#eee8d5"
edge      = "#586e75"

[themes.solar.dark]
bg_default = "#002b36"
fg_default = "#839496"
```

**Names:** `[A-Za-z0-9_-]{1,32}`; at most 8 themes per file. `system`, `light`, and `dark` are reserved and cannot be defined. Invalid or excess names are diagnosed and skipped.

**Token sections** (all 116 `Paint` slots are overridable):

- Root table (`[themes.<name>.light]` / `.dark`): 24 keys — the 20 github-markdown-css UI colours plus 4 checkbox controls:
  `bg_attention_muted`, `bg_default`, `bg_muted`, `bg_neutral_muted`, `border_accent_emphasis`, `border_attention_emphasis`, `border_danger_emphasis`, `border_default`, `border_done_emphasis`, `border_muted`, `border_neutral_muted`, `border_success_emphasis`, `fg_accent`, `fg_attention`, `fg_danger`, `fg_default`, `fg_done`, `fg_muted`, `fg_success`, `focus_outline`, `control_border`, `control_fill`, `control_accent`, `control_check`.
- `.syntax` (`[themes.<name>.<variant>.syntax]`): 30 prettylights syntax tokens:
  `brackethighlighter_angle`, `brackethighlighter_unmatched`, `carriage_return_bg`, `carriage_return_text`, `comment`, `constant`, `constant_other_reference_link`, `entity`, `entity_tag`, `invalid_illegal_bg`, `invalid_illegal_text`, `keyword`, `markup_bold`, `markup_changed_bg`, `markup_changed_text`, `markup_deleted_bg`, `markup_deleted_text`, `markup_heading`, `markup_ignored_bg`, `markup_ignored_text`, `markup_inserted_bg`, `markup_inserted_text`, `markup_italic`, `markup_list`, `meta_diff_range`, `storage_modifier_import`, `string`, `string_regexp`, `sublimelinter_gutter_mark`, `variable`.
- `.diagram` (`[themes.<name>.<variant>.diagram]`): 62 Mermaid diagram tokens, with the `diagram_` prefix omitted in config keys:
  `node_fill`, `node_stroke`, `edge`, `text`, `edge_label_bg`, `cluster_fill`, `cluster_stroke`, `sequence_actor_fill`, `sequence_actor_stroke`, `sequence_actor_text`, `sequence_lifeline`, `sequence_signal`, `sequence_signal_text`, `sequence_label_fill`, `sequence_label_stroke`, `sequence_label_text`, `sequence_loop_line`, `sequence_note_fill`, `sequence_note_stroke`, `sequence_note_text`, `sequence_activation_fill`, `sequence_activation_stroke`, `sequence_number_fill`, `sequence_number_text`, `pie_stroke`, `pie_outer_stroke`, `pie_title`, `pie_slice_text`, `pie_legend_text`, `pie1`…`pie12`, `class_text`, `er_row_even`, `er_row_odd`, `gantt_section0`…`gantt_section3`, `gantt_exclude`, `gantt_grid`, `gantt_text_inside`, `gantt_text_strong`, `gantt_text_outside`, `gantt_text_title`, `gantt_task_fill`, `gantt_task_stroke`, `gantt_active_fill`, `gantt_active_stroke`, `gantt_done_fill`, `gantt_done_stroke`, `gantt_crit_fill`, `gantt_crit_stroke`.

A token key used in the wrong table (for example `keyword` directly in the root table or `bg_default` in `.syntax`) is diagnosed as an unknown key and skipped.

**Colour format:** strict `#rrggbb` or `#rrggbbaa` (hex digits case-insensitive). Values are straight sRGB with straight alpha (alpha is the last byte; omitted means opaque). `#rgb` shorthand, named colours, and out-of-range/invalid values are rejected with a diagnostic and the token keeps its inherited value.

**Inheritance and variant mirroring:**

- Omitted tokens inherit the built-in GitHub scheme for that variant (`light` from the built-in light palette, `dark` from the built-in dark palette); a partial override never produces blank or half-painted colours.
- Each variant can carry up to 256 overrides; redefining the same token warns and the later value wins.
- A missing variant mirrors the other variant's overrides, applied to its **own** built-in scheme. For example, if only `.light` is defined, the dark palette is the built-in dark scheme with the same overrides applied (not a copy of the light palette).

**Mode interaction and selection:**

- One `theme` name selects one `(light, dark)` palette pair shared by every window. A custom theme does not add new `:set bg=` values: `:set bg=dark|light|system` and `<leader>t` (system → dark → light → system) still switch which variant of the configured pair is drawn, following the desktop in `system` mode.
- At startup, `theme = "light"` or `"dark"` pins the mode; `theme = "system"` and custom themes start in `system` mode (follow the desktop). `--theme system|light|dark` on the command line overrides only this startup mode choice, not the palette defined by the config, and keeps pinning the mode across live reloads.
- A live reload re-syncs the palette pair and updates the mode when `theme` changed (unless `--theme` was given); unchanged keys keep any runtime `:set bg=` choice.
- There is no runtime palette/theme switch beyond the `bg` mode axis (live config reload can change the configured pair), and no separate background key.
- Search, hint, selection, scrollbar, and tab-underline colours pinned in DESIGN §17 stay fixed and are not overridable token keys.

## Precedence and runtime overrides

The config path follows `MDR_CONFIG` > `$XDG_CONFIG_HOME/mdr/config.toml` >
`$HOME/.config/mdr/config.toml`; an explicit `MDR_CONFIG` path is never auto-created.

1. Command-line `--theme` wins for the startup theme mode and also pins the mode across live reloads (it does not change a custom theme's palette or the config's other options).
2. Config file values apply at windowed startup (`--daemon` included) and on live reload of the watched file; headless runs ignore the file.
3. Built-in defaults fill every omitted or invalid value.
4. Runtime commands remain available: `:set bg=dark|light|system`, `:set zoom=1.25`, `:set remoteimages=on|off`, `:set wrap` / `nowrap` / `wrap!`. They are process/window state and are not persisted to the config file; a live reload preserves them for keys whose config value did not change.

## Generated snapshot

`mdr --write-config` writes a complete snapshot. Its non-theme part (the theme tables follow, with all 116 tokens for `.light` and `.dark` under `[themes.default.light]`/`.dark` and their `.syntax`/`.diagram` sub-tables) looks like:

```toml
# mdr configuration (DESIGN §9, ADR-095), generated by `mdr --write-config`.
# This is a full snapshot of the active defaults: every option, the built-in
# GitHub light/dark palettes (116 tokens each) and the default font stacks.
# Edit values: a running windowed mdr applies them live; `mdr --write-config --force` regenerates this file.

theme = "default"
zoom = 1.0
remote_images = true
wrap = false
markdown_only = true

[layout]
max_width_px = 980
padding_px = 45
padding_narrow_px = 15
narrow_max_width_px = 767
min_width_px = 200

[fonts]
body = ["Segoe UI", "Noto Sans", "Helvetica", "Arial", "sans-serif"]
mono = ["SFMono-Regular", "SF Mono", "Menlo", "Consolas", "Liberation Mono", "monospace"]
emoji = ["Apple Color Emoji", "Segoe UI Emoji", "Noto Color Emoji", "emoji"]
math = ["NewComputerModern Math", "Latin Modern Math", "STIX Two Math", "math"]

[keymap]
# Examples (uncomment to use; the left side is a normal-mode key sequence):
# "J" = "5j"
# "<C-d>" = "<C-f>"
# "<Space>t" = "<Nop>"

[themes.default.light]
bg_default = "#ffffff"
# ...every root token...
```

The real generated file is ≈ 7.5 KiB and includes every token value for both variants (the complete token name lists are in the section above).

## Environment variables

| Variable | Purpose |
|---|---|
| `MDR_CONFIG` | Explicit config.toml path (non-empty absolute); wins over XDG/HOME and skips auto-generation. |
| `XDG_CONFIG_HOME` / `HOME` | Locate `mdr/config.toml`: `$XDG_CONFIG_HOME/mdr/config.toml` when absolute, else `$HOME/.config/mdr/config.toml`. |
| `MDR_GRAMMAR_PATH` | Colon-separated grammar roots, searched first. |
| `MDR_GRAMMAR_DIR` | Grammar root injected by the Nix package/dev shell (searched last). |
| `XDG_DATA_HOME` / `HOME` | Used to locate `mdr/grammars` under the data directory. |
| `XDG_CACHE_HOME` / `HOME` | Used to locate `mdr/img` for the remote-image disk cache. |
| `XDG_RUNTIME_DIR` | Runtime socket directory (`mdr.sock`); fallback is `/tmp/mdr-$UID.sock`. |
| `MDR_SVG_FONT` | Face lunasvg uses for SVG text; falls back to the body face. |
| `MDR_TRACE=1` | Print one `trace:` line per shown version with per-stage timings. |
| `MDR_LAVAPIPE_ICD` | Software Vulkan ICD used by the golden runner. |
| `FONTCONFIG_FILE` | Pinned font set in the dev shell/tests. |

## Command-line options and headless config skip

```text
usage: mdr [--theme system|light|dark] [--] <file.md>
       mdr --daemon [--theme system|light|dark]
       mdr --version
       mdr --write-config [--force]
       mdr --first-frame-and-exit [--theme system|light|dark] [--] <file.md>
       mdr --render-png <out.png> --width <css px> [--scale <ratio>] [--theme light|dark] [--] <file.md>
```

- `--write-config [--force]` handles the config file and exits without starting a window/GPU/IPC.
- `--render-png` and `--first-frame-and-exit` always run standalone and skip the config file entirely, so their output depends only on flags and built-in defaults (goldens stay hermetic).
- `--theme` overrides the config's startup theme mode for windowed/`--daemon` runs (and pins it across live reloads); `--render-png` still uses its light default unless `--theme` is passed.
- Changing `MDR_CONFIG` to another path takes effect on the next launch: the new process's identity differs and replaces the running instance.

## Grammar discovery

Syntax highlighting loads tree-sitter grammars lazily from the first configured root that contains them, in this order:

1. `$MDR_GRAMMAR_PATH` entries
2. `$XDG_DATA_HOME/mdr/grammars` (or `$HOME/.local/share/mdr/grammars`)
3. `$MDR_GRAMMAR_DIR`

Recognized layouts:

- `<root>/<lang>/parser` with `<root>/<lang>/queries/highlights.scm` (dev shell / Nix grammar packages)
- `<root>/<lang>.so` or `<root>/libtree-sitter-<lang>.so` with `<root>/queries/<lang>/highlights.scm`

A missing grammar is silent: code blocks render in plain monospace. Grammars are never loaded from paths relative to a document.

## Remote image cache

Fetched remote images are stored under `$XDG_CACHE_HOME/mdr/img` (or `$HOME/.cache/mdr/img`), keyed by a 64-bit hash of the absolute URL, with a 512 MiB / 16 384-file LRU pruned by mtime. Entries store `ETag` / `Last-Modified` validators for conditional revalidation. `:set remoteimages=off` disables fetching and shows placeholders instead.
