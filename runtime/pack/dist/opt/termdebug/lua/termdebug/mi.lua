--- Parser for the output of GDB/MI. See:
--- https://sourceware.org/gdb/current/onlinedocs/gdb/GDB_002fMI-Output-Syntax.html

local M = {}

--- @class termdebug.mi.Record
--- @field token? integer Number of the command to which this is the result.
--- Result: "^", async output: "*", "+", "=", text for the console, target or log: "~", "@", "&"
--- @field kind string
--- @field class? string For example "done", "stopped". Not for text.
--- @field text? string
--- Strings or tables. Values with a name are stored with the name as key, others are list items.
--- @field results table<string|integer, any>

local unescapes =
  { a = '\a', b = '\b', e = '\27', f = '\f', n = '\n', r = '\r', t = '\t', v = '\v' }

-- Some versions of gdb have values without name where this is not allowed by the documentation.
local grammar = vim.re.compile(
  [[
    record  <- {| {:token: [0-9]+ -> tonumber :}? (text / result) |} !.
    text    <- {:kind: [~@&] :} {:text: string :} {:results: {| |} :}
    result  <- {:kind: [*^+=] :} {:class: name :} {:results: ',' items / {| |} :}
    items   <- {| item (',' item)* |} -> to_table
    item    <- ({name} '=' / '' -> no_name) value
    value   <- string / '{' (items / {| |}) '}' / '[' (items / {| |}) ']'
    string  <- '"' {~ ([^"\]+ / '\' -> '' escape)* ~} '"'
    escape  <- ([0-3] [0-7] [0-7]) -> octal / . -> unescape
    name    <- [a-zA-Z0-9_-]+
  ]],
  {
    tonumber = tonumber,
    no_name = function()
      return false
    end,
    unescape = function(c)
      return unescapes[c] or c
    end,
    -- Bytes of multibyte characters are octal numbers. Keep NUL escaped, because it cannot be shown.
    octal = function(digits)
      return digits == '000' and '\\000' or string.char(tonumber(digits, 8) --[[@as integer]])
    end,
    --- @param items any[] Name or false, value, name or false, value, …
    to_table = function(items)
      local ret = {} --- @type table<string|integer, any>
      for i = 1, #items, 2 do
        local name, value = items[i], items[i + 1]
        -- Names can be repeated, for example stack=[frame={…},frame={…}].
        ret[name and ret[name] == nil and name or #ret + 1] = value
      end
      return ret
    end,
  }
)

--- Parses a line.
---
--- @param line string
--- @return termdebug.mi.Record? # nil if this is not GDB/MI, for example output of the program.
function M.parse(line)
  return grammar:match(line)
end

return M
