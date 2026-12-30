--- Debugger plugin using gdb.
---
--- gdb runs in a terminal window. On MS-Windows (or if `use_prompt` is set) it runs as a job with a
--- |prompt-buffer| instead. The plugin itself communicates with gdb using GDB/MI, in the first case
--- with a second (hidden) terminal. See:
--- https://sourceware.org/gdb/current/onlinedocs/gdb/GDB_002fMI.html
---
--- The state of the debugger only changes because of messages from gdb, so that it does not matter
--- whether a command was used in Nvim or in gdb.

local api, fn, async = vim.api, vim.fn, vim.async
local mi = require('termdebug.mi')

local M = {}

local is_win = fn.has('win32') == 1
local scheme = 'termdebug://'
local ns = api.nvim_create_namespace('nvim.termdebug')
local ns_pc = api.nvim_create_namespace('nvim.termdebug.pc')

--- @class termdebug.StartOpts
--- @field args string[] Arguments of gdb
--- @field run? boolean Run the program.
--- @field mods? vim.api.keyset.cmd_mods_ret Modifiers for the window of gdb

--- @class termdebug.Location
--- @field fname string
--- @field lnum integer
--- @field is_enabled boolean

--- @class termdebug.Session
--- @field use_prompt boolean
--- @field is_ready boolean
--- @field gdb_buf integer
--- @field gdb_job integer
--- @field gdb_exited boolean
--- @field mi_job integer Job for GDB/MI: gdb, or the hidden terminal
--- @field last_token integer
--- @field pending table<integer, fun(results: table<string|integer, any>)> Requests without a result
--- @field console string Text for the prompt buffer without end of line
--- @field program_buf? integer
--- @field pid? integer Process ID of the debugged program
--- @field running boolean The program was started.
--- @field stopped boolean The program does not run now.
--- @field frame table<string, any>
--- @field source_win integer
--- @field breakpoints table<integer, termdebug.Location[]>
--- @field augroup integer
local Session = {}
Session.__index = Session

local current --- @type termdebug.Session?

--- @param msg string
local function echoerr(msg)
  -- Messages of newer gdb contain escape sequences for colors.
  msg = msg:gsub('\27%[[%d;]*m', '')
  api.nvim_echo({ { '[termdebug] ' .. msg, 'ErrorMsg' } }, true, {})
end

--- @param event string
local function do_user_autocmd(event)
  api.nvim_exec_autocmds('User', { pattern = event, modeline = false })
end

--- @param s string
--- @return string
local function quote(s)
  return '"' .. s:gsub('[\\"]', '\\%0') .. '"'
end

-- Communication -----------------------------------------------------------------------------------

--- Sends a GDB/MI command. Shows a message if it fails.
---
--- @param cmd string
function Session:send(cmd)
  fn.chansend(self.mi_job, cmd .. '\n')
end

--- Sends a gdb command. Unlike with type(), it is not visible in the console.
---
--- @param cmd string
function Session:execute(cmd)
  self:send('-interpreter-exec console ' .. quote(cmd))
end

--- Types a command into the gdb window.
---
--- @param cmd string
function Session:type(cmd)
  fn.chansend(self.gdb_job, cmd .. (self.use_prompt and '\n' or '\r'))
end

--- Sends a GDB/MI command and waits for its result.
---
--- @async
--- @param cmd string
--- @return table<string|integer, any> # Empty if gdb ended.
function Session:request(cmd)
  if self.gdb_exited then
    return {}
  end
  local results = async.await(function(done)
    self.last_token = self.last_token + 1
    self.pending[self.last_token] = done
    self:send(self.last_token .. cmd)
  end)
  return results --[[@as table<string|integer, any>]]
end

--- Sends a command that resumes the program, unless it runs already.
---
--- @param cmd string
function Session:resume(cmd)
  if self.stopped then
    self.stopped = false -- It may take a bit of time before gdb responds.
    self:send(cmd)
  end
end

