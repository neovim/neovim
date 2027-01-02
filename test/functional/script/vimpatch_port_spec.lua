local t = require('test.testutil')
local n = require('test.functional.testnvim')()

local describe, it, before_each, after_each = t.describe, t.it, t.before_each, t.after_each
local dedent = t.dedent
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

  --- @param name string Help file in Vim
  --- @param old string
  --- @param new string
  --- @param hunks string
  local function merge(name, old, new, hunks)
    run({ 'git', 'init', '--quiet', root })
    --- @param text string
    local function add(text)
      return vim.trim((run({ 'git', '-C', root, 'hash-object', '-w', '--stdin' }, text)))
    end
    local path = 'runtime/doc/' .. name
    write_file(
      root .. '/vim.patch',
      ('commit 123\n\ndiff --git a/%s b/%s\nindex %s..%s 100644\n--- a/%s\n+++ b/%s\n%s'):format(
        path,
        path,
        add(old),
        add(new),
        path,
        path,
        hunks
      )
    )
    return port('merge', root .. '/vim.patch', root)
  end

  it('merges text that is wrapped and marked up differently', function()
    local path = root .. '/runtime/doc/foo.txt'
    write_file(
      path,
      dedent([[
      *foo.txt*	Nvim

      The `:foo` command reads the file and shows the lines in a new window. Use
      `:bar` to close the window again.]])
    )
    local rest, log = merge(
      'foo.txt',
      dedent([[
      *foo.txt*	Last change: 2026 Jan 01

      		The ":foo" command reads the file and
      		shows the lines in a new window.  Use
      		":bar" to close the window again.
      ]]),
      dedent([[
      *foo.txt*	Last change: 2026 Jan 02

      		The ":foo" command reads the file and
      		shows all the matching lines in a new
      		window.  Use ":bar" to close the window
      		again.
      ]]),
      '@@ -1,5 +1,6 @@\n'
    )
    eq(
      dedent([[
      *foo.txt*	Nvim

      The `:foo` command reads the file and shows all the matching lines in a new
      window. Use `:bar` to close the window again.]]),
      read_file(path)
    )
    eq('commit 123\n\n', rest)
    t.matches('1 hunks merged, 0 skipped %(only whitespace%), 0 left', log)
  end)

  it('merges generated help files into the Lua source', function()
    local path = root .. '/src/nvim/options.lua'
    write_file(
      path,
      dedent([==[
      return {
        options = {
          {
            desc = [=[
              The number of lines to show in the foo window when it is opened.
            ]=],
            full_name = 'foolines',
          },
        },
      }
      ]==])
    )
    local old = dedent([[
    'foolines' 'fl'		number	(default 10)
    			global
    	The number of lines to show in the foo window when it is opened.
    ]])
    local tag = "\n						*'foomode'* *'fm'*\n"
    merge('options.txt', old .. tag, old .. '\n	Use zero to hide it.\n' .. tag, '@@ -1,5 +1,7 @@\n')
    eq(
      dedent([==[
      return {
        options = {
          {
            desc = [=[
              The number of lines to show in the foo window when it is opened.

              Use zero to hide it.
            ]=],
            full_name = 'foolines',
          },
        },
      }
      ]==]),
      read_file(path)
    )
  end)

  it('skips whitespace, and keeps what it cannot merge', function()
    local path = root .. '/runtime/doc/foo.txt'
    local text = 'The text in this file is not the same as the text in Vim.\n'
    write_file(path, text)
    local old = 'First line.\n\nThe text in this file	is not the same.\n\n'
      .. 'Some other text that only Vim has.\n'
    local hunk = '@@ -5,1 +5,1 @@\n-Some other text that only Vim has.\n'
      .. '+Some new text that only Vim has.\n'
    local rest, log =
      merge('foo.txt', old, (old:gsub('\t', ' '):gsub('other', 'new')), '@@ -3,1 +3,1 @@\n' .. hunk)
    eq(text, read_file(path))
    eq(hunk, rest:match('@@.*'))
    t.matches('0 hunks merged, 1 skipped %(only whitespace%), 1 left', log)
  end)
end)
