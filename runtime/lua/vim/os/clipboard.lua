--- @brief
---
--- Access to the system |clipboard|, for the registers "+" and "*". By default this uses a
--- |clipboard-tool|. Nvim calls these functions whenever it needs the clipboard, so you can replace
--- them to change what happens, and call the original function to keep the default behavior.
---
--- Example: convert line endings when pasting:
---
--- ```lua
--- local get = vim.os.clipboard.get
--- vim.os.clipboard.get = function(reg)
---   local text, opts = get(reg)
---   return text and text:gsub('\r\n', '\n'), opts
--- end
--- ```
---
--- If there is no |clipboard-tool|, replace both functions before Nvim uses the clipboard (see
--- |provider-reload|), so that it is enabled.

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
--- @field data string
--- @field regtype string
--- @field owner? integer Job that owns the selection.

local tool --- @type vim.os.clipboard.Tool?
local err = ''
local did_error = false
local active = false
local restricted = false -- Commands are not allowed (sandbox).
local selections = {} --- @type table<string, vim.os.clipboard.Selection?>
local queue = {} --- @type { reg: string, cmd: string[], data: string }[] Copies to run.
local running --- @type integer? Job of the current copy.
local did_setup = false

--- @param msg string
local function warn(msg)
  vim.api.nvim_echo({ { 'clipboard: ' .. msg, 'WarningMsg' } }, true, {})
end

--- Joins lines as used by Vimscript, where "\n" represents NUL. |NL-used-for-Nul|
---
--- @param lines any[]
--- @return string? # nil if a line is not a string.
local function to_text(lines)
  local ret = {} --- @type string[]
  for i, line in ipairs(lines) do
    if type(line) ~= 'string' then
      return nil
    end
    ret[i] = line:find('\n', 1, true) and line:gsub('\n', '\0') or line
  end
  return table.concat(ret, '\n')
end

--- Reverts to_text().
---
--- @param text string
--- @return string[]
local function to_lines(text)
  local ret = vim.split(text, '\n', { plain = true })
  if text:find('\0', 1, true) then
    for i, line in ipairs(ret) do
      ret[i] = line:gsub('%z', '\n')
    end
  end
  return ret
end

--- @param text string
--- @return string
local function default_regtype(text)
  return vim.endswith(text, '\n') and 'V' or 'v'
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
    local version = vim.version.parse(vim.system({ 'tmux', '-V' }):wait().stdout or '')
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
  vim.fn['provider#clipboard#SaveConfig']()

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

--- @return vim.os.clipboard.Tool # Uses a custom autoload/provider/clipboard.vim.
local function script_tool()
  local ret = {
    name = 'autoload/provider/clipboard.vim',
    copy = {},
    paste = {},
    cache_enabled = false,
  }
  for _, reg in ipairs({ '+', '*' }) do
    ret.copy[reg] = function(lines, regtype)
      vim.fn['provider#clipboard#Call']('set', { lines, regtype, reg })
    end
    ret.paste[reg] = function()
      return vim.fn['provider#clipboard#Call']('get', { reg })
    end
  end
  return ret
end

--- @param msg string|integer
local function cmd_error(msg)
  if not did_error then
    did_error = true
    warn('error: ' .. msg)
  end
end

--- Starts a copy command.
---
--- @param cmd string[]
--- @param data string|string[]
--- @param opts table<string, any> Options for |jobstart()|. Ignores stdout if it is not buffered.
--- @param on_exit fun(msg?: string|integer) Gets the error message, if any. Also called if the command
--- cannot be started.
--- @return integer? job
local function start_copy(cmd, data, opts, on_exit)
  local output = {} --- @type string[]
  local function on_output(_, lines)
    vim.list_extend(output, lines)
  end
  opts.on_stdout = opts.stdout_buffered and on_output or nil
  opts.on_stderr = on_output
  opts.stderr_buffered = true
  opts.on_exit = function(_, code)
    -- Code is 128+SIGNUM if the process was stopped by a signal.
    local failed = code > 0 and code < 128
    on_exit(failed and (vim.iter(output):find(function(line)
      return line ~= ''
    end) or code) or nil)
  end

  local ok, job = pcall(vim.fn.jobstart, cmd, opts)
  if not ok or job <= 0 then
    on_exit(ok and cmd[1] or job)
    return
  end
  vim.fn.chansend(job, data)
  vim.fn.chanclose(job, 'stdin')
  return job