function Session:stop()
  if not self.use_prompt then
    self:send('-exec-interrupt')
  elseif not is_win then
    vim.uv.kill(fn.jobpid(self.gdb_job), 'sigint')
  elseif self.pid then
    -- Stopping the job does not work on MS-Windows.
    fn.debugbreak(self.pid)
  end
end

function Session:continue()
  -- With -exec-continue, CTRL-C in the gdb window does not work.
  self:type('continue')
end

--- Calls a function while the program is stopped.
---
--- @param f fun()
function Session:while_stopped(f)
  local do_continue = not self.stopped
  if do_continue then
    self:stop()
    vim.wait(1000, function()
      return self.stopped
    end, 5)
  end
  f()
  if do_continue then
    self:continue()
  end
end

--- Sends a command to the gdb console.
---
--- @param cmd string
function M.send_command(cmd)
  local s = current
  if not s then
    echoerr('Debugger is not running')
    return
  end
  s:while_stopped(function()
    s:type(cmd)
  end)
end

-- Views -------------------------------------------------------------------------------------------

--- Buffers which show information from gdb, named "termdebug://{view}". Return the lines and the
--- number of the current one.
---
--- @type table<string, async fun(s: termdebug.Session): string[], integer?>
local views = {}

function views.asm(s)
  local addr = s.frame.addr
  -- Gets the whole function. This fails if gdb does not find it, or is too old.
  local insns = s:request(('-data-disassemble -a %s -- 0'):format(addr)).asm_insns
    or s:request(('-data-disassemble -s %s -e %s+100 -- 0'):format(addr, addr)).asm_insns
  local lines, lnum = {}, nil
  for i, insn in ipairs(insns or {}) do
    lines[i] = ('%s <+%s>: %s'):format(insn.address, insn.offset or '?', insn.inst:gsub('\t', ' '))
    lnum = insn.address == addr and i or lnum
  end
  return lines, lnum
end

function views.variables(s)
  return vim.tbl_map(function(var)
    return ('%-19s %-19s %s'):format(var.type, var.name, var.value or '…')
  end, s:request('-stack-list-variables --simple-values').variables or {})
end

function views.stack(s)
  local lines = vim.tbl_map(function(frame)
    local where = frame.file and ('%s:%s'):format(frame.file, frame.line) or frame.from or ''
    return ('#%-3s %s  %s'):format(frame.level, frame.func or frame.addr, where)
  end, s:request('-stack-list-frames').stack or {})
  local level = tonumber(s.frame.level) --[[@as integer?]]
  return lines, level and level + 1
end

function views.breakpoints(s)
  return vim.tbl_map(function(bp)
    local where = bp.fullname and ('%s:%s'):format(bp.fullname, bp.line) or bp.what or bp.pending
    local cond = bp.cond and ' if ' .. bp.cond or ''
    local state = bp.enabled == 'y' and '' or ' (disabled)'
    return ('%-3s %s%s%s'):format(bp.number, where or bp.addr, cond, state)
  end, (s:request('-break-list').BreakpointTable or {}).body or {})
end

--- @async
--- @param name string
--- @param buf integer
function Session:update_view(name, buf)
  local lines, lnum = views[name](self)
  if not api.nvim_buf_is_valid(buf) then
    return
  end
  -- Values can have line breaks.
  lines = vim.split(table.concat(lines, '\n'), '\n')
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  api.nvim_buf_clear_namespace(buf, ns_pc, 0, -1)
  if lnum and lnum <= #lines then
    api.nvim_buf_set_extmark(buf, ns_pc, lnum - 1, 0, { line_hl_group = 'debugPC' })
    for _, win in ipairs(fn.win_findbuf(buf)) do
      api.nvim_win_set_cursor(win, { lnum, 0 })
    end
  end
end

--- Updates the views which are visible.
function Session:update_views()
  for name in pairs(views) do
    local buf = fn.bufnr(scheme .. name)
    if self.stopped and #fn.win_findbuf(buf) > 0 then
      async.run(self.update_view, self, name, buf):raise_on_error()
    end
  end
end

