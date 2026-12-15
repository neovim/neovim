local t = require('test.testutil')
local n = require('test.functional.testnvim')()

local describe, it, before_each = t.describe, t.it, t.before_each
local NIL = vim.NIL
local clear = n.clear
local command = n.command
local eq = t.eq
local api = n.api
local matches = t.matches
local source = n.source
local pcall_err = t.pcall_err
local exec_lua = n.exec_lua
local assert_alive = n.assert_alive
local feed = n.feed
local fn = n.fn

describe('nvim_get_commands', function()
  local function command_info(overrides)
    return vim.tbl_extend('force', {
      addr = NIL,
      bang = false,
      bar = false,
      complete = NIL,
      complete_arg = NIL,
      count = NIL,
      desc = '',
      range = NIL,
      register = false,
      keepscript = false,
      script_id = 0,
    }, overrides)
  end

  local cmd_dict = command_info({
    definition = 'echo "Hello World"',
    name = 'Hello',
    nargs = '1',
  })
  local cmd_dict2 = command_info({
    definition = 'pwd',
    name = 'Pwd',
    nargs = '?',
  })
  before_each(clear)

  it('gets empty list if no commands were defined', function()
    eq({}, api.nvim_get_commands({ builtin = false }))
  end)

  it('validation', function()
    eq('builtin=true not implemented', pcall_err(api.nvim_get_commands, { builtin = true }))
    eq("Invalid key: 'foo'", pcall_err(api.nvim_get_commands, { foo = 'blah' }))
  end)

  it('gets global user-defined commands', function()
    -- Define a command.
    command('command -nargs=1 Hello echo "Hello World"')
    eq({ Hello = cmd_dict }, api.nvim_get_commands({ builtin = false }))
    -- Define another command.
    command('command -nargs=? Pwd pwd')
    eq({ Hello = cmd_dict, Pwd = cmd_dict2 }, api.nvim_get_commands({ builtin = false }))
    -- Delete a command.
    command('delcommand Pwd')
    eq({ Hello = cmd_dict }, api.nvim_get_commands({ builtin = false }))
  end)

  it('gets buffer-local user-defined commands', function()
    -- Define a buffer-local command.
    command('command -buffer -nargs=1 Hello echo "Hello World"')
    eq({ Hello = cmd_dict }, api.nvim_buf_get_commands(0, { builtin = false }))
    -- Define another buffer-local command.
    command('command -buffer -nargs=? Pwd pwd')
    eq({ Hello = cmd_dict, Pwd = cmd_dict2 }, api.nvim_buf_get_commands(0, { builtin = false }))
    -- Delete a command.
    command('delcommand Pwd')
    eq({ Hello = cmd_dict }, api.nvim_buf_get_commands(0, { builtin = false }))

    -- {builtin=true} always returns empty for buffer-local case.
    eq({}, api.nvim_buf_get_commands(0, { builtin = true }))
  end)

  it('gets various command attributes', function()
    local cmd0 = command_info({
      addr = 'arguments',
      complete = 'dir',
      count = '10',
      definition = 'pwd <args>',
      name = 'TestCmd',
      nargs = '1',
      range = '10',
    })
    local cmd1 = command_info({
      complete = 'custom',
      complete_arg = 'ListUsers',
      definition = '!finger <args>',
      name = 'Finger',
      nargs = '+',
      script_id = 1,
    })
    local cmd2 = command_info({
      bang = true,
      definition = 'call \128\253R2_foo(<q-args>)',
      name = 'Cmd2',
      nargs = '*',
      script_id = 2,
    })
    local cmd3 = command_info({
      bar = true,
      definition = 'call \128\253R3_ohyeah()',
      name = 'Cmd3',
      nargs = '0',
      script_id = 3,
    })
    local cmd4 = command_info({
      definition = 'call \128\253R4_just_great()',
      name = 'Cmd4',
      nargs = '0',
      register = true,
      script_id = 4,
    })
    local previewCmd = command_info({
      complete = 'customlist',
      complete_arg = 's:cpt',
      definition = '',
      name = 'PreviewCmd',
      nargs = '1',
      script_id = 5,
    })
    local previewLuaCmd = command_info({
      -- RPC serializes Lua func as "<Lua N>" (normalized below).
      callback = '<Lua ?>',
      complete = '<Lua ?>',
      preview = '<Lua ?>',
      definition = '',
      desc = 'Preview Lua Cmd',
      name = 'PreviewLuaCmd',
      nargs = '1',
      script_id = -8, -- Lua
    })
    local withDesc = command_info({
      definition = 'echo "hi"',
      desc = 'Says hi',
      name = 'WithDesc',
      nargs = '0',
      script_id = -8,
    })

    source([[
      let s:foo = 1
      command -complete=custom,ListUsers -nargs=+ Finger !finger <args>
    ]])
    eq({ Finger = cmd1 }, api.nvim_get_commands({ builtin = false }))
    command('command -nargs=1 -complete=dir -addr=arguments -count=10 TestCmd pwd <args>')
    eq({ Finger = cmd1, TestCmd = cmd0 }, api.nvim_get_commands({ builtin = false }))

    source([[
      function! s:foo() abort
      endfunction
      command -bang -nargs=* Cmd2 call <SID>foo(<q-args>)
    ]])
    source([[
      function! s:ohyeah() abort
      endfunction
      command -bar -nargs=0 Cmd3 call <SID>ohyeah()
    ]])
    source([[
      function! s:just_great() abort
      endfunction
      command -register Cmd4 call <SID>just_great()
    ]])
    source([[
      function! s:cpt() abort
        return 1
      endfunction
      command -nargs=1 -complete=customlist,s:cpt PreviewCmd
    ]])
    source([[
      lua << EOF
      vim.api.nvim_create_user_command(
        'PreviewLuaCmd',
        function() end,
        {
          nargs = 1,
          complete = function() return 3 end,
          preview = function() return 4 end,
          desc = 'Preview Lua Cmd'
        }
      )
      vim.api.nvim_create_user_command(
        'WithDesc',
        'echo "hi"',
        { desc = 'Says hi' }
      )
      EOF
    ]])
    -- TODO(justinmk): Order is stable but undefined. Sort before return?
    local commands = api.nvim_get_commands({ builtin = false })
    -- Normalize the volatile ref id in the "<Lua N>" funcref hints.
    for _, k in ipairs({ 'callback', 'complete', 'preview' }) do
      commands.PreviewLuaCmd[k] = (commands.PreviewLuaCmd[k]:gsub('<Lua %d+.->', '<Lua ?>'))
    end
    eq({
      Cmd2 = cmd2,
      Cmd3 = cmd3,
      Cmd4 = cmd4,
      Finger = cmd1,
      TestCmd = cmd0,
      PreviewCmd = previewCmd,
      PreviewLuaCmd = previewLuaCmd,
      WithDesc = withDesc,
    }, commands)
  end)

  it('gets callbacks defined as Lua functions', function()
    exec_lua [[
      vim.api.nvim_create_user_command('CommandWithLuaCallback', function(opts)
        return 3
      end, {
        nargs = 1,
        preview = function() return 4 end,
        complete = function() return 5 end,
      })

      local cmd = vim.api.nvim_get_commands({})["CommandWithLuaCallback"]
      assert(cmd["callback"]() == 3)
      assert(cmd["preview"]() == 4)
      assert(cmd["complete"]() == 5)
    ]]
  end)

  it('reports addr = "chars" for -addr=chars and omits addr for -addr=lines', function()
    command('command -range -addr=chars CharCmd :')
    command('command -range -addr=lines LineCmd :')
    eq({
      CharCmd = command_info({
        addr = 'chars',
        definition = ':',
        name = 'CharCmd',
        nargs = '0',
        range = '.',
      }),
      LineCmd = command_info({
        definition = ':',
        name = 'LineCmd',
        nargs = '0',
        range = '.',
      }),
    }, api.nvim_get_commands({ builtin = false }))
  end)
end)

