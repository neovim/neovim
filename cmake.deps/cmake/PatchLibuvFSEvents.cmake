# Only patch the private copy of libuv unpacked by ExternalProject.
# Fail on upstream changes rather than silently applying a partial patch.
function(replace_once path before after)
  file(READ "${path}" source)
  string(FIND "${source}" "${after}" applied)
  if(NOT applied EQUAL -1)
    return()
  endif()
  string(FIND "${source}" "${before}" pos)
  if(pos EQUAL -1)
    message(FATAL_ERROR "Review the libuv FSEvents patch for ${path}")
  endif()
  string(REPLACE "${before}" "${after}" source "${source}")
  file(WRITE "${path}" "${source}")
endfunction()

set(fs src/unix/fsevents.c)
replace_once(${fs} "  int fsevent_need_reschedule;" [=[  int fsevent_need_reschedule;
  int nvim_exiting;]=])
replace_once(${fs} "  state->fsevent_handle_count = 0;" [=[  state->fsevent_handle_count = 0;
  state->nvim_exiting = 0;]=])
replace_once(${fs} "/* Runs in UV loop to de-initialize handle */" [=[/* Only read and written on the UV loop thread. */
void uv_nvim_begin_shutdown(uv_loop_t* loop) {
  uv__cf_loop_state_t* state = loop->cf_state;
  if (state != NULL)
    state->nvim_exiting = 1;
}


/* Runs in UV loop to de-initialize handle */]=])
replace_once(${fs} [=[  state->fsevent_handle_count--;
  state->fsevent_need_reschedule = 1;]=] [=[  state->fsevent_handle_count--;
  /* Dispatch filters against the remaining handles under fsevent_mutex.
   * Keep the stream until the last close, without clearing pending adds. */
  if (!state->nvim_exiting || state->fsevent_handle_count == 0)
    state->fsevent_need_reschedule = 1;]=])
replace_once(include/uv.h "UV_EXTERN void uv_stop(uv_loop_t*);" [=[UV_EXTERN void uv_stop(uv_loop_t*);
#define UV_NVIM_FSEVENTS_SHUTDOWN 1
UV_EXTERN void uv_nvim_begin_shutdown(uv_loop_t* loop);]=])
