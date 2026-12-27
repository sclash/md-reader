# Live Reload and Neovim

## File watching

When a file is saved on disk, inotify wakes the running instance. The changed document is re-parsed (incrementally when safe) and laid out, reusing unchanged top-level blocks through memo keys. Unchanged code blocks also hit the highlighting span cache. The previous render stays visible while a new layout runs.

Local image saves/deletes are watched for the first 32 local images of the shown plan; a save drops the decoded bitmap and GPU texture and re-decodes the image.

The config file is watched too (ADR-099): saving it reloads the running instance's theme, zoom, wrap, remote images, `[layout]`, `[keymap]`, named palettes and `[fonts]` without a restart. The effective config path's directory and, for a symlink, the resolved target's directory are watched; `/nix/store/` paths are immutable and not watched. Creating the config as a symlink is picked up immediately and watches its new target; a regular-file create waits for the save to close. Any parse diagnostic (or a missing/unreadable/oversized file) keeps the last good config instead of partially applying it; unchanged keys preserve runtime `:set` state. A theme change also re-resolves `<picture>`/theme-conditional images for the new scheme. A changed `[fonts]` list rebuilds the text system on the UI thread after workers close their FreeType faces, then re-lays documents out. `MDR_CONFIG` path changes and rebuilt binaries take effect on the next launch (stale-instance replacement below). See [Configuration](Configuration) for the full policy.

`MDR_TRACE=1` prints one `trace:` line per shown version with per-stage timings.

## Single instance and IPC

- Default runtime socket: `$XDG_RUNTIME_DIR/mdr.sock` (fallback `/tmp/mdr-$UID.sock`).
- Socket mode is 0600; peers are checked with `SO_PEERCRED`; the lock file is opened with `O_NOFOLLOW` and must be the user's own regular file.
- `mdr file.md` hands the file to a running instance and exits. If no socket can be used, a window still opens standalone.
- `mdr --daemon` starts a hidden instance with no window; the first file opens it. Closing the last window of a daemon hides it, keeping documents loaded and the socket alive; `:qa` ends the process.
- **Stale-instance replacement** (ADR-099): the lock file holds a fixed identity record — app version, executable inode/mtime/size, effective config path hash and a byte-level config fingerprint. A new process compares its identity with the running holder's. If they match it hands over as usual; if not (new binary, different `MDR_CONFIG`, or changed config bytes including whitespace/comments), only a launch whose own config is clean (read with zero diagnostics, not implicitly missing) sends `QUIT` over IPC v2 and waits up to 2 s for the old instance to exit (closing its windows/tabs). A launch with a missing or diagnosed config is not clean and hands off instead (no `QUIT`, lock unchanged), keeping the running instance's last good config; an implicit missing config is generated only after a launch becomes the instance. If the old instance ignores `QUIT`, the newcomer sends `SIGTERM` to the same-user peer pid from `SO_PEERCRED` and waits 0.5 s more; if the lock is still held it warns and falls back to a hand-off. Pre-ADR-099 instances have no identity record and count as stale; the pid-reuse caveat is documented in [Troubleshooting](Troubleshooting).
- Frames are length-capped (`ipc_frame_bytes_max`), paths must be absolute UTF-8, and a full request ring returns a busy error.

## Neovim plugin (`mdr.nvim`)

The Lua plugin lives in `editors/nvim/lua/mdr/init.lua`. It streams unsaved buffers and cursor position to a running mdr instance (or starts `mdr --daemon` if none is listening).

The plugin is published as the installable mirror [`sclash/md-reader.nvim`](https://github.com/sclash/md-reader.nvim). The canonical source is `editors/nvim/lua/mdr/init.lua` in this repository; the mirror is synced manually (no helper script).

### Installation

With lazy.nvim:

```lua
{
  "sclash/md-reader.nvim",
  main = "mdr",
  opts = { auto = true },
}
```

With Neovim 0.12+'s native package manager (`vim.pack`):

```lua
vim.pack.add({ "https://github.com/sclash/md-reader.nvim" })
require("mdr").setup({ auto = true })
```

Or with built-in packages:

```sh
git clone https://github.com/sclash/md-reader.nvim \
  ~/.local/share/nvim/site/pack/mdr/start/md-reader.nvim
```

### Setup

```lua
require("mdr").setup{
  auto = true,              -- show Markdown buffers on BufEnter
  throttle_ms = 16,         -- leading+trailing throttle for BUFFER/CURSOR frames
  cmd = "mdr",              -- executable used to start the daemon
  filetypes = { markdown = true },
  write_queue_bytes_max = 8 * 1024 * 1024,
  check_daemon_ms = 5000,   -- at most this often run `cmd --daemon` to replace a stale instance (0 disables)
}
```

With `auto = true`, entering a Markdown buffer shows it in mdr with an `OPEN` that does not steal focus from Neovim. Every buffer change sends a whole-buffer `BUFFER` frame; cursor motions send `CURSOR` frames with line/column. Both are throttled with a trailing edge so the last state always arrives. `:w` sends a final `BUFFER`. `:MdrClose` stops following the buffer and sends `BDELETE` (mdr deletes it like `:bd`); implicit `BufUnload`, `BufDelete` and client disconnect send `CLOSE` (mdr goes back to the file).

Without `auto`, only buffers explicitly attached with `:MdrOpen` are followed.

### Commands

| Command | Action |
|---|---|
| `:MdrOpen` | Show and follow the current buffer, raising mdr's window |
| `:MdrClose` | Stop following this buffer and delete it in mdr like `:bd` |
| `:MdrQuit` | Quit mdr like `:qa` (including a daemon); clears attachments and never starts mdr |
| `:MdrToggleSync` | Pause or resume all streaming |

The IPC wire protocol is v2 (strict): update the plugin and mdr together; an old plugin against a new mdr (or the reverse) reports the protocol-version error until both are updated.

A buffer without a file on disk yet has no path to open; write it first. If no mdr listens, the plugin starts `mdr --daemon` once and retries for up to 2 seconds. While disconnected, nothing queues: on reconnect the current buffer is sent whole again.

### Stale daemon replacement

While connected, showing a Markdown buffer or writing it runs `cmd --daemon` detached with null stdio at most once every `check_daemon_ms` (default 5000 ms); failures are ignored because the connection path reports real failures. This makes a rebuilt or updated `mdr` on `PATH` replace the stale daemon on the next buffer show/save. The replacement's `QUIT` drops the plugin's connection, and within a 5 s replacement window the plugin quietly reconnects without spawning (`allow_spawn = false`, retries 10 ms apart for about 3 s) and resends the current buffer. `:MdrQuit` and `VimLeavePre` clear the window so explicit quits and Neovim shutdown never reconnect or spawn; a user closing mdr is retried quietly and then given up on, with no error notification and no respawn. When the connection drops for good (an explicit `:qa`/`:MdrQuit`, a crash, or a replacement timeout), the plugin resets its spawn guard, so the next `<leader>mo` or buffer show starts a fresh daemon. Normal connects can supersede a quiet retry and duplicate connects coalesce.

### Cursor sync

Cursor motions send the buffer path and 0-based line/column. The mdr side maps the source line to the rendered view and scrolls/follows it. Opening from the plugin uses OPEN routing: if a tab already shows the file, that window is raised; otherwise the active tab of the last focused window shows it.

### Testing the plugin

```sh
zig build nvim-test   # headless nvim against the real IPC server, plus reconnect/no-spawn checks
```
