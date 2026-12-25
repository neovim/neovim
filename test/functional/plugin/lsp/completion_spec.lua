---@diagnostic disable: no-unknown
local t = require('test.testutil')
local t_lsp = require('test.functional.plugin.lsp.testutil')
local n = require('test.functional.testnvim')()

local describe, it, before_each, after_each = t.describe, t.it, t.before_each, t.after_each
local clear = n.clear
local eq = t.eq
local eq_partial = t.eq_partial
local neq = t.neq
local exec_lua = n.exec_lua
local feed = n.feed
local retry = t.retry
local Screen = require('test.functional.ui.screen')

local create_server_definition = t_lsp.create_server_definition

local function completion_match(overrides)
  return vim.tbl_extend('force', {
    abbr_hlgroup = '',
    dup = 1,
    empty = 1,
    icase = 1,
    info = '',
    menu = '',
  }, overrides)
end

--- Convert completion results.
---
---@param line string line contents. Mark cursor position with `|`
---@param candidates lsp.CompletionList|lsp.CompletionItem[]
---@param lnum? integer 0-based, defaults to 0
---@return {items: table[], server_start_boundary: integer?}
local function complete(line, candidates, lnum, server_boundary)
  lnum = lnum or 0
  -- nvim_win_get_cursor returns 0 based column, line:find returns 1 based
  local cursor_col = line:find('|') - 1
  line = line:gsub('|', '')
  return exec_lua(function(result)
    local line_to_cursor = line:sub(1, cursor_col)
    local client_start_boundary = vim.fn.match(line_to_cursor, '\\k*$')
    local items, new_server_boundary = require('vim.lsp.completion')._convert_results(
      line,
      lnum,
      cursor_col,
      1,
      client_start_boundary,
      server_boundary,
      result,
      'utf-16'
    )
    return {
      items = items,
      server_start_boundary = new_server_boundary,
    }
  end, candidates)
end

--- Wait for pumvisible() to equal `visible` (default 1)
---@param visible? integer 1 to wait for pum shown, 0 to wait for pum hidden
local function wait_for_pum(visible)
  visible = visible == nil and 1 or visible
  retry(nil, nil, function()
    eq(
      visible,
      exec_lua(function()
        return vim.fn.pumvisible()
      end)
    )
  end)
end

--- Detach client and assert the pum no longer appears.
---@param client_id integer
local function assert_cleanup_after_detach(client_id)
  feed('<Esc>o')
  exec_lua(function()
    vim.lsp.completion.get()
  end)
  wait_for_pum(1)
  feed('<C-e>')

  -- Detach then re-trigger under identical conditions.
  exec_lua(function()
    vim.lsp.buf_detach_client(0, client_id)
  end)
  exec_lua(function()
    vim.lsp.completion.get()
  end)
  wait_for_pum(0)
  feed('<Esc>')
end

