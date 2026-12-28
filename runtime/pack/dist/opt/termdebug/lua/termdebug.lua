--- Debugger plugin using gdb.
---
--- Originally written in Vimscript by Bram Moolenaar.
--- Copyright: Vim license applies, see ":help license"
---
--- Note: At least GDB 7.12 is needed, because this provides the frame= response in MI
--- thread-selected events we need to sync stack to file.
---
--- There are two ways to run gdb:
--- - In a terminal window; used if possible, does not work on MS-Windows. Opens two visible terminal
---   windows, one with a pty for the debugged program, and one which runs gdb. Another (hidden) pty
---   is used for communication with gdb.
--- - Using a "prompt" buffer to communicate with gdb, which runs as a job. On Unix another terminal
---   window is opened to run the debugged program, on MS-Windows a separate console.
---
--- For both the current window is used to view source code and shows the current statement from gdb.
---
--- The communication with gdb uses GDB/MI. See:
--- https://sourceware.org/gdb/current/onlinedocs/gdb/GDB_002fMI.html

local api, fn, async = vim.api, vim.fn, vim.async
local mi = require('termdebug.mi')

local M = {}

local sign_group = 'TermDebug'
local pc_id = 12
local asm_id = 13
local break_id = 14 -- Breakpoint number is added to this.

--- @class termdebug.Location
--- @field id integer Number of the breakpoint
--- @field fname string
--- @field lnum integer
--- @field sign_id integer

--- @class termdebug.Listing Window which shows information from gdb. -1 if it does not exist.
--- @field win integer
--- @field buf integer

--- @class termdebug.StartOpts
--- @field gdb_args string[]
--- @field proc_args string[]
--- @field run? boolean Run the program.

--- @class termdebug.Session
--- @field use_prompt boolean
--- @field is_ready boolean
--- @field gdb_job integer
--- @field gdb_exited boolean
--- @field mi_job integer Job for GDB/MI: gdb, or the hidden pty
--- @field last_token integer
--- @field pending table<integer, fun(results: table<string|integer, any>)> Requests without a result
--- @field pid integer Process ID of the debugged program
--- @field stopped boolean
--- @field running boolean
--- @field vertical boolean
--- @field saved_columns? integer
--- @field sourcewin integer
--- @field gdbwin integer
--- @field gdbbuf integer
--- @field ptywin integer
--- @field ptybuf integer
--- @field asm termdebug.Listing
--- @field var termdebug.Listing
--- @field asm_addr? string Address of the current instruction
--- @field console string Text for the prompt buffer without end of line
--- @field breakpoints table<string, termdebug.Location> Locations of breakpoints by name of the sign
--- @field signs table<string, true> Names of defined signs
--- @field signcolumns table<integer, any> Original 'signcolumn' of each buffer
--- @field keymaps table<string, table> Original mappings
--- @field mousemodel? any
--- @field augroup integer
local Session = {}
Session.__index = Session

local current --- @type termdebug.Session?
local eval_win = -1

--- @param msg string
local function echoerr(msg)
  -- Messages of newer gdb contain escape sequences for colors.
  msg = msg:gsub('\27%[[%d;]*m', '')
  api.nvim_echo({ { '[termdebug] ' .. msg, 'ErrorMsg' } }, true, {})
end

--- @param msg string
local function echomsg(msg)
  api.nvim_echo({ { msg } }, true, {})
end

--- @param event string
local function do_user_autocmd(event)
  api.nvim_exec_autocmds('User', { pattern = event, modeline = false })
end

--- Variables which are used if g:termdebug_config does not exist.
local deprecated = {
  command = 'termdebugger',
  disasm_window = 'termdebug_disasm_window',
  map_K = 'termdebug_map_K',
  popup = 'termdebug_popup',
  use_prompt = 'termdebug_use_prompt',
  variables_window = 'termdebug_variables_window',
  wide = 'termdebug_wide',
}

--- @param name string
local function config(name)
  local c = vim.g.termdebug_config
  if c then
    return c[name]
  end
  return deprecated[name] and vim.g[deprecated[name]]
end

--- @param name string
--- @param default? boolean
--- @return boolean
local function is_enabled(name, default)
  local value = config(name)
  if value == nil then
    return default or false
  end
  return value ~= 0 and value ~= false
end

--- Calls a function in g:termdebug_config, if it exists.
---
--- @param name string
--- @param ... string|string[]
--- @return string[]?
local function call_config(name, ...)
  -- Vimscript functions are lost in vim.g, and nvim_call_dict_function() does not support lambdas.
  if fn.exists('g:termdebug_config.' .. name) == 0 then
    return nil
  end
  return fn.eval(('call(g:termdebug_config.%s, %s)'):format(name, fn.string({ ... })))
end

--- Gets the command to execute the debugger.
---
--- @param ... string Arguments
--- @return string[]
local function get_command(...)
  local cmd = config('command') or 'gdb'
  return vim.list_extend(type(cmd) == 'table' and cmd or { cmd }, { ... })
