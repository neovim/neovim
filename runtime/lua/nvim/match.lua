--- Finds matching brackets and words. Shared by |matchparen| and |matchit|.

local api, fn = vim.api, vim.fn
local cmp_pos = require('vim.pos._util').cmp_pos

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

---@class (private) nvim.match.Group
---@field name string Capture name of the words.
---@field scope TSNode
---@field [integer] Range4 Words in the scope but not in a nested one, in order.

--- Gets the groups in "match.scm". Each `@match` belongs to the closest `@match.scope` around it, and
--- each `@match.foo` to the closest `@match.scope.foo`, which is a `@match.scope`, too.
---@param query vim.treesitter.Query
---@param root TSNode
---@param start integer 0-indexed row
---@param stop integer exclusive
---@return nvim.match.Group[] groups Outer ones first. They have only the words in these rows.
local function get_groups(query, root, start, stop)
  local groups, by_id = {}, {} ---@type nvim.match.Group[], table<string, nvim.match.Group>
  local words = {} ---@type { name: string, node: TSNode }[]
  for id, node in query:iter_captures(root, 0, start, stop) do
    local name = assert(query.captures[id])
    local suffix = name:match('^match%.scope(.*)$')
    if suffix then
      for _, word_name in ipairs({ 'match', 'match' .. suffix }) do
        local key = word_name .. node:id()
        if not by_id[key] then
          by_id[key] = { name = word_name, scope = node }
          groups[#groups + 1] = by_id[key]
        end
      end
    elseif name:find('^match') then
      words[#words + 1] = { name = name, node = node }
    end
  end
  for _, word in ipairs(words) do
    local node = word.node:parent()
    while node and not by_id[word.name .. node:id()] do
      node = node:parent()
    end
    local group = node and by_id[word.name .. node:id()]
    local range = { word.node:range() }
    -- Several patterns can match the same word.
    if group and not vim.deep_equal(group[#group], range) then
      group[#group + 1] = range
    end
  end
  return groups
end

--- Gets the groups with words in the line of a position, or in scopes around it.
---@param pos [integer, integer] (1,0)-indexed position
---@param around boolean Also get the words of scopes that have none in the line.
---@return nvim.match.Group[]? groups Inner ones first, nil if no language at {pos} has "match.scm".
---@return boolean has_error whether there is a syntax error in one of the trees
local function get_groups_at(pos, around)
  local highlighter = vim.treesitter.highlighter.active[api.nvim_get_current_buf()]
  if not highlighter then
    return nil, false
  end
  local row, col = pos[1] - 1, pos[2]
  highlighter.tree:parse({ row, row + 1 })
  -- The indent is not always a part of injections.
  col = math.max(col, #fn.getline(pos[1]):match('^%s*'))
  local range = { row, col, row, col }

  local result, has_error = nil, false ---@type nvim.match.Group[]?, boolean
  local ltree = highlighter.tree:language_for_range(range) ---@type vim.treesitter.LanguageTree?
  while ltree do
    local ok, query = pcall(vim.treesitter.query.get, ltree:lang(), 'match')
    if not ok then
      -- The query does not fit the version of the parser.
      vim.notify_once(query, vim.log.levels.WARN)
      query = nil
    end
    local tree = query and ltree:tree_for_range(range, { ignore_injections = true })
    if query and tree then
      local root = tree:root()
      local start, stop = row, row + 1
      for _, group in ipairs(get_groups(query, root, start, stop)) do
        if around or #group > 0 then
          local first, _, last = group.scope:range()
          start, stop = math.min(start, first), math.max(stop, last + 1)
        end
      end
      result = result or {}
      vim.list_extend(result, vim.iter(get_groups(query, root, start, stop)):rev():totable())
      has_error = has_error or root:has_error()
    end
    ltree = ltree:parent()
  end
  return result, has_error
end

--- Gets the group of the word that is at a position or else the next one in the line.
---@param pos [integer, integer] (1,0)-indexed position
---@return nvim.match.Group|false|nil group false if there is none, nil if words must be found in
---another way because there is no "match.scm" or a syntax error
---@return integer? index of the word
function M.get_words(pos)
  local row, col = pos[1] - 1, pos[2]
  local groups, has_error = get_groups_at(pos, false)
  local found, index, best = nil, nil, math.huge ---@type nvim.match.Group?, integer?, number
  for _, group in ipairs(groups or {}) do
    -- Ignore a word without another one.
    for i, word in ipairs(#group > 1 and group or {}) do
      -- Words can contain others, so the one at the position that starts last is the closest.
      local rank = word[2] * (word[2] > col and 1 or -1)
      -- Prefer "@match" if the word is in several groups.
      local closer = rank < best or rank == best and group.name == 'match'
      if word[1] == row and (word[3] > row or word[4] > col) and closer then
        found, index, best = group, i, rank
      end
    end
  end
  if found then
    has_error = found.scope:has_error()
  end
  if groups and not has_error then
    return found or false, index
  end
end

--- Gets the closest `@match` of a group that contains a position.
---@param pos [integer, integer] (1,0)-indexed position
---@param dir 1|-1
---@return Range4|false|nil word see get_words()
function M.get_outer_word(pos, dir)
  local row, col = pos[1] - 1, pos[2]
  local groups, has_error = get_groups_at(pos, true)
  -- Compare the start of the words when going forward, else the end.
  local k = dir == 1 and 1 or 3
  for _, group in ipairs(groups or {}) do
    for i = 2, group.name == 'match' and #group or 0 do
      local a, b = group[i - 1], group[i]
      if cmp_pos.le(a[k], a[k + 1], row, col) and cmp_pos.gt(b[k], b[k + 1], row, col) then
        return not group.scope:has_error() and (dir == 1 and b or a) or nil
      end
    end
  end
  if groups and not has_error then
    return false
  end
end

return M
