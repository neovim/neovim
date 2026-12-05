/// wgvim: confine the editor and everything it starts with Landlock (Linux 5.13+).
///
/// Called once, early in main(), before any config or plugin runs. The restriction cannot be
/// lifted afterwards, by this process or by anything it starts (:!, :terminal, jobs, LSP
/// servers). See |wgvim-sandbox| for the policy.
///
/// The system calls are made directly (no liblandlock), and the kernel's Landlock ABI is probed
/// at runtime, so newer protections (TCP, truncate, scoping) are used when the kernel has them
/// and older kernels still get the file system rules.

#include <errno.h>
#include <limits.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "nvim/api/private/defs.h"
#include "nvim/api/private/helpers.h"
#include "nvim/arglist_defs.h"
#include "nvim/ascii_defs.h"
#include "nvim/buffer_defs.h"
#include "nvim/charset.h"
#include "nvim/fileio.h"
#include "nvim/globals.h"
#include "nvim/log.h"
#include "nvim/memory.h"
#include "nvim/eval/vars.h"
#include "nvim/main.h"
#include "nvim/os/fs.h"
#include "nvim/os/os.h"
#include "nvim/os/landlock.h"
#include "nvim/os/stdpaths_defs.h"
#include "nvim/path.h"
#include "nvim/runtime.h"
#include "nvim/sha256.h"

#ifdef __linux__
# include <dirent.h>
# include <strings.h>
# include <fcntl.h>
# include <linux/audit.h>
# include <linux/filter.h>
# include <linux/seccomp.h>
# include <stddef.h>
# include <sys/ioctl.h>
# include <sys/prctl.h>
# include <poll.h>
# include <spawn.h>
# include <signal.h>
# include <sys/socket.h>
# include <sys/file.h>
# include <sys/wait.h>
# include <termios.h>
# include <time.h>
# include <sys/stat.h>
# include <sys/syscall.h>
# include <unistd.h>
#endif

// Landlock UAPI, defined here so the build does not depend on the age of the kernel headers.
// These values are a stable kernel ABI (include/uapi/linux/landlock.h).
#define LL_CREATE_RULESET_VERSION (1U << 0)
#define LL_RULE_PATH_BENEATH 1

#define LL_FS_EXECUTE (1ULL << 0)
#define LL_FS_WRITE_FILE (1ULL << 1)
#define LL_FS_READ_FILE (1ULL << 2)
#define LL_FS_READ_DIR (1ULL << 3)
#define LL_FS_REMOVE_DIR (1ULL << 4)
#define LL_FS_REMOVE_FILE (1ULL << 5)
#define LL_FS_MAKE_CHAR (1ULL << 6)
#define LL_FS_MAKE_DIR (1ULL << 7)
#define LL_FS_MAKE_REG (1ULL << 8)
#define LL_FS_MAKE_SOCK (1ULL << 9)
#define LL_FS_MAKE_FIFO (1ULL << 10)
#define LL_FS_MAKE_BLOCK (1ULL << 11)
#define LL_FS_MAKE_SYM (1ULL << 12)
#define LL_FS_REFER (1ULL << 13)     // ABI 2
#define LL_FS_TRUNCATE (1ULL << 14)  // ABI 3

#define LL_NET_BIND_TCP (1ULL << 0)     // ABI 4
#define LL_NET_CONNECT_TCP (1ULL << 1)  // ABI 4

#define LL_SCOPE_ABSTRACT_UNIX_SOCKET (1ULL << 0)  // ABI 6
#define LL_SCOPE_SIGNAL (1ULL << 1)                // ABI 6

#ifndef SYS_landlock_create_ruleset
# define SYS_landlock_create_ruleset 444
#endif
#ifndef SYS_landlock_add_rule
# define SYS_landlock_add_rule 445
#endif
#ifndef SYS_landlock_restrict_self
# define SYS_landlock_restrict_self 446
#endif

struct ll_ruleset_attr {
  uint64_t handled_access_fs;
  uint64_t handled_access_net;
  uint64_t scoped;
};

struct ll_path_beneath_attr {
  uint64_t allowed_access;
  int32_t parent_fd;
} __attribute__((packed));

// Rights that apply to a file (not a directory) in a rule.
#define LL_FILE_RIGHTS (LL_FS_EXECUTE | LL_FS_WRITE_FILE | LL_FS_READ_FILE | LL_FS_TRUNCATE)

#define R_ACCESS (LL_FS_READ_FILE | LL_FS_READ_DIR)
#define X_ACCESS LL_FS_EXECUTE
#define W_ACCESS (LL_FS_WRITE_FILE | LL_FS_TRUNCATE | LL_FS_REMOVE_DIR | LL_FS_REMOVE_FILE \
                  | LL_FS_MAKE_DIR | LL_FS_MAKE_REG | LL_FS_MAKE_SOCK | LL_FS_MAKE_FIFO \
                  | LL_FS_MAKE_SYM | LL_FS_REFER)
#define DEV_ACCESS (LL_FS_READ_FILE | LL_FS_WRITE_FILE | LL_FS_TRUNCATE | LL_FS_READ_DIR)

#define MAX_RULES 96
#define MAX_NOTES 8

typedef struct {
  char *path;
  const char *access;  // "ro", "rx", "rw", "rwx", "dev"
  bool ok;
  const char *error;   // reason when not ok
} LLRule;

// A file of the .git watch (|wgvim-sandbox-git|), and a record of them.
#define GIT_MAX_FILES 20000
typedef struct {
  char *path;                       // absolute
  uint8_t digest[SHA256_SUM_SIZE];  // file type and mode, and contents or symlink target
  char *text;                       // a config file's contents, for the report; or NULL
  bool top;                         // of a repository at the top of a watched directory
  bool unreadable;                  // a directory that could not be listed
} GitFile;

typedef struct {
  GitFile *f;
  int n, cap;
  char **gitdirs;     // the git directories collected so far
  int ngitdirs, gitdirs_cap;
  size_t text_bytes;  // config text kept
  size_t hashed;      // bytes read
  int ndirs;          // directories read while looking for repositories
  bool top;           // what is added now belongs to a watched directory's own repository
  bool complete;      // everything below the watched directories was read
} GitSnap;

// A process, as end_leftover() sees it in /proc.
typedef struct {
  int pid, ppid;
  char state;  // 'R', 'S', 'T' stopped, 'Z' zombie, ...
  bool mark;   // it was started in this sandbox
} LLProc;


static struct {
  LandlockStatus status;
  int abi;
  const char *reason;  // why not active (static string), or NULL
  bool network;        // TCP bind/connect blocked
  bool scoped;         // abstract Unix sockets and signals outside the sandbox blocked
  bool seccomp;        // the system call filter is installed
  bool net_filter;     // the network filter is installed (every mode, see landlock_early())
  bool connect;        // connect() is allowed (the TUI process, to wgvim's own sockets only)
  char *temp_root;     // this process's temp directory; the sockets of what it starts are in it
  int clip_fd;         // socket to the clipboard helper, or -1
  const char *clip_tool;  // "wl-clipboard", "xclip", "xsel", or NULL
  LLRule rules[MAX_RULES];
  int nrules;
  char *notes[MAX_NOTES];
  int nnotes;
  char *home;          // realpath of $HOME, for hints
} ll = { .status = kLandlockOff, .clip_fd = -1 };

#include "os/landlock.c.generated.h"

/// @return [allocated] "dir/name"
static char *join_path(const char *dir, const char *name)
{
  return concat_fnames_realloc(xstrdup(dir), name, true);
}

static void add_note(const char *fmt, const char *arg)
{
  if (ll.nnotes < MAX_NOTES) {
    size_t len = strlen(fmt) + (arg ? strlen(arg) : 0) + 1;
    char *s = xmalloc(len);
    snprintf(s, len, fmt, arg ? arg : "");
    ll.notes[ll.nnotes++] = s;
  }
}

/// @return the sandbox status.
LandlockStatus landlock_status(void)
{
  return ll.status;
}

/// @return true if the sandbox is active.
bool landlock_active(void)
{
  return ll.status == kLandlockActive;
}

/// Whether an open() of `path` that failed with `err` was most likely refused by the sandbox,
/// rather than by file permissions. Landlock does not affect access(2), so if the permission
/// bits allow the access, the refusal came from the sandbox.
///
/// @param path  file that could not be opened
/// @param err   libuv error (negative errno) from the open
/// @param write true if the file was opened for writing
bool landlock_blocked(const char *path, int err, bool write)
{
#ifdef __linux__
  if (!landlock_active() || err != -EACCES || path == NULL) {
    return false;
  }
  int mode = write ? W_OK : R_OK;
  if (access(path, F_OK) == 0) {
    return access(path, mode) == 0;
  }
  // A new file: check the directory it would be created in.
  char *dir = xstrdup(path);
  char *tail = path_tail(dir);
  if (tail == dir) {
    xfree(dir);
    return access(".", W_OK | X_OK) == 0;
  }
  *tail = NUL;
  bool r = access(dir, W_OK | X_OK) == 0;
  xfree(dir);
  return r;
#else
  (void)path; (void)err; (void)write;
  return false;
#endif
}

#ifdef __linux__

static pid_t ll_clip_pid = 0;  // the clipboard helper, when it is our child

// The terminals for :terminal and pty jobs (|wgvim-sandbox-terminals|).
//
// The sandbox has no rule for "/dev/pts" or "/dev/ptmx": with one, a sandboxed program could
// open every terminal of the user, read what is typed there, and write to it. Landlock rules
// name files that exist, so the outermost wgvim process opens PTY_POOL pseudo-terminals before
// the restrictions and each wgvim process allows their slave sides by name. :terminal takes
// one, and it is used again when nothing has it open any more.
# define PTY_POOL 16
# define PTY_ENV "WGVIM_PTY_POOL"
static struct {
  int master;   // kept open for the lifetime of the process
  char *slave;  // "/dev/pts/N"
  bool lent;    // a job of this process has it
} ll_pty[PTY_POOL];
static int ll_npty = 0;

static char *real_path(const char *p)
{
  if (p == NULL || *p == NUL) {
    return NULL;
  }
  char *r = realpath(p, NULL);
  if (r == NULL) {
    return NULL;
  }
  char *s = xstrdup(r);
  free(r);  // NOLINT: allocated by realpath()
  return s;
}

/// True if `a` is `b` or inside it (both real paths).
static bool path_within(const char *a, const char *b)
{
  size_t lb = strlen(b);
  if (strcmp(b, "/") == 0) {
    return true;
  }
  return strncmp(a, b, lb) == 0 && (a[lb] == NUL || a[lb] == '/');
}

static uint64_t access_bits(const char *kind)
{
  if (strcmp(kind, "ro") == 0) {
    return R_ACCESS;
  } else if (strcmp(kind, "rx") == 0) {
    return R_ACCESS | X_ACCESS;
  } else if (strcmp(kind, "rw") == 0) {
    return R_ACCESS | W_ACCESS;
  } else if (strcmp(kind, "rwx") == 0) {
    return R_ACCESS | W_ACCESS | X_ACCESS;
  }
  return DEV_ACCESS;  // "dev"
}

/// Adds a rule for `path` (which need not exist; missing paths are skipped quietly unless
/// `report_missing`).
static void add_rule(int ruleset_fd, uint64_t handled, const char *path, const char *kind,
                     bool report_missing)
{
  if (path == NULL || *path == NUL || ll.nrules >= MAX_RULES) {
    return;
  }
  for (int i = 0; i < ll.nrules; i++) {
    if (strcmp(ll.rules[i].path, path) == 0 && strcmp(ll.rules[i].access, kind) == 0) {
      return;  // duplicate
    }
  }
  int fd = open(path, O_PATH | O_CLOEXEC);
  if (fd < 0) {
    if (report_missing) {
      ll.rules[ll.nrules++] = (LLRule){ xstrdup(path), kind, false, "not found" };
    }
    return;
  }
  struct stat st;
  uint64_t allowed = access_bits(kind) & handled;
  if (fstat(fd, &st) == 0 && !S_ISDIR(st.st_mode)) {
    allowed &= LL_FILE_RIGHTS;
  }
  struct ll_path_beneath_attr pb = { .allowed_access = allowed, .parent_fd = fd };
  bool ok = syscall(SYS_landlock_add_rule, ruleset_fd, LL_RULE_PATH_BENEATH, &pb, 0) == 0;
  int e = errno;
  close(fd);
  ll.rules[ll.nrules++] = (LLRule){ xstrdup(path), kind, ok, ok ? NULL : strerror(e) };
}

/// Adds a rule for `$HOME/<sub>` if it exists.
static void add_home_rule(int rfd, uint64_t handled, const char *sub, const char *kind)
{
  if (ll.home == NULL) {
    return;
  }
  char *p = join_path(ll.home, sub);
  add_rule(rfd, handled, p, kind, false);
  xfree(p);
}

/// Number of components in an absolute real path: "/" is 0, "/home" is 1.
static int path_depth(const char *p)
{
  int n = 0;
  for (; *p; p++) {
    if (*p == '/' && p[1] != NUL && p[1] != '/') {
      n++;
    }
  }
  return n;
}

/// Grants access to a directory the user is working in (the current directory, or a directory
/// named on the command line). Refuses "/" and top-level directories that contain $HOME (such
/// as "/home"), and for $HOME itself grants only the entries that are not hidden, so that
/// ~/.ssh, ~/.gnupg and dotfiles stay out of reach.
static void add_work_dir(int rfd, uint64_t handled, const char *dir, const char *what)
{
  char *real = real_path(dir);
  if (real == NULL) {
    return;
  }
  bool contains_home = ll.home != NULL && path_within(ll.home, real);
  if (strcmp(real, "/") == 0 || (contains_home && strcmp(real, ll.home) != 0
                                 && path_depth(real) <= 1)) {
    add_note("%s contains home directories; it is not writable (start wgvim inside a "
             "project directory)", what);
  } else if (contains_home && strcmp(real, ll.home) == 0) {
    add_note("%s is your home directory: only its non-hidden entries are writable", what);
    DIR *d = opendir(real);
    if (d != NULL) {
      struct dirent *e;
      while ((e = readdir(d)) != NULL) {
        if (e->d_name[0] == '.') {
          continue;
        }
        char *p = join_path(real, e->d_name);
        add_rule(rfd, handled, p, "rwx", false);
        xfree(p);
      }
      closedir(d);
    }
  } else {
    if (contains_home) {
      add_note("your home directory is inside %s, so it is reachable too", what);
    }
    add_rule(rfd, handled, real, "rwx", true);
  }
  xfree(real);
}

