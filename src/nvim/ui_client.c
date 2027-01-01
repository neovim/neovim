/// Nvim's own UI client (the "builtin TUI"), which attaches to a child or remote Nvim server.

#include <assert.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#include "nvim/api/keysets_defs.h"
#include "nvim/api/private/defs.h"
#include "nvim/api/private/helpers.h"
#include "nvim/channel.h"
#include "nvim/channel_defs.h"
#include "nvim/eval/typval_defs.h"
#include "nvim/event/multiqueue.h"
#include "nvim/event/socket.h"
#include "nvim/globals.h"
#include "nvim/highlight.h"
#include "nvim/highlight_defs.h"
#include "nvim/log.h"
#include "nvim/main.h"
#include "nvim/memory.h"
#include "nvim/memory_defs.h"
#include "nvim/msgpack_rpc/channel.h"
#include "nvim/msgpack_rpc/channel_defs.h"
#include "nvim/os/os.h"
#include "nvim/profile.h"
#include "nvim/strings.h"
#include "nvim/tui/tui.h"
#include "nvim/tui/tui_defs.h"
#include "nvim/ui.h"
#include "nvim/ui_client.h"
#include "nvim/ui_defs.h"
#include "nvim/window.h"

#ifdef MSWIN
# include "nvim/os/os_win_console.h"
#endif

static TUIData *tui = NULL;
static int tui_width = 0;
static int tui_height = 0;
static char *tui_term = "";
static bool tui_rgb = false;
static char exit_msg[IOSIZE];  /// Message printed after TUI stops (e.g. detach or fatal error).

/// When a "restart" ui-event is received, its arguments are saved here when
/// waiting for the server to exit.
static Array restart_args = ARRAY_DICT_INIT;
static bool restart_pending = false;

// A server might indicate in advance how a new server should be restarted
// in cases it crashes due to an unexpected error.
static Array restart_args_after_crash_exit = ARRAY_DICT_INIT;

// uncrustify:off
#include "ui_client.c.generated.h"
#include "ui_events_client.generated.h"
// uncrustify:on

uint64_t ui_client_start_server(const char *exepath, size_t argc, char **argv)
{
  char **args = xmalloc((2 + argc) * sizeof(char *));
  int args_idx = 0;
  args[args_idx++] = xstrdup(argv[0]);
  args[args_idx++] = xstrdup("--embed");
  for (size_t i = 1; i < argc; i++) {
    args[args_idx++] = xstrdup(argv[i]);
  }
  args[args_idx++] = NULL;

  CallbackReader on_err = CALLBACK_READER_INIT;
  on_err.fwd_err = true;

  bool detach = true;
  varnumber_T exit_status;
  Channel *channel = channel_job_start(args, exepath,
                                       CALLBACK_READER_INIT, on_err, CALLBACK_NONE,
                                       false, true, true, detach, kChannelStdinPipe,
                                       NULL, 0, 0, NULL, &exit_status);
  if (!channel) {
    return 0;
  }
  channel->trust = false;  // Security.

  // If stdin is not a pty, it is forwarded to the client.
  // Replace stdin in the TUI process with the tty fd.
  if (ui_client_forward_stdin) {
    close(0);
#ifdef MSWIN
    os_open_conin_fd();
#else
    dup(stderr_isatty ? STDERR_FILENO : STDOUT_FILENO);
#endif
  }

  return channel->id;
}

