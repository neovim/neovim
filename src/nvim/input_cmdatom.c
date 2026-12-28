// input_cmdatom.c: The input engine "policy layer" (input.c. is the "bytes layer").
//
// Decides _structure_ of user input and captures it as a "CmdAtom": a repeatable unit (edit,
// motion, visual sequence, insert session, mapping), a dot-repeat-style keysequence plus structured
// fields (CmdSpec).
//
// Every "user action" is an atom (emits CmdAtom event), but not every atom is "replayable".
// - Replayable (cascade, dot-repeat) requires the full command grammar.
// - No atoms for: mouse drag/release (TODO(justinmk)?), terminal-mode input, aborted operations.

#include <assert.h>
#include <stdint.h>
#include <string.h>

#include "klib/kvec.h"
#include "nvim/api/private/defs.h"
#include "nvim/api/private/helpers.h"
#include "nvim/ascii_defs.h"
#include "nvim/autocmd.h"
#include "nvim/buffer.h"
#include "nvim/context.h"
#include "nvim/eval/typval_defs.h"
#include "nvim/eval/vars.h"
#include "nvim/ex_docmd.h"
#include "nvim/globals.h"
#include "nvim/input.h"
#include "nvim/input_cmdatom.h"
#include "nvim/insert.h"
#include "nvim/keycodes.h"
#include "nvim/log.h"
#include "nvim/macros_defs.h"
#include "nvim/mapping.h"
#include "nvim/mbyte.h"
#include "nvim/mcursor.h"
#include "nvim/memory.h"
#include "nvim/normal.h"
#include "nvim/normal_defs.h"
#include "nvim/ops.h"
#include "nvim/option_vars.h"
#include "nvim/register.h"
#include "nvim/state.h"
#include "nvim/state_defs.h"
#include "nvim/strings.h"
#include "nvim/vim_defs.h"
#include "nvim/window.h"

#include "input_cmdatom.c.generated.h"

CmdAtomVec g_atoms = KV_INITIAL_VALUE;
/// Capture clock: ticks on any kind of capture (atom push, Visual subatom). Used to answer "was
/// anything captured during this command (including its nested frames)?".
static uint64_t atom_captures = 0;
/// "Cursor-global" op (undo, "g CTRL-A"), possibly in a nested frame. Command must not cascade.
static uint64_t global_ops = 0;
/// "." replays (nv_dot()), possibly in a nested frame.
static uint64_t redos = 0;
/// Suppresses atom pushes.
static bool atom_suppressed = false;
/// Mapping edited the buffer, or its insert-session cascaded: cascades as one unit, incl. motions.
static bool map_edit = false;
/// Incremented per command frame (CmdFrame.id).
static uint64_t frame_id = 0;
/// The executing command's frame; its `parent` chain spans nested `normal_execute()`.
static CmdFrame *cur_frame = NULL;

/// Accumulates one CmdAtom across its CmdFrames. May span multiple toplevel cmds. Always collects,
/// because a mapping may itself create consumers ("xmap I Q0i" => creates a mcursor => which
/// listens to atoms).
///
/// See `vatom` for Visual composite (different lifetime).
///
/// Also used by undo, to restore cursor position.
static struct {
  bool active;        ///< Collecting subatoms. If false but `lhs` is set, collecting was deferred.
  bool open;          ///< User action is in progress: set by its first toplevel cmd (frame).
  CmdOrigin origin;   ///< State at the atom's start.
  TriState follow;    ///< `CmdFrame.follow` at the atom's first motion (`kNone`: none yet).
  CmdAtomVec atoms;   ///< Subatoms of the mapping/macro.
  char lhs[MAXMAPLEN + 4];  ///< Label: mapping LHS, macro "@x", or :omap's op+LHS. "": none.
  bool queued;        ///< Subatom queued for cascade (`g_atoms`, or Visual), global op (undo), or
                      ///< jump. No LHS-replay needed.
  bool lossy;         ///< Detected partial capture: `keys` cannot replay it, `lhs` can.
                      ///< When: incomplete insert, payload with no capturing atom.
  bool macro;         ///< Macro execution: captured as an "@x"-labeled atom.
  uint64_t frame;     ///< CmdFrame already executing when a lookahead resolved this mapping
                      ///< ("f(" + mapped key in one batch). 0: none.
} composite;

/// State of a Visual session atom.
typedef enum {
  kVatomNone = 0,   ///< No pending Visual atom.

  // Kind:
  kVatomTyped = 1,  ///< User input (typed, or mapping/macro): emit/cascade.
  kVatomFed = 2,    ///< Non-user input (programmatic). See `atom_visual_typed`.

  kVatomVoid = 4,   ///< Not replayable: tainted/poisoned (by mouse, Select, …). But may emit CmdAtom.
} VatomState;

/// Accumulating Visual session atom: the full Visual keysequence (selection keys + operator).
///
/// NOTE: Modeled separately from `composite` bc they may overlap (not clean nesting): a mapping can
/// open before "v" and end mid-selection ("nmap X vjj" followed by "d").
///
/// Visual session may overlap CmdFrames: ":norm!" children are not captured, the cmd itself is the
/// subatom (re-executes per cursor). #41956
/// - "<Cmd>normal! e<CR>" during a session => subatom "<Cmd>normal! e<CR>", not "e".
/// - ":norm! viw" typed at cmdline => subatom ":norm! viw<CR>"; enclosing frame resolves a session
///   its children opened, ended (":norm! d"), or moved by API. #41705
static struct {
  CmdAtomVec atoms;  ///< Accumulated subatoms. A void session collects them as the `lhs` label.
  VatomState state;
  CmdOrigin origin;  ///< State at session start (before the "v").
  uint64_t frame;    ///< Frame that pushed the last subatom. An enclosing frame must not recapture
                     ///< its keys, restart its session, nor void it (`frame` > its own id).
  size_t done;       ///< Subatoms already-cascaded as spans; `atoms[done..]` is the pending tail.
} vatom;

/// Input (incl. non-interactive) consumed by the executing command.
static struct {
  kvec_t(uint8_t) lhs;      ///< Interactive keys, before mapping. Collected during a composite.
  size_t map_start;         ///< This composite's slice: lhs[map_start..], its `CmdAtom.lhs` suffix.
  StringBuilder payload;    ///< Results of the reads (atom_payload_start()) by the cmd: getchar(),
                            ///< input(), prompt answers (":s///c"), continuation lines (":if 1" …
                            ///< "endif"). Appended to `CmdAtom.keys`.
  StringBuilder replay;     ///< Payload taken from the typeahead (atom_payload_load()): the reads
                            ///< of the cmd (and its nested frames) get their results from it.
  size_t replay_pos;        ///< Next unread item in `replay`.
  int reads;                ///< Depth of the reads in progress (atom_payload_start()).
} typed;

static const char *const type_names[] = {
  [kAComp] = "mapping",
  [kAExcmd] = "excmd",
  [kAInsertSpan] = "insert",  // Span displays as "insert" (as composite's `atoms`).
  [kAInsert] = "insert",
  [kAJump] = "jump",
  [kAMotion] = "motion",
  [kAMouse] = "mouse",
  [kANormal] = "normal",
  [kAOperator] = "operator",
  [kAScroll] = "scroll",
  [kAVisualSpan] = "visual",  // Span displays as "visual" (as composite's `atoms`).
  [kAVisual] = "visual",
};

/// The toplevel command frame (`cur_frame` root).
static CmdFrame *root_frame(void)
{
  assert(cur_frame != NULL);
  CmdFrame *frame = cur_frame;
  while (frame->parent != NULL) {
    frame = frame->parent;
  }
  return frame;
}

/// True while a command's :norm/feedkeys("x") child executes. Its subatoms are not captured; the
/// cmd is captured as itself, so a Visual session is kept pending until that frame resolves it.
static bool is_child_frame(void)
{
  if (cur_frame == NULL || cur_frame->parent == NULL) {
    return false;
  }
  const CmdFrame *root = root_frame();
  // Excludes stuffed keys ("." payload, "x" => "dl"), they are already resolved.
  const bool fed = cur_frame->ex_normal > root->ex_normal;
  // Excludes keys fed from K_EVENT (RPC/timer): no enclosing cmd.
  return fed && !(root->keyclass & kKeySynthetic);
}

/// Frees a CmdAtom's allocated members.
void atom_free(CmdAtom *atom)
{
  XFREE_CLEAR(atom->keys);
  XFREE_CLEAR(atom->text);
  XFREE_CLEAR(atom->lhs);
  atoms_free(&atom->atoms);
  kv_destroy(atom->atoms);
}

/// Frees and removes all atoms in `v` (keeps the vector's storage).
void atoms_free(CmdAtomVec *v)
{
  while (kv_size(*v) > 0) {
    CmdAtom atom = kv_pop(*v);
    atom_free(&atom);
  }
}

#ifdef EXITFREE
void atom_free_all(void)
{
  atoms_free(&g_atoms);
  kv_destroy(g_atoms);
  // A mid-command exit (e.g. ":qa!" from an option-expr) leaves live frames with staged atoms.
  for (CmdFrame *frame = cur_frame; frame != NULL; frame = frame->parent) {
    atom_free(&frame->staged);
    XFREE_CLEAR(frame->cmdline);
  }
  atom_composite_abort();
  kv_destroy(composite.atoms);
  kv_destroy(typed.lhs);
  kv_destroy(typed.payload);
  kv_destroy(typed.replay);
  atoms_free(&vatom.atoms);
  kv_destroy(vatom.atoms);
}
#endif

/// Gets a structured spec of a normal-mode command.
CmdSpec atom_cmd_spec(const cmdarg_T *cap)
{
  // Cmd's second char is a typed operand ("fx", "ma"), not part of its name ("gJ", "iw").
  bool operand = nv_is(cap->cmdchar, NV_LANG | NV_NCH_ARG);
  return (CmdSpec){
    .regname = cap->oap->regname,
    .count = cap->count0,
    .cmd = cap->cmdchar,
    .cmd2 = operand ? NUL : cap->nchar,
    .cmdarg = operand ? cap->nchar : cap->extra_char,  // "g`a" => 'a'.
  };
}

