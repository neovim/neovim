local api = vim.api
local query = vim.treesitter.query
local Range = require('vim.treesitter._range')
local cmp_lt = Range.cmp_pos.lt
local cmp_ge = Range.cmp_pos.ge

local ns = api.nvim_create_namespace('nvim.treesitter.highlighter')
-- If conceal changes the layout, wait for it, so that text does not move after it is drawn and
-- floating windows get the right height. Loading the queries of a language can take about 50 ms, but
-- a delay of more than 100 ms is noticeable.
local conceal_timeout_ns = 100 * 1000000
-- Number of rows for which conceal is added at once. Fewer rows are slower; more rows are hardly
-- faster, and slow down small windows.
local conceal_rows = 32

---@alias vim.treesitter.highlighter.Iter fun(end_line: integer|nil, end_col: integer|nil): integer, TSNode, vim.treesitter.query.TSMetadata, TSQueryMatch, TSTree

---@class (private) vim.treesitter.highlighter.Query
---@field private _query vim.treesitter.Query?
---@field lang string
---@field private hl_cache table<integer,integer>
local TSHighlighterQuery = {}
TSHighlighterQuery.__index = TSHighlighterQuery

---@private
---@param lang string
---@param query_string string?
---@return vim.treesitter.highlighter.Query
function TSHighlighterQuery.new(lang, query_string)
  local self = setmetatable({}, TSHighlighterQuery)
  self.lang = lang
  self.hl_cache = {}

  if query_string then
    self._query = query.parse(lang, query_string)
  else
    self._query = query.get(lang, 'highlights')
  end

  return self
end

---@package
---@param capture integer
---@return integer?
function TSHighlighterQuery:get_hl_from_capture(capture)
  if not self.hl_cache[capture] then
    local name = assert(assert(self._query).captures[capture])
    local id = 0
    if not vim.startswith(name, '_') then
      id = api.nvim_get_hl_id_by_name('@' .. name .. '.' .. self.lang)
    end
    self.hl_cache[capture] = id
  end

  return self.hl_cache[capture]
end

---@nodoc
function TSHighlighterQuery:query()
  return self._query
end

---@class (private) vim.treesitter.highlighter.State
---@field tstree TSTree
---@field ranges Range6[] included ranges of `tstree`
---@field root_range Range4
---@field next_row integer
---@field next_col integer
---@field iter vim.treesitter.highlighter.Iter?
---@field highlighter_query vim.treesitter.highlighter.Query

---@nodoc
---@class vim.treesitter.highlighter
---@field active table<integer,vim.treesitter.highlighter>
---@field bufnr integer
---@field private orig_spelloptions string
--- Trees in the current window, with the position up to which they are drawn.
---@field private _highlight_states vim.treesitter.highlighter.State[]
---@field private _queries table<string,vim.treesitter.highlighter.Query>
--- Whether a query of the tree can conceal text. Never turns off, since injections come and go.
---@field private _has_conceal boolean
---@field private _has_conceal_line boolean
--- Rows whose conceal is in the marktree (see `TSHighlighter._on_conceal()`).
---@field private _conceal_checked table<integer, boolean>
---@field tree vim.treesitter.LanguageTree
--- Unregisters the callbacks on `tree`.
---@field private _unregister_cbs fun()
--- Visible rows of all windows in the last redraw.
---@field private _visible Range2[]
---@field private redraw_count integer
--- Whether an async parse is running, or a parse failed.
---@field parsing boolean
--- When the current window exceeds 'redrawtime'.
---@field package _deadline number
--- Whether 'redrawtime' was exceeded, which disables highlighting until CTRL-L.
---@field package _timed_out boolean?
local TSHighlighter = {
  active = {},
}

TSHighlighter.__index = TSHighlighter

--- Gets the highlighter of {buf}, unless it timed out.
---@param buf integer
---@return vim.treesitter.highlighter?
local function get_active(buf)
  local self = TSHighlighter.active[buf]
  return self and not self._timed_out and self or nil
end

---@return number # `hrtime()` at which 'redrawtime' is exceeded
local function get_deadline()
  local redrawtime = vim.o.redrawtime
  return redrawtime > 0 and vim.uv.hrtime() + redrawtime * 1000000 or math.huge
