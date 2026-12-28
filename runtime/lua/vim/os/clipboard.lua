--- The clipboard provider uses shell commands to communicate with the clipboard.

local M = {}

--- @alias vim.os.clipboard.Copy string[]|fun(lines: string[], regtype: string)
--- @alias vim.os.clipboard.Paste string[]|fun(): any

--- @class (private) vim.os.clipboard.Tool
--- @field name string
--- @field copy table<string, vim.os.clipboard.Copy> By register.
--- @field paste table<string, vim.os.clipboard.Paste> By register.
---
--- The copy process owns the selection: paste the copied text without asking the tool for as long as
--- the process runs.
--- @field cache_enabled boolean

--- @class (private) vim.os.clipboard.Selection
--- @field data [string[], string] Lines and regtype.
--- @field owner? integer Job that owns the selection.

local tool --- @type vim.os.clipboard.Tool?
local err = ''
local did_error = false
local active = false
local selections = {} --- @type table<string, vim.os.clipboard.Selection?>
local queue = {} --- @type { reg: string, cmd: string[], lines: string[] }[] Copies to run.
local running --- @type integer? Job of the current copy.
local did_setup = false

--- @param msg string
local function warn(msg)
  vim.api.nvim_echo({ { 'clipboard: ' .. msg, 'WarningMsg' } }, true, {})
end

--- @param name string
--- @param copy string[]
--- @param paste string[]
--- @param copy_star? string[] Defaults to `copy`.
--- @param paste_star? string[] Defaults to `paste`.
--- @return vim.os.clipboard.Tool
local function cmd_tool(name, copy, paste, copy_star, paste_star)
  return {
    name = name,
    copy = { ['+'] = copy, ['*'] = copy_star or copy },
    paste = { ['+'] = paste, ['*'] = paste_star or paste },
    cache_enabled = true,
  }
end

--- Builtin tools, by their name in |g:clipboard|.
--- @type table<string, fun(): vim.os.clipboard.Tool>
local tools = {
  clip = function()
    return cmd_tool(
      'clip',
      { 'clip' },
      { 'powershell', '-NoProfile', '-NoLogo', '-Command', 'Get-Clipboard' }
    )
  end,
  doitclient = function()
    return cmd_tool('doitclient', { 'doitclient', 'wclip' }, { 'doitclient', 'wclip', '-r' })
  end,
  lemonade = function()
    return cmd_tool('lemonade', { 'lemonade', 'copy' }, { 'lemonade', 'paste' })
  end,
  osc52 = function()
    local osc52 = require('vim.ui.clipboard.osc52')
    return {
      name = 'OSC 52',
      copy = { ['+'] = osc52.copy('+'), ['*'] = osc52.copy('*') },
      paste = { ['+'] = osc52.paste('+'), ['*'] = osc52.paste('*') },
      cache_enabled = false,
    }
  end,
  pbcopy = function()
    local ret = cmd_tool(
      'pbcopy',
      { 'env', '-u', 'LC_ALL', 'LC_CTYPE=UTF-8', 'pbcopy' },
      { 'env', '-u', 'LC_ALL', 'LC_CTYPE=UTF-8', 'pbpaste' }
    )
    ret.cache_enabled = false
    return ret
  end,
  putclip = function()
    return cmd_tool('putclip', { 'putclip' }, { 'getclip' })
  end,
  termux = function()
    return cmd_tool('termux-clipboard', { 'termux-clipboard-set' }, { 'termux-clipboard-get' })
  end,
  tmux = function()
    local version = vim.version.parse(vim.fn.system({ 'tmux', '-V' }))
    return cmd_tool(
      'tmux',
      version and vim.version.ge(version, { 3, 2, 0 }) and { 'tmux', 'load-buffer', '-w', '-' }
        or { 'tmux', 'load-buffer', '-' },
      { 'sh', '-c', 'tmux refresh-client -l && sleep 0.05 && tmux save-buffer -' }
    )
  end,
  wayclip = function()
    return cmd_tool('wayclip', { 'waycopy' }, { 'waypaste' }, { 'waycopy', '-p' }, {
      'waypaste',
      '-p',
    })
  end,
  win32yank = function()
    local exe = 'win32yank.exe'
    if vim.fn.has('wsl') == 1 then
      local path = vim.fn.exepath(exe)
      exe = vim.fn.getftype(path) == 'link' and vim.fn.resolve(path) or exe
    end
    return cmd_tool('win32yank', { exe, '-i', '--crlf' }, { exe, '-o', '--lf' })
  end,
  ['wl-copy'] = function()
    return cmd_tool(
      'wl-copy',
      { 'wl-copy', '--type', 'text/plain' },
      { 'wl-paste', '--no-newline' },
      { 'wl-copy', '--primary', '--type', 'text/plain' },
      { 'wl-paste', '--no-newline', '--primary' }
    )
  end,
  xclip = function()
    return cmd_tool(
      'xclip',
      { 'xclip', '-quiet', '-i', '-selection', 'clipboard' },
      { 'xclip', '-o', '-selection', 'clipboard' },
      { 'xclip', '-quiet', '-i', '-selection', 'primary' },
      { 'xclip', '-o', '-selection', 'primary' }
    )
  end,
  xsel = function()
    return cmd_tool(
      'xsel',
      { 'xsel', '--nodetach', '-i', '-b' },
      { 'xsel', '-o', '-b' },
      { 'xsel', '--nodetach', '-i', '-p' },
      { 'xsel', '-o', '-p' }
    )
  end,
}

