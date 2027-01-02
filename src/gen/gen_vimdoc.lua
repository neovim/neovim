#!/usr/bin/env -S nvim -l
--- Generates Nvim :help docs from Lua/C docstrings.
---
--- Usage:
---     make doc
---
--- The generated :help text for each function is formatted as follows:
--- - Max width of 78 columns (`TEXT_WIDTH`), except long function signatures.
--- - Indent with spaces (not tabs).
--- - Indent of 4 columns for body text (`INDENTATION`).
--- - Function signature and helptag on the same line: helptag right-aligned, or after two spaces if
---   the signature is too long.
---   - Subsection bodies are indented an additional 4 spaces.
--- - Body consists of function description, parameters, return description, and
---   C declaration (`INCLUDE_C_DECL`).
--- - Parameters are omitted for the `void` and `Error *` types, or if the
---   parameter is marked as [out].
--- - Each function documentation is separated by a single line.

local luacats_parser = require('gen.luacats_parser')
local cdoc_parser = require('gen.cdoc_parser')
local util = require('gen.util')
local lint = require('gen.lint')

local fmt = string.format

local md_to_vimdoc = util.md_to_vimdoc
local align_tags = util.align_tags

local TEXT_WIDTH = 78
local INDENTATION = 4

--- @type table<string, true>
local deprecated_fns = {}

--- @class (exact) nvim.gen_vimdoc.Config
---
--- Generated documentation target, e.g. api.txt
--- @field filename string
---
--- Ordered filenames or groups of filenames to merge into one section.
--- For a group, the first entry determines the section name and help tag.
--- @field section_order? (string|string[])[]
---
--- List of files/directories for doxygen to read, relative to `base_dir`.
--- @field files string[]
---
--- Section name overrides. Key: filename (e.g., vim.c)
--- @field section_name? table<string,string>
---
--- @field fn_name_pat? string
---
--- @field fn_xform? fun(fun: nvim.luacats.parser.fun)
---
--- @field brief_xform? fun(brief: string): string
---
--- @field text_xform? fun(text: string): string
---
--- Apply Neovim naming conventions to the source.
--- @field lint? boolean
---
--- Compatibility alias for a section, class, or function help tag.
--- @field helptag_alias? fun(tag: string): string?
---
--- For generated section names.
--- @field section_fmt? fun(name: string): string
---
--- @field helptag_fmt fun(name: string): string|string[]
---
--- Per-function helptag.
--- @field fn_helptag_fmt? fun(fun: nvim.gen_vimdoc.HelptagTarget): string

---@alias nvim.gen_vimdoc.HelptagTarget
---| nvim.luacats.parser.fun
---| nvim.luacats.parser.field
---| nvim.luacats.parser.param

local function contains(t, xs)
  return vim.tbl_contains(xs, t)
end

--- True if the `.` class member should render like a module function.
--- @param fun nvim.gen_vimdoc.HelptagTarget
--- @return boolean
local function is_module_fun(fun)
  return fun.classvar ~= nil
    and fun.member_sep == '.'
    and fun.modvar ~= nil
    and fun.module ~= nil
    and fun.classvar == fun.modvar
end

--- @type {level:integer, prerelease:boolean}?
local nvim_api_info_

--- @return {level: integer, prerelease:boolean}
local function nvim_api_info()
  if not nvim_api_info_ then
    --- @type integer?, boolean?
    local level, prerelease
    for l in io.lines('CMakeLists.txt') do
      --- @cast l string
      if level and prerelease then
        break
      end
      local m1 = l:match('^set%(NVIM_API_LEVEL%s+(%d+)%)')
      if m1 then
        level = tonumber(m1) --[[@as integer]]
      end
      local m2 = l:match('^set%(NVIM_API_PRERELEASE%s+(%w+)%)')
      if m2 then
        prerelease = m2 == 'true'
      end
    end
    nvim_api_info_ = { level = assert(level), prerelease = assert(prerelease) }
  end

  return nvim_api_info_
end

--- @param fun nvim.gen_vimdoc.HelptagTarget
--- @return string
local function fn_helptag_fmt_common(fun)
  local fn_sfx = fun.table and '' or '()'
  if is_module_fun(fun) then
    return fmt('%s.%s%s', fun.module, fun.name, fn_sfx)
  end
  if fun.classvar then
    return fmt('%s%s%s%s', fun.classvar, fun.member_sep or ':', fun.name, fn_sfx)
  end
  if fun.module then
    return fmt('%s.%s%s', fun.module, fun.name, fn_sfx)
  end
  return fun.name .. fn_sfx
end

