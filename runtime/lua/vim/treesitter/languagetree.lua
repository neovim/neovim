--- @brief A [LanguageTree]() contains a tree of parsers: the root treesitter parser for {lang} and
--- any "injected" language parsers, which themselves may inject other languages, recursively.
--- For example a Lua buffer containing some Vimscript commands needs multiple parsers to fully
--- understand its contents.
---
--- To create a LanguageTree (parser object) for a given buffer and language, use:
---
--- ```lua
--- local parser = vim.treesitter.get_parser(bufnr, lang)
--- ```
---
--- (where `bufnr=0` means current buffer). `lang` defaults to 'filetype'.
--- Note: currently the parser is retained for the lifetime of a buffer but this may change;
--- a plugin should keep a reference to the parser object if it wants incremental updates.
---
--- Whenever you need to access the current syntax tree, parse the buffer:
---
--- ```lua
--- local tree = parser:parse({ start_row, end_row })
--- ```
---
--- This returns a table of immutable |treesitter-tree| objects representing the current state of
--- the buffer. When the plugin wants to access the state after a (possible) edit it must call
--- `parse()` again. If the buffer wasn't edited, the same tree will be returned again without extra
--- work. If the buffer was parsed before, incremental parsing will be done of the changed parts.
---
--- Note: To use the parser directly inside a |nvim_buf_attach()| Lua callback, you must call
--- |vim.treesitter.get_parser()| before you register your callback. But preferably parsing
--- shouldn't be done directly in the change callback anyway as they will be very frequent. Rather
--- a plugin that does any kind of analysis on a tree should use a timer to throttle too frequent
--- updates.
---

-- Debugging:
--
-- vim.g.__ts_debug levels:
--    - 1. Messages from languagetree.lua
--    - 2. Parse messages from treesitter
--    - 2. Lex messages from treesitter
--
-- Log file can be found in stdpath('log')/treesitter.log

local query = require('vim.treesitter.query')
local language = require('vim.treesitter.language')
local Range = require('vim.treesitter._range')
local hrtime = vim.uv.hrtime

-- Parse in 3ms chunks.
local default_parse_timeout_ns = 3 * 1000000

---@alias TSCallbackName
---| 'changedtree'
---| 'bytes'
---| 'detach'
---| 'child_added'
---| 'child_removed'

---@alias TSCallbackNameOn
---| 'on_changedtree'
---| 'on_bytes'
---| 'on_detach'
---| 'on_child_added'
---| 'on_child_removed'

---@alias ParserThreadState { yield_at: integer? } Time of `hrtime()`.

--- @type table<TSCallbackNameOn,TSCallbackName>
local TSCallbackNames = {
  on_changedtree = 'changedtree',
  on_bytes = 'bytes',
  on_detach = 'detach',
  on_child_added = 'child_added',
  on_child_removed = 'child_removed',
}

---Text that is parsed into one tree.
---@nodoc
---@class (private) vim.treesitter.LanguageTree.Region
---Same as `tree:included_ranges(true)`, but empty if this is the entire source.
---@field ranges Range6[]
---@field parent? vim.treesitter.LanguageTree.Region Region of the parent language that injects this one.
---@field tree TSTree? Not set if the region was never parsed.
---@field valid boolean Whether `tree` is up to date.
---Rows in which `tree` was searched for injections. Empty if `tree` is new, so that the injections
---still are those of the previous tree.
---@field scanned Range2[]

---@nodoc
---@class vim.treesitter.LanguageTree
---@field private _callbacks table<TSCallbackName,function[]> Callback handlers
---@field package _callbacks_rec table<TSCallbackName,function[]> Callback handlers (recursive)
---@field private _children table<string,vim.treesitter.LanguageTree> Injected languages
---@field private _injection_query? vim.treesitter.Query Query defining injected languages
---Patterns of the injection query that are combined, and thus have to search the whole tree.
---@field private _combined_query? vim.treesitter.Query
---The other patterns of the injection query, if there are combined ones.
---@field private _separate_query? vim.treesitter.Query
---@field private _opts table Options
---@field private _parser TSParser Parser for language
---Region in which `_parser` was interrupted.
---@field private _pending? vim.treesitter.LanguageTree.Region
---Callbacks of the running async parses, keyed by range
---@field private _cb_queues table<string, fun(err?: string, trees?: table<integer, TSTree>)[]>
---@field private _regions vim.treesitter.LanguageTree.Region[]
---@field private _lang string Language name
---@field private _parent? vim.treesitter.LanguageTree Parent LanguageTree
---@field private _source (integer|string) Buffer or string to parse
---@field private _logger? fun(logtype: string, msg: string)
---@field private _logfile? file
local LanguageTree = {}

-- Shared, since large files have many regions.
local all_rows = { { 0, vim.v.maxcol } } ---@type Range2[]
local no_rows = {} ---@type Range2[]

---Optional arguments:
---@class vim.treesitter.LanguageTree.new.Opts
---@inlinedoc
---@field queries? table<string,string>  -- Deprecated
---@field injections? table<string,string>

LanguageTree.__index = LanguageTree

---@param ranges Range6[]
---@param parent? vim.treesitter.LanguageTree.Region
---@return vim.treesitter.LanguageTree.Region
local function new_region(ranges, parent)
  return { ranges = ranges, parent = parent, valid = false, scanned = no_rows }
end

