// Context = "full app state" abstraction. So named to disambiguate state.c, which is about the
// event-loop state-machine, not "total program state".
//
// Unified interface of:
// + shada
// + CtxSwitch/ctx_switch (FKA: aucmd_prepbuf, switch_win, win_execute_T)
// + TODO: save_state_T/save_current_state
// + TODO: sessions
// + TODO: undo save/restore (for cmdpreview, multicursor)
// + TODO: TRY_WRAP ?
// + TODO: viewstate_T ?
//
// Related:
// - vim.with()
// - switch_option_context(), restore_option_context()
// - McSandbox/mc_sandbox_enter: input-replay guard. Sibling axis to ctx_switch() and ctx_save().

#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "nvim/api/extmark.h"
#include "nvim/api/keysets_defs.h"
#include "nvim/api/private/converter.h"
#include "nvim/api/private/defs.h"
#include "nvim/api/private/helpers.h"
#include "nvim/api/vim.h"
#include "nvim/api/vimscript.h"
#include "nvim/autocmd.h"
#include "nvim/buffer.h"
#include "nvim/context.h"
#include "nvim/cursor.h"
#include "nvim/decoration.h"
#include "nvim/eval/encode.h"
#include "nvim/eval/typval.h"
#include "nvim/eval/typval_defs.h"
#include "nvim/eval/userfunc.h"
#include "nvim/eval/vars.h"
#include "nvim/ex_docmd.h"
#include "nvim/extmark.h"
#include "nvim/fileio.h"
#include "nvim/globals.h"
#include "nvim/hashtab.h"
#include "nvim/keycodes.h"
#include "nvim/mark.h"
#include "nvim/marktree.h"
#include "nvim/memory.h"
#include "nvim/memory_defs.h"
#include "nvim/option.h"
#include "nvim/option_defs.h"
#include "nvim/option_vars.h"
#include "nvim/os/fs.h"
#include "nvim/path.h"
#include "nvim/register.h"
#include "nvim/shada.h"
#include "nvim/state_defs.h"
#include "nvim/vim_defs.h"
#include "nvim/window.h"
#include "nvim/winfloat.h"

#include "context.c.generated.h"

/// Nesting depth of ctx_switch() calls that changed curwin.
static int _ctx_switch_depth = 0;

/// curwin saved by the outermost curwin-changing ctx_switch() (0: none).
static handle_T _ctx_saved_curwin = 0;

/// Tabpage temporarily entered by the innermost cross-tab kCtxNoDisplay ctx_switch() (0: none).
static handle_T _ctx_nodisplay_tab = 0;

/// Nesting depth of kCtxNoDisplay ctx_switch() calls with a tabpage argument.
static int _ctx_nodisplay_depth = 0;

/// Namespace for the extmarks tracking a Context's kCtxVisual/kCtxMarks positions.
static uint32_t ctx_marks_ns(void)
{
  static uint32_t ns = 0;
  if (ns == 0) {
    ns = (uint32_t)nvim_create_namespace(STATIC_CSTR_AS_STRING("nvim.context"));
  }
  return ns;
}

/// kCtxVisual/kCtxMarks positions of `ctx`, in `Context.pos_marks` order. NULL: not in `flags`.
static void ctx_positions(Context *ctx, CtxStateFlags flags, pos_T *pos[6])
{
  const bool visual = flags & kCtxVisual;
  const bool marks = flags & kCtxMarks;
  pos[0] = visual ? &ctx->visual.vi_start : NULL;
  pos[1] = visual ? &ctx->visual.vi_end : NULL;
  pos[2] = marks ? &ctx->op_start : NULL;
  pos[3] = marks ? &ctx->op_end : NULL;
  pos[4] = marks ? &ctx->last_change.mark : NULL;
  pos[5] = marks ? &ctx->last_insert.mark : NULL;
}

/// Frees a Context's resources and resets it via CONTEXT_INIT (thus the Context can be "reused").
void ctx_free(Context *ctx)
  FUNC_ATTR_NONNULL_ALL
{
  buf_T *buf = handle_get_buffer(ctx->buf);
  if (buf != NULL) {  // Else the extmarks died with the buffer.
    for (size_t i = 0; i < ARRAY_SIZE(ctx->pos_marks); i++) {
      if (ctx->pos_marks[i] != 0) {
        extmark_del_id(buf, ctx_marks_ns(), ctx->pos_marks[i]);
      }
    }
  }
  api_free_string(ctx->regs);
  api_free_string(ctx->jumps);
  api_free_string(ctx->bufs);
  api_free_string(ctx->gvars);
  api_free_array(ctx->funcs);
  *ctx = (Context)CONTEXT_INIT;
}

