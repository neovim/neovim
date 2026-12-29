-- Test clipboard provider support

local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local Screen = require('test.functional.ui.screen')

local describe, it, before_each, after_each = t.describe, t.it, t.before_each, t.after_each
local clear, feed, insert = n.clear, n.feed, n.insert
local expect, eq, eval, source = n.expect, t.eq, n.eval, n.source
local command = n.command
local api = n.api

local function basic_register_test()
  insert('some words')

  feed('^dwP')
  expect('some words')

  feed('veyP')
  expect('some words words')

  feed('^dwywe"-p')
  expect('wordssome  words')

  feed('p')
  expect('wordssome words  words')

  feed('yyp')
  expect([[
    wordssome words  words
    wordssome words  words]])
  feed('d-')

  insert([[
    some text, and some more
    random text stuff]])
  feed('ggtav+2ed$p')
  expect([[
    some text, stuff and some more
    random text]])

  -- deleting line or word uses "1/"- and doesn't clobber "0
  -- and deleting word to unnamed doesn't clobber "1
  feed('ggyyjdddw"0p"1p"-P')
  expect([[
    text, stuff and some more
    some text, stuff and some more
    some random text]])

  -- delete line doesn't clobber "-
  feed('dd"-P')
  expect([[
    text, stuff and some more
    some some text, stuff and some more]])

  -- deleting a word to named ("a) doesn't update "1 or "-
  feed('gg"adwj"1P^"-P')
  expect([[
    , stuff and some more
    some some random text
    some some text, stuff and some more]])

  -- deleting a line does update ""
  feed('ggdd""P')
  expect([[
    , stuff and some more
    some some random text
    some some text, stuff and some more]])

  feed('ggw<c-v>jwyggP')
  expect([[
    stuf, stuff and some more
    me ssome some random text
    some some text, stuff and some more]])

  -- pasting in visual does unnamed delete of visual selection
  feed('ggdG')
  insert('one and two and three')
  feed('"ayiwbbviw"ap^viwp$viw"-p')
  expect('two and three and one')
end

describe('clipboard', function()
  local screen

  before_each(function()
    clear()
    screen = Screen.new(72, 4)
  end)

  it('unnamed register works without provider', function()
    eq('"', eval('v:register'))
    basic_register_test()
  end)

  it('using "+ in Normal mode with invalid g:clipboard always shows error', function()
    insert('a')
    command("let g:clipboard = 'bogus'")
    feed('"+yl')
    screen:expect([[
      ^a                                                                       |
      {1:~                                                                       }|*2
      clipboard: No provider. Try ":checkhealth" or ":h clipboard".           |
    ]])
    feed('"+p')
    screen:expect([[
      a^a                                                                      |
      {1:~                                                                       }|*2
      clipboard: No provider. Try ":checkhealth" or ":h clipboard".           |
    ]])
  end)

  it('using clipboard=unnamedplus with invalid g:clipboard shows error once', function()
    insert('a')
    command("let g:clipboard = 'bogus'")
    command('set clipboard=unnamedplus')
    feed('yl')
    screen:expect([[
      ^a                                                                       |
      {1:~                                                                       }|*2
      clipboard: No provider. Try ":checkhealth" or ":h clipboard".           |
    ]])
    feed(':<CR>')
    screen:expect([[
      ^a                                                                       |
      {1:~                                                                       }|*2
      :                                                                       |
    ]])
    feed('p')
    screen:expect([[
      a^a                                                                      |
      {1:~                                                                       }|*2
      :                                                                       |
    ]])
  end)

  it('`:redir @+>` with invalid g:clipboard shows exactly one error #7184', function()
    command("let g:clipboard = 'bogus'")
    n.exec([[
      redir @+>
        silent echo system("cat test/functional/fixtures/tty-test.c")
      redir END
    ]])
    screen:expect([[
      ^                                                                        |
      {1:~                                                                       }|*2
      clipboard: No provider. Try ":checkhealth" or ":h clipboard".           |
    ]])
  end)

  it('`:redir @+>|bogus_cmd|redir END` + invalid g:clipboard must not recurse #7184', function()
    command("let g:clipboard = 'bogus'")
    feed(':redir @+> | bogus_cmd | redir END<cr>')
    screen:expect {
      grid = [[
    {3:                                                                        }|
    clipboard: No provider. Try ":checkhealth" or ":h clipboard".           |
    {9:E492: Not an editor command: bogus_cmd | redir END}                      |
    {6:Press ENTER or type command to continue}^                                 |
    ]],
    }
  end)

  it('invalid g:clipboard shows hint if :redir is not active', function()
    command("let g:clipboard = 'bogus'")
    eq('', eval('provider#clipboard#Executable()'))
    eq('clipboard: invalid g:clipboard', eval('provider#clipboard#Error()'))

    command("let g:clipboard = 'bogus'")
    -- Explicit clipboard attempt, should show a hint message.
    feed(':let @+="foo"<cr>')
    screen:expect([[
      ^                                                                        |
      {1:~                                                                       }|*2
      clipboard: No provider. Try ":checkhealth" or ":h clipboard".           |
    ]])
  end)

  it('valid g:clipboard', function()
    -- provider#clipboard#Executable() only checks the structure.
    api.nvim_set_var('clipboard', {
      ['name'] = 'clippy!',
      ['copy'] = { ['+'] = 'any command', ['*'] = 'some other' },
      ['paste'] = { ['+'] = 'any command', ['*'] = 'some other' },
    })
    eq('clippy!', eval('provider#clipboard#Executable()'))
    eq('', eval('provider#clipboard#Error()'))
  end)

  it('g:clipboard using lists', function()
    source([[let g:clipboard = {
            \  'name': 'custom',
            \  'copy': { '+': ['any', 'command'], '*': ['some', 'other'] },
            \  'paste': { '+': ['any', 'command'], '*': ['some', 'other'] },
            \}]])
    eq('custom', eval('provider#clipboard#Executable()'))
    eq('', eval('provider#clipboard#Error()'))
  end)

  it('pbcopy/pbpaste use UTF-8 if $LANG has no codeset #11432', function()
    t.skip(not t.is_os('mac'), 'N/A pbcopy provider is only used on macOS')
    local dir = t.tmpname(false)
    t.mkdir(dir)
    t.finally(function()
      n.rmdir(dir)
    end)
    local copied = dir .. '/copied'
    local script = '#!/bin/sh\nprintf \'%%s\' "$LC_ALL:$LC_CTYPE"%s\n'
    t.write_file(dir .. '/pbcopy', script:format(' > ' .. copied))
    t.write_file(dir .. '/pbpaste', script:format(''))
    vim.uv.fs_chmod(dir .. '/pbcopy', tonumber('755', 8))
    vim.uv.fs_chmod(dir .. '/pbpaste', tonumber('755', 8))

    clear({ env = { LANG = 'en_GB', LC_ALL = 'C', PATH = dir .. ':' .. os.getenv('PATH') } })
    command("let g:clipboard = 'pbcopy'")
    command("call setreg('+', 'x')")
    eq(':UTF-8', eval("getreg('+')"))
    eq(':UTF-8', t.read_file(copied))
  end)

  describe('g:clipboard using shell commands', function()
    local dir --- @type string

    --- @param cache_enabled integer
    --- @param copy string Shell script, run for each copy.
    --- @param paste? string
    local function setup_tool(cache_enabled, copy, paste)
      api.nvim_set_var('clipboard', {
        name = 'custom',
        copy = {
          ['+'] = { 'sh', '-c', copy, 'copy', dir .. '/plus' },
          ['*'] = { 'sh', '-c', copy, 'copy', dir .. '/star' },
        },
        paste = {
          ['+'] = { 'sh', '-c', paste or 'cat "$1"', 'paste', dir .. '/plus' },
          ['*'] = { 'sh', '-c', paste or 'cat "$1"', 'paste', dir .. '/star' },
        },
        cache_enabled = cache_enabled,
      })
    end

    before_each(function()
      t.skip(t.is_os('win'), 'N/A: needs sh')
      dir = t.tmpname(false)
      t.mkdir(dir)
    end)

    after_each(function()
      if dir then
        n.rmdir(dir)
      end
    end)

    it('copies and pastes', function()
      setup_tool(0, 'cat > "$1"')
      command([[call setreg('+', ["a\nb", 'c'], 'V')]])
      eq({ 'a\nb', 'c' }, eval([[getreg('+', 1, v:true)]]))
      eq('V', eval([[getregtype('+')]]))
      eq('a\0b\nc\n', t.read_file(dir .. '/plus'))
      eq(nil, t.read_file(dir .. '/star'))
    end)

    it('keeps the regtype of a yank with clipboard=unnamedplus', function()
      setup_tool(0, 'cat > "$1"')
      command('set clipboard=unnamedplus')
      insert('abc\nabc')
      feed('gg0<C-v>jly')
      eq('\0222', eval([[getregtype('+')]]))
      -- Changed by another application.
      t.write_file(dir .. '/plus', 'other')
      eq('v', eval([[getregtype('+')]]))
    end)

    it('copies to both registers with clipboard=unnamed,unnamedplus', function()
      setup_tool(0, 'cat > "$1"')
      command('set clipboard=unnamed,unnamedplus')
      insert('abc')
      feed('yiw')
      eq('abc', eval([[getreg('+')]]))
      eq('abc', eval([[getreg('*')]]))
    end)

    it('uses the cache until the copy command exits', function()
      setup_tool(1, 'cat > "$1.new"; while ! test -e "$1.exit"; do sleep 0.01; done', 'echo pasted')
      command([[call setreg('+', 'copied', 'b')]])
      eq('copied', eval([[getreg('+')]]))
      eq('\0226', eval([[getregtype('+')]]))
      eq('pasted\n', eval([[getreg('*')]]))
      t.write_file(dir .. '/plus.exit', '')
      t.retry(nil, nil, function()
        eq('pasted\n', eval([[getreg('+')]]))
      end)
    end)

    it('copies without waiting, in order', function()
      -- Later copies are faster.
      setup_tool(0, 'read l; sleep 0.$((3 - l)); echo $l >> "$1"; echo $l >> "$1.log"')
      command([[for i in range(0, 2) | call setreg('+', i, 'V') | endfor]])
      eq(nil, t.read_file(dir .. '/plus.log'))
      -- Pasting waits. The second copy was outdated before the first one was done.
      eq('0\n2\n', eval([[getreg('+')]]))
      eq('0\n2\n', t.read_file(dir .. '/plus.log'))
    end)

    it('completes a copy before exit', function()
      setup_tool(0, 'sleep 0.1; cat > "$1"')
      command([[call setreg('+', 'first')]])
      command([[call setreg('+', 'last')]])
      n.expect_exit(command, 'qall!')
      eq('last', t.read_file(dir .. '/plus'))
    end)

    it('waits for all copies before pasting, if the first one already exited', function()
      setup_tool(0, 'cat > "$1.tmp"; sleep 0.1; mv "$1.tmp" "$1"')
      command([[call setreg('+', 'first') | call setreg('+', 'last')]])
      -- system() handles the exit, but not the callbacks.
      command([[call system('sleep 0.2') | let g:pasted = getreg('+')]])
      eq('last', eval('g:pasted'))
    end)

    it('waits for the copy command before calling a paste function', function()
      setup_tool(0, 'sleep 0.1; cat > "$1"')
      api.nvim_set_var('plus', dir .. '/plus')
      command([[let g:clipboard.paste = {'+': {-> readfile(g:plus, 'b')}, '*': {-> []}}]])
      command([[call setreg('+', 'x')]])
      eq('x', eval([[getreg('+')]]))
    end)

    it('completes a copy during VimLeave', function()
      setup_tool(0, 'sleep 0.1; cat > "$1"')
      command([[autocmd VimLeave * call setreg('+', 'first') | call setreg('+', 'last')]])
      n.expect_exit(command, 'qall!')
      eq('last', t.read_file(dir .. '/plus'))
    end)

    it('does not wait for a process that was forked by the tool', function()
      setup_tool(0, 'cat > "$1"; (sleep 5) &')
      local start = vim.uv.hrtime()
      command([[call setreg('+', 'x')]])
      eq('x', eval([[getreg('+')]]))
      assert((vim.uv.hrtime() - start) / 1e6 < 4000)
    end)

    it('CTRL-C stops the copy command when pasting', function()
      setup_tool(0, 'echo $$ > "$1.pid"; exec sleep 30', 'echo pasted')
      command([[call setreg('+', 'x')]])
      t.retry(nil, nil, function()
        t.matches('%d', t.read_file(dir .. '/plus.pid') or '')
      end)
      api.nvim_set_var('started', dir .. '/started')
      n.feed([[:call writefile([], g:started) | call getreg('+')<CR>]])
      t.retry(nil, nil, function()
        t.neq(nil, vim.uv.fs_stat(dir .. '/started'))
      end)
      vim.uv.sleep(50)
      n.feed('<C-c>')
      local pid = assert(tonumber(vim.trim(assert(t.read_file(dir .. '/plus.pid')))))
      t.retry(nil, 5000, function()
        eq(nil, (vim.uv.kill(pid, 0)))
      end)
      n.assert_alive()
    end)

    it('shows errors', function()
      setup_tool(0, 'cat > /dev/null; echo copy failed; exit 1', 'echo paste failed; exit 1')
      command([[call setreg('+', 'x')]])
      t.retry(nil, nil, function()
        eq('clipboard: error: copy failed', n.exec_capture('messages'))
      end)
      -- Only once.
      eq('', eval([[getreg('+')]]))
      eq('clipboard: error: copy failed', n.exec_capture('messages'))

      clear()
      setup_tool(1, 'cat > /dev/null; echo copy failed >&2; exit 1')
      command([[call setreg('+', 'x')]])
      t.retry(nil, nil, function()
        eq('clipboard: error invoking sh: copy failed', n.exec_capture('messages'))
      end)
    end)

    it('does not wait for a process that was forked while pasting', function()
      -- Keeps stdout and stderr open until the directory is deleted.
      setup_tool(0, 'cat > "$1"', 'cat "$1"; (while test -e "$1"; do sleep 0.05; done) &')
      command([[call setreg('+', 'x')]])
      eq('x', eval([[getreg('+')]]))
    end)

    it('does not paste stderr', function()
      setup_tool(0, 'cat > "$1"', 'echo warning >&2; echo pasted')
      eq('pasted\n', eval([[getreg('+')]]))
    end)

    it('can be reloaded', function()
      setup_tool(0, 'cat > "$1"', 'echo old')
      eq('old\n', eval([[getreg('+')]]))
      setup_tool(0, 'cat > "$1"', 'echo new')
      command('unlet g:loaded_clipboard_provider')
      command('runtime autoload/provider/clipboard.vim')
      eq('new\n', eval([[getreg('+')]]))
    end)
  end)

  describe('vim.os.clipboard', function()
    it('get(), set()', function()
      n.exec_lua(function()
        vim.g.clipboard = {
          copy = {
            ['+'] = function(...)
              _G.copied = { ... }
            end,
          },
          paste = {
            ['+'] = function()
              return _G.copied
            end,
          },
        }
        vim.os.clipboard.set('+', 'a\nb', { regtype = 'b' })
      end)
      eq({ 'a\nb', { regtype = 'b' } }, n.exec_lua('return { vim.os.clipboard.get("+") }'))
      eq('a\nb', eval([[getreg('+')]]))
      eq('\0221', eval([[getregtype('+')]]))

      -- Default regtype.
      n.exec_lua([[vim.os.clipboard.set('+', 'a\n')]])
      eq({ { 'a', '' }, 'V' }, n.exec_lua('return _G.copied'))
      n.exec_lua([[vim.os.clipboard.set('+', 'a')]])
      eq({ { 'a' }, 'v' }, n.exec_lua('return _G.copied'))

      t.matches(
        'text: expected string, got table',
        t.pcall_err(n.exec_lua, [[vim.os.clipboard.set('+', { 'a' })]])
      )
    end)

    it('preserves all bytes', function()
      n.exec_lua(function(xxd)
        vim.g.clipboard = {
          copy = { ['+'] = { xxd, '-p', '-', 'Xcopied' } },
          paste = { ['+'] = { xxd, '-r', '-p', 'Xcopied' } },
          cache_enabled = 0,
        }
      end, n.testprg('xxd'))
      t.finally(function()
        os.remove('Xcopied')
      end)
      eq(
        true,
        n.exec_lua(function()
          local text = '\0a\0\n\n\r\n\255\0'
          vim.os.clipboard.set('+', text)
          return vim.os.clipboard.get('+') == text
        end)
      )
      eq('0061000a0a0d0aff00', vim.trim(t.read_file('Xcopied')))
      eq({ '\na\n', '', '\r', '\255\n' }, eval([[getreg('+', 1, v:true)]]))
    end)

    it('can be wrapped', function()
      n.exec_lua(function()
        vim.g.clipboard = {
          copy = {
            ['+'] = function(...)
              _G.plus = { ... }
            end,
            ['*'] = function(...)
              _G.star = { ... }
            end,
          },
          paste = {
            ['+'] = function()
              return _G.plus
            end,
            ['*'] = function()
              return _G.star
            end,
          },
        }
        local get, set = vim.os.clipboard.get, vim.os.clipboard.set
        vim.os.clipboard.set = function(reg, text, opts)
          set(reg, text:upper(), opts)
        end
        vim.os.clipboard.get = function(reg)
          local text, opts = get(reg)
          return reg .. '\n' .. text, opts
        end
      end)
      command('set clipboard=unnamed,unnamedplus')
      insert('abc')
      feed('yy')
      eq('+\nABC\n', eval([[getreg('+')]]))
      eq('*\nABC\n', eval([[getreg('*')]]))
    end)

    it('works without a clipboard tool', function()
      command('let g:clipboard = "bogus"')
      n.exec_lua(function()
        vim.os.clipboard.set = function(reg, text)
          _G.copied = { reg, text }
        end
        vim.os.clipboard.get = function()
          return _G.copied[2]
        end
      end)
      eq(1, eval([[has('clipboard')]]))
      command([[let @+ = 'x']])
      eq('x', eval('@+'))
      eq({ '+', 'x' }, n.exec_lua('return _G.copied'))

      n.exec_lua(function()
        vim.os.clipboard.get = function()
          return { 'not text' }
        end
      end)
      t.matches('provider returned invalid data', t.pcall_err(command, 'echo @+'))
    end)
  end)

  it('calls the same Vimscript function once for both registers', function()
    source([[
      let g:copied = []
      func! Copy(lines, regtype)
        call add(g:copied, a:lines)
      endfunc
      let g:clipboard = {
            \ 'copy': {'+': function('Copy'), '*': function('Copy')},
            \ 'paste': {'+': {-> 0}, '*': {-> 0}},
            \}
      set clipboard=unnamed,unnamedplus
    ]])
    insert('abc')
    feed('yy')
    eq({ { 'abc', '' } }, eval('g:copied'))
  end)

  it('works in the sandbox, except for commands', function()
    local xxd = n.testprg('xxd')
    api.nvim_set_var('copy', { xxd, '-p', '-', 'Xcopied' })
    api.nvim_set_var('paste', { xxd, '-r', '-p', 'Xcopied' })
    t.finally(function()
      os.remove('Xcopied')
    end)
    source([[
      let g:copied = ['a']
      let g:clipboard = {
            \ 'copy': {'+': {lines -> extend(g:, {'copied': lines})}, '*': g:copy},
            \ 'paste': {'+': {-> g:copied}, '*': g:paste},
            \}
    ]])
    -- Loads the provider.
    eq('a', n.exec_capture('sandbox echo @+'))
    command('sandbox let @+ = "b"')
    eq('b', eval('@+'))
    t.matches('E48:', n.exec_capture('sandbox let @* = "b"'))
    eq(nil, t.read_file('Xcopied'))
    -- Also not later, when the first command is done.
    command('let @* = "c" | sandbox let @* = "d"')
    eq('c', eval('@*'))
    eq('', n.exec_capture('sandbox echo @*'))
  end)

  it('reports a paste function which returns nothing', function()
    n.exec_lua(function()
      vim.g.clipboard = { copy = { ['+'] = 'x' }, paste = { ['+'] = function() end } }
    end)
    t.matches('provider returned invalid data', t.pcall_err(command, 'echo @+'))
  end)

  it('does not recurse if a copy function fails with `:redir @+`', function()
    n.exec_lua(function()
      _G.count = 0
      local function copy()
        _G.count = _G.count + 1
        error('copy failed')
      end
      vim.g.clipboard = { copy = { ['+'] = copy }, paste = { ['+'] = copy } }
    end)
    feed(':redir @+<cr>:echo "x"<cr>:redir END<cr>')
    t.matches('copy failed', n.exec_capture('messages'))
    t.ok(n.exec_lua('return _G.count') < 5)
  end)

  it('g:clipboard using Vimscript functions', function()
    -- Implements a fake clipboard provider. cache_enabled is meaningless here.
    source([[let g:clipboard = {
            \  'name': 'custom',
            \  'copy': {
            \     '+': {lines, regtype -> extend(g:, {'dummy_clipboard_plus': [lines, regtype]}) },
            \     '*': {lines, regtype -> extend(g:, {'dummy_clipboard_star': [lines, regtype]}) },
            \   },
            \  'paste': {
            \     '+': {-> get(g:, 'dummy_clipboard_plus', [])},
            \     '*': {-> get(g:, 'dummy_clipboard_star', [])},
            \  },
            \  'cache_enabled': 1,
            \}]])

    eq('', eval('provider#clipboard#Error()'))
    eq('custom', eval('provider#clipboard#Executable()'))

    eq('', eval("getreg('*')"))
    eq('', eval("getreg('+')"))

    command('call setreg("*", "star")')
    command('call setreg("+", "plus")')
    eq('star', eval("getreg('*')"))
    eq('plus', eval("getreg('+')"))

    command('call setreg("*", "star", "v")')
    eq({ { 'star' }, 'v' }, eval('g:dummy_clipboard_star'))
    command('call setreg("*", "star", "V")')
    eq({ { 'star', '' }, 'V' }, eval('g:dummy_clipboard_star'))
    command('call setreg("*", "star", "b")')
    eq({ { 'star', '' }, 'b' }, eval('g:dummy_clipboard_star'))
  end)

  describe('g:clipboard[paste] Vimscript function', function()
    it('can return empty list for empty clipboard', function()
      source([[let g:dummy_clipboard = []
              let g:clipboard = {
              \  'name': 'custom',
              \  'copy': { '*': {lines, regtype ->  0} },
              \  'paste': { '*': {-> g:dummy_clipboard} },
              \}]])
      eq('', eval('provider#clipboard#Error()'))
      eq('custom', eval('provider#clipboard#Executable()'))
      eq('', eval("getreg('*')"))
    end)

    it('can return a list with a single string', function()
      source([=[let g:dummy_clipboard = ['hello']
              let g:clipboard = {
              \  'name': 'custom',
              \  'copy': { '*': {lines, regtype ->  0} },
              \  'paste': { '*': {-> g:dummy_clipboard} },
              \}]=])
      eq('', eval('provider#clipboard#Error()'))
      eq('custom', eval('provider#clipboard#Executable()'))

      eq('hello', eval("getreg('*')"))
      source([[let g:dummy_clipboard = [''] ]])
      eq('', eval("getreg('*')"))
    end)

    it('can return a list of lines if a regtype is provided', function()
      source([=[let g:dummy_clipboard = [['hello'], 'v']
              let g:clipboard = {
              \  'name': 'custom',
              \  'copy': { '*': {lines, regtype ->  0} },
              \  'paste': { '*': {-> g:dummy_clipboard} },
              \}]=])
      eq('', eval('provider#clipboard#Error()'))
      eq('custom', eval('provider#clipboard#Executable()'))
      eq('hello', eval("getreg('*')"))
    end)

    it('can return a list of lines instead of [lines, regtype]', function()
      source([=[let g:dummy_clipboard = ['hello', 'v']
              let g:clipboard = {
              \  'name': 'custom',
              \  'copy': { '*': {lines, regtype ->  0} },
              \  'paste': { '*': {-> g:dummy_clipboard} },
              \}]=])
      eq('', eval('provider#clipboard#Error()'))
      eq('custom', eval('provider#clipboard#Executable()'))
      eq('hello\nv', eval("getreg('*')"))
    end)
  end)
end)

describe('clipboard (with fake clipboard.vim)', function()
  local function reset(...)
    clear('--cmd', 'set rtp^=test/functional/fixtures', ...)
  end

  before_each(function()
    reset()
    command('call getreg("*")') -- force load of provider
  end)

  it('`:redir @+>` invokes clipboard once-per-message', function()
    eq(0, eval('g:clip_called_set'))
    n.exec([[
      redir @+>
        silent echo system("cat test/functional/fixtures/tty-test.c")
      redir END
    ]])
    -- Assuming tty-test.c has >100 lines.
    assert(eval('g:clip_called_set') > 100)
  end)

  it('`:redir @">` does NOT invoke clipboard', function()
    -- :redir to a non-clipboard register, with `:set clipboard=unnamed` does
    -- NOT propagate to the clipboard. This is consistent with Vim.
    command('set clipboard=unnamedplus')
    eq(0, eval('g:clip_called_set'))
    n.exec([[
      redir @">
        silent echo system("cat test/functional/fixtures/tty-test.c")
      redir END
    ]])
    eq(0, eval('g:clip_called_set'))
  end)

  it('`:redir @+>|bogus_cmd|redir END` must not recurse #7184', function()
    local screen = Screen.new(72, 4)
    feed(':redir @+> | bogus_cmd | redir END<cr>')
    screen:expect([[
      ^                                                                        |
      {1:~                                                                       }|*2
      {9:E492: Not an editor command: bogus_cmd | redir END}                      |
    ]])
  end)

  it('has independent "* and unnamed registers by default', function()
    insert('some words')
    feed('^"*dwdw"*P')
    expect('some ')
    eq({ { 'some ' }, 'v' }, eval("g:test_clip['*']"))
    eq('words', eval("getreg('\"', 1)"))
  end)

  it('supports separate "* and "+ when the provider supports it', function()
    insert([[
      text:
      first line
      second line
      third line]])

    feed('G"+dd"*dddd"+p"*pp')
    expect([[
      text:
      third line
      second line
      first line]])
    -- linewise selection should be encoded as an extra newline
    eq({ { 'third line', '' }, 'V' }, eval("g:test_clip['+']"))
    eq({ { 'second line', '' }, 'V' }, eval("g:test_clip['*']"))
  end)

  it('handles null bytes when pasting and in getreg', function()
    insert('some\022000text\n\022000very binary\022000')
    feed('"*y-+"*p')
    eq({ { 'some\ntext', '\nvery binary\n', '' }, 'V' }, eval("g:test_clip['*']"))
    expect('some\00text\n\00very binary\00\nsome\00text\n\00very binary\00')

    -- test getreg/getregtype
    eq('some\ntext\n\nvery binary\n\n', eval("getreg('*', 1)"))
    eq('V', eval("getregtype('*')"))

    -- getreg supports three arguments
    eq('some\ntext\n\nvery binary\n\n', eval("getreg('*', 1, 0)"))
    eq({ 'some\ntext', '\nvery binary\n' }, eval("getreg('*', 1, 1)"))
  end)

  it('autodetects regtype', function()
    command("let g:test_clip['*'] = ['linewise stuff','']")
    command("let g:test_clip['+'] = ['charwise','stuff']")
    eq('V', eval("getregtype('*')"))
    eq('v', eval("getregtype('+')"))
    insert('just some text')
    feed('"*p"+p')
    expect([[
      just some text
      lcharwise
      stuffinewise stuff]])
  end)

  it('support blockwise operations', function()
    insert([[
      much
      text]])
    command("let g:test_clip['*'] = [['very','block'],'b']")
    feed('gg"*P')
    expect([[
      very much
      blocktext]])
    eq('\0225', eval("getregtype('*')"))
    feed('gg4l<c-v>j4l"+ygg"+P')
    expect([[
       muchvery much
      ktextblocktext]])
    eq({ { ' much', 'ktext', '' }, 'b' }, eval("g:test_clip['+']"))
  end)

  it('supports setreg()', function()
    command('call setreg("*", "setted\\ntext", "c")')
    command('call setreg("+", "explicitly\\nlines", "l")')
    feed('"+P"*p')
    expect([[
        esetted
        textxplicitly
        lines
        ]])
    command('call setreg("+", "blocky\\nindeed", "b")')
    feed('"+p')
    expect([[
        esblockyetted
        teindeedxtxplicitly
        lines
        ]])
  end)

  it('supports :let @+ (issue #1427)', function()
    command("let @+ = 'some'")
    command("let @* = ' other stuff'")
    eq({ { 'some' }, 'v' }, eval("g:test_clip['+']"))
    eq({ { ' other stuff' }, 'v' }, eval("g:test_clip['*']"))
    feed('"+p"*p')
    expect('some other stuff')
    command("let @+ .= ' more'")
    feed('dd"+p')
    expect('some more')
  end)

  it('pastes unnamed register if the provider fails', function()
    insert('the text')
    feed('yy')
    command('let g:cliperror = 1')
    feed('"*p')
    expect([[
      the text
      the text]])
  end)

  describe('with clipboard=unnamed', function()
    -- the basic behavior of unnamed register should be the same
    -- even when handled by clipboard provider
    before_each(function()
      feed(':set clipboard=unnamed<cr>')
    end)

    it('works', function()
      basic_register_test()
    end)

    it('works with pure text clipboard', function()
      command('let g:cliplossy = 1')
      basic_register_test()

      -- The regtype of a yank is known, until the clipboard changes.
      feed('gg0<c-v>jy')
      eq('\0221', eval('getregtype("*")'))
      command("let g:test_clip['*'] = [['some', 'block', ''], 'b']")
      eq('V', eval('getregtype("*")'))
      feed('gg"_dGP')
      expect([[
        some
        block
        ]])
    end)

    it('links the "* and unnamed registers', function()
      -- with cb=unnamed, "* and unnamed will be the same register
      insert('some words')
      feed('^"*dwdw"*P')
      expect('words')
      eq({ { 'words' }, 'v' }, eval("g:test_clip['*']"))

      -- "+ shouldn't have changed
      eq({ '' }, eval("g:test_clip['+']"))

      command("let g:test_clip['*'] = ['linewise stuff','']")
      feed('p')
      expect([[
        words
        linewise stuff]])
    end)

    it('does not clobber "0 when pasting', function()
      insert('a line')
      feed('yy')
      command("let g:test_clip['*'] = ['b line','']")
      feed('"0pp"0p')
      expect([[
        a line
        a line
        b line
        a line]])
    end)

    it('supports v:register and getreg() without parameters', function()
      eq('*', eval('v:register'))
      command("let g:test_clip['*'] = [['some block',''], 'b']")
      eq('some block', eval('getreg()'))
      eq('\02210', eval('getregtype()'))
    end)

    it('yanks visual selection when pasting', function()
      insert('indeed visual')
      command("let g:test_clip['*'] = [['clipboard'], 'c']")
      feed('viwp')
      eq({ { 'visual' }, 'v' }, eval("g:test_clip['*']"))
      expect('indeed clipboard')

      -- explicit "* should do the same
      command("let g:test_clip['*'] = [['star'], 'c']")
      feed('viw"*p')
      eq({ { 'clipboard' }, 'v' }, eval("g:test_clip['*']"))
      expect('indeed star')
    end)

    it('unnamed operations work even if the provider fails', function()
      insert('the text')
      feed('yy')
      command('let g:cliperror = 1')
      feed('p')
      expect([[
        the text
        the text]])
    end)

    it('is updated on global changes', function()
      insert([[
	text
	match
	match
	text
      ]])
      command('g/match/d')
      eq('match\n', eval('getreg("*")'))
      feed('u')
      eval('setreg("*", "---")')
      command('g/test/')
      feed('<esc>')
      eq('---', eval('getreg("*")'))
    end)

    it('works in the cmdline window', function()
      feed('q:itext<esc>yy')
      eq({ { 'text', '' }, 'V' }, eval("g:test_clip['*']"))
      command("let g:test_clip['*'] = [['star'], 'c']")
      feed('p')
      eq('textstar', api.nvim_get_current_line())
    end)

    it('block paste works correctly', function()
      insert([[
        aabbcc
        ddeeff
      ]])
      feed('gg^<C-v>') -- Goto start of top line enter visual block mode
      feed('3ljy^k') -- yank 4x2 block & goto initial location
      feed('P') -- Paste it before cursor
      expect([[
        aabbaabbcc
        ddeeddeeff
      ]])
    end)

    it('block paste computes block width correctly #35034', function()
      insert('あいうえお')
      feed('0<C-V>ly')
      feed('P')
      expect('あいあいうえお')
      feed('A\nxxx\nxx<Esc>')
      feed('0<C-V>kkly')
      feed('P')
      expect([[
        あいあいあいうえお
        xxx xxx
        xx  xx]])
      feed('G0<C-V>ky')
      feed('P')
      expect([[
        あいあいあいうえお
        xxxx xxx
        xxx  xx]])
    end)
  end)

  describe('clipboard=unnamedplus', function()
    before_each(function()
      feed(':set clipboard=unnamedplus<cr>')
    end)

    it('links the "+ and unnamed registers', function()
      eq('+', eval('v:register'))
      insert('one two')
      feed('^"+dwdw"+P')
      expect('two')
      eq({ { 'two' }, 'v' }, eval("g:test_clip['+']"))

      -- "* shouldn't have changed
      eq({ '' }, eval("g:test_clip['*']"))

      command("let g:test_clip['+'] = ['three']")
      feed('p')
      expect('twothree')
    end)

    it('and unnamed, yanks to both', function()
      command('set clipboard=unnamedplus,unnamed')
      insert([[
        really unnamed
        text]])
      feed('ggdd"*p"+p')
      expect([[
        text
        really unnamed
        really unnamed]])
      eq({ { 'really unnamed', '' }, 'V' }, eval("g:test_clip['+']"))
      eq({ { 'really unnamed', '' }, 'V' }, eval("g:test_clip['*']"))

      -- unnamedplus takes precedence when pasting
      eq('+', eval('v:register'))
      command("let g:test_clip['+'] = ['the plus','']")
      command("let g:test_clip['*'] = ['the star','']")
      feed('p')
      expect([[
        text
        really unnamed
        really unnamed
        the plus]])
    end)

    it('is updated on global changes', function()
      insert([[
	text
	match
	match
	text
      ]])
      command('g/match/d')
      eq('match\n', eval('getreg("+")'))
      feed('u')
      eval('setreg("+", "---")')
      command('g/test/')
      feed('<esc>')
      eq('---', eval('getreg("+")'))
    end)
  end)

  it('sets v:register after startup', function()
    reset()
    eq('"', eval('v:register'))
    reset('--cmd', 'set clipboard=unnamed')
    eq('*', eval('v:register'))
  end)

  it('supports :put', function()
    insert('a line')
    command("let g:test_clip['*'] = ['some text']")
    command("let g:test_clip['+'] = ['more', 'text', '']")
    command(':put *')
    expect([[
    a line
    some text]])
    command(':put +')
    expect([[
    a line
    some text
    more
    text]])
  end)

  it('supports "+ and "* in registers', function()
    local screen = Screen.new(60, 10)
    feed(":let g:test_clip['*'] = ['some', 'star data','']<cr>")
    feed(":let g:test_clip['+'] = ['such', 'plus', 'stuff']<cr>")
    feed(':registers<cr>')
    screen:expect(
      [[
                                                                  |
      {0:~                                                           }|*2
      {4:                                                            }|
      :registers                                                  |
      {1:Type Name Content}                                           |
        l  "*   some{2:^J}star data{2:^J}                                 |
        c  "+   such{2:^J}plus{2:^J}stuff                                 |
        c  ":   let g:test_clip['+'] = ['such', 'plus', 'stuff']  |
      {3:Press ENTER or type command to continue}^                     |
    ]],
      {
        [0] = { bold = true, foreground = Screen.colors.Blue },
        [1] = { bold = true, foreground = Screen.colors.Fuchsia },
        [2] = { foreground = Screen.colors.Blue },
        [3] = { bold = true, foreground = Screen.colors.SeaGreen },
        [4] = { bold = true, reverse = true },
      }
    )
    feed('<cr>') -- clear out of Press ENTER screen
  end)

  it('can paste "* to the commandline', function()
    insert('s/s/t/')
    feed('gg"*y$:<c-r>*<cr>')
    expect('t/s/t/')
    command("let g:test_clip['*'] = ['s/s/u']")
    feed(':<c-r>*<cr>')
    expect('t/u/t/')
  end)

  it('supports :redir @*>', function()
    command("let g:test_clip['*'] = ['stuff']")
    command('redir @*>')
    -- it is made empty
    eq({ { '' }, 'v' }, eval("g:test_clip['*']"))
    feed(':let g:test = doesnotexist<cr>')
    feed('<cr>')
    eq(
      { {
        '',
        '',
        'E121: Undefined variable: doesnotexist',
      }, 'v' },
      eval("g:test_clip['*']")
    )
    feed(':echo "Howdy!"<cr>')
    eq({
      {
        '',
        '',
        'E121: Undefined variable: doesnotexist',
        '',
        'Howdy!',
      },
      'v',
    }, eval("g:test_clip['*']"))
  end)

  it('handles middleclick correctly', function()
    command('set mouse=a')

    local screen = Screen.new(30, 5)
    insert([[
      the source
      a target]])
    feed('gg"*ywwyw')
    -- clicking depends on the exact visual layout, so expect it:
    screen:expect([[
      the ^source                    |
      a target                      |
      {1:~                             }|*2
                                    |
    ]])

    feed('<MiddleMouse><0,1>')
    expect([[
      the source
      the a target]])

    -- on error, fall back to unnamed register
    command('let g:cliperror = 1')
    feed('<MiddleMouse><6,1>')
    expect([[
      the source
      the a sourcetarget]])
  end)

  it('setreg("*") with clipboard=unnamed #5646', function()
    source([=[
      function! Paste_without_yank(direction) range
        let [reg_save,regtype_save] = [getreg('*'), getregtype('*')]
        normal! gvp
        call setreg('*', reg_save, regtype_save)
      endfunction
      xnoremap p :call Paste_without_yank('p')<CR>
      set clipboard=unnamed
    ]=])
    insert('some words')
    feed('gg0yiw')
    feed('wviwp')
    expect('some some')
    eq('some', eval('getreg("*")'))
  end)

  it('does not fall back to unnamed register with getreg() #24257', function()
    eval('setreg("", "wrong")')
    command('let g:cliperror = 1')
    eq('', eval('getreg("*")'))
    eq('', eval('getreg("+")'))
  end)
end)
