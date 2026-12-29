local t = require('test.testutil')
local n = require('test.functional.testnvim')()

local describe, it, before_each, after_each = t.describe, t.it, t.before_each, t.after_each
local clear = n.clear
local eq = t.eq
local environ = n.fn.environ
local exists = n.fn.exists
local system = n.fn.system
local nvim_prog = n.nvim_prog
local command = n.command
local eval = n.eval
local setenv = n.fn.setenv

describe('vim.fn.environ()', function()
  it("$VAR reads (multibyte) envvar, irrespective of 'isident'", function()
    -- Decoy envvar "\195" (the first byte of "é"): $é must not read it. (Windows can't set it.)
    clear({ env = { ['é'] = 'x', ['aあ'] = 'y', ['\195'] = not t.is_os('win') and 'bad' or nil } })
    command('set isident=') -- Does not matter.
    eq('x', eval('$é'))
    eq('y', eval('$aあ'))
    command("cgetexpr ['$é/$aあ-z:1:text']") -- Quickfix expands $VAR in filenames.
    eq('x/y-z', n.fn.bufname(n.fn.getqflist()[1].bufnr))
  end)

  it('exists() handles empty env variable', function()
    clear({ env = { EMPTY_VAR = '' } })
    eq(1, exists('$EMPTY_VAR'))
    eq(0, exists('$DOES_NOT_EXIST'))
  end)

  it('handles empty env variable', function()
    clear({ env = { EMPTY_VAR = '' } })
    eq('', environ()['EMPTY_VAR'])
    -- vim.env returns nil if the value is empty string. 🤷
    eq(vim.NIL, n.exec_lua('return vim.env.EMPTY_VAR'))
    eq(nil, environ()['DOES_NOT_EXIST'])
    eq(vim.NIL, n.exec_lua('return vim.env.DOES_NOT_EXIST'))
  end)

  it('forces uppercase keys on Windows #39443', function()
    if not t.is_os('win') then
      return
    end
    clear({ env = { mixed_Case_Var = 'val' } })
    eq('val', environ()['MIXED_CASE_VAR'])
    eq(nil, environ()['mixed_Case_Var'])
  end)

  it('results match getenv()', function()
    clear()
    eq(
      true,
      n.exec_lua([[
        local env = vim.fn.environ()
        assert(vim.tbl_count(env) > 10, 'environ() should have some env vars!')
        for k, v in pairs(env) do
          if v ~= '' and vim.fn.getenv(k) ~= v and vim.fn.getenv(k) ~= v:gsub('\\', '/') then
            error(('environ()[%q] = %q, but vim.fn.getenv(%q) = %q'):format(k, v, k, vim.fn.getenv(k)))
          end
        end
        return true
      ]])
    )
  end)
end)

describe('empty $HOME', function()
  local original_home = os.getenv('HOME')

  before_each(clear)

  -- recover $HOME after each test
  after_each(function()
    if original_home ~= nil then
      setenv('HOME', original_home)
    end
    os.remove('test_empty_home')
    os.remove('./~')
  end)

  local function tilde_in_cwd()
    -- get files in cwd
    command("let test_empty_home_cwd_files = split(globpath('.', '*'), '\n')")
    -- get the index of the file named '~'
    command('let test_empty_home_tilde_index = index(test_empty_home_cwd_files, "./~")')
    return eval('test_empty_home_tilde_index') ~= -1
  end

  local function write_and_test_tilde()
    system({
      nvim_prog,
      '-u',
      'NONE',
      '-i',
      'NONE',
      '--headless',
      '-c',
      'write test_empty_home',
      '+q',
    })
    eq(false, tilde_in_cwd())
  end

  it("'~' folder not created in cwd if $HOME and related env not defined", function()
    command('unlet $HOME')
    write_and_test_tilde()

    command("let $HOMEDRIVE='C:'")
    command("let $USERPROFILE='C:\\'")
    write_and_test_tilde()

    command('unlet $HOMEDRIVE')
    write_and_test_tilde()

    command('unlet $USERPROFILE')
    write_and_test_tilde()

    command("let $HOME='%USERPROFILE%'")
    command("let $USERPROFILE='C:\\'")
    write_and_test_tilde()
  end)

  it("'~' folder not created in cwd if writing a file with invalid $HOME", function()
    setenv('HOME', '/path/does/not/exist')
    write_and_test_tilde()
  end)

  it("'~' folder not created in cwd if writing a file with $HOME=''", function()
    command("let $HOME=''")
    write_and_test_tilde()
  end)
end)

describe('with duplicate environment variables', function()
  if t.skip(t.is_os('win'), 'N/A for Windows') then
    return
  end

  local nvim0 ---@type test.Session

  before_each(function()
    nvim0 = clear()
    local server_pipe = n.new_pipename()
    n.fn.jobstart({
      n.testprg('shell-test'),
      'EXECVE',
      'FOO=old',
      'FOO=new',
      '--',
      n.nvim_prog,
      n.nvim_prog,
      '--clean',
      '--headless',
      '--listen',
      server_pipe,
    })
    t.retry(nil, nil, function()
      t.neq(nil, vim.uv.fs_stat(server_pipe))
    end)
    n.set_session(n.connect(server_pipe))
  end)

  after_each(function()
    n.expect_exit(n.command, 'qall!')
    nvim0:close()
    n.set_session(nil)
  end)

  it('environ() keep the last value', function()
    eq('new', eval("environ()['FOO']"))
  end)

  it('jobstart() keeps the last value #43472', function()
    n.api.nvim_set_var('args', { n.testprg('printenv-test'), 'FOO' })
    n.api.nvim_set_var('job_opts', { stdout_buffered = true })
    command('call jobwait([jobstart(g:args, g:job_opts)])')
    eq({ 'new' }, eval('g:job_opts.stdout'))
    eq('', n.api.nvim_get_vvar('errmsg'))
  end)
end)
