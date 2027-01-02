// Terminal UI functions. Invoked by the UI process (ui_client.c), not the server.

#include <assert.h>
#include <inttypes.h>
#include <math.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <uv.h>

#include "auto/config.h"
#include "klib/kvec.h"
#include "nvim/api/private/defs.h"
#include "nvim/api/private/helpers.h"
#include "nvim/ascii_defs.h"
#include "nvim/charset.h"
#include "nvim/cursor_shape.h"
#include "nvim/event/defs.h"
#include "nvim/event/loop.h"
#include "nvim/event/multiqueue.h"
#include "nvim/event/signal.h"
#include "nvim/event/stream.h"
#include "nvim/globals.h"
#include "nvim/grid.h"
#include "nvim/highlight_defs.h"
#include "nvim/log.h"
#include "nvim/lua/executor.h"
#include "nvim/macros_defs.h"
#include "nvim/main.h"
#include "nvim/map_defs.h"
#include "nvim/mbyte.h"
#include "nvim/memory.h"
#include "nvim/msgpack_rpc/channel.h"
#include "nvim/os/input.h"
#include "nvim/os/os.h"
#include "nvim/os/os_defs.h"
#include "nvim/os/time.h"
#include "nvim/strings.h"
#include "nvim/tui/input.h"
#include "nvim/tui/termdef_field_defs.h"
#include "nvim/tui/terminfo.h"
#include "nvim/tui/tui.h"
#include "nvim/tui/ugrid.h"
#include "nvim/types_defs.h"
#include "nvim/ui_client.h"
#include "nvim/ui_defs.h"
#include "nvim/vim_defs.h"
#include "nvim/window.h"

#ifdef MSWIN
# include "nvim/os/os_win_console.h"
#endif

// Maximum amount of time (in ms) to wait to receive a Device Attributes
// response before exiting.
#define EXIT_TIMEOUT_MS 1000

#define OUTBUF_SIZE 0xffff

#define TOO_MANY_EVENTS 1000000
#define STARTS_WITH(str, prefix) \
  (strlen(str) >= (sizeof(prefix) - 1) \
   && 0 == memcmp((str), (prefix), sizeof(prefix) - 1))
#define TMUX_WRAP(is_tmux, seq) \
  ((is_tmux) ? "\x1bPtmux;\x1b" seq "\x1b\\" : seq)
#define LINUXSET0C "\x1b[?0c"
#define LINUXSET1C "\x1b[?1c"

typedef struct {
  int top, bot, left, right;
} Rect;

struct TUIData {
  Loop *loop;
  char buf[OUTBUF_SIZE];
  char *buf_to_flush;  ///< If non-null, flush this instead of buf[].
  size_t bufpos;
  TermInput input;
  uv_loop_t write_loop;
  TerminfoEntry ti;
  char *term;  ///< value of $TERM
  union {
    uv_tty_t tty;
    uv_pipe_t pipe;
  } output_handle;
  bool out_isatty;
  SignalWatcher winch_handle;
  uv_timer_t startup_delay_timer;
  UGrid grid;
  kvec_t(Rect) invalid_regions;
  int row, col;
  int out_fd;
  int pending_resize_events;
  bool terminfo_found_in_db;
  bool can_change_scroll_region;
  bool has_left_and_right_margin_mode;
  bool has_sync_mode;
  bool can_set_lr_margin;  // smglr
  bool can_scroll;
  bool can_erase_chars;
  bool immediate_wrap_after_last_column;
  bool bce;
  bool mouse_enabled;
  bool mouse_move_enabled;
  bool mouse_focus_enabled;
  bool mouse_enabled_save;
  bool smooth_scroll_enabled;
  bool smooth_scroll_initialized;
  bool smooth_scroll_query_region;
  bool smooth_scroll_query_abs;
  int smooth_cell_height;
  int smooth_cell_width;
  bool smooth_region_defined;
  int smooth_region_id;
  int smooth_region_row;
  int smooth_region_col;
  int smooth_region_width;
  int smooth_region_height;
  bool smooth_sync_pending;

  // Keyboard/general grid_scroll animation
  bool smooth_capture;
  int smooth_capture_top;
  int smooth_capture_bot;
  int smooth_capture_left;
  int smooth_capture_right;
  int smooth_capture_rows;
  bool smooth_anim_active;
  uv_timer_t smooth_anim_timer;
  int smooth_anim_top;
  int smooth_anim_left;
  int smooth_anim_width;
  int smooth_anim_height;
  int smooth_anim_rows;
  int smooth_anim_shift;
  int64_t smooth_anim_total_px;
  int64_t smooth_anim_last_px;
  uint64_t smooth_anim_start_ms;
  int smooth_anim_duration_ms;
  bool title_enabled;
  bool sync_output;
  bool sync_output_active;
  bool busy, is_invisible, want_invisible;
  bool set_cursor_color_as_str;
  bool cursor_has_color;
  bool is_starting;
  bool resize_events_enabled;

  // Terminal modes that Nvim enabled that it must disable on exit
  struct {
    bool grapheme_clusters : 1;
    bool theme_updates : 1;
    bool resize_events : 1;
  } modes;

  StringBuilder *screenshot;  ///< Captures output instead of writing it to the terminal.
  cursorentry_T cursor_shapes[SHAPE_IDX_COUNT];
  HlAttrs clear_attrs;
  kvec_t(HlAttrs) attrs;
  int print_attr_id;
  bool default_attr;
  bool set_default_colors;
  bool can_clear_attr;
  ModeShape showing_mode;
  Integer verbose;
  struct {
    char *enable_focus_reporting;
    char *disable_focus_reporting;
    char *reset_scroll_region;
    char *enter_altfont_mode;
  } terminfo_ext;
  bool can_set_title;
  bool can_set_underline_color;
  bool can_resize_screen;
  bool stopped;
  int width;
  int height;
  bool rgb;
  bool screen_or_tmux;
  int url;  ///< Index of URL currently being printed, if any
  StringBuilder urlbuf;  ///< Re-usable buffer for writing OSC 8 control sequences
  Arena ti_arena;
};

typedef enum {
  kFlushBufPartial,
  kFlushBufFinal,
} FlushBufFinish;

static bool cursor_style_enabled = false;
#include "tui/tui.c.generated.h"

#define TERMINFO_SEQ_LIMIT 128

#define terminfo_print_num1(tui, what, num) terminfo_print_num(tui, what, num, 0, 0)
#define terminfo_print_num2(tui, what, num1, num2) terminfo_print_num(tui, what, num1, num2, 0)
#define terminfo_print_num3 terminfo_print_num

static Set(cstr_t) urls = SET_INIT;

void tui_start(TUIData **tui_p, int *width, int *height, char **term, bool *rgb)
  FUNC_ATTR_NONNULL_ALL
{
  TUIData *tui = xcalloc(1, sizeof(TUIData));
  tui->is_starting = true;
  tui->screenshot = NULL;
  tui->stopped = false;
  tui->loop = &main_loop;
  tui->url = -1;

  kv_init(tui->invalid_regions);
  kv_init(tui->urlbuf);
  signal_watcher_init(tui->loop, &tui->winch_handle, tui);
  signal_watcher_start(&tui->winch_handle, sigwinch_cb, SIGWINCH);

  // TODO(bfredl): zero hl is empty, send this explicitly?
  kv_push(tui->attrs, HLATTRS_INIT);

  tui->input.tk_ti_hook_fn = tui_tk_ti_getstr;
  ugrid_init(&tui->grid);
  tui_terminal_start(tui);

  uv_timer_init(&tui->loop->uv, &tui->startup_delay_timer);
  tui->startup_delay_timer.data = tui;
  uv_timer_start(&tui->startup_delay_timer, after_startup_cb, 100, 0);
  uv_timer_init(&tui->loop->uv, &tui->smooth_anim_timer);
  tui->smooth_anim_timer.data = tui;

  *tui_p = tui;
  loop_poll_events(&main_loop, 1);
  *width = tui->width;
  *height = tui->height;
  *term = tui->term;
  *rgb = tui->rgb;
}

/// Request the terminal's mode (DECRQM).
///
/// @see handle_modereport
static void tui_request_term_mode(TUIData *tui, TermMode mode)
  FUNC_ATTR_NONNULL_ALL
{
  // 5 bytes for \x1b[?$p, 1 byte for null terminator, 6 bytes for mode digits (more than enough)
  char buf[12];
  int len = snprintf(buf, sizeof(buf), "\x1b[?%d$p", (int)mode);
  assert((len > 0) && (len < (int)sizeof(buf)));
  out(tui, buf, (size_t)len);
}

/// Set (DECSET) or reset (DECRST) a terminal mode.
static void tui_set_term_mode(TUIData *tui, TermMode mode, bool set)
  FUNC_ATTR_NONNULL_ALL
{
  char buf[12];
  int len = snprintf(buf, sizeof(buf), "\x1b[?%d%c", (int)mode, set ? 'h' : 'l');
  assert((len > 0) && (len < (int)sizeof(buf)));
  out(tui, buf, (size_t)len);
}

/// Handle a mode report (DECRPM) from the terminal.
void tui_handle_term_mode(TUIData *tui, TermMode mode, TermModeState state)
  FUNC_ATTR_NONNULL_ALL
{
  bool is_set = false;
  switch (state) {
  case kTermModeNotRecognized:
  case kTermModePermanentlyReset:
    // TODO(bfredl): This is really ILOG but we want it in all builds.
    // add to show_verbose_terminfo() without being too racy ????
    if (!nvim_testing) {
      // Very noisy in CI, don't log during tests. #33599
      WLOG("TUI: terminal mode %d unavailable, state %d", mode, state);
    }
    // If the mode is not recognized, or if the terminal emulator does not allow it to be changed,
    // then there is nothing to do
    break;
  case kTermModePermanentlySet:
  case kTermModeSet:
    is_set = true;
    FALLTHROUGH;
  case kTermModeReset:
    // The terminal supports changing the given mode
    if (!nvim_testing) {
      // Very noisy in CI, don't log during tests. #33599
      WLOG("TUI: terminal mode %d detected, state %d", mode, state);
    }
    switch (mode) {
    case kTermModeSynchronizedOutput:
      // Ref: https://gist.github.com/christianparpart/d8a62cc1ab659194337d73e399004036
      tui->has_sync_mode = true;
      break;
    case kTermModeGraphemeClusters:
      if (!is_set) {
        tui_set_term_mode(tui, mode, true);
        tui->modes.grapheme_clusters = true;
      }
      break;
    case kTermModeThemeUpdates:
      if (!is_set) {
        tui_set_term_mode(tui, mode, true);
        tui->modes.theme_updates = true;
      }
      break;
    case kTermModeResizeEvents:
      if (!is_set) {
        tui_set_term_mode(tui, mode, true);
        tui->modes.resize_events = true;
      }

      // We track both whether the mode is enabled AND if Nvim was the one to enable it
      tui->resize_events_enabled = true;
      break;
    case kTermModeLeftAndRightMargins:
      tui->has_left_and_right_margin_mode = true;
      break;
    default:
      break;
    }
  }
}

/// Query the terminal emulator to see if it supports extended underline.
static void tui_query_extended_underline(TUIData *tui)
{
  // Try to set an undercurl using an SGR sequence, followed by a DECRQSS SGR query.
  // Reset attributes first, as other code may have set attributes.
  out(tui, S_LEN("\x1b[0m\x1b[4:3m\x1bP$qm\x1b\\"));
  tui->print_attr_id = -1;
}

void tui_enable_extended_underline(TUIData *tui)
{
  terminfo_set_if_empty(tui, kTerm_set_underline_style, "\x1b[4:%p1%dm");
  tui->can_set_underline_color = true;
}

/// Query the terminal emulator to see if it supports Kitty's keyboard protocol.
///
/// Write CSI ? u followed by a primary device attributes request (CSI c). If
/// a primary device attributes response is received without first receiving an
/// answer to the progressive enhancement query (CSI u), then the terminal does
/// not support the Kitty keyboard protocol.
///
/// See https://sw.kovidgoyal.net/kitty/keyboard-protocol/#detection-of-support-for-this-protocol
static void tui_query_kitty_keyboard(TUIData *tui)
  FUNC_ATTR_NONNULL_ALL
{
  // Set the key encoding whenever the Device Attributes (DA1) response is received.
  tui->input.callbacks.primary_device_attr = tui_set_key_encoding;
  out(tui, S_LEN("\x1b]2254;a=q\x1b\\\x1b]2254;a=q:e=s:P=0\x1b\\\x1b[16t\x1b[?u\x1b[c"));
}

static void tui_send_smooth_scroll_init(TUIData *tui)
  FUNC_ATTR_NONNULL_ALL
{
  MAXSIZE_TEMP_ARRAY(value, 2);
  ADD_C(value, INTEGER_OBJ(tui->smooth_cell_height));
  ADD_C(value, INTEGER_OBJ(tui->smooth_cell_width));
  MAXSIZE_TEMP_ARRAY(args, 2);
  ADD_C(args, STATIC_CSTR_AS_OBJ("smoothscroll_init"));
  ADD_C(args, ARRAY_OBJ(value));
  rpc_send_event(ui_client_channel_id, "nvim_ui_term_event", args);
}

void tui_maybe_enable_smooth_scroll(TUIData *tui)
  FUNC_ATTR_NONNULL_ALL
{
  if (tui->smooth_scroll_initialized || !tui->smooth_scroll_query_region
      || !tui->smooth_scroll_query_abs || tui->smooth_cell_height <= 0) {
    return;
  }
  tui->smooth_scroll_initialized = true;
  tui->smooth_scroll_enabled = true;
  tui_set_term_mode(tui, kTermModeDetailedMouse, true);
  tui_send_smooth_scroll_init(tui);
}

void tui_smooth_scroll_set_region_query(TUIData *tui)
  FUNC_ATTR_NONNULL_ALL
{
  tui->smooth_scroll_query_region = true;
  tui_maybe_enable_smooth_scroll(tui);
}

void tui_smooth_scroll_set_abs_query(TUIData *tui)
  FUNC_ATTR_NONNULL_ALL
{
  tui->smooth_scroll_query_abs = true;
  tui_maybe_enable_smooth_scroll(tui);
}

void tui_smooth_scroll_set_cell_size(TUIData *tui, int cell_height, int cell_width)
  FUNC_ATTR_NONNULL_ALL
{
  bool was_initialized = tui->smooth_scroll_initialized;
  bool changed = tui->smooth_cell_height != cell_height || tui->smooth_cell_width != cell_width;
  tui->smooth_cell_height = cell_height;
  tui->smooth_cell_width = cell_width;
  tui_maybe_enable_smooth_scroll(tui);
  if (was_initialized && changed) {
    tui_send_smooth_scroll_init(tui);
  }
}

bool tui_smooth_scroll_enabled(TUIData *tui)
  FUNC_ATTR_NONNULL_ALL
{
  return tui->smooth_scroll_enabled;
}

void tui_smooth_scroll_cancel(TUIData *tui)
  FUNC_ATTR_NONNULL_ALL
{
  if (!tui->smooth_scroll_enabled || !tui->smooth_region_defined) {
    return;
  }
  out_printf(tui, 64, "\x1b]2254;a=r:i=%d\x1b\\", tui->smooth_region_id);
  tui->smooth_region_defined = false;
  tui->smooth_sync_pending = false;
  tui->grid.row = -1;
  MAXSIZE_TEMP_ARRAY(args, 2);
  ADD_C(args, STATIC_CSTR_AS_OBJ("smoothscroll_reset"));
  ADD_C(args, ARRAY_OBJ((Array)ARRAY_DICT_INIT));
  rpc_send_event(ui_client_channel_id, "nvim_ui_term_event", args);
}

