// VT220/xterm-like terminal emulator.
// Powered by libghostty https://ghostty.org
//
// Keys are encoded into byte streams that must be fed back to the master fd.
//
// Nvim buffers are used as the display mechanism for both the visible screen
// and the scrollback buffer.
//
// libghostty owns the terminal screen and scrollback contents. Nvim buffers
// mirror Ghostty's screen and the visible slice of Ghostty's history so
// scrollback remains a normal buffer.
//
// The terminal->nvim synchronization is performed in intervals of 10 milliseconds,
// to minimize screen updates when receiving large bursts of data.
//
// This module is decoupled from the processes that normally feed it data, so
// it's possible to use it as a general purpose console buffer (possibly as a
// log/display mechanism for nvim in the future)
//
// Inspired by: vimshell http://www.wana.at/vimshell
//              Conque https://code.google.com/p/conque
// Some code from pangoterm http://www.leonerd.org.uk/code/pangoterm

#include <assert.h>
#include <ghostty/vt.h>
#include <limits.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "klib/kvec.h"
#include "nvim/api/private/helpers.h"
#include "nvim/ascii_defs.h"
#include "nvim/autocmd.h"
#include "nvim/autocmd_defs.h"
#include "nvim/buffer.h"
#include "nvim/buffer_defs.h"
#include "nvim/change.h"
#include "nvim/channel.h"
#include "nvim/channel_defs.h"
#include "nvim/context.h"
#include "nvim/cursor.h"
#include "nvim/cursor_shape.h"
#include "nvim/drawline.h"
#include "nvim/drawscreen.h"
#include "nvim/errors.h"
#include "nvim/eval.h"
#include "nvim/eval/typval.h"
#include "nvim/eval/typval_defs.h"
#include "nvim/eval/vars.h"
#include "nvim/event/defs.h"
#include "nvim/event/loop.h"
#include "nvim/event/multiqueue.h"
#include "nvim/event/time.h"
#include "nvim/ex_docmd.h"
#include "nvim/globals.h"
#include "nvim/grid.h"
#include "nvim/highlight.h"
#include "nvim/highlight_defs.h"
#include "nvim/highlight_group.h"
#include "nvim/input.h"
#include "nvim/input_cmdatom.h"
#include "nvim/keycodes.h"
#include "nvim/macros_defs.h"
#include "nvim/main.h"
#include "nvim/map_defs.h"
#include "nvim/mark.h"
#include "nvim/mbyte.h"
#include "nvim/memline.h"
#include "nvim/memory.h"
#include "nvim/mouse.h"
#include "nvim/move.h"
#include "nvim/msgpack_rpc/channel_defs.h"
#include "nvim/normal.h"
#include "nvim/normal_defs.h"
#include "nvim/ops.h"
#include "nvim/option.h"
#include "nvim/option_defs.h"
#include "nvim/option_vars.h"
#include "nvim/optionstr.h"
#include "nvim/plines.h"
#include "nvim/pos_defs.h"
#include "nvim/state.h"
#include "nvim/state_defs.h"
#include "nvim/strings.h"
#include "nvim/terminal.h"
#include "nvim/types_defs.h"
#include "nvim/ui.h"
#include "nvim/vim_defs.h"
#include "nvim/window.h"

typedef struct {
  VimState state;
  Terminal *term;
  int save_rd;          ///< saved value of RedrawingDisabled
  bool close;
  bool got_bsl;         ///< if the last input was <C-\>
  bool got_bsl_o;       ///< if left terminal mode with <c-\><c-o>
  bool cursor_visible;  ///< cursor's current visibility; ensures matched busy_start/stop UI events

  // These fields remember the prior values of window options before entering terminal mode.
  // Valid only when save_curwin_handle != 0.
  handle_T save_curwin_handle;
  bool save_w_p_cul;
  char *save_w_p_culopt;
  uint8_t save_w_p_culopt_flags;
  int save_w_p_cuc;
  OptInt save_w_p_so;
  OptInt save_w_p_siso;
} TerminalState;

typedef struct {
  int16_t idx;  ///< Palette index + 1, or 0 if the color isn't indexed.
  int rgb;      ///< RGB value, or -1 for the default color.
} TerminalColorAttrs;

typedef enum {
  kTermRequestTerminatorBel = 0,
  kTermRequestTerminatorSt,
} TermRequestTerminator;

/// The Ghostty cells at the start of a window's top line and under its cursor.
typedef struct {
  handle_T win;
  GhosttyTrackedGridRef topline;
  GhosttyTrackedGridRef cursor;
} TerminalViewAnchor;

typedef kvec_t(TerminalViewAnchor) TerminalViewAnchors;

#include "terminal.c.generated.h"

// Delay for refreshing the terminal buffer after receiving updates. Improves
// performance when receiving large bursts of data.
#define REFRESH_DELAY 10

#define TEXTBUF_SIZE 0x1fff

// Boundaries of the OSC, DCS and APC strings reported to TermRequest.
#define TERMREQUEST_START (GHOSTTY_TERMINAL_BOUNDARY_OSC_START | GHOSTTY_TERMINAL_BOUNDARY_DCS_START \
                           | GHOSTTY_TERMINAL_BOUNDARY_APC_START)
#define TERMREQUEST_END (GHOSTTY_TERMINAL_BOUNDARY_OSC_END | GHOSTTY_TERMINAL_BOUNDARY_DCS_END \
                         | GHOSTTY_TERMINAL_BOUNDARY_APC_END)

// Whether to include OSC 52/clipboard support in Ghostty's DA1 response. Functional tests
// toggle this to force the runtime OSC 52 detection path to fall back to XTGETTCAP.
DLLEXPORT int terminal_da_clipboard = 1;

static TimeWatcher refresh_timer;
static bool refresh_pending = false;

struct terminal {
  TerminalOptions opts;  // options passed to terminal_alloc()
  GhosttyTerminal ghostty;
  int width, height;  ///< Size of the Ghostty terminal.
  GhosttyRenderState ghostty_render_state;
  GhosttyRenderStateRowIterator ghostty_render_row_iterator;
  GhosttyRenderStateRowCells ghostty_render_row_cells;
  GhosttyKeyEncoder ghostty_key_encoder;
  GhosttyKeyEvent ghostty_key_event;
  GhosttyMouseEncoder ghostty_mouse_encoder;
  GhosttyMouseEvent ghostty_mouse_event;
  unsigned ghostty_mouse_buttons;  ///< Held buttons, with bit N set for GhosttyMouseButton N.
  unsigned ghostty_mouse_modes;  ///< Mouse modes last applied to the mouse encoder.
  // Buffer used to fetch Ghostty rows.
  char textbuf[TEXTBUF_SIZE];

  /// First active row and cursor row at the previous refresh, see
  /// count_dropped_rows().
  struct {
    GhosttyTrackedGridRef ref;
    size_t row;  ///< Screen row when it was set.
  } scrollback_anchors[2];
  size_t scrollback_rows;          ///< Ghostty history rows mirrored in the nvim buffer.

  // buf_T instance that acts as a "drawing surface" for the terminal.
  // we can't store a direct reference to the buffer because the
  // refresh_timer_cb may be called after the buffer was freed, and there's
  // no way to know if the memory was reused.
  handle_T buf_handle;
  bool in_altscreen;
  // program suspended
  bool suspended;
  // program exited
  bool closed;
  // when true, the terminal's destruction is already enqueued.
  bool destroy;

  // some terminal properties
  int invalid_start, invalid_end;   // invalid rows in Ghostty screen
  struct {
    int row, col;
    GhosttyCursorStyle shape;
    bool visible;  ///< Terminal wants to show cursor.
                   ///< `TerminalState.cursor_visible` indicates whether it is actually shown.
    bool blink;
  } cursor;

  struct {
    bool resize;          ///< pending width/height
    uint16_t width, height;  ///< Size to resize the Ghostty terminal to.
    bool cursor;          ///< pending cursor shape or blink change
    StringBuilder *send;  ///< When there is a pending TermRequest autocommand, block and store input.
    MultiQueue *events;   ///< Events waiting for refresh.
  } pending;

  bool streamed_paste;  ///< Streamed pasting
  bool synchronized_output;  ///< Mode 2026: suppress redraws until end of synchronized update
  bool sync_flush_pending;   ///< Set when mode 2026 ends; triggers immediate buffer refresh

  bool color_set[16];

  StringBuilder termrequest_buffer;  ///< Growable array containing unfinished request sequence
  bool termrequest_active;  ///< Inside an OSC, DCS or APC string collected in termrequest_buffer.

  size_t refcount;                  // reference count
};

static Set(ptr_t) invalidated_terminals = SET_INIT;

static void emit_termrequest(void **argv)
{
  handle_T buf_handle = (handle_T)(intptr_t)argv[0];
  char *sequence = argv[1];
  size_t sequence_length = (size_t)argv[2];
  StringBuilder *pending_send = argv[3];
  GhosttyTrackedGridRef cursor_ref = argv[4];
  bool altscreen = (bool)(intptr_t)argv[5];
  TermRequestTerminator terminator = (TermRequestTerminator)(intptr_t)argv[6];

  buf_T *buf = handle_get_buffer(buf_handle);
  if (!buf || buf->terminal == NULL) {  // Terminal already closed.
    xfree(sequence);
    ghostty_tracked_grid_ref_free(cursor_ref);
    kv_destroy(*pending_send);
    xfree(pending_send);
    return;
  }
  Terminal *term = buf->terminal;

  refresh_terminal(term);

  // Buffer lines mirror the primary screen, with the alternate screen below the primary history.
  // Line 0 if the cell is no longer in the buffer: pruned, or its screen isn't shown.
  int64_t row = 0;
  GhosttyPointCoordinate pos = { 0 };
  if (altscreen == term->in_altscreen
      && ghostty_tracked_grid_ref_point(cursor_ref, GHOSTTY_POINT_TAG_SCREEN,
                                        &pos) == GHOSTTY_SUCCESS) {
    row = (int64_t)pos.y + 1 + (altscreen ? (int64_t)term->scrollback_rows : 0);
  }
  ghostty_tracked_grid_ref_free(cursor_ref);

  set_vim_var_string(VV_TERMREQUEST, sequence, (ptrdiff_t)sequence_length);

  MAXSIZE_TEMP_ARRAY(cursor, 2);
  ADD_C(cursor, INTEGER_OBJ(row));
  ADD_C(cursor, INTEGER_OBJ(pos.x));

  MAXSIZE_TEMP_DICT(data, 3);
  String termrequest = { .data = sequence, .size = sequence_length };
  PUT_C(data, "sequence", STRING_OBJ(termrequest));
  PUT_C(data, "cursor", ARRAY_OBJ(cursor));
  PUT_C(data, "terminator",
        terminator ==
        kTermRequestTerminatorBel ? STATIC_CSTR_AS_OBJ("\x07") : STATIC_CSTR_AS_OBJ("\x1b\\"));

  term->refcount++;
  apply_autocmds_group(EVENT_TERMREQUEST, NULL, NULL, true, AUGROUP_ALL, buf, curwin, NULL,
                       &DICT_OBJ(data), false);
  term->refcount--;
  xfree(sequence);

  StringBuilder *term_pending_send = term->pending.send;
  term->pending.send = NULL;
  if (kv_size(*pending_send)) {
    terminal_send(term, pending_send->items, pending_send->size);
    kv_destroy(*pending_send);
  }
  if (term_pending_send != pending_send) {
    term->pending.send = term_pending_send;
  }
  xfree(pending_send);

  // Terminal buffer closed during TermRequest in Normal mode: destroy the terminal.
  // In Terminal mode term->refcount should still be non-zero here.
  if (term->buf_handle == 0 && !term->refcount) {
    term->destroy = true;
    term->opts.close_cb(term->opts.data);
  }
}

static void schedule_termrequest(Terminal *term, TermRequestTerminator terminator)
{
  term->pending.send = xmalloc(sizeof(StringBuilder));
  kv_init(*term->pending.send);

  // Track the cursor cell, so emit_termrequest() finds its buffer line after rows were pruned.
  int row, col;
  get_cursor_pos(term, &row, &col);
  GhosttyPoint point = {
    .tag = GHOSTTY_POINT_TAG_ACTIVE,
    .value.coordinate = { .x = (uint16_t)col, .y = (uint32_t)row },
  };
  GhosttyTrackedGridRef cursor_ref = NULL;
  assert_ok(ghostty_terminal_grid_ref_track(term->ghostty, point, &cursor_ref));
  GhosttyTerminalScreen screen = GHOSTTY_TERMINAL_SCREEN_PRIMARY;
  assert_ok(ghostty_terminal_get(term->ghostty, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen));

  multiqueue_put(main_loop.events, emit_termrequest, (void *)(intptr_t)term->buf_handle,
                 xmemdup(term->termrequest_buffer.items, term->termrequest_buffer.size),
                 (void *)(intptr_t)term->termrequest_buffer.size, term->pending.send,
                 cursor_ref, (void *)(intptr_t)(screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE),
                 (void *)(intptr_t)terminator);
}

/// Appends string content from Ghostty's output to the pending TermRequest, if any.
static void termrequest_append(Terminal *term, const uint8_t *data, size_t len)
  FUNC_ATTR_NONNULL_ALL
{
  if (term->termrequest_active) {
    kv_concat_len(term->termrequest_buffer, (const char *)data, len);
  }
}

/// Handles a boundary reached by ghostty_terminal_vt_write_until().
///
/// @param data  The bytes Ghostty consumed, ending with the byte that reached the boundary.
static void termrequest_handle_stop(Terminal *term, const uint8_t *data,
                                    const GhosttyTerminalWriteStop *stop)
  FUNC_ATTR_NONNULL_ALL
{
  if ((stop->reached & TERMREQUEST_END) && term->termrequest_active) {
    // The byte that ended the string isn't part of it.
    termrequest_append(term, data, stop->consumed - 1);
    term->termrequest_active = false;
    // Ghostty discards cancelled and aborted strings, so only report the terminated ones.
    if (stop->end != GHOSTTY_TERMINAL_STRING_END_CANCELLED
        && stop->end != GHOSTTY_TERMINAL_STRING_END_ABORTED && has_event(EVENT_TERMREQUEST)) {
      schedule_termrequest(term, stop->end == GHOSTTY_TERMINAL_STRING_END_BEL
                           ? kTermRequestTerminatorBel : kTermRequestTerminatorSt);
    }
  }

  // An 8-bit introducer can end one string and start another, so check for a start too.
  char introducer = NUL;
  if (stop->reached & GHOSTTY_TERMINAL_BOUNDARY_OSC_START) {
    introducer = ']';
  } else if (stop->reached & GHOSTTY_TERMINAL_BOUNDARY_DCS_START) {
    introducer = 'P';
  } else if ((stop->reached & GHOSTTY_TERMINAL_BOUNDARY_APC_START)
             && (stop->byte == '_' || stop->byte == 0x9f)) {
    // SOS and PM strings also reach this boundary, but aren't requests.
    introducer = '_';
  }
  if (introducer != NUL) {
    term->termrequest_active = true;
    kv_size(term->termrequest_buffer) = 0;
    kv_push(term->termrequest_buffer, ESC);
    kv_push(term->termrequest_buffer, introducer);
  }
}

void terminal_init(void)
{
  time_watcher_init(&main_loop, &refresh_timer, NULL);
  // refresh_timer_cb will redraw the screen which can call vimscript
  refresh_timer.events = multiqueue_new_child(main_loop.events);
}

void terminal_teardown(void)
{
  time_watcher_stop(&refresh_timer);
  multiqueue_free(refresh_timer.events);
  time_watcher_close(&refresh_timer, NULL);
  set_destroy(ptr_t, &invalidated_terminals);
  // terminal_destroy might be called after terminal_teardown is invoked
  // make sure it is in an empty, valid state
  invalidated_terminals = (Set(ptr_t)) SET_INIT;
}

static void assert_ok(GhosttyResult res)
{
  if (res == GHOSTTY_OUT_OF_MEMORY) {
    preserve_exit(e_outofmem);  // Like xmalloc().
  }
  assert(res == GHOSTTY_SUCCESS);
}

static bool mode_enabled(Terminal *term, GhosttyMode mode)
  FUNC_ATTR_NONNULL_ALL
{
  GhosttyTerminalModeConfig config = { .mode = mode };
  assert_ok(ghostty_terminal_get(term->ghostty, GHOSTTY_TERMINAL_DATA_MODE, &config));
  return config.value;
}

