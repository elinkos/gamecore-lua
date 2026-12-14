-- kernel/util.lua -- 校验与错误工具。
-- 错误模型：契约违规抛 Lua error(table {code, message})；游戏内拒绝返回 result 表（见 PLAN.md §2.4）。
-- 本模块是内核唯一允许 error() 的公共入口，便于测试统一断言。

local M = {}

-- 抛出结构化错误。level 2 指向调用者，便于定位。
function M.fail(code, message)
    error({ code = code, message = message }, 2)
end

-- 预期断言：失败即抛 invalid_argument（宿主 API 用错时触发）。
function M.expect(condition, message)
    if not condition then
        M.fail("invalid_argument", message)
    end
end

function M.is_table(value)
    return type(value) == "table"
end

function M.is_string(value)
    return type(value) == "string"
end

-- 严格正整数（含 0 与否由调用方决定）。
function M.is_integer(value)
    return type(value) == "number" and math.floor(value) == value
end

function M.is_nonempty_string(value)
    return type(value) == "string" and value ~= ""
end

function M.is_array(value)
    if type(value) ~= "table" then
        return false
    end
    local n = 0
    for _ in pairs(value) do
        n = n + 1
        if rawget(value, n) == nil then
            return false
        end
    end
    return true
end

-- 拷贝为纯数据（浅层值类型优先；引用只深拷贝 table）。
function M.deepcopy(value)
    if type(value) ~= "table" then
        return value
    end
    local out = {}
    for k, v in pairs(value) do
        out[k] = M.deepcopy(v)
    end
    return out
end

-- 大小写不敏感比较（对齐 C# StringComparer.OrdinalIgnoreCase；中文不受影响）。
function M.ieq(a, b)
    if a == nil or b == nil then
        return false
    end
    return string.lower(tostring(a)) == string.lower(tostring(b))
end

return M