void tui__smooth_scroll(TUIData *tui, Integer action, Integer id, Integer row, Integer col,
                        Integer width, Integer height, Integer position)
{
  if (!tui->smooth_scroll_enabled) {
    return;
  }
  switch (action) {
  case kSmoothScrollRemove:
    if (tui->smooth_region_defined) {
      out_printf(tui, 64, "\x1b]2254;a=r:i=%d\x1b\\", tui->smooth_region_id);
    }
    tui->smooth_region_defined = false;
    tui->smooth_sync_pending = false;
    tui->grid.row = -1;
    break;
  case kSmoothScrollDefine:
    out_printf(tui, 128, "\x1b]2254;a=d:i=%d:x=%d:y=%d:w=%d:h=%d:k=3:p=1",
               (int)id, (int)col + 1, (int)row + 1, (int)width, (int)height);
    if (position != 0) {
      out_printf(tui, 32, ":P=%d", (int)position);
    }
    out_len(tui, "\x1b\\");
    tui->smooth_region_defined = true;
    tui->smooth_region_id = (int)id;
    tui->smooth_region_row = (int)row;
    tui->smooth_region_col = (int)col;
    tui->smooth_region_width = (int)width;
    tui->smooth_region_height = (int)height;
    tui->smooth_sync_pending = false;
    tui->grid.row = -1;
    break;
  case kSmoothScrollTo:
  case kSmoothScrollSync:
    if (tui->smooth_region_defined) {
      out_printf(tui, 64, "\x1b]2254;a=s:i=%d:P=%d\x1b\\", (int)id, (int)position);
      tui->smooth_sync_pending = (action == kSmoothScrollSync);
      tui->grid.row = -1;
    }
    break;
  case kSmoothScrollKey:
    if (tui->smooth_anim_active) {
      tui_smooth_anim_finish(tui);
    }
    {
      int r = (int)row;
      int c = (int)col;
      int h = (int)height;
      int w = (int)width;
      int rows = (int)position;
      if (tui->smooth_capture && r == tui->smooth_capture_top
          && r + h == tui->smooth_capture_bot
          && c == tui->smooth_capture_left
          && c + w == tui->smooth_capture_right) {
        tui->smooth_capture_rows += rows;
      } else {
        tui->smooth_capture = true;
        tui->smooth_capture_top = r;
        tui->smooth_capture_bot = r + h;
        tui->smooth_capture_left = c;
        tui->smooth_capture_right = c + w;
        tui->smooth_capture_rows = rows;
      }
      tui->grid.row = -1;
    }
    break;
  default:
    break;
  }
}

void tui_set_key_encoding(TUIData *tui)
  FUNC_ATTR_NONNULL_ALL
{
  switch (tui->input.key_encoding) {
  case kKeyEncodingKitty:
    // Progressive enhancement flags:
    //   0b01   (1) Disambiguate escape codes
    //   0b10   (2) Report event types
    out(tui, S_LEN("\x1b[>3u"));
    break;
  case kKeyEncodingXterm:
    out(tui, S_LEN("\x1b[>4;2m"));
    break;
  case kKeyEncodingLegacy:
    break;
  }
}

static void tui_reset_key_encoding(TUIData *tui)
  FUNC_ATTR_NONNULL_ALL
{
  switch (tui->input.key_encoding) {
  case kKeyEncodingKitty:
    out(tui, S_LEN("\x1b[<u"));
    break;
  case kKeyEncodingXterm:
    out(tui, S_LEN("\x1b[>4;0m"));
    break;
  case kKeyEncodingLegacy:
    break;
  }
}

static void tui_query_bg_color_noflush(TUIData *tui)
  FUNC_ATTR_NONNULL_ALL
{
  out(tui, S_LEN("\x1b]11;?\x07\x1b[5n"));
}

/// Write the OSC 11 + DSR sequence to the terminal emulator to query the current
/// background color, and flush the terminal.
///
/// Response will be handled by the TermResponse handler in _core/defaults.lua.
void tui_query_bg_color(TUIData *tui)
  FUNC_ATTR_NONNULL_ALL
{
  tui_query_bg_color_noflush(tui);
  flush_buf(tui, kFlushBufFinal);
}

/// Use $NVIM_TERMDEFS to apply user overrides to terminfo. This is our own homebaked "terminfo",
/// analogous to Vim's t_xx options. #37274
///
/// This also positions us to drop Unibilium entirely.
static void apply_termdefs(TUIData *tui)
{
  // We allow empty values just to provide the user with a warning
  if (!os_env_exists("NVIM_TERMDEFS", false)) {
    return;
  }

  Error lua_err = ERROR_INIT;
  Object rv = NLUA_EXEC_STATIC("return require('vim.tty')._get_termdefs()",
                               (Array)ARRAY_DICT_INIT, kRetObject, NULL, &lua_err);
  if (rv.type != kObjectTypeDict) {
    return;
  }

  init_termdef_fields();

  Arena err_arena = ARENA_EMPTY;
  Array chunks = ARRAY_DICT_INIT;
  int err_count = 0;

#define PUSH_ERR(fmt, ...) \
  do { \
    String str = arena_printf(&err_arena, fmt, __VA_ARGS__); \
    Array err = arena_array(&err_arena, 2); \
    ADD(err, STRING_OBJ(str)); \
    ADD(err, STATIC_CSTR_AS_OBJ("ErrorMsg")); \
    ADD(chunks, ARRAY_OBJ(err)); \
    err_count++; \
  } while (0)

  for (size_t i = 0; i < rv.data.dict.size; i++) {
    KeyValuePair kv = rv.data.dict.items[i];
    TermdefField *td_field = pmap_get(cstr_t)(&termdef_fields, kv.key.data);
    if (!td_field || kv.value.type != td_field->type) {
      PUSH_ERR("skipping invalid field in $NVIM_TERMDEFS: '%s'\n", kv.key.data);
      continue;
    }
    Object val = kv.value;
    char *dst = (char *)&tui->ti + td_field->offset;

    switch (val.type) {
    case kObjectTypeBoolean:
      *(bool *)dst = val.data.boolean;
      break;
    case kObjectTypeInteger:
      *(int *)dst = (int)val.data.integer;
      break;
    case kObjectTypeString:
      *(const char **)dst = arena_strdup(&tui->ti_arena,
                                         val.data.string.data);
      break;
    case kObjectTypeArray:
      if (val.data.array.size > 2) {
        PUSH_ERR(
                "skipping invalid field definition in $NVIM_TERMDEFS for %s: array should have at most two entries for unshifted and shifted key variants.\n",
                kv.key.data);
        continue;
      }
      *(const char **)dst = NULL;
      *(const char **)(dst + sizeof(char *)) = NULL;

      for (size_t key_map_idx = 0; key_map_idx < val.data.array.size;
           key_map_idx++) {
        Object key_mapping = val.data.array.items[key_map_idx];
        if (key_mapping.type != kObjectTypeString) {
          PUSH_ERR(
                  "skipping invalid field definition in $NVIM_TERMDEFS for %s[%zu]: expected type 'string'\n",
                  kv.key.data, key_map_idx);
          continue;
        }
        size_t offset = key_map_idx * sizeof(char *);
        *(const char **)(dst + offset) = arena_strdup(&tui->ti_arena, key_mapping.data.string.data);
      }
      break;
    default:
      break;
    }
  }

  if (err_count > 0) {
    MAXSIZE_TEMP_ARRAY(args, 3);
    ADD_C(args, ARRAY_OBJ(chunks));
    ADD_C(args, BOOLEAN_OBJ(true));  // history
    MAXSIZE_TEMP_DICT(opts, 1);
    PUT_C(opts, "err", BOOLEAN_OBJ(true));
    ADD_C(args, DICT_OBJ(opts));
    rpc_send_event(ui_client_channel_id, "nvim_echo", args);
  }

  arena_mem_free(arena_finish(&err_arena));
  kv_destroy(chunks);
  api_free_object(rv);
  api_clear_error(&lua_err);

#undef PUSH_ERR
}

/// Enable the alternate screen and emit other control sequences to start the TUI.
///
/// This is also called when the TUI is resumed after being suspended. We reinitialize all state
/// from terminfo just in case the controlling terminal has changed (#27177).
static void terminfo_start(TUIData *tui)
{
  tui->bufpos = 0;
  tui->default_attr = false;
  tui->can_clear_attr = false;
  tui->is_invisible = true;
  tui->want_invisible = false;
  tui->busy = false;
  tui->set_cursor_color_as_str = false;
  tui->cursor_has_color = false;
  tui->resize_events_enabled = false;
  tui->modes.grapheme_clusters = false;
  tui->modes.resize_events = false;
  tui->modes.theme_updates = false;
  tui->showing_mode = SHAPE_IDX_N;
  tui->smooth_scroll_enabled = false;
  tui->smooth_scroll_initialized = false;
  tui->smooth_scroll_query_region = false;
  tui->smooth_scroll_query_abs = false;
  tui->smooth_cell_height = 0;
  tui->smooth_cell_width = 0;
  tui->smooth_region_defined = false;
  tui->smooth_region_id = 0;
  tui->smooth_sync_pending = false;
  tui->smooth_capture = false;
  tui->smooth_anim_active = false;
  tui->terminfo_ext.enable_focus_reporting = NULL;
  tui->terminfo_ext.disable_focus_reporting = NULL;

  tui->out_fd = STDOUT_FILENO;
  tui->out_isatty = os_isatty(tui->out_fd);
  tui->input.tui_data = tui;

  tui->ti_arena = (Arena)ARENA_EMPTY;
  assert(tui->term == NULL);

  char *term = os_getenv("TERM");
#ifdef MSWIN
  const char *guessed_term = NULL;
  os_tty_guess_term(&guessed_term, tui->out_fd);
  if (term == NULL && guessed_term != NULL) {
    // TODO(bfredl): should be arena_strdup, make os_getenv ready for the BIG STAGE?
    term = xstrdup(guessed_term);
    os_setenv("TERM", guessed_term, 1);
  }
#endif

  // Set up terminfo.
  tui->terminfo_found_in_db = false;
  if (term && !os_env_exists("NVIM_TERMDEFS", false)) {
    if (terminfo_from_database(&tui->ti, term, &tui->ti_arena)) {
      tui->term = arena_strdup(&tui->ti_arena, term);
      tui->terminfo_found_in_db = true;
    }
  }

  if (!tui->terminfo_found_in_db) {
    const TerminfoEntry *new = terminfo_from_builtin(term, &tui->term);
    // we will patch it below, so make a copy
    memcpy(&tui->ti, new, sizeof tui->ti);
  }

  // None of the following work over SSH; see :help TERM .
  char *colorterm = os_getenv("COLORTERM");
  char *termprg = os_getenv("TERM_PROGRAM");
  char *vte_version_env = os_getenv("VTE_VERSION");
  char *konsolev_env = os_getenv("KONSOLE_VERSION");
  char *term_program_version_env = os_getenv("TERM_PROGRAM_VERSION");

  char *vte_version_end = vte_version_env;
  int vtev = vte_version_env ? getdigits_int(&vte_version_end, false, 0) : 0;
  bool iterm_env = termprg && strstr(termprg, "iTerm.app");
  bool nsterm = (termprg && strstr(termprg, "Apple_Terminal"))
                || terminfo_is_term_family(term, "nsterm");
  bool konsole = terminfo_is_term_family(term, "konsole")
                 || os_env_exists("KONSOLE_PROFILE_NAME", true)
                 || os_env_exists("KONSOLE_DBUS_SESSION", true);
  char *konsolev_end = konsolev_env;
  int konsolev = konsolev_env ? getdigits_int(&konsolev_end, false, 0)
                              : (konsole ? 1 : 0);
  bool wezterm = strequal(termprg, "WezTerm");
  const char *weztermv = wezterm ? term_program_version_env : NULL;
  bool screen = terminfo_is_term_family(term, "screen");
  bool tmux = terminfo_is_term_family(term, "tmux") || os_env_exists("TMUX", true);
  tui->screen_or_tmux = screen || tmux;

  // truecolor support must be checked before patching/augmenting terminfo
  tui->rgb = term_has_truecolor(tui, colorterm);

  patch_terminfo_bugs(tui, term, colorterm, vtev, konsolev, iterm_env, nsterm);
  augment_terminfo(tui, term, vtev, konsolev, weztermv, iterm_env, nsterm);
  apply_termdefs(tui);

#define TI_HAS(name) (tui->ti.defs[name] != NULL)
  tui->can_change_scroll_region = TI_HAS(kTerm_change_scroll_region);
  // note: also gated by tui->has_left_and_right_margin_mode
  tui->can_set_lr_margin = TI_HAS(kTerm_set_lr_margin);
  tui->can_scroll =
    TI_HAS(kTerm_delete_line)
    && TI_HAS(kTerm_parm_delete_line)
    && TI_HAS(kTerm_insert_line)
    && TI_HAS(kTerm_parm_insert_line);
  tui->can_erase_chars = TI_HAS(kTerm_erase_chars);
  tui->immediate_wrap_after_last_column =
    terminfo_is_term_family(term, "conemu")
    || terminfo_is_term_family(term, "cygwin")
    || terminfo_is_term_family(term, "win32con")
    || terminfo_is_term_family(term, "interix");
  tui->bce = tui->ti.back_color_erase;
  // Set 't_Co' from the result of terminfo & fix_terminfo.
  t_colors = tui->ti.max_colors;
  // Enter alternate screen, save title, and clear.
  // NOTE: Do this *before* changing terminal settings. #6433
  terminfo_out(tui, kTerm_enter_ca_mode);
  terminfo_out(tui, kTerm_keypad_xmit);
  terminfo_out(tui, kTerm_clear_screen);

  /// Terminals usually ignore unrecognized private modes, and there is no
  /// known ambiguity with these. So we just set them unconditionally.
  // Enable bracketed paste
  tui_set_term_mode(tui, kTermModeBracketedPaste, true);

  tui->has_left_and_right_margin_mode = false;
  tui->has_sync_mode = false;

  // Query support for private DEC modes that Nvim can take advantage of.
  // Some terminals (such as Terminal.app) do not support DECRQM, so skip the query.
  if (!nsterm) {
    tui_request_term_mode(tui, kTermModeLeftAndRightMargins);
    tui_request_term_mode(tui, kTermModeSynchronizedOutput);
    tui_request_term_mode(tui, kTermModeGraphemeClusters);
    tui_request_term_mode(tui, kTermModeThemeUpdates);
    tui_request_term_mode(tui, kTermModeResizeEvents);
  }

  // Don't use DECRQSS in screen or tmux, as they behave strangely when receiving it.
  // Terminal.app also doesn't support DECRQSS.
  if (!TI_HAS(kTerm_set_underline_style) && !(screen || tmux || nsterm)) {
    // Query the terminal to see if it supports extended underline.
    tui_query_extended_underline(tui);
  }

  // Query the terminal to see if it supports Kitty's keyboard protocol
  tui_query_kitty_keyboard(tui);

  // Query the terminal's background color. We normally get it via continuous reporting (set via
  // `kTermModeThemeUpdates` above), but if we were backgrounded while the light/dark mode changed,
  // we won't have received the report, so we also query it on resume.
  tui_query_bg_color_noflush(tui);

  int ret;
  uv_loop_init(&tui->write_loop);
  if (tui->out_isatty) {
    ret = uv_tty_init(&tui->write_loop, &tui->output_handle.tty, tui->out_fd, 0);
    if (ret) {
      ELOG("uv_tty_init failed: %s", uv_strerror(ret));
    }
#ifndef MSWIN
    int retry_count = 10;
    // A signal may cause uv_tty_set_mode() to fail (e.g., SIGCONT). Retry a
    // few times. #12322
    while ((ret = uv_tty_set_mode(&tui->output_handle.tty, UV_TTY_MODE_IO)) == UV_EINTR
           && retry_count > 0) {
      retry_count--;
    }
    if (ret) {
      ELOG("uv_tty_set_mode failed: %s", uv_strerror(ret));
    }
#endif
  } else {
    ret = uv_pipe_init(&tui->write_loop, &tui->output_handle.pipe, 0);
    if (ret) {
      ELOG("uv_pipe_init failed: %s", uv_strerror(ret));
    }
    ret = uv_pipe_open(&tui->output_handle.pipe, tui->out_fd);
    if (ret) {
      ELOG("uv_pipe_open failed: %s", uv_strerror(ret));
    }
  }
  flush_buf(tui, kFlushBufFinal);

  xfree(term);
  xfree(colorterm);
  xfree(termprg);
  xfree(vte_version_env);
  xfree(konsolev_env);
  xfree(term_program_version_env);
#undef TI_HAS
}

