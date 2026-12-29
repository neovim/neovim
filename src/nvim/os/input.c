#include <assert.h>
#include <limits.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <uv.h>

#include "nvim/api/private/defs.h"
#include "nvim/ascii_defs.h"
#include "nvim/autocmd.h"
#include "nvim/autocmd_defs.h"
#include "nvim/buffer_defs.h"
#include "nvim/eval.h"
#include "nvim/eval/typval_defs.h"
#include "nvim/eval/vars.h"
#include "nvim/eval_defs.h"
#include "nvim/event/loop.h"
#include "nvim/event/multiqueue.h"
#include "nvim/globals.h"
#include "nvim/input.h"
#include "nvim/insexpand.h"
#include "nvim/keycodes.h"
#include "nvim/log.h"
#include "nvim/lua/executor.h"
#include "nvim/macros_defs.h"
#include "nvim/main.h"
#include "nvim/mouse.h"
#include "nvim/msgpack_rpc/channel.h"
#include "nvim/option_vars.h"
#include "nvim/os/input.h"
#include "nvim/os/os_defs.h"
#include "nvim/os/time.h"
#include "nvim/popupmenu.h"
#include "nvim/profile.h"
#include "nvim/state.h"
#include "nvim/state_defs.h"
#include "nvim/types_defs.h"

#define READ_BUFFER_SIZE 0xfff
#define INPUT_BUFFER_SIZE ((READ_BUFFER_SIZE * 4) + MAX_KEY_CODE_LEN)
#define BREAKCHECK_NS (20 * 1000000)  // 20ms.

static char input_buffer[INPUT_BUFFER_SIZE];
static char *input_read_pos = input_buffer;
static char *input_write_pos = input_buffer;

/// What inbuf_poll() is doing.
typedef enum {
  kPollNone,
  kPollInput,     ///< Polling input; the caller processes `main_loop.events`.
  kPollBlocking,  ///< Waiting for input; nobody processes `main_loop.events`.
} PollState;

static PollState polling = kPollNone;
static uint64_t cursorhold_time = 0;  ///< Time (ns) spent waiting for CursorHold event.
static int cursorhold_tb_change_cnt = 0;  ///< tb_change_cnt when waiting started
static unsigned breakcheck_count = 0;
static int orig_mouse_grid = 0;  ///< Position of the last mouse event.
static int orig_mouse_row = -1;  ///< -1: unknown.
static int orig_mouse_col = 0;

#include "os/input.c.generated.h"

static void cursorhold_event(void **argv)
{
  event_T event = State & MODE_INSERT ? EVENT_CURSORHOLDI : EVENT_CURSORHOLD;
  apply_autocmds(event, NULL, NULL, false, curbuf);
  did_cursorhold = true;
}

static void create_cursorhold_event(bool events_enabled)
{
  // If events are enabled and the queue has any items, this function should not
  // have been called (`inbuf_poll` would return true).
  // TODO(tarruda): Cursorhold should be implemented as a timer set during the
  // `state_check` callback for the states where it can be triggered.
  assert(!events_enabled || multiqueue_empty(main_loop.events));
  multiqueue_put(main_loop.events, cursorhold_event, NULL);
}

static void reset_cursorhold_wait(int tb_change_cnt)
{
  cursorhold_time = 0;
  cursorhold_tb_change_cnt = tb_change_cnt;
}

