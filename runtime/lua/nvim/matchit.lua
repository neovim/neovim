--- Extends |%| to the words in |b:match_words|, such as `if`, `else` and `end`.
---
--- Not enabled by default. To use it instead of |matchit|:
--- ```lua
--- require('nvim.matchit').enable()
--- ```

local api, fn = vim.api, vim.fn
local match = require('nvim.match')

local M = {}

--- Delimiters that are always matched, in the format of |b:match_words|.
local default_words = [[/\*:\*/,#\s*if\%(n\=def\)\=:#\s*else\>:#\s*elif\%(n\=def\)\=\>:#\s*endif\>]]

---@class (private) nvim.matchit.Group
---@field [integer] string Patterns, the first one opens and the last one closes.
---@field ref string Pattern for the text that "\1" in the patterns stands for.

--- Replaces "\1" in a pattern, and all capture groups because their number is limited.
---@param pattern string
---@param value? string
---@return string
local function expand(pattern, value)
  return (pattern:gsub('\\(.)', { ['('] = '\\%(', ['1'] = value }))
end

---@param patterns string[]
---@return string
local function any(patterns)
  return '\\%(' .. table.concat(patterns, '\\|') .. '\\)'
end

--- Parses |b:match_words|.
---@return nvim.matchit.Group[] groups
---@return string all pattern for all words and brackets
local function get_groups()
  local words = vim.b.match_words or '' ---@type string
  if words ~= '' and not words:find(':') then
    words = api.nvim_eval(words)
  end
  local separator = [[\\\@1<!\%%(\\\\\)*\zs%s]]
  local groups, all = {}, {} ---@type nvim.matchit.Group[], string[]
  for _, item in ipairs(fn.split(words .. ',' .. default_words, separator:format(','))) do
    local group = { ref = '' } ---@type nvim.matchit.Group
    for i, pattern in ipairs(fn.split(item, separator:format(':'))) do
      -- A single "[" is not special until patterns are combined.
      group[i] = pattern == '[' and '\\[' or pattern:gsub('\\([,:])', '%1')
    end
    if #group > 1 then
      if item:find('\\1', 1, true) then
        -- Find the first capture group. Only escaped parentheses are special.
        local first = group[1]
        local marked = first:gsub('(\\%%?)%(', '%1\1'):gsub('\\%)', '\\\2')
        local from, to = marked:find('\\%b\1\2')
        if from and to then
          group.ref = expand(first:sub(from, to))
          group[1] = first:sub(1, from - 1) .. '\\1' .. first:sub(to + 1)
        end
      end
      groups[#groups + 1] = group
      for _, pattern in ipairs(group) do
        all[#all + 1] = expand(pattern, group.ref)
      end
    end
  end
  for bracket in vim.bo.matchpairs:gmatch('[^:,]+') do
    all[#all + 1] = '\\V' .. bracket .. '\\m'
  end
  return groups, any(all)
end

--- Gets the expression to ignore a match at the cursor, see |b:match_skip|.
---@return string
local function get_skip()
  local spec = vim.b.match_skip or [[s:comment\|string]] ---@type string
  local kind, pattern = spec:match('^([sStTrR]):(.*)')
  if not kind then
    return spec
  end
  local text = "synIDattr(synID(line('.'), col('.'), 1), 'name')"
  if kind:lower() == 'r' then
    text = "strpart(getline('.'), 0, col('.'))"
  elseif kind:lower() == 't' or vim.b.ts_highlight and vim.bo.syntax ~= 'on' then
    text = 'join(v:lua.vim.treesitter.get_captures_at_cursor())'
  end
  return ("%s %s '%s'"):format(text, kind == kind:lower() and '=~?' or '!~?', pattern)
end

--- Finds the next or previous delimiter of the group. Goes from the last one to the first one.
---@param pos [integer, integer] (1,0)-indexed position of a delimiter
---@param index integer
---@param patterns string[]
---@param dir 1|-1
---@return [integer, integer]? target (1,0)-indexed position
---@return integer? end_col last column of the target
local function find_word(pos, index, patterns, dir)
  local open, close = assert(patterns[1]), patterns[#patterns]
  local wrap = index == (dir == 1 and #patterns or 1)
  local middle = wrap and '' or table.concat(patterns, '\\|', 2, #patterns - 1)
  local flags = wrap == (dir == 1) and 'bW' or 'W'

  local view = fn.winsaveview()
  api.nvim_win_set_cursor(0, pos)
  local skip = get_skip()
  -- Allow matching within a string or comment when the cursor starts there.
  if skip ~= '' and fn.eval(skip) == 1 then
    skip = ''
  end
  local found = fn.searchpairpos(open, middle, close, flags, skip)
  local at = ([[\%%%dc]]):format(found[2])
  local end_col = fn.matchend(api.nvim_get_current_line(), at .. any(patterns))
  fn.winrestview(view)
  if found[1] > 0 then
    return { found[1], found[2] - 1 }, end_col - 1
  end
end

--- Finds the delimiter that `%` or `g%` goes to.
---@param dir 1|-1
---@return [integer, integer]? target (1,0)-indexed position
---@return integer? end_col last column of the target
local function find(dir)
  local groups, all = get_groups()
  local case = api.nvim_eval([[get(b:, 'match_ignorecase', &ignorecase) ? '\c' : '\C']])
  all = all .. case

  -- Get the delimiter that ends after the cursor and starts closest to it, or the next one.
  local line = api.nvim_get_current_line()
  local lnum, col = unpack(api.nvim_win_get_cursor(0)) ---@type integer, integer
  local around = ([[^.*\%%<%dc\zs%s\%%>%dc]]):format(col + 2, all, col + 1)
  local found = fn.matchstrpos(line, around)
  if found[2] < 0 then
    found = fn.matchstrpos(line, all, col, 1)
  end
  local from, to = found[2], found[3] ---@type integer, integer
  if from < 0 then
    return
  end

  for _, group in ipairs(groups) do
    for i, pattern in ipairs(group) do
      local exact = expand(pattern, '\\(' .. group.ref .. '\\)')
      local captures =
        fn.matchlist(line, ([[\%%%dc\%%(%s\)\%%%dc]]):format(from + 1, exact, to + 1) .. case)
      if #captures > 0 then
        local value = group.ref
        if pattern:find('\\1', 1, true) then
          value = fn.escape(captures[2] or '', [=[\.*[^$~]=])
        end
        local patterns = {} ---@type string[]
        for k = 1, #group do
          patterns[k] = expand(group[k], value) .. case
        end
        return find_word({ lnum, from }, i, patterns, dir)
      end
    end
  end

  local other = match.get({ lnum, from })
  if other then
    return other, other[2]
  end
end

--- Jumps to another delimiter of the first group at or after the cursor.
---@param dir 1|-1 next or previous one
function M.jump(dir)
  if vim.v.count > 0 then
    vim.cmd.normal({ vim.v.count .. '%', bang = true })
    return
  end
  local target, end_col = find(dir)
  if not target then
    return
  end

  local cursor = api.nvim_win_get_cursor(0)
  if api.nvim_get_mode().mode:find('^no') then
    -- Include the whole delimiter.
    vim.cmd.normal({ 'v', bang = true })
    if target[1] > cursor[1] or target[1] == cursor[1] and target[2] > cursor[2] then
      target[2] = end_col
    end
    api.nvim_win_set_cursor(0, target)
  else
    vim.cmd.normal({ "m'", bang = true })
    api.nvim_win_set_cursor(0, target)
    if vim.o.foldopen:find('percent') then
      vim.cmd.normal({ 'zv', bang = true })
    end
  end
end

--- Maps |%| and |g%|.
function M.enable()
  -- Do not load the Vimscript plugin. Filetype plugins also check this.
  vim.g.loaded_matchit = 1
  vim.keymap.set({ 'n', 'x', 'o' }, '%', function()
    M.jump(1)
  end, { desc = 'Go to the next matching delimiter' })
  vim.keymap.set({ 'n', 'x', 'o' }, 'g%', function()
    M.jump(-1)
  end, { desc = 'Go to the previous matching delimiter' })
end

return M