static void add_xdg_dirs(int rfd, uint64_t handled, XDGVarType var)
{
  char *dirs = stdpaths_get_xdg_var(var);
  if (dirs == NULL) {
    return;
  }
  for (char *p = strtok(dirs, ":"); p != NULL; p = strtok(NULL, ":")) {
    add_rule(rfd, handled, p, "ro", false);
  }
  xfree(dirs);
}

static char *mkdir_get(char *path)
{
  if (path != NULL) {
    char *failed = NULL;
    int r = os_mkdir_recurse(path, 0700, &failed, NULL);
    if (r != 0) {
      // Not fatal: the rule for the directory is then skipped (and reported).
      WLOG("sandbox: cannot create %s: %s", failed ? failed : path, os_strerror(r));
    }
    xfree(failed);
  }
  return path;
}

#endif  // __linux__

#ifdef __linux__

# if defined(__x86_64__)
#  define SC_ARCH AUDIT_ARCH_X86_64
# elif defined(__aarch64__)
#  define SC_ARCH AUDIT_ARCH_AARCH64
# endif

# define SC_ALLOW BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW)
# define SC_ERRNO(e) BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | ((e) & SECCOMP_RET_DATA))
# define SC_LOAD(field) BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, field))
// If the syscall number is `nr`, return errno `e`; else fall through.
# define SC_DENY(nr, e) BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (nr), 0, 1), SC_ERRNO(e)
// The clone() and unshare() flags that make new namespaces: NEWNS, NEWCGROUP, NEWUTS, NEWIPC,
// NEWUSER, NEWPID, NEWNET. CLONE_NEWTIME (0x80) is added for unshare() only: in clone() that bit
// is part of the exit signal, and clone3(), which takes it, is refused.
# define SC_CLONE_NEW (0x00020000u | 0x02000000u | 0x04000000u | 0x08000000u | 0x10000000u \
                       | 0x20000000u | 0x40000000u)
# define SC_CLONE_NEWTIME 0x00000080u

static bool install_filter(struct sock_filter *f, size_t n)
{
  struct sock_fprog prog = { .len = (unsigned short)n, .filter = f };
  return prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) == 0
         && prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &prog) == 0;
}

/// Mode from "--sandbox {mode}" in argv, else $WGVIM_SANDBOX, else "on".
/// Opens the terminals of the pool. Before the restrictions, in the outermost wgvim process.
static void pty_pool_start(void)
{
  while (ll_npty < PTY_POOL) {
    int m = open("/dev/ptmx", O_RDWR | O_NOCTTY | O_CLOEXEC);
    char name[64];
    int unlock = 0;
    if (m < 0) {
      break;
    }
    if (ioctl(m, TIOCSPTLCK, &unlock) != 0 || ptsname_r(m, name, sizeof(name)) != 0) {
      close(m);
      break;
    }
    // Opened and closed once, the master side reports "hung up" (POLLHUP) until the slave side
    // is opened again. That is how a free terminal is told from one in use, also by an editor
    // process that takes the pool over and does not know its history (landlock_openpty()).
    int sl = open(name, O_RDWR | O_NOCTTY | O_CLOEXEC);
    if (sl < 0) {
      close(m);
      break;
    }
    close(sl);
    ll_pty[ll_npty].master = m;
    ll_pty[ll_npty].slave = xstrdup(name);
    ll_npty++;
  }
}

/// In the TUI process: lets the editor process that it starts inherit the pool, named in
/// $WGVIM_PTY_POOL.
static void pty_pool_pass(void)
{
  char buf[PTY_POOL * 12 + 1] = "";
  for (int i = 0; i < ll_npty; i++) {
    int flags = fcntl(ll_pty[i].master, F_GETFD);
    if (flags < 0 || fcntl(ll_pty[i].master, F_SETFD, flags & ~FD_CLOEXEC) != 0) {
      continue;
    }
    size_t len = strlen(buf);
    snprintf(buf + len, sizeof(buf) - len, "%s%d", len > 0 ? "," : "", ll_pty[i].master);
  }
  os_setenv(PTY_ENV, buf, 1);
}

/// Calls `fn` for each descriptor number in `v`, the value of $WGVIM_PTY_POOL.
static void pty_pool_env(const char *v, void (*fn)(int fd))
{
  for (int n = 0; v != NULL && *v != NUL && n < PTY_POOL; n++) {
    int fd = 0;
    const char *start = v;
    for (; ascii_isdigit(*v) && fd < 100000000; v++) {
      fd = 10 * fd + (*v - '0');
    }
    if (v == start || (*v != ',' && *v != NUL)) {
      break;
    }
    fn(fd);
    v += *v == ',';
  }
}

static void pty_pool_take_one(int fd)
{
  struct stat st;
  char name[64];
  // Only an inherited pseudo-terminal master: not some other file that has that number.
  if (fd > 2 && ll_npty < PTY_POOL && fstat(fd, &st) == 0 && S_ISCHR(st.st_mode)
      && ptsname_r(fd, name, sizeof(name)) == 0 && fcntl(fd, F_SETFD, FD_CLOEXEC) == 0) {
    ll_pty[ll_npty].master = fd;
    ll_pty[ll_npty].slave = xstrdup(name);
    ll_npty++;
  }
}

/// In the editor process started by the TUI: takes the pool that the TUI process opened.
///
/// @return false if there is none (this is the outermost wgvim process).
static bool pty_pool_take(void)
{
  const char *v = os_getenv_noalloc(PTY_ENV);
  if (v == NULL) {
    return false;
  }
  pty_pool_env(v, pty_pool_take_one);
  os_unsetenv(PTY_ENV);
  return true;
}

static const char *early_mode(int argc, char **argv)
{
  for (int i = 1; i + 1 < argc; i++) {
    if (strcmp(argv[i], "--sandbox") == 0) {
      return argv[i + 1];
    } else if (strcmp(argv[i], "--") == 0 || strcmp(argv[i], "-l") == 0) {
      break;
    }
  }
  const char *env = getenv("WGVIM_SANDBOX");
  return env != NULL && *env != NUL ? env : "on";
}

#endif  // __linux__

#ifdef __linux__
# ifndef CLOSE_RANGE_CLOEXEC
#  define CLOSE_RANGE_CLOEXEC (1U << 2)
# endif

/// Marks the descriptors in [first, last] close-on-exec.
static void cloexec_range(unsigned first, unsigned last)
{
  if (first > last) {
    return;
  }
# ifdef SYS_close_range
  if (syscall(SYS_close_range, first, last, CLOSE_RANGE_CLOEXEC) == 0) {
    return;
  }
# endif
  // Linux before 5.11: one by one.
  DIR *d = opendir("/proc/self/fd");
  struct dirent *e;
  while (d != NULL && (e = readdir(d)) != NULL) {
    char *end;
    unsigned long fd = strtoul(e->d_name, &end, 10);
    if (end != e->d_name && *end == NUL && fd >= first && fd <= last && (int)fd != dirfd(d)) {
      int flags = fcntl((int)fd, F_GETFD);
      if (flags >= 0) {
        (void)fcntl((int)fd, F_SETFD, flags | FD_CLOEXEC);
      }
    }
  }
  if (d != NULL) {
    closedir(d);
  }
}

/// Descriptors above stderr that this process inherited are not passed on to the programs it
/// starts: a file that is already open, or a socket that is already connected, would get past
/// Landlock and the connect() rule. Spared: the clipboard helper's socket, which the TUI process
/// hands to the editor process it starts (take_clipboard_helper() marks it afterwards).
static unsigned ll_keep[PTY_POOL + 1];  // descriptors that the TUI process passes on purpose
static int ll_nkeep = 0;

static void keep_fd(int fd)
{
  if (fd > 2 && ll_nkeep < (int)ARRAY_SIZE(ll_keep)) {
    ll_keep[ll_nkeep++] = (unsigned)fd;
  }
}

static int keep_cmp(const void *a, const void *b)
{
  unsigned x = *(const unsigned *)a;
  unsigned y = *(const unsigned *)b;
  return x < y ? -1 : x > y;
}

static void cloexec_inherited(void)
{
  ll_nkeep = 0;
  const char *names[] = { "WGVIM_CLIPBOARD_FD", PTY_ENV };
  const char *vals[2];
  for (size_t i = 0; i < ARRAY_SIZE(names); i++) {
    vals[i] = getenv(names[i]);  // os_getenv() is not ready this early (landlock_early())
  }
  const char *v = vals[0];
  if (v != NULL && *v != NUL) {
    char *end;
    unsigned long fd = strtoul(v, &end, 10);
    if (*end == NUL && fd > 2 && fd < INT_MAX) {
      keep_fd((int)fd);
    }
  }
  pty_pool_env(vals[1], keep_fd);
  qsort(ll_keep, (size_t)ll_nkeep, sizeof(ll_keep[0]), keep_cmp);
  unsigned first = 3;
  for (int i = 0; i < ll_nkeep; i++) {
    if (ll_keep[i] > first) {
      cloexec_range(first, ll_keep[i] - 1);
    }
    first = MAX(first, ll_keep[i] + 1);
  }
  cloexec_range(first, ~0U);
}
#endif  // __linux__

/// Called first thing in main(), before the event loop exists and before anything else can
/// start a thread or a program.
///
/// Installs the network filter, in every mode, "--sandbox off" included: socket() makes Unix
/// sockets only (no TCP, UDP, ICMP, raw, packet, netlink, ...). So that the rule cannot be
/// walked around, io_uring is refused (it can open sockets without the socket() system call,
/// and libuv then uses epoll), and so are the other system call ABIs (x32, i386), which have
/// their own socket calls. This is the kernel's guarantee behind "wgvim and the programs it
/// starts make no network connections"; it does not depend on Landlock, and wgvim does not
/// start without it where it can be built (Linux on x86-64 and AArch64).
///
/// It does not restrict Unix sockets: with "--sandbox off" a program can still talk to a local
/// service that has network access itself. connect() is refused by the sandbox's own filter
/// (install_seccomp()).
///
/// Unless the sandbox is turned off, it also keeps inherited descriptors from the programs
/// wgvim starts (cloexec_inherited()).
void landlock_early(int argc, char **argv)
{
#if defined(__linux__) && defined(SC_ARCH)
  struct sock_filter f[] = {
    SC_LOAD(arch),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SC_ARCH, 1, 0),
    SC_ERRNO(ENOSYS),
    SC_LOAD(nr),
# ifdef __x86_64__
    BPF_JUMP(BPF_JMP | BPF_JGE | BPF_K, 0x40000000, 0, 1),  // x32 ABI
    SC_ERRNO(ENOSYS),
# endif
    // socket(domain, ...): only AF_UNIX.
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_socket, 0, 4),
    SC_LOAD(args[0]),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, AF_UNIX, 0, 1),
    SC_ALLOW,
    SC_ERRNO(EAFNOSUPPORT),
    SC_DENY(__NR_io_uring_setup, ENOSYS),
    SC_DENY(__NR_io_uring_enter, ENOSYS),
    SC_DENY(__NR_io_uring_register, ENOSYS),
    SC_ALLOW,
  };
  if (!install_filter(f, ARRAY_SIZE(f))) {
    fprintf(stderr, "wgvim: the network filter (seccomp) could not be installed: %s\n"
            "wgvim does not start without it.\n", strerror(errno));
    exit(1);
  }
  ll.net_filter = true;
#endif
#ifdef __linux__
  if (strcmp(early_mode(argc, argv), "off") != 0) {
    cloexec_inherited();
  }
#else
  (void)argc; (void)argv;
#endif
}