/// Saves the editor state (ALL THE THINGS!!!1) to a context.
///
/// @param  ctx    Save to this context.
/// @param  flags  State types to save.
void ctx_save(Context *ctx, const CtxStateFlags flags)
  FUNC_ATTR_NONNULL_ALL
{
  if (flags & (kCtxCursor | kCtxVisual | kCtxMarks)) {
    // Its extmarks live in its buffer: re-save a Context only there, else ctx_free() it first.
    assert(ctx->buf == 0 || ctx->buf == curbuf->handle);
    ctx->buf = curbuf->handle;
    ctx->pos = (pos_T) {
      .lnum = curwin->w_cursor.lnum,
      .col = curwin->w_cursor.col,
      .coladd = curwin->w_cursor.coladd,
    };
  }

  if (flags & kCtxCursor) {
    ctx->curswant = curwin->w_set_curswant ? -1 : curwin->w_curswant;
  }

  if (flags & kCtxCount) {
    ctx->count = get_vim_var_nr(VV_COUNT);
    ctx->count1 = get_vim_var_nr(VV_COUNT1);
    ctx->prevcount = get_vim_var_nr(VV_PREVCOUNT);
  }

  if (flags & kCtxVisual) {
    ctx->visual = curbuf->b_visual;
    ctx->visual_mode_eval = curbuf->b_visual_mode_eval;
  }
  if (flags & kCtxMarks) {
    ctx->op_start = curbuf->b_op_start;
    ctx->op_end = curbuf->b_op_end;
    ctx->last_change = curbuf->b_last_change;
    ctx->last_insert = curbuf->b_last_insert;
  }
  if (flags & (kCtxVisual | kCtxMarks)) {
    // Track the positions by extmarks, so buffer edits before ctx_load() shift them.
    pos_T *pos[6];
    ctx_positions(ctx, flags, pos);
    for (size_t i = 0; i < ARRAY_SIZE(pos); i++) {
      if (pos[i] == NULL) {
        continue;
      }
      if (pos[i]->lnum == 0) {  // Unset mark: no extmark.
        if (ctx->pos_marks[i] != 0) {
          extmark_del_id(curbuf, ctx_marks_ns(), ctx->pos_marks[i]);
          ctx->pos_marks[i] = 0;
        }
        continue;
      }
      pos_T p = *pos[i];
      check_pos(curbuf, &p);  // Vim clamps marks at use; an extmark needs a valid position.
      extmark_set_pos(curbuf, ctx_marks_ns(), &ctx->pos_marks[i], p, true, true, false);
    }
  }

  if (flags & kCtxRegs) {
    ctx->regs = shada_encode_regs(false, 0);
  }

  if (flags & kCtxJumps) {
    ctx->jumps = shada_encode_jumps();
  }

  if (flags & kCtxBufs) {
    ctx->bufs = shada_encode_buflist();
  }

  if (flags & kCtxGVars) {
    ctx->gvars = shada_encode_gvars();
  }

  if (flags & (kCtxFuncs | kCtxSFuncs)) {
    const bool scriptonly = !(flags & kCtxFuncs);  // kCtxSFuncs: s: functions only
    ctx->funcs = (Array)ARRAY_DICT_INIT;
    Error err = ERROR_INIT;

    HASHTAB_ITER(func_tbl_get(), hi, {
      const char *const name = hi->hi_key;
      bool islambda = (strncmp(name, "<lambda>", 8) == 0);
      bool isscript = ((uint8_t)name[0] == K_SPECIAL);

      if (!islambda && (!scriptonly || isscript)) {
        size_t cmd_len = sizeof("func! ") + strlen(name);
        char *cmd = xmalloc(cmd_len);
        snprintf(cmd, cmd_len, "func! %s", name);
        Dict(exec_opts) opts = { .output = true };
        String func_body = exec_impl(VIML_INTERNAL_CALL, cstr_as_string(cmd), &opts, &err);
        xfree(cmd);
        if (!ERROR_SET(&err)) {
          ADD(ctx->funcs, STRING_OBJ(func_body));
        }
        api_clear_error(&err);
      }
    });
  }
}

