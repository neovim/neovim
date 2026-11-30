#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <uv.h>
#ifndef MSWIN
# include <sys/socket.h>
# include <sys/un.h>
# include <unistd.h>
#endif

#include "nvim/ascii_defs.h"
#include "nvim/charset.h"
#include "nvim/event/defs.h"
#include "nvim/event/loop.h"
#include "nvim/event/multiqueue.h"
#include "nvim/event/socket.h"
#include "nvim/event/stream.h"
#include "nvim/gettext_defs.h"
#include "nvim/log.h"
#include "nvim/main.h"
#include "nvim/memory.h"
#include "nvim/os/fs.h"
#include "nvim/os/fs_defs.h"
#include "nvim/os/os_defs.h"
#include "nvim/path.h"
#include "nvim/types_defs.h"

#include "event/socket.c.generated.h"

/// Checks if an address string looks like a TCP endpoint, and returns the end of the host part.
///
/// @param address Address string
/// @return pointer to the end of the host part of the address, or NULL if it is not a TCP address
char *socket_address_tcp_host_end(const char *address)
{
  if (address == NULL) {
    return NULL;
  }

  // Windows drive letter path: "X:/..." is a local path, not TCP.
  if (ASCII_ISALPHA((uint8_t)address[0]) && address[1] == ':' && address[2] == '/') {
    return NULL;
  }

  char *colon = strrchr((char *)address, ':');
  return colon != NULL && colon != address ? colon : NULL;
}

int socket_watcher_init(Loop *loop, SocketWatcher *watcher, const char *endpoint,
                        const char *bound_path)
  FUNC_ATTR_NONNULL_ARG(1, 2, 3)
{
  xstrlcpy(watcher->addr, endpoint, sizeof(watcher->addr));
  char *addr = watcher->addr;
  char *host_end = socket_address_tcp_host_end(addr);

  if (host_end) {
    // Split user specified address into two strings, addr (hostname) and port.
    *host_end = NUL;
    char *port = host_end + 1;
    intmax_t iport;

    int ok = try_getdigits(&(char *){ port }, &iport);
    if (!ok || iport < 0 || iport > UINT16_MAX) {
      ELOG("Invalid port: %s", port);
      return UV_EINVAL;
    }

    if (*port == NUL) {
      // When no port is given, (uv_)getaddrinfo expects NULL otherwise the
      // implementation may attempt to lookup the service by name (and fail)
      port = NULL;
    }

    uv_getaddrinfo_t request;

    int retval = uv_getaddrinfo(&loop->uv, &request, NULL, addr, port,
                                &(struct addrinfo){ .ai_family = AF_UNSPEC,
                                                    .ai_socktype = SOCK_STREAM, });
    if (retval != 0) {
      ELOG("Host lookup failed: %s", endpoint);
      return retval;
    }
    snprintf(host_end, sizeof(watcher->addr) - (size_t)(host_end - addr), ":%" PRIdMAX, iport);
    watcher->uv.tcp.addrinfo = request.addrinfo;

    uv_tcp_init(&loop->uv, &watcher->uv.tcp.handle);
    uv_tcp_nodelay(&watcher->uv.tcp.handle, true);
    watcher->stream = (uv_stream_t *)(&watcher->uv.tcp.handle);
  } else {
#ifndef MSWIN
    char absolute[MAXPATHL];
    if (!bound_path && addr[0] != '/') {
      if (vim_FullName(addr, absolute, sizeof(absolute), true) == FAIL) {
        return UV_ENOENT;
      }
      bound_path = absolute;
    }
    watcher->uv.pipe.path = xstrdup(bound_path ? bound_path : addr);
    watcher->uv.pipe.id = FILE_ID_EMPTY;
#endif
    uv_pipe_init(&loop->uv, &watcher->uv.pipe.handle, 0);
    watcher->stream = (uv_stream_t *)(&watcher->uv.pipe.handle);
  }

  watcher->stream->data = watcher;
  watcher->cb = NULL;
  watcher->close_cb = NULL;
  watcher->events = NULL;
  watcher->data = NULL;

  return 0;
}

