local t = require('test.testutil')
local n = require('test.functional.testnvim')()

local describe, it, before_each = t.describe, t.it, t.before_each
local clear, eq = n.clear, t.eq
local feed, command, eval = n.feed, n.command, n.eval
local api, fn = n.api, n.fn

describe('RegisterChanged', function()
  local record_events = 'let g:events = []'
    .. ' | autocmd RegisterChanged * call add(g:events, deepcopy(v:event))'

  local function set_lines(...)
    api.nvim_buf_set_lines(0, 0, -1, true, { ... })
  end

  --- Gets and clears the events so far.
  local function take_events()
    n.poke_eventloop() -- The event is deferred.
    local events = eval('g:events')
    command('let g:events = []')
    return events
  end

  --- Asserts all events since the last check, each formatted as
  --- "regname reason [operator] [visual] [>points_to]".
  local function expect(expected)
    local actual = {}
    for i, e in ipairs(take_events()) do
      actual[i] = ('%s %s'):format(e.regname, e.reason)
        .. (e.operator ~= '' and ' ' .. e.operator or '')
        .. (e.visual and ' visual' or '')
        .. (e.points_to and ' >' .. e.points_to or '')
    end
    eq(expected, actual)
  end

  before_each(function()
    clear({ args = { '--cmd', record_events } })
    command('set rtp^=test/functional/fixtures') -- Fake clipboard.
    set_lines('alpha', 'beta', 'gamma')
  end)

  it('payload', function()
    n.exec_lua(function()
      _G.data = {}
      vim.api.nvim_create_autocmd('RegisterChanged', {
        callback = function(ev)
          table.insert(_G.data, ev.data)
        end,
      })
    end)
    feed('"ayy')
    command('let @/ = "x"')
    local events = take_events()
    eq({
      { regname = 'a', reason = 'yank', operator = 'y', visual = false },
      { regname = '"', reason = 'yank', operator = 'y', visual = false, points_to = 'a' },
      { regname = '/', reason = 'search', operator = '', visual = false },
    }, events)
    eq(events, n.exec_lua('return _G.data'))
  end)

  it('pattern matches the register name', function()
    command('autocmd! RegisterChanged')
    command(
      [[autocmd RegisterChanged a,\* call add(g:events, expand('<amatch>') .. ':' .. expand('<afile>'))]]
    )
    command([[call setreg('a', 'x') | call setreg('b', 'x') | call setreg('*', 'x')]])
    eq({ 'a:', '*:' }, take_events()) -- The register name is not a file name.
  end)

  it('handler can change registers and text', function()
    command([[autocmd RegisterChanged g call setreg('h', 'x') | call setline(1, 'handler')]])
    command([[s/alpha/\=setreg('g', 'x')/]]) -- Text is locked during the write.
    expect({ '/ search', 'g setreg', 'h setreg' })
    eq('handler', api.nvim_get_current_line())
  end)

  it('yank, delete, change', function()
    feed('"ayy"Ayy')
    expect({ 'a yank y', '" yank y >a', 'a yank y', '" yank y >a' })
    eq({ 'alpha', 'alpha' }, fn.getreg('a', 1, 1))

    feed('Vyvd')
    expect({ '0 yank y visual', '" yank y visual >0', '- delete d visual', '" delete d visual >-' })
    feed('cwX<Esc>')
    expect({ '- delete c', '" delete c >-', '. insert' })
    command('2yank a')
    expect({ 'a yank y', '" yank y >a' })

    -- op_delete() repoints @" from the named register to "1, except when appending.
    feed('"bdd')
    expect({ 'b delete d', '" delete d >b', '1 delete d', '" delete d >1' })
    feed('"Bdd')
    expect({ 'b delete d', '" delete d >b', '2 shift', '1 delete d' })
    feed('"_dd')
    expect({})
  end)

  it('numbered registers shift', function()
    set_lines(unpack(fn['repeat']({ 'x' }, 12)))
    command('let @3 = "x"')
    feed('dd') -- Empties "3.
    expect({ '3 setreg', '3 shift', '4 shift', '1 delete d', '" delete d >1' })

    feed(('dd'):rep(9))
    take_events()
    feed('dd')
    expect({
      '2 shift',
      '3 shift',
      '4 shift',
      '5 shift',
      '6 shift',
      '7 shift',
      '8 shift',
      '9 shift',
      '1 delete d',
      '" delete d >1',
    })
  end)

  it('fires for every write in a burst', function()
    set_lines(unpack(fn['repeat']({ 'x' }, 200)))
    command('%normal! "Ayy')
    eq(400, #take_events())
  end)

  it('setreg() and :let', function()
    command([[call setreg('a', 'x') | let @a = 'x']])
    expect({ 'a setreg', 'a setreg' })

    -- Repointing @" fires even if its value is the same.
    command([[call setreg('b', 'x', 'u') | call setreg('"', { 'points_to': 'a' })]])
    expect({ 'b setreg', '" setreg >b', '" setreg >a' })
    command([[call setreg('c', { 'regcontents': 'x', 'isunnamed': v:true })]])
    expect({ 'c setreg', '" setreg >c' })

    -- @" is written as "0.
    command([[let @" = 'via-quote']])
    expect({ '0 setreg', '" setreg >0' })
    eq('via-quote', fn.getreg('0'))
  end)

  it('recording', function()
    feed('qcjjqqaq')
    expect({ 'c record', 'a record' })
    feed('yyq"jjq')
    expect({ '0 yank y', '" yank y >0', '0 record', '" record >0' })
    eq('jj', fn.getreg('0'))
  end)

  it(':redir', function()
    -- Clears the register, then appends each piece of output.
    command('redir @e | echo "x" | redir END')
    expect({ 'e redir', 'e redir', 'e redir' })
    command('redir @e | let @f = "x" | redir END')
    expect({ 'e redir', 'f setreg' })
  end)

  it('search pattern', function()
    feed('/beta<CR>')
    expect({ '/ search' })
    feed('n')
    expect({})
    command('%s/gamma/x/')
    expect({ '/ search' })
    command('let @/ = "x"')
    expect({ '/ search' })
    fn.searchcount({ pattern = 'alpha' })
    expect({})
    eq('x', fn.getreg('/'))
  end)

  it('expression, command-line, and inserted text', function()
    command('let @= = "1"')
    feed('"=2<CR>p')
    expect({ '= expr', '= expr' })

    feed(':let g:x = 1<CR>:let g:x = 1<CR>')
    expect({ ': cmdline', ': cmdline' })
    feed('@:')
    command('let g:x = 2')
    expect({})

    feed('ix<Esc>ix<Esc>rZ')
    expect({ '. insert', '. insert', '. insert' })
  end)

  it('shada, except at startup', function()
    local shada = t.tmpname()
    -- The file has a search and a substitute pattern; the last used one is @/.
    for _, patterns in ipairs({
      's/x/x/e | let @/ = "shada"',
      'let @/ = "x" | s/shada/x/e',
    }) do
      clear()
      command(('let @a = "shada" | %s | wshada! %s'):format(patterns, shada))
      clear({ args = { '-i', shada, '--cmd', record_events } })
      expect({})
      eq({ 'shada', 'shada' }, { fn.getreg('a'), fn.getreg('/') })

      command('let @a = "x" | let @/ = "x"')
      take_events()
      command('rshada! ' .. shada)
      expect({ 'a shada', '/ shada' })
      eq({ 'shada', 'shada' }, { fn.getreg('a'), fn.getreg('/') })
    end
    os.remove(shada)
  end)

  it('clipboard: fires on write, not read', function()
    feed('"+yy')
    expect({ '+ yank y', '" yank y >+' })
    command("let g:test_clip['+'] = [['other-app'], 'v']")
    eq('other-app', fn.getreg('+'))
    expect({})
    command('set clipboard=unnamedplus')
    feed('yy')
    expect({ '0 yank y', '" yank y >0' })
  end)

  it('does not fire for "%, "#, or nvim_load_context()', function()
    command('edit Xone | edit Xtwo | let @# = "Xone"')
    eq({ 'Xtwo', 'Xone' }, { fn.getreg('%'), fn.getreg('#') })
    expect({})

    command('let @z = "saved"')
    local ctx = api.nvim_get_context({ types = { 'regs' } })
    command('let @z = "x"')
    take_events()
    api.nvim_load_context(ctx)
    expect({})
    eq('saved', fn.getreg('z'))
  end)

  it('multicursor: fires for the primary cursor and the joined result', function()
    set_lines('one two', 'three four')
    feed('Qjwb')
    expect({})
    feed('dw')
    expect({ '- delete d', '" delete d >-' })
    local ns = api.nvim_create_namespace('nvim.multicursor')
    api.nvim_buf_clear_namespace(0, ns, 0, -1)
    expect({ '0 setreg', '" setreg >0', '- setreg' })
    eq({ 'one ', 'three ' }, fn.getreg('0', 1, 1))
  end)
end)
