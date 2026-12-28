-- kernel/multi/json.lua -- 纯 Lua 跨版本 RFC 8259 JSON 编解码器（Lua 5.1 / LuaJIT / 5.3 / 5.4 / 5.5）。
-- 硬约束：零引擎 API、零 io/os/debug、零全局状态、零动态执行；确定性键序输出。

local util = require("kernel.util")

local M = {}

local DEFAULT_MAX_DEPTH = 64
local HARD_MAX_DEPTH = 256
local DEFAULT_MAX_BYTES = 16 * 1024 * 1024 -- 16 MiB
local DEFAULT_MAX_NODES = 200000
local MAX_SAFE_INT = 9007199254740991 -- 2^53 - 1

local ESCAPE_ENCODE = {
    ['"'] = '\\"',
    ['\\'] = '\\\\',
    ['\b'] = '\\b',
    ['\f'] = '\\f',
    ['\n'] = '\\n',
    ['\r'] = '\\r',
    ['\t'] = '\\t',
}

local ESCAPE_DECODE = {
    ['"'] = '"',
    ['\\'] = '\\',
    ['/'] = '/',
    b = '\b',
    f = '\f',
    n = '\n',
    r = '\r',
    t = '\t',
}

local function encode_utf8(cp)
    if cp <= 0x7F then
        return string.char(cp)
    elseif cp <= 0x7FF then
        local b1 = 0xC0 + math.floor(cp / 64)
        local b2 = 0x80 + (cp % 64)
        return string.char(b1, b2)
    elseif cp <= 0xFFFF then
        local b1 = 0xE0 + math.floor(cp / 4096)
        local rem = cp % 4096
        local b2 = 0x80 + math.floor(rem / 64)
        local b3 = 0x80 + (rem % 64)
        return string.char(b1, b2, b3)
    elseif cp <= 0x10FFFF then
        local b1 = 0xF0 + math.floor(cp / 262144)
        local rem1 = cp % 262144
        local b2 = 0x80 + math.floor(rem1 / 4096)
        local rem2 = rem1 % 4096
        local b3 = 0x80 + math.floor(rem2 / 64)
        local b4 = 0x80 + (rem2 % 64)
        return string.char(b1, b2, b3, b4)
    end
    util.fail("invalid_argument", "json.decode: Unicode 码点越界: " .. tostring(cp))
end

local function normalize_options(options)
    if options == nil then
        return {
            max_depth = DEFAULT_MAX_DEPTH,
            max_bytes = DEFAULT_MAX_BYTES,
            max_nodes = DEFAULT_MAX_NODES,
            empty_table_as = "object",
            reject_duplicate_keys = false,
        }
    end
    if type(options) ~= "table" then
        util.fail("invalid_argument", "json 选项必须是表或 nil。")
    end
    local max_depth = options.max_depth
    if max_depth == nil then
        max_depth = DEFAULT_MAX_DEPTH
    elseif not util.is_integer(max_depth) or max_depth < 1 or max_depth > HARD_MAX_DEPTH then
        util.fail("invalid_argument", "json options.max_depth 必须是 1..256 的整数。")
    end
    local max_bytes = options.max_bytes
    if max_bytes == nil then
        max_bytes = DEFAULT_MAX_BYTES
    elseif not util.is_integer(max_bytes) or max_bytes < 1 then
        util.fail("invalid_argument", "json options.max_bytes 必须是正整数。")
    end
    local max_nodes = options.max_nodes
    if max_nodes == nil then
        max_nodes = DEFAULT_MAX_NODES
    elseif not util.is_integer(max_nodes) or max_nodes < 1 then
        util.fail("invalid_argument", "json options.max_nodes 必须是正整数。")
    end
    local empty_table_as = options.empty_table_as
    if empty_table_as == nil then
        empty_table_as = "object"
    elseif empty_table_as ~= "object" and empty_table_as ~= "array" then
        util.fail("invalid_argument", "json options.empty_table_as 仅支持 'object' 或 'array'。")
    end
    local reject_dup = options.reject_duplicate_keys == true
    return {
        max_depth = max_depth,
        max_bytes = max_bytes,
        max_nodes = max_nodes,
        empty_table_as = empty_table_as,
        reject_duplicate_keys = reject_dup,
    }
