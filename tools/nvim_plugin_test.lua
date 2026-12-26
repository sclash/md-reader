---@diagnostic disable: undefined-global
-- Driven by tools/nvim_plugin_test.zig: `nvim --headless --clean -l` this file with the documents'
-- paths. The Zig side serves the IPC socket and checks what arrives. Autocommands are fired by
-- hand: a script run with `-l` never reaches the main loop that would fire TextChanged itself.
local path = assert(arg[1], "usage: nvim -l nvim_plugin_test.lua <doc.md> <doc2.md>")
local path2 = assert(arg[2], "usage: nvim -l nvim_plugin_test.lua <doc.md> <doc2.md>")
vim.opt.rtp:prepend(vim.fn.getcwd() .. "/editors/nvim")
local mdr = require("mdr")

-- A marker script: every spawn of `cmd` appends its arguments to spawned.log. `:MdrQuit` before
-- any connection must not run it; showing/writing a Markdown buffer runs the `--daemon` check.
local dir = vim.fn.fnamemodify(path, ":h")
local spawned_log = dir .. "/spawned.log"
local marker = dir .. "/spawn-marker.sh"
vim.fn.writefile({
  "#!/bin/sh",
  "printf '%s\\n' \"$*\" >> " .. vim.fn.shellescape(spawned_log),
}, marker)
vim.fn.setfperm(marker, "rwxr-xr-x")

local function spawn_log_lines()
  if vim.fn.filereadable(spawned_log) == 0 then
    return nil
  end
  return vim.fn.readfile(spawned_log)
end

local function spawn_log_has(needle)
  local lines = spawn_log_lines()
  if not lines then
    return false
  end
  for _, line in ipairs(lines) do
    if line:find(needle, 1, true) then
      return true
    end
  end
  return false
end

mdr.setup({ auto = true, cmd = marker })

vim.cmd("MdrQuit") -- no pipe yet: connects without spawning, HELLO + QUIT
vim.wait(100)
local lines_after_quit = spawn_log_lines()
if lines_after_quit then
  error("the plugin spawned mdr on :MdrQuit: " .. table.concat(lines_after_quit, " | "))
end

-- Entering a Markdown file fires one BufEnter deterministically (ftdetect may run during `:edit`).
local function enter_markdown(path)
  local saved = vim.o.eventignore
  vim.o.eventignore = "BufEnter"
  vim.cmd.edit(vim.fn.fnameescape(path))
  vim.o.eventignore = saved
  vim.bo.filetype = "markdown"
  vim.api.nvim_exec_autocmds("BufEnter", { buffer = 0 })
  vim.wait(200)
end

enter_markdown(path) -- BufEnter: connect, then OPEN + CURSOR(1)

local function change(lines)
  vim.api.nvim_buf_set_lines(0, -1, -1, true, lines)
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = 0 })
end
change({ "added A" }) -- sent at once
change({ "added B" }) -- within throttle_ms: one trailing send with both lines
vim.wait(100)
vim.api.nvim_win_set_cursor(0, { 4, 2 })
vim.api.nvim_exec_autocmds("CursorMoved", { buffer = 0 })
vim.wait(100)
vim.cmd.write() -- BufWritePost: the final BUFFER, equal to the file just written
vim.wait(100)
if not vim.wait(1000, function() return spawn_log_has("--daemon") end) then
  local lines = spawn_log_lines()
  error("the plugin never ran the `--daemon` check: spawned.log = "
    .. (lines and table.concat(lines, " | ") or "missing"))
end

vim.cmd("MdrClose") -- BDELETE: delete the buffer in mdr like :bd
vim.wait(100)

enter_markdown(path2) -- BufEnter: attach doc2
change({ "changed" }) -- BUFFER doc2 (the server forwards CLOSE only for a streamed path)
vim.wait(100)
local doc2 = vim.api.nvim_get_current_buf()
vim.cmd.enew() -- the last buffer can't be unloaded
vim.cmd("bunload! " .. doc2) -- implicit CLOSE: mdr goes back to the file
vim.wait(100)

vim.cmd("MdrQuit") -- connected pipe: QUIT
vim.wait(100)
vim.cmd.qall({ bang = true })
