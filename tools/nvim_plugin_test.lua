---@diagnostic disable: undefined-global
-- Driven by tools/nvim_plugin_test.zig: `nvim --headless --clean -l` this file with the documents'
-- paths. The Zig side serves the IPC socket and checks what arrives. Autocommands are fired by
-- hand: a script run with `-l` never reaches the main loop that would fire TextChanged itself.
local path = assert(arg[1], "usage: nvim -l nvim_plugin_test.lua <doc.md> <doc2.md>")
local path2 = assert(arg[2], "usage: nvim -l nvim_plugin_test.lua <doc.md> <doc2.md>")
vim.opt.rtp:prepend(vim.fn.getcwd() .. "/editors/nvim")
local mdr = require("mdr")

-- A marker script: if the plugin ever spawns `cmd`, this file appears and the Zig side fails.
local dir = vim.fn.fnamemodify(path, ":h")
local spawned = dir .. "/spawned"
local marker = dir .. "/spawn-marker.sh"
vim.fn.writefile({ "#!/bin/sh", "touch " .. vim.fn.shellescape(spawned) }, marker)
vim.fn.setfperm(marker, "rwxr-xr-x")

mdr.setup({ auto = true, cmd = marker })

vim.cmd("MdrQuit") -- no pipe yet: connects without spawning, HELLO + QUIT
vim.wait(100)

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
