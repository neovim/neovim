local uv = vim.uv

---@return string
local function repo_root()
  local source = debug.getinfo(1, 'S').source
  assert(type(source) == 'string' and vim.startswith(source, '@'), 'failed to resolve runner path')
  local script_path = assert(uv.fs_realpath(source:sub(2)), 'failed to resolve runner path')
  return vim.fs.dirname(vim.fs.dirname(script_path))
end

---@param roots string[]
local function prepend_package_roots(roots)
  local entries = {}
  for _, root in ipairs(roots) do
    entries[#entries + 1] = root .. '/?.lua'
    entries[#entries + 1] = root .. '/?/init.lua'
  end

  package.path = table.concat(entries, ';') .. ';' .. package.path
end

--- Inits the env of Nvim instances (and shells) spawned by tests, independent of the user's env.
local function init_env()
  vim.env.LC_ALL = 'en_US.UTF-8' -- Some tests are locale-sensitive.
  vim.env.HISTFILE = '/dev/null' -- Don't write to the user's ~/.bash_history.
  vim.env.NVIM = nil -- Clear $NVIM in case tests are running from Nvim. #11009
  vim.env.XDG_DATA_DIRS = nil
  vim.env.TMUX = nil -- Nvim TUI shouldn't think it's running in tmux. #34173
  vim.env.SSH_CONNECTION = nil -- Default 'statusline' shouldn't show the hostname.
  if vim.fn.has('win32') == 0 then
    vim.env.SHELL = 'sh' -- Tests assume POSIX "sh" and may fail if SHELL=fish. #24941 #6172
  end
end

--- Sets $TMPDIR and $NVIM_LOG_FILE in `build_dir`.
--- @param build_dir string
--- @param suffix string Parallel test group suffix.
local function init_build_dir(build_dir, suffix)
  _G.nvim_build_dir = build_dir
  -- TMPDIR: for testutil.tmpname() and Nvim tempname(). Starts empty, else tmpname() collides with
  -- files from a previous run.
  vim.env.TMPDIR = ('%s/Xtest_tmpdir%s'):format(build_dir, suffix)
  vim.fn.delete(vim.env.TMPDIR, 'rf')
  vim.fn.mkdir(vim.env.TMPDIR, 'p')
  -- Overrides any inherited value: Nvim sets $NVIM_LOG_FILE at startup (log_init), so it is never
  -- unset here.
  vim.env.NVIM_LOG_FILE = ('%s/nvim.log%s'):format(build_dir, suffix)
end

--- Empties the cwd, else tests trip on files from a previous run, then links the repo dirs that tests
--- use via cwd-relative paths ("test/functional/fixtures/…").
--- @param root string Repo root.
local function init_cwd(root)
  local cwd = assert(uv.fs_realpath('.'))
  -- Never empty a real dir, e.g. `-X.` in $HOME.
  assert(
    vim.startswith(vim.fs.basename(cwd), 'Xtest_'),
    ('cwd must be named "Xtest_*": %s'):format(cwd)
  )
  local names = {} --- @type string[]
  for name in vim.fs.dir(cwd) do
    names[#names + 1] = name
  end
  for _, name in ipairs(names) do
    local path = ('%s/%s'):format(cwd, name)
    assert(vim.fn.delete(path, 'rf') == 0, path) -- Deletes symlinks, not their targets.
  end
  for _, name in ipairs({ 'runtime', 'scripts', 'src', 'test', 'README.md' }) do
    local is_dir = name ~= 'README.md'
    local link = ('%s/%s'):format(cwd, name)
    assert(uv.fs_symlink(('%s/%s'):format(root, name), link, { dir = is_dir, junction = is_dir }))
  end
end

--- Sets the XDG dirs in `xdg_dir`.
--- @param xdg_dir string
--- @return string? run_dir Socket dir, to delete after the tests.
local function init_xdg_dir(xdg_dir)
  vim.env.NVIM_RPLUGIN_MANIFEST = xdg_dir .. '/Xtest_rplugin_manifest'
  vim.env.XDG_CONFIG_HOME = xdg_dir .. '/config'
  vim.env.XDG_DATA_HOME = xdg_dir .. '/share'
  vim.env.XDG_STATE_HOME = xdg_dir .. '/state'
  if vim.fn.has('win32') == 0 then
    -- Socket dir (stdpath("run")), deliberately NOT in the build dir. sockaddr_un.sun_path is 104
    -- bytes on macOS/BSD, "/…/build/tmp/nvim.<pid>.<n>" can exceed it. #38623
    local run_dir = ('/tmp/nvim_%d'):format(vim.uv.os_getpid())
    vim.env.XDG_RUNTIME_DIR = run_dir
    vim.fn.mkdir(run_dir, 'p')
    return run_dir
  end
end

--- On CI, fails the run if Nvim logged anything. The harness renames the log to "….displayed" after
--- showing it with a failed test.
--- @param exit_code integer
--- @return integer
local function check_nvim_log(exit_code)
  local harness = require('test.harness')
  local logfile = assert(vim.env.NVIM_LOG_FILE)
  local stat = harness.is_ci() and uv.fs_stat(logfile)
  if not stat or stat.size == 0 then
    return exit_code
  end
  io.write(assert(harness.read_nvim_log(logfile)))
  io.write('$NVIM_LOG_FILE is not empty\n')
  return exit_code ~= 0 and exit_code or 1
end

--- Gets the (parallel) test groups: top-level dirs, plus the top-level test files. Nil if test
--- paths were given (not only --default-path).
--- "test/functional" => {
---   { name = "api", paths = { "test/functional/api" } }, …,
---   { name = "functional", paths = { "test/functional/example_spec.lua" } }
--- }
--- @param argv string[] Harness args.
--- @return { name: string, paths: string[] }[]?
local function find_groups(argv)
  local opts = require('test.harness').parse_args(argv)
  local dir = opts and #opts.paths == 0 and opts.default_path
  if not dir then
    return
  end
  local function is_spec(name)
    return name:match('_spec%.lua$') ~= nil
  end
  local groups = {} --- @type { name: string, paths: string[] }[]
  local files = {} --- @type string[]
  for name, kind in vim.fs.dir(dir) do
    local path = ('%s/%s'):format(dir, name)
    if kind == 'directory' and vim.fs.find(is_spec, { path = path, type = 'file' })[1] then
      groups[#groups + 1] = { name = name, paths = { path } }
    elseif kind == 'file' and is_spec(name) then
      files[#files + 1] = path
    end
  end
  if #files > 0 then
    groups[#groups + 1] = { name = vim.fs.basename(dir), paths = files }
  end
  table.sort(groups, function(a, b)
    return a.name < b.name
  end)
  return groups
end

--- Runs each group in a (parallel) child runner, with its own CWD, XDG dir "<xdg_dir>_<group>",
--- TMPDIR and log file. Streams their output as "<group>| <line>", then prints their summaries and
--- the total.
--- @param groups { name: string, paths: string[] }[]
--- @param args string[] Runner args (-I, -P).
--- @param argv string[] Harness args.
--- @param xdg_dir string
--- @param jobs integer Decides the number of parallel groups.
--- @return integer exit_code (see harness.main())
local function run_groups(groups, args, argv, xdg_dir, jobs)
  local width = 0
  for _, g in ipairs(groups) do
    width = math.max(width, #g.name)
  end
  local timeout = tonumber(vim.env.TEST_TIMEOUT) or 1200 -- Seconds, per group.
  local codes = {} --- @type table<string, integer>
  local started = 0
  local start_time = uv.hrtime()

  local function on_output(name)
    local prefix = ('%s%s| '):format(name, (' '):rep(width - #name))
    local pending = '' -- Incomplete line.
    return function(_, data)
      if not data and pending == '' then
        return
      end
      local lines = vim.split(pending .. (data or '\n'), '\r?\n')
      pending = table.remove(lines)
      for _, line in ipairs(lines) do
        io.write(prefix, line, '\n')
      end
      io.flush()
    end
  end

  local function start(g)
    local dir = ('%s_%s'):format(xdg_dir, g.name)
    vim.fn.mkdir(dir, 'p')
    local cmd = { vim.v.progpath, '-l', ('%s/test/runner.lua'):format(repo_root()) }
    vim.list_extend(cmd, args)
    vim.list_extend(cmd, { '-X' .. dir })
    vim.list_extend(cmd, argv)
    vim.list_extend(cmd, { ('--summary-file=%s/Xtest_summary'):format(dir) })
    vim.list_extend(cmd, g.paths)
    vim.system(cmd, {
      cwd = dir,
      env = { TEST_PARALLEL_GROUP = g.name },
      timeout = timeout * 1000,
      stdout = on_output(g.name),
      stderr = on_output(g.name),
    }, function(result)
      codes[g.name] = result.code
    end)
  end

  vim.wait(math.huge, function()
    local done = vim.tbl_count(codes)
    while started - done < jobs and started < #groups do
      started = started + 1
      start(groups[started])
    end
    return done == #groups
  end, 0) -- Child exits wake the loop.

  local labels = { 'PASSED', 'SKIPPED', 'FAILED', 'ERROR' }
  local total = { groups = 0, tests = 0, PASSED = 0, SKIPPED = 0, FAILED = 0, ERROR = 0 }
  local failed = {} --- @type string[]
  for _, g in ipairs(groups) do
    local code = codes[g.name]
    local f = code ~= 2 and io.open(('%s_%s/Xtest_summary'):format(xdg_dir, g.name))
    if f then
      local summary = f:read('*a')
      f:close()
      io.write(summary)
      -- Counts in the summary (see reporter suite_end()): "PASSED   3 tests." => 3
      local plain = summary:gsub('\27%[[%d;]*m', '')
      local tests = assert(plain:match('\n======== (%d+) tests? from'), summary)
      total.groups = total.groups + 1
      total.tests = total.tests + tonumber(tests)
      for _, label in ipairs(labels) do
        local count = plain:match(('\n%s +(%%d+) %%a+[.,]'):format(label))
        total[label] = total[label] + (tonumber(count) or 0)
      end
    end
    if code == 124 then
      failed[#failed + 1] = ('%s (timeout: %ds)'):format(g.name, timeout)
    elseif code ~= 0 and code ~= 2 then
      failed[#failed + 1] = g.name
    end
  end

  if total.groups > 0 then
    local counts = vim.tbl_map(function(label)
      return ('%s %d'):format(label, total[label])
    end, labels)
    io.write(
      ('\n======== %d %s from %d test %s ran. %s (%.2f ms total)\n'):format(
        total.tests,
        total.tests == 1 and 'test' or 'tests',
        total.groups,
        total.groups == 1 and 'group' or 'groups',
        table.concat(counts, ', '),
        (uv.hrtime() - start_time) / 1e6
      )
    )
  end
  if #failed > 0 then
    io.write(('Failed test groups: %s\n'):format(table.concat(failed, ', ')))
    return 1
  elseif total.groups == 0 then
    io.stderr:write('No tests matched the current selection.\n')
    return 2
  end
  return 0
end

local root = repo_root()
init_env()

-- Parallel test group (e.g. "api"), see run_groups().
local group = vim.env.TEST_PARALLEL_GROUP
vim.env.TEST_PARALLEL_GROUP = nil -- Don't leak into runners spawned by tests (harness_spec.lua).

local args = {} --- @type string[] Runner args, for parallel test groups.
_G.c_include_path = {}
while _G.arg[1] and vim.startswith(_G.arg[1], '-I') do
  local path = vim.fs.abspath(string.sub(table.remove(_G.arg, 1), 3))
  table.insert(_G.c_include_path, path)
  args[#args + 1] = '-I' .. path
end
local build_dir --- @type string?
if _G.arg[1] and vim.startswith(_G.arg[1], '-P') then
  -- some tests expect absolute paths
  build_dir = vim.fs.normalize(vim.fs.abspath(string.sub(table.remove(_G.arg, 1), 3)))
  init_build_dir(build_dir, group and ('_%s'):format(group) or '')
  args[#args + 1] = '-P' .. build_dir
end
local xdg_dir, run_dir --- @type string?, string?
if _G.arg[1] and vim.startswith(_G.arg[1], '-X') then
  xdg_dir = string.sub(table.remove(_G.arg, 1), 3)
  -- normalize to avoid "/./" components and such
  xdg_dir = vim.fs.normalize(vim.fs.abspath(xdg_dir))
  run_dir = init_xdg_dir(xdg_dir)
  -- Nvim's own tests run in the XDG dir (unlike out-of-tree projects, see contrib/plugin_test.mk).
  if uv.fs_realpath(xdg_dir) == uv.fs_realpath('.') then
    init_cwd(root)
  end
end

prepend_package_roots({ root, root .. '/test', '.', './test' })
local entries = { root .. '/src/?.lua', root .. '/runtime/lua/?.lua' }
package.path = table.concat(entries, ';') .. ';' .. package.path
-- Prefer local ./runtime/ source tree if available (may not exist if e.g. the test harness is being
-- used by an external project without fetching the entire Nvim repo).
if uv.fs_stat(root .. '/runtime') then
  vim.env.VIMRUNTIME = root .. '/runtime'
end

-- The harness is not an Nvim instance under test. If its startup server stays
-- visible, serverlist({ peer = true }) can connect back to the runner and wait
-- forever for an RPC response.
if vim.v.servername ~= '' then
  assert(vim.fn.serverstop(vim.v.servername) == 1)
end

-- Parallel test groups need per-group dirs (-P, -X), and don't nest.
local jobs = tonumber(vim.env.TEST_JOBS) or uv.available_parallelism()
local groups = not group and build_dir and xdg_dir and jobs > 1 and find_groups(_G.arg) or {}
local exit_code --- @type integer
if #groups > 1 then
  exit_code = run_groups(groups, args, _G.arg, assert(xdg_dir), jobs)
else
  exit_code = require('test.harness').main(_G.arg)
  if build_dir then
    exit_code = check_nvim_log(exit_code)
  end
end
if run_dir then
  vim.fn.delete(run_dir, 'rf')
end
io.stdout:flush()
io.stderr:flush()

os.exit(exit_code)