/// Loads (restores) the editor state from a Context snapshot. Restores registers EXACTLY, unless
/// kCtxMergeReg is specified.
///
/// @param  ctx    Load from this context.
/// @param  flags  State types to load.
/// @param  loadflags  Controls load behavior.
void ctx_load(Context *ctx, const CtxStateFlags flags, const CtxLoadFlags loadflags)
  FUNC_ATTR_NONNULL_ALL
{
  // TODO(jkeyes): restore window (add a `win` param?), mode?

  if (flags & kCtxCursor) {
    assert(handle_get_buffer(ctx->buf) == curbuf);
    curwin->w_cursor = ctx->pos;  // The caller clamps it (check_cursor()).
    // Unset curswant: derive from the position, like a new cursor.
    if (ctx->curswant >= 0) {
      curwin->w_curswant = ctx->curswant;
      curwin->w_set_curswant = false;
    } else {
      curwin->w_set_curswant = true;
    }
  }

  if (flags & kCtxCount) {
    set_vim_var_nr(VV_COUNT, ctx->count);
    set_vim_var_nr(VV_COUNT1, ctx->count1);
    set_vim_var_nr(VV_PREVCOUNT, ctx->prevcount);
  }

  buf_T *buf = handle_get_buffer(ctx->buf);
  if ((flags & (kCtxVisual | kCtxMarks)) && buf != NULL) {
    pos_T *pos[6];
    ctx_positions(ctx, flags, pos);
    for (size_t i = 0; i < ARRAY_SIZE(pos); i++) {
      if (pos[i] == NULL || ctx->pos_marks[i] == 0) {
        continue;
      }
      // Shifted by edits since ctx_save(); a deleted mark keeps the saved position.
      extmark_get_pos(buf, ctx_marks_ns(), ctx->pos_marks[i], pos[i]);
    }
    if (flags & kCtxVisual) {
      buf->b_visual = ctx->visual;
      buf->b_visual_mode_eval = ctx->visual_mode_eval;
    }
    if (flags & kCtxMarks) {
      buf->b_op_start = ctx->op_start;
      buf->b_op_end = ctx->op_end;
      buf->b_last_change = ctx->last_change;
      buf->b_last_insert = ctx->last_insert;
    }
  }

  if (flags & kCtxRegs) {
    if (!(loadflags & kCtxMergeReg)) {
      // Avoid shada "merge" behavior for registers; restore "exact", don't merge.
      for (int i = 0; i < NUM_SAVED_REGISTERS; i++) {
        free_register(get_y_register(i));
      }
    }
    shada_read_string(ctx->regs, kShaDaWantInfo | kShaDaForceit | kShaDaNanos | kShaDaNoHistory);
  }

  if (flags & kCtxJumps) {
    shada_read_string(ctx->jumps, kShaDaWantInfo | kShaDaForceit | kShaDaNoHistory);
  }

  if (flags & kCtxBufs) {
    shada_read_string(ctx->bufs, kShaDaWantInfo | kShaDaForceit | kShaDaNoHistory | kShaDaNoOpt);
  }

  if (flags & kCtxGVars) {
    shada_read_string(ctx->gvars, kShaDaWantInfo | kShaDaForceit | kShaDaNoHistory | kShaDaNoOpt);
  }

  if (flags & kCtxFuncs) {
    for (size_t i = 0; i < ctx->funcs.size; i++) {
      do_cmdline_cmd(ctx->funcs.items[i].data.string.data);
    }
  }
}

/// Convert readfile()-style array to String
///
/// @param[in]  array  readfile()-style array to convert.
/// @param[out]  err   Error object.
///
/// @return String with conversion result.
static inline String array_to_string(Array array, Error *err)
  FUNC_ATTR_NONNULL_ALL
{
  String sbuf = STRING_INIT;

  typval_T list_tv;
  object_to_vim(ARRAY_OBJ(array), &list_tv, err);

  assert(list_tv.v_type == VAR_LIST);
  if (!encode_vim_list_to_buf(list_tv.vval.v_list, &sbuf.size, &sbuf.data)) {
    api_set_error(err, kErrorTypeException, "%s",
                  "E474: Failed to convert list to msgpack string buffer");
  }

  tv_clear(&list_tv);
  return sbuf;
}

/// Converts Context to Dict representation.
///
/// @param[in]  ctx  Context to convert.
///
/// @return Dict representing "ctx".
Dict ctx_to_dict(Context *ctx, Arena *arena)
  FUNC_ATTR_NONNULL_ALL
{
  assert(ctx != NULL);

  Dict rv = arena_dict(arena, 5);

  PUT_C(rv, "regs", ARRAY_OBJ(string_to_array(ctx->regs, false, arena)));
  PUT_C(rv, "jumps", ARRAY_OBJ(string_to_array(ctx->jumps, false, arena)));
  PUT_C(rv, "bufs", ARRAY_OBJ(string_to_array(ctx->bufs, false, arena)));
  PUT_C(rv, "gvars", ARRAY_OBJ(string_to_array(ctx->gvars, false, arena)));
  PUT_C(rv, "funcs", ARRAY_OBJ(copy_array(ctx->funcs, arena)));

  return rv;
}

