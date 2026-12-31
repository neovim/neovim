local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local Screen = require('test.functional.ui.screen')

local describe, it, before_each = t.describe, t.it, t.before_each
local assert_visible = n.assert_visible
local assert_alive = n.assert_alive
local dedent = t.dedent
local eq = t.eq
local neq = t.neq
local eval = n.eval
local exec = n.exec
local feed = n.feed
local clear = n.clear
local matches = t.matches
local api = n.api
local pcall_err = t.pcall_err
local fn = n.fn
local expect = n.expect
local command = n.command
local exec_lua = n.exec_lua
local retry = t.retry
local source = n.source
local request = n.request

describe('autocmd', function()
  before_each(clear)

  it(':tabnew, :split, :close events order, <afile>', function()
    local expected = {
      { 'WinLeave', '' },
      { 'TabLeave', '' },
      { 'WinEnter', '' },
      { 'TabNew', 'testfile1' }, -- :tabnew
      { 'TabEnter', '' },
      { 'BufLeave', '' },
      { 'BufEnter', 'testfile1' }, -- :split
      { 'WinLeave', 'testfile1' },
      { 'WinEnter', 'testfile1' },
      { 'WinLeave', 'testfile1' },
      { 'WinClosed', '1002' }, -- :close, WinClosed <afile> = window-id
      { 'WinEnter', 'testfile1' },
      { 'WinLeave', 'testfile1' }, -- :bdelete
      { 'WinEnter', 'testfile1' },
      { 'BufLeave', 'testfile1' },
      { 'BufEnter', 'testfile2' },
      { 'WinClosed', '1000' },
    }
    command('let g:evs = []')
    command('autocmd BufEnter * :call add(g:evs, ["BufEnter", expand("<afile>")])')
    command('autocmd BufLeave * :call add(g:evs, ["BufLeave", expand("<afile>")])')
    command('autocmd TabEnter * :call add(g:evs, ["TabEnter", expand("<afile>")])')
    command('autocmd TabLeave * :call add(g:evs, ["TabLeave", expand("<afile>")])')
    command('autocmd TabNew   * :call add(g:evs, ["TabNew", expand("<afile>")])')
    command('autocmd WinEnter * :call add(g:evs, ["WinEnter", expand("<afile>")])')
    command('autocmd WinLeave * :call add(g:evs, ["WinLeave", expand("<afile>")])')
    command('autocmd WinClosed * :call add(g:evs, ["WinClosed", expand("<afile>")])')
    command('tabnew testfile1')
    command('split')
    command('close')
    command('new testfile2')
    command('bdelete 1')
    eq(expected, eval('g:evs'))
  end)

  it('first edit causes BufUnload on NoName', function()
    local expected = {
      { 'BufUnload', '' },
      { 'BufDelete', '' },
      { 'BufWipeout', '' },
      { 'BufEnter', 'testfile1' },
    }
    command('let g:evs = []')
    command('autocmd BufEnter * :call add(g:evs, ["BufEnter", expand("<afile>")])')
    command('autocmd BufDelete * :call add(g:evs, ["BufDelete", expand("<afile>")])')
    command('autocmd BufLeave * :call add(g:evs, ["BufLeave", expand("<afile>")])')
    command('autocmd BufUnload * :call add(g:evs, ["BufUnload", expand("<afile>")])')
    command('autocmd BufWipeout * :call add(g:evs, ["BufWipeout", expand("<afile>")])')
    command('edit testfile1')
    eq(expected, eval('g:evs'))
  end)

  it('WinClosed is non-recursive', function()
    command('let g:triggered = 0')
    command('autocmd WinClosed * :let g:triggered+=1 | :bdelete 2')
    command('new testfile2')
    command('new testfile3')

    -- All 3 buffers are visible.
    assert_visible(1, true)
    assert_visible(2, true)
    assert_visible(3, true)

    -- Trigger WinClosed, which also deletes buffer/window 2.
    command('bdelete 1')

    -- Buffers 1 and 2 were closed but WinClosed was triggered only once.
    eq(1, eval('g:triggered'))
    assert_visible(1, false)
    assert_visible(2, false)
    assert_visible(3, true)
  end)

  it('WinClosed closing another window does not abort :only', function()
    command('edit testfile1')
    command('split')
    local w1 = eval('win_getid()')
    command('split')
    local w2 = eval('win_getid()')
    command('split')
    exec_lua(function(w1_, w2_)
      vim.api.nvim_create_autocmd('WinClosed', {
        callback = function(ev)
          if tonumber(ev.match) == w2_ and vim.api.nvim_win_is_valid(w1_) then
            vim.api.nvim_win_close(w1_, true)
          end
        end,
      })
      vim.cmd('only!')
    end, w1, w2)
    eq(1, #api.nvim_list_wins())
  end)

  it('WinClosed from a different tabpage', function()
    command('let g:evs = []')
    command('edit tesfile1')
    command('autocmd WinClosed <buffer> :call add(g:evs, ["WinClosed", expand("<abuf>")])')
    local buf1 = eval("bufnr('%')")
    command('new')
    local buf2 = eval("bufnr('%')")
    command(
      'autocmd WinClosed <buffer> :call add(g:evs, ["WinClosed", expand("<abuf>")])'
        -- Attempt recursion.
        .. ' | bdelete '
        .. buf2
    )
    command('tabedit testfile2')
    command('tabedit testfile3')
    command('bdelete ' .. buf2)
    -- Non-recursive: only triggered once.
    eq({
      { 'WinClosed', '2' },
    }, eval('g:evs'))
    command('bdelete ' .. buf1)
    eq({
      { 'WinClosed', '2' },
      { 'WinClosed', '1' },
    }, eval('g:evs'))
  end)

  it('WinClosed from root directory', function()
    command('cd /')
    command('let g:evs = []')
    command('autocmd WinClosed * :call add(g:evs, ["WinClosed", expand("<afile>")])')
    command('new')
    command('close')
    eq({
      { 'WinClosed', '1001' },
    }, eval('g:evs'))
  end)

  it('v:vim_did_enter is 1 after VimEnter', function()
    eq(1, eval('v:vim_did_enter'))
  end)

  it('deferred events execute before the next (pending) key', function()
    api.nvim_buf_set_lines(0, 0, -1, true, { 'abcdef' })

    -- :startinsert takes effect before the pending "hi".
    command('autocmd MarkSet a ++once startinsert')
    feed('mahi<Esc>')
    eq('hiabcdef', fn.getline('.'))

    -- Mapping = one undo block, even if a deferred event executes between the mapping cmds.
    command('nnoremap <F6> xmbx')
    command('autocmd MarkSet b let g:line = getline(".")')
    feed('<F6>u')
    eq({ 'habcdef', 'hiabcdef' }, { eval('g:line'), fn.getline('.') })

    -- Handler that queues its own event does not block input.
    command('autocmd MarkSet z mark z')
    feed('mz:autocmd! MarkSet<CR>x')
    eq('habcdef', fn.getline('.'))

    -- OptionSet 'modified'.
    command('set nomodified | autocmd OptionSet modified let g:line = getline(".")')
    feed('0xx')
    eq({ 'abcdef', 'bcdef' }, { eval('g:line'), fn.getline('.') })

    -- v:prevcount is the count of the previous cmd, not of the deferred event.
    command('autocmd MarkSet c :')
    feed('3mc:let g:prevcount = v:prevcount<CR>')
    eq(3, eval('g:prevcount'))

    -- Screen is updated before a (slow) handler executes.
    local screen = Screen.new(20, 3)
    local path = t.tmpname(false)
    n.exec_lua(function(path_)
      vim.api.nvim_create_autocmd('MarkSet', {
        pattern = 'd',
        callback = function()
          for _ = 1, 3000 do -- Wait until `path` exists.
            if vim.uv.fs_stat(path_) then
              break
            end
            vim.uv.sleep(10)
          end
        end,
      })
    end, path)
    feed('xmd')
    screen:expect([[
      ^cdef                |
      {1:~                   }|
                          |
    ]])
    t.write_file(path, '')
    n.poke_eventloop()
    os.remove(path)
  end)

  describe('BufLeave autocommand', function()
    it('can wipe out the buffer created by :edit which triggered autocmd', function()
      api.nvim_set_option_value('hidden', true, {})
      api.nvim_buf_set_lines(0, 0, 1, false, {
        'start of test file xx',
        'end of test file xx',
      })

      command('autocmd BufLeave * bwipeout yy')
      eq(
        'Vim(edit):E143: Autocommands unexpectedly deleted new buffer yy',
        pcall_err(command, 'edit yy')
      )

      expect([[
        start of test file xx
        end of test file xx]])
    end)
  end)

  it('++once', function() -- :help autocmd-once
    --
    -- ":autocmd … ++once" executes its handler once, then removes the handler.
    --
    local expected = {
      'Many1',
      'Once1',
      'Once2',
      'Many2',
      'Once3',
      'Many1',
      'Many2',
      'Many1',
      'Many2',
    }
    command('let g:foo = []')
    command('autocmd TabNew * :call add(g:foo, "Many1")')
    command('autocmd TabNew * ++once :call add(g:foo, "Once1")')
    command('autocmd TabNew * ++once :call add(g:foo, "Once2")')
    command('autocmd TabNew * :call add(g:foo, "Many2")')
    command('autocmd TabNew * ++once :call add(g:foo, "Once3")')
    eq(
      dedent([[

       --- Autocommands ---
       TabNew
           *         :call add(g:foo, "Many1")
                     :call add(g:foo, "Once1")
                     :call add(g:foo, "Once2")
                     :call add(g:foo, "Many2")
                     :call add(g:foo, "Once3")]]),
      fn.execute('autocmd Tabnew')
    )
    command('tabnew')
    command('tabnew')
    command('tabnew')
    eq(expected, eval('g:foo'))
    eq(
      dedent([[

       --- Autocommands ---
       TabNew
           *         :call add(g:foo, "Many1")
                     :call add(g:foo, "Many2")]]),
      fn.execute('autocmd Tabnew')
    )

    --
    -- ":autocmd … ++once" handlers can be deleted.
    --
    expected = {}
    command('let g:foo = []')
    command('autocmd TabNew * ++once :call add(g:foo, "Once1")')
    command('autocmd! TabNew')
    command('tabnew')
    eq(expected, eval('g:foo'))

    --
    -- ":autocmd … <buffer> ++once ++nested"
    --
    expected = {
      'OptionSet-Once',
      'CursorMoved-Once',
    }
    command('let g:foo = []')
    command('autocmd OptionSet binary ++nested ++once :call add(g:foo, "OptionSet-Once")')
    command(
      'autocmd CursorMoved <buffer> ++once ++nested setlocal binary|:call add(g:foo, "CursorMoved-Once")'
    )
    command("put ='foo bar baz'")
    feed('0llhlh')
    eq(expected, eval('g:foo'))

    --
    -- :autocmd should not show empty section after ++once handlers expire.
    --
    expected = {
      'Once1',
      'Once2',
    }
    command('let g:foo = []')
    command('autocmd! TabNew') -- Clear all TabNew handlers.
    command('autocmd TabNew * ++once :call add(g:foo, "Once1")')
    command('autocmd TabNew * ++once :call add(g:foo, "Once2")')
    command('tabnew')
    eq(expected, eval('g:foo'))
    eq(
      dedent([[

       --- Autocommands ---]]),
      fn.execute('autocmd Tabnew')
    )

    --
    -- :autocmd does not recursively call ++once Lua handlers.
    --
    exec_lua [[vim.g.count = 0]]
    eq(0, eval('g:count'))
    exec_lua [[
      vim.api.nvim_create_autocmd('User', {
        once = true,
        pattern = nil,
        callback = function()
          vim.g.count = vim.g.count + 1
          vim.api.nvim_exec_autocmds('User', { pattern = nil })
        end,
      })
      vim.api.nvim_exec_autocmds('User', { pattern = nil })
    ]]
    eq(1, eval('g:count'))
  end)

  it('internal `aucmd_win` window', function()
    -- Nvim uses a special internal window `aucmd_win` to execute certain
    -- actions for an invisible buffer (:help E813).
    -- Check redrawing (never shown) and API access to this window.

    local screen = Screen.new(50, 10)

    source([[
      function! Doit()
        let g:winid = nvim_get_current_win()
        redraw!
        echo getchar()
        " API functions work when aucmd_win is in scope
        let g:had_value = has_key(w:, "testvar")
        call nvim_win_set_var(g:winid, "testvar", 7)
        let g:test = w:testvar
      endfunction
      set hidden
      " add dummy text to not discard the buffer
      call setline(1,"bb")
      autocmd User <buffer> call Doit()
    ]])
    screen:expect([[
      ^bb                                                |
      {1:~                                                 }|*8
                                                        |
    ]])

    feed(':enew | doautoall User<cr>')
    screen:expect([[
                                                        |
      {1:~                                                 }|*8
      :enew | doautoall User                            |
    ]])

    feed('<cr>')
    screen:expect([[
      ^                                                  |
      {1:~                                                 }|*8
      13                                                |
    ]])
    eq(7, eval('g:test'))

    -- API calls are blocked when aucmd_win is not in scope
    eq(
      'Vim(call):E5555: API call: Invalid window id: 1001',
      pcall_err(command, 'call nvim_set_current_win(g:winid)')
    )

    -- second time aucmd_win is needed, a different code path is invoked
    -- to reuse the same window, so check again
    command('let g:test = v:null')
    command('let g:had_value = v:null')
    feed(':doautoall User<cr>')
    screen:expect([[
                                                        |
      {1:~                                                 }|*8
      :doautoall User                                   |
    ]])

    feed('<cr>')
    screen:expect([[
      ^                                                  |
      {1:~                                                 }|*8
      13                                                |
    ]])
    -- win vars in aucmd_win should have been reset
    eq(0, eval('g:had_value'))
    eq(7, eval('g:test'))

    eq(
      'Vim(call):E5555: API call: Invalid window id: 1001',
      pcall_err(command, 'call nvim_set_current_win(g:winid)')
    )
  end)

  it('`aucmd_win` cannot be changed into a normal window #13699', function()
    local screen = Screen.new(50, 10)

    -- Create specific layout and ensure it's left unchanged.
    -- Use vim._with on a hidden buffer so aucmd_win is used.
    exec_lua [[
      vim.cmd "wincmd s | wincmd _"
      _G.buf = vim.api.nvim_create_buf(true, true)
      vim._with({buf = _G.buf}, function() vim.cmd "wincmd J" end)
    ]]
    screen:expect [[
      ^                                                  |
      {1:~                                                 }|*5
      {3:[No Name]                                         }|
                                                        |
      {2:[No Name]                                         }|
                                                        |
    ]]
    -- This used to crash after making aucmd_win a normal window via the above.
    exec_lua [[
      vim.cmd "tabnew | tabclose # | wincmd s | wincmd _"
      vim._with({buf = _G.buf}, function() vim.cmd "wincmd K" end)
    ]]
    assert_alive()
    screen:expect_unchanged()

    -- Also check with win_splitmove().
    exec_lua [[
      vim._with({buf = _G.buf}, function()
        vim.fn.win_splitmove(vim.fn.win_getid(), vim.fn.win_getid(1))
      end)
    ]]
    screen:expect_unchanged()

    -- Also check with nvim_win_set_config().
    matches(
      '^Failed to move window %d+ into split$',
      pcall_err(
        exec_lua,
        [[
          vim._with({buf = _G.buf}, function()
            vim.api.nvim_win_set_config(0, {
              vertical = true,
              win = vim.fn.win_getid(1)
            })
          end)
        ]]
      )
    )
    screen:expect_unchanged()

    -- Ensure splitting still works from inside the aucmd_win.
    exec_lua [[vim._with({buf = _G.buf}, function() vim.cmd "split" end)]]
    screen:expect [[
      ^                                                  |
      {1:~                                                 }|
      {3:[No Name]                                         }|
                                                        |
      {1:~                                                 }|
      {2:[Scratch]                                         }|
                                                        |
      {1:~                                                 }|
      {2:[No Name]                                         }|
                                                        |
    ]]

    -- After all of our messing around, aucmd_win should still be floating.
    -- Use :only to ensure _G.buf is hidden again (so the aucmd_win is used).
    eq(
      'editor',
      exec_lua [[
        vim.cmd "only"
        vim._with({buf = _G.buf}, function()
          _G.config = vim.api.nvim_win_get_config(0)
        end)
        return _G.config.relative
      ]]
    )

    -- aucmd_win is removed even if an autocmd splits it and then fails. #43200
    local win = api.nvim_get_current_win()
    command("autocmd BufFilePost * ++once let g:aucmd_win = win_getid() | split | throw 'fail'")
    eq(
      'BufFilePost Autocommands for "*": fail',
      pcall_err(exec_lua, 'vim.api.nvim_buf_set_name(_G.buf, "Xb")')
    )
    eq('unknown', fn.win_gettype(eval('g:aucmd_win')))
    eq({ 'col', { { 'leaf', fn.win_getid(1) }, { 'leaf', win } } }, fn.winlayout())
    eq(exec_lua('return _G.buf'), fn.winbufnr(1))
  end)

  it('cannot close `aucmd_win` in non-current tabpage', function()
    exec([[
      file Xa
      tabnew Xb
      call setline(1, 'foo')
      tabfirst
      autocmd BufWriteCmd Xb tablast | bwipe! Xa
    ]])
    eq(
      'BufWriteCmd Autocommands for "Xb": Vim(bwipeout):E813: Cannot close autocmd window',
      pcall_err(command, 'wall')
    )
    -- Sanity check: :bwipe failing to close all windows into Xa should keep it loaded.
    -- (So there's no risk of it being left unloaded inside a window)
    eq(1, eval('bufloaded("Xa")'))
  end)

  describe('closing last non-floating window in tab from `aucmd_win`', function()
    before_each(function()
      command('edit Xa.txt')
      command('tabnew Xb.txt')
      command('autocmd BufAdd Xa.txt 1close')
    end)

    it('gives E814 when there are no other floating windows', function()
      eq(
        'BufAdd Autocommands for "Xa.txt": Vim(close):E814: Cannot close window, only autocmd window would remain',
        pcall_err(command, 'doautoall BufAdd')
      )
    end)

    it('gives E814 when there are other floating windows', function()
      api.nvim_open_win(
        0,
        true,
        { width = 10, height = 10, relative = 'editor', row = 10, col = 10 }
      )
      eq(
        'BufAdd Autocommands for "Xa.txt": Vim(close):E814: Cannot close window, only autocmd window would remain',
        pcall_err(command, 'doautoall BufAdd')
      )
    end)
  end)

  it('closing `aucmd_win` using API gives E813', function()
    exec_lua([[
      vim.cmd('tabnew')
      _G.buf = vim.api.nvim_create_buf(true, true)
    ]])
    matches(
      'Vim:E813: Cannot close autocmd window$',
      pcall_err(
        exec_lua,
        [[
          vim._with({buf = _G.buf}, function()
            local win = vim.api.nvim_get_current_win()
            vim.api.nvim_win_close(win, true)
          end)
        ]]
      )
    )
    matches(
      'Vim:E813: Cannot close autocmd window$',
      pcall_err(
        exec_lua,
        [[
          vim._with({buf = _G.buf}, function()
            local win = vim.api.nvim_get_current_win()
            vim.cmd('tabnext')
            vim.api.nvim_win_close(win, true)
          end)
        ]]
      )
    )
    matches(
      'Vim:E813: Cannot close autocmd window$',
      pcall_err(
        exec_lua,
        [[
          vim._with({buf = _G.buf}, function()
            local win = vim.api.nvim_get_current_win()
            vim.api.nvim_win_hide(win)
          end)
        ]]
      )
    )
    matches(
      'Vim:E813: Cannot close autocmd window$',
      pcall_err(
        exec_lua,
        [[
          vim._with({buf = _G.buf}, function()
            local win = vim.api.nvim_get_current_win()
            vim.cmd('tabnext')
            vim.api.nvim_win_hide(win)
          end)
        ]]
      )
    )
  end)

  it(':doautocmd does not warn "No matching autocommands" #10689', function()
    local screen = Screen.new(32, 3)

    feed(':doautocmd User Foo<cr>')
    screen:expect {
      grid = [[
      ^                                |
      {1:~                               }|
      :doautocmd User Foo             |
    ]],
    }
    feed(':autocmd! SessionLoadPost<cr>')
    feed(':doautocmd SessionLoadPost<cr>')
    screen:expect {
      grid = [[
      ^                                |
      {1:~                               }|
      :doautocmd SessionLoadPost      |
    ]],
    }
  end)

  describe('v:event is readonly #18063', function()
    it('during ChanOpen event', function()
      command('autocmd ChanOpen * let v:event.info.id = 0')
      fn.jobstart({ 'cat' })
      retry(nil, nil, function()
        eq('E46: Cannot change read-only variable "v:event.info"', api.nvim_get_vvar('errmsg'))
      end)
    end)

    it('during ChanOpen event', function()
      command('autocmd ChanInfo * let v:event.info.id = 0')
      api.nvim_set_client_info('foo', {}, 'remote', {}, {})
      retry(nil, nil, function()
        eq('E46: Cannot change read-only variable "v:event.info"', api.nvim_get_vvar('errmsg'))
      end)
    end)

    it('during RecordingLeave event', function()
      command([[autocmd RecordingLeave * let v:event.regname = '']])
      eq(
        'RecordingLeave Autocommands for "*": Vim(let):E46: Cannot change read-only variable "v:event.regname"',
        pcall_err(command, 'normal! qqq')
      )
    end)

    it('during TermClose event', function()
      command('autocmd TermClose * let v:event.status = 0')
      command('terminal')
      eq(
        'TermClose Autocommands for "*": Vim(let):E46: Cannot change read-only variable "v:event.status"',
        pcall_err(command, 'bdelete!')
      )
    end)
  end)

  describe('old_tests', function()
    it('vimscript: WinNew ++once', function()
      source [[
        " Without ++once WinNew triggers twice
        let g:did_split = 0
        augroup Testing
          au!
          au WinNew * let g:did_split += 1
        augroup END
        split
        split
        call assert_equal(2, g:did_split)
        call assert_true(exists('#WinNew'))
        close
        close

        " With ++once WinNew triggers once
        let g:did_split = 0
        augroup Testing
          au!
          au WinNew * ++once let g:did_split += 1
        augroup END
        split
        split
        call assert_equal(1, g:did_split)
        call assert_false(exists('#WinNew'))
        close
        close

        call assert_fails('au WinNew * ++once ++once echo bad', 'E983:')
      ]]

      api.nvim_set_var('did_split', 0)

      source [[
        augroup Testing
          au!
          au WinNew * let g:did_split += 1
        augroup END

        split
        split
      ]]

      eq(2, api.nvim_get_var('did_split'))
      eq(1, fn.exists('#WinNew'))

      -- Now with once
      api.nvim_set_var('did_split', 0)

      source [[
        augroup Testing
          au!
          au WinNew * ++once let g:did_split += 1
        augroup END

        split
        split
      ]]

      eq(1, api.nvim_get_var('did_split'))
      eq(0, fn.exists('#WinNew'))

      -- call assert_fails('au WinNew * ++once ++once echo bad', 'E983:')
      local ok, msg = pcall(
        source,
        [[
        au WinNew * ++once ++once echo bad
      ]]
      )

      eq(false, ok)
      eq(true, not not string.find(msg, 'E983:'))
    end)

    it('should have autocmds in filetypedetect group', function()
      source [[filetype on]]
      neq({}, api.nvim_get_autocmds { group = 'filetypedetect' })
    end)

    it('should allow comma-separated patterns', function()
      source [[
        augroup TestingPatterns
          au!
          autocmd BufReadCmd *.shada,*.shada.tmp.[a-z] echo 'hello'
          autocmd BufReadCmd *.shada,*.shada.tmp.[a-z] echo 'hello'
        augroup END
      ]]

      eq(4, #api.nvim_get_autocmds { event = 'BufReadCmd', group = 'TestingPatterns' })
    end)
  end)

  it('no use-after-free when adding autocommands from a callback', function()
    exec_lua [[
      vim.cmd "autocmd! TabNew"
      vim.g.count = 0
      vim.api.nvim_create_autocmd('TabNew', {
        callback = function()
          vim.g.count = vim.g.count + 1
          for _ = 1, 100 do
            vim.cmd "autocmd TabNew * let g:count += 1"
          end
          return true
        end,
      })
      vim.cmd "tabnew"
    ]]
    eq(1, eval('g:count')) -- Added autocommands should not be executed
  end)

  it('no crash when clearing a group inside a callback #23355', function()
    exec_lua [[
      vim.cmd "autocmd! TabNew"
      local group = vim.api.nvim_create_augroup('Test', {})
      local id
      id = vim.api.nvim_create_autocmd('TabNew', {
        group = group,
        callback = function()
          vim.api.nvim_del_autocmd(id)
          vim.api.nvim_create_augroup('Test', { clear = true })
        end,
      })
      vim.cmd "tabnew"
    ]]
  end)

  it('no use-after-free when wiping buffer in Syntax autocommand', function()
    exec([[
      new
      autocmd Syntax * ++once bwipe!
      setlocal syntax=vim
    ]])
    assert_alive()
  end)

  it('no use-after-free from win_enter autocommands in win_move_after', function()
    exec [[
      split foo
      split bar
      lcd ..
      wincmd b
    ]]
    eq(fn.winnr('$'), fn.winnr())
    -- Using DirChanged as Enter/Leave autocmds are blocked by :ball here.
    exec [[
      autocmd DirChanged * ++once split flarb | only!
      ball
    ]]
    eq('flarb', fn.bufname())
  end)

  it('no use-after-free when closing new curwin during CTRL-W_x #41373', function()
    exec([[
      tabnew
      vsplit
      autocmd WinLeave * ++once bwipe!
    ]])
    eq(2, #api.nvim_list_tabpages())
    feed('<C-W>x')
    eq(1, #api.nvim_list_tabpages())
    assert_alive()
  end)

  it('does not ignore comma-separated patterns after a buffer-local pattern', function()
    exec [[
      edit baz  " reuses buffer 1
      edit bazinga
      edit bar
      edit boop
      edit foo
      edit floob

      let g:events1 = []
      autocmd BufEnter <buffer>,<buffer=1>,boop,bar let g:events1 += [expand('<afile>')]
      let g:events2 = []
      augroup flobby
        autocmd BufEnter <buffer=2>,foo let g:events2 += [expand('<afile>')]
        autocmd BufEnter foo,<buffer=3> let g:events2 += ['flobby ' .. expand('<afile>')]
      augroup END
    ]]
    eq(
      dedent([=[

      --- Autocommands ---
      BufEnter
          <buffer=6>
                    let g:events1 += [expand('<afile>')]
          <buffer=1>
                    let g:events1 += [expand('<afile>')]
          boop      let g:events1 += [expand('<afile>')]
          bar       let g:events1 += [expand('<afile>')]
      flobby  BufEnter
          <buffer=2>
                    let g:events2 += [expand('<afile>')]
          foo       let g:events2 += [expand('<afile>')]
                    let g:events2 += ['flobby ' .. expand('<afile>')]
          <buffer=3>
                    let g:events2 += ['flobby ' .. expand('<afile>')]]=]),
      fn.execute('autocmd BufEnter')
    )
    command('bufdo "')
    eq({ 'baz', 'bar', 'boop', 'floob' }, eval('g:events1'))
    eq({ 'bazinga', 'flobby bar', 'foo', 'flobby foo' }, eval('g:events2'))

    -- Also make sure it doesn't repeat the group/event name or pattern for each printed event.
    -- Do however repeat the pattern if the user specified it multiple times to be printed.
    -- These conditions aim to make the output consistent with Vim.
    eq(
      dedent([=[

      --- Autocommands ---
      BufEnter
          <buffer=1>
                    let g:events1 += [expand('<afile>')]
          bar       let g:events1 += [expand('<afile>')]
          bar       let g:events1 += [expand('<afile>')]
      flobby  BufEnter
          foo       let g:events2 += [expand('<afile>')]
                    let g:events2 += ['flobby ' .. expand('<afile>')]
          foo       let g:events2 += [expand('<afile>')]
                    let g:events2 += ['flobby ' .. expand('<afile>')]
      BufEnter
          <buffer=6>
                    let g:events1 += [expand('<afile>')]
          <buffer=6>
                    let g:events1 += [expand('<afile>')]
          <buffer=6>
                    let g:events1 += [expand('<afile>')]]=]),
      fn.execute('autocmd BufEnter <buffer=1>,bar,bar,foo,foo,<buffer>,<buffer=6>,<buffer>')
    )
  end)

  it('parses empty comma-delimited patterns correctly', function()
    exec [[
      autocmd User , "
      autocmd User ,, "
      autocmd User ,,according,to,,all,known,,,laws,, "
    ]]
    api.nvim_create_autocmd('User', { pattern = ',,of,,,aviation,,,,there,,', command = '' })
    api.nvim_create_autocmd('User', {
      pattern = { ',,,,is,,no', ',,way,,,', 'a,,bee{,should be, able to,},fly' },
      command = '',
    })
    eq(
      {
        'according',
        'to',
        'all',
        'known',
        'laws',
        'of',
        'aviation',
        'there',
        'is',
        'no',
        'way',
        'a',
        'bee{,should be, able to,}',
        'fly',
      },
      exec_lua(function()
        return vim.tbl_map(function(v)
          return v.pattern
        end, vim.api.nvim_get_autocmds({ event = 'User' }))
      end)
    )
    eq(
      dedent([[

      --- Autocommands ---
      User
          there
          is
          a
          fly]]),
      fn.execute('autocmd User ,,,there,is,,a,fly,,')
    )
  end)

  it('normalizes path sep (slashes) in env var `pattern` #39382', function()
    local path = t.is_os('win') and [[C:\foo\bar]] or 'C:/foo/bar'
    fn.setenv('FOOBAR', path)
    exec [[
      autocmd User ~,$FOOBAR "
    ]]
    local cmds = exec_lua(function()
      return vim.api.nvim_get_autocmds({ event = 'User' })
    end)
    eq(vim.fs.normalize('~'), cmds[1].pattern)
    eq(vim.fs.normalize(path), cmds[2].pattern)
  end)

  it('exists() consults &fileignorecase', function()
    command([[autocmd User foo/bar echo]])
    eq(0, fn.exists([[#User#foo/bar/]]))
    eq(1, fn.exists([[#User#foo/bar]]))
    -- Even on Windows, `/` should be used as the path sep
    eq(0, fn.exists([[#User#foo\bar]]))

    command([[set fileignorecase]])
    eq(1, fn.exists([[#User#Foo/Bar]]))
    command([[set nofileignorecase]])
    eq(0, fn.exists([[#User#Foo/Bar]]))
  end)
end)