#ifdef __linux__
/// The system call filter (seccomp), inherited like the Landlock rules:
/// - sockets: only Unix (no UDP, ICMP, raw, packet, netlink, ...), and no datagram sockets:
///   sendmsg() and sendmmsg() carry a destination address in memory, which a filter cannot read,
///   so an unconnected datagram socket could write to any Unix datagram socket outside the
///   sandbox (the journal, syslog) although connect() and sendto() with an address are refused;
/// - connect() refused unless `allow_connect` (Landlock does not control connecting to existing
///   Unix sockets such as the D-Bus bus, ssh-agent or gpg-agent); sendto() with an address too;
/// - System V IPC refused; io_uring refused (it can open sockets past this filter);
/// - other ABIs (x32, i386) refused.
static bool install_seccomp(bool allow_connect)
{
# ifndef SC_ARCH
  (void)allow_connect;
  return false;
# else
  struct sock_filter f[] = {
    SC_LOAD(arch),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SC_ARCH, 1, 0),
    SC_ERRNO(ENOSYS),
    SC_LOAD(nr),
#  ifdef __x86_64__
    BPF_JUMP(BPF_JMP | BPF_JGE | BPF_K, 0x40000000, 0, 1),  // x32 ABI
    SC_ERRNO(ENOSYS),
#  endif
    // socket(domain, type, ...): only AF_UNIX, and not SOCK_DGRAM (the low bits of `type`; the
    // rest are SOCK_CLOEXEC and SOCK_NONBLOCK).
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_socket, 0, 8),
    SC_LOAD(args[0]),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, AF_UNIX, 1, 0),
    SC_ERRNO(EAFNOSUPPORT),
    SC_LOAD(args[1]),
    BPF_STMT(BPF_ALU | BPF_AND | BPF_K, 0xf),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SOCK_DGRAM, 0, 1),
    SC_ERRNO(EACCES),
    SC_ALLOW,
    // socketpair(domain, type, ...): not SOCK_DGRAM either; either end could send to an address.
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_socketpair, 0, 5),
    SC_LOAD(args[1]),
    BPF_STMT(BPF_ALU | BPF_AND | BPF_K, 0xf),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SOCK_DGRAM, 0, 1),
    SC_ERRNO(EACCES),
    SC_ALLOW,
    // connect(): refused, or allowed for the TUI process (landlock_connect_path() checks where).
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_connect, 0, 1),
    BPF_STMT(BPF_RET | BPF_K,
             allow_connect ? SECCOMP_RET_ALLOW : (SECCOMP_RET_ERRNO | (EACCES & SECCOMP_RET_DATA))),
    // sendto(fd, buf, len, flags, dest_addr, addrlen): refused when dest_addr is given.
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_sendto, 0, 6),
    SC_LOAD(args[4]),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, 0, 0, 3),
    BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args[4]) + 4),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, 0, 0, 1),
    SC_ALLOW,
    SC_ERRNO(EACCES),
    SC_LOAD(nr),  // reload after the sendto branch
    // ioctl(fd, request): not TIOCSTI or TIOCLINUX, which push characters into a terminal's
    // input: into the shell that started wgvim, to run once wgvim exits. The kernel takes the
    // request as an unsigned int, so only the low 32 bits are compared (bits set above them
    // must not get it past the check).
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_ioctl, 0, 5),
    SC_LOAD(args[1]),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, TIOCSTI, 2, 0),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, TIOCLINUX, 1, 0),
    SC_ALLOW,
    SC_ERRNO(EPERM),
    // clone(flags, ...) and unshare(flags): no new namespaces. A user namespace grants
    // capabilities inside it, and with them much more of the kernel to attack (Landlock and this
    // filter still apply inside it). Processes and threads, which set none of these flags, pass.
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_clone, 0, 4),
    SC_LOAD(args[0]),
    BPF_JUMP(BPF_JMP | BPF_JSET | BPF_K, SC_CLONE_NEW, 1, 0),
    SC_ALLOW,
    SC_ERRNO(EPERM),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_unshare, 0, 4),
    SC_LOAD(args[0]),
    BPF_JUMP(BPF_JMP | BPF_JSET | BPF_K, SC_CLONE_NEW | SC_CLONE_NEWTIME, 1, 0),
    SC_ALLOW,
    SC_ERRNO(EPERM),
    // clone3() passes its flags in memory, which a filter cannot read. ENOSYS makes the C library
    // (glibc 2.34+, musl) and the Go and Rust runtimes fall back to clone(), checked above.
    SC_DENY(__NR_clone3, ENOSYS),
    SC_DENY(__NR_setns, EPERM),
    // Kernel keyrings (Kerberos tickets, keys, ...) are not files, so Landlock does not cover them.
    SC_DENY(__NR_keyctl, EPERM),
    SC_DENY(__NR_add_key, EPERM),
    SC_DENY(__NR_request_key, EPERM),
    SC_DENY(__NR_io_uring_setup, ENOSYS),
    SC_DENY(__NR_io_uring_enter, ENOSYS),
    SC_DENY(__NR_io_uring_register, ENOSYS),
    SC_DENY(__NR_shmget, EPERM),
    SC_DENY(__NR_shmat, EPERM),
    SC_DENY(__NR_shmctl, EPERM),
    SC_DENY(__NR_shmdt, EPERM),
    SC_DENY(__NR_semget, EPERM),
    SC_DENY(__NR_semop, EPERM),
    SC_DENY(__NR_semtimedop, EPERM),
    SC_DENY(__NR_semctl, EPERM),
    SC_DENY(__NR_msgget, EPERM),
    SC_DENY(__NR_msgsnd, EPERM),
    SC_DENY(__NR_msgrcv, EPERM),
    SC_DENY(__NR_msgctl, EPERM),
    SC_ALLOW,
  };
  return install_filter(f, ARRAY_SIZE(f));
# endif
}

static int count_threads(void)
{
  DIR *d = opendir("/proc/self/task");
  int n = 0;
  struct dirent *e;
  while (d != NULL && (e = readdir(d)) != NULL) {
    n += e->d_name[0] != '.';
  }
  if (d != NULL) {
    closedir(d);
  }
  return n;
}
#endif


#ifdef __linux__
// The clipboard helper.
//
// Clipboard tools (wl-copy, xclip, xsel) must connect to the display server, which the sandbox
// refuses. Before the sandbox is applied, the editor process forks this helper. It keeps the
// right to connect and does one thing: for a request "copy" or "paste" of register + or *, it
// runs the fixed command for the tool it chose at startup, with the bytes it was given, and
// returns the result. It reads nothing else from the editor, so a compromised editor can only
// read and write the clipboard, which the clipboard feature allows anyway.
//
// Request: op ('c' or 'p'), reg ('+' or '*'), uint32 length, data. Reply: uint32 length, data;
// length 0xFFFFFFFF means failure.

extern char **environ;

# define CLIP_MAX (64u * 1024 * 1024)
# define CLIP_FAIL 0xFFFFFFFFu

static bool full_io(int fd, void *buf, size_t len, bool rd)
{
  char *p = buf;
  while (len > 0) {
    ssize_t n = rd ? read(fd, p, len) : write(fd, p, len);
    if (n < 0 && errno == EINTR) {
      continue;
    }
    if (n <= 0) {
      return false;
    }
    p += n;
    len -= (size_t)n;
  }
  return true;
}

static const char **clip_argv(const char *tool, bool paste, bool primary)
{
  static const char *wl_c[] = { "wl-copy", "--type", "text/plain", NULL };
  static const char *wl_cp[] = { "wl-copy", "--primary", "--type", "text/plain", NULL };
  static const char *wl_p[] = { "wl-paste", "--no-newline", NULL };
  static const char *wl_pp[] = { "wl-paste", "--no-newline", "--primary", NULL };
  static const char *xc_c[] = { "xclip", "-i", "-selection", "clipboard", NULL };
  static const char *xc_cp[] = { "xclip", "-i", "-selection", "primary", NULL };
  static const char *xc_p[] = { "xclip", "-o", "-selection", "clipboard", NULL };
  static const char *xc_pp[] = { "xclip", "-o", "-selection", "primary", NULL };
  static const char *xs_c[] = { "xsel", "-i", "-b", NULL };
  static const char *xs_cp[] = { "xsel", "-i", "-p", NULL };
  static const char *xs_p[] = { "xsel", "-o", "-b", NULL };
  static const char *xs_pp[] = { "xsel", "-o", "-p", NULL };
  if (strcmp(tool, "wl-clipboard") == 0) {
    return paste ? (primary ? wl_pp : wl_p) : (primary ? wl_cp : wl_c);
  } else if (strcmp(tool, "xclip") == 0) {
    return paste ? (primary ? xc_pp : xc_p) : (primary ? xc_cp : xc_c);
  }
  return paste ? (primary ? xs_pp : xs_p) : (primary ? xs_cp : xs_c);
}

// Absolute paths of the copy and paste programs, resolved once before the sandbox is applied.
static char *clip_copy_prog = NULL;
static char *clip_paste_prog = NULL;

/// Runs `prog` with argv (argv[0] is only its name) and `in` on its stdin; collects stdout into
/// *out (malloc'd) for paste.
static bool clip_run(const char *prog, const char **argv, const char *in, size_t in_len,
                     char **out, size_t *out_len)
{
  int ip[2], op[2];
  if (pipe2(ip, O_CLOEXEC) != 0) {
    return false;
  }
  if (pipe2(op, O_CLOEXEC) != 0) {
    close(ip[0]);
    close(ip[1]);
    return false;
  }
  // posix_spawn, not fork(): fork handlers registered in the editor (pthread_atfork) would run
  // in the child and reuse file descriptor numbers that belong to these pipes.
  posix_spawn_file_actions_t fa;
  posix_spawn_file_actions_init(&fa);
  posix_spawn_file_actions_adddup2(&fa, ip[0], 0);
  posix_spawn_file_actions_adddup2(&fa, op[1], 1);
  posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", O_WRONLY, 0);
  posix_spawn_file_actions_addclose(&fa, ip[1]);
  posix_spawn_file_actions_addclose(&fa, op[0]);
  pid_t pid;
  // posix_spawn with the path resolved at startup, not posix_spawnp: a $PATH lookup now could
  // find a program planted since then in a directory the sandbox can write to.
  int rc = posix_spawn(&pid, prog, &fa, NULL, (char **)argv, environ);
  posix_spawn_file_actions_destroy(&fa);
  if (rc != 0) {
    close(ip[0]); close(ip[1]); close(op[0]); close(op[1]);
    return false;
  }
  close(ip[0]);
  close(op[1]);
  bool ok = in_len == 0 || full_io(ip[1], (void *)in, in_len, false);
  close(ip[1]);
  size_t cap = 0, len = 0;
  char *buf = NULL;
  if (out != NULL) {
    struct pollfd pfd = { .fd = op[0], .events = POLLIN };
    while (ok && poll(&pfd, 1, 5000) > 0) {
      if (len == cap) {
        cap = cap ? cap * 2 : 4096;
        if (cap > CLIP_MAX) {
          ok = false;
          break;
        }
        char *nb = realloc(buf, cap);  // NOLINT: the helper does not use xmalloc
        if (nb == NULL) {
          ok = false;
          break;
        }
        buf = nb;
      }
      ssize_t n = read(op[0], buf + len, cap - len);
      if (n < 0 && errno == EINTR) {
        continue;
      }
      if (n <= 0) {
        break;
      }
      len += (size_t)n;
    }
  }
  close(op[0]);
  int status = 0;
  // wl-copy, xclip -i and xsel -i fork to keep serving the selection; the first process exits.
  for (int i = 0; i < 100 && waitpid(pid, &status, WNOHANG) == 0; i++) {
    usleep(50000);
  }
  if (out != NULL) {
    *out = buf;
    *out_len = len;
  } else {
    free(buf);  // NOLINT
  }
  return ok && WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

static void clip_helper_main(int fd, const char *tool)
  FUNC_ATTR_NORETURN
{
  for (;;) {
    unsigned char hdr[6];
    if (!full_io(fd, hdr, sizeof(hdr), true)) {
      _exit(0);  // the editor exited
    }
    uint32_t len;
    memcpy(&len, hdr + 2, 4);
    bool paste = hdr[0] == 'p';
    bool primary = hdr[1] == '*';
    if ((hdr[0] != 'c' && hdr[0] != 'p') || len > CLIP_MAX) {
      _exit(1);
    }
    char *data = malloc(len + 1);  // NOLINT
    if (data == NULL || !full_io(fd, data, len, true)) {
      _exit(1);
    }
    char *out = NULL;
    size_t out_len = 0;
    bool ok = clip_run(paste ? clip_paste_prog : clip_copy_prog, clip_argv(tool, paste, primary),
                       paste ? NULL : data, paste ? 0 : len, paste ? &out : NULL, &out_len);
    free(data);  // NOLINT
    uint32_t rlen = ok ? (uint32_t)out_len : CLIP_FAIL;
    if (!full_io(fd, &rlen, 4, false) || (ok && out_len && !full_io(fd, out, out_len, false))) {
      _exit(1);
    }
    free(out);  // NOLINT
  }
}

/// The path of the read-write rule that `real` (a realpath) is in or under, or NULL: a place
/// sandboxed processes can write to.
static const char *writable_rule(const char *real)
{
  for (int i = 0; i < ll.nrules; i++) {
    const char *k = ll.rules[i].access;
    if (strcmp(k, "rw") != 0 && strcmp(k, "rwx") != 0) {
      continue;
    }
    char *r = real_path(ll.rules[i].path);
    bool inside = r != NULL && path_within(real, r);
    xfree(r);
    if (inside) {
      return ll.rules[i].path;
    }
  }
  return NULL;
}

/// The absolute path of clipboard program `name`, or NULL. The helper runs it outside the
/// sandbox, so it must not be in a directory that sandboxed processes can write to (the project,
/// the temp directory, stdpath() "state" and "cache", --sandbox-allow paths, ...): a program
/// planted there, e.g. in a project directory that is in $PATH, would otherwise run unconfined.
static char *clip_tool_path(const char *name)
{
  char *abs = NULL;
  if (!os_can_exe(name, &abs, true) || abs == NULL) {
    xfree(abs);
    return NULL;
  }
  char *real = real_path(abs);
  xfree(abs);
  if (real == NULL) {
    return NULL;
  }
  const char *rule = writable_rule(real);
  if (rule != NULL) {
    WLOG("sandbox: not using %s for the clipboard: it is in a writable directory (%s)", real,
         rule);
    xfree(real);
    return NULL;
  }
  return real;
}

/// Chooses the clipboard programs: `copy` and `paste` names; both must be usable.
static bool clip_choose(const char *copy, const char *paste)
{
  char *c = clip_tool_path(copy);
  char *p = c != NULL ? clip_tool_path(paste) : NULL;
  if (c == NULL || p == NULL) {
    xfree(c);
    xfree(p);
    return false;
  }
  clip_copy_prog = c;
  clip_paste_prog = p;
  return true;
}

/// In a helper process that was just forked, before the restrictions. Without Landlock's signal
/// scope (ABI 6), wgvim finds the programs that are left in the sandbox at exit by descent, as
/// its children and theirs (end_leftover()), and the helpers must not be among those: the helper
/// goes on in a child of its own, which the process in between leaves behind at once.
///
/// @return true if the helper is still wgvim's child.
static bool helper_stays_child(void)
{
  if (!ll.scoped && fork() != 0) {
    _exit(0);
  }
  return ll.scoped;
}

/// Starts the clipboard helper, if there is a local display and a clipboard tool.
static void start_clipboard_helper(void)
{
  if (getenv("SSH_TTY") != NULL || getenv("SSH_CONNECTION") != NULL) {
    return;  // remote: these tools would not reach the user's desktop; OSC 52 is used instead
  }
  const char *wl = getenv("WAYLAND_DISPLAY");
  const char *x = getenv("DISPLAY");
  const char *tool = NULL;
  if (wl != NULL && *wl != NUL && clip_choose("wl-copy", "wl-paste")) {
    tool = "wl-clipboard";
  } else if (x != NULL && *x != NUL && clip_choose("xclip", "xclip")) {
    tool = "xclip";
  } else if (x != NULL && *x != NUL && clip_choose("xsel", "xsel")) {
    tool = "xsel";
  }
  if (tool == NULL) {
    return;
  }
  int sv[2];
  if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, sv) != 0) {
    return;
  }
  pid_t pid = fork();
  if (pid < 0) {
    close(sv[0]);
    close(sv[1]);
    return;
  }
  if (pid == 0) {
    if (helper_stays_child()) {
      prctl(PR_SET_PDEATHSIG, SIGTERM);  // otherwise it exits when its socket closes
    }
    // Not in the project: the clipboard programs then never see it as their working directory.
    if (chdir("/") != 0) {
      _exit(1);
    }
    // Drop the editor's signal handlers: libuv's would write into its signal pipe's file
    // descriptor number, which here belongs to a clipboard tool's pipe.
    for (int sig = 1; sig < NSIG; sig++) {
      signal(sig, SIG_DFL);
    }
    signal(SIGPIPE, SIG_IGN);
    sigset_t none;
    sigemptyset(&none);
    sigprocmask(SIG_SETMASK, &none, NULL);
    int null = open("/dev/null", O_RDWR);
    for (int i = 0; i <= 2; i++) {
      dup2(null, i);
    }
    dup2(sv[1], 3);
    // Close everything else the editor had open (event loop, terminal, ...).
    for (int i = 4; i < 1024; i++) {
      close(i);
    }
    // The helper may connect (that is its purpose), but still gets the rest of the filter.
    (void)install_seccomp(true);
    clip_helper_main(3, tool);
  }
  close(sv[1]);
  if (!ll.scoped) {
    waitpid(pid, NULL, 0);  // the process in between (helper_stays_child())
  } else {
    ll_clip_pid = pid;
  }
  ll.clip_fd = sv[0];
  ll.clip_tool = tool;
}