/// Converts Dict representation of Context back to Context object.
///
/// @param[in]   dict  Context Dict representation.
/// @param[out]  ctx   Context object to store conversion result into.
/// @param[out]  err   Error object.
///
/// @return types of included context items.
CtxStateFlags ctx_from_dict(Dict dict, Context *ctx, Error *err)
  FUNC_ATTR_NONNULL_ALL
{
  assert(ctx != NULL);

  CtxStateFlags types = 0;
  for (size_t i = 0; i < dict.size && !ERROR_SET(err); i++) {
    KeyValuePair item = dict.items[i];
    if (item.value.type != kObjectTypeArray) {
      continue;
    }
    if (strequal(item.key.data, "regs")) {
      types |= kCtxRegs;
      ctx->regs = array_to_string(item.value.data.array, err);
    } else if (strequal(item.key.data, "jumps")) {
      types |= kCtxJumps;
      ctx->jumps = array_to_string(item.value.data.array, err);
    } else if (strequal(item.key.data, "bufs")) {
      types |= kCtxBufs;
      ctx->bufs = array_to_string(item.value.data.array, err);
    } else if (strequal(item.key.data, "gvars")) {
      types |= kCtxGVars;
      ctx->gvars = array_to_string(item.value.data.array, err);
    } else if (strequal(item.key.data, "funcs")) {
      types |= kCtxFuncs;
      ctx->funcs = copy_object(item.value, NULL).data.array;
    }
  }

  return types;
}

/// Saves what ctx_dirs_restore() needs:
/// - `cwd_win`
/// - `cs_acd` ('autochdir')
/// - `globaldir`, if 'autochdir' may change it in another window (see do_autochdir()).
/// - kCtxKeepDirs: copies of the dir scopes of the target context.
///
/// @param wp  Target window, or NULL for a hidden buffer (temp window, which has no :lcd).
static void ctx_dirs_save(CtxSwitch *cs, win_T *wp, tabpage_T *tp, buf_T *buf)
  FUNC_ATTR_NONNULL_ARG(1, 3)
{
  cs->cs_cwd_win = cwd_win;
  // Restored `globaldir` undoes a raw chdir while switched, but not one before.
  char cwd[MAXPATHL];
  bool known = (p_acd || (cs->cs_flags & kCtxKeepDirs)) && refresh_cwd(cwd) == OK;
  if (known && globaldir != NULL && ((p_acd && wp != curwin) || (cs->cs_flags & kCtxKeepDirs))) {
    cs->cs_globaldir = xstrdup(globaldir);
  }
  if (known && is_autochdir()) {
    char dir[MAXPATHL];
    xstrlcpy(dir, curbuf->b_ffname, MAXPATHL);
    *path_tail_with_sep(dir) = NUL;
    cs->cs_acd = path_equal(dir, cwd, kPathCmpLiteral);
  }
  cs->cs_fnames_gen = fnames_dir_gen(NULL);
  if (cs->cs_flags & kCtxKeepDirs) {
    buf_T *target_buf = buf != NULL ? buf : wp->w_buffer;
    cs->cs_dirs_tab = tp->handle;
    cs->cs_w_localdir = wp == NULL || wp->w_localdir == NULL ? NULL : xstrdup(wp->w_localdir);
    cs->cs_b_localdir = target_buf->b_localdir == NULL ? NULL : xstrdup(target_buf->b_localdir);
    cs->cs_tp_localdir = tp->tp_localdir == NULL ? NULL : xstrdup(tp->tp_localdir);
  }
}