/// Disable various terminal modes and other features.
static void terminfo_disable(TUIData *tui)
{
  // Disable theme update notifications. We do this first to avoid getting any
  // more notifications after we reset the cursor and any color palette changes.
  if (tui->modes.theme_updates) {
    tui_set_term_mode(tui, kTermModeThemeUpdates, false);
  }

  // Destroy output stuff
  tui_mode_change(tui, NULL_STRING, SHAPE_IDX_N);
  uv_timer_stop(&tui->smooth_anim_timer);
  tui->smooth_anim_active = false;
  tui->smooth_capture = false;
  if (tui->smooth_scroll_enabled) {
    out(tui, S_LEN("\x1b]2254;a=r\x1b\\"));
    tui_set_term_mode(tui, kTermModeDetailedMouse, false);
    tui->smooth_region_defined = false;
    tui->smooth_sync_pending = false;
    tui->smooth_scroll_enabled = false;
  }
  tui_mouse_off(tui);
  terminfo_out(tui, kTerm_exit_attribute_mode);
  // Reset cursor to normal before exiting alternate screen.
  terminfo_out(tui, kTerm_cursor_normal);
  terminfo_out(tui, kTerm_reset_cursor_style);
  terminfo_out(tui, kTerm_keypad_local);

  // Reset the key encoding
  tui_reset_key_encoding(tui);

  // Disable terminal modes that we enabled
  if (tui->modes.resize_events) {
    tui_set_term_mode(tui, kTermModeResizeEvents, false);
  }

  if (tui->modes.grapheme_clusters) {
    tui_set_term_mode(tui, kTermModeGraphemeClusters, false);
  }

  // May restore old title before exiting alternate screen.
  tui_set_title(tui, NULL_STRING);
  if (tui->cursor_has_color) {
    terminfo_out(tui, kTerm_reset_cursor_color);
  }
  // Disable bracketed paste
  tui_set_term_mode(tui, kTermModeBracketedPaste, false);
  // Disable focus reporting
  out_len(tui, tui->terminfo_ext.disable_focus_reporting);

  // Send a DA1 request. When the terminal responds we know that it has
  // processed all of our requests and won't be emitting anymore sequences.
  out(tui, S_LEN("\x1b[c"));

  // Immediately flush the buffer and wait for the DA1 response.
  flush_buf(tui, kFlushBufFinal);
}

/// Disable the alternate screen and prepare for the TUI to close.
static void terminfo_stop(TUIData *tui, bool keep_altscreen)
{
  if (!keep_altscreen) {
    // Position the cursor on the last screen line, below all the text
    cursor_goto(tui, tui->height - 1, 0);
    // Exit alternate screen.
    terminfo_out(tui, kTerm_exit_ca_mode);
  }

  flush_buf(tui, kFlushBufFinal);
  uv_tty_reset_mode();
  uv_close((uv_handle_t *)&tui->output_handle, NULL);
  uv_run(&tui->write_loop, UV_RUN_DEFAULT);
  if (uv_loop_close(&tui->write_loop)) {
    abort();
  }
  arena_mem_free(arena_finish(&tui->ti_arena));
  // Avoid using freed memory.
  memset(&tui->ti, 0, sizeof(tui->ti));
  tui->term = NULL;
}

static void tui_terminal_start(TUIData *tui)
{
  tui->print_attr_id = -1;
  terminfo_start(tui);
  if (tui->input.loop == NULL) {
    tinput_init(&tui->input, &main_loop, &tui->ti);
  }
  tui_guess_size(tui);
  tinput_start(&tui->input);
}

static void after_startup_cb(uv_timer_t *handle)
{
  TUIData *tui = handle->data;
  tui_terminal_after_startup(tui);
}

static void tui_terminal_after_startup(TUIData *tui)
  FUNC_ATTR_NONNULL_ALL
{
  // Emit this after Nvim startup, not during.  This works around a tmux
  // 2.3 bug(?) which caused slow drawing during startup.  #7649
  out_len(tui, tui->terminfo_ext.enable_focus_reporting);
  flush_buf(tui, kFlushBufFinal);
}

void tui_stop(TUIData *tui, bool keep_altscreen)
  FUNC_ATTR_NONNULL_ALL
{
  if (uv_is_closing((uv_handle_t *)&tui->output_handle)) {
    // Race between SIGCONT (tui.c) and SIGHUP (os/signal.c)? #8075
    ELOG("TUI already stopped (race?)");
    tui->stopped = true;
    return;
  }

  tui->input.callbacks.primary_device_attr = tui_stop_cb;
  terminfo_disable(tui);

  // Wait until DA1 response is received, or stdin is closed (#35744).
  uint64_t wait_start = os_hrtime();
  LOOP_PROCESS_EVENTS_UNTIL(tui->loop, tui->loop->events, EXIT_TIMEOUT_MS,
                            tui->stopped || tui->input.read_stream.did_eof);
  if (!tui->stopped && (os_hrtime() - wait_start) / 1000000 >= EXIT_TIMEOUT_MS) {
    WLOG("TUI: timed out waiting for DA1 response");
  }
  tui->stopped = true;
  uv_timer_stop(&tui->smooth_anim_timer);
  uv_close((uv_handle_t *)&tui->smooth_anim_timer, NULL);

  tui_terminal_stop(tui, keep_altscreen);
  stream_set_blocking(tui->input.in_fd, true);   // normalize stream (#2598)
  tinput_destroy(&tui->input);
  signal_watcher_stop(&tui->winch_handle);
  signal_watcher_close(&tui->winch_handle, NULL);
  uv_close((uv_handle_t *)&tui->startup_delay_timer, NULL);
}

/// Callback function called when the response to the Device Attributes (DA1)
/// request is sent during shutdown.
static void tui_stop_cb(TUIData *tui)
  FUNC_ATTR_NONNULL_ALL
{
  tui->stopped = true;
}

/// Stop the terminal but allow it to restart later (like after suspend)
///
/// This is called after we receive the response to the DA1 request sent from
/// terminfo_disable.
static void tui_terminal_stop(TUIData *tui, bool keep_altscreen)
  FUNC_ATTR_NONNULL_ALL
{
  tinput_stop(&tui->input);
  terminfo_stop(tui, keep_altscreen);
}

/// Returns true if UI `ui` is stopped.
bool tui_is_stopped(TUIData *tui)
{
  return tui->stopped;
}

#ifdef EXITFREE
void tui_free_all_mem(TUIData *tui)
{
  ugrid_free(&tui->grid);
  kv_destroy(tui->invalid_regions);

  const char *url;
  set_foreach(&urls, url, {
    xfree((void *)url);
  });
  set_destroy(cstr_t, &urls);

  kv_destroy(tui->attrs);
  kv_destroy(tui->urlbuf);
  xfree(tui);
}
#endif

static void sigwinch_cb(SignalWatcher *watcher, int signum, void *cbdata)
{
  TUIData *tui = cbdata;
  if (tui_is_stopped(tui) || tui->resize_events_enabled) {
    return;
  }

  tui_guess_size(tui);
}

/// Gets the attributes of highlight `id`, or the default attributes if the server didn't define it.
static HlAttrs get_attrs(TUIData *tui, int id)
{
  if (id < 0 || (size_t)id >= kv_size(tui->attrs)) {
    return HLATTRS_INIT;
  }
  return kv_A(tui->attrs, (size_t)id);
}

static bool attrs_differ(TUIData *tui, int id1, int id2, bool rgb)
{
  if (id1 == id2) {
    return false;
  } else if (id1 < 0 || id2 < 0) {
    return true;
  }
  HlAttrs a1 = get_attrs(tui, id1);
  HlAttrs a2 = get_attrs(tui, id2);

  if (a1.url != a2.url) {
    return true;
  }

  if (rgb) {
    return a1.rgb_fg_color != a2.rgb_fg_color
           || a1.rgb_bg_color != a2.rgb_bg_color
           || a1.rgb_ae_attr != a2.rgb_ae_attr
           || a1.rgb_sp_color != a2.rgb_sp_color;
  } else {
    return a1.cterm_fg_color != a2.cterm_fg_color
           || a1.cterm_bg_color != a2.cterm_bg_color
           || a1.cterm_ae_attr != a2.cterm_ae_attr
           || (a1.cterm_ae_attr & HL_UNDERLINE_MASK
               && a1.rgb_sp_color != a2.rgb_sp_color);
  }
}

static void update_attrs(TUIData *tui, int attr_id)
{
  if (!attrs_differ(tui, attr_id, tui->print_attr_id, tui->rgb)) {
    tui->print_attr_id = attr_id;
    return;
  }
  tui->print_attr_id = attr_id;
  HlAttrs attrs = get_attrs(tui, attr_id);
  int attr = tui->rgb ? attrs.rgb_ae_attr : attrs.cterm_ae_attr;

  bool bold = attr & HL_BOLD;
  bool italic = attr & HL_ITALIC;
  bool reverse = attr & HL_INVERSE;
  bool standout = attr & HL_STANDOUT;
  bool strikethrough = attr & HL_STRIKETHROUGH;
  bool altfont = attr & HL_ALTFONT;
  bool dim = attr & HL_DIM;
  bool blink = attr & HL_BLINK;
  bool conceal = attr & HL_CONCEALED;
  bool overline = attr & HL_OVERLINE;

  bool underline;
  bool undercurl;
  bool underdouble;
  bool underdotted;
  bool underdashed;
  if (tui->ti.defs[kTerm_set_underline_style]) {
    int ul = attr & HL_UNDERLINE_MASK;
    underline = ul == HL_UNDERLINE;
    undercurl = ul == HL_UNDERCURL;
    underdouble = ul == HL_UNDERDOUBLE;
    underdashed = ul == HL_UNDERDASHED;
    underdotted = ul == HL_UNDERDOTTED;
  } else {
    underline = attr & HL_UNDERLINE_MASK;
    undercurl = false;
    underdouble = false;
    underdotted = false;
    underdashed = false;
  }

  bool has_any_underline = undercurl || underline
                           || underdouble || underdotted || underdashed;

  if (tui->ti.defs[kTerm_set_attributes] != NULL) {
    if (bold || dim || blink || reverse || underline || standout) {
      TPVAR params[9] = { 0 };
      params[0].num = standout;
      params[1].num = underline;
      params[2].num = reverse;
      params[3].num = blink;
      params[4].num = dim;
      params[5].num = bold;
      params[6].num = 0;   // blank
      params[7].num = 0;   // protect
      params[8].num = 0;   // alternate character set
      terminfo_print(tui, kTerm_set_attributes, params);
    } else if (!tui->default_attr) {
      terminfo_out(tui, kTerm_exit_attribute_mode);
    }
  } else {
    if (!tui->default_attr) {
      terminfo_out(tui, kTerm_exit_attribute_mode);
    }
    if (bold) {
      terminfo_out(tui, kTerm_enter_bold_mode);
    }
    if (underline) {
      terminfo_out(tui, kTerm_enter_underline_mode);
    }
    if (standout) {
      terminfo_out(tui, kTerm_enter_standout_mode);
    }
    if (reverse) {
      terminfo_out(tui, kTerm_enter_reverse_mode);
    }
    if (dim) {
      terminfo_out(tui, kTerm_enter_dim_mode);
    }
    if (blink) {
      terminfo_out(tui, kTerm_enter_blink_mode);
    }
  }
  if (italic) {
    terminfo_out(tui, kTerm_enter_italics_mode);
  }
  if (altfont) {
    out_len(tui, tui->terminfo_ext.enter_altfont_mode);
  }
  if (strikethrough) {
    terminfo_out(tui, kTerm_enter_strikethrough_mode);
  }
  if (conceal) {
    terminfo_out(tui, kTerm_enter_secure_mode);
  }
  if (overline) {
    out(tui, S_LEN("\x1b[53m"));
  }
  if (tui->ti.defs[kTerm_set_underline_style]) {
    if (undercurl) {
      terminfo_print_num1(tui, kTerm_set_underline_style, 3);
    }
    if (underdouble) {
      terminfo_print_num1(tui, kTerm_set_underline_style, 2);
    }
    if (underdotted) {
      terminfo_print_num1(tui, kTerm_set_underline_style, 4);
    }
    if (underdashed) {
      terminfo_print_num1(tui, kTerm_set_underline_style, 5);
    }
  }

  if (has_any_underline && tui->can_set_underline_color) {
    int color = attrs.rgb_sp_color;
    if (color != -1) {
      // Only support colon syntax. #9270
      out_printf(tui, 128, "\x1b[58:2::%d:%d:%dm",
                 (color >> 16) & 0xff,  // red
                 (color >> 8) & 0xff,   // green
                 color & 0xff);         // blue
    }
  }

  int fg, bg;
  if (tui->rgb && !(attr & HL_FG_INDEXED)) {
    fg = ((attrs.rgb_fg_color != -1)
          ? attrs.rgb_fg_color : tui->clear_attrs.rgb_fg_color);
    if (fg != -1) {
      terminfo_print_num3(tui, kTerm_set_rgb_foreground,
                          (fg >> 16) & 0xff,  // red
                          (fg >> 8) & 0xff,   // green
                          fg & 0xff);         // blue
    }
  } else {
    fg = (attrs.cterm_fg_color
          ? attrs.cterm_fg_color - 1 : (tui->clear_attrs.cterm_fg_color - 1));
    if (fg != -1) {
      terminfo_print_num1(tui, kTerm_set_a_foreground, fg);
    }
  }

  if (tui->rgb && !(attr & HL_BG_INDEXED)) {
    bg = ((attrs.rgb_bg_color != -1)
          ? attrs.rgb_bg_color : tui->clear_attrs.rgb_bg_color);
    if (bg != -1) {
      terminfo_print_num3(tui, kTerm_set_rgb_background,
                          (bg >> 16) & 0xff,  // red
                          (bg >> 8) & 0xff,   // green
                          bg & 0xff);         // blue
    }
  } else {
    bg = (attrs.cterm_bg_color
          ? attrs.cterm_bg_color - 1 : (tui->clear_attrs.cterm_bg_color - 1));
    if (bg != -1) {
      terminfo_print_num1(tui, kTerm_set_a_background, bg);
    }
  }

  if (tui->url != attrs.url) {
    if (attrs.url >= 0) {
      const char *url = urls.keys[attrs.url];
      kv_size(tui->urlbuf) = 0;

      // Add some fixed offset to the URL ID to deconflict with other
      // applications which may set their own IDs
      const uint64_t id = 0xE1EA0000U + (uint32_t)attrs.url;

      kv_printf(tui->urlbuf, "\x1b]8;id=%" PRIu64 ";%s\x1b\\", id, url);
      out(tui, tui->urlbuf.items, kv_size(tui->urlbuf));
    } else {
      out(tui, S_LEN("\x1b]8;;\x1b\\"));
    }

    tui->url = attrs.url;
  }

  tui->default_attr = fg == -1 && bg == -1
                      && !bold && !dim && !blink && !conceal && !overline && !italic
                      && !has_any_underline && !reverse && !standout && !strikethrough;

  // Non-BCE terminals can't clear with non-default background color. Some BCE
  // terminals don't support attributes either, so don't rely on it. But assume
  // italic and bold has no effect if there is no text.
  tui->can_clear_attr = !reverse && !standout && !dim && !blink && !conceal && !overline
                        && !has_any_underline && !strikethrough && (tui->bce || bg == -1);
}