describe('nvim_create_user_command', function()
  local function eq_callback(expected, actual)
    eq(
      t.mergedicts_copy({
        bang = false,
        col1 = 0,
        col2 = 2147483647,
        line1 = 1,
        line2 = 1,
        mods = '',
        range = 0,
        reg = '',
        smods = {
          browse = false,
          confirm = false,
          emsg_silent = false,
          filter = { force = false, pattern = '' },
          hide = false,
          horizontal = false,
          keepalt = false,
          keepjumps = false,
          keepmarks = false,
          keeppatterns = false,
          lockmarks = false,
          noautocmd = false,
          noswapfile = false,
          sandbox = false,
          silent = false,
          split = '',
          tab = -1,
          unsilent = false,
          verbose = -1,
          vertical = false,
        },
      }, expected),
      actual
    )
  end

  before_each(clear)

  it('works with strings', function()
    api.nvim_create_user_command('SomeCommand', 'let g:command_fired = <args>', { nargs = 1 })
    command('SomeCommand 42')
    eq(42, api.nvim_eval('g:command_fired'))
  end)

  it('does not leak `preview` LuaRef on invalid `cmd`', function()
    local released = exec_lua(function()
      local weak = setmetatable({}, { __mode = 'v' })
      for i = 1, 10 do
        local cb = function() end
        weak[i] = cb
        pcall(vim.api.nvim_create_user_command, 'Bogus' .. i, {}, { preview = cb })
      end
      collectgarbage('collect')
      collectgarbage('collect')
      local n = 0
      for _ in pairs(weak) do
        n = n + 1
      end
      return n
    end)
    eq(0, released)
  end)

  it('works with Lua functions', function()
    exec_lua [[
      result = {}
      vim.api.nvim_create_user_command('CommandWithLuaCallback', function(opts)
        result = opts
      end, {
        nargs = "*",
        bang = true,
        count = 2,
      })
    ]]

    eq_callback(
      {
        name = 'CommandWithLuaCallback',
        args = [[this\  is    a\ test]],
        fargs = { 'this ', 'is', 'a test' },
        nargs = '*',
        count = 2,
      },
      exec_lua [=[
      vim.api.nvim_command([[CommandWithLuaCallback this\  is    a\ test]])
      return result
    ]=]
    )

    eq_callback(
      {
        name = 'CommandWithLuaCallback',
        args = [[this   includes\ a backslash: \\]],
        fargs = { 'this', 'includes a', 'backslash:', '\\' },
        nargs = '*',
        count = 2,
      },
      exec_lua [=[
      vim.api.nvim_command([[CommandWithLuaCallback this   includes\ a backslash: \\]])
      return result
    ]=]
    )

    eq_callback(
      {
        name = 'CommandWithLuaCallback',
        args = 'a\\b',
        fargs = { 'a\\b' },
        nargs = '*',
        count = 2,
      },
      exec_lua [=[
      vim.api.nvim_command('CommandWithLuaCallback a\\b')
      return result
    ]=]
    )

    eq_callback(
      {
        name = 'CommandWithLuaCallback',
        args = 'h\tey ',
        fargs = { [[h]], [[ey]] },
        bang = true,
        line1 = 10,
        line2 = 10,
        mods = 'confirm unsilent botright horizontal',
        nargs = '*',
        smods = {
          confirm = true,
          horizontal = true,
          split = 'botright',
          unsilent = true,
        },
        range = 1,
        count = 10,
      },
      exec_lua [=[
      vim.api.nvim_command('unsilent horizontal botright confirm 10CommandWithLuaCallback! h\tey ')
      return result
    ]=]
    )

    eq_callback(
      {
        name = 'CommandWithLuaCallback',
        args = 'h',
        fargs = { 'h' },
        line2 = 42,
        nargs = '*',
        range = 1,
        count = 42,
      },
      exec_lua [[
      vim.api.nvim_command('CommandWithLuaCallback 42 h')
      return result
    ]]
    )

    eq_callback(
      {
        name = 'CommandWithLuaCallback',
        args = '',
        fargs = {}, -- fargs works without args
        nargs = '*',
        count = 2,
      },
      exec_lua [[
      vim.api.nvim_command('CommandWithLuaCallback')
      return result
    ]]
    )

    -- f-args doesn't split when command nargs is 1 or "?"
    exec_lua [[
      result = {}
      vim.api.nvim_create_user_command('CommandWithOneOrNoArg', function(opts)
        result = opts
      end, {
        nargs = "?",
        bang = true,
        count = 2,
      })
    ]]

    eq_callback(
      {
        name = 'CommandWithOneOrNoArg',
        args = "hello I'm one argument",
        fargs = { "hello I'm one argument" }, -- Doesn't split args
        nargs = '?',
        count = 2,
      },
      exec_lua [[
      vim.api.nvim_command('CommandWithOneOrNoArg hello I\'m one argument')
      return result
    ]]
    )

    -- f-args is an empty table if no args were passed
    eq_callback(
      {
        name = 'CommandWithOneOrNoArg',
        args = '',
        fargs = {},
        nargs = '?',
        count = 2,
      },
      exec_lua [[
      vim.api.nvim_command('CommandWithOneOrNoArg')
      return result
    ]]
    )

    -- f-args is an empty table when the command nargs=0
    exec_lua [[
      result = {}
      vim.api.nvim_create_user_command('CommandWithNoArgs', function(opts)
        result = opts
      end, {
        nargs = 0,
        bang = true,
        count = 2,
        register = true,
      })
    ]]
    eq_callback(
      {
        name = 'CommandWithNoArgs',
        args = '',
        fargs = {},
        nargs = '0',
        count = 2,
      },
      exec_lua [[
      vim.cmd('CommandWithNoArgs')
      return result
    ]]
    )
    -- register can be specified
    eq_callback(
      {
        name = 'CommandWithNoArgs',
        args = '',
        fargs = {},
        nargs = '0',
        count = 2,
        reg = '+',
      },
      exec_lua [[
      vim.cmd('CommandWithNoArgs +')
      return result
    ]]
    )
  end)

  it('can define buffer-local commands', function()
    local bufnr = api.nvim_create_buf(false, false)
    api.nvim_buf_create_user_command(bufnr, 'Hello', '', {})
    matches('Not an editor command: Hello', pcall_err(command, 'Hello'))
    api.nvim_set_current_buf(bufnr)
    command('Hello')
    assert_alive()
    eq(
      'Invalid buffer id: 1234',
      pcall_err(api.nvim_buf_create_user_command, 1234, 'Hello', '', {})
    )
    assert_alive()
  end)

  it('can use a Lua complete function', function()
    exec_lua [[
      vim.api.nvim_create_user_command('Test', '', {
        nargs = "*",
        complete = function(arg, cmdline, pos)
          local options = {"aaa", "bbb", "ccc"}
          local t = {}
          for _, v in ipairs(options) do
            if string.find(v, "^" .. arg) then
              table.insert(t, v)
            end
          end
          return t
        end,
      })
    ]]

    feed(':Test a<Tab>')
    eq('Test aaa', fn.getcmdline())
    feed('<C-U>Test b<Tab>')
    eq('Test bbb', fn.getcmdline())
  end)

  it('no crash when Lua complete function errors #33447', function()
    exec_lua([[
      vim.api.nvim_create_user_command('Test','', {
          nargs = 1,
          complete = function() error() end
      })
    ]])
    feed(':Test <Tab>')
    eq('E5108: Lua function: nil', api.nvim_get_vvar('errmsg'))
    eq('Test ', fn.getcmdline())
    assert_alive()
  end)

  it('validation', function()
    matches(
      "Invalid 'desc'",
      pcall_err(
        exec_lua,
        [[
        vim.api.nvim_create_user_command('Bad', 'echo "hi"', { desc = 123 })
      ]]
      )
    )

    eq(
      "Invalid command name (must start with uppercase): 'test'",
      pcall_err(
        exec_lua,
        [[
      vim.api.nvim_create_user_command('test', 'echo "hi"', {})
    ]]
      )
    )
    eq(
      "Invalid command name: 't@'",
      pcall_err(
        exec_lua,
        [[
      vim.api.nvim_create_user_command('t@', 'echo "hi"', {})
    ]]
      )
    )
    eq(
      "Invalid command name: 'T@st'",
      pcall_err(
        exec_lua,
        [[
      vim.api.nvim_create_user_command('T@st', 'echo "hi"', {})
    ]]
      )
    )
    eq(
      "Invalid command name: 'Test!'",
      pcall_err(
        exec_lua,
        [[
      vim.api.nvim_create_user_command('Test!', 'echo "hi"', {})
    ]]
      )
    )
    eq(
      "Invalid command name: '💩'",
      pcall_err(
        exec_lua,
        [[
      vim.api.nvim_create_user_command('💩', 'echo "hi"', {})
    ]]
      )
    )
  end)

  it('smods can be used with nvim_cmd', function()
    exec_lua [[
      vim.api.nvim_create_user_command('MyEcho', function(opts)
        vim.api.nvim_cmd({ cmd = 'echo', args = { '&verbose' }, mods = opts.smods }, {})
      end, {})
    ]]
    eq('3', api.nvim_cmd({ cmd = 'MyEcho', mods = { verbose = 3 } }, { output = true }))

    eq(1, #api.nvim_list_tabpages())
    exec_lua [[
      vim.api.nvim_create_user_command('MySplit', function(opts)
        vim.api.nvim_cmd({ cmd = 'split', mods = opts.smods }, {})
      end, {})
    ]]
    api.nvim_cmd({ cmd = 'MySplit' }, {})
    eq(1, #api.nvim_list_tabpages())
    eq(2, #api.nvim_list_wins())
    api.nvim_cmd({ cmd = 'MySplit', mods = { tab = 1 } }, {})
    eq(2, #api.nvim_list_tabpages())
    eq(2, fn.tabpagenr())
    api.nvim_cmd({ cmd = 'MySplit', mods = { tab = 1 } }, {})
    eq(3, #api.nvim_list_tabpages())
    eq(2, fn.tabpagenr())
    api.nvim_cmd({ cmd = 'MySplit', mods = { tab = 3 } }, {})
    eq(4, #api.nvim_list_tabpages())
    eq(4, fn.tabpagenr())
    api.nvim_cmd({ cmd = 'MySplit', mods = { tab = 0 } }, {})
    eq(5, #api.nvim_list_tabpages())
    eq(1, fn.tabpagenr())
  end)

  it('"addr" flag allows ranges without explicit "range" flag', function()
    exec_lua([[
      vim.api.nvim_create_user_command('Test2', 'echo "hello <line1><line2>"', { addr = 'other' })
    ]])
    eq('hello 12', n.exec_capture('1,2Test2'))
  end)

  it('passes col1 and col2 to Lua callback and preserves addr = "chars" mode', function()
    api.nvim_buf_set_lines(0, 0, -1, false, { '0123456789', 'abcdefghij' })
    api.nvim_win_set_cursor(0, { 2, 3 })
    exec_lua([[
      vim.api.nvim_create_user_command('CharCmd', function(opts)
        _G.char_opts = {
          line1 = opts.line1,
          line2 = opts.line2,
          col1 = opts.col1,
          col2 = opts.col2,
          range = opts.range,
        }
      end, { range = true, addr = 'chars' })
    ]])

    command('1.3,2.7CharCmd')
    eq({ line1 = 1, line2 = 2, col1 = 3, col2 = 7, range = 2 }, exec_lua('return _G.char_opts'))

    command('2.4CharCmd')
    eq({ line1 = 2, line2 = 2, col1 = 4, col2 = 4, range = 1 }, exec_lua('return _G.char_opts'))

    -- Preserves addr = 'chars' mode ('char' in nvim_parse_cmd) on single-address and default range
    local maxcol = api.nvim_get_vvar('maxcol')
    eq('char', api.nvim_parse_cmd('CharCmd', {}).addr)
    eq('char', api.nvim_parse_cmd('1CharCmd', {}).addr)

    command('1CharCmd')
    eq(
      { line1 = 1, line2 = 1, col1 = 0, col2 = maxcol, range = 1 },
      exec_lua('return _G.char_opts')
    )

    api.nvim_win_set_cursor(0, { 2, 3 })
    command('CharCmd')
    eq(
      { line1 = 2, line2 = 2, col1 = 0, col2 = maxcol, range = 0 },
      exec_lua('return _G.char_opts')
    )
  end)
end)

describe('nvim_del_user_command', function()
  before_each(clear)

  it('can delete global commands', function()
    api.nvim_create_user_command('Hello', 'echo "Hi"', {})
    command('Hello')
    api.nvim_del_user_command('Hello')
    matches('Not an editor command: Hello', pcall_err(command, 'Hello'))
  end)

  it('can delete buffer-local commands', function()
    api.nvim_buf_create_user_command(0, 'Hello', 'echo "Hi"', {})
    command('Hello')
    api.nvim_buf_del_user_command(0, 'Hello')
    matches('Not an editor command: Hello', pcall_err(command, 'Hello'))
    eq('Invalid command (not found): Hello', pcall_err(api.nvim_buf_del_user_command, 0, 'Hello'))
    eq('Invalid command (not found): Bye', pcall_err(api.nvim_buf_del_user_command, 0, 'Bye'))
    eq('Invalid buffer id: 1234', pcall_err(api.nvim_buf_del_user_command, 1234, 'Hello'))
    assert_alive()
  end)
end)
