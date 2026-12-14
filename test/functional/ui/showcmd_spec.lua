local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local Screen = require('test.functional.ui.screen')

t.describe('showcmd', function()
  t.before_each(n.clear)

  for _, case in ipairs({
    { 'β123456789', 'β123456789' },
    { '界12345678', '界12345678' },
    { 'β<Space><Space>x', 'β<20><20>x' },
  }) do
    t.it('shows ten cells of a pending mapping starting with ' .. case[1], function()
      local screen = Screen.new(40, 5)
      n.command('set showcmd notimeout noruler')
      n.command('nnoremap ' .. case[1] .. 'a <Nop>')
      n.feed(case[1])
      screen:expect({ any = case[2] })
      n.feed('a')
    end)
  end
end)
