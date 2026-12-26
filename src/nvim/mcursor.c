// Multicursor. Cursors are Context snapshots (mc_cursors) tracked by extmarks; user actions
// (CmdAtoms) are replayed at each cursor at the "clock edge" (the cascade). See dev_arch.txt.

#include <assert.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "klib/kvec.h"
#include "nvim/api/buffer.h"
#include "nvim/api/extmark.h"
#include "nvim/api/private/defs.h"
#include "nvim/api/private/helpers.h"
#include "nvim/api/vim.h"
#include "nvim/ascii_defs.h"
#include "nvim/autocmd.h"
#include "nvim/buffer.h"
#include "nvim/buffer_defs.h"
#include "nvim/charset.h"
#include "nvim/clipboard.h"
#include "nvim/context.h"
#include "nvim/cursor.h"
#include "nvim/decoration.h"
#include "nvim/drawscreen.h"
#include "nvim/errors.h"
#include "nvim/eval/typval_defs.h"
#include "nvim/eval/vars.h"
#include "nvim/ex_docmd.h"
#include "nvim/extmark.h"
#include "nvim/gettext_defs.h"
#include "nvim/globals.h"
#include "nvim/highlight_group.h"
#include "nvim/input.h"
#include "nvim/input_cmdatom.h"
#include "nvim/insert.h"
#include "nvim/insexpand.h"
#include "nvim/keycodes.h"
#include "nvim/log.h"
#include "nvim/lua/executor.h"
#include "nvim/macros_defs.h"
#include "nvim/mark.h"
#include "nvim/marktree.h"
#include "nvim/mbyte.h"
#include "nvim/mcursor.h"
#include "nvim/memline.h"
#include "nvim/memory.h"
#include "nvim/message.h"
#include "nvim/move.h"
#include "nvim/normal.h"
#include "nvim/ops.h"
#include "nvim/option.h"
#include "nvim/option_vars.h"
#include "nvim/os/input.h"
#include "nvim/os/time.h"
#include "nvim/plines.h"
#include "nvim/popupmenu.h"
#include "nvim/pos_defs.h"
#include "nvim/register.h"
#include "nvim/register_defs.h"
#include "nvim/search.h"
#include "nvim/shada.h"
#include "nvim/state.h"
#include "nvim/state_defs.h"
#include "nvim/strings.h"
#include "nvim/types_defs.h"
#include "nvim/ui.h"
#include "nvim/undo.h"
#include "nvim/vim_defs.h"

/// Primary-cursor state saved across a replay sandbox.
typedef struct {
  Context primary;        ///< Editor state, registers.
  uint32_t cursor_mark;   ///< Extmark tracking `primary.pos` across replay edits.
  uint32_t topline_mark;  ///< Extmark tracking `view.vs_topline` across replay edits.
  viewstate_T view;
  // Replay isolation: the primary's in-flight input machinery.
  save_state_T sst;       ///< mode, typeahead, reg_executing, …
  RedoState redo;
  VisualState visual;     ///< The active selection (globals.h:Visual), not the '<,'> region.
} McSandbox;

/// Primary cursor's insert-session, saved across nested edit() sessions during insert-cascade.
typedef struct {
  InsState ins;
  varnumber_T last_changedtick;
  varnumber_T last_changedtick_i;
} McInsSaved;

/// Per-cursor insert preview.
typedef struct {
  uint32_t region;  ///< Preview text (`mc_session_ns`), like the primary's `region`.
  uint32_t cursor;  ///< Cursor-mark (`mc_ns`) of this preview.
  uint32_t residual;  ///< Residual text kept from earlier restarts (0: none).
} McInsPreview;

#include "mcursor.c.generated.h"

/// Insert-cascade state.
///
/// PREVIEW/COMMIT model: the entry command ("A"/"cw") replays at each cursor on insert enter;
/// while the user types, the primary's inserted text (`region` extmark) previews as literal text
/// at each cursor; at session-end the previews are deleted and typed keys (batch) replay at each
/// cursor (the COMMIT: abbreviations, 'textwidth', … re-execute per cursor).
///
/// RESIDUAL text: preview text that persists, i.e. no replay replaces it (opaque edit, deleted cursor).
///
/// XXX: Why text preview instead of LHS-replay? Two things cannot LHS-replay:
/// 1. ins-completion
/// 2. pending keys are not an append-only stream (compl/abbrevs rewrite them mid-session)
///
/// The boundary:
/// - literal text is previewed
/// - non-literal keys (mc_ins_keys_nonliteral) have per-cursor effects, so flush (early commit).
/// - non-captured cursor-moves flush (start_arrow() appends <Esc>), then the cascade re-anchors.
/// - opaque edits: the preview text persists (see mc_ins_cascade_restart).
static struct {
  CmdOrigin origin;  ///< State at session start: the session's atoms diff against it.
  kvec_t(McInsPreview) previews;  ///< Per-cursor previews.
  bool active;      ///< Current insert-session is cascading.
  bool first;       ///< Entry-command not yet cascaded (no span pushed yet).
  bool restart;     ///< Restart the capture when completion ends.
  uint64_t frame;   ///< Root frame that started the insert-session.
  size_t done_len;  ///< Bytes of the capture already consumed by replayed spans; tail is pending.
  uint32_t region;  ///< Primary cursor's inserted text.
  uint32_t residual;  ///< Primary's residual text kept from earlier restarts (0: none).
  const char *vsel;  ///< Supplants the capture's "1v" (see `InsSession.vsel`).
} mc_ins_span;

/// Editor state when the mc session started, which every cursor replays against.
static struct {
  Timestamp time;  ///< When the session started (nanoseconds).
  Context ctx;     ///< Registers. Perf: per-cursor registers are "sparse".
} mc_start = { .ctx = CONTEXT_INIT };

/// Registers that can carry per-cursor values (skips the read-only/special ones).
static const char MC_REGS[] = "abcdefghijklmnopqrstuvwxyz0123456789\"-";

/// Buffer holding the fake Visual selections (0: none).
static handle_T mc_vsel_buf;
/// Primary cursor's current insert span deleted a line break (BS/CTRL-U at col 0).
static bool mc_ins_joined;
/// The mcursors, in creation order. Each is a Context snapshot: an extmark-tracked position
/// plus editor state (registers) scoped to that cursor.
static ContextVec mc_cursors = KV_INITIAL_VALUE;

void mc_init(void)
{
  mc_ns();  // Eagerly create the namespace so mc_on_extmark_set() can assume it exists.
}

/// Namespace for tracking multicursor positions.
static uint32_t mc_ns(void)
{
  static uint32_t ns = 0;
  if (ns == 0) {
    ns = (uint32_t)nvim_create_namespace(STATIC_CSTR_AS_STRING("nvim.multicursor"));
  }
  return ns;
}

/// Namespace for the selection-end cursors. While they exist they are the display positions;
/// "nvim.multicursor" holds the selection anchors.
static uint32_t mc_vcur_ns(void)
{
  static uint32_t ns = 0;
  if (ns == 0) {
    ns = (uint32_t)nvim_create_namespace(STATIC_CSTR_AS_STRING("nvim.multicursor.cursor"));
  }
  return ns;
}

/// Namespace for the fake Visual selections.
static uint32_t mc_vsel_ns(void)
{
  static uint32_t ns = 0;
  if (ns == 0) {
    ns = (uint32_t)nvim_create_namespace(STATIC_CSTR_AS_STRING("nvim.multicursor.visual"));
  }
  return ns;
}

/// Namespace for the previous session's cursor positions, snapshotted on clear ("gQ" restores).
/// Mark id 1 is the primary-cursor position.
static uint32_t mc_last_ns(void)
{
  static uint32_t ns = 0;
  if (ns == 0) {
    ns = (uint32_t)nvim_create_namespace(STATIC_CSTR_AS_STRING("nvim.multicursor.last"));
  }
  return ns;
}

/// Namespace for session-internal marks (live text regions, transient primary-cursor tracker).
static uint32_t mc_session_ns(void)
{
  static uint32_t ns = 0;
  if (ns == 0) {
    ns = (uint32_t)nvim_create_namespace(STATIC_CSTR_AS_STRING("nvim.multicursor._session"));
  }
  return ns;
}

/// Number of mcursors, excluding the primary cursor. 0: no multicursor session.
size_t mc_count(void)
{
  return kv_size(mc_cursors);
}

/// Formats the multicursor 'showcmd' indicator ("=3× ") into `buf`.
///
/// @return  Length in bytes; 0 (buf="") if there are no cursors.
size_t mc_showcmd(char *buf, size_t size)
{
  if (kv_size(mc_cursors) == 0) {
    buf[0] = NUL;
    return 0;
  }
  return (size_t)snprintf(buf, size, "%s%zu× ", mc_following() ? "=" : "", kv_size(mc_cursors));
}

/// True during a replay (v:cascading): re-executing keys internally, not new user input.
bool mc_replaying(void)
{
  return get_vim_var_tv(VV_CASCADING)->vval.v_bool == kBoolVarTrue;
}

/// Creates or updates the (ui_watched) extmark tracking a multicursor position.
/// Decor handled by mcursor.lua. TODO(justinmk): #41576
static void mc_mark_upd(buf_T *buf, uint32_t *mark, pos_T pos)
{
  extmark_set_pos(buf, mc_ns(), mark, pos, true, false, true);
}

/// Session-internal variant of mc_mark_upd(): tracks a transient, undecorated position (primary
/// cursor/topline across a cascade, the preview-apply cursor).
static void mc_track_upd(buf_T *buf, uint32_t *mark, pos_T pos)
{
  extmark_set_pos(buf, mc_session_ns(), mark, pos, true, true, false);
}

