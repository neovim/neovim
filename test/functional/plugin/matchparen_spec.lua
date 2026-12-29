local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local Screen = require('test.functional.ui.screen')

local describe, it, before_each = t.describe, t.it, t.before_each
local clear = n.clear
local command = n.command
local api = n.api
local feed = n.feed
local eq = t.eq

describe('matchparen', function()
  local screen --- @type test.functional.ui.screen

  before_each(function()
    clear { args = { '-u', 'NORC' } }
    screen = Screen.new(20, 5)
    screen:set_default_attr_ids({
      [0] = { bold = true, foreground = 255 },
      [1] = { bold = true },
    })
  end)

  it('uses correct column after i_<Up>. Vim patch 7.4.1296', function()
    command('set noautoindent nosmartindent nocindent laststatus=0')
    eq(1, api.nvim_get_var('loaded_matchparen'))
    feed('ivoid f_test()<cr>')
    feed('{<cr>')
    feed('}')

    -- critical part: up + cr should result in an empty line in between the
    -- brackets... if the bug is there, the empty line will be before the '{'
    feed('<up>')
    feed('<cr>')

    screen:expect([[
      void f_test()       |
      {                   |
      ^                    |
      }                   |
      {1:-- INSERT --}        |
    ]])
  end)

  it(':NoMatchParen, :DoMatchParen', function()
    api.nvim_buf_set_lines(0, 0, -1, false, { '(a)' })
    command('split')
    local function count()
      n.poke_eventloop()
      return vim.tbl_map(function(win)
        return #n.fn.getmatches(win)
      end, api.nvim_list_wins())
    end
    feed('l$')
    eq({ 1, 0 }, count())
    command('NoMatchParen')
    eq({ 0, 0 }, count())
    feed('0')
    eq({ 0, 0 }, count())
    command('DoMatchParen')
    eq({ 1, 1 }, count())
    feed('l')
    eq({ 0, 1 }, count())
    feed('l')
    eq({ 1, 1 }, count())
  end)

  it('matches treesitter pairs in another window', function()
    api.nvim_buf_set_lines(0, 0, -1, false, { 'print(")(abc)")', '-- (comment)' })
    n.exec_lua(function()
      vim.treesitter.start(0, 'lua')
    end)
    local win = api.nvim_get_current_win()
    command('new')
    for _, case in ipairs({
      { { 1, 5 }, { { 1, 6, 1 }, { 1, 15, 1 } } },
      { { 1, 8 }, { { 1, 9, 1 }, { 1, 13, 1 } } },
      { { 1, 12 }, { { 1, 13, 1 }, { 1, 9, 1 } } },
      { { 2, 3 }, { { 2, 4, 1 }, { 2, 12, 1 } } },
      { { 2, 11 }, { { 2, 12, 1 }, { 2, 4, 1 } } },
    }) do
      api.nvim_win_set_cursor(win, case[1])
      eq(
        case[2],
        n.exec_lua(function(target_win)
          require('nvim.matchparen').highlight_matching_pair(target_win)
          local match = vim.fn.getmatches(target_win)[1]
          return { match.pos1, match.pos2 }
        end, win)
      )
    end
  end)

  it('uses the treesitter tree', function()
    -- The bracket in the macro is not in a string or comment.
    api.nvim_buf_set_lines(0, 0, -1, false, { 'void f(void) {', '#define X {', '}' })
    n.exec_lua(function()
      vim.treesitter.start(0, 'c')
      vim.treesitter.get_parser():parse(true)
    end)
    --- @return integer[][]
    local function highlighted(row, col)
      api.nvim_win_set_cursor(0, { row, col })
      return n.exec_lua(function()
        require('nvim.matchparen').highlight_matching_pair()
        local match = vim.fn.getmatches()[1] or {}
        return { match.pos1, match.pos2 }
      end)
    end
    eq({ { 1, 14, 1 }, { 3, 1, 1 } }, highlighted(1, 13))
    eq({ { 3, 1, 1 }, { 1, 14, 1 } }, highlighted(3, 0))
    -- Only 'matchpairs' are highlighted.
    command('set matchpairs=(:)')
    eq({}, highlighted(1, 13))
  end)
end)
