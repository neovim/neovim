local n = require('test.functional.testnvim')()
local t = require('test.testutil')

local describe, it, before_each = t.describe, t.it, t.before_each
local api = n.api
local command = n.command
local eq = t.eq
local feed = n.feed
local fn = n.fn

describe('nvim.matchit', function()
  before_each(function()
    n.clear { args_rm = { '-u' }, args = { '--clean' } }
  end)

  --- @param keys string
  --- @param from [integer, integer]
  --- @param to [integer, integer]
  local function jump(keys, from, to)
    api.nvim_win_set_cursor(0, from)
    feed(keys)
    eq(to, api.nvim_win_get_cursor(0))
  end

  --- Checks the position after typing the keys at each position in turn.
  --- @param keys string
  --- @param positions [integer, integer][]
  local function check(keys, positions)
    for i, pos in ipairs(positions) do
      jump(keys, pos, positions[i % #positions + 1])
    end
  end

  it('can be disabled or replaced by the Vimscript plugin', function()
    eq('Go to the next matching delimiter', fn.maparg('%', 'n', false, true).desc)
    command('MatchDisable')
    eq('', fn.maparg('%', 'n'))
    eq('', fn.maparg('a%', 'x'))
    command('MatchEnable')
    eq('<Plug>(MatchitNormalForward)', fn.maparg('%', 'n'))
    eq('<Plug>(MatchitVisualTextObject)', fn.maparg('a%', 'x'))

    n.clear { args_rm = { '-u' }, args = { '--clean', '--cmd', 'packadd matchit' } }
    eq(2, fn.exists(':MatchDebug'))
    eq(nil, fn.maparg('%', 'n', false, true).desc)
  end)

  it('cycles through words', function()
    command('setfiletype lua')
    api.nvim_buf_set_lines(0, 0, -1, true, {
      'if a then',
      '  if b then c("end") end -- end',
      'elseif d then',
      'else',
      'end',
    })
    check('%', { { 1, 0 }, { 3, 0 }, { 4, 0 }, { 5, 0 } })
    check('g%', { { 1, 0 }, { 5, 0 }, { 4, 0 }, { 3, 0 } })
    check('%', { { 2, 2 }, { 2, 21 } })
  end)

  it('matches the text in b:match_words with "\\1"', function()
    command('setfiletype html')
    api.nvim_buf_set_lines(0, 0, -1, true, { '<b id="1">', '<big>', '</big>', '</b>' })
    check('%', { { 1, 1 }, { 4, 1 } })
    check('%', { { 2, 1 }, { 3, 1 } })
    -- Brackets and longer delimiters that contain them.
    check('%', { { 1, 0 }, { 1, 9 } })
    api.nvim_buf_set_lines(0, 0, -1, true, { '<!-- a', '-->' })
    check('%', { { 1, 0 }, { 2, 0 } })
    -- "[" is not special in b:match_words.
    command('setlocal filetype=clojure')
    api.nvim_buf_set_lines(0, 0, -1, true, { '(f [a] b)' })
    check('%', { { 1, 3 }, { 1, 5 } })
  end)

  it('finds the first delimiter after the cursor', function()
    command('setfiletype vim')
    api.nvim_buf_set_lines(0, 0, -1, true, { '  function Foo(a)', '  endfunction', 'x )' })
    jump('%', { 1, 0 }, { 2, 2 })
    jump('%', { 1, 14 }, { 1, 16 })
    jump('%', { 3, 0 }, { 3, 0 })
  end)

  it('works with operators, Visual mode and a count', function()
    command('setfiletype lua')
    local lines = { 'x if a then', 'else', 'end y' }
    local function edit(keys, pos)
      api.nvim_buf_set_lines(0, 0, -1, true, lines)
      api.nvim_win_set_cursor(0, pos)
      feed(keys)
      return api.nvim_buf_get_lines(0, 0, -1, true)
    end
    eq({ 'x  y' }, edit('dg%', { 1, 2 }))
    eq({ 'x  y' }, edit('d%', { 3, 2 }))
    eq({ 'x nd y' }, edit('vg%d', { 1, 2 }))
    eq({ '' }, edit('dVg%', { 1, 2 }))
    edit('100%', { 1, 0 })
    eq({ 3, 0 }, api.nvim_win_get_cursor(0))
  end)

  it('jumps to outer delimiters', function()
    command('setfiletype lua')
    local lines = { 'do', '  if a then', '    f(b, "if")', '  else', '    c()', '  end', 'end' }
    api.nvim_buf_set_lines(0, 0, -1, true, lines)
    jump('[%', { 3, 6 }, { 3, 5 })
    jump('2[%', { 3, 6 }, { 2, 2 })
    jump('3[%', { 3, 6 }, { 1, 0 })
    -- Goes as far as possible.
    jump('9[%', { 3, 6 }, { 1, 0 })
    jump(']%', { 3, 6 }, { 3, 13 })
    jump('2]%', { 3, 6 }, { 4, 2 })
    jump('[%', { 5, 4 }, { 4, 2 })
    jump('2[%', { 5, 4 }, { 2, 2 })
    jump(']%', { 5, 4 }, { 6, 2 })
    jump('9]%', { 5, 4 }, { 7, 0 })
    jump(']%', { 7, 0 }, { 7, 0 })
  end)

  it('selects to outer delimiters', function()
    command('setfiletype lua')
    api.nvim_buf_set_lines(0, 0, -1, true, { 'x do if a then b else (c) end end y' })
    for keys, expected in pairs({
      ['va%'] = '(c)',
      ['va%a%'] = 'else (c) end',
      ['va%a%a%'] = 'if a then b else (c) end end',
      ['va%a%a%a%'] = 'do if a then b else (c) end end',
      ['va%a%a%a%a%'] = 'do if a then b else (c) end end',
    }) do
      api.nvim_win_set_cursor(0, { 1, 23 })
      feed(keys)
      eq(
        { expected },
        n.exec_lua("return vim.fn.getregion(vim.fn.getpos('v'), vim.fn.getpos('.'))")
      )
      feed('<Esc>')
    end
  end)

  it('uses b:match_skip and an expression in b:match_words', function()
    command([[let b:match_words = "join(['foo', 'bar'], nr2char(58))"]])
    command([[let b:match_skip = 'r:#']])
    api.nvim_buf_set_lines(0, 0, -1, true, { 'foo', '# bar', 'bar' })
    check('%', { { 1, 0 }, { 3, 0 } })
    command([[let b:match_skip = 'R:#']])
    api.nvim_buf_set_lines(0, 0, -1, true, { '# foo', 'bar', '# bar' })
    check('%', { { 1, 2 }, { 3, 2 } })
    -- Case is ignored only with b:match_ignorecase.
    api.nvim_buf_set_lines(0, 0, -1, true, { '# FOO', '# bar' })
    check('%', { { 1, 2 } })
    command('let b:match_ignorecase = 1')
    check('%', { { 1, 2 }, { 2, 2 } })
  end)

  describe('with match.scm', function()
    --- @param lang string
    --- @param lines string[]
    local function start(lang, lines)
      api.nvim_buf_set_lines(0, 0, -1, true, lines)
      n.exec_lua(function()
        vim.treesitter.start(0, lang)
      end)
    end

    it('finds words in the closest scope', function()
      start('lua', {
        'local function f(a)',
        '  if a then return "end" -- end',
        '  elseif g(a) then',
        '    for _ in a do b() end',
        '  else --[=[ if',
        '  ]=] end',
        'end',
        'return f',
      })
      check('%', { { 1, 6 }, { 7, 0 } })
      check('%', { { 2, 2 }, { 3, 2 }, { 5, 2 }, { 6, 6 } })
      check('g%', { { 2, 2 }, { 6, 6 }, { 5, 2 }, { 3, 2 } })
      check('%', { { 4, 4 }, { 4, 22 } })
      check('%', { { 5, 7 }, { 6, 2 } })
      -- Brackets still match if they are closer.
      check('%', { { 1, 16 }, { 1, 18 } })
      -- A word without a match is ignored.
      check('%', { { 8, 0 } })
    end)

    it('uses words such as "return" only for % and g%', function()
      start('lua', {
        'function f()',
        '  for _ in a do',
        '    if a then',
        '      return',
        '    else',
        '      break',
        '    end',
        '  end',
        '  return 1',
        'end',
      })
      check('%', { { 1, 0 }, { 10, 0 } })
      check('%', { { 2, 2 }, { 8, 2 } })
      check('%', { { 3, 4 }, { 5, 4 }, { 7, 4 } })
      jump('%', { 4, 6 }, { 9, 2 })
      jump('%', { 9, 2 }, { 10, 0 })
      jump('g%', { 9, 2 }, { 4, 6 })
      jump('g%', { 4, 6 }, { 1, 0 })
      jump('%', { 2, 13 }, { 6, 6 })
      jump('%', { 6, 6 }, { 8, 2 })
      jump('[%', { 7, 4 }, { 5, 4 })
      jump('[%', { 8, 2 }, { 2, 2 })
      jump('[%', { 9, 9 }, { 1, 0 })
      start('c', {
        'void f() {',
        'switch (a) {',
        'case 1:',
        '#if A',
        'case 2:',
        '#endif',
        'default:',
        'b;',
        '}}',
      })
      check('%', { { 3, 0 }, { 5, 0 }, { 7, 0 } })
      jump('%', { 2, 0 }, { 2, 9 })
      jump('[%', { 8, 0 }, { 2, 11 })
    end)

    it('finds words with the same name', function()
      n.exec_lua(function()
        vim.treesitter.query.set(
          'lua',
          'match',
          [=[
            (do_statement) @match.scope.item
            (do_statement ["do" "end"] @match)
            (break_statement) @match.item
            (goto_statement) @match.item @match.other
            (chunk) @match.scope.other
          ]=]
        )
      end)
      start('lua', { 'do', 'break', 'do break end', 'goto a', 'end', 'goto b' })
      check('%', { { 1, 0 }, { 5, 0 } })
      check('%', { { 2, 0 }, { 4, 0 } })
      check('g%', { { 2, 0 }, { 4, 0 } })
      -- The other group is used if there is no match in the first one.
      jump('%', { 6, 0 }, { 4, 0 })
      jump('[%', { 4, 2 }, { 1, 0 })
    end)

    it('ignores a word without another one', function()
      start('c', { 'void f() {', 'switch (a) {', '  case (1): b;', '}}' })
      jump('%', { 3, 0 }, { 3, 9 })
      jump('%', { 3, 2 }, { 3, 9 })
      check('%', { { 3, 13 } })
    end)

    it('ignores a word that is captured twice', function()
      n.exec_lua(function()
        vim.treesitter.query.set(
          'lua',
          'match',
          '(if_statement) @match.scope ["if" "else" "end"] @match (else_statement "else" @match)'
        )
      end)
      start('lua', { 'if a then', 'else', 'end' })
      check('%', { { 1, 0 }, { 2, 0 }, { 3, 0 } })
      check('g%', { { 1, 0 }, { 3, 0 }, { 2, 0 } })
    end)

    it('finds words that contain other words, brackets, or several lines', function()
      n.exec_lua(function()
        vim.treesitter.query.set(
          'lua',
          'match',
          [=[
            [(if_statement) (string)] @match.scope
            (if_statement condition: _ @match)
            (if_statement ["if" "end"] @match)
            (string start: _ @match)
            (string end: _ @match)
          ]=]
        )
      end)
      start('lua', { 'if a == "b" then end' })
      check('%', { { 1, 0 }, { 1, 3 }, { 1, 17 } })
      check('%', { { 1, 8 }, { 1, 10 } })
      start('lua', { 'if f(', 'a) then end' })
      jump('%', { 1, 3 }, { 2, 8 })
      jump('g%', { 2, 8 }, { 1, 3 })
      api.nvim_win_set_cursor(0, { 1, 0 })
      feed('d%')
      eq({ ' then end' }, api.nvim_buf_get_lines(0, 0, -1, true))
      start('lua', { 'a = [[ b ]]' })
      jump('[%', { 1, 7 }, { 1, 4 })
      feed('va%d')
      eq({ 'a = ' }, api.nvim_buf_get_lines(0, 0, -1, true))
      n.exec_lua(function()
        vim.treesitter.query.set(
          'lua',
          'match',
          '(table_constructor) @match.scope (table_constructor (field) @match)'
        )
      end)
      start('lua', { 'a = {', '"#if b",', '"c" }' })
      jump('%', { 2, 1 }, { 3, 0 })
    end)

    it('finds outer words', function()
      start('lua', { 'do', '  if a then', '    f(b)', '  else', '    c()', '  end', 'end' })
      jump('[%', { 3, 6 }, { 3, 5 })
      jump('2[%', { 3, 6 }, { 2, 2 })
      jump('9[%', { 3, 6 }, { 1, 0 })
      jump('2]%', { 3, 6 }, { 4, 2 })
      jump('[%', { 5, 0 }, { 4, 2 })
      jump(']%', { 5, 0 }, { 6, 2 })
      -- In a word.
      jump('[%', { 6, 3 }, { 4, 2 })
      jump(']%', { 6, 3 }, { 7, 0 })
      api.nvim_win_set_cursor(0, { 5, 4 })
      feed('va%a%a%d')
      eq({ '' }, api.nvim_buf_get_lines(0, 0, -1, true))
    end)

    it('finds words in C and in injected languages', function()
      start('c', { '#if A', '# ifdef B // #endif', '# endif', '#elif C', '#else', '#endif' })
      check('%', { { 1, 0 }, { 4, 0 }, { 5, 0 }, { 6, 0 } })
      check('%', { { 2, 0 }, { 3, 0 } })
      start('markdown', { '```lua', 'do -- end', 'end', '```' })
      check('%', { { 2, 0 }, { 3, 0 } })
    end)

    it('ignores b:match_skip', function()
      command([[let b:match_skip = '0']])
      start('lua', { 'do', '  -- (', '  a()', 'end' })
      jump('[%', { 3, 2 }, { 1, 0 })
      n.exec_lua(function()
        vim.treesitter.query.set('lua', 'match', '')
      end)
      jump('[%', { 3, 2 }, { 2, 5 })
    end)

    it('finds words in Vimscript', function()
      start('vim', {
        'function! F() abort',
        '  while a',
        '    if b " if',
        '      break | endif',
        '  endwhile',
        '  append',
        '.',
        '  return 1',
        'endfunc',
        'augroup Foo',
        '  au! BufRead * if c | d | end',
        'augroup END',
        'let x =<< trim EOF',
        '  if',
        'EOF',
      })
      check('%', { { 1, 0 }, { 9, 0 } })
      check('%', { { 2, 2 }, { 5, 2 } })
      check('%', { { 3, 4 }, { 4, 14 } })
      jump('%', { 4, 6 }, { 5, 2 })
      jump('%', { 8, 2 }, { 9, 0 })
      check('%', { { 10, 0 }, { 12, 8 } })
      jump('%', { 12, 0 }, { 10, 0 })
      check('%', { { 11, 16 }, { 11, 27 } })
      check('%', { { 13, 15 }, { 15, 0 } })
      jump('[%', { 8, 2 }, { 1, 0 })
    end)

    it('finds code blocks in help files', function()
      start('vimdoc', { 'Example: >lua', '    do', '    end', '<', '', 'Example: >', '    a', 'b' })
      check('%', { { 1, 9 }, { 4, 0 } })
      jump('%', { 1, 0 }, { 4, 0 })
      check('%', { { 2, 4 }, { 3, 4 } })
      jump('2[%', { 3, 4 }, { 1, 9 })
      check('%', { { 6, 9 } })
      -- The first code block has no "<".
      start(
        'vimdoc',
        { 'First: >', '    a', 'Second: >', '    b', '<', '', '- item: >', '    c', '<' }
      )
      check('%', { { 1, 7 } })
      check('%', { { 3, 8 }, { 5, 0 } })
      check('%', { { 7, 8 }, { 9, 0 } })
    end)

    it('works if the query does not fit the parser', function()
      n.mkdir_p('Xmatch/queries/lua')
      t.finally(function()
        n.rmdir('Xmatch')
      end)
      t.write_file('Xmatch/queries/lua/match.scm', '(no_such_node) @match')
      command('set runtimepath^=Xmatch')
      start('lua', { 'do f(a) end' })
      check('%', { { 1, 4 }, { 1, 6 } })
      t.matches('Invalid node type "no_such_node"', n.exec_capture('messages'))
    end)

    it('uses b:match_words with syntax errors or an empty query', function()
      command([[let b:match_words = '\<foo\>:\<bar\>']])
      start('lua', { 'do foo() bar() end' })
      check('%', { { 1, 0 }, { 1, 15 } })
      start('lua', { 'do foo( bar end' })
      check('%', { { 1, 3 }, { 1, 8 } })
      n.exec_lua(function()
        vim.treesitter.query.set('lua', 'match', '')
      end)
      start('lua', { 'do foo() bar() end' })
      check('%', { { 1, 3 }, { 1, 9 } })
    end)
  end)
end)
