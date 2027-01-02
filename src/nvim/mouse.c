#include <assert.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "nvim/api/private/helpers.h"
#include "nvim/ascii_defs.h"
#include "nvim/autocmd.h"
#include "nvim/buffer.h"
#include "nvim/buffer_defs.h"
#include "nvim/charset.h"
#include "nvim/cmdexpand.h"
#include "nvim/cursor.h"
#include "nvim/decoration.h"
#include "nvim/diff.h"
#include "nvim/drawscreen.h"
#include "nvim/eval.h"
#include "nvim/eval/typval.h"
#include "nvim/eval/vars.h"
#include "nvim/event/loop.h"
#include "nvim/event/multiqueue.h"
#include "nvim/ex_docmd.h"
#include "nvim/ex_getln.h"
#include "nvim/fold.h"
#include "nvim/globals.h"
#include "nvim/grid.h"
#include "nvim/grid_defs.h"
#include "nvim/input.h"
#include "nvim/input_cmdatom.h"
#include "nvim/insert.h"
#include "nvim/keycodes.h"
#include "nvim/macros_defs.h"
#include "nvim/main.h"
#include "nvim/mark_defs.h"
#include "nvim/mbyte.h"
#include "nvim/mbyte_defs.h"
#include "nvim/mcursor.h"
#include "nvim/memline.h"
#include "nvim/memory.h"
#include "nvim/menu.h"
#include "nvim/message.h"
#include "nvim/mouse.h"
#include "nvim/move.h"
#include "nvim/normal.h"
#include "nvim/ops.h"
#include "nvim/option.h"
#include "nvim/option_vars.h"
#include "nvim/os/input.h"
#include "nvim/plines.h"
#include "nvim/popupmenu.h"
#include "nvim/pos_defs.h"
#include "nvim/register.h"
#include "nvim/search.h"
#include "nvim/state.h"
#include "nvim/state_defs.h"
#include "nvim/statusline.h"
#include "nvim/statusline_defs.h"
#include "nvim/strings.h"
#include "nvim/terminal.h"
#include "nvim/types_defs.h"
#include "nvim/tui/tui_defs.h"
#include "nvim/ui.h"
#include "nvim/ui_compositor.h"
#include "nvim/vim_defs.h"
#include "nvim/window.h"

#include "mouse.c.generated.h"

/// Get class of a character for selection: same class means same word.
/// 0: blank
/// 1: punctuation groups
/// 2: normal word character
/// >2: multi-byte word character.
static int get_mouse_class(char *p)
{
  if (MB_BYTE2LEN((uint8_t)p[0]) > 1) {
    return mb_get_class(p);
  }

  const int c = (uint8_t)(*p);
  if (c == ' ' || c == '\t') {
    return 0;
  }
  if (vim_iswordc(c)) {
    return 2;
  }

  // There are a few special cases where we want certain combinations of
  // characters to be considered as a single word.  These are things like
  // "->", "/ *", "*=", "+=", "&=", "<=", ">=", "!=" etc.  Otherwise, each
  // character is in its own class.
  if (c != NUL && vim_strchr("-+*/%<>&|^!=", c) != NULL) {
    return 1;
  }
  return c;
}

/// Move "pos" back to the start of the word it's in.
static void find_start_of_word(pos_T *pos)
{
  char *line = ml_get(pos->lnum);
  int cclass = get_mouse_class(line + pos->col);

  while (pos->col > 0) {
    int col = pos->col - 1;
    col -= utf_head_off(line, line + col);
    if (get_mouse_class(line + col) != cclass) {
      break;
    }
    pos->col = col;
  }
}

/// Move "pos" forward to the end of the word it's in.
/// When 'selection' is "exclusive", the position is just after the word.
static void find_end_of_word(pos_T *pos)
{
  char *line = ml_get(pos->lnum);
  if (*p_sel == 'e' && pos->col > 0) {
    pos->col--;
    pos->col -= utf_head_off(line, line + pos->col);
  }
  int cclass = get_mouse_class(line + pos->col);
  while (line[pos->col] != NUL) {
    int col = pos->col + utfc_ptr2len(line + pos->col);
    if (get_mouse_class(line + col) != cclass) {
      if (*p_sel == 'e') {
        pos->col = col;
      }
      break;
    }
    pos->col = col;
  }
}

/// Move the current tab to tab in same column as mouse or to end of the
/// tabline if there is no tab there.
static void move_tab_to_mouse(void)
{
  int col = MAX(0, MIN(mouse_col, Columns - 1));  // A drag may leave the screen.
  int tabnr = tab_page_click_defs[col].tabnr;
  if (tabnr <= 0) {
    tabpage_move(9999);
  } else if (tabnr < tabpage_index(curtab)) {
    tabpage_move(tabnr - 1);
  } else {
    tabpage_move(tabnr);
  }
}
/// Close the current or specified tab page.
///
/// @param c1  tabpage number, or 999 for the current tabpage
static void mouse_tab_close(int c1)
{
  tabpage_T *tp;

  if (c1 == 999) {
    tp = curtab;
  } else {
    tp = find_tabpage(c1);
  }
  if (tp == curtab) {
    if (first_tabpage->tp_next != NULL) {
      tabpage_close(false);
    }
  } else if (tp != NULL) {
    tabpage_close_other(tp, false);
  }
}

static bool got_click = false;  // got a click some time back

/// Call click definition function for column "col" in the "click_defs" array for button
/// "which_button".
static void call_click_def_func(StlClickDefinition *click_defs, int col, int which_button)
{
  typval_T argv[] = {
    {
      .v_lock = VAR_FIXED,
      .v_type = VAR_NUMBER,
      .vval = {
        .v_number = (varnumber_T)click_defs[col].tabnr
      },
    },
    {
      .v_lock = VAR_FIXED,
      .v_type = VAR_NUMBER,
      .vval = {
        .v_number = ((mod_mask & MOD_MASK_MULTI_CLICK) == MOD_MASK_4CLICK
                     ? 4
                     : ((mod_mask & MOD_MASK_MULTI_CLICK) == MOD_MASK_3CLICK
                        ? 3
                        : ((mod_mask & MOD_MASK_MULTI_CLICK) == MOD_MASK_2CLICK
                           ? 2
                           : 1)))
      },
    },
    {
      .v_lock = VAR_FIXED,
      .v_type = VAR_STRING,
      .vval = {
        .v_string = (which_button == MOUSE_LEFT
                     ? "l"
                     : (which_button == MOUSE_RIGHT
                        ? "r"
                        : (which_button == MOUSE_MIDDLE
                           ? "m"
                           : (which_button == MOUSE_X1
                              ? "x1"
                              : (which_button == MOUSE_X2
                                 ? "x2"
                                 : "?")))))
      },
    },
    {
      .v_lock = VAR_FIXED,
      .v_type = VAR_STRING,
      .vval = {
        .v_string = (char[]) {
          (char)(mod_mask & MOD_MASK_SHIFT ? 's' : ' '),
          (char)(mod_mask & MOD_MASK_CTRL ? 'c' : ' '),
          (char)(mod_mask & MOD_MASK_ALT ? 'a' : ' '),
          (char)(mod_mask & MOD_MASK_META ? 'm' : ' '),
          NUL
        }
      },
    }
  };
  typval_T rettv;
  call_vim_function(click_defs[col].func, ARRAY_SIZE(argv), argv, &rettv);
  tv_clear(&rettv);
  // Make sure next click does not register as drag when callback absorbs the release event.
  got_click = false;
}

/// Whether the mouse is on the global statusline ('laststatus'=3).
static bool mouse_in_global_stl(void)
{
  return mouse_grid <= 1 && mouse_row < Rows - p_ch
         && mouse_row >= Rows - p_ch - global_stl_height();
}

/// Translate window coordinates to buffer position without any side effects.
/// Returns IN_BUFFER and sets `mpos` (0-based column) when in buffer text.
///
/// @param wpp  If not NULL: consider any window (not just `curwin`), and return it here.
static int get_fpos_of_mouse(pos_T *mpos, win_T **wpp)
{
  int grid = mouse_grid;
  int row = mouse_row;
  int col = mouse_col;

  if (row < 0 || col < 0) {  // check if it makes sense
    return IN_UNKNOWN;
  }

  // find the window where the row is in
  win_T *wp = mouse_find_win_inner(&grid, &row, &col);
  if (wp == NULL) {
    return IN_UNKNOWN;
  }
  if (wpp != NULL) {
    *wpp = wp;
  }
  int winrow = row;
  int wincol = col;

  // Columns outside the view are the vertical separator or a float border.
  bool in_view_col = wincol >= 0 && wincol < wp->w_view_width;

  // compute the position in the buffer line from the posn on the screen
  bool below_buffer = mouse_comp_pos(wp, &row, &col, &mpos->lnum);

  if (!below_buffer && in_view_col && winrow >= 0 && winrow < wp->w_view_height
      && *wp->w_p_stc != NUL
      && (wp->w_p_rl
          ? wincol >= wp->w_view_width - win_col_off(wp)
          : wincol < win_col_off(wp))) {
    return MOUSE_STATUSCOL;
  }

  // winpos and height may change in win_enter()!
  if (winrow >= wp->w_view_height + wp->w_status_height) {  // Below window
    if (mouse_in_global_stl()) {
      return IN_STATUS_LINE;
    }
    return IN_UNKNOWN;
  } else if (winrow >= wp->w_view_height) {  // In window status line
    return IN_STATUS_LINE;
  }

  if (in_view_col && winrow < 0 && winrow + wp->w_winbar_height >= 0) {  // In winbar
    return MOUSE_WINBAR;
  }

  if (wincol >= wp->w_view_width) {  // In vertical separator line
    return IN_SEP_LINE;
  }

  if ((wpp == NULL && wp != curwin) || below_buffer) {
    return IN_UNKNOWN;
  }

  mpos->col = vcol2col(wp, mpos->lnum, col, &mpos->coladd);
  return IN_BUFFER;
}

