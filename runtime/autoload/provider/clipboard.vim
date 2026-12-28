if exists('g:loaded_clipboard_provider')
  finish
endif

function! provider#clipboard#Call(method, args) abort
  return s:LuaCall(a:method, a:args)
endfunction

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

" Default to 0, in case of an error.
let g:loaded_clipboard_provider = 0
" Unlike v:lua, a funcref can be called in the sandbox.
let s:LuaCall = luaeval("require('vim.os.clipboard')._call")
let g:loaded_clipboard_provider = empty(v:lua.require'vim.os.clipboard'._detect()) ? 0 : 2
