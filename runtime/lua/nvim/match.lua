--- Finds the other bracket of a pair. Shared by |matchparen| and |matchit|.

local api, fn = vim.api, vim.fn

local M = {}

-- "escape" is for special items such as lispEscapeSpecial, "symbol" for lispBarSymbol.
local skip_names = { 'string', 'character', 'singlequote', 'escape', 'symbol', 'comment' }

---@param names string
---@return boolean
local function is_skipped(names)
  names = names:lower()
  return vim.iter(skip_names):any(function(name)
    return names:find(name, 1, true) ~= nil
  end)
end

--- Gets the names of the treesitter captures or syntax items at the cursor.
---@return string
local function names_at_cursor()
  if vim.b.ts_highlight and vim.bo.syntax ~= 'on' then
    return table.concat(vim.treesitter.get_captures_at_cursor(), ' ')
  end
  local names = vim.tbl_map(function(id)
    return fn.synIDattr(id, 'name')
  end, fn.synstack(fn.line('.'), fn.col('.')))
  return table.concat(names, ' ')
end

--- Finds the other bracket in the syntax tree, where both have the same parent.
---@param pos [integer, integer]
---@param open string
---@param close string
---@return [integer, integer]?
local function find_in_tree(pos, open, close)
  local row, col = pos[1] - 1, pos[2]
  local highlighter = vim.treesitter.highlighter.active[api.nvim_get_current_buf()]
  -- Do not wait for the parser.
  if not highlighter or not highlighter.tree:is_valid(false, { row, row + 1 }) then
    return
  end
  local node = highlighter.tree:node_for_range(
    { row, col, row, col },
    { ignore_injections = false }
  )
  local parent = node and (node:type() == open or node:type() == close) and node:parent()
  -- With syntax errors, the parser can pair the wrong brackets.
  if not parent or parent:has_error() then
    return
  end

  local stack = {} ---@type TSNode[]
  for child in parent:iter_children() do
    if child:type() == open then
      stack[#stack + 1] = child
    elseif child:type() == close then
      local first = table.remove(stack)
      local other = child == node and first or first == node and child
      if other then
        row, col = other:start()
        return { row + 1, col }
      end
    end
  end
end

---@class nvim.match.Opts
---@field visible? boolean Ignore brackets that are not visible in the window.
---@field timeout? integer Limit for the search in milliseconds.

--- Gets the other bracket if there is one of 'matchpairs' at a position in the current window.
---@param pos [integer, integer] (1,0)-indexed position
---@param opts? nvim.match.Opts
---@return [integer, integer]|false|nil other (1,0)-indexed position, false if there is none, or
---nil if there is no bracket at {pos}
function M.get(pos, opts)
  opts = opts or {}
  local line = fn.getline(pos[1])
  local col = pos[2] + 1
  if col > #line then
    return
  end
  -- 'matchpairs' can have multibyte characters.
  local char = line:sub(col, col + vim.str_utf_end(line, col))
  for open, close in vim.bo.matchpairs:gmatch('([^:,]+):([^:,]+)') do
    if char == open or char == close then
      local top = opts.visible and fn.line('w0') or 1
      local bot = opts.visible and fn.line('w$') or fn.line('$')
      local other = find_in_tree(pos, open, close)
      if other then
        return other[1] >= top and other[1] <= bot and other
      end

      local view = fn.winsaveview()
      fn.cursor(pos[1], col)
      local names = names_at_cursor()
      local skip = '' ---@type string|fun(): boolean
      -- Allow matching within a string or comment when the cursor starts there.
      if vim.g.syntax_on and not is_skipped(names) then
        skip = function()
          return is_skipped(names_at_cursor())
        end
      end
      local ok, found = pcall(
        fn.searchpairpos,
        '\\V' .. open,
        '',
        '\\V' .. close,
        char == open and 'W' or 'bW',
        skip,
        char == open and bot or top,
        opts.timeout or 0
      )
      fn.winrestview(view)
      if not ok then
        error(found, 0)
      end
      -- There is no partner in a shell case statement: "case $var in foobar)".
      return found[1] > 0 and not names:find('shSnglCase') and { found[1], found[2] - 1 }
    end
  end
end

return M
