# Keybindings

`mdr` uses a pure, prefix-free Vim key state machine. There are no key timeouts; a pending sequence waits for the next key.

## Normal mode

| Keys | Action |
|---|---|
| `j` / `k`, `C-e` / `C-y` | Scroll one line (with count) |
| `C-d` / `C-u` | Half page down / up |
| `C-f` / `C-b` | Page down / up |
| `gg` / `G` / `{n}%` | Top / bottom / percentage |
| `{` / `}` | Previous / next block |
| `[[` / `]]` | Previous / next heading |
| `/` / `?` | Search forward / backward (incremental smart-case) |
| `n` / `N` | Next / previous match |
| `f` / `F` / `yf` | Hint: activate / activate in new tab / yank target |
| `v` | Enter caret mode at first visible word |
| `gt` / `gT` / `{n}gt` | Next / previous / numbered tab |
| `gO` | Outline overlay (`j`/`k` move; typing or `/` starts fuzzy filtering; `C-n`/`C-p` or `C-j`/`C-k` move; Enter jumps; Esc leaves typing, then closes) |
| `C-o` / `C-i` | Jumplist back / forward |
| `m{a-z}` / `'{a-z}` | Set / jump to a lowercase mark |
| `za` | Toggle `<details>` at caret or containing viewport top |
| `C-+` / `C-=` / `C--` / `C-0` | Zoom in / out / reset |
| `r` | Reload from disk |
| `q` | Close the current view |
| `Esc` | Clear highlights / leave mode / cancel prefix or count |
| `<leader>t` (`Space t`) | Cycle theme: system → dark → light → system |

`Space` is the leader, so it does not page.

## Caret mode

Entered with `v` from normal mode.

| Keys | Action |
|---|---|
| `h` `j` `k` `l` | Move caret left / down / up / right over rendered text |
| `w` `b` `e` | Word motions |
| `W` `B` `E` | WORD motions |
| `0` `^` `$` | Line start / first non-blank / line end |
| `gg` `G` | Document top / bottom |
| `{` `}` | Previous / next block |
| `zz` / `zt` / `zb` | Position caret line at center / top / bottom |
| `v` | Start charwise visual selection |
| `V` | Start linewise visual selection |
| `Esc` | Return to normal mode |

Caret stops are glyph clusters. `j`/`k` move to the nearest line below/above at the wanted screen x. Wide containers scroll to show the caret; live edits carry the caret.

## Visual mode

| Keys | Action |
|---|---|
| `o` | Swap selection ends |
| `y` | Yank rendered text of the selection |
| `Y` | Yank Markdown source lines behind the selection |
| `v` / `V` | Switch between charwise and linewise visual |
| `Esc` | Leave visual → caret → normal |

A linewise `V` selection widens an end inside a table cell to the whole row. `V` + `y` adds no trailing newline.

## Hint mode

Entered with `f`, `F`, or `yf`. Labels use the Vimium alphabet (`fjdkslaghrueiwoqp`). Typing narrows labels; a unique match activates; a key no label starts leaves hint mode.

Targets include:

- Links, anchors, footnote references and back-links
- Code blocks (copy the code text)
- Standalone images (open source with desktop handler, or `yf` copies href)
- Images inside links target the link
- Mermaid diagrams (enter pan/zoom mode)
- Wide tables and code blocks (enter h-scroll mode)

Checkboxes are read-only and not hint targets.

## H-scroll mode

For wide tables and code blocks:

| Keys | Action |
|---|---|
| `h` / `l` | Scroll 40 px left / right |
| `0` / `$` | Scroll to start / end (animated) |
| `Esc` | Leave mode |

## Pan/zoom mode

For a Mermaid diagram viewport:

| Keys | Action |
|---|---|
| `h` `j` `k` `l` | Pan 40 CSS px |
| `+` / `=` | Zoom in to next Chrome zoom level |
| `-` | Zoom out |
| `0` | Reset zoom to 1× and top-left |
| `Esc` | Leave mode, keeping the current transform |

The status line shows `-- PAN -- NN% hjkl pan, + - zoom, 0 reset, Esc leaves`. Pan/zoom state follows a diagram across layouts by its top-level memo key and drops with a note if the diagram disappears.

## Outline (`gO`)

- Opens in navigation: `j` / `k` move down / up; `C-n` / `C-j` move down and `C-p` / `C-k` move up in both states
- Typing any printable character other than `j` / `k` starts the fuzzy filter (case-insensitive subsequence) with that character
- `/` starts filter typing without adding a character, so a filter can begin with `j` or `k`
- While filter typing, all printable characters including `j` / `k` narrow the filter; `Backspace` edits it
- `Esc` returns to navigation with the filter kept; `Esc` in navigation closes; a layout change also closes it
- `Enter` jumps to the selected heading
- The status line shows `-- OUTLINE -- {filter}`

## Buffer list (`:ls`)

`:ls` opens a navigable buffer list in the message rows, with the same keys as `gO`:

- Opens in navigation with the first matching row selected: `j` / `k` move down / up; `C-n` / `C-j` move down and `C-p` / `C-k` move up in both states
- Typing any printable character other than `j` / `k` starts the fuzzy filter (case-insensitive subsequence over the buffer number and displayed name) with that character
- `/` starts filter typing without adding a character, so a filter can begin with `j` or `k`
- While filter typing, all printable characters including `j` / `k` narrow the filter; `Backspace` edits it
- `Esc` returns to navigation with the filter kept; `Esc` in navigation closes
- `Enter` switches to the selected buffer (like `:b`)
- The status line shows `-- BUFFERS -- {filter}`
- A buffer-table change (`:bd`, an open, an unload) closes the list; `:marks` stays a static overlay dismissed by any key

## Marks and jumplist

- Marks are per view and anchored like jumps.
- `m{a-z}` sets the mark at the viewport's top.
- `'{a-z}` jumps within the same document; a missing mark reports `E20`.
- `:marks` lists marks in the message rows.
- The jumplist is Vim's default model per view: a jump after `C-o` appends and keeps entries ahead; equal earlier entries are dropped; capacity is 100 entries.

## Command line

| Command | Action |
|---|---|
| `:e [path]` | Open path relative to current document; without a path, reload |
| `:tabnew {path}` | New tab (with path or current document) |
| `:win {path}` | New OS window (with path or current document) |
| `:b {n\|name}` | Switch buffer |
| `:bd [n\|name]` / `:bdelete` | Delete the current buffer, or buffer `n` / matching `name`; tabs showing it close while at least one tab remains |
| `:bn` / `:bp` | Next / previous buffer |
| `:ls` | Open the navigable buffer list (same keys as `gO`; `Enter` switches, `Esc` closes) |
| `:marks` | List marks |
| `:q` / `:qa` | Close view / quit process |
| `:reload` | Reload from disk |
| `:set bg=dark\|light\|system` | Theme mode (picks the light/dark variant of the configured theme) |
| `:set remoteimages=on\|off` | Enable/disable remote image fetching |
| `:set wrap` / `nowrap` / `wrap!` | Toggle code-block soft wrap |
| `:set zoom=1.25` | Page zoom factor |

The config file's `[keymap]` table can also define normal-mode mappings (Vim key notation); see [Configuration](Configuration).
