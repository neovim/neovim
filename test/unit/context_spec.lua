local t = require('test.unit.testutil')
local itp = t.gen_itp(t.it)

local eq = t.eq
local ffi = t.ffi
local lib = t.cimport('./src/nvim/context.h', './src/nvim/globals.h')

itp('ctx_restore() after failed ctx_switch() preserves Visual mode', function()
  lib.firstwin = nil -- Fails because curwin is not in curtab.
  lib.Visual.active = true
  local cs = ffi.new('CtxSwitch[1]')
  local freed_win = ffi.cast('win_T *', 8) -- Must not be dereferenced.
  for _, win in ipairs({ lib.curwin, freed_win }) do
    eq(false, lib.ctx_switch(cs, win, nil, nil, 0))
    lib.ctx_restore(cs)
    eq(true, lib.Visual.active)
  end
end)
