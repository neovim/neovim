local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local Screen = require('test.functional.ui.screen')
local tt = require('test.functional.testterm')
local describe, it, after_each, pending, finally =
  t.describe, t.it, t.after_each, t.pending, t.finally
local uv = vim.uv

local api = n.api
local feed = n.feed
local eq = t.eq
local neq = t.neq
local clear = n.clear
local ok = t.ok
local fn = n.fn
local nvim_prog = n.nvim_prog
local retry = t.retry
local write_file = t.write_file
local assert_log = t.assert_log
local check_close = n.check_close
local is_os = t.is_os

local testlog = 'Xtest-embed-log'

local function test_embed(ext_linegrid)
  local screen
  local function startup(...)
    clear { args_rm = { '--headless' }, args = { ... } }

    -- attach immediately after startup, for early UI
    screen = Screen.new(60, 8, { ext_linegrid = ext_linegrid })
    screen:add_extra_attr_ids {
      [100] = { foreground = Screen.colors.NvimDarkCyan },
      [101] = { foreground = Screen.colors.NvimDarkRed },
      [102] = {
        background = Screen.colors.NvimLightGrey4,
        foreground = Screen.colors.NvimDarkGrey2,
      },
    }
  end

  it('can display errors', function()
    startup('--cmd', 'echoerr invalid+')
    screen:expect([[
                                                                  |*4
      {3:                                                            }|
      {9:Error in pre-vimrc command line:}                            |
      {9:E121: Undefined variable: invalid}                           |
      {6:Press ENTER or type command to continue}^                     |
    ]])

    feed('<cr>')
    screen:expect([[
      ^                                                            |
      {1:~                                                           }|*6
                                                                  |
    ]])
  end)

  it("doesn't erase output when setting color scheme", function()
    if t.is_os('openbsd') then
      pending('FIXME #10804')
    end
    startup('--cmd', 'echoerr "foo"', '--cmd', 'color default', '--cmd', 'echoerr "bar"')
    screen:expect([[
                                                                  |*3
      {102:                                                            }|
      {9:Error in pre-vimrc command line:}                            |
      {9:foo}                                                         |
      {101:bar}                                                         |
      {100:Press ENTER or type command to continue}^                     |
    ]])
  end)

  it("doesn't erase output when setting Normal colors", function()
    startup('--cmd', 'echoerr "foo"', '--cmd', 'hi Normal guibg=Green', '--cmd', 'echoerr "bar"')
    screen:expect {
      grid = [[
                                                                  |*3
      {3:                                                            }|
      {9:Error in pre-vimrc command line:}                            |
      {9:foo}                                                         |
      {9:bar}                                                         |
      {6:Press ENTER or type command to continue}^                     |
    ]],
      condition = function()
        eq(Screen.colors.Green, screen.default_colors.rgb_bg)
      end,
    }
  end)
end

describe('--embed UI on startup (ext_linegrid=true)', function()
  test_embed(true)
end)
describe('--embed UI on startup (ext_linegrid=false)', function()
  test_embed(false)
end)