end

---@nodoc
---
--- Creates a highlighter for `tree`.
---
---@param tree vim.treesitter.LanguageTree parser object to use for highlighting
---@param opts (table|nil) Configuration of the highlighter:
---           - queries table overwrite queries used by the highlighter
---@return vim.treesitter.highlighter Created highlighter object
function TSHighlighter.new(tree, opts)
  local source = tree:source()
  if type(source) ~= 'number' then
    error('TSHighlighter can not be used with a string parser source.')
  end

  -- Reuse the highlighter rather than registering duplicate callbacks.
  local existing = TSHighlighter.active[source]
  if existing then
    if existing.tree == tree then
      existing:_reset_timeout()
      return existing
    end
    existing:destroy()
  end

  local self = setmetatable({}, TSHighlighter)

  opts = opts or {} ---@type { queries: table<string,string> }
  self.tree = tree

  self.bufnr = source
  self.redraw_count = 0
  self._has_conceal = false
  self._has_conceal_line = false
  self._conceal_checked = {}
  self._queries = {}
  self._highlight_states = {}
  self._visible = {}
  self.parsing = false

  -- Queries for a specific language can be overridden by a custom
  -- string query... if one is not provided it will be looked up by file.
  if opts.queries then
    for lang, query_string in pairs(opts.queries) do
      self:_set_query(TSHighlighterQuery.new(lang, query_string))
    end
  end
  tree:for_each_tree(function(_, ltree)
    self:get_query(ltree:lang())
  end)
  self:get_query(tree:lang())
  self.orig_spelloptions = vim.bo[self.bufnr].spelloptions

  vim.bo[self.bufnr].syntax = ''
  vim.b[self.bufnr].ts_highlight = true

  -- Register right before activating: `destroy()` only unregisters an active highlighter.
  self._unregister_cbs = tree:register_cbs({
    on_detach = function() -- Only the root emits detach.
      self:on_detach()
    end,
    on_bytes = function(buf, _, start_row, _, _, old_row, _, _, new_row)
      if TSHighlighter.active[buf] ~= self then
        return
      end
      -- Recheck the edited rows; the rows below move along with their marks, and on_changedtree()
      -- rechecks rows whose syntax changed.
      if old_row == new_row then
        for row = start_row, start_row + new_row do
          self._conceal_checked[row] = nil
        end
        return
      end
      local checked = {} ---@type table<integer, boolean>
      for row, v in pairs(self._conceal_checked) do
        if row < start_row then
          checked[row] = v
        elseif row > start_row + old_row then
          checked[row + new_row - old_row] = v
        end
      end
      self._conceal_checked = checked
    end,
    on_changedtree = function(...)
      self:on_changedtree(...)
    end,
    on_child_added = function(child)
      if TSHighlighter.active[self.bufnr] ~= self then
        return
      end
      self:get_query(child:lang())
    end,
  }, true)
  TSHighlighter.active[self.bufnr] = self

  -- Tricky: if syntax hasn't been enabled, we need to reload color scheme
  -- but use synload.vim rather than syntax.vim to not enable
  -- syntax FileType autocmds. Later on we should integrate with the
  -- `:syntax` and `set syntax=...` machinery properly.
  -- Still need to ensure that syntaxset augroup exists, so that calling :destroy()
  -- immediately afterwards will not error.
  if vim.g.syntax_on ~= 1 then
    vim.cmd.runtime({ 'syntax/synload.vim', bang = true })
    api.nvim_create_augroup('syntaxset', { clear = false })
  end

  vim._with({ buf = self.bufnr }, function()
    vim.opt_local.spelloptions:append('noplainbuffer')
  end)

  return self
end

--- @nodoc
--- Removes all internal references to the highlighter
function TSHighlighter:destroy()
  if TSHighlighter.active[self.bufnr] ~= self then
    return
  end
  TSHighlighter.active[self.bufnr] = nil
  self._unregister_cbs()

  if self._has_conceal and api.nvim_buf_is_valid(self.bufnr) then
    api.nvim__buf_set_conceal_provider(self.bufnr, false)
  end
  if api.nvim_buf_is_loaded(self.bufnr) then
    vim.bo[self.bufnr].spelloptions = self.orig_spelloptions
    vim.b[self.bufnr].ts_highlight = nil
    api.nvim_buf_clear_namespace(self.bufnr, ns, 0, -1)
    if vim.g.syntax_on == 1 then
      api.nvim_exec_autocmds(
        'FileType',
        { group = 'syntaxset', buf = self.bufnr, modeline = false }
      )
    end
  end