/// Attaches this client to the UI channel, and sets its client info.
void ui_client_attach(int width, int height, char *term, bool rgb)
{
  //
  // nvim_ui_attach
  //
  MAXSIZE_TEMP_ARRAY(args, 3);
  ADD_C(args, INTEGER_OBJ(width));
  ADD_C(args, INTEGER_OBJ(height));
  MAXSIZE_TEMP_DICT(opts, 9);
  PUT_C(opts, "rgb", BOOLEAN_OBJ(rgb));
  PUT_C(opts, "ext_linegrid", BOOLEAN_OBJ(true));
  PUT_C(opts, "ext_termcolors", BOOLEAN_OBJ(true));
  if (term) {
    PUT_C(opts, "term_name", CSTR_AS_OBJ(term));
  }
  PUT_C(opts, "term_colors", INTEGER_OBJ(t_colors));
  PUT_C(opts, "stdin_tty", BOOLEAN_OBJ(stdin_isatty));
  PUT_C(opts, "stdout_tty", BOOLEAN_OBJ(stdout_isatty));
  if (ui_client_forward_stdin) {
    PUT_C(opts, "stdin_fd", INTEGER_OBJ(UI_CLIENT_STDIN_FD));
    ui_client_forward_stdin = false;  // stdin shouldn't be forwarded again #22292
  }
  ADD_C(args, DICT_OBJ(opts));

  rpc_send_event(ui_client_channel_id, "nvim_ui_attach", args);
  ui_client_attached = true;

  TIME_MSG("nvim_ui_attach");

  //
  // nvim_set_client_info
  //
  MAXSIZE_TEMP_ARRAY(args2, 5);
  ADD_C(args2, CSTR_AS_OBJ("nvim-tui"));            // name
  Object m = api_metadata();
  Dict version = { 0 };
  assert(m.data.dict.size > 0);
  for (size_t i = 0; i < m.data.dict.size; i++) {
    if (strequal(m.data.dict.items[i].key.data, "version")) {
      version = m.data.dict.items[i].value.data.dict;
      break;
    } else if (i + 1 == m.data.dict.size) {
      abort();
    }
  }
  ADD_C(args2, DICT_OBJ(version));                  // version
  ADD_C(args2, CSTR_AS_OBJ("ui"));                  // type
  // We don't send api_metadata.functions as the "methods" because:
  // 1. it consumes memory.
  // 2. it is unlikely to be useful, since the peer can just call `nvim_get_api`.
  // 3. nvim_set_client_info expects a dict instead of an array.
  ADD_C(args2, ARRAY_OBJ((Array)ARRAY_DICT_INIT));  // methods
  MAXSIZE_TEMP_DICT(info, 9);                       // attributes
  PUT_C(info, "website", CSTR_AS_OBJ("https://neovim.io"));
  PUT_C(info, "license", CSTR_AS_OBJ("Apache 2"));
  PUT_C(info, "pid", INTEGER_OBJ(os_get_pid()));
  ADD_C(args2, DICT_OBJ(info));               // attributes
  rpc_send_event(ui_client_channel_id, "nvim_set_client_info", args2);

  TIME_MSG("nvim_set_client_info");
}

void ui_client_detach(void)
{
  rpc_send_event(ui_client_channel_id, "nvim_ui_detach", (Array)ARRAY_DICT_INIT);
  ui_client_attached = false;
}

/// Delegates :suspend to the server, which will then send the "suspend" UI event.
void ui_client_suspend(void)
{
  if (!ui_client_attached) {
    return;  // Not started, or already suspending.
  }
  MAXSIZE_TEMP_ARRAY(args, 1);
  ADD_C(args, STATIC_CSTR_AS_OBJ("suspend"));
  rpc_send_event(ui_client_channel_id, "nvim_command", args);
}

/// Sets `addr` (nvim_chan_set) on the server: the address this client connected to, e.g. a tunnel
/// to the server. :restart sends it back, so the UI reconnects through it.
static void set_chan_addr(const char *addr)
{
  MAXSIZE_TEMP_DICT(config, 1);
  PUT_C(config, "addr", CSTR_AS_OBJ(addr));
  MAXSIZE_TEMP_ARRAY(args, 2);
  ADD_C(args, INTEGER_OBJ(0));
  ADD_C(args, DICT_OBJ(config));
  rpc_send_event(ui_client_channel_id, "nvim_chan_set", args);
}

/// @param server_addr Address of the server (`--server`), or NULL if the client started it (stdio).
void ui_client_run(const char *server_addr)
  FUNC_ATTR_NORETURN
{
  if (server_addr) {
    set_chan_addr(server_addr);
  }
  tui_start(&tui, &tui_width, &tui_height, &tui_term, &tui_rgb);
  ui_client_attach(tui_width, tui_height, tui_term, tui_rgb);

  // TODO(justinmk): this is for log_spec. Can remove this after nvim_log #7062 is merged.
  if (os_env_exists(ENV_TEST_LOG, true)) {
    ELOG("test log message");
  }

  time_finish();

  // os_exit() will be invoked when the client channel detaches
  while (true) {
    // Need to process main_loop.events,
    // otherwise channels closed due to server restart are never freed.
    LOOP_PROCESS_EVENTS(&main_loop, main_loop.events, -1);
  }
}

