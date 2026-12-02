-- wgvim: Mermaid diagrams (*.mmd, *.mermaid) use the bundled tree-sitter parser
-- (tree-sitter-mermaid) instead of the regex syntax file, for all Mermaid diagram types and so
-- the reading aids (|wgvim-reading|) understand the structure. See |wgvim-mermaid|.
-- Without the parser (a build without it) the regex syntax file stays in use.
if not pcall(vim.treesitter.start) then
  return
end

-- Folds by diagram block when 'foldmethod' is "expr", as for Lua.
vim.wo[0][0].foldexpr = 'v:lua.vim.treesitter.foldexpr()'

vim.b.undo_ftplugin = (vim.b.undo_ftplugin or '')
  .. '\n call v:lua.vim.treesitter.stop()'
  .. '\n setl foldexpr<'
