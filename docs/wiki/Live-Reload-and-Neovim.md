# Live Reload and Neovim

## File watching

When a file is saved on disk, inotify wakes the running instance. The changed document is re-parsed (incrementally when safe) and laid out, reusing unchanged top-level blocks through memo keys. Unchanged code blocks also hit the highlighting span cache. The previous render stays visible while a new layout runs.

Local image saves/deletes are watched for the first 32 local images of the shown plan; a save drops the decoded bitmap and GPU texture and re-decodes the image.

`MDR_TRACE=1` prints one `trace:` line per shown version with per-stage timings.

## Single instance and IPC

- Default runtime socket: `$XDG_RUNTIME_DIR/mdr.sock` (fallback `/tmp/mdr-$UID.sock`).
- Socket mode is 0600; peers are checked with `SO_PEERCRED`; the lock file is opened with `O_NOFOLLOW` and must be the user's own regular file.
- `mdr file.md` hands the file to a running instance and exits. If no socket can be used, a window still opens standalone.
- `mdr --daemon` starts a hidden instance with no window; the first file opens it. Closing the last window of a daemon hides it, keeping documents loaded and the socket alive; `:qa` ends the process.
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

### Cursor sync

Cursor motions send the buffer path and 0-based line/column. The mdr side maps the source line to the rendered view and scrolls/follows it. Opening from the plugin uses OPEN routing: if a tab already shows the file, that window is raised; otherwise the active tab of the last focused window shows it.

### Testing the plugin

```sh
zig build nvim-test   # headless nvim against the real IPC server
```
