#pragma once

#include <stdbool.h>

#include "klib/kvec.h"
#include "nvim/api/private/defs.h"
#include "nvim/buffer_defs.h"
#include "nvim/mark_defs.h"
#include "nvim/normal_defs.h"
#include "nvim/os/os_defs.h"
#include "nvim/pos_defs.h"
#include "nvim/types_defs.h"

typedef struct {
  pos_T pos;         ///< Current cursor position (cache, see `mark`).
  uint32_t mark;     ///< Extmark id tracking `pos` across buffer edits.
  colnr_T curswant;  ///< Preferred column ("curswant"); -1 if unset.

  int visual_mode_eval;   ///< `b_visual_mode_eval` (visualmode()).
  visualinfo_T visual;    ///< (Cache) Previous Visual area (`'<`, `'>`, "gv").
  pos_T op_start;         ///< (Cache) '[ (b_op_start).
  pos_T op_end;           ///< (Cache) '] (b_op_end).
  fmark_T last_change;    ///< (Cache) '. (b_last_change).
  fmark_T last_insert;    ///< (Cache) '^ (b_last_insert).
  uint32_t pos_marks[6];  ///< Extmarks tracking the (Cache) positions above (in that order),
                          ///< across buffer edits. 0: none.
  int64_t count;          ///< v:count
  int64_t count1;         ///< v:count1
  int64_t prevcount;      ///< v:prevcount
  handle_T buf;      ///< Current buffer handle.
  String regs;       ///< Registers (shada msgpack string).
  String jumps;      ///< Jumplist (shada msgpack string).
  String bufs;       ///< Buffer list (shada msgpack string).
  String gvars;      ///< Global variables (shada msgpack string).
  Array funcs;       ///< Functions.
} Context;
typedef kvec_t(Context) ContextVec;

#define CONTEXT_INIT { \
  .pos = { 0 }, \
  .mark = 0, \
  .curswant = -1, \
  .visual = { .vi_start = { 0 } }, \
  .visual_mode_eval = 0, \
  .op_start = { 0 }, \
  .op_end = { 0 }, \
  .last_change = { .mark = { 0 } }, \
  .last_insert = { .mark = { 0 } }, \
  .pos_marks = { 0 }, \
  .count = 0, \
  .count1 = 0, \
  .prevcount = 0, \
  .buf = 0, \
  .regs = STRING_INIT, \
  .jumps = STRING_INIT, \
  .bufs = STRING_INIT, \
  .gvars = STRING_INIT, \
  .funcs = ARRAY_DICT_INIT, \
}

typedef enum {
  kCtxRegs = 1,       ///< Registers
  kCtxJumps = 2,      ///< Jumplist
  kCtxBufs = 4,       ///< Buffer list
  kCtxGVars = 8,      ///< Global variables
  kCtxSFuncs = 16,    ///< Script functions
  kCtxFuncs = 32,     ///< Functions
  kCtxAll = kCtxRegs | kCtxJumps | kCtxBufs | kCtxGVars | kCtxSFuncs | kCtxFuncs,

  // In-memory only (TODO(justinmk): support this in dict/kCtxAll too):
  kCtxCursor = 64,    ///< Cursor position and curswant.
  kCtxMarks = 128,    ///< Change marks ('[ '] '.), last insert ('^).
  kCtxVisual = 256,   ///< Visual area ('< '>, visualmode()).
  kCtxCount = 512,    ///< Counts of the last Normal cmd (v:count, v:count1, v:prevcount).
} CtxStateFlags;

/// "How" to load, orthogonal to "what" (CtxStateFlags).
typedef enum {
  kCtxMergeReg = 1,  ///< Merge incoming registers with existing.
} CtxLoadFlags;

/// Temporary, hidden window (fka "autocmd window"): a pooled window created to temporarily show
/// a buffer that has no window (ctx_switch() on a buffer target), to handle the side effects.  When
/// switches nest we may need more than one.
typedef struct {
  win_T *cw_win;   ///< The window, or NULL if not yet allocated.
  bool cw_used;    ///< Not currently in use.
} CtxWin;