end

--- @param s string
--- @return string
local function quote_arg(s)
  return '"' .. s:gsub('[\\"]', '\\%0') .. '"'
end

--- @param win integer
--- @return boolean
local function goto_win(win)
  return fn.win_gotoid(win) == 1
end

-- Communication -----------------------------------------------------------------------------------

--- Sends a GDB/MI command. Shows a message if it fails.
---
--- @param cmd string
function Session:send(cmd)
  fn.chansend(self.mi_job, cmd .. '\n')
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

--- Types a command into the gdb window.
---
--- @param cmd string
function Session:type(cmd)
  fn.chansend(self.gdb_job, cmd .. (self.use_prompt and '\n' or '\r'))
end

--- Sends a command that resumes the program. If the program isn't stopped the command is not sent
--- (to avoid a repeated command to cause trouble).
---
--- @param cmd string
function Session:resume(cmd)
  if self.stopped then
    -- Reset this here, it may take a bit of time before we get a response.
    self.stopped = false
    self:send(cmd)
  end
end

function Session:stop()
  if not self.use_prompt then
    self:send('-exec-interrupt')
  elseif fn.has('win32') == 0 then
    vim.uv.kill(fn.jobpid(self.gdb_job), 'sigint')
  elseif self.pid == 0 then
    echoerr('Cannot interrupt gdb, did not find a process ID')
  else
    -- Stopping the job does not work on MS-Windows, need to send SIGTRAP to the debugger program so
    -- that gdb responds again.
    fn.debugbreak(self.pid)
  end
end

function Session:continue()
  -- Using -exec-continue results in CTRL-C in the gdb window not working.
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
  elseif s.use_prompt then
    s:type(cmd)
  else
    s:while_stopped(function()
      s:type(cmd)
    end)
  end
end

-- Windows -----------------------------------------------------------------------------------------

function Session:goto_source()
  if not goto_win(self.sourcewin) then
    vim.cmd.new()
    self.sourcewin = api.nvim_get_current_win()
  end
end

function Session:goto_gdb()
  goto_win(self.gdbwin)
end

function Session:goto_program()
  if fn.has('win32') == 0 then
    goto_win(self.ptywin)
  elseif fn.executable('powershell') == 1 then
    local script = 'add-type -AssemblyName microsoft.VisualBasic;'
      .. '[Microsoft.VisualBasic.Interaction]::AppActivate(%d);'
    vim.system({ 'powershell', '-Command', script:format(self.pid) })
  end
end

--- Goes to the window of a listing, or creates it.
---
--- @param listing termdebug.Listing
--- @param name string Name of the buffer
--- @param option string
function Session:goto_listing(listing, name, option)
  if goto_win(listing.win) then
    return
  end

  local has_source = goto_win(self.sourcewin)
  local is_wide = has_source and api.nvim_win_get_width(0) > 78 + 60
  -- The deprecated variable can also be the height.
  local height = config(option .. '_height') or not vim.g.termdebug_config and config(option)
  local lines = tonumber(height) --[[@as integer?]]
  listing.buf = api.nvim_create_buf(false, true)
  listing.win = api.nvim_open_win(listing.buf, true, {
    split = is_wide and (vim.o.splitright and 'right' or 'left')
      or has_source and 'below'
      or 'above',
    width = is_wide and 60 or nil,
    height = not is_wide and lines and lines > 1 and lines or nil,
  })
  vim.bo.bufhidden = 'wipe'
  vim.wo[0][0].wrap = false
  vim.wo[0][0].signcolumn = 'no'

  if fn.empty(fn.glob(name)) == 1 then
    api.nvim_buf_set_name(listing.buf, name)
  else
    echoerr(
      ("You have a file/folder named '%s'. "):format(name)
        .. 'Please exit and rename it because Termdebug may not work as expected.'
    )
  end
end

--- Shows the current instruction in the disassembly.
---
--- @param addr string
--- @return boolean # false if it is not in the disassembly
function Session:show_instruction(addr)
  for lnum, line in ipairs(api.nvim_buf_get_lines(self.asm.buf, 0, -1, false)) do
    if vim.startswith(line, addr) then
      api.nvim_win_set_cursor(self.asm.win, { lnum, 0 })
      fn.sign_unplace(sign_group, { id = asm_id })
      fn.sign_place(asm_id, sign_group, 'debugPC', self.asm.buf, { lnum = lnum })
      return true
    end
  end
  return false
end

