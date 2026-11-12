--- @brief
---<pre>help
---:DiffTool {left} {right}                                           *:DiffTool*
---Compares two directories or files.
---Supports directory diffing, rename detection, and highlights changes
---in quickfix list. Replaces the built-in `nvim -d` diff mode with this interface.
---</pre>
---
--- The plugin is not loaded by default; use `:packadd` to activate it:
--- ```
--- :packadd nvim.difftool
--- ```
---
--- Example `git difftool -d` integration using `nvim -d` replacement:
---
--- ```ini
--- [difftool "nvim_difftool"]
---   cmd = nvim -c \"packadd nvim.difftool\" -d \"$LOCAL\" \"$REMOTE\"
--- [diff]
---   tool = nvim_difftool
--- ```

local highlight_groups = {
  A = 'Added',
  D = 'Removed',
  M = 'Changed',
  R = 'Changed',
}

local layout = {
  group = nil, --- @type integer?
  left_win = nil, --- @type integer?
  right_win = nil, --- @type integer?
  unified = false, --- @type boolean
}

local util = require('vim._core.util')
local diff_scheme = 'difftool://'

--- @param path string
--- @return string
local function read_file(path)
  local ok, content = pcall(vim.fn.readblob, path)
  return ok and content --[[@as string]] or ''
end

--- @param left string
--- @param right string
--- @return integer added
--- @return integer deleted
local function count_lines(left, right)
  local a, b = read_file(left), read_file(right)
  if a:find('\0', 1, true) or b:find('\0', 1, true) then
    return 0, 0
  end
  local added, deleted = 0, 0
  vim.text.diff(a, b, {
    on_hunk = function(_, count_a, _, count_b)
      deleted, added = deleted + count_a, added + count_b
    end,
  })
  return added, deleted
end

--- @param bufnr integer
local function highlight_qf(bufnr)
  local hl_id = vim.api.nvim_create_namespace('nvim.difftool.hl')
  vim.api.nvim_buf_clear_namespace(bufnr, hl_id, 0, -1)
  for i, line in ipairs(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)) do
    local hl_group = highlight_groups[line:match('^(%a) ')]
    if hl_group then
      vim.hl.range(bufnr, hl_id, hl_group, { i - 1, 0 }, { i - 1, 1 })
    end
    -- `+N`/`-N` stats follow the path
    local stats = line:match('( %+%d+ +%-%d+)$') or line:match('( [%+%-]%d+)$')
    if stats then
      local col = #line - #stats
      for _, stat in ipairs({ { '%+%d+', 'Added' }, { '%-%d+', 'Removed' } }) do
        local s, e = stats:find(stat[1])
        if s and e then
          vim.hl.range(bufnr, hl_id, stat[2], { i - 1, col + s - 1 }, { i - 1, col + e })
        end
      end
    end
  end
end

--- Clean up the layout state, autocmds and quickfix list
--- @param with_qf boolean whether the layout included a quickfix window
local function cleanup_layout(with_qf)
  if layout.group then
    vim.api.nvim_del_augroup_by_id(layout.group)
    layout.group = nil
  end
  layout.left_win = nil
  layout.right_win = nil

  if with_qf then
    vim.fn.setqflist({})
    if not layout.unified then
      vim.cmd.cclose()
    end
  end
end

