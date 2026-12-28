if exists('g:loaded_clipboard_provider')
  finish
endif

function! provider#clipboard#Call(method, args) abort
  return v:lua.require'vim.os.clipboard'._call(a:method, a:args)
endfunction

" Calls a Vimscript function from g:clipboard, which cannot be passed to Lua.
function! provider#clipboard#CallConfig(method, reg, args) abort
  return call(s:config[a:method][a:reg], a:args)
endfunction

function! provider#clipboard#Executable() abort
  let s:config = deepcopy(get(g:, 'clipboard', {}))
  return v:lua.require'vim.os.clipboard'._detect()
endfunction

function! provider#clipboard#Error() abort
  return v:lua.require'vim.os.clipboard'._error()
endfunction

" Default to 0, in case of an error.
let g:loaded_clipboard_provider = 0
let g:loaded_clipboard_provider = empty(provider#clipboard#Executable()) ? 0 : 2