--- @param ev vim.api.keyset.create_autocmd.callback_args
function Session:read_view(ev)
  local name = ev.match:sub(#scheme + 1)
  if not views[name] then
    return
  end
  vim.bo[ev.buf].buftype = 'nofile'
  vim.bo[ev.buf].bufhidden = 'wipe'
  vim.bo[ev.buf].filetype = name == 'asm' and 'asm' or 'termdebug-' .. name
  vim.wo[0][0].wrap = false
  if name == 'stack' then
    vim.keymap.set('n', '<CR>', function()
      async.run(self.select_frame, self, tostring(fn.line('.') - 1)):raise_on_error()
    end, { buf = ev.buf, desc = 'Select frame' })
  end
  self:update_views()
end

--- Goes to the window of a buffer, also in another tab page.
---
--- @param buf integer
--- @return boolean # false if there is none
local function goto_buf(buf)
  return fn.win_gotoid(fn.win_findbuf(buf)[1] or -1) == 1
end

--- @param focus boolean
function Session:open_program(focus)
  if not self.program_buf then
    return
  elseif #fn.win_findbuf(self.program_buf) == 0 then
    local win = fn.win_findbuf(self.gdb_buf)[1] or 0
    api.nvim_open_win(self.program_buf, false, { split = 'above', win = win })
  end
  if focus then
    goto_buf(self.program_buf)
  end
end

--- Shows a file in the source window.
---
--- @param fname string
--- @param lnum integer
function Session:show_source(fname, lnum)
  if fn.win_gotoid(self.source_win) == 0 then
    vim.cmd.new()
  end
  if api.nvim_buf_get_name(0) ~= vim.fs.normalize(fname) then
    -- Open the file read-only instead of showing the ATTENTION prompt, since it is unlikely that the
    -- user wants to edit it.
    local autocmd = api.nvim_create_autocmd('SwapExists', {
      callback = function()
        vim.v.swapchoice = 'o'
      end,
    })
    local cmd = vim.bo.modified and 'split' or 'edit'
    local ok, err = pcall(vim.cmd[cmd], { fname, magic = { file = false } })
    api.nvim_del_autocmd(autocmd)
    if not ok then
      echoerr(tostring(err))
    end
  end
  self.source_win = api.nvim_get_current_win()
  lnum = math.min(lnum, api.nvim_buf_line_count(0))
  api.nvim_win_set_cursor(0, { lnum, 0 })
  vim.cmd('normal! zv')
  api.nvim_buf_set_extmark(0, ns_pc, lnum - 1, 0, { line_hl_group = 'debugPC', priority = 110 })
end

local function clear(namespace)
  for _, buf in ipairs(api.nvim_list_bufs()) do
    api.nvim_buf_clear_namespace(buf, namespace, 0, -1)
  end
end

-- Breakpoints -------------------------------------------------------------------------------------

--- Updates the signs of breakpoints in a file, if it is loaded.
---
--- @param fname string
--- @return boolean # false if it is not loaded
function Session:update_signs(fname)
  if fn.bufloaded(fname) == 0 then
    return false
  end
  local buf = fn.bufadd(fname)
  local line_count = api.nvim_buf_line_count(buf)
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for id, locations in pairs(self.breakpoints) do
    for _, location in ipairs(locations) do
      if location.fname == fname and location.lnum <= line_count then
        api.nvim_buf_set_extmark(buf, ns, location.lnum - 1, 0, {
          sign_text = id > 99 and '9+' or tostring(id),
          sign_hl_group = location.is_enabled and 'debugBreakpoint' or 'debugBreakpointDisabled',
          priority = 110,
        })
      end
    end
  end
  return true
end

--- Handles a new, modified or deleted breakpoint.
---
--- @param id integer
--- @param locations termdebug.Location[]
function Session:set_locations(id, locations)
  local old = self.breakpoints[id] or {}
  self.breakpoints[id] = locations[1] and locations or nil
  for _, location in ipairs(vim.list_extend(old, locations)) do
    self:update_signs(location.fname)
  end
  self:update_views()
end

--- @param results table<string|integer, any>
--- @return termdebug.Location[]
local function get_locations(results)
  local bkpt = results.bkpt
  local ret = {} --- @type termdebug.Location[]
  -- Breakpoints with several locations have a list, or additional values before gdb 13.
  for _, item in ipairs(vim.list_extend({ bkpt }, bkpt.locations or results)) do
    if item.fullname and item.line then -- Not for watchpoints
      ret[#ret + 1] = {
        fname = vim.fs.normalize(item.fullname),
        lnum = tonumber(item.line) --[[@as integer]],
        is_enabled = item.enabled ~= 'n' and bkpt.enabled ~= 'n',
      }
    end
  end
  return ret
end

--- @param args string Like for gdb, but without a location it is the cursor position.
--- @param is_temporary boolean
function Session:set_breakpoint(args, is_temporary)
  local cond = args:match('^if%s+(.+)')
  local cmd --- @type string
  if args ~= '' and not cond then
    cmd = '-interpreter-exec console ' .. quote((is_temporary and 'tbreak ' or 'break ') .. args)
  else
    cmd = ('-break-insert %s%s--source %s --line %d'):format(
      is_temporary and '-t ' or '',
      cond and ('-c %s '):format(quote(cond)) or '',
      quote(api.nvim_buf_get_name(0)),
      fn.line('.')
    )
  end
  self:while_stopped(function()
    self:send(cmd)
  end)
end

--- Deletes the breakpoints at the cursor.
---
--- @return boolean # false if there are none
function Session:clear_breakpoints()
  local fname, lnum = api.nvim_buf_get_name(0), fn.line('.')
  local ids = {} --- @type integer[]
  for id, locations in pairs(self.breakpoints) do
    for _, location in ipairs(locations) do
      if location.fname == fname and location.lnum == lnum then
        ids[#ids + 1] = id
        break
      end
    end
  end
  if ids[1] then
    self:while_stopped(function()
      self:execute('delete ' .. table.concat(ids, ' '))
    end)
  end
  return ids[1] ~= nil
end

-- Evaluation --------------------------------------------------------------------------------------

--- Evaluates an expression and shows the result.
---
--- @async
--- @param expr string
function Session:evaluate(expr)
  local cmd = '-data-evaluate-expression '
  local result = self:request(cmd .. quote(expr))
  local value = result.value --- @type string?
  if not value then
    if result.msg then
      echoerr(result.msg)
    end
    return
  end
  local text = ('%s: %s'):format(expr, value)
  if value:find('^0x') and value ~= '0x0' and not value:find('"$') then
    -- Looks like a pointer, also display what it points to.
    local target = self:request(cmd .. quote(('*(%s)'):format(expr))).value
    text = target and ('%s = %s'):format(text, target) or text
  end
  -- When used again for the same expression, this goes to the window.
  local opts = { focus_id = 'termdebug ' .. expr }
  vim.lsp.util.open_floating_preview(vim.split(text, '\n'), '', opts)
end

--- @param ev vim.api.keyset.create_user_command.command_args
--- @return string
local function get_expr(ev)
  if ev.args ~= '' then
    return ev.args
  elseif ev.range == 0 then
    return fn.expand('<cexpr>')
  end
  local region = fn.getregion(fn.getpos("'<"), fn.getpos("'>"), { type = fn.visualmode() })
  return vim.trim((table.concat(region, ' '):gsub('%s+', ' ')))
end

-- Messages from gdb -------------------------------------------------------------------------------

--- Handles that the program was stopped or continued, or another frame was selected.
---
--- @param record termdebug.mi.Record
function Session:on_cursor(record)
  local results = record.results
  if record.class == 'stopped' then
    self.stopped = true
    self.running = not vim.startswith(results.reason or '', 'exited')
  elseif record.class == 'running' then
    self.stopped = false
    self.running = true
  end
  clear(ns_pc)
  self.frame = results.frame or {}

  local fname = self.frame.fullname --- @type string?
  local lnum = tonumber(self.frame.line) --[[@as integer?]]
  if fname and lnum and fn.filereadable(fname) == 1 then
    local win = api.nvim_get_current_win()
    self:show_source(fname, lnum)
    fn.win_gotoid(win)
  end
  self:update_views()
end

--- Selects a frame, and shows its position.
---
--- @async
--- @param arg string Argument for the "frame" command
function Session:select_frame(arg)
  local err = self:request('-interpreter-exec console ' .. quote('frame ' .. arg)).msg
  if err then
    echoerr(err)
    return
  end
  -- gdb gives the position only if another frame is selected.
  local results = self:request('-stack-info-frame')
  self:on_cursor({ kind = '=', class = 'thread-selected', results = results })
end

--- Adds output of gdb above the current prompt.
---
--- @param text string May end with a partial line.
function Session:print(text)
  local lines = vim.split(self.console .. text:gsub('\27%[[%d;]*m', ''), '\n')
  self.console = table.remove(lines)
  fn.prompt_appendbuf(self.gdb_buf, lines)
end

--- @param record termdebug.mi.Record
function Session:on_record(record)
  local class, results = record.class, record.results
  local done = self.pending[record.token]
  if done then
    self.pending[record.token] = nil
    done(results)
  elseif record.kind == '~' and self.use_prompt then
    self:print(record.text --[[@as string]])
  elseif
    class == 'stopped'
    or class == 'thread-selected'
    or class == 'running' and record.kind == '*'
  then
    self:on_cursor(record)
  elseif results.bkpt then -- After "-break-insert", "breakpoint-created" or "breakpoint-modified"
    local id = tonumber(results.bkpt.number) --[[@as integer]]
    self:set_locations(id, get_locations(results))
  elseif class == 'breakpoint-deleted' then
    self:set_locations(tonumber(results.id) --[[@as integer]], {})
  elseif class == 'thread-group-started' then
    self.pid = tonumber(results.pid) --[[@as integer?]]
  elseif class == 'error' and results.msg then
    echoerr(results.msg)
  end
end

--- Creates a callback for the output of gdb. Handles partial lines, see |channel-lines|.
---
--- @return fun(job: integer, data: string[])
function Session:output_handler()
  local partial = ''
  return function(_, data)
    data[1] = partial .. data[1]
    partial = table.remove(data)
    for _, line in ipairs(data) do
      local record = mi.parse((line:gsub('\r$', '')))
      if record and self == current then
        self:on_record(record)
      end
    end
  end
end

-- Commands ----------------------------------------------------------------------------------------

--- @alias termdebug.Handler fun(s: termdebug.Session, ev: vim.api.keyset.create_user_command.command_args)

--- @param cmd string
--- @return termdebug.Handler
local function resume(cmd)
  return function(s)
    s:resume(cmd)
  end
end

--- @param cmd string "up" or "down"
--- @return termdebug.Handler
local function move_frame(cmd)
  return function(s, ev)
    s:execute(('%s %d'):format(cmd, ev.count))
  end
end

--- @param name string
--- @return termdebug.Handler
local function open_view(name)
  return function(_, ev)
    if not goto_buf(fn.bufnr(scheme .. name)) then
      vim.cmd.split({ scheme .. name, mods = ev.smods })
    end
  end
end

--- @type table<string, [termdebug.Handler, vim.api.keyset.user_command?]>
local commands = {
  Step = { resume('-exec-step') },
  Over = { resume('-exec-next') },
  Finish = { resume('-exec-finish') },
  Up = { move_frame('up'), { count = 1 } },
  Down = { move_frame('down'), { count = 1 } },
  Frame = {
    function(s, ev)
      local arg = ev.args
      if arg:find('^0x%x+$') then
        arg = 'address ' .. arg
      elseif arg ~= '' and not arg:find('^%d+$') then
        arg = 'function ' .. arg
      end
      async.run(s.select_frame, s, arg):raise_on_error()
    end,
    { nargs = '?' },
  },
  Stop = { Session.stop },
  Continue = { Session.continue },
  Asm = { open_view('asm') },
  Var = { open_view('variables') },
  Stack = { open_view('stack') },
  Breakpoints = { open_view('breakpoints') },
  Break = {
    function(s, ev)
      s:set_breakpoint(ev.args, false)
    end,
    { nargs = '?' },
  },
  Tbreak = {
    function(s, ev)
      s:set_breakpoint(ev.args, true)
    end,
    { nargs = '?' },
  },
  Clear = { Session.clear_breakpoints },
  ToggleBreak = {
    function(s)
      if not s:clear_breakpoints() then
        s:set_breakpoint('', false)
      end
    end,
  },
  Until = {
    function(s, ev)
      local location = ('%s:%d'):format(api.nvim_buf_get_name(0), fn.line('.'))
      s:resume('-exec-until ' .. (ev.args ~= '' and ev.args or location))
    end,
    { nargs = '?' },
  },
  Run = {
    function(s, ev)
      if ev.args ~= '' then
        s:send('-exec-arguments ' .. ev.args)
      end
      s:resume('-exec-run')
    end,
    { nargs = '*' },
  },
  Evaluate = {
    function(s, ev)
      async.run(s.evaluate, s, get_expr(ev)):raise_on_error()
    end,
    { nargs = '*', range = true },
  },
  Gdb = {
    function(s)
      goto_buf(s.gdb_buf)
    end,
  },
  Program = {
    function(s)
      s:open_program(true)
    end,
  },
  Source = {
    function(s)
      fn.win_gotoid(s.source_win)
    end,
  },
}

-- Start and end -----------------------------------------------------------------------------------

--- Closes everything that belongs to the session.
function Session:close()
  current = nil
  vim.g.termdebug_is_running = false
  api.nvim_del_augroup_by_id(self.augroup)
  fn.jobstop(self.mi_job)
  local bufs = { self.program_buf }
  for name in pairs(views) do
    bufs[#bufs + 1] = fn.bufnr(scheme .. name)
  end
  -- The terminal buffer of gdb is kept, it may show why gdb ended.
  if self.use_prompt then
    bufs[#bufs + 1] = self.gdb_buf
  end
  for _, buf in pairs(bufs) do
    pcall(api.nvim_buf_delete, buf, { force = true })
  end
end

--- Called when gdb ended.
function Session:on_exit()
  self.gdb_exited = true
  for _, done in pairs(self.pending) do
    done({})
  end
  if not self.is_ready then
    return -- Handled by start().
  end
  do_user_autocmd('TermdebugStopPre')
  for name in pairs(commands) do
    pcall(api.nvim_del_user_command, name)
  end
  clear(ns)
  clear(ns_pc)
  self:close()
  do_user_autocmd('TermdebugStopPost')
end

--- Opens a terminal without a job.
---
--- @param opts table
--- @return integer job
--- @return string pty
local function open_pty(opts)
  local job = fn.jobstart({ 'tail', '-f', '/dev/null' }, opts)
  return job, api.nvim_get_chan_info(job).pty
end

--- Runs gdb in the current window.
---
--- @param opts termdebug.StartOpts
function Session:open_gdb(opts)
  -- Disable pagination, it causes everything to stop at the gdb. Interpret commands while the target
  -- is running. This should usually only be -exec-interrupt.
  local args = { '-quiet', '-iex', 'set pagination off', '-iex', 'set mi-async on' }
  vim.list_extend(args, { '-iex', 'set breakpoint pending on' })

  if not is_win then
    self.program_buf = api.nvim_create_buf(false, true)
    api.nvim_buf_call(self.program_buf, function()
      local is_shown = false
      local _, pty = open_pty({
        term = true,
        on_stdout = function()
          if not is_shown then
            is_shown = true
            self:open_program(false)
          end
        end,
      })
      vim.list_extend(args, { '-tty', pty })
    end)
  end

  local job_opts = {
    term = not self.use_prompt,
    on_exit = function()
      self:on_exit()
    end,
  }
  if self.use_prompt then
    vim.list_extend(args, { '--interpreter=mi2', '-iex', 'set print pretty on' })
    if is_win then
      vim.list_extend(args, { '-iex', 'set new-console on' })
    end
    job_opts.on_stdout = self:output_handler()
    job_opts.env = { TERM = 'xterm-256color' } -- For the program
    vim.bo.buftype = 'prompt'
    api.nvim_buf_set_name(0, scheme .. 'gdb')
    fn.prompt_setprompt(self.gdb_buf, '(gdb) ')
    fn.prompt_setcallback(self.gdb_buf, function(text)
      self:type(text)
    end)
    fn.prompt_setinterrupt(self.gdb_buf, function()
      self:stop()
    end)
    api.nvim_create_autocmd('BufUnload', {
      group = self.augroup,
      buffer = self.gdb_buf,
      callback = function()
        fn.jobstop(self.gdb_job)
      end,
    })
  else
    local job, pty = open_pty({ pty = true, on_stdout = self:output_handler() })
    self.mi_job = job
    vim.list_extend(args, { '-ex', 'new-ui mi ' .. pty })
  end

  vim.list_extend(args, opts.args)
  local command = (vim.g.termdebug_config or {}).command or 'gdb'
  local cmd = type(command) == 'function' and command(args)
    or vim.iter({ command, args }):flatten():totable()
  self.gdb_job = fn.jobstart(cmd, job_opts)
  if self.use_prompt then
    self.mi_job = self.gdb_job
    vim.cmd.startinsert()
  end
  vim.bo.filetype = 'termdebug'
end

--- Waits until gdb is ready, and sets up everything.
---
--- @async
--- @param opts termdebug.StartOpts
function Session:start(opts)
  if not self:request('-list-features').features then
    echoerr('gdb exited unexpectedly')
    self:close()
    return
  end
  self.is_ready = true
  for name, command in pairs(commands) do
    api.nvim_create_user_command(name, function(ev)
      command[1](self, ev)
    end, command[2] or { bar = true })
  end
  api.nvim_create_autocmd('BufRead', {
    group = self.augroup,
    desc = 'Show breakpoints in the file',
    callback = function(ev)
      self:update_signs(api.nvim_buf_get_name(ev.buf))
    end,
  })
  api.nvim_create_autocmd('BufReadCmd', {
    group = self.augroup,
    pattern = scheme .. '*',
    desc = 'Show information from gdb',
    callback = function(ev)
      self:read_view(ev)
    end,
  })
  if opts.run then
    self:resume('-exec-run')
  end
  vim.g.termdebug_is_running = true
  do_user_autocmd('TermdebugStartPost')
end

--- @param opts termdebug.StartOpts
function M.start(opts)
  if current then
    echoerr('Debugger is already running')
    return
  end
  do_user_autocmd('TermdebugStartPre')

  local use_prompt = (vim.g.termdebug_config or {}).use_prompt
  local s = setmetatable({
    use_prompt = is_win or use_prompt == true or use_prompt == 1,
    is_ready = false,
    gdb_job = 0,
    gdb_exited = false,
    mi_job = 0,
    last_token = 0,
    pending = {},
    console = '',
    running = false,
    stopped = true,
    frame = {},
    source_win = api.nvim_get_current_win(),
    breakpoints = {},
    augroup = api.nvim_create_augroup('nvim.termdebug.session', {}),
  }, Session)
  current = s
  vim.cmd.new({ mods = opts.mods })
  s.gdb_buf = api.nvim_get_current_buf()
  local ok, err = pcall(s.open_gdb, s, opts)
  if not ok then
    echoerr(tostring(err))
    s:close()
    vim.cmd.close()
    return
  end
  -- Reading symbols can take long, and gdb may ask something. Then continue in the background.
  local task = async.run(s.start, s, opts):raise_on_error()
  if not task:pwait(1000) and s == current then
    api.nvim_echo({ { 'Waiting for gdb…' } }, true, {})
  end
end

return M