end

--- Starts the next copy command.
local function run_queue()
  running = nil
  local item = table.remove(queue, 1)
  if not item then
    return
  end

  local job = start_copy(item.cmd, item.data, {
    detach = vim.fn.has('win32') == 0, -- Shows a console window on Windows. #25928
    stdout_buffered = true,
  }, function(msg)
    if msg then
      cmd_error(msg)
    end
    run_queue()
  end)
  running = job or running
end

--- Waits for the copy commands.
---
--- @param timeout? integer Per command (ms).
local function flush(timeout)
  while running do
    local job = running
    local status = vim.fn.jobwait({ job }, timeout or -1)[1]
    -- Status is -1 for a timeout, -2 if interrupted (which stops the job), and -3 if the job already
    -- exited (then only its on_exit was pending).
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
--- @param data string
local function copy_async(reg, cmd, data)
  if restricted then -- jobstart() may be called later, outside of the sandbox.
    cmd_error('E48: Not allowed in sandbox')
    return
  end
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
  table.insert(queue, { reg = reg, cmd = cmd, data = data })
  if not running then
    run_queue()
  end
  if vim.v.exiting ~= vim.NIL then
    flush(2000) -- Our VimLeave handler may have been called already.
  end
end

--- @param cmd string[]
--- @return string? # Output, or nil if it failed.
local function paste_cmd(cmd)
  if restricted then
    cmd_error('E48: Not allowed in sandbox')
    return nil
  end
  local ok, ret = pcall(function()
    local obj = vim.system(cmd, { stdin = '' })
    -- Wait only for the exit, because a forked process may keep the output open.
    obj:wait(nil, function()
      return obj:is_closing()
    end)
    obj:close()
    return obj:wait()
  end)
  if ok and ret.code == 0 then
    return ret.stdout
  end
  cmd_error(
    ok and ((ret.stderr .. ret.stdout):match('[^\r\n]+') or ret.code) or ret --[[@as string]]
  )
end

--- Runs a copy command which owns the selection until it exits.
---
--- @param selection vim.os.clipboard.Selection
--- @param cmd string[]
local function start_owner(selection, cmd)
  selection.owner = start_copy(cmd, selection.data, { cwd = '/', detach = true }, function(msg)
    selection.owner = nil
    if msg then
      warn(('error invoking %s: %s'):format(cmd[1], msg))
    end
  end)
  -- xclip does not close stdout when receiving input via stdin
  if selection.owner and cmd[1] == 'xclip' then
    vim.fn.chanclose(selection.owner, 'stdout')
  end
end

--- @return vim.os.clipboard.Tool?
local function get_tool()
  if not tool and vim.fn.has('clipboard') == 1 then
    M._detect() -- A custom script has set g:loaded_clipboard_provider.
  end
  return tool
end

--- @class vim.os.clipboard.Opts
--- @inlinedoc
---
--- "v", "V" or "b" as for |setreg()|. By default, "V" if the text ends with a newline, else "v".
--- @field regtype? string

--- Gets (pastes) the text from the clipboard.
---
--- @param reg '+'|'*'
--- @return string? text Text, or nil if it failed. May contain any bytes, including NUL.
--- @return vim.os.clipboard.Opts? opts As for |vim.os.clipboard.set()|.
function M.get(reg)
  local t = get_tool()
  if not t then
    return nil
  end

  local selection = selections[reg]
  if selection and selection.owner then
    return selection.data, { regtype = selection.regtype }
  end

  if not restricted then -- Else this would start the queued commands in the sandbox.
    flush()
  end
  local paste = t.paste[reg]
  local text, regtype --- @type string?, string?
  if type(paste) == 'function' then
    local data = paste() --- @type any
    if data == 0 then
      return nil -- The error was already shown.
    end
    if type(data) == 'table' and #data == 2 and type(data[1]) == 'table' then
      data, regtype = data[1], data[2]
    end
    text = vim.islist(data) and to_text(data)
      or error('clipboard: provider returned invalid data', 0)
  else
    text = paste_cmd(paste)
    if not text then
      return nil -- The error was already shown.
    end
  end
  if
    not regtype
    and selection
    and selection.data == text
    and vim.o.clipboard:find('unnamed', 1, true)
  then
    regtype = selection.regtype -- Not changed since the last copy, for which it is known.
  end
  return text, { regtype = regtype }
