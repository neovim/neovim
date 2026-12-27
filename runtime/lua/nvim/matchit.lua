--- Extends |%| to the words in |b:match_words|, such as `if`, `else` and `end`. See |matchit|.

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
---@param value string
---@return string
local function expand(pattern, value)
  return (pattern:gsub('\\(.)', { ['('] = '\\%(', ['1'] = value }))
end

---@param patterns string[]
---@return string
local function any(patterns)
  return '\\%(' .. table.concat(patterns, '\\|') .. '\\)'
end

--- Splits at each separator that is not escaped.
---@param str string
---@param separator string
---@return string[]
local function split(str, separator)
  return fn.split(str, [[\\\@1<!\%(\\\\\)*\zs]] .. separator)
end

--- Parses a group of |b:match_words|.
---@param item string
---@return nvim.matchit.Group
local function parse_group(item)
  local group = { ref = '' } ---@type nvim.matchit.Group
  for i, pattern in ipairs(split(item, ':')) do
    -- A single "[" is not special until patterns are combined.
    group[i] = pattern == '[' and '\\[' or pattern:gsub('\\([,:])', '%1')
  end
  if item:find('\\1', 1, true) then
    -- Replace the first capture group with "\1", so that it is the same in all patterns.
    -- Only escaped parentheses are special.
    local first = group[1]
    local marked = first:gsub('(\\%%?)%(', '%1\1'):gsub('\\%)', '\\\2')
    local from, to = marked:find('\\%b\1\2')
    if from and to then
      group.ref = expand(first:sub(from, to), '')
      group[1] = first:sub(1, from - 1) .. '\\1' .. first:sub(to + 1)
    end
  end
  return group
end

