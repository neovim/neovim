local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local Screen = require('test.functional.ui.screen')
local tt = require('test.functional.testterm')

local describe, it, before_each, setup, teardown =
  t.describe, t.it, t.before_each, t.setup, t.teardown
local clear, eq, neq = n.clear, t.eq, t.neq
local feed, testprg = n.feed, n.testprg
local fn = n.fn
local eval = n.eval
local command = n.command
local poke_eventloop = n.poke_eventloop
local retry = t.retry
local api = n.api
local feed_data = tt.feed_data
local pcall_err = t.pcall_err
local exec_lua = n.exec_lua
local assert_alive = n.assert_alive
local skip = t.skip
local is_os = t.is_os

local function test_terminal_scrollback(hide_curbuf)
  local screen --- @type test.functional.ui.screen
  local buf --- @type integer
  local chan --- @type integer
  local otherbuf --- @type integer
  local restore_terminal_mode --- @type boolean?
  local save_feed_data = feed_data

  local function may_hide_curbuf()
    if hide_curbuf then
      eq(nil, restore_terminal_mode)
      restore_terminal_mode = vim.startswith(api.nvim_get_mode().mode, 't')
      api.nvim_set_current_buf(otherbuf)
    end
  end

  local function may_restore_curbuf()
    if hide_curbuf then
      neq(nil, restore_terminal_mode)
      eq(buf, fn.bufnr('#'))
      feed('<C-^>') -- "view" in 'jumpoptions' applies to this
      if restore_terminal_mode then
        feed('i')
      else
        -- Cursor position was restored from wi_mark, not b_last_cursor.
        -- Check that b_last_cursor and wi_mark are the same.
        --- @type integer[], integer[]
        local last_cursor, restored_cursor = unpack(exec_lua(function()
          -- Get these two positions on the same RPC call.
          return { vim.fn.getpos([['"]]), vim.fn.getpos('.') }
        end))
        if last_cursor[2] > 0 then
          eq(restored_cursor, last_cursor)
        else
          eq({ 0, 0, 0, 0 }, last_cursor)
          eq({ 0, 1, 1, 0 }, restored_cursor)
        end
      end
      restore_terminal_mode = nil
    end
  end

  setup(function()
    feed_data = function(data)
      may_hide_curbuf()
      api.nvim_chan_send(chan, data)
      may_restore_curbuf()
    end
  end)

  teardown(function()
    feed_data = save_feed_data
  end)

  --- @param prefix string
  --- @param start integer
  --- @param stop integer
  local function feed_lines(prefix, start, stop)
    may_hide_curbuf()
    local data = ''
    for i = start, stop do
      data = data .. prefix .. tostring(i) .. '\n'
    end
    api.nvim_chan_send(chan, data)
    retry(nil, 1000, function()
      eq({ prefix .. tostring(stop), '' }, api.nvim_buf_get_lines(buf, -3, -1, true))
    end)
    may_restore_curbuf()
  end

  local function try_resize(width, height)
    may_hide_curbuf()
    screen:try_resize(width, height)
    may_restore_curbuf()
  end

  before_each(function()
    clear()
    command('set nostartofline jumpoptions+=view')
    screen = tt.setup_screen(nil, nil, 30)
    buf = api.nvim_get_current_buf()
    chan = api.nvim_get_option_value('channel', { buf = buf })
    otherbuf = hide_curbuf and api.nvim_create_buf(true, false) or nil
    restore_terminal_mode = nil
  end)

  describe('when Ghostty retains more than the requested limit', function()
    before_each(function()
      feed_lines('line', 1, 30)
      screen:expect([[
        line26                        |
        line27                        |
        line28                        |
        line29                        |
        line30                        |
        ^                              |
        {5:-- TERMINAL --}                |
      ]])
      eq(32, api.nvim_buf_line_count(0))
    end)

    it('keeps the retained lines available', function()
      feed('<c-\\><c-n>gg')
      screen:expect([[
        ^tty ready                     |
        line1                         |
        line2                         |
        line3                         |
        line4                         |
        line5                         |
                                      |
      ]])
    end)

    describe('and cursor on non-last row in screen', function()
      before_each(function()
        feed([[<C-\><C-N>M$]])
        fn.setpos("'m", { 0, 29, 4, 0 })
        local ns = api.nvim_create_namespace('test')
        api.nvim_buf_set_extmark(0, ns, 28, 0, { end_col = 6, hl_group = 'ErrorMsg' })
        screen:expect([[
          line26                        |
          line27                        |
          {101:line2^8}                        |
          line29                        |
          line30                        |
                                        |*2
        ]])
      end)

      it("outputting fewer than 'scrollback' lines", function()
        feed_lines('new_line', 1, 6)
        screen:expect([[
          line26                        |
          line27                        |
          {101:line2^8}                        |
          line29                        |
          line30                        |
          new_line1                     |
                                        |
        ]])
        eq({ 0, 29, 4, 0 }, fn.getpos("'m"))
        eq({ 0, 29, 6, 0 }, fn.getpos('.'))
      end)

      it("outputting more than 'scrollback' lines", function()
        feed_lines('new_line', 1, 11)
        screen:expect([[
          line26                        |
          line27                        |
          {101:line2^8}                        |
          line29                        |
          line30                        |
          new_line1                     |
                                        |
        ]])
        eq({ 0, 29, 4, 0 }, fn.getpos("'m"))
        eq({ 0, 29, 6, 0 }, fn.getpos('.'))
      end)

      it('outputting more lines than whole buffer', function()
        feed_lines('new_line', 1, 20)
        screen:expect([[
          line26                        |
          line27                        |
          {101:line2^8}                        |
          line29                        |
          line30                        |
          new_line1                     |
                                        |
        ]])
        eq({ 0, 29, 4, 0 }, fn.getpos("'m"))
        eq({ 0, 29, 6, 0 }, fn.getpos('.'))
      end)

      it('clearing scrollback with ED 3', function()
        feed_data('\027[3J')
        screen:expect_unchanged(hide_curbuf)
        -- Wait for the terminal refresh, which does not change the screen.
        retry(nil, nil, function()
          eq({ 0, 3, 4, 0 }, fn.getpos("'m"))
        end)
        eq({ 0, 3, 6, 0 }, fn.getpos('.'))
        feed('gg')
        screen:expect([[
          line2^6                        |
          line27                        |
          {101:line28}                        |
          line29                        |
          line30                        |
                                        |*2
        ]])
      end)

      it('clearing scrollback with ED 3 and outputting lines', function()
        feed_data('\027[3J' .. 'new_line1\nnew_line2\nnew_line3')
        screen:expect([[
          line26                        |
          line27                        |
          {101:line2^8}                        |
          line29                        |
          line30                        |
          new_line1                     |
                                        |
        ]])
        eq({ 0, 3, 4, 0 }, fn.getpos("'m"))
        eq({ 0, 3, 6, 0 }, fn.getpos('.'))
      end)

      it('clearing scrollback with ED 3 between outputting lines', function()
        skip(is_os('win'), 'FIXME: wrong behavior on Windows, ConPTY bug?')
        feed_data('line31\nline32\n' .. '\027[3J' .. 'new_line1\nnew_line2')
        screen:expect([[
          {101:line2^8}                        |
          line29                        |
          line30                        |
          line31                        |
          line32                        |
          new_line1                     |
                                        |
        ]])
        eq({ 0, 1, 4, 0 }, fn.getpos("'m"))
        eq({ 0, 1, 6, 0 }, fn.getpos('.'))
      end)
    end)

    describe('and cursor on a scrollback row', function()
      before_each(function()
        feed([[<C-\><C-N>Hk$]])
        fn.setpos("'m", { 0, 26, 4, 0 })
        local ns = api.nvim_create_namespace('test')
        api.nvim_buf_set_extmark(0, ns, 25, 0, { end_col = 6, hl_group = 'ErrorMsg' })
        screen:expect([[
          {101:line2^5}                        |
          line26                        |
          line27                        |
          line28                        |
          line29                        |
          line30                        |
                                        |
        ]])
      end)

      it("outputting fewer than 'scrollback' lines", function()
        feed_lines('new_line', 1, 6)
        screen:expect_unchanged(hide_curbuf)
        eq({ 0, 26, 4, 0 }, fn.getpos("'m"))
        eq({ 0, 26, 6, 0 }, fn.getpos('.'))
      end)

      it("outputting more than 'scrollback' lines", function()
        feed_lines('new_line', 1, 11)
        screen:expect_unchanged(hide_curbuf)
        eq({ 0, 26, 4, 0 }, fn.getpos("'m"))
        eq({ 0, 26, 6, 0 }, fn.getpos('.'))
      end)
    end)

    it('changing window height does not duplicate lines', function()
      -- XXX: Can't test this reliably on Windows unless the cursor is _moved_
      --      by the resize. http://docs.libuv.org/en/v1.x/signal.html
      --      See also: https://github.com/rprichard/winpty/issues/110
      skip(is_os('win'))
      try_resize(screen._width, screen._height + 4)
      screen:expect([[
        line23                        |
        line24                        |
        line25                        |
        line26                        |
        line27                        |
        line28                        |
        line29                        |
        line30                        |
        rows: 10, cols: 30            |
        ^                              |
        {5:-- TERMINAL --}                |
      ]])
      eq(33, api.nvim_buf_line_count(0))
      try_resize(screen._width, screen._height - 2)
      screen:expect([[
        line26                        |
        line27                        |
        line28                        |
        line29                        |
        line30                        |
        rows: 10, cols: 30            |
        rows: 8, cols: 30             |
        ^                              |
        {5:-- TERMINAL --}                |
      ]])
      eq(34, api.nvim_buf_line_count(0))
      try_resize(screen._width, screen._height - 3)
      screen:expect([[
        line30                        |
        rows: 10, cols: 30            |
        rows: 8, cols: 30             |
        rows: 5, cols: 30             |
        ^                              |
        {5:-- TERMINAL --}                |
      ]])
      eq(35, api.nvim_buf_line_count(0))
      try_resize(screen._width, screen._height + 3)
      screen:expect([[
        line28                        |
        line29                        |
        line30                        |
        rows: 10, cols: 30            |
        rows: 8, cols: 30             |
        rows: 5, cols: 30             |
        rows: 8, cols: 30             |
        ^                              |
        {5:-- TERMINAL --}                |
      ]])
      eq(36, api.nvim_buf_line_count(0))
      feed([[<C-\><C-N>8<C-Y>]])
      screen:expect([[
        line20                        |
        line21                        |
        line22                        |
        line23                        |
        line24                        |
        line25                        |
        line26                        |
        ^line27                        |
                                      |
      ]])
    end)
  end)

  describe('with cursor at last row', function()
    before_each(function()
      feed_lines('line', 1, 4)
      screen:expect([[
        tty ready                     |
        line1                         |
        line2                         |
        line3                         |
        line4                         |
        ^                              |
        {5:-- TERMINAL --}                |
      ]])
      fn.setpos("'m", { 0, 3, 4, 0 })
      local ns = api.nvim_create_namespace('test')
      api.nvim_buf_set_extmark(0, ns, 2, 0, { end_col = 5, hl_group = 'ErrorMsg' })
      screen:expect([[
        tty ready                     |
        line1                         |
        {101:line2}                         |
        line3                         |
        line4                         |
        ^                              |
        {5:-- TERMINAL --}                |
      ]])
    end)

    it("keeps retained lines after outputting more than 'scrollback' in Normal mode", function()
      feed([[<C-\><C-N>]])
      feed_lines('new_line', 1, 11)
      screen:expect([[
        new_line7                     |
        new_line8                     |
        new_line9                     |
        new_line10                    |
        new_line11                    |
        ^                              |
                                      |
      ]])
      feed('gg')
      screen:expect([[
        ^tty ready                     |
        line1                         |
        {101:line2}                         |
        line3                         |
        line4                         |
        new_line1                     |
                                      |
      ]])
      eq({ 0, 3, 4, 0 }, fn.getpos("'m"))
      feed('G')
      feed_lines('new_line', 12, 31)
      screen:expect([[
        new_line27                    |
        new_line28                    |
        new_line29                    |
        new_line30                    |
        new_line31                    |
        ^                              |
                                      |
      ]])
      feed('gg')
      screen:expect([[
        ^tty ready                     |
        line1                         |
        {101:line2}                         |
        line3                         |
        line4                         |
        new_line1                     |
                                      |
      ]])
      eq({ 0, 3, 4, 0 }, fn.getpos("'m"))
    end)

    it('clearing scrollback with ED 3', function()
      -- Clearing empty scrollback and then outputting a line
      feed_data('\027[3J' .. 'line5\n')
      screen:expect([[
        line1                         |
        {101:line2}                         |
        line3                         |
        line4                         |
        line5                         |
        ^                              |
        {5:-- TERMINAL --}                |
      ]])
      eq(7, api.nvim_buf_line_count(0))
      eq({ 0, 3, 4, 0 }, fn.getpos("'m"))
      -- Clearing 1 line of scrollback
      feed_data('\027[3J')
      screen:expect_unchanged(hide_curbuf)
      -- Wait for the terminal refresh, which does not change the screen.
      retry(nil, nil, function()
        eq(6, api.nvim_buf_line_count(0))
      end)
      eq({ 0, 2, 4, 0 }, fn.getpos("'m"))
      -- Outputting a line
      feed_data('line6\n')
      screen:expect([[
        {101:line2}                         |
        line3                         |
        line4                         |
        line5                         |
        line6                         |
        ^                              |
        {5:-- TERMINAL --}                |
      ]])
      eq(7, api.nvim_buf_line_count(0))
      eq({ 0, 2, 4, 0 }, fn.getpos("'m"))
      -- Clearing 1 line of scrollback and then outputting a line
      feed_data('\027[3J' .. 'line7\n')
      screen:expect([[
        line3                         |
        line4                         |
        line5                         |
        line6                         |
        line7                         |
        ^                              |
        {5:-- TERMINAL --}                |
      ]])
      eq(7, api.nvim_buf_line_count(0))
      eq({ 0, 1, 4, 0 }, fn.getpos("'m"))
      -- Check first line of buffer in Normal mode
      feed([[<C-\><C-N>gg]])
      screen:expect([[
        {101:^line2}                         |
        line3                         |
        line4                         |
        line5                         |
        line6                         |
        line7                         |
                                      |
      ]])
      feed('G')
      -- Outputting lines and then clearing scrollback
      skip(is_os('win'), 'FIXME: wrong behavior on Windows, ConPTY bug?')
      feed_data('line8\nline9\n' .. '\027[3J')
      screen:expect([[
        line5                         |
        line6                         |
        line7                         |
        line8                         |
        line9                         |
        ^                              |
                                      |
      ]])
      eq(6, api.nvim_buf_line_count(0))
      eq({ 0, 0, 0, 0 }, fn.getpos("'m"))
    end)

    describe('and 1 line is printed', function()
      before_each(function()
        feed_lines('line', 5, 5)
      end)

      it('will hide the top line', function()
        screen:expect([[
          line1                         |
          {101:line2}                         |
          line3                         |
          line4                         |
          line5                         |
          ^                              |
          {5:-- TERMINAL --}                |
        ]])
        eq(7, api.nvim_buf_line_count(0))
        eq({ 0, 3, 4, 0 }, fn.getpos("'m"))
      end)

      describe('and then 3 more lines are printed', function()
        before_each(function()
          feed_lines('line', 6, 8)
        end)

        it('will hide the top 4 lines', function()
          screen:expect([[
            line4                         |
            line5                         |
            line6                         |
            line7                         |
            line8                         |
            ^                              |
            {5:-- TERMINAL --}                |
          ]])
          eq({ 0, 3, 4, 0 }, fn.getpos("'m"))

          feed('<c-\\><c-n>6k')
          screen:expect([[
            ^line3                         |
            line4                         |
            line5                         |
            line6                         |
            line7                         |
            line8                         |
                                          |
          ]])

          feed('gg')
          screen:expect([[
            ^tty ready                     |
            line1                         |
            {101:line2}                         |
            line3                         |
            line4                         |
            line5                         |
                                          |
          ]])

          feed('G')
          screen:expect([[
            line4                         |
            line5                         |
            line6                         |
            line7                         |
            line8                         |
            ^                              |
                                          |
          ]])
        end)
      end)
    end)

    describe('and height decreased by 1', function()
      local function will_hide_top_line()
        feed([[<C-\><C-N>]])
        try_resize(screen._width - 2, screen._height - 1)
        screen:expect([[
          {101:line2}                       |
          line3                       |
          line4                       |
          rows: 5, cols: 28           |
          ^                            |
                                      |
        ]])
        eq({ 0, 3, 4, 0 }, fn.getpos("'m"))
      end

      it('will hide top line', will_hide_top_line)

      describe('and then decreased by 2', function()
        before_each(function()
          will_hide_top_line()
          try_resize(screen._width - 2, screen._height - 2)
        end)

        it('will hide the top 3 lines', function()
          screen:expect([[
            rows: 5, cols: 28         |
            rows: 3, cols: 26         |
            ^                          |
                                      |
          ]])
          eq(8, api.nvim_buf_line_count(0))
          eq({ 0, 3, 4, 0 }, fn.getpos("'m"))
          feed('3k')
          screen:expect([[
            ^line4                     |
            rows: 5, cols: 28         |
            rows: 3, cols: 26         |
                                      |
          ]])
          feed('gg')
          screen:expect([[
            ^tty ready                 |
            line1                     |
            {101:line2}                     |
                                      |
          ]])
        end)
      end)
    end)
  end)

  describe('with empty lines after the cursor', function()
    -- XXX: Can't test this reliably on Windows unless the cursor is _moved_
    --      by the resize. http://docs.libuv.org/en/v1.x/signal.html
    --      See also: https://github.com/rprichard/winpty/issues/110
    if skip(is_os('win')) then
      return
    end

    describe('and the height is decreased by 2', function()
      before_each(function()
        try_resize(screen._width, screen._height - 2)
      end)

      local function will_delete_last_two_lines()
        screen:expect([[
          tty ready                     |
          rows: 4, cols: 30             |
          ^                              |
                                        |
          {5:-- TERMINAL --}                |
        ]])
        eq(4, api.nvim_buf_line_count(0))
      end

      it('will delete the last two empty lines', will_delete_last_two_lines)

      describe('and then decreased by 1', function()
        before_each(function()
          will_delete_last_two_lines()
          try_resize(screen._width, screen._height - 1)
        end)

        it('will delete the last line and hide the first', function()
          screen:expect([[
            rows: 4, cols: 30             |
            rows: 3, cols: 30             |
            ^                              |
            {5:-- TERMINAL --}                |
          ]])
          eq(4, api.nvim_buf_line_count(0))
          feed('<c-\\><c-n>gg')
          screen:expect([[
            ^tty ready                     |
            rows: 4, cols: 30             |
            rows: 3, cols: 30             |
                                          |
          ]])
          feed('a')
          screen:expect([[
            rows: 4, cols: 30             |
            rows: 3, cols: 30             |
            ^                              |
            {5:-- TERMINAL --}                |
          ]])
        end)
      end)
    end)
  end)

  describe('with 4 lines hidden in the scrollback', function()
    before_each(function()
      feed_lines('line', 1, 4)
      screen:expect([[
        tty ready                     |
        line1                         |
        line2                         |
        line3                         |
        line4                         |
        ^                              |
        {5:-- TERMINAL --}                |
      ]])
      fn.setpos("'m", { 0, 3, 4, 0 })
      local ns = api.nvim_create_namespace('test')
      api.nvim_buf_set_extmark(0, ns, 2, 0, { end_col = 5, hl_group = 'ErrorMsg' })
      screen:expect([[
        tty ready                     |
        line1                         |
        {101:line2}                         |
        line3                         |
        line4                         |
        ^                              |
        {5:-- TERMINAL --}                |
      ]])
      try_resize(screen._width, screen._height - 3)
      screen:expect([[
        line4                         |
        rows: 3, cols: 30             |
        ^                              |
        {5:-- TERMINAL --}                |
      ]])
      eq(7, api.nvim_buf_line_count(0))
    end)

    describe('and the height is increased by 1', function()
      -- XXX: Can't test this reliably on Windows unless the cursor is _moved_
      --      by the resize. http://docs.libuv.org/en/v1.x/signal.html
      --      See also: https://github.com/rprichard/winpty/issues/110
      if skip(is_os('win')) then
        return
      end
      local function pop_then_push()
        try_resize(screen._width, screen._height + 1)
        screen:expect([[
          line4                         |
          rows: 3, cols: 30             |
          rows: 4, cols: 30             |
          ^                              |
          {5:-- TERMINAL --}                |
        ]])
        eq({ 0, 3, 4, 0 }, fn.getpos("'m"))
      end

      it('will pop 1 line and then push it back', pop_then_push)

      describe('and then by 3', function()
        before_each(function()
          pop_then_push()
          eq(8, api.nvim_buf_line_count(0))
          try_resize(screen._width, screen._height + 3)
        end)

        local function pop3_then_push1()
          screen:expect([[
            {101:line2}                         |
            line3                         |
            line4                         |
            rows: 3, cols: 30             |
            rows: 4, cols: 30             |
            rows: 7, cols: 30             |
            ^                              |
            {5:-- TERMINAL --}                |
          ]])
          eq(9, api.nvim_buf_line_count(0))
          eq({ 0, 3, 4, 0 }, fn.getpos("'m"))
          feed('<c-\\><c-n>gg')
          screen:expect([[
            ^tty ready                     |
            line1                         |
            {101:line2}                         |
            line3                         |
            line4                         |
            rows: 3, cols: 30             |
            rows: 4, cols: 30             |
                                          |
          ]])
        end

        it('will pop 3 lines and then push one back', pop3_then_push1)

        describe('and then by 4', function()
          before_each(function()
            pop3_then_push1()
            feed('Gi')
            try_resize(screen._width, screen._height + 4)
          end)

          it('will show all lines and leave a blank one at the end', function()
            screen:expect([[
            tty ready                     |
            line1                         |
            {101:line2}                         |
            line3                         |
            line4                         |
            rows: 3, cols: 30             |
            rows: 4, cols: 30             |
            rows: 7, cols: 30             |
            rows: 11, cols: 30            |
            ^                              |
                                          |
            {5:-- TERMINAL --}                |
          ]])
            -- since there's an empty line after the cursor, the buffer line
            -- count equals the terminal screen height
            eq(11, api.nvim_buf_line_count(0))
            eq({ 0, 3, 4, 0 }, fn.getpos("'m"))
          end)
        end)
      end)
    end)
  end)

  it('reducing &scrollback keeps Ghostty retained lines available', function()
    feed_lines('line', 1, 30)
    screen:expect([[
      line26                        |
      line27                        |
      line28                        |
      line29                        |
      line30                        |
      ^                              |
      {5:-- TERMINAL --}                |
    ]])
    local term_height = 6 -- Actual terminal screen height, not the scrollback.
    local scrollback = api.nvim_get_option_value('scrollback', { buf = buf })
    local line_count = fn.line('$')
    eq(true, line_count > scrollback + term_height)
    eq(line_count, fn.line('.'))
    n.fn.setpos("'m", { 0, line_count - term_height + 1, 4, 0 })
    local ns = api.nvim_create_namespace('test')
    api.nvim_buf_set_extmark(
      0,
      ns,
      line_count - term_height,
      0,
      { end_col = 6, hl_group = 'ErrorMsg' }
    )
    screen:expect([[
      {101:line26}                        |
      line27                        |
      line28                        |
      line29                        |
      line30                        |
      ^                              |
      {5:-- TERMINAL --}                |
    ]])
    scrollback = scrollback - 2
    may_hide_curbuf()
    api.nvim_set_option_value('scrollback', scrollback, { buf = buf })
    may_restore_curbuf()
    eq(line_count, fn.line('$'))
    eq(line_count, fn.line('.'))
    screen:expect_unchanged(hide_curbuf)
    eq({ 0, line_count - term_height + 1, 4, 0 }, n.fn.getpos("'m"))
  end)
end

describe(':terminal scrollback', function()
  describe('in current buffer', function()
    test_terminal_scrollback(false)
  end)

  describe('in hidden buffer', function()
    test_terminal_scrollback(true)
  end)
end)

describe(':terminal prints more lines than the screen height and exits', function()
  it('will push extra lines to scrollback', function()
    clear()
    local screen = Screen.new(30, 7, { rgb = false })
    screen:add_extra_attr_ids({ [100] = { foreground = 12 } })
    command(
      ("call jobstart(['%s', '10'], {'term':v:true}) | startinsert"):format(testprg('tty-test'))
    )
    screen:expect([[
      line5                         |
      line6                         |
      line7                         |
      line8                         |
      line9                         |
      ^[Process exited 0]            |
      {5:-- TERMINAL --}                |
    ]])
    feed('<cr>')
    -- closes the buffer correctly after pressing a key
    screen:expect([[
      ^                              |
      {100:~                             }|*5
                                    |
    ]])
  end)
end)

describe("'scrollback' option", function()
  before_each(function()
    clear()
  end)

  local function set_fake_shell()
    api.nvim_set_option_value('shell', string.format('"%s" INTERACT', testprg('shell-test')), {})
  end

  it('set to 0 behaves as the maximum in a terminal buffer', function()
    local screen
    if is_os('win') then
      screen = tt.setup_screen(nil, { 'cmd.exe' }, 30)
    else
      screen = tt.setup_screen(nil, { 'sh' }, 30)
    end

    api.nvim_set_option_value('scrollback', 0, {})
    eq(1000000, api.nvim_get_option_value('scrollback', {}))
    feed_data(('%s REP 31 line%s'):format(testprg('shell-test'), is_os('win') and '\r' or '\n'))
    screen:expect { any = '30: line                      ' }
    retry(nil, nil, function()
      t.matches('0: line', table.concat(api.nvim_buf_get_lines(0, 0, -1, true), '\n'))
    end)
  end)

  it('treats the scrollback limit as best-effort', function()
    local screen
    if is_os('win') then
      command([[let $PROMPT='$$']])
      screen = tt.setup_screen(nil, { 'cmd.exe' }, 30)
    else
      command('let $PS1 = "$"')
      screen = tt.setup_screen(nil, { 'sh' }, 30)
    end

    api.nvim_set_option_value('scrollback', 200, {})

    -- Wait for prompt.
    screen:expect { any = '%$' }

    feed_data(('%s REP 31 line%s'):format(testprg('shell-test'), is_os('win') and '\r' or '\n'))
    -- Wait for the prompt after the output, so the line count below is final.
    screen:expect { any = '30: line.*\n%$' }

    retry(nil, nil, function()
      t.matches('0: line', table.concat(api.nvim_buf_get_lines(0, 0, -1, true), '\n'))
    end)
    local retained_lines = eval("line('$')")
    api.nvim_set_option_value('scrollback', 10, {})
    poke_eventloop()
    retry(nil, nil, function()
      eq(retained_lines, eval("line('$')"))
    end)
    api.nvim_set_option_value('scrollback', 10000, {})
    retry(nil, nil, function()
      eq(retained_lines, eval("line('$')"))
    end)
    -- Terminal job data is received asynchronously, may happen before the
    -- 'scrollback' option is synchronized with the internal sb_buffer.
    command('sleep 100m')

    feed_data(('%s REP 41 line%s'):format(testprg('shell-test'), is_os('win') and '\r' or '\n'))
    if is_os('win') then
      screen:expect([[
        37: line                      |
        38: line                      |
        39: line                      |
        40: line                      |
                                      |
        $^                             |
        {5:-- TERMINAL --}                |
      ]])
    else
      screen:expect([[
        36: line                      |
        37: line                      |
        38: line                      |
        39: line                      |
        40: line                      |
        {MATCH:.*}|
        {5:-- TERMINAL --}                |
      ]])
    end
    eq(true, eval("line('$')") > retained_lines)

    -- Verify off-screen state
    eq((is_os('win') and '36: line' or '35: line'), eval("getline(line('w0') - 1)->trim(' ', 2)"))
    eq((is_os('win') and '27: line' or '26: line'), eval("getline(line('w0') - 10)->trim(' ', 2)"))
  end)

  it("increases Ghostty's best-effort scrollback limit", function()
    Screen.new(80, 24)

    local buf = api.nvim_get_current_buf()
    local chan = api.nvim_open_term(buf, {})
    api.nvim_set_option_value('scrollback', 10, { buf = buf })

    local function send_lines(prefix)
      local lines = {}
      for i = 1, 500 do
        lines[i] = prefix .. i
      end
      api.nvim_chan_send(chan, table.concat(lines, '\r\n') .. '\r\n')
      retry(nil, 3000, function()
        eq({ prefix .. '500', '' }, api.nvim_buf_get_lines(buf, -3, -1, true))
      end)
    end

    send_lines('old')
    local low_count = api.nvim_buf_line_count(buf)

    api.nvim_set_option_value('scrollback', 2000, { buf = buf })
    send_lines('new')
    eq(true, api.nvim_buf_line_count(buf) > low_count + 250)
  end)

  it('DWIM in a narrow window', function()
    Screen.new(80, 24)
    local buf = api.nvim_get_current_buf()
    local chan = api.nvim_open_term(buf, {})
    api.nvim_set_option_value('scrollback', 2000, { buf = buf })
    local lines = {}
    for i = 1, 2500 do
      lines[i] = ('line%05d'):format(i):rep(9):sub(1, 80)
    end
    api.nvim_chan_send(chan, ('%s\r\n'):format(table.concat(lines, '\r\n')))
    local function expect_history()
      retry(nil, 3000, function()
        eq({ lines[2500], '' }, api.nvim_buf_get_lines(buf, -3, -1, true))
        eq(lines[1], api.nvim_buf_get_lines(buf, 0, 1, true)[1])
      end)
    end
    expect_history()

    -- Reflowed at 78 columns, each line takes 2 rows and twice the bytes: 5000 rows, over
    -- 'scrollback' and over the byte limit for 2000 lines at 80 columns.
    command('vnew | wincmd p | vertical resize 78')
    retry(nil, 3000, function()
      eq(5001, api.nvim_buf_line_count(buf))
    end)
    command('only')
    expect_history()
  end)

  it(':setglobal does not change the current terminal limit', function()
    Screen.new(80, 24)

    local buf = api.nvim_get_current_buf()
    local chan = api.nvim_open_term(buf, {})
    api.nvim_set_option_value('scrollback', 2000, { buf = buf })

    local lines = {}
    for i = 1, 500 do
      lines[i] = 'line' .. i
    end
    api.nvim_chan_send(chan, table.concat(lines, '\r\n') .. '\r\n')
    retry(nil, 3000, function()
      eq({ 'line500', '' }, api.nvim_buf_get_lines(buf, -3, -1, true))
    end)
    local line_count = api.nvim_buf_line_count(buf)

    command('setglobal scrollback=10')
    eq(2000, api.nvim_get_option_value('scrollback', { buf = buf }))
    api.nvim_chan_send(chan, 'after\r\n')
    retry(nil, 3000, function()
      eq(line_count + 1, api.nvim_buf_line_count(buf))
    end)
  end)

  it('defaults to 10000 in :terminal buffers', function()
    set_fake_shell()
    command('terminal')
    eq(10000, api.nvim_get_option_value('scrollback', {}))
  end)

  it('error if set to invalid value', function()
    eq('Vim(set):E474: Invalid argument: scrollback=-2', pcall_err(command, 'set scrollback=-2'))
    eq(
      'Vim(set):E474: Invalid argument: scrollback=1000001',
      pcall_err(command, 'set scrollback=1000001')
    )
  end)

  it('defaults to -1 on normal buffers', function()
    command('new')
    eq(-1, api.nvim_get_option_value('scrollback', {}))
  end)

  it(':setlocal in a :terminal buffer', function()
    set_fake_shell()

    -- _Global_ scrollback=-1 defaults :terminal to 10_000.
    command('setglobal scrollback=-1')
    command('terminal')
    eq(10000, api.nvim_get_option_value('scrollback', {}))

    -- _Local_ scrollback=-1 in :terminal forces the _maximum_.
    command('setlocal scrollback=-1')
    eq(1000000, api.nvim_get_option_value('scrollback', {}))

    -- _Local_ scrollback=-1 during TermOpen forces the maximum. #9605
    command('setglobal scrollback=-1')
    command('autocmd TermOpen * setlocal scrollback=-1')
    command('terminal')
    eq(1000000, api.nvim_get_option_value('scrollback', {}))
  end)

  it(':setlocal in a normal buffer', function()
    command('new')
    -- :setlocal to -1.
    command('setlocal scrollback=-1')
    eq(-1, api.nvim_get_option_value('scrollback', {}))
    -- :setlocal to anything except -1. Currently, this just has no effect.
    command('setlocal scrollback=42')
    eq(42, api.nvim_get_option_value('scrollback', {}))
  end)

  it(':set updates local value and global default', function()
    set_fake_shell()
    command('set scrollback=42') -- set global value
    eq(42, api.nvim_get_option_value('scrollback', {}))
    command('terminal')
    eq(42, api.nvim_get_option_value('scrollback', {})) -- inherits global default
    command('setlocal scrollback=99')
    eq(99, api.nvim_get_option_value('scrollback', {}))
    command('set scrollback<') -- reset to global default
    eq(42, api.nvim_get_option_value('scrollback', {}))
    command('setglobal scrollback=734') -- new global default
    eq(42, api.nvim_get_option_value('scrollback', {})) -- local value did not change
    command('terminal')
    eq(734, api.nvim_get_option_value('scrollback', {}))
  end)
end)

describe('pending scrollback line handling', function()
  local screen

  before_each(function()
    clear()
    screen = Screen.new(30, 7)
  end)

  it("does not crash after setting 'number' #14891", function()
    exec_lua [[
      local api = vim.api
      local buf = api.nvim_create_buf(true, true)
      local chan = api.nvim_open_term(buf, {})
      vim.wo.number = true
      api.nvim_chan_send(chan, ("a\n"):rep(11) .. "a")
      api.nvim_win_set_buf(0, buf)
    ]]
    screen:expect [[
      {8:  1 }^a                         |
      {8:  2 }a                         |
      {8:  3 }a                         |
      {8:  4 }a                         |
      {8:  5 }a                         |
      {8:  6 }a                         |
                                    |
    ]]
    feed('G')
    screen:expect [[
      {8:  7 }a                         |
      {8:  8 }a                         |
      {8:  9 }a                         |
      {8: 10 }a                         |
      {8: 11 }a                         |
      {8: 12 }^a                         |
                                    |
    ]]
    assert_alive()
  end)

  it('does not crash after nvim_buf_call #14891', function()
    exec_lua(
      [[
      local bufnr = vim.api.nvim_create_buf(false, true)
      local args = ...
      vim.api.nvim_buf_call(bufnr, function()
        vim.fn.jobstart(args, { term = true })
      end)
      vim.api.nvim_win_set_buf(0, bufnr)
      vim.cmd('startinsert')
    ]],
      is_os('win') and { 'cmd.exe', '/c', 'for /L %I in (1,1,12) do @echo hi' }
        or { 'printf', ('hi\n'):rep(12) }
    )
    screen:expect [[
      hi                            |*5
      ^[Process exited 0]            |
      {5:-- TERMINAL --}                |
    ]]
    assert_alive()
  end)

  it('does not crash after deleting buffer lines', function()
    local buf = api.nvim_get_current_buf()
    local chan = api.nvim_open_term(buf, {})
    api.nvim_chan_send(chan, ('a\n'):rep(11) .. 'a')
    screen:expect([[
      ^a                             |
      a                             |*5
                                    |
    ]])
    api.nvim_set_option_value('modifiable', true, { buf = buf })
    api.nvim_buf_set_lines(buf, 0, -1, true, {})
    screen:expect([[
      ^                              |
      {1:~                             }|*5
                                    |
    ]])
    api.nvim_chan_send(chan, ('\nb'):rep(11) .. '\n')
    screen:expect([[
      b                             |*5
      ^                              |
                                    |
    ]])
    assert_alive()
  end)
end)

describe('wrapped lines in scrollback are reflowed on resize', function()
  local screen --- @type test.functional.ui.screen
  local buf --- @type integer
  local chan --- @type integer

  local long_line = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWX'
  local narrow_lines = {
    'abcdefghijklmnopqrst',
    'uvwxyzABCDEFGHIJKLMN',
    'OPQRSTUVWX',
    'line1',
    'line2',
    'line3',
    'line4',
    'line5',
    'line6',
    'line7',
    'line8',
    '',
  }
  local wide_lines = {
    'abcdefghijklmnopqrstuvwxyzABCD',
    'EFGHIJKLMNOPQRSTUVWX',
    'line1',
    'line2',
    'line3',
    'line4',
    'line5',
    'line6',
    'line7',
    'line8',
    '',
  }

  local function expect_buffer_lines(lines)
    retry(nil, 1000, function()
      eq(lines, api.nvim_buf_get_lines(buf, 0, -1, true))
    end)
  end

  before_each(function()
    clear()
    screen = Screen.new(20, 6)
    buf = api.nvim_get_current_buf()
    chan = exec_lua(function()
      local chan_id = vim.api.nvim_open_term(0, {})
      vim.bo.scrollback = 50
      return chan_id
    end)

    local data = long_line .. '\n'
    for i = 1, 8 do
      data = data .. ('line%d\n'):format(i)
    end
    api.nvim_chan_send(chan, data)
    expect_buffer_lines(narrow_lines)
  end)

  it('reflows scrollback when the terminal grows wider', function()
    screen:try_resize(30, screen._height)
    expect_buffer_lines(wide_lines)
  end)

  it('reflows scrollback back to the previous wrapping when narrowed again', function()
    screen:try_resize(30, screen._height)
    expect_buffer_lines(wide_lines)
    screen:try_resize(20, screen._height)
    expect_buffer_lines(narrow_lines)
  end)
end)

describe('scrollback is correct', function()
  local screen --- @type test.functional.ui.screen
  local buf --- @type integer
  local win --- @type integer

  before_each(function()
    clear()
    screen = Screen.new(30, 7)
    screen:add_extra_attr_ids({
      [100] = { foreground = tonumber('0xe00000'), fg_indexed = true },
      [101] = { foreground = Screen.colors.White, background = Screen.colors.DarkGreen },
      [102] = {
        bold = true,
        foreground = Screen.colors.White,
        background = Screen.colors.DarkGreen,
      },
      [103] = { foreground = tonumber('0xcc6666'), fg_indexed = true },
    })
    api.nvim_buf_set_lines(0, 0, -1, true, { '\027[31mTEST\027[0m 0' })
    feed('yy99pG$<C-V>98kg<C-A>')
    screen:expect([[
      {18:^[}[31mTEST{18:^[}[0m 0             |
      {18:^[}[31mTEST{18:^[}[0m ^1             |
      {18:^[}[31mTEST{18:^[}[0m 2             |
      {18:^[}[31mTEST{18:^[}[0m 3             |
      {18:^[}[31mTEST{18:^[}[0m 4             |
      {18:^[}[31mTEST{18:^[}[0m 5             |
      99 lines changed              |
    ]])
    buf = api.nvim_get_current_buf()
    win = api.nvim_get_current_win()
    command('set winwidth=10 | 10vnew')
  end)

  local function check_buffer_lines(start, stop)
    local lines = api.nvim_buf_get_lines(buf, 0, -1, true)
    for i = start, stop do
      eq(('TEST %d'):format(i), lines[i - start + 1])
    end
    eq('', lines[#lines])
    eq(stop - start + 2, #lines)
  end

  local function check_common()
    feed('<C-W>lG')
    screen:expect([[
                │{103:TEST} 96            |
      {1:~         }│{103:TEST} 97            |
      {1:~         }│{103:TEST} 98            |
      {1:~         }│{103:TEST} 99            |
      {1:~         }│^                   |
      {2:[No Name]  }{102:[Scratch] [-]      }|
      99 lines changed              |
    ]])
  end

  it('with nvim_open_term() on buffer with fewer lines than scrollback', function()
    exec_lua(function()
      vim.api.nvim_open_term(buf, {})
      vim.api.nvim_win_set_cursor(win, { 3, 0 })
    end)
    screen:expect([[
      ^          │{103:TEST} 0             |
      {1:~         }│{103:TEST} 1             |
      {1:~         }│{103:TEST} 2             |
      {1:~         }│{103:TEST} 3             |
      {1:~         }│{103:TEST} 4             |
      {3:[No Name]  }{101:[Scratch] [-]      }|
      99 lines changed              |
    ]])
    eq({ 3, 0 }, api.nvim_win_get_cursor(win))
    check_buffer_lines(0, 99)
    check_common()
  end)

  it('with nvim_open_term() on buffer with more lines than scrollback', function()
    api.nvim_set_option_value('scrollback', 10, { buf = buf })
    exec_lua(function()
      vim.api.nvim_open_term(buf, {})
      vim.api.nvim_win_set_cursor(win, { 3, 3 })
    end)
    screen:expect([[
      ^          │{103:TEST} 0             |
      {1:~         }│{103:TEST} 1             |
      {1:~         }│{103:TEST} 2             |
      {1:~         }│{103:TEST} 3             |
      {1:~         }│{103:TEST} 4             |
      {3:[No Name]  }{101:[Scratch] [-]      }|
      99 lines changed              |
    ]])
    eq({ 3, 0 }, api.nvim_win_get_cursor(win))
    check_buffer_lines(0, 99)
    check_common()
  end)

  describe('when window height', function()
    before_each(function()
      feed('<C-W>lGV4kdgg')
      screen:try_resize(30, 20)
      command('botright 9new | wincmd p')
      exec_lua(function()
        vim.g.chan = vim.api.nvim_open_term(buf, {})
        vim.cmd('$')
      end)
      screen:expect([[
                  │{103:TEST} 88            |
        {1:~         }│{103:TEST} 89            |
        {1:~         }│{103:TEST} 90            |
        {1:~         }│{103:TEST} 91            |
        {1:~         }│{103:TEST} 92            |
        {1:~         }│{103:TEST} 93            |
        {1:~         }│{103:TEST} 94            |
        {1:~         }│^                   |
        {2:[No Name]  }{102:[Scratch] [-]      }|
                                      |
        {1:~                             }|*8
        {2:[No Name]                     }|
                                      |
      ]])
      check_buffer_lines(0, 94)
    end)

    local send_cmd = 'call chansend(g:chan, @")'

    describe('increases in the same refresh cycle as outputting lines', function()
      --- @type string[][]
      local perms = t.concat_tables(
        t.permutations({ 'resize +2', send_cmd }),
        t.permutations({ 'resize +4', 'resize -2', send_cmd }),
        t.permutations({ 'resize +6', 'resize -4', send_cmd })
      )
      assert(#perms == 2 + 6 + 6)
      local screen_final = [[
                  │{103:TEST} 91            |
        {1:~         }│{103:TEST} 92            |
        {1:~         }│{103:TEST} 93            |
        {1:~         }│{103:TEST} 94            |
        {1:~         }│{103:TEST} 95            |
        {1:~         }│{103:TEST} 96            |
        {1:~         }│{103:TEST} 97            |
        {1:~         }│{103:TEST} 98            |
        {1:~         }│{103:TEST} 99            |
        {1:~         }│^                   |
        {2:[No Name]  }{102:[Scratch] [-]      }|
                                      |
        {1:~                             }|*6
        {2:[No Name]                     }|
                                      |
      ]]

      for i, perm in ipairs(perms) do
        it(('permutation %d'):format(i), function()
          exec_lua(function()
            for _, cmd in ipairs(perm) do
              vim.cmd(cmd)
            end
          end)
          screen:expect(screen_final)
          check_buffer_lines(0, 99)
        end)
      end

      describe('with history beyond the requested scrollback,', function()
        before_each(function()
          api.nvim_set_option_value('scrollback', 6, { buf = buf })
          check_buffer_lines(0, 94)
        end)

        it('output first', function()
          command(send_cmd .. ' | resize +2')
          screen:expect(screen_final)
          check_buffer_lines(0, 99)
        end)

        it('resize first', function()
          command('resize +2 | ' .. send_cmd)
          screen:expect(screen_final)
          check_buffer_lines(0, 99)
        end)
      end)
    end)

    describe('decreases in the same refresh cycle as outputting lines', function()
      --- @type string[][]
      local perms = t.concat_tables(
        t.permutations({ 'resize -2', send_cmd }),
        t.permutations({ 'resize -4', 'resize +2', send_cmd }),
        t.permutations({ 'resize -6', 'resize +4', send_cmd })
      )
      assert(#perms == 2 + 6 + 6)
      local screen_final = [[
                  │{103:TEST} 95            |
        {1:~         }│{103:TEST} 96            |
        {1:~         }│{103:TEST} 97            |
        {1:~         }│{103:TEST} 98            |
        {1:~         }│{103:TEST} 99            |
        {1:~         }│^                   |
        {2:[No Name]  }{102:[Scratch] [-]      }|
                                      |
        {1:~                             }|*10
        {2:[No Name]                     }|
                                      |
      ]]

      for i, perm in ipairs(perms) do
        it(('permutation %d'):format(i), function()
          exec_lua(function()
            for _, cmd in ipairs(perm) do
              vim.cmd(cmd)
            end
          end)
          screen:expect(screen_final)
          check_buffer_lines(0, 99)
        end)
      end
    end)

    describe("decreases by more than the requested 'scrollback'", function()
      before_each(function()
        api.nvim_set_option_value('scrollback', 4, { buf = buf })
        check_buffer_lines(0, 94)
      end)

      local perms = {
        { send_cmd, 'resize -6' },
        { 'resize -6', send_cmd },
        { send_cmd, 'resize +6', 'resize -12' },
        { 'resize +6', send_cmd, 'resize -12' },
        { 'resize +6', 'resize -12', send_cmd },
      }
      local screen_final = [[
                  │{103:TEST} 99            |
        {1:~         }│^                   |
        {2:[No Name]  }{102:[Scratch] [-]      }|
                                      |
        {1:~                             }|*14
        {2:[No Name]                     }|
                                      |
      ]]

      for i, perm in ipairs(perms) do
        it(('permutation %d'):format(i), function()
          exec_lua(function()
            for _, cmd in ipairs(perm) do
              vim.cmd(cmd)
            end
          end)
          screen:expect(screen_final)
          check_buffer_lines(0, 99)
        end)
      end
    end)
  end)
end)

describe(':terminal in Normal mode with cursor not at last row', function()
  local screen --- @type test.functional.ui.screen

  before_each(function()
    clear()
    screen = tt.setup_screen()
    feed([[<C-\><C-N>]])
    screen:expect([[
      tty ready                                         |
      ^                                                  |
                                                        |*5
    ]])
  end)

  it('follows output until the cursor is moved', function()
    feed_data('line1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\n')
    screen:expect([[
      line4                                             |
      line5                                             |
      line6                                             |
      line7                                             |
      line8                                             |
      ^                                                  |
                                                        |
    ]])
    feed('k')
    feed_data('line9\nline10\n')
    screen:expect([[
      line4                                             |
      line5                                             |
      line6                                             |
      line7                                             |
      ^line8                                             |
      line9                                             |
                                                        |
    ]])
    -- Moving the cursor back doesn't make it follow output again.
    feed('j')
    feed_data('line11\n')
    screen:expect([[
      line4                                             |
      line5                                             |
      line6                                             |
      line7                                             |
      line8                                             |
      ^line9                                             |
                                                        |
    ]])
  end)

  it('stops following output when scrolled', function()
    -- Leave the terminal cursor above the last row, so that scrolling doesn't move the cursor.
    feed_data('line1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\n\027[2A')
    screen:expect([[
      line4                                             |
      line5                                             |
      line6                                             |
      ^line7                                             |
      line8                                             |
                                                        |
                                                        |
    ]])
    feed('<C-Y>')
    screen:expect([[
      line3                                             |
      line4                                             |
      line5                                             |
      line6                                             |
      ^line7                                             |
      line8                                             |
                                                        |
    ]])
    feed_data('\027[2Bline9\nline10\n')
    retry(nil, 1000, function()
      eq({ 'line10', '' }, api.nvim_buf_get_lines(0, -3, -1, true))
    end)
    screen:expect_unchanged()
  end)

  it('follows output in both windows after splitting', function()
    command('file term')
    -- Shrinking the window changes its topline, which doesn't count as scrolling.
    feed(':split<CR>')
    screen:expect([[
      rows: 2, cols: 50                                 |
      ^                                                  |
      {120:term [-]                                          }|
      rows: 2, cols: 50                                 |
                                                        |
      {119:term [-]                                          }|
      :split                                            |
    ]])
    -- Leave the terminal cursor above the last row, so that the cursor isn't on the last line.
    feed_data('line1\nline2\nline3\n\027[A')
    screen:expect([[
      ^line3                                             |
                                                        |
      {120:term [-]                                          }|
      line3                                             |
                                                        |
      {119:term [-]                                          }|
      :split                                            |
    ]])
  end)

  it("follows output after a redraw scrolls for 'scrolloff'", function()
    command('set scrolloff=3')
    feed_data('line1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\n')
    screen:expect([[
      line4                                             |
      line5                                             |
      line6                                             |
      line7                                             |
      line8                                             |
      ^                                                  |
                                                        |
    ]])
    -- Leave the terminal cursor on the top row, and redraw in the same command.
    exec_lua(function()
      local cursor = vim.fn.line('.')
      vim.fn.chansend(vim.bo.channel, '\027[Htop\027[K\n\027[A')
      vim.wait(1000, function()
        return vim.fn.line('.') ~= cursor
      end)
      vim.cmd.redraw()
    end)
    screen:expect([[
      line2                                             |
      line3                                             |
      ^top                                               |
      line5                                             |
      line6                                             |
      line7                                             |
                                                        |
    ]])
    feed_data('\027[5Bline9\n')
    screen:expect([[
      line5                                             |
      line6                                             |
      line7                                             |
      line8                                             |
      line9                                             |
      ^                                                  |
                                                        |
    ]])
  end)

  it('stops following output in Visual mode', function()
    feed('v')
    feed_data('line1\n')
    screen:expect([[
      tty ready                                         |
      {108:^l}ine1                                             |
                                                        |*4
      {5:-- VISUAL --}                                      |
    ]])
  end)
end)
