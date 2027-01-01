#!/usr/bin/env -S nvim -l

-- Patch surgery: adapts Vim patches to Nvim. Used by `vim-patch.sh`.
--
-- Usage:
--    # Rename files in the patch to their path in Nvim.
--    nvim -l scripts/vimpatch_port.lua rename {patch}
--
--    # Merge changes of help files by words, and print the rest of the patch.
--    nvim -l scripts/vimpatch_port.lua merge {patch} {vim-source-dir}
--
--    # List changed lines of help files with a layout that only whitespace shows.
--    nvim -l scripts/vimpatch_port.lua check [git-diff args]
--
-- See `:help dev-vimpatch-docs`.

local root = vim.fs.dirname(vim.fs.dirname(vim.fs.abspath(_G.arg[0])))

--- Renamed files: Lua pattern for the whole path, and replacement. Only the first match is used.
--- @type [string, string][]
local renames = {
  { 'src/testdir(.*)', 'test/old/testdir%1' },
  { 'src/cindent%.c', 'src/nvim/indent_c.c' },
  { 'src/edit%.c', 'src/nvim/insert.c' },
  { 'src/evalbuffer%.c', 'src/nvim/eval/buffer.c' },
  { 'src/evalfunc%.c', 'src/nvim/eval/funcs.c' },
  { 'src/evalvars%.c', 'src/nvim/eval/vars.c' },
  { 'src/evalwindow%.c', 'src/nvim/eval/window.c' },
  { 'src/getchar%.c', 'src/nvim/input.c' },
  { 'src/highlight%.c', 'src/nvim/highlight_group.c' },
  { 'src/keymap%.h', 'src/nvim/keycodes.h' },
  { 'src/list%.c', 'src/nvim/eval/list.c' },
  { 'src/locale%.c', 'src/nvim/os/lang.c' },
  { 'src/map%.c', 'src/nvim/mapping.c' },
  { 'src/option%.h', 'src/nvim/option_vars.h' },
  { 'src/profiler%.c', 'src/nvim/profile.c' },
  { 'src/regexp_bt%.c', 'src/nvim/regexp.c' },
  { 'src/regexp_nfa%.c', 'src/nvim/regexp.c' },
  { 'src/scriptfile%.c', 'src/nvim/runtime.c' },
  { 'src/session%.c', 'src/nvim/ex_session.c' },
  { 'src/term%.c', 'src/nvim/keycodes.c' },
  { 'src/userfunc%.c', 'src/nvim/eval/userfunc.c' },
  { 'src/(.*)', 'src/nvim/%1' },
  { 'runtime/colors/tools/check_colors%.vim', 'runtime/tools/check_colors.vim' },
  { 'runtime/doc/arabic%.txt', 'runtime/doc/l10n-arabic.txt' },
  { 'runtime/doc/builtin%.txt', 'runtime/doc/vimfn.txt' },
  { 'runtime/doc/eval%.txt', 'runtime/doc/vimeval.txt' },
  { 'runtime/doc/hebrew%.txt', 'runtime/doc/l10n-hebrew.txt' },
  { 'runtime/doc/russian%.txt', 'runtime/doc/l10n-russian.txt' },
  { 'runtime/doc/sponsor%.txt', 'runtime/doc/intro.txt' },
  { 'runtime/doc/version%d+%.txt', 'runtime/doc/news.txt' },
  { 'runtime/doc/vietnamese%.txt', 'runtime/doc/l10n-vietnamese.txt' },
}

--- Help files with the source of (most of) their text.
local sources = {
  ['options.txt'] = { 'src/nvim/options.lua', 'runtime/doc/options.txt' },
  ['vimfn.txt'] = { 'src/nvim/eval.lua' },
  ['vimeval.txt'] = { 'runtime/doc/vimeval.txt', 'src/nvim/vvars.lua' },
}

--- Layout of the text in Lua files: width, indent, and indent of the same text in Vim.
local layouts = {
  ['src/nvim/options.lua'] = { width = 78, indent = 8, vim_indent = 8 },
  ['src/nvim/eval.lua'] = { width = 68, indent = 6, vim_indent = 16 },
  ['src/nvim/vvars.lua'] = { width = 72, indent = 6, vim_indent = 16 },
}

