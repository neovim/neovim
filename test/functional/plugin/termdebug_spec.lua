local t = require('test.testutil')
local n = require('test.functional.testnvim')()

local describe, it, before_each, after_each = t.describe, t.it, t.before_each, t.after_each
local clear, command, eval, exec_lua, fn, api = n.clear, n.command, n.eval, n.exec_lua, n.fn, n.api
local eq, matches, retry, skip = t.eq, t.matches, t.retry, t.skip

describe('termdebug', function()
  if skip(t.is_os('win'), 'Needs a pty') then
    return
  end

  local dir --- @type string
  local source --- @type string

  before_each(function()
    dir = t.tmpname(false)
    t.mkdir(dir)
    dir = vim.uv.fs_realpath(dir)
    clear({ args_rm = { '--cmd' }, env = { XDG_STATE_HOME = dir } })
    -- Use Lua modules of the tests also from the other directory.
    exec_lua("package.path = (...) .. '/?.lua;' .. package.path", t.paths.test_source_path)
    command('cd ' .. dir)
    command('set noswapfile shortmess-=F')
    source = dir .. '/Xprog.c'
    for _, name in ipairs({ 'Xprog', 'Xloop', 'Xloopslow', 'Xlate', 'Xnoasm', 'X#a%b', 'Xc:3' }) do
      local lines = {}
      for i = 1, 25 do
        lines[i] = ('line %d; n ptr null bad str'):format(i)
      end
      t.write_file(dir .. '/' .. name .. '.c', table.concat(lines, '\n') .. '\n')
    end
    api.nvim_set_var('termdebug_config', {
      command = {
        n.nvim_prog,
        '--clean',
        '-l',
        t.paths.test_source_path .. '/test/functional/fixtures/fake-gdb.lua',
      },
    })
    command('packadd termdebug')
  end)

  after_each(function()
    n.check_close()
    n.rmdir(dir)
  end)

  --- @param opts? { config?: table, cmd?: string, program?: string, args?: string }
  local function start(opts)
    opts = opts or {}
    for name, value in pairs(opts.config or {}) do
      command(('let g:termdebug_config.%s = %s'):format(name, value and 'v:true' or 'v:false'))
    end
    local program = opts.program or 'Xprog'
    command('edit ' .. fn.fnameescape(program .. '.c'))
    local cmd = ('%s ./%s %s'):format(opts.cmd or 'Termdebug', program, opts.args or '')
    command(vim.trim((cmd:gsub('[#%%]', '\\%0'))))
    eq(true, api.nvim_get_var('termdebug_is_running'))
    command('Source')
  end

  --- Gets "{sign}:{lnum}" for breakpoints ("-" if disabled) and "pc:{lnum}" in the current buffer.
  local function signs()
    return exec_lua(function()
      local ret = {}
      for name, ns in pairs(vim.api.nvim_get_namespaces()) do
        if vim.startswith(name, 'nvim.termdebug') then
          for _, m in ipairs(vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, { details = true })) do
            local text = m[4].sign_text and vim.trim(m[4].sign_text) or 'pc'
            local is_disabled = m[4].sign_hl_group == 'debugBreakpointDisabled'
            ret[#ret + 1] = ('%s%s:%d'):format(is_disabled and '-' or '', text, m[2] + 1)
          end
        end
      end
      table.sort(ret)
      return ret
    end)
  end

  local function eq_signs(...)
    local expected = { ... }
    retry(nil, 3000, function()
      eq(expected, signs())
    end)
  end

  local function wait_message(pattern)
    retry(nil, 3000, function()
      matches(pattern, fn.execute('messages'))
    end)
  end

  --- Gets the lines of the floating window.
  local function float_lines()
    return exec_lua(function()
      for _, win in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_config(win).relative ~= '' then
          return vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false)
        end
      end
    end)
  end

  local function send(cmd)
    fn.TermDebugSendCommand(cmd)
  end

  local function stop()
    send('quit')
    retry(nil, 3000, function()
      eq(false, api.nvim_get_var('termdebug_is_running'))
    end)
  end

  for _, use_prompt in ipairs({ false, true }) do
    local config = { use_prompt = use_prompt }
    describe(use_prompt and 'prompt' or 'terminal', function()
      it('runs, steps and stops at breakpoints', function()
        start({ config = config })
        eq(2, fn.winnr('$'))
        command('Break 9')
        eq_signs('1:9')
        command('Run')
        eq_signs('1:9', 'pc:9')
        eq({ 9, 0 }, api.nvim_win_get_cursor(0))
        command('Step')
        eq_signs('1:9', 'pc:10')
        command('Over')
        eq_signs('1:9', 'pc:13')
        command('Finish')
        eq_signs('1:9', 'pc:20')
        command('Up')
        eq_signs('1:9', 'pc:19')
        command('Down')
        eq_signs('1:9', 'pc:20')
        command('2Up')
        eq_signs('1:9', 'pc:18')
        command('Frame 1')
        eq_signs('1:9', 'pc:19')
        -- Goes to the current position, also if the frame does not change.
        command('call cursor(1, 1)')
        command('Frame')
        retry(nil, 3000, function()
          eq({ 19, 0 }, api.nvim_win_get_cursor(0))
        end)
        command('Continue')
        eq_signs('1:9')
        stop()
        eq({}, signs())
      end)

      it('shows the position if the program is stopped already', function()
        start({ config = config, cmd = 'Termdebug -ex start' })
        eq_signs('pc:18')
        stop()
      end)

      it('interrupts the program to set a breakpoint', function()
        start({ config = config, program = 'Xloopslow' })
        command('Run')
        vim.uv.sleep(50)
        command('Break 10')
        -- The program continues.
        eq_signs('1:10')
        command('Stop')
        eq_signs('1:10', 'pc:18')
        -- Uses the cursor position before the program is interrupted.
        command('Continue')
        vim.uv.sleep(50)
        command('call cursor(9, 1)')
        command('Break')
        eq_signs('1:10', '2:9')
        command('call cursor(9, 1)')
        command('Clear')
        eq_signs('1:10')
        stop()
      end)

      it('evaluates expressions', function()
        start({ config = config })
        command('call cursor(3, 9)')
        command('Evaluate')
        retry(nil, 3000, function()
          eq({ 'n: 7' }, float_lines())
        end)
        command('Evaluate')
        retry(nil, 3000, function()
          eq(true, api.nvim_win_get_config(0).relative ~= '')
        end)
        command('quit')
        command('Evaluate ptr')
        retry(nil, 3000, function()
          eq({ 'ptr: 0x1234 = {', '  a = 1,', '  b = "x"', '}' }, float_lines())
        end)
        command('Evaluate str')
        retry(nil, 3000, function()
          eq({ [[str: 0x5678 "a\nb \"ü\""]] }, float_lines())
        end)
        exec_lua(function()
          vim.cmd.Evaluate('n')
          vim.cmd.Evaluate('null')
        end)
        retry(nil, 3000, function()
          eq({ 'null: 0x0' }, float_lines())
        end)
        -- What it points to cannot be evaluated.
        command('Evaluate bad')
        retry(nil, 3000, function()
          eq({ 'bad: 0x99' }, float_lines())
        end)
        vim.uv.sleep(50)
        t.not_matches('No symbol', fn.execute('messages'))
        command('Evaluate n = 8')
        retry(nil, 3000, function()
          eq({ 'n = 8: 8' }, float_lines())
        end)
        stop()
      end)

      it('shows views', function()
        start({ config = config })
        command('Break 9')
        command('Break 22 if n == 7')
        command('Run')
        eq_signs('1:9', '2:22', 'pc:9')
        local function eq_lines(name, expected)
          retry(nil, 3000, function()
            eq(expected, api.nvim_buf_get_lines(fn.bufnr('termdebug://' .. name), 0, -1, false))
          end)
        end
        command('vertical Var')
        t.neq(api.nvim_get_option_value('columns', {}), api.nvim_win_get_width(0))
        eq_lines('variables', {
          'int                 argc                1',
          [[char *              s                   0x1 "a, \"}\""]],
          'struct x            arr                 …',
        })
        command('Breakpoints')
        eq_lines('breakpoints', {
          ('1   %s:9'):format(source),
          ('2   %s:22 if n == 7'):format(source),
        })
        command('Asm')
        eq_signs('pc:9')
        eq({ 9, 0 }, api.nvim_win_get_cursor(0))
        eq('0x0000000000001024 <+9>: nop x', api.nvim_get_current_line())
        eq(25, api.nvim_buf_line_count(0))
        command('Step')
        eq_signs('pc:10')
        local count = fn.winnr('$')
        command('Source')
        command('Asm')
        eq(count, fn.winnr('$'))
        command('Stack | redraw')
        eq_lines('stack', {
          '#0   main  Xprog.c:10',
          '#1   main  Xprog.c:9',
          '#2   main  Xprog.c:8',
        })
        eq_signs('pc:1')
        n.feed('jj<CR>')
        eq_signs('pc:3')
        command('Source')
        eq({ 8, 0 }, api.nvim_win_get_cursor(0))
        stop()
        for _, name in ipairs({ 'variables', 'breakpoints', 'asm', 'stack' }) do
          eq(-1, fn.bufnr('termdebug://' .. name))
        end
      end)

      it('disassembles from the current address without a function', function()
        start({ config = config, program = 'Xnoasm' })
        command('Break 9')
        command('Run')
        command('Asm')
        eq_signs('pc:9')
        stop()
      end)

      it('opens a window if the program has output', function()
        start({ config = config })
        eq(2, fn.winnr('$'))
        local buf = exec_lua(function()
          for _, chan in ipairs(vim.api.nvim_list_chans()) do
            if chan.buffer and chan.argv[3] == '/dev/null' then
              vim.system({ 'sh', '-c', 'echo output > ' .. chan.pty }):wait()
              return chan.buffer
            end
          end
        end)
        retry(nil, 3000, function()
          eq(3, fn.winnr('$'))
          eq('output', fn.getbufoneline(buf, 1))
        end)
        eq('Xprog.c', fn.expand('%:t'))
        command('Program')
        eq(buf, api.nvim_get_current_buf())
        command('close')
        command('Program')
        eq(buf, api.nvim_get_current_buf())
        stop()
      end)

      it('removes everything when gdb ends', function()
        start({ config = config })
        command('Break 9')
        eq_signs('1:9')
        stop()
        eq({}, signs())
        eq(0, fn.exists(':Break'))
        eq('Xprog.c', fn.expand('%:t'))
        retry(nil, 3000, function()
          eq({}, api.nvim_get_proc_children(fn.getpid()))
        end)
        -- Can be started again.
        start({ config = config })
        stop()
      end)
    end)
  end

  it('handles breakpoints which are changed in gdb', function()
    start()
    send('break 9')
    eq_signs('1:9')
    send('disable 1')
    eq_signs('-1:9')
    send('enable 1')
    eq_signs('1:9')
    send('delete 1')
    eq_signs()
    -- The deleted breakpoint does not matter.
    command('call cursor(9, 1)')
    command('ToggleBreak')
    eq_signs('2:9')
    command('ToggleBreak')
    eq_signs()
    command('Break if n == 7')
    eq_signs('3:9')
    stop()
  end)

  it('handles breakpoints with several locations, or none', function()
    start()
    command('Break multi')
    eq_signs('1:6', '1:9')
    command('Break multi_old')
    eq_signs('1:6', '1:9', '2:6', '2:9')
    command('Break later')
    command('call cursor(9, 1)')
    command('Clear')
    eq_signs()
    command('Breakpoints')
    retry(nil, 3000, function()
      eq({ '3   later' }, api.nvim_buf_get_lines(0, 0, -1, false))
    end)
    stop()
  end)

  it('works with special characters in the file name', function()
    start({ program = 'X#a%b' })
    command('call cursor(9, 1)')
    command('Break')
    eq_signs('1:9')
    command('ToggleBreak')
    eq_signs()
    command('enew')
    command('Tbreak main')
    command('Run')
    eq_signs('pc:18')
    eq('X#a%b.c', fn.expand('%:t'))
    stop()

    start({ program = 'Xc:3' })
    command('call cursor(9, 1)')
    command('Break')
    eq_signs('1:9')
    stop()
  end)

  it('opens a window if the source buffer is modified', function()
    start()
    command('enew')
    api.nvim_buf_set_lines(0, 0, -1, false, { 'changed' })
    command('Tbreak main')
    command('Run')
    retry(nil, 3000, function()
      eq(3, fn.winnr('$'))
    end)
    command('Source')
    eq(source, fn.expand('%:p'))
    eq_signs('pc:18')
    stop()
  end)

  it('shows breakpoints when the file is opened later', function()
    start()
    command('enew')
    command('bwipeout Xprog.c')
    send('break 9')
    command('edit Xprog.c')
    eq_signs('1:9')
    stop()
  end)

  it('adds output of gdb to the prompt buffer', function()
    start({ config = { use_prompt = true } })
    send('where')
    retry(nil, 3000, function()
      local lines = api.nvim_buf_get_lines(fn.bufnr('termdebug://gdb'), 0, -1, false)
      eq(
        { '#0  main (argc=1)\tat x.c:18', '#1  start', '(gdb) ' },
        vim.list_slice(lines, #lines - 2)
      )
    end)
    stop()
  end)

  it('shows the disassembly in the prompt buffer if the user requested it', function()
    command('let g:termdebug_config.use_prompt = 1')
    start()
    send('disassemble')
    retry(nil, 3000, function()
      eq('Dump of assembler code', fn.getbufoneline('termdebug://gdb', 1))
    end)
    stop()
  end)

  it('waits in the background if gdb is slow', function()
    command('edit Xlate.c')
    command('Termdebug ./Xlate')
    eq(false, api.nvim_get_var('termdebug_is_running'))
    wait_message('Waiting for gdb')
    eq(0, fn.exists(':Break'))
    retry(nil, 5000, function()
      eq(true, api.nvim_get_var('termdebug_is_running'))
    end)
    command('Source')
    command('Break 9')
    eq_signs('1:9')
    stop()
  end)

  it('uses the configuration and triggers events', function()
    exec_lua(function()
      local config = vim.g.termdebug_config
      local command = config.command
      config.command = function(args)
        return vim.list_extend(vim.list_extend({}, command), vim.list_extend(args, { '-quiet' }))
      end
      vim.g.termdebug_config = config
      _G.events = {}
      vim.api.nvim_create_autocmd('User', {
        pattern = 'Termdebug*',
        callback = function(ev)
          table.insert(_G.events, ev.match)
        end,
      })
    end)
    start({ cmd = 'tab Termdebug' })
    eq(2, fn.tabpagenr('$'))
    command('Gdb')
    eq('termdebug', eval('&filetype'))
    local argv = api.nvim_get_chan_info(eval('&channel')).argv
    eq('-quiet', argv[#argv])
    stop()
    eq(
      { 'TermdebugStartPre', 'TermdebugStartPost', 'TermdebugStopPre', 'TermdebugStopPost' },
      exec_lua('return _G.events')
    )
  end)

  it('shows errors', function()
    start()
    command('Termdebug')
    wait_message('already running')
    command('Evaluate foo')
    wait_message('No symbol "foo" in current context')
    stop()
    local count = fn.winnr('$')
    command('let g:termdebug_config.command = "Xnotfound"')
    command('Termdebug')
    wait_message('Xnotfound')
    eq(count, fn.winnr('$'))
    eq(false, api.nvim_get_var('termdebug_is_running'))
  end)

  it('can be used again if gdb does not start', function()
    command('edit Xprog.c')
    command('Termdebug Xexits')
    wait_message('exited unexpectedly')
    eq(false, api.nvim_get_var('termdebug_is_running'))
    eq(0, fn.exists(':Break'))
    command('only')
    command('edit Xprog.c')
    start()
    stop()
  end)

  it('runs the program with arguments', function()
    start({ cmd = 'Termdebug! --args', program = 'Xprog', args = [[a\ b "c]] })
    eq_signs()
    send('show')
    command('Gdb')
    retry(nil, 3000, function()
      matches('args: a b|"c', fn.join(api.nvim_buf_get_lines(0, 0, -1, false), '|'))
    end)
    stop()
  end)

  it('parses GDB/MI', function()
    local function parse(line)
      return exec_lua(function()
        return require('termdebug.mi').parse(line)
      end)
    end
    eq({ kind = '^', class = 'done', results = {} }, parse('^done'))
    eq(
      { token = 12, kind = '^', class = 'done', results = { value = '1' } },
      parse('12^done,value="1"')
    )
    eq({
      kind = '*',
      class = 'stopped',
      results = {
        frame = { args = { { name = 'a', value = 'x"}' } }, line = '1' },
        groups = { 'i1', 'i2' },
      },
    }, parse([=[*stopped,frame={args=[{name="a",value="x\"}"}],line="1"},groups=["i1","i2"]]=]))
    eq('a\tb\\c\\000ü\\n\n', parse([[~"a\tb\\c\000\303\274\\n\n"]]).text)
    eq(
      { '1', '1.1' },
      exec_lua(function()
        local line = '^done,bkpt={number="1"},{number="1.1"}'
        local results = require('termdebug.mi').parse(line).results
        return { results.bkpt.number, results[1].number }
      end)
    )
    for _, line in ipairs({ '', '(gdb) ', 'text', '~text', '^done,a={', '^done,a="', '*' }) do
      eq(vim.NIL, parse(line) or vim.NIL)
    end
  end)
end)
