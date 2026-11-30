local t = require('test.unit.testutil')
local ffi = t.ffi
local itp = t.gen_itp(t.it)
local lib = t.cimport(
  './src/nvim/api/private/helpers.h',
  './src/nvim/eval/vars.h',
  './src/nvim/msgpack_rpc/server.h'
)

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

    local names = { t.to_cstr(primary), t.to_cstr(extra) }
    local items = ffi.new('Object[2]')
    for i, addr in ipairs({ primary, extra }) do
      items[i - 1].type = lib.kObjectTypeString
      items[i - 1].data.string = { names[i], #addr }
    end
    local err = ffi.new('Error[1]', { { lib.kErrorTypeNone } })
    lib.set_vim_var_string(lib.VV_STARTREASON, t.to_cstr('restart!'), -1)
    lib.set_vim_var_nr(lib.VV_VIM_DID_ENTER, 0)
    local stdio = 1
    lib.server_prepare_restart(stdio, ffi.new('Array', { 2, 2, items }), err)
    t.eq(lib.kErrorTypeNone, err[0].type)

    t.eq(primary, vim.fn.serverstart(primary))
    t.eq(extra, vim.fn.serverstart((extra:gsub(':(%d+)$', ':00%1'))))
    lib.set_vim_var_nr(lib.VV_VIM_DID_ENTER, 1)
    t.matches('Failed to start server', t.pcall_err(vim.fn.serverstart, extra))
  end)
end)