end

---@package
function TSHighlighter:_on_timeout()
  self._timed_out = true
  vim.schedule(function()
    vim.notify("'redrawtime' exceeded, treesitter highlighting disabled", vim.log.levels.WARN)
  end)
end

---@private
function TSHighlighter:_reset_timeout()
  if self._timed_out then
    self._timed_out = nil
    self.parsing = false
    self._conceal_checked = {}
    api.nvim__redraw({ buf = self.bufnr, valid = false, flush = false })
  end
end

---@param srow integer
---@param erow integer exclusive
---@private
function TSHighlighter:prepare_highlight_states(srow, erow)
  self._highlight_states = {}
  self._deadline = get_deadline()

  -- Only consider trees within the visible range
  self.tree:_for_each_tree_in({ { srow, erow + 1 } }, function(tstree, tree)
    local root_start_row, root_start_col, root_end_row, root_end_col = tstree:root():range()

    local hl_query = self:get_query(tree:lang())
    -- Some injected languages may not have highlight queries.
    if not hl_query:query() then
      return
    end

    -- _highlight_states should be a list so that the highlights are added in the same order as
    -- for_each_tree traversal. This ensures that parents' highlight don't override children's.
    table.insert(self._highlight_states, {
      tstree = tstree,
      ranges = tstree:included_ranges(true),
      root_range = { root_start_row, root_start_col, root_end_row, root_end_col },
      next_row = 0,
      next_col = 0,
      iter = nil,
      highlighter_query = hl_query,
    })
  end)
end

---@param fn fun(state: vim.treesitter.highlighter.State)
---@package
function TSHighlighter:for_each_highlight_state(fn)
  for _, state in ipairs(self._highlight_states) do
    fn(state)
  end
end

---@package
function TSHighlighter:on_detach()
  self:destroy()
end

---@package
---@param changes Range6[]
function TSHighlighter:on_changedtree(changes)
  if TSHighlighter.active[self.bufnr] ~= self then
    return
  end
  for _, ch in ipairs(changes) do
    api.nvim__redraw({ buf = self.bufnr, range = { ch[1], ch[4] + 1 }, flush = false })
    -- ch[4] is UINT32_MAX for an unbounded range, e.g. on the first parse.
    if ch[4] == 2 ^ 32 - 1 then
      self._conceal_checked = {}
    else
      for i = ch[1], ch[4] do
        self._conceal_checked[i] = nil
      end
    end
  end
end

--- Gets the query used for @param lang
---@private
---@param hl_query vim.treesitter.highlighter.Query
function TSHighlighter:_set_query(hl_query)
  self._queries[hl_query.lang] = hl_query
  local ts_query = hl_query:query()
  self._has_conceal_line = self._has_conceal_line or ts_query ~= nil and ts_query.has_conceal_line
  if ts_query and ts_query.has_conceal and not self._has_conceal then
    self._has_conceal = true
    api.nvim__buf_set_conceal_provider(self.bufnr, true)
  end
end

---@nodoc
---@param lang string Language used by the highlighter.
---@return vim.treesitter.highlighter.Query
function TSHighlighter:get_query(lang)
  if not self._queries[lang] then
    local success, result = pcall(TSHighlighterQuery.new, lang)
    if not success then
      self:destroy()
      error(result)
    end
    self:_set_query(result)
  end

  return self._queries[lang]
end

--- @param match TSQueryMatch
--- @param bufnr integer
--- @param capture integer
--- @param metadata vim.treesitter.query.TSMetadata
--- @return string?
local function get_url(match, bufnr, capture, metadata)
  ---@type string|integer|nil
  local url = metadata[capture] and metadata[capture].url

  if not url or type(url) == 'string' then
    return url
  end

  local captures = match:captures()

  if not captures[url] then
    return
  end

  -- Assume there is only one matching node. If there is more than one, take the URL
  -- from the first.
  local other_node = assert(captures[url][1])

  return vim.treesitter.get_node_text(other_node, bufnr, {
    metadata = metadata[url],
  })