static void final_column_wrap(TUIData *tui)
{
  UGrid *grid = &tui->grid;
  if (grid->row != -1 && grid->col == tui->width) {
    grid->col = 0;
    if (grid->row < MIN(tui->height, grid->height - 1)) {
      grid->row++;
    }
  }
}

/// It is undocumented, but in the majority of terminals and terminal emulators
/// printing at the right margin does not cause an automatic wrap until the
/// next character is printed, holding the cursor in place until then.
static void print_cell(TUIData *tui, char *buf, sattr_T attr)
{
  UGrid *grid = &tui->grid;
  if (!tui->immediate_wrap_after_last_column) {
    // Printing the next character finally advances the cursor.
    final_column_wrap(tui);
  }
  update_attrs(tui, attr);
  out(tui, buf, strlen(buf));
  grid->col++;
  if (tui->immediate_wrap_after_last_column) {
    // Printing at the right margin immediately advances the cursor.
    final_column_wrap(tui);
  }
}

static bool cheap_to_print(TUIData *tui, int row, int col, int next)
{
  UGrid *grid = &tui->grid;
  // Cursor may be outside the grid (see tui_grid_cursor_goto()).
  if (row < 0 || row >= grid->height || col + next > grid->width) {
    return false;
  }
  UCell *cell = grid->cells[row] + col;
  while (next) {
    next--;
    if (attrs_differ(tui, cell->attr,
                     tui->print_attr_id, tui->rgb)) {
      if (tui->default_attr) {
        return false;
      }
    }
    if (schar_get_ascii(cell->data) == 0) {
      return false;  // not ascii
    }
    cell++;
  }
  return true;
}

/// This optimizes several cases where it is cheaper to do something other
/// than send a full cursor positioning control sequence.  However, there are
/// some further optimizations that may seem obvious but that will not work.
///
/// We cannot use VT (ASCII 0/11) for moving the cursor up, because VT means
/// move the cursor down on a DEC terminal.  Similarly, on a DEC terminal FF
/// (ASCII 0/12) means the same thing and does not mean home.  VT, CVT, and
/// TAB also stop at software-defined tabulation stops, not at a fixed set
/// of row/column positions.
static void cursor_goto(TUIData *tui, int row, int col)
{
  UGrid *grid = &tui->grid;
  if (row == grid->row && col == grid->col) {
    return;
  }

  // If an OSC 8 sequence is active terminate it before moving the cursor
  if (tui->url >= 0) {
    out(tui, S_LEN("\x1b]8;;\x1b\\"));
    tui->url = -1;
    tui->print_attr_id = -1;
  }

  if (0 == row && 0 == col) {
    terminfo_out(tui, kTerm_cursor_home);
    ugrid_goto(grid, row, col);
    return;
  }
  if (grid->row == -1) {
    goto safe_move;
  }
  if (0 == col
      ? col != grid->col
      : (row != grid->row
         ? false
         : (1 == col
            ? (2 < grid->col && cheap_to_print(tui, grid->row, 0, col))
            : (2 == col
               ? (5 < grid->col && cheap_to_print(tui, grid->row, 0, col))
               : false)))) {
    // Motion to left margin from anywhere else, or CR + printing chars is
    // even less expensive than using BSes or CUB.
    terminfo_out(tui, kTerm_carriage_return);
    ugrid_goto(grid, grid->row, 0);
  }
  if (row == grid->row) {
    if (col < grid->col
        // Deferred right margin wrap terminals have inconsistent ideas about
        // where the cursor actually is during a deferred wrap.  Relative
        // motion calculations have OBOEs that cannot be compensated for,
        // because two terminals that claim to be the same will implement
        // different cursor positioning rules.
        && (tui->immediate_wrap_after_last_column || grid->col < tui->width)) {
      int n = grid->col - col;
      if (n <= 4) {  // This might be just BS, so it is considered really cheap.
        while (n--) {
          terminfo_out(tui, kTerm_cursor_left);
        }
      } else {
        terminfo_print_num1(tui, kTerm_parm_left_cursor, n);
      }
      ugrid_goto(grid, row, col);
      return;
    } else if (col > grid->col) {
      int n = col - grid->col;
      if (n <= 2) {
        while (n--) {
          terminfo_out(tui, kTerm_cursor_right);
        }
      } else {
        terminfo_print_num1(tui, kTerm_parm_right_cursor, n);
      }
      ugrid_goto(grid, row, col);
      return;
    }
  }
  if (col == grid->col) {
    if (row > grid->row) {
      int n = row - grid->row;
      if (n <= 4) {  // This might be just LF, so it is considered really cheap.
        while (n--) {
          terminfo_out(tui, kTerm_cursor_down);
        }
      } else {
        terminfo_print_num1(tui, kTerm_parm_down_cursor, n);
      }
      ugrid_goto(grid, row, col);
      return;
    } else if (row < grid->row) {
      int n = grid->row - row;
      if (n <= 2) {
        while (n--) {
          terminfo_out(tui, kTerm_cursor_up);
        }
      } else {
        terminfo_print_num1(tui, kTerm_parm_up_cursor, n);
      }
      ugrid_goto(grid, row, col);
      return;
    }
  }

safe_move:
  terminfo_print_num2(tui, kTerm_cursor_address, row, col);
  ugrid_goto(grid, row, col);
}

static void print_spaces(TUIData *tui, int width)
{
  UGrid *grid = &tui->grid;
  size_t left = (size_t)width;

  // spaces are not a sequence, we can squeeze whatever's left of the buffer
  while (true) {
    size_t buf_fit = MIN(left, sizeof tui->buf - tui->bufpos);
    memset(tui->buf + tui->bufpos, ' ', buf_fit);
    tui->bufpos += buf_fit;
    left -= buf_fit;

    if (left == 0) {
      break;  // likely: didn't need to flush for sm0l spaces
    }
    flush_buf(tui, kFlushBufPartial);
  }

  grid->col += width;
  if (tui->immediate_wrap_after_last_column) {
    // Printing at the right margin immediately advances the cursor.
    final_column_wrap(tui);
  }
}

/// Move cursor to the position given by `row` and `col` and print the char in `cell`.
/// Allows grid and host terminal to assume different widths of ambiguous-width chars.
///
/// @param is_doublewidth  whether the char is double-width on the grid.
///                        If true and the char is ambiguous-width, clear two cells.
static void print_cell_at_pos(TUIData *tui, int row, int col, UCell *cell, bool is_doublewidth)
{
  UGrid *grid = &tui->grid;

  if (grid->row == -1 && cell->data == NUL) {
    // If cursor needs repositioning and there is nothing to print, don't move cursor.
    return;
  }

  cursor_goto(tui, row, col);

  char buf[MAX_SCHAR_SIZE];
  schar_get(buf, cell->data);
  int c = utf_ptr2char(buf);
  bool is_ambiwidth = utf_ambiguous_width(buf);
  if (is_doublewidth && (is_ambiwidth || utf_char2cells(c) == 1)) {
    // If the server used setcellwidths() to treat a single-width char as double-width,
    // it needs to be treated like an ambiguous-width char.
    is_ambiwidth = true;
    // Clear the two screen cells.
    // If the char is single-width in host terminal it won't change the second cell.
    update_attrs(tui, cell->attr);
    print_spaces(tui, 2);
    cursor_goto(tui, row, col);
  }

  print_cell(tui, buf, cell->attr);

  if (is_ambiwidth) {
    // Force repositioning cursor after printing an ambiguous-width char.
    grid->row = -1;
  }
}

static void clear_region(TUIData *tui, int top, int bot, int left, int right, int attr_id)
{
  UGrid *grid = &tui->grid;

  // Setting the default colors is delayed until after startup to avoid flickering
  // with the default colorscheme background. Consequently, any flush that happens
  // during startup would result in clearing invalidated regions with zeroed
  // clear_attrs, perceived as a black flicker. Reset attributes to clear with
  // current terminal background instead (#28667, #28668).
  if (tui->set_default_colors) {
    update_attrs(tui, attr_id);
  } else {
    terminfo_out(tui, kTerm_exit_attribute_mode);
  }

  // Background is set to the default color and the right edge matches the
  // screen end, try to use terminal codes for clearing the requested area.
  if (tui->can_clear_attr
      && left == 0 && right == tui->width && bot == tui->height) {
    if (top == 0) {
      terminfo_out(tui, kTerm_clear_screen);
      ugrid_goto(grid, top, left);
    } else {
      cursor_goto(tui, top, 0);
      terminfo_out(tui, kTerm_clr_eos);
    }
  } else {
    int width = right - left;

    // iterate through each line and clear
    for (int row = top; row < bot; row++) {
      cursor_goto(tui, row, left);
      if (tui->can_clear_attr && right == tui->width) {
        terminfo_out(tui, kTerm_clr_eol);
      } else if (tui->can_erase_chars && tui->can_clear_attr) {
        terminfo_print_num1(tui, kTerm_erase_chars, width);
      } else {
        print_spaces(tui, width);
      }
    }
  }
}

static void set_scroll_region(TUIData *tui, int top, int bot, int left, int right)
{
  UGrid *grid = &tui->grid;

  terminfo_print_num2(tui, kTerm_change_scroll_region, top, bot);
  if (left != 0 || right != tui->width - 1) {
    tui_set_term_mode(tui, kTermModeLeftAndRightMargins, true);
    terminfo_print_num2(tui, kTerm_set_lr_margin, left, right);
  }
  grid->row = -1;
}

static void reset_scroll_region(TUIData *tui, bool fullwidth)
{
  UGrid *grid = &tui->grid;

  if (tui->terminfo_ext.reset_scroll_region) {
    out_len(tui, tui->terminfo_ext.reset_scroll_region);
  } else {
    terminfo_print_num2(tui, kTerm_change_scroll_region, 0, tui->height - 1);
  }
  if (!fullwidth) {
    terminfo_print_num2(tui, kTerm_set_lr_margin, 0, tui->width - 1);
    tui_set_term_mode(tui, kTermModeLeftAndRightMargins, false);
  }
  grid->row = -1;
}


static void smooth_anim_paint_region_row(TUIData *tui, int grid_row, int term_row)
{
  UGrid *grid = &tui->grid;
  int left = tui->smooth_anim_left;
  int right = tui->smooth_anim_left + tui->smooth_anim_width;
  if (grid_row < 0 || grid_row >= grid->height || right <= left) {
    return;
  }
  int clear_attr = grid->cells[grid_row][right - 1].attr;
  int clear_col;
  for (clear_col = right; clear_col > left; clear_col--) {
    UCell *cell = &grid->cells[grid_row][clear_col - 1];
    if (!(cell->data == schar_from_ascii(' ') && cell->attr == clear_attr)) {
      break;
    }
  }
  UGRID_FOREACH_CELL(grid, grid_row, left, clear_col, {
    print_cell_at_pos(tui, term_row, curcol, cell,
                      curcol < clear_col - 1 && (cell + 1)->data == NUL);
  });
  if (clear_col < right) {
    clear_region(tui, term_row, term_row + 1, clear_col, right, clear_attr);
  }
}

static void smooth_anim_apply_position(TUIData *tui, int64_t px)
{
  int h = MAX(1, tui->smooth_cell_height);
  int rows = tui->smooth_anim_rows;
  int total = abs(rows);
  int new_shift;
  if (rows > 0) {
    new_shift = (int)((px + h - 1) / h);
  } else {
    new_shift = -(int)((-px + h - 1) / h);
  }
  if (px == tui->smooth_anim_last_px && new_shift == tui->smooth_anim_shift) {
    return;
  }
  out_printf(tui, 64, "\x1b]2254;a=s:i=%d:P=%lld\x1b\\", 2, (long long)px);
  tui->grid.row = -1;
  int old_shift = tui->smooth_anim_shift;
  if (rows > 0 && new_shift > old_shift) {
    int d = new_shift - old_shift;
    for (int i = 0; i < d; i++) {
      int final_row = tui->smooth_anim_height - total + old_shift + i;
      int term_row = tui->smooth_anim_top + tui->smooth_anim_height - d + i;
      smooth_anim_paint_region_row(tui, tui->smooth_anim_top + final_row, term_row);
    }
  } else if (rows < 0) {
    int old_k = -old_shift;
    int new_k = -new_shift;
    if (new_k > old_k) {
      int d = new_k - old_k;
      for (int i = 0; i < d; i++) {
        int final_row = total - new_k + i;
        int term_row = tui->smooth_anim_top + i;
        smooth_anim_paint_region_row(tui, tui->smooth_anim_top + final_row, term_row);
      }
    }
  }
  tui->smooth_anim_shift = new_shift;
  tui->smooth_anim_last_px = px;
}

void tui_smooth_anim_finish(TUIData *tui)
  FUNC_ATTR_NONNULL_ALL
{
  if (!tui->smooth_anim_active) {
    return;
  }
  uv_timer_stop(&tui->smooth_anim_timer);
  int rows = tui->smooth_anim_rows;
  int h = MAX(1, tui->smooth_cell_height);
  int64_t final_px = (int64_t)rows * h;
  out_printf(tui, 64, "\x1b]2254;a=s:i=%d:P=%lld\x1b\\", 2, (long long)final_px);
  tui->grid.row = -1;
  // Repaint the whole region so cell/attribute updates from the same frame are applied.
  for (int r = 0; r < tui->smooth_anim_height; r++) {
    smooth_anim_paint_region_row(tui, tui->smooth_anim_top + r, tui->smooth_anim_top + r);
  }
  out_printf(tui, 32, "\x1b]2254;a=r:i=%d\x1b\\", 2);
  tui->smooth_anim_active = false;
  tui->grid.row = -1;
  cursor_goto(tui, tui->row, tui->col);
  flush_buf(tui, kFlushBufFinal);
}

static void smooth_anim_tick_cb(uv_timer_t *handle)
{
  TUIData *tui = handle->data;
  if (!tui->smooth_anim_active) {
    uv_timer_stop(handle);
    return;
  }
  uint64_t now = uv_now(&tui->loop->uv);
  int elapsed = (int)(now - tui->smooth_anim_start_ms);
  if (elapsed >= tui->smooth_anim_duration_ms) {
    tui_smooth_anim_finish(tui);
    return;
  }
  double t = (double)elapsed / (double)tui->smooth_anim_duration_ms;
  double eased = 1.0 - (1.0 - t) * (1.0 - t) * (1.0 - t);
  int64_t px = (int64_t)llround((double)tui->smooth_anim_total_px * eased);
  smooth_anim_apply_position(tui, px);
  flush_buf(tui, kFlushBufFinal);
}

static void smooth_anim_begin(TUIData *tui)
{
  int h = MAX(1, tui->smooth_cell_height);
  int rows = tui->smooth_capture_rows;
  tui->smooth_capture = false;
  if (rows == 0 || h <= 0) {
    return;
  }
  tui->smooth_anim_active = true;
  tui->smooth_anim_top = tui->smooth_capture_top;
  tui->smooth_anim_left = tui->smooth_capture_left;
  tui->smooth_anim_width = tui->smooth_capture_right - tui->smooth_capture_left;
  tui->smooth_anim_height = tui->smooth_capture_bot - tui->smooth_capture_top;
  tui->smooth_anim_rows = rows;
  tui->smooth_anim_shift = 0;
  tui->smooth_anim_total_px = (int64_t)rows * h;
  tui->smooth_anim_last_px = 0;
  tui->smooth_anim_start_ms = uv_now(&tui->loop->uv);
  tui->smooth_anim_duration_ms = MAX(60, MIN(200, abs(rows) * 16));
  out_printf(tui, 128, "\x1b]2254;a=d:i=%d:x=%d:y=%d:w=%d:h=%d:k=%d:p=1",
             2, tui->smooth_anim_left + 1, tui->smooth_anim_top + 1,
             tui->smooth_anim_width, tui->smooth_anim_height, tui->smooth_anim_height);
  out_len(tui, "\x1b\\");
  tui->grid.row = -1;
  flush_buf(tui, kFlushBufFinal);
  uv_timer_start(&tui->smooth_anim_timer, smooth_anim_tick_cb, 16, 16);
}

