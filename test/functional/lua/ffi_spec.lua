local t = require('test.testutil')
local n = require('test.functional.testnvim')()

local describe, it, before_each, pending = t.describe, t.it, t.before_each, t.pending
local eq, matches = t.eq, t.matches
local exec_lua = n.exec_lua
local clear = n.clear

before_each(clear)

describe('ffi.cdef', function()
  it('can use wgvim core functions', function()
    if not exec_lua("return pcall(require, 'ffi')") then
      pending('N/A: missing LuaJIT FFI')
    end

    eq(
      12,
      exec_lua(function()
        local ffi = require('ffi')

        ffi.cdef [[
        typedef struct window_S win_T;
        int win_col_off(win_T *wp);
        extern win_T *curwin;
      ]]

        vim.cmd('set number numberwidth=4 signcolumn=yes:4')

        return ffi.C.win_col_off(ffi.C.curwin)
      end)
    )

    eq(
      20,
      exec_lua(function()
        local ffi = require('ffi')

        ffi.cdef [[
        typedef struct {} stl_hlrec_t;
        typedef struct {} StlClickRecord;
        typedef struct {} statuscol_T;
        typedef struct {} Error;
        typedef struct {
          char *data;
          size_t size;
        } CharBuf;

        win_T *find_window_by_handle(int Window, Error *err);

        int build_stl_str_hl(
          win_T *wp,
          CharBuf out,
          char *fmt,
          int opt_idx,
          int opt_scope,
          int fillchar,
          int maxwidth,
          stl_hlrec_t **hltab,
          size_t *hltab_len,
          StlClickRecord **tabtab,
          statuscol_T *scp
        );
      ]]

        local out = ffi.new('char[1024]')
        return ffi.C.build_stl_str_hl(
          ffi.C.find_window_by_handle(0, ffi.new('Error')),
          ffi.new('CharBuf', { out, ffi.sizeof(out) }),
          ffi.cast('char*', 'StatusLineOfLength20'),
          -1,
          0,
          0,
          0,
          nil,
          nil,
          nil,
          nil
        )
      end)
    )

    -- Check that extern symbols are exported and accessible
    eq(
      true,
      exec_lua(function()
        local ffi = require('ffi')

        ffi.cdef('uint64_t display_tick;')

        return ffi.C.display_tick >= 0
      end)
    )
  end)
end)

describe('wgvim: native code', function()
  it('the ffi library is not in the build', function()
    matches(
      "the LuaJIT 'ffi' library is disabled",
      exec_lua("return select(2, pcall(require, 'ffi'))")
    )
    -- Not only hidden: a LuaJIT with the library also knows C numbers such as 1LL.
    eq(true, exec_lua("return loadstring('return 1LL') == nil"))
    eq(1, exec_lua("return loadstring('return 1')()"))
  end)

  it('native Lua modules are not loaded', function()
    matches(
      'loading native Lua modules %(%.so%) is disabled',
      exec_lua("return select(2, pcall(package.loadlib, '/usr/lib/x.so', 'luaopen_x'))")
    )
    eq('', exec_lua('return package.cpath'))
  end)

  it('$GCONV_PATH set by a script does not change where iconv() finds converters', function()
    t.skip(t.is_os('win') or t.is_os('mac'), 'N/A: glibc')
    -- glibc would read the directory's "gconv-modules" and load the shared objects that it
    -- names. An alias needs no shared object and shows the same thing: whether it was read.
    local dir = t.tmpname(false)
    t.mkdir(dir)
    t.write_file(dir .. '/gconv-modules', 'alias WGVIMTEST// ISO-8859-1//\n')
    local r = exec_lua(function(d)
      vim.env.GCONV_PATH = d
      return { vim.iconv('abc', 'utf-8', 'WGVIMTEST'), vim.iconv('abc', 'utf-8', 'latin1') }
    end, dir)
    n.rmdir(dir)
    eq({ vim.NIL, 'abc' }, r)
    -- Set before wgvim starts, it is the user's own and is used.
    t.mkdir(dir)
    t.write_file(dir .. '/gconv-modules', 'alias WGVIMTEST// ISO-8859-1//\n')
    clear({ env = { GCONV_PATH = dir } })
    eq('abc', exec_lua("return vim.iconv('abc', 'utf-8', 'WGVIMTEST')"))
    n.rmdir(dir)
  end)
end)