static int do_popup(int which_button, int m_pos_flag, pos_T m_pos)
{
  int jump_flags = 0;
  if (strcmp(p_mousem, "popup_setpos") == 0) {
    // First set the cursor position before showing the popup menu.
    if (Visual.active) {
      // set MOUSE_MAY_STOP_VIS if we are outside the selection
      // or the current window (might have false negative here)
      if (m_pos_flag != IN_BUFFER) {
        jump_flags = MOUSE_MAY_STOP_VIS;
      } else {
        if (Visual.mode == 'V') {
          if ((curwin->w_cursor.lnum <= Visual.start.lnum
               && (m_pos.lnum < curwin->w_cursor.lnum || Visual.start.lnum < m_pos.lnum))
              || (Visual.start.lnum < curwin->w_cursor.lnum
                  && (m_pos.lnum < Visual.start.lnum || curwin->w_cursor.lnum < m_pos.lnum))) {
            jump_flags = MOUSE_MAY_STOP_VIS;
          }
        } else if ((ltoreq(curwin->w_cursor, Visual.start)
                    && (lt(m_pos, curwin->w_cursor) || lt(Visual.start, m_pos)))
                   || (lt(Visual.start, curwin->w_cursor)
                       && (lt(m_pos, Visual.start) || lt(curwin->w_cursor, m_pos)))) {
          jump_flags = MOUSE_MAY_STOP_VIS;
        } else if (Visual.mode == Ctrl_V) {
          colnr_T leftcol, rightcol;
          getvcols(curwin, &curwin->w_cursor, &Visual.start, &leftcol, &rightcol, 0);
          getvcol(curwin, &m_pos, NULL, &m_pos.col, NULL, 0);
          if (m_pos.col < leftcol || m_pos.col > rightcol) {
            jump_flags = MOUSE_MAY_STOP_VIS;
          }
        }
      }
    } else {
      jump_flags = MOUSE_MAY_STOP_VIS;
    }
  }
  if (jump_flags) {
    jump_flags = jump_to_mouse(jump_flags, NULL, which_button);
    redraw_curbuf_later(Visual.active ? UPD_INVERTED : UPD_VALID);
    update_screen();
    setcursor();
    ui_flush();  // Update before showing popup menu
  }
  show_popupmenu();
  got_click = false;  // ignore release events
  return jump_flags;
}

