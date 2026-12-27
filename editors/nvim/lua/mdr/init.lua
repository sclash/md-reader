-- mdr.nvim: live preview of Markdown buffers in mdr (DESIGN §8, ADR-042).
--
--   require("mdr").setup{ auto = true }
--
-- With `auto`, entering a Markdown buffer shows it in mdr (an OPEN without focus: the editor keeps
-- it), and from then on every change streams the whole buffer (BUFFER) and every cursor motion its
-- line (CURSOR), each throttled to one per `throttle_ms` with a trailing edge, so the last state
-- always arrives. `:w` sends a final BUFFER, unloading the buffer a CLOSE (mdr goes back to the
-- file). Without `auto`, only buffers given to `:MdrOpen` are followed.
--
-- Commands: `:MdrOpen` (show and follow this buffer, raise mdr's window), `:MdrClose` (stop
-- following it and delete it in mdr like `:bd`), `:MdrQuit` (quit mdr like `:qa`, never starting
-- it), `:MdrToggleSync` (pause or resume all streaming).
--
-- Transport: one `vim.uv` pipe to `$XDG_RUNTIME_DIR/mdr.sock` (else `/tmp/mdr-$UID.sock`). If no
-- mdr listens, `mdr --daemon` is started once and the connection retried for up to 2 s. Frames
-- are `u32 LE length | u8 type | payload`, built with `string.char` + `bit` (LuaJIT has no
-- `string.pack`). While the connection is down nothing queues: on connecting, the current buffer
-- is sent whole again. Stale daemons: while connected, show/`BufWritePost` runs `cmd --daemon`
-- at most every `check_daemon_ms` (0 disables) so a rebuilt mdr replaces an old daemon; a drop
-- in that replacement window triggers a quiet, spawn-free reconnect that resends the buffer.
-- `:MdrQuit` and `VimLeavePre` never reconnect or spawn. Estimate (200 KiB buffer, measured):
-- `nvim_buf_get_lines` 176 µs + `table.concat` 55 µs per BUFFER; the write is asynchronous.
local M = {}

local uv = vim.uv or vim.loop
local bit = require("bit")

local config = {
  auto = true,
  throttle_ms = 16,
  cmd = "mdr",
  filetypes = { markdown = true },
  -- Unsent writes past this (mdr not reading) skip BUFFER frames until they drain: the newest
  -- text is sent then (latest wins, nothing queues behind a stalled reader).
  write_queue_bytes_max = 8 * 1024 * 1024,
  -- Every show/write at most this often runs `mdr --daemon` to replace a stale instance (0 off).
  check_daemon_ms = 5000,
}

local TYPE = { hello = 0x01, open = 0x02, buffer = 0x03, cursor = 0x04, close = 0x05, focus = 0x06, bdelete = 0x07, quit = 0x08, error = 0x7F }
local CLIENT_NVIM = 1
local PROTOCOL_VERSION = 2

local state = {
  pipe = nil, -- connected pipe, or nil
  connecting = false,
  -- Counts connections: a buffer shown on this one isn't shown again by `on_connected` (`:edit`
  -- can run the event loop, so the connection may complete before the BufEnter that asked for it).
  connection = 0,
  spawned = false,
  sync = true,
  -- bufnr → { path, sent_tick, buffer_timer, cursor_timer, last_buffer_ns, last_cursor_ns }
  attached = {},
  received = "", -- partial frames from mdr (ERROR messages)
  busy_timer = nil, -- the retry after a "busy" refusal (`on_busy`), while one is pending
  last_check_ns = 0, -- last `mdr --daemon` stale check (`maybe_check_daemon`)
  expect_reconnect_ns = 0, -- the check's spawn time while a replacement daemon may disconnect us
}

-- Frames ----------------------------------------------------------------------------------------

local function u32(n)
  return string.char(bit.band(n, 0xFF), bit.band(bit.rshift(n, 8), 0xFF), bit.band(bit.rshift(n, 16), 0xFF), bit.band(bit.rshift(n, 24), 0xFF))