--- @class vimpatch.Hunk
--- @field header string
--- @field lines string[]

--- @class vimpatch.File
--- @field header string[]
--- @field hunks vimpatch.Hunk[]

--- @class vimpatch.Word
--- @field gap string All before the word: whitespace, tags, and markers of listitems and codeblocks
--- @field text string
--- @field key string Text without what may differ between Vim and Nvim
--- @field lnum integer

--- Words `a` to `b - 1` of the old Vim file are replaced by words `c` to `d - 1` of the new one.
--- @class vimpatch.Change
--- @field a integer
--- @field b integer
--- @field c integer
--- @field d integer
--- @field skip boolean Only whitespace or the "Last change" line is changed

--- @class vimpatch.Edit
--- @field stop integer First word that is not replaced
--- @field text string
--- @field wrap boolean
--- @field message? string

--- @class vimpatch.Target
--- @field path string
--- @field words vimpatch.Word[]
--- @field code table<integer, true> Lines in codeblocks
--- @field map table<integer, integer> Words of the old Vim file that are also in this file
--- @field edits table<integer, vimpatch.Edit> By the first word that is replaced
--- @field rest string Generated text

--- @param s string
local function log(s)
  vim.api.nvim_echo({ { s .. '\n' } }, false, {}) -- Writes to stderr, unlike `print()`.
end

