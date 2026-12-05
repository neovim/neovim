# Changelog

wgvim's own releases (`:help wgvim-version`). Each release says which Neovim snapshot it is
based on; Neovim's changes are in Neovim's own release notes, and NOTICE lists what wgvim
changes in it.

Versions follow [semantic versioning](https://semver.org) for what wgvim adds and restricts:
a new major version when a release can break a working config (for example, the sandbox starts
refusing something it allowed), a minor version for new features, a patch version for fixes,
updated dependencies or a newer Neovim base that changes nothing a config relies on.
`has('nvim-x.y')` and `vim.version()` stay Neovim's, so plugins keep working.

## 2.0.0

Based on Neovim v0.13.0-dev, snapshot d2993065640e (2026-10-31), the same as 1.0.0.  The
sandbox changes below can break a working config, hence the major version.

**Added**
- Mermaid: a bundled tree-sitter parser (tree-sitter-mermaid 0.3.5) for all Mermaid diagram
  types, used for `.mmd` and `.mermaid` files and for ` ```mermaid ` blocks in Markdown; the
  context line and folding work in diagrams (`:help wgvim-mermaid`).
- Rainbow colouring of Mermaid node shapes (`A[...]`, `B{...}`, `E((...))`), through a
  `brackets` query that any language can provide (`:help wgvim-rainbow`).

**Changed (can break a working setup)**
- wgvim no longer starts when the sandbox cannot be applied (a kernel without Landlock, such as
  RHEL 9.0 to 9.5). Before, it started unconfined and said so only in the log. Start it with
  `--sandbox off` to run without the sandbox. `--sandbox require` now means the same as the
  default.
- A network filter is installed in every mode, `--sandbox off` included: programs started from
  wgvim can create Unix sockets only (`:help wgvim-network-filter`). With `--sandbox off` this
  means that `sudo` and `su` no longer work in `:!` and `:terminal`, that network tools fail
  there, and that 32-bit programs do not run.
- In the sandbox, Unix datagram sockets cannot be created, and files and sockets that wgvim
  inherited from the program that started it are not passed on to the programs it starts.
- In the sandbox, programs can no longer open the user's other terminals or make new ones:
  wgvim reserves 16 terminals of its own for `:terminal` and jobs with a pty, and allows only
  those. tmux, screen and `script` therefore do not work inside a `:terminal`, and at most 16
  terminals can be in use at a time. `--sandbox-allow /dev/ptmx --sandbox-allow /dev/pts`
  brings the old behaviour back (`:help wgvim-sandbox-terminals`).
- In the sandbox, `$TMPDIR` and `$XDG_RUNTIME_DIR` of the programs that wgvim starts are the
  session's own temp directory. `:restart` now works in the sandbox with a runtime directory
  set, as it is in every normal login; before, the new editor process could not make its
  socket there.
- Programs do not outlive a sandboxed wgvim: when it exits, it ends every program that it
  started and that is still running, including ones started in the background, with `nohup` or
  `setsid`, or as a detached job, and says how many (`:help wgvim-sandbox-exit`). A program left
  in the sandbox could otherwise change `.git` after wgvim's report on it.

**Security** (the independent review of 2026-12-03, `SECURITY-AUDIT.md`)
- `:checkhealth` no longer runs `git ls-remote https://github.com/neovim/neovim`: an update
  check inherited from Neovim, which contacted github.com wherever the sandbox was not active.
- The `.git` watch could be bypassed, so that a change that makes git run a command outside the
  sandbox went unreported. It now also records `.git/commondir` and the git directory it names,
  `.git` files, and repositories that appear during the session anywhere the sandbox can write
  (in a project that had none, in a subdirectory, or without a work tree); and wgvim says so
  when the watcher was stopped or killed instead of exiting silently
  (`:help wgvim-sandbox-git`).
- The sandbox allowed all of `/dev/pts`: a sandboxed program could read what was typed into any
  other terminal of the user (a password prompt), write to it, and set the system clipboard
  through the terminal that wgvim runs in. It now allows only terminals that wgvim made itself,
  and the terminal that wgvim runs in can be opened by name by the terminal UI process only.
- `vim.loader.enable()` no longer keeps compiled Lua in `stdpath('cache')/luac`. Every project
  could write there, and the next session, in any project, ran what it found in place of the
  config and plugins. The loader still remembers where modules are; configs that call it keep
  working and start a little slower. `:help wgvim-sandbox-state` describes what else the
  projects share (ShaDa, swap, undo and view files) and how to give a project its own.
- Native code could still be loaded into the editor from a script: with `$GCONV_PATH` set,
  `iconv()` made the C library load a "converter" from a directory of the script's choice.
  wgvim now fixes the converter path before any script runs. LuaJIT is built without its `ffi`
  library (`-DLUAJIT_DISABLE_FFI`), which was only hidden before.
- The temp directory that the sandbox can write to is now the session's own
  (`/tmp/wgvim.<user>/XXXXXX`), not the directory above it that all of a user's sessions share:
  a program in one session could replace another session's temp files and socket. The terminal
  UI now connects through a descriptor of the socket that it has checked, not through a path
  that could lead elsewhere the second time it is looked up.
- Releases: a tag is released only if it is signed with one of the keys in
  `scripts/release-keys/`; "verified" on GitHub, which any key on the account gets, is no
  longer enough. The hash check of the bundled dependencies can no longer be turned off
  (`DEPS_IGNORE_SHA`), the unused prebuilt `tree-sitter-lua.wasm` is gone from `deps/`,
  `cargo-audit` is installed at a fixed version, and the RHEL 9 build records the digest of the
  base image that it used.
- netrw: the last five helpers that could build an `ssh`, `scp` or `ftp` command line now
  refuse, like the rest. They were reachable only by calling netrw's functions by name.
- `:help wgvim-sandbox` lists what the sandbox cannot control (file permissions and time stamps
  everywhere, what programs are given in the environment and in readable dotfiles, the
  clipboard), and `:help wgvim-selinux` says what the SELinux module adds and what it does not.
- Ported from Neovim: Vim's security patches 9.2.1309 (spell file; reachable through a
  modeline), 9.2.1342 (CSS completion) and 9.2.1346 (PowerShell ftplugin), the memory-safety
  fixes 9.2.1266, 9.2.1306, 9.2.1391 and 9.2.1392, and Neovim's fixes for undo files and for
  what the terminal UI accepts from the editor process. 1.0.0 is affected by all of them.
