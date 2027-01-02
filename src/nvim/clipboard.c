// clipboard.c: Functions to handle the clipboard

#include "klib/kvec.h"
#include "nvim/api/private/defs.h"
#include "nvim/api/private/helpers.h"
#include "nvim/ascii_defs.h"
#include "nvim/clipboard.h"
#include "nvim/eval.h"
#include "nvim/globals.h"
#include "nvim/lua/executor.h"
#include "nvim/mcursor.h"
#include "nvim/memory.h"
#include "nvim/memory_defs.h"
#include "nvim/message.h"
#include "nvim/option_vars.h"
#include "nvim/register.h"
#include "nvim/strings.h"

#include "clipboard.c.generated.h"

// for behavior between start_batch_changes() and end_batch_changes())
static int batch_change_count = 0;           // inside a script
static bool clipboard_delay_update = false;  // delay clipboard update
static bool clipboard_needs_update = false;  // clipboard was updated
static bool clipboard_didwarn = false;

/// Determine if register `*name` should be used as a clipboard.
/// In an unnamed operation, `*name` is `NUL` and will be adjusted to */+ if
/// `clipboard=unnamed[plus]` is set.
///
/// @param name The name of register, or `NUL` if unnamed.
/// @param quiet Suppress error messages
/// @param writing if we're setting the contents of the clipboard
///
/// @return The yankreg that should be written-to/read-from, or `NULL` if the register isn't
/// a clipboard or provider isn't available.
yankreg_T *adjust_clipboard_name(int *name, bool quiet, bool writing)
{
#define MSG_NO_CLIP "clipboard: No provider. " \
  "Try \":checkhealth\" or \":h clipboard\"."

  yankreg_T *target = NULL;
  bool explicit_cb_reg = (*name == '*' || *name == '+');
  bool implicit_cb_reg = (*name == NUL) && (cb_flags & (kOptCbFlagUnnamed | kOptCbFlagUnnamedplus));
  if (!explicit_cb_reg && !implicit_cb_reg) {
    goto end;
  }

  if (!eval_has_provider("clipboard", false)) {
    if (batch_change_count <= 1 && !quiet
        && (!clipboard_didwarn || (explicit_cb_reg && !redirecting()))) {
      clipboard_didwarn = true;
      // Do NOT error (emsg()) here--if it interrupts :redir we get into
      // a weird state, stuck in "redirect mode".
      msg(MSG_NO_CLIP, 0);
    }
    // ... else, be silent (don't flood during :while, :redir, etc.).
    goto end;
  }

  if (explicit_cb_reg) {
    target = get_y_register(*name == '*' ? STAR_REGISTER : PLUS_REGISTER);
    if (writing && (cb_flags & (*name == '*' ? kOptCbFlagUnnamed : kOptCbFlagUnnamedplus))) {
      clipboard_needs_update = false;
    }
    goto end;
  } else {  // unnamed register: "implicit" clipboard
    if (writing && clipboard_delay_update) {
      // For "set" (copy), defer the clipboard call.
      clipboard_needs_update = true;
      goto end;
    } else if (!writing && clipboard_needs_update) {
      // For "get" (paste), use the internal value.
      goto end;
    }

    if (cb_flags & kOptCbFlagUnnamedplus) {
      *name = (cb_flags & kOptCbFlagUnnamed && writing) ? '"' : '+';
      target = get_y_register(PLUS_REGISTER);
    } else {
      *name = '*';
      target = get_y_register(STAR_REGISTER);
    }
    goto end;
  }

end:
  return target;
}

/// Executes Lua code, and shows an error if it fails.
static Object clipboard_exec(const char *code, Array args, Arena *arena)
{
  Error err = ERROR_INIT;
  Object ret = nlua_exec(cstr_as_string(code), NULL, args, kRetObject, arena, &err);
  if (ERROR_SET(&err)) {
    semsg_multiline("emsg", "E5108: %s", err.msg);
    api_clear_error(&err);
  }
  return ret;
}

/// Finds the clipboard tool, and sets g:loaded_clipboard_provider.
void clipboard_load(void)
{
  clipboard_exec("require('vim.os.clipboard')._load()", (Array)ARRAY_DICT_INIT, NULL);
}