/// Enters a replay sandbox, so keys fed (cascaded) per-cursor do not modify pending typeahead nor
/// the primary-cursor state.
///
/// @param save_regs  Registers too. Perf: skipped for pure motions.
static void mc_sandbox_enter(McSandbox *sb, bool save_regs)
{
  assert(!mc_replaying());
  set_vim_var_bool(VV_CASCADING, kBoolVarTrue);  // Capture hooks ignore keys fed in the sandbox.
  sb->primary = (Context)CONTEXT_INIT;
  // Change/Visual marks and counts belong to the primary cursor's (already executed) operation.
  // (jumplist/changelist are owned by the primary.)
  ctx_save(&sb->primary,
           kCtxCursor | kCtxVisual | kCtxMarks | kCtxCount | (save_regs ? kCtxRegs : 0));
  sb->cursor_mark = 0;
  mc_track_upd(curbuf, &sb->cursor_mark, sb->primary.pos);
  save_viewstate(curwin, &sb->view);
  sb->topline_mark = 0;
  mc_track_upd(curbuf, &sb->topline_mark, (pos_T){ .lnum = sb->view.vs_topline });
  sb->visual = Visual;
  save_current_state(&sb->sst);  // hint: see call_user_func()
  save_search_patterns();
  save_redobuff(&sb->redo);
}

/// @see mc_sandbox_enter
static void mc_sandbox_leave(McSandbox *sb)
{
  if (sb->primary.regs.data != NULL) {
    ctx_load(&sb->primary, kCtxRegs, 0);
  }
  ctx_load(&sb->primary, kCtxCount, 0);
  restore_redobuff(&sb->redo);
  restore_search_patterns();
  // Visual first: restore_current_state() updates the cursor shape, and check_cursor() below keeps
  // a blockwise 'virtualedit' selection's coladd.
  Visual = sb->visual;
  restore_current_state(&sb->sst);
  buf_T *buf = handle_get_buffer(sb->primary.buf);
  pos_T topline = { 0 };
  bool topline_valid = false;
  if (buf != NULL) {
    // Shifted by replay edits; an unshifted position keeps its coladd.
    extmark_get_pos(buf, mc_session_ns(), sb->cursor_mark, &sb->primary.pos);
    extmark_del_id(buf, mc_session_ns(), sb->cursor_mark);
    topline_valid = extmark_get_pos(buf, mc_session_ns(), sb->topline_mark, &topline);
    extmark_del_id(buf, mc_session_ns(), sb->topline_mark);
  }
  if (buf == curbuf) {
    restore_viewstate(curwin, &sb->view);  // Before ctx_load, which decides curswant.
    ctx_load(&sb->primary, kCtxCursor | kCtxVisual | kCtxMarks, 0);
    check_cursor(curwin);
    if (topline_valid) {
      set_topline(curwin, MIN(topline.lnum, curbuf->b_ml.ml_line_count));
      // Scroll (minimally) if an edit moved the primary cursor off-view.
      update_topline(curwin);
    }
  }
  ctx_free(&sb->primary);
  set_vim_var_bool(VV_CASCADING, kBoolVarFalse);
}

/// Loads cursor `ctx` to replay (or dry-run) `atom` there. Drops a cursor that cannot replay (e.g.
/// "gv" without a Visual area).
///
/// @param overlap  Primary-overlapping cursor-mark. 0: none.
/// @return  Flags of the loaded state, for ctx_save() after the replay. 0: cursor does not replay.
static CtxStateFlags mc_ctx_load(Context *ctx, const CmdAtom *atom, uint32_t overlap)
{
  if (!mc_cur_resolve(ctx->buf, ctx->mark, &ctx->pos)  // Skip if other-buffer, or mark disappeared.
      || (overlap != 0 && ctx->mark == overlap)) {  // Skip primary-overlapping cursor.
    return 0;
  }
  if (ctx->visual.vi_start.lnum == 0 && !atom->remap  // Not a mapping LHS ("gvs").
      && strncmp(skipdigits(atom->keys), "gv", 2) == 0) {  // "[count]gv"
    // Cascading "gv", but no Visual-reselect is defined for this cursor, so drop it.
    extmark_del_id(curbuf, mc_ns(), ctx->mark);  // Swept by mc_cleanup().
    return 0;
  }

  // Perf: motions never set cursor-local marks; skip save/restore.
  // Except motions (`.) that read them, and LHS-replay.
  const int mark_cmd = atom->spec.cmd == 'g' ? atom->spec.cmd2 : atom->spec.cmd;  // g`. like `.
  const bool swap_marks = atom->type != kAMotion || atom->remap || mark_cmd == '\''
                          || mark_cmd == '`';
  const CtxStateFlags flags = swap_marks ? kCtxVisual | kCtxMarks | kCtxCursor : kCtxCursor;
  ctx_load(ctx, flags, 0);

  // Edits by other cursors may have invalidated this cursor's position.
  if (atom->type == kAInsertSpan) {
    // The anchor may be one past EOL (the insertion point); edit() accepts that.
    // Not check_cursor(): would clamp onto last char (a previous span may have set MODE_NORMAL).
    check_pos(curbuf, &curwin->w_cursor);
  } else {
    check_cursor(curwin);
  }

  // The active selection is global (ctx_load() does not swap it per cursor).
  if (atom->type == kAVisualSpan) {
    Visual.active = false;  // A leading "v" would toggle it OFF.
    Visual.select = false;
  }

  if (atom->type == kAInsertSpan) {
    // exec_normal() clamps a past-EOL cursor via check_cursor() unless Insert-mode; a previous span
    // replay may have left MODE_NORMAL, making later cursors insert one char left of their anchor.
    State = MODE_INSERT;
  }
  return flags;
}

/// Cascade step: replays an atom at `cursoridx` and updates Context.
///
/// @param overlap  Primary-overlapping cursor-mark. 0: none.
static void mc_execute(size_t cursoridx, size_t atomidx, uint32_t overlap)
{
  Context ctx = kv_A(mc_cursors, cursoridx);
  CmdAtom atom = kv_A(g_atoms, atomidx);
  const CtxStateFlags loaded = mc_ctx_load(&ctx, &atom, overlap);
  if (loaded == 0) {
    return;
  }

  // Perf: skip per-cursor registers-swap for motions, so "l" in follow-mode is fast.
  const bool swap_regs = atom.type != kAMotion;
  Timestamp regs_ts = 0;
  if (swap_regs) {
    if (reg_max_ts(false) >= mc_start.time) {
      // Registers written globally are the previous cursor's; reset to baseline.
      ctx_load(&mc_start.ctx, kCtxRegs, 0);
    }
    if (ctx.regs.data != NULL) {
      ctx_load(&ctx, kCtxRegs, kCtxMergeReg);  // This cursor's own writes; merge w/ baseline.
    }
    regs_ts = reg_max_ts(false);
  }

  // Replay the atom using wholesome, tasty feedkeys. Usually noremap ("nix"), but `atom.remap=true`
  // means we must replay LHS (re-run the mapping at cursor, e.g. vim-surround "ds'").
  const uint64_t beeps = did_beep;
  const varnumber_T tick = buf_get_changedtick(curbuf);
  nvim_feedkeys(cstr_as_string(atom.keys), cstr_as_string(atom.remap ? "ix" : "nix"), false);

  if (atom.type == kAInsertSpan && mc_ins_span.first && did_beep != beeps
      && buf_get_changedtick(curbuf) == tick) {
    // XXX: Insert-entering cmd failed ("ct;" did not match ";"). Drop the cursor. #41960
    extmark_del_id(curbuf, mc_ns(), ctx.mark);
    return;
  }

  // emsg() may flush the remaining keys, eating a terminating (Visual) ESC/op; don't "leak" Visual.
  if (Visual.active) {
    if (atom.type == kAVisualSpan) {
      // Persist this cursor's selection. The next span reselects it with "gv".
      curbuf->b_visual = visualinfo();
      curbuf->b_visual_mode_eval = Visual.mode;
    }
    Visual.active = false;
    Visual.select = false;
  }

  const bool wrote_regs = swap_regs && reg_max_ts(false) != regs_ts;

  if (cursoridx >= kv_size(mc_cursors)) {
    // Cursors were removed during replay (e.g. gQ via autocmd); already freed.
    return;
  }
  if (!extmark_get_pos(curbuf, mc_ns(), ctx.mark, &ctx.pos)) {
    // Extmark was deleted during replay; mc_cleanup() will sweep the cursor state.
    return;
  }

  if (wrote_regs) {
    // Re-encode this cursor's registers, as a delta vs mc_start.ctx (for performance).
    api_free_string(ctx.regs);
    ctx.regs = shada_encode_regs(false, mc_start.time);
  }
  ctx_save(&ctx, loaded);

  if (atom.type == kAInsertSpan && curbuf->b_last_insert.mark.lnum > 0) {
    // Anchor at the insertion point ('^ mark): this is where the primary cursor, still in Insert
    // mode, displays its cursor, and where the next span continues inserting.
    ctx.pos = curbuf->b_last_insert.mark;
  }
  // The extmark's decor redraws both the old and the new line (extmark_set()).
  mc_mark_upd(curbuf, &ctx.mark, ctx.pos);
  kv_A(mc_cursors, cursoridx) = ctx;  // Update the cursor info.
}

/// Runs the cascade: replays queued atoms (g_atoms) at every cursor, as one batch.
static void mc_cascade(void)
{
  assert(kv_size(g_atoms) >= 1);
  const CmdOrigin *origin = &kv_A(g_atoms, 0).origin;
  assert(kv_size(mc_cursors) > 0);
  assert(!mc_replaying());

  // Consume a pending interrupt: CTRL-C already did its job, it should not also abort the replays.
  // Note: a new CTRL-C still aborts the cascade; consume BEFORE the dedupe below.
  got_int = false;

  // Merge overlapping cursors before replaying an edit. Not for pure-motion cascades ("q=" follow):
  // an overlap with the primary is transient, that cursor is about to make the same move.
  bool edits = false;
  for (size_t i = 0; i < kv_size(g_atoms); i++) {
    edits |= kv_A(g_atoms, i).type != kAMotion;
  }
  if (edits) {
    mc_cleanup(true, NULL, 0);
    if (kv_size(mc_cursors) == 0) {
      atoms_free(&g_atoms);
      return;
    }
  }

  // Primary-overlapping cursor (if any). Replay is skipped.
  const uint32_t overlap = mc_cur_resolve(origin->buf.br_fnum, origin->mcursor, NULL)
                           ? origin->mcursor : 0;
  if (overlap != 0) {  // Sync to primary, edit may have displaced it. #42081
    uint32_t mark = overlap;
    mc_mark_upd(curbuf, &mark, curwin->w_cursor);
  }

  McSandbox sb;
  mc_sandbox_enter(&sb, edits);

  // Replay each atom at each cursor (a composite queues its subatoms, e.g. mapping "xx").
  for (size_t ai = 0; ai < kv_size(g_atoms); ai++) {
    CmdAtom *atom = &kv_A(g_atoms, ai);
    if (atom->origin.buf.br_buf != NULL
        && (!bufref_valid(&atom->origin.buf) || atom->origin.buf.br_buf != curbuf)) {
      // Cascade only in the atom's origin buffer (a mapping may switch buffers).
      // Assume current-buffer if `atom.origin` is missing.
      continue;
    }
    for (size_t ci = 0; ci < kv_size(mc_cursors); ci++) {
      // Replays consume `typebuf` only, so check for CTRL-C in OS/RPC input here.
      line_breakcheck();
      if (got_int) {
        // Interrupted (CTRL-C), abort the cascade. Keep the partial edit; a "u" will undo it.
        goto done;
      }
      mc_execute(ci, ai, overlap);
    }
  }
done:
  atoms_free(&g_atoms);
  const handle_T bufnr = sb.primary.buf;  // mc_sandbox_leave() frees `sb.primary`.
  mc_sandbox_leave(&sb);

  mc_cleanup(true, &curwin->w_cursor, overlap);
  if (handle_get_buffer(bufnr) == curbuf && !curbuf->b_u_synced
      && curbuf->b_u_newhead != NULL) {
    // Store the primary's post-cascade position in the still-open undo block; redo restores it.
    curbuf->b_u_newhead->uh_cursor_after = curwin->w_cursor;
  }
}