--- @param text string
--- @return string[] message, vimpatch.File[]
local function parse_patch(text)
  local message, files = {}, {} --- @type string[], vimpatch.File[]
  for line in vim.gsplit((text:gsub('\n$', '')), '\n') do
    local file = files[#files]
    if vim.startswith(line, 'diff --git ') then
      files[#files + 1] = { header = { line }, hunks = {} }
    elseif not file then
      message[#message + 1] = line
    elseif vim.startswith(line, '@@ ') then
      table.insert(file.hunks, { header = line, lines = {} })
    else
      table.insert(#file.hunks == 0 and file.header or file.hunks[#file.hunks].lines, line)
    end
  end
  return message, files
end

--- @param message string[]
--- @param files vimpatch.File[]
--- @return string
local function format_patch(message, files)
  for _, file in ipairs(files) do
    vim.list_extend(message, file.header)
    for _, hunk in ipairs(file.hunks) do
      message[#message + 1] = hunk.header
      vim.list_extend(message, hunk.lines)
    end
  end
  return table.concat(message, '\n') .. '\n'
end

--- @param path string
local function rename(path)
  for _, item in ipairs(renames) do
    local new, count = path:gsub('^' .. item[1] .. '$', item[2])
    if count > 0 then
      return new
    end
  end
  return path
end

--- @param file vimpatch.File
--- @param fn fun(path: string): string
local function rename_file(file, fn)
  for i, line in ipairs(file.header) do
    for _, pattern in ipairs({ '( [ab]/)(%S+)', '^(rename %l+ )(%S+)$', '^(copy %l+ )(%S+)$' }) do
      line = line:gsub(pattern, function(prefix, path)
        return prefix .. fn(path)
      end)
    end
    file.header[i] = line
  end
end

--- Lines in codeblocks.
--- @param lines string[]
--- @return table<integer, true>
local function find_code(lines)
  local code = {} --- @type table<integer, true>
  local open = false
  local base = 0
  for i, line in ipairs(lines) do
    local desc = line:match('^( *)[%w_]+ = %[=*%[$')
    base = desc and #desc + 2 or base
    if
      line:find('^%s*<')
      or line:find('%S') and vim.fn.strdisplaywidth(line:match('^%s*')) <= base
    then
      open = false
    end
    code[i] = open or nil
    open = open or (' ' .. line):find('%s>%l*$') ~= nil
  end
  return code
end

--- Whether a line is not plain text: empty, aligned with whitespace, or with a tag or marker.
--- @param line string
local function has_layout(line)
  local text = vim.trim(line)
  return text == ''
    or text:find('%S\t') ~= nil
    or text:find('   ') ~= nil
    or text:find('[^.!?)"\'`%s]  +%S') ~= nil
    or text:find('%*%S+%*$') ~= nil
    or text:find('~$') ~= nil
    or (' ' .. text):find('%s>%l*$') ~= nil
    or text:find('^[<=%]]') ~= nil
end

--- Whether a line can be joined with the line before it.
--- @param line string?
local function is_continuation(line)
  return line ~= nil
    and not has_layout(line)
    and not (line:find('^%s*[-*+] ') or line:find('^%s*• ') or line:find('^%s*%d+[.)] '))
end

--- @param text string
--- @return vimpatch.Word[] words The last item is the end of the file
local function split_words(text)
  local words = {} --- @type vimpatch.Word[]
  local stop, lnum = 1, 1
  --- @param from integer
  --- @param word string
  --- @param key string
  local function add(from, word, key)
    local gap = text:sub(stop, from - 1)
    lnum = lnum + vim.fn.count(gap, '\n')
    words[#words + 1] = { gap = gap, text = word, key = key, lnum = lnum }
    stop = from + #word
  end
  for from, word in text:gsub('\194\160', '  '):gmatch('()(%S+)') do
    local is_marker = word:find('^[-*+~<]$')
      or word == '•'
      or word:find('^>%l*$')
      or word:find('^==+$')
      or word:find('^%-%-+$')
      or word:find('^%*[^*%s]+%*$')
      or word:find('^%d%d?[.)]$') and ('\n' .. text:sub(stop, from - 1)):find('\n%s*$')
    if not is_marker then
      add(from, word, (word:gsub('[`"|]', ''):gsub('Nvim', 'Vim'):gsub('(.)[:;,.~]+$', '%1')))
    end
  end
  add(#text + 1, '', '\0')
  return words
end

--- Gets the words that are the same in two files.
--- @param old vimpatch.Word[]
--- @param new vimpatch.Word[]
--- @return table<integer, integer> map Index in `new` by index in `old`
local function align(old, new)
  --- @param words vimpatch.Word[]
  local function keys(words)
    return vim
      .iter(words)
      :map(function(word)
        return word.key .. '\n'
      end)
      :join('')
  end
  local diff =
    vim.text.diff(keys(old), keys(new), { result_type = 'indices', algorithm = 'histogram' }) --[[@as integer[][] ]]
  local map = {} --- @type table<integer, integer>
  local i, shift = 1, 0
  for _, hunk in ipairs(diff) do
    local a, a_count, _, b_count = unpack(hunk)
    for k = i, a - (a_count == 0 and 0 or 1) do
      map[k] = k + shift
    end
    i = a_count == 0 and a + 1 or a + a_count
    shift = shift + b_count - a_count
  end
  for k = i, #old do
    map[k] = k + shift
  end
  return map
end

--- Gets what matters in the gap between words: markers, tags, and blank lines.
--- @param gap string
local function kind(gap)
  return (gap:gsub('[ \t]*\n[ \t]*\n%s*', '\1'):gsub('%s+', ' '))
end

--- @param gap string
local function has_break(gap)
  return gap:find('\n') ~= nil
end

--- @param old vimpatch.Word[]
--- @param new vimpatch.Word[]
--- @param partners table<integer, integer> Index in `old` by index in `new`
--- @return vimpatch.Change[]
local function get_changes(old, new, partners)
  local changes = {} --- @type vimpatch.Change[]
  local a, c = 1, 1
  for d, word in ipairs(new) do
    local b = partners[d]
    if b and (d == #new or old[b].text == word.text and old[b].gap == word.gap) then
      if b > a or d > c then
        local skip = b - a == d - c
        for j = c, d - 1 do
          local other = old[a + j - c]
          skip = skip and other.text == new[j].text and kind(other.gap) == kind(new[j].gap)
        end
        skip = skip or (a == b or old[b - 1].lnum == 1) and (c == d or new[d - 1].lnum == 1)
        changes[#changes + 1] = { a = a, b = b, c = c, d = d, skip = skip }
      end
      a, c = b + 1, d + 1
    end
  end
  return changes
end

--- Merges the markup, text, and punctuation of a word.
--- @param new string
--- @param old string
--- @param nvim string
local function merge_word(new, old, nvim)
  local pattern = '^([`|"]*)(.-)([`|"]*)([:;,.]*)$'
  local result, old_parts, nvim_parts =
    { new:match(pattern) }, { old:match(pattern) }, { nvim:match(pattern) }
  for i, part in ipairs(result) do
    result[i] = part == old_parts[i] and nvim_parts[i] or part
  end
  return table.concat(result)
end

--- Gives a line from Vim the indent of the lines around it.
--- @param target vimpatch.Target
--- @param old vimpatch.Word[]
--- @param a integer Word in the old Vim file that is near the line
--- @param line string
local function indent(target, old, a, line)
  local layout = layouts[target.path]
  if layout then
    local close, rest = line:match('^(<?)(.*)')
    local pos, col = 1, #close
    while col < layout.vim_indent and rest:find('^[ \t]', pos) do
      col = rest:sub(pos, pos) == '\t' and col - col % 8 + 8 or col + 1
      pos = pos + 1
    end
    return (' '):rep(layout.indent) .. close .. rest:sub(pos)
  end
  local white, rest = line:match('^([ \t]*)(.*)')
  for distance = 0, 60 do
    for _, i in ipairs({ a + distance, a - distance - 1 }) do
      local p = target.map[i]
      if p and old[i].gap:match('.*\n([ \t]*)') == white then
        return (target.words[p].gap:match('.*\n([ \t]*)') or white) .. rest
      end
    end
  end
  return line
end

--- Finds the words of a change. They, and some words around them, must be the same.
--- @param map table<integer, integer>
--- @param a integer
--- @param b integer
--- @return integer? pos, boolean? one_sided
local function locate(map, a, b)
  local p = map[a - 1] and map[a - 1] + 1 or map[b] and map[b] - b + a
  for i = a, b - 1 do
    if not p or map[i] ~= p + i - a then
      return
    end
  end
  local before, after = 0, 0
  while p and before < 6 and map[a - 1 - before] == p - 1 - before do
    before = before + 1
  end
  while p and after < 6 and map[b + after] == p + b - a + after do
    after = after + 1
  end
  local one_sided = before == 0 or after == 0
  if before + after + b - a >= (one_sided and 6 or 5) then
    return p, one_sided
  end
end

--- @param target vimpatch.Target
--- @param old vimpatch.Word[]
--- @param new vimpatch.Word[]
--- @param partners table<integer, integer>
--- @param change vimpatch.Change
--- @return integer? pos, vimpatch.Edit? edit
local function merge_change(target, old, new, partners, change)
  local a, b, c, d = change.a, change.b, change.c, change.d
  local words = target.words
  local p, one_sided = locate(target.map, a, b)
  if not p then
    return
  end
  local shift = p - a
  local code = target.code[words[p].lnum]

  -- Keep the line breaks of Vim if Nvim has the same lines. Otherwise wrap the text.
  local from, to = a, b
  if not has_break(old[a].gap) or not has_break(new[c].gap) then
    repeat
      from = from - 1
    until from <= 1 or has_break(old[from].gap)
  end
  while to < #old and not has_break(old[to].gap) do
    to = to + 1
  end
  local same_lines = true
  for i = math.max(from, 1), to do
    local word = words[i + shift]
    same_lines = same_lines and word and has_break(word.gap) == has_break(old[i].gap) or false
  end
  if one_sided and not same_lines then
    return
  end

  --- @param gap string
  --- @param i integer? Word with this gap in the old Vim file
  --- @param previous string
  --- @return string?
  local function merge_gap(gap, i, previous)
    if i then
      local old_gap, nvim_gap = old[i].gap, words[i + shift].gap
      if gap == old_gap then
        return nvim_gap
      elseif kind(gap) == kind(nvim_gap) then
        if not same_lines or has_break(gap) == has_break(nvim_gap) and nvim_gap ~= old_gap then
          return nvim_gap
        end
      elseif kind(old_gap) ~= kind(nvim_gap) then
        return
      end
    end
    if layouts[target.path] and (gap:find("%*'%l+'%*") or gap:find('%(%)%*')) then
      return -- New options and functions are entries of the Lua table.
    elseif kind(gap) == ' ' and has_break(gap) and not same_lines then
      return previous:find('[.!?]$') and '  ' or ' '
    end
    local lines = vim.split(gap, '\n')
    for k = 2, #lines do
      local keep = k == #lines or lines[k]:find('%S')
      lines[k] = keep and indent(target, old, a, lines[k]) or ''
    end
    return table.concat(lines, '\n')
  end

  local result = {} --- @type string[]
  for j = c, d - 1 do
    local i = partners[j] or b - a == d - c and a + j - c or nil
    local gap = merge_gap(
      new[j].gap,
      j == c and a < b and a or i ~= a and i or nil,
      new[j - 1] and new[j - 1].text or ''
    )
    if not gap then
      return
    end
    result[#result + 1] = gap
      .. (i and merge_word(new[j].text, old[i].text, words[i + shift].text) or new[j].text)
  end
  local text = table.concat(result)

  return p,
    {
      stop = p + b - a,
      text = text,
      wrap = not same_lines and not code,
      message = one_sided and 'check position' or nil,
    }
end

--- Wraps lines `from` to `to` of the buffer, and the rest of the paragraph, if needed.
--- @param from integer
--- @param to integer
local function wrap(from, to)
  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, true)
  for lnum = to, from, -1 do
    local size = vim.fn.strdisplaywidth(lines[lnum])
    if
      (size > vim.bo.textwidth or size < vim.bo.textwidth - 25) and not has_layout(lines[lnum])
    then
      local last = lnum
      while
        is_continuation(lines[last + 1])
        and (last == lnum or lines[last + 1]:match('^%s*') == lines[last]:match('^%s*'))
      do
        last = last + 1
      end
      vim.o.joinspaces = table.concat(lines, '\n', lnum, last):find('%.  %S') ~= nil
      vim.cmd(('silent normal! %dGgq%dG'):format(lnum, last))
    end
  end
end

--- @param target vimpatch.Target
--- @return string[] messages
local function write_target(target)
  local result = {} --- @type string[]
  local marks = {} --- @type { from: integer, to: integer, edit: vimpatch.Edit }[]
  local lnum = 1
  --- @param s string
  local function add(s)
    result[#result + 1] = s
    lnum = lnum + vim.fn.count(s, '\n')
  end
  local i = 1
  while i <= #target.words do
    local edit = target.edits[i]
    if edit then
      local from = lnum + (edit.text:find('^%s*\n') and 1 or 0)
      add(edit.text)
      marks[#marks + 1] = { from = from, to = lnum, edit = edit }
      i = edit.stop
    end
    add(target.words[i].gap .. target.words[i].text)
    i = i + 1
  end

  -- Codespans must not be broken.
  local space = '\226\128\135'
  vim.cmd('enew! | setlocal copyindent preserveindent autoindent formatoptions=n')
  vim.bo.formatlistpat = [[^\s*\%(\d\+[.)]\|[-*+•]\)\s\+]]
  vim.bo.textwidth = (layouts[target.path] or { width = 78 }).width
  local lines = vim.split(table.concat(result), '\n')
  vim.api.nvim_buf_set_lines(
    0,
    0,
    -1,
    true,
    vim.tbl_map(function(line)
      return (line:gsub('`[^`]*`', function(span)
        return (span:gsub(' ', space))
      end))
    end, lines)
  )

  local messages = {} --- @type string[]
  for k = #marks, 1, -1 do
    local mark = marks[k]
    if mark.edit.wrap then
      wrap(mark.from, mark.to)
    end
    if mark.edit.message then
      table.insert(messages, 1, ('%s:%d: %s'):format(target.path, mark.from, mark.edit.message))
    end
  end
  lines = vim.api.nvim_buf_get_lines(0, 0, -1, true)
  vim.fn.writefile(
    table.concat(lines, '\n'):gsub(space, ' ') .. target.rest,
    vim.fs.joinpath(root, target.path)
  )
  return messages
end

--- @param path string
--- @param old vimpatch.Word[]
--- @return vimpatch.Target?
local function load_target(path, old)
  local file = vim.fs.joinpath(root, path)
  if vim.fn.filereadable(file) == 0 then
    return
  end
  local text = vim.fn.readblob(file)
  local generated = path == 'runtime/doc/options.txt'
      and text:find('\nA jump table for the options')
    or #text
  local words = split_words(text:sub(1, generated))
  return {
    path = path,
    words = words,
    code = find_code(vim.split(text, '\n')),
    map = align(old, words),
    edits = {},
    rest = text:sub(generated + 1),
  }
end

--- Merges the changes of help files in a patch, by words instead of lines: finds the words that are
--- the same in Vim's old file and in Nvim's file (or its Lua source), and replaces those that are
--- changed in Vim's new file. This keeps the layout and markup of Nvim.
---
--- Writes the files, and prints the rest of the patch: hunks that cannot be merged, and other files.
---
--- @param patch string Path of the patch, with renamed files
--- @param vim_dir string Path of the Vim repository, which has the old and new files
local function merge(patch, vim_dir)
  local message, files = parse_patch(vim.fn.readblob(patch))
  local merged, skipped, failed = 0, 0, 0
  local messages = {} --- @type string[]

  --- @param id string
  local function read_blob(id)
    local result = vim.system({ 'git', '-C', vim_dir, 'cat-file', 'blob', id }):wait()
    return result.code == 0 and split_words(result.stdout) or nil
  end

  --- @param file vimpatch.File
  --- @param name string
  --- @param old vimpatch.Word[]
  --- @param new vimpatch.Word[]
  local function merge_file(file, name, old, new)
    local partners = align(new, old)
    local changes = get_changes(old, new, partners)
    local paths = sources[name] or { 'runtime/doc/' .. name }
    local targets = {} --- @type vimpatch.Target[]
    for _, path in ipairs(paths) do
      targets[#targets + 1] = load_target(path, old)
    end

    --- @param hunk vimpatch.Hunk
    --- @return boolean
    local function merge_hunk(hunk)
      local a, a_count, c, c_count = hunk.header:match('^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@')
      local hunk_changes = {} --- @type vimpatch.Change[]
      local is_complete = true
      for _, change in ipairs(changes) do
        local is_new = change.c < change.d
        local from = is_new and new[change.c].lnum or old[change.a].lnum
        local to = is_new and new[change.d - 1].lnum or old[change.b - 1].lnum
        local start = tonumber(is_new and c or a)
        local stop = start + (tonumber(is_new and c_count or a_count) or 1)
        if to >= start and from < stop then
          hunk_changes[#hunk_changes + 1] = change
          is_complete = is_complete and from >= start and to < stop
        end
      end
      if #hunk_changes == 0 or not is_complete then
        failed = failed + 1
        return false
      elseif vim.iter(hunk_changes):all(function(change)
        return change.skip
      end) then
        skipped = skipped + 1
        return true
      end
      for _, target in ipairs(targets) do
        local edits = {} --- @type table<integer, vimpatch.Edit>
        local ok = vim.iter(hunk_changes):all(function(change)
          local pos, edit = merge_change(target, old, new, partners, change)
          if pos then
            edits[pos] = edit
          end
          return pos ~= nil or change.skip
        end)
        if ok then
          merged = merged + 1
          target.edits = vim.tbl_extend('error', target.edits, edits)
          return true
        end
      end
      failed = failed + 1
      return false
    end

    file.hunks = vim.tbl_filter(function(hunk)
      return not merge_hunk(hunk)
    end, file.hunks)
    for _, target in ipairs(targets) do
      if next(target.edits) then
        vim.list_extend(messages, write_target(target))
        log('merged ' .. target.path)
      end
    end
    -- The reject file should be next to the file that must be changed.
    rename_file(file, function()
      return paths[1]
    end)
  end

  files = vim.tbl_filter(function(file)
    local header = table.concat(file.header, '\n')
    local name = header:match('\n%-%-%- a/runtime/doc/([%w_.-]+%.txt)\n%+%+%+ b/')
    local old_id, new_id = header:match('\nindex (%x+)%.%.(%x+)')
    local old, new = name and read_blob(old_id), name and read_blob(new_id)
    if old and new then
      merge_file(file, name, old, new)
      return #file.hunks > 0
    end
    return true
  end, files)

  log(
    ('Help files: %d hunks merged, %d skipped (only whitespace), %d left.'):format(
      merged,
      skipped,
      failed
    )
  )
  vim.iter(messages):each(log)
  vim.uv.fs_write(1, format_patch(message, files)) -- `io.stdout` changes line breaks on Windows.
end

--- Lists changed lines of help files with a layout that only whitespace shows, which is lost in the
--- HTML docs: columns outside of a table, and short lines that are joined with the next line.
---
--- @param args string[] Arguments for `git diff`, e.g. the commit to compare with
--- @return boolean ok
local function check(args)
  local cmd = { 'git', 'diff', '--no-ext-diff', '--no-color', '--unified=0' }
  vim.list_extend(cmd, args)
  vim.list_extend(cmd, { '--', 'runtime/doc/*.txt' })
  local result = vim.system(cmd, { cwd = root }):wait()
  assert(result.code == 0, result.stderr)
  local ok = true
  for _, file in ipairs(select(2, parse_patch(result.stdout))) do
    local path = table.concat(file.header, '\n'):match('\n%+%+%+ b/([^\n]+)')
    local file_path = path and vim.fs.joinpath(root, path) or ''
    local is_readable = vim.fn.filereadable(file_path) == 1 -- Not if the file was deleted.
    local lines = is_readable and vim.fn.readfile(file_path) or {}
    local code = find_code(lines)
    local changed = {} --- @type table<integer, true>
    for _, hunk in ipairs(is_readable and file.hunks or {}) do
      local start, count = hunk.header:match('%+(%d+),?(%d*)')
      for i = 0, (tonumber(count) or 1) - 1 do
        changed[start + i] = true
      end
    end

    --- @param lnum integer
    local function has_columns(lnum)
      local line = vim.trim(lines[lnum])
      if
        code[lnum]
        or line:find('^[<=]')
        or line:find('%*%S+%*$')
        or not line:find('%S\t+%S') and not line:find('[^.!?)"\'`%s]  +%S')
      then
        return false
      end
      while lines[lnum] and lines[lnum]:find('%S') do
        if lines[lnum]:find('~$') then
          return false -- Table
        end
        lnum = lnum - 1
      end
      return true
    end

    -- Files with the old layout have many columns.
    local old_columns = 0
    for lnum = 1, #lines do
      old_columns = old_columns + (not changed[lnum] and has_columns(lnum) and 1 or 0)
    end
    for lnum in vim.spairs(changed) do
      local line, next = lines[lnum], lines[lnum + 1]
      local problem = old_columns < 10 and has_columns(lnum) and 'columns outside of a table'
        or changed[lnum + 1]
          and not code[lnum]
          and not has_layout(line)
          and is_continuation(next)
          and next:match('^%s*') == line:match('^%s*')
          and vim.fn.strdisplaywidth(line .. ' ' .. next:match('%S+')) < 55
          and 'short line is joined with the next line'
      if problem then
        log(('%s:%d: %s'):format(path, lnum, problem))
        ok = false
      end
    end
  end
  return ok
end

local command, patch, vim_dir = unpack(_G.arg)
if command == 'rename' and patch then
  local message, files = parse_patch(vim.fn.readblob(patch))
  for _, file in ipairs(files) do
    rename_file(file, rename)
  end
  vim.fn.writefile(format_patch(message, files), patch)
elseif command == 'merge' and vim_dir then
  merge(patch, vim_dir)
elseif command == 'check' then
  os.exit(check(vim.list_slice(_G.arg, 2)) and 0 or 1)
else
  log(
    'Usage: vimpatch_port.lua rename {patch} | merge {patch} {vim-source-dir} | check [git-diff args]'
  )
  os.exit(1)
end