--- Shows the current instruction in the disassembly, after requesting it from gdb if necessary.
---
--- @async
function Session:update_asm()
  local addr = self.asm_addr
  if not addr or not api.nvim_win_is_valid(self.asm.win) or self:show_instruction(addr) then
    return
  end
  -- Gets the whole function. This fails if gdb does not find it, or is too old.
  local insns = self:request(('-data-disassemble -a %s -- 0'):format(addr)).asm_insns
    or self:request(('-data-disassemble -s %s -e %s+100 -- 0'):format(addr, addr)).asm_insns
  if insns and api.nvim_win_is_valid(self.asm.win) then
    local lines = vim.tbl_map(function(insn)
      return ('%s <+%s>: %s'):format(insn.address, insn.offset or '?', insn.inst:gsub('\t', ' '))
    end, insns)
    api.nvim_buf_set_lines(self.asm.buf, 0, -1, false, lines)
    vim.bo[self.asm.buf].filetype = 'asm'
    self:show_instruction(addr)
  end
end

--- @async
function Session:update_variables()
  if not api.nvim_win_is_valid(self.var.win) then
    return
  end
  local variables = self:request('-stack-list-variables 2').variables
  if not variables or not api.nvim_buf_is_valid(self.var.buf) then
    return
  end
  table.insert(variables, 1, { type = 'Type', name = 'Name', value = 'Value' })
  local lines = vim.tbl_map(function(var)
    -- The type may be a url-like string, show only the tail.
    local type = fn.fnamemodify(var.type or '', ':t')
    local line = ('%-19s %-19s %s'):format(type, var.name, var.value or 'Complex value')
    return (line:gsub('\n', ' '))
  end, variables)
  api.nvim_buf_set_lines(self.var.buf, 0, -1, false, lines)
end

--- Updates the disassembly and the variables, if these are visible and the program is stopped.
function Session:update_listings()
  if not self.running or not self.stopped then
    return
  end
  async.run(self.update_asm, self):raise_on_error()
  async.run(self.update_variables, self):raise_on_error()
end

function Session:goto_asm()
  self:goto_listing(self.asm, 'Termdebug-asm-listing', 'disasm_window')
  vim.wo[0][0].number = true
  self:update_listings()
end

function Session:goto_var()
  self:goto_listing(self.var, 'Termdebug-variables-listing', 'variables_window')
  self:update_listings()
end

-- Breakpoints -------------------------------------------------------------------------------------

--- @param name string Name of the sign
--- @param id integer
--- @param is_disabled boolean
function Session:define_sign(name, id, is_disabled)
  local label = (config('signs') or {})[id] or config('sign') or ''
  if label == '' then
    if is_enabled('sign_decimal') then
      label = id > 99 and '9+' or ('%02d'):format(id)
    else
      label = id > 255 and 'F+' or ('%02X'):format(id)
    end
  end
  fn.sign_define(name, {
    text = fn.slice(label, 0, 2),
    texthl = is_disabled and 'debugBreakpointDisabled' or 'debugBreakpoint',
  })
  self.signs[name] = true
end

--- Places the signs of breakpoints in a file, if it is loaded.
---
--- @param fname string
function Session:place_signs(fname)
  if fn.bufloaded(fname) == 1 then
    for name, location in pairs(self.breakpoints) do
      if location.fname == fname then
        local opts = { lnum = location.lnum, priority = 110 }
        fn.sign_place(location.sign_id, sign_group, name, fn.bufadd(fname), opts)
      end
    end
  end
end

--- Removes a breakpoint and its signs.
---
--- @param id integer
--- @return boolean # false if it does not exist
function Session:remove_breakpoint(id)
  local is_found = false
  for name, location in pairs(self.breakpoints) do
    if location.id == id then
      fn.sign_unplace(sign_group, { id = location.sign_id })
      self.breakpoints[name] = nil
      is_found = true
    end
  end
  return is_found
end

-- White space does not end a word in quotes or after a backslash.
local breakpoint_args = vim.re.compile([[
  args      <- {| {:location: {(!rest word)*} :} rest |}
  rest      <- thread? condition? !.
  thread    <- 'thread' space {:thread: [0-9]+ :} (space / !.)
  condition <- 'if' space {:condition: .+ :}
  word      <- ('\' . / '"' ('\' . / [^"])* '"'? / !space .)+ space?
  space     <- %s+
]])

--- Gets the GDB/MI command for ":Break {args}".
---
--- @param args string
--- @param is_temporary boolean
--- @return string
function M._breakpoint_command(args, is_temporary)
  local parsed = breakpoint_args:match(vim.trim(args))
  local location = vim.trim(parsed.location)
  return '-break-insert '
    .. (is_temporary and '-t ' or '')
    .. (parsed.thread and ('-p %s '):format(parsed.thread) or '')
    .. (parsed.condition and ('-c %s '):format(quote_arg(parsed.condition)) or '')
    .. (
      location ~= '' and location
      or ('--source %s --line %d'):format(quote_arg(fn.expand('%:p')), fn.line('.'))
    )
end

--- @param args string
--- @param is_temporary boolean
function Session:set_breakpoint(args, is_temporary)
  local cmd = M._breakpoint_command(args, is_temporary)
  -- Setting a breakpoint may not work while the program is running.
  self:while_stopped(function()
    self:send(cmd)
  end)
end