/// Do the appropriate action for the current mouse click in the current mode.
/// Not used for Command-line mode. Per-mode/button behavior: |mouse-mode-table|.
///
/// @param oap        operator argument, can be NULL
/// @param c          K_LEFTMOUSE, etc
/// @param dir        Direction to 'put' if necessary
/// @param fixindent  PUT_FIXINDENT if fixing indent necessary
///
/// @return           true if start_arrow() should be called for edit mode.
bool do_mouse(oparg_T *oap, int c, int dir, int count, bool fixindent)
{
  int which_button;             // MOUSE_LEFT, _MIDDLE or _RIGHT
  bool is_click;                // If false it's a drag or release event
  bool is_drag;                 // If true it's a drag event
  static bool in_tab_line = false;   // mouse clicked in tab line
  static pos_T orig_cursor;

  while (true) {
    which_button = get_mouse_button(KEY2TERMCAP1(c), &is_click, &is_drag);
    if (is_drag) {
      // If the next character is the same mouse event then use that
      // one. Speeds up dragging the status line.
      // Note: Since characters added to the stuff buffer in the code
      // below need to come before the next character, do not do this
      // when the current character was stuffed.
      if (!KeyStuffed && vpeekc() != NUL) {
        int nc;
        int save_mouse_grid = mouse_grid;
        int save_mouse_row = mouse_row;
        int save_mouse_col = mouse_col;

        // Need to get the character, peeking doesn't get the actual one.
        nc = safe_vgetc();
        if (c == nc) {
          continue;
        }
        vungetc(nc);
        mouse_grid = save_mouse_grid;
        mouse_row = save_mouse_row;
        mouse_col = save_mouse_col;
      }
    }
    break;
  }

  if (c == K_MOUSEMOVE) {
    // Mouse moved without a button pressed.
    return false;
  }

  // Ignore drag and release events if we didn't get a click.
  if (is_click) {
    got_click = true;
    in_tab_line = false;
  } else {
    if (!got_click) {                   // didn't get click, ignore
      return false;
    }
    if (!is_drag) {                     // release, reset got_click
      got_click = false;
      if (in_tab_line) {
        in_tab_line = false;
        return false;
      }
    }
  }

  // CTRL right mouse button does CTRL-T
  if (is_click && (mod_mask & MOD_MASK_CTRL) && which_button == MOUSE_RIGHT) {
    if (State & MODE_INSERT) {
      stuffcharReadbuff(Ctrl_O);
    }
    if (count > 1) {
      stuffnumReadbuff(count);
    }
    stuffcharReadbuff(Ctrl_T);
    got_click = false;            // ignore drag&release now
    if ((State & MODE_INSERT) == 0) {
      exec_stuffed(NULL);
    }
    return false;
  }

  // CTRL only works with left mouse button
  if ((mod_mask & MOD_MASK_CTRL) && which_button != MOUSE_LEFT) {
    return false;
  }

  // When a modifier is down, ignore drag and release events, as well as
  // multiple clicks and the middle mouse button.
  // Accept shift-leftmouse drags when 'mousemodel' is "popup.*".
  if ((mod_mask & (MOD_MASK_SHIFT | MOD_MASK_CTRL | MOD_MASK_ALT
                   | MOD_MASK_META))
      && (!is_click
          || (mod_mask & MOD_MASK_MULTI_CLICK)
          || which_button == MOUSE_MIDDLE)
      && !((mod_mask & (MOD_MASK_SHIFT|MOD_MASK_ALT))
           && mouse_model_popup()
           && which_button == MOUSE_LEFT)
      && !((mod_mask & MOD_MASK_ALT)
           && !mouse_model_popup()
           && which_button == MOUSE_RIGHT)) {
    return false;
  }

  // If the button press was used as the movement command for an operator (eg
  // "d<MOUSE>"), or it is the middle button that is held down, ignore
  // drag/release events.
  if (!is_click && which_button == MOUSE_MIDDLE) {
    return false;
  }

  int regname = oap != NULL ? oap->regname : 0;
  // Middle mouse button does a 'put' of the selected text
  if (which_button == MOUSE_MIDDLE) {
    if (State == MODE_NORMAL) {
      // If an operator was pending, we don't know what the user wanted to do.
      // Go back to normal mode: Clear the operator and beep().
      if (oap != NULL && oap->op_type != OP_NOP) {
        clearopbeep(oap);
        return false;
      }

      // If visual was active, yank the highlighted text and put it
      // before the mouse pointer position.
      // In Select mode replace the highlighted text with the clipboard.
      if (Visual.active) {
        if (Visual.select) {
          stuffcharReadbuff(Ctrl_G);
          stuffReadbuff("\"+p");
        } else {
          // Reg prefix must travel in the keys run by exec_stuffed. E.g. `"ay<MiddleMouse>`
          if (regname != 0) {
            stuffcharReadbuff('"');
            stuffcharReadbuff(regname);
          }
          stuffcharReadbuff('y');
          stuffcharReadbuff(K_MIDDLEMOUSE);
        }
        exec_stuffed(NULL);
        return false;
      }
      // The rest is below jump_to_mouse()
    } else if ((State & MODE_INSERT) == 0) {
      return false;
    }

    // Middle click in insert mode doesn't move the mouse, just insert the
    // contents of a register.  '.' register is special, can't insert that
    // with do_put().
    // Also paste at the cursor if the current mode isn't in 'mouse' (only
    // happens for the GUI).
    if ((State & MODE_INSERT)) {
      if (regname == '.') {
        insert_reg(regname, NULL, true);
      } else {
        if (regname == 0 && eval_has_provider("clipboard", false)) {
          regname = '*';
        }
        yankreg_T *reg = NULL;
        if ((State & REPLACE_FLAG) && !yank_register_mline(regname, &reg)) {
          insert_reg(regname, reg, true);
        } else {
          do_put(regname, reg, BACKWARD, 1,
                 (fixindent ? PUT_FIXINDENT : 0) | PUT_CURSEND);

          // Repeat it with CTRL-R CTRL-O r or CTRL-R CTRL-P r
          redo_append_char(Ctrl_R);
          redo_append_char(fixindent ? Ctrl_P : Ctrl_O);
          redo_append_char(regname == 0 ? '"' : regname);
        }
      }
      return false;
    }
  }

  // flags for jump_to_mouse()
  // When dragging or button-up stay in the same window.
  int jump_flags = is_click ? 0 : (MOUSE_FOCUS|MOUSE_DID_MOVE);
  win_T *old_curwin = curwin;

  if (tab_page_click_defs != NULL) {  // only when initialized
    // Check for clicking in the tab page line.
    if (mouse_grid <= 1 && mouse_row == 0 && firstwin->w_winrow > 0) {
      if (is_drag) {
        if (in_tab_line) {
          move_tab_to_mouse();
        }
        return false;
      }

      // click in a tab selects that tab page
      if (is_click && mouse_col >= 0 && mouse_col < Columns) {
        int tabnr = tab_page_click_defs[mouse_col].tabnr;
        in_tab_line = true;

        switch (tab_page_click_defs[mouse_col].type) {
        case kStlClickDisabled:
          break;
        case kStlClickTabSwitch:
          if (which_button != MOUSE_MIDDLE) {
            if ((mod_mask & MOD_MASK_MULTI_CLICK) == MOD_MASK_2CLICK) {
              // double click opens new page
              end_visual_mode();
              tabpage_new();
              tabpage_move(tabnr == 0 ? 9999 : tabnr - 1);
            } else {
              // Go to specified tab page, or next one if not clicking
              // on a label.
              goto_tabpage(tabnr);

              // It's like clicking on the status line of a window.
              if (curwin != old_curwin) {
                end_visual_mode();
              }
            }
            break;
          }
          FALLTHROUGH;
        case kStlClickTabClose:
          mouse_tab_close(tabnr);
          break;
        case kStlClickFuncRun:
          call_click_def_func(tab_page_click_defs, mouse_col, which_button);
          break;
        }
      }
      return true;
    } else if (is_drag && in_tab_line) {
      move_tab_to_mouse();
      return false;
    }
  }

  // Multicursor: CTRL-click toggles a cursor at click pos, without moving the primary cursor.
  // Not in quickfix: there CTRL-click jumps to the item. No-op during insert.
  if (is_click && (mod_mask & MOD_MASK_CTRL) && which_button == MOUSE_LEFT) {
    pos_T pos;
    win_T *wp = NULL;
    if (get_fpos_of_mouse(&pos, &wp) == IN_BUFFER && !bt_quickfix(wp->w_buffer)) {
      got_click = false;  // ignore drag&release now
      if ((State & MODE_INSERT) == 0) {
        pos.coladd = 0;
        mc_toggle(wp->w_buffer, pos, false, kNone);
      }
      return false;
    }
  }

  int m_pos_flag = 0;
  pos_T m_pos = { 0 };
  // When 'mousemodel' is "popup" or "popup_setpos", translate mouse events:
  // right button up   -> pop-up menu
  // shift-left button -> right button
  // alt-left button   -> alt-right button
  if (mouse_model_popup()) {
    m_pos_flag = get_fpos_of_mouse(&m_pos, NULL);
    if (!(m_pos_flag & (IN_STATUS_LINE|MOUSE_WINBAR|MOUSE_STATUSCOL))
        && which_button == MOUSE_RIGHT && !(mod_mask & (MOD_MASK_SHIFT|MOD_MASK_CTRL))) {
      if (!is_click) {
        // Ignore right button release events, only shows the popup
        // menu on the button down event.
        return false;
      }
      return (do_popup(which_button, m_pos_flag, m_pos) & CURSOR_MOVED);
    }
    // Only do this translation when mouse is over the buffer text
    if (!(m_pos_flag & (IN_STATUS_LINE|MOUSE_WINBAR|MOUSE_STATUSCOL))
        && (which_button == MOUSE_LEFT && (mod_mask & (MOD_MASK_SHIFT|MOD_MASK_ALT)))) {
      which_button = MOUSE_RIGHT;
      mod_mask &= ~MOD_MASK_SHIFT;
    }
  }

  pos_T end_visual = { 0 };
  pos_T start_visual = { 0 };
  bool mouse_can_visual = ui_mouse_has(kMouseVisual);
  if ((State & (MODE_NORMAL | MODE_INSERT))
      && !(mod_mask & (MOD_MASK_SHIFT | MOD_MASK_CTRL))) {
    if (which_button == MOUSE_LEFT && mouse_can_visual) {
      if (is_click) {
        // stop Visual mode for a left click in a window, but not when on a status line
        if (Visual.active) {
          jump_flags |= MOUSE_MAY_STOP_VIS;
        }
      } else {
        jump_flags |= MOUSE_MAY_VIS;
      }
    } else if (which_button == MOUSE_RIGHT && mouse_can_visual) {
      if (is_click && Visual.active) {
        // Remember the start and end of visual before moving the cursor.
        if (lt(curwin->w_cursor, Visual.start)) {
          start_visual = curwin->w_cursor;
          end_visual = Visual.start;
        } else {
          start_visual = Visual.start;
          end_visual = curwin->w_cursor;
        }
      }
      jump_flags |= MOUSE_MAY_VIS;
      jump_flags |= MOUSE_FOCUS;
    } else if (which_button == MOUSE_RIGHT) {
      jump_flags |= MOUSE_FOCUS;
    }
  }

  // If an operator is pending, ignore all drags and releases until the next mouse click.
  if (!is_drag && oap != NULL && oap->op_type != OP_NOP) {
    got_click = false;
    oap->motion_type = kMTCharWise;
  }

  // When releasing the button let jump_to_mouse() know.
  if (!is_click && !is_drag) {
    jump_flags |= MOUSE_RELEASED;
  }

  // JUMP!
  int old_active = Visual.active;
  pos_T save_cursor = curwin->w_cursor;

  // Even though we gate *_VIS flags above, we want to make sure the cursor doesn't move
  // in visual mode unless it is set as a mouse option
  if (!Visual.active || mouse_can_visual) {
    jump_flags = jump_to_mouse(jump_flags, oap == NULL ? NULL : &(oap->inclusive), which_button);
  }

  if (mod_mask == 0
      && !is_drag
      && (jump_flags & (MOUSE_FOLD_CLOSE | MOUSE_FOLD_OPEN))
      && which_button == MOUSE_LEFT) {
    // open or close a fold at this line
    if (jump_flags & MOUSE_FOLD_OPEN) {
      openFold(curwin->w_cursor, 1);
    } else {
      closeFold(curwin->w_cursor, 1);
    }
    // don't move the cursor if still in the same window
    if (curwin == old_curwin) {
      curwin->w_cursor = save_cursor;
    }
  }

  bool moved = (jump_flags & CURSOR_MOVED);
  bool in_winbar = (jump_flags & MOUSE_WINBAR);
  bool in_statuscol = (jump_flags & MOUSE_STATUSCOL);
  bool in_status_line = (jump_flags & IN_STATUS_LINE);
  bool in_global_stl = in_status_line && mouse_in_global_stl();
  bool in_sep_line = (jump_flags & IN_SEP_LINE);

  if ((in_winbar || in_status_line || in_statuscol) && is_click) {
    // Handle click event on window bar, status line or status column
    int click_grid = mouse_grid;
    int click_row = mouse_row;
    int click_col = mouse_col;
    win_T *wp = mouse_find_win_inner(&click_grid, &click_row, &click_col);
    if (wp == NULL) {
      return false;
    }

    if (in_global_stl) {
      // global statusline is displayed for the current window, and spans the whole screen.
      wp = curwin;
      click_col = mouse_col;
    } else if (in_status_line
               && (wp->w_status_height == 0 || click_row != wp->w_height - wp->w_winbar_height)) {
      // Below the window but not on its statusline: cmdline or win separator (laststatus=3).
      return false;
    }

    StlClickDefinition *click_defs = NULL;
    size_t click_defs_size = 0;
    if (in_status_line) {
      click_defs = wp->w_status_click_defs;
      click_defs_size = wp->w_status_click_defs_size;
    } else if (in_winbar) {
      click_defs = wp->w_winbar_click_defs;
      click_defs_size = wp->w_winbar_click_defs_size;
    } else if (in_statuscol) {
      if (wp->w_p_rl) {
        click_col = wp->w_view_width - click_col - 1;
      }
      int lnum = (int)get_vim_var_nr(VV_LNUM);
      int virtnum = (int)get_vim_var_nr(VV_VIRTNUM);
      StcClicks lnum_click_defs = map_get(int, StcClicks)(wp->w_statuscol_click_defs, lnum);
      StcClick row_click_defs = map_get(int, StcClick)(&lnum_click_defs, virtnum);
      click_defs = row_click_defs.def;
      click_defs_size = row_click_defs.size;
    }

    if (click_col >= 0 && click_col < (int)click_defs_size) {
      switch (click_defs[click_col].type) {
      case kStlClickDisabled:
        // If there is no click definition, still open the popupmenu for a
        // statuscolumn click like a click in the sign/number column does.
        if (in_statuscol && mouse_model_popup()
            && which_button == MOUSE_RIGHT && !(mod_mask & (MOD_MASK_SHIFT|MOD_MASK_CTRL))) {
          do_popup(which_button, m_pos_flag, m_pos);
        }
        break;
      case kStlClickFuncRun:
        call_click_def_func(click_defs, click_col, which_button);
        break;
      default:
        assert(false && "winbar, statusline and statuscolumn only support %@ for clicks");
        break;
      }
    }
    return false;
  } else if (in_winbar || in_statuscol) {
    // A drag or release event in the window bar and status column has no side effects.
    return false;
  }

  // When jumping to another window, clear a pending operator.  That's a bit
  // friendlier than beeping and not jumping to that window.
  if (curwin != old_curwin && oap != NULL && oap->op_type != OP_NOP) {
    clearop(oap);
  }

  // Set global flag that we are extending the Visual area with mouse dragging;
  // temporarily minimize 'scrolloff'.
  if (Visual.active && is_drag && get_scrolloff_value(curwin)) {
    // In the very first line, allow scrolling one line
    if (mouse_row == 0) {
      mouse_dragging = 2;
    } else {
      mouse_dragging = 1;
    }
  }

  // When dragging the mouse above the window, scroll down.
  if (is_drag && mouse_row < 0 && !in_status_line) {
    scroll_redraw(false, 1);
    mouse_row = 0;
  }

  int old_mode = Visual.mode;
  if (start_visual.lnum) {              // right click in visual mode
    linenr_T diff;
    // When ALT is pressed make Visual mode blockwise.
    if (mod_mask & MOD_MASK_ALT) {
      Visual.mode = Ctrl_V;
    }

    // In Visual-block mode, divide the area in four, pick up the corner
    // that is in the quarter that the cursor is in.
    if (Visual.mode == Ctrl_V) {
      colnr_T leftcol, rightcol;
      getvcols(curwin, &start_visual, &end_visual, &leftcol, &rightcol, 0);
      if (curwin->w_curswant > (leftcol + rightcol) / 2) {
        end_visual.col = leftcol;
      } else {
        end_visual.col = rightcol;
      }
      if (curwin->w_cursor.lnum >=
          (start_visual.lnum + end_visual.lnum) / 2) {
        end_visual.lnum = start_visual.lnum;
      }

      // move Visual.start to the right column
      start_visual = curwin->w_cursor;              // save the cursor pos
      curwin->w_cursor = end_visual;
      coladvance(curwin, end_visual.col);
      Visual.start = curwin->w_cursor;
      curwin->w_cursor = start_visual;              // restore the cursor
    } else {
      // If the click is before the start of visual, change the start.
      // If the click is after the end of visual, change the end.  If
      // the click is inside the visual, change the closest side.
      if (lt(curwin->w_cursor, start_visual)) {
        Visual.start = end_visual;
      } else if (lt(end_visual, curwin->w_cursor)) {
        Visual.start = start_visual;
      } else {
        // In the same line, compare column number
        if (end_visual.lnum == start_visual.lnum) {
          if (curwin->w_cursor.col - start_visual.col >
              end_visual.col - curwin->w_cursor.col) {
            Visual.start = start_visual;
          } else {
            Visual.start = end_visual;
          }
        } else {
          // In different lines, compare line number
          diff = (curwin->w_cursor.lnum - start_visual.lnum) -
                 (end_visual.lnum - curwin->w_cursor.lnum);

          if (diff > 0) {                       // closest to end
            Visual.start = start_visual;
          } else if (diff < 0) {                   // closest to start
            Visual.start = end_visual;
          } else {                                // in the middle line
            if (curwin->w_cursor.col <
                (start_visual.col + end_visual.col) / 2) {
              Visual.start = end_visual;
            } else {
              Visual.start = start_visual;
            }
          }
        }
      }
    }
  } else if ((State & MODE_INSERT) && Visual.active) {
    // If Visual mode started in insert mode, execute "CTRL-O"
    stuffcharReadbuff(Ctrl_O);
  }

  // Middle mouse click: Put text before cursor.
  if (which_button == MOUSE_MIDDLE) {
    if (regname == 0 && eval_has_provider("clipboard", false)) {
      regname = '*';
    }
    yankreg_T *reg = NULL;
    if (yank_register_mline(regname, &reg)) {
      if (mouse_past_bottom) {
        dir = FORWARD;
      }
    } else if (mouse_past_eol) {
      dir = FORWARD;
    }

    int c1, c2;
    if (fixindent) {
      c1 = (dir == BACKWARD) ? '[' : ']';
      c2 = 'p';
    } else {
      c1 = (dir == FORWARD) ? 'p' : 'P';
      c2 = NUL;
    }
    prep_redo(true, false, (CmdSpec){ .regname = regname, .count = count, .cmd = c1, .cmd2 = c2 });

    // Remember where the paste started, so in edit() Ins.start can be set to this position
    if (restart_edit != 0) {
      where_paste_started = curwin->w_cursor;
    }
    do_put(regname, reg, dir, count,
           (fixindent ? PUT_FIXINDENT : 0)| PUT_CURSEND);
  } else if (((mod_mask & MOD_MASK_CTRL) || (mod_mask & MOD_MASK_MULTI_CLICK) == MOD_MASK_2CLICK)
             && bt_quickfix(curbuf)) {
    // Ctrl-Mouse click or double click in a quickfix window jumps to the
    // error under the mouse pointer.
    if (curwin->w_llist_ref == NULL) {          // quickfix window
      do_cmdline_cmd(".cc");
    } else {                                    // location list window
      do_cmdline_cmd(".ll");
    }
    got_click = false;                          // ignore drag&release now
  } else if (curbuf->b_help && (mod_mask & MOD_MASK_MULTI_CLICK) == MOD_MASK_2CLICK) {
    // Double-click in a help window jumps to the clicked tag.
    if (State & MODE_INSERT) {
      stuffcharReadbuff(Ctrl_O);
    }
    stuffcharReadbuff(Ctrl_RSB);
    got_click = false;                          // ignore drag&release now
    if ((State & MODE_INSERT) == 0) {
      exec_stuffed(NULL);
    }
  } else if ((mod_mask & MOD_MASK_SHIFT)) {
    // Shift-Mouse click searches for the next occurrence of the word under
    // the mouse pointer
    if (State & MODE_INSERT || (Visual.active && Visual.select)) {
      stuffcharReadbuff(Ctrl_O);
    }
    if (which_button == MOUSE_LEFT) {
      stuffcharReadbuff('*');
    } else {  // MOUSE_RIGHT
      stuffcharReadbuff('#');
    }
    if ((State & MODE_INSERT) == 0) {
      exec_stuffed(NULL);
    }
  } else if (in_status_line || in_sep_line) {
    // Do nothing if on status line or vertical separator
    // Handle double clicks otherwise
  } else if ((mod_mask & MOD_MASK_MULTI_CLICK) && (State & (MODE_NORMAL | MODE_INSERT))
             && mouse_can_visual) {
    if (is_click || !Visual.active) {
      if (Visual.active) {
        orig_cursor = Visual.start;
      } else {
        Visual.start = curwin->w_cursor;
        orig_cursor = Visual.start;
        Visual.active = true;
        Visual.reselect = true;
        // start Select mode if 'selectmode' contains "mouse"
        may_start_select('o');
        setmouse();
      }
      if ((mod_mask & MOD_MASK_MULTI_CLICK) == MOD_MASK_2CLICK) {
        // Double click with ALT pressed makes it blockwise.
        if (mod_mask & MOD_MASK_ALT) {
          Visual.mode = Ctrl_V;
        } else {
          Visual.mode = 'v';
        }
      } else if ((mod_mask & MOD_MASK_MULTI_CLICK) == MOD_MASK_3CLICK) {
        Visual.mode = 'V';
      } else if ((mod_mask & MOD_MASK_MULTI_CLICK) == MOD_MASK_4CLICK) {
        Visual.mode = Ctrl_V;
      }
    }
    // A double click selects a word or a block.
    if ((mod_mask & MOD_MASK_MULTI_CLICK) == MOD_MASK_2CLICK) {
      pos_T *pos = NULL;

      if (is_click) {
        // If the character under the cursor (skipping white space) is
        // not a word character, try finding a match and select a (),
        // {}, [], #if/#endif, etc. block.
        end_visual = curwin->w_cursor;
        int gc;
        while (gc = gchar_pos(&end_visual), ascii_iswhite(gc)) {
          inc(&end_visual);
        }
        if (oap != NULL) {
          oap->motion_type = kMTCharWise;
        }
        if (oap != NULL
            && Visual.mode == 'v'
            && !vim_iswordc(gchar_pos(&end_visual))
            && equalpos(curwin->w_cursor, Visual.start)
            && (pos = findmatch(oap, NUL)) != NULL) {
          curwin->w_cursor = *pos;
          if (oap->motion_type == kMTLineWise) {
            Visual.mode = 'V';
          } else if (*p_sel == 'e') {
            if (lt(curwin->w_cursor, Visual.start)) {
              Visual.start.col++;
            } else {
              curwin->w_cursor.col++;
            }
          }
        }
      }

      if (pos == NULL && (is_click || is_drag)) {
        // When not found a match or when dragging: extend to include a word.
        if (lt(curwin->w_cursor, orig_cursor)) {
          find_start_of_word(&curwin->w_cursor);
          find_end_of_word(&Visual.start);
        } else {
          find_start_of_word(&Visual.start);
          if (*p_sel == 'e' && *get_cursor_pos_ptr() != NUL) {
            curwin->w_cursor.col +=
              utfc_ptr2len(get_cursor_pos_ptr());
          }
          find_end_of_word(&curwin->w_cursor);
        }
      }
      curwin->w_set_curswant = true;
    }
    if (is_click) {
      redraw_curbuf_later(UPD_INVERTED);  // update the inversion
    }
  } else if (Visual.active && !old_active) {
    if (mod_mask & MOD_MASK_ALT) {
      Visual.mode = Ctrl_V;
    } else {
      Visual.mode = 'v';
    }
  }

  // If Visual mode changed show it later.
  if ((!Visual.active && old_active && mode_displayed)
      || (Visual.active && p_smd && msg_silent == 0
          && (!old_active || Visual.mode != old_mode))) {
    redraw_cmdline = true;
  }

  return moved;
}

