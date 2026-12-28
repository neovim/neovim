local t = require('test.testutil')
local n = require('test.functional.testnvim')()

local describe, it, before_each, after_each = t.describe, t.it, t.before_each, t.after_each
local clear = n.clear
local command = n.command
local eq = t.eq
local eval = n.eval
local fn = n.fn
local mkdir = t.mkdir
local rmdir = n.rmdir
local source = n.source
local write_file = t.write_file

describe('netrw clipboard', function()
  local dir

  before_each(function()
    clear()
    dir = t.tmpname(false)
    mkdir(dir)
    write_file(dir .. '/five.txt', 'foo\nbar\nbaz\nbip\nbop\n')
    write_file(dir .. '/other.txt', 'other\n')
    -- g:clipboard must be set before 'clipboard' enables the provider.
    source([[
      let g:clipboard = {
      \  'name': 'testclip',
      \  'copy': {
      \     '+': {lines, regtype -> extend(g:, {'dummy_clipboard_plus': [lines, regtype]}) },
      \     '*': {lines, regtype -> extend(g:, {'dummy_clipboard_star': [lines, regtype]}) },
      \   },
      \  'paste': {
      \     '+': {-> get(g:, 'dummy_clipboard_plus', [])},
      \     '*': {-> get(g:, 'dummy_clipboard_star', [])},
      \  },
      \  'cache_enabled': 1,
      \}
    ]])
    command('set noswapfile shortmess+=F')
    -- Banner is read when netrw's autoload is sourced. -u NONE does not
    -- load plugins, so :Explore does not exist until this packadd.
    command('let g:netrw_banner = 0')
    command('packadd netrw')
  end)

  after_each(function()
    rmdir(dir)
  end)

  --- Listing must not push a restored unnamed register out to the provider.
  --- @param opt string
  --- @param key string
  local function listing_keeps_external_clipboard(opt, key)
    command('set clipboard=' .. opt)
    command('edit ' .. fn.fnameescape(dir .. '/five.txt'))
    command('3delete')
    eq({ { 'baz', '' }, 'V' }, eval('g:' .. key))
    command('let g:' .. key .. " = [['BRAVE_TEXT'], 'v']")
    command('Explore ' .. fn.fnameescape(dir))
    eq({ { 'BRAVE_TEXT' }, 'v' }, eval('g:' .. key))
    eq(opt, eval('&clipboard'))
    eq({ 'baz' }, eval([[getreg('"', 1, 1)]]))
    command('edit ' .. fn.fnameescape(dir .. '/five.txt'))
    command('1delete')
    eq({ { 'foo', '' }, 'V' }, eval('g:' .. key))
  end

  it('does not republish the unnamed register on :Explore with unnamedplus #43519', function()
    listing_keeps_external_clipboard('unnamedplus', 'dummy_clipboard_plus')
  end)

  it('does not republish the unnamed register on :Explore with unnamed #43519', function()
    listing_keeps_external_clipboard('unnamed', 'dummy_clipboard_star')
  end)
end)