--- Deletes the first breakpoint at the cursor.
---
--- @return boolean # false if there is none
function Session:clear_breakpoint()
  local fname, lnum = fn.expand('%:p'), fn.line('.')
  local id --- @type integer?
  for _, location in pairs(self.breakpoints) do
    if location.fname == fname and location.lnum == lnum then
      id = math.min(id or location.id, location.id)
    end
  end
  if not id then
    return false
  end
  -- Assume this always works, the reply is simply "^done".
  self:send('-break-delete ' .. id)
  self:remove_breakpoint(id)
  echomsg(('Breakpoint %d cleared from line %d.'):format(id, lnum))
  return true
end

-- Evaluation --------------------------------------------------------------------------------------

--- Cleans up an expression that may be from a range (newlines and surrounding whitespace). As it can
--- also be used for assignments this may not change the "content" parts (like replacing contained
--- spaces).
---
--- @param expr string
--- @return string
local function cleanup_expr(expr)
  expr = expr:gsub('%s', ' ')
  if vim.bo.filetype == 'cobol' then
    -- - A semicolon may be used instead of a space.
    -- - A trailing comma or period is ignored as it commonly separates/ends multiple expr.
    expr = expr:gsub(';', ' '):gsub('[,.]+ *$', '')
  end
  return vim.trim(expr)
end

--- @param text string
local function show_float(text)
  _, eval_win = vim.lsp.util.open_floating_preview(vim.split(text, '\n', { trimempty = true }), '')
end

--- Evaluates an expression and shows the result.
---
--- @async
--- @param expr string
function Session:evaluate(expr)
  local cmd = '-data-evaluate-expression '
  local result = self:request(cmd .. quote_arg(expr))
  local value = result.value --- @type string?
  if not value then
    if result.msg then
      echoerr(result.msg)
    end
    return
  end

  -- Remove text that is likely an assignment, but not from "likely" boolean expressions.
  local name = expr:find('[=!<>]=') and expr or expr:gsub(' *=.*', '')
  local text = ('%s: %s'):format(name, value)
  show_float(text)
  if value:find('^0x') and value ~= '0x0' and not value:find('"$') and name:sub(1, 1) ~= '*' then
    -- Looks like a pointer, also display what it points to.
    local target = self:request(cmd .. quote_arg('*' .. name)).value
    if target then
      show_float(('%s = %s'):format(text, target))
    end
  end
end

--- Evaluates what is specified, or under the cursor.
---
--- @param ev vim.api.keyset.create_user_command.command_args
function Session:on_evaluate(ev)
  if ev.range == 0 and ev.args == '' and api.nvim_win_is_valid(eval_win) then
    api.nvim_set_current_win(eval_win)
    return
  end
  local expr --- @type string
  if ev.args ~= '' then
    expr = cleanup_expr(ev.args):gsub('"([^"]*)": *', '%1=')
  elseif ev.range == 2 then
    local region = fn.getregion(fn.getpos("'<"), fn.getpos("'>"), { type = fn.visualmode() })
    expr = cleanup_expr(table.concat(region, '\n'))
  else
    expr = fn.expand('<cexpr>')
  end
  async.run(self.evaluate, self, expr):raise_on_error()
end

-- Handlers for messages ---------------------------------------------------------------------------

--- Opens a file in the current window, or in a new one if the current buffer is modified.
---
--- @param fname string
function Session:open_source(fname)
  -- Always open a file read-only instead of showing the ATTENTION prompt, since it is unlikely we
  -- want to edit the file. The file may be changed but not saved, warn for that.
  local autocmd = api.nvim_create_autocmd('SwapExists', {
    callback = function()
      api.nvim_echo({ { 'Warning: file is being edited elsewhere', 'WarningMsg' } }, false, {})
      vim.v.swapchoice = 'o'
    end,
  })
  local cmd = vim.bo.modified and 'split' or 'edit'
  local ok, err = pcall(vim.cmd[cmd], { fname, magic = { file = false } })
  self.sourcewin = api.nvim_get_current_win()
  api.nvim_del_autocmd(autocmd)
  if not ok then
    echoerr(tostring(err))
  end
end

--- Handles stopping and running message from gdb. Updates the sign that shows the current position.
---
--- @param record termdebug.mi.Record
function Session:on_cursor(record)
  local results = record.results
  if record.class == 'stopped' then
    self.stopped = true
    if vim.startswith(results.reason or '', 'exited') then
      self.running = false
    end
  elseif record.class == 'running' then
    self.stopped = false
    self.running = true
  end

  local frame = results.frame or {}
  self.asm_addr = frame.addr or self.asm_addr
  self:update_listings()

  local fname = frame.fullname or '' --- @type string
  local lnum = tonumber(frame.line) --[[@as integer?]]
  if record.class ~= 'running' and lnum and fn.filereadable(fname) == 1 then
    local win = api.nvim_get_current_win()
    self:goto_source()
    if fn.expand('%:p') ~= fn.fnamemodify(fname, ':p') then
      self:open_source(fname)
    end
    local buf = api.nvim_get_current_buf()
    api.nvim_win_set_cursor(0, { math.min(lnum, api.nvim_buf_line_count(buf)), 0 })
    vim.cmd('normal! zv')
    fn.sign_unplace(sign_group, { id = pc_id })
    fn.sign_place(pc_id, sign_group, 'debugPC', buf, { lnum = lnum, priority = 110 })
    self.signcolumns[buf] = self.signcolumns[buf] or vim.wo.signcolumn
    vim.wo[0][0].signcolumn = 'yes'
    goto_win(win)
  elseif not self.stopped or fname ~= '' then
    fn.sign_unplace(sign_group, { id = pc_id })
  end
