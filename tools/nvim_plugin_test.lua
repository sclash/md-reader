---@diagnostic disable: undefined-global
-- Driven by tools/nvim_plugin_test.zig: `nvim --headless --clean -l` this file with the documents'
-- paths. The Zig side serves the IPC socket and checks what arrives. Autocommands are fired by
-- hand: a script run with `-l` never reaches the main loop that would fire TextChanged itself.
--
-- `--reconnect <doc.md>` runs the reconnect/no-spawn scenarios against a fake IPC server in Lua:
-- a replacement gap reconnects and resends the buffer without a duplicate spawn, a user-closed
-- mdr stays closed quietly, and VimLeavePre never reconnects.
vim.opt.rtp:prepend(vim.fn.getcwd() .. "/editors/nvim")
local mdr = require("mdr")
local uv = vim.uv or vim.loop

-- A marker script: every spawn of `cmd` appends its arguments to spawned.log. `:MdrQuit` before
-- any connection must not run it; showing/writing a Markdown buffer runs the `--daemon` check.
local function write_marker(dir)
  local spawned_log = dir .. "/spawned.log"
  local marker = dir .. "/spawn-marker.sh"
  vim.fn.writefile({
    "#!/bin/sh",
    "printf '%s\\n' \"$*\" >> " .. vim.fn.shellescape(spawned_log),
  }, marker)
  vim.fn.setfperm(marker, "rwxr-xr-x")
  return marker, spawned_log
end

local function read_log(spawned_log)
  if vim.fn.filereadable(spawned_log) == 0 then
    return nil
  end
  return vim.fn.readfile(spawned_log)
end

local function log_has(spawned_log, needle)
  local lines = read_log(spawned_log)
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

local function change(lines)
  vim.api.nvim_buf_set_lines(0, -1, -1, true, lines)
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = 0 })
end

local function wait_for(predicate, timeout_ms, what)
  if not vim.wait(timeout_ms or 1000, predicate, 10) then
    error("timed out waiting for " .. (what or "condition"))
  end
end

local function main_test(path, path2)
  local dir = vim.fn.fnamemodify(path, ":h")
  local marker, spawned_log = write_marker(dir)

  mdr.setup({ auto = true, cmd = marker })

  vim.cmd("MdrQuit") -- no pipe yet: connects without spawning, HELLO + QUIT
  vim.wait(100)
  local lines_after_quit = read_log(spawned_log)
  if lines_after_quit then
    error("the plugin spawned mdr on :MdrQuit: " .. table.concat(lines_after_quit, " | "))
  end

  enter_markdown(path) -- BufEnter: connect, then OPEN + CURSOR(1)

  change({ "added A" }) -- sent at once
  change({ "added B" }) -- within throttle_ms: one trailing send with both lines
  vim.wait(100)
  vim.api.nvim_win_set_cursor(0, { 4, 2 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = 0 })
  vim.wait(100)
  vim.cmd.write() -- BufWritePost: the final BUFFER, equal to the file just written
  vim.wait(100)
  if not vim.wait(1000, function() return log_has(spawned_log, "--daemon") end) then
    local lines = read_log(spawned_log)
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
end