void ins_mouse(int c)
{
  win_T *old_curwin = curwin;

  undisplay_dollar();
  pos_T tpos = curwin->w_cursor;
  if (do_mouse(NULL, c, BACKWARD, 1, 0)) {
    win_T *new_curwin = curwin;

    if (curwin != old_curwin && win_valid(old_curwin)) {
      // Mouse took us to another window.  We need to go back to the
      // previous one to stop insert there properly.
      curwin = old_curwin;
      curbuf = curwin->w_buffer;
      if (bt_prompt(curbuf)) {
        // Restart Insert mode when re-entering the prompt buffer.
        curbuf->b_prompt_insert = 'A';
      }
    }
    start_arrow(curwin == old_curwin ? &tpos : NULL, true, NUL);
    if (curwin != new_curwin && win_valid(new_curwin)) {
      curwin = new_curwin;
      curbuf = curwin->w_buffer;
    }
    set_can_cindent(true);
  }

  // redraw status lines (in case another window became active)
  redraw_statuslines();
}

/// Common mouse wheel scrolling, shared between Insert mode and NV modes.
/// Default action is to scroll mouse_vert_step lines (or mouse_hor_step columns
/// depending on the scroll direction) or one page when Shift or Ctrl is used.
/// Direction is indicated by "cap->arg":
///    K_MOUSEUP    - MSCR_UP
///    K_MOUSEDOWN  - MSCR_DOWN
///    K_MOUSELEFT  - MSCR_LEFT
///    K_MOUSERIGHT - MSCR_RIGHT
/// "curwin" may have been changed to the window that should be scrolled and
/// differ from the window that actually has focus.
void do_mousescroll(cmdarg_T *cap)
{
  bool shift_or_ctrl = mod_mask & (MOD_MASK_SHIFT | MOD_MASK_CTRL);

  if (cap->arg == MSCR_UP || cap->arg == MSCR_DOWN) {
    // Vertical scrolling
    if ((State & MODE_NORMAL) && shift_or_ctrl) {
      // whole page up or down
      pagescroll(cap->arg ? FORWARD : BACKWARD, 1, false);
    } else {
      if (shift_or_ctrl) {
        // whole page up or down
        cap->count1 = curwin->w_botline - curwin->w_topline;
      } else {
        cap->count1 = (int)p_mousescroll_vert;
      }
      if (cap->count1 > 0) {
        cap->count0 = cap->count1;
        nv_scroll_line(cap);
      }
    }
  } else {
    // Horizontal scrolling
    int step = shift_or_ctrl ? curwin->w_view_width : (int)p_mousescroll_hor;
    colnr_T leftcol = curwin->w_leftcol + (cap->arg == MSCR_RIGHT ? -step : +step);
    leftcol = MAX(leftcol, 0);
    do_mousescroll_horiz(leftcol);
  }
}

/// Implementation for scrolling in Insert mode in direction "dir", which is one
/// of the MSCR_ values.
void ins_mousescroll(int dir)
{
  cmdarg_T cap;
  oparg_T oa;
  CLEAR_FIELD(cap);
  clear_oparg(&oa);
  cap.oap = &oa;
  cap.arg = dir;

  switch (dir) {
  case MSCR_UP:
    cap.cmdchar = K_MOUSEUP;
    break;
  case MSCR_DOWN:
    cap.cmdchar = K_MOUSEDOWN;
    break;
  case MSCR_LEFT:
    cap.cmdchar = K_MOUSELEFT;
    break;
  case MSCR_RIGHT:
    cap.cmdchar = K_MOUSERIGHT;
    break;
  default:
    siemsg("Invalid ins_mousescroll() argument: %d", dir);
  }

  win_T *old_curwin = curwin;
  if (mouse_row >= 0 && mouse_col >= 0) {
    // Find the window at the mouse pointer coordinates.
    // NOTE: Must restore "curwin" to "old_curwin" before returning!
    int grid = mouse_grid;
    int row = mouse_row;
    int col = mouse_col;
    curwin = mouse_find_win_inner(&grid, &row, &col);
    if (curwin == NULL) {
      curwin = old_curwin;
      return;
    }
    curbuf = curwin->w_buffer;
  }

  if (curwin == old_curwin) {
    // Don't scroll the current window if the popup menu is visible.
    if (pum_visible()) {
      return;
    }

    undisplay_dollar();
  }

  pos_T orig_cursor = curwin->w_cursor;

  // Call the common mouse scroll function shared with other modes.
  do_mousescroll(&cap);

  curwin->w_redr_status = true;
  curwin = old_curwin;
  curbuf = curwin->w_buffer;

  if (!equalpos(curwin->w_cursor, orig_cursor)) {
    start_arrow(&orig_cursor, true, NUL);
    set_can_cindent(true);
  }
}

/// Command-line mode implementation for scrolling in direction "dir", which is
/// one of the MSCR_ values.  Scrolls the completion info popup when the mouse
/// pointer is on top of it.
/// Returns true when the info popup was scrolled.
bool cmdline_mousescroll(int dir)
{
  cmdarg_T cap;
  oparg_T oa;
  CLEAR_FIELD(cap);
  clear_oparg(&oa);
  cap.oap = &oa;
  cap.arg = dir;

  switch (dir) {
  case MSCR_UP:
    cap.cmdchar = K_MOUSEUP; break;
  case MSCR_DOWN:
    cap.cmdchar = K_MOUSEDOWN; break;
  case MSCR_LEFT:
    cap.cmdchar = K_MOUSELEFT; break;
  case MSCR_RIGHT:
    cap.cmdchar = K_MOUSERIGHT; break;
  }

  if (mouse_row < 0 || mouse_col < 0) {
    return false;
  }

  int grid = mouse_grid;
  int row = mouse_row;
  int col = mouse_col;

  // Only scroll when the mouse is on top of the info popup.
  win_T *wp = mouse_find_win_inner(&grid, &row, &col);
  if (wp == NULL || wp->w_kind != kWinInfo) {
    return false;
  }

  win_T *old_curwin = curwin;

  curwin = wp;
  curbuf = wp->w_buffer;
  // Call the common mouse scroll function shared with other modes.
  do_mousescroll(&cap);
  curwin = old_curwin;
  curbuf = curwin->w_buffer;

  // Cmdline mode doesn't normally call update_screen(), so call it here.
  update_screen();
  return true;
}

