if vim.g.loaded_matchit ~= nil then
  return
end
vim.g.loaded_matchit = 1

local default_maps = {} ---@type { mode: string, lhs: string, plug: string, desc: string }[]

local prefixes = { n = 'Normal', x = 'Visual', o = 'Operation' }

---@param modes string[]
---@param lhs string
---@param name string Name of the <Plug> mapping without the mode.
---@param desc string
---@param rhs fun()
local function map(modes, lhs, name, desc, rhs)
  for _, mode in ipairs(modes) do
    local plug = ('<Plug>(Matchit%s%s)'):format(prefixes[mode], name)
    vim.keymap.set(mode, plug, rhs, { desc = desc })
    table.insert(default_maps, { mode = mode, lhs = lhs, plug = plug, desc = desc })
  end
end

map({ 'n', 'x', 'o' }, '%', 'Forward', 'Go to the next matching delimiter', function()
  require('nvim.matchit').jump(1)
end)
map({ 'n', 'x', 'o' }, 'g%', 'Backward', 'Go to the previous matching delimiter', function()
  require('nvim.matchit').jump(-1)
end)
map({ 'n', 'x', 'o' }, ']%', 'MultiForward', 'Go to the next outer delimiter', function()
  require('nvim.matchit').jump_outer(1)
end)
map({ 'n', 'x', 'o' }, '[%', 'MultiBackward', 'Go to the previous outer delimiter', function()
  require('nvim.matchit').jump_outer(-1)
end)
map({ 'x' }, 'a%', 'TextObject', 'Select to the outer delimiters', function()
  require('nvim.matchit').select_outer()
end)

local function add_mappings()
  if vim.g.no_plugin_maps == nil then
    for _, m in ipairs(default_maps) do
      vim.keymap.set(m.mode, m.lhs, m.plug, { desc = m.desc })
    end
  end
end

vim.api.nvim_create_user_command('MatchEnable', add_mappings, { desc = 'Add the matchit mappings' })
vim.api.nvim_create_user_command('MatchDisable', function()
  for _, m in ipairs(default_maps) do
    pcall(vim.keymap.del, m.mode, m.lhs)
  end
end, { desc = 'Remove the matchit mappings' })

add_mappings()
