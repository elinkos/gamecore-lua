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

-- 严格有限整数（拒斥 NaN 与 ±Inf）。
function M.is_integer(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge and math.floor(value) == value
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

-- 拷贝为纯数据（浅层值类型优先；引用深拷贝 table 并防御循环引用）。
local function deepcopy_impl(value, seen)
    if type(value) ~= "table" then
        return value
    end
    local prior = seen[value]
    if prior ~= nil then
        return prior
    end
    local out = {}
    seen[value] = out
    for k, v in pairs(value) do
        local ck = type(k) == "table" and deepcopy_impl(k, seen) or k
        out[ck] = deepcopy_impl(v, seen)
    end
    return out
end

function M.deepcopy(value)
    if type(value) ~= "table" then
        return value
    end
    return deepcopy_impl(value, {})
end

-- 大小写不敏感比较（对齐 C# StringComparer.OrdinalIgnoreCase；中文不受影响）。
function M.ieq(a, b)
    if a == nil or b == nil then
        return false
    end
    return string.lower(tostring(a)) == string.lower(tostring(b))
end

return M
