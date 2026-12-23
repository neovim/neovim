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
    n.clear {
      args_rm = { '-u' },
      args = { '--clean', '--cmd', "lua require('nvim.matchit').enable()" },
    }
  end)

  --- Checks the position after typing the keys at each position in turn.
  --- @param keys string
  --- @param positions [integer, integer][]
  local function check(keys, positions)
    for i, pos in ipairs(positions) do
      api.nvim_win_set_cursor(0, pos)
      feed(keys)
      eq(positions[i % #positions + 1], api.nvim_win_get_cursor(0))
    end
  end

  it('replaces the Vimscript plugin', function()
    eq('Go to the next matching delimiter', fn.maparg('%', 'n', false, true).desc)
    eq('', fn.maparg('<Plug>(MatchitNormalForward)', 'n'))
    n.clear { args_rm = { '-u' }, args = { '--clean' } }
    eq('<Plug>(MatchitNormalForward)', fn.maparg('%', 'n'))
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
    for _, item in ipairs({
      { { 1, 0 }, { 2, 2 } },
      { { 1, 14 }, { 1, 16 } },
      { { 3, 0 }, { 3, 0 } },
    }) do
      api.nvim_win_set_cursor(0, item[1])
      feed('%')
      eq(item[2], api.nvim_win_get_cursor(0))
    end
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
    edit('100%', { 1, 0 })
    eq({ 3, 0 }, api.nvim_win_get_cursor(0))
  end)
end)
