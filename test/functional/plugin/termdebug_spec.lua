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

  --- @param opts? { config?: table, cmd?: string, program?: string }
  local function start(opts)
    opts = opts or {}
    for name, value in pairs(opts.config or {}) do
      command(('let g:termdebug_config.%s = %s'):format(name, fn.string(value)))
    end
    local program = opts.program or 'Xprog'
    command('edit ' .. fn.fnameescape(program .. '.c'))
    command(('%s ./%s'):format(opts.cmd or 'Termdebug', fn.fnameescape(program)))
    eq(true, api.nvim_get_var('termdebug_is_running'))
    command('Source')
  end

  --- Gets "{name}:{lnum}" for the signs in the current buffer.
  local function signs()
    local ret = {}
    for _, sign in ipairs(fn.sign_getplaced('', { group = 'TermDebug' })[1].signs) do
      ret[#ret + 1] = ('%s:%d'):format(sign.name, sign.lnum)
    end
    table.sort(ret)
    return ret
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
    local config = { use_prompt = use_prompt and 1 or 0 }
    describe(use_prompt and 'prompt' or 'terminal', function()
      it('runs, steps and stops at breakpoints', function()
        start({ config = config })
        eq(3, fn.winnr('$'))
        command('Break 9')
        eq_signs('debugBreakpoint1.0:9')
        command('Run')
        eq_signs('debugBreakpoint1.0:9', 'debugPC:9')
        eq({ 9, 0 }, api.nvim_win_get_cursor(0))
        eq('yes', api.nvim_get_option_value('signcolumn', { win = 0 }))
        command('Step')
        eq_signs('debugBreakpoint1.0:9', 'debugPC:10')
        command('Over')
        eq_signs('debugBreakpoint1.0:9', 'debugPC:13')
        command('Finish')
        eq_signs('debugBreakpoint1.0:9', 'debugPC:20')
        command('Up')
        eq_signs('debugBreakpoint1.0:9', 'debugPC:19')
        command('Down')
        eq_signs('debugBreakpoint1.0:9', 'debugPC:20')
        command('2Up')
        eq_signs('debugBreakpoint1.0:9', 'debugPC:18')
        command('Frame 1')
        eq_signs('debugBreakpoint1.0:9', 'debugPC:19')
        -- Goes to the current position, also if the frame does not change.
        command('call cursor(1, 1)')
        command('Frame')
        retry(nil, 3000, function()
          eq({ 19, 0 }, api.nvim_win_get_cursor(0))
        end)
        command('Continue')
        eq_signs('debugBreakpoint1.0:9')
        stop()
        eq({}, signs())
      end)

      it('shows the position if the program is stopped already', function()
        start({ config = config, cmd = 'Termdebug -ex start' })
        eq_signs('debugPC:18')
        stop()
      end)

      it('interrupts the program to set a breakpoint', function()
        start({ config = config, program = 'Xloopslow' })
        command('Run')
        vim.uv.sleep(50)
        command('Break 10')
        -- The program continues.
        eq_signs('debugBreakpoint1.0:10')
        command('Stop')
        eq_signs('debugBreakpoint1.0:10', 'debugPC:18')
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
        eq(true, api.nvim_win_get_config(0).relative ~= '')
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
          eq({ 'n: 8' }, float_lines())
        end)
        stop()
      end)

      it('shows variables and disassembly', function()
        start({
          config = vim.tbl_extend('force', config, { variables_window = 1, disasm_window = 1 }),
        })
        eq(5, fn.winnr('$'))
        command('Break 9')
        command('Run')
        local function lines(name)
          return api.nvim_buf_get_lines(fn.bufnr(name), 0, -1, false)
        end
        retry(nil, 3000, function()
          eq({
            'Type                Name                Value',
            'int                 argc                1',
            [[char *              s                   0x1 "a, \"}\""]],
            'struct x            arr                 Complex value',
          }, lines('Termdebug-variables-listing'))
        end)
        retry(nil, 3000, function()
          local asm = lines('Termdebug-asm-listing')
          eq('0x0000000000001024 <+9>: nop x', asm[9])
          eq(25, #asm)
        end)
        command('Asm')
        eq_signs('debugPC:9')
        command('Source')
        command('Step')
        command('Asm')
        eq_signs('debugPC:10')
        stop()
        eq(-1, fn.bufnr('Termdebug-asm-listing'))
        eq(-1, fn.bufnr('Termdebug-variables-listing'))
      end)

      it('disassembles from the current address without a function', function()
        start({
          config = vim.tbl_extend('force', config, { disasm_window = 1 }),
          program = 'Xnoasm',
        })
        command('Break 9')
        command('Run')
        retry(nil, 3000, function()
          eq(25, #api.nvim_buf_get_lines(fn.bufnr('Termdebug-asm-listing'), 0, -1, false))
        end)
        stop()
      end)

      it('restores everything when gdb ends', function()
        command('nnoremap K :echo "K"<CR>')
        exec_lua(function()
          vim.keymap.set('n', '+', function()
            _G.plus = true
          end)
        end)
        command('set mousemodel=extend signcolumn=number')
        start({ config = config })
        eq(':Evaluate<CR>', fn.maparg('K', 'n'))
        eq('popup_setpos', eval('&mousemodel'))
        command('Break 9')
        eq_signs('debugBreakpoint1.0:9')
        stop()
        eq(':echo "K"<CR>', fn.maparg('K', 'n'))
        eq('', fn.maparg('-', 'n'))
        n.feed('+')
        eq(true, exec_lua('return _G.plus'))
        eq('extend', eval('&mousemodel'))
        eq('number', eval('&signcolumn'))
        eq(0, fn.exists(':Break'))
        eq({}, fn.sign_getdefined())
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
    eq_signs('debugBreakpoint1.0:9')
    eq('debugBreakpoint', fn.sign_getdefined('debugBreakpoint1.0')[1].texthl)
    send('disable 1')
    wait_message('Breakpoint 1 disabled at line 9')
    eq('debugBreakpointDisabled', fn.sign_getdefined('debugBreakpoint1.0')[1].texthl)
    send('enable 1')
    wait_message('Breakpoint 1 enabled at line 9')
    eq('debugBreakpoint', fn.sign_getdefined('debugBreakpoint1.0')[1].texthl)
    send('delete 1')
    eq_signs()
    -- The deleted breakpoint does not matter.
    command('call cursor(9, 1)')
    command('ToggleBreak')
    eq_signs('debugBreakpoint2.0:9')
    command('ToggleBreak')
    eq_signs()
    stop()
  end)

  it('handles breakpoints with several locations, or none', function()
    start()
    command('Break multi')
    eq_signs('debugBreakpoint1.1:6', 'debugBreakpoint1.2:9')
    command('Break multi_old')
    eq_signs(
      'debugBreakpoint1.1:6',
      'debugBreakpoint1.2:9',
      'debugBreakpoint2.1:6',
      'debugBreakpoint2.2:9'
    )
    command('call cursor(9, 1)')
    command('Clear')
    eq_signs('debugBreakpoint2.1:6', 'debugBreakpoint2.2:9')
    command('Clear')
    eq_signs()
    command('Break later')
    wait_message('Breakpoint 3 %(later%) pending')
    command('Clear')
    wait_message('No breakpoint to remove at line 9')
    stop()
  end)

  it('works with special characters in the file name', function()
    start({ program = 'X#a%b' })
    command('call cursor(9, 1)')
    command('Break')
    eq_signs('debugBreakpoint1.0:9')
    command('ToggleBreak')
    eq_signs()
    command('enew')
    command('Tbreak main')
    command('Run')
    eq_signs('debugPC:18')
    eq('X#a%b.c', fn.expand('%:t'))
    stop()

    start({ program = 'Xc:3' })
    command('call cursor(9, 1)')
    command('Break')
    eq_signs('debugBreakpoint1.0:9')
    stop()
  end)

  it('works with an empty configuration', function()
    -- This is a list in Vimscript.
    exec_lua('vim.g.termdebugger = vim.g.termdebug_config.command; vim.g.termdebug_config = {}')
    start()
    stop()
  end)

  it('opens a window if the source buffer is modified', function()
    start()
    command('enew')
    api.nvim_buf_set_lines(0, 0, -1, false, { 'changed' })
    command('Tbreak main')
    command('Run')
    retry(nil, 3000, function()
      eq(4, fn.winnr('$'))
    end)
    command('Source')
    eq(source, fn.expand('%:p'))
    eq_signs('debugPC:18')
    stop()
  end)

  it('shows breakpoints when the file is opened later', function()
    start()
    command('enew')
    command('bwipeout Xprog.c')
    send('break 9')
    wait_message('Breakpoint 1 created in .*Xprog.c at line 9')
    command('edit Xprog.c')
    eq_signs('debugBreakpoint1.0:9')
    stop()
  end)

  it('adds output of gdb to the prompt buffer', function()
    start({ config = { use_prompt = 1 } })
    send('where')
    retry(nil, 3000, function()
      local lines = api.nvim_buf_get_lines(fn.bufnr('gdb'), 0, -1, false)
      eq(
        { '#0  main (argc=1)\tat x.c:18', '#1  start', 'gdb> ' },
        vim.list_slice(lines, #lines - 2)
      )
    end)
    stop()
  end)

  it('shows the disassembly in the prompt buffer if the user requested it', function()
    start({ config = { use_prompt = 1 } })
    send('disassemble')
    retry(nil, 3000, function()
      eq('Dump of assembler code', fn.getbufoneline('gdb', 1))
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
    eq_signs('debugBreakpoint1.0:9')
    stop()
  end)

  it('uses functions and variables of the configuration', function()
    command([[
      function! AddArgs(cmd, pty)
        let g:pty = a:pty
        return a:cmd + ['-quiet', '-tty', a:pty]
      endfunction
    ]])
    command('let g:termdebug_config.command_add_args = function("AddArgs")')
    command('let g:termdebug_config.command_filter = {cmd -> add(cmd, "-filtered")}')
    command('let g:events = []')
    for _, event in ipairs({ 'StartPre', 'StartPost', 'StopPre', 'StopPost' }) do
      command(('autocmd User Termdebug%s call add(g:events, "%s")'):format(event, event))
    end
    start({ config = { map_K = 0, popup = 0 } })
    matches('^/dev/', api.nvim_get_var('pty'))
    command('Gdb')
    matches(
      '%-filtered',
      table.concat(
        api.nvim_get_option_value('channel', { buf = 0 }) > 0
          and api.nvim_get_chan_info(api.nvim_get_option_value('channel', { buf = 0 })).argv,
        ' '
      )
    )
    eq('termdebug', eval('&filetype'))
    eq('', fn.maparg('K', 'n'))
    eq('popup_setpos', eval('&mousemodel'))
    stop()
    eq({ 'StartPre', 'StartPost', 'StopPre', 'StopPost' }, api.nvim_get_var('events'))
  end)

  it('shows errors', function()
    start()
    command('Termdebug')
    wait_message('already running')
    command('Evaluate foo')
    wait_message('No symbol "foo" in current context')
    stop()
    command('let g:termdebug_config.command = "Xnotfound"')
    command('Termdebug')
    wait_message('Cannot execute debugger program "Xnotfound"')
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
    start({ cmd = 'TermdebugCommand!' })
    eq_signs()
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
