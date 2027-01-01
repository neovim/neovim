local api = vim.api

---@type table<integer,vim.treesitter.LanguageTree>
local parsers = {}

local M = vim._defer_require('vim.treesitter', {
  _fold = ..., --- @module 'vim.treesitter._fold'
  _query_linter = ..., --- @module 'vim.treesitter._query_linter'
  _range = ..., --- @module 'vim.treesitter._range'
  dev = ..., --- @module 'vim.treesitter.dev'
  highlighter = ..., --- @module 'vim.treesitter.highlighter'
  language = ..., --- @module 'vim.treesitter.language'
  languagetree = ..., --- @module 'vim.treesitter.languagetree'
  query = ..., --- @module 'vim.treesitter.query'
  _select = ..., --- @module 'vim.treesitter._select'
})

local LanguageTree = M.languagetree

--- @nodoc
M.language_version = vim._ts_get_language_version()

--- @nodoc
M.minimum_language_version = vim._ts_get_minimum_language_version()

--- Creates a new parser
---
--- It is not recommended to use this; use |get_parser()| instead.
---
---@param buf integer Buffer the parser will be tied to (0 for current buffer)
---@param lang string Language of the parser
---@param opts (table|nil) Options to pass to the created language tree
---
---@return vim.treesitter.LanguageTree object to use for parsing
function M._create_parser(buf, lang, opts)
  buf = vim._resolve_bufnr(buf)

  local self = LanguageTree.new(buf, lang, opts)
  local tree_ref = setmetatable({ self }, { __mode = 'v' }) --- @type vim.treesitter.LanguageTree[]

  local function bytes_cb(_, ...)
    local ref = tree_ref[1]
    if ref == nil then
      return true
    end
    ref:_on_bytes(...)
  end

  local function detach_cb(_, ...)
    local ref = tree_ref[1]

    if ref ~= nil then
      if parsers[buf] == ref then
        parsers[buf] = nil
      end
      ref:_on_detach(...)
    end
  end

  local function reload_cb(_)
    local ref = tree_ref[1]
    if ref ~= nil then
      ref:_on_reload()
    end
  end

  local source = self:source() --[[@as integer]]

  api.nvim_buf_attach(
    source,
    false,
    { on_bytes = bytes_cb, on_detach = detach_cb, on_reload = reload_cb, preview = true }
  )

  return self
end

--- @param lang string?
local function valid_lang(lang)
  return lang and lang ~= ''
end

--- Returns the parser for a specific buffer and attaches it to the buffer
---
--- If needed, this will create the parser.
---
--- If no parser can be created, nil (and an error message) is returned.
---
---@param buf integer|nil (default: current buffer) Buffer the parser should be tied to
---@param lang string|nil (default: from 'filetype') Language of this parser
---@param opts table|nil Options to pass to the created language tree
---
---@return vim.treesitter.LanguageTree? object to use for parsing
---@return string? error message, if applicable
function M.get_parser(buf, lang, opts)
  opts = opts or {}

  buf = vim._resolve_bufnr(buf)

  if not valid_lang(lang) then
    lang = M.language.get_lang(vim.bo[buf].filetype)
  end

  if not valid_lang(lang) then
    if not parsers[buf] then
      return nil,
        string.format('Parser not found for buffer %s: language could not be determined', buf)
    end
  elseif parsers[buf] == nil or parsers[buf]:lang() ~= lang then
    if not api.nvim_buf_is_loaded(buf) then
      return nil, string.format('Buffer %s must be loaded to create parser', buf)
    end
    local status, res = pcall(M._create_parser, buf, assert(lang), opts)
    if not status then
      local msg = 'Parser could not be created for buffer %s and language "%s": %s'
      return nil, string.format(msg, buf, lang, res)
    end
    parsers[buf] = res
  end

  return parsers[buf]
end

--- Returns a string parser
---
---@param str string Text to parse
---@param lang string Language of this string
---@param opts (table|nil) Options to pass to the created language tree
---
---@return vim.treesitter.LanguageTree object to use for parsing
function M.get_string_parser(str, lang, opts)
  vim.validate('str', str, 'string')
  vim.validate('lang', lang, 'string')

  return LanguageTree.new(str, lang, opts)
