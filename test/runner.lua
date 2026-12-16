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
  for _, name in ipairs({ 'runtime', 'src', 'test', 'README.md' }) do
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

local root = repo_root()
init_env()

-- Parallel test group (e.g. "api"): defines per-group TMPDIR + log file. The build system runs each
-- group with its own XDG dir (-X) as CWD.
local group = vim.env.TEST_PARALLEL_GROUP
vim.env.TEST_PARALLEL_GROUP = nil -- Don't leak into runners spawned by tests (harness_spec.lua).
if group then
  -- Build system captures stdout+stderr of each group and shows stderr.
  io.output(io.stderr)
end

_G.c_include_path = {}
while _G.arg[1] and vim.startswith(_G.arg[1], '-I') do
  table.insert(_G.c_include_path, string.sub(table.remove(_G.arg, 1), 3))
end
local build_dir --- @type string?
if _G.arg[1] and vim.startswith(_G.arg[1], '-P') then
  build_dir = string.sub(table.remove(_G.arg, 1), 3)
  -- some tests expect absolute paths
  init_build_dir(vim.fs.normalize(vim.fs.abspath(build_dir)), group and ('_%s'):format(group) or '')
end
local run_dir --- @type string?
if _G.arg[1] and vim.startswith(_G.arg[1], '-X') then
  local xdg_dir = string.sub(table.remove(_G.arg, 1), 3)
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

local exit_code = require('test.harness').main(_G.arg)
if build_dir then
  exit_code = check_nvim_log(exit_code)
end
if run_dir then
  vim.fn.delete(run_dir, 'rf')
end
io.stdout:flush()
io.stderr:flush()

os.exit(exit_code)