/// Gets the user-typed cmdline of a normal-mode command (or its motion): its `CmdAtom.text`.
///   "/pat<CR>" => "pat", "d:cnext<CR>" => "cnext", "dw" => NULL
static const char *atom_cmd_text(const cmdarg_T *cap)
{
  if (cap->cmdchar == '/' || cap->cmdchar == '?') {
    return cap->searchbuf;
  }
  return (cap->cmdchar == ':' || cap->cmdchar == K_COMMAND) ? cur_frame->cmdline : NULL;
}

/// Gets the current buffer/window/cursor state.
CmdOrigin atom_origin(void)
{
  CmdOrigin origin = { .win = curwin, .pos = curwin->w_cursor,
                       .tick = buf_get_changedtick(curbuf), .undoseq = curbuf->b_u_seq_cur,
                       .maptick = maptick,
                       .mcursor = mc_mark_at(curbuf, curwin->w_cursor, 0) };
  set_bufref(&origin.buf, curbuf);
  return origin;
}

/// True if the buffer was edited. False if the buf disappeared.
bool atom_origin_changed(CmdOrigin origin)
{
  return bufref_valid(&origin.buf) && buf_get_changedtick(origin.buf.br_buf) != origin.tick;
}

/// True if the cursor moved (in original buf). False if the win or buf disappeared.
static bool atom_origin_moved(CmdOrigin origin)
{
  return bufref_valid(&origin.buf) && win_valid(origin.win)
         && origin.win->w_buffer == origin.buf.br_buf
         && !equalpos(origin.pos, origin.win->w_cursor);
}

/// Undo state of the buffer now, or 0 if the buffer disappeared.
static int atom_origin_undoseq(CmdOrigin origin)
{
  return bufref_valid(&origin.buf) ? origin.buf.br_buf->b_u_seq_cur : 0;
}

/// Calculates the atom's effects, relative to its `origin`.
static void atom_origin_diff(CmdAtom *atom)
{
  atom->changed = atom_origin_changed(atom->origin);
  atom->moved = atom_origin_moved(atom->origin);
  atom->undoseq = atom_origin_undoseq(atom->origin);
  if (!bufref_valid(&atom->origin.buf)) {
    atom->origin.pos = (pos_T){ 0 };  // Wiped its own buffer: `pos` is meaningless.
  }
}

/// Cursor position from the pending atom's start, or else `w_cursor` (if `buf` is the current
/// buffer), or else an empty position.
pos_T atom_origin_pos(buf_T *buf)
{
  CmdOrigin o = composite.origin;
  if (composite.open && o.buf.br_buf == buf && bufref_valid(&o.buf)
      && buf_get_changedtick(buf) == o.tick) {
    return o.pos;
  }
  if (buf != curwin->w_buffer || is_ctx_win(curwin)) {
    return (pos_T){ 0 };  // No meaningful cursor.
  }
  return curwin->w_cursor;
}

/// Composes a CmdSpec into `redo_keys` format.
/// @return Allocated key sequence.
static char *atom_redo_keys(CmdSpec spec)
{
  assert(!mc_replaying());  // Captured material is never re-captured.
  char *keys = redo_keys(&spec).data;
  assert(keys != NULL);  // A spec with no chars/count/reg composes to nothing.
  return keys;
}

/// Gets the pending change as a CmdAtom. Caller owns `keys`.
static CmdAtom atom_from_redo(CmdAtomType type)
{
  String keys = redo_keys(NULL);
  return (CmdAtom){ .type = type, .spec = redo_spec(), .keys = keys.data };
}

/// Gets a CmdAtom from a CmdSpec.
static CmdAtom atom_from_spec(CmdAtomType type, CmdSpec spec)
{
  return (CmdAtom){ .type = type, .spec = spec, .keys = atom_redo_keys(spec) };
}

/// Gets a user-typed cmdline (or Lua mapping-id) as a CmdAtom.
///   ":cnext<CR>" => CmdAtom{ kAExcmd, keys=":cnext<NL>", text="cnext" }
///
/// @param vis  Cmdline was entered from Visual mode.
static CmdAtom atom_from_cmdline(CmdAtomType type, cmdarg_T *ca, bool vis)
{
  const char *text = atom_cmd_text(ca);
  StringBuilder sb = KV_INITIAL_VALUE;
  if (ca->cmdchar != ':' && ca->count0 != 0) {
    // Not for ":", its count already prefilled (":.,.+1"). But "<Cmd>" needs count in the keys.
    kv_printf(sb, "%d", ca->count0);
  }
  sb_add_char(&sb, ca->cmdchar);
  if (vis && ca->cmdchar == ':') {
    sb_add_char(&sb, Ctrl_U);  // Clear the "'<,'>" prefill.
  }
  if (ca->cmdchar == K_LUA) {
    // XXX: grabs LAST luamap; latent bug if "nested" (Lua mapping calls another via ":norm")...
    kv_printf(sb, "%d", repeat_luamap);  // Lua mapping-id
  } else if (IS_SPECIAL(ca->cmdchar)) {
    sb_add_spec(&sb, text);  // <Cmd> text.
  } else {
    sb_add_lit(&sb, text, -1);  // Typed cmdline (":", "/"), interprets CTRL-V.
  }
  sb_add_char(&sb, NL);
  kv_push(sb, NUL);
  return (CmdAtom){
    .type = type,
    .spec = { .count = ca->count0, .cmd = ca->cmdchar },
    .keys = sb.items,
    .text = text != NULL ? xstrdup(text) : NULL,
  };
}

/// Gets an Ex/Lua frame as a CmdAtom: "<Cmd>…", ":…", or Lua mapping-id (K_LUA + id), plus the
/// payload it read ("ds]" getchar() => "]").
static CmdAtom atom_from_frame(cmdarg_T *ca, CmdFrame *frame)
{
  CmdAtom atom = { 0 };  // Not a Ex/Lua cmd => keys=NULL.
  if (atom_cmd_text(ca) != NULL && (ca->cmdchar == ':' || ca->cmdchar == K_COMMAND)) {
    atom = atom_from_cmdline(kAExcmd, ca, frame->visual.active);
  } else if (ca->cmdchar == K_LUA) {
    atom = atom_from_cmdline(kANormal, ca, frame->visual.active);
  }
  atom_payload_append(&atom, frame);
  return atom;
}

/// Joins the `keys` of a list of (composite) subatoms, starting at index `from`. Plain concat
/// (assumes `subatom.keys` is in `redo_keys` format).
///
/// @return Allocated keysequence, "" if empty (never NULL).
static String atoms_concat_keys(CmdAtomVec atoms, size_t from)
{
  StringBuilder keys = KV_INITIAL_VALUE;
  for (size_t i = from; i < kv_size(atoms); i++) {
    kv_concat(keys, kv_A(atoms, i).keys);
  }
  size_t len = kv_size(keys);
  kv_push(keys, NUL);
  return (String){ .data = keys.items, .size = len };
}

/// Renders a (cmd, arg, op) char for CmdAtom: key-notation for special keys, else UTF-8. NUL => "".
static char *atom_key_name(int c)
{
  if (c == NUL || c == K_LUA) {
    return xstrdup("");
  }
  if (IS_SPECIAL(c) || c < ' ') {
    // Covers <Tab>/<NL>/<CR>/<Esc> and the controls (as "<C-A>").
    return xstrdup(get_special_key_name(c, 0));
  }
  if (c == DEL) {
    return xstrdup("<Del>");  // key_names_table has K_DEL, not the ASCII byte.
  }
  char buf[MB_MAXBYTES + 1];
  buf[utf_char2bytes(c, buf)] = NUL;
  return xstrdup(buf);
}

/// Gets an atom's (allocated) event-data.
static Dict atom_dict(const CmdAtom *atom)
{
  const CmdSpec *spec = &atom->spec;
  char regname[2] = { (char)spec->regname, NUL };
  const char *force = spec->motion_force == Ctrl_V
                      ? "<C-V>" : (char[]){ (char)spec->motion_force, NUL };
  // The operator char can be a control char ("g<C-A>" counter op: CTRL-A).
  char *op = atom_key_name(spec->op);
  if (spec->op_extra != NUL) {
    char *extra = atom_key_name(spec->op_extra);
    op = xrealloc(op, strlen(op) + strlen(extra) + 1);
    strcat(op, extra);
    xfree(extra);
  }
  char *cmd = atom_key_name(spec->cmd);
  if (spec->cmd2 != NUL) {
    // Two-char command name ("gJ", "iw", "gn"): compose it.
    char *cmd2 = atom_key_name(spec->cmd2);
    cmd = xrealloc(cmd, strlen(cmd) + strlen(cmd2) + 1);
    strcat(cmd, cmd2);
    xfree(cmd2);
  }
  // Inapplicable fields are OMITTED, not defaulted.
  Dict d = ARRAY_DICT_INIT;
  char *cmdarg = atom_key_name(spec->cmdarg);
  if (cmdarg != NULL && *cmdarg != NUL) {
    PUT(d, "cmdarg", CSTR_AS_OBJ(cmdarg));
  } else {
    xfree(cmdarg);
  }
  PUT(d, "changed", BOOLEAN_OBJ(atom->changed));
  if (*cmd != NUL) {
    PUT(d, "cmd", CSTR_AS_OBJ(cmd));
  } else {
    xfree(cmd);
  }
  if (spec->count > 0) {
    PUT(d, "count", INTEGER_OBJ(spec->count));
  }
  // Note: origin is undefined for an insert-session span, its cursor effect is undefined.
  if (atom->origin.pos.lnum > 0) {
    PUT(d, "moved", BOOLEAN_OBJ(atom->moved));
    Array pos = ARRAY_DICT_INIT;
    ADD(pos, INTEGER_OBJ(atom->origin.pos.lnum));
    ADD(pos, INTEGER_OBJ(atom->origin.pos.col));
    PUT(d, "pos", ARRAY_OBJ(pos));
    PUT(d, "undoseq", INTEGER_OBJ(atom->undoseq));
  }
  // keys/lhs are RAW bytes (typeahead encoding).
  const char *keys = atom->keys != NULL ? atom->keys : "";
  if (!atom->remap) {
    PUT(d, "keys", CSTR_TO_OBJ(keys));
  }
  PUT(d, "lhs", CSTR_TO_OBJ(atom->lhs != NULL && *atom->lhs != NUL ? atom->lhs : keys));
  if (*force != NUL) {
    PUT(d, "motionforce", CSTR_TO_OBJ(force));
  }
  if (*op != NUL) {
    PUT(d, "operator", CSTR_AS_OBJ(op));
  } else {
    xfree(op);
  }
  if (spec->regname != 0) {
    PUT(d, "reg", CSTR_TO_OBJ(regname));
  }
  if (atom->text != NULL && *atom->text != NUL) {
    PUT(d, "text", CSTR_TO_OBJ(atom->text));
  }
  PUT(d, "type", CSTR_TO_OBJ(type_names[atom->type]));
  return d;
}