--- @nodoc
---
--- LanguageTree contains a tree of parsers: the root treesitter parser for {lang} and any
--- "injected" language parsers, which themselves may inject other languages, recursively.
---
---@param source (integer|string) Buffer or text string to parse
---@param lang string Root language of this tree
---@param opts vim.treesitter.LanguageTree.new.Opts?
---@return vim.treesitter.LanguageTree parser object
function LanguageTree.new(source, lang, opts)
  assert(language.add(lang))
  opts = opts or {}

  if source == 0 then
    source = vim.api.nvim_get_current_buf()
  end

  local injections = opts.injections or {}
  local injection_query = injections[lang] and query.parse(lang, injections[lang])
    or query.get(lang, 'injections')
  local combined_query, separate_query ---@type vim.treesitter.Query?, vim.treesitter.Query?
  if injection_query and #injection_query.captures == 0 then
    injection_query = nil
  elseif injection_query and injection_query.has_combined_injections then
    combined_query, separate_query = injection_query:_split_combined()
  end

  --- @type vim.treesitter.LanguageTree
  local self = setmetatable({
    _source = source,
    _lang = lang,
    _children = {},
    _regions = { new_region({}) },
    _opts = opts,
    _injection_query = injection_query,
    _combined_query = combined_query,
    _separate_query = separate_query,
    _parser = vim._create_ts_parser(lang),
    _cb_queues = {},
    _callbacks = {},
    _callbacks_rec = {},
  }, LanguageTree)

  if vim.g.__ts_debug and type(vim.g.__ts_debug) == 'number' then
    self:_set_logger()
    self:_log('START')
  end

  for _, name in pairs(TSCallbackNames) do
    self._callbacks[name] = {}
    self._callbacks_rec[name] = {}
  end

  return self
end

--- @private
function LanguageTree:_set_logger()
  local source = self:source()
  source = type(source) == 'string' and 'text' or tostring(source)

  local lang = self:lang()

  local logdir = vim.fn.stdpath('log') --[[@as string]]

  vim.fn.mkdir(logdir, 'p')
  local logfilename = vim.fs.joinpath(logdir, 'treesitter.log')

  local logfile, openerr = io.open(logfilename, 'a+')

  if not logfile or openerr then
    error(string.format('Could not open file (%s) for logging: %s', logfilename, openerr))
    return
  end

  self._logfile = logfile

  self._logger = function(logtype, msg)
    self._logfile:write(string.format('%s:%s:(%s) %s\n', source, lang, logtype, msg))
    self._logfile:flush()
  end

  local log_lex = vim.g.__ts_debug >= 3
  local log_parse = vim.g.__ts_debug >= 2
  self._parser:_set_logger(log_lex, log_parse, self._logger)
end

---Yields if the current time slice of an async parse is used up.
---@param thread_state ParserThreadState
---@async
local function check_time(thread_state)
  if thread_state.yield_at and hrtime() >= thread_state.yield_at then
    coroutine.yield(false)
  end
end