end

local function escape_char(ch)
    local esc = ESCAPE_ENCODE[ch]
    if esc then
        return esc
    end
    local byte = string.byte(ch)
    if byte < 0x20 then
        return string.format("\\u%04x", byte)
    end
    return ch
end

-- 严格校验 RFC 3629 UTF-8 字节序列（兼容 Lua 5.1..5.5 / LuaJIT，零 bit 库依赖）。
local function validate_utf8(str, label)
    if not string.find(str, "[\128-\255]") then
        return
    end
    local len = #str
    local i = 1
    while i <= len do
        local b1 = string.byte(str, i)
        if b1 < 0x80 then
            i = i + 1
        elseif b1 >= 0xC2 and b1 <= 0xDF then
            local b2 = string.byte(str, i + 1)
            if not b2 or b2 < 0x80 or b2 > 0xBF then
                util.fail("invalid_argument", label .. ": 非法 2 字节 UTF-8 序列 @" .. tostring(i))
            end
            i = i + 2
        elseif b1 >= 0xE0 and b1 <= 0xEF then
            local b2, b3 = string.byte(str, i + 1, i + 2)
            if not b2 or not b3 or b3 < 0x80 or b3 > 0xBF then
                util.fail("invalid_argument", label .. ": 非法 3 字节 UTF-8 序列 @" .. tostring(i))
            end
            if b1 == 0xE0 then
                if b2 < 0xA0 or b2 > 0xBF then
                    util.fail("invalid_argument", label .. ": 过长 3 字节 UTF-8 序列 @" .. tostring(i))
                end
            elseif b1 == 0xED then
                -- 禁止 UTF-16 代理区 U+D800..U+DFFF
                if b2 < 0x80 or b2 > 0x9F then
                    util.fail("invalid_argument", label .. ": UTF-8 不允许代理项码点 @" .. tostring(i))
                end
            elseif b2 < 0x80 or b2 > 0xBF then
                util.fail("invalid_argument", label .. ": 非法 3 字节 UTF-8 续字节 @" .. tostring(i))
            end
            i = i + 3
        elseif b1 >= 0xF0 and b1 <= 0xF4 then
            local b2, b3, b4 = string.byte(str, i + 1, i + 3)
            if not b2 or not b3 or not b4 or b3 < 0x80 or b3 > 0xBF or b4 < 0x80 or b4 > 0xBF then
                util.fail("invalid_argument", label .. ": 非法 4 字节 UTF-8 序列 @" .. tostring(i))
            end
            if b1 == 0xF0 then
                if b2 < 0x90 or b2 > 0xBF then
                    util.fail("invalid_argument", label .. ": 过长 4 字节 UTF-8 序列 @" .. tostring(i))
                end
            elseif b1 == 0xF4 then
                if b2 < 0x80 or b2 > 0x8F then
                    util.fail("invalid_argument", label .. ": UTF-8 码点超过 U+10FFFF @" .. tostring(i))
                end
            elseif b2 < 0x80 or b2 > 0xBF then
                util.fail("invalid_argument", label .. ": 非法 4 字节 UTF-8 续字节 @" .. tostring(i))
            end
            i = i + 4
        else
            util.fail("invalid_argument", label .. ": 非法 UTF-8 起始字节 @" .. tostring(i))
        end
    end
end

local function encode_string(str)
    validate_utf8(str, "json.encode")
    if not string.find(str, '[%c"\\]') then
        return '"' .. str .. '"'
    end
    return '"' .. string.gsub(str, '[%c"\\]', escape_char) .. '"'
end

local function classify_table(tbl, empty_table_as)
    local key_count = 0
    local max_index = 0
    local has_string = false
    for k in pairs(tbl) do
        key_count = key_count + 1
        local tk = type(k)
        if tk == "number" then
            if not util.is_integer(k) or k < 1 or has_string then
                util.fail("invalid_argument", "json.encode 不支持稀疏数组或混合键表。")
            end
            if k > max_index then
                max_index = k
            end
        elseif tk == "string" then
            if max_index > 0 then
                util.fail("invalid_argument", "json.encode 不支持数组与字符串键混合的表。")
            end
            has_string = true
        else
            util.fail("invalid_argument", "json.encode 仅支持字符串键或连续正整数数组键，实际键类型: " .. tk)
        end
    end
    if key_count == 0 then
        return empty_table_as, 0
    end
    if max_index > 0 then
        if max_index ~= key_count then
            util.fail("invalid_argument", "json.encode 不支持含空洞的稀疏数组。")
        end
        return "array", max_index
    end
    return "object", key_count