end

--- Determines whether a node is the ancestor of another
---
---@param dest TSNode Possible ancestor
---@param source TSNode Possible descendant
---
---@return boolean True if {dest} is an ancestor of {source}
function M.is_ancestor(dest, source)
  if not (dest and source) then
    return false
  end

  return dest:child_with_descendant(source) ~= nil
end

--- Returns the node's range or an unpacked range table
---
---@param node_or_range TSNode|Range4 Node or table of positions
---
---@return integer start_row
---@return integer start_col # (byte offset)
---@return integer end_row
---@return integer end_col # (byte offset)
function M.get_node_range(node_or_range)
  if type(node_or_range) == 'table' then
    --- @cast node_or_range -TSNode LuaLS bug
    return M._range.unpack4(node_or_range)
  else
    return node_or_range:range(false)
  end
end

---@param node TSNode
---@param source integer|string Buffer or string from which the {node} is extracted
---@param offset Range4
---@return Range6
local function apply_range_offset(node, source, offset)
  ---@diagnostic disable-next-line: missing-fields LuaLS varargs bug
  local range = { node:range() } ---@type Range4
  local start_row_offset = offset[1]
  local start_col_offset = offset[2]
  local end_row_offset = offset[3]
  local end_col_offset = offset[4]

  range[1] = range[1] + start_row_offset
  range[2] = range[2] + start_col_offset
  range[3] = range[3] + end_row_offset
  range[4] = range[4] + end_col_offset

  if range[1] < range[3] or (range[1] == range[3] and range[2] <= range[4]) then
    return M._range.add_bytes(source, range)
  end

  -- If this produces an invalid range, we just skip it.
  return { node:range(true) }
end

---Get the range of a |TSNode|. Can also supply {source} and {metadata}
---to get the range with directives applied.
---@param node TSNode
---@param source integer|string|nil Buffer or string from which the {node} is extracted
---@param metadata vim.treesitter.query.TSMetadata|nil
---@return Range6
function M.get_range(node, source, metadata)
  if metadata then
    if metadata.range then
      return M._range.add_bytes(assert(source), metadata.range)
    elseif metadata.offset then
      return apply_range_offset(node, assert(source), metadata.offset)
    end
  end
  return { node:range(true) }
end

---@param buf integer
---@param start_row integer
---@param start_col integer
---@param end_row integer
---@param end_col integer
---@return string
local function buf_range_get_text(buf, start_row, start_col, end_row, end_col)
  local append_newline = end_col == 0 and start_row ~= end_row

  if end_col == 0 then
    if start_row == end_row then
      start_col = -1
      start_row = start_row - 1
    end
    end_col = -1
    end_row = end_row - 1
  end

  local lines = api.nvim_buf_get_text(buf, start_row, start_col, end_row, end_col)
  if append_newline then
    table.insert(lines, '')
  end

  return table.concat(lines, '\n')
end

--- Gets the text corresponding to a given node
---
---@param node TSNode
---@param source (integer|string) Buffer or string from which the {node} is extracted
---@param opts (table|nil) Optional parameters.
---          - metadata (table) Metadata of a specific capture. This would be
---            set to `metadata[capture_id]` when using |vim.treesitter.query.add_directive()|.
---@return string
function M.get_node_text(node, source, opts)
  local metadata = opts and opts.metadata

  if metadata and metadata.text then
    return metadata.text
  elseif type(source) == 'number' then
    if metadata and (metadata.range or metadata.offset) then
      return buf_range_get_text(source, M._range.unpack4(M.get_range(node, source, metadata)))
    end
    -- Hot path (e.g. query predicates): avoid allocating a range table.
    return buf_range_get_text(source, node:range())
  end

  ---@cast source string
  return source:sub(select(3, node:start()) + 1, select(3, node:end_()))
end

