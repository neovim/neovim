-- Stands in for gdb in termdebug_spec.lua, because it is not available on all platforms. Run it with
-- `nvim -l`. Supports only what termdebug needs: a command line, and GDB/MI on stdin or on the
-- terminal given by "new-ui".
--
-- The "program" executes a fixed list of lines of {program}.c in the current directory.

local uv = vim.uv

local trace = { 18, 20, 6, 9, 10, 13, 20, 22 }

local program --- @type string?
local is_mi = false -- Whether stdin/stdout uses GDB/MI
local commands = {} --- @type string[] Given with "-ex"
local args = '' -- Of the program
do
  local i = 1
  while _G.arg[i] do
    local arg = _G.arg[i]
    if arg == '-iex' or arg == '-tty' then
      i = i + 1
    elseif arg == '-ex' then
      i = i + 1
      commands[#commands + 1] = _G.arg[i]
    elseif arg == '--interpreter=mi2' then
      is_mi = true
    elseif arg == '--args' then
      program = _G.arg[i + 1]
      args = table.concat(_G.arg, '|', i + 2)
      break
    elseif arg:sub(1, 1) ~= '-' then
      program = program or arg
    end
    i = i + 1
  end
end
local source = program and vim.fs.abspath(vim.fs.normalize(program)) .. '.c'

local console --- @type uv.uv_stream_t
local mi --- @type uv.uv_stream_t? GDB/MI
local pos = 0 --- @type integer Index in `trace`, 0 if not running
local breakpoints = {} --- @type table<integer, table>
local last_id = 0
local frame = 0
local is_running = false

local function quote(s)
  s = s:gsub('[\\"]', '\\%0'):gsub('\n', '\\n'):gsub('\t', '\\t')
  s = s:gsub('\27', '\\e'):gsub('[\128-\255]', function(c)
    return ('\\%03o'):format(c:byte())
  end)
  return '"' .. s .. '"'
end

local function send_mi(s)
  if mi then
    mi:write(s .. '\n')
  end
end

local function send_console(s)
  if is_mi then
    send_mi('~' .. quote(s))
  else
    console:write(s)
  end
end

local function addr(lnum)
  return ('0x%016x'):format(0x1000 + lnum * 4)
end

local function location(lnum)
  return ('addr="%s",func="main",file=%s,fullname=%s,line="%d"'):format(
    addr(lnum),
    quote(vim.fs.basename(source)),
    quote(source),
    lnum
  )
end

local function frame_text()
  return ('frame={level="%d",%s,arch="x86-64"}'):format(
    frame,
    (location(trace[pos] - frame):gsub(',file=', ',args=[{name="argc",value="1"}],file='))
  )
end

local function bkpt_text(id)
  local bp = breakpoints[id]
  local cond = bp.cond and (',cond=%s'):format(quote(bp.cond)) or ''
  local head = ('number="%d",type="breakpoint",disp="%s",enabled="%s"%s'):format(
    id,
    bp.temp and 'del' or 'keep',
    bp.enabled and 'y' or 'n',
    cond
  )
  if bp.pending then
    return ('bkpt={%s,addr="<PENDING>",pending=%s}'):format(head, quote(bp.pending))
  elseif #bp.lines == 1 then
    return ('bkpt={%s,%s,thread-groups=["i1"],times="0"}'):format(head, location(bp.lines[1]))
  end
  local locations = {}
  for i, lnum in ipairs(bp.lines) do
    locations[i] = ('{number="%d.%d",enabled="y",%s,thread-groups=["i1"]}'):format(
      id,
      i,
      location(lnum)
    )
  end
  if bp.old_format then
    return ('bkpt={%s,addr="<MULTIPLE>"},%s'):format(head, table.concat(locations, ','))
  end
  return ('bkpt={%s,addr="<MULTIPLE>",locations=[%s]}'):format(head, table.concat(locations, ','))
end

local function stopped(reason)
  frame = 0
  is_running = false
  send_mi(
    ('*stopped,reason="%s",%s,thread-id="1",stopped-threads="all"'):format(reason, frame_text())
  )
end

--- Runs until a breakpoint, or `count` lines.
local function resume(count)
  send_mi('*running,thread-id="all"')
  if program:find('loop') and not count then
    is_running = true
    return -- Runs until interrupted.
  end
  while true do
    pos = pos + 1
    if not trace[pos] then
      pos = 0
      send_mi('=thread-group-exited,id="i1",exit-code="0"')
      send_mi('*stopped,reason="exited-normally"')
      return
    end
    for id, bp in pairs(breakpoints) do
      if bp.enabled and vim.list_contains(bp.lines, trace[pos]) then
        send_mi('=breakpoint-modified,' .. bkpt_text(id))
        if bp.temp then
          breakpoints[id] = nil
          send_mi(('=breakpoint-deleted,id="%d"'):format(id))
        end
        return stopped('breakpoint-hit')
      end
    end
    if count then
      count = count - 1
      if count == 0 then
        return stopped('end-stepping-range')
      end
    end
  end
end

--- Interrupts the program, which can take some time.
local function interrupt()
  local timer = assert(uv.new_timer())
  timer:start(program:find('slow') and 100 or 0, 0, function()
    pos = math.max(pos, 1)
    stopped('signal-received')
  end)
end

local function add_breakpoint(where, temp)
  last_id = last_id + 1
  local bp = { enabled = true, temp = temp, lines = {} }
  bp.cond = where:match(' if (.*)$')
  where = vim.trim((where:gsub(' if .*$', ''))):gsub('^"(.*)"$', '%1')
  if where == 'multi' or where == 'multi_old' then
    bp.lines = { 6, 9 }
    bp.old_format = where == 'multi_old'
  elseif where:find('%d+$') then
    bp.lines = { tonumber(where:match('%d+$')) }
  elseif where == 'main' then
    bp.lines = { 18 }
  else
    bp.pending = where
  end
  breakpoints[last_id] = bp
  return last_id
end

local values = {
  n = '7',
  ['n = 8'] = '8',
  ptr = '0x1234',
  ['*(ptr)'] = '{\n  a = 1,\n  b = "x"\n}',
  null = '0x0',
  bad = '0x99',
  str = '0x5678 "a\\nb \\"ü\\""',
}

--- @return string? # MI result
local function run_command(cmd)
  local name, rest = cmd:match('^(%S+)%s*(.*)$')
  if name == 'run' then
    pos = 0
    send_mi('=thread-group-started,id="i1",pid="99999"')
    resume()
  elseif name == 'start' then
    pos = 1
    stopped('breakpoint-hit')
  elseif name == 'continue' then
    if is_running then
      send_console('Cannot execute this command while the selected thread is running.\n')
      return
    end
    resume()
  elseif name == 'break' or name == 'tbreak' then
    send_mi('=breakpoint-created,' .. bkpt_text(add_breakpoint(rest, name == 'tbreak')))
  elseif name == 'delete' and is_running then
    send_console('Cannot execute this command while the target is running.\n')
  elseif name == 'delete' then
    for id in rest:gmatch('%d+') do
      breakpoints[tonumber(id)] = nil
      send_mi(('=breakpoint-deleted,id="%s"'):format(id))
    end
  elseif name == 'show' then
    send_console('args: ' .. args .. '\n')
  elseif name == 'disable' or name == 'enable' then
    breakpoints[tonumber(rest)].enabled = name == 'enable'
    send_mi('=breakpoint-modified,' .. bkpt_text(tonumber(rest)))
  elseif name == 'disassemble' then
    send_console('Dump of assembler code\n')
  elseif name == 'where' then
    send_console('#0  main (argc=1)\t')
    send_console('at x.c:18\n#1  start\n')
  elseif name == 'up' or name == 'down' or name == 'frame' then
    local old = frame
    frame = name == 'up' and frame + tonumber(rest)
      or name == 'down' and frame - tonumber(rest)
      or tonumber(rest)
      or frame
    if frame ~= old then
      send_mi('=thread-selected,id="1",' .. frame_text())
    end
  elseif name == 'quit' then
    uv.stop()
  end
end

local function run_mi(line)
  local token = line:match('^%d*')
  line = line:sub(#token + 1)
  if line == '' then
    return
  end
  local function result(text)
    send_mi(token .. text)
  end
  local name, rest = line:match('^(%S+)%s*(.*)$')
  if name == '-break-insert' then
    local file, lnum = rest:match('%-%-source "(.*)" %-%-line (%d+)$')
    local cond = rest:match('%-c "(.*)" %-%-source')
    local where = ('%s:%s%s'):format(file, lnum, cond and ' if ' .. cond or '')
    result('^done,' .. bkpt_text(add_breakpoint(where, rest:find('^%-t ') ~= nil)))
  elseif name == '-break-list' then
    local items = {}
    for id in vim.spairs(breakpoints) do
      items[#items + 1] = bkpt_text(id)
    end
    result(('^done,BreakpointTable={nr_rows="1",body=[%s]}'):format(table.concat(items, ',')))
  elseif name == '-stack-list-frames' then
    local frames = {}
    for level = 0, 2 do
      frames[level + 1] = ('frame={level="%d",%s}'):format(level, location(trace[pos] - level))
    end
    result(('^done,stack=[%s]'):format(table.concat(frames, ',')))
  elseif name == '-exec-run' then
    result('^running')
    run_command('run')
  elseif name == '-exec-step' or name == '-exec-next' then
    result('^running')
    resume(1)
  elseif name == '-exec-finish' or name == '-exec-until' then
    result('^running')
    -- Skip the called function (lines 6 to 13).
    local count = 1
    while trace[pos + count + 1] and trace[pos + count] < 18 do
      count = count + 1
    end
    resume(count)
  elseif name == '-exec-interrupt' then
    result('^done')
    interrupt()
  elseif name == '-exec-arguments' then
    result('^done')
    send_console('args: ' .. rest .. '\n')
  elseif name == '-data-evaluate-expression' then
    local expr = rest:match('^"(.*)"$'):gsub('\\(.)', '%1')
    if values[expr] then
      result('^done,value=' .. quote(values[expr]))
    else
      result(
        '^error,msg=' .. quote(('No symbol "\27[33m%s\27[m" in current context.'):format(expr))
      )
    end
  elseif name == '-stack-info-frame' then
    result('^done,' .. frame_text())
  elseif name == '-stack-list-variables' then
    result(
      '^done,variables=[{name="argc",type="int",value="1"},'
        .. '{name="s",type="char *",value="0x1 \\"a, \\\\\\"}\\\\\\"\\""},{name="arr",type="struct x"}]'
    )
  elseif name == '-interpreter-exec' then
    if vim.startswith(rest, 'mi ') then
      os.exit(1) -- gdb 18 crashes.
    end
    result('^done')
    run_command(rest:match('"(.*)"'))
  elseif name == '-list-features' then
    result('^done,features=["python"]')
  elseif name == '-data-disassemble' then
    if program:find('noasm') and rest:find('^%-a') then
      result('^error,msg="No function contains specified address."')
      return
    end
    local insns = {}
    for lnum = 1, 25 do
      insns[lnum] = ('{address="%s",func-name="main",offset="%d",inst="nop\\tx"}'):format(
        addr(lnum),
        lnum
      )
    end
    result(('^done,asm_insns=[%s]'):format(table.concat(insns, ',')))
  elseif name:sub(1, 1) == '-' then
    result(('^error,msg="Undefined MI command: %s",code="undefined-command"'):format(name:sub(2)))
  else
    send_mi('&' .. quote(line .. '\n'))
    result('^done')
    run_command(line)
  end
end

--- @param stream uv.uv_stream_t
--- @param on_line fun(line: string)
local function read_lines(stream, on_line)
  local rest = ''
  stream:read_start(function(_, data)
    if not data then
      uv.stop()
      return
    end
    rest = rest .. data
    for line in rest:gmatch('([^\n]*)\n') do
      on_line((line:gsub('\r$', '')))
    end
    rest = rest:match('[^\n]*$')
  end)
end

local function open(fd)
  if uv.guess_handle(fd) == 'tty' then
    return assert(uv.new_tty(fd, fd == 0))
  end
  local pipe = assert(uv.new_pipe())
  pipe:open(fd)
  return pipe
end

local input = open(0)
console = open(1)
if program and program:find('exits') then
  console:write('cannot start\n')
  os.exit(1)
end
if program and program:find('late') then
  uv.sleep(1500)
end
local function run_commands()
  for _, command in ipairs(commands) do
    if not vim.startswith(command, 'new-ui') and not vim.startswith(command, 'set') then
      run_command(command)
    end
  end
end

if is_mi then
  mi = console
  local sigint = assert(uv.new_signal())
  sigint:start('sigint', function()
    interrupt()
  end)
  run_commands()
  send_mi('(gdb) ')
  read_lines(input, function(line)
    run_mi(line)
    send_mi('(gdb) ')
  end)
else
  for _, command in ipairs(commands) do
    local tty = command:match('^new%-ui mi (.*)')
    if tty then
      mi = assert(uv.new_tty(assert(uv.fs_open(tty, 'r+', 0)), true))
      console:write('New UI allocated\n')
      read_lines(mi, function(line)
        run_mi(line)
        send_mi('(gdb) ')
      end)
    end
  end
  run_commands()
  console:write('(gdb) ')
  read_lines(input, function(line)
    if line ~= '' then
      run_command(line)
    end
    console:write('(gdb) ')
  end)
end
uv.run()
os.exit(0)
