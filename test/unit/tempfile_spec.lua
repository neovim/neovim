local t = require('test.unit.testutil')
local describe, before_each = t.describe, t.before_each
local itp = t.gen_itp(t.it)

local eq = t.eq
local neq = t.neq
local cimport = t.cimport
local child_call_once = t.child_call_once
local child_cleanup_once = t.child_cleanup_once

local lib = cimport('./src/nvim/os/os.h', './src/nvim/os/fs.h', './src/nvim/fileio.h')

describe('tempfile related functions', function()
  before_each(function()
    local function vim_deltempdir()
      lib.vim_deltempdir()
    end
    child_call_once(vim_deltempdir)
    child_cleanup_once(vim_deltempdir)
  end)

  local vim_gettempdir = function()
    return t.ffi.string(lib.vim_gettempdir())
  end

  describe('vim_gettempdir', function()
    itp('returns path to Nvim own temp directory', function()
      local dir = vim_gettempdir()
      t.ok(dir ~= nil and dir:len() > 0)
      -- os_file_is_writable returns 2 for a directory which we have rights
      -- to write into.
      eq(2, lib.os_file_is_writable(t.to_cstr(dir)))
      for entry in vim.fs.dir(dir) do
        t.ok(entry == '.' or entry == '..')
      end
    end)

    itp('returns the same directory on each call', function()
      eq(vim_gettempdir(), vim_gettempdir())
    end)
  end)

  itp('keeps a temp directory handed off during restart', function()
    local dir = vim_gettempdir()
    local file = t.ffi.string(lib.vim_tempname())
    t.write_file(file, 'contents')

    lib.vim_keep_tempdir(t.to_cstr(dir:sub(1, -2)))
    lib.vim_deltempdir()
    local contents = t.read_file(file)
    vim.fs.rm(dir, { recursive = true, force = true })
    eq('contents', contents)

    local next_dir = vim_gettempdir()
    neq(dir, next_dir)
    lib.vim_deltempdir()
    eq(nil, vim.uv.fs_stat(next_dir))
  end)

  itp('removes only empty inherited temp directories with matching identities', function()
    t.skip(t.is_os('win'), 'Windows does not inherit temp directories')
    local ffi = t.ffi
    local root = assert(vim.uv.fs_mkdtemp(vim_gettempdir() .. 'handoff-XXXXXX'))
    local empty, replaced, nonempty = root .. '/empty', root .. '/replaced', root .. '/nonempty'
    local entries, strings, items = {}, {}, ffi.new('Object[3]')
    for i, dir in ipairs({ empty, replaced, nonempty }) do
      assert(vim.uv.fs_mkdir(dir, 448))
      strings[i] = t.to_cstr(dir)
      local info = ffi.new('FileInfo[1]')
      t.ok(lib.os_fileinfo_link(strings[i], info))
      local entry = ffi.new('Object[3]')
      entry[0].type = lib.kObjectTypeString
      entry[0].data.string = { strings[i], #dir }
      entry[1].type = lib.kObjectTypeInteger
      entry[1].data.integer = info[0].stat.st_dev
      entry[2].type = lib.kObjectTypeInteger
      entry[2].data.integer = info[0].stat.st_ino
      entries[i] = entry
      items[i - 1].type = lib.kObjectTypeArray
      items[i - 1].data.array = { 3, 3, entry }
    end
    lib.vim_adopt_restart_tempdirs(ffi.new('Array', { 3, 3, items }))

    assert(vim.uv.fs_rename(replaced, replaced .. '.original'))
    assert(vim.uv.fs_mkdir(replaced, 448))
    t.write_file(nonempty .. '/user-file', 'contents')
    lib.vim_clear_restart_tempdirs(false)

    eq(nil, vim.uv.fs_stat(empty))
    eq('directory', assert(vim.uv.fs_stat(replaced)).type)
    eq('contents', t.read_file(nonempty .. '/user-file'))
  end)

  describe('vim_tempname', function()
    local vim_tempname = function()
      return t.ffi.string(lib.vim_tempname())
    end

    itp('generate name of non-existing file', function()
      local file = vim_tempname()
      assert(file)
      assert(not lib.os_path_exists(file))
    end)

    itp('generate different names on each call', function()
      neq(vim_tempname(), vim_tempname())
    end)

    itp('generate file name in Nvim own temp directory', function()
      local dir = vim_gettempdir()
      local file = vim_tempname()
      eq(dir, string.sub(file, 1, string.len(dir)))
    end)
  end)
end)