/// Gets the current cursor position on Ghostty's active screen. Unlike "term->cursor", which is
/// updated with the buffer on refresh, this includes output that wasn't refreshed yet.
static void get_cursor_pos(Terminal *term, int *row, int *col)
  FUNC_ATTR_NONNULL_ALL
{
  uint16_t x = 0;
  uint16_t y = 0;
  assert_ok(ghostty_terminal_get(term->ghostty, GHOSTTY_TERMINAL_DATA_CURSOR_X, &x));
  assert_ok(ghostty_terminal_get(term->ghostty, GHOSTTY_TERMINAL_DATA_CURSOR_Y, &y));
  *row = (int)y;
  *col = (int)x;
}

/// Updates term->cursor from the render state. Falls back to the cursor position on the active
/// screen when the cursor isn't in the viewport.
static void fetch_cursor(Terminal *term)
  FUNC_ATTR_NONNULL_ALL
{
  GhosttyRenderStateCursor cursor = GHOSTTY_INIT_SIZED(GhosttyRenderStateCursor);
  assert_ok(ghostty_render_state_get(term->ghostty_render_state,
                                     GHOSTTY_RENDER_STATE_DATA_CURSOR,
                                     &cursor));

  if (cursor.viewport_has_value) {
    term->cursor.col = cursor.viewport_x;
    term->cursor.row = cursor.viewport_y;
  } else {
    get_cursor_pos(term, &term->cursor.row, &term->cursor.col);
  }
  if (term->cursor.blink != cursor.blinking || term->cursor.shape != cursor.visual_style) {
    term->pending.cursor = true;
  }
  term->cursor.visible = cursor.visible;
  term->cursor.blink = cursor.blinking;
  term->cursor.shape = cursor.visual_style;
}

static GhosttyCursorStyle default_cursor_style(void)
{
  switch (shape_table[SHAPE_IDX_TERM].shape) {
  case SHAPE_BLOCK:
    return GHOSTTY_CURSOR_STYLE_BLOCK;
  case SHAPE_HOR:
    return GHOSTTY_CURSOR_STYLE_UNDERLINE;
  case SHAPE_VER:
    return GHOSTTY_CURSOR_STYLE_BAR;
  }
  UNREACHABLE;
}

/// Sets the cursor Ghostty falls back to when the child resets it (DECSCUSR 0) from the terminal
/// mode of 'guicursor'.
static void update_default_cursor(Terminal *term)
  FUNC_ATTR_NONNULL_ALL
{
  GhosttyCursorStyle style = default_cursor_style();
  assert_ok(ghostty_terminal_set(term->ghostty,
                                 GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_STYLE,
                                 &style));

  bool blink = shape_table[SHAPE_IDX_TERM].blinkon != 0
               && shape_table[SHAPE_IDX_TERM].blinkoff != 0;
  assert_ok(ghostty_terminal_set(term->ghostty,
                                 GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_BLINK,
                                 &blink));
}

/// Applies a 'guicursor' change to all terminals.
void terminal_update_default_cursor_all(void)
{
  FOR_ALL_BUFFERS(buf) {
    if (buf->terminal) {
      update_default_cursor(buf->terminal);
      invalidate_terminal(buf->terminal, -1, -1);
    }
  }
}

static size_t get_history_rows(Terminal *term)
  FUNC_ATTR_NONNULL_ALL
{
  size_t rows = 0;
  assert_ok(ghostty_terminal_get(term->ghostty,
                                 GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS,
                                 &rows));
  return rows;
}

/// Sets the screen size of the mouse encoder. Mouse events are already in cell coordinates, so each
/// cell is 1x1.
static void set_mouse_encoder_size(Terminal *term, uint16_t width, uint16_t height)
  FUNC_ATTR_NONNULL_ALL
{
  GhosttyMouseEncoderSize size = {
    .size = sizeof(GhosttyMouseEncoderSize),
    .screen_width = MAX((uint32_t)width, 1U),
    .screen_height = MAX((uint32_t)height, 1U),
    .cell_width = 1,
    .cell_height = 1,
    .padding_top = 0,
    .padding_bottom = 0,
    .padding_right = 0,
    .padding_left = 0,
  };
  assert_ok(ghostty_mouse_encoder_set(term->ghostty_mouse_encoder, GHOSTTY_MOUSE_ENCODER_OPT_SIZE,
                                      &size));
}

static void sync_mouse_encoder(Terminal *term)
  FUNC_ATTR_NONNULL_ALL
{
  const GhosttyMode mouse_modes[] = {
    GHOSTTY_MODE_MOUSE_EVENT_X10, GHOSTTY_MODE_MOUSE_EVENT_NORMAL, GHOSTTY_MODE_MOUSE_EVENT_BUTTON,
    GHOSTTY_MODE_MOUSE_EVENT_ANY, GHOSTTY_MODE_MOUSE_FORMAT_UTF8, GHOSTTY_MODE_MOUSE_FORMAT_SGR,
    GHOSTTY_MODE_MOUSE_FORMAT_URXVT, GHOSTTY_MODE_MOUSE_FORMAT_SGR_PIXELS,
  };
  unsigned modes = 0;
  for (size_t i = 0; i < ARRAY_SIZE(mouse_modes); i++) {
    modes |= (unsigned)mode_enabled(term, mouse_modes[i]) << i;
  }
  if (modes == term->ghostty_mouse_modes) {
    return;
  }
  term->ghostty_mouse_modes = modes;

  // This resets motion deduplication, so call it only when mouse modes changed.
  assert_ok(ghostty_mouse_encoder_set_from_terminal(term->ghostty_mouse_encoder, term->ghostty));
}

/// Returns the held button to report in motion events, or GHOSTTY_MOUSE_BUTTON_UNKNOWN if none is.
static GhosttyMouseButton held_mouse_button(Terminal *term)
  FUNC_ATTR_NONNULL_ALL
{
  // Like xterm, report the held button with the lowest X11 button number.
  static const GhosttyMouseButton buttons[] = {
    GHOSTTY_MOUSE_BUTTON_LEFT, GHOSTTY_MOUSE_BUTTON_MIDDLE, GHOSTTY_MOUSE_BUTTON_RIGHT,
    GHOSTTY_MOUSE_BUTTON_EIGHT, GHOSTTY_MOUSE_BUTTON_NINE, GHOSTTY_MOUSE_BUTTON_TEN,
    GHOSTTY_MOUSE_BUTTON_ELEVEN,
  };
  for (size_t i = 0; i < ARRAY_SIZE(buttons); i++) {
    if (term->ghostty_mouse_buttons & (1U << buttons[i])) {
      return buttons[i];
    }
  }
  return GHOSTTY_MOUSE_BUTTON_UNKNOWN;
}

// public API {{{

/// Allocates a terminal instance and initializes terminal properties.
///
/// The PTY process (TerminalOptions.data) was already started by jobstart(),
/// via ex_terminal() or the term:// BufReadCmd.
///
/// @param buf Buffer used for presentation of the terminal.
/// @param opts PTY process channel, various terminal properties and callbacks.
///
/// @return the terminal instance.
Terminal *terminal_alloc(buf_T *buf, TerminalOptions opts)
  FUNC_ATTR_NONNULL_ALL
{
  // If win has zero size (hidden float, 'cmdheight'), use the pty_proc_init() default.
  opts.width = opts.width ? opts.width : 80;
  opts.height = opts.height ? opts.height : 24;

  // Create a new terminal instance and configure it
  Terminal *term = xcalloc(1, sizeof(Terminal));
  term->opts = opts;

  // Associate the terminal instance with the new buffer
  term->buf_handle = buf->handle;
  buf->terminal = term;
  // Create Ghostty
  assert_ok(ghostty_terminal_new(NULL, &term->ghostty, opts.width, opts.height));
  term->width = opts.width;
  term->height = opts.height;
  // The real limit is set after TermOpen, which may change 'scrollback'.
  set_scrollback_limit(term, SB_MAX, false);
  for (size_t i = 0; i < ARRAY_SIZE(term->scrollback_anchors); i++) {
    GhosttyPoint point = { .tag = GHOSTTY_POINT_TAG_ACTIVE };
    assert_ok(ghostty_terminal_grid_ref_track(term->ghostty, point,
                                              &term->scrollback_anchors[i].ref));
  }
  set_scrollback_anchors(term);
  GhosttyTerminalModeConfig grapheme_cluster = {
    .mode = GHOSTTY_MODE_GRAPHEME_CLUSTER,
    .value = true,
  };
  // Set the reset default too, so a full reset (RIS) doesn't turn clustering off.
  assert_ok(ghostty_terminal_set(term->ghostty, GHOSTTY_TERMINAL_OPT_MODE_DEFAULT,
                                 &grapheme_cluster));
  terminal_update_colors(term);
  assert_ok(ghostty_render_state_new(NULL, &term->ghostty_render_state));
  assert_ok(ghostty_render_state_row_iterator_new(NULL,
                                                  &term->ghostty_render_row_iterator));
  assert_ok(ghostty_render_state_row_cells_new(NULL,
                                               &term->ghostty_render_row_cells));
  assert_ok(ghostty_terminal_set(term->ghostty, GHOSTTY_TERMINAL_OPT_USERDATA, term));

  // ghostty_terminal_set() takes option values as const void *, including
  // callback options. ISO C does not allow converting function pointers to
  // object pointers, so we briefly disable pedantic warnings.
#if defined(__GNUC__)
# pragma GCC diagnostic push
# pragma GCC diagnostic ignored "-Wpedantic"
#endif
  assert_ok(ghostty_terminal_set(term->ghostty, GHOSTTY_TERMINAL_OPT_WRITE_PTY,
                                 (const void *)on_pty_write));
  assert_ok(ghostty_terminal_set(term->ghostty, GHOSTTY_TERMINAL_OPT_BELL,
                                 (const void *)on_bell));
  assert_ok(ghostty_terminal_set(term->ghostty, GHOSTTY_TERMINAL_OPT_TITLE_CHANGED,
                                 (const void *)on_title_changed));
  assert_ok(ghostty_terminal_set(term->ghostty, GHOSTTY_TERMINAL_OPT_COLOR_SCHEME,
                                 (const void *)on_color_scheme_query));
  assert_ok(ghostty_terminal_set(term->ghostty, GHOSTTY_TERMINAL_OPT_DEVICE_ATTRIBUTES,
                                 (const void *)on_device_attributes_query));
  assert_ok(ghostty_terminal_set(term->ghostty, GHOSTTY_TERMINAL_OPT_RENDER_HOLD,
                                 (const void *)on_render_hold));
  assert_ok(ghostty_terminal_set(term->ghostty, GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE,
                                 (const void *)on_clipboard_write));
  assert_ok(ghostty_terminal_set(term->ghostty, GHOSTTY_TERMINAL_OPT_CLIPBOARD_READ,
                                 (const void *)on_clipboard_read));
  // Kitty graphics not supported, disable the protocol. #32189
  assert_ok(ghostty_terminal_set(term->ghostty, GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT,
                                 &(uint64_t){ 0 }));
#if defined(__GNUC__)
# pragma GCC diagnostic pop
#endif

  assert_ok(ghostty_key_encoder_new(NULL, &term->ghostty_key_encoder));
  assert_ok(ghostty_key_event_new(NULL, &term->ghostty_key_event));
  assert_ok(ghostty_mouse_encoder_new(NULL, &term->ghostty_mouse_encoder));
  assert_ok(ghostty_mouse_event_new(NULL, &term->ghostty_mouse_event));
  set_mouse_encoder_size(term, opts.width, opts.height);
  bool track_last_cell = true;
  assert_ok(ghostty_mouse_encoder_set(term->ghostty_mouse_encoder,
                                      GHOSTTY_MOUSE_ENCODER_OPT_TRACK_LAST_CELL,
                                      &track_last_cell));
  update_default_cursor(term);
  update_render_state(term);

  // Force an initial refresh so the buffer starts with one line per screen row.
  term->invalid_start = 0;
  term->invalid_end = opts.height;

  // Create a separate queue for events which need to wait for a terminal
  // refresh. We cannot reschedule events back onto the main queue because this
  // can create an infinite loop (#32753).
  // This queue is never processed directly: when the terminal is refreshed, all
  // events from this queue are copied back onto the main event queue.
  term->pending.events = multiqueue_new(NULL, NULL);

  if (!(buf->b_ml.ml_flags & ML_EMPTY)) {
    linenr_T line_count = buf->b_ml.ml_line_count;
    while (!(buf->b_ml.ml_flags & ML_EMPTY)) {
      ml_delete_buf(buf, 1, false);
    }
    deleted_lines_buf(buf, 1, line_count);
  }
  return term;
}

/// Triggers TermOpen.
///
/// @param termpp  Pointer to the terminal channel's `term` field.
/// @param buf     Buffer used for presentation of the terminal.
void terminal_open(Terminal **termpp, buf_T *buf)
  FUNC_ATTR_NONNULL_ALL
{
  Terminal *term = *termpp;
  assert(term != NULL);

  CtxSwitch aco = { 0 };
  ctx_switch(&aco, NULL, NULL, buf, 0);

  assert(term->invalid_start >= 0);
  refresh_screen(term, buf);
  buf->b_locked++;
  set_option_value(kOptBuftype, STATIC_CSTR_AS_OBJ("terminal"), OPT_LOCAL, true, NULL);
  buf->b_locked--;

  if (buf->b_ffname != NULL) {
    buf_set_term_title(buf, buf->b_ffname, strlen(buf->b_ffname));
  }
  RESET_BINDING(curwin);
  // Reset cursor in current window.
  curwin->w_cursor = (pos_T){ .lnum = 1, .col = 0, .coladd = 0 };

  apply_autocmds(EVENT_TERMOPEN, NULL, NULL, false, buf);

  ctx_restore(&aco);

  if (*termpp == NULL || term->buf_handle == 0) {
    return;  // Terminal has already been destroyed.
  }

  if (buf->b_p_scbk < 1) {  // Local 'scrollback' was set to -1.
    buf->b_p_scbk = SB_MAX;
  }
  set_scrollback_limit(term, (size_t)buf->b_p_scbk, false);

  GhosttyColorRgb palette[256];
  assert_ok(ghostty_terminal_get(term->ghostty,
                                 GHOSTTY_TERMINAL_DATA_COLOR_PALETTE_DEFAULT,
                                 palette));

  // Configure the color palette. Try to get the color from:
  //
  // - b:terminal_color_{NUM}
  // - g:terminal_color_{NUM}
  // - Ghostty's default palette
  Arena arena = ARENA_EMPTY;
  for (int i = 0; i < 16; i++) {
    char var[64];
    snprintf(var, sizeof(var), "terminal_color_%d", i);
    char *name = get_config_string(buf, var, &arena);
    if (!name) {
      continue;
    }
    int dummy;
    RgbValue color_val = name_to_color(name, &dummy);
    if (color_val == -1) {
      continue;
    }
    palette[i] = rgb_value_to_ghostty_color(color_val);
    term->color_set[i] = true;
  }
  arena_mem_free(arena_finish(&arena));

  assert_ok(ghostty_terminal_set(term->ghostty,
                                 GHOSTTY_TERMINAL_OPT_COLOR_PALETTE,
                                 palette));

  terminal_update_colors(term);
}

