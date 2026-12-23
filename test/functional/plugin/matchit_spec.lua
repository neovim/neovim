local n = require('test.functional.testnvim')()
local t = require('test.testutil')

local describe, it, before_each = t.describe, t.it, t.before_each
local api = n.api
local command = n.command
local eq = t.eq
local feed = n.feed
local fn = n.fn

describe('nvim.matchit', function()
  before_each(function()
    n.clear { args_rm = { '-u' }, args = { '--clean' } }
  end)

  --- @param keys string
  --- @param from [integer, integer]
  --- @param to [integer, integer]
  local function jump(keys, from, to)
    api.nvim_win_set_cursor(0, from)
    feed(keys)
    eq(to, api.nvim_win_get_cursor(0))
  end

  --- Checks the position after typing the keys at each position in turn.
  --- @param keys string
  --- @param positions [integer, integer][]
  local function check(keys, positions)
    for i, pos in ipairs(positions) do
      jump(keys, pos, positions[i % #positions + 1])
    end
  end

  it('can be disabled or replaced by the Vimscript plugin', function()
    eq('Go to the next matching delimiter', fn.maparg('%', 'n', false, true).desc)
    command('MatchDisable')
    eq('', fn.maparg('%', 'n'))
    eq('', fn.maparg('a%', 'x'))
    command('MatchEnable')
    eq('<Plug>(MatchitNormalForward)', fn.maparg('%', 'n'))
    eq('<Plug>(MatchitVisualTextObject)', fn.maparg('a%', 'x'))

    n.clear { args_rm = { '-u' }, args = { '--clean', '--cmd', 'packadd matchit' } }
    eq(2, fn.exists(':MatchDebug'))
    eq(nil, fn.maparg('%', 'n', false, true).desc)
  end)

  it('cycles through words', function()
    command('setfiletype lua')
    api.nvim_buf_set_lines(0, 0, -1, true, {
      'if a then',
      '  if b then c("end") end -- end',
      'elseif d then',
      'else',
      'end',
    })
    check('%', { { 1, 0 }, { 3, 0 }, { 4, 0 }, { 5, 0 } })
    check('g%', { { 1, 0 }, { 5, 0 }, { 4, 0 }, { 3, 0 } })
    check('%', { { 2, 2 }, { 2, 21 } })
  end)

  it('matches the text in b:match_words with "\\1"', function()
    command('setfiletype html')
    api.nvim_buf_set_lines(0, 0, -1, true, { '<b id="1">', '<big>', '</big>', '</b>' })
    check('%', { { 1, 1 }, { 4, 1 } })
    check('%', { { 2, 1 }, { 3, 1 } })
    -- Brackets and longer delimiters that contain them.
    check('%', { { 1, 0 }, { 1, 9 } })
    api.nvim_buf_set_lines(0, 0, -1, true, { '<!-- a', '-->' })
    check('%', { { 1, 0 }, { 2, 0 } })
    -- "[" is not special in b:match_words.
    command('setlocal filetype=clojure')
    api.nvim_buf_set_lines(0, 0, -1, true, { '(f [a] b)' })
    check('%', { { 1, 3 }, { 1, 5 } })
  end)

  it('finds the first delimiter after the cursor', function()
    command('setfiletype vim')
    api.nvim_buf_set_lines(0, 0, -1, true, { '  function Foo(a)', '  endfunction', 'x )' })
    jump('%', { 1, 0 }, { 2, 2 })
    jump('%', { 1, 14 }, { 1, 16 })
    jump('%', { 3, 0 }, { 3, 0 })
  end)

  it('works with operators, Visual mode and a count', function()
    command('setfiletype lua')
    local lines = { 'x if a then', 'else', 'end y' }
    local function edit(keys, pos)
      api.nvim_buf_set_lines(0, 0, -1, true, lines)
      api.nvim_win_set_cursor(0, pos)
      feed(keys)
      return api.nvim_buf_get_lines(0, 0, -1, true)
    end
    eq({ 'x  y' }, edit('dg%', { 1, 2 }))
    eq({ 'x  y' }, edit('d%', { 3, 2 }))
    eq({ 'x nd y' }, edit('vg%d', { 1, 2 }))
    eq({ '' }, edit('dVg%', { 1, 2 }))
    edit('100%', { 1, 0 })
    eq({ 3, 0 }, api.nvim_win_get_cursor(0))
  end)

  it('jumps to outer delimiters', function()
    command('setfiletype lua')
    local lines = { 'do', '  if a then', '    f(b, "if")', '  else', '    c()', '  end', 'end' }
    api.nvim_buf_set_lines(0, 0, -1, true, lines)
    jump('[%', { 3, 6 }, { 3, 5 })
    jump('2[%', { 3, 6 }, { 2, 2 })
    jump('3[%', { 3, 6 }, { 1, 0 })
    -- Goes as far as possible.
    jump('9[%', { 3, 6 }, { 1, 0 })
    jump(']%', { 3, 6 }, { 3, 13 })
    jump('2]%', { 3, 6 }, { 4, 2 })
    jump('[%', { 5, 4 }, { 4, 2 })
    jump('2[%', { 5, 4 }, { 2, 2 })
    jump(']%', { 5, 4 }, { 6, 2 })
    jump('9]%', { 5, 4 }, { 7, 0 })
    jump(']%', { 7, 0 }, { 7, 0 })
  end)

  it('selects to outer delimiters', function()
    command('setfiletype lua')
    api.nvim_buf_set_lines(0, 0, -1, true, { 'x do if a then b else (c) end end y' })
    for keys, expected in pairs({
      ['va%'] = '(c)',
      ['va%a%'] = 'else (c) end',
      ['va%a%a%'] = 'if a then b else (c) end end',
      ['va%a%a%a%'] = 'do if a then b else (c) end end',
      ['va%a%a%a%a%'] = 'do if a then b else (c) end end',
    }) do
      api.nvim_win_set_cursor(0, { 1, 23 })
      feed(keys)
      eq(
        { expected },
        n.exec_lua("return vim.fn.getregion(vim.fn.getpos('v'), vim.fn.getpos('.'))")
      )
      feed('<Esc>')
    end
  end)

  it('uses b:match_skip and an expression in b:match_words', function()
    command([[let b:match_words = "join(['foo', 'bar'], nr2char(58))"]])
    command([[let b:match_skip = 'r:#']])
    api.nvim_buf_set_lines(0, 0, -1, true, { 'foo', '# bar', 'bar' })
    check('%', { { 1, 0 }, { 3, 0 } })
    command([[let b:match_skip = 'R:#']])
    api.nvim_buf_set_lines(0, 0, -1, true, { '# foo', 'bar', '# bar' })
    check('%', { { 1, 2 }, { 3, 2 } })
    -- Case is ignored only with b:match_ignorecase.
    api.nvim_buf_set_lines(0, 0, -1, true, { '# FOO', '# bar' })
    check('%', { { 1, 2 } })
    command('let b:match_ignorecase = 1')
    check('%', { { 1, 2 }, { 2, 2 } })
  end)
end)
