local M = {}

M.check = function()
  vim.health.start('try-catch')
  vim.cmd([[
    try
      echoerr 1
      let g:msg = 'uncaught'
    catch
      let g:msg = 'caught'
    endtry
  ]])
  vim.health.ok(vim.g.msg)
  vim.g.msg = nil
end

return M