--- @param tags string|string[]
--- @param cfg nvim.gen_vimdoc.Config
--- @return string
local function helptags(tags, cfg)
  local labels = {}
  for _, tag in ipairs(type(tags) == 'table' and tags or { tags }) do
    labels[#labels + 1] = tag
    local alias = cfg.helptag_alias and cfg.helptag_alias(tag)
    if alias then
      labels[#labels + 1] = alias
    end
  end
  return '*' .. table.concat(labels, '* *') .. '*'
end

--- @param name string
--- @return string
local function luv_section_tag(name)
  name = name:match('^`[^`]+` %- (.*)$') or name
  return 'luv-' .. name:lower():gsub('%s+', '-')
end

local luv_links --- @type table<string,string>?

--- @type table<string,nvim.gen_vimdoc.Config>
local config = {
  api = {
    filename = 'api.txt',
    section_order = {
      -- Sections at the top, in a specific order:
      'events.c',
      'vim.c',
      'vimscript.c',

      -- Sections in alphanumeric order:
      'autocmd.c',
      'buffer.c',
      'command.c',
      'extmark.c',
      'options.c',
      'tabpage.c',
      'ui.c',
      'win_config.c',
      'window.c',
    },
    fn_name_pat = 'nvim_.*',
    files = { 'src/nvim/api' },
    section_name = {
      ['vim.c'] = 'Global',
    },
    section_fmt = function(name)
      if name == 'Events' then
        return 'Global Events'
      end

      return name .. ' Functions'
    end,
    helptag_fmt = function(name)
      return fmt('api-%s', name:lower())
    end,
    fn_helptag_fmt = function(fun)
      local name = fun.name
      if vim.endswith(name, '_event') then
        return name
      end
      return fn_helptag_fmt_common(fun)
    end,
  },
  lua = {
    filename = 'lua.txt',
    section_order = {
      -- Sections at the top, in a specific order:
      'builtin.lua',
      'options.lua',
      { 'editor.lua', 'inspect.lua', 'shared.lua' },
      '_inspector.lua',

      -- Sections in alphanumeric order:
      'base64.lua',
      'filetype.lua',
      'fs.lua',
      'glob.lua',
      'hl.lua',
      'iter.lua',
      'json.lua',
      'keymap.lua',
      'loader.lua',
      'log.lua',
      'lpeg.lua',
      'mpack.lua',
      'net.lua',
      'pos.lua',
      'range.lua',
      're.lua',
      'regex.lua',
      'secure.lua',
      'snippet.lua',
      'spell.lua',
      'system.lua',
      'text.lua',
      'ui.lua',
      'img.lua', -- ui/img.lua
      'uri.lua',
      'version.lua',

      -- Sections at the end, in a specific order:
      'ui2.lua',
    },
    files = {
      'runtime/lua/vim/_core/editor.lua',
      'runtime/lua/vim/_core/options.lua',
      'runtime/lua/vim/_core/shared.lua',
      'runtime/lua/vim/_core/system.lua',
      'runtime/lua/vim/_core/ui2.lua',
      'runtime/lua/vim/_inspector.lua',
      'runtime/lua/vim/_meta/base64.lua',
      'runtime/lua/vim/_meta/builtin.lua',
      'runtime/lua/vim/_meta/json.lua',
      'runtime/lua/vim/_meta/lpeg.lua',
      'runtime/lua/vim/_meta/mpack.lua',
      'runtime/lua/vim/_meta/re.lua',
      'runtime/lua/vim/_meta/regex.lua',
      'runtime/lua/vim/_meta/spell.lua',
      'runtime/lua/vim/filetype.lua',
      'runtime/lua/vim/fs.lua',
      'runtime/lua/vim/glob.lua',
      'runtime/lua/vim/hl.lua',
      'runtime/lua/vim/inspect.lua',
      'runtime/lua/vim/iter.lua',
      'runtime/lua/vim/keymap.lua',
      'runtime/lua/vim/loader.lua',
      'runtime/lua/vim/log.lua',
      'runtime/lua/vim/net.lua',
      'runtime/lua/vim/pos.lua',
      'runtime/lua/vim/range.lua',
      'runtime/lua/vim/secure.lua',
      'runtime/lua/vim/snippet.lua',
      'runtime/lua/vim/text.lua',
      'runtime/lua/vim/ui.lua',
      'runtime/lua/vim/ui/img.lua',
      'runtime/lua/vim/uri.lua',
      'runtime/lua/vim/version.lua',
    },
    fn_xform = function(fun)
      if contains(fun.module, { 'vim._core.shared', 'vim._core.editor' }) then
        fun.module = 'vim'
      end

      if fun.module == 'vim' and fun.name == 'cmd' then
        fun.table = nil
      end

      -- Render the callable version module as ordinary module functions.
      if fun.class == 'vim.VersionModule' then
        fun.classvar = nil
      end

      if fun.classvar or vim.startswith(fun.name, 'vim.') or fun.module == 'vim.iter' then
        return
      end

      fun.name = fmt('%s.%s', fun.module, fun.name)
    end,
    section_name = {
      ['_inspector.lua'] = 'inspector',
      ['img.lua'] = 'ui.img',
      ['ui2.lua'] = 'ui2',
    },
    section_fmt = function(name)
      name = name:lower()
      if name == 'editor' then
        return 'Lua module: vim'
      elseif name == 'system' then
        return 'Lua module: vim.system'
      elseif name == 'options' then
        return 'LUA-VIMSCRIPT BRIDGE'
      elseif name == 'builtin' then
        return 'VIM'
      elseif name == 'ui2' then
        return 'UI2'
      end
      return 'Lua module: vim.' .. name
    end,
    helptag_fmt = function(name)
      if name == 'Editor' then
        return 'lua-vim'
      elseif name == 'System' then
        return 'lua-vim-system'
      elseif name == 'Options' then
        return 'lua-vimscript'
      elseif name == 'ui2' then
        return 'ui2'
      end
      return 'vim.' .. name:lower()
    end,
    fn_helptag_fmt = function(fun)
      local name = fun.name

      if vim.startswith(name, 'vim.') then
        local fn_sfx = fun.table and '' or '()'
        return name .. fn_sfx
      elseif fun.classvar == 'Option' then
        return fmt('vim.opt:%s()', name)
      end

      return fn_helptag_fmt_common(fun)
    end,
  },
  luv = {
    filename = 'luvref.txt',
    files = { 'runtime/lua/uv/_meta.lua' },
    lint = false, -- Vendored from upstream
    helptag_fmt = luv_section_tag,
    helptag_alias = function(tag)
      local aliases = {
        ['luv-error-handling'] = 'uv.errno',
        ['luv-event-loop'] = 'uv_loop_t',
      }
      return aliases[tag] or tag:match('^uv%.(uv_.+)$')
    end,
    fn_xform = function(fun)
      -- The source path (uv._meta) is not part of the public function name.
      fun.module = nil

      -- Document nil constants with their type.
      if fun.table and fun.type then
        fun.desc = ('(%s)%s'):format(fun.type[1].type, fun.desc and ' ' .. fun.desc or '')
      end
    end,
    -- Resolve upstream Markdown references without changing the vendored source.
    text_xform = function(text)
      if not luv_links then
        luv_links = {}
        for line in io.lines('runtime/lua/uv/_meta.lua') do
          local name, url = line:match('^%-%-%- %[(.-)%]: (%S+)')
          if name then
            luv_links[name] = url:gsub('^http://', 'https://')
          end
        end
      end

      text = text:gsub('%[[^]]+%]%(%#([^)]+)%)', '|luv-%1|')
      text = text:gsub('|userdata|', '`userdata`')
      -- Single-quoted prose is parsed as a Vim option in :help.
      text = text:gsub("([%s(])'([^'\n]+%s[^'\n]+)'", '%1"%2"')
      text = text:gsub('http://', 'https://')

      return (
        text:gsub('%[([^]]+)%]%[%]', function(name)
          if luv_links[name] then
            return ('[%s](%s)'):format(name, luv_links[name])
          end
          local ty = name:match('^`([^`]+)`$')
          return '|' .. (ty or luv_section_tag(name)) .. '|'
        end)
      )
    end,
  },
  lsp = {
    filename = 'lsp.txt',
    section_order = {
      -- Sections at the top, in a specific order:
      { 'lsp.lua', 'tagfunc.lua' },

      -- Sections in alphanumeric order:
      'buf.lua',
      'client.lua',
      'codelens.lua',
      'completion.lua',
      'diagnostic.lua',
      'document_color.lua',
      'folding_range.lua',
      'handlers.lua',
      'inlay_hint.lua',
      'inline_completion.lua',
      'linked_editing_range.lua',
      'log.lua',
      'on_type_formatting.lua',
      'rpc.lua',
      'semantic_tokens.lua',

      -- Sections at the end, in a specific order:
      'util.lua',
      'protocol.lua',
    },
    files = {
      'runtime/lua/vim/lsp',
      'runtime/lua/vim/lsp.lua',
    },
    fn_xform = function(fun)
      fun.name = fun.name:gsub('result%.', '')
      if fun.module == 'vim.lsp' and fun.name == 'config' then
        fun.table = nil
      end
      if fun.module == 'vim.lsp.protocol' then
        fun.classvar = nil
      end
    end,
    section_fmt = function(name)
      if name:lower() == 'lsp' then
        return 'Lua module: vim.lsp'
      end
      return 'Lua module: vim.lsp.' .. name:lower()
    end,
    helptag_fmt = function(name)
      if name:lower() == 'lsp' then
        return 'lsp-core'
      end
      return fmt('lsp-%s', name:lower())
    end,
  },
  async = {
    filename = 'lua-async.txt',
    section_order = {
      { 'async.lua', '_core.lua', '_semaphore.lua' },
    },
    files = {
      'runtime/lua/vim/async.lua',
      'runtime/lua/vim/async/_core.lua',
      'runtime/lua/vim/async/_semaphore.lua',
    },
    section_fmt = function()
      return 'Lua module: vim.async'
    end,
    helptag_fmt = function()
      return { 'lua-async', 'vim.async' }
    end,
    fn_xform = function(fun)
      if fun.classvar == 'M' then
        fun.classvar = nil
      end
      -- Nvim-specific behavior (see `runtime.config()` in async.lua). #42729
      if fun.class == 'vim.async.Task' and fun.name == 'wait' then
        fun.notes = fun.notes or {}
        table.insert(fun.notes, {
          desc = vim.text.indent(
            0,
            [[
            CTRL-C interrupts the wait like a timeout, but fails with `"interrupted"`.
            ```lua
            local ok, result_or_err = task:pwait(1000)
            if not ok then
              task:close() -- Timed out, or CTRL-C.
            end
            ```
            ]]
          ),
        })
      end
    end,
  },
  diagnostic = {
    filename = 'diagnostic.txt',
    section_order = {
      'diagnostic.lua',
    },
    files = { 'runtime/lua/vim/diagnostic.lua' },
    section_fmt = function()
      return 'Lua module: vim.diagnostic'
    end,
    helptag_fmt = function()
      return 'diagnostic-api'
    end,
  },
  treesitter = {
    filename = 'treesitter.txt',
    section_order = {
      -- Sections at the top, in a specific order:
      'tstree.lua',
      'tsnode.lua',
      'treesitter.lua',

      -- Sections in alphanumeric order:
      'dev.lua',
      'highlighter.lua',
      'language.lua',
      'languagetree.lua',
      { 'query.lua', 'tsquery.lua' },
    },
    files = {
      'runtime/lua/vim/treesitter/_meta/',
      'runtime/lua/vim/treesitter.lua',
      'runtime/lua/vim/treesitter/',
    },
    section_fmt = function(name)
      if name:lower() == 'treesitter' then
        return 'Lua module: vim.treesitter'
      elseif name:lower() == 'tstree' then
        return 'TREESITTER TREES'
      elseif name:lower() == 'tsnode' then
        return 'TREESITTER NODES'
      end
      return 'Lua module: vim.treesitter.' .. name:lower()
    end,
    helptag_fmt = function(name)
      if name:lower() == 'treesitter' then
        return 'lua-treesitter-core'
      elseif name:lower() == 'query' then
        return 'lua-treesitter-query'
      elseif name:lower() == 'tstree' then
        return { 'treesitter-tree', 'TSTree' }
      elseif name:lower() == 'tsnode' then
        return { 'treesitter-node', 'TSNode' }
      end
      return 'treesitter-' .. name:lower()
    end,
  },
  health = {
    filename = 'health.txt',
    files = {
      'runtime/lua/vim/health.lua',
    },
    section_order = {
      'health.lua',
    },
    section_fmt = function(_name)
      return 'Checkhealth'
    end,
    helptag_fmt = function()
      return { 'vim.health', 'health' }
    end,
  },
  pack = {
    filename = 'pack.txt',
    files = { 'runtime/lua/vim/pack.lua' },
    section_order = { 'pack.lua' },
    section_fmt = function(_name)
      return 'Plugin manager'
    end,
    helptag_fmt = function()
      return { 'vim.pack' }
    end,
  },
  plugins = {
    filename = 'plugins.txt',
    section_order = {
      'difftool.lua',
      'editorconfig.lua',
      'spellfile.lua',
      'tohtml.lua',
      'undotree.lua',
    },
    files = {
      'runtime/lua/editorconfig.lua',
      'runtime/lua/nvim/spellfile.lua',
      'runtime/pack/dist/opt/nvim.tohtml/lua/tohtml.lua',
      'runtime/pack/dist/opt/nvim.undotree/lua/undotree.lua',
      'runtime/pack/dist/opt/nvim.difftool/lua/difftool.lua',
    },
    fn_xform = function(fun)
      if fun.module == 'editorconfig' then
        -- Example: "editorconfig.properties.root()" => "editorconfig.root"
        fun.table = true
        fun.name = vim.split(fun.name, '.', { plain = true })[2] or fun.name
      end
      if vim.startswith(fun.module, 'nvim.') then
        fun.module = fun.module:sub(#'nvim.' + 1)
      end
    end,
    section_fmt = function(name)
      return 'Builtin plugin: ' .. name:lower()
    end,
    helptag_fmt = function(name)
      name = name:lower()
      if vim.tbl_contains({ 'spellfile', 'tohtml', 'undotree' }, name) then
        name = ('package-%s'):format(name)
      end
      return name
    end,
  },
  tui = {
    filename = 'tui.txt',
    section_order = { 'tui.lua' },
    files = { 'runtime/lua/vim/_meta/tui.lua' },
    section_fmt = function(_name)
      return 'Terminfo override'
    end,
    helptag_fmt = function()
      return { 'tui-termdefs' }
    end,
    brief_xform = function(brief)
      local terminfo = require('src.gen.terminfo').fields
      local booleans = terminfo.bools
      local numbers = terminfo.ints
      local strings = terminfo.strings

      local strings_ext = vim.tbl_map(function(v)
        return v[1]
      end, terminfo.strings_ext)

      local unshifted_keys = vim.tbl_map(function(v)
        return 'key_' .. v[1]
      end, (vim.tbl_filter(function(v)
        return not v[2]
      end, terminfo.termkeys)))

      local shifted_keys = vim.tbl_map(function(v)
        return 'key_' .. v[1]
      end, (vim.tbl_filter(function(v)
        return v[2]
      end, terminfo.termkeys)))

      local f_keys = { 'key_f1', '...', 'key_f' .. terminfo.func_key_max }

      local table_rows = { { 'Field', 'Type' } }
      local col1_max_width = 0
      local col2_max_width = 0
      --- @param defs string[]
      --- @param type string
      --- @param omit_padding_row nil | boolean
      --- @param skip_sort nil | boolean
      local function add_defs(defs, type, omit_padding_row, skip_sort)
        if not skip_sort then
          table.sort(defs)
        end
        for _, def in ipairs(defs) do
          table.insert(table_rows, { def, type })
          col1_max_width = math.max(col1_max_width, #def)
          col2_max_width = math.max(col2_max_width, #type)
        end
        if not omit_padding_row then
          table.insert(table_rows, { '', '' })
        end
      end

      add_defs(booleans, 'bool')
      add_defs(numbers, 'int')
      add_defs(strings, 'string')
      add_defs(strings_ext, 'string')
      add_defs(unshifted_keys, 'string')
      add_defs(shifted_keys, 'string[]')
      add_defs(f_keys, 'string', true, true)

      -- Tab-delimited table (see "Tables" in the tree-sitter-vimdoc README), with a separator line
      -- between groups. Column 2 starts at the first tabstop after the widest column 1.
      local indent = '    '
      local col2 = (math.floor((#indent + col1_max_width) / 8) + 1) * 8
      local sep = indent .. string.rep('-', col2 - #indent + col2_max_width)
      local table_str_rows = {}
      for i, row in ipairs(table_rows) do
        local ntabs = col2 / 8 - math.floor((#indent + #row[1]) / 8)
        local hdr = i == 1 and ' ~' or ''
        local val = ('%s%s%s%s%s'):format(indent, row[1], ('\t'):rep(ntabs), row[2], hdr)
        table.insert(table_str_rows, #row[1] == 0 and sep or val)
      end
      return (brief:gsub('NVIM_TERMDEFS_TABLE', table.concat(table_str_rows, '\n')))
    end,
  },
}

--- @param ty string
--- @param generics table<string,string>
--- @return string
local function replace_generics(ty, generics)
  if ty:sub(-2) == '[]' then
    local ty0 = ty:sub(1, -3)
    if generics[ty0] then
      return generics[ty0] .. '[]'
    end
  elseif ty:sub(-1) == '?' then
    local ty0 = ty:sub(1, -2)
    if generics[ty0] then
      return generics[ty0] .. '?'
    end
  end

  return generics[ty] or ty
end

--- @param name string
local function fmt_field_name(name)
  local name0, opt = name:match('^([^?]*)(%??)$')
  return fmt('{%s}%s', name0, opt)
end

--- @param ty string
--- @param generics? table<string,string>
--- @param default? string
local function render_type(ty, generics, default)
  ty = ty:gsub('vim%.lsp%.protocol%.Method.[%w.]+', 'string')

  if generics then
    ty = replace_generics(ty, generics)
  end
  ty = ty:gsub('%s*|%s*nil', '?')
  ty = ty:gsub('nil%s*|%s*(.*)', '%1?')
  ty = ty:gsub('%s*|%s*', '|')
  if default then
    return fmt('(`%s`, default: %s)', ty, default)
  end
  return fmt('(`%s`)', ty)
end

--- @param p nvim.luacats.parser.param|nvim.luacats.parser.field
local function should_render_field_or_param(p)
  return not p.nodoc and not p.deprecated and not p.access and not vim.startswith(p.name, '_')
end

--- Gets a field's description and its "(default: …)" value, if any (see `lsp/client.lua` for
--- examples).
---
--- @param desc? string
--- @return string?, string?
local function get_default(desc)
  if not desc then
    return
  end

  local default = desc:match('\n%s*%([dD]efault: ([^)]+)%)')
  if default then
    desc = desc:gsub('\n%s*%([dD]efault: [^)]+%)', '')
  end

  return desc, default
end

--- @param ty string
--- @param classes? table<string,nvim.luacats.parser.class>
--- @return nvim.luacats.parser.class?
local function get_class(ty, classes)
  if not classes then
    return
  end

  local cty = ty:gsub('%s*|%s*nil', '?'):gsub('?$', ''):gsub('%[%]$', ''):gsub('%b<>$', '')

  return classes[cty]
end

--- Recursively resolves `@inlinedoc` classes: replaces the type with "table" and expands class
--- fields into the object's description.
---
--- @param obj nvim.luacats.parser.param|nvim.luacats.parser.return|nvim.luacats.parser.field
--- @param classes? table<string,nvim.luacats.parser.class>
local function inline_type(obj, classes)
  local ty = obj.type
  if not ty then
    return
  end

  local cls = get_class(ty, classes)

  if not cls or cls.nodoc or not cls.inlinedoc then
    return
  end

  local ty_isopt = (ty:match('%?$') or ty:match('%s*|%s*nil')) ~= nil
  local ty_islist = (ty:match('%[%]$')) ~= nil
  ty = ty_isopt and 'table?' or ty_islist and 'table[]' or 'table'

  local desc = obj.desc or ''
  if cls.desc then
    desc = desc .. cls.desc
  elseif desc == '' then
    if ty_islist then
      desc = desc .. 'A list of objects with the following fields:'
    elseif cls.parent then
      desc = desc .. fmt('Extends |%s| with the additional fields:', cls.parent)
    else
      desc = desc .. 'A table with the following fields:'
    end
  end

  util.sort_by_key(cls.fields, 'name')

  local desc_append = {}
  for _, f in ipairs(cls.fields) do
    if not f.access then
      inline_type(f, classes)
      local fdesc, default = get_default(f.desc)
      if fdesc then
        -- Indent nested list items from recursive inlining.
        fdesc = fdesc:gsub('\n(%- {)', '\n  %1')
      end
      local fty = render_type(f.type, nil, default)
      local fnm = fmt_field_name(f.name)
      table.insert(desc_append, table.concat({ '-', fnm, fty, fdesc }, ' '))
    end
  end

  desc = desc .. '\n' .. table.concat(desc_append, '\n')
  obj.type = ty
  obj.desc = desc
end

--- @param xs (nvim.luacats.parser.param|nvim.luacats.parser.field)[]
--- @param generics? table<string,string>
--- @param classes? table<string,nvim.luacats.parser.class>
--- @param cfg nvim.gen_vimdoc.Config
local function render_fields_or_params(xs, generics, classes, cfg)
  local ret = {} --- @type string[]

  xs = vim.tbl_filter(should_render_field_or_param, xs)

  local indent = 0
  for _, p in ipairs(xs) do
    if p.type or p.desc then
      indent = math.max(indent, #p.name + 3)
    end
  end

  for _, p in ipairs(xs) do
    local pdesc, default = get_default(p.desc)
    p.desc = pdesc

    inline_type(p, classes)
    local nm, ty = p.name, p.type

    local desc = p.classvar and fmt('See |%s|.', cfg.fn_helptag_fmt(p)) or p.desc

    local fnm = p.kind == 'operator' and fmt('op(%s)', nm) or fmt_field_name(nm)
    local pnm = fmt('      • %-' .. indent .. 's', fnm)

    if ty then
      local pty = render_type(ty, generics, default)

      if desc then
        table.insert(ret, pnm)
        if #pty > TEXT_WIDTH - indent then
          vim.list_extend(ret, { ' ', pty, '\n' })
          table.insert(ret, md_to_vimdoc(desc, 9 + indent, 9 + indent, TEXT_WIDTH, true))
        else
          desc = fmt('%s %s', pty, desc)
          table.insert(ret, md_to_vimdoc(desc, 1, 9 + indent, TEXT_WIDTH, true))
        end
      else
        table.insert(ret, fmt('%s %s\n', pnm, pty))
      end
    else
      if desc then
        table.insert(ret, pnm)
        table.insert(ret, md_to_vimdoc(desc, 1, 9 + indent, TEXT_WIDTH, true))
      end
    end
  end

  return table.concat(ret)
end

--- @param class nvim.luacats.parser.class
--- @param classes table<string,nvim.luacats.parser.class>
--- @param hidden_fields? table<string,table<string,true>>
--- @param cfg nvim.gen_vimdoc.Config
local function render_class(class, classes, hidden_fields, cfg)
  if class.access or class.nodoc or class.inlinedoc then
    return
  end

  local ret = {} --- @type string[]

  -- Plaintext name + helptag, like a function signature. |help-tag-heading|
  -- Example:
  --        vim.Diagnostic <whitespace> *vim.Diagnostic*
  local tag = helptags(class.name, cfg)
  local pad = (' '):rep(math.max(2, TEXT_WIDTH - #class.name - #tag))
  table.insert(ret, fmt('%s%s%s\n', class.name, pad, tag))

  if class.parent then
    local txt = fmt('Extends: |%s|', class.parent)
    if cfg.text_xform then
      txt = cfg.text_xform(txt)
    end
    table.insert(ret, md_to_vimdoc(txt, INDENTATION, INDENTATION, TEXT_WIDTH))
    table.insert(ret, '\n')
  end

  if class.desc then
    table.insert(ret, md_to_vimdoc(class.desc, INDENTATION, INDENTATION, TEXT_WIDTH))
  end

  local class_hidden = hidden_fields and hidden_fields[class.name]
  local fields = class.fields
  if class_hidden then
    fields = vim.tbl_filter(function(field)
      return not class_hidden[field.name]
    end, fields)
  end

  util.sort_by_key(fields, 'name')

  local fields_txt = render_fields_or_params(fields, nil, classes, cfg)
  if not fields_txt:match('^%s*$') then
    table.insert(ret, '\n    Fields: ~\n')
    table.insert(ret, fields_txt)
  end
  table.insert(ret, '\n')

  return table.concat(ret)
end

--- @param classes table<string,nvim.luacats.parser.class>
--- @param funs nvim.luacats.parser.fun[]
--- @param cfg nvim.gen_vimdoc.Config
local function render_classes(classes, funs, cfg)
  local ret = {} --- @type string[]
  -- Hide `.` members of returned class-modules from class Fields;
  -- they render as module functions.
  local hidden_fields = {} --- @type table<string,table<string,true>>
  for _, fun in ipairs(funs) do
    if is_module_fun(fun) and fun.class then
      hidden_fields[fun.class] = hidden_fields[fun.class] or {}
      hidden_fields[fun.class][fun.name] = true
    end
  end

  for _, class in vim.spairs(classes) do
    ret[#ret + 1] = render_class(class, classes, hidden_fields, cfg)
  end

  return table.concat(ret)
end

--- @param fun nvim.luacats.parser.fun
--- @param cfg nvim.gen_vimdoc.Config
local function render_fun_header(fun, cfg)
  local args = {} --- @type string[]
  for _, p in ipairs(fun.params or {}) do
    if p.name ~= 'self' or fun.member_sep ~= ':' then
      args[#args + 1] = fmt_field_name(p.name)
    end
  end

  local nm = fun.name
  if fun.classvar and not is_module_fun(fun) then
    nm = fmt('%s%s%s', fun.classvar, fun.member_sep or ':', nm)
  end
  if nm == 'vim.bo' then
    nm = 'vim.bo[{bufnr}]'
  end
  if nm == 'vim.wo' then
    nm = 'vim.wo[{winid}][{bufnr}]'
  end

  local proto = fun.table and nm or nm .. '(' .. table.concat(args, ', ') .. ')'

  local tag = helptags(cfg.fn_helptag_fmt(fun), cfg)

  local pad = math.max(2, TEXT_WIDTH - #proto - #tag)
  return ('%s%s%s'):format(proto, (' '):rep(pad), tag)
end

--- @param returns nvim.luacats.parser.return[]
--- @param generics? table<string,string>
--- @param classes? table<string,nvim.luacats.parser.class>
--- @return string?
local function render_returns(returns, generics, classes)
  local ret = {} --- @type string[]

  if #returns == 1 and returns[1].type == 'nil' then
    return
  end

  if #returns > 1 then
    table.insert(ret, '    Return (multiple): ~\n')
  elseif #returns == 1 and next(returns[1]) then
    table.insert(ret, '    Return: ~\n')
  end

  local prefix = #returns > 1 and '      • ' or '        '
  for _, p in ipairs(returns) do
    inline_type(p, classes)
    local rnm, ty, desc = p.name, p.type, p.desc

    local blk = {} --- @type string[]
    if ty then
      blk[#blk + 1] = render_type(ty, generics)
    end
    blk[#blk + 1] = rnm
    blk[#blk + 1] = desc

    ret[#ret + 1] = prefix .. md_to_vimdoc(table.concat(blk, ' '), 0, 8, TEXT_WIDTH, true)
  end

  return table.concat(ret)
end

--- @param fun nvim.luacats.parser.fun
--- @param classes table<string,nvim.luacats.parser.class>
--- @param cfg nvim.gen_vimdoc.Config
local function render_fun(fun, classes, cfg)
  if fun.access or fun.deprecated or fun.nodoc then
    return
  end

  if cfg.fn_name_pat and not fun.name:match(cfg.fn_name_pat) then
    return
  end

  if not fun.name then
    error(('fun.name is nil, check fn_xform(). fun: %s'):format(vim.inspect(fun)))
  end

  if vim.startswith(fun.name, '_') or fun.name:find('[:.]_') then
    return
  end

  local internal = vim.startswith(fun.name, 'nvim__')
  local ret = {} --- @type string[]

  table.insert(ret, render_fun_header(fun, cfg))
  table.insert(ret, '\n')

  if internal or fun.since then
    local since = assert(tonumber(fun.since or (internal and 0)), 'invalid @since on ' .. fun.name)
    local nvim_api = false and nvim_api_info()
    _ = nvim_api -- Disable prerelease "WARNING" doc, in preparation for upcoming release.

    if
      internal or since == 0 --[[or (nvim_api.prerelease and since == nvim_api.level)]]
    then
      -- Experimental = (since==0 or current prerelease)
      local s = 'WARNING: This feature is experimental/unstable.'
      table.insert(ret, md_to_vimdoc(s, INDENTATION, INDENTATION, TEXT_WIDTH))
      table.insert(ret, '\n')
    end
    if since > 0 then
      local v = assert(util.version_level[since], 'invalid @since on ' .. fun.name)
      fun.attrs = fun.attrs or {}
      table.insert(fun.attrs, fmt('Since: %s', v))
    end
  end

  if fun.desc then
    table.insert(ret, md_to_vimdoc(fun.desc, INDENTATION, INDENTATION, TEXT_WIDTH))
  end

  if fun.notes then
    table.insert(ret, '\n    Note: ~\n')
    for _, p in ipairs(fun.notes) do
      table.insert(ret, '      • ' .. md_to_vimdoc(p.desc, 0, 8, TEXT_WIDTH, true))
    end
  end

  if fun.attrs then
    table.insert(ret, '\n    Attributes: ~\n')
    local prefix = #fun.attrs > 1 and '      • ' or '        '
    for _, attr in ipairs(fun.attrs) do
      local attr_str = ({
        textlock = 'not allowed when |textlock| is active',
        fast = '|api-fast|',
        remote_only = '|RPC| only',
        lua_only = 'Lua |vim.api| only',
      })[attr] or attr
      table.insert(ret, fmt('%s%s\n', prefix, attr_str))
    end
  end

  if fun.params and #fun.params > 0 then
    local params = vim.tbl_filter(function(p)
      return p.name ~= 'self' or fun.member_sep ~= ':'
    end, fun.params)
    local param_txt = render_fields_or_params(params, fun.generics, classes, cfg)
    if not param_txt:match('^%s*$') then
      table.insert(ret, '\n    Parameters: ~\n')
      ret[#ret + 1] = param_txt
    end
  end

  if fun.overloads then
    table.insert(ret, '\n    Overloads: ~\n')
    for _, p in ipairs(fun.overloads) do
      table.insert(ret, fmt('      • `%s`\n', p))
    end
  end

  if fun.returns then
    local txt = render_returns(fun.returns, fun.generics, classes)
    if txt and not txt:match('^%s*$') then
      table.insert(ret, '\n')
      ret[#ret + 1] = txt
    end
  end

  if fun.see then
    table.insert(ret, '\n    See also: ~\n')
    for _, p in ipairs(fun.see) do
      table.insert(ret, '      • ' .. md_to_vimdoc(p.desc, 0, 8, TEXT_WIDTH, true))
    end
  end

  table.insert(ret, '\n')
  return table.concat(ret)
end

--- @param briefs string[]
--- @param cfg nvim.gen_vimdoc.Config
local function render_briefs(briefs, cfg)
  local ret = {} --- @type string[]

  for _, b in ipairs(briefs) do
    if cfg.text_xform then
      b = cfg.text_xform(b)
    end
    if cfg.brief_xform then
      b = cfg.brief_xform(b)
    end
    ret[#ret + 1] = b
  end

  return ret
end

--- @param funs nvim.luacats.parser.fun[]
--- @param classes table<string,nvim.luacats.parser.class>
--- @param cfg nvim.gen_vimdoc.Config
local function render_funs(funs, classes, cfg)
  local ret = {} --- @type string[]

  for _, f in ipairs(funs) do
    if cfg.fn_xform then
      cfg.fn_xform(f)
    end

    if f.deprecated and not f.access and not f.nodoc and not f.classvar then
      local fullname = f.name or ''
      if fullname:match('^nvim_') then
        -- C API: prefix with `vim.api.`
        fullname = 'vim.api.' .. fullname
      elseif not fullname:match('^vim%.') and f.module then
        -- lsp / diagnostic / treesitter: fn_xform didn't prefix, do it here
        fullname = f.module .. '.' .. fullname
      end

      if fullname:match('^vim%.') then
        deprecated_fns[fullname] = true
      end
    end
    ret[#ret + 1] = render_fun(f, classes, cfg)
  end

  -- Sort via prototype. Experimental API functions ("nvim__") sort last.
  table.sort(ret, function(a, b)
    local a1 = ('\n' .. a):match('\n[a-zA-Z_][^\n]+\n')
    local b1 = ('\n' .. b):match('\n[a-zA-Z_][^\n]+\n')

    local a1__ = a1:find('^%s*nvim__') and 1 or 0
    local b1__ = b1:find('^%s*nvim__') and 1 or 0
    if a1__ ~= b1__ then
      return a1__ < b1__
    end

    return a1:lower() < b1:lower()
  end)

  return table.concat(ret)
end

--- @return string
local function get_script_path()
  local str = debug.getinfo(2, 'S').source:gsub('^@', '')
  return str:match('(.*[/\\])') or './'
end

local script_path = get_script_path()
local base_dir = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(script_path)))

local function delete_lines_below(doc_file, tokenstr)
  local lines = {} --- @type string[]
  local found = false
  for line in io.lines(doc_file) do
    if line:find(vim.pesc(tokenstr)) then
      found = true
      break
    end
    lines[#lines + 1] = line
  end
  if not found then
    error(fmt('not found: %s in %s', tokenstr, doc_file))
  end
  lines[#lines] = nil
  local fp = assert(io.open(doc_file, 'w'))
  fp:write(table.concat(lines, '\n'))
  fp:write('\n')
  fp:close()
end

--- @param x string
local function mktitle(x)
  if x == 'ui' then
    return 'UI'
  end
  return x:sub(1, 1):upper() .. x:sub(2)
end

--- @class nvim.gen_vimdoc.Section
--- @field name string
--- @field title string
--- @field help_tag string
--- @field funs_txt string
--- @field classes_txt string
--- @field briefs string[]

--- @param filename string
--- @param cfg nvim.gen_vimdoc.Config
--- @param briefs string[]
--- @param funs_txt string
--- @param classes_txt string
--- @return nvim.gen_vimdoc.Section?
local function make_section(filename, cfg, briefs, funs_txt, classes_txt)
  local sectname = filename
  if cfg.section_order then
    -- For file-based sections, e.g. 'autocmd.c' -> 'Autocmd'.
    sectname = mktitle(filename:match('(.*)%.[a-z]+') or filename)
  end
  sectname = cfg.section_name and cfg.section_name[filename] or sectname

  -- section tag: e.g., "*api-autocmd*"
  local help_tags = helptags(cfg.helptag_fmt(sectname), cfg)

  if funs_txt == '' and classes_txt == '' and #briefs == 0 then
    return
  end

  return {
    name = sectname,
    title = cfg.section_fmt and cfg.section_fmt(sectname) or sectname,
    help_tag = help_tags,
    funs_txt = funs_txt,
    classes_txt = classes_txt,
    briefs = briefs,
  }
end

--- @param section nvim.gen_vimdoc.Section
local function render_section(section)
  local doc = {} --- @type string[]

  if not section.title then
    error(('section.title is nil, check section_fmt(). section: %s'):format(vim.inspect(section)))
  end

  doc[#doc + 1] = string.rep('=', TEXT_WIDTH)
    .. '\n'
    .. align_tags(TEXT_WIDTH)(section.title .. ' ' .. section.help_tag)

  if next(section.briefs) then
    local briefs_txt = {} --- @type string[]
    for _, b in ipairs(section.briefs) do
      briefs_txt[#briefs_txt + 1] = md_to_vimdoc(b, 0, 0, TEXT_WIDTH)
    end

    local sdoc = table.concat(briefs_txt, '\n')
    if sdoc:find('[^%s]') then
      doc[#doc + 1] = sdoc
    end
  end

  if section.classes_txt ~= '' then
    table.insert(doc, (section.classes_txt:gsub('\n+$', '\n')))
  end

  if section.funs_txt ~= '' then
    table.insert(doc, section.funs_txt)
  end

  return table.concat(doc, '\n\n')
end

local parsers = {
  lua = luacats_parser.parse,
  c = cdoc_parser.parse,
  h = cdoc_parser.parse,
}

--- @param files string[]
local function expand_files(files)
  for k, f in pairs(files) do
    if vim.fn.isdirectory(f) == 1 then
      table.remove(files, k)
      for path, ty in vim.fs.dir(f) do
        if ty == 'file' then
          table.insert(files, vim.fs.joinpath(f, path))
        end
      end
    end
  end
end

--- @param classes table<string,nvim.luacats.parser.class>
--- @return string?
local function find_module_class(classes, modvar)
  for nm, cls in pairs(classes) do
    local _, field = next(cls.fields or {})
    if cls.desc and field and field.classvar == modvar then
      return nm
    end
  end
end

--- Add callable exports and inherited module functions under their public names.
--- E.g. `M.semaphore = require('vim.async._semaphore')` in vim.async exposes
--- that module's returned `new_semaphore` function as `vim.async.semaphore()`.
--- A callable table uses its module name: vim.inspect's `__call` => `vim.inspect()`.
--- @param modules table<string,nvim.luacats.parser.module>
local function expand_module_docs(modules)
  local exports = {} --- @type table<nvim.luacats.parser.module,string[]>
  for _, module in pairs(modules) do
    local documented = {} --- @type table<string,true>
    for _, fun in ipairs(module.funs) do
      if fun.modvar == module.modvar and (not fun.classvar or fun.classvar == module.modvar) then
        documented[fun.name] = true
      end
    end
    for name, imported in pairs(module.imports) do
      local public_name = module.name .. '.' .. name
      if not documented[name] and not ('.' .. public_name):find('%._') then
        exports[imported] = exports[imported] or {}
        table.insert(exports[imported], public_name)
      end
    end
  end

  for name, module in pairs(modules) do
    -- E.g. new_semaphore becomes vim.async.semaphore through a require() binding.
    -- Otherwise, use the public module path (vim.inspect for its __call).
    if module.callable and (exports[module] or not ('.' .. name):find('%._')) then
      for _, public_name in ipairs(exports[module] or { name }) do
        local fun = vim.deepcopy(module.callable)
        fun.module, fun.name = public_name:match('^(.*)%.([^.]+)$')
        fun.name = fun.name or public_name
        module.funs[#module.funs + 1] = fun
      end
    end
  end

  -- `@class vim.async: vim.async._core` makes `vim.async._core.run()` => `vim.async.run()`.
  -- Copy inherited functions under the public module name, keeping nearer declarations.
  local hidden = {} --- @type table<nvim.luacats.parser.fun,true>
  for _, module in pairs(modules) do
    if module.class and not ('.' .. module.name):find('%._') then
      local names = {} --- @type table<string,true>
      local seen = {} --- @type table<nvim.luacats.parser.module,true>
      local source = module
      while source and not seen[source] do
        seen[source] = true
        for _, fun in ipairs(source.funs) do
          if fun.class == source.class.name and fun.member_sep == '.' then
            if
              source ~= module
              and not names[fun.name]
              and not fun.nodoc
              and not fun.access
              and fun.name:sub(1, 1) ~= '_'
            then
              local inherited = vim.deepcopy(fun)
              inherited.module, inherited.class = module.name, module.class.name
              inherited.modvar, inherited.classvar = module.modvar, module.modvar
              module.funs[#module.funs + 1] = inherited
            end
            if source ~= module and ('.' .. source.name):find('%._') then
              hidden[fun] = true
            end
            -- Include functions already inherited by the source module.
            names[fun.name] = true
          end
        end
        -- A nearer declaration shadows ancestors, including non-function fields.
        for _, field in ipairs(source.class.fields) do
          names[field.name] = true
        end
        for name in pairs(source.assignments) do
          names[name] = true
        end
        source = source.parent
      end
    end
  end
  -- Delay hiding until all modules have inherited the original documentation.
  for fun in pairs(hidden) do
    fun.nodoc = true
  end
end

--- @param cfg nvim.gen_vimdoc.Config
local function gen_target(cfg)
  cfg.fn_helptag_fmt = cfg.fn_helptag_fmt or fn_helptag_fmt_common
  print('Target:', cfg.filename)
  local sections = {} --- @type nvim.gen_vimdoc.Section[]
  local section_order = vim.list_slice(cfg.section_order or {})

  expand_files(cfg.files)

  --- @type table<string,[table<string,nvim.luacats.parser.class>, nvim.luacats.parser.fun[], string[]]>
  local file_results = {}

  --- @type table<string,nvim.luacats.parser.class>
  local all_classes = {}

  --- @type table<string,nvim.luacats.parser.module>
  local modules = {}

  --- @type table<string,[table<string,nvim.luacats.parser.class>, nvim.luacats.parser.fun[], string[]]>
  local files_by_name = {}

  --- First pass so we can collect all classes and module exports.
  for _, f in vim.spairs(cfg.files) do
    local ext = f:match('%.([^.]+)$')
    local parser = parsers[ext]
    if parser then
      local classes, funs, briefs, _, module, source_sections =
        parser(f, { sections = not cfg.section_order })
      file_results[f] = { classes, funs, briefs }
      for _, section in ipairs(source_sections or {}) do
        assert(not files_by_name[section.name], 'duplicate section: ' .. section.name)
        section_order[#section_order + 1] = section.name
        files_by_name[section.name] = { section.classes, section.funs, section.briefs }
      end
      all_classes = vim.tbl_extend('error', all_classes, classes)
      if module then
        modules[module.name] = module
      end
    end
  end

  luacats_parser.resolve_modules(modules)
  expand_module_docs(modules)

  for f, r in vim.spairs(file_results) do
    local classes, funs, briefs = r[1], r[2], r[3]

    if cfg.lint ~= false and not f:find('ui_events%.in%.h$') then -- TODO(justinmk): also lint UI events.
      lint.lint_names(f, funs, nil, classes)
      lint.lint_quasi_keysets(f, funs)
    end

    if cfg.text_xform then
      local function transform(obj)
        for key, value in pairs(obj) do
          if key == 'desc' and type(value) == 'string' then
            obj[key] = cfg.text_xform(value)
          elseif type(value) == 'table' then
            transform(value)
          end
        end
      end
      transform(classes)
      transform(funs)
    end

    local mod_cls_nm = find_module_class(classes, 'M')
    if mod_cls_nm then
      local mod_cls = classes[mod_cls_nm]
      classes[mod_cls_nm] = nil
      -- If the module documentation is present, add it to the briefs
      -- so it appears at the top of the section.
      briefs[#briefs + 1] = mod_cls.desc
    end

    print('    Processing file:', f)

    -- FIXME: Using basenames will confuse `_meta/protocol.lua` with `protocol.lua`
    files_by_name[vim.fs.basename(f)] = r
  end

  for _, entry in ipairs(section_order) do
    local files = type(entry) == 'table' and entry or { entry }
    local classes = {} --- @type table<string,nvim.luacats.parser.class>
    local funs = {} --- @type nvim.luacats.parser.fun[]
    local briefs = {} --- @type string[]
    for _, f in ipairs(files) do
      local r = files_by_name[f]
      if r then
        classes = vim.tbl_extend('error', classes, r[1])
        vim.list_extend(funs, r[2])
        vim.list_extend(briefs, r[3])
      end
    end
    sections[#sections + 1] = make_section(
      files[1],
      cfg,
      render_briefs(briefs, cfg),
      render_funs(funs, all_classes, cfg),
      render_classes(classes, funs, cfg)
    )
  end

  local first_section_tag = sections[1].help_tag
  local docs = {} --- @type string[]
  for _, section in ipairs(sections) do
    print(fmt("    Rendering section: '%s'", section.title))
    docs[#docs + 1] = render_section(section)
  end

  table.insert(
    docs,
    fmt(' vim:tw=78:ts=8:sw=%d:sts=%d:et:ft=help:norl:\n', INDENTATION, INDENTATION)
  )

  local doc_file = vim.fs.joinpath(base_dir, 'runtime', 'doc', cfg.filename)

  if vim.uv.fs_stat(doc_file) then
    delete_lines_below(doc_file, first_section_tag)
  end

  local fp = assert(io.open(doc_file, 'a'))
  fp:write(table.concat(docs, '\n'))
  fp:close()
end

local function gen_deprecated()
  local out_path = vim.fs.joinpath(base_dir, 'runtime/lua/vim/_meta/deprecated.gen.lua')

  local fp = assert(io.open(out_path, 'w'))
  fp:write('-- Generated by gen_vimdoc.lua from @deprecated annotations.\n')
  fp:write('-- DO NOT EDIT.\n\n')
  fp:write('return ' .. vim.inspect(deprecated_fns) .. '\n')
  fp:close()

  print(fmt('Wrote %s (%d entries)', out_path, vim.tbl_count(deprecated_fns)))
end

local function run()
  for _, cfg in vim.spairs(config) do
    gen_target(cfg)
  end
  gen_deprecated()
end

run()