end

--- @param capture_name string
--- @return boolean?, integer
local function get_spell(capture_name)
  if capture_name == 'spell' then
    return true, 0
  elseif capture_name == 'nospell' then
    -- Give nospell a higher priority so it always overrides spell captures.
    return false, 1
  end
  return nil, 0
end

---@param self vim.treesitter.highlighter
---@param buf integer
---@param range_start_row integer
---@param range_start_col integer
---@param range_end_row integer
---@param range_end_col integer
---@param on_spell boolean
local function on_range_impl(
  self,
  buf,
  range_start_row,
  range_start_col,
  range_end_row,
  range_end_col,
  on_spell
)
  local draw_range = { range_start_row, range_start_col, range_end_row, range_end_col }

  local MAX_ROW = 2147483647 -- sentinel for skipping to the end of file
  local skip_until_row = MAX_ROW
  local skip_until_col = 0

  local subtree_counter = 0
  self:for_each_highlight_state(function(state)
    subtree_counter = subtree_counter + 1
    local root_range = state.root_range

    if not Range.intercepts(root_range, draw_range) then
      -- A tree before the range has nothing left to draw, so it must not hold back the skip position.
      if
        cmp_ge(root_range[1], root_range[2], range_end_row, range_end_col)
        and cmp_lt(root_range[1], root_range[2], skip_until_row, skip_until_col)
      then
        skip_until_row = root_range[1]
        skip_until_col = root_range[2]
      end
      return
    end

    local next_row = state.next_row
    local next_col = state.next_col
    local hl_query = assert(state.highlighter_query:query())

    if state.iter == nil or cmp_lt(next_row, next_col, range_start_row, range_start_col) then
      local root_node = state.tstree:root()
      -- Mainly used to skip over folds

      -- TODO(lewis6991): Creating a new iterator loses the cached predicate results for query
      -- matches. Move this logic inside iter_captures() so we can maintain the cache.
      state.iter = hl_query:iter_captures(root_node, self.bufnr, range_start_row, root_range[3], {
        start_col = range_start_col,
        end_col = root_range[4],
        _deadline = self._deadline,
      })
    end

    local captures = hl_query.captures

    while cmp_lt(next_row, next_col, range_end_row, range_end_col) do
      local capture, node, metadata, match = state.iter(range_end_row, range_end_col)
      if not node then
        next_row = vim._maxint
        next_col = vim._maxint
        break
      end

      local outer_range = vim.treesitter.get_range(node, buf, metadata and metadata[capture])
      if cmp_lt(next_row, next_col, outer_range[1], outer_range[2]) then
        next_row = outer_range[1]
        next_col = outer_range[2]
      end

      if not capture then
        break
      end

      for _, range in ipairs(Range.clip({ outer_range }, state.ranges)) do
        local start_row, start_col, end_row, end_col = Range.unpack4(range)

        local hl = state.highlighter_query:get_hl_from_capture(capture)

        local capture_name = assert(captures[capture])

        local spell, spell_pri_offset = get_spell(capture_name)

        -- The "priority" attribute can be set at the pattern level or on a particular capture
        local priority = (
          vim._tointeger(metadata.priority or metadata[capture] and metadata[capture].priority)
          or vim.hl.priorities.treesitter
        ) + spell_pri_offset

        local url = get_url(match, buf, capture, metadata)

        if hl and (not on_spell or spell ~= nil) then
          -- Workaround for #35814: ensure the range is within buffer bounds,
          -- allowing the last line if end_col is 0.
          -- TODO(skewb1k): investigate a proper concurrency-safe handling of extmarks.
          if (end_row + (end_col > 0 and 1 or 0)) <= api.nvim_buf_line_count(buf) then
            api.nvim_buf_set_extmark(buf, ns, start_row, start_col, {
              end_row = end_row,
              end_col = end_col,
              hl_group = hl,
              ephemeral = true,
              priority = priority,
              spell = spell,
              url = url,
              _subpriority = subtree_counter,
            })
          end
        end
      end
    end

    state.next_row = next_row
    state.next_col = next_col
    if cmp_lt(next_row, next_col, skip_until_row, skip_until_col) then
      skip_until_row = next_row
      skip_until_col = next_col
    end
  end)
  if vim.uv.hrtime() >= self._deadline then
    self:_on_timeout()
  end
  return skip_until_row, skip_until_col
