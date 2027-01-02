local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local Screen = require('test.functional.ui.screen')

local describe, it, before_each, after_each = t.describe, t.it, t.before_each, t.after_each
local clear = n.clear
local command = n.command
local expect = n.expect
local eq = t.eq
local feed = n.feed
local api = n.api
local insert = n.insert
local fn = n.fn
local exec = n.exec
local exec_lua = n.exec_lua
local pcall_err = t.pcall_err

local function lastmessage()
  local messages = fn.split(fn.execute('messages'), '\n')
  return messages[#messages]
end

describe('u CTRL-R g- g+', function()
  before_each(clear)

  local function create_history(num_steps)
    if num_steps == 0 then
      return
    end
    insert('1')
    if num_steps == 1 then
      return
    end
    feed('o2<esc>')
    feed('o3<esc>')
    feed('u')
    if num_steps == 2 then
      return
    end
    feed('o4<esc>')
    if num_steps == 3 then
      return
    end
    feed('u')
  end

  local function undo_and_redo(hist_pos, undo, redo, expect_str)
    command('enew!')
    create_history(hist_pos)
    local cur_contents = n.curbuf_contents()
    feed(undo)
    expect(expect_str)
    feed(redo)
    expect(cur_contents)
  end

  -- TODO Look for message saying 'Already at oldest change'
  it('does nothing when no changes have happened', function()
    undo_and_redo(0, 'u', '<C-r>', '')
    undo_and_redo(0, 'g-', 'g+', '')
  end)

  it('undoes a change when at a leaf', function()
    undo_and_redo(1, 'u', '<C-r>', '')
    undo_and_redo(1, 'g-', 'g+', '')
  end)

  it('undoes a change when in a non-leaf', function()
    undo_and_redo(2, 'u', '<C-r>', '1')
    undo_and_redo(2, 'g-', 'g+', '1')
  end)

  it('undoes properly around a branch point', function()
    undo_and_redo(
      3,
      'u',
      '<C-r>',
      [[
      1
      2]]
    )
    undo_and_redo(
      3,
      'g-',
      'g+',
      [[
      1
      2
      3]]
    )
  end)

  it('can find the previous sequence after undoing to a branch', function()
    undo_and_redo(4, 'u', '<C-r>', '1')
    undo_and_redo(4, 'g-', 'g+', '1')
  end)

  it('u restores the pre-change cursor position #5989', function()
    local api = n.api
    local function undo_restores(row, col, keys, pre)
      if pre then
        command(pre)
      end
      api.nvim_buf_set_lines(0, 0, -1, true, { 'this is a test' })
      api.nvim_win_set_cursor(0, { row, col })
      feed(keys)
      feed('u')
      eq({ row, col }, api.nvim_win_get_cursor(0))
    end
    undo_restores(1, 5, 'diw') -- Operator moves to the word start before deleting.
    undo_restores(1, 5, 'd^') -- Backwards motion.
    undo_restores(1, 5, 'atest<Esc>') -- Insert entered after the cursor.
    undo_restores(1, 5, 'viwd')
    undo_restores(1, 2, ',x', 'nnoremap ,x wdiw') -- Mapping: where it was triggered.
    -- i_CTRL-G_u breaks: each block restores to its own start.
    api.nvim_win_set_cursor(0, { 1, 5 })
    feed('ifoo<C-G>ubar<Esc>u')
    eq({ 1, 8 }, api.nvim_win_get_cursor(0))
    feed('u')
    eq({ 1, 5 }, api.nvim_win_get_cursor(0))

    -- Change happened in another window. #42449
    local buf = api.nvim_get_current_buf()
    for _, case in ipairs({ { 2, { 'x' } }, { 0, { 'a', 'b', 'x' } } }) do
      api.nvim_buf_set_lines(buf, 0, -1, true, { 'a', 'b', 'c' })
      command('let &undolevels = &undolevels')
      command('new')
      api.nvim_buf_set_lines(buf, case[1], -1, true, case[2])
      command('close')
      feed('u')
      eq({ 3, 0 }, api.nvim_win_get_cursor(0), case[1])
    end

    -- Change happened while hidden (setbufline() edits in a temporary window).
    api.nvim_buf_set_lines(buf, 0, -1, true, { 'a', 'b', 'c' })
    command('let &undolevels = &undolevels')
    command('enew')
    fn.setbufline(buf, 3, 'x')
    command(('buffer %d'):format(buf))
    feed('u')
    eq({ 3, 0 }, api.nvim_win_get_cursor(0))
  end)

  describe('undo works correctly when writing in Insert mode', function()
    before_each(function()
      exec([[
        edit Xtestfile.txt
        set undolevels=100 undofile
        write
      ]])
    end)

    after_each(function()
      command('bwipe!')
      os.remove('Xtestfile.txt')
      os.remove('Xtestfile.txt.un~')
    end)

    -- oldtest: Test_undo_after_write()
    it('using <Cmd> mapping', function()
      command('imap . <Cmd>write<CR>')
      feed('Otest.<CR>boo!!!<Esc>')
      expect([[
        test
        boo!!!
        ]])

      feed('u')
      expect([[
        test
        ]])

      feed('u')
      expect('')
    end)

    it('using Lua mapping', function()
      exec_lua([[
        vim.api.nvim_set_keymap('i', '.', '', {callback = function()
          vim.cmd('write')
        end})
      ]])
      feed('Otest.<CR>boo!!!<Esc>')
      expect([[
        test
        boo!!!
        ]])

      feed('u')
      expect([[
        test
        ]])

      feed('u')
      expect('')
    end)

    it('using RPC call', function()
      feed('Otest')
      command('write')
      feed('<CR>boo!!!<Esc>')
      expect([[
        test
        boo!!!
        ]])

      feed('u')
      expect([[
        test
        ]])

      feed('u')
      expect('')
    end)
  end)
end)

describe(':undo! command', function()
  before_each(function()
    clear()
    feed('i1 little bug in the code<Esc>')
    feed('o1 little bug in the code<Esc>')
    feed('oTake 1 down, patch it around<Esc>')
    feed('o99 little bugs in the code<Esc>')
  end)

  it('works', function()
    command('undo!')
    expect([[
      1 little bug in the code
      1 little bug in the code
      Take 1 down, patch it around]])
    feed('<C-r>')
    eq('Already at newest change', lastmessage())
  end)

  it('works with arguments', function()
    command('undo! 2')
    expect([[
      1 little bug in the code
      1 little bug in the code]])
    feed('<C-r>')
    eq('Already at newest change', lastmessage())
  end)

  it('correctly sets alternative redo', function()
    feed('uo101 little bugs in the code<Esc>')
    command('undo!')
    feed('<C-r>')
    expect([[
      1 little bug in the code
      1 little bug in the code
      Take 1 down, patch it around
      99 little bugs in the code]])

    feed('uuoTake 2 down, patch them around<Esc>')
    feed('o101 little bugs in the code<Esc>')
    command('undo! 2')
    feed('<C-r><C-r>')
    expect([[
      1 little bug in the code
      1 little bug in the code
      Take 1 down, patch it around
      99 little bugs in the code]])

    -- The root header: its alternate must take over as the root, not only as the redo branch.
    command('new')
    feed('ia<Esc>')
    feed('u')
    feed('ib<Esc>')
    -- seq 2 is the root, with seq 1 nested as its alternate.
    local tree = fn.undotree()
    eq(2, tree.seq_last)
    eq(1, #tree.entries)
    eq(2, tree.entries[1].seq)
    eq(1, tree.entries[1].alt[1].seq)
    command('undo!')
    expect('')
    -- seq 1 is the root now, nothing nested, and it is the redo position.
    tree = fn.undotree()
    eq(1, tree.seq_last)
    eq(1, #tree.entries)
    eq({ seq = 1, curhead = 1 }, t.pick(tree.entries[1], 'seq', 'curhead', 'alt'))
    feed('<C-r>')
    expect('a')
  end)

  it('fails when attempting to redo or move to different undo branch', function()
    eq(
      'Vim(undo):E5767: Cannot use :undo! to redo or move to a different undo branch',
      pcall_err(command, 'undo! 4')
    )
    feed('u')
    eq(
      'Vim(undo):E5767: Cannot use :undo! to redo or move to a different undo branch',
      pcall_err(command, 'undo! 4')
    )
    feed('o101 little bugs in the code<Esc>')
    feed('o101 little bugs in the code<Esc>')
    eq(
      'Vim(undo):E5767: Cannot use :undo! to redo or move to a different undo branch',
      pcall_err(command, 'undo! 4')
    )
  end)
end)

describe('undotree()', function()
  before_each(clear)

  --- Gets the `source` and `chan` of each undo entry.
  local function sources(buf)
    return vim.tbl_map(function(entry)
      return { source = entry.source, chan = entry.chan }
    end, fn.undotree(buf or fn.bufnr()).entries)
  end

  it('source="reload" on buffer reload', function()
    local reload = { source = 'reload' }
    local dir = t.tmpname(false)
    local file = dir .. '/file'
    n.mkdir_p(dir)
    t.finally(function()
      n.rmdir(dir)
    end)

    t.write_file(file, 'a\n')
    command(('set autoread undofile undodir=%s | edit %s'):format(dir, file))
    feed('Ab<Esc>')
    command('write')
    t.write_file(file, 'external\n')
    command('checktime')
    feed('Ac<Esc>')
    eq({ {}, reload, {} }, sources())
    feed('uuu<C-r><C-r><C-r>')
    expect('externalc')
    eq({ {}, reload, {} }, sources())
    command('write | edit!')
    eq({ {}, reload, {}, reload }, sources())

    -- Restored from the undofile.
    command(('write | enew | bwipeout # | edit %s'):format(file))
    eq({ {}, reload, {}, reload }, sources())

    -- Not an edit: updating the quickfix buffer (by RPC here) moves extmarks without saving undo.
    command('copen')
    fn.setqflist({ { text = 'a' }, { text = 'b' } })
    fn.setqflist({ { text = 'c' } })
    local qfbuf = fn.getqflist({ qfbufnr = 0 }).qfbufnr
    eq({ {} }, sources(qfbuf))
  end)

  it('source="rpc" on edit by non-UI RPC clients', function()
    local rpc = { source = 'rpc', chan = api.nvim_get_chan_info(0).id }

    feed('ityped<Esc>')
    api.nvim_buf_set_lines(0, -1, -1, true, { 'rpc1' })
    exec_lua(function()
      vim.cmd('normal orpc2') -- Calls nvim_exec2().
    end)
    eq({ {}, rpc, rpc }, sources())
    feed('uuu<C-r><C-r><C-r>')
    expect('typed\nrpc2\nrpc1')
    eq({ {}, rpc, rpc }, sources())

    -- Change is added to the entry of typed text.
    feed('otyped')
    api.nvim_buf_set_lines(0, -1, -1, true, { 'rpc3' })
    feed('<Esc>')
    eq({ {}, rpc, rpc, {} }, sources())

    -- Autocmd and user command triggered by the client run as their definer.
    feed(':autocmd User Foo call append("$", "user")<CR>')
    feed(
      ':lua vim.api.nvim_create_user_command("Foo", function() vim.fn.append("$", "lua") end, {})<CR>'
    )
    command('doautocmd User Foo')
    command('Foo')
    eq({ {}, rpc, rpc, {}, {}, {} }, sources())

    -- Undofile does not store "chan".
    local undofile = t.tmpname(false)
    t.finally(function()
      os.remove(undofile)
    end)
    command('wundo! ' .. undofile)
    command('rundo ' .. undofile)
    eq({ {}, { source = 'rpc' }, { source = 'rpc' }, {}, {}, {} }, sources())

    -- Two clients share an entry, in a buffer that is not current.
    local buf = api.nvim_create_buf(true, false)
    local other = n.connect(fn.serverstart())
    api.nvim_buf_set_lines(buf, 0, -1, true, { 'client1' })
    eq({ rpc }, sources(buf))
    eq(true, (other:request('nvim_buf_set_lines', buf, -1, -1, true, { 'client2' })))
    eq({ { source = 'rpc' } }, sources(buf))

    -- Callback that runs while the client's request is waiting is not "rpc".
    command('enew!')
    exec_lua(function()
      vim.schedule(function()
        vim.api.nvim_buf_set_lines(0, 0, -1, true, { 'scheduled' })
      end)
      vim.wait(1000, function()
        return vim.api.nvim_get_current_line() == 'scheduled'
      end)
    end)
    eq({ {} }, sources())

    -- UI acts for the user.
    Screen.new()
    command('enew!')
    api.nvim_paste('pasted', true, -1)
    expect('pasted')
    eq({ {} }, sources())
  end)
end)

describe("opening file when 'undofile' is on", function()
  before_each(function()
    clear({ args = { '--cmd', 'set undofile' } })
  end)

  it("does not crash when 'undodir' contains empty entry", function()
    command('set undodir=,.')
    command('edit test/functional/fixtures/bigfile.txt')
    n.assert_alive()
  end)
end)

describe('undo file', function()
  before_each(clear)

  --- Offset of the first undo entry in `blob`: magic bytes 0xf5 0x18, followed by 4-byte ue_top,
  --- ue_bot, ue_lcount, ue_size.
  local function find_entry(blob)
    for i = 1, #blob - 18 do
      if blob:byte(i) == 0xf5 and blob:byte(i + 1) == 0x18 then
        local ok = true
        -- This expects the ue_xx values to be small, so other data (e.g. a timestamp) containing
        -- the magic bytes is not mistaken for an entry.
        for field = 0, 3 do
          local off = i + 2 + field * 4
          ok = ok
            and blob:byte(off) == 0
            and blob:byte(off + 1) == 0
            and blob:byte(off + 2) == 0
            and blob:byte(off + 3) <= 8
        end
        if ok then
          return i
        end
      end
    end
  end

  --- Offset of undo header `seq` in `blob`: magic bytes 0x5f 0xd0, followed by 4-byte uh_next,
  --- uh_prev, uh_alt_next, uh_alt_prev, uh_seq.
  local function find_header(blob, seq)
    local seq_bytes = ('\0\0\0%c'):format(seq)
    for i = 1, #blob - 22 do
      if
        blob:byte(i) == 0x5f
        and blob:byte(i + 1) == 0xd0
        and blob:sub(i + 18, i + 21) == seq_bytes
      then
        return i
      end
    end
  end

  -- If a corrupted entry is not rejected on load, it would be linked into the undo tree, then
  -- u_undoredo() acts on its line numbers and u_freeentry() walks ue_array.
  it('rejects corrupted entry or header (E825)', function()
    local txt = t.tmpname()
    local undo = txt .. '.undo'

    t.write_file(txt, 'one\ntwo\n')
    command('edit ' .. txt)
    -- Undo tree: 1 -> {2 -> 4, 3}.
    n.exec([[
      set undolevels=100
      call setline(1, ['three', 'four'])
      let &ul = &ul
      call setline(1, 'a')
      let &ul = &ul
      undo
      call setline(1, 'b')
      let &ul = &ul
      undo 2
      call setline(1, 'c')
      write
    ]])
    command('wundo! ' .. undo)
    command('rundo ' .. undo)

    local blob = assert(t.read_file(undo))
    local entry = assert(find_entry(blob))
    local header = assert(find_header(blob, 4))

    --- Writes `bytes` over `blob` at `pos` and reads it via :rundo.
    local function rundo(pos, bytes)
      t.write_file(undo, blob:sub(1, pos - 1) .. bytes .. blob:sub(pos + #bytes))
      return pcall_err(command, 'rundo ' .. undo)
    end

    -- ue_size larger than the file can hold.
    for _, bad in ipairs({ '\127\255\255\240', '\255\255\255\255' }) do
      eq(
        ('Vim(rundo):E825: Corrupted undo file (entry size): %s'):format(undo),
        rundo(entry + 14, bad)
      )
    end

    -- Negative ue_top/ue_bot/ue_lcount.
    for field = 0, 2 do
      eq(
        ('Vim(rundo):E825: Corrupted undo file (entry lnum): %s'):format(undo),
        rundo(entry + 2 + field * 4, '\255\255\255\251')
      )
    end

    -- uh_next of header 4 is 3 instead of its parent 2: a change after undo would link 4 from 3
    -- too, then u_blockfree() frees it twice.
    eq('\0\0\0\2', blob:sub(header + 2, header + 5))
    eq(
      ('Vim(rundo):E825: Corrupted undo file (header links): %s'):format(undo),
      rundo(header + 2, '\0\0\0\3')
    )
  end)

  it('uses the old "%" name if it exists #42311', function()
    local dir = 'Xtest_undo_dir'
    t.finally(function()
      vim.fs.rm('Xtest_file')
      vim.fs.rm(dir, { recursive = true })
    end)
    command(('set undofile undodir=%s/'):format(dir))
    command('edit Xtest_file')
    feed('iline 1<esc>')
    command('set ul=100')
    feed('oline 2<esc>')
    command('write')
    command('bwipeout')

    local new_name = fn.undofile('Xtest_file')
    local old_name = ('%s/%s'):format(
      dir,
      vim.fs.abspath('Xtest_file'):gsub(t.is_os('win') and '[:/\\]' or '/', '%%')
    )
    assert(os.rename(new_name, old_name))

    for _, suffix in ipairs({ '', '/', '//' }) do
      command('set undodir=' .. dir .. suffix)
      eq(old_name, fn.undofile('Xtest_file'))
      command('edit Xtest_file')
      feed('u')
      expect('line 1')
      command('bwipeout!')
    end
  end)
end)

describe("'undolevels' option", function()
  before_each(clear)

  it('restored after -1, non-current buffer change #42447', function()
    -- Changing a non-current buffer while 'undolevels' < 0 sets b_u_synced=false with no header.
    local function repro(set)
      return exec_lua(([[
        local b = vim.api.nvim_create_buf(false, true)
        %s = -1
        vim.api.nvim_buf_set_lines(b, 0, -1, false, { 'a' })
        %s = 1000
        vim.api.nvim_buf_set_lines(b, 0, -1, false, { 'b' })
        vim.api.nvim_buf_call(b, function() vim.cmd.undo() end)
        return vim.api.nvim_buf_get_lines(b, 0, -1, false)
      ]]):format(set, set))
    end
    eq({ 'a' }, repro('vim.o.undolevels')) -- Global.
    eq({ 'a' }, repro('vim.bo[b].undolevels')) -- Buffer-local.
  end)
end)