--- Set up a consistent layout with two diff windows
--- @param with_qf boolean whether to open the quickfix window
local function setup_layout(with_qf)
  local left_valid = layout.left_win and vim.api.nvim_win_is_valid(layout.left_win)
  local right_valid = layout.right_win and vim.api.nvim_win_is_valid(layout.right_win)

  if right_valid and (layout.unified or left_valid) then
    return false
  end

  vim.cmd.only({ mods = { silent = true } })
  if vim.bo.buftype == 'quickfix' then
    vim.cmd.enew()
  end
  if layout.unified then
    layout.right_win = vim.api.nvim_get_current_win()
  else
    layout.left_win = vim.api.nvim_get_current_win()
    vim.cmd('rightbelow vsplit')
    layout.right_win = vim.api.nvim_get_current_win()
  end

  if with_qf then
    vim.cmd('botright copen')
  end
  vim.api.nvim_set_current_win(layout.right_win)

  if with_qf and layout.unified then
    -- The diff window is the last one besides quickfix, so close quickfix before `:quit` checks
    vim.api.nvim_create_autocmd('QuitPre', {
      group = layout.group,
      callback = function()
        if vim.api.nvim_get_current_win() == layout.right_win then
          vim.cmd.cclose()
        end
      end,
    })
  end

  -- When one of the windows is closed, clean up the layout
  if layout.left_win then
    vim.api.nvim_create_autocmd('WinClosed', {
      group = layout.group,
      pattern = tostring(layout.left_win),
      callback = function()
        cleanup_layout(with_qf)
      end,
    })
  end
  vim.api.nvim_create_autocmd('WinClosed', {
    group = layout.group,
    pattern = tostring(layout.right_win),
    callback = function()
      cleanup_layout(with_qf)
    end,
  })
end