/// Closes the Terminal buffer.
///
/// May call terminal_destroy, which sets caller storage to NULL.
void terminal_close(Terminal **termpp, int status)
  FUNC_ATTR_NONNULL_ALL
{
  Terminal *term = *termpp;

#ifdef EXITFREE
  if (entered_free_all_mem) {
    // If called from buf_close_terminal() inside free_all_mem(), the main loop has
    // already been freed, so it is not safe to call the close callback here.
    terminal_destroy(termpp);
    return;
  }
#endif

  if (term->destroy) {  // Destruction already scheduled on the main loop.
    return;
  }

  bool only_destroy = false;

  buf_T *buf = handle_get_buffer(term->buf_handle);

  if (term->closed) {
    // If called from buf_close_terminal() after the process has already exited, we
    // only need to call the close callback to clean up the terminal object.
    only_destroy = true;
  } else {
    // flush any pending changes to the buffer
    if (!exiting) {
      update_render_state(term);
      GhosttyRenderStateRowCells cells = NULL;
      if (status != -1 && term->cursor.row == term->height - 1
          && get_row_cells(term, (uint32_t)term->cursor.row, &cells)
          && fetch_row_cells(term, cells, term->width) > 0) {
        // Start a new line, else "[Process exited]" (line after cursor) hides the last line.
        terminal_receive(term, "\r\n", 2);
      }
      block_autocmds();
      refresh_terminal(term);
      unblock_autocmds();
    }
    term->closed = true;
  }

  int pos = buf ? buf->b_ml.ml_line_count - 1 : 0;
  if (status == -1 || exiting) {
    // If this was called by buf_close_terminal() (status is -1), or if exiting, we
    // must inform the buffer the terminal no longer exists so that buf_freeall()
    // won't call buf_close_terminal() again.
    // If inside Terminal mode event handling, setting buf_handle to 0 also
    // informs terminal_enter() to call the close callback before returning.
    term->buf_handle = 0;
    if (buf) {
      buf->terminal = NULL;
    }
    if (!term->refcount) {
      // Not inside Terminal mode event handling.
      // We should not wait for the user to press a key.
      term->destroy = true;
      term->opts.close_cb(term->opts.data);
    }
  } else if (!only_destroy) {
    // Associated channel has been closed and the editor is not exiting.
    // Do not call the close callback now. Wait for the user to press a key.
    // Redraw statusline to show the exit code.
    FOR_ALL_WINDOWS_IN_TAB(wp, curtab) {
      if (wp->w_buffer == buf) {
        wp->w_redr_status = true;
      }
    }

    // Gets the line number to display "[Process exited]" virt text
    pos = MIN(row_to_linenr(term, term->cursor.row), pos);
  }

  if (only_destroy) {
    return;
  }

  if (status >= 0) {  // The job may have changed files on disk, like `do_shell` (":!cmd").
    did_check_timestamps = false;
    need_check_timestamps = true;
  }

  if (buf && !is_autocmd_blocked()) {
    save_v_event_T save_v_event;
    dict_T *dict = get_v_event(&save_v_event);
    tv_dict_add_nr(dict, S_LEN("status"), status);
    tv_dict_set_keys_readonly(dict);

    MAXSIZE_TEMP_DICT(data, 1);
    PUT_C(data, "pos", INTEGER_OBJ(pos));

    apply_autocmds_group(EVENT_TERMCLOSE, NULL, NULL, status >= 0, AUGROUP_ALL,
                         buf, curwin, NULL, &DICT_OBJ(data), false);

    restore_v_event(dict, &save_v_event);
  }
}

static void terminal_state_change_event(void **argv)
{
  handle_T buf_handle = (handle_T)(intptr_t)argv[0];
  buf_T *buf = handle_get_buffer(buf_handle);
  if (buf && buf->terminal) {
    // Don't change the actual terminal content to indicate the suspended state here,
    // as unlike the process exit case the change needs to be reversed on resume.
    // Instead, the code in win_update() will add a "[Process suspended]" virtual text
    // at the botton-left of the buffer.
    redraw_buf_line_later(buf, buf->b_ml.ml_line_count, false);
  }
}

/// Updates the suspended state of the terminal program.
void terminal_set_state(Terminal *term, bool suspended)
  FUNC_ATTR_NONNULL_ALL
{
  if (term->suspended != suspended) {
    // Trigger a main loop iteration to redraw the buffer.
    multiqueue_put(refresh_timer.events, terminal_state_change_event,
                   (void *)(intptr_t)term->buf_handle);
  }
  term->suspended = suspended;
}

void terminal_check_size(Terminal *term)
  FUNC_ATTR_NONNULL_ALL
{
  if (term->closed) {
    return;
  }

  uint16_t width = 0;
  uint16_t height = 0;

  // Check if there is a window that displays the terminal and find the maximum width and height.
  // Skip the autocommand window which isn't actually displayed.
  FOR_ALL_TAB_WINDOWS(tp, wp) {
    if (is_ctx_win(wp)) {
      continue;
    }
    if (wp->w_buffer && wp->w_buffer->terminal == term) {
      const uint16_t win_width =
        (uint16_t)(MAX(0, wp->w_view_width - win_col_off(wp)));
      width = MAX(width, win_width);
      height = (uint16_t)MAX(height, wp->w_view_height);
    }
  }

  // if no window displays the terminal, or such all windows are zero-height,
  // don't resize the terminal.
  uint16_t old_width = term->pending.resize ? term->pending.width : (uint16_t)term->width;
  uint16_t old_height = term->pending.resize ? term->pending.height : (uint16_t)term->height;
  if ((old_height == height && old_width == width) || height == 0 || width == 0) {
    return;
  }

  // The Ghostty terminal is resized when refreshing the buffer, after all windows got their new
  // sizes.
  term->pending.width = width;
  term->pending.height = height;
  term->pending.resize = true;
  invalidate_terminal(term, -1, -1);
}

static void set_terminal_winopts(TerminalState *const s)
  FUNC_ATTR_NONNULL_ALL
{
  assert(s->save_curwin_handle == 0);

  // Disable these options in terminal-mode. They are nonsense because cursor is
  // placed at end of buffer to "follow" output. #11072
  s->save_curwin_handle = curwin->handle;
  s->save_w_p_cul = curwin->w_p_cul;
  s->save_w_p_culopt = NULL;
  s->save_w_p_culopt_flags = curwin->w_p_culopt_flags;
  s->save_w_p_cuc = curwin->w_p_cuc;
  s->save_w_p_so = curwin->w_p_so;
  s->save_w_p_siso = curwin->w_p_siso;

  if (curwin->w_p_cul && curwin->w_p_culopt_flags & kOptCuloptFlagNumber) {
    if (!strequal(curwin->w_p_culopt, "number")) {
      s->save_w_p_culopt = curwin->w_p_culopt;
      curwin->w_p_culopt = xstrdup("number");
    }
    curwin->w_p_culopt_flags = kOptCuloptFlagNumber;
  } else {
    curwin->w_p_cul = false;
  }
  curwin->w_p_cuc = false;
  curwin->w_p_so = 0;
  curwin->w_p_siso = 0;

  if (curwin->w_p_cuc != s->save_w_p_cuc) {
    redraw_later(curwin, UPD_SOME_VALID);
  } else if (curwin->w_p_cul != s->save_w_p_cul
             || (curwin->w_p_cul && curwin->w_p_culopt_flags != s->save_w_p_culopt_flags)) {
    redraw_later(curwin, UPD_VALID);
  }
}

static void unset_terminal_winopts(TerminalState *const s)
  FUNC_ATTR_NONNULL_ALL
{
  assert(s->save_curwin_handle != 0);

  win_T *const wp = handle_get_window(s->save_curwin_handle);
  if (!wp) {
    goto end;
  }

  winopt_T *winopts = NULL;
  if (wp->w_buffer->handle != s->term->buf_handle) {  // Buffer no longer in "wp".
    buf_T *buf = handle_get_buffer(s->term->buf_handle);
    if (buf == NULL) {
      goto end;  // Nothing to restore as the buffer was deleted.
    }
    for (size_t i = 0; i < kv_size(buf->b_wininfo); i++) {
      WinInfo *wip = kv_A(buf->b_wininfo, i);
      if (wip->wi_win == wp && wip->wi_optset) {
        winopts = &wip->wi_opt;
        break;
      }
    }
    if (winopts == NULL) {
      goto end;  // Nothing to restore as there is no matching WinInfo.
    }
  } else {
    winopts = &wp->w_onebuf_opt;
    if (win_valid(wp)) {  // No need to redraw if window not in curtab.
      if (s->save_w_p_cuc != wp->w_p_cuc) {
        redraw_later(wp, UPD_SOME_VALID);
      } else if (s->save_w_p_cul != wp->w_p_cul
                 || (s->save_w_p_cul && s->save_w_p_culopt_flags != wp->w_p_culopt_flags)) {
        redraw_later(wp, UPD_VALID);
      }
    }
    wp->w_p_culopt_flags = s->save_w_p_culopt_flags;
  }

  if (s->save_w_p_culopt) {
    free_string_option(winopts->wo_culopt);
    winopts->wo_culopt = s->save_w_p_culopt;
    s->save_w_p_culopt = NULL;
  }
  winopts->wo_cul = s->save_w_p_cul;
  winopts->wo_cuc = s->save_w_p_cuc;
  winopts->wo_so = s->save_w_p_so;
  winopts->wo_siso = s->save_w_p_siso;

end:
  free_string_option(s->save_w_p_culopt);
  s->save_curwin_handle = 0;
}

/// Implements MODE_TERMINAL state. :help Terminal-mode
bool terminal_enter(void)
{
  buf_T *buf = curbuf;
  assert(buf->terminal);  // Should only be called when curbuf has a terminal.
  TerminalState s[1] = { 0 };
  s->term = buf->terminal;
  s->cursor_visible = true;  // Assume visible; may change via refresh_cursor later.
  Ins.stop_insert_mode = false;

  // Ensure the terminal is properly sized. Ideally window size management
  // code should always have resized the terminal already, but check here to
  // be sure.
  terminal_check_size(s->term);

  atom_term_enter();
  int save_state = State;
  s->save_rd = RedrawingDisabled;
  State = MODE_TERMINAL;
  RedrawingDisabled = false;

  set_terminal_winopts(s);

  s->term->pending.cursor = true;  // Update the cursor shape table
  adjust_topline_cursor(s->term, buf, 0);  // scroll to end
  showmode();
  ui_cursor_shape();

  // Tell the terminal it has focus
  terminal_focus(s->term, true);
  // Don't fire TextChangedT from changes in Normal mode.
  curbuf->b_last_changedtick_i = buf_get_changedtick(curbuf);

  // Don't let autocommands free the terminal now!
  s->term->refcount++;
  apply_autocmds(EVENT_TERMENTER, NULL, NULL, false, curbuf);
  may_trigger_modechanged();
  s->term->refcount--;
  if (s->term->buf_handle == 0) {
    s->close = true;
  }

  s->state.execute = terminal_execute;
  s->state.check = terminal_check;
  state_enter(&s->state);

  if (!s->got_bsl_o) {
    restart_edit = 0;
  }
  State = save_state;
  RedrawingDisabled = s->save_rd;
  if (!s->cursor_visible) {
    // If cursor was hidden, show it again. Do so right after restoring State.
    ui_busy_stop();
  }

  // Restore the terminal cursor to what is set in 'guicursor'
  (void)parse_shape_opt(SHAPE_CURSOR);

  const handle_T term_win_handle = s->save_curwin_handle;
  unset_terminal_winopts(s);

  // Tell the terminal it lost focus
  terminal_focus(s->term, false);
  // Don't fire TextChanged from changes in terminal mode.
  curbuf->b_last_changedtick = buf_get_changedtick(curbuf);

  if (curbuf->terminal == s->term && !s->close) {
    // Place the cursor after output that is still waiting for the refresh timer, e.g. the response
    // to the focus report above.
    flush_refresh(s->term);
    move_cursor_to_terminal_cursor(curwin, false);
  }
  win_T *const term_wp = handle_get_window(term_win_handle);
  if (term_wp && term_wp->w_buffer->terminal && !s->close) {
    start_following_terminal_cursor(term_wp);
  }
  if (restart_edit) {
    showmode();
  } else {
    unshowmode(true);
  }
  ui_cursor_shape();

  // If we're to close the terminal, don't let TermLeave autocommands free it first!
  if (s->close) {
    s->term->refcount++;
  }
  apply_autocmds(EVENT_TERMLEAVE, NULL, NULL, false, curbuf);
  if (s->close) {
    s->term->refcount--;
    const handle_T buf_handle = s->term->buf_handle;  // Callback may free s->term.
    s->term->destroy = true;
    s->term->opts.close_cb(s->term->opts.data);
    if (buf_handle != 0) {
      do_buffer(DOBUF_WIPE, DOBUF_FIRST, FORWARD, buf_handle, true);
    }
  }

  return s->got_bsl_o;
}

/// Moves the cursor of "wp" to the cursor of its terminal, and scrolls "wp" to the end.
///
/// @param terminal_mode  whether "wp" is in Terminal mode
static void move_cursor_to_terminal_cursor(win_T *wp, bool terminal_mode)
{
  buf_T *buf = wp->w_buffer;
  Terminal *term = buf->terminal;
  wp->w_cursor.lnum = MIN(buf->b_ml.ml_line_count, row_to_linenr(term, term->cursor.row));
  const linenr_T topline = MAX(buf->b_ml.ml_line_count - wp->w_view_height + 1, 1);
  // Don't update topline if unchanged to avoid unnecessary redraws.
  if (topline != wp->w_topline) {
    set_topline(wp, topline);
  }
  if (term->suspended && terminal_mode) {
    // Put cursor at the "[Process suspended]" text to hint that pressing a key will
    // change the suspended state.
    wp->w_cursor = (pos_T){ .lnum = buf->b_ml.ml_line_count };
  } else {
    // Nudge cursor when returning to normal-mode.
    int off = terminal_mode ? 0 : (wp->w_p_rl ? 1 : -1);
    coladvance(wp, MAX(0, cursor_virtcol(term) + off));
  }
}

/// Makes the cursor of "wp" follow the terminal cursor.
static void start_following_terminal_cursor(win_T *wp)
{
  wp->w_term_follow = true;
  record_follow_view(wp);
}

/// Records the cursor, topline and height of "wp".
static void record_follow_view(win_T *wp)
{
  wp->w_term_follow_cursor = wp->w_cursor;
  wp->w_term_follow_topline = wp->w_topline;
  wp->w_term_follow_height = wp->w_view_height;
}

/// Records the view of each window whose cursor follows the terminal cursor.
void terminal_record_follow_views(void)
{
  FOR_ALL_TAB_WINDOWS(tp, wp) {
    if (wp->w_term_follow) {
      record_follow_view(wp);
    }
  }
}

/// Stops the cursor of a window from following the terminal cursor if the window's cursor or
/// topline changed since its view was recorded, or if it's the current window and has a Visual
/// selection or a pending operator. A topline change from a change in height doesn't count.
void terminal_unfollow_changed_views(void)
{
  FOR_ALL_TAB_WINDOWS(tp, wp) {
    if (wp->w_term_follow
        && (!equalpos(wp->w_cursor, wp->w_term_follow_cursor)
            || (wp->w_topline != wp->w_term_follow_topline
                && wp->w_view_height == wp->w_term_follow_height)
            || (wp == curwin && (Visual.active || op_pending())))) {
      wp->w_term_follow = false;
    }
  }
}

static bool terminal_check_focus(TerminalState *const s)
  FUNC_ATTR_NONNULL_ALL
{
  if (curbuf->terminal == NULL) {
    return false;
  }

  if (s->save_curwin_handle != curwin->handle) {
    // Terminal window changed, update window options.
    win_T *const prev_wp = handle_get_window(s->save_curwin_handle);
    if (prev_wp && prev_wp->w_buffer->terminal) {
      start_following_terminal_cursor(prev_wp);
    }
    unset_terminal_winopts(s);
    set_terminal_winopts(s);
  }
  if (s->term != curbuf->terminal) {
    // Active terminal changed, flush terminal's cursor state to the UI.
    terminal_focus(s->term, false);
    if (s->close) {
      s->term->destroy = true;
      s->term->opts.close_cb(s->term->opts.data);
      s->close = false;
    }

    s->term = curbuf->terminal;
    s->term->pending.cursor = true;
    invalidate_terminal(s->term, -1, -1);
    terminal_focus(s->term, true);
  }
  return true;
}

/// Function executed before each iteration of terminal mode.
///
/// @return:
///           1 if the iteration should continue normally
///           0 if the main loop must exit
static int terminal_check(VimState *state)
{
  TerminalState *const s = (TerminalState *)state;

  // Shouldn't reach here when pressing a key to close the terminal buffer.
  assert(!s->close || (s->term->buf_handle == 0 && s->term != curbuf->terminal));

  if (Ins.stop_insert_mode || !terminal_check_focus(s)) {
    return 0;
  }

  terminal_check_refresh();

  // Validate topline and cursor position for autocommands. Especially important for WinScrolled.
  move_cursor_to_terminal_cursor(curwin, true);
  validate_cursor(curwin);

  // Don't let autocommands free the terminal from under our fingers.
  s->term->refcount++;
  if (has_event(EVENT_TEXTCHANGEDT)
      && curbuf->b_last_changedtick_i != buf_get_changedtick(curbuf)) {
    apply_autocmds(EVENT_TEXTCHANGEDT, NULL, NULL, false, curbuf);
    curbuf->b_last_changedtick_i = buf_get_changedtick(curbuf);
  }
  may_trigger_win_scrolled_resized();
  s->term->refcount--;
  if (s->term->buf_handle == 0) {
    s->close = true;
  }

  // Autocommands above may have changed focus, scrolled, or moved the cursor.
  if (!terminal_check_focus(s)) {
    return 0;
  }
  move_cursor_to_terminal_cursor(curwin, true);
  validate_cursor(curwin);

  show_cursor_info_later(false);
  if (must_redraw) {
    update_screen();
  } else {
    redraw_statuslines();
    if (clear_cmdline || redraw_cmdline || redraw_mode) {
      showmode();  // clear cmdline and show mode
    }
  }

  setcursor();
  refresh_cursor(s->term, &s->cursor_visible);
  ui_flush();
  return 1;
}