/// Schedules a CmdAtom event.
static void atom_emit(const CmdAtom *atom)
{
  if (!has_event(EVENT_CMDATOM)) {
    return;
  }
  CmdOrigin origin = atom->origin;
  if (origin.buf.br_buf != NULL && !bufref_valid(&origin.buf)) {
    return;  // Do not emit CmdAtom for wiped buffers (e.g. closed cmdwin, picker UI, …).
  }

  Dict data = atom_dict(atom);
  if (kv_size(atom->atoms) > 0) {
    Array atoms = ARRAY_DICT_INIT;
    for (size_t i = 0; i < kv_size(atom->atoms); i++) {
      ADD(atoms, DICT_OBJ(atom_dict(&kv_A(atom->atoms, i))));
    }
    PUT(data, "atoms", ARRAY_OBJ(atoms));
  }
  buf_T *buf = origin.buf.br_buf != NULL ? origin.buf.br_buf : curbuf;
  aucmd_defer(EVENT_CMDATOM, (char *)type_names[atom->type], NULL, AUGROUP_ALL, buf, NULL,
              &DICT_OBJ(data));
  api_free_dict(data);
}

/// Emits a CmdAtom event, or collects it as a subatom of an open scope. If `cascade` is true,
/// queues a copy for mcursor cascade. Takes ownership: `*atom` is invalid after.
///
/// Both scopes (composite, Visual session) can be open. Routed by scope kind, not depth:
/// a collecting Visual session takes the atom, its atom then lands in the composite (",v"+"d").
/// Depth would invert "v@q", where the "@q" composite opened LAST yet collects nothing.
void atom_push_raw(bool cascade, CmdAtom *atom)
{
  assert(atom->keys != NULL);
  if (atom->origin.buf.br_buf != NULL) {
    atom_origin_diff(atom);
  }
  // `composite.frame`: the command that was executing when a peek opened the composite is not part
  // of it.
  const bool collect = composite.active
                       && (cur_frame == NULL || cur_frame->id != composite.frame);
  if (atom_visual_pending()) {
    if (vatom.state & kVatomTyped) {
      // Not for kVatomFed: redo-prep must not mark the enclosing span as captured.
      atom_captures++;
    }
    if (collect) {
      composite.queued = true;
    }
    kv_push(vatom.atoms, *atom);
    vatom.frame = cur_frame != NULL ? cur_frame->id : 0;
    return;
  }
  atom_captures++;
  if (atom->type == kAVisual && kv_size(atom->atoms) > 0) {
    // The completing operator is the only subatom that could have edited.
    CmdAtom *last = &kv_A(atom->atoms, kv_size(atom->atoms) - 1);
    if (last->type == kAOperator) {
      last->changed = atom->changed;
    }
  }
  if (cascade) {
    CmdAtom copy = *atom;
    copy.keys = xstrdup(atom->keys);
    copy.text = NULL;  // replay (mc_execute()) reads only type/keys/remap: not the text,
    copy.lhs = NULL;   // nor the label,
    copy.atoms = (CmdAtomVec)KV_INITIAL_VALUE;  // nor the decomposition
    kv_push(g_atoms, copy);
    if (collect) {
      composite.queued = true;
    }
  }
  if (collect) {
    kv_push(composite.atoms, *atom);
  } else {
    if (atom->type != kAInsertSpan) {
      // Spans are cascade-internal; only emit the whole session (kAInsert).
      atom_emit(atom);
    }
    atom_free(atom);
  }
}

/// Pushes an atom (emit + maybe cascade), or drops it if replay/Visual/internal-op already
/// in-progress.
static void atom_push(bool cascade, CmdAtom *atom)
{
  if (atom_blocked()) {
    atom_free(atom);
    return;
  }
  atom_push_raw(cascade && mc_buf_has_cursors(curbuf), atom);
}

/// Stages an atom built before its command executes (do_pending_operator() prep-exempt, Visual
/// ops), in the command's frame; pushed at frame end, once `changed` is known.
static void atom_stage_set(CmdAtom *atom)
{
  assert(cur_frame != NULL);
  assert(!atom_staged());  // One stage per frame: a second would discard a captured command.
  atom_free(&cur_frame->staged);
  if (atom_blocked()) {
    // Now, not at flush: drop the atom of an internal operator (atom_suppress()).
    atom_free(atom);
    return;
  }
  assert(atom->keys != NULL);
  cur_frame->staged = *atom;
}

/// True if an atom is staged for the current command (frame).
static bool atom_staged(void)
{
  return cur_frame != NULL && cur_frame->staged.keys != NULL;
}

/// Pushes the frame's staged atom (no-op if none).
static void atom_stage_flush(CmdFrame *frame)
{
  if (frame->staged.keys == NULL) {
    return;
  }
  // Staged cmds are edits: cascade. Except if no keys (void Visual), already-cascaded as spans, or
  // a global op ("zq").
  bool cascade = *frame->staged.keys != NUL && !frame->staged.cascaded
                 && global_ops == frame->global_ops;
  atom_push(cascade, &frame->staged);
  frame->staged = (CmdAtom){ 0 };
}

/// The composite's trigger: its LHS plus the keys typed while it ran, i.e. the user "intention".
/// @return Allocated.
static char *atom_composite_lhs(void)
{
  StringBuilder keys = KV_INITIAL_VALUE;
  kv_concat(keys, composite.lhs);
  kv_concat_len(keys, (char *)typed.lhs.items + typed.map_start,
                kv_size(typed.lhs) - typed.map_start);
  kv_push(keys, NUL);
  return keys.items;
}

/// Queues an internal-only (no emit) atom for mcursor cascade.
void atom_lhs_replay_queue(void)
{
  kv_push(g_atoms, ((CmdAtom){ .type = kAComp, .keys = atom_composite_lhs(), .remap = true,
                               .origin = composite.origin }));
}

/// True if the composite should NOT LHS-replay (see `composite.queued`).
bool atom_composite_queued(void)
{
  return composite.queued;
}

/// True while a composite is collecting subatoms.
bool atom_composite_active(void)
{
  return composite.active;
}

/// Labels a composite, without necessarily starting to "collect" (active=false).
static void atom_composite_label(const char *lhs, size_t len)
{
  len = MIN(len, sizeof(composite.lhs) - 1);
  memcpy(composite.lhs, lhs, len);
  composite.lhs[len] = NUL;
}

/// Starts collecting subatoms.
///
/// @param lhs  Label. NULL: keep the (deferred) label.
/// @param len  Length of `lhs`.
static void atom_composite_start(const char *lhs, size_t len)
{
  if (lhs != NULL) {
    atom_composite_label(lhs, len);
  }
  composite.active = true;
  composite.queued = false;
  composite.lossy = false;
  composite.frame = 0;
}

/// Emits the composite atom with its collected subatoms (`CmdAtom.atoms`).
///
///      :nnoremap gj i<C-J><Esc>k$
///      "gj" => CmdAtom{ .lhs="gj", .keys="1i<NL><Esc>k$", kAComp }
static void atom_composite_end(void)
{
  composite.macro = false;  // "@x" capture ends with its composite.
  if (!composite.active) {
    return;
  }
  // LHS-replay when the capture is lossy, or captured nothing (Ex/Lua edits).
  const bool remap = composite.lossy || kv_size(composite.atoms) == 0;
  char *lhs = atom_composite_lhs();
  composite.lhs[0] = NUL;
  composite.active = false;
  CmdAtom atom;
  if (kv_size(composite.atoms) == 1) {
    // Single subatom (simple mapping). "Unwrap" it: a motion mapping reports kAMotion, not kAComp.
    atom = kv_pop(composite.atoms);
    xfree(atom.lhs);
    atom.lhs = lhs;
    atom.remap = remap;
  } else {
    // Zero subatoms (captured nothing (Ex/Lua, no-op); still a user action, identified by `lhs`),
    // or multiple subatoms.
    atom = (CmdAtom){ .type = kAComp, .keys = atoms_concat_keys(composite.atoms, 0).data,
                      .lhs = lhs, .remap = remap, .origin = composite.origin };
    atom_origin_diff(&atom);
    atom.atoms = composite.atoms;  // Subatoms.
    composite.atoms = (CmdAtomVec)KV_INITIAL_VALUE;  // Reset.
  }
  atom_emit(&atom);
  atom_free(&atom);
}

/// Discards the pending atom and its subatoms: error/interrupt voided it (but the continuation
/// keys, typeahead/stuff, were flushed).
void atom_composite_abort(void)
{
  composite.macro = false;
  composite.lhs[0] = NUL;
  composite.active = false;
  atoms_free(&composite.atoms);
  composite.open = false;
}

/// Entering :terminal mode resolves (ends) the pending atom. Terminal keys are never captured.
void atom_term_enter(void)
{
  if (!mc_replaying()) {
    atom_composite_end();
    composite.open = false;
  }
}

