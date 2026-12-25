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

  it('works with --luamod-dev #27413', function()
    clear({ args = { '--luamod-dev' } })
    exec_lua(function()
      vim.loader.enable()

      require('vim.fs')

      -- try to load other vim submodules as well (Nvim Lua stdlib)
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

  local function setup_cache(dirlen)
    local root = vim.fs.abspath(t.tmpname(false))
    assert(t.mkdir(root))
    t.finally(function()
      n.rmdir(root)
    end)
    local dir = 'cache'
    if dirlen and t.is_os('win') then
      dir = ('x'):rep(math.max(1, dirlen - #root - 1))
    end
    exec_lua(function(path, cache)
      local cwd = vim.fn.chdir(path)
      vim.loader.path = cache
      vim.loader.enable()
      vim.fn.chdir(cwd)
    end, root, dir)
    return root, root .. '/' .. dir
  end

  it('bounds cache paths for long module names #25008 #29372', function()
    -- On Windows leave less than 143 bytes for the filename under MAX_PATH.
    local root, cache = setup_cache(160)
    assert(t.mkdir(root .. '/lua'))
    -- Percent encoding expands each '%' to three bytes. Only the middle differs.
    local part = ('%'):rep(45)
    for i = 1, 2 do
      local path = root .. '/lua/' .. part .. i .. part .. '.lua'
      t.write_file(path, 'return ' .. i, true)
      assert(vim.uv.fs_utime(path, 0, 0))
      eq(i, exec_lua('return assert(loadfile(...))()', path))
      -- Binary-only mode cannot load the source, so this must hit the cache.
      eq(i, exec_lua("return assert(loadfile(..., 'b'))()", path))
    end

    -- A size change must invalidate the shortened entry even with the same mtime.
    local name = part .. '1' .. part
    local path = root .. '/lua/' .. name .. '.lua'
    t.write_file(path, 'return 42', true)
    assert(vim.uv.fs_utime(path, 0, 0))
    eq(
      42,
      exec_lua(function(dir, mod)
        vim.opt.rtp:prepend(dir)
        return require(mod)
      end, root, name)
    )

    local files = vim.fn.readdir(cache)
    eq(2, #files)
    for _, file in ipairs(files) do
      assert(#file <= 143, file)
      if t.is_os('win') then
        assert(#cache + 1 + #file < 260, file)
      end
    end
  end)

  it('checks the source path when two modules have the same slug', function()
    local root = setup_cache()
    exec_lua(function()
      vim.fs.slug = function()
        return 'same'
      end
    end)
    for i = 1, 2 do
      local path = root .. '/' .. ('%'):rep(50) .. i .. '.lua'
      t.write_file(path, 'return ' .. i, true)
      assert(vim.uv.fs_utime(path, 0, 0))
      eq(i, exec_lua('return assert(loadfile(...))()', path))
    end
  end)

  it('loads the source when the cache directory disappears', function()
    local root, cache = setup_cache()
    assert(vim.uv.fs_rmdir(cache))
    local path = root .. '/module.lua'
    t.write_file(path, 'return 42', true)
    eq(42, exec_lua('return assert(loadfile(...))()', path))
  end)

  it('skips caching when the minimum slug would exceed MAX_PATH', function()
    t.skip(not t.is_os('win'), 'N/A for non-Windows')
    local root, cache = setup_cache(245)
    local path = root .. '/module.lua'
    t.write_file(path, 'return 42', true)
    eq(42, exec_lua('return assert(loadfile(...))()', path))
    eq({}, vim.fn.readdir(cache))
  end)

  it('can load long paths in a fast event', function()
    local root, cache = setup_cache()
    local path = root .. '/' .. ('%'):rep(50) .. '.lua'
    t.write_file(path, 'return 42', true)
    eq(
      42,
      exec_lua(function(name)
        local ok, result
        vim.uv.fs_stat(name, function()
          ok, result = pcall(function()
            return assert(loadfile(name))()
          end)
        end)
        assert(vim.wait(1000, function()
          return ok ~= nil
        end))
        assert(ok, result)
        return result
      end, path)
    )
    eq({}, vim.fn.readdir(cache))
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
