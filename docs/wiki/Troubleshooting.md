# Troubleshooting

## Code blocks have no syntax highlighting

Most common cause: `mdr` was launched without any grammar root configured.

Check the environment and paths:

```sh
echo "$MDR_GRAMMAR_DIR"
echo "$MDR_GRAMMAR_PATH"
ls ~/.local/share/mdr/grammars
```

Fix options:

- Run inside the dev shell: `nix develop --command zig build run -- file.md`
- Use the packaged binary, whose wrapper sets `MDR_GRAMMAR_DIR`: `nix build .#mdr && ./result/bin/mdr file.md`
- Or make grammars discoverable by a directly launched `zig-out/bin/mdr`:

```sh
mkdir -p ~/.local/share/mdr
ln -sfn "$(nix develop --command sh -c 'echo $MDR_GRAMMAR_DIR')" ~/.local/share/mdr/grammars
```

- Or set `MDR_GRAMMAR_DIR=/path/to/grammars` explicitly.

If an older mdr instance is already running, `mdr file.md` hands the file to that instance. If that instance was started without grammars, close it (`:qa` or kill it) and restart.

A language missing from the grammar set also renders plain monospace by design. The Nix package ships 13 languages: `zig`, `c`, `rust`, `python`, `javascript`, `typescript`, `bash`, `json`, `yaml`, `toml`, `lua`, `go`, `diff`.

## The notebook `.ipynb` opens as raw JSON

`mdr` renders Markdown, not Jupyter notebook JSON. Convert a notebook to Markdown first (for example with a code-cell-to-`python`-fence conversion), or open the `.ipynb` in a notebook viewer. If your conversion uses `ipython3` fence labels, relabel them as `python` (mdr aliases `py` and `python3`).

## `:set wrap` does nothing visible

`:set wrap` soft-wraps code blocks only. It has no effect on prose paragraphs (which already wrap). Toggle it with `:set wrap`, `:set nowrap`, or `:set wrap!`; the setting is per window and starts from the root config key `wrap = true`.

## A document shows `[layout failed]` or `[deleted]`

- `[deleted]`: the file was removed on disk. `r` reloads when it exists again.
- `[layout failed]`: the last layout attempt failed; mdr keeps showing the last good render and retries when the document, width, scale, or relevant state changes. Check stderr logs for the failing error.

## Remote images do not load

- Check `:set remoteimages` (fetching is on by default).
- Network errors, timeouts, and non-200 responses show the missing placeholder. If a cached copy exists, network/timeout errors fall back to it.
- The cache lives at `$XDG_CACHE_HOME/mdr/img` (or `~/.cache/mdr/img`), capped at 512 MiB / 16 384 files.
- Cached images with `ETag`/`Last-Modified` revalidate with conditional GETs; changed images replace the cache entry.

## A local or root-relative image is missing

- Relative paths resolve against the document's directory.
- `/images/x.png` resolves against the nearest enclosing git repository root (`.git`), or `/` outside a repository.
- `file:` URLs are filesystem-absolute or document-relative; other hosts are refused.
- WebP/AVIF show `undecodable`; missing files show `missing`. Use the image's hint to see the reason on the status line.

## Mermaid shows source instead of a diagram

Either the type is unsupported, the input has a parse error/unsupported statement, or a limit was hit (for example 1 024 nodes, 2 048 edges, 64 clusters, 256 gantt tasks, or 32 rendered diagrams per document). Put the caret in the source block: the status line says whether the type is unsupported or the diagram could not be drawn.

## Links do not open

- Link following is explicit: use `f`/`F` (or a hint), not a click.
- Only `http:`, `https:`, `mailto:`, and safe local files go to `xdg-open`. Other schemes, `//host/x` references, directories, and runnable files (any exec bit or `.desktop`) are refused with a message.
- `xdg-open` must be on `PATH` when mdr starts.

## Copy (`y`) gives unexpected text

- `y` copies rendered text like Chrome's `selection.toString()`, omitting generated footnote brackets and list markers; a reserved image's alt text is copied in place of its placeholder; math contributes nothing.
- `Y` copies the Markdown source lines of touched leaf blocks.
- Yanks over 32 MiB fail with a message instead of truncating.

## Neovim plugin cannot connect

- The socket is `$XDG_RUNTIME_DIR/mdr.sock` (fallback `/tmp/mdr-$UID.sock`).
- The plugin starts `mdr --daemon` once if no instance listens; ensure `mdr` is on `PATH` or set `cmd` in `require("mdr").setup{ cmd = ... }`.
- A buffer without a file on disk has no path to open; write it first.
- `:MdrToggleSync` pauses/resumes streaming.

## Config problems, legacy `mdr/config`, or regenerating defaults