/// The clock edge: cascades the current composite, and queued atoms (g_atoms), at every cursor.
/// Called at the completion of a toplevel, typed command.
///
/// @param map_edit  The composite edited the buffer (or insert-cascaded).
/// @param map_moved  The composite moved the cursor.
/// @param follow  Follow-mode ("q=") when the queued motions ran.
void mc_clock_edge(bool map_edit, bool map_moved, bool follow)
{
  if ((map_edit || (follow && map_moved && !Visual.active))
      && !atom_composite_queued() && kv_size(g_atoms) == 0
      && atom_composite_active() && mc_buf_has_cursors(curbuf)) {
    // XXX: Fallback to LHS-replay if the mapping edited the buffer or moved the cursor (in
    // follow-mode) via :norm/Lua/… (thus no atom was captured/queued).
    atom_lhs_replay_queue();
  }
  if (mc_buf_has_cursors(curbuf) && kv_size(g_atoms) > 0) {
    bool has_edit = map_edit;
    for (size_t i = 0; !has_edit && i < kv_size(g_atoms); i++) {
      has_edit = kv_A(g_atoms, i).type != kAMotion;
    }
    if (has_edit || follow
        // Cascade if a mapping left a selection open ("nn x w<Cmd>norm! viw<CR>").
        || Visual.active) {
      mc_cascade();
    } else {
      // A pure-motion mapping without "q=" follow-motion: do not cascade
      // (the atoms are still emitted as one composite CmdAtom).
      atoms_free(&g_atoms);
    }
  }
}

/// Prunes dead cursors, ends empty sessions, restores marks. Optionally dedupes.
///
/// @param dedupe  Also removes overlapping cursors at cascade boundaries.
/// @param primary  Primary cursor pos, for `dedupe`. NULL: dedupe cursors only among themselves.
/// @param keep_mark  Primary-overlapping cursor-mark. 0: none.
static void mc_cleanup(bool dedupe, const pos_T *primary, uint32_t keep_mark)
{
  const bool had_cursors = kv_size(mc_cursors) > 0;
  size_t n = 0;
  for (size_t i = 0; i < kv_size(mc_cursors); i++) {
    Context *ctx = &kv_A(mc_cursors, i);
    buf_T *buf = handle_get_buffer(ctx->buf);
    if (buf == NULL
        || (ctx->mark != 0 && !extmark_get_pos(buf, mc_ns(), ctx->mark, &ctx->pos))) {
      // Buffer was freed, or the cursor's extmark was deleted.
      ctx_free(ctx);
      continue;
    }
    // Deduplicate/merge: cursor is a duplicate if it coincides with the primary (which always
    // wins), or another cursor's mark is first at its position (first wins).
    const bool dup = dedupe && ctx->mark != 0
                     && ((curwin != NULL && buf == curbuf
                          && primary != NULL && equalpos(ctx->pos, *primary)
                          && ctx->mark != keep_mark)
                         || mc_mark_at(buf, ctx->pos, 0) != ctx->mark);
    if (dup) {
      extmark_del_id(buf, mc_ns(), ctx->mark);
      ctx_free(ctx);
    } else {
      kv_A(mc_cursors, n) = *ctx;
      n++;
    }
  }
  kv_size(mc_cursors) = n;
  if (n == 0 && had_cursors) {
    ctx_free(&mc_start.ctx);
    mc_start.time = 0;
    mc_lua_enable(false);
  }
}

/// Called when insert-mode backspacing deletes a linebreak.
void mc_ins_join(void)
{
  if (!mc_replaying()) {
    mc_ins_joined = true;
  }
}

/// Decides if a replay may delete a linebreak: only if the primary's own span did. A replayed
/// BS/CTRL-U reaching col 0 where the primary's had more to delete must not join, it could collapse
/// other cursors' lines into one.
bool mc_ins_replay_can_join(void)
{
  return !mc_replaying() || mc_ins_joined;
}

/// Starts an insert-cascade. Call before entering insert mode from a normal-mode command.
///
/// @param cascade  The session qualifies for insert-cascading.
/// @param origin   State at session start.
/// @param vsel     See `InsSession.vsel`. Borrowed.
void mc_ins_cascade_start(bool cascade, CmdOrigin origin, uint64_t root_frame, const char *vsel)
{
  if (mc_replaying()) {
    // Nested replay session: don't clobber the primary session's state.
    return;
  }
  mc_ins_span.vsel = vsel;
  mc_ins_joined = false;
  mc_ins_span.active = cascade && mc_buf_has_cursors(curbuf);
  mc_ins_span.first = true;
  mc_ins_span.restart = false;
  mc_ins_span.frame = root_frame;
  mc_ins_span.done_len = 0;
  mc_ins_span.origin = origin;
  mc_ins_span.region = 0;
  mc_ins_previews_clear();

  if (mc_ins_span.active) {
    // Cover the line-range of all cursors with one undo-entry. #41822
    // If the insert-session changes nothing, mc_ins_commit() drops it. #41883
    //
    // Undo entries apply in reverse save-order, so this (first) entry "wins", even though
    // per-cursor newline-shifting edits may record conflicting undo entries. Same approach is used
    // by Vim for linewise-op/range-command (see u_save in op_shift, ex_sort, …).
    linenr_T lo = curwin->w_cursor.lnum;
    linenr_T hi = curwin->w_cursor.lnum;
    for (size_t i = 0; i < kv_size(mc_cursors); i++) {
      pos_T pos;
      const Context *ctx = &kv_A(mc_cursors, i);
      if (mc_cur_resolve(ctx->buf, ctx->mark, &pos)) {
        lo = MIN(lo, pos.lnum);
        hi = MAX(hi, pos.lnum);
      }
    }
    (void)u_save(lo - 1, hi + 1);  // Ignore FAIL result: only relevant if undo is unavailable.
  }
}

/// Saves the primary's insert-session state: each span replay runs a nested edit().
static McInsSaved mc_ins_save_state(void)
{
  McInsSaved saved;
  saved.ins = Ins;
  // The span replay starts clean, like a new session.
  Ins.did_ai = false;
  Ins.ai_col = 0;
  Ins.end_comment_pending = NUL;
  Ins.did_si = false;
  Ins.can_si = false;
  Ins.can_si_back = false;
  // The nested sessions advance these even with autocmds blocked; unrestored, the primary
  // session's pending TextChanged(I) would be swallowed (no tick delta left).
  saved.last_changedtick = curbuf->b_last_changedtick;
  saved.last_changedtick_i = curbuf->b_last_changedtick_i;
  return saved;
}

static void mc_ins_restore_state(const McInsSaved *saved)
{
  Ins = saved->ins;
  curbuf->b_last_changedtick = saved->last_changedtick;
  curbuf->b_last_changedtick_i = saved->last_changedtick_i;
}

/// Pushes one span and immediately cascades it, plus any pending mapping atoms.
/// Takes ownership of `keys` and `text`.
static void mc_ins_span_push(char *keys, char *text)
{
  // If all cursors disappear mid-session (e.g. dedupe), emit but don't cascade.
  bool cascade = mc_buf_has_cursors(curbuf);
  atom_push_raw(cascade, &(CmdAtom){
    .type = kAInsertSpan,
    .keys = keys,
    .text = text,
    .origin = mc_ins_span.origin,
  });
  if (cascade) {
    McInsSaved saved = mc_ins_save_state();
    block_autocmds();  // The span replay would fire InsertEnter/InsertLeave on every key.
    mc_cascade();  // Still `first` during the entry span.
    unblock_autocmds();
    mc_ins_restore_state(&saved);
    mc_ins_joined = false;  // The next span decides whether its replays may join.
  }
  mc_ins_span.first = false;
}

/// Deletes a session mark if it was set, and resets its id.
static void mc_session_mark_del(uint32_t *mark)
{
  if (*mark != 0) {
    extmark_del_id(curbuf, mc_session_ns(), *mark);
    *mark = 0;
  }
}

static void mc_ins_previews_clear(void)
{
  while (kv_size(mc_ins_span.previews) > 0) {
    McInsPreview p = kv_pop(mc_ins_span.previews);
    extmark_del_id(curbuf, mc_session_ns(), p.region);
    mc_session_mark_del(&p.residual);
  }
  mc_session_mark_del(&mc_ins_span.residual);
}

/// Resolves the tracked position of the cursor identified by `mark`.
///
/// @return  false if `buf` is another buffer, or `mark` disappeared.
static bool mc_cur_resolve(handle_T buf, uint32_t mark, pos_T *pos)
{
  return handle_get_buffer(buf) == curbuf && mark != 0
         && extmark_get_pos(curbuf, mc_ns(), mark, pos);
}

