local t = require('test.unit.testutil')
local ffi = t.ffi
local itp = t.gen_itp(t.it)
local lib = t.cimport(
  './src/nvim/api/private/helpers.h',
  './src/nvim/eval/vars.h',
  './src/nvim/memory.h',
  './src/nvim/msgpack_rpc/server.h'
)

local function prepare_restart(addrs, paths)
  local strings = {}
  local function as_array(values)
    local items = ffi.new('Object[?]', #values)
    for i, addr in ipairs(values) do
      local str = t.to_cstr(addr)
      strings[#strings + 1] = str
      items[i - 1].type = lib.kObjectTypeString
      items[i - 1].data.string = { str, #addr }
    end
    strings[#strings + 1] = items
    return ffi.new('Array', { #values, #values, items })
  end
  local err = ffi.new('Error[1]', { { lib.kErrorTypeNone } })
  lib.set_vim_var_string(lib.VV_STARTREASON, t.to_cstr('restart!'), -1)
  lib.server_prepare_restart(1, as_array(addrs), as_array(paths), 0, err)
  local result = err[0].type
  lib.api_clear_error(err)
  return result
end

t.describe('inherited server listeners', function()
  itp('reuses inherited fixed listeners only during startup', function()
    t.skip(t.is_os('win'), 'Windows binds inherited listeners after the parent closes stdio')
    local primary = vim.fn.serverstart('127.0.0.1:0')
    local extra = vim.fn.serverstart('127.0.0.1:0')
    vim.fn.serverstop(extra)
    t.finally(function()
      for _, addr in ipairs({ primary, extra }) do
        if vim.list_contains(vim.fn.serverlist(), addr) then
          vim.fn.serverstop(addr)
        end
      end
    end)

    lib.set_vim_var_nr(lib.VV_VIM_DID_ENTER, 0)
    local addrs = { primary, extra }
    t.eq(lib.kErrorTypeNone, prepare_restart(addrs, addrs))

    t.eq(primary, vim.fn.serverstart(primary))
    t.eq(extra, vim.fn.serverstart((extra:gsub(':(%d+)$', ':00%1'))))
    lib.set_vim_var_nr(lib.VV_VIM_DID_ENTER, 1)
    t.matches('Failed to start server', t.pcall_err(vim.fn.serverstart, extra))
  end)

  itp('closes and restores a relative socket at its original path after :cd', function()
    t.skip(t.is_os('win'), 'Unix socket paths')
    local cwd = assert(vim.uv.cwd())
    local dir = assert(vim.uv.fs_mkdtemp(cwd .. '/Xrst-XXXXXX'))
    local addr, path = './s', dir .. '/s'
    t.finally(function()
      if vim.list_contains(vim.fn.serverlist(), addr) then
        vim.fn.serverstop(addr)
      end
      vim.fn.chdir(cwd)
      vim.fn.delete(dir, 'rf')
    end)
    vim.cmd.cd(vim.fn.fnameescape(dir))
    t.eq(addr, vim.fn.serverstart(addr))
    vim.cmd.cd(vim.fn.fnameescape(cwd))
    local count = ffi.new('size_t[1]')
    local paths = lib.server_address_list(count, true)
    local stored = ffi.string(paths[count[0] - 1])
    for i = 0, tonumber(count[0]) - 1 do
      lib.xfree(paths[i])
    end
    lib.xfree(paths)
    t.eq(path, stored)
    t.eq(1, vim.fn.serverstop(addr))
    t.eq(nil, vim.uv.fs_lstat(path))

    t.eq(lib.kErrorTypeNone, prepare_restart({ addr }, { stored }))
    t.eq('socket', assert(vim.uv.fs_lstat(path)).type)
    t.eq(cwd, vim.uv.cwd())
    t.eq(1, vim.fn.serverstop(addr))
    t.eq(nil, vim.uv.fs_lstat(path))
  end)

  itp('preserves files and symlinks occupying a released listener path', function()
    t.skip(t.is_os('win'), 'Unix socket paths')
    local dir = assert(vim.uv.fs_mkdtemp('Xrst-XXXXXX'))
    local addr = './' .. dir .. '/s'
    t.finally(function()
      vim.fn.delete(dir, 'rf')
    end)
    local path = assert(vim.uv.cwd()) .. '/' .. dir .. '/s'
    t.eq(addr, vim.fn.serverstart(addr))
    t.eq(1, vim.fn.serverstop(addr))
    t.write_file(path, 'contents')
    t.eq(lib.kErrorTypeException, prepare_restart({ addr }, { path }))
    t.ok(lib.server_resume_listener(t.to_cstr(addr), t.to_cstr(path)) < 0)
    t.eq('contents', t.read_file(path))

    assert(vim.uv.fs_rename(path, path .. '.file'))
    assert(vim.uv.fs_symlink(path .. '.file', path))
    t.eq(lib.kErrorTypeException, prepare_restart({ addr }, { path }))
    t.ok(lib.server_resume_listener(t.to_cstr(addr), t.to_cstr(path)) < 0)
    t.eq('link', assert(vim.uv.fs_lstat(path)).type)
    t.eq('contents', t.read_file(path))

    assert(vim.uv.fs_unlink(path))
    t.eq(0, lib.server_resume_listener(t.to_cstr(addr), t.to_cstr(path)))
    assert(vim.uv.fs_rename(path, path .. '.socket'))
    t.write_file(path, 'replacement')
    t.eq(1, vim.fn.serverstop(addr))
    t.eq('replacement', t.read_file(path))
  end)
end)
