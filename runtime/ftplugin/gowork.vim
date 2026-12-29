" Vim filetype plugin file
" Language:    Go Workspace (https://go.dev/ref/mod#go-work-file)
" Maintainer:  Fionn Fitzmaurice (github.com/fionn)
" Last Change: 2026 Dec 25

if exists('b:did_ftplugin')
  finish
endif
let b:did_ftplugin = 1

setlocal noexpandtab
setlocal formatoptions-=t formatoptions-=c
setlocal commentstring=//\ %s

let b:undo_ftplugin = 'setl et< fo< cms<'