/// Processes one char of terminal-mode input.
static int terminal_execute(VimState *state, int key)
{
  TerminalState *s = (TerminalState *)state;

  // Check for certain control keys like Ctrl-C and Ctrl-\. We still send the
  // unmerged key and modifiers to the terminal.
  const int key_modifiers = mod_mask;
  int tmp_mod_mask = mod_mask;
  int mod_key = merge_modifiers(key, &tmp_mod_mask);

  switch (mod_key) {
  case K_LEFTMOUSE:
  case K_LEFTDRAG:
  case K_LEFTRELEASE:
  case K_MIDDLEMOUSE:
  case K_MIDDLEDRAG:
  case K_MIDDLERELEASE:
  case K_RIGHTMOUSE:
  case K_RIGHTDRAG:
  case K_RIGHTRELEASE:
  case K_X1MOUSE:
  case K_X1DRAG:
  case K_X1RELEASE:
  case K_X2MOUSE:
  case K_X2DRAG:
  case K_X2RELEASE:
  case K_MOUSEDOWN:
  case K_MOUSEUP:
  case K_MOUSELEFT:
  case K_MOUSERIGHT:
  case K_MOUSEMOVE:
    if (send_mouse_event(s->term, mod_key, tmp_mod_mask)) {
      return 0;
    }
    break;

  case K_PASTE_START:
    paste_repeat(1);
    break;

  case K_EVENT:
    // We cannot let an event free the terminal yet. It is still needed.
    s->term->refcount++;
    state_handle_k_event(false);
    s->term->refcount--;
    if (s->term->buf_handle == 0) {
      s->close = true;
    }
    break;

  case K_COMMAND:
    do_cmdline(NULL, getcmdkeycmd, NULL, 0);
    break;

  case K_LUA:
    map_execute_lua(false, false);
    break;

  case K_IGNORE:
  case K_NOP:
    // Do not interrupt a Ctrl-\ sequence or close a finished terminal.
    break;

  case Ctrl_N:
    if (s->got_bsl) {
      return 0;
    }
    FALLTHROUGH;

  case Ctrl_O:
    if (s->got_bsl) {
      s->got_bsl_o = true;
      restart_edit = 'I';
      return 0;
    }
    FALLTHROUGH;

  default:
    if (mod_key == Ctrl_BSL && !s->got_bsl) {
      s->got_bsl = true;
      break;
    }
    if (s->term->suspended) {
      s->term->opts.resume_cb(s->term->opts.data);
      // XXX: detecting continued process via waitpid() on SIGCHLD doesn't always work
      // (e.g. on macOS), so also consider it continued after sending SIGCONT.
      terminal_set_state(s->term, false);
      break;
    }
    if (s->term->closed) {
      s->close = true;
      return 0;
    }

    s->got_bsl = false;
    terminal_send_key(s->term, key, key_modifiers);
  }

  return 1;
}

/// Frees the given Terminal structure and sets the caller storage to NULL (in the spirit of
/// XFREE_CLEAR).
void terminal_destroy(Terminal **termpp)
  FUNC_ATTR_NONNULL_ALL
{
  Terminal *term = *termpp;
  buf_T *buf = handle_get_buffer(term->buf_handle);
  if (buf) {
    term->buf_handle = 0;
    buf->terminal = NULL;
  }

  if (!term->refcount) {
    flush_refresh(term);
    kv_destroy(term->termrequest_buffer);
    // Deferred events free their data when they see the terminal is gone.
    multiqueue_move_events(main_loop.events, term->pending.events);
    multiqueue_free(term->pending.events);
    ghostty_mouse_event_free(term->ghostty_mouse_event);
    ghostty_mouse_encoder_free(term->ghostty_mouse_encoder);
    ghostty_key_event_free(term->ghostty_key_event);
    ghostty_key_encoder_free(term->ghostty_key_encoder);
    ghostty_render_state_row_cells_free(term->ghostty_render_row_cells);
    ghostty_render_state_row_iterator_free(term->ghostty_render_row_iterator);
    ghostty_render_state_free(term->ghostty_render_state);
    for (size_t i = 0; i < ARRAY_SIZE(term->scrollback_anchors); i++) {
      ghostty_tracked_grid_ref_free(term->scrollback_anchors[i].ref);
    }
    ghostty_terminal_free(term->ghostty);
    xfree(term);
    *termpp = NULL;  // coverity[dead-store]
  }
}

static void terminal_send(Terminal *term, const char *data, size_t size)
{
  if (term->closed) {
    return;
  }
  if (term->pending.send) {
    kv_concat_len(*term->pending.send, data, size);
    return;
  }
  term->opts.write_cb(data, size, term->opts.data);
}

static bool is_filter_char(int c)
{
  unsigned flag = 0;
  switch (c) {
  case 0x08:
    flag = kOptTpfFlagBS;
    break;
  case 0x09:
    flag = kOptTpfFlagHT;
    break;
  case 0x0A:
  case 0x0D:
    break;
  case 0x0C:
    flag = kOptTpfFlagFF;
    break;
  case 0x1b:
    flag = kOptTpfFlagESC;
    break;
  case 0x7F:
    flag = kOptTpfFlagDEL;
    break;
  default:
    if (c < ' ') {
      flag = kOptTpfFlagC0;
    } else if (c >= 0x80 && c <= 0x9F) {
      flag = kOptTpfFlagC1;
    }
  }
  return !!(tpf_flags & flag);
}

static void send_paste_bracket(Terminal *term, bool start)
  FUNC_ATTR_NONNULL_ALL
{
  if (mode_enabled(term, GHOSTTY_MODE_BRACKETED_PASTE)) {
    terminal_send(term, start ? "\x1b[200~" : "\x1b[201~", 6);
  }
}

void terminal_set_streamed_paste(Terminal *term, bool streamed)
  FUNC_ATTR_NONNULL_ALL
{
  if (term->streamed_paste != streamed) {
    send_paste_bracket(term, streamed);
  }
  term->streamed_paste = streamed;
}

void terminal_paste(int count, String *y_array, size_t y_size)
{
  if (y_size == 0) {
    return;
  }
  if (!curbuf->terminal->streamed_paste) {
    send_paste_bracket(curbuf->terminal, true);
  }
  size_t buff_len = y_array[0].size;
  char *buff = xmalloc(buff_len);
  for (int i = 0; i < count; i++) {
    // feed the lines to the terminal
    for (size_t j = 0; j < y_size; j++) {
      if (j) {
        // terminate the previous line
#ifdef MSWIN
        terminal_send(curbuf->terminal, "\r\n", 2);
#else
        terminal_send(curbuf->terminal, "\n", 1);
#endif
      }
      size_t len = y_array[j].size;
      if (len > buff_len) {
        buff = xrealloc(buff, len);
        buff_len = len;
      }
      char *dst = buff;
      char *src = y_array[j].data;
      while (*src != NUL) {
        len = (size_t)utf_ptr2len(src);
        int c = utf_ptr2char(src);
        if (!is_filter_char(c)) {
          memcpy(dst, src, len);
          dst += len;
        }
        src += len;
      }
      terminal_send(curbuf->terminal, buff, (size_t)(dst - buff));
    }
  }
  xfree(buff);
  if (!curbuf->terminal->streamed_paste) {
    send_paste_bracket(curbuf->terminal, false);
  }
}

static void sync_key_encoder(Terminal *term)
  FUNC_ATTR_NONNULL_ALL
{
  assert_ok(ghostty_key_encoder_set_from_terminal(term->ghostty_key_encoder, term->ghostty));

  // MOD_MASK_ALT is already terminal Alt, so always encode option as Alt.
  GhosttyOptionAsAlt option_as_alt = GHOSTTY_OPTION_AS_ALT_TRUE;
  assert_ok(ghostty_key_encoder_set(term->ghostty_key_encoder,
                                    GHOSTTY_KEY_ENCODER_OPT_MACOS_OPTION_AS_ALT,
                                    &option_as_alt));
}

/// Returns a known unshifted codepoint for a key event.
///
/// @param utf8 Produced UTF-8 text for the key event.
/// @param utf8_len Length of `utf8` in bytes.
/// @return Unshifted codepoint, or 0 if unknown.
static uint32_t get_unshifted_codepoint(const char *utf8, size_t utf8_len)
{
  if (utf8_len != 1) {
    return 0;
  }

  uint8_t c = (uint8_t)utf8[0];
  if (c >= 'A' && c <= 'Z') {
    return (uint32_t)(c + ('a' - 'A'));
  }
  if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '[' || c == ']'
      || c == '\\' || c == '/') {
    return c;
  }
  return 0;
}

/// Returns the one-character text a numpad key produces, or NULL if it produces none.
static const char *numpad_text(GhosttyKey key)
{
  switch (key) {
  case GHOSTTY_KEY_NUMPAD_DECIMAL:
    return ".";
  case GHOSTTY_KEY_NUMPAD_ADD:
    return "+";
  case GHOSTTY_KEY_NUMPAD_SUBTRACT:
    return "-";
  case GHOSTTY_KEY_NUMPAD_MULTIPLY:
    return "*";
  case GHOSTTY_KEY_NUMPAD_DIVIDE:
    return "/";
  case GHOSTTY_KEY_NUMPAD_COMMA:
    return ",";
  case GHOSTTY_KEY_NUMPAD_EQUAL:
    return "=";
  default:
    if (key >= GHOSTTY_KEY_NUMPAD_0 && key <= GHOSTTY_KEY_NUMPAD_9) {
      return &"0123456789"[key - GHOSTTY_KEY_NUMPAD_0];
    }
    return NULL;
  }
}

static void send_key_event(Terminal *term, GhosttyKey key, GhosttyMods mods, const char *utf8,
                           size_t utf8_len)
  FUNC_ATTR_NONNULL_ARG(1)
{
  sync_key_encoder(term);

  assert_ok(ghostty_key_event_set_action(term->ghostty_key_event, GHOSTTY_KEY_ACTION_PRESS));
  assert_ok(ghostty_key_event_set_key(term->ghostty_key_event, key));
  assert_ok(ghostty_key_event_set_mods(term->ghostty_key_event, mods));
  assert_ok(ghostty_key_event_set_utf8(term->ghostty_key_event, (GhosttyString) {
    .ptr = (const uint8_t *)utf8,
    .len = utf8_len,
  }));
  uint32_t unshifted_codepoint = get_unshifted_codepoint(utf8, utf8_len);
  assert_ok(ghostty_key_event_set_unshifted_codepoint(term->ghostty_key_event,
                                                      unshifted_codepoint));

  // An escape sequence with the text of at most one character.
  uint8_t buf[128];
  size_t len = 0;
  GhosttyResult res = ghostty_key_encoder_encode(term->ghostty_key_encoder,
                                                 term->ghostty_key_event,
                                                 buf,
                                                 sizeof(buf),
                                                 &len);
  assert_ok(res);
  if (res == GHOSTTY_SUCCESS && len > 0) {
    terminal_send(term, (const char *)buf, len);
  }
}

static void terminal_send_key(Terminal *term, int c, int modifiers)
{
  // Convert K_ZERO back to ASCII
  if (c == K_ZERO) {
    c = Ctrl_AT;
  }

  c = unsimplify_key(c, &modifiers);
  GhosttyMods mods = convert_modifiers(modifiers);
  if ((mods & GHOSTTY_MODS_CTRL) && !(mods & GHOSTTY_MODS_SHIFT) && c >= 'A' && c <= 'Z') {
    c += ('a' - 'A');
  }

  GhosttyKey key = convert_key(c);
  if (key != GHOSTTY_KEY_UNIDENTIFIED) {
    const char *utf8 = numpad_text(key);
    send_key_event(term, key, mods, utf8, utf8 != NULL ? 1 : 0);
    return;
  }

  if (IS_SPECIAL(c)) {
    return;
  }

  if (c < 0x20 || c == DEL) {
    // Simplified control key: Alt is an ESC prefix, e.g. <M-C-a> (from a mapping) => "\x1b\x01".
    char seq[2] = { ESC, (char)c };
    bool alt = mods & GHOSTTY_MODS_ALT;
    terminal_send(term, alt ? seq : seq + 1, alt ? 2 : 1);
    return;
  }

  char utf8[MB_MAXBYTES];
  int utf8_len = utf_char2bytes(c, utf8);
  send_key_event(term, GHOSTTY_KEY_UNIDENTIFIED, mods, utf8, (size_t)utf8_len);
}

/// Callback scheduled on the main loop when a synchronized update ends.
/// Refreshes a single terminal with full-screen damage.
static void on_sync_flush(void **argv)
{
  if (exiting) {
    return;
  }
  handle_T buf_handle = (handle_T)(intptr_t)argv[0];
  buf_T *buf = handle_get_buffer(buf_handle);
  if (!buf || !buf->terminal) {
    return;
  }
  block_autocmds();
  refresh_terminal(buf->terminal);
  unblock_autocmds();
}

/// Writes child output to Ghostty. Stops at the end of each TermRequest so Ghostty has processed
/// the output before it when the request is scheduled.
static void vt_write(Terminal *term, const char *data, size_t len)
  FUNC_ATTR_NONNULL_ALL
{
  const uint8_t *bytes = (const uint8_t *)data;
  while (len > 0) {
    GhosttyTerminalWriteStop stop = GHOSTTY_INIT_SIZED(GhosttyTerminalWriteStop);
    GhosttyResult result = ghostty_terminal_vt_write_until(term->ghostty, bytes, len,
                                                           TERMREQUEST_START | TERMREQUEST_END,
                                                           &stop);
    if (result != GHOSTTY_SUCCESS) {
      // Ghostty consumed all of "bytes" without reaching a boundary.
      assert(result == GHOSTTY_NO_VALUE);
      termrequest_append(term, bytes, len);
      break;
    }
    termrequest_handle_stop(term, bytes, &stop);
    bytes += stop.consumed;
    len -= stop.consumed;
  }
  invalidate_terminal(term, -1, -1);
}

void terminal_receive(Terminal *term, const char *data, size_t len)
{
  if (!data || len == 0) {
    return;
  }

  if (term->opts.force_crlf) {
    StringBuilder crlf_data = KV_INITIAL_VALUE;

    for (size_t i = 0; i < len; i++) {
      if (data[i] == '\n' && (i == 0 || (i > 0 && data[i - 1] != '\r'))) {
        kv_push(crlf_data, '\r');
      }
      kv_push(crlf_data, data[i]);
    }

    vt_write(term, crlf_data.items, kv_size(crlf_data));
    kv_destroy(crlf_data);
  } else {
    vt_write(term, data, len);
  }

  // When a synchronized update just ended, refresh the buffer immediately
  // instead of waiting for the 10ms timer.  This eliminates the window where
  // neovim's UI could repaint showing stale buffer content.
  if (term->sync_flush_pending) {
    term->sync_flush_pending = false;
    // Schedule a full-screen refresh for this terminal on the main loop.
    // Force full-screen damage so every row is updated, not just
    // the rows with accumulated damage from individual callbacks.
    term->invalid_start = 0;
    term->invalid_end = term->height;
    multiqueue_put(main_loop.events, on_sync_flush,
                   (void *)(intptr_t)term->buf_handle);
  }
}

/// Looks up the cell at "row" and "col" in the coordinate space given by "tag". Returns false if
/// the point is outside the terminal.
static bool get_grid_ref(Terminal *term, GhosttyPointTag tag, uint32_t row, int col,
                         GhosttyGridRef *ref)
  FUNC_ATTR_NONNULL_ALL
{
  if (col < 0 || col > UINT16_MAX) {
    return false;
  }

  *ref = (GhosttyGridRef){ 0 };
  GhosttyPoint point = {
    .tag = tag,
    .value = {
      .coordinate = {
        .x = (uint16_t)col,
        .y = row,
      },
    },
  };

  GhosttyResult result = ghostty_terminal_grid_ref(term->ghostty, point, ref);
  if (result == GHOSTTY_INVALID_VALUE || result == GHOSTTY_NO_VALUE) {
    return false;
  }
  assert_ok(result);
  return true;
}

