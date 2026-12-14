" Vim indent file
" Language:	Swift
" Maintainer:	Emir SARI <bitigchi@me.com>
" Last Change:	2026 Dec 03

if (exists("b:did_indent"))
  finish
endif
let b:did_indent = 1

setlocal autoindent smartindent
let b:undo_indent = "setlocal autoindent< smartindent<"