/// Reads OS input into `buf`, and consumes pending events while waiting (if `ms != 0`).
///
/// - Consumes available input received from the OS.
/// - Consumes pending events.
/// - Manages CursorHold events.
/// - Handles EOF conditions.
///
/// Originally based on the Vim `mch_inchar` function.
///
/// @param buf Buffer to store consumed input.
/// @param maxlen Maximum bytes to read into `buf`, or 0 to skip reading.
/// @param ms Timeout in milliseconds. -1 for indefinite wait, 0 for no wait.
/// @param tb_change_cnt Used to detect when typeahead changes.
/// @param events (optional) Events to process.
/// @return Bytes read into buf, or 0 if no input was read
int input_get(uint8_t *buf, int maxlen, int ms, int tb_change_cnt, MultiQueue *events)
{
  assert((maxlen > 0 && buf != NULL) || maxlen == 0);
  // This check is needed so that feeding typeahead from RPC can prevent CursorHold.
  if (tb_change_cnt != cursorhold_tb_change_cnt) {
    reset_cursorhold_wait(tb_change_cnt);
  }

#define TRY_READ() \
  do { \
    if (maxlen && input_available()) { \
      reset_cursorhold_wait(tb_change_cnt); \
      size_t to_read = MIN((size_t)maxlen, input_available()); \
      memcpy(buf, input_read_pos, to_read); \
      input_read_pos += to_read; \
      /* This is safe because INPUT_BUFFER_SIZE fits in an int. */ \
      assert(to_read <= INT_MAX); \
      return (int)to_read; \
    } \
  } while (0)

  TRY_READ();

  if (ms >= 0) {
    if (!inbuf_poll(ms, events)) {
      return 0;
    }
  } else {
    uint64_t wait_start = os_hrtime();
    cursorhold_time = MIN(cursorhold_time, (uint64_t)p_ut * 1000000);
    // When an autocomplete is pending, wake at the sooner of
    // 'autocompletedelay' and 'updatetime' so the delay does not postpone
    // CursorHold.  Once CursorHold has fired, only the delay is left.
    // Gate the injection like trigger_cursorhold() so the deferred key
    // cannot fire while outside Insert mode, but do still fire the key
    // when recording a register (gotchars_add_byte() will ignore it).
    bool delay_pending = ins_compl_autocomplete_pending() && p_acl > 0
                         && typebuf.tb_len == 0
                         && !ins_compl_active()
                         && (get_real_state() & MODE_INSERT) != 0;
    // Measure the delay from when it was armed (the keystroke), so a
    // CursorHold returning in between does not push the popup back.
    int64_t wait_time = p_ut - (int64_t)(cursorhold_time / 1000000);
    if (delay_pending) {
      int64_t delay_left = p_acl - ins_compl_autocomplete_elapsed();
      wait_time = MIN(MAX(delay_left, 0), wait_time);
    }
    if (!inbuf_poll((int)wait_time, events)) {
      if (got_int) {
        return 0;
      }
      if (silent_mode) {
        // Ran out of input: exit silent/batch-mode (-es/-Es).
        getout(0);
      }
      // The 'autocompletedelay' expired: trigger the popup.  When
      // 'updatetime' is shorter, fall through to CursorHold instead.
      if (delay_pending && ins_compl_autocomplete_elapsed() >= p_acl
          && (buf == NULL || maxlen >= 3) && !typebuf_changed(tb_change_cnt)) {
        if (buf == NULL) {
          uint8_t ibuf[3];
          ibuf[0] = K_SPECIAL;
          ibuf[1] = KS_EXTRA;
          ibuf[2] = KE_COMPLETE_DELAY;
          input_enqueue_raw((char *)ibuf, 3);
          return 0;
        }
        buf[0] = K_SPECIAL;
        buf[1] = KS_EXTRA;
        buf[2] = KE_COMPLETE_DELAY;
        return 3;
      }
      reset_cursorhold_wait(tb_change_cnt);
      if (trigger_cursorhold() && !typebuf_changed(tb_change_cnt)) {
        create_cursorhold_event(events == main_loop.events);
      } else {
        before_blocking();
        inbuf_poll(-1, events);
      }
    } else {
      cursorhold_time += os_hrtime() - wait_start;
    }
  }

  // If input was put directly in typeahead buffer bail out here.
  if (typebuf_changed(tb_change_cnt)) {
    return 0;
  }

  TRY_READ();

  // If there are events, return the keys directly
  if (maxlen && pending_events(events)) {
    return push_event_key(buf, maxlen);
  }

  return 0;

#undef TRY_READ
}

// Check if a character is available for reading
bool os_char_avail(void)
{
  return inbuf_poll(0, NULL);
}

/// Polls for fast events, and checks for CTRL-C (`got_int`). No-op during |api-fast|.
///
/// Yields to api-fast requests and luv callbacks! Skip it when code is not prepared to "resume"
/// mid-operation (e.g. RE_NOBREAK). |dev-api-fast|
///
/// This invokes a full libuv loop iteration which can be quite costly.
/// Prefer `line_breakcheck()` if called in a busy inner loop.
///
/// Caller must at least check `got_int` before calling this function again.
/// checking for other low-level input state like `input_available()` might
/// also be relevant (i e to throttle idle processing when user input is
/// available)
void os_breakcheck(void)
{
  if (got_int || !nlua_is_deferred_safe() || !main_loop.events || main_loop.closing) {
    return;
  }

  loop_poll_events(&main_loop, 0);
}

/// Calls os_breakcheck() if main loop has not polled for 20ms.
/// For loops that check per-line or per-command: CTRL-C is caught after ~20ms or 1 iteration.
void line_breakcheck(void)
{
  if (os_hrtime() - main_loop.poll_time >= BREAKCHECK_NS) {
    os_breakcheck();
  }
}

