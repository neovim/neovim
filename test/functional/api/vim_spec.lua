local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local Screen = require('test.functional.ui.screen')
local describe, it, before_each, after_each, setup, teardown, finally =
  t.describe, t.it, t.before_each, t.after_each, t.setup, t.teardown, t.finally
local uv = vim.uv

local dedent = t.dedent
local assert_alive = n.assert_alive
local NIL = vim.NIL
local clear, eq, neq = n.clear, t.eq, t.neq
local command = n.command
local command_output = n.api.nvim_command_output
local exec = n.exec
local exec_capture = n.exec_capture
local eval = n.eval
local expect = n.expect
local fn = n.fn
local api = n.api
local matches = t.matches
local pesc = vim.pesc
local mkdir_p = n.mkdir_p
local ok, nvim_async, feed = t.ok, n.nvim_async, n.feed
local async_meths = n.async_meths
local is_os = t.is_os
local parse_context = n.parse_context
local request = n.request
local rmdir = n.rmdir
local source = n.source
local next_msg = n.next_msg
local tmpname = t.tmpname
local write_file = t.write_file
local exec_lua = n.exec_lua
local insert = n.insert
local skip = t.skip

local pcall_err = t.pcall_err
local format_string = require('test.format_string').format_string
local intchar2lua = t.intchar2lua
local mergedicts_copy = t.mergedicts_copy
local endswith = vim.endswith