static void smooth_anim_abort(TUIData *tui)
{
  if (tui->smooth_anim_active) {
    uv_timer_stop(&tui->smooth_anim_timer);
    out_printf(tui, 32, "\x1b]2254;a=r:i=%d\x1b\\", 2);
    tui->smooth_anim_active = false;
    tui->grid.row = -1;
  }
  tui->smooth_capture = false;
}

void tui_grid_resize(TUIData *tui, Integer g, Integer width, Integer height)
{
  UGrid *grid = &tui->grid;
  smooth_anim_abort(tui);
  tui_smooth_scroll_cancel(tui);
  if (tui->smooth_scroll_initialized) {
    out(tui, S_LEN("\x1b[16t"));
  }
  ugrid_resize(grid, (int)width, (int)height);

  // resize might not always be followed by a clear before flush
  // so clip the invalid region
  for (size_t i = 0; i < kv_size(tui->invalid_regions); i++) {
    Rect *r = &kv_A(tui->invalid_regions, i);
    r->bot = MIN(r->bot, grid->height);
    r->right = MIN(r->right, grid->width);
  }

  if (tui->pending_resize_events == 0 && !tui->is_starting) {
    // Resize the _host_ terminal.
    out_printf(tui, 64, "\x1b[8;%d;%dt", (int)height, (int)width);
  } else {  // Already handled the resize; avoid double-resize.
    tui->pending_resize_events = tui->pending_resize_events >
                                 0 ? tui->pending_resize_events - 1 : 0;
    grid->row = -1;
  }
}

void tui_grid_clear(TUIData *tui, Integer g)
{
  UGrid *grid = &tui->grid;
  smooth_anim_abort(tui);
  tui_smooth_scroll_cancel(tui);
  ugrid_clear(grid);
  // safe to clear cache at this point
  schar_cache_clear_if_full();
  kv_size(tui->invalid_regions) = 0;
  clear_region(tui, 0, tui->height, 0, tui->width, 0);
}

void tui_grid_cursor_goto(TUIData *tui, Integer grid, Integer row, Integer col)
{
  // Applied by tui_flush(). Clamp to avoid overflow in cursor_goto (may be offscreen floatwin).
  tui->row = (int)MIN(MAX(row, 0), MAX_LINES);
  tui->col = (int)MIN(MAX(col, 0), MAX_COLUMNS);
}

static CursorShape tui_cursor_decode_shape(const char *shape_str)
{
  CursorShape shape;
  if (strequal(shape_str, "block")) {
    shape = SHAPE_BLOCK;
  } else if (strequal(shape_str, "vertical")) {
    shape = SHAPE_VER;
  } else if (strequal(shape_str, "horizontal")) {
    shape = SHAPE_HOR;
  } else {
    WLOG("Unknown shape value '%.100s'", shape_str);
    shape = SHAPE_BLOCK;
  }
  return shape;
}

/// Reset terminal cursor style. This may be different across terminals and
/// terminal configs. Also, it depends on what escape sequence Unibilium or
/// terminfo_builtin.h have set for kTerm_reset_cursor_style (which can also
/// depend on other runtime logic). It doesn't necessarily send out a
/// `\x1b[0 q` (terminal default) sequence.
/// See https://ghostty.org/docs/vt/csi/decscusr for more details.
static void tui_cursor_reset_style(TUIData *tui)
{
  terminfo_out(tui, kTerm_reset_cursor_style);
}

static cursorentry_T decode_cursor_entry(Dict args)
{
  cursorentry_T r = shape_table[0];

  for (size_t i = 0; i < args.size; i++) {
    char *key = args.items[i].key.data;
    Object value = args.items[i].value;

    if (strequal(key, "cursor_shape") && value.type == kObjectTypeString) {
      r.shape = tui_cursor_decode_shape(value.data.string.data);
    } else if (strequal(key, "blinkon")) {
      r.blinkon = (int)value.data.integer;
    } else if (strequal(key, "blinkoff")) {
      r.blinkoff = (int)value.data.integer;
    } else if (strequal(key, "attr_id")) {
      r.id = (int)value.data.integer;
    }
  }
  return r;
}

void tui_mode_info_set(TUIData *tui, bool guicursor_enabled, Array args)
{
  cursor_style_enabled = guicursor_enabled;
  if (!guicursor_enabled) {
    tui_cursor_reset_style(tui);
    return;
  }

  // cursor style entries as defined by `shape_table`.
  for (size_t i = 0; i < MIN(args.size, SHAPE_IDX_COUNT); i++) {
    if (args.items[i].type != kObjectTypeDict) {
      continue;
    }
    cursorentry_T r = decode_cursor_entry(args.items[i].data.dict);
    tui->cursor_shapes[i] = r;
  }

  tui_set_mode(tui, tui->showing_mode);
}

void tui_update_menu(TUIData *tui)
{
  // Do nothing; menus are for GUI only
}

void tui_busy_start(TUIData *tui)
{
  tui->busy = true;
}

void tui_busy_stop(TUIData *tui)
{
  tui->busy = false;
}

void tui_mouse_on(TUIData *tui)
{
  if (!tui->mouse_enabled) {
    tui_set_term_mode(tui, kTermModeMouseButtonEvent, true);
    tui_set_term_mode(tui, kTermModeMouseSGRExt, true);
    if (tui->mouse_move_enabled || tui->mouse_focus_enabled) {
      tui_set_term_mode(tui, kTermModeMouseAnyEvent, true);
    }
    tui->mouse_enabled = true;
  }
}

void tui_mouse_off(TUIData *tui)
{
  if (tui->mouse_enabled) {
    if (tui->mouse_move_enabled || tui->mouse_focus_enabled) {
      tui_set_term_mode(tui, kTermModeMouseAnyEvent, false);
    }
    tui_set_term_mode(tui, kTermModeMouseButtonEvent, false);
    tui_set_term_mode(tui, kTermModeMouseSGRExt, false);
    tui->mouse_enabled = false;
  }
}

static void tui_set_mode(TUIData *tui, ModeShape mode)
{
  if (!cursor_style_enabled) {
    tui_cursor_reset_style(tui);
    return;
  } else if ((size_t)mode >= SHAPE_IDX_COUNT) {
    return;
  }
  cursorentry_T c = tui->cursor_shapes[mode];

  if (c.id > 0 && c.id < (int)kv_size(tui->attrs) && tui->rgb) {
    HlAttrs aep = kv_A(tui->attrs, c.id);

    tui->want_invisible = aep.hl_blend == 100;
    if (!tui->want_invisible && aep.rgb_ae_attr & HL_INVERSE) {
      // We interpret "inverse" as "default" (no termcode for "inverse"...).
      // Hopefully the user's default cursor color is inverse.
      terminfo_out(tui, kTerm_reset_cursor_color);
    } else if (!tui->want_invisible && aep.rgb_bg_color >= 0) {
      TPVAR params[9] = { 0 };
      char hexbuf[8];
      if (tui->set_cursor_color_as_str) {
        snprintf(hexbuf, 7 + 1, "#%06x", aep.rgb_bg_color);
        params[0].string = hexbuf;
      } else {
        params[0].num = aep.rgb_bg_color;
      }
      terminfo_print(tui, kTerm_set_cursor_color, params);
      tui->cursor_has_color = true;
    }
  } else if (c.id == 0 && (tui->want_invisible || tui->cursor_has_color)) {
    // No cursor color for this mode; reset to default.
    tui->want_invisible = false;
    tui->cursor_has_color = false;
    terminfo_out(tui, kTerm_reset_cursor_color);
  }

  int shape;
  switch (c.shape) {
  case SHAPE_BLOCK:
    shape = 1; break;
  case SHAPE_HOR:
    shape = 3; break;
  case SHAPE_VER:
    shape = 5; break;
  }
  terminfo_print_num1(tui, kTerm_set_cursor_style,
                      shape + (int)(c.blinkon == 0 || c.blinkoff == 0));
}

/// @param mode editor mode
void tui_mode_change(TUIData *tui, String mode, Integer mode_idx)
{
#ifdef UNIX
  // If stdin is not a TTY, the LHS of pipe may change the state of the TTY
  // after calling uv_tty_set_mode. So, set the mode of the TTY again here.
  // #13073
  if (tui->out_isatty && tui->is_starting && !stdin_isatty) {
    int ret = uv_tty_set_mode(&tui->output_handle.tty, UV_TTY_MODE_NORMAL);
    if (ret) {
      ELOG("uv_tty_set_mode failed: %s", uv_strerror(ret));
    }
    ret = uv_tty_set_mode(&tui->output_handle.tty, UV_TTY_MODE_IO);
    if (ret) {
      ELOG("uv_tty_set_mode failed: %s", uv_strerror(ret));
    }
  }
#endif
  tui_set_mode(tui, (ModeShape)mode_idx);
  if (tui->is_starting) {
    if (tui->verbose >= 3) {
      show_verbose_terminfo(tui);
    }
  }
  tui->is_starting = false;  // mode entered, no longer starting
  tui->showing_mode = (ModeShape)mode_idx;
}

void tui_grid_scroll(TUIData *tui, Integer g, Integer startrow, Integer endrow, Integer startcol,
                     Integer endcol, Integer rows, Integer cols FUNC_ATTR_UNUSED)
{
  UGrid *grid = &tui->grid;
  if (startrow < 0 || startrow > endrow || endrow > grid->height || startcol < 0
      || startcol >= endcol || endcol > grid->width || rows < startrow - endrow
      || rows > endrow - startrow) {
    ELOG("Invalid UI event: 'grid_scroll' out of range");
    return;
  }
  int top = (int)startrow;
  int bot = (int)endrow - 1;
  int left = (int)startcol;
  int right = (int)endcol - 1;

  bool fullwidth = left == 0 && right == tui->width - 1;
  bool full_screen_scroll = fullwidth && top == 0 && bot == tui->height - 1;

  bool smooth_match = tui->smooth_scroll_enabled && tui->smooth_region_defined
                      && top == tui->smooth_region_row
                      && bot == tui->smooth_region_row + tui->smooth_region_height - 1
                      && left == tui->smooth_region_col
                      && right == tui->smooth_region_col + tui->smooth_region_width - 1;
  if (smooth_match && tui->smooth_sync_pending) {
    ugrid_scroll(grid, top, bot, left, right, (int)rows);
    // Terminal cells were already moved by OSC 2254.
    tui->smooth_sync_pending = false;
    grid->row = -1;
    return;
  } else if (smooth_match) {
    // Unexpected scroll inside an active smooth region: drop it and fall back.
    tui_smooth_scroll_cancel(tui);
  }

  if (tui->smooth_scroll_enabled && rows != 0) {
    if (tui->smooth_anim_active) {
      tui_smooth_anim_finish(tui);
    }
    if (tui->smooth_capture) {
      if (top == tui->smooth_capture_top && bot + 1 == tui->smooth_capture_bot
          && left == tui->smooth_capture_left && right + 1 == tui->smooth_capture_right) {
        ugrid_scroll(grid, top, bot, left, right, (int)rows);
        grid->row = -1;
        return;
      }
      tui->smooth_capture = false;
    }
    tui->smooth_capture = true;
    tui->smooth_capture_top = top;
    tui->smooth_capture_bot = bot + 1;
    tui->smooth_capture_left = left;
    tui->smooth_capture_right = right + 1;
    tui->smooth_capture_rows = (int)rows;
    ugrid_scroll(grid, top, bot, left, right, (int)rows);
    grid->row = -1;
    return;
  }

  ugrid_scroll(grid, top, bot, left, right, (int)rows);

  bool has_lr_margins = tui->has_left_and_right_margin_mode && tui->can_set_lr_margin;

  bool can_scroll = tui->can_scroll
                    && (full_screen_scroll
                        || (tui->can_change_scroll_region
                            && ((left == 0 && right == tui->width - 1) || has_lr_margins)));

  if (can_scroll) {
    // Change terminal scroll region and move cursor to the top
    if (!full_screen_scroll) {
      set_scroll_region(tui, top, bot, left, right);
    }
    cursor_goto(tui, top, left);
    update_attrs(tui, 0);

    if (rows > 0) {
      if (rows == 1) {
        terminfo_out(tui, kTerm_delete_line);
      } else {
        terminfo_print_num1(tui, kTerm_parm_delete_line, (int)rows);
      }
    } else {
      if (rows == -1) {
        terminfo_out(tui, kTerm_insert_line);
      } else {
        terminfo_print_num1(tui, kTerm_parm_insert_line, -(int)rows);
      }
    }

    // Restore terminal scroll region and cursor
    if (!full_screen_scroll) {
      reset_scroll_region(tui, fullwidth);
    }
  } else {
    // Mark the moved region as invalid for redrawing later
    if (rows > 0) {
      endrow = endrow - rows;
    } else {
      startrow = startrow - rows;
    }
    invalidate(tui, (int)startrow, (int)endrow, (int)startcol, (int)endcol);
  }
}

/// Add a URL to be used in an OSC 8 hyperlink.
///
/// @param tui TUIData
/// @param url URL to add
/// @return Index of new URL, or -1 if URL is invalid
int32_t tui_add_url(TUIData *tui, const char *url)
  FUNC_ATTR_NONNULL_ARG(1)
{
  if (url == NULL) {
    return -1;
  }

  MHPutStatus status;
  uint32_t k = set_put_idx(cstr_t, &urls, url, &status);
  if (status != kMHExisting) {
    urls.keys[k] = xstrdup(url);
  }
  return (int32_t)k;
}

void tui_hl_attr_define(TUIData *tui, Integer id, HlAttrs attrs, HlAttrs cterm_attrs, Array info)
{
  // Same limit as get_attr_entry().
  if (id < 0 || id > MAX_TYPENR) {
    ELOG("Invalid UI event: 'hl_attr_define' out of range");
    return;
  }
  attrs.cterm_ae_attr = cterm_attrs.cterm_ae_attr;
  attrs.cterm_fg_color = cterm_attrs.cterm_fg_color;
  attrs.cterm_bg_color = cterm_attrs.cterm_bg_color;

  // Skipped ids are undefined: drawn with default attrs.
  while (kv_size(tui->attrs) <= (size_t)id) {
    kv_push(tui->attrs, HLATTRS_INIT);
  }
  kv_A(tui->attrs, (size_t)id) = attrs;
}

void tui_bell(TUIData *tui)
{
  out(tui, S_LEN("\a"));
}

void tui_visual_bell(TUIData *tui)
{
  if (tui->screen_or_tmux) {
    out(tui, S_LEN("\x1bg"));
  } else {
    out(tui, S_LEN("\x1b[?5h"));

    flush_buf(tui, kFlushBufFinal);
    uv_sleep(100);  // typically either 100 or 200 in terminfo. 100 seems enough

    out(tui, S_LEN("\x1b[?5l"));
  }
  flush_buf(tui, kFlushBufFinal);
}

void tui_default_colors_set(TUIData *tui, Integer rgb_fg, Integer rgb_bg, Integer rgb_sp,
                            Integer cterm_fg, Integer cterm_bg)
{
  tui->clear_attrs.rgb_fg_color = (RgbValue)rgb_fg;
  tui->clear_attrs.rgb_bg_color = (RgbValue)rgb_bg;
  tui->clear_attrs.rgb_sp_color = (RgbValue)rgb_sp;
  tui->clear_attrs.cterm_fg_color = (int16_t)cterm_fg;
  tui->clear_attrs.cterm_bg_color = (int16_t)cterm_bg;

  tui->print_attr_id = -1;
  tui->set_default_colors = true;
  invalidate(tui, 0, tui->grid.height, 0, tui->grid.width);
}