/// Like line_breakcheck(), but reads the clock less frequently.
/// For tight loops where a call does under ~1µs of work (and doesn't run user code).
void fast_breakcheck(void)
{
  if ((++breakcheck_count & 1023) == 0) {  // Read the clock every 1024 calls.
    line_breakcheck();
  }
}

/// Test whether a file descriptor refers to a terminal.
///
/// @param fd File descriptor.
/// @return `true` if file descriptor refers to a terminal.
bool os_isatty(int fd)
{
  return uv_guess_handle(fd) == UV_TTY;
}

size_t input_available(void)
{
  return (size_t)(input_write_pos - input_read_pos);
}

static size_t input_space(void)
{
  return (size_t)(input_buffer + INPUT_BUFFER_SIZE - input_write_pos);
}

void input_enqueue_raw(const char *data, size_t size)
{
  if (input_read_pos > input_buffer) {
    size_t available = input_available();
    memmove(input_buffer, input_read_pos, available);
    input_read_pos = input_buffer;
    input_write_pos = input_buffer + available;
  }

  size_t to_write = MIN(size, input_space());
  memcpy(input_write_pos, data, to_write);
  input_write_pos += to_write;
}

size_t input_enqueue(uint64_t chan_id, String keys)
{
  current_ui = chan_id;

  // If the buffer has been fully drained, rewind the read/write cursors to the
  // start to reclaim tail space. Otherwise a drained-but-not-rewound buffer left
  // pinned within <19 bytes of the top (input_get() advances input_read_pos but
  // never rewinds it) would fail the `input_space() >= 19` gate below forever,
  // silently dropping all further input and freezing the editor.
  if (input_read_pos == input_write_pos) {
    input_read_pos = input_buffer;
    input_write_pos = input_buffer;
  }
  const size_t old_available = input_available();

  if (keys.size > 0) {
    set_vim_var_nr(VV_USERACTIVE, (varnumber_T)os_realtime());
  }

  const char *ptr = keys.data;
  const char *end = ptr + keys.size;

  while (input_space() >= 19 && ptr < end) {
    // A "<x>" form occupies at least 1 characters, and produces up
    // to 19 characters (1 + 5 * 3 for the char and 3 for a modifier).
    // In the case of K_SPECIAL (0x80), 3 bytes are escaped and needed,
    // but since the keys are UTF-8, so the first byte cannot be
    // K_SPECIAL (0x80).
    uint8_t buf[19] = { 0 };
    // Do not simplify the keys here. Simplification will be done later.
    unsigned new_size
      = trans_special(&ptr, (size_t)(end - ptr), (char *)buf, FSK_KEYCODE, true, NULL);

    if (new_size > 0) {
      if ((new_size = handle_mouse_event(&ptr, buf, new_size)) > 0) {
        input_enqueue_raw((char *)buf, new_size);
      }
      continue;
    }

    if (*ptr == '<') {
      const char *old_ptr = ptr;
      // Invalid or incomplete key sequence, skip until the next '>' or *end.
      do {
        ptr++;
      } while (ptr < end && *ptr != '>');
      if (*ptr != '>') {
        // Incomplete key sequence, return without consuming.
        ptr = old_ptr;
        break;
      }
      ptr++;
      continue;
    }

    // copy the character, escaping K_SPECIAL
    if ((uint8_t)(*ptr) == K_SPECIAL) {
      input_enqueue_raw((char *)&(uint8_t){ K_SPECIAL }, 1);
      input_enqueue_raw((char *)&(uint8_t){ KS_SPECIAL }, 1);
      input_enqueue_raw((char *)&(uint8_t){ KE_FILLER }, 1);
    } else {
      input_enqueue_raw(ptr, 1);
    }
    ptr++;
  }

  size_t rv = (size_t)(ptr - keys.data);
  process_ctrl_c(old_available);
  return rv;
}

