-- Multicursor tests.

local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local Screen = require('test.functional.ui.screen')
local t_atom = require('test.functional.editor.atom_testutil')

local describe, it, before_each = t.describe, t.it, t.before_each
local pending = t.pending
local clear = n.clear
local command = n.command
local feed = n.feed
local fn = n.fn
local eq = t.eq
local eq_partial = t.eq_partial
local api = n.api
local get_lines = t_atom.get_lines
local k = t_atom.k
local atoms_start = t_atom.atoms_start
local atoms = t_atom.atoms
local atoms_tail = t_atom.atoms_tail
local atom_last = t_atom.atom_last

--- Clears the buffer mcursors like the default CTRL-L mapping (test-harness "mapclear" removed it).
local function clear_cursors()
  n.exec_lua(
    [[vim.api.nvim_buf_clear_namespace(0, vim.api.nvim_create_namespace('nvim.multicursor'), 0, -1)]]
  )
end

--- Number of multicursors.
local function ncursors()
  local ns = api.nvim_create_namespace('nvim.multicursor')
  return #api.nvim_buf_get_extmarks(0, ns, 0, -1, {})
end

--- Positions ({row, col}, 0-based, in position order) of the mcursors.
local function anchors()
  local ns = api.nvim_create_namespace('nvim.multicursor')
  local positions = {}
  for _, m in ipairs(api.nvim_buf_get_extmarks(0, ns, 0, -1, {})) do
    positions[#positions + 1] = { m[2], m[3] }
  end
  return positions
end

--- Adds a cursor at `pos` in `buf`, via extmark API.
local function add_cursor(buf, pos)
  local ns = api.nvim_create_namespace('nvim.multicursor')
  api.nvim_buf_set_extmark(buf, ns, pos[1] - 1, pos[2], {})
end

--- Sets the buffer lines, then places cursors by "Q".
local function cursors(lines, place)
  api.nvim_buf_set_lines(0, 0, -1, true, lines)
  feed('gg0')
  feed(place or 'QjQj')
end

--- Asserts table-driven cascade rows.
--- - `row.place` (default: "gg0") places the primary.
--- - `row.keys` input (the "Q" placements and the operation), then compare the whole buffer.
--- - `row.after` optionally feeds a key after the operation.
--- - `row.pre` runs a :command first (such rows go last: the option persists).
local function assert_rows(rows)
  for _, row in ipairs(rows) do
    clear_cursors()
    if row.pre then
      command(row.pre)
    end
    api.nvim_buf_set_lines(0, 0, -1, true, row.lines)
    feed(row.place or 'gg0')
    feed(row.keys)
    eq(row.expect, get_lines(), row.keys)
    if row.after then
      feed(row.after)
      eq(row.after_expect, get_lines(), ('%s ; %s'):format(row.keys, row.after))
    end
  end
end

describe('multicursor', function()
  before_each(function()
    clear()
    command('hi MCursor guifg=Black guibg=LightGrey')
  end)

  describe('Q', function()
    it('creates a cursor again after clearing all', function()
      cursors({ 'aaa', 'bbb', 'ccc' }, 'QjQ')
      clear_cursors()
      clear_cursors() -- Repeated clear (nothing to remove) is a no-op.
      eq(0, ncursors())
      eq(false, n.exec_lua("return require('vim._core.mcursor').active()"))
      feed('Q')
      eq(1, ncursors())
      eq(true, n.exec_lua("return require('vim._core.mcursor').active()"))
      feed('gg0x')
      eq({ 'aa', 'bb', 'ccc' }, get_lines())
    end)

    it('entering a buffer with mcursors via a nav mapping keeps them', function()
      -- A navigation mapping ("nnoremap <C-l> <C-w>l") ending in another buffer must not count as
      -- "the mapping edited the buffer".
      command('nnoremap <F5> <C-w>p')
      fn.setline(1, { 'aaa', 'bbb' })
      feed('gg0Q') -- Cursor in buf1, at the primary position.
      eq(1, ncursors())
      command('set hidden')
      command('vsplit | enew')
      fn.setline(1, { 'xxx', 'yyy' })
      feed('gg0Q') -- Cursor in buf2.
      eq(1, ncursors())
      feed('<F5>') -- Mapped switch to win1/buf1.
      eq(1, ncursors()) -- buf1 cursor still exists
      feed('<F5>') -- and back
      eq(1, ncursors()) -- buf2 cursor also
    end)

    it('"qQ" is macro-recording, not cursor-add', function()
      -- "q" is the recording command; a stray "q" before "Q" starts recording into reg Q.
      feed('qQ')
      eq('Q', fn.reg_recording())
      eq(0, ncursors())
      feed('q') -- stop recording: "Q" creates cursors again
      eq('', fn.reg_recording())
      feed('Q')
      eq(1, ncursors())
    end)

    it('gQ restores the cleared cursors (like gv)', function()
      cursors({ 'aaa', 'bbb', 'ccc', 'ddd' }, 'QjQ')
      eq({ { 0, 0 }, { 1, 0 } }, anchors())
      eq({ 2, 0 }, api.nvim_win_get_cursor(0))
      clear_cursors()
      eq(0, ncursors())
      feed('G$') -- Move the primary away.
      feed('gQ')
      eq({ { 0, 0 }, { 1, 0 } }, anchors())
      eq({ 2, 0 }, api.nvim_win_get_cursor(0)) -- Primary cursor position is restored too.
      feed('Gx') -- The restored cursors cascade.
      eq({ 'aa', 'bb', 'ccc', 'dd' }, get_lines())
      -- The snapshot extmarks are shifted by intervening edits.
      clear_cursors()
      feed('ggO<Esc>') -- New line on top shifts the snapshot down.
      feed('gQ')
      eq({ { 1, 0 }, { 2, 0 } }, anchors())
      -- No-op if multicursor is already active.
      feed('gQ')
      eq('gQ: multicursor session is active', n.exec_capture('1messages'))
    end)

    it(':g//normal! Q places a cursor at each match', function()
      fn.setline(1, { 'foo a', 'bar b', 'foo c', 'baz d', 'foo e' })
      command('g/foo/normal! Q')
      eq(3, ncursors())
      feed('A!<Esc>') -- edit applies once per line (primary ends on the last match)
      eq({ 'foo a!', 'bar b', 'foo c!', 'baz d', 'foo e!' }, get_lines())
    end)

    it('Q in operator-pending mode aborts the operator', function()
      -- nv_Q: checkclearop() clears the pending operator, no cursor.
      fn.setline(1, { 'one two' })
      feed('gg0')
      feed('dQ')
      eq({ 'one two' }, get_lines())
      eq(0, ncursors())
      feed('wx') -- "w" moves (the "d" is gone), then x deletes one char
      eq({ 'one wo' }, get_lines())
    end)

    it('Q then edit applies once; primary-overlapping cursor stays synced', function()
      fn.setline(1, { 'ab', 'cd' })
      feed('Q')
      eq(1, ncursors())
      feed('x') -- The primary's own edit covers the cursor under it, applied only once.
      eq({ 'b', 'cd' }, get_lines())
      eq({ { 0, 0 } }, anchors())
      feed('jx') -- Move with follow=OFF, the cursor is no longer "primary-overlapping".
      eq({ '', 'd' }, get_lines())

      -- Insert-session ESC moves the primary; the primary-overlapping cursor stays synced.
      for _, keys in ipairs({ 'i<Esc>', 'a<Esc>', 'aX<Esc>', 'A<Esc>', 'cwX<Esc>', 'oX<Esc>' }) do
        clear_cursors()
        cursors({ 'abcd', 'efgh' }, 'lQjQ')
        feed(keys)
        local cur = api.nvim_win_get_cursor(0)
        eq({ cur[1] - 1, cur[2] }, anchors()[2], keys)
      end
    end)

    it('Q on an existing cursor removes it (toggle)', function()
      fn.setline(1, { 'aaa', 'bbb' })
      feed('Q')
      eq(1, ncursors())
      feed('Q') -- toggle off: multicursor mode ends
      eq(0, ncursors())
      feed('QjQk')
      eq(2, ncursors())
      feed('Q') -- removes only the cursor under the primary
      eq(1, ncursors())
      feed('x') -- the remaining cursor still cascades
      eq({ 'aa', 'bb' }, get_lines())
    end)

    it('Q not allowed in a macro (recording or executing)', function()
      -- |mcursor-limitations|: Q beeps (no cursor) while recording or executing a macro.
      fn.setline(1, { 'aaa', 'bbb', 'ccc' })
      feed('gg0')
      feed('qq')
      feed('Q') -- Recording a macro: not allowed (but still recorded).
      feed('zqj') -- Likewise "zq".
      feed('q')
      eq(0, ncursors())
      feed('@q') -- executing the recorded "Q": not allowed either
      eq(0, ncursors())
      feed('Q') -- outside a macro: works
      eq(1, ncursors())
    end)

    it('1Q adds, 2Q removes (no toggle); "zq" adds to existing cursors', function()
      fn.setline(1, { 'foo bar foo' })
      feed('gg0fbQ') -- A cursor on "bar".
      feed('0*') -- Sets the last search pattern; the cursor lands on the second "foo".
      feed('zqn') -- Place a cursor at each "foo".
      -- Also under the primary: "zq" does not cascade, so its dedupe does not drop that cursor.
      eq({ { 0, 0 }, { 0, 4 }, { 0, 8 } }, anchors())
      feed('0fb')
      feed('1Q1Q') -- No-op (idempotent).
      eq(3, ncursors())
      feed('0')
      feed('2Q2Q') -- Removes the first "foo" cursor, then no-op.
      eq(2, ncursors())
      feed('1Q')
      eq(3, ncursors())
      feed('$') -- The primary edits a fourth position.
      feed('x')
      eq({ 'oo ar o' }, get_lines())
    end)
  end)

  describe('{Visual}Q', function()
    it('places cursor on each selected line', function()
      fn.setline(1, { 'aaa', 'bbb', 'ccc' })
      feed('ggvjQ') -- selection spans lines 1-2, cursor ends on line 2
      eq('n', fn.mode()) -- Visual mode ended
      eq({ 2, 0 }, api.nvim_win_get_cursor(0)) -- primary: unmoved, where the selection ended
      eq({ { 0, 0 }, { 1, 0 } }, anchors()) -- One per selected line, including under the primary.

      -- Cursors align by screen (not byte) column. A multibyte char before the cursor must not
      -- shift other cursors.
      clear_cursors()
      api.nvim_buf_set_lines(0, 0, -1, true, { 'é123', 'abcdef' })
      feed('gg0llvjQ') -- Visual from "2" (line 1) down; cursor ends on "c" (screen column 3)
      eq({ 2, 2 }, api.nvim_win_get_cursor(0)) -- primary: unmoved, on "c" (screen column 3)
      feed('x')
      eq({ 'é13', 'abdef' }, get_lines())

      -- Each line, also where the cursor column is outside the selection: before '< (charwise), or
      -- past a short line (blockwise).
      clear_cursors()
      api.nvim_buf_set_lines(0, 0, -1, true, { 'hello world', 'foo', '' })
      feed('gg0wv}Q') -- From "world" to the blank line: the cursor column is 0.
      eq({ { 0, 0 }, { 1, 0 }, { 2, 0 } }, anchors())
      clear_cursors()
      api.nvim_buf_set_lines(0, 0, -1, true, { 'abc', 'd', 'efg' })
      feed('gg0ll<C-v>jjQ')
      eq({ { 0, 2 }, { 1, 0 }, { 2, 2 } }, anchors())
    end)

    it('V{motion}Q keeps primary at selection-end; "$": each line end', function()
      fn.setline(1, { 'aaaa', 'cc', 'dddd', 'eeee' })
      feed('gg0ll') -- screen column 3 on line 1
      feed('Vjj') -- linewise down to line 3; the cursor ends on line 3
      feed('Q')
      eq({ 3, 2 }, api.nvim_win_get_cursor(0)) -- Primary is unmoved (line 3).
      -- One cursor per selected line at the shared screen column; a short line at its end ("j").
      feed('iX<Esc>')
      eq({ 'aaXaa', 'cXc', 'ddXdd', 'eeee' }, get_lines())
      -- {Visual}Q enabled follow-mode (q=).
      feed('$')
      eq({ { 0, 4 }, { 1, 2 }, { 2, 4 } }, anchors())
      -- After "$" (curswant): a cursor at each line end. Also on the last buffer line.
      clear_cursors()
      api.nvim_buf_set_lines(0, 0, -1, true, { 'aaaa', 'cc', 'dddd' })
      feed('ggVG$Q')
      eq({ { 0, 3 }, { 1, 1 }, { 2, 3 } }, anchors())
    end)

    it('after an <expr> mapping does not replay the mapping keys #41857', function()
      command('xnoremap <expr> is "ip"') -- selects the inner paragraph
      api.nvim_buf_set_lines(0, 0, -1, true, { 'a1', 'a2', 'a3', '', 'b1', 'b2' })
      feed('gg0j') -- line 2, inside the first paragraph
      feed('vis') -- Visual + the <expr> mapping: selects lines 1-3
      feed('Q') -- a cursor on each selected line
      eq(3, ncursors())
      feed('iX<Esc>') -- the mapping keys ("s", "Q") must NOT be replayed
      eq({ 'Xa1', 'Xa2', 'Xa3', '', 'b1', 'b2' }, get_lines())
    end)
  end)

  describe('zq', function()
    it('zq{search} places a cursor at each match', function()
      fn.setline(1, { 'foo bar foo', 'baz foo qux', 'foobar foo' })
      feed('gg0') -- on the first "foo"
      feed('*') -- whole-word pattern; the cursor moves to the next match
      eq(1, api.nvim_get_vvar('hlsearch'))
      feed('zqn')
      eq(0, api.nvim_get_vvar('hlsearch')) -- ":nohlsearch", workaround for #41629.
      -- 4 whole-word "foo" matches ("foobar" excluded), including the primary's.
      eq(4, ncursors())
      -- The primary cursor does not move ("*" left it on the second match).
      eq({ 1, 8 }, api.nvim_win_get_cursor(0))
      feed('cwXXX<Esc>')
      eq({ 'XXX bar XXX', 'baz XXX qux', 'foobar XXX' }, get_lines())
      -- "zqgn" is the same; so is a backward search ("zq#").
      clear_cursors()
      feed('uzqgn')
      eq(4, ncursors())
      clear_cursors()
      feed('zq#')
      eq(4, ncursors())
      eq(0, api.nvim_get_vvar('searchforward')) -- The motion's direction is preserved.

      -- A "/" search likewise, also with several matches per line.
      clear_cursors()
      api.nvim_buf_set_lines(0, 0, -1, true, { 'ab ab ab', 'xx ab' })
      feed('gg0/ab<CR>') -- the cursor lands on the second "ab"
      feed('zqn')
      eq(4, ncursors())
      feed('x')
      eq({ 'b b b', 'xx b' }, get_lines())

      -- "\%V" pattern matches in the selection ('< '>) only. #42302
      clear_cursors()
      cursors({ 'foo bar baz', 'bar baz foo', 'baz foo bar', '', 'foo' }, '')
      feed('vip<Esc>/\\%Vfoo<CR>')
      eq({ 3, 4 }, api.nvim_win_get_cursor(0))
      feed('zqn')
      eq({ { 0, 0 }, { 1, 8 }, { 2, 4 } }, anchors())

      -- In mappings: an operator alias ("gz"); an edit after "zq" applies at every cursor it placed.
      clear_cursors()
      n.exec_lua(function()
        vim.keymap.set('n', 'gz', function()
          return 'zq'
        end, { expr = true })
      end)
      command('nnoremap <F3> zq*cgnX<Esc>')
      api.nvim_buf_set_lines(0, 0, -1, true, { 'foo bar', 'foo baz', 'qux foo' })
      feed('gg0gz*')
      eq(3, ncursors())
      clear_cursors()
      feed('<F3>')
      eq({ 'X bar', 'X baz', 'qux X' }, get_lines())

      -- Placement uses the real search engine, so it matches what "n" finds under the current
      -- case options. 'ignorecase': "/foo" matches all three cases.
      clear_cursors()
      command('set ignorecase')
      api.nvim_buf_set_lines(0, 0, -1, true, { 'Foo foo FOO' })
      feed('gg0/foo<CR>')
      feed('zqn')
      eq(3, ncursors())
      feed('gUiw')
      eq({ 'FOO FOO FOO' }, get_lines())

      -- 'smartcase': an uppercase letter in the pattern forces case-sensitivity.
      clear_cursors()
      command('set smartcase')
      api.nvim_buf_set_lines(0, 0, -1, true, { 'Foo foo Foo' })
      feed('gg0/Foo<CR>') -- only the two "Foo"s, not "foo"
      feed('zqn')
      eq(2, ncursors())
      feed('x')
      eq({ 'oo foo oo' }, get_lines())

      -- 'nowrapscan': from the match at (or after) primary; none if no match.
      clear_cursors()
      command('set nowrapscan')
      api.nvim_buf_set_lines(0, 0, -1, true, { 'foo x' })
      fn.setreg('/', 'foo')
      feed('$zqN') -- Backwards. Places at "x".
      eq(0, ncursors())
      api.nvim_buf_set_lines(0, 0, -1, true, { 'foo bar foo' })
      feed('$hzq#') -- Mid-word on the last "foo": at its start.
      eq({ { 0, 8 } }, anchors())
      eq({ 1, 8 }, api.nvim_win_get_cursor(0))
    end)

    it('zq{motion} {Visual} bounds, per-cursor gv', function()
      -- Motion: each step, like typing the motion again. The primary stays, and gets a cursor.
      local screen = Screen.new(30, 5)
      cursors({ 'aa bb cc', 'dd ee' }, '')
      feed('zqw')
      screen:expect({
        grid = [[
          {17:^a}a {17:b}b {17:c}c                      |
          {17:d}d {17:ee}                         |
          {1:~                             }|*2
                                        |
        ]],
        condition = function()
          eq('normal', screen.mode) -- Not "operator".
        end,
      })
      eq({ 1, 0 }, api.nvim_win_get_cursor(0))
      -- ("w" on the last word stops at its end.)
      eq({ { 0, 0 }, { 0, 3 }, { 0, 6 }, { 1, 0 }, { 1, 3 }, { 1, 4 } }, anchors())
      -- A count applies to the motion ("2zqw" is "zq2w": every 2nd word).
      clear_cursors()
      cursors({ 'aa bb cc dd ee' }, '')
      feed('2zqw')
      eq({ { 0, 0 }, { 0, 6 }, { 0, 12 }, { 0, 13 } }, anchors())
      -- Forward motions only: a backward motion has no step after the cursor.
      clear_cursors()
      feed('$zqb')
      eq(0, ncursors())
      -- Screen-line motion: each row of a wrapped line, as displayed ('linebreak').
      clear_cursors()
      command('setlocal linebreak')
      cursors({ 'aaaaaaa bbbbbbb ccccccc ddddddd eeeeeee fffffff ggggggg hhhhhhh' }, '')
      feed('zqgj')
      eq({ { 0, 0 }, { 0, 24 }, { 0, 48 } }, anchors())
      -- A step that stays ("ti" before an "i") retries from the next char.
      clear_cursors()
      cursors({ '#include <limits.h>' }, '')
      feed('zqti')
      eq({ { 0, 0 }, { 0, 10 }, { 0, 12 } }, anchors())
      -- A search that wraps on its first step (no match after the cursor).
      clear_cursors()
      fn.setline(1, { 'foo x foo y' })
      feed('/foo<CR>$zqn')
      eq({ 1, 0 }, api.nvim_win_get_cursor(0)) -- Not on a match: moves to the next one, like "n".
      eq({ { 0, 0 }, { 0, 6 } }, anchors())
      clear_cursors()
      feed('Gzqj') -- "j" fails on the last line.
      eq(1, ncursors())
      -- 3-key motion ("g`a").
      clear_cursors()
      feed('0fxmagg0zqg`a')
      eq({ { 0, 0 }, { 0, 4 } }, anchors())
      -- The steps do not scroll the window.
      clear_cursors()
      api.nvim_buf_set_lines(0, 0, -1, true, fn['repeat']({ 'x' }, 100))
      feed('50Gztzqj')
      eq({ 50, 50 }, { fn.line('w0'), fn.line('.') })
      -- The primary is considered a zq "step" only if the motion lands on it.
      clear_cursors()
      cursors({ 'xx', 'xbc a da' }, 'jl')
      feed('zqfa')
      eq({ 2, 4 }, api.nvim_win_get_cursor(0))
      eq({ { 1, 4 }, { 1, 7 } }, anchors())
      clear_cursors()
      feed('zqfz') -- Fails from the primary (no "z").
      eq({ 2, 4 }, api.nvim_win_get_cursor(0))
      eq(0, ncursors())

      -- {Visual}zq{motion} limits to the selection. Primary + existing cursor (1:3) stays.
      clear_cursors()
      cursors({ 'aa bb', 'cc dd', 'ee ff', 'gg hh' }, 'j')
      feed('gg3lQ2G0Vjzqw')
      eq({ 3, 0 }, api.nvim_win_get_cursor(0))
      eq({ { 0, 3 }, { 1, 0 }, { 1, 3 }, { 2, 0 }, { 2, 3 } }, anchors())
      -- Follow mode ("q="): the motion is the operator's ("operator" atom), not followed.
      clear_cursors()
      cursors({ 'aa bb', 'cc dd', 'ee ff', 'gg hh' }, '')
      feed('3lQ2G01q=')
      atoms_start()
      feed('zqw')
      eq_partial({ type = 'operator', keys = 'zqw' }, atom_last())
      eq(
        { { 0, 3 }, { 1, 0 }, { 1, 3 }, { 2, 0 }, { 2, 3 }, { 3, 0 }, { 3, 3 }, { 3, 4 } },
        anchors()
      )
      feed('2q=')
      -- "*" searches the word at the cursor, not at the selection start.
      clear_cursors()
      cursors({ 'aa bb', 'bb aa', 'aa bb' }, '')
      feed('Vjzq*')
      eq({ 2, 0 }, api.nvim_win_get_cursor(0))
      eq({ { 0, 3 }, { 1, 0 } }, anchors())

      -- Failed motion does not place cursors.
      clear_cursors()
      feed('Vkzq/zz<CR>') -- Failed motion: no cursors, the cursor stays.
      eq({ 1, 0 }, api.nvim_win_get_cursor(0))
      eq(0, ncursors())
      feed('Vjzqfx') -- Failed from selection start (no "x").
      eq({ 2, 0 }, api.nvim_win_get_cursor(0))
      eq(0, ncursors())

      -- The steps iterate from the selection-start until selection-end.
      -- The steps are internal, not captured/cascaded.
      command('xnoremap j gj')
      command('autocmd CmdAtom * let g:atoms = 1')
      for motion, want in pairs({
        ['0'] = { { 1, 0 } },
        ['^'] = { { 1, 2 } },
        ['$'] = { { 1, 6 } },
        w = { { 1, 2 }, { 1, 5 }, { 2, 0 }, { 3, 2 } },
        j = { { 1, 0 }, { 2, 0 }, { 3, 0 } }, -- One per line, at the cursor column.
        ['+'] = { { 1, 2 }, { 2, 0 }, { 3, 2 } },
      }) do
        clear_cursors()
        cursors({ 'x', '  aa bb', 'cc', '  dd', 'y' }, '')
        feed('jV2jzq' .. motion)
        eq(want, anchors(), motion)
        -- The primary (4:0) is a "j" step and stays; else it moves to the first step.
        local first = want[1]
        local cursor = motion == 'j' and { 4, 0 } or { first[1] + 1, first[2] }
        eq(cursor, api.nvim_win_get_cursor(0), motion)
      end

      -- {Visual}zq blockwise: each line, bounded by blockwise columns (or short-line end).
      clear_cursors()
      cursors({ 'abc', 'def', 'g', '', 'hij' }, '')
      feed('<C-v>4jzql')
      eq({ { 0, 0 }, { 1, 0 }, { 2, 0 }, { 3, 0 }, { 4, 0 } }, anchors())
      clear_cursors()
      cursors({ 'abc', 'def', 'g', '', 'hij' }, '')
      feed('l<C-v>4jzql')
      eq({ 5, 1 }, api.nvim_win_get_cursor(0))
      eq({ { 0, 1 }, { 1, 1 }, { 2, 1 }, { 3, 0 }, { 4, 1 } }, anchors())
      feed('A;<Esc>')
      eq({ 'abc;', 'def;', 'g;', ';', 'hij;' }, get_lines())
      feed('u')

      -- A search motion only stops at a match.
      clear_cursors()
      fn.setreg('/', 'e')
      feed('gg0l<C-v>4jzqn')
      eq({ 2, 1 }, api.nvim_win_get_cursor(0))
      eq({ { 1, 1 } }, anchors())
      clear_cursors()
      cursors({ 'aa bb cc dd', 'ee ff gg hh' }, '')
      feed('3l<C-v>j4lzqw')
      eq({ { 0, 3 }, { 0, 6 }, { 1, 3 }, { 1, 6 } }, anchors())
      eq({ 1, 3 }, api.nvim_win_get_cursor(0)) -- Not on a step: moved to the first.

      -- "gv" selects per-cursor visual areas defined by "zq{search}".
      clear_cursors()
      cursors({ 'foo x foo', 'bar foo' }, '')
      feed('zq*gvcX<Esc>')
      eq({ 'X x X', 'bar X' }, get_lines())
      -- Also an existing cursor (its '< '> "fo").
      clear_cursors()
      cursors({ 'foo bar foo' }, 'Qwvly')
      feed('/foo<CR>zqngvcX<Esc>')
      eq({ 'X bar X' }, get_lines())
      -- A zq step on an existing cursor sets its '< '> too. Matches "foo" (not "fo" from "vly").
      clear_cursors()
      cursors({ 'x foo', 'y foo', 'z foo' }, '')
      feed('Vjzq/foo<CR>')
      eq({ 1, 2 }, api.nvim_win_get_cursor(0))
      feed('gvcX<Esc>')
      eq({ 'x X', 'y X', 'z foo' }, get_lines())
      clear_cursors() -- The session end keeps the primary's '< '> (its "gv" selection).
      feed('<Esc>')
      eq({ 'v', 1, 1 }, { fn.visualmode(), fn.line("'<"), fn.line("'>") })

      -- Not supported: textobjects, non-motions ("zqx"), non-repeatable ("label" plugin).
      clear_cursors()
      cursors({ 'aa bb cc' }, '')
      n.exec_lua(function()
        vim.keymap.set('o', '<F2>', function()
          vim.api.nvim_win_set_cursor(0, { 1, 6 })
        end)
      end)
      for _, keys in ipairs({ 'zqiw', 'zqx', 'zq<F2>' }) do
        feed(keys)
        eq(0, ncursors(), keys)
        eq({ 1, 0 }, api.nvim_win_get_cursor(0), keys)
      end
      eq({ 'aa bb cc' }, get_lines())
    end)

    it('does nothing without a previous search (E35)', function()
      fn.setline(1, { 'foo foo' })
      feed('zqn')
      eq(0, ncursors())
      feed('vlzqgn') -- {Visual}zq likewise adds nothing.
      eq(0, ncursors())
    end)

    it('{Visual}zqgn limits matches to selection (linewise)', function()
      api.nvim_buf_set_lines(0, 0, -1, true, { 'foo one', 'foo foo', 'foo y foo', 'foo end' })
      feed('gg0/foo<CR>') -- pattern; cursor lands on line 2's first "foo"
      feed('Vj') -- linewise: lines 2-3
      feed('zqgn')
      -- 4 matches within lines 2-3 (line 1/4 "foo" are excluded), including the primary's.
      eq(4, ncursors())
      eq({ 3, 0 }, api.nvim_win_get_cursor(0)) -- primary stays put (selection end), not moved
      feed('x') -- the selection ended on a match, so the primary edits with the others
      eq({ 'foo one', 'oo oo', 'oo y oo', 'foo end' }, get_lines())

      -- Charwise selection only matches within its columns.
      clear_cursors()
      api.nvim_buf_set_lines(0, 0, -1, true, { 'foo foo', 'bar', 'foo foo' })
      feed('gg0/foo<CR>') -- cursor on line 1's second "foo"
      feed('vj') -- Charwise from line 1's second "foo" into line 2.
      feed('zqgn')
      -- Not line 1's first "foo" (before the selection), nor line 3.
      eq({ 1, 4 }, api.nvim_win_get_cursor(0))
      eq({ { 0, 4 } }, anchors())
    end)
  end)

  describe('mouse', function()
    it('<C-LeftMouse> toggles a cursor at the click, without moving the primary', function()
      command('set mousetime=0') -- repeated clicks must not count as double-clicks
      fn.setline(1, { 'aaa', 'bbb', 'ccc' })
      feed('gg0')
      api.nvim_input_mouse('left', 'press', 'C', 0, 2, 0) -- ctrl-click on line 3
      api.nvim_input_mouse('left', 'release', 'C', 0, 2, 0)
      -- The primary did not move; a cursor was added at left-click.
      eq(1, fn.line('.'))
      eq({ { 2, 0 } }, anchors())
      feed('x') -- cascades to the clicked position
      eq({ 'aa', 'bbb', 'cc' }, get_lines())
      -- CTRL-click on the existing cursor removes it (toggle).
      api.nvim_input_mouse('left', 'press', 'C', 0, 2, 0)
      api.nvim_input_mouse('left', 'release', 'C', 0, 2, 0)
      eq(0, ncursors())

      -- Toggling another cursor keeps the cursor under the primary.
      feed('Q')
      for _ = 1, 2 do
        api.nvim_input_mouse('left', 'press', 'C', 0, 2, 0)
        api.nvim_input_mouse('left', 'release', 'C', 0, 2, 0)
      end
      eq({ { 0, 0 } }, anchors())
      feed('Q')

      -- CTRL-click keeps "q=" follow-mode (unlike Q).
      feed('ggQj')
      feed('q=')
      api.nvim_input_mouse('left', 'press', 'C', 0, 2, 0)
      api.nvim_input_mouse('left', 'release', 'C', 0, 2, 0)
      feed('l')
      eq({ { 0, 1 }, { 2, 1 } }, anchors()) -- Still following: the motion cascaded.
      feed('q=') -- Off.
      -- No-op in Insert mode.
      feed('i')
      api.nvim_input_mouse('left', 'press', 'C', 0, 0, 1)
      api.nvim_input_mouse('left', 'release', 'C', 0, 0, 1)
      eq(2, ncursors())
      eq(2, fn.line('.'))
      eq('i', fn.mode())
      feed('<Esc>')
    end)

    it('middle-click paste applies once', function()
      -- Fake clipboard provider: "*" must not touch the real system clipboard.
      clear('--cmd', 'set rtp^=test/functional/fixtures')
      fn.setline(1, { 'abc', 'def', 'ghi' })
      fn.setreg('*', 'NEW') -- middle-click pastes the * register
      feed('gg0')
      api.nvim_input_mouse('middle', 'press', '', 0, 2, 0)
      api.nvim_input_mouse('middle', 'release', '', 0, 2, 0)
      feed('<Ignore>')
      -- Sanity: middle-click pastes (no cursors yet).
      local _, pasted = table.concat(get_lines(), '\n'):gsub('NEW', '')
      eq(1, pasted)
      feed('ggQjQ2j') -- cursors on lines 1-2, primary below
      api.nvim_input_mouse('middle', 'press', '', 0, 0, 0)
      api.nvim_input_mouse('middle', 'release', '', 0, 0, 0)
      feed('<Ignore>')
      -- One more paste at the click position; no paste at the other cursors.
      _, pasted = table.concat(get_lines(), '\n'):gsub('NEW', '')
      eq(2, pasted)
    end)
  end)

  describe('normal-mode cascade', function()
    it("cursor-local marks ('[ '] '. '^)", function()
      cursors({ 'aa bb', 'cc dd' }, 'Qj')
      feed('gUiw')
      eq({ 'AA bb', 'CC dd' }, get_lines())
      -- Each cursor's replay set its own change marks, so a mapping reading them acts per cursor.
      command('nnoremap <F2> `[v`]u')
      feed('<F2>')
      eq({ 'aa bb', 'cc dd' }, get_lines())

      -- '. and '^ are per-cursor: a cascaded mapping jumps to their cursor-local positions.
      clear_cursors()
      cursors({ 'abord1 line', 'abord2 line', 'abord3 line' })
      command([[nnoremap <F4> lx$`.iZ<Esc>]])
      feed('<F4>')
      eq({ 'aZord1 line', 'aZord2 line', 'aZord3 line' }, get_lines())
      eq({ 3, 1 }, api.nvim_buf_get_mark(0, '.'))
      eq({ 3, 2 }, api.nvim_buf_get_mark(0, '^'))

      -- The primary's marks are shifted by edits from other cursors.
      clear_cursors()
      cursors({ 'a', 'b', 'c', 'd', 'e' }, 'Q3j')
      feed('dd') -- Delete line 1.
      eq({ 'b', 'c', 'e' }, get_lines())
      eq(3, fn.getpos("'[")[2])

      -- A cursor without a change yet has no '., like a new editor, so "`." fails there (E20).
      clear_cursors()
      command('let v:errmsg = ""')
      api.nvim_buf_set_lines(0, 0, -1, true, { 'abc', 'def', 'ghi', 'jkl' })
      feed('Gx') -- The primary's change.
      feed('ggQjQjq=`.q=')
      eq({ { 0, 0 }, { 1, 0 } }, anchors())
      eq({ 4, 0 }, api.nvim_win_get_cursor(0))
      eq('E20: Mark not set', api.nvim_get_vvar('errmsg'))
    end)

    it('CTRL-C interrupts the cascade; one "u" undoes the partial edit', function()
      local nlines = 5000
      local lines = {} ---@type string[]
      for i = 1, nlines do
        lines[i] = 'aaa'
      end
      api.nvim_buf_set_lines(0, 0, -1, true, lines)
      api.nvim_win_set_cursor(0, { 1, 0 })
      for i = 2, nlines do
        add_cursor(0, { i, 0 })
      end
      eq(nlines - 1, ncursors())

      -- Interrupt from in-process on_key handler. The cascade runs too fast for test-runner CTRL-C.
      n.exec_lua(function()
        _G.keys_seen, _G.cascading_seen = 0, false
        vim.on_key(function()
          _G.keys_seen = _G.keys_seen + 1
          _G.cascading_seen = _G.cascading_seen or vim.v.cascading
          if _G.keys_seen == 1000 then
            vim.fn.interrupt()
          end
        end)
      end)

      feed('x') -- Primary edit + cascade over ~5000 cursors...
      n.poke_eventloop()
      eq(true, n.exec_lua('return _G.cascading_seen'))
      eq(false, api.nvim_get_vvar('cascading')) -- Reset by the interrupted cascade.
      local edited, unedited = 0, 0
      for _, l in ipairs(get_lines()) do
        if l == 'aa' then
          edited = edited + 1
        elseif l == 'aaa' then
          unedited = unedited + 1
        end
      end
      eq(nlines, edited + unedited) -- no line was half-edited
      eq(true, edited >= 1) -- the primary's own edit happened
      eq(true, unedited >= 1) -- >=1 cursor did NOT cascade
      -- The partial cascade is still one undo block.
      feed('u')
      eq(lines, get_lines())
    end)

    it('line inserts shift other cursors; u restores them', function()
      -- "o" inserts a line at each cursor; cursors below must shift. With the primary between the
      -- cursors, its own insert shifts the other cursors' extmarks BEFORE the replays.
      for _, case in ipairs({ { 'QjQj', 6 }, { 'QjjQk', 4 } }) do
        local place, primary = case[1], case[2]
        clear_cursors()
        cursors({ 'aaa', 'bbb', 'ccc' }, place)
        feed('oX<Esc>')
        eq({ 'aaa', 'X', 'bbb', 'X', 'ccc', 'X' }, get_lines(), place)
        eq(primary, fn.line('.'), place) -- The primary shifted too.
        -- Undo moves every cursor back (cursor extmarks restore on undo).
        feed('u')
        eq({ 'aaa', 'bbb', 'ccc' }, get_lines(), place)
        feed('x')
        eq({ 'aa', 'bb', 'cc' }, get_lines(), place)
      end
    end)

    it('per-cursor on fold contents, not the fold itself', function()
      -- If the primary cursor operates on a closed fold it applies to the whole fold
      -- (|fold-behavior|); but *replayed* edits/motions ignore folds, and operate on the per-cursor
      -- text within folds (if there happens to be one at the given cursor).

      fn.setline(1, { 'aaa', 'bbb', 'ccc', 'ddd' })
      feed('3G0Q')
      command('2,4fold')
      eq(2, fn.foldclosed(3))
      feed('gg0')
      feed('x')
      eq({ 'aa', 'bbb', 'cc', 'ddd' }, get_lines())
      feed('dd')

      -- Replayed "dd" deletes only the line (within the fold) at cursor. And the stays closed.
      eq({ 'bbb', 'ddd' }, get_lines())
      eq({ 1, 2 }, { fn.foldclosed(1), fn.foldclosedend(1) })
      eq({ { 1, 0 } }, anchors())

      -- Insert-cascade entry ("cc") acts on the fold contents, not the fold itself.
      clear_cursors()
      feed('zE') -- Eliminate the fold above, it would misdirect "3j" below.
      cursors({ 'aaa', 'bbb', 'ccc', 'ddd', 'eee' }, '3jQgg')
      command('3,5fold')
      eq(3, fn.foldclosed(4))
      feed('gg')
      feed('ccX<Esc>')
      eq({ 'X', 'bbb', 'ccc', 'X', 'eee' }, get_lines())
      eq({ 3, 5 }, { fn.foldclosed(4), fn.foldclosedend(4) })
      eq({ { 3, 0 } }, anchors())

      -- Replayed fold command ("zN") must not re-enable fold semantics mid-cascade.
      clear_cursors()
      feed('zE')
      command('nnoremap X zN:normal! dd<CR>')
      cursors({ 'aaa', 'bbb', 'ccc', 'ddd', 'eee', 'fff' }, '3jQgg')
      command('3,5fold')
      feed('gg')
      feed('X') -- Performs "dd".
      eq({ 'bbb', 'ccc', 'eee', 'fff' }, get_lines())
      eq({ 2, 3 }, { fn.foldclosed(2), fn.foldclosedend(2) })

      -- Primary cursor keeps the usual |fold-behavior|: its "dd" deletes the whole fold.
      -- But the replay does not: it only deletes the line at each cursor.
      clear_cursors()
      feed('zE')
      cursors({ 'aaa', 'bbb', 'ccc', 'ddd', 'eee', 'fff' }, '4jQgg')
      command('2,3fold')
      feed('2G') -- Into the closed fold.
      feed('dd')
      eq({ 'aaa', 'ddd', 'fff' }, get_lines())
      eq({ { 2, 0 } }, anchors())

      -- Follow-mode motions also ignore closed folds. Replayed "j" steps into the fold.
      clear_cursors()
      feed('zE')
      cursors({ 'aaa', 'bbb', 'ccc', 'ddd', 'eee', 'fff', 'ggg' }, 'Q4j')
      command('2,4fold')
      feed('q=')
      feed('jj')
      eq({ { 2, 0 } }, anchors())
      eq(7, fn.line('.'))
      eq(2, fn.foldclosed(3))
    end)

    it('CTRL-D scrolling does not affect the other cursors', function()
      local screen = Screen.new(30, 10)
      local l = {}
      for i = 1, 50 do
        l[#l + 1] = ('line%d'):format(i)
      end
      cursors(l)
      -- Scrolling is viewport-dependent, not repeatable. Other cursors do not move, even in
      -- follow-mode.
      feed('<C-d>')
      eq({ { 0, 0 }, { 1, 0 } }, anchors())
      feed('q=')
      feed('<C-d>')
      feed('q=')
      eq({ { 0, 0 }, { 1, 0 } }, anchors())
      feed('<C-u>')
      -- An edit still cascades to the off-screen cursors, and the viewport stays anchored
      -- (replays scroll the window; the cascade restores it).
      feed('x')
      eq({ 'ine1', 'ine2' }, { get_lines()[1], get_lines()[2] })
      screen:expect([[
        line5                         |
        line6                         |
        ^ine7                          |
        line8                         |
        line9                         |
        line10                        |
        line11                        |
        line12                        |
        line13                        |
                                      |
      ]])
    end)
  end)

  describe('composite/mapping', function()
    it('Visual-mode mapping that creates cursors (Q) #41694', function()
      command('xmap I Q0i')

      -- The mapping itself creates the cursors; until then, nothing consumes atoms.
      cursors({ 'test', 'nvim', '', 'test', 'nvim' }, '')
      feed('gg$jjjVjI')
      feed('bad<Esc>')
      eq({ 'test', 'nvim', '', 'badtest', 'badnvim' }, get_lines())

      -- Existing cursors, and a CmdAtom consumer:
      clear_cursors()
      cursors({ 'test', 'nvim', '', 'test', 'nvim' }, '')
      feed('gg$Qjjj')
      atoms_start()
      feed('VjI')
      feed('bad<Esc>')
      eq({ 'badtest', 'nvim', '', 'badtest', 'badnvim' }, get_lines())
      -- "Q" is excluded: it is cursor-management, not part of the edit.
      eq({ '01i\27ibad\27' }, atoms_tail(1))
    end)

    it('jump (absolute motion) in a mapping is not replayed, like a mark', function()
      -- "G" would move every cursor to the same line; only the edit replays per-cursor.
      command('nnoremap X Gdd')
      cursors({ 'a', 'b', 'c', 'd' }, 'jQ')
      feed('X')
      eq({ 'a', 'c' }, get_lines())
    end)

    it('global op (undo/redo, g CTRL-A, Q) does not cascade', function()
      -- Mapping that performs a "global op" must not cascade.

      -- vim-repeat maps u/U/<C-R> to undo/redo wrappers.
      fn.setline(1, { 'aaa', 'bbb', 'ccc' })
      feed('gg0Qj0Qj0') -- 3 cursors
      feed('x') -- one cascade: aa,bb,cc
      eq({ 'aa', 'bb', 'cc' }, get_lines())
      command('nnoremap <silent> u :<C-U>undo<CR>')
      command('nnoremap <silent> <C-R> :<C-U>redo<CR>')
      feed('u') -- One undo of the cascade, not per-cursor.
      eq({ 'aaa', 'bbb', 'ccc' }, get_lines())
      feed('<C-R>') -- Redo mapping does not cascade.
      eq({ 'aa', 'bb', 'cc' }, get_lines())
      -- Nested normal_execute() after the undo, in the same mapping.
      command('nnoremap <silent> u :<C-U>undo <Bar> normal! l<CR>')
      feed('u')
      eq({ 'aaa', 'bbb', 'ccc' }, get_lines())

      -- Follow-mode, where the undo's cursor-move would attempt LHS-replay. #42037
      clear_cursors()
      command('nnoremap u u<Cmd>let g:did_u = 1<CR>') -- Multi-command RHS.
      command('nnoremap <C-R> <C-R>')
      command('nnoremap gm yiwp')
      cursors({ 'aa', 'bb' }, 'vipQ')
      feed('gmgm')
      eq({ 'aaaaaaaa', 'bbbbbbbb' }, get_lines())
      feed('u')
      eq({ 'aaaa', 'bbbb' }, get_lines())
      feed('u')
      eq({ 'aa', 'bb' }, get_lines())
      feed('<C-R>')
      eq({ 'aaaa', 'bbbb' }, get_lines())
      feed('0x') -- Cursors are still in place.
      eq({ 'aaa', 'bbb' }, get_lines())

      -- "U" (line-undo) is also treated as a "global op".
      clear_cursors()
      command('nnoremap U U<Cmd>let g:did_U = 1<CR>')
      cursors({ 'aaa', 'bbb' }, 'Qj0')
      feed('x')
      eq({ 'aa', 'bb' }, get_lines())
      feed('U')
      eq({ 'aaa', 'bb' }, get_lines())

      -- g CTRL-A (counter) applies once, not per-cursor. Also in follow-mode.
      command('nnoremap ,n g<C-A><Cmd>let g:did_n = 1<CR>')
      for _, place in ipairs({ 'Qj0Qj0', 'VGQ' }) do
        clear_cursors()
        cursors({ 'a', 'b', 'c' }, place)
        feed(',n')
        eq({ '1a', '2b', '3c' }, get_lines(), place)
      end

      -- Mapping that adds/removes a cursor is not LHS-replayed, though it moved (follow-mode).
      local ns = api.nvim_create_namespace('nvim.multicursor')
      command(
        ('nnoremap ,a <Cmd>call nvim_buf_set_extmark(0, %d, 1, 0, {}) <Bar> 1<CR>'):format(ns)
      )
      command('nnoremap ,r <Cmd>1<CR>2Q')
      for _, case in ipairs({
        { 'G', ',a' },
        { 'jQG', ',a' }, -- Duplicate.
        { 'QjQG', ',r' },
      }) do
        clear_cursors()
        cursors({ 'a', 'b', 'c' }, case[1])
        command('setlocal follow') -- "Q" ended follow-mode.
        feed(case[2])
        eq({ { 1, 0 } }, anchors(), case[1])
      end
    end)

    it('payload mapping (getchar, like vim-surround "ds") cascades', function()
      -- Mapping that edits via :normal, queues no cascadable atom (its own ":call" atom is
      -- emit-only). It cascades by LHS + the getchar() payload.
      n.exec(t_atom.delsurround_vim)
      fn.setline(1, { 'a (one)', 'b (two)', 'c (three)' })
      feed('gg0f(Qj0f(Qj0f(')
      atoms_start()
      feed('ds)') -- ")" is the getchar()'d payload
      eq({ 'a one', 'b two', 'c three' }, get_lines())
      -- The emitted atom carries the resolution plus the getchar()'d payload; the cascade
      -- itself re-runs `lhs` (the edit is invisible, so nothing was queued for it).
      local ev = atoms()[#atoms()]
      eq_partial({ lhs = 'ds)', keys = ':call DelSurround()\n)' }, ev)

      -- Mapping that produces no capturable keys (kKeyOpaque): <Cmd>, K_LUA. Cascades LHS.
      command('nnoremap <F3> <Cmd>normal! x<CR>')
      n.exec_lua([[vim.keymap.set('n', '<F4>', function() vim.cmd('normal! x') end)]])
      for _, lhs in ipairs({ '<F3>', '<F4>' }) do
        clear_cursors()
        fn.setline(1, { 'aaa', 'bbb', 'ccc' })
        feed('gg0QjQj')
        feed(lhs)
        eq({ 'aa', 'bb', 'cc' }, get_lines())
        eq('c', fn.getreg('"')) -- LHS replay preserves the primary's register.
      end

      -- Op-pending payload mapping (vim-sneak :omap) cascades by `keys`.
      n.exec(t_atom.minisneak_vim)
      clear_cursors()
      fn.setline(1, { 'aa (x) here', 'bb (y) here', 'cc (z) here' })
      feed('gg0QjQj')
      feed('dzhe')
      eq({ 'here', 'here', 'here' }, get_lines())

      -- Lua :omap textobject (starts Visual mode, |omap-info|) cascades by `keys`. #41482
      n.exec_lua([[
          vim.keymap.set('o', 'gt', function()
            vim.cmd('normal! viw')
          end)
        ]])
      clear_cursors()
      fn.setline(1, { 'aaa xxx', 'bbb yyy', 'ccc zzz' })
      feed('gg0wQj0wQj0w')
      feed('dgt')
      eq({ 'aaa ', 'bbb ', 'ccc ' }, get_lines())

      -- Payload mapping (getcharstr()) cascades in Normal and Visual mode. #42280
      n.exec_lua(function()
        _G.rhs = function()
          local char = vim.fn.getcharstr()
          local cursor = vim.api.nvim_win_get_cursor(0)
          vim.api.nvim_buf_set_text(0, cursor[1] - 1, cursor[2], cursor[1] - 1, cursor[2], { char })
        end
        vim.keymap.set('n', 'gh', _G.rhs)
        vim.keymap.set('x', 'gh', _G.rhs)
        vim.keymap.set('x', 'gl', ':<C-u>lua _G.rhs()<CR>')
        vim.keymap.set('x', 'gk', '<Cmd>lua _G.rhs()<CR>')
      end)
      for _, keys in ipairs({ 'ghx', 'vghx', 'vglx', 'vgkx' }) do
        clear_cursors()
        api.nvim_buf_set_lines(0, 0, -1, true, { 'aaa', 'bbb', 'ccc' })
        feed('gg0vipQ')
        feed(keys)
        eq({ 'xaaa', 'xbbb', 'xccc' }, get_lines(), keys)
        feed('<Esc>')
      end
    end)
  end)

  describe('. (dot-repeat)', function()
    it('repeats operators, pre-cursor edits, inserts and changes at all cursors', function()
      -- Operator.
      cursors({ 'aaa', 'bbb', 'ccc' })
      feed('x')
      eq({ 'aa', 'bb', 'cc' }, get_lines())
      feed('.')
      eq({ 'a', 'b', 'c' }, get_lines())
      -- An edit made before placing cursors repeats at all of them.
      clear_cursors()
      api.nvim_buf_set_lines(0, 0, -1, true, { 'aaa', 'bbb', 'ccc' })
      feed('gg0')
      feed('x')
      eq({ 'aa', 'bbb', 'ccc' }, get_lines())
      feed('QjQj')
      feed('.')
      eq({ 'a', 'bb', 'cc' }, get_lines())
      -- Insert.
      clear_cursors()
      cursors({ 'aaa', 'bbb' }, 'Qj')
      feed('iZ<Esc>')
      eq({ 'Zaaa', 'Zbbb' }, get_lines())
      feed('.')
      eq({ 'ZZaaa', 'ZZbbb' }, get_lines())
      -- Change, with a q= move between the change and the repeat.
      clear_cursors()
      cursors({ 'one two', 'one two' }, 'Qj')
      feed('cwX<Esc>')
      eq({ 'X two', 'X two' }, get_lines())
      feed('q=')
      feed('w')
      feed('q=')
      feed('.')
      eq({ 'X X', 'X X' }, get_lines())
    end)
  end)

  describe('per-cursor registers', function()
    it('yy/p roundtrips each cursor through its own register', function()
      cursors({ 'aaa', 'bbb' }, 'Qj')
      feed('yy')
      feed('p')
      eq({ 'aaa', 'aaa', 'bbb', 'bbb' }, get_lines())
    end)

    it('insert-mode <C-R>x #41933', function()
      for _, case in ipairs({
        { '0', 'yiw', { 'aaa x-aaa', 'ccc y-ccc' } },
        { 'a', '"ayiw', { 'aaa x-aaa', 'ccc y-ccc' } },
        { '"', 'yiw', { 'aaa x-aaa', 'ccc y-ccc' } },
        { '-', 'diw', { ' x-aaa', ' y-ccc' } },
      }) do
        local reg, fill, want = case[1], case[2], case[3]
        clear_cursors()
        cursors({ 'aaa x', 'ccc y' }, 'Qj0')
        feed(fill)
        feed(('A-<C-R>%s'):format(reg))
        eq(want, get_lines(), reg) -- Live, before <Esc>.
        feed('Z<Esc>')
        eq({ want[1] .. 'Z', want[2] .. 'Z' }, get_lines(), reg)
      end
    end)

    it('empty at cursor init restores as empty', function()
      fn.setline(1, { 'one two', 'three four' })
      feed('gg0')
      feed('Q') -- this cursor's snapshot: @a is EMPTY
      feed('j0')
      command([[let @a = 'LEAK']]) -- primary-only write (synthetic: no cascade)
      feed('"ap')
      -- The replay loads the other cursor's register snapshot, where @a was empty: nothing
      -- pastes there (empty registers are omitted; the primary's @a must not leak through).
      eq({ 'one two', 'tLEAKhree four' }, get_lines())
    end)

    it('dW + p swaps words using each cursor register', function()
      cursors({ 'one two', 'three four' }, 'Qj')
      feed('q=')
      feed('dW')
      eq({ 'two', 'four' }, get_lines())
      feed('E')
      feed('p')
      feed('q=')
      eq({ 'twoone ', 'fourthree ' }, get_lines())
    end)

    it('clearing joins/gathers the per-cursor registers (DWIM)', function()
      cursors({ 'one two', 'three four' }, 'Qj')
      feed('dW')
      eq({ 'two', 'four' }, get_lines())
      clear_cursors()
      -- On exit, each cursor's delete is joined (document order) into '"'.
      eq('one \nthree \n', fn.getreg('"'))
      feed('Go<Esc>p')
      eq({ 'two', 'four', '', 'one ', 'three ' }, get_lines())

      -- A cursor whose replays never wrote a register contributes nothing: it has no snapshot,
      -- so the pre-session '"' cannot be joined in as if it were that cursor's delete.
      fn.setreg('"', 'STALE')
      cursors({ '', 'abc' }, 'Qj')
      feed('x') -- writes a register at the primary only: "x" on the cursor's empty line is a no-op
      clear_cursors()
      eq('a', fn.getreg('"')) -- No contributions to join; primary's register is untouched.
      eq('v', fn.getregtype('"'))

      -- Partial-range clear deletes cursors without ending the session; no join/gather (yet).
      cursors({ 'one two', 'three four', 'five six' })
      feed('dW')
      eq({ 'two', 'four', 'six' }, get_lines())
      n.exec_lua(
        [[vim.api.nvim_buf_clear_namespace(0, vim.api.nvim_create_namespace('nvim.multicursor'), 0, 1)]]
      )
      eq('five ', fn.getreg('"')) -- Primary's own delete, unjoined.
      clear_cursors()
      eq('three \nfive \n', fn.getreg('"')) -- All cursors cleared => yanks joined.
    end)

    it('visual p pastes each cursor register over the selection', function()
      cursors({ 'aaa X', 'bbb Y' }, 'Qj')
      feed('yiw')
      feed('q=')
      feed('w')
      feed('q=')
      feed('viwp')
      eq({ 'aaa aaa', 'bbb bbb' }, get_lines())
    end)
  end)

  describe('operator matrix', function()
    it('operators cascade at each cursor', function()
      assert_rows({
        -- x deletes a char at each cursor.
        { lines = { 'aaa', 'bbb', 'ccc' }, keys = 'QjQjx', expect = { 'aa', 'bb', 'cc' } },
        -- dw deletes a word at each cursor.
        {
          lines = { 'hello world', 'foo bar', 'one two' },
          keys = 'QjQjdw',
          expect = { 'world', 'bar', 'two' },
        },
        -- 2x deletes 2 chars at each cursor.
        { lines = { 'aaaa', 'bbbb', 'cccc' }, keys = 'QjQj2x', expect = { 'aa', 'bb', 'cc' } },
        -- dd deletes a line at each cursor.
        {
          lines = { 'a1', 'a2', 'b1', 'b2', 'c1', 'c2' },
          keys = 'Q2jQ2jdd',
          expect = { 'a2', 'b2', 'c2' },
        },
        -- D deletes to EOL, C changes to EOL.
        {
          lines = { 'one two', 'three four' },
          place = 'gg0ll',
          keys = 'QjD',
          expect = { 'on', 'th' },
        },
        {
          lines = { 'one two', 'three four' },
          place = 'gg0ll',
          keys = 'QjCX<Esc>',
          expect = { 'onX', 'thX' },
        },
        -- 2cl changes 2 chars.
        { lines = { 'abcd', 'efgh' }, keys = 'Qj2clXY<Esc>', expect = { 'XYcd', 'XYgh' } },
        -- ~ toggles case and advances.
        { lines = { 'abc', 'def' }, keys = 'Qj~~', expect = { 'ABc', 'DEf' } },
        -- cT{char} changes backwards.
        {
          lines = { 'x_abcY', 'w_defgZ' },
          place = 'gg$',
          keys = 'Qj$cT_M<Esc>',
          expect = { 'x_MY', 'w_MZ' },
        },
        -- d4h deletes backwards.
        { lines = { 'abcdef', 'ghijkl' }, place = 'gg$', keys = 'Qj$d4h', expect = { 'af', 'gl' } },
        -- c2aw changes counted text objects.
        {
          lines = { 'one two three', 'foo bar baz' },
          keys = 'Qjc2awX<Esc>',
          expect = { 'Xthree', 'Xbaz' },
        },
        -- ci( on empty parens inserts inside.
        {
          lines = { 'a()b', 'c()d' },
          place = 'gg0l',
          keys = 'Qjci(X<Esc>',
          expect = { 'a(X)b', 'c(X)d' },
        },
        -- ci" seeks forward to the quotes.
        {
          lines = { 'x "aa" y', 'z "bbb" w' },
          keys = 'Qjci"NEW<Esc>',
          expect = { 'x "NEW" y', 'z "NEW" w' },
        },
        -- df{char} cascades with its payload char.
        { lines = { 'ab,cd', 'wxy,z' }, keys = 'Qjdf,', expect = { 'cd', 'z' } },
        -- [count]r{char} replaces.
        { lines = { 'abc', 'def' }, keys = 'Qj2rZ', expect = { 'ZZc', 'ZZf' } },
        -- r<CR> and gr{char}: self-terminating replace sessions (no trailing <Esc>) cascade.
        {
          lines = { 'abcd', 'efgh' },
          place = 'gg0l',
          keys = 'Qjr<CR>',
          expect = { 'a', 'cd', 'e', 'gh' },
        },
        { lines = { 'abc', 'def' }, keys = 'QjgrZ', expect = { 'Zbc', 'Zef' } },
        -- x deletes one multibyte char at each cursor.
        { lines = { 'éàü', '日本語' }, keys = 'Qjx', expect = { 'àü', '本語' } },
        -- diw leaves the cursor at the deleted region (the "x" probes every cursor).
        {
          lines = { 'foo bar', 'baz qux', 'aaa bbb' },
          place = 'gg0l',
          keys = 'QjQjdiw',
          expect = { ' bar', ' qux', ' bbb' },
          after = 'x',
          after_expect = { 'bar', 'qux', 'bbb' },
        },
        -- guiW lowercases and leaves the cursor at the region start.
        {
          lines = { 'FOO BAR', 'BAZ QUX' },
          place = 'gg0l',
          keys = 'QjguiW',
          expect = { 'foo BAR', 'baz QUX' },
          after = 'x',
          after_expect = { 'oo BAR', 'az QUX' },
        },
        -- An operator with a search-motion payload cascades whole (the atom IS the redobuff);
        -- each cursor finds its own match.
        {
          lines = { 'aaa find end', 'bbb find end' },
          keys = 'Qjd/find<CR>',
          expect = { 'find end', 'find end' },
        },
        -- cc preserves per-line indent with 'autoindent'.
        {
          lines = { '  aaa', '      bbb' },
          pre = 'set autoindent',
          keys = 'QjccX<Esc>',
          expect = { '  X', '      X' },
        },
        -- >> indents the line at each cursor.
        {
          lines = { 'foo', 'bar' },
          pre = 'set shiftwidth=2',
          keys = 'Qj>>',
          expect = { '  foo', '  bar' },
        },
      })
    end)
  end)

  describe('g CTRL-A (counter)', function()
    it('inserts an ascending number at each cursor', function()
      cursors({ 'a', 'b', 'c' }, 'Qj0Qj0')
      feed('g<C-A>')
      eq({ '1a', '2b', '3c' }, get_lines())
      -- A count sets the starting number.
      clear_cursors()
      cursors({ 'a', 'b' }, 'Qj0')
      feed('5g<C-A>')
      eq({ '5a', '6b' }, get_lines())
      -- Number overlapping primary/multicursor positions once, without deleting the multicursor.
      clear_cursors()
      cursors({ 'x', 'y', 'z' }, 'QjQj')
      feed('gg0g<C-A>')
      eq({ '1x', '2y', 'z' }, get_lines())
      eq(2, ncursors())
    end)

    it('without cursors, g CTRL-A is not a command', function()
      fn.setline(1, { 'x 5' })
      feed('gg0g<C-A>')
      eq({ 'x 5' }, get_lines()) -- beeps, no counter and no increment
      feed('<C-A>') -- plain CTRL-A increments as usual
      eq({ 'x 6' }, get_lines())
    end)

    it('number() takes start/step/format', function()
      cursors({ 'x', 'x', 'x' }, 'Qj0Qj0')
      n.exec_lua([[require('vim._core.mcursor').number(10, 2, '%d) ')]])
      eq({ '10) x', '12) x', '14) x' }, get_lines())
    end)
  end)

  describe('extmarks', function()
    it('adding an extmark adds a cursor, which cascades', function()
      fn.setline(1, { 'aaa', 'bbb', 'ccc' })
      add_cursor(0, { 1, 0 })
      add_cursor(0, { 2, 0 })
      eq({ { 0, 0 }, { 1, 0 } }, anchors())
      feed('Gx')
      eq({ 'aa', 'bb', 'cc' }, get_lines())

      -- Also in a hidden buffer.
      command('set hidden')
      local other = api.nvim_create_buf(true, false)
      api.nvim_buf_set_lines(other, 0, -1, true, { 'xxx', 'yyy' })
      add_cursor(other, { 1, 0 })
      api.nvim_set_current_buf(other)
      feed('Gx')
      eq({ 'xx', 'yy' }, get_lines())

      -- Ignored if a cursor already exists (no double-apply), unlike "Q" which toggles.
      clear_cursors()
      fn.setline(1, { 'abcdef', 'ghijkl' })
      feed('gg0')
      add_cursor(0, { 1, 0 })
      add_cursor(0, { 1, 0 })
      eq({ { 0, 0 } }, anchors())
      feed('j0x')
      eq({ 'bcdef', 'hijkl' }, get_lines())
    end)

    it('deleting an extmark deletes its cursor', function()
      local screen = Screen.new(30, 5)
      command('set showcmd')
      cursors({ 'aaa', 'bbb', 'ccc' })
      local ns = api.nvim_create_namespace('nvim.multicursor')
      local marks = api.nvim_buf_get_extmarks(0, ns, 0, -1, {})
      eq(2, #marks)
      api.nvim_buf_del_extmark(0, ns, marks[1][1])
      feed('x') -- only the remaining cursor cascades
      eq({ 'aaa', 'bb', 'cc' }, get_lines())
      eq(1, ncursors())
      screen:expect({ any = '1×' })
      eq(true, api.nvim_buf_del_extmark(0, ns, marks[2][1]))
      feed('<Esc>') -- Refresh showcmd without triggering a cascade.
      screen:expect({ none = '×' })
      eq('c', fn.getreg('"')) -- Removing the last mark does not join the cursors' registers.
    end)

    it('updating a cursor extmark with a range preserves its register', function()
      cursors({ 'abc', 'def' }, 'Qj')
      feed('"ayl')
      local ns = api.nvim_create_namespace('nvim.multicursor')
      local id = api.nvim_buf_get_extmarks(0, ns, 0, -1, {})[1][1]
      api.nvim_buf_set_extmark(0, ns, 0, 0, { id = id, end_row = 1 })
      feed('"ap')
      eq({ 'aabc', 'ddef' }, get_lines())
    end)

    it('deleting the same ID in another buffer or namespace keeps the cursor #43518', function()
      cursors({ 'aa', 'bb', 'cc' })
      local ns = api.nvim_create_namespace('nvim.multicursor')
      local marks = api.nvim_buf_get_extmarks(0, ns, 0, -1, {})
      local other_buf = api.nvim_create_buf(true, false)
      local other_ns = api.nvim_create_namespace('')
      api.nvim_buf_set_extmark(other_buf, ns, 0, 0, { id = marks[1][1] })
      api.nvim_buf_set_extmark(0, other_ns, 1, 0, { id = marks[2][1] })
      feed('ix')
      eq(true, api.nvim_buf_del_extmark(other_buf, ns, marks[1][1]))
      eq(true, api.nvim_buf_del_extmark(0, other_ns, marks[2][1]))
      feed('y<Esc>')
      eq({ 'xyaa', 'xybb', 'xycc' }, get_lines())
    end)

    it('reusing a deleted extmark ID applies the edit only once #43518', function()
      cursors({ 'a', 'b', 'c' })
      local ns = api.nvim_create_namespace('nvim.multicursor')
      for _, mark in ipairs(api.nvim_buf_get_extmarks(0, ns, 0, -1, {})) do
        api.nvim_buf_del_extmark(0, ns, mark[1])
        api.nvim_buf_set_extmark(0, ns, mark[2], mark[3], { id = mark[1] })
      end
      feed('i?<Esc>')
      eq({ '?a', '?b', '?c' }, get_lines())
    end)

    local function delete_first_cursor_on_bytes(method)
      local ns = api.nvim_create_namespace('nvim.multicursor')
      local id = api.nvim_buf_get_extmarks(0, ns, 0, -1, {})[1][1]
      n.exec_lua(function(namespace, mark, clear_ns)
        vim.api.nvim_buf_attach(0, false, {
          on_bytes = function(_, buf, _, row)
            if vim.v.cascading and row == 0 then
              if clear_ns then
                vim.api.nvim_buf_clear_namespace(buf, namespace, 0, 1)
              else
                vim.api.nvim_buf_del_extmark(buf, namespace, mark)
              end
              return true
            end
          end,
        })
      end, ns, id, method == 'clear_namespace')
      return ns, id
    end

    it('deleting a cursor during replay does not skip the next cursor #43518', function()
      cursors({ 'abc', 'def', 'ghi' })
      delete_first_cursor_on_bytes('del_extmark')
      feed('x')
      eq({ 'bc', 'ef', 'hi' }, get_lines())
      eq({ { 1, 0 } }, anchors())
    end)

    it('reusing an extmark ID deleted by on_bytes leaves its preview behind #43518', function()
      for _, method in ipairs({ 'del_extmark', 'clear_namespace' }) do
        clear_cursors()
        cursors({ 'a', 'b', 'c' }, 'jQkQj')
        local ns, id = delete_first_cursor_on_bytes(method)
        feed('ix')
        eq(1, ncursors(), method)
        api.nvim_buf_set_extmark(0, ns, 2, 0, { id = id })
        feed('y<Esc>')
        eq({ 'xa', 'xyb', 'xyc' }, get_lines(), method)
      end
    end)

    it('reusing a deleted extmark ID forgets its overlap with the primary #43518', function()
      local ns = api.nvim_create_namespace('nvim.multicursor')
      for _, case in ipairs({
        { 'ix', { 'xya', 'xyb', 'xyc' } },
        { '2ix', { 'xyxya', 'xyxyb', 'xyxyc' } }, -- The count delays replay.
      }) do
        clear_cursors()
        cursors({ 'a', 'b', 'c' }, 'QjQk')
        feed(case[1])
        local id = api.nvim_buf_get_extmarks(0, ns, 0, -1, {})[1][1]
        api.nvim_buf_del_extmark(0, ns, id)
        api.nvim_buf_set_extmark(0, ns, 2, 0, { id = id })
        feed('y<Esc>')
        eq(case[2], get_lines(), case[1])
      end
    end)

    it('deleting the last cursor in a buffer discards pending edits #43518', function()
      cursors({ 'aaa', 'bbb', 'ccc', 'ddd' }, 'Qj')
      add_cursor(api.nvim_create_buf(true, false), { 1, 0 })
      local ns = api.nvim_create_namespace('nvim.multicursor')
      local id = api.nvim_buf_get_extmarks(0, ns, 0, -1, {})[1][1]
      command(('nnoremap <F2> x<Cmd>call nvim_buf_del_extmark(0, %d, %d)<CR>'):format(ns, id))
      feed('<F2>')
      eq(0, ncursors())
      feed('jQj') -- The new cursor must not replay the mapping's "x".
      eq({ 'aaa', 'bb', 'ccc', 'ddd' }, get_lines())
    end)

    it('a replacement cursor does not replay earlier edits in the same mapping #43518', function()
      local ns = api.nvim_create_namespace('nvim.multicursor')
      add_cursor(api.nvim_create_buf(true, false), { 1, 0 }) -- Keep the session alive.
      for _, remove in ipairs({ 'del_extmark', 'clear_namespace' }) do
        clear_cursors()
        cursors({ 'abc', 'def', 'ghi' }, 'Qj')
        local id = api.nvim_buf_get_extmarks(0, ns, 0, -1, {})[1][1]
        local del = remove == 'del_extmark' and ('nvim_buf_del_extmark(0, %d, %d)'):format(ns, id)
          or ('nvim_buf_clear_namespace(0, %d, 0, -1)'):format(ns)
        local add = ('nvim_buf_set_extmark(0, %d, 2, 0, {"id": %d})'):format(ns, id)
        command(('nnoremap <F2> x<Cmd>call %s <Bar> call %s<CR>'):format(del, add))
        feed('<F2>')
        eq({ 'abc', 'ef', 'ghi' }, get_lines(), remove)
        eq({ { 2, 0 } }, anchors())
      end
    end)

    it('removing a cursor keeps pending edits for the remaining cursors #43518', function()
      cursors({ 'abc', 'def', 'ghi' })
      local ns = api.nvim_create_namespace('nvim.multicursor')
      local id = api.nvim_buf_get_extmarks(0, ns, 0, -1, {})[1][1]
      command('vsplit | enew')
      local other = api.nvim_get_current_buf()
      fn.setline(1, { 'one', 'two' })
      api.nvim_buf_set_extmark(other, ns, 1, 0, { id = id })
      -- Drop the other buffer's "x", but keep "lx" for the surviving cursor here.
      local del = 'call nvim_buf_del_extmark(%d, %d, %d)'
      local mapping = 'nnoremap <F2> x<C-w>plx<Cmd>%s <Bar> %s<CR>'
      command(mapping:format(del:format(0, ns, id), del:format(other, ns, id)))
      feed('<F2>')
      eq({ 'abc', 'df', 'gi' }, get_lines())
      eq({ 'ne', 'two' }, api.nvim_buf_get_lines(other, 0, -1, true))
      eq({}, api.nvim_buf_get_extmarks(other, ns, 0, -1, {}))
    end)

    it('exit with cursors active in multiple buffers', function()
      cursors({ 'aaa', 'bbb' }, 'Qj')
      feed('yy') -- Session-written register, exit path reaches mc_reg_gather.
      command('new')
      fn.setline(1, { 'ccc' })
      add_cursor(0, { 1, 0 })
      n.expect_exit(command, 'qall!')
    end)

    it('cursors are disposed with their buffer', function()
      local screen = Screen.new(30, 5)
      command('set showcmd')
      fn.setline(1, { 'aaa', 'bbb' })
      local buf = api.nvim_get_current_buf()
      add_cursor(0, { 1, 0 })
      add_cursor(0, { 2, 0 })

      -- Deleting an unrelated buffer does not dedupe the cursor under the primary. #41651
      for _, has_cursor in ipairs({ false, true }) do
        local scratch = api.nvim_create_buf(false, true)
        if has_cursor then
          add_cursor(scratch, { 1, 0 })
        end
        api.nvim_buf_delete(scratch, { force = true })
        eq({ { 0, 0 }, { 1, 0 } }, anchors())
      end

      command('new')
      fn.setreg('"', 'KEEP')
      command('bwipeout! ' .. buf)
      -- Registers NOT gathered/joined, the cleared cursors are not in curbuf.
      eq('KEEP', fn.getreg('"'))
      eq('v', fn.getregtype('"'))
      fn.setline(1, { 'xxx', 'yyy' })
      add_cursor(0, { 1, 0 })
      feed('Gx')
      eq({ 'xx', 'yy' }, get_lines())
      -- The wiped buffer's cursors are gone: only the new one counts.
      screen:expect({ any = ' 1×' })
    end)
  end)

  describe('buffers and windows', function()
    it('cursors/cascade are per-buffer', function()
      -- Cursors cascade only if their buffer is the current buffer.
      command('set hidden')
      cursors({ 'aaa', 'bbb' }, 'Qj')
      local buf_a = api.nvim_get_current_buf()
      feed(':enew<CR>') -- Typed, so the buffer switch goes through atom capture.
      eq(0, ncursors())
      cursors({ 'xxx', 'yyy' }, 'Qj')
      local buf_b = api.nvim_get_current_buf()
      eq(1, ncursors())
      feed('x') -- Cascades only in the current buffer.
      eq({ 'xx', 'yy' }, get_lines())
      eq({ 'aaa', 'bbb' }, api.nvim_buf_get_lines(buf_a, 0, -1, true))
      command('buffer #')
      eq(1, ncursors()) -- The extmark-tracked cursor survived the round-trip.
      feed('2G0x') -- The cascade resumes.
      eq({ 'aa', 'bb' }, get_lines())
      eq({ 'xx', 'yy' }, api.nvim_buf_get_lines(buf_b, 0, -1, true))
      -- Likewise from another window.
      command('split | buffer ' .. buf_b)
      feed('2G0x')
      eq({ 'x', 'y' }, get_lines())
      command('wincmd p')
      feed('2G0x')
      eq({ 'a', 'b' }, get_lines())
    end)

    it('atom queued in one buffer does not cascade in another buffer', function()
      command('set hidden')
      cursors({ 'aaa', 'bbb' }, 'Qj')
      local buf_a = api.nvim_get_current_buf()
      command('enew')
      fn.setline(1, { 'ccc', 'ddd' })
      feed('gg0Qj')
      local buf_b = api.nvim_get_current_buf()
      command('buffer #')
      command('nnoremap X x:bnext<CR>')
      feed('2G0X')
      -- The "x" atom was captured in A but resolves in B. It should not cascade to B's cursors.
      -- A's cursors are skipped, except the edit done by the primary cursor.
      eq({ a = { 'aaa', 'bb' }, b = { 'ccc', 'ddd' } }, {
        a = api.nvim_buf_get_lines(buf_a, 0, -1, true),
        b = api.nvim_buf_get_lines(buf_b, 0, -1, true),
      })
      -- Same-buffer edit still cascades.
      feed('2G0x')
      eq({ 'cc', 'dd' }, api.nvim_buf_get_lines(buf_b, 0, -1, true))

      -- TEMPORARY buffer-switch is allowed. A mapping may do work in a throwaway buffer, then apply
      -- edits to curbuf.
      command('nnoremap Y :new<CR>ihello<Esc>:bwipe!<CR>x')
      feed('2G0Y')
      eq({ 'c', 'd' }, api.nvim_buf_get_lines(buf_b, 0, -1, true))
    end)

    it('switching buffers during replay keeps cursors with the same ID separate #43518', function()
      command('set hidden')
      cursors({ 'abc', 'def', 'ghi' }, 'Qj')
      local original = api.nvim_get_current_buf()
      local ns = api.nvim_create_namespace('nvim.multicursor')
      local id = api.nvim_buf_get_extmarks(0, ns, 0, -1, {})[1][1]
      local other = api.nvim_create_buf(true, false)
      api.nvim_buf_set_lines(other, 0, -1, true, { 'xyz', 'klm', 'nop' })
      api.nvim_buf_set_extmark(other, ns, 0, 0, { id = id })
      n.exec_lua(function(buf)
        vim.keymap.set('n', '<F2>', function()
          if vim.v.cascading then
            vim.api.nvim_set_current_buf(buf)
          else
            vim.cmd('normal! x')
          end
        end)
      end, other)
      feed('<F2>')
      eq(other, api.nvim_get_current_buf())
      api.nvim_set_current_buf(original)
      feed('2G0x')
      eq({ 'bc', 'f', 'ghi' }, get_lines())
      eq({ 'xyz', 'klm', 'nop' }, api.nvim_buf_get_lines(other, 0, -1, true))
      eq({ { id, 0, 0 } }, api.nvim_buf_get_extmarks(other, ns, 0, -1, {}))
    end)

    it('edits cascade from any window showing the buffer (:split)', function()
      -- Cascade is conditional on the buffer, not the window.
      cursors({ 'aaa', 'bbb' }, 'Q')
      command('split')
      feed('jx') -- edit from the new window
      eq({ 'aa', 'bb' }, get_lines())
    end)

    it('clearing is per-buffer', function()
      command('set hidden')
      cursors({ 'aaa', 'bbb' }, 'Qj')
      command('enew')
      clear_cursors()
      command('buffer #')
      eq(1, ncursors())
      clear_cursors()
      eq(0, ncursors())
      feed('gg0x') -- only the primary edits
      eq({ 'aa', 'bbb' }, get_lines())
    end)

    it('nvim_buf_clear_namespace("nvim.multicursor") deletes the cursors', function()
      cursors({ 'aaa', 'bbb' }, 'Qj')
      eq(1, ncursors())
      n.exec_lua([[
        vim.api.nvim_buf_clear_namespace(0, vim.api.nvim_create_namespace('nvim.multicursor'), 0, -1)
      ]])
      eq(0, ncursors())
      feed('gQ') -- the deletion snapshotted the cursors: restorable
      eq(1, ncursors())
      feed('x') -- both cursors edit again (primary still on line 2)
      eq({ 'aa', 'bb' }, get_lines())

      -- Partially clearing the namespace does not "dedupe" the cursor under the primary.
      feed('Q')
      api.nvim_buf_clear_namespace(0, api.nvim_create_namespace('nvim.multicursor'), 0, 1)
      eq({ { 1, 0 } }, anchors())

      -- Insert-mode: the preview text of a deleted cursor persists. #42502
      local ns = api.nvim_create_namespace('nvim.multicursor')
      for _, case in ipairs({
        { -1, { 'xa', 'xb', 'xywc' } },
        { 1, { 'xa', 'xywb', 'xywc' } }, -- Only the first.
      }) do
        command(
          ('inoremap <F2> <Cmd>call nvim_buf_clear_namespace(0, %d, 0, %d)<CR>'):format(ns, case[1])
        )
        clear_cursors()
        cursors({ 'a', 'b', 'c' })
        feed('ix<F2>yz<BS>w<Esc>')
        eq(case[2], get_lines(), case[1])
      end
    end)

    it(':edit! (reload) clears the cursors and the gQ snapshot', function()
      local fname = t.tmpname()
      fn.writefile({ 'aaa', 'bbb' }, fname)
      command('edit ' .. fname)
      feed('gg0QjQ')
      clear_cursors() -- Snapshots the cursors (gQ).
      feed('Q')
      eq(1, ncursors())
      command('edit!')
      eq(0, ncursors())
      feed('gQ')
      eq(0, ncursors()) -- Nothing to restore: the snapshot died with the text.
      feed('Q') -- A new session starts cleanly.
      eq(1, ncursors())
    end)
  end)

  describe('insert-mode', function()
    it('"cgn" cascades live; failed cursor is removed #41960', function()
      -- "gn" searches per-cursor. Insert-entry cascades, and typed text previews live, before ESC.
      cursors({ 'a x foo', 'b foo', 'c y z foo' }, 'QjQj0')
      feed('/foo<CR>')
      feed('cgn')
      eq({ 'a x ', 'b ', 'c y z ' }, get_lines())
      eq({ { 0, 4 }, { 1, 2 } }, anchors()) -- Each cursor moved to its match.
      feed('X')
      eq({ 'a x X', 'b X', 'c y z X' }, get_lines())
      feed('<Esc>')
      eq({ 'a x X', 'b X', 'c y z X' }, get_lines())
      feed('u') -- One undo step.
      eq({ 'a x foo', 'b foo', 'c y z foo' }, get_lines())

      -- Cursor is removed when insert-entry fails at a cursor ("ct;" where there is no ";").
      clear_cursors()
      cursors({ 'a;b', 'cd', 'e;f' }, 'QjQj0')
      eq(2, ncursors())
      feed('ct;X<Esc>')
      eq({ 'X;b', 'cd', 'X;f' }, get_lines())
      eq(1, ncursors())
      -- Same for "cgn" at a cursor with no match left (the primary's replay consumed it).
      clear_cursors()
      cursors({ 'a foo', 'b', 'c' }, 'jQjQgg0')
      feed('/foo<CR>')
      feed('cgnX<Esc>')
      eq({ 'a X', 'b', 'c' }, get_lines())
      eq(0, ncursors())
    end)

    it('CTRL-U cascades before <Esc> (deletion crossing the session anchor)', function()
      -- Deleting typed text cascades live (the region shrinks). But CTRL-U here eats the "o"
      -- autoindent, which precedes the tracked region, invisible to the preview diff.
      -- Non-literal keys flush instead: the pending keys replay as a span immediately.
      command('set autoindent')
      cursors({ '    indented aa', '    indented cc' }, 'Q')
      feed('2gg0')
      feed('o')
      feed('<C-u>')
      -- Mid-session (no <Esc> yet): the cursor's line must match the
      -- primary's (indent eaten at both).
      eq({ '    indented aa', '', '    indented cc', '' }, get_lines())
    end)

    it('o + CTRL-U does not join lines at less-indented cursors; ESC or CTRL-C ends', function()
      -- 'autoindent': "o" opens an indented line at the indented cursors, an empty line at the flat
      -- cursor. The replayed CTRL-U there has nothing to delete; it must not backspace through the
      -- line boundary ('backspace' includes "eol") and join lines.
      command('set autoindent')

      for _, esc in ipairs({ '<Esc>', '<C-c>' }) do
        clear_cursors()
        cursors({ '    indented aa', 'flat bb', '    indented cc' })
        feed('o<C-u><Tab>yay')
        -- Drain first: a CTRL-C pending in typeahead cancels the queued keys before they execute
        -- (unrelated to multicursor).
        n.poke_eventloop()
        feed(esc)
        -- CTRL-C ends the insert session like <Esc>; it must not also abort the commit replay (the
        -- primary keeps its text on CTRL-C, so the cursors do too).
        eq({
          '    indented aa',
          '\tyay',
          'flat bb',
          '\tyay',
          '    indented cc',
          '\tyay',
        }, get_lines(), esc)
        -- The cursors survive: a subsequent edit still cascades to all three.
        feed('x')
        eq({
          '    indented aa',
          '\tya',
          'flat bb',
          '\tya',
          '    indented cc',
          '\tya',
        }, get_lines(), esc)
      end
    end)

    it('cursor-moves cascade live at each cursor', function()
      cursors({ 'alpha one', 'beta two', 'gamma three' })
      -- A cursor-move key is a cmd, not text: it flushes pending keys as a span (like CTRL-U).
      feed('Aab<Left><Left>X')
      -- Mid-session (no <Esc> yet): the cursor-move already applied everywhere.
      eq({ 'alpha oneXab', 'beta twoXab', 'gamma threeXab' }, get_lines())
      feed('<Esc>')
      feed('AZ<Home>Y<Esc>')
      eq({ 'Yalpha oneXabZ', 'Ybeta twoXabZ', 'Ygamma threeXabZ' }, get_lines())
      -- Word-wise cursor-move: per-cursor word boundaries, not a copied column offset.
      feed('A<S-Left>W<Esc>')
      eq({ 'Yalpha WoneXabZ', 'Ybeta WtwoXabZ', 'Ygamma WthreeXabZ' }, get_lines())
    end)

    it('CTRL-G U cursor-move cascades live; one undo block', function()
      cursors({ 'aa', 'bb' }, 'Qj')
      feed('i12<C-g>U<Left>3')
      -- Mid-session: the CTRL-G U move flushed and cascaded.
      eq({ '132aa', '132bb' }, get_lines())
      feed('<Esc>')
      -- CTRL-G U does not split undo (unlike plain <Left>).
      feed('u')
      eq({ 'aa', 'bb' }, get_lines())
    end)

    it('absolute jump (<C-Home>) splits: replays the text so far, then re-anchors', function()
      fn.setline(1, { 'alpha', 'beta', 'gamma' })
      feed('j0Q')
      feed('j0Q')
      feed('gg$')
      feed('ix<C-Home>y')
      -- Mid-session: "x" replays at the jump; "y" continues at the re-anchored positions.
      eq({ 'yalphxa', 'xybeta', 'xygamma' }, get_lines())
      feed('<Esc>')
      eq({ 'yalphxa', 'xybeta', 'xygamma' }, get_lines())
    end)

    it('EOL insertion points display as virtual cells', function()
      local screen = Screen.new(40, 5)
      command('hi MCursor guifg=NONE guibg=Red')
      cursors({ 'aa', 'bbbb', 'cc' })
      -- "A": each insertion point is past EOL (no char cell), a virtual cell overlays it. #41576
      feed('A')
      screen:add_extra_attr_ids({
        [100] = { background = Screen.colors.Red },
      })
      screen:expect([[
        aa{100: }                                     |
        bbbb{100: }                                   |
        cc^                                      |
        {1:~                                       }|
        {5:-- INSERT --}                            |
      ]])
      -- Ending the session moves cursors onto last char (real text); the virtual cell disappears.
      feed('!<Esc>')
      screen:expect([[
        aa{100:!}                                     |
        bbbb{100:!}                                   |
        cc^!                                     |
        {1:~                                       }|
                                                |
      ]])
    end)

    it('typed text live-mirrors at cursors', function()
      command('let v:oldfiles = ["/a", "/b"] | let @a = "reg"')
      local screen = Screen.new(30, 6)
      cursors({ 'aaa', 'bbb', 'ccc' })
      n.exec_lua(function()
        _G.edits = {}
        vim.api.nvim_buf_attach(0, false, {
          on_bytes = function(_, _, _, row)
            table.insert(_G.edits, { row, vim.v.cascading })
          end,
        })
      end)
      -- Still in insert mode (no <Esc> yet): the text already cascaded; each cursor displays
      -- at its insertion point, like the primary.
      feed('iXY')
      screen:expect([[
        XY{17:a}aa                         |
        XY{17:b}bb                         |
        XY^ccc                         |
        {1:~                             }|*2
        {5:-- INSERT --}                  |
      ]])
      -- The previews are cascade edits (v:cascading), the primary's are not.
      eq({ { 2, false }, { 0, true }, { 1, true } }, n.exec_lua('return _G.edits'))
      -- The cascades keep the primary's v:count (e.g. for an Insert-mode <expr> mapping). #42493
      eq({ 0, 1 }, n.exec_lua('return { vim.v.count, vim.v.count1 }'))
      feed('<Esc>')
      eq({ 'XYaaa', 'XYbbb', 'XYccc' }, get_lines())
      -- The session end shifts every cursor onto the last inserted char.
      screen:expect([[
        X{17:Y}aaa                         |
        X{17:Y}bbb                         |
        X^Yccc                         |
        {1:~                             }|*2
                                      |
      ]])
      -- Cascade context-management should not clobber v:oldfiles.
      eq({ '/a', '/b' }, api.nvim_get_vvar('oldfiles'))

      -- Entering insert mode ("a") displays each cursor at its insertion-point immediately.
      feed('a')
      screen:expect([[
        XY{17:a}aa                         |
        XY{17:b}bb                         |
        XY^ccc                         |
        {1:~                             }|*2
        {5:-- INSERT --}                  |
      ]])
      feed('<Esc>')
      -- Operator entry ("ciw") live-mirrors the per-cursor change, still in insert mode.
      feed('0ciwZ')
      screen:expect([[
        Z{17: }                            |
        Z{17: }                            |
        Z^                             |
        {1:~                             }|*2
        {5:-- INSERT --}                  |
      ]])
      feed('<Esc>')
      -- Visual-change entry ("viwc") live-mirrors the selection at each cursor.
      feed('viwcW')
      screen:expect([[
        W{17: }                            |
        W{17: }                            |
        W^                             |
        {1:~                             }|*2
        {5:-- INSERT --}                  |
      ]])
      feed('<Esc>')
      -- Programmatic Visual selection followed by a typed change. #41705
      command('normal! viw')
      feed('cV')
      screen:expect([[
        V{17: }                            |
        V{17: }                            |
        V^                             |
        {1:~                             }|*2
        {5:-- INSERT --}                  |
      ]])
      feed('<Esc>')
      -- Also when "c" is a Visual-mode operator mapping. #41605
      command('xnoremap c "_c')
      feed('viwcM')
      screen:expect([[
        M{17: }                            |
        M{17: }                            |
        M^                             |
        {1:~                             }|*2
        {5:-- INSERT --}                  |
      ]])
      feed('<Esc>')
      -- Also when another key maps to "c".
      command('xnoremap - c')
      feed('viw-N')
      screen:expect([[
        N{17: }                            |
        N{17: }                            |
        N^                             |
        {1:~                             }|*2
        {5:-- INSERT --}                  |
      ]])
      feed('<Esc>')

      -- Also when a Normal-mode mapping moves before entering Insert. #41605
      clear_cursors()
      cursors({ 'aaaa', 'bbbb', 'cccc' }, 'llQjQj')
      eq({ { 0, 2 }, { 1, 2 } }, anchors())
      eq({ 3, 2 }, api.nvim_win_get_cursor(0))
      command('nnoremap i ^i')
      atoms_start()
      feed('iX')
      screen:expect([[
        X{17:a}aaa                         |
        X{17:b}bbb                         |
        X^cccc                         |
        {1:~                             }|*2
        {5:-- INSERT --}                  |
      ]])
      feed('<Esc>')
      eq({ 'Xaaaa', 'Xbbbb', 'Xcccc' }, get_lines())
      local ev = atom_last()
      eq_partial({ type = 'mapping', lhs = k('iX<Esc>'), changed = true }, atom_last())
      eq_partial({
        { type = 'motion', keys = '^' },
        { type = 'insert', keys = k('1i<Esc>') },
        { type = 'insert', keys = k('iX<Esc>') },
      }, ev.atoms)
    end)

    it('session survives all cursors deduping away mid-session', function()
      -- "A" entry replay lands on the primary and dedupe removes it mid-session; the ESC commit
      -- must not cascade into the empty set.
      fn.setline(1, { 'x' })
      feed('Q')
      feed('Ahi<Esc>')
      n.assert_alive()
      eq({ 'xhi' }, get_lines())
    end)

    it('sessions cascade at each cursor', function()
      assert_rows({
        -- iZ: after <Esc> the cursors sit ON the last inserted char (like the primary cursor).
        {
          lines = { 'aaa', 'bbb', 'ccc' },
          keys = 'QjQjiZ<Esc>',
          expect = { 'Zaaa', 'Zbbb', 'Zccc' },
          after = 'x',
          after_expect = { 'aaa', 'bbb', 'ccc' },
        },
        -- A: distinct chars and line lengths, so an off-by-one anchor (e.g. a past-EOL anchor
        -- clamped by a replay in MODE_NORMAL) inserts before the last char, which identical
        -- chars ("!!") would mask.
        {
          lines = { 'a', 'bb bb', 'c cc' },
          keys = 'QjQjA!?<Esc>',
          expect = { 'a!?', 'bb bb!?', 'c cc!?' },
          after = 'x',
          after_expect = { 'a!', 'bb bb!', 'c cc!' },
        },
        -- cw changes a word at each cursor.
        {
          lines = { 'aaa one', 'bbb two', 'ccc three' },
          keys = 'QjQjcwFOO<Esc>',
          expect = { 'FOO one', 'FOO two', 'FOO three' },
        },
        -- <BS> cascades deletion.
        { lines = { 'aaa', 'bbb' }, keys = 'QjiXY<BS>Z<Esc>', expect = { 'XZaaa', 'XZbbb' } },
        -- <BS> deletes before the insert start.
        {
          lines = { 'abc', 'def' },
          place = 'gg0l',
          keys = 'Qji<BS>Z<Esc>',
          expect = { 'Zbc', 'Zef' },
        },
        -- <BS> at col 0 joins with the line above.
        {
          lines = { 'aa', 'bb', 'cc', 'dd' },
          place = 'ggj0',
          keys = 'Q2ji<BS><Esc>',
          expect = { 'aabb', 'ccdd' },
        },
        -- <CR> mid-insert splits the line.
        {
          lines = { 'aaXbb', 'ccXdd' },
          place = 'gg02l',
          keys = 'QjiAB<CR>CD<Esc>',
          expect = { 'aaAB', 'CDXbb', 'ccAB', 'CDXdd' },
        },
        -- O opens a line above.
        {
          lines = { 'aaa', 'bbb', 'ccc' },
          keys = 'Q2jOX<Esc>',
          expect = { 'X', 'aaa', 'bbb', 'X', 'ccc' },
        },
        -- a appends after the cursor char.
        { lines = { 'abc', 'def' }, keys = 'QjaZ<Esc>', expect = { 'aZbc', 'dZef' } },
        -- I inserts at the first non-blank.
        {
          lines = { '  aa', '    bb' },
          place = 'gg$',
          keys = 'Qj$IX<Esc>',
          expect = { '  Xaa', '    Xbb' },
        },
        -- i_CTRL-W deletes a word.
        {
          lines = { 'zz', 'yy' },
          keys = 'Qjifoo bar<C-w>X<Esc>',
          expect = { 'foo Xzz', 'foo Xyy' },
        },
        -- i_CTRL-V inserts a unicode char; after <Esc> the cursors sit ON it.
        {
          lines = { 'aaa', 'bbb' },
          keys = 'Qji<C-v>u00e9<Esc>',
          expect = { 'éaaa', 'ébbb' },
          after = 'x',
          after_expect = { 'aaa', 'bbb' },
        },
        -- i<Esc> at col 0 keeps the cursor at col 0.
        {
          lines = { 'abc', 'def' },
          keys = 'Qji<Esc>',
          expect = { 'abc', 'def' },
          after = 'x',
          after_expect = { 'bc', 'ef' },
        },
        -- 3iZ (counted insert) cascades the whole session.
        { lines = { 'aaa', 'bbb' }, keys = 'Qj3iZ<Esc>', expect = { 'ZZZaaa', 'ZZZbbb' } },
        -- R replaces; R + <BS> restores the replaced chars.
        { lines = { 'abcdef', 'ghijkl' }, keys = 'QjRXY<Esc>', expect = { 'XYcdef', 'XYijkl' } },
        {
          lines = { 'abcdef', 'ghijkl' },
          keys = 'QjRXY<BS><BS><Esc>',
          expect = { 'abcdef', 'ghijkl' },
        },
        -- Abbreviations expand identically at each cursor.
        {
          lines = { 'aaa', 'bbb' },
          pre = 'iabbrev teh the',
          keys = 'Qjiteh <Esc>',
          expect = { 'the aaa', 'the bbb' },
        },
        -- 'autoindent' applies per cursor with o.
        {
          lines = { '  aa', '      bb' },
          pre = 'set autoindent',
          keys = 'QjoX<Esc>',
          expect = { '  aa', '  X', '      bb', '      X' },
        },
      })
    end)

    it('ea (with q=)', function()
      cursors({ 'one two', 'three four' }, 'Qj')
      feed('q=')
      feed('ea!<Esc>')
      feed('q=')
      eq({ 'one! two', 'three! four' }, get_lines())
    end)

    it('completion: i_CTRL-N completes existing text at each cursor', function()
      command('set completeopt=menuone')
      cursors({ 'wombat', 'wo', 'wo' }, 'jQj')
      feed('A<C-n><Esc>')
      eq({ 'wombat', 'wombat', 'wombat' }, get_lines())
    end)

    it('completion: live-mirrors cursors on separate lines', function()
      command('set completeopt=menuone')
      cursors({ 'wombat', '', '' }, 'jQj')
      feed('iwo<C-n>')
      eq(1, fn.pumvisible())
      eq({ 'wombat', 'wombat', 'wombat' }, get_lines())
      feed('<Esc>')
      eq({ 'wombat', 'wombat', 'wombat' }, get_lines())
    end)

    it('completion: ESC commits with stale previews #41719', function()
      command('set completeopt=menuone,noselect')
      cursors({ 'aa', 'bb cc dd', 'ee' }, 'GQkQww')
      feed('ciwa<C-n>a')
      eq(1, fn.pumvisible())
      eq({ 'aa', 'a cc aa', 'a' }, get_lines())
      feed('<Esc>')
      eq({ 'aa', 'aa cc aa', 'aa' }, get_lines())
    end)

    it('completion: live-mirrors same-line cursor AFTER the primary', function()
      command('set completeopt=menuone,noselect')
      cursors({ 'aa', 'bb cc dd' }, 'jwwQ0')
      feed('ciw<C-n>a')
      eq(1, fn.pumvisible())
      eq({ 'aa', 'a cc a' }, get_lines())
      feed('<C-e>x<Esc>')
      eq({ 'aa', 'ax cc ax' }, get_lines())
    end)

    it('completion: defers preview of multiline edit BEFORE primary #41719', function()
      command('set completeopt=menuone')
      cursors({ '', '' }, 'Qj')
      feed('ia')
      fn.complete(1, { 'aa\nbb', 'ac' })
      eq(1, fn.pumvisible())
      eq({ 'a', 'aa', 'bb' }, get_lines())
      feed('<C-c>')
    end)

    it('completion: defers preview of same-line cursor BEFORE primary #41719', function()
      command('set completeopt=menu,noselect')
      -- Place cursor1 on its own line, to exercise whole-batch deferral.
      -- Place cursor2 on same line as the primary, to test same-line handling.
      for _, case in ipairs({
        { 'aa', 'aa', '' },
        { 'a<C-e>', 'a', 'a' },
        { 'a<C-n><C-y>', 'aa', 'aa' },
        { 'a<BS>a', 'a', 'a' },
      }) do
        local keys, text, preview = unpack(case)
        clear_cursors()
        cursors({ 'aa', 'bb cc dd', 'ee' }, 'GQkQww')
        eq({ { 1, 0 }, { 2, 0 } }, anchors())
        eq({ 2, 6 }, api.nvim_win_get_cursor(0))
        feed('ciw<C-n>')
        eq(1, fn.pumvisible())
        feed(keys)
        eq({ 'aa', ('%s cc %s'):format(preview, text), preview }, get_lines())
        feed('aa')
        eq(0, fn.pumvisible())
        feed(' ')
        eq({ 'aa', ('%saa  cc %saa '):format(text, text), ('%saa '):format(text) }, get_lines())
        feed('x<Esc>')
        eq({ 'aa', ('%saa x cc %saa x'):format(text, text), ('%saa x'):format(text) }, get_lines())
      end
    end)

    it('edits not captured by redo (Lua/RPC) stay as previewed #42205', function()
      n.exec_lua(function()
        vim.keymap.set('i', '<C-j>', function()
          vim.api.nvim_put({ 'X' }, 'c', false, true)
        end)
      end)
      cursors({ 'foo', 'bar' }, 'QjQ')
      feed('A<C-j>')
      eq({ 'fooX', 'barX' }, get_lines())
      feed('<Esc>')
      eq({ 'fooX', 'barX' }, get_lines())
      -- Cursors land on the last-inserted char, like the primary.
      eq({ { 0, 3 }, { 1, 3 } }, anchors())
      eq({ 2, 3 }, api.nvim_win_get_cursor(0))
      -- Typed text around the edits; RPC edit (K_EVENT).
      feed('a1<C-j>2')
      api.nvim_put({ 'Y' }, 'c', false, true)
      feed('3<Esc>')
      eq({ 'fooX1X2Y3', 'barX1X2Y3' }, get_lines())
      feed('u')
      eq({ 'fooX', 'barX' }, get_lines())

      -- Typed text after the edit still replays ('textwidth' wraps per cursor), non-literal keys
      -- after it flush, and a session ended by the mapping (:stopinsert) or CTRL-C keeps it.
      command('set textwidth=12 ignorecase')
      command('imap <C-k> <C-j><Cmd>stopinsert<CR>')
      n.exec_lua(function()
        vim.keymap.set('i', '<C-l>', function()
          vim.api.nvim_put({ 'X' }, 'c', false, true)
          vim.cmd('silent noautocmd call complete(col("."), [])')
        end)
        vim.keymap.set('i', '<F2>', function()
          vim.cmd('silent noautocmd call complete(col("."), [])')
          vim.api.nvim_put({ 'X' }, 'c', false, true)
        end)
        vim.keymap.set('i', '<F3>', function()
          vim.api.nvim_put({ 'X' }, 'c', false, true)
          vim.cmd('silent noautocmd call complete(col("."), ["Y"])')
        end)
        vim.keymap.set('i', '<C-b>', function() -- Snippet: cursor at its placeholder.
          vim.api.nvim_put({ 'f()' }, 'c', false, true)
          local row, col = unpack(vim.api.nvim_win_get_cursor(0))
          vim.api.nvim_win_set_cursor(0, { row, col - 1 })
        end)
        vim.keymap.set('i', '<F7>', function() -- Cursor-only move into the inserted text.
          local row, col = unpack(vim.api.nvim_win_get_cursor(0))
          vim.api.nvim_win_set_cursor(0, { row, col - 1 })
        end)
        vim.api.nvim_create_autocmd('TextChangedI', { -- Autopair.
          callback = function()
            local row, col = unpack(vim.api.nvim_win_get_cursor(0))
            if vim.api.nvim_get_current_line():sub(col, col + 1) == '(' then
              vim.api.nvim_buf_set_text(0, row - 1, col, row - 1, col, { ')' })
            end
          end,
        })
        vim.bo.completefunc = 'v:lua.Compl'
        _G.Compl = function(findstart)
          return findstart == 1 and vim.fn.col('.') - 1 or { 'xx' }
        end
        vim.api.nvim_create_autocmd('CompleteDone', {
          callback = function()
            if vim.v.completed_item.word == 'xx' then
              vim.api.nvim_put({ '()' }, 'c', false, true)
            end
          end,
        })
      end)

      -- { keys, expected, keys2 }: `keys2` is fed after the mapping/autocommand ran.
      for _, case in ipairs({
        { 'Aab<C-j>cd ee ff<Esc>', { 'fooabXcd ee', 'ff', 'barabXcd ee', 'ff' } },
        { 'A<C-j><Left>Y<BS><Esc>', { 'fooX', 'barX' } },
        { 'A<C-k>', { 'fooX', 'barX' } },
        { 'A<C-j>', { 'fooX', 'barX' }, '<C-c>' },
        -- Edit during completion (mini.snippets hides its popup with an empty one), either order,
        -- also with a candidate. #42548
        { 'A<C-l><Esc>', { 'fooX', 'barX' } },
        { 'A<C-l>Y<Esc>', { 'fooXY', 'barXY' } },
        { 'A<F2><Esc>', { 'fooX', 'barX' } },
        { 'A<F3><C-y><Esc>', { 'fooXY', 'barXY' } },
        -- Edit after completion ended with non-literal keys ('ignorecase' replaced the typed "F").
        { 'A F<C-n><C-j><C-y><Esc>', { 'foo fooX', 'bar fooX' } },
        -- Edit leaving the cursor inside its text; edits by autocommands.
        { 'A<C-b>x<Esc>', { 'foof(x)', 'barf(x)' } },
        { 'Aab<F7>X<Esc>', { 'fooaXb', 'baraXb' } },
        { 'A(', { 'foo(x)', 'bar(x)' }, 'x<Esc>' },
        { 'A<C-x><C-u><C-y><Esc>', { 'fooxx()', 'barxx()' } },
      }) do
        clear_cursors()
        cursors({ 'foo', 'bar' }, 'QjQ')
        feed(case[1])
        if case[3] then
          n.poke_eventloop() -- Mapping/TextChangedI runs before more input (CTRL-C interrupts).
          feed(case[3])
        end
        eq(case[2], get_lines(), case[1])
      end
    end)

    it('mapping ending in a Normal-mode "tail", cascades #41864', function()
      command('inoremap <Esc> <Esc>l') -- the "<Esc>" leaves a Normal-mode tail ("l")
      api.nvim_buf_set_lines(0, 0, -1, true, { 'echo hi', 'echo bye' })
      feed('WQjq=') -- cursor (1,5), primary (2,5); follow-mode ON
      feed('i<Esc>')
      -- The empty insert and its "l" tail cascade: both cursors end on column 5, not 4.
      eq({ { 0, 5 } }, anchors())
      eq({ 2, 5 }, api.nvim_win_get_cursor(0))
      feed('x')
      eq({ 'echo i', 'echo ye' }, get_lines())

      -- Without follow-mode, the tail "l" is a motion, so primary-only.
      api.nvim_buf_set_lines(0, 0, -1, true, { 'echo hi', 'echo bye' })
      clear_cursors()
      feed('gg0WQj') -- follow-mode OFF
      feed('i<Esc>')
      eq({ { 0, 4 } }, anchors())
      eq({ 2, 5 }, api.nvim_win_get_cursor(0))

      -- A mapping that explicitly invokes ("1q=…2q=") can force the tail "l" to cascade.
      command('iunmap <Esc>')
      command('inoremap <Esc> <Esc>1q=l2q=')
      api.nvim_buf_set_lines(0, 0, -1, true, { 'echo hi', 'echo bye' })
      clear_cursors()
      feed('gg0WQj') -- follow-mode OFF
      feed('i<Esc>')
      eq({ { 0, 5 } }, anchors())
      eq({ 2, 5 }, api.nvim_win_get_cursor(0))
      -- Follow-mode is off again: a typed motion stays primary-only.
      feed('l')
      eq({ { 0, 5 } }, anchors())
      eq({ 2, 6 }, api.nvim_win_get_cursor(0))
    end)
  end)

  describe('navigation state (primary-only)', function()
    it('jumplist, changelist and marks follow only the primary', function()
      local l = {}
      for i = 1, 30 do
        l[#l + 1] = ('word%d line'):format(i)
      end
      cursors(l)
      -- Change marks and changelist: one edit at 3 cursors records the primary's position only.
      local nchanges = #fn.getchangelist()[1]
      feed('x')
      eq({ 3, 0 }, api.nvim_buf_get_mark(0, '['))
      eq({ 3, 0 }, api.nvim_buf_get_mark(0, ']'))
      eq({ 3, 0 }, api.nvim_buf_get_mark(0, '.'))
      eq(nchanges + 1, #fn.getchangelist()[1])
      -- Likewise an Insert-mode edit (previewed, then replayed at the cursors).
      feed('iab<Esc>')
      eq({ 3, 0 }, api.nvim_buf_get_mark(0, '.'))
      eq(nchanges + 1, #fn.getchangelist()[1])
      eq(3, fn.getchangelist()[1][nchanges + 1].lnum)

      -- Visual marks: the primary's selection.
      feed('viwy')
      eq({ 3, 0 }, api.nvim_buf_get_mark(0, '<'))
      eq({ 3, 5 }, api.nvim_buf_get_mark(0, '>'))

      -- Jumplist: a followed jump records one entry (the primary's).
      -- (Last: all cursors land on line 30 and merge.)
      command('clearjumps')
      feed('q=')
      feed('G')
      feed('q=')
      eq(1, #fn.getjumplist()[1])
    end)
  end)

  describe('completion', function()
    -- While a completion is active, the cascade pauses: redobuff is frozen, and spans cannot replay
    -- into a busy completion (edit() refuses nesting). The cursors catch up when completion ends.

    --- Three empty lines under "foo*" completion candidates; cursors on lines 4-5, primary on 6.
    local function ac_setup()
      command('setlocal autocomplete')
      cursors({ 'foo', 'foobar', 'foobarbaz', '', '', '' }, '3jQjQj')
    end

    it("'autocomplete' popup: cursors catch up when the completion ends", function()
      local screen = Screen.new(40, 12)
      ac_setup()
      feed('if')
      feed('o')
      screen:expect({ any = 'INSERT' })
      -- The preview updates live (even during completion); cursors intact.
      eq(2, ncursors())
      feed('<Esc>')
      eq({ 'foo', 'foobar', 'foobarbaz', 'fo', 'fo', 'fo' }, get_lines())
      eq(2, ncursors())
    end)

    it("'autocomplete': accepting a completion applies at all cursors", function()
      ac_setup()
      feed('if')
      feed('<C-n>') -- select the first popup entry
      feed('<C-y>') -- accept
      feed(' tail<Esc>') -- and keep typing
      local l = get_lines()
      eq({ l[4], l[4] }, { l[5], l[6] })
    end)

    it("'autocomplete': <BS>, <C-e>", function()
      -- BS/C-e cancel propagation.
      ac_setup()
      feed('ifoo<BS>x<Esc>')
      eq({ 'fox', 'fox', 'fox' }, { get_lines()[4], get_lines()[5], get_lines()[6] })
      feed('cc')
      feed('f<C-n><C-n><C-e><Esc>') -- cycle, then cancel back to the leader
      eq({ 'f', 'f', 'f' }, { get_lines()[4], get_lines()[5], get_lines()[6] })

      -- No candidates, {Visual}Q cursors: <BS> mid-completion. #41602
      clear_cursors()
      api.nvim_buf_set_lines(0, 0, -1, true, { '', '', '' })
      command('let v:errmsg = ""')
      feed('VggQ')
      feed('i a<BS>')
      eq('', api.nvim_get_vvar('errmsg'))
      feed('<Esc>')
      eq('', api.nvim_get_vvar('errmsg'))
      eq({ ' ', ' ', ' ' }, get_lines())

      -- Live-mirrors after <BS> ends autocompletion; popup shows on new input.
      clear_cursors()
      ac_setup()
      feed('ifo')
      eq(1, fn.pumvisible())
      feed('<BS>')
      eq(1, fn.pumvisible())
      feed('<BS>')
      eq(0, fn.pumvisible())
      feed('fo')
      eq(1, fn.pumvisible())
      eq({ 'fo', 'fo', 'fo' }, { get_lines()[4], get_lines()[5], get_lines()[6] })
      feed('<Esc>')
      eq({ 'fo', 'fo', 'fo' }, { get_lines()[4], get_lines()[5], get_lines()[6] })

      -- Live-mirrors if <BS> ends autocompletion then restarts it immediately ('autocomplete' with
      -- printable char before the cursor). #41605
      clear_cursors()
      cursors({ 'foo', 'foobar', 'foobarbaz' })
      feed('A f')
      eq(1, fn.pumvisible())
      feed('<BS>')
      eq({ 'foo ', 'foobar ', 'foobarbaz ' }, get_lines())
      feed(' fo')
      eq(1, fn.pumvisible())
      eq({ 'foo  fo', 'foobar  fo', 'foobarbaz  fo' }, get_lines())
      feed('<Esc>')
      eq({ 'foo  fo', 'foobar  fo', 'foobarbaz  fo' }, get_lines())
    end)

    it('InsertCharPre-driven complete() plugin (cmp-style)', function()
      local screen = Screen.new(40, 12)
      -- Typical third-party completion plugin: an InsertCharPre handler
      -- that schedules complete() (textlock forbids calling it directly).
      n.exec_lua([[
        vim.api.nvim_create_autocmd('InsertCharPre', {
          callback = function()
            vim.schedule(function()
              if vim.fn.mode():find('i') and vim.fn.pumvisible() == 0 then
                vim.fn.complete(1, { 'foobar', 'foolish' })
              end
            end)
          end,
        })
      ]])
      cursors({ '', '', '' })
      feed('if')
      screen:expect({ any = 'foolish' }) -- wait for the popup
      feed('<C-y>') -- accept the (pre-inserted) first candidate
      feed('<Esc>')
      eq({ 'foobar', 'foobar', 'foobar' }, get_lines())
      screen:expect({ none = 'foolish' }) -- popup closed
      -- <Esc> with the popup still visible keeps all cursors equal too.
      feed('cc')
      feed('x')
      screen:expect({ any = 'foolish' }) -- wait for the new popup
      feed('<Esc>')
      local l = get_lines()
      eq({ l[3], l[3] }, { l[1], l[2] })
    end)
  end)

  describe('visual-mode cascade', function()
    it('failed motion mid-replay does not eat the keys after it', function()
      fn.setline(1, { 'alpha bravo', 'golf hotel', 'mike november' })
      feed('ggVjjQ') -- cursor on each line; enables "q=" follow-mode
      feed('gg0')
      -- The abandoned selection replays "vloh<Esc>" at each cursor ("q=" follow). The "h" fails
      -- (col 0 after "o" swap); Visual mode must not leak into next cursor replay.
      feed('vloh<Esc>')
      eq({ 'alpha bravo', 'golf hotel', 'mike november' }, get_lines())
      eq('n', api.nvim_get_mode().mode)

      -- Per-cursor behavior: "t;" fails if cursor-line has no ";". The op still applies to the
      -- existing Visual selection.
      clear_cursors()
      cursors({ 'a;b', 'cd', 'e;f' }, 'jQjQgg0')
      feed('vt;d')
      eq({ ';b', 'd', ';f' }, get_lines())
      eq(2, ncursors()) -- The cursor where "t;" failed is kept.
      clear_cursors()
      cursors({ 'a;b', 'cd', 'e;f' }, 'jQjQgg0')
      feed('vt;cX<Esc>')
      eq({ 'X;b', 'Xd', 'X;f' }, get_lines())
    end)

    it('per-cursor selection', function()
      local screen = Screen.new(30, 6)
      cursors({ 'longword x', 'ab y', 'medium z' })
      -- Each cursor shows its own selection ("iw" = that cursor's word), previewed live.
      feed('viw')
      screen:expect([[
        {17:longword} x                    |
        {17:ab} y                          |
        {17:mediu^m} z                      |
        {1:~                             }|*2
        {5:-- VISUAL --}                  |
      ]])
      eq('visual', screen.mode) -- The UI mode ('guicursor'). #41631
      feed('e')
      screen:expect([[
        {17:longword x}                    |
        {17:ab y}                          |
        {17:medium ^z}                      |
        {1:~                             }|*2
        {5:-- VISUAL --}                  |
      ]])
      -- <Esc>: cursors move to the selection-end, like the primary.
      feed('<Esc>')
      screen:expect([[
        longword {17:x}                    |
        ab {17:y}                          |
        medium ^z                      |
        {1:~                             }|*2
                                      |
      ]])
      eq('normal', screen.mode)
    end)

    it('linewise/blockwise selections', function()
      local screen = Screen.new(30, 6)
      cursors({ 'aaaa', 'bbbb', 'cccc', 'dddd' }, 'Q2j')
      feed('Vj') -- linewise: primary lines 3-4, fake lines 1-2
      screen:expect([[
        {17:aaaa}                          |
        {17:bbbb}                          |
        {17:cccc}                          |
        {17:^dddd}                          |
        {1:~                             }|
        {5:-- VISUAL LINE --}             |
      ]])
      feed('<Esc>')
      clear_cursors()
      cursors({ 'aaaa', 'bbbb', 'cccc', 'dddd' }, 'Q2jl')
      feed('<C-v>jl') -- blockwise: primary (3,1)-(4,2), fake (1,0)-(2,1)
      screen:expect([[
        {17:aa}aa                          |
        {17:bb}bb                          |
        c{17:cc}c                          |
        d{17:d^d}d                          |
        {1:~                             }|
        {5:-- VISUAL BLOCK --}            |
      ]])
    end)

    it('gv reselects per-cursor #41606', function()
      local screen = Screen.new(30, 6)
      cursors({ 'aa bb cc dd', 'ee ff gg hh', 'ii jj kk ll' })
      feed('v3l<Esc>')
      -- Per-cursor '< '> marks: "gv" reselects that (absolute) area.
      feed('gv')
      screen:expect([[
        {17:aa b}b cc dd                   |
        {17:ee f}f gg hh                   |
        {17:ii ^j}j kk ll                   |
        {1:~                             }|*2
        {5:-- VISUAL --}                  |
      ]])
      feed('d')
      eq({ 'b cc dd', 'f gg hh', 'j kk ll' }, get_lines())
      -- "." redoes a same-size region ("1v"), like Vim: not "gv" (the collapsed area).
      feed('.')
      eq({ ' dd', ' hh', ' ll' }, get_lines())

      -- The per-cursor "gv" regions are shifted by edits.
      clear_cursors()
      cursors({ 'a', 'b', 'c', 'd', 'e', 'f' }, '2jQgg')
      feed('Vj<Esc>') -- Primary: lines 1-2. Cursor: lines 3-4.
      feed('gvd')
      eq({ 'e', 'f' }, get_lines())
      -- ...and a cursor's delete shifts the primary's area.
      clear_cursors()
      cursors({ 'a', 'b', 'c', 'd', 'e', 'f' }, 'Q3j')
      feed('Vj<Esc>') -- Cursor: lines 1-2. Primary: lines 4-5.
      feed('gvd')
      eq({ 'c', 'f' }, get_lines())
      feed('gv')
      screen:expect([[
        {17:c}                             |
        {17:^f}                             |
        {1:~                             }|*3
        {5:-- VISUAL LINE --}             |
      ]])
      feed('<Esc>')

      -- Cursor without a previous/gv area (added after the selection) cannot reselect: dropped.
      command('set showcmd')
      for _, keys in ipairs({ 'gvo', '2gvo' }) do
        clear_cursors()
        cursors({ 'aa bb', 'cc dd', 'ee ff' }, 'Qj')
        feed('viw<Esc>')
        feed('jQk') -- Cursor on line 3: no area.
        feed(keys) -- Not Normal-mode "o" there. #42821
        screen:expect({ any = '1×' }) -- Dropped by the preview already.
        feed('d')
        eq({ ' bb', ' dd', 'ee ff' }, get_lines(), keys)
        eq(1, ncursors())
      end
      command('set noshowcmd')
      -- Mapping LHS "gv…" is not "gv": LHS-replays at a cursor without an area.
      command([[nnoremap gvs <Cmd>call setline('.', 'x')<CR>]])
      clear_cursors()
      cursors({ 'aa', 'bb' }, 'Qj')
      feed('gvs')
      eq({ 'x', 'x' }, get_lines())
      eq(1, ncursors())
      command('nunmap gvs')

      -- Primary-overlapping cursor: not previewed, like its replay.
      clear_cursors()
      cursors({ 'aaaaa bbbbb' }, 'QwQ')
      feed('viwo<Esc>gvo')
      screen:expect([[
        {17:aaaaa} {17:bbbb^b}                   |
        {1:~                             }|*4
        {5:-- VISUAL --}                  |
      ]])
      eq(2, ncursors()) -- Not dropped, thus not previewed (the "gv" check would drop it).

      feed('<Esc>')
      clear_cursors()
      cursors({ 'aa bb', 'cc dd', 'ee ff' }, 'Qj')
      feed('viw<Esc>')
      feed('jQk')
      feed('gvrZ') -- Not Normal-mode "rZ".
      eq({ 'ZZ bb', 'ZZ dd', 'ee ff' }, get_lines())

      -- Per-cursor "gv" + Insert-entering cmd ("gvc…").
      clear_cursors()
      cursors({ 'aa bb', 'cc dd', 'ee ff' })
      feed('viw<Esc>')
      feed('gvcX<Esc>')
      eq({ 'X bb', 'X dd', 'X ff' }, get_lines())
      -- Cursor without a previous/gv area is dropped, so the inserted "X" does not reach it either.
      for _, keys in ipairs({ { '<C-v>l', 'gvIX<Esc>' }, { 'viw', 'gvcX<Esc>' } }) do
        clear_cursors()
        cursors({ 'aa bb', 'cc dd', 'ee ff' }, 'Qj')
        feed(('%s<Esc>'):format(keys[1]))
        feed('jQk') -- Cursor on line 3: no area.
        feed(keys[2])
        eq('ee ff', fn.getline(3), keys[2])
      end
    end)

    it('selection moved by mapping via API/Lua #41956', function()
      local screen = Screen.new(30, 6)
      n.exec_lua(function()
        -- Extends the selection by 2 via the API, around a fed "o".
        vim.keymap.set('x', 'gh', function()
          local cursor = vim.api.nvim_win_get_cursor(0)
          vim.api.nvim_win_set_cursor(0, { cursor[1], cursor[2] + 1 })
          vim.cmd('normal! o')
          vim.api.nvim_win_set_cursor(0, { cursor[1], cursor[2] + 3 })
        end)
        -- Starts a selection with a fed "v", extends it via the API.
        vim.keymap.set('n', 'gL', function()
          local cursor = vim.api.nvim_win_get_cursor(0)
          vim.cmd('normal! v')
          vim.api.nvim_win_set_cursor(0, { cursor[1], cursor[2] + 2 })
        end)
      end)
      cursors({ 'aaaaaaa', 'bbbbbbb', 'ccccccc' })
      atoms_start()
      -- Fed "o" does not describe the resulting selection, so the mapping itself is the subatom.
      feed('vgh')
      screen:expect([[
        a{17:aaa}aaa                       |
        b{17:bbb}bbb                       |
        c{17:cc^c}ccc                       |
        {1:~                             }|*2
        {5:-- VISUAL --}                  |
      ]])
      feed('d')
      eq({ 'aaaa', 'bbbb', 'cccc' }, get_lines())
      eq_partial({ type = 'visual' }, atom_last())
      -- Mapping that starts the selection: same.
      feed('gL')
      screen:expect([[
        a{17:aaa}                          |
        b{17:bbb}                          |
        c{17:cc^c}                          |
        {1:~                             }|*2
        {5:-- VISUAL --}                  |
      ]])
      feed('d')
      eq({ 'a', 'b', 'c' }, get_lines())

      -- Fed "gv" reselects marks set by the mapping.
      n.exec_lua(function()
        vim.keymap.set('x', 'gs', function()
          local row, col = unpack(vim.api.nvim_win_get_cursor(0))
          vim.fn.setpos("'<", { 0, row, col + 1, 0 })
          vim.fn.setpos("'>", { 0, row, col + 3, 0 })
          vim.cmd.normal({ 'gv', bang = true })
        end)
      end)
      clear_cursors()
      cursors({ 'aaaaaaa', 'bbbbbbb', 'ccccccc' })
      feed('vgs')
      screen:expect([[
        {17:aaa}aaaa                       |
        {17:bbb}bbbb                       |
        {17:cc^c}cccc                       |
        {1:~                             }|*2
        {5:-- VISUAL --}                  |
      ]])
      feed('d')
      eq({ 'aaaa', 'bbbb', 'cccc' }, get_lines())

      -- Mapping that ends the selection by operator and starts a new one: session is kept across
      -- the operator.
      n.exec_lua(function()
        vim.keymap.set('x', 'gl', function()
          vim.cmd('normal! "_y')
          vim.cmd('normal! 2l')
          vim.cmd('normal! 1v')
        end)
      end)
      clear_cursors()
      cursors({ 'aaaaaaa', 'bbbbbbb', 'ccccccc' })
      feed('vlgl')
      screen:expect([[
        aa{17:aa}aaa                       |
        bb{17:bb}bbb                       |
        cc{17:c^c}ccc                       |
        {1:~                             }|*2
        {5:-- VISUAL --}                  |
      ]])
      feed('d')
      eq({ 'aaaaa', 'bbbbb', 'ccccc' }, get_lines())
    end)

    it('mapping that edits during the selection #42005', function()
      local screen = Screen.new(30, 6)
      -- "Shift right": the mapping edits, then reselects the moved text.
      command([[xnoremap gl <Cmd>normal! xp`[1v<CR>]])
      cursors({ 'abcd', 'efgh', 'ijkl' })
      feed('vgl')
      screen:expect([[
        b{17:a}cd                          |
        f{17:e}gh                          |
        j{17:^i}kl                          |
        {1:~                             }|*2
        {5:-- VISUAL --}                  |
      ]])
      eq({ 'bacd', 'fegh', 'jikl' }, get_lines())
      feed('gl') -- span 2 continues from each cursor's own selection.
      eq({ 'bcad', 'fgeh', 'jkil' }, get_lines())
      feed('d') -- Operator completes the session as the last span.
      eq({ 'bcd', 'fgh', 'jkl' }, get_lines())

      -- Mapping that acts only in Visual mode ("mini.move").
      n.exec_lua(function()
        vim.keymap.set('x', 'gm', function()
          if vim.fn.mode() ~= 'v' then
            return
          end
          vim.cmd('normal! xp`[1v')
        end)
      end)
      clear_cursors()
      cursors({ 'abcd', 'efgh', 'ijkl' })
      feed('vgm')
      eq({ 'bacd', 'fegh', 'jikl' }, get_lines())
    end)

    it('primary-overlapping cursor is not replayed; stays synced #42025', function()
      -- The command may move the primary before the cascade ("yiwp")!
      command('nnoremap gm yiwp') -- "Multiply" the word at cursor.
      cursors({ 'aa', 'bb' }, 'QjQ') -- Primary-overlapping cursor.
      feed('gm')
      eq({ 'aaaa', 'bbbb' }, get_lines())
      -- Primary-overlapping cursor settles on the primary's new position (the paste moved it).
      local cur = api.nvim_win_get_cursor(0)
      eq({ { 0, 2 }, { cur[1] - 1, cur[2] } }, anchors())

      -- Also when the edit displaces the overlapping cursor's (right-gravity) mark.
      for _, place in ipairs({ 'QjQ', 'vipQ' }) do
        for _, case in ipairs({
          { 'rx', { 'xa', 'xb' } },
          { '~', { 'Aa', 'Bb' } },
          { 'g~~', { 'AA', 'BB' } },
        }) do
          clear_cursors()
          cursors({ 'aa', 'bb' }, place)
          feed(case[1])
          eq(case[2], get_lines(), place .. ' ' .. case[1])
          local cur = api.nvim_win_get_cursor(0)
          eq({ cur[1] - 1, cur[2] }, anchors()[2], place .. ' ' .. case[1]) -- Re-synced.
        end
      end

      -- Also for LHS-replayed mapping.
      n.exec_lua(function()
        -- "rx" via API, which also samples the cursors when replayed at the other cursor.
        _G.peek = function()
          local row, col = unpack(vim.api.nvim_win_get_cursor(0))
          vim.api.nvim_buf_set_text(0, row - 1, col, row - 1, col + 1, { 'x' })
          if row == 1 then
            local ns = vim.api.nvim_create_namespace('nvim.multicursor')
            _G.seen = vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, {})[2]
          end
        end
      end)
      command('nnoremap gr <Cmd>lua _G.peek()<CR>')
      clear_cursors()
      cursors({ 'aa', 'bb' }, 'QjQ')
      feed('gr')
      eq({ 'xa', 'xb' }, get_lines())
      eq({ 1, 0 }, n.exec_lua('return { _G.seen[2], _G.seen[3] }'))

      -- Same for a Visual span: the primary sits at selection-end.
      command([[xnoremap gl <Cmd>normal! xp`[1v<CR>]])
      clear_cursors()
      cursors({ 'abcd', 'efgh', 'ijkl' }, 'QjQjQ')
      feed('0vgl')
      eq({ 'bacd', 'fegh', 'jikl' }, get_lines())
      -- Also when Visual selection moves the primary first.
      for _, keys in ipairs({ 'va)d', 'va)cX<Esc>', 'ca)X<Esc>' }) do
        feed('<Esc>')
        clear_cursors()
        cursors({ 'aa (bb) (cc)', 'aa (bb) (cc)' }, 'vipQ')
        feed(keys)
        local x = keys:find('X') and 'X' or ''
        eq({ ('aa %s (cc)'):format(x), ('aa %s (cc)'):format(x) }, get_lines(), keys)
        local cur = api.nvim_win_get_cursor(0)
        eq({ cur[1] - 1, cur[2] }, anchors()[2], keys) -- Primary-overlapping cursor stays synced.
      end
      -- Motion does not cascade, so it must not dedupe the cursor under the primary.
      clear_cursors()
      cursors({ 'abc', 'def' }, 'Q')
      feed('l')
      eq(1, ncursors())
    end)

    it('replays the full visual keysequence', function()
      cursors({ 'one two three x', 'aa bb cc d' }, 'Qj')
      -- Select word, extend twice, delete: selection re-executes at each cursor, so the extents are
      -- per-cursor (not a fixed-size reselect).
      atoms_start()
      feed('viweex')
      eq({ ' x', ' d' }, get_lines())
      -- The operator is normalized ("translated"): visual "x" == "d".
      eq({ 'viweed' }, atoms_tail(1))

      -- A motion that fails (beeps) at primary is skipped. E.g. "j" at EOB.
      clear_cursors()
      cursors({ 'a', 'b', 'c', 'd', 'e', 'f' }, 'QjQ4j') -- Cursors at lines 1-2, primary on the last.
      feed('Vjd')
      eq({ 'c', 'd', 'e' }, get_lines())
      eq({ 'Vd' }, atoms_tail(1))
    end)

    it('selections opened by :normal #41705', function()
      local screen = Screen.new(30, 6)
      command('nnoremap <F2> <Cmd>normal! viw<CR>')
      n.exec_lua(function()
        vim.keymap.set('x', 'Z', '<Cmd>normal! iw<CR>')
        vim.keymap.set('n', '<F3>', function()
          vim.cmd.normal('vZ')
        end)
      end)
      atoms_start()
      -- Each entry opens the selection from a different enclosing frame: typed cmdline, <Cmd>
      -- mapping, Lua mapping (nested x-mapping), RPC. Result does not depend on follow-mode.
      for i, keys in ipairs({ ':normal! viw<CR>', '<F2>', '<F3>', 'api' }) do
        clear_cursors()
        cursors({ 'longword x', 'ab y', 'medium z' })
        feed(i % 2 == 0 and '2q=' or '1q=')
        if keys == 'api' then
          command('normal! viw')
        else
          feed(keys)
        end
        screen:expect([[
          {17:longword} x                    |
          {17:ab} y                          |
          {17:mediu^m} z                      |
          {1:~                             }|*2
          {5:-- VISUAL --}                  |
        ]])
        -- Preview does not advance the anchors, even when a mapping opens the selection.
        eq({ { 0, 0 }, { 1, 0 } }, anchors(), keys)
        feed('d')
        eq({ ' x', ' y', ' z' }, get_lines(), keys)

        -- The atom is the literal input: a command is captured as itself, not any keys it "feeds".
        -- But fed input with no enclosing command (RPC) collects its own keys.
        local expected = ({
          [':normal! viw<CR>'] = k(':normal! viw<NL>d'),
          ['<F2>'] = k('<Cmd>normal! viw<NL>d'),
          ['api'] = 'viwd',
        })[keys]
        if expected then
          eq({ expected }, atoms_tail(1), keys)
        else
          t.matches('^\128\253g%d+\nd$', atoms_tail(1)[1]) -- "<F3>": K_LUA + mapping id.
        end

        screen:expect({
          condition = function()
            eq('normal', screen.mode)
          end,
        })
      end
    end)

    it('selections after mapping motions', function()
      local screen = Screen.new(30, 6)
      cursors({ 'a longword x', 'bbbb ab y', 'cc medium z' })
      command('nnoremap <F2> w<Cmd>normal! viw<CR>')
      atoms_start()
      feed('<F2>')
      -- The mapping's "w" places the selection anchors, even without follow-mode.
      eq({ { 0, 2 }, { 1, 5 } }, anchors())
      screen:expect([[
        a {17:longword} x                  |
        bbbb {17:ab} y                     |
        cc {17:mediu^m} z                   |
        {1:~                             }|*2
        {5:-- VISUAL --}                  |
      ]])
      feed('d')
      eq({ 'a  x', 'bbbb  y', 'cc  z' }, get_lines())
      eq({ k('w<Cmd>normal! viw<NL>d') }, atoms_tail(1))
    end)

    it('refreshes a nested selection even if the primary selection is unchanged', function()
      local screen = Screen.new(30, 5)
      cursors({ 'foo.bar tail', 'word tail' }, 'Qj')
      n.exec_lua(function()
        vim.keymap.set('x', 'Z', function()
          vim.cmd.normal({ vim.keycode('<Esc>viW'), bang = true })
        end)
      end)
      feed('viw')
      screen:expect([[
        {17:foo}.bar tail                  |
        {17:wor^d} tail                     |
        {1:~                             }|*2
        {5:-- VISUAL --}                  |
      ]])
      feed('Z')
      screen:expect([[
        {17:foo.bar} tail                  |
        {17:wor^d} tail                     |
        {1:~                             }|*2
        {5:-- VISUAL --}                  |
      ]])
      feed('d')
      eq({ ' tail', ' tail' }, get_lines())
    end)

    it('operators cascade at each cursor', function()
      assert_rows({
        -- Vjd deletes two lines.
        { lines = { 'a', 'b', 'c', 'd', 'e', 'f' }, keys = 'Q4jVjd', expect = { 'c', 'd' } },
        -- r replaces the selection.
        { lines = { 'one two', 'ab cd' }, keys = 'QjviwrX', expect = { 'XXX two', 'XX cd' } },
        -- Blockwise c changes the block, I inserts before it, A appends after it.
        {
          lines = { 'ab', 'cd', 'ef', 'gh' },
          keys = 'Q2j<C-v>jcX<Esc>',
          expect = { 'Xb', 'Xd', 'Xf', 'Xh' },
        },
        {
          lines = { 'ab', 'cd', 'ef', 'gh' },
          keys = 'Q2j<C-v>jIX<Esc>',
          expect = { 'Xab', 'Xcd', 'Xef', 'Xgh' },
        },
        {
          lines = { 'ab', 'cd', 'ef', 'gh' },
          keys = 'Q2j<C-v>jA!<Esc>',
          expect = { 'a!b', 'c!d', 'e!f', 'g!h' },
        },
      })
    end)

    it('ESC moves cursors to selection-end', function()
      cursors({ 'abc', 'def' }, 'Qj')
      feed('viw<Esc>')
      feed('x') -- cascades normally; no stray visual replay
      eq({ 'ab', 'de' }, get_lines())
      -- Without follow-mode a plain motion ("0") stays primary-only.
      -- But the selection itself moves every cursor to its selection-end.
      clear_cursors()
      cursors({ 'aaa bbb ccc', 'ddd eee fff', 'ggg hhh iii' }, '4lQjQj')
      feed('viw<Esc>')
      eq({ { 0, 6 }, { 1, 6 } }, anchors())
      feed('0viwe<Esc>')
      eq({ { 0, 10 }, { 1, 10 } }, anchors())
    end)

    it('cursor displays at each selection end; o swaps it', function()
      local screen = Screen.new(40, 6)
      command('hi MCursor guifg=NONE guibg=Red')
      command('hi MCursorVisual guibg=Blue')
      cursors({ 'aaa bbb ccc', 'ddd eee fff', 'ggg hhh iii' }, '4lQjQj')
      feed('vl')
      screen:add_extra_attr_ids({
        [100] = { background = Screen.colors.Blue1 },
      })
      -- The (red) display cursor sits at each selection end; the (blue)
      -- anchor cell shows only the selection.
      screen:expect([[
        aaa {100:b}{30:b}b ccc                             |
        ddd {100:e}{30:e}e fff                             |
        ggg {17:h^h}h iii                             |
        {1:~                                       }|*2
        {5:-- VISUAL --}                            |
      ]])
      feed('o')
      screen:expect([[
        aaa {30:b}{100:b}b ccc                             |
        ddd {30:e}{100:e}e fff                             |
        ggg {17:^hh}h iii                             |
        {1:~                                       }|*2
        {5:-- VISUAL --}                            |
      ]])
      feed('<Esc>')
      -- Back to normal mode: the cursor highlight returns to the anchors.
      screen:expect([[
        aaa {30:b}bb ccc                             |
        ddd {30:e}ee fff                             |
        ggg ^hhh iii                             |
        {1:~                                       }|*2
                                                |
      ]])
    end)

    it('payload motions: f{char} and search', function()
      cursors({ 'abcd,ef', 'wxyz,gh' }, 'Qj')
      feed('vf,d') -- f-operand: replayable, cascades.
      eq({ 'ef', 'gh' }, get_lines())
      clear_cursors()
      cursors({ 'one two', 'one two' }, 'Qj')
      feed('v/two<CR>d') -- Search payload travels in the collected keys, cascades.
      eq({ 'wo', 'wo' }, get_lines())
      clear_cursors()
      -- Viewport scroll (C-E) that drags the cursor (viewport edge, 'scrolloff') changes the
      -- selection by a viewport-dependent amount: not replayable, edits primary only.
      local lines = {}
      for i = 1, 30 do
        lines[i] = 'x' .. i
      end
      fn.setline(1, lines)
      feed('10ggQgg')
      feed('V<C-e>') -- Drags the primary onto line 2: selection is lines 1-2.
      feed('d')
      eq(28, fn.line('$')) -- Primary deleted 2 lines; no cascade.
      eq({ 'x3', 'x4' }, { fn.getline(1), fn.getline(2) })
    end)
  end)

  describe('q= (follow-mode)', function()
    it("'follow' option", function()
      -- :setlocal is the same as "q=".
      cursors({ 'abcd', 'efgh' }, 'Qj')
      command('setlocal follow')
      feed('lx')
      eq({ 'acd', 'egh' }, get_lines())
      -- Buffer-local.
      command('new')
      eq(false, api.nvim_get_option_value('follow', {}))
      command('bwipe!')
      eq(true, api.nvim_get_option_value('follow', {}))
      -- LHS-replay does not re-run "q=" (toggle) at each cursor.
      clear_cursors()
      command('setlocal nofollow')
      command('let g:optionset = 0 | autocmd OptionSet follow let g:optionset += 1')
      command([[nnoremap gx <Cmd>exe 'normal! q='<Bar>call setline('.', 'X'..getline('.'))<CR>]])
      cursors({ 'aa', 'bb' }, 'Qj')
      feed('gx')
      eq({ 'Xaa', 'Xbb' }, get_lines())
      eq(true, api.nvim_get_option_value('follow', {}))
      eq(1, n.eval('g:optionset'))
    end)

    it('cursors follow primary-cursor motions', function()
      cursors({ 'abcd', 'efgh' }, 'Q')
      feed('j') -- No cascade/follow.
      feed('q=')
      feed('ll') -- Cascade, both cursors move 2 chars rightwards.
      feed('x')
      eq({ 'abd', 'efh' }, get_lines())
      -- Toggle off: "h" moves only primary, the other cursor still deletes at its unmoved position.
      feed('q=')
      feed('h')
      feed('x')
      eq({ 'ab', 'eh' }, get_lines())
      -- [count]q= forces the mode instead of toggling.
      feed('1q=') -- Force "on".
      feed('1q=')
      feed('h')
      feed('x')
      eq({ 'b', 'h' }, get_lines())
      feed('2q=') -- Force "off".
      feed('2q=')
      feed('A!<Esc>')
      feed('h')
      feed('x')
      eq({ 'b', '!' }, get_lines())
    end)

    it("ending the mc-session keeps 'follow'; Q disables it", function()
      -- Explicit clear.
      cursors({ 'aaa', 'bbb', 'ccc' })
      feed('q=')
      clear_cursors()
      eq(true, api.nvim_get_option_value('follow', {}))

      -- Implicit exit (cursors deduped) clear.
      cursors({ 'aaa', 'bbb', 'ccc' })
      feed('q=')
      feed('9k') -- Every cursor clamps to line 1, onto the primary: all deduped.
      eq(0, ncursors())
      eq(true, api.nvim_get_option_value('follow', {}))
      feed('Q') -- Disables follow-mode, else it would dedupe on "j".
      eq(false, api.nvim_get_option_value('follow', {}))
      feed('j')
      eq(1, ncursors())

      -- During a session: Q adds a cursor at the primary, and exits follow-mode.
      clear_cursors()
      cursors({ 'aaa', 'bbb', 'ccc' }, 'Qj')
      feed('q=')
      feed('l') -- Sanity: cascades.
      eq({ { 0, 1 } }, anchors())
      feed('Q')
      eq(false, api.nvim_get_option_value('follow', {}))
      feed('j') -- No follow: nothing converges or dedupes.
      eq({ { 0, 1 }, { 1, 1 } }, anchors())
      -- Partial-range clear does not end the mc-session; the remaining cursors keep "q=".
      clear_cursors()
      cursors({ 'aaa', 'bbb', 'ccc' }) -- Cursors on lines 1-2, primary on line 3.
      feed('q=')
      n.exec_lua(
        [[vim.api.nvim_buf_clear_namespace(0, vim.api.nvim_create_namespace('nvim.multicursor'), 0, 1)]]
      )
      eq(1, ncursors()) -- Cursor 1 is gone, cursor 2 still exists.
      feed('l')
      eq({ { 1, 1 } }, anchors()) -- Still in follow-mode.
    end)

    it('follows a mapping that moves the cursor via API (no motion key) #41646', function()
      command(
        'nnoremap gm <Cmd>lua local p = vim.api.nvim_win_get_cursor(0); '
          .. 'p[2] = p[2] + 1; vim.api.nvim_win_set_cursor(0, p)<CR>'
      )
      cursors({ 'abcd', 'efgh', 'ijkl' }, 'QjQj') -- A cursor on each line.
      feed('q=')
      feed('gm') -- Every cursor moves one column right.
      feed('x')
      eq({ 'acd', 'egh', 'ikl' }, get_lines())

      -- <Cmd> mapping uses nested ":normal!" to move the cursor. #41653
      clear_cursors()
      command('nnoremap gh <Cmd>normal! $<CR>')
      cursors({ 'a b', 'c d', 'e f' }, 'QjQj')
      feed('q=')
      feed('gh') -- Every cursor moves to EOL.
      feed('x')
      eq({ 'a ', 'c ', 'e ' }, get_lines())

      -- matchit "%" mapping (uses ":call" to move the cursor).
      command('packadd matchit')
      clear_cursors()
      cursors({ '(aa)', '(bb)', '(cc)' }, 'QjQj') -- All cursors on "(".
      feed('q=')
      feed('%') -- Every cursor jumps to its ")".
      feed('x')
      eq({ '(aa', '(bb', '(cc' }, get_lines())
    end)

    it("is decided at a mapping's first move #41836", function()
      -- Cursors on lines 2-4, primary line 5, follow=ON.
      cursors({ 'l1', 'l2', 'l3', 'l4', 'l5' }, 'jQjQjQj1q=')
      -- Mapping toggles follow OFF, moves, then toggles ON: the move should NOT cascade.
      n.exec_lua([[vim.keymap.set('n', '<F1>', function() vim.cmd('norm! 2q=gg1q=') end)]])
      feed('<F1>')
      eq({ { 1, 0 }, { 2, 0 }, { 3, 0 } }, anchors()) -- cursors stay on lines 2-4 (not cascaded)
      eq({ 1, 0 }, api.nvim_win_get_cursor(0)) -- primary moved to line 1
      -- Follow is ON again (trailing "1q="): a plain motion now cascades.
      feed('jx')
      eq({ 'l1', '2', '3', '4', '5' }, get_lines())
      eq({ { 2, 0 }, { 3, 0 }, { 4, 0 } }, anchors()) -- Cursors followed to lines 3-5.

      -- Toggles as separate mapping keys (not ":norm!"): ON around the move, it cascades.
      feed('2q=') -- follow OFF; primary line 2, cursors on lines 3-5
      command('nnoremap <F2> 1q=k2q=')
      feed('<F2>')
      eq({ { 1, 0 }, { 2, 0 }, { 3, 0 } }, anchors()) -- Cursors followed to lines 2-4.
      eq({ 1, 0 }, api.nvim_win_get_cursor(0))
      -- OFF at the move (toggled after it): no cascade.
      command('nnoremap <F3> j1q=2q=')
      feed('<F3>')
      eq({ { 1, 0 }, { 2, 0 }, { 3, 0 } }, anchors()) -- Cursors did not move.
      eq({ 2, 0 }, api.nvim_win_get_cursor(0))

      -- Cursor-move by API in-between the toggles is not followed, even with follow=ON initially.
      clear_cursors()
      n.exec_lua([[
        vim.keymap.set('n', '<Up>', function()
          local next_pos = vim.pos.cursor(0)
          next_pos.row = math.max(next_pos.row - 1, 1)
          vim.cmd('norm! Q')
          vim.cmd('norm! 2q=')
          vim.api.nvim_win_set_cursor(0, next_pos:to_cursor())
          vim.cmd('norm! 1q=')
        end)
      ]])
      -- Follow=OFF: cursor on line 5, primary line 4.
      cursors({ 'l1', 'l2', 'l3', 'l4', 'l5' }, 'G0<Up>')
      eq({ { 4, 0 } }, anchors())
      feed('<Up>') -- follow=ON ("1q="): cursor on line 4, primary line 3
      eq({ { 3, 0 }, { 4, 0 } }, anchors())
      feed('k') -- follow=ON again: cursors follow the motion
      eq({ { 2, 0 }, { 3, 0 } }, anchors())
      eq({ 2, 0 }, api.nvim_win_get_cursor(0))
    end)

    it('jumps (absolute motions) are not followed', function()
      cursors({ 'abcd', 'efgh', 'ijkl' }, 'Q')
      feed('3G') -- Jumps fill the jumplist; no cascade.
      feed('2G')
      feed('q=') -- Follow-mode.
      feed('l') -- Sanity: motions cascade.
      eq({ { 0, 1 } }, anchors())
      feed('<C-o>') -- Jump.
      feed('``') -- Jump.
      feed('G')
      feed('gg')
      feed('L')
      eq({ { 0, 1 } }, anchors())

      -- Jump from a mapping (no LHS-replay fallback). #41995
      command('nnoremap <Down> ]C')
      clear_cursors()
      cursors({ 'a', 'b', 'c', 'd' }, 'QjQjQj')
      feed('1q=')
      eq({ { 0, 0 }, { 1, 0 }, { 2, 0 } }, anchors())
      eq(4, fn.line('.'))
      for _, line in ipairs({ 1, 2, 3, 1 }) do
        feed('<Down>')
        eq(line, fn.line('.')) -- The primary jumps to the next cursor (wraps)...
        eq({ { 0, 0 }, { 1, 0 }, { 2, 0 } }, anchors()) -- ...the cursors stay put.
      end
    end)

    it('"*" follows per-cursor (its own word); keeps the primary search pattern', function()
      cursors({ 'foo bar', 'bar baz', 'foo', 'bar', 'baz' }, 'Qj0')
      feed('q=')
      feed('*') -- Each cursor goes to the next occurrence of its own word.
      eq({ { 2, 0 } }, anchors())
      eq({ 4, 1 }, { fn.line('.'), fn.col('.') })
      eq([[\<bar\>]], fn.getreg('/'))
      feed('n') -- The primary's pattern, at each cursor.
      eq({ { 3, 0 } }, anchors())
      eq({ 1, 5 }, { fn.line('.'), fn.col('.') })
    end)

    it('cursors follow j/k, gj/gk, arrow keys, and $', function()
      cursors({ 'a1', 'a2', 'a3', 'b1', 'b2', 'b3' }, 'Q')
      feed('3j') -- Cursors at "a1" and "b1".
      feed('q=')
      feed('j') -- Both cursors move down.
      feed('x')
      eq({ 'a1', '2', 'a3', 'b1', '2', 'b3' }, get_lines())
      feed('k') -- Both cursors move back up.
      feed('x')
      eq({ '1', '2', 'a3', '1', '2', 'b3' }, get_lines())
      feed('gj') -- Display-line motions follow too.
      feed('x')
      eq({ '1', '', 'a3', '1', '', 'b3' }, get_lines())
      feed('gk')
      feed('x')
      eq({ '', '', 'a3', '', '', 'b3' }, get_lines())
      -- Arrow keys follow.
      clear_cursors()
      cursors({ 'abcd', 'efgh', 'ijkl', 'mnop' }, 'Q2j') -- Cursors at "abcd" and "ijkl".
      feed('q=')
      feed('<Down>')
      feed('<Right>')
      feed('x')
      eq({ 'abcd', 'egh', 'ijkl', 'mop' }, get_lines())
      feed('<Up>')
      feed('<Left>')
      feed('x')
      eq({ 'bcd', 'egh', 'jkl', 'mop' }, get_lines())
      feed('q=')
      -- $ moves each cursor to its own EOL.
      clear_cursors()
      cursors({ 'abc', 'defgh' }, 'Qj')
      feed('q=')
      feed('$')
      feed('x')
      eq({ 'ab', 'defg' }, get_lines())

      -- A motion that fails (beeps) at primary is not replayed. E.g. "j" at EOB.
      clear_cursors()
      cursors({ 'a', 'b', 'c' }, 'QjQj') -- Cursors at lines 1-2, primary on the last line.
      feed('q=')
      feed('j')
      feed('x')
      eq({ '', '', '' }, get_lines())
      -- "0" at col 0 does not move the primary, but also does not fail/beep, so it cascades.
      clear_cursors()
      cursors({ 'abc', 'def' }, 'llQj0') -- Cursor at column 2, primary at column 0.
      feed('q=')
      feed('0')
      feed('x')
      eq({ 'bc', 'ef' }, get_lines())
    end)

    it('cursors follow mapped motions (nnoremap j gj)', function()
      command('nnoremap j gj')
      cursors({ 'a1', 'a2', 'b1', 'b2' }, 'Q2j')
      feed('q=')
      feed('j')
      feed('x')
      eq({ 'a1', '2', 'b1', '2' }, get_lines())
      -- Expr-mapping results follow the same way.
      command([[nnoremap <expr> j v:count == 0 ? 'gk' : 'k']])
      feed('j')
      feed('x')
      eq({ '1', '2', '1', '2' }, get_lines())
      -- No follow: a motion mapping does not cascade; the "x" does.
      feed('q=')
      feed('j') -- gk: moves only the primary.
      feed('x')
      eq({ '', '', '1', '2' }, get_lines())
    end)

    it('q= while macro-recording does not toggle', function()
      fn.setline(1, { 'a1', 'a2', 'b1', 'b2' })
      feed('gg0')
      feed('Q') -- Cursor placed before recording starts.
      feed('qa') -- Start recording.
      feed('2j')
      feed('q=') -- q stops recording; = is a pending operator...
      feed('<Esc>')
      feed('j')
      feed('x')
      -- Follow did not toggle.
      eq({ '1', 'a2', 'b1', '2' }, get_lines())
    end)

    it('per-cursor curswant is kept over short lines', function()
      fn.setline(1, { 'ABCDEF', 'xy', 'GHIJKL', 'MNOPQR', 'zw', 'STUVWX' })
      feed('gg04l') -- Cursor at (1,4).
      feed('Q')
      feed('3jhh') -- Primary at (4,2), a different column.
      feed('q=')
      feed('jj') -- Over the short lines: each cursor keeps its column.
      feed('q=')
      feed('x')
      eq({ 'ABCDEF', 'xy', 'GHIJL', 'MNOPQR', 'zw', 'STVWX' }, get_lines())
    end)
  end)

  describe('parity', function()
    it('mapped command cascades its resolved atom', function()
      command('nnoremap ,d dw')
      cursors({ 'one two aa bb', 'three four cc dd' }, 'Qj')
      atoms_start()
      feed(',d')
      eq({ 'two aa bb', 'four cc dd' }, get_lines())
      -- With mcursors: still exactly one CmdAtom event; cascade replays do not emit CmdAtoms.
      eq(1, #atoms())
      -- Operator + insert mapping: also one unit.
      command('nnoremap ,x dwiFOO <esc>')
      feed(',x')
      eq({ 'FOO aa bb', 'FOO cc dd' }, get_lines())
    end)

    it('mapping with edits and motions cascades as one unit', function()
      -- Split the line at the cursor, ending at the EOL of the first half.
      command('nnoremap gj i<c-j><esc>k$')
      cursors({ 'aaa bbb', 'ccc ddd', 'eee fff' }, '4lQjQj')
      atoms_start()
      feed('gj')
      eq({ 'aaa ', 'bbb', 'ccc ', 'ddd', 'eee ', 'fff' }, get_lines())
      -- The mapping is the atom: exactly one CmdAtom event. Never re-resolved.
      local evs = atoms()
      eq(1, #evs)
      eq_partial(
        { type = 'mapping', lhs = 'gj', keys = k('1i<Esc>i<NL><Esc>k$'), changed = true },
        evs[1]
      )
      -- `atoms` is non-empty iff the atom is a composite of more than one command;
      eq_partial({
        -- Spans display as "insert" (cascade-internal type).
        { type = 'insert', keys = k('1i<Esc>') },
        { type = 'insert', keys = k('i<NL><Esc>') },
        { type = 'motion', keys = 'k', cmd = 'k', changed = false },
        { type = 'motion', keys = '$' },
      }, evs[1].atoms)
      -- The mapping's motions (k$) cascade too, even without "q=", because the mapping edits.
      feed('x')
      eq({ 'aaa', 'bbb', 'ccc', 'ddd', 'eee', 'fff' }, get_lines())
    end)

    it('cascades a mapped motion followed by a yank without a buffer edit', function()
      cursors({ 'abc', 'def', 'ghi' })
      command('nnoremap <F2> l"ayl')
      feed('<F2>')
      eq('h', fn.getreg('a'))
      feed('"ap')
      eq({ 'abbc', 'deef', 'ghhi' }, get_lines())
    end)

    it('replays a mapped motion before merging cursors shifted together by an API edit', function()
      cursors({ 'abcdefg' }, 'Q2lQ0')
      command('nnoremap <F2> 3l<Cmd>call nvim_buf_set_text(0, 0, 0, 0, 2, [])<CR>')
      feed('<F2>')
      -- Deleting "ab" shifts both marks to "c". One follows the primary to "d", the
      -- other still has to move three characters from "c" to "f".
      eq({ { 0, 1 }, { 0, 3 } }, anchors())
      feed('x')
      eq({ 'ceg' }, get_lines())
    end)

    it('live insert cascade emits one whole-session atom', function()
      cursors({ 'aaa', 'bbb' }, 'Qj')
      atoms_start()
      -- Typed key-by-key (event-loop pulses between keys): cascades span-by-span, yet emits one
      -- insert-session atom. Spans are cascade-internal, never CmdAtom events.
      feed('i')
      n.poke_eventloop()
      feed('X')
      n.poke_eventloop()
      feed('Y')
      n.poke_eventloop()
      feed('<Esc>')
      local evs = atoms()
      eq(1, #evs)
      eq_partial({ type = 'insert', text = 'XY', keys = k('1iXY<Esc>') }, evs[#evs])
      -- Session marks (preview regions, trackers) do not leak: a second session adds none.
      local function session_marks()
        return n.exec_lua([[
          local ns = vim.api.nvim_get_namespaces()['nvim.multicursor._session']
          return ns and #vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, {}) or 0
        ]])
      end
      local marks = session_marks()
      feed('i')
      n.poke_eventloop()
      feed('Z')
      n.poke_eventloop()
      feed('<Esc>')
      eq(marks, session_marks())
      -- A Visual-entered session keeps its "visual" type: each nested span-replay bracket owns
      -- its own InsSession, so it cannot clobber the primary session's `vis`.
      clear_cursors()
      cursors({ 'alpha one', 'beta two' }, 'Qj')
      feed('viwcX<Esc>')
      eq({ 'X one', 'X two' }, get_lines())
      eq('visual', atom_last().type)
    end)

    it('InsertEnter/InsertLeave/TextChanged(I) fire once per action', function()
      command('let [g:ie, g:il, g:tci, g:tc] = [0, 0, 0, 0]')
      command('autocmd InsertEnter * let g:ie += 1')
      command('autocmd InsertLeave * let g:il += 1')
      command('autocmd TextChangedI * let g:tci += 1')
      command('autocmd TextChanged * let g:tc += 1')
      cursors({ 'aaa', 'bbb' }, 'Qj')
      -- Drain input between keys: TextChanged(I) fires only at idle.
      -- The expected counts below are exactly what this sequence produces WITHOUT multicursors.
      feed('i')
      n.poke_eventloop()
      feed('X')
      n.poke_eventloop()
      feed('Y')
      n.poke_eventloop()
      feed('<Esc>')
      n.poke_eventloop()
      eq({ 'XYaaa', 'XYbbb' }, get_lines())
      eq(1, api.nvim_get_var('ie'))
      eq(1, api.nvim_get_var('il'))
      eq(2, api.nvim_get_var('tci')) -- Once per typed char, not per cursor.
      eq(1, api.nvim_get_var('tc')) -- Once for the whole session.
      -- An edit by TextChangedI (autopair) is part of the change it reacted to.
      n.exec_lua(function()
        vim.api.nvim_create_autocmd('TextChangedI', {
          callback = function()
            if vim.api.nvim_get_current_line():sub(-1) == '(' then
              vim.api.nvim_put({ ')' }, 'c', false, false)
            end
          end,
        })
      end)
      command('let g:tci = 0')
      feed('A(')
      n.poke_eventloop()
      n.poke_eventloop()
      eq({ 'XYaaa()', 'XYbbb()' }, get_lines())
      eq(1, api.nvim_get_var('tci'))
    end)

    it('InsertCharPre fires once per typed char, result applies everywhere', function()
      command('let g:icp = 0')
      command('autocmd InsertCharPre * let g:icp += 1 | let v:char = toupper(v:char)')
      cursors({ 'aaa', 'bbb' }, 'Qj')
      feed('ixy<Esc>')
      eq({ 'XYaaa', 'XYbbb' }, get_lines())
      eq(2, api.nvim_get_var('icp'))
    end)

    it('TextYankPost fires per cursor with per-cursor contents', function()
      command('let g:yanks = []')
      command('autocmd TextYankPost * let g:yanks += [[v:event.regcontents, v:cascading]]')
      cursors({ 'aaa', 'bbb' }, 'Qj')
      feed('yy')
      -- The primary's own yank fires first and is not a replay.
      eq({ { { 'bbb' }, false }, { { 'aaa' }, true } }, api.nvim_get_var('yanks'))
      -- The primary's registers win, it is the effective yank.
      eq('bbb\n', fn.getreg('"'))
    end)
  end)

  describe('yank DWIM (concat on exit)', function()
    it('joins per-cursor yanks (document order) into the register on exit', function()
      cursors({ 'foo x', 'bar y', 'baz z' }, 'Qj0Q')
      feed('j0') -- Cursors on lines 1,2; primary on line 3 (yanked first).
      feed('yiw')
      -- During multicursor, the register is the primary's own yank.
      eq('baz', fn.getreg('"'))
      clear_cursors() -- Exit: concat, in document-order (not yank-order).
      eq('foo\nbar\nbaz\n', fn.getreg('"'))
      eq('V', fn.getregtype('"')) -- Linewise.
    end)

    it('a named register concatenates, an untouched one is preserved', function()
      fn.setreg('z', 'PRESET') -- 'z' is untouched during multicursor.
      cursors({ 'foo', 'bar' }, 'Qj0')
      feed('"ayiw')
      clear_cursors()
      eq('foo\nbar\n', fn.getreg('a')) -- The used register is joined.
      eq('PRESET', fn.getreg('z')) -- An untouched register is not tripled.
    end)

    it('last-write-wins: delete after yank yields the deletes', function()
      cursors({ 'aa', 'bb' }, 'Qj0')
      feed('yl') -- Yank a char into '"'.
      feed('x') -- Delete a char into '"' (overwrites, per register semantics).
      clear_cursors()
      eq('a\nb\n', fn.getreg('"')) -- The deletes, not the yanks.
    end)
  end)

  describe('options', function()
    it("'textwidth' auto-wrap applies at each cursor", function()
      api.nvim_set_option_value('textwidth', 10, {})
      cursors({ 'aaa', 'bbb' }, 'Qj')
      feed('Awww xxx yyy zzz<Esc>')
      local lines = get_lines()
      -- The text of both cursors wrapped the same way (same number of lines each).
      eq(0, #lines % 2)
      local half = #lines / 2
      for i = 1, half do
        local a = lines[i]:gsub('^aaa', '')
        local b = lines[half + i]:gsub('^bbb', '')
        eq(a, b)
      end
      -- The primary's line actually wrapped.
      eq(true, #lines > 2)
      -- Per cursor, also if InsertLeavePre moved the cursor (after capture ended).
      command('autocmd InsertLeavePre * call cursor(line("."), 1)')
      clear_cursors()
      cursors({ 'bbbbbb', 'a' }, 'Qj')
      feed('Axx yy<Esc>')
      eq({ 'bbbbbbxx', 'yy', 'axx yy' }, get_lines())
    end)
  end)

  describe('undo', function()
    it('undo does not move a reused cursor ID back to deleted text #43518', function()
      cursors({ 'abc', 'def', 'ghi', 'jkl' })
      feed('x')
      local ns = api.nvim_create_namespace('nvim.multicursor')
      local id = api.nvim_buf_get_extmarks(0, ns, 0, -1, {})[1][1]
      api.nvim_buf_del_extmark(0, ns, id)
      api.nvim_buf_set_extmark(0, ns, 3, 0, { id = id })
      feed('u')
      eq({ { 1, 0 }, { 3, 0 } }, anchors())
      feed('x')
      eq({ 'abc', 'ef', 'hi', 'kl' }, get_lines())
    end)

    it('redo skips an ID reused after undo and restores the other cursor #43518', function()
      cursors({ 'abc', 'def', 'ghi', 'jkl' })
      feed('iXY<Esc>u')
      local ns = api.nvim_create_namespace('nvim.multicursor')
      local id = api.nvim_buf_get_extmarks(0, ns, 0, -1, {})[1][1]
      api.nvim_buf_del_extmark(0, ns, id)
      api.nvim_buf_set_extmark(0, ns, 3, 0, { id = id })
      feed('<C-r>')
      eq({ { 1, 1 }, { 3, 0 } }, anchors())
      feed('x')
      eq({ 'XYabc', 'Xdef', 'Xghi', 'kl' }, get_lines())
    end)

    it('redo distinguishes cursors created in the change from replacements #43518', function()
      api.nvim_buf_set_lines(0, 0, -1, true, { '', 'ghi' })
      local ns = api.nvim_create_namespace('nvim.multicursor')
      local id = n.exec_lua(function(namespace)
        vim.api.nvim_buf_set_text(0, 0, 0, 0, 0, { 'abcdef' })
        vim.api.nvim_buf_set_extmark(0, namespace, 0, 2, {})
        return vim.api.nvim_buf_set_extmark(0, namespace, 0, 4, {})
      end, ns)
      feed('u')
      api.nvim_buf_del_extmark(0, ns, id)
      api.nvim_buf_set_extmark(0, ns, 1, 0, { id = id })
      feed('<C-r>')
      eq({ { 0, 2 }, { 1, 0 } }, anchors())
    end)

    it('redo (CTRL-R) restores the cursors to their post-edit positions', function()
      cursors({ 'aaa', 'bbb', 'ccc' }, 'QjQj$')
      feed('IX <Esc>')
      eq({ 'X aaa', 'X bbb', 'X ccc' }, get_lines())
      eq({ { 0, 1 }, { 1, 1 } }, anchors())
      feed('u')
      eq({ 'aaa', 'bbb', 'ccc' }, get_lines())
      eq({ { 0, 0 }, { 1, 0 } }, anchors())
      feed('<C-r>')
      eq({ 'X aaa', 'X bbb', 'X ccc' }, get_lines())
      -- Splice adjustment alone would drift the marks to col 2: the
      -- explicit post-session positions must be restored.
      eq({ { 0, 1 }, { 1, 1 } }, anchors())
      -- The primary restores to its recorded post-edit position too (the undo header's cursor is
      -- the PRE-change position, it serves undo), in sync with the mcursors.
      eq({ 3, 1 }, api.nvim_win_get_cursor(0))
      feed('x')
      eq({ 'Xaaa', 'Xbbb', 'Xccc' }, get_lines())
    end)

    it('uu undoes two cascaded edits step by step', function()
      cursors({ 'abc', 'def' }, 'Q')
      feed('jx')
      eq({ 'bc', 'ef' }, get_lines())
      feed('x')
      eq({ 'c', 'f' }, get_lines())
      feed('u')
      eq({ 'bc', 'ef' }, get_lines())
      feed('u')
      eq({ 'abc', 'def' }, get_lines())
      feed('<C-r><C-r>')
      eq({ 'c', 'f' }, get_lines())
      -- Counted undo (2u) likewise treats each cascade as one change.
      feed('2u')
      eq({ 'abc', 'def' }, get_lines())
    end)

    it('bulk undo across a live insert then a cascaded delete (one step each)', function()
      cursors({ 'aaa', 'bbb', 'ccc' }, 'QjQj0')
      feed('IX<Esc>') -- live insert at all cursors
      eq({ 'Xaaa', 'Xbbb', 'Xccc' }, get_lines())
      feed('x') -- cascaded delete at all cursors
      eq({ 'aaa', 'bbb', 'ccc' }, get_lines())
      feed('u') -- revert the delete everywhere
      eq({ 'Xaaa', 'Xbbb', 'Xccc' }, get_lines())
      feed('u') -- revert the insert everywhere
      eq({ 'aaa', 'bbb', 'ccc' }, get_lines())
      eq(3, fn.line('.')) -- primary placement after undoing a live insert
    end)

    it('one undo reverts a per-cursor newline-insert #41822', function()
      -- A newline shifts the line count between the per-cursor replays; single "u" restores it.
      cursors({ 'aa', 'bb', 'cc' }, 'Qjj')
      feed('A{<CR><Esc>') -- Append + newline at cursor (line 1) and primary (line 3).
      eq({ 'aa{', '', 'bb', 'cc{', '' }, get_lines())
      feed('u')
      eq({ 'aa', 'bb', 'cc' }, get_lines())
      feed('<C-r>')
      eq({ 'aa{', '', 'bb', 'cc{', '' }, get_lines())
      -- "o" opens the line before Insert starts: the range still covers it.
      clear_cursors()
      cursors({ 'aa', 'bb', 'cc' }, 'Qjj')
      feed('ox<Esc>')
      eq({ 'aa', 'x', 'bb', 'cc', 'x' }, get_lines())
      feed('u')
      eq({ 'aa', 'bb', 'cc' }, get_lines())
    end)

    it('empty insert-session does not add undo state #41883', function()
      cursors({ 'abc', 'def', 'ghi' }, 'Qj')
      local seq = fn.undotree().seq_last
      feed('i<Esc>')
      eq(seq, fn.undotree().seq_last)
      feed('a<Esc>') -- Move the cursors (records extmark undo), but don't edit.
      eq(seq, fn.undotree().seq_last)
      -- In a mapping the session shares the mapping's undo state: only its own entry is dropped.
      command('nnoremap <F5> xi<Esc>')
      feed('<F5>')
      eq({ 'bc', 'ef', 'ghi' }, get_lines())
      eq(seq + 1, fn.undotree().seq_last)
      feed('u')
      eq({ 'abc', 'def', 'ghi' }, get_lines())
      -- After an undo, the redo branch survives.
      feed('i<Esc>')
      eq(seq + 1, fn.undotree().seq_last)
      feed('<C-r>')
      eq({ 'bc', 'ef', 'ghi' }, get_lines())
    end)

    it('u/CTRL-R ping-pong toggles without drift', function()
      -- Repeated undo/redo of one cascade must stabilize (no extmark drift).
      cursors({ 'aaa', 'bbb', 'ccc' }, 'QjQ')
      feed('jx')
      eq({ 'aa', 'bb', 'cc' }, get_lines())
      for _ = 1, 2 do
        feed('u')
        eq({ 'aaa', 'bbb', 'ccc' }, get_lines())
        eq({ { 0, 0 }, { 1, 0 } }, anchors())
        feed('<C-r>')
        eq({ 'aa', 'bb', 'cc' }, get_lines())
        eq({ { 0, 0 }, { 1, 0 } }, anchors())
      end
    end)

    it('undo steps across the mc-enter boundary', function()
      -- Q is placement, not an edit: the undo tree spans pre-mc and in-mc
      -- edits with no extra step in between.
      fn.setline(1, { 'xxx', 'yyy' })
      feed('gg0x')
      eq({ 'xx', 'yyy' }, get_lines())
      feed('Q')
      feed('jx')
      eq({ 'x', 'yy' }, get_lines())
      feed('u')
      eq({ 'xx', 'yyy' }, get_lines())
      feed('u')
      eq({ 'xxx', 'yyy' }, get_lines())
    end)

    it('one u/CTRL-R reverts a whole macro (@q) cascade', function()
      -- "@x" cascades as ONE unit, so it is one undo block.
      fn.setreg('q', 'iX\027')
      cursors({ 'aaa', 'bbb' }, 'Qj')
      feed('@q')
      eq({ 'Xaaa', 'Xbbb' }, get_lines())
      feed('u')
      eq({ 'aaa', 'bbb' }, get_lines())
      feed('<C-r>')
      eq({ 'Xaaa', 'Xbbb' }, get_lines())
    end)

    it('u undoes a visual-mode cascade at all cursors', function()
      cursors({ 'abc def', 'ghi jkl' }, 'Qj')
      feed('viwd')
      eq({ ' def', ' jkl' }, get_lines())
      feed('u')
      eq({ 'abc def', 'ghi jkl' }, get_lines())
      -- The cursors are back at their pre-edit positions.
      feed('x')
      eq({ 'bc def', 'hi jkl' }, get_lines())
    end)

    it('g-/g+ (time-travel) exits multicursor mode', function()
      -- Out of scope forever (mcursor.md): time-travel jumps across cascade
      -- boundaries, where per-cursor state is meaningless: all cursors are
      -- removed instead.
      cursors({ 'aaa', 'bbb' }, 'Q')
      feed('jx')
      eq({ 'aa', 'bb' }, get_lines())
      eq(1, ncursors())
      feed('g-')
      eq(0, ncursors())
      eq({ 'aaa', 'bbb' }, get_lines()) -- one step back: the whole cascade
      feed('g+')
      eq(0, ncursors()) -- still out of multicursor mode
      eq({ 'aa', 'bb' }, get_lines())
      feed('Q') -- a new session starts cleanly
      eq(1, ncursors())
    end)

    it('u restores the buffer but NOT the registers (Vim parity)', function()
      -- Undo never restores registers.
      cursors({ 'foo x', 'bar y' }, 'Qj0')
      feed('diw') -- each cursor deletes its word into its own register
      eq({ ' x', ' y' }, get_lines())
      feed('u')
      eq({ 'foo x', 'bar y' }, get_lines())
      -- The primary's register still holds its deletion...
      eq('bar', fn.getreg('"'))
      -- ...and the per-cursor values persist too: exiting concatenates them
      -- (yank DWIM) as if the undo never happened.
      clear_cursors()
      eq('foo\nbar\n', fn.getreg('"'))
    end)
  end)

  describe('same-line cursors', function()
    it('two cursors on one line edit at their own columns', function()
      cursors({ 'abcdef' }, 'Q4l')
      feed('x')
      eq({ 'bcdf' }, get_lines())
      feed('x')
      eq({ 'cd' }, get_lines())
    end)

    it('linewise op with two cursors on one line applies once', function()
      pending('policy: dedup linewise ops for same-line cursors (mcursor.md)')
    end)

    it('coincident cursors merge', function()
      cursors({ 'aaa', 'bbb', 'ccc' }, 'QjQ')
      feed('q=')
      feed('9j') -- All cursors to the last line.
      feed('q=')
      feed('x') -- One deletion, not three.
      eq({ 'aaa', 'bbb', 'cc' }, get_lines())
    end)
  end)

  describe('multibyte', function()
    it('cursor highlight covers a double-width char', function()
      local screen = Screen.new(20, 4)
      cursors({ '日本語', '中文字' }, 'Qj')
      screen:expect([[
        {17:日}本語              |
        ^中文字              |
        {1:~                   }|
                            |
      ]])
    end)
  end)

  describe('terminal multiple-cursors protocol', function()
    local exec_lua = n.exec_lua

    before_each(function()
      -- Stub the UI channel: record emitted sequences instead of sending.
      exec_lua([[
        _G.sent = {}
        vim.api.nvim_ui_send = function(s)
          table.insert(_G.sent, s)
        end
      ]])
    end)

    --- Runs detect() and replies to its support query with the given TermResponse `sequence`.
    local function detect(sequence)
      exec_lua(([[
        require('vim._core.mcursor').detect({ chan = 1 })
        vim.api.nvim_exec_autocmds('TermResponse', {
          data = { sequence = %q, chan = 1 },
        })
      ]]):format(sequence))
    end

    it('enabled only if the terminal reply lists shape 29', function()
      detect('\027[>1;2;3 q') -- no shape 29
      -- The support query was sent, but no cursor updates follow.
      eq({ '\027[> q' }, exec_lua('return _G.sent'))
      feed('Q')
      exec_lua('vim.wait(10)')
      eq({ '\027[> q' }, exec_lua('return _G.sent'))
    end)

    it('displays multicursors as terminal cursors', function()
      local screen = Screen.new(30, 6)
      detect('\027[>1;2;3;29;30;40;100;101 q')

      cursors({ 'aaa', 'bbb', 'ccc' }, 'QjQ')
      exec_lua('vim.wait(10)') -- drain the scheduled refresh
      -- Clear-all, text color (30), cursor color (40), then positions (29).
      local sent = exec_lua('return _G.sent')
      t.matches(
        '^\027%[>0;4 q\027%[>30;2:%d+:%d+:%d+ q\027%[>40;2:%d+:%d+:%d+ q\027%[>29;2:1:1;2:2:1 q$',
        sent[#sent]
      )

      -- The cell-highlight fallback is suppressed (no {17:} on line 1).
      screen:expect([[
        aaa                           |
        ^bbb                           |
        ccc                           |
        {1:~                             }|*2
                                      |
      ]])

      -- Removing all cursors clears the terminal cursors.
      clear_cursors()
      exec_lua('vim.wait(10)')
      sent = exec_lua('return _G.sent')
      eq('\027[>0;4 q', sent[#sent])

      -- tty_cursors(false) restores the cell-highlight fallback.
      feed('Q')
      exec_lua("require('vim._core.mcursor').tty_cursors(false)")
      screen:expect([[
        aaa                           |
        {17:^b}bb                           |
        ccc                           |
        {1:~                             }|*2
                                      |
      ]])
    end)

    it('displays the cursors of every visible window (splits)', function()
      local _ = Screen.new(30, 9)
      detect('\027[>1;2;3;29;30;40;100;101 q')
      fn.setline(1, { 'aaa', 'bbb' })
      feed('gg0Q') -- cursor in buffer 1
      command('split | enew') -- top window: a second buffer
      fn.setline(1, { 'xxx', 'yyy' })
      feed('gg0Q') -- cursor in buffer 2
      exec_lua('vim.wait(10)')
      -- The last sequence draws BOTH cursors: buffer 2's in the focused top
      -- window, and buffer 1's in the (unfocused) bottom window.
      local sent = exec_lua('return _G.sent') ---@type string[]
      local seq = sent[#sent]
      local win1 = fn.win_getid(fn.winnr('j'))
      local pos1 = fn.screenpos(win1, 1, 1)
      t.ok(
        seq:find(('2:%d:%d'):format(pos1.row, pos1.col), 1, true) ~= nil,
        'buf1 cursor drawn',
        seq
      )
      local pos2 = fn.screenpos(0, 1, 1)
      t.ok(
        seq:find(('2:%d:%d'):format(pos2.row, pos2.col), 1, true) ~= nil,
        'buf2 cursor drawn',
        seq
      )
    end)
  end)

  describe("'operatorfunc' (g@)", function()
    it('VISUAL-mode surround ("S") cascades', function()
      -- Minimal vim-surround "S": VSurround is an Ex command plus a getchar()
      -- payload: `:<C-U>call <SID>opfunc(visualmode(),...)<CR>` + the wrap char.
      n.exec([=[
        function! VisualSurround() abort
          let c = nr2char(getchar())
          let [l1, c1] = getpos("'<")[1:2]
          let [l2, c2] = getpos("'>")[1:2]
          call setpos('.', [0, l2, c2, 0])
          exe "normal! a" . c
          call setpos('.', [0, l1, c1, 0])
          exe "normal! i" . c
        endfunction
        xnoremap <silent> S :<C-U>call VisualSurround()<CR>
      ]=])
      cursors({ 'foo one', 'bar two' }, 'Qj0')
      feed('viwS"')
      -- Each cursor's own word is wrapped (per-cursor extents, like "viwd").
      eq({ '"foo" one', '"bar" two' }, get_lines())
    end)

    it('surround plugin (w/ getchar() payload) cascades; one u/CTRL-R reverts', function()
      -- The op edits each cursor's region through :normal + register juggling (a full
      -- exec_normal() per cursor).
      n.exec(t_atom.minisurround_vim)
      cursors({ 'alpha beta', 'gamma delta', 'epsilon zeta' }, 'Qj0Qj0')
      atoms_start()
      feed('ysiw"')
      -- The atom is the redobuff plus the getchar()'d payload: the replayed
      -- opfunc reads the same wrap char.
      eq({ 'g@iw"' }, atoms_tail(1))
      eq({ '"alpha" beta', '"gamma" delta', '"epsilon" zeta' }, get_lines())
      -- The whole cascade (primary + replays) is ONE undo step: a single
      -- u/CTRL-R reverts or reapplies it at every cursor.
      feed('u')
      eq({ 'alpha beta', 'gamma delta', 'epsilon zeta' }, get_lines())
      feed('<C-r>')
      eq({ '"alpha" beta', '"gamma" delta', '"epsilon" zeta' }, get_lines())
    end)

    it('no-effect operator (aborted "ysa[") does not cascade', function()
      -- vim-surround "ysa[" whose surround char is <Esc>/CTRL-C: a redoable g@ whose opfunc does
      -- nothing. Its "a[" textobject jumps EVERY cursor to the same "[", so a cascade would
      -- collapse them (dedupe). No edit and no register write = no per-cursor effect: must not
      -- cascade.
      n.exec([[
        function! Noop(type) abort
          call getchar()
        endfunction
        function! NoopSetup() abort
          set operatorfunc=Noop
          return 'g@'
        endfunction
        nnoremap <expr> ,s NoopSetup()
      ]])
      fn.setline(1, { 'aaa', 'bbb', 'ccc', 'x [y] z' }) -- only line 4 has brackets
      feed('gg0Qj0') -- cursor on line 1, primary on line 2 (neither has brackets)
      feed(',sa[z') -- g@ + a[ jumps primary to line 4's "["; opfunc getchar()'s "z", does nothing
      eq(1, ncursors()) -- the cursor survives
    end)

    it('motion-only operator cascades during follow-mode #41612', function()
      -- The operator does not change text/registers; it only moves the cursor.
      n.exec_lua([[
        local function test_op(motion)
          if motion == nil then
            vim.o.operatorfunc = test_op
            return 'g@'
          end
          local pos = vim.pos.cursor()
          local line = vim.api.nvim_buf_get_lines(pos.buf, pos.row, pos.row + 1, false)[1]
          pos.col = #line
          vim.api.nvim_win_set_cursor(0, pos:to_cursor())
        end
        vim.keymap.set('n', 'gm', test_op, { expr = true })
      ]])
      cursors({ 'aaaa', 'bbbbb', 'cccccc' }, 'QjQj')
      feed('1q=')
      atoms_start()
      feed('gmil')
      eq({ { 0, 3 }, { 1, 4 } }, anchors())
      eq(6, fn.col('.'))
      -- Exactly one type=operator atom.
      eq(1, #atoms())
      eq_partial({
        type = 'operator',
        keys = 'g@il',
        lhs = 'gmil',
        operator = 'g@',
        changed = false,
        moved = true,
      }, atom_last())
    end)

    it('cursors placed inside the opfunc are live for the next typed cascade', function()
      -- Occurrence-operator pattern (vim-mode-plus "co{motion}", issue #21334): the 'operatorfunc'
      -- places a cursor at each occurrence of the word within the motion, then a following typed
      -- edit cascades to all of them. Rule: extmarks added from WITHIN an opfunc yield cursors the
      -- next command cascades to (the g@ itself does not cascade: adding cursors is a global op,
      -- like |v_Q| placement).
      n.exec_lua([==[
        _G.occur_opfunc = function()
          local ms = vim.fn.matchbufline('%', _G.occur_pat, vim.fn.line("'["), vim.fn.line("']"))
          vim.api.nvim_win_set_cursor(0, { ms[1].lnum, ms[1].byteidx })
          local ns = vim.api.nvim_create_namespace('nvim.multicursor')
          for i = 2, #ms do
            vim.api.nvim_buf_set_extmark(0, ns, ms[i].lnum - 1, ms[i].byteidx, {})
          end
        end
        vim.keymap.set('n', 'co', function()
          _G.occur_pat = ([[\<%s\>]]):format(vim.fn.expand('<cword>')) -- before g@ moves the cursor
          vim.o.operatorfunc = 'v:lua.occur_opfunc'
          return 'g@'
        end, { expr = true })
      ]==])
      fn.setline(1, { 'text a text', 'b text c' })
      api.nvim_win_set_cursor(0, { 1, 0 }) -- on the first "text"
      feed('coip') -- place a cursor at every "text" in the paragraph
      eq(2, ncursors()) -- 3 matches: primary + 2 multicursors
      feed('ciwWORD<Esc>') -- a typed edit cascades to the opfunc-placed cursors
      eq({ 'WORD a WORD', 'b WORD c' }, get_lines())
    end)
  end)

  describe(']C [C', function()
    local function cur()
      return { fn.line('.'), fn.col('.') - 1 }
    end

    -- The default mappings require the standard startup.
    before_each(function()
      n.clear({ args_rm = { '--cmd' } })
    end)

    it(']C scrolls the viewport to an off-screen cursor', function()
      local screen = Screen.new(30, 6)
      local lines = {} ---@type string[]
      for i = 1, 40 do
        lines[i] = ('line %d'):format(i)
      end
      fn.setline(1, lines)
      feed('gg0Q')
      add_cursor(0, { 30, 0 })
      feed(']C') -- jump to line 30: the viewport must follow
      eq(30, fn.line('.'))
      screen:expect({ any = 'ine 30' }) -- ("l" is under the painted cursor cell)
    end)

    it('cycle through the cursors, wrapping', function()
      cursors({ 'aaa', 'bbb', 'ccc', 'ddd' }, 'Q2jllQ')
      feed('gg0j')
      feed(']C')
      eq({ 3, 2 }, cur())
      eq({ { 0, 0 }, { 2, 2 } }, anchors())
      feed(']C') -- wraps
      eq({ 1, 0 }, cur())
      feed('2]C') -- count
      eq({ 1, 0 }, cur())
      feed('[C')
      eq({ 3, 2 }, cur())
      feed('[C')
      eq({ 1, 0 }, cur())
      feed(']CQ') -- "]CQ" removes the cursor it lands on.
      eq({ { 0, 0 } }, anchors())
      -- |mcursor-examples| mapping: ]C lays an egg before jumping.
      n.exec_lua([[
        local ns = vim.api.nvim_create_namespace('nvim.multicursor')
        vim.keymap.set('n', ']C', function()
          local row, col = vim.pos.cursor(0):to_extmark()
          vim.api.nvim_buf_set_extmark(0, ns, row, col, {})
          vim.cmd('normal! ]C')
        end)
      ]])
      feed(']C')
      eq({ 1, 0 }, cur())
      eq({ { 0, 0 }, { 2, 2 } }, anchors())
      feed(']C')
      eq({ 3, 2 }, cur())
      eq({ { 0, 0 }, { 2, 2 } }, anchors())
    end)

    it('does not move the other cursors in q= mode', function()
      cursors({ 'aaa', 'bbb', 'ccc' }, 'Qj')
      feed('q=')
      feed(']C')
      eq({ 1, 0 }, cur())
      eq({ { 0, 0 } }, anchors())
      feed('q=')
    end)

    it('beeps and does not move without cursors', function()
      fn.setline(1, { 'aaa' })
      feed('gg0')
      eq(0, fn.assert_beeps('normal! ]C'))
      eq({ 1, 0 }, cur())
    end)

    it('without a session, jumps to last-session cursors #42166', function()
      cursors({ 'aaa bbb', 'ccc ddd', 'eee fff' }, 'wQjQj')
      clear_cursors()
      feed('gg0]C')
      eq({ 1, 4 }, cur())
      feed(']C')
      eq({ 2, 4 }, cur())
      feed(']C') -- The previous primary-cursor position.
      eq({ 3, 4 }, cur())
      feed(']C') -- wraps
      eq({ 1, 4 }, cur())
      feed('[C') -- wraps
      eq({ 3, 4 }, cur())
      eq(0, ncursors()) -- Does not start a session.
      -- Works as an operator motion (no cascade).
      feed('gg0d]C')
      eq({ 'bbb', 'ccc ddd', 'eee fff' }, get_lines())
      -- Still not an operator motion during a session.
      feed('Q')
      eq(0, fn.assert_beeps('normal! d]C'))
      eq({ 'bbb', 'ccc ddd', 'eee fff' }, get_lines())
    end)

    it('without a session, skips a duplicate last-session primary-cursor position', function()
      cursors({ 'aaa', 'bbb', 'ccc' }, 'QjQ') -- The primary shares line 2 with a cursor.
      clear_cursors()
      feed('G0')
      feed('3]C') -- 2 positions (not 3): wraps around to line 1
      eq({ 1, 0 }, cur())
    end)
  end)

  describe('treesitter', function()
    it('incremental selections at each cursor #41716', function()
      -- The default ts "an"/"in" mappings: setpos("'<") + "gv" in Lua.
      clear({ args_rm = { '--cmd' } })
      command(n.nvim_set)
      command('colorscheme vim')
      command('hi MCursor guifg=Black guibg=LightGrey')
      local screen = Screen.new(30, 6)
      command('set filetype=lua')
      cursors({ 'foo(one, two)', 'bar(three, four)', 'baz(five, six)' }, 'ftQj0ffQj0fs')
      eq({ { 0, 9 }, { 1, 11 } }, anchors())
      eq({ 3, 10 }, api.nvim_win_get_cursor(0))
      feed('van')
      screen:expect([[
        foo(one, {17:two})                 |
        bar(three, {17:four})              |
        baz(five, {17:si^x})                |
        {1:~                             }|*2
        {5:-- VISUAL --}                  |
      ]])
      feed('an')
      screen:expect([[
        foo{17:(one, two)}                 |
        bar{17:(three, four)}              |
        baz{17:(five, six^)}                |
        {1:~                             }|*2
        {5:-- VISUAL --}                  |
      ]])
      -- TODO: "in" after "an": the primary selects the first child. #42000
      -- feed('in')
      -- screen:expect([[
      --   foo(one, {17:two})                 |
      --   bar(three, {17:four})              |
      --   baz(five, {17:si}^x)                |
      --   {1:~                             }|*2
      --   {5:-- VISUAL --}                  |
      -- ]])
      feed('cX')
      eq({ 'fooX', 'barX', 'bazX' }, get_lines())
      eq('i', fn.mode())
      feed('<Esc>')
      eq({ 'fooX', 'barX', 'bazX' }, get_lines())

      clear_cursors()
      cursors({ 'foo(one, two)', 'bar(three, four)', 'baz(five, six)' }, 'ftQj0ffQj0fs')
      feed('canX')
      eq({ 'foo(one, X)', 'bar(three, X)', 'baz(five, X)' }, get_lines())
      eq('i', fn.mode())
      feed('<Esc>')
      eq({ 'foo(one, X)', 'bar(three, X)', 'baz(five, X)' }, get_lines())
    end)

    it('markdown highlighting survives a live insert', function()
      n.exec_lua([[
        -- Large, injection-heavy buffer: multi-slice ASYNC parses (the
        -- crash lived in a resumed parse's external scanner).
        local lines = {}
        for i = 1, 800 do
          vim.list_extend(lines, {
            ('# Section %d'):format(i),
            '',
            '- item with `code` and *emphasis*',
            '  - nested [link](http://x)',
            '',
            '```lua',
            'local x = ' .. i,
            '```',
            '',
          })
        end
        vim.api.nvim_buf_set_lines(0, 0, -1, true, lines)
        vim.treesitter.start(0, 'markdown')
      ]])
      feed('gg0Q2jQ2jQ4j')
      feed('A')
      for c in ('hello world'):gmatch('.') do
        feed(c)
        n.poke_eventloop()
      end
      feed('<Esc>')
      feed('u')
      feed('<C-r>')
      n.assert_alive()
    end)
  end)

  describe('clipboard', function()
    local function fake_clipboard_provider()
      n.exec_lua([[
        _G.copies, _G.pastes = 0, 0
        _G.content = {}
        vim.g.clipboard = {
          name = 'test',
          copy = {
            ['+'] = function(lines)
              _G.copies = _G.copies + 1
              _G.content = lines
            end,
          },
          paste = {
            ['+'] = function()
              _G.pastes = _G.pastes + 1
              return _G.content
            end,
          },
        }
      ]])
    end

    it('clipboard=unnamedplus: no crash after jumping to an empty line', function()
      fake_clipboard_provider()
      command('set clipboard=unnamedplus')
      cursors({ '', 'aa' }, 'QjQ') -- Cursors on both lines, primary on the non-empty line.
      feed(']C') -- Make the empty-line cursor primary.
      feed('C')
      n.assert_alive()
      feed('<Esc>')
      eq({ '', '' }, get_lines())
    end)

    it('clipboard: implicit clipboard=unnamed[plus], explicit "+', function()
      fake_clipboard_provider()

      local function provider()
        return n.exec_lua('return { _G.copies, _G.pastes, _G.content }')
      end

      -- Implicit clipboard (clipboard=unnamed[plus]) is ignored during cascade.
      -- On multicursor exit, the unnamed (") join is written to the clipboard.
      command('set clipboard=unnamedplus')
      cursors({ 'aa bb', 'cc dd', 'ee ff' })
      feed('dw')
      eq({ 'bb', 'dd', 'ff' }, get_lines())
      -- Clipboard provider was updated only by the primary's "dw". Not cascaded.
      eq({ 1, 0, { 'ee ' } }, provider())
      feed('p') -- Pastes unnamed reg (not clipboard) per-cursor.
      eq({ 'baa b', 'dcc d', 'fee f' }, get_lines())
      eq({ 1, 1, { 'ee ' } }, provider())
      clear_cursors() -- Exit: the joined yank is written to the clipboard.
      eq({ 2, 1, { 'aa ', 'cc ', 'ee ', '' } }, provider())

      -- Explicit clipboard "+".
      command('set clipboard=')
      cursors({ 'aa', 'bb' }, 'Qj0')
      feed('"+yy') -- Explicit "+: writes the primary's yank to the clipboard.
      eq({ 3, 1, { 'bb', '' } }, provider())
      feed('"+p') -- Explicit "+: pastes the primary's clipboard at every cursor.
      eq({ 'aa', 'bb', 'bb', 'bb' }, get_lines())
      eq({ 3, 2, { 'bb', '' } }, provider())
      clear_cursors()
      eq({ 3, 2, { 'bb', '' } }, provider())
    end)
  end)

  describe('UI integration', function()
    it('cursor positions are pushed to UIs (win_extmark)', function()
      local screen = Screen.new(30, 5)
      cursors({ 'aaa', 'bbb', 'ccc' }, 'QjlQj')
      local ns = api.nvim_create_namespace('nvim.multicursor')
      local marks = api.nvim_buf_get_extmarks(0, ns, 0, -1, {})
      eq(2, #marks)
      screen:expect({
        grid = [[
        {17:a}aa                           |
        b{17:b}b                           |
        c^cc                           |
        {1:~                             }|
                                      |
      ]],
        extmarks = {
          [2] = {
            { 1000, ns, marks[1][1], 0, 0 },
            { 1000, ns, marks[2][1], 1, 1 },
          },
        },
      })
    end)

    it('showcmd area shows the cursor count ("N×"), also with ui2', function()
      local screen ---@type test.functional.ui.screen
      for _, ui2 in ipairs({ false, true }) do
        clear()
        command('hi MCursor guifg=Black guibg=LightGrey')
        screen = Screen.new(30, 5)
        command('set showcmd') -- the test env defaults to 'noshowcmd'
        if ui2 then
          n.exec_lua([[require('vim._core.ui2').enable({})]])
        end
        cursors({ 'aaa', 'bbb', 'ccc' }, 'Q')
        screen:expect({ any = '1×' })
        feed('jQ')
        screen:expect({ any = '2×' })
        feed('q=') -- Follow mode: "=" prefix.
        feed('l') -- Tickle showcmd redraw.
        screen:expect({ any = '=2×' })
        feed('q=') -- Follow mode off.
        feed('h') --  Tickle showcmd redraw.
        clear_cursors() -- cleared with the cursors
        feed('<Esc>') -- the indicator refreshes on the next command
        screen:expect({ none = '×' })
      end

      -- ui2 redraws on 'showcmd', which should only update AFTER cascade, not during. #42081 #41659
      n.exec_lua(function()
        _G.seen = {}
        local ns = vim.api.nvim_create_namespace('nvim.multicursor.cursor')
        vim.ui_attach(vim.api.nvim_create_namespace('test'), { ext_messages = true }, function(ev)
          if ev == 'msg_showcmd' then
            -- Buffer text, cursor column, and selection-end columns.
            local ends = vim.tbl_map(function(m)
              return m[3]
            end, vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, {}))
            _G.seen[#_G.seen + 1] = ('%s %d %s'):format(
              table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, true), ','),
              vim.fn.col('.') - 1,
              table.concat(ends, ',')
            )
          end
        end)
      end)
      clear_cursors()
      cursors({ 'aaa', 'bbb', 'ccc' }, 'QjQjQ')
      screen:expect({ any = '3×' }) -- Input processed, before resetting `seen`.
      n.exec_lua('_G.seen = {}')
      feed('rx')
      screen:expect([[
        {17:x}aa                           |
        {17:x}bb                           |
        {17:^x}cc                           |
        {1:~                             }|
                            3×        |
      ]])
      eq({ 'aaa,bbb,ccc 0 ', 'xaa,xbb,xcc 0 ' }, n.exec_lua('return _G.seen'))
      n.exec_lua('_G.seen = {}')
      feed('vl')
      screen:expect([[
        {17:xa}a                           |
        {17:xb}b                           |
        {17:x^c}c                           |
        {1:~                             }|
        {5:-- VISUAL --}        3× 2      |
      ]])
      eq(
        { 'xaa,xbb,xcc 0 0,0,0', 'xaa,xbb,xcc 1 1,1,1', 'xaa,xbb,xcc 1 1,1,1' },
        n.exec_lua('return _G.seen')
      )
    end)
  end)

  describe('workflows', function()
    it('follow-once mapping', function()
      n.exec_lua([[
        vim.keymap.set('n', 'q-', function()
          vim.cmd('normal! 1q=')
          vim.api.nvim_create_autocmd('CmdAtom', {
            callback = function(ev)
              if ev.data.lhs == 'q-' then
                return
              end
              vim.cmd('normal! 2q=')
              return true
            end,
          })
        end)
      ]])
      cursors({ '  aaa', '  bbb', '  ccc' })
      feed('q-')
      feed('^') -- Cascades: every cursor moves to the first non-blank.
      eq({ { 0, 2 }, { 1, 2 } }, anchors())
      feed('l') -- Follow already ended: primary only.
      eq({ { 0, 2 }, { 1, 2 } }, anchors())
      eq(4, fn.col('.'))
    end)

    it('place a cursor at a range of quickfix items: :cdo normal! Q', function()
      fn.setline(1, { 'aaa', 'bbb', 'ccc', 'ddd' })
      fn.setqflist({
        { bufnr = fn.bufnr(''), lnum = 1, col = 1 },
        { bufnr = fn.bufnr(''), lnum = 2, col = 1 },
        { bufnr = fn.bufnr(''), lnum = 4, col = 1 },
      })
      command('cdo normal! Q')
      eq(3, ncursors())
      feed('3G0') -- Move the primary off the last item's cursor (it would double-apply).
      feed('x')
      eq({ 'aa', 'bb', 'cc', 'dd' }, get_lines())
      -- A range addresses quickfix items: cursors on items 2-3 only.
      clear_cursors()
      command('2,3cdo normal! Q')
      eq(2, ncursors())
    end)

    it('CTRL-X/CTRL-A apply at each cursor; g CTRL-A is the counter', function()
      cursors({ 'x = 5', 'y = 5' }, 'Qj')
      feed('<C-x>')
      eq({ 'x = 4', 'y = 4' }, get_lines())
      feed('<C-a>')
      eq({ 'x = 5', 'y = 5' }, get_lines())
      -- g_CTRL-A inserts counter at the cursor positions.
      feed('g<C-a>')
      eq({ 'x = 15', 'y = 25' }, get_lines())
    end)

    it('typeahead behind the cascade-triggering key is not consumed by replays', function()
      -- Batch input: "x" cascades; queued "yy" must survive the replays (save_current_state), then
      -- cascade (per-cursor registers prove the yank ran at both cursors).
      cursors({ 'abc', 'def' }, 'Qj')
      feed('xyy')
      eq({ 'bc', 'ef' }, get_lines())
      feed('p')
      eq({ 'bc', 'bc', 'ef', 'ef' }, get_lines())
    end)

    it('x then p at EOL on lines of different lengths', function()
      -- Jagged EOL: each cursor deletes last char into its own register, then pastes at its own
      -- (shorter) EOL.
      fn.setline(1, { 'abc', 'de' })
      feed('gg$Q')
      feed('j$')
      feed('x')
      eq({ 'ab', 'd' }, get_lines())
      feed('p')
      eq({ 'abc', 'de' }, get_lines())
    end)

    it('type=excmd CmdAtoms are emit-only, ":s" does not cascade', function()
      -- cmdline payloads are captured but never cascaded: only the primary's ":s" runs.
      cursors({ 'foo', 'foo' }, 'Qj')
      atoms_start()
      feed(':s/o/O/<CR>')
      eq({ 'foo', 'fOo' }, get_lines())
      local ev = atoms()[#atoms()]
      eq('excmd', ev.type)
      eq('s/o/O/', ev.text)
    end)
  end)

  describe('@ (macro replay)', function()
    it('cascades at each cursor', function()
      fn.setline(1, { 'aaa', 'bbb', 'ccc' })
      feed('gg0qqxq') -- record "x"; line 1 becomes "aa"
      feed('jQ')
      feed('j0')
      feed('@q')
      eq({ 'aa', 'bb', 'cc' }, get_lines())
      -- "@@" repeats, still cascading.
      feed('@@')
      eq({ 'aa', 'b', 'c' }, get_lines())
      -- A macro with an insert session cascades too.
      clear_cursors()
      api.nvim_buf_set_lines(0, 0, -1, true, { 'aaa', 'bbb', 'ccc' })
      feed('gg0qwA!<Esc>q') -- record "A!<Esc>"; line 1 becomes "aaa!"
      feed('jQ')
      feed('j0')
      feed('@w')
      eq({ 'aaa!', 'bbb!', 'ccc!' }, get_lines())
      -- A count applies at each cursor.
      clear_cursors()
      api.nvim_buf_set_lines(0, 0, -1, true, { 'aaaa', 'bbbb', 'cccc' })
      feed('gg0')
      feed('jQ')
      feed('j0')
      feed('2@q') -- the "x" macro, twice per cursor
      eq({ 'aaaa', 'bb', 'cc' }, get_lines())
    end)

    it('from a cursorless buffer, cascades in the buffer it enters', function()
      -- Capture starts before the macro runs (buffer unknown). A macro typed where there are no
      -- cursors, cascades in the buffer it navigates into, like a mapping.
      command('set hidden')
      cursors({ 'aaa', 'bbb' }, 'jQk') -- buf1: primary on line 1, cursor on line 2.
      command('vsplit | enew') -- buf2: no cursors.
      fn.setreg('q', k('<C-w>px'))
      feed('@q')
      eq({ 'aa', 'bb' }, get_lines())
    end)
  end)

  describe('CmdAtom', function()
    it('fires for a cascaded operation', function()
      cursors({ 'aaa', 'bbb' }, 'Q')
      atoms_start()
      feed('jx')
      -- Atom shape: see cmdatom_spec. With cursors: no extra atoms from the cascade replays.
      eq({ 'j', 'dl' }, atoms_tail(2))
      -- A yank cascades (per-cursor registers) but does not edit.
      feed('yy')
      eq(false, atoms()[#atoms()].changed)
    end)

    it('non-edit operator (zfap) cascades; fold toggles (za) do not', function()
      fn.setline(1, { 'aa', 'aa', '', 'bb', 'bb', '' })
      feed('4G0Q')
      feed('gg0')
      atoms_start()
      feed('zfap')
      -- With cursors: the cascade adds no atoms. (Atom shape is covered in cmdatom_spec.)
      eq({ 'zfap' }, atoms_tail(1))
      -- The fold operator cascades: each cursor folds its own paragraph.
      eq({ { 1, 3 }, { 4, 6 } }, {
        { fn.foldclosed(1), fn.foldclosedend(1) },
        { fn.foldclosed(4), fn.foldclosedend(4) },
      })
      feed('za')
      eq({ 'za' }, atoms_tail(1))
      -- Fold toggles are view state: emitted, not cascaded.
      eq({ -1, 4 }, { fn.foldclosed(1), fn.foldclosed(4) })
    end)

    it('records q= motions', function()
      cursors({ 'abcd', 'efgh' }, 'Qj')
      atoms_start()
      feed('q=')
      feed('l')
      feed('l')
      feed('q=')
      eq({ 'q=', 'l', 'l', 'q=' }, atoms_tail(4))
      eq('motion', atoms()[#atoms() - 1].type)
    end)
  end)

  describe('programmatic edits', function()
    it('API edits do not cascade; they shift the cursors, which then track', function()
      -- Extmarks are authoritative: the cascade re-queries positions, so an interleaved API edit
      -- just shifts where the replays land.
      cursors({ 'aaa', 'bbb', 'ccc' })
      n.exec_lua("vim.api.nvim_buf_set_lines(0, 0, 0, true, { 'zzz' })")
      eq({ 'zzz', 'aaa', 'bbb', 'ccc' }, get_lines())
      feed('x')
      eq({ 'zzz', 'aa', 'bb', 'cc' }, get_lines())
    end)

    it('TextChanged autocmd editing the buffer does not re-cascade', function()
      fn.setline(1, { 'top', 'aaa', 'bbb' })
      feed('2G0Q')
      feed('j')
      n.exec_lua([[
        _G.fired = 0
        vim.api.nvim_create_autocmd('TextChanged', {
          callback = function()
            _G.fired = _G.fired + 1
            if _G.fired == 1 then
              vim.api.nvim_buf_set_text(0, 0, 0, 0, 0, { 'X' })
            end
          end,
        })
      ]])
      feed('x')
      n.poke_eventloop()
      eq({ 'Xtop', 'aa', 'bb' }, get_lines())
      -- Once for the whole cascade + once for the autocmd's own API edit.
      -- Not once per cursor, and the autocmd edit did not cascade.
      eq(2, n.exec_lua('return _G.fired'))
    end)

    it('replacing the whole buffer via API does not crash the cascade', function()
      cursors({ 'aaa', 'bbb', 'ccc' })
      n.exec_lua("vim.api.nvim_buf_set_lines(0, 0, -1, true, { 'fresh', 'stuff' })")
      -- The cursor lines are gone: both marks collapse to the edit boundary (past the last line),
      -- where they merge/dedupe into one cursor; its replay clamps onto the last line.
      feed('x')
      eq({ 'fresh', 'uff' }, get_lines())
      eq(0, ncursors())
    end)

    it(':normal! never cascades (programmatic input)', function()
      cursors({ 'aaa', 'bbb' }, 'Qj')
      atoms_start()
      command('normal! x') -- Programmatic, no cascade (primary only).
      eq({ 'aaa', 'bb' }, get_lines())
      command('normal! viwd') -- The entire Visual op is programmatic, not just selection.
      eq({ 'aaa', '' }, get_lines())
      eq({}, atoms())
      feed('u')
      feed('x') -- User input, cascades.
      eq({ 'aa', 'b' }, get_lines())
    end)
  end)

  it('vim.on_key() sees replayed keys (v:cascading), not internal keys', function()
    cursors({ 'aaa', 'bbb', 'ccc' })
    n.exec_lua(function()
      _G.keys = { [true] = {}, [false] = {} }
      vim.on_key(function(key)
        table.insert(_G.keys[vim.v.cascading], key)
      end)
    end)
    local function keys(cascading)
      return n.exec_lua(function(c)
        return table.concat(_G.keys[c])
      end, cascading)
    end
    -- Not the Visual preview (fake selections) at the cursors.
    feed('viw')
    eq('viw', keys(false))
    eq('', keys(true))
    feed('d')
    eq({ '', '', '' }, get_lines())
    eq('viwd', keys(false))
    eq('viwdviwd', keys(true))
    -- Nor the "zq" steps.
    api.nvim_buf_set_lines(0, 0, -1, true, { 'aa bb cc' })
    clear_cursors()
    feed('0zqw')
    eq('viwd0zqw', keys(false))
  end)
end)