- Closed two gaps in the sandbox: `sendmsg()` to a Unix datagram socket outside it, and
  descriptors inherited at startup.

## 1.0.0

The first release with its own version number. Based on Neovim v0.13.0-dev, snapshot
d2993065640e (2026-10-31).

**No network access**
- Removed `vim.net`, the `http(s)://` buffer reader, `vim.pack`, spell file downloads,
  `--remote`/`--server`/`--remote-ui`, and the Python, Ruby, Perl and Node.js providers.
- RPC, `sockconnect()` and LSP use pipes, Unix-domain sockets and stdio only; `vim.uv` has
  no TCP, UDP or DNS. netrw works on local files only.

**Sandbox** (`:help wgvim-sandbox`; Linux 5.13+, RHEL 9.6+)
- Landlock, applied before any config runs, to wgvim and everything it starts: read-write
  in the current directory and the files named on the command line, read-only for system
  paths and your config, nothing else (`~/.ssh` included). On newer kernels also no TCP, and
  signals only between wgvim's own processes; no tracing of processes outside the sandbox.
- A seccomp system-call filter: Unix sockets only, no connecting to existing sockets (D-Bus,
  ssh-agent, gpg-agent), no System V IPC, io_uring, kernel keyrings or new namespaces, and no
  `TIOCSTI`/`TIOCLINUX` terminal input injection.
- Clipboard through a helper started before the sandbox (desktop) or OSC 52 (SSH); programs
  in `:terminal` cannot set the clipboard.
- An optional SELinux policy for RHEL that confines wgvim in its own domain.

**Restricted features**
- No RPC server unless asked for; `'exrc'` and `'modelineexpr'` always off; LuaJIT `ffi` and
  native Lua modules disabled; tree-sitter parsers loaded only from the install, after their
  SHA256 is checked; `lsp/*.lua` only from your config and `$VIMRUNTIME`.

**Added**
- Reading aids: rainbow brackets, a scope guide, highlighting of the symbol under the
  cursor, and a context line (`:help wgvim-reading`).
- Harper grammar and spell checking as a sandboxed language server, pinned and audited
  (`:help wgvim-harper`).
- `tablefmt` and `:TableFmt`: tabular C and C++ after clang-format (`:help wgvim-tablefmt`).
- A tree-sitter parser for C++, and C++ and MATLAB highlight queries.

**Build and security**
- Built only from vendored, SHA256-checked dependencies; the build refuses network URLs.
- Compiler and linker hardening (PIE, full RELRO, `_FORTIFY_SOURCE`, stack protector,
  stack-clash protection, CET, zero-initialised stack variables), dependencies included.
- Fuzzing of the terminal emulator, the terminal input parser, the tree-sitter runtime and
  parsers, and tablefmt, and fixes for what it found (SECURITY-AUDIT.md).

**Distribution**
- A relocatable tarball for RHEL 9 (x86_64), built and tested offline in UBI 9, with an SPDX
  SBOM, a SHA-256 checksum, a GitHub build attestation and a maintainer's signature
  (RELEASING.md). Install it in `/opt/wgvim` (INSTALL.md).
- `wgvim --version` shows wgvim's version, its commit and the Neovim snapshot;
  `has('wgvim-1.0')` tests wgvim's version.