--- Determines whether (line, col) position is in node range
---
---@param node TSNode defining the range
---@param line integer Line (0-based)
---@param col integer Column (0-based)
---
---@return boolean True if the position is in node range
function M.is_in_node_range(node, line, col)
  return M.node_contains(node, { line, col, line, col + 1 })
end

--- Determines if a node contains a range
---
---@param node TSNode
---@param range table
---
---@return boolean True if the {node} contains the {range}
function M.node_contains(node, range)
  -- allow a table so nodes can be mocked
  vim.validate('node', node, { 'userdata', 'table' })
  vim.validate('range', range, M._range.validate, 'integer list with 4 or 6 elements')
  --- @diagnostic disable-next-line: missing-fields LuaLS bug
  local nrange = { node:range() } --- @type Range4
  return M._range.contains(nrange, range)
end

--- @class vim.treesitter.CaptureInfo
--- @field capture string Capture name
--- @field lang string Language name
--- @field metadata vim.treesitter.query.TSMetadata Query metadata, e.g. `priority` or `conceal`
--- @field id integer 1-based capture id in the query
--- @field pattern_id integer 1-based id of the matched pattern in the query
--- @field row integer Start row
--- @field col integer Start column
--- @field end_row integer End row
--- @field end_col integer End column (excluded)

---@deprecated Use vim.treesitter.get_captures() instead.
---@param buf integer
---@param row integer
---@param col integer
---@return vim.treesitter.CaptureInfo[]
function M.get_captures_at_pos(buf, row, col)
  vim.deprecate('vim.treesitter.get_captures_at_pos()', 'vim.treesitter.get_captures()', '0.15')
  return M.get_captures(buf, { row, col })
end

--- Gets the parser used for highlighting, which can have another language than the filetype, or else
--- the one for the filetype.
---
---@param buf integer
---@return vim.treesitter.LanguageTree?
local function get_highlights_parser(buf)
  local highlighter = M.highlighter.active[buf]
  if highlighter then
    return highlighter.tree
  end
  return (M.get_parser(buf))
end

---@param buf integer
---@param lang string
---@return vim.treesitter.Query?
local function get_highlights_query(buf, lang)
  local highlighter = M.highlighter.active[buf]
  if highlighter then
    return highlighter:get_query(lang):query()
  end
  return M.query.get(lang, 'highlights')
end

--- Returns highlight captures at a position, on a line, or overlapping a range.
---
--- {start} and {stop} can be a row number or a `{row, col}` pair. All rows and
--- columns are 0-based; columns are byte offsets.
---
--- Without {stop}, a row number queries the whole line and a `{row, col}` pair
--- queries one position.
---
--- With {stop}, return captures that overlap the range. The stop position is
--- excluded; a row number excludes that row. Empty ranges return no captures.
---
--- Each result includes the full captured node range, adjusted by directives such as
--- `#offset!`, which may extend outside the requested range. Returns an empty list if
--- treesitter highlighting is not active in {buf}, unless `force` is set.
---
---@since 15
---@param buf integer Buffer number (0 for current buffer)
---@param start integer|[integer,integer] Start row or `{row, col}`
---@param stop? integer|[integer,integer] Stop row or `{row, col}` (excluded)
---@param opts? table Optional keyword arguments:
---   - force (boolean) Use the parser of {buf} if highlighting is not active. (default: false)
---@return vim.treesitter.CaptureInfo[]
function M.get_captures(buf, start, stop, opts)
  buf = vim._resolve_bufnr(buf)

  --- @type integer, integer, integer, integer
  local start_row, start_col, end_row, end_col
  if type(start) == 'number' then
    start_row, start_col = start, 0
  else
    start_row, start_col = start[1], start[2]
  end

  if stop == nil then
    end_row = type(start) == 'number' and start_row + 1 or start_row
    end_col = type(start) == 'number' and 0 or start_col + 1
  elseif type(stop) == 'number' then
    end_row, end_col = stop, 0
  else
    end_row, end_col = stop[1], stop[2]
  end

  local force = opts and opts.force
  local parser = (M.highlighter.active[buf] or force) and get_highlights_parser(buf)
  if not parser or M._range.cmp_pos.ge(start_row, start_col, end_row, end_col) then
    return {}
  end

  local matches = {} --- @type vim.treesitter.CaptureInfo[]
  local query_range = { start_row, start_col, end_row, end_col } --- @type Range4

  -- Highlighting only parses visible ranges, so offscreen injections may be missing.
  parser:parse(query_range)
  parser:for_each_tree(function(tstree, tree)
    if not tstree then
      return
    end

    local root = tstree:root()
    if not M._range.intercepts({ root:range() }, query_range) then
      return
    end

    local query = get_highlights_query(buf, tree:lang())

    -- Some injected languages may not have highlight queries.
    if not query then
      return
    end

    local iter = query:iter_captures(root, buf, start_row, end_row, {
      start_col = start_col,
      end_col = end_col,
    })
    for id, node, metadata, match in iter do
      local nsrow, nscol, nerow, necol = node:range()
      if metadata[id] then
        nsrow, nscol, nerow, necol = M._range.unpack4(M.get_range(node, buf, metadata[id]))
      end
      if M._range.intercepts({ nsrow, nscol, nerow, necol }, query_range) then
        ---@diagnostic disable-next-line: invisible
        local capture = query.captures[id] -- name of the capture in the query
        if capture ~= nil then
          local _, pattern_id = match:info()
          matches[#matches + 1] = {
            capture = capture,
            metadata = metadata,
            lang = tree:lang(),
            id = id,
            pattern_id = pattern_id,
            row = nsrow,
            col = nscol,
            end_row = nerow,
            end_col = necol,
          }
        end
      end
    end
  end)
  return matches
