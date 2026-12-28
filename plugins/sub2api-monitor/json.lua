-- 纯 LuaJIT 2.1 (Lua 5.1 语义) JSON 编解码模块
-- 支持 UTF-8、\uXXXX（含 UTF-16 代理对）、科学计数法、嵌套深度限制，并安全返回错误而非抛出未捕获异常

local bit = require "bit"

local M = {}

local MAX_DEPTH = 64

-- null 哨兵（解码 JSON null 时转为 nil；编码时可传 M.null）
M.null = setmetatable({}, {
  __tostring = function() return "null" end,
})

local function codepoint_to_utf8(cp)
  if cp < 0 or cp > 0x10FFFF then
    return "?"
  end
  if cp <= 0x7F then
    return string.char(cp)
  elseif cp <= 0x7FF then
    return string.char(
      bit.bor(0xC0, bit.rshift(cp, 6)),
      bit.bor(0x80, bit.band(cp, 0x3F))
    )
  elseif cp <= 0xFFFF then
    return string.char(
      bit.bor(0xE0, bit.rshift(cp, 12)),
      bit.bor(0x80, bit.band(bit.rshift(cp, 6), 0x3F)),
      bit.bor(0x80, bit.band(cp, 0x3F))
    )
  else
    return string.char(
      bit.bor(0xF0, bit.rshift(cp, 18)),
      bit.bor(0x80, bit.band(bit.rshift(cp, 12), 0x3F)),
      bit.bor(0x80, bit.band(bit.rshift(cp, 6), 0x3F)),
      bit.bor(0x80, bit.band(cp, 0x3F))
    )
  end
end

local ESCAPE_MAP = {
  ['"'] = '"',
  ['\\'] = '\\',
  ['/'] = '/',
  ['b'] = '\b',
  ['f'] = '\f',
  ['n'] = '\n',
  ['r'] = '\r',
  ['t'] = '\t',
}

local ENCODE_ESCAPE = {
  ['"'] = '\\"',
  ['\\'] = '\\\\',
  ['\b'] = '\\b',
  ['\f'] = '\\f',
  ['\n'] = '\\n',
  ['\r'] = '\\r',
  ['\t'] = '\\t',
}

local function skip_ws(s, pos)
  local _, e = s:find("^[ \t\r\n]+", pos)
  return e and (e + 1) or pos
end

local function parse_hex4(s, pos)
  local hex = s:sub(pos, pos + 3)
  if #hex ~= 4 or not hex:match("^[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]$") then
    return nil
  end
  return tonumber(hex, 16)
end

local parse_value