static uint8_t check_multiclick(int code, int grid, int row, int col, bool *skip_event)
{
  static int orig_num_clicks = 0;
  static int orig_mouse_code = 0;
  static uint64_t orig_mouse_time = 0;  // time of previous mouse click

  if (code >= KE_MOUSEDOWN && code <= KE_MOUSERIGHT) {
    return 0;
  }

  bool no_move = orig_mouse_grid == grid && orig_mouse_col == col && orig_mouse_row == row;
  bool is_click, is_drag;
  (void)get_mouse_button(code, &is_click, &is_drag);

  if (is_drag && no_move) {
    *skip_event = true;
    return 0;
  }

  if (is_click) {
    // For click events the number of clicks is updated.
    uint64_t mouse_time = os_hrtime();    // time of current mouse click (ns)
    // Compute the time elapsed since the previous mouse click.
    uint64_t timediff = mouse_time - orig_mouse_time;
    // Convert 'mousetime' from ms to ns.
    uint64_t mouset = (uint64_t)p_mouset * 1000000;
    if (code == orig_mouse_code
        && no_move
        && timediff < mouset
        && orig_num_clicks != 4) {
      orig_num_clicks++;
    } else {
      orig_num_clicks = 1;
    }
    orig_mouse_code = code;
    orig_mouse_time = mouse_time;
  } else if (!no_move) {
    // For drag and release events the number of clicks is kept.
    // However, if the mouse has moved, the next click should reset the click count.
    orig_mouse_code = code;
  }

  if (code == KE_MOUSEMOVE && p_mousef && !pum_menu_visible()) {
    mouse_focus(orig_mouse_grid, orig_mouse_row, orig_mouse_col, grid, row, col);
    *skip_event = !p_mousemev;
  }

  orig_mouse_grid = grid;
  orig_mouse_col = col;
  orig_mouse_row = row;

  uint8_t modifiers = 0;
  if (code != KE_MOUSEMOVE) {
    if (orig_num_clicks == 2) {
      modifiers |= MOD_MASK_2CLICK;
    } else if (orig_num_clicks == 3) {
      modifiers |= MOD_MASK_3CLICK;
    } else if (orig_num_clicks == 4) {
      modifiers |= MOD_MASK_4CLICK;
    }
  }
  return modifiers;
}

/// Mouse event handling code (extract row/col if available and detect multiple clicks)
static unsigned handle_mouse_event(const char **ptr, uint8_t *buf, unsigned bufsize)
{
  int mouse_code = 0;
  int type = 0;

  if (bufsize == 3) {
    mouse_code = buf[2];
    type = buf[1];
  } else if (bufsize == 6) {
    // prefixed with K_SPECIAL KS_MODIFIER mod
    mouse_code = buf[5];
    type = buf[4];
  }

  if (type != KS_EXTRA
      || !((mouse_code >= KE_LEFTMOUSE && mouse_code <= KE_RIGHTRELEASE)
           || (mouse_code >= KE_X1MOUSE && mouse_code <= KE_X2RELEASE)
           || (mouse_code >= KE_MOUSEDOWN && mouse_code <= KE_MOUSERIGHT)
           || mouse_code == KE_MOUSEMOVE)) {
    return bufsize;
  }

  // A <[COL],[ROW]> sequence can follow and will set the mouse_row/mouse_col
  // global variables. This is ugly but its how the rest of the code expects to
  // find mouse coordinates, and it would be too expensive to refactor this
  // now.
  int col, row, advance;
  if (sscanf(*ptr, "<%d,%d>%n", &col, &row, &advance) != EOF && advance) {
    if (col >= 0 && row >= 0) {
      // Make sure the mouse position is valid.  Some terminals may
      // return weird values.
      if (col >= Columns) {
        col = Columns - 1;
      }
      if (row >= Rows) {
        row = Rows - 1;
      }
      mouse_grid = 0;
      mouse_row = row;
      mouse_col = col;
    }
    *ptr += advance;
  }

  bool skip_event = false;
  uint8_t modifiers = check_multiclick(mouse_code, mouse_grid,
                                       mouse_row, mouse_col, &skip_event);
  if (skip_event) {
    return 0;
  }

  if (modifiers) {
    if (buf[1] != KS_MODIFIER) {
      // no modifiers in the buffer yet, shift the bytes 3 positions
      memcpy(buf + 3, buf, 3);
      // add the modifier sequence
      buf[0] = K_SPECIAL;
      buf[1] = KS_MODIFIER;
      buf[2] = modifiers;
      bufsize += 3;
    } else {
      buf[2] |= modifiers;
    }
  }

  return bufsize;
}

void input_enqueue_mouse(int code, uint8_t modifier, int grid, int row, int col)
{
  mouse_grid = grid;
  mouse_row = row;
  mouse_col = col;

  bool skip_event = false;
  modifier |= check_multiclick(code, grid, row, col, &skip_event);
  if (skip_event) {
    return;
  }
  uint8_t buf[7];
  uint8_t *p = buf;
  if (modifier) {
    p[0] = K_SPECIAL;
    p[1] = KS_MODIFIER;
    p[2] = modifier;
    p += 3;
  }
  p[0] = K_SPECIAL;
  p[1] = KS_EXTRA;
  p[2] = (uint8_t)code;

  size_t written = 3 + (size_t)(p - buf);
  input_enqueue_raw((char *)buf, written);
}

