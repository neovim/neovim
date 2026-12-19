local t = require('test.testutil')
local n = require('test.functional.testnvim')()

local describe, it, before_each = t.describe, t.it, t.before_each
local clear = n.clear
local eq = t.eq
local exec_lua = n.exec_lua

describe('|api-fast| functions', function()
  before_each(clear)

  it('callable in a fast event', function()
    local out = exec_lua(function()
      local result
      vim.uv.os_setenv('XTEST_FAST', 'x')
      local timer = assert(vim.uv.new_timer())
      timer:start(0, 0, function()
        timer:close()
        local ok
        ok, result = pcall(function()
          return {
            byteidx = vim.fn.byteidx('héllo', 2),
            char2nr = vim.fn.char2nr('A'),
            charidx = vim.fn.charidx('héllo', 3),
            getenv = vim.env.XTEST_FAST,
            in_fast = vim.in_fast_event(),
            keycode = vim.keycode('<C-a>'),
            keytrans = vim.fn.keytrans(vim.keycode('<C-Home>')),
            nr2char = vim.fn.nr2char(65),
            nvim_chan_set = vim.api.nvim_chan_set(1, { detach = false }) == nil,
            nvim_create_autocmd = vim.api.nvim_create_autocmd('User', {
              pattern = 'Fast',
              callback = function() end,
            }) > 0,
            nvim_replace_termcodes = vim.api.nvim_replace_termcodes('<Esc>', true, true, true),
            sha256 = vim.fn.sha256('abc'),
            str2list = vim.fn.str2list('AB'),
            strcharlen = vim.fn.strcharlen('abc'),
            strcharpart = vim.fn.strcharpart('héllo', 1, 2),
            strchars = vim.fn.strchars('abc'),
            strdisplaywidth = vim.fn.strdisplaywidth('ab'),
            strgetchar = vim.fn.strgetchar('abc', 1),
            strlen = vim.fn.strlen('abc'),
            strpart = vim.fn.strpart('abcdef', 1, 3),
            strtrans = vim.fn.strtrans('a\001b'),
            tr = vim.fn.tr('abc', 'ab', 'AB'),
            trim = vim.fn.trim('  x  '),
            utf16idx = vim.fn.utf16idx('abc', 2),
          }
        end)
      end)
      vim.wait(2000, function()
        return result ~= nil
      end)
      return result
    end)
    eq({
      byteidx = 3,
      char2nr = 65,
      charidx = 2,
      getenv = 'x',
      in_fast = true,
      keycode = '\1', -- <C-a>
      keytrans = '<C-Home>',
      nr2char = 'A',
      nvim_chan_set = true,
      nvim_create_autocmd = true,
      nvim_replace_termcodes = '\27', -- <Esc>
      sha256 = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      str2list = { 65, 66 },
      strcharlen = 3,
      strcharpart = 'él',
      strchars = 3,
      strdisplaywidth = 2,
      strgetchar = 98,
      strlen = 3,
      strpart = 'bcd',
      strtrans = 'a^Ab',
      tr = 'ABc',
      trim = 'x',
      utf16idx = 2,
    }, out)
  end)

  it('do not trigger os_breakcheck()', function()
    local res = exec_lua(function()
      local polls = 0
      -- os_breakcheck() polls the event loop (loop_poll_events), which fires a uv_check handle.
      local chk = assert(vim.uv.new_check())
      chk:start(function()
        polls = polls + 1
      end)
      local function polled(fn)
        polls = 0
        vim.uv.sleep(30) -- Ensure that {line,fast}_breakcheck() poll within 1/1024 calls.
        fn()
        return polls ~= 0
      end

      -- Big (multibyte) input => per-char fast_breakcheck() would exceed 1024 calls. Small input
      -- could pass (false negative).
      local big = ('héllo wörld '):rep(1000) -- 12K chars.

      local aupat = ('a'):rep(80000) -- Must stay under the "E339: Pattern too long" limit.
      vim.api.nvim_create_autocmd('User', { pattern = aupat, callback = function() end })

      local cases = {
        byteidx = function()
          vim.fn.byteidx(big, 5000)
        end,
        char2nr = function()
          vim.fn.char2nr('A')
        end,
        charidx = function()
          vim.fn.charidx(big, 5000)
        end,
        getenv = function()
          -- Unset, so getenv() computes it.
          vim.env.VIMRUNTIME = nil
          vim.fn.getenv('VIMRUNTIME')
        end,
        keycode = function()
          vim.keycode('<C-a>')
        end,
        keytrans = function()
          vim.fn.keytrans(vim.keycode('<C-Home>'))
        end,
        nr2char = function()
          vim.fn.nr2char(65)
        end,
        nvim_chan_set = function()
          vim.api.nvim_chan_set(1, { detach = false })
        end,
        nvim_create_autocmd = function()
          -- Intentionally NON-matching pattern: want to test pattern comparison, not the per-match
          -- poll in aucmd_next().
          vim.api.nvim_exec_autocmds('User', { pattern = aupat .. 'x' })
        end,
        nvim_replace_termcodes = function()
          vim.api.nvim_replace_termcodes('<Esc>', true, true, true)
        end,
        sha256 = function()
          vim.fn.sha256(big)
        end,
        str2list = function()
          vim.fn.str2list(big)
        end,
        strcharlen = function()
          vim.fn.strcharlen(big)
        end,
        strcharpart = function()
          vim.fn.strcharpart(big, 1, 2)
        end,
        strchars = function()
          vim.fn.strchars(big)
        end,
        strdisplaywidth = function()
          vim.fn.strdisplaywidth(big)
        end,
        strgetchar = function()
          vim.fn.strgetchar(big, 5000)
        end,
        strlen = function()
          vim.fn.strlen(big)
        end,
        strpart = function()
          vim.fn.strpart(big, 1, 3)
        end,
        strtrans = function()
          vim.fn.strtrans(big)
        end,
        tr = function()
          vim.fn.tr(big, 'ho', 'HO')
        end,
        trim = function()
          vim.fn.trim(big)
        end,
        utf16idx = function()
          vim.fn.utf16idx(big, 5000)
        end,
      }

      local bad = {}
      for name, fn in pairs(cases) do
        if polled(fn) then
          bad[#bad + 1] = name
        end
      end
      table.sort(bad)

      -- Positive control: a Vimscript loop calls line_breakcheck() every iteration.
      local control = polled(function()
        vim.api.nvim_exec2('for i in range(100)|endfor', {})
      end)

      chk:stop()
      chk:close()
      return { bad = bad, control = control }
    end)

    eq(true, res.control) -- Confirm our detector actually works: breakcheck was seen.
    eq({}, res.bad) -- No api-fast function polled the event-loop.
  end)
end)