end

---@private
---@param buf integer
---@param br integer
---@param bc integer
---@param er integer
---@param ec integer
function TSHighlighter._on_range(_, _, buf, br, bc, er, ec, _)
  local self = get_active(buf)
  if not self then
    return
  end

  return on_range_impl(self, buf, br, bc, er, ec, false)
end

---@private
---@param buf integer
---@param srow integer
---@param erow integer
function TSHighlighter._on_spell_nav(_, _, buf, srow, _, erow, _)
  local self = get_active(buf)
  if not self then
    return
  end

  -- Do not affect potentially populated highlight state. Here we just want a temporary
  -- empty state so the C code can detect whether the region should be spell checked.
  local highlight_states = self._highlight_states
  local search_erow = math.max(erow, srow + 1)
  self:prepare_highlight_states(srow, erow)

  on_range_impl(self, buf, srow, 0, search_erow, 0, true)
  self._highlight_states = highlight_states
end

--- Parses `range`. If this takes too long, it continues asynchronously, and the buffer is redrawn
--- when it is done.
---@private
---@param win integer
---@param range Range2
---@return boolean # Whether the trees are up to date.
function TSHighlighter:_parse(win, range)
  if self.parsing then
    return false
  end
  local buf = self.bufnr
  local timeout = self:_conceal_sets_layout(win) and conceal_timeout_ns or nil
  -- The first parse after an edit drops the injections in all other rows.
  local ranges = vim.list_extend({ range }, self._visible)
  self.parsing = nil
    == self.tree:_async_parse(ranges, function(err, trees)
      -- Do not retry after an error: it skips highlighting in all windows.
      self.parsing = self.parsing or err ~= nil
      if err == 'TIMEOUT' then
        self:_on_timeout()
      end
      if trees and self.parsing and TSHighlighter.active[buf] == self then
        self.parsing = false
        api.nvim__redraw({ buf = buf, valid = false, flush = false })
      end
    end, timeout)
  return not self.parsing
end

---@private
--- Whether conceal can change the layout of `win`, so that drawing should wait for it.
---@param win integer
---@return boolean
function TSHighlighter:_conceal_sets_layout(win)
  local level = vim.wo[win].conceallevel
  return self._has_conceal and vim.wo[win].wrap and level > 0
    or self._has_conceal_line and level > 1
end

---@private
--- Adds the conceal of row `row`, and of unchecked rows around it, to the marktree. Every mark
--- conceals (a part of) a single row, so that each row can be updated on its own.
---@param win integer
---@param buf integer
---@param row integer
function TSHighlighter._on_conceal(_, win, buf, row)
  local self = get_active(buf)
  if not self or not self._has_conceal or self._conceal_checked[row] then
    return
  end

  local first = row - row % conceal_rows
  local last = math.min(first + conceal_rows, api.nvim_buf_line_count(buf)) - 1
  local srow, erow = row, row
  while srow > first and not self._conceal_checked[srow - 1] do
    srow = srow - 1
  end
  while erow < last and not self._conceal_checked[erow + 1] do
    erow = erow + 1
  end

  if not self:_parse(win, { srow, erow + 1 }) then
    return -- Keep the marks until the redraw after the parse.
  end
  for r = srow, erow do
    self._conceal_checked[r] = true
  end
  api.nvim_buf_clear_namespace(buf, ns, srow, erow + 1)

  local deadline = get_deadline()
  self.tree:_for_each_tree_in({ { srow, erow + 1 } }, function(tstree, ltree)
    local hl_query = self:get_query(ltree:lang())
    local ts_query = hl_query:query()
    if ts_query and ts_query.has_conceal then
      self:_add_conceal(tstree, hl_query, srow, erow, deadline)
    end
  end)
  if vim.uv.hrtime() >= deadline then
    self:_on_timeout()
  end
end