/// Places a paired session mark at `pos` (left-gravity anchor .. right-gravity end): text
/// inserted at `pos` lands inside the pair.
static void mc_region_mark_set(uint32_t *mark, pos_T pos)
{
  // no_undo: an undo-recorded extmark op mid-session breaks stop_arrow().
  extmark_set(curbuf, mc_session_ns(), mark, (int)pos.lnum - 1, pos.col,
              (int)pos.lnum - 1, pos.col, (DecorInline)DECOR_INLINE_INIT, 0,
              false, true, true, false, NULL);
}

/// (Re)places the primary text-region mark at the cursor, and a preview region at each cursor. The
/// preview text lands in the region, exactly like the primary's `region` mark.
static void mc_ins_preview_rebase(void)
{
  mc_region_mark_set(&mc_ins_span.region, curwin->w_cursor);
  // Residual marks survive the rebase: later opaque edits may still change that text.
  size_t nold = kv_size(mc_ins_span.previews);
  uint32_t *old_cursor = xmalloc(nold * sizeof(uint32_t));
  uint32_t *old_residual = xmalloc(nold * sizeof(uint32_t));
  for (size_t i = 0; i < nold; i++) {
    McInsPreview p = kv_A(mc_ins_span.previews, i);
    extmark_del_id(curbuf, mc_session_ns(), p.region);
    old_cursor[i] = p.cursor;
    old_residual[i] = p.residual;
  }
  kv_size(mc_ins_span.previews) = 0;
  for (size_t i = 0; i < kv_size(mc_cursors); i++) {
    Context *ctx = &kv_A(mc_cursors, i);
    pos_T pos = { 0 };
    uint32_t mark = 0;
    if (mc_cur_resolve(ctx->buf, ctx->mark, &pos) && ctx->mark != mc_ins_span.origin.mcursor) {
      mc_region_mark_set(&mark, pos);
      uint32_t residual = 0;
      for (size_t j = 0; j < nold; j++) {
        if (old_cursor[j] == ctx->mark) {
          residual = old_residual[j];
          old_residual[j] = 0;
          break;
        }
      }
      kv_push(mc_ins_span.previews, ((McInsPreview){ .region = mark, .cursor = ctx->mark,
                                                     .residual = residual }));
    }
  }
  for (size_t j = 0; j < nold; j++) {
    mc_session_mark_del(&old_residual[j]);  // Cursor is gone.
  }
  xfree(old_cursor);
  xfree(old_residual);
}

/// Resolves a session extmark to its buffer range. Returns false if the mark disappeared (deleted
/// mid-session by a script?).
static bool mc_region_mark_range(uint32_t mark, pos_T *start, pos_T *end)
{
  MTPair p = extmark_from_id(curbuf, mc_session_ns(), mark);
  if (p.start.id == 0) {
    return false;
  }
  *start = (pos_T){ .lnum = p.start.pos.row + 1, .col = p.start.pos.col };
  *end = (pos_T){ .lnum = p.end_pos.row + 1, .col = p.end_pos.col };
  return true;
}

/// Range of preview `p`. False if its cursor/region disappeared (deleted mid-session by a script?),
/// its text persists (a half-baked edit, requested by #42502).
static bool mc_ins_preview_range(McInsPreview p, pos_T *start, pos_T *end)
{
  return extmark_get_pos(curbuf, mc_ns(), p.cursor, NULL)
         && mc_region_mark_range(p.region, start, end);
}

/// Range of the first preview (all have the same text/dimensions), or false if none.
static bool mc_ins_preview_first(pos_T *start, pos_T *end)
{
  for (size_t i = 0; i < kv_size(mc_ins_span.previews); i++) {
    if (mc_ins_preview_range(kv_A(mc_ins_span.previews, i), start, end)) {
      return true;
    }
  }
  return false;
}

/// Replaces buffer text (end-exclusive) with `text` (multiline), preserving marks and undo.
static void mc_ins_preview_replace(pos_T start, pos_T end, const String *text)
{
  Arena arena = ARENA_EMPTY;
  Error err = ERROR_INIT;
  // Empty text (a delete) has NULL data; an empty String deletes the range.
  nvim_buf_set_text(LUA_INTERNAL_CALL, 0, start.lnum - 1, start.col,
                    end.lnum - 1, end.col, STRING_OBJ(*text), &arena, &err);
  if (ERROR_SET(&err)) {
    DLOG("preview replace failed: %s", err.msg);
    api_clear_error(&err);
  }
  arena_mem_free(arena_finish(&arena));
}

/// Sets the preview at every cursor, replacing the previous one. No-op if unchanged.
static void mc_ins_preview_set(const String *new)
{
  pos_T fs, fe;
  if (!mc_ins_preview_first(&fs, &fe)) {
    return;
  }
  String cur = ml_region_text(curbuf, fs, fe);
  // Preview-text unchanged?
  const bool same = cur.size == new->size
                    && (cur.size == 0 || memcmp(cur.data, new->data, cur.size) == 0);
  api_free_string(cur);
  if (same) {
    return;
  }

  // The primary's own insert session must not notice the preview edits.
  McInsSaved saved = mc_ins_save_state();
  // Track the primary cursor across the preview edits.
  uint32_t primary = 0;
  mc_track_upd(curbuf, &primary, curwin->w_cursor);
  const int save_cmod_flags = cmdmod.cmod_flags;
  cmdmod.cmod_flags |= CMOD_KEEPJUMPS;  // Not a change of the user: keeps '. and the changelist.
  set_vim_var_bool(VV_CASCADING, kBoolVarTrue);  // Listeners (on_bytes, …) see cascade edits.
  for (size_t i = 0; i < kv_size(mc_ins_span.previews); i++) {
    pos_T rs, re;
    // Re-resolve each region, previous loop iterations may have shifted it.
    if (!mc_ins_preview_range(kv_A(mc_ins_span.previews, i), &rs, &re)) {
      continue;
    }
    // Cursor display mark (right-gravity) is pushed by the replacement to the new preview end.
    mc_ins_preview_replace(rs, re, new);
  }
  set_vim_var_bool(VV_CASCADING, kBoolVarFalse);
  cmdmod.cmod_flags = save_cmod_flags;
  pos_T pos = curwin->w_cursor;
  if (extmark_get_pos(curbuf, mc_session_ns(), primary, &pos)) {
    curwin->w_cursor = pos;
  }
  extmark_del_id(curbuf, mc_session_ns(), primary);
  mc_ins_restore_state(&saved);
}

/// True if `keys` has a non-literal key (kKeyInsFlush): a literal preview cannot represent it.
static bool mc_ins_keys_nonliteral(const char *keys, size_t len)
{
  for (size_t i = 0; i < len; i++) {
    int key = (uint8_t)keys[i];
    if (key == K_SPECIAL && i + 2 < len) {
      key = TO_SPECIAL((uint8_t)keys[i + 1], (uint8_t)keys[i + 2]);
      i += 2;
    }
    if ((atom_key_class(key, NUL, NUL) & kKeyInsFlush) != 0) {
      return true;
    }
  }
  return false;
}

/// Places a paired session mark over [start, end), with the same gravity as mc_region_mark_set().
static void mc_region_mark_set_range(uint32_t *mark, pos_T start, pos_T end)
{
  extmark_set(curbuf, mc_session_ns(), mark, (int)start.lnum - 1, start.col,
              (int)end.lnum - 1, end.col, (DecorInline)DECOR_INLINE_INIT, 0,
              false, true, true, false, NULL);
}

/// Range of `region`, extended with `residual` if the two touch or overlap.
static bool mc_ins_owned_range(uint32_t residual, uint32_t region, pos_T *start, pos_T *end)
{
  if (!mc_region_mark_range(region, start, end)) {
    return false;
  }
  pos_T gs, ge;
  if (residual != 0 && mc_region_mark_range(residual, &gs, &ge)
      && ltoreq(gs, *end) && ltoreq(*start, ge)) {
    *start = lt(gs, *start) ? gs : *start;
    *end = lt(*end, ge) ? ge : *end;
  }
  return true;
}

/// Capture restarted mid insert-session, after a non-captured cursor-move (stop_arrow(): mouse,
/// <PageUp>, …) or opaque change. The previews take the primary's text and cursor-placement
/// (a snippet placeholder, before an autopaired ")"), and that text persists: only keys typed after
/// the restart replay at commit. Rebase and continue the insert-cascade.
void mc_ins_cascade_restart(void)
{
  if (!mc_ins_span.active || mc_replaying() || !(State & MODE_INSERT)
      || !mc_buf_has_cursors(curbuf) || kv_size(g_atoms) != 0) {
    return;
  }
  String ins = redo_keys(NULL);
  mc_ins_span.done_len = ins.size;
  api_free_string(ins);

  // Include residual text from earlier restarts, so an opaque edit that deletes or
  // replaces it is mirrored too. #43430
  pos_T os, oe;
  bool owned = mc_ins_owned_range(mc_ins_span.residual, mc_ins_span.region, &os, &oe);
  if (owned) {
    String text = ml_region_text(curbuf, os, oe);
    // The primary's own insert session must not notice the preview edits.
    McInsSaved saved = mc_ins_save_state();
    uint32_t primary = 0;
    mc_track_upd(curbuf, &primary, curwin->w_cursor);
    const int save_cmod_flags = cmdmod.cmod_flags;
    cmdmod.cmod_flags |= CMOD_KEEPJUMPS;
    set_vim_var_bool(VV_CASCADING, kBoolVarTrue);
    for (size_t i = 0; i < kv_size(mc_ins_span.previews); i++) {
      McInsPreview p = kv_A(mc_ins_span.previews, i);
      pos_T ps, pe;
      // Re-resolve each range, previous loop iterations may have shifted it.
      if (mc_ins_preview_range(p, &ps, &pe)
          && mc_ins_owned_range(p.residual, p.region, &ps, &pe)) {
        mc_ins_preview_replace(ps, pe, &text);
      }
    }
    set_vim_var_bool(VV_CASCADING, kBoolVarFalse);
    cmdmod.cmod_flags = save_cmod_flags;
    pos_T pos = curwin->w_cursor;
    if (extmark_get_pos(curbuf, mc_session_ns(), primary, &pos)) {
      curwin->w_cursor = pos;
    }
    extmark_del_id(curbuf, mc_session_ns(), primary);
    mc_ins_restore_state(&saved);
    api_free_string(text);
  }
  pos_T rs, re;
  const pos_T c = curwin->w_cursor;
  // If primary is inside its text: same offset per-preview, only first line column shifts.
  if (mc_region_mark_range(mc_ins_span.region, &rs, &re) && !lt(c, rs) && lt(c, re)) {
    for (size_t i = 0; i < kv_size(mc_ins_span.previews); i++) {
      McInsPreview p = kv_A(mc_ins_span.previews, i);
      pos_T ps, pe;
      if (mc_ins_preview_range(p, &ps, &pe)) {
        pos_T pos = { .lnum = ps.lnum + c.lnum - rs.lnum, .col = c.col };
        if (c.lnum == rs.lnum) {
          pos.col += ps.col - rs.col;  // First line: shift to the preview's column.
        }
        mc_mark_upd(curbuf, &p.cursor, pos);
      }
    }
  }
  // The mirrored text becomes residual after the rebase below.
  if (owned && mc_ins_owned_range(mc_ins_span.residual, mc_ins_span.region, &os, &oe)) {
    mc_region_mark_set_range(&mc_ins_span.residual, os, oe);
    for (size_t i = 0; i < kv_size(mc_ins_span.previews); i++) {
      McInsPreview *p = &kv_A(mc_ins_span.previews, i);
      pos_T ps, pe;
      if (mc_ins_preview_range(*p, &ps, &pe) && mc_ins_owned_range(p->residual, p->region, &ps,
                                                                   &pe)) {
        mc_region_mark_set_range(&p->residual, ps, pe);
      }
    }
  }
  mc_ins_preview_rebase();
}