end

--- 'inccommand' restores the text and changedtick after each key, so caching makes previews cheap.
local get_regions = vim.func._memoize('concat', function(buf, first, last, _changedtick, _source)
  local size = api.nvim_buf_get_offset(buf, api.nvim_buf_line_count(buf))
  local regions = vim.defaulttable() --- @type table<string, [integer, integer][]>
  for _, c in ipairs(M.get_captures(buf, first, last, { force = true })) do
    local range = M._range.add_bytes(buf, { c.row, c.col, c.end_row, c.end_col })
    table.insert(regions[c.capture], { range[3] - size, range[6] - size })
  end
  return regions
end)

--- Checks if a highlights query of {ltree} or its children has a capture for which {matches} is true.
---
---@param buf integer
---@param ltree vim.treesitter.LanguageTree
---@param matches fun(capture: string): boolean
---@return boolean
local function has_capture(buf, ltree, matches)
  local query = get_highlights_query(buf, ltree:lang())
  return query and vim.iter(query.captures):any(matches)
    or vim.iter(pairs(ltree:children())):any(function(_, child)
      return has_capture(buf, child, matches)
    end)
end

--- Gets the regions where |:substitute| can replace text for {scope}, see |:s_@|. Positions are byte
--- offsets from the end of the buffer, see `sub_in_scope()`.
---
---@param scope string As typed: "@foo" includes "@foo.bar", "@foo." does not, "!@foo" is the inverse.
---  "(" is reserved for nodes, see `sub_parse_flags()`.
---@param first integer First row
---@param last integer Last row (excluded)
---@return integer[]|string # Start and end of each region (both ascending), or an error message.
function M._sub_scope(scope, first, last)
  local buf = api.nvim_get_current_buf()
  local parser = get_highlights_parser(buf)
  if not parser then
    return 'no treesitter parser for this buffer'
  end

  local inverse, name = scope:match('^(!?)@(.*)$')
  ---@param capture string
  local function matches(capture)
    return vim.startswith(capture .. '.', name .. '.') or capture .. '.' == name
  end

  local matching = {} --- @type [integer, integer][]
  local source = tostring(M.highlighter.active[buf] or parser)
  for capture, regions in pairs(get_regions(buf, first, last, vim.b.changedtick, source)) do
    if matches(capture) then
      vim.list_extend(matching, regions)
    end
  end
  -- Don't treat this like a capture that does not occur, else "!@typo" substitutes everywhere.
  if not matching[1] and not has_capture(buf, parser, matches) then
    parser:parse(true) -- Maybe it is from an injected language outside of the range.
    if not has_capture(buf, parser, matches) then
      return 'unknown capture'
    end
  end
  table.sort(matching, function(a, b)
    return a[1] < b[1]
  end)

  local ret = {} --- @type integer[]
  -- End of the regions so far, initially before the start of the buffer.
  local pos = -api.nvim_buf_get_offset(buf, api.nvim_buf_line_count(buf)) - 1
  for _, region in ipairs(matching) do
    if inverse == '!' and region[1] >= pos then
      vim.list_extend(ret, { pos, region[1] }) -- Text between the regions.
    elseif inverse == '' and region[2] > pos then
      vim.list_extend(ret, region) -- Skip regions inside of another one.
    end
    pos = math.max(pos, region[2])
  end
  return inverse == '!' and vim.list_extend(ret, { pos, 0 }) or ret