# define CLIP_ENV "WGVIM_CLIPBOARD_FD"

/// With a terminal UI, the editor process is started by the UI process, which is already
/// confined by then, and so would be a helper the editor forked. So the UI process forks the
/// helper and passes its socket to the editor process: inherited, named in $WGVIM_CLIPBOARD_FD.
static void pass_clipboard_helper(void)
{
  if (ll.clip_fd < 0) {
    return;
  }
  int flags = fcntl(ll.clip_fd, F_GETFD);
  if (flags < 0 || fcntl(ll.clip_fd, F_SETFD, flags & ~FD_CLOEXEC) != 0) {
    return;
  }
  char buf[64];
  snprintf(buf, sizeof(buf), "%d:%s", ll.clip_fd, ll.clip_tool);
  os_setenv(CLIP_ENV, buf, 1);
}

/// In the editor process: takes the helper socket passed by the UI process, if any.
static bool take_clipboard_helper(void)
{
  const char *v = os_getenv_noalloc(CLIP_ENV);
  if (v == NULL) {
    return false;
  }
  char *val = xstrdup(v);
  os_unsetenv(CLIP_ENV);  // not for the editor's own children
  bool ok = false;
  char *colon = strchr(val, ':');
  if (colon != NULL) {
    *colon = NUL;
    char *end;
    long fd = strtol(val, &end, 10);
    static const char *const tools[] = { "wl-clipboard", "xclip", "xsel" };
    const char *tool = NULL;
    for (size_t i = 0; i < ARRAY_SIZE(tools); i++) {
      if (strcmp(colon + 1, tools[i]) == 0) {
        tool = tools[i];
      }
    }
    struct stat st;
    // Only an inherited socket: not some other file that happens to have that number.
    if (*end == NUL && end != val && fd > 2 && fd < INT_MAX && tool != NULL
        && fstat((int)fd, &st) == 0 && S_ISSOCK(st.st_mode)
        && fcntl((int)fd, F_SETFD, FD_CLOEXEC) == 0) {
      ll.clip_fd = (int)fd;
      ll.clip_tool = tool;
      ok = true;
    }
  }
  xfree(val);
  return ok;
}
#endif

#ifdef __linux__
# define GIT_WATCH_ENV "WGVIM_GIT_WATCH"

// The .git watch (|wgvim-sandbox-git|).
//
// The project is writable inside the sandbox, and so is its .git. Git runs commands named in
// .git/config (core.fsmonitor, core.pager, aliases, filters, ...) and the hooks, outside the
// sandbox and often without being asked to: a shell prompt that shows the branch runs git status.
// Landlock cannot make .git read-only inside a writable project, so instead a watcher process
// records those files at startup and, when wgvim exits, reports any that changed.
//
// Git looks for a repository in the directory it is run in and then in each directory above it,
// so a repository that a sandboxed program creates anywhere in a writable directory works as
// well as a change to the project's own. The watcher therefore reads every directory the sandbox
// can write to (GIT_MAX_DIRS of them, for GIT_SCAN_MS_START milliseconds at most) and records, in
// each directory: ".git" (a directory; or a file or symlink that names one elsewhere), and the
// directory itself when it has the files of a repository without a work tree ("HEAD" with
// "objects" or "commondir"). For each repository it follows "commondir", submodules and linked
// worktrees.
//
// The watcher is forked before the sandbox is applied, so it is outside every sandbox domain:
// sandboxed processes cannot ptrace it (Landlock), nor signal it (Landlock ABI 6). It only reads
// files (never following symlinks) and writes its report to stderr; it runs nothing. When it has
// compared and reported it says so on its socket: without that, the process that started it
// tells the user that nothing was checked (landlock_git_check()). That process first ends every
// program that is left over in the sandbox (end_leftover()): one that went on running could
// change the files after the report.

# define GIT_MAX_TEXT (256 * 1024)     // a config file's text kept for the report
# define GIT_MAX_TEXT_ALL (16u << 20)  // and of all of them
# define GIT_MAX_HASH (16u << 20)      // bytes hashed per file
# define GIT_MAX_HASH_ALL (512u << 20)  // and in all
# define GIT_MAX_DIRS 50000            // directories read while looking for repositories
# define GIT_SCAN_MS_START 1500        // time for that at startup (wgvim waits for it)
# define GIT_SCAN_MS_EXIT 4000         // and at exit
# define GIT_MAX_ROOTS 32              // directories watched

static pid_t git_watch_pid = 0;  // the watcher, in the process that started it
static int git_watch_fd = -1;    // its socket
static char *git_watch_root = NULL;  // the project it watches (also for :checkhealth)
static int git_watch_nfiles = -1;    // files it recorded
static bool git_watch_tree = false;  // it read every directory: new repositories are noticed too
static bool git_watch_failed = false;  // it could not be started
static bool ll_outermost = false;  // this process ends what is left over in the sandbox at exit
static pid_t ll_server_pid = 0;    // the editor process that this (TUI) process started

static uint64_t now_ms(void)
{
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000 + (uint64_t)ts.tv_nsec / 1000000;
}

/// @return a new entry for `path`, or NULL when the record is full.
static GitFile *git_new(GitSnap *s, const char *path)
{
  if (s->n >= GIT_MAX_FILES) {
    s->complete = false;
    return NULL;
  }
  if (s->n == s->cap) {
    s->cap = s->cap > 0 ? 2 * s->cap : 64;
    s->f = xrealloc(s->f, (size_t)s->cap * sizeof(GitFile));
  }
  GitFile *f = &s->f[s->n++];
  CLEAR_POINTER(f);
  f->path = xstrdup(path);
  f->top = s->top;
  return f;
}

/// Records `path`, without following a symlink. Nothing is recorded when it does not exist.
///
/// @return its text when `keep_text` and it is a regular file (the record owns it), else NULL.
static const char *git_add(GitSnap *s, const char *path, bool keep_text)
{
  struct stat st;
  if (lstat(path, &st) != 0) {
    return NULL;
  }
  if (s->hashed >= GIT_MAX_HASH_ALL || (keep_text && s->text_bytes >= GIT_MAX_TEXT_ALL)) {
    s->complete = false;
    return NULL;
  }
  GitFile *f = git_new(s, path);
  if (f == NULL) {
    return NULL;
  }
  context_sha256_T ctx;
  sha256_start(&ctx);
  uint32_t mode = (uint32_t)st.st_mode;
  sha256_update(&ctx, (uint8_t *)&mode, sizeof(mode));
  char *text = NULL;
  if (S_ISLNK(st.st_mode)) {
    char t[4096];
    ssize_t n = readlink(path, t, sizeof(t));
    sha256_update(&ctx, (uint8_t *)t, n > 0 ? (size_t)n : 0);
  } else if (S_ISREG(st.st_mode)) {
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd >= 0) {
      size_t total = 0;
      size_t cap = keep_text ? GIT_MAX_TEXT : 0;
      text = keep_text ? xmalloc(cap + 1) : NULL;
      uint8_t buf[8192];
      ssize_t n;
      while (total < GIT_MAX_HASH && (n = read(fd, buf, sizeof(buf))) > 0) {
        sha256_update(&ctx, buf, (size_t)n);
        if (text != NULL && total < cap) {
          size_t k = MIN((size_t)n, cap - total);
          memcpy(text + total, buf, k);
        }
        total += (size_t)n;
      }
      close(fd);
      s->hashed += total;
      if (text != NULL) {
        text[MIN(total, cap)] = NUL;
        s->text_bytes += MIN(total, cap) + 1;
      }
    }
  }
  sha256_finish(&ctx, f->digest);
  f->text = text;
  return text;
}

/// Records that directory `dir` is there but cannot be listed: git can still be run in it, and
/// can still run a hook in it, by name.
static void git_add_unreadable(GitSnap *s, const char *dir)
{
  GitFile *f = git_new(s, dir);
  if (f != NULL) {
    f->unreadable = true;
  }
}

/// Adds the entries of directory `dir` (and of its subdirectories, one level: husky keeps its
/// hook runner in one).
static void git_add_dir(GitSnap *s, const char *dir, int depth)
{
  DIR *d = opendir(dir);
  if (d == NULL) {
    if (errno == EACCES) {
      git_add_unreadable(s, dir);
    }
    return;
  }
  struct dirent *e;
  while (s->n < GIT_MAX_FILES && (e = readdir(d)) != NULL) {
    if (strcmp(e->d_name, ".") == 0 || strcmp(e->d_name, "..") == 0) {
      continue;
    }
    char *p = join_path(dir, e->d_name);
    struct stat st;
    git_add(s, p, false);
    if (depth == 0 && lstat(p, &st) == 0 && S_ISDIR(st.st_mode)) {
      git_add_dir(s, p, 1);
    }
    xfree(p);
  }
  closedir(d);
}

/// Calls `fn` for each value of `key` (lowercase) in sections named `section` (lowercase, or a
/// prefix ending in '*') of git config text. Enough of git's syntax for hooksPath and includes.
static void git_config_values(const char *text, const char *section, const char *key,
                              void (*fn)(const char *value, void *data), void *data)
{
  char sec[64] = "";
  const char *p = text;
  while (p != NULL && *p != NUL) {
    const char *eol = strchr(p, '\n');
    size_t len = eol ? (size_t)(eol - p) : strlen(p);
    char line[1024];
    len = MIN(len, sizeof(line) - 1);
    memcpy(line, p, len);
    line[len] = NUL;
    p = eol ? eol + 1 : NULL;
    char *l = skipwhite(line);
    if (*l == '[') {
      // "[core]", "[includeIf \"gitdir:...\"]": the name up to a space, '.' or ']'
      size_t k = 0;
      for (l++; *l != NUL && *l != ']' && *l != ' ' && *l != '\t' && *l != '.'
           && k < sizeof(sec) - 1; l++) {
        sec[k++] = (char)TOLOWER_ASC(*l);
      }
      sec[k] = NUL;
      continue;
    }
    size_t slen = strlen(section);
    bool match = section[slen - 1] == '*' ? strncmp(sec, section, slen - 1) == 0
                                           : strcmp(sec, section) == 0;
    if (!match) {
      continue;
    }
    char *eq = strchr(l, '=');
    if (eq == NULL) {
      continue;
    }
    char *kend = eq;
    while (kend > l && (kend[-1] == ' ' || kend[-1] == '\t')) {
      kend--;
    }
    if ((size_t)(kend - l) != strlen(key) || strncasecmp(l, key, strlen(key)) != 0) {
      continue;
    }
    char *v = skipwhite(eq + 1);
    char *end;
    if (*v == '"') {
      v++;
      end = strchr(v, '"');
    } else {
      end = v + strcspn(v, "#;");
    }
    if (end == NULL) {
      end = v + strlen(v);
    }
    while (end > v && (end[-1] == ' ' || end[-1] == '\t' || end[-1] == '\r')) {
      end--;
    }
    *end = NUL;
    if (*v != NUL) {
      fn(v, data);
    }
  }
}

typedef struct {
  GitSnap *s;
  const char *base;  // relative paths are relative to this
  bool dir;          // add a directory's entries (hooksPath), or one file (include.path)
} GitValueCtx;

static void git_value_path(const char *value, void *data)
{
  GitValueCtx *c = data;
  char *p;
  if (value[0] == '~' && value[1] == '/') {
    const char *home = os_getenv_noalloc("HOME");
    p = join_path(home ? home : "/", value + 2);
  } else {
    p = value[0] == '/' ? xstrdup(value) : join_path(c->base, value);
  }
  if (c->dir) {
    git_add_dir(c->s, p, 0);
  } else {
    git_add(c->s, p, true);
  }
  xfree(p);
}