--- @param bufnr integer
--- @param left_file string
--- @param right_file string
local function populate_unified(bufnr, left_file, right_file)
  local left, right = read_file(left_file), read_file(right_file)
  local lines = { '--- ' .. left_file, '+++ ' .. right_file }
  if left:find('\0', 1, true) or right:find('\0', 1, true) then
    lines[#lines + 1] = 'Binary files differ'
  else
    local diff = vim.text.diff(left, right, { ctxlen = 3 })
    --- @cast diff string
    vim.list_extend(lines, vim.split(diff, '\n', { trimempty = true }))
  end
  vim.bo[bufnr].modifiable = true -- a reload from 'unload' restores 'nomodifiable'
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  vim.bo[bufnr].filetype = 'diff'
  vim.bo[bufnr].modifiable = false
  vim.bo[bufnr].readonly = true
  vim.bo[bufnr].bufhidden = 'unload'
end

--- Diff two files
--- @param left_file string
--- @param right_file string
--- @param with_qf boolean? whether to open the quickfix window
local function diff_files(left_file, right_file, with_qf)
  setup_layout(with_qf or false)

  if layout.unified then
    vim.cmd('diffoff!')
    local buf = vim.api.nvim_create_buf(false, true)
    populate_unified(buf, left_file, right_file)
    vim.api.nvim_win_set_buf(assert(layout.right_win), buf)
    return
  end

  util.edit_in(assert(layout.left_win), left_file)
  util.edit_in(assert(layout.right_win), right_file)

  vim.cmd('diffoff!')
  vim.api.nvim_win_call(assert(layout.left_win), vim.cmd.diffthis)
  vim.api.nvim_win_call(assert(layout.right_win), vim.cmd.diffthis)
end

--- Diff two directories using external `diff` command
--- @param left_dir string
--- @param right_dir string
--- @param opt difftool.opt
--- @return table[] list of quickfix entries
local function diff_dirs_diffr(left_dir, right_dir, opt)
  local args = { 'diff', '-qrN' }
  for _, pattern in ipairs(opt.ignore) do
    table.insert(args, '-x')
    table.insert(args, pattern)
  end
  table.insert(args, left_dir)
  table.insert(args, right_dir)

  -- Force English locale so that we can rely on the output format
  local result = vim.system(args, { text = true, env = { LC_ALL = 'C' } }):wait()
  local lines = vim.split(result.stdout or '', '\n', { trimempty = true })
  local qf_entries = {}

  for _, line in ipairs(lines) do
    local modified_left, modified_right = line:match("^Files '?(.-)'? and '?(.-)'? differ$")
    if modified_left and modified_right then
      local left_exists = vim.fn.filereadable(modified_left) == 1
      local right_exists = vim.fn.filereadable(modified_right) == 1
      local status = '?'
      if left_exists and right_exists then
        status = 'M'
      elseif left_exists then
        status = 'D'
      elseif right_exists then
        status = 'A'
      end
      local left = vim.fn.resolve(vim.fs.abspath(modified_left))
      local right = vim.fn.resolve(vim.fs.abspath(modified_right))
      table.insert(qf_entries, {
        filename = right,
        text = status,
        user_data = {
          diff = true,
          rel = vim.fs.relpath(left_dir, modified_left),
          left = left,
          right = right,
        },
      })
    end
  end

  return qf_entries
end

--- Diff two directories using built-in Lua implementation
--- @param left_dir string
--- @param right_dir string
--- @param opt difftool.opt
--- @return table[] list of quickfix entries
local function diff_dirs_builtin(left_dir, right_dir, opt)
  --- @type vim.regex[]
  local ignore_patterns = {}
  for _, pat in ipairs(opt.ignore) do
    table.insert(ignore_patterns, vim.regex(vim.o.ignorecase and (pat .. '\\c') or pat))
  end

  --- @param rel_path string
  --- @return boolean
  local function is_ignored(rel_path)
    for _, pat in ipairs(ignore_patterns) do
      if pat:match_str(rel_path) then
        return true
      end
    end
    return false
  end

  --- @param file1 string
  --- @param file2 string
  --- @param chunk_size integer
  --- @param chunk_cache table<string, any>
  --- @return number similarity ratio (0 to 1)
  local function calculate_similarity(file1, file2, chunk_size, chunk_cache)
    -- Get or read chunk for file1
    local chunk1 = chunk_cache[file1]
    if not chunk1 then
      chunk1 = util.read_chunk(file1, chunk_size)
      chunk_cache[file1] = chunk1
    end

    -- Get or read chunk for file2
    local chunk2 = chunk_cache[file2]
    if not chunk2 then
      chunk2 = util.read_chunk(file2, chunk_size)
      chunk_cache[file2] = chunk2
    end

    if not chunk1 or not chunk2 then
      return 0
    end
    if chunk1 == chunk2 then
      return 1
    end
    local matches = 0
    local len = math.min(#chunk1, #chunk2)
    for i = 1, len do
      matches = matches + (chunk1:byte(i) == chunk2:byte(i) and 1 or 0)
    end
    return matches / len
  end

  --- @param file1 string
  --- @param file2 string
  --- @return boolean
  local function files_equal(file1, file2)
    if vim.fn.getfsize(file1) ~= vim.fn.getfsize(file2) then
      return false
    end
    return read_file(file1) == read_file(file2)
  end

  -- Create a map of all relative paths

  --- @type table<string, {left: string?, right: string?}>
  local all_paths = {}
  --- @type table<string, string>
  local left_only = {}
  --- @type table<string, string>
  local right_only = {}

  --- @param dir_path string
  --- @param is_left boolean
  local function process_files_in_directory(dir_path, is_left)
    local results = vim.fs.dir(dir_path, {
      depth = vim._maxint,
      skip = function(dir_rel)
        return not is_ignored(dir_rel)
      end,
    })

    for rel_path, ftype in results do
      if ftype ~= 'directory' and not is_ignored(rel_path) then
        local full_path = vim.fn.resolve(vim.fs.joinpath(dir_path, rel_path))
        local stat = vim.uv.fs_stat(full_path)
        if stat and stat.type == 'file' then
          all_paths[rel_path] = all_paths[rel_path] or { left = nil, right = nil }

          if is_left then
            all_paths[rel_path].left = full_path
            if not all_paths[rel_path].right then
              left_only[rel_path] = full_path
            end
          else
            all_paths[rel_path].right = full_path
            if not all_paths[rel_path].left then
              right_only[rel_path] = full_path
            end
          end
        end
      end
    end
  end

  -- Process both directories
  process_files_in_directory(left_dir, true)
  process_files_in_directory(right_dir, false)

  --- @type table<string, string>
  local renamed = {}
  --- @type table<string, string>
  local chunk_cache = {}

  -- Detect possible renames
  if opt.rename.detect then
    for left_rel, left_path in pairs(left_only) do
      ---@type {similarity: number, path: string?, rel: string?}
      local best_match = { similarity = opt.rename.similarity, path = nil }

      for right_rel, right_path in pairs(right_only) do
        local similarity =
          calculate_similarity(left_path, right_path, opt.rename.chunk_size, chunk_cache)

        if similarity > best_match.similarity then
          best_match = {
            similarity = similarity,
            path = right_path,
            rel = right_rel,
          }
        end
      end

      if best_match.path and best_match.rel then
        renamed[left_rel] = best_match.rel
        all_paths[left_rel].right = best_match.path
        all_paths[best_match.rel] = nil
        left_only[left_rel] = nil
        right_only[best_match.rel] = nil
      end
    end
  end

  local qf_entries = {}

  -- Convert to quickfix entries
  for rel_path, files in pairs(all_paths) do
    local status = nil
    if files.left and files.right then
      if not files_equal(files.left, files.right) then
        status = renamed[rel_path] and 'R' or 'M'
      end
    elseif files.left then
      status = 'D'
      files.right = vim.fs.joinpath(right_dir, rel_path)
    elseif files.right then
      status = 'A'
      files.left = vim.fs.joinpath(left_dir, rel_path)
    end

    if status then
      table.insert(qf_entries, {
        filename = files.right,
        text = status,
        user_data = {
          diff = true,
          rel = rel_path,
          left = files.left,
          right = files.right,
        },
      })
    end
  end

  return qf_entries
end

--- Diff two directories
--- @param left_dir string
--- @param right_dir string
--- @param opt difftool.opt
local function diff_dirs(left_dir, right_dir, opt)
  local method = opt.method
  if method == 'auto' then
    if not opt.rename.detect and vim.fn.executable('diff') == 1 then
      method = 'diffr'
    else
      method = 'builtin'
    end
  end

  --- @type table[]
  local qf_entries
  if method == 'diffr' then
    qf_entries = diff_dirs_diffr(left_dir, right_dir, opt)
  elseif method == 'builtin' then
    qf_entries = diff_dirs_builtin(left_dir, right_dir, opt)
  else
    vim.notify('Unknown diff method: ' .. method, vim.log.levels.ERROR)
    return
  end

  -- Early exit if no differences found
  if #qf_entries == 0 then
    vim.notify('No differences found', vim.log.levels.INFO)
    return
  end

  -- Sort entries by filename for consistency
  table.sort(qf_entries, function(a, b)
    return a.user_data.rel < b.user_data.rel
  end)

  -- Fill per-file stats
  local width, added_width = 0, 0
  for _, entry in ipairs(qf_entries) do
    local ud = entry.user_data
    ud.added, ud.deleted = count_lines(ud.left, ud.right)
    width = math.max(width, vim.fn.strdisplaywidth(ud.rel))
    if ud.added > 0 then
      added_width = math.max(added_width, #('+' .. ud.added))
    end
    if layout.unified then
      entry.filename = diff_scheme .. ud.rel
    end
  end

  local hl_pending = false
  vim.fn.setqflist({}, 'r', {
    nr = '$',
    title = 'DiffTool',
    items = qf_entries,
    ---@param info {id: integer, winid: integer, start_idx: integer, end_idx: integer}
    quickfixtextfunc = function(info)
      local items = assert(vim.fn.getqflist({ id = info.id, items = 1 }).items)
      local out = {}
      for item = info.start_idx, info.end_idx do
        local entry = assert(items[item])
        local ud = entry.user_data
        local stats = {}
        if ud.added > 0 then
          stats[#stats + 1] = '+' .. ud.added
        end
        if ud.deleted > 0 then
          if added_width > 0 then
            local added = stats[1] or ''
            stats[1] = added .. string.rep(' ', added_width - #added)
          end
          stats[#stats + 1] = '-' .. ud.deleted
        end
        local pad = #stats > 0 and string.rep(' ', width - vim.fn.strdisplaywidth(ud.rel) + 1) or ''
        table.insert(out, ('%s %s%s%s'):format(entry.text, ud.rel, pad, table.concat(stats, ' ')))
      end

      -- refresh highlights when quickfix entries are displayed
      if info.winid > 0 and not hl_pending then
        hl_pending = true
        local bufnr = vim.api.nvim_win_get_buf(info.winid)
        vim.schedule(function()
          hl_pending = false
          if vim.api.nvim_buf_is_valid(bufnr) then
            highlight_qf(bufnr)
          end
        end)
      end

      return out
    end,
  })

  setup_layout(true)
  vim.cmd.cfirst()
end

local M = {}

--- @class difftool.opt
--- @inlinedoc
---
--- Diff method to use
--- (default: `auto`)
--- @field method 'auto'|'builtin'|'diffr'
---
--- Window layout: `split` shows both files, `unified` shows a read-only unified diff
--- (default: `'split'`)
--- @field layout 'split'|'unified'
---
--- List of file patterns to ignore (for example: `'.git', '*.log'`)
--- (default: `{}`)
--- @field ignore string[]
---
--- Rename detection options (supported only by `builtin` method)
--- @field rename table Controls rename detection
---
---   - {rename.detect} (`boolean`, default: `false`) Whether to detect renames
---   - {rename.similarity} (`number`, default: `0.5`) Minimum similarity for rename detection (0 to 1)
---   - {rename.chunk_size} (`number`, default: `4096`) Maximum chunk size to read from files for similarity calculation

--- Diff two files or directories
--- @param left string
--- @param right string
--- @param opt? difftool.opt
function M.open(left, right, opt)
  if not left or not right then
    vim.notify('Both arguments are required', vim.log.levels.ERROR)
    return
  end

  local config = vim.tbl_deep_extend('force', {
    method = 'auto',
    layout = 'split',
    ignore = {},
    rename = {
      detect = false,
      similarity = 0.5,
      chunk_size = 4096,
    },
  }, opt or {})

  layout.group = vim.api.nvim_create_augroup('nvim.difftool.events', { clear = true })
  layout.unified = config.layout == 'unified'
  layout.left_win, layout.right_win = nil, nil

  --- @param bufnr? integer
  local function get_diff_entry(bufnr)
    local idx = vim.fn.getqflist({ idx = 0 }).idx
    if idx == 0 then
      return false
    end

    local entry = assert(vim.fn.getqflist({ idx = idx, items = 1 }).items)[1]
    if
      not entry
      or not entry.user_data
      or not entry.user_data.diff
      or (bufnr and entry.bufnr ~= bufnr)
    then
      return nil
    end

    return entry
  end

  -- Delete stale diff buffers, so that reopening shows the current diff
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.startswith(vim.api.nvim_buf_get_name(buf), diff_scheme) then
      vim.api.nvim_buf_delete(buf, { force = true })
    end
  end

  vim.api.nvim_create_autocmd('BufReadCmd', {
    group = layout.group,
    pattern = diff_scheme .. '*',
    callback = function(ev)
      local entry = get_diff_entry(ev.buf)
      if entry then
        populate_unified(ev.buf, entry.user_data.left, entry.user_data.right)
      end
    end,
  })

  vim.api.nvim_create_autocmd('BufWinEnter', {
    group = layout.group,
    pattern = '*',
    callback = function(ev)
      local entry = get_diff_entry(ev.buf)
      if not entry or layout.unified then
        return
      end

      vim.w.lazyredraw = true
      vim.schedule(function()
        diff_files(entry.user_data.left, entry.user_data.right)
        vim.w.lazyredraw = false
      end)
    end,
  })

  left = vim.fs.normalize(left)
  right = vim.fs.normalize(right)

  if vim.fn.isdirectory(left) == 1 and vim.fn.isdirectory(right) == 1 then
    diff_dirs(left, right, config)
  elseif vim.fn.filereadable(left) == 1 and vim.fn.filereadable(right) == 1 then
    diff_files(left, right)
  else
    vim.notify('Both arguments must be files or directories', vim.log.levels.ERROR)
  end
end

return M