/// Restores the dir state saved by ctx_dirs_save(), then updates CWD for the restored context if it
/// changed while switched. An explicit :cd/:tcd/:lcd/:bcd thus persists in its scope, except with
/// kCtxKeepDirs (and `globaldir` set by `:cd` with 'autochdir').
static void ctx_dirs_restore(CtxSwitch *cs)
{
  cwd_win = cs->cs_cwd_win;
  if (cs->cs_globaldir != NULL) {
    char cwd[MAXPATHL];
    refresh_cwd(cwd);  // A raw chdir sets `globaldir`: undo that too.
    xfree(globaldir);
    globaldir = cs->cs_globaldir;
    cs->cs_globaldir = NULL;
  }
  if (cs->cs_flags & kCtxKeepDirs) {
    // Restore the saved scope-local dirs, unless their owner is gone.
    win_T *wp = handle_get_window(cs->cs_new_curwin);
    if (wp != NULL) {
      xfree(wp->w_localdir);
      wp->w_localdir = cs->cs_w_localdir;
    } else {
      xfree(cs->cs_w_localdir);
    }
    buf_T *buf = bufref_valid(&cs->cs_new_curbuf) ? cs->cs_new_curbuf.br_buf : NULL;
    if (buf != NULL) {
      xfree(buf->b_localdir);
      buf->b_localdir = cs->cs_b_localdir;
    } else {
      xfree(cs->cs_b_localdir);
    }
    tabpage_T *tp = NULL;
    FOR_ALL_TABS(tp2) {
      if (tp2->handle == cs->cs_dirs_tab) {
        tp = tp2;
      }
    }
    if (tp != NULL) {
      xfree(tp->tp_localdir);
      tp->tp_localdir = cs->cs_tp_localdir;
    } else {
      xfree(cs->cs_tp_localdir);
    }
    cs->cs_w_localdir = cs->cs_b_localdir = cs->cs_tp_localdir = NULL;
  }
  if (!(cs->cs_flags & (kCtxKeepCwd | kCtxKeepDirs)) && cs->cs_fnames_gen == fnames_dir_gen(NULL)) {
    return;  // Nvim did not change CWD.
  }
  if (!(cs->cs_acd && do_autochdir())) {
    update_cwd(kCdCauseOther);
  }
}

/// true if Nvim changed CWD since ctx_switch(), e.g. it entered a :bcd dir. Then any relative
/// filenames are "stale".
bool ctx_cwd_changed(const CtxSwitch *cs)
{
  return cs->cs_fnames_gen != fnames_dir_gen(NULL);
}

/// Return true if `win` is an active entry in ctx_win[] (the pool of temporary scratch windows).
bool is_ctx_win(win_T *win)
{
  for (int i = 0; i < CTX_WIN_COUNT; i++) {
    if (ctx_win[i].cw_used && ctx_win[i].cw_win == win) {
      return true;
    }
  }
  return false;
}

/// Prepares a temporary "autocmd window" showing `buf`: allocated/reused from the `ctx_win[]` pool
/// and appended to the window list of curtab. Records what ctx_restore() needs to undo in `cs`.
///
/// Window lifecycle only: does not enter the window, no side effects (autocmds, chdir, redraw).
///
/// @return  the prepared autocmd window.
static win_T *ctx_win_prep(CtxSwitch *cs, buf_T *buf)
{
  bool need_append = true;  // Append `cw_win` to the window list.

  // Allocate a window when needed.
  int idx;
  for (idx = 0; idx < CTX_WIN_COUNT; idx++) {
    if (!ctx_win[idx].cw_used) {
      break;
    }
  }
  if (idx == CTX_WIN_COUNT) {
    kv_push(ctx_win_vec, ((CtxWin){
      .cw_win = NULL,
      .cw_used = false,
    }));
  }
  if (ctx_win[idx].cw_win == NULL) {
    win_alloc_ctx_win(idx);
    need_append = false;
  }
  win_T *cw_win = ctx_win[idx].cw_win;
  ctx_win[idx].cw_used = true;
  cs->cs_ctxwin_idx = idx;

  cw_win->w_buffer = buf;
  cw_win->w_s = &buf->b_s;
  buf->b_nwindows++;
  win_init_empty(cw_win);  // set cursor and topline to safe values

  XFREE_CLEAR(cw_win->w_localdir);  // A pooled temp window must not carry a stale :lcd.

  if (need_append) {
    win_append(lastwin, cw_win, NULL);
    pmap_put(int)(&window_handles, cw_win->handle, cw_win);
    win_config_float(cw_win, cw_win->w_config);
  }

  return cw_win;
}