/// Copies an opaque change (see atom_ins_opaque_end()) to the previews, as residual text.
/// Restarts capture thereafter. Waits for completion-end (mc_ins_compl_done()): only
/// then can redo capture the compl text (restarting earlier would keep that text AND replay it).
void mc_ins_opaque_change(void)
{
  if (!mc_ins_span.active || mc_replaying()) {
    return;
  }
  if (ins_compl_active()) {
    mc_ins_span.restart = true;
    return;
  }
  mc_ins_cascade_restart();
}

/// Called when completion has ended, after redo captured its text.
void mc_ins_compl_done(void)
{
  if (mc_ins_span.restart) {
    mc_ins_span.restart = false;
    mc_ins_opaque_change();
  }
}

/// True during a span replay. The replay's synthetic <Esc> does not end the primary insert-session,
/// so session-end cleanup must not run.
bool mc_ins_replaying(void)
{
  return mc_replaying() && mc_ins_cascading();
}

/// True during insert-cascade.
bool mc_ins_cascading(void)
{
  return mc_ins_span.active;
}

/// True if the insert-session started by `root_frame` cascaded a span.
bool mc_ins_cascaded(uint64_t root_frame)
{
  return !mc_ins_span.first && mc_ins_span.frame == root_frame;
}

/// Cascades the insert-session. Called after each key in insert-mode. Updates the preview or
/// flushes a span and cascades it.
void mc_ins_cascade(void)
{
  if (!mc_ins_span.active || mc_replaying() || !(State & MODE_INSERT)
      || !mc_buf_has_cursors(curbuf)) {
    return;
  }

  pos_T start, end;  // The primary cursor's insert-span region.
  String ins = redo_keys(NULL);
  assert(ins.data != NULL || ins.size == 0);  // Coverity: NULL only when empty.

  if (mc_ins_span.first) {
    // Not with a pending autoindent ("o" + 'autoindent'): the entry span's replay ends in <Esc>,
    // which would delete the indent.
    if (!Ins.did_ai && ins.data != NULL && ins.size > 0) {
      // Entry replay.
      StringBuilder keys = KV_INITIAL_VALUE;
      size_t skip = 0;
      if (mc_ins_span.vsel != NULL) {
        assert(ins.size >= 2 && strncmp(ins.data, "1v", 2) == 0);
        kv_concat(keys, mc_ins_span.vsel);  // Supplant redo's "1v" fallback.
        skip = 2;
        mc_ins_span.vsel = NULL;
      }
      kv_concat_len(keys, ins.data + skip, ins.size - skip);
      kv_push(keys, ESC);
      kv_push(keys, NUL);
      mc_ins_span.done_len = ins.size;
      mc_ins_span_push(keys.items, NULL);
      mc_ins_preview_rebase();
    }
  } else if (ins.data != NULL && ins.size < mc_ins_span.done_len) {
    // Capture shrank without a restart signal, e.g. completion surgery rewrote the pending keys.
    mc_ins_cascade_restart();
  } else if (ins.size > mc_ins_span.done_len
             && mc_ins_keys_nonliteral(ins.data + mc_ins_span.done_len,
                                       ins.size - mc_ins_span.done_len)) {
    // Non-literal keys pending (BS, CTRL-U, …): re-execute instead of previewing.
    // Not during completion: edit() would raise E565. #41602
    if (!ins_compl_active() && !pum_visible()) {
      mc_ins_span_flush(&ins, false);
    }
  } else if (mc_region_mark_range(mc_ins_span.region, &start, &end)) {
    // Live preview: mirror the primary's inserted text, without replay.
    // Skip if completion-preview could shift/overlap the primary's span.
    bool update = true;
    if (ins_compl_active() || pum_visible()) {
      // Completion active. check all cursor-preview regions; if one would disturb completion, defer
      // (skip) the entire preview update (all-or-none: mc_ins_preview_first() assumes all previews
      // have the same text).
      //
      // TODO(justinmk): if completion positions (e.g. `compl_col`) followed extmarks, we wouldn't
      // have this problem, and live-preview could allow (non-conflicting) text-shifts. #41719
      for (size_t i = 0; i < kv_size(mc_ins_span.previews); i++) {
        pos_T rs, re;
        if (!mc_ins_preview_range(kv_A(mc_ins_span.previews, i), &rs, &re)) {
          continue;
        }
        // A preview after `end` is safe. Otherwise, multiline old or new preview text could shift
        // the primary's rows.
        if (!lt(end, rs) && (re.lnum >= start.lnum || rs.lnum != re.lnum
                             || start.lnum != end.lnum)) {
          update = false;
          break;
        }
      }
    }
    if (update) {
      String text = ml_region_text(curbuf, start, end);
      mc_ins_preview_set(&text);
      api_free_string(text);
    }
  }
  api_free_string(ins);
}

/// Flushes a span from the capture tail and cascades it: deletes the previews, then replays the
/// pending keys ("i" + tail) at each cursor.
///
/// @param commit  Session-end flush: the tail already ends with <Esc>; attach the "."-register text
///                and don't rebase. Else, mid-session flush: append <Esc> to end the replayed
///                session, and rebase for the continuing preview.
static void mc_ins_span_flush(const String *ins, bool commit)
{
  static const String empty = STRING_INIT;
  mc_ins_preview_set(&empty);  // Delete the preview at every cursor.
  size_t dlen = ins->size - mc_ins_span.done_len;
  StringBuilder keys = KV_INITIAL_VALUE;
  kv_push(keys, 'i');
  kv_concat_len(keys, ins->data + mc_ins_span.done_len, dlen);
  if (!commit) {
    kv_push(keys, ESC);
  }
  kv_push(keys, NUL);
  char *text = commit && dlen > 1 ? xmemdupz(ins->data + mc_ins_span.done_len, dlen - 1) : NULL;
  mc_ins_span.done_len = ins->size;
  mc_ins_span_push(keys.items, text);
  if (!commit) {
    mc_ins_preview_rebase();
  }
}

/// Reads `reg` (current global state), allocated, one trailing newline stripped; "" if empty.
static char *mc_reg_read(int reg)
{
  char *s = get_reg_contents(reg, 0);
  if (s == NULL) {
    return xstrdup("");
  }
  size_t len = strlen(s);
  if (len > 0 && s[len - 1] == NL) {
    s[len - 1] = NUL;
  }
  return s;
}

/// qsort() comparator, document-order (lnum, then col).
static int mc_ctx_pos_cmp(const void *a, const void *b)
{
  const Context *ca = *(Context *const *)a;
  const Context *cb = *(Context *const *)b;
  if (ca->pos.lnum != cb->pos.lnum) {
    return ca->pos.lnum < cb->pos.lnum ? -1 : 1;
  }
  return ca->pos.col == cb->pos.col ? 0 : (ca->pos.col < cb->pos.col ? -1 : 1);
}

/// On exit, any registers the user yanked-to are newline-concatenated (document-order)
/// and written to the primary-cursor registers.
static void mc_reg_gather(void)
{
  if (kv_size(mc_cursors) == 0
      // Exiting: windows were freed, shada was already written.
      || exiting) {
    return;
  }
  // Decide which registers were written this session, before updating (which bumps timestamps).
  bool gather[sizeof(MC_REGS)] = { false };
  bool any = false;
  for (int i = 0; MC_REGS[i] != NUL; i++) {
    const int r = (uint8_t)MC_REGS[i];
    const int idx = r == '"' ? get_unname_register() : op_reg_index(r);
    if (idx >= 0 && get_y_register(idx)->timestamp >= mc_start.time) {
      gather[i] = any = true;
    }
  }
  if (!any) {
    return;
  }

  // Sort primary + cursors by position: the reg join below concatenates in document-order.
  Context primary = { .pos = curwin->w_cursor, .regs = shada_encode_regs(false, mc_start.time) };
  kvec_t(Context *) order = KV_INITIAL_VALUE;
  kv_push(order, &primary);
  for (size_t c = 0; c < kv_size(mc_cursors); c++) {
    Context *ctx = &kv_A(mc_cursors, c);
    if (ctx->regs.size > 0 && handle_get_buffer(ctx->buf) == curbuf) {
      kv_push(order, ctx);
    }
  }
  if (kv_size(order) == 1) {  // No cursor registers to join (buffer disappeared?).
    kv_destroy(order);
    api_free_string(primary.regs);
    return;
  }
  qsort(order.items, kv_size(order), sizeof(Context *), mc_ctx_pos_cmp);
  Context save = CONTEXT_INIT;
  ctx_save(&save, kCtxRegs);  // Primary's registers, restored after the reads.

  // Join each gathered register's non-empty values.
  kvec_t(char) joined[sizeof(MC_REGS)] = { { 0, 0, NULL } };
  for (size_t o = 0; o < kv_size(order); o++) {
    // Exact (not merged):
    ctx_load(kv_A(order, o), kCtxRegs, 0);
    for (int i = 0; MC_REGS[i] != NUL; i++) {
      if (!gather[i]) {
        continue;
      }
      char *text = mc_reg_read(MC_REGS[i]);
      if (*text != NUL) {
        if (kv_size(joined[i]) > 0) {
          kv_push(joined[i], NL);
        }
        kv_concat(joined[i], text);
      }
      xfree(text);
    }
  }
  kv_destroy(order);
  api_free_string(primary.regs);
  ctx_load(&save, kCtxRegs, 0);  // Restore the primary's registers.
  ctx_free(&save);

  // Write each register back linewise. Skip an empty join (every value was empty).
  for (int i = 0; MC_REGS[i] != NUL; i++) {
    if (gather[i] && kv_size(joined[i]) > 0) {
      write_reg_contents_ex(MC_REGS[i], joined[i].items, (ssize_t)kv_size(joined[i]), false,
                            kMTLineWise, 0);
      if (MC_REGS[i] == '"') {
        // If implicit clipboard is enabled (clipboard=unnamed[plus]): write the joined result.
        set_clipboard(NUL, get_y_previous());
      }
    }
    kv_destroy(joined[i]);
  }
}