end

--- Copies text to the clipboard.
---
--- @param reg '+'|'*'
--- @param text string May contain any bytes, including NUL.
--- @param opts? vim.os.clipboard.Opts
function M.set(reg, text, opts)
  vim.validate('text', text, 'string')
  vim.validate('opts', opts, 'table', true)
  local t = get_tool()
  if not t then
    return
  end

  local prev = selections[reg]
  --- @type vim.os.clipboard.Selection
  local selection = {
    data = text,
    regtype = opts and opts.regtype or default_regtype(text),
  }
  selections[reg] = selection

  local copy = t.copy[reg]
  if type(copy) == 'function' then
    copy(to_lines(text), selection.regtype)
  elseif not t.cache_enabled then
    copy_async(reg, copy, text)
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

local builtin = { get = M.get, set = M.set }

--- Chooses the clipboard tool.
---
--- @return string # Name of the tool, or empty if there is none.
function M._detect()
  err = ''
  local config = vim.g.clipboard
  if vim.fn.exists('*provider#clipboard#Call') == 1 then
    tool = script_tool()
  -- g:clipboard=false explicitly opts in to the builtin tools.
  elseif config ~= nil and config ~= false then
    tool = from_config(config)
    err = tool and '' or 'clipboard: invalid g:clipboard'
  else
    local name = find_builtin()
    tool = name and tools[name]()
    err = tool and '' or 'clipboard: No clipboard tool. :help clipboard'
  end
  if tool then
    return tool.name
  elseif M.get ~= builtin.get and M.set ~= builtin.set then
    err = ''
    return 'vim.os.clipboard'
  end
  return ''
end

--- @return string # Why _detect() failed, or empty.
function M._error()
  return err
end

--- Called by the core if g:loaded_clipboard_provider is not set.
function M._load()
  if vim.g.loaded_clipboard_provider ~= nil then
    return -- Set by a custom script.
  end
  vim.g.loaded_clipboard_provider = 0 -- In case of an error.
  if M._detect() ~= '' then
    vim.g.loaded_clipboard_provider = 2
  end
end

--- @param reg '+'|'*'
--- @return [string, string]? # Text and regtype. The core checks if they are valid.
local function core_get(reg)
  local text, opts = M.get(reg)
  if text == nil then
    return nil -- The error was already shown.
  end
  local regtype = opts and opts.regtype or ''
  if regtype == '' and type(text) == 'string' then
    regtype = text == '' and 'V' or default_regtype(text)
  end
  return { text, regtype }
end

--- @param reg '+'|'*'|'"'
--- @param text string
--- @param regtype string
local function core_set(reg, text, regtype)
  if reg ~= '"' then
    M.set(reg, text, { regtype = regtype })
    return
  end
  M.set('+', text, { regtype = regtype })
  if not tool or not vim.deep_equal(tool.copy['*'], tool.copy['+']) then
    M.set('*', text, { regtype = regtype })
  end
end

--- Called by the core.
---
--- @param method 'get'|'set'
--- @param secure boolean Commands are not allowed, because of the sandbox.
--- @param ... string
--- @return [string, string]?
function M._call(method, secure, ...)
  if active then -- Clipboard provider must not recurse. #7184
    return nil
  end
  active = true
  restricted = secure
  local fn = method == 'get' and core_get or core_set --- @type function
  local ok, ret = pcall(fn, ...) --- @type boolean, any
  if not ok then
    local msg = tostring(ret)
    ok, ret = pcall(function()
      -- Do this while `active`, because `:redir @+` copies the message.
      vim.api.nvim_echo({ { msg } }, true, { err = true })
    end)
  end
  active = false
  restricted = false
  if not ok then
    error(ret, 0) -- In a try block.
  end
  return ret
end

return M