/// Return true if "c" is a mouse key.
bool is_mouse_key(int c)
{
  return c == K_LEFTMOUSE
         || c == K_LEFTMOUSE_NM
         || c == K_LEFTDRAG
         || c == K_LEFTRELEASE
         || c == K_LEFTRELEASE_NM
         || c == K_MOUSEMOVE
         || c == K_MIDDLEMOUSE
         || c == K_MIDDLEDRAG
         || c == K_MIDDLERELEASE
         || c == K_RIGHTMOUSE
         || c == K_RIGHTDRAG
         || c == K_RIGHTRELEASE
         || c == K_MOUSEDOWN
         || c == K_MOUSEUP
         || c == K_MOUSELEFT
         || c == K_MOUSERIGHT
         || c == K_X1MOUSE
         || c == K_X1DRAG
         || c == K_X1RELEASE
         || c == K_X2MOUSE
         || c == K_X2DRAG
         || c == K_X2RELEASE;
}

/// @return  true when 'mousemodel' is set to "popup" or "popup_setpos".
static bool mouse_model_popup(void)
{
  return p_mousem[0] == 'p';
}

static win_T *dragwin = NULL;  ///< window being dragged

/// Reset the window being dragged.  To be called when switching tab page.
void reset_dragwin(void)
{
  dragwin = NULL;
}

/// Gets the window that 'mousefocus' may activate at the given mouse position.
///
/// @return  NULL if there is none, e.g. on a statusline, separator, or non-focusable float.
static win_T *mouse_focus_target(int grid, int row, int col)
{
  if (row < 0 || (grid <= 1 && row == 0 && firstwin->w_winrow > 0)) {  // Unknown, or in tabline.
    return NULL;
  }

  win_T *wp = mouse_find_win_inner(&grid, &row, &col);
  if (wp == NULL || (wp->w_floating && !wp->w_config.focusable)) {
    return NULL;
  }

  // On statusline/separator?
  if (grid == DEFAULT_GRID_HANDLE
      && (row + wp->w_winbar_height < 0 || row + wp->w_winbar_height >= wp->w_height
          || col < 0 || col >= wp->w_width)) {
    return NULL;
  }

  return wp;
}

/// Handles 'mousefocus': schedules a window-switch if the mouse moved into a different window.
void mouse_focus(int prev_grid, int prev_row, int prev_col, int grid, int row, int col)
{
  if (input_blocking()) {  // Unfinished command or mapping. The event would run after it.
    return;
  }

  win_T *wp = mouse_focus_target(grid, row, col);
  if (wp != NULL && wp != mouse_focus_target(prev_grid, prev_row, prev_col)) {
    multiqueue_put(main_loop.events, mouse_focus_event, (void *)(intptr_t)curwin->handle);
  }
}

static void mouse_focus_event(void **argv)
{
  if (curwin->handle != (handle_T)(intptr_t)argv[0]) {  // Switched since the hover, e.g. by a key.
    return;
  }

  int grid, row, col;
  input_mouse_pos(&grid, &row, &col);
  win_T *wp = mouse_focus_target(grid, row, col);
  if (wp == NULL || wp == curwin) {
    return;
  }

  // Don't interrupt an insert, or an unfinished command, selection, prompt, or autocommand.
  if ((State != MODE_NORMAL && State != MODE_TERMINAL)
      || (State == MODE_NORMAL && (op_pending() || restart_edit != 0))
      || no_mapping != 0  // getchar()
      || Visual.active || autocmd_busy || cmdwin_type != 0 || text_locked()) {
    return;
  }

  win_enter(wp, true);
  did_cursorhold = false;

  if (State == MODE_TERMINAL && curbuf->terminal && !terminal_running(curbuf->terminal)) {
    Ins.stop_insert_mode = true;  // Else the next key would close the finished terminal.
  }
}

/// Move the cursor to the specified row and column on the screen.
/// Change current window if necessary. Returns an integer with the
/// CURSOR_MOVED bit set if the cursor has moved or unset otherwise.
///
/// The MOUSE_FOLD_CLOSE bit is set when clicked on the '-' in a fold column.
/// The MOUSE_FOLD_OPEN bit is set when clicked on the '+' in a fold column.
///
/// If flags has MOUSE_FOCUS, then the current window will not be changed, and
/// if the mouse is outside the window then the text will scroll, or if the
/// mouse was previously on a status line, then the status line may be dragged.
///
/// If flags has MOUSE_MAY_VIS, then Visual mode will be started before the
/// cursor is moved unless the cursor was on a status line or window bar.
/// This function returns one of IN_UNKNOWN, IN_BUFFER, IN_STATUS_LINE or
/// IN_SEP_LINE depending on where the cursor was clicked.
///
/// If flags has MOUSE_MAY_STOP_VIS, then Visual mode will be stopped, unless
/// the mouse is on the status line or window bar of the same window.
///
/// If flags has MOUSE_DID_MOVE, nothing is done if the mouse didn't move since
/// the last call.
///
/// If flags has MOUSE_SETPOS, nothing is done, only the current position is
/// remembered.
///
/// @param inclusive  used for inclusive operator, can be NULL
/// @param which_button  MOUSE_LEFT, MOUSE_RIGHT, MOUSE_MIDDLE
int jump_to_mouse(int flags, bool *inclusive, int which_button)
{
  static int status_line_offset = 0;        // #lines offset from status line
  static int sep_line_offset = 0;           // #cols offset from sep line
  static bool on_status_line = false;
  static bool on_sep_line = false;
  static bool on_winbar = false;
  static bool on_statuscol = false;
  static int prev_row = -1;
  static int prev_col = -1;
  static int did_drag = false;          // drag was noticed

  int count;
  bool first;
  int row = mouse_row;
  int col = mouse_col;
  int grid = mouse_grid;
  int fdc = 0;
  bool keep_focus = flags & MOUSE_FOCUS;

  mouse_past_bottom = false;
  mouse_past_eol = false;

  if (flags & MOUSE_RELEASED) {
    // On button release we may change window focus if positioned on a
    // status line and no dragging happened.
    if (dragwin != NULL && !did_drag) {
      flags &= ~(MOUSE_FOCUS | MOUSE_DID_MOVE);
    }
    dragwin = NULL;
    did_drag = false;
  }

  if ((flags & MOUSE_DID_MOVE)
      && prev_row == mouse_row
      && prev_col == mouse_col) {
retnomove:
    // before moving the cursor for a left click which is NOT in a status
    // line, stop Visual mode
    if (status_line_offset) {
      return IN_STATUS_LINE;
    }
    if (sep_line_offset) {
      return IN_SEP_LINE;
    }
    if (on_winbar) {
      return IN_OTHER_WIN | MOUSE_WINBAR;
    }
    if (on_statuscol) {
      return IN_OTHER_WIN | MOUSE_STATUSCOL;
    }
    if (flags & MOUSE_MAY_STOP_VIS) {
      end_visual_mode();
      redraw_curbuf_later(UPD_INVERTED);  // delete the inversion
    }
    return IN_BUFFER;
  }

  prev_row = mouse_row;
  prev_col = mouse_col;

  if (flags & MOUSE_SETPOS) {
    goto retnomove;                             // ugly goto...
  }

  if (row < 0 || col < 0) {                   // check if it makes sense
    return IN_UNKNOWN;
  }

  // find the window where the row is in and adjust "row" and "col" to be
  // relative to top-left of the window inner area
  win_T *wp = mouse_find_win_inner(&grid, &row, &col);
  if (wp == NULL) {
    return IN_UNKNOWN;
  }

  bool below_window = grid == DEFAULT_GRID_HANDLE && row + wp->w_winbar_height >= wp->w_height;
  on_status_line = below_window && row + wp->w_winbar_height - wp->w_height + 1 == 1;
  on_sep_line = grid == DEFAULT_GRID_HANDLE && col >= wp->w_width && col - wp->w_width + 1 == 1;
  // Columns outside the view are e.g. the vertical separator or a float border.
  bool in_view_col = col >= 0 && col < wp->w_view_width;
  on_winbar = in_view_col && row < 0 && row + wp->w_winbar_height >= 0;
  on_statuscol = in_view_col && row >= 0 && row < wp->w_view_height
                 && *wp->w_p_stc != NUL
                 && (wp->w_p_rl
                     ? col >= wp->w_view_width - win_col_off(wp)
                     : col < win_col_off(wp));

  // The rightmost character of the status line might be a vertical
  // separator character if there is no connecting window to the right.
  if (on_status_line && on_sep_line) {
    if (stl_connected(wp)) {
      on_sep_line = false;
    } else {
      on_status_line = false;
    }
  }

  if (keep_focus) {
    // If we can't change focus, set the value of row, col and grid back to absolute values
    // since the values relative to the window are only used when keep_focus is false
    row = mouse_row;
    col = mouse_col;
    grid = mouse_grid;
  }

  win_T *old_curwin = curwin;
  pos_T old_cursor = curwin->w_cursor;
  win_T *resolved = NULL;  // Window the click was resolved in.
  linenr_T lnum = 0;
  colnr_T vcol = 0;
  int mouse_fold_flags = 0;
  if (!keep_focus) {
    if (on_winbar) {
      return IN_OTHER_WIN | MOUSE_WINBAR;
    }

    if (on_statuscol) {
      goto foldclick;
    }

    fdc = win_fdccol_count(wp);
    dragwin = NULL;

    // winpos and height may change in win_enter()!
    if (below_window) {
      // In (or below) status line
      status_line_offset = row + wp->w_winbar_height - wp->w_height + 1;
      dragwin = wp;
    } else {
      status_line_offset = 0;
    }

    if (grid == DEFAULT_GRID_HANDLE && col >= wp->w_width) {
      // In separator line
      sep_line_offset = col - wp->w_width + 1;
      dragwin = wp;
    } else {
      sep_line_offset = 0;
    }

    // The rightmost character of the status line might be a vertical
    // separator character if there is no connecting window to the right.
    if (status_line_offset && sep_line_offset) {
      if (stl_connected(wp)) {
        sep_line_offset = 0;
      } else {
        status_line_offset = 0;
      }
    }

    // Before jumping to another buffer, or moving the cursor for a left
    // click, stop Visual mode.
    bool const stop_visual = Visual.active
                             && (wp->w_buffer != curwin->w_buffer
                                 || (!status_line_offset
                                     && !sep_line_offset
                                     && (wp->w_p_rl
                                         ? col < wp->w_view_width - fdc
                                         : col >= fdc)
                                     && (flags & MOUSE_MAY_STOP_VIS)));
    // Ending Visual mode or entering the window can change what is concealed.
    if (!status_line_offset && !sep_line_offset) {
      resolved = wp;
      mouse_past_bottom = mouse_resolve(wp, row, col, &lnum, &vcol, &mouse_fold_flags);
    }
    if (stop_visual) {
      end_visual_mode();
      redraw_curbuf_later(UPD_INVERTED);  // delete the inversion
    }
    // Only change window focus when not clicking on or dragging the
    // status line.  Do change focus when releasing the mouse button
    // (MOUSE_FOCUS was set above if we dragged first).
    if (dragwin == NULL || (flags & MOUSE_RELEASED)) {
      win_enter(wp, true);                      // can make wp invalid!
    }

    if (status_line_offset) {                       // In (or below) status line
      // Don't use start_arrow() if we're in the same window
      if (curwin == old_curwin) {
        return IN_STATUS_LINE;
      }
      return IN_STATUS_LINE | CURSOR_MOVED;
    }
    if (sep_line_offset) {                          // In (or below) status line
      // Don't use start_arrow() if we're in the same window
      if (curwin == old_curwin) {
        return IN_SEP_LINE;
      }
      return IN_SEP_LINE | CURSOR_MOVED;
    }
  } else if (status_line_offset) {
    if (which_button == MOUSE_LEFT && dragwin != NULL) {
      // Drag the status line
      count = row - dragwin->w_winrow - dragwin->w_height + 1
              - status_line_offset;
      win_drag_status_line(dragwin, count);
      did_drag |= count;
    }
    return IN_STATUS_LINE;                      // Cursor didn't move
  } else if (sep_line_offset && which_button == MOUSE_LEFT) {
    if (dragwin != NULL) {
      // Drag the separator column
      count = col - dragwin->w_wincol - dragwin->w_width + 1
              - sep_line_offset;
      win_drag_vsep_line(dragwin, count);
      did_drag |= count;
    }
    return IN_SEP_LINE;                         // Cursor didn't move
  } else if (on_status_line && which_button == MOUSE_RIGHT) {
    return IN_STATUS_LINE;
  } else if (on_winbar && which_button == MOUSE_RIGHT) {
    // After a click on the window bar don't start Visual mode.
    return IN_OTHER_WIN | MOUSE_WINBAR;
  } else if (on_statuscol && which_button == MOUSE_RIGHT) {
    // After a click on the status column don't start Visual mode.
    return IN_OTHER_WIN | MOUSE_STATUSCOL;
  } else {
    // keep_window_focus must be true
    // before moving the cursor for a left click, stop Visual mode
    if (flags & MOUSE_MAY_STOP_VIS) {
      end_visual_mode();
      redraw_curbuf_later(UPD_INVERTED);  // delete the inversion
    }

    if (grid == 0) {
      row -= curwin->w_grid_alloc.comp_row + curwin->w_grid.row_offset;
      col -= curwin->w_grid_alloc.comp_col + curwin->w_grid.col_offset;
    } else if (grid != DEFAULT_GRID_HANDLE) {
      row -= curwin->w_grid.row_offset;
      col -= curwin->w_grid.col_offset;
    }

    // When clicking beyond the end of the window, scroll the screen.
    // Scroll by however many rows outside the window we are.
    if (row < 0) {
      count = 0;
      for (first = true; curwin->w_topline > 1;) {
        if (curwin->w_topfill < win_get_fill(curwin, curwin->w_topline)) {
          count++;
        } else {
          count += plines_win(curwin, curwin->w_topline - 1, true);
        }
        if (!first && count > -row) {
          break;
        }
        first = false;
        hasFolding(curwin, curwin->w_topline, &curwin->w_topline, NULL);
        if (curwin->w_topfill < win_get_fill(curwin, curwin->w_topline)) {
          curwin->w_topfill++;
        } else {
          curwin->w_topline--;
          curwin->w_topfill = 0;
        }
      }
      check_topfill(curwin, false);
      curwin->w_valid &=
        ~(VALID_WROW|VALID_CROW|VALID_BOTLINE|VALID_BOTLINE_AP);
      redraw_later(curwin, UPD_VALID);
      row = 0;
    } else if (row >= curwin->w_view_height) {
      count = 0;
      for (first = true; curwin->w_topline < curbuf->b_ml.ml_line_count;) {
        if (curwin->w_topfill > 0) {
          count++;
        } else {
          count += plines_win(curwin, curwin->w_topline, true);
        }

        if (!first && count > row - curwin->w_view_height + 1) {
          break;
        }
        first = false;

        if (curwin->w_topfill > 0) {
          curwin->w_topfill--;
        } else {
          if (hasFolding(curwin, curwin->w_topline, NULL, &curwin->w_topline)
              && curwin->w_topline == curbuf->b_ml.ml_line_count) {
            break;
          }
          curwin->w_topline++;
          curwin->w_topfill = win_get_fill(curwin, curwin->w_topline);
        }
      }
      check_topfill(curwin, false);
      redraw_later(curwin, UPD_VALID);
      curwin->w_valid &=
        ~(VALID_WROW|VALID_CROW|VALID_BOTLINE|VALID_BOTLINE_AP);
      row = curwin->w_view_height - 1;
    } else if (row == 0) {
      // When dragging the mouse, while the text has been scrolled up as
      // far as it goes, moving the mouse in the top line should scroll
      // the text down (done later when recomputing w_topline).
      if (mouse_dragging > 0
          && curwin->w_cursor.lnum
          == curwin->w_buffer->b_ml.ml_line_count
          && curwin->w_cursor.lnum == curwin->w_topline) {
        curwin->w_valid &= ~(VALID_TOPLINE);
      }
    }
  }

foldclick:;
  // Compute the position in the buffer line from the posn on the screen, if not resolved above or
  // autocommands of entering the window switched windows or deleted the line.
  if (resolved == NULL || resolved != curwin || lnum > curbuf->b_ml.ml_line_count) {
    mouse_fold_flags = 0;
    mouse_past_bottom = mouse_resolve(curwin, row, col, &lnum, &vcol, &mouse_fold_flags);
  }
  curwin->w_cursor.lnum = lnum;

  // Start Visual mode before coladvance(), for when 'sel' != "old"
  if ((flags & MOUSE_MAY_VIS) && !Visual.active) {
    Visual.start = old_cursor;
    Visual.active = true;
    Visual.reselect = true;
    // if 'selectmode' contains "mouse", start Select mode
    may_start_select('o');
    setmouse();

    if (p_smd && msg_silent == 0) {
      redraw_cmdline = true;            // show visual mode later
    }
  }

  curwin->w_curswant = vcol;
  curwin->w_set_curswant = false;       // May still have been true
  if (coladvance(curwin, vcol) == FAIL) {       // Mouse click beyond end of line
    if (inclusive != NULL) {
      *inclusive = true;
    }
    mouse_past_eol = true;
  } else if (inclusive != NULL) {
    *inclusive = false;
  }

  count = on_statuscol ? (IN_OTHER_WIN|MOUSE_STATUSCOL) : IN_BUFFER;
  if (curwin != old_curwin || curwin->w_cursor.lnum != old_cursor.lnum
      || curwin->w_cursor.col != old_cursor.col) {
    count |= CURSOR_MOVED;              // Cursor has moved
  }

  count |= mouse_fold_flags;

  return count;
}