--- Tools to look for if g:clipboard is not set, in this order.
--- @type { name: string, exe: string[], env?: string, check?: fun(): boolean }[]
local candidates = {
  { name = 'wl-copy', exe = { 'wl-copy', 'wl-paste' }, env = 'WAYLAND_DISPLAY' },
  { name = 'wayclip', exe = { 'waycopy', 'waypaste' }, env = 'WAYLAND_DISPLAY' },
  {
    name = 'xsel',
    exe = { 'xsel' },
    env = 'DISPLAY',
    check = function()
      local cmd = { 'xsel', '-o', '-b' }
      return vim.system(cmd, { stdout = false, stderr = false }):wait().code == 0
    end,
  },
  { name = 'xclip', exe = { 'xclip' }, env = 'DISPLAY' },
  { name = 'lemonade', exe = { 'lemonade' } },
  { name = 'doitclient', exe = { 'doitclient' } },
  { name = 'win32yank', exe = { 'win32yank.exe' } },
  { name = 'putclip', exe = { 'putclip', 'getclip' } },
  { name = 'clip', exe = { 'clip', 'powershell' } },
  { name = 'termux', exe = { 'termux-clipboard-set' } },
  { name = 'tmux', exe = { 'tmux' }, env = 'TMUX' },
}

--- @return string? # Key in `tools`.
local function find_builtin()
  if vim.fn.has('mac') == 1 then
    return 'pbcopy'
  end

  for _, c in ipairs(candidates) do
    if
      (not c.env or (vim.env[c.env] or '') ~= '')
      and vim.iter(c.exe):all(function(exe)
        return vim.fn.executable(exe) == 1
      end)
      and (not c.check or c.check())
    then
      return c.name
    end
  end

  local termfeatures = vim.g.termfeatures or {} --- @type { osc52?: boolean }
  -- Don't use OSC 52 when 'clipboard' is set. It can be slow and cause a lot
  -- of user prompts. Users can opt-in to it by setting g:clipboard manually.
  if termfeatures.osc52 and vim.o.clipboard == '' then
    return 'osc52'
  end
end