/// Stops the TUI and prints `exit_msg` (if any).
///
/// @param status  Server exit code, or 0.
/// @return Exit code: `status` if nonzero, else the "error_exit" status.
int ui_client_stop(int status)
{
  ui_client_attached = false;
  if (!tui_is_stopped(tui)) {
    // Nonzero `status` not announced by "error_exit" (`:1cquit`) is likely a server crash.
    // Stay on the alternate screen, so its stderr remains visible. #21608
    tui_stop(tui, status != 0 && status != MAX(ui_client_error_exit, 0));
  }
  if (*exit_msg) {
    fprintf(stderr, "%s\n", exit_msg);
    exit_msg[0] = NUL;
  }
  return status ? status : MAX(ui_client_error_exit, 0);
}

void ui_client_set_size(int width, int height)
{
  // The currently known size will be sent when attaching
  if (ui_client_attached) {
    MAXSIZE_TEMP_ARRAY(args, 2);
    ADD_C(args, INTEGER_OBJ((int)width));
    ADD_C(args, INTEGER_OBJ((int)height));
    rpc_send_event(ui_client_channel_id, "nvim_ui_try_resize", args);
  }
  tui_width = width;
  tui_height = height;
}

/// Validates the args of UI event `name`. `kObjectTypeNil` accepts any type.
static bool ui_client_check_args(const char *name, Array args, const ObjectType *types,
                                 size_t ntypes)
{
  if (args.size < ntypes) {
    ELOG("Invalid UI event: '%s' expected %zu args, got %zu", name, ntypes, args.size);
    return false;
  }
  for (size_t i = 0; i < ntypes; i++) {
    if (types[i] != kObjectTypeNil && args.items[i].type != types[i]) {
      ELOG("Invalid UI event: '%s' arg %zu: expected %s, got %s", name, i + 1,
           api_typename(types[i]), api_typename(args.items[i].type));
      return false;
    }
  }
  return true;
}

UIClientHandler ui_client_get_redraw_handler(const char *name, size_t name_len, Error *error)
{
  int hash = ui_client_handler_hash(name, name_len);
  if (hash < 0) {
    return (UIClientHandler){ NULL, NULL };
  }
  return event_handlers[hash];
}

/// Placeholder for _sync_ requests with 'redraw' method name
///
/// async 'redraw' events, which are expected when nvim acts as a ui client.
/// get handled in msgpack_rpc/unpacker.c and directly dispatched to handlers
/// of specific ui events, like ui_client_event_grid_resize and so on.
Object handle_ui_client_redraw(uint64_t channel_id, Array args, Arena *arena, Error *error)
{
  api_set_error(error, kErrorTypeValidation, "'redraw' cannot be sent as a request");
  return NIL;
}

static HlAttrs ui_client_dict2hlattrs(Dict d, bool rgb)
{
  Error err = ERROR_INIT;
  Dict(highlight) dict = KEYDICT_INIT;
  if (!api_dict_to_keydict(&dict, DictHash(highlight), d, &err)) {
    // TODO(bfredl): log "err"
    api_clear_error(&err);
    return HLATTRS_INIT;
  }

  HlAttrs attrs = dict2hlattrs(&dict, rgb, NULL, NULL, &err);
  api_clear_error(&err);

  if (HAS_KEY(&dict, highlight, url)) {
    attrs.url = tui_add_url(tui, dict.url.data);
  }

  return attrs;
}

void ui_client_event_grid_resize(Array args)
{
  static const ObjectType types[] = { kObjectTypeInteger, kObjectTypeInteger, kObjectTypeInteger };
  if (!ui_client_check_args("grid_resize", args, types, ARRAY_SIZE(types))) {
    return;
  }

  Integer grid = args.items[0].data.integer;
  Integer width = args.items[1].data.integer;
  Integer height = args.items[2].data.integer;
  // Same limits as screen_resize(), else a misbehaving server could exhaust memory.
  if (width < MIN_COLUMNS || width > MAX_COLUMNS || height <= 0 || height > MAX_LINES) {
    ELOG("Invalid UI event: 'grid_resize' out of range");
    return;
  }
  tui_grid_resize(tui, grid, width, height);

  if (grid_line_buf_size < (size_t)width) {
    xfree(grid_line_buf_char);
    xfree(grid_line_buf_attr);
    grid_line_buf_size = (size_t)width;
    grid_line_buf_char = xmalloc(grid_line_buf_size * sizeof(schar_T));
    grid_line_buf_attr = xmalloc(grid_line_buf_size * sizeof(sattr_T));
  }
}

void ui_client_event_grid_line(Array args)
  FUNC_ATTR_NORETURN
{
  abort();  // unreachable
}

