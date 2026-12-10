local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local Screen = require('test.functional.ui.screen')

local describe, it, before_each, after_each, finally =
  t.describe, t.it, t.before_each, t.after_each, t.finally
local clear = n.clear
local command = n.command
local get_pathsep = n.get_pathsep
local eq = t.eq
local neq = t.neq
local fn = n.fn
local matches = t.matches
local pesc = vim.pesc
local rmdir = n.rmdir
local sleep = vim.uv.sleep
local api = n.api
local skip = t.skip
local is_os = t.is_os
local mkdir = t.mkdir

local file_prefix = 'Xtest-functional-ex_cmds-mksession_spec'

describe(':mksession', function()
  local session_file = file_prefix .. '.vim'
  local tab_dir = file_prefix .. '.tab.d'
  local buf_dir = file_prefix .. '.buf.d'

  before_each(function()
    clear()
    mkdir(tab_dir)
    mkdir(buf_dir)
  end)

  after_each(function()
    os.remove(session_file)
    rmdir(tab_dir)
    rmdir(buf_dir)
  end)

  it('restores same :terminal buf in splits', function()
    -- If the same :terminal is displayed in multiple windows, :mksession
    -- should restore it as such.

    -- Create three windows: first two from top show same terminal, third -
    -- another one (created earlier).
    command('terminal')
    command('split')
    command('terminal')
    command('split')
    command('mksession ' .. session_file)
    command('%bwipeout!')

    -- Create a new test instance of Nvim.
    clear()
    -- Restore session.
    command('source ' .. session_file)

    eq(fn.winbufnr(1), fn.winbufnr(2))
    neq(fn.winbufnr(1), fn.winbufnr(3))
  end)

  it('restores :terminal with a space in the command #42992', function()
    skip(is_os('win'), 'N/A for Windows')

    local dir = 'Xtest_mksession_spaced'
    local exe = dir .. '/spaced name'
    mkdir(dir)
    finally(function()
      rmdir(dir)
    end)
    fn.writefile({ '#!/bin/sh', 'echo restored' }, exe)
    fn.setfperm(exe, 'rwxr-xr-x')

    command('terminal ' .. fn.fnameescape('./' .. exe))
    command('mksession! ' .. session_file)
    command('%bwipeout!')

    clear()
    command('source ' .. session_file)

    local bufnr = api.nvim_get_current_buf()
    t.retry(nil, 5000, function()
      local lines = fn.getbufline(bufnr, 1, '$')
      matches('restored', table.concat(lines, '\n'))
    end)
  end)

  -- common testing procedure for testing "sessionoptions-=terminal"
  local function test_terminal_session_disabled(expected_buf_count)
    command('set sessionoptions-=terminal')

    command('mksession ' .. session_file)

    -- Create a new test instance of Nvim.
    clear()

    -- Restore session.
    command('source ' .. session_file)

    eq(expected_buf_count, #api.nvim_list_bufs())
  end

  it('do not restore :terminal if not set in sessionoptions, terminal in curwin #13078', function()
    local tmpfile_base = file_prefix .. '-tmpfile'
    command('edit ' .. tmpfile_base)
    command('terminal')

    local buf_count = #api.nvim_list_bufs()
    eq(2, buf_count)

    eq('terminal', api.nvim_get_option_value('buftype', {}))

    test_terminal_session_disabled(2)

    -- no terminal should be set. As a side effect we end up with a blank buffer
    eq('', api.nvim_get_option_value('buftype', { buf = api.nvim_list_bufs()[1] }))
    eq('', api.nvim_get_option_value('buftype', { buf = api.nvim_list_bufs()[2] }))
  end)

  it('do not restore :terminal if not set in sessionoptions, terminal hidden #13078', function()
    command('terminal')
    local terminal_bufnr = api.nvim_get_current_buf()

    local tmpfile_base = file_prefix .. '-tmpfile'
    -- make terminal hidden by opening a new file
    command('edit ' .. tmpfile_base .. '1')

    local buf_count = #api.nvim_list_bufs()
    eq(2, buf_count)

    eq(1, fn.getbufinfo(terminal_bufnr)[1].hidden)

    test_terminal_session_disabled(1)

    -- no terminal should exist here
    neq('', api.nvim_buf_get_name(api.nvim_list_bufs()[1]))
  end)

  it('do not restore :terminal if not set in sessionoptions, only buffer #13078', function()
    command('terminal')
    eq('terminal', api.nvim_get_option_value('buftype', {}))

    local buf_count = #api.nvim_list_bufs()
    eq(1, buf_count)

    test_terminal_session_disabled(1)

    -- no terminal should be set
    eq('', api.nvim_get_option_value('buftype', {}))
  end)

  it('restores tab-local working directories', function()
    local tmpfile_base = file_prefix .. '-tmpfile'
    local cwd_dir = fn.getcwd()

    -- :mksession does not save empty tabs, so create some buffers.
    command('edit ' .. tmpfile_base .. '1')
    command('tabnew')
    command('edit ' .. tmpfile_base .. '2')
    command('tcd ' .. tab_dir)
    command('tabfirst')
    command('mksession ' .. session_file)

    -- Create a new test instance of Nvim.
    clear()

    command('source ' .. session_file)
    -- First tab should have the original working directory.
    command('tabnext 1')
    eq(cwd_dir, fn.getcwd())
    -- Second tab should have the tab-local working directory.
    command('tabnext 2')
    eq(cwd_dir .. get_pathsep() .. tab_dir, fn.getcwd())
  end)

  it('restores buffers with tab-local CWD', function()
    local tmpfile_base = file_prefix .. '-tmpfile'
    local cwd_dir = vim.fs.normalize(fn.getcwd())
    local session_path = cwd_dir .. get_pathsep() .. session_file

    command('edit ' .. tmpfile_base .. '1')
    command('tcd ' .. tab_dir)
    command('tabnew')
    command('edit ' .. cwd_dir .. get_pathsep() .. tmpfile_base .. '2')
    command('tabfirst')
    command('mksession ' .. session_path)

    -- Create a new test instance of Nvim.
    clear()

    -- Use :silent to avoid hit-enter prompt due to long path
    command('silent source ' .. session_path)
    command('tabnext 1')
    eq(('%s/%s1'):format(cwd_dir, tmpfile_base), vim.fs.normalize(fn.expand('%:p')))
    command('tabnext 2')
    eq(('%s/%s2'):format(cwd_dir, tmpfile_base), vim.fs.normalize(fn.expand('%:p')))
  end)

  it('restores symlinked directory buffer names', function()
    skip(is_os('win'), 'N/A for Windows')

    local cwd_dir = t.fix_slashes(fn.getcwd())
    local link_dir = file_prefix .. '-link'
    assert(vim.uv.fs_symlink(assert(vim.uv.fs_realpath(tab_dir)), link_dir, { dir = true }))
    finally(function()
      os.remove(link_dir)
    end)

    command('set sessionoptions=buffers')
    command('edit ' .. link_dir)
    local expected = cwd_dir .. '/' .. link_dir .. '/'
    eq(expected, api.nvim_buf_get_name(0))
    command('mksession ' .. session_file)
    command('%bwipeout!')
    command('source ' .. session_file)
    eq(expected, api.nvim_buf_get_name(0))
  end)

  it('restores a directory buffer for the CWD #40939', function()
    local cwd_dir = t.fix_slashes(fn.getcwd())
    local expected = cwd_dir .. '/'

    command('set sessionoptions=buffers,curdir')
    command('edit ' .. cwd_dir)
    command('cd ' .. cwd_dir)
    neq('', fn.bufname('%'))
    eq(expected, api.nvim_buf_get_name(0))

    command('mksession ' .. session_file)
    command('%bwipeout!')
    command('source ' .. session_file)
    eq(expected, api.nvim_buf_get_name(0))
  end)

  it('restores CWD for :terminal buffers #11288', function()
    local cwd_dir = fn.fnamemodify('.', ':p:~'):gsub([[/*$]], '')
    local session_path = cwd_dir .. '/' .. session_file

    command('cd ' .. tab_dir)
    command('terminal')
    command('cd ' .. cwd_dir)
    command('mksession ' .. session_path)
    command('sleep 5m | %bwipeout!')
    if is_os('win') then
      sleep(100) -- Make sure all child processes have exited.
    end

    -- Create a new test instance of Nvim.
    clear()
    command('silent source ' .. session_path)

    local expected_cwd = cwd_dir .. '/' .. tab_dir
    matches('^term://' .. pesc(expected_cwd) .. '//%d+:', fn.expand('%'))
    -- Wait some time for the PTY process to call setsid() and chdir(), otherwise
    -- SIGHUP may be sent to the parent, or after_each() may run before chdir().
    command('sleep 5m | %bwipeout!')
    if is_os('win') then
      sleep(100) -- Make sure all child processes have exited.
    end
  end)

  it('restores CWD for :terminal buffer at root directory #16988', function()
    skip(is_os('win'), 'N/A for Windows')

    local screen
    local cwd_dir = fn.fnamemodify('.', ':p:~'):gsub([[[\/]*$]], '')
    local session_path = cwd_dir .. '/' .. session_file

    screen = Screen.new(50, 6, { rgb = false })
    local expected_screen = [[
      ^/                                                 |
                                                        |
      [Process exited 0]                                |
                                                        |*3
    ]]

    command('cd /')
    command('terminal echo $PWD')

    -- Verify that the terminal's working directory is "/".
    screen:expect(expected_screen)

    command('cd ' .. cwd_dir)
    command('mksession ' .. session_path)
    command('%bwipeout!')

    -- Create a new test instance of Nvim.
    clear()
    screen = Screen.new(50, 6, { rgb = false })
    command('silent source ' .. session_path)

    -- Verify that the terminal's working directory is "/".
    screen:expect(expected_screen)
  end)

  it('restores a session when there is a float #18432', function()
    local tmpfile = file_prefix .. '-tmpfile-float'

    command('edit ' .. tmpfile)
    eq(80, fn.winwidth(1))
    command('30vsplit')
    eq(2, #api.nvim_list_wins())
    eq(30, fn.winwidth(1))
    eq(49, fn.winwidth(2))
    local buf = api.nvim_create_buf(false, true)
    local config = {
      relative = 'editor',
      focusable = false,
      width = 10,
      height = 3,
      row = 0,
      col = 1,
      style = 'minimal',
    }
    api.nvim_open_win(buf, false, config)
    eq(3, #api.nvim_list_wins())
    local cmdheight = api.nvim_get_option_value('cmdheight', {})
    command('mksession ' .. session_file)

    -- Create a new test instance of Nvim.
    clear()

    command('source ' .. session_file)

    eq(tmpfile, fn.expand('%'))
    -- Check that there are only two windows, which indicates the floating
    -- window was not restored.
    -- Don't use winnr('$') as that doesn't count unfocusable floating windows.
    eq(2, #api.nvim_list_wins())
    eq(30, fn.winwidth(1))
    eq(49, fn.winwidth(2))
    -- The command-line height should remain the same as it was.
    eq(cmdheight, api.nvim_get_option_value('cmdheight', {}))

    os.remove(tmpfile)
  end)

  it('fires session write autocmds only for :mksession', function()
    command('let g:session_write_events = []')
    command("autocmd SessionWritePre * call add(g:session_write_events, 'pre')")
    command("autocmd SessionWritePost * call add(g:session_write_events, 'post')")
    for _, cmd in ipairs({ 'mkview', 'mkvimrc', 'mkexrc' }) do
      command(cmd .. '! ' .. session_file)
      eq({}, api.nvim_eval('g:session_write_events'), cmd)
    end
    command('mksession! ' .. session_file)
    eq({ 'pre', 'post' }, api.nvim_eval('g:session_write_events'))
  end)

  it('SessionWritePre handles editing buffer contents', function()
    local tmpfile = file_prefix .. '-tmpfile-float'
    command('edit ' .. tmpfile)
    command("autocmd SessionWritePre * call append(0, 'foo') | write")
    command('mksession ' .. session_file)

    clear()
    command('source ' .. session_file)
    eq({ 'foo', '' }, api.nvim_buf_get_lines(0, 0, -1, true))
    os.remove(tmpfile)
  end)

  it('SessionWritePre handles switching buffers', function()
    command('autocmd SessionWritePre * new')
    command('mksession ' .. session_file)

    clear()
    command('source ' .. session_file)
    -- both buffers are saved
    eq(2, #api.nvim_list_bufs())
  end)

  it('SessionWritePre handles buffer removal', function()
    -- :bdelete and :bwipeout differ for "live" Nvim but are equivalent
    -- from :mksession's perspective, so one test covers both.
    api.nvim_buf_set_name(0, 'foo')
    command('autocmd SessionWritePre * bwipeout!')
    command('mksession ' .. session_file)

    clear()
    command('source ' .. session_file)
    -- gone for good
    eq(
      nil,
      vim.iter(api.nvim_list_bufs()):find(function(b)
        return api.nvim_buf_get_name(b) == 'foo'
      end)
    )
  end)

  it('SessionWritePre handles splits', function()
    command('autocmd SessionWritePre * split | vsplit')
    command('mksession ' .. session_file)

    clear()
    command('source ' .. session_file)
    -- contains all splits
    eq(3, #api.nvim_tabpage_list_wins(0))
  end)

  it('restores buffer-local working directories', function()
    -- "'" and " " in the names must survive the session file's string quoting and escaping.
    local tmpfile_base = file_prefix .. "-tmp'file"
    local quote_dir = file_prefix .. ".b'uf d"
    local session_file2 = session_file .. '2'
    local cwd_dir = fn.getcwd()
    mkdir(quote_dir)
    finally(function()
      rmdir(quote_dir)
      os.remove(session_file2)
    end)

    command(('edit %s1'):format(tmpfile_base))
    command(('edit %s2'):format(tmpfile_base))
    command('bcd ' .. fn.fnameescape(quote_dir))
    command('b# ')
    command('mksession ' .. session_file)
    command('set sessionoptions-=curdir')
    command('mksession ' .. session_file2)

    -- Create a new test instance of Nvim.
    clear()

    command('silent source ' .. session_file)
    command(('b %s%s2'):format(get_pathsep(), tmpfile_base))
    eq(('%s%s%s'):format(cwd_dir, get_pathsep(), quote_dir), fn.getcwd())

    -- Without "curdir" in 'sessionoptions' no buffer-local directory is restored.
    clear()
    command('silent source ' .. session_file2)
    command(('b %s%s2'):format(get_pathsep(), tmpfile_base))
    eq(cwd_dir, fn.getcwd())
    eq(0, fn.haslocaldir(-1, -1, 0))
  end)

  it('restores buffer-local working directories when used with tabs', function()
    local tmpfile_base = file_prefix .. '-tmpfile'
    local cwd_dir = fn.getcwd()

    command(('edit %s1'):format(tmpfile_base))
    command('tabnew ')
    command(('edit %s2'):format(tmpfile_base))
    command('tcd ' .. tab_dir)
    command('bcd ..')
    command('bcd ' .. buf_dir)
    command('tabfirst')
    command('mksession ' .. session_file)

    -- Create a new test instance of Nvim.
    clear()

    command('source ' .. session_file)
    -- The ":tcd" during restore must not clear the buffer-local directory of the tab's
    -- first-loaded buffer: it must be set before that tab is ever (re)visited.
    eq(1, fn.haslocaldir(-1, -1, fn.bufnr(('%s2'):format(tmpfile_base))))
    -- First tab should have the original working directory.
    command('tabnext 1')
    eq(cwd_dir, fn.getcwd())
    -- Second tab should have the tab-local working directory.
    command('tabnext 2')
    eq(('%s%s%s'):format(cwd_dir, get_pathsep(), tab_dir), fn.getcwd(-1, 0))
    -- Buffer in second tab should have buffer-local working directory
    eq(('%s%s%s'):format(cwd_dir, get_pathsep(), buf_dir), fn.getcwd(-1, -1, 0))
  end)
end)