describe('--embed UI', function()
  after_each(function()
    check_close()
    os.remove(testlog)
  end)

  it('can pass stdin', function()
    local pipe = assert(uv.pipe())

    local writer = assert(uv.new_pipe(false))
    writer:open(pipe.write)

    clear { args_rm = { '--headless' }, io_extra = pipe.read, env = { NVIM_LOG_FILE = testlog } }

    -- attach immediately after startup, for early UI
    local screen = Screen.new(40, 8, { stdin_fd = 3 }, false)
    screen.rpc_async = true -- Avoid hanging. #24888
    screen:attach()

    writer:write 'hello nvim\nfrom external input\n'
    writer:shutdown(function()
      writer:close()
    end)

    screen:expect [[
      ^hello nvim                              |
      from external input                     |
      {1:~                                       }|*5
                                              |
    ]]

    -- stdin (rpc input) still works
    feed 'o'
    screen:expect [[
      hello nvim                              |
      ^                                        |
      from external input                     |
      {1:~                                       }|*4
      {5:-- INSERT --}                            |
    ]]

    if not is_os('win') then
      assert_log('Failed to get flags on descriptor 3: Bad file descriptor', testlog, 100)
    end
  end)

  it('ignores "[-s] -" if UI did not forward stdin (stdin_fd=nil)', function()
    t.skip(is_os('win'), 'uses sh')
    clear()
    local child_server = assert(n.new_pipename())
    -- stdin is the RPC channel, so fd 0 is stderr: the terminal (like the TUI's tty).
    tt.setup_screen(
      nil,
      {
        'sh',
        '-c',
        'sleep 99 | exec "$0" "$@"',
        nvim_prog,
        '--embed',
        '--listen',
        child_server,
        '--clean',
        '-s',
        '-',
        '-',
      },
      nil,
      {
        VIMRUNTIME = os.getenv('VIMRUNTIME'),
        NVIM_TEST = os.getenv('NVIM_TEST'),
        XDG_RUNTIME_DIR = os.getenv('XDG_RUNTIME_DIR'),
      }
    )
    local child_session = retry(nil, nil, function()
      return n.connect(child_server)
    end)
    tt.feed_data('ifoo\27\n\4') -- Pending input: keys for "-s -", text for "-".
    Screen.new(40, 6, nil, child_session)
    eq({ true, { '' } }, { child_session:request('nvim_buf_get_lines', 0, 0, -1, false) })
  end)

  it('can pass stdin to -q - #17523', function()
    write_file(
      'Xbadfile.c',
      [[
      /* some file with an error */
      main() {
        functionCall(arg; arg, arg);
        return 666
      }
      ]]
    )
    finally(function()
      os.remove('Xbadfile.c')
    end)

    local pipe = assert(uv.pipe())

    local writer = assert(uv.new_pipe(false))
    writer:open(pipe.write)

    clear { args_rm = { '--headless' }, args = { '-q', '-' }, io_extra = pipe.read }

    -- attach immediately after startup, for early UI
    local screen = Screen.new(60, 8, { stdin_fd = 3 }, false)
    screen.rpc_async = true -- Avoid hanging. #24888
    screen:attach()

    writer:write [[Xbadfile.c:4:12: error: expected ';' before '}' token]]
    writer:shutdown(function()
      writer:close()
    end)

    screen:expect [[
      /* some file with an error */                               |
      main() {                                                    |
        functionCall(arg; arg, arg);                              |
        return 66^6                                                |
      }                                                           |
      {1:~                                                           }|*2
      (1 of 1): error: expected ';' before '}' token              |
    ]]

    -- stdin (rpc input) still works
    feed 'A'
    screen:expect [[
      /* some file with an error */                               |
      main() {                                                    |
        functionCall(arg; arg, arg);                              |
        return 666^                                                |
      }                                                           |
      {1:~                                                           }|*2
      {5:-- INSERT --}                                                |
    ]]

    eq('-', api.nvim_get_option_value('errorfile', {}))
  end)

  it('only sets background colors once even if overridden', function()
    local screen, current, seen
    local function handle_default_colors_set(_, _, rgb_bg, _, _, _)
      seen[rgb_bg] = true
      current = rgb_bg
    end
    local function startup(...)
      seen = {}
      current = nil
      clear { args_rm = { '--headless' }, args = { ... } }

      -- attach immediately after startup, for early UI
      screen = Screen.new(40, 8)
      screen._handle_default_colors_set = handle_default_colors_set
    end

    startup()
    screen:expect {
      condition = function()
        eq(16777215, current)
      end,
    }
    eq({ [16777215] = true }, seen)

    -- NB: by accident how functional/testutil.lua currently handles the default color scheme, the
    -- above is sufficient to test the behavior. But in case that workaround is removed, we need
    -- a test with an explicit override like below, so do it to remain safe.
    startup('--cmd', 'hi NORMAL guibg=#FF00FF')
    screen:expect {
      condition = function()
        eq(16711935, current)
      end,
    }
    eq({ [16711935] = true }, seen) -- we only saw the last one, despite 16777215 was set internally earlier
  end)

  it('updates cwd of attached UI #21771', function()
    clear { args_rm = { '--headless' } }
    api.nvim_set_current_dir(t.paths.test_source_path)

    local screen = Screen.new(40, 8)

    screen:expect {
      condition = function()
        eq(t.paths.test_source_path, screen.pwd)
      end,
    }

    -- Change global cwd
    n.command(string.format('cd %s/src/nvim', t.paths.test_source_path))

    screen:expect {
      condition = function()
        eq(string.format('%s/src/nvim', t.paths.test_source_path), screen.pwd)
      end,
    }

    -- Split the window and change the cwd in the split
    n.command('new')
    n.command(string.format('lcd %s/test', t.paths.test_source_path))

    screen:expect {
      condition = function()
        eq(string.format('%s/test', t.paths.test_source_path), screen.pwd)
      end,
    }

    -- Move to the original window
    n.command('wincmd p')

    screen:expect {
      condition = function()
        eq(string.format('%s/src/nvim', t.paths.test_source_path), screen.pwd)
      end,
    }

    -- Change global cwd again
    n.command(string.format('cd %s', t.paths.test_source_path))

    screen:expect {
      condition = function()
        eq(t.paths.test_source_path, screen.pwd)
      end,
    }

    -- ctx_switch may temporarily switch CWD numerous times. The "chdir" ui-event should NOT be sent
    -- if CWD did not actually change outside of the temp context.
    local chdirs = 0
    function screen:_handle_chdir()
      chdirs = chdirs + 1
    end
    n.exec_lua(function(dir)
      local b = vim.fn.bufadd('Xtest-ui-chdir')
      vim.fn.bufload(b)
      vim.api.nvim_buf_call(b, function()
        vim.cmd.bcd(dir)
      end)
      vim.api.nvim_buf_call(b, function() end)
      vim.fn.setline(1, 'done')
    end, ('%s/src'):format(t.paths.test_source_path))
    screen:expect { any = 'done' }
    eq(0, chdirs)
  end)

  it('closing stdio with another remote UI does not leak memory #36392', function()
    clear({ args_rm = { '--headless' } })
    Screen.new()
    eq(1, #api.nvim_list_uis())
    local server = api.nvim_get_vvar('servername')
    local other_session = n.connect(server)
    Screen.new(nil, nil, nil, other_session)
    eq(2, #api.nvim_list_uis())
    check_close()
    other_session:close()
  end)
end)

describe('--embed --listen', function()
  it('NONE supports a UI on stdio #43017', function()
    clear { args_rm = { '--headless' }, args = { '--listen', 'NONE' } }
    eq({}, fn.serverlist())
    eq('', api.nvim_get_vvar('servername'))
    eq(0, api.nvim_get_vvar('vim_did_enter'))
    local screen = Screen.new(40, 6)
    screen:expect(function()
      eq(1, api.nvim_get_vvar('vim_did_enter'))
    end)
    eq('stdio', api.nvim_get_chan_info(1).stream)
  end)

  it('NONE exits on EOF when stdin is not a pipe/socket #43017', function()
    clear()
    local result = n.exec_lua(function()
      return vim.system({ vim.v.progpath, '--clean', '--embed', '--listen', 'NONE' }):wait(10000)
    end)
    eq('', result.stderr)
    eq(1, result.code)
  end)

  it('waits for UI on listening address', function()
    clear()
    local child_server = assert(n.new_pipename())
    fn.jobstart({
      nvim_prog,
      '--embed',
      '--listen',
      child_server,
      '--clean',
      '--cmd',
      'colorscheme vim',
    })
    retry(nil, nil, function()
      neq(nil, uv.fs_stat(child_server))
    end)

    local child_session = n.connect(child_server)

    local info_ok, api_info = child_session:request('nvim_get_api_info')
    ok(info_ok)
    eq(2, #api_info)
    ok(api_info[1] > 2, 'channel_id > 2', api_info[1])

    child_session:request(
      'nvim_exec2',
      [[
      let g:evs = []
      autocmd UIEnter * call add(g:evs, $"UIEnter:{v:event.chan}")
      autocmd VimEnter * call add(g:evs, "VimEnter")
    ]],
      {}
    )

    -- VimEnter and UIEnter shouldn't be triggered until after attach
    local var_ok, var = child_session:request('nvim_get_var', 'evs')
    ok(var_ok)
    eq({}, var)

    local child_screen = Screen.new(40, 6, nil, child_session)
    child_screen:expect {
      grid = [[
      ^                                        |
      {1:~                                       }|*3
      {2:[No Name]             0,0-1          All}|
                                              |
    ]],
      attr_ids = {
        [1] = { foreground = Screen.colors.Blue, bold = true },
        [2] = { reverse = true, bold = true },
      },
    }

    -- VimEnter and UIEnter should now be triggered
    var_ok, var = child_session:request('nvim_get_var', 'evs')
    ok(var_ok)
    eq({ 'VimEnter', ('UIEnter:%d'):format(api_info[1]) }, var)
  end)

  it('waits for UI if stdin is not a pipe/socket', function()
    clear()
    local child_server = assert(n.new_pipename())
    -- In :terminal, stdin is a tty.
    local screen = tt.setup_child_nvim(
      { '--embed', '--listen', child_server, '--clean' },
      { cols = 256 } --  Wide screen so the message doesn't wrap.
    )
    screen:expect({ any = ('waiting for UI, listening on: "%s"'):format(vim.pesc(child_server)) })

    local child_session = n.connect(child_server)
    eq({ true, 0 }, { child_session:request('nvim_get_vvar', 'vim_did_enter') })
    local child_screen = Screen.new(40, 6, nil, child_session)
    child_screen:expect({ any = vim.pesc('[No Name]') })

    -- The UI can claim the server: Nvim self-exits when the UI disconnects.
    child_session:request('nvim_chan_set', 0, { detach = false })
    child_session:close()
    screen:expect({ any = 'Process exited' })
  end)

  it('"-" reads stdin if stdin is not the UI channel', function()
    t.skip(is_os('win'), 'CTRL-D is not EOF on Windows')
    clear()
    local child_server = assert(n.new_pipename())
    local screen = tt.setup_child_nvim({ '--embed', '--listen', child_server, '--clean', '-' })
    screen:expect({ any = 'waiting for UI' })
    tt.feed_data('foo\n\4') -- CTRL-D: EOF

    local child_session = n.connect(child_server)
    Screen.new(40, 6, nil, child_session)
    eq({ true, { 'foo' } }, { child_session:request('nvim_buf_get_lines', 0, 0, -1, false) })

    child_session:request('nvim_chan_set', 0, { detach = false })
    child_session:close()
    screen:expect({ any = 'Process exited' })
  end)
end)
