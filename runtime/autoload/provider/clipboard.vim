" Vimscript functions in g:clipboard cannot be passed to Lua.
function! provider#clipboard#SaveConfig() abort
  let s:config = deepcopy(g:clipboard)
endfunction

function! provider#clipboard#CallConfig(method, reg, args) abort
  return call(s:config[a:method][a:reg], a:args)
endfunction

" Deprecated: use has('clipboard') instead.
function! provider#clipboard#Executable() abort
  call v:lua.vim.deprecate('provider#clipboard#Executable()', "has('clipboard')", '0.16')
  return v:lua.require'vim.os.clipboard'._detect()
endfunction

" Deprecated: use :checkhealth instead.
function! provider#clipboard#Error() abort
  call v:lua.vim.deprecate('provider#clipboard#Error()', ':checkhealth vim.provider', '0.16')
  return v:lua.require'vim.os.clipboard'._error()
endfunction

" Sets g:loaded_clipboard_provider, see |provider-reload|.
call has('clipboard')