/// The path on the first line of `text`, after `prefix` when one is given: what git reads from a
/// ".git" file ("gitdir: <path>") and from "commondir". A relative path is relative to `base`.
///
/// @return [allocated] the path (resolved, when it exists), or NULL.
static char *git_pointer(const char *text, const char *prefix, const char *base)
{
  size_t plen = prefix != NULL ? strlen(prefix) : 0;
  if (plen > 0 && strncmp(text, prefix, plen) != 0) {
    return NULL;
  }
  const char *v = text + plen;
  while (*v == ' ' || *v == '\t') {
    v++;
  }
  size_t len = strcspn(v, "\r\n");
  while (len > 0 && (v[len - 1] == ' ' || v[len - 1] == '\t')) {
    len--;
  }
  if (len == 0 || len >= MAXPATHL) {
    return NULL;
  }
  char *val = xmemdupz(v, len);
  char *p = val;
  if (val[0] != '/') {
    p = join_path(base, val);
    xfree(val);
  }
  char *real = real_path(p);
  if (real != NULL) {
    xfree(p);
    return real;
  }
  return p;
}

/// Adds what git takes commands from in git directory `gitdir` (of the worktree `worktree`).
static void git_collect(GitSnap *s, const char *gitdir, const char *worktree, int depth)
{
  for (int i = 0; i < s->ngitdirs; i++) {
    if (strcmp(s->gitdirs[i], gitdir) == 0) {
      return;  // e.g. the "commondir" that linked worktrees share
    }
  }
  if (s->ngitdirs == s->gitdirs_cap) {
    s->gitdirs_cap = s->gitdirs_cap > 0 ? 2 * s->gitdirs_cap : 16;
    s->gitdirs = xrealloc(s->gitdirs, (size_t)s->gitdirs_cap * sizeof(char *));
  }
  s->gitdirs[s->ngitdirs++] = xstrdup(gitdir);

  static const char *const configs[] = { "config", "config.worktree" };
  for (size_t i = 0; i < ARRAY_SIZE(configs); i++) {
    char *p = join_path(gitdir, configs[i]);
    const char *text = git_add(s, p, true);
    xfree(p);
    if (text != NULL) {
      // core.hooksPath (often a directory in the project: .husky, .githooks), included files.
      GitValueCtx hc = { s, worktree, true };
      git_config_values(text, "core", "hookspath", git_value_path, &hc);
      GitValueCtx ic = { s, gitdir, false };
      git_config_values(text, "include", "path", git_value_path, &ic);
      git_config_values(text, "includeif*", "path", git_value_path, &ic);
    }
  }
  char *hooks = join_path(gitdir, "hooks");
  git_add_dir(s, hooks, 0);
  xfree(hooks);
  if (depth >= 4) {
    return;
  }
  // "commondir" names the git directory that the config and the hooks are really taken from: a
  // linked worktree has one; written into a plain .git, it moves them out of it.
  char *cd = join_path(gitdir, "commondir");
  const char *text = git_add(s, cd, true);
  xfree(cd);
  char *common = text != NULL ? git_pointer(text, NULL, gitdir) : NULL;
  if (common != NULL) {
    git_collect(s, common, worktree, depth + 1);
    xfree(common);
  }
  // Submodules (and theirs), and the per-worktree config of linked worktrees.
  static const char *const subs[] = { "modules", "worktrees" };
  for (size_t i = 0; i < ARRAY_SIZE(subs); i++) {
    char *dir = join_path(gitdir, subs[i]);
    DIR *d = opendir(dir);
    struct dirent *e;
    while (d != NULL && (e = readdir(d)) != NULL) {
      if (e->d_name[0] != '.') {
        char *g = join_path(dir, e->d_name);
        git_collect(s, g, worktree, depth + 1);
        xfree(g);
      }
    }
    if (d != NULL) {
      closedir(d);
    }
    xfree(dir);
  }
}

/// Adds the repository that "dir/.git" makes of directory `dir`, if there is one.
static void git_dotgit(GitSnap *s, const char *dir)
{
  char *dotgit = join_path(dir, ".git");
  struct stat st;
  if (lstat(dotgit, &st) == 0) {
    const char *text = git_add(s, dotgit, true);
    if (S_ISREG(st.st_mode)) {
      // "gitdir: <path>": a linked worktree's or a submodule's; or one put there to send git to
      // a git directory somewhere else.
      char *gitdir = text != NULL ? git_pointer(text, "gitdir:", dir) : NULL;
      if (gitdir != NULL) {
        git_collect(s, gitdir, dir, 1);
        xfree(gitdir);
      }
    } else {
      git_collect(s, dotgit, dir, 0);  // a directory, or a symlink to one
    }
  }
  xfree(dotgit);
}

static bool git_exists(const char *dir, const char *name)
{
  char *p = join_path(dir, name);
  struct stat st;
  bool r = lstat(p, &st) == 0;
  xfree(p);
  return r;
}

/// Reads the directories `roots` and all below them, and records the repositories in them. The
/// roots' own come first and are always recorded; the search below them stops after `budget_ms`.
static void git_scan(GitSnap *s, char **roots, int nroots, uint64_t budget_ms)
{
  uint64_t deadline = now_ms() + budget_ms;
  size_t qn = 0;
  size_t qcap = 256;
  char **q = xmalloc(qcap * sizeof(char *));
  for (int i = 0; i < nroots; i++) {
    q[qn++] = xstrdup(roots[i]);
  }
  for (size_t head = 0; head < qn; head++) {
    const char *dir = q[head];
    s->top = head < (size_t)nroots;
    if (!s->top) {
      if (s->ndirs >= GIT_MAX_DIRS || s->n >= GIT_MAX_FILES || now_ms() > deadline) {
        s->complete = false;
        break;
      }
      bool is_root = false;  // a watched directory inside another one: read once
      for (int i = 0; i < nroots && !is_root; i++) {
        is_root = strcmp(dir, roots[i]) == 0;
      }
      if (is_root) {
        continue;
      }
    }
    s->ndirs++;
    bool dotgit = false;
    bool head_file = false;
    bool objects = false;
    int fd = open(dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    DIR *d = fd >= 0 ? fdopendir(fd) : NULL;
    if (d == NULL) {
      if (fd >= 0) {
        close(fd);
      } else if (errno == EACCES) {
        // Not listable, but git can be run in it when it can be entered: look by name.
        git_add_unreadable(s, dir);
        dotgit = git_exists(dir, ".git");
        head_file = git_exists(dir, "HEAD");
        objects = git_exists(dir, "objects") || git_exists(dir, "commondir");
      }
    } else {
      struct dirent *e;
      while ((e = readdir(d)) != NULL) {
        const char *name = e->d_name;
        if (strcmp(name, ".") == 0 || strcmp(name, "..") == 0) {
          continue;
        }
        if (strcmp(name, ".git") == 0) {
          dotgit = true;
          continue;  // not searched: git_collect() knows what is in it
        }
        head_file = head_file || strcmp(name, "HEAD") == 0;
        objects = objects || strcmp(name, "objects") == 0 || strcmp(name, "commondir") == 0;
        bool is_dir = e->d_type == DT_DIR;
        if (e->d_type == DT_UNKNOWN) {
          char *p = join_path(dir, name);
          struct stat st;
          is_dir = lstat(p, &st) == 0 && S_ISDIR(st.st_mode);
          xfree(p);
        }
        if (!is_dir) {
          continue;
        }
        if (qn >= (size_t)GIT_MAX_DIRS + GIT_MAX_ROOTS) {
          s->complete = false;
          continue;
        }
        if (qn == qcap) {
          qcap *= 2;
          q = xrealloc(q, qcap * sizeof(char *));
        }
        q[qn++] = join_path(dir, name);
      }
      closedir(d);
    }
    if (dotgit) {
      git_dotgit(s, dir);
    }
    if (head_file && objects) {
      // A repository without a work tree ("bare"), or made to look like one: git uses the
      // directory it is run in as the git directory, config and hooks included.
      char *p = join_path(dir, "HEAD");
      git_add(s, p, false);
      xfree(p);
      git_collect(s, dir, dir, 0);
    }
  }
  for (size_t i = 0; i < qn; i++) {
    xfree(q[i]);
  }
  xfree(q);
  s->top = false;
}

static int git_cmp(const void *a, const void *b)
{
  return strcmp(((const GitFile *)a)->path, ((const GitFile *)b)->path);
}

/// Records the repositories in and below the directories `roots`, sorted by path.
static GitSnap *git_snapshot(char **roots, int nroots, uint64_t budget_ms)
{
  GitSnap *s = xcalloc(1, sizeof(GitSnap));
  s->complete = true;
  git_scan(s, roots, nroots, budget_ms);
  if (s->n > 1) {
    qsort(s->f, (size_t)s->n, sizeof(GitFile), git_cmp);
  }
  // A file can be reached twice (a hook directory that two repositories share).
  int k = 0;
  for (int i = 0; i < s->n; i++) {
    if (k > 0 && strcmp(s->f[k - 1].path, s->f[i].path) == 0) {
      s->f[k - 1].top = s->f[k - 1].top || s->f[i].top;
      if (s->f[k - 1].text == NULL) {
        s->f[k - 1].text = s->f[i].text;
      } else {
        xfree(s->f[i].text);
      }
      xfree(s->f[i].path);
    } else {
      s->f[k++] = s->f[i];
    }
  }
  s->n = k;
  return s;
}

/// Writes `str` to stderr with anything but printable ASCII and tabs replaced by '?': names and
/// lines from the project must not carry escape sequences to the terminal.
static void git_put(const char *str, size_t max)
{
  char buf[256];
  size_t k = 0;
  for (; *str != NUL && k < max && k < sizeof(buf) - 1; str++) {
    unsigned char c = (unsigned char)(*str);
    buf[k++] = (c == '\t' || (c >= 0x20 && c < 0x7f)) ? (char)c : '?';
  }
  buf[k] = NUL;
  fputs(buf, stderr);
}

/// Prints the lines of `now` that are not in `before` (at most 10).
static void git_put_added_lines(const char *before, const char *now)
{
  int shown = 0;
  const char *p = now;
  while (p != NULL && *p != NUL && shown < 10) {
    const char *eol = strchr(p, '\n');
    size_t len = eol ? (size_t)(eol - p) : strlen(p);
    char line[512];
    size_t k = MIN(len, sizeof(line) - 1);
    memcpy(line, p, k);
    line[k] = NUL;
    p = eol ? eol + 1 : NULL;
    bool old = false;
    for (const char *q = before ? before : ""; *q != NUL && !old;) {
      const char *qe = strchr(q, '\n');
      size_t ql = qe ? (size_t)(qe - q) : strlen(q);
      old = ql == len && strncmp(q, line, len) == 0;
      q = qe ? qe + 1 : q + ql;
    }
    if (!old && *skipwhite(line) != NUL) {
      fputs("             + ", stderr);
      git_put(line, 120);
      fputs("\n", stderr);
      shown++;
    }
  }
}

/// Prints what differs between the two records (both sorted). `root` is left off the paths in
/// it. `usual`: wgvim said that it exits, after ending the programs it had started.
static void git_report(const GitSnap *before, const GitSnap *now, const char *root, bool usual)
{
  bool header = false;
  int i = 0;
  int j = 0;
  while (i < before->n || j < now->n) {
    int c = i >= before->n ? 1 : j >= now->n ? -1 : strcmp(before->f[i].path, now->f[j].path);
    const GitFile *b = c <= 0 ? &before->f[i++] : NULL;
    const GitFile *a = c >= 0 ? &now->f[j++] : NULL;
    const GitFile *f = a != NULL ? a : b;
    const char *what = NULL;
    if (a == NULL) {
      // Only when everything was read again does "not found" mean "removed"; and only when
      // everything was read the first time does "not recorded" mean "added". A watched
      // directory's own repository is always read.
      what = (now->complete || b->top) ? "removed" : NULL;
    } else if (b == NULL) {
      what = !(before->complete || a->top) ? NULL : a->unreadable ? "unreadable" : "added";
    } else if (memcmp(a->digest, b->digest, SHA256_SUM_SIZE) != 0
               || a->unreadable != b->unreadable) {
      what = a->unreadable ? "unreadable" : "changed";
    }
    if (what == NULL) {
      continue;
    }
    if (!header) {
      fputs("\nwgvim: while wgvim ran, these files changed that git takes commands from, and "
            "runs outside the sandbox (in ", stderr);
      git_put(root, 200);
      fputs("):\n", stderr);
      header = true;
    }
    const char *rel = f->path;
    if (path_within(f->path, root) && f->path[strlen(root)] == '/') {
      rel = f->path + strlen(root) + 1;
    }
    fprintf(stderr, "  %-10s  ", what);
    git_put(rel, 200);
    fputs("\n", stderr);
    if (a != NULL && a->text != NULL) {
      git_put_added_lines(b != NULL ? b->text : NULL, a->text);
    }
  }
  if (header) {
    fputs("If you made these changes yourself (git init, git remote add, git branch -u, "
          "installing hooks), there is nothing to do. Otherwise check them before you run git "
          "there again (:help wgvim-sandbox-git).\n", stderr);
  }
  if (!before->complete || !now->complete) {
    fputs("\nwgvim: the directories that the sandbox can write to were not all read (there are "
          "too many, or it took too long), so a git repository that was added to one of them "
          "may not be reported (:help wgvim-sandbox-git).\n", stderr);
  }
  if (!usual) {
    fputs("\nwgvim: wgvim did not exit in the usual way, so programs that it started may still "
          "be running, and can still change the files that git takes commands from "
          "(:help wgvim-sandbox-git).\n", stderr);
  }
}

/// The watcher: records, waits for wgvim to exit (EOF on `fd`), compares, reports, and says on
/// `fd` that it did.
static void git_watch_main(int fd, char **roots, int nroots, const char *root)
  FUNC_ATTR_NORETURN
{
  GitSnap *before = git_snapshot(roots, nroots, GIT_SCAN_MS_START);
  int32_t msg[3] = { before->n, before->complete, (int32_t)getpid() };
  if (write(fd, msg, sizeof(msg)) != (ssize_t)sizeof(msg)) {
    _exit(1);
  }
  bool usual = false;  // 'x' came before the end: wgvim exits, and has ended what it started
  char c;
  ssize_t r;
  while ((r = read(fd, &c, 1)) != 0) {
    if (r < 0 && errno != EINTR) {
      break;
    }
    if (r == 1 && c == 'q') {
      _exit(0);  // wgvim did not wait for the record: it goes on without the watch
    }
    usual = usual || (r == 1 && c == 'x');
  }
  GitSnap *now = git_snapshot(roots, nroots, GIT_SCAN_MS_EXIT);
  git_report(before, now, root, usual);
  fflush(stderr);
  if (write(fd, "k", 1) != 1) {
    _exit(1);
  }
  _exit(0);
}

/// Starts the watcher for the directories that the sandbox can write to. Call when the rules are
/// known and before the restrictions, in the outermost wgvim process.
static void git_watch_start(void)
{
  // The current directory first (the report shows paths relative to it); then the rest.
  char *roots[GIT_MAX_ROOTS];
  int nroots = 0;
  bool all = true;
  char *cwd = real_path(".");
  if (cwd != NULL && writable_rule(cwd) != NULL) {
    roots[nroots++] = xstrdup(cwd);
  }
  for (int i = 0; i < ll.nrules; i++) {
    const char *k = ll.rules[i].access;
    if (!ll.rules[i].ok || (strcmp(k, "rw") != 0 && strcmp(k, "rwx") != 0)) {
      continue;
    }
    char *r = real_path(ll.rules[i].path);
    struct stat st;
    bool add = r != NULL && stat(r, &st) == 0 && S_ISDIR(st.st_mode);
    for (int j = 0; j < nroots && add; j++) {
      add = strcmp(roots[j], r) != 0;
    }
    if (add && nroots == GIT_MAX_ROOTS) {
      all = add = false;
    }
    if (add) {
      roots[nroots++] = r;
    } else {
      xfree(r);
    }
  }
  if (nroots == 0) {
    xfree(cwd);
    return;  // nothing is writable
  }
  char *root = cwd != NULL ? cwd : xstrdup(roots[0]);

  int sv[2];
  pid_t pid = -1;
  if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, sv) == 0) {
    pid = fork();
    if (pid < 0) {
      close(sv[0]);
      close(sv[1]);
    }
  }
  if (pid == 0) {
    (void)helper_stays_child();
    for (int sig = 1; sig < NSIG; sig++) {
      signal(sig, SIG_DFL);
    }
    // Survive a stray Ctrl-C, and still write the report after wgvim exits, when the shell
    // has taken the terminal back (with "stty tostop", SIGTTOU would stop it).
    signal(SIGINT, SIG_IGN);
    signal(SIGQUIT, SIG_IGN);
    signal(SIGPIPE, SIG_IGN);
    signal(SIGTTOU, SIG_IGN);
    signal(SIGHUP, SIG_IGN);  // wgvim's terminal was closed: the watcher still has to answer
    sigset_t none;
    sigemptyset(&none);
    sigprocmask(SIG_SETMASK, &none, NULL);
    int null = open("/dev/null", O_RDWR);
    dup2(null, 0);
    dup2(null, 1);  // stderr (2) stays: the report goes there
    dup2(sv[1], 3);
    for (int i = 4; i < 1024; i++) {
      close(i);
    }
    if (chdir("/") != 0) {
      _exit(1);
    }
    git_watch_main(3, roots, nroots, root);
  }
  for (int i = 0; i < nroots; i++) {
    xfree(roots[i]);
  }
  int32_t msg[3] = { -1, 0, 0 };
  if (pid > 0) {
    close(sv[1]);
    if (!ll.scoped) {
      waitpid(pid, NULL, 0);  // the process in between (helper_stays_child())
    }
    // The record must exist before anything in the project can run.
    struct pollfd pfd = { .fd = sv[0], .events = POLLIN };
    if (poll(&pfd, 1, GIT_SCAN_MS_START + 5000) == 1
        && read(sv[0], msg, sizeof(msg)) == (ssize_t)sizeof(msg) && msg[2] > 1) {
      pid = (pid_t)msg[2];
    } else {
      (void)send(sv[0], "q", 1, MSG_NOSIGNAL);
      close(sv[0]);
      if (ll.scoped) {
        kill(pid, SIGKILL);
        waitpid(pid, NULL, 0);
      }
      pid = -1;
    }
  }
  if (pid < 0) {
    WLOG("sandbox: the .git watch did not start");
    add_note("the .git watch could not be started: changes to the files that git takes "
             "commands from will not be reported%s", "");
    git_watch_failed = true;
    xfree(root);
    return;
  }
  git_watch_pid = pid;
  git_watch_fd = sv[0];
  git_watch_root = root;
  git_watch_nfiles = msg[0];
  git_watch_tree = all && msg[1] != 0;
  ILOG("sandbox: watching %d git files in %s", msg[0], root);
  // For :checkhealth in the editor process the TUI starts (it does not watch itself).
  char buf[MAXPATHL + 32];
  snprintf(buf, sizeof(buf), "%d:%d:%s", (int)msg[0], git_watch_tree ? 1 : 0, root);
  os_setenv(GIT_WATCH_ENV, buf, 1);
}