describe('vim.lsp.completion: item conversion', function()
  before_each(n.clear)

  -- https://microsoft.github.io/language-server-protocol/specifications/specification-current/#textDocument_completion
  it('prefers textEdit over label as word', function()
    n.command('set completeopt=menuone,popup')
    local range0 = {
      start = { line = 0, character = 0 },
      ['end'] = { line = 0, character = 0 },
    }
    local completion_list = {
      -- resolves into label
      { label = 'foobar', sortText = 'a', documentation = 'documentation' },
      {
        label = 'foobar',
        sortText = 'b',
        documentation = { value = 'documentation' },
      },
      -- resolves into insertText
      { label = 'foocar', sortText = 'c', insertText = 'foobar' },
      { label = 'foocar', sortText = 'd', insertText = 'foobar' },
      -- resolves into textEdit.newText
      {
        label = 'foocar',
        sortText = 'e',
        insertText = 'foodar',
        textEdit = { newText = 'foobar', range = range0 },
      },
      { label = 'foocar', sortText = 'f', textEdit = { newText = 'foobar', range = range0 } },
      -- plain text
      {
        label = 'foocar',
        sortText = 'g',
        insertText = 'foodar(${1:var1})',
        insertTextFormat = 1,
      },
      {
        label = '•INT16_C(c)',
        insertText = 'x$0',
        insertTextFormat = 2,
        filterText = 'INT16_C',
        sortText = 'h',
        textEdit = {
          newText = 'INT16_C(${1:c})',
          range = range0,
        },
      },
      -- "" is unset
      {
        label = 'zoocar_long',
        sortText = '',
        insertText = '',
        insertTextFormat = 2,
        textEdit = { newText = 'foobar($1)', range = range0 },
      },
    }
    local expected = {
      { abbr = 'foobar', word = 'foobar' },
      { abbr = 'foobar', word = 'foobar' },
      { abbr = 'foocar', word = 'foobar' },
      { abbr = 'foocar', word = 'foobar' },
      { abbr = 'foocar', word = 'foobar' },
      { abbr = 'foocar', word = 'foobar' },
      { abbr = 'foocar', word = 'foodar(${1:var1})' }, -- marked as PlainText, text is used as is
      { abbr = '•INT16_C(c)', word = 'INT16_C' },
      { abbr = 'zoocar_long', word = 'foobar' },
    }
    local result = complete('|', completion_list)
    eq_partial(expected, result.items)
    eq('```\nINT16_C(c)\n```', result.items[8].info)
  end)

  local word_sorter = function(a, b)
    return a.word > b.word
  end

  it('does not filter if there is a textEdit', function()
    local range0 = {
      start = { line = 0, character = 0 },
      ['end'] = { line = 0, character = 0 },
    }
    local completion_list = {
      { label = 'foo', textEdit = { newText = 'foo', range = range0 } },
      { label = 'bar', textEdit = { newText = 'bar', range = range0 } },
    }
    local result = complete('fo|', completion_list)
    local expected = {
      { abbr = 'foo', word = 'foo' },
    }
    local got = result.items
    table.sort(expected, word_sorter)
    table.sort(got, word_sorter)
    eq_partial(expected, got)
  end)

  it('generate "■" symbol with highlight group for CompletionItemKind.Color', function()
    local completion_list = {
      { label = 'text-red-300', kind = 16, documentation = 'color: rgb(252, 165, 165)' },
    }
    local result = complete('|', completion_list)
    eq_partial(
      { { word = 'text-red-300', kind_hlgroup = '@lsp.color.fca5a5', kind = '■' } },
      result.items
    )
  end)

  it('uses labelDetails for abbr and menu', function()
    local completion_list = {
      {
        label = 'printf',
        kind = 3,
        detail = 'int',
        sortText = '1',
        labelDetails = { detail = '(const char *restrict, ...)', description = 'stdio.h' },
      },
      {
        label = ' flush',
        kind = 2,
        insertText = 'flush()',
        insertTextFormat = 2,
        filterText = 'flush',
        sortText = '2',
        labelDetails = { detail = '()' },
      },
    }
    local result = complete('|', completion_list)
    eq('printf(const char *restrict, ...)', result.items[1].abbr)
    eq('stdio.h', result.items[1].menu)
    eq('flush', result.items[2].word)
  end)

  ---@param prefix string
  ---@param items lsp.CompletionItem[]
  ---@param expected table[]
  local assert_completion_matches = function(prefix, items, expected)
    local got = complete(prefix .. '|', items).items
    table.sort(expected, word_sorter)
    table.sort(got, word_sorter)
    eq_partial(expected, got)
  end

  it('uses filterText as word if label/newText would not match', function()
    local items = {
      {
        filterText = '<module',
        insertTextFormat = 2,
        kind = 10,
        label = 'module',
        sortText = 'module',
        textEdit = {
          newText = '<module>$1</module>$0',
          range = {
            start = { character = 0, line = 0 },
            ['end'] = { character = 0, line = 0 },
          },
        },
      },
      {
        filterText = 'atto',
        insertTextFormat = 1,
        kind = 7,
        label = '•std::atto',
        sortText = 'atto',
        textEdit = {
          newText = 'std::atto',
          range = {
            start = { character = 0, line = 0 },
            ['end'] = { character = 0, line = 0 },
          },
        },
      },
      {
        filterText = 'adopt_lock_t',
        insertTextFormat = 1,
        kind = 7,
        label = '•std::adopt_lock_t',
        sortText = 'adopt_lock_t',
        insertText = 'std::adopt_lock_t',
      },
    }
    assert_completion_matches('<mo', items, {
      { abbr = 'module', word = '<module' },
    })
    assert_completion_matches('a', items, {
      { abbr = '•std::atto', word = 'atto' },
      { abbr = '•std::adopt_lock_t', word = 'adopt_lock_t' },
    })
    assert_completion_matches('', items, {
      { abbr = 'module', word = 'module' },
      { abbr = '•std::atto', word = 'std::atto' },
      { abbr = '•std::adopt_lock_t', word = 'std::adopt_lock_t' },
    })
  end)

  describe('when completeopt has fuzzy matching enabled', function()
    before_each(function()
      exec_lua(function()
        vim.opt.completeopt:append('fuzzy')
      end)
    end)
    after_each(function()
      exec_lua(function()
        vim.opt.completeopt:remove('fuzzy')
      end)
    end)

    it('fuzzy matches on filterText', function()
      assert_completion_matches('fo', {
        { label = '?.foo', filterText = 'foo' },
        { label = 'faz other', filterText = 'faz other' },
        { label = 'bar', filterText = 'bar' },
      }, {
        { abbr = 'faz other', word = 'faz other' },
        { abbr = '?.foo', word = '?.foo' },
      })
    end)

    it('fuzzy matches on label when filterText is missing or empty', function()
      assert_completion_matches('fo', {
        { label = 'foo', filterText = '' },
        { label = 'faz other' },
        { label = 'bar' },
      }, {
        { abbr = 'faz other', word = 'faz other' },
        { abbr = 'foo', word = 'foo' },
      })
    end)
  end)

  describe('when smartcase is enabled', function()
    before_each(function()
      exec_lua(function()
        vim.opt.smartcase = true
      end)
    end)
    after_each(function()
      exec_lua(function()
        vim.opt.smartcase = false
      end)
    end)

    it('matches filterText case sensitively', function()
      assert_completion_matches('Fo', {
        { label = 'foo', filterText = 'foo' },
        { label = '?.Foo', filterText = 'Foo' },
        { label = 'Faz other', filterText = 'Faz other' },
        { label = 'faz other', filterText = 'faz other' },
        { label = 'bar', filterText = 'bar' },
      }, {
        { abbr = '?.Foo', word = '?.Foo' },
      })
    end)

    it('matches label case sensitively when filterText is missing', function()
      assert_completion_matches('Fo', {
        { label = 'foo' },
        { label = 'Foo' },
        { label = 'Faz other' },
        { label = 'faz other' },
        { label = 'bar' },
      }, {
        { abbr = 'Foo', word = 'Foo' },
      })
    end)

    describe('when ignorecase is enabled', function()
      before_each(function()
        exec_lua(function()
          vim.opt.ignorecase = true
        end)
      end)
      after_each(function()
        exec_lua(function()
          vim.opt.ignorecase = false
        end)
      end)

      it('matches filterText case insensitively if prefix is lowercase', function()
        assert_completion_matches('fo', {
          { label = '?.foo', filterText = 'foo' },
          { label = '?.Foo', filterText = 'Foo' },
          { label = 'Faz other', filterText = 'Faz other' },
          { label = 'faz other', filterText = 'faz other' },
          { label = 'bar', filterText = 'bar' },
        }, {
          { abbr = '?.Foo', word = '?.Foo' },
          { abbr = '?.foo', word = '?.foo' },
        })
      end)

      it(
        'matches label case insensitively if prefix is lowercase and filterText is missing',
        function()
          assert_completion_matches('fo', {
            { label = 'foo' },
            { label = 'Foo' },
            { label = 'Faz other' },
            { label = 'faz other' },
            { label = 'bar' },
          }, {
            { abbr = 'Foo', word = 'Foo' },
            { abbr = 'foo', word = 'foo' },
          })
        end
      )

      it('matches filterText case sensitively if prefix has uppercase letters', function()
        assert_completion_matches('Fo', {
          { label = 'foo', filterText = 'foo' },
          { label = '?.Foo', filterText = 'Foo' },
          { label = 'Faz other', filterText = 'Faz other' },
          { label = 'faz other', filterText = 'faz other' },
          { label = 'bar', filterText = 'bar' },
        }, {
          { abbr = '?.Foo', word = '?.Foo' },
        })
      end)

      it(
        'matches label case sensitively if prefix has uppercase letters and filterText is missing',
        function()
          assert_completion_matches('Fo', {
            { label = 'foo' },
            { label = 'Foo' },
            { label = 'Faz other' },
            { label = 'faz other' },
            { label = 'bar' },
          }, {
            { abbr = 'Foo', word = 'Foo' },
          })
        end
      )
    end)
  end)

  describe('when ignorecase is enabled', function()
    before_each(function()
      exec_lua(function()
        vim.opt.ignorecase = true
      end)
    end)
    after_each(function()
      exec_lua(function()
        vim.opt.ignorecase = false
      end)
    end)

    it('matches filterText case insensitively', function()
      assert_completion_matches('Fo', {
        { label = '?.foo', filterText = 'foo' },
        { label = '?.Foo', filterText = 'Foo' },
        { label = 'Faz other', filterText = 'Faz other' },
        { label = 'faz other', filterText = 'faz other' },
        { label = 'bar', filterText = 'bar' },
      }, {
        { abbr = '?.Foo', word = '?.Foo' },
        { abbr = '?.foo', word = '?.foo' },
      })
    end)

    it('matches label case insensitively when filterText is missing', function()
      assert_completion_matches('Fo', {
        { label = 'foo' },
        { label = 'Foo' },
        { label = 'Faz other' },
        { label = 'faz other' },
        { label = 'bar' },
      }, {
        { abbr = 'Foo', word = 'Foo' },
        { abbr = 'foo', word = 'foo' },
      })
    end)
  end)

  it('works on non word prefix', function()
    local completion_list = {
      { label = ' foo', insertText = '->foo', sortText = '1' },
      { label = ' bar', insertText = '->bar', filterText = 'bar', sortText = '2' },
    }
    local result = complete('wp.|', completion_list, 0, 2)
    eq_partial({
      { abbr = ' foo', word = '->foo' },
      { abbr = ' bar', word = '->bar' },
    }, result.items)
  end)

  it('trims trailing newline or tab from textEdit and insertText', function()
    local range0 = {
      start = { line = 0, character = 0 },
      ['end'] = { line = 0, character = 0 },
    }
    local items = {
      {
        detail = 'ansible.builtin',
        filterText = 'lineinfile ansible.builtin.lineinfile builtin ansible',
        kind = 7,
        label = 'ansible.builtin.lineinfile',
        sortText = '2_ansible.builtin.lineinfile',
        textEdit = {
          newText = 'ansible.builtin.lineinfile:\n	',
          range = range0,
        },
      },
      {
        kind = 7,
        label = 'ansible.builtin.copy',
        sortText = '3_ansible.builtin.copy',
        insertText = 'ansible.builtin.copy:\n	',
      },
    }
    eq_partial({
      { abbr = 'ansible.builtin.lineinfile', word = 'ansible.builtin.lineinfile:' },
      { abbr = 'ansible.builtin.copy', word = 'ansible.builtin.copy:' },
    }, complete('|', items).items)
  end)

  it('handles multiword textEdits', function()
    local range0 = {
      start = { line = 0, character = 0 },
      ['end'] = { line = 0, character = 0 },
    }
    local items = {
      {
        detail = 'abc',
        filterText = 'abc',
        kind = 7,
        label = 'abc',
        sortText = 'abc',
        textEdit = {
          newText = 'abc: Abc',
          range = range0,
        },
      },
    }
    eq_partial({ { abbr = 'abc', word = 'abc: Abc' } }, complete('|', items).items)
  end)

  it('prefers wordlike components for snippets', function()
    -- There are two goals here:
    --
    -- 1. The `word` should match what the user started typing, so that vim.fn.complete() doesn't
    --    filter it away, preventing snippet expansion
    --
    -- For example, if they type `items@ins`, luals returns `table.insert(items, $0)` as
    -- textEdit.newText and `insert` as label.
    -- There would be no prefix match if textEdit.newText is used as `word`
    --
    -- 2. If users do not expand a snippet, but continue typing, they should see a somewhat reasonable
    --    `word` getting inserted.
    --
    -- For example in:
    --
    --  insertText: "testSuites ${1:Env}"
    --  label: "testSuites"
    --
    -- "testSuites" should have priority as `word`, as long as the full snippet gets expanded on accept (<c-y>)
    local range0 = {
      start = { line = 0, character = 0 },
      ['end'] = { line = 0, character = 0 },
    }
    local completion_list = {
      -- luals postfix snippet (typed text: items@ins|)
      {
        label = 'insert',
        insertTextFormat = 2,
        textEdit = {
          newText = 'table.insert(items, $0)',
          range = range0,
        },
      },
      -- eclipse.jdt.ls `new` snippet
      {
        label = 'new',
        insertTextFormat = 2,
        textEdit = {
          newText = '${1:Object} ${2:foo} = new ${1}(${3});\n${0}',
          range = range0,
        },
        textEditText = '${1:Object} ${2:foo} = new ${1}(${3});\n${0}',
      },
      -- eclipse.jdt.ls `List.copyO` function call completion
      {
        label = 'copyOf(Collection<? extends E> coll) : List<E>',
        insertTextFormat = 2,
        insertText = 'copyOf',
        textEdit = {
          newText = 'copyOf(${1:coll})',
          range = range0,
        },
      },
      -- luals for snippet
      {
        insertText = 'for ${1:index}, ${2:value} in ipairs(${3:t}) do\n\t$0\nend',
        insertTextFormat = 2,
        kind = 15,
        label = 'for .. ipairs',
      },
    }
    local expected = {
      { abbr = 'copyOf(Collection<? extends E> coll) : List<E>', word = 'copyOf' },
      { abbr = 'for .. ipairs', word = 'for .. ipairs' },
      { abbr = 'insert', word = 'insert' },
      { abbr = 'new', word = 'new' },
    }
    eq_partial(expected, complete('|', completion_list).items)
  end)

  it('uses correct start boundary', function()
    local completion_list = {
      isIncomplete = false,
      items = {
        {
          filterText = 'this_thread',
          insertText = 'this_thread',
          insertTextFormat = 1,
          kind = 9,
          label = ' this_thread',
          score = 1.3205767869949,
          sortText = '4056f757this_thread',
          textEdit = {
            newText = 'this_thread',
            range = {
              start = { line = 0, character = 7 },
              ['end'] = { line = 0, character = 11 },
            },
          },
        },
      },
    }
    local expected = {
      completion_match({ abbr = ' this_thread', kind = 'Module', word = 'this_thread' }),
    }
    local result = complete('  std::this|', completion_list)
    eq(7, result.server_start_boundary)
    for _, item in ipairs(result.items) do
      item.user_data = nil
    end
    eq(expected, result.items)
  end)

  it('should search from start boundary to cursor position', function()
    local completion_list = {
      isIncomplete = false,
      items = {
        {
          filterText = 'this_thread',
          insertText = 'this_thread',
          insertTextFormat = 1,
          kind = 9,
          label = ' this_thread',
          score = 1.3205767869949,
          sortText = '4056f757this_thread',
          textEdit = {
            newText = 'this_thread',
            range = {
              start = { line = 0, character = 7 },
              ['end'] = { line = 0, character = 11 },
            },
          },
        },
        {
          filterText = 'no_match',
          insertText = 'notthis_thread',
          insertTextFormat = 1,
          kind = 9,
          label = ' notthis_thread',
          score = 1.3205767869949,
          sortText = '4056f757this_thread',
          textEdit = {
            newText = 'notthis_thread',
            range = {
              start = { line = 0, character = 7 },
              ['end'] = { line = 0, character = 11 },
            },
          },
        },
      },
    }
    local expected = completion_match({
      abbr = ' this_thread',
      kind = 'Module',
      word = 'this_thread',
    })
    local result = complete('  std::this|is', completion_list)
    eq(1, #result.items)
    local item = result.items[1]
    item.user_data = nil
    eq(expected, item)
  end)

  it('uses defaults from itemDefaults', function()
    --- @type lsp.CompletionList
    local completion_list = {
      isIncomplete = false,
      itemDefaults = {
        editRange = {
          start = { line = 1, character = 1 },
          ['end'] = { line = 1, character = 4 },
        },
        insertTextFormat = 2,
        data = 'foobar',
      },
      items = {
        {
          label = 'hello',
          data = 'item-property-has-priority',
          textEditText = 'hello',
        },
      },
    }
    local result = complete('|', completion_list)
    eq(1, #result.items)
    local item = result.items[1].user_data.nvim.lsp.completion_item --- @type lsp.CompletionItem
    eq(2, item.insertTextFormat)
    eq('item-property-has-priority', item.data)
    eq({ line = 1, character = 1 }, item.textEdit.range.start)

    local default_range = completion_list.itemDefaults.editRange
    local item_range = vim.deepcopy(default_range)
    item_range.start.character = 0
    for _, edit_range in ipairs({
      default_range,
      { insert = default_range, replace = default_range },
    }) do
      for _, text_edit in ipairs({
        { range = item_range, newText = 'hello' },
        { insert = item_range, replace = item_range, newText = 'hello' },
      }) do
        completion_list.itemDefaults.editRange = edit_range
        completion_list.items[1].textEdit = text_edit
        result = complete('|', completion_list)
        eq(text_edit, result.items[1].user_data.nvim.lsp.completion_item.textEdit)
      end
    end
  end)

  it(
    'uses insertText as textEdit.newText if there are editRange defaults but no textEditText',
    function()
      --- @type lsp.CompletionList
      local completion_list = {
        isIncomplete = false,
        itemDefaults = {
          editRange = {
            start = { line = 1, character = 1 },
            ['end'] = { line = 1, character = 4 },
          },
          insertTextFormat = 2,
          data = 'foobar',
        },
        items = {
          {
            insertText = 'the-insertText',
            label = 'hello',
            data = 'item-property-has-priority',
          },
        },
      }
      local result = complete('|', completion_list)
      eq(1, #result.items)
      eq('the-insertText', result.items[1].user_data.nvim.lsp.completion_item.textEdit.newText)
    end
  )

  it(
    'defaults to label as textEdit.newText if insertText or textEditText are not present',
    function()
      local completion_list = {
        isIncomplete = false,
        itemDefaults = {
          editRange = {
            start = { line = 1, character = 1 },
            ['end'] = { line = 1, character = 4 },
          },
          insertTextFormat = 2,
          data = 'foobar',
        },
        items = {
          {
            label = 'hello',
            data = 'item-property-has-priority',
            insertText = '',
          },
        },
      }
      local result = complete('|', completion_list)
      eq(1, #result.items)
      eq('hello', result.items[1].user_data.nvim.lsp.completion_item.textEdit.newText)
    end
  )

  it('uses the start boundary from an insertReplace response', function()
    local completion_list = {
      isIncomplete = false,
      items = {
        {
          data = { cacheId = 1 },
          kind = 2,
          label = 'foobar',
          sortText = '11',
          textEdit = {
            insert = {
              start = { character = 4, line = 4 },
              ['end'] = { character = 8, line = 4 },
            },
            newText = 'foobar',
            replace = {
              start = { character = 4, line = 4 },
              ['end'] = { character = 8, line = 4 },
            },
          },
        },
        {
          data = { cacheId = 2 },
          kind = 2,
          label = 'bazqux',
          sortText = '11',
          textEdit = {
            insert = {
              start = { character = 4, line = 4 },
              ['end'] = { character = 5, line = 4 },
            },
            newText = 'bazqux',
            replace = {
              start = { character = 4, line = 4 },
              ['end'] = { character = 5, line = 4 },
            },
          },
        },
      },
    }

    local result = complete('foo.f|', completion_list)
    eq(1, #result.items)
    eq('foobar', result.items[1].user_data.nvim.lsp.completion_item.textEdit.newText)
  end)

  --- @param candidates lsp.CompletionList
  --- @return table<string, lsp.CompletionItem>
  local function convert(candidates)
    local items = {} --- @type table<string, lsp.CompletionItem>
    for _, match in ipairs(complete('|', candidates).items) do
      local item = match.user_data.nvim.lsp.completion_item
      items[item.label] = item
    end
    return items
  end

  it('itemDefaults are replaced by the item by default', function()
    local items = convert({
      isIncomplete = false,
      itemDefaults = { commitCharacters = { '.', ';' }, data = { a = 1 } },
      items = {
        { label = 'own', commitCharacters = { '(' }, data = { b = 2 } },
        { label = 'absent' },
        { label = 'empty', commitCharacters = {}, data = false },
      },
    })
    eq({ '(' }, items.own.commitCharacters)
    eq({ b = 2 }, items.own.data)
    eq({ '.', ';' }, items.absent.commitCharacters)
    eq({ a = 1 }, items.absent.data)
    eq({}, items.empty.commitCharacters)
    eq(false, items.empty.data)
  end)

  it('applyKind=Merge merges the item with itemDefaults', function()
    local Merge = 2
    local items = convert({
      isIncomplete = false,
      applyKind = { commitCharacters = Merge, data = Merge },
      itemDefaults = { commitCharacters = { '.', ';' }, data = { a = 1, nested = { x = 1 } } },
      items = {
        { label = 'own', commitCharacters = { '(' }, data = { a = 9, nested = { y = 2 } } },
        { label = 'absent' },
      },
    })
    eq({ '(', '.', ';' }, items.own.commitCharacters)
    eq({ a = 9, nested = { y = 2 } }, items.own.data)
    eq({ '.', ';' }, items.absent.commitCharacters)
    eq({ a = 1, nested = { x = 1 } }, items.absent.data)
  end)
end)

--- @param name string
--- @param completion_result vim.lsp.CompletionResult
--- @param opts? {trigger_chars?: string[], resolve_result?: lsp.CompletionItem|lsp.CompletionItem[], delay?: integer, cmp?: string}
--- @return integer
local function create_server(name, completion_result, opts)
  opts = opts or {}
  return exec_lua(function()
    local server = _G._create_server({
      capabilities = {
        completionProvider = {
          triggerCharacters = opts.trigger_chars or { '.' },
          resolveProvider = opts.resolve_result ~= nil,
        },
      },
      handlers = {
        ['textDocument/completion'] = function(_, _, callback)
          if opts.delay then
            -- simulate delay in completion request, needed for some of these tests
            vim.defer_fn(function()
              callback(nil, completion_result)
            end, opts.delay)
          else
            callback(nil, completion_result)
          end
        end,
        ['completionItem/resolve'] = function(_, request_item, callback)
          if type(opts.resolve_result) == 'table' and not opts.resolve_result.label then
            local selected = vim.fn.complete_info({ 'selected' }).selected
            callback(nil, opts.resolve_result[selected + 1] or request_item)
          else
            callback(nil, opts.resolve_result)
          end
        end,
      },
    })

    local bufnr = vim.api.nvim_get_current_buf()
    vim.api.nvim_win_set_buf(0, bufnr)
    local cmp_fn
    if opts.cmp then
      cmp_fn = assert(loadstring(opts.cmp))
    end
    return vim.lsp.start({
      name = name,
      cmd = server.cmd,
      on_attach = function(client, bufnr0)
        vim.lsp.completion.enable(true, client.id, bufnr0, {
          autotrigger = opts.trigger_chars ~= nil,
          convert = function(item)
            return { abbr = item.label:gsub('%b()', '') }
          end,
          cmp = cmp_fn,
        })
      end,
    })
  end)
end

describe('vim.lsp.completion: protocol', function()
  before_each(function()
    clear()
    exec_lua(create_server_definition)
    exec_lua(function()
      _G.capture = {}
      --- @diagnostic disable-next-line:duplicate-set-field
      vim.fn.complete = function(col, matches)
        _G.capture.col = col
        _G.capture.matches = matches
      end
    end)
  end)

  local function assert_matches(fn)
    retry(nil, nil, function()
      fn(exec_lua('return _G.capture.matches'))
    end)
  end

  --- @param pos [integer, integer]
  local function trigger_at_pos(pos)
    exec_lua(function()
      local win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_cursor(win, pos)
      vim.lsp.completion.get()
    end)

    retry(nil, nil, function()
      neq(nil, exec_lua('return _G.capture.col'))
    end)
  end

  it('does not error on :checktime after client restart', function()
    local fname = 'Xtest-lsp-completion-reload'
    t.write_file(fname, 'foo')
    t.finally(function()
      os.remove(fname)
    end)
    local mtime = os.time() - 10
    vim.uv.fs_utime(fname, mtime, mtime)
    n.command('edit ' .. fname)
    n.command('set autoread')

    local client_id = create_server('dummy', { isIncomplete = false, items = {} })
    exec_lua(function()
      vim.lsp.get_client_by_id(client_id):stop(true)
      vim.wait(1000, function()
        return vim.lsp.get_client_by_id(client_id) == nil
      end)
    end)
    create_server('dummy', { isIncomplete = false, items = {} })

    t.write_file(fname, 'bar')
    n.command('checktime')
    eq({ 'bar' }, n.api.nvim_buf_get_lines(0, 0, -1, true))
  end)

  it('fetches completions and shows them using complete on trigger', function()
    create_server('dummy', {
      isIncomplete = false,
      items = {
        { label = 'hello' },
        { label = 'hercules', tags = { 1 } }, -- 1 represents Deprecated tag
        { label = 'hero', deprecated = true },
      },
    })

    feed('ih')
    trigger_at_pos({ 1, 1 })

    assert_matches(function(matches)
      eq({
        completion_match({
          abbr = 'hello',
          kind = 'Unknown',
          user_data = {
            nvim = {
              lsp = {
                client_id = 1,
                completion_item = { label = 'hello' },
                info_kind = 'markdown',
                completion_item_needs_resolving = false,
              },
            },
          },
          word = 'hello',
        }),
        completion_match({
          abbr = 'hercules',
          kind = 'Unknown',
          abbr_hlgroup = 'DiagnosticDeprecated',
          user_data = {
            nvim = {
              lsp = {
                client_id = 1,
                completion_item = { label = 'hercules', tags = { 1 } },
                info_kind = 'markdown',
                completion_item_needs_resolving = false,
              },
            },
          },
          word = 'hercules',
        }),
        completion_match({
          abbr = 'hero',
          kind = 'Unknown',
          abbr_hlgroup = 'DiagnosticDeprecated',
          user_data = {
            nvim = {
              lsp = {
                client_id = 1,
                completion_item = { label = 'hero', deprecated = true },
                info_kind = 'markdown',
                completion_item_needs_resolving = false,
              },
            },
          },
          word = 'hero',
        }),
      }, matches)
    end)
  end)

  it('merges results from multiple clients', function()
    create_server('dummy1', { isIncomplete = false, items = { { label = 'hello' } } })
    create_server('dummy2', { isIncomplete = false, items = { { label = 'hallo' } } })
    create_server('dummy3', { { label = 'hallo' } })

    feed('ih')
    trigger_at_pos({ 1, 1 })

    assert_matches(function(matches)
      eq(3, #matches)
      eq('hello', matches[1].word)
      eq('hallo', matches[2].word)
      eq('hallo', matches[3].word)
    end)
  end)

  it('requests only from the given clients', function()
    local id1 = create_server('dummy1', { isIncomplete = false, items = { { label = 'hello' } } })
    local id2 = create_server('dummy2', { isIncomplete = false, items = { { label = 'hallo' } } })
    local id3 = create_server('dummy3', { isIncomplete = false, items = { { label = 'hola' } } })
    feed('ih')

    for _, case in ipairs({ { id2, { 'hallo' } }, { { id1, id3 }, { 'hello', 'hola' } } }) do
      exec_lua(function()
        vim.lsp.completion.get({ client_id = case[1] })
      end)
      assert_matches(function(matches)
        eq(
          case[2],
          vim.tbl_map(function(m)
            return m.word
          end, matches)
        )
      end)
    end
  end)

  it('insert char triggers clients matching trigger characters', function()
    create_server('dummy1', {
      isIncomplete = false,
      items = { { label = 'hello' } },
    }, { trigger_chars = { 'e' } })
    create_server('dummy2', {
      isIncomplete = false,
      items = { { label = 'hallo' } },
    }, { trigger_chars = { 'h' } })

    feed('h')
    exec_lua(function()
      vim.v.char = 'h'
      vim.cmd.startinsert()
      vim.api.nvim_exec_autocmds('InsertCharPre', {})
    end)

    assert_matches(function(matches)
      eq(1, #matches)
      eq('hallo', matches[1].word)
    end)
  end)

  it('reads completionProvider from a dynamic registration', function()
    exec_lua(function()
      local server = _G._create_server({
        capabilities = {},
        handlers = {
          ['textDocument/completion'] = function(_, _, callback)
            callback(nil, { isIncomplete = false, items = { { label = 'hello' } } })
          end,
        },
      })
      local client_id = assert(vim.lsp.start({
        name = 'dummy',
        cmd = server.cmd,
        capabilities = {
          textDocument = { completion = { dynamicRegistration = true } },
        },
      }))
      assert(vim.lsp.get_client_by_id(client_id)):_register({
        {
          id = 'nvim.test.completion',
          method = 'textDocument/completion',
          registerOptions = {
            triggerCharacters = { '.' },
            resolveProvider = true,
            allCommitCharacters = { ';' },
          },
        },
      })
      vim.lsp.completion.enable(true, client_id, 0, { autotrigger = true })
    end)

    feed('i.')

    assert_matches(function(matches)
      eq(1, #matches)
      eq('hello', matches[1].word)
      eq(';', matches[1].commit_chars)
      eq(true, matches[1].user_data.nvim.lsp.completion_item_needs_resolving)
    end)
  end)

  it('treats 2-triggers-at-once as "last char wins"', function()
    create_server('dummy1', {
      isIncomplete = false,
      items = { { label = 'first' } },
    }, { trigger_chars = { '-' } })
    create_server('dummy2', {
      isIncomplete = false,
      items = { { label = 'second' } },
    }, { trigger_chars = { '>' } })

    feed('i->')

    assert_matches(function(matches)
      eq(1, #matches)
      eq('second', matches[1].word)
    end)
  end)

  it('executes commands', function()
    local completion_list = {
      isIncomplete = false,
      items = {
        {
          label = 'hello',
          command = { arguments = { '1', '0' }, command = 'dummy', title = '' },
        },
      },
    }
    local client_id = create_server('dummy', completion_list)

    exec_lua(function()
      _G.called = false
      local client = assert(vim.lsp.get_client_by_id(client_id))
      client.commands.dummy = function()
        _G.called = true
      end
    end)

    feed('ih')
    trigger_at_pos({ 1, 1 })

    local item = completion_list.items[1]
    exec_lua(function()
      vim.v.completed_item = {
        user_data = {
          nvim = {
            lsp = { client_id = client_id, completion_item = item },
          },
        },
      }
    end)

    feed('<C-x><C-o><C-y>')

    assert_matches(function(matches)
      eq(1, #matches)
      eq('hello', matches[1].word)
      eq(true, exec_lua('return _G.called'))
    end)
  end)

  it('resolves and executes commands', function()
    local completion_list = {
      isIncomplete = false,
      items = { { label = 'hello' } },
    }
    local client_id = create_server('dummy', completion_list, {
      resolve_result = {
        label = 'hello',
        command = { arguments = { '1', '0' }, command = 'dummy', title = '' },
      },
    })
    exec_lua(function()
      _G.called = false
      local client = assert(vim.lsp.get_client_by_id(client_id))
      client.commands.dummy = function()
        _G.called = true
      end
    end)

    feed('ih')
    trigger_at_pos({ 1, 1 })

    local item = completion_list.items[1]
    exec_lua(function()
      vim.v.completed_item = {
        user_data = {
          nvim = {
            lsp = { client_id = client_id, completion_item = item },
          },
        },
      }
    end)

    feed('<C-x><C-o><C-y>')

    assert_matches(function(matches)
      eq(1, #matches)
      eq('hello', matches[1].word)
      eq(true, exec_lua('return _G.called'))
    end)
  end)

  it('enable(…,{convert=fn}) custom word/abbr format', function()
    create_server('dummy', {
      isIncomplete = false,
      items = { { label = 'foo(bar)' } },
    })

    feed('ifo')
    trigger_at_pos({ 1, 1 })
    assert_matches(function(matches)
      eq('foo', matches[1].abbr)
    end)
  end)

  it('enable(…,{cmp=fn}) custom sort order', function()
    create_server('dummy', {
      isIncomplete = false,
      items = {
        { label = 'zzz', sortText = 'a' },
        { label = 'aaa', sortText = 'z' },
        { label = 'mmm', sortText = 'm' },
      },
    }, {
      cmp = string.dump(function(a, b)
        return a.abbr < b.abbr
      end),
    })
    feed('i')
    trigger_at_pos({ 1, 0 })
    assert_matches(function(matches)
      eq(3, #matches)
      eq('aaa', matches[1].abbr)
      eq('mmm', matches[2].abbr)
      eq('zzz', matches[3].abbr)
    end)
  end)

  it('sends completion context when invoked', function()
    local params = exec_lua(function()
      local params
      local server = _G._create_server({
        capabilities = { completionProvider = {} },
        handlers = {
          ['textDocument/completion'] = function(_, params0, callback)
            params = params0
            callback(nil, nil)
          end,
        },
      })

      local bufnr = vim.api.nvim_get_current_buf()
      vim.api.nvim_win_set_buf(0, bufnr)
      vim.lsp.start({
        name = 'dummy',
        cmd = server.cmd,
        on_attach = function(client, bufnr0)
          vim.lsp.completion.enable(true, client.id, bufnr0)
        end,
      })

      vim.lsp.completion.get()

      return params
    end)

    eq({ triggerKind = 1 }, params.context)
  end)

  it('sends completion context with trigger characters', function()
    exec_lua(function()
      local server = _G._create_server({
        capabilities = {
          completionProvider = { triggerCharacters = { 'h' } },
        },
        handlers = {
          ['textDocument/completion'] = function(_, params, callback)
            _G.params = params
            callback(nil, { isIncomplete = false, items = { label = 'hello' } })
          end,
        },
      })

      local bufnr = vim.api.nvim_get_current_buf()
      vim.api.nvim_win_set_buf(0, bufnr)
      vim.lsp.start({
        name = 'dummy',
        cmd = server.cmd,
        on_attach = function(client, bufnr0)
          vim.lsp.completion.enable(true, client.id, bufnr0, { autotrigger = true })
        end,
      })
    end)

    feed('ih')

    retry(100, nil, function()
      eq({ triggerKind = 2, triggerCharacter = 'h' }, exec_lua('return _G.params.context'))
    end)
  end)

  it('errors on invalid items=null in completion response #39400', function()
    create_server('dummy', {
      isIncomplete = false,
      items = vim.NIL,
    })
    feed('ih')
    local err = t.pcall_err(function()
      exec_lua(function()
        vim.api.nvim_win_set_cursor(0, { 1, 1 })
        vim.lsp.completion.get()
        vim.wait(1000, function()
          return false
        end)
      end)
    end)
    t.matches('items=null', err)
  end)

  it('keeps requerying while the completion list is incomplete #40096', function()
    exec_lua(function()
      _G.contexts = {}
      local server = _G._create_server({
        capabilities = {
          completionProvider = { triggerCharacters = { 'h' } },
        },
        handlers = {
          ['textDocument/completion'] = function(_, params, callback)
            _G.contexts[#_G.contexts + 1] = params.context
            callback(nil, { isIncomplete = true, items = { { label = 'hello' } } })
          end,
        },
      })
      local bufnr = vim.api.nvim_get_current_buf()
      vim.api.nvim_win_set_buf(0, bufnr)
      vim.lsp.start({
        name = 'dummy',
        cmd = server.cmd,
        on_attach = function(client, bufnr0)
          vim.lsp.completion.enable(true, client.id, bufnr0, { autotrigger = true })
        end,
      })
    end)
    feed('ih')
    assert_matches(function(matches)
      eq('hello', matches[1].word)
    end)
    eq({ triggerKind = 2, triggerCharacter = 'h' }, exec_lua('return _G.contexts[1]'))

    exec_lua('_G.capture = {}')
    feed('e')
    assert_matches(function(matches)
      eq('hello', matches[1].word)
    end)
    eq({ triggerKind = 3 }, exec_lua('return _G.contexts[2]'))
  end)
end)

describe('vim.lsp.completion: integration', function()
  before_each(function()
    clear()
    exec_lua(create_server_definition)
    exec_lua(function()
      vim.fn.complete = vim.schedule_wrap(vim.fn.complete)
    end)
  end)

  it('puts cursor at the end of completed word', function()
    local completion_list = {
      isIncomplete = false,
      items = {
        {
          label = 'hello',
          insertText = '${1:hello} friends',
          insertTextFormat = 2,
        },
      },
    }
    exec_lua(function()
      vim.o.completeopt = 'menuone,noselect'
    end)
    local client_id = create_server('dummy', completion_list)
    feed('i world<esc>0ih<c-x><c-o>')
    wait_for_pum()
    feed('<C-n><C-y>')
    eq(
      { true, { 'hello friends world' } },
      exec_lua(function()
        return {
          vim.snippet.active({ direction = 1 }),
          vim.api.nvim_buf_get_lines(0, 0, -1, true),
        }
      end)
    )
    exec_lua(function()
      vim.snippet.jump(1)
    end)
    eq(
      #'hello friends',
      exec_lua(function()
        return vim.api.nvim_win_get_cursor(0)[2]
      end)
    )
    assert_cleanup_after_detach(client_id)
  end)

  it('expands a snippet before a slow resolve answers', function()
    exec_lua(function()
      vim.o.completeopt = 'menuone,noselect'
      local server = _G._create_server({
        capabilities = { completionProvider = { resolveProvider = true } },
        handlers = {
          ['textDocument/completion'] = function(_, _, callback)
            callback(nil, {
              isIncomplete = false,
              items = { { label = 'hello', insertText = 'hello($0)', insertTextFormat = 2 } },
            })
          end,
          ['completionItem/resolve'] = function(_, item, callback)
            vim.defer_fn(function()
              callback(nil, item)
            end, 100)
          end,
        },
      })
      local client_id = assert(vim.lsp.start({ name = 'dummy', cmd = server.cmd }))
      vim.lsp.completion.enable(true, client_id, 0)
    end)
    feed('S<C-x><C-o>')
    wait_for_pum()
    feed('<C-n><C-y>x')
    eq({ 'hello(x)' }, n.api.nvim_buf_get_lines(0, 0, -1, true))
  end)

  it('clear multiple-lines word', function()
    local completion_list = {
      isIncomplete = false,
      items = {
        {
          label = 'then...end',
          sortText = '0001',
          insertText = 'then\n\t$0\nend',
          kind = 15,
          insertTextFormat = 2,
        },
      },
    }
    exec_lua(function()
      vim.o.completeopt = 'menuone,noselect'
    end)
    local client_id = create_server('dummy', completion_list)
    feed('Sif true <C-X><C-O>')
    wait_for_pum()
    feed('<C-n><C-y>')
    eq(
      { false, { 'if true then', '\t', 'end' } },
      exec_lua(function()
        return {
          vim.snippet.active({ direction = 1 }),
          vim.api.nvim_buf_get_lines(0, 0, -1, true),
        }
      end)
    )
    assert_cleanup_after_detach(client_id)
  end)

  it('prepends prefix for items with different start positions', function()
    local completion_list = {
      isIncomplete = false,
      items = {
        {
          label = 'div.foo',
          insertTextFormat = 2,
          textEdit = {
            newText = '<div class="foo">$0</div>',
            range = { start = { line = 0, character = 0 }, ['end'] = { line = 0, character = 7 } },
          },
        },
        {
          label = 'foobar',
          insertTextFormat = 1,
        },
        {
          label = 'foobaz',
          insertTextFormat = 2,
          textEdit = {
            newText = 'foobaz($0)',
            range = { start = { line = 0, character = 4 }, ['end'] = { line = 0, character = 7 } },
          },
        },
        { label = 'foobuz', insertText = 'foobuz($0)', insertTextFormat = 2 },
      },
    }
    exec_lua(function()
      vim.o.completeopt = 'menu,menuone,noinsert'
    end)
    local client_id = create_server('dummy', completion_list)
    feed('Adiv.foo<C-x><C-O>')
    wait_for_pum()
    feed('<C-Y>')
    eq('<div class="foo"></div>', n.api.nvim_get_current_line())
    eq({ 1, 17 }, n.api.nvim_win_get_cursor(0))

    feed('<Esc>ccdiv.foo<C-x><C-O>')
    wait_for_pum()
    feed('<C-N><C-Y>')
    eq('div.foobar', n.api.nvim_get_current_line())

    feed('<Esc>ccdiv.foo<C-x><C-O>')
    wait_for_pum()
    feed('<C-N><C-N><C-Y>')
    eq('div.foobaz()', n.api.nvim_get_current_line())

    exec_lua(function()
      vim.lsp.completion.enable(false, client_id, 0)
      vim.lsp.completion.enable(true, client_id, 0, {
        convert = function(item)
          return { word = item.label:sub(1, 3) }
        end,
      })
    end)
    feed('<Esc>ccdiv.foo<C-x><C-O>')
    wait_for_pum()
    feed('<C-N><C-N><C-N><C-Y>')
    eq('div.foobuz()', n.api.nvim_get_current_line())

    assert_cleanup_after_detach(client_id)
  end)

  it('does not empty server start boundary', function()
    local completion_list = {
      isIncomplete = false,
      items = {
        {
          label = 'div.foo',
          insertTextFormat = 2,
          textEdit = {
            newText = '<div class="foo">$0</div>',
            range = {
              start = { line = 0, character = 0 },
              ['end'] = { line = 0, character = 7 },
            },
          },
        },
        {
          label = 'foobaz',
          insertTextFormat = 2,
          textEdit = {
            newText = 'foobaz($0)',
            range = { start = { line = 0, character = 4 }, ['end'] = { line = 0, character = 7 } },
          },
        },
      },
    }
    local completion_list2 = {
      isIncomplete = false,
      items = { { insertTextFormat = 1, label = 'foo' } },
    }
    exec_lua(function()
      vim.o.completeopt = 'menu,menuone,noinsert'
    end)
    create_server('dummy', completion_list)
    create_server('dummy2', completion_list2)
    create_server('dummy3', { isIncomplete = false, items = {} })
    feed('Adiv.foo<C-x><C-O>')
    wait_for_pum()
    feed('<C-Y>')
    eq('<div class="foo"></div>', n.api.nvim_get_current_line())
    eq({ 1, 17 }, n.api.nvim_win_get_cursor(0))

    -- The menu starts at the later column of this client.
    local range = { start = { line = 0, character = 4 }, ['end'] = { line = 0, character = 7 } }
    create_server('dummy4', {
      isIncomplete = false,
      items = { { label = 'zzz', textEdit = { newText = 'zzz', range = range } } },
    })
    feed('<Esc>ccdiv.foo<C-x><C-O>')
    wait_for_pum()
    feed('<C-N><C-Y>')
    eq('div.foobaz()', n.api.nvim_get_current_line())

    -- This item starts before the menu.
    feed('<Esc>ccdiv.foo<C-x><C-O>')
    wait_for_pum()
    feed('<C-N><C-P>')
    eq('div.div.foo', n.api.nvim_get_current_line())
    feed('<C-Y>')
    eq('<div class="foo"></div>', n.api.nvim_get_current_line())
  end)

  it('sorts items when fuzzy is enabled and prefix not empty #33610', function()
    local completion_list = {
      isIncomplete = false,
      items = {
        {
          kind = 21,
          label = '-row-end-1',
          sortText = '0327',
          textEdit = {
            newText = '-row-end-1',
            range = {
              ['end'] = { character = 1, line = 0 },
              start = { character = 0, line = 0 },
            },
          },
        },
        {
          kind = 21,
          label = 'w-1/2',
          sortText = '3052',
          textEdit = {
            newText = 'w-1/2',
            range = {
              ['end'] = { character = 1, line = 0 },
              start = { character = 0, line = 0 },
            },
          },
        },
      },
    }
    exec_lua(function()
      vim.o.completeopt = 'menuone,fuzzy'
    end)
    create_server('dummy', completion_list, { trigger_chars = { '-' } })
    feed('Sw-')
    wait_for_pum()
    feed('<C-y>')
    eq('w-1/2', n.api.nvim_get_current_line())
  end)

  describe('selecting an item triggers (snippet) preview', function()
    ---@type lsp.CompletionItem[]
    local incomplete_items = {
      {
        -- detail populated but not documentation
        detail = '(method) nvim__id_array_1(arr: any[]): any[]',
        insertText = 'nvim__id_array_1',
        insertTextFormat = 1,
        kind = 3,
        label = 'nvim__id_array_1(arr)',
        sortText = '0001',
      },
      {
        -- documentation populated but not detail
        documentation = {
          kind = 'markdown',
          value = [[```lua\nfunction vim.api.nvim__id_array_2(arr: any[])\n  -> any[]\n```]],
        },
        insertText = 'nvim__id_array_2',
        insertTextFormat = 1,
        kind = 3,
        label = 'nvim__id_array_2(arr)',
        sortText = '0002',
      },
      {
        insertText = 'for ${1:i} = ${2:1}, ${3:10, 1} do\n\t$0\nend',
        insertTextFormat = 2,
        kind = 15,
        label = 'for i = ..',
        sortText = '0003',
      },
      {
        textEdit = {
          newText = 'for ${1:j} = ${2:1}, ${3:10, 1} do\n\t$0\nend',
          range = {
            start = { character = 0, line = 0 },
            ['end'] = { character = 0, line = 0 },
          },
        },
        insertTextFormat = 2,
        kind = 15,
        label = 'for j = ..',
        sortText = '0004',
      },
      {
        insertText = '_assert_integer(${1:x}, ${2:base?})',
        insertTextFormat = 2,
        kind = 3,
        label = '_assert_integer(x, base)',
        sortText = '0005',
      },
    }
    ---@type lsp.CompletionItem[]
    local complete_items = {
      {
        -- detail not in documentation, should be prepended as code block
        detail = '(method) nvim__id_array_1(arr: any[]): any[]',
        documentation = {
          kind = 'markdown',
          value = [[```lua\nfunction vim.api.nvim__id_array_1(arr: any[])\n  -> any[]\n```]],
        },
        insertText = 'nvim__id_array_1',
        insertTextFormat = 1,
        kind = 3,
        label = 'nvim__id_array_1(arr)',
        sortText = '0001',
      },
      {
        -- detail not in documentation, should be prepended as code block
        detail = '(method) nvim__id_array_2(arr: any[]): any[]',
        documentation = {
          kind = 'markdown',
          value = [[```lua\nfunction vim.api.nvim__id_array_2(arr: any[])\n  -> any[]\n```]],
        },
        insertText = 'nvim__id_array_2',
        insertTextFormat = 1,
        kind = 3,
        label = 'nvim__id_array_2(arr)',
        sortText = '0002',
      },
      {
        -- snippet populated in insertText
        insertText = 'for ${1:i} = ${2:1}, ${3:10, 1} do\n\t$0\nend',
        insertTextFormat = 2,
        kind = 15,
        label = 'for i = ..',
        sortText = '0003',
      },
      {
        -- snippet populated in textEdit.newText
        textEdit = {
          newText = 'for ${1:j} = ${2:1}, ${3:10, 1} do\n\t$0\nend',
          range = {
            start = { character = 0, line = 0 },
            ['end'] = { character = 0, line = 0 },
          },
        },
        insertTextFormat = 2,
        kind = 15,
        label = 'for j = ..',
        sortText = '0004',
      },
      {
        -- detail is in documentation, should not be duplicated
        detail = '_assert_integer',
        documentation = {
          kind = 'plaintext',
          value = [[```lua\nmore doc for vim._assert_integer\n```]],
        },
        insertText = '_assert_integer(${1:x}, ${2:base?})',
        insertTextFormat = 2,
        kind = 3,
        label = '_assert_integer(x, base)',
        sortText = '0005',
      },
    }

    ---@param opts {items:lsp.CompletionItem[], resolved_items:lsp.CompletionItem[]}
    local function run_test(opts)
      local screen = Screen.new(50, 20)
      screen:add_extra_attr_ids({
        [100] = { background = Screen.colors.Plum1, foreground = Screen.colors.Blue },
      })
      local completion_list = {
        isIncomplete = false,
        items = opts.items,
      }
      exec_lua(function()
        vim.o.completeopt = 'menuone,popup'
      end)
      create_server('dummy', completion_list, {
        resolve_result = opts.resolved_items,
      })

      feed('S<C-X><C-O>')
      retry(nil, nil, function()
        local info = exec_lua(function()
          local data = vim.fn.complete_info({ 'selected' })
          if
            not data.preview_winid
            or not vim.api.nvim_win_is_valid(data.preview_winid)
            or not data.preview_bufnr
            or not vim.api.nvim_buf_is_valid(data.preview_bufnr)
          then
            error('preview not ready')
          end
          return table.concat(vim.api.nvim_buf_get_lines(data.preview_bufnr, 0, -1, false), '\n')
        end)
        -- item 1: detail is not in documentation, should be prepended
        neq(nil, info:find('(method) nvim__id_array_1(arr: any[]): any[]', 1, true))
        neq(nil, info:find('function vim.api.nvim__id_array_1', 1, true))
      end)
      screen:expect([[
        nvim__id_array_1^                                  |
        {12:nvim__id_array_1 Function }{100:(method) nvim__id_array}{1: }|
        {4:nvim__id_array_2 Function }{100:_1(arr: any[]): any[]}{4:  }{1: }|
        {4:for i = ..       Snippet  }{100:lua\nfunction vim.api.n}{1: }|
        {4:for j = ..       Snippet  }{100:vim__id_array_1(arr: an}{1: }|
        {4:_assert_integer  Function }{100:y[])\n  -> any[]\n}{4:     }{1: }|
        {1:~                                                 }|*13
        {5:-- INSERT --}                                      |
      ]])
      feed('<C-N>')
      screen:expect([[
        nvim__id_array_2^                                  |
        {4:nvim__id_array_1 Function }{100:(method) nvim__id_array}{1: }|
        {12:nvim__id_array_2 Function }{100:_2(arr: any[]): any[]}{4:  }{1: }|
        {4:for i = ..       Snippet  }{100:lua\nfunction vim.api.n}{1: }|
        {4:for j = ..       Snippet  }{100:vim__id_array_2(arr: an}{1: }|
        {4:_assert_integer  Function }{100:y[])\n  -> any[]\n}{4:     }{1: }|
        {1:~                                                 }|*13
        {5:-- INSERT --}                                      |
      ]])
      feed('<C-N>')
      screen:expect([[
        for i = ..^                                        |
        {4:nvim__id_array_1 Function }{100:for i = 1, 10, 1 do}{1:     }|
        {4:nvim__id_array_2 Function }{100:        }{4:           }{1:     }|
        {12:for i = ..       Snippet  }{100:end}{4:                }{1:     }|
        {4:for j = ..       Snippet  }{1:                        }|
        {4:_assert_integer  Function }{1:                        }|
        {1:~                                                 }|*13
        {5:-- INSERT --}                                      |
      ]])
      feed('<C-N>')
      screen:expect([[
        for j = ..^                                        |
        {4:nvim__id_array_1 Function }{100:for j = 1, 10, 1 do}{1:     }|
        {4:nvim__id_array_2 Function }{100:        }{4:           }{1:     }|
        {4:for i = ..       Snippet  }{100:end}{4:                }{1:     }|
        {12:for j = ..       Snippet  }{1:                        }|
        {4:_assert_integer  Function }{1:                        }|
        {1:~                                                 }|*13
        {5:-- INSERT --}                                      |
      ]])
      feed('<C-N>')
      retry(nil, nil, function()
        local info, ts_highlight, conceallevel = exec_lua(function()
          local data = vim.fn.complete_info({ 'selected' })
          if not data.preview_bufnr or not vim.api.nvim_buf_is_valid(data.preview_bufnr) then
            error('preview not ready')
          end
          return table.concat(vim.api.nvim_buf_get_lines(data.preview_bufnr, 0, -1, false), '\n'),
            vim.b[data.preview_bufnr].ts_highlight or false,
            vim.wo[data.preview_winid].conceallevel
        end)
        neq(nil, info:find('more doc for vim._assert_integer', 1, true))
        local _, count = info:gsub('_assert_integer', '')
        -- item 3: detail '_assert_integer' is in documentation, should not be duplicated
        eq(1, count)
        eq(false, ts_highlight)
        eq(0, conceallevel)
      end)
      screen:expect([[
        _assert_integer(x, base)^                          |
        {4:nvim__id_array_1 Function ```lua\nmore doc for vi}{1: }|
        {4:nvim__id_array_2 Function m._assert_integer\n``` }{1: }|
        {4:for i = ..       Snippet  }{1:                        }|
        {4:for j = ..       Snippet  }{1:                        }|
        {12:_assert_integer  Function }{1:                        }|
        {1:~                                                 }|*13
        {5:-- INSERT --}                                      |
      ]])
    end

    it('when server supports completionItem/resolve', function()
      run_test({ items = incomplete_items, resolved_items = complete_items })
    end)

    it('when server does not support completionItem/resolve', function()
      run_test({ items = complete_items })
    end)
  end)

  it('ignores non-LSP completion metadata on acceptance', function()
    n.command('set completeopt=menuone,noselect')
    create_server('dummy', {})
    feed('i')
    exec_lua(function()
      vim.v.errmsg = ''
      vim.fn.complete(1, { { word = 'other', user_data = { nvim = {} } } })
    end)
    wait_for_pum()
    feed('<C-n><C-y>')
    eq('other', n.api.nvim_get_current_line())
    eq('', n.api.nvim_get_vvar('errmsg'))
  end)

  it('omnifunc works without enable() #38252', function()
    local completion_list = {
      isIncomplete = false,
      items = {
        { label = 'hello' },
        -- Empty snippet insertText must fall back to the label on acceptance.
        { label = 'hallo', insertText = '', insertTextFormat = 2 },
      },
    }
    exec_lua(function()
      local server = _G._create_server({
        capabilities = {
          completionProvider = {
            triggerCharacters = { '.' },
          },
        },
        handlers = {
          ['textDocument/completion'] = function(_, _, callback)
            callback(nil, completion_list)
          end,
        },
      })
      local bufnr = vim.api.nvim_get_current_buf()
      local id = vim.lsp.start({
        name = 'dummy',
        cmd = server.cmd,
      })
      if id then
        vim.lsp.buf_attach_client(bufnr, id)
        vim.bo[bufnr].omnifunc = 'v:lua.vim.lsp.omnifunc'
      end
    end)
    feed('ih<C-x><C-o>')
    wait_for_pum()
    feed('<C-y>')
    eq('hallo', n.api.nvim_get_current_line())
  end)

  it('CompletionItem.preselect', function()
    local completion_list = {
      isIncomplete = false,
      items = {
        { label = 'aaa' },
        { label = 'zzz', preselect = true },
        { label = 'mmm' },
      },
    }
    exec_lua(function()
      vim.o.completeopt = 'menuone,noselect,preselect'
    end)
    create_server('dummy', completion_list)
    feed('i<C-x><C-o>')
    wait_for_pum()
    eq(
      2,
      exec_lua(function()
        return vim.fn.complete_info({ 'selected' }).selected
      end)
    )
  end)

  it('support commitCharacters', function()
    n.command('set completeopt=menuone,menu,noinsert')
    -- from typescript-language-server
    local completion_list = {
      isIncomplete = false,
      items = {
        {
          -- Only whole characters are kept: '\0' and '\169x' are dropped, '=>' becomes '='.
          commitCharacters = { '.', ',', ';', '\0', '(', '=>', '\169x' },
          data = {
            cacheId = 1,
          },
          filterText = '.bar',
          kind = 2,
          label = 'bar',
          sortText = '11',
          textEdit = {
            newText = '.bar',
            range = {
              ['end'] = {
                character = 2,
                line = 0,
              },
              start = {
                character = 1,
                line = 0,
              },
            },
          },
        },
      },
    }
    create_server('dummy', completion_list, { trigger_chars = { '.' } })
    feed('Sf.')
    wait_for_pum()
    feed('(')
    eq('f.bar(', n.api.nvim_get_current_line())

    n.command('set completeopt+=noselect')
    feed('<ESC>Sf.')
    wait_for_pum()
    feed('(')
    eq('f.(', n.api.nvim_get_current_line())

    -- Test that a dropped fragment did not leak: 'x' must not commit, '=' must.
    n.command('set completeopt=menuone,menu,noinsert')
    feed('<ESC>Sf.')
    wait_for_pum()
    feed('x')
    eq('f.x', n.api.nvim_get_current_line())

    feed('<ESC>Sf.')
    wait_for_pum()
    feed('=')
    eq('f.bar=', n.api.nvim_get_current_line())
  end)
end)

describe("vim.lsp.completion: omnifunc + 'autocomplete'", function()
  before_each(function()
    clear()
    exec_lua(create_server_definition)
    exec_lua(function()
      -- enable buffer and omnifunc autocompletion
      -- omnifunc will be the lsp omnifunc
      vim.o.complete = '.,o'
      vim.o.autocomplete = true
    end)

    local completion_list = {
      isIncomplete = false,
      items = {
        { label = 'hello' },
        { label = 'hallo' },
      },
    }
    create_server('dummy', completion_list, { delay = 50 })
  end)

  local function assert_matches(expected)
    retry(nil, nil, function()
      local matches = vim.tbl_map(function(m)
        return m.word
      end, exec_lua('return vim.fn.complete_info({ "items" })').items)
      eq(expected, matches)
    end)
  end

  it('merges with other completions', function()
    exec_lua(function()
      vim.o.complete = 'o,b'
      local buf = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(buf, 'Xcompletion-source')
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'hillo' })
    end)
    feed('ih')
    assert_matches({ 'hillo', 'hallo', 'hello' })
    eq('Xcompletion-source', exec_lua('return vim.fn.complete_info({ "items" })').items[1].menu)
  end)

  it('fuzzy matches without duplication', function()
    -- wait for one completion request to start and then request another before
    -- the first one finishes, then wait for both to finish
    feed('ihillo<cr>h')
    vim.uv.sleep(1)
    feed('e')

    assert_matches({ 'hello' })
  end)
end)
