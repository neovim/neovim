local n = require('test.functional.testnvim')()
local t = require('test.testutil')
local Screen = require('test.functional.ui.screen')

local describe, it, before_each = t.describe, t.it, t.before_each
local clear = n.clear
local exec_lua = n.exec_lua

describe('treesitter perf', function()
  before_each(function()
    clear()
  end)

  it('can handle large folds', function()
    n.command 'edit ./src/nvim/eval.c'
    exec_lua [[
      local parser = vim.treesitter.get_parser(0, "c", {})
      vim.treesitter.highlighter.new(parser)

      local function keys(k)
        vim.api.nvim_feedkeys(k, 't', true)
      end

      vim.opt.foldmethod = "manual"
      vim.opt.lazyredraw = false

      vim.cmd '1000,7000fold'
      vim.cmd '999'

      local function mk_keys(n)
        local acc = ""
        for _ = 1, n do
          acc = acc .. "j"
        end
        for _ = 1, n do
          acc = acc .. "k"
        end

        return "qq" .. acc .. "q"
      end

      local start = vim.uv.hrtime()
      keys(mk_keys(10))

      for _ = 1, 100 do
        keys "@q"
        vim.cmd'redraw!'
      end

      return vim.uv.hrtime() - start
    ]]
  end)

  local function test_long_line(_pos, _wrap, _line, grid)
    local screen = Screen.new(20, 11)

    local result = exec_lua(function(...)
      local pos, wrap, line = ...

      vim.api.nvim_buf_set_lines(0, 0, 0, false, { line })
      vim.api.nvim_win_set_cursor(0, pos)
      vim.api.nvim_set_option_value('wrap', wrap, { win = 0 })

      vim.treesitter.start(0, 'lua')

      local total = {}
      for _ = 1, 100 do
        local tic = vim.uv.hrtime()
        vim.cmd 'redraw!'
        local toc = vim.uv.hrtime()
        table.insert(total, toc - tic)
      end

      return { total }
    end, _pos, _wrap, _line)

    screen:expect({ grid = grid or '' })

    local total = unpack(result)
    table.sort(total)

    local ms = 1 / 1000000
    local res = string.format(
      'min, 25%%, median, 75%%, max:\n\t%0.2fms,\t%0.2fms,\t%0.2fms,\t%0.2fms,\t%0.2fms',
      total[1] * ms,
      total[1 + math.floor(#total * 0.25)] * ms,
      total[1 + math.floor(#total * 0.5)] * ms,
      total[1 + math.floor(#total * 0.75)] * ms,
      total[#total] * ms
    )
    print('\nTotal ' .. res)
  end

  local long_line = 'local a = { ' .. ('a = 5, '):rep(500) .. '}'
  it('can redraw the beginning of a long line with wrapping', function()
    local grid = [[
      {15:^local} {25:a} {15:=} {16:{} {25:a} {15:=} {26:5}{16:,} {25:a}|
       {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} |
      {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,}|
       {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}|
      {16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} |
      {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=}|
       {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} |
      {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a}|
       {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} |
      {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,}|
                          |
    ]]
    test_long_line({ 1, 0 }, true, long_line, grid)
  end)

  it('can redraw the middle of a long line with wrapping', function()
    local grid = [[
      {1:<<<}{26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} |
      {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,}|
       {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}|
      {16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} |
      {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=}|
       {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} |
      {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a}|
       {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} |
      {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,}|
       {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a}^ {15:=} {26:5}|
                          |
    ]]
    test_long_line({ 1, math.floor(#long_line / 2) }, true, long_line, grid)
  end)

  it('can redraw the end of a long line with wrapping', function()
    local grid = [[
      {1:<<<}{25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=}|
       {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} |
      {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a}|
       {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} |
      {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,}|
       {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}|
      {16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} |
      {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=}|
       {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {25:a} |
      {15:=} {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {16:^}}       |
                          |
    ]]
    test_long_line({ 1, #long_line - 1 }, true, long_line, grid)
  end)

  it('can redraw the beginning of a long line without wrapping', function()
    local grid = [[
      {15:^local} {25:a} {15:=} {16:{} {25:a} {15:=} {26:5}{16:,} {25:a}|
                          |
      {1:~                   }|*8
                          |
    ]]
    test_long_line({ 1, 0 }, false, long_line, grid)
  end)

  it('can redraw the middle of a long line without wrapping', function()
    local grid = [[
      {16:,} {25:a} {15:=} {26:5}{16:,} {25:a}^ {15:=} {26:5}{16:,} {25:a} {15:=} |
                          |
      {1:~                   }|*8
                          |
    ]]
    test_long_line({ 1, math.floor(#long_line / 2) }, false, long_line, grid)
  end)

  it('can redraw the end of a long line without wrapping', function()
    local grid = [[
      {26:5}{16:,} {25:a} {15:=} {26:5}{16:,} {16:^}}         |
                          |
      {1:~                   }|*8
                          |
    ]]
    test_long_line({ 1, #long_line - 1 }, false, long_line, grid)
  end)

  local long_line_mb = 'local a = { ' .. ('À = 5, '):rep(500) .. '}'
  it('can redraw the middle of a long line with multibyte characters', function()
    local grid = [[
      {1:<<<}{26:5}{16:,} {25:À} {15:=} {26:5}{16:,} {25:À} {15:=} {26:5}{16:,} |
      {25:À} {15:=} {26:5}{16:,} {25:À} {15:=} {26:5}{16:,} {25:À} {15:=} {26:5}{16:,}|
       {25:À} {15:=} {26:5}{16:,} {25:À} {15:=} {26:5}{16:,} {25:À} {15:=} {26:5}|
      {16:,} {25:À} {15:=} {26:5}{16:,} {25:À} {15:=} {26:5}{16:,} {25:À} {15:=} |
      {26:5}{16:,} {25:À} {15:=} {26:5}{16:,} {25:À} {15:=} {26:5}{16:,} {25:À} {15:=}|
       {26:5}{16:,} {25:À} {15:=} {26:5}{16:,} {25:À} {15:=} {26:5}{16:,} {25:À} |
      {15:=} {26:5}{16:,} {25:À} {15:=} {26:5}{16:,} {25:À} {15:=} {26:5}{16:,} {25:À}|
       {15:=} {26:5}{16:,} {25:À} {15:=} {26:5}{16:,} {25:À} {15:=} {26:5}{16:,} |
      {25:À} {15:=} {26:5}{16:,} {25:À} {15:=} {26:5}{16:,} {25:À} {15:=} {26:5}{16:,}|
       {25:À} {15:=} {26:5}{16:,} {25:À} {15:=} {26:5}{16:,} {25:À}^ {15:=} {26:5}|
                          |
    ]]
    test_long_line({ 1, math.floor(#long_line_mb / 2) }, true, long_line_mb, grid)
  end)

  --- Edits a row in the middle of the buffer, then parses the rows around it like the highlighter.
  local function test_injections(_lang, _lines, _text, _injections)
    local edit, parse, rows = unpack(exec_lua(function(lang, lines, text, injections)
      vim.api.nvim_buf_set_lines(0, 0, -1, true, lines)
      local mid = math.floor(#lines / 2)
      local parser = assert(vim.treesitter.get_parser(0, lang, { injections = injections }))
      local view = { mid - 25, mid + 25 }
      parser:parse(view)

      local edits, parses = {}, {}
      for i = 1, 30 do
        local tic = vim.uv.hrtime()
        vim.api.nvim_buf_set_lines(0, mid, mid + i % 2, true, i % 2 == 1 and {} or { text })
        local toc = vim.uv.hrtime()
        parser:parse(view)
        edits[i] = (toc - tic) / 1e6
        parses[i] = (vim.uv.hrtime() - toc) / 1e6
      end
      table.sort(edits)
      table.sort(parses)

      local tic = vim.uv.hrtime()
      for row = 0, 999 do
        parser:parse({ row, row + 1 })
      end
      return { edits[15], parses[15], (vim.uv.hrtime() - tic) / 1e6 }
    end, _lang, _lines, _text, _injections))
    print(('\n\tedit %.2fms, parse %.2fms, 1000 single rows %.0fms'):format(edit, parse, rows))
  end

  --- @param n integer
  --- @param ... string
  local function rep(n, ...)
    local lines = {} --- @type string[]
    for _ = 1, n do
      vim.list_extend(lines, { ... })
    end
    return lines
  end

  it('can edit Markdown', function()
    local lines = rep(2000, '# Title', '', 'Text with `code`.', '', '```lua', 'f("a")', '```', '')
    test_injections('markdown', lines, 'More *text*')
  end)

  it('can edit many small injections', function()
    test_injections('c', rep(10000, '#define A (1 + 2)'), '#define B 3')
  end)

  it('can edit a combined injection', function()
    test_injections('lua', rep(10000, 'f("let a = 1")'), 'f("let b = 2")', {
      lua = [[
        ((string content: (_) @injection.content)
          (#set! injection.language "vim")
          (#set! injection.combined))
      ]],
    })
  end)
end)