/// In the editor process started by the TUI: what the TUI's watcher watches, for :checkhealth.
static void take_git_watch_info(void)
{
  const char *v = os_getenv_noalloc(GIT_WATCH_ENV);
  if (v == NULL) {
    return;
  }
  char *end;
  long n = strtol(v, &end, 10);
  if (*end == ':' && (end[1] == '0' || end[1] == '1') && end[2] == ':' && end[3] == '/') {
    git_watch_nfiles = (int)n;
    git_watch_tree = end[1] == '1';
    git_watch_root = xstrdup(end + 3);
  }
  os_unsetenv(GIT_WATCH_ENV);
}

/// Reads the parent and the state ('R', 'S', 'T' stopped, 'Z' zombie, ...) of process `pid`.
static bool proc_stat(int pid, int *ppid, char *state)
{
  char path[64];
  char buf[512];
  snprintf(path, sizeof(path), "/proc/%d/stat", (int)pid);
  int fd = open(path, O_RDONLY | O_CLOEXEC);
  if (fd < 0) {
    return false;
  }
  ssize_t n = read(fd, buf, sizeof(buf) - 1);
  close(fd);
  if (n <= 0) {
    return false;
  }
  buf[n] = NUL;
  // "pid (name) state ppid ...": the name may hold spaces and ')'; the last ')' ends it.
  char *p = strrchr(buf, ')');
  int pp;
  if (p == NULL || sscanf(p + 1, " %c %d", state, &pp) != 2) {
    return false;
  }
  *ppid = pp;
  return true;
}

static int proc_cmp(const void *a, const void *b)
{
  int x = ((const LLProc *)a)->pid;
  int y = ((const LLProc *)b)->pid;
  return x < y ? -1 : x > y;
}

/// Lists the processes that were started in this sandbox and are still there: those that descend
/// from this process and, with `domain`, also the user's other processes that this process may
/// look into. Landlock allows that for processes inside this sandbox only; the caller has
/// checked that it does (see end_leftover()). The helpers outside the sandbox are not among
/// them: the clipboard helper only as our child, which (with its own) is not started "in" it.
///
/// @return their number; `*out` [allocated] holds them.
static int leftover_list(LLProc **out, bool domain)
{
  *out = NULL;
  DIR *d = opendir("/proc");
  if (d == NULL) {
    return 0;
  }
  LLProc *p = NULL;
  int n = 0;
  int cap = 0;
  pid_t self = getpid();
  struct dirent *e;
  while ((e = readdir(d)) != NULL) {
    int pid = 0;
    const char *c = e->d_name;
    for (; ascii_isdigit(*c) && pid < 100000000; c++) {
      pid = 10 * pid + (*c - '0');
    }
    LLProc x = { .pid = pid };
    if (*c != NUL || pid <= 1 || pid == self || pid == git_watch_pid || pid == ll_clip_pid
        || !proc_stat(x.pid, &x.ppid, &x.state)) {
      continue;
    }
    if (n == cap) {
      cap = cap > 0 ? 2 * cap : 256;
      p = xrealloc(p, (size_t)cap * sizeof(LLProc));
    }
    p[n++] = x;
  }
  closedir(d);
  if (n > 1) {
    qsort(p, (size_t)n, sizeof(LLProc), proc_cmp);
  }
  for (bool more = n > 0; more;) {
    more = false;
    for (int i = 0; i < n; i++) {
      if (p[i].mark) {
        continue;
      }
      LLProc key = { .pid = p[i].ppid };
      const LLProc *parent = p[i].ppid == self
                             ? NULL : bsearch(&key, p, (size_t)n, sizeof(LLProc), proc_cmp);
      if (p[i].ppid == self || (parent != NULL && parent->mark)) {
        p[i].mark = more = true;
      }
    }
  }
  uid_t uid = getuid();
  int k = 0;
  for (int i = 0; i < n; i++) {
    if (!p[i].mark && domain) {
      char path[64];
      char link[8];
      struct stat st;
      snprintf(path, sizeof(path), "/proc/%d", (int)p[i].pid);
      bool mine = stat(path, &st) == 0 && st.st_uid == uid;
      snprintf(path, sizeof(path), "/proc/%d/cwd", (int)p[i].pid);
      p[i].mark = mine && readlink(path, link, sizeof(link)) > 0;
    }
    if (p[i].mark) {
      p[k++] = p[i];
    }
  }
  *out = p;
  return k;
}

/// At exit, in the outermost wgvim process: ends every program that is still running in the
/// sandbox, and waits until they are gone. What went on running after wgvim could change the
/// files that git takes commands from after the watcher has compared them, and write to the
/// terminal over its report.
static void end_leftover(void)
{
  if (ll_server_pid > 0) {
    // The editor process that this TUI process started has normally exited by now. If not (the
    // TUI was told to stop, say), it sees that its UI is gone: give it time to keep its files.
    for (int i = 0; i < 300 && waitpid(ll_server_pid, NULL, WNOHANG) == 0; i++) {
      usleep(10000);
    }
  }
  // The watcher is outside the sandbox, and with Landlock's signal scope it is our child (so its
  // process ID is still its own). When Landlock refuses to let us signal it, signals from here
  // reach nothing outside the sandbox; when Landlock refuses to let us look into it, what we
  // can look into is inside the sandbox.
  pid_t w = git_watch_pid;
  char path[64];
  char link[8];
  snprintf(path, sizeof(path), "/proc/%d/cwd", (int)w);
  bool fenced = ll.scoped && w > 0 && kill(w, 0) != 0 && errno == EPERM;
  bool domain = w > 0 && readlink(path, link, sizeof(link)) < 0 && errno == EACCES;

  // What was told to stop a moment ago (a shell whose terminal was closed, a job that got
  // SIGTERM) is given a little time to do so by itself.
  LLProc *p = NULL;
  int n = leftover_list(&p, domain);
  for (int t = 0; t < 25 && n > 0; t++) {
    int alive = 0;
    for (int i = 0; i < n; i++) {
      alive += p[i].state != 'Z' && p[i].state != 'X';
    }
    if (alive == 0) {
      break;
    }
    xfree(p);
    usleep(10000);
    n = leftover_list(&p, domain);
  }
  int running = 0;
  char names[80] = "";
  for (int i = 0; i < n; i++) {
    if (p[i].state == 'Z' || p[i].state == 'X') {
      continue;
    }
    if (++running <= 3) {
      char comm[32] = "?";
      snprintf(path, sizeof(path), "/proc/%d/comm", (int)p[i].pid);
      int fd = open(path, O_RDONLY | O_CLOEXEC);
      ssize_t len = fd >= 0 ? read(fd, comm, sizeof(comm) - 1) : -1;
      if (fd >= 0) {
        close(fd);
      }
      if (len > 0) {
        comm[len] = NUL;
      }
      for (char *c = comm; *c != NUL; c++) {
        if (*c == '\n') {
          *c = NUL;
          break;
        }
        if ((unsigned char)(*c) <= 0x20 || (unsigned char)(*c) >= 0x7f) {
          *c = '?';  // the name is the program's to choose
        }
      }
      xstrlcat(names, names[0] != NUL ? ", " : "", sizeof(names));
      xstrlcat(names, comm, sizeof(names));
    }
  }

  bool gone = false;
  if (fenced) {
    // All of them at once, also those that were started while we looked: -1 means every process
    // that we may signal, and with Landlock's scope those are the processes in this sandbox.
    kill(-1, SIGKILL);
    // Wait until they are gone: none may be in the middle of a write when the watcher compares.
    for (int t = 0; t < 300 && !gone; t++) {
      gone = true;
      for (int i = 0; i < n; i++) {
        int pp;
        char state;
        if (p[i].pid > 0 && waitpid(p[i].pid, NULL, WNOHANG) <= 0
            && proc_stat(p[i].pid, &pp, &state) && state != 'Z' && state != 'X') {
          gone = false;
        } else {
          p[i].pid = 0;
        }
      }
      if (!gone) {
        usleep(10000);
      }
    }
    xfree(p);
    usleep(10000);  // and for those that we could not see
  } else {
    // An older kernel: what descends from this process. It adopted the orphans (see
    // landlock_init()), and the helpers are not its children, so the sandbox is empty exactly
    // when it has no child left. That is not certain to happen: a program that keeps moving
    // into a new process can stay ahead.
    xfree(p);
    for (int t = 0; t < 3000 && !gone; t++) {
      n = leftover_list(&p, false);
      for (int i = 0; i < n; i++) {
        kill(p[i].pid, SIGKILL);
      }
      xfree(p);
      pid_t r;
      while ((r = waitpid(-1, NULL, WNOHANG)) > 0) {}
      gone = ll.scoped ? n == 0 : (r < 0 && errno == ECHILD);
      if (!gone) {
        usleep(1000);
      }
    }
  }
  if (running > 0) {
    fprintf(stderr, "\nwgvim: ended %d program%s that wgvim had started and that %s still running "
            "(%s%s). Programs do not outlive a sandboxed wgvim (:help wgvim-sandbox-exit).\n",
            running, running == 1 ? "" : "s", running == 1 ? "was" : "were", names,
            running > 3 ? ", ..." : "");
  }
  if (!gone) {
    fprintf(stderr, "\nwgvim: programs that wgvim had started are still running and could not be "
            "ended. They can still change the files that git takes commands from: check "
            ".git/config and the git hooks before you run git in a directory that wgvim could "
            "write to (:help wgvim-sandbox-git).\n");
  }
}
#endif