/// Writes to the TTY, or buffers (to avoid "tearing") if a frame is being assembled (or output is
/// already buffered).
void tui_ui_send(TUIData *tui, String content)
  FUNC_ATTR_NONNULL_ALL
{
  if (kv_size(tui->invalid_regions) || tui->bufpos > 0) {
    // Append to buffer instead of writing directly.
    out(tui, content.data, content.size);
    return;
  }
  uv_write_t req;
  uv_buf_t buf = { .base = content.data, .len = UV_BUF_LEN(content.size) };
  int ret = uv_write(&req, (uv_stream_t *)&tui->output_handle, &buf, 1, NULL);
  if (ret) {
    ELOG("uv_write failed: %s", uv_strerror(ret));
  }
  uv_run(&tui->write_loop, UV_RUN_DEFAULT);
}

/// Flushes TUI grid state to a buffer (which is later flushed to the TTY by `flush_buf`).
///
/// @see flush_buf
void tui_flush(TUIData *tui)
{
  UGrid *grid = &tui->grid;

  size_t nrevents = loop_size(tui->loop);
  if (nrevents > TOO_MANY_EVENTS) {
    WLOG("TUI event-queue flooded (thread_events=%zu); purging", nrevents);
    // Back-pressure: UI events may accumulate much faster than the terminal
    // device can serve them. Even if SIGINT/CTRL-C is received, user must still
    // wait for the TUI event-queue to drain, and if there are ~millions of
    // events in the queue, it could take hours. Clearing the queue allows the
    // UI to recover. #1234 #5396
    loop_purge(tui->loop);
    tui_busy_stop(tui);  // avoid hidden cursor
  }

  while (kv_size(tui->invalid_regions)) {
    Rect r = kv_pop(tui->invalid_regions);
    assert(r.bot <= grid->height && r.right <= grid->width);

    for (int row = r.top; row < r.bot; row++) {
      int clear_attr = grid->cells[row][r.right - 1].attr;
      int clear_col;
      for (clear_col = r.right; clear_col > 0; clear_col--) {
        UCell *cell = &grid->cells[row][clear_col - 1];
        if (!(cell->data == schar_from_ascii(' ')
              && cell->attr == clear_attr)) {
          break;
        }
      }

      UGRID_FOREACH_CELL(grid, row, r.left, clear_col, {
        print_cell_at_pos(tui, row, curcol, cell,
                          curcol < clear_col - 1 && (cell + 1)->data == NUL);
      });
      if (clear_col < r.right) {
        clear_region(tui, row, row + 1, clear_col, r.right, clear_attr);
      }
    }
  }

  if (tui->smooth_capture) {
    smooth_anim_begin(tui);
    return;
  }

  cursor_goto(tui, tui->row, tui->col);

  tui->smooth_sync_pending = false;
  flush_buf(tui, kFlushBufFinal);
}

/// Dumps termcap info to the messages area, if 'verbose' >= 3.
static void show_verbose_terminfo(TUIData *tui)
{
  MAXSIZE_TEMP_ARRAY(chunks, 3);
  MAXSIZE_TEMP_ARRAY(title, 2);
  ADD_C(title, CSTR_AS_OBJ("\n\n--- Terminal info --- {{{\n"));
  ADD_C(title, CSTR_AS_OBJ("Title"));
  ADD_C(chunks, ARRAY_OBJ(title));
  MAXSIZE_TEMP_ARRAY(info, 1);
  String str = terminfo_info_msg(&tui->ti, tui->term, tui->terminfo_found_in_db);
  ADD_C(info, STRING_OBJ(str));
  ADD_C(chunks, ARRAY_OBJ(info));
  MAXSIZE_TEMP_ARRAY(end_fold, 2);
  ADD_C(end_fold, CSTR_AS_OBJ("}}}\n"));
  ADD_C(end_fold, CSTR_AS_OBJ("Title"));
  ADD_C(chunks, ARRAY_OBJ(end_fold));

  MAXSIZE_TEMP_ARRAY(args, 3);
  ADD_C(args, ARRAY_OBJ(chunks));
  ADD_C(args, BOOLEAN_OBJ(true));  // history
  MAXSIZE_TEMP_DICT(opts, 1);
  PUT_C(opts, "verbose", BOOLEAN_OBJ(true));
  ADD_C(args, DICT_OBJ(opts));
  rpc_send_event(ui_client_channel_id, "nvim_echo", args);
  xfree(str.data);
}

void tui_suspend(TUIData *tui)
{
// on a non-UNIX system, this is a no-op
#ifdef UNIX
  ui_client_detach();
  tui->mouse_enabled_save = tui->mouse_enabled;
  tui->input.callbacks.primary_device_attr = tui_suspend_cb;
  terminfo_disable(tui);
#endif
}

#ifdef UNIX
static void tui_suspend_cb(TUIData *tui)
  FUNC_ATTR_NONNULL_ALL
{
  // Use the default action instead of the os/signal.c handler (ex_stop already did 'autowrite').
  struct sigaction dfl = { .sa_handler = SIG_DFL };
  struct sigaction old;
  sigaction(SIGTSTP, &dfl, &old);

  tui_terminal_stop(tui, false);
  stream_set_blocking(tui->input.in_fd, true);   // normalize stream (#2598)

  // Stop a parent sharing our process group (e.g. `fish -c`) first, so it can't reap our stop
  // while still running and then exit instead of waiting for us when resumed.
  pid_t ppid = getppid();  // 0 if the parent is outside of our container (PID namespace).
  if (ppid > 0 && getpgid(ppid) == getpgrp()) {
    kill(ppid, SIGTSTP);
  }
  // Unlike SIGSTOP, OS ignores SIGTSTP if there is no job control (nothing can resume us). #41416
  kill(0, SIGTSTP);
  sigaction(SIGTSTP, &old, NULL);

  tui_terminal_start(tui);
  tui_terminal_after_startup(tui);
  if (tui->mouse_enabled_save) {
    tui_mouse_on(tui);
  }
  stream_set_blocking(tui->input.in_fd, false);  // libuv expects this
  ui_client_attach(tui->width, tui->height, tui->term, tui->rgb);
}
#endif

void tui_set_title(TUIData *tui, String title)
{
  if (!tui->can_set_title) {
    return;
  }

  bool too_long = (title.size > 4096);  // should be enough
  if (too_long) {
    ELOG("set_title: title string too long!");
  }
  if (title.size > 0 && !too_long) {
    if (!tui->title_enabled) {
      // Save title/icon to the "stack". #4063
      out(tui, S_LEN("\x1b[22;0t"));
      tui->title_enabled = true;
    }

    if ((sizeof tui->buf - tui->bufpos) < title.size + 2 * TERMINFO_SEQ_LIMIT) {
      // The sequence to set title, is usually an OSC sequence that cannot be cut in half.
      // flush buffer prior to printing to avoid this
      flush_buf(tui, kFlushBufFinal);
    }
    terminfo_out(tui, kTerm_to_status_line);
    out(tui, title.data, title.size);
    terminfo_out(tui, kTerm_from_status_line);
  } else if (tui->title_enabled) {
    // Restore title/icon from the "stack". #4063
    out(tui, S_LEN("\x1b[23;0t"));
    tui->title_enabled = false;
  }
}

void tui_set_icon(TUIData *tui, String icon)
{
}

/// Captures the output to redraw the whole screen, into `out`.
void tui_screenshot(TUIData *tui, StringBuilder *out)
{
  UGrid *grid = &tui->grid;
  flush_buf(tui, kFlushBufFinal);
  grid->row = 0;
  grid->col = 0;

  tui->screenshot = out;
  kv_printf(*out, "%d,%d\n", grid->height, grid->width);
  terminfo_out(tui, kTerm_clear_screen);
  for (int i = 0; i < grid->height; i++) {
    cursor_goto(tui, i, 0);
    for (int j = 0; j < grid->width; j++) {
      UCell cell = grid->cells[i][j];
      char buf[MAX_SCHAR_SIZE];
      schar_get(buf, cell.data);
      print_cell(tui, buf, cell.attr);
    }
  }
  flush_buf(tui, kFlushBufFinal);
  tui->screenshot = NULL;
}

void tui_option_set(TUIData *tui, String name, Object value)
{
  if (strequal(name.data, "mousemoveevent") || strequal(name.data, "mousefocus")) {
    bool *flag = strequal(name.data, "mousemoveevent")
                 ? &tui->mouse_move_enabled
                 : &tui->mouse_focus_enabled;
    if (*flag != value.data.boolean) {
      if (tui->mouse_enabled) {
        tui_mouse_off(tui);
        *flag = value.data.boolean;
        tui_mouse_on(tui);
      } else {
        *flag = value.data.boolean;
      }
    }
  } else if (strequal(name.data, "termguicolors")) {
    tui->rgb = value.data.boolean;
    tui->print_attr_id = -1;
    invalidate(tui, 0, tui->grid.height, 0, tui->grid.width);

    if (ui_client_channel_id) {
      MAXSIZE_TEMP_ARRAY(args, 2);
      ADD_C(args, CSTR_AS_OBJ("rgb"));
      ADD_C(args, BOOLEAN_OBJ(value.data.boolean));
      rpc_send_event(ui_client_channel_id, "nvim_ui_set_option", args);
    }
  } else if (strequal(name.data, "ttimeout")) {
    tui->input.ttimeout = value.data.boolean;
  } else if (strequal(name.data, "ttimeoutlen")) {
    tui->input.ttimeoutlen = (OptInt)value.data.integer;
  } else if (strequal(name.data, "verbose")) {
    tui->verbose = value.data.integer;
  } else if (strequal(name.data, "termsync")) {
    tui->sync_output = value.data.boolean;
  }
}

/// Sets CWD of the TUI. Some programs (tmux) look at CWD of the foreground process. #21771
void tui_chdir(TUIData *tui, String path, String host)
{
  char local_host[UV_MAXHOSTNAMESIZE];
  os_get_hostname(local_host, sizeof(local_host));
  if (!strequal(host.data, local_host)) {
    return;  // Path is on another machine.
  }
  int err = uv_chdir(path.data);
  if (err != 0) {
    ELOG("Failed to chdir to %.100s: %s", path.data, uv_strerror(err));
  }
}

void tui_raw_line(TUIData *tui, Integer g, Integer linerow, Integer startcol, Integer endcol,
                  Integer clearcol, Integer clearattr, LineFlags flags, const schar_T *chunk,
                  const sattr_T *attrs)
{
  UGrid *grid = &tui->grid;
  if (linerow < 0 || linerow >= grid->height || startcol < 0 || startcol > endcol
      || endcol > clearcol || clearcol > grid->width) {
    ELOG("Invalid UI event: 'grid_line' out of range");
    return;
  }
  for (Integer c = startcol; c < endcol; c++) {
    grid->cells[linerow][c].data = chunk[c - startcol];
    grid->cells[linerow][c].attr = attrs[c - startcol];
  }
  bool smooth_suppress = tui->smooth_capture
                         && linerow >= tui->smooth_capture_top
                         && linerow < tui->smooth_capture_bot;
  bool suppressed_any = false;
  UGRID_FOREACH_CELL(grid, (int)linerow, (int)startcol, (int)endcol, {
    if (smooth_suppress && curcol >= tui->smooth_capture_left
        && curcol < tui->smooth_capture_right) {
      suppressed_any = true;
    } else {
      print_cell_at_pos(tui, (int)linerow, curcol, cell,
                        curcol < endcol - 1 && (cell + 1)->data == NUL);
    }
  });

  if (clearcol > endcol) {
    ugrid_clear_chunk(grid, (int)linerow, (int)endcol, (int)clearcol,
                      (sattr_T)clearattr);
    if (!smooth_suppress) {
      clear_region(tui, (int)linerow, (int)linerow + 1, (int)endcol, (int)clearcol,
                   (int)clearattr);
    } else {
      if ((int)endcol < tui->smooth_capture_left) {
        int stop = MIN((int)clearcol, tui->smooth_capture_left);
        clear_region(tui, (int)linerow, (int)linerow + 1, (int)endcol, stop, (int)clearattr);
      }
      if ((int)clearcol > tui->smooth_capture_right) {
        int start = MAX((int)endcol, tui->smooth_capture_right);
        clear_region(tui, (int)linerow, (int)linerow + 1, start, (int)clearcol,
                     (int)clearattr);
      }
      suppressed_any = true;
    }
  }
  if (suppressed_any) {
    grid->row = -1;
  }

  if (!smooth_suppress && flags & kLineFlagWrap && tui->width == grid->width
      && linerow + 1 < grid->height) {
    // Only do line wrapping if the grid width is equal to the terminal
    // width and the line continuation is within the grid.

    if (endcol != grid->width) {
      // Print the last char of the row, if we haven't already done so.
      int size = grid->cells[linerow][grid->width - 1].data == NUL ? 2 : 1;
      print_cell_at_pos(tui, (int)linerow, grid->width - size,
                        &grid->cells[linerow][grid->width - size], size == 2);
    }

    // Wrap the cursor over to the next line. The next line will be
    // printed immediately without an intervening newline.
    final_column_wrap(tui);
  }
}

static void invalidate(TUIData *tui, int top, int bot, int left, int right)
{
  Rect *intersects = NULL;

  for (size_t i = 0; i < kv_size(tui->invalid_regions); i++) {
    Rect *r = &kv_A(tui->invalid_regions, i);
    // adjacent regions are treated as overlapping
    if (!(top > r->bot || bot < r->top)
        && !(left > r->right || right < r->left)) {
      intersects = r;
      break;
    }
  }

  if (intersects) {
    // If top/bot/left/right intersects with a invalid rect, we replace it
    // by the union
    intersects->top = MIN(top, intersects->top);
    intersects->bot = MAX(bot, intersects->bot);
    intersects->left = MIN(left, intersects->left);
    intersects->right = MAX(right, intersects->right);
  } else {
    // Else just add a new entry;
    kv_push(tui->invalid_regions, ((Rect) { top, bot, left, right }));
  }
}

void tui_set_size(TUIData *tui, int width, int height)
  FUNC_ATTR_NONNULL_ALL
{
  tui->pending_resize_events++;
  tui->width = width;
  tui->height = height;
  ui_client_set_size(width, height);
}

/// Tries to get the user's wanted dimensions (columns and rows) for the entire
/// application (i.e., the host terminal).
void tui_guess_size(TUIData *tui)
{
  int width = 0;
  int height = 0;
  char *lines = NULL;
  char *columns = NULL;

  // 1 - try from a system call (ioctl/TIOCGWINSZ on unix)
  if (tui->out_isatty
      && !uv_tty_get_winsize(&tui->output_handle.tty, &width, &height)) {
    goto end;
  }

  // 2 - use $LINES/$COLUMNS if available
  const char *val;
  int advance;
  if ((val = os_getenv_noalloc("LINES"))
      && sscanf(val, "%d%n", &height, &advance) != EOF && advance
      && (val = os_getenv_noalloc("COLUMNS"))
      && sscanf(val, "%d%n", &width, &advance) != EOF && advance) {
    goto end;
  }

  // 3 - read from terminfo if available
  height = tui->ti.lines;
  width = tui->ti.columns;

  end:
  if (width <= 0 || height <= 0) {
    // use the defaults
    width = DFLT_COLS;
    height = DFLT_ROWS;
  }

  tui_set_size(tui, width, height);

  xfree(lines);
  xfree(columns);
}

static void out(TUIData *tui, const char *str, size_t len)
{
  size_t available = sizeof(tui->buf) - tui->bufpos;

  if (len > available) {
    flush_buf(tui, kFlushBufPartial);
    if (len > sizeof(tui->buf)) {
      // Don't use tui->buf[] when the string to output is too long. #30794
      tui->buf_to_flush = (char *)str;
      tui->bufpos = len;
      flush_buf(tui, kFlushBufPartial);
      return;
    }
  }

  memcpy(tui->buf + tui->bufpos, str, len);
  tui->bufpos += len;
}

static void out_len(TUIData *tui, const char *str)
{
  if (str != NULL) {
    out(tui, str, strlen(str));
  }
}