local function reconnect_test(path)
  local dir = vim.fn.fnamemodify(path, ":h")
  local marker, spawned_log = write_marker(dir)
  local runtime_dir = assert(os.getenv("XDG_RUNTIME_DIR"), "reconnect test needs XDG_RUNTIME_DIR")
  local socket_path = runtime_dir .. "/mdr.sock"

  local notices = {}
  local original_notify = vim.notify
  vim.notify = function(msg, level, opts)
    if tostring(msg):find("^mdr:") then
      notices[#notices + 1] = tostring(msg)
    end
    return original_notify(msg, level, opts)
  end

  local F = { open = 0x02, buffer = 0x03, cursor = 0x04 }
  local connections = {}
  local connection_count = 0
  local active = nil
  local server = nil

  local function parse_types(data, types)
    while #data >= 4 do
      local b1, b2, b3, b4 = data:byte(1, 4)
      local length = b1 + b2 * 0x100 + b3 * 0x10000 + b4 * 0x1000000
      if #data < 4 + length then
        break
      end
      types[#types + 1] = data:byte(5)
      data = data:sub(5 + length)
    end
    return data
  end

  local function start_server()
    os.remove(socket_path)
    local s = uv.new_pipe(false)
    local bind_result, bind_err = s:bind(socket_path)
    if bind_result ~= 0 then
      error("fake mdr server bind failed: " .. tostring(bind_err))
    end
    s:listen(16, function(listen_err)
      if listen_err then
        error("fake mdr server listen failed: " .. tostring(listen_err))
      end
      local client = uv.new_pipe(false)
      local accept_result, accept_err = uv.accept(s, client)
      if accept_result ~= 0 then
        client:close()
        error("fake mdr server accept failed: " .. tostring(accept_err))
      end
      connection_count = connection_count + 1
      local conn = { client = client, types = {}, data = "" }
      connections[connection_count] = conn
      active = conn
      client:read_start(function(read_err, data)
        if read_err then
          return
        end
        if data then
          conn.data = parse_types(conn.data .. data, conn.types)
        end
      end)
    end)
    return s
  end

  local function stop_server()
    if active and not active.client:is_closing() then
      active.client:close()
    end
    active = nil
    if server and not server:is_closing() then
      server:close()
    end
    server = nil
    os.remove(socket_path)
  end

  local function has_type(conn, kind)
    if not conn then
      return false
    end
    for _, value in ipairs(conn.types) do
      if value == kind then
        return true
      end
    end
    return false
  end

  local function spawn_count()
    local lines = read_log(spawned_log)
    return lines and #lines or 0
  end

  server = start_server()
  mdr.setup({ auto = true, cmd = marker })
  enter_markdown(path)
  wait_for(function()
    local conn = connections[1]
    return conn ~= nil and has_type(conn, F.open) and has_type(conn, F.cursor)
  end, 1000, "the first connection's OPEN and CURSOR")
  wait_for(function() return log_has(spawned_log, "--daemon") end, 1000, "the initial --daemon check")
  local checks_after_show = spawn_count()
  if checks_after_show ~= 1 then
    error("expected one --daemon check after show, got " .. tostring(checks_after_show))
  end

  -- Replacement: the old daemon's connection drops and the new one binds shortly after. The
  -- plugin reconnects quietly, resends the modified buffer, and never spawns a duplicate daemon.
  change({ "reconnect edit" })
  wait_for(function() return has_type(connections[1], F.buffer) end, 1000, "the edited BUFFER")
  stop_server()
  vim.wait(50, function() return false end)
  server = start_server()
  wait_for(function()
    local conn = connections[2]
    return conn ~= nil and has_type(conn, F.open) and has_type(conn, F.buffer) and has_type(conn, F.cursor)
  end, 1500, "the replacement reconnect's OPEN, BUFFER and CURSOR")
  vim.wait(100, function() return false end)
  if spawn_count() ~= checks_after_show then
    error("the replacement reconnect spawned mdr: " .. table.concat(read_log(spawned_log), " | "))
  end

  -- A successful reconnect clears the window: losing the connection again right afterwards must
  -- not reconnect (until a new show/write or check arms it).
  stop_server()
  vim.wait(100, function() return false end)
  server = start_server()
  vim.wait(200, function() return false end)
  if connection_count ~= 2 then
    error("the reconnect window stayed armed after a successful reconnect (connections " .. connection_count .. ")")
  end

  -- Reconnect normally (checks off), then arm the window from BufWritePost with checks on.
  mdr.setup({ auto = true, cmd = marker, check_daemon_ms = 0 })
  local spawns_before_show = spawn_count()
  vim.api.nvim_exec_autocmds("BufEnter", { buffer = 0 })
  wait_for(function()
    local conn = connections[3]
    return conn ~= nil and has_type(conn, F.open)
  end, 1000, "the normal reconnect's OPEN")
  vim.wait(100, function() return false end)
  if spawn_count() ~= spawns_before_show then
    error("a normal reconnect to a listening server spawned mdr")
  end

  -- A user-closed mdr within the check window: the plugin retries quietly, spawns nothing and
  -- raises no notification.
  mdr.setup({ auto = true, cmd = marker, check_daemon_ms = 50 })
  vim.wait(100, function() return false end)
  local before_check = spawn_count()
  vim.cmd.write()
  wait_for(function() return spawn_count() > before_check end, 1000, "a BufWritePost --daemon check")
  local checks_before_close = spawn_count()
  stop_server()
  vim.wait(4000, function() return false end)
  if spawn_count() ~= checks_before_close then
    error("a user-closed mdr was respawned: " .. table.concat(read_log(spawned_log), " | "))
  end
  if #notices ~= 0 then
    error("a user-closed mdr raised a notification: " .. table.concat(notices, " | "))
  end
  if connection_count ~= 3 then
    error("unexpected connection during the quiet reconnect: " .. tostring(connection_count))
  end
  vim.wait(100, function() return false end)

  -- After giving up, the next show reconnects normally to a listening server without spawning.
  server = start_server()
  mdr.setup({ auto = true, cmd = marker, check_daemon_ms = 0 })
  local spawns_before_reconnect = spawn_count()
  vim.api.nvim_exec_autocmds("BufEnter", { buffer = 0 })
  wait_for(function()
    local conn = connections[4]
    return conn ~= nil and has_type(conn, F.open)
  end, 1000, "the normal reconnect's OPEN after give-up")
  vim.wait(100, function() return false end)
  if spawn_count() ~= spawns_before_reconnect then
    error("a normal reconnect after give-up to a listening server spawned mdr")
  end

  -- VimLeavePre clears the reconnect window before disconnecting: closing the pipe during
  -- shutdown must not connect or spawn.
  mdr.setup({ auto = true, cmd = marker, check_daemon_ms = 50 })
  vim.wait(100, function() return false end)
  local before_leave_check = spawn_count()
  vim.api.nvim_exec_autocmds("BufEnter", { buffer = 0 })
  wait_for(function() return spawn_count() > before_leave_check end, 1000, "the pre-shutdown --daemon check")
  local checks_before_leave = spawn_count()
  local connections_before_leave = connection_count
  vim.api.nvim_exec_autocmds("VimLeavePre", {})
  vim.wait(300, function() return false end)
  if connection_count ~= connections_before_leave then
    error("VimLeavePre reconnected during shutdown (connections " .. connection_count .. ")")
  end
  if spawn_count() ~= checks_before_leave then
    error("VimLeavePre spawned mdr: " .. table.concat(read_log(spawned_log), " | "))
  end
  if #notices ~= 0 then
    error("the reconnect scenarios raised a notification: " .. table.concat(notices, " | "))
  end

  stop_server()
  vim.wait(50, function() return false end)
  vim.cmd.qall({ bang = true })
end

if arg[1] == "--reconnect" then
  reconnect_test(assert(arg[2], "usage: nvim -l nvim_plugin_test.lua --reconnect <doc.md>"))
else
  main_test(
    assert(arg[1], "usage: nvim -l nvim_plugin_test.lua <doc.md> <doc2.md>"),
    assert(arg[2], "usage: nvim -l nvim_plugin_test.lua <doc.md> <doc2.md>"))
end
