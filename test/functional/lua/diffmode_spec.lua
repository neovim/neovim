local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local eq = t.eq
local describe, it, before_each = t.describe, t.it, t.before_each

describe('vim.diffmode.compute', function()
  before_each(function()
    n.clear()
    n.exec_lua(function()
      _G.text_diff = function(ctx)
        local function text(buf)
          return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n') .. '\n'
        end
        local result = {}
        for i = 2, #ctx.buffers do
          result[i - 1] = vim.text.diff(text(ctx.buffers[1]), text(ctx.buffers[i]), {
            result_type = 'indices',
          })
        end
        return result
      end
      _G.snapshot = function()
        local result = {}
        for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
          result[#result + 1] = vim.api.nvim_win_call(win, function()
            local lines = {}
            for line = 1, vim.api.nvim_buf_line_count(0) + 1 do
              lines[line] = { vim.fn.diff_hlID(line, 1), vim.fn.diff_filler(line) }
            end
            return lines
          end)
        end
        return result
      end
    end)
  end)

  local function open(contents, opts)
    return n.exec_lua(function(lines, diffopt)
      vim.o.diffopt = diffopt or 'internal,filler,inline:char'
      local bufs = {}
      for i, text in ipairs(lines) do
        if i > 1 then
          vim.cmd('vnew')
        end
        bufs[i] = vim.api.nvim_get_current_buf()
        vim.api.nvim_buf_set_lines(0, 0, -1, false, text)
        vim.cmd('diffthis')
      end
      vim.cmd('diffupdate')
      return bufs
    end, contents, opts)
  end

  local pair = { { 'one', 'two', 'three' }, { 'prefix', 'one', 'TWO', 'three', 'suffix' } }

  it('merges Lua hunks for the participating buffers like native diff', function()
    local bufs = open({
      { 'a', 'b', 'c', 'd', 'e', 'f' },
      { 'prefix', 'a', 'b', 'C', 'd', 'e', 'f' },
      { 'a', 'B', 'c', 'e', 'f', 'suffix' },
    })
    local expected, actual, ctx = unpack(n.exec_lua(function()
      local native = _G.snapshot()
      local seen
      vim.diffmode.compute = function(context)
        seen = context
        vim.diffmode.compute = _G.text_diff
        return _G.text_diff(context)
      end
      vim.cmd('diffupdate')
      assert(vim.diffmode.compute == _G.text_diff)
      return { native, _G.snapshot(), seen }
    end))
    eq(expected, actual)
    eq(n.api.nvim_get_current_tabpage(), ctx.tabpage)
    table.sort(ctx.buffers)
    table.sort(bufs)
    eq(bufs, ctx.buffers)
  end)

  it('falls back for the whole tab and preserves native anchor boundaries', function()
    open({
      { 'a', 'b', 'a', 'a', 'a', 'b', 'c', 'b' },
      { 'c', 'a', 'c', 'c', 'b', 'c', 'b', 'c' },
      { 'b', 'a', 'b', 'a', 'b', 'c', 'a', 'b' },
    }, 'internal,filler,anchor,inline:char')
    local result = n.exec_lua(function()
      vim.o.diffanchors = '3,5'
      vim.cmd('diffupdate')
      local expected = _G.snapshot()
      vim.diffmode.compute = function()
        vim.diffmode.compute = nil
      end
      vim.cmd('diffupdate')
      assert(vim.diffmode.compute == nil)
      return { expected, _G.snapshot() }
    end)
    eq(result[1], result[2])
    n.exec_lua(function()
      vim.o.diffexpr = 'MissingFunction()'
    end)
    t.matches('MissingFunction', t.pcall_err(n.command, 'diffupdate'))
  end)

  it('validates the result shape and recovers after callback errors', function()
    open({ pair[1], pair[2], { 'one', 'two', 'THREE' } })
    t.matches(
      'expected compute to be a function or nil',
      t.pcall_err(n.exec_lua, 'vim.diffmode.compute = false')
    )
    for _, result in ipairs({
      {},
      { {}, {}, {} },
      { { { -1, 1, 1, 1 } }, {} },
      { { { 2, 1, 3, 1 } }, { { 1, 2, 3 } } },
    }) do
      n.exec_lua(function(value)
        vim.diffmode.compute = function()
          return value
        end
      end, result)
      t.matches('vim.diffmode:', t.pcall_err(n.command, 'diffupdate'))
    end
    -- The last result has a valid first pair. No partial diff should remain.
    for _, lines in ipairs(n.exec_lua('return _G.snapshot()')) do
      for _, line in ipairs(lines) do
        eq({ 0, 0 }, line)
      end
    end
    n.exec_lua(function()
      vim.diffmode.compute = function()
        error('compute failed')
      end
    end)
    t.matches('compute failed', t.pcall_err(n.command, 'diffupdate'))
    local result = n.exec_lua(function()
      vim.diffmode.compute = _G.text_diff
      vim.cmd('diffupdate')
      local actual = _G.snapshot()
      vim.diffmode.compute = nil
      vim.cmd('diffupdate')
      return { _G.snapshot(), actual }
    end)
    eq(result[1], result[2])
  end)
end)