/// Removes the fake Visual selections, clears their namespaces.
void mc_vsel_clear(void)
{
  buf_T *buf = handle_get_buffer(mc_vsel_buf);
  if (buf != NULL) {
    extmark_clear(buf, mc_vsel_ns(), 0, 0, MAXLNUM, MAXCOL);
    extmark_clear(buf, mc_vcur_ns(), 0, 0, MAXLNUM, MAXCOL);
  }
  mc_vsel_buf = 0;
}

/// Stores a fake-selection range (end-exclusive) as an extmark.
static void mc_vsel_mark(linenr_T start_lnum, colnr_T start_col, linenr_T end_lnum, colnr_T end_col)
{
  DecorInline decor = DECOR_INLINE_INIT;
  decor.data.hl.hl_id = syn_check_group(S_LEN("MCursorVisual"));
  uint32_t mark = 0;
  extmark_set(curbuf, mc_vsel_ns(), &mark, (int)start_lnum - 1, start_col,
              (int)end_lnum - 1, end_col, decor, MT_FLAG_DECOR_HL,
              false, false, true, false, NULL);
}

/// Displays a fake Visual selection (dry-runs the pending `span`) at each cursor.
/// May drop a cursor (see mc_ctx_load()).
/// XXX: The keys must not edit the buffer. #42005
void mc_vsel_refresh(const CmdAtom *span)
{
  mc_vsel_clear();
  if (span->keys == NULL || *span->keys == NUL || !mc_buf_has_cursors(curbuf)) {
    return;
  }
  mc_vsel_buf = curbuf->handle;
  // Primary-overlapping cursor: not replayed, follows primary.
  const uint32_t overlap = mc_cur_resolve(span->origin.buf.br_fnum, span->origin.mcursor, NULL)
                           ? span->origin.mcursor : 0;
  if (overlap != 0) {
    // Display it at primary's selection-end (else w/ no other sel-ends it displays at its anchor).
    uint32_t cmark = 0;
    extmark_set_pos(curbuf, mc_vcur_ns(), &cmark, curwin->w_cursor, false, true, true);
  }

  McSandbox sb;  // Save the primary-cursor state (selection included), like a cascade replay.
  mc_sandbox_enter(&sb, false);
  block_autocmds();
  block_on_key();
  emsg_silent++;

  for (size_t i = 0; i < kv_size(mc_cursors); i++) {
    if (mc_ctx_load(&kv_A(mc_cursors, i), span, overlap) == 0) {
      continue;  // Not replayed.
    }
    nvim_feedkeys(cstr_as_string(span->keys), cstr_as_string("nix"), false);
    if (!Visual.active) {
      continue;
    }
    pos_T s = Visual.start;
    pos_T e = curwin->w_cursor;
    const MotionType type = Visual.mode == 'V' ? kMTLineWise
                                               : Visual.mode == Ctrl_V ? kMTBlockWise : kMTCharWise;
    bool inclusive = true;
    oparg_T oa;
    virtual_op = virtual_active(curwin);
    getregionpos_prep(&s, &e, type, *p_sel == 'e', 0, &inclusive, &oa);
    if (type == kMTLineWise) {
      mc_vsel_mark(s.lnum, 0, e.lnum, ml_get_len(e.lnum));
    } else if (type == kMTBlockWise) {
      if (curwin->w_curswant == MAXCOL) {
        oa.end_vcol = MAXCOL;  // "$": to the end of every line.
      }
      // One range per line.
      for (linenr_T lnum = s.lnum; lnum <= e.lnum; lnum++) {
        pos_T rs, re;
        getregionpos_line(lnum, s, e, inclusive, type, &oa, false, &rs, &re);  // 1-indexed cols.
        if (rs.col > 0) {  // Else no part of the block is on this line.
          mc_vsel_mark(lnum, rs.col - 1, lnum, re.col);
        }
      }
    } else {
      // Charwise: `e` is on the last byte of the last char, or on NUL (eol cell is selected).
      mc_vsel_mark(s.lnum, s.col, e.lnum, e.col + 1);
    }
    // Selection-end cursor; the anchor extmark stays put (the eventual replay position).
    uint32_t cmark = 0;
    extmark_set_pos(curbuf, mc_vcur_ns(), &cmark, curwin->w_cursor, false, true, true);
    Visual.active = false;
  }

  emsg_silent--;
  unblock_on_key();
  unblock_autocmds();
  mc_sandbox_leave(&sb);
  mc_cleanup(false, NULL, 0);  // Sweep cursors dropped by mc_ctx_load().
}

/// Time-travel undo (g-/g+, :earlier/:later) crosses cascade boundaries, where per-cursor state is
/// meaningless: delete the buffer's cursors.
void mc_undo_time(void)
{
  atom_did_global_op();  // Undo must not cascade, even via a mapping.
  extmark_clear(curbuf, mc_ns(), 0, 0, MAXLNUM, MAXCOL);
}

/// Insert-cascade "commit": run at insert-session end (atom_ins_end()). Replaces the previews with
/// a real replay. No-op if the session did not insert-cascade.
bool mc_ins_commit(void)
{
  bool active = mc_ins_span.active;
  bool ins_cascaded = active && !mc_ins_span.first;
  mc_ins_span.active = false;
  mc_ins_span.vsel = NULL;

  if (ins_cascaded) {
    // COMMIT: replace the previews with a real replay: abbrev, 'textwidth', … re-exec per cursor.
    String ins = redo_keys(NULL);
    if (ins.data != NULL && ins.size > mc_ins_span.done_len
        // Not <Esc>-terminated (unexpected): the preview text persists, no replay.
        && (uint8_t)ins.data[ins.size - 1] == ESC) {
      mc_ins_span_flush(&ins, true);
    }
    api_free_string(ins);
  }

  // Session is over, drop its marks. (region=0: none, and mc_session_ns() must not be created by
  // a plain insert: namespace ids are user-observable.)
  if (mc_ins_span.region != 0) {
    extmark_del_id(curbuf, mc_session_ns(), mc_ins_span.region);
    mc_ins_span.region = 0;
  }
  mc_ins_previews_clear();

  if (active && buf_get_changedtick(curbuf) == mc_ins_span.origin.tick) {
    // Nothing changed; drop the "umbrella" undo-entry added by mc_ins_cascade_start. #41883
    u_forget_unchanged(curbuf);
  }

  if (!ins_cascaded) {
    return false;
  }
  // The commit edits belong to the session (already reported in TextChangedI). Absorb their ticks,
  // for TextChanged(I) parity, once per action.
  curbuf->b_last_changedtick = buf_get_changedtick(curbuf);
  curbuf->b_last_changedtick_i = buf_get_changedtick(curbuf);
  // The mcursors were anchored at their insertion points; now that the session ended,
  // shift them onto the last-inserted char, like <Esc> did for the primary cursor.
  for (size_t i = 0; i < kv_size(mc_cursors); i++) {
    Context *ctx = &kv_A(mc_cursors, i);
    if (!mc_cur_resolve(ctx->buf, ctx->mark, &ctx->pos)) {
      continue;
    }
    if (ctx->mark == mc_ins_span.origin.mcursor) {
      ctx->pos = curwin->w_cursor;  // ESC moved the primary; update primary-overlapping cursor.
    } else if (ctx->pos.col > 0) {
      dec(&ctx->pos);  // one char left, like <Esc> (but never crossing lines)
    }
    mc_mark_upd(curbuf, &ctx->mark, ctx->pos);
  }
  return true;
}

/// Whether `buf` has mcursors. Hot: called on every key.
bool mc_buf_has_cursors(buf_T *buf)
{
  for (size_t i = 0; i < kv_size(mc_cursors); i++) {
    if (kv_A(mc_cursors, i).buf == buf->handle) {
      return true;
    }
  }
  return false;
}

/// Whether 'follow' mode is enabled.
bool mc_following(void)
{
  return curbuf->b_p_follow;
}

/// Notifies mcursor.lua that the session started (first cursor) or ended (last cursor removed).
static void mc_lua_enable(bool enable)
{
  if (exiting) {
    return;
  }
  typval_T tv_args[] = {
    { .v_type = VAR_BOOL, .vval.v_bool = enable ? kBoolVarTrue : kBoolVarFalse },
    { .v_type = VAR_UNKNOWN },
  };
  nlua_call_typval("vim._core.mcursor", "enable", tv_args, NULL);
}

/// The first cursor extmark (except `skip`) at `pos` in `buf`, or 0 if none.
uint32_t mc_mark_at(buf_T *buf, pos_T pos, uint32_t skip)
{
  if (kv_size(mc_cursors) == 0) {
    return 0;
  }
  MarkTreeIter itr[1] = { 0 };
  marktree_itr_get(buf->b_marktree, (int32_t)pos.lnum - 1, pos.col, itr);
  MTKey k;
  // Perf: bisect the marktree, instead of scanning mc_cursors (quadratic).
  while ((k = marktree_itr_current(itr)).id != 0
         && k.pos.row == pos.lnum - 1 && k.pos.col == pos.col) {
    if (k.ns == mc_ns() && !mt_end(k) && k.id != skip) {
      return k.id;
    }
    if (!marktree_itr_next(buf->b_marktree, itr)) {
      break;
    }
  }
  return 0;
}