describe('API', function()
  before_each(clear)

  it('validates requests', function()
    -- RPC
    matches('Invalid method: bogus$', pcall_err(request, 'bogus'))
    matches('Invalid method: … の り 。…$', pcall_err(request, '… の り 。…'))
    matches('Invalid method: <empty>$', pcall_err(request, ''))

    -- Non-RPC: rpcrequest(v:servername) uses internal channel.
    matches(
      'Invalid method: … の り 。…$',
      pcall_err(
        request,
        'nvim_eval',
        [=[rpcrequest(sockconnect('pipe', v:servername, {'rpc':1}), '… の り 。…')]=]
      )
    )
    matches(
      'Invalid method: bogus$',
      pcall_err(
        request,
        'nvim_eval',
        [=[rpcrequest(sockconnect('pipe', v:servername, {'rpc':1}), 'bogus')]=]
      )
    )

    -- XXX: This must be the last one, else next one will fail:
    --      "Packer instance already working. Use another Packer ..."
    matches("can't serialize object of type .$", pcall_err(request, nil))
  end)

  it('handles errors in async requests', function()
    local error_types = api.nvim_get_api_info()[2].error_types
    nvim_async('bogus')
    eq({
      'notification',
      'nvim_error_event',
      { error_types.Exception.id, 'Invalid method: bogus' },
    }, next_msg())
    -- error didn't close channel.
    assert_alive()
  end)

  it('failed async request emits nvim_error_event', function()
    local error_types = api.nvim_get_api_info()[2].error_types
    async_meths.nvim_command('bogus')
    eq({
      'notification',
      'nvim_error_event',
      { error_types.Exception.id, 'Vim:E492: Not an editor command: bogus' },
    }, next_msg())
    -- error didn't close channel.
    assert_alive()
  end)

  it('input is processed first if followed immediately by non-fast events', function()
    api.nvim_set_current_line('ab')
    async_meths.nvim_input('x')
    async_meths.nvim_exec_lua('_G.res1 = vim.api.nvim_get_current_line()', {})
    async_meths.nvim_exec_lua('_G.res2 = vim.api.nvim_get_current_line()', {})
    eq({ 'b', 'b' }, exec_lua('return { _G.res1, _G.res2 }'))
    -- Also test with getchar()
    async_meths.nvim_command('let g:getchar = 1 | call getchar() | let g:getchar = 0')
    eq(1, api.nvim_get_var('getchar'))
    async_meths.nvim_input('x')
    async_meths.nvim_exec_lua('_G.res1 = vim.g.getchar', {})
    async_meths.nvim_exec_lua('_G.res2 = vim.g.getchar', {})
    eq({ 0, 0 }, exec_lua('return { _G.res1, _G.res2 }'))
  end)

  it('does not set CA_COMMAND_BUSY #7254', function()
    command('split')
    command('autocmd WinEnter * startinsert')
    command('wincmd w')
    eq({ mode = 'i', blocking = false }, api.nvim_get_mode())
  end)

  describe('nvim_exec2', function()
    it('always returns table', function()
      -- In built version this results into `vim.empty_dict()`
      eq({}, api.nvim_exec2('echo "Hello"', {}))
      eq({}, api.nvim_exec2('echo "Hello"', { output = false }))
      eq({ output = 'Hello' }, api.nvim_exec2('echo "Hello"', { output = true }))
    end)

    it('default options', function()
      -- Should be equivalent to { output = false }
      api.nvim_exec2("let x0 = 'a'", {})
      eq('a', api.nvim_get_var('x0'))
    end)

    it('one-line input', function()
      api.nvim_exec2("let x1 = 'a'", { output = false })
      eq('a', api.nvim_get_var('x1'))
    end)

    it(':verbose set {option}?', function()
      api.nvim_exec2('set nowrap', { output = false })
      eq(
        { output = 'nowrap\n\tLast set from anonymous :source line 1' },
        api.nvim_exec2('verbose set wrap?', { output = true })
      )

      -- Using script var to force creation of a script item
      api.nvim_exec2(
        [[
        let s:a = 1
        set nowrap
      ]],
        { output = false }
      )
      eq(
        { output = 'nowrap\n\tLast set from anonymous :source (script id 1) line 2' },
        api.nvim_exec2('verbose set wrap?', { output = true })
      )
    end)

    it('multiline input', function()
      -- Heredoc + empty lines.
      api.nvim_exec2("let x2 = 'a'\n", { output = false })
      eq('a', api.nvim_get_var('x2'))
      api.nvim_exec2('lua <<EOF\n\n\n\ny=3\n\n\nEOF', { output = false })
      eq(3, api.nvim_eval("luaeval('y')"))

      eq({}, api.nvim_exec2('lua <<EOF\ny=3\nEOF', { output = false }))
      eq(3, api.nvim_eval("luaeval('y')"))

      -- Multiple statements
      api.nvim_exec2('let x1=1\nlet x2=2\nlet x3=3\n', { output = false })
      eq(1, api.nvim_eval('x1'))
      eq(2, api.nvim_eval('x2'))
      eq(3, api.nvim_eval('x3'))

      -- Functions
      api.nvim_exec2('function Foo()\ncall setline(1,["xxx"])\nendfunction', { output = false })
      eq('', api.nvim_get_current_line())
      api.nvim_exec2('call Foo()', { output = false })
      eq('xxx', api.nvim_get_current_line())

      -- Autocmds
      api.nvim_exec2('autocmd BufAdd * :let x1 = "Hello"', { output = false })
      command('new foo')
      eq('Hello', request('nvim_eval', 'g:x1'))

      -- Line continuations
      api.nvim_exec2(
        [[
        let abc = #{
          \ a: 1,
         "\ b: 2,
          \ c: 3
          \ }]],
        { output = false }
      )
      eq({ a = 1, c = 3 }, request('nvim_eval', 'g:abc'))

      -- try no spaces before continuations to catch off-by-one error
      api.nvim_exec2('let ab = #{\n\\a: 98,\n"\\ b: 2\n\\}', { output = false })
      eq({ a = 98 }, request('nvim_eval', 'g:ab'))

      -- Script scope (s:)
      eq(
        { output = 'ahoy! script-scoped varrrrr' },
        api.nvim_exec2(
          [[
          let s:pirate = 'script-scoped varrrrr'
          function! s:avast_ye_hades(s) abort
            return a:s .. ' ' .. s:pirate
          endfunction
          echo <sid>avast_ye_hades('ahoy!')
        ]],
          { output = true }
        )
      )

      eq(
        { output = "{'output': 'ahoy! script-scoped varrrrr'}" },
        api.nvim_exec2(
          [[
          let s:pirate = 'script-scoped varrrrr'
          function! Avast_ye_hades(s) abort
            return a:s .. ' ' .. s:pirate
          endfunction
          echo nvim_exec2('echo Avast_ye_hades(''ahoy!'')', {'output': v:true})
        ]],
          { output = true }
        )
      )

      matches(
        'Vim%(echo%):E121: Undefined variable: s:pirate$',
        pcall_err(
          request,
          'nvim_exec2',
          [[
          let s:pirate = 'script-scoped varrrrr'
          call nvim_exec2('echo s:pirate', {'output': v:true})
        ]],
          { output = false }
        )
      )

      -- Script items are created only on script var access
      eq(
        { output = '1\n0' },
        api.nvim_exec2(
          [[
          echo expand("<SID>")->empty()
          let s:a = 123
          echo expand("<SID>")->empty()
        ]],
          { output = true }
        )
      )

      eq(
        { output = '1\n0' },
        api.nvim_exec2(
          [[
          echo expand("<SID>")->empty()
          function s:a() abort
          endfunction
          echo expand("<SID>")->empty()
        ]],
          { output = true }
        )
      )

      -- nvim_exec2 script items have no name; :scriptnames/expand('<script>') shouldn't crash.
      local anon_sid = api
        .nvim_exec2(
          [[
          let s:x = 1
          echo expand('<SID>')
        ]],
          { output = true }
        ).output
        :match('<SNR>(%d+)_')
      eq('Vim(scriptnames):E474: Invalid argument', pcall_err(command, anon_sid .. 'scriptnames'))

      matches(
        'E1274:',
        pcall_err(
          api.nvim_exec2,
          [[
          func s:Foo()
            verbose call expand('<script>')
          endfunc
          call s:Foo()
        ]]
        )
      )
      matches(
        'E1274:',
        pcall_err(
          api.nvim_exec2,
          [[
          let s:a = 1
          autocmd User foo verbose call expand('<script>')
          doautocmd User foo
        ]]
        )
      )
    end)

    it('non-ASCII input', function()
      api.nvim_exec2(
        [=[
        new
        exe "normal! i ax \n Ax "
        :%s/ax/--a1234--/g | :%s/Ax/--A1234--/g
      ]=],
        { output = false }
      )
      command('1')
      eq(' --a1234-- ', api.nvim_get_current_line())
      command('2')
      eq(' --A1234-- ', api.nvim_get_current_line())

      api.nvim_exec2(
        [[
        new
        call setline(1,['xxx'])
        call feedkeys('r')
        call feedkeys('ñ', 'xt')
      ]],
        { output = false }
      )
      eq('ñxx', api.nvim_get_current_line())
    end)

    it('can use :finish', function()
      api.nvim_exec2('let g:var = 123\nfinish\nlet g:var = 456', {})
      eq(123, api.nvim_get_var('var'))
    end)

    it('execution error', function()
      eq(
        'nvim_exec2(), line 1: Vim:E492: Not an editor command: bogus_command',
        pcall_err(request, 'nvim_exec2', 'bogus_command', {})
      )
      eq('', api.nvim_eval('v:errmsg')) -- v:errmsg was not updated.
      eq('', eval('v:exception'))

      eq(
        'nvim_exec2(), line 1: Vim(buffer):E86: Buffer 23487 does not exist',
        pcall_err(request, 'nvim_exec2', 'buffer 23487', {})
      )
      eq('', eval('v:errmsg')) -- v:errmsg was not updated.
      eq('', eval('v:exception'))
    end)

    it('recursion', function()
      local fname = tmpname()
      write_file(fname, 'let x1 = "set from :source file"\n')
      -- nvim_exec2
      --   :source
      --     nvim_exec2
      request('nvim_exec2', [[
        let x2 = substitute('foo','o','X','g')
        let x4 = 'should be overwritten'
        call nvim_exec2("source ]] .. fname .. [[\nlet x3 = substitute('foo','foo','set by recursive nvim_exec2','g')\nlet x5='overwritten'\nlet x4=x5\n", {'output': v:false})
      ]], { output = false })
      eq('set from :source file', request('nvim_get_var', 'x1'))
      eq('fXX', request('nvim_get_var', 'x2'))
      eq('set by recursive nvim_exec2', request('nvim_get_var', 'x3'))
      eq('overwritten', request('nvim_get_var', 'x4'))
      eq('overwritten', request('nvim_get_var', 'x5'))
      os.remove(fname)
    end)

    it('traceback', function()
      local fname = tmpname()
      write_file(fname, 'echo "hello"\n')
      local sourcing_fname = tmpname()
      write_file(sourcing_fname, 'call nvim_exec2("source ' .. fname .. '", {"output": v:false})\n')
      api.nvim_exec2('set verbose=2', { output = false })
      local traceback_output = dedent([[
        sourcing "nvim_exec2()"
        line 1: sourcing "nvim_exec2() called at nvim_exec2():1"
        line 1: sourcing "%s"
        line 1: sourcing "nvim_exec2() called at %s:1"
        line 1: sourcing "%s"
        hello
        finished sourcing %s
        continuing in nvim_exec2() called at %s:1
        finished sourcing nvim_exec2() called at %s:1
        continuing in %s
        finished sourcing %s
        continuing in nvim_exec2() called at nvim_exec2():1
        finished sourcing nvim_exec2() called at nvim_exec2():1
        continuing in nvim_exec2()
        finished sourcing nvim_exec2()]]):format(
        sourcing_fname,
        sourcing_fname,
        fname,
        fname,
        sourcing_fname,
        sourcing_fname,
        sourcing_fname,
        sourcing_fname
      )
      eq(
        { output = traceback_output },
        api.nvim_exec2(
          'call nvim_exec2("source ' .. sourcing_fname .. '", {"output": v:false})',
          { output = true }
        )
      )
      os.remove(fname)
      os.remove(sourcing_fname)
    end)

    it('returns output', function()
      eq(
        { output = 'this is spinal tap' },
        api.nvim_exec2('lua <<EOF\n\n\nprint("this is spinal tap")\n\n\nEOF', { output = true })
      )
      eq({ output = '' }, api.nvim_exec2('echo', { output = true }))
      eq({ output = 'foo 42' }, api.nvim_exec2('echo "foo" 42', { output = true }))
      -- Returns output in cmdline mode #35321
      feed(':')
      eq({ output = 'foo 42' }, api.nvim_exec2('echo "foo" 42', { output = true }))
    end)

    it('displays messages when opts.output=false', function()
      local screen = Screen.new(40, 8)
      api.nvim_exec2("echo 'hello'", { output = false })
      screen:expect {
        grid = [[
        ^                                        |
        {1:~                                       }|*6
        hello                                   |
      ]],
      }
    end)

    it("doesn't display messages when output=true", function()
      local screen = Screen.new(40, 6)
      api.nvim_exec2("echo 'hello'", { output = true })
      screen:expect {
        grid = [[
        ^                                        |
        {1:~                                       }|*4
                                                |
      ]],
      }
      exec([[
        func Print()
          call nvim_exec2('echo "hello"', { 'output': v:true })
        endfunc
      ]])
      feed([[:echon 1 | call Print() | echon 5<CR>]])
      screen:expect {
        grid = [[
        ^                                        |
        {1:~                                       }|*4
        15                                      |
      ]],
      }
    end)

    it('errors properly when command too recursive', function()
      exec_lua([[
        _G.success = false
        vim.api.nvim_create_user_command('Test', function()
          vim.api.nvim_exec2('Test', {})
          _G.success = true
        end, {})
      ]])
      pcall_err(command, 'Test')
      assert_alive()
      eq(false, exec_lua('return _G.success'))
    end)

    it("msg_show callback doesn't crash on recursive output", function()
      exec_lua([[
        local ns = vim.api.nvim_create_namespace('test_msg_handler')
        vim.ui_attach(ns, { ext_messages = true }, function(event)
          if event == 'msg_show' then
            -- an ex-command that outputs a non-"lua_print" kind
            -- (i.e. differing to the print() below)
            vim.cmd('silent highlight Normal')
          end
        end)
      ]])

      -- this must emit an empty string
      exec_lua([[
        print("")
      ]])

      assert_alive()
    end)

    it('redir_write() message column is reset with ext_messages', function()
      exec_lua('vim.ui_attach(1, { ext_messages = true }, function() end)')
      api.nvim_exec2('hi VisualNC', { output = true })
      eq('VisualNC       xxx cleared', api.nvim_exec2('hi VisualNC', { output = true }).output)
      api.nvim_exec2('echon 1234567', { output = true })
      eq('VisualNC       xxx cleared', api.nvim_exec2('hi VisualNC', { output = true }).output)
    end)

    it('captures multi-chunk err nvim_echo() #36883', function()
      eq(
        'nvim_exec2(), line 1: Vim(call):abc',
        pcall_err(request, 'nvim_exec2', 'call nvim_echo([["a"],["b"],["c"] ], 0, #{err:1})', {})
      )
    end)
  end)

  describe('nvim_command', function()
    it('works', function()
      local fname = tmpname()
      command('new')
      command('edit ' .. fname)
      command('normal itesting\napi')
      command('w')
      local f = assert(io.open(fname))
      if is_os('win') then
        eq('testing\r\napi\r\n', f:read('*a'))
      else
        eq('testing\napi\n', f:read('*a'))
      end
      f:close()
      os.remove(fname)
    end)

    it('Vimscript validation error: fails with specific error', function()
      local status, rv = pcall(command, 'bogus_command')
      eq(false, status) -- nvim_command() failed.
      eq('E492:', string.match(rv, 'E%d*:')) -- Vimscript error was returned.
      eq('', api.nvim_eval('v:errmsg')) -- v:errmsg was not updated.
      eq('', eval('v:exception'))
    end)

    it('Vimscript execution error: fails with specific error', function()
      local status, rv = pcall(command, 'buffer 23487')
      eq(false, status) -- nvim_command() failed.
      eq('E86: Buffer 23487 does not exist', string.match(rv, 'E%d*:.*'))
      eq('', eval('v:errmsg')) -- v:errmsg was not updated.
      eq('', eval('v:exception'))
    end)

    it('gives E493 instead of prompting on backwards range', function()
      command('split')
      eq(
        'Vim(windo):E493: Backwards range given: 2,1windo echo',
        pcall_err(command, '2,1windo echo')
      )
    end)
  end)

  describe('nvim_command_output', function()
    it('does not induce hit-enter prompt', function()
      api.nvim_ui_attach(80, 20, {})
      -- Induce a hit-enter prompt use nvim_input (non-blocking).
      command('set cmdheight=1')
      api.nvim_input([[:echo "hi\nhi2"<CR>]])

      -- Verify hit-enter prompt.
      eq({ mode = 'r', blocking = false }, api.nvim_get_mode())
      api.nvim_input([[<C-c>]])

      -- Verify NO hit-enter prompt.
      command_output([[echo "hi\nhi2"]])
      eq({ mode = 'n', blocking = false }, api.nvim_get_mode())
    end)

    it('captures command output', function()
      eq('this is\nspinal tap', command_output([[echo "this is\nspinal tap"]]))
      eq('no line ending!', command_output([[echon "no line ending!"]]))
    end)

    it('captures empty command output', function()
      eq('', command_output('echo'))
    end)

    it('captures single-char command output', function()
      eq('x', command_output('echo "x"'))
    end)

    it('captures multiple commands', function()
      eq('foo\n  1 %a   "[No Name]"                    line 1', command_output('echo "foo" | ls'))
    end)

    it('captures nested execute()', function()
      eq(
        '\nnested1\nnested2\n  1 %a   "[No Name]"                    line 1',
        command_output([[echo execute('echo "nested1\nnested2"') | ls]])
      )
    end)

    it('captures nested nvim_command_output()', function()
      eq(
        'nested1\nnested2\n  1 %a   "[No Name]"                    line 1',
        command_output([[echo nvim_command_output('echo "nested1\nnested2"') | ls]])
      )
    end)

    it('returns shell |:!| output', function()
      local win_lf = is_os('win') and '\r' or ''
      eq(':!echo foo\r\n\nfoo' .. win_lf .. '\n', command_output([[!echo foo]]))
    end)

    it('Vimscript validation error: fails with specific error', function()
      local status, rv = pcall(command_output, 'bogus commannnd')
      eq(false, status) -- nvim_command_output() failed.
      eq('E492: Not an editor command: bogus commannnd', string.match(rv, 'E%d*:.*'))
      eq('', eval('v:errmsg')) -- v:errmsg was not updated.
      -- Verify NO hit-enter prompt.
      eq({ mode = 'n', blocking = false }, api.nvim_get_mode())
    end)

    it('Vimscript execution error: fails with specific error', function()
      local status, rv = pcall(command_output, 'buffer 42')
      eq(false, status) -- nvim_command_output() failed.
      eq('E86: Buffer 42 does not exist', string.match(rv, 'E%d*:.*'))
      eq('', eval('v:errmsg')) -- v:errmsg was not updated.
      -- Verify NO hit-enter prompt.
      eq({ mode = 'n', blocking = false }, api.nvim_get_mode())
    end)

    it('does not cause heap buffer overflow with large output', function()
      eq(eval('string(range(1000000))'), command_output('echo range(1000000)'))
    end)
  end)

  describe('nvim_eval', function()
    it('works', function()
      command('let g:v1 = "a"')
      command('let g:v2 = [1, 2, {"v3": 3}]')
      eq({ v1 = 'a', v2 = { 1, 2, { v3 = 3 } } }, api.nvim_eval('g:'))
    end)

    it('handles NULL-initialized strings correctly', function()
      eq(1, api.nvim_eval("matcharg(1) == ['', '']"))
      eq({ '', '' }, api.nvim_eval('matcharg(1)'))
    end)

    it('works under deprecated name', function()
      eq(2, request('vim_eval', '1+1'))
    end)

    it('Vimscript error: returns error details, does NOT update v:errmsg', function()
      eq('Vim:E121: Undefined variable: bogus', pcall_err(request, 'nvim_eval', 'bogus expression'))
      eq('', eval('v:errmsg')) -- v:errmsg was not updated.
    end)

    it('can return Lua function to Lua code', function()
      eq(
        [["a string with \"double quotes\" and 'single quotes'"]],
        exec_lua([=[
          local fun = vim.api.nvim_eval([[luaeval('string.format')]])
          return fun('%q', [[a string with "double quotes" and 'single quotes']])
        ]=])
      )
    end)
  end)

  describe('nvim_call_function', function()
    it('works', function()
      api.nvim_call_function('setqflist', { { { filename = 'something', lnum = 17 } }, 'r' })
      eq(17, api.nvim_call_function('getqflist', {})[1].lnum)
      eq(17, api.nvim_call_function('eval', { 17 }))
      eq('foo', api.nvim_call_function('simplify', { 'this/./is//redundant/../../../foo' }))
    end)

    it('Vimscript validation error: returns specific error, does NOT update v:errmsg', function()
      eq(
        'Vim:E117: Unknown function: bogus function',
        pcall_err(request, 'nvim_call_function', 'bogus function', { 'arg1' })
      )
      eq(
        'Vim:E119: Not enough arguments for function: atan',
        pcall_err(request, 'nvim_call_function', 'atan', {})
      )
      eq('', eval('v:exception'))
      eq('', eval('v:errmsg')) -- v:errmsg was not updated.
    end)

    it('Vimscript error: returns error details, does NOT update v:errmsg', function()
      eq(
        'Vim:E808: Number or Float required',
        pcall_err(request, 'nvim_call_function', 'atan', { 'foo' })
      )
      eq(
        'Vim:Invalid channel stream "xxx"',
        pcall_err(request, 'nvim_call_function', 'chanclose', { 999, 'xxx' })
      )
      eq(
        'Vim:E900: Invalid channel id',
        pcall_err(request, 'nvim_call_function', 'chansend', { 999, 'foo' })
      )
      eq('', eval('v:exception'))
      eq('', eval('v:errmsg')) -- v:errmsg was not updated.
    end)

    it('Vimscript exception: returns exception details, does NOT update v:errmsg', function()
      source([[
        function! Foo() abort
          throw 'wtf'
        endfunction
      ]])
      eq('function Foo, line 1: wtf', pcall_err(request, 'nvim_call_function', 'Foo', {}))
      eq('', eval('v:exception'))
      eq('', eval('v:errmsg')) -- v:errmsg was not updated.
    end)

    it('validation', function()
      -- stylua: ignore
      local too_many_args = { 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x' }
      source([[
        function! Foo(...) abort
          echo a:000
        endfunction
      ]])
      -- E740
      eq(
        'Function called with too many arguments',
        pcall_err(request, 'nvim_call_function', 'Foo', too_many_args)
      )
    end)

    it('can return Lua function to Lua code', function()
      eq(
        [["a string with \"double quotes\" and 'single quotes'"]],
        exec_lua([=[
          local fun = vim.api.nvim_call_function('luaeval', { 'string.format' })
          return fun('%q', [[a string with "double quotes" and 'single quotes']])
        ]=])
      )
    end)
  end)

  describe('nvim_call_dict_function', function()
    it('invokes Vimscript dict function', function()
      source([[
        function! F(name) dict
          return self.greeting.', '.a:name.'!'
        endfunction
        let g:test_dict_fn = { 'greeting':'Hello', 'F':function('F') }

        let g:test_dict_fn2 = { 'greeting':'Hi' }
        function g:test_dict_fn2.F2(name)
          return self.greeting.', '.a:name.' ...'
        endfunction
      ]])

      -- :help Dictionary-function
      eq('Hello, World!', api.nvim_call_dict_function('g:test_dict_fn', 'F', { 'World' }))
      -- Funcref is sent as NIL over RPC.
      eq({ greeting = 'Hello', F = NIL }, api.nvim_get_var('test_dict_fn'))

      -- :help numbered-function
      eq('Hi, Moon ...', api.nvim_call_dict_function('g:test_dict_fn2', 'F2', { 'Moon' }))
      -- Funcref is sent as NIL over RPC.
      eq({ greeting = 'Hi', F2 = NIL }, api.nvim_get_var('test_dict_fn2'))

      -- Function specified via RPC dict.
      source('function! G() dict\n  return "@".(self.result)."@"\nendfunction')
      eq('@it works@', api.nvim_call_dict_function({ result = 'it works', G = 'G' }, 'G', {}))
    end)

    it('validation', function()
      command('let g:d={"baz":"zub","meep":[]}')
      eq(
        'Not found: bogus',
        pcall_err(request, 'nvim_call_dict_function', 'g:d', 'bogus', { 1, 2 })
      )
      eq(
        'Not a function: baz',
        pcall_err(request, 'nvim_call_dict_function', 'g:d', 'baz', { 1, 2 })
      )
      eq(
        'Not a function: meep',
        pcall_err(request, 'nvim_call_dict_function', 'g:d', 'meep', { 1, 2 })
      )
      eq(
        'Vim:E117: Unknown function: f',
        pcall_err(request, 'nvim_call_dict_function', { f = '' }, 'f', { 1, 2 })
      )
      eq(
        'Not a function: f',
        pcall_err(request, 'nvim_call_dict_function', "{ 'f': '' }", 'f', { 1, 2 })
      )
      eq(
        'Invalid dict argument: expected String or Dict',
        pcall_err(request, 'nvim_call_dict_function', 42, 'f', { 1, 2 })
      )
      eq(
        'Vim:E121: Undefined variable: foo',
        pcall_err(request, 'nvim_call_dict_function', 'foo', 'f', { 1, 2 })
      )
      eq('dict not found', pcall_err(request, 'nvim_call_dict_function', '42', 'f', { 1, 2 }))
      eq(
        'Invalid function name: (empty)',
        pcall_err(request, 'nvim_call_dict_function', "{ 'f': '' }", '', { 1, 2 })
      )
    end)
  end)

  describe('nvim_set_current_dir', function()
    local start_dir
    local test_dir = 'Xtest_set_current_dir'

    before_each(function()
      fn.mkdir(test_dir)
      start_dir = fn.getcwd()
    end)

    after_each(function()
      n.rmdir(test_dir)
    end)

    it('works', function()
      api.nvim_set_current_dir(test_dir)
      eq(start_dir .. n.get_pathsep() .. test_dir, fn.getcwd())
    end)

    it('sets previous directory', function()
      api.nvim_set_current_dir(test_dir)
      command('cd -')
      eq(start_dir, fn.getcwd())
    end)
  end)

  describe('nvim_exec_lua', function()
    it('works', function()
      api.nvim_exec_lua('vim.api.nvim_set_var("test", 3)', {})
      eq(3, api.nvim_get_var('test'))

      eq(17, api.nvim_exec_lua('a, b = ...\nreturn a + b', { 10, 7 }))

      eq(NIL, api.nvim_exec_lua('function xx(a,b)\nreturn a..b\nend', {}))
      eq('xy', api.nvim_exec_lua('return xx(...)', { 'x', 'y' }))

      -- Deprecated name: nvim_execute_lua.
      eq('xy', api.nvim_execute_lua('return xx(...)', { 'x', 'y' }))
    end)

    it('reports errors', function()
      eq([['=' expected near '+']], pcall_err(api.nvim_exec_lua, 'a+*b', {}))
      eq([[unexpected symbol near '1']], pcall_err(api.nvim_exec_lua, '1+2', {}))
      eq([[unexpected symbol]], pcall_err(api.nvim_exec_lua, 'aa=bb\0', {}))
      eq(
        [[attempt to call global 'bork' (a nil value)]],
        pcall_err(api.nvim_exec_lua, 'bork()', {})
      )
      eq('did\nthe\nfail', pcall_err(api.nvim_exec_lua, 'error("did\\nthe\\nfail")', {}))
    end)

    it('uses native float values', function()
      eq(2.5, api.nvim_exec_lua('return select(1, ...)', { 2.5 }))
      eq('2.5', api.nvim_exec_lua('return vim.inspect(...)', { 2.5 }))

      -- "special" float values are still accepted as return values.
      eq(2.5, api.nvim_exec_lua("return vim.api.nvim_eval('2.5')", {}))
      eq(
        '{\n  [false] = 2.5,\n  [true] = 3\n}',
        api.nvim_exec_lua("return vim.inspect(vim.api.nvim_eval('2.5'))", {})
      )
    end)
  end)

  describe('nvim_input', function()
    it('Vimscript error: does NOT fail, updates v:errmsg', function()
      local status, _ = pcall(api.nvim_input, ':call bogus_fn()<CR>')
      local v_errnum = string.match(api.nvim_eval('v:errmsg'), 'E%d*:')
      eq(true, status) -- nvim_input() did not fail.
      eq('E117:', v_errnum) -- v:errmsg was updated.
    end)

    it('does not crash even if trans_special result is largest #11788, #12287', function()
      command("call nvim_input('<M-'.nr2char(0x40000000).'>')")
      eq(1, eval('1'))
    end)

    it('keeps accepting input after the input buffer fills and drains', function()
      -- Regression test: the fixed input buffer (INPUT_BUFFER_SIZE == 16386) is
      -- compacted left, not a ring. Filling it to within <19 bytes of the top
      -- and then draining it used to leave the read/write cursors pinned, so
      -- input_enqueue() could never reclaim space and silently dropped all
      -- further input, freezing the editor. One oversized burst of a Normal-mode
      -- no-op (CTRL-L) saturates the buffer in a single nvim_input() call; once it
      -- has drained, input must still register. poke_eventloop() waits for the
      -- burst to be fully consumed before the probe: the fix only reclaims space
      -- once the buffer is empty, so the probe must arrive after the drain.
      api.nvim_input(('\12'):rep(20000))
      n.poke_eventloop()
      api.nvim_input('ix<Esc>')
      n.poke_eventloop()
      eq('x', api.nvim_get_current_line())
    end)
  end)

  describe('nvim_paste', function()
    it('validation', function()
      eq("Invalid 'phase': -2", pcall_err(request, 'nvim_paste', 'foo', true, -2))
      eq("Invalid 'phase': 4", pcall_err(request, 'nvim_paste', 'foo', true, 4))
    end)
    local function run_streamed_paste_tests()
      it('stream: multiple chunks form one undo-block', function()
        api.nvim_paste('1/chunk 1 (start)\n', true, 1)
        api.nvim_paste('1/chunk 2 (end)\n', true, 3)
        local expected1 = [[
          1/chunk 1 (start)
          1/chunk 2 (end)
          ]]
        expect(expected1)
        api.nvim_paste('2/chunk 1 (start)\n', true, 1)
        api.nvim_paste('2/chunk 2\n', true, 2)
        expect([[
          1/chunk 1 (start)
          1/chunk 2 (end)
          2/chunk 1 (start)
          2/chunk 2
          ]])
        api.nvim_paste('2/chunk 3\n', true, 2)
        api.nvim_paste('2/chunk 4 (end)\n', true, 3)
        expect([[
          1/chunk 1 (start)
          1/chunk 2 (end)
          2/chunk 1 (start)
          2/chunk 2
          2/chunk 3
          2/chunk 4 (end)
          ]])
        feed('u') -- Undo.
        expect(expected1)
      end)
      it("stream: multiple chunks sets correct '[ mark", function()
        -- Pastes single chunk
        api.nvim_paste('aaaaaa\n', true, -1)
        eq({ 0, 1, 1, 0 }, fn.getpos("'["))
        -- Pastes an empty chunk
        api.nvim_paste('', true, -1)
        eq({ 0, 2, 1, 0 }, fn.getpos("'["))
        -- Pastes some chunks on empty line
        api.nvim_paste('1/chunk 1 (start)\n', true, 1)
        eq({ 0, 2, 1, 0 }, fn.getpos("'["))
        api.nvim_paste('1/chunk 2\n', true, 2)
        eq({ 0, 2, 1, 0 }, fn.getpos("'["))
        api.nvim_paste('1/chunk 3 (end)\n', true, 3)
        eq({ 0, 2, 1, 0 }, fn.getpos("'["))
        -- Pastes some chunks on non-empty line
        api.nvim_paste('aaaaaa', true, -1)
        eq({ 0, 5, 1, 0 }, fn.getpos("'["))
        api.nvim_paste('bbbbbb', true, 1)
        eq({ 0, 5, 7, 0 }, fn.getpos("'["))
        api.nvim_paste('cccccc', true, 2)
        eq({ 0, 5, 7, 0 }, fn.getpos("'["))
        api.nvim_paste('dddddd\n', true, 3)
        eq({ 0, 5, 7, 0 }, fn.getpos("'["))
        -- Pastes some empty chunks between non-empty chunks
        api.nvim_paste('', true, 1)
        eq({ 0, 5, 7, 0 }, fn.getpos("'["))
        api.nvim_paste('a', true, 2)
        eq({ 0, 6, 1, 0 }, fn.getpos("'["))
        api.nvim_paste('', true, 2)
        eq({ 0, 6, 1, 0 }, fn.getpos("'["))
        api.nvim_paste('a', true, 3)
        eq({ 0, 6, 1, 0 }, fn.getpos("'["))
      end)
      it('stream: Insert mode', function()
        -- If nvim_paste() calls :undojoin without making any changes, this makes it an error.
        feed('afoo<Esc>u')
        feed('i')
        api.nvim_paste('aaaaaa', false, 1)
        api.nvim_paste('bbbbbb', false, 2)
        api.nvim_paste('cccccc', false, 2)
        api.nvim_paste('dddddd', false, 3)
        expect('aaaaaabbbbbbccccccdddddd')
        feed('<Esc>u')
        expect('')
      end)
      describe('stream: Normal mode', function()
        describe('on empty line', function()
          before_each(function()
            -- If nvim_paste() calls :undojoin without making any changes, this makes it an error.
            feed('afoo<Esc>u')
          end)
          after_each(function()
            feed('u')
            expect('')
          end)
          it('pasting one line', function()
            api.nvim_paste('aaaaaa', false, 1)
            api.nvim_paste('bbbbbb', false, 2)
            api.nvim_paste('cccccc', false, 2)
            api.nvim_paste('dddddd', false, 3)
            expect('aaaaaabbbbbbccccccdddddd')
          end)
          it('pasting multiple lines', function()
            api.nvim_paste('aaaaaa\n', false, 1)
            api.nvim_paste('bbbbbb\n', false, 2)
            api.nvim_paste('cccccc\n', false, 2)
            api.nvim_paste('dddddd', false, 3)
            expect([[
            aaaaaa
            bbbbbb
            cccccc
            dddddd]])
          end)
        end)
        describe('not at the end of a line', function()
          before_each(function()
            feed('i||<Esc>')
            -- If nvim_paste() calls :undojoin without making any changes, this makes it an error.
            feed('afoo<Esc>u')
            feed('0')
          end)
          after_each(function()
            feed('u')
            expect('||')
          end)
          it('pasting one line', function()
            api.nvim_paste('aaaaaa', false, 1)
            api.nvim_paste('bbbbbb', false, 2)
            api.nvim_paste('cccccc', false, 2)
            api.nvim_paste('dddddd', false, 3)
            expect('|aaaaaabbbbbbccccccdddddd|')
          end)
          it('pasting multiple lines', function()
            api.nvim_paste('aaaaaa\n', false, 1)
            api.nvim_paste('bbbbbb\n', false, 2)
            api.nvim_paste('cccccc\n', false, 2)
            api.nvim_paste('dddddd', false, 3)
            expect([[
            |aaaaaa
            bbbbbb
            cccccc
            dddddd|]])
          end)
        end)
        describe('at the end of a line', function()
          before_each(function()
            feed('i||<Esc>')
            -- If nvim_paste() calls :undojoin without making any changes, this makes it an error.
            feed('afoo<Esc>u')
            feed('2|')
          end)
          after_each(function()
            feed('u')
            expect('||')
          end)
          it('pasting one line', function()
            api.nvim_paste('aaaaaa', false, 1)
            api.nvim_paste('bbbbbb', false, 2)
            api.nvim_paste('cccccc', false, 2)
            api.nvim_paste('dddddd', false, 3)
            expect('||aaaaaabbbbbbccccccdddddd')
          end)
          it('pasting multiple lines', function()
            api.nvim_paste('aaaaaa\n', false, 1)
            api.nvim_paste('bbbbbb\n', false, 2)
            api.nvim_paste('cccccc\n', false, 2)
            api.nvim_paste('dddddd', false, 3)
            expect([[
              ||aaaaaa
              bbbbbb
              cccccc
              dddddd]])
          end)
        end)
      end)
      describe('stream: Visual mode', function()
        describe('neither end at the end of a line', function()
          before_each(function()
            feed('i|xxx<CR>xxx|<Esc>')
            -- If nvim_paste() calls :undojoin without making any changes, this makes it an error.
            feed('afoo<Esc>u')
            feed('3|vhk')
          end)
          after_each(function()
            feed('u')
            expect([[
            |xxx
            xxx|]])
          end)
          it('with non-empty chunks', function()
            api.nvim_paste('aaaaaa', false, 1)
            api.nvim_paste('bbbbbb', false, 2)
            api.nvim_paste('cccccc', false, 2)
            api.nvim_paste('dddddd', false, 3)
            expect('|aaaaaabbbbbbccccccdddddd|')
          end)
          it('with empty first chunk', function()
            api.nvim_paste('', false, 1)
            api.nvim_paste('bbbbbb', false, 2)
            api.nvim_paste('cccccc', false, 2)
            api.nvim_paste('dddddd', false, 3)
            expect('|bbbbbbccccccdddddd|')
          end)
          it('with all chunks empty', function()
            api.nvim_paste('', false, 1)
            api.nvim_paste('', false, 2)
            api.nvim_paste('', false, 2)
            api.nvim_paste('', false, 3)
            expect('||')
          end)
        end)
        describe('cursor at the end of a line', function()
          before_each(function()
            feed('i||xxx<CR>xxx<Esc>')
            -- If nvim_paste() calls :undojoin without making any changes, this makes it an error.
            feed('afoo<Esc>u')
            feed('3|vko')
          end)
          after_each(function()
            feed('u')
            expect([[
              ||xxx
              xxx]])
          end)
          it('with non-empty chunks', function()
            api.nvim_paste('aaaaaa', false, 1)
            api.nvim_paste('bbbbbb', false, 2)
            api.nvim_paste('cccccc', false, 2)
            api.nvim_paste('dddddd', false, 3)
            expect('||aaaaaabbbbbbccccccdddddd')
          end)
          it('with empty first chunk', function()
            api.nvim_paste('', false, 1)
            api.nvim_paste('bbbbbb', false, 2)
            api.nvim_paste('cccccc', false, 2)
            api.nvim_paste('dddddd', false, 3)
            expect('||bbbbbbccccccdddddd')
          end)
        end)
        describe('other end at the end of a line', function()
          before_each(function()
            feed('i||xxx<CR>xxx<Esc>')
            -- If nvim_paste() calls :undojoin without making any changes, this makes it an error.
            feed('afoo<Esc>u')
            feed('3|vk')
          end)
          after_each(function()
            feed('u')
            expect([[
              ||xxx
              xxx]])
          end)
          it('with non-empty chunks', function()
            api.nvim_paste('aaaaaa', false, 1)
            api.nvim_paste('bbbbbb', false, 2)
            api.nvim_paste('cccccc', false, 2)
            api.nvim_paste('dddddd', false, 3)
            expect('||aaaaaabbbbbbccccccdddddd')
          end)
          it('with empty first chunk', function()
            api.nvim_paste('', false, 1)
            api.nvim_paste('bbbbbb', false, 2)
            api.nvim_paste('cccccc', false, 2)
            api.nvim_paste('dddddd', false, 3)
            expect('||bbbbbbccccccdddddd')
          end)
        end)
      end)
      describe('stream: linewise Visual mode', function()
        before_each(function()
          feed('i123456789<CR>987654321<CR>123456789<Esc>')
          -- If nvim_paste() calls :undojoin without making any changes, this makes it an error.
          feed('afoo<Esc>u')
        end)
        after_each(function()
          feed('u')
          expect([[
            123456789
            987654321
            123456789]])
        end)
        describe('selecting the start of a file', function()
          before_each(function()
            feed('ggV')
          end)
          it('pasting text without final new line', function()
            api.nvim_paste('aaaaaa\n', false, 1)
            api.nvim_paste('bbbbbb\n', false, 2)
            api.nvim_paste('cccccc\n', false, 2)
            api.nvim_paste('dddddd', false, 3)
            expect([[
              aaaaaa
              bbbbbb
              cccccc
              dddddd987654321
              123456789]])
          end)
          it('pasting text with final new line', function()
            api.nvim_paste('aaaaaa\n', false, 1)
            api.nvim_paste('bbbbbb\n', false, 2)
            api.nvim_paste('cccccc\n', false, 2)
            api.nvim_paste('dddddd\n', false, 3)
            expect([[
              aaaaaa
              bbbbbb
              cccccc
              dddddd
              987654321
              123456789]])
          end)
        end)
        describe('selecting the middle of a file', function()
          before_each(function()
            feed('2ggV')
          end)
          it('pasting text without final new line', function()
            api.nvim_paste('aaaaaa\n', false, 1)
            api.nvim_paste('bbbbbb\n', false, 2)
            api.nvim_paste('cccccc\n', false, 2)
            api.nvim_paste('dddddd', false, 3)
            expect([[
              123456789
              aaaaaa
              bbbbbb
              cccccc
              dddddd123456789]])
          end)
          it('pasting text with final new line', function()
            api.nvim_paste('aaaaaa\n', false, 1)
            api.nvim_paste('bbbbbb\n', false, 2)
            api.nvim_paste('cccccc\n', false, 2)
            api.nvim_paste('dddddd\n', false, 3)
            expect([[
              123456789
              aaaaaa
              bbbbbb
              cccccc
              dddddd
              123456789]])
          end)
        end)
        describe('selecting the end of a file', function()
          before_each(function()
            feed('3ggV')
          end)
          it('pasting text without final new line', function()
            api.nvim_paste('aaaaaa\n', false, 1)
            api.nvim_paste('bbbbbb\n', false, 2)
            api.nvim_paste('cccccc\n', false, 2)
            api.nvim_paste('dddddd', false, 3)
            expect([[
              123456789
              987654321
              aaaaaa
              bbbbbb
              cccccc
              dddddd]])
          end)
          it('pasting text with final new line', function()
            api.nvim_paste('aaaaaa\n', false, 1)
            api.nvim_paste('bbbbbb\n', false, 2)
            api.nvim_paste('cccccc\n', false, 2)
            api.nvim_paste('dddddd\n', false, 3)
            expect([[
              123456789
              987654321
              aaaaaa
              bbbbbb
              cccccc
              dddddd
              ]])
          end)
        end)
        describe('selecting the whole file', function()
          before_each(function()
            feed('ggVG')
          end)
          it('pasting text without final new line', function()
            api.nvim_paste('aaaaaa\n', false, 1)
            api.nvim_paste('bbbbbb\n', false, 2)
            api.nvim_paste('cccccc\n', false, 2)
            api.nvim_paste('dddddd', false, 3)
            expect([[
              aaaaaa
              bbbbbb
              cccccc
              dddddd]])
          end)
          it('pasting text with final new line', function()
            api.nvim_paste('aaaaaa\n', false, 1)
            api.nvim_paste('bbbbbb\n', false, 2)
            api.nvim_paste('cccccc\n', false, 2)
            api.nvim_paste('dddddd\n', false, 3)
            expect([[
              aaaaaa
              bbbbbb
              cccccc
              dddddd
              ]])
          end)
        end)
      end)
    end
    describe('without virtualedit,', function()
      run_streamed_paste_tests()
    end)
    describe('with virtualedit=onemore,', function()
      before_each(function()
        command('set virtualedit=onemore')
      end)
      run_streamed_paste_tests()
    end)
    describe('stream: terminal buffer', function()
      local eol = is_os('win') and '\r\n' or '\n'
      before_each(function()
        exec_lua(function()
          _G.input = {}
          _G.chan = vim.api.nvim_open_term(0, {
            on_input = function(_, _, _, data)
              if #data > 0 then
                table.insert(_G.input, data)
              end
            end,
            force_crlf = false,
          })
        end)
      end)
      local function run_terminal_streamed_paste_tests(check_dot_repeat)
        it('without bracketed paste mode in terminal', function()
          api.nvim_paste('AA\nBB\n', false, 1)
          eq({ 'AA', eol, 'BB', eol }, exec_lua('return _G.input'))
          api.nvim_paste('CC', false, 2)
          eq({ 'AA', eol, 'BB', eol, 'CC' }, exec_lua('return _G.input'))
          api.nvim_paste('\nDD', false, 3)
          eq({ 'AA', eol, 'BB', eol, 'CC', eol, 'DD' }, exec_lua('return _G.input'))
          if check_dot_repeat then
            exec_lua('_G.input = {}')
            feed('.')
            eq({ 'AA', eol, 'BB', eol, 'CC', eol, 'DD' }, exec_lua('return _G.input'))
          end
        end)
        it('with bracketed paste mode in terminal', function()
          exec_lua([[vim.api.nvim_chan_send(_G.chan, '\027[?2004h')]])
          api.nvim_paste('AA\nBB\n', false, 1)
          eq({ '\027[200~', 'AA', eol, 'BB', eol }, exec_lua('return _G.input'))
          api.nvim_paste('CC', false, 2)
          eq({ '\027[200~', 'AA', eol, 'BB', eol, 'CC' }, exec_lua('return _G.input'))
          api.nvim_paste('\nDD', false, 3)
          eq(
            { '\027[200~', 'AA', eol, 'BB', eol, 'CC', eol, 'DD', '\027[201~' },
            exec_lua('return _G.input')
          )
          if check_dot_repeat then
            exec_lua('_G.input = {}')
            feed('.')
            eq(
              { '\027[200~', 'AA', eol, 'BB', eol, 'CC', eol, 'DD', '\027[201~' },
              exec_lua('return _G.input')
            )
          end
        end)
      end
      describe('in Normal mode', function()
        run_terminal_streamed_paste_tests(true)
      end)
      describe('in Terminal mode', function()
        before_each(function()
          feed('i')
          eq({ mode = 't', blocking = false }, api.nvim_get_mode())
        end)
        run_terminal_streamed_paste_tests(false)
      end)
    end)
    it('non-streaming', function()
      -- With final "\n".
      api.nvim_paste('line 1\nline 2\nline 3\n', true, -1)
      expect([[
        line 1
        line 2
        line 3
        ]])
      eq({ 0, 4, 1, 0 }, fn.getpos('.')) -- Cursor follows the paste.
      eq(false, api.nvim_get_option_value('paste', {}))
      command('%delete _')
      -- Without final "\n".
      api.nvim_paste('line 1\nline 2\nline 3', true, -1)
      expect([[
        line 1
        line 2
        line 3]])
      eq({ 0, 3, 6, 0 }, fn.getpos('.'))
      command('%delete _')
      -- CRLF #10872
      api.nvim_paste('line 1\r\nline 2\r\nline 3\r\n', true, -1)
      expect([[
        line 1
        line 2
        line 3
        ]])
      eq({ 0, 4, 1, 0 }, fn.getpos('.'))
      command('%delete _')
      -- CRLF without final "\n".
      api.nvim_paste('line 1\r\nline 2\r\nline 3\r', true, -1)
      expect([[
        line 1
        line 2
        line 3
        ]])
      eq({ 0, 4, 1, 0 }, fn.getpos('.'))
      command('%delete _')
      -- CRLF without final "\r\n".
      api.nvim_paste('line 1\r\nline 2\r\nline 3', true, -1)
      expect([[
        line 1
        line 2
        line 3]])
      eq({ 0, 3, 6, 0 }, fn.getpos('.'))
      command('%delete _')
      -- Various other junk.
      api.nvim_paste('line 1\r\n\r\rline 2\nline 3\rline 4\r', true, -1)
      expect('line 1\n\n\nline 2\nline 3\nline 4\n')
      eq({ 0, 7, 1, 0 }, fn.getpos('.'))
      eq(false, api.nvim_get_option_value('paste', {}))
    end)
    it('Replace-mode', function()
      -- Within single line
      api.nvim_put({ 'aabbccdd', 'eeffgghh', 'iijjkkll' }, 'c', true, false)
      command('normal l')
      command('startreplace')
      api.nvim_paste('123456', true, -1)
      expect([[
      a123456d
      eeffgghh
      iijjkkll]])
      command('%delete _')
      -- Across lines
      api.nvim_put({ 'aabbccdd', 'eeffgghh', 'iijjkkll' }, 'c', true, false)
      command('normal l')
      command('startreplace')
      api.nvim_paste('123\n456', true, -1)
      expect([[
      a123
      456d
      eeffgghh
      iijjkkll]])
    end)
    it('when searching in Visual mode', function()
      feed('v/')
      api.nvim_paste('aabbccdd', true, -1)
      eq('aabbccdd', fn.getcmdline())
      expect('')
    end)
    it('mappings are disabled in Cmdline mode', function()
      command('cnoremap a b')
      feed(':')
      api.nvim_paste('a', true, -1)
      eq('a', fn.getcmdline())
    end)
    it('pasted text is saved in cmdline history when <CR> comes from mapping #20957', function()
      command('cnoremap <CR> <CR>')
      feed(':')
      api.nvim_paste('echo', true, -1)
      eq('', fn.histget(':'))
      feed('<CR>')
      eq('echo', fn.histget(':'))
    end)
    it('pasting with empty last chunk in Cmdline mode', function()
      local screen = Screen.new(20, 4)
      feed(':')
      api.nvim_paste('Foo', true, 1)
      api.nvim_paste('', true, 3)
      screen:expect([[
                            |
        {1:~                   }|*2
        :Foo^                |
      ]])
    end)
    it('pasting text with control characters in Cmdline mode', function()
      local screen = Screen.new(20, 4)
      feed(':')
      api.nvim_paste('normal! \023\022\006\027', true, -1)
      screen:expect([[
                            |
        {1:~                   }|*2
        :normal! {18:^W^V^F^[}^   |
      ]])
    end)
    it('crlf=false does not break lines at CR, CRLF', function()
      api.nvim_paste('line 1\r\n\r\rline 2\nline 3\rline 4\r', false, -1)
      local expected = 'line 1\r\n\r\rline 2\nline 3\rline 4\r'
      expect(expected)
      eq({ 0, 3, 14, 0 }, fn.getpos('.'))
      feed('u') -- Undo.
      expect('')
      feed('.') -- Dot-repeat.
      expect(expected)
    end)
    describe('repeating a paste via redo/recording', function()
      -- Test with indent and control chars and multibyte chars containing 0x80 bytes
      local text = dedent(([[
      foo
        bar
          baz
      !!!%s!!!%s!!!%s!!!
      最…倒…倀…
      ]]):format('\0', '\2\3\6\21\22\23\24\27', '\127'))
      before_each(function()
        api.nvim_set_option_value('autoindent', true, {})
      end)
      local function test_paste_repeat_normal_insert(is_insert)
        feed('qr' .. (is_insert and 'i' or ''))
        eq('r', fn.reg_recording())
        api.nvim_paste(text, true, -1)
        feed(is_insert and '<Esc>' or '')
        expect(text)
        feed('.')
        expect(text:rep(2))
        feed('q')
        eq('', fn.reg_recording())
        feed('3.')
        expect(text:rep(5))
        feed('2@r')
        expect(text:rep(9))
      end
      it('works in Normal mode', function()
        test_paste_repeat_normal_insert(false)
      end)
      it('works in Insert mode', function()
        test_paste_repeat_normal_insert(true)
      end)
      local function test_paste_repeat_visual_select(is_select)
        insert(('xxx\n'):rep(5))
        feed('ggqr' .. (is_select and 'gH' or 'V'))
        api.nvim_paste(text, true, -1)
        feed('q')
        expect(text .. ('xxx\n'):rep(4))
        feed('2@r')
        expect(text:rep(3) .. ('xxx\n'):rep(2))
      end
      it('works in Visual mode (recording only)', function()
        test_paste_repeat_visual_select(false)
      end)
      it('works in Select mode (recording only)', function()
        test_paste_repeat_visual_select(true)
      end)
    end)
    it('in a mapping recorded in a macro', function()
      command([[nnoremap <F2> <Cmd>call nvim_paste('foo', v:false, -1)<CR>]])
      feed('qr<F2>$q')
      expect('foo')
      feed('@r') -- repeating a macro containing the mapping should only paste once
      expect('foofoo')
    end)
    local function test_paste_cancel_error(is_error)
      before_each(function()
        exec_lua(([[
          vim.paste = (function(overridden)
            return function(lines, phase)
              for i, line in ipairs(lines) do
                if line == 'CANCEL' then
                  %s
                end
              end
              return overridden(lines, phase)
            end
          end)(vim.paste)
        ]]):format(is_error and 'error("fake fail")' or 'return false'))
      end)
      local function check_paste_cancel_error(data, crlf, phase)
        if is_error then
          eq('fake fail', pcall_err(api.nvim_paste, data, crlf, phase))
        else
          eq(false, api.nvim_paste(data, crlf, phase))
        end
      end
      it('in phase -1', function()
        feed('A')
        check_paste_cancel_error('CANCEL', true, -1)
        feed('<Esc>')
        expect('')
        feed('.')
        expect('')
      end)
      it('in phase 1', function()
        feed('A')
        check_paste_cancel_error('CANCEL', true, 1)
        feed('<Esc>')
        expect('')
        feed('.')
        expect('')
      end)
      it('in phase 2', function()
        feed('A')
        eq(true, api.nvim_paste('aaa', true, 1))
        expect('aaa')
        check_paste_cancel_error('CANCEL', true, 2)
        feed('<Esc>')
        expect('aaa')
        feed('.')
        expect('aaaaaa')
      end)
      it('in phase 3', function()
        feed('A')
        eq(true, api.nvim_paste('aaa', true, 1))
        expect('aaa')
        eq(true, api.nvim_paste('bbb', true, 2))
        expect('aaabbb')
        check_paste_cancel_error('CANCEL', true, 3)
        feed('<Esc>')
        expect('aaabbb')
        feed('.')
        expect('aaabbbaaabbb')
      end)
    end
    describe('vim.paste() cancel', function()
      test_paste_cancel_error(false)
    end)
    describe('vim.paste() error', function()
      test_paste_cancel_error(true)
    end)
  end)

  describe('nvim_put', function()
    it('validation', function()
      eq(
        "Invalid 'lines' item: expected String, got Integer",
        pcall_err(request, 'nvim_put', { 42 }, 'l', false, false)
      )
      eq(
        "Invalid 'lines': expected String or Array, got Integer",
        pcall_err(request, 'nvim_put', 42, 'l', false, false)
      )
      eq("Invalid 'type': 'x'", pcall_err(request, 'nvim_put', { 'foo' }, 'x', false, false))
      -- BACKCOMPAT: NL in an item is not rejected, it becomes NUL. |NL-used-for-Nul|
      request('nvim_put', { 'a\nb' }, 'c', false, false)
      eq({ 'a\0b' }, api.nvim_buf_get_lines(0, 0, -1, true))
    end)
    it("fails if 'nomodifiable'", function()
      command('set nomodifiable')
      eq(
        [[Vim:E21: Cannot make changes, 'modifiable' is off]],
        pcall_err(request, 'nvim_put', { 'a', 'b' }, 'l', true, true)
      )
    end)
    it('inserts text', function()
      exec([[
        let g:pre_event = []
        let g:post_event = []
        au TextPutPre * let g:pre_event = copy(v:event)
        au TextPutPost * let g:post_event = copy(v:event)
      ]])
      -- linewise
      local lines = { 'line 1', 'line 2', 'line 3' }
      local expected_event = {
        regcontents = lines,
        regname = '_',
        operator = 'p',
        regtype = 'V',
        visual = false,
      }
      api.nvim_put(lines, 'l', true, true)
      expect([[

        line 1
        line 2
        line 3]])
      eq({ 0, 4, 1, 0 }, fn.getpos('.'))
      eq(expected_event, api.nvim_get_var('pre_event'))
      eq(expected_event, api.nvim_get_var('post_event'))
      command('%delete _')
      -- charwise
      expected_event.regtype = 'v'
      api.nvim_put({ 'line 1', 'line 2', 'line 3' }, 'c', true, false)
      expect([[
        line 1
        line 2
        line 3]])
      eq({ 0, 1, 1, 0 }, fn.getpos('.')) -- follow=false
      eq(expected_event, api.nvim_get_var('pre_event'))
      eq(expected_event, api.nvim_get_var('post_event'))
      -- blockwise
      lines = { 'AA', 'BB' }
      expected_event.regcontents = lines
      expected_event.regtype = '\0222'
      api.nvim_put(lines, 'b', true, true)
      expect([[
        lAAine 1
        lBBine 2
        line 3]])
      eq({ 0, 2, 4, 0 }, fn.getpos('.'))
      eq(expected_event, api.nvim_get_var('pre_event'))
      eq(expected_event, api.nvim_get_var('post_event'))
      command('%delete _')
      -- Empty lines list.
      api.nvim_put({}, 'c', true, true)
      eq({ 0, 1, 1, 0 }, fn.getpos('.'))
      expect([[]])
      -- Single empty line.
      api.nvim_put({ '' }, 'c', true, true)
      eq({ 0, 1, 1, 0 }, fn.getpos('.'))
      expect([[
      ]])
      api.nvim_put({ 'AB' }, 'c', true, true)
      -- after=false, follow=true
      lines = { 'line 1', 'line 2' }
      expected_event.regcontents = lines
      expected_event.regtype = 'v'
      expected_event.operator = 'P'
      api.nvim_put(lines, 'c', false, true)
      expect([[
        Aline 1
        line 2B]])
      eq({ 0, 2, 7, 0 }, fn.getpos('.'))
      eq(expected_event, api.nvim_get_var('pre_event'))
      eq(expected_event, api.nvim_get_var('post_event'))
      command('%delete _')
      api.nvim_put({ 'AB' }, 'c', true, true)
      -- after=false, follow=false
      api.nvim_put(lines, 'c', false, false)
      expect([[
        Aline 1
        line 2B]])
      eq({ 0, 1, 2, 0 }, fn.getpos('.'))
      eq(expected_event, api.nvim_get_var('pre_event'))
      eq(expected_event, api.nvim_get_var('post_event'))
      eq('', api.nvim_eval('v:errmsg'))
    end)

    it('detects charwise/linewise text (empty {type})', function()
      -- linewise (final item is empty string)
      api.nvim_put({ 'line 1', 'line 2', 'line 3', '' }, '', true, true)
      expect([[

        line 1
        line 2
        line 3]])
      eq({ 0, 4, 1, 0 }, fn.getpos('.'))
      command('%delete _')
      -- charwise (final item is non-empty)
      api.nvim_put({ 'line 1', 'line 2', 'line 3' }, '', true, true)
      expect([[
        line 1
        line 2
        line 3]])
      eq({ 0, 3, 6, 0 }, fn.getpos('.'))
      command('%delete _')
      -- String: linewise (final NL)
      api.nvim_put('line 1\nline 2\n', '', true, true)
      expect([[

        line 1
        line 2]])
      eq({ 0, 3, 1, 0 }, fn.getpos('.'))
      command('%delete _')
      -- String: charwise (no final NL), may contain NUL
      api.nvim_put('line\0 1\nline 2', '', true, true)
      eq({ 'line\0 1', 'line 2' }, api.nvim_buf_get_lines(0, 0, -1, true))
      eq({ 0, 2, 6, 0 }, fn.getpos('.'))
      api.nvim_put('', '', true, true) -- No-op.
      eq({ 'line\0 1', 'line 2' }, api.nvim_buf_get_lines(0, 0, -1, true))
      command('%delete _')
      -- String, linewise/blockwise: a final NL ends the last line, like setreg().
      api.nvim_put('a\nb\n', 'l', true, false)
      eq({ '', 'a', 'b' }, api.nvim_buf_get_lines(0, 0, -1, true))
      api.nvim_win_set_cursor(0, { 2, 0 })
      api.nvim_put('x\ny\n', 'b', false, false)
      eq({ '', 'xa', 'yb' }, api.nvim_buf_get_lines(0, 0, -1, true))
    end)

    it('allows block width', function()
      -- behave consistently with setreg(); support "\022{NUM}" return by getregtype()
      api.nvim_put({ 'line 1', 'line 2', 'line 3' }, 'l', false, false)
      expect([[
        line 1
        line 2
        line 3
        ]])

      -- larger width create spaces
      api.nvim_put({ 'a', 'bc' }, 'b3', false, false)
      expect([[
        a  line 1
        bc line 2
        line 3
        ]])
      -- smaller width is ignored
      api.nvim_put({ 'xxx', 'yyy' }, '\0221', false, true)
      expect([[
        xxxa  line 1
        yyybc line 2
        line 3
        ]])
      eq("Invalid 'type': 'bx'", pcall_err(api.nvim_put, { 'xxx', 'yyy' }, 'bx', false, true))
      eq("Invalid 'type': 'b3x'", pcall_err(api.nvim_put, { 'xxx', 'yyy' }, 'b3x', false, true))
    end)

    it('computes block width correctly when not specified #35034', function()
      api.nvim_put({ 'line 1', 'line 2', 'line 3' }, 'l', false, false)
      -- block width should be 4
      api.nvim_put({ 'あい', 'xxx', 'xx' }, 'b', false, false)
      expect([[
        あいline 1
        xxx line 2
        xx  line 3
        ]])
    end)
  end)

  describe('nvim_strwidth', function()
    it('works', function()
      eq(3, api.nvim_strwidth('abc'))
      -- 6 + (neovim)
      -- 19 * 2 (each japanese character occupies two cells)
      eq(44, api.nvim_strwidth('neovimのデザインかなりまともなのになってる。'))
    end)

    it('cannot handle NULs', function()
      eq(0, api.nvim_strwidth('\0abc'))
    end)

    it('handles unprintable ASCII chars', function()
      eq(2, api.nvim_strwidth('\1'))
      eq(2, api.nvim_strwidth('\t'))
      eq(2, api.nvim_strwidth('\n')) -- escaped, not causing a reset
      eq(2, api.nvim_strwidth('\r'))
      eq(2, api.nvim_strwidth('\127'))
    end)

    it('handles invalid bytes', function()
      eq(4, api.nvim_strwidth('\255'))
      eq(4, api.nvim_strwidth('\194'))
      eq(4, api.nvim_strwidth('\128'))
    end)

    it('can handle emoji with variant selectors and ZWJ', function()
      local selector = '❤️'
      eq(2, fn.strchars(selector))
      eq(1, fn.strcharlen(selector))
      eq(2, api.nvim_strwidth(selector))

      local no_selector = '❤'
      eq(1, fn.strchars(no_selector))
      eq(1, fn.strcharlen(no_selector))
      eq(1, api.nvim_strwidth(no_selector))

      local selector_zwj_selector = '🏳️‍⚧️'
      eq(5, fn.strchars(selector_zwj_selector))
      eq(1, fn.strcharlen(selector_zwj_selector))
      eq(2, api.nvim_strwidth(selector_zwj_selector))

      local emoji_zwj_emoji = '🧑‍🌾'
      eq(3, fn.strchars(emoji_zwj_emoji))
      eq(1, fn.strcharlen(emoji_zwj_emoji))
      eq(2, api.nvim_strwidth(emoji_zwj_emoji))
    end)
  end)

  describe('nvim_get_current_line, nvim_set_current_line', function()
    it('works', function()
      eq('', api.nvim_get_current_line())
      api.nvim_set_current_line('abc')
      eq('abc', api.nvim_get_current_line())
    end)
  end)

  describe('set/get/del variables', function()
    it('validation', function()
      eq('Key not found: bogus', pcall_err(api.nvim_get_var, 'bogus'))
      eq('Key not found: bogus', pcall_err(api.nvim_del_var, 'bogus'))
    end)

    it('nvim_get_var, nvim_set_var, nvim_del_var', function()
      api.nvim_set_var('lua', { 1, 2, { ['3'] = 1 } })
      eq({ 1, 2, { ['3'] = 1 } }, api.nvim_get_var('lua'))
      eq({ 1, 2, { ['3'] = 1 } }, api.nvim_eval('g:lua'))
      eq(1, fn.exists('g:lua'))
      api.nvim_del_var('lua')
      eq(0, fn.exists('g:lua'))
      eq('Key not found: lua', pcall_err(api.nvim_del_var, 'lua'))
      api.nvim_set_var('lua', 1)

      -- Empty keys are allowed in Vim dicts (and msgpack).
      api.nvim_set_var('dict_empty_key', { [''] = 'empty key' })
      eq({ [''] = 'empty key' }, api.nvim_get_var('dict_empty_key'))

      -- Set locked g: var.
      command('lockvar lua')
      eq('Key is locked: lua', pcall_err(api.nvim_del_var, 'lua'))
      eq('Key is locked: lua', pcall_err(api.nvim_set_var, 'lua', 1))

      exec([[
        function Test()
        endfunction
        function s:Test()
        endfunction
        let g:Unknown_func = function('Test')
        let g:Unknown_script_func = function('s:Test')
      ]])
      eq(NIL, api.nvim_get_var('Unknown_func'))
      eq(NIL, api.nvim_get_var('Unknown_script_func'))

      -- Check if autoload works properly
      local xhome = 'Xhome_api'
      local xconfig = ('%s/Xconfig'):format(xhome)
      local xdata = ('%s/Xdata'):format(xhome)
      local autoload_folder = ('%s/nvim/autoload'):format(xconfig)
      local autoload_file = ('%s/testload.vim'):format(autoload_folder)
      mkdir_p(autoload_folder)
      write_file(autoload_file, [[let testload#value = 2]])

      clear { args_rm = { '-u' }, env = { XDG_CONFIG_HOME = xconfig, XDG_DATA_HOME = xdata } }
      eq(2, api.nvim_get_var('testload#value'))
      rmdir(xhome)
    end)

    it('nvim_get_vvar, nvim_set_vvar', function()
      eq('Key is read-only: count', pcall_err(request, 'nvim_set_vvar', 'count', 42))
      eq('Dict is locked', pcall_err(request, 'nvim_set_vvar', 'nosuchvar', 42))
      api.nvim_set_vvar('errmsg', 'set by API')
      eq('set by API', api.nvim_get_vvar('errmsg'))
      api.nvim_set_vvar('completed_item', { word = 'a', user_data = vim.empty_dict() })
      eq({}, api.nvim_get_vvar('completed_item')['user_data'])
      api.nvim_set_vvar('errmsg', 42)
      eq('42', eval('v:errmsg'))
      api.nvim_set_vvar('oldfiles', { 'one', 'two' })
      eq({ 'one', 'two' }, eval('v:oldfiles'))
      api.nvim_set_vvar('oldfiles', {})
      eq({}, eval('v:oldfiles'))
      eq(
        'Setting v:oldfiles to value with wrong type',
        pcall_err(api.nvim_set_vvar, 'oldfiles', 'a')
      )
      eq({}, eval('v:oldfiles'))

      feed('i foo foo foo<Esc>0/foo<CR>')
      eq({ 1, 1 }, api.nvim_win_get_cursor(0))
      eq(1, eval('v:searchforward'))
      feed('n')
      eq({ 1, 5 }, api.nvim_win_get_cursor(0))
      api.nvim_set_vvar('searchforward', 0)
      eq(0, eval('v:searchforward'))
      feed('n')
      eq({ 1, 1 }, api.nvim_win_get_cursor(0))
      api.nvim_set_vvar('searchforward', 1)
      eq(1, eval('v:searchforward'))
      feed('n')
      eq({ 1, 5 }, api.nvim_win_get_cursor(0))

      local screen = Screen.new(60, 3)
      eq(1, eval('v:hlsearch'))
      screen:expect {
        grid = [[
         {10:foo} {10:^foo} {10:foo}                                                |
        {1:~                                                           }|
                                                                    |
      ]],
      }
      api.nvim_set_vvar('hlsearch', 0)
      eq(0, eval('v:hlsearch'))
      screen:expect {
        grid = [[
         foo ^foo foo                                                |
        {1:~                                                           }|
                                                                    |
      ]],
      }
      api.nvim_set_vvar('hlsearch', 1)
      eq(1, eval('v:hlsearch'))
      screen:expect {
        grid = [[
         {10:foo} {10:^foo} {10:foo}                                                |
        {1:~                                                           }|
                                                                    |
      ]],
      }
    end)

    it('vim_set_var returns the old value', function()
      local val1 = { 1, 2, { ['3'] = 1 } }
      local val2 = { 4, 7 }
      eq(NIL, request('vim_set_var', 'lua', val1))
      eq(val1, request('vim_set_var', 'lua', val2))
    end)

    it('vim_del_var returns the old value', function()
      local val1 = { 1, 2, { ['3'] = 1 } }
      local val2 = { 4, 7 }
      eq(NIL, request('vim_set_var', 'lua', val1))
      eq(val1, request('vim_set_var', 'lua', val2))
      eq(val2, request('vim_del_var', 'lua'))
    end)

    it('preserves values with NULs in them', function()
      api.nvim_set_var('xxx', 'ab\0cd')
      eq('ab\000cd', api.nvim_get_var('xxx'))
    end)
  end)

  describe('nvim_get_option_value, nvim_set_option_value', function()
    it('works', function()
      ok(api.nvim_get_option_value('equalalways', {}))
      api.nvim_set_option_value('equalalways', false, {})
      ok(not api.nvim_get_option_value('equalalways', {}))
    end)

    it('Lua funcref RPC value is a `:map`-style "<Lua …>" string', function()
      exec_lua('vim.o.operatorfunc = function() end')
      matches('^<Lua %d+.*>$', api.nvim_get_option_value('operatorfunc', {}))
    end)

    it('works to get global value of local options', function()
      eq(false, api.nvim_get_option_value('lisp', {}))
      eq(8, api.nvim_get_option_value('shiftwidth', {}))
    end)

    it('works to set global value of local options', function()
      api.nvim_set_option_value('lisp', true, { scope = 'global' })
      eq(true, api.nvim_get_option_value('lisp', { scope = 'global' }))
      eq(false, api.nvim_get_option_value('lisp', {}))
      eq(nil, command_output('setglobal lisp?'):match('nolisp'))
      eq('nolisp', command_output('setlocal lisp?'):match('nolisp'))
      api.nvim_set_option_value('shiftwidth', 20, { scope = 'global' })
      eq('20', command_output('setglobal shiftwidth?'):match('%d+'))
      eq('8', command_output('setlocal shiftwidth?'):match('%d+'))
    end)

    it('updates where the option was last set from', function()
      api.nvim_set_option_value('equalalways', false, {})
      local status, rv = pcall(command_output, 'verbose set equalalways?')
      eq(true, status)
      matches('noequalalways\n' .. '\tLast set from API client %(channel id %d+%)', rv)

      api.nvim_exec_lua('vim.api.nvim_set_option_value("equalalways", true, {})', {})
      status, rv = pcall(command_output, 'verbose set equalalways?')
      eq(true, status)
      eq('  equalalways\n\tLast set from Lua (run Nvim with -V1 for more details)', rv)
    end)

    it('updates whether the option has ever been set #25025', function()
      eq(false, api.nvim_get_option_info2('autochdir', {}).was_set)
      api.nvim_set_option_value('autochdir', true, {})
      eq(true, api.nvim_get_option_info2('autochdir', {}).was_set)

      eq(false, api.nvim_get_option_info2('cmdwinheight', {}).was_set)
      api.nvim_set_option_value('cmdwinheight', 10, {})
      eq(true, api.nvim_get_option_info2('cmdwinheight', {}).was_set)

      eq(false, api.nvim_get_option_info2('debug', {}).was_set)
      api.nvim_set_option_value('debug', 'beep', {})
      eq(true, api.nvim_get_option_info2('debug', {}).was_set)
    end)

    it('validation', function()
      eq("Unknown option 'foobar'", pcall_err(api.nvim_set_option_value, 'foobar', 'baz', {}))
      eq(
        "Unknown option 'foobar'",
        pcall_err(api.nvim_set_option_value, 'foobar', 'baz', { win = api.nvim_get_current_win() })
      )
      eq(
        "Invalid 'scope': expected 'local' or 'global'",
        pcall_err(api.nvim_get_option_value, 'scrolloff', { scope = 'bogus' })
      )
      eq(
        "Invalid 'scope': expected 'local' or 'global'",
        pcall_err(api.nvim_set_option_value, 'scrolloff', 1, { scope = 'bogus' })
      )
      eq(
        "Invalid 'scope': expected String, got Integer",
        pcall_err(api.nvim_get_option_value, 'scrolloff', { scope = 42 })
      )
      matches(
        "Invalid 'scrolloff': expected a valid type, got Array",
        pcall_err(api.nvim_set_option_value, 'scrolloff', {}, {})
      )
      matches(
        "Invalid 'scrolloff': expected a valid type, got Boolean",
        pcall_err(api.nvim_set_option_value, 'scrolloff', true, {})
      )
      matches(
        "Invalid 'scrolloff': expected a valid type, got String",
        pcall_err(api.nvim_set_option_value, 'scrolloff', 'wrong', {})
      )
      eq(
        "Conflict: 'buf' not allowed with 'win'",
        pcall_err(api.nvim_set_option_value, 'scrolloff', 1, { buf = 0, win = 0 })
      )
      local tab1 = api.nvim_get_current_tabpage()
      eq(
        "Conflict: 'tab' not allowed with 'win', 'buf', 'filetype' or 'scope'",
        pcall_err(
          api.nvim_get_option_value,
          'cmdheight',
          { tab = tab1, win = api.nvim_get_current_win() }
        )
      )
      eq(
        "Conflict: 'tab' not allowed with 'win', 'buf', 'filetype' or 'scope'",
        pcall_err(api.nvim_get_option_value, 'cmdheight', {
          tab = tab1,
          scope = 'local',
        })
      )
      eq(
        "Conflict: 'tab' not allowed with 'shiftwidth'",
        pcall_err(api.nvim_get_option_value, 'shiftwidth', { tab = tab1 })
      )
      eq(
        "Conflict: 'tab' not allowed with 'shiftwidth'",
        pcall_err(api.nvim_set_option_value, 'shiftwidth', 2, { tab = tab1 })
      )
      eq(
        "Conflict: 'tab' not allowed with this function",
        pcall_err(api.nvim_get_option_info2, 'cmdheight', { tab = tab1 })
      )
      eq(
        "Conflict: 'filetype' not allowed with 'scope', 'buf', 'win' or 'tab'",
        pcall_err(api.nvim_get_option_value, 'cmdheight', { filetype = 'c', tab = 0 })
      )
      eq(
        "Invalid 'operation': expected 'set', 'append', 'prepend', or 'remove'",
        pcall_err(api.nvim_set_option_value, 'wildignore', { 'x' }, { operation = 'bogus' })
      )
      eq(
        "Conflict: 'append' not allowed with boolean options",
        pcall_err(api.nvim_set_option_value, 'number', true, { operation = 'append' })
      )
    end)

    it("tabpage-local option ('cmdheight') #31140", function()
      api.nvim_set_option_value('cmdheight', 1, {})
      local tab1 = api.nvim_get_current_tabpage()
      eq(1, api.nvim_get_option_value('cmdheight', { tab = 0 }))
      eq(1, api.nvim_get_option_value('cmdheight', { tab = tab1 }))
      eq(1, api.nvim_get_option_value('cmdheight', {}))
      command('tabnew')
      local tab2 = api.nvim_get_current_tabpage()
      api.nvim_set_option_value('cmdheight', 4, {})
      eq(4, api.nvim_get_option_value('cmdheight', { tab = tab2 }))
      eq(1, api.nvim_get_option_value('cmdheight', { tab = tab1 }))
      eq(4, api.nvim_get_option_value('cmdheight', {}))

      -- Set non-current tab option.
      api.nvim_set_option_value('cmdheight', 3, { tab = tab1 })
      eq(3, api.nvim_get_option_value('cmdheight', { tab = tab1 }))
      eq(4, api.nvim_get_option_value('cmdheight', { tab = tab2 }))
      eq(4, api.nvim_get_option_value('cmdheight', {}))
      command('tabnext')
      eq(3, api.nvim_get_option_value('cmdheight', {}))
    end)

    it('can get local values when global value is set', function()
      eq(0, api.nvim_get_option_value('scrolloff', {}))
      eq(-1, api.nvim_get_option_value('scrolloff', { scope = 'local' }))
    end)

    it('can set global and local values', function()
      api.nvim_set_option_value('makeprg', 'hello', {})
      eq('hello', api.nvim_get_option_value('makeprg', {}))
      eq('', api.nvim_get_option_value('makeprg', { scope = 'local' }))
      api.nvim_set_option_value('makeprg', 'world', { scope = 'local' })
      eq('world', api.nvim_get_option_value('makeprg', { scope = 'local' }))
      api.nvim_set_option_value('makeprg', 'goodbye', { scope = 'global' })
      eq('goodbye', api.nvim_get_option_value('makeprg', { scope = 'global' }))
      api.nvim_set_option_value('makeprg', 'hello', {})
      eq('hello', api.nvim_get_option_value('makeprg', { scope = 'global' }))
      eq('hello', api.nvim_get_option_value('makeprg', {}))
      eq('', api.nvim_get_option_value('makeprg', { scope = 'local' }))
    end)

    it('clears the local value of an option with nil', function()
      -- Set global value
      api.nvim_set_option_value('shiftwidth', 42, {})
      eq(42, api.nvim_get_option_value('shiftwidth', {}))

      -- Set local value
      api.nvim_set_option_value('shiftwidth', 8, { scope = 'local' })
      eq(8, api.nvim_get_option_value('shiftwidth', {}))
      eq(8, api.nvim_get_option_value('shiftwidth', { scope = 'local' }))
      eq(42, api.nvim_get_option_value('shiftwidth', { scope = 'global' }))

      -- Clear value without scope
      api.nvim_set_option_value('shiftwidth', NIL, {})
      eq(42, api.nvim_get_option_value('shiftwidth', {}))
      eq(42, api.nvim_get_option_value('shiftwidth', { scope = 'local' }))

      -- Clear value with explicit scope
      api.nvim_set_option_value('shiftwidth', 8, { scope = 'local' })
      api.nvim_set_option_value('shiftwidth', NIL, { scope = 'local' })
      eq(42, api.nvim_get_option_value('shiftwidth', {}))
      eq(42, api.nvim_get_option_value('shiftwidth', { scope = 'local' }))

      -- Now try with options with a special "local is unset" value (e.g. 'undolevels')
      api.nvim_set_option_value('undolevels', 1000, {})
      api.nvim_set_option_value('undolevels', 1200, { scope = 'local' })
      eq(1200, api.nvim_get_option_value('undolevels', { scope = 'local' }))
      api.nvim_set_option_value('undolevels', NIL, { scope = 'local' })
      eq(-123456, api.nvim_get_option_value('undolevels', { scope = 'local' }))
      eq(1000, api.nvim_get_option_value('undolevels', {}))

      api.nvim_set_option_value('autoread', true, {})
      api.nvim_set_option_value('autoread', false, { scope = 'local' })
      eq(false, api.nvim_get_option_value('autoread', { scope = 'local' }))
      api.nvim_set_option_value('autoread', NIL, { scope = 'local' })
      eq(NIL, api.nvim_get_option_value('autoread', { scope = 'local' }))
      eq(true, api.nvim_get_option_value('autoread', {}))
    end)

    it('set window options', function()
      api.nvim_set_option_value('colorcolumn', '4,3', {})
      eq('4,3', api.nvim_get_option_value('colorcolumn', { scope = 'local' }))
      command('set modified hidden')
      command('enew') -- edit new buffer, window option is preserved
      eq('4,3', api.nvim_get_option_value('colorcolumn', { scope = 'local' }))
    end)

    it('set local window options', function()
      api.nvim_set_option_value('colorcolumn', '4,3', { win = 0, scope = 'local' })
      eq('4,3', api.nvim_get_option_value('colorcolumn', { win = 0, scope = 'local' }))
      command('set modified hidden')
      command('enew') -- edit new buffer, window option is reset
      eq('', api.nvim_get_option_value('colorcolumn', { win = 0, scope = 'local' }))
    end)

    it('get buffer or window-local options', function()
      command('new')
      local buf = api.nvim_get_current_buf()
      api.nvim_set_option_value('tagfunc', 'foobar', { buf = buf })
      eq('foobar', api.nvim_get_option_value('tagfunc', { buf = buf }))

      local win = api.nvim_get_current_win()
      api.nvim_set_option_value('number', true, { win = win })
      eq(true, api.nvim_get_option_value('number', { win = win }))
    end)

    it('getting current buffer option does not adjust cursor #19381', function()
      command('new')
      local buf = api.nvim_get_current_buf()
      local win = api.nvim_get_current_win()
      insert('some text')
      feed('0v$')
      eq({ 1, 9 }, api.nvim_win_get_cursor(win))
      api.nvim_get_option_value('filetype', { buf = buf })
      eq({ 1, 9 }, api.nvim_win_get_cursor(win))
    end)

    it('can get default option values for filetypes', function()
      command('filetype plugin on')
      for ft, opts in pairs {
        lua = { commentstring = '-- %s' },
        vim = { commentstring = '"%s' },
        man = { tagfunc = "v:lua.require'man'.goto_tag" },
        xml = { formatexpr = 'xmlformat#Format()' },
      } do
        for option, value in pairs(opts) do
          eq(value, api.nvim_get_option_value(option, { filetype = ft }))
        end
      end

      command 'au FileType lua ++once setlocal commentstring=NEW\\ %s'
      eq('NEW %s', api.nvim_get_option_value('commentstring', { filetype = 'lua' }))

      -- Works from within a FileType autocommand fired from setting the &filetype.
      exec [[
        au FileType * ++once let g:value = nvim_get_option_value('commentstring', #{filetype: 'vim'})
        set commentstring= ft=lua
      ]]
      eq('"%s', eval('g:value'))
      -- Check it didn't somehow mess up the &commentstring from setting the &filetype.
      eq('-- %s', eval('&commentstring'))

      -- Not possible to recurse endlessly, of course.
      exec [[
        au FileType foobar call nvim_get_option_value('commentstring', #{filetype: 'foobar'})
      ]]
      matches( -- Watch out - this error is large!
        [[E5555: API call: Vim:E218: Autocommand nesting too deep$]],
        pcall_err(command, 'set ft=foobar')
      )
      command('au! FileType foobar')

      eq(
        [[Vim(call):E5555: API call: Could not execute FileType autocommands]],
        pcall_err(command, "noautocmd call nvim_get_option_value('tagfunc', #{filetype: 'man'})")
      )

      -- No error if executed with no FileType autocommands defined.
      -- Returning the copied global value will continue to suffice, I guess.
      command([[filetype plugin off | setglobal commentstring=<><\ %s\ ><>]])
      eq({}, api.nvim_get_autocmds { event = 'FileType' })
      eq('<>< %s ><>', api.nvim_get_option_value('commentstring', { filetype = 'lua' }))
    end)

    it('errors for bad FileType autocmds', function()
      command 'au FileType lua setlocal commentstring=BAD'
      eq(
        [[FileType Autocommands for "lua": Vim(setlocal):E537: 'commentstring' must be empty or contain %s: commentstring=BAD]],
        pcall_err(api.nvim_get_option_value, 'commentstring', { filetype = 'lua' })
      )
    end)

    it("value of 'modified' is always false for scratch buffers", function()
      api.nvim_set_current_buf(api.nvim_create_buf(true, true))
      insert([[
        foo
        bar
        baz
      ]])
      eq(false, api.nvim_get_option_value('modified', {}))
    end)

    it('errors if autocmds wipe the dummy buffer', function()
      -- Wipe the dummy buffer. This will throw E813, but the buffer will still be wiped; check that
      -- such errors from setting the filetype have priority.
      command 'autocmd FileType * ++once bwipeout!'
      eq(
        'FileType Autocommands for "*": Vim(bwipeout):E813: Cannot close autocmd window',
        pcall_err(api.nvim_get_option_value, 'formatexpr', { filetype = 'lua' })
      )

      -- Silence E813 to check that the error for wiping the dummy buffer is set.
      command 'autocmd FileType * ++once silent! bwipeout!'
      eq(
        'Internal buffer was deleted',
        pcall_err(api.nvim_get_option_value, 'formatexpr', { filetype = 'lua' })
      )
    end)

    it('does not crash if autocmds open dummy buffer in other windows', function()
      exec [[
        autocmd FileType * ++once let g:dummy_buf = bufnr() | split

        " Autocommands should be blocked while Nvim attempts to wipe the buffer.
        let g:wipe_events = []
        autocmd WinClosed * if winbufnr(expand('<amatch>')) == g:dummy_buf
                         \| let g:wipe_events += ['WinClosed']
                         \| endif
        autocmd BufWipeout * if expand('<abuf>') == g:dummy_buf
                         \| let g:wipe_events += ['BufWipeout']
                         \| endif
      ]]
      api.nvim_get_option_value('formatexpr', { filetype = 'lua' })
      eq(0, eval('bufexists(g:dummy_buf)'))
      eq({}, eval('win_findbuf(g:dummy_buf)'))
      eq({}, eval('g:wipe_events'))

      -- Be an ABSOLUTE nuisance and make it the only window to prevent it from wiping.
      -- Do it this way to avoid E813 from :only trying to close the autocmd window.
      command('autocmd FileType * ++once let g:dummy_buf = bufnr() | split | wincmd w | quit')
      api.nvim_get_option_value('formatexpr', { filetype = 'lua' })
      eq(1, eval('bufexists(g:dummy_buf)'))

      -- Ensure the buffer does not remain as a dummy by checking that we can switch to it.
      local old_win = api.nvim_get_current_win()
      command('execute g:dummy_buf "sbuffer"')
      eq(eval('g:dummy_buf'), api.nvim_get_current_buf())
      neq(old_win, api.nvim_get_current_win())
      eq({}, eval('g:wipe_events'))
    end)

    it('does not crash if dummy buffer wiped after autocommands', function()
      -- Autocommands are blocked while Nvim attempts to wipe the buffer, but check something like
      -- &bufhidden = "wipe" causing a premature wipe doesn't crash.
      command('autocmd FileType * ++once setlocal bufhidden=wipe | split')
      api.nvim_get_option_value('formatexpr', { filetype = 'lua' })
      assert_alive()
    end)

    it('sets dummy buffer options without side-effects', function()
      exec [[
        let g:events = []
        autocmd OptionSet * let g:events += [expand("<amatch>")]
        autocmd FileType * ++once let g:bufhidden = &l:bufhidden
                               \| let g:buftype = &l:buftype
                               \| let g:swapfile = &l:swapfile
                               \| let g:modeline = &l:modeline
                               \| let g:bufloaded = bufloaded(bufnr())
      ]]
      api.nvim_get_option_value('formatexpr', { filetype = 'lua' })
      eq({}, eval('g:events'))
      eq('hide', eval('g:bufhidden'))
      eq('nofile', eval('g:buftype'))
      eq(0, eval('g:swapfile'))
      eq(0, eval('g:modeline'))
      eq(1, eval('g:bufloaded'))
    end)

    it('expands env vars', function()
      -- I don't know why setting vim.env.INCLUDE doesn't work here.
      clear { env = { INCLUDE = '/dev/null' } }
      api.nvim_set_option_value('path', '$INCLUDE', {})
      eq('/dev/null', api.nvim_get_option_value('path', {}))
    end)

    it('expands ~', function()
      clear { env = { HOME = '/dev/null' } }
      api.nvim_set_option_value('rtp', '~', {})
      eq('/dev/null', api.nvim_get_option_value('rtp', {}))
    end)

    it('allows setting, appending, prepending, and removing lists', function()
      api.nvim_set_option_value('wildignore', { '*.o', '*.obj' }, {})
      eq('*.o,*.obj', api.nvim_get_option_value('wildignore', {}))

      api.nvim_set_option_value('wildignore', { '*.a', '*.b', '*.c' }, { operation = 'append' })
      eq('*.o,*.obj,*.a,*.b,*.c', api.nvim_get_option_value('wildignore', {}))

      api.nvim_set_option_value('wildignore', { '1', '2', '3' }, { operation = 'prepend' })
      eq('1,2,3,*.o,*.obj,*.a,*.b,*.c', api.nvim_get_option_value('wildignore', {}))

      -- NOTE: you can't remove something like { '1', '*.obj' } because lists
      -- only support removing items in order. Behavior matches :set-=
      api.nvim_set_option_value('wildignore', { '1', '2', '3' }, { operation = 'remove' })
      eq('*.o,*.obj,*.a,*.b,*.c', api.nvim_get_option_value('wildignore', {}))

      api.nvim_set_option_value('wildignore', {}, {})
      eq('', api.nvim_get_option_value('wildignore', {}))
    end)

    it('preserves :setlocal trust semantics when merging options', function()
      local path = tmpname(false)
      finally(function()
        os.remove(path)
      end)

      local expr = "writefile(['foldexpr'], " .. fn.string(path) .. ')'
      api.nvim_buf_set_lines(0, 0, -1, false, { 'one', 'two' })

      -- Match :setlocal +=, ^=, and -=: retained expression text must stay sandboxed.
      for _, case in ipairs({
        { 'append', '+0' },
        { 'prepend', '0+' },
        { 'remove', '+0' },
      }) do
        local operation, value = unpack(case)

        command('setlocal foldmethod=manual')
        command('sandbox let &l:foldexpr = ' .. fn.string(expr .. '+0'))
        api.nvim_set_option_value('foldexpr', value, { scope = 'local', operation = operation })

        command('setlocal foldmethod=expr')
        command('normal! zx')
        eq(0, fn.filereadable(path))
      end

      -- As with :setlocal =, a full replacement from trusted code must allow the write.
      api.nvim_set_option_value('foldexpr', expr, { scope = 'local' })
      command('normal! zx')
      eq({ 'foldexpr' }, fn.readfile(path))
    end)

    it('allows setting, appending, prepending, removing dicts', function()
      -- NOTE: order is dependent on lua's hash map implementation. I don't
      -- *think* order matters for the map style options
      api.nvim_set_option_value('listchars', { eol = '~', space = '-' }, {})
      eq('eol:~,space:-', api.nvim_get_option_value('listchars', {}))

      api.nvim_set_option_value(
        'listchars',
        { multispace = '---+', tab = '>-' },
        { operation = 'append' }
      )
      eq('eol:~,space:-,multispace:---+,tab:>-', api.nvim_get_option_value('listchars', {}))

      api.nvim_set_option_value('listchars', { lead = '.' }, { operation = 'prepend' })
      eq('lead:.,eol:~,space:-,multispace:---+,tab:>-', api.nvim_get_option_value('listchars', {}))

      api.nvim_set_option_value(
        'listchars',
        { lead = '', multispace = '' },
        { operation = 'remove' }
      )
      eq('eol:~,space:-,tab:>-', api.nvim_get_option_value('listchars', {}))

      -- A bare key (string or 1-item list) removes the matching "key:value" item by key.
      api.nvim_set_option_value('listchars', { 'space' }, { operation = 'remove' })
      eq('eol:~,tab:>-', api.nvim_get_option_value('listchars', {}))

      api.nvim_set_option_value('listchars', vim.empty_dict(), {})
      eq('', api.nvim_get_option_value('listchars', {}))
    end)

    it('returns the new option value', function()
      eq(
        { eol = '~', space = '-' },
        api.nvim_set_option_value('listchars', { eol = '~', space = '-' }, {})
      )
      eq('eol:~,space:-', api.nvim_get_option_value('listchars', {}))
      eq(
        { eol = '~', space = '-', tab = '>-' },
        api.nvim_set_option_value('listchars', { tab = '>-' }, { operation = 'append' })
      )
      eq('eol:~,space:-,tab:>-', api.nvim_get_option_value('listchars', {}))

      -- Scalar option types return their plain value.
      eq(7, api.nvim_set_option_value('scrolloff', 7, {}))
      eq(true, api.nvim_set_option_value('number', true, {}))
      eq(false, api.nvim_set_option_value('number', false, {}))
      eq('foo', api.nvim_set_option_value('makeprg', 'foo', {}))
    end)

    it("dry_run doesn't update option value", function()
      local listchars = api.nvim_get_option_value('listchars', {})
      eq(
        { eol = '~', space = '-' },
        api.nvim_set_option_value('listchars', { eol = '~', space = '-' }, { dry_run = true })
      )
      eq(listchars, api.nvim_get_option_value('listchars', {}))

      -- dry_run also applies to operations: returns the merged result (5 + 10) without setting it.
      api.nvim_set_option_value('scrolloff', 5, {})
      eq(15, api.nvim_set_option_value('scrolloff', 10, { operation = 'append', dry_run = true }))
      eq(5, api.nvim_get_option_value('scrolloff', {}))
    end)

    it('dry runs reject invalid values with the same errors as assignments', function()
      command("messages clear | let v:errmsg = 'unchanged'")
      api.nvim_set_option_value('foldlevel', 2, {})
      api.nvim_set_option_value('backupext', '.bak', {})
      api.nvim_set_option_value('patchmode', '.orig', {})
      for _, case in ipairs({
        { 'foldmethod', 'nonsense', 'E474:' },
        { 'foldcolumn', 'auto:0', 'E474:' },
        { 'foldmarker', 'broken', 'E536:' },
        { 'foldmarker', ',}}}', 'E474:' },
        { 'foldmarker', '{{{,', 'E474:' },
        { 'background', 'nonsense', 'E474:' },
        { 'fileformat', 'nonsense', 'E474:' },
        { 'fileformats', 'unix,nonsense', 'E474:' },
        { 'comments', 'b', 'E524:' },
        { 'comments', 'b:', 'E525:' },
        { 'commentstring', 'hello', 'E537:' },
        { 'eventignore', 'NotAnEvent', 'E474:' },
        { 'eventignorewin', 'NotAnEvent', 'E474:' },
        { 'eventignorewin', 'VimEnter', 'E474:' },
        { 'helplang', 'eng', 'E474:' },
        { 'matchpairs', '(:', 'E474:' },
        { 'shellpipe', '%x', 'E1577:' },
        { 'shellredir', '%s %s', 'E1577:' },
        { 'showbreak', '界', 'E595:' },
        { 'winborder', 'nonsense', 'E474:' },
        { 'pumborder', 'nonsense', 'E474:' },
        -- Leading dots are ignored when comparing backup extensions.
        { 'backupext', 'orig', 'E589:' },
        { 'patchmode', 'bak', 'E589:' },
        { 'highlight', '', 'E519:' },
        { 'filetype', 'bad/name', 'E474:' },
        { 'syntax', 'bad/name', 'E474:' },
        { 'keymap', 'bad/name', 'E474:' },
        { 'isident', '256', 'E474:' },
        { 'iskeyword', '256', 'E474:' },
        { 'iskeyword', '1-100000000000000000000000', 'E474:' },
        { 'iskeyword', '4294967361', 'E474:' },
        { 'isfname', '256', 'E474:' },
        { 'isprint', '256', 'E519:' },
        { 'spelllang', 'en/gb', 'E474:' },
        { 'spellfile', 'words.txt', 'E474:' },
        { 'spellcapcheck', [[\(]], 'E54:' },
        { 'vartabstop', '4,0', 'E487:' },
        { 'varsofttabstop', '4,0', 'E487:' },
        { 'complete', 'x', 'E539:' },
        { 'complete', '.^x', 'E535:' },
        { 'mkspellmem', '1,2,3', 'E474:' },
        { 'spellsuggest', 'best,fast', 'E474:' },
        { 'encoding', 'latin1', 'E519:' },
        { 'fileencoding', 'utf-8,latin1', 'E474:' },
        { 'buftype', 'terminal', 'E474:' },
        { 'cedit', 'x', 'E474:' },
        { 'cursorlineopt', '', 'E474:' },
        { 'cursorlineopt', 'line,screenline', 'E474:' },
        { 'completeitemalign', 'abbr,kind', 'E474:' },
        { 'completeitemalign', 'abbr,abbr,menu', 'E474:' },
        { 'messagesopt', 'history:10', 'E474:' },
        { 'messagesopt', 'wait:10001,history:10', 'E474:' },
        { 'wildmode', 'full,full,full,full,full', 'E474:' },
        { 'shada', ':', 'E526:' },
        { 'shada', ':1', 'E528:' },
        { 'shada', "nfile,'100", 'E528:' }, -- The apostrophe is part of the filename.
        { 'wildchar', 3, 'E474:' }, -- CTRL-C.
        { 'wildcharm', 13, 'E474:' }, -- Enter.
        { 'colorcolumn', 'bad', 'E474:' },
        { 'statusline', '%^', 'E539:' },
        { 'statusline', '%(', 'E542:' },
        { 'statuscolumn', '%(', 'E542:' },
        { 'winbar', '%(', 'E542:' },
        { 'tabline', '%(', 'E542:' },
        { 'rulerformat', '%(', 'E542:' },
        { 'listchars', 'eol:xx', 'E1511:' },
        { 'fillchars', 'fold:xx', 'E1511:' },
        { 'mouse', '?', 'E539:' },
        { 'backupcopy', 'yes,no', 'E474:' },
        { 'sessionoptions', 'curdir,sesdir', 'E474:' },
        { 'compatible', true, 'E519:' },
        { 'foldnestmax', 2147483648, 'E474:' },
        -- Schemas apply to strings and structured input; validate after merging.
        { 'breakindentopt', 'shift:x', "E474: 'shift' requires a number" },
        { 'diffopt', { algorithm = 'bogus' }, "E474: 'algorithm' must be one of:" },
        { 'messagesopt', 'history:x', "E474: 'history' requires a number" },
        { 'mousescroll', '', 'E474:' },
        { 'mousescroll', 'ver:x', "E474: 'ver' requires a number" },
        { 'mousescroll', { bogus = 1 }, "E474: Unknown item 'bogus'", 'append' },
        { 'previewpopup', 'height:0', 'E474:' },
        { 'previewpopup', { width = 0 }, 'E474:' },
        { 'foldopen', 'nonsense', 'E474:', 'append' },
        { 'foldmethod', 'manual', 'E474:', 'remove' },
        { 'foldlevel', 3, 'E487:', 'remove' },
      }) do
        local name, value, error, operation = unpack(case)
        local opts = { operation = operation or 'set', dry_run = true }
        local before = api.nvim_get_option_value(name, {})
        local dry_error = pcall_err(api.nvim_set_option_value, name, value, opts)
        matches(error, dry_error)
        opts.dry_run = false
        eq(dry_error, pcall_err(api.nvim_set_option_value, name, value, opts))
        eq(before, api.nvim_get_option_value(name, {}))
      end
      -- API errors should be returned without also changing the message state.
      eq('unchanged', eval('v:errmsg'))
      eq('', exec_capture('messages'))
    end)

    it('dry runs validate the result of removal, not the removed item', function()
      api.nvim_set_option_value('mousescroll', { hor = 3, ver = 2 }, {})
      eq(
        { hor = '3', ver = '2' },
        api.nvim_set_option_value(
          'mousescroll',
          { bogus = 1 },
          { operation = 'remove', dry_run = true }
        )
      )
    end)

    it('regexp errors leave message state unchanged under silent!', function()
      for _, dry_run in ipairs({ true, false }) do
        for _, assert_nobeep in ipairs({ false, true }) do
          command("messages clear | let v:errmsg = 'unchanged'")
          local cmd = string.format(
            "silent! lua local _, err = pcall(vim.api.nvim_set_option_value, 'spellcapcheck',"
              .. ' [[\\(]], { dry_run = %s }); vim.g.validation_error = err',
            tostring(dry_run)
          )
          if assert_nobeep then
            cmd = 'call assert_nobeep(' .. fn.string(cmd) .. ')'
          end
          command(cmd)
          eq([[E54: Unmatched \(]], eval('g:validation_error'))
          eq('unchanged', eval('v:errmsg'))
          eq('', exec_capture('messages'))
          eq({}, eval('v:errors'))
        end
      end
    end)

    it('dry runs and assignments accept valid edge cases', function()
      for _, case in ipairs({
        { 'backspace', '2' }, -- Legacy numeric spelling.
        { 'eventignore', 'VimEnter' }, -- Allowed globally, but not in eventignorewin.
        { 'iskeyword', '' }, -- An empty character list is allowed.
        { 'winborder', '+,-,+,|,+,-,+,|' }, -- Custom border characters.
        { 'complete', '.^2,w' }, -- A source can have a completion limit.
        { 'mkspellmem', '1000,50,10' }, -- Memory and word-count limits.
        { 'cedit', '' }, -- Disables the command-line window key.
        { 'wildmode', 'longest:full,full' }, -- Modes can be combined within a step.
        { 'shada', "'0" }, -- Zero disables file marks.
        { 'lispoptions', '' }, -- Empty is allowed.
        { 'signcolumn', 'auto:1-3' }, -- Range syntax is allowed.
        { 'mousescroll', 'ver:0' }, -- Zero disables vertical scrolling.
        { 'previewpopup', 'height:1,width:1' }, -- Minimum dimensions.
      }) do
        local name, value = unpack(case)
        local dry_value = api.nvim_set_option_value(name, value, { dry_run = true })
        eq(dry_value, api.nvim_set_option_value(name, value, {}))
      end
    end)

    it('stores canonical encoding names only on assignment', function()
      api.nvim_set_option_value('makeencoding', 'UTF8', { dry_run = true })
      eq('', api.nvim_get_option_value('makeencoding', {}))
      api.nvim_set_option_value('makeencoding', 'UTF8', {})
      eq('utf-8', api.nvim_get_option_value('makeencoding', {}))
    end)

    it('clearing a local encoding restores the global value', function()
      command('setglobal makeencoding=utf-8 | setlocal makeencoding=latin1')
      api.nvim_set_option_value('makeencoding', NIL, { scope = 'local' })
      eq('', api.nvim_get_option_value('makeencoding', { scope = 'local' }))
      eq('utf-8', api.nvim_get_option_value('makeencoding', {}))
    end)

    it('dry runs do not change which characters belong to words', function()
      api.nvim_set_option_value('iskeyword', '@', { buf = 0 })
      eq('one', fn.matchstr('one-two', [[\k\+]]))
      api.nvim_set_option_value('iskeyword', '@,-', { buf = 0, dry_run = true })
      eq('one', fn.matchstr('one-two', [[\k\+]]))
      api.nvim_set_option_value('iskeyword', '@,-', { buf = 0 })
      eq('one-two', fn.matchstr('one-two', [[\k\+]]))
    end)

    it('only successful assignments change the spell suggestion mode and limit', function()
      exec_lua([[
        vim.ui.select = function(items)
          _G.suggestion_count = #items
          _G.has_altscore = items[1].altscore ~= nil
        end
      ]])
      api.nvim_buf_set_lines(0, 0, -1, true, { 'helo' })
      api.nvim_set_option_value('spellsuggest', 'fast,2', {})
      command('normal! z=')
      eq(2, exec_lua('return _G.suggestion_count'))
      eq(false, exec_lua('return _G.has_altscore'))

      api.nvim_set_option_value('spellsuggest', 'best,1', { dry_run = true })
      command('normal! z=')
      eq(2, exec_lua('return _G.suggestion_count'))
      eq(false, exec_lua('return _G.has_altscore'))
      matches('E474:', pcall_err(api.nvim_set_option_value, 'spellsuggest', 'best,fast', {}))
      command('normal! z=')
      eq(2, exec_lua('return _G.suggestion_count'))
      eq(false, exec_lua('return _G.has_altscore'))

      api.nvim_set_option_value('spellsuggest', 'best,1', {})
      command('normal! z=')
      eq(1, exec_lua('return _G.suggestion_count'))
      eq(true, exec_lua('return _G.has_altscore'))
    end)

    it('prepared values only affect local state after valid assignments', function()
      for _, name in ipairs({ 'vartabstop', 'varsofttabstop' }) do
        clear()
        command('setlocal expandtab nosmarttab tabstop=8 softtabstop=0 ' .. name .. '=4')
        api.nvim_set_option_value(name, '2', { buf = 0, dry_run = true })
        feed('i<Tab>x<Esc>')
        eq('    x', api.nvim_get_current_line(), name .. ': dry run')

        matches('E475:', pcall_err(api.nvim_set_option_value, name, '4,10000', { buf = 0 }))
        feed('cc<Tab>x<Esc>')
        eq('    x', api.nvim_get_current_line(), name .. ': invalid assignment')

        api.nvim_set_option_value(name, '2', { scope = 'global' })
        feed('cc<Tab>x<Esc>')
        eq('    x', api.nvim_get_current_line(), name .. ': global assignment')
      end

      clear()
      command('set spell spelllang=en')
      api.nvim_set_option_value('spellcapcheck', '[!] ', { buf = 0, dry_run = true })
      eq({ 'two', 'caps' }, fn.spellbadword('One. two.'))

      matches('E54:', pcall_err(api.nvim_set_option_value, 'spellcapcheck', [[\(]], { buf = 0 }))
      eq({ 'two', 'caps' }, fn.spellbadword('One. two.'))

      api.nvim_set_option_value('spellcapcheck', '', { scope = 'global' })
      eq({ 'two', 'caps' }, fn.spellbadword('One. two.'))

      api.nvim_set_option_value('spellcapcheck', '', { buf = 0 })
      eq({ '', '' }, fn.spellbadword('One. two.'))
    end)

    it('validates spellfile paths with Windows separators', function()
      skip(not is_os('win'))
      -- Backslashes become forward slashes before checking filename characters.
      api.nvim_set_option_value('isfname', '@,/,.', {})
      api.nvim_set_option_value('spellfile', [[dir\words.add]], { dry_run = true })
      api.nvim_set_option_value('spellfile', [[dir\words.add]], {})
      eq('dir/words.add', api.nvim_get_option_value('spellfile', {}))
    end)

    it('dry runs leave listchars rendering unchanged', function()
      local screen = Screen.new(20, 5)
      api.nvim_buf_set_lines(0, 0, -1, true, { 'one' })
      command('setlocal list listchars=eol:X | redraw')
      eq('X', fn.screenstring(1, 4))
      eq({ eol = 'Y' }, api.nvim_set_option_value('listchars', 'eol:Y', { dry_run = true }))
      command('redraw')
      eq('X', fn.screenstring(1, 4))
      api.nvim_set_option_value('listchars', 'eol:Y', {})
      command('redraw')
      eq('Y', fn.screenstring(1, 4))
      screen:detach()
    end)

    it('dry runs validate against the target buffer and tab', function()
      local buf = api.nvim_get_current_buf()
      command('setlocal nomodifiable previewwindow | new')
      local win = api.nvim_get_current_win()
      command('tabnew')
      local current = api.nvim_get_current_win()
      for _, case in ipairs({
        { 'fileformat', 'dos', { buf = buf }, 'E21:' },
        { 'fileencoding', 'latin1', { buf = buf }, 'E21:' },
        { 'previewwindow', true, { win = win }, 'E590:' },
      }) do
        local name, value, opts, error = unpack(case)
        opts.dry_run = true
        local dry_error = pcall_err(api.nvim_set_option_value, name, value, opts)
        matches(error, dry_error)
        eq(current, api.nvim_get_current_win())
        opts.dry_run = false
        eq(dry_error, pcall_err(api.nvim_set_option_value, name, value, opts))
      end
      eq(false, api.nvim_get_option_value('previewwindow', { win = win }))
      -- A different tab can have its own preview window; the existing one can be reassigned.
      eq(true, api.nvim_set_option_value('previewwindow', true, { win = current, dry_run = true }))
      api.nvim_set_option_value('previewwindow', true, { win = current })
      eq(true, api.nvim_set_option_value('previewwindow', true, { win = current, dry_run = true }))
    end)

    it('buftype checks terminal buffers only for local assignments', function()
      local terminal = api.nvim_create_buf(false, true)
      api.nvim_open_term(terminal, {})
      for _, dry_run in ipairs({ true, false }) do
        local opts = { buf = terminal, dry_run = dry_run }
        matches('E474:', pcall_err(api.nvim_set_option_value, 'buftype', 'nofile', opts))
        eq('terminal', api.nvim_set_option_value('buftype', 'terminal', opts))
        eq(
          'terminal',
          api.nvim_set_option_value('buftype', 'terminal', {
            scope = 'global',
            dry_run = dry_run,
          })
        )
      end
    end)

    it('dry runs return clamped numeric values without storing them', function()
      api.nvim_set_option_value('pumblend', 10, {})
      eq(100, api.nvim_set_option_value('pumblend', 150, { dry_run = true }))
      eq(10, api.nvim_get_option_value('pumblend', {}))
      api.nvim_set_option_value('pumblend', 150, {})
      eq(100, api.nvim_get_option_value('pumblend', {}))
    end)

    it('dry runs leave other windows and their folds unchanged', function()
      api.nvim_buf_set_lines(0, 0, -1, true, { 'one', 'two', 'three' })
      command('1,3fold')
      exec_lua([[
        _G.foldexpr_calls = 0
        vim.wo.foldexpr = function()
          _G.foldexpr_calls = _G.foldexpr_calls + 1
          return 0
        end
      ]])
      local target = api.nvim_get_current_win()
      command('new')
      local current = api.nvim_get_current_win()
      exec([[
        let g:events = 0
        autocmd OptionSet,WinEnter,WinLeave,BufEnter,BufLeave * let g:events += 1
      ]])

      eq('expr', api.nvim_set_option_value('foldmethod', 'expr', { win = target, dry_run = true }))
      eq(current, api.nvim_get_current_win())
      eq(0, eval('g:events'))
      api.nvim_set_current_win(target)
      eq('manual', api.nvim_get_option_value('foldmethod', {}))
      eq(1, fn.foldclosed(1))
      eq(0, exec_lua('return _G.foldexpr_calls'))
    end)

    it('foldmarker dry runs preserve folds until assignment', function()
      api.nvim_buf_set_lines(0, 0, -1, true, { '{{{', 'one', '}}}', '[[[', 'two', ']]]' })
      api.nvim_set_option_value('foldmethod', 'marker', { win = 0 })
      eq(1, fn.foldlevel(2))
      eq(0, fn.foldlevel(5))
      eq(
        { '[[[', ']]]' },
        api.nvim_set_option_value('foldmarker', '[[[,]]]', { win = 0, dry_run = true })
      )
      eq(1, fn.foldlevel(2))
      eq(0, fn.foldlevel(5))
      api.nvim_set_option_value('foldmarker', '[[[,]]]', { win = 0 })
      eq(0, fn.foldlevel(2))
      eq(1, fn.foldlevel(5))
    end)

    it('clearing vartabstop updates indent folds', function()
      api.nvim_buf_set_lines(0, 0, -1, true, { 'one', '\ttwo', '\tthree', 'four' })
      command('setlocal tabstop=8 shiftwidth=4 foldmethod=indent')
      for _, value in ipairs({ '', '0' }) do
        api.nvim_set_option_value('vartabstop', '4', { buf = 0 })
        eq(1, fn.foldlevel(2))
        api.nvim_set_option_value('vartabstop', value, { buf = 0 })
        eq(2, fn.foldlevel(2))
      end
    end)

    it('dry runs do not change when motions open folds', function()
      api.nvim_buf_set_lines(0, 0, -1, true, { 'one', 'two', 'three' })
      command('1,3fold')
      api.nvim_set_option_value('foldopen', '', {})
      eq({ 'hor' }, api.nvim_set_option_value('foldopen', 'hor', { dry_run = true }))
      feed('l')
      eq(1, fn.foldclosed(1))
      api.nvim_set_option_value('foldopen', 'hor', {})
      feed('l')
      eq(-1, fn.foldclosed(1))
    end)

    it('dry runs use target window bounds and defaults without switching windows', function()
      local target = api.nvim_get_current_win()
      api.nvim_set_option_value('foldmethod', 'marker', { win = target, scope = 'global' })
      command('new')
      local current = api.nvim_get_current_win()
      api.nvim_set_option_value('foldmethod', 'indent', { win = current, scope = 'global' })
      api.nvim_win_set_height(target, 4)
      local before = api.nvim_get_option_value('scroll', { win = target })
      eq(8, api.nvim_set_option_value('scroll', 8, { win = current, dry_run = true }))
      matches(
        'E49:',
        pcall_err(api.nvim_set_option_value, 'scroll', 8, { win = target, dry_run = true })
      )
      eq(2, api.nvim_set_option_value('scroll', 0, { win = target, dry_run = true }))
      eq(before, api.nvim_get_option_value('scroll', { win = target }))
      eq('marker', api.nvim_set_option_value('foldmethod', NIL, { win = target, dry_run = true }))
      eq('manual', api.nvim_get_option_value('foldmethod', { win = target }))
      eq(current, api.nvim_get_current_win())
    end)

    it('dry runs do not evaluate callback strings', function()
      local value = "function('tr', [execute('let g:called = 1')])"
      eq(value, api.nvim_set_option_value('operatorfunc', value, { dry_run = true }))
      local complete = api.nvim_get_option_value('complete', {})
      value = 'F' .. value:gsub(',', '\\,')
      api.nvim_set_option_value('complete', value, { dry_run = true })
      eq(complete, api.nvim_get_option_value('complete', {}))
      eq(0, fn.exists('g:called'))
      eq('', api.nvim_get_option_value('operatorfunc', {}))
      api.nvim_set_option_value('complete', value, {})
      eq(1, eval('g:called'))
    end)

    it('2zF includes the existing fold and the next line', function()
      api.nvim_buf_set_lines(0, 0, -1, true, { 'one', 'two', 'three', 'four', 'five' })
      command('2,4fold')
      command('setlocal nofoldenable')
      api.nvim_win_set_cursor(0, { 2, 0 })

      -- 2zF turns folding back on. The fold on lines 2-4 counts as the first
      -- line, and line 5 counts as the second.
      command('normal! 2zF')
      eq(5, fn.foldclosedend(2))
    end)

    it('zM, zx and zX reapply an unchanged foldlevel', function()
      api.nvim_buf_set_lines(0, 0, -1, true, { '{{{', 'one', '}}}', 'last' })
      api.nvim_set_option_value('foldmethod', 'marker', { win = 0 })
      command('normal! zo')
      eq(-1, fn.foldclosed(2))
      command('normal! zM')
      eq(1, fn.foldclosed(2))
      command('normal! zn')
      eq(false, api.nvim_get_option_value('foldenable', { win = 0 }))
      command('normal! zx')
      eq(true, api.nvim_get_option_value('foldenable', { win = 0 }))
      eq(-1, fn.foldclosed(2))
      command('normal! zX')
      eq(1, fn.foldclosed(2))
    end)

    it('folding commands report option changes through OptionSet', function()
      api.nvim_buf_set_lines(0, 0, -1, true, { 'one', 'two', 'three' })
      command('1,3fold')
      exec([[
        let g:options = []
        autocmd OptionSet foldlevel,foldenable
          \ call add(g:options, [expand('<amatch>'), v:option_old, v:option_new])
      ]])
      command('normal! zr')
      command('normal! zm')
      command('normal! zi')
      eq(
        { { 'foldlevel', 0, 1 }, { 'foldlevel', 1, 0 }, { 'foldenable', true, false } },
        eval('g:options')
      )
    end)

    it('foldenable setters synchronize diff windows only on assignment', function()
      command('setlocal foldmethod=diff scrollbind | split')
      local target = api.nvim_get_current_win()
      local peer = api.nvim_list_wins()[2]
      command('new')
      local unrelated = api.nvim_get_current_win()
      command('setlocal foldmethod=manual noscrollbind')

      api.nvim_set_option_value('foldenable', false, { win = target, dry_run = true })
      eq(true, api.nvim_get_option_value('foldenable', { win = target }))
      eq(true, api.nvim_get_option_value('foldenable', { win = peer }))

      api.nvim_set_option_value('foldenable', false, { win = target })
      eq(false, api.nvim_get_option_value('foldenable', { win = peer }))
      eq(true, api.nvim_get_option_value('foldenable', { win = unrelated }))

      api.nvim_set_current_win(target)
      command('normal! zN')
      eq(true, api.nvim_get_option_value('foldenable', { win = peer }))
    end)

    it('cancels a pending fold if OptionSet closes its window', function()
      local other = api.nvim_get_current_buf()
      local lines = { 'one', 'two', 'three' }
      api.nvim_buf_set_lines(other, 0, -1, true, lines)
      command('setlocal foldmethod=marker | new | setlocal nofoldenable')
      command('autocmd OptionSet foldenable close')
      command('normal! zfj')
      eq(1, #api.nvim_list_wins())
      eq(lines, api.nvim_buf_get_lines(other, 0, -1, true))
    end)

    it('folding commands stop if OptionSet changes their buffer', function()
      local other = api.nvim_get_current_buf()
      api.nvim_set_option_value('foldlevel', 4, { win = 0 })
      api.nvim_set_current_buf(api.nvim_create_buf(true, false))
      command('setlocal nofoldenable')
      command('autocmd OptionSet foldenable buffer ' .. other)
      command('normal! zM')
      eq(other, api.nvim_get_current_buf())
      eq(4, api.nvim_get_option_value('foldlevel', { win = 0 }))
    end)

    it('zx does not open folds in a buffer entered by OptionSet', function()
      local other = api.nvim_get_current_buf()
      api.nvim_buf_set_lines(other, 0, -1, true, { 'one', 'two', 'three' })
      command('1,3fold')
      api.nvim_set_current_buf(api.nvim_create_buf(true, false))
      command('autocmd OptionSet foldlevel buffer ' .. other)
      command('normal! zx')
      eq(other, api.nvim_get_current_buf())
      eq(1, fn.foldclosed(1))
    end)

    it('merges options against non-current window', function()
      api.nvim_set_option_value('listchars', {}, { operation = 'set' })

      local oldwin = fn.win_getid()
      command('split')
      local curwin = fn.win_getid()
      neq(oldwin, curwin)

      eq(
        { eol = '~' },
        api.nvim_set_option_value(
          'listchars',
          { eol = '~' },
          { operation = 'append', win = oldwin }
        )
      )
      eq(
        { tab = '>-' },
        api.nvim_set_option_value(
          'listchars',
          { tab = '>-' },
          { operation = 'append', win = curwin }
        )
      )
      eq(
        { eol = '~', space = '-' },
        api.nvim_set_option_value(
          'listchars',
          { space = '-' },
          { operation = 'append', win = oldwin }
        )
      )
      eq(
        { lead = '.', tab = '>-' },
        api.nvim_set_option_value(
          'listchars',
          { lead = '.' },
          { operation = 'append', win = curwin }
        )
      )
    end)

    it('merges options against non-current buffer', function()
      eq({}, api.nvim_set_option_value('completeopt', {}, { operation = 'set' }))

      local oldbuf = fn.bufnr()
      command('new')
      local curbuf = fn.bufnr()
      neq(oldbuf, curbuf)

      eq(
        { 'fuzzy' },
        api.nvim_set_option_value(
          'completeopt',
          { 'fuzzy' },
          { operation = 'append', buf = oldbuf }
        )
      )
      eq(
        { 'longest' },
        api.nvim_set_option_value(
          'completeopt',
          { 'longest' },
          { operation = 'append', buf = curbuf }
        )
      )
      eq(
        { 'fuzzy', 'menu' },
        api.nvim_set_option_value('completeopt', { 'menu' }, { operation = 'append', buf = oldbuf })
      )
      eq(
        { 'longest', 'noinsert' },
        api.nvim_set_option_value(
          'completeopt',
          { 'noinsert' },
          { operation = 'append', buf = curbuf }
        )
      )
    end)

    it('applies operations to number options', function()
      -- For number options the operations are arithmetic. `:set {number}+= ^= -=`
      api.nvim_set_option_value('scrolloff', 5, {})
      eq(8, api.nvim_set_option_value('scrolloff', 3, { operation = 'append' }))
      eq(8, api.nvim_get_option_value('scrolloff', {}))

      api.nvim_set_option_value('scrolloff', 5, {})
      eq(15, api.nvim_set_option_value('scrolloff', 3, { operation = 'prepend' }))
      eq(15, api.nvim_get_option_value('scrolloff', {}))

      api.nvim_set_option_value('scrolloff', 5, {})
      eq(3, api.nvim_set_option_value('scrolloff', 2, { operation = 'remove' }))
      eq(3, api.nvim_get_option_value('scrolloff', {}))
    end)

    it('applies operations to flag-list and plain string options', function()
      -- Flag-list option (no separator); the return value is the Lua map form.
      api.nvim_set_option_value('formatoptions', 'tc', {})
      eq(
        { t = true, c = true, q = true },
        api.nvim_set_option_value('formatoptions', 'q', { operation = 'append' })
      )
      eq('tcq', api.nvim_get_option_value('formatoptions', {}))
      eq(
        { c = true, q = true },
        api.nvim_set_option_value('formatoptions', 't', { operation = 'remove' })
      )
      eq('cq', api.nvim_get_option_value('formatoptions', {}))

      -- Plain (non-list) string option: append concatenates with no separator.
      api.nvim_set_option_value('makeprg', 'make', {})
      eq('make!', api.nvim_set_option_value('makeprg', '!', { operation = 'append' }))
      eq('make!', api.nvim_get_option_value('makeprg', {}))
    end)
  end)

  describe('nvim_{get,set}_current_buf, nvim_list_bufs', function()
    it('works', function()
      eq(1, #api.nvim_list_bufs())
      eq(api.nvim_list_bufs()[1], api.nvim_get_current_buf())
      command('new')
      eq(2, #api.nvim_list_bufs())
      eq(api.nvim_list_bufs()[2], api.nvim_get_current_buf())
      api.nvim_set_current_buf(api.nvim_list_bufs()[1])
      eq(api.nvim_list_bufs()[1], api.nvim_get_current_buf())
    end)
  end)

  describe('nvim_{get,set}_current_win, nvim_list_wins', function()
    it('works', function()
      eq(1, #api.nvim_list_wins())
      eq(api.nvim_list_wins()[1], api.nvim_get_current_win())
      command('vsplit')
      command('split')
      eq(3, #api.nvim_list_wins())
      eq(api.nvim_list_wins()[1], api.nvim_get_current_win())
      api.nvim_set_current_win(api.nvim_list_wins()[2])
      eq(api.nvim_list_wins()[2], api.nvim_get_current_win())
    end)

    it('resets Visual mode when switching to different buffer #37072', function()
      command('new | wincmd w')
      api.nvim_buf_set_lines(0, 0, -1, true, { 'a', 'b' })
      api.nvim_win_set_cursor(0, { 2, 0 })
      feed('<C-q>')
      eq({ mode = '\022', blocking = false }, api.nvim_get_mode())
      api.nvim_set_current_win(fn.win_getid(fn.winnr('#')))
      eq(true, pcall(command, 'redraw'))
    end)

    it('failure modes', function()
      n.command('split')

      eq('Invalid window id: 9999', pcall_err(api.nvim_set_current_win, 9999))

      -- XXX: force nvim_set_current_win to fail somehow.
      n.command("au WinLeave * throw 'foo'")
      eq('WinLeave Autocommands for "*": foo', pcall_err(api.nvim_set_current_win, 1000))
    end)
  end)

  describe('nvim_{get,set}_current_tabpage, nvim_list_tabpages', function()
    it('works', function()
      eq(1, #api.nvim_list_tabpages())
      eq(api.nvim_list_tabpages()[1], api.nvim_get_current_tabpage())
      command('tabnew')
      eq(2, #api.nvim_list_tabpages())
      eq(2, #api.nvim_list_wins())
      eq(api.nvim_list_wins()[2], api.nvim_get_current_win())
      eq(api.nvim_list_tabpages()[2], api.nvim_get_current_tabpage())
      api.nvim_set_current_win(api.nvim_list_wins()[1])
      -- Switching window also switches tabpages if necessary
      eq(api.nvim_list_tabpages()[1], api.nvim_get_current_tabpage())
      eq(api.nvim_list_wins()[1], api.nvim_get_current_win())
      api.nvim_set_current_tabpage(api.nvim_list_tabpages()[2])
      eq(api.nvim_list_tabpages()[2], api.nvim_get_current_tabpage())
      eq(api.nvim_list_wins()[2], api.nvim_get_current_win())
    end)

    it('failure modes', function()
      n.command('tabnew')

      eq('Invalid tabpage id: 999', pcall_err(api.nvim_set_current_tabpage, 999))

      -- XXX: force nvim_set_current_tabpage to fail somehow.
      n.command("au TabLeave * throw 'foo'")
      eq('TabLeave Autocommands for "*": foo', pcall_err(api.nvim_set_current_tabpage, 1))
    end)
  end)

  describe('nvim_get_mode', function()
    it('during normal-mode `g` returns blocking=true', function()
      api.nvim_input('o') -- add a line
      eq({ mode = 'i', blocking = false }, api.nvim_get_mode())
      api.nvim_input([[<C-\><C-N>]])
      eq(2, api.nvim_eval("line('.')"))
      eq({ mode = 'n', blocking = false }, api.nvim_get_mode())

      api.nvim_input('g')
      eq({ mode = 'n', blocking = true }, api.nvim_get_mode())

      api.nvim_input('k') -- complete the operator
      eq(1, api.nvim_eval("line('.')")) -- verify the completed operator
      eq({ mode = 'n', blocking = false }, api.nvim_get_mode())
    end)

    it('returns the correct result multiple consecutive times', function()
      for _ = 1, 5 do
        eq({ mode = 'n', blocking = false }, api.nvim_get_mode())
      end
      api.nvim_input('g')
      for _ = 1, 4 do
        eq({ mode = 'n', blocking = true }, api.nvim_get_mode())
      end
      api.nvim_input('g')
      for _ = 1, 7 do
        eq({ mode = 'n', blocking = false }, api.nvim_get_mode())
      end
    end)

    it('during normal-mode CTRL-W, returns blocking=true', function()
      api.nvim_input('<C-W>')
      eq({ mode = 'n', blocking = true }, api.nvim_get_mode())

      api.nvim_input('s') -- complete the operator
      eq(2, api.nvim_eval("winnr('$')")) -- verify the completed operator
      eq({ mode = 'n', blocking = false }, api.nvim_get_mode())
    end)

    it('during hit-enter prompt without UI returns blocking=false', function()
      eq({ mode = 'n', blocking = false }, api.nvim_get_mode())
      command("echom 'msg1'")
      command("echom 'msg2'")
      command("echom 'msg3'")
      command("echom 'msg4'")
      command("echom 'msg5'")
      eq({ mode = 'n', blocking = false }, api.nvim_get_mode())
      api.nvim_input(':messages<CR>')
      eq({ mode = 'n', blocking = false }, api.nvim_get_mode())
    end)

    it('during hit-enter prompt returns blocking=false', function()
      api.nvim_ui_attach(80, 20, {})
      eq({ mode = 'n', blocking = false }, api.nvim_get_mode())
      command("echom 'msg1'")
      command("echom 'msg2'")
      command("echom 'msg3'")
      command("echom 'msg4'")
      command("echom 'msg5'")
      eq({ mode = 'n', blocking = false }, api.nvim_get_mode())
      api.nvim_input(':messages<CR>')
      -- Events are processed during the prompt, RPC calls are *not* blocked.
      eq({ mode = 'r', blocking = false }, api.nvim_get_mode())
      eq(2, api.nvim_eval('1+1'))
      eq({ mode = 'r', blocking = false }, api.nvim_get_mode())
    end)

    it('during getchar() returns blocking=false', function()
      api.nvim_input(':let g:test_input = nr2char(getchar())<CR>')
      -- Events are enabled during getchar(), RPC calls are *not* blocked. #5384
      eq({ mode = 'n', blocking = false }, api.nvim_get_mode())
      eq(0, api.nvim_eval("exists('g:test_input')"))
      api.nvim_input('J')
      eq('J', api.nvim_eval('g:test_input'))
      eq({ mode = 'n', blocking = false }, api.nvim_get_mode())
    end)

    -- TODO: bug #6247#issuecomment-286403810
    it('batched with input', function()
      api.nvim_ui_attach(80, 20, {})
      eq({ mode = 'n', blocking = false }, api.nvim_get_mode())
      command("echom 'msg1'")
      command("echom 'msg2'")
      command("echom 'msg3'")
      command("echom 'msg4'")
      command("echom 'msg5'")

      local req = {
        { 'nvim_get_mode', {} },
        { 'nvim_input', { ':messages<CR>' } },
        { 'nvim_get_mode', {} },
        { 'nvim_eval', { '1' } },
      }
      eq({
        {
          { mode = 'n', blocking = false },
          13,
          { mode = 'n', blocking = false }, -- TODO: should be blocked=true ?
          1,
        },
        NIL,
      }, api.nvim_call_atomic(req))
      eq({ mode = 'r', blocking = false }, api.nvim_get_mode())
    end)
    it('during insert-mode map-pending, returns blocking=true #6166', function()
      command('inoremap xx foo')
      api.nvim_input('ix')
      eq({ mode = 'i', blocking = true }, api.nvim_get_mode())
    end)
    it('during normal-mode gU, returns blocking=false #6166', function()
      api.nvim_input('gu')
      eq({ mode = 'no', blocking = false }, api.nvim_get_mode())
    end)

    it("at '-- More --' prompt returns blocking=true #11899", function()
      command('set more')
      feed(':digraphs<cr>')
      eq({ mode = 'rm', blocking = true }, api.nvim_get_mode())
    end)

    it('after <Nop> mapping returns blocking=false #17257', function()
      command('nnoremap <F2> <Nop>')
      feed('<F2>')
      eq({ mode = 'n', blocking = false }, api.nvim_get_mode())
    end)

    it('after empty string <expr> mapping returns blocking=false #17257', function()
      command('nnoremap <expr> <F2> ""')
      feed('<F2>')
      eq({ mode = 'n', blocking = false }, api.nvim_get_mode())
    end)

    it('returns "c" during number prompt', function()
      feed('ifoo<Esc>z=')
      eq({ mode = 'c', blocking = false }, api.nvim_get_mode())
    end)
  end)

  describe('RPC (K_EVENT)', function()
    it('does not complete ("interrupt") normal-mode operator-pending #6166', function()
      n.insert([[
        FIRST LINE
        SECOND LINE]])
      api.nvim_input('gg')
      api.nvim_input('gu')
      -- Make any RPC request (can be non-async: op-pending does not block).
      api.nvim_get_current_buf()
      -- Buffer should not change.
      expect([[
        FIRST LINE
        SECOND LINE]])
      -- Now send input to complete the operator.
      api.nvim_input('j')
      expect([[
        first line
        second line]])
    end)

    it('does not complete ("interrupt") `d` #3732', function()
      local screen = Screen.new(20, 4)
      command('set listchars=eol:$')
      command('set list')
      feed('ia<cr>b<cr>c<cr><Esc>kkk')
      feed('d')
      -- Make any RPC request (can be non-async: op-pending does not block).
      api.nvim_get_current_buf()
      screen:expect([[
       ^a{1:$}                  |
       b{1:$}                  |
       c{1:$}                  |
                           |
      ]])
    end)

    it('does not complete ("interrupt") normal-mode map-pending #6166', function()
      command("nnoremap dd :let g:foo='it worked...'<CR>")
      n.insert([[
        FIRST LINE
        SECOND LINE]])
      api.nvim_input('gg')
      api.nvim_input('d')
      -- Make any RPC request (must be async, because map-pending blocks).
      api.nvim_get_api_info()
      -- Send input to complete the mapping.
      api.nvim_input('d')
      expect([[
        FIRST LINE
        SECOND LINE]])
      eq('it worked...', n.eval('g:foo'))
    end)

    it('does not complete ("interrupt") insert-mode map-pending #6166', function()
      command('inoremap xx foo')
      command('set timeoutlen=9999')
      n.insert([[
        FIRST LINE
        SECOND LINE]])
      api.nvim_input('ix')
      -- Make any RPC request (must be async, because map-pending blocks).
      api.nvim_get_api_info()
      -- Send input to complete the mapping.
      api.nvim_input('x')
      expect([[
        FIRST LINE
        SECOND LINfooE]])
    end)

    it('does not interrupt Insert mode i_CTRL-O #10035', function()
      feed('iHello World<c-o>')
      eq({ mode = 'niI', blocking = false }, api.nvim_get_mode()) -- fast event
      eq(2, eval('1+1')) -- causes K_EVENT key
      eq({ mode = 'niI', blocking = false }, api.nvim_get_mode()) -- still in ctrl-o mode
      feed('dd')
      eq({ mode = 'i', blocking = false }, api.nvim_get_mode()) -- left ctrl-o mode
      expect('') -- executed the command
    end)

    it('does not interrupt Select mode v_CTRL-O #15688', function()
      feed('iHello World<esc>gh<c-o>')
      eq({ mode = 'vs', blocking = false }, api.nvim_get_mode()) -- fast event
      eq({ mode = 'vs', blocking = false }, api.nvim_get_mode()) -- again #15288
      eq(2, eval('1+1')) -- causes K_EVENT key
      eq({ mode = 'vs', blocking = false }, api.nvim_get_mode()) -- still in ctrl-o mode
      feed('^')
      eq({ mode = 's', blocking = false }, api.nvim_get_mode()) -- left ctrl-o mode
      feed('h')
      eq({ mode = 'i', blocking = false }, api.nvim_get_mode()) -- entered insert mode
      expect('h') -- selection is the whole line and is replaced
    end)

    it('does not interrupt Insert mode i_0_CTRL-D #13997', function()
      command('set timeoutlen=9999')
      feed('i<Tab><Tab>a0')
      eq(2, eval('1+1')) -- causes K_EVENT key
      feed('<C-D>')
      expect('a') -- recognized i_0_CTRL-D
    end)

    it("does not interrupt with 'digraph'", function()
      command('set digraph')
      feed('i,')
      eq(2, eval('1+1')) -- causes K_EVENT key
      feed('<BS>')
      eq(2, eval('1+1')) -- causes K_EVENT key
      feed('.')
      expect('…') -- digraph ",." worked
      feed('<Esc>')
      feed(':,')
      eq(2, eval('1+1')) -- causes K_EVENT key
      feed('<BS>')
      eq(2, eval('1+1')) -- causes K_EVENT key
      feed('.')
      eq('…', fn.getcmdline()) -- digraph ",." worked
    end)
  end)

  describe('nvim_get_context', function()
    it('validation', function()
      eq("Invalid key: 'blah'", pcall_err(api.nvim_get_context, { blah = {} }))
      eq(
        "Invalid 'types': expected Array, got Integer",
        pcall_err(api.nvim_get_context, { types = 42 })
      )
      eq(
        "Invalid 'type': 'zub'",
        pcall_err(api.nvim_get_context, { types = { 'jumps', 'zub', 'zam' } })
      )
    end)
    it('returns map of current editor state', function()
      local opts = { types = { 'regs', 'jumps', 'bufs', 'gvars' } }
      eq({}, parse_context(api.nvim_get_context({})))

      feed('i1<cr>2<cr>3<c-[>ddddddqahjklquuu')
      feed('gg')
      feed('G')
      command('edit! BUF1')
      command('edit BUF2')
      api.nvim_set_var('one', 1)
      api.nvim_set_var('Two', 2)
      api.nvim_set_var('THREE', 3)

      local expected_ctx = {
        ['regs'] = {
          { ['rt'] = 1, ['rc'] = { '1' }, ['n'] = 49, ['ru'] = true },
          { ['rt'] = 1, ['rc'] = { '2' }, ['n'] = 50 },
          { ['rt'] = 1, ['rc'] = { '3' }, ['n'] = 51 },
          { ['rc'] = { 'hjkl' }, ['n'] = 97 },
        },

        ['jumps'] = eval((([[
        filter(map(add(
        getjumplist()[0], { 'bufnr': bufnr('%'), 'lnum': getcurpos()[1] }),
        'filter(
        { "f": expand("#".v:val.bufnr.":p:gs?\\?/?"), "l": v:val.lnum },
        { k, v -> k != "l" || v != 1 })'), '!empty(v:val.f)')
        ]]):gsub('\n', ''))),

        ['bufs'] = eval([[
        filter(map(getbufinfo(), '{ "f": v:val.name }'), '!empty(v:val.f)')
        ]]),

        ['gvars'] = { { 'one', 1 }, { 'Two', 2 }, { 'THREE', 3 } },
      }

      eq(expected_ctx, parse_context(api.nvim_get_context(opts)))
      eq(expected_ctx, parse_context(api.nvim_get_context({})))
      eq(expected_ctx, parse_context(api.nvim_get_context({ types = {} })))
    end)
  end)

  describe('nvim_load_context', function()
    it('sets current editor state to given context dict', function()
      local opts = { types = { 'regs', 'jumps', 'bufs', 'gvars' } }
      eq({}, parse_context(api.nvim_get_context(opts)))

      api.nvim_set_var('one', 1)
      api.nvim_set_var('Two', 2)
      api.nvim_set_var('THREE', 3)
      local ctx = api.nvim_get_context(opts)
      api.nvim_set_var('one', 'a')
      api.nvim_set_var('Two', 'b')
      api.nvim_set_var('THREE', 'c')
      eq({ 'a', 'b', 'c' }, eval('[g:one, g:Two, g:THREE]'))
      api.nvim_load_context(ctx)
      eq({ 1, 2, 3 }, eval('[g:one, g:Two, g:THREE]'))

      -- Context restores what it saved, irrespective of 'shada'.
      command('set shada=')
      command('autocmd OptionSet shada let g:optionset = 1')
      api.nvim_set_var('one', 'a')
      api.nvim_load_context(ctx)
      eq(1, eval('g:one'))
      eq('', eval('&shada'))
      eq(0, eval("get(g:, 'optionset', 0)"))

      -- Does not touch v:oldfiles (only ":rshada!" rebuilds it).
      command('let v:oldfiles = ["/a", "/b"]')
      api.nvim_load_context(ctx)
      eq({ '/a', '/b' }, eval('v:oldfiles'))
    end)

    it('errors when context dict is invalid', function()
      eq(
        'E474: Failed to convert list to msgpack string buffer',
        pcall_err(api.nvim_load_context, { regs = { {} }, jumps = { {} } })
      )
      eq(
        'E474: Failed to convert list to msgpack string buffer',
        pcall_err(api.nvim_load_context, { regs = { { [''] = '' } } })
      )
    end)
  end)

  describe('nvim_feedkeys', function()
    it('K_SPECIAL escaping', function()
      local function on_setup()
        -- notice the special char(…) \xe2\80\xa6
        api.nvim_feedkeys(':let x1="…"\n', '', true)

        -- Both nvim_replace_termcodes and nvim_feedkeys escape \x80
        local inp = n.api.nvim_replace_termcodes(':let x2="…"<CR>', true, true, true)
        api.nvim_feedkeys(inp, '', true) -- escape_ks=true

        -- nvim_feedkeys with K_SPECIAL escaping disabled
        inp = n.api.nvim_replace_termcodes(':let x3="…"<CR>', true, true, true)
        api.nvim_feedkeys(inp, '', false) -- escape_ks=false

        n.stop()
      end

      -- spin the loop a bit
      n.run(nil, nil, on_setup)

      eq('…', api.nvim_get_var('x1'))
      -- Because of the double escaping this is neq
      neq('…', api.nvim_get_var('x2'))
      eq('…', api.nvim_get_var('x3'))
    end)
  end)

  describe('nvim_out_write', function()
    local screen

    before_each(function()
      screen = Screen.new(40, 8)
    end)

    it('prints long messages correctly #20534', function()
      exec([[
        set more
        redir => g:out
          silent! call nvim_out_write('a')
          silent! call nvim_out_write('a')
          silent! call nvim_out_write('a')
          silent! call nvim_out_write("\n")
          silent! call nvim_out_write('a')
          silent! call nvim_out_write('a')
          silent! call nvim_out_write(repeat('a', 5000) .. "\n")
          silent! call nvim_out_write('a')
          silent! call nvim_out_write('a')
          silent! call nvim_out_write('a')
          silent! call nvim_out_write("\n")
        redir END
      ]])
      eq('\naaa\n' .. ('a'):rep(5002) .. '\naaa', api.nvim_get_var('out'))
    end)

    it('blank line in message', function()
      feed([[:call nvim_out_write("\na\n")<CR>]])
      screen:expect {
        grid = [[
                                                |
        {1:~                                       }|*3
        {3:                                        }|
                                                |
        a                                       |
        {6:Press ENTER or type command to continue}^ |
      ]],
      }
      feed('<CR>')
      feed([[:call nvim_out_write("b\n\nc\n")<CR>]])
      screen:expect {
        grid = [[
                                                |
        {1:~                                       }|*2
        {3:                                        }|
        b                                       |
                                                |
        c                                       |
        {6:Press ENTER or type command to continue}^ |
      ]],
      }
    end)

    it('NUL bytes in message', function()
      feed([[:lua vim.api.nvim_out_write('aaa\0bbb\0\0ccc\nddd\0\0\0eee\n')<CR>]])
      screen:expect {
        grid = [[
                                                |
        {1:~                                       }|*3
        {3:                                        }|
        aaa{18:^@}bbb{18:^@^@}ccc                         |
        ddd{18:^@^@^@}eee                            |
        {6:Press ENTER or type command to continue}^ |
      ]],
      }
    end)
  end)

  describe('nvim_err_write', function()
    local screen

    before_each(function()
      screen = Screen.new(40, 8)
    end)

    it('can show one line', function()
      async_meths.nvim_err_write('has bork\n')
      screen:expect([[
        ^                                        |
        {1:~                                       }|*6
        {9:has bork}                                |
      ]])
    end)

    it('shows return prompt when more than &cmdheight lines', function()
      async_meths.nvim_err_write('something happened\nvery bad\n')
      screen:expect([[
                                                |
        {1:~                                       }|*3
        {3:                                        }|
        {9:something happened}                      |
        {9:very bad}                                |
        {6:Press ENTER or type command to continue}^ |
      ]])
    end)

    it('shows return prompt after all lines are shown', function()
      async_meths.nvim_err_write('FAILURE\nERROR\nEXCEPTION\nTRACEBACK\n')
      screen:expect([[
                                                |
        {1:~                                       }|
        {3:                                        }|
        {9:FAILURE}                                 |
        {9:ERROR}                                   |
        {9:EXCEPTION}                               |
        {9:TRACEBACK}                               |
        {6:Press ENTER or type command to continue}^ |
      ]])
    end)

    it('handles multiple calls', function()
      -- without linebreak text is joined to one line
      async_meths.nvim_err_write('very ')
      async_meths.nvim_err_write('fail\n')
      screen:expect([[
        ^                                        |
        {1:~                                       }|*6
        {9:very fail}                               |
      ]])
      n.poke_eventloop()

      -- shows up to &cmdheight lines
      async_meths.nvim_err_write('more fail\ntoo fail\n')
      screen:expect([[
                                                |
        {1:~                                       }|*3
        {3:                                        }|
        {9:more fail}                               |
        {9:too fail}                                |
        {6:Press ENTER or type command to continue}^ |
      ]])
      feed('<cr>') -- exit the press ENTER screen
    end)

    it('NUL bytes in message', function()
      async_meths.nvim_err_write('aaa\0bbb\0\0ccc\nddd\0\0\0eee\n')
      screen:expect {
        grid = [[
                                                |
        {1:~                                       }|*3
        {3:                                        }|
        {9:aaa^@bbb^@^@ccc}                         |
        {9:ddd^@^@^@eee}                            |
        {6:Press ENTER or type command to continue}^ |
      ]],
      }
    end)
  end)

  describe('nvim_err_writeln', function()
    local screen

    before_each(function()
      screen = Screen.new(40, 8)
    end)

    it('shows only one return prompt after all lines are shown', function()
      async_meths.nvim_err_writeln('FAILURE\nERROR\nEXCEPTION\nTRACEBACK')
      screen:expect([[
                                                |
        {1:~                                       }|
        {3:                                        }|
        {9:FAILURE}                                 |
        {9:ERROR}                                   |
        {9:EXCEPTION}                               |
        {9:TRACEBACK}                               |
        {6:Press ENTER or type command to continue}^ |
      ]])
      feed('<CR>')
      screen:expect([[
        ^                                        |
        {1:~                                       }|*6
                                                |
      ]])
    end)
  end)

  describe('nvim_list_runtime_paths', function()
    local test_dir = 'Xtest_list_runtime_paths'

    setup(function()
      mkdir_p(('%s/a'):format(test_dir))
      mkdir_p(('%s/b'):format(test_dir))
    end)
    teardown(function()
      rmdir(test_dir)
    end)
    before_each(function()
      api.nvim_set_current_dir(test_dir)
    end)

    it('returns nothing with empty &runtimepath', function()
      api.nvim_set_option_value('runtimepath', '', {})
      eq({}, api.nvim_list_runtime_paths())
    end)
    it('returns single runtimepath', function()
      api.nvim_set_option_value('runtimepath', 'a', {})
      eq({ 'a' }, api.nvim_list_runtime_paths())
    end)
    it('returns two runtimepaths', function()
      api.nvim_set_option_value('runtimepath', 'a,b', {})
      eq({ 'a', 'b' }, api.nvim_list_runtime_paths())
    end)
    it('returns empty strings when appropriate', function()
      api.nvim_set_option_value('runtimepath', 'a,,b', {})
      eq({ 'a', '', 'b' }, api.nvim_list_runtime_paths())
      api.nvim_set_option_value('runtimepath', ',a,b', {})
      eq({ '', 'a', 'b' }, api.nvim_list_runtime_paths())
      -- Trailing "," is ignored. Use ",," if you really really want CWD.
      api.nvim_set_option_value('runtimepath', 'a,b,', {})
      eq({ 'a', 'b' }, api.nvim_list_runtime_paths())
      api.nvim_set_option_value('runtimepath', 'a,b,,', {})
      eq({ 'a', 'b', '' }, api.nvim_list_runtime_paths())
    end)
    it('truncates too long paths', function()
      local long_path = ('/a'):rep(8192)
      api.nvim_set_option_value('runtimepath', long_path, {})
      local paths_list = api.nvim_list_runtime_paths()
      eq({}, paths_list)
    end)
  end)

  it('can throw exceptions', function()
    local status, err = pcall(api.nvim_get_option_value, 'invalid-option', {})
    eq(false, status)
    matches("Unknown option 'invalid%-option'", err)
  end)

  it('does not truncate error message <1 MB #5984', function()
    local very_long_name = 'A' .. ('x'):rep(10000) .. 'Z'
    local status, err = pcall(api.nvim_get_option_value, very_long_name, {})
    eq(false, status)
    eq(very_long_name, err:match('Ax+Z?'))
  end)

  it('does not leak memory on incorrect argument types', function()
    local status, err = pcall(api.nvim_set_current_dir, { 'not', 'a', 'dir' })
    eq(false, status)
    matches(': Wrong type for argument 1 when calling nvim_set_current_dir, expecting String', err)
  end)

  describe('nvim_parse_expression', function()
    before_each(function()
      api.nvim_set_option_value('isident', '', {})
    end)

    local function simplify_east_api_node(line, east_api_node)
      if east_api_node == NIL then
        return nil
      end
      if east_api_node.children then
        for k, v in pairs(east_api_node.children) do
          east_api_node.children[k] = simplify_east_api_node(line, v)
        end
      end
      local typ = east_api_node.type
      if typ == 'Register' then
        typ = typ .. ('(name=%s)'):format(tostring(intchar2lua(east_api_node.name)))
        east_api_node.name = nil
      elseif typ == 'PlainIdentifier' then
        typ = typ
          .. ('(scope=%s,ident=%s)'):format(
            tostring(intchar2lua(east_api_node.scope)),
            east_api_node.ident
          )
        east_api_node.scope = nil
        east_api_node.ident = nil
      elseif typ == 'PlainKey' then
        typ = typ .. ('(key=%s)'):format(east_api_node.ident)
        east_api_node.ident = nil
      elseif typ == 'Comparison' then
        typ = typ
          .. ('(type=%s,inv=%u,ccs=%s)'):format(
            east_api_node.cmp_type,
            east_api_node.invert and 1 or 0,
            east_api_node.ccs_strategy
          )
        east_api_node.ccs_strategy = nil
        east_api_node.cmp_type = nil
        east_api_node.invert = nil
      elseif typ == 'Integer' then
        typ = typ .. ('(val=%u)'):format(east_api_node.ivalue)
        east_api_node.ivalue = nil
      elseif typ == 'Float' then
        typ = typ .. format_string('(val=%e)', east_api_node.fvalue)
        east_api_node.fvalue = nil
      elseif typ == 'SingleQuotedString' or typ == 'DoubleQuotedString' then
        typ = format_string('%s(val=%q)', typ, east_api_node.svalue)
        east_api_node.svalue = nil
      elseif typ == 'Option' then
        typ = ('%s(scope=%s,ident=%s)'):format(
          typ,
          tostring(intchar2lua(east_api_node.scope)),
          east_api_node.ident
        )
        east_api_node.ident = nil
        east_api_node.scope = nil
      elseif typ == 'Environment' then
        typ = ('%s(ident=%s)'):format(typ, east_api_node.ident)
        east_api_node.ident = nil
      elseif typ == 'Assignment' then
        local aug = east_api_node.augmentation
        if aug == '' then
          aug = 'Plain'
        end
        typ = ('%s(%s)'):format(typ, aug)
        east_api_node.augmentation = nil
      end
      typ = ('%s:%u:%u:%s'):format(
        typ,
        east_api_node.start[1],
        east_api_node.start[2],
        line:sub(east_api_node.start[2] + 1, east_api_node.start[2] + 1 + east_api_node.len - 1)
      )
      assert(east_api_node.start[2] + east_api_node.len - 1 <= #line)
      for k, _ in pairs(east_api_node.start) do
        assert(({ true, true })[k])
      end
      east_api_node.start = nil
      east_api_node.type = nil
      east_api_node.len = nil
      local can_simplify = true
      for _, _ in pairs(east_api_node) do
        if can_simplify then
          can_simplify = false
        end
      end
      if can_simplify then
        return typ
      else
        east_api_node[1] = typ
        return east_api_node
      end
    end
    local function simplify_east_api(line, east_api)
      if east_api.error then
        east_api.err = east_api.error
        east_api.error = nil
        east_api.err.msg = east_api.err.message
        east_api.err.message = nil
      end
      if east_api.ast then
        east_api.ast = { simplify_east_api_node(line, east_api.ast) }
        if #east_api.ast == 0 then
          east_api.ast = nil
        end
      end
      if east_api.len == #line then
        east_api.len = nil
      end
      return east_api
    end
    local function simplify_east_hl(line, east_hl)
      for i, v in ipairs(east_hl) do
        east_hl[i] = ('%s:%u:%u:%s'):format(v[4], v[1], v[2], line:sub(v[2] + 1, v[3]))
      end
      return east_hl
    end
    local FLAGS_TO_STR = {
      [0] = '',
      [1] = 'm',
      [2] = 'E',
      [3] = 'mE',
      [4] = 'l',
      [5] = 'lm',
      [6] = 'lE',
      [7] = 'lmE',
    }
    local function _check_parsing(opts, str, exp_ast, exp_highlighting_fs, nz_flags_exps)
      if type(str) ~= 'string' then
        return
      end
      local zflags = opts.flags[1]
      nz_flags_exps = nz_flags_exps or {}
      for _, flags in ipairs(opts.flags) do
        local err, msg = pcall(function()
          local east_api = api.nvim_parse_expression(str, FLAGS_TO_STR[flags], true)
          local east_hl = east_api.highlight
          east_api.highlight = nil
          local ast = simplify_east_api(str, east_api)
          local hls = simplify_east_hl(str, east_hl)
          local exps = {
            ast = exp_ast,
            hl_fs = exp_highlighting_fs,
          }
          local add_exps = nz_flags_exps[flags]
          if not add_exps and flags == 3 + zflags then
            add_exps = nz_flags_exps[1 + zflags] or nz_flags_exps[2 + zflags]
          end
          if add_exps then
            if add_exps.ast then
              exps.ast = mergedicts_copy(exps.ast, add_exps.ast)
            end
            if add_exps.hl_fs then
              exps.hl_fs = mergedicts_copy(exps.hl_fs, add_exps.hl_fs)
            end
          end
          eq(exps.ast, ast)
          if exp_highlighting_fs then
            local exp_highlighting = {}
            local next_col = 0
            for i, h in ipairs(exps.hl_fs) do
              exp_highlighting[i], next_col = h(next_col)
            end
            eq(exp_highlighting, hls)
          end
        end)
        if not err then
          if type(msg) == 'table' then
            local merr, new_msg = pcall(format_string, 'table error:\n%s\n\n(%r)', msg.message, msg)
            if merr then
              msg = new_msg
            else
              msg = format_string('table error without .message:\n(%r)', msg)
            end
          elseif type(msg) ~= 'string' then
            msg = format_string('non-string non-table error:\n%r', msg)
          end
          error(
            format_string(
              'Error while processing test (%r, %s):\n%s',
              str,
              FLAGS_TO_STR[flags],
              msg
            )
          )
        end
      end
    end
    local function hl(group, str, shift)
      return function(next_col)
        local col = next_col + (shift or 0)
        return (('%s:%u:%u:%s'):format('Nvim' .. group, 0, col, str)), (col + #str)
      end
    end
    local function fmtn(typ, args, rest)
      if
        typ == 'UnknownFigure'
        or typ == 'DictLiteral'
        or typ == 'CurlyBracesIdentifier'
        or typ == 'Lambda'
      then
        return ('%s%s'):format(typ, rest)
      elseif typ == 'DoubleQuotedString' or typ == 'SingleQuotedString' then
        if args:sub(-4) == 'NULL' then
          args = args:sub(1, -5) .. '""'
        end
        return ('%s(%s)%s'):format(typ, args, rest)
      end
    end

    it('does not crash parsing invalid VimL expression', function()
      api.nvim_input(':<C-r>=')
      api.nvim_input('1bork/') -- #29648
      assert_alive()
      api.nvim_input('<C-u>];')
      assert_alive()
      api.nvim_parse_expression('a{b}', '', false)
      assert_alive()
    end)

    require('test.unit.viml.expressions.parser_tests')(it, _check_parsing, hl, fmtn)
  end)

  describe('nvim_create_namespace', function()
    it('works', function()
      local orig = api.nvim_get_namespaces()
      local base = vim.iter(orig):fold(0, function(acc, _, v)
        return math.max(acc, v)
      end)
      eq(base + 1, api.nvim_create_namespace('ns-1'))
      eq(base + 2, api.nvim_create_namespace('ns-2'))
      eq(base + 1, api.nvim_create_namespace('ns-1'))

      local expected = vim.tbl_extend('error', orig, {
        ['ns-1'] = base + 1,
        ['ns-2'] = base + 2,
      })

      eq(expected, api.nvim_get_namespaces())
      eq(base + 3, api.nvim_create_namespace(''))
      eq(base + 4, api.nvim_create_namespace(''))
      eq(expected, api.nvim_get_namespaces())
    end)
  end)

  describe('nvim_create_buf', function()
    it('works', function()
      eq(2, api.nvim_create_buf(true, false))
      eq(3, api.nvim_create_buf(false, false))
      eq(
        '  1 %a   "[No Name]"                    line 1\n'
          .. '  2  h   "[No Name]"                    line 0',
        command_output('ls')
      )
      -- current buffer didn't change
      eq(1, api.nvim_get_current_buf())

      local screen = Screen.new(20, 4)
      api.nvim_buf_set_lines(2, 0, -1, true, { 'some text' })
      api.nvim_set_current_buf(2)
      screen:expect(
        [[
        ^some text           |
        {1:~                   }|*2
                            |
      ]],
        {
          [1] = { bold = true, foreground = Screen.colors.Blue1 },
        }
      )
    end)

    it('can change buftype before visiting', function()
      api.nvim_set_option_value('hidden', false, {})
      eq(2, api.nvim_create_buf(true, false))
      api.nvim_set_option_value('buftype', 'nofile', { buf = 2 })
      api.nvim_buf_set_lines(2, 0, -1, true, { 'test text' })
      command('split | buffer 2')
      eq(2, api.nvim_get_current_buf())
      -- if the buf_set_option("buftype") didn't work, this would error out.
      command('close')
      eq(1, api.nvim_get_current_buf())
    end)

    it('does not trigger BufEnter, BufWinEnter', function()
      command('let g:fired = v:false')
      command('au BufEnter,BufWinEnter * let g:fired = v:true')

      eq(2, api.nvim_create_buf(true, false))
      api.nvim_buf_set_lines(2, 0, -1, true, { 'test', 'text' })

      eq(false, eval('g:fired'))
    end)

    it('TextChanged and TextChangedI do not trigger without changes', function()
      local buf = api.nvim_create_buf(true, false)
      command([[let g:changed = '']])
      api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI' }, {
        buffer = buf,
        command = 'let g:changed ..= mode()',
      })
      api.nvim_set_current_buf(buf)
      feed('i')
      eq('', api.nvim_get_var('changed'))
    end)

    it('scratch-buffer', function()
      eq(2, api.nvim_create_buf(false, true))
      eq(3, api.nvim_create_buf(true, true))
      eq(4, api.nvim_create_buf(true, true))
      local scratch_bufs = { 2, 3, 4 }
      eq(
        '  1 %a   "[No Name]"                    line 1\n'
          .. '  3  h   "[Scratch]"                    line 0\n'
          .. '  4  h   "[Scratch]"                    line 0',
        exec_capture('ls')
      )
      -- current buffer didn't change
      eq(1, api.nvim_get_current_buf())

      local screen = Screen.new(20, 4)

      --
      -- Editing a scratch-buffer does NOT change its properties.
      --
      local edited_buf = 2
      api.nvim_buf_set_lines(edited_buf, 0, -1, true, { 'some text' })
      for _, b in ipairs(scratch_bufs) do
        eq('nofile', api.nvim_get_option_value('buftype', { buf = b }))
        eq('hide', api.nvim_get_option_value('bufhidden', { buf = b }))
        eq(false, api.nvim_get_option_value('swapfile', { buf = b }))
        eq(false, api.nvim_get_option_value('modeline', { buf = b }))
      end

      --
      -- Visiting a scratch-buffer DOES NOT change its properties.
      --
      api.nvim_set_current_buf(edited_buf)
      screen:expect([[
        ^some text           |
        {1:~                   }|*2
                            |
      ]])
      eq('nofile', api.nvim_get_option_value('buftype', { buf = edited_buf }))
      eq('hide', api.nvim_get_option_value('bufhidden', { buf = edited_buf }))
      eq(false, api.nvim_get_option_value('swapfile', { buf = edited_buf }))
      eq(false, api.nvim_get_option_value('modeline', { buf = edited_buf }))

      -- Scratch buffer can be wiped without error.
      command('bwipe')
      screen:expect([[
        ^                    |
        {1:~                   }|*2
                            |
      ]])
    end)

    it('does not cause heap-use-after-free on exit while setting options', function()
      command('au OptionSet * q')
      command('silent! call nvim_create_buf(0, 1)')
      -- nowadays this works because we don't execute any spurious autocmds at all #24824
      assert_alive()
    end)

    it('no memory leak when autocommands load the buffer immediately', function()
      exec([[
        autocmd BufNew * ++once call bufload(expand("<abuf>")->str2nr())
                             \| let loaded = bufloaded(expand("<abuf>")->str2nr())
      ]])
      api.nvim_create_buf(false, true)
      eq(1, eval('g:loaded'))
    end)

    it('creating scratch buffer where autocommands set &swapfile works', function()
      exec([[
        autocmd BufNew * ++once execute expand("<abuf>") "buffer"
                             \| file foobar
                             \| setlocal swapfile
      ]])
      local new_buf = api.nvim_create_buf(false, true)
      neq('', fn.swapname(new_buf))
    end)

    it('fires expected autocommands', function()
      exec([=[
        " Append the &buftype to check autocommands trigger *after* the buffer was configured to be
        " scratch, if applicable.
        autocmd BufNew * let fired += [["BufNew", expand("<abuf>")->str2nr(),
                                      \ getbufvar(expand("<abuf>")->str2nr(), "&buftype")]]
        autocmd BufAdd * let fired += [["BufAdd", expand("<abuf>")->str2nr(),
                                      \ getbufvar(expand("<abuf>")->str2nr(), "&buftype")]]

        " Don't want to see OptionSet; buffer options set from passing true for "scratch", etc.
        " should be configured invisibly, and before autocommands.
        autocmd OptionSet * let fired += [["OptionSet", expand("<amatch>")]]

        let fired = []
      ]=])
      local new_buf = api.nvim_create_buf(false, false)
      eq({ { 'BufNew', new_buf, '' } }, eval('g:fired'))

      command('let fired = []')
      new_buf = api.nvim_create_buf(false, true)
      eq({ { 'BufNew', new_buf, 'nofile' } }, eval('g:fired'))

      command('let fired = []')
      new_buf = api.nvim_create_buf(true, false)
      eq({ { 'BufNew', new_buf, '' }, { 'BufAdd', new_buf, '' } }, eval('g:fired'))

      command('let fired = []')
      new_buf = api.nvim_create_buf(true, true)
      eq({ { 'BufNew', new_buf, 'nofile' }, { 'BufAdd', new_buf, 'nofile' } }, eval('g:fired'))
    end)
  end)

  describe('nvim_get_runtime_file', function()
    it('can find files', function()
      eq({}, api.nvim_get_runtime_file('bork.borkbork', false))
      eq({}, api.nvim_get_runtime_file('bork.borkbork', true))
      eq(1, #api.nvim_get_runtime_file('autoload/msgpack.vim', false))
      eq(1, #api.nvim_get_runtime_file('autoload/msgpack.vim', true))
      local val = api.nvim_get_runtime_file('autoload/remote/*.vim', true)
      eq(2, #val)
      if endswith(val[1], 'define.vim') then
        ok(endswith(val[1], 'autoload/remote/define.vim'))
        ok(endswith(val[2], 'autoload/remote/host.vim'))
      else
        ok(endswith(val[1], 'autoload/remote/host.vim'))
        ok(endswith(val[2], 'autoload/remote/define.vim'))
      end
      val = api.nvim_get_runtime_file('autoload/remote/*.vim', false)
      eq(1, #val)
      ok(
        endswith(val[1], 'autoload/remote/define.vim')
          or endswith(val[1], 'autoload/remote/host.vim')
      )

      val = api.nvim_get_runtime_file('lua', true)
      eq(1, #val)
      ok(endswith(val[1], 'lua'))

      val = api.nvim_get_runtime_file('lua/vim', true)
      eq(1, #val)
      ok(endswith(val[1], 'lua/vim'))
    end)

    it('can find directories', function()
      local val = api.nvim_get_runtime_file('lua/', true)
      eq(1, #val)
      ok(endswith(val[1], 'lua/'))

      val = api.nvim_get_runtime_file('lua/vim/', true)
      eq(1, #val)
      ok(endswith(val[1], 'lua/vim/'))

      eq({}, api.nvim_get_runtime_file('foobarlang/', true))
    end)
    it('can handle bad patterns', function()
      skip(is_os('win'))

      eq('Vim:E220: Missing }.', pcall_err(api.nvim_get_runtime_file, '{', false))

      eq(
        'Vim(echo):E5555: API call: Vim:E220: Missing }.',
        pcall_err(command, "echo nvim_get_runtime_file('{', v:false)")
      )
    end)
    it('preserves order of runtimepath', function()
      local vimruntime = fn.getenv('VIMRUNTIME')
      local rtp = string.format('%s/syntax,%s/ftplugin', vimruntime, vimruntime)
      api.nvim_set_option_value('runtimepath', rtp, {})

      local val = api.nvim_get_runtime_file('vim.vim', true)
      eq(2, #val)
      eq(val[1], ('%s/syntax/vim.vim'):format(vimruntime))
      eq(val[2], ('%s/ftplugin/vim.vim'):format(vimruntime))
    end)

    it('finds files via an 8.3 filename path #25019', function()
      skip(not is_os('win'), 'N/A: 8.3 filenames are only available on Windows')
      fn.system(('fsutil 8dot3name set %s 0'):format(n.nvim_dir:sub(1, 2)))
      local path = 'Xtest_runtime_path'
      mkdir_p(('%s/subdir/lua'):format(path))
      write_file(('%s/subdir/lua/foo.lua'):format(path), '')
      finally(function()
        rmdir(path)
      end)
      local path_with_shortname = fn.system(('for %%I in ("%s") do @echo %%~sI'):format(path), '')
      path_with_shortname = vim.fs.normalize(vim.trim(path_with_shortname))
      eq('XTEST_~1', vim.fs.basename(path_with_shortname))
      exec_lua(('vim.opt.rtp:prepend("%s/*")'):format(path_with_shortname))
      local val = api.nvim_get_runtime_file('lua/foo.lua', true)
      eq(1, #val)
      eq(('%s/subdir/lua/foo.lua'):format(path_with_shortname), val[1])
    end)
  end)

  describe('nvim_get_all_options_info', function()
    it('should have key value pairs of option names', function()
      local options_info = api.nvim_get_all_options_info()
      neq(nil, options_info.listchars)
      neq(nil, options_info.tabstop)

      eq(api.nvim_get_option_info 'winhighlight', options_info.winhighlight)
    end)

    it('should not crash when echoed', function()
      api.nvim_exec2('echo nvim_get_all_options_info()', { output = true })
    end)
  end)

  describe('nvim_get_option_info', function()
    it('should error for unknown options', function()
      eq("Invalid option (not found): 'bogus'", pcall_err(api.nvim_get_option_info, 'bogus'))
    end)

    it('should return the same options for short and long name', function()
      eq(api.nvim_get_option_info 'winhl', api.nvim_get_option_info 'winhighlight')
    end)

    it('should have information about window options', function()
      eq({
        allows_duplicates = false,
        commalist = true,
        default = '',
        flaglist = false,
        global_local = false,
        last_set_chan = 0,
        last_set_linenr = 0,
        last_set_sid = 0,
        name = 'winhighlight',
        scope = 'win',
        shortname = 'winhl',
        type = 'string',
        was_set = false,
      }, api.nvim_get_option_info 'winhl')
    end)

    it('should have information about buffer options', function()
      eq({
        allows_duplicates = true,
        commalist = false,
        default = '',
        flaglist = false,
        global_local = false,
        last_set_chan = 0,
        last_set_linenr = 0,
        last_set_sid = 0,
        name = 'filetype',
        scope = 'buf',
        shortname = 'ft',
        type = 'string',
        was_set = false,
      }, api.nvim_get_option_info 'filetype')
    end)

    it('should have information about global options', function()
      -- precondition: the option was changed from its default
      -- in test setup.
      eq(false, api.nvim_get_option_value('showcmd', {}))

      eq({
        allows_duplicates = true,
        commalist = false,
        default = true,
        flaglist = false,
        global_local = false,
        last_set_chan = 0,
        last_set_linenr = 0,
        last_set_sid = -2,
        name = 'showcmd',
        scope = 'global',
        shortname = 'sc',
        type = 'boolean',
        was_set = true,
      }, api.nvim_get_option_info 'showcmd')

      api.nvim_set_option_value('showcmd', true, {})

      eq({
        allows_duplicates = true,
        commalist = false,
        default = true,
        flaglist = false,
        global_local = false,
        last_set_chan = 1,
        last_set_linenr = 0,
        last_set_sid = -9,
        name = 'showcmd',
        scope = 'global',
        shortname = 'sc',
        type = 'boolean',
        was_set = true,
      }, api.nvim_get_option_info 'showcmd')
    end)
  end)

  describe('nvim_get_option_info2', function()
    local fname
    local bufs
    local wins

    before_each(function()
      fname = tmpname()
      write_file(
        fname,
        [[
        setglobal dictionary=mydict " 1, global-local (buffer)
        setlocal  formatprg=myprg   " 2, global-local (buffer)
        setglobal equalprg=prg1     " 3, global-local (buffer)
        setlocal  equalprg=prg2     " 4, global-local (buffer)
        setglobal fillchars=stl:x   " 5, global-local (window)
        setlocal  listchars=eol:c   " 6, global-local (window)
        setglobal showbreak=aaa     " 7, global-local (window)
        setlocal  showbreak=bbb     " 8, global-local (window)
        setglobal completeopt=menu  " 9, global
      ]]
      )

      exec_lua 'vim.cmd.vsplit()'
      api.nvim_create_buf(false, false)

      bufs = api.nvim_list_bufs()
      wins = api.nvim_list_wins()

      api.nvim_win_set_buf(wins[1], bufs[1])
      api.nvim_win_set_buf(wins[2], bufs[2])

      api.nvim_set_current_win(wins[2])
      api.nvim_exec('source ' .. fname, false)

      api.nvim_set_current_win(wins[1])
    end)

    after_each(function()
      os.remove(fname)
    end)

    it('gets option info', function()
      eq(api.nvim_get_option_info('dictionary'), api.nvim_get_option_info2('dictionary', {})) -- buffer
      eq(api.nvim_get_option_info('fillchars'), api.nvim_get_option_info2('fillchars', {})) -- window
      eq(api.nvim_get_option_info('completeopt'), api.nvim_get_option_info2('completeopt', {})) -- global
      eq('tab', api.nvim_get_option_info2('cmdheight', {}).scope) -- tab #31140
    end)

    describe('last set', function()
      -- stylua: ignore
      local tests = {
        {desc="(buf option, global requested, global set) points to global",   linenr=1, sid=1, args={'dictionary', {scope='global'}}},
        {desc="(buf option, global requested, local set) is not set",          linenr=0, sid=0, args={'formatprg',  {scope='global'}}},
        {desc="(buf option, global requested, both set) points to global",     linenr=3, sid=1, args={'equalprg',   {scope='global'}}},
        {desc="(buf option, local requested, global set) is not set",          linenr=0, sid=0, args={'dictionary', {scope='local'}}},
        {desc="(buf option, local requested, local set) points to local",      linenr=2, sid=1, args={'formatprg',  {scope='local'}}},
        {desc="(buf option, local requested, both set) points to local",       linenr=4, sid=1, args={'equalprg',   {scope='local'}}},
        {desc="(buf option, fallback requested, global set) points to global", linenr=1, sid=1, args={'dictionary', {}}},
        {desc="(buf option, fallback requested, local set) points to local",   linenr=2, sid=1, args={'formatprg',  {}}},
        {desc="(buf option, fallback requested, both set) points to local",    linenr=4, sid=1, args={'equalprg',   {}}},
        {desc="(win option, global requested, global set) points to global",   linenr=5, sid=1, args={'fillchars', {scope='global'}}},
        {desc="(win option, global requested, local set) is not set",          linenr=0, sid=0, args={'listchars', {scope='global'}}},
        {desc="(win option, global requested, both set) points to global",     linenr=7, sid=1, args={'showbreak', {scope='global'}}},
        {desc="(win option, local requested, global set) is not set",          linenr=0, sid=0, args={'fillchars', {scope='local'}}},
        {desc="(win option, local requested, local set) points to local",      linenr=6, sid=1, args={'listchars', {scope='local'}}},
        {desc="(win option, local requested, both set) points to local",       linenr=8, sid=1, args={'showbreak', {scope='local'}}},
        {desc="(win option, fallback requested, global set) points to global", linenr=5, sid=1, args={'fillchars', {}}},
        {desc="(win option, fallback requested, local set) points to local",   linenr=6, sid=1, args={'listchars', {}}},
        {desc="(win option, fallback requested, both set) points to local",    linenr=8, sid=1, args={'showbreak', {}}},
        {desc="(global option, global requested) points to global",            linenr=9, sid=1, args={'completeopt', {scope='global'}}},
        {desc="(global option, local requested) is not set",                   linenr=0, sid=0, args={'completeopt', {scope='local'}}},
        {desc="(global option, fallback requested) points to global",          linenr=9, sid=1, args={'completeopt', {}}},
      }

      for _, test in pairs(tests) do
        it(test.desc, function()
          -- Switch to the target buffer/window so that curbuf/curwin are used.
          api.nvim_set_current_win(wins[2])
          local info = api.nvim_get_option_info2(unpack(test.args))
          eq(test.linenr, info.last_set_linenr)
          eq(test.sid, info.last_set_sid)
        end)
      end

      it('cross-buffer', function()
        local info = api.nvim_get_option_info2('formatprg', { buf = bufs[2] })
        eq(2, info.last_set_linenr)
        eq(1, info.last_set_sid)
      end)

      it('cross-window', function()
        local info = api.nvim_get_option_info2('listchars', { win = wins[2] })
        eq(6, info.last_set_linenr)
        eq(1, info.last_set_sid)
      end)
    end)
  end)

  describe('nvim_echo', function()
    local screen

    before_each(function()
      screen = Screen.new(40, 8)
      command('highlight Statement gui=bold guifg=Brown')
      command('highlight Special guifg=SlateBlue')
    end)

    it('validation', function()
      eq("Invalid 'chunk': expected Array, got String", pcall_err(api.nvim_echo, { 'msg' }, 1, {}))
      eq(
        'Invalid chunk: expected Array with 1 or 2 Strings',
        pcall_err(api.nvim_echo, { { '', '', '' } }, 1, {})
      )
      eq("Invalid 'hl_group': 'text highlight'", pcall_err(api.nvim_echo, { { '', false } }, 1, {}))
      eq("Invalid 'id': 4", pcall_err(api.nvim_echo, { { 'foo' } }, false, { id = 4 }))
      eq("Invalid 'id': 0", pcall_err(api.nvim_echo, { { 'foo' } }, false, { id = 0 }))
      eq("Invalid 'id': -1", pcall_err(api.nvim_echo, { { 'foo' } }, false, { id = -1 }))
      -- String ids are always allowed (user-defined).
      eq('my.msg.id', api.nvim_echo({ { 'foo' } }, false, { id = 'my.msg.id' }))
      local opts = { kind = 'progress', source = 'nvim', status = 'success' }
      eq("Invalid 'source': 'nvim'", pcall_err(api.nvim_echo, { { '' } }, 1, opts))
    end)

    it('should clear cmdline message before echo', function()
      feed(':call nvim_echo([["msg"]], v:false, {})<CR>')
      screen:expect {
        grid = [[
        ^                                        |
        {1:~                                       }|*6
        msg                                     |
      ]],
      }
    end)

    it('can show highlighted line', function()
      async_meths.nvim_echo(
        { { 'msg_a' }, { 'msg_b', 'Statement' }, { 'msg_c', 'Special' } },
        true,
        {}
      )
      screen:expect {
        grid = [[
        ^                                        |
        {1:~                                       }|*6
        msg_a{15:msg_b}{16:msg_c}                         |
      ]],
      }
      async_meths.nvim_echo({
        { 'msg_d' },
        { 'msg_e', api.nvim_get_hl_id_by_name('Statement') },
        { 'msg_f', api.nvim_get_hl_id_by_name('Special') },
      }, true, {})
      screen:expect {
        grid = [[
        ^                                        |
        {1:~                                       }|*6
        msg_d{15:msg_e}{16:msg_f}                         |
      ]],
      }
    end)

    it('can show highlighted multiline', function()
      async_meths.nvim_echo({ { 'msg_a\nmsg_a', 'Statement' }, { 'msg_b', 'Special' } }, true, {})
      screen:expect {
        grid = [[
                                                |
        {1:~                                       }|*3
        {3:                                        }|
        {15:msg_a}                                   |
        {15:msg_a}{16:msg_b}                              |
        {6:Press ENTER or type command to continue}^ |
      ]],
      }
    end)

    it('can save message history', function()
      command('set cmdheight=2') -- suppress Press ENTER
      api.nvim_echo({ { 'msg\nmsg' }, { 'msg' } }, true, {})
      -- A dry run of history:0 must leave saved messages intact.
      api.nvim_set_option_value('messagesopt', 'hit-enter,history:0', { dry_run = true })
      eq('msg\nmsgmsg', exec_capture('messages'))
    end)

    it('can disable saving message history', function()
      command('set cmdheight=2') -- suppress Press ENTER
      async_meths.nvim_echo({ { 'msg\nmsg' }, { 'msg' } }, false, {})
      eq('', exec_capture('messages'))
    end)

    it('can print error message', function()
      async_meths.nvim_echo({ { 'Error\nMessage' } }, false, { err = true })
      screen:expect([[
                                                |
        {1:~                                       }|*3
        {3:                                        }|
        {9:Error}                                   |
        {9:Message}                                 |
        {6:Press ENTER or type command to continue}^ |
      ]])
      feed(':messages<CR>')
      screen:expect([[
        ^                                        |
        {1:~                                       }|*6
                                                |
      ]])
      async_meths.nvim_echo({ { 'Error' }, { 'Message', 'Special' } }, false, { err = true })
      screen:expect([[
        ^                                        |
        {1:~                                       }|*6
        {9:Error}{16:Message}                            |
      ]])
    end)

    it('increments message ID', function()
      eq(1, api.nvim_echo({ { 'foo' } }, false, {}))
      eq(1, api.nvim_echo({ { 'foo' } }, false, { id = 1 })) -- User may pass existing id.
      eq(2, api.nvim_echo({ { 'foo' } }, false, {}))
    end)

    it('no use-after-free for custom kind with :messages #38289', function()
      exec_lua(function()
        vim.api.nvim_echo({ { 'a' } }, true, { kind = 'foo' })
        vim.o.guicursor = '' -- pending mode update go brrr
        vim.api.nvim__redraw({ flush = true }) -- ui_flush -> arena_mem_free go brrr
        vim.cmd.messages()
      end)
    end)
  end)

  describe('nvim_del_mark', function()
    it('works', function()
      local buf = api.nvim_create_buf(false, true)
      api.nvim_buf_set_lines(buf, -1, -1, true, { 'a', 'bit of', 'text' })
      eq(true, api.nvim_buf_set_mark(buf, 'F', 2, 2, {}))
      eq(true, api.nvim_del_mark('F'))
      eq({ 0, 0 }, api.nvim_buf_get_mark(buf, 'F'))
    end)
    it('validation', function()
      eq("Invalid mark name (must be file/uppercase): 'f'", pcall_err(api.nvim_del_mark, 'f'))
      eq("Invalid mark name (must be file/uppercase): '!'", pcall_err(api.nvim_del_mark, '!'))
      eq("Invalid mark name (must be a single char): 'fail'", pcall_err(api.nvim_del_mark, 'fail'))
    end)
  end)
  describe('nvim_get_mark', function()
    it('works', function()
      local buf = api.nvim_create_buf(false, true)
      api.nvim_buf_set_lines(buf, -1, -1, true, { 'a', 'bit of', 'text' })
      api.nvim_buf_set_mark(buf, 'F', 2, 2, {})
      api.nvim_buf_set_name(buf, 'mybuf')
      local mark = api.nvim_get_mark('F', {})
      -- Compare the path tail only
      matches('mybuf$', mark[4])
      eq({ 2, 2, buf, mark[4] }, mark)
    end)
    it('validation', function()
      eq("Invalid mark name (must be file/uppercase): 'f'", pcall_err(api.nvim_get_mark, 'f', {}))
      eq("Invalid mark name (must be file/uppercase): '!'", pcall_err(api.nvim_get_mark, '!', {}))
      eq(
        "Invalid mark name (must be a single char): 'fail'",
        pcall_err(api.nvim_get_mark, 'fail', {})
      )
    end)
    it('returns the expected when mark is not set', function()
      eq(true, api.nvim_del_mark('A'))
      eq({ 0, 0, 0, '' }, api.nvim_get_mark('A', {}))
    end)
    it('works with deleted buffers', function()
      local fname = tmpname()
      write_file(fname, 'a\nbit of\text')
      command('edit ' .. fname)
      local buf = api.nvim_get_current_buf()

      api.nvim_buf_set_mark(buf, 'F', 2, 2, {})
      command('new') -- Create new buf to avoid :bd failing
      command('bd! ' .. buf)
      os.remove(fname)

      local mark = api.nvim_get_mark('F', {})
      -- To avoid comparing relative vs absolute path
      local mfname = mark[4]
      local tail_patt = [[[\/][^\/]*$]]
      -- tail of paths should be equals
      eq(fname:match(tail_patt), mfname:match(tail_patt))
      eq({ 2, 2, buf, mark[4] }, mark)
    end)
  end)

  describe('nvim_eval_statusline', function()
    it('works', function()
      eq({
        str = '%StatusLineStringWithHighlights',
        width = 31,
      }, api.nvim_eval_statusline('%%StatusLineString%#WarningMsg#WithHighlights', {}))
    end)

    it('api-fast, uv_run(): no crash with %{vimscript}', function()
      exec([[
        function! F_breakcheck()
          return 'x'
        endfunction
        function! F_sleep()
          sleep 1m
          return 'y'
        endfunction
        function! F_getchar()
          return getchar(0)
        endfunction
      ]])
      uv.sleep(30) -- Ensure that line_breakcheck() polls.
      eq(
        { str = ('x'):rep(64), width = 64 },
        api.nvim_eval_statusline(('%{F_breakcheck()}'):rep(64), {})
      )
      eq({ str = 'y', width = 1 }, api.nvim_eval_statusline('%{F_sleep()}', {}))
      eq({ str = '0', width = 1 }, api.nvim_eval_statusline('%{F_getchar()}', {}))
    end)

    it('rejects invalid format characters', function()
      eq('E539: Illegal character <^>', pcall_err(api.nvim_eval_statusline, '%^', {}))
      eq('E539: Illegal character <}>', pcall_err(api.nvim_eval_statusline, '%{%}', {}))
    end)

    it('reports an invalid window once', function()
      -- find_window_by_handle() already sets the error, so a second
      -- api_set_error() here would allocate a message over that one and leak it.
      eq('Invalid window id: 23', pcall_err(api.nvim_eval_statusline, 'a', { winid = 23 }))
    end)

    it("doesn't exceed maxwidth", function()
      eq({
        str = 'Should be trun>',
        width = 15,
      }, api.nvim_eval_statusline('Should be truncated%<', { maxwidth = 15 }))
    end)

    it('does not take a zero item width literally', function()
      command('file some/dir/testfile.txt')
      eq({ str = 'abc', width = 3 }, api.nvim_eval_statusline('%.0(abc%)', {}))
      eq(api.nvim_eval_statusline('%.50f', {}), api.nvim_eval_statusline('%.0f', {}))
      eq(api.nvim_eval_statusline('%.50l', {}), api.nvim_eval_statusline('%.0l', {}))
    end)

    it('has correct default fillchar', function()
      local oldwin = api.nvim_get_current_win()
      command('set fillchars=stl:#,stlnc:$,wbr:%')
      command('new')
      eq({ str = 'a###b', width = 5 }, api.nvim_eval_statusline('a%=b', { maxwidth = 5 }))
      eq(
        { str = 'a$$$b', width = 5 },
        api.nvim_eval_statusline('a%=b', { winid = oldwin, maxwidth = 5 })
      )
      eq(
        { str = 'a%%%b', width = 5 },
        api.nvim_eval_statusline('a%=b', { use_winbar = true, maxwidth = 5 })
      )
      eq(
        { str = 'a   b', width = 5 },
        api.nvim_eval_statusline('a%=b', { use_tabline = true, maxwidth = 5 })
      )
      eq(
        { str = 'a   b', width = 5 },
        api.nvim_eval_statusline('a%=b', { use_statuscol_lnum = 1, maxwidth = 5 })
      )
    end)

    for fc, desc in pairs({
      ['~'] = 'supports ASCII fillchar',
      ['━'] = 'supports single-width multibyte fillchar',
      ['c̳'] = 'supports single-width fillchar with composing',
    }) do
      it(desc, function()
        eq(
          { str = 'a' .. fc:rep(3) .. 'b', width = 5 },
          api.nvim_eval_statusline('a%=b', { fillchar = fc, maxwidth = 5 })
        )
        eq(
          { str = 'a' .. fc:rep(3) .. 'b', width = 5 },
          api.nvim_eval_statusline('a%=b', { fillchar = fc, use_winbar = true, maxwidth = 5 })
        )
        eq(
          { str = 'a' .. fc:rep(3) .. 'b', width = 5 },
          api.nvim_eval_statusline('a%=b', { fillchar = fc, use_tabline = true, maxwidth = 5 })
        )
      end)
    end

    it('rejects control-character fillchar', function()
      eq(
        "Invalid 'fillchar': expected one single-width character",
        pcall_err(api.nvim_eval_statusline, '', { fillchar = '\031' })
      )
    end)

    it('rejects double-width fillchar', function()
      eq(
        "Invalid 'fillchar': expected one single-width character",
        pcall_err(api.nvim_eval_statusline, '', { fillchar = '哦' })
      )
    end)

    it('rejects multiple-character fillchar', function()
      eq(
        "Invalid 'fillchar': expected one single-width character",
        pcall_err(api.nvim_eval_statusline, '', { fillchar = 'aa' })
      )
    end)

    it('rejects empty string fillchar', function()
      eq(
        "Invalid 'fillchar': expected one single-width character",
        pcall_err(api.nvim_eval_statusline, '', { fillchar = '' })
      )
    end)

    it('rejects non-string fillchar', function()
      eq(
        "Invalid 'fillchar': expected String, got Integer",
        pcall_err(api.nvim_eval_statusline, '', { fillchar = 1 })
      )
    end)

    it('rejects invalid string', function()
      eq('E539: Illegal character <}>', pcall_err(api.nvim_eval_statusline, '%{%}', {}))
    end)

    it('supports various items', function()
      eq({ str = '0', width = 1 }, api.nvim_eval_statusline('%l', { maxwidth = 5 }))
      command('set readonly')
      eq({ str = '[RO]', width = 4 }, api.nvim_eval_statusline('%r', { maxwidth = 5 }))
      local screen = Screen.new(80, 24)
      command('set showcmd')
      feed('1234')
      screen:expect({ any = '1234' })
      eq({ str = '1234', width = 4 }, api.nvim_eval_statusline('%S', { maxwidth = 5 }))
      feed('56')
      screen:expect({ any = '123456' })
      eq({ str = '<3456', width = 5 }, api.nvim_eval_statusline('%S', { maxwidth = 5 }))
    end)

    it('does not include internal mapping keys in %S', function()
      command('set showcmd')
      command(
        [[nnoremap <F3> <Cmd>let g:showcmd_statusline = nvim_eval_statusline('AAA%SBBB', {}).str<CR>]]
      )
      exec_lua([[vim.api.nvim_feedkeys(vim.keycode('<F3>'), 'xt', false)]])
      eq('AAABBB', api.nvim_get_var('showcmd_statusline'))
      command('nunmap <F3>')

      exec_lua [[
        vim.g.showcmd_statusline = ''
        vim.keymap.set('n', '<F3>', function()
          vim.g.showcmd_statusline = vim.api.nvim_eval_statusline('AAA%SBBB', {}).str
        end)
        vim.api.nvim_feedkeys(vim.keycode('<F3>'), 'xt', false)
      ]]
      eq('AAABBB', api.nvim_get_var('showcmd_statusline'))
    end)

    describe('highlight parsing', function()
      it('works', function()
        eq(
          {
            str = 'TextWithWarningHighlightTextWithUserHighlight',
            width = 45,
            highlights = {
              { start = 0, group = 'WarningMsg', groups = { 'StatusLine', 'WarningMsg' } },
              { start = 24, group = 'User1', groups = { 'StatusLine', 'User1' } },
            },
          },
          api.nvim_eval_statusline(
            '%#WarningMsg#TextWithWarningHighlight%1*TextWithUserHighlight',
            { highlights = true }
          )
        )
      end)

      it('works with no highlight', function()
        eq({
          str = 'TextWithNoHighlight',
          width = 19,
          highlights = {
            { start = 0, group = 'StatusLine', groups = { 'StatusLine' } },
          },
        }, api.nvim_eval_statusline('TextWithNoHighlight', { highlights = true }))
      end)

      it('works with inactive statusline', function()
        command('split')
        eq(
          {
            str = 'TextWithNoHighlightTextWithWarningHighlight',
            width = 43,
            highlights = {
              { start = 0, group = 'StatusLineNC', groups = { 'StatusLineNC' } },
              { start = 19, group = 'WarningMsg', groups = { 'StatusLineNC', 'WarningMsg' } },
            },
          },
          api.nvim_eval_statusline(
            'TextWithNoHighlight%#WarningMsg#TextWithWarningHighlight',
            { winid = api.nvim_list_wins()[2], highlights = true }
          )
        )
      end)

      it('works with tabline', function()
        eq(
          {
            str = 'TextWithNoHighlightTextWithWarningHighlight',
            width = 43,
            highlights = {
              { start = 0, group = 'TabLineFill', groups = { 'TabLineFill' } },
              { start = 19, group = 'WarningMsg', groups = { 'TabLineFill', 'WarningMsg' } },
            },
          },
          api.nvim_eval_statusline(
            'TextWithNoHighlight%#WarningMsg#TextWithWarningHighlight',
            { use_tabline = true, highlights = true }
          )
        )
      end)

      it('works with winbar', function()
        eq(
          {
            str = 'TextWithNoHighlightTextWithWarningHighlight',
            width = 43,
            highlights = {
              { start = 0, group = 'WinBar', groups = { 'WinBar' } },
              { start = 19, group = 'WarningMsg', groups = { 'WinBar', 'WarningMsg' } },
            },
          },
          api.nvim_eval_statusline(
            'TextWithNoHighlight%#WarningMsg#TextWithWarningHighlight',
            { use_winbar = true, highlights = true }
          )
        )
      end)

      it('works with statuscolumn', function()
        exec([[
          let &stc='%C%s%=%l '
          " should not use "stl" from 'fillchars'
          set cul nu nuw=3 scl=yes:2 fdc=2 fillchars=stl:#
          call setline(1, repeat(['aaaaa'], 5))
          let g:ns = nvim_create_namespace('')
          call sign_define('a', {'text':'aa', 'texthl':'IncSearch', 'numhl':'Normal'})
          call sign_place(2, 1, 'a', bufnr(), {'lnum':4})
          call nvim_buf_set_extmark(0, g:ns, 3, 1, { 'sign_text':'bb', 'sign_hl_group':'ErrorMsg' })
          1,5fold | 1,5 fold | foldopen!
          norm 4G
        ]])
        eq({
          str = '││bbaa 4 ',
          width = 9,
          highlights = {
            { group = 'CursorLineFold', start = 0, groups = { 'CursorLineFold' } },
            { group = 'Normal', start = 6, groups = { 'Normal' } },
            { group = 'ErrorMsg', start = 6, groups = { 'CursorLineSign', 'ErrorMsg' } },
            { group = 'IncSearch', start = 8, groups = { 'CursorLineSign', 'IncSearch' } },
            { group = 'Normal', start = 10, groups = { 'Normal' } },
          },
        }, api.nvim_eval_statusline(
          '%C%s%=%l ',
          { use_statuscol_lnum = 4, highlights = true }
        ))
        eq(
          {
            str = '       3 ',
            width = 9,
            highlights = {
              { group = 'LineNr', start = 0, groups = { 'LineNr' } },
              { group = 'ErrorMsg', start = 8, groups = { 'LineNr', 'ErrorMsg' } },
            },
          },
          api.nvim_eval_statusline('%l%#ErrorMsg# ', { use_statuscol_lnum = 3, highlights = true })
        )
      end)

      it('no memory leak with click functions', function()
        api.nvim_eval_statusline('%@ClickFunc@StatusLineStringWithClickFunc%T', {})
        eq({
          str = 'StatusLineStringWithClickFunc',
          width = 29,
        }, api.nvim_eval_statusline('%@ClickFunc@StatusLineStringWithClickFunc%T', {}))
      end)
    end)
  end)

  describe('nvim_parse_cmd', function()
    local function eq_cmd(expected, actual)
      eq(
        mergedicts_copy({
          mods = {
            browse = false,
            confirm = false,
            emsg_silent = false,
            filter = {
              pattern = '',
              force = false,
            },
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

    it('works', function()
      eq_cmd({
        cmd = 'echo',
        args = { 'foo' },
        bang = false,
        addr = 'none',
        magic = {
          file = false,
          bar = false,
        },
        nargs = '*',
        nextcmd = '',
      }, api.nvim_parse_cmd('echo foo', {}))
    end)
    it('works with ranges', function()
      local maxcol = api.nvim_get_vvar('maxcol')
      eq_cmd({
        cmd = 'substitute',
        args = { '/math.random/math.max/' },
        bang = false,
        range = { 4, 6, 0, maxcol },
        addr = 'line',
        magic = {
          file = false,
          bar = false,
        },
        nargs = '*',
        nextcmd = '',
      }, api.nvim_parse_cmd('4,6s/math.random/math.max/', {}))
    end)
    it('works with marker charwise ranges', function()
      insert(('xxxxxxxxx\n'):rep(6))
      local buf = api.nvim_get_current_buf()
      api.nvim_buf_set_mark(buf, '<', 4, 5, {})
      api.nvim_buf_set_mark(buf, '>', 6, 9, {})
      eq({
        cmd = 'substitute',
        args = { '/math.random/math.max/' },
        bang = false,
        range = { 4, 6, 5, 9 },
        addr = 'char',
        magic = {
          file = false,
          bar = false,
        },
        nargs = '*',
        nextcmd = '',
        mods = {
          browse = false,
          confirm = false,
          emsg_silent = false,
          filter = {
            pattern = '',
            force = false,
          },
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
      }, api.nvim_parse_cmd('`<,`>s/math.random/math.max/', {}))
    end)
    it('works with explicit charwise ranges', function()
      eq({
        cmd = 'substitute',
        args = { '/math.random/math.max/' },
        bang = false,
        range = { 4, 6, 5, 9 },
        addr = 'char',
        magic = {
          file = false,
          bar = false,
        },
        nargs = '*',
        nextcmd = '',
        mods = {
          browse = false,
          confirm = false,
          emsg_silent = false,
          filter = {
            pattern = '',
            force = false,
          },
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
      }, api.nvim_parse_cmd('4.5,6.9s/math.random/math.max/', {}))
    end)
    it('works with explicit charwise ranges', function()
      eq({
        cmd = 'delete',
        args = {},
        bang = false,
        range = { 4, 8, 5, 9 },
        count = 8,
        addr = 'char',
        magic = {
          file = false,
          bar = true,
        },
        nargs = '0',
        nextcmd = '',
        reg = '',
        mods = {
          browse = false,
          confirm = false,
          emsg_silent = false,
          filter = {
            pattern = '',
            force = false,
          },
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
      }, api.nvim_parse_cmd('4.5,8.9delete', {}))
    end)
    -- oldtest: Test_gN_then_gn()
    it('test gN then gn', function()
      insert('this list is a list with a list of a last.')
      feed('/l.st<CR>')
      feed('$gNgN:<CR>')
      local buf = api.nvim_get_current_buf()
      eq({ 1, 27 }, api.nvim_buf_get_mark(buf, '<'))
      eq({ 1, 40 }, api.nvim_buf_get_mark(buf, '>'))
      clear()
      insert('this list is a list with a list of a last.')
      feed('/l.st<CR>')
      feed('$gNgNgnx')
      eq('last', fn.getreg('@'))
      clear()
      insert('this list is a list with a lust of a last.')
      feed('/l.st<CR>')
      feed('$gNgNgNgnx')
      eq('lust of a last', fn.getreg('@'))
    end)

    -- oldtest: Test_shell_filter_buffer_with_nul_bytes()
    it('test shell filter buffer with NUL bytes', function()
      -- " \n is a NUL byte
      insert([[
        aaa\nbbb\nccc\nddd\neee
        fff\nggg\nhhh\niii\njjj]])
      command('%!cat')
      eq({
        'aaa\\nbbb\\nccc\\nddd\\neee',
        'fff\\nggg\\nhhh\\niii\\njjj',
      }, fn.getline(1, '$'))
    end)

    it('works with count', function()
      eq_cmd({
        cmd = 'buffer',
        args = {},
        bang = false,
        range = { 1 },
        count = 1,
        addr = 'buf',
        magic = {
          file = false,
          bar = true,
        },
        nargs = '*',
        nextcmd = '',
      }, api.nvim_parse_cmd('buffer 1', {}))
    end)
    it('works with register', function()
      eq_cmd({
        cmd = 'put',
        args = {},
        bang = false,
        reg = '+',
        addr = 'line',
        magic = {
          file = false,
          bar = true,
        },
        nargs = '0',
        nextcmd = '',
      }, api.nvim_parse_cmd('put +', {}))
      eq_cmd({
        cmd = 'put',
        args = {},
        bang = false,
        reg = '',
        addr = 'line',
        magic = {
          file = false,
          bar = true,
        },
        nargs = '0',
        nextcmd = '',
      }, api.nvim_parse_cmd('put', {}))
    end)
    it('works with range, count and register', function()
      local maxcol = api.nvim_get_vvar('maxcol')
      eq_cmd({
        cmd = 'delete',
        args = {},
        bang = false,
        range = { 3, 7, 0, maxcol },
        count = 7,
        reg = '*',
        addr = 'line',
        magic = {
          file = false,
          bar = true,
        },
        nargs = '0',
        nextcmd = '',
      }, api.nvim_parse_cmd('1,3delete * 5', {}))
    end)
    it('works with bang', function()
      eq_cmd({
        cmd = 'write',
        args = {},
        bang = true,
        addr = 'line',
        magic = {
          file = true,
          bar = true,
        },
        nargs = '?',
        nextcmd = '',
      }, api.nvim_parse_cmd('w!', {}))
    end)
    it('works with modifiers', function()
      eq_cmd(
        {
          cmd = 'split',
          args = { 'foo.txt' },
          bang = false,
          addr = '?',
          magic = {
            file = true,
            bar = true,
          },
          nargs = '?',
          nextcmd = '',
          mods = {
            emsg_silent = true,
            filter = {
              pattern = 'foo',
            },
            horizontal = true,
            silent = true,
            split = 'topleft',
            tab = 1,
            verbose = 15,
          },
        },
        api.nvim_parse_cmd(
          '15verbose silent! horizontal topleft tab filter /foo/ split foo.txt',
          {}
        )
      )
      eq_cmd(
        {
          cmd = 'split',
          args = { 'foo.txt' },
          bang = false,
          addr = '?',
          magic = {
            file = true,
            bar = true,
          },
          nargs = '?',
          nextcmd = '',
          mods = {
            confirm = true,
            filter = {
              pattern = 'foo',
              force = true,
            },
            split = 'botright',
            tab = 0,
            unsilent = true,
            verbose = 0,
          },
        },
        api.nvim_parse_cmd(
          '0verbose unsilent botright 0tab confirm filter! /foo/ split foo.txt',
          {}
        )
      )
    end)
    it('works with user commands', function()
      command('command -bang -nargs=+ -range -addr=lines MyCommand echo foo')
      local maxcol = api.nvim_get_vvar('maxcol')
      eq_cmd({
        cmd = 'MyCommand',
        args = { 'test', 'it' },
        bang = true,
        range = { 4, 6, 0, maxcol },
        addr = 'line',
        magic = {
          file = false,
          bar = false,
        },
        nargs = '+',
        nextcmd = '',
      }, api.nvim_parse_cmd('4,6MyCommand! test it', {}))
    end)
    it('sets nextcmd for bar-separated commands', function()
      eq_cmd({
        cmd = 'argadd',
        args = { 'a.txt' },
        bang = false,
        addr = 'arg',
        magic = {
          file = true,
          bar = true,
        },
        nargs = '*',
        nextcmd = 'argadd b.txt',
      }, api.nvim_parse_cmd('argadd a.txt | argadd b.txt', {}))
    end)
    it('sets nextcmd after expr-arg commands #36029', function()
      local result = api.nvim_parse_cmd('exe "ls"|edit foo', {})
      eq({ '"ls"' }, result.args)
      eq('execute', result.cmd)
      eq('edit foo', result.nextcmd)
    end)
    it('parses expr-arg commands with invalid expr #38689', function()
      for _, arg in ipairs({ '&', '[', '{', '"', "'" }) do
        local result = api.nvim_parse_cmd('echo ' .. arg, {})
        eq({ arg }, result.args)
        eq('echo', result.cmd)
        eq('', result.nextcmd)
      end
      -- v:errmsg shouldn't be set
      eq('', api.nvim_get_vvar('errmsg'))
    end)
    it('parses :map commands with space in RHS', function()
      eq_cmd({
        addr = 'none',
        args = { 'a', 'b  c' },
        bang = false,
        cmd = 'map',
        magic = {
          bar = true,
          file = false,
        },
        nargs = '*',
        nextcmd = '',
      }, api.nvim_parse_cmd('map a b  c', {}))
    end)
    it('works for nargs=1', function()
      command('command -nargs=1 MyCommand echo <q-args>')
      eq_cmd({
        cmd = 'MyCommand',
        args = { 'test it' },
        bang = false,
        addr = 'none',
        magic = {
          file = false,
          bar = false,
        },
        nargs = '1',
        nextcmd = '',
      }, api.nvim_parse_cmd('MyCommand test it', {}))
    end)
    it('validates command', function()
      eq('Parsing command-line', pcall_err(api.nvim_parse_cmd, '', {}))
      eq('Parsing command-line', pcall_err(api.nvim_parse_cmd, '" foo', {}))
      eq(
        'Parsing command-line: E492: Not an editor command: Fubar',
        pcall_err(api.nvim_parse_cmd, 'Fubar', {})
      )
      command('command! Fubar echo foo')
      eq('Parsing command-line: E477: No ! allowed', pcall_err(api.nvim_parse_cmd, 'Fubar!', {}))
      eq(
        'Parsing command-line: E481: No range allowed',
        pcall_err(api.nvim_parse_cmd, '4,6Fubar', {})
      )
      command('command! Foobar echo foo')
      eq(
        'Parsing command-line: E464: Ambiguous use of user-defined command',
        pcall_err(api.nvim_parse_cmd, 'F', {})
      )
      eq('Parsing command-line: E16: Invalid range', pcall_err(api.nvim_parse_cmd, "'btab", {}))
      eq('Parsing command-line: E16: Invalid range', pcall_err(api.nvim_parse_cmd, '99tab sp', {}))
    end)
    it('does not interfere with printing line in Ex mode #19400', function()
      local screen = Screen.new(60, 12)
      insert([[
        foo
        bar]])
      feed('1q:1')
      screen:expect({ any = vim.pesc('{1::}1^') })
      eq('Parsing command-line', pcall_err(api.nvim_parse_cmd, '', {}))
      -- Executing the line still auto-prints it.
      feed('<CR>')
      screen:expect({ any = vim.pesc('" foo') })
    end)
    it('does not move cursor or change search history/pattern #19878 #19890', function()
      api.nvim_buf_set_lines(0, 0, -1, true, { 'foo', 'bar', 'foo', 'bar' })
      eq({ 1, 0 }, api.nvim_win_get_cursor(0))
      eq('', fn.getreg('/'))
      eq('', fn.histget('search'))
      feed(':') -- call the API in cmdline mode to test whether it changes search history
      eq_cmd({
        cmd = 'normal',
        args = { 'x' },
        bang = true,
        range = { 3, 4, 0, 2147483647 },
        addr = 'line',
        magic = {
          file = false,
          bar = false,
        },
        nargs = '+',
        nextcmd = '',
      }, api.nvim_parse_cmd('+2;/bar/normal! x', {}))
      eq({ 1, 0 }, api.nvim_win_get_cursor(0))
      eq('', fn.getreg('/'))
      eq('', fn.histget('search'))
    end)
    it('result can be used directly by nvim_cmd #20051', function()
      eq('foo', api.nvim_cmd(api.nvim_parse_cmd('echo "foo"', {}), { output = true }))
      api.nvim_cmd(api.nvim_parse_cmd('set cursorline', {}), {})
      eq(true, api.nvim_get_option_value('cursorline', {}))
      -- Roundtrip on :bdelete which does not accept "range". #33394
      api.nvim_cmd(api.nvim_parse_cmd('bdelete', {}), {})
    end)
    it('no side-effects (error messages) in pcall() #20339', function()
      eq(
        { false, 'Parsing command-line: E16: Invalid range' },
        exec_lua([=[return {pcall(vim.api.nvim_parse_cmd, "'<,'>n", {})}]=])
      )
      eq('', eval('v:errmsg'))
    end)
    it('does not include count field when no count provided for builtin commands', function()
      local result = api.nvim_parse_cmd('copen', {})
      eq(nil, result.count)
      api.nvim_cmd(result, {})
      eq(10, api.nvim_win_get_height(0))
      result = api.nvim_parse_cmd('copen 5', {})
      eq(5, result.count)
    end)
    it('parses range-only cmdline (:1)', function()
      insert [[
        line1
        line2
        line3
        line4
      ]]
      api.nvim_win_set_cursor(0, { 4, 4 })
      local res = api.nvim_parse_cmd('1', {})
      eq_cmd({
        addr = 'line',
        args = {},
        bang = false,
        cmd = '',
        magic = {
          bar = false,
          file = false,
        },
        nargs = '0',
        nextcmd = '',
        range = { 1 },
      }, res)
      api.nvim_cmd(res, {})
      eq(1, api.nvim_win_get_cursor(0)[1])
      feed('VG:')
      n.poke_eventloop()
      res = api.nvim_parse_cmd("'<,'>", {})
      eq({ 1, 5, 0, 0 }, res.range)
    end)
    it('parses modifier-only cmdline (:aboveleft)', function()
      local res = api.nvim_parse_cmd('aboveleft', {})
      eq('', res.cmd)
      eq('aboveleft', res.mods.split)
      eq('none', res.addr)
    end)
  end)

  describe('nvim_cmd', function()
    it('works', function()
      api.nvim_cmd({ cmd = 'set', args = { 'cursorline' } }, {})
      eq(true, api.nvim_get_option_value('cursorline', {}))
    end)

    it('validation', function()
      eq("Invalid 'cmd': expected non-empty String", pcall_err(api.nvim_cmd, { cmd = '' }, {}))
      eq("Invalid 'cmd': expected String, got Array", pcall_err(api.nvim_cmd, { cmd = {} }, {}))
      eq(
        "Invalid 'args': expected Array, got Boolean",
        pcall_err(api.nvim_cmd, { cmd = 'set', args = true }, {})
      )
      eq(
        'Invalid command arg: expected non-whitespace',
        pcall_err(api.nvim_cmd, { cmd = 'set', args = { '  ' } }, {})
      )
      eq(
        'Invalid command arg: expected valid type, got Array',
        pcall_err(api.nvim_cmd, { cmd = 'set', args = { {} } }, {})
      )
      eq('Wrong number of arguments', pcall_err(api.nvim_cmd, { cmd = 'aboveleft', args = {} }, {}))
      eq(
        'Command cannot accept bang: print',
        pcall_err(api.nvim_cmd, { cmd = 'print', args = {}, bang = true }, {})
      )

      eq(
        'Command cannot accept range: set',
        pcall_err(api.nvim_cmd, { cmd = 'set', args = {}, range = { 1 } }, {})
      )
      eq(
        "Invalid 'range': expected Array, got Boolean",
        pcall_err(api.nvim_cmd, { cmd = 'print', args = {}, range = true }, {})
      )
      eq(
        "Invalid 'range': expected 0, 1, 2, or 4 elements",
        pcall_err(api.nvim_cmd, { cmd = 'print', args = {}, range = { 1, 2, 3 } }, {})
      )
      eq(
        "Invalid 'range': expected 0, 1, 2, or 4 elements",
        pcall_err(api.nvim_cmd, { cmd = 'print', args = {}, range = { 1, 2, 3, 4, 5 } }, {})
      )
      eq(
        'Invalid range element: expected non-negative Integer',
        pcall_err(api.nvim_cmd, { cmd = 'print', args = {}, range = { -1 } }, {})
      )
      eq(
        "Invalid 'range'",
        pcall_err(api.nvim_cmd, { cmd = 'print', args = {}, range = { 99 } }, {})
      )
      -- Not ":1x" (:xit).
      eq(
        'Wrong number of arguments',
        pcall_err(api.nvim_cmd, { cmd = '', range = { 1 }, args = { 'x' } }, {})
      )

      eq(
        'Command cannot accept count: set',
        pcall_err(api.nvim_cmd, { cmd = 'set', args = {}, count = 1 }, {})
      )
      eq(
        "Invalid 'count': expected Integer, got Boolean",
        pcall_err(api.nvim_cmd, { cmd = 'print', args = {}, count = true }, {})
      )
      eq(
        "Invalid 'count': expected non-negative Integer",
        pcall_err(api.nvim_cmd, { cmd = 'print', args = {}, count = -1 }, {})
      )

      eq(
        'Command cannot accept register: set',
        pcall_err(api.nvim_cmd, { cmd = 'set', args = {}, reg = 'x' }, {})
      )
      eq(
        'Cannot use register "=',
        pcall_err(api.nvim_cmd, { cmd = 'put', args = {}, reg = '=' }, {})
      )
      eq(
        "Invalid 'reg': expected single character, got xx",
        pcall_err(api.nvim_cmd, { cmd = 'put', args = {}, reg = 'xx' }, {})
      )

      -- #20681
      eq('Invalid command: "win_getid"', pcall_err(api.nvim_cmd, { cmd = 'win_getid' }, {}))
      eq('Invalid command: "echo "hi""', pcall_err(api.nvim_cmd, { cmd = 'echo "hi"' }, {}))
      matches('Invalid command: "win_getid"$', pcall_err(exec_lua, [[return vim.cmd.win_getid{}]]))

      -- Lua call allows empty {} for dict item.
      eq('', exec_lua([[return vim.cmd{ cmd = "set", args = {}, magic = {} }]]))
      eq('', exec_lua([[return vim.cmd{ cmd = "set", args = {}, mods = {} }]]))
      eq('', api.nvim_cmd({ cmd = 'set', args = {}, magic = {} }, {}))

      -- Lua call does not allow non-empty list-like {} for dict item.
      matches(
        "Invalid 'magic': Expected Dict%-like Lua table$",
        pcall_err(exec_lua, [[return vim.cmd{ cmd = "set", args = {}, magic = { 'a' } }]])
      )
      matches(
        "Invalid key: 'bogus'$",
        pcall_err(exec_lua, [[return vim.cmd{ cmd = "set", args = {}, magic = { bogus = true } }]])
      )
      matches(
        "Invalid key: 'bogus'$",
        pcall_err(exec_lua, [[return vim.cmd{ cmd = "set", args = {}, mods = { bogus = true } }]])
      )
    end)

    it('captures output', function()
      eq('foo', api.nvim_cmd({ cmd = 'echo', args = { '"foo"' } }, { output = true }))
      -- Returns output in cmdline mode #35321
      feed(':')
      eq('foo', api.nvim_cmd({ cmd = 'echo', args = { '"foo"' } }, { output = true }))
    end)

    it('sets correct script context', function()
      api.nvim_cmd({ cmd = 'set', args = { 'cursorline' } }, {})
      local str = exec_capture([[verbose set cursorline?]])
      neq(nil, str:find('cursorline\n\tLast set from API client %(channel id %d+%)'))
    end)

    it('works with range', function()
      insert [[
        line1
        line2
        line3
        line4
        you didn't expect this
        line5
        line6
      ]]
      api.nvim_cmd({ cmd = 'del', range = { 2, 4 } }, {})
      expect [[
        line1
        you didn't expect this
        line5
        line6
      ]]
    end)

    it('works with |substitute| and charwise range', function()
      insert [[
        line1
        line2
        line3text that is
        selected by charwise range
        selection line5
        line6
      ]]
      api.nvim_cmd({
        cmd = 'substitute',
        addr = 'char',
        args = { '/.*/foo/' },
        range = { 3, 5, 5, 9 },
      }, {})
      expect [[
        line1
        line2
        line3foo
        foo
        fooline5
        line6
      ]]
    end)

    it('works with |global| and charwise range', function()
      insert [[
        line1
        line2
        line3text that is
        selected by charwise range
        selection line5
        line6
      ]]
      command('3.5,5.9g/.*/delete')
      expect [[
        line1
        line2
        line3line5
        line6
      ]]
      clear()
      insert [[
        line1
        line2
        line3text that is
        selected by charwise range
        selection line5
        line6
      ]]
      api.nvim_cmd({
        cmd = 'global',
        addr = 'char',
        args = { '/.*/delete' },
        range = { 3, 5, 5, 9 },
      }, {})
      expect [[
        line1
        line2
        line3line5
        line6
      ]]
    end)

    it('works with |delete| and charwise range', function()
      insert [[
        line1
        line2
        line3text that is
        selected by charwise range
        selection line5
        line6
      ]]
      api.nvim_cmd({
        cmd = 'delete',
        addr = 'char',
        range = { 3, 5, 5, 9 },
      }, {})
      expect [[
        line1
        line2
        line3line5
        line6
      ]]
      clear()
      insert [[
        line1
        line2
        line3text that is
        selected by charwise range
        selection line5
        line6
      ]]
      api.nvim_cmd({
        cmd = 'delete',
        addr = 'char',
        range = { 3, 5, 0, 0 },
      }, {})
      expect [[
        line1
        line2
        election line5
        line6
      ]]
    end)

    it('works with charwise range before |delete| command', function()
      insert [[
        line1
        line2
        line3text that is
        selected by charwise range
        selection line5
        line6
      ]]
      api.nvim_input([[:3.5,5.9delete<CR>]])
      expect [[
        line1
        line2
        line3line5
        line6
      ]]
    end)

    -- TODO(616b2f): document different expected addresses ranges
    -- 3.5,0.0 -> single position e.g. cursor position (currently abandoned)
    -- 3.5,3.5 -> smallest possible range both ends always inclusive
    it('works with charwise range before |read| command with filter', function()
      insert [[
        line1
        line2
        line3
        line4
        line5
        line6
      ]]
      if is_os('win') then
        api.nvim_input(':3.5read !pwsh -Command "Write-Host \'abc\'"<CR>')
      else
        api.nvim_input(':3.5read !printf "abc\\n"<CR>')
      end
      expect [[
        line1
        line2
        line3abc

        line4
        line5
        line6
      ]]
      clear()
      insert [[
        line1
        line2
        line3
        line4
        line5
        line6
      ]]
      if is_os('win') then
        api.nvim_input([[:3.5read !pwsh -Command "Write-Host -NoNewline 'abc'"<CR>]])
      else
        api.nvim_input([[:3.5read !printf "abc"<CR>]])
      end
      expect [[
        line1
        line2
        line3abc
        line4
        line5
        line6
      ]]
      clear()
      insert [[
        line1
        line2
        line3
        line4
        line5
        line6
      ]]
      if is_os('win') then
        api.nvim_input([[:3.0read !pwsh -Command "Write-Host -NoNewline 'abc'"<CR>]])
      else
        api.nvim_input([[:3.0read !printf "abc"<CR>]])
      end
      expect [[
        line1
        line2
        abcline3
        line4
        line5
        line6
      ]]
      clear()
      insert [[
        line1
        line2
        line3
        line4
        line5
        line6
      ]]
      if is_os('win') then
        api.nvim_input(
          [[:3.2read !pwsh -Command "Write-Host 'abc'; Write-Host -NoNewline 'abc'"<CR>]]
        )
      else
        api.nvim_input([[:3.2read !printf 'abc\nabc'<CR>]])
      end
      expect [[
        line1
        line2
        liabc
        abcne3
        line4
        line5
        line6
      ]]
    end)

    it('works with charwise range before |read| command reading from file', function()
      local filename = tmpname()
      local f = io.open(filename, 'w')
      f:write('abc\ndef\n')
      f:close()
      insert [[
        line1
        line2
        line3
        line4
        line5
        line6
      ]]
      command('3.2read ' .. filename)
      expect [[
        line1
        line2
        liabc
        defne3
        line4
        line5
        line6
      ]]
      os.remove(filename)
    end)

    it('works with charwise range before |write| command writing to file', function()
      local filename = tmpname()
      insert [[
        line1
        line2
        line3
        line4
        line5
        line6
      ]]
      command('3.2,5.3write! ' .. filename)
      local f = assert(io.open(filename, 'r'))
      local content = f:read('*a')
      f:close()
      os.remove(filename)
      local ff = api.nvim_get_option_value('fileformat', {})
      local eol = (ff == 'dos') and '\r\n' or '\n'
      eq('ne3' .. eol .. 'line4' .. eol .. 'line' .. eol, content)
    end)

    it('works with charwise range before |append| command (inline)', function()
      insert [[
        line1
        line2
        line3
        line4
        line5
        line6
      ]]
      command('3.2append|foo')
      expect [[
        line1
        line2
        linfooe3
        line4
        line5
        line6
      ]]
    end)

    it('works with charwise range before |append| command (multiline)', function()
      insert [[
        line1
        line2
        line3
        line4
        line5
        line6
      ]]
      feed(':3.2append<CR>foo<CR>bar<CR>.<CR>')
      expect [[
        line1
        line2
        linfoo
        bare3
        line4
        line5
        line6
      ]]
    end)

    it('works with charwise range before |insert| command (inline)', function()
      insert [[
        line1
        line2
        line3
        line4
        line5
        line6
      ]]
      command('3.2insert|foo')
      expect [[
        line1
        line2
        lifoone3
        line4
        line5
        line6
      ]]
    end)

    it('works with charwise range before |insert| command (multiline)', function()
      insert [[
        line1
        line2
        line3
        line4
        line5
        line6
      ]]
      feed(':3.2insert<CR>foo<CR>bar<CR>.<CR>')
      expect [[
        line1
        line2
        lifoo
        barne3
        line4
        line5
        line6
      ]]
    end)

    it('works with charwise range before |change| command (multiline)', function()
      insert [[
        line1
        line2
        line3
        line4
        line5
        line6
      ]]
      feed(':3.2,5.3change<CR>foo<CR>bar<CR>.<CR>')
      expect [[
        line1
        line2
        lifoo
        bar5
        line6
      ]]
    end)

    it('works with charwise range at the end of line for |insert| command', function()
      insert [[
        line1
        line2
        line3
        line4
        line5
        line6
      ]]
      command('3.5insert|foo')
      expect [[
        line1
        line2
        line3foo
        line4
        line5
        line6
      ]]
    end)

    it('works with charwise range at the end of line for |append| command', function()
      insert [[
        line1
        line2
        line3
        line4
        line5
        line6
      ]]
      command('3.4append|foo')
      expect [[
        line1
        line2
        line3foo
        line4
        line5
        line6
      ]]
    end)

    it(
      'works with charwise range beyond the end of line for |append| command (falls back to linewise)',
      function()
        insert [[
        line1
        line2
        line3
        line4
        line5
        line6
      ]]
        command('3.5append|foo')
        expect [[
        line1
        line2
        line3
        foo
        line4
        line5
        line6
      ]]
      end
    )

    it('works with charwise range at the end of line for |read| command', function()
      insert [[
        line1
        line2
        line3
        line4
        line5
        line6
      ]]
      local filename = 'Xtest_charwise_read_eol'
      local f = io.open(filename, 'w')
      f:write('foo\nbar\n')
      f:close()
      command('3.5read ' .. filename)
      os.remove(filename)
      expect [[
        line1
        line2
        line3foo
        bar
        line4
        line5
        line6
      ]]
    end)

    it('works with charwise range before |copy| command', function()
      insert [[
        line1
        line2
        line3
        line4
        line5
        line6
      ]]
      command('3.2,5.3copy 1.3')
      expect [[
        linne3
        line4
        linee1
        line2
        line3
        line4
        line5
        line6
      ]]
    end)

    it('works with charwise range before |move| command', function()
      insert [[
        line1
        line2
        line3
        line4
        line5
        line6
      ]]
      command('3.2,5.3move 1.3')
      expect [[
        linne3
        line4
        linee1
        line2
        li5
        line6
      ]]
    end)

    it('works with charwise range before |put| and |iput| command', function()
      insert [[
        line1
        line2
        line3
      ]]
      fn.setreg('a', 'xyz')
      command('2.2put a')
      expect [[
        line1
        linxyze2
        line3
      ]]
      command('undo')
      command('2.2put! a')
      expect [[
        line1
        lixyzne2
        line3
      ]]
      command('undo')
      command('2.2iput a')
      expect [[
        line1
        linxyze2
        line3
      ]]
      command('undo')
      command('2.2iput! a')
      expect [[
        line1
        lixyzne2
        line3
      ]]
    end)

    it('works with charwise range before |center| and |right| command', function()
      insert [[PREFIX hello SUFFIX]]
      command('1.7,1.11center 15')
      expect [[PREFIX      hello SUFFIX]]

      command('1.7,1.18right 15')
      expect [[PREFIX         hello SUFFIX]]
    end)

    it('works with charwise range before |sort| command', function()
      insert [[
        PREFIX 999 SUFFIX
        PREFIX 111 SUFFIX
        PREFIX 555 SUFFIX
      ]]
      command('1.7,3.9sort n')
      expect [[
        PREFIX 111 SUFFIX
        PREFIX 555 SUFFIX
        PREFIX 999 SUFFIX
      ]]
    end)

    it('works with charwise range before |retab| command', function()
      insert [[
        line1    foo    bar    baz
        line2    abc    def    ghi]]
      api.nvim_set_option_value('expandtab', false, {})
      api.nvim_set_option_value('tabstop', 4, {})
      command('1.0,2.17retab!')
      eq(
        { 'line1\t foo\tbar    baz', 'line2\t abc\tdef    ghi' },
        api.nvim_buf_get_lines(0, 0, -1, false)
      )
    end)

    it('works with charwise shift right and left (> and <)', function()
      insert [[PREFIX hello SUFFIX]]
      api.nvim_win_set_cursor(0, { 1, 7 })
      api.nvim_set_option_value('shiftwidth', 4, {})
      command('normal! v4l>')
      expect [[PREFIX     hello SUFFIX]]

      api.nvim_win_set_cursor(0, { 1, 7 })
      command('normal! v8l<')
      expect [[PREFIX hello SUFFIX]]
    end)

    it('works with charwise range before |uniq| command', function()
      insert [[
        PREFIX 111 SUFFIX
        PREFIX 111 OTHER
        PREFIX 222 SUFFIX
      ]]
      command('1.7,3.9uniq')
      expect [[
        PREFIX 111 SUFFIX
        PREFIX 222 SUFFIX
      ]]
    end)

    it('works with charwise range before |:=| command', function()
      insert [[hello world]]
      local res = api.nvim_exec2('1.7=', { output = true })
      eq('1.7', res.output)
    end)

    it('works with charwise range before |join| command', function()
      insert [[
        START foo
          bar END
      ]]
      command('1.6,2.4join')
      expect [[
        START foo bar END
      ]]
    end)

    it('works with charwise range before |join!| command', function()
      insert [[
        START foo
          bar END
      ]]
      command('1.6,2.4join!')
      expect [[
        START foo  bar END
      ]]
    end)

    it('works with multiline charwise range before |join| command', function()
      insert [[
        line 1
        line 2
          line 3 END
      ]]
      command('1.2,3.7join')
      expect [[
        line 1 line 2 line 3 END
      ]]
    end)

    it('works with charwise range before |luado| command', function()
      insert [[PREFIX hello SUFFIX]]
      command('1.7,1.11luado return line:upper()')
      expect [[PREFIX HELLO SUFFIX]]
    end)

    it('preserves col1 with mixed charwise/linewise range', function()
      insert [[
        abcdefgh
        12345678
        zzzzzzzz
      ]]
      command('1.5,2d')
      expect [[
        abcde
        zzzzzzzz
      ]]
    end)

    it('respects charwise stopcol in |:substitute| with /g, col 0, and re=1', function()
      insert [[xxaaxaxaa]]
      command('1.2,1.6s/a/X/g')
      expect [[xxXXxXxaa]]

      api.nvim_buf_set_lines(0, 0, -1, false, { 'abca' })
      command('1.0,1.0s/a/X/')
      expect [[Xbca]]

      api.nvim_buf_set_lines(0, 0, -1, false, { 'baca' })
      matches('E486:', pcall_err(command, '1.0,1.0s/a/X/'))
      expect [[baca]]

      command('set re=1')
      api.nvim_buf_set_lines(0, 0, -1, false, { 'xxaaxaxaa' })
      command('1.2,1.6s/a/X/g')
      expect [[xxXXxXxaa]]
    end)

    it('handles same-line charwise |:move| and rejects move into self', function()
      insert [[0123456789]]
      command('1.2,1.4m 1.8')
      expect [[0156723489]]

      matches('E134:', pcall_err(command, '1.2,1.6m 1.4'))
    end)

    it('rejects backwards range with line2 = 0', function()
      insert [[
        line1
        line2
        line3
        line4
        line5
      ]]
      matches('E493:', pcall_err(command, '5,0d'))
    end)

    it('works with charwise |:yank| and Ex charwise shift (|>| and |<|)', function()
      api.nvim_buf_set_lines(0, 0, -1, false, { '0123456789' })
      command('1.2,1.5yank')
      eq('2345', fn.getreg('"'))
      eq('v', fn.getregtype('"'))

      command('1.2yank')
      eq('2', fn.getreg('"'))
      eq('v', fn.getregtype('"'))

      api.nvim_buf_set_lines(0, 0, -1, false, { 'PREFIX hello SUFFIX' })
      api.nvim_set_option_value('shiftwidth', 4, {})
      command('1.7,1.11>')
      eq({ 'PREFIX     hello SUFFIX' }, api.nvim_buf_get_lines(0, 0, -1, false))

      command('1.7,1.15<')
      eq({ 'PREFIX hello SUFFIX' }, api.nvim_buf_get_lines(0, 0, -1, false))
    end)

    it(
      'restores original line intact on undo after charwise |:read|, |:append|, and |:insert|',
      function()
        local filename = tmpname()
        local f = assert(io.open(filename, 'w'))
        f:write('abc\ndef\n')
        f:close()

        api.nvim_buf_set_lines(0, 0, -1, false, { 'line1', 'line2', 'line3' })
        command('let &undolevels = &undolevels')
        command('2.2read ' .. filename)
        os.remove(filename)
        eq({ 'line1', 'liabc', 'defne2', 'line3' }, api.nvim_buf_get_lines(0, 0, -1, false))
        feed('u')
        eq({ 'line1', 'line2', 'line3' }, api.nvim_buf_get_lines(0, 0, -1, false))

        command('let &undolevels = &undolevels')
        feed(':2.2append<CR>foo<CR>bar<CR>.<CR>')
        eq({ 'line1', 'linfoo', 'bare2', 'line3' }, api.nvim_buf_get_lines(0, 0, -1, false))
        feed('u')
        eq({ 'line1', 'line2', 'line3' }, api.nvim_buf_get_lines(0, 0, -1, false))

        command('let &undolevels = &undolevels')
        feed(':2.2insert<CR>foo<CR>bar<CR>.<CR>')
        eq({ 'line1', 'lifoo', 'barne2', 'line3' }, api.nvim_buf_get_lines(0, 0, -1, false))
        feed('u')
        eq({ 'line1', 'line2', 'line3' }, api.nvim_buf_get_lines(0, 0, -1, false))
      end
    )

    it(
      'multiline charwise |:luado| avoids embedded NUL/NL at EOL and preserves extmarks before col1',
      function()
        api.nvim_buf_set_lines(
          0,
          0,
          -1,
          false,
          { 'PREFIX hello', 'middle world', 'start end SUFFIX' }
        )
        local ns = api.nvim_create_namespace('test_charwise_luado')
        local mark_id = api.nvim_buf_set_extmark(0, ns, 0, 1, { end_col = 5 })

        command([[1.7,3.4luado assert(not line:find('[%z\n]')); return '[' .. line:upper() .. ']']])
        eq(
          { 'PREFIX [HELLO]', '[MIDDLE WORLD]', '[START] end SUFFIX' },
          api.nvim_buf_get_lines(0, 0, -1, false)
        )

        local pos = api.nvim_buf_get_extmark_by_id(0, ns, mark_id, { details = true })
        eq(0, pos[1])
        eq(1, pos[2])
        eq(5, pos[3].end_col)
      end
    )

    it(
      'preserves UTF-8 characters in multi-byte charwise |:move|, |:copy|, |:change|, |:append|, and |:substitute|',
      function()
        api.nvim_buf_set_lines(0, 0, -1, false, { 'xäöüy', 'zßz' })
        command('normal! 1G0lma')
        command('normal! lmb')
        command('normal! 2G0lmc')
        command('`a,`bmove `c')
        eq({ 'xüy', 'zäößz' }, api.nvim_buf_get_lines(0, 0, -1, false))

        api.nvim_buf_set_lines(0, 0, -1, false, { 'xäöüy', 'zßz' })
        command('normal! 1G0lma')
        command('normal! lmb')
        command('normal! 2G0lmc')
        command('`a,`bcopy `c')
        eq({ 'xäöüy', 'zäößz' }, api.nvim_buf_get_lines(0, 0, -1, false))

        api.nvim_buf_set_lines(0, 0, -1, false, { 'xäöüy' })
        command('normal! 1G0lma')
        command('normal! lmb')
        feed(':`a,`bchange<CR>ß<CR>.<CR>')
        eq({ 'xßüy' }, api.nvim_buf_get_lines(0, 0, -1, false))

        api.nvim_buf_set_lines(0, 0, -1, false, { 'xäöüy' })
        command('normal! 1G0lma')
        command('`aappend|ß')
        eq({ 'xäßöüy' }, api.nvim_buf_get_lines(0, 0, -1, false))

        for _, re in ipairs({ 0, 1 }) do
          api.nvim_set_option_value('regexpengine', re, {})
          api.nvim_buf_set_lines(0, 0, -1, false, { 'äöää' })
          command('normal! 1G0ma')
          command('normal! lmb')
          command('`a,`bs/[äö]/ß/g')
          eq({ 'ßßää' }, api.nvim_buf_get_lines(0, 0, -1, false))
        end
        api.nvim_set_option_value('regexpengine', 0, {})
      end
    )

    it(
      'emits consistent on_bytes for charwise |:join| when last line has leading spaces wider than col2',
      function()
        api.nvim_buf_set_lines(0, 0, -1, false, { 'START foo', '      bar END' })
        command('let &undolevels = &undolevels')
        exec_lua([[
        _G.shadow = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, true), '\n') .. '\n'
        _G.join_events = 0
        vim.api.nvim_buf_attach(0, false, {
          on_bytes = function(_, _, _, _, _, start_byte, _, _, old_byte, _, _, new_byte)
            _G.join_events = _G.join_events + 1
            _G.shadow = _G.shadow:sub(1, start_byte)
              .. string.rep('\255', new_byte)
              .. _G.shadow:sub(start_byte + old_byte + 1)
          end,
        })
        function _G.verify_shadow()
          local actual = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, true), '\n') .. '\n'
          if #actual ~= #_G.shadow then
            return string.format('len mismatch: actual=%d shadow=%d', #actual, #_G.shadow)
          end
          for i = 1, #_G.shadow do
            local sb = _G.shadow:sub(i, i)
            if sb ~= '\255' and sb ~= actual:sub(i, i) then
              return string.format('byte mismatch at %d', i)
            end
          end
          return 'ok'
        end
      ]])

        command('1.2,2.2join')
        eq({ 'START foo   bar END' }, api.nvim_buf_get_lines(0, 0, -1, false))
        eq(true, exec_lua('return _G.join_events >= 1'))
        eq('ok', exec_lua('return _G.verify_shadow()'))

        command('undo')
        eq({ 'START foo', '      bar END' }, api.nvim_buf_get_lines(0, 0, -1, false))
        eq('ok', exec_lua('return _G.verify_shadow()'))
      end
    )

    it('updates extmarks and emits single on_bytes for inline charwise |:copy|', function()
      api.nvim_buf_set_lines(0, 0, -1, false, { 'abcdef', '012345' })
      local ns = api.nvim_create_namespace('test_charwise_copy')
      local mark_id = api.nvim_buf_set_extmark(0, ns, 1, 4, {})
      exec_lua([[
        _G.copy_events = {}
        vim.api.nvim_buf_attach(0, false, {
          on_bytes = function(_, _, _, start_row, start_col, _, old_row, old_col, old_byte, new_row, new_col, new_byte)
            table.insert(_G.copy_events, {
              start_row, start_col, old_row, old_col, old_byte, new_row, new_col, new_byte,
            })
          end,
        })
      ]])

      command('1.0,1.2t2.1')
      eq({ 'abcdef', '0abc12345' }, api.nvim_buf_get_lines(0, 0, -1, false))
      eq({ { 1, 1, 0, 0, 0, 0, 3, 3 } }, exec_lua('return _G.copy_events'))
      eq({ 1, 7 }, api.nvim_buf_get_extmark_by_id(0, ns, mark_id, {}))
    end)

    it('handles charwise shell filter with empty stdout cleanly', function()
      api.nvim_buf_set_lines(0, 0, -1, false, { '0123456789' })
      local ns = api.nvim_create_namespace('test_charwise_filter_empty')
      local mark_id = api.nvim_buf_set_extmark(0, ns, 0, 6, {})
      exec_lua([[
        _G.shadow = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, true), '\n') .. '\n'
        vim.api.nvim_buf_attach(0, false, {
          on_bytes = function(_, _, _, _, _, start_byte, _, _, old_byte, _, _, new_byte)
            _G.shadow = _G.shadow:sub(1, start_byte)
              .. string.rep('\255', new_byte)
              .. _G.shadow:sub(start_byte + old_byte + 1)
          end,
        })
        function _G.verify_shadow()
          local actual = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, true), '\n') .. '\n'
          if #actual ~= #_G.shadow then
            return string.format('len mismatch: actual=%d shadow=%d', #actual, #_G.shadow)
          end
          for i = 1, #_G.shadow do
            local sb = _G.shadow:sub(i, i)
            if sb ~= '\255' and sb ~= actual:sub(i, i) then
              return string.format('byte mismatch at %d', i)
            end
          end
          return 'ok'
        end
      ]])

      command('1.1,1.3!true')
      eq({ '0456789' }, api.nvim_buf_get_lines(0, 0, -1, false))
      eq('ok', exec_lua('return _G.verify_shadow()'))
      eq({ 0, 3 }, api.nvim_buf_get_extmark_by_id(0, ns, mark_id, {}))
    end)

    it(
      'handles charwise |:global| with non-range, explicit-range, and |-chained subcommands',
      function()
        api.nvim_buf_set_lines(0, 0, -1, false, { 'a123', '456a', 'a789' })
        command('let g:hits = 0')
        command('1.0,2.2g/a/let g:hits += 1')
        eq(1, api.nvim_get_var('hits'))

        api.nvim_buf_set_lines(0, 0, -1, false, { 'a123', '4a6a' })
        command('let g:chained = 0')
        command('1.0,2.2g/a/s/a/X/ | let g:chained += 1')
        eq({ 'X123', '4X6a' }, api.nvim_buf_get_lines(0, 0, -1, false))
        eq(1, api.nvim_get_var('chained'))

        api.nvim_buf_set_lines(0, 0, -1, false, { 'a123', 'xxxx', '4a6a' })
        command('1.0,3.2g/a/s/a/X/ | let g:chained += 1')
        eq({ 'X123', 'xxxx', '4X6a' }, api.nvim_buf_get_lines(0, 0, -1, false))
        eq(3, api.nvim_get_var('chained'))

        api.nvim_buf_set_lines(0, 0, -1, false, { 'a123', '4567', 'delete_me', 'keep_me' })
        command('1.0,2.2g/a/3,3d')
        eq({ 'a123', '4567', 'keep_me' }, api.nvim_buf_get_lines(0, 0, -1, false))
      end
    )

    it('validates .col address syntax and rejects backwards same-line charwise range', function()
      api.nvim_buf_set_lines(0, 0, -1, false, { '0123456789' })
      assert(pcall_err(command, '1.p') ~= nil)
      assert(pcall_err(command, '1.+2') ~= nil)
      assert(pcall_err(command, '1.2bdelete') ~= nil)
      matches('E493: Backwards range given', pcall_err(command, '1.4,1.1d'))
      command('silent 1.4,1.1d')
      eq({ '056789' }, api.nvim_buf_get_lines(0, 0, -1, false))
    end)

    it(
      'handles multiline partial |:move| to MAXCOL and multiline \\n |:substitute| bounded by col2',
      function()
        api.nvim_buf_set_lines(0, 0, -1, false, { '01234', 'abcde', 'line3' })
        command('1.2,2.1m3')
        eq({ '01cde', 'line3', '234', 'ab' }, api.nvim_buf_get_lines(0, 0, -1, false))
        eq(4, api.nvim_win_get_cursor(0)[1])

        api.nvim_buf_set_lines(0, 0, -1, false, { 'xxa', 'bbbx' })
        matches('E486:', pcall_err(command, '1.0,2.1s/a\\nbbb/Z/'))
        eq({ 'xxa', 'bbbx' }, api.nvim_buf_get_lines(0, 0, -1, false))

        api.nvim_buf_set_lines(0, 0, -1, false, { 'xxa', 'bbx' })
        command('1.0,2.1s/a\\nbb/Z/')
        eq({ 'xxZx' }, api.nvim_buf_get_lines(0, 0, -1, false))
      end
    )

    it('keeps nested linewise |:global| linewise for |:put|', function()
      api.nvim_buf_set_lines(0, 0, -1, false, { 'foo bar', 'foo baz', 'other bar' })
      fn.setreg('a', 'INSERTED')
      command('g/foo/g/bar/put a')
      eq({ 'foo bar', 'INSERTED', 'foo baz', 'other bar' }, api.nvim_buf_get_lines(0, 0, -1, false))
    end)

    it('deletes charwise with 4-element range in nvim_cmd without explicit addr', function()
      api.nvim_buf_set_lines(0, 0, -1, false, { '0123456789' })
      api.nvim_cmd({ cmd = 'delete', range = { 1, 1, 2, 5 } }, {})
      eq({ '016789' }, api.nvim_buf_get_lines(0, 0, -1, false))

      api.nvim_buf_set_lines(0, 0, -1, false, { 'abcdef', '012345' })
      api.nvim_cmd({ cmd = 'delete', range = { 1, 2, 3, 2 } }, {})
      eq({ 'abc345' }, api.nvim_buf_get_lines(0, 0, -1, false))
    end)

    it('uses the same default range as Ex', function()
      api.nvim_buf_set_lines(0, 0, -1, false, { 'a', 'b', 'c' })
      api.nvim_win_set_cursor(0, { 2, 0 })
      command('command -range -addr=other Other let g:r = [<line1>, <line2>]')
      command('command -range=% -addr=other OtherAll let g:r = [<line1>, <line2>]')
      for _, name in ipairs({ 'Other', 'OtherAll' }) do
        command(name)
        local ex = api.nvim_get_var('r')
        api.nvim_cmd({ cmd = name }, {})
        eq(ex, api.nvim_get_var('r'))
      end
    end)

    it('works with count', function()
      insert [[
        line1
        line2
        line3
        line4
        you didn't expect this
        line5
        line6
      ]]
      api.nvim_cmd({ cmd = 'del', range = { 2 }, count = 4 }, {})
      expect [[
        line1
        line5
        line6
      ]]
    end)

    it('works with register', function()
      insert [[
        line1
        line2
        line3
        line4
        you didn't expect this
        line5
        line6
      ]]
      api.nvim_cmd({ cmd = 'del', range = { 2, 4 }, reg = 'a' }, {})
      command('1put a')
      expect [[
        line1
        line2
        line3
        line4
        you didn't expect this
        line5
        line6
      ]]
    end)

    it('works with bang', function()
      api.nvim_create_user_command('Foo', 'echo "<bang>"', { bang = true })
      eq('!', api.nvim_cmd({ cmd = 'Foo', bang = true }, { output = true }))
      eq('', api.nvim_cmd({ cmd = 'Foo', bang = false }, { output = true }))
    end)

    it('works with |:!| and charwise selection into shell command', function()
      insert [[
        line1
        line2
        aaaaaline3aaa
        aaaaaaa
        aaaaaaaaaaaaaaaaa
        line5
      ]]
      local buf = api.nvim_get_current_buf()
      api.nvim_buf_set_mark(buf, '<', 3, 2, {})
      api.nvim_buf_set_mark(buf, '>', 5, 10, {})
      command("`<,`>!tr 'a' 'b'")
      expect [[
        line1
        line2
        aabbbline3bbb
        bbbbbbb
        bbbbbbbbbbbaaaaaa
        line5
      ]]
      eq({ 3, 2 }, api.nvim_win_get_cursor(0))
      clear()
      insert [[
        line1
        line2
        bbbbbbbbbbbb
        line4
      ]]
      buf = api.nvim_get_current_buf()
      api.nvim_buf_set_mark(buf, '<', 3, 4, {})
      api.nvim_buf_set_mark(buf, '>', 3, 8, {})
      command("`<,`>!tr 'b' 'g'")
      expect [[
        line1
        line2
        bbbbgggggbbb
        line4
      ]]
      eq({ 3, 4 }, api.nvim_win_get_cursor(0))
      command('undo')
      expect [[
        line1
        line2
        bbbbbbbbbbbb
        line4
      ]]
    end)

    it(
      'emits on_bytes and preserves treesitter AST for charwise filter replacement and undo',
      function()
        insert [[
        local function hello()
          print("world")
        end
      ]]
        local buf = api.nvim_get_current_buf()
        api.nvim_buf_set_option(buf, 'filetype', 'lua')

        exec_lua(
          [[
        local buf = ...
        _G.on_bytes_events = {}
        vim.api.nvim_buf_attach(buf, false, {
          on_bytes = function(...)
            table.insert(_G.on_bytes_events, { ... })
          end,
        })
        _G.parser = vim.treesitter.get_parser(buf, 'lua')
        _G.parser:parse()
      ]],
          buf
        )

        eq(
          true,
          exec_lua(
            [[ return _G.parser:trees()[1]:root():sexpr():find('function_declaration') ~= nil ]]
          )
        )

        api.nvim_buf_set_mark(buf, '<', 1, 0, {})
        api.nvim_buf_set_mark(buf, '>', 3, 3, {})
        command("`<,`>!tr 'a-z' 'A-Z'")

        local num_events_filter = exec_lua([[ return #_G.on_bytes_events ]])
        eq(true, num_events_filter >= 1)

        command('undo')

        local num_events_undo = exec_lua([[ return #_G.on_bytes_events ]])
        eq(true, num_events_undo > num_events_filter)

        -- Verify treesitter parse tree restores cleanly when re-parsed after undo
        eq(
          true,
          exec_lua([[
        _G.parser:parse()
        return _G.parser:trees()[1]:root():sexpr():find('function_declaration') ~= nil
      ]])
        )
      end
    )

    it('works with modifiers', function()
      -- with silent = true output is still captured
      eq(
        '1',
        api.nvim_cmd(
          { cmd = 'echomsg', args = { '1' }, mods = { silent = true } },
          { output = true }
        )
      )
      -- but message isn't added to message history
      eq('', api.nvim_cmd({ cmd = 'messages' }, { output = true }))

      api.nvim_create_user_command('Foo', 'set verbose', {})
      eq('  verbose=1', api.nvim_cmd({ cmd = 'Foo', mods = { verbose = 1 } }, { output = true }))

      api.nvim_create_user_command('Mods', "echo '<mods>'", {})
      eq(
        'keepmarks keeppatterns silent 3verbose aboveleft horizontal',
        api.nvim_cmd({
          cmd = 'Mods',
          mods = {
            horizontal = true,
            keepmarks = true,
            keeppatterns = true,
            silent = true,
            split = 'aboveleft',
            verbose = 3,
          },
        }, { output = true })
      )
      eq(0, api.nvim_get_option_value('verbose', {}))

      command('edit foo.txt | edit bar.txt')
      eq(
        '  1 #h   "foo.txt"                      line 1',
        api.nvim_cmd(
          { cmd = 'buffers', mods = { filter = { pattern = 'foo', force = false } } },
          { output = true }
        )
      )
      eq(
        '  2 %a   "bar.txt"                      line 1',
        api.nvim_cmd(
          { cmd = 'buffers', mods = { filter = { pattern = 'foo', force = true } } },
          { output = true }
        )
      )

      -- with emsg_silent = true error is suppressed
      feed([[:lua vim.api.nvim_cmd({ cmd = 'call', mods = { emsg_silent = true } }, {})<CR>]])
      eq('', api.nvim_cmd({ cmd = 'messages' }, { output = true }))
      -- error from the next command typed is not suppressed #21420
      feed(':call<CR><CR>')
      eq('E471: Argument required', api.nvim_cmd({ cmd = 'messages' }, { output = true }))

      -- "modifier-only" command (e.g. :noautocmd).
      eq('', api.nvim_cmd({ cmd = '', mods = { noautocmd = true } }, {}))
    end)

    it('works with magic.file', function()
      exec_lua([[
        vim.api.nvim_create_user_command("Foo", function(opts)
          vim.api.nvim_echo({{ opts.fargs[1] }}, false, {})
        end, { nargs = 1 })
      ]])
      eq(
        t.fix_slashes(assert(uv.cwd())),
        api.nvim_cmd(
          { cmd = 'Foo', args = { '%:p:h' }, magic = { file = true } },
          { output = true }
        )
      )
    end)

    it('splits arguments correctly', function()
      exec([[
        function! FooFunc(...)
          echo a:000
        endfunction
      ]])
      api.nvim_create_user_command('Foo', 'call FooFunc(<f-args>)', { nargs = '+' })
      eq(
        [=[['a quick', 'brown fox', 'jumps over the', 'lazy dog']]=],
        api.nvim_cmd(
          { cmd = 'Foo', args = { 'a quick', 'brown fox', 'jumps over the', 'lazy dog' } },
          { output = true }
        )
      )
      eq(
        [=[['test \ \\ \"""\', 'more\ tests\"  ']]=],
        api.nvim_cmd(
          { cmd = 'Foo', args = { [[test \ \\ \"""\]], [[more\ tests\"  ]] } },
          { output = true }
        )
      )
    end)

    it('splits arguments correctly for Lua callback', function()
      api.nvim_exec_lua(
        [[
        local function FooFunc(opts)
          vim.print(opts.fargs)
        end

        vim.api.nvim_create_user_command("Foo", FooFunc, { nargs = '+', bar = true })
      ]],
        {}
      )
      eq(
        [[{ "a quick", "brown fox", "jumps over the", "lazy dog" }]],
        api.nvim_cmd(
          { cmd = 'Foo', args = { 'a quick', 'brown fox', 'jumps over the', 'lazy dog' } },
          { output = true }
        )
      )
      eq(
        [[{ 'test \\ \\\\ \\"""\\', 'more\\ tests\\"  ' }]],
        api.nvim_cmd(
          { cmd = 'Foo', args = { [[test \ \\ \"""\]], [[more\ tests\"  ]] } },
          { output = true }
        )
      )
      eq([[{ " a|b" }]], api.nvim_cmd({ cmd = 'Foo', args = { ' a|b' } }, { output = true }))
    end)

    it('keeps leading white space of the first argument', function()
      api.nvim_buf_set_lines(0, 0, -1, false, { 'ab' })
      api.nvim_cmd({ cmd = 'normal', args = { ' x' } }, {})
      eq({ 'a' }, api.nvim_buf_get_lines(0, 0, -1, false))
    end)

    it('works with buffer names', function()
      command('edit foo.txt | edit bar.txt')
      api.nvim_cmd({ cmd = 'buffer', args = { 'foo.txt' } }, {})
      eq('foo.txt', fn.fnamemodify(api.nvim_buf_get_name(0), ':t'))
      api.nvim_cmd({ cmd = 'buffer', args = { 'bar.txt' } }, {})
      eq('bar.txt', fn.fnamemodify(api.nvim_buf_get_name(0), ':t'))
    end)

    it('triggers CmdUndefined event if command is not found', function()
      api.nvim_exec_lua(
        [[
        vim.api.nvim_create_autocmd("CmdUndefined",
                                    { pattern = "Foo",
                                      callback = function()
                                        vim.api.nvim_create_user_command("Foo", "echo 'foo'", {})
                                      end
                                    })
      ]],
        {}
      )
      eq('foo', api.nvim_cmd({ cmd = 'Foo' }, { output = true }))
    end)

    it('errors if command is not implemented', function()
      eq('Command not implemented: winpos', pcall_err(api.nvim_cmd, { cmd = 'winpos' }, {}))
    end)

    it('works with empty arguments list', function()
      api.nvim_cmd({ cmd = 'update' }, {})
      api.nvim_cmd({ cmd = 'buffer', count = 0 }, {})
    end)

    it("doesn't suppress errors when used in keymapping", function()
      api.nvim_exec_lua(
        [[
        vim.keymap.set("n", "[l",
                       function() vim.api.nvim_cmd({ cmd = "echo", args = {"foo"} }, {}) end)
      ]],
        {}
      )
      feed('[l')
      neq(nil, string.find(eval('v:errmsg'), 'E5108:'))
    end)

    it('handles 0 range #19608', function()
      api.nvim_buf_set_lines(0, 0, -1, false, { 'aa' })
      api.nvim_cmd({ cmd = 'delete', range = { 0 } }, {})
      command('undo')
      eq({ 'aa' }, api.nvim_buf_get_lines(0, 0, 1, false))
      assert_alive()
    end)

    it('supports filename expansion', function()
      api.nvim_cmd({ cmd = 'argadd', args = { '%:p:h:t', '%:p:h:t' } }, {})
      local arg = fn.expand('%:p:h:t')
      eq({ arg, arg }, fn.argv())
    end)

    it(":make command works when argument count isn't 1 #19696", function()
      command('set makeprg=echo')
      command('set shellquote=')
      matches('^:!echo ', api.nvim_cmd({ cmd = 'make' }, { output = true }))
      assert_alive()
      matches(
        '^:!echo foo bar',
        api.nvim_cmd({ cmd = 'make', args = { 'foo', 'bar' } }, { output = true })
      )
      assert_alive()
      local arg_pesc = pesc(fn.expand('%:p:h:t'))
      matches(
        ('^:!echo %s %s'):format(arg_pesc, arg_pesc),
        api.nvim_cmd({ cmd = 'make', args = { '%:p:h:t', '%:p:h:t' } }, { output = true })
      )
      assert_alive()
    end)

    it("doesn't display messages when output=true", function()
      local screen = Screen.new(40, 6)
      api.nvim_cmd({ cmd = 'echo', args = { [['hello']] } }, { output = true })
      screen:expect {
        grid = [[
        ^                                        |
        {1:~                                       }|*4
                                                |
      ]],
      }
      exec([[
        func Print()
          call nvim_cmd(#{cmd: 'echo', args: ['"hello"']}, #{output: v:true})
        endfunc
      ]])
      feed([[:echon 1 | call Print() | echon 5<CR>]])
      screen:expect {
        grid = [[
        ^                                        |
        {1:~                                       }|*4
        15                                      |
      ]],
      }
    end)

    it('works with non-String args', function()
      eq('2', api.nvim_cmd({ cmd = 'echo', args = { 2 } }, { output = true }))
      eq('1', api.nvim_cmd({ cmd = 'echo', args = { true } }, { output = true }))
    end)

    describe('first argument as count', function()
      it('works', function()
        command('vsplit | enew')
        api.nvim_cmd({ cmd = 'bdelete', args = { api.nvim_get_current_buf() } }, {})
        eq(1, api.nvim_get_current_buf())
      end)

      it('works with :sleep using milliseconds', function()
        local start = uv.now()
        api.nvim_cmd({ cmd = 'sleep', args = { '100m' } }, {})
        ok(uv.now() - start <= 300)
      end)
    end)

    it(':call with unknown function does not crash #26289', function()
      eq(
        'Vim:E117: Unknown function: UnknownFunc',
        pcall_err(api.nvim_cmd, { cmd = 'call', args = { 'UnknownFunc()' } }, {})
      )
    end)

    it(':throw does not crash #24556', function()
      eq('42', pcall_err(api.nvim_cmd, { cmd = 'throw', args = { '42' } }, {}))
    end)

    it('can use :return #24556', function()
      exec([[
        func Foo()
          let g:pos = 'before'
          call nvim_cmd({'cmd': 'return', 'args': ['[1, 2, 3]']}, {})
          let g:pos = 'after'
        endfunc
        let g:result = Foo()
      ]])
      eq('before', api.nvim_get_var('pos'))
      eq({ 1, 2, 3 }, api.nvim_get_var('result'))
    end)

    it('errors properly when command too recursive #27210', function()
      exec_lua([[
        _G.success = false
        vim.api.nvim_create_user_command('Test', function()
          vim.api.nvim_cmd({ cmd = 'Test' }, {})
          _G.success = true
        end, {})
      ]])
      pcall_err(command, 'Test')
      assert_alive()
      eq(false, exec_lua('return _G.success'))
    end)

    it('handles +flags correctly', function()
      -- Write a file for testing +flags
      t.write_file('testfile', 'Line 1\nLine 2\nLine 3', false, false)

      -- Test + command (go to the last line)
      local result = exec_lua([[
        local parsed = vim.api.nvim_parse_cmd('edit + testfile', {})
        vim.cmd(parsed)
        return { vim.fn.line('.'), parsed.args, parsed.cmd }
      ]])
      eq({ 3, { '+ testfile' }, 'edit' }, result)

      -- Test +{num} command (go to line number)
      result = exec_lua([[
        vim.cmd(vim.api.nvim_parse_cmd('edit +1 testfile', {}))
        return vim.fn.line('.')
      ]])
      eq(1, result)

      -- Test +/{pattern} command (go to line with pattern)
      result = exec_lua([[
        local parsed = vim.api.nvim_parse_cmd('edit +/Line\\ 2 testfile', {})
        vim.cmd(parsed)
        return {vim.fn.line('.'), parsed.args}
      ]])
      eq({ 2, { '+/Line\\ 2 testfile' } }, result)

      -- Test +{command} command (execute a command after opening the file)
      result = exec_lua([[
        vim.cmd(vim.api.nvim_parse_cmd('edit +set\\ nomodifiable testfile', {}))
        return vim.bo.modifiable
      ]])
      eq(false, result)

      -- Test ++ flags structure in parsed command
      result = exec_lua([[
        local parsed = vim.api.nvim_parse_cmd('botright edit + testfile', {})
        vim.cmd(parsed)
        return { vim.fn.line('.'), parsed.cmd, parsed.args, parsed.mods.split }
      ]])
      eq({ 3, 'edit', { '+ testfile' }, 'botright' }, result)

      -- Clean up
      os.remove('testfile')
    end)

    it('handles various ++ flags correctly', function()
      -- Test ++ff flag
      local result = exec_lua [[
        local parsed = vim.api.nvim_parse_cmd('edit ++ff=mac test_ff_mac.txt', {})
        vim.cmd(parsed)
        return parsed.args
      ]]
      eq({ '++ff=mac test_ff_mac.txt' }, result)
      eq('mac', api.nvim_get_option_value('fileformat', {}))
      eq('test_ff_mac.txt', fn.fnamemodify(api.nvim_buf_get_name(0), ':t'))

      exec_lua [[
        vim.cmd(vim.api.nvim_parse_cmd('edit ++fileformat=unix test_ff_unix.txt', {}))
      ]]
      eq('unix', api.nvim_get_option_value('fileformat', {}))
      eq('test_ff_unix.txt', fn.fnamemodify(api.nvim_buf_get_name(0), ':t'))

      -- Test ++enc flag
      exec_lua [[
        vim.cmd(vim.api.nvim_parse_cmd('edit ++enc=utf-32 test_enc.txt', {}))
      ]]
      eq('ucs-4', api.nvim_get_option_value('fileencoding', {}))
      eq('test_enc.txt', fn.fnamemodify(api.nvim_buf_get_name(0), ':t'))

      -- Test ++bin and ++nobin flags
      exec_lua [[
        vim.cmd(vim.api.nvim_parse_cmd('edit ++bin test_bin.txt', {}))
      ]]
      eq(true, api.nvim_get_option_value('binary', {}))
      eq('test_bin.txt', fn.fnamemodify(api.nvim_buf_get_name(0), ':t'))

      exec_lua [[
        vim.cmd(vim.api.nvim_parse_cmd('edit ++nobin test_nobin.txt', {}))
      ]]
      eq(false, api.nvim_get_option_value('binary', {}))
      eq('test_nobin.txt', fn.fnamemodify(api.nvim_buf_get_name(0), ':t'))

      -- Test multiple flags together
      exec_lua [[
        vim.cmd(vim.api.nvim_parse_cmd('edit ++ff=mac ++enc=utf-32 ++bin test_multi.txt', {}))
      ]]
      eq(true, api.nvim_get_option_value('binary', {}))
      eq('mac', api.nvim_get_option_value('fileformat', {}))
      eq('ucs-4', api.nvim_get_option_value('fileencoding', {}))
      eq('test_multi.txt', fn.fnamemodify(api.nvim_buf_get_name(0), ':t'))
    end)

    it('handles invalid and incorrect ++ flags gracefully', function()
      -- Test invalid ++ff flag
      local result = exec_lua [[
        local cmd = vim.api.nvim_parse_cmd('edit ++ff=invalid test_invalid_ff.txt', {})
        local _, err = pcall(vim.cmd, cmd)
        return err
      ]]
      matches("Invalid argument : '%+%+ff=invalid'$", result)

      -- Test incorrect ++ syntax
      result = exec_lua [[
        local cmd = vim.api.nvim_parse_cmd('edit ++unknown=test_unknown.txt', {})
        local _, err = pcall(vim.cmd, cmd)
        return err
      ]]
      matches("Invalid argument : '%+%+unknown=test_unknown.txt'$", result)

      -- Test invalid ++bin flag
      result = exec_lua [[
        local cmd = vim.api.nvim_parse_cmd('edit ++binabc test_invalid_bin.txt', {})
        local _, err = pcall(vim.cmd, cmd)
        return err
      ]]
      matches("Invalid argument : '%+%+binabc test_invalid_bin.txt'$", result)
    end)

    it('handles ++p for creating parent directory', function()
      exec_lua [[
        vim.cmd('edit flags_dir/test_create.txt')
        vim.cmd(vim.api.nvim_parse_cmd('write! ++p', {}))
      ]]
      eq(true, fn.isdirectory('flags_dir') == 1)
      fn.delete('flags_dir', 'rf')
    end)

    it('tests editing files with bad utf8 sequences', function()
      -- Write a file with bad utf8 sequences
      local file = io.open('Xfile', 'wb')
      file:write('[\255][\192][\226\137\240][\194\194]')
      file:close()

      exec_lua([[
        vim.cmd(vim.api.nvim_parse_cmd('edit! ++enc=utf8 Xfile', {}))
      ]])
      eq('[?][?][???][??]', api.nvim_get_current_line())

      exec_lua([[
        vim.cmd(vim.api.nvim_parse_cmd('edit! ++enc=utf8 ++bad=_ Xfile', {}))
      ]])
      eq('[_][_][___][__]', api.nvim_get_current_line())

      exec_lua([[
        vim.cmd(vim.api.nvim_parse_cmd('edit! ++enc=utf8 ++bad=drop Xfile', {}))
      ]])
      eq('[][][][]', api.nvim_get_current_line())

      exec_lua([[
        vim.cmd(vim.api.nvim_parse_cmd('edit! ++enc=utf8 ++bad=keep Xfile', {}))
      ]])
      eq('[\255][\192][\226\137\240][\194\194]', api.nvim_get_current_line())

      local result = exec_lua([[
        local _, err = pcall(vim.cmd, vim.api.nvim_parse_cmd('edit ++enc=utf8 ++bad=foo Xfile', {}))
        return err
      ]])
      matches("Invalid argument : '%+%+bad=foo'$", result)
      -- Clean up
      os.remove('Xfile')
    end)
    it('interprets numeric args as count for count-only commands', function()
      api.nvim_cmd({ cmd = 'copen', args = { 8 } }, {})
      local height1 = api.nvim_win_get_height(0)
      command('cclose')
      api.nvim_cmd({ cmd = 'copen', count = 8 }, {})
      local height2 = api.nvim_win_get_height(0)
      command('cclose')
      eq(height1, height2)

      exec_lua 'vim.cmd.copen(5)'
      height2 = api.nvim_win_get_height(0)
      command('cclose')
      eq(5, height2)

      -- should reject both count and numeric arg
      eq(
        "Cannot specify both 'count' and numeric argument",
        pcall_err(api.nvim_cmd, { cmd = 'copen', args = { 5 }, count = 10 }, {})
      )
    end)
    it('handles string numeric arguments correctly', function()
      -- Valid string numbers should work
      api.nvim_cmd({ cmd = 'copen', args = { '6' } }, {})
      eq(6, api.nvim_win_get_height(0))
      command('cclose')
      -- Invalid strings should be rejected
      eq(
        'Wrong number of arguments',
        pcall_err(api.nvim_cmd, { cmd = 'copen', args = { 'abc' } }, {})
      )
      -- Partial numbers should be rejected
      eq(
        'Wrong number of arguments',
        pcall_err(api.nvim_cmd, { cmd = 'copen', args = { '8abc' } }, {})
      )
      -- Empty string should be rejected
      eq(
        'Invalid command arg: expected non-whitespace',
        pcall_err(api.nvim_cmd, { cmd = 'copen', args = { '' } }, {})
      )
      -- Negative string numbers should be rejected
      eq(
        'Wrong number of arguments',
        pcall_err(api.nvim_cmd, { cmd = 'copen', args = { '-5' } }, {})
      )
      -- Leading/trailing spaces should be rejected
      eq(
        'Wrong number of arguments',
        pcall_err(api.nvim_cmd, { cmd = 'copen', args = { ' 5 ' } }, {})
      )
    end)
  end)

  it('nvim__redraw', function()
    local screen = Screen.new(60, 5)
    eq('at least one action required', pcall_err(api.nvim__redraw, {}))
    eq('at least one action required', pcall_err(api.nvim__redraw, { buf = 0 }))
    eq('at least one action required', pcall_err(api.nvim__redraw, { win = 0 }))
    eq("cannot use both 'buf' and 'win'", pcall_err(api.nvim__redraw, { buf = 0, win = 0 }))
    local win = api.nvim_get_current_win()
    -- Can move cursor to recently opened window and window is flushed #28868
    feed(':echo getchar()<CR>')
    local newwin = api.nvim_open_win(0, false, {
      relative = 'editor',
      width = 1,
      height = 1,
      row = 1,
      col = 10,
    })
    api.nvim__redraw({ win = newwin, cursor = true })
    screen:expect({
      grid = [[
                                                                    |
        {1:~         }{4:^ }{1:                                                 }|
        {1:~                                                           }|*2
        :echo getchar()                                             |
      ]],
    })
    fn.setline(1, 'foobar')
    command('vnew')
    fn.setline(1, 'foobaz')
    -- Can flush pending screen updates
    api.nvim__redraw({ flush = true })
    screen:expect({
      grid = [[
        foobaz                        │foobar                       |
        {1:~         }{4:^f}{1:                   }│{1:~                            }|
        {1:~                             }│{1:~                            }|
        {3:[No Name] [+]                  }{2:[No Name] [+]                }|
        :echo getchar()                                             |
      ]],
    })
    api.nvim_win_close(newwin, true)
    -- Can update the grid cursor position #20793
    api.nvim__redraw({ cursor = true })
    screen:expect({
      grid = [[
        ^foobaz                        │foobar                       |
        {1:~                             }│{1:~                            }|*2
        {3:[No Name] [+]                  }{2:[No Name] [+]                }|
        :echo getchar()                                             |
      ]],
    })
    -- Also in non-current window
    api.nvim__redraw({ cursor = true, win = win })
    screen:expect({
      grid = [[
        foobaz                        │^foobar                       |
        {1:~                             }│{1:~                            }|*2
        {3:[No Name] [+]                  }{2:[No Name] [+]                }|
        :echo getchar()                                             |
      ]],
    })
    -- Can update the 'statusline' in a single window
    api.nvim_set_option_value('statusline', 'statusline1', { win = 0 })
    api.nvim_set_option_value('statusline', 'statusline2', { win = win })
    api.nvim__redraw({ cursor = true, win = 0, statusline = true })
    screen:expect({
      grid = [[
        ^foobaz                        │foobar                       |
        {1:~                             }│{1:~                            }|*2
        {3:statusline1                    }{2:[No Name] [+]                }|
        :echo getchar()                                             |
      ]],
    })
    api.nvim__redraw({ win = win, statusline = true })
    screen:expect({
      grid = [[
        ^foobaz                        │foobar                       |
        {1:~                             }│{1:~                            }|*2
        {3:statusline1                    }{2:statusline2                  }|
        :echo getchar()                                             |
      ]],
    })
    -- Can update the 'statusline' in all windows
    api.nvim_set_option_value('statusline', '', { win = win })
    api.nvim_set_option_value('statusline', 'statusline3', {})
    api.nvim__redraw({ statusline = true })
    screen:expect({
      grid = [[
        ^foobaz                        │foobar                       |
        {1:~                             }│{1:~                            }|*2
        {3:statusline3                    }{2:statusline3                  }|
        :echo getchar()                                             |
      ]],
    })
    -- Can update the 'statuscolumn'
    api.nvim_set_option_value('statuscolumn', 'statuscolumn', { win = win })
    api.nvim__redraw({ statuscolumn = true })
    screen:expect({
      grid = [[
        ^foobaz                        │{8:statuscolumn}foobar           |
        {1:~                             }│{1:~                            }|*2
        {3:statusline3                    }{2:statusline3                  }|
        :echo getchar()                                             |
      ]],
    })
    -- Can update the 'winbar'
    api.nvim_set_option_value('winbar', 'winbar', { win = 0 })
    api.nvim__redraw({ win = 0, winbar = true })
    screen:expect({
      grid = [[
        {5:^winbar                        }│{8:statuscolumn}foobar           |
        foobaz                        │{1:~                            }|
        {1:~                             }│{1:~                            }|
        {3:statusline3                    }{2:statusline3                  }|
        :echo getchar()                                             |
      ]],
    })
    -- Can update the 'tabline'
    api.nvim_set_option_value('showtabline', 2, {})
    api.nvim_set_option_value('tabline', 'tabline', {})
    api.nvim__redraw({ tabline = true })
    screen:expect({
      grid = [[
        {2:^tabline                                                     }|
        {5:winbar                        }│{8:statuscolumn}foobar           |
        foobaz                        │{1:~                            }|
        {3:statusline3                    }{2:statusline3                  }|
        :echo getchar()                                             |
      ]],
    })
    -- Can update multiple status widgets
    api.nvim_set_option_value('tabline', 'tabline2', {})
    api.nvim_set_option_value('statusline', 'statusline4', {})
    api.nvim__redraw({ statusline = true, tabline = true })
    screen:expect({
      grid = [[
        {2:^tabline2                                                    }|
        {5:winbar                        }│{8:statuscolumn}foobar           |
        foobaz                        │{1:~                            }|
        {3:statusline4                    }{2:statusline4                  }|
        :echo getchar()                                             |
      ]],
    })
    -- Can update all status widgets
    api.nvim_set_option_value('tabline', 'tabline3', {})
    api.nvim_set_option_value('statusline', 'statusline5', {})
    api.nvim_set_option_value('statuscolumn', 'statuscolumn2', {})
    api.nvim_set_option_value('winbar', 'winbar2', {})
    api.nvim__redraw({ statuscolumn = true, statusline = true, tabline = true, winbar = true })
    screen:expect({
      grid = [[
        {2:^tabline3                                                    }|
        {5:winbar2                       }│{5:winbar2                      }|
        {8:statuscolumn2}foobaz           │{8:statuscolumn}foobar           |
        {3:statusline5                    }{2:statusline5                  }|
        :echo getchar()                                             |
      ]],
    })
    -- Can update status widget for a specific window
    feed('<CR><CR>')
    command('let g:status=0')
    api.nvim_set_option_value('statusline', '%{%g:status%}', { win = 0 })
    command('vsplit')
    screen:expect({
      grid = [[
        {2:tabline3                                                    }|
        {5:winbar2             }│{5:winbar2            }│{5:winbar2            }|
        {8:statuscolumn2}^foobaz │{8:statuscolumn2}foobaz│{8:statuscolumn}foobar |
        {3:0                    }{2:0                   statusline5        }|
        13                                                          |
      ]],
    })
    command('let g:status=1')
    api.nvim__redraw({ win = 0, statusline = true })
    screen:expect({
      grid = [[
        {2:tabline3                                                    }|
        {5:winbar2             }│{5:winbar2            }│{5:winbar2            }|
        {8:statuscolumn2}^foobaz │{8:statuscolumn2}foobaz│{8:statuscolumn}foobar |
        {3:1                    }{2:0                   statusline5        }|
        13                                                          |
      ]],
    })
    -- Can update status widget for a specific buffer
    command('let g:status=2')
    api.nvim__redraw({ buf = 0, statusline = true })
    screen:expect({
      grid = [[
        {2:tabline3                                                    }|
        {5:winbar2             }│{5:winbar2            }│{5:winbar2            }|
        {8:statuscolumn2}^foobaz │{8:statuscolumn2}foobaz│{8:statuscolumn}foobar |
        {3:2                    }{2:2                   statusline5        }|
        13                                                          |
      ]],
    })
    -- valid = true does not draw any lines on its own
    exec_lua([[
      _G.lines = 0
      ns = vim.api.nvim_create_namespace('')
      vim.api.nvim_set_decoration_provider(ns, {
        on_win = function()
          if _G.do_win then
            vim.api.nvim_buf_set_extmark(0, ns, 0, 0, { hl_group = 'IncSearch', end_col = 6 })
          end
        end,
        on_line = function()
          _G.lines = _G.lines + 1
        end,
      })
    ]])
    local lines = exec_lua('return lines')
    api.nvim__redraw({ buf = 0, valid = true, flush = true })
    eq(lines, exec_lua('return _G.lines'))
    -- valid = false does
    api.nvim__redraw({ buf = 0, valid = false, flush = true })
    neq(lines, exec_lua('return _G.lines'))
    -- valid = true does redraw lines if affected by on_win callback
    exec_lua('_G.do_win = true')
    api.nvim__redraw({ buf = 0, valid = true, flush = true })
    screen:expect({
      grid = [[
        {2:tabline3                                                    }|
        {5:winbar2             }│{5:winbar2            }│{5:winbar2            }|
        {8:statuscolumn2}{2:^foobaz} │{8:statuscolumn2}{2:foobaz}│{8:statuscolumn}foobar |
        {3:2                    }{2:2                   statusline5        }|
        13                                                          |
      ]],
    })
  end)

  it('nvim__redraw range parameter', function()
    Screen.new(10, 5)
    fn.setline(1, fn.range(4))

    exec_lua([[
      _G.lines_list = {}
      ns = vim.api.nvim_create_namespace('')
      vim.api.nvim_set_decoration_provider(ns, {
        on_win = function()
        end,
        on_line = function(_, _, _, line)
          table.insert(_G.lines_list, line)
        end,
      })
      function _G.get_lines()
        local lines = _G.lines_list
        _G.lines_list = {}
        return lines
      end
    ]])

    api.nvim__redraw({ flush = true, valid = false })
    exec_lua('_G.get_lines()')

    local actual_lines = {}
    local function test(range)
      api.nvim__redraw({ win = 0, range = range })
      table.insert(actual_lines, exec_lua('return _G.get_lines()'))
    end

    test({ 0, -1 })
    test({ 2, 2 ^ 31 })
    test({ 2, 2 ^ 32 })
    test({ 2 ^ 31 - 1, 2 })
    test({ 2 ^ 32 - 1, 2 })

    local expected_lines = {
      { 0, 1, 2, 3 },
      { 2, 3 },
      { 2, 3 },
      {},
      {},
    }
    eq(expected_lines, actual_lines)

    n.assert_alive()
  end)

  it('nvim__redraw updates topline', function()
    local screen = Screen.new(40, 8)
    fn.setline(1, fn.range(100))
    feed(':call getchar()<CR>')
    fn.cursor(50, 1)
    screen:expect([[
      0                                       |
      1                                       |
      2                                       |
      3                                       |
      4                                       |
      5                                       |
      6                                       |
      ^:call getchar()                         |
    ]])
    api.nvim__redraw({ flush = true })
    screen:expect([[
      46                                      |
      47                                      |
      48                                      |
      49                                      |
      50                                      |
      51                                      |
      52                                      |
      ^:call getchar()                         |
    ]])
  end)
end)