/// Gets the position of the last mouse event. `row` is -1 if there was none.
void input_mouse_pos(int *grid, int *row, int *col)
  FUNC_ATTR_NONNULL_ALL
{
  *grid = orig_mouse_grid;
  *row = orig_mouse_row;
  *col = orig_mouse_col;
}

/// @return true if the main loop is blocked and waiting for input.
bool input_blocking(void)
{
  return polling == kPollBlocking;
}

/// Whether Nvim is waiting for user input.
bool input_waiting(void)
{
  return state_waiting && polling != kPollNone;
}

/// Checks for (but does not read) available input, and consumes `main_loop.events` while waiting.
/// Stops waiting on interrupt (`got_int`).
///
/// @param ms Timeout in milliseconds. -1 for indefinite wait, 0 for no wait.
/// @param events (optional) Queue to check for pending events.
/// @return true if input or events are available.
static bool inbuf_poll(int ms, MultiQueue *events)
{
  if (os_input_ready(events)) {
    return true;
  }

  if (ms == 0) {
    PollState prev = polling;  // Save/restore, in case of nested wait.
    polling = kPollInput;
    LOOP_PROCESS_EVENTS(&main_loop, NULL, 0);
    polling = prev;
    return os_input_ready(events);
  }

  if (do_profiling == PROF_YES) {
    prof_input_start();
  }

  polling = events == main_loop.events ? kPollInput : kPollBlocking;
  if (polling == kPollBlocking) {
    // The pending input provoked a blocking wait. Do special events now. #6247
    multiqueue_process_events(ch_before_blocking_events);
  }
  DLOG("blocking... events=%s", !!events ? "true" : "false");
  LOOP_PROCESS_EVENTS_UNTIL(&main_loop, NULL, ms,
                            os_input_ready(events) || got_int || input_unanswerable());
  polling = kPollNone;

  if (do_profiling == PROF_YES) {
    prof_input_end();
  }

  if (!got_int && input_unanswerable() && !os_input_ready(events)) {
    // Nvim is exiting: instead of waiting forever, dismiss the prompt and interrupt the code that
    // prompted. Skips remaining exit autocmds.
    static bool did_log = false;  // Log once (the interrupt may be caught...).
    if (!did_log) {
      did_log = true;
      char mode[MODE_MAX_LENGTH];
      get_mode(mode);
      WLOG("Interrupted prompt (mode=%s): user input is unlikely", mode);
    }
    got_int = true;
  }

  return os_input_ready(events);
}

/// Converts the last CTRL-C in the input enqueued after `start` into an interrupt: consumes it and
/// all input before it (typeahead), and sets `got_int`. Unless input_waiting(): then it's a key.
static void process_ctrl_c(size_t start)
{
  if (input_waiting()) {
    return;
  }

  for (size_t i = input_available(); i-- > start;) {  // Reverse-search input for CTRL-C.
    uint8_t c = (uint8_t)input_read_pos[i];
    if (c == Ctrl_C
        || (c == 'C' && i >= 3
            && (uint8_t)input_read_pos[i - 3] == K_SPECIAL
            && (uint8_t)input_read_pos[i - 2] == KS_MODIFIER
            && (uint8_t)input_read_pos[i - 1] == MOD_MASK_CTRL)) {
      input_read_pos += i + 1;
      got_int = true;
      return;
    }
  }
}

/// Pushes bytes from the "event" key sequence (KE_EVENT) partially between calls to input_get when
/// `maxlen < 3`.
static int push_event_key(uint8_t *buf, int maxlen)
{
  static const uint8_t key[3] = { K_SPECIAL, KS_EXTRA, KE_EVENT };
  static int key_idx = 0;
  int buf_idx = 0;

  do {
    buf[buf_idx++] = key[key_idx++];
    key_idx %= 3;
  } while (key_idx > 0 && buf_idx < maxlen);

  return buf_idx;
}

/// Check if there's pending input already in typebuf or `events`
bool os_input_ready(MultiQueue *events)
{
  return (typebuf_was_filled             // API call filled typeahead
          || input_available()           // Input buffer filled
          || pending_events(events));    // Events must be processed
}

static bool pending_events(MultiQueue *events)
{
  return events && !multiqueue_empty(events);
}
