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
    -- -u NONE does not load plugins, so :Explore does not exist until this
    -- packadd. g:netrw_banner and the listing options are read when the
    -- autoload is sourced, which is the first :Explore, so each example
    -- sets them before that.
    command('packadd netrw')
  end)

  after_each(function()
    rmdir(dir)
  end)

  --- Listing must not push a restored unnamed register out to the provider.
  --- @param opt string 'clipboard' value: unnamed or unnamedplus
  --- @param key string provider variable, without the g: prefix
  --- @param banner integer g:netrw_banner
  --- @param style integer g:netrw_liststyle (0 thin, 1 long, 2 wide, 3 tree)
  --- @param hidepat string|nil g:netrw_list_hide; nil shows every name
  local function listing_keeps_external_clipboard(opt, key, banner, style, hidepat)
    command('let g:netrw_banner = ' .. banner)
    command('let g:netrw_liststyle = ' .. style)
    if hidepat then
      command('let g:netrw_hide = 1')
      command("let g:netrw_list_hide = '" .. hidepat .. "'")
    else
      command('let g:netrw_hide = 0')
      command("let g:netrw_list_hide = ''")
    end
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
    listing_keeps_external_clipboard('unnamedplus', 'dummy_clipboard_plus', 0, 0, nil)
  end)

  it('does not republish the unnamed register on :Explore with unnamed #43519', function()
    listing_keeps_external_clipboard('unnamed', 'dummy_clipboard_star', 0, 0, nil)
  end)

  it('does not republish the unnamed register on :Explore with the banner on #43519', function()
    listing_keeps_external_clipboard('unnamedplus', 'dummy_clipboard_plus', 1, 0, nil)
  end)

  it(
    'does not republish the unnamed register on a tree listing with the banner off #43519',
    function()
      listing_keeps_external_clipboard('unnamedplus', 'dummy_clipboard_plus', 0, 3, nil)
    end
  )

  it('does not republish the unnamed register when hiding with the banner on #43519', function()
    listing_keeps_external_clipboard('unnamedplus', 'dummy_clipboard_plus', 1, 0, 'other')
  end)

  it('does not republish the unnamed register when hiding with the banner off #43519', function()
    listing_keeps_external_clipboard('unnamedplus', 'dummy_clipboard_plus', 0, 0, 'other')
  end)

  it('does not republish when the banner, listing style, or hide list changes #43519', function()
    local key = 'dummy_clipboard_plus'
    command('let g:netrw_banner = 0')
    command('let g:netrw_liststyle = 0')
    command('let g:netrw_hide = 0')
    command([[let g:netrw_list_hide = 'other']])
    command('set clipboard=unnamedplus')
    command('edit ' .. fn.fnameescape(dir .. '/five.txt'))
    command('3delete')
    eq({ { 'baz', '' }, 'V' }, eval('g:' .. key))
    command('let g:' .. key .. " = [['BRAVE_TEXT'], 'v']")
    command('Explore ' .. fn.fnameescape(dir))
    local function kept()
      eq({ { 'BRAVE_TEXT' }, 'v' }, eval('g:' .. key))
      eq('unnamedplus', eval('&clipboard'))
      eq({ 'baz' }, eval([[getreg('"', 1, 1)]]))
    end
    kept()
    -- i cycles the listing style, I toggles the banner, a applies the hide
    -- list, s changes the sort. Each one refreshes through s:PerformListing().
    command('normal i')
    eq(1, eval('w:netrw_liststyle'))
    kept()
    command('normal I')
    eq(1, eval('g:netrw_banner'))
    kept()
    command('normal a')
    eq(1, eval('g:netrw_hide'))
    kept()
    command('normal s')
    eq('time', eval('g:netrw_sort_by'))
    kept()
    command('edit ' .. fn.fnameescape(dir .. '/five.txt'))
    command('1delete')
    eq({ { 'foo', '' }, 'V' }, eval('g:' .. key))
  end)
end)