--- @param config any Value of g:clipboard.
--- @return vim.os.clipboard.Tool?
local function from_config(config)
  if type(config) == 'string' then
    return tools[config] and tools[config]()
  end

  --- @param v any
  local function is_dict(v)
    return type(v) == 'table' and not vim.islist(v)
  end
  if not (is_dict(config) and is_dict(config.copy) and is_dict(config.paste)) then
    return nil
  end

  --- @param method 'copy'|'paste'
  --- @param reg string
  local function get_cmd(method, reg)
    local cmd = config[method][reg]
    if type(cmd) == 'string' then
      return vim.split(cmd, ' ', { plain = true, trimempty = true })
    elseif cmd == vim.NIL then -- Vimscript function.
      return function(...)
        return vim.fn['provider#clipboard#CallConfig'](method, reg, { ... })
      end
    end
    return cmd
  end

  local copy = { ['+'] = get_cmd('copy', '+'), ['*'] = get_cmd('copy', '*') }
  if
    config.copy['+'] == vim.NIL
    and config.copy['*'] == vim.NIL
    and vim.fn.eval([[g:clipboard.copy['+'] == g:clipboard.copy['*'] ]]) == 1
  then
    copy['*'] = copy['+'] -- Same Vimscript function: call it only once for both registers.
  end

  local cache_enabled = config.cache_enabled
  return {
    name = config.name or 'g:clipboard',
    copy = copy,
    paste = { ['+'] = get_cmd('paste', '+'), ['*'] = get_cmd('paste', '*') },
    cache_enabled = cache_enabled ~= nil and cache_enabled ~= false and cache_enabled ~= 0,
  }
end

--- Chooses the clipboard tool.
---
--- @return string # Name of the tool, or empty if there is none.
function M._detect()
  err = ''
  local config = vim.g.clipboard
  -- g:clipboard=false explicitly opts in to the builtin tools.
  if config ~= nil and config ~= false then
    tool = from_config(config)
    err = tool and '' or 'clipboard: invalid g:clipboard'
  else
    local name = find_builtin()
    tool = name and tools[name]()
    err = tool and '' or 'clipboard: No clipboard tool. :help clipboard'
  end
  return tool and tool.name or ''
end

--- @return string # Why _detect() failed, or empty.
function M._error()
  return err
end

--- @param msg string|integer
local function cmd_error(msg)
  if not did_error then
    did_error = true
    warn('error: ' .. msg)
  end
end

--- Starts the next copy command.
local function run_queue()
  local item = table.remove(queue, 1)
  if not item then
    return
  end

  local output = {} --- @type string[]
  local function on_output(_, data)
    vim.list_extend(output, data)
  end
  local ok, job = pcall(vim.fn.jobstart, item.cmd, {
    detach = vim.fn.has('win32') == 0, -- Shows a console window on Windows. #25928
    stdout_buffered = true,
    stderr_buffered = true,
    on_stdout = on_output,
    on_stderr = on_output,
    on_exit = function(_, code)
      running = nil
      -- Code is 128+SIGNUM if the process was stopped by a signal.
      if code > 0 and code < 128 then
        cmd_error(vim.iter(output):find(function(line)
          return line ~= ''
        end) or code)
      end
      run_queue()
    end,
  })
  if not ok or job <= 0 then
    cmd_error(ok and item.cmd[1] or job)
    return run_queue()
  end

  running = job
  vim.fn.chansend(job, item.lines)
  vim.fn.chanclose(job, 'stdin')
end

--- Waits for the copy commands.
---
--- @param timeout? integer Per command (ms).
local function flush(timeout)
  while running do
    local job = running
    local status = vim.fn.jobwait({ job }, timeout or -1)[1]
    if status == -2 then -- Interrupted.
      vim.fn.jobstop(job)
    end
    -- Status is -3 if the job already exited, then only its on_exit was pending.
    if status == -1 or status == -2 or running == job then
      return
    end
  end
end

--- Copies without waiting. Only one command runs at a time, so that the last copy wins. Skips copies
--- which are outdated before their command was started.
---
--- @param reg string
--- @param cmd string[]
--- @param lines string[]
local function copy_async(reg, cmd, lines)
  if not did_setup then
    did_setup = true
    vim.api.nvim_create_autocmd({ 'VimLeave', 'VimSuspend' }, {
      group = vim.api.nvim_create_augroup('nvim.clipboard', {}),
      desc = 'Wait for the clipboard tool',
      callback = function()
        flush(2000)
      end,
    })
  end

  queue = vim.tbl_filter(function(item)
    return item.reg ~= reg
  end, queue)
  table.insert(queue, { reg = reg, cmd = cmd, lines = lines })
  if not running then
    run_queue()
  end
  if vim.v.exiting ~= vim.NIL then
    flush(2000) -- Our VimLeave handler may have been called already.
  end