void ui_client_event_raw_line(GridLineEvent *g)
{
  int grid = g->args[0];
  int row = g->args[1];
  int startcol = g->args[2];
  Integer endcol = (Integer)startcol + g->coloff;
  Integer clearcol = endcol + g->clear_width;
  LineFlags lineflags = g->wrap ? kLineFlagWrap : 0;

  tui_raw_line(tui, grid, row, startcol, endcol, clearcol, g->cur_attr, lineflags,
               (const schar_T *)grid_line_buf_char, grid_line_buf_attr);
}

/// Handles the "screenshot" ui-event.
void ui_client_event_screenshot(Array args)
{
  static const ObjectType types[] = { kObjectTypeString };
  if (!ui_client_check_args("screenshot", args, types, ARRAY_SIZE(types))) {
    return;
  }
  StringBuilder data = KV_INITIAL_VALUE;
  tui_screenshot(tui, &data);
  MAXSIZE_TEMP_ARRAY(lua_args, 2);
  ADD_C(lua_args, args.items[0]);
  ADD_C(lua_args, STRING_OBJ(cbuf_as_string(data.items, data.size)));
  MAXSIZE_TEMP_ARRAY(exec_args, 2);
  ADD_C(exec_args, STATIC_CSTR_AS_OBJ("local path, data = ... "
                                      "local f = assert(io.open(path, 'wb')) "
                                      "f:write(data) f:close()"));
  ADD_C(exec_args, ARRAY_OBJ(lua_args));
  rpc_send_event(ui_client_channel_id, "nvim__exec_lua_fast", exec_args);
  kv_destroy(data);
}

/// Handles the "connect" ui-event.
void ui_client_event_connect(Array args)
{
  static const ObjectType types[] = { kObjectTypeString };
  if (!ui_client_check_args("connect", args, types, ARRAY_SIZE(types))) {
    return;
  }

  String s = args.items[0].data.string;
  char *server_addr = xmemdupz(s.data, s.size);
  multiqueue_put(main_loop.fast_events, channel_connect_event, server_addr,
                 (void *)(uintptr_t)ui_client_channel_id);
  // Set a dummy channel ID to prevent client exit when server detaches.
  ui_client_channel_id = UINT64_MAX;
}

static void channel_connect_event(void **argv)
{
  char *server_addr = argv[0];
  uint64_t prev_chan = (uint64_t)(uintptr_t)argv[1];

  const char *err = "";
  bool is_tcp = socket_address_tcp_host_end(server_addr) != NULL;
  CallbackReader on_data = CALLBACK_READER_INIT;
  uint64_t chan = channel_connect(is_tcp, server_addr, true, false, on_data, 500, &err);

  if (!strequal(err, "")) {
    ELOG("Cannot connect to server %.100s: %s", server_addr, err);
    ui_client_stop(0);  // Leave the alternate screen, and print the "Detached from" hint.
    fprintf(stderr, "Cannot connect to server %s: %s\n", server_addr, err);
    xfree(server_addr);
    os_exit(1);
  }

  ui_client_error_exit = -1;  // Attached to the new server instead.
  exit_msg[0] = NUL;
  clear_restart_args();  // SANITY: discard any stray "restart" from the previous server.
  ui_client_channel_id = chan;
  set_chan_addr(server_addr);
  channel_close(prev_chan, kChannelPartRpc, NULL);  // SANITY: in case server end was not closed.
  ui_client_attach(tui_width, tui_height, tui_term, tui_rgb);

  ILOG("Connected to server %.100s on channel %" PRId64, server_addr, chan);
  xfree(server_addr);
}

/// Clears saved "restart" and "_set_restart_on_crash_exit" args.
static void clear_restart_args(void)
{
  api_free_array(restart_args);
  restart_args = (Array)ARRAY_DICT_INIT;
  restart_pending = false;

  api_free_array(restart_args_after_crash_exit);
  restart_args_after_crash_exit = (Array)ARRAY_DICT_INIT;
}

/// Handles the "restart" ui-event.
void ui_client_event_restart(Array args)
{
  // NB: don't send nvim_ui_detach to server, as it may have already exited.
  // ui_client_detach();

  // Save the arguments for ui_client_attach_to_restarted_server() later.
  api_free_array(restart_args);
  restart_args = copy_array(args, NULL);
  restart_pending = true;
}

void ui_client_event__set_restart_on_crash_exit(Array args)
{
  // Save the arguments for ui_client_may_restart_server() later.
  api_free_array(restart_args_after_crash_exit);
  restart_args_after_crash_exit = copy_array(args, NULL);
}

