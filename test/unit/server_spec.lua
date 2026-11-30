local t = require('test.testutil')
local server = require('vim._core.server')

t.describe('rebind_after_restart', function()
  t.it('reuses the bound primary and starts the remaining listeners', function()
    t.skip(t.is_os('win'), 'Windows rebinds listeners asynchronously')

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

    server.rebind_after_restart({ primary, extra }, 0)
    local listeners = vim.fn.serverlist()
    t.eq(true, vim.list_contains(listeners, primary))
    t.eq(true, vim.list_contains(listeners, extra))
  end)
end)
