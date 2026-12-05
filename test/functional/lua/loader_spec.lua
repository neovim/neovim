-- Test suite for testing interactions with API bindings
local t = require('test.testutil')
local n = require('test.functional.testnvim')()

local describe, it, before_each = t.describe, t.it, t.before_each
local exec_lua = n.exec_lua
local command = n.command
local clear = n.clear
local eq = t.eq

describe('vim.loader', function()
  before_each(clear)

  it('can be disabled', function()
    exec_lua(function()
      local orig_loader = _G.loadfile
      local orig_loaders = { unpack(package.loaders) }
      vim.loader.enable()
      assert(orig_loader ~= _G.loadfile)
      vim.loader.enable(false)
      assert(orig_loader == _G.loadfile)
      assert(vim.deep_equal(orig_loaders, package.loaders))
    end)
  end)

  it('wgvim: keeps no compiled chunks, and runs none that are in the cache', function()
    local r = exec_lua(function()
      vim.loader.enable()
      local file = vim.fn.tempname() .. '.lua'
      vim.fn.writefile({ 'return "from the file"' }, file)
      -- What Nvim's loader would read instead of the file: a cache entry whose header matches
      -- the file's size and time stamp. Nothing checks the chunk itself.
      local stat = assert(vim.uv.fs_stat(file))
      local dir = vim.fn.stdpath('cache') .. '/luac'
      vim.fn.mkdir(dir, 'p')
      local before = #vim.fn.readdir(dir)
      local entry = ('%s/%sc'):format(dir, vim.uri_encode(vim.fs.normalize(file), 'rfc2396'))
      local f = assert(io.open(entry, 'wb'))
      f:write(('4,%d,%d,%d\0'):format(stat.size, stat.mtime.sec, stat.mtime.nsec))
      f:write('return "from the cache"')
      f:close()
      local first = assert(loadfile(file))()
      vim.fn.delete(entry)
      -- Loading writes nothing there either.
      local second = assert(loadfile(file))()
      return { first, second, #vim.fn.readdir(dir) - before }
    end)
    eq({ 'from the file', 'from the file', 0 }, r)
  end)

  it('works with --luamod-dev #27413', function()
    clear({ args = { '--luamod-dev' } })
    exec_lua(function()
      vim.loader.enable()

      require('vim.fs')

      -- try to load other vim submodules as well (wgvim Lua stdlib)
      for key, _ in pairs(vim._submodules) do
        local modname = 'vim.' .. key -- e.g. "vim.fs"

        local lhs = vim[key]
        local rhs = require(modname)
        assert(
          lhs == rhs,
          ('%s != require("%s"), %s != %s'):format(modname, modname, tostring(lhs), tostring(rhs))
        )
      end
    end)
  end)

  it('handles changing files #23027', function()
    exec_lua(function()
      vim.loader.enable()
    end)

    local tmp = t.tmpname()
    command('edit ' .. tmp)

    eq(
      1,
      exec_lua(function()
        vim.api.nvim_buf_set_lines(0, 0, -1, true, { '_G.TEST=1' })
        vim.cmd.write()
        loadfile(tmp)()
        return _G.TEST
      end)
    )

    -- fs latency
    vim.uv.sleep(10)

    eq(
      2,
      exec_lua(function()
        vim.api.nvim_buf_set_lines(0, 0, -1, true, { '_G.TEST=2' })
        vim.cmd.write()
        loadfile(tmp)()
        return _G.TEST
      end)
    )
  end)

  it('handles % signs in modpath #24491', function()
    exec_lua [[
      vim.loader.enable()
    ]]

    local tmp = t.tmpname(false)
    assert(t.mkdir(tmp))
    assert(t.mkdir(tmp .. '/%'))
    local tmp1 = tmp .. '/%/x'
    local tmp2 = tmp .. '/%%x'

    t.write_file(tmp1, 'return 1', true)
    t.write_file(tmp2, 'return 2', true)
    vim.uv.fs_utime(tmp1, 0, 0)
    vim.uv.fs_utime(tmp2, 0, 0)
    eq(1, exec_lua('return loadfile(...)()', tmp1))
    eq(2, exec_lua('return loadfile(...)()', tmp2))
  end)

  it('indents error message #29809', function()
    local errmsg = exec_lua [[
      vim.loader.enable()
      local _, errmsg = pcall(require, 'non_existent_module')
      return errmsg
    ]]
    local errors = vim.split(errmsg, '\n')
    eq("\tcache_loader: module 'non_existent_module' not found", errors[3])
    eq("\tcache_loader_lib: module 'non_existent_module' not found", errors[4])
  end)
end)
