# wgvim network and security audit

Policy (set by the wgvim maintainers): the editor needs no network access.
Network functionality that is near-identical to what **Vim 8.2** already had may
stay after review; anything newer than Vim 8.2 is audited or removed.

Scope: code reachable from the editor itself and, since rows 27 to 33, the programs that the
editor starts (`:!curl`, `jobstart()`, `vim.system()`, `:terminal`, LSP servers).  The editor's
own network code is removed (rows 1 to 26).  Programs it starts cannot be changed, so they are
confined instead: a system call filter that allows Unix sockets only, in every mode, and the
Landlock sandbox by default.  "Limits of what wgvim enforces" below says which layer enforces
what, and what is left when a layer is turned off.

Status: rows marked **DONE** are implemented on `master` (a commit shown in a row is from the
former `wgvim-hardening` branch); the others are open decisions. Evidence is from reading this
tree at the commit named in `NOTICE`. How each DONE row was tested is in the commit message.

An independent review on 2026-12-03 (next section) found 15 issues, among them two rows of
this document that were wrong (11 and 13).  Rows it touches carry a "Review 2026-12-03" note.
All fifteen were acted on by 2026-12-04: ten are fixed, three are fixed in part, and two could
only be documented.  What is still open is listed under "Open after the fixes of 2026-12-04",
after the table of findings.

## Independent review (2026-12-03)

Reviewed: commit `f3170e6` (master, 2026-12-02).  The threat model was an outside party who
controls what the operator opens (a file, a repository), or a program that turns hostile inside
the sandbox (a plugin, an LSP server, a tool run with `:!`).  The two guiding principles were
tested as written: nothing talks to the network, and nothing leaves the sandbox.

Method:

- The tree was compared with neovim/neovim at the snapshot commit (`d299306`).  After the
  nvim/wgvim rename is set aside, 140 files differ, 88 upstream paths are gone, and 56 are
  new; every changed hunk under `src/` and every
  file wgvim adds under `src/`, `cmake*/`, `runtime/lua/wgvim/`, `runtime/lsp/`,
  `contrib/selinux/`, `scripts/` (release and install scripts), and `.github/workflows/` was read.
- Every archive in `deps/` was unpacked and compared file by file with its upstream tag or
  commit, fetched from the upstream repository.
- wgvim was built from this tree (Ubuntu 24.04, GCC 13, kernel 6.18, Landlock ABI 7) and probed
  from inside the sandbox as an unprivileged user.  "Verified" below means a probe was run and
  its result observed; "by reading" means the code was read but not exercised.

Severity: **High** breaks a stated guarantee in a default or likely setup, or leaves the sandbox
without the operator being told.  **Medium** weakens the sandbox materially or needs a
precondition.  **Low** is defence in depth.

### Findings

Status on 2026-12-04: every finding has been acted on.  The last column of each row starts with
what was done and the commit; the rest of the row describes the tree as reviewed.  **FIXED**
means that the finding no longer reproduces and a test in the commit shows it.  **PARTLY
FIXED** names what is left.  **DOCUMENTED** is for what the kernel does not let wgvim control.
What is still open is collected after the table.