/// True if the just-executed command is user input. Excludes re-execution of captured
/// material: "@r" (unless composite.macro), ":normal", cascade replays.
bool atom_is_user_cmd(void)
{
  // reg_executing is already reset for a macro's LAST command (its trailing "x" stuffs "dl").
  return !mc_replaying()
         && ((reg_executing == 0 && !pending_end_reg_executing) || composite.macro)
         && ex_normal_busy == 0;
}

/// Like atom_is_user_cmd(), for sampling before a command consumes its keys.
/// - typed "i", mapped "gj" => true
/// - "." (stuffed redo), "@r", feedkeys() without "t" => false
static bool atom_is_user_input(void)
{
  // An open composite is user input even after its keys were consumed (":nnoremap ,i i").
  return KeyTyped || (atom_is_user_cmd() && atom_composite_active());
}

/// Suppresses atom pushes. For internal operators.
void atom_suppress(bool suppress)
{
  atom_suppressed = suppress;
}

/// Block atom pushes if: cascade in-progress, or internal op is executing.
static bool atom_blocked(void)
{
  return mc_replaying() || atom_suppressed;
}

/// Decides if the command is capturable.
static bool atom_capturable(bool consumers, bool keytyped)
{
  return consumers && atom_is_user_cmd() && (keytyped || atom_composite_active());
}

/// True if anything consumes atoms from `curbuf`. For performance: skip capture if no consumers.
static bool atom_buf_has_consumers(void)
{
  return mc_buf_has_cursors(curbuf) || has_event(EVENT_CMDATOM);
}

/// Classifies key/command `cmd`. arg/arg2 are its argument chars, for commands like g; or g`a.
///
/// @return  kKeyXx flags, or 0 for an ordinary key.
unsigned atom_key_class(int cmd, int arg, int arg2)
{
  switch (cmd) {
  case K_EVENT:
  case K_IGNORE:
    return kKeyOpaque | kKeySynthetic;
  case K_COMMAND:
  case K_LUA:
    return kKeyOpaque;
  case '/':
  case '?':
  case ':':
  case '!':
    return kKeyPayload;
  case Ctrl_D:
  case Ctrl_U:
    return kKeyScrollMove | kKeyInsFlush;
  case Ctrl_F:
  case Ctrl_B:
    return kKeyScrollMove;
  case Ctrl_E:
  case Ctrl_Y:
    return kKeyScrollView;
  case Ctrl_T:
    return kKeyInsFlush;
  // Multiplexed: one nv_cmds entry => many commands. Classified by char 2, not NV_MOTION/….
  case 'g':
    if (arg == '\'' || arg == '`') {
      return atom_key_class(arg, arg2, NUL);  // "g'x", "g`x": like "'x", "`x".
    }
    if (strchr(";,go", arg) != NULL) {
      return kKeyJump;
    }
    return strchr("jk0^$_meEM*#", arg) != NULL ? kKeyMotion : 0;
  case '[':
  case ']':
    if (arg == 'C') {
      return kKeyJump;  // "]C"/"[C": jump to the next/previous cursor
    }
    return strchr("[](){}mMcsz#*/", arg) != NULL ? kKeyMotion : 0;
  case 'z':
    return (arg == 'j' || arg == 'k') ? kKeyMotion : 0;
  case '\'':
  case '`':
    // kCtxVisual|kCtxMarks and '( '{ etc. are cursor-relative; others are absolute.
    return arg != NUL && strchr("<>[].^(){}", arg) != NULL ? kKeyMotion : kKeyJump;
  case K_DOWN:
  case K_END:
  case K_HOME:
  case K_LEFT:
  case K_RIGHT:
  case K_UP:
    return kKeyMotion | kKeyInsFlush;
  case Ctrl_G:
  case Ctrl_H:
  case Ctrl_R:  // "<C-R>x" (insert_reg()): reads per-cursor registers.
  case Ctrl_W:
  case K_BS:
  case K_DEL:
  case K_S_LEFT:
  case K_S_RIGHT:
    return kKeyInsFlush;
  case K_LEFTMOUSE:
  case K_LEFTMOUSE_NM:
  case K_MIDDLEMOUSE:
  case K_RIGHTMOUSE:
  case K_X1MOUSE:
  case K_X2MOUSE:
    return kKeyMouse;
  case K_MOUSEDOWN:   // <ScrollWheelUp>
  case K_MOUSEUP:     // <ScrollWheelDown>
  case K_MOUSELEFT:
  case K_MOUSERIGHT:
    return kKeyScrollView;
  default:
    return 0;
  }
}

/// Captures an accepted ":" or "<Cmd>" cmdline payload.
void atom_cmdline_set(int firstc, const char *line, size_t len)
{
  // Not for nested cmdlines (":norm", macros), nor with no command executing.
  if (cur_frame == NULL || !atom_is_user_cmd()) {
    return;
  }
  // Not ":put ." => "<Cmd>put _" translation.
  if (cur_frame->cmdline == NULL && (firstc == ':' || firstc == K_COMMAND)) {
    cur_frame->cmdline = xmemdupz(line, len);
  }
}

/// Gets the cmdline captured by atom_cmdline_set() for the executing cmd. NULL: none.
const char *atom_cmdline_get(void)
  FUNC_ATTR_PURE
{
  return cur_frame != NULL ? cur_frame->cmdline : NULL;
}

/// Appends a payload item to the executing cmd's payload slice (see atom_payload_start()).
///
/// @param kind  '=': `val` is the result. '!': canceled. '?': not captured.
static void payload_add(char kind, const char *val)
{
  kv_concat_len(typed.payload, ((char[]){ (char)K_SPECIAL, (char)KS_EXTRA, KE_INPUT, kind }), 4);
  char *enc = val != NULL ? vim_strsave_escape_ks((char *)val) : NULL;
  for (const char *p = enc; p != NULL && *p != NUL; p++) {
    if ((uint8_t)(*p) == K_SPECIAL) {
      kv_concat_len(typed.payload, p, 3);
      p += 2;
      continue;
    }
    if (*p == NL || *p == Ctrl_V) {
      kv_push(typed.payload, Ctrl_V);
    }
    kv_push(typed.payload, *p);
  }
  xfree(enc);
  kv_push(typed.payload, NL);
}

/// Moves the payload at the head of the typeahead to the executing cmd, whose reads get their
/// results from it (atom_payload_start()). Dropped if no cmd is executing.
void atom_payload_load(void)
{
  typeahead_take_payload(cur_frame != NULL ? &typed.replay : NULL);
}

/// Starts a read (getchar(), input(), prompt, continuation line) by the executing cmd. Its result
/// (not the keys that produced it) is the cmd's payload: an item in `CmdAtom.keys` and redo, which
/// follows the cmd's keys:
///
///     K_INPUT {kind} {result} NL
///
/// - `kind`: '=' result, '!' canceled, '?' not captured (inputsecret(): the read asks again).
/// - `result`: typeahead encoding, CTRL-V precedes NL and CTRL-V.
///
/// On replay ("." or `CmdAtom.keys`) each read gets its result instead of reading the typeahead.
/// A cmd's unread payload is dropped when it ends.
///
/// @param advance    false: only peek the result, without atom_payload_end().
/// @param[out] val   Replayed result, allocated. NULL: canceled.
///
/// @return  true if the result is replayed. Else the caller reads, then calls atom_payload_end().
bool atom_payload_start(bool advance, char **val)
{
  *val = NULL;
  if (cur_frame == NULL) {
    return false;
  }
  atom_payload_load();
  if (expr_map_lock > 0) {  // Input read during expr EVALUATION is not payload.
    return false;
  }
  const char *item = typed.replay.items + typed.replay_pos;
  const size_t size = kv_size(typed.replay) - typed.replay_pos;
  // Nested in a read: not payload, the result of that read is.
  if (typed.reads > 0 || size == 0) {
    typed.reads += advance;
    return false;
  }

  const char kind = item[3];
  char *res = xmalloc(size);
  size_t reslen = 0;
  size_t len = 4;
  for (; item[len] != NL; len++) {
    if ((uint8_t)item[len] == K_SPECIAL) {
      res[reslen++] = item[len++];
      res[reslen++] = item[len++];
    } else if (item[len] == Ctrl_V) {
      len++;
    }
    res[reslen++] = item[len];
  }
  res[reslen] = NUL;
  len++;
  if (advance) {
    if (kind != '?' && !mc_replaying()) {
      kv_concat_len(typed.payload, item, len);  // The replayed cmd is repeatable too.
    }
    typed.replay_pos += len;
  }
  if (kind == '=') {
    vim_unescape_ks(res);
    *val = res;
  } else {
    xfree(res);
  }
  typed.reads += advance && kind == '?';
  return kind != '?';
}

/// Ends the read started by atom_payload_start().
///
/// @param val       Result of the read. NULL: none.
/// @param canceled  Without a result, the read is replayed as canceled; else it is not captured.
void atom_payload_end(const char *val, bool canceled)
{
  if (cur_frame == NULL || expr_map_lock > 0 || --typed.reads > 0 || mc_replaying()) {
    return;
  }
  if (cmdline_star > 0) {  // inputsecret()
    payload_add('?', NULL);
  } else if (val != NULL) {
    payload_add('=', val);
  } else if (canceled) {
    payload_add('!', NULL);
  }
}

/// Drains the CmdFrame's payload slice to `CmdAtom.keys`.
static void atom_payload_append(CmdAtom *atom, CmdFrame *frame)
{
  size_t plen = kv_size(typed.payload) - frame->payload_start;
  if (plen == 0 || atom->keys == NULL) {
    return;
  }
  size_t klen = strlen(atom->keys);
  atom->keys = xrealloc(atom->keys, klen + plen + 1);
  memcpy(atom->keys + klen, typed.payload.items + frame->payload_start, plen);
  atom->keys[klen + plen] = NUL;
  kv_size(typed.payload) = frame->payload_start;
}

