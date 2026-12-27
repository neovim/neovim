local api = vim.api
local fn = vim.fn
local match = require('nvim.match')

local M = {}

--- The function that is invoked (very often) to define a ":match" highlighting
--- for any matching paren.
---@param win? integer
function M.highlight_matching_pair(win)
  win = win or api.nvim_get_current_win()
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
      vim.w.matchparen_id = fn.matchaddpos('MatchParen', positions)
    end
  end)
end

---@param win? integer
function M.remove_matches(win)
  win = win or api.nvim_get_current_win()
  local id = vim.w[win].matchparen_id
  if id then
    pcall(fn.matchdelete, id, win)
    vim.w[win].matchparen_id = nil
  end
end

return M
