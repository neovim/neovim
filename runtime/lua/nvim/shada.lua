--- Converts ShaDa files to text and back, for `plugin/shada.lua`. See |ft-shada|.
---
--- Arrays and maps are read and written here instead of by vim.mpack, because it does not keep the
--- difference between 1 and 1.0, and integers above 2^53.

local M = {}

local floor, char = math.floor, string.char

local time_format = '%Y-%m-%dT%H:%M:%S'

--- @alias nvim.shada.Type 'nil'|'boolean'|'integer'|'float'|'string'|'array'|'map'|'ext'

--- Expected type of a value. "bin" is a string without NUL bytes.
--- @alias nvim.shada.Check 'any'|'bin'|'binarray'|'boolean'|'histtype'|'intchar'|'integer'|'regtype'|'uint'

--- @class nvim.shada.Object MessagePack object
--- @field type nvim.shada.Type
--- @field value any Array: list of objects. Map: list of key, value, key, value…
--- @field text? string Text of an integer which does not fit into a Lua number.
--- @field hex? string Hexadecimal text of a 64-bit integer.
--- @field ext? integer Type of an ext object.

--- @type string[] Name of each entry type
local entry_names = {
  'header',
  'search_pattern',
  'replacement_string',
  'history_entry',
  'register',
  'variable',
  'global_mark',
  'jump',
  'buffer_list',
  'local_mark',
  'change',
}

local entry_types = {} --- @type table<string, integer>
for i, name in ipairs(entry_names) do
  entry_types[name] = i
end

--- Keys which are always listed, for entries which are maps (or lists of maps).
--- @type table<string, string[]>
local map_entries = {
  header = {},
  search_pattern = { 'sp', 'sh', 'ss', 'sb', 'sm', 'sc', 'sl', 'se', 'so', 'su' },
  register = { 'n', 'rc', 'rw', 'rt', 'ru' },
  global_mark = { 'n', 'f', 'l', 'c' },
  local_mark = { 'f', 'n', 'l', 'c' },
  jump = { 'f', 'l', 'c' },
  change = { 'f', 'l', 'c' },
  buffer_list = { 'f', 'l', 'c' },
}

--- Description and type of the items, for entries which are arrays.
--- @type table<string, [string, nvim.shada.Check][]>
local array_entries = {
  replacement_string = { { ':s replacement string', 'bin' } },
  history_entry = {
    { 'history type', 'histtype' },
    { 'contents', 'bin' },
    { 'separator', 'intchar' },
  },
  variable = { { 'name', 'bin' }, { 'value', 'any' } },
}

--- @type table<string, table<integer, string>>
local enums = {
  histtype = { [0] = 'CMD', 'SEARCH', 'EXPR', 'INPUT', 'DEBUG' },
  regtype = { [0] = 'CHARACTERWISE', 'LINEWISE', 'BLOCKWISE' },
}
local histtype_search = 1

--- Description, type and default value of the known keys. Keys without default are required.
--- @type table<string, [string, nvim.shada.Check, (boolean|integer)?]>
local known_keys = {
  sm = { 'magic value', 'boolean', true },
  sc = { 'smartcase value', 'boolean', false },
  sl = { 'has line offset', 'boolean', false },
  se = { 'place cursor at end', 'boolean', false },
  so = { 'offset value', 'integer', 0 },
  su = { 'is last used', 'boolean', true },
  ss = { 'is :s pattern', 'boolean', false },
  sh = { 'v:hlsearch value', 'boolean', false },
  sp = { 'pattern', 'bin' },
  sb = { 'search backward', 'boolean', false },
  rt = { 'type', 'regtype', 0 },
  rw = { 'block width', 'uint', 0 },
  rc = { 'contents', 'binarray' },
  ru = { 'is_unnamed', 'boolean', false },
  n = { 'name', 'intchar', ('"'):byte() },
  l = { 'line number', 'uint', 1 },
  c = { 'column', 'uint', 0 },
  f = { 'file name', 'bin' },
}

--- Timestamp for each time that was shown. The time alone is ambiguous when DST ends.
local timestamps = {} --- @type table<string, integer>