/// For "zq{motion}": runs motion `keys` at `pos`.
///
/// @return  Where the motion moved the cursor. lnum=0: it failed (beeped).
static pos_T mc_zq_step(const char *keys, pos_T pos)
{
  curwin->w_cursor = pos;
  curwin->w_set_curswant = false;  // Keep the primary's curswant.
  // Searches must not "hit BOTTOM" or wrap noisily, and failed motions must not beep.
  msg_silent++;
  emsg_silent++;
  const int save_cmod_flags = cmdmod.cmod_flags;
  cmdmod.cmod_flags |= CMOD_KEEPJUMPS;
  // Internal steps, not user actions. Not captured/cascaded, no autocmds.
  // Like ":normal": not fed the mapping's pending keys ("xmap I Q0i"), keeps `finish_op`.
  atom_suppress(true);
  block_autocmds();
  block_on_key();
  save_state_T sst;
  save_current_state(&sst);
  const uint64_t beeps = did_beep_silent;
  exec_normal_cmd((char *)keys, REMAP_NONE, true);
  const bool failed = did_beep_silent != beeps;
  restore_current_state(&sst);
  unblock_on_key();
  unblock_autocmds();
  atom_suppress(false);
  cmdmod.cmod_flags = save_cmod_flags;
  emsg_silent--;
  msg_silent--;
  return failed ? (pos_T){ 0 } : curwin->w_cursor;
}

/// Visual area ('< '>) of the target at `step`: its search match, else the char (or line).
///
/// @param ctx  Saves the target into it (kCtxVisual), or NULL.
static visualinfo_T mc_zq_target(pos_T step, bool search, MotionType motion_type, Context *ctx)
{
  const visualinfo_T save = curbuf->b_visual;
  const int save_mode_eval = curbuf->b_visual_mode_eval;
  if (!search) {
    curbuf->b_visual = (visualinfo_T){ .vi_start = step, .vi_end = step, .vi_curswant = step.col,
                                       .vi_mode = motion_type == kMTLineWise ? 'V' : 'v' };
  } else if (mc_zq_step("gn\033", step).lnum == 0) {
    // "gn" selects at `step`; ESC stores it as '< '>. Until then '< '> is the user's, for "\%V".
    curbuf->b_visual = (visualinfo_T){ 0 };  // No match.
  }
  curbuf->b_visual_mode_eval = curbuf->b_visual.vi_mode;
  if (ctx != NULL) {
    curwin->w_cursor = step;
    ctx_save(ctx, kCtxVisual);  // Tracks the marks by extmark.
  }
  const visualinfo_T target = curbuf->b_visual;
  curbuf->b_visual = save;
  curbuf->b_visual_mode_eval = save_mode_eval;
  return target;
}

/// First step of motion `keys` in `bounds`: where it lands from just before the start ("w", "l"),
/// or on the start's line at its kept column ("j"), else where it lands from the start itself.
///
/// Given "  aa bb":
/// - "w" => "aa"
/// - "^" => "aa"
/// - "0" => col 0
///
/// @return  false: no step in `bounds`.
static bool mc_zq_first(const char *keys, bool search, MotionType motion_type, const pos_T *bounds,
                        pos_T *step)
{
  const pos_T start = bounds[0];
  // The primary's curswant: restored after each mc_zq_step() below ("gj" advances it).
  const colnr_T curswant = curwin->w_curswant;
  pos_T before = start;
  const bool bof = dec(&before) == -1;  // Beginning of file.
  step->lnum = 0;
  if (!bof) {
    // Just before a start at column 0 is the line above: "l" (<Space>, <Right>) crosses the
    // linebreak to land on the start ('whichwrap').
    char *const save_ww = p_ww;
    p_ww = "s,l,>";  // 'whichwrap'
    const pos_T s = mc_zq_step(keys, before);
    p_ww = save_ww;
    curwin->w_curswant = curswant;
    if (ltoreq(start, s) && ltoreq(s, bounds[1])) {
      *step = s;
    }
  }
  curwin->w_cursor = start;
  check_cursor_col(curwin);  // Not past a short line's end.
  const pos_T from = curwin->w_cursor;
  const pos_T s = mc_zq_step(keys, from);
  if (s.lnum > from.lnum && !curwin->w_set_curswant) {
    // A motion keeping its column ("j", "2$") has a step on the start's line too, at that column.
    pos_T c = from;
    getvpos(curwin, &c, curwin->w_curswant);
    if (ltoreq(start, c) && ltoreq(c, bounds[1]) && (step->lnum == 0 || lt(c, *step))) {
      *step = c;
    }
  }
  curwin->w_curswant = curswant;
  if (step->lnum != 0) {
    return true;
  }
  const bool failed = s.lnum == 0;
  if (failed && motion_type != kMTLineWise && equalpos(from, start)) {
    return false;  // Fails from the start ("fx" without "x"): no step.
  }
  if (bof
      && (!search || equalpos(mc_zq_target(start, true, motion_type, NULL).vi_start, start))) {
    *step = start;  // Buffer start, nothing before it: a step (search: if a match starts there).
    return true;
  }
  if (failed || equalpos(s, from)) {
    *step = start;  // Stays: the start is a step ("0", "j" on the last line, a short line's end).
    return true;
  }
  *step = s;
  return ltoreq(start, s) && ltoreq(s, bounds[1]);
}

/// Runs the "zq" steps: places a cursor at `first`, then at repeated `keys` motion, until `end`.
///
/// @param end  Last position for a step. `end.lnum == MAXLNUM`: the buffer, wrapping around once.
/// @return  Number of cursors placed.
static int mc_zq_run(const char *keys, bool search, MotionType motion_type, pos_T end, pos_T first)
{
  const bool wrap = end.lnum == MAXLNUM;
  bool wrapped = false;
  int placed = 0;
  pos_T step = first;
  const colnr_T curswant = curwin->w_curswant;  // Flows between steps, like typed "gj gj".
  while (!got_int) {
    mc_zq_target(step, search, motion_type, mc_add(curbuf, step));
    placed++;
    const pos_T prev = step;
    pos_T from = prev;
    step = mc_zq_step(keys, from);
    if (equalpos(step, from) && inc(&from) != -1) {
      // Retry from next char. The motion neither failed nor advanced ("ti" before an "i").
      step = mc_zq_step(keys, from);
    }
    if (step.lnum == 0 || equalpos(step, prev) || equalpos(step, from)) {
      break;  // Failed, or did not advance (after retry).
    }
    if (lt(step, prev)) {  // Wrapped around the end of the buffer ('wrapscan'), or backward.
      if (!wrap || wrapped) {
        break;
      }
      wrapped = true;
    }
    if (wrapped ? ltoreq(first, step) : lt(end, step)) {
      break;  // Back at the first step, or out of bounds.
    }
  }
  curwin->w_curswant = curswant;  // The next run (blockwise line) starts from the primary's.
  return placed;
}

/// Starts "zq", before its motion. Ends Visual mode.
void mc_zq_start(cmdarg_T *cap)
{
  cap->oap->from_visual = Visual.active;
  cap->oap->motion_type = kMTUnknown;  // Set by a motion, else the cmd was non-motion ("zqx").
  if (Visual.active) {
    atom_visual_reset();  // "zq" consumes the selection, its keys ("Vj") must not cascade.
    end_visual_mode();
    check_cursor_col(curwin);  // Past-EOL ("vj" onto a shorter line) is Visual-only.
  }
}

/// "zq{motion}": places a cursor at repeated {motion} ("zqw": each word). A search motion ("*",
/// "gn", "?pat<CR>", …) steps through its matches like "/<CR>".
///
/// Sets per-cursor Visual area ('< '>, "gv", mc_zq_target), so "zq*" + "gv" selects every match.
///
/// Forward motions: stops when the motion fails, does not advance, or passes the first step again
/// after wrapping ('wrapscan'). "{Visual}zq": steps begin at selection start and stop at its end.
/// Blockwise: each line of the block, from its left col (or end of a short line, like "v_b_A").
///
/// The motion decides the steps; not cancelled by failure at the cursor ("j" on the last line).
///
/// @param origin  Where the operator started: the cursor.
void mc_zq(oparg_T *oap, cmdarg_T *cap, pos_T origin)
{
  atom_did_global_op();
  if (mc_replaying() || oap->motion_type == kMTUnknown || cap->cmdchar == 'i'
      || cap->cmdchar == 'a' || cap->cmdchar == K_LUA || cap->cmdchar == K_COMMAND
      || cap->cmdchar == ':') {
    beep_flush();  // Not a motion, or not supported.
    curwin->w_cursor = origin;
    return;
  }
  pos_T primary = origin;

  // "zq": from primary to end of buffer.
  // "{Visual}zq": the selection ('< '>). Linewise, blockwise: whole lines (blockwise: `vcols`).
  visualinfo_T v = curbuf->b_visual;
  pos_T bounds[2] = { primary, { .lnum = MAXLNUM } };
  if (oap->from_visual) {
    bounds[0] = mark_get_visual(curbuf, '<')->mark;
    bounds[1] = mark_get_visual(curbuf, '>')->mark;
  }

  const bool lines = oap->motion_type == kMTLineWise;  // Linewise motion ("j") steps by lines.
  if (lines) {
    bounds[0].col = 0;
    bounds[1].col = MAXCOL;
  }
  colnr_T vcols[2] = { 0, MAXCOL };
  const bool blockwise = oap->from_visual && v.vi_mode == Ctrl_V && !lines;
  if (blockwise) {
    getvcols(curwin, &v.vi_start, &v.vi_end, &vcols[0], &vcols[1], 0);
    vcols[1] = v.vi_curswant == MAXCOL ? MAXCOL : vcols[1];  // "$": to the end of every line.
  }
  // The steps use the primary's column, not the column they start from.
  curwin->w_cursor = primary;
  update_curswant();
  viewstate_T view;
  save_viewstate(curwin, &view);
  save_search_patterns();

  const bool search = (cap->cmdchar != NUL && strchr("*#/?nN", cap->cmdchar) != NULL)
                      || (cap->cmdchar == 'g' && cap->nchar != NUL
                          && strchr("*#nN", cap->nchar) != NULL);
  int placed = 0;
  pos_T first = { 0 };
  CmdSpec spec = atom_cmd_spec(cap);
  spec.regname = 0;  // The operator's ("\"azq").
  // The search motion already set the pattern. Each step is "/<CR>".
  String keys = search ? cstr_to_string("/\n") : redo_keys(&spec);
  if (!oap->from_visual && search) {
    first = mc_zq_target(primary, true, oap->motion_type, NULL).vi_start;  // Match at/after it.
    if (first.lnum != 0) {
      placed = mc_zq_run(keys.data, search, oap->motion_type, bounds[1], first);
    }
  } else if (!blockwise) {
    if (mc_zq_first(keys.data, search, oap->motion_type, bounds, &first)) {
      placed = mc_zq_run(keys.data, search, oap->motion_type, bounds[1], first);
    }
  } else {
    // Blockwise: each line's part of the block is its own charwise selection.
    for (linenr_T lnum = bounds[0].lnum; lnum <= bounds[1].lnum; lnum++) {
      pos_T line[2] = { { .lnum = lnum }, { .lnum = lnum, .col = MAXCOL } };
      if (getvpos(curwin, &line[0], vcols[0]) == FAIL) {
        line[0].col = ml_get_len(lnum);  // Short line: its end, like "v_b_A".
      } else if (vcols[1] != MAXCOL) {
        getvpos(curwin, &line[1], vcols[1]);
      }
      pos_T step;
      if (mc_zq_first(keys.data, search, oap->motion_type, line, &step)) {
        first = first.lnum == 0 ? step : first;
        placed += mc_zq_run(keys.data, search, oap->motion_type, line[1], step);
      }
    }
  }

  api_free_string(keys);
  restore_search_patterns();
  restore_viewstate(curwin, &view);

  if (placed > 0) {
    if (mc_mark_at(curbuf, primary, 0) == 0) {
      primary = first;  // Not on a step; move the primary to the first placement.
      curwin->w_set_curswant = true;
    }
    curbuf->b_visual = mc_zq_target(primary, search, oap->motion_type, NULL);  // Its own target.
    curbuf->b_visual_mode_eval = curbuf->b_visual.vi_mode;
    // Do ":nohlsearch" so cursors are visible. #41629
    set_no_hlsearch(true);
    redraw_all_later(UPD_SOME_VALID);
  }
  curwin->w_cursor = primary;
}