/// Appends the CmdFrame's payload slice to its redo (so dot-repeat "." does not re-prompt) and its
/// staged atom, and empties it. Affects atom_from_redo().
void atom_payload_redo(void)
{
  CmdFrame *frame = cur_frame;
  if (frame == NULL || kv_size(typed.payload) == frame->payload_start
      || root_frame()->redo_frame != frame->id) {  // This frame's redobuf is not the atom.
    return;
  }
  redo_append_str(typed.payload.items + frame->payload_start,
                  (ptrdiff_t)(kv_size(typed.payload) - frame->payload_start));
  if (frame->staged.keys != NULL && *frame->staged.keys != NUL) {
    atom_payload_append(&frame->staged, frame);  // Visual "g@".
  }
  kv_size(typed.payload) = frame->payload_start;
}

/// Collects a typed key (gotchars()) into the composite's `lhs`.
void atom_typed_add(const uint8_t *chars, size_t len)
{
  if (mc_replaying()
      // Skip inputsecret(), to avoid leaking a password e.g. if a plugin logs `CmdAtom.keys`.
      || cmdline_star > 0) {
    return;
  }
  if (len == 3 && chars[0] == K_SPECIAL
      && (atom_key_class(TERMCAP2KEY(chars[1], chars[2]), NUL, NUL) & kKeySynthetic)) {
    return;  // Not user input: K_IGNORE from a mapping resolved during peek/K_EVENT/…
  }
  if (atom_composite_active()) {
    kv_concat_len(typed.lhs, chars, len);
  }
}

/// Undoes atom_typed_add() for the last `len` bytes: a key that was read is being re-queued
/// into typeahead and will be collected again (ungetchars()).
void atom_typed_del(size_t len)
{
  if (mc_replaying()) {
    return;
  }
  if (atom_composite_active()) {
    kv_size(typed.lhs) -= MIN(len, kv_size(typed.lhs));
  }
}

/// Indicates the running cmd replayed redo (".").
void atom_did_redo(void)
{
  redos++;
}

/// Indicates the running cmd already "applied" to all cursors. E.g.: undo, "g CTRL-A", "Q" itself.
void atom_did_global_op(void)
{
  if (!mc_replaying()) {
    global_ops++;
    composite.queued = true;  // Already applied at every cursor: no LHS-replay.
  }
}

/// Applies "q=" change to the current command, and later moves.
void atom_follow_changed(void)
{
  if (mc_replaying()) {
    return;
  }
  for (CmdFrame *frame = cur_frame; frame != NULL; frame = frame->parent) {
    if (!atom_origin_moved(frame->origin)) {
      frame->follow = mc_following();
    } else if (composite.follow == kNone) {
      composite.follow = frame->follow ? kTrue : kFalse;
    }
  }
}

/// Declares that the current frame prepped redo. Not for nested frames (":norm").
void atom_redo_prepped(void)
{
  if (atom_is_user_cmd()) {
    root_frame()->redo_frame = cur_frame->id;
  }
}

/// Redo-prep was canceled (aborted operation).
void atom_redo_cancel(void)
{
  root_frame()->redo_frame = 0;
}

/// Starts accumulating a composite for a macro's commands, labeled "@x".
void atom_macro_start(int regname)
{
  if (atom_is_user_input()) {
    composite.macro = true;
    if (!atom_composite_active()) {
      // The macro's commands collapse into one "@x"-labeled atom.
      char lhs[3] = { '@', (char)regname, NUL };
      atom_composite_start(lhs, 2);
    }
  }
}

/// Starts accumulating composite for a cmd that stuffs its translation ("x" => "dl", "." => redo).
void atom_stuff_start(const cmdarg_T *cap)
{
  // Not while another composite collects: a mapping's own label wins ("nnoremap <F6> xw").
  if (mc_replaying() || atom_composite_active() || !atom_is_user_input()) {
    return;
  }
  char *lhs = atom_redo_keys(atom_cmd_spec(cap));
  atom_composite_start(lhs, strlen(lhs));
  xfree(lhs);
}

/// Starts a composite for a mapping resolved from typed keys.
///
/// @param peeked  The executing command did not consume the mapping's keys.
void atom_map_start(const char *lhs, size_t len, bool peeked)
{
  if (mc_replaying() || reg_executing != 0 || ex_normal_busy != 0) {
    return;
  }
  if (!(State & MODE_NORMAL)) {
    // Label the (potential, deferred) composite but don't start collecting (!MODE_NORMAL).
    atom_composite_label(lhs, len);
    return;
  }
  if (atom_composite_active()) {
    if (get_real_state() == MODE_OP_PENDING) {
      // The pending operator's own composite ("gr" <expr> mapping => "g@") absorbs its operand.
      return;
    }
    // Mapping resolved from another's trailing prefix ("nmap x j," + "nnoremap ,w w"): end the
    // pending composite, so each `lhs` owns only the keys it produced.
    typed.map_start = kv_size(typed.lhs);
    atom_composite_end();
  }
  const char *op = get_vim_var_str(VV_OP);  // v:operator
  if (get_real_state() == MODE_OP_PENDING && *op != NUL) {
    // Op-pending mapping (:omap) continues the operator (vim-sneak "dz(b").
    assert(lhs[len] == NUL);
    char *full = concat_str(op, lhs);
    atom_composite_start(full, strlen(full));
    xfree(full);
    typed.map_start = kv_size(typed.lhs);
    return;
  }
  atom_composite_start(lhs, len);
  if (peeked && cur_frame != NULL) {
    composite.frame = cur_frame->id;
  }
  typed.map_start = kv_size(typed.lhs);
}

/// Discards the pending visual atom. Not a lifecycle end: also runs before a session starts, and
/// when a selection is consumed by a non-operator.
void atom_visual_reset(void)
{
  vatom.state = kVatomNone;
  atoms_free(&vatom.atoms);
  vatom.origin = (CmdOrigin){ 0 };
  vatom.frame = 0;
  vatom.done = 0;
  mc_vsel_clear();
}

/// Visual atom is pending. A void session still accumulates, for the `lhs` label.
static bool atom_visual_pending(void)
{
  return vatom.state != kVatomNone;
}

/// True if the selection started as user input, or received typed input (`maptick`).
static bool atom_visual_typed(void)
{
  return atom_visual_pending()
         && ((vatom.state & kVatomTyped) || maptick != vatom.origin.maptick);
}

/// Pending Visual atom is replayable (not voided).
bool atom_visual_replayable(void)
{
  return atom_visual_pending() && !(vatom.state & kVatomVoid);
}

/// Pending Visual atom's keys can redo: replayable, and no "gv".
bool atom_visual_redoable(void)
{
  if (!atom_visual_replayable()) {
    return false;
  }
  for (size_t i = 0; i < kv_size(vatom.atoms); i++) {
    const CmdSpec spec = kv_A(vatom.atoms, i).spec;
    if (spec.cmd == 'g' && spec.cmd2 == 'v') {
      return false;  // Found "gv" subatom.
    }
  }
  return true;
}

/// The pending visual atom's uncascaded "tail" (allocates `keys`, NULL if inactive/void).
/// Replaying produces the per-cursor selection. Prefixed with "gv" if a span cascaded.
CmdAtom atom_visual_span(void)
{
  CmdAtom span = { .type = kAVisualSpan, .origin = vatom.origin };
  if (!atom_visual_replayable()) {
    return span;
  }
  String tail = atoms_concat_keys(vatom.atoms, vatom.done);
  if (vatom.done == 0) {
    span.keys = tail.data;
    return span;
  }

  // Prefix with "gv".
  StringBuilder keys = KV_INITIAL_VALUE;
  kv_concat(keys, "gv");
  kv_concat_len(keys, tail.data, tail.size);
  kv_push(keys, NUL);
  api_free_string(tail);
  span.keys = keys.items;
  return span;
}

/// Cascades the Visual session's uncascaded subatoms as a span, if one of them edited the buffer.
///
/// The session's own atom must not cascade again (`CmdAtom.cascaded`). Pure selection keys stay
/// pending; the dry-run previews them (mc_vsel_refresh).
static void atom_visual_span_flush(void)
{
  if (vatom.done >= kv_size(vatom.atoms) || !atom_visual_replayable() || !atom_visual_typed()
      || !mc_buf_has_cursors(curbuf)) {
    return;
  }
  bool edited = false;
  for (size_t i = vatom.done; i < kv_size(vatom.atoms); i++) {
    assert(kv_A(vatom.atoms, i).type != kAOperator);  // Only atom_push_raw() computes `changed`.
    edited |= kv_A(vatom.atoms, i).changed;
  }
  if (!edited) {
    return;
  }
  CmdAtom span = atom_visual_span();
  vatom.done = kv_size(vatom.atoms);
  kv_push(g_atoms, span);
}

