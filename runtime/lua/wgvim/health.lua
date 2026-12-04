-- wgvim: ":checkhealth wgvim" reports the sandbox (|wgvim-sandbox|).

local M = {}

-- Whether a file can be created in `dir`: tried for real, because access() does not see Landlock.
-- Created exclusively (O_EXCL), so that an existing file or symlink of that name in a shared
-- directory is never opened, let alone truncated.
local function can_create(dir)
  local probe = ('%s/.wgvim-health-%d-%08x'):format(
    dir,
    vim.uv.os_getpid(),
    math.random(0, 0x7fffffff)
  )
  local fd = vim.uv.fs_open(probe, 'wx', 384) -- O_WRONLY|O_CREAT|O_EXCL, mode 0600
  if not fd then
    return false
  end
  vim.uv.fs_close(fd)
  vim.uv.fs_unlink(probe)
  return true
end

--- Warns about directories in options that wgvim writes to which the sandbox does not allow.
local function check_option_dirs(health)
  local opts = {
    { 'undodir', vim.o.undofile, 'undo files (E828)' },
    { 'directory', vim.o.swapfile, 'swap files' },
    { 'backupdir', vim.o.backup or vim.o.writebackup, 'backup files' },
  }
  for _, o in ipairs(opts) do
    local name, used, what = o[1], o[2], o[3]
    if used then
      -- The first usable entry is used. "." (the file's directory) is left to the file rules.
      for entry in vim.gsplit(vim.o[name], ',', { plain = true }) do
        local dir = vim.fn.fnamemodify(vim.fn.expand((entry:gsub('//+$', ''))), ':p'):gsub('/$', '')
        if entry == '.' or entry:match('^%./') then
          break
        elseif vim.fn.isdirectory(dir) == 1 then
          if can_create(dir) then
            health.ok(("'%s' is writable: %s"):format(name, dir))
          else
            health.warn(
              ("'%s' is outside the sandbox, %s cannot be written: %s"):format(name, what, dir),
              {
                ("Remove the '%s' setting from your config: the default (%s) is in the sandbox"):format(
                  name,
                  vim.api.nvim_get_option_info2(name, {}).default
                ),
              }
            )
          end
          break
        end
      end
    end
  end
end

local function check_sandbox()
  local health = vim.health
  local i = vim.api.nvim__sandbox_info()

  health.start('Sandbox (:help wgvim-sandbox)')
  if i.net_filter then
    health.ok('Network filter: only Unix sockets can be created (in every mode)')
  else
    health.warn('No network filter (only built for Linux on x86-64 and AArch64)', {
      'Programs started from wgvim can use the network',
    })
  end
  if i.status == 'active' then
    health.ok(('Active (Landlock ABI %d, %d rules)'):format(i.abi, #i.rules))
  elseif i.status == 'off' then
    health.warn(
      'Off: ' .. i.reason,
      { 'Start wgvim without "--sandbox off" or $WGVIM_SANDBOX=off' }
    )
    return
  else
    health.warn(('Not active (%s): %s'):format(i.status, i.reason), {
      'Landlock needs Linux 5.13 or later (RHEL 9.6 or later)',
    })
    return
  end

  if i.network then
    health.ok('TCP connections and listening are blocked')
  else
    health.info(
      ('TCP is not blocked by the sandbox: this kernel has Landlock ABI %d (needs 4)'):format(i.abi)
    )
  end
  if i.seccomp then
    health.ok(
      'System call filter: only Unix sockets, no connect() to existing sockets'
        .. (i.connect and ' (except wgvim\'s own, for :restart)' or '')
        .. ', no System V IPC, no io_uring'
    )
  else
    health.warn('No system call filter (only built for x86-64 and AArch64)', {
      'UDP and other protocols, connecting to existing Unix sockets (D-Bus, ssh-agent) '
        .. 'and System V IPC are not blocked',
    })
  end
  if i.clipboard ~= '' then
    health.ok('Clipboard helper: ' .. i.clipboard .. ' (runs outside the sandbox, copy/paste only)')
  elseif i.seccomp and not i.connect then
    health.info('No clipboard helper: copying uses OSC 52 when available (see :help wgvim-sandbox)')
  end
  if (i.terminals or 0) > 0 then
    health.ok(
      ('%d terminals reserved for :terminal; no other terminal can be opened '
        .. '(:help wgvim-sandbox-terminals)'):format(i.terminals)
    )
  else
    health.warn('No terminals for :terminal', {
      'wgvim could not reserve any when it started (a wgvim inside a wgvim terminal cannot)',
      ':help wgvim-sandbox-terminals',
    })
  end
  if (i.git_watch or '') ~= '' then
    health.ok(
      ('Watching %d git files in %s and the other writable directories for changes '
        .. '(:help wgvim-sandbox-git)'):format(i.git_watch_files, i.git_watch)
    )
    if not i.git_watch_tree then
      health.warn('The writable directories could not all be read (too many, or too slow)', {
        'A git repository that a program adds to one of them may not be reported',
        'Start wgvim in the project directory rather than in one that holds many projects',
      })
    end
  end
  if i.scoped then
    health.ok('Signals and abstract Unix sockets outside the sandbox are blocked')
  else
    health.info(
      ('Processes outside the sandbox can be signalled: Landlock ABI %d (needs 6)'):format(i.abi)
    )
  end
  for _, note in ipairs(i.notes) do
    health.warn(note)
  end
  check_option_dirs(health)

  local names = {
    ro = 'read-only',
    rx = 'read and execute',
    rw = 'read-write',
    rwx = 'read-write and execute',
    dev = 'device',
  }
  health.start('Sandbox rules')
  for _, r in ipairs(i.rules) do
    local line = ('%-24s %s'):format(names[r.access] or r.access, r.path)
    if r.ok then
      health.info(line)
    else
      health.warn(line .. ': ' .. r.error)
    end
  end
end

--- Harper, the grammar and spell checker (|wgvim-harper|): installed, the pinned build, and
--- where the sandbox lets it run from.
--- @param health table vim.health
function M.check_harper(health)
  health.start('Harper (:help wgvim-harper)')
  local path = vim.fn.exepath('harper-ls')
  if path == '' then
    health.info('harper-ls is not installed (optional): scripts/install-harper.sh installs it')
    return
  end
  local real = vim.uv.fs_realpath(path) or path
  local home = vim.uv.os_homedir() or ''
  if home ~= '' and vim.startswith(real, home .. '/.cargo/') then
    health.error(('harper-ls is in %s, which the sandbox does not let programs run from'):format(real), {
      'Install it with scripts/install-harper.sh (into ~/.local/bin)',
    })
    return
  end
  local pin = require('wgvim.harper').pin_of(real)
  if pin then
    health.ok(('harper-ls %s, the pinned build (%s)'):format(pin.version, real))
  else
    health.warn(('%s is not a pinned Harper build (SHA-256 %s)'):format(
      real,
      require('wgvim.harper').file_sha256(real) or '?'
    ), {
      'Install the pinned release with scripts/install-harper.sh; its dependencies are the ones'
        .. ' audited in contrib/harper/',
    })
  end
  local enabled = vim.lsp.is_enabled and vim.lsp.is_enabled('harper_ls')
  if enabled then
    -- The limit in the command it is started with (see runtime/lsp/harper_ls.lua).
    local cmd = (vim.lsp.config.harper_ls or {}).cmd
    local kb = type(cmd) == 'table' and tonumber(cmd[#cmd])
    if kb then
      health.ok(('Enabled, memory limited to %d MB'):format(math.floor(kb / 1024)))
    else
      health.warn('Enabled, without the memory limit of the shipped configuration', {
        'Keep the cmd of runtime/lsp/harper_ls.lua, or limit memory in your own',
      })
    end
  else
    health.info("Not enabled: add vim.lsp.enable('harper_ls') to your config")
  end
end

function M.check()
  check_sandbox()
  M.check_harper(vim.health)
end

return M
