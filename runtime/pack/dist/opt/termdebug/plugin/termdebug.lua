if vim.g.loaded_termdebug ~= nil then
  return
end
vim.g.loaded_termdebug = true
vim.g.termdebug_is_running = false

vim.api.nvim_create_user_command('Termdebug', function(ev)
  require('termdebug').start({ args = ev.fargs, run = ev.bang, mods = ev.smods })
end, { nargs = '*', complete = 'file', bang = true, desc = 'Start debugging with gdb' })

-- This is global so that a user can create their mappings with this.
vim.cmd([[
function! TermDebugSendCommand(cmd) abort
  call v:lua.require'termdebug'.send_command(a:cmd)
endfunction
]])

vim.api.nvim_set_hl(0, 'debugPC', { default = true, link = 'Visual' })
vim.api.nvim_set_hl(0, 'debugBreakpoint', { default = true, link = 'DiagnosticSignError' })
vim.api.nvim_set_hl(0, 'debugBreakpointDisabled', { default = true, link = 'NonText' })