---@private
---@param ... any
function LanguageTree:_log(...)
  if not self._logger then
    return
  end

  if not vim.g.__ts_debug or vim.g.__ts_debug < 1 then
    return
  end

  local args = { ... }
  if type(args[1]) == 'function' then
    args = { args[1]() }
  end

  local info = assert(debug.getinfo(2, 'nl'))
  local nregions = #self._regions
  local prefix =
    string.format('%s:%d: (#regions=%d) ', info.name or '???', info.currentline or 0, nregions)

  local msg = { prefix }
  for _, x in ipairs(args) do
    if type(x) == 'string' then
      msg[#msg + 1] = x
    else
      msg[#msg + 1] = vim.inspect(x, { newline = ' ', indent = '' })
    end
  end
  self._logger('nvim', table.concat(msg, ' '))
end

--- Invalidates this parser and its children.
---
--- Should only be called when the tracked state of the LanguageTree is not valid against the parse
--- tree in treesitter. Doesn't clear filesystem cache. Called often, so needs to be fast.
---@param reload boolean|nil
function LanguageTree:invalidate(reload)
  self._pending = nil

  for _, region in ipairs(self._regions) do
    region.valid = false
    region.scanned = no_rows
    -- buffer was reloaded, reparse all trees
    if reload then
      self:_drop_tree(region)
    end
  end

  for _, child in pairs(self._children) do
    child:invalidate(reload)
  end
end

--- Returns all trees of the regions parsed by this parser.
--- Does not include child languages.
--- The result is list-like if
--- * this LanguageTree is the root, in which case the result is empty or a singleton list; or
--- * the root LanguageTree is fully parsed.
---
---@return table<integer, TSTree>
function LanguageTree:trees()
  local trees = {} ---@type table<integer, TSTree>
  for i, region in ipairs(self._regions) do
    trees[i] = region.tree
  end
  return trees
end

--- Gets the language of this tree node.
--- @return string
function LanguageTree:lang()
  return self._lang
end

--- Converts {range} to a sorted list of separate rows, since injections are searched by row.
---@param range? boolean|Range|Range[] `true` for all rows, `false` or `nil` for none.
---@return Range2[]
local function to_rows(range)
  if type(range) ~= 'table' then
    return range and all_rows or no_rows
  end

  local list = {} ---@type Range2[]
  for _, r in
    ipairs(type(range[1]) == 'number' and { range } or range --[[@as Range[] ]])
  do
    local start_row, _, end_row, end_col = Range.unpack4(r)
    list[#list + 1] = { start_row, math.max(end_col > 0 and end_row + 1 or end_row, start_row + 1) }
  end
  table.sort(list, function(a, b)
    return a[1] < b[1]
  end)

  local rows = {} ---@type Range2[]
  for _, r in ipairs(list) do
    local prev = rows[#rows]
    if prev and r[1] <= prev[2] then
      prev[2] = math.max(prev[2], r[2])
    else
      rows[#rows + 1] = r
    end
  end
  return rows
end

---@param ranges Range6[] Empty for the entire source.
---@param rows Range2[]
---@return boolean
local function intercepts_rows(ranges, rows)
  local first_range, first_rows = ranges[1], rows[1]
  if not first_range then
    return true
  elseif
    not first_rows
    or first_range[1] >= rows[#rows][2]
    or ranges[#ranges][4] < first_rows[1]
  then
    return false -- Most regions of a large file.
  end
  for _, range in ipairs(ranges) do
    for _, r in ipairs(rows) do
      if Range.intercepts(range, r) then
        return true
      end
    end
  end
  return false
end

---@param rows Range2[]
---@param ranges Range[]
---@return boolean
local function contains_ranges(rows, ranges)
  if rows == all_rows then
    return true
  end
  local i = 1
  for _, range in ipairs(ranges) do
    while rows[i] and rows[i][2] <= range[1] do
      i = i + 1
    end
    if not rows[i] or not Range.contains(rows[i], range) then
      return false
    end
  end
  return true
end

---@param region vim.treesitter.LanguageTree.Region
---@param rows Range2[]
---@return boolean # Whether {rows} contain the entire region.
local function is_complete(region, rows)
  return rows == all_rows or #region.ranges > 0 and contains_ranges(rows, region.ranges)
end

--- Returns whether this LanguageTree is valid, i.e., |LanguageTree:trees()| reflects the latest
--- state of the source. If invalid, user should call |LanguageTree:parse()|.
---@param exclude_children boolean? whether to ignore the validity of children (default `false`)
---@param range Range|Range[]? range (or list of ranges, sorted by starting point in ascending order) to check for validity
---@return boolean
function LanguageTree:is_valid(exclude_children, range)
  local rows = to_rows(range == nil or range)
  -- TODO: Efficiently search for possibly intersecting regions using a binary search
  for _, region in ipairs(self._regions) do
    local valid = region.valid and (exclude_children or contains_ranges(region.scanned, rows))
    if not valid and intercepts_rows(region.ranges, rows) then
      return false
    end
  end

  if not exclude_children then
    for _, child in pairs(self._children) do
      if not child:is_valid(exclude_children, rows) then
        return false
      end
    end
  end

  return true
end

--- Returns a map of language to child tree.
--- @return table<string,vim.treesitter.LanguageTree>
function LanguageTree:children()
  return self._children
end

--- Returns the source content of the language tree (bufnr or string).
--- @return integer|string
function LanguageTree:source()
  return self._source
end

---@param region Range6[]
local function region_tostr(region)
  local first = region[1]
  if not first then
    return '[]'
  end
  local srow, scol = first[1], first[2]
  local erow, ecol = region[#region][4], region[#region][5]
  return string.format('[%d:%d-%d:%d]', srow, scol, erow, ecol)
end

--- Parses {region}, unless an overlapping parse does so first.
---
--- @private
--- @param region vim.treesitter.LanguageTree.Region
--- @param thread_state ParserThreadState
--- @async
function LanguageTree:_parse_region(region, thread_state)
  while not region.valid do
    -- An async parse first finishes the region in which another one was interrupted. Otherwise they
    -- could restart each other forever.
    local current = thread_state.yield_at and self._pending or region
    if self._pending ~= current then
      self._parser:reset()
      self._parser:set_included_ranges(current.ranges)
      self._pending = current
    end

    local start = hrtime()
    local timeout = thread_state.yield_at and math.max(thread_state.yield_at - start, 1)
    local tree, changes = self._parser:parse(current.tree, self._source, true, timeout)

    if tree then
      self._pending = nil
      local time = hrtime() - start
      self:_log({ region = region_tostr(current.ranges), changes = changes, time = time })
      self:_do_callback('changedtree', changes, tree)
      current.tree = tree
      current.valid = true
      -- Without a query, there is nothing to search.
      current.scanned = self._injection_query and no_rows or all_rows
      check_time(thread_state)
    else
      coroutine.yield(false)
    end
  end
end

--- Run an asynchronous parse, calling {on_parse} when complete.
---
--- @private
--- @param range boolean|Range|Range[]?
--- @param on_parse fun(err?: string, trees?: table<integer, TSTree>)
--- @return table<integer, TSTree>? trees the list of parsed trees, if parsing completed synchronously
function LanguageTree:_async_parse(range, on_parse)
  -- If we are already running an async parse, just queue the callback.
  local rows = to_rows(range)
  local key = ''
  for _, r in ipairs(rows) do
    key = ('%s%d-%d,'):format(key, r[1], r[2])
  end
  local callbacks = self._cb_queues[key]
  if callbacks then
    table.insert(callbacks, on_parse)
    return
  end
  callbacks = { on_parse }
  self._cb_queues[key] = callbacks

  ---@param err? string
  ---@param trees? table<integer, TSTree>
  local function finish(err, trees)
    -- Clear the state first, so that a failing callback does not block later parses of this range.
    self._cb_queues[key] = nil
    for _, cb in ipairs(callbacks) do
      cb(err, trees)
    end
    return trees
  end

  local source = self._source
  local ct = type(source) == 'number' and vim.b[source].changedtick or nil
  local total_parse_time = 0 ---@type number
  local redrawtime = vim.o.redrawtime * 1000000

  local thread_state = {} ---@type ParserThreadState

  ---@type fun(): boolean
  local parse = coroutine.wrap(self._parse)

  local function step()
    if type(source) == 'number' then
      if not vim.api.nvim_buf_is_valid(source) then
        return nil
      end

      -- If buffer was changed in the middle of parsing, reset parse state
      local buf = vim.b[source]
      if buf.changedtick ~= ct then
        ct = buf.changedtick
        total_parse_time = 0
        parse = coroutine.wrap(self._parse)
      end
    end

    local start = hrtime()
    thread_state.yield_at = not vim.g._ts_force_sync_parsing and start + default_parse_timeout_ns
      or nil
    local ok, finished = pcall(parse, self, rows, thread_state)
    if not ok then
      finish(tostring(finished))
      error(finished, 0)
    end
    total_parse_time = total_parse_time + hrtime() - start

    if finished then
      return finish(nil, self:trees())
    elseif total_parse_time > redrawtime then
      return finish('TIMEOUT')
    end
    vim.schedule(step)
  end

  return step()
end

--- Recursively parse all regions in the language tree using |treesitter-parsers|
--- for the corresponding languages and run injection queries on the parsed trees
--- to determine whether child trees should be created and parsed.
---
--- Any region with empty range (`{}`, typically only the root tree) is always parsed;
--- otherwise (typically injections) only if it intersects {range} (or if {range} is `true`).
---
--- @param range? boolean|Range|Range[]: Parse this range (or list of ranges, sorted by starting
---     point in ascending order) in the parser's source.
---     Set to `true` to run a complete parse of the source (Note: Can be slow!)
---     Set to `false|nil` to only parse regions with empty ranges (typically
---     only the root tree without injections).
--- @param on_parse fun(err?: string, trees?: table<integer, TSTree>)? Function invoked when parsing completes.
---     When omitted, parsing is synchronous and always returns the trees.
---     When provided and `vim.g._ts_force_sync_parsing` is not set, parsing will run
---     asynchronously. The first argument to the function is a string in case of a failure:
---     "TIMEOUT" if the parse timed out (determined by 'redrawtime'), else the error message (the
---     error is also raised). The second argument is the list of trees returned by the parse (upon
---     success), or `nil` upon failure.
---
---     If parsing was still able to finish synchronously (within 3ms), `parse()` returns the list
---     of trees. Otherwise, it returns `nil`.
--- @return table<integer, TSTree>?
--- @overload fun(self: vim.treesitter.LanguageTree, range?: boolean|Range|Range[]): table<integer, TSTree>
function LanguageTree:parse(range, on_parse)
  if on_parse then
    return self:_async_parse(range, on_parse)
  end
  -- Without a timeout, parsing never yields.
  ---@diagnostic disable-next-line: await-in-sync
  self:_parse(to_rows(range), {})
  return self:trees()
end

--- @private
--- @param rows Range2[]
--- @param thread_state ParserThreadState
--- @return true finished
--- @async
function LanguageTree:_parse(rows, thread_state)
  for _, region in ipairs(self._regions) do
    if not region.valid and intercepts_rows(region.ranges, rows) then
      self:_parse_region(region, thread_state)
    end
  end
  self:_update_injections(rows, thread_state)

  -- An overlapping parse can change the children.
  for _, child in ipairs(vim.tbl_values(self._children)) do
    child:_parse(rows, thread_state)
  end

  return true
end

--- Invokes the callback for each |LanguageTree| recursively.
---
--- Note: This includes the invoking tree's child trees as well.
---
---@param fn fun(tree: TSTree, ltree: vim.treesitter.LanguageTree)
function LanguageTree:for_each_tree(fn)
  self:_for_each_tree_in(all_rows, fn)
end

--- Like |LanguageTree:for_each_tree()|, but skips trees without text in {rows}.
---
---@param rows Range2[]
---@param fn fun(tree: TSTree, ltree: vim.treesitter.LanguageTree)
function LanguageTree:_for_each_tree_in(rows, fn)
  for _, region in ipairs(self._regions) do
    if region.tree and intercepts_rows(region.ranges, rows) then
      fn(region.tree, self)
    end
  end

  for _, child in pairs(self._children) do
    child:_for_each_tree_in(rows, fn)
  end
end

--- Adds a child language to this |LanguageTree|.
---
---@private
---@param lang string Language to add.
function LanguageTree:add_child(lang)
  local child = LanguageTree.new(self._source, lang, self._opts)

  -- Inherit recursive callbacks
  for nm, cb in pairs(self._callbacks_rec) do
    vim.list_extend(child._callbacks_rec[nm], cb)
  end

  child._parent = self
  child._regions = {}
  self._children[lang] = child
  self:_do_callback('child_added', child)
end

---Returns the parent tree. `nil` for the root tree.
---@return vim.treesitter.LanguageTree?
function LanguageTree:parent()
  return self._parent
end

--- Removes a child language from this |LanguageTree|.
---
---@private
---@param lang string Language to remove.
function LanguageTree:remove_child(lang)
  local child = self._children[lang]

  if child then
    self._children[lang] = nil
    child:destroy()
    self:_do_callback('child_removed', child)
  end
end

--- Destroys this |LanguageTree| and all its children.
---
--- Any cleanup logic should be performed here.
---
--- Note: This DOES NOT remove this tree from a parent. Instead,
--- `remove_child` must be called on the parent to remove it.
function LanguageTree:destroy()
  -- Cleanup here
  for _, child in pairs(self._children) do
    child:destroy()
  end
end

--- Sorts the ranges of {region} and merges overlapping ones, as required by
--- `TSParser:set_included_ranges()`. A combined injection of nested nodes has neither.
---@param region Range6[]
---@return Range6[]
local function normalize_region(region)
  local sorted, prev_end = true, 0
  for _, range in ipairs(region) do
    sorted = sorted and prev_end <= range[3]
    prev_end = range[6]
  end
  if sorted then
    return region
  end

  table.sort(region, function(a, b)
    return a[3] < b[3]
  end)
  local result = {} ---@type Range6[]
  for _, range in ipairs(region) do
    local prev = result[#result]
    if not prev or prev[6] <= range[3] then
      result[#result + 1] = range
    elseif prev[6] < range[6] then
      result[#result] = { prev[1], prev[2], prev[3], range[4], range[5], range[6] }
    end
  end
  return result
end

--- Checks if the tree of one region can be used for the other. The ranges must be the same, because
--- tree-sitter may keep nodes that are wrong in other ranges.
---@param region1 vim.treesitter.LanguageTree.Region
---@param region2 vim.treesitter.LanguageTree.Region
---@return boolean
local function is_same_region(region1, region2)
  if region1.parent ~= region2.parent or #region1.ranges ~= #region2.ranges then
    return false
  end
  for i, range in ipairs(region1.ranges) do
    local other = assert(region2.ranges[i])
    if range[3] ~= other[3] or range[6] ~= other[6] then
      return false
    end
  end
  return true
end

---Checks if an edit changed the text of a region, given its ranges after the edit.
---@param ranges Range6[]
---@param start_byte integer
---@param end_byte_new integer
---@return boolean
local function is_edited(ranges, start_byte, end_byte_new)
  for _, range in ipairs(ranges) do
    -- Include edits next to the region: text deleted from its end leaves no overlap.
    if range[3] <= end_byte_new and range[6] >= start_byte then
      return true
    end
  end
  return #ranges == 0
end

---@param region vim.treesitter.LanguageTree.Region?
---@return integer
local function region_start(region)
  local first = region and region.ranges[1]
  return first and first[3] or 0
end

---@param regions vim.treesitter.LanguageTree.Region[]
local function sort_regions(regions)
  for i = 2, #regions do
    if region_start(regions[i]) < region_start(regions[i - 1]) then
      table.sort(regions, function(a, b)
        return region_start(a) < region_start(b)
      end)
      return
    end
  end
end

--- Sets the included regions that should be parsed by this |LanguageTree|.
--- A region is a set of nodes and/or ranges that will be parsed in the same context.
---
--- For example, `{ { node1 }, { node2} }` contains two separate regions.
--- They will be parsed by the parser in two different contexts, thus resulting
--- in two separate trees.
---
--- On the other hand, `{ { node1, node2 } }` is a single region consisting of
--- two nodes. This will be parsed by the parser in a single context, thus resulting
--- in a single tree.
---
--- This allows for embedded languages to be parsed together across different
--- nodes, which is useful for templating languages like ERB and EJS.
---
---@private
---@param new_regions (Range4|Range6|TSNode)[][] List of regions this tree should manage and parse.
function LanguageTree:set_included_regions(new_regions)
  -- Transform the tables from 4 element long to 6 element long (with byte offset)
  for _, region in ipairs(new_regions) do
    for i, range in ipairs(region) do
      if type(range) == 'table' and #range == 4 then
        region[i] = Range.add_bytes(self._source, range --[[@as Range4]])
      elseif type(range) == 'userdata' then
        --- @diagnostic disable-next-line: missing-fields LuaLS varargs bug
        region[i] = { range:range(true) }
      end
    end
  end

  ---@cast new_regions Range6[][]

  local regions = {} ---@type vim.treesitter.LanguageTree.Region[]
  for i, ranges in ipairs(new_regions) do
    regions[i] = new_region(normalize_region(ranges))
  end
  self:_update_regions(regions)
end

--- Adds regions, and drops the outdated ones that are not among them.
---
---@private
---@param new_regions vim.treesitter.LanguageTree.Region[]
---@param outdated? table<vim.treesitter.LanguageTree.Region, true> Regions of the parent language
---whose injections are outdated (default: all).
function LanguageTree:_update_regions(new_regions, outdated)
  local new_by_start = {} ---@type table<integer, vim.treesitter.LanguageTree.Region[]>
  for _, region in ipairs(new_regions) do
    local start = region_start(region)
    new_by_start[start] = new_by_start[start] or {}
    table.insert(new_by_start[start], region)
  end

  --- Removes the new regions that are the same as {region}.
  ---@param region vim.treesitter.LanguageTree.Region
  ---@return vim.treesitter.LanguageTree.Region?
  local function take_new(region)
    local candidates = new_by_start[region_start(region)] or {}
    local same ---@type vim.treesitter.LanguageTree.Region?
    for i = #candidates, 1, -1 do
      if is_same_region(candidates[i], region) then
        same = table.remove(candidates, i)
      end
    end
    return same
  end

  local regions = {} ---@type vim.treesitter.LanguageTree.Region[]
  local dropped = {} ---@type table<vim.treesitter.LanguageTree.Region, true>
  for _, region in ipairs(self._regions) do
    local same = take_new(region)
    if same or outdated and not outdated[region.parent] then
      region.ranges = same and same.ranges or region.ranges
      regions[#regions + 1] = region
    else
      self:_drop_tree(region)
      dropped[region] = true
    end
  end
  for _, region in ipairs(new_regions) do
    if take_new(region) then
      regions[#regions + 1] = region
    end
  end
  sort_regions(regions)
  self._regions = regions

  if next(dropped) then
    self:_update_children({}, dropped)
  end
end

--- Adds injections, and drops the outdated ones that are not among them.
---
---@private
---@param injections table<string, vim.treesitter.LanguageTree.Region[]>
---@param outdated table<vim.treesitter.LanguageTree.Region, true> See `_update_regions()`.
function LanguageTree:_update_children(injections, outdated)
  for lang in pairs(injections) do
    -- Child language trees should just be ignored if not found, since
    -- they can depend on the text of a node. Intermediate strings
    -- would cause errors for unknown parsers.
    if not self._children[lang] and pcall(language.add, lang) then
      self:add_child(lang)
    end
  end

  for lang, child in pairs(self._children) do
    child:_update_regions(injections[lang] or {}, outdated)
    if #child._regions == 0 then
      self:remove_child(lang)
    end
  end
end

---Gets the set of included regions managed by this LanguageTree. This can be different from the
---regions set by injection query, because a partial |LanguageTree:parse()| only searches the
---requested range for injections.
---Each list represents a range in the form of
---{ {start_row}, {start_col}, {start_bytes}, {end_row}, {end_col}, {end_bytes} }.
---@return table<integer, Range6[]>
function LanguageTree:included_regions()
  local regions = {} ---@type Range6[][]
  for i, region in ipairs(self._regions) do
    regions[i] = region.ranges
  end
  return regions
end

---@param node TSNode
---@param source string|integer
---@param metadata vim.treesitter.query.TSMetadata?
---@param include_children boolean
---@return Range6[]
local function get_node_ranges(node, source, metadata, include_children)
  local range = vim.treesitter.get_range(node, source, metadata)
  local child_count = node:named_child_count()

  if include_children or child_count == 0 then
    return { range }
  end

  local ranges = {} ---@type Range6[]

  local srow, scol, sbyte, erow, ecol, ebyte = Range.unpack6(range)

  -- We are excluding children so we need to mask out their ranges
  for i = 0, child_count - 1 do
    local child = assert(node:named_child(i))
    local c_srow, c_scol, c_sbyte, c_erow, c_ecol, c_ebyte = child:range(true)
    if c_srow > srow or c_scol > scol then
      ranges[#ranges + 1] = { srow, scol, sbyte, c_srow, c_scol, c_sbyte }
    end
    srow = c_erow
    scol = c_ecol
    sbyte = c_ebyte
  end

  if erow > srow or ecol > scol then
    ranges[#ranges + 1] = Range.add_bytes(source, { srow, scol, sbyte, erow, ecol, ebyte })
  end

  return ranges
end

-- TODO(clason): replace by refactored `ts.has_parser` API (without side effects)
--- The result of this function is cached to prevent nvim_get_runtime_file from being
--- called too often
--- @param lang string parser name
--- @return boolean # true if parser for {lang} exists on rtp
local has_parser = vim.func._memoize(1, function(lang)
  return vim._ts_has_language(lang)
    or #vim.api.nvim_get_runtime_file('parser/' .. lang .. '.*', false) > 0
end)

--- Return parser name for language (if exists) or filetype (if registered and exists).
---
---@param alias string language or filetype name
---@return string? # resolved parser name
local function resolve_lang(alias)
  -- normalize: treesitter language names are always lower case and use underscores
  -- Language name (from `get_text_node`) may end with "\n".
  alias = alias and alias:gsub('%s+', ''):lower():gsub('%-', '_')

  -- validate that `alias` is a legal language
  if not (alias and alias:match('[%w_]+') == alias) then
    return
  end

  if has_parser(alias) then
    return alias
  end

  local lang = vim.treesitter.language.get_lang(alias)
  if lang and has_parser(lang) then
    return lang
  end
end

---@private
--- Extract injections according to:
--- https://tree-sitter.github.io/tree-sitter/3-syntax-highlighting.html#language-injection
---@param captures string[]
---@param match table<integer,TSNode[]>
---@param metadata vim.treesitter.query.TSMetadata
---@return string?, boolean, Range6[]
function LanguageTree:_get_injection(captures, match, metadata)
  local ranges = {} ---@type Range6[]
  local combined = metadata['injection.combined'] ~= nil
  local injection_lang = metadata['injection.language'] --[[@as string?]]
  local lang = metadata['injection.self'] ~= nil and self:lang()
    or metadata['injection.parent'] ~= nil and assert(
      self._parent,
      'injection.parent requires a parent language tree'
    ):lang()
    or (injection_lang and resolve_lang(injection_lang))
  local include_children = metadata['injection.include-children'] ~= nil

  for id, nodes in pairs(match) do
    for _, node in ipairs(nodes) do
      local name = captures[id]
      -- Lang should override any other language tag
      if name == 'injection.language' then
        local text = vim.treesitter.get_node_text(node, self._source, { metadata = metadata[id] })
        lang = resolve_lang(text)
      elseif name == 'injection.filename' then
        local text = vim.treesitter.get_node_text(node, self._source, { metadata = metadata[id] })
        local ft = vim.filetype.match({ filename = text })
        lang = ft and resolve_lang(ft)
      elseif name == 'injection.content' then
        for _, range in ipairs(get_node_ranges(node, self._source, metadata[id], include_children)) do
          ranges[#ranges + 1] = range
        end
      end
    end
  end

  return lang, combined, ranges
end

--- Searches {region} for injections, and adds them to {result} by language.
---
--- This is where most of the injection processing occurs.
---
--- @private
--- @param region vim.treesitter.LanguageTree.Region
--- @param root TSNode
--- @param injection_query vim.treesitter.Query
--- @param rows Range2[]
--- @param thread_state ParserThreadState
--- @param result table<string, vim.treesitter.LanguageTree.Region[]>
--- @async
function LanguageTree:_get_injections(region, root, injection_query, rows, thread_state, result)
  local combined_regions = {} ---@type table<string, vim.treesitter.LanguageTree.Region>

  for _, r in ipairs(rows) do
    for pattern, match, metadata in injection_query:iter_matches(root, self._source, r[1], r[2]) do
      local lang, combined, ranges = self:_get_injection(injection_query.captures, match, metadata)
      ranges = normalize_region(ranges)
      if #region.ranges > 0 then
        ranges = Range.clip(ranges, region.ranges)
      end
      if not lang then
        self:_log('match from injection query failed for pattern', pattern)
      elseif #ranges > 0 then
        -- All matches of a combined pattern are parsed as the same "source".
        local key = pattern .. ' ' .. lang
        if combined_regions[key] then
          vim.list_extend(combined_regions[key].ranges, ranges)
        else
          local injection = new_region(ranges, region)
          result[lang] = result[lang] or {}
          table.insert(result[lang], injection)
          combined_regions[key] = combined and injection or nil
        end
      end

      check_time(thread_state)
    end
  end

  for _, combined_region in pairs(combined_regions) do
    combined_region.ranges = normalize_region(combined_region.ranges)
  end
end

--- Searches the regions in {rows} for injections, and updates the children.
---
--- @private
--- @param rows Range2[]
--- @param thread_state ParserThreadState
--- @async
function LanguageTree:_update_injections(rows, thread_state)
  local searched = {} ---@type vim.treesitter.LanguageTree.Region[]
  local found = {} ---@type table<string, vim.treesitter.LanguageTree.Region[]>
  for _, region in ipairs(self._regions) do
    if
      region.valid
      and not contains_ranges(region.scanned, rows)
      and intercepts_rows(region.ranges, rows)
    then
      -- An async parse can lose the tree while it is paused.
      local root = assert(region.tree):root()
      local injection_query = assert(self._injection_query)
      local is_first = #region.scanned == 0
      if self._combined_query and not (is_first and is_complete(region, rows)) then
        if is_first then
          self:_get_injections(region, root, self._combined_query, all_rows, thread_state, found)
        end
        injection_query = assert(self._separate_query)
      end
      self:_get_injections(region, root, injection_query, rows, thread_state, found)
      searched[#searched + 1] = region
    end
  end

  -- Do not yield before the children match the injections.
  local outdated = {} ---@type table<vim.treesitter.LanguageTree.Region, true>
  for _, region in ipairs(searched) do
    if #region.scanned == 0 then
      outdated[region] = true
    end
    region.scanned = is_complete(region, rows) and all_rows
      or to_rows(vim.list_extend(vim.list_slice(region.scanned), rows))
  end
  if next(outdated) or next(found) then
    self:_update_children(found, outdated)
  end
  -- Do not yield without any work: the highlighter would never see a large valid tree as parsed.
  if #searched > 0 then
    check_time(thread_state)
  end
end

---@private
---@param region vim.treesitter.LanguageTree.Region
function LanguageTree:_drop_tree(region)
  if region.tree then
    local ranges = #region.ranges > 0 and region.ranges or region.tree:included_ranges(true)
    self:_do_callback('changedtree', ranges, region.tree)
    region.tree = nil
    region.valid = false
  end
end

---@private
---@param cb_name TSCallbackName
function LanguageTree:_do_callback(cb_name, ...)
  for _, cb in ipairs(self._callbacks[cb_name]) do
    cb(...)
  end
  for _, cb in ipairs(self._callbacks_rec[cb_name]) do
    cb(...)
  end
end

---@package
---@param start_byte integer
---@param end_byte_old integer
---@param end_byte_new integer
---@param start_row integer
---@param start_col integer
---@param end_row_old integer
---@param end_col_old integer
---@param end_row_new integer
---@param end_col_new integer
function LanguageTree:_edit(
  start_byte,
  end_byte_old,
  end_byte_new,
  start_row,
  start_col,
  end_row_old,
  end_col_old,
  end_row_new,
  end_col_new
)
  self._pending = nil

  for i, region in ipairs(self._regions) do
    if region.tree then
      region.tree = region.tree:edit(
        start_byte,
        end_byte_old,
        end_byte_new,
        start_row,
        start_col,
        end_row_old,
        end_col_old,
        end_row_new,
        end_col_new
      )
      if #region.ranges > 0 then
        region.ranges = region.tree:included_ranges(true)
      end
    elseif region.parent then
      -- Without a tree, the ranges are not edited, so this injection must be found again.
      region.parent.scanned = no_rows
    end
    if region.valid and is_edited(region.ranges, start_byte, end_byte_new) then
      region.valid = false
      self:_log('invalidating region', i, region_tostr(region.ranges))
    end
    if end_row_new ~= end_row_old and region.scanned ~= all_rows then
      region.scanned = no_rows
    end
  end

  for _, child in pairs(self._children) do
    child:_edit(
      start_byte,
      end_byte_old,
      end_byte_new,
      start_row,
      start_col,
      end_row_old,
      end_col_old,
      end_row_new,
      end_col_new
    )
  end
end

---@param buf integer
---@param changed_tick integer
---@param start_row integer
---@param start_col integer
---@param start_byte integer
---@param old_row integer
---@param old_col integer
---@param old_byte integer
---@param new_row integer
---@param new_col integer
---@param new_byte integer
function LanguageTree:_on_bytes(
  buf,
  changed_tick,
  start_row,
  start_col,
  start_byte,
  old_row,
  old_col,
  old_byte,
  new_row,
  new_col,
  new_byte
)
  local old_end_col = old_col + ((old_row == 0) and start_col or 0)
  local new_end_col = new_col + ((new_row == 0) and start_col or 0)

  self:_log(
    'on_bytes',
    buf,
    changed_tick,
    start_row,
    start_col,
    start_byte,
    old_row,
    old_col,
    old_byte,
    new_row,
    new_col,
    new_byte
  )

  -- Edit trees together BEFORE emitting a bytes callback.
  self:_edit(
    start_byte,
    start_byte + old_byte,
    start_byte + new_byte,
    start_row,
    start_col,
    start_row + old_row,
    old_end_col,
    start_row + new_row,
    new_end_col
  )

  self:_do_callback(
    'bytes',
    buf,
    changed_tick,
    start_row,
    start_col,
    start_byte,
    old_row,
    old_col,
    old_byte,
    new_row,
    new_col,
    new_byte
  )
end

function LanguageTree:_on_reload()
  self:invalidate(true)
end

--- @param ... integer
function LanguageTree:_on_detach(...)
  self:invalidate(true)
  self:_do_callback('detach', ...)
  if self._logger and self._logfile then
    self._logger('nvim', 'detaching')
    self._logger = nil
    self._logfile:close()
  end
end

--- Registers callbacks for the [LanguageTree].
---@param cbs table<TSCallbackNameOn,function> An [nvim_buf_attach()]-like table argument with the following handlers:
---           - `on_bytes` : see [nvim_buf_attach()].
---           - `on_changedtree` : a callback that will be called every time the tree has syntactical changes.
---              It will be passed two arguments: a table of the ranges (as node ranges) that
---              changed and the changed tree.
---           - `on_child_added` : emitted when a child is added to the tree.
---           - `on_child_removed` : emitted when a child is removed from the tree.
---           - `on_detach` : emitted when the buffer is detached, see [nvim_buf_detach_event].
---              Takes one argument, the number of the buffer.
--- @param recursive? boolean Apply callbacks recursively for all children. Any new children will
---                           also inherit the callbacks.
--- @return fun() # Unregisters the callbacks (from all children, if `recursive`).
function LanguageTree:register_cbs(cbs, recursive)
  local callbacks = recursive and self._callbacks_rec or self._callbacks

  for name, cbname in pairs(TSCallbackNames) do
    if cbs[name] then
      table.insert(callbacks[cbname], cbs[name])
    end
  end

  if recursive then
    for _, child in pairs(self._children) do
      child:register_cbs(cbs, true)
    end
  end

  return function()
    self:_unregister_cbs(cbs, recursive)
  end
end

---@param cbs table<TSCallbackNameOn,function>
---@param recursive? boolean
function LanguageTree:_unregister_cbs(cbs, recursive)
  local callbacks = recursive and self._callbacks_rec or self._callbacks
  for name, cbname in pairs(TSCallbackNames) do
    if cbs[name] then
      -- New list: `_do_callback()` may be iterating the old one.
      callbacks[cbname] = vim.tbl_filter(function(cb)
        return cb ~= cbs[name]
      end, callbacks[cbname])
    end
  end

  if recursive then
    for _, child in pairs(self._children) do
      child:_unregister_cbs(cbs, true)
    end
  end
end

---@param tree TSTree
---@param range Range
---@return boolean
local function tree_contains(tree, range)
  local tree_ranges = tree:included_ranges(false)

  for _, tree_range in ipairs(tree_ranges) do
    if Range.contains(tree_range, range) then
      return true
    end
  end

  return false
end

--- Determines whether {range} is contained in the |LanguageTree|.
---
---@param range Range4
---@return boolean
function LanguageTree:contains(range)
  return self:tree_for_range(range) ~= nil
end

--- @class vim.treesitter.LanguageTree.tree_for_range.Opts
--- @inlinedoc
---
--- Ignore injected languages
--- (default: `true`)
--- @field ignore_injections? boolean

--- Gets the tree that contains {range}.
---
---@param range Range4
---@param opts? vim.treesitter.LanguageTree.tree_for_range.Opts
---@return TSTree?
function LanguageTree:tree_for_range(range, opts)
  opts = opts or {}
  local ignore = vim.nonnil(opts.ignore_injections, true)

  if not ignore then
    for _, child in pairs(self._children) do
      local tree = child:tree_for_range(range, opts)
      if tree then
        return tree
      end
    end
  end

  for _, region in ipairs(self._regions) do
    if region.tree and tree_contains(region.tree, range) then
      return region.tree
    end
  end

  return nil
end

--- Gets the smallest node that contains {range}.
---
---@param range Range4
---@param opts? vim.treesitter.LanguageTree.tree_for_range.Opts
---@return TSNode?
function LanguageTree:node_for_range(range, opts)
  local tree = self:tree_for_range(range, opts)
  if tree then
    return tree:root():descendant_for_range(unpack(range))
  end
end

--- Gets the smallest named node that contains {range}.
---
---@param range Range4
---@param opts? vim.treesitter.LanguageTree.tree_for_range.Opts
---@return TSNode?
function LanguageTree:named_node_for_range(range, opts)
  local tree = self:tree_for_range(range, opts)
  if tree then
    return tree:root():named_descendant_for_range(unpack(range))
  end
end

--- Gets the appropriate language that contains {range}.
---
---@param range Range4
---@return vim.treesitter.LanguageTree tree Managing {range}
function LanguageTree:language_for_range(range)
  for _, child in pairs(self._children) do
    if child:contains(range) then
      return child:language_for_range(range)
    end
  end

  return self
end

return LanguageTree