end

--- @param cmd string[]
--- @return string[]|0
local function paste_cmd(cmd)
  -- Not vim.system(): it waits until the output is closed, but some tools fork a process that keeps
  -- it open.
  local ok, out = pcall(vim.fn.systemlist, cmd, { '' }, 1) --- @type boolean, string[]|string
  if ok and vim.v.shell_error == 0 then
    return out --[[@as string[] ]]
  end
  cmd_error(ok and (out[1] or vim.v.shell_error) or out --[[@as string]])
  return 0
end

--- Runs a copy command which owns the selection until it exits.
---
--- @param selection vim.os.clipboard.Selection
--- @param cmd string[]
local function start_owner(selection, cmd)
  local stderr = {} --- @type string[]
  local ok, job = pcall(vim.fn.jobstart, cmd, {
    cwd = '/',
    detach = true,
    stderr_buffered = true,
    on_stderr = function(_, data)
      stderr = data
    end,
    on_exit = function(_, code)
      selection.owner = nil
      -- Code is 128+SIGNUM if the process was stopped by a signal.
      if code > 0 and code < 128 then
        warn(('error invoking %s: %s'):format(cmd[1], table.concat(stderr, ' ')))
      end
    end,
  })
  if not ok or job <= 0 then
    warn('failed to execute: ' .. (ok and cmd[1] or job))
    return
  end

  selection.owner = job
  vim.fn.chansend(job, selection.data[1])
  vim.fn.chanclose(job, 'stdin')
  -- xclip does not close stdout when receiving input via stdin
  if cmd[1] == 'xclip' then
    vim.fn.chanclose(job, 'stdout')
  end
end

--- @param reg string
--- @return any
local function get(reg)
  local selection = selections[reg]
  if selection and selection.owner then
    return selection.data
  end

  flush()
  local paste = assert(tool).paste[reg]
  local data --- @type any
  if type(paste) == 'function' then
    data = paste()
    if data == nil then
      cmd_error('paste function returned invalid data')
    end
  else
    data = paste_cmd(paste)
  end
  if
    selection
    and vim.o.clipboard:find('unnamed', 1, true)
    and vim.deep_equal(selection.data[1], data)
  then
    -- Not changed since the last copy, for which the regtype is known.
    return selection.data
  end
  return data
end

--- @param lines string[]
--- @param regtype string
--- @param reg string
local function set(lines, regtype, reg)
  local copies, cache_enabled = assert(tool).copy, assert(tool).cache_enabled
  if reg == '"' then
    set(lines, regtype, '+')
    if not vim.deep_equal(copies['*'], copies['+']) then
      set(lines, regtype, '*')
    end
    return
  end

  local prev = selections[reg]
  local selection = { data = { lines, regtype } } --- @type vim.os.clipboard.Selection
  selections[reg] = selection

  local copy = copies[reg]
  if type(copy) == 'function' then
    copy(lines, regtype)
  elseif not cache_enabled then
    copy_async(reg, copy, lines)
  else
    start_owner(selection, copy)
    -- The previous owner should exit when the new one takes ownership, but stop it to be sure that
    -- we don't fill up the job table.
    if prev and prev.owner then
      vim.defer_fn(function()
        if prev.owner then
          vim.fn.jobstop(prev.owner)
        end
      end, 1000)
    end
  end
end

--- @param method 'get'|'set'
--- @param args any[]
--- @return any
function M._call(method, args)
  if active then -- Clipboard provider must not recurse. #7184
    return 0
  end
  active = true
  local fn = method == 'get' and get or set --- @type function
  local ok, ret = pcall(fn, unpack(args))
  active = false
  if not ok then
    error(ret, 0)
  end
  return ret == nil and 0 or ret
end

return M
