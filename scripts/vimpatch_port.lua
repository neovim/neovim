#!/usr/bin/env -S nvim -l

-- Patch surgery: adapts Vim patches to Nvim. Used by `vim-patch.sh`.
--
-- Usage:
--    # Rename files in the patch to their path in Nvim.
--    nvim -l scripts/vimpatch_port.lua rename {patch}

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

--- @class vimpatch.Hunk
--- @field header string
--- @field lines string[]

--- @class vimpatch.File
--- @field header string[]
--- @field hunks vimpatch.Hunk[]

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

local command, patch = unpack(_G.arg)
if command == 'rename' and patch then
  local message, files = parse_patch(vim.fn.readblob(patch))
  for _, file in ipairs(files) do
    rename_file(file, rename)
  end
  vim.fn.writefile(format_patch(message, files), patch)
else
  log('Usage: vimpatch_port.lua rename {patch}')
  os.exit(1)
end