end

local function encode_value(value, opts, depth, seen)
    opts.nodes = (opts.nodes or 0) + 1
    if opts.nodes > opts.max_nodes then
        util.fail("invalid_argument", "json.encode 节点数量超过上限 " .. tostring(opts.max_nodes))
    end
    local tv = type(value)
    if tv == "nil" then
        return "null"
    elseif tv == "boolean" then
        return value and "true" or "false"
    elseif tv == "number" then
        if value ~= value or value == math.huge or value == -math.huge then
            util.fail("invalid_argument", "json.encode 不支持 NaN 或 ±Inf: " .. tostring(value))
        end
        if math.floor(value) == value and math.abs(value) <= MAX_SAFE_INT then
            local normalized = (value == 0) and 0 or value
            return string.format("%.0f", normalized)
        end
        -- Lua 5.3+ 精确输出 64 位整数（超出 ±2^53 时避免浮点科学计数法失真）
        if math.type ~= nil and math.type(value) == "integer" then
            return string.format("%d", value)
        end
        local s = string.format("%.17g", value)
        -- 规避欧洲等进程 LC_NUMERIC 将小数点输出为逗号导致的非法 JSON
        if string.find(s, ",", 1, true) ~= nil then
            s = (string.gsub(s, ",", "."))
        end
        return s
    elseif tv == "string" then
        return encode_string(value)
    elseif tv == "table" then
        if seen[value] then
            util.fail("invalid_argument", "json.encode 检测到循环引用。")
        end
        if depth > opts.max_depth then
            util.fail("invalid_argument", "json.encode 嵌套深度超过上限 " .. tostring(opts.max_depth))
        end
        seen[value] = true
        local kind, count = classify_table(value, opts.empty_table_as)
        if count == 0 then
            seen[value] = nil
            return kind == "array" and "[]" or "{}"
        end
        local parts = {}
        if kind == "array" then
            parts[1] = "["
            for i = 1, count do
                if i > 1 then
                    parts[#parts + 1] = ","
                end
                parts[#parts + 1] = encode_value(value[i], opts, depth + 1, seen)
            end
            parts[#parts + 1] = "]"
        else
            local keys = {}
            for k in pairs(value) do
                keys[#keys + 1] = k
            end
            table.sort(keys)
            parts[1] = "{"
            local wrote = false
            for _, k in ipairs(keys) do
                local v = value[k]
                if v ~= nil then
                    if wrote then
                        parts[#parts + 1] = ","
                    end
                    parts[#parts + 1] = encode_string(k)
                    parts[#parts + 1] = ":"
                    parts[#parts + 1] = encode_value(v, opts, depth + 1, seen)
                    wrote = true
                end
            end
            parts[#parts + 1] = "}"
        end
        seen[value] = nil
        return table.concat(parts)
    end
    util.fail("invalid_argument", "json.encode 不支持的值类型: " .. tv)
end

function M.encode(value, options)
    local opts = normalize_options(options)
    local out = encode_value(value, opts, 1, {})
    if #out > opts.max_bytes then
        util.fail("invalid_argument", "json.encode 输出字节数超过上限 " .. tostring(opts.max_bytes))
    end
    return out
end

local function skip_ws(text, pos)
    local b = string.byte(text, pos)
    if b ~= 32 and b ~= 9 and b ~= 10 and b ~= 13 then
        return pos
    end
    return string.find(text, "[^ \t\r\n]", pos + 1) or (#text + 1)
end

local function parse_hex4(text, pos)
    local hex = string.sub(text, pos, pos + 3)
    if #hex < 4 or not hex:match("^[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]$") then
        util.fail("invalid_argument", "json.decode: 非法 \\u 转义 @" .. tostring(pos))
    end
    return tonumber(hex, 16)
end

local function parse_string(text, pos)
    pos = pos + 1
    local start = pos
    local out = nil
    while true do
        local hit = string.find(text, '[%c"\\]', pos)
        if not hit then
            util.fail("invalid_argument", "json.decode: 字符串未闭合。")
        end
        local ch = string.sub(text, hit, hit)
        if ch == '"' then
            local decoded
            if out == nil then
                decoded = string.sub(text, start, hit - 1)
            else
                if hit > start then
                    out[#out + 1] = string.sub(text, start, hit - 1)
                end
                decoded = table.concat(out)
            end
            validate_utf8(decoded, "json.decode")
            return decoded, hit + 1
        elseif ch == "\\" then
            if out == nil then
                out = {}
            end
            if hit > start then
                out[#out + 1] = string.sub(text, start, hit - 1)
            end
            local esc = string.sub(text, hit + 1, hit + 1)
            if esc == "" then
                util.fail("invalid_argument", "json.decode: 字符串转义未闭合 @" .. tostring(hit))
            end
            local simple = ESCAPE_DECODE[esc]
            if simple then
                out[#out + 1] = simple
                pos = hit + 2
            elseif esc == "u" then
                local cp = parse_hex4(text, hit + 2)
                pos = hit + 6
                if cp >= 0xD800 and cp <= 0xDBFF then
                    if string.sub(text, pos, pos + 1) ~= "\\u" then
                        util.fail("invalid_argument", "json.decode: 孤立的高代理项 @" .. tostring(pos))
                    end
                    local low = parse_hex4(text, pos + 2)
                    if low < 0xDC00 or low > 0xDFFF then
                        util.fail("invalid_argument", "json.decode: 非法低代理项 @" .. tostring(pos))
                    end
                    cp = 0x10000 + (cp - 0xD800) * 1024 + (low - 0xDC00)
                    pos = pos + 6
                elseif cp >= 0xDC00 and cp <= 0xDFFF then
                    util.fail("invalid_argument", "json.decode: 非法孤立低代理项 @" .. tostring(pos))
                end
                out[#out + 1] = encode_utf8(cp)
            else
                util.fail("invalid_argument", "json.decode: 未知转义 \\" .. esc .. " @" .. tostring(hit))
            end
            start = pos
        else
            local byte = string.byte(ch)
            if byte < 0x20 then
                util.fail("invalid_argument", "json.decode: 字符串含未转义控制字符 @" .. tostring(hit))
            end
            -- 0x7F DEL 允许作为 JSON 字符串内合法字符原样保留，仅跳过继续扫描。
            pos = hit + 1
        end
    end
end

local function parse_number(text, pos)
    local s, e = string.find(text, "^%-?%d+%.?%d*[eE]?[%+%-]?%d*", pos)
    if not s then
        util.fail("invalid_argument", "json.decode: 非法数字 @" .. tostring(pos))
    end
    local raw = string.sub(text, s, e)
    -- Strict RFC 8259 check: no leading zero except "0", no trailing '.', valid exponent digits.
    if not (raw:match("^%-?0$")
        or raw:match("^%-?[1-9]%d*$")
        or raw:match("^%-?0%.%d+$")
        or raw:match("^%-?[1-9]%d*%.%d+$")
        or raw:match("^%-?0[eE][%+%-]?%d+$")
        or raw:match("^%-?[1-9]%d*[eE][%+%-]?%d+$")
        or raw:match("^%-?0%.%d+[eE][%+%-]?%d+$")
        or raw:match("^%-?[1-9]%d*%.%d+[eE][%+%-]?%d+$")) then
        util.fail("invalid_argument", "json.decode: 数字格式不符合 RFC 8259: " .. raw)
    end
    local num = tonumber(raw)
    if not num or num == math.huge or num == -math.huge then
        util.fail("invalid_argument", "json.decode: 数字解析溢出: " .. raw)
    end
    return num, e + 1
end

local parse_value

local function parse_array(text, pos, opts, depth)
    if depth > opts.max_depth then
        util.fail("invalid_argument", "json.decode 嵌套深度超过上限 " .. tostring(opts.max_depth))
    end
    pos = skip_ws(text, pos + 1)
    local out = {}
    if string.sub(text, pos, pos) == "]" then
        return out, pos + 1
    end
    local idx = 1
    while true do
        local val
        val, pos = parse_value(text, skip_ws(text, pos), opts, depth + 1)
        if val == nil then
            util.fail("invalid_argument", "json.decode: 数组不支持 null 元素（Lua 数组不能含 nil 空洞） @" .. tostring(pos))
        end
        out[idx] = val
        idx = idx + 1
        pos = skip_ws(text, pos)
        local ch = string.sub(text, pos, pos)
        if ch == "," then
            pos = pos + 1
        elseif ch == "]" then
            return out, pos + 1
        else
            util.fail("invalid_argument", "json.decode: 数组缺少 ',' 或 ']' @" .. tostring(pos))
        end
    end
end

local function parse_object(text, pos, opts, depth)
    if depth > opts.max_depth then
        util.fail("invalid_argument", "json.decode 嵌套深度超过上限 " .. tostring(opts.max_depth))
    end
    pos = skip_ws(text, pos + 1)
    local out = {}
    local seen_keys = opts.reject_duplicate_keys and {} or nil
    if string.sub(text, pos, pos) == "}" then
        return out, pos + 1
    end
    while true do
        pos = skip_ws(text, pos)
        if string.sub(text, pos, pos) ~= '"' then
            util.fail("invalid_argument", "json.decode: 对象键必须是字符串 @" .. tostring(pos))
        end
        local key
        key, pos = parse_string(text, pos)
        pos = skip_ws(text, pos)
        if string.sub(text, pos, pos) ~= ":" then
            util.fail("invalid_argument", "json.decode: 对象缺少 ':' @" .. tostring(pos))
        end
        local val
        val, pos = parse_value(text, skip_ws(text, pos + 1), opts, depth + 1)
        if seen_keys ~= nil then
            if seen_keys[key] then
                util.fail("invalid_argument", "json.decode: 对象包含重复键 '" .. tostring(key) .. "' @" .. tostring(pos))
            end
            seen_keys[key] = true
        end
        out[key] = val
        pos = skip_ws(text, pos)
        local ch = string.sub(text, pos, pos)
        if ch == "," then
            pos = pos + 1
        elseif ch == "}" then
            return out, pos + 1
        else
            util.fail("invalid_argument", "json.decode: 对象缺少 ',' 或 '}' @" .. tostring(pos))
        end
    end
end

parse_value = function(text, pos, opts, depth)
    opts.nodes = (opts.nodes or 0) + 1
    if opts.nodes > opts.max_nodes then
        util.fail("invalid_argument", "json.decode 节点数量超过上限 " .. tostring(opts.max_nodes))
    end
    pos = skip_ws(text, pos)
    local ch = string.sub(text, pos, pos)
    if ch == "{" then
        return parse_object(text, pos, opts, depth)
    elseif ch == "[" then
        return parse_array(text, pos, opts, depth)
    elseif ch == '"' then
        return parse_string(text, pos)
    elseif ch == "-" or (ch >= "0" and ch <= "9") then
        return parse_number(text, pos)
    elseif string.sub(text, pos, pos + 3) == "true" then
        return true, pos + 4
    elseif string.sub(text, pos, pos + 4) == "false" then
        return false, pos + 5
    elseif string.sub(text, pos, pos + 3) == "null" then
        return nil, pos + 4
    end
    util.fail("invalid_argument", "json.decode: 意外字符 '" .. ch .. "' @" .. tostring(pos))
end

function M.decode(text, options)
    if type(text) ~= "string" then
        util.fail("invalid_argument", "json.decode 需要字符串，实际: " .. type(text))
    end
    local opts = normalize_options(options)
    if #text > opts.max_bytes then
        util.fail("invalid_argument", "json.decode 输入字节数超过上限 " .. tostring(opts.max_bytes))
    end
    opts.nodes = 0
    local value, pos = parse_value(text, 1, opts, 1)
    pos = skip_ws(text, pos)
    if pos <= #text then
        util.fail("invalid_argument", "json.decode: 末尾有多余内容 @" .. tostring(pos))
    end
    return value
end

return M