/// Removes the temp win (FKA "autocmd win") prepared by ctx_win_prep() from the window list
/// (entering it if needed), and releases its pool slot. Caller must restore curwin (the removed
/// window is curwin) and the directory state saved in "cs".
///
/// @return  the removed autocmd window.
static win_T *ctx_win_rest(CtxSwitch *cs)
{
  win_T *cwp = ctx_win[cs->cs_ctxwin_idx].cw_win;

  // Find `cwp`, it can't be closed, but it may be in another tab page.
  // Do not trigger autocommands here.
  block_autocmds();
  if (curwin != cwp) {
    FOR_ALL_TAB_WINDOWS(tp, wp) {
      if (wp == cwp) {
        if (tp != curtab) {
          goto_tabpage_tp(tp, true, true);
        }
        win_goto(cwp);
        goto win_found;
      }
    }
  }
win_found:
  curbuf->b_nwindows--;
  // Remove the window.
  win_remove(curwin, NULL);
  pmap_del(int)(&window_handles, curwin->handle, NULL);

  // Mark window as "not used", but don't free, it can be used again.
  ctx_win[cs->cs_ctxwin_idx].cw_used = false;

  if (!valid_tabpage_win(curtab)) {
    // no valid window in current tabpage
    close_tabpage(curtab);
  }

  unblock_autocmds();
  return cwp;
}

/// Window saved by the outermost curwin-changing ctx_switch(), or NULL.  Used to restore the
/// actual current window when redrawing.
win_T *ctx_saved_curwin(void)
{
  return _ctx_saved_curwin == 0 ? NULL : win_find_by_handle(_ctx_saved_curwin);
}

/// Returns a valid non-ctx_win window in `curtab` to store as `tp_curwin`, preferring `preferred`.
static win_T *ctx_tab_curwin(win_T *preferred)
{
  if (!is_ctx_win(preferred) && win_valid(preferred)) {
    return preferred;
  }
  win_T *saved = ctx_saved_curwin();
  if (saved != NULL && !is_ctx_win(saved)) {
    return saved;
  }
  if (curtab->tp_curwin != preferred
      && !is_ctx_win(curtab->tp_curwin) && win_valid(curtab->tp_curwin)) {
    return curtab->tp_curwin;
  }
  FOR_ALL_WINDOWS_IN_TAB(wp, curtab) {
    if (!is_ctx_win(wp)) {
      return wp;
    }
  }
  return firstwin;
}

/// Switches curtab to `tp` without display side-effects, keeping a valid non-ctx_win `tp_curwin`
/// on the tabpage being left (preserving `curtab->tp_curwin` if it was temporarily visited).
static void ctx_switch_tabpage(tabpage_T *tp)
{
  win_T *const tp_curwin = curtab->handle == _ctx_nodisplay_tab
                           ? ctx_tab_curwin(curtab->tp_curwin)
                           : ctx_tab_curwin(curwin);
  unuse_tabpage(curtab);
  curtab->tp_curwin = tp_curwin;
  use_tabpage(tp);
}

