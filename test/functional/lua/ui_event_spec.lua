local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local Screen = require('test.functional.ui.screen')

local describe, it, before_each, after_each = t.describe, t.it, t.before_each, t.after_each
local eq = t.eq
local exec_lua = n.exec_lua
local clear = n.clear
local feed = n.feed
local fn = n.fn
local assert_log = t.assert_log
local check_close = n.check_close

local testlog = 'Xtest_lua_ui_event_log'

describe('vim.ui_attach', function()
  local screen
  before_each(function()
    clear()
    exec_lua [[
      ns = vim.api.nvim_create_namespace 'testspace'
      events = {}
      function on_event(event, ...)
        events[#events+1] = {event, ...}
        return true
      end

      function get_events()
        local ret_events = events
        events = {}
        return ret_events
      end
    ]]

    screen = Screen.new(40, 5)
  end)

  local function expect_events(expected)
    local evs = exec_lua 'return get_events(...)'
    eq(expected, evs, vim.inspect(evs))
  end

  it('can receive popupmenu events', function()
    exec_lua [[ vim.ui_attach(ns, {ext_popupmenu=true}, on_event) ]]
    feed('ifo')
    screen:expect {
      grid = [[
      fo^                                      |
      {1:~                                       }|*3
      {5:-- INSERT --}                            |
    ]],
    }

    fn.complete(1, { 'food', 'foobar', 'foo' })
    screen:expect {
      grid = [[
      food^                                    |
      {1:~                                       }|*3
      {5:-- INSERT --}                            |
    ]],
    }
    expect_events {
      {
        'popupmenu_show',
        { { 'food', '', '', '' }, { 'foobar', '', '', '' }, { 'foo', '', '', '' } },
        0,
        0,
        0,
        1,
      },
    }

    feed '<c-n>'
    screen:expect {
      grid = [[
      foobar^                                  |
      {1:~                                       }|*3
      {5:-- INSERT --}                            |
    ]],
    }
    expect_events {
      { 'popupmenu_select', 1 },
    }

    feed '<c-y>'
    screen:expect_unchanged()
    expect_events {
      { 'popupmenu_hide' },
    }

    -- vim.ui_detach() stops events, and reenables builtin pum immediately
    exec_lua [[
      vim.ui_detach(ns)
      vim.fn.complete(1, {'food', 'foobar', 'foo'})
    ]]

    screen:expect {
      grid = [[
      food^                                    |
      {12:food           }{1:                         }|
      {4:foobar         }{1:                         }|
      {4:foo            }{1:                         }|
      {5:-- INSERT --}                            |
    ]],
    }
    expect_events {}
  end)

  it('does not crash on exit', function()
    local p = n.spawn_wait(
      '--cmd',
      [[ lua ns = vim.api.nvim_create_namespace 'testspace' ]],
      '--cmd',
      [[ lua vim.ui_attach(ns, {ext_popupmenu=true}, function() end) ]],
      '--cmd',
      'quitall!'
    )
    eq(0, p.status)
  end)

  it('can receive accurate message kinds even if they are history', function()
    exec_lua([[
    vim.cmd.echomsg("'message1'")
    print('message2')
    vim.ui_attach(ns, { ext_messages = true }, on_event)
    vim.cmd.echomsg("'message3'")
    ]])
    feed(':messages<cr>')
    feed('<cr>')

    local actual = exec_lua([[
    return vim.tbl_filter(function (event)
      return event[1] == "msg_history_show"
    end, events)
    ]])
    eq({
      {
        'msg_history_show',
        {
          { 'echomsg', { { 0, 'message1', 0 } }, false },
          { 'lua_print', { { 0, 'message2', 0 } }, false },
          { 'echomsg', { { 0, 'message3', 0 } }, false },
        },
        false,
      },
    }, actual, vim.inspect(actual))
  end)

  it('ui_refresh() activates correct capabilities without remote UI', function()
    screen:detach()
    exec_lua('vim.ui_attach(ns, { ext_cmdline = true }, on_event)')
    eq(1, n.api.nvim_get_option_value('cmdheight', {}))
    exec_lua('vim.ui_detach(ns)')
    exec_lua('vim.ui_attach(ns, { ext_messages = true }, on_event)')
    n.api.nvim_set_option_value('cmdheight', 1, {})
    screen:attach()
    eq(1, n.api.nvim_get_option_value('cmdheight', {}))
  end)

  it("ui_refresh() sets 'cmdheight' for all open tabpages with ext_messages", function()
    exec_lua('vim.cmd.tabnew()')
    exec_lua('vim.ui_attach(ns, { ext_messages = true }, on_event)')
    exec_lua('vim.cmd.tabnext()')
    eq(0, n.api.nvim_get_option_value('cmdheight', {}))
  end)

  it("can attach ext_messages without changing 'cmdheight'", function()
    exec_lua('vim.ui_attach(ns, { ext_messages = true, set_cmdheight = false }, on_event)')
    eq(1, n.api.nvim_get_option_value('cmdheight', {}))
  end)

  it('avoids recursive flushing and invalid memory access with :redraw', function()
    exec_lua([[
      _G.cmdline = 0
      vim.ui_attach(ns, { ext_messages = true }, function(ev)
        if ev == 'msg_show' then
          vim.schedule(function() vim.cmd.redraw() end)
        elseif ev:find('cmdline') then
          _G.cmdline = _G.cmdline + (ev == 'cmdline_show' and 1 or 0)
          vim.api.nvim_buf_set_lines(0, 0, -1, false, { tostring(_G.cmdline) })
          vim.cmd('redraw')
        end
      end
    )]])
    screen:expect([[
      ^                                        |
      {1:~                                       }|*4
    ]])
    feed(':')
    screen:expect({
      grid = [[
        ^1                                       |
        {1:~                                       }|*4
      ]],
      cmdline = { { content = { { '' } }, firstc = ':', pos = 0 } },
    })
    feed('version<CR>')
    screen:expect({
      grid = [[
        ^2                                       |
        {1:~                                       }|*4
      ]],
      condition = function()
        eq('list_cmd', screen.messages[1].kind)
        screen.messages = {} -- Ignore the build dependent :version content
      end,
    })
    feed([[v<Esc>:call confirm("Save changes?", "&Yes\n&No\n&Cancel")<CR>]])
    screen:expect({
      grid = [[
        ^4                                       |
        {1:~                                       }|*4
      ]],
      cmdline = {
        { content = { { '' } }, hl = 'MoreMsg', pos = 0, prompt = '[Y]es, (N)o, (C)ancel: ' },
      },
      messages = { { content = { { 'Save changes?', 6, 'MoreMsg' } }, kind = 'confirm' } },
    })
    feed('n')
    screen:expect_unchanged()
  end)

  it("preserved 'incsearch/command' screen state after :redraw from ext_cmdline", function()
    exec_lua([[
      vim.cmd.norm('ifoobar')
      vim.cmd('1split cmdline')
      local buf = vim.api.nvim_get_current_buf()
      vim.cmd.wincmd('p')
      vim.ui_attach(ns, { ext_cmdline = true }, function(event, ...)
        if event == 'cmdline_show' then
          local content = select(1, ...)
          vim.api.nvim_buf_set_lines(buf, -2, -1, false, {content[1][2]})
          vim.cmd('redraw')
        end
        return true
      end)
    ]])
    -- Updates a cmdline window
    feed(':cmdline')
    screen:expect([[
      cmdline                                 |
      {2:cmdline [+]                             }|
      fooba^r                                  |
      {3:[No Name] [+]                           }|
                                              |
    ]])
    -- Does not clear 'incsearch' highlighting
    feed('<Esc>/foo')
    screen:expect([[
      foo                                     |
      {2:cmdline [+]                             }|
      {2:foo}ba^r                                  |
      {3:[No Name] [+]                           }|
                                              |
    ]])
    -- Shows new cmdline state during 'inccommand'
    feed('<Esc>:%s/bar/baz')
    screen:expect([[
      %s/bar/baz                              |
      {2:cmdline [+]                             }|
      foo{10:ba^z}                                  |
      {3:[No Name] [+]                           }|
                                              |
    ]])
  end)

  it('msg_show in fast context', function()
    exec_lua([[
    vim.cmd([=[
      function! F()
        sleep 1m
        return 'x'
      endfunction
    ]=])
    vim.ui_attach(ns, { ext_messages = true }, function(event, _, content)
      if event == "msg_show" then
        vim.api.nvim_get_runtime_file("foo", false)

        -- os_breakcheck() and :sleep do not poll in fast context.
        local chk = assert(vim.uv.new_check())
        _G.polls = 0
        chk:start(function() _G.polls = _G.polls + 1 end)
        vim.uv.sleep(25) -- Ensure that line_breakcheck() polls.
        vim.api.nvim_eval_statusline('%{F()}', {})
        chk:stop()
        chk:close()

        -- non-"fast-api" is not allowed in msg_show callback and should be scheduled
        local _, err = pcall(vim.api.nvim_buf_set_lines, 0, -2, -1, false, { content[1][2] })
        pcall(vim.api.nvim__redraw, { flush = true })
        vim.schedule(function()
          vim.api.nvim_buf_set_lines(0, -2, -1, false, { content[1][2], err })
        end)
      end
    end)
    ]])

    -- "fast-api" does not prevent aborting :function
    feed(':func Foo()<cr>bar<cr>endf<cr>:func Foo()<cr>')
    screen:expect({
      grid = [[
        ^E122: Function Foo already exists, add !|
         to replace it                          |
        E5560: nvim_buf_set_lines must not be ca|
        lled in a fast event context            |
        {1:~                                       }|
      ]],
      messages = {
        {
          content = { { 'E122: Function Foo already exists, add ! to replace it', 9, 'ErrorMsg' } },
          history = true,
          kind = 'emsg',
        },
      },
    })
    eq(0, exec_lua('return _G.polls'))
  end)

  it('ext_cmdline completion popupmenu', function()
    screen:try_resize(screen._width, 10)
    screen:add_extra_attr_ids { [100] = { background = Screen.colors.Black } }
    exec_lua([[
      vim.o.wildoptions = 'pum'
      local buf = vim.api.nvim_create_buf(false, true)
      vim.cmd('call setline(1, range(1, 10))')
      _G.win = vim.api.nvim_open_win(buf, false, {
        relative = 'editor',
        col = 3,
        row = 3,
        width = 20,
        height = 1,
        style = 'minimal',
        focusable = false,
        zindex = 300,
        _cmdline_offset = 0,
      })
      vim.ui_attach(ns, { ext_cmdline = true }, function(event, content, _, firstc)
        if event == 'cmdline_show' then
          local prompt = vim.api.nvim_win_get_config(_G.win)._cmdline_offset == 0
          prompt = (prompt and firstc or 'Excommand:') .. content[1][2]
          vim.api.nvim_buf_set_lines(buf, -2, -1, false, { prompt })
          vim.api.nvim_win_set_cursor(_G.win, { 1, #prompt })
          vim.api.nvim__redraw({ win = _G.win, cursor = true, flush = true })
        end
        return true
      end)
      vim.api.nvim_set_hl(0, 'Pmenu', {})
    ]])
    feed(':call buf<tab>')
    screen:expect([[
      1                                       |
      2                                       |
      3                                       |
      4  :call bufadd^(                        |
      5       {12: bufadd(        }{100: }               |
      6        bufexists(     {100: }               |
      7        buffer_exists( {12: }               |
      8        buffer_name(   {12: }               |
      9        buffer_number( {12: }               |
                                              |
    ]])
    exec_lua([[
      vim.api.nvim_win_set_config(_G.win, {
        relative = 'editor',
        col = 0,
        row = 1000,
        width = 1000,
        height = 1,
      })
      vim.api.nvim__redraw({flush = true})
    ]])
    screen:expect([[
      1                                       |
      2                                       |
      3                                       |
      4                                       |
      5       {12: bufadd(        }{100: }               |
      6        bufexists(     {100: }               |
      7        buffer_exists( {12: }               |
      8        buffer_name(   {12: }               |
      9        buffer_number( {12: }               |
      :call bufadd^(                           |
    ]])
    feed('<tab>')
    screen:expect([[
      1     bufadd(        {100: }                  |
      2    {12: bufexists(     }{100: }                  |
      3     buffer_exists( {100: }                  |
      4     buffer_name(   {100: }                  |
      5     buffer_number( {100: }                  |
      6     buflisted(     {100: }                  |
      7     bufload(       {12: }                  |
      8     bufloaded(     {12: }                  |
      9     bufname(       {12: }                  |
      :call bufexists^(                        |
    ]])
    -- Test different offset (e.g. for custom prompt)
    exec_lua('vim.api.nvim_win_set_config(_G.win, { _cmdline_offset = 9 })')
    feed('<Esc>:call buf<Tab>')
    screen:expect([[
      1             {12: bufadd(        }{100: }         |
      2              bufexists(     {100: }         |
      3              buffer_exists( {100: }         |
      4              buffer_name(   {100: }         |
      5              buffer_number( {100: }         |
      6              buflisted(     {100: }         |
      7              bufload(       {12: }         |
      8              bufloaded(     {12: }         |
      9              bufname(       {12: }         |
      Excommand:call bufadd^(                  |
    ]])
    -- _cmdline_offset remains set after being turned into a split.
    exec_lua(function()
      vim.fn.win_execute(_G.win, 'wincmd J')
    end)
    feed('<Tab>') -- Was a signed int overflow; offset was INT_MAX despite cmdline_win being set.
    eq(9, exec_lua('return vim.api.nvim_win_get_config(_G.win)._cmdline_offset'))
    -- No crash after _cmdline_offset window is closed #35584.
    exec_lua(function()
      vim.ui_detach(_G.ns)
      vim.api.nvim_win_close(_G.win, true)
    end)
    feed('<Esc>:<Tab>')
    n.assert_alive()
  end)

  it("does not crash with :norm 'showcmd' from shell message callback #38233", function()
    exec_lua(function()
      vim.ui_attach(vim.api.nvim_create_namespace(''), { ext_messages = true }, function(event)
        if event == 'msg_show' then
          vim.api.nvim_command('norm! G')
        end
      end)
    end)
    n.command('set showcmd | !echo "foo"')
    n.assert_alive()
  end)

  it('does not hang when ui_refresh() is triggered during statusline vim.wait() #31252', function()
    exec_lua(function()
      local attached = false
      function _G.stl_wait()
        if not attached then
          attached = true
          vim.schedule(function()
            vim.ui_attach(_G.ns, { ext_messages = true }, _G.on_event)
          end)
          vim.wait(500, function()
            return vim.o.cmdheight == 0
          end, 10)
        end
        return 'ok'
      end
      vim.o.laststatus = 2
      vim.o.statusline = '%{%v:lua.stl_wait()%}'
    end)
    screen:expect([[
      ^                                        |
      {1:~                                       }|*3
      {3:ok                                      }|
    ]])
    eq(0, n.api.nvim_get_option_value('cmdheight', {}))
  end)
end)

describe('vim.ui_attach', function()
  before_each(function()
    clear({ env = { NVIM_LOG_FILE = testlog } })
  end)

  after_each(function()
    check_close()
    os.remove(testlog)
  end)

  it('callback error is logged', function()
    exec_lua([[
      local ns = vim.api.nvim_create_namespace('test')
      vim.ui_attach(ns, { ext_popupmenu = true }, function() error(42) end)
    ]])
    feed('ifoo<CR>foobar<CR>fo<C-X><C-N>')
    assert_log(
      'Error in "popupmenu_show" UI event handler %(ns=test%):[\r\n\t ]+Lua: .*: 42',
      testlog,
      100
    )
  end)

  it('detaches after excessive errors', function()
    local screen = Screen.new(66, 10)
    screen:add_extra_attr_ids({ [100] = { bold = true, foreground = Screen.colors.SeaGreen } })
    exec_lua([[
      vim.ui_attach(vim.api.nvim_create_namespace(''), { ext_messages = true }, function(ev)
        if ev == 'msg_show' then
          error('foo')
        end
      end)
    ]])
    feed('@@')
    screen:expect({
      grid = [[
        {100:Press ENTER or type command to continue}                           |
        {9:Error in "msg_show" UI event handler (ns=(UNKNOWN PLUGIN)):}       |
        {9:fast context failure}                                              |
        {9:Error in "msg_show" UI event handler (ns=(UNKNOWN PLUGIN)):}       |
        {9:Lua: [string "<nvim>"]:3: foo}                                     |
        {9:stack traceback:}                                                  |
        {9:        [C]: in function 'error'}                                  |
        {9:        [string "<nvim>"]:3: in function <[string "<nvim>"]:1>}    |
        {9:Excessive errors in vim.ui_attach() callback (ns=(UNKNOWN PLUGIN))}|
        {100:Press ENTER or type command to continue}^                           |
      ]],
      condition = function()
        screen.messages = {}
      end,
    })
    feed('<Esc>')

    -- Also when scheduled
    exec_lua([[
      vim.ui_attach(vim.api.nvim_create_namespace(''), { ext_messages = true }, function(ev)
        if ev == 'msg_show' then
          vim.schedule(function() error('foo') end)
        end
      end)
    ]])
    feed('@@')
    screen:expect({
      grid = [[
                                                                          |
        {1:~                                                                 }|*6
        {3:                                                                  }|
        {9:Excessive errors in vim.ui_attach() callback (ns=(UNKNOWN PLUGIN))}|
        {100:Press ENTER or type command to continue}^                           |
      ]],
      condition = function()
        screen.messages = {}
      end,
    })
  end)

  it('sourcing invalid file does not crash #32166', function()
    exec_lua([[
      local ns = vim.api.nvim_create_namespace("")
      vim.ui_attach(ns, { ext_messages = true }, function() end)
    ]])
    feed((':luafile %s<CR>'):format(testlog))
    n.assert_alive()
  end)
end)
