local t = require('test.testutil')
local n = require('test.functional.testnvim')()

local describe, it, before_each, after_each = t.describe, t.it, t.before_each, t.after_each
local eq = t.eq
local read_file = t.read_file
local write_file = t.write_file

describe('vimpatch_port.lua', function()
  local root --- @type string

  before_each(function()
    root = t.tmpname(false)
    for _, dir in ipairs({ '', '/scripts', '/runtime', '/runtime/doc', '/src', '/src/nvim' }) do
      t.mkdir(root .. dir)
    end
    write_file(root .. '/scripts/vimpatch_port.lua', read_file('scripts/vimpatch_port.lua'))
  end)

  after_each(function()
    n.rmdir(root)
  end)

  --- @param cmd string[]
  --- @param stdin? string
  local function run(cmd, stdin)
    local result = vim.system(cmd, { stdin = stdin }):wait()
    eq(0, result.code, result.stderr)
    return result.stdout, result.stderr
  end

  --- @param ... string
  local function port(...)
    return run({ n.nvim_prog, '--clean', '-l', root .. '/scripts/vimpatch_port.lua', ... })
  end

  it('renames files', function()
    --- @param path string
    local function file(path)
      return ('diff --git a/%s b/%s\n--- a/%s\n+++ b/%s\n'):format(path, path, path, path)
        .. '@@ -1,2 +1,2 @@\n foo\n-bar\n+baz\n'
    end
    local message = 'commit 123\n\n    Change a/src/edit.c\n\n'
    local path = root .. '/vim.patch'
    write_file(
      path,
      table.concat({
        message,
        file('src/edit.c'),
        file('src/ops.c'),
        file('src/testdir/test_edit.vim'),
        file('runtime/doc/builtin.txt'),
        'diff --git a/src/a.c b/src/term.c\nrename from src/a.c\nrename to src/term.c\n',
      })
    )
    port('rename', path)
    eq(
      table.concat({
        message,
        file('src/nvim/insert.c'),
        file('src/nvim/ops.c'),
        file('test/old/testdir/test_edit.vim'),
        file('runtime/doc/vimfn.txt'),
        'diff --git a/src/nvim/a.c b/src/nvim/keycodes.c\n'
          .. 'rename from src/nvim/a.c\nrename to src/nvim/keycodes.c\n',
      }),
      read_file(path)
    )
  end)
end)