- The config file is `$XDG_CONFIG_HOME/mdr/config.toml` (or `~/.config/mdr/config.toml`). The old `mdr/config` Vim-line file is never read; if it sits beside a missing `config.toml`, startup logs a one-line deprecation notice and generates `config.toml`.
- A missing implicit `config.toml` is auto-created only once the launch becomes the instance (a launch that hands off to a running instance never writes it). `mdr --write-config` writes the full default snapshot; it refuses (exit 1) if the file exists. `mdr --write-config --force` replaces it atomically (a running instance reloads it live if the path is watched). Combine `--write-config` with no other argument except `--force` (otherwise exit 2).
- Config warnings are logged as `path:line: problem` (first 8, then a count). At startup valid entries still apply while bad lines are skipped; fix or delete the offending line. On **live reload** the policy is stricter: any diagnostic at all (including one unknown key or bad line) keeps the last good config and applies nothing until the file is fixed and saved again. An unreadable file or one over 64 KiB is ignored wholesale (last good config kept on reload).
- At startup, an unknown `theme = "name"` warns and falls back to `system`; on live reload any diagnostic keeps the last good config. Check the theme name matches a `[themes.<name>.light|dark]` table and is not a reserved system/light/dark name.
- Headless `--render-png` and `--first-frame-and-exit` skip the config file entirely, so config edits have no effect there; this is intentional so renders stay reproducible.
- A running windowed or `--daemon` instance **reloads the config live** when the file is saved (including through a symlink: the resolved target's directory is watched; creating/recreating the config as a symlink is picked up immediately, while a regular-file create waits for the save to close; `/nix/store/` paths are immutable and not watched). A live `theme` change re-resolves `<picture>`/theme-conditional image sources for the new scheme. Invalid edits keep the last good config; `:set` runtime values stay for keys the file did not change. Changing `MDR_CONFIG` to another path or rebuilding `mdr` takes effect on the next launch (the new process replaces the stale instance, below).

## Stale-instance replacement (after updating mdr or its config)

A running instance identifies itself in `mdr.lock` by app version, executable identity (inode, mtime, size), the effective config path and a byte-level fingerprint of the config file. When a new `mdr file.md` or `mdr --daemon` starts with a different identity — a rebuilt or updated binary, a different `MDR_CONFIG`, or config bytes that changed (even whitespace or a comment) — it replaces the old instance instead of handing off **only if its own config is clean** (the file was read and parsed with zero diagnostics and was not implicitly missing):

- If the newcomer's config is missing, unreadable, or reports any diagnostic (including an explicit missing `MDR_CONFIG`), it is not clean: it never replaces the running instance. It logs and hands the request over instead (no `QUIT`, lock unchanged), so a config typo or a deleted config cannot close the running instance's windows or reset its last good config. The implicit missing file is not generated by a handed-off launch; it is generated only after a launch actually becomes the instance.
- A clean newcomer sends `QUIT` over the existing socket; the old instance quits like `:qa`, so **its windows and tabs close** and the file opens in the new instance.
- If the old instance does not exit within about 2 seconds, the new process sends `SIGTERM` to the same-user peer pid it saw via `SO_PEERCRED` and waits 0.5 seconds more; if the lock is still held it logs a warning and hands the request to the old instance as a last resort. Instances from before this feature have no identity record and are treated as stale. Because the pid is snapshotted at connect time, a recycled pid of another same-user process could in principle be signalled in that window; the same-user check and fallback bound this best-effort path.
- The Neovim plugin notices a replaced daemon, reconnects quietly without spawning a duplicate and resends the current buffer. `:MdrQuit` and exiting Neovim never reconnect or spawn.

You can always end an instance explicitly with `:qa` or `:MdrQuit`.

## Custom fonts are substituted or look wrong

- `[fonts]` takes installed fontconfig family names only (no file paths, no sizes, no `svg` role). Check the family is installed (`fc-list | grep "Family Name"`).
- Fontconfig may substitute a missing face: `mdr` still renders with the substitute and logs `font: fontconfig resolved '…', which is not in the configured font family stack` at startup. Include the resolved family or a generic fallback in the list.

## Headless render fails

- `--width` must be 1–8192 CSS px and `--width × --scale` ≤ 8192 physical px.
- Height limit is 16 384 px; taller documents need tiling or a narrower/lower-scale render.
- `--scale` must be within 0.25–4.
- `--render-png` and `--first-frame-and-exit` skip the config; `--render-png` uses the light theme unless `--theme dark` is passed.

## Where to get more detail

- Full design and ADRs: [`docs/DESIGN.md`](../DESIGN.md)
- Configuration schema and themes: [Configuration](Configuration)
- Complete limits: [`docs/DESIGN.md` §3](../DESIGN.md#3-limits-and-memory-model)
- Known differences: [Known Differences](Known-Differences)
- Development commands: [Development](Development)