/// Prepares a temporary execution context. ctx_restore() MUST be called afterwards, also when this
/// returns false.
///
/// - Passing `wp` makes that window the curwin (in tabpage `tp`, or NULL for current tabpage).
///   - (Legacy: switch_win(), switch_win_noblock(), win_execute_before().)
/// - Passing `buf`, stays in curwin if it shows `buf`, else enters a window showing `buf` in the
///   current tabpage, or prepares a temporary "autocmd window" (never switches tabpage).
///   - Enters the buf-local :bcd dir, unless 'autochdir' is set.
///   - (Legacy: aucmd_prepbuf().)
/// - Passing neither: only CWD state is saved; flags must include `kCtxKeepDirs`.
///
/// Vim compat (see `cwd_win`): the caller's CWD is used, except when targeting a :bcd `buf`.
///
/// The switch itself never triggers autocommands; whether autocommands can fire _while_ switched
/// (until ctx_restore()) is the caller's choice via kCtxNoEvents.
///
/// @param wp     Target window, or NULL.
/// @param tp     Tabpage of `wp`, or NULL to not switch tabpage.
/// @param buf    Target buffer, or NULL.
/// @param flags  kCtx flags.
///
/// @return  false if switching failed (only possible for a window target).
bool ctx_switch(CtxSwitch *cs, win_T *wp, tabpage_T *tp, buf_T *buf, CtxSwitchFlags flags)
{
  // Exactly one target, or none with kCtxKeepDirs (which only saves the CWD state).
  assert(((wp == NULL) != (buf == NULL)) || (wp == NULL && (flags & kCtxKeepDirs)));
  assert(buf == NULL || tp == NULL);  // a buffer target never switches tabpage
  CLEAR_POINTER(cs);
  cs->cs_flags = flags;
  cs->cs_mode = buf != NULL ? kCtxSwitchBuf : wp != NULL ? kCtxSwitchWin : kCtxSwitchDirs;
  cs->cs_ctxwin_idx = -1;
  if (cs->cs_mode == kCtxSwitchDirs) {
    wp = curwin;  // No target: "switch" to curwin, i.e. stay put.
  }

  // Resolve the target window.  A buffer target prefers curwin, then a window already showing it in
  // current tabpage (minimizes side effects); else a ctx_win is prepared below (ctx_win_prep).
  if (buf != NULL) {
    if (buf == curbuf) {  // be quick when buf is curbuf
      wp = curwin;
    } else {
      FOR_ALL_WINDOWS_IN_TAB(wp2, curtab) {
        if (wp2->w_buffer == buf) {
          wp = wp2;
          break;
        }
      }
    }
  }

  if ((flags & kCtxValidate) && wp != NULL) {
    cs->cs_target_win = wp->handle;
    cs->cs_target_old_pos = wp->w_cursor;
  }
  ctx_dirs_save(cs, wp, tp == NULL ? curtab : tp, buf);

  // Save the current state.
  cs->cs_curwin = curwin->handle;
  cs->cs_curwin_xtab = !win_valid(curwin);
  cs->cs_prevwin = prevwin == NULL ? 0 : prevwin->handle;
  cs->cs_same_win = wp == curwin;
  if (bt_prompt(curbuf)) {
    cs->cs_prompt_insert = curbuf->b_prompt_insert;
  }
  if (!cs->cs_same_win) {
    // Disable Visual selection, because redrawing may fail.
    cs->cs_visual_active = Visual.active;
    Visual.active = false;
  }

  if (flags & kCtxNoEvents) {
    block_autocmds();
  }
  if (tp != NULL) {
    cs->cs_curtab = curtab;
    if (flags & kCtxNoDisplay) {
      cs->cs_nodisplay_tab = _ctx_nodisplay_tab;
      _ctx_nodisplay_depth++;
      if (tp != curtab) {
        ctx_switch_tabpage(tp);
        _ctx_nodisplay_tab = tp->handle;
      }
    } else if (tp != curtab) {
      goto_tabpage_tp(tp, false, false);
    }
  }

  if (buf != NULL) {
    if (wp == NULL) {
      // Hidden buffer (`buf` not visible in any window): prepare a temp window.
      // Window behavior (e.g., setting folds) may have unexpected results.
      wp = ctx_win_prep(cs, buf);
      // Leave the window we entered "from".
      leaving_window(curwin);
      // We will soon enter "buf" and may have to copy buffer options.
      buf_copy_options(buf, BCO_ENTER | BCO_NOHELP);
      prevwin = curwin;
    }
    assert(wp == curwin || win_valid(wp));  // curwin may be outside curtab.
  } else if (!win_valid(wp)) {
    return false;
  }
  curwin = wp;
  curbuf = curwin->w_buffer;
  cs->cs_new_curwin = curwin->handle;
  set_bufref(&cs->cs_new_curbuf, curbuf);
  if (buf != NULL && curbuf->b_localdir != NULL && !is_autochdir()) {  // 'acd' overrides :bcd.
    cwd_win = 0;
    update_cwd(kCdCauseOther);
  } else if (cwd_win == 0) {
    cwd_win = cs->cs_curwin;
  }

  if (cs->cs_mode == kCtxSwitchBuf && cs->cs_new_curwin != cs->cs_curwin) {
    _ctx_saved_curwin = _ctx_switch_depth == 0 ? cs->cs_curwin : _ctx_saved_curwin;
    _ctx_switch_depth++;
  }
  if (flags & kCtxValidate) {
    check_cursor(curwin);
  }
  return true;
}

/// Restores curwin/curbuf and prevwin. If the saved window no longer exists, enters `fallback`.
static void ctx_restore_curwin(CtxSwitch *cs, win_T *fallback)
{
  win_T *save_curwin = cs->cs_curwin_xtab ? handle_get_window(cs->cs_curwin)
                                          : win_find_by_handle(cs->cs_curwin);
  if (save_curwin == NULL) {
    save_curwin = fallback;  // Hmm, original window disappeared.
  }
  if (save_curwin != NULL) {
    curwin = save_curwin;
    curbuf = curwin->w_buffer;
  }
  prevwin = win_find_by_handle(cs->cs_prevwin);
}

