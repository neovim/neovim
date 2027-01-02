-- Corrupts libuv's handle_queue with a cycle, to test that Nvim's exit path
-- does not spin forever in unbounded handle-queue walks (uv_walk(),
-- uv_loop_close(), uv_print_all_handles()). #41303
--
-- Set g:loop_test_pending_reqs=1 to also fake an active request, making
-- uv_loop_close() return UV_EBUSY early (as it does in the stuck processes
-- reported in the issue); leave it 0 to exercise uv_loop_close()'s own
-- handle-queue walk.

local ffi = require('ffi')
local uv = vim.uv

ffi.cdef[[
typedef struct uvq_s { struct uvq_s *next, *prev; } uvq_t;
typedef struct {
  void *data;
  void *loop;
  int type;
  void *close_cb;
  uvq_t handle_queue;
} uv_handle_hdr_t;
typedef struct {
  void *data;
  unsigned int active_handles;
  uvq_t handle_queue;
  union { void *unused; unsigned int count; } active_reqs;
} uv_loop_hdr_t;
]]

local function hdr(h)
  -- luv userdata stores a pointer to the malloc'd uv_handle_t as first word.
  return ffi.cast('uv_handle_hdr_t**', h)[0]
end

local timers = {}
for i = 1, 3 do
  local t = uv.new_timer()
  t:start(1000000, 0, function() end)
  timers[i] = t
end

-- Locate our timers by raw handle pointer.
local want = {
  [tonumber(ffi.cast('uintptr_t', hdr(timers[1])))] = 1,
  [tonumber(ffi.cast('uintptr_t', hdr(timers[2])))] = 2,
  [tonumber(ffi.cast('uintptr_t', hdr(timers[3])))] = 3,
}
local hs = {}
uv.walk(function(h)
  local p = tonumber(ffi.cast('uintptr_t', hdr(h)))
  if want[p] then
    hs[want[p]] = hdr(h)
  end
end)
assert(hs[1] and hs[2] and hs[3], 'timers not found in walk')

-- Make the queue cyclic (same fault injection as the issue's C reproducer).
hs[2].handle_queue.next = hs[1].handle_queue.next
hs[2].handle_queue.prev = hs[1].handle_queue.prev

if vim.g.loop_test_pending_reqs == 1 then
  local loop = ffi.cast('uv_loop_hdr_t*', hs[1].loop)
  loop.active_reqs.count = 1
end