/// Gets the cells of row "row" of the render state. Row iterators only move forward, so this walks
/// every row before it. Returns false if there is no such row.
static bool get_row_cells(Terminal *term, uint32_t row, GhosttyRenderStateRowCells *cells)
  FUNC_ATTR_NONNULL_ALL
{
  assert_ok(ghostty_render_state_get(term->ghostty_render_state,
                                     GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR,
                                     &term->ghostty_render_row_iterator));

  for (uint32_t row_idx = 0; row_idx <= row; row_idx++) {
    if (!ghostty_render_state_row_iterator_next(term->ghostty_render_row_iterator)) {
      return false;
    }
  }

  *cells = term->ghostty_render_row_cells;
  assert_ok(ghostty_render_state_row_get(term->ghostty_render_row_iterator,
                                         GHOSTTY_RENDER_STATE_ROW_DATA_CELLS,
                                         cells));
  return true;
}

static int get_underline_hl_flag(int underline)
{
  switch (underline) {
  case GHOSTTY_SGR_UNDERLINE_NONE:
    return 0;
  case GHOSTTY_SGR_UNDERLINE_SINGLE:
    return HL_UNDERLINE;
  case GHOSTTY_SGR_UNDERLINE_DOUBLE:
    return HL_UNDERDOUBLE;
  case GHOSTTY_SGR_UNDERLINE_CURLY:
    return HL_UNDERCURL;
  case GHOSTTY_SGR_UNDERLINE_DOTTED:
    return HL_UNDERDOTTED;
  case GHOSTTY_SGR_UNDERLINE_DASHED:
    return HL_UNDERDASHED;
  default:
    return HL_UNDERLINE;
  }
}

/// Converts an RGB value to Ghostty's RGB representation.
static GhosttyColorRgb rgb_value_to_ghostty_color(RgbValue color)
{
  return (GhosttyColorRgb) {
    .r = (uint8_t)((color >> 16) & 0xff),
    .g = (uint8_t)((color >> 8) & 0xff),
    .b = (uint8_t)(color & 0xff),
  };
}

static TerminalColorAttrs convert_color(const GhosttyColorRgb palette[256], GhosttyStyleColor color)
  FUNC_ATTR_NONNULL_ALL
{
  switch (color.tag) {
  case GHOSTTY_STYLE_COLOR_PALETTE: {
    GhosttyColorRgb rgb = palette[color.value.palette];
    return (TerminalColorAttrs) {
      .idx = (int16_t)(color.value.palette + 1),
      .rgb = RGB_(rgb.r, rgb.g, rgb.b),
    };
  }
  case GHOSTTY_STYLE_COLOR_RGB: {
    GhosttyColorRgb rgb = color.value.rgb;
    return (TerminalColorAttrs) { .idx = 0, .rgb = RGB_(rgb.r, rgb.g, rgb.b) };
  }
  default:
    return (TerminalColorAttrs) { .idx = 0, .rgb = -1 };
  }
}

/// Returns the background color of "cell", which is in its content rather than its style if the
/// cell only has a background color.
static GhosttyStyleColor cell_bg_color(GhosttyCell cell, GhosttyStyleColor color)
{
  if (color.tag != GHOSTTY_STYLE_COLOR_NONE) {
    return color;
  }

  GhosttyCellContentTag content_tag = GHOSTTY_CELL_CONTENT_CODEPOINT;
  assert_ok(ghostty_cell_get(cell, GHOSTTY_CELL_DATA_CONTENT_TAG, &content_tag));
  if (content_tag == GHOSTTY_CELL_CONTENT_BG_COLOR_PALETTE) {
    color.tag = GHOSTTY_STYLE_COLOR_PALETTE;
    assert_ok(ghostty_cell_get(cell, GHOSTTY_CELL_DATA_COLOR_PALETTE, &color.value.palette));
  } else if (content_tag == GHOSTTY_CELL_CONTENT_BG_COLOR_RGB) {
    color.tag = GHOSTTY_STYLE_COLOR_RGB;
    assert_ok(ghostty_cell_get(cell, GHOSTTY_CELL_DATA_COLOR_RGB, &color.value.rgb));
  }
  return color;
}

/// Returns the highlight attribute for the OSC 8 hyperlink of the cell at "ref", or 0 if it has
/// none.
static int cell_url_attr(const GhosttyGridRef *ref)
  FUNC_ATTR_NONNULL_ALL
{
  size_t uri_len = 0;
  GhosttyResult result = ghostty_grid_ref_hyperlink_uri(ref, NULL, 0, &uri_len);
  if (result == GHOSTTY_SUCCESS && uri_len == 0) {
    return 0;
  }
  if (result != GHOSTTY_OUT_OF_SPACE) {
    assert_ok(result);
  }

  char *uri = xmalloc(uri_len + 1);
  result = ghostty_grid_ref_hyperlink_uri(ref, (uint8_t *)uri, uri_len, &uri_len);
  assert_ok(result);
  uri[uri_len] = NUL;
  int attr = hl_add_url(0, uri);
  xfree(uri);
  return attr;
}

/// Returns the highlight attribute for a cell with "style", combined with "url_attr" if it's
/// nonzero. `palette` is the active palette, `default_palette` the one without OSC 4 changes.
static int cell_attr(Terminal *term, GhosttyCell cell, GhosttyStyle style,
                     const GhosttyColorRgb palette[256], const GhosttyColorRgb default_palette[256],
                     int url_attr)
  FUNC_ATTR_NONNULL_ALL
{
  TerminalColorAttrs fg = convert_color(palette, style.fg_color);
  GhosttyStyleColor bg_color = cell_bg_color(cell, style.bg_color);
  TerminalColorAttrs bg = convert_color(palette, bg_color);
  int underline = get_underline_hl_flag(GHOSTTY_STYLE_UNDERLINE(style));
  int sp = underline ? convert_color(palette, style.underline_color).rgb : -1;

  int hl_attrs = ((style.flags & GHOSTTY_STYLE_FLAG_BOLD) ? HL_BOLD : 0)
                 | ((style.flags & GHOSTTY_STYLE_FLAG_FAINT) ? HL_DIM : 0)
                 | ((style.flags & GHOSTTY_STYLE_FLAG_BLINK) ? HL_BLINK : 0)
                 | ((style.flags & GHOSTTY_STYLE_FLAG_INVISIBLE) ? HL_CONCEALED : 0)
                 | ((style.flags & GHOSTTY_STYLE_FLAG_OVERLINE) ? HL_OVERLINE : 0)
                 | ((style.flags & GHOSTTY_STYLE_FLAG_ITALIC) ? HL_ITALIC : 0)
                 | ((style.flags & GHOSTTY_STYLE_FLAG_INVERSE) ? HL_INVERSE : 0)
                 | underline
                 | ((style.flags & GHOSTTY_STYLE_FLAG_STRIKETHROUGH) ? HL_STRIKETHROUGH : 0);

  // The UI may draw a palette color from its own palette, unless the user (g:terminal_color_N) or
  // the program (OSC 4) changed it.
  bool fg_set = fg.idx && ((fg.idx <= 16 && term->color_set[fg.idx - 1])
                           || memcmp(&palette[fg.idx - 1], &default_palette[fg.idx - 1],
                                     sizeof(*palette)) != 0);
  bool bg_set = bg.idx && ((bg.idx <= 16 && term->color_set[bg.idx - 1])
                           || memcmp(&palette[bg.idx - 1], &default_palette[bg.idx - 1],
                                     sizeof(*palette)) != 0);
  hl_attrs |= ((fg.idx && !fg_set) ? HL_FG_INDEXED : 0)
              | ((bg.idx && !bg_set) ? HL_BG_INDEXED : 0);

  int attr_id = 0;
  if (hl_attrs || fg.rgb != -1 || bg.rgb != -1) {
    attr_id = hl_get_term_attr(&(HlAttrs) {
      .cterm_ae_attr = (int32_t)hl_attrs,
      .cterm_fg_color = fg.idx,
      .cterm_bg_color = bg.idx,
      .rgb_ae_attr = (int32_t)hl_attrs,
      .rgb_fg_color = fg.rgb,
      .rgb_bg_color = bg.rgb,
      .rgb_sp_color = sp,
      .hl_blend = -1,
      .url = -1,
    });
  }

  return url_attr > 0 ? hl_combine_attr(attr_id, url_attr) : attr_id;
}

static bool cell_has_hyperlink(GhosttyCell cell)
{
  bool has_hyperlink = false;
  assert_ok(ghostty_cell_get(cell, GHOSTTY_CELL_DATA_HAS_HYPERLINK, &has_hyperlink));
  return has_hyperlink;
}

/// Returns the highlight attribute of the cell at "ref". Used for scrollback rows, which aren't in
/// the render state.
static int grid_ref_cell_attr(Terminal *term, const GhosttyGridRef *ref,
                              const GhosttyColorRgb palette[256],
                              const GhosttyColorRgb default_palette[256])
  FUNC_ATTR_NONNULL_ALL
{
  GhosttyCell cell = 0;
  assert_ok(ghostty_grid_ref_cell(ref, &cell));

  GhosttyStyle style = { 0 };
  assert_ok(ghostty_grid_ref_style(ref, &style));

  int url_attr = cell_has_hyperlink(cell) ? cell_url_attr(ref) : 0;
  return cell_attr(term, cell, style, palette, default_palette, url_attr);
}

/// Copies the UTF-8 text of the current cell to "buf" and returns its length, or 0 if the cell has
/// no text. A grapheme cluster longer than MAX_SCHAR_SIZE - 1 bytes is truncated at a codepoint
/// boundary.
static size_t cell_text(GhosttyRenderStateRowCells cells, char buf[MAX_SCHAR_SIZE])
  FUNC_ATTR_NONNULL_ALL
{
  GhosttyBuffer text = { .ptr = (uint8_t *)buf, .cap = MAX_SCHAR_SIZE - 1 };
  GhosttyResult result =
    ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8,
                                       &text);
  if (result != GHOSTTY_OUT_OF_SPACE) {
    assert_ok(result);
    return text.len;
  }

  char *full = xmalloc(text.len);
  text = (GhosttyBuffer){ .ptr = (uint8_t *)full, .cap = text.len };
  assert_ok(ghostty_render_state_row_cells_get(cells,
                                               GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8,
                                               &text));
  int max_len = MAX_SCHAR_SIZE - 1;
  max_len += utf_cp_bounds_len(full, full + max_len, (int)text.len - max_len).begin_off;
  memcpy(buf, full, (size_t)max_len);
  xfree(full);
  return (size_t)max_len;
}

/// Returns the number of Nvim display cells used by the text of the current cell.
static int cell_display_width(GhosttyRenderStateRowCells cells)
  FUNC_ATTR_NONNULL_ALL
{
  char text[MAX_SCHAR_SIZE];
  int len = (int)cell_text(cells, text);
  if (len == 0) {
    return 1;
  }
  StrCharInfo ci = utf_ptr2StrCharInfo_len(text, len);
  return utf_ClusterInfo_len(ci, &len).cells;
}

/// Converts Ghostty's cursor column on the active row to the virtual column in the buffer.
static int cursor_virtcol(Terminal *term)
  FUNC_ATTR_NONNULL_ALL
{
  if (term->cursor.col == 0) {
    return 0;
  }

  GhosttyRenderStateRowCells cells = NULL;
  if (!get_row_cells(term, (uint32_t)term->cursor.row, &cells)) {
    return term->cursor.col;
  }

  int vcol = 0;
  int col = 0;
  while (col < term->cursor.col && col < term->width) {
    assert_ok(ghostty_render_state_row_cells_select(cells, (uint16_t)col));

    GhosttyCell cell = 0;
    assert_ok(ghostty_render_state_row_cells_get(cells,
                                                 GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW,
                                                 &cell));

    GhosttyCellWide wide = GHOSTTY_CELL_WIDE_NARROW;
    assert_ok(ghostty_cell_get(cell, GHOSTTY_CELL_DATA_WIDE, &wide));
    int cell_width = wide == GHOSTTY_CELL_WIDE_WIDE ? 2 : 1;
    int next_col = col + cell_width;
    int display_width = cell_display_width(cells);

    if (next_col > term->cursor.col) {  // Cursor is inside a wide cell.
      return vcol + MIN(display_width, term->cursor.col - col);
    }

    vcol += display_width;
    col = next_col;
  }

  return vcol + term->cursor.col - col;
}

void terminal_get_line_attributes(Terminal *term, win_T *wp, int linenr, int *term_attrs)
{
  (void)wp;
  assert(linenr);
  if (linenr < 1) {
    return;
  }

  size_t screen_row = (size_t)(linenr - 1);
  if (screen_row >= term->scrollback_rows + (size_t)term->height) {
    // Terminal height was decreased but the change wasn't reflected into the
    // buffer yet
    return;
  }

  int width = MIN(TERM_ATTRS_MAX, term->width);
  GhosttyRenderStateColors colors = GHOSTTY_INIT_SIZED(GhosttyRenderStateColors);
  assert_ok(ghostty_render_state_get(term->ghostty_render_state,
                                     GHOSTTY_RENDER_STATE_DATA_COLORS,
                                     &colors));
  GhosttyColorRgb default_palette[256];
  assert_ok(ghostty_terminal_get(term->ghostty, GHOSTTY_TERMINAL_DATA_COLOR_PALETTE_DEFAULT,
                                 default_palette));

  if (screen_row < term->scrollback_rows) {
    // Grid refs aren't meant for rendering: each lookup walks the scrollback pages. Look up the row
    // once and move the ref along it, unless an incomplete reflow left its page narrower.
    GhosttyGridRef ref;
    bool full_row = get_grid_ref(term, GHOSTTY_POINT_TAG_SCREEN,
                                 (uint32_t)screen_row, width - 1, &ref);
    for (int col = 0; col < width; col++) {
      if (full_row) {
        ref.x = (uint16_t)col;
      } else if (!get_grid_ref(term, GHOSTTY_POINT_TAG_SCREEN,
                               (uint32_t)screen_row, col, &ref)) {
        break;
      }
      term_attrs[col] = grid_ref_cell_attr(term, &ref, colors.palette, default_palette);
    }
    return;
  }

  uint32_t row = (uint32_t)(screen_row - term->scrollback_rows);
  GhosttyRenderStateRowCells cells = NULL;
  if (!get_row_cells(term, row, &cells)) {
    return;
  }

  for (int col = 0; col < width && ghostty_render_state_row_cells_next(cells); col++) {
    GhosttyCell cell = 0;
    assert_ok(ghostty_render_state_row_cells_get(cells,
                                                 GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW,
                                                 &cell));

    GhosttyStyle style = { 0 };
    assert_ok(ghostty_render_state_row_cells_get(cells,
                                                 GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE,
                                                 &style));

    int url_attr = 0;
    GhosttyGridRef ref;
    if (cell_has_hyperlink(cell)
        && get_grid_ref(term, GHOSTTY_POINT_TAG_ACTIVE, row, col, &ref)) {
      url_attr = cell_url_attr(&ref);
    }
    term_attrs[col] = cell_attr(term, cell, style, colors.palette, default_palette, url_attr);
  }
}

Buffer terminal_buf(const Terminal *term)
  FUNC_ATTR_NONNULL_ALL
{
  return term->buf_handle;
}

bool terminal_running(const Terminal *term)
  FUNC_ATTR_NONNULL_ALL
{
  return !term->closed;
}

bool terminal_suspended(const Terminal *term)
  FUNC_ATTR_NONNULL_ALL
{
  return term->suspended;
}

void terminal_notify_theme(Terminal *term, bool dark)
  FUNC_ATTR_NONNULL_ALL
{
  if (!mode_enabled(term, GHOSTTY_MODE_REPORT_COLOR_SCHEME)) {
    return;
  }

  char buf[10];
  ssize_t ret = snprintf(buf, sizeof(buf), "\x1b[?997;%cn", dark ? '1' : '2');
  assert(ret > 0);
  assert((size_t)ret <= sizeof(buf));
  terminal_send(term, buf, (size_t)ret);
}

/// Updates the terminal's default foreground, background, and cursor colors.
void terminal_update_colors(Terminal *term)
  FUNC_ATTR_NONNULL_ALL
{
  bool dark = (*p_bg == 'd');

  // Set the foreground color.
  RgbValue fg = (p_tgc && normal_fg >= 0) ? normal_fg : (dark ? 0xffffff : 0x000000);
  GhosttyColorRgb fg_ghostty = rgb_value_to_ghostty_color(fg);
  assert_ok(ghostty_terminal_set(term->ghostty, GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND,
                                 &fg_ghostty));

  // Set the background color.
  RgbValue bg = (p_tgc && normal_bg >= 0) ? normal_bg : (dark ? 0x000000 : 0xffffff);
  GhosttyColorRgb bg_ghostty = rgb_value_to_ghostty_color(bg);
  assert_ok(ghostty_terminal_set(term->ghostty, GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND,
                                 &bg_ghostty));

  // Set the cursor color.
  if (*p_guicursor != NUL && shape_table[SHAPE_IDX_TERM].id != 0) {
    HlAttrs attrs = syn_attr2entry(syn_id2attr(shape_table[SHAPE_IDX_TERM].id));
    if (attrs.hl_blend != 100 && !(attrs.rgb_ae_attr & HL_INVERSE) && attrs.rgb_bg_color >= 0) {
      GhosttyColorRgb cursor_ghostty = rgb_value_to_ghostty_color(attrs.rgb_bg_color);
      assert_ok(ghostty_terminal_set(term->ghostty, GHOSTTY_TERMINAL_OPT_COLOR_CURSOR,
                                     &cursor_ghostty));
      return;
    }
  }

  assert_ok(ghostty_terminal_set(term->ghostty, GHOSTTY_TERMINAL_OPT_COLOR_CURSOR,
                                 NULL));
}

