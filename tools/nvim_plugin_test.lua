---@diagnostic disable: undefined-global
-- Driven by tools/nvim_plugin_test.zig: `nvim --headless --clean -l` this file with the document's
-- path. The Zig side serves the IPC socket and checks what arrives. Autocommands are fired by
-- hand: a script run with `-l` never reaches the main loop that would fire TextChanged itself.
local path = assert(arg[1], "usage: nvim -l nvim_plugin_test.lua <doc.md>")
vim.opt.rtp:prepend(vim.fn.getcwd() .. "/editors/nvim")
local mdr = require("mdr")
mdr.setup({ auto = true, cmd = "false" })

vim.cmd.edit(vim.fn.fnameescape(path)) -- BufEnter: connect, then OPEN + CURSOR(1)
vim.bo.filetype = "markdown" -- a clean nvim may not have run ftdetect before BufEnter
vim.api.nvim_exec_autocmds("BufEnter", { buffer = 0 })
vim.wait(200)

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
local doc = vim.api.nvim_get_current_buf()
vim.cmd.enew() -- the last buffer can't be unloaded
vim.cmd.bunload(doc) -- CLOSE
vim.wait(100)
vim.cmd.qall({ bang = true })
