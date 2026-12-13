local n = require('test.functional.testnvim')()
local t = require('test.testutil')
local Screen = require('test.functional.ui.screen')

local describe, it, before_each = t.describe, t.it, t.before_each
local eq = t.eq
local api = n.api
local clear = n.clear
local command = n.command
local exec_lua = n.exec_lua
local feed = n.feed
local fn = n.fn

--- Cursor line of window `win` (0 = current).
local function cursor(win)
  return api.nvim_win_get_cursor(win or 0)[1]
end

--- First displayed line of window `win` (nil = current).
local function topline(win)
  return win and fn.line('w0', win) or fn.line('w0')
end

--- Fill the current buffer with "line 1" .. "line n" and park the cursor on line 1.
local function fill(n_lines)
  local lines = {}
  for i = 1, n_lines do
    lines[i] = 'line ' .. i
  end
  api.nvim_buf_set_lines(0, 0, -1, true, lines)
  api.nvim_win_set_cursor(0, { 1, 0 })
end

describe("'decouplecursor'", function()
  local screen

  before_each(function()
    clear()
    screen = Screen.new(40, 8)
  end)

  describe('vertical scrolling', function()
    before_each(function()
      fill(60)
      command('set decouplecursor')
    end)

    it('CTRL-E leaves the cursor behind', function()
      feed('<C-e><C-e><C-e>')
      eq(4, topline())
      eq(1, cursor())
    end)

    it('CTRL-Y leaves the cursor behind', function()
      api.nvim_win_set_cursor(0, { 60, 0 })
      feed('zb')
      local before = topline()
      feed('<C-y><C-y><C-y>')
      eq(before - 3, topline())
      eq(60, cursor())
    end)

    it('mouse wheel leaves the cursor behind', function()
      api.nvim_input_mouse('wheel', 'down', '', 0, 0, 0)
      t.neq(1, topline())
      eq(1, cursor())
    end)

    it("ignores 'scrolloff' while scrolling", function()
      command('set scrolloff=5')
      feed('<C-e><C-e><C-e>')
      eq(4, topline())
      eq(1, cursor())
    end)

    it('a motion scrolls the view back onto the cursor', function()
      feed('<C-e><C-e><C-e>')
      eq(1, cursor())
      feed('j')
      eq(1, topline())
      eq(2, cursor())
    end)

    it('repeated scrolling keeps accumulating', function()
      feed('<C-e><C-e><C-e><C-e><C-e><C-e>')
      eq(7, topline())
      eq(1, cursor())
    end)

    it('is off by default: CTRL-E drags the cursor along', function()
      command('set nodecouplecursor')
      feed('<C-e><C-e><C-e>')
      eq(4, topline())
      eq(4, cursor())
    end)
  end)

  -- CTRL-F/B/D/U reposition the cursor as part of the command, so they are
  -- documented as unaffected by the option.
  describe('paging commands are unaffected', function()
    before_each(function()
      fill(200)
      command('set decouplecursor')
    end)

    for _, key in ipairs({ '<C-f>', '<C-d>' }) do
      it(key .. ' still moves the cursor into view', function()
        feed(key)
        local tl, cl = topline(), cursor()
        t.neq(1, tl)
        t.ok(cl >= tl, 'cursor ' .. cl .. ' should be at or below topline ' .. tl, '')
        t.ok(cl < tl + 7, 'cursor ' .. cl .. ' should be within the view', '')
      end)
    end

    for _, key in ipairs({ '<C-b>', '<C-u>' }) do
      it(key .. ' still moves the cursor into view', function()
        api.nvim_win_set_cursor(0, { 200, 0 })
        feed('zb')
        feed(key)
        local tl, cl = topline(), cursor()
        t.ok(cl >= tl, 'cursor ' .. cl .. ' should be at or below topline ' .. tl, '')
        t.ok(cl < tl + 7, 'cursor ' .. cl .. ' should be within the view', '')
      end)
    end
  end)

  describe('off-view cursor rendering', function()
    before_each(function()
      fill(60)
      command('set decouplecursor')
    end)

    it('signals the "decoupled" cursor mode while off-view and restores it after', function()
      -- The cursor is clamped to the edge it went off (so every consumer of
      -- w_wrow stays in bounds), the "decoupled" mode is signalled, and an
      -- arrow is drawn into that same cell -- the UI cursor sits on it, so a
      -- terminal renders it inverted.
      feed('<C-e><C-e>')
      screen:expect({
        grid = [[
        {2:^↑}ine 3                                  |
        line 4                                  |
        line 5                                  |
        line 6                                  |
        line 7                                  |
        line 8                                  |
        line 9                                  |
                                                |
      ]],
        mode = 'decoupled',
      })
      feed('<C-y><C-y>')
      screen:expect({
        grid = [[
        ^line 1                                  |
        line 2                                  |
        line 3                                  |
        line 4                                  |
        line 5                                  |
        line 6                                  |
        line 7                                  |
                                                |
      ]],
        mode = 'normal',
      })
    end)

    it('clamps the drawn cursor to the bottom edge when the cursor is below', function()
      -- Scroll the cursor off the bottom: w_wrow would otherwise count past
      -- the window height, which is an out-of-bounds screen row.
      api.nvim_win_set_cursor(0, { 50, 0 })
      feed('zb<C-y><C-y><C-y>')
      eq(50, cursor())
      screen:expect({
        grid = [[
        line 41                                 |
        line 42                                 |
        line 43                                 |
        line 44                                 |
        line 45                                 |
        line 46                                 |
        {2:^↓}ine 47                                 |
                                                |
      ]],
        mode = 'decoupled',
      })
    end)

    it('draws the arrow at the cursor column, and erases it on recouple', function()
      -- The glyph is written over a text cell, so recoupling has to redraw
      -- that line or a stale arrow is left behind.
      api.nvim_win_set_cursor(0, { 1, 3 })
      feed('<C-e><C-e>')
      screen:expect([[
        lin{2:^↑} 3                                  |
        line 4                                  |
        line 5                                  |
        line 6                                  |
        line 7                                  |
        line 8                                  |
        line 9                                  |
                                                |
      ]])
      feed('<C-y><C-y>')
      screen:expect([[
        lin^e 1                                  |
        line 2                                  |
        line 3                                  |
        line 4                                  |
        line 5                                  |
        line 6                                  |
        line 7                                  |
                                                |
      ]])
    end)

    it("'fillchars' overrides the arrow glyph", function()
      command('set fillchars+=dcup:A,dcdown:V')
      feed('<C-e><C-e>')
      screen:expect([[
        {2:^A}ine 3                                  |
        line 4                                  |
        line 5                                  |
        line 6                                  |
        line 7                                  |
        line 8                                  |
        line 9                                  |
                                                |
      ]])
    end)

    -- winline()/wincol() used to report a position clamped to the window edge,
    -- which is a position the cursor is not at.  screenpos() has always
    -- answered 0 for a buffer position that is not displayed; the cursor is
    -- not a special case, so they agree now.
    it('winline() and wincol() report no position while decoupled', function()
      feed('<C-e><C-e>')
      eq(1, cursor())
      eq(3, topline())
      eq(0, fn.winline())
      eq(0, fn.wincol())
      eq({ row = 0, col = 0, curscol = 0, endcol = 0 }, fn.screenpos(0, cursor(), 1))

      api.nvim_win_set_cursor(0, { 50, 0 })
      feed('zb<C-y><C-y><C-y>')
      eq(50, cursor())
      eq(0, fn.winline())
      eq(0, fn.wincol())
    end)

    it('winline() and wincol() report the position again once in view', function()
      feed('<C-e><C-e>')
      eq(0, fn.winline())
      feed('j')
      eq(1, fn.winline())
      eq(1, fn.wincol())
    end)

    it('restores the cursor when the option is unset while off-view', function()
      feed('<C-e><C-e>')
      command('set nodecouplecursor')
      feed('<C-e>')
      screen:expect([[
        ^line 4                                  |
        line 5                                  |
        line 6                                  |
        line 7                                  |
        line 8                                  |
        line 9                                  |
        line 10                                 |
                                                |
      ]])
    end)

    -- The decoupled state is tracked in a single module-global flag (there is
    -- only ever one UI cursor), so moving between windows must not leave it
    -- stuck on.
    it('recouples after switching windows while off-view', function()
      feed('<C-e><C-e>')
      command('split')
      command('wincmd j')
      command('wincmd k')
      feed('<C-y><C-y>')
      screen:expect({ any = '%^line 1' })
      eq(1, topline())
      eq(1, cursor())
    end)

    it('draws the cursor normally when it is still in view', function()
      feed('<C-e>')
      api.nvim_win_set_cursor(0, { 3, 0 })
      screen:expect({ any = '%^line 3' })
    end)

    -- The arrow is written straight to the grid, so nothing in the normal line
    -- drawing knows the cell is taken.  Moving the cursor back into view does
    -- not schedule a redraw by itself either, and win_update() is skipped
    -- entirely for a window with nothing to redraw -- so without a deliberate
    -- redraw request the arrow is left behind, next to the real cursor.
    it('takes the arrow away when the cursor comes back into view from below', function()
      api.nvim_win_set_cursor(0, { 20, 0 })
      feed('zt')
      feed('10<C-y>')
      screen:expect([[
        line 10                                 |
        line 11                                 |
        line 12                                 |
        line 13                                 |
        line 14                                 |
        line 15                                 |
        {2:^↓}ine 16                                 |
                                                |
      ]])
      feed('8k')
      screen:expect([[
        line 10                                 |
        line 11                                 |
        ^line 12                                 |
        line 13                                 |
        line 14                                 |
        line 15                                 |
        line 16                                 |
                                                |
      ]])
    end)

    it('takes the arrow away when a mouse click brings the cursor into view', function()
      api.nvim_win_set_cursor(0, { 10, 0 })
      feed('zt')
      feed('<C-e><C-e>')
      screen:expect({ any = '{2:%^↑}ine 12' })
      api.nvim_input_mouse('left', 'press', '', 0, 3, 2)
      screen:expect([[
        line 12                                 |
        line 13                                 |
        line 14                                 |
        li^ne 15                                 |
        line 16                                 |
        line 17                                 |
        line 18                                 |
                                                |
      ]])
    end)

    it('moves the arrow along when the cursor moves horizontally off-view', function()
      api.nvim_win_set_cursor(0, { 10, 0 })
      feed('zt')
      feed('<C-e><C-e>')
      feed('lll')
      screen:expect([[
        lin{2:^↑} 12                                 |
        line 13                                 |
        line 14                                 |
        line 15                                 |
        line 16                                 |
        line 17                                 |
        line 18                                 |
                                                |
      ]])
    end)
  end)

  describe('off-view indicator', function()
    before_each(function()
      fill(60)
      command('set decouplecursor laststatus=2 statusline=[%d%l]')
    end)

    it('marks the line number with an arrow when the cursor is above', function()
      api.nvim_win_set_cursor(0, { 30, 0 })
      feed('zt')
      feed('<C-e><C-e>')
      eq(30, cursor())
      screen:expect({ any = '%[↑30%]' })
    end)

    it('marks the line number with an arrow when the cursor is below', function()
      api.nvim_win_set_cursor(0, { 30, 0 })
      feed('zb')
      feed('<C-y><C-y>')
      screen:expect({ any = '%[↓30%]' })
      eq(30, cursor())
    end)

    it('shows a plain line number while the cursor is in view', function()
      screen:expect({ any = '%[1%]' })
      feed('jj')
      screen:expect({ any = '%[3%]' })
    end)

    it('shows a plain line number when the option is off', function()
      command('set nodecouplecursor')
      feed('<C-e><C-e>')
      screen:expect({ any = '%[3%]' })
    end)

    it('shows 0 for an empty buffer', function()
      command('enew!')
      screen:expect({ any = '%[0%]' })
    end)

    it('leaves %l a plain number, with padding intact', function()
      -- %l is documented as a number: callers pad it with %3l and parse it
      -- back out of nvim_eval_statusline(), so the arrow lives in %d instead.
      api.nvim_win_set_cursor(0, { 30, 0 })
      feed('zt')
      feed('<C-e><C-e>')
      eq(30, cursor())
      eq('30', api.nvim_eval_statusline('%l', {}).str)
      eq('  30', api.nvim_eval_statusline('%4l', {}).str)
      eq('↑', api.nvim_eval_statusline('%d', {}).str)
    end)

    it('%d is empty while the cursor is in view', function()
      eq('', api.nvim_eval_statusline('%d', {}).str)
      api.nvim_win_set_cursor(0, { 30, 0 })
      feed('zz<C-e>')
      eq(30, cursor())
      eq('', api.nvim_eval_statusline('%d', {}).str)
    end)

    it("%d follows the 'fillchars' glyph the window draws", function()
      command('set fillchars+=dcup:A,dcdown:V')
      api.nvim_win_set_cursor(0, { 30, 0 })
      feed('zt')
      feed('<C-e><C-e>')
      screen:expect({ any = '%[A30%]' })
      feed('zb')
      feed('<C-y><C-y>')
      screen:expect({ any = '%[V30%]' })
    end)

    it('%d is empty when the option is off', function()
      command('set nodecouplecursor')
      feed('<C-e><C-e>')
      eq('', api.nvim_eval_statusline('%d', {}).str)
    end)

    it("'ruler' shows the arrow too", function()
      -- The test harness pins 'rulerformat' (see test/functional/testnvim.lua),
      -- so set the format this is actually asserting on.
      command('set laststatus=0 ruler statusline= rulerformat=%18(%d%l,%c%V%=%P%)')
      feed('<C-e><C-e>')
      screen:expect({ any = '↑1,1' })
    end)

    it("the shipped default 'rulerformat' includes %d", function()
      eq('%18(%d%l,%c%V%= %P%)%<', api.nvim_get_option_info2('rulerformat', {}).default)
    end)
  end)

  describe("'scrollbind'", function()
    before_each(function()
      fill(60)
      command('set decouplecursor')
      command('split')
      command('windo set scrollbind')
      command('wincmd t')
    end)

    it('scrolling one window does not drag the other cursor', function()
      local other = fn.win_getid(2)
      feed('<C-e><C-e><C-e>')
      eq(1, cursor())
      eq(1, cursor(other))
      eq(4, topline())
      eq(4, topline(other))
    end)

    it(':syncbind does not drag the cursor', function()
      local other = fn.win_getid(2)
      command('set noscrollbind')
      feed('<C-e><C-e><C-e>')
      command('set scrollbind')
      command('syncbind')
      eq(1, cursor())
      eq(1, cursor(other))
      eq(topline(), topline(other))
    end)

    it('is off by default: scrollbind drags both cursors', function()
      command('windo set nodecouplecursor')
      command('wincmd t')
      local other = fn.win_getid(2)
      feed('<C-e><C-e><C-e>')
      eq(4, cursor())
      eq(4, cursor(other))
    end)

    -- Diff mode aligns bound windows through diff_set_topline() instead of
    -- scrollup()/scrolldown(), so it never sees the "keep_cursor" argument
    -- the other paths take; it is the pin applied afterwards that holds.
    it('does not drag the cursor of a bound window in diff mode', function()
      command('only')
      local a = {}
      local b = {}
      for i = 1, 120 do
        a[i] = 'line ' .. i
        b[i] = (i % 17 == 0) and ('DIFF ' .. i) or ('line ' .. i)
      end
      api.nvim_buf_set_lines(0, 0, -1, true, a)
      command('diffthis')
      command('vnew')
      api.nvim_buf_set_lines(0, 0, -1, true, b)
      command('diffthis')
      local other = fn.win_getid(1)

      api.nvim_win_set_cursor(0, { 60, 0 })
      feed('zz')
      local cur_lnum = cursor()
      local other_lnum = cursor(other)

      feed('<C-e><C-e><C-e>')
      -- Both views scrolled; neither cursor moved.
      eq(cur_lnum, cursor())
      eq(other_lnum, cursor(other))
      eq(0, fn.winline())
    end)
  end)

  describe("'cursorbind'", function()
    before_each(function()
      fill(60)
      command('set decouplecursor')
      command('split')
      command('windo set cursorbind')
      command('wincmd t')
    end)

    it('still mirrors the cursor position exactly', function()
      local other = fn.win_getid(2)
      feed('10j')
      eq(11, cursor())
      eq(11, cursor(other))
    end)

    it('does not drag the bound view when the bound cursor is off-view', function()
      local other = fn.win_getid(2)
      -- Scroll the other window away, then move the cursor here.
      command('wincmd j')
      feed('<C-e><C-e><C-e><C-e><C-e>')
      local other_top = topline()
      command('wincmd t')
      feed('j')
      eq(2, cursor())
      eq(2, cursor(other))
      eq(other_top, topline(other))
    end)
  end)

  -- 'decouplecursor' is global-local ({ 'global', 'win' }), like 'scrolloff'.
  -- The window being scrolled decides -- and under 'scrollbind'/'cursorbind'
  -- that is the window that follows along, not the one scrolled directly.
  describe('window-local scope', function()
    local function effective(win)
      return api.nvim_get_option_value('decouplecursor', { win = win or 0 })
    end

    before_each(function()
      fill(60)
      command('setglobal nodecouplecursor')
    end)

    it('falls back to the global value until set locally', function()
      eq(false, effective())
      command('setglobal decouplecursor')
      eq(true, effective())
      feed('<C-e>')
      eq(1, cursor())
    end)

    it('setlocal< goes back to the global value', function()
      command('setlocal decouplecursor')
      eq(true, effective())
      command('setlocal decouplecursor<')
      eq(false, effective())
      feed('<C-e>')
      eq(2, cursor())
    end)

    it('decouples only the window it is set in', function()
      command('split')
      command('wincmd t')
      command('setlocal decouplecursor')
      local other = fn.win_getid(2)
      eq(true, effective())
      eq(false, effective(other))

      feed('<C-e><C-e><C-e>')
      eq(1, cursor())
      eq(4, topline())

      command('wincmd j')
      feed('<C-e><C-e><C-e>')
      eq(4, cursor())
    end)

    it('is inherited by a new split', function()
      command('setlocal decouplecursor')
      command('split')
      eq(true, effective())
      feed('<C-e><C-e>')
      eq(1, cursor())
    end)

    it('does not leave the cursor mode stuck when leaving a decoupled window', function()
      command('setlocal decouplecursor')
      feed('<C-e><C-e>')
      screen:expect({ any = '{2:%^↑}ine 3', mode = 'decoupled' })
      -- The split inherits the local value, so turn it off to land in a
      -- window that is not decoupled.  Turning it off warps the cursor to the
      -- edge its marker was on (the topline here), leaving the view alone.
      command('belowright split')
      command('setlocal nodecouplecursor')
      eq(false, effective())
      screen:expect({ any = '%^line 3', mode = 'normal' })
    end)

    describe("'scrollbind'", function()
      before_each(function()
        command('split')
        command('windo set scrollbind')
      end)

      it("the follower's own value decides, not the scrolled window's", function()
        command('wincmd b')
        command('setlocal decouplecursor')
        command('wincmd t')
        local other = fn.win_getid(2)

        feed('<C-e><C-e><C-e>')
        eq(4, topline())
        eq(4, topline(other))
        eq(4, cursor()) -- scrolled window: option off, cursor dragged along
        eq(1, cursor(other)) -- follower: option on, cursor left behind
      end)

      it("the scrolled window's value does not leak into the follower", function()
        command('wincmd t')
        command('setlocal decouplecursor')
        local other = fn.win_getid(2)

        feed('<C-e><C-e><C-e>')
        eq(4, topline())
        eq(4, topline(other))
        eq(1, cursor()) -- scrolled window: option on
        eq(4, cursor(other)) -- follower: option off, dragged along
      end)

      it(":syncbind reads each bound window's own value", function()
        command('wincmd b')
        command('setlocal decouplecursor')
        command('wincmd t')
        local other = fn.win_getid(2)

        command('setlocal noscrollbind')
        feed('<C-e><C-e><C-e>')
        command('setlocal scrollbind')
        command('syncbind')

        eq(topline(), topline(other))
        eq(1, cursor(other)) -- the global value is off; the local one won
      end)
    end)

    it("'cursorbind': the bound window decides whether its view is dragged", function()
      command('split')
      command('windo set cursorbind')
      command('wincmd b')
      command('setlocal decouplecursor')
      feed('<C-e><C-e><C-e><C-e><C-e>')
      local other_top = topline()
      command('wincmd t')
      local other = fn.win_getid(2)

      feed('j')
      eq(2, cursor())
      eq(2, cursor(other)) -- 'cursorbind' still mirrors the position
      eq(other_top, topline(other)) -- but its view stays where it was put
    end)
  end)

  -- A redraw that recomputes w_botline used to force update_topline(), which
  -- scrolled the view straight back onto the cursor.  Treesitter highlighting
  -- (enabled by default for lua/markdown/help/query) triggers this from its
  -- decoration provider when an async parse lands.
  describe('redraws that recompute w_botline', function()
    before_each(function()
      fill(60)
      command('set decouplecursor')
    end)

    it('stays decoupled under a redrawing decoration provider', function()
      exec_lua(function()
        local ns = vim.api.nvim_create_namespace('dcu_test')
        vim.api.nvim_set_decoration_provider(ns, {
          on_win = function(_, _, buf, _)
            vim.api.nvim__redraw({ buf = buf, valid = false, flush = false })
          end,
        })
      end)
      feed('<C-e><C-e><C-e>')
      eq(4, topline())
      eq(1, cursor())
    end)

    it('stays decoupled with virtual lines in view', function()
      local ns = api.nvim_create_namespace('dcu_test')
      for i = 0, 59, 3 do
        api.nvim_buf_set_extmark(0, ns, i, 0, { virt_lines = { { { 'VIRT' } } } })
      end
      feed('<C-e><C-e><C-e><C-e><C-e>')
      eq(5, topline())
      eq(1, cursor())
    end)

    it('still corrects the view when the cursor is in fact visible', function()
      command('set nodecouplecursor')
      local ns = api.nvim_create_namespace('dcu_test')
      for i = 0, 59, 3 do
        api.nvim_buf_set_extmark(0, ns, i, 0, { virt_lines = { { { 'VIRT' } } } })
      end
      feed('<C-e><C-e><C-e>')
      t.ok(cursor() >= topline(), 'cursor should have been dragged into view', '')
    end)
  end)
  -- Everything here used to pull the view back onto the cursor.  None of them
  -- mean "put the cursor back on screen"; they all just clear VALID_TOPLINE,
  -- which was the only thing holding a decoupled view in place.  w_view_pinned
  -- states the intent instead, so update_topline() can honour it directly.
  describe('keeps the view where it was put when', function()
    before_each(function()
      fill(60)
      command('set decouplecursor')
      api.nvim_win_set_cursor(0, { 30, 0 })
      feed('zt')
      feed('<C-e><C-e><C-e>')
      eq(33, topline())
      eq(30, cursor())
    end)

    --- Assert the view did not move and the cursor stayed off-view.
    local function still_decoupled()
      eq(33, topline())
      eq(30, cursor())
    end

    it("'cmdheight' changes the window height", function()
      command('set cmdheight=3')
      still_decoupled()
    end)

    it('the window is resized', function()
      command('botright split')
      command('wincmd t')
      command('resize -2')
      still_decoupled()
    end)

    it('the window is left and re-entered', function()
      command('botright split')
      command('wincmd p')
      still_decoupled()
    end)

    it('insert mode puts a character on the grid (i_CTRL-V)', function()
      feed('i<C-v>065<Esc>')
      eq(33, topline())
    end)

    it('the buffer is changed at the cursor', function()
      feed('ix<Esc>')
      eq(33, topline())
    end)

    it('the buffer is changed far above the view', function()
      fn.setline(5, 'changed')
      still_decoupled()
    end)

    it("'wrap' is turned off", function()
      command('setlocal nowrap')
      still_decoupled()
    end)

    it("'number' is turned on", function()
      command('setlocal number')
      still_decoupled()
    end)

    it("'foldmethod' changes", function()
      command('setlocal foldmethod=indent')
      still_decoupled()
    end)

    it('an extmark adds virtual lines above the view', function()
      local ns = api.nvim_create_namespace('dcu_pin')
      api.nvim_buf_set_extmark(0, ns, 10, 0, { virt_lines = { { { 'VIRT' } } } })
      command('redraw')
      still_decoupled()
    end)

    it('but a real cursor motion still re-aims the view', function()
      feed('j')
      eq(31, cursor())
      t.ok(topline() <= cursor(), 'view should have been re-aimed at the cursor', '')
    end)

    it('and the option being turned off releases the view', function()
      command('set nodecouplecursor')
      feed('j')
      t.ok(topline() <= cursor(), 'view should have been re-aimed at the cursor', '')
    end)
  end)
  -- With the cursor off screen there is no cell that is "where the cursor
  -- is".  Everything that used to read the clamped w_wrow/w_wcol now has to
  -- ask cursor_screenpos() and say what it does with "nowhere".
  describe('with no cursor position at all', function()
    before_each(function()
      fill(60)
      command('set decouplecursor')
    end)

    -- edit_putchar() saves the cell it writes into and puts it back.  The only
    -- cell it could use is the one the arrow is in, so it would overwrite the
    -- arrow and then restore the buffer character underneath, taking the arrow
    -- with it.  It draws nothing instead.
    it('leaves the arrow alone when insert mode wants to show a pending key', function()
      feed('<C-e><C-e>')
      feed('i<C-v>')
      screen:expect([[
        {2:^↑}ine 3                                  |
        line 4                                  |
        line 5                                  |
        line 6                                  |
        line 7                                  |
        line 8                                  |
        line 9                                  |
        {5:-- INSERT --}                            |
      ]])
    end)

    -- A float anchored to a cursor that is not on screen has no anchor.  Put
    -- it against the edge the cursor went off, where the user's cursor marker
    -- is, rather than at a row that is not there.
    it("anchors a relative='cursor' float to the edge the cursor went off", function()
      feed('<C-e><C-e>')
      local buf = api.nvim_create_buf(false, true)
      api.nvim_buf_set_lines(buf, 0, -1, true, { 'FLOAT' })
      api.nvim_open_win(
        buf,
        false,
        { relative = 'cursor', row = 1, col = 0, width = 5, height = 1 }
      )
      screen:expect([[
        {2:^↑}ine 3                                  |
        {4:FLOAT}4                                  |
        line 5                                  |
        line 6                                  |
        line 7                                  |
        line 8                                  |
        line 9                                  |
                                                |
      ]])
    end)

    -- curs_columns() scrolls sideways to keep the cursor in view.  With the
    -- cursor off screen that would slide the view away from the text the user
    -- is looking at, to chase a cursor they cannot see.
    it('does not scroll sideways to chase the cursor', function()
      command('setlocal nowrap')
      local lines = {}
      for i = 1, 60 do
        lines[i] = ('L%d '):format(i) .. string.rep('x', 200)
      end
      api.nvim_buf_set_lines(0, 0, -1, true, lines)
      api.nvim_win_set_cursor(0, { 1, 0 })

      feed('<C-e><C-e>')
      feed('100l')
      eq(101, fn.col('.'))
      eq(0, fn.winsaveview().leftcol)

      -- ...but it still does when the cursor is on screen.
      command('set nodecouplecursor')
      feed('100l')
      t.ok(fn.winsaveview().leftcol > 0, 'view should have scrolled sideways', '')
    end)

    -- The walk in curs_rows() exists only to find the cursor line's screen
    -- row, which an off-view cursor does not have.  It used to run anyway, at
    -- a cost of one plines_correct_topline() per line between the view and the
    -- cursor, on every keystroke.
    it('does not walk from the view to the cursor to find a row', function()
      local lines = {}
      for i = 1, 40000 do
        lines[i] = 'line ' .. i
      end
      api.nvim_buf_set_lines(0, 0, -1, true, lines)
      api.nvim_win_set_cursor(0, { 30000, 0 })
      feed('zb')
      feed('20000<C-y>')
      eq(30000, cursor())
      t.ok(topline() < 15000, 'cursor should be far below the view', '')
      -- Would be a 15000-line walk per call before; just has to not be slow.
      local start = fn.reltime()
      for _ = 1, 200 do
        fn.winline()
      end
      local elapsed = fn.reltimefloat(fn.reltime(start))
      t.ok(elapsed < 0.5, 'winline() should not walk the buffer, took ' .. elapsed, '')
    end)
  end)

  -- What the outside world is told about a cursor that is not on screen.
  describe('reports an off-view cursor to', function()
    before_each(function()
      fill(60)
      command('set decouplecursor')
    end)

    -- screenrow()/screencol() report where the *screen* cursor is, which is
    -- still a real cell -- the window edge it was placed on.  winline() and
    -- wincol() ask where the cursor is in the window, which is nowhere.  The
    -- two used to be interchangeable and the docs said so.
    it('screenrow()/screencol() as the edge, winline()/wincol() as nowhere', function()
      feed('<C-e><C-e>')
      eq(0, fn.winline())
      eq(0, fn.wincol())
      eq(1, fn.screenrow())
      eq(1, fn.screencol())

      feed('j')
      eq(1, fn.winline())
      eq(fn.screenrow(), fn.winline())
      eq(fn.screencol(), fn.wincol())
    end)

    -- win_viewport's curline is a buffer position, so it stays truthful, but
    -- it is no longer within [topline, botline).  A UI that needs to know can
    -- compare them, which is why no field was added to the event.
    it('ui win_viewport with curline outside topline..botline', function()
      screen:detach()
      local mscreen = Screen.new(40, 8, { ext_multigrid = true })
      feed('<C-e><C-e>')
      mscreen:expect({ any = '↑' })
      local vp = mscreen.win_viewport[2]
      eq(0, vp.curline)
      eq(2, vp.topline)
      t.ok(vp.curline < vp.topline, 'curline should be above topline', '')

      feed('j')
      mscreen:expect({ any = 'line 2' })
      vp = mscreen.win_viewport[2]
      t.ok(
        vp.curline >= vp.topline and vp.curline < vp.botline,
        'curline should be back inside the viewport',
        ''
      )
    end)
  end)

  -- Found by walking the paths the earlier commits had not touched.
  describe('regressions found hunting', function()
    before_each(function()
      fill(60)
      command('set decouplecursor')
    end)

    -- cursor_is_decoupled() compares the cursor against w_botline, which is a
    -- leftover from the previous layout until something recomputes it.  Read
    -- stale it declares a plainly visible cursor to be off screen.  The
    -- rendered frame never showed it -- win_update() validates w_botline on
    -- the way past -- so only queries made in between saw it, which is
    -- exactly what a plugin reacting to a jump does.
    it('does not call a visible cursor off-view after a distant zt', function()
      -- All in one step: the point is what a plugin reacting to the jump sees
      -- before any redraw has had a chance to recompute w_botline.
      eq(
        { topline = 40, winline = 1, wincol = 1, float_row = 1 },
        exec_lua(function()
          vim.api.nvim_win_set_cursor(0, { 1, 0 })
          vim.cmd('normal! zt')
          vim.api.nvim_win_set_cursor(0, { 40, 0 })
          vim.cmd('normal! zt')
          local buf = vim.api.nvim_create_buf(false, true)
          local w = vim.api.nvim_open_win(
            buf,
            false,
            { relative = 'cursor', row = 1, col = 0, width = 5, height = 1 }
          )
          return {
            topline = vim.fn.line('w0'),
            winline = vim.fn.winline(),
            wincol = vim.fn.wincol(),
            float_row = vim.api.nvim_win_get_config(w).row,
          }
        end)
      )
    end)

    -- 'smoothscroll' scrolls within a wrapped line by moving w_skipcol, and
    -- cursor_correct_sms() used to haul the cursor along -- so whether CTRL-E
    -- moved the cursor depended on whether the line it was on wrapped.
    it("does not drag the cursor's column with 'smoothscroll'", function()
      command('set smoothscroll wrap')
      fn.setline(30, ('x'):rep(500))
      api.nvim_win_set_cursor(0, { 30, 0 })
      feed('zt')
      eq(1, fn.col('.'))
      feed('<C-e><C-e><C-e>')
      eq(30, cursor())
      eq(1, fn.col('.'))
      eq(0, fn.winline())

      command('set nodecouplecursor')
      api.nvim_win_set_cursor(0, { 30, 0 })
      feed('zt')
      feed('<C-e><C-e><C-e>')
      t.ok(fn.col('.') > 1, 'column should be dragged without the option, got ' .. fn.col('.'), '')
    end)

    -- The cursor is hidden above the visible part of the topline, not below
    -- the window, so the arrow belongs at the top pointing up.  It lands on
    -- the first cell of the "<<<" marker, which says the same thing.
    it("points the arrow up for a cursor hidden above a 'smoothscroll' topline", function()
      command('set smoothscroll wrap')
      api.nvim_buf_set_lines(0, 9, 10, true, { ('D'):rep(120) })
      api.nvim_win_set_cursor(0, { 10, 0 })
      feed('zt')
      feed('<C-e><C-e>')
      screen:expect([[
        {2:^↑}{1:<<}DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD|
        line 11                                 |
        line 12                                 |
        line 13                                 |
        line 14                                 |
        line 15                                 |
        line 16                                 |
                                                |
      ]])
    end)

    -- win_fix_cursor() keeps the cursor inside the view on a resize by moving
    -- the cursor, which is the one thing this option promises not to do.
    for _, spk in ipairs({ 'screen', 'topline' }) do
      it("does not move the cursor with 'splitkeep'=" .. spk, function()
        command('set splitkeep=' .. spk)
        api.nvim_win_set_cursor(0, { 30, 0 })
        feed('zt')
        feed('<C-e><C-e><C-e>')
        eq(33, topline())
        eq(30, cursor())
        command('botright split')
        command('wincmd t')
        eq(30, cursor())
        eq(33, topline())
      end)
    end

    -- Plugins wrap edits in winsaveview()/winrestview(); if the restore does
    -- not stick, the view the caller asked for is silently thrown away.
    it('restores a decoupled view with winrestview()', function()
      api.nvim_win_set_cursor(0, { 30, 0 })
      feed('zt')
      feed('<C-e><C-e><C-e>')
      local v = fn.winsaveview()
      eq(33, v.topline)
      eq(30, v.lnum)
      feed('G')
      fn.winrestview(v)
      eq(33, topline())
      eq(30, cursor())
    end)

    -- :split is meant to give two windows showing the same thing.
    it('gives a split the same decoupled view', function()
      api.nvim_win_set_cursor(0, { 30, 0 })
      feed('zt')
      feed('<C-e><C-e><C-e>')
      command('botright split')
      eq(33, topline())
      eq(30, cursor())
      command('wincmd t')
      eq(33, topline())
      eq(30, cursor())
    end)

    -- The "clamped" insert-mode scrolls refuse a scroll that would push the
    -- cursor off screen.  Once it is already off there is nothing to refuse,
    -- and w_wrow is -1 rather than a row -- which made CTRL-X CTRL-Y scroll
    -- and CTRL-X CTRL-E not, by accident.
    it('scrolls both ways with i_CTRL-X_CTRL-E and i_CTRL-X_CTRL-Y', function()
      api.nvim_win_set_cursor(0, { 30, 0 })
      feed('zb')
      feed('<C-y><C-y><C-y><C-y><C-y>')
      local top = topline()
      eq(30, cursor())
      eq(0, fn.winline())

      feed('i<C-x><C-e><C-x><C-e><Esc>')
      eq(top + 2, topline())
      eq(30, cursor())

      feed('i<C-x><C-y><C-x><C-y><Esc>')
      eq(top, topline())
      eq(30, cursor())
    end)

    -- Shrinking a decoupled window that is not the current one used to leave
    -- w_cursor_edge_row holding a row of the geometry the window had just
    -- lost, which win_update() then handed to grid_line_start() -- a write
    -- outside the window's grid.  A pinned window takes the early return in
    -- scroll_to_fraction(), so nothing was clearing VALID_WROW for it.
    it('keeps the off-view marker inside a window that was shrunk', function()
      command('split')
      command('wincmd t')
      api.nvim_win_set_cursor(0, { 40, 0 })
      feed('zb')
      feed('<C-y><C-y><C-y>')
      eq(40, cursor())
      eq(0, fn.winline())
      local top_win = api.nvim_get_current_win()

      -- The decoupled window must not be the current one: setcursor() would
      -- otherwise revalidate it on the way past and hide the staleness.
      command('wincmd j')
      for _, h in ipairs({ 3, 2, 1 }) do
        api.nvim_win_set_height(top_win, h)
        command('redraw!')
      end

      -- The marker belongs on the last row of the one-line window, column 1.
      eq(1, api.nvim_win_get_height(top_win))
      -- The marker belongs on the single remaining row of the top window.
      screen:expect([[
        {2:↓}ine 35                                 |
        {2:[No Name] [+]                           }|
        ^line 1                                  |
        line 2                                  |
        line 3                                  |
        line 4                                  |
        {3:[No Name] [+]                           }|
                                                |
      ]])
    end)

    -- Turning the option off and on again while the cursor is off-view used to
    -- leave w_cursor_offscreen stale: cursor_is_decoupled() (live) said the
    -- cursor was off-view while the cached flag still said it had a position,
    -- so the marker draw took the unclamped path and wrote outside the window.
    -- Turning it off now warps the cursor onto the edge its marker was on, so
    -- the two can never be left disagreeing.
    it('warps the cursor to the marker when the option is turned off', function()
      -- Scroll much further than the window is tall, so the cached row is
      -- well outside it.  This covers the path and pins the promise that the
      -- cursor does not move; the crash itself only reproduces without an
      -- attached UI, whose redraws between requests revalidate the cache.
      eq(
        'warped',
        exec_lua(function()
          local b = {}
          for i = 1, 400 do
            b[i] = 'line ' .. i
          end
          vim.api.nvim_buf_set_lines(0, 0, -1, true, b)
          vim.api.nvim_win_set_cursor(0, { 50, 0 })
          vim.cmd('normal! zb')
          vim.cmd('normal! 30\25')
          assert(vim.fn.winline() == 0, 'should be decoupled')
          local w0 = vim.fn.line('w0')
          for _ = 1, 5 do
            vim.o.decouplecursor = false
            vim.cmd('redraw!')
            vim.o.decouplecursor = true
            vim.cmd('redraw!')
          end
          -- The view stayed put and the cursor came to its bottom edge, so a
          -- reported row now means a cursor that really is on that row.
          assert(vim.fn.line('w0') == w0, 'view should not have moved')
          assert(vim.fn.winline() > 0, 'cursor should have a row')
          assert(
            vim.fn.line('w0') + vim.fn.winline() - 1 == vim.fn.line('.'),
            'reported row must match the cursor line'
          )
          return 'warped'
        end)
      )
    end)

    -- Same staleness, but in a float.  Split windows are views into one big
    -- grid, so a stale row there lands in a neighbouring window; a float has
    -- its own allocation, so the same row is a genuine out-of-bounds write.
    -- Before the fix this aborted in grid_put_linebuf(), reached straight from
    -- the marker draw in win_update().
    it('keeps the off-view marker inside a float that was shrunk', function()
      local buf = api.nvim_get_current_buf()
      local fw = api.nvim_open_win(buf, true, {
        relative = 'editor',
        row = 0,
        col = 0,
        width = 20,
        height = 6,
      })
      api.nvim_win_set_cursor(0, { 40, 0 })
      feed('zb')
      feed('<C-y><C-y><C-y>')
      eq(40, cursor())
      eq(0, fn.winline())

      command('wincmd p')
      for _, h in ipairs({ 4, 2, 1 }) do
        api.nvim_win_set_config(fw, {
          relative = 'editor',
          row = 0,
          col = 0,
          width = 20,
          height = h,
        })
        command('redraw!')
      end

      eq(1, api.nvim_win_get_height(fw))
      -- Still alive, and the marker is on the float's single remaining row
      -- (the cursor shares that cell, so it shows as "^" plus the arrow).
      eq(40, cursor(fw))
      screen:expect([[
        {2:^↓}{4:ine 32             }                    |
        line 2                                  |
        line 3                                  |
        line 4                                  |
        line 5                                  |
        line 6                                  |
        line 7                                  |
                                                |
      ]])
    end)
  end)
end)
