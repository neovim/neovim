-- File-watcher backing for the 'autoread' option.
-- Lives here (not in vim/_core/defaults.lua) so that `-u NONE` / `--noplugin`
-- skip it: the BufReadPost/BufWritePost autocmds it registers would otherwise
-- show up in every test that inspects the autocmd list. Matches the pattern
-- used by runtime/plugin/matchparen.lua.

if vim.g.loaded_autoread ~= nil then
  return
end
vim.g.loaded_autoread = 1

-- file watchers on Windows lock certain files from being renamed. Can be removed after
-- https://github.com/libuv/libuv/issues/5490 is fixed
if vim.fn.has('win32') == 1 then
  return
end
require('nvim.autoread').enable()
