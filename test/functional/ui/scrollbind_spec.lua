local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local describe, it, before_each = t.describe, t.it, t.before_each
local clear = n.clear
local Screen = require('test.functional.ui.screen')

before_each(clear)

describe('Scrollbind', function()
  local screen --- @type test.functional.ui.screen

  before_each(function()
    screen = Screen.new(40, 12)
  end)

  it('keeps diffs aligned when querying visible lines after a bound cursor moves', function()
    n.exec_lua(function()
      vim.o.scrolloff = 2
      vim.o.laststatus = 3
      vim.o.statusline = 'diff'
      vim.o.diffopt = 'internal,filler,foldcolumn:0,linematch:30'
      local lines = {}
      for i = 1, 40 do
        lines[i] = 'common ' .. i
      end
      vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
      vim.cmd('diffthis | setlocal nofoldenable')
      vim.cmd('rightbelow vnew')
      vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
      local added = {}
      for i = 1, 12 do
        added[i] = 'added ' .. i
      end
      vim.api.nvim_buf_set_lines(0, 20, 20, false, added)
      vim.cmd('diffthis | setlocal nofoldenable')
      vim.api.nvim_create_autocmd('CursorMoved', {
        callback = function()
          for _, win in ipairs(vim.api.nvim_list_wins()) do
            vim.api.nvim_win_call(win, function()
              vim.fn.line('w0')
              vim.fn.line('w$')
            end)
          end
        end,
      })
    end)

    local function query_visible_lines()
      n.exec_lua(function()
        for _, win in ipairs(vim.api.nvim_list_wins()) do
          vim.api.nvim_win_call(win, function()
            vim.fn.line('w0')
            vim.fn.line('w$')
          end)
        end
      end)
    end

    -- The bound cursor in the left window is below the visible filler.
    -- Reading its visible lines must not scroll that window to the cursor.
    n.feed('20Gzzj')
    query_visible_lines()
    screen:expect([[
      common 16          │common 16           |
      common 17          │common 17           |
      common 18          │common 18           |
      common 19          │common 19           |
      common 20          │common 20           |
      {23:-------------------}│{22:^added 1             }|
      {23:-------------------}│{22:added 2             }|
      {23:-------------------}│{22:added 3             }|
      {23:-------------------}│{22:added 4             }|
      {23:-------------------}│{22:added 5             }|
      {3:diff                                    }|
                                              |
    ]])

    n.feed('k')
    query_visible_lines()
    screen:expect([[
      common 16          │common 16           |
      common 17          │common 17           |
      common 18          │common 18           |
      common 19          │common 19           |
      common 20          │^common 20           |
      {23:-------------------}│{22:added 1             }|
      {23:-------------------}│{22:added 2             }|
      {23:-------------------}│{22:added 3             }|
      {23:-------------------}│{22:added 4             }|
      {23:-------------------}│{22:added 5             }|
      {3:diff                                    }|
                                              |
    ]])

    screen:try_resize(40, 16)
    query_visible_lines()
    screen:expect([[
      common 14          │common 14           |
      common 15          │common 15           |
      common 16          │common 16           |
      common 17          │common 17           |
      common 18          │common 18           |
      common 19          │common 19           |
      common 20          │^common 20           |
      {23:-------------------}│{22:added 1             }|
      {23:-------------------}│{22:added 2             }|
      {23:-------------------}│{22:added 3             }|
      {23:-------------------}│{22:added 4             }|
      {23:-------------------}│{22:added 5             }|
      {23:-------------------}│{22:added 6             }|
      {23:-------------------}│{22:added 7             }|
      {3:diff                                    }|
                                              |
    ]])

    -- Editing the diff must still recompute filler and keep the panes aligned.
    n.feed('onew<Esc>')
    query_visible_lines()
    screen:expect([[
      common 14          │common 14           |
      common 15          │common 15           |
      common 16          │common 16           |
      common 17          │common 17           |
      common 18          │common 18           |
      common 19          │common 19           |
      common 20          │common 20           |
      {23:-------------------}│{22:ne^w                 }|
      {23:-------------------}│{22:added 1             }|
      {23:-------------------}│{22:added 2             }|
      {23:-------------------}│{22:added 3             }|
      {23:-------------------}│{22:added 4             }|
      {23:-------------------}│{22:added 5             }|
      {23:-------------------}│{22:added 6             }|
      {3:diff                                    }|
                                              |
    ]])
  end)

  it('realigns a replaced diff buffer when the current view stays put', function()
    local left, replacement = unpack(n.exec_lua(function()
      vim.o.diffopt = 'internal,filler,context:6,foldcolumn:0'
      vim.o.wrap = false
      local original = {} --- @type string[]
      for i = 1, 180 do
        original[i] = ('line %03d '):format(i) .. ('text '):rep(10)
      end

      -- Put a one-line hunk between two larger hunks. Their six lines of
      -- context keep line 80 visible once it matches on both sides.
      local working = vim.deepcopy(original)
      for i = 48, 75 do
        working[i] = 'change ' .. original[i]
      end
      for i = 85, 115 do
        working[i] = 'change ' .. original[i]
      end
      working[80] = 'isolated change ' .. original[80]

      local api = vim.api
      local right = api.nvim_get_current_win()
      api.nvim_buf_set_lines(0, 0, -1, false, working)
      vim.cmd('leftabove vnew')
      local left = api.nvim_get_current_win()
      api.nvim_buf_set_lines(0, 0, -1, false, original)
      vim.cmd.diffthis()

      -- The replacement matches the right buffer at line 80.
      original[80] = working[80]
      local replacement = api.nvim_create_buf(false, true)
      api.nvim_buf_set_lines(replacement, 0, -1, false, original)

      api.nvim_set_current_win(right)
      vim.cmd.diffthis()
      return { left, replacement }
    end))

    -- Center the right window on the one-line hunk and check that both views are aligned.
    n.feed('80Gzz12zl')
    local view = n.fn.winsaveview()
    t.neq(1, view.topline)
    t.eq(12, view.leftcol)
    t.eq(view.topline, n.fn.line('w0', left))

    -- Rebuild the diff with a fresh buffer on the left while the right window stays current.
    n.exec_lua(function(win, buf)
      vim.cmd.diffoff()
      vim.api.nvim_win_call(win, vim.cmd.diffoff)
      vim.api.nvim_win_set_buf(win, buf)
      vim.api.nvim_win_call(win, vim.cmd.diffthis)
      vim.cmd.diffthis()
      vim.cmd.diffupdate()
    end, left, replacement)

    -- :diffupdate realigns both axes to the right window's original view.
    local left_view = n.exec_lua(function(win)
      return vim.api.nvim_win_call(win, vim.fn.winsaveview)
    end, left)
    t.eq(view.topline, left_view.topline)
    t.eq(view.leftcol, left_view.leftcol)
    t.eq(view.topline, n.fn.line('w0'))
    t.eq(view.leftcol, n.fn.winsaveview().leftcol)
  end)

  it('realigns identical diff buffers after a buffer switch', function()
    local left, middle, replacement = unpack(n.exec_lua(function()
      vim.o.diffopt = 'internal,filler,foldcolumn:0'
      vim.o.mouse = 'a'
      vim.opt.scrollopt:append('hor')
      local api = vim.api
      local lines = {}
      for i = 1, 60 do
        lines[i] = ('line %02d '):format(i) .. ('text '):rep(10)
      end

      local right = api.nvim_get_current_win()
      api.nvim_buf_set_lines(0, 0, -1, false, lines)
      vim.cmd('leftabove vnew')
      local middle = api.nvim_get_current_win()
      local original = api.nvim_get_current_buf()
      api.nvim_buf_set_lines(0, 0, -1, false, lines)
      vim.cmd('diffthis | setlocal nofoldenable')

      -- Save diff window options for both buffers in the middle window.
      local replacement = api.nvim_create_buf(true, false)
      api.nvim_buf_set_lines(replacement, 0, -1, false, lines)
      vim.cmd.buffer(replacement)
      vim.cmd('diffthis | setlocal nofoldenable')
      vim.cmd.buffer(original)

      vim.cmd('leftabove vnew')
      local left = api.nvim_get_current_win()
      api.nvim_buf_set_lines(0, 0, -1, false, lines)
      vim.cmd('diffthis | setlocal nofoldenable')
      api.nvim_set_current_win(right)
      vim.cmd('diffthis | setlocal nofoldenable')
      return { left, middle, replacement }
    end))

    n.feed('30Gzz12zl')
    local view = n.fn.winsaveview()
    t.neq(1, view.topline)
    t.eq(12, view.leftcol)

    -- Leave a separate horizontal offset in the left window.
    n.api.nvim_input_mouse('wheel', 'right', '', 0, 3, 5)
    n.poke_eventloop()
    local leftcol = n.exec_lua(function(win)
      return vim.api.nvim_win_call(win, vim.fn.winsaveview).leftcol
    end, left)
    t.neq(view.leftcol, leftcol)

    -- Replace the buffer in the middle window while the right stays current.
    n.exec_lua(function(win, buf)
      vim.api.nvim_win_call(win, function()
        vim.cmd.buffer(buf)
      end)
    end, middle, replacement)

    n.poke_eventloop()
    t.eq(view.topline, n.fn.line('w0', middle))
    local actual_leftcol = n.exec_lua(function(win)
      return vim.api.nvim_win_call(win, vim.fn.winsaveview).leftcol
    end, left)
    t.eq(leftcol, actual_leftcol)
    local right_view = n.fn.winsaveview()
    t.eq(view.topline, right_view.topline)
    t.eq(view.leftcol, right_view.leftcol)
  end)

  it('preserves horizontal offsets across tab switches and repeated :diffthis', function()
    local left = n.exec_lua(function()
      vim.o.mouse = 'a'
      vim.o.scrollopt = 'ver,hor,jump'
      vim.o.diffopt = 'internal,filler,foldcolumn:0'
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { ('right '):rep(20) })
      vim.cmd('leftabove vnew')
      local left = vim.api.nvim_get_current_win()
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { ('left '):rep(20) })
      vim.cmd.diffthis()
      vim.cmd.wincmd('p')
      vim.cmd.diffthis()
      return left
    end)

    local function left_offset()
      return n.exec_lua(function(win)
        return vim.api.nvim_win_call(win, function()
          return vim.fn.winsaveview().leftcol
        end)
      end, left)
    end

    n.feed(':tabnew<CR>gT')
    n.api.nvim_input_mouse('wheel', 'right', '', 0, 3, 5)
    n.poke_eventloop()
    local offset = left_offset()
    t.neq(0, offset)
    t.eq(0, n.fn.winsaveview().leftcol)

    n.feed('gtgT')
    n.poke_eventloop()
    t.eq(offset, left_offset())
    t.eq(0, n.fn.winsaveview().leftcol)

    n.feed(':diffthis<CR>')
    n.poke_eventloop()
    t.eq(offset, left_offset())
    t.eq(0, n.fn.winsaveview().leftcol)
  end)

  it('works with one buffer with virtual lines', function()
    n.exec_lua(function()
      local lines = {} --- @type string[]

      for i = 1, 20 do
        lines[i] = tostring(i * 2 - 1)
      end

      local ns = vim.api.nvim_create_namespace('test')

      vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
      vim.bo.buftype = 'nofile'

      for i in ipairs(lines) do
        vim.api.nvim_buf_set_extmark(0, ns, i - 1, 0, {
          virt_lines = { { { tostring(2 * i) .. ' v' } } },
        })
      end

      vim.wo.scrollbind = true
      vim.cmd.vsplit()
      vim.wo.scrollbind = true
    end)

    n.feed('<C-d>')

    t.eq(5, n.api.nvim_get_option_value('scroll', {}))

    screen:expect({
      grid = [[
        6 v                 │6 v                |
        7                   │7                  |
        8 v                 │8 v                |
        9                   │9                  |
        10 v                │10 v               |
        ^11                  │11                 |
        12 v                │12 v               |
        13                  │13                 |
        14 v                │14 v               |
        15                  │15                 |
        {3:[Scratch]            }{2:[Scratch]          }|
                                                |
      ]],
    })

    n.feed('<C-u>')

    local line1_grid = [[
      ^1                   │1                  |
      2 v                 │2 v                |
      3                   │3                  |
      4 v                 │4 v                |
      5                   │5                  |
      6 v                 │6 v                |
      7                   │7                  |
      8 v                 │8 v                |
      9                   │9                  |
      10 v                │10 v               |
      {3:[Scratch]            }{2:[Scratch]          }|
                                              |
    ]]

    screen:expect({ grid = line1_grid })

    n.api.nvim_set_option_value('scroll', 6, {})

    n.feed('<C-d>')

    screen:expect({
      grid = [[
        7                   │7                  |
        8 v                 │8 v                |
        9                   │9                  |
        10 v                │10 v               |
        11                  │11                 |
        12 v                │12 v               |
        ^13                  │13                 |
        14 v                │14 v               |
        15                  │15                 |
        16 v                │16 v               |
        {3:[Scratch]            }{2:[Scratch]          }|
                                                |
      ]],
    })

    n.feed('<C-u>')

    screen:expect({ grid = line1_grid })
  end)

  it('works with two buffers with virtual lines on one side', function()
    n.exec_lua(function()
      local lines = {} --- @type string[]

      for i = 1, 20 do
        lines[i] = tostring(i)
      end

      local ns = vim.api.nvim_create_namespace('test')

      vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
      vim.bo.buftype = 'nofile'

      vim.wo.scrollbind = true
      vim.cmd.vnew()

      lines = {} --- @type string[]

      for i = 1, 20 do
        lines[i] = tostring(i + (i > 3 and 4 or 0))
      end
      vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
      vim.bo.buftype = 'nofile'

      vim.api.nvim_buf_set_extmark(0, ns, 2, 0, {
        virt_lines = {
          { { '4 v' } },
          { { '5 v' } },
          { { '6 v' } },
          { { '7 v' } },
        },
      })

      vim.wo.scrollbind = true
    end)

    n.feed('<C-d>')

    t.eq(5, n.api.nvim_get_option_value('scroll', {}))

    screen:expect({
      grid = [[
        6 v                 │6                  |
        7 v                 │7                  |
        8                   │8                  |
        9                   │9                  |
        ^10                  │10                 |
        11                  │11                 |
        12                  │12                 |
        13                  │13                 |
        14                  │14                 |
        15                  │15                 |
        {3:[Scratch]            }{2:[Scratch]          }|
                                                |
      ]],
    })

    n.feed('<C-u>')

    local line1_grid = [[
      ^1                   │1                  |
      2                   │2                  |
      3                   │3                  |
      4 v                 │4                  |
      5 v                 │5                  |
      6 v                 │6                  |
      7 v                 │7                  |
      8                   │8                  |
      9                   │9                  |
      10                  │10                 |
      {3:[Scratch]            }{2:[Scratch]          }|
                                              |
    ]]

    screen:expect({ grid = line1_grid })

    n.api.nvim_set_option_value('scroll', 6, {})

    n.feed('<C-d>')

    screen:expect({
      grid = [[
        7 v                 │7                  |
        8                   │8                  |
        9                   │9                  |
        10                  │10                 |
        ^11                  │11                 |
        12                  │12                 |
        13                  │13                 |
        14                  │14                 |
        15                  │15                 |
        16                  │16                 |
        {3:[Scratch]            }{2:[Scratch]          }|
                                                |
      ]],
    })

    n.feed('<C-u>')

    screen:expect({ grid = line1_grid })

    -- Note: not the same as n.feed('4<C-e>')
    n.feed('<C-e>')
    n.feed('<C-e>')
    n.feed('<C-e>')
    n.feed('<C-e>')

    screen:expect({
      grid = [[
        5 v                 │5                  |
        6 v                 │6                  |
        7 v                 │7                  |
        ^8                   │8                  |
        9                   │9                  |
        10                  │10                 |
        11                  │11                 |
        12                  │12                 |
        13                  │13                 |
        14                  │14                 |
        {3:[Scratch]            }{2:[Scratch]          }|
                                                |
      ]],
    })

    n.feed('<C-e>')

    screen:expect({
      grid = [[
        6 v                 │6                  |
        7 v                 │7                  |
        ^8                   │8                  |
        9                   │9                  |
        10                  │10                 |
        11                  │11                 |
        12                  │12                 |
        13                  │13                 |
        14                  │14                 |
        15                  │15                 |
        {3:[Scratch]            }{2:[Scratch]          }|
                                                |
      ]],
    })

    n.feed('<C-y>')
    n.feed('<C-y>')

    screen:expect({
      grid = [[
        4 v                 │4                  |
        5 v                 │5                  |
        6 v                 │6                  |
        7 v                 │7                  |
        ^8                   │8                  |
        9                   │9                  |
        10                  │10                 |
        11                  │11                 |
        12                  │12                 |
        13                  │13                 |
        {3:[Scratch]            }{2:[Scratch]          }|
                                                |
      ]],
    })
  end)

  it('works with buffers of different lengths', function()
    n.exec_lua(function()
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { '1', '2', '3' })
      vim.bo.buftype = 'nofile'

      vim.wo.scrollbind = true
      vim.cmd.vnew()

      local lines = {} --- @type string[]

      for i = 1, 50 do
        lines[i] = tostring(i)
      end

      vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
      vim.bo.buftype = 'nofile'
      vim.wo.scrollbind = true
    end)

    n.feed('10<C-e>')

    screen:expect({
      grid = [[
        ^11                  │3                  |
        12                  │{1:~                  }|
        13                  │{1:~                  }|
        14                  │{1:~                  }|
        15                  │{1:~                  }|
        16                  │{1:~                  }|
        17                  │{1:~                  }|
        18                  │{1:~                  }|
        19                  │{1:~                  }|
        20                  │{1:~                  }|
        {3:[Scratch]            }{2:[Scratch]          }|
                                                |
      ]],
    })

    n.feed('<C-y>')

    screen:expect({
      grid = [[
        10                  │3                  |
        ^11                  │{1:~                  }|
        12                  │{1:~                  }|
        13                  │{1:~                  }|
        14                  │{1:~                  }|
        15                  │{1:~                  }|
        16                  │{1:~                  }|
        17                  │{1:~                  }|
        18                  │{1:~                  }|
        19                  │{1:~                  }|
        {3:[Scratch]            }{2:[Scratch]          }|
                                                |
      ]],
    })
  end)

  it('works with buffers of different lengths and virtual lines', function()
    n.exec_lua(function()
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { '1', '5', '6' })

      local ns = vim.api.nvim_create_namespace('test')
      vim.api.nvim_buf_set_extmark(0, ns, 0, 0, {
        virt_lines = {
          { { '2 v' } },
          { { '3 v' } },
          { { '4 v' } },
        },
      })

      vim.bo.buftype = 'nofile'

      vim.wo.scrollbind = true
      vim.cmd.vnew()

      local lines = {} --- @type string[]

      for i = 1, 50 do
        lines[i] = tostring(i)
      end

      vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
      vim.bo.buftype = 'nofile'
      vim.wo.scrollbind = true
    end)

    n.feed('<C-e>')
    n.feed('<C-e>')
    screen:expect({
      grid = [[
        ^3                   │3 v                |
        4                   │4 v                |
        5                   │5                  |
        6                   │6                  |
        7                   │{1:~                  }|
        8                   │{1:~                  }|
        9                   │{1:~                  }|
        10                  │{1:~                  }|
        11                  │{1:~                  }|
        12                  │{1:~                  }|
        {3:[Scratch]            }{2:[Scratch]          }|
                                                |
      ]],
    })

    n.feed('8<C-e>')

    screen:expect({
      grid = [[
        ^11                  │6                  |
        12                  │{1:~                  }|
        13                  │{1:~                  }|
        14                  │{1:~                  }|
        15                  │{1:~                  }|
        16                  │{1:~                  }|
        17                  │{1:~                  }|
        18                  │{1:~                  }|
        19                  │{1:~                  }|
        20                  │{1:~                  }|
        {3:[Scratch]            }{2:[Scratch]          }|
                                                |
      ]],
    })

    n.feed('<C-y>')
    n.feed('<C-y>')
    n.feed('<C-y>')
    n.feed('<C-y>')
    n.feed('<C-y>')

    t.eq(6, n.exec_lua [[return vim.fn.line('w0', 1001)]])
    t.eq(3, n.exec_lua [[return vim.fn.line('w0', 1000)]])

    screen:expect({
      grid = [[
        6                   │6                  |
        7                   │{1:~                  }|
        8                   │{1:~                  }|
        9                   │{1:~                  }|
        10                  │{1:~                  }|
        ^11                  │{1:~                  }|
        12                  │{1:~                  }|
        13                  │{1:~                  }|
        14                  │{1:~                  }|
        15                  │{1:~                  }|
        {3:[Scratch]            }{2:[Scratch]          }|
                                                |
      ]],
    })

    n.feed('<C-y>')
    n.feed('<C-y>')
    n.feed('<C-y>')

    screen:expect({
      grid = [[
        3                   │3 v                |
        4                   │4 v                |
        5                   │5                  |
        6                   │6                  |
        7                   │{1:~                  }|
        8                   │{1:~                  }|
        9                   │{1:~                  }|
        10                  │{1:~                  }|
        ^11                  │{1:~                  }|
        12                  │{1:~                  }|
        {3:[Scratch]            }{2:[Scratch]          }|
                                                |
      ]],
    })
  end)
end)