/// Updates the default colors for every open terminal buffer.
void terminal_update_colors_all(void)
{
  FOR_ALL_BUFFERS(buf) {
    if (buf->terminal) {
      terminal_update_colors(buf->terminal);
    }
  }
}

static void terminal_focus(Terminal *term, bool focus)
  FUNC_ATTR_NONNULL_ALL
{
  // Return early if focus reporting is not enabled.
  if (!mode_enabled(term, GHOSTTY_MODE_FOCUS_EVENT)) {
    return;
  }

  uint8_t buf[3];
  size_t len = 0;
  assert_ok(ghostty_focus_encode(focus ? GHOSTTY_FOCUS_GAINED : GHOSTTY_FOCUS_LOST,
                                 buf,
                                 sizeof(buf),
                                 &len));

  terminal_send(term, (const char *)buf, len);
}

// }}}
// libghostty callbacks {{{

/// Called when Ghostty needs to write the response for a terminal query.
static void on_pty_write(GhosttyTerminal ghostty FUNC_ATTR_UNUSED, void *user_data,
                         const uint8_t *data, size_t len)
{
  Terminal *term = (Terminal *)user_data;
  terminal_send(term, (const char *)data, len);
}

/// Called when the terminal program wants to set the title.
static void on_title_changed(GhosttyTerminal ghostty, void *user_data)
{
  Terminal *term = (Terminal *)user_data;
  GhosttyString title = { 0 };
  assert_ok(ghostty_terminal_get(ghostty, GHOSTTY_TERMINAL_DATA_TITLE, &title));

  buf_T *buf = handle_get_buffer(term->buf_handle);
  buf_set_term_title(buf, title.ptr == NULL ? "" : (const char *)title.ptr, title.len);
}

/// Called when the terminal program wants to ring the system bell.
static void on_bell(GhosttyTerminal ghostty FUNC_ATTR_UNUSED, void *user_data FUNC_ATTR_UNUSED)
{
  vim_beep(kOptBoFlagTerm);
}

/// Called when synchronized output (mode 2026) begins or ends.
static void on_render_hold(GhosttyTerminal ghostty FUNC_ATTR_UNUSED, void *user_data, bool held)
{
  Terminal *term = user_data;
  if (term->synchronized_output && !held) {
    term->sync_flush_pending = true;
  }
  term->synchronized_output = held;
}

/// Called when the terminal program writes to the clipboard (OSC 52).
static void on_clipboard_write(GhosttyTerminal ghostty FUNC_ATTR_UNUSED,
                               void *user_data FUNC_ATTR_UNUSED, const GhosttyClipboardWrite *write)
{
  const GhosttyClipboardContent *text = NULL;
  for (size_t i = 0; i < write->contents_len && text == NULL; i++) {
    GhosttyString mime = write->contents[i].mime;
    if (mime.len == 10 && memcmp(mime.ptr, "text/plain", 10) == 0) {
      text = &write->contents[i];
    }
  }
  // Zero contents means clear. Otherwise, returning without a reply denies the write.
  if (write->contents_len > 0 && text == NULL) {
    return;
  }

  char regname = write->location == GHOSTTY_CLIPBOARD_LOCATION_PRIMARY ? '*' : '+';
  multiqueue_put(main_loop.events, term_clipboard_set, (void *)(intptr_t)regname,
                 text ? xmemdupz(text->data.ptr, text->data.len) : xstrdup(""));
  write->reply(write, &(GhosttyClipboardWriteReply){
    .size = sizeof(GhosttyClipboardWriteReply),
    .result = GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS,
  });
}

/// Called when the terminal program READS the clipboard (OSC 52 "?").
/// For security, this returns with (empty clipboard).
static void on_clipboard_read(GhosttyTerminal ghostty FUNC_ATTR_UNUSED,
                              void *user_data FUNC_ATTR_UNUSED,
                              const GhosttyClipboardRead *read FUNC_ATTR_UNUSED)
{
}

/// Called when the terminal program wants to know the terminal device attributes.
static bool on_device_attributes_query(GhosttyTerminal ghostty FUNC_ATTR_UNUSED,
                                       void *user_data FUNC_ATTR_UNUSED,
                                       GhosttyDeviceAttributes *out_attrs)
{
  GhosttyDeviceAttributes attrs = {
    .primary = {
      .conformance_level = GHOSTTY_DA_CONFORMANCE_VT220,
      .features = { GHOSTTY_DA_FEATURE_ANSI_COLOR },
      .num_features = 1,
    },
    .secondary = {
      .device_type = GHOSTTY_DA_DEVICE_TYPE_VT220,
      .firmware_version = 10,
      .rom_cartridge = 0,
    },
    .tertiary = {
      .unit_id = 0,
    },
  };
  if (terminal_da_clipboard) {
    attrs.primary.features[attrs.primary.num_features++] = GHOSTTY_DA_FEATURE_CLIPBOARD;
  }
  *out_attrs = attrs;
  return true;
}

static void buf_set_term_title(buf_T *buf, const char *title, size_t len)
{
  if (!buf) {
    return;  // In case of receiving OSC 2 between buffer close and job exit.
  }

  Error err = ERROR_INIT;
  buf->b_locked++;
  dict_set_var(buf->b_vars,
               STATIC_CSTR_AS_STRING("term_title"),
               STRING_OBJ(((String){ .data = (char *)title, .size = len })),
               false,
               false,
               NULL,
               &err);
  buf->b_locked--;
  api_clear_error(&err);
  status_redraw_buf(buf);
}

/// Called when the terminal program wants to query the system theme.
static bool on_color_scheme_query(GhosttyTerminal ghostty FUNC_ATTR_UNUSED,
                                  void *user_data FUNC_ATTR_UNUSED, GhosttyColorScheme *out_scheme)
{
  *out_scheme = (*p_bg == 'd') ? GHOSTTY_COLOR_SCHEME_DARK : GHOSTTY_COLOR_SCHEME_LIGHT;
  return true;
}

static void term_clipboard_set(void **argv)
{
  char regname = (char)(intptr_t)argv[0];
  char *data = argv[1];

  // Split the payload into readfile()-style list (:h chansend()).
  // TODO(justinmk): drop this, support Blob in clipboard provider: #41097
  list_T *lines = tv_list_alloc(kListLenMayKnow);
  char *start = data;
  char *end;
  while ((end = strchr(start, '\n')) != NULL) {
    tv_list_append_string(lines, start, end - start);
    start = end + 1;
  }
  tv_list_append_string(lines, start, -1);
  xfree(data);

  list_T *args = tv_list_alloc(3);
  tv_list_append_list(args, lines);

  const char regtype = 'v';
  tv_list_append_string(args, &regtype, 1);

  tv_list_append_string(args, &regname, 1);
  eval_call_provider("clipboard", "set", args, true);
}

// }}}
// input handling {{{

static GhosttyMods convert_modifiers(int modifiers)
{
  GhosttyMods mods = 0;
  if (modifiers & MOD_MASK_SHIFT) {
    mods |= GHOSTTY_MODS_SHIFT;
  }
  if (modifiers & MOD_MASK_CTRL) {
    mods |= GHOSTTY_MODS_CTRL;
  }
  if (modifiers & MOD_MASK_ALT) {
    mods |= GHOSTTY_MODS_ALT;
  }
  if (modifiers & MOD_MASK_CMD) {
    mods |= GHOSTTY_MODS_SUPER;
  }
  return mods;
}

static GhosttyKey convert_key(int key)
{
  switch (key) {
  case K_BS:
    return GHOSTTY_KEY_BACKSPACE;
  case K_TAB:
  case TAB:
    return GHOSTTY_KEY_TAB;
  case Ctrl_M:
    return GHOSTTY_KEY_ENTER;
  case ESC:
    return GHOSTTY_KEY_ESCAPE;

  case K_UP:
    return GHOSTTY_KEY_ARROW_UP;
  case K_DOWN:
    return GHOSTTY_KEY_ARROW_DOWN;
  case K_LEFT:
    return GHOSTTY_KEY_ARROW_LEFT;
  case K_RIGHT:
    return GHOSTTY_KEY_ARROW_RIGHT;

  case K_INS:
    return GHOSTTY_KEY_INSERT;
  case K_DEL:
    return GHOSTTY_KEY_DELETE;
  case K_HOME:
    return GHOSTTY_KEY_HOME;
  case K_END:
    return GHOSTTY_KEY_END;
  case K_PAGEUP:
    return GHOSTTY_KEY_PAGE_UP;
  case K_PAGEDOWN:
    return GHOSTTY_KEY_PAGE_DOWN;

  case K_K0:
  case K_KINS:
    return GHOSTTY_KEY_NUMPAD_0;
  case K_K1:
  case K_KEND:
    return GHOSTTY_KEY_NUMPAD_1;
  case K_K2:
  case K_KDOWN:
    return GHOSTTY_KEY_NUMPAD_2;
  case K_K3:
  case K_KPAGEDOWN:
    return GHOSTTY_KEY_NUMPAD_3;
  case K_K4:
  case K_KLEFT:
    return GHOSTTY_KEY_NUMPAD_4;
  case K_K5:
  case K_KORIGIN:
    return GHOSTTY_KEY_NUMPAD_5;
  case K_K6:
  case K_KRIGHT:
    return GHOSTTY_KEY_NUMPAD_6;
  case K_K7:
  case K_KHOME:
    return GHOSTTY_KEY_NUMPAD_7;
  case K_K8:
  case K_KUP:
    return GHOSTTY_KEY_NUMPAD_8;
  case K_K9:
  case K_KPAGEUP:
    return GHOSTTY_KEY_NUMPAD_9;
  case K_KDEL:
  case K_KPOINT:
    return GHOSTTY_KEY_NUMPAD_DECIMAL;
  case K_KENTER:
    return GHOSTTY_KEY_NUMPAD_ENTER;
  case K_KPLUS:
    return GHOSTTY_KEY_NUMPAD_ADD;
  case K_KMINUS:
    return GHOSTTY_KEY_NUMPAD_SUBTRACT;
  case K_KMULTIPLY:
    return GHOSTTY_KEY_NUMPAD_MULTIPLY;
  case K_KDIVIDE:
    return GHOSTTY_KEY_NUMPAD_DIVIDE;
  case K_KCOMMA:
    return GHOSTTY_KEY_NUMPAD_COMMA;
  case K_KEQUAL:
    return GHOSTTY_KEY_NUMPAD_EQUAL;

  case K_F1:
    return GHOSTTY_KEY_F1;
  case K_F2:
    return GHOSTTY_KEY_F2;
  case K_F3:
    return GHOSTTY_KEY_F3;
  case K_F4:
    return GHOSTTY_KEY_F4;
  case K_F5:
    return GHOSTTY_KEY_F5;
  case K_F6:
    return GHOSTTY_KEY_F6;
  case K_F7:
    return GHOSTTY_KEY_F7;
  case K_F8:
    return GHOSTTY_KEY_F8;
  case K_F9:
    return GHOSTTY_KEY_F9;
  case K_F10:
    return GHOSTTY_KEY_F10;
  case K_F11:
    return GHOSTTY_KEY_F11;
  case K_F12:
    return GHOSTTY_KEY_F12;
  case K_F13:
    return GHOSTTY_KEY_F13;
  case K_F14:
    return GHOSTTY_KEY_F14;
  case K_F15:
    return GHOSTTY_KEY_F15;
  case K_F16:
    return GHOSTTY_KEY_F16;
  case K_F17:
    return GHOSTTY_KEY_F17;
  case K_F18:
    return GHOSTTY_KEY_F18;
  case K_F19:
    return GHOSTTY_KEY_F19;
  case K_F20:
    return GHOSTTY_KEY_F20;
  case K_F21:
    return GHOSTTY_KEY_F21;
  case K_F22:
    return GHOSTTY_KEY_F22;
  case K_F23:
    return GHOSTTY_KEY_F23;
  case K_F24:
    return GHOSTTY_KEY_F24;
  case K_F25:
    return GHOSTTY_KEY_F25;

  default:
    return GHOSTTY_KEY_UNIDENTIFIED;
  }
}

/// Encodes a mouse event and sends it to the terminal.
///
/// @param button  GHOSTTY_MOUSE_BUTTON_UNKNOWN for motion without a held button.
static void send_mouse_report(Terminal *term, GhosttyMouseAction action, GhosttyMouseButton button,
                              int row, int col, GhosttyMods mods)
  FUNC_ATTR_NONNULL_ALL
{
  // Wheel buttons are never held, so a wheel press is only in "action".
  bool any_button_pressed = term->ghostty_mouse_buttons != 0
                            || action == GHOSTTY_MOUSE_ACTION_PRESS;
  assert_ok(ghostty_mouse_encoder_set(term->ghostty_mouse_encoder,
                                      GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED,
                                      &any_button_pressed));
  assert_ok(ghostty_mouse_event_set_action(term->ghostty_mouse_event, action));
  assert_ok(ghostty_mouse_event_set_mods(term->ghostty_mouse_event, mods));
  assert_ok(ghostty_mouse_event_set_position(term->ghostty_mouse_event, (GhosttyMousePosition) {
    .x = (float)col,
    .y = (float)row,
  }));

  if (button != GHOSTTY_MOUSE_BUTTON_UNKNOWN) {
    assert_ok(ghostty_mouse_event_set_button(term->ghostty_mouse_event, button));
  } else {
    assert_ok(ghostty_mouse_event_clear_button(term->ghostty_mouse_event));
  }

  // Mouse reports are short escape sequences.
  uint8_t buf[128];
  size_t len = 0;
  GhosttyResult res = ghostty_mouse_encoder_encode(term->ghostty_mouse_encoder,
                                                   term->ghostty_mouse_event,
                                                   buf,
                                                   sizeof(buf),
                                                   &len);
  assert_ok(res);
  if (res == GHOSTTY_SUCCESS && len > 0) {
    terminal_send(term, (const char *)buf, len);
  }
}

/// @param button  GHOSTTY_MOUSE_BUTTON_UNKNOWN for motion only.
static void mouse_action(Terminal *term, GhosttyMouseButton button, int row, int col, bool pressed,
                         GhosttyMods mods)
{
  sync_mouse_encoder(term);

  send_mouse_report(term, GHOSTTY_MOUSE_ACTION_MOTION,
                    held_mouse_button(term), row, col, mods);

  if (button == GHOSTTY_MOUSE_BUTTON_UNKNOWN) {
    return;
  }

  // Wheel buttons (4-7) are only pressed, the others are held until released.
  if (button < GHOSTTY_MOUSE_BUTTON_FOUR || button > GHOSTTY_MOUSE_BUTTON_SEVEN) {
    unsigned old_buttons = term->ghostty_mouse_buttons;
    unsigned mask = 1U << button;
    term->ghostty_mouse_buttons = pressed ? old_buttons | mask : old_buttons & ~mask;
    if (term->ghostty_mouse_buttons == old_buttons) {
      return;  // A drag, or a release of a button that wasn't pressed.
    }
  }

  send_mouse_report(term,
                    pressed ? GHOSTTY_MOUSE_ACTION_PRESS : GHOSTTY_MOUSE_ACTION_RELEASE,
                    button, row, col, mods);
}