/// Make a horizontal scroll to "leftcol".
/// @return true if the cursor moved, false otherwise.
static bool do_mousescroll_horiz(colnr_T leftcol)
{
  if (curwin->w_p_wrap) {
    return false;  // no horizontal scrolling when wrapping
  }
  if (curwin->w_leftcol == leftcol) {
    return false;  // already there
  }

  // When the line of the cursor is too short, move the cursor to the
  // longest visible line.
  if (!virtual_active(curwin)
      && leftcol > scroll_line_len(curwin->w_cursor.lnum)) {
    curwin->w_cursor.lnum = find_longest_lnum();
    curwin->w_cursor.col = 0;
  }

  return set_leftcol(curwin, leftcol);
}

/// Normal and Visual modes implementation for scrolling in direction
/// "cap->arg", which is one of the MSCR_ values.
void nv_mousescroll(cmdarg_T *cap)
{
  win_T *const old_curwin = curwin;

  if (mouse_row >= 0 && mouse_col >= 0) {
    // Find the window at the mouse pointer coordinates.
    // NOTE: Must restore "curwin" to "old_curwin" before returning!
    int grid = mouse_grid;
    int row = mouse_row;
    int col = mouse_col;
    curwin = mouse_find_win_inner(&grid, &row, &col);
    if (curwin == NULL) {
      curwin = old_curwin;
      return;
    }
    curbuf = curwin->w_buffer;
  }

  // Call the common mouse scroll function shared with other modes.
  do_mousescroll(cap);

  curwin->w_redr_status = true;
  curwin = old_curwin;
  curbuf = curwin->w_buffer;
}

/// Mouse clicks and drags.
void nv_mouse(cmdarg_T *cap)
{
  do_mouse(cap->oap, cap->cmdchar, BACKWARD, cap->count1, 0);
}

/// Compute the buffer line position from the screen position "rowp" / "colp" in
/// window "win".
/// Returns true if the position is below the last line.
bool mouse_comp_pos(win_T *win, int *rowp, int *colp, linenr_T *lnump)
{
  int col = *colp;
  int row = *rowp;
  bool retval = false;
  int count;

  if (win->w_p_rl) {
    col = win->w_view_width - 1 - col;
  }

  linenr_T lnum = win->w_topline;

  while (row > 0) {
    // Don't include filler lines in "count"
    int filler_lines = lnum == win->w_topline ? win->w_topfill : win_get_fill(win, lnum);
    count = plines_win_nofill(win, lnum, false);

    if (win->w_skipcol > 0 && lnum == win->w_topline) {
      int width1 = win->w_view_width - win_col_off(win);

      if (width1 > 0) {
        int skip_lines = 0;

        // Adjust for 'smoothscroll' clipping the top screen lines.
        // A similar formula is used in curs_columns().
        if (win->w_skipcol > width1) {
          skip_lines = (win->w_skipcol - width1) / (width1 + win_col_off2(win)) + 1;
        } else if (win->w_skipcol > 0) {
          skip_lines = 1;
        }

        count -= skip_lines;
      }
    }

    if (count + filler_lines > row) {
      break;            // Position is in this buffer line.
    }

    hasFolding(win, lnum, NULL, &lnum);

    if (lnum == win->w_buffer->b_ml.ml_line_count) {
      retval = true;
      break;                    // past end of file
    }
    row -= count + filler_lines;
    lnum++;
  }

  int virt_below = 0;
  int virt_lines = decor_virt_lines(win, lnum - 1, lnum, &virt_below, NULL, true);
  int diff_fill = diff_check_fill(win, lnum);
  int skip_fill = lnum == win->w_topline ? virt_lines + diff_fill - win->w_topfill : 0;

  // Compute v:virt/lnum as it was when the statuscolmn was drawn. Used to fetch
  // the click definition for this row from w_statuscol_click_defs, and so that
  // it is available in 'statuscolumn' click handlers.
  int virtnum = row - (virt_lines + diff_fill - skip_fill);
  if (row < virt_below - skip_fill) {
    // Clicking a "below" virtual line should interact with the line above,
    // rather than the next line to which it is attached in the decor/draw sense.
    lnum--;
    int virt_below_prev = 0;
    int virt_lines_prev = decor_virt_lines(win, lnum - 1, lnum, &virt_below_prev, NULL, true);
    int diff_fill_prev = diff_check_fill(win, lnum - 1);
    virtnum = -row - 1 - virt_lines_prev - diff_fill_prev + virt_below_prev;
  } else if (row < virt_lines + diff_fill - skip_fill) {
    virtnum = -row;
  }
  set_vim_var_nr(VV_LNUM, lnum);
  set_vim_var_nr(VV_VIRTNUM, virtnum);

  row -= virt_lines + diff_fill - skip_fill;

  // Mouse row reached, adjust lnum for concealed lines.
  while (lnum < win->w_buffer->b_ml.ml_line_count
         && decor_conceal_line(win, lnum - 1, false)) {
    lnum++;
    hasFolding(win, lnum, NULL, &lnum);
  }

  if (!retval) {
    // Compute the column without wrapping.
    int off = win_col_off(win) - win_col_off2(win);
    col = MAX(col, off);
    col += row * (win->w_view_width - off);

    // Add skip column for the topline.
    if (lnum == win->w_topline) {
      col += win->w_skipcol;
    }
  }

  if (!win->w_p_wrap) {
    col += win->w_leftcol;
  }

  // skip line number and fold column in front of the line
  col -= win_col_off(win);
  col = MAX(col, 0);

  *colp = disp_vcol2vcol(win, lnum, col);
  *rowp = row;
  *lnump = lnum;
  return retval;
}

