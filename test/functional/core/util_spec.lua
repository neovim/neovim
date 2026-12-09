local t = require('test.testutil')
local n = require('test.functional.testnvim')()

local describe, it, before_each = t.describe, t.it, t.before_each
local exec_lua = n.exec_lua
local pcall_err = t.pcall_err

describe('vim._core.util', function()
  before_each(n.clear)

  describe('do_or_select()', function()
    it('rejects an empty list', function()
      t.matches(
        'Empty items!',
        pcall_err(exec_lua, function()
          require('vim._core.util').do_or_select({}, {}, function() end)
        end)
      )
    end)

    it('chooses the only item itself, and otherwise delegates to the picker', function()
      exec_lua(function()
        local picker_args
        vim.ui.select = function(...)
          picker_args = { ... }
        end
        local items, opts = { 'first', 'second' }, { prompt = 'Choose:' }
        local chosen
        local function on_choice(...)
          chosen = { ... }
        end
        require('vim._core.util').do_or_select({ 'only' }, opts, on_choice)
        assert(vim.deep_equal(chosen, { 'only', 1 }) and picker_args == nil)
        require('vim._core.util').do_or_select(items, opts, on_choice)
        assert(vim.deep_equal(picker_args, { items, opts, on_choice }))
      end)
    end)
  end)

  describe('collect_ordered()', function()
    it('orders results by index, drops nils, and completes once', function()
      exec_lua(function()
        local completions = {} --- @type string[][]
        local report = require('vim._core.util').collect_ordered(3, function(results)
          completions[#completions + 1] = results
        end)
        report(3, 'c')
        report(1, 'a')
        assert(#completions == 0)
        report(2, nil)
        assert(#completions == 1 and vim.deep_equal(completions[1], { 'a', 'c' }))
      end)
    end)

    it('completes immediately with nothing to collect', function()
      exec_lua(function()
        local results
        require('vim._core.util').collect_ordered(0, function(got)
          results = got
        end)
        assert(vim.deep_equal(results, {}))
      end)
    end)
  end)

  describe('shorten_path()', function()
    it('shortens paths for display', function()
      exec_lua(function()
        local shorten_path = require('vim._core.util').shorten_path
        local home, cwd = vim.fn.expand('~'), vim.fn.getcwd()
        local base = vim.fs.joinpath(home, 'project')
        local root = cwd
        while vim.fs.dirname(root) ~= root do
          root = vim.fs.dirname(root)
        end
        local relative = 'Xcore-util-path/main.c'
        local outside = vim.fs.joinpath(root, relative)
        local cases = {
          { vim.fs.joinpath(base, 'src/main.c'), base, 'src/main.c' },
          { vim.fs.joinpath(home, 'other/main.c'), nil, '~/other/main.c' },
          { vim.fs.joinpath(home, 'other/main.c'), base, '~/other/main.c' },
          { vim.fs.joinpath(home, 'project-other/main.c'), base, '~/project-other/main.c' },
          { outside, nil, outside },
          -- Existing directories must not gain a trailing slash.
          { cwd, nil, vim.fn.fnamemodify(cwd, ':~') },
          { relative, nil, shorten_path(vim.fs.joinpath(cwd, relative)) },
        }
        for _, case in ipairs(cases) do
          local actual = shorten_path(case[1], case[2])
          assert(actual == case[3], ('expected %q, got %q'):format(case[3], actual))
        end
      end)
    end)
  end)
end)