// process a mouse event while the terminal is focused. return true if the
// terminal should lose focus
static bool send_mouse_event(Terminal *term, int c, int modifiers)
{
  int row = mouse_row;
  int col = mouse_col;
  int grid = mouse_grid;
  win_T *mouse_win = mouse_find_win_inner(&grid, &row, &col);
  if (mouse_win == NULL) {
    goto end;
  }

  bool tracking = false;
  assert_ok(ghostty_terminal_get(term->ghostty, GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING, &tracking));
  int offset;
  if (!term->suspended && !term->closed
      && tracking && mouse_win->w_buffer->terminal == term && row >= 0
      && (grid > 1 || row + mouse_win->w_winbar_height < mouse_win->w_height)
      && col >= (offset = win_col_off(mouse_win))
      && (grid > 1 || col < mouse_win->w_width)) {
    // event in the terminal window and mouse events was enabled by the
    // program. translate and forward the event
    GhosttyMouseButton button = GHOSTTY_MOUSE_BUTTON_UNKNOWN;
    bool pressed = false;

    switch (c) {
    case K_LEFTDRAG:
    case K_LEFTMOUSE:
      pressed = true; FALLTHROUGH;
    case K_LEFTRELEASE:
      button = GHOSTTY_MOUSE_BUTTON_LEFT;
      break;
    case K_MIDDLEDRAG:
    case K_MIDDLEMOUSE:
      pressed = true; FALLTHROUGH;
    case K_MIDDLERELEASE:
      button = GHOSTTY_MOUSE_BUTTON_MIDDLE;
      break;
    case K_RIGHTDRAG:
    case K_RIGHTMOUSE:
      pressed = true; FALLTHROUGH;
    case K_RIGHTRELEASE:
      button = GHOSTTY_MOUSE_BUTTON_RIGHT;
      break;
    case K_X1DRAG:
    case K_X1MOUSE:
      pressed = true; FALLTHROUGH;
    case K_X1RELEASE:
      button = GHOSTTY_MOUSE_BUTTON_EIGHT;
      break;
    case K_X2DRAG:
    case K_X2MOUSE:
      pressed = true; FALLTHROUGH;
    case K_X2RELEASE:
      button = GHOSTTY_MOUSE_BUTTON_NINE;
      break;
    case K_MOUSEDOWN:
      pressed = true;
      button = GHOSTTY_MOUSE_BUTTON_FOUR;
      break;
    case K_MOUSEUP:
      pressed = true;
      button = GHOSTTY_MOUSE_BUTTON_FIVE;
      break;
    case K_MOUSERIGHT:
      pressed = true;
      button = GHOSTTY_MOUSE_BUTTON_SIX;
      break;
    case K_MOUSELEFT:
      pressed = true;
      button = GHOSTTY_MOUSE_BUTTON_SEVEN;
      break;
    case K_MOUSEMOVE:
      break;
    default:
      return false;
    }

    GhosttyMods mods = convert_modifiers(modifiers);
    mouse_action(term, button, row, col - offset, pressed, mods);
    return false;
  }

  if (c == K_MOUSEUP || c == K_MOUSEDOWN || c == K_MOUSELEFT || c == K_MOUSERIGHT) {
    win_T *save_curwin = curwin;
    // switch window/buffer to perform the scroll
    curwin = mouse_win;
    curbuf = curwin->w_buffer;

    cmdarg_T cap;
    oparg_T oa;
    CLEAR_FIELD(cap);
    clear_oparg(&oa);
    cap.oap = &oa;

    switch (cap.cmdchar = c) {
    case K_MOUSEUP:
      cap.arg = MSCR_UP;
      break;
    case K_MOUSEDOWN:
      cap.arg = MSCR_DOWN;
      break;
    case K_MOUSELEFT:
      cap.arg = MSCR_LEFT;
      break;
    case K_MOUSERIGHT:
      cap.arg = MSCR_RIGHT;
      break;
    default:
      abort();
    }

    // Call the common mouse scroll function shared with other modes.
    do_mousescroll(&cap);

    curwin->w_redr_status = true;
    curwin = save_curwin;
    curbuf = curwin->w_buffer;
    redraw_later(mouse_win, UPD_NOT_VALID);
    invalidate_terminal(term, -1, -1);
    // Only need to exit focus if the scrolled window is the terminal window
    return mouse_win == curwin;
  }

end:
  // Ignore left release action if it was not forwarded to prevent
  // leaving Terminal mode after entering to it using a mouse.
  if ((c == K_LEFTRELEASE && mouse_win != NULL && mouse_win->w_buffer->terminal == term)
      || c == K_MOUSEMOVE) {
    return false;
  }

  requeue_key(vgetc_char, vgetc_mod_mask, 0, true);
  return true;
}

// }}}
// terminal buffer refresh & misc {{{

/// Copies the text of "cells" into term->textbuf and returns its length. Stops after "end_col"
/// columns or when the buffer is full, and trims trailing blank cells unless they're styled.
static size_t fetch_row_cells(Terminal *term, GhosttyRenderStateRowCells cells, int end_col)
  FUNC_ATTR_NONNULL_ALL
{
  int col = 0;
  size_t line_len = 0;
  char *ptr = term->textbuf;

  // Stop when a cell might not fit, keeping room for the trailing NUL.
  while (col < end_col && (size_t)(ptr - term->textbuf) < TEXTBUF_SIZE - MAX_SCHAR_SIZE
         && ghostty_render_state_row_cells_next(cells)) {
    GhosttyCell cell = 0;
    assert_ok(ghostty_render_state_row_cells_get(cells,
                                                 GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW,
                                                 &cell));
    GhosttyCellWide wide = GHOSTTY_CELL_WIDE_NARROW;
    assert_ok(ghostty_cell_get(cell, GHOSTTY_CELL_DATA_WIDE, &wide));
    if (wide != GHOSTTY_CELL_WIDE_SPACER_TAIL) {
      size_t len = cell_text(cells, ptr);
      if (len > 0) {
        ptr += len;
        line_len = (size_t)(ptr - term->textbuf);
      } else {
        // Blank cells are spaces, trimmed at the end of the line unless they're styled.
        *ptr++ = ' ';
        bool has_styling = false;
        assert_ok(ghostty_render_state_row_cells_get(cells,
                                                     GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_HAS_STYLING,
                                                     &has_styling));
        if (has_styling) {
          line_len = (size_t)(ptr - term->textbuf);
        }
      }
    }
    col++;
  }

  term->textbuf[line_len] = NUL;
  return line_len;
}

/// Mirrors Ghostty scrollback rows [row, end) into the buffer.
///
/// Scrollback rows are displayed as buffer lines, so scrolling the window does not move Ghostty's
/// viewport. Because render states only expose the current viewport, we temporarily move it through
/// the history in screen-sized steps, read each viewport, then restore it to the active area.
///
/// @param insert  Append rows if true, otherwise replace existing lines.
static void mirror_scrollback_rows(Terminal *term, buf_T *buf, size_t row, size_t end, bool insert)
  FUNC_ATTR_NONNULL_ALL
{
  while (row < end) {
    GhosttyTerminalScrollViewport viewport = {
      .tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW,
      .value.row = row,
    };
    assert_ok(ghostty_terminal_scroll_viewport(term->ghostty, viewport));
    assert_ok(ghostty_render_state_update(term->ghostty_render_state, term->ghostty));
    assert_ok(ghostty_render_state_get(term->ghostty_render_state,
                                       GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR,
                                       &term->ghostty_render_row_iterator));

    size_t chunk_end = MIN(row + (size_t)term->height, end);
    while (row < chunk_end) {
      if (!ghostty_render_state_row_iterator_next(term->ghostty_render_row_iterator)) {
        break;
      }
      GhosttyRenderStateRowCells cells = term->ghostty_render_row_cells;
      assert_ok(ghostty_render_state_row_get(term->ghostty_render_row_iterator,
                                             GHOSTTY_RENDER_STATE_ROW_DATA_CELLS,
                                             &cells));
      (void)fetch_row_cells(term, cells, term->width);
      linenr_T linenr = (linenr_T)row + 1;
      if (insert) {
        ml_append_buf(buf, (linenr_T)row, term->textbuf, 0, false);
        appended_lines_buf(buf, (linenr_T)row, 1);
      } else if (linenr <= buf->b_ml.ml_line_count) {
        ml_replace_buf(buf, linenr, term->textbuf, true, false);
      } else {
        ml_append_buf(buf, buf->b_ml.ml_line_count, term->textbuf, 0, false);
        appended_lines_buf(buf, buf->b_ml.ml_line_count, 1);
      }
      row++;
    }
    if (row < chunk_end) {
      break;
    }
  }
  assert_ok(ghostty_terminal_scroll_viewport(term->ghostty,
                                             (GhosttyTerminalScrollViewport) {
    .tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM,
  }));
  // Restore the render state before refresh_screen() reads it. Damage was already collected when
  // the refresh started, so the dirty state from moving the viewport can be dropped.
  assert_ok(ghostty_render_state_update(term->ghostty_render_state, term->ghostty));
  assert_ok(ghostty_render_state_clean(term->ghostty_render_state));
}

// queue a terminal instance for refresh
static void invalidate_terminal(Terminal *term, int start_row, int end_row)
{
  if (start_row != -1 && end_row != -1) {
    term->invalid_start = MIN(term->invalid_start, start_row);
    term->invalid_end = MAX(term->invalid_end, end_row);
  }

  // During synchronized output (mode 2026), accumulate damage but defer
  // the actual refresh until the synchronized update ends. A resize ends it.
  if (term->synchronized_output && !term->pending.resize) {
    return;
  }

  set_put(ptr_t, &invalidated_terminals, term);
  if (!refresh_pending) {
    time_watcher_start(&refresh_timer, refresh_timer_cb, REFRESH_DELAY, 0);
    refresh_pending = true;
  }
}

/// Updates the render state from Ghostty and adds the rows it reports as dirty to the invalid range.
///
/// Called when refreshing the buffer, so the buffer text, attributes and cursor all come from the
/// same snapshot, and output received between refreshes is only processed once.
///
/// We're currently handling invalid terminal rows as a single range, so partial Ghostty damage is
/// collapsed to the smallest range covering every dirty row. After this returns, Ghostty's render
/// state has been fully reset to not dirty.
static void update_render_state(Terminal *term)
  FUNC_ATTR_NONNULL_ALL
{
  assert_ok(ghostty_render_state_update(term->ghostty_render_state,
                                        term->ghostty));
  fetch_cursor(term);

  // Switching screens makes all rows dirty, so they're invalidated below.
  GhosttyTerminalScreen screen = GHOSTTY_TERMINAL_SCREEN_PRIMARY;
  assert_ok(ghostty_terminal_get(term->ghostty, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen));
  term->in_altscreen = screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE;

  assert_ok(ghostty_render_state_get(term->ghostty_render_state,
                                     GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR,
                                     &term->ghostty_render_row_iterator));
  int dirty_start = INT_MAX;
  int dirty_end = -1;
  uint16_t row;
  while (ghostty_render_state_row_iterator_next_dirty(term->ghostty_render_row_iterator, &row)) {
    dirty_start = MIN(dirty_start, row);
    dirty_end = row + 1;
  }
  term->invalid_start = MIN(term->invalid_start, dirty_start);
  term->invalid_end = MAX(term->invalid_end, dirty_end);
  assert_ok(ghostty_render_state_clean(term->ghostty_render_state));
}

/// Refreshes "term" now if it is waiting for the refresh timer.
static void flush_refresh(Terminal *term)
{
  if (set_has(ptr_t, &invalidated_terminals, term)) {
    block_autocmds();
    refresh_terminal(term);
    unblock_autocmds();
    set_del(ptr_t, &invalidated_terminals, term);
  }
}

/// Normally refresh_timer_cb() is called when processing main_loop.events, but with
/// partial mappings main_loop.events isn't processed, while terminal buffers still
/// need refreshing after processing a key, so call this function before redrawing.
void terminal_check_refresh(void)
{
  multiqueue_process_events(refresh_timer.events);
}

static void refresh_terminal(Terminal *term)
{
  buf_T *buf = handle_get_buffer(term->buf_handle);
  if (!buf) {
    // Destroyed by `buf_freeall()`. Do not do anything else.
    return;
  }
  linenr_T ml_before = buf->b_ml.ml_line_count;

  TerminalViewAnchors anchors = KV_INITIAL_VALUE;
  bool resized = refresh_size(term, buf, &anchors);
  update_render_state(term);
  refresh_scrollback(term, buf, resized);
  refresh_screen(term, buf);

  int ml_added = buf->b_ml.ml_line_count - ml_before;
  adjust_topline_cursor(term, buf, ml_added);
  restore_window_views(buf, &anchors);

  // Resized window may have scrolled horizontally to keep its cursor in-view using the old terminal
  // size. Reset the scroll, and let curs_columns correct it if that sends the cursor out-of-view.
  if (resized) {
    FOR_ALL_TAB_WINDOWS(tp, wp) {
      if (wp->w_buffer == buf && wp->w_leftcol != 0) {
        wp->w_leftcol = 0;
        curs_columns(wp, true);
      }
    }
  }

  // Copy pending events back to the main event queue
  multiqueue_move_events(main_loop.events, term->pending.events);
}

static void refresh_cursor(Terminal *term, bool *cursor_visible)
  FUNC_ATTR_NONNULL_ALL
{
  if (!is_focused(term)) {
    return;
  }
  if (term->cursor.visible != *cursor_visible) {
    *cursor_visible = term->cursor.visible;
    if (*cursor_visible) {
      ui_busy_stop();
    } else {
      ui_busy_start();
    }
  }

  if (!term->pending.cursor) {
    return;
  }
  term->pending.cursor = false;

  if (term->cursor.blink) {
    // For the TUI, this value doesn't actually matter, as long as it's non-zero. The terminal
    // emulator dictates the blink frequency, not the application.
    // For GUIs we just pick an arbitrary value, for now.
    shape_table[SHAPE_IDX_TERM].blinkon = 500;
    shape_table[SHAPE_IDX_TERM].blinkoff = 500;
  } else {
    shape_table[SHAPE_IDX_TERM].blinkon = 0;
    shape_table[SHAPE_IDX_TERM].blinkoff = 0;
  }

  switch (term->cursor.shape) {
  case GHOSTTY_CURSOR_STYLE_BLOCK:
  case GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW:
    shape_table[SHAPE_IDX_TERM].shape = SHAPE_BLOCK;
    break;
  case GHOSTTY_CURSOR_STYLE_UNDERLINE:
    shape_table[SHAPE_IDX_TERM].shape = SHAPE_HOR;
    shape_table[SHAPE_IDX_TERM].percentage = 20;
    break;
  case GHOSTTY_CURSOR_STYLE_BAR:
    shape_table[SHAPE_IDX_TERM].shape = SHAPE_VER;
    shape_table[SHAPE_IDX_TERM].percentage = 25;
    break;
  case GHOSTTY_CURSOR_STYLE_MAX_VALUE:
    abort();
  }

  ui_mode_info_set();
}

/// Calls refresh_terminal() on all invalidated_terminals.
static void refresh_timer_cb(TimeWatcher *watcher, void *data)
{
  refresh_pending = false;
  if (exiting) {  // Cannot redraw (requires event loop) during teardown/exit.
    return;
  }

  // Don't process autocommands while updating terminal buffers.
  block_autocmds();
  // Refreshing one terminal may poll for output to another, which should not
  // interfere with the set_foreach() below.
  Set(ptr_t) to_refresh = invalidated_terminals;
  invalidated_terminals = (Set(ptr_t)) SET_INIT;

  Terminal *term;
  set_foreach(&to_refresh, term, {
    // Skip terminals in synchronized output — they will be refreshed
    // when the synchronized update ends (mode 2026 reset), or resized.
    if (!term->synchronized_output || term->pending.resize) {
      refresh_terminal(term);
    }
  });

  set_destroy(ptr_t, &to_refresh);
  unblock_autocmds();
}

/// Resizes the Ghostty terminal to its pending size, adding the views of the windows that show it
/// to "anchors" beforehand. Returns whether the size changed.
static bool refresh_size(Terminal *term, buf_T *buf, TerminalViewAnchors *anchors)
  FUNC_ATTR_NONNULL_ALL
{
  if (!term->pending.resize || term->closed) {
    return false;
  }

  term->pending.resize = false;
  uint16_t width = term->pending.width;
  uint16_t height = term->pending.height;
  if (width == term->width && height == term->height) {
    return false;
  }

  anchor_window_views(term, buf, anchors);
  // Reflow changes the "size" of each row! Don't prune until the new size is in place.
  assert_ok(ghostty_terminal_set(term->ghostty, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES,
                                 &(size_t){ SIZE_MAX }));
  assert_ok(ghostty_terminal_resize(term->ghostty, width, height, 0, 0));
  term->width = width;
  term->height = height;
  set_scrollback_limit(term, (size_t)buf->b_p_scbk, true);
  set_mouse_encoder_size(term, width, height);
  term->invalid_start = 0;
  term->invalid_end = term->height;
  term->opts.resize_cb((uint16_t)term->width, (uint16_t)term->height, term->opts.data);
  return true;
}