/// drops the entire message if it doesn't fit in "limit"
void out_printf(TUIData *tui, size_t limit, const char *fmt, ...)
  FUNC_ATTR_PRINTF(3, 4)
{
  assert(limit <= sizeof(tui->buf));
  size_t available = sizeof(tui->buf) - tui->bufpos;
  if (available < limit) {
    flush_buf(tui, kFlushBufPartial);
  }

  va_list ap;
  va_start(ap, fmt);
  int printed = vsnprintf(tui->buf + tui->bufpos, limit, fmt, ap);
  va_end(ap);

  if (printed > 0) {
    tui->bufpos += (size_t)printed;
  }
}

static void terminfo_out(TUIData *tui, TerminfoDef what)
{
  TPVAR null_params[9] = { 0 };
  terminfo_print(tui, what, null_params);
}

static void terminfo_print_num(TUIData *tui, TerminfoDef what, int num1, int num2, int num3)
{
  TPVAR params[9] = { 0 };
  params[0].num = num1;
  params[1].num = num2;
  params[2].num = num3;
  terminfo_print(tui, what, params);
}

static void terminfo_print(TUIData *tui, TerminfoDef what, TPVAR *params)
{
  if (what >= kTermCount) {
    abort();
  }

  const char *str = tui->ti.defs[what];
  if (str == NULL || *str == NUL) {
    return;
  }

  if (sizeof(tui->buf) - tui->bufpos > TERMINFO_SEQ_LIMIT) {
    TPVAR copy_params[9];
    memcpy(copy_params, params, sizeof copy_params);
    size_t len = terminfo_fmt(tui->buf + tui->bufpos, tui->buf + sizeof(tui->buf), str,
                              copy_params);
    if (len > 0) {
      tui->bufpos += len;
      return;
    }
  }

  // try again with fresh buffer
  flush_buf(tui, kFlushBufPartial);
  size_t len = terminfo_fmt(tui->buf + tui->bufpos, tui->buf + sizeof(tui->buf), str, params);
  if (len > 0) {
    tui->bufpos += len;
  }
}
static void terminfo_set_if_empty(TUIData *tui, TerminfoDef str, const char *val)
{
  if (!tui->ti.defs[str]) {
    tui->ti.defs[str] = val;
  }
}

static void terminfo_set_str(TUIData *tui, TerminfoDef str, const char *val)
{
  tui->ti.defs[str] = val;
}

/// Determine if the terminal supports truecolor or not.
///
/// note: We get another chance at detecting these in the nvim server process, see
/// the use of vim.tty in runtime/lua/vim/_core/defaults.lua
///
/// If terminfo contains Tc, RGB, or both setrgbf and setrgbb capabilities, return true.
static bool term_has_truecolor(TUIData *tui, const char *colorterm)
{
  // Check $COLORTERM
  if (strequal(colorterm, "truecolor") || strequal(colorterm, "24bit")) {
    return true;
  }

  if (tui->ti.Tc || tui->ti.RGB) {
    // terminfo had one of "Tc" or "RGB" extended boolean capabilities
    return true;
  }

  // Check for setrgbf and setrgbb
  bool setrgbf = tui->ti.defs[kTerm_set_rgb_foreground] != NULL;
  bool setrgbb = tui->ti.defs[kTerm_set_rgb_background] != NULL;

  return setrgbf && setrgbb;
}

/// Patches the terminfo records after loading from system or built-in db.
/// Several entries in terminfo are known to be deficient or outright wrong;
/// and several terminal emulators falsely announce incorrect terminal types.
static void patch_terminfo_bugs(TUIData *tui, const char *term, const char *colorterm,
                                int vte_version, int konsolev, bool iterm_env, bool nsterm)
{
  char *xterm_version = os_getenv("XTERM_VERSION");
  bool xterm = terminfo_is_term_family(term, "xterm")
               // Treat Terminal.app as generic xterm-like, for now.
               || nsterm;
  bool hterm = terminfo_is_term_family(term, "hterm");
  bool kitty = terminfo_is_term_family(term, "xterm-kitty");
  bool linuxvt = terminfo_is_term_family(term, "linux");
  bool bsdvt = terminfo_is_bsd_console(term);
  bool rxvt = terminfo_is_term_family(term, "rxvt");
  bool teraterm = terminfo_is_term_family(term, "teraterm");
  bool putty = terminfo_is_term_family(term, "putty");
  bool screen = terminfo_is_term_family(term, "screen");
  bool tmux = terminfo_is_term_family(term, "tmux") || os_env_exists("TMUX", true);
  bool st = terminfo_is_term_family(term, "st");
  bool gnome = terminfo_is_term_family(term, "gnome")
               || terminfo_is_term_family(term, "vte");
  bool iterm = terminfo_is_term_family(term, "iterm")
               || terminfo_is_term_family(term, "iterm2")
               || terminfo_is_term_family(term, "iTerm.app")
               || terminfo_is_term_family(term, "iTerm2.app");
  bool alacritty = terminfo_is_term_family(term, "alacritty");
  bool foot = terminfo_is_term_family(term, "foot");
  // None of the following work over SSH; see :help TERM .
  bool iterm_pretending_xterm = xterm && iterm_env;
  bool gnome_pretending_xterm = xterm && colorterm
                                && strstr(colorterm, "gnome-terminal");
  bool mate_pretending_xterm = xterm && colorterm
                               && strstr(colorterm, "mate-terminal");
  bool true_xterm = xterm && !!xterm_version && !bsdvt;
  bool cygwin = terminfo_is_term_family(term, "cygwin");
  bool ghostty = terminfo_is_term_family(term, "xterm-ghostty");

  const char *fix_normal = tui->ti.defs[kTerm_cursor_normal];
  if (fix_normal) {
    if (STARTS_WITH(fix_normal, "\x1b[?12l")) {
      // terminfo typically includes DECRST 12 as part of setting up the
      // normal cursor, which interferes with the user's control via
      // set_cursor_style.  When DECRST 12 is present, skip over it, but honor
      // the rest of the cnorm setting.
      fix_normal += sizeof "\x1b[?12l" - 1;
      terminfo_set_str(tui, kTerm_cursor_normal, fix_normal);
    }
    if (linuxvt
        && strlen(fix_normal) >= (sizeof LINUXSET0C - 1)
        && !memcmp(strchr(fix_normal, 0) - (sizeof LINUXSET0C - 1),
                   LINUXSET0C, sizeof LINUXSET0C - 1)) {
      // The Linux terminfo entry similarly includes a Linux-idiosyncractic
      // cursor shape reset in cnorm, which similarly interferes with
      // set_cursor_style.
      char *new_normal = arena_memdupz(&tui->ti_arena, fix_normal,
                                       strlen(fix_normal) - (sizeof LINUXSET0C - 1));
      terminfo_set_str(tui, kTerm_cursor_normal, new_normal);
    }
  }
  const char *fix_invisible = tui->ti.defs[kTerm_cursor_invisible];
  if (fix_invisible) {
    if (linuxvt
        && strlen(fix_invisible) >= (sizeof LINUXSET1C - 1)
        && !memcmp(strchr(fix_invisible, 0) - (sizeof LINUXSET1C - 1),
                   LINUXSET1C, sizeof LINUXSET1C - 1)) {
      // The Linux terminfo entry similarly includes a Linux-idiosyncractic
      // cursor shape reset in cinvis, which similarly interferes with
      // set_cursor_style.
      char *new_invisible = arena_memdupz(&tui->ti_arena, fix_invisible,
                                          strlen(fix_invisible) - (sizeof LINUXSET1C - 1));
      terminfo_set_str(tui, kTerm_cursor_invisible, new_invisible);
    }
  }

  if (tmux || screen || kitty) {
    // Disable BCE in some cases we know it is not working. #8806
    tui->ti.back_color_erase = false;
  }

  if (xterm || hterm) {
    // Termit, LXTerminal, GTKTerm2, GNOME Terminal, MATE Terminal, roxterm,
    // and EvilVTE falsely claim to be xterm and do not support important xterm
    // control sequences that we use.  In an ideal world, these would have
    // their own terminal types and terminfo entries, like PuTTY does, and not
    // claim to be xterm.  Or they would mimic xterm properly enough to be
    // treatable as xterm.

    // 2017-04 terminfo.src lacks these.  Xterm-likes have them.
    if (!hterm) {
      // hterm doesn't have a status line.
      terminfo_set_if_empty(tui, kTerm_to_status_line, "\x1b]0;");
      terminfo_set_if_empty(tui, kTerm_from_status_line, "\x07");
    }
    terminfo_set_if_empty(tui, kTerm_enter_italics_mode, "\x1b[3m");

    // 2025: This are not supported by all xterm-alikes, but it is only
    // used when kTermModeLeftAndRightMargins is detected
    terminfo_set_if_empty(tui, kTerm_set_lr_margin, "\x1b[%i%p1%d;%p2%ds");

#ifdef MSWIN
    // XXX: workaround libuv implicit LF => CRLF conversion. #10558
    terminfo_set_str(tui, kTerm_cursor_down, "\x1b[B");
#endif
  } else if (rxvt) {
    // 2017-04 terminfo.src lacks these.  Unicode rxvt has them.
    terminfo_set_if_empty(tui, kTerm_enter_italics_mode, "\x1b[3m");
    terminfo_set_if_empty(tui, kTerm_to_status_line, "\x1b]2");
    terminfo_set_if_empty(tui, kTerm_from_status_line, "\x07");
    // 2017-04 terminfo.src has older control sequences.
    terminfo_set_str(tui, kTerm_enter_ca_mode, "\x1b[?1049h");
    terminfo_set_str(tui, kTerm_exit_ca_mode, "\x1b[?1049l");
    // rxvt-unicode has a default steady block cursor, though there's an option
    // to initialize it with an underline https://cvs.schmorp.de/rxvt-unicode/src/init.C?revision=1.351&view=markup#l727
    // \x1b[0 q doesn't work because it makes it a blinking block https://cvs.schmorp.de/rxvt-unicode/src/command.C?revision=1.605&view=markup#l4122
    // We can't really account for that, so just set it to steady block and hope for the best.
    terminfo_set_str(tui, kTerm_reset_cursor_style, "\x1b[2 q");
    terminfo_set_str(tui, kTerm_set_cursor_style, "\x1b[%p1%d q");
  } else if (screen) {
    // per the screen manual; 2017-04 terminfo.src lacks these.
    terminfo_set_if_empty(tui, kTerm_to_status_line, "\x1b_");
    terminfo_set_if_empty(tui, kTerm_from_status_line, "\x1b\\");
  } else if (tmux) {
    terminfo_set_if_empty(tui, kTerm_to_status_line, "\x1b_");
    terminfo_set_if_empty(tui, kTerm_from_status_line, "\x1b\\");
    terminfo_set_if_empty(tui, kTerm_enter_italics_mode, "\x1b[3m");
  } else if (terminfo_is_term_family(term, "interix")) {
    // 2017-04 terminfo.src lacks this.
    terminfo_set_if_empty(tui, kTerm_carriage_return, "\x0d");
  } else if (linuxvt) {
    terminfo_set_if_empty(tui, kTerm_parm_up_cursor, "\x1b[%p1%dA");
    terminfo_set_if_empty(tui, kTerm_parm_down_cursor, "\x1b[%p1%dB");
    terminfo_set_if_empty(tui, kTerm_parm_right_cursor, "\x1b[%p1%dC");
    terminfo_set_if_empty(tui, kTerm_parm_left_cursor, "\x1b[%p1%dD");
  } else if (putty) {
    // No bugs in the vanilla terminfo for our purposes.
  } else if (iterm) {
    // 2017-04 terminfo.src has older control sequences.
    terminfo_set_str(tui, kTerm_enter_ca_mode, "\x1b[?1049h");
    terminfo_set_str(tui, kTerm_exit_ca_mode, "\x1b[?1049l");
    // 2017-04 terminfo.src lacks these.
    terminfo_set_if_empty(tui, kTerm_enter_italics_mode, "\x1b[3m");
  } else if (st) {
    // No bugs in the vanilla terminfo for our purposes.
  }

// At this time (2017-07-12) it seems like all terminals that support 256
// color codes can use semicolons in the terminal code and be fine.
// However, this is not correct according to the spec. So to reward those
// terminals that also support colons, we output the code that way on these
// specific ones.

// using colons like ISO 8613-6:1994/ITU T.416:1993 says.
#define XTERM_SETAF_256_COLON \
  "\x1b[%?%p1%{8}%<%t3%p1%d%e%p1%{16}%<%t9%p1%{8}%-%d%e38:5:%p1%d%;m"
#define XTERM_SETAB_256_COLON \
  "\x1b[%?%p1%{8}%<%t4%p1%d%e%p1%{16}%<%t10%p1%{8}%-%d%e48:5:%p1%d%;m"

#define XTERM_SETAF_256 \
  "\x1b[%?%p1%{8}%<%t3%p1%d%e%p1%{16}%<%t9%p1%{8}%-%d%e38;5;%p1%d%;m"
#define XTERM_SETAB_256 \
  "\x1b[%?%p1%{8}%<%t4%p1%d%e%p1%{16}%<%t10%p1%{8}%-%d%e48;5;%p1%d%;m"
#define XTERM_SETAF_16 \
  "\x1b[%?%p1%{8}%<%t3%p1%d%e%p1%{16}%<%t9%p1%{8}%-%d%e39%;m"
#define XTERM_SETAB_16 \
  "\x1b[%?%p1%{8}%<%t4%p1%d%e%p1%{16}%<%t10%p1%{8}%-%d%e39%;m"

  // Terminals with 256-colour SGR support despite what terminfo says.
  if (tui->ti.max_colors < 256) {
    // See http://fedoraproject.org/wiki/Features/256_Color_Terminals
    if (true_xterm || iterm || iterm_pretending_xterm) {
      tui->ti.max_colors = 256;
      terminfo_set_str(tui, kTerm_set_a_foreground, XTERM_SETAF_256_COLON);
      terminfo_set_str(tui, kTerm_set_a_background, XTERM_SETAB_256_COLON);
    } else if (konsolev || xterm || gnome || rxvt || st || putty
               || linuxvt  // Linux 4.8+ supports 256-colour SGR.
               || mate_pretending_xterm || gnome_pretending_xterm
               || tmux
               || (colorterm && strstr(colorterm, "256"))
               || (term && strstr(term, "256"))) {
      tui->ti.max_colors = 256;
      terminfo_set_str(tui, kTerm_set_a_foreground, XTERM_SETAF_256);
      terminfo_set_str(tui, kTerm_set_a_background, XTERM_SETAB_256);
    }
  }
  // Terminals with 16-colour SGR support despite what terminfo says.
  if (tui->ti.max_colors < 16) {
    if (colorterm) {
      tui->ti.max_colors = 16;
      terminfo_set_if_empty(tui, kTerm_set_a_foreground, XTERM_SETAF_16);
      terminfo_set_if_empty(tui, kTerm_set_a_background, XTERM_SETAB_16);
    }
  }

  // Blacklist of terminals that cannot be trusted to report DECSCUSR support.
  if ((st || (vte_version != 0 && vte_version < 3900) || konsolev)) {
    tui->ti.defs[kTerm_reset_cursor_style] = NULL;
  }

  // Dickey ncurses terminfo includes Ss/Se capabilities since 2011-07-14. So
  // adding them to terminal types, that have such control sequences but lack
  // the correct terminfo entries, is a fixup, not an augmentation.
  // DECSCUSR (cursor shape) is widely supported.
  // https://github.com/gnachman/iTerm2/pull/92
  if (!bsdvt
      && (putty         // per MinTTY 0.4.3-1 release notes from 2009
          // per https://chromium.googlesource.com/apps/libapps/+/a5fb83c190aa9d74f4a9bca233dac6be2664e9e9/hterm/doc/ControlSequences.md
          || hterm
          // per https://bugzilla.gnome.org/show_bug.cgi?id=720821
          || vte_version
          || konsolev   // #9364
          || tmux       // per tmux manual page
          // https://lists.gnu.org/archive/html/screen-devel/2013-03/msg00000.html
          || screen
          || st         // #7641
          // https://github.com/gnachman/iTerm2/pull/651
          || iterm || iterm_pretending_xterm
          || teraterm   // per TeraTerm "Supported Control Functions" doco
          || alacritty  // https://github.com/jwilm/alacritty/pull/608
          || cygwin
          || foot
          || kitty      // https://github.com/kovidgoyal/kitty/pull/9929
          || ghostty    // https://github.com/ghostty-org/ghostty/pull/12487
          // Some linux-type terminals implement the xterm extension.
          // Example: console-terminal-emulator from the nosh toolset.
          || (linuxvt
              && (xterm_version || colorterm)))) {
    terminfo_set_str(tui, kTerm_set_cursor_style, "\x1b[%p1%d q");
    terminfo_set_str(tui, kTerm_reset_cursor_style, "\x1b[0 q");
  } else if (linuxvt) {
    // Linux uses an idiosyncratic escape code to set the cursor shape and
    // does not support DECSCUSR.
    // See http://linuxgazette.net/137/anonymous.html for more info
    terminfo_set_str(tui, kTerm_set_cursor_style,
                     "\x1b[?"
                     "%?"
                     // The parameter passed to Ss is the DECSCUSR parameter, so the
                     // terminal capability has to translate into the Linux idiosyncratic
                     // parameter.
                     //
                     // linuxvt only supports block and underline. It is also only
                     // possible to have a steady block (no steady underline)
                     "%p1%{2}%<" "%t%{8}"       // blink block
                     "%e%p1%{2}%=" "%t%{112}"   // steady block
                     "%e%p1%{3}%=" "%t%{4}"     // blink underline (set to half block)
                     "%e%p1%{4}%=" "%t%{4}"     // steady underline
                     "%e%p1%{5}%=" "%t%{2}"     // blink bar (set to underline)
                     "%e%p1%{6}%=" "%t%{2}"     // steady bar
                     "%e%{0}"                   // anything else
                     "%;" "%dc");
    terminfo_set_str(tui, kTerm_reset_cursor_style, "\x1b[?c");
  } else if (!bsdvt && xterm) {
    terminfo_set_if_empty(tui, kTerm_set_cursor_style, "\x1b[%p1%d q");
    // xterm has a configurable cursor, but the default is 2, and 0 doesn't
    // reset to default. #41047
    terminfo_set_if_empty(tui, kTerm_reset_cursor_style, "\x1b[2 q");
  }

  xfree(xterm_version);
}