/// Callback after closing a Stream initialized by socket_connect().
static void connect_close_cb(Stream *stream, void *data)
{
  bool *closed = data;
  *closed = true;
}

/// Checks if a socket is alive by attempting to connect to it.
/// @param loop Event loop
/// @param is_tcp Whether `addr` is a TCP "host:port", else a pipe.
/// @param addr Socket address to probe
/// @param[out] error Reason, if not alive.
/// @return true if socket is alive (connection succeeded), false otherwise
bool socket_alive(Loop *loop, bool is_tcp, const char *addr, const char **error)
{
  RStream stream = { 0 };

  // Try to connect with a 500ms timeout (fast failure for dead sockets)
  bool connected = socket_connect(loop, &stream, is_tcp, addr, 500, error);
  if (!connected) {
    return false;
  }

  // Connection succeeded - socket is alive. Close the probe connection properly.
  bool closed = false;
  stream.s.internal_close_cb = connect_close_cb;
  stream.s.internal_data = &closed;
  stream_may_close(&stream.s);
  LOOP_PROCESS_EVENTS_UNTIL(&main_loop, NULL, -1, closed);

  return true;
}

#ifndef MSWIN
static bool socket_file_matches(const char *path, FileID id)
{
  FileInfo info;
  return os_fileinfo_link(path, &info) && S_ISSOCK(info.stat.st_mode)
         && info.stat.st_dev == id.device_id && info.stat.st_ino == id.inode;
}

static int bind_unix_socket(int fd, const char *path)
{
  struct sockaddr_un addr = { .sun_family = AF_UNIX };
  size_t len = strlen(path);
  if (len > sizeof(addr.sun_path)) {
    return UV_EINVAL;
  }
  memcpy(addr.sun_path, path, len);
  return bind(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0 ? 0
                                                               : os_translate_sys_error(errno);
}

static int bind_unix_socket_at_path(int fd, const char *path)
{
  if (strlen(path) <= sizeof(((struct sockaddr_un *)0)->sun_path)) {
    return bind_unix_socket(fd, path);
  }

  // A socket originally bound by a short relative name can have a longer absolute
  // path than sockaddr_un allows. Bind from its directory without processing events.
  const char *tail = path_tail(path);
  char *dir = xmemdupz(path, (size_t)(tail - path));
  int cwd = os_open(".", O_RDONLY | O_DIRECTORY, 0);
  int result = cwd;
  if (cwd >= 0) {
    if (chdir(dir) == 0) {
      result = bind_unix_socket(fd, tail);
      if (fchdir(cwd) != 0) {
        preserve_exit(_("Failed to restore working directory after binding server socket"));
      }
    } else {
      result = os_translate_sys_error(errno);
    }
    os_close(cwd);
  }
  xfree(dir);
  return result;
}

static int socket_watcher_bind_unix(SocketWatcher *watcher, bool handoff)
{
  const char *path = watcher->uv.pipe.path;
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) {
    return os_translate_sys_error(errno);
  }
  if (os_set_cloexec(fd) != 0) {
    int result = os_translate_sys_error(errno);
    os_close(fd);
    return result;
  }

  int result = handoff ? bind_unix_socket_at_path(fd, path)
                       : bind_unix_socket(fd, watcher->addr);
  FileInfo info;
  if (!handoff && (result == UV_EACCES || result == UV_EADDRINUSE)
      && os_fileinfo_link(path, &info) && S_ISSOCK(info.stat.st_mode)) {
    Loop *loop = watcher->stream->loop->data;
    const char *error = NULL;
    FileID id;
    os_fileinfo_id(&info, &id);
    if (socket_alive(loop, false, watcher->addr, &error)) {
      ELOG("Socket already in use by another Nvim instance: %s", watcher->addr);
    } else if (socket_file_matches(path, id)) {
      ILOG("Removing stale socket: %s", path);
      if (os_remove(path) == 0) {
        result = bind_unix_socket_at_path(fd, path);
      }
    }
  }

  if (result == 0) {
    if (os_fileinfo_link(path, &info) && S_ISSOCK(info.stat.st_mode)) {
      os_fileinfo_id(&info, &watcher->uv.pipe.id);
    }
    // Use uv_pipe_open so libuv does not unlink a replacement file on close.
    result = uv_pipe_open(&watcher->uv.pipe.handle, fd);
  }
  if (result != 0) {
    os_close(fd);
  }
  return result;
}
#endif