/// Undoes ctx_switch(): restores the previous location (if possible) and the kept state.
///
/// No-op if `cs` was zero-initialized, even if ctx_switch() was not called on it:
///
///      CtxSwitch cs = { 0 };
///      if (some_condition) {
///        ctx_switch(&cs, NULL, NULL, buf, 0);
///      }
///      ...
///      ctx_restore(&cs);  // no-op if ctx_switch() was skipped.
///
/// Legacy: restore_win()/restore_win_noblock(), aucmd_restbuf(), win_execute_after().
void ctx_restore(CtxSwitch *cs)
{
  if (cs->cs_mode == kCtxSwitchNone) {
    return;  // zero-initialized: ctx_switch() was never called on `cs`.
  }

  if (cs->cs_mode == kCtxSwitchWin) {
    // Window target: restore tabpage and curwin.
    if (cs->cs_curtab != NULL) {
      if (cs->cs_flags & kCtxNoDisplay) {
        assert(_ctx_nodisplay_depth > 0);
        _ctx_nodisplay_depth--;
        if (curtab == cs->cs_curtab) {
          _ctx_nodisplay_tab = cs->cs_nodisplay_tab;
        } else if (valid_tabpage(cs->cs_curtab)) {
          // Don't change the curwin of a tabpage we temporarily visited.
          ctx_switch_tabpage(cs->cs_curtab);
          _ctx_nodisplay_tab = cs->cs_nodisplay_tab;
        } else if (_ctx_nodisplay_depth == 0) {
          _ctx_nodisplay_tab = 0;
        }
      } else if (curtab != cs->cs_curtab && valid_tabpage(cs->cs_curtab)) {
        goto_tabpage_tp(cs->cs_curtab, false, false);
      }
    }

    ctx_restore_curwin(cs, NULL);
  } else if (cs->cs_ctxwin_idx >= 0) {
    win_T *cwp = ctx_win_rest(cs);

    ctx_restore_curwin(cs, firstwin);
    if (curtab->tp_curwin == cwp) {
      curtab->tp_curwin = ctx_tab_curwin(curwin);
    }
    // May need to restore insert-mode for a prompt buffer.
    // Pairs with the leaving_window() in ctx_switch().
    entering_window(curwin);
    if (bt_prompt(curbuf)) {
      curbuf->b_prompt_insert = cs->cs_prompt_insert;
    }

    vars_clear(&cwp->w_vars->dv_hashtab);         // free all w: variables
    hash_init(&cwp->w_vars->dv_hashtab);          // re-use the hashtab

    // Buffer contents may have changed; cursor is checked below, AFTER restoring Visual state.
    if (curwin->w_topline > curbuf->b_ml.ml_line_count) {
      curwin->w_topline = curbuf->b_ml.ml_line_count;
      curwin->w_topfill = 0;
    }
  } else if (cs->cs_mode == kCtxSwitchBuf) {
    // Restore the buffer previously edited by curwin.
    if (curwin->handle == cs->cs_new_curwin
        && curbuf != cs->cs_new_curbuf.br_buf
        && bufref_valid(&cs->cs_new_curbuf)
        && cs->cs_new_curbuf.br_buf->b_ml.ml_mfp != NULL) {
      if (curwin->w_s == &curbuf->b_s) {
        curwin->w_s = &cs->cs_new_curbuf.br_buf->b_s;
      }
      curbuf->b_nwindows--;
      curbuf = cs->cs_new_curbuf.br_buf;
      curwin->w_buffer = curbuf;
      curbuf->b_nwindows++;
    }

    ctx_restore_curwin(cs, NULL);
  }  // Else: only save CWD state.

  if (!cs->cs_same_win) {
    Visual.active = cs->cs_visual_active;
  }
  if (cs->cs_mode == kCtxSwitchBuf) {
    check_cursor(curwin);  // just in case lines got deleted
    if (Visual.active) {
      check_pos(curbuf, &Visual.start);
    }
  }

  // Release what ctx_switch() engaged (any target kind).
  if (cs->cs_flags & kCtxNoEvents) {
    unblock_autocmds();
  }
  ctx_dirs_restore(cs);
  if (cs->cs_flags & kCtxValidate) {
    // Update the status line if the cursor moved in the target window.
    win_T *const wp = win_find_by_handle(cs->cs_target_win);
    if (wp != NULL && !equalpos(cs->cs_target_old_pos, wp->w_cursor)) {
      wp->w_redr_status = true;
    }
    // In case the code moved the cursor or changed the Visual area, check it is valid.
    check_cursor(curwin);
    if (Visual.active) {
      check_pos(curbuf, &Visual.start);
    }
  }
  if (cs->cs_mode == kCtxSwitchBuf && cs->cs_new_curwin != cs->cs_curwin) {
    assert(_ctx_switch_depth > 0);
    _ctx_switch_depth--;
    _ctx_saved_curwin = _ctx_switch_depth == 0 ? 0 : _ctx_saved_curwin;
  }
}
