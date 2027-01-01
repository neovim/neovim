local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local Screen = require('test.functional.ui.screen')

local describe, it, before_each = t.describe, t.it, t.before_each
local api = n.api
local command = n.command
local eq = t.eq
local exec_lua = n.exec_lua
local feed = n.feed
local pcall_err = t.pcall_err

describe(':substitute with a treesitter scope', function()
  before_each(function()
    n.clear()
    command('set filetype=c')
  end)

  --- Runs `cmd` on `lines`.
  local function check(cmd, lines, expected)
    api.nvim_buf_set_lines(0, 0, -1, true, lines)
    command(cmd)
    eq(expected, api.nvim_buf_get_lines(0, 0, -1, true), cmd)
  end

  local code = { 'foo; // foo foo', '/* foo', 'foo */ foo; foo;' }

  it('replaces matches inside or outside of a capture', function()
    check('%s/foo/X/g@comment', code, { 'foo; // X X', '/* X', 'X */ foo; foo;' })
    check('%s/foo/X/g!@comment', code, { 'X; // foo foo', '/* foo', 'foo */ X; X;' })
    -- Partially inside.
    check('%s/; .*foo/X/e@comment', code, code)
    check('%s/; .*foo/X/!@comment', code, { code[1], code[2], 'foo */ fooX;' })
  end)

  it('works with other flags, count, "|" and comments', function()
    check('1s/FOO/X/gi@comment 2 | 3s/foo/Y/!@comment " foo', code, {
      'foo; // X X',
      '/* X',
      'foo */ Y; foo;',
    })
    -- :&& keeps the flags and the scope.
    check(
      '1s/foo/X/g@comment | 2&& | 3&&!@comment',
      code,
      { 'foo; // X X', '/* X', 'foo */ X; X;' }
    )
    check('1s/foo/X/g@comment | 3&g', code, { 'foo; // X X', '/* foo', 'X */ X; X;' })
    -- Also after a recursive :substitute.
    check([[1s/foo/\=execute('2s#foo##gn!@string')[1:0]/g@comment | 3&&]], code, {
      'foo; //  ',
      '/* foo',
      ' */ foo; foo;',
    })
  end)

  it('works with :g', function()
    check(
      [[g/foo/s//X\rX/@comment]],
      code,
      { 'foo; // X', 'X foo', '/* X', 'X', 'X', 'X */ foo; foo;' }
    )
  end)

  it('is not used by :&& after joining lines with :s/\\n//', function()
    check('1s/foo/X/@comment', { '// foo', 'a;', 'b;', 'c;' }, { '// X', 'a;', 'b;', 'c;' })
    command([[2s/\n//]])
    command('2&&')
    eq({ '// X', 'a;b;c;' }, api.nvim_buf_get_lines(0, 0, -1, true))
  end)

  it('works with multi-line, empty and "\\zs" matches', function()
    check([[%s/a\n\=/X\rYYYYYY/g@comment]], { '/* a', 'b */ a /* a a */' }, {
      '/* X',
      'YYYYYYb */ a /* X',
      'YYYYYY X',
      'YYYYYY */',
    })
    check('%s/$/./@comment', { 'a; // a', 'a;' }, { 'a; // a.', 'a;' })
    check([[s/\(^.*\)\=\zsfoo/X/!@comment]], { 'a = foo; // foo' }, { 'a = X; // foo' })
    -- The match ends or starts below the range.
    check([[1s/;\n\//X/e!@comment]], { 'a;', '// a' }, { 'a;', '// a' })
    check([[1s/\n\zs\/\/ a/X/@comment]], { 'a;', '// a' }, { 'a;', 'X' })
  end)

  it('matches capture names like highlight groups', function()
    local lines = { 'void f(void) { f(); } void f(void);' }
    check('s/f/X/g@function', lines, { 'void X(void) { X(); } void X(void);' })
    check('s/f/X/g@function.', lines, { 'void X(void) { f(); } void X(void);' })
  end)

  it('works with nested captures and injected languages', function()
    check('s/foo/X/g@string', { [[foo("\n foo");]] }, { [[foo("\n X");]] })
    check('s/foo/X/g!@string', { [[foo("\n foo");]] }, { [[X("\n foo");]] })
    command('set filetype=markdown')
    local lines = { 'foo', '```lua', 'foo() -- foo', '```' }
    check('%s/foo/X/g@comment', lines, { 'foo', '```lua', 'foo() -- X', '```' })
  end)

  it('uses the active highlighter', function()
    command('set filetype=text')
    eq(
      'Vim(substitute):E5432: Cannot use scope @comment: no treesitter parser for this buffer',
      pcall_err(command, 's/foo/X/@comment')
    )
    check('s/foo/X/e@comment', code, code)

    exec_lua([[vim.treesitter.start(0, 'c')]])
    check('s/foo/X/ge@my_cap-1', code, code)
    exec_lua(function()
      vim.treesitter.stop()
      vim.treesitter.query.set('c', 'highlights', '(identifier) @my_cap-1')
      vim.treesitter.start(0, 'c')
    end)
    command('s/foo/X/g@my_cap-1')
    eq('X; // foo foo', api.nvim_get_current_line())
  end)

  it('gives an error for an unknown capture', function()
    api.nvim_buf_set_lines(0, 0, -1, true, code)
    eq(
      'Vim(substitute):E5432: Cannot use scope !@comment.c: unknown capture',
      pcall_err(command, '%s/foo/X/g!@comment.c')
    )
    check('%s/foo/X/ge!@comment.c', code, code)
    -- Not if it is known, but does not occur.
    check('s/foo/X/!@comment', { 'foo;' }, { 'X;' })
    -- Not if it is from an injected language outside of the range.
    command('set filetype=lua')
    local lines = vim.split('foo = 1' .. ('\n'):rep(9) .. 'vim.cmd([[set ts=8]])', '\n')
    api.nvim_buf_set_lines(0, 0, -1, true, lines)
    command('1s/foo/X/!@keyword.exception')
    eq('X = 1', api.nvim_get_current_line())
  end)

  it('gives an error for an invalid scope', function()
    -- "(" is reserved for nodes, see sub_parse_flags().
    for _, scope in ipairs({ '@', '@' .. ('a'):rep(99), '(comment)', '!(comment)' }) do
      eq(
        'Vim(substitute):E488: Trailing characters: ' .. scope,
        pcall_err(command, 's/foo/X/g' .. scope)
      )
    end
  end)

  it("works with 'inccommand'", function()
    local screen = Screen.new(25, 3)
    command('set inccommand=nosplit')
    api.nvim_buf_set_lines(0, 0, -1, true, { 'foo; // foo' })
    feed(':s/foo/X/g@comment')
    screen:expect([[
      foo; // {10:X}                |
      {1:~                        }|
      :s/foo/X/g@comment^       |
    ]])
    feed(('<Left>'):rep(#'/g@comment') .. 'Y')
    screen:expect([[
      foo; // {10:XY}               |
      {1:~                        }|
      :s/foo/XY^/g@comment      |
    ]])
    feed('<CR>')
    eq('foo; // XY', api.nvim_get_current_line())
  end)

  it("does not disable 'inccommand' if getting the scope is slow", function()
    Screen.new(25, 3)
    command('set inccommand=nosplit redrawtime=200')
    exec_lua(function()
      local sub_scope = vim.treesitter._sub_scope
      vim.treesitter._sub_scope = function(...)
        vim.uv.sleep(300)
        return sub_scope(...)
      end
    end)
    api.nvim_buf_set_lines(0, 0, -1, true, { 'foo; // foo' })
    feed(':s/foo/X/g@comment')
    n.poke_eventloop()
    eq('nosplit', api.nvim_get_option_value('inccommand', {}))
  end)
end)
