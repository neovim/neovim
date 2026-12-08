--- Custom diff computation.
local M = {}

---@class vim.diffmode.Context
---@field tabpage integer Tabpage being updated.
---@field buffers integer[] Participating buffers, with the reference buffer first.

--- Computes differences between the reference buffer and each remaining buffer.
--- Returns one hunk list per comparison, using the indices format of
--- vim.text.diff(), or nil to use the default diff computation.
---@alias vim.diffmode.Compute fun(ctx: vim.diffmode.Context): integer[][][]?

--- Global callback for custom diff computation.
--- Set to nil to restore the default computation.
--- See |vim.diffmode.compute|.
---@type vim.diffmode.Compute?
M.compute = nil

assert(not vim.is_thread(), 'vim.diffmode is only available on the main thread')
local compute = vim._core.diff_compute
setmetatable(M, {
  __index = function(_, key)
    if key == 'compute' then
      return compute()
    end
  end,
  __newindex = function(t, key, value)
    if key == 'compute' then
      compute(value)
    else
      rawset(t, key, value)
    end
  end,
})

vim.diffmode = M
return M