local function parse_string(s, pos)
  -- pos 指向开头的 '"'
  local len = #s
  local i = pos + 1
  local buf = {}
  local chunk_start = i

  while i <= len do
    local b = s:byte(i)
    if b == 34 then -- '"'
      if i > chunk_start then
        buf[#buf + 1] = s:sub(chunk_start, i - 1)
      end
      return table.concat(buf), i + 1
    elseif b == 92 then -- '\\'
      if i > chunk_start then
        buf[#buf + 1] = s:sub(chunk_start, i - 1)
      end
      local esc = s:sub(i + 1, i + 1)
      if esc == "" then
        return nil, nil, "未闭合的转义序列"
      elseif esc == "u" then
        local cp = parse_hex4(s, i + 2)
        if not cp then
          return nil, nil, "无效的 \\u 转义"
        end
        i = i + 6
        if cp >= 0xD800 and cp <= 0xDBFF then
          if s:sub(i, i + 1) == "\\u" then
            local low = parse_hex4(s, i + 2)
            if low and low >= 0xDC00 and low <= 0xDFFF then
              cp = 0x10000 + bit.lshift(cp - 0xD800, 10) + (low - 0xDC00)
              i = i + 6
            else
              cp = 0xFFFD
            end
          else
            cp = 0xFFFD
          end
        elseif cp >= 0xDC00 and cp <= 0xDFFF then
          cp = 0xFFFD
        end
        buf[#buf + 1] = codepoint_to_utf8(cp)
        chunk_start = i
      else
        local mapped = ESCAPE_MAP[esc]
        if not mapped then
          return nil, nil, "未知转义字符: \\" .. esc
        end
        buf[#buf + 1] = mapped
        i = i + 2
        chunk_start = i
      end
    elseif b < 0x20 then
      return nil, nil, "字符串包含未转义的控制字符"
    else
      i = i + 1
    end
  end

  return nil, nil, "未闭合的字符串"
end

local function parse_number(s, pos)
  local num_str = s:match("^-?%d+%.?%d*[eE]?[+-]?%d*", pos)
  if not num_str or num_str == "" then
    return nil, nil, "无效的数字"
  end
  -- 严格校验 JSON 数字格式（不允许前导零如 01、末尾小数点如 1.、孤立 e 等）
  if not num_str:match("^-?0$")
    and not num_str:match("^-?[1-9]%d*$")
    and not num_str:match("^-?0%.%d+$")
    and not num_str:match("^-?[1-9]%d*%.%d+$")
    and not num_str:match("^-?0[eE][+-]?%d+$")
    and not num_str:match("^-?[1-9]%d*[eE][+-]?%d+$")
    and not num_str:match("^-?0%.%d+[eE][+-]?%d+$")
    and not num_str:match("^-?[1-9]%d*%.%d+[eE][+-]?%d+$")
  then
    return nil, nil, "非法数字格式: " .. num_str
  end
  local n = tonumber(num_str)
  if not n then
    return nil, nil, "数字解析失败: " .. num_str
  end
  return n, pos + #num_str
end

local function parse_array(s, pos, depth)
  if depth > MAX_DEPTH then
    return nil, nil, "JSON 嵌套深度超过上限"
  end
  local arr = {}
  local idx = 0
  pos = skip_ws(s, pos + 1)
  if s:byte(pos) == 93 then -- ']'
    return arr, pos + 1
  end
  while true do
    local val, next_pos, err = parse_value(s, pos, depth + 1)
    if err then
      return nil, nil, err
    end
    idx = idx + 1
    arr[idx] = val
    pos = skip_ws(s, next_pos)
    local b = s:byte(pos)
    if b == 93 then -- ']'
      return arr, pos + 1
    elseif b == 44 then -- ','
      pos = skip_ws(s, pos + 1)
    else
      return nil, nil, "数组期望 ',' 或 ']'"
    end
  end
end

local function parse_object(s, pos, depth)
  if depth > MAX_DEPTH then
    return nil, nil, "JSON 嵌套深度超过上限"
  end
  local obj = {}
  pos = skip_ws(s, pos + 1)
  if s:byte(pos) == 125 then -- '}'
    return obj, pos + 1
  end
  while true do
    if s:byte(pos) ~= 34 then
      return nil, nil, "对象键必须为字符串"
    end
    local key, next_pos, err = parse_string(s, pos)
    if err then
      return nil, nil, err
    end
    pos = skip_ws(s, next_pos)
    if s:byte(pos) ~= 58 then -- ':'
      return nil, nil, "对象键后期望 ':'"
    end
    pos = skip_ws(s, pos + 1)
    local val
    val, next_pos, err = parse_value(s, pos, depth + 1)
    if err then
      return nil, nil, err
    end
    -- JSON null 转为 nil（避免 Lua 中哨兵被当成 truthy）
    obj[key] = val
    pos = skip_ws(s, next_pos)
    local b = s:byte(pos)
    if b == 125 then -- '}'
      return obj, pos + 1
    elseif b == 44 then -- ','
      pos = skip_ws(s, pos + 1)
    else
      return nil, nil, "对象期望 ',' 或 '}'"
    end
  end
end

parse_value = function(s, pos, depth)
  pos = skip_ws(s, pos)
  local b = s:byte(pos)
  if not b then
    return nil, nil, "意外的输入结束"
  end
  if b == 123 then -- '{'
    return parse_object(s, pos, depth)
  elseif b == 91 then -- '['
    return parse_array(s, pos, depth)
  elseif b == 34 then -- '"'
    return parse_string(s, pos)
  elseif b == 116 then -- 't'
    if s:sub(pos, pos + 3) == "true" then
      return true, pos + 4
    end
    return nil, nil, "无效的字面量"
  elseif b == 102 then -- 'f'
    if s:sub(pos, pos + 4) == "false" then
      return false, pos + 5
    end
    return nil, nil, "无效的字面量"
  elseif b == 110 then -- 'n'
    if s:sub(pos, pos + 3) == "null" then
      return nil, pos + 4
    end
    return nil, nil, "无效的字面量"
  elseif b == 45 or (b >= 48 and b <= 57) then
    return parse_number(s, pos)
  else
    return nil, nil, "意外字符 (pos " .. tostring(pos) .. ")"
  end
end

--- 安全解码 JSON 字符串；失败返回 nil, err
---@param s any
---@return any value
---@return string? err
function M.decode(s)
  if type(s) ~= "string" then
    return nil, "输入不是字符串"
  end
  local start = 1
  -- 跳过可选 UTF-8 BOM
  if s:sub(1, 3) == "\239\187\191" then
    start = 4
  end
  local pos = skip_ws(s, start)
  if pos > #s then
    return nil, "空 JSON 内容"
  end
  local val, next_pos, err = parse_value(s, pos, 1)
  if err then
    return nil, err
  end
  next_pos = skip_ws(s, next_pos)
  if next_pos <= #s then
    return nil, "JSON 尾部存在多余内容"
  end
  return val, nil
end

local function encode_string(s)
  local escaped = s:gsub('[%z\1-\31"\\]', function(ch)
    local mapped = ENCODE_ESCAPE[ch]
    if mapped then
      return mapped
    end
    return string.format("\\u%04x", string.byte(ch))
  end)
  return '"' .. escaped .. '"'
end

local function is_array(t)
  local max_idx = 0
  local count = 0
  for k, _ in pairs(t) do
    if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then
      return false, 0
    end
    if k > max_idx then
      max_idx = k
    end
    count = count + 1
  end
  if count == 0 then
    -- 空表：若带 __island_array 元标记则编码为 []，否则编码为 {}
    local mt = getmetatable(t)
    if mt and mt.__island_array == true then
      return true, 0
    end
    return false, 0
  end
  if max_idx ~= count then
    return false, 0
  end
  return true, max_idx
end

local function encode_value(val, seen, depth)
  if depth > MAX_DEPTH then
    return nil, "JSON 编码深度超过上限"
  end
  if val == nil or val == M.null then
    return "null"
  end
  local t = type(val)
  if t == "boolean" then
    return val and "true" or "false"
  elseif t == "number" then
    if val ~= val or val == math.huge or val == -math.huge then
      return nil, "不支持编码 NaN 或 Inf"
    end
    return string.format("%.14g", val)
  elseif t == "string" then
    return encode_string(val)
  elseif t == "table" then
    if seen[val] then
      return nil, "检测到循环引用"
    end
    seen[val] = true
    local arr, arr_len = is_array(val)
    local parts = {}
    if arr then
      for i = 1, arr_len do
        local encoded, err = encode_value(val[i], seen, depth + 1)
        if err then
          seen[val] = nil
          return nil, err
        end
        parts[i] = encoded
      end
      seen[val] = nil
      return "[" .. table.concat(parts, ",") .. "]"
    else
      local keys = {}
      for k, _ in pairs(val) do
        if type(k) ~= "string" then
          seen[val] = nil
          return nil, "对象键必须为字符串"
        end
        keys[#keys + 1] = k
      end
      table.sort(keys)
      for i = 1, #keys do
        local k = keys[i]
        local encoded, err = encode_value(val[k], seen, depth + 1)
        if err then
          seen[val] = nil
          return nil, err
        end
        parts[i] = encode_string(k) .. ":" .. encoded
      end
      seen[val] = nil
      return "{" .. table.concat(parts, ",") .. "}"
    end
  end
  return nil, "不支持编码类型: " .. t
end

--- 安全编码 Lua 值为 JSON 字符串；失败返回 nil, err
---@param val any
---@return string? json
---@return string? err
function M.encode(val)
  return encode_value(val, {}, 1)
end

return M
