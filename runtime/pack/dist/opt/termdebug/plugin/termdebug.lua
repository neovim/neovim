if vim.g.loaded_termdebug ~= nil then
  return
end
vim.g.loaded_termdebug = true
vim.g.termdebug_is_running = false

vim.api.nvim_create_user_command('Termdebug', function(ev)
  require('termdebug').start({ gdb_args = ev.fargs, proc_args = {}, run = ev.bang })
end, { nargs = '*', complete = 'file', bang = true, desc = 'Start debugging with gdb' })

vim.api.nvim_create_user_command('TermdebugCommand', function(ev)
  local args = ev.fargs
  require('termdebug').start({
    gdb_args = { args[1] },
    proc_args = vim.list_slice(args, 2),
    run = ev.bang,
  })
end, { nargs = '+', complete = 'file', bang = true, desc = 'Start debugging a command with gdb' })

-- This is global so that a user can create their mappings with this.
vim.cmd([[
function! TermDebugSendCommand(cmd) abort
  call v:lua.require'termdebug'.send_command(a:cmd)
endfunction
]])

local function set_highlights()
  local color = vim.o.background == 'light' and 'lightblue' or 'darkblue'
  vim.cmd.highlight(('default debugPC term=reverse ctermbg=%s guibg=%s'):format(color, color))
  vim.cmd.highlight('default debugBreakpoint term=reverse ctermbg=red guibg=red')
  vim.cmd.highlight('default debugBreakpointDisabled term=reverse ctermbg=gray guibg=gray')
end

vim.api.nvim_create_autocmd('ColorScheme', {
  group = vim.api.nvim_create_augroup('nvim.termdebug', {}),
  callback = set_highlights,
})
set_highlights()