/// Flags for ctx_switch().
typedef enum {
  /// Update CWD on ctx_restore() also after a raw chdir (see refresh_cwd()), which fnames_dir_gen()
  /// does not count: the restored window gets back its scope-local dir, if any.
  ///
  /// Note: this flag only exists for performance. Semantically every ctx-switch wants this, but
  /// getcwd() is costly for frequent switches, e.g. for autocommands.
  kCtxKeepCwd = 1,
  /// Restore the target's full CWD state: undo all "chdir" operations on ctx_restore(), including
  /// explicit :cd/:tcd/:bcd (which otherwise persist).
  /// - Note: :lcd targeting a hidden buffer (temp window) is always discarded.
  kCtxKeepDirs = 2,
  /// Restore curwin/curtab. Protects a temp context around event-processing (vim.wait(), :sleep).
  /// Example: nvim_buf_call(buf, function() vim.wait(9) … end) => "…" runs in `buf`.
  kCtxKeepWin = 4,
  /// Don't affect the display (no redraw; limits access to another tabpage).
  kCtxNoDisplay = 8,
  /// Block autocommands until ctx_restore().
  kCtxNoEvents = 16,
  /// Validate cursor/Visual around the switch; update display (statusline) if the target window's
  /// cursor moved.
  kCtxValidate = 32,
} CtxSwitchFlags;

/// What ctx_switch() switched (set internally).
enum {
  kCtxSwitchNone = 0,  ///< Zero-initialized: ctx_restore() is a no-op.
  kCtxSwitchWin,       ///< Window target.
  kCtxSwitchBuf,       ///< Buffer target.
  kCtxSwitchDirs,      ///< No target: only CWD state is saved.
};

/// Context before a temporary switch of current window/buffer. Undone by ctx_restore().
typedef struct {
  CtxSwitchFlags cs_flags;    ///< kCtx* flags of the switch
  int cs_mode;                ///< kCtxSwitch* (what was switched)
  // Saved location:
  handle_T cs_curwin;         ///< saved curwin
  bool cs_curwin_xtab;        ///< cs_curwin was outside curtab (e.g. for cross-tab 'statusline').
  handle_T cs_prevwin;        ///< saved prevwin (ctx_switch())
  handle_T cs_saved_curwin;   ///< saved ctx_saved_curwin()
  tabpage_T *cs_curtab;       ///< saved curtab (NULL: tabpage unchanged)
  bool cs_same_win;           ///< Visual.active was not reset
  bool cs_visual_active;      ///< saved Visual.active
  int cs_prompt_insert;       ///< saved b_prompt_insert
  // Temporary location (ctx_switch()):
  handle_T cs_new_curwin;     ///< ID of new curwin
  bufref_T cs_new_curbuf;     ///< new curbuf
  int cs_ctxwin_idx;          ///< "autocmd" window in the ctx_win pool, or -1.
  // Target tracking (kCtxValidate):
  handle_T cs_target_win;     ///< the window switched to
  pos_T cs_target_old_pos;    ///< its cursor before the switch
  // State kept across the switch (see ctx_dirs_save()):
  handle_T cs_cwd_win;        ///< Saved `cwd_win`.
  unsigned cs_fnames_gen;     ///< fnames_dir_gen(): ctx_restore() updates CWD if it changed.
  bool cs_acd;                ///< 'autochdir' decides CWD of the restored context.
  char *cs_globaldir;         ///< Saved globaldir (kCtxKeepDirs or 'autochdir').
  handle_T cs_dirs_tab;       ///< kCtxKeepDirs: tabpage that owns cs_tp_localdir.
  char *cs_w_localdir;        ///< kCtxKeepDirs: saved w_localdir of the target window.
  char *cs_b_localdir;        ///< kCtxKeepDirs: saved b_localdir of the target buffer.
  char *cs_tp_localdir;       ///< kCtxKeepDirs: saved tp_localdir.
} CtxSwitch;
