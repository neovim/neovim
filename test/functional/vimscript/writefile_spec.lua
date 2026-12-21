local t = require('test.testutil')
local n = require('test.functional.testnvim')()

local describe, it, before_each, after_each = t.describe, t.it, t.before_each, t.after_each
local mkdir = t.mkdir
local clear = n.clear
local eq = t.eq
local fn = n.fn
local api = n.api
local exec_lua = n.exec_lua
local read_file = t.read_file
local write_file = t.write_file
local pcall_err = t.pcall_err
local command = n.command

local fname = 'Xtest-functional-eval-writefile'
local dname = fname .. '.d'
local dfname_tail = '1'
local dfname = vim.fs.joinpath(dname, dfname_tail)
local ddname_tail = '2'
local ddname = vim.fs.joinpath(dname, ddname_tail)

before_each(function()
  mkdir(dname)
  mkdir(ddname)
  clear()
end)

after_each(function()
  os.remove(fname)
  os.remove(dfname)
  vim.uv.fs_rmdir(ddname)
  vim.uv.fs_rmdir(dname)
end)

describe('writefile()', function()
  it('writes empty list to a file', function()
    eq(nil, read_file(fname))
    eq(0, fn.writefile({}, fname))
    eq('', read_file(fname))
    os.remove(fname)
    eq(nil, read_file(fname))
    eq(0, fn.writefile({}, fname, 'b'))
    eq('', read_file(fname))
    os.remove(fname)
    eq(nil, read_file(fname))
    eq(0, fn.writefile({}, fname, 'ab'))
    eq('', read_file(fname))
    os.remove(fname)
    eq(nil, read_file(fname))
    eq(0, fn.writefile({}, fname, 'a'))
    eq('', read_file(fname))
  end)

  it('writes list with an empty string to a file', function()
    command(('call writefile([$XXX_NONEXISTENT_VAR_XXX], "%s", "b")'):format(fname))
    eq('', read_file(fname))
    command(('call writefile([$XXX_NONEXISTENT_VAR_XXX], "%s")'):format(fname))
    eq('\n', read_file(fname))
  end)

  it('writes list with a null string to a file', function()
    command(('call writefile([v:_null_string], "%s", "b")'):format(fname))
    eq('', read_file(fname))
    command(('call writefile([v:_null_string], "%s")'):format(fname))
    eq('\n', read_file(fname))
  end)

  it('writes a null blob to a file', function()
    eq(0, fn.writefile({ 'line1' }, fname, 'b'))
    eq('line1', read_file(fname))
    command(('call writefile(v:_null_blob, "%s")'):format(fname))
    eq('', read_file(fname))
  end)

  it('appends to a file', function()
    eq(nil, read_file(fname))
    eq(0, fn.writefile({ 'abc', 'def', 'ghi' }, fname))
    eq('abc\ndef\nghi\n', read_file(fname))
    eq(0, fn.writefile({ 'jkl' }, fname, 'a'))
    eq('abc\ndef\nghi\njkl\n', read_file(fname))
    os.remove(fname)
    eq(nil, read_file(fname))
    eq(0, fn.writefile({ 'abc', 'def', 'ghi' }, fname, 'b'))
    eq('abc\ndef\nghi', read_file(fname))
    eq(0, fn.writefile({ 'jkl' }, fname, 'ab'))
    eq('abc\ndef\nghijkl', read_file(fname))
  end)

  it('correctly treats NLs', function()
    eq(0, fn.writefile({ '\na\nb\n' }, fname, 'b'))
    eq('\0a\0b\0', read_file(fname))
    eq(0, fn.writefile({ 'a\n\n\nb' }, fname, 'b'))
    eq('a\0\0\0b', read_file(fname))
  end)

  it('writes with s and S', function()
    eq(0, fn.writefile({ '\na\nb\n' }, fname, 'bs'))
    eq('\0a\0b\0', read_file(fname))
    eq(0, fn.writefile({ 'a\n\n\nb' }, fname, 'bS'))
    eq('a\0\0\0b', read_file(fname))
  end)

  it('correctly overwrites file', function()
    eq(0, fn.writefile({ '\na\nb\n' }, fname, 'b'))
    eq('\0a\0b\0', read_file(fname))
    eq(0, fn.writefile({ 'a\n' }, fname, 'b'))
    eq('a\0', read_file(fname))
  end)

  it('writes Lua (binary) strings', function()
    eq(0, exec_lua([[return vim.fn.writefile('foo\0bar', ..., 'b')]], fname))
    eq('foo\0bar', read_file(fname))
  end)

  it('writes RPC-API (binary) String', function()
    eq(0, api.nvim_call_function('writefile', { 'foobar', fname }))
    eq('foobar', read_file(fname))
    eq(0, api.nvim_call_function('writefile', { 'foo\0bar', fname }))
    eq('foo\0bar', read_file(fname))
    command(('call writefile("foo", "%s")'):format(fname))
    eq('foo', read_file(fname))
  end)

  it('shows correct file name when supplied numbers', function()
    api.nvim_set_current_dir(dname)
    eq(
      "Vim(call):E482: Can't open file 2 for writing: illegal operation on a directory",
      pcall_err(command, ('call writefile([42], %s)'):format(ddname_tail))
    )
  end)

  it('writefile(..., "p") creates missing parent directories', function()
    os.remove(dname)
    eq(nil, read_file(dfname))
    eq(0, fn.writefile({ 'abc', 'def', 'ghi' }, dfname, 'p'))
    eq('abc\ndef\nghi\n', read_file(dfname))
    os.remove(dfname)
    os.remove(dname)
    eq(nil, read_file(dfname))
    eq(0, fn.writefile({ '\na\nb\n' }, dfname, 'pb'))
    eq('\0a\0b\0', read_file(dfname))
    os.remove(dfname)
    os.remove(dname)
    eq(
      'Vim(call):E32: No file name',
      pcall_err(command, ('call writefile([], "%s", "p")'):format(dfname .. '.d/'))
    )
    eq(
      "Vim(call):E482: Can't open file ./ for writing: illegal operation on a directory",
      pcall_err(command, 'call writefile([], "./", "p")')
    )
    eq(
      "Vim(call):E482: Can't open file . for writing: illegal operation on a directory",
      pcall_err(command, 'call writefile([], ".", "p")')
    )
  end)

  it('errors out with invalid arguments', function()
    write_file(fname, 'TEST')
    eq(
      'Vim(call):E119: Not enough arguments for function: writefile',
      pcall_err(command, 'call writefile()')
    )
    eq(
      'Vim(call):E119: Not enough arguments for function: writefile',
      pcall_err(command, 'call writefile([])')
    )
    eq(
      'Vim(call):E118: Too many arguments for function: writefile',
      pcall_err(command, ('call writefile([], "%s", "b", 1)'):format(fname))
    )
    for _, arg in ipairs({ '0', '0.0', 'function("tr")', '{}' }) do
      eq(
        'Vim(call):E475: Invalid argument: writefile() first argument must be a List or a Blob',
        pcall_err(command, ('call writefile(%s, "%s", "b")'):format(arg, fname))
      )
    end
    n.feed((':call writefile("test", "%s", "b")<CR>'):format(fname))
    eq(
      'E475: Invalid argument: writefile() first argument must be a List or a Blob',
      n.eval('v:errmsg')
    )
    for _, args in ipairs({ '[], %s, "b"', '[], "' .. fname .. '", %s' }) do
      eq(
        'Vim(call):E730: Using a List as a String',
        pcall_err(command, ('call writefile(%s)'):format(args:format('[]')))
      )
      eq(
        'Vim(call):E731: Using a Dictionary as a String',
        pcall_err(command, ('call writefile(%s)'):format(args:format('{}')))
      )
      eq(
        'Vim(call):E729: Using a Funcref as a String',
        pcall_err(command, ('call writefile(%s)'):format(args:format('function("tr")')))
      )
    end
    eq(
      'Vim(call):E5060: Unknown flag: «»',
      pcall_err(command, ('call writefile([], "%s", "bs«»")'):format(fname))
    )
    eq('TEST', read_file(fname))
  end)

  it('does not write to file if error in list', function()
    local args = '["tset"] + repeat([%s], 3), "' .. fname .. '"'
    eq(
      'Vim(call):E805: Expected a Number or a String, Float found',
      pcall_err(command, ('call writefile(%s)'):format(args:format('0.0')))
    )
    eq(nil, read_file(fname))
    write_file(fname, 'TEST')
    eq(
      'Vim(call):E745: Expected a Number or a String, List found',
      pcall_err(command, ('call writefile(%s)'):format(args:format('[]')))
    )
    eq('TEST', read_file(fname))
    eq(
      'Vim(call):E728: Expected a Number or a String, Dictionary found',
      pcall_err(command, ('call writefile(%s)'):format(args:format('{}')))
    )
    eq('TEST', read_file(fname))
    eq(
      'Vim(call):E703: Expected a Number or a String, Funcref found',
      pcall_err(command, ('call writefile(%s)'):format(args:format('function("tr")')))
    )
    eq('TEST', read_file(fname))
  end)
end)
