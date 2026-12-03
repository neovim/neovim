-- wgvim: the bundled Mermaid parser (tree-sitter-mermaid) and its queries (|wgvim-mermaid|).
local t = require('test.testutil')
local n = require('test.functional.testnvim')()

local describe, it, before_each, eq = t.describe, t.it, t.before_each, t.eq
local exec_lua, command = n.exec_lua, n.command

describe('mermaid', function()
  before_each(n.clear)

  it('parses the common diagram types without errors', function()
    local samples = {
      flowchart = { 'flowchart LR', '  A[Start] -->|yes| B{Decision}', '  B --> C(Do it)' },
      sequence = { 'sequenceDiagram', '  Alice->>Bob: Hello', '  loop Every minute', '    Bob-->>Alice: Hi', '  end' },
      class = { 'classDiagram', '  Animal <|-- Duck', '  class Duck {', '    +swim()', '  }' },
      state = { 'stateDiagram-v2', '  [*] --> Still', '  Still --> Moving', '  Moving --> [*]' },
      er = { 'erDiagram', '  CUSTOMER ||--o{ ORDER : places' },
      gantt = { 'gantt', '  title Plan', '  section A', '  Task one :a1, 2026-01-01, 30d' },
      gitgraph = { 'gitGraph', '  commit', '  branch dev', '  checkout dev', '  commit' },
      mindmap = { 'mindmap', '  root((wgvim))', '    Sandbox', '    Offline' },
      pie = { 'pie title Pets', '  "Dogs" : 386', '  "Cats" : 85' },
    }
    local errors = exec_lua(function(s)
      local bad = {}
      for name, lines in pairs(s) do
        local tree = vim.treesitter.get_string_parser(table.concat(lines, '\n') .. '\n', 'mermaid'):parse()[1]
        if tree:root():has_error() then
          bad[#bad + 1] = name
        end
      end
      table.sort(bad)
      return bad
    end, samples)
    eq({}, errors)
  end)

  it('the bundled queries compile, and highlight diagram keywords', function()
    local r = exec_lua(function()
      local res = {}
      for _, q in ipairs({ 'highlights', 'injections', 'folds' }) do
        res[q] = pcall(vim.treesitter.query.get, 'mermaid', q)
      end
      vim.api.nvim_buf_set_lines(0, 0, -1, true, { 'flowchart LR', '  A[Start] --> B' })
      vim.treesitter.start(0, 'mermaid')
      res.caps = vim.tbl_map(function(c)
        return c.capture
      end, vim.treesitter.get_captures_at_pos(0, 0, 0))
      return res
    end)
    eq({ highlights = true, injections = true, folds = true, caps = { 'keyword' } }, r)
  end)

  it('*.mmd files use tree-sitter instead of the regex syntax (ftplugin)', function()
    command('filetype plugin on')
    command('edit Xtest_wgvim.mmd')
    eq({ ft = 'mermaid', ts = true, syntax = '', foldexpr = 'v:lua.vim.treesitter.foldexpr()' },
      exec_lua(function()
        return {
          ft = vim.bo.filetype,
          ts = vim.treesitter.highlighter.active[vim.api.nvim_get_current_buf()] ~= nil,
          syntax = vim.bo.syntax,
          foldexpr = vim.wo.foldexpr,
        }
      end))
  end)

  it('```mermaid blocks in Markdown are highlighted as Mermaid', function()
    local r = exec_lua(function()
      vim.api.nvim_buf_set_lines(0, 0, -1, true, {
        '# Notes', '', '```mermaid', 'sequenceDiagram', '    Alice->>Bob: Hello', '```',
      })
      vim.bo.filetype = 'markdown'
      vim.treesitter.start(0, 'markdown')
      vim.treesitter.get_parser(0):parse(true)
      return vim.tbl_map(function(c)
        return c.lang .. ':' .. c.capture
      end, vim.treesitter.get_captures_at_pos(0, 3, 0))
    end)
    eq(true, vim.tbl_contains(r, 'mermaid:keyword'), vim.inspect(r))
  end)

  it('injections into languages wgvim does not bundle (json, html) are left as text', function()
    local r = exec_lua(function()
      vim.api.nvim_buf_set_lines(0, 0, -1, true, {
        'eventmodeling',
        'tf 01 cmd UpdateCart',
        'data CartData `json` {',
        '  { "cart": { "ready": true }}',
        '}',
        'data Page `html` {',
        '  <b>hi</b>',
        '}',
      })
      vim.treesitter.start(0, 'mermaid')
      local ok, err = pcall(function()
        vim.treesitter.get_parser(0):parse(true)
      end)
      return { ok = ok, err = err, children = vim.tbl_keys(vim.treesitter.get_parser(0):children()), errmsg = vim.v.errmsg }
    end)
    eq({ ok = true, children = {}, errmsg = '' }, r)
  end)
end)