int socket_watcher_start(SocketWatcher *watcher, int backlog, socket_cb cb, bool handoff)
  FUNC_ATTR_NONNULL_ALL
{
  watcher->cb = cb;
  int result = UV_EINVAL;

  if (watcher->stream->type == UV_TCP) {
    struct addrinfo *ai = watcher->uv.tcp.addrinfo;

    for (; ai; ai = ai->ai_next) {
      result = uv_tcp_bind(&watcher->uv.tcp.handle, ai->ai_addr, 0);
      if (result != 0) {
        continue;
      }
      result = uv_listen(watcher->stream, backlog, connection_cb);
      if (result == 0) {
        struct sockaddr_storage sas;

        // When the endpoint in socket_watcher_init() didn't specify a port
        // number, a free random port number will be assigned. sin_port will
        // contain 0 in this case, unless uv_tcp_getsockname() is used first.
        uv_tcp_getsockname(&watcher->uv.tcp.handle, (struct sockaddr *)&sas,
                           &(int){ sizeof(sas) });
        uint16_t port = (sas.ss_family == AF_INET) ? ((struct sockaddr_in *)(&sas))->sin_port
                                                   : ((struct sockaddr_in6 *)(&sas))->sin6_port;
        // v:servername uses the string from watcher->addr
        size_t len = (size_t)(strrchr(watcher->addr, ':') - watcher->addr);
        snprintf(watcher->addr + len, sizeof(watcher->addr) - len, ":%" PRIu16,
                 ntohs(port));
        break;
      }
    }
    uv_freeaddrinfo(watcher->uv.tcp.addrinfo);
  } else {
#ifdef MSWIN
    result = uv_pipe_bind2(&watcher->uv.pipe.handle, watcher->addr, strlen(watcher->addr),
                           UV_PIPE_NO_TRUNCATE);
#else
    result = socket_watcher_bind_unix(watcher, handoff);
#endif
    if (result == 0) {
      result = uv_listen(watcher->stream, backlog, connection_cb);
    }
  }

  assert(result <= 0);  // libuv should return negative error code or zero.
  return result;
}

int socket_watcher_accept(SocketWatcher *watcher, RStream *stream)
  FUNC_ATTR_NONNULL_ARG(1) FUNC_ATTR_NONNULL_ARG(2)
{
  uv_stream_t *client;

  if (watcher->stream->type == UV_TCP) {
    client = (uv_stream_t *)(&stream->s.uv.tcp);
    uv_tcp_init(watcher->uv.tcp.handle.loop, (uv_tcp_t *)client);
    uv_tcp_nodelay((uv_tcp_t *)client, true);
  } else {
    client = (uv_stream_t *)&stream->s.uv.pipe;
    uv_pipe_init(watcher->uv.pipe.handle.loop, (uv_pipe_t *)client, 0);
  }

  int result = uv_accept(watcher->stream, client);

  if (result) {
    uv_close((uv_handle_t *)client, NULL);
    return result;
  }

  stream_init(NULL, &stream->s, -1, client);
  return 0;
}

void socket_watcher_close(SocketWatcher *watcher, socket_close_cb cb)
  FUNC_ATTR_NONNULL_ARG(1)
{
#ifndef MSWIN
  if (watcher->stream->type == UV_NAMED_PIPE) {
    const char *path = watcher->uv.pipe.path;
    if (watcher->uv.pipe.id.inode && socket_file_matches(path, watcher->uv.pipe.id)) {
      os_remove(path);
    }
    xfree(watcher->uv.pipe.path);
  }
#endif
  watcher->close_cb = cb;
  uv_close((uv_handle_t *)watcher->stream, close_cb);
}