end

--- Handles a new or modified breakpoint. Updates the sign that shows the breakpoint.
---
--- @param results table<string|integer, any>
--- @param is_modified boolean
function Session:on_breakpoint(results, is_modified)
  local bkpt = results.bkpt
  self:remove_breakpoint(tonumber(bkpt.number) --[[@as integer]])
  if bkpt.pending then
    echomsg(('Breakpoint %s (%s) pending.'):format(bkpt.number, bkpt.pending))
    return
  end

  -- Breakpoints with several locations have a list, or additional values before gdb 13.
  local items = vim.list_extend({ bkpt }, bkpt.locations or results)
  for _, item in ipairs(items) do
    local fname, nr = item.fullname, item.number
    -- A watchpoint does not have a file name.
    if fname and item.line and nr then
      -- Location 0 is the breakpoint itself.
      local id_text, subid_text = nr:match('^(%d+)%.?(%d*)$') --- @type string, string
      local id = tonumber(id_text) --[[@as integer]]
      local subid = tonumber(subid_text) or 0 --[[@as integer]]
      local is_disabled = item.enabled == 'n' or bkpt.enabled == 'n'

      local sign = ('debugBreakpoint%d.%d'):format(id, subid)
      self:define_sign(sign, id, is_disabled)
      self.breakpoints[sign] = {
        id = id,
        fname = fname,
        lnum = tonumber(item.line) --[[@as integer]],
        sign_id = break_id + id * 1000 + subid,
      }
      self:place_signs(fname)

      local action = not is_modified and 'created' or is_disabled and 'disabled' or 'enabled'
      local where = fn.bufloaded(fname) == 1 and '' or ' in ' .. fname
      echomsg(('Breakpoint %s %s%s at line %s.'):format(nr, action, where, item.line))
    end
  end
end

--- Adds output of gdb above the current prompt.
---
--- @param text string May end with a partial line.
function Session:print(text)
  local lines = vim.split(self.console .. text:gsub('\27%[[%d;]*m', ''), '\n')
  self.console = table.remove(lines)
  fn.prompt_appendbuf(self.gdbbuf, lines)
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
  elseif class == 'stopped' or class == 'running' and record.kind == '*' then
    self:on_cursor(record)
  elseif class == 'thread-selected' then
    self:on_cursor(record)
  elseif results.bkpt then -- After "-break-insert", "breakpoint-created" or "breakpoint-modified"
    self:on_breakpoint(results, class == 'breakpoint-modified')
  elseif class == 'breakpoint-deleted' then
    if
      self:remove_breakpoint(tonumber(results.id) --[[@as integer]])
    then
      echomsg(('Breakpoint %s cleared.'):format(results.id))
    end
  elseif class == 'thread-group-started' then
    self.pid = tonumber(results.pid) --[[@as integer?]] or self.pid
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

--- @param cmd string
local function resume(cmd)
  --- @param s termdebug.Session
  return function(s)
    s:resume(cmd)
  end
end

--- @param cmd string "up" or "down"
local function select_frame(cmd)
  --- @param s termdebug.Session
  --- @param ev vim.api.keyset.create_user_command.command_args
  return function(s, ev)
    s:send(('-interpreter-exec console "%s %d"'):format(cmd, ev.count))
  end
end

