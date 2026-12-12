local t = require('test.testutil')
local n = require('test.functional.testnvim')()

local describe, it, before_each = t.describe, t.it, t.before_each
local eq = t.eq
local retry = t.retry

local clear = n.clear
local api = n.api
local fn = n.fn
local testprg = n.testprg
local exec_lua = n.exec_lua
local eval = n.eval

describe(':terminal', function()
  before_each(function()
    clear()

    exec_lua([[
      local function clipboard(reg, type)
        if type == 'copy' then
          return function(lines)
            vim.g.clipboard_reg = reg
            vim.g.clipboard_lines = lines
            local data = table.concat(lines, '\n')
            vim.g.clipboard_data = data
          end
        end

        if type == 'paste' then
          return function()
            error()
          end
        end

        error('invalid type: ' .. type)
      end

      vim.g.clipboard = {
        name = 'Test',
        copy = {
          ['+'] = clipboard('+', 'copy'),
          ['*'] = clipboard('*', 'copy'),
        },
        paste = {
          ['+'] = clipboard('+', 'paste'),
          ['*'] = clipboard('*', 'paste'),
        },
      }
    ]])
  end)

  local function osc52(arg)
    return string.format('\027]52;;%s\027\\', arg)
  end

  it('can write to the system clipboard', function()
    eq('Test', eval('g:clipboard.name'))

    local text = 'Hello, world! This is some\nexample text\nthat spans multiple\nlines'
    local encoded = exec_lua('return vim.base64.encode(...)', text)

    fn.jobstart({ testprg('shell-test'), '-t', osc52(encoded) }, { term = true })

    retry(nil, 1000, function()
      eq(text, exec_lua([[ return vim.g.clipboard_data ]]))
    end)

    -- Multiline payloads must arrive split into separate list items: a newline
    -- inside a single item would be sent to a command-line provider as NUL.
    eq({
      'Hello, world! This is some',
      'example text',
      'that spans multiple',
      'lines',
    }, exec_lua([[ return vim.g.clipboard_lines ]]))
  end)

  it('multiline copy does not send newlines as NUL #41097', function()
    local text = '\nfoo\n\nbar\n'
    local encoded = exec_lua('return vim.base64.encode(...)', text)

    fn.jobstart({ testprg('shell-test'), '-t', osc52(encoded) }, { term = true })

    retry(nil, 1000, function()
      eq({ '', 'foo', '', 'bar', '' }, exec_lua([[ return vim.g.clipboard_lines ]]))
    end)
  end)

  it('writes to the register selected by the OSC 52 selector', function()
    local term = api.nvim_open_term(0, {})
    for _, case in ipairs({ { 'c', '+' }, { 'p', '*' }, { 's', '+' }, { '', '+' } }) do
      local selector, reg = case[1], case[2]
      exec_lua('vim.g.clipboard_reg = nil')
      local text = 'selector ' .. selector
      local encoded = exec_lua('return vim.base64.encode(...)', text)
      api.nvim_chan_send(term, string.format('\027]52;%s;%s\027\\', selector, encoded))
      retry(nil, 1000, function()
        eq({ reg, text }, exec_lua('return { vim.g.clipboard_reg, vim.g.clipboard_data }'))
      end)
    end
  end)

  it('clears the clipboard on an empty OSC 52 payload', function()
    local term = api.nvim_open_term(0, {})
    exec_lua('vim.g.clipboard_lines = nil')
    api.nvim_chan_send(term, '\027]52;c;\027\\')
    retry(nil, 1000, function()
      eq({ '+', { '' } }, exec_lua('return { vim.g.clipboard_reg, vim.g.clipboard_lines }'))
    end)
  end)

  it('emits TermRequest events', function()
    local text = 'Hello from OSC 52'
    local encoded = exec_lua('return vim.base64.encode(...)', text)
    local expected = string.format('\027]52;;%s', encoded)

    exec_lua([[
      vim.g.termrequest_sequence = nil
      vim.api.nvim_create_autocmd('TermRequest', {
        callback = function(ev)
          vim.g.termrequest_sequence = ev.data.sequence
        end,
      })
    ]])

    local term = exec_lua(function()
      _G.input_data = ''
      return vim.api.nvim_open_term(0, {
        on_input = function(_, _, _, data)
          _G.input_data = _G.input_data .. data
        end,
      })
    end)
    api.nvim_chan_send(term, string.format('%s\027\\', expected))

    retry(nil, 1000, function()
      eq(text, exec_lua([[ return vim.g.clipboard_data ]]))
      eq(expected, eval('g:termrequest_sequence'))
    end)

    -- Clipboard query is forwarded to TermRequest, and Nvim answers it with an empty clipboard (for
    -- security).
    api.nvim_chan_send(term, '\027]52;c;?\027\\')
    retry(nil, 1000, function()
      eq('\027]52;c;?', eval('g:termrequest_sequence'))
      eq('\027]52;c;\027\\', exec_lua('return _G.input_data'))
    end)
  end)
end)