end

--- Returns a list of highlight capture names under the cursor
---
---@param win integer|nil # |window-ID| or 0 for current window (default)
---
---@return string[] List of capture names
function M.get_captures_at_cursor(win)
  win = win or 0
  local bufnr = api.nvim_win_get_buf(win)
  local cursor = api.nvim_win_get_cursor(win)

  local data = M.get_captures(bufnr, { cursor[1] - 1, cursor[2] })

  local captures = {}

  for _, capture in ipairs(data) do
    table.insert(captures, capture.capture)
  end

  return captures
end

--- Optional keyword arguments:
--- @class vim.treesitter.get_node.Opts : vim.treesitter.LanguageTree.tree_for_range.Opts
--- @inlinedoc
---
--- Buffer number (nil or 0 for current buffer)
--- @field bufnr integer?
---
--- 0-indexed (row, col) tuple. Required if {bufnr} is not the current buffer
--- (default: window-local cursor)
--- @field pos [integer, integer]?
---
--- Parser language.
--- (default: from 'filetype')
--- @field lang string?
---
--- Ignore injected languages
--- (default: true)
--- @field ignore_injections boolean?
---
--- Include anonymous nodes
--- (default: false)
--- @field include_anonymous boolean?

--- Returns the smallest named node at the given position
---
--- NOTE: Calling this on an unparsed tree can yield an invalid node.
--- If the tree is not known to be parsed by, e.g., an active highlighter,
--- parse the tree first via
---
--- ```lua
--- vim.treesitter.get_parser(bufnr):parse(range)
--- ```
---
---@param opts vim.treesitter.get_node.Opts?
---
---@return TSNode | nil Node at the given position
function M.get_node(opts)
  opts = opts or {}

  local bufnr = vim._resolve_bufnr(opts.bufnr)

  local row, col --- @type integer, integer
  if opts.pos then
    assert(#opts.pos == 2, 'Position must be a (row, col) tuple')
    row, col = opts.pos[1], opts.pos[2]
  else
    assert(
      bufnr == api.nvim_get_current_buf(),
      'Position must be explicitly provided when not using the current buffer'
    )
    local pos = api.nvim_win_get_cursor(0)
    -- Subtract one to account for 1-based row indexing in nvim_win_get_cursor
    row, col = pos[1] - 1, pos[2]
  end

  assert(row >= 0 and col >= 0, 'Invalid position: row and col must be non-negative')

  local ts_range = { row, col, row, col }

  local root_lang_tree = M.get_parser(bufnr, opts.lang)
  if not root_lang_tree then
    return
  end

  if opts.include_anonymous then
    return root_lang_tree:node_for_range(ts_range, opts)
  end
  return root_lang_tree:named_node_for_range(ts_range, opts)
end

--- Starts treesitter highlighting for a buffer
---
--- Can be used in an ftplugin or FileType autocommand.
---
--- Note: By default, disables regex syntax highlighting, which may be required for some plugins.
--- In this case, add `vim.bo.syntax = 'ON'` after the call to `start`.
---
--- Note: By default, the highlighter parses code asynchronously, using a segment time of 3ms.
---
--- Example:
---
--- ```lua
--- vim.api.nvim_create_autocmd( 'FileType', { pattern = 'tex',
---     callback = function(ev)
---         vim.treesitter.start(ev.buf, 'latex')
---         vim.bo[ev.buf].syntax = 'ON'  -- only if additional legacy syntax is needed
---     end
--- })
--- ```
---
---@param buf integer? (default: current buffer) Buffer to be highlighted
---@param lang string? (default: from 'filetype') Language of the parser
function M.start(buf, lang)
  buf = vim._resolve_bufnr(buf)
  -- Ensure buffer is loaded. `:edit` over `bufload()` to show swapfile prompt.
  if not api.nvim_buf_is_loaded(buf) then
    if api.nvim_buf_get_name(buf) ~= '' then
      pcall(api.nvim_buf_call, buf, vim.cmd.edit)
    else
      vim.fn.bufload(buf)
    end
  end
  local parser = assert(M.get_parser(buf, lang))
  M.highlighter.new(parser)
end

--- Stops treesitter highlighting for a buffer
---
---@param buf integer|nil (default: current buffer) Buffer to stop highlighting
function M.stop(buf)
  buf = vim._resolve_bufnr(buf)

  if M.highlighter.active[buf] then
    M.highlighter.active[buf]:destroy()
  end
end

--- Open a window that displays a textual representation of the nodes in the language tree.
---
--- While in the window, press "a" to toggle display of anonymous nodes, "I" to toggle the
--- display of the source language of each node, "o" to toggle the query editor, and press
--- [<Enter>] to jump to the node under the cursor in the source buffer. Folding also works
--- (try |zo|, |zc|, etc.).
---
--- Can also be shown with `:InspectTree`. [:InspectTree]()
---
---@since 11
---@param opts table|nil Optional options table with the following possible keys:
---                      - bufnr (integer|nil): Buffer to draw the tree into. If omitted, a new
---                        buffer is created.
---                      - command (string|nil): Vimscript command to create the window. Default
---                        value is "60vnew". Only used when {winid} is nil.
---                      - lang (string|nil): The language of the source buffer. If omitted, detect
---                        from the filetype of the source buffer.
---                      - title (string|fun(bufnr:integer):string|nil): Title of the window. If a
---                        function, it accepts the buffer number of the source buffer as its only
---                        argument and should return a string.
---                      - winid (integer|nil): Window id to display the tree buffer in. If omitted,
---                        a new window is created with {command}.
function M.inspect_tree(opts)
  ---@diagnostic disable-next-line: invisible
  M.dev.inspect_tree(opts)
end

--- Returns the fold level for {lnum} in the current buffer. Can be set directly to 'foldexpr':
---
--- ```lua
--- vim.wo.foldexpr = vim.treesitter.foldexpr
--- ```
---
---@since 11
---@param lnum integer|nil Line number to calculate fold level for
---@return string
function M.foldexpr(lnum)
  return M._fold.foldexpr(lnum)
end

--- Starts or adjusts a |Visual| selection at cursor, based on tree nodes. The `target` parameter
--- decides the selection behavior.
---
---@param target 'parent'|'child'|'next'|'prev'|'extend_next'|'extend_prev' Decides the selection behavior.
---@param count? integer (default: 1) Expand or adjust the selection this many times.
function M.select(target, count)
  vim.validate('target', target, 'string')
  vim.validate('count', count, 'number', true)
  count = count or 1

  if target == 'parent' then
    return M._select.select_parent(count)
  elseif target == 'child' then
    return M._select.select_child(count)
  elseif target == 'next' then
    return M._select.select_next(count)
  elseif target == 'prev' then
    return M._select.select_prev(count)
  elseif target == 'extend_next' then
    return M._select.select_grow_next(count)
  elseif target == 'extend_prev' then
    return M._select.select_grow_prev(count)
  else
    error(('Invalid target: %s'):format(target))
  end
end

return M
