-- tests/lua_json.lua -- 仅供测试宿主使用的 JSON 解码器。
-- 内核不含 JSON 解码（由宿主注入，见 PLAN §0/§3）；本文件属于测试宿主适配层，
-- Defold 侧改用原生 json.decode（见 adapters/defold/adapter.lua）。
--
-- 支持：object / array / string（含 \uXXXX 转义）/ number / true / false / null。
-- null 解码为 nil（与 Defold json.decode 的行为一致：null 与缺省字段不可区分）。

local M = {}

local function skip_ws(text, pos)
    while pos <= #text do
        local ch = text:sub(pos, pos)
        if ch == " " or ch == "\t" or ch == "\r" or ch == "\n" then
            pos = pos + 1
        else
            break
        end
    end
    return pos
end

local escape_map = {
    ['"'] = '"', ['\\'] = '\\', ["/"] = "/",
    b = "\b", f = "\f", n = "\n", r = "\r", t = "\t",
}

local parse_value -- 前向声明

local function parse_string(text, pos)
    -- pos 指向开引号
    pos = pos + 1
    local out = {}
    while pos <= #text do
        local ch = text:sub(pos, pos)
        if ch == '"' then
            return table.concat(out), pos + 1
        elseif ch == "\\" then
            local esc = text:sub(pos + 1, pos + 1)
            if escape_map[esc] then
                out[#out + 1] = escape_map[esc]
                pos = pos + 2
            elseif esc == "u" then
                local hex = text:sub(pos + 2, pos + 5)
                if #hex ~= 4 or not hex:match("^[0-9a-fA-F]+$") then
                    error("json: 无效的 \\u 转义 @" .. pos)
                end
                local code = tonumber(hex, 16)
                pos = pos + 6
                -- 代理对
                if code >= 0xD800 and code <= 0xDBFF then
                    if text:sub(pos, pos + 1) == "\\u" then
                        local hex2 = text:sub(pos + 2, pos + 5)
                        local low = tonumber(hex2, 16)
                        if low and low >= 0xDC00 and low <= 0xDFFF then
                            code = 0x10000 + (code - 0xD800) * 0x400 + (low - 0xDC00)
                            pos = pos + 6
                        end
                    end
                end
                -- UTF-8 编码
                if code < 0x80 then
                    out[#out + 1] = string.char(code)
                elseif code < 0x800 then
                    out[#out + 1] = string.char(0xC0 + math.floor(code / 0x40), 0x80 + code % 0x40)
                elseif code < 0x10000 then
                    out[#out + 1] = string.char(0xE0 + math.floor(code / 0x1000),
                        0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40)
                else
                    out[#out + 1] = string.char(0xF0 + math.floor(code / 0x40000),
                        0x80 + math.floor(code / 0x1000) % 0x40,
                        0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40)
                end
            else
                error("json: 无效转义 \\" .. esc .. " @" .. pos)
            end
        else
            out[#out + 1] = ch
            pos = pos + 1
        end
    end
    error("json: 字符串未闭合")
end

local function parse_number(text, pos)
    local start = pos
    if text:sub(pos, pos) == "-" then
        pos = pos + 1
    end
    while pos <= #text and text:sub(pos, pos):match("[0-9]") do
        pos = pos + 1
    end
    if text:sub(pos, pos) == "." then
        pos = pos + 1
        while pos <= #text and text:sub(pos, pos):match("[0-9]") do
            pos = pos + 1
        end
    end
    if text:sub(pos, pos):match("[eE]") then
        pos = pos + 1
        if text:sub(pos, pos):match("[+-]") then
            pos = pos + 1
        end
        while pos <= #text and text:sub(pos, pos):match("[0-9]") do
            pos = pos + 1
        end
    end
    local num_text = text:sub(start, pos - 1)
    local value = tonumber(num_text)
    if value == nil then
        error("json: 无效数字 " .. num_text)
    end
    return value, pos
end

local function parse_literal(text, pos, word, value)
    if text:sub(pos, pos + #word - 1) == word then
        return value, pos + #word
    end
    error("json: 无效字面量 @" .. pos)
end

local function parse_array(text, pos)
    pos = pos + 1 -- 跳过 [
    local out = {}
    pos = skip_ws(text, pos)
    if text:sub(pos, pos) == "]" then
        return out, pos + 1
    end
    while true do
        local value
        value, pos = parse_value(text, skip_ws(text, pos))
        out[#out + 1] = value
        pos = skip_ws(text, pos)
        local ch = text:sub(pos, pos)
        if ch == "," then
            pos = pos + 1
        elseif ch == "]" then
            return out, pos + 1
        else
            error("json: 数组缺少 , 或 ] @" .. pos)
        end
    end
end

local function parse_object(text, pos)
    pos = pos + 1 -- 跳过 {
    local out = {}
    pos = skip_ws(text, pos)
    if text:sub(pos, pos) == "}" then
        return out, pos + 1
    end
    while true do
        pos = skip_ws(text, pos)
        if text:sub(pos, pos) ~= '"' then
            error("json: 对象键必须是字符串 @" .. pos)
        end
        local key
        key, pos = parse_string(text, pos)
        pos = skip_ws(text, pos)
        if text:sub(pos, pos) ~= ":" then
            error("json: 对象缺少 : @" .. pos)
        end
        local value
        value, pos = parse_value(text, pos + 1)
        out[key] = value
        pos = skip_ws(text, pos)
        local ch = text:sub(pos, pos)
        if ch == "," then
            pos = pos + 1
        elseif ch == "}" then
            return out, pos + 1
        else
            error("json: 对象缺少 , 或 } @" .. pos)
        end
    end
end

parse_value = function(text, pos)
    pos = skip_ws(text, pos)
    local ch = text:sub(pos, pos)
    if ch == "{" then
        return parse_object(text, pos)
    elseif ch == "[" then
        return parse_array(text, pos)
    elseif ch == '"' then
        return parse_string(text, pos)
    elseif ch == "-" or ch:match("[0-9]") then
        return parse_number(text, pos)
    elseif ch == "t" then
        return parse_literal(text, pos, "true", true)
    elseif ch == "f" then
        return parse_literal(text, pos, "false", false)
    elseif ch == "n" then
        return parse_literal(text, pos, "null", nil)
    end
    error("json: 意外字符 " .. ch .. " @" .. pos)
end

function M.decode(text)
    if type(text) ~= "string" then
        error("json.decode 需要字符串。")
    end
    local value, pos = parse_value(text, 1)
    pos = skip_ws(text, pos)
    if pos <= #text then
        error("json: 末尾有多余内容 @" .. pos)
    end
    return value
end

return M