static void connection_event(void **argv)
{
  SocketWatcher *watcher = argv[0];
  int status = (int)(uintptr_t)(argv[1]);
  watcher->cb(watcher, status, watcher->data);
}

static void connection_cb(uv_stream_t *handle, int status)
{
  SocketWatcher *watcher = handle->data;
  CREATE_EVENT(watcher->events, connection_event, watcher, (void *)(uintptr_t)status);
}

static void close_cb(uv_handle_t *handle)
{
  SocketWatcher *watcher = handle->data;
  if (watcher->close_cb) {
    watcher->close_cb(watcher, watcher->data);
  }
}

static void connect_cb(uv_connect_t *req, int status)
{
  int *ret_status = req->data;
  *ret_status = status;
  uv_handle_t *handle = (uv_handle_t *)req->handle;
  if (status != 0) {
    stream_may_close(handle->data);
  }
}

bool socket_connect(Loop *loop, RStream *stream, bool is_tcp, const char *address, int timeout,
                    const char **error)
{
  bool success = false;
  bool closed;
  int status;
  uv_connect_t req;
  req.data = &status;
  uv_stream_t *uv_stream;

  uv_tcp_t *tcp = &stream->s.uv.tcp;
  uv_getaddrinfo_t addr_req;
  addr_req.addrinfo = NULL;
  const struct addrinfo *addrinfo = NULL;
  char *addr = NULL;
  if (is_tcp) {
    addr = xstrdup(address);
    char *host_end = strrchr(addr, ':');
    if (!host_end) {
      *error = _("tcp address must be host:port");
      goto cleanup;
    }
    *host_end = NUL;

    const struct addrinfo hints = { .ai_family = AF_UNSPEC,
                                    .ai_socktype = SOCK_STREAM,
                                    .ai_flags = AI_NUMERICSERV };
    int retval = uv_getaddrinfo(&loop->uv, &addr_req, NULL,
                                addr, host_end + 1, &hints);
    if (retval != 0) {
      *error = _("failed to lookup host or port");
      goto cleanup;
    }
    addrinfo = addr_req.addrinfo;

tcp_retry:
    uv_tcp_init(&loop->uv, tcp);
    uv_tcp_nodelay(tcp, true);
    uv_tcp_connect(&req,  tcp, addrinfo->ai_addr, connect_cb);
    uv_stream = (uv_stream_t *)tcp;
  } else {
    uv_pipe_t *pipe = &stream->s.uv.pipe;
    uv_pipe_init(&loop->uv, pipe, 0);
    uv_pipe_connect(&req,  pipe, address, connect_cb);
    uv_stream = (uv_stream_t *)pipe;
  }
  stream_init(NULL, &stream->s, -1, uv_stream);
  stream->s.internal_close_cb = connect_close_cb;
  stream->s.internal_data = &closed;
  closed = false;
  status = 1;
  LOOP_PROCESS_EVENTS_UNTIL(&main_loop, NULL, timeout, status != 1);
  if (status == 0) {
    success = true;
  } else {
    stream_may_close(&stream->s);
    // Wait for the close callback to arrive before retrying or returning, otherwise
    // it may lead to a hang or stack-use-after-return.
    LOOP_PROCESS_EVENTS_UNTIL(&main_loop, NULL, -1, closed);

    if (is_tcp && addrinfo->ai_next) {
      addrinfo = addrinfo->ai_next;
      goto tcp_retry;
    } else {
      *error = _("connection refused");
    }
  }

cleanup:
  stream->s.internal_close_cb = NULL;
  stream->s.internal_data = NULL;
  xfree(addr);
  uv_freeaddrinfo(addr_req.addrinfo);
  return success;
}