/// This adds stuff that is not in standard terminfo.
static void augment_terminfo(TUIData *tui, const char *term, int vte_version, int konsolev,
                             const char *weztermv, bool iterm_env, bool nsterm)
{
  char *xterm_version = os_getenv("XTERM_VERSION");
  bool xterm = terminfo_is_term_family(term, "xterm")
               // Treat Terminal.app as generic xterm-like, for now.
               || nsterm;
  bool hterm = terminfo_is_term_family(term, "hterm");
  bool bsdvt = terminfo_is_bsd_console(term);
  bool dtterm = terminfo_is_term_family(term, "dtterm");
  bool rxvt = terminfo_is_term_family(term, "rxvt");
  bool teraterm = terminfo_is_term_family(term, "teraterm");
  bool putty = terminfo_is_term_family(term, "putty");
  bool screen = terminfo_is_term_family(term, "screen");
  bool tmux = terminfo_is_term_family(term, "tmux") || os_env_exists("TMUX", true);
  bool st = terminfo_is_term_family(term, "st");
  bool iterm = terminfo_is_term_family(term, "iterm")
               || terminfo_is_term_family(term, "iterm2")
               || terminfo_is_term_family(term, "iTerm.app")
               || terminfo_is_term_family(term, "iTerm2.app");
  bool alacritty = terminfo_is_term_family(term, "alacritty");
  bool kitty = terminfo_is_term_family(term, "xterm-kitty");
  // None of the following work over SSH; see :help TERM .
  bool iterm_pretending_xterm = xterm && iterm_env;

  bool true_xterm = xterm && !!xterm_version && !bsdvt;

  // Only define this capability for terminal types that we know understand it.
  if (dtterm         // originated this extension
      || xterm       // per xterm ctlseqs doco
      || konsolev    // per commentary in VT102Emulation.cpp
      || teraterm    // per TeraTerm "Supported Control Functions" doco
      || rxvt) {     // per command.C
    tui->can_resize_screen = true;
  }

  if (putty || xterm || hterm || rxvt) {
    tui->terminfo_ext.reset_scroll_region = "\x1b[r";
  }

  // It should be pretty safe to always enable this, as terminals will ignore
  // unrecognised SGR numbers.
  tui->terminfo_ext.enter_altfont_mode = "\x1b[11m";

  // Dickey ncurses terminfo does not include the setrgbf and setrgbb
  // capabilities, proposed by Rüdiger Sonderfeld on 2013-10-15.  Adding
  // them here when terminfo lacks them is an augmentation, not a fixup.
  // https://github.com/termstandard/colors

  // At this time (2017-07-12) it seems like all terminals that support rgb
  // color codes can use semicolons in the terminal code and be fine.
  // However, this is not correct according to the spec. So to reward those
  // terminals that also support colons, we output the code that way on these
  // specific ones.

  // can use colons like ISO 8613-6:1994/ITU T.416:1993 says.
  bool has_colon_rgb = !tmux && !screen
                       && !vte_version  // VTE colon-support has a big memory leak. #7573
                       && (iterm || iterm_pretending_xterm  // per VT100Terminal.m
                           // per http://invisible-island.net/xterm/xterm.log.html#xterm_282
                           || true_xterm);

  if (tui->ti.defs[kTerm_set_rgb_foreground] == NULL) {
    if (has_colon_rgb) {
      tui->ti.defs[kTerm_set_rgb_foreground] = "\x1b[38:2:%p1%d:%p2%d:%p3%dm";
    } else {
      tui->ti.defs[kTerm_set_rgb_foreground] = "\x1b[38;2;%p1%d;%p2%d;%p3%dm";
    }
  }
  if (tui->ti.defs[kTerm_set_rgb_background] == NULL) {
    if (has_colon_rgb) {
      tui->ti.defs[kTerm_set_rgb_background] = "\x1b[48:2:%p1%d:%p2%d:%p3%dm";
    } else {
      tui->ti.defs[kTerm_set_rgb_background] = "\x1b[48;2;%p1%d;%p2%d;%p3%dm";
    }
  }

  if (tui->ti.defs[kTerm_set_cursor_color] == NULL) {
    if (iterm || iterm_pretending_xterm) {
      // FIXME: Bypassing tmux like this affects the cursor colour globally, in
      // all panes, which is not particularly desirable.  A better approach
      // would use a tmux control sequence and an extra if(screen) test.
      tui->ti.defs[kTerm_set_cursor_color] = TMUX_WRAP(tmux, "\033]Pl%p1%06x\033\\");
    } else if ((xterm || hterm || rxvt || tmux || alacritty || st)
               && (vte_version == 0 || vte_version >= 3900)) {
      // Supported in urxvt, newer VTE.
      // Supported in st, but currently missing in ncurses definitions. #32217
      tui->ti.defs[kTerm_set_cursor_color] = "\033]12;%p1%s\007";
    }
  }
  if (tui->ti.defs[kTerm_set_cursor_color] != NULL) {
    // Some terminals supporting cursor color changing specify their Cs
    // capability to take a string parameter. Others take a numeric parameter.
    // If and only if the format string contains `%s` we assume a string
    // parameter. #20628
    tui->set_cursor_color_as_str = strstr(tui->ti.defs[kTerm_set_cursor_color], "%s") != NULL;

    terminfo_set_if_empty(tui, kTerm_reset_cursor_color, "\x1b]112\x07");
  }

  if (tui->ti.defs[kTerm_to_status_line] != NULL && tui->ti.defs[kTerm_from_status_line] != NULL) {
    tui->can_set_title = true;
  }

  // For urxvt send BOTH xterm and old urxvt sequences. #8695
  tui->terminfo_ext.enable_focus_reporting =
    rxvt
    ? "\x1b[?1004h\x1b]777;focus;on\x7"
    : "\x1b[?1004h";
  tui->terminfo_ext.disable_focus_reporting =
    rxvt ? "\x1b[?1004l\x1b]777;focus;off\x7" : "\x1b[?1004l";

  // Extended underline.
  // terminfo will have Smulx for this (but no support for colors yet).
  if (tui->ti.defs[kTerm_set_underline_style] == NULL) {
    if (vte_version >= 5102 || konsolev >= 221170
        || tui->ti.Su || (weztermv != NULL && strcmp(weztermv, "20210203-095643") > 0)) {
      tui_enable_extended_underline(tui);
    }
  } else {
    tui_enable_extended_underline(tui);
  }

  if (kitty || (vte_version != 0 && vte_version < 5400)) {
    // Never use modifyOtherKeys in kitty if kitty keyboard protocol query fails.
    // Also don't emit the sequence to enable modifyOtherKeys in old VTE versions.
    tui->input.key_encoding = kKeyEncodingLegacy;
  } else {
    // Fallback to Xterm's modifyOtherKeys if terminal does not support the
    // Kitty keyboard protocol. We don't actually enable the key encoding here
    // though: it won't be enabled until the terminal responds to our query for
    // kitty keyboard support.
    tui->input.key_encoding = kKeyEncodingXterm;
  }

  xfree(xterm_version);
}

static bool should_invisible(TUIData *tui)
{
  return tui->busy || tui->want_invisible || tui->smooth_anim_active;
}

/// Flushes the rendered buffer to the TTY.
///
/// @see tui_flush
static void flush_buf(TUIData *tui, FlushBufFinish finish)
  FUNC_ATTR_NONNULL_ALL
{
  bool should_be_invisible = should_invisible(tui);

  // Nothing to flush unless a final flush must end an active synchronized update.
  if (tui->bufpos <= 0 && tui->is_invisible == should_be_invisible
      && !(finish == kFlushBufFinal && tui->sync_output_active)) {
    return;
  }

  uv_write_t req;
  uv_buf_t bufs[3];
  char pre[32];
  char post[32];
  size_t pre_len = 0;
  size_t post_len = 0;
  TPVAR null_params[9] = { 0 };

  // Begin flushing output. If 'termsync' is set and the terminal supports synchronized
  // output, begin synchronized update.
  if (!tui->sync_output_active && tui->sync_output && tui->has_sync_mode) {
    static const char sync_start[] = "\x1b[?2026h";
    memcpy(pre, sync_start, sizeof sync_start);
    pre_len += sizeof sync_start - 1;
    tui->sync_output_active = true;
  } else if (!tui->sync_output_active && !tui->is_invisible) {
    // Otherwise, hide the cursor to avoid cursor jumping.
    tui->is_invisible = true;

    // TODO(bfredl): zero-param terminfo strings should be pre-filtered so we can just
    // return a cached string here
    const char *str = tui->ti.defs[kTerm_cursor_invisible];
    if (str != NULL) {
      pre_len += terminfo_fmt(pre + pre_len, pre + sizeof(pre), str, null_params);
    }
  }

  // End synchronized update on the final flush.
  if (finish == kFlushBufFinal && tui->sync_output_active) {
    static const char sync_end[] = "\x1b[?2026l";
    memcpy(post, sync_end, sizeof sync_end);
    post_len += sizeof sync_end - 1;
    tui->sync_output_active = false;
  }

  // Once synchronized output has ended, or when it was not active, make the cursor
  // visible or invisible according to the current TUI state.
  if (!tui->sync_output_active) {
    const char *str = NULL;
    if (tui->is_invisible && !should_be_invisible) {
      str = tui->ti.defs[kTerm_cursor_normal];
      tui->is_invisible = false;
    } else if (!tui->is_invisible && should_be_invisible) {
      str = tui->ti.defs[kTerm_cursor_invisible];
      tui->is_invisible = true;
    }
    if (str != NULL) {
      post_len += terminfo_fmt(post + post_len, post + sizeof(post), str, null_params);
    }
  }

  bufs[0].base = pre;
  bufs[0].len = UV_BUF_LEN(pre_len);

  bufs[1].base = tui->buf_to_flush != NULL ? tui->buf_to_flush : tui->buf;
  bufs[1].len = UV_BUF_LEN(tui->bufpos);

  bufs[2].base = post;
  bufs[2].len = UV_BUF_LEN(post_len);

  if (tui->screenshot) {
    for (size_t i = 0; i < ARRAY_SIZE(bufs); i++) {
      kv_concat_len(*tui->screenshot, bufs[i].base, bufs[i].len);
    }
  } else {
    unsigned nbufs = ARRAY_SIZE(bufs);
    while (nbufs > 0 && bufs[nbufs - 1].len == 0) {
      nbufs--;  // Trim trailing zero-length buffers. https://github.com/libuv/libuv/issues/5182
    }
    if (nbufs > 0) {
      int ret = uv_write(&req, (uv_stream_t *)&tui->output_handle, bufs, nbufs, NULL);
      if (ret) {
        ELOG("uv_write failed: %s", uv_strerror(ret));
      }
      uv_run(&tui->write_loop, UV_RUN_DEFAULT);
    }
  }
  tui->buf_to_flush = NULL;
  tui->bufpos = 0;
}

/// Try to get "kbs" code from stty because "the terminfo kbs entry is extremely
/// unreliable." (Vim, Bash, and tmux also do this.)
/// On Windows, use 0x7f as Backspace if VT input has been enabled by stream_init().
///
/// @see tmux/tty-keys.c fe4e9470bb504357d073320f5d305b22663ee3fd
/// @see https://bugzilla.redhat.com/show_bug.cgi?id=142659
/// @see https://github.com/microsoft/terminal/issues/4949
static const char *tui_get_stty_erase(TermInput *input)
{
  static char stty_erase[2] = { 0 };
#ifdef HAVE_TERMIOS_H
  struct termios t;
  if (tcgetattr(input->in_fd, &t) != -1) {
    stty_erase[0] = (char)t.c_cc[VERASE];
    stty_erase[1] = NUL;
    DLOG("stty/termios:erase=%s", stty_erase);
  }
#elif defined(MSWIN)
  DWORD dwMode;
  if (((uv_handle_t *)&input->read_stream.s.uv)->type == UV_TTY
      && GetConsoleMode(input->read_stream.s.uv.tty.handle, &dwMode)
      && (dwMode & ENABLE_VIRTUAL_TERMINAL_INPUT)) {
    stty_erase[0] = '\x7f';
    stty_erase[1] = NUL;
  }
#endif
  return stty_erase;
}

/// libtermkey hook to override terminfo entries.
/// @see TermInput.tk_ti_hook_fn
static const char *tui_tk_ti_getstr(const char *name, const char *value, void *data)
{
  TermInput *input = data;
  static const char *stty_erase = NULL;
  if (stty_erase == NULL) {
    stty_erase = tui_get_stty_erase(input);
  }

  if (strequal(name, "key_backspace")) {
    DLOG("libtermkey:kbs=%s", value);
    if (stty_erase[0] != 0) {
      return stty_erase;
    }
  } else if (strequal(name, "key_dc")) {
    DLOG("libtermkey:kdch1=%s", value);
    // Vim: "If <BS> and <DEL> are now the same, redefine <DEL>."
    if (value != NULL && value != (char *)-1 && strequal(stty_erase, value)) {
      return stty_erase[0] == DEL ? CTRL_H_STR : DEL_STR;
    }
  } else if (strequal(name, "key_mouse")) {
    DLOG("libtermkey:kmous=%s", value);
    // If key_mouse is found, libtermkey uses its terminfo driver (driver-ti.c)
    // for mouse input, which by accident only supports X10 protocol.
    // Force libtermkey to fallback to its CSI driver (driver-csi.c). #7948
    return NULL;
  }

  return value;
}