/// Copies `data` to (or, with `paste`, reads) register "+" or "*" through the clipboard helper.
///
/// @return the pasted text, or "" after a copy; sets `err` on failure.
String landlock_clipboard(bool paste, bool primary, String data, Arena *arena, Error *err)
{
#ifdef __linux__
  if (ll.clip_fd < 0) {
    api_set_error(err, kErrorTypeException, "no clipboard helper (see :help wgvim-sandbox)");
    return (String)STRING_INIT;
  }
  unsigned char hdr[6] = { paste ? 'p' : 'c', primary ? '*' : '+' };
  uint32_t len = paste ? 0 : (uint32_t)MIN(data.size, CLIP_MAX);
  memcpy(hdr + 2, &len, 4);
  uint32_t rlen = CLIP_FAIL;
  bool ok = full_io(ll.clip_fd, hdr, sizeof(hdr), false)
            && (len == 0 || full_io(ll.clip_fd, data.data, len, false))
            && full_io(ll.clip_fd, &rlen, 4, true);
  if (!ok || rlen == CLIP_FAIL || rlen > CLIP_MAX) {
    api_set_error(err, kErrorTypeException, "clipboard: %s failed", ll.clip_tool);
    return (String)STRING_INIT;
  }
  String out = { .data = arena_alloc(arena, rlen + 1, false), .size = rlen };
  if (rlen > 0 && !full_io(ll.clip_fd, out.data, rlen, true)) {
    api_set_error(err, kErrorTypeException, "clipboard: %s failed", ll.clip_tool);
    return (String)STRING_INIT;
  }
  out.data[rlen] = NUL;
  return out;
#else
  (void)paste; (void)primary; (void)data; (void)arena;
  api_set_error(err, kErrorTypeException, "no clipboard helper");
  return (String)STRING_INIT;
#endif
}

/// For the TUI process, which alone may connect(): whether it may connect to the socket at
/// `addr`, and through what. Only wgvim's own sockets may be reached: those in this process's
/// temp directory, where the editor process that it starts keeps its own.
///
/// The socket is opened once here (as a location, O_PATH), checked, and then connected to
/// through that descriptor, so that what is checked is what is connected to: a path that is
/// looked up twice could lead somewhere else the second time.
///
/// @return [allocated] the path to connect to (`addr` itself without the sandbox), or NULL when
///         the connection is refused.
char *landlock_connect_path(const char *addr)
{
  if (!landlock_active()) {
    return xstrdup(addr);
  }
#ifdef __linux__
  static int held = -1;  // open until the next call: the connection is made through it
  if (held >= 0) {
    close(held);
    held = -1;
  }
  char *root = real_path(ll.temp_root);  // no trailing separator
  int fd = root != NULL ? open(addr, O_PATH | O_CLOEXEC) : -1;
  char link[64];
  char real[MAXPATHL];
  struct stat st;
  ssize_t n = -1;
  if (fd >= 0) {
    snprintf(link, sizeof(link), "/proc/self/fd/%d", fd);
    n = readlink(link, real, sizeof(real) - 1);
  }
  real[n > 0 ? n : 0] = NUL;
  bool ok = n > 0 && fstat(fd, &st) == 0 && S_ISSOCK(st.st_mode) && path_within(real, root);
  xfree(root);
  if (!ok) {
    if (fd >= 0) {
      close(fd);
    }
    return NULL;
  }
  held = fd;
  return xstrdup(link);
#else
  return xstrdup(addr);
#endif
}

/// Applies the sandbox. Exits with an error if it cannot be applied in full (Landlock and the
/// system call filter), unless `mode` is "off": wgvim does not run unconfined without being
/// told to.
///
/// @param mode      "on", "off", "require" (the same as "on", kept for existing scripts), or
///                  NULL for $WGVIM_SANDBOX (default "on")
/// @param allow_rw  extra read-write paths (--sandbox-allow)
/// @param allow_ro  extra read-only paths (--sandbox-allow-ro)
/// @param tui       this process will be the TUI client, which connects to its server
void landlock_init(const char *mode, char **allow_rw, int n_rw, char **allow_ro, int n_ro,
                   bool tui)
{
  if (mode == NULL) {
    mode = os_getenv_noalloc("WGVIM_SANDBOX");
  }
  if (mode == NULL || *mode == NUL) {
    mode = "on";
  }
  if (strequal(mode, "off")) {
    ll.status = kLandlockOff;
    ll.reason = "turned off (--sandbox off or $WGVIM_SANDBOX=off)";
    return;
  } else if (!strequal(mode, "require") && !strequal(mode, "on")) {
    fprintf(stderr, "wgvim: --sandbox must be on, off or require (got \"%s\")\n", mode);
    os_exit(2);
  }

#ifndef __linux__
  ll.status = kLandlockUnavailable;
  ll.reason = "Landlock is only available on Linux";
#else
  int abi = (int)syscall(SYS_landlock_create_ruleset, NULL, 0, LL_CREATE_RULESET_VERSION);
  if (abi < 0) {
    ll.status = kLandlockUnavailable;
    ll.reason = errno == EOPNOTSUPP ? "Landlock is disabled in this kernel (boot option lsm=)"
                                    : "this kernel has no Landlock (needs Linux 5.13+ "
                                      "or RHEL 9.6+)";
    goto done;
  }
  ll.abi = abi;

  uint64_t handled = LL_FS_EXECUTE | LL_FS_WRITE_FILE | LL_FS_READ_FILE | LL_FS_READ_DIR
                     | LL_FS_REMOVE_DIR | LL_FS_REMOVE_FILE | LL_FS_MAKE_CHAR | LL_FS_MAKE_DIR
                     | LL_FS_MAKE_REG | LL_FS_MAKE_SOCK | LL_FS_MAKE_FIFO | LL_FS_MAKE_BLOCK
                     | LL_FS_MAKE_SYM;
  if (abi >= 2) {
    handled |= LL_FS_REFER;
  }
  if (abi >= 3) {
    handled |= LL_FS_TRUNCATE;
  }
  struct ll_ruleset_attr attr = { .handled_access_fs = handled };
  size_t attr_size = sizeof(uint64_t);
  if (abi >= 4) {
    attr.handled_access_net = LL_NET_BIND_TCP | LL_NET_CONNECT_TCP;  // and no rule allows any
    attr_size = 2 * sizeof(uint64_t);
    ll.network = true;
  }
  if (abi >= 6) {
    attr.scoped = LL_SCOPE_ABSTRACT_UNIX_SOCKET | LL_SCOPE_SIGNAL;
    attr_size = sizeof(attr);
    ll.scoped = true;
  }
  int rfd = (int)syscall(SYS_landlock_create_ruleset, &attr, attr_size, 0);
  if (rfd < 0) {
    ll.status = kLandlockFailed;
    ll.reason = "landlock_create_ruleset() failed";
    ll.network = ll.scoped = false;
    goto done;
  }

  const char *home_env = os_homedir();
  ll.home = real_path(home_env);

  // System: programs, libraries, headers, configuration, kernel interfaces.
  static const char *const sys_rx[] = { "/usr", "/bin", "/sbin", "/lib", "/lib64", "/opt" };
  for (size_t i = 0; i < ARRAY_SIZE(sys_rx); i++) {
    add_rule(rfd, handled, sys_rx[i], "rx", false);
  }
  static const char *const sys_ro[] = { "/etc", "/proc", "/sys", "/var/lib/sss",
                                        "/dev/urandom", "/dev/random" };
  for (size_t i = 0; i < ARRAY_SIZE(sys_ro); i++) {
    add_rule(rfd, handled, sys_ro[i], "ro", false);
  }
  // Terminals. Not "/dev/pts" and "/dev/ptmx": those would be every terminal of the user. The
  // terminals for :terminal come from a pool that the outermost process opens here, before the
  // restrictions; the TUI process passes it to the editor process that it starts.
  static const char *const devs[] = { "/dev/null", "/dev/zero", "/dev/full", "/dev/tty" };
  for (size_t i = 0; i < ARRAY_SIZE(devs); i++) {
    add_rule(rfd, handled, devs[i], "dev", false);
  }
  bool of_tui = false;  // this is the editor process that a wgvim TUI process started
  if (tui) {
    pty_pool_start();
    pty_pool_pass();
  } else if (!(of_tui = pty_pool_take())) {
    pty_pool_start();
  }
  for (int i = 0; i < ll_npty; i++) {
    add_rule(rfd, handled, ll_pty[i].slave, "dev", false);
  }
  // The terminal that wgvim runs in, by name: for the TUI process only, which draws on it. The
  // editor process and the programs it starts have no use for it, and could read what is typed
  // into wgvim from it, or write to the terminal behind wgvim's back.
  for (int fd = 0; tui && fd <= 2; fd++) {
    char *tty = isatty(fd) ? ttyname(fd) : NULL;
    if (tty != NULL) {
      add_rule(rfd, handled, tty, "dev", false);
    }
  }

  // wgvim itself: the executable (the TUI starts it again as the server), $VIMRUNTIME, parsers.
  const char *progpath = get_vim_var_str(VV_PROGPATH);
  if (progpath != NULL && *progpath != NUL) {
    char *dir = real_path(progpath);
    if (dir != NULL) {
      *path_tail(dir) = NUL;
      add_rule(rfd, handled, dir, "rx", false);
      xfree(dir);
    }
  }
  char *vimruntime = vim_getenv("VIMRUNTIME");
  add_rule(rfd, handled, vimruntime, "ro", false);
  xfree(vimruntime);
  char *libdir = get_lib_dir();
  add_rule(rfd, handled, libdir, "ro", false);
  xfree(libdir);

  // Config and installed plugins: read-only. State, cache and temp: read-write.
  char *p = stdpaths_user_conf_subpath("");
  add_rule(rfd, handled, p, "ro", false);
  xfree(p);
  add_xdg_dirs(rfd, handled, kXDGConfigDirs);
  p = stdpaths_user_data_subpath("");
  add_rule(rfd, handled, p, "ro", false);
  xfree(p);
  add_xdg_dirs(rfd, handled, kXDGDataDirs);
  p = mkdir_get(stdpaths_user_state_subpath("", 0, false));
  add_rule(rfd, handled, p, "rw", true);
  xfree(p);
  p = mkdir_get(stdpaths_user_cache_subpath(""));
  add_rule(rfd, handled, p, "rw", true);
  xfree(p);
  const char *logfile = os_getenv_noalloc("WGVIM_LOG_FILE");
  if (logfile != NULL && *logfile != NUL) {
    FILE *f = fopen(logfile, "a");
    if (f != NULL) {
      fclose(f);
    }
    add_rule(rfd, handled, logfile, "rw", false);
  }
  // This process's own temp directory ("/tmp/wgvim.<user>/XXXXXX"), which child processes get
  // as $TMPDIR below: not the directory above it, which the user's other wgvim sessions share.
  // A sandboxed program of one session could otherwise replace the temp files and the socket
  // of another.
  char *temp_root = NULL;
  char *tempdir = vim_gettempdir();
  if (tempdir != NULL) {
    temp_root = xstrdup(tempdir);
    char *end = temp_root + strlen(temp_root);
    while (end > temp_root + 1 && end[-1] == '/') {
      *--end = NUL;
    }
    if (of_tui) {
      // The directory it is in is the TUI process's own (our $TMPDIR). It is one session with
      // us: :restart leaves the session file there for the editor process that comes after.
      char *session = xstrdup(temp_root);
      *path_tail_with_sep(session) = NUL;
      add_rule(rfd, handled, session, "rw", true);
      xfree(session);
    } else {
      add_rule(rfd, handled, temp_root, "rw", true);
    }
    // The sandbox cannot make another one if a cleaner of old files in /tmp removes this one
    // during a long session. systemd-tmpfiles skips a directory that is locked like this.
    int fd = open(temp_root, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd >= 0 && flock(fd, LOCK_SH | LOCK_NB) != 0) {
      close(fd);  // otherwise kept open, with the lock, for as long as this process runs
    }
  }

  // Dotfiles that :! and :terminal shells, git and clangd read; private tool directories.
  static const char *const home_ro[] = { ".bashrc", ".bash_profile", ".bash_logout", ".profile",
                                         ".inputrc", ".gitconfig", ".config/git",
                                         ".config/clangd", ".clang-format", ".clang-tidy",
                                         ".editorconfig" };
  for (size_t i = 0; i < ARRAY_SIZE(home_ro); i++) {
    add_home_rule(rfd, handled, home_ro[i], "ro");
  }
  add_home_rule(rfd, handled, ".local/bin", "rx");
  add_home_rule(rfd, handled, "bin", "rx");
  // clangd keeps an index for files outside a project in ~/.cache/clangd.
  if (os_can_exe("clangd", NULL, true) && ll.home != NULL) {
    char *cd = join_path(ll.home, ".cache/clangd");
    xfree(mkdir_get(cd));
    add_home_rule(rfd, handled, ".cache/clangd", "rw");
  }

  // The work: the current directory tree, and what was named on the command line.
  char cwd[MAXPATHL];
  if (os_dirname(cwd, sizeof(cwd)) == OK) {
    add_work_dir(rfd, handled, cwd, "the current directory");
  }
  for (int i = 0; i < GARGCOUNT; i++) {
    char *name = GARGLIST[i].ae_fname;
    char *real = real_path(name);
    if (real == NULL) {
      // A new file. Inside the current directory it can be created; elsewhere it cannot.
      continue;
    }
    if (os_isdir(real)) {
      add_work_dir(rfd, handled, real, name);
    } else {
      add_rule(rfd, handled, real, "rw", true);  // this file only
    }
    xfree(real);
  }
  for (int i = 0; i < n_rw; i++) {
    add_rule(rfd, handled, allow_rw[i], "rwx", true);
  }
  for (int i = 0; i < n_ro; i++) {
    add_rule(rfd, handled, allow_ro[i], "rx", true);
  }

  // Landlock and seccomp apply to the calling thread (and what it starts later): there must
  // be no other thread yet.
  if (count_threads() != 1) {
    ll.status = kLandlockFailed;
    ll.reason = "other threads were already running";
    ll.network = ll.scoped = false;
    close(rfd);
    xfree(temp_root);
    goto done;
  }
  // The clipboard helper is forked before the restrictions: by the TUI process, which passes it
  // to the editor process it starts; or by the editor process when there is no TUI.
  if (tui) {
    start_clipboard_helper();
    pass_clipboard_helper();
  } else if (!take_clipboard_helper()) {
    start_clipboard_helper();
  }
  // The .git watch belongs to the outermost wgvim process: the TUI process, or the editor
  // process when no TUI started it. An editor started with --embed by another UI is skipped:
  // that UI would not show its report.
  if (tui || !embedded_mode) {
    git_watch_start();
    ll_outermost = true;
    if (!ll.scoped) {
      // At exit this process ends the programs that are left in the sandbox. Without Landlock's
      // signal scope (ABI 6) it has to find them by descent, so it adopts the orphans.
      prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0);
    }
  } else {
    take_git_watch_info();
  }
  // From here on, setuid programs (sudo, su) cannot gain privileges; Landlock requires this.
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0
      || syscall(SYS_landlock_restrict_self, rfd, 0) != 0) {
    ll.status = kLandlockFailed;
    ll.reason = "landlock_restrict_self() failed";
    ll.network = ll.scoped = false;
    close(rfd);
    xfree(temp_root);
    goto done;
  }
  close(rfd);
  ll.status = kLandlockActive;
  ll.connect = tui;
  ll.seccomp = install_seccomp(tui);
  if (!ll.seccomp) {
    fprintf(stderr, "wgvim: the sandbox could not be applied: its system call filter (seccomp) "
            "could not be installed.\nTo run without the sandbox, start wgvim with "
            "\"--sandbox off\".\n");
    os_exit(1);
  }
  if (temp_root != NULL) {
    // Child programs (compilers, clangd preambles, ...) get the session's directory as $TMPDIR:
    // our own, or the TUI process's, which we already have. Not our own inside the TUI's:
    // :restart starts the next editor process from this one, and what that one puts in its
    // $TMPDIR must still be there when this one has exited and removed its own.
    //
    // The same directory is their $XDG_RUNTIME_DIR. The user's ("/run/user/<uid>") is outside
    // the sandbox, with the desktop's sockets in it; wgvim itself would put the socket of the
    // editor process that :restart starts there, and fail.
    if (!of_tui) {
      os_setenv("TMPDIR", temp_root, 1);
      os_setenv("XDG_RUNTIME_DIR", temp_root, 1);
    }
    ll.temp_root = temp_root;
  }
  ILOG("sandbox active: Landlock ABI %d, %d rules", abi, ll.nrules);