| ID | Severity | Finding | Evidence | Recommendation |
|----|----------|---------|----------|----------------|
| R1 | High | **`:checkhealth` contacts github.com.**  `check_sysinfo()` in `runtime/lua/vim/health/health.lua` runs `git ls-remote --tags https://github.com/neovim/neovim` (or `git ls-remote … HEAD refs/tags/nightly`) whenever `git` is installed: an update check, inherited from upstream.  The same function builds a "Create Bug Report on GitHub" link to neovim/neovim, which the README asks users not to use.  Rows 11 and 13 said there was none | Verified.  With `--sandbox off`, `git-remote-https` opens a TCP socket and connects.  With the sandbox on, the same call is made and only seccomp stops it (`socket(AF_INET)` = `EAFNOSUPPORT`).  `scripts/smoke-test.sh` runs this code on every CI run; it went unnoticed because the call fails quietly without a network | **FIXED** `56304b9`: the update check and the link are deleted, with the test described.  As recommended: Delete `check_stable_version()`, `check_head_hash()`, their call site, and the bug-report winbar.  Add a test that runs `:checkhealth` with a stand-in `git` first in `$PATH` and fails if it is called |
| R2 | High | **The sandbox fails open, and takes the network filter with it.**  When Landlock is missing or fails (RHEL 9.0 to 9.5, a kernel booted without `lsm=landlock`, the thread check), `landlock_init()` returns before `install_seccomp()`, so the socket filter, the only thing that stops child programs (and R1) from using the network, is not installed either.  The operator is told only in the log file and in `:checkhealth wgvim`.  `--sandbox require` does not require the filter: if seccomp cannot be installed (or on an architecture other than x86-64/AArch64) the status is still "active" | Verified by making the three Landlock system calls return `ENOSYS`: status "unavailable", `seccomp=false`, no message on the terminal, `socket(AF_INET)` allowed in a child, `~/.ssh` readable.  The `require` behaviour by reading | **FIXED** `2094045`: a network filter (Unix sockets only, no io_uring, no foreign ABI) is installed first thing in `main()` in every mode, `--sandbox off` included, and wgvim exits if it cannot be; with the default `on`, wgvim exits when Landlock or the sandbox's filter is unavailable; `require` now means the same as `on`.  Not done: a minimum Landlock ABI (the operator's kernels are not known yet).  Side effects are in `:help wgvim-network-filter` (`sudo` does not work even with `--sandbox off`).  As recommended: Install the socket-family filter independently of Landlock (it needs only seccomp), and decide whether `--sandbox off` should keep it (a separate, explicit switch for the network would match the first principle).  Print a one-line warning on the terminal at startup whenever the sandbox is not fully active.  Make `require` mean Landlock **and** seccomp, with a minimum ABI (3 for truncate, 6 for signals) |
| R3 | High | **The `.git` watch (row 31) can be bypassed, so the delayed escape through git goes unreported.**  (a) `.git/commondir` is not recorded: a sandboxed program writes it to point at a directory it controls, and git then reads `config` and hooks from there while `.git/config` is unchanged.  (b) No watcher is started when the working directory has no `.git` directory at startup (or `.git` is a file), so a repository created during the session, there or in a subdirectory, is never compared.  (c) A sandboxed process that outlives wgvim (`setsid`, double fork) makes the change after the report.  (d) On kernels without signal scoping (Landlock ABI < 6) the watcher can be stopped with `SIGSTOP`; `waitpid(WNOHANG)` then reports nothing and wgvim exits silently, which the "stopped early" message does not cover | (a), (b), and (c) verified: in each case a `core.fsmonitor` command planted from inside the sandbox ran outside it on the next `git status`, and wgvim printed no warning (the plain `.git/config` case is reported correctly).  (d) by reading; this kernel has ABI 7 | **FIXED** `2f5a5bd` (detection; prevention was not attempted): (a) `commondir` and the git directory it names are recorded; (b) the watcher reads every directory the sandbox can write to and records each `.git` (directory, file, or symlink) and each directory that looks like a repository without a work tree, whether or not there was a repository at startup; (c) the outermost wgvim process ends every program left in the sandbox before the watcher compares, with `kill(-1, SIGKILL)` under Landlock signal scoping (ABI 6) and by descent as a child subreaper below that; (d) the watcher acknowledges its comparison, and wgvim says so when the acknowledgement is missing.  The watcher also says when wgvim did not exit in the usual way.  Limits are under "Open after the fixes".  As recommended: Record `.git` itself (absent, file, or directory), `commondir`, and `gitdir` files, and start the watcher even when there is no repository yet.  Have the watcher send an explicit "compared" byte, and print the "check did not run" message whenever it is missing (covers kill and stop).  Make the outermost process a child subreaper and kill every remaining descendant before the final comparison (closes (c) for anything wgvim started).  Document `safe.bareRepository=explicit` for the operator's git.  Reconsider prevention: per-entry rules for the top level of the project, without `.git`, as is already done for `$HOME` |
| R4 | Medium | **Two Vim security fixes published after the snapshot apply here** (details in the CVE section).  GHSA-26qr-jvfj-hcwm (Vim < 9.2.1309): a spell file with two SN_SOFO sections is freed as the wrong type (`set_sofo()` calls `free_sal_items()` on an array of `int *`).  A modeline can make wgvim load a spell file from the current directory (`spelllang=x.spl`), so this is reachable by opening a file in a hostile repository.  GHSA-pp46-p33v-78rf (Vim < 9.2.1342): CSS omni-completion passes text from the buffer to `glob()`, which runs backticks through the shell | Spell file: verified.  A 74-byte `.spl` next to a text file whose modeline is `set spell spelllang=evil.spl` gives, in an AddressSanitizer build, a heap-buffer-overflow read in `free_salitem()` (called from `set_sofo()`), directly after the 2048-byte array, as soon as the text file is opened; the values read are then passed to `xfree()`.  The release build did not crash on this file.  CSS: verified, `CTRL-X CTRL-O` on a crafted `@import` line ran a command.  Both are contained by the sandbox when it is active | **FIXED** for the fixes listed in the CVE section's recheck (ten upstream commits cherry-picked from neovim/neovim; both reproductions no longer trigger).  The process part is open.  As recommended: Port Vim 9.2.1309 and 9.2.1342.  The larger issue is the process: the snapshot is frozen at 2026-10-31 and nothing tracks upstream `[security]` patches after it.  Add a scheduled check of Vim's and Neovim's advisories against `version.c` |
| R5 | Medium | **Landlock does not control file metadata.**  From inside the sandbox, `chmod`, `utimes`, and `setxattr` work on any file the user owns, anywhere; `stat()` and inotify work too.  A sandboxed program can make `~/.ssh` and a private key world-readable, or `~/.bashrc` world-writable (on a shared host that hands the account to any other local user), stop ssh from accepting keys, and learn file names in directories it cannot list.  On Landlock ABI 1 and 2 it can also truncate any file the user may write.  None of this was listed under limits | Verified on ABI 7: `chmod 0644 ~/.ssh/id_test`, `chmod 0777 ~/.ssh`, `chmod 0777 ~/.bashrc`, `utime`, and `setxattr user.x` succeeded and were visible from outside; an inotify watch on `~/.ssh` reported the name of a file created there.  Rename, unlink, link, open, and truncate were refused.  The ABI 1 and 2 behaviour is from the kernel documentation, not observed | **DOCUMENTED** `e6563a1`: `:help wgvim-sandbox`, "Limits", now says that permissions, time stamps, and extended attributes of every file the user owns can be changed, and that `stat()` and inotify work on files that cannot be opened.  The minimum ABI is not stated yet (it waits on which kernels the operators run).  As recommended: Cannot be fixed with Landlock, and a seccomp rule on `chmod` would break git, tar, and compilers.  Document it under limits; on shared hosts recommend the SELinux module.  State the minimum ABI (R2) |
| R6 | Medium | **`/dev/pts` is granted whole.**  A sandboxed program can read from and write to every terminal of the user, including the one wgvim runs in.  It can read keystrokes typed in another terminal (a password prompt), keep reading wgvim's own terminal after wgvim exits (R3 (c)), and write escape sequences straight to the real terminal emulator.  The last one bypasses row 24: OSC 52 written to the outer terminal sets the system clipboard without going through wgvim.  The limit was documented as "can be written to" only.  The SELinux module does not close it (`userdom_use_user_terminals`), although row 29 lists it among the gaps the module addresses | Verified: from inside the sandbox, text and an OSC 52 sequence were written to another pty of the same user, and a line typed into that pty was read.  `TIOCSTI` was refused, as intended.  Reading wgvim's own terminal after it exits was not run; it follows from the same rule and R3 (c) | **FIXED** `f334717` (and `f65af3e` for `:restart`): the sandbox has no rule for `/dev/pts` or `/dev/ptmx`.  The outermost wgvim process opens 16 pseudo-terminals before the restrictions and each wgvim process allows exactly their slave sides; `:terminal` and pty jobs take one, and it is used again when nothing has it open.  The rule for the terminal that wgvim runs in is added in the TUI process only.  `TIOCGPTPEER` does not help (the kernel checks the slave's path on that route too).  Cost: programs cannot make terminals (no tmux, screen, or `script` inside a `:terminal`), and at most 16 are in use at once; `--sandbox-allow /dev/ptmx --sandbox-allow /dev/pts` restores the old behaviour.  As recommended: Remove the `/dev/pts` rule (and the rule for wgvim's own terminal) from the editor's layer; only the TUI needs its terminal by path.  `:terminal` then needs the pty slave without a path (`TIOCGPTPEER` on the master; `pty_proc_unix.c` uses the C library's `forkpty()` on Linux, so check what that does on RHEL 9's glibc); test what breaks (programs that reopen `ttyname()`).  Until then, correct the limit text and row 29 |
| R7 | Medium | **State and cache are writable and shared by all projects**, so a compromise in one project persists and reaches the next one.  With `vim.loader.enable()` in the config, `stdpath('cache')/luac` holds chunks that the next session runs; the loader checks only the size and mtime of the source file, and accepts plain Lua text.  Also in reach: view files (`:loadview` sources them), registers, macros, and command history in ShaDa, swap and undo files | Loader verified: a program run in project A rewrote the cache entries, and a later session in project B executed the planted code (inside B's sandbox).  The others by reading | **PARTLY FIXED** `fad4ace`: the loader no longer reads or writes compiled chunks in `stdpath('cache')/luac`; `vim.loader.enable()` keeps only its in-memory index of where modules are.  The rest of the shared state (ShaDa, swap, undo, and view files) is described in `:help wgvim-sandbox-state`, with how to give a project its own directories.  State per project by default is not done: it changes what the user sees, and is the maintainer's decision.  As recommended: Make `vim.loader.enable()` a no-op in wgvim (it also removes the need to load bytecode, R10).  Consider a state subdirectory per project root, with only that one writable.  Document the rest |
| R8 | Low | **`sendmsg()` and `sendmmsg()` with a destination address are not filtered** (a filter cannot read `msghdr`), so row 28's "sendto() with an address refused" has a gap: a datagram can be sent to any Unix datagram socket the user may write to (journald and syslog, a wpa_supplicant control socket where the user has access).  Stream sockets (D-Bus, ssh-agent, gpg-agent) are not reachable this way | Verified: `sendto()` refused, `sendmsg(msg_name=…)` delivered to a listener outside the sandbox | **FIXED** `2094045`, as recommended: Refuse `socket()` and `socketpair()` with type `SOCK_DGRAM` (compare `args[1] & 0xf`); nothing wgvim starts by default needs Unix datagram sockets |
| R9 | Low | **Descriptors inherited from the launching process reach sandboxed children.**  wgvim neither closes them nor marks them close-on-exec, so an open file or a connected socket that the parent leaked is usable past Landlock and the `connect()` filter | Verified with a file descriptor opened by the launching shell on a file outside the sandbox: a `:!` child read it | **FIXED** `2094045`, as recommended (not applied with `--sandbox off`): In `landlock_early()`, `close_range(3, ~0U, CLOSE_RANGE_CLOEXEC)`, sparing the descriptor named in `$WGVIM_CLIPBOARD_FD` |
| R10 | Low | **Native code can still be loaded into the editor, and `ffi` is only hidden.**  Setting `$GCONV_PATH` from Lua or Vim script and calling `iconv()` makes glibc `dlopen()` a module from a directory of the caller's choice, which bypasses rows 14, 16, and 17 without starting a program.  LuaJIT is built with FFI compiled in, and `load()` accepts bytecode, which LuaJIT does not verify.  None of this passes the sandbox; it matters when the sandbox is off (R2) | GCONV verified: with `ffi` and `package.loadlib` refused, a module's constructor ran inside the editor process.  FFI and bytecode by reading (`string.dump` and `load` round-trip verified) | **PARTLY FIXED** `2eaba21`: `main()` opens and closes a conversion before anything else runs, after which glibc ignores changes to `$GCONV_PATH` (shown with an alias in a `gconv-modules` file, and with the review's module); LuaJIT is built with `-DLUAJIT_DISABLE_FFI` (`3549cc2` makes the LSP client work with such a build: it read message headers through a C pointer from `string.buffer`).  Bytecode is not done: it takes patches to LuaJIT (`load`, `loadstring`, `loadfile`, `dofile`, the Lua file searcher) and to luv (thread and work entry points), and the test suite sends functions to the editor as bytecode.  As recommended: Open and close an iconv descriptor before any config runs, so that glibc fixes its module path, and confirm that later changes to `$GCONV_PATH` are ignored.  Build LuaJIT with `-DLUAJIT_DISABLE_FFI`.  Force text mode in `load`, `loadstring`, and `loadfile` (with R7) |
| R11 | Low | **The TUI's connect check is a path check in a directory the sandbox can write.**  `landlock_connect_ok()` resolves the path and `uv_pipe_connect()` then opens it again by name, so a compromised editor can swap in a symlink between the two.  The temp root is also shared by every wgvim session of the user, so one session's sandboxed programs can replace another session's socket or temp files | By reading.  The effect is limited: the TUI then speaks msgpack-RPC to a socket of the attacker's choice, which stays within what row 32 accepts | **FIXED** `f65af3e`: `landlock_connect_path()` opens the socket once with `O_PATH`, checks it, and returns `/proc/self/fd/N` to connect through; the sandbox allows the session's own temp directory instead of the shared `/tmp/wgvim.<user>/`, and child programs get it as `$TMPDIR` and `$XDG_RUNTIME_DIR`.  The symlink swap itself has no test (it cannot be timed from one).  As recommended: Open the socket with `O_PATH`, check it with `fstat()`, and connect through `/proc/self/fd/N`; give each session a private temp directory rule instead of the shared root |
| R12 | Low | **What the SELinux module (row 29) does not do.**  `wgvim_t` may write all ordinary files in `$HOME`, including `~/.bashrc` (`user_home_t`), so by itself it does not prevent a delayed escape through shell start-up files.  It allows every user terminal (R6).  It has no `connectto` to the display server, so the clipboard helper should fail once it is enforcing.  Its real addition is a no-network rule that does not depend on wgvim's own code, which is the answer to R2 on RHEL | By reading; the module was not loaded | **DOCUMENTED** `e6563a1`: `:help wgvim-selinux` says what the module adds and the three things it does not do, and that it has not been run in enforcing mode.  Still to do: load and test it on a real host.  As recommended: Say so in row 29 and in `:help wgvim-selinux`; load and test it on a real host |
| R13 | Low | **Build and release pipeline.**  `-D DEPS_IGNORE_SHA=TRUE` (inherited) still turns off every hash check.  `scripts/verify-deps.sh` writes to the predictable `/tmp/verify-deps.$$`.  The release is built in `ubi9/ubi:latest`, and CI uses `almalinux:9` and an unpinned `cargo install cargo-audit`.  `check-release-tag.sh` accepts a tag that GitHub marks "verified", whoever signed it.  `deps/tree-sitter-lua.wasm` is an unused binary | By reading | **PARTLY FIXED** `324b77c`: `DEPS_IGNORE_SHA` is refused and the hash is always checked; `verify-deps.sh` uses `mktemp`; `cargo-audit` is installed at 0.23.0; `tree-sitter-lua.wasm` and its `deps.txt` lines are removed; `check-release-tag.sh` verifies the tag with gpg against the keys in `scripts/release-keys/` and nothing else, and fails until the maintainer has put the release key there.  Not done: the UBI 9 and AlmaLinux 9 images are still named by tag (the registries could not be reached to get digests); the RHEL 9 script now records the digest of the image it used.  As recommended: Remove the option; use `mktemp`; pin the images by digest and record the digest in the release notes; check the tagger against a list of maintainer keys; delete the `.wasm` file and its two lines in `deps.txt` |
| R14 | Info | **Smaller points.**  Five netrw helpers that build `ssh`/`scp`/`ftp` command lines are not stubbed (`s:NetrwUpload`, `s:NetrwMakeDir`, `s:NetrwRemoteRmFile`, `s:NetrwRemoteRename`, `s:RemoteSystem`); they are reachable only by calling netrw's functions on purpose (`netrw#MakeTgt()`, `netrw#Call()`).  The editor calls `getpwnam()`/`getpwuid()` (for `~user`), which follow `/etc/nsswitch.conf`: with an LDAP or NIS module that is a network connection made by the editor process, stopped only by seccomp.  Sandboxed programs inherit the environment (tokens in variables) and may read `~/.bashrc`, `~/.gitconfig`, and `~/.config/git` (which can hold a credential store), and `/proc/<pid>/cmdline` of every process.  The clipboard helper lets a compromised editor read the system clipboard for as long as wgvim runs (passwords copied from a password manager) and set it | Environment and `/proc` verified; the rest by reading | **FIXED** `e6563a1`: the five helpers refuse (test in `dir_spec.lua`); the name-service point is in `:help wgvim-network`, and the others are under "Limits" in `:help wgvim-sandbox`.  As recommended: Stub the netrw helpers; note the name-service point next to "the editor makes no network connections"; list the others under limits |
| R15 | Info | **Documents that contradict the code.**  `README.md`: "Programs you start yourself … are not restricted" (they are, by the sandbox).  `:help wgvim-network`: "UDP is not covered" and TCP "when … the kernel supports it (Landlock ABI 4)" (seccomp covers both on any kernel, when it is installed).  This file: the "Limits" section and the "Scope" paragraph predate rows 27 to 33 | By reading | **FIXED** `2094045` (README, `:help wgvim-network`) and the commit that added this note ("Scope" at the top of this file, and "Limits of what wgvim enforces").  As recommended: Rewrite the three passages around one statement of what is enforced, by which layer, and when it is absent (R2) |

### Open after the fixes of 2026-12-04

Decisions for the maintainer:

- **A minimum Landlock ABI** (R2, R3, R5).  Below ABI 6 a sandboxed program can signal processes
  outside the sandbox.  For the exit handling of R3 that means: it can kill the watcher (wgvim
  says so), it can kill wgvim itself (the watcher says so), and it can do both, after which
  nothing is reported.  wgvim also has to find leftover programs by descent there, and a
  program that re-forks without pause can stay ahead of that (wgvim says when it does).
  Refusing to start below ABI 6 would close all of it; whether that is possible depends on the
  kernels in use (RHEL 9's Landlock ABI was not determined).
- **Prevention for `.git`** (R3).  Changes are reported at exit; git run in another terminal
  while wgvim is open is not protected.  Making the project's top-level entries writable one by
  one, without `.git`, would prevent the common case and break git commands run from inside
  wgvim.  Setting `safe.bareRepository=explicit` in the user's git config removes one of the
  cases at no cost, and is now in `:help wgvim-sandbox-git`.
- **State per project** (R7).  Described in `:help wgvim-sandbox-state`; not the default.
- **Programs do not outlive wgvim** (R3) and **no terminals for programs** (R6) are behaviour
  changes that the fixes made.  Each has a reason in its row, and the second has a switch.

Work that is not done:

- **Bytecode** (R10).  Patches to LuaJIT and luv, and a way for the test suite to send
  functions that is not bytecode.
- **Image digests** (R13).  `ubi9/ubi:latest` and `almalinux:9` are still named by tag.
- **The release key** (R13).  `scripts/release-keys/` is empty.  Until the maintainer adds the
  key, `check-release-tag.sh` refuses every tag.
- **The SELinux module** (R12) has still not been loaded on a real host.
- **The watcher's reach** (R3).  It reads at most 50,000 directories and for at most 1.5 s at
  startup.  Beyond that, it says at exit that a new repository may have gone unnoticed.
- **Without a terminal UI**, the editor process is the outermost one.  The programs it starts
  are in the same Landlock domain and, with `kernel.yama.ptrace_scope` 0, may trace it, so the
  exit handling is only as trustworthy as those programs.  With the terminal UI, the TUI
  process does the exit handling, and the editor's programs cannot trace or (ABI 6) signal it.
- **`:restart` without a terminal UI** ends the new editor process with the old one.

Found while fixing, and fixed in the same commits:

- `:restart` failed in the sandbox whenever `$XDG_RUNTIME_DIR` was set, which is every normal
  login: the new editor process tried to listen in `/run/user/<uid>` (`f65af3e`).  This was so
  on `f3170e6` too.
- After `:restart`, the new editor process had no clipboard helper, because the first one had
  taken it out of the environment (`f65af3e`).

Broken by a fix, and fixed:

- Building LuaJIT without `ffi` (`2eaba21`) stopped every language server: `vim.lsp.rpc` reads
  message headers through `string.buffer`'s `ref()`, which such a build does not have.  The
  tests run for that commit did not start a language server; the full functional suite did,
  and 52 tests failed.  `3549cc2` uses the Lua implementation of the buffer instead.

Run after the fixes, on the last commit that changes code (`3549cc2`):

- The functional suite: 10,113 tests pass and 13 fail.  The same 13 fail on `f3170e6` in the
  same environment (they need a user other than root, or a help file type that is not set
  there).
- The old-style suite: 4,943 tests run and 12 fail.  The same 12 fail on `f3170e6` there.
- The sandbox tests (`sandbox_spec.lua`, 43) also with Landlock ABI 5 simulated: the version
  query is answered with 5, which is what turns signal scoping off (42 pass, one more skipped).
- The scenarios for R3, R6, and R11 (the five `.git` cases, leftover programs, 18 terminal
  jobs, wgvim inside wgvim, `:restart`) with an AddressSanitizer and UBSan build: no reports.

Not re-run after the fixes: the RHEL 9 container build and the fuzzers.  Nothing was observed
on a kernel with a Landlock ABI below 7, and nothing on AArch64.  The two sandbox tests that
start a real language server (clangd, Harper) were skipped, because neither was installed.

### Checked and found to hold

- **Fork delta.**  Nothing unexplained was found in the difference from the Neovim snapshot.  No
  TCP, UDP, or DNS call site remains in `src/nvim`.  The binary still imports `socket`,
  `connect`, and `getaddrinfo` through libuv, as row 6 says; at run time `vim.uv` has no
  `tcp_*`, `udp_*`, `getaddrinfo`, or `getnameinfo`, and `vim.net.request()`, `sockconnect()`,
  TCP `serverstart()`, and `vim.lsp.rpc.connect(host, port)` all refuse.  `require('ffi')` fails
  in the main state and in a `uv` thread.
- **Sandbox (ABI 7).**  Refused from inside: reading and listing `~/.ssh`; `AF_INET` (stream and
  datagram) and `AF_NETLINK` sockets; `connect()` to a Unix stream socket; `sendto()` with an
  address; `TIOCSTI`; ptrace of, and signals to, an outside process; `/proc/<pid>/environ`;
  `unshare(CLONE_NEWUSER)`; io_uring; System V shared memory; `keyctl`; POSIX message queues;
  `/dev/shm`; rename, unlink, hard link, and truncate outside the allowed paths; writing to
  `/tmp`.  The filter's architecture, x32, and 32-bit argument handling were read and are right.
- **Bundled dependencies.**  All 16 archives match their upstream tag or commit file by file
  (libuv, LuaJIT, luv, lua-compat-5.3, unibilium, utf8proc, tree-sitter, and the nine grammars).
  The only differences are the expected ones: LuaJIT's `.relver` (git `export-subst`), and the
  mermaid crate's `Cargo.toml`, `Cargo.lock`, and `.cargo_vcs_info.json`, which names commit
  `2ce0fa45`.  Fourteen SHA256 values equal the ones Neovim pins at the snapshot; the two wgvim
  added (cpp, mermaid) were checked against the tags directly.  `lua-5.1.5.tar.gz` has the hash
  Neovim pins and is not built.  The built parsers import only allocation, string, and
  `isw*` functions from libc and contain no system call instructions.  The C++, MATLAB, and
  Mermaid queries match their stated commits (Mermaid with the documented `@module` change).
  The Harper pins match the upstream v3.1.0 release asset and the `harper-ls` inside it, and
  `contrib/harper/Cargo.lock` is identical to the lock file at that tag.
- **Hardening.**  `scripts/check-hardening.sh` passes on the build made for this review (PIE,
  full RELRO, `BIND_NOW`, non-executable stack, stack protector, `_FORTIFY_SOURCE=3`, SHSTK).
- **Vim patches.**  Every patch number in the CVE table below is reported by `has('patch-…')`,
  and so are the security patches of mid-2026 that the table does not list (9.2.0435, 0561,
  0569, 0597, 0653, 0662, 0679, 0839 to 0846, 1013).  The newest Vim patch in the snapshot is
  9.2.1251.
- **CI.**  Actions are pinned by commit, token permissions are minimal, and the
  `pull_request_target` workflow runs no code from the pull request.

### Not covered

The functional and old-style test suites, the RHEL 9 container run, and the fuzzers were not
re-run.  The SELinux module was read, not loaded.  Upstream Neovim code outside the delta was
not audited (the "Not yet audited" list below still stands).  The generated parser tables
(`parser.c`) were not regenerated from their grammars.  `harper-ls` was checked by hash only.
Behaviour on RHEL 9, on Landlock ABI below 7, and on AArch64 was not observed.

## Findings

| # | Surface | Where | In Vim 8.2? | Proposed |
|---|---------|-------|-------------|----------|
| 1 | `vim.net.request()` (runs `curl`) and the `http(s)://` buffer reader | `runtime/lua/vim/net*`, `runtime/plugin/net.lua` | No | **DONE** `1197d43`: `vim.net` is a stub that errors; `plugin/net.lua` deleted |
| 2 | `vim.pack` (runs `git clone`/`fetch` for plugins) | `runtime/lua/vim/pack*`, `ftplugin/nvim-pack.lua` | No | **DONE** `1197d43`: `vim.pack` is a stub that errors (`:packupdate`/`:packdel` are in the C command table); modules and ftplugin deleted. Plugins go in `pack/*/start` and load with `:packadd` |
| 3 | RPC server on TCP (`--listen host:port`, `serverstart()`, `v:servername`) | `src/nvim/event/socket.c`, `msgpack_rpc/server.c` | No (Vim 8.2 `+clientserver` is X11-only) | **DONE** `abc452f`: `host:port` is refused; Unix-domain sockets and pipes only |
| 4 | `--remote-ui` / `--server host:port` TCP client for the TUI | `src/nvim/ui_client.c` | No | **DONE** `abc452f`: TCP refused |
| 5 | LSP client connecting to a server over TCP (`vim.lsp.rpc.connect`) | `runtime/lua/vim/lsp/rpc.lua` | No LSP at all | **DONE** `1197d43`: TCP refused; stdio spawn (clangd) and pipe/Unix-socket connect still work |
| 6 | Lua access to sockets through luv: `tcp_*`, `udp_*`, `getaddrinfo`, `getnameinfo` (33 functions) | vendored luv | No | **DONE** `PatchLuv.cmake`: removes the 33 registrations at build time and fails if the source changes. The C code stays compiled but is unreachable from Lua |
| 7 | Spell-file auto-download (uses #1; default host `ftp.nluug.nl`) | `runtime/lua/nvim/spellfile.lua` | Yes (`spellfile.vim`, over netrw) | **DONE** `1197d43`: downloader removed; a missing spell file only warns |
| 8 | `sockconnect()` / `channel_connect()` TCP client | `src/nvim/channel.c`, `socket.c` | Yes (`ch_open("host:port")`) | **DONE** `abc452f`: TCP removed, local sockets stay |
| 9 | netrw remote protocols (ftp, scp, sftp, rcp, rsync, dav, http via curl/wget) | `runtime/pack/dist/opt/netrw` | Yes | **DONE** `1197d43`: every remote entry point refuses and the URL handlers are removed; local browsing and `file://` unchanged. **Review 2026-12-03:** five internal helpers that build `ssh`/`scp`/`ftp` commands are not stubbed; they are not reachable by opening a URL (R14) |
| 10 | `vim.ui.open()` / `gx` (starts the system URL opener) | `runtime/lua/vim/ui.lua` | Yes (netrw `gx`) | Keep; it only starts a local program |
| 11 | `:checkhealth` runs `curl --version` | `runtime/lua/vim/health/health.lua` | No | **PARTLY DONE** `1197d43`: the `curl` probes are removed. **Review 2026-12-03:** `:checkhealth` ran `git ls-remote https://github.com/neovim/neovim` (R1). **DONE** `56304b9`: removed, with a test that fails if `:checkhealth` calls `git` |
| 12 | OSC 52 clipboard (writes an escape sequence to the terminal) | `runtime/plugin/osc52.lua` | No | Keep; local terminal output only |
| 13 | Telemetry / update checks / phone-home | whole tree | n/a | **None found** in the editor. (LSP protocol constants mention `telemetry/event`; that is for servers, which are out of scope.) **Correction (2026-12-03): one found.** `:checkhealth` had an update check that contacted github.com through `git` (R1); removed in `56304b9` |
| 14 | LuaJIT `ffi`: Lua can call libc directly, including `socket()`/`connect()` | built into LuaJIT; nothing in `runtime/` or `src/` uses it | No | **DONE** (`nlua_disable_ffi` in `src/nvim/lua/executor.c`): removed from the main state and from worker-thread states; `require('ffi')` raises "wgvim: the LuaJIT 'ffi' library is disabled …" every time and the attempt is written to the log (WRN). Third-party plugins that use `ffi` will fail with that message. **Review 2026-12-03:** the library is hidden, not absent (LuaJIT is built with FFI), and native code can still be loaded through glibc's `$GCONV_PATH` (R10).  **Fixed 2026-12-04** (`2eaba21`): LuaJIT is built with `-DLUAJIT_DISABLE_FFI`, and the converter path is fixed at startup.  Unverified bytecode is still loaded (R10) |
| 15 | `'exrc'`: runs `.nvim.lua` / `.nvimrc` / `.exrc` from the current and parent directories (gated by the `:trust` prompt, but a trusted file can add the project to `runtimepath` and load further unchecked code) | `src/nvim/main.c`, `runtime/lua/vim/_core/exrc.lua` | Yes (`'exrc'`, without trust) | **DONE**: `'exrc'` is `immutable` (setting it gives E519), the startup code that sourced the files is removed, and `vim/_core/exrc.lua` is deleted. `:trust` / `vim.secure` remain for plugins that use them |
| 16 | Tree-sitter parsers: any `parser/<lang>.so` on `runtimepath`, or any path passed to `vim.treesitter.language.add()`, was `dlopen()`ed (native code runs immediately, bypassing rows 6 and 14) | `runtime/lua/vim/treesitter/language.lua`, `src/nvim/lua/treesitter.c` | No | **DONE**: only `<libdir>/parser/*.so` is searched; the C loader resolves symlinks, refuses anything outside that directory, refuses names not bundled at build time, and checks the SHA256 against hashes compiled into the binary (`cmake/GenerateParserHashes.cmake`). Residual: the file is hashed, then opened by path, so the install directory must be writable only by root. WASM parsers are not compiled in (`ENABLE_WASMTIME=OFF`) |
| 17 | Native Lua modules: `package.loadlib()`, `package.cpath`, and `require` of `lua/*.so` from `runtimepath` | LuaJIT, `runtime/lua/vim/_init_packages.lua`, `vim/loader.lua` | No | **DONE** (`nlua_disable_native_modules` in `executor.c`, main and thread states): `package.loadlib` raises an error and logs WRN, `package.cpath` is empty, the C searchers are removed. Built-in modules (luv, lpeg, mpack, …) are linked in and unaffected; plugins that ship compiled `.so` helpers will not load |
| 18 | RPC server started automatically at `$XDG_RUNTIME_DIR/wgvim.<pid>.0`; any process of the same user could connect and run Lua (`nvim_exec_lua`) | `src/nvim/msgpack_rpc/server.c` | No (Vim 8.2 `+clientserver` is X11 and off in your build) | **DONE**: no server unless `--listen` or `serverstart()`; `v:servername` is empty by default. `--remote-ui`, `serverlist({peer=true})` and nested-editor features need an explicit `--listen` |
| 19 | Language providers (Python 3, Ruby, Node.js, Perl) and remote plugins: start external interpreters that load code from outside the editor; the provider health check could also fetch `https://pypi.org` with `curl`/`python` | `runtime/autoload/provider/*`, `runtime/autoload/remote/*`, `runtime/plugin/rplugin.vim`, `runtime/lua/vim/provider*` | Partly (Vim has built-in `+python3` etc.; off in your build) | **DONE**: removed; `has('python3')` etc. are 0, `:python3`/`:ruby`/`:perl` report a missing provider (C side accepts only the clipboard provider), `:checkhealth` checks only the clipboard. The clipboard provider (`xclip`, `wl-copy`, …) stays |
| 20 | LSP server configs: any `lsp/<name>.lua` on `runtimepath` could define the command `vim.lsp.enable()` runs | `runtime/lua/vim/lsp.lua` | No | **DONE**: `lsp/*.lua` is read only from `stdpath('config')` (incl. `after/`) and `$VIMRUNTIME`. Configs set with `vim.lsp.config()` in Lua (your clangd setup) are unaffected |
| 21 | Compiler/linker hardening came from the build host's compiler defaults (e.g. Ubuntu), not from the build system; a plain RHEL 9 `gcc` build would lack most of it | `src/nvim/CMakeLists.txt`, `cmake.deps/CMakeLists.txt` | n/a | **DONE** (option `WGVIM_HARDENING`, default ON; each flag only if supported): editor gets PIE, `_FORTIFY_SOURCE=3` (2 on GCC < 12), `-fstack-protector-strong`, `-fstack-clash-protection`, `-fcf-protection=full`, `-ftrivial-auto-var-init=zero`, `-fno-strict-overflow`, `-z relro -z now -z noexecstack -z separate-code`. Dependencies and parsers get stack protector, stack-clash, CET, `_FORTIFY_SOURCE=2`, full RELRO. Verified with `readelf`: PIE, BIND_NOW, RELRO, non-executable stack, x86 SHSTK. IBT is not marked on the final binary because LuaJIT's hand-written assembly VM (`lj_vm.o`) has no IBT markers; parsers have both IBT and SHSTK. Side effect: `-z now` exposed a latent bug in the cpp parser build (C99 made `static_assert` an undefined function call); parsers are now built as C11 |
| 22 | Unit-test code compiled into the shipped binary (`UNIT_TESTING`: writable global `malloc`/`free` function pointers in `memory.c`, plus test fixtures) | `src/nvim/CMakeLists.txt` | n/a | **DONE**: unit tests removed (they required ffi inside the editor, row 14); the fixtures and `UNIT_TESTING` are no longer built into `wgvim`. Coverage now comes from the functional tests (`-D ENABLE_GCOV=ON`) |
| 23 | Bugs found by fuzzing (`test/fuzz/`, libFuzzer + ASan/UBSan) in the parsers of terminal output (`vterm`) and terminal input (`termkey`) | `src/nvim/vterm/{state,parser}.c`, `src/nvim/tui/termkey/{termkey,driver-csi}.c` | n/a | **DONE**: (a) `ESC [ b` (REP) with no preceding character looped forever and froze the editor — 3 bytes printed in `:terminal` were enough, and the frozen editor ignored SIGTERM; (b) `termkey` read `c0[-1]` out of bounds for a CSI-u key with a missing/negative code (from the outer terminal); (c) a non-digit CSI parameter byte tripped an `assert` (abort in debug builds); (d) signed-integer overflows on huge CSI/OSC numbers (UB); (e) left shift of a negative value in DECRQSS handling (UB). Second round (crash-tolerant runs, ~40 min each), memory-safety bugs: (f) **heap buffer overflow**: a CSI sequence with more than 32 parameters (`ESC [` + many `1;`) wrote attacker-chosen numbers past the parser's `args[]` into the VTerm heap object — confirmed to crash the release editor (SIGSEGV) from `:terminal` output; (g) heap overflow writing one codepoint past `tmpbuffer` in the UTF-8 decoder; (h) heap overflow from restoring a saved cursor (`ESC 7` … `ESC 8`) after the terminal shrank; (i) negative-size `memmove` from a scroll region left inverted by a resize; (j) column −1 accesses from a double-width line on a 1-column terminal; (k) cursor/count `int` overflows, fixed by clamping CSI numbers to 65535; (l) `termkey`: **stack buffer overflow** writing past the subparameter array (`ESC [ 1 ; 2 : 3 : 4 ~`), and a read through an **uninitialized pointer** for `ESC [ u` (seen as use-after-free/SEGV) — both reachable from bytes the outer terminal delivers. Found later by the CI fuzz job: (m) in libvterm's OSC 52 base64 decoder the partial value was not reset at `=` padding, so its high bits later came back as a bogus sextet count (a shift overflow, UB). wgvim does not register the OSC 52 callbacks (row 24), so this is reachable only in the fuzz harness here, but upstream Neovim decodes OSC 52 from `:terminal` programs. All fixed; crash inputs are in `test/fuzz/corpus/`; (a), (f), (h), (i) have functional regression tests. (f) and the other vterm bugs are present in upstream Neovim at the snapshot commit, so they should be reported to the Neovim project privately (GitHub security advisory) |
| 24 | OSC 52 from programs in `:terminal`: could set the system clipboard (`"+` / `"*`) | `src/nvim/terminal.c` | No (Vim's `:terminal` has no OSC 52) | **DONE**: the selection callbacks are no longer registered, so libvterm does not decode OSC 52; the sequence only reaches Lua as a `TermRequest` event (no default handler acts on it). Test: `terminal/clipboard_spec.lua` checks the clipboard provider is never called. **Review 2026-12-03:** this stops OSC 52 that passes through wgvim. A program in `:terminal` can still open the outer terminal under `/dev/pts` and write OSC 52 to it directly (R6).  **Fixed 2026-12-04** (`f334717`): only the TUI process can open the outer terminal by name |
| 25 | `'modelineexpr'`: when on, a file's modeline may set options that are evaluated as expressions (`'foldexpr'`, `'indentexpr'`, `'complete'` F{func}, …) | `src/nvim/options.lua` | Yes | **DONE**: `immutable` (always off, E519), so neither a file nor a plugin can enable it. Old tests that turned it on are skipped |
| 26 | Not a security issue; found by the RHEL 9 CI job. `:syntax iskeyword` added to the previous value instead of replacing it, so on systems where `/bin/sh` is bash (RHEL, Fedora) the `:` that `syntax/sh.vim` adds stayed in effect for `syntax/tutor.vim`, and keywords such as `NOTE` were no longer highlighted | `src/nvim/syntax.c` (`syn_cmd_iskeyword`) | No (Vim rebuilds the table) | **DONE**: the table is cleared before it is parsed, as `buf_init_isk_chartab()` does. Test: `ex_cmds/syntax_iskeyword_spec.lua`. Present in upstream Neovim at the snapshot commit (an ordinary bug, fine to report publicly) |
| 27 | Defence in depth: nothing limited what a compromised editor (an exploited parser bug, a malicious plugin) or the programs it starts could read or write — `~/.ssh`, other projects, shell startup files — or connect to | `src/nvim/os/landlock.c`, `src/nvim/main.c` | No | **DONE**: a Landlock sandbox applied in `main()` before any config or plugin runs, inherited by `:!`, `:terminal`, jobs and LSP servers, and impossible to lift. Read-write: the current directory tree, files and directories named on the command line, state/cache/temp dirs; read-only: system paths, config, plugins, `$VIMRUNTIME`; `$HOME` as the current directory gives only its non-hidden entries; TCP blocked (ABI 4+), abstract Unix sockets outside the sandbox blocked (ABI 6+); `no_new_privs` (setuid programs cannot elevate). Probed at runtime; without Landlock (RHEL 9 before 9.6) wgvim runs unconfined unless `--sandbox require`. `--sandbox off`, `--sandbox-allow[-ro]`; `:checkhealth wgvim` lists the rules; refused opens say so in E212/E482/`[Permission Denied]`. Residual: other `/dev/pts` terminals of the same user are writable; UDP, signals and SysV IPC are not covered. Tests: `core/sandbox_spec.lua` (incl. clangd in CI). **Review 2026-12-03:** the residual list is out of date and incomplete. UDP and System V IPC are covered since row 28. Not covered: other terminals can be read as well as written (R6); file metadata, `stat()` and inotify (R5); descriptors inherited from the parent (R9); state and cache shared between projects (R7). Without Landlock there was no seccomp filter either, and no warning on the terminal (R2). **Fixed** `2094045`: wgvim no longer starts without the sandbox unless `--sandbox off` is given, the network filter is installed in every mode, and inherited descriptors are no longer passed on (R9) |
| 28 | Gaps left by Landlock alone: UDP and other protocols, System V IPC, signals to the user's other processes, and above all **connecting to existing Unix sockets** — the user D-Bus bus (`/run/user/<uid>/bus`, through which `systemd --user` runs a command outside the sandbox: a full escape), ssh-agent, gpg-agent, a podman/docker socket. Landlock controls pathname-socket `connect()` only from ABI 9 (`LANDLOCK_ACCESS_FS_RESOLVE_UNIX`, not in released kernels as of this audit) | `src/nvim/os/landlock.c`, `src/nvim/main.c`, `src/nvim/eval/funcs.c`, `src/nvim/ui_client.c`, `runtime/lua/vim/_core/server.lua` | n/a | **DONE**: a seccomp filter installed with the Landlock rules and inherited the same way: `socket()` only `AF_UNIX`; `connect()` refused (`EACCES`) except in the TUI process, whose `:restart`/`:connect` targets are checked against wgvim's temp root; `sendto()` with an address refused; System V IPC and io_uring refused (io_uring could open sockets past the filter, so it is refused from the first line of `main()` and libuv uses epoll); foreign ABIs (x32) refused. Landlock signal scope (ABI 6+). `sockconnect()` (E5435), `--remote*` and `--server` are disabled outright; `serverlist({peer})` lists own servers only. A check refuses to apply the sandbox if other threads already exist (both apply per thread). Residual: SSSD cache misses and syslog fail in child programs; filter is x86-64/AArch64 only. Tests: `core/sandbox_spec.lua`; upstream tests that needed `sockconnect()`, `--remote`, `--remote-ui` or `--server` are skipped (about 54 tests, including all of `core/remote_spec.lua`). **Review 2026-12-03:** `sendmsg()`/`sendmmsg()` with a destination address are not refused, so Unix datagram sockets outside the sandbox could be written to (R8). The filter was installed only after Landlock succeeded (R2). **Fixed** `2094045`: Unix datagram sockets cannot be created in the sandbox; the socket-family rule is now a separate filter installed at the start of `main()` in every mode |
| 29 | The sandbox is applied by wgvim's own code, so a compromise before it is applied (or a bug in it) is not covered; residual gaps (other `/dev/pts` terminals, signals on kernels before 6.12) | `contrib/selinux/`, `scripts/wgvim-selinux.sh` | n/a | **DONE (needs field testing)**: an SELinux module: domain `wgvim_t` for the installed binaries, inherited by everything wgvim starts; user home/tmp content read-write, system files read-only, no network, `connectto` only to itself, no `ssh_home_t`/`gpg_secret_t`, no capabilities, signals only to itself; own pty type for `:terminal`; `execmem` for LuaJIT. Installed in permissive mode by `scripts/wgvim-selinux.sh install`; `denials` (ausearch + audit2allow) before `enforce`. Compiled against the RHEL 9 policy in CI (AlmaLinux 9); not yet loaded on a real host. **Review 2026-12-03:** the module does not close the `/dev/pts` gap (it allows all user terminals), and `wgvim_t` may write `~/.bashrc` and other ordinary dotfiles, so alone it does not contain a compromise; its addition is a no-network rule outside wgvim's own code (R12).  **2026-12-04:** `:help wgvim-selinux` says so; the sandbox itself no longer allows other terminals (R6) |
| 30 | The sandbox's connect() block broke the clipboard tools (wl-copy, xclip, xsel cannot reach the display server) | `src/nvim/os/landlock.c`, `runtime/autoload/provider/clipboard.vim`, `runtime/lua/wgvim/clipboard.lua` | n/a | **DONE**: on a local desktop, a clipboard helper is forked just before the Landlock restriction, so it is not file-confined and may connect; it keeps the rest of the seccomp filter (Unix sockets only, no System V IPC or io_uring), drops the editor's signal handlers and fds, and dies with the editor. With the terminal UI, the TUI process forks the helper (the editor process it starts is already confined, and so would be a helper forked there; found in use: copying failed with "wl-clipboard failed") and passes the socket to the editor process as an inherited descriptor named in `$WGVIM_CLIPBOARD_FD`, which the editor checks is a socket, marks close-on-exec and removes from its environment, so its own children get neither. The clipboard programs are resolved to absolute paths once, before the sandbox is applied, and refused if they are inside any directory the sandbox can write to (a project directory in `$PATH`, say): the helper runs them unconfined, so a program planted there by a sandboxed process would otherwise escape it. The helper also runs them from `/`, not the project. Its protocol is fixed: copy or paste register `+`/`*`, with up to 64 MiB of text, running only the tool chosen at startup with fixed arguments (via `posix_spawn`, so the editor's fork handlers do not run). A compromised editor can therefore set or read the clipboard, nothing else through it. Over SSH, OSC 52 copy and paste of the last copy (no stalled OSC 52 reads). Tests: `core/sandbox_spec.lua` (round trip through stand-in tools whose store is outside the sandbox; SSH mode). **Review 2026-12-03:** the helper code was read and does what is described. Worth stating plainly: "read the clipboard" means a compromised editor sees everything the operator copies while wgvim runs, passwords from a password manager included, and "set" means it can plant text that is later pasted into an unsandboxed shell (R14) |
| 31 | `.git` stays writable inside the sandbox (Landlock cannot carve a read-only subtree out of a writable one), so a compromised editor or a `:!`/`:terminal`/LSP program could write `.git/config` (core.fsmonitor, core.pager, aliases, filters) or a hook, which the user's **unsandboxed** git then runs later: a plain `git status`, as shell prompts run on their own, is enough. A delayed escape from the sandbox | `src/nvim/os/landlock.c`, `src/nvim/main.c`, `runtime/lua/wgvim/health.lua` | No | **DONE (detect, not prevent)**: in the outermost wgvim process (the TUI, or the editor when not `--embed`), a watcher is forked before the sandbox is applied, so it is outside every Landlock domain: sandboxed processes cannot ptrace it, nor (ABI 6) signal it; if it was killed anyway (older kernels), the parent says at exit that the check did not run. It records `.git/config`, `config.worktree`, every hook (one subdirectory level, for husky), a `core.hooksPath` directory, `include.path`/`includeIf` files, and the same for `.git/modules` and `.git/worktrees`: type, mode and SHA-256 of contents or symlink target, never following symlinks; it runs nothing. The editor waits for the record before reading the config. At exit, after the terminal is restored, it prints the added, removed and changed files and the lines added to config files, with anything but printable ASCII replaced (names and lines are attacker-controlled). Residual: a warning only, and only at exit (git run in another terminal meanwhile is not covered); only the working directory's repository; project scripts that hooks run (husky, pre-commit) are ordinary project files. The user chose warn + document over a read-only `.git` that would forbid creating top-level files. Tests: `core/sandbox_spec.lua` (changed/added/removed and added lines; silence when unchanged and `:checkhealth` info; `core.hooksPath`; escape sequences in names; once with the TUI); refused kill/ptrace from inside, and the early-stop message, checked by hand. **Review 2026-12-03:** the detection can be bypassed: `.git/commondir`, a repository created during the session, a process that outlives wgvim, and `SIGSTOP` on kernels before 6.12 (R3).  **Fixed 2026-12-04** (`2f5a5bd`): all four are detected or reported now; see R3 for what is left |
| 32 | The TUI process is the more privileged wgvim process: it may `connect()` (for `:restart`/`:connect`; the filter cannot check addresses, wgvim's code allows only its own sockets) and it decodes the editor's UI stream. A compromised editor plus a flaw in that decoding could take over the TUI and reach e.g. the D-Bus bus | `src/nvim/os/landlock.c`, `src/nvim/ui_client.c` | n/a | **ACCEPTED, documented** (`:help wgvim-sandbox-tui`): needs two flaws, the second in a small part of the code. Closing it means dropping `:connect` and reworking `:restart`. Without the TUI, no wgvim process may connect. **Review 2026-12-03:** the address check can be raced, because the temp root is writable inside the sandbox (R11); still within what is accepted here.  **Fixed 2026-12-04** (`f65af3e`): the socket is opened once and connected to through that descriptor |
| 33 | Further seccomp gaps: kernel keyrings (not files, so outside Landlock; may hold Kerberos tickets or keys), creating new namespaces (a user namespace grants capabilities inside it and widens kernel attack surface), and the terminal input-injection ioctls (`TIOCSTI`/`TIOCLINUX` push characters into a terminal: into the shell that started wgvim, run after it exits) | `src/nvim/os/landlock.c` | n/a | **DONE**: the filter refuses `keyctl`/`add_key`/`request_key` (EPERM); `setns` (EPERM); `clone` and `unshare` with any namespace flag (EPERM; `unshare` without them still works); `clone3` (ENOSYS, as a filter cannot read its flags: glibc 2.34+, musl, Go and Rust fall back to `clone`); `ioctl` with `TIOCSTI`/`TIOCLINUX` (EPERM; compared on the low 32 bits, as the kernel truncates the request to `unsigned int`). In practice TIOCSTI was not reachable before either (children of the editor have no controlling terminal, and `:terminal` programs only reach their own pty), so that rule is defense in depth. Checked by hand inside the sandbox: git, ripgrep (Rust, threads), gcc with pthreads, `make -j`, Python threads/fork/subprocess, Node workers and child processes, Go programs, a shell in `:terminal`. Container tools (podman, bwrap, unshare) fail inside wgvim. Tests: `core/sandbox_spec.lua` |
| 34 | Harper (grammar and spell checking, `:help wgvim-harper`): a third-party language server (Rust, ~670 crates in its lock file) that reads the user's documents | `runtime/lsp/harper_ls.lua`, `runtime/lua/wgvim/harper.lua`, `scripts/install-harper.sh`, `scripts/check-harper.py`, `contrib/harper/`, `contrib/selinux/wgvim.te`, CI `harper` job | n/a | **DONE**: one release pinned (3.1.0): SHA-256 of the package and of `harper-ls`, checked by the install script and `:checkhealth`; the 68 crate versions found in the binary are all in that release's `Cargo.lock`; `cargo audit` of that lock file in CI on every push and weekly, failing on any vulnerability not accepted with a reason. Of the 20 vulnerabilities RustSec lists for the (workspace-wide) lock file, only pulldown-cmark RUSTSEC-2026-0414/-0433 are in `harper-ls` (checked in its symbol table): a small crafted Markdown file makes it use memory and CPU without bound. Mitigated: the shipped config caps its address space (`g:wgvim_harper_memory_mb`, 1024 MB; it uses ~160 MB) and it runs sandboxed (no network; writes only to the project and wgvim's state directory, where the config puts its dictionaries, since its default directories are not writable). Started with `--stdio` only (otherwise it listens on TCP). The SELinux policy now lets wgvim run `~/bin`/`~/.local/bin` programs (`home_bin_t`), which the Landlock rules already allowed. Tests: `plugin/harper_spec.lua`; `core/sandbox_spec.lua` (tampered package refused; end to end in the sandbox when the package is in `deps/`). Residual: the two pulldown-cmark bugs until a Harper release has pulldown-cmark >= 0.13.6 |
| 35 | tablefmt (`:help wgvim-tablefmt`): a C++ program wgvim now builds and installs, which rewrites the user's C/C++ buffers (with clang-format, an external program, before it) | `src/tablefmt/`, `runtime/lua/wgvim/tablefmt.lua`, `runtime/plugin/tablefmt.lua`, `test/fuzz/tablefmt_fuzzer.cpp`, CI fuzz job | n/a | **DONE**: built with the editor's hardening, checked against the C++ compiler (PIE, `_FORTIFY_SOURCE` (verified active: a `-U` placed after the `-D` had cancelled it at first), stack protector and clash protection, CET/BTI, zeroed locals, full RELRO, non-executable stack) plus `_GLIBCXX_ASSERTIONS`. It only changes whitespace, and checks that itself (each rewritten line re-lexed and compared; kept on mismatch). The plugin runs clang-format and tablefmt without a shell (argument lists), applies only the changed lines, and reports failures leaving the buffer unchanged; both run sandboxed (tablefmt from wgvim's own directory, which the sandbox allows). Fuzzed (libFuzzer, ASan, UBSan), ~1.2 million inputs: no memory errors or UB; one bug fixed (cells of only UTF-8 continuation bytes, e.g. Latin-1 text, were 0 wide and their column dropped: caught by the safety net, and made output unstable). CI fuzzes it checking that only whitespace changes; a strict mode (`TABLEFMT_FUZZ_STRICT=1`) also checks idempotence and the safety net, which still fail on non-code inputs (lines starting with `=`, NUL bytes), harmlessly. Tests: `plugin/tablefmt_spec.lua` (with a clang-format stand-in, so also on RHEL CI; with clang-format 18+, the tool's regression tests and a real `.clang-format`). Not done, by the user's choice: reading `.clang-format` from directories above the project in the sandbox |
| 36 | Release tarball (`scripts/package-tarball.sh`, CI `rhel9` job): a binary distributed to other machines, and an install tree that may be unpacked anywhere | `scripts/package-tarball.sh`, `scripts/check-tarball.sh`, `scripts/rhel9-container-test.sh --package`, `src/nvim/runtime.c` (`get_lib_dir`), `.github/workflows/ci.yml` | Medium | **DONE**: built offline in UBI 9 from `git archive` of the commit, packed from the binary that the same job's tests ran, after its hardening check; the stripped installed binary is checked again. Fixed: tree-sitter parsers (native code) were loaded from the compiled-in `lib/wgvim` whenever that directory existed, before the one next to the binary, so a moved tree, or the build tree, loaded another installation's parsers; the directory next to the binary now comes first, like the runtime files (tested with decoys at `/opt/wgvim`). The archive: one top directory, owner root, no group/other-writable files, reproducible (sorted, `SOURCE_DATE_EPOCH`); SHA-256 published in the run summary; GitHub build attestation on `master` (`gh attestation verify`). Tested in a plain UBI 9 container (no compilers, no source, no network, non-root): unpacked, moved and symlinked, runtime and parsers from the tree, system libraries only, smoke tests. Licences of all bundled libraries are included (unibilium is LGPL-3.0+; the tarball names the source commit). Residual: CI artifacts expire after 90 days and are not a release channel; no detached signature beyond the attestation |
| 37 | Releases (1.0.0): what is signed, by whom, and what a release contains | `.github/workflows/release.yml`, `scripts/check-release-tag.sh`, `scripts/generate-sbom.py`, `cmake.deps/upstream.txt`, RELEASING.md | Medium | **DONE**: a release is a tag `vX.Y.Z` that the workflow builds only if it is annotated, signed and verified by GitHub, on `master`, and matches the version in `CMakeLists.txt` (no pre-release part) and a CHANGELOG section. The build is the same offline UBI 9 build, tests and tarball check as CI, and the release is created as a **draft**: a maintainer checks it and adds a detached signature of `SHA256SUMS` (made with a personal key, offline from GitHub) before publishing. Assets: tarball, SBOM, complete source (`git archive` of the tag, with deps/), `SHA256SUMS`; build attestations for each. SBOM: SPDX 2.3, validated with spdx-tools 0.8.5; every file with SHA1/SHA256; components with licence (read from each licence file), upstream source, purl and archive SHA256; checked against the tree by `check-tarball.sh`. Provenance gaps in NOTICE closed: the C++/MATLAB queries are byte-identical to nvim-treesitter (Apache-2.0), the tree-sitter-cpp archive's contents to its v0.23.4 tag; libtermkey's missing licence file added. `--version` names the wgvim commit; `git describe` ignores tags so a release tag cannot leak into Neovim's version. Residual: the GitHub token of the workflow can create releases (contents: write, release job only); recommended: a tag ruleset restricting who may create, move or delete `v*` tags. **Review 2026-12-03:** `check-release-tag.sh` checks that GitHub verifies the tag's signature, not whose key signed it; the base image is `ubi9/ubi:latest`, not a digest (R13) |
| 38 | Mermaid parser (tree-sitter-mermaid 0.3.5): native code that parses any `.mmd` file and every ```mermaid block in Markdown | `deps/tree-sitter-mermaid-0.3.5.tar.gz`, `runtime/queries/mermaid/`, `runtime/ftplugin/mermaid.lua` | Medium | **DONE**: chosen over monaqa's grammar (unmaintained since 2024, 8 diagram types) for its coverage (37 diagram families), maintenance and own fuzzing. Provenance: the crates.io package, SHA256 matching the crates.io index, published by the project's CI (trusted publishing), with parser, scanner, headers, licence and queries identical to tag tree-sitter-mermaid-v0.3.5 (2ce0fa45); pinned in deps.txt and, like every bundled parser, refused at load time unless its SHA256 matches the build. Generated parser.c is 10.9 MB (mermaid.so 2.7 MB); the hand-written part is scanner.c (14 KB). Fuzzed before adding it: about 276,000 inputs with ASan/UBSan, with and without the queries, no findings; added to the CI tree-sitter fuzz job with 12 seeds. Queries: upstream's Neovim profile, one local change (@namespace to @module); injections into languages wgvim does not bundle (json, html) are skipped silently (tested). MIT notices of the grammars it derives from are shipped in licenses/. Residual: a young grammar (0.x, first release 2026-08) with frequent releases; updates are taken deliberately, with the same checks |

## Limits of what wgvim enforces

Rewritten on 2026-12-04 (R15).  The earlier text described the editor-level changes only and
concluded that wgvim was "not a sandbox"; rows 27 to 33 and the fixes for R1 to R14 changed
that.  Four layers enforce the two principles, and each has a condition under which it is
absent.

| Layer | What it enforces | For whom | Absent or weaker when |
|-------|------------------|----------|-----------------------|
| 1. Removed code (rows 1 to 26) | The editor has no network code: no `vim.net`, no `vim.pack`, no TCP, UDP, or DNS in `vim.uv`, no TCP in `serverstart()`, `sockconnect()`, or the LSP client, no remote netrw, no spell-file download, no update check (R1) | Lua and Vim script running in the editor | Never: it is not in the binary |
| 2. No native code from scripts (rows 14, 16, 17; R10) | LuaJIT is built without `ffi`; `package.loadlib()` and the C searchers are gone; parsers load from the parser directory only; glibc's converter path is fixed before any script runs | Lua and Vim script running in the editor | LuaJIT still loads bytecode without verifying it, so a script can corrupt the editor's memory on purpose (R10, open).  What it gains is limited by layers 3 and 4, which also bind native code |
| 3. Network filter (seccomp; R2) | `socket()` gives Unix sockets only: no TCP, UDP, ICMP, raw, or netlink.  No io_uring, and no 32-bit or x32 system calls | wgvim and every program it starts, in every mode, `--sandbox off` included.  wgvim does not start if it cannot be installed | Architectures other than x86-64 and AArch64, and systems other than Linux, have no such filter.  Unix sockets are not restricted by this layer: with `--sandbox off` a program can reach D-Bus, ssh-agent, or a local proxy |
| 4. Sandbox (Landlock and a second filter; rows 27 to 33) | Files: the project, the session's temp directory, and wgvim's state and cache are writable; system files and a few dotfiles are readable; the rest of `$HOME` is out of reach.  No `connect()` to Unix sockets (the TUI process: to wgvim's own only), no Unix datagram sockets, no System V IPC, keyrings, new namespaces, or `TIOCSTI`.  Only wgvim's own 16 terminals (R6).  No inherited descriptors (R9).  From Landlock ABI 6, no signals to processes outside and no abstract Unix sockets | wgvim and every program it starts, by default.  wgvim does not start if it cannot be applied | `--sandbox off`.  On Landlock ABI 1 and 2, truncating is not controlled; below ABI 6, processes outside can be signalled (and the `.git` watcher can be killed, which wgvim reports) |

At exit, the outermost wgvim process ends every program that is left in the sandbox and then
has the `.git` watcher report changes to what git would run (row 31, R3).  That is detection,
not prevention.  It does not happen when wgvim runs with `--embed` behind another UI, and not
when wgvim itself is killed (the watcher then says that wgvim did not exit in the usual way).

The optional SELinux module (row 29) is a fifth layer for the installed binary: no network
sockets for `wgvim_t`, whatever wgvim's own code does.  It does not repeat layer 4 (R12), and
it has not been run in enforcing mode.

What no layer enforces:

- **File metadata** (R5).  `chmod`, time stamps, and extended attributes work on every file
  the user owns; `stat()` and inotify work on files that cannot be opened.
- **What programs are given.**  The environment, the readable dotfiles (`~/.gitconfig` and
  `~/.config/git` can hold credentials), and the command lines in `/proc`.  It cannot leave
  over the network, but it can be written into the project, which the user may push.
- **Writing in the project.**  Build scripts, hook frameworks, and source files run later,
  outside the sandbox, when the user runs them.  `.git` is watched, not protected.
- **State shared by projects** (R7).  ShaDa, swap, undo, and view files are the same for every
  project unless the user gives a project its own directories.
- **The clipboard.**  A compromised editor process can read and set the system clipboard
  through the helper while wgvim runs.
- **Trust in the config.**  `init.lua` and installed plugins run in the editor with all of the
  editor's rights inside the sandbox.  They are trusted code.

## Related findings (not network)

- Dead `ZIG_BUILD` branches removed (2026-11-01). Docs for removed maintainer scripts
  (`MAINTAIN.md`, `runtime/doc/dev_vimpatch.txt`) are still upstream's.
- `:help` pages updated (2026-11-01) for the removed features: providers and remote plugins,
  `vim.pack`, `vim.net`, spell-file download, `'exrc'`, `'modelineexpr'`, automatic
  `v:servername`, `lsp/*.lua` lookup, TCP/UDP/DNS in `luvref`, `ffi`. `make lintdoc` passes.
- The per-user temp directory is now `wgvim.<user>`.
- Test coverage (see `COVERAGE.md`): functional tests cover 78.7% of lines; the parsers of
  untrusted input are among the least covered — `spellfile.c` 33% (spell files; Vim
  CVE-2026-45130 was here), `vterm/state.c` 59% (`:terminal` output), `tui/termkey` ~69%
  (terminal input). The old-style Vim tests raise the combined figure to 92.4%. These are the
  first candidates for more tests or fuzzing.
- Debug builds only: 22 functional tests that draw the tab line fail because the tab's window
  count is drawn as "A" instead of the digit. It happens with `WGVIM_HARDENING=OFF` too and
  not in Release builds. Narrowed down (2026-11-01): the digit is formatted correctly into the
  grid (`screenstring()` is right, and the formatted buffer is "4"), so the wrong character
  appears on the way to an attached UI. Not fixed; Release builds are unaffected.

## Reviewed, no change needed

- Temp files: the per-user temp directory is created 0700 and its owner and mode are
  checked before use (`vim_mktempdir()` in `src/nvim/fileio.c`).
- `:terminal` escape sequences: OSC 8 (hyperlinks), OSC 10/11 (colour queries, answered from
  'background') and OSC 133 (prompt marks) are handled. **Correction (2026-11-01):** OSC 52 *is*
  handled — a program running in `:terminal` can **set** the system clipboard
  (`term_selection_set()` in `terminal.c`); reading it was already disabled. Output of an
  untrusted program (e.g. `cat` of a downloaded file) could therefore replace what you paste
  next. **Removed** (row 24).
- `'modelineexpr'` is off by default and options that take expressions or function names
  (including `'complete'`) are marked as needing it; this covers Vim CVE-2026-34982.

## Not yet audited

Shell and process execution paths, modelines in general, and the msgpack-RPC API surface
(now only reachable with `--listen`). Dependency CVEs: see the section below.

Still open after the 2026-12-03 review, which looked at the fork delta and the sandbox rather
than at upstream code: the same three, and what a modeline can make the editor load from the
working directory.  R4 shows one case ('spelllang' naming a spell file there); 'keymap',
'syntax', 'filetype', and 'spellfile' deserve the same look.

## Dependency and upstream CVEs (checked 2026-11-01, rechecked 2026-11-03)

Method: web search of NVD/OSV/vendor advisories for each component that is compiled into
`wgvim` or shipped with it, then a check of this tree (version, patch list in
`src/nvim/version.c`, or the code itself). "Not affected" means the fix is in this tree or the
code path is not built. Re-check when updating `deps/`.

| Component (version in this tree) | Known CVEs | Status here |
|---|---|---|
| libuv 1.52.1 | CVE-2024-24806 (`uv_getaddrinfo` hostname truncation, fixed in 1.48.0); CVE-2014-9748 (Windows XP rwlock, fixed 1.7.4) | Not affected (newer version; `getaddrinfo` is also removed from Lua, row 6) |
| LuaJIT (commit `ea9eb7e`, 2026-10-30) | CVE-2024-25176, -25177, -25178 (fixed upstream early 2024); CVE-2020-24372, CVE-2020-15890 (2.1.0-beta3); CVE-2019-19391 (`debug.getinfo`, disputed by upstream) | Not affected by the fixed ones (commit is from 2026). CVE-2019-19391 is in the `debug` library, which Lua code can always reach; it needs code already running in the editor |
| luv 1.52.1-0 | None found | — |
| lua-compat-5.3 0.13 | None found | — |
| tree-sitter 0.27.1 | Distribution advisories in 2026 concern Wasmtime (CVE-2026-34971 sandbox escape on aarch64, CVE-2026-27204 WASI DoS) | Not affected: Wasmtime is not built (`ENABLE_WASMTIME=OFF`) |
| tree-sitter parsers (c 0.24.2, cpp 0.23.4, lua, vim, vimdoc, query, diff, markdown) | None found | Hash-pinned (row 16) |
| utf8proc 2.12.0 | Old buffer overrun / recursion bugs fixed in 2.1.0 (no CVE IDs) | Not affected |
| unibilium 2.1.4 | None found (ncurses terminfo CVEs such as CVE-2023-29491 are in ncurses, not unibilium) | — |
| libvterm (in-tree, `src/vterm`) | None found for libvterm itself | — |
| xxd (in-tree, "2025-11-26") | CVE-2025-9390 (buffer overflow in `main`, fixed by Vim 9.1.1616) | Not affected (xxd is newer; 9.1.1616 is in the patch list) |
| Neovim code (snapshot `d299306`) | CVE-2026-11487 (`vim.secure.read` command injection via file name, Neovim ≤ 0.12.2, fix PR #39918); CVE-2019-12735 (modeline `:source!`, fixed 0.3.6); GHSA-6f9m-hj8h-xjgj (tree-sitter injections, 2023) | Not affected: the CVE-2026-11487 fix and its regression test (`secure_spec`, "#39914") are present |
| Vim code shared with Neovim | CVE-2026-45130 (spell file `read_compound`, 9.2.0450), CVE-2026-25749 (`get_tagfname`, 9.1.2132), CVE-2026-28418/28419 (Emacs tags, 9.2.0074/75), CVE-2026-28420 (terminal combining chars, 9.2.0076), CVE-2026-32249 (NFA regex, 9.2.0137), CVE-2025-22134 (9.1.1003), CVE-2024-43374 (9.1.0678), CVE-2026-28417 (netrw `scp://` injection, 9.2.0073) | All these patches are in the included-patch list; netrw remote access is also removed (row 9) |
| Vim-only features | CVE-2026-34714 (`tabpanel` `%{}` in modeline, 9.2.0272), CVE-2026-26269 (NetBeans), CVE-2026-34982 (modeline sandbox bypass via `'complete'`, `guitabtooltip`, `printheader`) | Not applicable: no `tabpanel`, NetBeans, GUI or printing in this tree; `'complete'` is already protected (`modelineexpr`) |
| Not built | Lua 5.1.5 (in `deps/`, unused; `tree-sitter-lua.wasm` was there too until `324b77c`); gettext 0.20.1, libiconv 1.19, Wasmtime 48.0.1, uncrustify 0.83.0, win32yank (named in `deps.txt`, **not** in `deps/`: corrected 2026-12-03) | Not part of the binary on Linux. The Lua archive has the hash Neovim pins; the `.wasm` file was deleted (R13) |

Recheck 2026-11-03: one new advisory, CVE-2026-47162 (Vim netrw `s:NetrwBookHistSave()`
wrote directory names into `.netrwhist` without escaping quotes, so a crafted directory name
injected Vim script that ran when the history was next sourced; fixed in 9.2.0495). Not
affected: this tree writes the entries with `string()` (the fix), and under the sandbox the
history file, in `stdpath('data')`, is read-only. Ubuntu USN-8544-1 (July 2026) concerns the
2024 LuaJIT CVEs already listed. Nothing new for libuv, luv, tree-sitter, utf8proc, unibilium
or libvterm.

Also checked: CVE-2026-33412 (Vim `glob()` newline command injection, fixed in 9.2.0202) — the
patch is in the included list. The search covered public advisories only; there is no automated
SBOM scan.

### Recheck 2026-12-03 (independent review)

Method: web search of oss-security, the Debian security tracker, and NVD for each component;
patch numbers checked in a binary built from this tree with `has('patch-9.2.N')`.  The newest
Vim patch in the snapshot is 9.2.1251, so anything Vim fixed after 2026-10-31 is missing.

| Advisory | What | Status here |
|---|---|---|
| Vim GHSA-26qr-jvfj-hcwm (fixed 9.2.1309, 2026-11-08; CVE requested) | Spell file with two SN_SOFO sections: `set_sofo()` frees the first section's `int *` table as `salitem_T` items (out-of-bounds read, then `free()` of what was read) | **Affected at review; fixed 2026-12-04** by Neovim's port (`fab7b78`, cherry-picked).  Same code in `src/nvim/spellfile.c` and `spell.c`.  Reachable by opening a file: a modeline `set spell spelllang=evil.spl` loads `evil.spl` from the current directory.  Confirmed with AddressSanitizer (heap-buffer-overflow in `free_salitem()`).  Contained by the sandbox when active (R4) |
| Vim GHSA-pp46-p33v-78rf (fixed 9.2.1342, 2026-11-12; CVE requested) | `csscomplete#CompleteCSS()` passes text after `@import` to `glob()`, which runs backticks through the shell | **Affected at review; fixed 2026-12-04** by Neovim's port (`82e563a`, cherry-picked).  `runtime/autoload/csscomplete.vim` lines 685 and 690 called `glob(filestart.'*')`.  Confirmed: `CTRL-X CTRL-O` on a crafted line ran a command.  Needs the operator to ask for completion on that line.  Contained by the sandbox when active (R4) |
| Vim GHSA-p99j-mfjp-r4cg (fixed 9.2.1308) | Socket server directory in `/tmp` used without checking its owner | Not applicable: Vim's `+socketserver` is not in Neovim.  wgvim's own temp directory is checked for owner and mode (see "Reviewed, no change needed") |
| Vim advisories of mid-2026 that the table above does not list: GHSA-hwg5-3cxw-wvvg (9.2.0435), CVE-2026-52858 and -52860 (9.2.0561, 9.2.0597), CVE-2026-55693 (9.2.0653), CVE-2026-55892 (9.2.0662), CVE-2026-57454 (9.2.0679), CVE-2026-73070 to -73078 (9.2.0839 to 9.2.0846), GHSA-vfc7-mhvm-gjp8 (libvterm resize, 9.2.0569 and 9.2.1013) | Various | Each patch number is reported as included.  A number in Neovim's list means the patch was ported or judged not applicable upstream; this review did not re-examine them one by one |
| libuv 1.52.1 (released 2026-03-06) | An off-by-one NUL write in `uv_utf16_to_wtf8()` was reported on oss-security on 2026-03-19 and fixed upstream afterwards (commit `ec0ab5d7`); no CVE was assigned | Present in the vendored version by date.  On Linux libuv does not call the function itself; it is reachable only from Lua, through `vim.uv.utf16_to_wtf8()`.  Take the fix with the next libuv update |
| Neovim | No advisory newer than CVE-2026-11487 was found | — |
| LuaJIT, luv, lua-compat-5.3, utf8proc, unibilium, tree-sitter and the grammars | Nothing new found; the tree-sitter advisories of 2026 concern Wasmtime and the CLI's crates | Not affected (Wasmtime is not built) |
| Harper 3.1.0 | Not rechecked by hand | The CI `harper` job audits its lock file weekly; the lock file was confirmed identical to upstream's at v3.1.0 |

Two applicable fixes appeared within two weeks of the snapshot and are not in the tree three
weeks later.  The CVE check needs to be a scheduled job, not an occasional search (R4).

**Correction (2026-12-04).**  The web search above was itself incomplete, which makes the same
point.  Reading neovim/neovim's history from the snapshot (`d299306`) to its master of
2026-12-04 (`31134c7`, 87 Vim patches and Neovim's own fixes) showed a third patch that Vim
tagged `[security]`, and several memory-safety fixes without the tag.  These were cherry-picked
(author and message kept, upstream commit named in each):

| Upstream commit | What | Reachable from |
|---|---|---|
| `2eb8c6c` vim-patch:9.2.1266 | Use-after-free with `:file`; overflow in `check_need_cap()` | Spell checking of buffer text |
| `b4d549f` fix(security) | Reject API calls sent by the server to the TUI client | A compromised editor process, toward the TUI (row 32) |
| `fab7b78` vim-patch:9.2.1309 `[security]` | Two SOFO sections in a spell file | A file with a modeline, and a spell file beside it |
| `24e8974` vim-patch:9.2.1306 | Overflow parsing a large number in `\%d` | A search pattern |
| `82e563a` vim-patch:9.2.1342 `[security]` | Command execution in CSS omni-completion | A CSS file, on completion |
| `e77714b` vim-patch:9.2.1346 `[security]` | Possible code execution in the PowerShell ftplugin | A `.ps1` file (missed by the recheck above) |
| `4fb996c` fix(tui) | Out-of-bounds access from invalid UI events | A compromised editor process, toward the TUI (row 32).  Its upstream test needs `--remote-ui` and is skipped |
| `b091c9b` vim-patch:9.2.1391 | Crash with a crafted undo file | An undo file in the shared state directory (R7) |
| `17a5c83` vim-patch:9.2.1392 | Heap-buffer-overflow in `tree_count_words()` | A spell file |
| `d0407b7` fix(undo) | Crash on an undo file with a wrong `uh_next` | An undo file (R7) |

Vim patch 9.2.1393 (heap-buffer-overflow when restoring the cursor in a resized terminal;
`bd22ee0`) was not needed: wgvim's own fix in `vterm/state.c`, found by the fuzzer, already
clamps the restored position.  Upstream's test was added and passes.

Checked after the ports: `test_spellfile`, `test_plugin_csscomplete`, `test_undo`,
`test_autocmd`, and `test_search` (old tests), and `terminal/cursor_spec.lua`,
`editor/undo_spec.lua`, and `terminal/tui_spec.lua` (functional) pass; the spell-file
reproduction is clean under AddressSanitizer and the CSS one runs nothing.  `has('patch-…')`
does not report these numbers: Neovim's `version.c` list had not been regenerated for them, and
it was left as upstream has it.

Not ported, by their subjects fixes for crashes that need a script or a command to run in the
editor, and not examined one by one: Vim 9.2.1383, 9.2.1398, 9.2.1439, 9.2.1443, 9.2.1456, and
the partial port of 9.2.1037; Neovim `7a2a881` and `f802119` (forged `vim.secure` trust
records), `a83b712` (per-channel trust), and the crash fixes `13e2962`, `f7f42c4`, `0fda20a`,
`d9a842e`, `af2baaf`, `39c8147`, `d87aacc`, `06ac562`, `2fc7032`, and `2b24ce7`.  The surest way
to pick these up is to move the snapshot forward.

### Fuzzing of dependencies (2026-11-07)

The CVE check above finds published bugs only. Of the bundled libraries, the ones that parse
data from files the user opens were fuzzed, or found to be fuzzed already:

- **utf8proc 2.12.0**: fuzzed continuously by OSS-Fuzz (ASan, MSan, UBSan; libFuzzer, AFL,
  honggfuzz) on its main branch, which is 2.12.0 plus four small commits. Its target calls
  grapheme breaking, case mapping, `utf8proc_map` and normalization. The two functions wgvim
  calls that it does not were read instead: `utf8proc_get_property()` bounds-checks any value,
  and `utf8proc_decompose_char()` respects the buffer size on every write (wgvim passes a
  one-element buffer and uses the result only when exactly one code point comes back).
- **Tree-sitter runtime 0.27.1 and the nine bundled parsers** (not on OSS-Fuzz): new harness
  `test/fuzz/treesitter_fuzzer.c`, built from the `deps/` sources with libFuzzer, ASan and UBSan.
  Per input it parses as wgvim's buffer reader does (line-sized chunks of at most 256 bytes),
  visits every node, runs the language's queries from `runtime/queries`, edits and reparses
  incrementally (changed ranges, queries again), and parses only some ranges as for an injected
  language. About 430,000 inputs in all (4 KB at most; seeds from wgvim's own C, Lua, Vim, help,
  query, Markdown files and its git history, and hand-written C++), 12 minutes per language and
  12 more for the Markdown block scanner: no memory errors, hangs or out-of-memory. Two harmless
  UBSan reports, so turned off for that code: `memcpy(dst, NULL, 0)` in `query.c`
  `symbol_table_insert_name()` for an empty string in a query (still in upstream Tree-sitter),
  and scanners declaring `f()` rather than `f(void)` (`-fsanitize=function`). Every query file in
  `runtime/queries` compiles against its grammar. CI replays the seeds and fuzzes all nine in
  turn (5 minutes per push, 30 weekly).
- **Harper 3.1.0** (optional, `harper-ls`): see row 34 and `contrib/harper/README.md`; its
  dependencies are audited against RustSec in CI.
- **Not fuzzed**: LuaJIT (runs the user's own config and plugins; OSS-Fuzz's `lua` project is
  PUC Lua, not LuaJIT), libuv and luv (process, file and event plumbing), unibilium (reads the
  system's terminfo), lua-compat-5.3. None of them is on OSS-Fuzz. They handle trusted data or
  little parsing; the sandbox bounds what a bug in them could reach.