--- @type table<string, [fun(s: termdebug.Session, ev: vim.api.keyset.create_user_command.command_args), vim.api.keyset.user_command?]>
local commands = {
  Step = { resume('-exec-step') },
  Over = { resume('-exec-next') },
  Finish = { resume('-exec-finish') },
  Up = { select_frame('up'), { count = 1 } },
  Down = { select_frame('down'), { count = 1 } },
  Stop = { Session.stop },
  Continue = { Session.continue },
  Evaluate = { Session.on_evaluate, { nargs = '*', range = true } },
  Gdb = { Session.goto_gdb },
  Program = { Session.goto_program },
  Source = { Session.goto_source },
  Asm = { Session.goto_asm },
  Var = { Session.goto_var },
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
  ToggleBreak = {
    function(s)
      if not s:clear_breakpoint() then
        s:set_breakpoint('', false)
        return
      end
      while s:clear_breakpoint() do
      end
    end,
  },
  Clear = {
    function(s)
      if not s:clear_breakpoint() then
        echomsg(('No breakpoint to remove at line %d.'):format(fn.line('.')))
      end
    end,
  },
  Until = {
    function(s, ev)
      -- This is parsed like in the console, where quotes can not be escaped.
      local location = ('%s:%d'):format(fn.expand('%:p'), fn.line('.'))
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
  Arguments = {
    function(s, ev)
      s:send('-exec-arguments ' .. ev.args)
    end,
    { nargs = '*' },
  },
  RunOrContinue = {
    function(s)
      if s.running then
        s:continue()
      else
        s:resume('-exec-run')
      end
    end,
  },
  Frame = {
    function(s, ev)
      -- Do not use -stack-select-frame, because the "frame" command allows for more formats.
      local arg = ev.args
      if arg:find('^0x%x+$') then
        arg = 'address ' .. arg
      elseif arg ~= '' and not arg:find('^%d+$') then
        arg = 'function ' .. arg
      end
      async
        .run(function()
          local err = s:request('-interpreter-exec console ' .. quote_arg('frame ' .. arg)).msg
          if err then
            echoerr(err)
            return
          end
          -- gdb gives the position only if another frame is selected.
          local results = s:request('-stack-info-frame')
          s:on_cursor({ kind = '=', class = 'thread-selected', results = results })
        end)
        :raise_on_error()
    end,
    { nargs = '*' },
  },
}

--- Installs commands and mappings to control the debugger.
function Session:install_commands()
  for name, command in pairs(commands) do
    api.nvim_create_user_command(name, function(ev)
      command[1](self, ev)
    end, command[2] or {})
  end

  for lhs, map in pairs({
    K = { 'map_K', ':Evaluate<CR>' },
    ['+'] = { 'map_plus', "<Cmd>execute v:count1 .. 'Up'<CR>" },
    ['-'] = { 'map_minus', "<Cmd>execute v:count1 .. 'Down'<CR>" },
  }) do
    local saved = fn.maparg(lhs, 'n', false, true)
    if is_enabled(map[1], true) and saved.buffer ~= 1 then
      self.keymaps[lhs] = saved
      api.nvim_set_keymap('n', lhs, map[2], { noremap = true })
    end
  end

  if vim.o.mouse ~= '' and is_enabled('popup', true) then
    self.mousemodel = vim.o.mousemodel
    vim.o.mousemodel = 'popup_setpos'
    vim.cmd([[
      anoremenu 1.200 PopUp.-SEP3-              <Nop>
      anoremenu 1.210 PopUp.Set\ breakpoint     :Break<CR>
      anoremenu 1.220 PopUp.Clear\ breakpoint   :Clear<CR>
      anoremenu 1.230 PopUp.Run\ until          :Until<CR>
      anoremenu 1.240 PopUp.Evaluate            :Evaluate<CR>
    ]])
  end
end

function Session:delete_commands()
  for name in pairs(commands) do
    pcall(api.nvim_del_user_command, name)
  end
  for lhs, saved in pairs(self.keymaps) do
    pcall(api.nvim_del_keymap, 'n', lhs)
    if next(saved) then
      fn.mapset(saved)
    end
  end
  if self.mousemodel then
    vim.o.mousemodel = self.mousemodel
    vim.cmd([[
      aunmenu PopUp.-SEP3-
      aunmenu PopUp.Set\ breakpoint
      aunmenu PopUp.Clear\ breakpoint
      aunmenu PopUp.Run\ until
      aunmenu PopUp.Evaluate
    ]])
  end
end

-- Start and end -----------------------------------------------------------------------------------

--- Closes everything that belongs to the session.
function Session:close()
  current = nil
  fn.sign_unplace(sign_group)
  fn.sign_undefine('debugPC')
  vim.g.termdebug_is_running = false
  api.nvim_del_augroup_by_id(self.augroup)
  if self.mi_job > 0 then
    fn.jobstop(self.mi_job)
  end
  -- The terminal buffer of gdb is kept, it may show why gdb ended.
  local promptbuf = self.use_prompt and self.gdbbuf or -1
  for _, buf in ipairs({ promptbuf, self.ptybuf, self.asm.buf, self.var.buf }) do
    if api.nvim_buf_is_valid(buf) then
      api.nvim_buf_delete(buf, { force = true })
    end
  end
  if self.saved_columns then
    vim.o.columns = self.saved_columns
  end
end

--- Restores 'signcolumn' in all buffers for which it was set.
function Session:restore_signcolumns()
  if not api.nvim_win_is_valid(self.sourcewin) then
    return
  end
  api.nvim_win_call(self.sourcewin, function()
    local buf = api.nvim_get_current_buf()
    self.signcolumns[buf] = self.signcolumns[buf] or vim.wo.signcolumn
    for b, signcolumn in vim.spairs(self.signcolumns) do
      if api.nvim_buf_is_valid(b) then
        vim.cmd(('keepalt keepjumps buffer! %d'):format(b))
        vim.wo[0][0].signcolumn = signcolumn
      end
    end
    vim.cmd(('keepalt keepjumps buffer! %d'):format(buf))
  end)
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
  local win = api.nvim_get_current_win()
  self:delete_commands()
  for name in pairs(self.signs) do
    fn.sign_undefine(name)
  end
  self:restore_signcolumns()
  self:close()
  goto_win(win)
  do_user_autocmd('TermdebugStopPost')
end

--- Starts a job.
---
--- @param cmd string|string[]
--- @param opts table
--- @param what string Description for messages
--- @return integer? job
local function start_job(cmd, opts, what)
  local job = fn.jobstart(cmd, opts)
  if job > 0 then
    return job
  end
  echoerr('Failed to open ' .. what)
end

--- Runs gdb in the current window.
---
--- @param cmd string[]
--- @param opts table
--- @return boolean # success
function Session:start_gdb(cmd, opts)
  opts.on_exit = function()
    self:on_exit()
  end
  self.gdbwin = api.nvim_get_current_win()
  self.gdbbuf = api.nvim_get_current_buf()
  self.gdb_job = start_job(cmd, opts, 'gdb') or -1
  return self.gdb_job > 0
end

--- Opens a terminal window without a job, to run the debugged program in.
---
--- @return string? pty
function Session:open_program()
  local job = start_job('tail -f /dev/null;#gdb program', { term = true }, 'the program window')
  self.ptybuf = api.nvim_get_current_buf()
  self.ptywin = api.nvim_get_current_win()
  return job and api.nvim_get_chan_info(job).pty
end

local function resize_vertical()
  -- Assuming the source code window will get a signcolumn, use two more columns for that, thus one
  -- less for the terminal window.
  vim.cmd(('vertical resize %d'):format(math.floor(vim.o.columns / 2) - 1))
end

--- Runs gdb in a terminal window.
---
--- @param opts termdebug.StartOpts
--- @return boolean # success
function Session:open_terminal(opts)
  vim.cmd(self.vertical and 'vnew' or 'new')
  local pty = self:open_program()
  if not pty then
    return false
  end
  if self.vertical then
    resize_vertical()
    if self.saved_columns then
      -- If the Vim window was made wider, use the whole left half for the debug windows.
      vim.cmd.wincmd('H')
    end
  end

  -- Create a hidden terminal to communicate with gdb.
  self.mi_job = start_job('tail -f /dev/null;#gdb communication', {
    pty = true,
    on_stdout = self:output_handler(),
  }, 'the communication terminal') or -1
  if self.mi_job <= 0 then
    return false
  end

  -- Avoid the intro message causing a hit-enter prompt, and disable pagination, it causes everything
  -- to stop at the gdb. Interpret commands while the target is running. This should usually only be
  -- exec-interrupt, since many commands don't work properly while the target is running.
  local cmd = call_config('command_add_args', get_command(), pty)
    or get_command('-quiet', '-iex', 'set pagination off', '-iex', 'set mi-async on', '-tty', pty)
  if #opts.proc_args > 0 then
    vim.list_extend(cmd, { '-ex', 'set args ' .. table.concat(opts.proc_args, ' ') })
  end
  vim.list_extend(cmd, { '-ex', 'new-ui mi ' .. api.nvim_get_chan_info(self.mi_job).pty })
  cmd = call_config('command_filter', cmd) or cmd

  vim.cmd.new()
  if not self:start_gdb(vim.list_extend(cmd, opts.gdb_args), { term = true }) then
    return false
  end
  -- This can be used to add mappings.
  vim.bo.filetype = 'termdebug'
  return true
end

--- Runs gdb in a prompt buffer.
---
--- @param opts termdebug.StartOpts
--- @return boolean # success
function Session:open_prompt(opts)
  vim.cmd(self.vertical and 'vnew' or 'new')
  local buf = api.nvim_get_current_buf()
  fn.prompt_setprompt(buf, 'gdb> ')
  vim.bo.buftype = 'prompt'

  if fn.empty(fn.glob('gdb')) == 1 then
    vim.cmd('file gdb')
  elseif fn.empty(fn.glob('Termdebug-gdb-console')) == 1 then
    vim.cmd('file Termdebug-gdb-console')
  else
    echoerr(
      "You have a file/folder named 'gdb' or 'Termdebug-gdb-console'. "
        .. 'Please exit and rename them because Termdebug may not work as expected.'
    )
  end
  fn.prompt_setcallback(buf, function(text)
    self:type(text)
  end)
  fn.prompt_setinterrupt(buf, function()
    self:stop()
  end)
  if self.vertical then
    resize_vertical()
  end

  local cmd = get_command('-quiet', '-iex', 'set pagination off', '-iex', 'set mi-async on')
  -- Directly communicate via mi2.
  vim.list_extend(cmd, { '--interpreter=mi2', unpack(opts.gdb_args) })
  if not self:start_gdb(cmd, { on_stdout = self:output_handler() }) then
    return false
  end
  self.mi_job = self.gdb_job
  api.nvim_create_autocmd('BufUnload', {
    group = self.augroup,
    buffer = buf,
    once = true,
    callback = function()
      fn.jobstop(self.gdb_job)
    end,
  })

  if fn.has('win32') == 1 then
    -- Run in a new console window for maximum compatibility.
    self:send('set new-console on')
  else
    -- Run the debugged program in a terminal window. Open it below the gdb window.
    vim.cmd('belowright new')
    local pty = self:open_program()
    if not pty then
      return false
    end
    self:send('tty ' .. pty)

    -- Since GDB runs in a prompt window, the environment has not been set to match a terminal
    -- window, need to do that now.
    local height = api.nvim_win_get_height(0)
    self:send('set env TERM = xterm-color')
    self:send('set env ROWS = ' .. height)
    self:send('set env LINES = ' .. height)
    self:send('set env COLUMNS = ' .. api.nvim_win_get_width(0))
    self:send('set env COLORS = ' .. fn.eval('&t_Co'))
    self:send('set env VIM_TERMINAL = ' .. vim.v.version)
  end
  self:send('set print pretty on')
  self:send('set breakpoint pending on')
  if #opts.proc_args > 0 then
    self:send('set args ' .. table.concat(opts.proc_args, ' '))
  end
  return true
end

function Session:create_autocmds()
  api.nvim_create_autocmd('BufRead', {
    group = self.augroup,
    desc = 'Show breakpoints in the file',
    callback = function(ev)
      self:place_signs(api.nvim_buf_get_name(ev.buf))
    end,
  })
  api.nvim_create_autocmd('OptionSet', {
    group = self.augroup,
    pattern = 'background',
    callback = function()
      if vim.v.option_old ~= vim.v.option_new then
        local color = vim.v.option_new == 'light' and 'lightblue' or 'darkblue'
        vim.cmd.highlight(('debugPC term=reverse ctermbg=%s guibg=%s'):format(color, color))
      end
    end,
  })
end

--- Waits until gdb is ready, and sets up everything.
---
--- @async
--- @param opts termdebug.StartOpts
function Session:start(opts)
  if not self:request('-list-features').features then
    echoerr(("'%s' exited unexpectedly"):format(get_command()[1]))
    self:close()
    return
  end
  self.is_ready = true

  goto_win(self.sourcewin)
  self:install_commands()
  goto_win(self.gdbwin)
  self:create_autocmds()
  if opts.run then
    self:resume('-exec-run')
    goto_win(self.ptywin)
  elseif self.use_prompt then
    vim.cmd.startinsert()
  end

  local win = api.nvim_get_current_win()
  if is_enabled('disasm_window') then
    self:goto_asm()
  end
  if is_enabled('variables_window') then
    self:goto_var()
  end
  goto_win(win)

  vim.g.termdebug_is_running = true
  do_user_autocmd('TermdebugStartPost')
end

--- @param opts termdebug.StartOpts
function M.start(opts)
  if current then
    echoerr('Terminal debugger already running, cannot run two')
    return
  end
  local cmd = get_command()[1] or ''
  if fn.executable(cmd) == 0 then
    echoerr(('Cannot execute debugger program "%s"'):format(cmd))
    return
  end

  do_user_autocmd('TermdebugStartPre')

  local wide = tonumber(config('wide')) or 0 --[[@as integer]]
  local s = setmetatable({
    use_prompt = is_enabled('use_prompt') or fn.has('win32') == 1,
    is_ready = false,
    gdb_job = -1,
    gdb_exited = false,
    mi_job = -1,
    last_token = 0,
    pending = {},
    pid = 0,
    stopped = true,
    running = false,
    vertical = wide > 0,
    sourcewin = api.nvim_get_current_win(),
    gdbwin = -1,
    gdbbuf = -1,
    ptywin = -1,
    ptybuf = -1,
    asm = { win = -1, buf = -1 },
    var = { win = -1, buf = -1 },
    console = '',
    breakpoints = {},
    signs = {},
    signcolumns = { [api.nvim_get_current_buf()] = vim.wo.signcolumn },
    keymaps = {},
    augroup = api.nvim_create_augroup('nvim.termdebug.session', {}),
  }, Session)
  current = s
  -- Sign used to highlight the line where the program has stopped. There can be only one. The program
  -- can be stopped already when gdb starts.
  fn.sign_define('debugPC', { text = '', linehl = 'debugPC' })
  if wide > vim.o.columns then
    s.saved_columns = vim.o.columns
    vim.o.columns = wide --[[@as integer]]
  end

  local is_open --- @type boolean
  if s.use_prompt then
    is_open = s:open_prompt(opts)
  else
    is_open = s:open_terminal(opts)
  end
  if not is_open then
    s:close()
    return
  end
  -- Reading symbols can take long, and gdb may ask something. Then continue in the background.
  local task = async.run(s.start, s, opts):raise_on_error()
  if not task:pwait(1000) and s == current then
    echomsg('Waiting for gdb…')
  end
end

return M