/// Ends the pending visual atom, appends `suffix`, and stages it. Or discards if unreplayable.
///
/// @param suffix  Owned.
/// @param spec  The completing operator, or NULL (Ex/Lua cmd, or ESC).
/// @param redoable  Prep redo. Unreplayable (or "gv") selection preps "1v" + op (fixed-size
///                  visual-repeat). Without `spec`, only if the session edited.
/// @return  True if the redo was prepped.
static bool atom_visual_end_suffix(char *suffix, const CmdSpec *spec, bool redoable)
{
  if (mc_replaying() || atom_suppressed) {  // Replay, or internal op applied during another cmd.
    xfree(suffix);
    return false;
  }
  const CmdOrigin origin = vatom.origin;  // atom_visual_reset() clears the session.
  const bool replayable = suffix != NULL && atom_visual_replayable();
  String v = replayable ? atoms_concat_keys(vatom.atoms, 0) : (String)STRING_INIT;
  // Redo: the collected keys, else "1v" fallback. The tail (reg/count/op) comes from the suffix:
  // prep/atom cannot diverge, and suffixes inexpressible as spec ("r<C-V><CR>") stay replayable.
  const bool user = atom_is_user_cmd() && atom_visual_typed();
  if (spec == NULL) {
    // Edited by Ex/Lua: redo is the emitted atom, so that "." repeats what cascades.
    // Decide "edited" by undo state, not b:changedtick (changes on ":write").
    redoable = redoable && replayable && user && atom_origin_undoseq(origin) != origin.undoseq
               && curbuf == origin.buf.br_buf && global_ops == cur_frame->global_ops
               && redos == cur_frame->redos;  // ":normal ." keeps the redo that it repeated.
  }
  const bool prepped = redoable && suffix != NULL
                       && (replayable || (spec != NULL && spec->op != NUL));

  if (prepped) {
    const bool redo_keys = atom_visual_redoable();
    prep_redo_visual(redo_keys ? v.data : "1v", redo_keys ? v.size : 2, (CmdSpec){ 0 });
    redo_append_str(suffix, -1);
  }

  if (is_child_frame()) {
    xfree(v.data);
    xfree(suffix);
    // Keep the session pending (no atom_visual_reset()), let the enclosing frame resolve it. #41956
    return prepped;
  }

  if (!replayable) {
    // A poisoned selection is still a user action: emit it with lhs + empty keys, like a mapping
    // whose commands captured nothing (atom_composite_end()).
    bool emit = (vatom.state & kVatomVoid) && atom_visual_typed() && spec != NULL
                && suffix != NULL && atom_is_user_cmd();
    char *label = NULL;
    if (emit) {
      String collected = atoms_concat_keys(vatom.atoms, 0);
      label = xrealloc(collected.data, collected.size + strlen(suffix) + 1);
      STRCPY(label + collected.size, suffix);
    }
    xfree(suffix);
    atom_visual_reset();  // End the session before staging.
    if (emit) {
      atom_stage_set(&(CmdAtom){ .type = kAVisual, .spec = *spec, .keys = xstrdup(""),
                                 .lhs = label, .origin = origin });
    }
    return prepped;
  }

  if (!user) {
    // Internal input (":norm! vjd", fed keys): the redo prep above is the only effect; no emit.
    xfree(v.data);
    xfree(suffix);
    atom_visual_reset();
    return prepped;
  }

  //
  // Typed, replayable session: stage its Visual atom. Ends the session.
  //
  char *keys = xrealloc(v.data, v.size + strlen(suffix) + 1);
  STRCPY(keys + v.size, suffix);
  CmdAtom atom = {
    .type = kAVisual,
    // The completing operator's fields; per-command counts/registers are
    // embedded in `keys` (and decomposed in `atoms`).
    .spec = spec != NULL ? *spec : (CmdSpec){ 0 },
    .keys = keys,
    .origin = origin,
  };
  if (spec != NULL) {
    kv_push(vatom.atoms, ((CmdAtom){ .type = kAOperator, .spec = *spec, .keys = suffix,
                                     .origin = cur_frame->origin }));
  } else {
    xfree(suffix);
  }
  atom.cascaded = vatom.done > 0;
  if (atom.cascaded && vatom.done < kv_size(vatom.atoms)) {
    // Spans cascaded the selection's edits. This last one completes it (the operator).
    kv_push(g_atoms, atom_visual_span());
  }
  atom.atoms = vatom.atoms;
  vatom.atoms = (CmdAtomVec)KV_INITIAL_VALUE;
  atom_visual_reset();
  atom_stage_set(&atom);
  return prepped;
}

/// Ends the pending visual atom with the operator `spec` ("viwee" + "x").
///
/// @return  True if redo was prepped.
bool atom_visual_end(CmdSpec spec, bool redoable)
{
  if (mc_replaying()) {
    return false;
  }
  return atom_visual_end_suffix(atom_redo_keys(spec), &spec, redoable);
}

/// Captures a pending operator's atom and preps its redo, before it executes. Prep-exempt commands
/// (yank without cpo-y, "D", folds) build no redo, so atom_cmd_end() cannot derive their atom from
/// redobuff; reconstruct it here (staged).
///
/// Not captured (prep only):
/// - OP_CHANGE/OP_INSERT/OP_APPEND (the insert session is the atom)
/// - motions with an interactively-typed payload (search, Ex, Lua)
///
/// @param redo_yank  True when a yank builds a redo ("y" in 'cpoptions', not a GUI yank).
void atom_capture_op(oparg_T *oap, cmdarg_T *cap, bool redo_yank)
{
  const bool redoable = op_redoable(oap->op_type, redo_yank);
  bool ins_op = oap->op_type == OP_CHANGE || oap->op_type == OP_INSERT
                || oap->op_type == OP_APPEND;
  bool payload_motion = cap->cmdchar >= 0x100
                        || (cap->cmdchar != NUL && strchr("/?:!", cap->cmdchar) != NULL);
  bool excmd = cap->cmdchar == ':' || cap->cmdchar == K_COMMAND;
  if (!ins_op && !payload_motion) {
    bool prep_exempt = !redoable || cap->cmdchar == 'D';
    CmdSpec spec = {
      .regname = oap->regname, .count = cap->count0,
      .op = get_op_char(oap->op_type), .op_extra = get_extra_op_char(oap->op_type),
    };
    if (prep_exempt && (!Visual.active || oap->motion_force)) {
      // Only capture _user_ input.
      if (atom_capturable(atom_buf_has_consumers(), KeyTyped)) {
        // Cmd's second char is a typed operand ("fx", "ma"), not part of its name ("gJ", "iw").
        bool operand = nv_is(cap->cmdchar, NV_LANG | NV_NCH_ARG);
        spec.motion_force = oap->motion_force;
        spec.cmd = cap->cmdchar;
        spec.cmd2 = operand ? NUL : cap->nchar;
        spec.cmdarg = operand ? cap->nchar : NUL;
        CmdAtom op_atom = atom_from_spec(kAOperator, spec);
        op_atom.origin = cur_frame->origin;
        atom_stage_set(&op_atom);
      }
    } else if (!Visual.active || oap->motion_force) {
      // Prepped: atom_cmd_end() derives the atom from redobuff.
    } else if (oap->op_type == OP_REPLACE && cap->nchar <= 0) {
      // Visual "r<C-V><CR>": `spec.cmdarg` cannot represent the sentinel (REPLACE_CR_NCHAR), so
      // hand-compose the literal suffix keys.
      char suffix[4] = { 'r', Ctrl_V, cap->nchar == REPLACE_CR_NCHAR ? CAR : NL, NUL };
      atom_visual_end_suffix(xstrdup(suffix), &spec, redoable);
    } else {
      // Visual-mode op: complete the accumulated visual atom with the operator keys.
      spec.cmdarg = oap->op_type == OP_REPLACE ? cap->nchar : NUL;
      if ((oap->op_type == OP_NR_ADD || oap->op_type == OP_NR_SUB) && cap->arg) {
        // g<C-A>: the "g" variant is distinguished by cap->arg, not the op char: compose it back.
        spec.op_extra = spec.op;
        spec.op = 'g';
      }
      atom_visual_end(spec, redoable);
    }
  }

  // The prep decision. Runs after the capture above: a self-selecting op's prep overrides the
  // equal-size fallback the visual end may have prepped ("dgn").
  if (redoable && cap->cmdchar != 'D'
      && ((!Visual.active || oap->motion_force)
          // Also redo Operator-pending Visual mode mappings.
          || excmd || cap->cmdchar == K_LUA)) {
    prep_redo(true, false, (CmdSpec){
      .regname = oap->regname, .count = cap->count0,
      .op = get_op_char(oap->op_type), .op_extra = get_extra_op_char(oap->op_type),
      .motion_force = oap->motion_force, .cmd = cap->cmdchar, .cmd2 = cap->nchar,
    });
    if (cap->cmdchar == '/' || cap->cmdchar == '?') {     // was a search
      // If 'cpoptions' does not contain 'r', insert the search pattern to really repeat the
      // same command.
      if (vim_strchr(p_cpo, kCpoRedo) == NULL) {
        redo_append_lit(cap->searchbuf, -1);
      }
      redo_append_str(S_LEN(NL_STR));
    } else if (excmd) {
      // do_cmdline() has stored the first typed line in "repeat_cmdline", NULL if several lines
      // were typed: then the captured cmdline, followed by its continuation lines (payload).
      const char *line = repeat_cmdline != NULL ? repeat_cmdline : atom_cmd_text(cap);
      if (line == NULL) {
        redo_new((CmdSpec){ 0 });
      } else {
        if (cap->cmdchar == ':') {
          redo_append_lit(line, -1);
        } else {
          redo_append_spec(line);
        }
        redo_append_str(S_LEN(NL_STR));
        XFREE_CLEAR(repeat_cmdline);
      }
    } else if (cap->cmdchar == K_LUA) {
      char lua_id[NUMBUFLEN];  // Lua mapping-id
      redo_append_str(lua_id, snprintf(lua_id, sizeof(lua_id), "%d", repeat_luamap));
      redo_append_str(S_LEN(NL_STR));
    }
  } else if (Visual.active && redoable && oap->motion_force == NUL) {
    if (op_self_select(cap)) {
      prep_redo(true, false, (CmdSpec){
        .regname = oap->regname, .count = cap->count0,
        .op = get_op_char(oap->op_type), .op_extra = get_extra_op_char(oap->op_type),
        .motion_force = oap->motion_force, .cmd = cap->cmdchar, .cmd2 = cap->nchar,
      });
    } else if (ins_op && !excmd && cap->cmdchar != K_LUA) {
      // Visual-entered Insert: redo body opens with the selection's captured keys; appends the
      // op+text+<Esc>. Unreplayable (void, "gv") selection falls back to "1v" (fixed-size reselect).
      // (Ex/Lua-motion selections were already prepped above, as the motion's keys.)
      char *v = atom_visual_redoable() ? atom_visual_span().keys : NULL;
      prep_redo_visual(v != NULL ? v : "1v", v != NULL ? strlen(v) : 2, (CmdSpec){
        .regname = oap->regname,
        .op = get_op_char(oap->op_type), .op_extra = get_extra_op_char(oap->op_type),
      });
      xfree(v);
    }
  }

  // The motion's payload (":omap"/Lua that reads getchar(), like vim-sneak) belongs to redo.
  atom_payload_redo();
}

