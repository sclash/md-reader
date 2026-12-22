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

`:set wrap` soft-wraps code blocks only. It has no effect on prose paragraphs (which already wrap). Toggle it with `:set wrap`, `:set nowrap`, or `:set wrap!`; the setting is per window and starts from config `set wrap`.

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

## Headless render fails

- `--width` must be 1–8192 CSS px and `--width × --scale` ≤ 8192 physical px.
- Height limit is 16 384 px; taller documents need tiling or a narrower/lower-scale render.
- `--scale` must be within 0.25–4.
- `--render-png` skips the config and uses light theme unless `--theme dark` is passed.

## Where to get more detail

- Full design and ADRs: [`docs/DESIGN.md`](../DESIGN.md)
- Complete limits: [`docs/DESIGN.md` §3](../DESIGN.md#3-limits-and-memory-model)
- Known differences: [Known Differences](Known-Differences)
- Development commands: [Development](Development)