end

local function frame(type, payload)
  return u32(#payload + 1) .. string.char(type) .. payload
end

local function hello()
  return frame(TYPE.hello, string.char(bit.band(PROTOCOL_VERSION, 0xFF), bit.rshift(PROTOCOL_VERSION, 8), CLIENT_NVIM))
end

local function open_frame(path, focus)
  return frame(TYPE.open, string.char(focus and 2 or 0) .. path)
end

M._frames = { u32 = u32, frame = frame, hello = hello, open = open_frame } -- for tests

-- Paths and text --------------------------------------------------------------------------------

local function socket_path()
  local dir = os.getenv("XDG_RUNTIME_DIR")
  if dir and dir:sub(1, 1) == "/" then
    return dir .. "/mdr.sock"
  end
  return "/tmp/mdr-" .. uv.getuid() .. ".sock"
end

-- The absolute path mdr knows the file by (the CLI sends `realpath` too), or nil for a buffer
-- without a file on disk yet (mdr has nothing to OPEN until the first `:w`).
local function buffer_path(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" then
    return nil
  end
  return uv.fs_realpath(name)
end

-- The text as `:w` would write it, so that mdr sees the same bytes in the buffer and on disk and
-- skips the reparse after a write (`fileformat=dos` and a BOM are not reproduced: they only cost
-- that one reparse).
local function buffer_text(buf)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, true)
  local text = table.concat(lines, "\n")
  local bo = vim.bo[buf]
  if (bo.eol or bo.fixeol) and not bo.binary then
    text = text .. "\n"
  end
  return text
end

local function wanted(buf)
  return vim.api.nvim_buf_is_valid(buf) and config.filetypes[vim.bo[buf].filetype] == true
end

-- Connection ------------------------------------------------------------------------------------

local on_connected -- forward
local connect -- forward

-- A quiet replacement reconnect retries 10 ms apart for ≈ 3 s: Task 1's stale replacement may
-- wait 2 s for QUIT plus 500 ms after SIGTERM before the new instance binds its socket.
local RECONNECT_ATTEMPTS_MAX = 300
local connect_generation = 0
local connect_allows_spawn = true

local function disconnect()
  if state.pipe then
    if not state.pipe:is_closing() then
      state.pipe:close()
    end
  end
  state.pipe = nil
  state.received = ""
  state.spawned = false -- a lost daemon (`:qa`, crash) may be started again on the next show
end

local on_busy -- defined with the streaming functions it calls (below)

local function on_read(err, data)
  if err or not data then
    vim.schedule(function()
      disconnect()
      local expect_reconnect = state.expect_reconnect_ns ~= 0 and uv.hrtime() - state.expect_reconnect_ns < 5e9
      state.expect_reconnect_ns = 0 -- one-shot: never reconnect after an explicit quit or an expired window
      if expect_reconnect then
        connect({ allow_spawn = false, quiet = true, attempts_max = RECONNECT_ATTEMPTS_MAX })
      end
    end)
    return
  end
  state.received = state.received .. data
  while #state.received >= 5 do
    local b1, b2, b3, b4 = state.received:byte(1, 4)
    local length = b1 + b2 * 0x100 + b3 * 0x10000 + b4 * 0x1000000
    if #state.received < 4 + length then
      break
    end
    local type = state.received:byte(5)
    local payload = state.received:sub(6, 4 + length)
    state.received = state.received:sub(5 + length)
    if type == TYPE.error then
      vim.schedule(function()
        if payload:find("^busy") then
          on_busy() -- transient: recovered, not shown
        else
          vim.notify("mdr: " .. payload, vim.log.levels.WARN)
        end
      end)
    end
  end
end

-- Spawns `config.cmd --daemon` detached with null stdio; `notify_failure` shows an ERROR if it
-- cannot be started.
local function spawn_cmd(notify_failure)
  local handle, pid_or_err = uv.spawn(config.cmd, { args = { "--daemon" }, detached = true, stdio = { nil, nil, nil } }, function() end)
  if not handle then
    if notify_failure then
      vim.schedule(function()
        vim.notify("mdr: cannot start `" .. config.cmd .. " --daemon`: " .. tostring(pid_or_err), vim.log.levels.ERROR)
      end)
    end
    return false
  end
  handle:unref()
  return true
end

local function spawn_daemon()
  state.spawned = true
  return spawn_cmd(true)
end

-- Runs `mdr --daemon` at most once per `check_daemon_ms` while connected: an updated instance
-- replaces a stale one (closing this connection), and `on_read` quietly reconnects and resends the
-- current buffer. Failures are ignored: the connect path reports real failures.
local function maybe_check_daemon()
  if config.check_daemon_ms <= 0 or not state.pipe then
    return
  end
  if uv.hrtime() - state.last_check_ns < config.check_daemon_ms * 1e6 then
    return
  end
  state.last_check_ns = uv.hrtime()
  if not spawn_cmd(false) then
    return
  end
  state.expect_reconnect_ns = uv.hrtime()
end

-- Connects then calls `on_connected`. Options:
--   allow_spawn (default true): start `mdr --daemon` if nobody answers.
--   quiet (default false): don't notify when nobody answers.
--   attempts_max (default 200): attempts (10 ms apart) before giving up.
-- A normal connect takes over a quiet replacement retry so show/write can still start mdr.
connect = function(options)
  options = options or {}
  if state.pipe then
    return
  end
  if state.connecting then
    if options.allow_spawn == false or connect_allows_spawn then
      return -- coalesce duplicate connects; only a normal connect supersedes a quiet retry
    end
    state.connecting = false -- a normal connect supersedes a quiet replacement retry
  end
  state.connecting = true
  connect_generation = connect_generation + 1
  local generation = connect_generation
  local allow_spawn = options.allow_spawn ~= false
  connect_allows_spawn = allow_spawn
  local quiet = options.quiet == true
  local attempts_max = options.attempts_max or 200
  local path = socket_path()
  local attempts = 0
  local function try()
    if generation ~= connect_generation then
      return -- superseded by a newer connect
    end
    local pipe = uv.new_pipe(false)
    pipe:connect(path, function(err)
      if generation ~= connect_generation then
        if not pipe:is_closing() then
          pipe:close()
        end
        return
      end
      if not err then
        state.connecting = false
        state.pipe = pipe
        state.connection = state.connection + 1
        state.expect_reconnect_ns = 0 -- a successful connect ends the replacement window
        pipe:write(hello())
        pipe:read_start(on_read)
        vim.schedule(on_connected)
        return
      end
      pipe:close()
      attempts = attempts + 1
      if attempts == 1 and allow_spawn and not state.spawned then
        if not spawn_daemon() then
          state.connecting = false
          state.expect_reconnect_ns = 0
          return
        end
      end
      if attempts > attempts_max then
        state.connecting = false
        state.expect_reconnect_ns = 0 -- give up; a later show/write connects normally
        if not quiet then
          vim.schedule(function()
            vim.notify("mdr: no instance answers on " .. path, vim.log.levels.ERROR)
          end)
        end
        return
      end
      local timer = uv.new_timer()
      timer:start(10, 0, function()
        timer:close()
        try()
      end)
    end)
  end
  try()
end

local function send(data)
  if not state.pipe then
    connect()
    return false
  end
  state.pipe:write(data)
  return true
end

-- Streaming -------------------------------------------------------------------------------------

local function send_buffer(buf)
  local entry = state.attached[buf]
  if not entry or not state.sync or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  if not state.pipe then
    connect() -- `on_connected` sends the buffer whole
    return
  end
  if state.pipe:get_write_queue_size() > config.write_queue_bytes_max then
    entry.buffer_dirty = true -- retried by the next change or cursor motion
    return
  end
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  entry.buffer_dirty = false
  entry.sent_tick = tick
  send(frame(TYPE.buffer, entry.path .. "\0" .. u32(tick) .. buffer_text(buf)))
end

local function send_cursor(buf)
  local entry = state.attached[buf]
  if not entry or not state.sync or buf ~= vim.api.nvim_get_current_buf() then
    return
  end
  if entry.buffer_dirty then
    send_buffer(buf)
  end
  local position = vim.api.nvim_win_get_cursor(0)
  send(frame(TYPE.cursor, entry.path .. "\0" .. u32(position[1]) .. u32(position[2])))
end

-- Leading + trailing throttle: the first event in a quiet period is sent at once; the ones that
-- follow within `throttle_ms` become one send at the end of it.
local function throttled(entry, key, fn)
  local now = uv.hrtime()
  local timer_key, last_key = key .. "_timer", key .. "_ns"
  if entry[timer_key] then
    return -- a trailing send is already scheduled; it reads the newest state
  end
  local since_ms = (now - (entry[last_key] or 0)) / 1e6
  if since_ms >= config.throttle_ms then
    entry[last_key] = now
    fn()
    return
  end
  local timer = uv.new_timer()
  entry[timer_key] = timer
  timer:start(math.ceil(config.throttle_ms - since_ms), 0, function()
    timer:close()
    vim.schedule(function()
      entry[timer_key] = nil
      entry[last_key] = uv.hrtime()
      fn()
    end)
  end)
end

-- mdr's request ring was full ("busy: try again", ADR-041): the request just sent was dropped.
-- An ERROR doesn't say which one. A lost CURSOR is harmless (the next motion sends another), but
-- a lost BUFFER leaves its text in mdr's slot with nothing asking to show it, so the render
-- stays stale until the next keystroke. Called on the main loop.
-- Recovery: one retry, a few throttle periods later (the ring is full because the UI is behind, so
-- resending at once would likely be refused again), of the current buffer's text and cursor. The
-- buffer is marked dirty, so `send_cursor` resends the newest text first. Refusals meanwhile fold
-- into the pending retry; a retry refused again schedules one more, each after the UI had time to
-- drain the ring, and stops once nothing is refused.
on_busy = function()
  local buf = vim.api.nvim_get_current_buf()
  local entry = state.attached[buf]
  if not entry or state.busy_timer then
    return
  end
  entry.buffer_dirty = entry.buffer_dirty or entry.sent_tick >= 0 -- a streamed buffer resends its text
  local timer = uv.new_timer()
  state.busy_timer = timer
  timer:start(4 * config.throttle_ms, 0, function()
    timer:close()
    vim.schedule(function()
      state.busy_timer = nil
      send_cursor(buf)
    end)
  end)
end

local function attach(buf)
  local path = buffer_path(buf)
  if not path then
    return nil
  end
  local entry = state.attached[buf]
  if entry and entry.path == path then
    return entry
  end
  entry = { path = path, sent_tick = -1 }
  state.attached[buf] = entry
  return entry
end

-- Shows `buf` in mdr: OPEN, then its unsaved text if it has any, then the cursor.
local function show(buf, focus)
  local entry = attach(buf)
  if not entry or not state.sync then
    return
  end
  if not send(open_frame(entry.path, focus)) then
    return -- `on_connected` shows it
  end
  entry.connection = state.connection
  maybe_check_daemon()
  if vim.bo[buf].modified then
    send_buffer(buf)
  end
  send_cursor(buf)
end

on_connected = function()
  local buf = vim.api.nvim_get_current_buf()
  local entry = state.attached[buf]
  if entry and entry.connection == state.connection then
    return -- shown on this connection already
  end
  if entry or (config.auto and wanted(buf)) then
    show(buf, false)
  end
end

local function detach(buf, delete_buffer)
  local entry = state.attached[buf]
  if not entry then
    return
  end
  for _, key in ipairs({ "buffer_timer", "cursor_timer" }) do
    if entry[key] and not entry[key]:is_closing() then
      entry[key]:close()
    end
  end
  state.attached[buf] = nil
  if state.pipe and not state.pipe:is_closing() then
    state.pipe:write(frame(delete_buffer and TYPE.bdelete or TYPE.close, entry.path))
  end
end

-- `:MdrQuit`: stop all streaming and ask mdr to run `:qa`. Never starts mdr: with no pipe, connect
-- once without spawning and send HELLO + QUIT; if no socket answers, tell the user.
local function quit_mdr()
  state.expect_reconnect_ns = 0 -- an explicit `:MdrQuit` must not trigger the reconnect path
  for buf, entry in pairs(state.attached) do
    for _, key in ipairs({ "buffer_timer", "cursor_timer" }) do
      if entry[key] and not entry[key]:is_closing() then
        entry[key]:close()
      end
    end
    state.attached[buf] = nil
  end
  if state.busy_timer and not state.busy_timer:is_closing() then
    state.busy_timer:close()
  end
  state.busy_timer = nil
  if state.pipe and not state.pipe:is_closing() then
    state.pipe:write(frame(TYPE.quit, ""))
    return
  end
  local path = socket_path()
  local pipe = uv.new_pipe(false)
  pipe:connect(path, function(err)
    if err then
      pipe:close()
      vim.schedule(function()
        vim.notify("mdr: nothing to quit (no instance answers on " .. path .. ")", vim.log.levels.INFO)
      end)
      return
    end
    state.pipe = pipe
    state.connection = state.connection + 1
    pipe:write(hello() .. frame(TYPE.quit, ""))
    pipe:read_start(on_read)
  end)
end

-- Setup -----------------------------------------------------------------------------------------

function M.setup(options)
  config = vim.tbl_extend("force", config, options or {})
  local group = vim.api.nvim_create_augroup("mdr", { clear = true })
  vim.api.nvim_create_autocmd("BufEnter", {
    group = group,
    callback = function(args)
      if config.auto and wanted(args.buf) then
        show(args.buf, false)
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "TextChangedP" }, {
    group = group,
    callback = function(args)
      local entry = state.attached[args.buf]
      if entry then
        throttled(entry, "buffer", function()
          send_buffer(args.buf)
        end)
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
    group = group,
    callback = function(args)
      local entry = state.attached[args.buf]
      if entry then
        throttled(entry, "cursor", function()
          send_cursor(args.buf)
        end)
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = group,
    callback = function(args)
      -- A new file exists from its first write on: show it then.
      local entry = state.attached[args.buf] or ((config.auto and wanted(args.buf)) and attach(args.buf))
      if entry then
        if entry.connection ~= state.connection then
          show(args.buf, false)
        end
        send_buffer(args.buf) -- the text just written: mdr skips the file event that follows
        maybe_check_daemon()
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "BufUnload", "BufDelete" }, {
    group = group,
    callback = function(args)
      detach(args.buf, false)
    end,
  })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      state.expect_reconnect_ns = 0 -- never reconnect (or spawn) while Neovim shuts down
      disconnect() -- mdr releases every buffer of this client: each goes back to its file
    end,
  })

  vim.api.nvim_create_user_command("MdrOpen", function()
    local buf = vim.api.nvim_get_current_buf()
    if not attach(buf) then
      vim.notify("mdr: this buffer has no file on disk yet (write it first)", vim.log.levels.WARN)
      return
    end
    show(buf, true)
  end, { desc = "Show this buffer in mdr and follow it" })
  vim.api.nvim_create_user_command("MdrClose", function()
    detach(vim.api.nvim_get_current_buf(), true)
  end, { desc = "Stop following this buffer and delete it in mdr like :bd" })
  vim.api.nvim_create_user_command("MdrQuit", function()
    quit_mdr()
  end, { bang = true, desc = "Quit mdr like :qa (does not start mdr)" })
  vim.api.nvim_create_user_command("MdrToggleSync", function()
    state.sync = not state.sync
    if state.sync then
      local buf = vim.api.nvim_get_current_buf()
      if state.attached[buf] then
        show(buf, false)
        send_buffer(buf)
      end
    end
    vim.notify("mdr: sync " .. (state.sync and "on" or "off"))
  end, { desc = "Pause or resume streaming to mdr" })
end

return M