/// "g CTRL-A": insert an ascending number at each cursor.
void mc_counter(long count1)
{
  atom_did_global_op();
  typval_T tv_args[] = {
    { .v_type = VAR_NUMBER, .vval.v_number = count1 },
    { .v_type = VAR_UNKNOWN },
  };
  nlua_call_typval("vim._core.mcursor", "number", tv_args, NULL);
}

/// Sets 'follow' mode ("q="), which applies to the executing CmdAtom.
///
/// @param on  kNone: toggle. kTrue/kFalse: force it ("1q=" on, "2q=" off).
void mc_follow_set(TriState on)
{
  if (mc_replaying()) {
    return;  // Follow-mode is session state, not per-cursor.
  }
  bool follow = on == kNone ? !curbuf->b_p_follow : on == kTrue;
  if (curbuf->b_p_follow != follow) {
    set_option_value_give_err(kOptFollow, BOOLEAN_OBJ(follow), OPT_LOCAL);
  }
}

/// Places an mcursor, or removes the cursor already at the given position.
///
/// @param on  kNone: toggle. kTrue: add only ("1Q"). kFalse: remove only ("2Q").
void mc_toggle(buf_T *buf, pos_T pos, bool end_follow, TriState on)
{
  if (mc_replaying()) {
    // Replayed input ("Q" in a mapping's atom) must not manage cursors; see mc_add().
    return;
  }
  atom_did_global_op();  // "Q" must not cascade, even via a mapping.
  if (end_follow) {
    mc_follow_set(kFalse);
  }
  uint32_t mark = mc_mark_at(buf, pos, 0);
  if (mark != 0 && on != kTrue) {
    extmark_del_id(buf, mc_ns(), mark);
    mc_cleanup(false, NULL, 0);
  } else if (mark == 0 && on != kFalse) {
    mc_add(buf, pos);
  }
}

/// Places an mcursor at position `pos` in `buf`.
///
/// @return  The (new or existing) cursor at `pos`. NULL if not placed (cascade).
Context *mc_add(buf_T *buf, pos_T pos)
{
  const uint32_t existing = mc_mark_at(buf, pos, 0);
  for (size_t i = 0; existing != 0 && i < kv_size(mc_cursors); i++) {
    if (kv_A(mc_cursors, i).buf == buf->handle && kv_A(mc_cursors, i).mark == existing) {
      return &kv_A(mc_cursors, i);
    }
  }
  const size_t count = kv_size(mc_cursors);
  uint32_t mark = 0;
  mc_mark_upd(buf, &mark, pos);
  return kv_size(mc_cursors) > count ? &kv_last(mc_cursors) : NULL;
}

/// Called when an extmark is set. Extmarks added to the "nvim.multicursor" namespace are cursors.
///
/// Deletes the new extmark if a cursor already exists there, or during cascade (not supported).
void mc_on_extmark_set(buf_T *buf, uint32_t ns_id, uint32_t id, pos_T pos)
{
  if (ns_id != mc_ns()) {
    return;
  }
  if (mc_replaying()) {
    extmark_del_id(buf, ns_id, id);  // Can't add cursors while the cascade iterates them.
    return;
  }
  // Discard the pending Visual atom, else it would cascade to the cursor created below.
  atom_visual_reset();
  atom_did_global_op();  // "Add cursor" must not cascade, even via a mapping.
  if (mc_mark_at(buf, pos, id) != 0) {
    extmark_del_id(buf, ns_id, id);  // Duplicate cursor (e.g. nvim_buf_set_extmark() at a cursor).
    return;
  }
  mc_mark_upd(buf, &id, pos);  // Ensure our extmark flags.
  if (kv_size(mc_cursors) == 0) {
    // Session start: snapshot primary regs; delegate display to mcursor.lua.
    mc_start.time = (Timestamp)os_realtime();
    ctx_save(&mc_start.ctx, kCtxRegs);
    mc_lua_enable(true);
  }
  kv_push(mc_cursors, (Context)CONTEXT_INIT);
  Context *ctx = &kv_last(mc_cursors);
  ctx->buf = buf->handle;
  ctx->pos = pos;
  ctx->mark = id;
}

/// A reload/wipe invalidated the tracked positions: deletes the mcursors + "gQ" snapshot.
void mc_buf_clear(buf_T *buf)
{
  if (mc_replaying()) {
    return;
  }
  extmark_clear(buf, mc_ns(), 0, 0, MAXLNUM, MAXCOL);
  extmark_clear(buf, mc_last_ns(), 0, 0, MAXLNUM, MAXCOL);
}

/// Called when a buffer's extmarks were freed. Deleting a cursor's extmark deletes the cursor.
void mc_buf_free(buf_T *buf)
{
  if (mc_replaying()) {
    // Can't mutate (mc_cleanup) mc_cursors during cascade.
    return;
  }
  mc_cleanup(false, NULL, 0);
  if (mc_vsel_buf == buf->handle) {
    // The selection extmarks died with the buffer too.
    mc_vsel_buf = 0;
  }
}

/// Called before extmark_clear() deletes a namespace's extmarks. Refreshes the cursor-position
/// cache, so mc_ns_cleared()'s "gQ" snapshot sees positions shifted by non-cascading edits.
void mc_ns_clearing(buf_T *buf, uint32_t ns_id)
{
  if ((ns_id != mc_ns() && ns_id != 0) || mc_replaying()) {
    return;
  }
  for (size_t i = 0; i < kv_size(mc_cursors); i++) {
    Context *ctx = &kv_A(mc_cursors, i);
    if (ctx->buf == buf->handle && ctx->mark != 0) {
      extmark_get_pos(buf, mc_ns(), ctx->mark, &ctx->pos);
    }
  }
}

/// Deleting the "nvim.multicursor" namespace deletes its cursors. Saves snapshot for "gQ" (and
/// reserves extmark-id 1 for the primary cursor).
void mc_ns_cleared(buf_T *buf, uint32_t ns_id)
{
  if ((ns_id != mc_ns() && ns_id != 0) || mc_replaying() || !mc_buf_has_cursors(buf)) {
    return;
  }

  // End the session only if no cursors are alive.
  bool others = false;
  for (size_t i = 0; i < kv_size(mc_cursors) && !others; i++) {
    Context *ctx = &kv_A(mc_cursors, i);
    others = ctx->buf != buf->handle
             || (ctx->mark != 0 && extmark_get_pos(buf, mc_ns(), ctx->mark, NULL));
  }
  if (!others) {
    // "DWIM yank": before the multicursor session ends, join per-cursor yanks to primary.
    mc_reg_gather();
  }

  // Snapshot the positions into "nvim.multicursor.last" ("gQ").
  if (!exiting) {
    extmark_clear(buf, mc_last_ns(), 0, 0, MAXLNUM, MAXCOL);
    if (curbuf == buf) {
      uint32_t primary = 1;  // Reserve id 1 for the primary cursor.
      extmark_set_pos(buf, mc_last_ns(), &primary, curwin->w_cursor, true, false, false);
    }
    for (size_t i = 0; i < kv_size(mc_cursors); i++) {
      Context *ctx = &kv_A(mc_cursors, i);
      if (ctx->buf != buf->handle) {
        continue;
      }
      uint32_t mark = 0;
      extmark_set_pos(buf, mc_last_ns(), &mark, ctx->pos, true, false, false);
    }
  }
  mc_cleanup(false, NULL, 0);
  if (kv_size(mc_cursors) == 0) {
    // Session ended; drop the pending cascade.
    atoms_free(&g_atoms);
  }
}

#ifdef EXITFREE
/// Frees all multicursor state on exit.
void mc_free_all(void)
{
  while (kv_size(mc_cursors) > 0) {
    Context ctx = kv_pop(mc_cursors);
    ctx_free(&ctx);
  }
  kv_destroy(mc_cursors);
  kv_destroy(mc_ins_span.previews);
  ctx_free(&mc_start.ctx);
}
#endif
