local api = vim.api
local fn = vim.fn
local match = require('nvim.match')
local nvim_on = require('vim._core.util').nvim_on

local M = {}

function M.enable()
  vim.g.loaded_matchparen = 1

  if vim.g.matchparen_timeout == nil then
    vim.g.matchparen_timeout = 300
  end
  if vim.g.matchparen_insert_timeout == nil then
    vim.g.matchparen_insert_timeout = 60
  end
  if vim.g.matchparen_disable_cursor_hl == nil then
    vim.g.matchparen_disable_cursor_hl = 0
  end

  local group = api.nvim_create_augroup('matchparen', { clear = true })

  -- Replace all matchparen autocommands
  nvim_on(
    { 'CursorMoved', 'CursorMovedI', 'WinEnter', 'WinScrolled', 'TextChanged', 'TextChangedI' },
    group,
    function()
      M.highlight_matching_pair()
    end
  )
  nvim_on('BufWinEnter', group, function()
    nvim_on('SafeState', group, { once = true }, function()
      M.highlight_matching_pair()
    end)
  end)
  nvim_on({ 'WinLeave', 'BufLeave', 'TextChangedP' }, group, function()
    M.remove_matches()
  end)

  -- Define commands that will disable and enable the plugin.
  api.nvim_create_user_command('DoMatchParen', function()
    M.do_matchparen()
  end, { force = true })
  api.nvim_create_user_command('NoMatchParen', function()
    M.no_matchparen()
  end, { force = true })
end

--- The function that is invoked (very often) to define a ":match" highlighting
--- for any matching paren.
---@param win? integer
function M.highlight_matching_pair(win)
  win = win or api.nvim_get_current_win()

  if vim.w[win].matchparen_ids == nil then
    vim.w[win].matchparen_ids = {}
  end
  -- Remove any previous match.
  M.remove_matches(win)

  -- Avoid that we remove the popup menu.
  if fn.pumvisible() ~= 0 then
    return
  end

  api.nvim_win_call(win, function()
    local mode = api.nvim_get_mode().mode
    local insert = mode == 'i' or mode == 'R'
    -- Limit the search time to 300 msec to avoid a hang on very long lines.
    local timeout = insert and 'matchparen_insert_timeout' or 'matchparen_timeout'
    local opts = { visible = true, timeout = vim.b[timeout] or vim.g[timeout] }

    local cursor = api.nvim_win_get_cursor(win)
    local other = match.get(cursor, opts)
    if other == nil and insert and cursor[2] > 0 then
      -- not found, in Insert mode try character before the cursor
      cursor[2] = cursor[2] - 1 + vim.str_utf_start(api.nvim_get_current_line(), cursor[2])
      other = match.get(cursor, opts)
    end

    -- If a match is found setup match highlighting.
    if other then
      local positions = { { other[1], other[2] + 1 } }
      if tonumber(vim.g.matchparen_disable_cursor_hl) == 0 then
        table.insert(positions, 1, { cursor[1], cursor[2] + 1 })
      end
      vim.w.matchparen_ids = { fn.matchaddpos('MatchParen', positions) }
      vim.w.paren_hl_on = 1
    end
  end)
end

---@param win? integer
function M.remove_matches(win)
  win = win or api.nvim_get_current_win()

  if vim.w[win].paren_hl_on ~= nil and vim.w[win].paren_hl_on ~= 0 then
    local ids = vim.w[win].matchparen_ids or {}
    while #ids > 0 do
      pcall(fn.matchdelete, table.remove(ids, 1), win)
    end
    vim.w[win].matchparen_ids = ids
    vim.w[win].paren_hl_on = 0
  end
end

---@param tab? integer
function M.no_matchparen(tab)
  tab = tab or api.nvim_get_current_tabpage()
  for _, win in ipairs(api.nvim_tabpage_list_wins(tab)) do
    M.remove_matches(win)
  end
  vim.g.loaded_matchparen = nil
  pcall(api.nvim_clear_autocmds, { group = 'matchparen' })
end

---@param tab? integer
function M.do_matchparen(tab)
  if vim.g.loaded_matchparen == nil then
    M.enable()
  end
  tab = tab or api.nvim_get_current_tabpage()
  for _, win in ipairs(api.nvim_tabpage_list_wins(tab)) do
    M.highlight_matching_pair(win)
  end
end

return M