---@private
---@param tstree TSTree
---@param hl_query vim.treesitter.highlighter.Query
---@param srow integer
---@param erow integer inclusive
---@param deadline number
function TSHighlighter:_add_conceal(tstree, hl_query, srow, erow, deadline)
  local buf = self.bufnr
  local ranges = tstree:included_ranges(true)
  local ts_query = assert(hl_query:query())

  -- Also search the adjacent rows, since `#offset!` can move a capture.
  for capture, node, metadata in
    ts_query:iter_captures(tstree:root(), buf, math.max(srow - 1, 0), erow + 2, {
      _deadline = deadline,
    })
  do
    local capture_metadata = metadata[capture] or {}
    local conceal = metadata.conceal ---@type boolean|string?
    if ts_query.captures[capture] == 'noconceal' then
      conceal = false
    elseif conceal == nil then
      conceal = capture_metadata.conceal
    end
    local conceal_lines = metadata.conceal_lines or capture_metadata.conceal_lines
    local priority = vim._tointeger(metadata.priority or capture_metadata.priority)
      or vim.hl.priorities.treesitter

    local range = vim.treesitter.get_range(node, buf, metadata[capture])
    local has_conceal = conceal ~= nil or conceal_lines
    for _, r in ipairs(has_conceal and Range.clip({ range }, ranges) or {}) do
      local start_row, start_col, end_row, end_col = Range.unpack4(r)
      -- A capture that ends at column 0 does not include that row.
      local last_row = end_col == 0 and math.max(start_row, end_row - 1) or end_row
      for row = math.max(start_row, srow), math.min(last_row, erow) do
        if conceal ~= nil then
          api.nvim_buf_set_extmark(buf, ns, row, row == start_row and start_col or 0, {
            end_row = row,
            end_col = row == end_row and end_col or vim.v.maxcol,
            strict = false,
            conceal = conceal,
            hl_group = conceal and conceal ~= '' and hl_query:get_hl_from_capture(capture) or nil,
            undo_restore = false,
            _conceal_continuation = conceal ~= false and row ~= start_row,
            priority = priority + (conceal == false and 1 or 0),
          })
        end
        if conceal_lines then
          api.nvim_buf_set_extmark(buf, ns, row, 0, { conceal_lines = '', undo_restore = false })
        end
      end
    end
  end
end

---@private
---@param buf integer
---@param topline integer
---@param botline integer
function TSHighlighter._on_win(_, _, buf, topline, botline)
  local self = get_active(buf)
  if not self then
    return false
  end
  self.redraw_count = self.redraw_count + 1
  self:prepare_highlight_states(topline, botline)
  return next(self._highlight_states) ~= nil
end

---@private
function TSHighlighter._on_clear()
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
    local self = TSHighlighter.active[api.nvim_win_get_buf(win)]
    if self then
      self:_reset_timeout()
    end
  end
end

function TSHighlighter._on_start()
  local wins = {} ---@type [integer, vim.treesitter.highlighter, Range2][]
  local visible = {} ---@type table<vim.treesitter.highlighter, Range2[]>
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
    local buf = api.nvim_win_get_buf(win)
    local self = get_active(buf)
    if self then
      local topline = vim.fn.line('w0', win) - 1
      -- +1 because w$ is the last completely displayed line (w_botline - 1), which may be -1 of the
      -- last line that is at least partially visible.
      local botline = math.min(vim.fn.line('w$', win) + 1, api.nvim_buf_line_count(buf))
      wins[#wins + 1] = { win, self, { topline, botline } }
      visible[self] = visible[self] or {}
      table.insert(visible[self], { topline, botline })
    end
  end
  for _, item in ipairs(wins) do
    local win, self, range = item[1], item[2], item[3]
    self._visible = visible[self]
    if self:_parse(win, range) and self:_conceal_sets_layout(win) then
      -- Add the conceal before drawing, since it can bring more lines into view.
      for row = range[1], range[2] - 1 do
        TSHighlighter._on_conceal(nil, win, self.bufnr, row)
      end
    end
  end
end

api.nvim_set_decoration_provider(ns, {
  on_win = TSHighlighter._on_win,
  on_start = TSHighlighter._on_start,
  on_range = TSHighlighter._on_range,
  _on_spell_nav = TSHighlighter._on_spell_nav,
  _on_conceal = TSHighlighter._on_conceal,
  _on_clear = TSHighlighter._on_clear,
})

return TSHighlighter
