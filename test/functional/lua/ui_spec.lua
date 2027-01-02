local t = require('test.testutil')
local n = require('test.functional.testnvim')()

local describe, it, before_each = t.describe, t.it, t.before_each
local eq = t.eq
local ok = t.ok
local exec_lua = n.exec_lua
local clear = n.clear
local feed = n.feed
local eval = n.eval
local is_ci = t.is_ci
local is_os = t.is_os
local poke_eventloop = n.poke_eventloop

describe('vim.ui', function()
  before_each(function()
    clear({ args_rm = { '-u' }, args = { '--clean' } })
  end)

  describe('input()', function()
    it('can input text', function()
      local result = exec_lua [[
        local opts = {
            prompt = 'Input: ',
        }
        local input
        local cb = function(item)
          input = item
        end
        -- input would require input and block the test;
        local prompt
        vim.fn.input = function(opts)
          prompt = opts.prompt
          return "Inputted text"
        end
        vim.ui.input(opts, cb)
        vim.wait(100, function() return input ~= nil end)
        return {input, prompt}
      ]]
      eq('Inputted text', result[1])
      eq('Input: ', result[2])
    end)

    it('can input text on nil opt', function()
      feed(':lua vim.ui.input(nil, function(input) result = input end)<cr>')
      eq('', eval('v:errmsg'))
      feed('Inputted text<cr>')
      eq('Inputted text', exec_lua('return result'))
    end)

    it('can input text on {} opt', function()
      feed(':lua vim.ui.input({}, function(input) result = input end)<cr>')
      eq('', eval('v:errmsg'))
      feed('abcdefg<cr>')
      eq('abcdefg', exec_lua('return result'))
    end)

    it('can input empty text #18144', function()
      feed(':lua vim.ui.input({}, function(input) result = input end)<cr>')
      feed('<cr>')
      eq('', exec_lua('return result'))
    end)

    it('can input empty text with cancelreturn opt #18144', function()
      feed(':lua vim.ui.input({ cancelreturn = "CANCEL" }, function(input) result = input end)<cr>')
      feed('<cr>')
      eq('', exec_lua('return result'))
    end)

    it('can return nil when aborted with ESC #18144', function()
      feed(':lua result = "on_confirm not called"<cr>')
      feed(':lua vim.ui.input({}, function(input) result = input end)<cr>')
      feed('Inputted Text<esc>')
      -- Note: When `result == nil`, exec_lua('returns result') returns vim.NIL
      eq(true, exec_lua('return (nil == result)'))
    end)

    it('can return opts.cancelreturn when aborted with ESC with cancelreturn opt #18144', function()
      feed(':lua result = "on_confirm not called"<cr>')
      feed(':lua vim.ui.input({ cancelreturn = "CANCEL" }, function(input) result = input end)<cr>')
      feed('Inputted Text<esc>')
      eq('CANCEL', exec_lua('return result'))
    end)

    it('can return nil when interrupted with Ctrl-C #18144', function()
      feed(':lua result = "on_confirm not called"<cr>')
      feed(':lua vim.ui.input({}, function(input) result = input end)<cr>')
      poke_eventloop() -- This is needed because Ctrl-C flushes input
      feed('Inputted Text<c-c>')
      eq(true, exec_lua('return (nil == result)'))
    end)

    it(
      'can return the identical object when an arbitrary opts.cancelreturn object is given',
      function()
        feed(':lua fn = function() return 42 end<CR>')
        eq(42, exec_lua('return fn()'))
        feed(':lua vim.ui.input({ cancelreturn = fn }, function(input) result = input end)<cr>')
        feed('cancel<esc>')
        eq(true, exec_lua('return (result == fn)'))
        eq(42, exec_lua('return result()'))
      end
    )
  end)

  describe('open()', function()
    it('validation', function()
      if is_os('win') or not is_ci('github') then
        exec_lua [[vim.system = function() return { wait=function() return { code=3 } end } end]]
      end
      if not is_os('bsd') then
        local rv = exec_lua([[
          local cmd, err = vim.ui.open('non-existent-file')
          if err and err:find('no handler found') then
            return -1
          end
          return cmd:wait(100).code
        ]])
        ok(type(rv) == 'number' and rv ~= 0, 'nonzero exit code', rv)
      end

      exec_lua [[
        vim.fn.has = function() return 0 end
        vim.fn.executable = function() return 0 end
      ]]
      eq(
        'vim.ui.open: no handler found (tried: wslview, explorer.exe, xdg-open, lemonade)',
        exec_lua [[local _, err = vim.ui.open('foo') ; return err]]
      )
    end)

    it('escapes cmd.exe metacharacters #41337', function()
      eq(
        {
          { 'cmd.exe', '/c', 'start', '', 'https://example.com/?q=^&^|^<^>^^^%^!' },
          { 'cmd.exe', '/c', 'start', '', 'C:/a^&b.pdf' },
          -- Not escaped: libuv quotes it.
          { 'cmd.exe', '/c', 'start', '', 'C:/a b&c.pdf' },
          -- Quotes cannot end the quoting done by libuv.
          { 'cmd.exe', '/c', 'start', '', 'C:/a^%22^&b^&^%22' },
          { 'cmd.exe', '/c', 'start', '', 'C:/a b%22&c&%22' },
          -- libuv does not quote other whitespace.
          { 'cmd.exe', '/c', 'start', '', 'C:/a\f^&b' },
        },
        exec_lua(function()
          vim.fn.has = function(feat)
            return feat == 'win32' and 1 or 0
          end
          local captured --- @type string[]
          vim.system = function(cmd)
            captured = cmd
            return {
              wait = function()
                return { code = 0 }
              end,
            }
          end
          local cmds = {} --- @type string[][]
          for _, path in ipairs({
            'https://example.com/?q=&|<>^%!',
            'C:/a&b.pdf',
            'C:/a b&c.pdf',
            'C:/a"&b&"',
            'C:/a b"&c&"',
            'C:/a\f&b',
          }) do
            vim.ui.open(path)
            cmds[#cmds + 1] = captured
          end
          return cmds
        end)
      )
    end)

    it('opt.cmd #29490', function()
      t.matches(
        'ENOENT: no such file or directory',
        t.pcall_err(exec_lua, function()
          vim.ui.open('foo', { cmd = { 'non-existent-tool' } })
        end)
      )

      eq(
        {
          code = 0,
          signal = 0,
          stderr = '',
          stdout = 'arg1=arg1;arg2=https://example.com;',
        },
        exec_lua(function(cmd_)
          local cmd, err = vim.ui.open('https://example.com', { cmd = cmd_ })
          assert(cmd and not err)
          return cmd:wait()
        end, { n.testprg('printargs-test'), 'arg1' })
      )

      -- Expands a path containing ":".
      eq(
        ('arg1=%s/a:b;'):format(vim.fs.normalize('~')),
        exec_lua(function(opener)
          return vim.ui.open('~/a:b', { cmd = { opener } }):wait().stdout
        end, n.testprg('printargs-test'))
      )
    end)

    it('can reuse opt.cmd without accumulating paths', function()
      eq(
        'arg1=arg1;arg2=https://example.com/second;',
        exec_lua(function(opener)
          local opts = { cmd = { opener, 'arg1' } }
          vim.ui.open('https://example.com/first', opts):wait()
          return vim.ui.open('https://example.com/second', opts):wait().stdout
        end, n.testprg('printargs-test'))
      )
    end)

    it('passes an AT URI to the opener unchanged', function()
      local uri = 'at://did:plc:635xovhsdw27inbgxukm3qtp/app.bsky.feed.post/3n4ayt567fk2o'
      eq(
        ('arg1=%s;'):format(uri),
        exec_lua(function(path, opener)
          return vim.ui.open(path, { cmd = { opener } }):wait().stdout
        end, uri, n.testprg('printargs-test'))
      )
    end)

    it('gx finds treesitter URLs at the cursor', function()
      local function urls(lang, line, col)
        return exec_lua(function()
          vim.api.nvim_buf_set_lines(0, 0, -1, false, { line })
          vim.treesitter.start(0, lang)
          vim.treesitter.get_parser(0, lang):parse(true)
          vim.api.nvim_win_set_cursor(0, { 1, col })
          return vim.ui._get_urls()
        end)
      end

      local md = '[a](https://a.b) [c](https://d.e) f'
      eq({ 'https://a.b' }, urls('markdown', md, 1)) -- "a"
      eq({ 'https://a.b' }, urls('markdown', md, 4)) -- start of the URL
      eq({ 'https://d.e' }, urls('markdown', md, 18)) -- "c"
      eq({ 'f' }, urls('markdown', md, 34)) -- no URL

      local help = 'see https://a.b foo'
      eq({ 'see' }, urls('vimdoc', help, 0))
      eq({ 'https://a.b' }, urls('vimdoc', help, 4))
      eq({ 'https://a.b' }, urls('vimdoc', help, 15)) -- right after the URL
      eq({ 'foo' }, urls('vimdoc', help, 16))
    end)

    it('gx on a help tag opens URL', function()
      n.command('helptags $VIMRUNTIME/doc')
      n.command('help nvim.txt')

      local link_ns = n.api.nvim_create_namespace('nvim.help.urls')
      local tag = n.api.nvim_buf_get_extmarks(0, link_ns, 0, -1, {
        limit = 1,
        details = true,
      })[1]

      local url = tag[4].url
      assert(url)

      --- points to the neovim.io site
      eq(true, vim.startswith(url, 'https://neovim.io/doc'))

      -- tag is URI encoded
      local param = url:match('%?tag=(.*)')
      local tagname =
        n.api.nvim_buf_get_text(0, tag[2], tag[3], tag[4].end_row, tag[4].end_col, {})[1]
      eq(vim.uri.encode(tagname), param)

      -- non-nvim tags are ignored
      local buf = n.api.nvim_create_buf(false, false)
      n.api.nvim_buf_set_lines(buf, 0, 0, false, {
        '|nonexisting|',
      })
      n.api.nvim_set_option_value('filetype', 'help', { buf = buf, scope = 'local' })
      local tags = n.api.nvim_buf_get_extmarks(buf, link_ns, 0, -1, {})
      eq(0, #tags)
    end)

    it('forwards on_exit to vim.system()', function()
      local code = exec_lua([[
        local result
        local cmd, err = vim.ui.open('https://example.com', {
          cmd = { 'sh', '-c', 'exit 3' },
          on_exit = function(rv)
            result = rv.code
          end,
        })
        assert(cmd and not err)
        vim.wait(1000, function() return result ~= nil end)
        return result
      ]])
      eq(3, code)
    end)

    it('gx reports nonzero exit asynchronously without timing out long-running openers', function()
      if is_os('win') then
        return
      end

      exec_lua([[
        _G._gx_test = {
          notices = {},
          orig_notify = vim.notify,
          orig_get_open_cmd = vim.ui._get_open_cmd,
          orig_open = vim.ui.open,
        }
        vim.notify = function(msg, level)
          table.insert(_G._gx_test.notices, { msg = msg, level = level })
        end
      ]])

      local function restore()
        exec_lua([[
          local s = _G._gx_test
          if s then
            vim.ui.open = s.orig_open
            vim.ui._get_open_cmd = s.orig_get_open_cmd
            vim.notify = s.orig_notify
            _G._gx_test = nil
          end
        ]])
      end

      local function run_gx(uri, sh_cmd, wait_ms)
        exec_lua(
          [[
          local uri, sh_cmd = ...
          local s = _G._gx_test
          s.called = 0
          s.exited = false
          s.spawn_cmd = nil
          s.spawn_err = nil
          vim.ui.open = function(path, opt)
            s.called = s.called + 1
            opt = opt or {}
            local orig_on_exit = opt.on_exit
            opt.cmd = { 'sh', '-c', sh_cmd }
            opt.on_exit = function(rv)
              if orig_on_exit then
                orig_on_exit(rv)
              end
              s.exited = true
            end
            s.spawn_cmd, s.spawn_err = s.orig_open(path, opt)
            return s.spawn_cmd, s.spawn_err
          end
          vim.api.nvim_buf_set_lines(0, 0, -1, false, { uri })
          vim.api.nvim_win_set_cursor(0, { 1, 0 })
        ]],
          uri,
          sh_cmd
        )

        feed('gx')

        return exec_lua(
          [[
          local uri, sh_cmd, wait_ms = ...
          local s = _G._gx_test
          assert(s.called == 1, 'expected vim.ui.open called once, got ' .. s.called .. ' for ' .. uri)
          assert(s.spawn_cmd and not s.spawn_err, 'vim.ui.open failed: ' .. tostring(s.spawn_err))
          local waited = vim.wait(wait_ms, function() return s.exited end, 25)
          assert(waited, 'opener did not exit in time for: ' .. sh_cmd)
          -- Drain scheduled notification callbacks.
          vim.wait(100, function() return false end)
          return {
            count = #s.notices,
            last = s.notices[#s.notices] and s.notices[#s.notices].msg or '',
          }
        ]],
          uri,
          sh_cmd,
          wait_ms
        )
      end

      local ok_run, err_run = pcall(function()
        local res_ok = run_gx('https://example.com/ok', 'exit 0', 2000)
        eq(0, res_ok.count)

        local res_fail = run_gx('https://example.com/fail', 'exit 3', 2000)
        eq(1, res_fail.count)
        ok(res_fail.last:find('command failed %(3%)') ~= nil, 'expected failed (3)', res_fail.last)

        local res_slow = run_gx('https://example.com/slow', 'sleep 1.2; exit 0', 4000)
        eq(1, res_slow.count)

        -- Preserve immediate handler-not-found error without calling on_exit.
        exec_lua([[
          local s = _G._gx_test
          vim.ui.open = s.orig_open
          vim.ui._get_open_cmd = function()
            return nil, 'vim.ui.open: no handler found'
          end
          vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'https://example.com/missing' })
          vim.api.nvim_win_set_cursor(0, { 1, 0 })
        ]])

        feed('gx')

        local res_missing = exec_lua([[
          local s = _G._gx_test
          return {
            count = #s.notices,
            last = s.notices[#s.notices] and s.notices[#s.notices].msg or '',
          }
        ]])
        eq(2, res_missing.count)
        ok(
          res_missing.last:find('no handler found') ~= nil,
          'expected no handler found',
          res_missing.last
        )
      end)

      restore()
      assert(ok_run, err_run)
    end)
  end)
end)