--- @param s string
--- @param width integer
local function pad(s, width)
  return s .. (' '):rep(width - #s)
end

-- Decoding ----------------------------------------------------------------------------------------

--- Reads a big-endian unsigned integer.
---
--- @param s string
--- @param pos integer
--- @param size integer
--- @return integer
--- @return integer pos
local function read_uint(s, pos, size)
  local ret = 0
  for i = pos, pos + size - 1 do
    ret = ret * 256 + (s:byte(i) or error('Incomplete ShaDa file', 0))
  end
  return ret, pos + size
end

--- @param hi integer Upper 32 bits
--- @param lo integer Lower 32 bits
--- @param neg boolean
--- @return nvim.shada.Object
local function int64(hi, lo, neg)
  local value = (hi * 2 ^ 32 + lo) * (neg and -1 or 1)
  --- @type nvim.shada.Object
  local ret = { type = 'integer', value = value, hex = ('0x%x%08x'):format(hi, lo) }
  if hi >= 2 ^ 31 and not neg then
    ret.text = ('0x%08x%08x'):format(hi, lo)
  elseif hi >= 2 ^ 21 then
    -- Get the last 6 digits separately, so that no intermediate result exceeds 2^53.
    local rest = hi % 1e6 * 2 ^ 32 + lo
    local head = floor(hi / 1e6) * 2 ^ 32 + floor(rest / 1e6)
    ret.text = ('%s%.0f%06d'):format(neg and '-' or '', head, rest % 1e6)
  end
  return ret
end

local unpack --- @type fun(s: string, pos: integer): any, integer

--- @param ext integer
--- @param value string
--- @return nvim.shada.Object
local function read_ext(ext, value)
  return { type = 'ext', value = value, ext = ext < 128 and ext or ext - 256 }
end

local ext_handlers = {} --- @type table<integer, fun(ext: integer, value: string): nvim.shada.Object>
for i = 0, 255 do
  ext_handlers[i] = read_ext
end

--- Reads a MessagePack object.
---
--- @param s string
--- @param pos integer
--- @return nvim.shada.Object
--- @return integer pos
local function read(s, pos)
  local b = s:byte(pos) or error('Incomplete ShaDa file', 0)
  local is_map = b >= 0x80 and b < 0x90 or b == 0xde or b == 0xdf
  if is_map or b >= 0x90 and b < 0xa0 or b == 0xdc or b == 0xdd then
    local count = b % 16
    pos = pos + 1
    if b >= 0xdc then
      count, pos = read_uint(s, pos, b % 2 == 0 and 2 or 4)
    end
    local items = {} --- @type nvim.shada.Object[]
    for i = 1, is_map and count * 2 or count do
      items[i], pos = read(s, pos)
    end
    return { type = is_map and 'map' or 'array', value = items }, pos
  end

  if b == 0xc1 then
    error('Invalid ShaDa file', 0)
  end
  local value, next_pos = unpack(s, pos)
  if value == nil then
    error('Incomplete ShaDa file', 0)
  elseif value == vim.NIL then
    return { type = 'nil' }, next_pos
  elseif type(value) == 'table' then -- From ext_handlers.
    return value, next_pos
  elseif type(value) == 'string' then
    return { type = 'string', value = value }, next_pos
  elseif type(value) == 'boolean' then
    return { type = 'boolean', value = value }, next_pos
  elseif b == 0xca or b == 0xcb then
    return { type = 'float', value = value }, next_pos
  elseif b == 0xcf or b == 0xd3 then
    local hi, lo = read_uint(s, pos + 1, 4), read_uint(s, pos + 5, 4)
    if value >= 0 then
      return int64(hi, lo, false), next_pos
    elseif lo == 0 then
      return int64(2 ^ 32 - hi, 0, true), next_pos
    end
    return int64(2 ^ 32 - 1 - hi, 2 ^ 32 - lo, true), next_pos
  end
  return { type = 'integer', value = value }, next_pos
end

local escapes = { ['"'] = '\\"', ['\\'] = '\\\\', ['\n'] = '\\n', ['\0'] = '\\0' }

--- @param s string
local function quote(s)
  return '"' .. s:gsub('["\\\n%z]', escapes) .. '"'
end

--- Gets the text of an object, which can be read by encode_value().
---
--- @param obj nvim.shada.Object
--- @return string
local function dump(obj)
  local type, value = obj.type, obj.value
  if type == 'string' then
    return quote(value)
  elseif type == 'integer' then
    return obj.text or ('%d'):format(value)
  elseif type == 'boolean' then
    return value and 'TRUE' or 'FALSE'
  elseif type == 'nil' then
    return 'NIL'
  elseif type == 'ext' then
    return ('+(%d)%s'):format(obj.ext, quote(value))
  elseif type == 'float' then
    if value ~= value then
      return 'nan'
    elseif value == math.huge or value == -math.huge then
      return value > 0 and 'inf' or '-inf'
    end
    -- Use as few digits as needed to get the same value again.
    local s --- @type string
    for _, digits in ipairs({ 6, 15, 17 }) do
      s = ('%.' .. digits .. 'g'):format(value)
      if tonumber(s) == value then
        break
      end
    end
    if not s:find('.', 1, true) then
      s = s:gsub('^%-?%d+', '%0.0')
    end
    return (s:gsub('e%+?(%-?)0*', 'e%1'))
  end

  local items = {} --- @type string[]
  if type == 'array' then
    for i, item in ipairs(value) do
      items[i] = dump(item)
    end
    return '[' .. table.concat(items, ', ') .. ']'
  end
  for i = 1, #value, 2 do
    items[#items + 1] = dump(value[i]) .. ': ' .. dump(value[i + 1])
  end
  return '{' .. table.concat(items, ', ') .. '}'
end

--- Checks that a value has the expected type.
---
--- @param check nvim.shada.Check
--- @param obj nvim.shada.Object
--- @return string? # Error message
local function check_type(check, obj)
  if check == 'any' or check == obj.type then
    return nil
  elseif check == 'boolean' then
    return 'Expected boolean'
  elseif check == 'bin' then
    if obj.type ~= 'string' then
      return 'Expected binary string'
    end
    return obj.value:find('%z') and 'Expected no NUL bytes' or nil
  elseif check == 'binarray' then
    if obj.type ~= 'array' then
      return 'Expected array value'
    end
    local err --- @type string?
    for _, item in ipairs(obj.value) do
      if item.type ~= 'string' then
        return 'Expected array of binary strings'
      end
      err = err or check_type('bin', item)
    end
    return err
  elseif obj.type ~= 'integer' then
    return 'Expected integer'
  elseif obj.value < 0 then
    return 'Value is negative'
  end

  local enum = enums[check]
  if enum and not enum[obj.value] then
    local names = {} --- @type string[]
    for i = 0, #enum do
      names[#names + 1] = ('%d (%s)'):format(i, enum[i])
    end
    return 'Unexpected enum value: expected one of ' .. table.concat(names, ', ')
  end
end

--- Like dump(), but uses names and characters for integers where this is expected.
---
--- @param check nvim.shada.Check
--- @param obj nvim.shada.Object
--- @return string
local function dump_as(check, obj)
  local value = obj.value
  if obj.type == 'integer' then
    if enums[check] and enums[check][value] then
      return enums[check][value]
    elseif check == 'intchar' and value >= 0 and value <= 127 then
      return value >= 32 and value < 127 and "'" .. char(value) .. "'" or "'\\" .. value .. "'"
    end
  end
  return dump(obj)
end

--- Gets the values of a map, if all keys can be shown in a table.
---
--- @param obj nvim.shada.Object
--- @return table<string, nvim.shada.Object>?
local function map_values(obj)
  local ret = {} --- @type table<string, nvim.shada.Object>
  for i = 1, #obj.value, 2 do
    local key = obj.value[i]
    if key.type ~= 'string' or ret[key.value] or not key.value:find('^[^%z\n]*[^%z\n ]$') then
      return nil
    end
    ret[key.value] = obj.value[i + 1]
  end
  return ret
end

--- @param out string[]
--- @param name string Entry name
--- @param values table<string, nvim.shada.Object>
local function show_map(out, name, values)
  local keys = vim.deepcopy(map_entries[name])
  local extra = {} --- @type string[]
  for key in pairs(values) do
    if not vim.list_contains(keys, key) then
      extra[#extra + 1] = key
    end
  end
  table.sort(extra)
  vim.list_extend(keys, extra)

  local key_width, desc_width = #'Key', 0
  for _, key in ipairs(keys) do
    key_width = math.max(key_width, #key)
    if known_keys[key] then
      desc_width = math.max(desc_width, #known_keys[key][1], #'Description')
    end
  end
  local desc_header = desc_width > 0 and '  Description' .. ('_'):rep(desc_width - #'Description')
    or ''
  out[#out + 1] = ('  %% Key%s%s  Value'):format(('_'):rep(key_width - #'Key'), desc_header)

  for _, key in ipairs(keys) do
    local known = known_keys[key] or { '', 'any' }
    local desc, check, default = known[1], known[2], known[3]
    if key == 'n' and name ~= 'local_mark' then
      default = nil
    end

    local obj = values[key]
    if not obj and default ~= nil then
      obj = { type = type(default) == 'boolean' and 'boolean' or 'integer', value = default }
    end

    if not obj then
      out[#out + 1] = '  # Required key missing: ' .. key
    else
      local err = check_type(check, obj)
      if err then
        out[#out + 1] = '  # ' .. err
      end
      local prefix = '  + ' .. pad(key, key_width) .. '  '
      if desc_width > 0 then
        prefix = prefix .. pad(desc, desc_width) .. '  '
      end
      local text = dump_as(check, obj)
      if
        obj.type == 'array'
        and not err
        and desc_width > 0
        and #prefix + vim.fn.strdisplaywidth(text, #prefix) > 80
      then
        out[#out + 1] = prefix .. '@'
        for _, item in ipairs(obj.value) do
          out[#out + 1] = '  | - ' .. dump(item)
        end
      else
        out[#out + 1] = prefix .. text
      end
    end
  end
end

--- @param out string[]
--- @param name string Entry name
--- @param items nvim.shada.Object[]
local function show_array(out, name, items)
  local expected = array_entries[name]
  local count = #expected
  if name == 'history_entry' then
    local histtype = items[1]
    if #items >= 2 and histtype and histtype.value ~= histtype_search then
      count = 2 -- Only the search history has separators.
    end
  end

  local width = #'Description'
  for _, item in ipairs(expected) do
    width = math.max(width, #item[1])
  end
  out[#out + 1] = ('  @ Description%s  Value'):format(('_'):rep(width - #'Description'))

  for i, obj in ipairs(items) do
    local item = i <= count and expected[i] or { '', 'any' }
    local err = check_type(item[2], obj)
    if err then
      out[#out + 1] = '  # ' .. err
    end
    out[#out + 1] = '  - ' .. pad(item[1], width) .. '  ' .. dump_as(item[2], obj)
  end
  if #items < count then
    out[#out + 1] = '  # Expected more elements in list'
  end
end

--- @param out string[]
--- @param name string? Entry name, nil if unknown
--- @param data nvim.shada.Object
--- @return string? # Error message if the data cannot be shown as a table.
local function show_data(out, name, data)
  if not name then
    out[#out + 1] = '  = ' .. dump(data)
  elseif name == 'buffer_list' then
    if data.type ~= 'array' then
      return ('Unexpected type: %s instead of array'):format(data.type)
    end
    local buffers = {} --- @type table<string, nvim.shada.Object>[]
    for i, item in ipairs(data.value) do
      buffers[i] = item.type == 'map' and map_values(item) or nil
      if not buffers[i] then
        return 'Expected array of maps'
      end
    end
    for i, values in ipairs(buffers) do
      if i > 1 then
        out[#out + 1] = ''
      end
      show_map(out, name, values)
    end
  elseif map_entries[name] then
    if data.type ~= 'map' then
      return ('Unexpected type: %s instead of map'):format(data.type)
    end
    local values = map_values(data)
    if not values then
      return 'Unexpected keys'
    end
    show_map(out, name, values)
  elseif array_entries[name] then
    if data.type ~= 'array' then
      return ('Unexpected type: %s instead of array'):format(data.type)
    end
    show_array(out, name, data.value)
  end
end

--- Converts the contents of a ShaDa file to text.
---
--- @param s string
--- @return string[] lines
function M.decode(s)
  unpack = vim.mpack.Unpacker({ ext = ext_handlers })
  local out = {} --- @type string[]
  local times = {} --- @type table<integer, string>
  local pos, count = 1, 0
  while pos <= #s do
    count = count + 1
    local entry = {} --- @type table<string, nvim.shada.Object>
    for _, field in ipairs({ 'type', 'timestamp', 'length' }) do
      entry[field], pos = read(s, pos)
      if check_type('uint', entry[field]) then
        error(('Entry %d has %s which is not an unsigned integer'):format(count, field), 0)
      end
    end
    local type, timestamp = entry.type.value, entry.timestamp.value --- @type integer, integer
    if type == 0 then
      error(('Entry %d has type which is zero'):format(count), 0)
    end
    local data --- @type nvim.shada.Object
    data, pos = read(s, pos)

    local time = times[timestamp]
    if not time then
      time = vim.fn.strftime(time_format, timestamp)
      times[timestamp] = time
      timestamps[time] = timestamp
    end
    local name = entry_names[type]
    local title = name and name:sub(1, 1):upper() .. name:sub(2):gsub('_', ' ')
      or ('Unknown (%s)'):format(entry.type.hex or ('0x%x'):format(type))
    out[#out + 1] = ('%s with timestamp %s:'):format(title, time)

    local err = show_data(out, name, data)
    if err then
      out[#out + 1] = '  # ' .. err
      out[#out + 1] = '  = ' .. dump(data)
    end
  end
  return out
end

-- Encoding ----------------------------------------------------------------------------------------

local encode = vim.mpack.Packer() -- Faster than vim.mpack.encode() for small values.

--- @param n integer
local function uint32_bytes(n)
  return char(floor(n / 2 ^ 24), floor(n / 2 ^ 16) % 256, floor(n / 256) % 256, n % 256)
end

--- Encodes an integer, given as the upper and lower 32 bits of its absolute value.
---
--- @param hi integer
--- @param lo integer
--- @param neg boolean
--- @return string
local function encode_int(hi, lo, neg)
  if hi < 2 ^ 21 or lo == 0 and hi == 2 ^ 31 and neg then
    return encode((hi * 2 ^ 32 + lo) * (neg and -1 or 1))
  elseif not neg then
    return '\207' .. uint32_bytes(hi) .. uint32_bytes(lo)
  elseif hi >= 2 ^ 31 then
    error('Integer is too small', 0)
  end
  return '\211' .. uint32_bytes(2 ^ 32 - (lo > 0 and 1 or 0) - hi) .. uint32_bytes(-lo % 2 ^ 32)
end

--- @param digits string Decimal, or hexadecimal with "0x"
--- @param neg boolean
--- @return string
local function encode_digits(digits, neg)
  local hex = digits:match('^0x0*(%x*)$')
  if hex then
    if #hex > 16 then
      error('Must have at most 16 hex digits: ' .. digits, 0)
    end
    hex = ('0'):rep(16 - #hex) .. hex
    local hi = tonumber(hex:sub(1, 8), 16) --[[@as integer]]
    local lo = tonumber(hex:sub(9), 16) --[[@as integer]]
    return encode_int(hi, lo, neg)
  end

  digits = digits:gsub('^0+', '')
  if #digits > 20 or (#digits == 20 and digits > '18446744073709551615') then
    error('Integer is too large: ' .. digits, 0)
  end
  -- Use the last 6 digits separately, so that no intermediate result exceeds 2^53.
  local head = tonumber(digits:sub(1, -7)) or 0
  local rest = head % 2 ^ 32 * 1e6 + (tonumber(digits:sub(-6)) or 0)
  local hi = floor(head / 2 ^ 32) * 1000000 + floor(rest / 2 ^ 32)
  return encode_int(hi, floor(rest % 2 ^ 32), neg)
end

--- @param n number
--- @return string
local function encode_float(n)
  -- vim.mpack.encode() encodes 1.0 as integer.
  local float = { [vim.type_idx] = vim.types.float, [vim.val_idx] = n }
  return vim.fn.msgpackdump({ float }, 'B')
end

--- Encodes the header of an array or map.
---
--- @param size integer
--- @param fix integer First byte for sizes below 16
--- @param first integer First byte for other sizes
--- @return string
local function encode_size(size, fix, first)
  if size < 16 then
    return char(fix + size)
  elseif size < 0x10000 then
    return char(first, floor(size / 256), size % 256)
  end
  return char(first + 1) .. uint32_bytes(size)
end

--- @param items string[] Encoded items
local function encode_array(items)
  return encode_size(#items, 0x90, 0xdc) .. table.concat(items)
end

--- @param items string[] Encoded keys and values
local function encode_map(items)
  return encode_size(floor(#items / 2), 0x80, 0xde) .. table.concat(items)
end

--- @param ext integer
--- @param s string
local function encode_ext(ext, s)
  local fixext = ({ 0xd4, 0xd5, [4] = 0xd6, [8] = 0xd7, [16] = 0xd8 })[#s]
  local size = fixext and char(fixext) or #s < 256 and char(0xc7, #s) or '\201' .. uint32_bytes(#s)
  return size .. char(ext % 256) .. s
end

--- @type table<string, string> Encoded value of each name
local names = {
  NIL = '\192',
  FALSE = '\194',
  TRUE = '\195',
  inf = '\203\127\240\0\0\0\0\0\0',
  nan = '\203\127\248\0\0\0\0\0\0',
}
for _, enum in pairs(enums) do
  for value, name in pairs(enum) do
    names[name] = encode(value)
  end
end

local unescapes = { n = '\n', ['0'] = '\0', ['"'] = '"', ['\\'] = '\\' }

--- @param s string Text after the opening quote
--- @param pos integer
--- @return string
--- @return integer pos After the closing quote
local function parse_quoted(s, pos)
  local stop = pos
  while true do
    stop = s:find('["\\]', stop) or error('Invalid string: ' .. s:sub(pos - 1), 0)
    if s:sub(stop, stop) == '"' then
      break
    end
    stop = stop + 2
  end
  local value = s:sub(pos, stop - 1)
  if value:find('\\', 1, true) then
    value = value:gsub('\\(.)([^\\]*)', function(c, rest)
      if unescapes[c] then
        return unescapes[c] .. rest
      end
      return vim.api.nvim_eval('"\\' .. c .. rest .. '"') -- Other escapes are as in Vimscript.
    end)
  end
  return value, stop + 1
end

--- Matches a pattern at a position.
---
--- @param s string
--- @param pos integer
--- @param pattern string Starts with "^".
--- @return integer? pos After the match
--- @return string capture1 Only valid if there is a match, like capture2.
--- @return string capture2
local function match(s, pos, pattern)
  local _, stop, capture1, capture2 = s:find(pattern, pos)
  --- @cast capture1 string
  --- @cast capture2 string
  return stop and stop + 1, capture1, capture2
end

--- @param s string
--- @param pos integer
--- @return integer pos
local function skip_space(s, pos)
  return match(s, pos, '^%s*') or pos
end

--- @param msg string
--- @param s string
--- @param pos integer
local function parse_error(msg, s, pos)
  error(('%s: %s'):format(msg, s:sub(pos)), 0)
end

local encode_value --- @type fun(s: string, pos: integer): string, integer

--- @param s string
--- @param pos integer After the opening bracket
--- @param close ']'|'}'
--- @return string bytes
--- @return integer pos
local function encode_list(s, pos, close)
  local items = {} --- @type string[]
  pos = skip_space(s, pos)
  while s:sub(pos, pos) ~= close do
    items[#items + 1], pos = encode_value(s, pos)
    if close == '}' then
      local value_pos = match(s, pos, '^%s*:')
      if not value_pos then
        parse_error('Expected ":"', s, pos)
      end
      items[#items + 1], pos = encode_value(s, value_pos --[[@as integer]])
    end
    pos = skip_space(s, pos)
    if s:sub(pos, pos) == ',' then
      pos = skip_space(s, pos + 1)
    elseif s:sub(pos, pos) ~= close then
      parse_error(('Expected "," or "%s"'):format(close), s, pos)
    end
  end
  return (close == ']' and encode_array or encode_map)(items), pos + 1
end

--- Encodes the text of a value, as shown by dump_as().
---
--- @param s string
--- @param pos integer
--- @return string bytes
--- @return integer pos
function encode_value(s, pos)
  pos = skip_space(s, pos)
  local c = s:sub(pos, pos)
  if c == '[' then
    return encode_list(s, pos + 1, ']')
  elseif c == '{' then
    return encode_list(s, pos + 1, '}')
  end

  local stop, a, b = match(s, pos, '^=?"')
  if stop then
    a, stop = parse_quoted(s, stop)
    return encode(a), stop
  end

  stop, a = match(s, pos, '^%+%((%-?%d+)%)"')
  if stop then
    local ext = tonumber(a) --[[@as integer]]
    if ext < -128 or ext > 127 then
      parse_error('Invalid type of ext value', s, pos)
    end
    a, stop = parse_quoted(s, stop)
    return encode_ext(ext, a), stop
  end

  stop, a = match(s, pos, "^'\\(%d+)'")
  if stop then
    return encode_digits(a, false), stop
  end
  stop, a = match(s, pos, "^'([^\128-\191][\128-\191]*)'")
  if stop then
    return encode(vim.fn.char2nr(a)), stop
  end

  stop, a = match(s, pos, '^([%a_][%w_]*)')
  if stop then
    if not names[a] then
      parse_error('Unknown name', s, pos)
    end
    return names[a], stop
  end

  stop, a, b = match(s, pos, '^(%-?)(0x%x+)')
  if stop then
    return encode_digits(b, a == '-'), stop
  end
  stop, a = match(s, pos, '^(%-?%d+%.%d+)')
  if stop then
    local exponent_stop, exponent = match(s, stop, '^(e[+-]?%d+)')
    return encode_float(tonumber(a .. (exponent or '')) --[[@as number]]), exponent_stop or stop
  end
  stop, a, b = match(s, pos, '^(%-?)(%d+)')
  if stop then
    return encode_digits(b, a == '-'), stop
  end

  stop = match(s, pos, '^%-inf')
  if stop then
    return encode_float(-math.huge), stop
  end
  stop = match(s, pos, '^%-nan')
  if not stop then
    parse_error('Invalid value', s, pos)
  end
  return names.nan, stop --[[@as integer]]
end

--- @param line string
--- @param pos integer
--- @return string bytes
local function encode_text(line, pos)
  local bytes, stop = encode_value(line, pos)
  if line:find('%S', stop) then
    error('Unexpected text after the value: ' .. line:sub(stop), 0)
  end
  return bytes
end

local defaults = {} --- @type table<string, string> Encoded default value of each key
for key, known in pairs(known_keys) do
  local default = known[3]
  if type(default) == 'boolean' then
    defaults[key] = default and names.TRUE or names.FALSE
  elseif default then
    defaults[key] = encode(default)
  end
end

--- Encodes a map which is shown as a table.
---
--- @param lines string[]
--- @param i integer Line of the table header
--- @return string bytes
--- @return integer i Line after the table
local function encode_map_table(lines, i)
  local line = lines[i] --[[@as string]]
  local stop, key_header, desc_header = match(line, 1, '^  %% (Key_*)(.-)  Value')
  if not stop or not (desc_header == '' or desc_header:find('^  Description_*$')) then
    error('Invalid mapping header: ' .. line, 0)
  end
  local value_pos = 5 + #key_header + #desc_header + 2
  local items = {} --- @type string[]
  i = i + 1
  while lines[i] and lines[i]:find('^  %+') do
    line = lines[i]
    i = i + 1
    local key = line:sub(5, 4 + #key_header):gsub(' *$', '')
    local bytes --- @type string
    if line:sub(value_pos) == '@' then
      local array = {} --- @type string[]
      while lines[i] and lines[i]:find('^  |') do
        if lines[i]:sub(5, 5) ~= '-' then
          error('Expected hyphen-minus at column 5: ' .. lines[i], 0)
        end
        array[#array + 1] = encode_text(lines[i], 6)
        i = i + 1
      end
      bytes = encode_array(array)
    else
      bytes = encode_text(line, value_pos)
    end
    if bytes ~= defaults[key] then
      items[#items + 1] = encode(key)
      items[#items + 1] = bytes
    end
  end
  return encode_map(items), i
end

--- Encodes an array which is shown as a table.
---
--- @param lines string[]
--- @param i integer Line of the table header
--- @return string bytes
--- @return integer i Line after the table
local function encode_array_table(lines, i)
  local line = lines[i] --[[@as string]]
  local stop, desc_header = match(line, 1, '^  @ (.-)Value')
  if not stop or not (desc_header == '' or desc_header:find('^Description_*  $')) then
    error('Invalid array header: ' .. line, 0)
  end
  local value_pos = 5 + #desc_header
  local items = {} --- @type string[]
  i = i + 1
  while lines[i] and lines[i]:find('^  %-') do
    items[#items + 1] = encode_text(lines[i], value_pos)
    i = i + 1
  end
  return encode_array(items), i
end

--- @param time string
--- @return integer
local function parse_time(time)
  local timestamp = timestamps[time]
  if not timestamp then
    local year, month, day, hour, min, sec = time:match('^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)$')
    timestamp = os.time({
      year = tonumber(year) --[[@as integer]],
      month = tonumber(month) --[[@as integer]],
      day = tonumber(day) --[[@as integer]],
      hour = tonumber(hour) --[[@as integer]],
      min = tonumber(min) --[[@as integer]],
      sec = tonumber(sec) --[[@as integer]],
    })
    -- os.time() accepts dates which do not exist.
    if not timestamp or timestamp < 0 or vim.fn.strftime(time_format, timestamp) ~= time then
      error('Invalid timestamp: ' .. time, 0)
    end
    timestamps[time] = timestamp
  end
  return timestamp
end

--- @param type string Encoded type
--- @param timestamp integer
--- @param data string Encoded data
local function encode_entry(type, timestamp, data)
  return type .. encode(timestamp) .. encode(#data) .. data
end

--- @param lines string[]
--- @param i integer Line of the entry header
--- @return string type Encoded type
--- @return string bytes
--- @return integer i Line after the entry
local function encode_entry_lines(lines, i)
  local time_pattern = '%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%d'
  local line = lines[i] --[[@as string]]
  local stop, title, time = match(line, 1, '^(.-) with timestamp (' .. time_pattern .. '):$')
  if not stop then
    error('Header has invalid format: ' .. line, 0)
  end
  local name = title:sub(1, 1):lower() .. title:sub(2):gsub(' ', '_')
  local hex = name:match('^unknown_%((0x%x+)%)$')
  local entry_type = entry_types[name]
  if not hex and not entry_type then
    error('Unknown type ' .. title, 0)
  end
  local type_bytes = hex and encode_digits(hex, false) or encode(entry_type)

  local items = {} --- @type string[]
  local is_list = name == 'buffer_list' and lines[i + 1] and lines[i + 1]:find('^  %%') ~= nil
  i = i + 1
  while lines[i] and lines[i]:sub(1, 1) == ' ' do
    local kind = lines[i]:match('^  (.)')
    if kind == '=' then
      items[#items + 1] = encode_text(lines[i], 5)
      i = i + 1
    elseif kind == '%' then
      items[#items + 1], i = encode_map_table(lines, i)
    elseif kind == '@' then
      items[#items + 1], i = encode_array_table(lines, i)
    else
      error('Unrecognized line: ' .. lines[i], 0)
    end
  end

  local data --- @type string
  if is_list or #items > 1 then
    data = encode_array(items)
  elseif #items == 1 then
    data = items[1]
  elseif array_entries[name] or name == 'buffer_list' then
    data = encode_array({})
  else
    data = map_entries[name] and encode_map({}) or names.NIL
  end
  return type_bytes, encode_entry(type_bytes, parse_time(time), data), i
end

--- @param name string
local function is_enabled(name)
  local value = vim.g[name]
  return value ~= 0 and value ~= false
end

--- Converts text to the contents of a ShaDa file.
---
--- @param lines string[]
--- @return string
function M.encode(lines)
  -- Skip comments and empty lines.
  --- @param line string
  lines = vim.tbl_filter(function(line)
    return line:find('^%s*[^%s#]') ~= nil
  end, lines)

  local header_type = encode(entry_types.header)
  local out = {} --- @type string[]
  if is_enabled('shada#add_own_header') then
    local version = { encode('version'), encode(vim.v.version) }
    local generator = { encode('generator'), encode('shada.vim') }
    local data = encode_map(vim.list_extend(generator, version))
    out[1] = encode_entry(header_type, os.time(), data)
  end

  local keep_header = is_enabled('shada#keep_old_header')
  local i = 1
  while i <= #lines do
    local type, bytes --- @type string, string
    type, bytes, i = encode_entry_lines(lines, i)
    if keep_header or type ~= header_type then
      out[#out + 1] = bytes
    end
  end
  return table.concat(out)
end

return M
