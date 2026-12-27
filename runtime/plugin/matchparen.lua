if vim.g.loaded_matchparen ~= nil then
  return
end
vim.g.loaded_matchparen = 1

local api = vim.api
local nvim_on = require('vim._core.util').nvim_on

vim.g.matchparen_timeout = vim.g.matchparen_timeout or 300
vim.g.matchparen_insert_timeout = vim.g.matchparen_insert_timeout or 60
vim.g.matchparen_disable_cursor_hl = vim.g.matchparen_disable_cursor_hl or 0

local function highlight()
  if vim.g.loaded_matchparen ~= nil then
    require('nvim.matchparen').highlight_matching_pair()
  end
end

local group = api.nvim_create_augroup('matchparen', { clear = true })
nvim_on(
  { 'CursorMoved', 'CursorMovedI', 'WinEnter', 'WinScrolled', 'TextChanged', 'TextChangedI' },
  group,
  highlight
)
nvim_on('BufWinEnter', group, function()
  nvim_on('SafeState', group, { once = true }, highlight)
end)
nvim_on({ 'WinLeave', 'BufLeave', 'TextChangedP' }, group, function()
  require('nvim.matchparen').remove_matches()
end)

api.nvim_create_user_command('DoMatchParen', function()
  vim.g.loaded_matchparen = 1
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
    require('nvim.matchparen').highlight_matching_pair(win)
  end
end, { desc = 'Highlight matching brackets' })

api.nvim_create_user_command('NoMatchParen', function()
  vim.g.loaded_matchparen = nil
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
    require('nvim.matchparen').remove_matches(win)
  end
end, { desc = 'Do not highlight matching brackets' })