#endif

done:
  if (ll.status != kLandlockActive) {
    fprintf(stderr, "wgvim: the sandbox could not be applied: %s.\nTo run without the sandbox, "
            "start wgvim with \"--sandbox off\" (:help wgvim-sandbox).\n", ll.reason);
    os_exit(1);
  }
}

/// For :restart, around starting the editor process that replaces this one: with `on`, lets
/// that process inherit what this one got from the TUI process (the terminals, the clipboard
/// helper, what the .git watch watches), as the TUI process did for this one; with `on` false,
/// takes that back, so that no other program started from here inherits it.
void landlock_pass_on(bool on)
{
#ifdef __linux__
  if (ll.status != kLandlockActive) {
    return;
  }
  if (on) {
    pty_pool_pass();
    pass_clipboard_helper();
    if (git_watch_root != NULL) {
      char buf[MAXPATHL + 32];
      snprintf(buf, sizeof(buf), "%d:%d:%s", git_watch_nfiles, git_watch_tree ? 1 : 0,
               git_watch_root);
      os_setenv(GIT_WATCH_ENV, buf, 1);
    }
    return;
  }
  for (int i = 0; i < ll_npty; i++) {
    fcntl(ll_pty[i].master, F_SETFD, FD_CLOEXEC);
  }
  if (ll.clip_fd >= 0) {
    fcntl(ll.clip_fd, F_SETFD, FD_CLOEXEC);
  }
  os_unsetenv(PTY_ENV);
  os_unsetenv(CLIP_ENV);
  os_unsetenv(GIT_WATCH_ENV);
#else
  (void)on;
#endif
}

/// Takes a terminal from the pool for a job (|wgvim-sandbox-terminals|): opens its two sides
/// like openpty(), with `termp` and `winp` applied.
///
/// @return its number, for landlock_pty_release(); or -1 when the sandbox is not active or no
///         terminal is free (the caller then tries the usual way).
int landlock_openpty(int *master, int *slave, const struct termios *termp,
                     const struct winsize *winp)
{
#ifdef __linux__
  for (int i = 0; ll.status == kLandlockActive && i < ll_npty; i++) {
    if (ll_pty[i].lent) {
      continue;
    }
    // Free only when nothing has its slave side open: a program of the job before could still
    // be running in the background.
    struct pollfd pfd = { .fd = ll_pty[i].master, .events = 0 };
    if (poll(&pfd, 1, 0) != 1 || !(pfd.revents & POLLHUP)) {
      continue;
    }
    int s = open(ll_pty[i].slave, O_RDWR | O_NOCTTY | O_CLOEXEC);
    int m = s >= 0 ? fcntl(ll_pty[i].master, F_DUPFD_CLOEXEC, 3) : -1;
    if (m < 0) {
      if (s >= 0) {
        close(s);
      }
      continue;
    }
    // As new: nothing left of what the job before wrote, typed or set.
    tcflush(s, TCIOFLUSH);
    if (termp != NULL) {
      tcsetattr(s, TCSANOW, termp);
    }
    if (winp != NULL) {
      ioctl(s, TIOCSWINSZ, winp);
    }
    ll_pty[i].lent = true;
    *master = m;
    *slave = s;
    return i;
  }
#else
  (void)master;
  (void)slave;
  (void)termp;
  (void)winp;
#endif
  return -1;
}

/// Gives terminal `slot` of landlock_openpty() back, when the job has closed its master side.
///
/// Closing the only master side of a terminal makes the kernel hang it up: SIGHUP for the
/// shell in it, which passes it on to its jobs. The pool keeps a master side open, so that the
/// terminal can be used again; the signals are sent from here instead, as the kernel sends them
/// (to the session's leader and to the group in the foreground, each with SIGCONT).
void landlock_pty_release(int slot)
{
#ifdef __linux__
  if (slot < 0 || slot >= ll_npty || !ll_pty[slot].lent) {
    return;
  }
  ll_pty[slot].lent = false;
  int m = ll_pty[slot].master;
  pid_t sid = 0;
  if (ioctl(m, TIOCGSID, &sid) != 0 || sid <= 1 || sid == getsid(0)) {
    return;  // no session has it as its terminal: the job's shell is gone, as the kernel sees it
  }
  // Our own group is never what the terminal reports (no job shares our session), but a signal
  // must not go to it, or to "every process", under any circumstances.
  pid_t pgrp = tcgetpgrp(m);
  if (pgrp > 1 && pgrp != getpgrp()) {
    kill(-pgrp, SIGHUP);
    kill(-pgrp, SIGCONT);
  }
  if (sid != pgrp) {
    kill(sid, SIGHUP);
    kill(sid, SIGCONT);
  }
#else
  (void)slot;
#endif
}

/// @return what to tell the user when a job that needs a terminal could not be started with
///         error `status` because of the sandbox, or NULL.
const char *landlock_pty_error(int status)
{
#ifdef __linux__
  if (ll.status == kLandlockActive && (status == -EACCES || status == -ENOENT)) {
    return ll_npty == 0
           ? "the sandbox has no terminals (:help wgvim-sandbox-terminals)"
           : "all terminals of the sandbox are in use (:help wgvim-sandbox-terminals)";
  }
#else
  (void)status;
#endif
  return NULL;
}

/// In the TUI process: the editor process it started, which gets time to exit by itself before
/// landlock_git_check() ends what is left in the sandbox.
void landlock_server_started(int pid)
{
#ifdef __linux__
  ll_server_pid = (pid_t)pid;
#else
  (void)pid;
#endif
}

/// At exit, in the outermost wgvim process: ends the programs that are still running in the
/// sandbox, then lets the watcher compare and report, and waits for it, so that its report comes
/// before the shell prompt. Call after the terminal is restored.
void landlock_git_check(void)
{
#ifdef __linux__
  if (!ll_outermost) {
    return;
  }
  ll_outermost = false;
  end_leftover();
  bool ok = false;
  pid_t pid = git_watch_pid;
  git_watch_pid = 0;
  if (pid > 0) {
    // On a kernel without Landlock signal scoping a sandboxed process could stop the watcher,
    // or kill it. (With scoping this signal is refused, and not needed.)
    kill(pid, SIGCONT);
    // 'x': we exit, and nothing that we started is left. Then the end of input: compare.
    if (send(git_watch_fd, "x", 1, MSG_NOSIGNAL) == 1 && shutdown(git_watch_fd, SHUT_WR) == 0) {
      struct pollfd pfd = { .fd = git_watch_fd, .events = POLLIN };
      uint64_t end = now_ms() + GIT_SCAN_MS_EXIT + 3000;
      char c = NUL;
      int r;
      do {
        uint64_t now = now_ms();
        r = poll(&pfd, 1, now < end ? (int)(end - now) : 0);
      } while (r < 0 && errno == EINTR);
      ok = r == 1 && read(git_watch_fd, &c, 1) == 1 && c == 'k';
    }
    close(git_watch_fd);
    git_watch_fd = -1;
    for (int i = 0; ok && i < 50 && waitpid(pid, NULL, WNOHANG) == 0; i++) {
      usleep(2000);
    }
  }
  if (!ok && (pid > 0 || git_watch_failed)) {
    // Nothing was compared: say so rather than stay silent.
    fprintf(stderr, "\nwgvim: the .git watch %s, so changes to the files that git takes commands "
            "from were not checked: check .git/config and the git hooks before you run git in "
            "%s (:help wgvim-sandbox-git).\n",
            pid > 0 ? "was stopped or did not finish" : "could not be started",
            git_watch_root != NULL ? git_watch_root : "a directory that wgvim could write to");
  }
#endif
}

/// Information for :checkhealth and tests (|nvim__sandbox_info()|).
Dict landlock_info(Arena *arena)
{
  static const char *const names[] = { "off", "active", "unavailable", "failed" };
  Dict rv = arena_dict(arena, 16);
  PUT_C(rv, "status", CSTR_AS_OBJ(names[ll.status]));
  PUT_C(rv, "abi", INTEGER_OBJ(ll.abi));
  PUT_C(rv, "reason", CSTR_AS_OBJ(ll.reason ? ll.reason : ""));
  PUT_C(rv, "network", BOOLEAN_OBJ(ll.network));
  PUT_C(rv, "scoped", BOOLEAN_OBJ(ll.scoped));
  PUT_C(rv, "seccomp", BOOLEAN_OBJ(ll.seccomp));
  PUT_C(rv, "net_filter", BOOLEAN_OBJ(ll.net_filter));
  PUT_C(rv, "connect", BOOLEAN_OBJ(ll.connect));
  PUT_C(rv, "clipboard", CSTR_AS_OBJ(ll.clip_tool ? ll.clip_tool : ""));
#ifdef __linux__
  PUT_C(rv, "git_watch", CSTR_AS_OBJ(git_watch_root ? git_watch_root : ""));
  PUT_C(rv, "git_watch_files", INTEGER_OBJ(git_watch_nfiles));
  PUT_C(rv, "git_watch_tree", BOOLEAN_OBJ(git_watch_tree));
  PUT_C(rv, "terminals", INTEGER_OBJ(ll_npty));
#endif
  Array rules = arena_array(arena, (size_t)ll.nrules);
  for (int i = 0; i < ll.nrules; i++) {
    Dict r = arena_dict(arena, 4);
    PUT_C(r, "path", CSTR_AS_OBJ(ll.rules[i].path));
    PUT_C(r, "access", CSTR_AS_OBJ(ll.rules[i].access));
    PUT_C(r, "ok", BOOLEAN_OBJ(ll.rules[i].ok));
    PUT_C(r, "error", CSTR_AS_OBJ(ll.rules[i].error ? ll.rules[i].error : ""));
    ADD_C(rules, DICT_OBJ(r));
  }
  PUT_C(rv, "rules", ARRAY_OBJ(rules));
  Array notes = arena_array(arena, (size_t)ll.nnotes);
  for (int i = 0; i < ll.nnotes; i++) {
    ADD_C(notes, CSTR_AS_OBJ(ll.notes[i]));
  }
  PUT_C(rv, "notes", ARRAY_OBJ(notes));
  return rv;
}