/// Find the window at "grid" position "*rowp" and "*colp".  The positions are
/// updated to become relative to the top-left of the window inner area.
///
/// @return NULL when something is wrong.
win_T *mouse_find_win_inner(int *gridp, int *rowp, int *colp)
{
  win_T *wp_grid = mouse_find_grid_win(gridp, rowp, colp);
  if (wp_grid) {
    return wp_grid;
  } else if (*gridp > 1) {
    return NULL;
  }

  frame_T *fp = topframe;
  *rowp -= firstwin->w_winrow;
  while (true) {
    if (fp->fr_layout == FR_LEAF) {
      break;
    }
    if (fp->fr_layout == FR_ROW) {
      for (fp = fp->fr_child; fp->fr_next != NULL; fp = fp->fr_next) {
        if (*colp < fp->fr_width) {
          break;
        }
        *colp -= fp->fr_width;
      }
    } else {  // fr_layout == FR_COL
      for (fp = fp->fr_child; fp->fr_next != NULL; fp = fp->fr_next) {
        if (*rowp < fp->fr_height) {
          break;
        }
        *rowp -= fp->fr_height;
      }
    }
  }
  // When using a timer that closes a window the window might not actually
  // exist.
  FOR_ALL_WINDOWS_IN_TAB(wp, curtab) {
    if (wp == fp->fr_win) {
      *rowp -= wp->w_winbar_height;
      return wp;
    }
  }
  return NULL;
}

/// Find the window at "grid" position "*rowp" and "*colp".  The positions are
/// updated to become relative to the top-left of the window.
///
/// @return NULL when something is wrong.
win_T *mouse_find_win_outer(int *gridp, int *rowp, int *colp)
{
  win_T *wp = mouse_find_win_inner(gridp, rowp, colp);
  if (wp) {
    *rowp += wp->w_winrow_off;
    *colp += wp->w_wincol_off;
  }
  return wp;
}

static win_T *mouse_find_grid_win(int *gridp, int *rowp, int *colp)
{
  if (*gridp == msg_grid.handle) {
    *rowp += msg_grid_pos;
    *gridp = DEFAULT_GRID_HANDLE;
  } else if (*gridp > 1) {
    win_T *wp = get_win_by_grid_handle(*gridp);
    if (wp && wp->w_grid_alloc.chars
        && !(wp->w_floating && !wp->w_config.mouse)) {
      *rowp = MIN(*rowp - wp->w_grid.row_offset, wp->w_view_height - 1);
      *colp = MIN(*colp - wp->w_grid.col_offset, wp->w_view_width - 1);
      return wp;
    }
  } else if (*gridp == 0) {
    ScreenGrid *grid = ui_comp_mouse_focus(*rowp, *colp);
    if (grid == &pum_grid) {
      *gridp = grid->handle;
      *rowp -= grid->comp_row;
      *colp -= grid->comp_col;
      // The popup menu doesn't have a window, so return NULL
      return NULL;
    } else {
      FOR_ALL_WINDOWS_IN_TAB(wp, curtab) {
        if (&wp->w_grid_alloc != grid) {
          continue;
        }
        *gridp = grid->handle;
        *rowp -= wp->w_winrow + wp->w_grid.row_offset;
        *colp -= wp->w_wincol + wp->w_grid.col_offset;
        return wp;
      }
    }

    // No grid found, return the default grid. With multigrid this happens for split separators for
    // example.
    *gridp = DEFAULT_GRID_HANDLE;
  }
  return NULL;
}

/// Convert a virtual (screen) column to a character column.
/// The first column is zero.
colnr_T vcol2col(win_T *wp, linenr_T lnum, colnr_T vcol, colnr_T *coladdp)
  FUNC_ATTR_NONNULL_ARG(1) FUNC_ATTR_WARN_UNUSED_RESULT
{
  // try to advance to the specified column
  char *line = ml_get_buf(wp->w_buffer, lnum);
  CharsizeArg csarg;
  CSType cstype = init_charsize_arg(&csarg, wp, lnum, line);
  StrCharInfo ci = utf_ptr2StrCharInfo(line);
  int cur_vcol = 0;
  while (cur_vcol < vcol && *ci.ptr != NUL) {
    ClusterInfo cli = utf_ClusterInfo(ci);
    int next_vcol = cur_vcol + win_charsize(cstype, cur_vcol, ci.ptr, ci.chr.value, &csarg,
                                            cli.cells).width;
    if (next_vcol > vcol) {
      break;
    }
    cur_vcol = next_vcol;
    ci = cli.next;
  }

  if (coladdp != NULL) {
    *coladdp = vcol - cur_vcol;
  }
  return (colnr_T)(ci.ptr - line);
}

/// Set UI mouse depending on current mode and 'mouse'.
///
/// Emits mouse_on/mouse_off UI event (unless 'mouse' is empty).
void setmouse(void)
{
  ui_cursor_shape();
  ui_check_mouse();
}

/// Return length of line "lnum" for horizontal scrolling.
static colnr_T scroll_line_len(linenr_T lnum)
{
  colnr_T col = 0;
  char *line = ml_get(lnum);
  if (*line != NUL) {
    while (true) {
      int numchar = win_chartabsize(curwin, line, col);
      MB_PTR_ADV(line);
      if (*line == NUL) {    // don't count the last character
        break;
      }
      col += numchar;
    }
  }
  return col;
}

/// Find longest visible line number.
static linenr_T find_longest_lnum(void)
{
  linenr_T ret = 0;

  // Calculate maximum for horizontal scrollbar.  Check for reasonable
  // line numbers, topline and botline can be invalid when displaying is
  // postponed.
  if (curwin->w_topline <= curwin->w_cursor.lnum
      && curwin->w_botline > curwin->w_cursor.lnum
      && curwin->w_botline <= curbuf->b_ml.ml_line_count + 1) {
    colnr_T max = 0;

    // Use maximum of all visible lines.  Remember the lnum of the
    // longest line, closest to the cursor line.  Used when scrolling
    // below.
    for (linenr_T lnum = curwin->w_topline; lnum < curwin->w_botline; lnum++) {
      colnr_T len = scroll_line_len(lnum);
      if (len > max) {
        max = len;
        ret = lnum;
      } else if (len == max
                 && abs(lnum - curwin->w_cursor.lnum)
                 < abs(ret - curwin->w_cursor.lnum)) {
        ret = lnum;
      }
    }
  } else {
    // Use cursor line only.
    ret = curwin->w_cursor.lnum;
  }

  return ret;
}

/// Check clicked cell on its grid
static void mouse_check_grid(win_T *wp, colnr_T *vcolp, int *flagsp)
  FUNC_ATTR_NONNULL_ALL
{
  int click_grid = mouse_grid;
  int click_row = mouse_row;
  int click_col = mouse_col;

  // XXX: this doesn't change click_grid if it is 1, even with multigrid
  if (mouse_find_win_inner(&click_grid, &click_row, &click_col) != wp
      // Only use vcols[] after the window was redrawn.  Mainly matters
      // for tests, a user would not click before redrawing.
      || wp->w_redr_type != 0) {
    return;
  }
  int start_row = 0;
  int start_col = 0;
  ScreenGrid *gp = grid_adjust(&wp->w_grid, &start_row, &start_col);
  if (gp->handle != click_grid || gp->chars == NULL) {
    return;
  }
  click_row += start_row;
  click_col += start_col;
  if (click_row < 0 || click_row >= gp->rows
      || click_col < 0 || click_col >= gp->cols) {
    return;
  }

  const size_t off = gp->line_offset[click_row] + (size_t)click_col;
  colnr_T col_from_screen = gp->vcols[off];

  if (col_from_screen >= 0) {
    // Use the virtual column from vcols[], it is accurate also after
    // concealed characters.
    *vcolp = col_from_screen;
  }

  if (col_from_screen == -2) {
    *flagsp |= MOUSE_FOLD_OPEN;
  } else if (col_from_screen == -3) {
    *flagsp |= MOUSE_FOLD_CLOSE;
  }
}

/// Resolves a click at `row`/`col` of `wp` to a buffer line and vcol, as `wp` is drawn.
///
/// @return  Whether the click is below the last line.
static bool mouse_resolve(win_T *wp, int row, int col, linenr_T *lnump, colnr_T *vcolp, int *flagsp)
{
  colnr_T col_from_screen = -1;
  mouse_check_grid(wp, &col_from_screen, flagsp);
  bool const past_bottom = mouse_comp_pos(wp, &row, &col, lnump);
  *vcolp = col_from_screen >= 0 ? disp_vcol2vcol(wp, *lnump, col_from_screen) : col;
  return past_bottom;
}

/// "getmousepos()" function
void f_getmousepos(typval_T *argvars, typval_T *rettv, EvalFuncData fptr)
{
  int row = mouse_row;
  int col = mouse_col;
  int grid = mouse_grid;
  varnumber_T winid = 0;
  varnumber_T winrow = 0;
  varnumber_T wincol = 0;
  linenr_T lnum = 0;
  varnumber_T column = 0;
  colnr_T coladd = 0;

  tv_dict_alloc_ret(rettv);
  dict_T *d = rettv->vval.v_dict;

  tv_dict_add_nr(d, S_LEN("screenrow"), (varnumber_T)mouse_row + 1);
  tv_dict_add_nr(d, S_LEN("screencol"), (varnumber_T)mouse_col + 1);

  win_T *wp = mouse_find_win_inner(&grid, &row, &col);
  if (wp != NULL) {
    int height = wp->w_height + wp->w_hsep_height + wp->w_status_height;
    // The height is adjusted by 1 when there is a bottom border. This is not
    // necessary for a top border since `row` starts at -1 in that case.
    if (row < height + wp->w_border_adj[2]) {
      winid = wp->handle;
      winrow = row + 1 + wp->w_winrow_off;  // Adjust by 1 for top border
      wincol = col + 1 + wp->w_wincol_off;  // Adjust by 1 for left border
      if (row >= 0 && row < wp->w_height && col >= 0 && col < wp->w_width) {
        mouse_comp_pos(wp, &row, &col, &lnum);
        col = vcol2col(wp, lnum, col, &coladd);
        column = col + 1;
      }
    }
  }
  tv_dict_add_nr(d, S_LEN("winid"), winid);
  tv_dict_add_nr(d, S_LEN("winrow"), winrow);
  tv_dict_add_nr(d, S_LEN("wincol"), wincol);
  tv_dict_add_nr(d, S_LEN("line"), (varnumber_T)lnum);
  tv_dict_add_nr(d, S_LEN("column"), column);
  tv_dict_add_nr(d, S_LEN("coladd"), coladd);
}


