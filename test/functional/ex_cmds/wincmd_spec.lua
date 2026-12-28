local t = require('test.testutil')
local n = require('test.functional.testnvim')()

local describe, it = t.describe, t.it
local clear = n.clear
local eq = t.eq
local fn = n.fn
local command = n.command

it(':wincmd accepts a count', function()
  clear()
  command('vsplit')
  eq(1, fn.winnr())
  command('wincmd 2 w')
  eq(2, fn.winnr())
end)

describe(":close with 'winfixwidth'", function()
  --- Closes the left window, with "a" and "b" above "c" on its right.
  --- @return integer[] widths of a, b and c
  local function close_left(a_opts, b_opts, c_opts)
    clear()
    command('set noequalalways columns=120')
    command('vsplit | wincmd l | split | vsplit')
    for i, opts in ipairs({ a_opts, b_opts, c_opts }) do
      command(('%dwindo setlocal %s'):format(i + 1, opts))
    end
    eq({ 60, 29, 29, 59 }, fn.map({ 1, 2, 3, 4 }, 'winwidth(v:val)'))
    command('1close')
    return fn.map({ 1, 2, 3 }, 'winwidth(v:val)')
  end

  it("does not resize the window if the others have 'winfixheight'", function()
    eq({ 29, 90, 120 }, close_left('winfixwidth', 'winfixheight', 'winfixheight'))
  end)

  it('fills the screen if all windows have it', function()
    eq({ 90, 29, 120 }, close_left('winfixwidth', 'winfixwidth', 'winfixwidth'))
  end)
end)