/// Copies text to the clipboard.
///
/// @param name  '+', '*', or '"' for both.
/// @param regtype  'v', 'V' or 'b'.
void clipboard_set_text(char name, String text, char regtype)
{
  MAXSIZE_TEMP_ARRAY(args, 5);
  ADD_C(args, STATIC_CSTR_AS_OBJ("set"));
  ADD_C(args, BOOLEAN_OBJ(secure || sandbox != 0));
  ADD_C(args, STRING_OBJ(cbuf_as_string(&name, 1)));
  ADD_C(args, STRING_OBJ(text));
  ADD_C(args, STRING_OBJ(cbuf_as_string(&regtype, 1)));
  clipboard_exec("require('vim.os.clipboard')._call(...)", args, NULL);
}

bool get_clipboard(int name, yankreg_T **target, bool quiet)
{
  const bool implicit = name == NUL;  // clipboard=unnamed[plus]
  yankreg_T *reg = adjust_clipboard_name(&name, quiet, false);
  if (reg == NULL) {
    return false;
  }
  if (mc_replaying()) {  // Multicursor cascade: don't read the provider.
    if (implicit) {
      return false;  // clipboard=unnamed[plus] behaves as (cursor-local) unnamed register.
    }
    *target = reg;  // Explicit "+/"* gets the primary cursor's (cached) clipboard value.
    return true;
  }
  free_register(reg);

  *target = reg;

  Arena arena = ARENA_EMPTY;
  char regname = (char)name;
  MAXSIZE_TEMP_ARRAY(args, 3);
  ADD_C(args, STATIC_CSTR_AS_OBJ("get"));
  ADD_C(args, BOOLEAN_OBJ(secure || sandbox != 0));
  ADD_C(args, STRING_OBJ(cbuf_as_string(&regname, 1)));
  Object res = clipboard_exec("return require('vim.os.clipboard')._call(...)", args, &arena);

  // Text and regtype, or nil if the error was already shown.
  const Array ret = res.type == kObjectTypeArray ? res.data.array : (Array)ARRAY_DICT_INIT;
  bool ok = ret.size == 2 && ret.items[0].type == kObjectTypeString
            && ret.items[1].type == kObjectTypeString
            && prepare_yankreg_from_object(reg, ret.items[1].data.string);
  if (!ok) {
    if (res.type != kObjectTypeNil) {
      emsg("clipboard: provider returned invalid data");
    }
  } else if (ret.items[0].data.string.size == 0 && reg->y_type != kMTCharWise) {
    reg->y_array = xcalloc(1, sizeof(String));  // No lines, but not unset.
  } else {
    const String text = ret.items[0].data.string;
    str_to_reg(reg, reg->y_type, text.data, text.size, reg->y_width > 0 ? reg->y_width : -1, false);
  }
  arena_mem_free(arena_finish(&arena));
  return ok;
}

void set_clipboard(int name, yankreg_T *reg)
{
  if (mc_replaying()  // Multicursor cascade never writes the clipboard.
      || !adjust_clipboard_name(&name, false, true)) {
    return;
  }

  StringBuilder text = KV_INITIAL_VALUE;
  for (size_t i = 0; i < reg->y_size; i++) {
    const String line = reg->y_array[i];
    if (i > 0) {
      kv_push(text, NL);
    }
    if (line.size > 0) {
      kv_concat_len(text, line.data, line.size);
      memchrsub(text.items + text.size - line.size, NL, NUL, line.size);
    }
  }

  char regtype = 'v';
  if (reg->y_type != kMTCharWise) {
    regtype = reg->y_type == kMTLineWise ? 'V' : 'b';
    kv_push(text, NL);
  }

  clipboard_set_text((char)name, cbuf_as_string(text.items, text.size), regtype);
  kv_destroy(text);
}

/// Avoid slow things (clipboard) during batch operations (while/for-loops).
void start_batch_changes(void)
{
  if (++batch_change_count > 1) {
    return;
  }
  clipboard_delay_update = true;
}

/// Counterpart to start_batch_changes().
void end_batch_changes(void)
{
  if (--batch_change_count > 0) {
    // recursive
    return;
  }
  clipboard_delay_update = false;
  if (clipboard_needs_update) {
    // must be before, as set_clipboard will invoke
    // start/end_batch_changes recursively
    clipboard_needs_update = false;
    // unnamed ("implicit" clipboard)
    set_clipboard(NUL, get_y_previous());
  }
}