// Smooth pixel scrolling using the kitty OSC 2254 + mode 5523 protocols.
typedef struct {
  bool enabled;
  int cell_height;
  int cell_width;
  bool active;
  int id;
  win_T *win;
  int row, col, width, height;
  int64_t p;
  int s;
  double pending_pixels;
  bool changed_sms;
  bool prev_sms;
} SmoothScrollState;

static SmoothScrollState smooth;
static bool smooth_scroll_in_mouse = false;

bool smooth_scroll_is_enabled(void)
{
  return smooth.enabled;
}

bool smooth_scroll_mouse_scrolling(void)
{
  return smooth_scroll_in_mouse;
}

static int64_t smooth_floor_div(int64_t a, int64_t b)
{
  int64_t q = a / b;
  int64_t r = a % b;
  if (r != 0 && ((r < 0) != (b < 0))) {
    q--;
  }
  return q;
}

static int64_t smooth_ceil_div(int64_t a, int64_t b)
{
  return -smooth_floor_div(-a, b);
}

static void smooth_scroll_restore_window(void)
{
  if (smooth.changed_sms && smooth.win != NULL && win_valid(smooth.win)) {
    smooth.win->w_p_sms = smooth.prev_sms;
    if (!smooth.prev_sms) {
      smooth.win->w_skipcol = 0;
      redraw_later(smooth.win, UPD_VALID);
    }
  }
  smooth.changed_sms = false;
}

static void smooth_scroll_send_remove(void)
{
  if (smooth.active) {
    ui_call__smooth_scroll(kSmoothScrollRemove, smooth.id, 0, 0, 0, 0, 0);
  }
  smooth_scroll_restore_window();
  smooth.active = false;
  smooth.win = NULL;
  smooth.pending_pixels = 0;
}

void smooth_scroll_init(int cell_height, int cell_width)
{
  smooth.enabled = cell_height > 0;
  smooth.cell_height = MAX(1, cell_height);
  smooth.changed_sms = false;
  smooth.cell_width = MAX(1, cell_width);
  smooth.active = false;
  smooth.win = NULL;
  smooth.pending_pixels = 0;
  smooth.p = 0;
  smooth.s = 0;
}

void smooth_scroll_reset_from_tui(void)
{
  smooth_scroll_restore_window();
  smooth.active = false;
  smooth.win = NULL;
  smooth.pending_pixels = 0;
  smooth.p = 0;
  smooth.s = 0;
}

static win_T *smooth_find_window(int row, int col)
{
  int grid = DEFAULT_GRID_HANDLE;
  int r = row;
  int c = col;
  win_T *wp = mouse_find_win_inner(&grid, &r, &c);
  if (wp == NULL || r < 0 || c < 0 || r >= wp->w_view_height || c >= wp->w_view_width) {
    return NULL;
  }
  return wp;
}

static bool smooth_scroll_window_rect(win_T *wp, int *row, int *col, int *width, int *height)
{
  if (wp == NULL || !win_valid(wp) || wp->w_floating || wp->w_grid.target != &default_grid) {
    return false;
  }
  if (wp->w_view_width <= 0 || wp->w_view_height <= 0) {
    return false;
  }
  int r = wp->w_grid.row_offset;
  int c = wp->w_grid.col_offset;
  int w = wp->w_view_width;
  int h = wp->w_view_height;
  if (r < 0 || c < 0 || w <= 0 || h <= 0 || r + h > Rows || c + w > Columns) {
    return false;
  }
  FOR_ALL_WINDOWS_IN_TAB(other, curtab) {
    if (!other->w_floating || other->w_config.hide || other->w_grid_alloc.chars == NULL) {
      continue;
    }
    int orow = other->w_winrow;
    int ocol = other->w_wincol;
    int oheight = other->w_height_outer;
    int owidth = other->w_width_outer;
    if (!(orow >= r + h || orow + oheight <= r || ocol >= c + w || ocol + owidth <= c)) {
      return false;
    }
  }
  *row = r;
  *col = c;
  *width = w;
  *height = h;
  return true;
}

/// Scroll window wp by up to steps screen lines, returning actual lines moved.
/// forward=true moves towards the end of the buffer (top line increases).
static int smooth_scroll_window_lines(win_T *wp, int steps, bool forward)
{
  int changed = 0;
  win_T *old_curwin = curwin;
  buf_T *old_curbuf = curbuf;
  curwin = wp;
  curbuf = wp->w_buffer;
  bool prev_in_mouse = smooth_scroll_in_mouse;
  smooth_scroll_in_mouse = true;
  for (int i = 0; i < steps; i++) {
    linenr_T topline = wp->w_topline;
    int topfill = wp->w_topfill;
    colnr_T skipcol = wp->w_skipcol;
    // scroll_redraw(up=true) is CTRL-E: content moves up, top line increases.
    scroll_redraw(forward, 1);
    if (wp->w_topline == topline && wp->w_topfill == topfill && wp->w_skipcol == skipcol) {
      break;
    }
    changed += forward ? 1 : -1;
  }
  smooth_scroll_in_mouse = prev_in_mouse;
  wp->w_redr_status = true;
  curwin = old_curwin;
  curbuf = old_curbuf;
  return changed;
}

void smooth_scroll_notify_viewport_scroll(win_T *wp, int rows)
{
  if (!smooth.enabled || rows == 0 || wp == NULL || !win_valid(wp) || wp->w_floating
      || wp->w_grid.target != &default_grid) {
    return;
  }
  int r = wp->w_grid.row_offset;
  int c = wp->w_grid.col_offset;
  int w = wp->w_view_width;
  int h = wp->w_view_height;
  int wr = 0, wc = 0, ww = 0, wh = 0;
  if (!smooth_scroll_window_rect(wp, &wr, &wc, &ww, &wh) || wr != r || wc != c || ww != w
      || wh != h) {
    return;
  }
  ui_call__smooth_scroll(kSmoothScrollKey, 0, r, c, w, h, rows);
}

static void smooth_scroll_fallback(win_T *wp, int dy)
{
  int lines = MAX(1, (int)p_mousescroll_vert);
  smooth_scroll_window_lines(wp, lines, dy > 0);
  update_screen();
  ui_flush();
}

void smooth_scroll_handle_wheel(int row, int col, int dx, int dy, int unit, int mult_milli)
{
  if (!smooth.enabled || smooth.cell_height <= 0 || dy == 0) {
    return;
  }
  double px_delta;
  if (unit == 2) {
    double m = mult_milli > 0 ? (double)mult_milli / 1000.0 : 1.0;
    px_delta = (double)dy * m;
  } else {
    double lpc = mult_milli > 0 ? (double)mult_milli / 1000.0 : 3.0;
    px_delta = lpc * (double)dy / 120.0 * (double)smooth.cell_height;
  }
  win_T *wp = smooth_find_window(row, col);
  int wr = 0, wc = 0, ww = 0, wh = 0;
  if (wp == NULL || !smooth_scroll_window_rect(wp, &wr, &wc, &ww, &wh)) {
    smooth_scroll_send_remove();
    if (wp != NULL) {
      smooth_scroll_fallback(wp, dy);
      ui_flush();
    }
    return;
  }
  if (smooth.active
      && (!win_valid(smooth.win) || smooth.win != wp || smooth.row != wr || smooth.col != wc
          || smooth.width != ww || smooth.height != wh)) {
    smooth_scroll_send_remove();
  }
  bool defined_now = false;
  if (!smooth.active) {
    smooth.id = 1;
    smooth.win = wp;
    smooth.row = wr;
    smooth.col = wc;
    smooth.width = ww;
    smooth.height = wh;
    smooth.p = 0;
    smooth.s = 0;
    smooth.pending_pixels = 0;
    smooth.changed_sms = wp->w_p_wrap && !wp->w_p_sms;
    if (smooth.changed_sms) {
      smooth.prev_sms = wp->w_p_sms;
      wp->w_p_sms = true;
    }
    smooth.active = true;
    defined_now = true;
    ui_call__smooth_scroll(kSmoothScrollDefine, smooth.id, smooth.row, smooth.col,
                           smooth.width, smooth.height, 0);
  }

  double val = smooth.pending_pixels + px_delta;
  int d;
  double rounded = round(val);
  if (fabs(val - rounded) < 1e-6) {
    d = (int)rounded;
    smooth.pending_pixels = 0;
  } else {
    d = (int)val;
    smooth.pending_pixels = val - d;
  }
  if (d == 0) {
    if (defined_now) {
      ui_flush();
    }
    return;
  }

  int64_t old_p = smooth.p;
  int old_s = smooth.s;
  int64_t target_p = old_p + d;
  if (target_p > 2147483647) {
    target_p = 2147483647;
  } else if (target_p < -2147483647) {
    target_p = -2147483647;
  }
  int h = smooth.cell_height;
  int64_t desired_s = old_s;
  if (target_p > old_p) {
    desired_s = smooth_ceil_div(target_p, h);
  } else if (target_p < old_p) {
    desired_s = smooth_floor_div(target_p, h);
  }
  int actual_s = old_s;
  if (desired_s != old_s) {
    int steps = (int)llabs(desired_s - old_s);
    bool forward = desired_s > old_s;
    actual_s = old_s + smooth_scroll_window_lines(wp, steps, forward);
  }
  int64_t new_p;
  if (actual_s == desired_s) {
    new_p = target_p;
  } else if (desired_s > old_s) {
    int64_t limit = (int64_t)actual_s * h;
    new_p = MIN(target_p, MAX(old_p, limit));
  } else {
    int64_t limit = (int64_t)actual_s * h;
    new_p = MAX(target_p, MIN(old_p, limit));
  }
  if (new_p == old_p && actual_s == old_s) {
    smooth.pending_pixels = 0;
    if (defined_now) {
      ui_flush();
    }
    return;
  }
  int action = actual_s != old_s ? kSmoothScrollSync : kSmoothScrollTo;
  ui_call__smooth_scroll(action, smooth.id, 0, 0, 0, 0, (Integer)new_p);
  smooth.p = new_p;
  smooth.s = actual_s;
  if (actual_s != old_s) {
    update_screen();
  }
  ui_flush();
}