/// Delimits an insert-session, called before its edit(). The session either insert-cascades (spans
/// replay at every cursor) or is captured whole at <Esc>.
///
/// No insert-cascade when:
/// - Count is given ("[count]i…").
/// - Replace mode (R, gR, r<CR>, gr): continuation spans re-enter with "i".
/// - Blockwise ("1vI", CTRL-V+"jc").
/// - Entered from Visual without captured keys, or by Ex/Lua motion that read input: unreplayable.
///
/// @param cmd     Entry command char, edit()-style ('i', 'a', 'R', 'v' = gr, …).
/// @param count   Count given to the entry command.
/// @param vis     How the session was entered from Visual mode.
/// @param vblock  The Visual selection was blockwise.
InsSession atom_ins_start(int cmd, long count, VisualIns vis, bool vblock)
{
  InsSession session = {
    .typed = atom_is_user_input(),  // Sampled before the session.
    .vis = vis,
    // A consumed selection opens the redo body, so the atom starts where the selection did.
    // Else the CmdFrame origin, from before the entry moved the cursor (a/A/…).
    .origin = vis == kVInsKeys ? vatom.origin : cur_frame->origin,
  };

  if (vis != kVInsNone && !mc_replaying() && !is_child_frame()) {
    if (vis == kVInsOther && atom_visual_replayable() && !atom_visual_redoable()) {
      session.vsel = atom_visual_span().keys;
      session.origin = vatom.origin;
    }
    if (vis == kVInsKeys || session.vsel != NULL) {
      // Internal keys (":norm", scheduled feedkeys) are not user-input.
      // But a Visual-mode operator mapping ("xnoremap c c") is user-input. #41605
      session.typed = atom_visual_replayable() && atom_visual_typed();
    }
    // The selection is consumed: already in the redo body. Also clears selection display.
    atom_visual_reset();
  }

  bool repl = cmd == 'R' || cmd == 'V' || cmd == 'r' || cmd == 'v';
  bool reexec = vis == kVInsNone || vis == kVInsKeys || session.vsel != NULL
                || (vis == kVInsMotion && kv_size(typed.payload) == cur_frame->payload_start);
  mc_ins_cascade_start(session.typed && count <= 1 && !repl && !vblock && reexec,
                       session.origin, root_frame()->id, session.vsel);

  return session;
}

/// Detects an opaque change, i.e. an edit/cursor-move since `before` by an opaque action
/// (kKeyOpaque: <Cmd>/Lua/RPC, or autocmd) during an insert-session, which capture (redo) misses.
/// Multicursor copies it to its previews, as residual text (not replayed).
void atom_ins_opaque_end(CmdOrigin before)
{
  if (curbuf == before.buf.br_buf && (atom_origin_changed(before) || atom_origin_moved(before))) {
    mc_ins_opaque_change();
  }
}

/// Ends the insert-session delimited by atom_ins_start(), capturing it as one atom. Replaying the
/// whole session (not spans), applies the entry cursor placement ("A", "o", "cw") and autocommands.
///
/// @param busy  True when edit() returned early (i_CTRL-O): session incomplete.
void atom_ins_end(InsSession *session, bool busy)
{
  bool visual = session->vis != kVInsNone;
  bool user_input = session->typed
                    // A session is user input, if user input occurred during it. #41516
                    || maptick != session->origin.maptick;

  if (mc_replaying()) {
    goto theend;
  }
  if (mc_ins_commit()) {
    // Not during a mapping: there the spans are subatoms of its composite.
    if (has_event(EVENT_CMDATOM) && !atom_composite_active()) {
      atom_ins_push(session, false);
    }
    goto theend;
  }
  if (!user_input || busy || restart_edit != 0 || !atom_buf_has_consumers()
      || (visual && session->vis != kVInsKeys && session->vsel == NULL)) {
    if (user_input && (busy || restart_edit != 0) && atom_composite_active()) {
      // Incomplete session (i_CTRL-O): its resolution is never captured.
      composite.lossy = true;
    }
    goto theend;
  }
  atom_ins_push(session, mc_buf_has_cursors(curbuf));

theend:
  XFREE_CLEAR(session->vsel);
}

/// Pushes the ended insert-session as one atom. Skips a session not ending in <Esc>, except
/// self-terminating "r<CR>"/"grx".
static void atom_ins_push(const InsSession *session, bool cascade)
{
  CmdAtom atom = atom_from_redo(session->vis != kVInsNone ? kAVisual : kAInsert);
  if (session->vsel != NULL && atom.keys != NULL) {
    assert(strncmp(atom.keys, "1v", 2) == 0);  // Supplant redo's "1v" fallback.
    char *keys = concat_str(session->vsel, atom.keys + 2);
    xfree(atom.keys);
    atom.keys = keys;
  }
  size_t size = atom.keys != NULL ? strlen(atom.keys) : 0;
  bool replace = atom.spec.cmd == 'r' || (atom.spec.cmd == 'g' && atom.spec.cmd2 == 'r');
  if (size == 0 || (!replace && (uint8_t)atom.keys[size - 1] != ESC)) {
    atom_free(&atom);
    return;
  }
  atom.text = get_last_insert_save();
  atom.origin = session->origin;
  atom_push_raw(cascade, &atom);
}

/// Toplevel entry: starts a new atom. Samples the pre-cmd state (`origin`); pushes the frame.
void atom_cmd_start(CmdFrame *old, int cmdchar)
{
  const bool consumers = atom_buf_has_consumers();
  *old = (CmdFrame){
    .origin = atom_origin(),
    .visual = Visual,
    .keytyped = KeyTyped,
    .keyclass = atom_key_class(cmdchar, NUL, NUL),
    .ex_normal = ex_normal_busy,
    .captures = atom_captures,
    .global_ops = global_ops,
    .redos = redos,
    .beeps = did_beep,
    .id = ++frame_id,
    // Sampled; a later "q=" applies only to later moves.
    .follow = mc_following(),
    .consumers = consumers,
    // Diffed at command end to detect a register-write (yank).
    .reg_ts = consumers ? reg_max_ts(true) : 0,
    .payload_start = kv_size(typed.payload),
    .replay_end = kv_size(typed.replay),
    .parent = cur_frame,
  };
  cur_frame = old;
  if (old->parent == NULL && !composite.open) {
    composite.open = true;
    composite.origin = old->origin;
    composite.follow = kNone;
  }
  // Deferred composite: now start collecting...
  if (old->parent == NULL && !mc_replaying() && !composite.active && composite.lhs[0] != NUL) {
    if (!KeyTyped && consumers) {
      atom_composite_start(NULL, 0);
      typed.map_start = kv_size(typed.lhs);
      composite.follow = kNone;  // Sampled again later.
    } else {  // Not from the mapping (typed), or no consumers.
      composite.lhs[0] = NUL;
    }
  }
  // A toplevel user command starts a new typed stream, unless a mapping slice is still open (its
  // composite spans commands). Not for a nested frame (":norm!", exec_stuffed()).
  if (old->parent == NULL && atom_is_user_cmd() && !atom_composite_active()) {
    kv_size(typed.lhs) = 0;
    typed.map_start = 0;
  }
}

