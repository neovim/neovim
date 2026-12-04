local t = require('test.unit.testutil')
local ffi = t.ffi
local eq = t.eq

t.describe('Unix PTY', function()
  if t.skip(t.is_os('win'), 'N/A: Only applies to Unix PTYs') then
    return
  end

  local itp = t.gen_itp(t.it)
  local c = t.cimport(
    './src/nvim/os/pty_proc.h',
    './src/nvim/event/proc.h',
    './src/nvim/event/loop.h',
    './src/nvim/eval/typval.h',
    './src/nvim/memory.h'
  )

  local spawned_pty
  t.before_each(function()
    t.child_cleanup_once(function()
      if spawned_pty then
        local proc = ffi.cast('Proc *', spawned_pty)
        c.proc_stop(proc)
        c.proc_wait(proc, 5000, nil)
      end
    end)
  end)

  local function read_size(fd)
    local size = ffi.new('struct winsize[1]')
    eq(0, ffi.C.ioctl(fd, ffi.C.kPOSIXTIOCGWINSZ, size))
    return { size[0].ws_col, size[0].ws_row, size[0].ws_xpixel, size[0].ws_ypixel }
  end

  itp('sets, updates and clears pixel dimensions', function()
    local sleep = vim.fn.exepath('sleep')
    assert(sleep ~= '', 'sleep executable not found')

    local pty = ffi.new('PtyProc[1]', c.pty_proc_init(c.main_loop, nil))
    pty[0].width = 90
    pty[0].height = 32
    pty[0].winsize.ws_xpixel = 900
    pty[0].winsize.ws_ypixel = 640

    local proc = ffi.cast('Proc *', pty)
    proc.events = c.main_loop.events
    proc.argv = ffi.cast('char **', c.xcalloc(3, ffi.sizeof('char *')))
    proc.argv[0] = c.xstrdup(sleep)
    proc.argv[1] = c.xstrdup('30')
    local env = c.tv_dict_alloc()
    proc.env = env
    local status = c.proc_spawn(proc, false, false, false)
    proc.env = nil
    c.tv_dict_free(env)
    eq(0, status)

    spawned_pty = pty
    local fd = pty[0].tty_fd
    eq({ 90, 32, 900, 640 }, read_size(fd))

    c.pty_proc_resize(pty, 90, 32, 1400, 840)
    eq({ 90, 32, 1400, 840 }, read_size(fd))

    c.pty_proc_resize(pty, 90, 32, 0, 0)
    eq({ 90, 32, 0, 0 }, read_size(fd))

    c.proc_stop(proc)
    assert(c.proc_wait(proc, 5000, nil) >= 0, 'PTY child did not exit')
    spawned_pty = nil
  end)
end)