/// Sets Ghostty's scrollback byte limit to fit `lines` rows of history plus the screen, at the
/// widest possible window width: 'columns' (minimum 80). Narrower rows cost less (see `fitRows()`
/// in Ghostty's page.zig), so unlike a line limit, _narrowing_ the terminal doesn't prune history.
///
/// @param keep_history Don't prune the current history (after a reflow): a line wrapped into
///                     narrower rows can cost more than the estimate, e.g. 80 chars at 79 columns.
static void set_scrollback_limit(Terminal *term, size_t lines, bool keep_history)
  FUNC_ATTR_NONNULL_ALL
{
  lines = MIN(lines, SB_MAX);  // 'scrollback' is -1 until TermOpen: (size_t)-1 => SB_MAX.
  GhosttyTerminalMemoryUsage mem = GHOSTTY_INIT_SIZED(GhosttyTerminalMemoryUsage);
  assert_ok(ghostty_terminal_get(term->ghostty, GHOSTTY_TERMINAL_DATA_MEMORY_USAGE, &mem));
  assert(mem.primary_pages > 0);  // The primary screen always has a page.
  uint64_t page_bytes = mem.primary_resident_bytes / mem.primary_pages;
  // Row header + cells, +12.5% for per-page tables (styles, graphemes, …): measured +7.5%.
  uint64_t row_bytes = (8 + 8 * (uint64_t)MAX(Columns, 80)) * 9 / 8;
  // +2 pages: the limit rounds down to whole pages, and the newest page may be nearly empty.
  uint64_t max_bytes = (lines + (uint64_t)term->height) * row_bytes + 2 * page_bytes;
  if (keep_history) {
    max_bytes = MAX(max_bytes, mem.primary_resident_bytes);
  }
  assert_ok(ghostty_terminal_set(term->ghostty, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES,
                                 &(size_t){ (size_t)MIN(max_bytes, SIZE_MAX) }));
}

void on_scrollback_option_changed(Terminal *term, size_t limit, bool force_refresh)
{
  set_scrollback_limit(term, limit, false);
  if (force_refresh) {
    refresh_terminal(term);
  }
}

/// Deletes up to "count" lines from the top of the buffer, for rows that Ghostty removed from the
/// scrollback. Always keeps at least one line.
static void delete_scrollback_lines(buf_T *buf, size_t count)
  FUNC_ATTR_NONNULL_ALL
{
  count = MIN(count, (size_t)buf->b_ml.ml_line_count - 1);
  if (count == 0) {
    return;
  }
  mark_adjust_buf(buf, 1, (linenr_T)count, MAXLNUM, -(linenr_T)count, true, kMarkAdjustTerm,
                  kExtmarkUndo);
  for (size_t i = 0; i < count; i++) {
    ml_delete_buf(buf, 1, false);
  }
  deleted_lines_buf(buf, 1, (linenr_T)count);
}

// Refresh the scrollback of an invalidated terminal.
static void refresh_scrollback(Terminal *term, buf_T *buf, bool resized)
{
  // Buffer update callbacks may poll for uv events.
  // Avoid polling for output to the same terminal as the one being refreshed.
  term->opts.read_pause_cb(true, term->opts.data);

  int height = term->height;

  if (term->in_altscreen) {
    linenr_T target_line_count = (linenr_T)(term->scrollback_rows + (size_t)height);
    FOR_ALL_TAB_WINDOWS(tp, wp) {
      if (!is_ctx_win(wp) && wp->w_buffer == buf) {
        target_line_count = MAX(target_line_count,
                                (linenr_T)(term->scrollback_rows + (size_t)wp->w_view_height));
      }
    }
    while (buf->b_ml.ml_line_count > target_line_count && buf->b_ml.ml_line_count > 1) {
      ml_delete_buf(buf, buf->b_ml.ml_line_count, false);
      deleted_lines_buf(buf, buf->b_ml.ml_line_count, 1);
    }
    while (buf->b_ml.ml_line_count < target_line_count) {
      ml_append_buf(buf, buf->b_ml.ml_line_count, "", 0, false);
      appended_lines_buf(buf, buf->b_ml.ml_line_count, 1);
    }
    term->opts.read_pause_cb(false, term->opts.data);
    return;
  }

  size_t scrollback_rows = get_history_rows(term);
  size_t old_scrollback_rows = term->scrollback_rows;
  term->scrollback_rows = scrollback_rows;

  if (!resized) {
    // Delete the rows Ghostty removed from the top.
    size_t dropped = count_dropped_rows(term);
    delete_scrollback_lines(buf, dropped);
    old_scrollback_rows -= MIN(dropped, old_scrollback_rows);

    if (old_scrollback_rows < scrollback_rows) {
      mirror_scrollback_rows(term, buf, old_scrollback_rows, scrollback_rows, true);
    } else {
      delete_scrollback_lines(buf, old_scrollback_rows - scrollback_rows);
    }
  }

  linenr_T target_line_count = (linenr_T)(scrollback_rows + (size_t)height);
  while (buf->b_ml.ml_line_count < target_line_count) {
    ml_append_buf(buf, buf->b_ml.ml_line_count, "", 0, false);
    appended_lines_buf(buf, buf->b_ml.ml_line_count, 1);
  }
  if (resized && scrollback_rows >= old_scrollback_rows) {
    // The active screen shrank while history was preserved. Remove obsolete
    // screen rows from the bottom without shifting saved window views.
    while (buf->b_ml.ml_line_count > target_line_count) {
      ml_delete_buf(buf, buf->b_ml.ml_line_count, false);
      deleted_lines_buf(buf, buf->b_ml.ml_line_count, 1);
    }
  } else if (buf->b_ml.ml_line_count > target_line_count) {
    delete_scrollback_lines(buf, (size_t)(buf->b_ml.ml_line_count - target_line_count));
  }

  if (resized) {
    mirror_scrollback_rows(term, buf, 0, scrollback_rows, false);
    if (scrollback_rows > 0) {
      changed_lines(buf, 1, 0, (linenr_T)scrollback_rows + 1, 0, true);
    }
  }

  set_scrollback_anchors(term);
  term->opts.read_pause_cb(false, term->opts.data);
}

/// Moves the scrollback anchors to the first active row and to the cursor row.
///
/// The second anchor goes on the cursor row rather than the last row because Ghostty doesn't trim
/// blank rows with tracked pins when shrinking, and the cursor row already has one.
static void set_scrollback_anchors(Terminal *term)
  FUNC_ATTR_NONNULL_ALL
{
  for (size_t i = 0; i < ARRAY_SIZE(term->scrollback_anchors); i++) {
    GhosttyPoint point = {
      .tag = GHOSTTY_POINT_TAG_ACTIVE,
      .value.coordinate = { .x = 0, .y = i == 0 ? 0 : (uint32_t)term->cursor.row },
    };
    assert_ok(ghostty_tracked_grid_ref_set(term->scrollback_anchors[i].ref, term->ghostty,
                                           point));
    GhosttyPointCoordinate anchor = { 0 };
    assert_ok(ghostty_tracked_grid_ref_point(term->scrollback_anchors[i].ref,
                                             GHOSTTY_POINT_TAG_SCREEN, &anchor));
    term->scrollback_anchors[i].row = anchor.y;
  }
}

/// Returns how many rows Ghostty pruned from the top of its screen since the last refresh, or
/// SIZE_MAX if all the rows mirrored in the buffer were pruned.
static size_t count_dropped_rows(Terminal *term)
  FUNC_ATTR_NONNULL_ALL
{
  for (size_t i = 0; i < ARRAY_SIZE(term->scrollback_anchors); i++) {
    GhosttyPointCoordinate anchor = { 0 };
    GhosttyResult result = ghostty_tracked_grid_ref_point(term->scrollback_anchors[i].ref,
                                                          GHOSTTY_POINT_TAG_SCREEN, &anchor);
    if (result == GHOSTTY_SUCCESS) {
      size_t row = term->scrollback_anchors[i].row;
      return row > anchor.y ? row - anchor.y : 0;
    } else if (result != GHOSTTY_NO_VALUE) {
      assert_ok(result);
    }
  }
  return SIZE_MAX;
}

// Refresh the screen (visible part of the buffer when the terminal is
// focused) of a invalidated terminal
static void refresh_screen(Terminal *term, buf_T *buf)
{
  int changed = 0;
  int added = 0;
  int height = term->height;
  int width = term->width;
  // Terminal height may have decreased before `invalid_end` reflects it.
  term->invalid_end = MIN(term->invalid_end, height);

  // There are no invalid rows.
  if (term->invalid_start >= term->invalid_end) {
    term->invalid_start = INT_MAX;
    term->invalid_end = -1;
    return;
  }

  assert_ok(ghostty_render_state_get(term->ghostty_render_state,
                                     GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR,
                                     &term->ghostty_render_row_iterator));

  bool has_row = true;
  for (int r = 0; r < term->invalid_end; r++) {
    if (has_row) {
      has_row = ghostty_render_state_row_iterator_next(term->ghostty_render_row_iterator);
    }
    if (r < term->invalid_start) {
      continue;
    }

    if (has_row) {
      GhosttyRenderStateRowCells cells = term->ghostty_render_row_cells;
      assert_ok(ghostty_render_state_row_get(term->ghostty_render_row_iterator,
                                             GHOSTTY_RENDER_STATE_ROW_DATA_CELLS,
                                             &cells));
      (void)fetch_row_cells(term, cells, width);
    } else {
      term->textbuf[0] = NUL;
    }

    int linenr = row_to_linenr(term, r);
    while (buf->b_ml.ml_line_count < linenr - 1) {
      ml_append_buf(buf, buf->b_ml.ml_line_count, "", 0, false);
      added++;
    }
    if (linenr <= buf->b_ml.ml_line_count) {
      ml_replace_buf(buf, linenr, term->textbuf, true, false);
      changed++;
    } else {
      ml_append_buf(buf, linenr - 1, term->textbuf, 0, false);
      added++;
    }
  }
  int change_start = row_to_linenr(term, term->invalid_start);
  int change_end = change_start + changed;
  term->invalid_start = INT_MAX;
  term->invalid_end = -1;
  // Call this after resetting the invalid region, as buffer update callbacks may
  // poll for terminal output and lead to new invalidations.
  changed_lines(buf, change_start, 0, change_end, added, true);
}

static void adjust_topline_cursor(Terminal *term, buf_T *buf, int added)
{
  linenr_T ml_end = buf->b_ml.ml_line_count;

  FOR_ALL_TAB_WINDOWS(tp, wp) {
    if (wp->w_buffer == buf) {
      if (wp == curwin && is_focused(term)) {
        // Move window cursor to terminal cursor's position and "follow" output.
        move_cursor_to_terminal_cursor(curwin, true);
        continue;
      }

      if (wp->w_term_follow) {
        move_cursor_to_terminal_cursor(wp, false);
        // Scroll for 'scrolloff' now, as the same scroll at the next redraw would look like the
        // user's.
        validate_cursor(wp);
        record_follow_view(wp);
        continue;
      }

      bool following = ml_end == wp->w_cursor.lnum + added;  // cursor at end?
      if (following) {
        // "Follow" the terminal output
        wp->w_cursor.lnum = ml_end;
        set_topline(wp, MAX(wp->w_cursor.lnum - wp->w_view_height + 1, 1));
      } else {
        // Ensure valid cursor for each window displaying this terminal.
        wp->w_cursor.lnum = MIN(wp->w_cursor.lnum, ml_end);
      }
      mb_check_adjust_col(wp);
    }
  }

  if (ml_end == buf->b_last_cursor.mark.lnum + added) {
    buf->b_last_cursor.mark.lnum = ml_end;
  }

  for (size_t i = 0; i < kv_size(buf->b_wininfo); i++) {
    WinInfo *wip = kv_A(buf->b_wininfo, i);
    if (ml_end == wip->wi_mark.mark.lnum + added) {
      wip->wi_mark.mark.lnum = ml_end;
    }
  }
}

/// Adds to "anchors" the cells at the start of the top line and under the cursor of each window that
/// shows the terminal without following its output.
static void anchor_window_views(Terminal *term, buf_T *buf, TerminalViewAnchors *anchors)
  FUNC_ATTR_NONNULL_ALL
{
  if (term->in_altscreen) {
    return;
  }

  size_t dropped = count_dropped_rows(term);
  FOR_ALL_TAB_WINDOWS(tp, wp) {
    if (wp->w_buffer != buf || is_ctx_win(wp) || (wp == curwin && is_focused(term))
        || wp->w_term_follow || wp->w_cursor.lnum == buf->b_ml.ml_line_count) {
      continue;
    }
    colnr_T cursor_vcol = 0;
    getvcol(wp, &wp->w_cursor, &cursor_vcol, NULL, NULL, 0);
    TerminalViewAnchor anchor = { .win = wp->handle };
    if (track_buffer_cell(term, wp->w_topline, 0, dropped, &anchor.topline)
        && track_buffer_cell(term, wp->w_cursor.lnum, cursor_vcol, dropped, &anchor.cursor)) {
      kv_push(*anchors, anchor);
    } else {
      ghostty_tracked_grid_ref_free(anchor.topline);
    }
  }
}

/// Tracks the Ghostty cell mirrored in buffer line "lnum" at virtual column "vcol", where "dropped"
/// is the number of rows Ghostty pruned from the top of its screen since the last refresh. Returns
/// false if the cell's row was pruned.
static bool track_buffer_cell(Terminal *term, linenr_T lnum, colnr_T vcol, size_t dropped,
                              GhosttyTrackedGridRef *ref)
  FUNC_ATTR_NONNULL_ALL
{
  if (dropped == SIZE_MAX || (size_t)lnum <= dropped) {
    return false;
  }
  GhosttyPoint point = {
    .tag = GHOSTTY_POINT_TAG_SCREEN,
    .value.coordinate = {
      .x = (uint16_t)MIN(vcol, term->width - 1),
      .y = (uint32_t)((size_t)lnum - 1 - dropped),
    },
  };
  return ghostty_terminal_grid_ref_track(term->ghostty, point, ref) == GHOSTTY_SUCCESS;
}

/// Moves the top line and cursor of each window in "anchors" to the buffer positions that mirror
/// their tracked cells, then frees "anchors".
static void restore_window_views(buf_T *buf, TerminalViewAnchors *anchors)
  FUNC_ATTR_NONNULL_ALL
{
  for (size_t i = 0; i < kv_size(*anchors); i++) {
    TerminalViewAnchor anchor = kv_A(*anchors, i);
    win_T *wp = handle_get_window(anchor.win);
    GhosttyPointCoordinate top = { 0 };
    GhosttyPointCoordinate cursor = { 0 };
    if (wp && wp->w_buffer == buf
        && ghostty_tracked_grid_ref_point(anchor.topline, GHOSTTY_POINT_TAG_SCREEN,
                                          &top) == GHOSTTY_SUCCESS
        && ghostty_tracked_grid_ref_point(anchor.cursor, GHOSTTY_POINT_TAG_SCREEN,
                                          &cursor) == GHOSTTY_SUCCESS) {
      linenr_T line_count = buf->b_ml.ml_line_count;
      set_topline(wp, MIN((linenr_T)top.y + 1, line_count));
      wp->w_cursor.lnum = MIN((linenr_T)cursor.y + 1, line_count);
      wp->w_cursor.col = vcol2col(wp, wp->w_cursor.lnum, cursor.x, NULL);
      wp->w_cursor.coladd = 0;
      wp->w_set_curswant = true;
      mb_check_adjust_col(wp);
    }
    ghostty_tracked_grid_ref_free(anchor.topline);
    ghostty_tracked_grid_ref_free(anchor.cursor);
  }
  kv_destroy(*anchors);
}

static int row_to_linenr(Terminal *term, int row)
{
  return row != INT_MAX ? row + (int)term->scrollback_rows + 1 : INT_MAX;
}

static bool is_focused(Terminal *term)
{
  return State & MODE_TERMINAL && curbuf->terminal == term;
}

static char *get_config_string(buf_T *buf, char *key, Arena *arena)
  FUNC_ATTR_NONNULL_ALL
{
  Error err = ERROR_INIT;

  Object obj = dict_get_value(buf->b_vars, cstr_as_string(key), arena, &err);
  api_clear_error(&err);
  if (obj.type == kObjectTypeNil) {
    obj = dict_get_value(get_globvar_dict(), cstr_as_string(key), arena, &err);
    api_clear_error(&err);
  }
  if (obj.type == kObjectTypeString) {
    return obj.data.string.data;
  }
  return NULL;
}

// }}}

// vim: foldmethod=marker