/// Captures the typed command's atom: one atom per command, produced from the CmdFrame diff and
/// routed by atom_push_raw() (emit, or collect as a mapping/Visual subatom).
///
/// Skipped for a command that stuffed keys ("x" stuffs "dl": its resolution is the atom), or that
/// already captured its own atom (do_pending_operator(), insert spans).
///
/// @return  True if the selection preview needs a refresh.
static bool atom_capture_cmd(cmdarg_T *ca, CmdFrame *old)
{
  if (mc_replaying() || atom_suppressed) {
    return false;
  }

  //
  // Classify
  //
  const bool user = atom_is_user_cmd();
  const CmdFrame *root = root_frame();
  const unsigned keycls = atom_key_class(ca->cmdchar, ca->nchar, ca->extra_char);
  // Opaque cmd that changed nothing is invisible; one that changed the buffer/selection voids the
  // pending visual atom (see `kKeyOpaque`).
  //
  // XXX: This "state diff" is ad hoc: a synthetic change to unobserved state (e.g. only w_curswant)
  // counts as no-op. Extend this (or atom_key_class()) when such a case is reported...
  bool opaque = (keycls & kKeyOpaque) != 0;
  bool synthetic = (keycls & kKeySynthetic) != 0;
  bool unchanged = curbuf == old->origin.buf.br_buf && curwin == old->origin.win
                   && !atom_origin_moved(old->origin)
                   && !atom_origin_changed(old->origin)
                   && Visual.active == old->visual.active
                   && (!Visual.active
                       || (equalpos(old->visual.start, Visual.start)
                           && old->visual.mode == Visual.mode));
  if (opaque && unchanged
      // Ran child frames (:norm) during a Visual session; per-cursor semantics.
      && !(atom_visual_pending() && frame_id > old->id)
      // Operator atom? (non-edit Lua/<Cmd> 'operatorfunc'). #41482
      && root->redo_frame != old->id) {
    return false;
  }
  bool ins_cascaded = user && mc_ins_cascaded(root->id);
  // Command from a mapping's RHS (typed keys have KeyTyped set).
  bool mapped = user && !old->keytyped && !synthetic;
  if (mapped
      // NOT if cursor-global op (cascading per-cursor would be nonsense).
      && global_ops == old->global_ops
      // NOT if it ended in another buffer: a navigation mapping ("nnoremap <M-l> <C-w>l")
      // entering a buffer with cursors must not cascade.
      && ((curbuf == old->origin.buf.br_buf && atom_origin_changed(old->origin)) || ins_cascaded)) {
    map_edit = true;
  }

  //
  // Visual session: open/continue/close, and decide if this command is one of its subatoms.
  //
  const bool child = is_child_frame();  // Session kept pending until resolved by enclosing frame.
  bool vis = false;
  if (Visual.active && !child) {
    if (!old->visual.active && vatom.frame <= old->id) {
      atom_visual_reset();
      vatom.state = kVatomFed;  // Promoted below if this frame is user input.
      vatom.origin = old->origin;
    }
    if (atom_visual_pending() && user && !synthetic && (old->keytyped || atom_composite_active())) {
      // Recalculated on every frame.
      vatom.state = (vatom.state & kVatomVoid) | kVatomTyped;
    }
    // Decided by the session (not atom_capturable()), so fed selections (":normal! vjd") still
    // accumulate for redo-prep. Recording/replay commands are meta (not part of the edit).
    vis = atom_visual_pending() && ca->cmdchar != 'Q' && ca->cmdchar != 'q';
    if (vis
        && (Visual.select
            || ((keycls & (kKeyScrollMove | kKeyScrollView | kKeyMouse)) && !unchanged))) {
      // Not replayable: Select-mode input; the selection moved by viewport-dependent keys.
      vatom.state |= kVatomVoid;
    }
  } else if (old->visual.active && !child) {
    CmdAtom own = atom_visual_pending() ? atom_from_frame(ca, old) : (CmdAtom){ 0 };
    if (own.keys != NULL) {
      // This frame's children ended the session (":norm!" op in Lua mapping). #41956
      char *suffix = own.keys;
      own.keys = NULL;
      atom_free(&own);
      atom_visual_end_suffix(suffix, NULL, true);
    } else if (user && atom_visual_replayable() && kv_size(vatom.atoms) > 0) {
      // Cursor moved to selection-end after ESC/"v"-toggle. Even though this is technically
      // a "motion", it's more intuitive to always replay it? #41631
      char suffix[2] = { ESC, NUL };
      // Not the "1v" fallback: the edit is in the captured keys, ESC alone repeats nothing.
      atom_visual_end_suffix(xstrdup(suffix), NULL, atom_visual_redoable());
    } else {
      atom_visual_end_suffix(NULL, NULL, false);  // Discards, or keeps for the user frame.
    }
  }

  //
  // Capture: does this command own an atom?
  //
  if ((vis && vatom.frame <= old->id && atom_captures == old->captures
       && ca->oap->op_type == OP_NOP)
      || (!Visual.active
          && !old->visual.active
          && atom_capturable(old->consumers, old->keytyped)
          && atom_captures == old->captures
          && !atom_staged()
          && ca->oap->op_type == OP_NOP
          && stuff_empty()
          && !ins_cascaded)) {
    const size_t collected = kv_size(vatom.atoms);
    // KeyTyped survives stuffing but not macro playback; mapping/macro-fed commands are covered by
    // atom_composite_active().
    bool special_motion = (keycls & kKeyMotion) != 0;
    bool scroll_cmd = (keycls & (kKeyScrollMove | kKeyScrollView)) != 0;
    bool mouse_cmd = (keycls & kKeyMouse) != 0;
    bool jump_cmd = nv_is(ca->cmdchar, NV_JUMP) || (keycls & kKeyJump) != 0
                    // "[count]%" is absolute, unlike "%".
                    || (ca->cmdchar == '%' && ca->count0 > 0);
    // Replayable? Register prefix ('"x') is captured as part of the command it prefixes; "@x" is
    // a translation, its resolution is the atom stream.
    bool replayable = (ca->cmdchar > 0 && ca->cmdchar < 0x100
                       && ca->cmdchar != '"' && ca->cmdchar != '@' && !scroll_cmd)
                      || special_motion;
    bool changed = atom_origin_changed(old->origin);
    // Note: an operator's motion belongs to the operator (`finish_op`).
    bool motion = (nv_is(ca->cmdchar, NV_MOTION) || special_motion) && !changed
                  && !finish_op && !jump_cmd;
    // Beeped without moving (e.g. "j" on the last line).
    bool failed = did_beep != old->beeps && !atom_origin_moved(old->origin);
    // Mapping-internal motions are part of its recipe: queue them, the clock edge decides.
    bool follow = (mc_following() || mapped) && motion && !failed;

    const char *text = atom_cmd_text(ca);

    //
    // Route: decide the atom type and push it.
    //
    if (root->redo_frame == old->id && !mouse_cmd) {
      // Redoable edit ("dw", "p", "rX", "g@…"): this frame's redobuf defines the atom.
      CmdAtom atom = atom_from_redo(kAOperator);
      atom.text = text != NULL ? xstrdup(text) : NULL;  // "d/pat<CR>" => "pat".

      // Cascade only an observable, non-global-op "effect": edit, register-write, or cursor-move
      // (only during follow-mode).
      bool effect = (changed || reg_max_ts(true) > old->reg_ts
                     || (mc_following() && atom_origin_moved(old->origin)))
                    && global_ops == old->global_ops;
      if (atom.keys != NULL && *atom.keys != NUL) {
        atom.origin = old->origin;
        atom_push(effect, &atom);
      } else {
        atom_free(&atom);
      }
    } else if (text != NULL && (ca->cmdchar == '/' || ca->cmdchar == '?') && !(vis && unchanged)) {
      // Payload typed in search cmdline ("/pat<CR>"). Emit-only. Not if pattern was not found.
      CmdAtom atom = atom_from_cmdline(kAMotion, ca, old->visual.active);
      atom.origin = old->origin;
      atom_push(false, &atom);
    } else if (text != NULL && (ca->cmdchar == ':' || ca->cmdchar == K_COMMAND)) {
      // Same for ":cnext<CR>" or "<Cmd>cnext<CR>".
      CmdAtom atom = atom_from_frame(ca, old);
      atom.origin = old->origin;
      atom_push(false, &atom);
    } else if (vis && ca->cmdchar == K_LUA) {
      // Lua mapping moved the selection. Ignore subatoms, use atom_from_frame() instead. #41956
      CmdAtom atom = atom_from_frame(ca, old);
      atom.origin = old->origin;
      atom_push(false, &atom);
    } else if (replayable && (!vis || ((keycls & kKeyPayload) == 0 && !failed))) {
      // Non-redoable command (u, zz, q=): never cascaded as an edit.
      CmdSpec spec = atom_cmd_spec(ca);
      if (vis) {
        // Omit `regname`: would prefix '"x' to every command collected; op-end re-adds it later.
        spec.regname = 0;
      }
      CmdAtom atom = atom_from_spec(motion ? kAMotion : jump_cmd ? kAJump : kANormal, spec);
      atom.origin = old->origin;
      atom_push(follow, &atom);
      if (jump_cmd && atom_composite_active()) {
        composite.queued = true;  // Do not LHS-replay a mapped jump ("nnoremap <Down> ]C").
      }
    } else if ((scroll_cmd || mouse_cmd) && !atom_composite_active()) {
      // Emit-only (viewport-dependent).
      CmdSpec spec = atom_cmd_spec(ca);
      if (IS_SPECIAL(ca->cmdchar)) {
        // Wheel/mouse count is never typed: do_mousescroll() wrote its internal step there.
        spec.count = 0;
      }
      CmdAtom atom = atom_from_spec(scroll_cmd ? kAScroll : kAMouse, spec);
      atom.origin = old->origin;
      atom_push(false, &atom);
    }
    if (vis && kv_size(vatom.atoms) == collected && !unchanged) {
      // Not replayable: moved the selection by non-captured keys (mouse), or by API.
      vatom.state |= kVatomVoid;
    }
  }

  if (vis && (curbuf != old->origin.buf.br_buf
              // Global op while the session was pending (not "add cursors, then viw" in one cmd).
              || (global_ops != old->global_ops && old->visual.active)
              || (atom_origin_changed(old->origin) && vatom.frame != old->id))) {
    // Not replayable: global op ("<Cmd>undo"), or an edit that no subatom of this frame describes.
    vatom.state |= kVatomVoid;
  }
  atom_visual_span_flush();

  return Visual.active && user && old->parent == NULL;
}

/// Completes a normal_execute(): captures its atom, pushes its staged one, ends the composite.
/// Pops the frame.
void atom_cmd_end(cmdarg_T *ca, CmdFrame *old)
{
  // Drop the payload that the cmd did not read.
  typeahead_take_payload(NULL);
  kv_size(typed.replay) = MAX(typed.replay_pos, old->replay_end);
  if (composite.follow == kNone && !mc_replaying()
      && (atom_origin_moved(old->origin) || nv_is(ca->cmdchar, NV_MOTION))) {
    // First motion (or cursor-move, e.g. API) of the atom; innermost frame wins.
    composite.follow = old->follow ? kTrue : kFalse;
  }
  const bool refresh_visual = atom_capture_cmd(ca, old);
  atom_stage_flush(old);
  if (atom_composite_active() && old->parent == NULL && kv_size(typed.payload) > 0) {
    // An eval-read payload with no capturing atom (Lua mapping's getchar()).
    composite.lossy = true;
  }

  // The clock edge. Only at toplevel: cascading from a nested normal_execute() would recurse.
  // Deferred while a mapping executes (keys in typebuf), so its commands collapse as one unit;
  // likewise while stuffed keys are pending (i_CTRL-O dance, or exec_stuffed() deferred under
  // textlock).
  if (old->parent == NULL && !mc_replaying() && typebuf_typed() && stuff_empty()) {
    bool map_moved = atom_composite_active() && atom_origin_moved(composite.origin);
    mc_clock_edge(map_edit, map_moved, composite.follow == kTrue);

    map_edit = false;
    // One atom spans its continuation: while op-pending, selection-active, or insert-will-resume
    // (i_CTRL-O), it stays open. ",Dw" (":nnoremap ,D d") is one atom, `keys="dw"`.
    if (ca->oap->op_type == OP_NOP && !Visual.active && restart_edit == 0) {
      atom_composite_end();
      composite.open = false;  // Resolved.
    }
  }
  if (refresh_visual) {
    CmdAtom span = atom_visual_span();
    mc_vsel_refresh(&span);
    xfree(span.keys);
  }
  XFREE_CLEAR(old->cmdline);
  cur_frame = old->parent;
  if (cur_frame == NULL) {
    kv_size(typed.payload) = 0;
    kv_size(typed.replay) = 0;
    typed.replay_pos = 0;
  }
}