/// Called during "restart" when the old server just exited.
void ui_client_attach_to_restarted_server(bool error_restart)
{
  Array args = restart_args;
  bool start_server = false;  // Server crashed; start one ourselves (`_set_restart_on_crash_exit`).
  if (!restart_pending) {
    if (error_restart && ui_client_error_exit == -1 && restart_args_after_crash_exit.size > 0) {
      start_server = true;
      args = restart_args_after_crash_exit;
      restart_args_after_crash_exit = (Array)ARRAY_DICT_INIT;
    } else {
      return;
    }
  } else {
    // Take ownership: channel_connect() runs the event loop, which may handle another "restart"
    // that would free these args (use-after-free).
    restart_args = (Array)ARRAY_DICT_INIT;
  }

  restart_pending = false;

  static const ObjectType types[] = { kObjectTypeString, kObjectTypeArray };
  if (!ui_client_check_args(start_server ? "_set_restart_on_crash_exit" : "restart", args, types,
                            start_server ? 2 : 1)) {  // "restart" requires only the first.
    goto cleanup;
  }

  uint64_t chan_id;
  const char *first_arg = args.items[0].data.string.data;
  if (start_server) {  // Restart after server crash.
    Array cmdargs = args.items[1].data.array;
    char **argv = xcalloc(cmdargs.size + 1, sizeof(char *));
    for (size_t i = 0; i < cmdargs.size; i++) {
      if (cmdargs.items[i].type == kObjectTypeString) {
        argv[i] = cmdargs.items[i].data.string.data;
      }
      if (argv[i] == NULL) {
        argv[i] = "";
      }
    }
    chan_id = ui_client_start_server(first_arg, cmdargs.size, argv);
    xfree(argv);
    if (chan_id == 0) {  // Exit with the crashed server's status.
      goto cleanup;
    }
  } else {  // "restart" UI event: connect to the new server.
    bool is_tcp = socket_address_tcp_host_end(first_arg) != NULL;
    const char *err = NULL;
    chan_id = channel_connect(is_tcp, first_arg, true, false, CALLBACK_READER_INIT, 500, &err);
    if (err != NULL) {
      ELOG("cannot connect to server %.100s: %s", first_arg, err);
      goto cleanup;
    }
    if (args.size > 1 && args.items[1].type == kObjectTypeDict) {
      // Restore channel properties after restart. Before attach, so `:detach!` in user config wins.
      MAXSIZE_TEMP_ARRAY(chan_args, 2);
      ADD_C(chan_args, INTEGER_OBJ(0));
      ADD_C(chan_args, args.items[1]);
      rpc_send_event(chan_id, "nvim_chan_set", chan_args);
    }
  }

  // Client-side server re-attach.
  ui_client_channel_id = chan_id;
  ui_client_error_exit = -1;  // Attached to the new server instead.
  exit_msg[0] = NUL;
  ui_client_attach(tui_width, tui_height, tui_term, tui_rgb);

  ILOG("restarted server address=%.100s id=%" PRId64, first_arg, chan_id);
cleanup:
  api_free_array(args);

  clear_restart_args();  // SANITY: discard any stray "restart" that arrived while connecting.
}

/// The UI client will exit with `status` and print `msg`.
void ui_client_set_error_exit(int status, const char *msg, ...)
  FUNC_ATTR_PRINTF(2, 3)
{
  ui_client_error_exit = status;
  va_list ap;
  va_start(ap, msg);
  vim_vsnprintf(exit_msg, sizeof(exit_msg), msg, ap);
  va_end(ap);
}

/// Handles the "error_exit" ui-event.
void ui_client_event_error_exit(Array args)
{
  static const ObjectType types[] = { kObjectTypeInteger };
  if (!ui_client_check_args("error_exit", args, types, ARRAY_SIZE(types))) {
    return;
  }
  ui_client_error_exit = (int)args.items[0].data.integer;
  exit_msg[0] = NUL;
  if (args.size > 1 && args.items[1].type == kObjectTypeString
      && args.items[1].data.string.size > 0) {
    String addr = args.items[1].data.string;
    vim_snprintf(exit_msg, sizeof(exit_msg),
                 "Detached from: %.*s\nTo reattach run :connect or nvim +\"connect <address>\"",
                 (int)addr.size, addr.data);
  }
}

#ifdef EXITFREE
void ui_client_free_all_mem(void)
{
  tui_free_all_mem(tui);
  xfree(grid_line_buf_char);
  xfree(grid_line_buf_attr);
}
#endif