--- Parses |b:match_words|.
---@param only_default boolean
---@return nvim.matchit.Group[]
local function get_groups(only_default)
  local words = not only_default and vim.b.match_words or '' ---@type string
  if words ~= '' and not words:find(':') then
    words = api.nvim_eval(words)
  end
  local groups = {} ---@type nvim.matchit.Group[]
  for _, item in ipairs(split(words .. ',' .. default_words, ',')) do
    local group = parse_group(item)
    if #group > 1 then
      groups[#groups + 1] = group
    end
  end
  return groups
end

---@return string
local function get_case()
  return api.nvim_eval([[get(b:, 'match_ignorecase', &ignorecase) ? '\c' : '\C']])
end

--- Gets the expression to ignore a match at the cursor, see |b:match_skip|.
---@param only_default boolean
---@return string
local function get_skip(only_default)
  local spec = not only_default and vim.b.match_skip or [[s:comment\|string]] ---@type string
  local kind, pattern = spec:match('^([sStTrR]):(.*)')
  if not kind then
    return spec
  end
  local text, case = "synIDattr(synID(line('.'), col('.'), 1), 'name')", '?'
  if kind:lower() == 'r' then
    text, case = "strpart(getline('.'), 0, col('.'))", ''
  elseif kind:lower() == 't' or vim.b.ts_highlight and vim.bo.syntax ~= 'on' then
    text = 'join(v:lua.vim.treesitter.get_captures_at_cursor())'
  end
  return ("%s %s%s '%s'"):format(text, kind == kind:lower() and '=~' or '!~', case, pattern)
end

--- Finds a delimiter with searchpairpos().
---@param pos [integer, integer] (1,0)-indexed position
---@param open string
---@param middle string
---@param close string
---@param flags string
---@param skip string see get_skip()
---@param stop_line? integer
---@return [integer, integer]? target (1,0)-indexed position
---@return [integer, integer]? last end of the target
local function search(pos, open, middle, close, flags, skip, stop_line)
  local view = fn.winsaveview()
  api.nvim_win_set_cursor(0, pos)
  -- Allow matching within a string or comment when the cursor starts there.
  if skip ~= '' and fn.eval(skip) == 1 then
    skip = ''
  end
  local found = fn.searchpairpos(open, middle, close, flags, skip, stop_line or 0)
  fn.winrestview(view)
  if found[1] > 0 then
    local all = any(middle == '' and { open, close } or { open, middle, close })
    local end_col = fn.matchend(fn.getline(found[1]), ([[\%%%dc]]):format(found[2]) .. all)
    return { found[1], found[2] - 1 }, { found[1], math.max(end_col, found[2]) - 1 }
  end
end

---@param range Range4
---@return [integer, integer] target (1,0)-indexed position
---@return [integer, integer] last end of the target
local function to_target(range)
  return { range[1] + 1, range[2] }, { range[3] + 1, range[4] - 1 }
end

--- Finds the delimiter that |%| or |g%| goes to.
---@param dir 1|-1
---@return [integer, integer]? target (1,0)-indexed position
---@return [integer, integer]? last end of the target
local function find(dir)
  local lnum, col = unpack(api.nvim_win_get_cursor(0)) ---@type integer, integer
  local words, index = match.get_words({ lnum, col })
  -- In a word such as "{#if a}", ignore the "#if" and other parts that are not brackets.
  local in_word = words and index and words[index][2] <= col
  local groups = in_word and {} or get_groups(words ~= nil) ---@type nvim.matchit.Group[]
  local case = get_case()
  local all = {} ---@type string[]
  for _, group in ipairs(groups) do
    for _, pattern in ipairs(group) do
      all[#all + 1] = expand(pattern, group.ref)
    end
  end
  for bracket in vim.bo.matchpairs:gmatch('[^:,]+') do
    all[#all + 1] = '\\V' .. bracket .. '\\m'
  end

  -- Get the delimiter that ends after the cursor and starts closest to it, or the next one.
  local line = api.nvim_get_current_line()
  local pattern = any(all) .. case
  local around = ([[^.*\%%<%dc\zs%s\%%>%dc]]):format(col + 2, pattern, col + 1)
  local found = fn.matchstrpos(line, around)
  if found[2] < 0 then
    found = fn.matchstrpos(line, pattern, col, 1)
  end
  local from, to = found[2], found[3] ---@type integer, integer
  if words and index then
    -- Prefer the word to a delimiter that is as close.
    local start = words[index][2]
    if from < 0 or start <= from and from > col or start >= from and start <= col then
      return to_target(words[(index - 1 + dir) % #words + 1])
    end
  end
  if from < 0 then
    return
  end

  for _, group in ipairs(groups) do
    for i = 1, #group do
      local exact = expand(group[i], '\\(' .. group.ref .. '\\)')
      local texts =
        fn.matchlist(line, ([[\%%%dc\%%(%s\)\%%%dc]]):format(from + 1, exact, to + 1) .. case)
      if #texts > 0 then
        local value = group.ref
        if group[i]:find('\\1', 1, true) then
          value = fn.escape(texts[2] or '', [=[\.*[^$~]=])
        end
        local patterns = {} ---@type string[]
        for k = 1, #group do
          patterns[k] = expand(group[k], value) .. case
        end
        -- Go from the last one to the first one.
        local wrap = i == (dir == 1 and #group or 1)
        local middle = wrap and '' or table.concat(patterns, '\\|', 2, #group - 1)
        local flags = wrap == (dir == 1) and 'bW' or 'W'
        local open, close = assert(patterns[1]), assert(patterns[#group])
        return search({ lnum, from }, open, middle, close, flags, get_skip(words ~= nil))
      end
    end
  end

  local other = match.get({ lnum, from })
  if other then
    return other, other
  end
end

--- Finds the closest delimiter of a group that contains the position.
---@param pos [integer, integer] (1,0)-indexed position
---@param dir 1|-1
---@return [integer, integer]? target (1,0)-indexed position
---@return [integer, integer]? last end of the target
local function find_outer(pos, dir)
  local word = match.get_outer_word(pos, dir)
  local open, middle, close = {}, {}, {} ---@type string[], string[], string[]
  for _, group in ipairs(get_groups(word ~= nil)) do
    for i, pattern in ipairs(group) do
      local list = i == 1 and open or i == #group and close or middle
      list[#list + 1] = expand(pattern, group.ref)
    end
  end
  for first, last in vim.bo.matchpairs:gmatch('([^:,]+):([^:,]+)') do
    open[#open + 1] = '\\V' .. first .. '\\m'
    close[#close + 1] = '\\V' .. last .. '\\m'
  end
  local case, flags = get_case(), dir == 1 and 'W' or 'bW'
  local target, last = search(
    pos,
    any(open) .. case,
    any(middle) .. case,
    any(close) .. case,
    flags,
    get_skip(word ~= nil),
    word and word[1] + 1 or nil
  )
  -- A bracket can be a part of the word.
  local is_word_closer = word
    and target
    and (dir == 1 and word[2] < target[2] or dir == -1 and word[4] > target[2])
  -- The other delimiter is closer if it is in another line, because of the limit for the search.
  if word and (not target or target[1] == word[1] + 1 and is_word_closer) then
    return to_target(word)
  end
  return target, last
end

--- Moves the cursor to a delimiter, which is included after an operator.
---@param target [integer, integer]? (1,0)-indexed position
---@param last [integer, integer]?
local function move(target, last)
  if not target then
    return
  end
  local mode = api.nvim_get_mode().mode
  if mode:find('^no') then
    if mode == 'no' then
      vim.cmd.normal({ 'v', bang = true })
    end
    local lnum, col = unpack(api.nvim_win_get_cursor(0)) ---@type integer, integer
    if target[1] > lnum or target[1] == lnum and target[2] > col then
      target = assert(last)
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

--- Goes to another delimiter of the group at or after the cursor, for |matchit-%| and |g%|.
---@param dir 1|-1
function M.jump(dir)
  if vim.v.count > 0 then
    vim.cmd.normal({ vim.v.count .. '%', bang = true })
  else
    move(find(dir))
  end
end

--- Goes to the closest delimiter of a group that contains the cursor, for |[%| and |]%|.
---@param dir 1|-1
function M.jump_outer(dir)
  local target, last ---@type [integer, integer]?, [integer, integer]?
  -- Like |[(|, go as far as possible if the count is too large.
  for _ = 1, vim.v.count1 do
    local outer, outer_last = find_outer(target or api.nvim_win_get_cursor(0), dir)
    if not outer then
      break
    end
    target, last = outer, outer_last
  end
  move(target, last)
end

--- Extends the Visual area to the closest delimiters around it, for |v_a%|.
function M.select_outer()
  local from, to = fn.getpos('v'), fn.getpos('.')
  if from[2] > to[2] or from[2] == to[2] and from[3] > to[3] then
    from, to = to, from
  end
  local first = { from[2], from[3] - 1 }
  local last = { to[2], to[3] - 1 }
  local _, outer_last = find_outer(last, 1)
  api.nvim_win_set_cursor(0, find_outer(first, -1) or first)
  vim.cmd.normal({ 'o', bang = true })
  api.nvim_win_set_cursor(0, outer_last or last)
end

return M
